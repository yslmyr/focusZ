// finder / workspace search (focus's finder model).
const std = @import("std");
const file_io = @import("file_io.zig");
const commands = @import("commands.zig");
const wchar = @import("wchar.zig");
const palette = @import("palette.zig");
const build = @import("build_system.zig");
const regex = @import("regex.zig");
const app_mod = @import("app.zig");

const App = app_mod.App;
const SearchFile = app_mod.SearchFile;
const w = @import("c.zig").w;
const i18n = @import("i18n.zig");
const platform = @import("platform/mod.zig");

const viewport = @import("viewport.zig");
const PaneRect = viewport.PaneRect;

const afterEdit = @import("editor_manager.zig").afterEdit;
const clampScroll = @import("viewport.zig").clampScroll;
const fileSize = @import("platform/mod.zig").fileSize;
const openFile = @import("editor_manager.zig").openFile;
const visibleRows = @import("viewport.zig").visibleRows;
pub fn isBinaryExt(path: []const u8) bool {
    const exts = [_][]const u8{ ".exe", ".dll", ".obj", ".lib", ".pdb", ".png", ".jpg", ".ttf", ".otf", ".ico", ".zip", ".pdf", ".bin", ".res", ".exp", ".rels", ".psd", ".so", ".dylib" };
    for (exts) |e| {
        if (std.ascii.endsWithIgnoreCase(path, e)) return true;
    }
    return false;
}

pub fn looksBinary(content: []const u8) bool {
    const n = @min(content.len, 8192);
    for (content[0..n]) |b| {
        if (b == 0) return true;
    }
    return false;
}

const cache_max_bytes: usize = 64 * 1024 * 1024;
const cache_max_files: usize = 4096;
const cache_budget_ms: u64 = 120;

fn searchPathsEqual(a_path: []const u8, b_path: []const u8) bool {
    var sa = a_path;
    var sb = b_path;
    if (!std.mem.startsWith(u8, sa, "\\\\?\\UNC\\") and std.mem.startsWith(u8, sa, "\\\\?\\")) sa = sa[4..];
    if (!std.mem.startsWith(u8, sb, "\\\\?\\UNC\\") and std.mem.startsWith(u8, sb, "\\\\?\\")) sb = sb[4..];
    if (sa.len != sb.len) return false;
    for (sa, sb) |ca, cb| {
        const na = if (ca == '/') '\\' else std.ascii.toLower(ca);
        const nb = if (cb == '/') '\\' else std.ascii.toLower(cb);
        if (na != nb) return false;
    }
    return true;
}

/// Load the search snapshot once per session. OPEN BUFFERS contribute their
/// IN-MEMORY content (focus's model: search runs over open buffers, so
/// unsaved edits are visible and line numbers match what you see); files
/// not open are read from disk under a wall-clock and count budget (P1-7).
pub fn buildSearchCache(a: *App) void {
    freeSearchCache(a);
    const alloc = a.allocator;
    var list = std.ArrayList(SearchFile).empty;
    var wbuf: [1024:0]u16 = @splat(0);
    var total: usize = 0;

    // 1) open buffers: live in-memory content wins (P3-14: deduplicate by
    // *Buffer pointer and case-insensitive path so split panes appear once).
    for (a.workspace.slots.items, 0..) |slot, si| {
        const path = slot.path orelse continue; // untitled has no jump target
        var dup = false;
        for (a.workspace.slots.items[0..si]) |prev| {
            const pp = prev.path orelse continue;
            if (prev.buffer == slot.buffer or searchPathsEqual(pp, path)) {
                dup = true;
                break;
            }
        }
        if (dup) continue;
        if (isBinaryExt(path)) continue;
        const buf = slot.buffer;
        if (buf.len == 0) continue;
        const content = alloc.alloc(u8, buf.len) catch continue;
        _ = buf.copyRange(0, buf.len, content);
        total += content.len;
        list.append(alloc, .{ .path = path, .content = content, .kind = .file }) catch {
            alloc.free(content);
            break;
        };
    }

    // 1b) the build panel's output (report step #4, the cheap half of
    // focus's "the panel IS a buffer/editor"): it becomes one searchable
    // pseudo-file of kind .build named "[Build] <name>", so matches route
    // through onSearchPick's build branch instead of openFile. The bytes
    // are DUPED: a build running while the palette is open keeps streaming
    // into a.build.out, whose appendSlice reallocs — a borrowed pointer
    // would dangle mid-session (adversarial review of step #4, P0-2).
    if (a.build.text.len > 0) {
        const vname = alloc.print("[Build] {s}", .{a.build.name}) catch null;
        const vcontent = alloc.dupe(u8, a.build.text) catch null;
        if (vname != null and vcontent != null) {
            total += vcontent.?.len;
            list.append(alloc, .{ .path = vname.?, .content = vcontent.?, .kind = .build }) catch {
                alloc.free(vname.?);
                alloc.free(vcontent.?);
            };
        } else {
            if (vname) |vn| alloc.free(vn);
            if (vcontent) |vc| alloc.free(vc);
        }
    }

    // 2) remaining workspace files from disk, bounded by wall-clock budget,
    // file count, and byte cap so Ctrl+Shift+F never freezes the UI thread (P1-7).
    const freq = viewport.qpcFreqCached(a);
    const start_qpc = viewport.qpcNow();
    const budget_ticks: u64 = if (freq > 0) (freq * cache_budget_ms) / 1000 else 0;
    var disk_checked: usize = 0;
    var disk_loaded: usize = 0;

    outer: for (a.search.file_list) |path| {
        if (disk_loaded >= cache_max_files) break :outer;
        disk_checked += 1;
        if (budget_ticks > 0 and (disk_checked & 31) == 0) {
            if (viewport.qpcNow() -| start_qpc >= budget_ticks) break :outer;
        }
        // skip files already covered by an open buffer above (P2-10: case-insensitive)
        var already = false;
        for (a.workspace.slots.items) |slot| {
            if (slot.path) |op| {
                if (searchPathsEqual(op, path)) {
                    already = true;
                    break;
                }
            }
        }
        if (already) continue;
        if (isBinaryExt(path)) continue;
        _ = wchar.toUtf16Z(wbuf[0..], path) catch continue;
        if (fileSize(@ptrCast(&wbuf)) > 512 * 1024) continue; // skip huge files
        const content = file_io.loadFile(alloc, @ptrCast(&wbuf)) catch continue;
        if (looksBinary(content)) {
            alloc.free(content);
            continue;
        }
        total += content.len;
        list.append(alloc, .{ .path = path, .content = content, .kind = .file }) catch {
            alloc.free(content);
            break :outer;
        };
        disk_loaded += 1;
        if (total > cache_max_bytes) break :outer; // 64MB safety cap
    }
    a.search.cache = list.toOwnedSlice(alloc) catch blk: {
        for (list.items) |sf| {
            if (sf.kind == .build) alloc.free(sf.path);
            alloc.free(sf.content);
        }
        list.deinit(alloc);
        break :blk &.{};
    };
}

