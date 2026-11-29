//! Widget layer (plan 4.3), the counterpart of focus's src/widgets/*.jai plus
//! its main.jai event loop: the ACTIVE widget sees an event first, and whatever
//! it leaves goes through the global key table (focus main.jai: "Pass events to
//! the active widget" ... then map_event_to_action).
//!
//! main.zig owns the message plumbing (wndProc -> App.input) and the frame
//! driver; everything that decides what an event MEANS lives here or in the
//! widget module it belongs to.
const std = @import("std");
const input_mod = @import("../input/input.zig");
const app_mod = @import("../app.zig");
const platform = @import("../platform/mod.zig");
const i18n = @import("../i18n.zig");
const viewport = @import("../viewport.zig");

const App = app_mod.App;

pub const editors = @import("editors.zig");
pub const dialog = @import("dialog.zig");
pub const build_panel = @import("build_panel.zig");
const overlay = @import("../overlay.zig");

/// Which component owns the keyboard (focus's Active_Global_Widget).
pub const ActiveWidget = enum { editors, overlay, dialog, build_panel };

/// The widget that receives events first. The close-confirm dialog is modal,
/// an open overlay owns the keyboard, otherwise the editors (focus maps both
/// editors and build_panel to the same handler - the panel is a view of the
/// editors, not a separate focus owner).
pub fn activeWidget(a: *const App) ActiveWidget {
    // save_conflict MUST own the keyboard/mouse like its siblings: without
    // this check the conflict dialog painted on screen while every event
    // kept flowing into the editors — unanswerable, and typing continued
    // "under" the modal (fixes-recheck P1 #1).
    if (a.save_conflict.isActive() or a.confirm.isActive() or a.quit_confirm.isActive()) return .dialog;
    if (a.overlay.kind != .none) return .overlay;
    return .editors;
}

/// One event: the active widget first, then the global key table (focus's
/// order). Returns true when the event was consumed - which also drives the
/// TEXT_INPUT bookkeeping in Input.noteKeyboardOutcome.
pub fn dispatch(a: *App, ev: input_mod.Event) bool {
    const widget_before = activeWidget(a);
    // A WIDGET SWITCH invalidates an armed chord (focus keymap.jai:156
    // "Remember the current active widget. If it changes as a result of an
    // event, we want to reset any key sequence in progress"): the chord
    // prefix belongs to the editors' table; a modal that opened after the
    // prefix would otherwise leave the machine armed, and the first key in
    // the dialog could complete the editor chord on close. Covers switches
    // in EITHER direction within one event (modal opened mid-frame by a
    // deferred action, modal consumed its last key and closed, ...).
    defer {
        if (activeWidget(a) != widget_before) a.keymap.chord = .none;
    }
    // The modal opened in an EARLIER frame (deferred quit parked on its
    // dialog at a frame tail): the chord armed back then is stale from the
    // moment a non-editors widget owns the keyboard — disarm on first
    // dispatch, so no key can ever complete an editor chord while a modal
    // is up.
    if (widget_before != .editors) {
        if (a.keymap.chord != .none) a.keymap.chord = .none;
        if (a.viewport.hold_scroll_dir != .none) viewport.stopHoldSmoothScroll(a);
        a.viewport.hold_scroll_suppress_key = 0;
    }
    switch (widget_before) {
        .dialog => {
            if (dialog.handleEvent(a, ev)) return true;
        },
        .overlay => {
            if (overlay.handleEvent(a, ev)) return true;
        },
        // Editors: their key handling IS the global key table below (focus's
        // map_event_to_action + handle_common_editor_action), and their pointer
        // handling is the mouse/wheel branches at the bottom of this function.
        // Nothing may run BEFORE the key table here - the legacy fall-through
        // switch used to sit in front of it and swallowed Ctrl+Alt+X (the split
        // chord) as a cut.
        .editors, .build_panel => {},
    }
    // The build panel is also a passive receiver: while it is visible it owns
    // the pointer inside its strip, without stealing the keyboard.
    if (build_panel.handleEvent(a, ev)) return true;
    // Completion popup (report: auto-complete): navigation keys are
    // consumed while open; ANY other key (typing) falls through and keeps
    // the popup, whose list re-filters via the re-request path. Mouse and
    // modal transitions close it.
    if (a.compl_open) {
        const lsp = @import("../lsp/manager.zig");
        if (ev.kind == .keyboard and ev.pressed) {
            switch (ev.key) {
                .arrow_up => {
                    lsp.moveCompletionSel(a, -1);
                    return true;
                },
                .arrow_down => {
                    lsp.moveCompletionSel(a, 1);
                    return true;
                },
                .enter, .tab => {
                    @import("../lsp/actions.zig").acceptCompletion(a, a.window.hwnd);
                    return true;
                },
                .escape => {
                    lsp.closeCompletion(a, a.window.hwnd);
                    return true;
                },
                .arrow_left, .arrow_right, .page_up, .page_down, .home, .end => {
                    lsp.closeCompletion(a, a.window.hwnd); // caret moved away
                },
                else => {},
            }
        }
        if (ev.kind == .mouse_button and ev.pressed) {
            lsp.closeCompletion(a, a.window.hwnd); // click = dismiss
        }
    }
    return switch (ev.kind) {
        .keyboard => keyEvent(a, ev),
        .text_input => editors.handleText(a, @intCast(ev.utf32)),
        .mouse_dblclick => editors.mouseDoubleClick(a, ev),
        .mouse_button => blk: {
            if (ev.button != .mouse_left and ev.button != .mouse_middle) break :blk false;
            break :blk if (ev.pressed) editors.mouseDown(a, ev) else editors.mouseUp(a, ev);
        },
        .mouse_move => editors.mouseMove(a, ev),
        .wheel => if (ev.axis == .horizontal) editors.wheelHorizontal(a, ev) else editors.wheelVertical(a, ev),
        .mouse_leave => editors.mouseLeave(a, ev),
        .window, .quit => false,
    };
}

