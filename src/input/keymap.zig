//! Key tables + the chord state machine (plan 4.2.3), mirroring focus's
//! src/keymap.jai: Key_Combo { key_code, mods, ignore } and
//! Key_Mapping { key_sequence, action }, reduced to single-combo mappings plus
//! the explicit chord prefixes focusZ already had (Ctrl+Alt+W/S/X/D).
//!
//! Layering: this file lives in the event layer, so it imports NO app.zig /
//! paint.zig / widgets (tools/check_layers.ps1 hard-C). The user bindings from
//! focus-config are therefore handed in as slices ON the Keymap value
//! (App.keymap) instead of being read through a *App parameter:
//! mapEventToAction is a pure function of (keymap, scope, event) - no OS call,
//! no window, no rendering, fully unit-testable without a message pump.
//!
//! The default tables are data (KeyMapping rows), not branches. Only the
//! "no modifiers" rows ignore Shift (focus's unmodified table: Shift+Enter
//! still opens the entry, Shift+F11 still toggles fullscreen); every other row
//! matches its modifier set exactly, which is what keeps Ctrl+Shift+W (close
//! pane) and Ctrl+W (close editor) apart.
const std = @import("std");
const event = @import("event.zig");
const commands = @import("../commands.zig");

pub const KeyCode = event.KeyCode;
pub const Mods = event.Mods;
pub const Event = event.Event;

/// Which component gets an event first (focus splits its keymaps the same way:
/// editors / open_file_dialog / search_dialog / build).
pub const Scope = enum { editors, build, palette, dialog };

/// One key combination. `key` addresses the OS-neutral KeyCode, `vk` the raw
/// virtual key (user bindings from focus-config are spelled in VK_* terms); a
/// combo with vk != 0 matches on vk, otherwise on key.
pub const KeyCombo = struct {
    key: KeyCode = .unknown,
    vk: u32 = 0,
    ctrl: bool = false,
    alt: bool = false,
    shift: bool = false,
    /// The Shift bit is not part of the match (focus's default table for
    /// unmodified keys: Shift+Enter still opens the entry).
    shift_agnostic: bool = false,
};

/// focus's Key_Mapping: one combo -> one command.
pub const KeyMapping = struct {
    combo: KeyCombo,
    action: commands.CommandId,
};

/// Chord prefixes (Ctrl+Alt+W/S/X/D): the prefix runs no command itself, it
/// arms the state machine and the NEXT key resolves it.
pub const ChordPrefix = enum { none, close_pane, move_editor, split, duplicate };

/// One `[[keymap]]` line from focus-config (config.zig aliases this type, so
/// the parsed list needs no conversion). Matched on the raw virtual key with
/// all three modifiers exact, newest binding first.
pub const UserBinding = struct {
    vk: u32,
    ctrl: bool = false,
    shift: bool = false,
    alt: bool = false,
    action: commands.CommandId,
};

/// A `key_binding:` inside `[[build commands]]` (build.zig aliases this type):
/// the bound build command runs directly instead of a CommandId.
pub const BuildBinding = struct {
    combo: KeyCombo,
    index: usize,
};

/// What one event resolved to. `consumed` mirrors the old
/// `focusKeymap(...) bool` contract (the key must not reach the legacy
/// fall-through switch); `chord` is the state machine's next state.
pub const Decision = struct {
    action: ?commands.CommandId = null,
    build_index: ?usize = null,
    chord: ChordPrefix = .none,
    consumed: bool = false,
};

// ---- table constructors (kept tiny so a binding reads as one row) ----

fn plain(key: KeyCode, action: commands.CommandId) KeyMapping {
    return .{ .combo = .{ .key = key, .shift_agnostic = true }, .action = action };
}
fn ctrl(key: KeyCode, action: commands.CommandId) KeyMapping {
    return .{ .combo = .{ .key = key, .ctrl = true }, .action = action };
}
fn ctrlShift(key: KeyCode, action: commands.CommandId) KeyMapping {
    return .{ .combo = .{ .key = key, .ctrl = true, .shift = true }, .action = action };
}
fn alt(key: KeyCode, action: commands.CommandId) KeyMapping {
    return .{ .combo = .{ .key = key, .alt = true }, .action = action };
}
fn altShift(key: KeyCode, action: commands.CommandId) KeyMapping {
    return .{ .combo = .{ .key = key, .alt = true, .shift = true }, .action = action };
}
fn ctrlAlt(key: KeyCode, action: commands.CommandId) KeyMapping {
    return .{ .combo = .{ .key = key, .ctrl = true, .alt = true }, .action = action };
}
fn ctrlAltShift(key: KeyCode, action: commands.CommandId) KeyMapping {
    return .{ .combo = .{ .key = key, .ctrl = true, .alt = true, .shift = true }, .action = action };
}

/// Ctrl+Alt+<letter> prefixes: armed, never executed directly.
const ChordArm = struct { combo: KeyCombo, chord: ChordPrefix };
const chord_arms = [_]ChordArm{
    .{ .combo = .{ .key = KeyCode.fromAscii('W'), .ctrl = true, .alt = true }, .chord = .close_pane },
    .{ .combo = .{ .key = KeyCode.fromAscii('S'), .ctrl = true, .alt = true }, .chord = .move_editor },
    .{ .combo = .{ .key = KeyCode.fromAscii('X'), .ctrl = true, .alt = true }, .chord = .split },
    .{ .combo = .{ .key = KeyCode.fromAscii('D'), .ctrl = true, .alt = true }, .chord = .duplicate },
};

