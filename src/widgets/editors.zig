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

/// TEXT_INPUT for the editor buffer: Tab inserts one indent unit, printable
/// characters go through the auto-close/insert path (focus editors.jai).
pub fn handleText(a: *App, cp: u16) bool {
    const hwnd = a.window.hwnd;
    // Tab inserts one indent unit (Tab used to be swallowed - Ctrl+Tab
    // switched buffers, plain Tab did nothing at all).
    if (cp == 0x09) {
        a.workspace.editor.insertText(a.tab_size_spaces()) catch {};
        editor_manager.afterEdit(a, hwnd);
        return true;
    }
    // Ignore control chars except tab (handled above; backspace arrives as a
    // key event).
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
                a.workspace.editor.cursor,
            });
            // focus: auto-close brackets/quotes + surround selection
            if (editor_manager.handleAutoClose(a, hwnd, s)) {
                editor_manager.afterEdit(a, hwnd);
                return true;
            }
            a.workspace.editor.insertText(s) catch |e| {
                std.debug.print("insertText failed: {}\n", .{e});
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
    const row_i: usize = @intFromFloat(@max(0.0, row_f));
    var line: usize = undefined;
    var seg_base: usize = 0;
    var line_buf: [8192]u8 = undefined;

    if (a.layout.line_wrap) {
        // The scroll position IS an absolute visual row: row_i is the offset
        // within the visible window, so the clicked absolute row is
        // scroll_line + row_i; the wrap row table maps it back to (logical
        // line, segment). (The old loop re-walked lines from scroll_line
        // treating it as a LOGICAL line — off by every visual row the
        // wrapped lines above add.)
        const abs_row = a.workspace.editor.viewport.scroll_line + row_i;
        const hit = viewport.rowToLineSeg(a, abs_row);
        line = hit.line;
        var seg_starts0: [256]usize = undefined;
        var heap0: ?[]u8 = null;
        defer if (heap0) |hh| a.workspace.buffer.allocator.free(hh);
        const content0 = a.workspace.buffer.lineContentBig(line, &line_buf, &heap0);
        _ = viewport.wrapSegments(a, content0, viewport.wrapTextWidth(a), &seg_starts0);
        seg_base = if (hit.seg < seg_starts0.len) seg_starts0[hit.seg] else 0;
    } else {
        line = @min(a.workspace.editor.viewport.scroll_line + row_i, a.workspace.buffer.lineCount() -| 1);
        seg_base = 0;
    }
    // column: linear scan measuring UTF-8 prefixes (within the segment)
    var content_heap: ?[]u8 = null;
    defer if (content_heap) |hh| a.workspace.buffer.allocator.free(hh);
    const content = a.workspace.buffer.lineContentBig(line, &line_buf, &content_heap);
    // r.x matters for non-first panes: without it a click in the right pane
    // measures its column from the LEFT pane's text origin — hundreds of px
    // past the click — and the caret always clamps to end-of-line.
    const target_x = @as(f32, @floatFromInt(x)) - r.x - gutterWidth(
        a,
    ) - padLeft(
        a,
    ) + a.workspace.editor.viewport.scroll_x;
    if (target_x <= 0) return .{ .line = line, .col = seg_base }; // segment's left edge

    // UTF-16 mirror sized to the content (the fixed [8192]u16 mapped
    // clicks past ~8K units to a truncated prefix; UTF-16 units never
    // exceed the UTF-8 byte count, so content.len always suffices).
    var w16: [8192]u16 = undefined;
    var w16_heap: ?[]u16 = null;
    defer if (w16_heap) |hh| a.allocator.free(hh);
    const w16_dst: []u16 = if (content.len <= w16.len) w16[0..] else blk: {
        const hh = a.allocator.alloc(u16, content.len) catch break :blk w16[0..];
        w16_heap = hh;
        break :blk hh;
    };
    const n16 = render.toUtf16(content, w16_dst);
    // Walk CODE POINTS (a surrogate pair is one character): per-unit byte
    // arithmetic counted an emoji as 6 UTF-8 bytes and could stop between
    // its halves - the caret landed mid-sequence and Backspace then deleted
    // half of it, saving invalid UTF-8 (adversarial review r2, P0-9).
    var byte_pos: usize = seg_base; // start of current char
    var i: usize = 0;
    // advance i until the byte offset reaches the segment base
    var byte_track: usize = 0;
    while (i < n16 and byte_track < seg_base) {
        byte_track += render.utf16CodepointBytes(w16_dst, i);
        i += render.utf16CodepointUnits(w16_dst, i);
    }
    // Within-SEGMENT measurement: the segment is drawn at the text origin,
    // so its first char's x is 0. Measuring from the LINE start compared the
    // click against a prefix that includes every earlier segment, and the
    // first comparison already won — clicks after the first wrap segment
    // always landed on the segment's first char (architecture review
    // 2026-09-23, P1 折行点击). Without wrap seg_base is 0 and this is the
    // plain line-relative scan.
    var prev_end: f32 = 0.0;
    while (i < n16) {
        const units = render.utf16CodepointUnits(w16_dst, i);
        const char_end = prev_end + a.renderer.measureUtf16(w16_dst[i..], units);
        if (target_x < (prev_end + char_end) / 2.0) break; // left half -> caret before char
        byte_pos += render.utf16CodepointBytes(w16_dst, i);
        prev_end = char_end;
        i += units;
    }
    return .{ .line = line, .col = byte_pos };
}

