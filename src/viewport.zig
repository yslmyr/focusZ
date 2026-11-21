// Viewport & layout metrics — the focus editors.jai Viewport model plus the
// draw.jai scrollbar machinery: pixel scroll with a 0.1s chase tween,
// proximity/hold/fade scrollbar opacity, pane rectangles and text metrics.
// All state lives in App (app.zig); every entry point threads `a: *App`.
const std = @import("std");

const render = @import("render.zig");
const app_mod = @import("app.zig");
const editor_mod = @import("editor.zig");

const App = app_mod.App;
const Pane = app_mod.Pane;
const SplitterAxis = app_mod.SplitterAxis;
const w = @import("c.zig").w;
const platform = @import("platform/mod.zig");

pub const PaneRect = struct { x: f32, y: f32, w: f32, h: f32 };

pub fn scrollbarWidth(a: *App) f32 {
    // focus: floor(1.5 * char_size) * scrollbar_width_scale (scale = 1.0)
    if (a.viewport.char_advance <= 0) return 10.0 * a.renderer.dpi_scale;
    return @max(10.0, @floor(1.5 * a.viewport.char_advance));
}

/// Is a client point inside the active pane's scrollbar?
pub fn inScrollbar(a: *App, x: i32, y: i32) bool {
    const r = paneRect(a, a.layout.active_pane);
    const fx = @as(f32, @floatFromInt(x));
    const fy = @as(f32, @floatFromInt(y));
    return fx >= r.x + r.w - scrollbarWidth(
        a,
    ) and fx < r.x + r.w and
        fy >= r.y and fy < r.y + r.h;
}

/// focus fade_in: t = clamp((char_size * sensitivity - dist) / (char_size *
/// sensitivity), 0, 1) where dist is the distance from the cursor to the
/// scrollbar AREA rect (max of x/y distances).
pub fn sbProximityT(a: *App) f32 {
    const pt = platform.cursorPos(.{ .handle = a.window.hwnd }) orelse return 0.0;
    const r = paneRect(a, a.layout.active_pane);
    const sbw = scrollbarWidth(
        a,
    );
    const ax = r.x + r.w - sbw;
    const cx = @as(f32, @floatFromInt(pt.x));
    const cy = @as(f32, @floatFromInt(pt.y));
    const dist_x = @max(@abs(cx - (ax + sbw / 2.0)) - sbw / 2.0, 0.0);
    const dist_y = @max(@abs(cy - (r.y + r.h / 2.0)) - r.h / 2.0, 0.0);
    const dist = @max(dist_x, dist_y);
    // focus: char_size * scrollbar_fade_in_sensitivity (10.0 by default)
    const char = if (a.viewport.char_advance > 0) a.viewport.char_advance else 10.0 * a.renderer.dpi_scale;
    const threshold = char * 10.0;
    if (threshold <= 0) return 0.0;
    return @min(@max((threshold - dist) / threshold, 0.0), 1.0);
}

/// focus: opacity = max(proximity, fadeout_animation) (1.0 while dragging).
/// The fade-out keeps the scrollbar fully visible for 1s after the last
/// scroll (scrollbar_fade_out_delay_seconds), then animates to 0.
pub fn sbOpacity(a: *App) f32 {
    if (a.viewport.sb_dragging) return 1.0;
    const now = qpcNow();
    const freq = qpcFreqCached(
        a,
    );
    const tim = 0.30; // focus animates the fade over ~0.1s; 0.3 reads better at 200% DPI
    if (a.viewport.sb_fade_active) {
        const elapsed = @as(f32, @floatFromInt(now -| a.viewport.sb_fade_start)) / @as(f32, @floatFromInt(freq));
        const t = @min(1.0, elapsed / tim);
        a.viewport.sb_needs_repaint = t < 1.0;
        if (t >= 1.0) {
            a.viewport.sb_fade_active = false;
            a.viewport.sb_hold_until = 0; // don't restart the fade next frame
        }
        const prox = sbProximityT(
            a,
        );
        a.viewport.sb_needs_repaint = a.viewport.sb_needs_repaint or (prox > 0.0 and prox < 1.0);
        return @max(1.0 - t, prox);
    }
    if (a.viewport.sb_hold_until != 0) {
        if (now < a.viewport.sb_hold_until) {
            // within the fade-out delay: keep it fully visible
            a.viewport.sb_needs_repaint = false;
            return 1.0;
        }
        // hold ended: begin the fade-out from fully visible
        a.viewport.sb_fade_start = now;
        a.viewport.sb_fade_active = true;
        a.viewport.sb_needs_repaint = true;
        return 1.0;
    }
    const prox = sbProximityT(
        a,
    );
    a.viewport.sb_needs_repaint = prox > 0.0 and prox < 1.0;
    return prox;
}

/// Does the frame pump owe a scrollbar repaint? Runs sbOpacity WITHOUT
/// painting, so the pump can skip frames whose scrollbar pixels cannot change.
/// The 1s hold after a scroll used to repaint ~60 identical, vsync-blocked
/// frames per second (measured: 112 of 123 active wheel frames were
/// scrollbar-only), which also made the editor feel unresponsive right after a
/// scroll. sbOpacity still runs every tick, so the hold -> fade transition is
/// noticed exactly when it happens.
pub fn sbPaintNeeded(a: *App) bool {
    _ = sbOpacity(a);
    return a.viewport.sb_needs_repaint;
}

/// Any scroll activity (wheel, drag, PgUp/Dn, cursor follow) keeps the
/// scrollbar visible for scrollbar_fade_out_delay_seconds (focus
/// start_scrollbar_fade_out_animation).
pub fn noteScrollActivity(a: *App) void {
    const freq = qpcFreqCached(
        a,
    );
    const secs: u64 = @intFromFloat(1.0 * @as(f32, @floatFromInt(freq)));
    a.viewport.sb_hold_until = qpcNow() + secs;
    a.viewport.sb_fade_active = false;
    // The frame pump keeps the paints flowing while the tween runs, the
    // thumb is dragged, or the hold -> fade-out cycle walks (focus's
    // continuous frame loop does this implicitly; we schedule it ourselves).
    platform.setTimer(.{ .handle = a.window.hwnd }, .frame_pump, 10);
}

pub fn maxScrollPx(a: *App) f32 {
    const rows: f32 = @floatFromInt(visibleRows(
        a,
    ));
    // wrap: rows are VISUAL rows (a logical line spans several), so both the
    // content height and the max scroll count visual rows.
    const total: f32 = @floatFromInt(totalVisualRows(a));
    return @max(0.0, total - rows) * lineHeight(
        a,
    );
}

/// First visible row of an APPLIED pixel scroll — the ONE px -> row
/// conversion the whole editor shares (paint geometry, cursor follow,
/// clamping, the wheel/wheel-tween writers). Every px writer must set
/// scroll_line through it, or the pair (scroll_line, scroll_px) drifts apart:
/// the rows are then drawn one row away from where the pixels say they are.
/// That is exactly how the LAST line of a file ended up outside the drawn
/// range at max scroll (user report 2026-09-10: "the last line disappears when
/// the window loses focus" — the focus loss only forced the next full repaint,
/// which drew the drifted pair honestly).
pub fn rowFromPx(a: *App, px: f32) usize {
    const lh = lineHeight(a);
    if (lh <= 0) return 0;
    return @intFromFloat(@max(0.0, @floor(px / lh)));
}