pub fn freeSearchCache(a: *App) void {
    // Everything is owned now (the build entry's bytes are a private dupe
    // since the step-#4 review): path and content free symmetrically. The
    // file entries' PATHS are borrowed from a.search.file_list — only the
    // content is ours.
    for (a.search.cache) |sf| {
        if (sf.kind == .build) a.allocator.free(sf.path);
        a.allocator.free(sf.content);
    }
    if (a.search.cache.len > 0) a.allocator.free(a.search.cache);
    a.search.cache = &.{};
    a.search.arena_len = 0;
}

pub fn arenaPut(a: *App, s: []const u8) ?[]const u8 {
    const cap = 160;
    const n = wchar.truncateUtf8(s, cap);
    if (a.search.arena_len + n > a.search.arena.len) return null;
    const start_at = a.search.arena_len;
    @memcpy(a.search.arena[start_at..][0..n], s[0..n]);
    a.search.arena_len += n;
    return a.search.arena[start_at..][0..n];
}

pub fn lowerAscii(dst: []u8, src: []const u8) usize {
    const n = @min(dst.len, src.len);
    for (src[0..n], 0..) |ch, i| dst[i] = std.ascii.toLower(ch);
    return n;
}

pub fn isWordChar(ch: u8) bool {
    return std.ascii.isAlphanumeric(ch) or ch == '_';
}

/// Whole-word check: the bytes around the match must not be word chars.
pub fn isWholeWord(line: []const u8, pos: usize, needle_len: usize) bool {
    if (pos > 0 and isWordChar(line[pos - 1])) return false;
    const after = pos + needle_len;
    if (after < line.len and isWordChar(line[after])) return false;
    return true;
}

/// Zero-allocation ASCII case-insensitive substring search. `needle_lower`
/// must already have all ASCII letters lowercased.
pub fn indexOfAsciiIgnoreCase(haystack: []const u8, needle_lower: []const u8) ?usize {
    if (needle_lower.len == 0) return 0;
    if (needle_lower.len > haystack.len) return null;
    const limit = haystack.len - needle_lower.len;
    const first_lo = needle_lower[0];
    const first_is_alpha = first_lo >= 'a' and first_lo <= 'z';

    var i: usize = 0;
    while (i <= limit) {
        if (!first_is_alpha) {
            i = std.mem.findScalarPos(u8, haystack[0 .. limit + 1], i, first_lo) orelse return null;
        } else {
            while (i <= limit and (haystack[i] | 0x20) != first_lo) : (i += 1) {}
            if (i > limit) return null;
        }
        var j: usize = 1;
        while (j < needle_lower.len) : (j += 1) {
            if (std.ascii.toLower(haystack[i + j]) != needle_lower[j]) break;
        }
        if (j == needle_lower.len) return i;
        i += 1;
    }
    return null;
}

