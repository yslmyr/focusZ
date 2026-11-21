// buffer/editor lifecycle, session, clipboard (focus editors.jai).
const std = @import("std");

const render = @import("render.zig");
const Buffer = @import("buffer.zig").Buffer;
const EditNotification = @import("buffer.zig").EditNotification;
const Editor = @import("editor.zig").Editor;
const file_io = @import("file_io.zig");
const wchar = @import("wchar.zig");
const i18n = @import("i18n.zig");
const build = @import("build_system.zig");
const langs_data = @import("langs_data.zig");
const SmallBuf = @import("small_buf.zig").SmallBuf;
const app_mod = @import("app.zig");

const App = app_mod.App;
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
const invalidate = app_mod.invalidate;
pub fn activatePane(a: *App, i: usize) void {
    if (a.layout.panes.items.len == 0) return;
    const idx = @min(i, a.layout.panes.items.len - 1);
    // focus: the viewport lives ON the editor, so activating a pane is just
    // pointing the manager at that pane's editor — no scroll save/restore.
    a.layout.active_pane = idx;
    const e = a.layout.panes.items[idx].editor_idx;
    a.workspace.buffer = a.workspace.slots.items[e].buffer;
    a.workspace.editor = a.workspace.slots.items[e].editor;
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
    const src = a.workspace.slots.items[old_idx].editor;
    const buf = a.workspace.slots.items[old_idx].buffer;
    const e = alloc.create(Editor) catch return;
    e.* = Editor.init(alloc, buf);
    if (src.captureSnapshot(alloc)) |snap_const| {
        var snap = snap_const;
        defer Editor.deinitSnapshot(&snap, alloc);
        e.applySnapshot(&snap, buf) catch {
            const p = src.primary();
            e.setSingle(p.cursor, p.anchor, p.desired_col);
        };
    } else |_| {
        const p = src.primary();
        e.setSingle(p.cursor, p.anchor, p.desired_col);
    }
    e.viewport = src.viewport;
    // ATOMIC slot append: the old tail-array catch {} calls left
    // buffers/editors in place with the tail arrays missing on OOM — a
    // permanent lockstep drift (architecture review 2026-09-23, P1 #1).
    const path_dupe: ?[]u8 = if (a.workspace.slots.items[old_idx].path) |p| (alloc.dupe(u8, p) catch null) else null;
    const new_idx = appendSlot(a, buf, e, path_dupe, .{
        .had_crlf = if (old_idx < a.workspace.slots.items.len) a.workspace.slots.items[old_idx].had_crlf else false,
        .mtime = if (old_idx < a.workspace.slots.items.len) a.workspace.slots.items[old_idx].mtime else null,
    }) catch {
        // failure hands ownership back (appendSlot contract): the shared
        // Buffer still belongs to the original slot, but this duplicate
        // editor and the path copy are ours to free.
        e.deinit();
        alloc.destroy(e);
        if (path_dupe) |pd| alloc.free(pd);
        return;
    };
    a.workspace.slots.items[new_idx].encoding = a.workspace.slots.items[old_idx].encoding; // duplicate shares the encoding (fixes-recheck P3)
    a.layout.panes.append(alloc, .{ .editor_idx = new_idx }) catch {
        // pane append failed: roll the slot back (the shared Buffer is not
        // destroyed — the original slot still references it). The duplicate
        // Editor became caller-owned again via removeSlot and must be
        // freed here — it used to leak on this path (re-review §六).
        removeSlot(a, new_idx);
        e.deinit();
        alloc.destroy(e);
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

/// Surface the Editor's silent state flags as notifies (r5 P3 / r6 P1-4):
/// ledger dropped by the drift guard, cursors truncated by the 64 cap.
/// Called from afterEdit — the common tail of every edit path (execute()
/// ends here, editors.zig text handling ends here) — so the notice fires
/// at the operation that raised the flag, not at whatever action the user
/// happens to press next.
pub fn selfReportFlags(a: *App) void {
    if (a.workspace.editor.history_dropped) {
        a.workspace.editor.history_dropped = false;
        a.notify.push(i18n.t(.n_undo_dropped));
    }
    if (a.workspace.editor.cursor_limit_hit) {
        a.workspace.editor.cursor_limit_hit = false;
        a.notify.push(i18n.t(.n_cursor_limit));
    }
}

/// Clamp to a codepoint boundary (r6 P3): a byte-granular @min can land a
/// cursor mid-UTF-8-sequence after a wholesale replace shrank the buffer —
/// the next keystroke would split the character. p == buf.len is legal
/// (EOF cursor): at() would read text[text.len] out of bounds there, and
/// migratePos's full_replace branch feeds it exactly that for every
/// sibling cursor parked at EOF (adversarial review of step #2, P1-2).
pub fn clampToCodepoint(buf: *const Buffer, pos: usize) usize {
    const p = @min(pos, buf.len);
    if (p > 0 and p < buf.len and (buf.at(p) & 0xC0) == 0x80) return buf.prevChar(p);
    return p;
}

// ---- Edit_Notification consumers (report step #2, focus buffer.jai:1903) ----
// One {offset, delta} notification per text mutation, collected by the
// Buffer primitives and applied here to every editor that SHARES the buffer
// but didn't perform the edit: cursors/anchors migrate, the viewport anchor
// follows the line delta, and the undo ledger SHIFTS instead of being burnt
// by the drift guard — the sibling keeps its history across the other
// pane's edits.

/// Where one position lands after the edit. Deletion start stays put; a
/// position inside the deleted range clamps to its start; positions at or
/// after an insertion follow it.
fn migratePos(buf: *const Buffer, pos: usize, n: EditNotification) usize {
    if (n.full_replace) return clampToCodepoint(buf, pos);
    if (n.delta >= 0) {
        if (pos >= n.offset) return pos + @as(usize, @intCast(n.delta));
        return pos;
    }
    const d: usize = @intCast(-n.delta);
    if (pos > n.offset + d) return pos - d;
    if (pos > n.offset) return n.offset; // inside the deleted range
    return pos; // at or before the deletion start: stays
}

fn migrateSnapshot(snap: *@import("editor.zig").CursorSnapshot, buf: *const Buffer, n: EditNotification) void {
    snap.one.cursor = migratePos(buf, snap.one.cursor, n);
    snap.one.anchor = migratePos(buf, snap.one.anchor, n);
    for (snap.many) |*cp| {
        cp.cursor = migratePos(buf, cp.cursor, n);
        cp.anchor = migratePos(buf, cp.anchor, n);
    }
}

fn editOverlapsRecord(rec: @import("editor.zig").Edit, is_undo_stack: bool, n: EditNotification) bool {
    const is_live_span = (is_undo_stack and rec.kind == .insert) or (!is_undo_stack and rec.kind == .delete);
    if (is_live_span and rec.text.len > 0) {
        const rec_end = rec.pos + rec.text.len;
        if (n.delta > 0) {
            return n.offset > rec.pos and n.offset < rec_end;
        } else if (n.delta < 0) {
            const del_end = n.offset + @as(usize, @intCast(-n.delta));
            return n.offset < rec_end and del_end > rec.pos;
        }
    } else if (n.delta < 0) {
        const del_end = n.offset + @as(usize, @intCast(-n.delta));
        return n.offset < rec.pos and rec.pos < del_end;
    }
    return false;
}

fn stackOverlapsEdit(stack: *const std.ArrayList(@import("editor.zig").Edit), is_undo_stack: bool, n: EditNotification) bool {
    for (stack.items) |rec| {
        if (editOverlapsRecord(rec, is_undo_stack, n)) return true;
    }
    return false;
}

fn shiftLedger(stack: *std.ArrayList(@import("editor.zig").Edit), buf: *const Buffer, n: EditNotification) void {
    for (stack.items) |*rec| {
        rec.pos = migratePos(buf, rec.pos, n);
        if (rec.cursors_before) |*cb| migrateSnapshot(cb, buf, n);
        if (rec.cursors_after) |*ca| migrateSnapshot(ca, buf, n);
    }
}

/// Apply one notification to a sibling editor.
pub fn applyEditNotification(e: *Editor, buf: *Buffer, n: EditNotification) void {
    if (e.cursors_buf.items.len > 0) {
        for (e.cursors_buf.items) |*cp| {
            cp.cursor = migratePos(buf, cp.cursor, n);
            cp.anchor = migratePos(buf, cp.anchor, n);
        }
        e.normalizeCursors();
    } else {
        e.inline_primary[0].cursor = migratePos(buf, e.inline_primary[0].cursor, n);
        e.inline_primary[0].anchor = migratePos(buf, e.inline_primary[0].anchor, n);
    }
    // Viewport anchor (line-based): edits above the top row move it by the
    // line delta, then clamp to the new row count. Edits below don't move it.
    if (n.lines_delta != 0) {
        const top = @min(e.viewport.scroll_line, buf.lineCount() -| 1);
        if (n.offset <= buf.lineStart(top)) {
            const moved = @as(isize, @intCast(e.viewport.scroll_line)) + n.lines_delta;
            e.viewport.scroll_line = if (moved < 0) 0 else @intCast(moved);
        }
        e.viewport.scroll_line = @min(e.viewport.scroll_line, buf.lineCount() -| 1);
    }
    if (n.full_replace or stackOverlapsEdit(&e.undo_stack, true, n) or stackOverlapsEdit(&e.redo_stack, false, n)) {
        e.clearUndoRedo(); // overlapping or full-replace edits make shifted byte offsets unsafe to undo/redo
    } else {
        shiftLedger(&e.undo_stack, buf, n);
        shiftLedger(&e.redo_stack, buf, n);
        if (e.pending_before_snapshot) |*pbs| migrateSnapshot(pbs, buf, n);
    }
    for (e.cursor_history.items) |*snap| migrateSnapshot(snap, buf, n);
    // The sibling is now RECONCILED with reality: the drift guard must treat
    // the serial as observed, not as foreign change to burn the ledger over.
    e.last_seen_serial = buf.edit_serial;
}

/// Consume the active buffer's pending notifications for every OTHER editor
/// on the same buffer (the editing pane manages its own cursor). Runs at
/// the head of afterEdit, before any scroll/clamp work.
fn flushSiblingEditors(a: *App) void {
    const buf = a.workspace.buffer;
    if (buf.notifications.items.len == 0) return;
    for (a.workspace.slots.items) |slot| {
        if (slot.buffer != buf) continue;
        if (slot.editor == a.workspace.editor) continue;
        for (buf.notifications.items) |n| applyEditNotification(slot.editor, buf, n);
    }
    buf.notifications.clearRetainingCapacity();
}

pub fn afterEdit(a: *App, hwnd: w.HWND) void {
    selfReportFlags(a); // every edit path converges here (r6 P1-4): flags surface at the operation, not three unrelated switch arms
    // The navigation history on THIS buffer rides each edit's line delta
    // BEFORE the flush clears the notification list (report step #5:
    // history points must survive edits).
    for (a.workspace.buffer.notifications.items) |n| {
        @import("history.zig").shiftForEdit(a, n);
    }
    flushSiblingEditors(a); // report #2: siblings reconcile BEFORE any scroll/clamp work
    // LSP didChange (debounced in the manager): a real text edit on a
    // TypeScript-family buffer arms the pending sync.
    if (a.workspace.buffer.edit_serial != a.painter.last_edit_serial) {
        if (a.workspace.slots.items.len > a.workspace.active) {
            if (a.workspace.slots.items[a.workspace.active].path) |lp| {
                @import("lsp/manager.zig").onChange(a, lp, a.workspace.buffer);
            }
        }
    }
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
    // [modified on disk] rides here too (report step #6): the state-bar
    // banner only covers the ACTIVE file; the title must answer "has
    // anything changed underneath me" for the window as a whole.
    var buf: [1024:0]u16 = @splat(0);
    var utf8buf: [512]u8 = undefined;
    const base = if (a.workspace.slots.items[a.workspace.active].path) |fp| fp else "untitled";
    const name = std.fs.path.basename(base);
    const dir = std.fs.path.dirname(base) orelse "";
    const title = std.fmt.bufPrint(&utf8buf, "{s}{s}{s} • {s} • Focused [build {s}]", .{
        name,
        if (a.workspace.editor.dirty) " *" else "",
        if (a.workspace.disk_modified) " [modified on disk]" else "",
        dir,
        build_stamp,
    }) catch return;
    _ = wchar.toUtf16Z(buf[0..], title) catch return;
    platform.setTitle(.{ .handle = hwnd }, @ptrCast(&buf));
}

// ---- clipboard (CF_UNICODETEXT via Win32) ----
pub fn clipboardCopy(a: *App, text: []const u8) void {
    if (text.len == 0) return;
    // Exact-size conversion via std (ponytail-audit r2 #2): the old path
    // hand-counted UTF-16 units, allocated, then re-encoded — the fixed
    // 64K-unit stack buffer it replaced had silently truncated ~128KB+
    // selections (adversarial review r2, P0-4). utf8ToUtf16LeAlloc sizes
    // internally; .ignore keeps clipboard output valid on any input.
    const wtext = std.unicode.utf8ToUtf16LeAlloc(a.allocator, text) catch return;
    defer a.allocator.free(wtext);
    if (wtext.len == 0) return;
    platform.clipboardWrite(a.window.hwnd, wtext);
}

// Context-free clipboard read moved to file_io (the palette imports it
// there; architecture review 2026-09-26, A5). Re-exported for callers.
pub const clipboardReadText = file_io.clipboardReadText;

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

// (cursorHistoryPush removed: the byte-offset history was replaced by
// history.zig's (slot,line) entries — report step #5.)

pub fn rememberClosedEditor(a: *App, path: ?[]u8) void {
    if (path) |pp| {
        const alloc = a.allocator;
        if (a.workspace.closed_len == closed_max) alloc.free(a.workspace.closed_paths[a.workspace.closed_next]);
        a.workspace.closed_paths[a.workspace.closed_next] = pp;
        a.workspace.closed_next = (a.workspace.closed_next + 1) % closed_max;
        if (a.workspace.closed_len < closed_max) a.workspace.closed_len += 1;
    }
}

pub fn freeClosedPaths(a: *App) void {
    if (a.workspace.closed_len == 0) return;
    const start = (a.workspace.closed_next + closed_max - a.workspace.closed_len) % closed_max;
    var i: usize = 0;
    while (i < a.workspace.closed_len) : (i += 1) {
        const idx = (start + i) % closed_max;
        a.allocator.free(a.workspace.closed_paths[idx]);
        a.workspace.closed_paths[idx] = &.{};
    }
    a.workspace.closed_len = 0;
    a.workspace.closed_next = 0;
}

/// File metadata is a platform service now (plan §4.1); these forwards keep the
/// many call sites unchanged.
pub fn asyncLoadThread(a: *App) void {
    // page_allocator keeps the big-file load out of the tracked allocator;
    // file_io.loadFile restores BOM/UTF-16/ACP detection the duplicated
    // raw reader skipped (async loads of UTF-16/GBK files used to be mojibake).
    const content = file_io.loadFileEnc(std.heap.page_allocator, &a.loader.path, &a.loader.encoding) catch null;
    a.loader.content = content;
    a.loader.done.store(true, .release);
    _ = platform.postMessage(a.window.hwnd, WM_APP_LOAD_DONE, 0, 0);
}

/// Returns false when a load is already in flight (a second concurrent
/// load would race app.loader.content and leak the first thread — the caller
/// falls back to a synchronous load).
pub fn startAsyncLoad(a: *App, path: []const u8) bool {
    if (a.loader.thread != null) return false;
    _ = wchar.toUtf16Z(a.loader.path[0..], path) catch return false;
    a.loader.content = null;
    a.loader.done.store(false, .release);
    a.loader.thread = std.Thread.spawn(.{}, asyncLoadThread, .{a}) catch return false;
    return true;
}

pub fn finishAsyncLoad(a: *App, hwnd: w.HWND) void {
    finishAsyncLoadInner(a, hwnd) catch |err| {
        platform.trace("finishAsyncLoad failed: {}", .{err});
        a.notify.push(i18n.t(.n_open_failed));
    };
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
    const idx = try appendSlot(a, bp, ep, path_owned, .{
        .had_crlf = norm.had_crlf,
        .mtime = platform.fileMtime(@ptrCast(&a.loader.path)),
    });
    a.workspace.slots.items[idx].encoding = a.loader.encoding;
    if (a.workspace.slots.items[idx].path) |lp| {
        @import("lsp/manager.zig").onOpen(a, lp, bp);
    }
    activateBuffer(a, a.workspace.slots.items.len - 1);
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
    for (a.workspace.slots.items, 0..) |slot, i| {
        if (slot.path) |p| {
            if (std.mem.eql(u8, p, path)) {
                activateBuffer(a, i);
                return;
            }
        }
    }

    var wbuf: [1024:0]u16 = @splat(0);
    _ = try wchar.toUtf16Z(wbuf[0..], path);
    // Large files load on a background thread to keep the UI responsive;
    // when one is already in flight, load synchronously instead .
    if (platform.fileSize(@ptrCast(&wbuf)) > async_load_threshold) {
        if (startAsyncLoad(a, path)) return;
    }
    var sync_encoding: file_io.Encoding = .utf8;
    const content = file_io.loadFileEnc(a.allocator, @ptrCast(&wbuf), &sync_encoding) catch return error.OpenFailed;
    // content is NOT owned by the slot — free it on every path (the manual
    // success-path free leaked it whenever Buffer.init failed, re-review §六).
    defer a.allocator.free(content);
    const norm = stripCrlf(content);
    const sync_had_crlf = norm.had_crlf;

    const bp = try a.allocator.create(Buffer);
    errdefer a.allocator.destroy(bp); // covers create→init failure (bp uninitialized)
    bp.* = try Buffer.init(a.allocator, content[0..norm.len]);
    errdefer bp.deinit();

    const path_owned = try a.allocator.dupe(u8, path);
    errdefer a.allocator.free(path_owned);
    const ep = try a.allocator.create(Editor);
    errdefer a.allocator.destroy(ep);
    ep.* = Editor.init(a.allocator, bp);
    errdefer ep.deinit();
    // ATOMIC append: on failure the arrays roll back and ownership stays
    // here, so the errdefers above are the single cleanup path (the old
    // destroy-only errdefer also skipped bp.deinit — a leak on OOM).
    const idx = try appendSlot(a, bp, ep, path_owned, .{ .had_crlf = sync_had_crlf, .mtime = platform.fileMtime(@ptrCast(&wbuf)) });
    a.workspace.slots.items[idx].encoding = sync_encoding;

    // LSP didOpen (server already running); the lazy start in
    // manager.tick covers the first-ever TS file with its initial sync.
    @import("lsp/manager.zig").onOpen(a, path_owned, bp);

    activateBuffer(a, a.workspace.slots.items.len - 1);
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
    activateBuffer(a, a.workspace.slots.items.len - 1);
}

pub fn closeBuffer(a: *App, hwnd: w.HWND) void {
    if (a.workspace.slots.items.len == 0) return;
    const alloc = a.workspace.slots.items[a.workspace.active].editor.allocator;
    // Pre-allocate the replacement untitled buffer/editor BEFORE destroying the
    // last closing slot so OOM cannot leave workspace.buffer/editor dangling.
    var replacement_b: ?*Buffer = null;
    var replacement_e: ?*Editor = null;
    if (a.workspace.slots.items.len == 1) {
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
        replacement_b = b;
        replacement_e = e0;
    }
    // split panes share one *Buffer across two editors (focus opens the
    // same buffer in the duplicated editor): free it only when this is the
    // last editor referencing it.
    const closing_buf = a.workspace.slots.items[a.workspace.active].buffer;
    var refs: usize = 0;
    for (a.workspace.slots.items) |slot| {
        if (slot.buffer == closing_buf) refs += 1;
    }
    a.workspace.slots.items[a.workspace.active].editor.deinit();
    alloc.destroy(a.workspace.slots.items[a.workspace.active].editor);
    if (refs <= 1) {
        closing_buf.deinit();
        alloc.destroy(closing_buf);
    }
    // Record the closed path for Ctrl+Shift+T (reopen closed editor): the
    // ring buffer takes ownership and frees on eviction/overwrite; the old
    // code freed here and rememberClosedEditor never ran, leaving the
    // reopen command permanently empty (architecture review 2026-09-23 #8).
    rememberClosedEditor(a, a.workspace.slots.items[a.workspace.active].path);
    // LSP didClose + drop diagnostics for the closed file.
    if (a.workspace.slots.items[a.workspace.active].path) |closed_path| {
        @import("lsp/manager.zig").onClose(a, closed_path);
    }
    const closed_slot = a.workspace.active;
    removeSlot(a, a.workspace.active);
    // History entries ride the same slot renumbering as panes: entries FOR
    // the closed buffer die, higher slots shift down — a stale {slot=1}
    // must not start pointing at the buffer that REPLACED it (step-#5
    // review P1-3).
    @import("history.zig").onCloseSlot(a, closed_slot);
    // fix panes: the one pointing AT the removed editor moves to the
    // clamped index; higher indices shift down.
    {
        const new_len = a.workspace.slots.items.len;
        for (a.layout.panes.items) |*pane| {
            if (pane.editor_idx == a.workspace.active) {
                pane.editor_idx = @min(a.workspace.active, new_len -| 1);
            } else if (pane.editor_idx > a.workspace.active) {
                pane.editor_idx -= 1;
            }
        }
    }

    if (a.workspace.slots.items.len == 0) {
        a.workspace.slots.appendAssumeCapacity(.{
            .buffer = replacement_b.?,
            .editor = replacement_e.?,
        });
        a.workspace.active = 0;
    } else if (a.workspace.active >= a.workspace.slots.items.len) {
        a.workspace.active = a.workspace.slots.items.len - 1;
    }
    a.workspace.buffer = a.workspace.slots.items[a.workspace.active].buffer;
    a.workspace.editor = a.workspace.slots.items[a.workspace.active].editor;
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
    a.workspace.slots.items[idx].buffer.lang = if (a.workspace.slots.items[idx].path) |fp| langs_data.detect(fp) else null;
    a.workspace.buffer = a.workspace.slots.items[idx].buffer;
    a.workspace.editor = a.workspace.slots.items[idx].editor;
    // The wrap row table is content-keyed on the ACTIVE buffer's edit serial:
    // a different document with the same line count and width would hit the
    // stale key and reuse the previous document's visual rows (architecture
    // review 2026-09-23, P1 折行缓存缺少文档身份).
    a.layout.wrap_key = 0;
    // the active pane now shows this buffer; its scroll rides on the editor
    if (a.layout.panes.items.len > 0) a.layout.panes.items[a.layout.active_pane].editor_idx = idx;
    app_mod.closeOverlay(a); // canonical state-root reset (fixes-recheck r2 P3: 4 inline copies)
    a.workspace.disk_modified = false;
    clampScroll(
        a,
    );
}

/// Append one open-document slot ATOMICALLY (architecture review
/// 2026-09-23, P1 #1): one ArrayList(BufferSlot) record since batch ③
/// (2026-09-26, A3) — the five parallel lists (and their lockstep drift)
/// are gone, so a single append either lands whole or not at all.
///
/// Ownership contract (architecture review 2026-09-26, A1): on SUCCESS
/// b/e/path move into the slot; on FAILURE the append rolls back and
/// ownership of b/e/path stays with the CALLER — appendSlot destroys and
/// frees nothing, so a caller-side errdefer is the single cleanup path.
pub fn appendSlot(
    a: *App,
    b: *Buffer,
    e: *Editor,
    path: ?[]u8,
    opts: struct { had_crlf: bool = false, mtime: ?u64 = null },
) !usize {
    const idx = a.workspace.slots.items.len;
    // NOTE: deliberately NO errdefer. The single append is atomic, so on
    // failure nothing was added and ownership of b/e/path trivially stays
    // with the caller. An unconditional pop here used to eject the last
    // LEGITIMATE slot on every failure — an unreachable-slot leak with
    // active possibly past the end (rectification re-review, regression #3).
    try a.workspace.slots.append(a.allocator, .{
        .buffer = b,
        .editor = e,
        .path = path,
        .had_crlf = opts.had_crlf,
        .mtime = opts.mtime,
    });
    return idx;
}

/// Remove slot idx. The caller must have taken ownership of the path
/// (closeBuffer hands it to the closed-history ring) and of the
/// buffer/editor (closeBuffer frees them by reference count).
pub fn removeSlot(a: *App, idx: usize) void {
    _ = a.workspace.slots.orderedRemove(idx);
}

/// Compare the active file's mtime with the recorded one (1s timer).
pub fn checkDiskModification(a: *App) void {
    syncDirWatchers(a); // report step #6: keep the watcher set in step with open files
    if (a.workspace.slots.items.len == 0) return;
    const path = a.workspace.slots.items[a.workspace.active].path orelse {
        if (a.workspace.disk_modified) {
            a.workspace.disk_modified = false;
            invalidate(a, a.window.hwnd);
        }
        return;
    };
    var wbuf: [1024:0]u16 = @splat(0);
    _ = wchar.toUtf16Z(wbuf[0..], path) catch return;
    const now_mtime = platform.fileMtime(@ptrCast(&wbuf));
    const recorded = a.workspace.slots.items[a.workspace.active].mtime;
    const modified = (now_mtime != null and recorded != null and now_mtime.? != recorded.?);
    if (modified != a.workspace.disk_modified) {
        a.workspace.disk_modified = modified;
        invalidate(a, a.window.hwnd);
    }
}

/// Re-check EVERY open file's mtime and refresh the [modified on disk]
/// state — the directory watcher's WM_APP+5 handler. Event-driven replaces
/// the 1s-per-active-file-only poll: a background write to a BACKGROUND
// tab now lights its dirty flag too.
pub fn checkAllDiskModifications(a: *App) void {
    var wbuf: [1024:0]u16 = @splat(0);
    // The open search palette's cache is now stale (focus finder.jai's
    // need_to_refresh_results): flag it so the next keystroke rebuilds
    // instead of searching last session's snapshot (report step #7 — the
    // low-risk half of the request-generation model).
    a.search.cache_stale = true;
    for (a.workspace.slots.items) |*slot| {
        const path = slot.path orelse continue;
        _ = wchar.toUtf16Z(wbuf[0..], path) catch continue;
        const now_mtime = platform.fileMtime(@ptrCast(&wbuf));
        if (now_mtime != null and slot.mtime != null and now_mtime.? != slot.mtime.?) {
            slot.editor.dirty = true; // surface on the tab/status like an unsaved edit
            // The active file keeps its softer [modified on disk] banner.
            if (slot == &a.workspace.slots.items[a.workspace.active]) {
                a.workspace.disk_modified = true;
            }
            updateTitle(a, a.window.hwnd); // the flag rides the title now (report step #6)
            invalidate(a, a.window.hwnd);
        }
    }
}

/// Sync the directory watcher set with the open files' distinct folders
/// (report step #6): start watchers for unseen dirs, stop watchers whose
/// dir no open file uses anymore. Called from the 1s timer (cheap: a few
/// wide-string compares; the 1s cadence only bounds NEW-file latency).
fn syncDirWatchers(a: *App) void {
    if (a.window.hwnd == null) return;
    var wbuf: [1024:0]u16 = @splat(0);

    // Desired set: distinct parent dirs of open files.
    const max_dirs = 8;
    var wanted: [max_dirs][520:0]u16 = undefined;
    var wanted_n: usize = 0;
    for (a.workspace.slots.items) |slot| {
        const path = slot.path orelse continue;
        const dir = std.fs.path.dirname(path) orelse continue;
        const n = wchar.toUtf16Z(wbuf[0..], dir) catch continue;
        var known = false;
        for (wanted[0..wanted_n]) |wd| {
            if (std.mem.eql(u16, wd[0..std.mem.len(@as([*:0]const u16, @ptrCast(&wd)))], wbuf[0..n])) {
                known = true;
                break;
            }
        }
        if (!known and wanted_n < max_dirs and n <= wanted[0].len) {
            wanted[wanted_n] = @splat(0);
            @memcpy(wanted[wanted_n][0..n], wbuf[0..n]);
            wanted_n += 1;
        }
    }

    // Stop watchers whose dir left the set.
    var i: usize = 0;
    while (i < a.dir_watchers.items.len) {
        const dw = a.dir_watchers.items[i];
        var still_wanted = false;
        for (wanted[0..wanted_n]) |wd| {
            if (std.mem.eql(u16, dw.dir_path[0..std.mem.len(@as([*:0]const u16, @ptrCast(&dw.dir_path)))], wd[0..std.mem.len(@as([*:0]const u16, @ptrCast(&wd)))])) {
                still_wanted = true;
                break;
            }
        }
        if (still_wanted) {
            i += 1;
        } else {
            platform.stopDirWatcher(dw);
            _ = a.dir_watchers.swapRemove(i);
        }
    }
    // Start watchers for new dirs.
    for (wanted[0..wanted_n]) |wd| {
        var have = false;
        for (a.dir_watchers.items) |dw| {
            if (std.mem.eql(u16, dw.dir_path[0..std.mem.len(@as([*:0]const u16, @ptrCast(&dw.dir_path)))], wd[0..std.mem.len(@as([*:0]const u16, @ptrCast(&wd)))])) {
                have = true;
                break;
            }
        }
        if (!have) {
            if (platform.startDirWatcher(wd[0..std.mem.len(@as([*:0]const u16, @ptrCast(&wd)))], a.window.hwnd)) |dw| {
                a.dir_watchers.append(a.allocator, dw) catch {
                    platform.stopDirWatcher(dw);
                };
            }
            // start failure (network dir etc.): the 1s mtime check still covers the active file.
        }
    }
}

pub fn openBufferList(a: *App) void {
    // switch_between_open_files
    activateBuffer(a, (a.workspace.active + 1) % a.workspace.slots.items.len);
}

/// Convert leading indentation of the whole buffer to tabs or 4-spaces.
pub fn convertIndentation(a: *App, to_tabs: bool) void {
    const alloc = a.allocator;
    var out = std.ArrayList(u8).empty;
    defer out.deinit(alloc);
    var scratch: SmallBuf(u8, 8192) = .{};
    defer scratch.deinit();
    const tab = @max(1, a.painter.tab_size);
    const total_lines = a.workspace.buffer.lineCount();
    var line: usize = 0;
    while (line < total_lines) : (line += 1) {
        const content = a.workspace.buffer.lineContentInto(line, &scratch);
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
    // Whole-buffer replacement that is NOT an edit. On OOM the buffer is
    // untouched — RETURN, keeping the ledger and flags as they were
    // (fixes-recheck r4 P3 #a: the previous `catch {}` burned history on a
    // no-op failure). A conversion IS a content change: dirty follows.
    if (a.workspace.buffer.replaceAll(out.items)) |_| {
        a.workspace.editor.clearUndoRedo();
        a.workspace.editor.dirty = true;
        if (a.workspace.editor.cursors_buf.items.len > 0) {
            for (a.workspace.editor.cursors_buf.items) |*cp| {
                cp.cursor = clampToCodepoint(a.workspace.buffer, cp.cursor);
                cp.anchor = clampToCodepoint(a.workspace.buffer, cp.anchor);
            }
            a.workspace.editor.normalizeCursors();
        } else {
            const p = a.workspace.editor.primary();
            a.workspace.editor.setSingle(
                clampToCodepoint(a.workspace.buffer, p.cursor),
                clampToCodepoint(a.workspace.buffer, p.anchor),
                p.desired_col,
            );
        }
    } else |err| {
        platform.trace("convertIndentation replaceAll failed: {}", .{err});
        a.notify.push(i18n.t(.n_op_failed));
    }
}

// ---- copy/cut/paste (VS Code multi-cursor + whole-line semantics) ----
pub const CopyRange = struct { start: usize, end: usize };

pub const CopyPayload = struct {
    text: []u8,
    segments: [][]u8,
    ranges: []CopyRange,
    whole_line: bool,

    pub fn deinit(self: *CopyPayload, alloc: std.mem.Allocator) void {
        if (self.text.len > 0) alloc.free(self.text);
        for (self.segments) |seg| alloc.free(seg);
        if (self.segments.len > 0) alloc.free(self.segments);
        if (self.ranges.len > 0) alloc.free(self.ranges);
        self.* = .{
            .text = &.{},
            .segments = &.{},
            .ranges = &.{},
            .whole_line = false,
        };
    }
};

/// Build multi-cursor clipboard payload:
/// - Any non-empty selection across cursors -> extract each cursor's range,
///   joined by '\n' (`whole_line = false`).
/// - All empty carets -> VS Code whole-line copy deduplicated by unique line
///   (`whole_line = true`, `segments` hold line contents without EOL, `text`
///   ends each line with '\n', `ranges` hold line byte spans including EOL).
pub fn computeCopyPayload(ed: *const Editor, buf: *const Buffer, alloc: std.mem.Allocator) !CopyPayload {
    const all = ed.allCursors();
    if (ed.hasAnySelection()) {
        const segments = try alloc.alloc([]u8, all.len);
        var built: usize = 0;
        errdefer {
            for (segments[0..built]) |seg| alloc.free(seg);
            alloc.free(segments);
        }
        const ranges = try alloc.alloc(CopyRange, all.len);
        errdefer alloc.free(ranges);

        var joined: std.ArrayListUnmanaged(u8) = .empty;
        defer joined.deinit(alloc);

        for (all, 0..) |cp, i| {
            const s = cp.start();
            const e = cp.end();
            ranges[i] = .{ .start = s, .end = e };
            const seg = try alloc.alloc(u8, e - s);
            _ = buf.copyRange(s, e, seg);
            segments[i] = seg;
            built += 1;
            if (i > 0) try joined.append(alloc, '\n');
            try joined.appendSlice(alloc, seg);
        }
        const text = try joined.toOwnedSlice(alloc);
        return .{
            .text = text,
            .segments = segments,
            .ranges = ranges,
            .whole_line = false,
        };
    }

    // All empty carets: deduplicate lines in ascending cursor order.
    var line_indices_stack: [64]usize = undefined;
    var line_indices_heap: ?[]usize = null;
    defer if (line_indices_heap) |h| alloc.free(h);
    const unique_lines_buf: []usize = if (all.len <= 64) line_indices_stack[0..all.len] else blk: {
        line_indices_heap = try alloc.alloc(usize, all.len);
        break :blk line_indices_heap.?;
    };
    var ulen: usize = 0;
    for (all) |cp| {
        const ln = buf.byteToLineCol(cp.cursor).line;
        if (ulen == 0 or unique_lines_buf[ulen - 1] != ln) {
            unique_lines_buf[ulen] = ln;
            ulen += 1;
        }
    }

    const unique_lines = unique_lines_buf[0..ulen];
    const segments = try alloc.alloc([]u8, unique_lines.len);
    var built: usize = 0;
    errdefer {
        for (segments[0..built]) |seg| alloc.free(seg);
        alloc.free(segments);
    }
    const ranges = try alloc.alloc(CopyRange, unique_lines.len);
    errdefer alloc.free(ranges);

    var joined: std.ArrayListUnmanaged(u8) = .empty;
    defer joined.deinit(alloc);

    for (unique_lines, 0..) |ln, k| {
        const lstart = buf.lineColToByte(ln, 0);
        const no_nl = buf.lineLenNoNewline(ln);
        const has_nl = (ln + 1 < buf.lineCount());
        const lend = lstart + no_nl + @as(usize, if (has_nl) 1 else 0);
        ranges[k] = .{ .start = lstart, .end = lend };
        const seg = try alloc.alloc(u8, no_nl);
        _ = buf.copyRange(lstart, lstart + no_nl, seg);
        segments[k] = seg;
        built += 1;
        try joined.appendSlice(alloc, seg);
        try joined.append(alloc, '\n');
    }
    const text = try joined.toOwnedSlice(alloc);
    return .{
        .text = text,
        .segments = segments,
        .ranges = ranges,
        .whole_line = true,
    };
}

fn storeCopyMeta(a: *App, payload: *CopyPayload) void {
    a.clipboard_meta.deinit(a.allocator);
    a.clipboard_meta = .{
        .last_copy_text = payload.text,
        .last_copy_segments = payload.segments,
        .last_copy_whole_line = payload.whole_line,
    };
    if (payload.ranges.len > 0) a.allocator.free(payload.ranges);
    payload.* = .{
        .text = &.{},
        .segments = &.{},
        .ranges = &.{},
        .whole_line = false,
    };
}

pub fn copyRangeToClipboard(a: *App) CopyRange {
    var payload = computeCopyPayload(a.workspace.editor, a.workspace.buffer, a.allocator) catch return .{ .start = 0, .end = 0 };
    const ret = if (payload.ranges.len > 0) payload.ranges[0] else CopyRange{ .start = 0, .end = 0 };
    clipboardCopy(a, payload.text);
    storeCopyMeta(a, &payload);
    return ret;
}

pub fn doCopy(a: *App) void {
    _ = copyRangeToClipboard(a);
}

pub fn doCut(a: *App, hwnd: w.HWND) void {
    var payload = computeCopyPayload(a.workspace.editor, a.workspace.buffer, a.allocator) catch return;
    clipboardCopy(a, payload.text);
    const ed = a.workspace.editor;
    const buf = a.workspace.buffer;
    const all = ed.allCursors();
    var plans_stack: [64]Editor.CursorEditPlan = undefined;
    var plans_heap: ?[]Editor.CursorEditPlan = null;
    defer if (plans_heap) |h| ed.allocator.free(h);
    const plans: ?[]Editor.CursorEditPlan = if (all.len <= 64) plans_stack[0..all.len] else blk: {
        plans_heap = ed.allocator.alloc(Editor.CursorEditPlan, all.len) catch null;
        break :blk plans_heap;
    };
    if (plans) |ps| {
        if (!payload.whole_line) {
            for (all, 0..) |cp, i| {
                const s = cp.start();
                ps[i] = .{ .del_start = s, .del_end = cp.end(), .new_cursor = s, .new_anchor = s };
            }
        } else {
            for (all, 0..) |cp, i| {
                const ln = buf.byteToLineCol(cp.cursor).line;
                const lstart = buf.lineColToByte(ln, 0);
                const last_on_line = (i + 1 == all.len) or (buf.byteToLineCol(all[i + 1].cursor).line != ln);
                const lend = if (last_on_line) blk: {
                    const no_nl = buf.lineLenNoNewline(ln);
                    const has_nl = (ln + 1 < buf.lineCount());
                    break :blk lstart + no_nl + @as(usize, if (has_nl) 1 else 0);
                } else lstart;
                ps[i] = .{ .del_start = lstart, .del_end = lend, .new_cursor = lstart, .new_anchor = lstart };
            }
        }
        ed.applyEditAcrossCursors(buf, ps) catch |err| {
            platform.trace("doCut applyEditAcrossCursors failed: {}", .{err});
            a.notify.push(i18n.t(.n_op_failed));
        };
    }
    storeCopyMeta(a, &payload);
    afterEdit(a, hwnd);
}

fn buildCutLineSidePayload(ed: *const Editor, buf: *const Buffer, alloc: std.mem.Allocator, to_end: bool) !struct { text: []u8, segments: [][]u8 } {
    const all = ed.allCursors();
    const segments = try alloc.alloc([]u8, all.len);
    var built: usize = 0;
    errdefer {
        for (segments[0..built]) |seg| alloc.free(seg);
        alloc.free(segments);
    }
    var joined: std.ArrayListUnmanaged(u8) = .empty;
    defer joined.deinit(alloc);

    for (all, 0..) |cp, i| {
        var s: usize = cp.start();
        var e: usize = cp.end();
        if (s == e) {
            const lc = buf.byteToLineCol(cp.cursor);
            if (to_end) {
                var lend = buf.lineColToByte(lc.line, std.math.maxInt(usize));
                if (lend > 0 and lend < buf.len and buf.atByte(lend - 1) == '\r' and buf.atByte(lend) == '\n') {
                    lend -= 1;
                }
                s = cp.cursor;
                e = if (lend > cp.cursor) lend else cp.cursor;
            } else {
                const lstart = buf.lineColToByte(lc.line, 0);
                s = if (lstart < cp.cursor) lstart else cp.cursor;
                e = cp.cursor;
            }
        }
        const seg = try alloc.alloc(u8, e - s);
        _ = buf.copyRange(s, e, seg);
        segments[i] = seg;
        built += 1;
        if (i > 0) try joined.append(alloc, '\n');
        try joined.appendSlice(alloc, seg);
    }
    const text = try joined.toOwnedSlice(alloc);
    return .{ .text = text, .segments = segments };
}

pub fn doCutLineSide(a: *App, hwnd: w.HWND, to_end: bool) void {
    const ed = a.workspace.editor;
    const buf = a.workspace.buffer;
    if (buildCutLineSidePayload(ed, buf, a.allocator, to_end)) |payload| {
        clipboardCopy(a, payload.text);
        a.clipboard_meta.deinit(a.allocator);
        a.clipboard_meta = .{
            .last_copy_text = payload.text,
            .last_copy_segments = payload.segments,
            .last_copy_whole_line = false,
        };
    } else |err| {
        platform.trace("doCutLineSide payload failed: {}", .{err});
        a.notify.push(i18n.t(.n_op_failed));
    }
    if (to_end) {
        ed.deleteToLineEnd(buf) catch |err| {
            platform.trace("doCutLineSide deleteToLineEnd failed: {}", .{err});
            a.notify.push(i18n.t(.n_op_failed));
        };
    } else {
        ed.deleteToLineStart(buf) catch |err| {
            platform.trace("doCutLineSide deleteToLineStart failed: {}", .{err});
            a.notify.push(i18n.t(.n_op_failed));
        };
    }
    afterEdit(a, hwnd);
}

/// Pure multi-cursor paste engine (LF-normalizes `\r\n`, then applies VS Code rules:
/// internal segment match, external line-count 1:1 distribution incl. trailing EOL,
/// single-cursor whole-line paste-above keeping column, or full-text broadcast).
pub fn applyPasteText(
    ed: *Editor,
    buf: *const Buffer,
    raw_text: []const u8,
    meta: ?*const App.ClipboardMeta,
) !void {
    if (raw_text.len == 0) return;

    var stripped_owned: ?[]u8 = null;
    defer if (stripped_owned) |h| ed.allocator.free(h);
    const text: []const u8 = if (std.mem.indexOfScalar(u8, raw_text, '\r') != null) blk: {
        const copy = try ed.allocator.dupe(u8, raw_text);
        stripped_owned = copy;
        const r = stripCrlf(copy);
        break :blk copy[0..r.len];
    } else raw_text;
    if (text.len == 0) return;

    const all = ed.allCursors();
    const n = all.len;
    const internal_match = if (meta) |m|
        m.last_copy_text.len > 0 and std.mem.eql(u8, text, m.last_copy_text)
    else
        false;

    var plans_stack: [64]Editor.CursorEditPlan = undefined;
    var plans_heap: ?[]Editor.CursorEditPlan = null;
    defer if (plans_heap) |h| ed.allocator.free(h);
    const plans: []Editor.CursorEditPlan = if (n <= 64) plans_stack[0..n] else blk: {
        plans_heap = try ed.allocator.alloc(Editor.CursorEditPlan, n);
        break :blk plans_heap.?;
    };

    // Case C: single empty cursor + internal whole-line copy -> paste above current line, keeping column.
    if (n == 1 and all[0].isEmpty() and internal_match and meta.?.last_copy_whole_line) {
        var extra_nl_buf: ?[]u8 = null;
        defer if (extra_nl_buf) |h| ed.allocator.free(h);
        const ins_line: []const u8 = if (text[text.len - 1] == '\n') text else blk: {
            const b = try ed.allocator.alloc(u8, text.len + 1);
            @memcpy(b[0..text.len], text);
            b[text.len] = '\n';
            extra_nl_buf = b;
            break :blk b;
        };
        const lc = buf.byteToLineCol(all[0].cursor);
        const lstart = buf.lineColToByte(lc.line, 0);
        plans[0] = .{
            .del_start = lstart,
            .del_end = lstart,
            .insert = ins_line,
            .new_cursor = all[0].cursor + ins_line.len,
            .new_anchor = all[0].cursor + ins_line.len,
            .new_desired_col = lc.col,
        };
        try ed.applyEditAcrossCursors(buf, plans);
        return;
    }

    // Case A: internal multi-cursor exact match.
    if (n > 1 and internal_match and meta.?.last_copy_segments.len == n) {
        for (all, 0..) |cp, i| {
            const seg = meta.?.last_copy_segments[i];
            const s = cp.start();
            plans[i] = .{
                .del_start = s,
                .del_end = cp.end(),
                .insert = seg,
                .new_cursor = s + seg.len,
                .new_anchor = s + seg.len,
            };
        }
        try ed.applyEditAcrossCursors(buf, plans);
        return;
    }

    // Case B: external line-count 1:1 distribution (ignoring one trailing EOL from Excel/whole-line copy).
    if (n > 1) {
        const effective = if (text.len > 0 and text[text.len - 1] == '\n') text[0 .. text.len - 1] else text;
        var line_count: usize = 1;
        for (effective) |ch| {
            if (ch == '\n') line_count += 1;
        }
        if (line_count == n) {
            var it = std.mem.splitScalar(u8, effective, '\n');
            var i: usize = 0;
            while (it.next()) |seg| : (i += 1) {
                const s = all[i].start();
                plans[i] = .{
                    .del_start = s,
                    .del_end = all[i].end(),
                    .insert = seg,
                    .new_cursor = s + seg.len,
                    .new_anchor = s + seg.len,
                };
            }
            try ed.applyEditAcrossCursors(buf, plans);
            return;
        }
    }

    // Case D: fallback broadcast full text to every cursor.
    for (all, 0..) |cp, i| {
        const s = cp.start();
        plans[i] = .{
            .del_start = s,
            .del_end = cp.end(),
            .insert = text,
            .new_cursor = s + text.len,
            .new_anchor = s + text.len,
        };
    }
    try ed.applyEditAcrossCursors(buf, plans);
}

pub fn doPaste(a: *App, hwnd: w.HWND) void {
    const text0 = clipboardPaste(a, a.allocator) orelse return;
    defer a.allocator.free(text0);
    if (text0.len > 0) {
        applyPasteText(a.workspace.editor, a.workspace.buffer, text0, &a.clipboard_meta) catch |err| {
            platform.trace("doPaste applyPasteText failed: {}", .{err});
            a.notify.push(i18n.t(.n_op_failed));
        };
        afterEdit(a, hwnd);
    }
}

/// Message pump used while a build runs (keeps the UI responsive).
// ---- session (save/restore open buffers + window placement) ----

/// Parse one "win:x,y,w,h,maximized" session line (platform.Placement).
/// Fields tolerate trailing \r; anything malformed returns null and the
/// launch falls back to the default window position.
pub fn parseWinLine(line_in: []const u8) ?platform.Placement {
    if (!std.mem.startsWith(u8, line_in, "win:")) return null;
    const line = std.mem.trim(u8, line_in, " \t\r");
    var it = std.mem.splitScalar(u8, line[4..], ',');
    var v: [5]i32 = undefined;
    var n: usize = 0;
    while (it.next()) |f| {
        if (n >= v.len) return null;
        v[n] = std.fmt.parseInt(i32, f, 10) catch return null;
        n += 1;
    }
    if (n != v.len) return null;
    return .{ .x = v[0], .y = v[1], .w = v[2], .h = v[3], .maximized = v[4] != 0 };
}

/// Crash safety net (report step #8, focus maybe_save_editor_state_into_
/// session): the 1s timer calls this; a rewrite happens at most every
/// 5s AND only while some buffer is dirty — a crash then loses at most
/// the file-list state of 5 seconds, and a clean workspace never touches
/// the disk. WM_DESTROY keeps its unconditional saveSession.
pub fn saveSessionThrottled(a: *App) void {
    var any_dirty = false;
    for (a.workspace.slots.items) |slot| {
        if (slot.editor.dirty) {
            any_dirty = true;
            break;
        }
    }
    if (!any_dirty) return;
    const now = viewport.qpcNow();
    const freq = viewport.qpcFreqCached(a);
    if (a.session_last_save != 0 and (now - a.session_last_save) * 1000 / freq < 5000) return;
    a.session_last_save = now;
    saveSession(a);
}

pub fn saveSession(a: *App) void {
    var list = std.ArrayList(u8).empty;
    const alloc = a.allocator;
    defer list.deinit(alloc);
    // Window placement goes FIRST and survives even when no file paths do:
    // "open where it was last closed" holds for a no-files quit too.
    // Quitting in fullscreen must save the PRE-toggle rect (fs_saved_rect),
    // not the live cover-the-monitor geometry.
    var placed: ?platform.Placement = null;
    if (a.window.fullscreen) {
        const sr = a.window.fs_saved_rect;
        if (sr.right > sr.left and sr.bottom > sr.top)
            placed = .{ .x = sr.left, .y = sr.top, .w = sr.right - sr.left, .h = sr.bottom - sr.top, .maximized = false };
    }
    if (placed == null) placed = platform.capturePlacement(a.window.hwnd);
    if (placed) |p| {
        var pbuf: [96]u8 = undefined;
        const pline = std.fmt.bufPrint(&pbuf, "win:{d},{d},{d},{d},{d}\n", .{ p.x, p.y, p.w, p.h, @intFromBool(p.maximized) }) catch "";
        if (pline.len > 0) list.appendSlice(alloc, pline) catch |err| {
            platform.trace("saveSession win append failed: {}", .{err});
        };
    }
    if (a.workspace.slots.items.len > 0) {
        // Dynamic buffer : the old fixed 64KB stack buffer truncated the
        // session when a project had many/long paths.
        for (a.workspace.slots.items) |slot| {
            if (slot.path) |path| {
                list.appendSlice(alloc, path) catch break;
                list.append(alloc, '\n') catch break;
            }
        }
        if (a.layout.project_root) |pr| {
            var pbuf: [1200]u8 = undefined;
            const pline = std.fmt.bufPrint(&pbuf, "project:{s}\n", .{pr}) catch "";
            if (pline.len > 0) list.appendSlice(alloc, pline) catch |err| {
                platform.trace("saveSession project append failed: {}", .{err});
            };
        }
        var abuf: [32]u8 = undefined;
        const active_line = std.fmt.bufPrint(&abuf, "active:{d}\n", .{a.workspace.active}) catch "";
        list.appendSlice(alloc, active_line) catch |err| {
            platform.trace("saveSession active append failed: {}", .{err});
        };
    }
    if (list.items.len == 0) return; // nothing persistent
    const n = list.items.len;
    const buf = list.items;
    var wname: [64:0]u16 = @splat(0);
    _ = wchar.toUtf16Z(wname[0..], "focused.session") catch return;
    _ = platform.writeSmallFile(@ptrCast(&wname), buf[0..n]);
}

pub fn loadSession(a: *App, allocator: std.mem.Allocator) ?struct { paths: [][]u8, active: usize, win: ?platform.Placement } {
    var wname: [64:0]u16 = @splat(0);
    _ = wchar.toUtf16Z(wname[0..], "focused.session") catch return null;
    const content = file_io.loadFile(allocator, @ptrCast(&wname)) catch return null;
    defer allocator.free(content);

    var list = std.ArrayList([]u8).empty;
    var active: usize = 0;
    var win: ?platform.Placement = null;
    var it = std.mem.splitScalar(u8, content, '\n');
    while (it.next()) |line| {
        if (line.len == 0) continue;
        if (parseWinLine(line)) |p| {
            win = p;
            continue;
        }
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
    if (list.items.len == 0 and win == null) {
        list.deinit(allocator);
        return null;
    }
    const paths = list.toOwnedSlice(allocator) catch return null;
    return .{ .paths = paths, .active = active, .win = win };
}

/// Placement-only read for launches WITH a file argument: paths and the
/// project root must not be restored there, but the window should still
/// open where it was last closed.
pub fn loadWinPlacement(allocator: std.mem.Allocator) ?platform.Placement {
    var wname: [64:0]u16 = @splat(0);
    _ = wchar.toUtf16Z(wname[0..], "focused.session") catch return null;
    const content = file_io.loadFile(allocator, @ptrCast(&wname)) catch return null;
    defer allocator.free(content);
    var it = std.mem.splitScalar(u8, content, '\n');
    while (it.next()) |line| {
        if (parseWinLine(line)) |p| return p;
    }
    return null;
}

/// focus's auto_close_brackets + auto_surround_with_brackets_and_quotes.
/// Operates atomically across all cursors via `applyEditAcrossCursors`.
pub fn handleAutoClose(a: *App, hwnd: w.HWND, s: []const u8) bool {
    const Pair = struct { open: []const u8, close: []const u8 };
    const pairs = [_]Pair{
        .{ .open = "(", .close = ")" },
        .{ .open = "[", .close = "]" },
        .{ .open = "{", .close = "}" },
        .{ .open = "\"", .close = "\"" },
        .{ .open = "'", .close = "'" },
    };
    const ed = a.workspace.editor;
    const buf = a.workspace.buffer;
    const all = ed.allCursors();
    const n = all.len;

    // Closing char typed when ALL cursors are empty and sit directly before pr.close -> step over.
    for (pairs) |pr| {
        if (!std.mem.eql(u8, s, pr.close)) continue;
        var all_match = true;
        for (all) |cp| {
            if (!cp.isEmpty() or cp.cursor >= buf.len) {
                all_match = false;
                break;
            }
            var ahead: [4]u8 = undefined;
            const nxt = buf.nextChar(cp.cursor);
            const txt = buf.copyRange(cp.cursor, nxt, &ahead);
            if (!std.mem.eql(u8, txt, pr.close)) {
                all_match = false;
                break;
            }
        }
        if (!all_match) continue;
        var plans_stack: [64]Editor.CursorEditPlan = undefined;
        var plans_heap: ?[]Editor.CursorEditPlan = null;
        defer if (plans_heap) |h| ed.allocator.free(h);
        const plans: []Editor.CursorEditPlan = if (n <= 64) plans_stack[0..n] else blk: {
            plans_heap = ed.allocator.alloc(Editor.CursorEditPlan, n) catch return false;
            break :blk plans_heap.?;
        };
        for (all, 0..) |cp, i| {
            const nxt = buf.nextChar(cp.cursor);
            plans[i] = .{
                .del_start = cp.cursor,
                .del_end = cp.cursor,
                .new_cursor = nxt,
                .new_anchor = nxt,
            };
        }
        ed.applyEditAcrossCursors(buf, plans) catch return false;
        invalidate(a, hwnd);
        return true;
    }

    for (pairs) |pr| {
        if (!std.mem.eql(u8, s, pr.open)) continue;
        const Span = struct { off: usize, len: usize };
        var plans_stack: [64]Editor.CursorEditPlan = undefined;
        var spans_stack: [64]Span = undefined;
        var plans_heap: ?[]Editor.CursorEditPlan = null;
        var spans_heap: ?[]Span = null;
        defer if (plans_heap) |h| ed.allocator.free(h);
        defer if (spans_heap) |h| ed.allocator.free(h);
        const plans: []Editor.CursorEditPlan = if (n <= 64) plans_stack[0..n] else blk: {
            plans_heap = ed.allocator.alloc(Editor.CursorEditPlan, n) catch return false;
            break :blk plans_heap.?;
        };
        const spans: []Span = if (n <= 64) spans_stack[0..n] else blk: {
            spans_heap = ed.allocator.alloc(Span, n) catch return false;
            break :blk spans_heap.?;
        };
        var pool: std.ArrayListUnmanaged(u8) = .empty;
        defer pool.deinit(ed.allocator);
        var tmp: [16384]u8 = undefined;
        var tmp_heap: ?[]u8 = null;
        defer if (tmp_heap) |h| ed.allocator.free(h);

        for (all, 0..) |cp, i| {
            const off = pool.items.len;
            if (!cp.isEmpty()) {
                const s0 = cp.start();
                const e0 = cp.end();
                const sel_text = ed.copyRangeBig(buf, s0, e0, &tmp, &tmp_heap);
                pool.ensureUnusedCapacity(ed.allocator, pr.open.len + sel_text.len + pr.close.len) catch return false;
                pool.appendSliceAssumeCapacity(pr.open);
                pool.appendSliceAssumeCapacity(sel_text);
                pool.appendSliceAssumeCapacity(pr.close);
                spans[i] = .{ .off = off, .len = pool.items.len - off };
                const inner_s = s0 + pr.open.len;
                const inner_e = inner_s + sel_text.len;
                plans[i] = .{
                    .del_start = s0,
                    .del_end = e0,
                    .new_cursor = if (cp.isReversed()) inner_s else inner_e,
                    .new_anchor = if (cp.isReversed()) inner_e else inner_s,
                };
            } else {
                pool.ensureUnusedCapacity(ed.allocator, pr.open.len + pr.close.len) catch return false;
                pool.appendSliceAssumeCapacity(pr.open);
                pool.appendSliceAssumeCapacity(pr.close);
                spans[i] = .{ .off = off, .len = pool.items.len - off };
                plans[i] = .{
                    .del_start = cp.cursor,
                    .del_end = cp.cursor,
                    .new_cursor = cp.cursor + pr.open.len,
                    .new_anchor = cp.cursor + pr.open.len,
                };
            }
        }
        for (spans, 0..) |sp, i| {
            plans[i].insert = pool.items[sp.off .. sp.off + sp.len];
        }
        ed.applyEditAcrossCursors(buf, plans) catch return false;
        invalidate(a, hwnd);
        return true;
    }
    return false;
}

/// Free the long-lived globals so the debug allocator's exit report stays
/// clean .
pub fn cleanupGlobals(a: *App) void {
    const alloc = a.allocator;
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
    a.clipboard_meta.deinit(alloc);
}

/// Save-as dialog; returns a heap path the caller owns, or null.
pub fn promptSaveAs(a: *App) ?[]u8 {
    return platform.saveFileDialog(a.allocator, a.window.hwnd, "untitled.txt");
}

const SaveConflict = enum { check, overwrite };

pub fn saveFile(a: *App) !void {
    return saveFileImpl(a, a.workspace.active, .check);
}

/// The save-conflict dialog's Overwrite answer: targets the RECORDED
/// conflict slot (a.save_conflict_slot), which the quit save-all loop may
/// have left in the background (fixes-recheck P2 #4).
pub fn saveFileOverwrite(a: *App) void {
    if (a.save_conflict_slot >= a.workspace.slots.items.len) return;
    saveFileImpl(a, a.save_conflict_slot, .overwrite) catch |e| {
        // report the CONFLICT slot's file: the quit save-all loop may have
        // left a different slot active, and notifySaveFailure reads the
        // active path — the background overwrite failure used to name the
        // wrong file (fixes-recheck 验收 §五 P3).
        const path = if (a.save_conflict_slot < a.workspace.slots.items.len)
            a.workspace.slots.items[a.save_conflict_slot].path
        else
            null;
        var msg: [160]u8 = undefined;
        const note = i18n.bufFmt(&msg, .n_save_failed, .{
            @errorName(e),
            if (path) |pp| std.fs.path.basename(pp) else "untitled",
        });
        a.notify.push(note);
    };
}

fn saveFileImpl(a: *App, idx: usize, mode: SaveConflict) !void {
    if (idx >= a.workspace.slots.items.len) return;
    const target_buf = a.workspace.slots.items[idx].buffer;
    const target_ed = a.workspace.slots.items[idx].editor;
    var live_idx = idx;
    // Unnamed buffer: prompt for a path instead of silently doing nothing
    // (the old `orelse return` made users believe the file was saved).
    if (a.workspace.slots.items[live_idx].path == null) {
        const picked = promptSaveAs(
            a,
        ) orelse return;
        var found_idx: ?usize = null;
        for (a.workspace.slots.items, 0..) |s, si| {
            if (s.buffer == target_buf and s.editor == target_ed) {
                found_idx = si;
                break;
            }
        }
        if (found_idx) |fi| {
            live_idx = fi;
            if (a.workspace.slots.items[fi].path) |old_path| a.allocator.free(old_path);
            a.workspace.slots.items[fi].path = picked;
            if (fi == a.workspace.active) updateTitle(a, a.window.hwnd);
        } else {
            a.allocator.free(picked);
            return;
        }
    }
    const slot = &a.workspace.slots.items[live_idx];
    const path = slot.path.?;
    var wbuf: [1024:0]u16 = @splat(0);
    _ = try wchar.toUtf16Z(wbuf[0..], path);
    // External-change guard (rectification re-review #11): a save REPLACES
    // the whole file — without this check Ctrl+S silently destroyed external
    // edits and the mtime refresh then hid the warning. Withheld saves arm
    // the save_conflict dialog and RECORD the slot; the answer re-enters via
    // saveFileOverwrite targeting that slot.
    if (mode == .check) {
        const now = platform.fileMtime(@ptrCast(&wbuf));
        if (now != null and slot.mtime != null and now.? != slot.mtime.?) {
            a.save_conflict.show();
            a.save_conflict_slot = live_idx;
            a.confirm_hover = std.math.maxInt(usize); // fresh dialog: no stale hover
            app_mod.closeOverlay(a);
            a.window.last_input_tick = platform.nowTicks();
            app_mod.invalidateNow(a, a.window.hwnd);
            return;
        }
    }
    try file_io.saveBuffer(slot.buffer, @ptrCast(&wbuf), slot.had_crlf);
    slot.editor.dirty = false;
    slot.mtime = platform.fileMtime(@ptrCast(&wbuf));
    // Encoding awareness (re-review #12): a save is always UTF-8 — when the
    // file was NOT loaded as UTF-8 this is a conversion, and it must not be
    // silent.
    const enc = slot.encoding;
    var msg: [160]u8 = undefined;
    const note = if (enc != .utf8)
        i18n.bufFmt(&msg, .n_saved_conv, .{ std.fs.path.basename(path), @tagName(enc) })
    else
        i18n.bufFmt(&msg, .n_saved, .{std.fs.path.basename(path)});
    a.notify.push(note);
}

/// A save failure the user can see (adversarial review r2, P0-5): the bare
/// `catch {}` at the call sites made read-only files, locked targets, full
/// disks and overlong paths look like a silent no-op while the success path
/// pushed "Saved ...".
pub fn notifySaveFailure(a: *App, e: anyerror) void {
    const path = if (a.workspace.slots.items.len > a.workspace.active)
        a.workspace.slots.items[a.workspace.active].path
    else
        null;
    var msg: [160]u8 = undefined;
    const note = i18n.bufFmt(&msg, .n_save_failed, .{
        @errorName(e),
        if (path) |p| std.fs.path.basename(p) else "untitled",
    });
    a.notify.push(note);
}

/// saveFile with the failure notification attached.
pub fn saveFileNotify(a: *App) void {
    saveFile(a) catch |e| notifySaveFailure(a, e);
}

test "cleanupGlobals frees globals even when workspace slots are empty" {
    const t = std.testing;
    var app_local: App = .{};
    app_local.allocator = t.allocator;
    const a: *App = &app_local;

    try a.build.out.appendSlice(t.allocator, "build output");
    a.build.name = try t.allocator.dupe(u8, "CustomBuild");
    a.build.name_owned = true;

    const cmds = try t.allocator.alloc(build.BuildCommandCfg, 1);
    cmds[0] = .{
        .name = try t.allocator.dupe(u8, "Test"),
        .build_command = try t.allocator.dupe(u8, "zig build"),
        .run_command = try t.allocator.dupe(u8, "zig build run"),
        .build_working_dir = try t.allocator.dupe(u8, "C:\\work"),
        .run_working_dir = try t.allocator.dupe(u8, "C:\\run"),
    };
    a.build_commands = cmds;
    a.keymap.build = try t.allocator.alloc(@import("input/keymap.zig").BuildBinding, 1);
    a.keymap.user = try t.allocator.alloc(@import("input/keymap.zig").UserBinding, 1);
    a.layout.project_root = try t.allocator.dupe(u8, "C:\\proj");

    const plist = try t.allocator.alloc([]const u8, 1);
    plist[0] = try t.allocator.dupe(u8, "proj1");
    a.palette.project_list = plist;

    a.clipboard_meta.last_copy_text = try t.allocator.dupe(u8, "copied");
    const segs = try t.allocator.alloc([]u8, 1);
    segs[0] = try t.allocator.dupe(u8, "copied");
    a.clipboard_meta.last_copy_segments = segs;

    cleanupGlobals(a);
    try t.expectEqual(@as(usize, 0), a.build_commands.len);
    try t.expectEqual(@as(usize, 0), a.keymap.build.len);
    try t.expectEqual(@as(usize, 0), a.keymap.user.len);
    try t.expect(a.layout.project_root == null);
    try t.expectEqual(@as(usize, 0), a.palette.project_list.len);
}

test "doCutLineSide cleans up on OOM and convertIndentation frees with buffer allocator" {
    const t = std.testing;
    // 1. doCutLineSide OOM across allocation indices leaks nothing.
    var fail_at: usize = 0;
    while (fail_at < 12) : (fail_at += 1) {
        var buf = try Buffer.init(t.allocator, "alpha beta\ngamma delta");
        defer buf.deinit();
        var ed = Editor.init(t.allocator, &buf);
        defer ed.deinit();
        const cs = [_]@import("editor.zig").CursorPos{
            .{ .cursor = 5, .anchor = 5, .seq = 1 },
            .{ .cursor = 16, .anchor = 16, .seq = 2 },
        };
        try ed.setCursors(&cs, 0, 1);

        var failing = std.testing.FailingAllocator.init(t.allocator, .{ .fail_index = fail_at });
        var app_local: App = .{};
        app_local.allocator = failing.allocator();
        const a: *App = &app_local;
        defer {
            a.clipboard_meta.deinit(failing.allocator());
            a.workspace.slots.deinit(t.allocator);
            a.layout.panes.deinit(t.allocator);
            a.deferred.deinit(t.allocator);
        }
        try a.workspace.slots.append(t.allocator, .{ .buffer = &buf, .editor = &ed });
        try a.layout.panes.append(t.allocator, .{ .editor_idx = 0 });
        a.workspace.active = 0;
        a.workspace.buffer = &buf;
        a.workspace.editor = &ed;
        a.renderer.line_height = 20.0;

        doCutLineSide(a, null, true);
        var out: [64]u8 = undefined;
        try t.expectEqualStrings("alpha\ngamma", buf.copyRange(0, buf.len, &out));
    }

    // 2. convertIndentation frees lineContentInto/SmallBuf heap buffer using buf.allocator (not a.allocator).
    var buf_gpa: std.heap.SafeAllocator = .init(std.heap.page_allocator, .{});
    defer std.debug.assert(buf_gpa.deinit() == 0);
    const buf_alloc = buf_gpa.allocator();

    const long_line = try t.allocator.alloc(u8, 9000);
    defer t.allocator.free(long_line);
    @memset(long_line, 'x');
    @memcpy(long_line[0..4], "    ");

    var buf = try Buffer.init(buf_alloc, long_line);
    defer buf.deinit();
    var ed = Editor.init(t.allocator, &buf);
    defer ed.deinit();

    var app_local: App = .{};
    app_local.allocator = t.allocator;
    const a: *App = &app_local;
    defer {
        a.workspace.slots.deinit(t.allocator);
        a.layout.panes.deinit(t.allocator);
        a.deferred.deinit(t.allocator);
    }
    try a.workspace.slots.append(t.allocator, .{ .buffer = &buf, .editor = &ed });
    try a.layout.panes.append(t.allocator, .{ .editor_idx = 0 });
    a.workspace.active = 0;
    a.workspace.buffer = &buf;
    a.workspace.editor = &ed;

    convertIndentation(a, true);
    var head: [4]u8 = undefined;
    try t.expectEqualStrings("\txxx", buf.copyRange(0, 4, &head));
}