/// Snap the pixel scroll to app.workspace.editor.viewport.scroll_line and stop any tween. Runs from
/// clampScroll(a, ), so every logic-driven scroll change (cursor follow, page
/// up/down, scrollbar drag, buffer/pane switch) cancels the wheel tween.
pub fn syncScrollPx(a: *App) void {
    a.workspace.editor.viewport.scroll_anim_active = false;
    a.workspace.editor.viewport.scroll_px = @as(f32, @floatFromInt(a.workspace.editor.viewport.scroll_line)) * lineHeight(
        a,
    );
    a.workspace.editor.viewport.scroll_px_target = a.workspace.editor.viewport.scroll_px;
}

/// focus: start_animation(*scroll_y, top, new_target) — retarget the tween
/// from the currently applied position to the new wheel target.
pub fn startScrollTween(a: *App, target_px: f32) void {
    const target = @min(@max(target_px, 0.0), maxScrollPx(
        a,
    ));
    if (target == a.workspace.editor.viewport.scroll_px) {
        syncScrollPx(
            a,
        );
        noteScrollActivity(
            a,
        );
        return;
    }
    a.workspace.editor.viewport.scroll_anim_start = a.workspace.editor.viewport.scroll_px;
    a.workspace.editor.viewport.scroll_px_target = target;
    a.workspace.editor.viewport.scroll_anim_t0 = qpcNow();
    a.workspace.editor.viewport.scroll_anim_active = true;
    noteScrollActivity(
        a,
    );
}

/// focus model: EVERY scroll-target change (wheel, PgUp/PgDn, cursor
/// chasing, go-to-line) retargets the 0.1s pixel tween instead of snapping;
/// app.workspace.editor.viewport.scroll_line is derived from the applied px each frame, so logic never
/// sees a stale row.
pub fn scrollToLineTarget(a: *App, target_line: usize) void {
    // With wrap on the caller passes an ABSOLUTE VISUAL ROW (the scroll
    // position is a row, not a logical line); startScrollTween clamps it
    // against the wrap-aware maxScrollPx.
    _ = visibleRows(a);
    startScrollTween(a, @as(f32, @floatFromInt(target_line)) * lineHeight(
        a,
    ));
}

/// Advance the tween (focus: viewport.top = get_animation_value(scroll_y)).
/// Returns true while the value is still moving (caller keeps repainting).
pub fn updateScrollTween(a: *App) bool {
    if (!a.workspace.editor.viewport.scroll_anim_active) return false;
    const vp = &a.workspace.editor.viewport;
    const elapsed = @as(f32, @floatFromInt(qpcNow() -| vp.scroll_anim_t0)) / @as(f32, @floatFromInt(qpcFreqCached(
        a,
    )));
    const t = @min(1.0, elapsed / 0.1); // focus: Tween_Animation duration = 0.1s
    // Whole-pixel application: the scroll fast path reuses the last frame
    // via an integer-pixel BitBlt shift; fractional interpolation would
    // force a full pane recompose on every tween frame.
    vp.scroll_px = @round(vp.scroll_anim_start + (vp.scroll_px_target - vp.scroll_anim_start) * t);
    if (t >= 1.0) {
        a.workspace.editor.viewport.scroll_px = a.workspace.editor.viewport.scroll_px_target;
        a.workspace.editor.viewport.scroll_anim_active = false;
    }
    // Derive the row from the px that is ACTUALLY applied — the landing frame
    // included. Deriving it from the rounded intermediate value and only then
    // snapping px to the target left the pair one row apart whenever the target
    // is a row boundary: @round(rows*lineHeight) drops below the f32 product,
    // floor(rounded/lh) says rows-1, while the applied px sits exactly ON the
    // rows boundary (yoff == 0, no partial row peeking in). The paint then drew
    // rows [scroll_line, scroll_line+rows-1] — one row short of the file end —
    // so the last line was never drawn, the NEXT full repaint (the one a
    // window losing focus triggers) removed the stale pixels the scroll fast
    // path had left there, and the user saw the second-to-last line at the
    // bottom (report 2026-09-10).
    vp.scroll_line = rowFromPx(a, vp.scroll_px);
    return a.workspace.editor.viewport.scroll_anim_active;
}

/// Sub-row draw offset for the ACTIVE pane (rows sit at base + R*lh - px,
/// so the offset is always derived from the applied px, tweening or not —
/// the high-res wheel snap path also leaves px on a fractional position).
pub fn activePaneYOff(a: *App) f32 {
    const lh = lineHeight(
        a,
    );
    if (lh <= 0) return 0.0;
    const frac = a.workspace.editor.viewport.scroll_px - @floor(a.workspace.editor.viewport.scroll_px / lh) * lh;
    return if (frac == 0.0) 0.0 else -(frac);
}

/// Thumb geometry shared by drawing, grabbing and dragging (focus
/// draw_scrollbar: h = floor(area.h * area.h/content_h), floor position over
/// the leftover zone, then shrink 1px each side, min 5px).
pub fn sbThumbGeom(a: *App, track_y: f32, track_h: f32, scroll_px: f32) struct { ty: f32, th: f32 } {
    // VISUAL rows: the logical-line count made the thumb ~4x too short in
    // wrap mode and mis-mapped every drag (rectification re-review §六
    // scrollbar geometry).
    const content_h = @as(f32, @floatFromInt(totalVisualRows(a))) * lineHeight(a);
    const h0 = @max(5.0, @floor(track_h * (track_h / content_h)));
    const max_px = content_h - track_h;
    const ty = if (max_px <= 0)
        track_y
    else
        @floor(track_y + (scroll_px / max_px) * (track_h - h0));
    return .{ .ty = ty, .th = @max(5.0, h0 - 2.0) };
}

/// Focus: while dragging the thumb follows the mouse (scrollbar_grab_point
/// keeps the grab offset); a click on the track jumps so the thumb is
/// centered under the cursor. All positions are ABSOLUTE client-space y,
/// matching sbThumbGeom (which bakes the track origin in).
pub fn scrollFromTrackY(a: *App, y: i32) void {
    const r = paneRect(a, a.layout.active_pane);
    const fy = @as(f32, @floatFromInt(y));
    const content_h = @as(f32, @floatFromInt(totalVisualRows(a))) * lineHeight(
        a,
    );
    if (content_h <= r.h or r.h <= 0) {
        return;
    }
    const sc = sbThumbGeom(a, r.y, r.h, a.workspace.editor.viewport.scroll_px);
    const thumb_top = if (a.viewport.sb_grab_off == 0) fy - sc.th / 2.0 else fy - a.viewport.sb_grab_off;
    const zone = r.h - sc.th;
    const frac = if (zone > 0) @min(@max((thumb_top - r.y) / zone, 0.0), 1.0) else 0.0;
    const max_px = maxScrollPx(
        a,
    );
    if (max_px > 0) {
        a.workspace.editor.viewport.scroll_line = @intFromFloat(frac * max_px / lineHeight(
            a,
        ));
        clampScroll(
            a,
        );
    }
    noteScrollActivity(
        a,
    );
}

