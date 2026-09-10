// Windows platform layer (like focus's modules/Window_Creation + modules/Input)
const std = @import("std");
const windows = @import("std").os.windows;

pub const w = @import("c.zig").w;

pub const Win32Error = error{Win32Failed};

pub fn lastError() Win32Error {
    return error.Win32Failed;
}

pub fn failHr(hr: c_long) !void {
    if (hr < 0) return error.Win32Failed;
}

pub const Window = struct {
    hwnd: w.HWND = null,
    hinstance: w.HINSTANCE = null,
    width: i32 = 0,
    height: i32 = 0,
    quit: bool = false,

    pub fn create(self: *Window, title: [*:0]const u8, width: i32, height: i32) !void {
        self.hinstance = w.GetModuleHandleW(null);
        self.width = width;
        self.height = height;

        var class_name_buf: [64:0]u16 = undefined;
        _ = std.unicode.utf8ToUtf16Le(&class_name_buf, "FocusedEditorWindow");
        const class_name: [*:0]const u16 = &class_name_buf;
        const wc = w.WNDCLASSW{
            .style = w.CS_HREDRAW | w.CS_VREDRAW | w.CS_OWNDC,
            .lpfnWndProc = wndProc,
            .hInstance = self.hinstance,
            .hCursor = w.LoadCursorW(null, @ptrFromInt(32512)),
            .lpszClassName = class_name,
            .hbrBackground = null,
            .hIcon = null,
            .cbClsExtra = 0,
            .cbWndExtra = 0,
            .lpszMenuName = null,
        };

        if (w.RegisterClassW(&wc) == 0) {
            // Already registered is fine (error 1410)
            const err = w.GetLastError();
            if (err != 1410) return error.Win32Failed;
        }

        // Adjust window rect to get exact client area
        var rect = w.RECT{ .left = 0, .top = 0, .right = width, .bottom = height };
        _ = w.AdjustWindowRectEx(&rect, w.WS_OVERLAPPEDWINDOW, 0, 0);

        self.hwnd = w.CreateWindowExW(
            0,
            class_name,
            title,
            w.WS_OVERLAPPEDWINDOW,
            w.CW_USEDEFAULT,
            w.CW_USEDEFAULT,
            rect.right - rect.left,
            rect.bottom - rect.top,
            null,
            null,
            self.hinstance,
            @ptrCast(self),
        ) orelse return error.Win32Failed;

        self.width = width;
        self.height = height;
    }

    pub fn show(self: *Window) void {
        _ = w.ShowWindow(self.hwnd, w.SW_SHOW);
        _ = w.UpdateWindow(self.hwnd);
    }

    pub fn destroy(self: *Window) void {
        if (self.hwnd != null) {
            _ = w.DestroyWindow(self.hwnd);
            self.hwnd = null;
        }
    }
};

// We store the Window pointer in GWLP_USERDATA so wndProc can route messages.
fn wndProc(hwnd: w.HWND, msg: u32, wparam: w.WPARAM, lparam: w.LPARAM) callconv(.winapi) w.LRESULT {
    switch (msg) {
        w.WM_NCCREATE => {
            const cs = @as(*const w.CREATESTRUCTW, @ptrCast(@alignCast(lparam)));
            const win: *Window = @ptrCast(@alignCast(cs.lpCreateParams));
            _ = w.SetWindowLongPtrW(hwnd, w.GWLP_USERDATA, @intFromPtr(win));
            return 1;
        },
        w.WM_DESTROY => {
            w.PostQuitMessage(0);
            return 0;
        },
        else => {},
    }

    const win: ?*Window = @ptrFromInt(w.GetWindowLongPtrW(hwnd, w.GWLP_USERDATA));
    if (win) |wp| {
        // store in userdata-driven callback later
        _ = wp;
    }
    return w.DefWindowProcW(hwnd, msg, wparam, lparam);
}
