// Win32 file I/O (like focus's platform bindings).
// Zig 0.16's std.Io is a fresh interface; we bind the Win32 API directly,
// which is also what focus does for its platform layer.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Buffer = @import("buffer.zig").Buffer;
const w = @import("c.zig").w;
const platform = @import("platform/mod.zig");

pub const FileError = error{ OpenFailed, ReadFailed, WriteFailed, SizeFailed, OutOfMemory };

/// Read an entire file into a freshly allocated UTF-8 buffer.
/// The source encoding a file was detected as. Loads always convert to
/// UTF-8 in memory; the tag is recorded per slot so a save can tell the
/// user the write is a CONVERSION, not a byte-identical save
/// (rectification re-review #12).
pub const Encoding = enum { utf8, utf8_bom, utf16le, utf16be, acp };

pub fn sniffEncoding(raw: []const u8) Encoding {
    if (isUtf8Bom(raw)) return .utf8_bom;
    if (isUtf16LeBom(raw)) return .utf16le;
    if (isUtf16BeBom(raw)) return .utf16be;
    if (std.unicode.utf8ValidateSlice(raw)) return .utf8;
    return .acp;
}

pub fn loadFile(allocator: Allocator, path_w: [*:0]const u16) FileError![]u8 {
    return loadFileEnc(allocator, path_w, null);
}

/// loadFile with optional encoding detection out-param.
pub fn loadFileEnc(allocator: Allocator, path_w: [*:0]const u16, enc_out: ?*Encoding) FileError![]u8 {
    const handle = platform.createFileW(
        path_w,
        w.GENERIC_READ,
        w.FILE_SHARE_READ,
        null,
        w.OPEN_EXISTING,
        w.FILE_ATTRIBUTE_NORMAL,
        null,
    );
    if (handle == w.INVALID_HANDLE_VALUE) return error.OpenFailed;
    defer _ = platform.closeHandle(handle);

    var size: w.LARGE_INTEGER = undefined;
    if (platform.getFileSizeEx(handle, &size) == 0) return error.SizeFailed;
    const len: usize = @intCast(size.QuadPart);

    const buf = allocator.alloc(u8, len + 1) catch return error.OutOfMemory;
    var read_total: usize = 0;
    while (read_total < len) {
        var n: u32 = 0;
        const chunk: u32 = @intCast(@min(len - read_total, std.math.maxInt(u32)));
        if (platform.readFile(handle, buf.ptr + read_total, chunk, &n, null) == 0) {
            allocator.free(buf);
            return error.ReadFailed;
        }
        if (n == 0) break;
        read_total += n;
    }
    buf[read_total] = 0;
    // Encoding detection/conversion (BOM, UTF-8 validation, ACP fallback).
    // Sniff ONCE and pass the tag through (ponytail-audit r2 #5).
    const enc = sniffEncoding(buf[0..read_total]);
    if (enc_out) |out| out.* = enc;
    if (try convertToUtf8(allocator, buf[0..read_total], enc)) |converted| {
        allocator.free(buf);
        return converted;
    }
    // Shrink to the exact size so callers free with the matching length.
    // On realloc failure, copy into a fresh exact allocation instead of
    // returning a sub-slice (its length would not match the allocation and
    // trip allocator canaries on free).
    if (allocator.realloc(buf, read_total)) |shrunk| {
        return shrunk[0..read_total];
    } else |_| {
        const exact = allocator.alloc(u8, read_total) catch {
            allocator.free(buf);
            return error.OutOfMemory;
        };
        @memcpy(exact, buf[0..read_total]);
        allocator.free(buf);
        return exact;
    }
}

/// Write the whole buffer to a file ATOMICALLY: write to
/// "<path>.tmp", flush to disk, then MoveFileEx-replace the original. A
/// crash/power-loss mid-write can no longer destroy the previous content.
pub fn saveBuffer(buffer: *const Buffer, path_w: [*:0]const u16, crlf: bool) FileError!void {
    const path_len = std.mem.len(path_w);
    if (path_len + 5 >= 1024) return error.OpenFailed; // path too long for the tmp buffer
    var tmp_w: [1024:0]u16 = undefined;
    @memcpy(tmp_w[0..path_len], path_w[0..path_len]);
    const suffix = [_]u16{ '.', 't', 'm', 'p' };
    @memcpy(tmp_w[path_len .. path_len + suffix.len], &suffix);
    tmp_w[path_len + suffix.len] = 0;

    const handle = platform.createFileW(
        @ptrCast(&tmp_w),
        w.GENERIC_WRITE,
        0,
        null,
        w.CREATE_ALWAYS,
        w.FILE_ATTRIBUTE_NORMAL,
        null,
    );
    if (handle == w.INVALID_HANDLE_VALUE) return error.OpenFailed;
    var handle_open = true;
    defer if (handle_open) {
        _ = platform.closeHandle(handle);
    };

    var chunk_buf: [64 * 1024]u8 = undefined;
    // When the file on disk used CRLF, re-expand LF back to CRLF on write
    // (buffers are normalized to LF internally — see stripCrlf).
    // Worst case every chunk byte is '\n' and doubles, so the transform
    // buffer must hold 2x the chunk size (a 96KB buffer overflowed on
    // newline-dense chunks).
    var xform: [2 * 64 * 1024]u8 = undefined;
    var pos: usize = 0;
    while (pos < buffer.len) {
        const chunk: usize = @min(chunk_buf.len, buffer.len - pos);
        const raw = buffer.copyRange(pos, pos + chunk, &chunk_buf);
        const data: []const u8 = if (!crlf) raw else blk: {
            var m: usize = 0;
            for (raw) |ch| {
                if (ch == 10) {
                    xform[m] = 13;
                    m += 1;
                }
                xform[m] = ch;
                m += 1;
            }
            break :blk xform[0..m];
        };
        var written: u32 = 0;
        if (platform.writeHandle(handle, data.ptr, @intCast(data.len), &written, null) == 0 or written != data.len) {
            _ = platform.closeHandle(handle);
            handle_open = false;
            _ = platform.deleteFile(@ptrCast(&tmp_w));
            return error.WriteFailed;
        }
        // Advance over the SOURCE bytes consumed. `data.len` includes the
        // re-inserted CRs; advancing by it skipped `lf_count` source bytes
        // at every chunk boundary, silently dropping content from CRLF
        // files larger than one chunk.
        pos += raw.len;
    }
    // Force the data to disk BEFORE replacing the original.
    if (w.FlushFileBuffers(handle) == 0) {
        _ = platform.closeHandle(handle);
        handle_open = false;
        _ = platform.deleteFile(@ptrCast(&tmp_w));
        return error.WriteFailed;
    }
    _ = platform.closeHandle(handle);
    handle_open = false;
    if (w.MoveFileExW(@ptrCast(&tmp_w), path_w, w.MOVEFILE_REPLACE_EXISTING) == 0) {
        _ = platform.deleteFile(@ptrCast(&tmp_w));
        return error.WriteFailed;
    }
}

