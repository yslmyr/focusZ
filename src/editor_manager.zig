// buffer/editor lifecycle, session, clipboard (focus editors.jai).
const std = @import("std");

const render = @import("render.zig");
const Buffer = @import("buffer.zig").Buffer;
const Editor = @import("editor.zig").Editor;
const file_io = @import("file_io.zig");
const commands = @import("commands.zig");
const wchar = @import("wchar.zig");
const palette = @import("palette.zig");
const build = @import("build_system.zig");
const regex = @import("regex.zig");
const theme = @import("theme.zig");
const highlight = @import("highlight.zig");
const langs_data = @import("langs_data.zig");
const app_mod = @import("app.zig");

const App = app_mod.App;
const cursor_history = app_mod.cursor_history;
const closed_max = app_mod.closed_max;
const build_stamp = app_mod.build_stamp;
const WM_APP_LOAD_DONE = app_mod.WM_APP_LOAD_DONE;
const w = @import("c.zig").w;
const platform = @import("platform/mod.zig");

const viewport = @import("viewport.zig");

/// Files above this size load on a worker thread .
const async_load_threshold: u64 = 512 * 1024;
const PaneRect = viewport.PaneRect;

const clampScroll = @import("viewport.zig").clampScroll;
const ensureCursorVisible = @import("viewport.zig").ensureCursorVisible;
const invalidate = @import("paint.zig").invalidate;
pub fn activatePane(a: *App, i: usize) void {
    if (a.layout.panes.items.len == 0) return;
    const idx = @min(i, a.layout.panes.items.len - 1);
    // focus: the viewport lives ON the editor, so activating a pane is just
    // pointing the manager at that pane's editor — no scroll save/restore.
    a.layout.active_pane = idx;
    const e = a.layout.panes.items[idx].editor_idx;
    a.workspace.buffer = a.workspace.buffers.items[e];
    a.workspace.editor = a.workspace.editors.items[e];
    a.workspace.active = e;
    clampScroll(
        a,
    );
}

pub fn splitPane(a: *App, rows: bool) void {
    if (a.layout.panes.items.len == 0) return; // init handles pane 0
    if (a.layout.panes.items.len >= 4) return;
    // focus action_duplicate_editor: the new pane gets its OWN editor over
    // the SAME buffer, with cursors and the viewport copied — the panes then
    // scroll completely independently (no shared scroll state to corrupt).
    const alloc = a.allocator;
    const old_idx = a.layout.panes.items[a.layout.active_pane].editor_idx;
    const src = a.workspace.editors.items[old_idx];
    const buf = a.workspace.buffers.items[old_idx];
    const e = alloc.create(Editor) catch return;
    e.* = Editor.init(alloc, buf);
    e.cursor = src.cursor;
    e.anchor = src.anchor;
    e.desired_col = src.desired_col;
    e.viewport = src.viewport;
    // ATOMIC slot append: the old tail-array catch {} calls left
    // buffers/editors in place with the tail arrays missing on OOM — a
    // permanent lockstep drift (architecture review 2026-09-23, P1 #1).
    const path_dupe: ?[]u8 = if (a.workspace.file_paths.items[old_idx]) |p| (alloc.dupe(u8, p) catch null) else null;
    const new_idx = appendSlot(a, buf, e, path_dupe, .{
        .had_crlf = if (old_idx < a.workspace.had_crlf.items.len) a.workspace.had_crlf.items[old_idx] else false,
        .mtime = if (old_idx < a.workspace.file_mtimes.items.len) a.workspace.file_mtimes.items[old_idx] else null,
    }) catch {
        // failure hands ownership back (appendSlot contract): the shared
        // Buffer still belongs to the original slot, but this duplicate
        // editor and the path copy are ours to free.
        e.deinit();
        alloc.destroy(e);
        if (path_dupe) |pd| alloc.free(pd);
        return;
    };
    a.layout.panes.append(alloc, .{ .editor_idx = new_idx }) catch {
        // pane append failed: roll the slot back (the shared Buffer is not
        // destroyed — the original slot still references it)
        removeSlot(a, new_idx);
        if (path_dupe) |pd| alloc.free(pd);
        return;
    };
    if (a.layout.panes.items.len == 2) a.layout.two_vertical = rows;
    activatePane(a, a.layout.panes.items.len - 1);
}

pub fn closeActivePane(a: *App) void {
    if (a.layout.panes.items.len <= 1) return;
    _ = a.layout.panes.orderedRemove(a.layout.active_pane);
    if (a.layout.active_pane >= a.layout.panes.items.len) a.layout.active_pane = a.layout.panes.items.len - 1;
    activatePane(a, a.layout.active_pane);
}