fn holdScrollSpec(action: @import("../commands.zig").CommandId) ?struct { dir: app_mod.SmoothScrollDir, fast: bool } {
    return switch (action) {
        .scroll_viewport_up => .{ .dir = .up, .fast = false },
        .scroll_viewport_up_fast => .{ .dir = .up, .fast = true },
        .scroll_viewport_down => .{ .dir = .down, .fast = false },
        .scroll_viewport_down_fast => .{ .dir = .down, .fast = true },
        .scroll_viewport_left => .{ .dir = .left, .fast = false },
        .scroll_viewport_right => .{ .dir = .right, .fast = false },
        else => null,
    };
}

fn isReleasedHoldMod(vk: u32, held: input_mod.Mods) bool {
    return switch (vk) {
        0x10, 0xA0, 0xA1 => held.shift, // VK_SHIFT, VK_LSHIFT, VK_RSHIFT
        0x11, 0xA2, 0xA3 => held.ctrl, // VK_CONTROL, VK_LCONTROL, VK_RCONTROL
        0x12, 0xA4, 0xA5 => held.alt, // VK_MENU, VK_LMENU, VK_RMENU
        0x5B, 0x5C => held.meta, // VK_LWIN, VK_RWIN
        else => false,
    };
}

fn holdModsMatch(ev_mods: input_mod.Mods, held: input_mod.Mods) bool {
    return ev_mods.shift == held.shift and
        ev_mods.ctrl == held.ctrl and
        ev_mods.alt == held.alt and
        ev_mods.meta == held.meta;
}

