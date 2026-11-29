//! Editors widget (plan 4.3, focus's src/widgets/editors.jai): the editor
//! panes own the keyboard and the pointer whenever no overlay/dialog does.
//!
//! Moved out of main.zig in P4 - the hit-test math, the legacy fall-through
//! switch and every mouse/wheel branch are the same code, byte for byte;
//! only the entry points are new (they take an event instead of a window
//! message).
// Focus editor re-implementation (Zig 0.16 + GDI+)
// editing core: cursor, selection, undo/redo, file load/save.
const std = @import("std");

const platform = @import("../platform/mod.zig");
const i18n = @import("../i18n.zig");
const num = @import("../num.zig");
const SmallBuf = @import("../small_buf.zig").SmallBuf;
const render = @import("../render.zig");
const editor = @import("../editor.zig");
const Editor = editor.Editor;
const commands = @import("../commands.zig");
const palette = @import("../palette.zig");

const build = @import("../build_system.zig");

const app_mod = @import("../app.zig");

const editor_manager = @import("../editor_manager.zig");
const paint = @import("../paint.zig");
const App = app_mod.App;
const Pane = app_mod.Pane;

const w = @import("../c.zig").w;
// Viewport/layout subsystem extracted to viewport.zig (focus: editors.jai
// Viewport + draw.jai scrollbar). Aliases keep call sites unchanged.
const viewport = @import("../viewport.zig");
const PaneRect = viewport.PaneRect;
const scrollbarWidth = viewport.scrollbarWidth;
const inScrollbar = viewport.inScrollbar;
const input_mod = @import("../input/input.zig");
const sbProximityT = viewport.sbProximityT;
const sbOpacity = viewport.sbOpacity;
const noteScrollActivity = viewport.noteScrollActivity;
const maxScrollPx = viewport.maxScrollPx;
const syncScrollPx = viewport.syncScrollPx;
const startScrollTween = viewport.startScrollTween;
const scrollToLineTarget = viewport.scrollToLineTarget;
const updateScrollTween = viewport.updateScrollTween;
const activePaneYOff = viewport.activePaneYOff;
const sbThumbGeom = viewport.sbThumbGeom;
const scrollFromTrackY = viewport.scrollFromTrackY;
const gutterWidth = viewport.gutterWidth;
const padLeft = viewport.padLeft;
const padTop = viewport.padTop;
const cursorWidth = viewport.cursorWidth;
const textOriginX = viewport.textOriginX;
const lineHeight = viewport.lineHeight;
const titleBarH = viewport.titleBarH;
const paneCount = viewport.paneCount;
const paneRect = viewport.paneRect;
const paneAt = viewport.paneAt;
const splitterAt = viewport.splitterAt;
const setSplitterPosition = viewport.setSplitterPosition;
const statusBarHeight = viewport.statusBarHeight;
const textAreaHeight = viewport.textAreaHeight;
const buildPanelHeight = viewport.buildPanelHeight;
const visibleRows = viewport.visibleRows;
const ensureCursorVisible = viewport.ensureCursorVisible;
const clampScroll = viewport.clampScroll;
const measurePrefix = viewport.measurePrefix;
const measurePrefixBytes = viewport.measurePrefixBytes;
const qpcNow = viewport.qpcNow;
const qpcFreq = viewport.qpcFreq;
const qpcFreqCached = viewport.qpcFreqCached;

// ---- editors widget events ----------------