pub fn afterEdit(a: *App, hwnd: w.HWND) void {
    // Strips are content-keyed; only real text edits make them stale.
    // Cursor-only keys (arrows/Home/End/selection) must keep the cache warm
    // or every scroll frame re-rasterizes ~40 rows against a strip budget
    // of 8/frame — the tween starves and the scroll visibly drops frames.
    if (a.workspace.buffer.edit_serial != a.painter.last_edit_serial) {
        a.renderer.invalidateStrips();
        a.painter.last_edit_serial = a.workspace.buffer.edit_serial;
    }
    // Clamp BEFORE the cursor follow: ensureCursorVisible only retargets the
    // 0.1s chase tween (a.workspace.editor.viewport.scroll_line is derived from the tween's px each
    // frame), so a clampScroll(a, ) afterwards would cancel it via syncScrollPx
    // and snap the view back — the caret walked off-screen unscrolled.
    clampScroll(
        a,
    );
    ensureCursorVisible(
        a,
    );
    updateTitle(a, hwnd);
    invalidate(a, hwnd);
}

pub fn updateTitle(a: *App, hwnd: w.HWND) void {
    // focus update_window_title: "file.name • file.path • <project> - Focus".
    var buf: [1024:0]u16 = @splat(0);
    var utf8buf: [512]u8 = undefined;
    const base = if (a.workspace.file_paths.items[a.workspace.active]) |fp| fp else "untitled";
    const name = std.fs.path.basename(base);
    const dir = std.fs.path.dirname(base) orelse "";
    const title = std.fmt.bufPrint(&utf8buf, "{s}{s} • {s} • Focused [build {s}]", .{
        name, if (a.workspace.editor.dirty) " *" else "", dir, build_stamp,
    }) catch return;
    const n = std.unicode.utf8ToUtf16Le(buf[0..], title) catch return;
    buf[n] = 0;
    platform.setTitle(.{ .handle = hwnd }, @ptrCast(&buf));
}

// ---- clipboard (CF_UNICODETEXT via Win32) ----
pub fn clipboardCopy(a: *App, text: []const u8) void {
    if (text.len == 0) return;
    // Exact UTF-16 sizing: the fixed 64K-unit stack buffer silently
    // truncated ~128KB+ selections (toUtf16 just stops at the edge) - pasting
    // that elsewhere lost the tail, and pasting it back + saving overwrote
    // the file with the truncation (adversarial review r2, P0-4).
    var units: usize = 0;
    var it = std.unicode.Utf8Iterator{ .bytes = text, .i = 0 };
    while (it.nextCodepoint()) |cp| units += if (cp < 0x10000) @as(usize, 1) else 2;
    if (units == 0) return;
    // +2 headroom: toUtf16 stops while fewer than 2 units remain, so an
    // exact-size buffer would drop a trailing surrogate pair.
    const wbuf = a.allocator.alloc(u16, units + 2) catch return;
    defer a.allocator.free(wbuf);
    const n = render.toUtf16(text, wbuf);
    if (n == 0) return;
    platform.clipboardWrite(a.window.hwnd, wbuf[0..n]);
}

/// Context-free clipboard read for input fields that don't carry *App
/// (the palette window's input line, the in-window overlay fields).
/// Returns pasted text as a heap allocation (caller frees), or null when the
/// clipboard is empty. Goes through the surrogate-merging converter so
/// emoji paste as real UTF-8 instead of uninitialized bytes .
pub fn clipboardReadText(owner: platform.Handle, allocator: std.mem.Allocator) ?[]u8 {
    const units = platform.clipboardReadUtf16(allocator, owner) orelse return null;
    defer allocator.free(units);
    return file_io.utf16ToUtf8Alloc(allocator, units) catch null;
}

pub fn clipboardPaste(a: *App, allocator: std.mem.Allocator) ?[]u8 {
    return clipboardReadText(a.window.hwnd, allocator);
}

/// Collapse every "\r\n" to "\n" in place. Returns the new length and
/// whether any CRLF was found.
pub fn stripCrlf(content: []u8) struct { len: usize, had_crlf: bool } {
    var had = false;
    var out: usize = 0;
    for (content, 0..) |ch, i| {
        if (ch == '\r' and i + 1 < content.len and content[i + 1] == '\n') {
            had = true;
            continue; // drop the CR of a CRLF pair
        }
        content[out] = ch;
        out += 1;
    }
    return .{ .len = out, .had_crlf = had };
}

/// Push a cursor position onto the history ring (called on jumps).
pub fn cursorHistoryPush(a: *App, pos: usize) void {
    if (a.workspace.cursor_hist_len > 0 and a.workspace.cursor_hist_pos > 0 and
        a.workspace.cursor_hist[a.workspace.cursor_hist_pos - 1] == pos) return;
    if (a.workspace.cursor_hist_len < cursor_history) a.workspace.cursor_hist_len += 1;
    a.workspace.cursor_hist[a.workspace.cursor_hist_pos % cursor_history] = pos;
    a.workspace.cursor_hist_pos += 1;
}

pub fn rememberClosedEditor(a: *App, path: ?[]u8) void {
    if (path) |pp| {
        const alloc = a.allocator;
        if (a.workspace.closed_len == closed_max) alloc.free(a.workspace.closed_paths[a.workspace.closed_next]);
        a.workspace.closed_paths[a.workspace.closed_next] = pp;
        a.workspace.closed_next = (a.workspace.closed_next + 1) % closed_max;
        if (a.workspace.closed_len < closed_max) a.workspace.closed_len += 1;
    }
}

/// File metadata is a platform service now (plan §4.1); these forwards keep the
/// many call sites unchanged.
pub const fileSize = platform.fileSize;
pub const fileMtime = platform.fileMtime;