/// Live workspace search over the in-memory cache. Fills up to
/// out.len result rows (one per matching line); total_matches counts
/// every occurrence (focus lists lines, counts hits).
pub fn runSearch(
    a: *App,
    query: []const u8,
    case_sensitive: bool,
    whole_word: bool,
    use_regex: bool,
    out: *[palette.max_results]palette.SearchResult,
    total_matches: *usize,
) usize {
    a.search.arena_len = 0;
    a.search.truncated = false;
    total_matches.* = 0;
    if (query.len == 0) return 0;

    // Needle sized to the query (the old [128] buffer silently
    // truncated longer search terms).
    var needle_stack: [256]u8 = undefined;
    var needle_heap: ?[]u8 = null;
    defer if (needle_heap) |h| a.allocator.free(h);
    const needle_l: []const u8 = blk: {
        if (query.len <= needle_stack.len) {
            if (case_sensitive) break :blk query;
            const n = lowerAscii(&needle_stack, query);
            break :blk needle_stack[0..n];
        }
        const h = a.allocator.alloc(u8, query.len) catch return 0;
        needle_heap = h;
        if (case_sensitive) {
            @memcpy(h, query);
            break :blk h;
        }
        break :blk h[0..lowerAscii(h, query)];
    };
    if (needle_l.len == 0) return 0;

    var count: usize = 0;

    // regex mode: compile once (smart-case fold), scan with the engine
    if (use_regex) {
        var re = regex.compile(a.allocator, query, !case_sensitive) catch return 0;
        defer re.deinit();
        outer_re: for (a.search.cache) |sf| {
            var it = std.mem.splitScalar(u8, sf.content, '\n');
            var line_no: usize = 0;
            while (it.next()) |line| {
                line_no += 1;
                var from: usize = 0;
                var line_matched = false;
                while (from <= line.len) {
                    const m = re.find(line, from) orelse break;
                    if (m.end == m.start) {
                        // P3-2: advance past 1 UTF-8 codepoint on empty matches
                        // instead of abandoning the rest of the line.
                        const pos = @max(from, m.start);
                        if (pos >= line.len) break;
                        const step = std.unicode.utf8ByteSequenceLength(line[pos]) catch 1;
                        from = @min(line.len, pos + step);
                        continue;
                    }
                    if (!whole_word or isWholeWord(line, m.start, m.end - m.start)) {
                        total_matches.* += 1;
                        if (!line_matched) {
                            line_matched = true;
                            if (count < out.len) {
                                var s: usize = 0;
                                while (s < line.len and (line[s] == ' ' or line[s] == '\t')) s += 1;
                                const text = arenaPut(a, line[s..]) orelse break :outer_re;
                                out[count] = .{ .file = sf.path, .line = line_no, .text = text, .kind = sf.kind };
                                count += 1;
                            }
                        }
                    }
                    from = m.end;
                }
                if (re.last_exhausted) a.search.truncated = true; // H6c: no silent misses
            }
        }
        return count;
    }

    outer: for (a.search.cache) |sf| {
        var it = std.mem.splitScalar(u8, sf.content, '\n');
        var line_no: usize = 0;
        while (it.next()) |line| {
            line_no += 1;
            // find every occurrence in this line without copying or heap-allocating (P1-7)
            var pos: usize = 0;
            var line_matched = false;
            while (pos <= line.len) {
                const hay = line[pos..];
                const rel = (if (case_sensitive)
                    std.mem.indexOf(u8, hay, needle_l)
                else
                    indexOfAsciiIgnoreCase(hay, needle_l)) orelse break;
                const at = pos + rel;
                if (!whole_word or isWholeWord(line, at, needle_l.len)) {
                    total_matches.* += 1;
                    if (!line_matched) {
                        line_matched = true;
                        if (count < out.len) {
                            var s: usize = 0;
                            while (s < line.len and (line[s] == ' ' or line[s] == '\t')) s += 1;
                            const text = arenaPut(a, line[s..]) orelse break :outer;
                            out[count] = .{ .file = sf.path, .line = line_no, .text = text, .kind = sf.kind };
                            count += 1;
                        }
                    }
                }
                pos = at + needle_l.len;
                if (needle_l.len == 0) break;
            }
        }
    }
    return count;
}

/// focus-style: snapshot the workspace into memory, then open the live search.
pub fn openSearchPalette(a: *App) void {
    if (!fileListMatchesCurrentRoot(a) or a.search.file_list_stale) {
        refreshFileList(
            a,
        ) catch |err| {
            platform.trace("openSearchPalette refreshFileList failed: {}", .{err});
            a.notify.push(i18n.t(.n_refresh_failed));
        };
    }
    buildSearchCache(
        a,
    );
    a.palette.open(.search);
}

pub fn onSearchPick(a: *App, res: palette.SearchResult) void {
    // Build-output matches: show the panel and reset the error cursor —
    // there is no file to open. Kind FLAG, not a string compare: by the
    // time the pick runs, the palette has closed and freed the cache —
    // res.file may be dangling, but res.kind was copied by value
    // (adversarial review of step #4, P0-1).
    if (res.kind == .build) {
        a.build.visible = true;
        @import("app.zig").invalidate(a, a.window.hwnd);
        return;
    }
    // Anchor BEFORE openFile: the pick's return anchor is where the user
    // CAME FROM (this file's line) — anchoring after the switch would
    // record the target file's old caret (step-#5 review P1-1).
    @import("history.zig").pushCurrentBeforeJump(a);
    openFile(a, res.file) catch |err| {
        platform.trace("search openFile failed: {}", .{err});
        a.notify.push(i18n.t(.n_open_failed));
        return;
    };
    // belt & braces: re-assert activation AND focus on the editor
    if (a.window.hwnd != null) {
        _ = platform.setForegroundWindow(a.window.hwnd);
        _ = platform.setFocus(a.window.hwnd);
    }
    const line = @min(res.line -| 1, a.workspace.buffer.lineCount() -| 1);
    a.workspace.editor.setSinglePos(a.workspace.buffer.lineColToByte(line, 0));
    const rows = visibleRows(
        a,
    );
    a.workspace.editor.viewport.scroll_line = line -| (rows / 2);
    a.workspace.editor.viewport.scroll_x = 0;
    clampScroll(
        a,
    );
    if (a.window.hwnd != null) {
        _ = platform.setFocus(a.window.hwnd);
        afterEdit(a, a.window.hwnd); // updates title + repaints
    }
}