/// TEXT_INPUT for the editor buffer: printable characters go through the
/// auto-close/insert path (focus editors.jai); Tab/Shift+Tab run via keymap
/// on VK_TAB so Windows' 0x09 WM_CHAR echo is ignored here alongside 0x0D.
pub fn handleText(a: *App, cp: u16) bool {
    const hwnd = a.window.hwnd;
    // Ignore control chars (Tab 0x09, Enter 0x0D, Backspace 0x08 arrive as key events).
    if (cp >= 0x20 and cp != 0x7F) {
        var buf: [4]u8 = undefined;
        if (a.window.surrogate_combiner.feed(cp, &buf)) |s| {
            // Opt-in diagnostics (FOCUSZ_TRACE): the WM_CHAR path delivered a
            // complete character. The controlled driver asserts on this line
            // for CJK/emoji injection (a surrogate pair reports once, with the
            // combined codepoint) and that the buffer really grew by the UTF-8
            // length of that codepoint.
            const full_cp = std.unicode.utf8Decode(s) catch 0xFFFD;
            @import("../render.zig").trace("text_input cp=0x{X} bytes={d} cursor={d}", .{
                full_cp,
                s.len,
                a.workspace.editor.focusCursor().cursor,
            });
            // focus: auto-close brackets/quotes + surround selection
            if (editor_manager.handleAutoClose(a, hwnd, s)) {
                editor_manager.afterEdit(a, hwnd);
                return true;
            }
            a.workspace.editor.insertText(s) catch |e| {
                platform.trace("editors handleText insertText failed: {}", .{e});
                a.notify.push(i18n.t(.n_op_failed));
            };
            editor_manager.afterEdit(a, hwnd);
            // Auto-complete trigger (report: auto-complete): after a
            // printable char lands, ask the server for completions at the
            // caret (a word char or '.' opens/refreshes the popup; any
            // other char closes it).
            @import("../lsp/manager.zig").onTextTyped(a, cp);
        }
    }
    return true;
}

/// Keyboard entry point (the global key table already had its chance).
/// The legacy VK fall-through switch is GONE (architecture review
/// 2026-09-26, A4): every branch it still served — plain keys the table
/// never bound (arrows/Home/End/Backspace/F3/F4/F5/Esc/PageUp/PageDown),
/// the Ctrl+Shift spellings of the `if (ctrl)` letter arms, and the
/// un-modifier-checked function keys — now live as declarative rows in
/// keymap.editors_defaults. An unmatched non-system key is simply not
/// ours; the WM_CHAR echo budget in input.noteKeyboardOutcome handles the
/// rest.
fn docXAt(a: *App, client_x: i32) f32 {
    const r = paneRect(a, a.layout.active_pane);
    return @max(0.0, @as(f32, @floatFromInt(client_x)) - r.x - gutterWidth(
        a,
    ) - padLeft(
        a,
    ) + a.workspace.editor.viewport.scroll_x);
}

// ---- mouse hit test ----
pub fn hitTest(a: *App, x: i32, y: i32) struct { line: usize, col: usize } {
    // Map to the ACTIVE pane's local coordinates; clicks below the text
    // area (build panel region) clamp to the last row.
    const r = paneRect(a, a.layout.active_pane);
    var ty = @as(f32, @floatFromInt(y)) - r.y;
    if (ty >= r.h) ty = r.h - 1.0;
    if (ty < 0.0) ty = 0.0;
    // account for the partially scrolled top row (a.workspace.editor.viewport.scroll_yoff <= 0)
    const row_f = (ty - a.workspace.editor.viewport.scroll_yoff) / lineHeight(
        a,
    );
    const row_i: usize = num.clampInt(usize, row_f);
    var line: usize = undefined;
    var seg_base: usize = 0;

    if (a.layout.line_wrap) {
        var line_sb: SmallBuf(u8, 8192) = .{};
        defer line_sb.deinit();
        // The scroll position IS an absolute visual row: row_i is the offset
        // within the visible window, so the clicked absolute row is
        // scroll_line + row_i; the wrap row table maps it back to (logical
        // line, segment). (The old loop re-walked lines from scroll_line
        // treating it as a LOGICAL line — off by every visual row the
        // wrapped lines above add.)
        const abs_row = a.workspace.editor.viewport.scroll_line + row_i;
        const hit = viewport.rowToLineSeg(a, abs_row);
        line = hit.line;
        var seg_sb: SmallBuf(usize, 256) = .{};
        defer seg_sb.deinit();
        const content0 = a.workspace.buffer.lineContentInto(line, &line_sb);
        const seg_starts = viewport.wrapSegmentsInto(a, content0, viewport.wrapTextWidth(a), &seg_sb);
        const seg_idx = if (seg_starts.len > 0) @min(hit.seg, seg_starts.len - 1) else 0;
        seg_base = if (seg_starts.len > 0) seg_starts[seg_idx] else 0;
    } else {
        line = @min(a.workspace.editor.viewport.scroll_line + row_i, a.workspace.buffer.lineCount() -| 1);
        seg_base = 0;
    }
    return .{ .line = line, .col = viewport.xToLineByteFrom(a, line, seg_base, docXAt(a, x)) };
}

