//! Input state (plan 4.2.1): the per-frame event table plus the pieces the
//! widgets need. P2a ran in SHADOW MODE (main.zig pushed events here while its
//! own handlers kept running); P2b-2 flips dispatch over to this table:
//!
//!     beginFrame()            clear the previous frame's table
//!       -> wndProc pushes     (collect: message -> Event)
//!     next() until null       drain, honouring the TEXT_INPUT suppression
//!     endFrame()
//!
//! The order matters: beginFrame clears the per-frame state FIRST, so events
//! pushed afterwards (including ones a widget pushes while it is being
//! dispatched) are visible to the same drain.
const std = @import("std");
const event = @import("event.zig");
const translate = @import("translate.zig");
const platform = @import("../platform/mod.zig");

/// How long the TEXT_INPUT suppression budget may stay armed. The echo of a
/// consumed key is posted by TranslateMessage right behind the key message and
/// spent in the same batch (microseconds), so anything still unused after this
/// belongs to a key that never produced a WM_CHAR at all - the Ctrl+Alt chords
/// (split/move/duplicate) and Alt+<key> arrive as WM_SYSKEYDOWN, for which
/// Windows generates no character. Keeping the budget armed there ate the
/// USER'S NEXT character: "after a split the first character typed in the new
/// pane disappears" (reported 2026-09-10, reproduced in main.zig's
/// "a consumed chord does not eat the next typed character" test).
pub const suppress_ttl_ms: u64 = 50;

pub const Event = event.Event;
pub const EventKind = event.EventKind;
pub const KeyCode = event.KeyCode;
pub const Mods = event.Mods;
/// One frame's worth of messages. focus's events_this_frame is a growable
/// array; a fixed table keeps collection allocation-free (it must never fail
/// inside a window proc). 512 covers a burst of typing plus pointer motion;
/// past that, pointer motion coalesces (see push).
pub const max_events = 512;

/// A raw window message kept for replay: unhandled WM_SYSKEYDOWN must still
/// reach DefWindowProc (Alt+F4 / Alt+Space), which needs wparam/lparam that the
/// OS-neutral Event does not carry.
pub const RawMessage = struct { code: u32, wparam: usize, lparam: isize };

