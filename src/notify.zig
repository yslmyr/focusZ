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
const app_mod = @import("app.zig");

const App = app_mod.App;

pub const max_msgs = 3;
pub const msg_cap = 96;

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
    pub fn create(self: *Notify, a: *App, owner: w.HWND) !void {
        self.owner = owner;
        try self.renderer.startup();
        try self.renderer.makeResources(std.unicode.utf8ToUtf16LeStringLiteral("Consolas"), a.theme);

        var class_buf: [64:0]u16 = @splat(0);
        const n = try std.unicode.utf8ToUtf16Le(class_buf[0..], "FocusedNotify");
        class_buf[n] = 0;

        const wc = w.WNDCLASSW{
            .style = w.CS_HREDRAW | w.CS_VREDRAW,
            .lpfnWndProc = proc,
            .hInstance = w.GetModuleHandleW(null),
            .hCursor = w.LoadCursorW(null, @ptrFromInt(32512)),
            .lpszClassName = @ptrCast(&class_buf),
            .hbrBackground = null,
            .hIcon = null,
            .cbClsExtra = 0,
            .cbWndExtra = 0,
            .lpszMenuName = null,
        };
        if (w.RegisterClassW(&wc) == 0) {
            const err = w.GetLastError();
            if (err != 1410) return error.Win32Failed;
        }

        self.hwnd = w.CreateWindowExW(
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
            w.GetModuleHandleW(null),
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
        const n = @min(text.len, msg_cap);
        @memcpy(self.texts[i][0..n], text[0..n]);
        self.lens[i] = n;
        self.shown_at[i] = platform.nowTicks();
        self.count += 1;
        self.layout();
        _ = w.ShowWindow(self.hwnd, w.SW_SHOWNOACTIVATE);
        self.armTimer();
        self.repaint();
    }

    fn armTimer(self: *Notify) void {
        if (!self.tracking_timer) {
            _ = w.SetTimer(self.hwnd, 4, 10, null);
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
    fn tick(self: *Notify) bool {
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
            _ = w.ShowWindow(self.hwnd, w.SW_HIDE);
            if (self.tracking_timer) {
                _ = w.KillTimer(self.hwnd, 4);
                self.tracking_timer = false;
            }
            return false;
        }
        self.layout();
        self.repaint();
        return true;
    }

    fn repaint(self: *Notify) void {
        if (self.hwnd != null) _ = w.InvalidateRect(self.hwnd, null, 1);
    }

    /// Overall alpha: 255 during the hold, easing to 0 through the fade.
    fn alphaNow(self: *Notify) u8 {
        const now = platform.nowTicks();
        var a: u64 = 255;
        for (self.shown_at[0..self.count]) |t0| {
            const age = now -| t0;
            if (age > hold_ms) {
                const faded = @min((age - hold_ms) * 255 / fade_ms, 255);
                if (faded < a) a = faded;
            }
        }
        return @intCast(255 - a);
    }

    fn paint(self: *Notify, hdc: w.HDC) void {
        var rect: w.RECT = undefined;
        _ = w.GetClientRect(self.hwnd, &rect);
        const wpx: i32 = rect.right - rect.left;
        const hpx: i32 = rect.bottom - rect.top;
        if (wpx <= 0 or hpx <= 0) return;

        var bmi: w.BITMAPINFO = std.mem.zeroes(w.BITMAPINFO);
        bmi.bmiHeader.biSize = @sizeOf(w.BITMAPINFOHEADER);
        bmi.bmiHeader.biWidth = wpx;
        bmi.bmiHeader.biHeight = -hpx;
        bmi.bmiHeader.biPlanes = 1;
        bmi.bmiHeader.biBitCount = 32;
        bmi.bmiHeader.biCompression = w.BI_RGB;
        var bits: ?*anyopaque = null;
        const bmp = w.CreateDIBSection(hdc, &bmi, w.DIB_RGB_COLORS, &bits, null, 0);
        if (bmp == null or bits == null) return;
        defer _ = w.DeleteObject(bmp);
        const mem = w.CreateCompatibleDC(hdc);
        if (mem == null) return;
        defer _ = w.DeleteDC(mem);
        const old = w.SelectObject(mem, bmp);
        defer _ = w.SelectObject(mem, old);
        const px: [*]u32 = @ptrCast(@alignCast(bits.?));
        @memset(px[0..@intCast(wpx * hpx)], 0);

        self.renderer.createForHdc(mem) catch return;
        const scale = self.renderer.dpi_scale;
        const lh = self.renderer.line_height;
        const row_h = lh + 8.0 * scale;
        const pad = 8.0 * scale;

        self.renderer.fillRoundRectArgb(0, 0, @floatFromInt(wpx), @floatFromInt(hpx), 8.0 * scale, self.renderer.theme_bg);
        var i: usize = 0;
        while (i < self.count) : (i += 1) {
            const y = 5.0 * scale + @as(f32, @floatFromInt(i)) * row_h;
            self.renderer.drawText(self.texts[i][0..self.lens[i]], pad, y, self.renderer.white_brush);
        }
        self.renderer.releaseGraphics();

        // premultiply for UpdateLayeredWindow (same pass as the palette)
        for (px[0..@intCast(wpx * hpx)]) |*p| {
            const al: u32 = p.* >> 24;
            if (al == 0 or al == 255) continue;
            const r = ((p.* >> 16) & 0xFF) * al / 255;
            const g = ((p.* >> 8) & 0xFF) * al / 255;
            const b = (p.* & 0xFF) * al / 255;
            p.* = (al << 24) | (r << 16) | (g << 8) | b;
        }
        var blend = w.BLENDFUNCTION{
            .BlendOp = w.AC_SRC_OVER,
            .BlendFlags = 0,
            .SourceConstantAlpha = self.alphaNow(),
            .AlphaFormat = w.AC_SRC_ALPHA,
        };
        var pt_src = w.POINT{ .x = 0, .y = 0 };
        var size = w.SIZE{ .cx = wpx, .cy = hpx };
        _ = w.UpdateLayeredWindow(self.hwnd, null, null, &size, mem, &pt_src, 0, &blend, w.ULW_ALPHA);
    }

    /// Winapi trampoline (same GWLP_USERDATA pattern as the palette).
    fn proc(h: w.HWND, msg: u32, wparam: w.WPARAM, lparam: w.LPARAM) callconv(.winapi) w.LRESULT {
        if (msg == w.WM_NCCREATE) {
            const cs: *const w.CREATESTRUCTW = @ptrFromInt(@as(usize, @intCast(lparam)));
            _ = w.SetWindowLongPtrW(h, w.GWLP_USERDATA, @intCast(@intFromPtr(cs.lpCreateParams)));
        }
        const raw = w.GetWindowLongPtrW(h, w.GWLP_USERDATA);
        if (raw == 0) return w.DefWindowProcW(h, msg, wparam, lparam);
        const self: *Notify = @ptrFromInt(@as(usize, @intCast(raw)));
        switch (msg) {
            w.WM_ERASEBKGND => return 1,
            w.WM_TIMER => {
                if (wparam == 4) {
                    _ = self.tick();
                    return 0;
                }
            },
            w.WM_PAINT => {
                var ps: w.PAINTSTRUCT = undefined;
                const hdc = w.BeginPaint(h, &ps);
                defer _ = w.EndPaint(h, &ps);
                self.paint(hdc);
                return 0;
            },
            w.WM_MOUSEACTIVATE => return w.MA_NOACTIVATE,
            else => {},
        }
        return w.DefWindowProcW(h, msg, wparam, lparam);
    }
};