pub fn asyncLoadThread(a: *App) void {
    // page_allocator keeps the big-file load out of the tracked allocator;
    // file_io.loadFile restores BOM/UTF-16/ACP detection the duplicated
    // raw reader skipped (async loads of UTF-16/GBK files used to be mojibake).
    const content = file_io.loadFile(std.heap.page_allocator, &a.loader.path) catch null;
    a.loader.content = content;
    a.loader.done.store(true, .release);
    _ = platform.postMessage(a.window.hwnd, WM_APP_LOAD_DONE, 0, 0);
}

/// Returns false when a load is already in flight (a second concurrent
/// load would race app.loader.content and leak the first thread — the caller
/// falls back to a synchronous load).
pub fn startAsyncLoad(a: *App, path: []const u8) bool {
    if (a.loader.thread != null) return false;
    const n = std.unicode.utf8ToUtf16Le(a.loader.path[0..], path) catch return false;
    a.loader.path[n] = 0;
    a.loader.content = null;
    a.loader.done.store(false, .release);
    a.loader.thread = std.Thread.spawn(.{}, asyncLoadThread, .{a}) catch return false;
    return true;
}

pub fn finishAsyncLoad(a: *App, hwnd: w.HWND) void {
    finishAsyncLoadInner(a, hwnd) catch {};
}

/// The fallible body of finishAsyncLoad. The errdefers below are the single
/// cleanup path for the slot objects: appendSlot hands ownership back on
/// failure and its rollback touches only the arrays. This replaces the six
/// manual catch-return appends — exactly the lockstep-drift scenario
/// appendSlot exists to prevent (architecture review 2026-09-26, A2).
fn finishAsyncLoadInner(a: *App, hwnd: w.HWND) !void {
    if (!a.loader.done.load(.acquire)) return;
    if (a.loader.thread) |t| t.join();
    a.loader.thread = null;
    const content = a.loader.content orelse return;
    a.loader.content = null;
    defer std.heap.page_allocator.free(content);

    const norm = stripCrlf(content);
    const bp = try a.allocator.create(Buffer);
    errdefer a.allocator.destroy(bp); // covers create→init failure (bp uninitialized)
    bp.* = try Buffer.init(a.allocator, content[0..norm.len]);
    errdefer bp.deinit();
    const ep = try a.allocator.create(Editor);
    errdefer a.allocator.destroy(ep);
    ep.* = Editor.init(a.allocator, bp);
    errdefer ep.deinit();
    // path from the async path buffer, via the bounded converter (the
    // old manual loop could slice path_buf past its end for long non-ASCII
    // paths — each CJK unit writes up to 3 bytes into a 1024-byte buffer).
    const path_units = std.mem.len(@as([*:0]const u16, &a.loader.path));
    const path8 = try file_io.utf16ToUtf8Alloc(a.allocator, a.loader.path[0..path_units]);
    defer a.allocator.free(path8);
    const path_owned = try a.allocator.dupe(u8, path8);
    errdefer a.allocator.free(path_owned);
    _ = try appendSlot(a, bp, ep, path_owned, .{
        .had_crlf = norm.had_crlf,
        .mtime = fileMtime(@ptrCast(&a.loader.path)),
    });
    activateBuffer(a, a.workspace.buffers.items.len - 1);
    afterEdit(a, hwnd);
}

/// Join an in-flight async load and drop its content (adversarial review r2,
/// P1-5): the thread writes a.loader.content/.done and posts to the hwnd -
/// if the window dies mid-load nobody joined it, so it wrote into App state
/// that main had already returned past (and the page_allocator content
/// leaked). Runs on WM_DESTROY, before cleanupGlobals.
pub fn joinAsyncLoad(a: *App) void {
    if (a.loader.thread) |t| {
        t.join();
        a.loader.thread = null;
    }
    if (a.loader.content) |c| {
        std.heap.page_allocator.free(c);
        a.loader.content = null;
    }
}

/// Open a file into a new buffer (or activate the existing one).
pub fn openFile(a: *App, path: []const u8) !void {
    // already open?
    for (a.workspace.file_paths.items, 0..) |fp, i| {
        if (fp) |p| {
            if (std.mem.eql(u8, p, path)) {
                activateBuffer(a, i);
                return;
            }
        }
    }

    var wbuf: [1024:0]u16 = @splat(0);
    const n = try std.unicode.utf8ToUtf16Le(wbuf[0..], path);
    wbuf[n] = 0;
    // Large files load on a background thread to keep the UI responsive;
    // when one is already in flight, load synchronously instead .
    if (fileSize(@ptrCast(&wbuf)) > async_load_threshold) {
        if (startAsyncLoad(a, path)) return;
    }
    const content = file_io.loadFile(a.allocator, @ptrCast(&wbuf)) catch return error.OpenFailed;
    const norm = stripCrlf(content);
    const sync_had_crlf = norm.had_crlf;

    const bp = try a.allocator.create(Buffer);
    errdefer a.allocator.destroy(bp); // covers create→init failure (bp uninitialized)
    bp.* = try Buffer.init(a.allocator, content[0..norm.len]);
    errdefer bp.deinit();
    a.allocator.free(content);

    const path_owned = try a.allocator.dupe(u8, path);
    errdefer a.allocator.free(path_owned);
    const ep = try a.allocator.create(Editor);
    errdefer a.allocator.destroy(ep);
    ep.* = Editor.init(a.allocator, bp);
    errdefer ep.deinit();
    // ATOMIC append: on failure the arrays roll back and ownership stays
    // here, so the errdefers above are the single cleanup path (the old
    // destroy-only errdefer also skipped bp.deinit — a leak on OOM).
    _ = try appendSlot(a, bp, ep, path_owned, .{ .had_crlf = sync_had_crlf, .mtime = fileMtime(@ptrCast(&wbuf)) });

    activateBuffer(a, a.workspace.buffers.items.len - 1);
}