/// WM_SYSKEYDOWN fall-through (Alt+X palette, Alt+D duplicate lines, Alt+I
/// cursors, Alt+Z wrap, Alt+Up/Down move lines). Returns false when the key
/// still belongs to DefWindowProc.
pub fn systemKeyFallback(a: *App, ev: input_mod.Event) bool {
    const hwnd = a.window.hwnd;
    const vk = ev.vk;
    if (ev.mods.alt and a.overlay.kind == .none) {
        switch (vk) {
            'X' => if (!ev.mods.ctrl and !ev.mods.shift) {
                a.palette.open(.commands);
                return true;
            },
            'D' => if (!ev.mods.ctrl and !ev.mods.shift) {
                a.workspace.editor.duplicateLinesBelow(a.workspace.buffer) catch |err| {
                    platform.trace("editors duplicateLinesBelow failed: {}", .{err});
                    a.notify.push(i18n.t(.n_op_failed));
                };
                editor_manager.afterEdit(a, hwnd);
                return true;
            },
            'I' => {
                if (ev.mods.shift and !ev.mods.ctrl) {
                    a.workspace.editor.addCursorsToLineEnds(a.workspace.buffer);
                    paint.invalidate(a, hwnd);
                    return true;
                }
            },
            'Z' => if (!ev.mods.ctrl and !ev.mods.shift) {
                a.layout.line_wrap = !a.layout.line_wrap;
                a.painter.strip_salt +%= 0x9E3779B97F4A7C15; // wrap layout changed: new strip keys
                clampScroll(
                    a,
                );
                paint.invalidate(a, hwnd);
                return true;
            },
            w.VK_UP => if (!ev.mods.ctrl and !ev.mods.shift) {
                a.workspace.editor.moveLines(a.workspace.buffer, true) catch |err| {
                    platform.trace("editors moveLines up failed: {}", .{err});
                    a.notify.push(i18n.t(.n_op_failed));
                };
                editor_manager.afterEdit(a, hwnd);
                return true;
            },
            w.VK_DOWN => if (!ev.mods.ctrl and !ev.mods.shift) {
                a.workspace.editor.moveLines(a.workspace.buffer, false) catch |err| {
                    platform.trace("editors moveLines down failed: {}", .{err});
                    a.notify.push(i18n.t(.n_op_failed));
                };
                editor_manager.afterEdit(a, hwnd);
                return true;
            },
            else => {},
        }
    }
    return false;
}

fn removeCursorAt(a: *App, ed: *Editor, idx: usize) void {
    const all = ed.allCursors();
    if (all.len <= 1 or idx >= all.len) return;
    var out_sb: SmallBuf(editor.CursorPos, 64) = .{};
    defer out_sb.deinit();
    const keep_len = all.len - 1;
    const out = out_sb.ensure(a.allocator, keep_len) catch |err| {
        platform.trace("editors removeCursorAt alloc failed: {}", .{err});
        a.notify.push(i18n.t(.n_op_failed));
        return;
    };
    @memcpy(out[0..idx], all[0..idx]);
    @memcpy(out[idx..keep_len], all[idx + 1 ..]);
    const old_prim = ed.primary_index;
    const old_foc = ed.focus_index;
    const new_prim: usize = if (old_prim == idx) 0 else if (old_prim > idx) old_prim - 1 else old_prim;
    const new_foc: usize = if (old_foc == idx) @min(idx, keep_len - 1) else if (old_foc > idx) old_foc - 1 else old_foc;
    ed.pushCursorHistory();
    ed.col_sel = null;
    ed.word_match_whole = null;
    ed.setCursors(out, new_prim, new_foc) catch |err| {
        platform.trace("editors removeCursorAt setCursors failed: {}", .{err});
        a.notify.push(i18n.t(.n_op_failed));
    };
}

