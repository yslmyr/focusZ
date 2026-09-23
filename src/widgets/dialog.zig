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

/// focus's button tones (UI_WARNING / UI_ERROR / UI_NEUTRAL): which theme
/// brush paints the button. Decouples the widget from renderer brushes.
pub const Tone = enum { warning, destructive, neutral };

/// focus's Generic_Confirm_Dialog_Button.
pub const Button = struct {
    label: []const u8,
    result: Result,
    tone: Tone,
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

        /// The body line under the header (focus's `message`).
        pub fn message() []const u8 {
            return Details.message;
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
            // Any other character is just consumed: focus's dialog answers
            // only through button key codes, and treating a stray letter as
            // Enter would make a random 'x' trigger the FOCUSED button (now
            // "Save" - it would save and quit).
            return true;
        }
    };
}

// ---- the editor's confirm dialogs ----------------

/// Close a buffer with unsaved changes (Ctrl+W on the dirty active buffer).
/// focus uses the SAME unsaved-buffers dialog for closing as for quitting
/// (draw.jai draw_unsaved_buffers_dialog): Save / Don't Save / Cancel.
pub const CloseDetails = struct {
    pub const question = "Unsaved file. Continue?";
    pub const message = "Please decide what to do with this file:";
    pub const buttons = &[_]Button{
        .{ .label = "Save", .result = .ok_to_all, .tone = .warning, .key_codes = &.{ input.KeyCode.fromAscii('Y'), input.KeyCode.fromAscii('S'), input.KeyCode.fromAscii('A') } },
        .{ .label = "Don't Save", .result = .no_to_all, .tone = .destructive, .key_codes = &.{ input.KeyCode.fromAscii('D'), input.KeyCode.fromAscii('N') } },
        .{ .label = "Cancel", .result = .cancel, .tone = .neutral, .key_codes = &.{ .escape, input.KeyCode.fromAscii('C') } },
    };
};
pub const CloseDialog = GenericConfirmDialog(CloseDetails);

/// Quit with unsaved changes (the X button / Alt+F4, adversarial review r2
/// P0-6). focus's unsaved-buffers wording and key map: Y/S/A save, D/N
/// discard, Escape/C cancel - drawn as a self-painted button dialog.
pub const QuitDetails = struct {
    pub const question = "Unsaved files. Continue?";
    pub const message = "Please decide what to do with the following files:";
    pub const buttons = &[_]Button{
        .{ .label = "Save", .result = .ok_to_all, .tone = .warning, .key_codes = &.{ input.KeyCode.fromAscii('Y'), input.KeyCode.fromAscii('S'), input.KeyCode.fromAscii('A') } },
        .{ .label = "Don't Save", .result = .no_to_all, .tone = .destructive, .key_codes = &.{ input.KeyCode.fromAscii('D'), input.KeyCode.fromAscii('N') } },
        .{ .label = "Cancel", .result = .cancel, .tone = .neutral, .key_codes = &.{ .escape, input.KeyCode.fromAscii('C') } },
    };
};
pub const QuitDialog = GenericConfirmDialog(QuitDetails);

/// Which dialog is on screen (for paint + hit-testing).
pub const ActiveDialog = enum { none, close, quit };

/// The dialog currently waiting for an answer, and its buttons.
pub fn activeDialog(a: *const App) ActiveDialog {
    if (a.quit_confirm.isActive()) return .quit;
    if (a.confirm.isActive()) return .close;
    return .none;
}

pub fn activeButtons(a: *const App) ?[]const Button {
    return switch (activeDialog(a)) {
        .quit => QuitDetails.buttons,
        .close => CloseDetails.buttons,
        .none => null,
    };
}

/// Host glue: one event while a confirm dialog is up.
pub fn handleEvent(a: *App, ev: input.Event) bool {
    const which = activeDialog(a);
    if (which == .none) return false;
    // Hover tracking (focus draw_button's hot state): hit-test the shared
    // layout on every move and light the button under the pointer. Change-
    // gated so wandering the message line costs no repaint.
    if (ev.kind == .mouse_move) {
        var hover: usize = std.math.maxInt(usize);
        if (@import("../paint.zig").confirmDialogLayout(a)) |lay| {
            const fx: f32 = @floatFromInt(ev.x);
            const fy: f32 = @floatFromInt(ev.y);
            for (lay.buttons[0..lay.count], 0..) |r, i| {
                if (fx >= r.x and fx < r.x + r.w and fy >= r.y and fy < r.y + r.h) {
                    hover = i;
                    break;
                }
            }
        }
        if (a.confirm_hover != hover) {
            a.confirm_hover = hover;
            @import("../paint.zig").invalidate(a, a.window.hwnd);
        }
        return true; // modal: moves feed the dialog only
    }
    // Buttons are clickable (focus draw_button answers on click; a click
    // OUTSIDE the box cancels - draw_generic_confirm_dialog's outside rule).
    if (ev.kind == .mouse_button) {
        if (ev.button == .mouse_left and ev.pressed) {
            if (@import("../paint.zig").confirmDialogLayout(a)) |lay| {
                const fx: f32 = @floatFromInt(ev.x);
                const fy: f32 = @floatFromInt(ev.y);
                var hit: ?Result = null;
                for (lay.buttons[0..lay.count], 0..) |r, i| {
                    if (fx >= r.x and fx < r.x + r.w and fy >= r.y and fy < r.y + r.h) {
                        hit = lay.results[i];
                        break;
                    }
                }
                const outside = fx < lay.box.x or fx >= lay.box.x + lay.box.w or
                    fy < lay.box.y or fy >= lay.box.y + lay.box.h;
                resolve(a, which, hit orelse (if (outside) Result.cancel else Result.pending));
            } else {
                resolve(a, which, .cancel); // not laid out (never painted): treat as outside
            }
        }
        return true; // modal: swallows the rest of the pointer stream
    }
    if (ev.kind == .text_input) {
        const r = if (which == .quit) blk: {
            _ = a.quit_confirm.handleText(ev.utf32);
            break :blk a.quit_confirm.result;
        } else blk: {
            _ = a.confirm.handleText(ev.utf32);
            break :blk a.confirm.result;
        };
        resolve(a, which, r);
        return true;
    }
    if (ev.kind != .keyboard) return true;
    const r = if (which == .quit) blk: {
        _ = a.quit_confirm.handleKey(ev);
        break :blk a.quit_confirm.result;
    } else blk: {
        _ = a.confirm.handleKey(ev);
        break :blk a.confirm.result;
    };
    resolve(a, which, r);
    return true;
}

