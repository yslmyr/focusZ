//! Windows message -> Event translation (plan §4.2.2), mirroring focus's
//! modules/Input/windows.jai. Only VK_* / WM_* *constants* come from the raw
//! bindings here (constants are exempt in tools/check_layers.ps1); every call
//! goes through the platform layer.
const std = @import("std");
const w = @import("../c.zig").w;
const platform = @import("../platform/mod.zig");
const event = @import("event.zig");

pub const Event = event.Event;
pub const EventKind = event.EventKind;
pub const KeyCode = event.KeyCode;
pub const Mods = event.Mods;

/// VK_* -> Focus KeyCode (ASCII for the printable range, named block above).
pub fn keyCodeFromVk(vk: u32) KeyCode {
    return switch (vk) {
        w.VK_BACK => .backspace,
        w.VK_TAB => .tab,
        w.VK_RETURN => .enter,
        w.VK_ESCAPE => .escape,
        w.VK_SPACE => .space,
        w.VK_DELETE => .delete,
        w.VK_LEFT => .arrow_left,
        w.VK_RIGHT => .arrow_right,
        w.VK_UP => .arrow_up,
        w.VK_DOWN => .arrow_down,
        w.VK_PRIOR => .page_up,
        w.VK_NEXT => .page_down,
        w.VK_HOME => .home,
        w.VK_END => .end,
        w.VK_INSERT => .insert,
        w.VK_F1...w.VK_F12 => @enumFromInt(@as(u16, @intFromEnum(KeyCode.f1)) + (vk - w.VK_F1)),
        w.VK_NUMPAD0...w.VK_NUMPAD9 => @enumFromInt(@as(u16, @intFromEnum(KeyCode.numpad_0)) + (vk - w.VK_NUMPAD0)),
        w.VK_MULTIPLY => .numpad_multiply,
        w.VK_ADD => .numpad_add,
        w.VK_SUBTRACT => .numpad_subtract,
        w.VK_DECIMAL => .numpad_decimal,
        w.VK_DIVIDE => .numpad_divide,
        else => blk: {
            // letters/digits arrive as their ASCII code points in vk
            if ((vk >= '0' and vk <= '9') or (vk >= 'A' and vk <= 'Z')) break :blk KeyCode.fromAscii(@intCast(vk));
            break :blk .unknown;
        },
    };
}

/// focus's key names as used by focus-config (config.zig moves onto this table).
pub fn keyCodeFromName(name: []const u8) ?KeyCode {
    if (name.len == 1) {
        return KeyCode.fromAscii(std.ascii.toUpper(name[0]));
    }
    const map = .{
        .{ "Backspace", KeyCode.backspace },  .{ "Tab", KeyCode.tab },
        .{ "Enter", KeyCode.enter },          .{ "Escape", KeyCode.escape },
        .{ "Space", KeyCode.space },          .{ "Delete", KeyCode.delete },
        .{ "ArrowUp", KeyCode.arrow_up },     .{ "ArrowDown", KeyCode.arrow_down },
        .{ "ArrowLeft", KeyCode.arrow_left }, .{ "ArrowRight", KeyCode.arrow_right },
        .{ "PageUp", KeyCode.page_up },       .{ "PageDown", KeyCode.page_down },
        .{ "Home", KeyCode.home },            .{ "End", KeyCode.end },
        .{ "Insert", KeyCode.insert },
    };
    inline for (map) |e| {
        if (std.ascii.eqlIgnoreCase(name, e[0])) return e[1];
    }
    // F1..F12
    if (name.len >= 2 and (name[0] == 'F' or name[0] == 'f')) {
        const n = std.fmt.parseUnsigned(u8, name[1..], 10) catch return null;
        if (n >= 1 and n <= 12) return @enumFromInt(@as(u16, @intFromEnum(KeyCode.f1)) + (n - 1));
    }
    return null;
}

pub fn modsNow() Mods {
    return .{
        .shift = platform.getKeyState(w.VK_SHIFT) < 0,
        .ctrl = platform.getKeyState(w.VK_CONTROL) < 0,
        .alt = platform.getKeyState(w.VK_MENU) < 0,
    };
}

/// WM_KEYDOWN / WM_SYSKEYDOWN -> keyboard event (bit 30 of lparam = repeat).
pub fn fromKey(vk: u32, lparam: isize, mods: Mods) Event {
    return .{
        .kind = .keyboard,
        .key = keyCodeFromVk(vk),
        .pressed = true,
        .repeat = (lparam & (1 << 30)) != 0,
        .mods = mods,
    };
}