// Layout constants are in logical px @96dpi; scaled by the renderer's
// dpi_scale so proportions hold on high-DPI displays.
pub fn gutterWidth(a: *App) f32 {
    if (!a.window.show_line_numbers) return 0;
    return 52.0 * a.renderer.dpi_scale;
}

pub fn padLeft(a: *App) f32 {
    return 8.0 * a.renderer.dpi_scale;
}

pub fn padTop(a: *App) f32 {
    return 2.0 * a.renderer.dpi_scale;
}

pub fn cursorWidth(a: *App) f32 {
    return 2.0 * a.renderer.dpi_scale;
}

/// X where line content starts on screen (pane-local origin + horizontal scroll).
pub fn textOriginX(a: *App) f32 {
    return a.layout.draw_x0 + gutterWidth(
        a,
    ) + padLeft(
        a,
    ) - a.workspace.editor.viewport.scroll_x;
}

pub fn lineHeight(a: *App) f32 {
    return if (a.renderer.line_height > 0) a.renderer.line_height else 20.0;
}

// focus keeps the NATIVE window frame: Windows draws the caption strip
// (icon, title, min/max/close) and focus recolors it via DWMWA_CAPTION_COLOR
// so it blends with the theme (platform_set_border_color in windows.jai).
// The client area therefore has no title strip of its own.
pub fn titleBarH() f32 {
    return 0.0;
}

pub fn paneCount(a: *App) usize {
    return if (a.layout.panes.items.len == 0) 1 else a.layout.panes.items.len;
}

fn splitterMinPx(a: *App, total: f32) f32 {
    const preferred = @max(160.0 * a.renderer.dpi_scale, a.viewport.char_advance * 12.0);
    return @min(preferred, total * 0.45);
}

fn splitPx(a: *App, total: f32, ratio: f32) f32 {
    if (total <= 0) return 0;
    const min_px = splitterMinPx(a, total);
    const lo = min_px;
    const hi = total - min_px;
    const r = if (hi <= lo) 0.5 else if (ratio < lo / total) lo / total else if (ratio > hi / total) hi / total else ratio;
    return @floor(total * r);
}

/// Return the splitter under a client point, if any. A vertical splitter
/// changes pane widths; a horizontal splitter changes pane heights.
pub fn splitterAt(a: *App, x: f32, y: f32) ?SplitterAxis {
    if (paneCount(a) < 2) return null;
    const ty = titleBarH();
    const th = textAreaHeight(a);
    const tw = @as(f32, @floatFromInt(a.window.client_w));
    const tolerance = @max(5.0, 4.0 * a.renderer.dpi_scale);
    const has_vertical = paneCount(a) >= 3 or !a.layout.two_vertical;
    const has_horizontal = paneCount(a) >= 3 or a.layout.two_vertical;
    if (has_vertical) {
        const sx = splitPx(a, tw, a.layout.split_ratio_x);
        if (y >= ty and y < ty + th and @abs(x - sx) <= tolerance) return .vertical;
    }
    if (has_horizontal) {
        const sy = ty + splitPx(a, th, a.layout.split_ratio_y);
        if (x >= 0 and x < tw and @abs(y - sy) <= tolerance) return .horizontal;
    }
    return null;
}

/// Move a splitter to a client-space coordinate, retaining a safe minimum
/// pane width/height on both sides.
pub fn setSplitterPosition(a: *App, axis: SplitterAxis, client_pos: f32) void {
    const ty = titleBarH();
    const total = switch (axis) {
        .vertical => @as(f32, @floatFromInt(a.window.client_w)),
        .horizontal => textAreaHeight(a),
    };
    if (total <= 0) return;
    const min_px = splitterMinPx(a, total);
    const local = if (axis == .vertical) client_pos else client_pos - ty;
    const lo = min_px;
    const hi = total - min_px;
    const clamped = if (hi <= lo) total * 0.5 else if (local < lo) lo else if (local > hi) hi else local;
    const ratio = clamped / total;
    switch (axis) {
        .vertical => a.layout.split_ratio_x = ratio,
        .horizontal => a.layout.split_ratio_y = ratio,
    }
}

pub fn paneRect(a: *App, i: usize) PaneRect {
    const n = paneCount(
        a,
    );
    const ty = titleBarH();
    const th = textAreaHeight(
        a,
    );
    const tw = @as(f32, @floatFromInt(a.window.client_w));
    const split_x = splitPx(a, tw, a.layout.split_ratio_x);
    const split_y = splitPx(a, th, a.layout.split_ratio_y);
    if (n == 1) return .{ .x = 0, .y = ty, .w = tw, .h = th };
    if (n == 2 and !a.layout.two_vertical) {
        return if (i == 0)
            .{ .x = 0, .y = ty, .w = split_x, .h = th }
        else
            .{ .x = split_x, .y = ty, .w = tw - split_x, .h = th };
    }
    if (n == 2) {
        return if (i == 0)
            .{ .x = 0, .y = ty, .w = tw, .h = split_y }
        else
            .{ .x = 0, .y = ty + split_y, .w = tw, .h = th - split_y };
    }
    // 2x2 grid (3-4 panes)
    const col = i % 2;
    const row = i / 2;
    return .{
        .x = if (col == 0) 0 else split_x,
        .y = ty + if (row == 0) 0 else split_y,
        .w = if (col == 0) split_x else tw - split_x,
        .h = if (row == 0) split_y else th - split_y,
    };
}

/// Pane containing a client point (text area coordinates); clamped.
pub fn paneAt(a: *App, x: f32, y: f32) usize {
    const n = paneCount(
        a,
    );
    var best: usize = 0;
    var i: usize = 0;
    while (i < n) : (i += 1) {
        const r = paneRect(a, i);
        if (x >= r.x and x < r.x + r.w and y >= r.y and y < r.y + r.h) return i;
    }
    _ = &best;
    return a.layout.active_pane;
}

pub fn statusBarHeight(a: *App) f32 {
    if (!a.window.show_status_bar) return 0;
    return lineHeight(
        a,
    ) * 0.9;
}

pub fn textAreaHeight(a: *App) f32 {
    var h = @as(f32, @floatFromInt(a.window.client_h)) - titleBarH() - statusBarHeight(
        a,
    );
    if (a.build.visible) h -= buildPanelHeight(
        a,
    );
    // Pixel-grid alignment: a fractional pane height splits a physical pixel
    // between the pane and the status bar and disables EVERY incremental
    // scroll path (both the recompose and the BitBlt-shift fast path bail on
    // non-integer pane rects). Round down; the status bar fill absorbs the
    // sub-pixel remainder.
    return @floor(@max(0.0, h));
}

pub fn buildPanelHeight(a: *App) f32 {
    return @as(f32, @floatFromInt(a.window.client_h)) * 0.25;
}

pub fn visibleRows(a: *App) usize {
    const r = paneRect(a, a.layout.active_pane);
    // Rows start at padTop inside the pane, so only the height below it fits
    // whole rows. Counting the full r.h overestimates by one: at max scroll
    // the last line's bottom overflows the pane and gets clipped, leaving
    // the second-to-last line as the bottom-most fully visible row.
    return @intFromFloat(@max(1.0, (r.h - padTop(a)) / lineHeight(
        a,
    )));
}