/// Keyboard: the focus key table (config bindings -> chord -> defaults).
/// The legacy VK fall-through switch that used to sit after it is gone
/// (architecture review 2026-09-26, A4): its live branches moved into
/// keymap.editors_defaults as declarative rows, so an unmatched
/// non-system key is simply not ours.
fn keyEvent(a: *App, ev: input_mod.Event) bool {
    // A release never runs a command; it stops any active hold smooth-scroll
    // matching either the initiating key or any held modifier (P1-11: releasing
    // Alt before J on Alt+J must stop scrolling immediately and suppress OS
    // key-repeats of J until J is released).
    if (!ev.pressed) {
        const rel_key: u32 = if (ev.vk != 0) ev.vk else @backingInt(ev.key);
        if (a.viewport.hold_scroll_suppress_key != 0 and rel_key != 0 and rel_key == a.viewport.hold_scroll_suppress_key) {
            a.viewport.hold_scroll_suppress_key = 0;
        }
        if (a.viewport.hold_scroll_dir != .none and rel_key != 0) {
            if (rel_key == a.viewport.hold_scroll_key) {
                viewport.stopHoldSmoothScroll(a);
                return true;
            }
            if (isReleasedHoldMod(rel_key, a.viewport.hold_scroll_mods)) {
                const held_key = a.viewport.hold_scroll_key;
                viewport.stopHoldSmoothScroll(a);
                a.viewport.hold_scroll_suppress_key = held_key;
                return true;
            }
        }
        return false;
    }
    const ev_key: u32 = if (ev.vk != 0) ev.vk else @backingInt(ev.key);
    if (a.viewport.hold_scroll_suppress_key != 0) {
        if (ev_key != 0 and ev_key == a.viewport.hold_scroll_suppress_key and ev.repeat) {
            // Returning true lets Input.noteKeyboardOutcome suppress the
            // matching WM_CHAR echo so a still-held scroll key never types.
            return true;
        }
        if (!ev.repeat) {
            a.viewport.hold_scroll_suppress_key = 0;
        }
    }
    // Belt-and-suspenders: if a modifier key-up was missed and a key-down for
    // hold_scroll_key arrives with mismatched modifiers, stop and suppress it.
    if (a.viewport.hold_scroll_dir != .none and
        ev_key != 0 and
        ev_key == a.viewport.hold_scroll_key and
        !holdModsMatch(ev.mods, a.viewport.hold_scroll_mods))
    {
        const held_key = a.viewport.hold_scroll_key;
        viewport.stopHoldSmoothScroll(a);
        a.viewport.hold_scroll_suppress_key = held_key;
        return true;
    }
    a.window.last_input_tick = platform.nowTicks();
    // Install the triggering event's modifiers: commands read a.input.mods
    // (what used to be GetKeyState(VK_SHIFT)), so with a batched press/release
    // pair the key's own state wins over the state at dispatch time.
    a.input.mods = ev.mods;
    // No overlay branch here: dispatch already gave the overlay (the active
    // widget) first refusal above. A key it declined - a plain character whose
    // WM_CHAR is the field's input - must reach the global key table like
    // focus's main loop (main.jai: "if !handled ... map_event_to_action"), not
    // bounce back into the overlay.
    const decision = a.keymap.mapEventToAction(.editors, ev);
    if (decision.build_index) |idx| {
        // Transparency (rectification re-review #14): project-config build
        // bindings execute arbitrary commands and appear NOWHERE in the
        // palette — surface what is about to run and where it came from.
        if (idx < a.build_commands.len and a.build_commands[idx].name.len > 0) {
            var msg: [128]u8 = undefined;
            const note = i18n.bufFmt(&msg, .n_keybind_run, .{a.build_commands[idx].name});
            a.notify.push(note);
        }
        @import("../build_run.zig").runBuildIndex(a, a.window.hwnd, idx);
        return true;
    }
    if (decision.action) |action| {
        if (a.window.hwnd != null and !platform.testInputEnabled()) {
            if (holdScrollSpec(action)) |spec| {
                const hold_key: u32 = if (ev.vk != 0) ev.vk else @backingInt(ev.key);
                viewport.startHoldSmoothScroll(a, spec.dir, spec.fast, hold_key);
                a.window.redraw_requested = true;
                return true;
            }
        }
        @import("../actions.zig").execute(a, action);
        return true;
    }
    if (decision.consumed) return true; // chord prefix armed
    if (ev.system) {
        if (editors.systemKeyFallback(a, ev)) return true;
        // Unhandled system keys belong to DefWindowProc (Alt+F4 closes,
        // Alt+Space opens the window menu). The OS-neutral event cannot replay
        // a message, so the raw WM_SYSKEYDOWN collect() kept is handed back to
        // the default proc.
        if (a.input.syskey) |raw| _ = platform.defaultProc(a.window.hwnd, raw.code, raw.wparam, raw.lparam);
        return false;
    }
    return false;
}

