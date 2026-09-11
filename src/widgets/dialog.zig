//! Generic confirm dialog (plan 4.3, focus's src/widgets/generic_confirm_dialog.jai):
//! a question with N buttons, each carrying the key codes that answer it and
//! the result that answer maps to. The dialog is deliberately dumb - it turns
//! events into a `Result` and the host decides what that means.
//!
//! focus's contract is kept: Enter activates the FOCUSED button (index 0), Tab
//! / Shift-Tab move the focus, and a button's key codes answer directly. The
//! close-unsaved-changes confirm lists Cancel FIRST, so Enter still takes the
//! safe choice, and the Ctrl+W echo (a control character) never answers.
const std = @import("std");
const input = @import("../input/input.zig");
const app_mod = @import("../app.zig");
const platform = @import("../platform/mod.zig");

const App = app_mod.App;

/// focus's Generic_Confirm_Dialog_Result.
pub const Result = enum { uninitiated, pending, ok, ok_to_all, no_to_all, cancel };

/// focus's Generic_Confirm_Dialog_Button.
pub const Button = struct {
    label: []const u8,
    result: Result,
    key_codes: []const input.KeyCode,
};

pub fn GenericConfirmDialog(comptime Details: type) type {
    return struct {
        const Self = @This();

        result: Result = .uninitiated,
        focused_button_index: usize = 0,

        pub fn buttons() []const Button {
            return Details.buttons;
        }

        pub fn question() []const u8 {
            return Details.question;
        }

        /// Is the dialog on screen and waiting for an answer?
        pub fn isActive(self: *const Self) bool {
            return self.result == .pending;
        }

        pub fn show(self: *Self) void {
            self.result = .pending;
            self.focused_button_index = 0;
        }

        pub fn close(self: *Self, result: Result) void {
            self.result = result;
            self.focused_button_index = 0;
        }

        pub fn focusNext(self: *Self) void {
            self.focused_button_index += 1;
            if (self.focused_button_index >= Details.buttons.len) self.focused_button_index = 0;
        }

        pub fn focusPrevious(self: *Self) void {
            if (self.focused_button_index == 0) {
                self.focused_button_index = Details.buttons.len - 1;
            } else {
                self.focused_button_index -= 1;
            }
        }

        /// Enter: activate the focused button (focus: dialog_select_focused).
        pub fn selectFocused(self: *Self) bool {
            if (!self.isActive() or self.focused_button_index >= Details.buttons.len) return false;
            self.close(Details.buttons[self.focused_button_index].result);
            return true;
        }

        /// Keyboard answer. Returns true when the dialog consumed the key.
        pub fn handleKey(self: *Self, ev: input.Event) bool {
            if (!self.isActive()) return false;
            if (ev.kind != .keyboard or !ev.pressed) return false;
            switch (ev.key) {
                .tab => {
                    if (ev.mods.shift) self.focusPrevious() else self.focusNext();
                    return true;
                },
                .enter => return self.selectFocused(),
                .escape => {
                    self.close(.cancel);
                    return true;
                },
                else => {},
            }
            for (Details.buttons) |b| {
                for (b.key_codes) |kc| {
                    if (ev.key == kc) {
                        self.close(b.result);
                        return true;
                    }
                }
            }
            // While the dialog is up every key belongs to it (focus: the
            // active widget owns the keyboard): swallowing the rest keeps the
            // editor from reacting behind the modal.
            return true;
        }

        /// TEXT_INPUT answer: control characters carry no answer (the Ctrl+W
        /// echo 0x17 right after the dialog opens must not close anything).
        pub fn handleText(self: *Self, cp: u21) bool {
            if (!self.isActive()) return false;
            if (cp < 0x20 or cp == 0x7F) return true; // consumed, no answer
            const key: input.KeyCode = if (cp < 0x7F) input.KeyCode.fromAscii(@intCast(cp)) else .unknown;
            for (Details.buttons) |b| {
                for (b.key_codes) |kc| {
                    if (key == kc) {
                        self.close(b.result);
                        return true;
                    }
                }
            }
            // Any other character takes the safe answer (the focused one).
            return self.selectFocused();
        }
    };
}

// ---- the editor's confirm dialogs ----------------

/// Close a buffer with unsaved changes (Ctrl+W on the dirty active buffer).
pub const CloseDetails = struct {
    pub const question = "Unsaved changes. Close anyway? (Y/N)";
    pub const buttons = &[_]Button{
        // FIRST button = the focused one = Enter's answer = the safe choice
        .{ .label = "Cancel", .result = .cancel, .key_codes = &.{ .escape, input.KeyCode.fromAscii('N') } },
        .{ .label = "Close", .result = .ok, .key_codes = &.{input.KeyCode.fromAscii('Y')} },
    };
};
pub const CloseDialog = GenericConfirmDialog(CloseDetails);