pub const Input = struct {
    /// Per-frame event table (focus's Input.events_this_frame). Fixed storage:
    /// the collection path must never allocate or fail.
    events: [max_events]Event = @splat(.{}),
    count: usize = 0,
    /// Drain cursor: next() walks the batch exactly once.
    read: usize = 0,
    /// Total events ever collected (telemetry/tests).
    total: u64 = 0,
    /// Events dropped because the table was full, and pointer-motion events
    /// merged with their predecessor (both should stay 0 in practice).
    dropped: u64 = 0,
    coalesced: u64 = 0,
    /// Modifier state of the most recent input message. Handlers that used to
    /// call GetKeyState(VK_SHIFT) read this instead (focus: event.modifier_flags).
    mods: Mods = .{},
    has_focus: bool = true,
    /// Consecutive text_input events to ignore, mirroring focus's
    /// num_text_input_events_to_ignore (see noteKeyboardOutcome). The budget is
    /// only valid for suppress_ttl_ms after the key it belongs to.
    suppress_text_input: u8 = 0,
    /// nowTicks() when the budget was armed (0 while it is not armed).
    suppress_armed_tick: u64 = 0,
    /// Last WM_SYSKEYDOWN collected this frame, for the DefWindowProc replay.
    syskey: ?RawMessage = null,
    /// Messages collected into this frame (>= 2 means the pump merged a batch).
    collected: usize = 0,

    /// Per-frame reset. Derived bits (drain cursor, replay bag, counters) are
    /// cleared here so a frame never sees the previous frame's leftovers; the
    /// TEXT_INPUT suppression counter deliberately survives, because the
    /// WM_CHAR of a key press can land in the NEXT batch.
    pub fn beginFrame(self: *Input) void {
        self.count = 0;
        self.read = 0;
        self.collected = 0;
        self.syskey = null;
    }

    pub fn endFrame(_: *Input) void {}

    pub fn push(self: *Input, ev: Event) void {
        self.total += 1;
        self.collected += 1;
        // A fully drained table can be reused without losing anything.
        if (self.count == max_events and self.read == self.count) {
            self.count = 0;
            self.read = 0;
        }
        if (self.count < max_events) {
            self.events[self.count] = ev;
            self.count += 1;
            return;
        }
        // Full table: pointer motion coalesces onto the newest undrained entry
        // (only the last position matters for a drag), everything else drops.
        if (ev.kind == .mouse_move and self.count > self.read and self.events[self.count - 1].kind == .mouse_move) {
            self.events[self.count - 1] = ev;
            self.coalesced += 1;
            return;
        }
        self.dropped += 1;
    }

    /// Drain the frame: the next event, or null when the batch is exhausted.
    /// TEXT_INPUT events covered by the suppression counter are skipped here,
    /// so every caller sees the same filtered stream.
    pub fn next(self: *Input) ?Event {
        while (self.read < self.count) {
            const ev = self.events[self.read];
            self.read += 1;
            if (ev.kind == .text_input and self.suppress_text_input > 0) {
                // Only the echo of the key we just handled may be dropped: once
                // the echo can no longer be in flight the budget is stale (the
                // key never produced one) and must NOT eat a real character.
                if (platform.nowTicks() -| self.suppress_armed_tick <= suppress_ttl_ms) {
                    self.suppress_text_input -= 1;
                    continue;
                }
                self.suppress_text_input = 0;
                self.suppress_armed_tick = 0;
            }
            return ev;
        }
        return null;
    }

    /// focus main.jai: after a KEYBOARD event was dispatched, the TEXT_INPUT
    /// events it generated must be dropped when the key was consumed (the
    /// editor must not also insert the character), or when Ctrl/Meta is held
    /// (control keys echo control characters; those echoes are events too, so
    /// they spend the budget and the next real character survives).
    /// (control keys echo control characters). Alt is exempt: AltGr types
    /// real characters through Ctrl+Alt.
    pub fn noteKeyboardOutcome(self: *Input, ev: Event, handled: bool) void {
        if (ev.kind != .keyboard or !ev.pressed) return;
        if (handled) {
            self.armTextInputSuppression(ev.text_input_count);
            return;
        }
        if (ev.mods.ctrl or ev.mods.meta) self.armTextInputSuppression(ev.text_input_count);
        if (ev.mods.alt) self.clearTextInputSuppression();
    }

    fn armTextInputSuppression(self: *Input, count: u8) void {
        self.suppress_text_input = count;
        self.suppress_armed_tick = if (count > 0) platform.nowTicks() else 0;
    }

    fn clearTextInputSuppression(self: *Input) void {
        self.suppress_text_input = 0;
        self.suppress_armed_tick = 0;
    }

    pub fn last(self: *const Input) ?Event {
        if (self.count == 0) return null;
        return self.events[self.count - 1];
    }

    /// Driver-only synthetic key (WM_APP_TEST_KEY, see the FOCUSZ_TEST_INPUT
    /// switch in platform). Identical to a plain key press except that the
    /// modifiers come from the message instead of GetKeyState - the controlled
    /// driver needs that when the desktop is locked and injected modifiers
    /// never reach this thread. Not reachable in a normal run: main.zig only
    /// forwards the message when the switch is on.
    pub fn collectSyntheticKey(self: *Input, vk: u32, mods: Mods) void {
        self.mods = mods;
        self.push(translate.fromKey(vk, 0, mods, false));
    }

    /// Collection from a raw window message: every input message class the main
    /// window sees becomes an Event (non-input messages are ignored). The
    /// modifiers are sampled HERE, while the message is the newest one - the
    /// dispatcher re-installs them on the App before running a command.
    pub fn collect(self: *Input, msg: u32, wparam: usize, lparam: isize) void {
        const W = @import("../c.zig").w;
        switch (msg) {
            W.WM_KEYDOWN, W.WM_SYSKEYDOWN => {
                const system = msg == W.WM_SYSKEYDOWN;
                var mods = translate.modsNow();
                // bit 29 = the ALT context bit: authority for system keys
                if (system and (lparam & (1 << 29)) != 0) mods.alt = true;
                self.mods = mods;
                self.push(translate.fromKey(@intCast(wparam), lparam, mods, system));
                if (system) self.syskey = .{ .code = msg, .wparam = wparam, .lparam = lparam };
            },
            W.WM_KEYUP, W.WM_SYSKEYUP => {
                const system = msg == W.WM_SYSKEYUP;
                var mods = translate.modsNow();
                if (system and (lparam & (1 << 29)) != 0) mods.alt = true;
                self.mods = mods;
                self.push(translate.fromKeyUp(@intCast(wparam), mods, system));
            },
            W.WM_CHAR => {
                const cp: u16 = @intCast(wparam & 0xFFFF);
                if (translate.fromChar(cp)) |ev| {
                    self.push(ev);
                } else {
                    // A control character (0x06 for Ctrl+F, 0x0D for Enter)
                    // carries no text, but it is still the echo of a key
                    // press and MUST take part in the TEXT_INPUT bookkeeping:
                    // focus emits a TEXT_INPUT event for every WM_CHAR and its
                    // suppression counter spends one unit on each of them.
                    // Dropping the echo here instead would leave the budget
                    // armed and swallow the next character the user types
                    // (the dispatcher ignores control characters anyway, the
                    // same way the old WM_CHAR handler did).
                    self.push(.{ .kind = .text_input, .utf32 = cp });
                }
            },
            W.WM_LBUTTONDBLCLK => {
                const mods = translate.modsNow();
                self.mods = mods;
                var ev = translate.fromDoubleClick(pointX(lparam), pointY(lparam));
                ev.mods = mods;
                self.push(ev);
            },
            W.WM_LBUTTONDOWN, W.WM_RBUTTONDOWN, W.WM_MBUTTONDOWN => {
                const mods = translate.modsNow();
                self.mods = mods;
                var ev = translate.fromMouseButton(buttonVk(msg), pointX(lparam), pointY(lparam), true);
                ev.mods = mods;
                self.push(ev);
            },
            W.WM_LBUTTONUP, W.WM_RBUTTONUP, W.WM_MBUTTONUP => {
                const mods = translate.modsNow();
                self.mods = mods;
                var ev = translate.fromMouseButton(buttonVk(msg), pointX(lparam), pointY(lparam), false);
                ev.mods = mods;
                self.push(ev);
            },
            W.WM_MOUSEMOVE => {
                var ev = translate.fromMouseMove(pointX(lparam), pointY(lparam));
                ev.mods = translate.modsNow();
                self.push(ev);
            },
            W.WM_MOUSEWHEEL => {
                self.mods = translate.modsNow();
                self.push(translate.fromWheel(wparam, lparam));
            },
            0x020E => { // WM_MOUSEHWHEEL (tilt wheel)
                self.mods = translate.modsNow();
                self.push(translate.fromHorizontalWheel(wparam, lparam));
            },
            0x02A3 => self.push(translate.fromMouseLeave()), // WM_MOUSELEAVE
            // WM_CLOSE is NOT collected: wndProc handles it directly (the
            // quit confirm, adversarial review r2 P0-6). The old push of a
            // .quit event here was dead code - the message never reached
            // collect(), and dispatch ignored .quit anyway.
            else => {},
        }
    }
};

