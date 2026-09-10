//! Windows platform layer (plan §4.1).
//!
//! Every Win32 window/message/system call the editor needs is funneled through this
//! file; src/c.zig keeps the raw declarations only. Layer rule (tools/check_layers.ps1):
//! this file must not import input/, widgets/, paint.zig, render.zig or app.zig.
const std = @import("std");
const builtin = @import("builtin");
const w = @import("../c.zig").w;

pub const Handle = w.HWND;
pub const Instance = w.HINSTANCE;
pub const Hdc = w.HDC;
pub const Messenger = w.MSG;

pub const Size = struct { w: i32, h: i32 };
pub const Point = struct { x: i32, y: i32 };
pub const Rect = struct { x: i32, y: i32, w: i32, h: i32 };

pub const Message = struct {
    handle: Handle,
    code: u32,
    wparam: w.WPARAM,
    lparam: w.LPARAM,
};

pub const MessageProc = *const fn (Handle, u32, w.WPARAM, w.LPARAM) callconv(.winapi) w.LRESULT;

/// Timer ids are platform-owned so business code never juggles raw u32 ids.
pub const TimerId = enum(u32) {
    disk_poll = 1,
    frame_pump = 2,
    notify_fade = 4,
};

pub const Window = struct {
    handle: Handle = null,
    instance: Instance = null,
    client_w: i32 = 0,
    client_h: i32 = 0,
};

pub const PaintSession = struct {
    handle: Handle,
    ps: w.PAINTSTRUCT,
};

var quit_requested: bool = false;

/// Declare DPI awareness BEFORE any window/DC exists: without it Windows
/// bitmap-stretches the 96-dpi output and text looks blurry (one reason focus
/// looks sharper).
pub fn setup() void {
    _ = w.SetProcessDPIAware();
}

pub const CreateOptions = struct {
    class_name: [*:0]const u16,
    title: [*:0]const u16,
    client_w: i32,
    client_h: i32,
    proc: MessageProc,
    user: ?*anyopaque = null,
    /// RT_ICON resource id embedded by src/assets/icon.rc
    icon_resource: u16 = 2,
};

pub fn createWindow(o: CreateOptions) !Window {
    const hinstance = w.GetModuleHandleW(null);

    // Debug-only dodge: LoadImageW's shared icon handles are not always 8-aligned,
    // and Zig's safe-mode pointer casts assert alignment (the value is a real
    // HICON at C level, so ReleaseFast is fine without).
    const dbg = builtin.mode == .Debug;
    const icon_big = w.LoadImageW(hinstance, @ptrFromInt(o.icon_resource), w.IMAGE_ICON, 0, 0, w.LR_DEFAULTSIZE);
    const sm_w = w.GetSystemMetrics(w.SM_CXSMICON);
    const sm_h = w.GetSystemMetrics(w.SM_CYSMICON);
    const icon_small = w.LoadImageW(hinstance, @ptrFromInt(o.icon_resource), w.IMAGE_ICON, sm_w, sm_h, w.LR_SHARED);

    const wc = w.WNDCLASSEXW{
        .cbSize = @sizeOf(w.WNDCLASSEXW),
        .style = w.CS_HREDRAW | w.CS_VREDRAW | w.CS_OWNDC | w.CS_DBLCLKS,
        .lpfnWndProc = o.proc,
        .hInstance = hinstance,
        .hCursor = w.LoadCursorW(null, @ptrFromInt(32512)), // IDC_ARROW (mingw token-paste macro is unusable)
        .lpszClassName = o.class_name,
        .hbrBackground = null,
        .hIcon = if (dbg) null else @ptrCast(@alignCast(icon_big)),
        .hIconSm = if (dbg) null else @ptrCast(@alignCast(icon_small)),
        .cbClsExtra = 0,
        .cbWndExtra = 0,
        .lpszMenuName = null,
    };

    if (w.RegisterClassExW(&wc) == 0) {
        const err = w.GetLastError();
        if (err != 1410) return error.Win32Failed; // 1410 = already registered
    }

    // focus uses a standard overlapped frame (WINDOWED_STYLE :: WS_OVERLAPPEDWINDOW
    // in modules/Window_Creation/windows.jai): Windows draws the caption strip
    // natively and platform_set_border_color recolors it to blend with the theme.
    const style: u32 = w.WS_OVERLAPPEDWINDOW;
    var rect = w.RECT{ .left = 0, .top = 0, .right = o.client_w, .bottom = o.client_h };
    _ = w.AdjustWindowRect(&rect, @intCast(style), 0);

    var out = Window{};
    out.instance = hinstance;
    out.client_w = o.client_w;
    out.client_h = o.client_h;
    out.handle = w.CreateWindowExW(
        0,
        o.class_name,
        o.title,
        style,
        w.CW_USEDEFAULT,
        w.CW_USEDEFAULT,
        rect.right - rect.left,
        rect.bottom - rect.top,
        null,
        null,
        hinstance,
        o.user,
    ) orelse return error.Win32Failed;
    return out;
}