/// WM_LBUTTONDBLCLK: select the word under the pointer (Alt adds word cursor).
pub fn mouseDoubleClick(a: *App, ev: input_mod.Event) bool {
    const hwnd = a.window.hwnd;
    a.window.last_input_tick = platform.nowTicks();
    const x = ev.x;
    const y = ev.y;
    const ht = hitTest(a, x, y);
    const pos = a.workspace.buffer.lineColToByte(ht.line, ht.col);
    // focus select_word semantics: any non-separator codepoint is a word
    // char (CJK included), punctuation and whitespace select as runs, a
    // newline selects nothing (editors.jai select_word / utils get_char_type).
    if (editor.selectWordAt(a.workspace.buffer, pos)) |r| {
        const ed = a.workspace.editor;
        if (ev.mods.alt and !ev.mods.ctrl and !ev.mods.shift) {
            ed.pushCursorHistory();
            ed.col_sel = null;
            ed.word_match_whole = null;
            const dcol = a.workspace.buffer.byteToLineCol(r.end).col;
            ed.addCursor(.{
                .cursor = r.end,
                .anchor = r.start,
                .desired_col = dcol,
                .seq = ed.nextSeq(),
            }, true) catch |err| {
                platform.trace("editors mouseDoubleClick addCursor failed: {}", .{err});
                a.notify.push(i18n.t(.n_op_failed));
            };
        } else {
            ed.setSingleSelection(r.start, r.end);
        }
        paint.invalidate(a, hwnd);
    }
    return true;
}

