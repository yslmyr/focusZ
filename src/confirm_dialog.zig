//! Pure confirm-dialog state & types (Wave 2 DAG decoupling): depends only on
//! `std`, `input/input.zig`, and `i18n.zig`, so `app.zig` and `paint/chrome.zig`
//! never import `widgets/` (breaking the `paint/ <-> widgets/` directory cycle).
//! `widgets/confirm.zig` re-exports these types for existing widget callers.
const std = @import("std");
const input = @import("input/input.zig");
const i18n = @import("i18n.zig");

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
            return Details.buttons();
        }

        pub fn question() []const u8 {
            return Details.question();
        }

        /// The body line under the header (focus's `message`).
        pub fn message() []const u8 {
            return Details.message();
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
            if (self.focused_button_index >= Details.buttons().len) self.focused_button_index = 0;
        }

        pub fn focusPrevious(self: *Self) void {
            if (self.focused_button_index == 0) {
                self.focused_button_index = Details.buttons().len - 1;
            } else {
                self.focused_button_index -= 1;
            }
        }

        /// Enter: activate the focused button (focus: dialog_select_focused).
        pub fn selectFocused(self: *Self) bool {
            if (!self.isActive() or self.focused_button_index >= Details.buttons().len) return false;
            self.close(Details.buttons()[self.focused_button_index].result);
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
            if (answerForKey(Details.buttons(), ev.key)) |res| {
                self.close(res);
                return true;
            }
            return true;
        }

        /// TEXT_INPUT answer: control characters carry no answer.
        pub fn handleText(self: *Self, cp: u21) bool {
            if (!self.isActive()) return false;
            if (cp < 0x20 or cp == 0x7F) return true; // consumed, no answer
            const key: input.KeyCode = if (cp < 0x7F) input.KeyCode.fromAscii(@intCast(cp)) else .unknown;
            if (answerForKey(Details.buttons(), key)) |res| {
                self.close(res);
                return true;
            }
            return true;
        }
    };
}

fn makeUnsavedButtons(comptime l: i18n.Lang) [3]Button {
    return .{
        .{ .label = i18n.tFor(l, .b_save), .result = .ok_to_all, .tone = .warning, .key_codes = &.{ input.KeyCode.fromAscii('Y'), input.KeyCode.fromAscii('S'), input.KeyCode.fromAscii('A') } },
        .{ .label = i18n.tFor(l, .b_dont_save), .result = .no_to_all, .tone = .destructive, .key_codes = &.{ input.KeyCode.fromAscii('D'), input.KeyCode.fromAscii('N') } },
        .{ .label = i18n.tFor(l, .b_cancel), .result = .cancel, .tone = .neutral, .key_codes = &.{ .escape, input.KeyCode.fromAscii('C') } },
    };
}

const unsaved_buttons_en = makeUnsavedButtons(.en);
const unsaved_buttons_zh = makeUnsavedButtons(.zh);

pub fn unsavedButtons() []const Button {
    return switch (i18n.lang) {
        .en => &unsaved_buttons_en,
        .zh => &unsaved_buttons_zh,
    };
}

fn makeConflictButtons(comptime l: i18n.Lang) [2]Button {
    return .{
        .{ .label = i18n.tFor(l, .b_cancel), .result = .cancel, .tone = .neutral, .key_codes = &.{ .escape, input.KeyCode.fromAscii('C') } },
        .{ .label = i18n.tFor(l, .b_overwrite), .result = .ok_to_all, .tone = .destructive, .key_codes = &.{ input.KeyCode.fromAscii('Y'), input.KeyCode.fromAscii('O') } },
    };
}

const conflict_buttons_en = makeConflictButtons(.en);
const conflict_buttons_zh = makeConflictButtons(.zh);

pub fn conflictButtons() []const Button {
    return switch (i18n.lang) {
        .en => &conflict_buttons_en,
        .zh => &conflict_buttons_zh,
    };
}

/// The button (if any) whose key map contains `key`.
pub fn answerForKey(buttons: []const Button, key: input.KeyCode) ?Result {
    for (buttons) |b| {
        for (b.key_codes) |kc| {
            if (key == kc) return b.result;
        }
    }
    return null;
}

pub const CloseDetails = struct {
    pub fn question() []const u8 {
        return i18n.t(.d_close_question);
    }
    pub fn message() []const u8 {
        return i18n.t(.d_close_message);
    }
    pub fn buttons() []const Button {
        return unsavedButtons();
    }
};
pub const CloseDialog = GenericConfirmDialog(CloseDetails);

pub const QuitDetails = struct {
    pub fn question() []const u8 {
        return i18n.t(.d_quit_question);
    }
    pub fn message() []const u8 {
        return i18n.t(.d_quit_message);
    }
    pub fn buttons() []const Button {
        return unsavedButtons();
    }
};
pub const QuitDialog = GenericConfirmDialog(QuitDetails);

pub const SaveConflictDetails = struct {
    pub fn question() []const u8 {
        return i18n.t(.d_conflict_question);
    }
    pub fn message() []const u8 {
        return i18n.t(.d_conflict_message);
    }
    pub fn buttons() []const Button {
        return conflictButtons();
    }
};
pub const SaveConflictDialog = GenericConfirmDialog(SaveConflictDetails);

/// Which dialog is on screen (for paint + hit-testing).
pub const ActiveDialog = enum { none, close, quit, save_conflict };
