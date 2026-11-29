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
const SmallBuf = @import("small_buf.zig").SmallBuf;
const num = @import("num.zig");

pub const PaneRect = struct { x: f32, y: f32, w: f32, h: f32 };
pub const Rect = PaneRect;

pub const max_frame_dt_sec: f64 = 1.0 / 60.0;
pub const quick_frame_dt_sec: f64 = 1.0 / 300.0;

pub fn advanceFrameClock(a: *App) void {
    const now = qpcNow();
    const freq = qpcFreqCached(a);
    if (a.window.frame_time_qpc == 0 or freq == 0) {
        a.window.frame_dt_sec = max_frame_dt_sec;
    } else if (now <= a.window.frame_time_qpc) {
        a.window.frame_dt_sec = 0.0;
    } else {
        const dt = @as(f64, @floatFromInt(now - a.window.frame_time_qpc)) / @as(f64, @floatFromInt(freq));
        a.window.frame_dt_sec = @min(dt, max_frame_dt_sec);
    }
    a.window.frame_time_qpc = now;
}

pub fn isAnimating(a: *const App) bool {
    const vp = &a.workspace.editor.viewport;
    return vp.scroll_anim_active or
        vp.scroll_x_anim_active or
        a.viewport.hold_scroll_dir != .none or
        a.viewport.sb_fade_active;
}

pub fn cursorScrollMarginRows(visible_rows: i32) i32 {
    return if (visible_rows < 12) 0 else @min(4, @divTrunc(visible_rows - 4, 2));
}

fn currentClockQpc(a: *const App) u64 {
    return if (a.window.frame_time_qpc != 0) a.window.frame_time_qpc else qpcNow();
}

fn leadTicks(a: *App) u64 {
    const dt = @min(@max(a.window.frame_dt_sec, 0.0), max_frame_dt_sec);
    if (dt <= 0.0 or !std.math.isFinite(dt)) return 0;
    const freq = qpcFreqCached(a);
    if (freq == 0) return 0;
    const ticks_f = @round(dt * @as(f64, @floatFromInt(freq)));
    if (ticks_f <= 0.0) return 0;
    return @intFromFloat(ticks_f);
}

fn stepLerpTween(
    a: *App,
    val: *f32,
    start: f32,
    target: f32,
    t0: u64,
    active: *bool,
) void {
    const now = currentClockQpc(a);
    const freq = qpcFreqCached(a);
    const elapsed: f32 = if (freq > 0)
        @as(f32, @floatFromInt(now -| t0)) / @as(f32, @floatFromInt(freq))
    else
        1.0;
    const t = @min(1.0, elapsed / 0.1); // focus: Tween_Animation duration = 0.1s
    if (t >= 1.0) {
        val.* = target;
        active.* = false;
    } else {
        const raw = start + (target - start) * t;
        const rnd = @round(raw);
        val.* = if (target >= start)
            @min(target, @max(start, rnd))
        else
            @max(target, @min(start, rnd));
    }
}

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

fn remainingHoldMs(now: u64, deadline: u64, freq: u64) u32 {
    if (deadline <= now or freq == 0) return 1;
    const rem_ticks: u128 = deadline - now;
    const freq128: u128 = freq;
    const ms: u128 = (rem_ticks * 1000 + freq128 - 1) / freq128;
    return @intCast(@min(@max(ms, 1), 1000));
}

fn syncFramePumpTimer(a: *App, now: u64, freq: u64, from_poll: bool) void {
    if (a.window.hwnd == null) return;
    const target = a.viewport.sb_hold_until;
    if (target == 0) return;
    // Throttle timer resets to at most once per 50ms during high-rate scroll/drag,
    // while re-arming with exact remaining ms whenever the timer fires early (or
    // within 20ms QPC/tick skew of the armed deadline) so fade-out never lags by
    // an extra ~1000ms timer period (P2-25).
    const throttle_ticks: u64 = freq / 20; // 50ms
    const skew_ticks: u64 = freq / 50; // 20ms
    const need_arm = !a.viewport.frame_pump_armed or
        a.viewport.frame_pump_deadline_qpc == 0 or
        (from_poll and (now +| skew_ticks) >= a.viewport.frame_pump_deadline_qpc) or
        (target > a.viewport.frame_pump_deadline_qpc and
            (target - a.viewport.frame_pump_deadline_qpc) >= throttle_ticks);
    if (!need_arm) return;
    const ms = remainingHoldMs(now, target, freq);
    platform.setTimer(.{ .handle = a.window.hwnd }, .frame_pump, ms);
    a.viewport.frame_pump_armed = true;
    a.viewport.frame_pump_deadline_qpc = target;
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
    if (!a.viewport.sb_fade_active and a.viewport.sb_hold_until != 0) {
        const now = qpcNow();
        if (now < a.viewport.sb_hold_until) {
            syncFramePumpTimer(a, now, qpcFreqCached(a), true);
        }
    }
    return a.viewport.sb_needs_repaint;
}

/// Any scroll activity (wheel, drag, PgUp/Dn, cursor follow) keeps the
/// scrollbar visible for scrollbar_fade_out_delay_seconds (focus
/// start_scrollbar_fade_out_animation).
pub fn noteScrollActivity(a: *App) void {
    const freq = qpcFreqCached(
        a,
    );
    const now = qpcNow();
    a.viewport.sb_hold_until = now +| freq;
    a.viewport.sb_fade_active = false;
    // The frame pump keeps the paints flowing while the tween runs, the
    // thumb is dragged, or the hold -> fade-out cycle walks (focus's
    // continuous frame loop does this implicitly; we schedule it ourselves).
    syncFramePumpTimer(a, now, freq, false);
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
    if (lh <= 0 or !std.math.isFinite(px) or px <= 0) return 0;
    var r = num.floorInt(usize, px / lh);
    // Guard IEEE-754 f32 division rounding so f32(r) * lh <= px < f32(r + 1) * lh
    // holds across exact row-boundary products (e.g. k=27, lh=27.569233 where
    // floor((k*lh)/lh) would otherwise drift to k-1).
    if (r > 0 and @as(f32, @floatFromInt(r)) * lh > px) r -= 1;
    if (r < (1 << 24) and @as(f32, @floatFromInt(r + 1)) * lh <= px) r += 1;
    return r;
}

/// Snap the pixel scroll to app.workspace.editor.viewport.scroll_line and stop any tween. Runs from
/// clampScroll(a, ), so every logic-driven scroll change (cursor follow, page
/// up/down, scrollbar drag, buffer/pane switch) cancels the wheel tween.
pub fn syncScrollPx(a: *App) void {
    a.workspace.editor.viewport.scroll_anim_active = false;
    a.workspace.editor.viewport.scroll_frame_qpc = 0;
    a.workspace.editor.viewport.scroll_px = @as(f32, @floatFromInt(a.workspace.editor.viewport.scroll_line)) * lineHeight(
        a,
    );
    a.workspace.editor.viewport.scroll_px_target = a.workspace.editor.viewport.scroll_px;
}

/// focus: start_animation(*scroll_y, top, new_target) — retarget the tween
/// from the currently applied position to the new target.
pub fn startScrollTween(a: *App, target_px: f32) void {
    const vp = &a.workspace.editor.viewport;
    const now = currentClockQpc(a);
    const lead = leadTicks(a);
    // Snapshot the frame's entry scroll position once per frame QPC so
    // consecutive retargets (key-repeat / multiple wheel events in one burst)
    // coalesce without advancing 2*frame_dt in a single frame.
    const origin_px: f32 = if (a.window.frame_time_qpc != 0) blk: {
        if (vp.scroll_frame_qpc != now) {
            vp.scroll_frame_start_px = vp.scroll_px;
            vp.scroll_frame_qpc = now;
        }
        break :blk vp.scroll_frame_start_px;
    } else blk: {
        if (vp.scroll_anim_active and lead == 0) _ = updateScrollTween(a);
        break :blk vp.scroll_px;
    };
    const target = @min(@max(target_px, 0.0), maxScrollPx(a));
    if (!a.window.smooth_scrolling or target == origin_px) {
        vp.scroll_anim_active = false;
        vp.scroll_px = target;
        vp.scroll_px_target = target;
        vp.scroll_anim_start = target;
        vp.scroll_frame_start_px = target;
        vp.scroll_line = rowFromPx(a, target);
        noteScrollActivity(a);
        return;
    }
    if (vp.scroll_anim_active and target == vp.scroll_px_target) {
        _ = updateScrollTween(a);
        noteScrollActivity(a);
        return;
    }
    vp.scroll_anim_start = origin_px;
    vp.scroll_px_target = target;
    vp.scroll_anim_t0 = now -| lead;
    vp.scroll_anim_active = true;
    _ = updateScrollTween(a);
    noteScrollActivity(a);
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
    const vp = &a.workspace.editor.viewport;
    if (!vp.scroll_anim_active) return false;
    // Whole-pixel application: the scroll fast path reuses the last frame
    // via an integer-pixel BitBlt shift; fractional interpolation would
    // force a full pane recompose on every tween frame. Clamp monotonically
    // inside [start, target] so fractional row heights never kick backwards
    // at t≈0 or overshoot past target just before landing.
    stepLerpTween(a, &vp.scroll_px, vp.scroll_anim_start, vp.scroll_px_target, vp.scroll_anim_t0, &vp.scroll_anim_active);
    // Derive the row from the px that is ACTUALLY applied — the landing frame
    // included. Deriving it from the rounded intermediate value and only then
    // snapping px to the target left the pair one row apart whenever the target
    // is a row boundary: @round(rows*lineHeight) drops below the f32 product,
    // floor(rounded/lh) says rows-1, while the applied px sits exactly ON the
    // rows boundary (yoff == 0, no partial row peeking in).
    vp.scroll_line = rowFromPx(a, vp.scroll_px);
    return vp.scroll_anim_active;
}