/// Quit with unsaved changes (the X button / Alt+F4, adversarial review r2
/// P0-6): Y discards and quits, N/Escape withdraws the quit.
pub const QuitDetails = struct {
    pub const question = "Unsaved changes. Quit anyway? (Y/N)";
    pub const buttons = &[_]Button{
        // FIRST button = the focused one = Enter's answer = the safe choice
        .{ .label = "Cancel", .result = .cancel, .key_codes = &.{ .escape, input.KeyCode.fromAscii('N') } },
        .{ .label = "Quit", .result = .ok, .key_codes = &.{input.KeyCode.fromAscii('Y')} },
    };
};
pub const QuitDialog = GenericConfirmDialog(QuitDetails);

/// Host glue: one key event while the close confirm is up.
pub fn handleEvent(a: *App, ev: input.Event) bool {
    if (a.quit_confirm.isActive()) return quitHandleEvent(a, ev);
    if (!a.confirm.isActive()) return false;
    if (ev.kind == .text_input) {
        _ = a.confirm.handleText(ev.utf32);
        answer(a, a.confirm.result);
        return true;
    }
    if (ev.kind != .keyboard) return true; // modal: swallows pointer events too
    _ = a.confirm.handleKey(ev);
    answer(a, a.confirm.result);
    return true;
}

/// Same glue for the quit variant: the answer either tears the app down or
/// withdraws the pending quit.
fn quitHandleEvent(a: *App, ev: input.Event) bool {
    if (ev.kind == .text_input) {
        _ = a.quit_confirm.handleText(ev.utf32);
        quitAnswered(a, a.quit_confirm.result);
        return true;
    }
    if (ev.kind != .keyboard) return true;
    _ = a.quit_confirm.handleKey(ev);
    quitAnswered(a, a.quit_confirm.result);
    return true;
}

/// Apply the quit dialog's answer. ok = discard and quit; anything pending
/// keeps waiting; cancel withdraws the quit and keeps the session.
fn quitAnswered(a: *App, result: ?Result) void {
    if (result == null or result.? == .pending) return;
    const quit = result.? == .ok;
    a.quit_confirm.close(result.?);
    a.quit_pending = false;
    a.overlay.kind = .none;
    a.overlay.len = 0;
    if (!quit) {
        @import("../paint.zig").invalidate(a, a.window.hwnd);
        return;
    }
    finalQuit(a);
}

/// The ONE place a quit may proceed (adversarial review r2, P0-6): every
/// path (X button's WM_CLOSE, Alt+F4's .quit action, the dialog's Y) funnels
/// here, and teardown always happens through DestroyWindow -> WM_DESTROY so
/// shutdownBuild / saveSession / destroyBackBuffer / cleanupGlobals cannot
/// be skipped the way a raw PostQuitMessage did.
pub fn finalQuit(a: *App) void {
    a.quit_pending = false;
    if (a.window.hwnd) |h| {
        platform.destroyWindowRaw(h);
    }
    // No window (unit tests): nothing to destroy; the caller's session
    // simply carries on.
}

/// Entry point for every quit request. Dirty buffers get the confirm first.
pub fn requestQuit(a: *App) void {
    for (a.workspace.editors.items) |ed| {
        if (ed.dirty) {
            a.quit_pending = true;
            a.quit_confirm.show();
            @import("../overlay.zig").openOverlay(a, .confirm);
            a.window.last_input_tick = platform.nowTicks();
            return;
        }
    }
    finalQuit(a);
}

/// Apply the answer: only the focused/safe path keeps the buffer.
fn answer(a: *App, result: ?Result) void {
    if (result == null or result.? == .pending) return;
    const close_anyway = result.? != .cancel and result.? != .uninitiated;
    const hwnd = a.window.hwnd;
    a.confirm.close(result.?);
    a.overlay.kind = .none;
    a.overlay.len = 0;
    if (close_anyway) {
        @import("../editor_manager.zig").closeBuffer(a, hwnd);
    } else {
        @import("../paint.zig").invalidate(a, hwnd);
    }
}

/// Open the close confirm (the ONLY way the dialog becomes visible).
pub fn openClose(a: *App) void {
    a.confirm.show();
    @import("../overlay.zig").openOverlay(a, .confirm);
    a.window.last_input_tick = platform.nowTicks();
}