/// All command-line arguments as UTF-8 slices (argv[0] included).
/// Caller frees each element and the slice.
pub fn argvAlloc(allocator: Allocator) ![][]u8 {
    const cmdline = w.GetCommandLineW();
    var argc: c_int = 0;
    const argv_w = w.CommandLineToArgvW(cmdline, &argc) orelse return allocator.alloc([]u8, 0);
    defer _ = w.LocalFree(@ptrCast(argv_w));

    const out = try allocator.alloc([]u8, @intCast(argc));
    for (out, 0..) |*o, i| {
        const arg = argv_w[i];
        const len_u16 = std.mem.len(arg);
        o.* = try utf16ToUtf8Alloc(allocator, arg[0..len_u16]);
    }
    return out;
}

pub const default_max_files: usize = 25_000;
pub const default_max_dirs: usize = 10_000;

pub const ScanOptions = struct {
    max_depth: u32 = 8,
    max_files: usize = default_max_files,
    max_dirs: usize = default_max_dirs,
    respect_gitignore: bool = true,
    strip_ext_prefix: bool = true,
    cancel: ?*const std.atomic.Value(bool) = null,
};

pub const ScanResult = struct {
    files: [][]u8 = &.{},
    truncated: bool = false,
    cancelled: bool = false,
};

const IgnoreRule = struct {
    pattern: []const u8, // normalized '/' pattern (no leading/trailing '/')
    base_rel_len: usize, // byte length of root-relative parent prefix at rule source
    negated: bool,
    dir_only: bool,
    anchored: bool,
};

const ScanState = struct {
    out_alloc: Allocator,
    scratch: Allocator,
    opts: ScanOptions,
    list: std.ArrayList([]u8) = .empty,
    rules: std.ArrayList(IgnoreRule) = .empty,
    dirs_visited: usize = 0,
    truncated: bool = false,
    cancelled: bool = false,
    strip_ext_on_emit: bool = false,
    probe_count: usize = 0,
};

/// Recursively list files under a directory. Returned paths are UTF-8 and
/// INCLUDE the root prefix (not relative). Skips reparse points (junctions/
/// symlinks), VCS/build cache directories, and reserved Windows device names.
/// Uses an internal `\\?\` extended-length prefix for deep Win32 traversal
/// while returning clean non-prefixed paths up to 248 UTF-16 code units.
pub fn listFilesRecursive(allocator: Allocator, root_w: [*:0]const u16, depth: u32) ![][]u8 {
    const res = try listFilesWithOptions(allocator, root_w, .{
        .max_depth = depth,
        .respect_gitignore = false,
        .strip_ext_prefix = true,
    });
    return res.files;
}

pub fn listFilesWithOptions(allocator: Allocator, root_w: [*:0]const u16, opts: ScanOptions) !ScanResult {
    var root_len_in = std.mem.len(root_w);
    // Trim redundant trailing slashes while keeping drive root "X:\" intact.
    while (root_len_in > 0 and (root_w[root_len_in - 1] == '\\' or root_w[root_len_in - 1] == '/')) {
        if (root_len_in == 3 and root_w[1] == ':') break;
        if (root_len_in == 1) break;
        root_len_in -= 1;
    }
    if (root_len_in == 0) return .{};

    var scratch_arena = std.heap.ArenaAllocator.init(allocator);
    defer scratch_arena.deinit();
    const scratch = scratch_arena.allocator();

    // Extended-length root (`\\?\D:\...`) applied once for Win32 FindFirstFileW /
    // CreateFileW so deep trees do not fail past MAX_PATH. Skip for UNC or
    // already-extended paths (`\\...`).
    const already_ext = root_len_in >= 4 and root_w[0] == '\\' and root_w[1] == '\\' and root_w[2] == '?' and root_w[3] == '\\';
    const is_unc_or_ext = root_len_in >= 2 and root_w[0] == '\\' and root_w[1] == '\\';
    const add_ext = !already_ext and !is_unc_or_ext and !(root_len_in == 1 and root_w[0] == '.');

    const eff_root_w: []u16 = if (add_ext) blk: {
        const buf = try scratch.alloc(u16, 4 + root_len_in + 1);
        buf[0] = '\\';
        buf[1] = '\\';
        buf[2] = '?';
        buf[3] = '\\';
        for (root_w[0..root_len_in], 0..) |ch, i| {
            buf[4 + i] = if (ch == '/') '\\' else ch;
        }
        buf[4 + root_len_in] = 0;
        break :blk buf[0 .. 4 + root_len_in];
    } else blk: {
        const buf = try scratch.alloc(u16, root_len_in + 1);
        for (root_w[0..root_len_in], 0..) |ch, i| {
            buf[i] = if (ch == '/' and !already_ext) '\\' else ch;
        }
        buf[root_len_in] = 0;
        break :blk buf[0..root_len_in];
    };

    var state = ScanState{
        .out_alloc = allocator,
        .scratch = scratch,
        .opts = opts,
        .strip_ext_on_emit = opts.strip_ext_prefix and add_ext,
    };
    errdefer {
        for (state.list.items) |p| allocator.free(p);
        state.list.deinit(allocator);
    }

    var rel_buf: std.ArrayList(u8) = .empty;
    try walkDir(&state, eff_root_w, &rel_buf, opts.max_depth);

    if (state.cancelled) {
        for (state.list.items) |p| allocator.free(p);
        state.list.deinit(allocator);
        return .{ .files = &.{}, .truncated = false, .cancelled = true };
    }

    const files = try state.list.toOwnedSlice(allocator);
    return .{
        .files = files,
        .truncated = state.truncated,
        .cancelled = false,
    };
}

fn checkCancelled(state: *ScanState) bool {
    if (state.cancelled) return true;
    if (state.opts.cancel) |c| {
        if (c.load(.acquire)) {
            state.cancelled = true;
            return true;
        }
    }
    return false;
}