fn chordAction(prefix: ChordPrefix, key: KeyCode) ?commands.CommandId {
    return switch (prefix) {
        .close_pane => switch (key) {
            .arrow_left => .close_left_pane,
            .arrow_right => .close_right_pane,
            .arrow_up => .close_top_pane,
            .arrow_down => .close_bottom_pane,
            else => null,
        },
        .move_editor => switch (key) {
            .arrow_left => .move_editor_left,
            .arrow_right => .move_editor_right,
            .arrow_up => .move_editor_top,
            .arrow_down => .move_editor_bottom,
            .enter => .keep_editor,
            else => null,
        },
        .split => switch (key) {
            .arrow_left => .split_left,
            .arrow_right => .split_right,
            .arrow_up => .split_top,
            .arrow_down => .split_bottom,
            else => null,
        },
        .duplicate => switch (key) {
            .arrow_left => .duplicate_editor_left,
            .arrow_right => .duplicate_editor_right,
            .arrow_up => .duplicate_editor_top,
            .arrow_down => .duplicate_editor_bottom,
            else => null,
        },
        .none => null,
    };
}

// ---- default tables ----

/// The editors scope: focus's config/default.focus-config keymap. Order matters
/// only for Shift+F8 (must beat the Shift-agnostic plain F8 row).
pub const editors_defaults = [_]KeyMapping{
    // Ctrl+Alt+Shift+Arrows: VS Code column box selection
    ctrlAltShift(.arrow_left, .column_select_left),
    ctrlAltShift(.arrow_right, .column_select_right),
    ctrlAltShift(.arrow_up, .column_select_up),
    ctrlAltShift(.arrow_down, .column_select_down),
    // Ctrl+Alt: project / occurrences / multi-cursor / viewport scroll / new instance
    ctrlAlt(@as(KeyCode, @fromBackingInt(@intCast('P'))), .switch_to_project),
    ctrlAlt(@as(KeyCode, @fromBackingInt(@intCast('A'))), .select_all_occurrences),
    ctrlAlt(.arrow_up, .create_cursor_above),
    ctrlAlt(.arrow_down, .create_cursor_below),
    ctrlAlt(.arrow_left, .scroll_viewport_left),
    ctrlAlt(.arrow_right, .scroll_viewport_right),
    ctrlAlt(@as(KeyCode, @fromBackingInt(@intCast('N'))), .open_another_editor_instance),
    // Ctrl+Shift
    ctrlShift(@as(KeyCode, @fromBackingInt(@intCast('Z'))), .redo),
    ctrlShift(@as(KeyCode, @fromBackingInt(@intCast('S'))), .save_as),
    ctrlShift(@as(KeyCode, @fromBackingInt(@intCast('F'))), .search_in_project),
    ctrlShift(@as(KeyCode, @fromBackingInt(@intCast('D'))), .duplicate_lines),
    ctrlShift(@as(KeyCode, @fromBackingInt(@intCast('J'))), .join_lines_no_spaces_in_between),
    ctrlShift(@as(KeyCode, @fromBackingInt(@intCast('K'))), .delete_line),
    ctrlShift(@as(KeyCode, @fromBackingInt(@intCast('A'))), .select_all_occurrences),
    ctrlShift(@as(KeyCode, @fromBackingInt(@intCast('O'))), .navigate_to_file_from_root),
    ctrlShift(@as(KeyCode, @fromBackingInt(@intCast('P'))), .show_commands),
    ctrlShift(@as(KeyCode, @fromBackingInt(@intCast('W'))), .close_pane),
    ctrlShift(@as(KeyCode, @fromBackingInt(@intCast('L'))), .select_all_occurrences),
    ctrlShift(@as(KeyCode, @fromBackingInt(@intCast('T'))), .reopen_closed_editor),
    ctrlShift(@as(KeyCode, @fromBackingInt(@intCast('N'))), .create_new_file_in_side_pane),
    ctrlShift(.oem_comma, .duplicate_editor),
    ctrlShift(.enter, .new_line_above_without_breaking),
    ctrlShift(.tab, .focus_previous_ui_element),
    // Ctrl
    ctrl(@as(KeyCode, @fromBackingInt(@intCast('X'))), .cut),
    ctrl(@as(KeyCode, @fromBackingInt(@intCast('C'))), .copy),
    ctrl(@as(KeyCode, @fromBackingInt(@intCast('V'))), .paste),
    ctrl(@as(KeyCode, @fromBackingInt(@intCast('Z'))), .undo),
    ctrl(@as(KeyCode, @fromBackingInt(@intCast('Y'))), .move_selection_to_next_word),
    ctrl(@as(KeyCode, @fromBackingInt(@intCast('A'))), .select_all),
    ctrl(@as(KeyCode, @fromBackingInt(@intCast('S'))), .save),
    ctrl(@as(KeyCode, @fromBackingInt(@intCast('W'))), .close_editor),
    ctrl(@as(KeyCode, @fromBackingInt(@intCast('K'))), .cut_to_end_of_line),
    ctrl(@as(KeyCode, @fromBackingInt(@intCast('D'))), .select_word_or_create_another_cursor),
    ctrl(@as(KeyCode, @fromBackingInt(@intCast('R'))), .revert_select_word_or_create_another_cursor),
    ctrl(@as(KeyCode, @fromBackingInt(@intCast('F'))), .search_in_buffer),
    ctrl(@as(KeyCode, @fromBackingInt(@intCast('H'))), .replace_in_buffer),
    ctrl(@as(KeyCode, @fromBackingInt(@intCast('G'))), .go_to_line),
    ctrl(@as(KeyCode, @fromBackingInt(@intCast('P'))), .open_file_by_name),
    ctrl(@as(KeyCode, @fromBackingInt(@intCast('O'))), .navigate_to_file),
    ctrl(@as(KeyCode, @fromBackingInt(@intCast('N'))), .create_new_file),
    ctrl(@as(KeyCode, @fromBackingInt(@intCast('J'))), .join_lines),
    ctrl(@as(KeyCode, @fromBackingInt(@intCast('U'))), .cursor_undo),
    ctrl(@as(KeyCode, @fromBackingInt(@intCast('L'))), .select_line),
    ctrl(@as(KeyCode, @fromBackingInt(@intCast('M'))), .jump_to_matching_bracket),
    ctrl(@as(KeyCode, @fromBackingInt(@intCast('B'))), .toggle_build_panel),
    ctrl(@as(KeyCode, @fromBackingInt(@intCast('T'))), .reopen_closed_editor),
    ctrl(.oem_2, .toggle_comment),
    ctrl(.oem_4, .unindent),
    ctrl(.oem_6, .indent),
    ctrl(.oem_plus, .increase_font_size),
    ctrl(.oem_minus, .decrease_font_size),
    ctrl(@as(KeyCode, @fromBackingInt(@intCast('0'))), .reset_font_size_to_default),
    ctrl(@as(KeyCode, @fromBackingInt(@intCast('1'))), .switch_to_pane_1),
    ctrl(@as(KeyCode, @fromBackingInt(@intCast('2'))), .switch_to_pane_2),
    ctrl(@as(KeyCode, @fromBackingInt(@intCast('3'))), .switch_to_pane_3),
    ctrl(@as(KeyCode, @fromBackingInt(@intCast('4'))), .switch_to_pane_4),
    ctrl(.home, .jump_to_file_start),
    ctrl(.end, .jump_to_file_end),
    ctrl(.tab, .switch_between_open_files),
    ctrl(.page_up, .go_to_previous_buffer),
    ctrl(.page_down, .go_to_next_buffer),
    ctrl(.backspace, .delete_left_by_character_type_fast),
    ctrl(.delete, .delete_right_by_character_type_fast),
    ctrl(.enter, .new_line_below_without_breaking),
    // Alt+Shift
    altShift(@as(KeyCode, @fromBackingInt(@intCast('A'))), .toggle_block_comment),
    altShift(@as(KeyCode, @fromBackingInt(@intCast('I'))), .add_cursors_to_line_ends),
    altShift(@as(KeyCode, @fromBackingInt(@intCast('L'))), .toggle_line_numbers),
    altShift(.arrow_up, .create_cursor_above),
    altShift(.arrow_down, .create_cursor_below),
    altShift(@as(KeyCode, @fromBackingInt(@intCast('W'))), .close_other_panes),
    altShift(@as(KeyCode, @fromBackingInt(@intCast('N'))), .open_another_editor_instance),
    // Alt
    alt(.arrow_up, .move_selected_lines_up),
    alt(.arrow_down, .move_selected_lines_down),
    alt(@as(KeyCode, @fromBackingInt(@intCast('X'))), .show_commands),
    alt(@as(KeyCode, @fromBackingInt(@intCast('F'))), .search_in_buffer_dropdown_mode),
    alt(.f4, .quit),
    alt(@as(KeyCode, @fromBackingInt(@intCast('A'))), .align_cursors),
    alt(@as(KeyCode, @fromBackingInt(@intCast('V'))), .move_cursor_to_viewport_center),
    alt(@as(KeyCode, @fromBackingInt(@intCast('Z'))), .toggle_line_wrap),
    alt(@as(KeyCode, @fromBackingInt(@intCast('K'))), .scroll_viewport_up),
    alt(@as(KeyCode, @fromBackingInt(@intCast('J'))), .scroll_viewport_down),
    alt(@as(KeyCode, @fromBackingInt(@intCast('E'))), .scroll_viewport_up_fast),
    alt(@as(KeyCode, @fromBackingInt(@intCast('D'))), .scroll_viewport_down_fast),
    alt(@as(KeyCode, @fromBackingInt(@intCast('H'))), .scroll_viewport_left),
    alt(@as(KeyCode, @fromBackingInt(@intCast('L'))), .scroll_viewport_right),
    alt(.page_up, .scroll_viewport_up_fast),
    alt(.page_down, .scroll_viewport_down_fast),
    alt(.oem_minus, .cursor_go_back),
    alt(.oem_plus, .cursor_go_forward),
    // no modifiers (Shift deliberately ignored, except Shift+F8 / Shift+Tab first)
    .{ .combo = .{ .key = .f8, .shift = true }, .action = .go_to_previous_build_error },
    .{ .combo = .{ .key = .tab, .shift = true }, .action = .unindent },
    plain(.f11, .toggle_fullscreen),
    plain(.f8, .go_to_next_build_error),
    // LSP: goto definition + manual completion trigger. commands.zig's
    // hotkey strings are palette display metadata — the binding lives here;
    // without these rows F12/Ctrl+Space were dead keys (live-chased).
    plain(.f12, .lsp_goto_definition),
    ctrl(.space, .lsp_completion_trigger),
    // focus: "Enter  break_line" (config/default.focus-config). open_entry
    // here consumed Enter before legacyKeySwitch's VK_RETURN branch (the only
    // newline path) while doing nothing outside the files overlay - the
    // editor could not break a line at all (adversarial review r2, 0.1).
    plain(.enter, .break_line),
    plain(.tab, .indent_or_go_to_next_tabstop),
    plain(.delete, .delete_right_char),
    // Plain arrows: the keymap never bound them, so they fell through to the
    // legacy VK switch — two dispatch paths for the same key, and the
    // wrap-aware visual Up/Down only existed on the legacy side via a
    // different function. Route them through the action so there is one
    // implementation (architecture review 2026-09-26, A4).
    plain(.arrow_up, .move_up),
    plain(.arrow_down, .move_down),
    plain(.arrow_left, .move_left),
    plain(.arrow_right, .move_right),
    // ---- legacy switch migration (architecture review 2026-09-26, A4) ----
    // These rows move every live branch of the (now deleted) legacy VK
    // switch into the declarative table. The matcher's shape drives the
    // spelling: plain() rows ignore Shift, every other row matches its
    // modifier set EXACTLY — so a key the old switch served with "just
    // ctrl" needs both its ctrl and ctrlShift spellings here to keep
    // Ctrl+Shift+<key> behaving as it did.
    // Ctrl+Shift spellings (the old switch's `if (ctrl)` arms):
    ctrlShift(@as(KeyCode, @fromBackingInt(@intCast('C'))), .copy),
    ctrlShift(@as(KeyCode, @fromBackingInt(@intCast('X'))), .cut),
    ctrlShift(@as(KeyCode, @fromBackingInt(@intCast('V'))), .paste),
    ctrlShift(@as(KeyCode, @fromBackingInt(@intCast('G'))), .go_to_line),
    ctrlShift(@as(KeyCode, @fromBackingInt(@intCast('Y'))), .redo),
    ctrlShift(@as(KeyCode, @fromBackingInt(@intCast('U'))), .change_case_cycle),
    ctrlShift(.oem_6, .indent),
    ctrlShift(.oem_4, .unindent),
    ctrlShift(.oem_2, .toggle_comment),
    ctrlShift(.home, .jump_to_line_start),
    ctrlShift(.end, .jump_to_line_end),
    ctrlShift(.backspace, .delete_to_start_of_line),
    ctrlShift(.delete, .delete_to_end_of_line),
    ctrlShift(.arrow_left, .move_left_by_character_type),
    ctrlShift(.arrow_right, .move_right_by_character_type),
    ctrlShift(.page_up, .go_to_previous_buffer),
    ctrlShift(.page_down, .go_to_next_buffer),
    // Ctrl spellings for keys the table had not covered (the old switch's
    // un-modifier-checked arms served these as their plain behavior):
    ctrl(.arrow_up, .move_up),
    ctrl(.arrow_down, .move_down),
    ctrl(.arrow_left, .move_left_by_character_type),
    ctrl(.arrow_right, .move_right_by_character_type),
    ctrl(.f3, .find_next_match),
    ctrl(.f4, .go_to_next_build_error),
    ctrl(.f5, .build_default),
    // Ctrl+Shift+Up/Down adds a cursor (same actions as the Alt+Shift rows).
    ctrlShift(.arrow_up, .create_cursor_above),
    ctrlShift(.arrow_down, .create_cursor_below),
    // Shift+F4 precedes plain F4 (plain rows ignore Shift), like the F8 pair.
    .{ .combo = .{ .key = .f4, .shift = true }, .action = .go_to_previous_build_error },
    plain(.f4, .go_to_next_build_error),
    plain(.f5, .build_default),
    plain(.f3, .find_next_match),
    plain(.home, .jump_to_line_start),
    plain(.end, .jump_to_line_end),
    plain(.backspace, .delete_left_char),
    plain(.escape, .escape),
    // Paging through the action (visual rows + scroll tween): the legacy
    // VK_PRIOR/VK_NEXT switch implemented this and the keymap simply never
    // bound the plain keys, leaving two paging semantics in the tree
    // (architecture review 2026-09-26, A4).
    plain(.page_up, .move_up_one_page),
    plain(.page_down, .move_down_one_page),
};