/// Create a fresh empty untitled buffer and make it active (focus
/// create_new_file). There is no path to read, so this is the same shape as
/// the placeholder buffer closeBuffer falls back to: an empty Buffer with a
/// null file_paths entry, which a later save routes through Save As.
pub fn newUntitledBuffer(a: *App) !void {
    const bp = try a.allocator.create(Buffer);
    errdefer a.allocator.destroy(bp); // covers create→init failure (bp uninitialized)
    bp.* = try Buffer.init(a.allocator, "");
    errdefer bp.deinit();
    const ep = try a.allocator.create(Editor);
    errdefer a.allocator.destroy(ep);
    ep.* = Editor.init(a.allocator, bp);
    errdefer ep.deinit();
    // ATOMIC append (see appendSlot): on failure ownership stays here, the
    // errdefers above are the single cleanup path.
    _ = try appendSlot(a, bp, ep, null, .{});
    activateBuffer(a, a.workspace.buffers.items.len - 1);
}

pub fn closeBuffer(a: *App, hwnd: w.HWND) void {
    if (a.workspace.buffers.items.len == 0) return;
    const alloc = a.workspace.editors.items[a.workspace.active].allocator;
    // split panes share one *Buffer across two editors (focus opens the
    // same buffer in the duplicated editor): free it only when this is the
    // last editor referencing it.
    const closing_buf = a.workspace.buffers.items[a.workspace.active];
    var refs: usize = 0;
    for (a.workspace.buffers.items) |b| {
        if (b == closing_buf) refs += 1;
    }
    a.workspace.editors.items[a.workspace.active].deinit();
    alloc.destroy(a.workspace.editors.items[a.workspace.active]);
    if (refs <= 1) {
        closing_buf.deinit();
        alloc.destroy(closing_buf);
    }
    // Record the closed path for Ctrl+Shift+T (reopen closed editor): the
    // ring buffer takes ownership and frees on eviction/overwrite; the old
    // code freed here and rememberClosedEditor never ran, leaving the
    // reopen command permanently empty (architecture review 2026-09-23 #8).
    rememberClosedEditor(a, a.workspace.file_paths.items[a.workspace.active]);
    removeSlot(a, a.workspace.active);
    // fix panes: the one pointing AT the removed editor moves to the
    // clamped index; higher indices shift down.
    {
        const new_len = a.workspace.buffers.items.len;
        for (a.layout.panes.items) |*pane| {
            if (pane.editor_idx == a.workspace.active) {
                pane.editor_idx = @min(a.workspace.active, new_len -| 1);
            } else if (pane.editor_idx > a.workspace.active) {
                pane.editor_idx -= 1;
            }
        }
    }

    if (a.workspace.buffers.items.len == 0) {
        const b = alloc.create(Buffer) catch return;
        b.* = Buffer.init(alloc, "") catch {
            alloc.destroy(b);
            return;
        };
        const e0 = alloc.create(Editor) catch {
            b.deinit();
            alloc.destroy(b);
            return;
        };
        e0.* = Editor.init(alloc, b);
        _ = appendSlot(a, b, e0, null, .{}) catch {
            // failure hands ownership back (appendSlot contract): clean up here
            e0.deinit();
            alloc.destroy(e0);
            b.deinit();
            alloc.destroy(b);
            return;
        };
        a.workspace.active = 0;
    } else if (a.workspace.active >= a.workspace.buffers.items.len) {
        a.workspace.active = a.workspace.buffers.items.len - 1;
    }
    a.workspace.buffer = a.workspace.buffers.items[a.workspace.active];
    a.workspace.editor = a.workspace.editors.items[a.workspace.active];
    // The old code copied Workspace.scroll_lines[active] (always 0 — the
    // list only ever received placeholder appends) into the target editor's
    // viewport here, resetting its view to the top on every close. The
    // scroll's one true home is the editor's own EditorViewport
    // (architecture review 2026-09-26, A3).
    clampScroll(
        a,
    );
    updateTitle(a, hwnd);
    invalidate(a, hwnd);
}

