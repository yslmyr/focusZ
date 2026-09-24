// Transient notification popups (focus-style): small borderless layered
// windows that stack at the bottom of the editor, fade in, hold ~2.5s, then
// fade out. Used for save confirmations, theme switches, build results.
//
// One OS window renders every active message as a row; a 10ms timer drives
// the fade (the palette uses the same SetTimer + UpdateLayeredWindow model).
const std = @import("std");
const w = @import("c.zig").w;
const platform = @import("platform/mod.zig");
const render = @import("render.zig");
const paint_mod = @import("paint/primitives.zig");


pub const max_msgs = 3;
pub const msg_cap = 96;

/// Longest prefix of `text``text` no longer than `cap` that ends on a CODE POINT
/// boundary (fixes-recheck P1 #2 — pure so the boundary rule is
/// unit-tested: the first version of this cut produced invalid UTF-8 for
/// ANY notification merely ending in a multi-byte character).
pub fn truncateCodepoint(text: []const u8, cap: usize) usize {
    var n = @min(text.len, cap);
    if (n < text.len) {
        // A real cut happened: back off continuation bytes AT the cut until
        // n sits on a lead byte (or 0) — that position is a clean boundary
        // (the char starting there lies wholly after the cut).
        while (n > 0 and (text[n] & 0xC0) == 0x80) n -= 1;
    }
    return n;
}


/// A message lives hold_ms, then fades over fade_ms.
const hold_ms: u64 = 2500;
const fade_ms: u64 = 350;
const h_gap: f32 = 10.0; // px @96dpi between the editor edge and the popup