/// WM_LBUTTONDOWN / WM_MBUTTONDOWN: activate pane, handle splitter/scrollbar,
/// or start normal / Shift-extend / Alt-add / Middle/Shift+Alt column-box drag.
pub fn mouseDown(a: *App, ev: input_mod.Event) bool {
    const hwnd = a.window.hwnd;
    a.window.last_input_tick = platform.nowTicks();
    const x = ev.x;
    const y = ev.y;
    if (ev.button == .mouse_left) {
        if (splitterAt(a, @floatFromInt(x), @floatFromInt(y))) |axis| {
            a.viewport.splitter_dragging = true;
            a.viewport.splitter_hot = true;
            a.viewport.splitter_axis = axis;
            _ = platform.setCapture(hwnd);
            paint.invalidate(a, hwnd);
            return true;
        }
    }
    // activate the pane that was clicked
    const clicked = paneAt(a, @as(f32, @floatFromInt(x)), @as(f32, @floatFromInt(y)));
    if (clicked != a.layout.active_pane) {
        editor_manager.activatePane(a, clicked);
        editor_manager.updateTitle(a, hwnd);
    }
    if (ev.button == .mouse_left and inScrollbar(a, x, y)) {
        a.viewport.sb_dragging = true;
        a.viewport.sb_down_y = y;
        _ = platform.setCapture(hwnd);
        // focus: grab the thumb where it was clicked; clicking the
        // track outside the thumb jumps smoothly (thumb centered at cursor).
        // Both fy2 and sc2.ty are ABSOLUTE client-space y.
        const fr = paneRect(a, a.layout.active_pane);
        const fy2 = @as(f32, @floatFromInt(y));
        const content_h2 = @as(f32, @floatFromInt(viewport.totalVisualRows(a))) * lineHeight(
            a,
        );
        var thumb_hit = false;
        if (content_h2 > fr.h and fr.h > 0) {
            const sc2 = sbThumbGeom(a, fr.y, fr.h, a.workspace.editor.viewport.scroll_px);
            if (fy2 >= sc2.ty and fy2 <= sc2.ty + sc2.h0) {
                a.viewport.sb_grab_off = fy2 - sc2.ty;
                thumb_hit = true;
            }
        }
        if (thumb_hit) {
            a.workspace.editor.viewport.scroll_anim_active = false;
            a.workspace.editor.viewport.scroll_px_target = a.workspace.editor.viewport.scroll_px;
            noteScrollActivity(a);
            paint.invalidateScrollbar(a, hwnd);
        } else {
            a.viewport.sb_grab_off = null;
            viewport.scrollTrackClick(a, y);
            paint.invalidateScroll(a, hwnd);
            a.viewport.sb_drag_dirty = true;
        }
        return true;
    }

    const ht = hitTest(a, x, y);
    const pos = a.workspace.buffer.lineColToByte(ht.line, ht.col);
    const ed = a.workspace.editor;
    const doc_x = docXAt(a, x);

    if (ev.button == .mouse_middle or (ev.button == .mouse_left and ev.mods.shift and ev.mods.alt and !ev.mods.ctrl)) {
        const anc_st: struct { line: usize, px: f32 } = if (ev.button == .mouse_middle)
            .{ .line = ht.line, .px = doc_x }
        else if (ed.col_sel) |cs|
            .{ .line = cs.anchor_line, .px = cs.anchor_px }
        else blk: {
            const alc = a.workspace.buffer.byteToLineCol(ed.primary().anchor);
            break :blk .{ .line = alc.line, .px = viewport.lineByteToX(a, alc.line, alc.col) };
        };
        a.window.col_drag_anchor_line = anc_st.line;
        a.window.col_drag_anchor_x = anc_st.px;
        a.window.drag_mode = .column_box;
        a.window.mouse_dragging = true;
        _ = platform.setCapture(hwnd);
        ed.pushCursorHistory();
        viewport.applyColumnBox(a, .{
            .anchor_line = anc_st.line,
            .anchor_px = anc_st.px,
            .active_line = ht.line,
            .active_px = doc_x,
        });
        paint.invalidate(a, hwnd);
        return true;
    }

    if (ev.button == .mouse_left and ev.mods.alt and !ev.mods.shift and !ev.mods.ctrl) {
        const all = ed.allCursors();
        if (all.len > 1) {
            for (all, 0..) |cp, idx| {
                if (pos >= cp.start() and pos <= cp.end()) {
                    removeCursorAt(a, ed, idx);
                    paint.invalidate(a, hwnd);
                    return true;
                }
            }
        }
        ed.pushCursorHistory();
        ed.col_sel = null;
        ed.word_match_whole = null;
        ed.addCursor(.{
            .cursor = pos,
            .anchor = pos,
            .desired_col = ht.col,
            .seq = ed.nextSeq(),
        }, true) catch |err| {
            platform.trace("editors mouseDown addCursor failed: {}", .{err});
            a.notify.push(i18n.t(.n_op_failed));
        };
        a.window.add_drag_anchor = pos;
        a.window.drag_mode = .add_drag;
        a.window.mouse_dragging = true;
        _ = platform.setCapture(hwnd);
        paint.invalidate(a, hwnd);
        return true;
    }

    if (ev.button == .mouse_left and ev.mods.shift and !ev.mods.alt and !ev.mods.ctrl) {
        const anchor = ed.primary().anchor;
        if (ed.isMultiCursor()) ed.pushCursorHistory();
        ed.col_sel = null;
        ed.word_match_whole = null;
        ed.setSingle(pos, anchor, ht.col);
        a.window.drag_mode = .normal;
        a.window.mouse_dragging = true;
        _ = platform.setCapture(hwnd);
        paint.invalidate(a, hwnd);
        return true;
    }

    if (ed.isMultiCursor()) ed.pushCursorHistory();
    ed.col_sel = null;
    ed.word_match_whole = null;
    ed.setSingle(pos, pos, ht.col);
    a.window.drag_mode = .normal;
    a.window.mouse_dragging = true;
    _ = platform.setCapture(hwnd);
    paint.invalidate(a, hwnd);
    return true;
}

/// WM_LBUTTONUP / WM_MBUTTONUP: end the drag and release the capture.
pub fn mouseUp(a: *App, _: input_mod.Event) bool {
    const hwnd = a.window.hwnd;
    const was_splitter = a.viewport.splitter_dragging;
    const was_sb = a.viewport.sb_dragging;
    a.window.mouse_dragging = false;
    a.window.drag_mode = .none;
    a.viewport.sb_dragging = false;
    a.viewport.sb_grab_off = null;
    a.viewport.sb_drag_dirty = false;
    a.viewport.splitter_dragging = false;
    _ = platform.releaseCapture();
    if (was_splitter) {
        a.viewport.splitter_hot = false;
        paint.invalidate(a, hwnd);
        return true;
    }
    if (was_sb) {
        if (a.workspace.editor.viewport.scroll_anim_active) {
            paint.invalidateScroll(a, hwnd);
        } else {
            paint.invalidateScrollbar(a, hwnd);
        }
        return true;
    }
    paint.invalidate(a, hwnd);
    return true;
}