pub fn activateBuffer(a: *App, idx: usize) void {
    a.workspace.active = idx;
    highlight.active_lang = if (a.workspace.file_paths.items[idx]) |fp| langs_data.detect(fp) else null; // DEPRECATED global (tests)
    a.workspace.buffers.items[idx].lang = highlight.active_lang; // per-document state
    a.workspace.buffer = a.workspace.buffers.items[idx];
    a.workspace.editor = a.workspace.editors.items[idx];
    // The wrap row table is content-keyed on the ACTIVE buffer's edit serial:
    // a different document with the same line count and width would hit the
    // stale key and reuse the previous document's visual rows (architecture
    // review 2026-09-23, P1 折行缓存缺少文档身份).
    a.layout.wrap_key = 0;
    // the active pane now shows this buffer; its scroll rides on the editor
    if (a.layout.panes.items.len > 0) a.layout.panes.items[a.layout.active_pane].editor_idx = idx;
    a.overlay.kind = .none;
    a.overlay.len = 0;
    a.workspace.disk_modified = false;
    clampScroll(
        a,
    );
}

/// Debug guard for the parallel-list lockstep (architecture review
/// 2026-09-26, A1/A3): every slot read/write indexes the five lists with
/// the same i, so a list that outgrows the others misindexes all later
/// reads. Fires only in Debug/ReleaseSafe (tests run ReleaseSafe).
fn assertSlotLockstep(a: *App) void {
    const n = a.workspace.buffers.items.len;
    std.debug.assert(a.workspace.editors.items.len == n);
    std.debug.assert(a.workspace.file_paths.items.len == n);
    std.debug.assert(a.workspace.had_crlf.items.len == n);
    std.debug.assert(a.workspace.file_mtimes.items.len == n);
}

/// Append one open-document slot across ALL the parallel lists ATOMICALLY:
/// any allocation failure rolls back every partial append — the old
/// per-list catch-continue calls left buffers/editors appended and the tail
/// arrays missing, a permanent lockstep drift after a single OOM
/// (architecture review 2026-09-23, P1 #1).
///
/// Ownership contract (architecture review 2026-09-26, A1): on SUCCESS
/// b/e/path move into the arrays; on FAILURE the arrays roll back and
/// ownership of b/e/path stays with the CALLER — appendSlot destroys and
/// frees nothing, so a caller-side errdefer is the single cleanup path.
/// (The previous rollback destroyed mid-append what the callers' errdefers
/// then destroyed a second time.)
pub fn appendSlot(
    a: *App,
    b: *Buffer,
    e: *Editor,
    path: ?[]u8,
    opts: struct { had_crlf: bool = false, mtime: ?u64 = null },
) !usize {
    const alloc = a.allocator;
    const idx = a.workspace.buffers.items.len;
    assertSlotLockstep(a);
    errdefer {
        if (a.workspace.file_mtimes.items.len > idx) _ = a.workspace.file_mtimes.pop();
        if (a.workspace.had_crlf.items.len > idx) _ = a.workspace.had_crlf.pop();
        if (a.workspace.file_paths.items.len > idx) _ = a.workspace.file_paths.pop(); // path ownership returns to the caller
        if (a.workspace.editors.items.len > idx) _ = a.workspace.editors.pop();
        if (a.workspace.buffers.items.len > idx) _ = a.workspace.buffers.pop();
    }
    try a.workspace.buffers.append(alloc, b);
    try a.workspace.editors.append(alloc, e);
    try a.workspace.file_paths.append(alloc, path);
    try a.workspace.had_crlf.append(alloc, opts.had_crlf);
    try a.workspace.file_mtimes.append(alloc, opts.mtime);
    assertSlotLockstep(a);
    return idx;
}

/// Remove slot idx from every parallel list. The caller must have taken
/// ownership of the path (closeBuffer hands it to the closed-history ring)
/// and of the buffer/editor (closeBuffer frees them by reference count).
pub fn removeSlot(a: *App, idx: usize) void {
    _ = a.workspace.buffers.orderedRemove(idx);
    _ = a.workspace.editors.orderedRemove(idx);
    _ = a.workspace.file_paths.orderedRemove(idx);
    _ = a.workspace.had_crlf.orderedRemove(idx);
    _ = a.workspace.file_mtimes.orderedRemove(idx);
    assertSlotLockstep(a);
}

/// Compare the active file's mtime with the recorded one (1s timer).
pub fn checkDiskModification(a: *App) void {
    if (a.workspace.file_paths.items.len == 0) return;
    const path = a.workspace.file_paths.items[a.workspace.active] orelse {
        if (a.workspace.disk_modified) {
            a.workspace.disk_modified = false;
            invalidate(a, a.window.hwnd);
        }
        return;
    };
    var wbuf: [1024:0]u16 = @splat(0);
    const n = std.unicode.utf8ToUtf16Le(wbuf[0..], path) catch return;
    wbuf[n] = 0;
    const now_mtime = fileMtime(@ptrCast(&wbuf));
    const recorded = a.workspace.file_mtimes.items[a.workspace.active];
    const modified = (now_mtime != null and recorded != null and now_mtime.? != recorded.?);
    if (modified != a.workspace.disk_modified) {
        a.workspace.disk_modified = modified;
        invalidate(a, a.window.hwnd);
    }
}

pub fn openBufferList(a: *App) void {
    // switch_between_open_files
    activateBuffer(a, (a.workspace.active + 1) % a.workspace.buffers.items.len);
}