/// Start a 0.1s .lerp horizontal scroll tween toward `target_x` (with frame-0
/// lead-in offset, or immediate snap when `!a.window.smooth_scrolling`).
pub fn startScrollXTween(a: *App, target_x: f32) void {
    const vp = &a.workspace.editor.viewport;
    const now = currentClockQpc(a);
    const lead = leadTicks(a);
    const origin_x: f32 = if (a.window.frame_time_qpc != 0) blk: {
        if (vp.scroll_x_frame_qpc != now) {
            vp.scroll_x_frame_start = vp.scroll_x;
            vp.scroll_x_frame_qpc = now;
        }
        break :blk vp.scroll_x_frame_start;
    } else blk: {
        if (vp.scroll_x_anim_active and lead == 0) _ = updateScrollXTween(a);
        break :blk vp.scroll_x;
    };
    const target: f32 = if (a.layout.line_wrap or !std.math.isFinite(target_x)) 0.0 else @max(target_x, 0.0);
    if (!a.window.smooth_scrolling or target == origin_x) {
        vp.scroll_x_anim_active = false;
        vp.scroll_x = target;
        vp.scroll_x_target = target;
        vp.scroll_x_anim_start = target;
        vp.scroll_x_frame_start = target;
        return;
    }
    if (vp.scroll_x_anim_active and target == vp.scroll_x_target) {
        _ = updateScrollXTween(a);
        return;
    }
    vp.scroll_x_anim_start = origin_x;
    vp.scroll_x_target = target;
    vp.scroll_x_anim_t0 = now -| lead;
    vp.scroll_x_anim_active = true;
    _ = updateScrollXTween(a);
}

/// Advance the horizontal scroll tween; returns true if `scroll_x` changed.
pub fn updateScrollXTween(a: *App) bool {
    const vp = &a.workspace.editor.viewport;
    if (!vp.scroll_x_anim_active) return false;
    const prev_x = vp.scroll_x;
    stepLerpTween(a, &vp.scroll_x, vp.scroll_x_anim_start, vp.scroll_x_target, vp.scroll_x_anim_t0, &vp.scroll_x_anim_active);
    return vp.scroll_x != prev_x;
}

/// Start or continue keyboard hold smooth scroll. Only anchors t0/start_px/start_x
/// on initial start or when `dir`/`fast` changes so OS key repeats never reset speed.
pub fn startHoldSmoothScroll(a: *App, dir: app_mod.SmoothScrollDir, fast: bool, key: u32) void {
    if (dir == .none) {
        stopHoldSmoothScroll(a);
        return;
    }
    const vp = &a.workspace.editor.viewport;
    if (a.viewport.hold_scroll_dir != dir or a.viewport.hold_scroll_fast != fast) {
        switch (dir) {
            .up, .down, .page_up, .page_down => {
                if (vp.scroll_anim_active) _ = updateScrollTween(a);
                vp.scroll_anim_active = false;
                vp.scroll_frame_qpc = 0;
                vp.scroll_px_target = vp.scroll_px;
                vp.scroll_anim_start = vp.scroll_px;
            },
            .left, .right => {
                if (vp.scroll_x_anim_active) _ = updateScrollXTween(a);
                vp.scroll_x_anim_active = false;
                vp.scroll_x_frame_qpc = 0;
                vp.scroll_x_target = vp.scroll_x;
                vp.scroll_x_anim_start = vp.scroll_x;
            },
            .none => unreachable,
        }
        a.viewport.hold_scroll_dir = dir;
        a.viewport.hold_scroll_fast = fast;
        a.viewport.hold_scroll_key = key;
        a.viewport.hold_scroll_mods = a.input.mods;
        a.viewport.hold_scroll_suppress_key = 0;
        a.viewport.hold_scroll_t0 = currentClockQpc(a) -| leadTicks(a);
        a.viewport.hold_scroll_start_px = vp.scroll_px;
        a.viewport.hold_scroll_start_x = vp.scroll_x;
    } else {
        a.viewport.hold_scroll_key = key;
        a.viewport.hold_scroll_mods = a.input.mods;
        a.viewport.hold_scroll_suppress_key = 0;
    }
}

pub fn stopHoldSmoothScroll(a: *App) void {
    a.viewport.hold_scroll_dir = .none;
    a.viewport.hold_scroll_fast = false;
    a.viewport.hold_scroll_key = 0;
    a.viewport.hold_scroll_mods = .{};
}

/// Advance continuous hold-scroll (`60 * line_height` vertical, `60 * char_advance`
/// horizontal, `2x` when fast). Returns true if `scroll_px` or `scroll_x` changed.
pub fn updateHoldSmoothScroll(a: *App) bool {
    const dir = a.viewport.hold_scroll_dir;
    if (dir == .none) return false;
    const freq = qpcFreqCached(a);
    if (freq == 0) return false;
    const now = currentClockQpc(a);
    const elapsed: f64 = @as(f64, @floatFromInt(now -| a.viewport.hold_scroll_t0)) / @as(f64, @floatFromInt(freq));
    if (elapsed <= 0.0) return false;

    const vp = &a.workspace.editor.viewport;
    const fast_mult: f64 = if (a.viewport.hold_scroll_fast or dir == .page_up or dir == .page_down) 2.0 else 1.0;

    switch (dir) {
        .up, .down, .page_up, .page_down => {
            const lh: f64 = @floatCast(lineHeight(a));
            const speed = 60.0 * lh * fast_mult;
            const delta = elapsed * speed;
            const start_px: f64 = @floatCast(a.viewport.hold_scroll_start_px);
            const raw64 = if (dir == .up or dir == .page_up) @max(0.0, start_px - delta) else start_px + delta;
            const clamped = @min(@max(@round(@as(f32, @floatCast(raw64))), 0.0), maxScrollPx(a));
            const changed = clamped != vp.scroll_px or vp.scroll_anim_active;
            vp.scroll_anim_active = false;
            vp.scroll_frame_qpc = 0;
            vp.scroll_px = clamped;
            vp.scroll_px_target = clamped;
            vp.scroll_anim_start = clamped;
            vp.scroll_line = rowFromPx(a, clamped);
            if (changed) noteScrollActivity(a);
            return changed;
        },
        .left, .right => {
            if (a.layout.line_wrap) {
                const changed = vp.scroll_x != 0.0 or vp.scroll_x_anim_active;
                vp.scroll_x_anim_active = false;
                vp.scroll_x_frame_qpc = 0;
                vp.scroll_x = 0.0;
                vp.scroll_x_target = 0.0;
                vp.scroll_x_anim_start = 0.0;
                return changed;
            }
            const adv: f64 = @floatCast(fallbackAdvance(a));
            const speed = 60.0 * adv * fast_mult;
            const delta = elapsed * speed;
            const start_x: f64 = @floatCast(a.viewport.hold_scroll_start_x);
            const raw64 = if (dir == .left) @max(0.0, start_x - delta) else start_x + delta;
            const clamped = @max(@round(@as(f32, @floatCast(raw64))), 0.0);
            const changed = clamped != vp.scroll_x or vp.scroll_x_anim_active;
            vp.scroll_x_anim_active = false;
            vp.scroll_x_frame_qpc = 0;
            vp.scroll_x = clamped;
            vp.scroll_x_target = clamped;
            vp.scroll_x_anim_start = clamped;
            return changed;
        },
        .none => return false,
    }
}

/// Sub-row draw offset for the ACTIVE pane (rows sit at base + R*lh - px,
/// so the offset is always derived from the applied px, tweening or not —
/// the high-res wheel snap path also leaves px on a fractional position).
pub fn activePaneYOff(a: *App) f32 {
    const lh = lineHeight(
        a,
    );
    if (lh <= 0) return 0.0;
    const px = a.workspace.editor.viewport.scroll_px;
    if (!std.math.isFinite(px) or px <= 0.0) return 0.0;
    const r = rowFromPx(a, px);
    const frac = px - @as(f32, @floatFromInt(r)) * lh;
    return if (frac <= 0.0) 0.0 else -(frac);
}

/// Thumb geometry shared by drawing, grabbing and dragging (focus
/// draw_scrollbar: h = floor(area.h * area.h/content_h), floor position over
/// the leftover zone, then shrink 1px each side, min 5px).
pub fn sbThumbGeom(a: *App, track_y: f32, track_h: f32, scroll_px: f32) struct { ty: f32, th: f32, h0: f32, travel: f32 } {
    // VISUAL rows: the logical-line count made the thumb ~4x too short in
    // wrap mode and mis-mapped every drag (rectification re-review §六
    // scrollbar geometry).
    const content_h = @as(f32, @floatFromInt(totalVisualRows(a))) * lineHeight(a);
    const h0 = @max(5.0, @floor(track_h * (track_h / content_h)));
    const travel = @max(0.0, track_h - h0);
    const max_px = maxScrollPx(a);
    const ratio = if (max_px <= 0.0) 0.0 else @min(@max(scroll_px / max_px, 0.0), 1.0);
    const ty = @floor(track_y + ratio * travel);
    return .{ .ty = ty, .th = @max(5.0, h0 - 2.0), .h0 = h0, .travel = travel };
}