/// Palette scope (focus's search_dialog / open_file_dialog keymaps). The
/// palette window keeps character input and Ctrl+V for itself; everything
/// listed here is a row so the palette proc maps events instead of switching
/// on raw virtual keys.
pub const palette_defaults = [_]KeyMapping{
    plain(.escape, .escape),
    plain(.enter, .open_entry),
    plain(.backspace, .delete_left_char),
    plain(.arrow_up, .move_up),
    plain(.arrow_down, .move_down),
    plain(.page_up, .move_up_one_page),
    plain(.page_down, .move_down_one_page),
    plain(.tab, .focus_next_ui_element),
    alt(@as(KeyCode, @fromBackingInt(@intCast('C'))), .toggle_case_sensitive),
    alt(@as(KeyCode, @fromBackingInt(@intCast('W'))), .toggle_whole_word),
    alt(@as(KeyCode, @fromBackingInt(@intCast('R'))), .toggle_regex_search),
};

/// Dialog scope (generic confirm/choice dialogs): Enter answers with the safe
/// default, Esc cancels; the Y/N answer themselves arrive as TEXT_INPUT and
/// stay with the dialog.
pub const dialog_defaults = [_]KeyMapping{
    plain(.escape, .escape),
    plain(.enter, .open_entry),
    plain(.tab, .focus_next_ui_element),
};