pub fn showWindow(win: Window) void {
    _ = w.ShowWindow(win.handle, w.SW_SHOW);
    _ = w.UpdateWindow(win.handle);
}

pub fn destroyWindow(win: Window) void {
    if (win.handle != null) _ = w.DestroyWindow(win.handle);
}

/// Pump exactly one message (blocking) and dispatch it synchronously into the
/// window proc registered by createWindow. Returns false on WM_QUIT / error.
/// P2 replaces this with waitMessage() + a drained event table; P1 keeps the
/// message-driven behaviour byte-identical.
pub fn pumpMessage() bool {
    var msg: w.MSG = undefined;
    const r = w.GetMessageW(&msg, null, 0, 0);
    if (r == 0 or r == -1) return false;
    _ = w.TranslateMessage(&msg);
    _ = w.DispatchMessageW(&msg);
    return true;
}

pub fn quit() void {
    quit_requested = true;
    w.PostQuitMessage(0);
}

pub fn shouldQuit() bool {
    return quit_requested;
}

pub fn post(win: Window, code: u32, wparam: usize, lparam: isize) void {
    if (win.handle == null) return;
    _ = w.PostMessageW(win.handle, code, @intCast(wparam), @intCast(lparam));
}

pub fn setTimer(win: Window, id: TimerId, ms: u32) void {
    if (win.handle == null) return;
    _ = w.SetTimer(win.handle, @intFromEnum(id), ms, null);
}

pub fn killTimer(win: Window, id: TimerId) void {
    if (win.handle == null) return;
    _ = w.KillTimer(win.handle, @intFromEnum(id));
}

pub fn invalidate(win: Window) void {
    if (win.handle == null) return; // empty handle: no-op (never broadcast)
    _ = w.InvalidateRect(win.handle, null, 1);
}

pub fn updateWindow(win: Window) void {
    if (win.handle == null) return;
    _ = w.UpdateWindow(win.handle);
}

pub fn paintBegin(win: Window) PaintSession {
    var ps: w.PAINTSTRUCT = undefined;
    _ = w.BeginPaint(win.handle, &ps); // PAINTSTRUCT carries the hdc
    return .{ .handle = win.handle, .ps = ps };
}

pub fn paintEnd(s: PaintSession) void {
    _ = w.EndPaint(s.handle, &s.ps);
}

pub fn defaultProc(handle: Handle, code: u32, wparam: w.WPARAM, lparam: w.LPARAM) w.LRESULT {
    return w.DefWindowProcW(handle, code, wparam, lparam);
}

/// Client rect of the window (focus platform/render dimensions split).
pub fn clientSize(win: Window) Size {
    if (win.handle == null) return .{ .w = win.client_w, .h = win.client_h };
    var r: w.RECT = undefined;
    if (w.GetClientRect(win.handle, &r) == 0) return .{ .w = win.client_w, .h = win.client_h };
    return .{ .w = r.right - r.left, .h = r.bottom - r.top };
}

pub fn setTitle(win: Window, title: [*:0]const u16) void {
    if (win.handle == null) return;
    _ = w.SetWindowTextW(win.handle, title);
}

pub fn setUserPointer(handle: Handle, ptr: ?*anyopaque) void {
    _ = w.SetWindowLongPtrW(handle, w.GWLP_USERDATA, @intCast(@intFromPtr(ptr)));
}

pub fn userPointer(handle: Handle) ?*anyopaque {
    const raw = w.GetWindowLongPtrW(handle, w.GWLP_USERDATA);
    if (raw == 0) return null;
    return @ptrFromInt(@as(usize, @intCast(raw)));
}

/// WM_GETICON answer: the HICONs the class registered (keeps the taskbar button
/// deterministic instead of relying on the shell's class-icon fallback).
pub fn classIcon(handle: Handle, small: bool) usize {
    const ic = if (small)
        w.GetClassLongPtrW(handle, w.GCLP_HICONSM)
    else
        w.GetClassLongPtrW(handle, w.GCLP_HICON);
    return @intCast(ic);
}

/// Minimum tracking size in physical pixels (WM_GETMINMAXINFO).
pub fn setMinTrackSize(mmi: *w.MINMAXINFO, w_px: f32, h_px: f32) void {
    mmi.ptMinTrackSize.x = @intFromFloat(w_px);
    mmi.ptMinTrackSize.y = @intFromFloat(h_px);
}

pub fn dpiScale() f32 {
    const dc = w.GetDC(null);
    if (dc == null) return 1.0;
    defer _ = w.ReleaseDC(null, dc);
    return @as(f32, @floatFromInt(w.GetDeviceCaps(dc, w.LOGPIXELSY))) / 96.0;
}