/// WM_CHAR -> text_input; control characters (< 0x20) carry no text.
pub fn fromChar(cp: u16) ?Event {
    if (cp < 0x20 or cp == 0x7F) return null;
    return .{ .kind = .text_input, .utf32 = cp };
}

/// WM_MOUSEWHEEL: the delta is a signed i16 in the high word (a plain @intCast
/// would panic on negative deltas - this is the sign-preserving decode).
pub fn wheelDelta(wparam: usize) i16 {
    const raw: u16 = @intCast((wparam >> 16) & 0xFFFF);
    return @bitCast(raw);
}

pub fn fromWheel(wparam: usize) Event {
    return .{ .kind = .wheel, .wheel_delta = wheelDelta(wparam) };
}

pub fn fromMouseButton(vk: u32, x: i32, y: i32, down: bool) Event {
    const key: KeyCode = switch (vk) {
        w.VK_LBUTTON => .mouse_left,
        w.VK_RBUTTON => .mouse_right,
        w.VK_MBUTTON => .mouse_middle,
        w.VK_XBUTTON1 => .mouse_x1,
        w.VK_XBUTTON2 => .mouse_x2,
        else => .unknown,
    };
    return .{ .kind = .mouse_button, .button = key, .pressed = down, .x = x, .y = y };
}

pub fn fromMouseMove(x: i32, y: i32) Event {
    return .{ .kind = .mouse_move, .x = x, .y = y };
}

test "vk translation covers named keys, letters and F-keys" {
    const t = std.testing;
    try t.expectEqual(KeyCode.backspace, keyCodeFromVk(w.VK_BACK));
    try t.expectEqual(KeyCode.arrow_up, keyCodeFromVk(w.VK_UP));
    try t.expectEqual(KeyCode.enter, keyCodeFromVk(w.VK_RETURN));
    try t.expectEqual(KeyCode.fromAscii('X'), keyCodeFromVk('X'));
    try t.expectEqual(KeyCode.fromAscii('7'), keyCodeFromVk('7'));
    try t.expectEqual(KeyCode.f8, keyCodeFromVk(w.VK_F8));
    try t.expectEqual(KeyCode.f12, keyCodeFromVk(w.VK_F12));
    try t.expectEqual(KeyCode.numpad_3, keyCodeFromVk(w.VK_NUMPAD3));
    try t.expectEqual(KeyCode.unknown, keyCodeFromVk(0x5B)); // LWIN: not mapped yet
}

test "wheel delta keeps its sign (i16, no intCast panic)" {
    const t = std.testing;
    const down: usize = @as(usize, @as(u16, @bitCast(@as(i16, -120)))) << 16;
    try t.expectEqual(@as(i16, -120), wheelDelta(down));
    const up: usize = @as(usize, @as(u16, @bitCast(@as(i16, 120)))) << 16;
    try t.expectEqual(@as(i16, 120), wheelDelta(up));
    // high-resolution wheels send small deltas that must survive untouched
    const fine: usize = @as(usize, @as(u16, @bitCast(@as(i16, -8)))) << 16;
    try t.expectEqual(@as(i16, -8), wheelDelta(fine));
}

test "char translation drops control characters and keeps text" {
    const t = std.testing;
    try t.expectEqual(@as(?Event, null), fromChar(0x0D));
    try t.expectEqual(@as(?Event, null), fromChar(0x17)); // Ctrl+W echo
    const e = fromChar('a').?;
    try t.expectEqual(EventKind.text_input, e.kind);
    try t.expectEqual(@as(u21, 'a'), e.utf32);
}

test "key events carry mods and the repeat bit" {
    const t = std.testing;
    const e = fromKey(w.VK_DOWN, 1 << 30, .{ .ctrl = true });
    try t.expect(e.repeat);
    try t.expect(e.mods.ctrl and !e.mods.shift);
    try t.expectEqual(KeyCode.arrow_down, e.key);
}

test "key names cover the focus-config spelling" {
    const t = std.testing;
    try t.expectEqual(KeyCode.arrow_up, keyCodeFromName("ArrowUp").?);
    try t.expectEqual(KeyCode.escape, keyCodeFromName("escape").?);
    try t.expectEqual(KeyCode.f5, keyCodeFromName("F5").?);
    try t.expectEqual(KeyCode.fromAscii('A'), keyCodeFromName("a").?);
    try t.expectEqual(@as(?KeyCode, null), keyCodeFromName("F13"));
    try t.expectEqual(@as(?KeyCode, null), keyCodeFromName("Nonsense"));
}