fn walkDir(state: *ScanState, dir_w: []const u16, rel_buf: *std.ArrayList(u8), depth: u32) !void {
    if (checkCancelled(state)) return;
    if (state.list.items.len >= state.opts.max_files or state.dirs_visited >= state.opts.max_dirs) {
        state.truncated = true;
        return;
    }
    state.dirs_visited += 1;

    const saved_rules_len = state.rules.items.len;
    defer state.rules.shrinkRetainingCapacity(saved_rules_len);

    if (state.opts.respect_gitignore) {
        loadGitignoreRules(state, dir_w, rel_buf.items.len);
    }

    const dir_has_sep = dir_w.len > 0 and dir_w[dir_w.len - 1] == '\\';
    const pat_len = dir_w.len + (if (dir_has_sep) @as(usize, 1) else 2);
    const pat_buf = try state.scratch.alloc(u16, pat_len + 1);
    @memcpy(pat_buf[0..dir_w.len], dir_w);
    if (dir_has_sep) {
        pat_buf[dir_w.len] = '*';
    } else {
        pat_buf[dir_w.len] = '\\';
        pat_buf[dir_w.len + 1] = '*';
    }
    pat_buf[pat_len] = 0;

    var find_data: w.WIN32_FIND_DATAW = undefined;
    const handle = platform.findFirstFile(@ptrCast(pat_buf.ptr), &find_data);
    if (handle == w.INVALID_HANDLE_VALUE) return;
    defer _ = platform.findClose(handle);

    const rel_base_len = rel_buf.items.len;
    var subdirs: std.ArrayList(struct { path_w: []u16, rel: []u8 }) = .empty;

    while (true) {
        state.probe_count +%= 1;
        if ((state.probe_count & 63) == 0 and checkCancelled(state)) return;

        const name_w = find_data.cFileName[0..wcsLen(&find_data.cFileName)];
        const is_dot = std.mem.eql(u16, name_w, &.{'.'}) or std.mem.eql(u16, name_w, &.{ '.', '.' });
        if (!is_dot) {
            const is_dir = (find_data.dwFileAttributes & w.FILE_ATTRIBUTE_DIRECTORY) != 0;
            const is_reparse = (find_data.dwFileAttributes & w.FILE_ATTRIBUTE_REPARSE_POINT) != 0;

            if (is_dir) {
                // Never follow NTFS junctions or symlinks (prevents loops and
                // multi-hundred-thousand-file external tree traversals).
                if (!is_reparse and !skipDir(name_w)) {
                    const name_utf8 = try utf16ToUtf8Alloc(state.scratch, name_w);
                    rel_buf.shrinkRetainingCapacity(rel_base_len);
                    if (rel_base_len > 0) try rel_buf.append(state.scratch, '/');
                    try rel_buf.appendSlice(state.scratch, name_utf8);

                    if (!state.opts.respect_gitignore or !isIgnoredByRules(state.rules.items, rel_buf.items, name_utf8, true)) {
                        if (depth == 0) {
                            // P3-15: flag truncation instead of silently dropping deep subtrees.
                            state.truncated = true;
                        } else {
                            const child_w = try joinPathW(state.scratch, dir_w, dir_has_sep, name_w);
                            const rel_copy = try state.scratch.dupe(u8, rel_buf.items);
                            try subdirs.append(state.scratch, .{ .path_w = child_w, .rel = rel_copy });
                        }
                    }
                }
            } else if (!isReservedWindowsName(name_w)) {
                const name_utf8 = try utf16ToUtf8Alloc(state.scratch, name_w);
                rel_buf.shrinkRetainingCapacity(rel_base_len);
                if (rel_base_len > 0) try rel_buf.append(state.scratch, '/');
                try rel_buf.appendSlice(state.scratch, name_utf8);

                if (!state.opts.respect_gitignore or !isIgnoredByRules(state.rules.items, rel_buf.items, name_utf8, false)) {
                    if (state.list.items.len >= state.opts.max_files) {
                        state.truncated = true;
                        break;
                    }
                    const child_w = try joinPathW(state.scratch, dir_w, dir_has_sep, name_w);
                    const emit_w: []const u16 = if (state.strip_ext_on_emit and child_w.len > 4 and child_w.len - 4 <= 248)
                        child_w[4..]
                    else
                        child_w;
                    const utf8 = try utf16ToUtf8Alloc(state.out_alloc, emit_w);
                    errdefer state.out_alloc.free(utf8);
                    try state.list.append(state.out_alloc, utf8);
                }
            }
        }

        if (platform.findNextFile(handle, &find_data) == 0) break;
    }

    rel_buf.shrinkRetainingCapacity(rel_base_len);

    // Depth-first descend into non-ignored subdirectories after closing FindFirstFile
    // handle so fewer OS directory handles stay open concurrently.
    for (subdirs.items) |sub| {
        if (checkCancelled(state)) return;
        if (state.list.items.len >= state.opts.max_files or state.dirs_visited >= state.opts.max_dirs) {
            state.truncated = true;
            break;
        }
        rel_buf.shrinkRetainingCapacity(0);
        try rel_buf.appendSlice(state.scratch, sub.rel);
        try walkDir(state, sub.path_w, rel_buf, depth - 1);
    }
    rel_buf.shrinkRetainingCapacity(rel_base_len);
}

fn joinPathW(alloc: Allocator, dir_w: []const u16, dir_has_sep: bool, name_w: []const u16) ![]u16 {
    const extra: usize = if (dir_has_sep) 0 else 1;
    const buf = try alloc.alloc(u16, dir_w.len + extra + name_w.len);
    @memcpy(buf[0..dir_w.len], dir_w);
    if (!dir_has_sep) buf[dir_w.len] = '\\';
    @memcpy(buf[dir_w.len + extra ..], name_w);
    return buf;
}

fn loadGitignoreRules(state: *ScanState, dir_w: []const u16, base_rel_len: usize) void {
    const dir_has_sep = dir_w.len > 0 and dir_w[dir_w.len - 1] == '\\';
    const gi_w = [_]u16{ '.', 'g', 'i', 't', 'i', 'g', 'n', 'o', 'r', 'e' };
    const extra: usize = if (dir_has_sep) 0 else 1;
    const path_w = state.scratch.alloc(u16, dir_w.len + extra + gi_w.len + 1) catch return;
    @memcpy(path_w[0..dir_w.len], dir_w);
    if (!dir_has_sep) path_w[dir_w.len] = '\\';
    @memcpy(path_w[dir_w.len + extra .. dir_w.len + extra + gi_w.len], &gi_w);
    path_w[path_w.len - 1] = 0;

    const handle = platform.createFileW(
        @ptrCast(path_w.ptr),
        w.GENERIC_READ,
        w.FILE_SHARE_READ,
        null,
        w.OPEN_EXISTING,
        w.FILE_ATTRIBUTE_NORMAL,
        null,
    );
    if (handle == w.INVALID_HANDLE_VALUE) return;
    defer _ = platform.closeHandle(handle);

    var size: w.LARGE_INTEGER = undefined;
    if (platform.getFileSizeEx(handle, &size) == 0) return;
    if (size.QuadPart <= 0 or size.QuadPart > 256 * 1024) return;
    const len: usize = @intCast(size.QuadPart);
    const bytes = state.scratch.alloc(u8, len) catch return;
    var read_total: usize = 0;
    while (read_total < len) {
        var n: u32 = 0;
        const chunk: u32 = @intCast(@min(len - read_total, std.math.maxInt(u32)));
        if (platform.readFile(handle, bytes.ptr + read_total, chunk, &n, null) == 0) return;
        if (n == 0) break;
        read_total += n;
    }

    var it = std.mem.splitScalar(u8, bytes[0..read_total], '\n');
    while (it.next()) |raw| {
        if (parseGitignoreLine(state.scratch, raw, base_rel_len)) |rule| {
            state.rules.append(state.scratch, rule) catch return;
        }
    }
}