/// Client coordinates are SIGNED 16-bit pairs: a drag outside the top-left
/// of the window arrives as e.g. 65531 when decoded unsigned, which used to
/// jump the scrollbar drag to end-of-file (adversarial review r2, P1-7).
/// Same sign-preserving decode as translate.zig's screenPoint.
fn pointX(lparam: isize) i32 {
    return @as(i16, @bitCast(@as(u16, @intCast(lparam & 0xFFFF))));
}

fn pointY(lparam: isize) i32 {
    return @as(i16, @bitCast(@as(u16, @intCast((lparam >> 16) & 0xFFFF))));
}

fn buttonVk(msg: u32) u32 {
    const W = @import("../c.zig").w;
    return switch (msg) {
        W.WM_LBUTTONDOWN, W.WM_LBUTTONUP => W.VK_LBUTTON,
        W.WM_RBUTTONDOWN, W.WM_RBUTTONUP => W.VK_RBUTTON,
        else => W.VK_MBUTTON,
    };
}

test "event table is bounded and counts everything" {
    const t = std.testing;
    var in: Input = .{};
    var i: usize = 0;
    while (i < max_events + 10) : (i += 1) in.push(.{ .kind = .keyboard });
    try t.expectEqual(max_events, in.count);
    try t.expectEqual(@as(u64, max_events + 10), in.total);
    try t.expectEqual(@as(u64, 10), in.dropped); // full table: the overflow drops
    in.beginFrame();
    try t.expectEqual(@as(usize, 0), in.count);
    try t.expectEqual(@as(?Event, null), in.last());
}