/// Route an answer to the dialog that asked (quit vs close).
fn resolve(a: *App, which: ActiveDialog, result: ?Result) void {
    if (which == .quit) quitAnswered(a, result) else answer(a, result);
}

/// Apply the quit dialog's answer (focus's deferred quit: save-all first,
/// the discard skips saving, cancel withdraws). Re-entrant: saving runs the
/// quit gate again, so a cancelled/failed save re-asks instead of quitting.
fn quitAnswered(a: *App, result: ?Result) void {
    if (result == null or result.? == .pending) return;
    const r = result.?;
    a.quit_confirm.close(r);
    a.quit_pending = false;
    a.overlay.kind = .none;
    a.overlay.len = 0;
    switch (r) {
        .ok, .ok_to_all => saveAllDirtyForQuit(a),
        .no_to_all => finalQuit(a),
        else => @import("../paint.zig").invalidate(a, a.window.hwnd),
    }
}

/// Save every dirty buffer (untitled ones prompt for a path, exactly like
/// Ctrl+S), then run the quit gate again: all clean -> quit; anything still
/// dirty (a cancelled prompt, a failed save) -> the dialog re-arms.
fn saveAllDirtyForQuit(a: *App) void {
    const em = @import("../editor_manager.zig");
    const saved = a.workspace.active;
    var i: usize = 0;
    while (i < a.workspace.slots.items.len) : (i += 1) {
        if (!a.workspace.slots.items[i].editor.dirty) continue;
        em.activateBuffer(a, i); // switches buffer/editor too - saveFile must see THIS buffer
        em.saveFileNotify(a);
    }
    if (a.workspace.active != saved) em.activateBuffer(a, saved);
    requestQuit(a);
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
    @import("../render.zig").trace("requestQuit: already_active={}", .{a.quit_confirm.isActive()});
    for (a.workspace.slots.items) |slot| {
        if (slot.editor.dirty) {
            a.quit_pending = true;
            a.quit_confirm.show();
            a.confirm_hover = std.math.maxInt(usize); // fresh dialog: no stale hover
            // The dialog is its own surface now: any open command-bar overlay
            // comes down (focus closes its overlays for a modal dialog).
            @import("../overlay.zig").closeOverlay(a);
            a.window.last_input_tick = platform.nowTicks();
            // SYNCHRONOUS paint: the user report (2026-09-22) was that the
            // confirm never showed on the FIRST quit attempt - a queued
            // WM_PAINT can sit behind caption-button tracking on the real
            // X-button path. UpdateWindow bypasses the queue entirely.
            @import("../paint.zig").invalidateNow(a, a.window.hwnd);
            @import("../render.zig").trace("requestQuit: armed + invalidateNow done", .{});
            return;
        }
    }
    finalQuit(a);
}

/// Apply the close-buffer answer (focus's unsaved dialog on Ctrl+W):
/// Save saves then closes, Don't Save closes discarding, Cancel withdraws.
/// A save that was cancelled or failed leaves the buffer open.
fn answer(a: *App, result: ?Result) void {
    if (result == null or result.? == .pending) return;
    const r = result.?;
    const hwnd = a.window.hwnd;
    a.confirm.close(r);
    a.overlay.kind = .none;
    a.overlay.len = 0;
    a.confirm_hover = std.math.maxInt(usize);
    const em = @import("../editor_manager.zig");
    switch (r) {
        .ok, .ok_to_all => {
            em.saveFileNotify(a);
            if (!a.workspace.editor.dirty) {
                em.closeBuffer(a, hwnd);
            } else {
                @import("../paint.zig").invalidate(a, hwnd);
            }
        },
        .no_to_all => em.closeBuffer(a, hwnd),
        else => @import("../paint.zig").invalidate(a, hwnd),
    }
}

/// Open the close confirm (the ONLY way the dialog becomes visible).
pub fn openClose(a: *App) void {
    a.confirm.show();
    a.confirm_hover = std.math.maxInt(usize); // fresh dialog: no stale hover
    @import("../overlay.zig").closeOverlay(a);
    a.window.last_input_tick = platform.nowTicks();
    @import("../paint.zig").invalidateNow(a, a.window.hwnd);
}