fn parseGitignoreLine(scratch: Allocator, raw: []const u8, base_rel_len: usize) ?IgnoreRule {
    var line = raw;
    if (line.len > 0 and line[line.len - 1] == '\r') line = line[0 .. line.len - 1];
    // Trim trailing unescaped spaces/tabs.
    while (line.len > 0 and (line[line.len - 1] == ' ' or line[line.len - 1] == '\t')) {
        if (line.len >= 2 and line[line.len - 2] == '\\') break;
        line = line[0 .. line.len - 1];
    }
    if (line.len == 0 or line[0] == '#') return null;

    var negated = false;
    if (line[0] == '!') {
        negated = true;
        line = line[1..];
    }
    // Strip single leading escape (`\#foo` / `\!foo`) after checking comment/negation.
    if (line.len >= 2 and line[0] == '\\' and (line[1] == '#' or line[1] == '!')) {
        line = line[1..];
    }
    if (line.len == 0) return null;

    // Normalize backslashes to '/' for matching if needed.
    var pat = line;
    if (std.mem.indexOfScalar(u8, pat, '\\') != null) {
        const dup = scratch.dupe(u8, pat) catch return null;
        for (dup) |*c| {
            if (c.* == '\\') c.* = '/';
        }
        pat = dup;
    }

    var dir_only = false;
    while (pat.len > 0 and pat[pat.len - 1] == '/') {
        dir_only = true;
        pat = pat[0 .. pat.len - 1];
    }
    if (pat.len == 0) return null;

    var anchored = false;
    if (pat[0] == '/') {
        anchored = true;
        while (pat.len > 0 and pat[0] == '/') pat = pat[1..];
    } else if (std.mem.indexOfScalar(u8, pat, '/') != null) {
        anchored = true;
    }
    if (pat.len == 0) return null;

    // Leading `**/` means match anywhere under base_rel; treat remainder as unanchored unless it still contains `/`.
    while (std.mem.startsWith(u8, pat, "**/")) {
        pat = pat[3..];
        anchored = (std.mem.indexOfScalar(u8, pat, '/') != null);
    }
    if (pat.len == 0) return null;

    return .{
        .pattern = pat,
        .base_rel_len = base_rel_len,
        .negated = negated,
        .dir_only = dir_only,
        .anchored = anchored,
    };
}

fn isIgnoredByRules(rules: []const IgnoreRule, rel_path: []const u8, basename: []const u8, is_dir: bool) bool {
    var ignored = false;
    for (rules) |rule| {
        if (rule.dir_only and !is_dir) continue;
        const sub_rel: []const u8 = if (rule.base_rel_len == 0)
            rel_path
        else if (rel_path.len > rule.base_rel_len + 1)
            rel_path[rule.base_rel_len + 1 ..]
        else
            rel_path;

        const matched = if (!rule.anchored and std.mem.indexOfScalar(u8, rule.pattern, '/') == null) blk: {
            if (std.mem.eql(u8, rule.pattern, "**")) break :blk true;
            break :blk globSegment(rule.pattern, basename);
        } else globPathSegments(rule.pattern, sub_rel);

        if (matched) ignored = !rule.negated;
    }
    return ignored;
}

/// Match a `[...]` character class starting at `pat[start] == '['` (P3-15).
/// Supports `[!...]` / `[^...]` negation, `a-z` ranges (case-insensitive),
/// literal leading `]`/`-`, literal trailing `-`, and literal `'['` fallback
/// when no closing `']'` exists. Returns the next pattern index on match.
fn matchCharClass(pat: []const u8, start: usize, ch: u8) ?usize {
    var i = start + 1;
    if (i >= pat.len) {
        return if (ch == '[') start + 1 else null;
    }
    var negated = false;
    if (pat[i] == '!' or pat[i] == '^') {
        negated = true;
        i += 1;
    }
    const content_start = i;
    var close_idx: ?usize = null;
    var scan = content_start;
    if (scan < pat.len and pat[scan] == ']') scan += 1;
    while (scan < pat.len) : (scan += 1) {
        if (pat[scan] == ']') {
            close_idx = scan;
            break;
        }
    }
    const close = close_idx orelse {
        return if (ch == '[') start + 1 else null;
    };

    const cl = std.ascii.toLower(ch);
    var matched = false;
    var j = content_start;
    while (j < close) {
        if (j + 2 < close and pat[j + 1] == '-') {
            const lo = pat[j];
            const hi = pat[j + 2];
            const llo = std.ascii.toLower(lo);
            const lhi = std.ascii.toLower(hi);
            if ((lo <= hi and ch >= lo and ch <= hi) or
                (llo <= lhi and cl >= llo and cl <= lhi))
            {
                matched = true;
            }
            j += 3;
        } else {
            if (std.ascii.toLower(pat[j]) == cl) matched = true;
            j += 1;
        }
    }
    if (negated) matched = !matched;
    return if (matched) close + 1 else null;
}

/// Iterative O(P*T) case-insensitive glob matcher for a single path segment (`*`, `?`, `[...]`).
fn globSegment(pat: []const u8, text: []const u8) bool {
    var pi: usize = 0;
    var ti: usize = 0;
    var star_pi: ?usize = null;
    var star_ti: usize = 0;

    while (ti < text.len) {
        if (pi < pat.len and pat[pi] == '*') {
            while (pi < pat.len and pat[pi] == '*') pi += 1;
            star_pi = pi;
            star_ti = ti;
        } else if (pi < pat.len and pat[pi] == '[') {
            if (matchCharClass(pat, pi, text[ti])) |next_pi| {
                pi = next_pi;
                ti += 1;
            } else if (star_pi) |sp| {
                pi = sp;
                star_ti += 1;
                ti = star_ti;
            } else {
                return false;
            }
        } else if (pi < pat.len and (pat[pi] == '?' or std.ascii.toLower(pat[pi]) == std.ascii.toLower(text[ti]))) {
            pi += 1;
            ti += 1;
        } else if (star_pi) |sp| {
            pi = sp;
            star_ti += 1;
            ti = star_ti;
        } else {
            return false;
        }
    }
    while (pi < pat.len and pat[pi] == '*') pi += 1;
    return pi == pat.len;
}

/// Iterative path-segment glob matcher supporting `**` segments across `/` boundaries.
fn globPathSegments(pat: []const u8, rel: []const u8) bool {
    var p_segs: [64][]const u8 = undefined;
    var p_n: usize = 0;
    var pit = std.mem.tokenizeScalar(u8, pat, '/');
    while (pit.next()) |seg| {
        if (p_n >= p_segs.len) return false;
        p_segs[p_n] = seg;
        p_n += 1;
    }

    var t_segs: [64][]const u8 = undefined;
    var t_n: usize = 0;
    var tit = std.mem.tokenizeScalar(u8, rel, '/');
    while (tit.next()) |seg| {
        if (t_n >= t_segs.len) return false;
        t_segs[t_n] = seg;
        t_n += 1;
    }

    var pi: usize = 0;
    var ti: usize = 0;
    var star_pi: ?usize = null;
    var star_ti: usize = 0;

    while (ti < t_n) {
        if (pi < p_n and std.mem.eql(u8, p_segs[pi], "**")) {
            while (pi < p_n and std.mem.eql(u8, p_segs[pi], "**")) pi += 1;
            star_pi = pi;
            star_ti = ti;
        } else if (pi < p_n and globSegment(p_segs[pi], t_segs[ti])) {
            pi += 1;
            ti += 1;
        } else if (star_pi) |sp| {
            pi = sp;
            star_ti += 1;
            ti = star_ti;
        } else {
            return false;
        }
    }
    while (pi < p_n and std.mem.eql(u8, p_segs[pi], "**")) pi += 1;
    return pi == p_n;
}

fn wcsLen(s: [*]const u16) usize {
    var n: usize = 0;
    while (s[n] != 0) n += 1;
    return n;
}

