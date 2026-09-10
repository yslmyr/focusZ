//! Event-layer types (plan §4.2), mirroring focus's modules/Input/module.jai:
//! an OS-neutral Event the widgets and the keymap can be tested against without
//! a window. Pure data - no platform, no app, no rendering.
const std = @import("std");

pub const EventKind = enum(u8) {
    keyboard,
    text_input,
    mouse_move,
    mouse_button,
    /// Double click (WM_LBUTTONDBLCLK): word selection under the pointer.
    mouse_dblclick,
    /// Pointer left the client area (WM_MOUSELEAVE).
    mouse_leave,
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

    /// Layout-dependent OEM keys (focus's keymap binds Ctrl-OEM_* directly).
    /// They are NOT the ASCII code point the key produces: on a US layout
    /// VK_OEM_4 is the '[' key but its WM_CHAR is '[' (0x5B). Keeping both
    /// apart lets the default table name OEM keys without depending on the
    /// active layout's translation.
    oem_1 = 0x500, // ;:
    oem_plus, // =+
    oem_comma, // ,<
    oem_minus, // -_
    oem_period, // .>
    oem_2, // /?
    oem_3, // tilde
    oem_4, // [{
    oem_5, // backslash pipe
    oem_6, // ]}
    oem_7, // apostrophe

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

    /// True when a key press of this key produces text, i.e. the key lives in
    /// the printable ASCII range. focus derives text_input_count the same way
    /// (send_key_event's is_printable), but its dense enum continues past 127
    /// for arrows/F-keys, which focus's >= 32 test therefore counts as
    /// text-producing. focusZ keeps the count for keys that really echo a
    /// WM_CHAR: with the batched pump a spurious 1 would swallow the next
    /// real character typed in the same frame.
    pub fn isPrintable(self: KeyCode) bool {
        const v = @intFromEnum(self);
        return v >= 0x20 and v < 0x7F;
    }
};

pub const Mods = packed struct {
    shift: bool = false,
    ctrl: bool = false,
    alt: bool = false,
    meta: bool = false,
};

/// Which axis a wheel event turns.
pub const Axis = enum { vertical, horizontal };

pub const Event = struct {
    kind: EventKind = .keyboard,
    key: KeyCode = .unknown,
    /// keyboard events: the raw virtual key. focus-config binds in VK_* terms,
    /// so user bindings match on this while the default tables match on `key`.
    vk: u32 = 0,
    pressed: bool = true,
    repeat: bool = false,
    /// keyboard events: the press arrived as WM_SYSKEYDOWN (Alt held).
    /// Unhandled system keys must still reach DefWindowProc (Alt+F4 /
    /// Alt+Space), so the flag travels with the event.
    system: bool = false,
    mods: Mods = .{},
    /// text_input only: the decoded code point (surrogate pairs already merged).
    utf32: u21 = 0,
    /// keyboard only: how many TEXT_INPUT events follow this key press
    /// (focus's Event.text_input_count - the suppression bookkeeping).
    text_input_count: u8 = 0,
    /// wheel only: raw wheel delta (i16 keeps the sign; <120 ticks accumulate).
    wheel_delta: i16 = 0,
    /// wheel only: which axis the delta applies to.
    axis: Axis = .vertical,
    /// mouse events: client coordinates.
    x: i32 = 0,
    y: i32 = 0,
    /// wheel only: the pointer position in SCREEN coordinates. WM_MOUSEWHEEL
    /// is the one mouse message that carries screen coords (the wheel acts on
    /// the pane under the cursor, so the dispatcher must convert them).
    screen_x: i32 = 0,
    screen_y: i32 = 0,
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
    try try_.expectEqual(@intFromEnum(KeyCode.oem_1), 0x500);
    // OEM keys are their own code points, NOT the ASCII char they produce
    try try_.expect(KeyCode.oem_4 != KeyCode.fromAscii('['));
}

test "printable keys are the ones that echo text" {
    const t = std.testing;
    try t.expect(KeyCode.fromAscii('a').isPrintable());
    try t.expect(KeyCode.space.isPrintable());
    try t.expect(!KeyCode.enter.isPrintable());
    try t.expect(!KeyCode.tab.isPrintable());
    try t.expect(!KeyCode.f8.isPrintable());
    try t.expect(!KeyCode.arrow_up.isPrintable());
}

test "mods pack independently" {
    const m = Mods{ .ctrl = true, .shift = true };
    try std.testing.expect(m.ctrl and m.shift and !m.alt and !m.meta);
}
