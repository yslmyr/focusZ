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

/// Load the search snapshot once per session. OPEN BUFFERS contribute their
/// IN-MEMORY content (focus's model: search runs over open buffers, so
/// unsaved edits are visible and line numbers match what you see); files
/// not open are read from disk.
pub fn buildSearchCache(a: *App) void {
    freeSearchCache(a);
    const alloc = a.allocator;
    var list = std.ArrayList(SearchFile).empty;
    var wbuf: [1024:0]u16 = @splat(0);
    var total: usize = 0;

    // 1) open buffers: live in-memory content wins
    for (a.workspace.slots.items) |slot| {
        const path = slot.path orelse continue; // untitled has no jump target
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

    // 2) remaining workspace files from disk
    outer: for (a.search.file_list) |path| {
        // skip files already covered by an open buffer above
        var already = false;
        for (a.workspace.slots.items) |slot| {
            if (slot.path) |op| {
                if (std.mem.eql(u8, op, path)) {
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
        if (total > 64 * 1024 * 1024) break :outer; // 64MB safety cap
    }
    a.search.cache = list.toOwnedSlice(alloc) catch &.{};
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
    var low_buf: [8192]u8 = undefined;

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
                    if (m.end == m.start) break; // empty match guard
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
            // Lower the whole line once (the old [8192] suffix buffer
            // missed matches past 8KB on long lines).
            var low_heap: ?[]u8 = null;
            defer if (low_heap) |h| a.allocator.free(h);
            var low: []const u8 = line; // case-sensitive reads the raw line
            if (!case_sensitive) {
                if (line.len <= low_buf.len) {
                    low = low_buf[0..lowerAscii(&low_buf, line)];
                } else if (a.allocator.alloc(u8, line.len)) |h| {
                    low_heap = h;
                    low = h[0..lowerAscii(h, line)];
                } else |_| {
                    a.search.truncated = true; // OOM: report rather than miss silently
                    continue;
                }
            }
            // find every occurrence in this line (count all, list once)
            var pos: usize = 0;
            var line_matched = false;
            while (pos <= line.len) {
                const hay = low[pos..];
                const idx = std.mem.indexOf(u8, hay, needle_l) orelse break;
                const at = pos + idx;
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
    refreshFileList(
        a,
    ) catch |err| {
        platform.trace("openSearchPalette refreshFileList failed: {}", .{err});
        a.notify.push(i18n.t(.n_refresh_failed));
    };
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

/// Enumerate workspace files for the finder/search. Root selection:
/// 1. directory of the current buffer's file (project-local, focus-style)
/// 2. otherwise the cwd
/// 3. if the root yields (almost) no text files — e.g. the exe was run
/// directly from zig-out\bin — walk up parent directories to find
/// the actual project root.
pub fn refreshFileList(a: *App) !void {
    const alloc = a.allocator;
    for (a.search.file_list) |f| alloc.free(f);
    if (a.search.file_list.len > 0) alloc.free(a.search.file_list);
    if (a.search.file_list_root.len > 0) alloc.free(a.search.file_list_root);
    a.search.file_list = &.{};
    a.search.file_list_root = &.{};

    var root_w: [1024]u16 = @splat(0);
    var root_len: usize = 0;

    // 0) explicit project root (switch_to_project) wins outright
    if (a.layout.project_root) |pr| {
        root_len = wchar.toUtf16Z(root_w[0..], pr) catch return error.BadProjectRoot;
    }
    if (root_len == 0) {
        // 1) current file's directory when available
        if (a.workspace.slots.items.len > 0) {
            if (a.workspace.slots.items[a.workspace.active].path) |fp| {
                root_len = dirOfPath(fp, &root_w);
            }
        }
        // 2) cwd fallback
        if (root_len == 0) {
            const n = platform.getCurrentDirectory(root_w.len, @ptrCast(&root_w));
            if (n == 0 or n >= root_w.len) return error.GetCwdFailed;
            root_len = n;
        }
    }
    root_w[root_len] = 0;

    // 3) walk up to the nearest PROJECT ROOT (a directory with a marker
    // like .git / build.zig / focus-config); fall back to the original
    // root when no marker exists up to the drive root.
    const orig_len = root_len;
    if (a.layout.project_root == null and !hasProjectMarker(&root_w, root_len)) {
        while (parentDir(&root_w, &root_len)) {
            root_w[root_len] = 0;
            if (hasProjectMarker(&root_w, root_len)) break;
        }
        if (root_len <= 2) {
            root_len = orig_len; // no marker anywhere: keep the original root
            root_w[root_len] = 0;
        }
    }
    // recursive finder depth — 4 skipped common nesting (src/a/b/c/d);
    // 8 covers realistic repos without walking vendor trees to the bottom.
    const finder_max_depth = 8;
    a.search.file_list = file_io.listFilesRecursive(alloc, @ptrCast(&root_w), finder_max_depth) catch {
        a.search.file_list = &.{};
        return;
    };

    // display root: UTF-8 of the final root with a trailing separator.
    // MUST be an exact-length allocation: a sub-slice would fail the
    // DebugAllocator canary on the next refresh's free.
    const tmp = alloc.alloc(u8, root_len * 3 + 2) catch return;
    var m: usize = 0;
    for (root_w[0..root_len]) |cp| {
        m += wchar.encodeOrFffd(cp, tmp[m..]);
    }
    tmp[m] = '\\';
    m += 1;
    const exact = alloc.dupe(u8, tmp[0..m]) catch {
        alloc.free(tmp);
        return;
    };
    alloc.free(tmp);
    a.search.file_list_root = exact;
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

/// Candidate projects: current effective root + sibling dirs with markers.
pub fn openProjectPalette(a: *App) void {
    var list = std.ArrayList([]const u8).empty;
    const alloc = a.allocator;
    var transferred = false;
    defer if (!transferred) {
        for (list.items) |e| alloc.free(@constCast(e));
        list.deinit(alloc);
    };

    var root_w: [1024]u16 = @splat(0);
    var root_len: usize = 0;
    if (a.layout.project_root) |pr| {
        root_len = wchar.toUtf16Z(root_w[0..], pr) catch 0;
    }
    if (root_len == 0) {
        if (a.workspace.slots.items.len > 0) {
            if (a.workspace.slots.items[a.workspace.active].path) |fp| root_len = dirOfPath(fp, &root_w);
        }
    }
    if (root_len == 0) {
        const n = platform.getCurrentDirectory(root_w.len, @ptrCast(&root_w));
        root_len = if (n == 0 or n >= root_w.len) 0 else n;
    }
    if (root_len == 0 or root_len >= root_w.len) return;
    root_w[root_len] = 0;

    appendUtf8(alloc, &list, root_w[0..root_len]) catch |err| {
        platform.trace("openProjectPalette appendUtf8 root failed: {}", .{err});
    };

    var parent_buf: [1024]u16 = @splat(0);
    @memcpy(parent_buf[0..root_len], root_w[0..root_len]);
    var plen = root_len;
    if (!parentDir(&parent_buf, &plen)) return;
    parent_buf[plen] = 0;

    var find_w: [1030]u16 = @splat(0);
    @memcpy(find_w[0..plen], parent_buf[0..plen]);
    find_w[plen] = '\\';
    find_w[plen + 1] = '*';
    find_w[plen + 2] = 0;

    var fd: w.WIN32_FIND_DATAW = undefined;
    const h = platform.findFirstFile(@ptrCast(&find_w), &fd);
    if (h == w.INVALID_HANDLE_VALUE) return;
    defer _ = platform.findClose(h);
    while (true) {
        const name = fd.cFileName[0..wcsLen2(&fd.cFileName)];
        const is_dir = (fd.dwFileAttributes & w.FILE_ATTRIBUTE_DIRECTORY) != 0;
        const is_dot = (name.len == 1 and name[0] == '.') or (name.len == 2 and name[0] == '.' and name[1] == '.');
        if (is_dir and !is_dot) {
            var probe: [1024]u16 = @splat(0);
            if (plen + 1 + name.len < probe.len) {
                @memcpy(probe[0..plen], parent_buf[0..plen]);
                probe[plen] = '\\';
                @memcpy(probe[plen + 1 ..][0..name.len], name);
                probe[plen + 1 + name.len] = 0;
                if (hasProjectMarker(&probe, plen + 1 + name.len)) {
                    appendUtf8(alloc, &list, probe[0 .. plen + 1 + name.len]) catch |err| {
                        platform.trace("openProjectPalette appendUtf8 candidate failed: {}", .{err});
                    };
                }
            }
        }
        if (platform.findNextFile(h, &fd) == 0) break;
    }

    const owned = list.toOwnedSlice(alloc) catch return;
    transferred = true;
    // re-opening the project palette leaked the previous list every time.
    if (a.palette.project_list.len > 0) {
        for (a.palette.project_list) |e| alloc.free(@constCast(e));
        alloc.free(@constCast(a.palette.project_list));
    }
    a.palette.project_list = owned;
    a.palette.open(.projects);
}

pub fn appendUtf8(alloc: std.mem.Allocator, list: *std.ArrayList([]const u8), wstr: []const u16) !void {
    const out = try wchar.utf16LeToUtf8AllocExact(alloc, wstr);
    errdefer alloc.free(out);
    try list.append(alloc, out);
}

pub fn wcsLen2(s: [*]const u16) usize {
    var n: usize = 0;
    while (s[n] != 0) n += 1;
    return n;
}

pub fn onProjectPick(a: *App, dir: []const u8) void {
    const alloc = a.allocator;
    if (a.layout.project_root) |old| alloc.free(old);
    a.layout.project_root = alloc.dupe(u8, dir) catch null;
    // RELOAD the config with the new project root: the startup load ran
    // BEFORE the session restored the root, so project focus-config settings
    // (keymap/build commands) never applied to a restored/switched project
    // (architecture review 2026-09-23, P2 项目配置启动顺序). The reload
    // replaces the keymap/build-command slices; the reload deep-frees the
    // replaced slices including their strings (config.loadConfig swap).
    @import("config.zig").loadConfig(a);
    refreshFileList(
        a,
    ) catch |err| {
        platform.trace("onProjectPick refreshFileList failed: {}", .{err});
        a.notify.push(i18n.t(.n_refresh_failed));
    };
    if (a.window.hwnd != null) {
        afterEdit(a, a.window.hwnd);
    }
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