/// WM_SYSKEYDOWN fall-through (Alt+X palette, Alt+D duplicate lines, Alt+I
/// cursors, Alt+Z wrap, Alt+Up/Down move lines). Returns false when the key
/// still belongs to DefWindowProc.
pub fn systemKeyFallback(a: *App, ev: input_mod.Event) bool {
    const hwnd = a.window.hwnd;
    const vk = ev.vk;
    if (ev.mods.alt and a.overlay.kind == .none) {
        switch (vk) {
            'X' => {
                a.palette.open(.commands);
                return true;
            },
            'D' => {
                a.workspace.editor.duplicateLinesBelow(a.workspace.buffer) catch {};
                editor_manager.afterEdit(a, hwnd);
                return true;
            },
            'I' => {
                if (ev.mods.shift) {
                    a.workspace.editor.addCursorsToLineEnds(a.workspace.buffer);
                    paint.invalidate(a, hwnd);
                    return true;
                }
            },
            'Z' => {
                a.layout.line_wrap = !a.layout.line_wrap;
                a.painter.strip_salt +%= 0x9E3779B97F4A7C15; // wrap layout changed: new strip keys
                clampScroll(
                    a,
                );
                paint.invalidate(a, hwnd);
                return true;
            },
            w.VK_UP => {
                a.workspace.editor.moveLines(a.workspace.buffer, true) catch {};
                editor_manager.afterEdit(a, hwnd);
                return true;
            },
            w.VK_DOWN => {
                a.workspace.editor.moveLines(a.workspace.buffer, false) catch {};
                editor_manager.afterEdit(a, hwnd);
                return true;
            },
            else => {},
        }
    }
    return false;
}

/// WM_LBUTTONDBLCLK: select the word under the pointer.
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
        a.workspace.editor.clearExtraCursors();
        a.workspace.editor.anchor = r.start;
        a.workspace.editor.cursor = r.end;
        paint.invalidate(a, hwnd);
    }
    return true;
}

