//! Input state (plan §4.2.1): the per-frame event table plus the pieces the
//! widgets need. P2a runs in SHADOW MODE - main.zig's message proc pushes events
//! here while the existing handlers keep running unchanged, so the collection
//! path is exercised (and unit-testable) without altering behaviour. P2b flips
//! dispatch over to this table.
const std = @import("std");
const event = @import("event.zig");
const windows = @import("windows.zig");

pub const Event = event.Event;
pub const EventKind = event.EventKind;
pub const KeyCode = event.KeyCode;
pub const Mods = event.Mods;
pub const max_events = 256;

pub const Input = struct {
    /// Per-frame event table (focus's Input.events_this_frame). Fixed storage:
    /// the collection path must never allocate or fail.
    events: [max_events]Event = @splat(.{}),
    count: usize = 0,
    /// Total events ever collected (shadow-mode counter for tests/telemetry).
    total: u64 = 0,
    /// Modifier state of the most recent key event.
    mods: Mods = .{},
    has_focus: bool = true,
    /// Consecutive text_input events to ignore, mirroring focus's
    /// text_input_count bookkeeping (filled by the dispatcher in P2b).
    suppress_text_input: u8 = 0,

    pub fn beginFrame(self: *Input) void {
        self.count = 0;
    }

    pub fn push(self: *Input, ev: Event) void {
        if (self.count < max_events) {
            self.events[self.count] = ev;
            self.count += 1;
        }
        self.total += 1;
    }

    pub fn endFrame(_: *Input) void {}

    pub fn last(self: *const Input) ?Event {
        if (self.count == 0) return null;
        return self.events[self.count - 1];
    }

    /// Shadow-mode collection from a raw window message. Non-input messages are
    /// ignored; nothing here changes what the existing handlers do.
    pub fn collect(self: *Input, msg: u32, wparam: usize, lparam: isize) void {
        const W = @import("../c.zig").w;
        switch (msg) {
            W.WM_KEYDOWN, W.WM_SYSKEYDOWN => {
                const mods = windows.modsNow();
                self.mods = mods;
                self.push(windows.fromKey(@intCast(wparam), lparam, mods));
            },
            W.WM_CHAR => {
                if (windows.fromChar(@intCast(wparam & 0xFFFF))) |ev| self.push(ev);
            },
            W.WM_LBUTTONDOWN, W.WM_RBUTTONDOWN, W.WM_MBUTTONDOWN => {
                const x: i32 = @intCast(lparam & 0xFFFF);
                const y: i32 = @intCast((lparam >> 16) & 0xFFFF);
                self.push(windows.fromMouseButton(buttonVk(msg), x, y, true));
            },
            W.WM_LBUTTONUP, W.WM_RBUTTONUP, W.WM_MBUTTONUP => {
                const x: i32 = @intCast(lparam & 0xFFFF);
                const y: i32 = @intCast((lparam >> 16) & 0xFFFF);
                self.push(windows.fromMouseButton(buttonVk(msg), x, y, false));
            },
            W.WM_MOUSEMOVE => {
                const x: i32 = @intCast(lparam & 0xFFFF);
                const y: i32 = @intCast((lparam >> 16) & 0xFFFF);
                self.push(windows.fromMouseMove(x, y));
            },
            W.WM_MOUSEWHEEL => self.push(windows.fromWheel(wparam)),
            W.WM_CLOSE => self.push(.{ .kind = .quit }),
            else => {},
        }
    }
};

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