fn eqlAsciiIgnoreCaseW(wname: []const u16, ascii: []const u8) bool {
    if (wname.len != ascii.len) return false;
    for (wname, ascii) |wu, ac| {
        if (wu > 0x7F) return false;
        const wl = std.ascii.toLower(@as(u8, @intCast(wu)));
        if (wl != std.ascii.toLower(ac)) return false;
    }
    return true;
}

pub fn isReservedWindowsName(name_w: []const u16) bool {
    const dot = std.mem.indexOfScalar(u16, name_w, '.') orelse name_w.len;
    const stem = name_w[0..dot];
    if (stem.len == 3) {
        if (eqlAsciiIgnoreCaseW(stem, "CON") or
            eqlAsciiIgnoreCaseW(stem, "PRN") or
            eqlAsciiIgnoreCaseW(stem, "AUX") or
            eqlAsciiIgnoreCaseW(stem, "NUL"))
        {
            return true;
        }
    } else if (stem.len == 4) {
        const prefix = stem[0..3];
        const digit = stem[3];
        if (digit >= '1' and digit <= '9') {
            if (eqlAsciiIgnoreCaseW(prefix, "COM") or eqlAsciiIgnoreCaseW(prefix, "LPT")) {
                return true;
            }
        }
    }
    return false;
}

fn skipDir(name: []const u16) bool {
    const skip_names = [_][]const u8{
        ".git",
        ".hg",
        ".svn",
        ".zig-cache",
        "zig-out",
        "node_modules",
        ".npm-cache",
        ".npm",
        ".cache",
        "__pycache__",
        ".venv",
        ".vs",
        ".idea",
    };
    for (skip_names) |sn| {
        if (eqlAsciiIgnoreCaseW(name, sn)) return true;
    }
    return false;
}

/// UTF-16 -> UTF-8 with surrogate-pair merging. Lone/inverted surrogate
/// halves become U+FFFD so the output is always valid UTF-8 (the old
/// `utf8Encode(...) catch 1` wrote NO byte for them, leaving uninitialized
/// memory in the result — ).
pub fn utf16ToUtf8Alloc(allocator: Allocator, s: []const u16) ![]u8 {
    return wchar.utf16LeToUtf8AllocExact(allocator, s);
}

const wchar = @import("wchar.zig");
const encodeOrFffd = wchar.encodeOrFffd;

test "utf16ToUtf8Alloc merges surrogate pairs and sanitizes strays" {
    const a = std.testing.allocator;
    // U+1F600 as a proper pair
    const ok = try utf16ToUtf8Alloc(a, &[_]u16{ 0xD83D, 0xDE00 });
    defer a.free(ok);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0xF0, 0x9F, 0x98, 0x80 }, ok);
    // lone halves -> U+FFFD, never uninitialized bytes
    const bad = try utf16ToUtf8Alloc(a, &[_]u16{ 0xD83D, 'a', 0xDC00 });
    defer a.free(bad);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0xEF, 0xBF, 0xBD, 'a', 0xEF, 0xBF, 0xBD }, bad);
    try std.testing.expect(std.unicode.utf8ValidateSlice(bad));
}

fn isUtf8Bom(b: []const u8) bool {
    return b.len >= 3 and b[0] == 0xEF and b[1] == 0xBB and b[2] == 0xBF;
}
fn isUtf16LeBom(b: []const u8) bool {
    return b.len >= 2 and b[0] == 0xFF and b[1] == 0xFE;
}
fn isUtf16BeBom(b: []const u8) bool {
    return b.len >= 2 and b[0] == 0xFE and b[1] == 0xFF;
}

/// Convert UTF-16 (byte-swapped for BE) bytes to a freshly allocated UTF-8 slice.
fn utf16BytesToUtf8Alloc(allocator: Allocator, bytes: []const u8, comptime big_endian: bool) ![]u8 {
    // Byte-swap into units and share the ONE surrogate-merging decoder
    // (architecture review 2026-09-23: the merge formula was hand-copied).
    const n_units = bytes.len / 2;
    const units = try allocator.alloc(u16, n_units);
    defer allocator.free(units);
    for (units, 0..) |*u, i| {
        const lo = bytes[i * 2];
        const hi = bytes[i * 2 + 1];
        u.* = if (big_endian) (@as(u16, lo) << 8) | hi else (@as(u16, hi) << 8) | lo;
    }
    return utf16ToUtf8Alloc(allocator, units);
}

/// Convert to UTF-8 per the already-sniffed encoding tag (ponytail-audit r2
/// #5: the BOM trio used to be checked here AND in sniffEncoding — the
/// caller always knows the tag, so take it as a parameter).
/// Returns a newly allocated UTF-8 slice, or null when the input is
/// already plain UTF-8 (no conversion, caller keeps the original).
pub fn convertToUtf8(allocator: Allocator, raw: []const u8, enc: Encoding) FileError!?[]u8 {
    if (raw.len == 0) return null;
    switch (enc) {
        .utf8 => return null,
        .utf8_bom => {
            // strip the BOM, then VALIDATE the rest: a BOM does not make the
            // following bytes UTF-8, and invalid bytes reaching the renderer's
            // catch-unreachable UTF-8 walker panicked on the FIRST frame after
            // opening such a file (rectification re-review #2). Same fallback
            // as the ACP path: one U+FFFD per bad sequence.
            const body = raw[3..];
            if (std.unicode.utf8ValidateSlice(body)) {
                return allocator.dupe(u8, body) catch error.OutOfMemory;
            }
            return sanitizeToUtf8(allocator, body) catch error.OutOfMemory;
        },
        .utf16le => return utf16BytesToUtf8Alloc(allocator, raw[2..], false) catch error.OutOfMemory,
        .utf16be => return utf16BytesToUtf8Alloc(allocator, raw[2..], true) catch error.OutOfMemory,
        .acp => {},
    }
    // Not valid UTF-8: assume the system ANSI codepage (e.g. GBK).
    const wbuf = allocator.alloc(u16, raw.len + 1) catch return error.OutOfMemory;
    defer allocator.free(wbuf);
    const wlen = w.MultiByteToWideChar(0, 0, raw.ptr, @intCast(raw.len), wbuf.ptr, @intCast(wbuf.len));
    if (wlen <= 0) {
        // Even the ACP fallback failed: replace invalid sequences with
        // U+FFFD instead of passing raw bad bytes into the buffer .
        return sanitizeToUtf8(allocator, raw) catch error.OutOfMemory;
    }
    // Shared decoder: also merges surrogate pairs the ACP decoder can emit
    // for astral characters (architecture review 2026-09-23, file_io #2).
    return utf16ToUtf8Alloc(allocator, wbuf[0..@as(usize, @intCast(wlen))]) catch error.OutOfMemory;
}

