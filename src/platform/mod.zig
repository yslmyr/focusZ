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

pub const nowTicks = impl.nowTicks;
pub const queryCounter = impl.queryCounter;
pub const queryFrequency = impl.queryFrequency;
pub const clipboardWrite = impl.clipboardWrite;
pub const clipboardReadUtf16 = impl.clipboardReadUtf16;
pub const fileSize = impl.fileSize;
pub const fileMtime = impl.fileMtime;
pub const cursorPos = impl.cursorPos;
pub const spawnSelf = impl.spawnSelf;
pub const openPath = impl.openPath;
pub const setDarkCaption = impl.setDarkCaption;
pub const setFullscreen = impl.setFullscreen;
pub const dcClientRect = impl.dcClientRect;
pub const postRaw = impl.postRaw;
pub const readEnv = impl.readEnv;
pub const writeFile = impl.writeFile;
pub const createFileW = impl.createFileW;
pub const closeHandle = impl.closeHandle;
pub const getFileSizeEx = impl.getFileSizeEx;
pub const readFile = impl.readFile;
pub const writeHandle = impl.writeHandle;
pub const getSaveFileNameW = impl.getSaveFileNameW;
pub const getCurrentDirectory = impl.getCurrentDirectory;
pub const getFileAttributes = impl.getFileAttributes;
pub const findFirstFile = impl.findFirstFile;
pub const findNextFile = impl.findNextFile;
pub const findClose = impl.findClose;
pub const setForegroundWindow = impl.setForegroundWindow;
pub const setFocus = impl.setFocus;
pub const getModuleFileName = impl.getModuleFileName;
pub const getKeyState = impl.getKeyState;
pub const postQuitMessage = impl.postQuitMessage;
pub const deleteFile = impl.deleteFile;
pub const shellExecute = impl.shellExecute;
pub const trackMouseEvent = impl.trackMouseEvent;
pub const setCapture = impl.setCapture;
pub const releaseCapture = impl.releaseCapture;
pub const postMessage = impl.postMessage;
pub const screenToClient = impl.screenToClient;
pub const setWindowPos = impl.setWindowPos;
pub const getWindowRect = impl.getWindowRect;
pub const getWindowLongW = impl.getWindowLongW;
pub const setWindowLongW = impl.setWindowLongW;
pub const setWindowText = impl.setWindowText;
pub const getConsoleWindow = impl.getConsoleWindow;
pub const attachConsole = impl.attachConsole;
pub const getStdHandle = impl.getStdHandle;
pub const setStdHandle = impl.setStdHandle;
pub const getDC = impl.getDC;
pub const releaseDC = impl.releaseDC;
pub const gdiFlush = impl.gdiFlush;
pub const moduleHandle = impl.moduleHandle;
pub const registerClass = impl.registerClass;
pub const createWindowEx = impl.createWindowEx;
pub const destroyWindowRaw = impl.destroyWindowRaw;
pub const createCompatibleDC = impl.createCompatibleDC;
pub const deleteDC = impl.deleteDC;
pub const createCompatibleBitmap = impl.createCompatibleBitmap;
pub const selectObject = impl.selectObject;
pub const deleteObject = impl.deleteObject;
pub const getDIBits = impl.getDIBits;