test "shadow collection translates the message classes and ignores the rest" {
    const t = std.testing;
    const W = @import("../c.zig").w;
    var in: Input = .{};

    in.collect(W.WM_KEYDOWN, 'A', 0);
    try t.expectEqual(EventKind.keyboard, in.last().?.kind);
    try t.expectEqual(KeyCode.fromAscii('A'), in.last().?.key);
    try t.expectEqual(@as(u32, 'A'), in.last().?.vk);

    in.collect(W.WM_CHAR, 'a', 0);
    try t.expectEqual(EventKind.text_input, in.last().?.kind);

    in.collect(W.WM_CHAR, 0x17, 0); // control echo: dropped, table unchanged
    try t.expectEqual(EventKind.text_input, in.last().?.kind);

    in.collect(W.WM_MOUSEWHEEL, @as(usize, @as(u16, @bitCast(@as(i16, -120)))) << 16, 0);
    try t.expectEqual(EventKind.wheel, in.last().?.kind);
    try t.expectEqual(@as(i16, -120), in.last().?.wheel_delta);

    in.collect(W.WM_LBUTTONDOWN, 0, (@as(isize, 300) << 16) | 100);
    const mb = in.last().?;
    try t.expectEqual(EventKind.mouse_button, mb.kind);
    try t.expectEqual(KeyCode.mouse_left, mb.button);
    try t.expectEqual(@as(i32, 100), mb.x);
    try t.expectEqual(@as(i32, 300), mb.y);

    const before = in.count;
    in.collect(W.WM_PAINT, 0, 0); // not an input message
    try t.expectEqual(before, in.count);
}

test "one batch keeps press/release order and both halves of a combo" {
    const t = std.testing;
    const W = @import("../c.zig").w;
    var in: Input = .{};
    in.beginFrame();

    // Ctrl down, V down, V up, Ctrl up - exactly the message order Windows
    // posts for one Ctrl+V, collected before anything is dispatched.
    in.collect(W.WM_KEYDOWN, W.VK_CONTROL, 0);
    in.collect(W.WM_KEYDOWN, 'V', 0);
    in.collect(W.WM_KEYUP, 'V', 0);
    in.collect(W.WM_KEYUP, W.VK_CONTROL, 0);
    in.collect(W.WM_CHAR, 0x16, 0); // the control echo: no text, still an event
    try t.expectEqual(@as(usize, 5), in.count);

    const e0 = in.next().?;
    try t.expect(e0.pressed);
    const e1 = in.next().?; // press of the combo key
    try t.expectEqual(KeyCode.fromAscii('V'), e1.key);
    try t.expectEqual(@as(u32, 'V'), e1.vk);
    try t.expect(e1.pressed);
    try t.expect(e1.mods.ctrl == in.mods.ctrl); // sampled at collect time
    const e2 = in.next().?; // its release
    try t.expectEqual(KeyCode.fromAscii('V'), e2.key);
    try t.expect(!e2.pressed); // release follows its press
    const e3 = in.next().?;
    try t.expect(!e3.pressed);
    const echo = in.next().?; // Ctrl+V's echo (0x16) is a text event with no text
    try t.expectEqual(EventKind.text_input, echo.kind);
    try t.expectEqual(@as(u21, 0x16), echo.utf32);
    try t.expectEqual(@as(?Event, null), in.next()); // batch drained exactly once
    try t.expectEqual(@as(?Event, null), in.next());
    // the batch is visible until the next beginFrame
    try t.expectEqual(@as(usize, 5), in.count);
    in.beginFrame();
    try t.expectEqual(@as(?Event, null), in.next());
}

test "wheel bursts keep every delta (sub-120 ticks included)" {
    const t = std.testing;
    const W = @import("../c.zig").w;
    var in: Input = .{};
    in.beginFrame();
    const fine = @as(usize, @as(u16, @bitCast(@as(i16, -8)))) << 16;
    var i: usize = 0;
    while (i < 16) : (i += 1) in.collect(W.WM_MOUSEWHEEL, fine, 0);
    try t.expectEqual(@as(usize, 16), in.count);
    var sum: i32 = 0;
    while (in.next()) |ev| {
        try t.expectEqual(EventKind.wheel, ev.kind);
        sum += ev.wheel_delta;
    }
    try t.expectEqual(@as(i32, -128), sum); // 16 fine ticks == one notch + 8
    // a full-drain frame can never lose the newest pointer position
    in.beginFrame();
    var j: usize = 0;
    while (j < max_events + 4) : (j += 1) in.collect(W.WM_MOUSEMOVE, 0, (@as(isize, @intCast(j)) << 16) | @as(isize, @intCast(j)));
    try t.expectEqual(max_events, in.count);
    try t.expect(in.coalesced > 0);
    try t.expectEqual(@as(i64, max_events + 3), @as(i64, @intCast(in.last().?.x)));
}