/// Moved to app.zig beside the Search state it reads (A5); re-exported.
pub const displayPath = app_mod.displayPath;

const finder_max_depth: u32 = 8;

/// Release the cached file list and clear any borrowed search-cache / palette slices.
pub fn freeFileList(a: *App) void {
    if (a.palette.file_list.ptr == a.search.file_list.ptr) {
        a.palette.file_list = &.{};
    }
    if (a.palette.file_list_root.ptr == a.search.file_list_root.ptr) {
        a.palette.file_list_root = &.{};
    }
    // SearchFile (.kind == .file) borrows path slices from a.search.file_list.
    freeSearchCache(a);
    if (a.search.file_list_arena) |*arena| {
        arena.deinit();
        a.search.file_list_arena = null;
    }
    a.search.file_list = &.{};
    a.search.file_list_root = &.{};
    a.search.file_list_valid = false;
    a.search.file_list_truncated = false;
}

/// Cancel and join any in-flight background file index worker, dropping unconsumed output.
pub fn joinFileIndexWorker(a: *App) void {
    a.search.indexer.cancel.store(true, .release);
    if (a.search.indexer.thread) |t| {
        t.join();
        a.search.indexer.thread = null;
    }
    if (a.search.indexer.result_arena) |*arena| {
        arena.deinit();
        a.search.indexer.result_arena = null;
    }
    a.search.indexer.result_files = &.{};
    a.search.indexer.result_root = &.{};
    a.search.indexer.result_truncated = false;
    a.search.indexer.done.store(false, .release);
    a.search.indexing = false;
    a.palette.files_loading = false;
}

/// Stop background indexing and free all indexed file-list / search-cache allocations.
pub fn cleanupFileIndex(a: *App) void {
    joinFileIndexWorker(a);
    freeFileList(a);
}

fn formatRootUtf8(alloc: std.mem.Allocator, root_w: []const u16) ![]u8 {
    const tmp = try alloc.alloc(u8, root_w.len * 3 + 2);
    errdefer alloc.free(tmp);
    var m: usize = 0;
    for (root_w) |cp| {
        m += wchar.encodeOrFffd(cp, tmp[m..]);
    }
    if (m == 0 or (tmp[m - 1] != '\\' and tmp[m - 1] != '/')) {
        tmp[m] = '\\';
        m += 1;
    }
    const exact = try alloc.dupe(u8, tmp[0..m]);
    alloc.free(tmp);
    return exact;
}

/// Resolve the project/workspace root into `root_w` using focus-style precedence:
/// explicit `project_root` > active file's dir > cwd, then walk up to marker.
pub fn resolveFileListRoot(a: *App, root_w: *[1024]u16) !usize {
    var root_len: usize = 0;

    // 0) explicit project root (switch_to_project / add_project) wins outright
    if (a.layout.project_root) |pr| {
        root_len = wchar.toUtf16Z(root_w[0..], pr) catch return error.BadProjectRoot;
    }
    if (root_len == 0) {
        // 1) current file's directory when available
        if (a.workspace.slots.items.len > 0) {
            if (a.workspace.slots.items[a.workspace.active].path) |fp| {
                root_len = dirOfPath(fp, root_w);
            }
        }
        // 2) cwd fallback
        if (root_len == 0) {
            const n = platform.getCurrentDirectory(root_w.len, @ptrCast(root_w));
            if (n == 0 or n >= root_w.len) return error.GetCwdFailed;
            root_len = n;
        }
    }
    root_w[root_len] = 0;

    // 3) walk up to the nearest PROJECT ROOT (a directory with a marker
    // like .git / build_system.zig / focus-config); fall back to the original
    // root when no marker exists up to the drive root.
    const orig_len = root_len;
    if (a.layout.project_root == null and !hasProjectMarker(root_w, root_len)) {
        while (parentDir(root_w, &root_len)) {
            root_w[root_len] = 0;
            if (hasProjectMarker(root_w, root_len)) break;
        }
        if (root_len <= 2) {
            root_len = orig_len; // no marker anywhere: keep the original root
            root_w[root_len] = 0;
        }
    }
    while (root_len > 3 and (root_w[root_len - 1] == '\\' or root_w[root_len - 1] == '/')) {
        root_len -= 1;
        root_w[root_len] = 0;
    }
    return root_len;
}

pub fn fileListMatchesCurrentRoot(a: *App) bool {
    if (!a.search.file_list_valid) return false;
    var root_w: [1024]u16 = @splat(0);
    const root_len = resolveFileListRoot(a, &root_w) catch return false;
    var buf: [4096]u8 = undefined;
    var m: usize = 0;
    for (root_w[0..root_len]) |cp| {
        if (m + 4 >= buf.len) return false;
        m += wchar.encodeOrFffd(cp, buf[m..]);
    }
    if (m == 0 or (buf[m - 1] != '\\' and buf[m - 1] != '/')) {
        buf[m] = '\\';
        m += 1;
    }
    const expected = buf[0..m];
    return std.ascii.eqlIgnoreCase(expected, a.search.file_list_root);
}