pub fn defaultsFor(scope: Scope) []const KeyMapping {
    return switch (scope) {
        .editors => &editors_defaults,
        .palette => &palette_defaults,
        .dialog => &dialog_defaults,
        .build => &.{},
    };
}

fn comboMatches(c: KeyCombo, ev: Event) bool {
    if (c.ctrl != ev.mods.ctrl or c.alt != ev.mods.alt) return false;
    if (!c.shift_agnostic and c.shift != ev.mods.shift) return false;
    if (c.vk != 0) return c.vk == ev.vk;
    return c.key == ev.key;
}

fn tableLookup(table: []const KeyMapping, ev: Event) ?commands.CommandId {
    for (table) |m| {
        if (comboMatches(m.combo, ev)) return m.action;
    }
    return null;
}

pub const Keymap = struct {
    /// focus-config [[keymap]] bindings; scanned newest-first so a later file
    /// (project config) wins, matching focus's first-match-wins.
    user: []const UserBinding = &.{},
    /// focus-config [[build commands]] key_binding entries.
    build: []const BuildBinding = &.{},
    /// Armed chord prefix, waiting for its second key.
    chord: ChordPrefix = .none,

    /// Map one event to a command. Pure: no OS call, no window, no rendering -
    /// the only state touched is the chord machine this value owns.
    pub fn mapEventToAction(self: *Keymap, scope: Scope, ev: Event) Decision {
        var out = Decision{ .chord = self.chord };
        if (ev.kind != .keyboard or !ev.pressed) return out;
        switch (scope) {
            .editors => {
                // User focus-config bindings win over the hard-coded defaults
                // (focus: first matching combination wins).
                var i = self.user.len;
                while (i > 0) {
                    i -= 1;
                    const b = self.user[i];
                    if (b.vk == ev.vk and b.ctrl == ev.mods.ctrl and b.alt == ev.mods.alt and b.shift == ev.mods.shift) {
                        out.action = b.action;
                        out.consumed = true;
                        return out;
                    }
                }
                // [[build commands]] key_binding: a bound build command runs
                // directly (focus: add_keymap_for_build_command).
                if (self.matchBuild(ev)) |idx| {
                    out.build_index = idx;
                    out.consumed = true;
                    return out;
                }
                // An armed chord prefix consumes the key EITHER WAY: an
                // unresolved second key never falls back into the tables (the
                // old focusKeymap returned false right here), it just leaves
                // the key to the legacy fall-through switch.
                if (self.chord != .none) {
                    const armed = self.chord;
                    self.chord = .none;
                    out.chord = .none;
                    if (chordAction(armed, ev.key)) |action| {
                        out.action = action;
                        out.consumed = true;
                    }
                    return out;
                }
                for (chord_arms) |arm| {
                    if (comboMatches(arm.combo, ev)) {
                        self.chord = arm.chord;
                        out.chord = arm.chord;
                        out.consumed = true;
                        return out;
                    }
                }
                if (tableLookup(&editors_defaults, ev)) |action| {
                    out.action = action;
                    out.consumed = true;
                }
                return out;
            },
            .build => {
                if (self.matchBuild(ev)) |idx| {
                    out.build_index = idx;
                    out.consumed = true;
                }
                return out;
            },
            .palette, .dialog => {
                if (tableLookup(defaultsFor(scope), ev)) |action| {
                    out.action = action;
                    out.consumed = true;
                }
                return out;
            },
        }
    }

    fn matchBuild(self: *const Keymap, ev: Event) ?usize {
        var i = self.build.len;
        while (i > 0) {
            i -= 1;
            if (comboMatches(self.build[i].combo, ev)) return self.build[i].index;
        }
        return null;
    }
};