/// Replace every invalid UTF-8 sequence with U+FFFD (one per bad byte),
/// producing exact-length valid UTF-8 from arbitrary bytes.
fn sanitizeToUtf8(allocator: Allocator, raw: []const u8) ![]u8 {
    var total: usize = 0;
    var i: usize = 0;
    while (i < raw.len) {
        const seq_len = std.unicode.utf8ByteSequenceLength(raw[i]) catch {
            total += 3;
            i += 1;
            continue;
        };
        if (i + seq_len <= raw.len and std.unicode.utf8ValidateSlice(raw[i .. i + seq_len])) {
            total += seq_len;
            i += seq_len;
        } else {
            total += 3;
            i += 1;
        }
    }
    const out = try allocator.alloc(u8, total);
    var n: usize = 0;
    i = 0;
    while (i < raw.len) {
        const seq_len = std.unicode.utf8ByteSequenceLength(raw[i]) catch {
            n += wchar.encodeOrFffd(0xFFFD, out[n..]);
            i += 1;
            continue;
        };
        if (i + seq_len <= raw.len and std.unicode.utf8ValidateSlice(raw[i .. i + seq_len])) {
            @memcpy(out[n .. n + seq_len], raw[i .. i + seq_len]);
            n += seq_len;
            i += seq_len;
        } else {
            n += wchar.encodeOrFffd(0xFFFD, out[n..]);
            i += 1;
        }
    }
    return out;
}

test "sanitizeToUtf8 replaces bad bytes with U+FFFD" {
    const a = std.testing.allocator;
    const out = try sanitizeToUtf8(a, &[_]u8{ 'a', 0xFF, 'b', 0xC3, 0x28 });
    defer a.free(out);
    try std.testing.expect(std.unicode.utf8ValidateSlice(out));
    try std.testing.expect(out[0] == 'a');
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0xEF, 0xBF, 0xBD }, out[1..4]);
    try std.testing.expect(out[4] == 'b');
}

test "saveBuffer is byte-exact and CRLF round-trips" {
    const a = std.testing.allocator;
    const name: [16:0]u16 = blk: {
        var b: [16:0]u16 = @splat(0);
        _ = wchar.toUtf16Z(b[0..], "zig_tst.tmp") catch unreachable;
        break :blk b;
    };
    const wide: [16:0]u16 = blk: {
        var b: [16:0]u16 = @splat(0);
        _ = wchar.toUtf16Z(b[0..], "zig_tst.wide") catch unreachable;
        break :blk b;
    };
    defer _ = platform.deleteFile(@ptrCast(&name));
    defer _ = platform.deleteFile(@ptrCast(&wide));

    var buf = try Buffer.init(a, "a" ++ "\n" ++ "b" ++ "\n");
    defer buf.deinit();

    // LF save: byte-exact
    try saveBuffer(&buf, @ptrCast(&name), false);
    const lf = try loadFile(a, @ptrCast(&name));
    defer a.free(lf);
    try std.testing.expectEqualStrings("a" ++ "\n" ++ "b" ++ "\n", lf);

    // CRLF save: endings re-expanded
    try saveBuffer(&buf, @ptrCast(&wide), true);
    const crlf = try loadFile(a, @ptrCast(&wide));
    defer a.free(crlf);
    try std.testing.expectEqualStrings("a\r\nb\r\n", crlf);
    // no stray .tmp sibling from the atomic replace
    var tmpname: [24:0]u16 = @splat(0);
    _ = wchar.toUtf16Z(tmpname[0..], "zig_tst.wide.tmp") catch unreachable;
    const h = platform.createFileW(@ptrCast(&tmpname), w.GENERIC_READ, 0, null, w.OPEN_EXISTING, 0, null);
    try std.testing.expect(h == w.INVALID_HANDLE_VALUE); // must not exist
}

test "H3 regression: >64KB CRLF save crosses chunk boundaries intact" {
    // 100k bare newlines: the first 64KB chunk expands to 128KB of CRLF,
    // which overflowed the old 96KB xform buffer, and the old
    // `pos += data.len` advancement skipped 34,464 source bytes entirely.
    const a = std.testing.allocator;
    const name: [16:0]u16 = blk: {
        var b: [16:0]u16 = @splat(0);
        _ = wchar.toUtf16Z(b[0..], "zig_big.tmp") catch unreachable;
        break :blk b;
    };
    defer _ = platform.deleteFile(@ptrCast(&name));

    const content = try a.alloc(u8, 100_000);
    defer a.free(content);
    @memset(content, '\n');
    var buf = try Buffer.init(a, content);
    defer buf.deinit();

    try saveBuffer(&buf, @ptrCast(&name), true);
    const back = try loadFile(a, @ptrCast(&name));
    defer a.free(back);
    const expected = try a.alloc(u8, 2 * content.len);
    defer a.free(expected);
    @memset(expected, '\n');
    for (0..content.len) |i| expected[2 * i] = '\r';
    try std.testing.expectEqualSlices(u8, expected, back);

    // LF mode of the same buffer stays byte-exact too.
    try saveBuffer(&buf, @ptrCast(&name), false);
    const lf = try loadFile(a, @ptrCast(&name));
    defer a.free(lf);
    try std.testing.expectEqualSlices(u8, content, lf);
}

/// Context-free clipboard read for input fields that don't carry *App
/// (the palette window's input line, the in-window overlay fields).
/// Returns pasted text as a heap allocation (caller frees), or null when the
/// clipboard is empty. Goes through the surrogate-merging converter so
/// emoji paste as real UTF-8 instead of uninitialized bytes.
/// (Moved out of editor_manager — architecture review 2026-09-26, A5: the
/// palette must not import the manager for it.)
pub fn clipboardReadText(owner: platform.Handle, allocator: std.mem.Allocator) ?[]u8 {
    const units = platform.clipboardReadUtf16(allocator, owner) orelse return null;
    defer allocator.free(units);
    return utf16ToUtf8Alloc(allocator, units) catch null;
}

test "utf16ToUtf8Alloc and sanitizeToUtf8 return exact allocations and survive OOM" {
    const a = std.testing.allocator;
    const raw = "hi" ++ &[_]u8{ 0xFF, 0x80 } ++ "中" ++ &[_]u8{ '!', 0xE4, 0xB8 };
    const clean = try sanitizeToUtf8(a, raw);
    defer a.free(clean);
    try std.testing.expect(std.unicode.utf8ValidateSlice(clean));

    var failing = std.testing.FailingAllocator.init(a, .{ .fail_index = 0 });
    try std.testing.expectError(error.OutOfMemory, utf16ToUtf8Alloc(failing.allocator(), &[_]u16{ 'a', 0x4E2D }));
    try std.testing.expectError(error.OutOfMemory, sanitizeToUtf8(failing.allocator(), raw));
}