pub fn indexerMatchesCurrentRoot(a: *App) bool {
    if (!a.search.indexing) return false;
    var root_w: [1024]u16 = @splat(0);
    const root_len = resolveFileListRoot(a, &root_w) catch return false;
    const wlen = a.search.indexer.root_w_len;
    if (root_len != wlen) return false;
    for (root_w[0..root_len], a.search.indexer.root_w[0..wlen]) |cu, wu| {
        const cl = if (cu <= 0x7F) std.ascii.toLower(@as(u8, @intCast(cu))) else 0;
        const wl = if (wu <= 0x7F) std.ascii.toLower(@as(u8, @intCast(wu))) else 0;
        if (cu <= 0x7F and wu <= 0x7F) {
            if (cl != wl) return false;
        } else if (cu != wu) {
            return false;
        }
    }
    return true;
}

/// Synchronously enumerate workspace files (respecting `.gitignore`, reparse guards,
/// and hard file/directory bounds) into `a.search.file_list_arena`.
pub fn refreshFileList(a: *App) !void {
    joinFileIndexWorker(a);

    var root_w: [1024]u16 = @splat(0);
    const root_len = try resolveFileListRoot(a, &root_w);

    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    errdefer arena.deinit();
    const aa = arena.allocator();

    const scan = try file_io.listFilesWithOptions(aa, @ptrCast(&root_w), .{
        .max_depth = finder_max_depth,
        .max_files = file_io.default_max_files,
        .max_dirs = file_io.default_max_dirs,
        .respect_gitignore = true,
        .strip_ext_prefix = true,
    });
    const root_utf8 = try formatRootUtf8(aa, root_w[0..root_len]);

    freeFileList(a);
    a.search.file_list_arena = arena;
    a.search.file_list = scan.files;
    a.search.file_list_root = root_utf8;
    a.search.file_list_valid = true;
    a.search.file_list_stale = false;
    a.search.file_list_truncated = scan.truncated;
    a.search.indexing = false;
    a.palette.file_list = a.search.file_list;
    a.palette.file_list_root = a.search.file_list_root;
    a.palette.files_loading = false;
}

fn fileIndexWorkerMain(wkr: *app_mod.FileIndexWorker) void {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    const scan = file_io.listFilesWithOptions(arena.allocator(), @ptrCast(&wkr.root_w), .{
        .max_depth = finder_max_depth,
        .max_files = file_io.default_max_files,
        .max_dirs = file_io.default_max_dirs,
        .respect_gitignore = true,
        .strip_ext_prefix = true,
        .cancel = &wkr.cancel,
    }) catch {
        arena.deinit();
        wkr.done.store(true, .release);
        if (wkr.hwnd != null) _ = platform.postMessage(wkr.hwnd, app_mod.WM_APP_FILES_DONE, @intCast(wkr.generation), 0);
        return;
    };

    if (scan.cancelled or wkr.cancel.load(.acquire)) {
        arena.deinit();
        wkr.done.store(true, .release);
        return;
    }

    const root_utf8 = formatRootUtf8(arena.allocator(), wkr.root_w[0..wkr.root_w_len]) catch {
        arena.deinit();
        wkr.done.store(true, .release);
        if (wkr.hwnd != null) _ = platform.postMessage(wkr.hwnd, app_mod.WM_APP_FILES_DONE, @intCast(wkr.generation), 0);
        return;
    };

    wkr.result_arena = arena;
    wkr.result_files = scan.files;
    wkr.result_root = root_utf8;
    wkr.result_truncated = scan.truncated;
    wkr.done.store(true, .release);
    if (wkr.hwnd != null) {
        _ = platform.postMessage(wkr.hwnd, app_mod.WM_APP_FILES_DONE, @intCast(wkr.generation), 0);
    }
}

/// Start indexing workspace files on a worker thread (non-blocking).
/// Headless tests (`hwnd == null`) fall back to synchronous indexing.
pub fn startRefreshFileListAsync(a: *App, clear_existing: bool) void {
    if (a.window.hwnd == null) {
        refreshFileList(a) catch |err| {
            platform.trace("startRefreshFileListAsync sync fallback failed: {}", .{err});
            if (clear_existing) freeFileList(a);
        };
        return;
    }

    var root_w: [1024]u16 = @splat(0);
    const root_len = resolveFileListRoot(a, &root_w) catch |err| {
        platform.trace("startRefreshFileListAsync resolve root failed: {}", .{err});
        if (clear_existing) freeFileList(a);
        return;
    };

    joinFileIndexWorker(a);
    if (clear_existing) freeFileList(a);

    a.search.index_gen +%= 1;
    if (a.search.index_gen == 0) a.search.index_gen = 1;

    a.search.indexer.cancel.store(false, .release);
    a.search.indexer.done.store(false, .release);
    a.search.indexer.generation = a.search.index_gen;
    a.search.indexer.root_w = @splat(0);
    @memcpy(a.search.indexer.root_w[0..root_len], root_w[0..root_len]);
    a.search.indexer.root_w_len = root_len;
    a.search.indexer.hwnd = a.window.hwnd;
    a.search.indexer.result_arena = null;
    a.search.indexer.result_files = &.{};
    a.search.indexer.result_root = &.{};
    a.search.indexer.result_truncated = false;

    a.search.indexing = true;
    a.search.file_list_stale = false;
    a.palette.files_loading = true;

    a.search.indexer.thread = std.Thread.spawn(.{}, fileIndexWorkerMain, .{&a.search.indexer}) catch |err| {
        platform.trace("startRefreshFileListAsync spawn failed: {}", .{err});
        a.search.indexing = false;
        a.palette.files_loading = false;
        refreshFileList(a) catch {};
        return;
    };
}

