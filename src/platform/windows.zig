//! Windows platform layer (plan §4.1).
//!
//! Every Win32 window/message/system call the editor needs is funneled through this
//! file; src/c.zig keeps the raw declarations only. Layer rule (tools/check_layers.ps1):
//! this file must not import input/, widgets/, paint.zig, render.zig or app.zig.
const std = @import("std");
const builtin = @import("builtin");
const w = @import("../c.zig").w;
const num = @import("../num.zig");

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

/// Declare DPI awareness BEFORE any window/DC exists: prefer Per-Monitor V2
/// (Win10 1703+) so multi-monitor setups with mixed scaling stay crisp,
/// falling back to System DPI awareness on older Windows.
pub fn setup() void {
    if (w.GetModuleHandleW(std.unicode.utf8ToUtf16LeStringLiteral("user32.dll"))) |user32| {
        if (w.GetProcAddress(user32, "SetProcessDpiAwarenessContext")) |raw_fn| {
            const SetDpiCtxFn = *const fn (isize) callconv(.winapi) w.BOOL;
            const setDpiCtx: SetDpiCtxFn = @ptrFromInt(@intFromPtr(raw_fn));
            // DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2 = (DPI_AWARENESS_CONTEXT)-4
            if (setDpiCtx(@as(isize, -4)) != 0) return;
        }
    }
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
    /// Restored outer placement in screen coordinates (validatePlacement
    /// already vetted it against the current monitors); null = Windows
    /// default position + the computed client size.
    pos: ?Rect = null,
};