test "gitignore rules, reserved names, max_files, cancel, and clean paths" {
    const a = std.testing.allocator;
    const t = std.testing;
    const toWBuf = struct {
        fn f(utf8: []const u8, buf: *[512:0]u16) [*:0]const u16 {
            _ = wchar.toUtf16Z(buf[0..], utf8) catch unreachable;
            return @ptrCast(buf);
        }
    }.f;

    // Reserved Windows device names.
    try t.expect(isReservedWindowsName(&.{ 'n', 'u', 'l' }));
    try t.expect(isReservedWindowsName(&.{ 'N', 'U', 'L', '.', 't', 'x', 't' }));
    try t.expect(isReservedWindowsName(&.{ 'C', 'O', 'M', '1' }));
    try t.expect(!isReservedWindowsName(&.{ 'n', 'u', 'l', 'l', '.', 'z', 'i', 'g' }));

    // Glob matching unit checks.
    try t.expect(globSegment("*.log", "Debug.LOG"));
    try t.expect(globSegment("final-dark-*.png", "final-dark-01.png"));
    try t.expect(!globSegment("*.log", "main.zig"));
    try t.expect(globPathSegments("public/dist", "public/dist"));
    try t.expect(!globPathSegments("public/dist", "other/public/dist"));
    try t.expect(globPathSegments("docs/**/draft.md", "docs/plans/v1/draft.md"));

    // Real filesystem test tree under CWD.
    var cwd_w: [512]u16 = @splat(0);
    const cwd_len = platform.getCurrentDirectory(cwd_w.len, @ptrCast(&cwd_w));
    try t.expect(cwd_len > 0);
    const cwd8 = try utf16ToUtf8Alloc(a, cwd_w[0..cwd_len]);
    defer a.free(cwd8);

    const root = try std.fmt.allocPrint(a, "{s}\\zig_tmp_file_io_scan_test", .{cwd8});
    defer a.free(root);
    const sub_src = try std.fmt.allocPrint(a, "{s}\\src", .{root});
    defer a.free(sub_src);
    const sub_dist = try std.fmt.allocPrint(a, "{s}\\dist", .{root});
    defer a.free(sub_dist);
    const sub_pub = try std.fmt.allocPrint(a, "{s}\\public", .{root});
    defer a.free(sub_pub);
    const sub_pub_dist = try std.fmt.allocPrint(a, "{s}\\public\\dist", .{root});
    defer a.free(sub_pub_dist);
    const sub_pub_dist_nested = try std.fmt.allocPrint(a, "{s}\\src\\dist", .{root});
    defer a.free(sub_pub_dist_nested);

    const f_gi = try std.fmt.allocPrint(a, "{s}\\.gitignore", .{root});
    defer a.free(f_gi);
    const f_src_gi = try std.fmt.allocPrint(a, "{s}\\.gitignore", .{sub_src});
    defer a.free(f_src_gi);
    const f_keep_log = try std.fmt.allocPrint(a, "{s}\\important.log", .{root});
    defer a.free(f_keep_log);
    const f_drop_log = try std.fmt.allocPrint(a, "{s}\\debug.log", .{root});
    defer a.free(f_drop_log);
    const f_main = try std.fmt.allocPrint(a, "{s}\\main.zig", .{sub_src});
    defer a.free(f_main);
    const f_local = try std.fmt.allocPrint(a, "{s}\\local.tmp", .{sub_src});
    defer a.free(f_local);
    const f_dist_js = try std.fmt.allocPrint(a, "{s}\\bundle.js", .{sub_dist});
    defer a.free(f_dist_js);
    const f_pub_dist = try std.fmt.allocPrint(a, "{s}\\app.js", .{sub_pub_dist});
    defer a.free(f_pub_dist);
    const f_src_dist = try std.fmt.allocPrint(a, "{s}\\keep.zig", .{sub_pub_dist_nested});
    defer a.free(f_src_dist);

    var b0: [512:0]u16 = @splat(0);
    var b1: [512:0]u16 = @splat(0);
    defer {
        _ = platform.deleteFile(toWBuf(f_src_dist, &b0));
        _ = platform.deleteFile(toWBuf(f_pub_dist, &b0));
        _ = platform.deleteFile(toWBuf(f_dist_js, &b0));
        _ = platform.deleteFile(toWBuf(f_local, &b0));
        _ = platform.deleteFile(toWBuf(f_main, &b0));
        _ = platform.deleteFile(toWBuf(f_drop_log, &b0));
        _ = platform.deleteFile(toWBuf(f_keep_log, &b0));
        _ = platform.deleteFile(toWBuf(f_src_gi, &b0));
        _ = platform.deleteFile(toWBuf(f_gi, &b0));
        _ = platform.removeDirectory(toWBuf(sub_pub_dist_nested, &b0));
        _ = platform.removeDirectory(toWBuf(sub_pub_dist, &b0));
        _ = platform.removeDirectory(toWBuf(sub_pub, &b0));
        _ = platform.removeDirectory(toWBuf(sub_dist, &b0));
        _ = platform.removeDirectory(toWBuf(sub_src, &b0));
        _ = platform.removeDirectory(toWBuf(root, &b0));
    }

    try t.expect(platform.createDirectory(toWBuf(root, &b0)) != 0);
    try t.expect(platform.createDirectory(toWBuf(sub_src, &b0)) != 0);
    try t.expect(platform.createDirectory(toWBuf(sub_dist, &b0)) != 0);
    try t.expect(platform.createDirectory(toWBuf(sub_pub, &b0)) != 0);
    try t.expect(platform.createDirectory(toWBuf(sub_pub_dist, &b0)) != 0);
    try t.expect(platform.createDirectory(toWBuf(sub_pub_dist_nested, &b0)) != 0);

    try t.expect(platform.writeSmallFile(toWBuf(f_gi, &b0), "# comment\n*.log\n!important.log\n/dist/\npublic/dist/\n"));
    try t.expect(platform.writeSmallFile(toWBuf(f_src_gi, &b0), "*.tmp\n"));
    try t.expect(platform.writeSmallFile(toWBuf(f_keep_log, &b0), "ok\n"));
    try t.expect(platform.writeSmallFile(toWBuf(f_drop_log, &b0), "ignored\n"));
    try t.expect(platform.writeSmallFile(toWBuf(f_main, &b0), "pub fn main() void {}\n"));
    try t.expect(platform.writeSmallFile(toWBuf(f_local, &b0), "ignored\n"));
    try t.expect(platform.writeSmallFile(toWBuf(f_dist_js, &b0), "ignored\n"));
    try t.expect(platform.writeSmallFile(toWBuf(f_pub_dist, &b0), "ignored\n"));
    try t.expect(platform.writeSmallFile(toWBuf(f_src_dist, &b0), "kept\n"));

    const res = try listFilesWithOptions(a, toWBuf(root, &b1), .{
        .max_depth = 8,
        .respect_gitignore = true,
        .strip_ext_prefix = true,
    });
    defer {
        for (res.files) |p| a.free(p);
        if (res.files.len > 0) a.free(res.files);
    }

    var has_main = false;
    var has_important = false;
    var has_src_dist = false;
    var has_ignored = false;
    for (res.files) |fp| {
        // Strip_ext_prefix must omit \\?\ on normal paths.
        try t.expect(!std.mem.startsWith(u8, fp, "\\\\?\\"));
        if (std.mem.endsWith(u8, fp, "\\src\\main.zig")) has_main = true;
        if (std.mem.endsWith(u8, fp, "\\important.log")) has_important = true;
        if (std.mem.endsWith(u8, fp, "\\src\\dist\\keep.zig")) has_src_dist = true;
        if (std.mem.endsWith(u8, fp, "debug.log") or
            std.mem.endsWith(u8, fp, "local.tmp") or
            std.mem.endsWith(u8, fp, "bundle.js") or
            std.mem.endsWith(u8, fp, "app.js"))
        {
            has_ignored = true;
        }
    }
    try t.expect(has_main);
    try t.expect(has_important);
    try t.expect(has_src_dist); // `/dist/` is root-anchored so `src/dist` stays!
    try t.expect(!has_ignored);

    // max_files cap sets truncated = true.
    const capped = try listFilesWithOptions(a, toWBuf(root, &b1), .{
        .max_files = 1,
        .respect_gitignore = true,
        .strip_ext_prefix = true,
    });
    defer {
        for (capped.files) |p| a.free(p);
        if (capped.files.len > 0) a.free(capped.files);
    }
    try t.expectEqual(@as(usize, 1), capped.files.len);
    try t.expect(capped.truncated);

    // Pre-cancelled token returns cancelled = true immediately with 0 files.
    const cancel_flag = std.atomic.Value(bool).init(true);
    const cancelled = try listFilesWithOptions(a, toWBuf(root, &b1), .{
        .cancel = &cancel_flag,
    });
    try t.expect(cancelled.cancelled);
    try t.expectEqual(@as(usize, 0), cancelled.files.len);
}