/// Test helper: an event with the given key/mods (and the raw vk when the
/// caller set one on the seed event).
fn press(ev: Event, kc: KeyCode, mods: Mods) Event {
    var e = ev;
    e.kind = .keyboard;
    e.key = kc;
    e.pressed = true;
    e.mods = mods;
    return e;
}

test "default table maps the focus defaults, Shift+F8 beats plain F8" {
    const t = std.testing;
    var km = Keymap{};
    const ctrl_x = press(.{}, KeyCode.fromAscii('X'), .{ .ctrl = true });
    try t.expectEqual(commands.CommandId.cut, km.mapEventToAction(.editors, ctrl_x).action.?);
    const ctrl_shift_w = press(.{}, KeyCode.fromAscii('W'), .{ .ctrl = true, .shift = true });
    try t.expectEqual(commands.CommandId.close_pane, km.mapEventToAction(.editors, ctrl_shift_w).action.?);
    const ctrl_w = press(.{}, KeyCode.fromAscii('W'), .{ .ctrl = true });
    try t.expectEqual(commands.CommandId.close_editor, km.mapEventToAction(.editors, ctrl_w).action.?);
    // the plain table ignores Shift (focus: Shift+Enter still breaks the line)
    const shift_enter = press(.{}, .enter, .{ .shift = true });
    try t.expectEqual(commands.CommandId.break_line, km.mapEventToAction(.editors, shift_enter).action.?);
    const shift_f8 = press(.{}, .f8, .{ .shift = true });
    try t.expectEqual(commands.CommandId.go_to_previous_build_error, km.mapEventToAction(.editors, shift_f8).action.?);
    const f8 = press(.{}, .f8, .{});
    try t.expectEqual(commands.CommandId.go_to_next_build_error, km.mapEventToAction(.editors, f8).action.?);
    // an unbound combination is not consumed
    const plain_q = press(.{}, KeyCode.fromAscii('Q'), .{});
    try t.expect(!km.mapEventToAction(.editors, plain_q).consumed);
    // key releases never run commands
    var up = ctrl_x;
    up.pressed = false;
    try t.expect(!km.mapEventToAction(.editors, up).consumed);
}