/// Split one line's content into wrap-segment START offsets (byte offsets
/// within the line, snapped to UTF-8 char boundaries). Segments break by
/// MEASURED WIDTH: a character that would push past `text_w` starts the next
/// row. The previous char-count segmentation (cpr bytes, cpr calibrated on
/// ASCII digits) wrapped CJK text at ~half the editor width — a CJK glyph is
/// 3 bytes but ~1.7 ASCII columns wide (user report: 折行在编辑器中央、撑不满).
pub fn wrapSegments(a: *App, content: []const u8, text_w: f32, starts: []usize) usize {
    if (text_w <= 1.0) {
        // Callers read starts[0] unconditionally out of undefined arrays —
        // the early return used to hand them garbage (re-review #17).
        if (starts.len > 0) starts[0] = 0;
        return 1;
    }
    starts[0] = 0;
    var n: usize = 1;
    var pos: usize = 0;
    var x: f32 = 0;
    while (pos < content.len) {
        const clen: usize = std.unicode.utf8ByteSequenceLength(content[pos]) catch 1;
        const char_w = a.renderer.measureText(content[pos .. pos + clen]);
        if (x + char_w > text_w and pos > starts[n - 1]) {
            if (n >= starts.len) break;
            starts[n] = pos;
            n += 1;
            x = 0;
        }
        x += char_w;
        pos += clen;
    }
    return n;
}

/// Usable text width for wrap segmentation (the pane span right of the
/// gutter, padding on both sides).
pub fn wrapTextWidth(a: *App) f32 {
    // draw_w is transient paint state (save->set->restore), so OUTSIDE paint
    // it is 0 and this used to return a negative width — every non-paint
    // wrap computation (arrow keys, paging, hitTest, IME caret, the wrap
    // table itself) degraded to one segment per line (rectification
    // re-review #15). During paint keep the per-pane exact value; otherwise
    // fall back to the active pane's geometry.
    const width = if (a.layout.draw_w > 0.0) a.layout.draw_w else paneRect(a, a.layout.active_pane).w;
    return width - gutterWidth(
        a,
    ) - padLeft(
        a,
    ) * 2.0;
}

// ---- visual-row scroll model ----
// With wrap on, the scroll position (viewport.scroll_line — same field,
// reinterpreted) is the FIRST VISIBLE ABSOLUTE VISUAL ROW: logical lines
// span several visual rows and the view scrolls one ROW at a time. The row
// table (first absolute row of every logical line + the total) backs every
// row <-> line conversion; the key (document identity, edit serial, line
// count, wrap width, wrap flag) rebuilds it on switches/edits/resizes/
// toggle.

pub fn wrapTableKey(a: *App) u64 {
    // Document identity (architecture review 2026-09-26, A7b): the buffer
    // POINTER is mixed in at full width, so two same-shaped documents (same
    // line count, edit serial 0, same width) can never share a table. The
    // old key was purely content-shaped, and the App-level single table
    // stuck to "whatever was drawn last" — pane-painting swaps
    // workspace.buffer per pane, activatePane and closeBuffer re-point it
    // directly — all masked only by activateBuffer's wrap_key=0 reset.
    const doc: u64 = @intFromPtr(a.workspace.buffer);
    const bits: u64 = @as(u32, @bitCast(wrapTextWidth(a)));
    // Font dimension (rectification re-review #16): wrapSegments measures
    // with renderer.measureText, which Ctrl+Plus/Minus/0 changes, but the
    // geometric width did not — the table then stayed stale until an
    // edit/resize. char_advance is exactly measureText("0") and is
    // refreshed on every font/DPI resource rebuild (theme_manager).
    const font: u64 = @as(u32, @bitCast(a.viewport.char_advance));
    return a.workspace.buffer.edit_serial *% 0x9E3779B97F4A7C15 ^
        (@as(u64, a.workspace.buffer.lineCount()) << 1) ^
        bits ^ @as(u64, @intFromBool(a.layout.line_wrap)) ^
        (doc *% 0xC2B2AE3D27D4EB4F) ^ (font *% 0xD6E8FEB86659FD93);
}

/// Build/reuse the wrap row table; returns the total visual row count.
pub fn ensureWrapTable(a: *App) usize {
    const lines = a.workspace.buffer.lineCount();
    const key = wrapTableKey(a);
    if (a.layout.wrap_key == key and a.layout.wrap_first_row.len >= lines) return a.layout.wrap_total;
    if (a.layout.wrap_first_row.len < lines) {
        // page-owned like the renderer caches: the table is a process-
        // lifetime cache, and tests use testing.allocator for the editor
        // (a leaking cache there would fail the whole suite)
        const grown = std.heap.page_allocator.realloc(a.layout.wrap_first_row, lines) catch {
            // keep a stale table rather than crashing: the callers below
            // clamp their row math, the view just degrades for this frame
            return a.layout.wrap_total;
        };
        a.layout.wrap_first_row = grown;
    }
    const text_w = wrapTextWidth(a);
    var total: usize = 0;
    var lb: [8192]u8 = undefined;
    var line: usize = 0;
    while (line < lines) : (line += 1) {
        a.layout.wrap_first_row[line] = total;
        // Per-line heap scope: one lb_heap across the loop leaked every
        // >8KB line's allocation except the last (architecture review
        // 2026-09-23, P1 折行表长行泄漏).
        var lb_heap: ?[]u8 = null;
        defer if (lb_heap) |h| a.workspace.buffer.allocator.free(h);
        const content = a.workspace.buffer.lineContentBig(line, &lb, &lb_heap);
        var starts: [256]usize = undefined;
        total += wrapSegments(a, content, text_w, &starts);
    }
    a.layout.wrap_key = key;
    a.layout.wrap_total = total;
    return total;
}

/// Total VISUAL rows of the file (logical lines when wrap is off).
pub fn totalVisualRows(a: *App) usize {
    if (!a.layout.line_wrap) return a.workspace.buffer.lineCount();
    return ensureWrapTable(a);
}

/// Absolute visual row -> (logical line, segment index) via the row table.
pub fn rowToLineSeg(a: *App, row: usize) struct { line: usize, seg: usize } {
    if (!a.layout.line_wrap) {
        // wrap off: a visual row IS a logical row — never build the table
        // for this (one PgDn used to allocate the whole-document row table,
        // rectification re-review §六 rowToLineSeg).
        const lines0 = a.workspace.buffer.lineCount();
        return .{ .line = @min(row, lines0 -| 1), .seg = 0 };
    }
    _ = ensureWrapTable(a);
    // Bound by the TABLE's length, not lineCount: after a wrap-table realloc
    // failure the stale (shorter) table stays installed and an unguarded
    // lineCount index panicked on it (rectification re-review #9).
    const first = a.layout.wrap_first_row;
    const n = @min(first.len, a.workspace.buffer.lineCount());
    if (n == 0) return .{ .line = 0, .seg = 0 };
    var lo: usize = 0;
    var hi: usize = n;
    while (lo + 1 < hi) {
        const mid = lo + (hi - lo) / 2;
        if (first[mid] <= row) lo = mid else hi = mid;
    }
    return .{ .line = lo, .seg = row -| first[lo] };
}