/// WM_MOUSEMOVE: arm the leave tracking, drag the scrollbar or the selection,
/// and drive the scrollbar hover/fade repaint.
pub fn mouseMove(a: *App, ev: input_mod.Event) bool {
    const hwnd = a.window.hwnd;
    if (!a.window.tracking_mouse) {
        var tme = w.TRACKMOUSEEVENT{
            .cbSize = @sizeOf(w.TRACKMOUSEEVENT),
            .dwFlags = w.TME_LEAVE,
            .hwndTrack = hwnd,
            .dwHoverTime = 0,
        };
        if (platform.trackMouseEvent(&tme) != 0) a.window.tracking_mouse = true;
    }
    if (a.viewport.splitter_dragging) {
        const pos = if (a.viewport.splitter_axis == .vertical) ev.x else ev.y;
        setSplitterPosition(a, a.viewport.splitter_axis, @floatFromInt(pos));
        paint.invalidate(a, hwnd);
        return true;
    }
    if (a.viewport.sb_dragging) {
        if (a.viewport.sb_grab_off == null and a.workspace.editor.viewport.scroll_anim_active and @abs(ev.y - a.viewport.sb_down_y) < 2) {
            return true;
        }
        if (scrollFromTrackY(a, ev.y)) {
            paint.invalidateScroll(a, hwnd);
            a.viewport.sb_drag_dirty = true;
        }
        return true;
    }
    {
        const splitter_hot = splitterAt(a, @floatFromInt(ev.x), @floatFromInt(ev.y)) != null;
        if (splitter_hot != a.viewport.splitter_hot) {
            a.viewport.splitter_hot = splitter_hot;
            paint.invalidate(a, hwnd);
        }
        // scrollbar hover (focus scrollbar_hover thumb color)
        const mx = ev.x;
        const my = ev.y;
        const hot = inScrollbar(a, mx, my);
        if (hot != a.viewport.sb_hot) {
            a.viewport.sb_hot = hot;
            paint.invalidate(a, hwnd);
        }
        // focus's fade-in is driven by its continuous frame loop; in
        // this event-driven loop the mouse move itself must request
        // the repaint while the proximity opacity is changing.
        const pt = sbProximityT(
            a,
        );
        if (@abs(pt - a.viewport.sb_prox_prev) > 0.01) {
            a.viewport.sb_prox_prev = pt;
            paint.invalidate(a, hwnd);
        }
    }
    if (a.window.mouse_dragging) {
        a.window.last_input_tick = platform.nowTicks();
        const x = ev.x;
        const y = ev.y;
        const ht = hitTest(a, x, y);
        const pos = a.workspace.buffer.lineColToByte(ht.line, ht.col);
        const ed = a.workspace.editor;
        switch (a.window.drag_mode) {
            .normal => {
                const p0 = ed.primary();
                ed.setSingle(pos, p0.anchor, a.workspace.buffer.byteToLineCol(pos).col);
            },
            .add_drag => {
                const foc_idx = ed.focus_index;
                const all = ed.allCursorsMut();
                if (foc_idx < all.len) {
                    all[foc_idx].anchor = a.window.add_drag_anchor;
                    all[foc_idx].cursor = pos;
                    all[foc_idx].desired_col = a.workspace.buffer.byteToLineCol(pos).col;
                    ed.normalizeCursors();
                }
            },
            .column_box => {
                viewport.applyColumnBox(a, .{
                    .anchor_line = a.window.col_drag_anchor_line,
                    .anchor_px = a.window.col_drag_anchor_x,
                    .active_line = ht.line,
                    .active_px = docXAt(a, x),
                });
            },
            .none => {},
        }
        viewport.clampScrollPx(a);
        ensureCursorVisible(
            a,
        );
        paint.invalidate(a, hwnd);
    }
    return true;
}

/// Activate the pane under the wheel cursor when coordinates are available.
fn activateHoveredPane(a: *App, ev: input_mod.Event) void {
    const hwnd = a.window.hwnd;
    if (hwnd == null and ev.screen_x == 0 and ev.screen_y == 0) return;
    var pt = w.POINT{ .x = ev.screen_x, .y = ev.screen_y };
    if (hwnd != null) _ = platform.screenToClient(hwnd, &pt);
    const hovered = paneAt(a, @floatFromInt(pt.x), @floatFromInt(pt.y));
    if (hovered != a.layout.active_pane) {
        editor_manager.activatePane(a, hovered);
        paint.invalidate(a, hwnd); // full repaint: both panes' slots changed
    }
}

