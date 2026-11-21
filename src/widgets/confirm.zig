//! Pure confirm-dialog state (architecture review 2026-09-26, A5): the
//! generic widget's types and answer logic with NO app import, so App can
//! aggregate `confirm`/`quit_confirm` while depending only on types. The
//! App-coupled orchestration (requestQuit / the answer routing / pointer
//! handling against the painted layout) lives in widgets/dialog.zig, which
//! imports this file and re-exports it.
const std = @import("std");
const input = @import("../input/input.zig");
const i18n = @import("../i18n.zig");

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
            if (answerForKey(Details.buttons(), key)) |res| {
                self.close(res);
                return true;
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

/// The shared Y/S/A | D/N | Esc/C answer map (focus draw_unsaved_buffers_
/// dialog): Close and Quit dialogs use the SAME buttons — the two copies
/// drifted is how key handling bugs would hide (architecture review
/// 2026-09-26, B5).
/// Comptime localized button tables: the logic fields (result/tone/key_codes)
/// are fixed and key codes stay English-letter based in both languages;
/// unsavedButtons() / conflictButtons() select the slice from `i18n.lang`.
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

/// Temporary deprecated no-op stub kept until callers are removed after merge;
/// unsavedButtons() and conflictButtons() now switch directly on `i18n.lang`.
pub fn refreshLabels() void {}

/// The button (if any) whose key map contains `key`.
pub fn answerForKey(buttons: []const Button, key: input.KeyCode) ?Result {
    for (buttons) |b| {
        for (b.key_codes) |kc| {
            if (key == kc) return b.result;
        }
    }
    return null;
}

/// Close a buffer with unsaved changes (Ctrl+W on the dirty active buffer).
/// focus uses the SAME unsaved-buffers dialog for closing as for quitting
/// (draw.jai draw_unsaved_buffers_dialog): Save / Don't Save / Cancel.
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

/// Quit with unsaved changes (the X button / Alt+F4, adversarial review r2
/// P0-6). focus's unsaved-buffers wording and key map: Y/S/A save, D/N
/// discard, Escape/C cancel - drawn as a self-painted button dialog.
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

/// File changed on disk since it was loaded: saving would silently replace
/// the external modification with the buffer (rectification re-review #11).
/// Overwrite is the explicit choice; Cancel drops back to the editor with
/// the buffer untouched (still dirty, so a pending quit re-asks).
pub const SaveConflictDetails = struct {
    pub fn question() []const u8 {
        return i18n.t(.d_conflict_question);
    }
    pub fn message() []const u8 {
        return i18n.t(.d_conflict_message);
    }
    // Cancel FIRST: focused_button_index starts at 0, so Enter must
    // reflexively answer the SAFE option — mirroring unsavedButtons, where
    // the destructive tone is never the default (fixes-recheck P2 #10).
    pub fn buttons() []const Button {
        return conflictButtons();
    }
};
pub const SaveConflictDialog = GenericConfirmDialog(SaveConflictDetails);

/// Which dialog is on screen (for paint + hit-testing).
pub const ActiveDialog = enum { none, close, quit, save_conflict };

test "confirm button tables switch dynamically with i18n.lang" {
    const prev_lang = i18n.lang;
    defer i18n.lang = prev_lang;

    i18n.lang = .en;
    const ub_en = unsavedButtons();
    try std.testing.expectEqual(@as(usize, 3), ub_en.len);
    try std.testing.expectEqualStrings(i18n.tFor(.en, .b_save), ub_en[0].label);
    try std.testing.expectEqualStrings(i18n.tFor(.en, .b_dont_save), ub_en[1].label);
    try std.testing.expectEqualStrings(i18n.tFor(.en, .b_cancel), ub_en[2].label);
    const cb_en = conflictButtons();
    try std.testing.expectEqual(@as(usize, 2), cb_en.len);
    try std.testing.expectEqualStrings(i18n.tFor(.en, .b_cancel), cb_en[0].label);
    try std.testing.expectEqualStrings(i18n.tFor(.en, .b_overwrite), cb_en[1].label);

    i18n.lang = .zh;
    const ub_zh = unsavedButtons();
    try std.testing.expectEqual(@as(usize, 3), ub_zh.len);
    try std.testing.expectEqualStrings(i18n.tFor(.zh, .b_save), ub_zh[0].label);
    try std.testing.expectEqualStrings(i18n.tFor(.zh, .b_dont_save), ub_zh[1].label);
    try std.testing.expectEqualStrings(i18n.tFor(.zh, .b_cancel), ub_zh[2].label);
    const cb_zh = conflictButtons();
    try std.testing.expectEqual(@as(usize, 2), cb_zh.len);
    try std.testing.expectEqualStrings(i18n.tFor(.zh, .b_cancel), cb_zh[0].label);
    try std.testing.expectEqualStrings(i18n.tFor(.zh, .b_overwrite), cb_zh[1].label);
    try std.testing.expectEqual(Result.ok_to_all, answerForKey(ub_zh, input.KeyCode.fromAscii('S')).?);
    try std.testing.expectEqual(Result.cancel, answerForKey(cb_zh, .escape).?);
}