/// Convert leading indentation of the whole buffer to tabs or 4-spaces.
pub fn convertIndentation(a: *App, to_tabs: bool) void {
    const alloc = a.allocator;
    var out = std.ArrayList(u8).empty;
    defer out.deinit(alloc);
    var scratch: [8192]u8 = undefined;
    const tab = @max(1, a.painter.tab_size);
    const total_lines = a.workspace.buffer.lineCount();
    var line: usize = 0;
    while (line < total_lines) : (line += 1) {
        var c_heap: ?[]u8 = null;
        defer if (c_heap) |h| a.allocator.free(h);
        const content = a.workspace.buffer.lineContentBig(line, &scratch, &c_heap);
        var spaces: usize = 0;
        var i: usize = 0;
        while (i < content.len and (content[i] == ' ' or content[i] == '\t')) : (i += 1) {
            if (content[i] == ' ') spaces += 1 else spaces += tab;
        }
        const indent_len = i;
        if (to_tabs) {
            // Whole tab units become tabs; the remainder keeps its spaces so
            // a 6-space indent at tab=4 stays aligned ("\t  ") instead of
            // being silently truncated. The old code appended '\n' here -
            // every indent turned into blank lines (adversarial review r2,
            // P0-2).
            const units = spaces / tab;
            const rem = spaces % tab;
            var u: usize = 0;
            while (u < units) : (u += 1) out.append(alloc, '\t') catch return;
            var r: usize = 0;
            while (r < rem) : (r += 1) out.append(alloc, ' ') catch return;
        } else {
            var sp: usize = 0;
            while (sp < spaces) : (sp += 1) out.append(alloc, ' ') catch return;
        }
        out.appendSlice(alloc, content[indent_len..]) catch return;
        // A trailing newline exists exactly when another line follows (the
        // phantom last line only exists when the buffer ends with '\n'), so
        // a file without a trailing newline does not gain one.
        if (line + 1 < total_lines) out.append(alloc, '\n') catch return;
    }
    a.workspace.buffer.replaceAll(out.items) catch {};
    a.workspace.editor.dirty = true;
}

// ---- copy/cut/paste (focus: no selection copies/cuts the whole line) ----
pub fn doCopy(a: *App) void {
    var start: usize = undefined;
    var end: usize = undefined;
    if (a.workspace.editor.hasSelection()) {
        const sel = a.workspace.editor.selection();
        start = sel.start;
        end = sel.end;
    } else {
        const lr = a.workspace.editor.currentLineRange(a.workspace.buffer);
        start = lr.start;
        end = lr.end;
    }
    // Exact-size copy, same as doCut: the fixed 64KB stack buffer silently
    // truncated bigger selections (doCut was fixed earlier, doCopy was
    // missed - adversarial review r2, P0-4).
    const text = a.allocator.alloc(u8, end - start) catch return;
    defer a.allocator.free(text);
    const copied = a.workspace.buffer.copyRange(start, end, text);
    clipboardCopy(a, copied);
}

pub fn doCut(a: *App, hwnd: w.HWND) void {
    var start: usize = undefined;
    var end: usize = undefined;
    if (a.workspace.editor.hasSelection()) {
        const sel = a.workspace.editor.selection();
        start = sel.start;
        end = sel.end;
    } else {
        const lr = a.workspace.editor.currentLineRange(a.workspace.buffer);
        start = lr.start;
        end = lr.end;
    }
    // Exact-size copy: the old fixed 64KB buffer truncated bigger
    // selections while the delete below removed ALL of it .
    const text = a.allocator.alloc(u8, end - start) catch return;
    defer a.allocator.free(text);
    const copied = a.workspace.buffer.copyRange(start, end, text);
    clipboardCopy(a, copied);
    a.workspace.editor.deleteRangePublic(start, end) catch {};
    afterEdit(a, hwnd);
}

pub fn doPaste(a: *App, hwnd: w.HWND) void {
    const text0 = clipboardPaste(a, a.allocator) orelse return;
    defer a.allocator.free(text0);
    if (text0.len > 0) {
        // Buffers are LF-normalized : collapse clipboard CRLF pairs so
        // pasting can't reintroduce stray CR bytes into the buffer.
        const r = stripCrlf(text0);
        const text = text0[0..r.len];
        if (text.len > 0) {
            a.workspace.editor.insertText(text) catch {};
            afterEdit(a, hwnd);
        }
    }
}