test "text input suppression drops exactly the echoed characters" {
    const t = std.testing;
    var in: Input = .{};
    in.beginFrame();
    // a consumed key press announces one text echo: the character is dropped
    var key_ev = in.events[0];
    key_ev.kind = .keyboard;
    key_ev.key = KeyCode.fromAscii('B');
    key_ev.mods = .{ .ctrl = true };
    key_ev.text_input_count = 1;
    in.noteKeyboardOutcome(key_ev, true);
    in.push(.{ .kind = .text_input, .utf32 = 'b' });
    in.push(.{ .kind = .text_input, .utf32 = 'x' });
    try t.expectEqual(@as(u8, 1), in.suppress_text_input); // still armed until drained
    const first = in.next().?;
    try t.expectEqual(@as(u8, 0), in.suppress_text_input); // consumed by the skip
    try t.expectEqual(EventKind.text_input, first.kind);
    try t.expectEqual(@as(u21, 'x'), first.utf32); // only the echo was dropped

    // an unhandled plain key types through
    in.beginFrame();
    var plain = key_ev;
    plain.mods = .{};
    plain.key = KeyCode.fromAscii('A');
    in.noteKeyboardOutcome(plain, false);
    in.push(.{ .kind = .text_input, .utf32 = 'a' });
    try t.expectEqual(@as(u21, 'a'), in.next().?.utf32);

    // Ctrl+<key> that the editor did not handle still suppresses its echo ...
    in.beginFrame();
    in.noteKeyboardOutcome(key_ev, false);
    try t.expectEqual(@as(u8, 1), in.suppress_text_input);
    in.push(.{ .kind = .text_input, .utf32 = 0x02 });
    try t.expectEqual(@as(?Event, null), in.next());
    // ... but Alt is exempt (AltGr types real characters)
    in.beginFrame();
    var altgr = key_ev;
    altgr.mods = .{ .ctrl = true, .alt = true };
    in.noteKeyboardOutcome(altgr, false);
    try t.expectEqual(@as(u8, 0), in.suppress_text_input);
}

test "control-char echoes spend the suppression budget" {
    const t = std.testing;
    const W = @import("../c.zig").w;
    var in: Input = .{};
    in.beginFrame();
    // the dispatcher consumed a printable key press: one echo must be dropped
    in.noteKeyboardOutcome(.{
        .kind = .keyboard,
        .key = KeyCode.fromAscii('F'),
        .vk = 'F',
        .mods = .{ .ctrl = true },
        .text_input_count = 1,
    }, true);
    in.collect(W.WM_CHAR, 0x06, 0); // the echo: no text, but it spends the unit
    in.collect(W.WM_CHAR, 'c', 0); // the next real character must survive
    const first = in.next().?;
    try t.expectEqual(EventKind.text_input, first.kind);
    try t.expectEqual(@as(u21, 'c'), first.utf32);
    try t.expectEqual(@as(?Event, null), in.next());
    try t.expectEqual(@as(u8, 0), in.suppress_text_input);
}