test "user config bindings win over the default table" {
    const t = std.testing;
    const bindings = [_]UserBinding{
        .{ .vk = 'X', .ctrl = true, .action = .duplicate_lines },
    };
    var km = Keymap{ .user = &bindings };
    const ctrl_x = press(.{ .vk = 'X' }, KeyCode.fromAscii('X'), .{ .ctrl = true });
    try t.expectEqual(commands.CommandId.duplicate_lines, km.mapEventToAction(.editors, ctrl_x).action.?);
    // ... but only for the exact modifier set: Ctrl+Shift+X is a DEFAULT
    // row now (the legacy switch's `if (ctrl)` cut arm migrated into the
    // table, architecture review 2026-09-26 A4), so the user's plain-Ctrl
    // binding must not shadow the shift spelling
    const ctrl_shift_x = press(.{ .vk = 'X' }, KeyCode.fromAscii('X'), .{ .ctrl = true, .shift = true });
    try t.expectEqual(commands.CommandId.cut, km.mapEventToAction(.editors, ctrl_shift_x).action.?);
    // newest binding wins between two entries for the same combo
    const two = [_]UserBinding{
        .{ .vk = 'X', .ctrl = true, .action = .duplicate_lines },
        .{ .vk = 'X', .ctrl = true, .action = .sort_lines },
    };
    var km2 = Keymap{ .user = &two };
    try t.expectEqual(commands.CommandId.sort_lines, km2.mapEventToAction(.editors, ctrl_x).action.?);
}

test "chord prefixes arm and resolve, unresolved keys clear the chord" {
    const t = std.testing;
    var km = Keymap{};
    const ctrl_alt_x = press(.{}, KeyCode.fromAscii('X'), .{ .ctrl = true, .alt = true });
    const armed = km.mapEventToAction(.editors, ctrl_alt_x);
    try t.expect(armed.consumed); // prefix consumed even though it runs nothing
    try t.expectEqual(@as(?commands.CommandId, null), armed.action);
    try t.expectEqual(ChordPrefix.split, armed.chord);
    try t.expectEqual(ChordPrefix.split, km.chord);
    // the second key resolves and disarms
    const right = press(.{}, .arrow_right, .{});
    const resolved = km.mapEventToAction(.editors, right);
    try t.expectEqual(commands.CommandId.split_right, resolved.action.?);
    try t.expectEqual(ChordPrefix.none, resolved.chord);

    // an unrelated second key clears the chord and does NOT fall through:
    // Ctrl+Alt+W then Ctrl+Z stays unbound (the legacy switch gets the key).
    _ = km.mapEventToAction(.editors, ctrl_alt_x);
    const ctrl_z = press(.{}, KeyCode.fromAscii('Z'), .{ .ctrl = true });
    const unresolved = km.mapEventToAction(.editors, ctrl_z);
    try t.expect(!unresolved.consumed);
    try t.expectEqual(@as(?commands.CommandId, null), unresolved.action);
    try t.expectEqual(ChordPrefix.none, km.chord);
    // keep_editor is Enter on the move chord
    _ = km.mapEventToAction(.editors, press(.{}, KeyCode.fromAscii('S'), .{ .ctrl = true, .alt = true }));
    try t.expectEqual(commands.CommandId.keep_editor, km.mapEventToAction(.editors, press(.{}, .enter, .{})).action.?);
}