/// Message pump used while a build runs (keeps the UI responsive).
// ---- session (save/restore open buffers) ----
pub fn saveSession(a: *App) void {
    if (a.workspace.file_paths.items.len == 0) return;
    // Dynamic buffer : the old fixed 64KB stack buffer truncated the
    // session when a project had many/long paths.
    var list = std.ArrayList(u8).empty;
    const alloc = a.allocator;
    defer list.deinit(alloc);
    for (a.workspace.file_paths.items) |fp| {
        if (fp) |path| {
            list.appendSlice(alloc, path) catch break;
            list.append(alloc, '\n') catch break;
        }
    }
    if (list.items.len == 0) return; // nothing persistent
    if (a.layout.project_root) |pr| {
        var pbuf: [1200]u8 = undefined;
        const pline = std.fmt.bufPrint(&pbuf, "project:{s}\n", .{pr}) catch "";
        if (pline.len > 0) list.appendSlice(alloc, pline) catch {};
    }
    var abuf: [32]u8 = undefined;
    const active_line = std.fmt.bufPrint(&abuf, "active:{d}\n", .{a.workspace.active}) catch return;
    list.appendSlice(alloc, active_line) catch {};
    const n = list.items.len;
    const buf = list.items;
    var wname: [64:0]u16 = @splat(0);
    const wn = std.unicode.utf8ToUtf16Le(wname[0..], "focused.session") catch return;
    wname[wn] = 0;
    const handle = platform.createFileW(@ptrCast(&wname), w.GENERIC_WRITE, 0, null, w.CREATE_ALWAYS, w.FILE_ATTRIBUTE_NORMAL, null);
    if (handle == w.INVALID_HANDLE_VALUE) return;
    defer _ = platform.closeHandle(handle);
    var written: u32 = 0;
    _ = platform.writeHandle(handle, buf.ptr, @intCast(n), &written, null);
}

pub fn loadSession(a: *App, allocator: std.mem.Allocator) ?struct { paths: [][]u8, active: usize } {
    var wname: [64:0]u16 = @splat(0);
    const wn = std.unicode.utf8ToUtf16Le(wname[0..], "focused.session") catch return null;
    wname[wn] = 0;
    const content = file_io.loadFile(allocator, @ptrCast(&wname)) catch return null;
    defer allocator.free(content);

    var list = std.ArrayList([]u8).empty;
    var active: usize = 0;
    var it = std.mem.splitScalar(u8, content, '\n');
    while (it.next()) |line| {
        if (line.len == 0) continue;
        if (std.mem.startsWith(u8, line, "active:")) {
            active = std.fmt.parseUnsigned(usize, line[7..], 10) catch 0;
            continue;
        }
        if (std.mem.startsWith(u8, line, "project:")) {
            a.layout.project_root = allocator.dupe(u8, line[8..]) catch null;
            continue;
        }
        list.append(allocator, allocator.dupe(u8, line) catch continue) catch break;
    }
    if (list.items.len == 0) {
        list.deinit(allocator);
        return null;
    }
    const paths = list.toOwnedSlice(allocator) catch return null;
    return .{ .paths = paths, .active = active };
}

/// focus's auto_close_brackets + auto_surround_with_brackets_and_quotes.
/// Returns true when the key was consumed.
pub fn handleAutoClose(a: *App, hwnd: w.HWND, s: []const u8) bool {
    const Pair = struct { open: []const u8, close: []const u8 };
    const pairs = [_]Pair{
        .{ .open = "(", .close = ")" },
        .{ .open = "[", .close = "]" },
        .{ .open = "{", .close = "}" },
        .{ .open = "\"", .close = "\"" },
        .{ .open = "'", .close = "'" },
    };
    // closing char typed with the same char ahead -> step over
    for (pairs) |pr| {
        if (std.mem.eql(u8, s, pr.close) and a.workspace.editor.cursor < a.workspace.buffer.len) {
            var ahead: [4]u8 = undefined;
            const nxt = a.workspace.buffer.nextChar(a.workspace.editor.cursor);
            const txt = a.workspace.buffer.copyRange(a.workspace.editor.cursor, nxt, &ahead);
            if (std.mem.eql(u8, txt, pr.close) and !a.workspace.editor.hasSelection()) {
                a.workspace.editor.cursor = nxt;
                a.workspace.editor.anchor = nxt;
                invalidate(a, hwnd);
                return true;
            }
        }
    }
    for (pairs) |pr| {
        if (!std.mem.eql(u8, s, pr.open)) continue;
        if (a.workspace.editor.hasSelection()) {
            // surround: opener + selection + closer in ONE undo group
            // (insertText is delete+insert = two records without it)
            a.workspace.editor.beginUndoGroup();
            defer a.workspace.editor.endUndoGroup();
            const sel = a.workspace.editor.selection();
            var tmp: [16384]u8 = undefined;
            const sel_text = a.workspace.buffer.copyRange(sel.start, sel.end, &tmp);
            var wrapped: [16400]u8 = undefined;
            if (sel_text.len + pr.open.len + pr.close.len >= wrapped.len) return false;
            @memcpy(wrapped[0..pr.open.len], pr.open);
            @memcpy(wrapped[pr.open.len..][0..sel_text.len], sel_text);
            @memcpy(wrapped[pr.open.len + sel_text.len ..][0..pr.close.len], pr.close);
            a.workspace.editor.anchor = sel.start; // replace the selection region
            a.workspace.editor.cursor = sel.end;
            a.workspace.editor.insertText(wrapped[0 .. pr.open.len + sel_text.len + pr.close.len]) catch return false;
            // keep the wrapped text selected
            a.workspace.editor.anchor = sel.start + pr.open.len;
            a.workspace.editor.cursor = sel.start + pr.open.len + sel_text.len;
            return true;
        }
        // empty selection: insert pair, caret between
        if (pr.open.len + pr.close.len > 4) return false;
        var both: [8]u8 = undefined;
        @memcpy(both[0..pr.open.len], pr.open);
        @memcpy(both[pr.open.len..][0..pr.close.len], pr.close);
        a.workspace.editor.insertText(both[0 .. pr.open.len + pr.close.len]) catch return false;
        a.workspace.editor.cursor -= pr.close.len;
        a.workspace.editor.anchor = a.workspace.editor.cursor;
        return true;
    }
    return false;
}

