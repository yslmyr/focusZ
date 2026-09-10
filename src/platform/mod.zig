//! Platform layer contract (plan §4.1).
//!
//! OS-neutral types + the per-OS implementation selected at comptime. Business code
//! calls `platform.*` and never touches Win32 directly; the raw declarations live in
//! src/c.zig. Layer rule (tools/check_layers.ps1): platform/* must not import
//! input/, widgets/, paint.zig, render.zig or app.zig.
const builtin = @import("builtin");

pub const impl = switch (builtin.os.tag) {
    .windows => @import("windows.zig"),
    else => @compileError("focusZ implements the Windows platform layer only (add platform/<os>.zig and a switch arm)"),
};

pub const Handle = impl.Handle;
pub const Instance = impl.Instance;
pub const Hdc = impl.Hdc;
pub const Size = impl.Size;
pub const Point = impl.Point;
pub const Rect = impl.Rect;
pub const Message = impl.Message;
pub const MessageProc = impl.MessageProc;
pub const TimerId = impl.TimerId;
pub const Window = impl.Window;
pub const PaintSession = impl.PaintSession;
pub const CreateOptions = impl.CreateOptions;

pub const setup = impl.setup;
pub const createWindow = impl.createWindow;
pub const showWindow = impl.showWindow;
pub const destroyWindow = impl.destroyWindow;
pub const pumpMessage = impl.pumpMessage;
pub const quit = impl.quit;
pub const shouldQuit = impl.shouldQuit;
pub const post = impl.post;
pub const setTimer = impl.setTimer;
pub const killTimer = impl.killTimer;
pub const invalidate = impl.invalidate;
pub const updateWindow = impl.updateWindow;
pub const paintBegin = impl.paintBegin;
pub const paintEnd = impl.paintEnd;
pub const defaultProc = impl.defaultProc;
pub const clientSize = impl.clientSize;
pub const setTitle = impl.setTitle;
pub const setUserPointer = impl.setUserPointer;
pub const userPointer = impl.userPointer;
pub const classIcon = impl.classIcon;
pub const setMinTrackSize = impl.setMinTrackSize;
pub const dpiScale = impl.dpiScale;
