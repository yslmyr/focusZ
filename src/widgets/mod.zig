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
    if (widget_before != .editors and a.keymap.chord != .none) a.keymap.chord = .none;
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
                    lsp.acceptCompletion(a, a.window.hwnd);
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

/// Keyboard: the focus key table (config bindings -> chord -> defaults).
/// The legacy VK fall-through switch that used to sit after it is gone
/// (architecture review 2026-09-26, A4): its live branches moved into
/// keymap.editors_defaults as declarative rows, so an unmatched
/// non-system key is simply not ours.
fn keyEvent(a: *App, ev: input_mod.Event) bool {
    // A release never runs a command; it only carries the modifier state
    // change into the frame.
    if (!ev.pressed) return false;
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

/// Per-frame widget maintenance, driven by the frame-pump timer: advance the
/// scroll tween and the scrollbar fade, or stop the timer when nothing
/// animates (focus runs a continuous vsynced loop; the port approximates it
/// with a 10ms timer + a synchronous UpdateWindow, so bursts of input can
/// neither starve nor clump frames).
pub fn update(a: *App) void {
    const hwnd = a.window.hwnd;
    const busy = a.workspace.editor.viewport.scroll_anim_active or a.viewport.sb_dragging or
        a.viewport.sb_hold_until != 0 or a.viewport.sb_fade_active;
    if (!busy) {
        platform.killTimer(.{ .handle = hwnd }, .frame_pump);
        return;
    }
    // The tick that LANDS the tween must paint too. Once scroll_anim_active
    // goes false the code below takes the "scrollbar hold" early return, so the
    // final position never reached the screen: the window kept showing the last
    // fractional frame until an unrelated full repaint (a focus loss, an
    // exposure) drew the truth — the other half of the 2026-09-10 "last line
    // disappears on blur" report.
    const was_animating = a.workspace.editor.viewport.scroll_anim_active;
    _ = viewport.updateScrollTween(a);
    if (a.workspace.editor.viewport.scroll_anim_active or was_animating or a.viewport.sb_dragging) {
        @import("../paint.zig").invalidateScroll(a, hwnd); // content moved: incremental
    } else if (viewport.sbPaintNeeded(a)) {
        @import("../paint.zig").invalidateScrollbar(a, hwnd); // just the fade walking
    } else {
        // The scrollbar is in its post-scroll HOLD (or fully faded): no pixel
        // can change before the hold expires, so skip the paint instead of
        // burning a vsync-blocked frame every 10ms. The timer stays armed -
        // sbPaintNeeded above is what notices the expiry and starts the fade.
        return;
    }
    platform.updateWindow(.{ .handle = hwnd });
    // The tween slid the content under the caret: keep a running IME
    // composition anchored to it (no-op unless the caret position moved).
    _ = @import("../paint.zig").syncImePos(a, false);
}