/// Free the long-lived globals so the debug allocator's exit report stays
/// clean .
pub fn cleanupGlobals(a: *App) void {
    if (a.workspace.buffers.items.len == 0) return;
    const alloc = a.workspace.editors.items[0].allocator;
    a.build.out.deinit(alloc);
    a.build.text = &.{};
    if (a.build.name_owned) {
        alloc.free(a.build.name);
        a.build.name = "Build";
        a.build.name_owned = false;
    }
    for (a.build_commands) |*cmd| {
        if (cmd.name.len > 0) alloc.free(cmd.name);
        inline for (.{ "build_command", "run_command", "build_working_dir", "run_working_dir" }) |f| {
            if (@field(cmd, f).len > 0) alloc.free(@field(cmd, f));
        }
    }
    if (a.build_commands.len > 0) alloc.free(a.build_commands);
    a.build_commands = &.{};
    if (a.keymap.build.len > 0) alloc.free(@constCast(a.keymap.build));
    a.keymap.build = &.{};
    if (a.keymap.user.len > 0) alloc.free(@constCast(a.keymap.user));
    a.keymap.user = &.{};
    if (a.layout.project_root) |pr| {
        alloc.free(pr);
        a.layout.project_root = null;
    }
    if (a.palette.project_list.len > 0) {
        for (a.palette.project_list) |e| alloc.free(@constCast(e));
        alloc.free(@constCast(a.palette.project_list));
        a.palette.project_list = &.{};
    }
}

/// GetSaveFileNameW dialog; returns a heap path the caller owns, or null.
pub fn promptSaveAs(a: *App) ?[]u8 {
    var file_buf: [1024]u16 = @splat(0);
    const dn = std.unicode.utf8ToUtf16Le(file_buf[0..], "untitled.txt") catch return null;
    file_buf[dn] = 0;
    var filter: [64]u16 = @splat(0);
    _ = std.unicode.utf8ToUtf16Le(filter[0..], "All Files (*.*)") catch return null;

    var ofn = std.mem.zeroes(w.OPENFILENAMEW);
    ofn.lStructSize = @sizeOf(w.OPENFILENAMEW);
    ofn.hwndOwner = a.window.hwnd;
    ofn.lpstrFile = &file_buf;
    ofn.nMaxFile = file_buf.len;
    ofn.lpstrFilter = &filter;
    ofn.Flags = 0x2; // OFN_OVERWRITEPROMPT
    if (platform.getSaveFileNameW(&ofn) == 0) return null; // cancelled
    var flen: usize = 0;
    while (flen < file_buf.len and file_buf[flen] != 0) flen += 1;
    return file_io.utf16ToUtf8Alloc(a.allocator, file_buf[0..flen]) catch null;
}

pub fn saveFile(a: *App) !void {
    // Unnamed buffer: prompt for a path instead of silently doing nothing
    // (the old `orelse return` made users believe the file was saved).
    if (a.workspace.file_paths.items[a.workspace.active] == null) {
        const picked = promptSaveAs(
            a,
        ) orelse return;
        a.workspace.file_paths.items[a.workspace.active] = picked;
        updateTitle(a, a.window.hwnd);
    }
    const path = a.workspace.file_paths.items[a.workspace.active].?;
    var wbuf: [1024:0]u16 = @splat(0);
    const n = try std.unicode.utf8ToUtf16Le(wbuf[0..], path);
    wbuf[n] = 0;
    const crlf = a.workspace.had_crlf.items.len > a.workspace.active and a.workspace.had_crlf.items[a.workspace.active];
    try file_io.saveBuffer(a.workspace.buffer, @ptrCast(&wbuf), crlf);
    a.workspace.editor.dirty = false;
    a.workspace.file_mtimes.items[a.workspace.active] = fileMtime(@ptrCast(&wbuf));
    var msg: [128]u8 = undefined;
    const note = std.fmt.bufPrint(&msg, "Saved {s}", .{std.fs.path.basename(path)}) catch "Saved";
    a.notify.push(note);
}

/// A save failure the user can see (adversarial review r2, P0-5): the bare
/// `catch {}` at the call sites made read-only files, locked targets, full
/// disks and overlong paths look like a silent no-op while the success path
/// pushed "Saved ...".
pub fn notifySaveFailure(a: *App, e: anyerror) void {
    const path = if (a.workspace.file_paths.items.len > a.workspace.active)
        a.workspace.file_paths.items[a.workspace.active]
    else
        null;
    var msg: [160]u8 = undefined;
    const note = std.fmt.bufPrint(&msg, "Save failed ({s}): {s}", .{
        @errorName(e),
        if (path) |p| std.fs.path.basename(p) else "untitled",
    }) catch "Save failed";
    a.notify.push(note);
}

/// saveFile with the failure notification attached.
pub fn saveFileNotify(a: *App) void {
    saveFile(a) catch |e| notifySaveFailure(a, e);
}