/// Absolute visual row of a logical line's FIRST segment.
pub fn lineStartRow(a: *App, line: usize) usize {
    if (!a.layout.line_wrap) return line;
    _ = ensureWrapTable(a);
    if (line >= a.workspace.buffer.lineCount()) return if (a.layout.wrap_total > 0) a.layout.wrap_total - 1 else 0;
    // Same stale-table guard as rowToLineSeg (re-review #9): a shorter table
    // than lineCount clamps to its last known row instead of indexing OOB.
    const first = a.layout.wrap_first_row;
    const n = @min(first.len, a.workspace.buffer.lineCount());
    if (n == 0) return 0;
    return first[@min(line, n - 1)];
}

/// Rectangle containment shared by the overlay/build-panel/dialog hit
/// tests (architecture review 2026-09-26, B5): five copies of the same
/// comparison, one with a re-derived width already wrong once. `r` needs
/// x/y/w/h fields.
pub fn rectContains(r: anytype, x: f32, y: f32) bool {
    return x >= r.x and x < r.x + r.w and y >= r.y and y < r.y + r.h;
}

/// Jump the active editor to the start of `line` (0-based, clamped) and
/// center the view on it: cursor/anchor set, scroll put half a page above
/// the target's first visual row (wrap-aware). Shared by the go-to-line
/// overlay and build-error navigation (architecture review 2026-09-26,
/// B5); callers add their own invalidate/updateTitle extras.
pub fn jumpToLine(a: *App, line: usize) void {
    @import("history.zig").pushCurrentBeforeJump(a); // report step #5: every deliberate jump is a return anchor
    jumpToLineNoAnchor(a, line);
}

/// The jump body without the history anchor — history traversal
/// (history.zig gotoEntry) uses this: landing ON a history entry must not
/// push into / truncate the very ring being traversed.
pub fn jumpToLineNoAnchor(a: *App, line: usize) void {
    const target = @min(line, a.workspace.buffer.lineCount() -| 1);
    a.workspace.editor.setSinglePos(a.workspace.buffer.lineColToByte(target, 0));
    const rows = visibleRows(a);
    // wrap: scroll in VISUAL rows — start at the target line's first segment
    a.workspace.editor.viewport.scroll_line = lineStartRow(a, target) -| (rows / 2);
    clampScroll(a);
}

/// Absolute visual row of a (line, column) position.
pub fn cursorAbsRow(a: *App, lc: anytype) usize {
    if (!a.layout.line_wrap) return lc.line;
    const base = lineStartRow(a, lc.line);
    var lb: [8192]u8 = undefined;
    var lb_heap: ?[]u8 = null;
    defer if (lb_heap) |h| a.workspace.buffer.allocator.free(h);
    const content = a.workspace.buffer.lineContentBig(lc.line, &lb, &lb_heap);
    const text_w = wrapTextWidth(a);
    var starts: [256]usize = undefined;
    const nsegs = wrapSegments(a, content, text_w, &starts);
    var k: usize = 0;
    while (k + 1 < nsegs and starts[k + 1] <= lc.col) k += 1;
    return base + k;
}

/// The wrap segment containing `col` of `line`, plus per-segment facts.
const WrapSeg = struct { start: usize, seg: usize, nsegs: usize, seg_len: usize };

fn wrapSegOf(a: *App, line: usize, col: usize) WrapSeg {
    const text_w = wrapTextWidth(a);
    var lb: [8192]u8 = undefined;
    var lb_heap: ?[]u8 = null;
    defer if (lb_heap) |h| a.workspace.buffer.allocator.free(h);
    const content = a.workspace.buffer.lineContentBig(line, &lb, &lb_heap);
    var starts: [256]usize = undefined;
    const nsegs = wrapSegments(a, content, text_w, &starts);
    var k: usize = 0;
    while (k + 1 < nsegs and starts[k + 1] <= col) k += 1;
    const seg_end = if (k + 1 < nsegs) starts[k + 1] else content.len;
    return .{ .start = starts[k], .seg = k, .nsegs = nsegs, .seg_len = seg_end - starts[k] };
}

/// Wrap-aware vertical navigation across ALL cursors: Up/Down move by VISUAL row
/// (wrap segment), preserving per-cursor desired_col / relative within-segment col.
pub fn moveVisualSteps(a: *App, steps: usize, up: bool, shift: bool) void {
    const ed = a.workspace.editor;
    const buf = a.workspace.buffer;
    ed.col_sel = null;
    if (steps == 0) return;
    if (steps > 1) {
        const total_rows = totalVisualRows(a);
        if (total_rows == 0) return;
        for (ed.allCursorsMut()) |*c| {
            const lc = buf.byteToLineCol(c.cursor);
            const sticky = @max(c.desired_col, lc.col);
            const abs = cursorAbsRow(a, lc);
            const target_row = if (up) abs -| steps else @min(abs + steps, total_rows - 1);
            const hit = rowToLineSeg(a, target_row);
            const new_cur = buf.lineColToByte(hit.line, sticky);
            c.cursor = new_cur;
            if (!shift) c.anchor = new_cur;
            c.desired_col = sticky;
        }
        ed.normalizeCursors();
        return;
    }

    const total_lines = buf.lineCount();
    for (ed.allCursorsMut()) |*c| {
        if (!shift and !c.isEmpty()) {
            const pos = if (up) c.start() else c.end();
            c.cursor = pos;
            c.anchor = pos;
            c.desired_col = buf.byteToLineCol(pos).col;
            continue;
        }
        const lc = buf.byteToLineCol(c.cursor);
        const cur = wrapSegOf(a, lc.line, lc.col);
        const rel = lc.col - cur.start;
        var target_line = lc.line;
        var target_col: usize = 0;
        if (up) {
            if (cur.seg > 0) {
                const prev = wrapSegOf(a, lc.line, cur.start -| 1);
                target_col = prev.start + @min(rel, prev.seg_len);
            } else if (lc.line > 0) {
                target_line = lc.line - 1;
                const last = wrapSegOf(a, target_line, std.math.maxInt(usize));
                target_col = last.start + @min(rel, last.seg_len);
            } else continue;
        } else {
            if (cur.seg + 1 < cur.nsegs) {
                const next = wrapSegOf(a, lc.line, cur.start + cur.seg_len + 1);
                target_col = next.start + @min(rel, next.seg_len);
            } else if (lc.line + 1 < total_lines) {
                target_line = lc.line + 1;
                const first = wrapSegOf(a, target_line, 0);
                target_col = first.start + @min(rel, first.seg_len);
            } else continue;
        }
        const new_cur = buf.lineColToByte(target_line, target_col);
        c.cursor = new_cur;
        if (!shift) c.anchor = new_cur;
        c.desired_col = @max(c.desired_col, lc.col);
    }
    ed.normalizeCursors();
}

pub fn moveUpVisual(a: *App, shift: bool) void {
    moveVisualSteps(a, 1, true, shift);
}

pub fn moveDownVisual(a: *App, shift: bool) void {
    moveVisualSteps(a, 1, false, shift);
}