/// Map an absolute client-space pointer Y on the active scrollbar track to a
/// clamped whole-pixel vertical scroll offset.
pub fn scrollTargetPxFromTrackY(a: *App, y: i32) ?f32 {
    const r = paneRect(a, a.layout.active_pane);
    const max_px = maxScrollPx(a);
    if (max_px <= 0.0 or r.h <= 0.0) return null;
    const content_h = @as(f32, @floatFromInt(totalVisualRows(a))) * lineHeight(a);
    if (content_h <= r.h) return null;
    const fy = @as(f32, @floatFromInt(y));
    const sc = sbThumbGeom(a, r.y, r.h, a.workspace.editor.viewport.scroll_px);
    const thumb_top = if (a.viewport.sb_grab_off) |off| fy - off else fy - sc.h0 / 2.0;
    const frac = if (sc.travel > 0.0) @min(@max((thumb_top - r.y) / sc.travel, 0.0), 1.0) else 0.0;
    return @min(@max(@round(frac * max_px), 0.0), max_px);
}

/// Apply a pixel scroll offset directly without row quantization or tweening,
/// keeping integer pixel alignment for the shiftFrame fast path.
pub fn setScrollPxDirect(a: *App, target_px: f32) bool {
    const clamped = @min(@max(@round(target_px), 0.0), maxScrollPx(a));
    const vp = &a.workspace.editor.viewport;
    const changed = (clamped != vp.scroll_px) or vp.scroll_anim_active;
    vp.scroll_anim_active = false;
    vp.scroll_frame_qpc = 0;
    vp.scroll_px = clamped;
    vp.scroll_px_target = clamped;
    vp.scroll_line = rowFromPx(a, clamped);
    noteScrollActivity(a);
    return changed;
}

/// Focus: while dragging the thumb follows the mouse pixel-for-pixel
/// (scrollbar_grab_point keeps the grab offset). All positions are ABSOLUTE
/// client-space y, matching sbThumbGeom (which bakes the track origin in).
pub fn scrollFromTrackY(a: *App, y: i32) bool {
    const target = scrollTargetPxFromTrackY(a, y) orelse {
        noteScrollActivity(a);
        return false;
    };
    return setScrollPxDirect(a, target);
}