test "build key bindings run build commands, palette and dialog scopes are separate" {
    const t = std.testing;
    const combos = [_]BuildBinding{
        .{ .combo = .{ .vk = 0x76, .ctrl = true }, .index = 2 }, // Ctrl-F7
    };
    var km = Keymap{ .build = &combos };
    const ctrl_f7 = press(.{ .vk = 0x76 }, .f7, .{ .ctrl = true });
    const d = km.mapEventToAction(.editors, ctrl_f7);
    try t.expect(d.consumed);
    try t.expectEqual(@as(?usize, 2), d.build_index);
    // the build scope consults only the build bindings
    try t.expect(km.mapEventToAction(.build, ctrl_f7).consumed);
    try t.expectEqual(@as(?commands.CommandId, null), km.mapEventToAction(.build, press(.{ .vk = 'X' }, KeyCode.fromAscii('X'), .{ .ctrl = true })).action);
    // palette scope: Esc/Enter/Backspace/Up/Down/PgUp/PgDn/Tab + Alt-C/W/R
    try t.expectEqual(commands.CommandId.escape, km.mapEventToAction(.palette, press(.{}, .escape, .{})).action.?);
    try t.expectEqual(commands.CommandId.open_entry, km.mapEventToAction(.palette, press(.{}, .enter, .{})).action.?);
    try t.expectEqual(commands.CommandId.delete_left_char, km.mapEventToAction(.palette, press(.{}, .backspace, .{})).action.?);
    try t.expectEqual(commands.CommandId.move_up, km.mapEventToAction(.palette, press(.{}, .arrow_up, .{})).action.?);
    try t.expectEqual(commands.CommandId.move_down_one_page, km.mapEventToAction(.palette, press(.{}, .page_down, .{})).action.?);
    try t.expectEqual(commands.CommandId.toggle_whole_word, km.mapEventToAction(.palette, press(.{}, KeyCode.fromAscii('W'), .{ .alt = true })).action.?);
    // ... and a palette key does not leak the editors bindings
    try t.expect(!km.mapEventToAction(.palette, press(.{}, KeyCode.fromAscii('B'), .{ .ctrl = true })).consumed);
    // dialog scope: Esc cancels, Enter takes the default answer
    try t.expectEqual(commands.CommandId.escape, km.mapEventToAction(.dialog, press(.{}, .escape, .{})).action.?);
    try t.expectEqual(commands.CommandId.open_entry, km.mapEventToAction(.dialog, press(.{}, .enter, .{})).action.?);
}