pub fn ensureCursorVisible(a: *App) void {
    const lc = a.workspace.buffer.byteToLineCol(a.workspace.editor.focusCursor().cursor);
    const rows = visibleRows(
        a,
    );
    // Wrap: the scroll position is an ABSOLUTE VISUAL ROW and the caret's
    // row is its absolute visual row (first_row[line] + segment). The old
    // logical-line checks were off by every row the wrapped lines above add.
    if (a.layout.line_wrap) {
        const abs = cursorAbsRow(a, lc);
        if (abs < a.workspace.editor.viewport.scroll_line) {
            scrollToLineTarget(a, abs);
        } else if (abs >= a.workspace.editor.viewport.scroll_line + rows) {
            scrollToLineTarget(a, abs -| (rows - 1));
        }
        // Horizontal follow skipped: wrap never scrolls horizontally (each
        // row is already the wrapped width). The wrap-unaware line prefix
        // here used to explode scroll_x and shove every row left over the
        // line numbers (user report: 滚屏导致编辑器内容与行号重叠显示).
        a.workspace.editor.viewport.scroll_x = 0;
        return;
    }
    if (lc.line < a.workspace.editor.viewport.scroll_line) scrollToLineTarget(a, lc.line);
    if (lc.line >= a.workspace.editor.viewport.scroll_line + rows) scrollToLineTarget(a, lc.line - rows + 1);

    // horizontal follow: keep the caret column inside the viewport
    const line_start = a.workspace.buffer.lineColToByte(lc.line, 0);
    const cursor_px = measurePrefixBytes(a, line_start, lc.col);
    const view_w = @as(f32, @floatFromInt(a.window.client_w)) - gutterWidth(
        a,
    ) - padLeft(
        a,
    );
    if (view_w > 0) {
        if (cursor_px < a.workspace.editor.viewport.scroll_x) a.workspace.editor.viewport.scroll_x = cursor_px;
        if (cursor_px + 20.0 * a.renderer.dpi_scale > a.workspace.editor.viewport.scroll_x + view_w) {
            a.workspace.editor.viewport.scroll_x = cursor_px + 20.0 * a.renderer.dpi_scale - view_w;
        }
        if (a.workspace.editor.viewport.scroll_x < 0) a.workspace.editor.viewport.scroll_x = 0;
    }
}

pub fn clampScroll(a: *App) void {
    const rows = visibleRows(
        a,
    );
    // wrap: the scroll position is an absolute VISUAL row — clamp against
    // the total visual row count, not the logical line count.
    const max_scroll = totalVisualRows(a) -| rows;
    if (a.workspace.editor.viewport.scroll_line > max_scroll) {
        // FOCUSZ_TRACE witness: every scroll_line reduction names its cause.
        // A window that merely LOSES FOCUS must never appear here (focus only
        // changes how the editor is drawn).
        render.trace("clamp scroll_line {d}->{d} rows={d} lines={d} client={d}x{d} pane_h={d:.1} lh={d:.2}", .{
            a.workspace.editor.viewport.scroll_line,
            max_scroll,
            rows,
            a.workspace.buffer.lineCount(),
            a.window.client_w,
            a.window.client_h,
            paneRect(a, a.layout.active_pane).h,
            a.renderer.line_height,
        });
        a.workspace.editor.viewport.scroll_line = max_scroll;
    }
    // ALWAYS re-sync px: every logic scroll (drag, PgUp/Dn, cursor follow)
    // updates a.workspace.editor.viewport.scroll_line, and the thumb/content are drawn from a.workspace.editor.viewport.scroll_px.
    // The wheel tween is the only px writer that must NOT come through here,
    // and it never calls clampScroll between retargets.
    syncScrollPx(
        a,
    );
}

/// Bytes per wrap segment for the current pane (avg char width estimate,
/// UTF-8 boundary snapping happens at segment use).
/// Measure width of the first n UTF-8 bytes of line content (n snapped to char boundary).
pub fn measurePrefix(a: *App, content: []const u8, n: usize) f32 {
    var w16: [8192]u16 = undefined;
    const n16 = render.toUtf16(content, &w16);
    var byte_pos: usize = 0;
    var i: usize = 0;
    // Walk code POINTS (a surrogate pair is one): per-unit arithmetic put
    // selection/highlight boundaries inside non-BMP characters (adversarial
    // review r2, P0-9).
    while (i < n16 and byte_pos < n) {
        byte_pos += render.utf16CodepointBytes(&w16, i);
        i += render.utf16CodepointUnits(&w16, i);
    }
    return a.renderer.measureUtf16(&w16, i);
}

/// Measure width of line prefix up to byte offset col (from line start offset).
pub fn measurePrefixBytes(a: *App, line_start: usize, col: usize) f32 {
    // Heap path past 8KB: the click mapping reads the whole line via
    // lineContentBig, so caret/IME measurement must cover the same span or
    // long-line clicks, caret drawing and horizontal follow disagree
    // (architecture review 2026-09-23, P1 >8KB 测量范围).
    var buf: [8192]u8 = undefined;
    var heap: ?[]u8 = null;
    defer if (heap) |h| a.allocator.free(h);
    const slice = if (col <= buf.len) a.workspace.buffer.copyRange(line_start, line_start + col, &buf) else blk: {
        heap = a.allocator.alloc(u8, col) catch {
            var end = @min(line_start + buf.len, a.workspace.buffer.len);
            while (end > line_start and end < a.workspace.buffer.len and (a.workspace.buffer.at(end) & 0xC0) == 0x80) {
                end -= 1;
            }
            break :blk a.workspace.buffer.copyRange(line_start, end, &buf);
        };
        break :blk a.workspace.buffer.copyRange(line_start, line_start + col, heap.?);
    };
    var w16: [8192]u16 = undefined;
    var w16_heap: ?[]u16 = null;
    defer if (w16_heap) |h| a.allocator.free(h);
    const w16_dst: []u16 = if (slice.len + 1 <= w16.len) w16[0..] else blk: {
        w16_heap = a.allocator.alloc(u16, slice.len + 1) catch break :blk w16[0..];
        break :blk w16_heap.?;
    };
    const n16 = render.toUtf16(slice, w16_dst);
    return a.renderer.measureUtf16(w16_dst, n16);
}

pub const ColumnDir = enum { up, down, left, right };

fn hasMeasurer(a: *const App) bool {
    if (a.renderer.backend == .d2d) return a.renderer.text_format != null;
    return a.renderer.measure_graphics != null or a.renderer.graphics != null;
}

fn fallbackAdvance(a: *const App) f32 {
    return if (a.viewport.char_advance > 0) a.viewport.char_advance else 8.0;
}

fn isWideFallbackCodepoint(cp: u21) bool {
    return (cp >= 0x1100 and cp <= 0x115F) or
        cp == 0x2329 or cp == 0x232A or
        (cp >= 0x2E80 and cp <= 0xA4CF and cp != 0x303F) or
        (cp >= 0xAC00 and cp <= 0xD7A3) or
        (cp >= 0xF900 and cp <= 0xFAFF) or
        (cp >= 0xFE10 and cp <= 0xFE6F) or
        (cp >= 0xFF00 and cp <= 0xFF60) or
        (cp >= 0xFFE0 and cp <= 0xFFE6) or
        (cp >= 0x1F300 and cp <= 0x1FAFF) or
        (cp >= 0x20000 and cp <= 0x3FFFF);
}

