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

/// Recursively list files under a directory. Returned paths are UTF-8 and
/// INCLUDE the root prefix (not relative). Skips .git / .zig-cache /
/// zig-out / node_modules. Max depth 4 (children + 3 levels below).
/// The root gets an extended-length prefix so deep trees don't hit the
/// 260-char MAX_PATH limit of FindFirstFileW .
pub fn listFilesRecursive(allocator: Allocator, root_w: [*:0]const u16, depth: u32) ![][]u8 {
    var list = std.ArrayList([]u8).empty;

    // Extended-length root (double-backslash ? double-backslash D: ...) applied once
    // at entry, so deep trees don't hit the 260-char MAX_PATH limit of
    // FindFirstFileW .
    const root_len_in = std.mem.len(root_w);
    var ext_buf: [1100:0]u16 = undefined;
    var eff_root: [*:0]const u16 = root_w;
    var root_len = root_len_in;
    const already_ext = root_len_in > 4 and root_w[0] == '\\' and root_w[1] == '\\' and root_w[2] == '?' and root_w[3] == '\\';
    if (!already_ext and root_len_in > 0 and root_len_in + 8 < ext_buf.len) {
        const pfx = [_]u16{ '\\', '\\', '?', '\\' };
        @memcpy(ext_buf[0..4], &pfx);
        @memcpy(ext_buf[4 .. 4 + root_len_in], root_w[0..root_len_in]);
        ext_buf[4 + root_len_in] = 0;
        eff_root = @ptrCast(&ext_buf);
        root_len = 4 + root_len_in;
    }

    // Search pattern: root BACKSLASH * (heap when the extended path outgrows the stack buffer)
    var pat_heap: ?[]u16 = null;
    defer if (pat_heap) |b| allocator.free(b);
    var pat_stack: [512]u16 = undefined;
    const pat_buf: []u16 = if (root_len + 3 > pat_stack.len) blk: {
        const b = allocator.alloc(u16, root_len + 3) catch return list.toOwnedSlice(allocator);
        pat_heap = b;
        break :blk b;
    } else pat_stack[0 .. root_len + 3];
    @memcpy(pat_buf[0..root_len], eff_root[0..root_len]);
    pat_buf[root_len] = '\\';
    pat_buf[root_len + 1] = '*';
    pat_buf[root_len + 2] = 0;

    var find_data: w.WIN32_FIND_DATAW = undefined;
    const handle = platform.findFirstFile(@ptrCast(pat_buf.ptr), &find_data);
    if (handle == w.INVALID_HANDLE_VALUE) return list.toOwnedSlice(allocator);
    defer _ = platform.findClose(handle);

    while (true) {
        const name = find_data.cFileName[0..wcsLen(&find_data.cFileName)];
        const is_dir = (find_data.dwFileAttributes & w.FILE_ATTRIBUTE_DIRECTORY) != 0;
        const is_dot = std.mem.eql(u16, name, &.{'.'}) or std.mem.eql(u16, name, &.{ '.', '.' });

        if (!is_dot) {
            // build child path: root BACKSLASH name
            const child = try allocator.alloc(u16, root_len + 1 + name.len + 1);
            @memcpy(child[0..root_len], eff_root[0..root_len]);
            child[root_len] = '\\';
            @memcpy(child[root_len + 1 .. root_len + 1 + name.len], name);
            child[root_len + 1 + name.len] = 0;

            if (is_dir) {
                if (depth > 0 and !skipDir(name)) {
                    const sub = try listFilesRecursive(allocator, @ptrCast(child.ptr), depth - 1);
                    // appendSlice copies the POINTERS, so the string ownership
                    // moves into list; only the slice array itself is freed here.
                    try list.appendSlice(allocator, sub);
                    allocator.free(sub);
                }
            } else {
                // convert child to a UTF-8 path (root prefix included)
                const utf8 = try utf16ToUtf8Alloc(allocator, child[0 .. root_len + 1 + name.len]);
                try list.append(allocator, utf8);
            }
            allocator.free(child);
        }

        if (platform.findNextFile(handle, &find_data) == 0) break;
    }
    return list.toOwnedSlice(allocator);
}

fn wcsLen(s: [*]const u16) usize {
    var n: usize = 0;
    while (s[n] != 0) n += 1;
    return n;
}

fn skipDir(name: []const u16) bool {
    const skip_names = [_][]const u16{ &.{ '.', 'g', 'i', 't' }, &.{ '.', 'z', 'i', 'g', '-', 'c', 'a', 'c', 'h', 'e' }, &.{ 'z', 'i', 'g', '-', 'o', 'u', 't' }, &.{ 'n', 'o', 'd', 'e', '_', 'm', 'o', 'd', 'u', 'l', 'e', 's' } };
    for (skip_names) |sn| {
        if (std.mem.eql(u16, name, sn)) return true;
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