test "Task 7: VS Code multi-cursor keybindings in editors scope" {
    const t = std.testing;
    var km = Keymap{};

    // Tab / Shift+Tab in editors vs UI focus in palette/dialog
    try t.expectEqual(commands.CommandId.indent_or_go_to_next_tabstop, km.mapEventToAction(.editors, press(.{}, .tab, .{})).action.?);
    try t.expectEqual(commands.CommandId.unindent, km.mapEventToAction(.editors, press(.{}, .tab, .{ .shift = true })).action.?);
    try t.expectEqual(commands.CommandId.switch_between_open_files, km.mapEventToAction(.editors, press(.{}, .tab, .{ .ctrl = true })).action.?);
    try t.expectEqual(commands.CommandId.focus_previous_ui_element, km.mapEventToAction(.editors, press(.{}, .tab, .{ .ctrl = true, .shift = true })).action.?);
    try t.expectEqual(commands.CommandId.focus_next_ui_element, km.mapEventToAction(.palette, press(.{}, .tab, .{})).action.?);
    try t.expectEqual(commands.CommandId.focus_next_ui_element, km.mapEventToAction(.dialog, press(.{}, .tab, .{})).action.?);

    // Ctrl+Shift+L -> select_all_occurrences
    try t.expectEqual(commands.CommandId.select_all_occurrences, km.mapEventToAction(.editors, press(.{}, KeyCode.fromAscii('L'), .{ .ctrl = true, .shift = true })).action.?);

    // Ctrl+Alt+Up/Down & Alt+Shift+Up/Down & Ctrl+Shift+Up/Down -> multi-cursor add above/below
    try t.expectEqual(commands.CommandId.create_cursor_above, km.mapEventToAction(.editors, press(.{}, .arrow_up, .{ .ctrl = true, .alt = true })).action.?);
    try t.expectEqual(commands.CommandId.create_cursor_below, km.mapEventToAction(.editors, press(.{}, .arrow_down, .{ .ctrl = true, .alt = true })).action.?);
    try t.expectEqual(commands.CommandId.create_cursor_above, km.mapEventToAction(.editors, press(.{}, .arrow_up, .{ .alt = true, .shift = true })).action.?);
    try t.expectEqual(commands.CommandId.create_cursor_below, km.mapEventToAction(.editors, press(.{}, .arrow_down, .{ .alt = true, .shift = true })).action.?);
    try t.expectEqual(commands.CommandId.create_cursor_above, km.mapEventToAction(.editors, press(.{}, .arrow_up, .{ .ctrl = true, .shift = true })).action.?);
    try t.expectEqual(commands.CommandId.create_cursor_below, km.mapEventToAction(.editors, press(.{}, .arrow_down, .{ .ctrl = true, .shift = true })).action.?);

    // Ctrl+Alt+Shift+Arrows -> column_select_*
    try t.expectEqual(commands.CommandId.column_select_up, km.mapEventToAction(.editors, press(.{}, .arrow_up, .{ .ctrl = true, .alt = true, .shift = true })).action.?);
    try t.expectEqual(commands.CommandId.column_select_down, km.mapEventToAction(.editors, press(.{}, .arrow_down, .{ .ctrl = true, .alt = true, .shift = true })).action.?);
    try t.expectEqual(commands.CommandId.column_select_left, km.mapEventToAction(.editors, press(.{}, .arrow_left, .{ .ctrl = true, .alt = true, .shift = true })).action.?);
    try t.expectEqual(commands.CommandId.column_select_right, km.mapEventToAction(.editors, press(.{}, .arrow_right, .{ .ctrl = true, .alt = true, .shift = true })).action.?);

    // Ctrl+U -> cursor_undo, Ctrl+Shift+U -> change_case_cycle
    try t.expectEqual(commands.CommandId.cursor_undo, km.mapEventToAction(.editors, press(.{}, KeyCode.fromAscii('U'), .{ .ctrl = true })).action.?);
    try t.expectEqual(commands.CommandId.change_case_cycle, km.mapEventToAction(.editors, press(.{}, KeyCode.fromAscii('U'), .{ .ctrl = true, .shift = true })).action.?);

    // Ctrl+Shift+K -> delete_line (Ctrl+K stays cut_to_end_of_line), Shift+Alt+A -> toggle_block_comment
    try t.expectEqual(commands.CommandId.delete_line, km.mapEventToAction(.editors, press(.{}, KeyCode.fromAscii('K'), .{ .ctrl = true, .shift = true })).action.?);
    try t.expectEqual(commands.CommandId.cut_to_end_of_line, km.mapEventToAction(.editors, press(.{}, KeyCode.fromAscii('K'), .{ .ctrl = true })).action.?);
    try t.expectEqual(commands.CommandId.toggle_block_comment, km.mapEventToAction(.editors, press(.{}, KeyCode.fromAscii('A'), .{ .alt = true, .shift = true })).action.?);

    // Focus Ctrl+Y retained
    try t.expectEqual(commands.CommandId.move_selection_to_next_word, km.mapEventToAction(.editors, press(.{}, KeyCode.fromAscii('Y'), .{ .ctrl = true })).action.?);
}

test "Ctrl+Left/Right and Ctrl+Shift+Left/Right bind to word movement" {
    const t = std.testing;
    var km = Keymap{};

    // Ctrl+Left/Right & Ctrl+Shift+Left/Right -> word boundary movement/selection
    try t.expectEqual(commands.CommandId.move_left_by_character_type, km.mapEventToAction(.editors, press(.{}, .arrow_left, .{ .ctrl = true })).action.?);
    try t.expectEqual(commands.CommandId.move_right_by_character_type, km.mapEventToAction(.editors, press(.{}, .arrow_right, .{ .ctrl = true })).action.?);
    try t.expectEqual(commands.CommandId.move_left_by_character_type, km.mapEventToAction(.editors, press(.{}, .arrow_left, .{ .ctrl = true, .shift = true })).action.?);
    try t.expectEqual(commands.CommandId.move_right_by_character_type, km.mapEventToAction(.editors, press(.{}, .arrow_right, .{ .ctrl = true, .shift = true })).action.?);

    // Plain Left/Right and Shift+Left/Right stay single-character
    try t.expectEqual(commands.CommandId.move_left, km.mapEventToAction(.editors, press(.{}, .arrow_left, .{})).action.?);
    try t.expectEqual(commands.CommandId.move_left, km.mapEventToAction(.editors, press(.{}, .arrow_left, .{ .shift = true })).action.?);
    try t.expectEqual(commands.CommandId.move_right, km.mapEventToAction(.editors, press(.{}, .arrow_right, .{})).action.?);
    try t.expectEqual(commands.CommandId.move_right, km.mapEventToAction(.editors, press(.{}, .arrow_right, .{ .shift = true })).action.?);

    // Ctrl+Alt+Left/Right and Ctrl+Alt+Shift+Left/Right remain intact
    try t.expectEqual(commands.CommandId.scroll_viewport_left, km.mapEventToAction(.editors, press(.{}, .arrow_left, .{ .ctrl = true, .alt = true })).action.?);
    try t.expectEqual(commands.CommandId.scroll_viewport_right, km.mapEventToAction(.editors, press(.{}, .arrow_right, .{ .ctrl = true, .alt = true })).action.?);
    try t.expectEqual(commands.CommandId.column_select_left, km.mapEventToAction(.editors, press(.{}, .arrow_left, .{ .ctrl = true, .alt = true, .shift = true })).action.?);
    try t.expectEqual(commands.CommandId.column_select_right, km.mapEventToAction(.editors, press(.{}, .arrow_right, .{ .ctrl = true, .alt = true, .shift = true })).action.?);
}