fn fallbackCodepointWidth(adv: f32, cp: u21) f32 {
    return if (isWideFallbackCodepoint(cp)) adv * 2.0 else adv;
}

fn snapUtf8Boundary(content: []const u8, byte_idx: usize) usize {
    if (byte_idx >= content.len) return content.len;
    var c = byte_idx;
    while (c > 0 and (content[c] & 0xC0) == 0x80) : (c -= 1) {}
    return c;
}

/// Measure horizontal pixel offset of `col_byte` from the start of `line`.
pub fn lineByteToX(a: *App, line: usize, col_byte: usize) f32 {
    const buf = a.workspace.buffer;
    if (buf.lineCount() == 0) return 0.0;
    const clamped_line = @min(line, buf.lineCount() - 1);
    var line_buf: [8192]u8 = undefined;
    var heap: ?[]u8 = null;
    defer if (heap) |h| buf.allocator.free(h);
    const content = buf.lineContentBig(clamped_line, &line_buf, &heap);
    const col = snapUtf8Boundary(content, col_byte);
    if (col == 0) return 0.0;
    if (hasMeasurer(a)) {
        const line_start = buf.lineColToByte(clamped_line, 0);
        return measurePrefixBytes(a, line_start, col);
    }
    const adv = fallbackAdvance(a);
    var px: f32 = 0.0;
    var i: usize = 0;
    while (i < col) {
        const clen = std.unicode.utf8ByteSequenceLength(content[i]) catch 1;
        const next_i = @min(col, i + clen);
        const cp = std.unicode.utf8Decode(content[i..next_i]) catch 0xFFFD;
        px += fallbackCodepointWidth(adv, cp);
        i = next_i;
    }
    return px;
}

/// Inverse of `lineByteToX`: nearest UTF-8 boundary byte offset from `base_col` for horizontal `target_x`.
pub fn xToLineByteFrom(a: *App, line: usize, base_col: usize, target_x: f32) usize {
    const buf = a.workspace.buffer;
    if (buf.lineCount() == 0) return 0;
    const clamped_line = @min(line, buf.lineCount() - 1);
    var line_buf: [8192]u8 = undefined;
    var heap: ?[]u8 = null;
    defer if (heap) |h| buf.allocator.free(h);
    const content = buf.lineContentBig(clamped_line, &line_buf, &heap);
    const base = snapUtf8Boundary(content, base_col);
    if (target_x <= 0.0) return base;

    if (hasMeasurer(a)) {
        var w16: [8192]u16 = undefined;
        var w16_heap: ?[]u16 = null;
        defer if (w16_heap) |hh| a.allocator.free(hh);
        const w16_dst: []u16 = if (content.len + 1 <= w16.len) w16[0..] else blk: {
            const hh = a.allocator.alloc(u16, content.len + 1) catch break :blk w16[0..];
            w16_heap = hh;
            break :blk hh;
        };
        const n16 = render.toUtf16(content, w16_dst);
        var byte_pos: usize = base;
        var i: usize = 0;
        var byte_track: usize = 0;
        while (i < n16 and byte_track < base) {
            byte_track += render.utf16CodepointBytes(w16_dst, i);
            i += render.utf16CodepointUnits(w16_dst, i);
        }
        var prev_end: f32 = 0.0;
        while (i < n16) {
            const units = render.utf16CodepointUnits(w16_dst, i);
            const char_end = prev_end + a.renderer.measureUtf16(w16_dst[i..], units);
            if (target_x < (prev_end + char_end) / 2.0) break;
            byte_pos += render.utf16CodepointBytes(w16_dst, i);
            prev_end = char_end;
            i += units;
        }
        return byte_pos;
    }

    const adv = fallbackAdvance(a);
    var prev_end: f32 = 0.0;
    var byte_pos: usize = base;
    while (byte_pos < content.len) {
        const clen = std.unicode.utf8ByteSequenceLength(content[byte_pos]) catch 1;
        const next_pos = @min(content.len, byte_pos + clen);
        const cp = std.unicode.utf8Decode(content[byte_pos..next_pos]) catch 0xFFFD;
        const cw = fallbackCodepointWidth(adv, cp);
        if (target_x < prev_end + cw * 0.5) break;
        prev_end += cw;
        byte_pos = next_pos;
    }
    return byte_pos;
}

/// Nearest UTF-8 boundary byte offset from line start for horizontal `target_x`.
pub fn xToLineByte(a: *App, line: usize, target_x: f32) usize {
    return xToLineByteFrom(a, line, 0, target_x);
}

/// Project `ColumnBoxState` onto `[min_line..=max_line]` and update editor cursors.
pub fn applyColumnBox(a: *App, st: editor_mod.ColumnBoxState) void {
    const buf = a.workspace.buffer;
    const ed = a.workspace.editor;
    const max_line = buf.lineCount() -| 1;
    const anc_line = @min(st.anchor_line, max_line);
    const act_line = @min(st.active_line, max_line);
    var l0 = @min(anc_line, act_line);
    var l1 = @max(anc_line, act_line);
    if (l1 - l0 + 1 > editor_mod.max_cursors) {
        ed.cursor_limit_hit = true;
        if (act_line >= anc_line) {
            l1 = l0 + editor_mod.max_cursors - 1;
        } else {
            l0 = l1 - (editor_mod.max_cursors - 1);
        }
    }
    const count = l1 - l0 + 1;
    var stack: [64]editor_mod.CursorPos = undefined;
    var heap: ?[]editor_mod.CursorPos = null;
    defer if (heap) |h| a.allocator.free(h);
    const out: []editor_mod.CursorPos = if (count <= stack.len) stack[0..count] else blk: {
        heap = a.allocator.alloc(editor_mod.CursorPos, count) catch return;
        break :blk heap.?;
    };
    for (0..count) |i| {
        const ln = l0 + i;
        const line_start = buf.lineColToByte(ln, 0);
        const anc_col = xToLineByte(a, ln, st.anchor_px);
        const act_col = xToLineByte(a, ln, st.active_px);
        out[i] = .{
            .cursor = line_start + act_col,
            .anchor = line_start + anc_col,
            .desired_col = act_col,
            .seq = ed.nextSeq(),
        };
    }
    const focus_idx: usize = if (act_line >= anc_line) count - 1 else 0;
    ed.setCursors(out, 0, focus_idx) catch return;
    ed.col_sel = .{
        .anchor_line = anc_line,
        .anchor_px = st.anchor_px,
        .active_line = act_line,
        .active_px = st.active_px,
    };
}