/// Per-frame animation and scroll step: drives hold smooth-scroll, vertical
/// and horizontal scroll tweens, scrollbar fade-out, redraw_requested
/// tracking, and idle timer teardown. Returns true when a paint was requested.
pub fn stepFrame(a: *App) bool {
    const hwnd = a.window.hwnd;
    const vp = &a.workspace.editor.viewport;
    const busy = vp.scroll_anim_active or vp.scroll_x_anim_active or
        a.viewport.hold_scroll_dir != .none or a.viewport.sb_dragging or
        a.viewport.sb_hold_until != 0 or a.viewport.sb_fade_active;
    if (!busy) {
        if (a.viewport.frame_pump_armed) {
            a.viewport.frame_pump_armed = false;
            a.viewport.frame_pump_deadline_qpc = 0;
            platform.killTimer(.{ .handle = hwnd }, .frame_pump);
        }
        return false;
    }

    const prev_x = vp.scroll_x;
    const was_v_anim = vp.scroll_anim_active;
    const was_x_anim = vp.scroll_x_anim_active;
    const was_sb_fade = a.viewport.sb_fade_active;
    const hold_active = a.viewport.hold_scroll_dir != .none;
    const hold_changed = viewport.updateHoldSmoothScroll(a);
    _ = viewport.updateScrollTween(a);
    const x_tween_changed = viewport.updateScrollXTween(a);
    const x_changed = x_tween_changed or (vp.scroll_x != prev_x);
    const px_changed = vp.scroll_px != a.painter.last_painted_px;
    const needs_scroll_paint = px_changed or a.painter.need_full or !a.painter.scroll_frame_clean;

    var request_paint = false;
    if (x_changed or ((vp.scroll_x_anim_active or was_x_anim) and a.painter.need_full)) {
        if (!(a.painter.invalidated and a.painter.need_full)) {
            @import("../paint.zig").invalidate(a, hwnd);
        }
        request_paint = true;
    } else if ((vp.scroll_anim_active or was_v_anim or a.viewport.sb_dragging or (hold_active and hold_changed)) and needs_scroll_paint) {
        @import("../paint.zig").invalidateScroll(a, hwnd); // content moved: incremental
        request_paint = true;
    } else if (viewport.sbPaintNeeded(a) or (was_sb_fade and !a.viewport.sb_fade_active)) {
        @import("../paint.zig").invalidateScrollbar(a, hwnd); // just the fade walking
        request_paint = true;
    }

    if (viewport.isAnimating(a)) {
        a.window.redraw_requested = true;
    } else if (!request_paint and a.viewport.sb_hold_until != 0 and !a.viewport.sb_fade_active and hwnd != null) {
        // P2-25: if .frame_pump fired slightly early (OS timer jitter or
        // throttled re-arm during continuous scrolling), re-arm for the exact
        // remaining hold interval instead of waiting another full 1000ms tick.
        const now_qpc = viewport.qpcNow();
        const freq = viewport.qpcFreqCached(a);
        if (freq > 0 and now_qpc < a.viewport.sb_hold_until and
            (!a.viewport.frame_pump_armed or a.viewport.frame_pump_deadline_qpc <= now_qpc or a.viewport.frame_pump_deadline_qpc < a.viewport.sb_hold_until))
        {
            const rem_ticks = a.viewport.sb_hold_until - now_qpc;
            const rem_ms_u128 = (@as(u128, rem_ticks) * 1000 + @as(u128, freq) - 1) / @as(u128, freq);
            const rem_ms: u32 = @intCast(@min(@max(rem_ms_u128, 1), 1000));
            platform.setTimer(.{ .handle = hwnd }, .frame_pump, rem_ms);
            a.viewport.frame_pump_armed = true;
            a.viewport.frame_pump_deadline_qpc = a.viewport.sb_hold_until;
        }
    }
    const still_busy = vp.scroll_anim_active or vp.scroll_x_anim_active or
        a.viewport.hold_scroll_dir != .none or a.viewport.sb_dragging or
        a.viewport.sb_hold_until != 0 or a.viewport.sb_fade_active;
    if (!still_busy and a.viewport.frame_pump_armed) {
        a.viewport.frame_pump_armed = false;
        a.viewport.frame_pump_deadline_qpc = 0;
        platform.killTimer(.{ .handle = hwnd }, .frame_pump);
    }
    return request_paint;
}

/// WM_TIMER(.frame_pump) wakeup: drive hold-scroll fade/tween step and paint
/// synchronously when pixels changed.
pub fn update(a: *App) void {
    const hwnd = a.window.hwnd;
    if (!stepFrame(a)) return;
    platform.updateWindow(.{ .handle = hwnd });
    // The tween slid the content under the caret: keep a running IME
    // composition anchored to it (no-op unless the caret position moved).
    _ = @import("../paint.zig").syncImePos(a, false);
}