test "P3-15: globSegment supports [...] character classes and walkDir flags truncation at depth == 0" {
    const a = std.testing.allocator;
    const t = std.testing;
    const toWBuf = struct {
        fn f(utf8: []const u8, buf: *[512:0]u16) [*:0]const u16 {
            _ = wchar.toUtf16Z(buf[0..], utf8) catch unreachable;
            return @ptrCast(buf);
        }
    }.f;

    // Character classes: sets, ranges (case-insensitive), negation [!...] / [^...], wildcards, edge cases.
    try t.expect(globSegment("file[0-9].log", "file7.LOG"));
    try t.expect(!globSegment("file[0-9].log", "filea.log"));
    try t.expect(globSegment("hex_[a-f].txt", "hex_C.txt"));
    try t.expect(globSegment("hex_[A-F].txt", "hex_c.txt"));
    try t.expect(!globSegment("hex_[a-f].txt", "hex_g.txt"));
    try t.expect(globSegment("file[!0-9].txt", "fileX.txt"));
    try t.expect(!globSegment("file[!0-9].txt", "file5.txt"));
    try t.expect(globSegment("file[^a-c].txt", "fileZ.txt"));
    try t.expect(!globSegment("file[^a-c].txt", "fileB.txt"));
    try t.expect(globSegment("*[0-9]*.tmp", "snap_42_final.tmp"));
    try t.expect(!globSegment("*[0-9]*.tmp", "snap_abc.tmp"));
    try t.expect(globSegment("a[]b]c", "a]c"));
    try t.expect(globSegment("a[]b]c", "abc"));
    try t.expect(globSegment("a[b-]c", "a-c"));
    try t.expect(globSegment("a[-b]c", "a-c"));
    try t.expect(globSegment("bad[unclosed", "bad[unclosed"));
    try t.expect(!globSegment("bad[unclosed", "badXunclosed"));

    // Real temp tree under %TEMP%: verify depth == 0 flags truncated for non-ignored subdir,
    // and does NOT flag truncated when only ignored subdirs sit at depth == 0.
    var tmp_w: [1024]u16 = @splat(0);
    var tmp_n = platform.readEnv(std.unicode.utf8ToUtf16LeStringLiteral("TEMP"), &tmp_w);
    if (tmp_n == 0) tmp_n = platform.readEnv(std.unicode.utf8ToUtf16LeStringLiteral("TMP"), &tmp_w);
    if (tmp_n == 0) tmp_n = platform.getCurrentDirectory(tmp_w.len, &tmp_w);
    try t.expect(tmp_n > 0 and tmp_n < tmp_w.len);
    const tmp8 = try utf16ToUtf8Alloc(a, tmp_w[0..tmp_n]);
    defer a.free(tmp8);
    var tmp_base = tmp8;
    while (tmp_base.len > 3 and (tmp_base[tmp_base.len - 1] == '\\' or tmp_base[tmp_base.len - 1] == '/')) {
        tmp_base = tmp_base[0 .. tmp_base.len - 1];
    }

    const root = try std.fmt.allocPrint(a, "{s}\\focusz_depth_trunc_{d}", .{ tmp_base, platform.currentProcessId() });
    defer a.free(root);
    const lvl1 = try std.fmt.allocPrint(a, "{s}\\lvl1", .{root});
    defer a.free(lvl1);
    const lvl2 = try std.fmt.allocPrint(a, "{s}\\lvl2", .{lvl1});
    defer a.free(lvl2);
    const deep_file = try std.fmt.allocPrint(a, "{s}\\deep.zig", .{lvl2});
    defer a.free(deep_file);
    const top_file = try std.fmt.allocPrint(a, "{s}\\top.zig", .{root});
    defer a.free(top_file);
    const gi_file = try std.fmt.allocPrint(a, "{s}\\.gitignore", .{root});
    defer a.free(gi_file);

    var b0: [512:0]u16 = @splat(0);
    var b1: [512:0]u16 = @splat(0);
    _ = platform.createDirectory(toWBuf(root, &b0));
    _ = platform.createDirectory(toWBuf(lvl1, &b0));
    _ = platform.createDirectory(toWBuf(lvl2, &b0));
    defer {
        _ = platform.deleteFile(toWBuf(deep_file, &b0));
        _ = platform.deleteFile(toWBuf(top_file, &b0));
        _ = platform.deleteFile(toWBuf(gi_file, &b0));
        _ = platform.removeDirectory(toWBuf(lvl2, &b0));
        _ = platform.removeDirectory(toWBuf(lvl1, &b0));
        _ = platform.removeDirectory(toWBuf(root, &b0));
    }
    try t.expect(platform.writeSmallFile(toWBuf(top_file, &b0), "pub const a = 1;\n"));
    try t.expect(platform.writeSmallFile(toWBuf(deep_file, &b0), "pub const b = 2;\n"));

    // max_depth = 1 visits root (depth=1) and lvl1 (depth=0), sees unignored lvl2 -> truncated = true!
    const shallow = try listFilesWithOptions(a, toWBuf(root, &b1), .{
        .max_depth = 1,
        .respect_gitignore = true,
        .strip_ext_prefix = true,
    });
    defer {
        for (shallow.files) |p| a.free(p);
        if (shallow.files.len > 0) a.free(shallow.files);
    }
    try t.expect(shallow.truncated);
    try t.expectEqual(@as(usize, 1), shallow.files.len);

    // max_depth = 2 descends into lvl2 -> truncated = false and finds both files!
    const full = try listFilesWithOptions(a, toWBuf(root, &b1), .{
        .max_depth = 2,
        .respect_gitignore = true,
        .strip_ext_prefix = true,
    });
    defer {
        for (full.files) |p| a.free(p);
        if (full.files.len > 0) a.free(full.files);
    }
    try t.expect(!full.truncated);
    try t.expectEqual(@as(usize, 2), full.files.len);

    // When lvl1 is gitignored, max_depth = 0 must NOT flag truncated!
    try t.expect(platform.writeSmallFile(toWBuf(gi_file, &b0), "lvl[0-9]/\n"));
    const ignored_only = try listFilesWithOptions(a, toWBuf(root, &b1), .{
        .max_depth = 0,
        .respect_gitignore = true,
        .strip_ext_prefix = true,
    });
    defer {
        for (ignored_only.files) |p| a.free(p);
        if (ignored_only.files.len > 0) a.free(ignored_only.files);
    }
    try t.expect(!ignored_only.truncated);
}