/// Shared horizontal wheel handler for Shift+wheel and WM_MOUSEHWHEEL (P2-23):
/// activates the hovered pane, ignores horizontal scroll in line-wrap mode, and
/// cancels any running horizontal tween so the next frame never snaps back.
fn scrollHorizontalWheel(a: *App, ev: input_mod.Event, delta_px: f32) bool {
    const hwnd = a.window.hwnd;
    activateHoveredPane(a, ev);
    if (a.layout.line_wrap) return true;
    const vp = &a.workspace.editor.viewport;
    vp.scroll_x += delta_px;
    if (vp.scroll_x < 0.0) vp.scroll_x = 0.0;
    vp.scroll_x_anim_active = false;
    vp.scroll_x_target = vp.scroll_x;
    vp.scroll_x_anim_start = vp.scroll_x;
    vp.scroll_x_frame_qpc = 0;
    paint.invalidate(a, hwnd);
    return true;
}

/// WM_MOUSEWHEEL: the wheel acts on the pane under the cursor (screen coords in
/// the message); a whole notch starts the tween, finer deltas snap directly.
pub fn wheelVertical(a: *App, ev: input_mod.Event) bool {
    const hwnd = a.window.hwnd;
    // Wheel delta is a SIGNED i16 in the high word; negative (scroll
    // down) must not go through @intCast to i16 (overflow panic).
    const delta = ev.wheel_delta;
    if (ev.mods.shift) {
        // Shift+wheel = horizontal scroll
        return scrollHorizontalWheel(a, ev, -@as(f32, @floatFromInt(delta)) * 0.5 * a.renderer.dpi_scale);
    }
    // focus: scroll_y.target -= wheel delta, 1:1 wheel units to px
    // (WHEEL_SENSITIVITY = 1.0, not DPI-scaled). A plain notch is a
    // multiple of WHEEL_DELTA (120) and starts the 0.1s tween;
    // high-resolution wheels send small deltas in rapid succession
    // and snap directly (mouse.smooth_scroll check in draw.jai).
    const delta_px: f32 = @floatFromInt(delta);
    // focus: the wheel acts on the pane UNDER THE CURSOR. The
    // viewport is global (active-pane scoped), so target the hovered
    // pane by activating it — without this, wheeling a newly split
    // pane silently scrolls the active one and the hovered pane
    // looks frozen until the next click.
    activateHoveredPane(a, ev);
    if (@mod(delta, 120) == 0) {
        startScrollTween(a, a.workspace.editor.viewport.scroll_px_target - delta_px);
    } else {
        a.workspace.editor.viewport.scroll_px_target = @min(@max(a.workspace.editor.viewport.scroll_px_target - delta_px, 0.0), maxScrollPx(
            a,
        ));
        a.workspace.editor.viewport.scroll_px = a.workspace.editor.viewport.scroll_px_target;
        a.workspace.editor.viewport.scroll_anim_active = false;
        a.workspace.editor.viewport.scroll_frame_qpc = 0;
        a.workspace.editor.viewport.scroll_line = viewport.rowFromPx(a, a.workspace.editor.viewport.scroll_px);
        noteScrollActivity(
            a,
        );
    }
    paint.invalidateScroll(a, hwnd);
    return true;
}

/// WM_MOUSEHWHEEL (tilt wheel): horizontal scroll.
pub fn wheelHorizontal(a: *App, ev: input_mod.Event) bool {
    const delta_h = ev.wheel_delta;
    return scrollHorizontalWheel(a, ev, @as(f32, @floatFromInt(delta_h)) * 1.5 * a.renderer.dpi_scale);
}

/// WM_MOUSELEAVE: clear the scrollbar hover state.
pub fn mouseLeave(a: *App, _: input_mod.Event) bool {
    const hwnd = a.window.hwnd;
    a.window.tracking_mouse = false;
    if (a.viewport.sb_hot) {
        a.viewport.sb_hot = false;
        paint.invalidate(a, hwnd);
    }
    return true;
}