/// VS Code Ctrl+Alt+Shift+Arrow column box step.
pub fn columnSelectStep(a: *App, dir: ColumnDir) void {
    const buf = a.workspace.buffer;
    const ed = a.workspace.editor;
    const max_line = buf.lineCount() -| 1;
    var st: editor_mod.ColumnBoxState = ed.col_sel orelse blk: {
        const foc = ed.focusCursor();
        const alc = buf.byteToLineCol(foc.anchor);
        const clc = buf.byteToLineCol(foc.cursor);
        break :blk .{
            .anchor_line = alc.line,
            .anchor_px = lineByteToX(a, alc.line, alc.col),
            .active_line = clc.line,
            .active_px = lineByteToX(a, clc.line, clc.col),
        };
    };
    const prev_st = st;
    const adv = fallbackAdvance(a);
    switch (dir) {
        .up => {
            if (st.active_line > 0) st.active_line -= 1;
        },
        .down => {
            if (st.active_line < max_line) st.active_line += 1;
        },
        .left => {
            const cur_col = xToLineByte(a, st.active_line, st.active_px);
            var line_buf: [8192]u8 = undefined;
            var heap: ?[]u8 = null;
            defer if (heap) |h| buf.allocator.free(h);
            const content = buf.lineContentBig(st.active_line, &line_buf, &heap);
            const end_x = lineByteToX(a, st.active_line, content.len);
            if (st.active_px > end_x + adv * 0.5) {
                st.active_px = @max(0.0, st.active_px - adv);
            } else if (cur_col > 0) {
                const prev_col = snapUtf8Boundary(content, cur_col - 1);
                st.active_px = lineByteToX(a, st.active_line, prev_col);
            }
        },
        .right => {
            const cur_col = xToLineByte(a, st.active_line, st.active_px);
            var line_buf: [8192]u8 = undefined;
            var heap: ?[]u8 = null;
            defer if (heap) |h| buf.allocator.free(h);
            const content = buf.lineContentBig(st.active_line, &line_buf, &heap);
            if (cur_col < content.len) {
                const clen = std.unicode.utf8ByteSequenceLength(content[cur_col]) catch 1;
                const next_col = @min(content.len, cur_col + clen);
                st.active_px = lineByteToX(a, st.active_line, next_col);
            } else {
                const l0 = @min(st.anchor_line, st.active_line);
                const l1 = @max(st.anchor_line, st.active_line);
                var box_max_x = lineByteToX(a, st.active_line, content.len);
                var ln = l0;
                while (ln <= l1) : (ln += 1) {
                    var lb2: [8192]u8 = undefined;
                    var hp2: ?[]u8 = null;
                    defer if (hp2) |h| buf.allocator.free(h);
                    const c2 = buf.lineContentBig(ln, &lb2, &hp2);
                    box_max_x = @max(box_max_x, lineByteToX(a, ln, c2.len));
                }
                if (st.active_px + 0.5 < box_max_x) {
                    st.active_px = @min(box_max_x, st.active_px + adv);
                }
            }
        },
    }
    const changed = st.active_line != prev_st.active_line or @abs(st.active_px - prev_st.active_px) > 0.001;
    if (changed) ed.pushCursorHistory();
    applyColumnBox(a, st);
}

pub fn qpcFreqCached(a: *App) u64 {
    if (a.qpc_freq == 0) a.qpc_freq = qpcFreq();
    return a.qpc_freq;
}

pub const qpcNow = platform.queryCounter;
pub const qpcFreq = platform.queryFrequency;

test "pane splitter geometry exposes an adjustable split ratio" {
    const t = std.testing;
    var a: App = .{};
    a.window.client_w = 1000;
    a.window.client_h = 600;
    a.window.show_status_bar = false;
    const alloc = t.allocator;
    a.allocator = alloc;
    try a.layout.panes.append(alloc, .{ .editor_idx = 0 });
    try a.layout.panes.append(alloc, .{ .editor_idx = 1 });
    defer a.layout.panes.deinit(alloc);

    // The divider position must remain part of layout state so mouse dragging
    // can change geometry without changing the editor or buffer model.
    if (@hasField(@TypeOf(a.layout), "split_ratio_x")) {
        setSplitterPosition(&a, .vertical, 250);
        const left = paneRect(&a, 0);
        const right = paneRect(&a, 1);
        try t.expectApproxEqAbs(@as(f32, 250), left.w, 0.01);
        try t.expectApproxEqAbs(@as(f32, 250), right.x, 0.01);
        try t.expectApproxEqAbs(@as(f32, 750), right.w, 0.01);
        try t.expectEqual(SplitterAxis.vertical, splitterAt(&a, 250, 100).?);

        a.layout.two_vertical = true;
        setSplitterPosition(&a, .horizontal, 200);
        const top = paneRect(&a, 0);
        const bottom = paneRect(&a, 1);
        try t.expectApproxEqAbs(@as(f32, 200), top.h, 0.01);
        try t.expectApproxEqAbs(@as(f32, 200), bottom.y, 0.01);
        try t.expectEqual(SplitterAxis.horizontal, splitterAt(&a, 100, 200).?);
    } else {
        return error.MissingAdjustableSplitterState;
    }
}

test "viewport lineContentBig frees use buffer allocator and xToLineByteFrom handles >8KB lines" {
    const t = std.testing;
    const Buffer = @import("buffer.zig").Buffer;
    const Editor = editor_mod.Editor;

    var buf_gpa: std.heap.SafeAllocator = .init(std.heap.page_allocator, .{});
    defer std.debug.assert(buf_gpa.deinit() == 0);
    const buf_alloc = buf_gpa.allocator();

    const long_line = try t.allocator.alloc(u8, 9000);
    defer t.allocator.free(long_line);
    @memset(long_line, 'a');

    var buffer = try Buffer.init(buf_alloc, long_line);
    defer buffer.deinit();
    var editor = Editor.init(t.allocator, &buffer);
    defer editor.deinit();

    var app_local: App = .{};
    app_local.allocator = t.allocator;
    const a: *App = &app_local;
    defer {
        if (a.layout.wrap_first_row.len > 0) {
            std.heap.page_allocator.free(a.layout.wrap_first_row);
            a.layout.wrap_first_row = &.{};
        }
        a.workspace.slots.deinit(t.allocator);
        a.layout.panes.deinit(t.allocator);
        a.deferred.deinit(t.allocator);
    }
    try a.workspace.slots.append(t.allocator, .{ .buffer = &buffer, .editor = &editor });
    try a.layout.panes.append(t.allocator, .{ .editor_idx = 0 });
    a.workspace.active = 0;
    a.workspace.buffer = &buffer;
    a.workspace.editor = &editor;
    a.renderer.line_height = 20.0;
    a.viewport.char_advance = 8.0;
    a.window.client_w = 400;
    a.window.client_h = 400;

    // Exercise every lineContentBig path in viewport.zig with distinct buf_alloc vs a.allocator.
    const px = lineByteToX(a, 0, 8500);
    try t.expectApproxEqAbs(@as(f32, 8500.0 * 8.0), px, 0.01);
    try t.expectEqual(@as(usize, 8500), xToLineByteFrom(a, 0, 0, px));

    // Verify UTF-16 destination sizing (+1 for null terminator) fits all 8192 ASCII chars.
    var w16_exact: [8192]u16 = undefined;
    var w16_plus1: [8193]u16 = undefined;
    try t.expectEqual(@as(usize, 8191), render.toUtf16(long_line[0..8192], &w16_exact));
    try t.expectEqual(@as(usize, 8192), render.toUtf16(long_line[0..8192], &w16_plus1));

    a.layout.line_wrap = true;
    try t.expect(totalVisualRows(a) >= 1);
    _ = cursorAbsRow(a, .{ .line = 0, .col = 8500 });
    _ = wrapSegOf(a, 0, 8500);
    columnSelectStep(a, .right);
    columnSelectStep(a, .left);
}
