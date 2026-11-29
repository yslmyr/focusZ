//! Thin re-export wrapper over `src/confirm_dialog.zig` (Wave 2 DAG decoupling):
//! the pure confirm-dialog state & types live at the leaf module so `app.zig`
//! and `paint/chrome.zig` never import `widgets/`. Existing widget callers
//! (`widgets/dialog.zig`, `deferred.zig`, tests) continue importing this file.
const std = @import("std");
const confirm_dialog = @import("../confirm_dialog.zig");
const input = @import("../input/input.zig");
const i18n = @import("../i18n.zig");

pub const Result = confirm_dialog.Result;
pub const Tone = confirm_dialog.Tone;
pub const Button = confirm_dialog.Button;

pub fn GenericConfirmDialog(comptime Details: type) type {
    return confirm_dialog.GenericConfirmDialog(Details);
}

pub const unsavedButtons = confirm_dialog.unsavedButtons;
pub const conflictButtons = confirm_dialog.conflictButtons;
pub const answerForKey = confirm_dialog.answerForKey;
pub const CloseDetails = confirm_dialog.CloseDetails;
pub const CloseDialog = confirm_dialog.CloseDialog;
pub const QuitDetails = confirm_dialog.QuitDetails;
pub const QuitDialog = confirm_dialog.QuitDialog;
pub const SaveConflictDetails = confirm_dialog.SaveConflictDetails;
pub const SaveConflictDialog = confirm_dialog.SaveConflictDialog;
pub const ActiveDialog = confirm_dialog.ActiveDialog;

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
