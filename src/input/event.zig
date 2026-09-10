//! Event-layer types (plan §4.2), mirroring focus's modules/Input/module.jai:
//! an OS-neutral Event the widgets and the keymap can be tested against without
//! a window. Pure data - no platform, no app, no rendering.
const std = @import("std");

pub const EventKind = enum(u8) {
    keyboard,
    text_input,
    mouse_move,
    mouse_button,
    wheel,
    window,
    quit,
    drag_drop_files,
};

/// focus Input.Key_Code: ASCII code points for the printable range (A-Z, 0-9,
/// punctuation) plus a named block above 0x100 for everything else.
pub const KeyCode = enum(u16) {
    unknown = 0,
    backspace = 8,
    tab = 9,
    enter = 13,
    escape = 27,
    space = 32,
    delete = 127,

    arrow_up = 0x100,
    arrow_down,
    arrow_left,
    arrow_right,
    page_up,
    page_down,
    home,
    end,
    insert,

    f1 = 0x200,
    f2,
    f3,
    f4,
    f5,
    f6,
    f7,
    f8,
    f9,
    f10,
    f11,
    f12,

    numpad_0 = 0x300,
    numpad_1,
    numpad_2,
    numpad_3,
    numpad_4,
    numpad_5,
    numpad_6,
    numpad_7,
    numpad_8,
    numpad_9,
    numpad_multiply,
    numpad_add,
    numpad_subtract,
    numpad_decimal,
    numpad_divide,
    numpad_enter,

    mouse_left = 0x400,
    mouse_middle,
    mouse_right,
    mouse_x1,
    mouse_x2,

    // Non-exhaustive: the printable range is addressed by ASCII code point.
    _,

    /// ASCII letter/digit/punctuation -> its own code point (focus semantics).
    pub fn fromAscii(ch: u8) KeyCode {
        if (ch >= 0x20 and ch < 0x7F) return @enumFromInt(@as(u16, ch));
        return .unknown;
    }

    /// Printable single-character name (the focus-config key maps use these).
    pub fn ascii(self: KeyCode) ?u8 {
        const v = @intFromEnum(self);
        if (v >= 0x20 and v < 0x7F) return @intCast(v);
        return null;
    }
};

pub const Mods = packed struct {
    shift: bool = false,
    ctrl: bool = false,
    alt: bool = false,
    meta: bool = false,
};

pub const Event = struct {
    kind: EventKind = .keyboard,
    key: KeyCode = .unknown,
    pressed: bool = true,
    repeat: bool = false,
    mods: Mods = .{},
    /// text_input only: the decoded code point (surrogate pairs already merged).
    utf32: u21 = 0,
    /// keyboard only: how many TEXT_INPUT events follow this key press
    /// (focus's Event.text_input_count - the suppression bookkeeping).
    text_input_count: u8 = 0,
    /// wheel only: raw wheel delta (i16 keeps the sign; <120 ticks accumulate).
    wheel_delta: i16 = 0,
    /// mouse events: client coordinates.
    x: i32 = 0,
    y: i32 = 0,
    button: KeyCode = .unknown,
};

test "ascii round trip and named block are disjoint" {
    const try_ = std.testing;
    try try_.expectEqual(KeyCode.fromAscii('A'), @as(KeyCode, @enumFromInt(0x41)));
    try try_.expectEqual(KeyCode.fromAscii('z').ascii().?, 'z');
    try try_.expectEqual(KeyCode.fromAscii(0x0D), .unknown); // control chars are not printable keys
    try try_.expectEqual(@intFromEnum(KeyCode.arrow_up), 0x100);
    try try_.expectEqual(@intFromEnum(KeyCode.f1), 0x200);
    try try_.expectEqual(@intFromEnum(KeyCode.numpad_0), 0x300);
    try try_.expectEqual(@intFromEnum(KeyCode.mouse_left), 0x400);
}

test "mods pack independently" {
    const m = Mods{ .ctrl = true, .shift = true };
    try std.testing.expect(m.ctrl and m.shift and !m.alt and !m.meta);
}