/// Consume completed background file index output on the UI thread.
pub fn finishAsyncFileIndex(a: *App, msg_gen: u64) void {
    if (msg_gen != 0 and msg_gen != a.search.index_gen) return;
    if (!a.search.indexer.done.load(.acquire)) return;
    if (a.search.indexer.thread) |t| {
        t.join();
        a.search.indexer.thread = null;
    }

    var res_arena = a.search.indexer.result_arena;
    const res_files = a.search.indexer.result_files;
    const res_root = a.search.indexer.result_root;
    const res_trunc = a.search.indexer.result_truncated;
    const stale_gen = (a.search.indexer.generation != a.search.index_gen) or a.search.indexer.cancel.load(.acquire);

    a.search.indexer.result_arena = null;
    a.search.indexer.result_files = &.{};
    a.search.indexer.result_root = &.{};
    a.search.indexer.result_truncated = false;
    a.search.indexer.done.store(false, .release);

    if (stale_gen) {
        if (res_arena) |*ar| ar.deinit();
        return;
    }

    a.search.indexing = false;
    if (res_arena) |ar| {
        freeFileList(a);
        a.search.file_list_arena = ar;
        a.search.file_list = res_files;
        a.search.file_list_root = res_root;
        a.search.file_list_valid = true;
        a.search.file_list_stale = false;
        a.search.file_list_truncated = res_trunc;
    }
    a.palette.file_list = a.search.file_list;
    a.palette.file_list_root = a.search.file_list_root;
    a.palette.files_loading = false;
    if (a.palette.visible and a.palette.mode == .files) {
        a.palette.onFilesUpdated();
    }
}

/// Resolve the directory part of a path into wbuf (UTF-16, absolute).
/// Returns the length written; 0 on failure. Relative paths resolve
/// against the cwd.
pub fn dirOfPath(path: []const u8, wbuf: *[1024]u16) usize {
    const is_abs = path.len >= 3 and path[1] == ':' or (path.len >= 1 and (path[0] == '\\' or path[0] == '/'));
    var dir_end: usize = path.len;
    if (std.mem.lastIndexOfScalar(u8, path, '\\')) |i| {
        dir_end = i;
    } else if (std.mem.lastIndexOfScalar(u8, path, '/')) |i| {
        dir_end = i;
    } else if (!is_abs) {
        dir_end = 0;
    }
    if (!is_abs) {
        // cwd + sep + dirname(part)
        const n = platform.getCurrentDirectory(wbuf.len, @ptrCast(wbuf));
        if (n == 0 or n >= wbuf.len) return 0;
        if (dir_end == 0) {
            wbuf[n] = 0;
            return n;
        }
        if (n + 1 >= wbuf.len) return 0;
        wbuf[n] = '\\';
        const sub = wchar.toUtf16Z(wbuf[n + 1 ..], path[0..dir_end]) catch return 0;
        return n + 1 + sub;
    }
    // absolute: copy up to last separator
    if (dir_end == 0) return 0;
    return wchar.toUtf16Z(wbuf[0..], path[0..dir_end]) catch 0;
}

/// Does the directory contain a project marker?
pub fn hasProjectMarker(wbuf: *[1024]u16, len: usize) bool {
    if (len >= wbuf.len) return false;
    const markers = [_][]const u8{ ".git", "build_system.zig", "build.zig.zon", "focus-config", ".focus-config", "package.json", ".svn", "Makefile", "CMakeLists.txt" };
    var probe: [1024 + 32]u16 = @splat(0);
    @memcpy(probe[0..len], wbuf[0..len]);
    for (markers) |mk| {
        probe[len] = '\\';
        var m = len + 1;
        for (mk) |ch| {
            probe[m] = ch;
            m += 1;
        }
        probe[m] = 0;
        const attrs = platform.getFileAttributes(@ptrCast(&probe));
        if (attrs != w.INVALID_FILE_ATTRIBUTES) return true;
    }
    return false;
}

/// Strip the last path segment in place; false when already at a drive root.
pub fn parentDir(wbuf: *[1024]u16, len: *usize) bool {
    if (len.* == 0) return false;
    var i = @min(len.*, wbuf.len - 1);
    while (i > 0 and wbuf[i] != '\\' and wbuf[i] != '/') i -= 1;
    if (i <= 2) return false; // "C:\"
    // avoid trailing separator
    var new_len = i;
    while (new_len > 2 and wbuf[new_len - 1] == '\\') new_len -= 1;
    if (new_len <= 2) return false;
    len.* = new_len;
    return true;
}

pub fn appendUtf8(alloc: std.mem.Allocator, list: *std.ArrayList([]const u8), wstr: []const u16) !void {
    const out = try wchar.utf16LeToUtf8AllocExact(alloc, wstr);
    errdefer alloc.free(out);
    try list.append(alloc, out);
}