/// WM_LBUTTONDOWN: activate the clicked pane, grab the scrollbar thumb or
/// start a text selection drag.
pub fn mouseDown(a: *App, ev: input_mod.Event) bool {
    const hwnd = a.window.hwnd;
    a.window.last_input_tick = platform.nowTicks();
    const x = ev.x;
    const y = ev.y;
    if (splitterAt(a, @floatFromInt(x), @floatFromInt(y))) |axis| {
        a.viewport.splitter_dragging = true;
        a.viewport.splitter_hot = true;
        a.viewport.splitter_axis = axis;
        _ = platform.setCapture(hwnd);
        paint.invalidate(a, hwnd);
        return true;
    }
    // activate the pane that was clicked
    const pr = paneRect(a, paneAt(a, @as(f32, @floatFromInt(x)), @as(f32, @floatFromInt(y))));
    _ = pr;
    const clicked = paneAt(a, @as(f32, @floatFromInt(x)), @as(f32, @floatFromInt(y)));
    if (clicked != a.layout.active_pane) {
        editor_manager.activatePane(a, clicked);
        editor_manager.updateTitle(a, hwnd);
    }
    if (inScrollbar(a, x, y)) {
        a.viewport.sb_dragging = true;
        _ = platform.setCapture(hwnd);
        // focus: grab the thumb where it was clicked; clicking the
        // track outside the thumb jumps (thumb centered at cursor).
        // Both fy2 and sc2.ty are ABSOLUTE client-space y.
        const fr = paneRect(a, a.layout.active_pane);
        const fy2 = @as(f32, @floatFromInt(y));
        // VISUAL rows (fixes-recheck P3: third scrollbar site still on the
        // logical-line count)
        const content_h2 = @as(f32, @floatFromInt(viewport.totalVisualRows(a))) * lineHeight(
            a,
        );
        if (content_h2 > fr.h and fr.h > 0) {
            const sc2 = sbThumbGeom(a, fr.y, fr.h, a.workspace.editor.viewport.scroll_px);
            if (fy2 >= sc2.ty and fy2 <= sc2.ty + sc2.th) {
                a.viewport.sb_grab_off = fy2 - sc2.ty;
            } else {
                a.viewport.sb_grab_off = 0;
            }
        } else {
            a.viewport.sb_grab_off = 0;
        }
        scrollFromTrackY(a, y);
        paint.invalidate(a, hwnd);
        return true;
    }
    a.window.mouse_dragging = true;
    _ = platform.setCapture(hwnd);
    const ht = hitTest(a, x, y);
    a.workspace.editor.clearExtraCursors();
    a.workspace.editor.cursor = a.workspace.buffer.lineColToByte(ht.line, ht.col);
    a.workspace.editor.anchor = a.workspace.editor.cursor;
    paint.invalidate(a, hwnd);
    return true;
}

/// WM_LBUTTONUP: end the drag and release the capture.
pub fn mouseUp(a: *App, _: input_mod.Event) bool {
    const hwnd = a.window.hwnd;
    const was_splitter = a.viewport.splitter_dragging;
    a.window.mouse_dragging = false;
    a.viewport.sb_dragging = false;
    a.viewport.splitter_dragging = false;
    _ = platform.releaseCapture();
    if (was_splitter) {
        a.viewport.splitter_hot = false;
        paint.invalidate(a, hwnd);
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
        const sy = ev.y;
        scrollFromTrackY(a, sy);
        paint.invalidateScroll(a, hwnd);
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
        a.workspace.editor.cursor = a.workspace.buffer.lineColToByte(ht.line, ht.col);
        ensureCursorVisible(
            a,
        );
        clampScroll(
            a,
        );
        paint.invalidate(a, hwnd);
    }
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
        a.workspace.editor.viewport.scroll_x -= @as(f32, @floatFromInt(delta)) * 0.5 * a.renderer.dpi_scale;
        if (a.workspace.editor.viewport.scroll_x < 0) a.workspace.editor.viewport.scroll_x = 0;
        paint.invalidate(a, hwnd);
        return true;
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
    {
        var pt = w.POINT{ .x = ev.screen_x, .y = ev.screen_y };
        _ = platform.screenToClient(hwnd, &pt);
        const hovered = paneAt(a, @floatFromInt(pt.x), @floatFromInt(pt.y));
        if (hovered != a.layout.active_pane) {
            editor_manager.activatePane(a, hovered);
            paint.invalidate(a, hwnd); // full repaint: both panes' slots changed
        }
    }
    if (@mod(delta, 120) == 0) {
        startScrollTween(a, a.workspace.editor.viewport.scroll_px_target - delta_px);
    } else {
        a.workspace.editor.viewport.scroll_px_target = @min(@max(a.workspace.editor.viewport.scroll_px_target - delta_px, 0.0), maxScrollPx(
            a,
        ));
        a.workspace.editor.viewport.scroll_px = a.workspace.editor.viewport.scroll_px_target;
        a.workspace.editor.viewport.scroll_anim_active = false;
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
    const hwnd = a.window.hwnd;
    const delta_h = ev.wheel_delta;
    a.workspace.editor.viewport.scroll_x += @as(f32, @floatFromInt(delta_h)) * 1.5 * a.renderer.dpi_scale;
    if (a.workspace.editor.viewport.scroll_x < 0) a.workspace.editor.viewport.scroll_x = 0;
    paint.invalidate(a, hwnd);
    return true;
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