test "a stale suppression budget never eats a real character" {
    // The budget belongs to ONE key press; when that key produced no WM_CHAR
    // (Ctrl+Alt chords / Alt+<key> arrive as WM_SYSKEYDOWN), the budget must
    // expire instead of swallowing whatever the user types next.
    const t = std.testing;
    var in: Input = .{};
    in.beginFrame();
    in.noteKeyboardOutcome(.{
        .kind = .keyboard,
        .key = KeyCode.fromAscii('X'),
        .vk = 'X',
        .mods = .{ .ctrl = true, .alt = true },
        .text_input_count = 1,
    }, true);
    try t.expectEqual(@as(u8, 1), in.suppress_text_input);

    // Inside the window the echo is still dropped (the guard's purpose).
    in.push(.{ .kind = .text_input, .utf32 = 0x18 });
    try t.expectEqual(@as(?Event, null), in.next());
    try t.expectEqual(@as(u8, 0), in.suppress_text_input);

    // Long after the key, an unused budget is stale: the next character is
    // the user's, not an echo.
    in.beginFrame();
    in.noteKeyboardOutcome(.{
        .kind = .keyboard,
        .key = KeyCode.fromAscii('X'),
        .vk = 'X',
        .mods = .{ .ctrl = true, .alt = true },
        .text_input_count = 1,
    }, true);
    in.suppress_armed_tick -|= suppress_ttl_ms + 1; // simulate the wait
    in.push(.{ .kind = .text_input, .utf32 = 'c' });
    const typed = in.next().?;
    try t.expectEqual(@as(u21, 'c'), typed.utf32);
    try t.expectEqual(@as(u8, 0), in.suppress_text_input); // cleared, not spent
}
test "beginFrame clears the derived bits, pushes after it are visible" {
    const t = std.testing;
    const W = @import("../c.zig").w;
    var in: Input = .{};
    // stale frame: a system key and a drained event
    in.collect(W.WM_SYSKEYDOWN, 'X', 1 << 29);
    _ = in.next();
    try t.expect(in.syskey != null);
    in.beginFrame();
    try t.expectEqual(@as(?RawMessage, null), in.syskey);
    try t.expectEqual(@as(usize, 0), in.collected);
    // what is pushed AFTER beginFrame carries its derived bits into dispatch
    in.collect(W.WM_KEYDOWN, W.VK_F8, 0);
    in.push(.{ .kind = .mouse_button, .button = .mouse_left, .x = 7, .y = 9, .pressed = false });
    try t.expectEqual(@as(usize, 2), in.collected);
    const key_ev = in.next().?;
    try t.expectEqual(KeyCode.f8, key_ev.key);
    try t.expectEqual(@as(u8, 0), key_ev.text_input_count);
    try t.expect(key_ev.pressed);
    const mouse_ev = in.next().?;
    try t.expectEqual(@as(i32, 7), mouse_ev.x);
    try t.expect(!mouse_ev.pressed);
}

test "system keys keep the raw message for the DefWindowProc replay" {
    const t = std.testing;
    const W = @import("../c.zig").w;
    var in: Input = .{};
    in.beginFrame();
    in.collect(W.WM_SYSKEYDOWN, W.VK_F4, (1 << 29) | 0x3E);
    const raw = in.syskey.?;
    try t.expectEqual(@as(u32, W.WM_SYSKEYDOWN), raw.code);
    try t.expectEqual(@as(usize, W.VK_F4), raw.wparam);
    try t.expectEqual(@as(isize, (1 << 29) | 0x3E), raw.lparam);
    const ev = in.next().?;
    try t.expect(ev.system);
    try t.expect(ev.mods.alt);
}

test "consumed WM_SYSKEYDOWN printable key does not eat immediate WM_CHAR (P2-22)" {
    const t = std.testing;
    const W = @import("../c.zig").w;
    var in: Input = .{};
    in.beginFrame();
    in.collect(W.WM_SYSKEYDOWN, 'F', 1 << 29);
    const ev = in.next().?;
    try t.expect(ev.system);
    try t.expectEqual(@as(u8, 0), ev.text_input_count);
    in.noteKeyboardOutcome(ev, true);
    try t.expectEqual(@as(u8, 0), in.suppress_text_input);
    in.collect(W.WM_CHAR, 'a', 0);
    const typed = in.next().?;
    try t.expectEqual(EventKind.text_input, typed.kind);
    try t.expectEqual(@as(u21, 'a'), typed.utf32);
}

test "WM_MOUSEHWHEEL carries signed delta and screen coordinates (P2-23)" {
    const t = std.testing;
    var in: Input = .{};
    in.beginFrame();
    const wp: usize = @as(usize, @as(u16, @bitCast(@as(i16, 120)))) << 16;
    const lp: isize = (@as(isize, 320) << 16) | 640;
    in.collect(0x020E, wp, lp);
    const ev = in.next().?;
    try t.expectEqual(EventKind.wheel, ev.kind);
    try t.expectEqual(translate.Axis.horizontal, ev.axis);
    try t.expectEqual(@as(i16, 120), ev.wheel_delta);
    try t.expectEqual(@as(i32, 640), ev.screen_x);
    try t.expectEqual(@as(i32, 320), ev.screen_y);
}