/// Clicking the track outside the thumb smoothly tweens to the clicked ratio.
pub fn scrollTrackClick(a: *App, y: i32) void {
    const target = scrollTargetPxFromTrackY(a, y) orelse {
        noteScrollActivity(a);
        return;
    };
    startScrollTween(a, target);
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
    return @max(1.0, @round(2.0 * a.renderer.dpi_scale));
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
    var i: usize = 0;
    while (i < n) : (i += 1) {
        const r = paneRect(a, i);
        if (x >= r.x and x < r.x + r.w and y >= r.y and y < r.y + r.h) return i;
    }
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

/// Client-space rect the build panel occupies: the bottom strip above the
/// status bar (shared single source for paint/chrome.zig and widgets/build_panel.zig).
pub fn buildPanelRect(a: *App) Rect {
    const h = buildPanelHeight(a);
    const status_h = statusBarHeight(a);
    const client_h: f32 = @floatFromInt(a.window.client_h);
    return .{
        .x = 0,
        .y = client_h - status_h - h,
        .w = @floatFromInt(a.window.client_w),
        .h = h,
    };
}

pub fn visibleRows(a: *App) usize {
    const h = if (a.layout.draw_h > 0.0) a.layout.draw_h else paneRect(a, a.layout.active_pane).h;
    // Rows start at padTop inside the pane, so only the height below it fits
    // whole rows. Counting the full h overestimates by one: at max scroll
    // the last line's bottom overflows the pane and gets clipped, leaving
    // the second-to-last line as the bottom-most fully visible row.
    return num.clampIntMin(usize, (h - padTop(a)) / lineHeight(
        a,
    ), 1);
}

fn measureWrapChar(a: *App, slice: []const u8) f32 {
    if (hasMeasurer(a)) {
        if (slice.len == 1 and slice[0] >= 0x20 and slice[0] < 0x7F) {
            const u16_ch = [_]u16{slice[0]};
            return a.renderer.measureUtf16(&u16_ch, 1);
        }
        return a.renderer.measureText(slice);
    }
    const expected_len: usize = if (slice.len > 0) (std.unicode.utf8ByteSequenceLength(slice[0]) catch 0) else 0;
    const cp: u21 = if (expected_len > 0 and expected_len == slice.len)
        (std.unicode.utf8Decode(slice) catch 0xFFFD)
    else
        0xFFFD;
    return fallbackCodepointWidth(fallbackAdvance(a), cp);
}

/// Count visual wrap segments for one line without allocating or capping at 256.
pub fn wrapSegmentCount(a: *App, content: []const u8, text_w: f32) usize {
    if (text_w <= 1.0) return 1;
    var n: usize = 1;
    var seg_start: usize = 0;
    var pos: usize = 0;
    var x: f32 = 0;
    while (pos < content.len) {
        const clen: usize = std.unicode.utf8ByteSequenceLength(content[pos]) catch 1;
        const end = @min(content.len, pos + clen);
        const char_w = measureWrapChar(a, content[pos..end]);
        if (x + char_w > text_w and pos > seg_start) {
            seg_start = pos;
            n += 1;
            x = 0;
        }
        x += char_w;
        pos = end;
    }
    return n;
}

/// Split one line's content into wrap-segment START offsets (byte offsets
/// within the line, snapped to UTF-8 char boundaries). Segments break by
/// MEASURED WIDTH: a character that would push past `text_w` starts the next
/// row. The previous char-count segmentation (cpr bytes, cpr calibrated on
/// ASCII digits) wrapped CJK text at ~half the editor width — a CJK glyph is
/// 3 bytes but ~1.7 ASCII columns wide (user report: 折行在编辑器中央、撑不满).
pub fn wrapSegments(a: *App, content: []const u8, text_w: f32, starts: []usize) usize {
    if (starts.len == 0) return 0;
    if (text_w <= 1.0) {
        // Callers read starts[0] unconditionally out of undefined arrays —
        // the early return used to hand them garbage (re-review #17).
        starts[0] = 0;
        return 1;
    }
    starts[0] = 0;
    var n: usize = 1;
    var pos: usize = 0;
    var x: f32 = 0;
    while (pos < content.len) {
        const clen: usize = std.unicode.utf8ByteSequenceLength(content[pos]) catch 1;
        const end = @min(content.len, pos + clen);
        const char_w = measureWrapChar(a, content[pos..end]);
        if (x + char_w > text_w and pos > starts[n - 1]) {
            if (n >= starts.len) break;
            starts[n] = pos;
            n += 1;
            x = 0;
        }
        x += char_w;
        pos = end;
    }
    return n;
}

/// Dynamic wrap segmentation backed by `SmallBuf(usize, 256)`: zero heap
/// allocations up to 256 segments, seamlessly promotes to heap past 256 so
/// ultra-long wrapped lines are never truncated (P2-26). Always returns a
/// slice of length >= 1 valid until `out` is reused or deinitialized.
pub fn wrapSegmentsInto(a: *App, content: []const u8, text_w: f32, out: *SmallBuf(usize, 256)) []const usize {
    if (text_w <= 1.0) {
        out.stack[0] = 0;
        return out.stack[0..1];
    }
    out.stack[0] = 0;
    var n: usize = 1;
    var pos: usize = 0;
    var x: f32 = 0;
    var overflowed = false;
    while (pos < content.len) {
        const clen: usize = std.unicode.utf8ByteSequenceLength(content[pos]) catch 1;
        const end = @min(content.len, pos + clen);
        const char_w = measureWrapChar(a, content[pos..end]);
        if (x + char_w > text_w and pos > out.stack[n - 1]) {
            if (n >= out.stack.len) {
                overflowed = true;
                break;
            }
            out.stack[n] = pos;
            n += 1;
            x = 0;
        }
        x += char_w;
        pos = end;
    }
    if (!overflowed) return out.stack[0..n];

    // Count exact remaining segments from the overflow position, allocate once,
    // copy the 256 prefix starts, and finish populating dynamically.
    var extra: usize = 0;
    var cpos = pos;
    var cx = x;
    var cstart = out.stack[n - 1];
    while (cpos < content.len) {
        const clen: usize = std.unicode.utf8ByteSequenceLength(content[cpos]) catch 1;
        const end = @min(content.len, cpos + clen);
        const char_w = measureWrapChar(a, content[cpos..end]);
        if (cx + char_w > text_w and cpos > cstart) {
            cstart = cpos;
            extra += 1;
            cx = 0;
        }
        cx += char_w;
        cpos = end;
    }
    const total = n + extra;
    const dst = out.ensure(a.allocator, total) catch return out.stack[0..n];
    @memcpy(dst[0..n], out.stack[0..n]);
    var m = n;
    var rpos = pos;
    var rx = x;
    while (rpos < content.len) {
        const clen: usize = std.unicode.utf8ByteSequenceLength(content[rpos]) catch 1;
        const end = @min(content.len, rpos + clen);
        const char_w = measureWrapChar(a, content[rpos..end]);
        if (rx + char_w > text_w and rpos > dst[m - 1]) {
            if (m >= dst.len) break;
            dst[m] = rpos;
            m += 1;
            rx = 0;
        }
        rx += char_w;
        rpos = end;
    }
    return dst[0..m];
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

/// Release the primary and secondary per-pane wrap tables (shutdown & tests).
pub fn freeWrapTables(a: *App) void {
    if (a.layout.wrap_first_row.len > 0) {
        std.heap.page_allocator.free(a.layout.wrap_first_row);
        a.layout.wrap_first_row = &.{};
    }
    a.layout.wrap_key = 0;
    a.layout.wrap_total = 0;
    for (&a.layout.wrap_cache) |*slot| {
        if (slot.first_row.len > 0) {
            std.heap.page_allocator.free(slot.first_row);
        }
        slot.* = .{};
    }
}

/// Build/reuse the wrap row table; returns the total visual row count.
pub fn ensureWrapTable(a: *App) usize {
    const lines = a.workspace.buffer.lineCount();
    const key = wrapTableKey(a);
    if (a.layout.wrap_key == key and a.layout.wrap_first_row.len >= lines) return a.layout.wrap_total;

    // Secondary per-pane cache (P2-27): swap a warm matching table into the
    // primary slot in O(1) so 2-4 split panes avoid per-frame O(N_lines) rebuilds.
    for (&a.layout.wrap_cache) |*slot| {
        if (slot.key == key and slot.first_row.len >= lines) {
            const prev: app_mod.WrapCacheSlot = .{
                .first_row = a.layout.wrap_first_row,
                .key = a.layout.wrap_key,
                .total = a.layout.wrap_total,
            };
            a.layout.wrap_first_row = slot.first_row;
            a.layout.wrap_key = slot.key;
            a.layout.wrap_total = slot.total;
            slot.* = prev;
            return a.layout.wrap_total;
        }
    }

    // True miss: rotate the previous warm primary table into wrap_cache[0] and
    // recycle the oldest evicted slot's backing slice for the new build.
    if (a.layout.wrap_first_row.len > 0 and a.layout.wrap_key != 0) {
        const evicted = a.layout.wrap_cache[a.layout.wrap_cache.len - 1];
        var ci: usize = a.layout.wrap_cache.len - 1;
        while (ci > 0) : (ci -= 1) {
            a.layout.wrap_cache[ci] = a.layout.wrap_cache[ci - 1];
        }
        a.layout.wrap_cache[0] = .{
            .first_row = a.layout.wrap_first_row,
            .key = a.layout.wrap_key,
            .total = a.layout.wrap_total,
        };
        a.layout.wrap_first_row = evicted.first_row;
        a.layout.wrap_key = 0;
        a.layout.wrap_total = 0;
    }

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
    var lb: SmallBuf(u8, 8192) = .{};
    defer lb.deinit();
    var line: usize = 0;
    while (line < lines) : (line += 1) {
        a.layout.wrap_first_row[line] = total;
        const content = a.workspace.buffer.lineContentInto(line, &lb);
        total += wrapSegmentCount(a, content, text_w);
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
    var lb: SmallBuf(u8, 8192) = .{};
    defer lb.deinit();
    const content = a.workspace.buffer.lineContentInto(lc.line, &lb);
    const text_w = wrapTextWidth(a);
    var seg_buf: SmallBuf(usize, 256) = .{};
    defer seg_buf.deinit();
    const starts = wrapSegmentsInto(a, content, text_w, &seg_buf);
    var k: usize = 0;
    while (k + 1 < starts.len and starts[k + 1] <= lc.col) k += 1;
    return base + k;
}

/// The wrap segment containing `col` of `line`, plus per-segment facts.
const WrapSeg = struct { start: usize, seg: usize, nsegs: usize, seg_len: usize };

fn wrapSegOf(a: *App, line: usize, col: usize) WrapSeg {
    const text_w = wrapTextWidth(a);
    var lb: SmallBuf(u8, 8192) = .{};
    defer lb.deinit();
    const content = a.workspace.buffer.lineContentInto(line, &lb);
    var seg_buf: SmallBuf(usize, 256) = .{};
    defer seg_buf.deinit();
    const starts = wrapSegmentsInto(a, content, text_w, &seg_buf);
    var k: usize = 0;
    while (k + 1 < starts.len and starts[k + 1] <= col) k += 1;
    const seg_end = if (k + 1 < starts.len) starts[k + 1] else content.len;
    return .{ .start = starts[k], .seg = k, .nsegs = starts.len, .seg_len = seg_end - starts[k] };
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
                const next = wrapSegOf(a, lc.line, cur.start + cur.seg_len);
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
    const rows = visibleRows(a);
    const lh = lineHeight(a);
    const vp = &a.workspace.editor.viewport;
    // Wrap: the scroll position is an ABSOLUTE VISUAL ROW and the caret's
    // row is its absolute visual row (first_row[line] + segment). Evaluate
    // visibility against the effective pixel viewport (the tween target while
    // scrolling, otherwise the applied pixel offset) so sub-row wheel/scrollbar
    // offsets and rapid arrow repeats stay smooth without snapping backwards.
    const cur_row = if (a.layout.line_wrap) cursorAbsRow(a, lc) else lc.line;
    if (lh > 0) {
        const lh64: f64 = @floatCast(lh);
        const rows_i32: i32 = @intCast(@min(rows, @as(usize, std.math.maxInt(i32))));
        const margin: usize = @intCast(cursorScrollMarginRows(rows_i32));
        const margin_px: f64 = @as(f64, @floatFromInt(margin)) * lh64;
        const view_top: f64 = @floatCast(if (vp.scroll_anim_active) vp.scroll_px_target else vp.scroll_px);
        const row_top: f64 = @as(f64, @floatFromInt(cur_row)) * lh64;
        const row_bot: f64 = @as(f64, @floatFromInt(cur_row + 1)) * lh64;
        const view_bot: f64 = view_top + @as(f64, @floatFromInt(rows)) * lh64;
        const eps: f64 = @max(1e-3, @abs(view_top) * 2e-7);

        var target_row_opt: ?usize = null;
        if (row_top + eps < view_top + margin_px) {
            target_row_opt = cur_row -| margin;
        } else if (row_bot > (view_bot - margin_px) + eps) {
            target_row_opt = cur_row -| (rows - 1 -| margin);
        }
        if (target_row_opt) |target_row| {
            const clamped_target = @min(@max(@as(f32, @floatFromInt(target_row)) * lh, 0.0), maxScrollPx(a));
            const eff_top: f32 = if (vp.scroll_anim_active) vp.scroll_px_target else vp.scroll_px;
            if (clamped_target != eff_top) {
                if (a.window.disable_edge_chase and @abs(clamped_target - eff_top) < 2.0 * lh) {
                    vp.scroll_anim_active = false;
                    vp.scroll_frame_qpc = 0;
                    vp.scroll_px = clamped_target;
                    vp.scroll_px_target = clamped_target;
                    vp.scroll_anim_start = clamped_target;
                    vp.scroll_line = rowFromPx(a, clamped_target);
                    noteScrollActivity(a);
                } else {
                    startScrollTween(a, clamped_target);
                }
            }
        }
    }
    if (a.layout.line_wrap) {
        // Horizontal follow skipped: wrap never scrolls horizontally (each
        // row is already the wrapped width). The wrap-unaware line prefix
        // here used to explode scroll_x and shove every row left over the
        // line numbers (user report: 滚屏导致编辑器内容与行号重叠显示).
        vp.scroll_x = 0;
        vp.scroll_x_target = 0;
        vp.scroll_x_anim_start = 0;
        vp.scroll_x_anim_active = false;
        vp.scroll_x_frame_qpc = 0;
        return;
    }

    // horizontal follow: keep the caret column inside the viewport with a 5-char margin
    const cursor_px = lineByteToX(a, lc.line, lc.col);
    const pane_w = paneRect(a, a.layout.active_pane).w;
    const view_w = pane_w - gutterWidth(a) - padLeft(a);
    if (view_w > 0) {
        const adv = fallbackAdvance(a);
        const margin_x: f32 = if (view_w > adv * 10.0 + cursorWidth(a)) adv * 5.0 else 0.0;
        const right_margin: f32 = if (margin_x > 0.0) margin_x else @min(view_w * 0.25, 20.0 * a.renderer.dpi_scale);
        const eff_x: f32 = if (vp.scroll_x_anim_active) vp.scroll_x_target else vp.scroll_x;
        var target_x: ?f32 = null;
        if (cursor_px < eff_x + margin_x) {
            target_x = @max(0.0, cursor_px - margin_x);
        } else if (cursor_px > eff_x + view_w - right_margin) {
            target_x = @max(0.0, cursor_px + right_margin - view_w);
        }
        if (target_x) |tx| {
            if (tx != eff_x) {
                if (a.window.disable_edge_chase and @abs(tx - eff_x) < 2.0 * adv) {
                    vp.scroll_x_anim_active = false;
                    vp.scroll_x_frame_qpc = 0;
                    vp.scroll_x = tx;
                    vp.scroll_x_target = tx;
                    vp.scroll_x_anim_start = tx;
                } else {
                    startScrollXTween(a, tx);
                }
            }
        }
    }
}

/// Clamp pixel scroll (and any active tween) to [0, maxScrollPx] without
/// cancelling smooth animations or snapping sub-row pixel offsets back to
/// scroll_line * lineHeight. Used by afterEdit / drag / find so holding
/// Down/Up or moving from a wheel-scrolled sub-row offset never jumps
/// backwards.
pub fn clampScrollPx(a: *App) void {
    const vp = &a.workspace.editor.viewport;
    if (vp.scroll_anim_active and a.window.frame_time_qpc != 0) {
        const now = a.window.frame_time_qpc;
        if (vp.scroll_frame_qpc != now) {
            vp.scroll_frame_start_px = vp.scroll_px;
            vp.scroll_frame_qpc = now;
        }
    }
    if (vp.scroll_anim_active) _ = updateScrollTween(a);
    const max_px = maxScrollPx(a);
    const old_line = vp.scroll_line;
    const px0 = if (std.math.isFinite(vp.scroll_px)) vp.scroll_px else 0.0;
    const clamped_px = @min(@max(px0, 0.0), max_px);
    if (vp.scroll_anim_active) {
        const tgt0 = if (std.math.isFinite(vp.scroll_px_target)) vp.scroll_px_target else clamped_px;
        const clamped_tgt = @min(@max(tgt0, 0.0), max_px);
        const start0 = if (std.math.isFinite(vp.scroll_anim_start)) vp.scroll_anim_start else clamped_px;
        vp.scroll_px = clamped_px;
        vp.scroll_px_target = clamped_tgt;
        vp.scroll_anim_start = @min(@max(start0, 0.0), max_px);
        if (vp.scroll_px == vp.scroll_px_target) vp.scroll_anim_active = false;
    } else {
        vp.scroll_px = clamped_px;
        vp.scroll_px_target = clamped_px;
    }
    if (clamped_px != px0 or !vp.scroll_anim_active) vp.scroll_frame_qpc = 0;
    const new_line = rowFromPx(a, vp.scroll_px);
    if (new_line < old_line and clamped_px < px0) {
        platform.trace("clamp scroll_line {d}->{d} rows={d} lines={d} client={d}x{d} pane_h={d:.1} lh={d:.2}", .{
            old_line,
            new_line,
            visibleRows(a),
            a.workspace.buffer.lineCount(),
            a.window.client_w,
            a.window.client_h,
            paneRect(a, a.layout.active_pane).h,
            a.renderer.line_height,
        });
    }
    vp.scroll_line = new_line;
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
        platform.trace("clamp scroll_line {d}->{d} rows={d} lines={d} client={d}x{d} pane_h={d:.1} lh={d:.2}", .{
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
    // lineContentInto, so caret/IME measurement must cover the same span or
    // long-line clicks, caret drawing and horizontal follow disagree
    // (architecture review 2026-09-23, P1 >8KB 测量范围).
    var sb: SmallBuf(u8, 8192) = .{};
    defer sb.deinit();
    const slice = if (sb.ensure(a.allocator, col)) |dst|
        a.workspace.buffer.copyRange(line_start, line_start + col, dst)
    else |_| blk: {
        var end = @min(line_start + sb.stack.len, a.workspace.buffer.len);
        while (end > line_start and end < a.workspace.buffer.len and (a.workspace.buffer.at(end) & 0xC0) == 0x80) {
            end -= 1;
        }
        break :blk a.workspace.buffer.copyRange(line_start, end, &sb.stack);
    };
    var w16_sb: SmallBuf(u16, 8192) = .{};
    defer w16_sb.deinit();
    const w16_dst = w16_sb.ensureLossy(a.allocator, slice.len + 1);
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
    var line_sb: SmallBuf(u8, 8192) = .{};
    defer line_sb.deinit();
    const content = buf.lineContentInto(clamped_line, &line_sb);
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
    var line_sb: SmallBuf(u8, 8192) = .{};
    defer line_sb.deinit();
    const content = buf.lineContentInto(clamped_line, &line_sb);
    const base = snapUtf8Boundary(content, base_col);
    if (target_x <= 0.0) return base;

    if (hasMeasurer(a)) {
        var w16_sb: SmallBuf(u16, 8192) = .{};
        defer w16_sb.deinit();
        const w16_dst = w16_sb.ensureLossy(a.allocator, content.len + 1);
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
    var out_sb: SmallBuf(editor_mod.CursorPos, 64) = .{};
    defer out_sb.deinit();
    const out = out_sb.ensure(a.allocator, count) catch return;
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
            var line_sb: SmallBuf(u8, 8192) = .{};
            defer line_sb.deinit();
            const content = buf.lineContentInto(st.active_line, &line_sb);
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
            var line_sb: SmallBuf(u8, 8192) = .{};
            defer line_sb.deinit();
            const content = buf.lineContentInto(st.active_line, &line_sb);
            if (cur_col < content.len) {
                const clen = std.unicode.utf8ByteSequenceLength(content[cur_col]) catch 1;
                const next_col = @min(content.len, cur_col + clen);
                st.active_px = lineByteToX(a, st.active_line, next_col);
            } else {
                const l0 = @min(st.anchor_line, st.active_line);
                const l1 = @max(st.anchor_line, st.active_line);
                var box_max_x = lineByteToX(a, st.active_line, content.len);
                var lb2: SmallBuf(u8, 8192) = .{};
                defer lb2.deinit();
                var ln = l0;
                while (ln <= l1) : (ln += 1) {
                    const c2 = buf.lineContentInto(ln, &lb2);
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

test "viewport SmallBuf lineContentInto frees use buffer allocator and xToLineByteFrom handles >8KB lines" {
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
        freeWrapTables(a);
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

    // Exercise every SmallBuf + lineContentInto path in viewport.zig with distinct buf_alloc vs a.allocator.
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

test "scrollbar thumb drag moves continuously by pixel, preserves top-pixel grab, and track click tweens" {
    const t = std.testing;
    const Buffer = @import("buffer.zig").Buffer;
    const Editor = editor_mod.Editor;

    var text_list: std.ArrayList(u8) = .empty;
    defer text_list.deinit(t.allocator);
    for (0..200) |_| {
        try text_list.appendSlice(t.allocator, "line content for smooth scrollbar drag\n");
    }

    var buffer = try Buffer.init(t.allocator, text_list.items);
    defer buffer.deinit();
    var editor = Editor.init(t.allocator, &buffer);
    defer editor.deinit();

    var app_local: App = .{};
    app_local.allocator = t.allocator;
    const a: *App = &app_local;
    defer {
        a.workspace.slots.deinit(t.allocator);
        a.layout.panes.deinit(t.allocator);
        a.deferred.deinit(t.allocator);
    }
    try a.workspace.slots.append(t.allocator, .{ .buffer = &buffer, .editor = &editor });
    try a.layout.panes.append(t.allocator, .{ .editor_idx = 0 });
    a.workspace.active = 0;
    a.workspace.buffer = &buffer;
    a.workspace.editor = &editor;
    a.renderer.line_height = 25.0;
    a.renderer.dpi_scale = 1.0;
    a.viewport.char_advance = 8.0;
    a.window.client_w = 500;
    a.window.client_h = 300;
    a.window.show_status_bar = false;

    const r = paneRect(a, 0);
    const max_px = maxScrollPx(a);
    try t.expect(max_px > 500.0);

    // 1. Round-trip sbThumbGeom -> scrollTargetPxFromTrackY at top, mid, and bottom.
    const sc0 = sbThumbGeom(a, r.y, r.h, 0.0);
    try t.expectApproxEqAbs(r.y, sc0.ty, 0.01);

    const sc_end = sbThumbGeom(a, r.y, r.h, max_px);
    try t.expectApproxEqAbs(r.y + sc_end.travel, sc_end.ty, 1.0);

    // 2. Top-pixel thumb grab (sb_grab_off == 0.0) must NOT jump to track-centered position.
    _ = setScrollPxDirect(a, 250.0);
    const sc_mid = sbThumbGeom(a, r.y, r.h, editor.viewport.scroll_px);
    a.viewport.sb_grab_off = 0.0;
    const top_grab_y: i32 = @intFromFloat(@round(sc_mid.ty));
    _ = scrollFromTrackY(a, top_grab_y);
    try t.expectApproxEqAbs(@as(f32, 250.0), editor.viewport.scroll_px, 15.0);

    // 3. Dragging by small steps produces sub-row pixel offsets (not quantized to 25px rows).
    a.viewport.sb_grab_off = 0.0;
    var saw_subrow = false;
    var dy: i32 = 1;
    while (dy <= 12) : (dy += 1) {
        _ = scrollFromTrackY(a, top_grab_y + dy);
        try t.expectEqual(editor.viewport.scroll_px, @trunc(editor.viewport.scroll_px));
        try t.expect(!editor.viewport.scroll_anim_active);
        if (activePaneYOff(a) < 0.0) saw_subrow = true;
    }
    try t.expect(saw_subrow);

    // 4. Track click (sb_grab_off == null) starts a smooth 0.1s tween instead of snapping.
    _ = setScrollPxDirect(a, 0.0);
    a.viewport.sb_grab_off = null;
    scrollTrackClick(a, @intFromFloat(@round(r.y + r.h * 0.6)));
    try t.expect(editor.viewport.scroll_anim_active);
    try t.expectEqual(@as(f32, 0.0), editor.viewport.scroll_px);
    try t.expect(editor.viewport.scroll_px_target > 100.0);

    // 5. noteScrollActivity leaves timer guard consistent when hwnd == null.
    noteScrollActivity(a);
    try t.expect(!a.viewport.frame_pump_armed);
}

test "rowFromPx, activePaneYOff, updateScrollTween and clampScrollPx stay monotonic and drift-free" {
    const t = std.testing;
    const Buffer = @import("buffer.zig").Buffer;
    const Editor = editor_mod.Editor;

    var text_list: std.ArrayList(u8) = .empty;
    defer text_list.deinit(t.allocator);
    for (0..300) |_| {
        try text_list.appendSlice(t.allocator, "line content for fractional scroll precision\n");
    }
    var buffer = try Buffer.init(t.allocator, text_list.items);
    defer buffer.deinit();
    var editor = Editor.init(t.allocator, &buffer);
    defer editor.deinit();

    var app_local: App = .{};
    app_local.allocator = t.allocator;
    const a: *App = &app_local;
    defer {
        a.workspace.slots.deinit(t.allocator);
        a.layout.panes.deinit(t.allocator);
        a.deferred.deinit(t.allocator);
    }
    try a.workspace.slots.append(t.allocator, .{ .buffer = &buffer, .editor = &editor });
    try a.layout.panes.append(t.allocator, .{ .editor_idx = 0 });
    a.workspace.active = 0;
    a.workspace.buffer = &buffer;
    a.workspace.editor = &editor;
    a.renderer.dpi_scale = 1.0;
    a.viewport.char_advance = 8.0;
    a.window.client_w = 500;
    a.window.client_h = 400;
    a.window.show_status_bar = false;

    // 1. rowFromPx and activePaneYOff never drift by 1 row on exact f32(k)*lh products.
    for ([_]f32{ 27.569233, 55.138466, 24.8, 28.8, 33.6, 20.0 }) |lh| {
        a.renderer.line_height = lh;
        var k: usize = 0;
        while (k <= 200) : (k += 1) {
            const px: f32 = @as(f32, @floatFromInt(k)) * lh;
            try t.expectEqual(k, rowFromPx(a, px));
            editor.viewport.scroll_px = px;
            try t.expectEqual(@as(f32, 0.0), activePaneYOff(a));
        }
    }

    // 2. updateScrollTween clamps @round monotonically inside [start, target]:
    //    never kicks backwards at t≈0 or overshoots just before landing.
    a.renderer.line_height = 27.569233;
    const freq = qpcFreqCached(a);
    const vp = &editor.viewport;

    // 2a. Fractional start (55.138466) scrolling down to 82.7077: t≈0.001 must not round down to 55.0.
    vp.scroll_px = 2.0 * a.renderer.line_height;
    vp.scroll_anim_start = vp.scroll_px;
    vp.scroll_px_target = 3.0 * a.renderer.line_height;
    vp.scroll_anim_t0 = qpcNow();
    vp.scroll_anim_active = true;
    _ = updateScrollTween(a);
    try t.expect(vp.scroll_px >= vp.scroll_anim_start);
    try t.expect(vp.scroll_px <= vp.scroll_px_target);

    // 2b. Scrolling down to 27.569233 at t=0.998 must not overshoot to 28.0.
    vp.scroll_px = 0.0;
    vp.scroll_anim_start = 0.0;
    vp.scroll_px_target = a.renderer.line_height;
    vp.scroll_anim_t0 = qpcNow() -| (freq * 998 / 10_000);
    vp.scroll_anim_active = true;
    _ = updateScrollTween(a);
    try t.expect(vp.scroll_px <= vp.scroll_px_target);

    // 2c. Scrolling up from 27.569233 to 0.0 at t≈0 must not kick downward to 28.0.
    vp.scroll_px = a.renderer.line_height;
    vp.scroll_anim_start = vp.scroll_px;
    vp.scroll_px_target = 0.0;
    vp.scroll_anim_t0 = qpcNow();
    vp.scroll_anim_active = true;
    _ = updateScrollTween(a);
    try t.expect(vp.scroll_px <= vp.scroll_anim_start);
    try t.expect(vp.scroll_px >= vp.scroll_px_target);

    // 3. clampScrollPx preserves sub-row offsets and active tweens within bounds,
    //    and clamps cleanly when content shrinks below scroll_px.
    _ = setScrollPxDirect(a, 120.0);
    clampScrollPx(a);
    try t.expectEqual(@as(f32, 120.0), vp.scroll_px);
    try t.expectEqual(rowFromPx(a, 120.0), vp.scroll_line);

    startScrollTween(a, 300.0);
    vp.scroll_anim_t0 = qpcNow() -| (freq * 30 / 1000); // 30ms elapsed
    clampScrollPx(a);
    try t.expect(vp.scroll_anim_active);
    try t.expect(vp.scroll_px > 120.0 and vp.scroll_px < 300.0);
    try t.expectEqual(@as(f32, 300.0), vp.scroll_px_target);

    // Shrink buffer to 2 lines: clampScrollPx pulls scroll back to 0 and stops tween.
    try buffer.replaceAll("only\ntwo");
    clampScrollPx(a);
    try t.expectEqual(@as(f32, 0.0), vp.scroll_px);
    try t.expectEqual(@as(f32, 0.0), vp.scroll_px_target);
    try t.expect(!vp.scroll_anim_active);
    try t.expectEqual(@as(usize, 0), vp.scroll_line);

    // 4. padTop stays on the integer pixel grid across common Windows DPI scales.
    for ([_]f32{ 1.0, 1.25, 1.5, 1.75, 2.0 }) |scale| {
        a.renderer.dpi_scale = scale;
        const pt = padTop(a);
        try t.expectEqual(@round(pt), pt);
        try t.expect(pt >= 1.0);
    }
}

test "cursorScrollMarginRows, lead-in advance, !smooth_scrolling snap, horizontal tween, and idempotent hold scroll" {
    const t = std.testing;
    const Buffer = @import("buffer.zig").Buffer;
    const Editor = editor_mod.Editor;

    // 1. cursorScrollMarginRows formula
    try t.expectEqual(@as(i32, 0), cursorScrollMarginRows(-5));
    try t.expectEqual(@as(i32, 0), cursorScrollMarginRows(0));
    try t.expectEqual(@as(i32, 0), cursorScrollMarginRows(11));
    try t.expectEqual(@as(i32, 4), cursorScrollMarginRows(12));
    try t.expectEqual(@as(i32, 4), cursorScrollMarginRows(14));
    try t.expectEqual(@as(i32, 4), cursorScrollMarginRows(26));

    var text_list: std.ArrayList(u8) = .empty;
    defer text_list.deinit(t.allocator);
    for (0..120) |_| {
        try text_list.appendSlice(t.allocator, "01234567890123456789012345678901234567890123456789012345678901234567890123456789\n");
    }
    var buffer = try Buffer.init(t.allocator, text_list.items);
    defer buffer.deinit();
    var editor = Editor.init(t.allocator, &buffer);
    defer editor.deinit();

    var app_local: App = .{};
    app_local.allocator = t.allocator;
    const a: *App = &app_local;
    defer {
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
    a.renderer.dpi_scale = 1.0;
    a.viewport.char_advance = 8.0;
    a.window.client_w = 400; // gutter=52 + pad=8 => view_w=340, 5-char margin=40px
    a.window.client_h = 400; // 20 visible rows => margin=4
    a.window.show_status_bar = false;

    const rows = visibleRows(a);
    try t.expectEqual(@as(usize, 19), rows);
    const freq = qpcFreqCached(a);
    const vp = &editor.viewport;

    // 2. advanceFrameClock initializes dt to max_frame_dt_sec and frame-0 lead-in moves immediately.
    advanceFrameClock(a);
    try t.expectEqual(max_frame_dt_sec, a.window.frame_dt_sec);
    try t.expect(a.window.frame_time_qpc != 0);

    a.window.frame_time_qpc = 10_000_000;
    a.window.frame_dt_sec = max_frame_dt_sec;
    startScrollTween(a, 100.0);
    try t.expect(vp.scroll_anim_active);
    try t.expect(vp.scroll_px > 0.0 and vp.scroll_px < 100.0);
    try t.expect(isAnimating(a));

    // ensureCursorVisible crosses margin row (rows - margin = 15) and advances immediately on frame 0.
    vp.* = .{};
    editor.setSinglePos(buffer.lineColToByte(rows - 4, 0));
    ensureCursorVisible(a);
    try t.expect(vp.scroll_anim_active);
    try t.expectEqual(@as(f32, 20.0), vp.scroll_px_target);
    try t.expect(vp.scroll_px > 0.0);

    // 3. !smooth_scrolling snaps vertical & horizontal tweens immediately.
    a.window.smooth_scrolling = false;
    vp.* = .{};
    startScrollTween(a, 140.0);
    try t.expect(!vp.scroll_anim_active);
    try t.expectEqual(@as(f32, 140.0), vp.scroll_px);
    try t.expectEqual(@as(usize, 7), vp.scroll_line);

    startScrollXTween(a, 96.0);
    try t.expect(!vp.scroll_x_anim_active);
    try t.expectEqual(@as(f32, 96.0), vp.scroll_x);

    // 4. Horizontal tween: 0.1s .lerp with lead-in, 5-char edge follow, and disable_edge_chase small-step snap.
    a.window.smooth_scrolling = true;
    vp.* = .{};
    a.window.frame_time_qpc = 10_000_000;
    a.window.frame_dt_sec = max_frame_dt_sec;
    startScrollXTween(a, 120.0);
    try t.expect(vp.scroll_x_anim_active);
    try t.expect(vp.scroll_x > 0.0 and vp.scroll_x < 120.0);
    try t.expect(isAnimating(a));

    a.window.frame_time_qpc += freq / 20; // +50ms
    try t.expect(updateScrollXTween(a));
    try t.expect(vp.scroll_x > 60.0 and vp.scroll_x < 120.0);

    a.window.frame_time_qpc += freq / 10; // past 100ms -> land
    try t.expect(updateScrollXTween(a));
    try t.expect(!vp.scroll_x_anim_active);
    try t.expectEqual(@as(f32, 120.0), vp.scroll_x);
    try t.expect(!updateScrollXTween(a)); // already landed

    // 5-char horizontal margin in ensureCursorVisible
    vp.* = .{};
    editor.setSinglePos(buffer.lineColToByte(0, 40)); // 40 * 8 = 320px > 340 - 40 = 300px
    ensureCursorVisible(a);
    try t.expect(vp.scroll_x_anim_active);
    try t.expectApproxEqAbs(@as(f32, 20.0), vp.scroll_x_target, 0.01);

    // disable_edge_chase snaps deltas < 2 * char_advance immediately
    a.window.frame_time_qpc += freq;
    _ = updateScrollXTween(a);
    a.window.disable_edge_chase = true;
    editor.setSinglePos(buffer.lineColToByte(0, 41)); // +8px (< 16px = 2 * char_advance)
    ensureCursorVisible(a);
    try t.expect(!vp.scroll_x_anim_active);
    try t.expectApproxEqAbs(@as(f32, 28.0), vp.scroll_x, 0.01);
    a.window.disable_edge_chase = false;

    // 5. Hold-smooth-scroll: idempotent on key repeat, re-anchors on dir/fast change, 60*lh/60*adv & 2x fast.
    vp.* = .{};
    a.window.frame_time_qpc = 20_000_000;
    a.window.frame_dt_sec = max_frame_dt_sec;
    startHoldSmoothScroll(a, .down, false, 'J');
    const t0_first = a.viewport.hold_scroll_t0;
    const px_first = a.viewport.hold_scroll_start_px;
    try t.expect(isAnimating(a));
    try t.expect(updateHoldSmoothScroll(a)); // frame-0 lead-in: 1/60s * 60 * 20 = 20px
    try t.expectApproxEqAbs(@as(f32, 20.0), vp.scroll_px, 0.01);

    // OS key repeat later in time must NOT reset hold_scroll_t0 or hold_scroll_start_px.
    a.window.frame_time_qpc += freq / 10; // +100ms
    startHoldSmoothScroll(a, .down, false, 'J');
    try t.expectEqual(t0_first, a.viewport.hold_scroll_t0);
    try t.expectEqual(px_first, a.viewport.hold_scroll_start_px);
    try t.expect(updateHoldSmoothScroll(a));
    try t.expectApproxEqAbs(@as(f32, 140.0), vp.scroll_px, 1.0); // (1/60 + 0.1) * 1200 = 140px

    // Switching fast=true re-anchors from live scroll_px and doubles speed (2x).
    startHoldSmoothScroll(a, .down, true, 'D');
    try t.expect(a.viewport.hold_scroll_t0 != t0_first);
    try t.expectApproxEqAbs(@as(f32, 140.0), a.viewport.hold_scroll_start_px, 0.01);
    a.window.frame_time_qpc += freq / 10; // +100ms at 2x speed = +240px (+40px frame-0 lead-in)
    try t.expect(updateHoldSmoothScroll(a));
    try t.expectApproxEqAbs(@as(f32, 420.0), vp.scroll_px, 1.0);

    // Horizontal hold scroll: 60 * char_advance = 480 px/s.
    startHoldSmoothScroll(a, .right, false, 'L');
    a.window.frame_time_qpc += freq / 10; // +100ms (+1/60s lead-in) -> 56px
    try t.expect(updateHoldSmoothScroll(a));
    try t.expectApproxEqAbs(@as(f32, 56.0), vp.scroll_x, 1.0);

    stopHoldSmoothScroll(a);
    try t.expectEqual(app_mod.SmoothScrollDir.none, a.viewport.hold_scroll_dir);
    try t.expect(!updateHoldSmoothScroll(a));
    try t.expect(!isAnimating(a));
}

test "tween retargeting coalesces same-frame targets and advances 1*frame_dt without 2*dt sawtooth jump" {
    const t = std.testing;
    const Buffer = @import("buffer.zig").Buffer;
    const Editor = editor_mod.Editor;

    var text_list: std.ArrayList(u8) = .empty;
    defer text_list.deinit(t.allocator);
    for (0..80) |_| {
        try text_list.appendSlice(t.allocator, "0123456789abcdef\n");
    }
    var buffer = try Buffer.init(t.allocator, text_list.items);
    defer buffer.deinit();
    var editor = Editor.init(t.allocator, &buffer);
    defer editor.deinit();

    var app_local: App = .{};
    app_local.allocator = t.allocator;
    const a: *App = &app_local;
    defer {
        a.workspace.slots.deinit(t.allocator);
        a.layout.panes.deinit(t.allocator);
        a.deferred.deinit(t.allocator);
    }
    try a.workspace.slots.append(t.allocator, .{ .buffer = &buffer, .editor = &editor });
    try a.layout.panes.append(t.allocator, .{ .editor_idx = 0 });
    a.workspace.active = 0;
    a.workspace.buffer = &buffer;
    a.workspace.editor = &editor;
    a.renderer.line_height = 24.0;
    a.renderer.dpi_scale = 1.0;
    a.viewport.char_advance = 8.0;
    a.window.client_w = 400;
    a.window.client_h = 300;
    a.window.show_status_bar = false;

    const freq = qpcFreqCached(a);
    try t.expect(freq > 0);
    const vp = &editor.viewport;

    a.window.frame_dt_sec = max_frame_dt_sec;
    const step_ticks = leadTicks(a);
    const single_step_t: f32 = (@as(f32, @floatFromInt(step_ticks)) / @as(f32, @floatFromInt(freq))) / 0.1;

    // 1. Two vertical retargets on the same frame coalesce to one single-dt advance.
    vp.* = .{};
    a.window.frame_time_qpc = 10_000_000;
    startScrollTween(a, 24.0);
    startScrollTween(a, 48.0);
    try t.expectApproxEqAbs(@round(48.0 * single_step_t), vp.scroll_px, 0.01);
    try t.expectEqual(@as(f32, 0.0), vp.scroll_anim_start);

    // 2. Across 60Hz frames with afterEdit's clampScrollPx + retarget (24 -> 48),
    //    Frame 2 advances by 1*dt from px_frame1 rather than 2*dt (old target + new target).
    vp.* = .{};
    a.window.frame_time_qpc = 20_000_000;
    startScrollTween(a, 24.0);
    const px_frame1 = vp.scroll_px;
    try t.expectApproxEqAbs(@round(24.0 * single_step_t), px_frame1, 0.01);

    a.window.frame_time_qpc += step_ticks;
    clampScrollPx(a);
    startScrollTween(a, 48.0);
    const want_frame2 = @round(px_frame1 + (48.0 - px_frame1) * single_step_t);
    try t.expectEqual(want_frame2, vp.scroll_px);
    try t.expectEqual(px_frame1, vp.scroll_anim_start);

    // 3. Same single-frame coalesce & single-dt retarget holds for horizontal tweens.
    vp.* = .{};
    a.window.frame_time_qpc = 30_000_000;
    startScrollXTween(a, 24.0);
    startScrollXTween(a, 48.0);
    try t.expectApproxEqAbs(@round(48.0 * single_step_t), vp.scroll_x, 0.01);
    try t.expectEqual(@as(f32, 0.0), vp.scroll_x_anim_start);

    vp.* = .{};
    a.window.frame_time_qpc = 40_000_000;
    startScrollXTween(a, 24.0);
    const x_frame1 = vp.scroll_x;
    a.window.frame_time_qpc += step_ticks;
    startScrollXTween(a, 48.0);
    const want_x_frame2 = @round(x_frame1 + (48.0 - x_frame1) * single_step_t);
    try t.expectEqual(want_x_frame2, vp.scroll_x);
    try t.expectEqual(x_frame1, vp.scroll_x_anim_start);
}

test "wrapSegments handles truncated UTF-8 tails safely and wrapSegmentsInto exceeds 256 segments (P2-26)" {
    const t = std.testing;
    const Buffer = @import("buffer.zig").Buffer;
    const Editor = editor_mod.Editor;

    const long_line = try t.allocator.alloc(u8, 3000);
    defer t.allocator.free(long_line);
    @memset(long_line, 'a');

    var buffer = try Buffer.init(t.allocator, long_line);
    defer buffer.deinit();
    var editor = Editor.init(t.allocator, &buffer);
    defer editor.deinit();

    var app_local: App = .{};
    app_local.allocator = t.allocator;
    const a: *App = &app_local;
    defer {
        freeWrapTables(a);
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
    a.renderer.dpi_scale = 1.0;
    a.viewport.char_advance = 8.0;
    a.window.show_line_numbers = false;
    a.window.show_status_bar = false;
    a.window.client_w = 400;
    a.window.client_h = 300;

    // 1. Truncated multi-byte UTF-8 tail must clamp cleanly without OOB slice panic.
    const bad1 = "abc\xE4\xB8";
    const bad2 = "\xF0\x9F";
    var fixed_starts: [16]usize = undefined;
    try t.expectEqual(@as(usize, 1), wrapSegments(a, bad1, 80.0, &fixed_starts));
    try t.expectEqual(@as(usize, 0), fixed_starts[0]);
    try t.expectEqual(@as(usize, 1), wrapSegments(a, bad2, 16.0, &fixed_starts));
    try t.expectEqual(@as(usize, 2), wrapSegmentCount(a, bad1, 16.0));

    var seg_buf: SmallBuf(usize, 256) = .{};
    defer seg_buf.deinit();
    const bad_segs = wrapSegmentsInto(a, bad1, 16.0, &seg_buf);
    try t.expectEqual(@as(usize, 2), bad_segs.len);
    try t.expectEqual(@as(usize, 0), bad_segs[0]);
    try t.expectEqual(@as(usize, 2), bad_segs[1]);

    // 2. 3000 ASCII chars at 8px advance and text_w=80px -> 10 chars/row -> 300 segments (>256!).
    try t.expectEqual(@as(usize, 300), wrapSegmentCount(a, long_line, 80.0));
    const dyn_segs = wrapSegmentsInto(a, long_line, 80.0, &seg_buf);
    try t.expectEqual(@as(usize, 300), dyn_segs.len);
    try t.expectEqual(@as(usize, 0), dyn_segs[0]);
    try t.expectEqual(@as(usize, 2550), dyn_segs[255]);
    try t.expectEqual(@as(usize, 2560), dyn_segs[256]);
    try t.expectEqual(@as(usize, 2990), dyn_segs[299]);

    // Reusing the same SmallBuf for a short line returns only its stack slice.
    const short_segs = wrapSegmentsInto(a, "hello", 80.0, &seg_buf);
    try t.expectEqual(@as(usize, 1), short_segs.len);
    try t.expectEqual(@as(usize, 0), short_segs[0]);

    // 3. ensureWrapTable, cursorAbsRow, and wrapSegOf handle >256 segments seamlessly.
    a.layout.line_wrap = true;
    a.layout.draw_w = 80.0 + padLeft(a) * 2.0; // wrapTextWidth(a) == 80.0
    try t.expectEqual(@as(usize, 300), totalVisualRows(a));
    try t.expectEqual(@as(usize, 299), cursorAbsRow(a, .{ .line = 0, .col = 2995 }));
    const ws = wrapSegOf(a, 0, 2995);
    try t.expectEqual(@as(usize, 299), ws.seg);
    try t.expectEqual(@as(usize, 300), ws.nsegs);
    try t.expectEqual(@as(usize, 2990), ws.start);
    try t.expectEqual(@as(usize, 10), ws.seg_len);
}

test "ensureWrapTable caches split panes without rebuild and visibleRows honors draw_h (P2-27)" {
    const t = std.testing;
    const Buffer = @import("buffer.zig").Buffer;
    const Editor = editor_mod.Editor;

    var text0: std.ArrayList(u8) = .empty;
    defer text0.deinit(t.allocator);
    for (0..20) |_| try text0.appendSlice(t.allocator, "0123456789abcdef\n");
    var text1: std.ArrayList(u8) = .empty;
    defer text1.deinit(t.allocator);
    for (0..15) |_| try text1.appendSlice(t.allocator, "0123456789abcdefghij\n");

    var buf0 = try Buffer.init(t.allocator, text0.items);
    defer buf0.deinit();
    var buf1 = try Buffer.init(t.allocator, text1.items);
    defer buf1.deinit();
    var ed0 = Editor.init(t.allocator, &buf0);
    defer ed0.deinit();
    var ed1 = Editor.init(t.allocator, &buf1);
    defer ed1.deinit();

    var app_local: App = .{};
    app_local.allocator = t.allocator;
    const a: *App = &app_local;
    defer {
        freeWrapTables(a);
        a.workspace.slots.deinit(t.allocator);
        a.layout.panes.deinit(t.allocator);
        a.deferred.deinit(t.allocator);
    }
    try a.workspace.slots.append(t.allocator, .{ .buffer = &buf0, .editor = &ed0 });
    try a.workspace.slots.append(t.allocator, .{ .buffer = &buf1, .editor = &ed1 });
    try a.layout.panes.append(t.allocator, .{ .editor_idx = 0 });
    try a.layout.panes.append(t.allocator, .{ .editor_idx = 1 });
    a.workspace.active = 0;
    a.workspace.buffer = &buf0;
    a.workspace.editor = &ed0;
    a.layout.active_pane = 0;
    a.layout.two_vertical = true;
    a.layout.split_ratio_y = 0.35; // pane 0: 210px, pane 1: 390px
    a.layout.line_wrap = true;
    a.renderer.line_height = 20.0;
    a.renderer.dpi_scale = 1.0;
    a.viewport.char_advance = 8.0;
    a.window.client_w = 400;
    a.window.client_h = 600;
    a.window.show_status_bar = false;

    // 1. visibleRows uses active pane when draw_h == 0 and honors draw_h during pane paint.
    try t.expectEqual(@as(usize, 10), visibleRows(a));
    a.layout.draw_h = 390.0;
    try t.expectEqual(@as(usize, 19), visibleRows(a));
    a.layout.draw_h = 0.0;
    try t.expectEqual(@as(usize, 10), visibleRows(a));

    // 2. Two panes swap warm tables in O(1) via wrap_cache without realloc/rebuild.
    a.workspace.buffer = &buf0;
    a.layout.draw_w = 180.0;
    const total0 = ensureWrapTable(a);
    const ptr0 = a.layout.wrap_first_row.ptr;
    const key0 = a.layout.wrap_key;

    a.workspace.buffer = &buf1;
    a.layout.draw_w = 220.0;
    const total1 = ensureWrapTable(a);
    const ptr1 = a.layout.wrap_first_row.ptr;
    try t.expect(ptr1 != ptr0);
    try t.expectEqual(key0, a.layout.wrap_cache[0].key);
    try t.expectEqual(ptr0, a.layout.wrap_cache[0].first_row.ptr);

    // Switching back to pane 0 swaps ptr0 back into primary in O(1) and parks ptr1 in wrap_cache[0].
    a.workspace.buffer = &buf0;
    a.layout.draw_w = 180.0;
    try t.expectEqual(total0, ensureWrapTable(a));
    try t.expectEqual(ptr0, a.layout.wrap_first_row.ptr);
    try t.expectEqual(ptr1, a.layout.wrap_cache[0].first_row.ptr);

    // Switching back to pane 1 swaps ptr1 back into primary in O(1).
    a.workspace.buffer = &buf1;
    a.layout.draw_w = 220.0;
    try t.expectEqual(total1, ensureWrapTable(a));
    try t.expectEqual(ptr1, a.layout.wrap_first_row.ptr);

    freeWrapTables(a);
    try t.expectEqual(@as(usize, 0), a.layout.wrap_first_row.len);
    try t.expectEqual(@as(u64, 0), a.layout.wrap_key);
    for (a.layout.wrap_cache) |slot| {
        try t.expectEqual(@as(usize, 0), slot.first_row.len);
        try t.expectEqual(@as(u64, 0), slot.key);
    }
}

test "remainingHoldMs and hold-scroll modifier/suppress state contracts (P2-25, P1-11)" {
    const t = std.testing;
    const Buffer = @import("buffer.zig").Buffer;
    const Editor = editor_mod.Editor;

    const freq: u64 = 10_000_000;
    try t.expectEqual(@as(u32, 1000), remainingHoldMs(1000, 1000 + freq, freq));
    try t.expectEqual(@as(u32, 500), remainingHoldMs(1000, 1000 + freq / 2, freq));
    try t.expectEqual(@as(u32, 1), remainingHoldMs(1000, 1001, freq));
    try t.expectEqual(@as(u32, 1), remainingHoldMs(2000, 1000, freq));

    var buffer = try Buffer.init(t.allocator, "a\nb\nc\n");
    defer buffer.deinit();
    var editor = Editor.init(t.allocator, &buffer);
    defer editor.deinit();

    var app_local: App = .{};
    app_local.allocator = t.allocator;
    const a: *App = &app_local;
    defer {
        a.workspace.slots.deinit(t.allocator);
        a.layout.panes.deinit(t.allocator);
        a.deferred.deinit(t.allocator);
    }
    try a.workspace.slots.append(t.allocator, .{ .buffer = &buffer, .editor = &editor });
    try a.layout.panes.append(t.allocator, .{ .editor_idx = 0 });
    a.workspace.buffer = &buffer;
    a.workspace.editor = &editor;

    a.input.mods = .{ .alt = true };
    a.viewport.hold_scroll_suppress_key = 'K';
    startHoldSmoothScroll(a, .down, false, 'J');
    try t.expect(a.viewport.hold_scroll_mods.alt);
    try t.expectEqual(@as(u32, 0), a.viewport.hold_scroll_suppress_key);

    // stopHoldSmoothScroll clears hold_scroll_mods while leaving hold_scroll_suppress_key intact for widgets/mod.zig.
    a.viewport.hold_scroll_suppress_key = 'J';
    stopHoldSmoothScroll(a);
    try t.expect(!a.viewport.hold_scroll_mods.alt);
    try t.expectEqual(@as(u32, 'J'), a.viewport.hold_scroll_suppress_key);
}