pub fn createWindow(o: CreateOptions) !Window {
    const hinstance = w.GetModuleHandleW(null);

    // Safety-mode dodge: LoadImageW's shared icon handles are not always aligned
    // for HICON's pointer type, and Zig's safety modes (.debug and .safe)
    // assert pointer alignment in @alignCast (at the C level the value is an
    // opaque Win32 handle, so .fast/.small can cast safely).
    const safe_mode = builtin.mode == .debug or builtin.mode == .safe;
    const sm_w = if (safe_mode) 0 else w.GetSystemMetrics(w.SM_CXSMICON);
    const sm_h = if (safe_mode) 0 else w.GetSystemMetrics(w.SM_CYSMICON);
    const icon_big = if (safe_mode) null else w.LoadImageW(hinstance, @ptrFromInt(o.icon_resource), w.IMAGE_ICON, 0, 0, w.LR_DEFAULTSIZE);
    const icon_small = if (safe_mode) null else w.LoadImageW(hinstance, @ptrFromInt(o.icon_resource), w.IMAGE_ICON, sm_w, sm_h, w.LR_SHARED);

    const wc = w.WNDCLASSEXW{
        .cbSize = @sizeOf(w.WNDCLASSEXW),
        .style = w.CS_HREDRAW | w.CS_VREDRAW | w.CS_OWNDC | w.CS_DBLCLKS,
        .lpfnWndProc = o.proc,
        .hInstance = hinstance,
        .hCursor = w.LoadCursorW(null, @ptrFromInt(32512)), // IDC_ARROW (mingw token-paste macro is unusable)
        .lpszClassName = o.class_name,
        .hbrBackground = null,
        .hIcon = if (safe_mode) null else @ptrCast(@alignCast(icon_big)),
        .hIconSm = if (safe_mode) null else @ptrCast(@alignCast(icon_small)),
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
    // Restored placement wins over the default-position + computed-size path.
    const px: i32 = if (o.pos) |p| p.x else w.CW_USEDEFAULT;
    const py: i32 = if (o.pos) |p| p.y else w.CW_USEDEFAULT;
    const pw: i32 = if (o.pos) |p| p.w else rect.right - rect.left;
    const ph: i32 = if (o.pos) |p| p.h else rect.bottom - rect.top;
    out.handle = w.CreateWindowExW(
        0,
        o.class_name,
        o.title,
        style,
        px,
        py,
        pw,
        ph,
        null,
        null,
        hinstance,
        o.user,
    ) orelse return error.Win32Failed;
    return out;
}

pub fn showWindow(win: Window, maximized: bool) void {
    _ = w.ShowWindow(win.handle, if (maximized) w.SW_MAXIMIZE else w.SW_SHOW);
    _ = w.UpdateWindow(win.handle);
}

// ---- window placement persistence (multi-monitor aware) ----

/// Saved outer placement in SCREEN coordinates plus the maximized flag.
pub const Placement = struct { x: i32, y: i32, w: i32, h: i32, maximized: bool = false };

/// Capture the window's placement for persistence. GetWindowPlacement is
/// used (not GetWindowRect) because it also reports where a MAXIMIZED
/// window would restore to; its rcNormalPosition is in workspace
/// coordinates (origin = primary monitor work area), converted here by
/// offsetting with the primary work-area origin.
pub fn capturePlacement(hwnd: Handle) ?Placement {
    if (hwnd == null) return null;
    var wp: w.WINDOWPLACEMENT = undefined;
    wp.length = @sizeOf(w.WINDOWPLACEMENT);
    if (w.GetWindowPlacement(hwnd, &wp) == 0) return null;

    var ox: i32 = 0;
    var oy: i32 = 0;
    const primary = w.MonitorFromPoint(.{ .x = 0, .y = 0 }, w.MONITOR_DEFAULTTOPRIMARY);
    if (@intFromPtr(primary) != 0) {
        var mi = std.mem.zeroes(w.MONITORINFO);
        mi.cbSize = @sizeOf(w.MONITORINFO);
        if (w.GetMonitorInfoW(primary, &mi) != 0) {
            ox = mi.rcWork.left;
            oy = mi.rcWork.top;
        }
    }
    const n = wp.rcNormalPosition;
    return .{
        .x = n.left + ox,
        .y = n.top + oy,
        .w = n.right - n.left,
        .h = n.bottom - n.top,
        .maximized = wp.showCmd == w.SW_SHOWMAXIMIZED,
    };
}

/// Fill `buf` with the current monitors' full rects; returns the count.
/// max_monitors is a hard cap: Windows supports 64 display devices.
const max_monitors: usize = 16;
pub fn monitorRects(buf: []Rect) usize {
    var ctx = struct { out: []Rect, n: usize }{ .out = buf, .n = 0 };
    const Ctx = @TypeOf(ctx);
    const cb = struct {
        fn enumProc(hmon: w.HMONITOR, hdc: w.HDC, rect: ?*w.RECT, data: w.LPARAM) callconv(.winapi) w.BOOL {
            _ = hmon;
            _ = hdc;
            const c: *Ctx = @ptrFromInt(@as(usize, @intCast(data)));
            if (c.n < c.out.len) {
                if (rect) |r| {
                    c.out[c.n] = .{
                        .x = r.left,
                        .y = r.top,
                        .w = r.right - r.left,
                        .h = r.bottom - r.top,
                    };
                    c.n += 1;
                }
            }
            return 1;
        }
    }.enumProc;
    _ = w.EnumDisplayMonitors(null, null, cb, @intCast(@intFromPtr(&ctx)));
    return ctx.n;
}

/// Multi-monitor sanity check for a saved placement: at least one CURRENT
/// monitor must hold a grabbable strip of the window — min(w,100) x
/// min(h,40) px of intersection (a title-bar-sized region). Rejects a
/// window whose monitor was unplugged or whose resolution shrank past
/// reachability; pure so the multi-monitor matrix is unit-testable.
pub fn validatePlacement(p: Placement, monitors: []const Rect) bool {
    if (monitors.len == 0 or p.w <= 0 or p.h <= 0) return false;
    const need_w = @min(p.w, @as(i32, 100));
    const need_h = @min(p.h, @as(i32, 40));
    for (monitors) |m| {
        const ix0 = @max(p.x, m.x);
        const ix1 = @min(p.x + p.w, m.x + m.w);
        const iy0 = @max(p.y, m.y);
        const iy1 = @min(p.y + p.h, m.y + m.h);
        if (ix1 - ix0 >= need_w and iy1 - iy0 >= need_h) return true;
    }
    return false;
}

pub fn destroyWindow(win: Window) void {
    if (win.handle != null) _ = w.DestroyWindow(win.handle);
}

/// Messages drained per non-blocking pump call. The cap keeps a permanently
/// busy queue from starving the frame body.
const nonblocking_pump_max: usize = 256;

/// Block until an OS message, input event, or timer arrives on this thread's
/// message queue. Skips waiting when quit has already been requested.
pub fn waitMessage() void {
    if (quit_requested) return;
    _ = w.WaitMessage();
}

/// Drain up to `nonblocking_pump_max` queued messages without blocking.
/// On `WM_QUIT`, sets `quit_requested = true` and returns `false`; returns
/// `true` once the queue drains (or reaches 256 messages) without quitting.
pub fn pumpMessagesNonBlocking() bool {
    if (quit_requested) return false;
    var msg: w.MSG = undefined;
    var drained: usize = 0;
    while (drained < nonblocking_pump_max and w.PeekMessageW(&msg, null, 0, 0, w.PM_REMOVE) != 0) {
        if (msg.message == w.WM_QUIT) {
            quit_requested = true;
            return false;
        }
        _ = w.TranslateMessage(&msg);
        _ = w.DispatchMessageW(&msg);
        if (quit_requested) return false;
        drained += 1;
    }
    return true;
}

/// True when `win` is an existing window currently minimized (iconic).
/// Always false for a headless/null handle.
pub fn isMinimized(win: Window) bool {
    if (win.handle == null) return false;
    return w.IsIconic(win.handle) != 0;
}

/// Block until the next DWM composition frame (fallback VSync pacing when
/// swapchain Present is occluded or on CPU/GDI+ presentation paths).
pub fn dwmFlush() void {
    _ = w.DwmFlush();
}

/// Messages drained per pump call. The cap keeps a permanently busy queue from
/// starving the input frame: the loop always returns to the frame body.
const pump_batch_max: usize = 64;

/// Pump messages and dispatch them synchronously into the window proc
/// registered by createWindow. The first message blocks; everything already
/// queued after it is drained in the same call (bounded by pump_batch_max),
/// so one pump iteration is one INPUT FRAME: the messages of a burst - a key
/// repeat, a drag's mouse moves, a key press plus the WM_CHAR it produced -
/// are collected together and dispatched in order afterwards (P2b-2).
/// TranslateMessage stays per message, so WM_CHAR keeps its place in the
/// queue and IME input is untouched. Returns false on WM_QUIT / error.
pub fn pumpMessage() bool {
    var msg: w.MSG = undefined;
    const r = w.GetMessageW(&msg, null, 0, 0);
    if (r == 0 or r == -1) return false;
    _ = w.TranslateMessage(&msg);
    _ = w.DispatchMessageW(&msg);
    var drained: usize = 1;
    while (drained < pump_batch_max and w.PeekMessageW(&msg, null, 0, 0, w.PM_REMOVE) != 0) {
        if (msg.message == w.WM_QUIT) return false;
        _ = w.TranslateMessage(&msg);
        _ = w.DispatchMessageW(&msg);
        drained += 1;
    }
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
    _ = w.SetTimer(win.handle, @backingInt(id), ms, null);
}

pub fn killTimer(win: Window, id: TimerId) void {
    if (win.handle == null) return;
    _ = w.KillTimer(win.handle, @backingInt(id));
}

pub fn invalidate(win: Window) void {
    if (win.handle == null) return; // empty handle: no-op (never broadcast)
    _ = w.InvalidateRect(win.handle, null, 0);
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
    mmi.ptMinTrackSize.x = num.clampInt(w.LONG, w_px);
    mmi.ptMinTrackSize.y = num.clampInt(w.LONG, h_px);
}

// ---- system services (P1b) ----

pub fn nowTicks() u64 {
    return w.GetTickCount64();
}

// ---- thin wrappers for the LSP client (layer hard-A: no raw w.<fn> calls
// outside platform/**) ----
pub fn acquireSrwLockExclusive(lock: *w.SRWLOCK) void {
    w.AcquireSRWLockExclusive(lock);
}
pub fn releaseSrwLockExclusive(lock: *w.SRWLOCK) void {
    w.ReleaseSRWLockExclusive(lock);
}
pub fn currentProcessId() u32 {
    return w.GetCurrentProcessId();
}
pub fn fileAttributes(path: [*:0]const u16) u32 {
    return w.GetFileAttributesW(path);
}
pub const invalid_handle: w.HANDLE = w.INVALID_HANDLE_VALUE;
pub fn createDirectory(path: [*:0]const u16) w.BOOL {
    return w.CreateDirectoryW(path, null);
}
pub fn removeDirectory(path: [*:0]const u16) w.BOOL {
    return w.RemoveDirectoryW(path);
}

// ---- stdio child process (LSP client transport) ----
// A child with BIDIRECTIONAL pipes: stdin we write, stdout we read
// (both ends stay OURS — build_system's spawn closes them for EOF, the LSP
// transport needs them open for the session's lifetime). stderr goes to
// NUL: mixing it into stdout would corrupt the JSON-RPC stream, and a
// live reader just for server logs is not worth a second thread (TS
// server stderr is chatty logging; set FOCUSZ_TRACE=time when needed).

pub const StdioProcess = struct {
    hproc: w.HANDLE = null,
    hjob: w.HANDLE = null,
    stdin_write: w.HANDLE = null,
    stdout_read: w.HANDLE = null,
};

/// Blocking read on the child's stdout. Returns bytes read (0 = EOF or
/// error: the process died / pipe broken — the reader thread exits).
pub fn readPipeBlocking(h: w.HANDLE, buf: []u8) usize {
    var got: w.DWORD = 0;
    if (w.ReadFile(h, buf.ptr, @intCast(buf.len), &got, null) == 0) return 0;
    return got;
}

/// Write bytes to the child's stdin, waiting at most `timeout_ms` per
/// chunk. False = the child is gone OR the pipe stayed full past the
/// deadline (a live-but-stuck server). The stdin pipe is created
/// FILE_FLAG_OVERLAPPED, so a full pipe CANCELS instead of blocking
/// forever — the old unbounded WriteFile could pin the caller for eternity
/// while it held the client's write lock, freezing both the reader thread
/// and every UI-side send (review 2026-11-04 P0-2).
pub fn writePipe(h: w.HANDLE, bytes: []const u8, timeout_ms: u32) bool {
    const ev = w.CreateEventW(null, 0, 0, null);
    if (ev == null) return false;
    defer _ = closeHandle(ev);
    var off: usize = 0;
    while (off < bytes.len) {
        var ovl = std.mem.zeroes(w.OVERLAPPED);
        ovl.hEvent = ev;
        var written: w.DWORD = 0;
        const chunk = @min(bytes.len - off, 1 << 16);
        if (writeHandle(h, bytes.ptr + off, @intCast(chunk), &written, &ovl) != 0) {
            // Completed synchronously (buffer had room).
            off += written;
            continue;
        }
        if (w.GetLastError() != w.ERROR_IO_PENDING) return false; // broken pipe
        if (w.WaitForSingleObject(ev, timeout_ms) != w.WAIT_OBJECT_0) {
            // Server not draining: cancel and synchronously await overlapped
            // completion before returning so the kernel never writes to our stack OVERLAPPED.
            _ = w.CancelIoEx(h, &ovl);
            var cancel_written: w.DWORD = 0;
            _ = w.GetOverlappedResult(h, &ovl, &cancel_written, 1);
            return false;
        }
        if (w.GetOverlappedResult(h, &ovl, &written, 0) == 0 or written == 0) return false;
        off += written;
    }
    return true;
}

/// True when the process exited within `ms`.
pub fn waitProcess(p: *const StdioProcess, ms: u32) bool {
    if (p.hproc == null) return true;
    return w.WaitForSingleObject(p.hproc, ms) == 0; // WAIT_OBJECT_0
}

pub fn terminateProcess(p: *const StdioProcess) void {
    if (p.hproc != null) _ = w.TerminateProcess(p.hproc, 1);
}

/// STILL_ACTIVE check (writePipe guard: writing to a dead child's full
/// pipe would block forever while holding the client's write lock).
pub fn processAlive(p: *const StdioProcess) bool {
    if (p.hproc == null) return false;
    var code: w.DWORD = 0;
    if (w.GetExitCodeProcess(p.hproc, &code) == 0) return false;
    return code == 259; // STILL_ACTIVE
}

pub fn processExitCode(p: *const StdioProcess) ?u32 {
    if (p.hproc == null) return null;
    var code: w.DWORD = 0;
    if (w.GetExitCodeProcess(p.hproc, &code) == 0) return null;
    return code;
}

/// Spawn `command` (an already-quoted command line) with stdio pipes.
/// The child-side handles are closed here (EOF semantics); our ends live
/// in the returned struct. Null when pipes/process could not be created.
pub fn spawnStdioProcess(command: []const u8, working_dir: []const u8) ?StdioProcess {
    return spawnStdioProcessImpl(command, working_dir) catch null;
}

fn spawnStdioProcessImpl(command: []const u8, working_dir: []const u8) !StdioProcess {
    const wchar_mod = @import("../wchar.zig");
    var cl_buf: [4096:0]u16 = undefined;
    _ = try wchar_mod.toUtf16Z(cl_buf[0..], command);
    var dir_buf: [1024:0]u16 = undefined;
    var dir_ptr: ?[*:0]const u16 = null;
    if (working_dir.len > 0) {
        if ((wchar_mod.toUtf16Z(dir_buf[0..], working_dir) catch null) != null) {
            dir_ptr = @ptrCast(&dir_buf);
        }
    }

    // Named-pipe pairs (same trick as build_system): our stdout end must
    // be a plain blocking read; FILE_FLAG_OVERLAPPED is not needed here.
    var sa = w.SECURITY_ATTRIBUTES{
        .nLength = @sizeOf(w.SECURITY_ATTRIBUTES),
        .lpSecurityDescriptor = null,
        .bInheritHandle = 1,
    };

    const mk = struct {
        fn pair(name_suffix: u32, inbound: bool, sec: *w.SECURITY_ATTRIBUTES) !PipeEnds {
            const serial = pipe_serial2.fetchAdd(1, .monotonic);
            var name8: [96]u8 = undefined;
            const name = try std.fmt.bufPrint(&name8, "\\\\.\\pipe\\focusZ_lsp_{d}_{d}_{d}", .{ w.GetCurrentProcessId(), name_suffix, serial });
            var name_buf: [96:0]u16 = undefined;
            _ = try wchar_mod.toUtf16Z(name_buf[0..], name);
            // The OUTBOUND (our stdin write) end is opened overlapped so
            // writePipe can bound its waits (review 2026-11-04 P0-2: a
            // live-but-stuck server must not freeze a writer forever).
            // The inbound read end stays a plain blocking pipe.
            const open_mode: u32 = if (inbound) w.PIPE_ACCESS_INBOUND else w.PIPE_ACCESS_OUTBOUND | w.FILE_FLAG_OVERLAPPED;
            // Parent ends stay non-inheritable so child processes never hold
            // duplicate pipe ends open and break EOF semantics.
            const server = w.CreateNamedPipeW(
                @ptrCast(name_buf[0..].ptr),
                open_mode,
                w.PIPE_TYPE_BYTE | w.PIPE_READMODE_BYTE | w.PIPE_WAIT,
                1,
                64 * 1024,
                64 * 1024,
                0,
                null,
            );
            if (server == w.INVALID_HANDLE_VALUE or server == null) return error.Win32Failed;
            errdefer _ = w.CloseHandle(server);
            if (w.SetHandleInformation(server, w.HANDLE_FLAG_INHERIT, 0) == 0) return error.Win32Failed;
            const client_access: u32 = if (inbound) w.GENERIC_WRITE else w.GENERIC_READ;
            const client = createFileW(@ptrCast(name_buf[0..].ptr), client_access, 0, sec, w.OPEN_EXISTING, 0, null);
            if (client == w.INVALID_HANDLE_VALUE or client == null) return error.Win32Failed;
            return .{ .ours = server, .child = client };
        }
    };

    const out = try mk.pair(1, true, &sa); // child stdout -> us
    errdefer {
        _ = w.CloseHandle(out.ours);
        _ = w.CloseHandle(out.child);
    }
    const inp = try mk.pair(2, false, &sa); // us -> child stdin
    errdefer {
        _ = w.CloseHandle(inp.ours);
        _ = w.CloseHandle(inp.child);
    }
    // NUL for stderr (dropped; see the header note).
    const nul = createFileW(std.unicode.utf8ToUtf16LeStringLiteral("NUL"), w.GENERIC_WRITE, 0, &sa, w.OPEN_EXISTING, 0, null);
    const have_nul = nul != w.INVALID_HANDLE_VALUE and nul != null;
    errdefer {
        if (have_nul) _ = w.CloseHandle(nul);
    }

    var si = w.STARTUPINFOW{
        .cb = @sizeOf(w.STARTUPINFOW),
        .dwFlags = w.STARTF_USESTDHANDLES,
        .hStdInput = inp.child,
        .hStdOutput = out.child,
        .hStdError = if (have_nul) nul else out.child,
    };
    var pi = w.PROCESS_INFORMATION{ .hProcess = null, .hThread = null, .dwProcessId = 0, .dwThreadId = 0 };

    // Kill the tree if the editor dies (same job-object guard as builds).
    const job = w.CreateJobObjectW(null, null);
    if (job == w.INVALID_HANDLE_VALUE or job == null) return error.Win32Failed;
    errdefer _ = w.CloseHandle(job);
    var ji = std.mem.zeroes(w.JOBOBJECT_EXTENDED_LIMIT_INFORMATION);
    ji.BasicLimitInformation.LimitFlags = w.JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;
    if (w.SetInformationJobObject(job, w.JobObjectExtendedLimitInformation, &ji, @sizeOf(w.JOBOBJECT_EXTENDED_LIMIT_INFORMATION)) == 0) {
        return error.Win32Failed;
    }

    if (w.CreateProcessW(null, @ptrCast(&cl_buf), null, null, 1, w.CREATE_NO_WINDOW, null, dir_ptr, &si, &pi) == 0) {
        return error.Win32Failed;
    }
    if (w.AssignProcessToJobObject(job, pi.hProcess) == 0) {
        // Same race note as build_system: reap the exit code either way.
    }

    // Child-side ends are the child's now; close ours so EOF works.
    _ = w.CloseHandle(inp.child);
    _ = w.CloseHandle(out.child);
    if (have_nul) _ = w.CloseHandle(nul);
    _ = w.CloseHandle(pi.hThread);
    return .{ .hproc = pi.hProcess, .hjob = job, .stdin_write = inp.ours, .stdout_read = out.ours };
}

pub fn closeStdioProcess(p: *StdioProcess) void {
    if (p.stdin_write != null) _ = w.CloseHandle(p.stdin_write);
    if (p.stdout_read != null) _ = w.CloseHandle(p.stdout_read);
    if (p.hproc != null) _ = w.CloseHandle(p.hproc);
    if (p.hjob != null) _ = w.CloseHandle(p.hjob);
    p.* = .{};
}

const PipeEnds = struct { ours: w.HANDLE, child: w.HANDLE };
var pipe_serial2 = std.atomic.Value(u32).init(0);

// ---- directory watcher (report step #6, focus file_watcher.jai) ----
// One background thread per watched DIRECTORY, ReadDirectoryChangesW in
// blocking mode; each accepted event posts WM_APP+4 to the main window,
// whose handler re-checks the affected files' mtimes. Watching
// per-directory (not per-file): every open file's directory dedupes to a
// couple of handles, and one handle covers saves/renames/deletes of all
// files in it.

/// Page allocator for the watcher's control blocks (process-lifetime
/// objects; the app allocator is arena-flavored in places).
const w_global_alloc = std.heap.page_allocator;

pub const watch_notify_code: u32 = w.WM_APP + 4; // 1=async load, 2/3=build, 0x51=test keys
pub const lsp_notify_code: u32 = w.WM_APP + 7; // LSP diagnostics/hover arrived

/// Opaque watcher state; the app layer owns one per distinct directory.
pub const DirWatcher = struct {
    dir: w.HANDLE = null,
    event: w.HANDLE = null,
    stop_event: w.HANDLE = null,
    thread: ?std.Thread = null,
    /// Set by stop(); checked atomically before waiting and posting.
    stopping: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    notify_hwnd: w.HWND = null,
    /// The watched directory's path (for matching events to slots).
    dir_path: [520:0]u16 = @splat(0),

    const buffer_len = 64 * 1024;

    fn threadMain(self: *DirWatcher) void {
        var buf: [buffer_len]u8 align(4) = undefined;
        var ovl = std.mem.zeroes(w.OVERLAPPED);
        const handles = [2]w.HANDLE{ self.event, self.stop_event };
        while (!self.stopping.load(.acquire)) {
            _ = w.ResetEvent(self.event);
            ovl = std.mem.zeroes(w.OVERLAPPED);
            ovl.hEvent = self.event;
            const ok = w.ReadDirectoryChangesW(
                self.dir,
                &buf,
                buf.len,
                0, // non-recursive: one dir covers its files (focus external_watcher model)
                w.FILE_NOTIFY_CHANGE_FILE_NAME | w.FILE_NOTIFY_CHANGE_LAST_WRITE | w.FILE_NOTIFY_CHANGE_SIZE,
                null,
                &ovl,
                null,
            );
            if (ok == 0 and w.GetLastError() != w.ERROR_IO_PENDING) return; // directory handle died (unplugged/removed)

            const rc = w.WaitForMultipleObjects(2, &handles, 0, w.INFINITE);
            if (rc != w.WAIT_OBJECT_0 or self.stopping.load(.acquire)) {
                _ = w.CancelIoEx(self.dir, &ovl);
                var cancel_bytes: w.DWORD = 0;
                _ = w.GetOverlappedResult(self.dir, &ovl, &cancel_bytes, 1);
                return;
            }
            var bytes: w.DWORD = 0;
            if (w.GetOverlappedResult(self.dir, &ovl, &bytes, 0) == 0) return;

            // Parse the FILE_NOTIFY_INFORMATION chain. Offsets are relative
            // to the record start; a zero NextEntryOffset (at +0) ends the batch.
            // ANY action posts (the handler re-stats and filters): trying
            // to pre-filter actions here lost events — the E2E test showed
            // batches whose FIRST record was not MODIFIED and whose next
            // offset was 0, skimming them posted nothing.
            var off: usize = 0;
            var posted = false;
            while (off + 12 <= bytes) {
                const name_len = std.mem.readInt(u32, buf[off + 8 ..][0..4], .little);
                if (off + 12 + name_len > bytes) break;
                if (!posted and !self.stopping.load(.acquire)) {
                    if (self.notify_hwnd) |h| {
                        _ = w.PostMessageW(h, watch_notify_code, 0, 0);
                    }
                    posted = true; // one post per batch: the handler re-stats
                }
                const next = std.mem.readInt(u32, buf[off + 0 ..][0..4], .little);
                if (next == 0 or next > bytes - off) break;
                off += next;
            }
        }
    }
};

/// Start watching `dir_path_w` (a native UTF-16 directory path, no trailing
/// slash). Returns null when the dir cannot be opened (network/removed).
pub fn startDirWatcher(dir_path_w: []const u16, notify_hwnd: w.HWND) ?*DirWatcher {
    return startDirWatcherImpl(dir_path_w, notify_hwnd) catch null;
}

fn startDirWatcherImpl(dir_path_w: []const u16, notify_hwnd: w.HWND) !*DirWatcher {
    const self = try w_global_alloc.create(DirWatcher);
    errdefer w_global_alloc.destroy(self);
    self.* = .{};
    self.notify_hwnd = notify_hwnd;
    const n = @min(dir_path_w.len, self.dir_path.len - 1);
    @memcpy(self.dir_path[0..n], dir_path_w[0..n]);

    // FILE_SHARE_ALL: other writers must keep full access to the directory.
    self.dir = w.CreateFileW(
        @ptrCast(&self.dir_path),
        w.FILE_LIST_DIRECTORY,
        w.FILE_SHARE_READ | w.FILE_SHARE_WRITE | w.FILE_SHARE_DELETE,
        null,
        w.OPEN_EXISTING,
        w.FILE_FLAG_BACKUP_SEMANTICS | w.FILE_FLAG_OVERLAPPED,
        null,
    );
    if (@intFromPtr(self.dir) == 0 or @intFromPtr(self.dir) == std.math.maxInt(usize)) {
        return error.Win32Failed;
    }
    errdefer _ = w.CloseHandle(self.dir);

    self.event = w.CreateEventW(null, 1, 0, null);
    if (self.event == null) return error.Win32Failed;
    errdefer _ = w.CloseHandle(self.event);

    self.stop_event = w.CreateEventW(null, 1, 0, null);
    if (self.stop_event == null) return error.Win32Failed;
    errdefer _ = w.CloseHandle(self.stop_event);

    self.thread = try std.Thread.spawn(.{}, DirWatcher.threadMain, .{self});
    return self;
}

pub fn stopDirWatcher(dw: *DirWatcher) void {
    dw.stopping.store(true, .seq_cst);
    if (dw.stop_event != null) _ = w.SetEvent(dw.stop_event);
    if (dw.dir != null) _ = w.CancelIoEx(dw.dir, null);
    if (dw.thread) |t| t.join();
    if (dw.dir != null) _ = w.CloseHandle(dw.dir);
    if (dw.event != null) _ = w.CloseHandle(dw.event);
    if (dw.stop_event != null) _ = w.CloseHandle(dw.stop_event);
    w_global_alloc.destroy(dw);
}

/// Split a full file path into (dir_w, name) for watcher matching.
pub fn splitDirOfFile(full_path: []const u8, dir_out: []u16) ?[]const u16 {
    const dir = std.fs.path.dirname(full_path) orelse return null;
    const n = wchar_toUtf16Dir(dir, dir_out) catch return null;
    return dir_out[0..n];
}

fn wchar_toUtf16Dir(s: []const u8, out: []u16) !usize {
    if (!std.unicode.utf8ValidateSlice(s)) return error.InvalidUtf8;
    var i: usize = 0;
    var it = std.unicode.Utf8Iterator{ .bytes = s, .i = 0 };
    while (it.nextCodepoint()) |cp| {
        const units: usize = if (cp < 0x10000) 1 else 2;
        if (i + units > out.len) return error.NoSpace;
        if (cp < 0x10000) {
            out[i] = @intCast(cp);
            i += 1;
        } else {
            const v = cp - 0x10000;
            out[i] = @intCast(0xD800 + (v >> 10));
            out[i + 1] = @intCast(0xDC00 + (v & 0x3FF));
            i += 2;
        }
    }
    return i;
}

/// Sleep the calling thread. The editor itself never sleeps on the UI thread;
/// tests use this to pace a real-world delay (an input budget that must
/// expire, a blink phase, ...).
pub fn sleepMs(ms: u32) void {
    w.Sleep(ms);
}

/// The user's UI language (LANGID). i18n maps the primary language to a
/// shipped translation; everything unshipped falls back to English.
pub fn userDefaultUiLangId() u16 {
    return w.GetUserDefaultUILanguage();
}

pub fn queryCounter() u64 {
    var li: w.LARGE_INTEGER = undefined;
    _ = w.QueryPerformanceCounter(&li);
    return @intCast(li.QuadPart);
}

pub fn queryFrequency() u64 {
    var li: w.LARGE_INTEGER = undefined;
    _ = w.QueryPerformanceFrequency(&li);
    return @intCast(li.QuadPart);
}

/// True when the clipboard is currently openable by ANY caller (a probe:
/// OpenClipboard + immediate CloseClipboard). Distinguishes "another
/// process wedged the clipboard machine-wide" (environment - tests skip)
/// from "our own copy path is broken" (a real failure the tests must
/// report, rectification round test-guard note).
pub fn clipboardAccessible() bool {
    if (w.OpenClipboard(null) != 0) {
        _ = w.CloseClipboard();
        return true;
    }
    return false;
}

/// OpenClipboard with a bounded retry. Sole ownership is momentary and racy:
/// any clipboard manager, another editor window, or a process being torn down
/// can hold it for a few ms, and the old single-shot call dropped the copy on
/// the floor (a Ctrl+C that silently copies nothing; the same race made the
/// paste round-trip test flap when a just-killed instance was still the
/// clipboard owner). ~40ms worst case, only while contended.
fn openClipboard(owner: Handle) bool {
    var attempt: usize = 0;
    while (attempt < 5) : (attempt += 1) {
        if (w.OpenClipboard(owner) != 0) return true;
        sleepMs(10);
    }
    return false;
}

/// CF_UNICODETEXT write. The UTF-8 -> UTF-16 conversion stays with the callers
/// (it is a text utility, not a platform service).
pub fn clipboardWrite(owner: Handle, utf16: []const u16) void {
    if (!openClipboard(owner)) return;
    defer _ = w.CloseClipboard();
    _ = w.EmptyClipboard();
    const bytes = w.GlobalAlloc(w.GMEM_MOVEABLE, (utf16.len + 1) * 2);
    if (bytes == null) return;
    const dst = w.GlobalLock(bytes);
    if (dst == null) {
        _ = w.GlobalFree(bytes);
        return;
    }
    const dst16: [*]align(1) u16 = @ptrCast(dst);
    @memcpy(dst16[0..utf16.len], utf16);
    dst16[utf16.len] = 0;
    _ = w.GlobalUnlock(bytes);
    _ = w.SetClipboardData(w.CF_UNICODETEXT, bytes);
}

/// CF_UNICODETEXT read: raw UTF-16 units (caller converts and frees).
pub fn clipboardReadUtf16(alloc: std.mem.Allocator, owner: Handle) ?[]u16 {
    if (!openClipboard(owner)) return null;
    defer _ = w.CloseClipboard();
    const handle = w.GetClipboardData(w.CF_UNICODETEXT);
    if (handle == null) return null;
    const src = w.GlobalLock(handle);
    if (src == null) return null;
    defer _ = w.GlobalUnlock(handle);
    const src16: [*]align(1) const u16 = @ptrCast(src);
    // Bound the NUL scan by the allocation's real size (adversarial review
    // r2, P0-4/P1-6): the old loop tested src16[len] BEFORE its 32768 cap,
    // reading past a non-NUL-terminated HGLOBAL written by another process,
    // and the cap itself silently truncated big pastes.
    const cap = w.GlobalSize(handle) / 2;
    var len: usize = 0;
    while (len < cap and src16[len] != 0) len += 1;
    const out = alloc.alloc(u16, len) catch return null;
    @memcpy(out, src16[0..len]);
    return out;
}

pub fn fileSize(path_w: [*:0]const u16) u64 {
    var data: w.WIN32_FILE_ATTRIBUTE_DATA = undefined;
    if (w.GetFileAttributesExW(path_w, w.GetFileExInfoStandard, &data) == 0) return 0;
    return (@as(u64, data.nFileSizeHigh) << 32) | data.nFileSizeLow;
}

pub fn fileMtime(path_w: [*:0]const u16) ?u64 {
    var data: w.WIN32_FILE_ATTRIBUTE_DATA = undefined;
    if (w.GetFileAttributesExW(path_w, w.GetFileExInfoStandard, &data) == 0) return null;
    return (@as(u64, data.ftLastWriteTime.dwHighDateTime) << 32) | data.ftLastWriteTime.dwLowDateTime;
}

/// Cursor position in client coordinates (scrollbar proximity uses it).
pub fn cursorPos(win: Window) ?Point {
    if (win.handle == null) return null;
    var pt: w.POINT = undefined;
    if (w.GetCursorPos(&pt) == 0) return null;
    if (w.ScreenToClient(win.handle, &pt) == 0) return null;
    return .{ .x = pt.x, .y = pt.y };
}

/// Launch another instance of this executable (focus open_another_editor_instance).
pub fn spawnSelf() void {
    var exe_buf: [1024]u16 = undefined;
    const n = w.GetModuleFileNameW(null, &exe_buf, exe_buf.len);
    if (n == 0) return;
    var si = std.mem.zeroes(w.STARTUPINFOW);
    si.cb = @sizeOf(w.STARTUPINFOW);
    var pi = std.mem.zeroes(w.PROCESS_INFORMATION);
    var cmd_line: [1100]u16 = @splat(0);
    @memcpy(cmd_line[0..n], exe_buf[0..n]);
    cmd_line[n] = 0;
    if (w.CreateProcessW(null, &cmd_line, null, null, 0, 0, null, null, &si, &pi) != 0) {
        _ = w.CloseHandle(pi.hProcess);
        _ = w.CloseHandle(pi.hThread);
    }
}

/// Shell-open a file/folder (focus platform_open_in_explorer).
pub fn openPath(path_w: [*:0]const u16) void {
    _ = w.ShellExecuteW(null, null, path_w, null, null, 1);
}

/// focus platform_set_border_color: caption color + immersive dark mode.
/// (DWM attribute ids 35 / 20 - newer than the SDK names we bind.)
pub fn setDarkCaption(win: Window, argb: u32) void {
    if (win.handle == null) return;
    const r8: u32 = (argb >> 16) & 0xFF;
    const g8: u32 = (argb >> 8) & 0xFF;
    const b8: u32 = argb & 0xFF;
    const caption_col: u32 = 0x00000000 | (b8 << 16) | (g8 << 8) | r8;
    _ = w.DwmSetWindowAttribute(win.handle, 35, &caption_col, @sizeOf(u32));
    const dark: u32 = 1;
    _ = w.DwmSetWindowAttribute(win.handle, 20, &dark, @sizeOf(u32));
}

/// focus toggle_fullscreen (Window_Creation/windows.jai): entering strips the
/// frame and covers the whole monitor; leaving restores the saved style + rect.
pub fn setFullscreen(win: Window, enter: bool, saved_style: *i32, saved_ex_style: *i32, saved_rect: *w.RECT) void {
    if (win.handle == null) return;
    if (enter) {
        saved_style.* = w.GetWindowLongW(win.handle, w.GWL_STYLE);
        saved_ex_style.* = w.GetWindowLongW(win.handle, w.GWL_EXSTYLE);
        var wr = w.RECT{ .left = 0, .top = 0, .right = 0, .bottom = 0 };
        _ = w.GetWindowRect(win.handle, &wr);
        saved_rect.* = wr;
        _ = w.SetWindowLongW(win.handle, w.GWL_STYLE, saved_style.* & ~@as(i32, w.WS_CAPTION | w.WS_THICKFRAME));
        const bare_ex = saved_ex_style.* & ~@as(
            i32,
            w.WS_EX_DLGMODALFRAME | w.WS_EX_WINDOWEDGE | w.WS_EX_CLIENTEDGE | w.WS_EX_STATICEDGE,
        );
        _ = w.SetWindowLongW(win.handle, w.GWL_EXSTYLE, bare_ex);
        const mon = w.MonitorFromWindow(win.handle, w.MONITOR_DEFAULTTONEAREST);
        var mi = std.mem.zeroes(w.MONITORINFO);
        mi.cbSize = @sizeOf(w.MONITORINFO);
        if (w.GetMonitorInfoW(mon, &mi) != 0) {
            _ = w.SetWindowPos(
                win.handle,
                w.HWND_TOP,
                mi.rcMonitor.left,
                mi.rcMonitor.top,
                mi.rcMonitor.right - mi.rcMonitor.left,
                mi.rcMonitor.bottom - mi.rcMonitor.top,
                w.SWP_NOZORDER | w.SWP_NOACTIVATE | w.SWP_FRAMECHANGED,
            );
        }
    } else {
        _ = w.SetWindowLongW(win.handle, w.GWL_STYLE, saved_style.*);
        _ = w.SetWindowLongW(win.handle, w.GWL_EXSTYLE, saved_ex_style.*);
        const sr = saved_rect.*;
        _ = w.SetWindowPos(
            win.handle,
            w.HWND_TOP,
            sr.left,
            sr.top,
            sr.right - sr.left,
            sr.bottom - sr.top,
            w.SWP_FRAMECHANGED,
        );
    }
}

/// Client rect for a device context (paint's WindowFromDC + GetClientRect).
pub fn dcClientRect(hdc: Hdc) ?Rect {
    const h = w.WindowFromDC(hdc);
    if (h == null) return null;
    var r: w.RECT = undefined;
    if (w.GetClientRect(h, &r) == 0) return null;
    return .{ .x = r.left, .y = r.top, .w = r.right - r.left, .h = r.bottom - r.top };
}

pub fn postRaw(handle: Handle, code: u32, wparam: usize, lparam: isize) void {
    if (handle == null) return;
    _ = w.PostMessageW(handle, code, @intCast(wparam), @intCast(lparam));
}

/// Environment variable into `buf` as UTF-16 units; 0 when unset or too long.
pub fn readEnv(name: [*:0]const u16, buf: []u16) usize {
    const n = w.GetEnvironmentVariableW(name, buf.ptr, @intCast(buf.len));
    if (n == 0 or n >= buf.len) return 0;
    return n;
}

/// Test-only input switch (FOCUSZ_TEST_INPUT=1), resolved once.
///
/// The controlled regression driver (tools/_regctl.ps1) sometimes runs against
/// a LOCKED desktop. Injected modifier state then goes to the secure desktop,
/// so GetKeyState in this thread stays 0 and windows.modsNow() cannot drive
/// Ctrl/Alt bindings. With this switch on, the driver may post WM_APP_TEST_KEY
/// (vk in wparam, modifier bits in lparam) and input.zig will collect the key
/// with those explicit modifiers. Unset in normal runs, so the hook is inert
/// in production; it never changes what a real key press does.
var test_input_checked: bool = false;
var test_input_enabled: bool = false;
pub fn testInputEnabled() bool {
    if (!test_input_checked) {
        test_input_checked = true;
        var buf: [8]u16 = @splat(0);
        const n = readEnv(std.unicode.utf8ToUtf16LeStringLiteral("FOCUSZ_TEST_INPUT"), &buf);
        test_input_enabled = n == 1 and buf[0] == '1';
    }
    return test_input_enabled;
}

fn writeAllToHandle(handle: w.HANDLE, bytes: []const u8) bool {
    var off: usize = 0;
    while (off < bytes.len) {
        const chunk: u32 = @intCast(@min(bytes.len - off, 1 << 30));
        var written: w.DWORD = 0;
        if (w.WriteFile(handle, bytes.ptr + off, chunk, &written, null) == 0) return false;
        if (written == 0) return false;
        off += written;
    }
    return true;
}

/// Overwrite `path` with `bytes`; false on any failure.
pub fn writeFile(path: [*:0]const u16, bytes: []const u8) bool {
    const h = w.CreateFileW(
        path,
        w.GENERIC_WRITE,
        w.FILE_SHARE_READ | w.FILE_SHARE_WRITE,
        null,
        w.CREATE_ALWAYS,
        w.FILE_ATTRIBUTE_NORMAL,
        null,
    );
    if (h == w.INVALID_HANDLE_VALUE or h == null) return false;
    defer _ = w.CloseHandle(h);
    return writeAllToHandle(h, bytes);
}

// ---- IME (input method) window anchoring ----
//
// focus/focusZ never called IMM, so Windows kept the IME composition window and
// the candidate list at ITS default position - the candidate list showed up in
// the window's top-left corner instead of following the caret. Both calls below
// are advisory (an IME may still place its own UI) and both are no-ops without
// an input context, which is the normal case on a machine with no IME.

/// Pin the IME composition window and the candidate list to the client-area
/// point (x, y) - the caret block's top-left, in CLIENT PIXELS.
/// ImmGetContext returning null (no IME, no context, wrong thread) ends the
/// function immediately: never blocks, never fails, nothing to clean up.
pub fn setImeCompositionPos(win: Window, x: i32, y: i32) void {
    if (win.handle == null) return;
    const imc = w.ImmGetContext(win.handle);
    if (imc == null) return;
    defer _ = w.ImmReleaseContext(win.handle, imc);
    // CFS_FORCE_POSITION: place the COMPOSITION window itself at the point
    // (without it some IMEs keep their own window near the default position).
    var cf = w.COMPOSITIONFORM{
        .dwStyle = w.CFS_FORCE_POSITION,
        .ptCurrentPos = .{ .x = x, .y = y },
        .rcArea = std.mem.zeroes(w.RECT),
    };
    _ = w.ImmSetCompositionWindow(imc, &cf);
    // CFS_CANDIDATEPOS: the candidate LIST hangs off the same point
    // (dwIndex 0 = the first candidate list).
    var cand = w.CANDIDATEFORM{
        .dwIndex = 0,
        .dwStyle = w.CFS_CANDIDATEPOS,
        .ptCurrentPos = .{ .x = x, .y = y },
        .rcArea = std.mem.zeroes(w.RECT),
    };
    _ = w.ImmSetCandidateWindow(imc, &cand);
}

/// Match the IME composition window's font to the editor's. Without this the
/// composition string ("ceshi" while picking a candidate) is drawn with the
/// IME's own default: a 96-dpi-sized system face, which is unreadably small in
/// a DPI-aware window (user report: "the pinyin shown before choosing a
/// candidate is tiny"). height_px is the PHYSICAL pixel height (negative
/// lfHeight = character height, the convention IMM expects here); face is the
/// system-installed family name in UTF-16.
/// Same context rules as setImeCompositionPos: no context -> silent no-op.
pub fn setImeCompositionFont(win: Window, face: []const u16, height_px: i32) void {
    if (win.handle == null or height_px <= 0) return;
    const imc = w.ImmGetContext(win.handle);
    if (imc == null) return;
    defer _ = w.ImmReleaseContext(win.handle, imc);
    var lf = std.mem.zeroes(w.LOGFONTW);
    lf.lfHeight = -height_px;
    lf.lfWeight = w.FW_NORMAL;
    lf.lfCharSet = w.DEFAULT_CHARSET;
    lf.lfOutPrecision = w.OUT_TT_PRECIS;
    lf.lfQuality = w.CLEARTYPE_QUALITY;
    const n = @min(face.len, lf.lfFaceName.len - 1);
    var i: usize = 0;
    while (i < n) : (i += 1) lf.lfFaceName[i] = face[i];
    lf.lfFaceName[n] = 0;
    _ = w.ImmSetCompositionFontW(imc, &lf);
}

/// Read back the composition font the IME currently holds for this window
/// (verification/diagnostics: lets a test prove the font really reached the
/// IME, not just that the setter was called). False without an input context.
pub fn imeCompositionFont(win: Window, out: *w.LOGFONTW) bool {
    if (win.handle == null) return false;
    const imc = w.ImmGetContext(win.handle);
    if (imc == null) return false;
    defer _ = w.ImmReleaseContext(win.handle, imc);
    return w.ImmGetCompositionFontW(imc, out) != 0;
}

/// Probe (tests/diagnostics): does this window have an IME input context right
/// now, i.e. could setImeCompositionPos do anything? False for an empty handle,
/// for a window on a machine without an IME, and while another thread owns the
/// context. The positioning path itself never depends on this.
pub fn imeCompositionPosSupported(win: Window) bool {
    if (win.handle == null) return false;
    const imc = w.ImmGetContext(win.handle);
    if (imc == null) return false;
    _ = w.ImmReleaseContext(win.handle, imc);
    return true;
}

// ---- thin, same-shape wrappers (P1c) ----
// These keep the call sites' logic identical - only the "w." prefix becomes
// "platform." - so the migration cannot change behaviour. Anything carrying real
// logic (clipboard, save dialog flow, fullscreen, file metadata, DPI) is a real
// function above, not a wrapper.

pub fn createFileW(path: [*:0]const u16, access: u32, share: u32, sa: ?*w.SECURITY_ATTRIBUTES, disposition: u32, flags: u32, template: w.HANDLE) w.HANDLE {
    return w.CreateFileW(path, access, share, sa, disposition, flags, template);
}

pub fn closeHandle(h: w.HANDLE) w.BOOL {
    return w.CloseHandle(h);
}

pub fn getFileSizeEx(h: w.HANDLE, size: *w.LARGE_INTEGER) w.BOOL {
    return w.GetFileSizeEx(h, size);
}

pub fn readFile(h: w.HANDLE, buf: [*]u8, n: u32, got: *w.DWORD, overlapped: ?*w.OVERLAPPED) w.BOOL {
    return w.ReadFile(h, buf, n, got, overlapped);
}

pub fn writeHandle(h: w.HANDLE, buf: [*]const u8, n: u32, written: *w.DWORD, overlapped: ?*w.OVERLAPPED) w.BOOL {
    return w.WriteFile(h, buf, n, written, overlapped);
}

pub fn getSaveFileNameW(ofn: *w.OPENFILENAMEW) w.BOOL {
    return w.GetSaveFileNameW(ofn);
}

pub fn getCurrentDirectory(len: u32, buf: [*]u16) u32 {
    return w.GetCurrentDirectoryW(len, buf);
}

pub fn getFileAttributes(path: [*:0]const u16) u32 {
    return w.GetFileAttributesW(path);
}

pub fn findFirstFile(path: [*:0]const u16, fd: *w.WIN32_FIND_DATAW) w.HANDLE {
    return w.FindFirstFileW(path, fd);
}

pub fn findNextFile(h: w.HANDLE, fd: *w.WIN32_FIND_DATAW) w.BOOL {
    return w.FindNextFileW(h, fd);
}

pub fn findClose(h: w.HANDLE) w.BOOL {
    return w.FindClose(h);
}

pub fn setForegroundWindow(h: Handle) w.BOOL {
    return w.SetForegroundWindow(h);
}

pub fn setFocus(h: Handle) Handle {
    return w.SetFocus(h);
}

pub fn getModuleFileName(h: w.HINSTANCE, buf: [*]u16, len: u32) u32 {
    return w.GetModuleFileNameW(h, buf, len);
}

pub fn getKeyState(vk: i32) i16 {
    return w.GetKeyState(vk);
}

pub fn postQuitMessage(code: i32) void {
    w.PostQuitMessage(code);
}

pub fn deleteFile(path: [*:0]const u16) w.BOOL {
    return w.DeleteFileW(path);
}

pub fn shellExecute(owner: w.HWND, op: ?[*:0]const u16, file: [*:0]const u16, params: ?[*:0]const u16, dir: ?[*:0]const u16, show: i32) w.HINSTANCE {
    return w.ShellExecuteW(owner, op, file, params, dir, show);
}

pub fn trackMouseEvent(tme: *w.TRACKMOUSEEVENT) w.BOOL {
    return w.TrackMouseEvent(tme);
}

pub fn setCapture(h: Handle) Handle {
    return w.SetCapture(h);
}

pub fn releaseCapture() w.BOOL {
    return w.ReleaseCapture();
}

pub fn postMessage(h: Handle, code: u32, wparam: usize, lparam: isize) w.BOOL {
    return w.PostMessageW(h, code, @intCast(wparam), @intCast(lparam));
}

pub fn screenToClient(h: Handle, pt: *w.POINT) w.BOOL {
    return w.ScreenToClient(h, pt);
}

pub fn setWindowPos(h: Handle, after: Handle, x: i32, y: i32, cx: i32, cy: i32, flags: u32) w.BOOL {
    return w.SetWindowPos(h, after, x, y, cx, cy, flags);
}

pub fn getWindowRect(h: Handle, r: *w.RECT) w.BOOL {
    return w.GetWindowRect(h, r);
}

pub fn getWindowLongW(h: Handle, index: i32) i32 {
    return w.GetWindowLongW(h, index);
}

pub fn setWindowLongW(h: Handle, index: i32, value: i32) i32 {
    return w.SetWindowLongW(h, index, value);
}

pub fn lastError() u32 {
    return w.GetLastError();
}

pub fn loadCursor(id: usize) w.HCURSOR {
    return w.LoadCursorW(null, @ptrFromInt(id));
}

pub fn showWindowRaw(h: Handle, cmd: i32) void {
    if (h != null) _ = w.ShowWindow(h, cmd);
}

pub fn invalidateRect(h: Handle) void {
    if (h != null) _ = w.InvalidateRect(h, null, 0);
}

pub fn updateWindowRaw(h: Handle) void {
    if (h != null) _ = w.UpdateWindow(h);
}

pub fn getFocus() Handle {
    return w.GetFocus();
}

/// Client rect of a window (raw RECT; the popups need the pixel size).
pub fn clientRectPx(h: Handle) ?w.RECT {
    var r: w.RECT = undefined;
    if (w.GetClientRect(h, &r) == 0) return null;
    return r;
}

pub fn setWindowLongPtr(h: Handle, index: i32, value: isize) void {
    _ = w.SetWindowLongPtrW(h, index, value);
}

pub fn getWindowLongPtr(h: Handle, index: i32) isize {
    return w.GetWindowLongPtrW(h, index);
}

/// BeginPaint/EndPaint without the Window wrapper (the popup procs own a
/// PAINTSTRUCT and nothing else).
pub fn beginPaintRaw(h: Handle) w.PAINTSTRUCT {
    var ps: w.PAINTSTRUCT = undefined;
    _ = w.BeginPaint(h, &ps);
    return ps;
}

pub fn endPaintRaw(h: Handle, ps: *w.PAINTSTRUCT) void {
    _ = w.EndPaint(h, ps);
}

/// Offscreen 32bpp top-down DIB + memory DC: the surface the layered popups
/// (palette / notify) draw into before handing it to UpdateLayeredWindow.
/// Owns the GDI objects and releases them in destroy(); `present` does the
/// premultiply pass UpdateLayeredWindow expects and blits it with the given
/// constant alpha.
pub const LayeredSurface = struct {
    hwnd: Handle,
    mem: Hdc,
    bmp: w.HBITMAP,
    old: w.HGDIOBJ,
    px: [*]u32,
    wpx: i32,
    hpx: i32,

    /// `hdc` only needs to be a screen-compatible DC (the window's own DC or
    /// GetDC(null)); the created DIB is screen-format, not DC-format.
    pub fn create(hwnd: Handle, hdc: Hdc, wpx: i32, hpx: i32) ?LayeredSurface {
        if (wpx <= 0 or hpx <= 0) return null;
        var bmi: w.BITMAPINFO = std.mem.zeroes(w.BITMAPINFO);
        bmi.bmiHeader.biSize = @sizeOf(w.BITMAPINFOHEADER);
        bmi.bmiHeader.biWidth = wpx;
        bmi.bmiHeader.biHeight = -hpx; // top-down
        bmi.bmiHeader.biPlanes = 1;
        bmi.bmiHeader.biBitCount = 32;
        bmi.bmiHeader.biCompression = w.BI_RGB;
        var bits: ?*anyopaque = null;
        const bmp = w.CreateDIBSection(hdc, &bmi, w.DIB_RGB_COLORS, &bits, null, 0);
        if (bmp == null or bits == null) return null;
        const mem = w.CreateCompatibleDC(hdc);
        if (mem == null) {
            _ = w.DeleteObject(bmp);
            return null;
        }
        const old = w.SelectObject(mem, bmp);
        const px: [*]u32 = @ptrCast(@alignCast(bits.?));
        @memset(px[0..@intCast(wpx * hpx)], 0); // fully transparent start
        return .{ .hwnd = hwnd, .mem = mem, .bmp = bmp, .old = old, .px = px, .wpx = wpx, .hpx = hpx };
    }

    pub fn destroy(self: *LayeredSurface) void {
        _ = w.SelectObject(self.mem, self.old);
        _ = w.DeleteObject(self.bmp);
        _ = w.DeleteDC(self.mem);
    }

    pub fn pixels(self: *LayeredSurface) []u32 {
        return self.px[0..@intCast(self.wpx * self.hpx)];
    }

    /// Premultiply the antialiased edge pixels and composite the surface onto
    /// the layered window with `alpha` as the constant blend factor.
    pub fn present(self: *LayeredSurface, alpha: u8) void {
        for (self.pixels()) |*p| {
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
            .SourceConstantAlpha = alpha,
            .AlphaFormat = w.AC_SRC_ALPHA,
        };
        var pt_src = w.POINT{ .x = 0, .y = 0 };
        var size = w.SIZE{ .cx = self.wpx, .cy = self.hpx };
        _ = w.UpdateLayeredWindow(self.hwnd, null, null, &size, self.mem, &pt_src, 0, &blend, w.ULW_ALPHA);
    }
};

pub fn getConsoleWindow() Handle {
    return w.GetConsoleWindow();
}

/// Attach to the parent process's console (0xFFFFFFFF = ATTACH_PARENT_PROCESS).
pub fn attachConsole(pid: u32) bool {
    return w.AttachConsole(pid) != 0;
}

pub fn getStdHandle(which: w.DWORD) w.HANDLE {
    return w.GetStdHandle(which);
}

/// Redirect a std handle only when a valid fallback exists (focusZ's console
/// mode redirects the GUI subsystem's null handles to the parent console).
pub fn setStdHandle(which: w.DWORD, h: w.HANDLE) void {
    if (h != w.INVALID_HANDLE_VALUE) _ = w.SetStdHandle(which, h);
}

/// Screen (null) or window DC. Every caller releases it with releaseDC.
pub fn getDC(h: Handle) Hdc {
    return w.GetDC(h);
}

pub fn releaseDC(h: Handle, hdc: Hdc) void {
    _ = w.ReleaseDC(h, hdc);
}

/// Flush the GDI batch queue (offscreen test readbacks depend on it).
pub fn gdiFlush() void {
    _ = w.GdiFlush();
}

pub fn moduleHandle() Instance {
    return w.GetModuleHandleW(null);
}

pub fn registerClass(wc: *const w.WNDCLASSW) u16 {
    return w.RegisterClassW(wc);
}

/// Absolute directory of the running executable, UTF-8, into `buf`
/// (architecture review 2026-09-26, A7: the global focus-config lookup
/// claimed "exe-dir" while resolving CWD-relative paths).
pub fn exeDirPath(buf: []u8) ?[]const u8 {
    var wbuf: [1024]u16 = undefined;
    const n = w.GetModuleFileNameW(null, &wbuf, wbuf.len);
    if (n == 0 or n >= wbuf.len) return null;
    var len: usize = n;
    while (len > 0 and wbuf[len - 1] != '\\' and wbuf[len - 1] != '/') len -= 1;
    if (len == 0) return null;
    len -= 1; // drop the trailing separator: directory only
    const out = @import("../wchar.zig").utf16LeToUtf8Bounded(buf, wbuf[0..len]) catch return null;
    return buf[0..out];
}

/// Shared floating-tool-window class registration (palette / notify;
/// architecture review 2026-09-26, B5): the two windows used to spell the
/// same WNDCLASSW + RegisterClassW boilerplate, each tolerating
/// ERROR_CLASS_ALREADY_EXISTS (1410) after a restart-in-place. Fills
/// `class_buf` with the NUL-terminated class name.
pub fn registerToolWindowClass(class_buf: *[64:0]u16, name: []const u8, proc: w.WNDPROC) !void {
    _ = try @import("../wchar.zig").toUtf16Z(class_buf, name);
    const wc = w.WNDCLASSW{
        .style = w.CS_HREDRAW | w.CS_VREDRAW,
        .lpfnWndProc = proc,
        .hInstance = moduleHandle(),
        .hCursor = loadCursor(32512), // IDC_ARROW
        .lpszClassName = @ptrCast(class_buf),
        .hbrBackground = null,
        .hIcon = null,
        .cbClsExtra = 0,
        .cbWndExtra = 0,
        .lpszMenuName = null,
    };
    if (registerClass(&wc) == 0) {
        const err = lastError();
        if (err != 1410) return error.Win32Failed;
    }
}

/// Thin CreateWindowExW passthrough (the pixel tests build their own window
/// class; production windows go through createWindow above).
pub fn createWindowEx(
    ex_style: u32,
    class_name: [*:0]const u16,
    title: [*:0]const u16,
    style: u32,
    x: i32,
    y: i32,
    cx: i32,
    cy: i32,
    parent: Handle,
    menu: w.HMENU,
    instance: Instance,
    param: ?*anyopaque,
) ?Handle {
    return w.CreateWindowExW(ex_style, class_name, title, style, x, y, cx, cy, parent, menu, instance, param);
}

pub fn destroyWindowRaw(h: Handle) void {
    if (h != null) _ = w.DestroyWindow(h);
}

pub fn createCompatibleDC(hdc: Hdc) Hdc {
    return w.CreateCompatibleDC(hdc);
}

pub fn deleteDC(hdc: Hdc) void {
    if (hdc != null) _ = w.DeleteDC(hdc);
}

pub fn createCompatibleBitmap(hdc: Hdc, cx: i32, cy: i32) w.HBITMAP {
    return w.CreateCompatibleBitmap(hdc, cx, cy);
}

pub fn selectObject(hdc: Hdc, obj: w.HGDIOBJ) w.HGDIOBJ {
    return w.SelectObject(hdc, obj);
}

pub fn deleteObject(obj: w.HGDIOBJ) void {
    if (obj != null) _ = w.DeleteObject(obj);
}

pub fn getDIBits(hdc: Hdc, bmp: w.HBITMAP, start: u32, lines: u32, bits: ?*anyopaque, info: *w.BITMAPINFO, usage: u32) i32 {
    return w.GetDIBits(hdc, bmp, start, lines, bits, info, usage);
}

pub fn setWindowText(h: Handle, text: [*:0]const u16) w.BOOL {
    return w.SetWindowTextW(h, text);
}
/// Map a focus key name to a Win32 virtual key (focus's STRING_TO_CODE_MAP,
/// Windows subset). Single characters map to themselves.
pub fn keyNameToVk(name: []const u8) ?u32 {
    const pairs = .{
        .{ "ArrowUp", @as(u32, w.VK_UP) },
        .{ "ArrowDown", @as(u32, w.VK_DOWN) },
        .{ "ArrowLeft", @as(u32, w.VK_LEFT) },
        .{ "ArrowRight", @as(u32, w.VK_RIGHT) },
        .{ "Escape", @as(u32, w.VK_ESCAPE) },
        .{ "Delete", @as(u32, w.VK_DELETE) },
        .{ "Insert", @as(u32, 0x2D) },
        .{ "End", @as(u32, w.VK_END) },
        .{ "Home", @as(u32, w.VK_HOME) },
        .{ "Backspace", @as(u32, w.VK_BACK) },
        .{ "PageUp", @as(u32, w.VK_PRIOR) },
        .{ "PageDown", @as(u32, w.VK_NEXT) },
        .{ "Enter", @as(u32, w.VK_RETURN) },
        .{ "Return", @as(u32, w.VK_RETURN) },
        .{ "Tab", @as(u32, w.VK_TAB) },
        .{ "Space", @as(u32, 0x20) },
        .{ "Plus", @as(u32, w.VK_OEM_PLUS) },
        .{ "Minus", @as(u32, w.VK_OEM_MINUS) },
        .{ "Comma", @as(u32, 0xBC) },
        .{ "Period", @as(u32, 0xBE) },
        .{ "Slash", @as(u32, 0xBF) },
        .{ "Backslash", @as(u32, 0xDC) },
        .{ "OpenBracket", @as(u32, 0xDB) },
        .{ "CloseBracket", @as(u32, 0xDD) },
        .{ "Semicolon", @as(u32, 0xBA) },
        .{ "Apostrophe", @as(u32, 0xDE) },
        .{ "F1", @as(u32, w.VK_F1) },
        .{ "F2", @as(u32, w.VK_F2) },
        .{ "F3", @as(u32, w.VK_F3) },
        .{ "F4", @as(u32, w.VK_F4) },
        .{ "F5", @as(u32, w.VK_F5) },
        .{ "F6", @as(u32, w.VK_F6) },
        .{ "F7", @as(u32, w.VK_F7) },
        .{ "F8", @as(u32, w.VK_F8) },
        .{ "F9", @as(u32, w.VK_F9) },
        .{ "F10", @as(u32, w.VK_F10) },
        .{ "F11", @as(u32, w.VK_F11) },
        .{ "F12", @as(u32, w.VK_F12) },
    };
    inline for (pairs) |p| {
        if (std.ascii.eqlIgnoreCase(name, p[0])) return p[1];
    }
    if (name.len == 1) {
        const c = std.ascii.toUpper(name[0]);
        if ((c >= 'A' and c <= 'Z') or (c >= '0' and c <= '9')) return c;
        // OEM punctuation as itself
        return switch (c) {
            '+' => w.VK_OEM_PLUS,
            '-' => w.VK_OEM_MINUS,
            ',' => 0xBC,
            '.' => 0xBE,
            '/' => 0xBF,
            '[' => 0xDB,
            ']' => 0xDD,
            ';' => 0xBA,
            '\'' => 0xDE,
            '\\' => 0xDC,
            else => null,
        };
    }
    return null;
}

/// Write a whole small file (CREATE_ALWAYS: truncate). The pref/session
/// writers used to repeat the CreateFileW/WriteFile/CloseHandle quintet
/// inline in core files (theme_manager, actions, editor_manager).
pub fn writeSmallFile(path_w: [*:0]const u16, bytes: []const u8) bool {
    const handle = w.CreateFileW(path_w, w.GENERIC_WRITE, 0, null, w.CREATE_ALWAYS, w.FILE_ATTRIBUTE_NORMAL, null);
    if (handle == w.INVALID_HANDLE_VALUE or handle == null) return false;
    defer _ = w.CloseHandle(handle);
    return writeAllToHandle(handle, bytes);
}

/// Write a small file atomically via `<path>.tmp` + FlushFileBuffers +
/// MoveFileExW(MOVEFILE_REPLACE_EXISTING). Falls back to writeSmallFile if
/// the path is too long for the stack `.tmp` buffer.
pub fn writeSmallFileAtomic(path_w: [*:0]const u16, bytes: []const u8) bool {
    const path_len = std.mem.len(path_w);
    if (path_len + 5 >= 1024) return writeSmallFile(path_w, bytes);
    var tmp_w: [1024:0]u16 = undefined;
    @memcpy(tmp_w[0..path_len], path_w[0..path_len]);
    const suffix = [_]u16{ '.', 't', 'm', 'p' };
    @memcpy(tmp_w[path_len .. path_len + suffix.len], &suffix);
    tmp_w[path_len + suffix.len] = 0;

    const handle = w.CreateFileW(@ptrCast(&tmp_w), w.GENERIC_WRITE, 0, null, w.CREATE_ALWAYS, w.FILE_ATTRIBUTE_NORMAL, null);
    if (handle == w.INVALID_HANDLE_VALUE or handle == null) return false;
    var open = true;
    defer if (open) {
        _ = w.CloseHandle(handle);
    };
    if (!writeAllToHandle(handle, bytes) or w.FlushFileBuffers(handle) == 0) {
        _ = w.CloseHandle(handle);
        open = false;
        _ = w.DeleteFileW(@ptrCast(&tmp_w));
        return false;
    }
    _ = w.CloseHandle(handle);
    open = false;
    if (w.MoveFileExW(@ptrCast(&tmp_w), path_w, w.MOVEFILE_REPLACE_EXISTING) == 0) {
        _ = w.DeleteFileW(@ptrCast(&tmp_w));
        return false;
    }
    return true;
}

pub fn isDirectory(path_w: [*:0]const u16) bool {
    const attrs = w.GetFileAttributesW(path_w);
    return attrs != w.INVALID_FILE_ATTRIBUTES and (attrs & w.FILE_ATTRIBUTE_DIRECTORY) != 0;
}

pub fn fileExists(path_w: [*:0]const u16) bool {
    return w.GetFileAttributesW(path_w) != w.INVALID_FILE_ATTRIBUTES;
}

const clsid_file_open_dialog = w.GUID{
    .Data1 = 0xdc1c5a9c,
    .Data2 = 0xe88a,
    .Data3 = 0x4dde,
    .Data4 = .{ 0xa5, 0xa1, 0x60, 0xf8, 0x2a, 0x20, 0xae, 0xf7 },
};

const iid_ifile_open_dialog = w.IID{
    .Data1 = 0xd57c7288,
    .Data2 = 0xd4ad,
    .Data3 = 0x4768,
    .Data4 = .{ 0xbe, 0x02, 0x9d, 0x96, 0x95, 0x32, 0xd9, 0x60 },
};

/// Native folder picker via COM IFileOpenDialog (FOS_PICKFOLDERS).
/// Returns an owned UTF-8 path on OK, or null on cancel/error.
pub fn pickFolderDialog(alloc: std.mem.Allocator, owner: Handle, title: ?[]const u8) ?[]u8 {
    const wchar = @import("../wchar.zig");
    const coinit_apartment: u32 = 0x2;
    const coinit_disable_ole1dde: u32 = 0x4;
    const clsctx_inproc_server: u32 = 0x1;
    const rpc_e_changed_mode: i32 = @bitCast(@as(u32, 0x80010106));

    const hr_init = w.CoInitializeEx(null, coinit_apartment | coinit_disable_ole1dde);
    const should_uninit = (hr_init == 0 or hr_init == 1);
    if (hr_init < 0 and hr_init != rpc_e_changed_mode) return null;
    defer if (should_uninit) w.CoUninitialize();
    defer if (owner != null) {
        _ = setForegroundWindow(owner);
        _ = setFocus(owner);
    };

    var dlg: ?*w.IFileOpenDialog = null;
    const hr_create = w.CoCreateInstance(&clsid_file_open_dialog, null, clsctx_inproc_server, &iid_ifile_open_dialog, @ptrCast(&dlg));
    if (hr_create < 0 or dlg == null) return null;
    const d = dlg.?;
    defer _ = d.lpVtbl[0].Release.?(d);

    var opts: w.FILEOPENDIALOGOPTIONS = 0;
    if (d.lpVtbl[0].GetOptions.?(d, &opts) >= 0) {
        const extra_opts: w.FILEOPENDIALOGOPTIONS = @bitCast(@as(u32, w.FOS_PICKFOLDERS | w.FOS_FORCEFILESYSTEM | w.FOS_PATHMUSTEXIST | w.FOS_NOCHANGEDIR));
        _ = d.lpVtbl[0].SetOptions.?(d, opts | extra_opts);
    }
    if (title) |t| {
        var wtitle: [128:0]u16 = @splat(0);
        if (wchar.toUtf16Z(wtitle[0..], t)) |_| {
            _ = d.lpVtbl[0].SetTitle.?(d, @ptrCast(&wtitle));
        } else |_| {}
    }

    if (d.lpVtbl[0].Show.?(d, owner) != 0) return null;

    var item: ?*w.IShellItem = null;
    if (d.lpVtbl[0].GetResult.?(d, &item) < 0 or item == null) return null;
    const it = item.?;
    defer _ = it.lpVtbl[0].Release.?(it);

    var psz: w.LPWSTR = null;
    if (it.lpVtbl[0].GetDisplayName.?(it, w.SIGDN_FILESYSPATH, &psz) < 0 or psz == null) return null;
    defer w.CoTaskMemFree(@ptrCast(psz));

    const p0: [*:0]const u16 = @ptrCast(psz);
    return wchar.utf16LeToUtf8AllocExact(alloc, p0[0..std.mem.len(p0)]) catch null;
}

/// GetSaveFileNameW wrapped whole: the platform owns the OPENFILENAMEW
/// idiom (double-NUL filter list, wide buffers, OFN_OVERWRITEPROMPT | OFN_NOCHANGEDIR)
/// and the wide->UTF-8 conversion. Returns a heap path the caller owns, or
/// null on cancel/failure.
pub fn saveFileDialog(alloc: std.mem.Allocator, owner: Handle, default_name: []const u8) ?[]u8 {
    const wchar = @import("../wchar.zig");
    var file_buf: [1024]u16 = @splat(0);
    _ = wchar.toUtf16Z(file_buf[0..], default_name) catch return null;
    const filter = std.unicode.utf8ToUtf16LeStringLiteral("All Files (*.*)\x00*.*\x00\x00");

    var ofn = std.mem.zeroes(w.OPENFILENAMEW);
    ofn.lStructSize = @sizeOf(w.OPENFILENAMEW);
    ofn.hwndOwner = owner;
    ofn.lpstrFile = &file_buf;
    ofn.nMaxFile = file_buf.len;
    ofn.lpstrFilter = filter.ptr;
    ofn.nFilterIndex = 1;
    ofn.Flags = 0x2 | 0x8; // OFN_OVERWRITEPROMPT | OFN_NOCHANGEDIR
    if (w.GetSaveFileNameW(&ofn) == 0) return null; // cancelled
    var flen: usize = 0;
    while (flen < file_buf.len and file_buf[flen] != 0) flen += 1;
    return std.unicode.utf16LeToUtf8Alloc(alloc, file_buf[0..flen]) catch null;
}

/// App-private window message for the async loader's completion post.
pub const wm_app_load_done = w.WM_APP + 1;
/// App-private window message posted when background file indexing finishes.
pub const wm_app_files_done: u32 = w.WM_APP + 8;

/// Where theme files live relative to the working directory (Windows
/// install layout: the exe sits in zig-out/bin or the install dir).
pub const theme_search_dirs = [_][]const u8{ "themes", "..\\themes", "..\\..\\themes", "config\\themes", "..\\config\\themes", "..\\..\\config\\themes" };

/// Config-file candidates relative to the working directory.
pub const config_search_dirs = [_][]const u8{ "global.focus-config", "focus-config", "..\\focus-config", "..\\global.focus-config" };

/// The shipped default config, relative to the working directory.
pub const default_config_rel = "..\\config\\default.focus-config";

// focus platform_setup: 1ms timer resolution so SetTimer's 10ms frame pump
// isn't quantized to the default 15.6ms (which caps animation at ~64fps and
// jitters). WIN32_LEAN_AND_MEAN excludes mmsystem.h, so declare it directly.
extern "winmm" fn timeBeginPeriod(uPeriod: u32) u32;
extern "winmm" fn timeEndPeriod(uPeriod: u32) u32;

pub fn beginHighResTimer(period_ms: u32) void {
    _ = timeBeginPeriod(period_ms);
}

pub fn endHighResTimer(period_ms: u32) void {
    _ = timeEndPeriod(period_ms);
}

/// Physical desktop DPI via GetDeviceCaps (shared by both backends' font
/// sizing: DWrite formats take pixel sizes, GDI+ fonts take px at UnitPixel).
pub fn desktopDpi() f32 {
    const dc = w.GetDC(null);
    if (dc == null) return 96.0;
    const d = w.GetDeviceCaps(dc, w.LOGPIXELSY);
    _ = w.ReleaseDC(null, dc);
    if (d <= 0) return 96.0;
    return @floatFromInt(d);
}

/// Effective DPI for `hwnd` via GetDpiForWindow (Win10 1607+), falling back
/// to desktopDpi() when `hwnd == null` or on older Windows.
pub fn windowDpi(hwnd: Handle) u32 {
    if (hwnd != null) {
        if (w.GetModuleHandleW(std.unicode.utf8ToUtf16LeStringLiteral("user32.dll"))) |user32| {
            if (w.GetProcAddress(user32, "GetDpiForWindow")) |raw_fn| {
                const GetDpiFn = *const fn (Handle) callconv(.winapi) w.UINT;
                const getDpi: GetDpiFn = @ptrFromInt(@intFromPtr(raw_fn));
                const d = getDpi(hwnd);
                if (d > 0) return d;
            }
        }
    }
    return num.clampIntMin(u32, @round(desktopDpi()), 96);
}

/// Apply the OS-suggested window rectangle carried in WM_DPICHANGED's lparam.
pub fn applyDpiSuggestedRect(hwnd: Handle, lparam: isize) void {
    if (hwnd == null or lparam == 0) return;
    const suggested: *const w.RECT = @ptrFromInt(@as(usize, @bitCast(lparam)));
    const sw: i32 = suggested.right - suggested.left;
    const sh: i32 = suggested.bottom - suggested.top;
    if (sw <= 0 or sh <= 0) return;
    _ = w.SetWindowPos(
        hwnd,
        null,
        suggested.left,
        suggested.top,
        sw,
        sh,
        w.SWP_NOZORDER | w.SWP_NOACTIVATE,
    );
}

// Opt-in diagnostics: FOCUSZ_TRACE=<path> appends one line per step to that
// file. A file (rather than std.debug.print) is used because the app is a
// GUI-subsystem binary with no console, and stdout/stderr are not reliably
// collectable from a packaged or under-a-runner process.
var trace_handle: w.HANDLE = null;
var trace_checked: bool = false;
fn traceFile() w.HANDLE {
    if (!trace_checked) {
        trace_checked = true;
        var wbuf: [512]u16 = @splat(0);
        const n = readEnv(std.unicode.utf8ToUtf16LeStringLiteral("FOCUSZ_TRACE"), &wbuf);
        if (n == 0 or n >= wbuf.len) return null;
        const h = w.CreateFileW(
            &wbuf,
            w.GENERIC_WRITE,
            w.FILE_SHARE_READ | w.FILE_SHARE_WRITE,
            null,
            w.OPEN_ALWAYS,
            w.FILE_ATTRIBUTE_NORMAL,
            null,
        );
        if (h != w.INVALID_HANDLE_VALUE and h != null) trace_handle = h;
    }
    return trace_handle;
}

pub fn trace(comptime fmt: []const u8, args: anytype) void {
    const h = traceFile() orelse return;
    var buf: [1024]u8 = undefined;
    const line = std.fmt.bufPrint(&buf, fmt ++ "\r\n", args) catch return;
    _ = w.SetFilePointer(h, 0, null, w.FILE_END);
    var written: w.DWORD = 0;
    _ = w.WriteFile(h, line.ptr, @intCast(line.len), &written, null);
}

test "windowDpi fallback and applyDpiSuggestedRect null guards" {
    try std.testing.expect(windowDpi(null) >= 96);
    applyDpiSuggestedRect(null, 0);
}