test "onSearchPick openFile failure does not move cursor in unrelated active buffer" {
    const t = std.testing;
    const Buffer = @import("buffer.zig").Buffer;
    const Editor = @import("editor.zig").Editor;

    var buf = try Buffer.init(t.allocator, "line0\nline1\nline2");
    defer buf.deinit();
    var ed = Editor.init(t.allocator, &buf);
    defer ed.deinit();
    ed.setSinglePos(9);

    var a: App = .{};
    a.allocator = t.allocator;
    defer a.deferred.deinit(t.allocator);
    defer a.workspace.slots.deinit(t.allocator);
    try a.workspace.slots.append(t.allocator, .{ .buffer = &buf, .editor = &ed });
    a.workspace.active = 0;
    a.workspace.buffer = &buf;
    a.workspace.editor = &ed;

    onSearchPick(&a, .{
        .file = "C:\\__nonexistent_focusz_search_target_99999__.txt",
        .line = 1,
        .text = "line0",
        .kind = .file,
    });
    try t.expectEqual(@as(usize, 9), ed.focusCursor().cursor);
}

test "refreshFileList, fileListMatchesCurrentRoot, and cleanupFileIndex leak nothing" {
    const t = std.testing;
    const alloc = t.allocator;

    var cwd_w: [512]u16 = @splat(0);
    const cwd_len = platform.getCurrentDirectory(cwd_w.len, @ptrCast(&cwd_w));
    try t.expect(cwd_len > 0);
    const cwd8 = try file_io.utf16ToUtf8Alloc(alloc, cwd_w[0..cwd_len]);
    defer alloc.free(cwd8);

    const root = try std.fmt.allocPrint(alloc, "{s}\\zig_tmp_search_index_test", .{cwd8});
    defer alloc.free(root);
    const f1 = try std.fmt.allocPrint(alloc, "{s}\\alpha.zig", .{root});
    defer alloc.free(f1);

    var w0: [512:0]u16 = @splat(0);
    var w1: [512:0]u16 = @splat(0);
    _ = try wchar.toUtf16Z(w0[0..], root);
    _ = try wchar.toUtf16Z(w1[0..], f1);
    defer {
        _ = platform.deleteFile(@ptrCast(&w1));
        _ = platform.removeDirectory(@ptrCast(&w0));
    }
    try t.expect(platform.createDirectory(@ptrCast(&w0)) != 0);
    try t.expect(platform.writeSmallFile(@ptrCast(&w1), "const x = 1;\n"));

    var a: App = .{};
    a.allocator = alloc;
    a.layout.project_root = try alloc.dupe(u8, root);
    defer {
        cleanupFileIndex(&a);
        if (a.layout.project_root) |pr| alloc.free(pr);
    }

    try refreshFileList(&a);
    try t.expect(a.search.file_list_valid);
    try t.expect(fileListMatchesCurrentRoot(&a));
    try t.expectEqual(@as(usize, 1), a.search.file_list.len);
    try t.expectEqualStrings("alpha.zig", app_mod.displayPath(&a, a.search.file_list[0]));
}

test "P3-14 & P2-10: buildSearchCache deduplicates split-pane buffers and skips open files case-insensitively" {
    const t = std.testing;
    const alloc = t.allocator;
    const Buffer = @import("buffer.zig").Buffer;
    const Editor = @import("editor.zig").Editor;

    var tmp_w: [1024]u16 = @splat(0);
    var tmp_n = platform.readEnv(std.unicode.utf8ToUtf16LeStringLiteral("TEMP"), &tmp_w);
    if (tmp_n == 0) tmp_n = platform.readEnv(std.unicode.utf8ToUtf16LeStringLiteral("TMP"), &tmp_w);
    if (tmp_n == 0) tmp_n = platform.getCurrentDirectory(tmp_w.len, &tmp_w);
    try t.expect(tmp_n > 0 and tmp_n < tmp_w.len);
    const tmp8 = try file_io.utf16ToUtf8Alloc(alloc, tmp_w[0..tmp_n]);
    defer alloc.free(tmp8);
    var tmp_base = tmp8;
    while (tmp_base.len > 3 and (tmp_base[tmp_base.len - 1] == '\\' or tmp_base[tmp_base.len - 1] == '/')) {
        tmp_base = tmp_base[0 .. tmp_base.len - 1];
    }

    const root = try std.fmt.allocPrint(alloc, "{s}\\focusz_search_dedup_{d}", .{ tmp_base, platform.currentProcessId() });
    defer alloc.free(root);
    const f_alpha = try std.fmt.allocPrint(alloc, "{s}\\Alpha.zig", .{root});
    defer alloc.free(f_alpha);
    const f_beta = try std.fmt.allocPrint(alloc, "{s}\\Beta.zig", .{root});
    defer alloc.free(f_beta);

    var w0: [1024:0]u16 = @splat(0);
    var w1: [1024:0]u16 = @splat(0);
    var w2: [1024:0]u16 = @splat(0);
    _ = try wchar.toUtf16Z(w0[0..], root);
    _ = try wchar.toUtf16Z(w1[0..], f_alpha);
    _ = try wchar.toUtf16Z(w2[0..], f_beta);
    _ = platform.createDirectory(@ptrCast(&w0));
    defer {
        _ = platform.deleteFile(@ptrCast(&w1));
        _ = platform.deleteFile(@ptrCast(&w2));
        _ = platform.removeDirectory(@ptrCast(&w0));
    }
    try t.expect(platform.writeSmallFile(@ptrCast(&w1), "DISK_OLD_TOKEN\n"));
    try t.expect(platform.writeSmallFile(@ptrCast(&w2), "BETA_TOKEN\n"));

    // Lowercase + forward-slash variant of Alpha.zig path to exercise P2-10.
    const alpha_var = try alloc.alloc(u8, f_alpha.len);
    defer alloc.free(alpha_var);
    for (f_alpha, 0..) |ch, i| {
        alpha_var[i] = if (ch == '\\') '/' else std.ascii.toLower(ch);
    }

    var shared_buf = try Buffer.init(alloc, "LIVE_EDIT_TOKEN\n");
    defer shared_buf.deinit();
    var ed1 = Editor.init(alloc, &shared_buf);
    defer ed1.deinit();
    var ed2 = Editor.init(alloc, &shared_buf);
    defer ed2.deinit();

    var a: App = .{};
    a.allocator = alloc;
    a.layout.project_root = try alloc.dupe(u8, root);
    defer {
        cleanupFileIndex(&a);
        if (a.layout.project_root) |pr| alloc.free(pr);
        a.workspace.slots.deinit(alloc);
    }

    // Two split-pane slots pointing to the SAME *Buffer.
    try a.workspace.slots.append(alloc, .{ .buffer = &shared_buf, .editor = &ed1, .path = alpha_var });
    try a.workspace.slots.append(alloc, .{ .buffer = &shared_buf, .editor = &ed2, .path = f_alpha });

    try refreshFileList(&a);
    buildSearchCache(&a);

    try t.expectEqual(@as(usize, 2), a.search.cache.len);

    var out: [palette.max_results]palette.SearchResult = undefined;
    var total: usize = 0;

    try t.expectEqual(@as(usize, 1), runSearch(&a, "LIVE_EDIT_TOKEN", true, false, false, &out, &total));
    try t.expectEqual(@as(usize, 1), total);

    try t.expectEqual(@as(usize, 0), runSearch(&a, "DISK_OLD_TOKEN", true, false, false, &out, &total));
    try t.expectEqual(@as(usize, 0), total);

    try t.expectEqual(@as(usize, 1), runSearch(&a, "BETA_TOKEN", true, false, false, &out, &total));
    try t.expectEqual(@as(usize, 1), total);
}