pub const Notify = struct {
    hwnd: w.HWND = null,
    owner: w.HWND = null,
    /// Own GDI+ renderer — see the note on Palette.renderer (notify also paints
    /// into a DIB and hands it to UpdateLayeredWindow).
    renderer: render.Renderer = .{},
    texts: [max_msgs][msg_cap]u8 = undefined,
    lens: [max_msgs]usize = @splat(0),
    shown_at: [max_msgs]u64 = @splat(0), // GetTickCount64 when pushed
    count: usize = 0,
    tracking_timer: bool = false,

    /// Create the hidden popup once at startup (focus: widgets are created
    /// with the window, shown on demand).
    /// Takes the theme by value instead of *App: notify stays OUT of the
    /// upper-module strongly-connected component (app imports the Notify
    /// TYPE; this file needs nothing back — architecture review 2026-09-26,
    /// A5 first-PR edge break alongside the TokenKind extraction).
    pub fn create(self: *Notify, theme: @import("theme.zig").Theme, owner: w.HWND) !void {
        self.owner = owner;
        try self.renderer.startup();
        try self.renderer.makeResources(std.unicode.utf8ToUtf16LeStringLiteral("Consolas"), theme);

        var class_buf: [64:0]u16 = @splat(0);
        try platform.registerToolWindowClass(&class_buf, "FocusedNotify", proc);

        self.hwnd = platform.createWindowEx(
            w.WS_EX_TOOLWINDOW | w.WS_EX_LAYERED | w.WS_EX_TOPMOST,
            @ptrCast(&class_buf),
            @ptrCast(&class_buf),
            w.WS_POPUP,
            100,
            100,
            300,
            80,
            owner,
            null,
            platform.moduleHandle(),
            self, // lpParam -> GWLP_USERDATA
        ) orelse return error.Win32Failed;
    }

    /// Show a transient message. Older messages shift up; the window is
    /// repositioned/resized for the active stack.
    pub fn push(self: *Notify, text: []const u8) void {
        if (self.hwnd == null) return;
        // drop the oldest when full
        if (self.count == max_msgs) {
            for (1..max_msgs) |i| {
                self.texts[i - 1] = self.texts[i];
                self.lens[i - 1] = self.lens[i];
                self.shown_at[i - 1] = self.shown_at[i];
            }
            self.count -= 1;
        }
        const i = self.count;
        const n = truncateCodepoint(text, msg_cap);
        @memcpy(self.texts[i][0..n], text[0..n]);
        self.lens[i] = n;
        self.shown_at[i] = platform.nowTicks();
        self.count += 1;
        self.layout();
        platform.showWindowRaw(self.hwnd, w.SW_SHOWNOACTIVATE);
        self.armTimer();
        self.repaint();
        // Opt-in diagnostics (FOCUSZ_TRACE): the controlled driver asserts the
        // push -> show -> fade chain on these lines.
        render.trace("notify push count={d} text=\"{s}\"", .{ self.count, self.texts[i][0..self.lens[i]] });
    }

    fn armTimer(self: *Notify) void {
        if (!self.tracking_timer) {
            platform.setTimer(.{ .handle = self.hwnd }, .notify_fade, 10);
            self.tracking_timer = true;
        }
    }

    /// Position the popup over the owner's bottom-center, sized to content.
    fn layout(self: *Notify) void {
        var ow: w.RECT = undefined;
        _ = platform.getWindowRect(self.owner, &ow);
        const scale = self.renderer.dpi_scale;
        const lh = self.renderer.line_height;
        const row_h = lh + 8.0 * scale;
        const h: i32 = @intFromFloat(row_h * @as(f32, @floatFromInt(self.count)) + 10.0 * scale);
        // width follows the widest message, clamped
        var max_w: f32 = 120.0 * scale;
        for (0..self.count) |i| {
            const tw = self.renderer.measureText(self.texts[i][0..self.lens[i]]);
            if (tw > max_w) max_w = tw;
        }
        const width: i32 = @intFromFloat(@min(max_w + 16.0 * scale, 480.0 * scale));
        const x = ow.left + @divTrunc(ow.right - ow.left - width, 2);
        const y = ow.bottom - h - @as(i32, @intFromFloat(44.0 * scale));
        // (create() already sets WS_EX_TOPMOST; HWND_TOP suffices here.)
        _ = platform.setWindowPos(self.hwnd, w.HWND_TOP, x, y, width, h, w.SWP_NOACTIVATE | w.SWP_SHOWWINDOW);
    }

    /// Tick the fade state machine; returns true while anything is visible.
    pub fn update(self: *Notify) bool {
        if (self.count == 0) return false;
        const now = platform.nowTicks();
        var i: usize = 0;
        while (i < self.count) {
            if (now -| self.shown_at[i] > hold_ms + fade_ms) {
                // expired: remove, shift the rest down
                var j = i + 1;
                while (j < self.count) : (j += 1) {
                    self.texts[j - 1] = self.texts[j];
                    self.lens[j - 1] = self.lens[j];
                    self.shown_at[j - 1] = self.shown_at[j];
                }
                self.count -= 1;
            } else i += 1;
        }
        if (self.count == 0) {
            render.trace("notify hide", .{});
            platform.showWindowRaw(self.hwnd, w.SW_HIDE);
            if (self.tracking_timer) {
                platform.killTimer(.{ .handle = self.hwnd }, .notify_fade);
                self.tracking_timer = false;
            }
            return false;
        }
        self.layout();
        self.repaint();
        return true;
    }

    fn repaint(self: *Notify) void {
        platform.invalidateRect(self.hwnd);
    }

    /// Overall alpha: 255 during the hold, easing to 0 through the fade.
    ///
    /// The accumulator tracks how far the OLDEST fading message has come: it
    /// stays 0 while every message is still holding (popup fully opaque) and
    /// walks 0 -> 255 through the fade, which "255 - a" turns into the
    /// 255 -> 0 ramp UpdateLayeredWindow wants. Initialising it to 255 (the
    /// pre-P6 code) made the whole hold phase return alpha 0: the window was
    /// WS_VISIBLE but fully transparent, so the popup only ever flashed while
    /// it faded out - i.e. it never actually showed (FINDINGS #3).
    fn alphaNow(self: *Notify) u8 {
        const now = platform.nowTicks();
        var a: u64 = 0;
        for (self.shown_at[0..self.count]) |t0| {
            const age = now -| t0;
            if (age > hold_ms) {
                const faded = @min((age - hold_ms) * 255 / fade_ms, 255);
                if (faded > a) a = faded;
            }
        }
        return @intCast(255 - a);
    }

    fn paint(self: *Notify, hdc: w.HDC) void {
        const cr = platform.clientRectPx(self.hwnd) orelse return;
        const wpx: i32 = cr.right - cr.left;
        const hpx: i32 = cr.bottom - cr.top;
        if (wpx <= 0 or hpx <= 0) return;

        // Same layered surface as the palette (platform-owned DIB + memory DC).
        var surf = platform.LayeredSurface.create(self.hwnd, hdc, wpx, hpx) orelse return;
        defer surf.destroy();

        self.renderer.createForHdc(surf.mem) catch return;
        const scale = self.renderer.dpi_scale;
        const lh = self.renderer.line_height;
        const row_h = lh + 8.0 * scale;
        const pad = 8.0 * scale;

        paint_mod.drawRoundedRect(&self.renderer, 0, 0, @floatFromInt(wpx), @floatFromInt(hpx), 8.0 * scale, self.renderer.theme_bg);
        var i: usize = 0;
        while (i < self.count) : (i += 1) {
            const y = 5.0 * scale + @as(f32, @floatFromInt(i)) * row_h;
            paint_mod.drawText(&self.renderer, self.texts[i][0..self.lens[i]], pad, y, self.renderer.white_brush);
        }
        self.renderer.releaseGraphics();
        // Premultiplied ARGB + the fade's constant alpha (same pass as the
        // palette); the surface helper owns UpdateLayeredWindow.
        const alpha = self.alphaNow();
        render.trace("notify paint count={d} alpha={d} size={d}x{d}", .{ self.count, alpha, wpx, hpx });
        surf.present(alpha);
    }

    /// Winapi trampoline (same GWLP_USERDATA pattern as the palette).
    fn proc(h: w.HWND, msg: u32, wparam: w.WPARAM, lparam: w.LPARAM) callconv(.winapi) w.LRESULT {
        if (msg == w.WM_NCCREATE) {
            const cs: *const w.CREATESTRUCTW = @ptrFromInt(@as(usize, @intCast(lparam)));
            platform.setWindowLongPtr(h, w.GWLP_USERDATA, @intCast(@intFromPtr(cs.lpCreateParams)));
        }
        const raw = platform.getWindowLongPtr(h, w.GWLP_USERDATA);
        if (raw == 0) return platform.defaultProc(h, msg, wparam, lparam);
        const self: *Notify = @ptrFromInt(@as(usize, @intCast(raw)));
        switch (msg) {
            w.WM_ERASEBKGND => return 1,
            w.WM_TIMER => {
                if (wparam == 4) {
                    _ = self.update();
                    return 0;
                }
            },
            w.WM_PAINT => {
                var ps = platform.beginPaintRaw(h);
                defer platform.endPaintRaw(h, &ps);
                self.paint(ps.hdc);
                return 0;
            },
            w.WM_MOUSEACTIVATE => return w.MA_NOACTIVATE,
            else => {},
        }
        return platform.defaultProc(h, msg, wparam, lparam);
    }
};

test "truncateCodepoint keeps a whole multi-byte tail when nothing is cut" {
    const t = "已保存"; // 9 bytes
    try std.testing.expectEqual(t.len, truncateCodepoint(t, 96));
    try std.testing.expectEqual(t.len, truncateCodepoint(t, t.len));
}

test "truncateCodepoint cuts before a straddling code point" {
    const t = "已保存abc"; // 12 bytes; cap 8 lands inside 存 (bytes 6..8)
    const n = truncateCodepoint(t, 8);
    try std.testing.expect(n <= 8);
    try std.testing.expect(std.unicode.utf8ValidateSlice(t[0..n]));
    try std.testing.expectEqualStrings("已保", t[0..n]); // 存 straddles the cut: dropped whole
}

test "truncateCodepoint honors ASCII boundaries and empty text" {
    try std.testing.expectEqual(@as(usize, 3), truncateCodepoint("abc", 3));
    try std.testing.expectEqual(@as(usize, 3), truncateCodepoint("abcdef", 3));
    try std.testing.expectEqual(@as(usize, 0), truncateCodepoint("", 96));
}