test "P1-7: runSearch case-insensitive matching uses zero heap allocations even on >8KB lines" {
    const t = std.testing;
    const alloc = t.allocator;

    // Build a >9KB line with UTF-8 prefix and mixed-case hits past the old 8KB stack buffer.
    const prefix = "中文前缀 ";
    const suffix = " NeedleHere needlehere NEEDLE_EXTRA\n";
    const pad_len: usize = 9000;
    const content = try alloc.alloc(u8, prefix.len + pad_len + suffix.len);
    @memcpy(content[0..prefix.len], prefix);
    @memset(content[prefix.len .. prefix.len + pad_len], 'x');
    @memcpy(content[prefix.len + pad_len ..], suffix);
    var cache = [_]SearchFile{.{ .path = "long.txt", .content = content, .kind = .file }};
    defer alloc.free(content);

    var failing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = 0 });

    var a: App = .{};
    a.allocator = failing.allocator();
    a.search.cache = &cache;
    defer a.search.cache = &.{};

    var out: [palette.max_results]palette.SearchResult = undefined;
    var total: usize = 0;

    // Case-insensitive substring: matches NeedleHere and needlehere with 0 allocations.
    try t.expectEqual(@as(usize, 1), runSearch(&a, "NeEdLeHeRe", false, false, false, &out, &total));
    try t.expectEqual(@as(usize, 2), total);
    try t.expect(!a.search.truncated);

    // Whole-word case-insensitive: matches NeedleHere & needlehere, skips NEEDLE_EXTRA.
    try t.expectEqual(@as(usize, 1), runSearch(&a, "needlehere", false, true, false, &out, &total));
    try t.expectEqual(@as(usize, 2), total);

    // Non-alpha leading byte (underscore & UTF-8) fast path.
    try t.expectEqual(@as(usize, 1), runSearch(&a, "_extra", false, false, false, &out, &total));
    try t.expectEqual(@as(usize, 1), total);
    try t.expectEqual(@as(usize, 1), runSearch(&a, "中文前缀", false, false, false, &out, &total));
    try t.expectEqual(@as(usize, 1), total);
}

test "P3-2: regex search advances past UTF-8 codepoint on zero-length matches instead of breaking line" {
    const t = std.testing;
    const alloc = t.allocator;

    const text = "xaaa\n中aaa\na\u{1F600}foo\nabc\n";
    var cache = [_]SearchFile{.{ .path = "re.txt", .content = text, .kind = .file }};

    var a: App = .{};
    a.allocator = alloc;
    a.search.cache = &cache;
    defer a.search.cache = &.{};

    var out: [palette.max_results]palette.SearchResult = undefined;
    var total: usize = 0;

    // `a*` produces an empty match at byte 0 of "xaaa" and "中aaa"; advancing by 1 UTF-8 codepoint finds "aaa".
    try t.expectEqual(@as(usize, 4), runSearch(&a, "a*", false, false, true, &out, &total));
    try t.expectEqual(@as(usize, 4), total);

    // `foo|z*` produces empty matches across 'a' and 4-byte emoji '😀', then matches "foo" on line 3.
    try t.expectEqual(@as(usize, 1), runSearch(&a, "foo|z*", false, false, true, &out, &total));
    try t.expectEqual(@as(usize, 1), total);
    try t.expectEqual(@as(usize, 3), out[0].line);

    // Pure anchor `$` produces only zero-length matches and terminates cleanly.
    try t.expectEqual(@as(usize, 0), runSearch(&a, "$", false, false, true, &out, &total));
    try t.expectEqual(@as(usize, 0), total);
}
