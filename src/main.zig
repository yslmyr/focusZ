// Focus editor re-implementation (Zig 0.16 + GDI+)
// editing core: cursor, selection, undo/redo, file load/save.
const std = @import("std");

const platform = @import("platform/mod.zig");
const render = @import("render.zig");
const Buffer = @import("buffer.zig").Buffer;
const Editor = @import("editor.zig").Editor;
const file_io = @import("file_io.zig");
const commands = @import("commands.zig");
const wchar = @import("wchar.zig");
const palette = @import("palette.zig");
const build = @import("build.zig");
const regex = @import("regex.zig");
const theme = @import("theme.zig");
const highlight = @import("highlight.zig");
const langs_data = @import("langs_data.zig");

const w = @import("c.zig").w;

const app_mod = @import("app.zig");
const config = @import("config.zig");
const App = app_mod.App;
const Pane = app_mod.Pane;

const activateBuffer = @import("editor_manager.zig").activateBuffer;
const activatePane = @import("editor_manager.zig").activatePane;
const afterEdit = @import("editor_manager.zig").afterEdit;
const applyDwmCaptionColor = @import("theme_manager.zig").applyDwmCaptionColor;
const cancelThemePreview = @import("theme_manager.zig").cancelThemePreview;
const checkDiskModification = @import("editor_manager.zig").checkDiskModification;
const cleanupGlobals = @import("editor_manager.zig").cleanupGlobals;
const closeActivePane = @import("editor_manager.zig").closeActivePane;
const closeBuffer = @import("editor_manager.zig").closeBuffer;
const closeOverlay = @import("overlay.zig").closeOverlay;
const commitThemeFile = @import("theme_manager.zig").commitThemeFile;
const destroyBackBuffer = @import("paint.zig").destroyBackBuffer;
const doCopy = @import("editor_manager.zig").doCopy;
const doCut = @import("editor_manager.zig").doCut;
const doPaste = @import("editor_manager.zig").doPaste;
const drawPaneBody = @import("paint.zig").drawPaneBody;
const ensureBackBuffer = @import("paint.zig").ensureBackBuffer;
const fileMtime = @import("editor_manager.zig").fileMtime;
const filteredCommands = @import("overlay.zig").filteredCommands;
const filteredFiles = @import("overlay.zig").filteredFiles;
const findNextMatch = @import("overlay.zig").findNextMatch;
const replaceAll = @import("overlay.zig").replaceAll;
const commitFindText = @import("overlay.zig").commitFindText;
const finishAsyncLoad = @import("editor_manager.zig").finishAsyncLoad;
const joinAsyncLoad = @import("editor_manager.zig").joinAsyncLoad;
const actions = @import("actions.zig");
const widgets = @import("widgets/mod.zig");
const input_mod = @import("input/input.zig");
const keymap_mod = @import("input/keymap.zig");
const freeSearchCache = @import("search.zig").freeSearchCache;
const gotoBuildError = @import("build_panel.zig").gotoBuildError;
const handleAutoClose = @import("editor_manager.zig").handleAutoClose;
const invalidate = @import("paint.zig").invalidate;
const invalidateScroll = @import("paint.zig").invalidateScroll;
const invalidateScrollbar = @import("paint.zig").invalidateScrollbar;
const lineContentBig = @import("paint.zig").lineContentBig;
const loadSavedTheme = @import("theme_manager.zig").loadSavedTheme;
const loadSession = @import("editor_manager.zig").loadSession;
const onProjectPick = @import("search.zig").onProjectPick;
const onSearchPick = @import("search.zig").onSearchPick;
const openFile = @import("editor_manager.zig").openFile;
const openOverlay = @import("overlay.zig").openOverlay;
const openProjectPalette = @import("search.zig").openProjectPalette;
const openSearchPalette = @import("search.zig").openSearchPalette;
const overlayBackspace = @import("overlay.zig").overlayBackspace;
const overlayPaste = @import("overlay.zig").overlayPaste;
const overlayCommit = @import("overlay.zig").overlayCommit;
const paint = @import("paint.zig").paint;
const paintFullFrame = @import("paint.zig").paintFullFrame;
const syncImePos = @import("paint.zig").syncImePos;
const syncImeFont = @import("paint.zig").syncImeFont;
const paletteChooseLanguage = @import("actions.zig").paletteChooseLanguage;
const paletteCommand = @import("actions.zig").paletteCommand;
const paletteOpenFile = @import("actions.zig").paletteOpenFile;
const previewThemeFile = @import("theme_manager.zig").previewThemeFile;
const drainBuildOutput = @import("build_panel.zig").drainBuildOutput;
const finishBuild = @import("build_panel.zig").finishBuild;
const shutdownBuild = @import("build_panel.zig").shutdownBuild;
const refreshFileList = @import("search.zig").refreshFileList;
const runBuild = @import("build_panel.zig").runBuild;
const runBuildIndex = @import("build_panel.zig").runBuildIndex;
const runSearch = @import("search.zig").runSearch;
const saveFile = @import("editor_manager.zig").saveFile;
const saveSession = @import("editor_manager.zig").saveSession;
const scrollStepPaint = @import("paint.zig").scrollStepPaint;
const scrollbarOnlyPaint = @import("paint.zig").scrollbarOnlyPaint;
const splitPane = @import("editor_manager.zig").splitPane;
const stripCrlf = @import("editor_manager.zig").stripCrlf;
const updateTitle = @import("editor_manager.zig").updateTitle;
const wrapSegments = @import("paint.zig").wrapSegments;

// Viewport/layout subsystem extracted to viewport.zig (focus: editors.jai
// Viewport + draw.jai scrollbar). Aliases keep call sites unchanged.
const viewport = @import("viewport.zig");
const PaneRect = viewport.PaneRect;
const scrollbarWidth = viewport.scrollbarWidth;
const inScrollbar = viewport.inScrollbar;
const sbProximityT = viewport.sbProximityT;
const sbOpacity = viewport.sbOpacity;
const noteScrollActivity = viewport.noteScrollActivity;
const maxScrollPx = viewport.maxScrollPx;
const syncScrollPx = viewport.syncScrollPx;
const startScrollTween = viewport.startScrollTween;
const scrollToLineTarget = viewport.scrollToLineTarget;
const updateScrollTween = viewport.updateScrollTween;
const activePaneYOff = viewport.activePaneYOff;
const sbThumbGeom = viewport.sbThumbGeom;
const scrollFromTrackY = viewport.scrollFromTrackY;
const gutterWidth = viewport.gutterWidth;
const padLeft = viewport.padLeft;
const padTop = viewport.padTop;
const cursorWidth = viewport.cursorWidth;
const textOriginX = viewport.textOriginX;
const lineHeight = viewport.lineHeight;
const titleBarH = viewport.titleBarH;
const paneCount = viewport.paneCount;
const paneRect = viewport.paneRect;
const paneAt = viewport.paneAt;
const statusBarHeight = viewport.statusBarHeight;
const textAreaHeight = viewport.textAreaHeight;
const buildPanelHeight = viewport.buildPanelHeight;
const visibleRows = viewport.visibleRows;
const ensureCursorVisible = viewport.ensureCursorVisible;
const clampScroll = viewport.clampScroll;
const wrapCharsPerRow = viewport.wrapCharsPerRow;
const measurePrefix = viewport.measurePrefix;
const measurePrefixBytes = viewport.measurePrefixBytes;
const qpcNow = viewport.qpcNow;
const qpcFreq = viewport.qpcFreq;
const qpcFreqCached = viewport.qpcFreqCached;

var gpa: std.heap.DebugAllocator(.{}) = undefined;

// ---- multi-buffer ----
// Per-buffer: the file on disk used CRLF endings. Buffers are always
// normalized to LF internally (a CR between the cursor and LF used to
// be an editable position that split line endings on input); the flag
// restores the original style on save.

// ---- panes (focus's layout.jai equivalent, simplified grid) ----

// ---- build panel (focus's build panel equivalent) ----

// ---- async file loading (large files don't block the UI) ----
// focus's scrollbar fade (draw.jai draw_scrollbar): opacity =
// max(proximity fade-in, post-scroll fade-out with a 1s delay), multiplied
// over the theme color's own alpha. track/thumb only draw while > 0.

// ---- smooth scrolling (focus's model, editors.jai Viewport + utils.jai) ----
// focus scrolls a pixel viewport: the wheel retargets viewport.scroll_y and a
// 0.1s lerp tween (Tween_Animation) moves viewport.top toward it, requesting
// a redraw each frame. Here app.workspace.editor.viewport.scroll_line stays the integer first visible
// row that all the logic uses; app.workspace.editor.viewport.scroll_px is the applied pixel position
// that slides between rows while the tween runs.

/// Cache of the font's character advance (focus char_size), for scrollbarWidth.
const sample_text =
    \\// Focus editor re-implementation (Zig 0.16 + GDI+)
    \\// M1: editing core — type, select, undo/redo (Ctrl+Z/Y), save (Ctrl+S)
    \\
    \\const std = @import("std");
    \\
    \\pub fn main() !void {
    \\    std.debug.print("Hello from Focus!", .{});
    \\}
    \\
    \\fn fibonacci(n: u32) u32 {
    \\    if (n <= 1) return n;
    \\    return fibonacci(n - 1) + fibonacci(n - 2);
    \\}
;

// ---- mouse hit test / WM_CHAR decoding ----------------
//
// Both moved to the widget layer in P4: the hit test is widgets.editors.hitTest
// (the math is unchanged) and the WM_CHAR decode is the surrogate combiner on
// App.window, fed directly by the editors/overlay text handlers.

// ---- painting ----

// ---- overlay ----

const async_load_threshold: u64 = 512 * 1024; // 512 KB

// ---- live theme preview (command palette theme list) ----
// The palette applies the highlighted theme on every selection move; the theme
// that was active when the list opened is kept here so Esc / focus loss can
// put it back (Enter commits, keeping the preview).

/// Execute any of focus's commands (full actions.jai set). Commands whose
/// focus infrastructure is absent (side panes, >4 panes, projects) map to
/// the closest equivalent here.
const VK_OEM_PLUS: u32 = 0xBB;
const VK_OEM_MINUS: u32 = 0xBD;
const VK_OEM_2: u32 = 0xBF; // /?
const VK_OEM_4: u32 = 0xDB; // [{
const VK_OEM_5: u32 = 0xDC; // \|
const VK_OEM_6: u32 = 0xDD; // ]}
const VK_OEM_COMMA: u32 = 0xBC;

/// Chord prefix state (focus: Ctrl-Alt-W/S/X/D + arrow/enter sequences).

// ---- window proc ----

/// Losing the focus: cancel the IME composition gate and NOTHING else. focus
/// (draw.jai:915 editor_is_active := editor_id == active_editor_id &&
/// Input.input_application_has_focus) only changes how the editor is DRAWN
/// when the window is inactive - it never touches the viewport, the caret or
/// the buffer. Kept as a named entry point so the regression test can run the
/// REAL focus-loss path (main.zig "losing the focus leaves the viewport...").
pub fn onKillFocus(a: *App) void {
    a.window.ime_composing = false;
}

/// Viewport/focus diagnostics (FOCUSZ_TRACE, a no-op unless the variable is
/// set). One line carries every input of visibleRows()/clampScroll, so a trace
/// can answer "who moved the first visible row, and which metric moved it":
/// the blur regression scenario (tools/_regctl.ps1 -Scenario blur) asserts
/// that losing the focus leaves all of it untouched, exactly like focus, where
/// a window losing focus only changes how the editor is DRAWN
/// (draw.jai:915 editor_is_active := ... && Input.input_application_has_focus).
fn traceViewport(a: *App, tag: []const u8) void {
    const r = paneRect(a, a.layout.active_pane);
    render.trace("viewport {s} scroll_line={d} scroll_px={d:.4} scroll_px_target={d:.4} yoff={d:.4} rows={d} lines={d} client={d}x{d} client_real={d}x{d} pane_y={d:.4} pane_h={d:.4} lh={d:.6}", .{
        tag,
        a.workspace.editor.viewport.scroll_line,
        a.workspace.editor.viewport.scroll_px,
        a.workspace.editor.viewport.scroll_px_target,
        activePaneYOff(a),
        visibleRows(a),
        a.workspace.buffer.lineCount(),
        a.window.client_w,
        a.window.client_h,
        platform.clientSize(.{ .handle = a.window.hwnd }).w,
        platform.clientSize(.{ .handle = a.window.hwnd }).h,
        r.y,
        r.h,
        a.renderer.line_height,
    });
}

/// Platform window handle with no extra state (what the timer/paint helpers take).
fn winOf(h: w.HWND) platform.Window {
    return .{ .handle = h };
}

fn wndProc(hwnd: w.HWND, msg: u32, wparam: w.WPARAM, lparam: w.LPARAM) callconv(.winapi) w.LRESULT {
    if (msg == w.WM_NCCREATE) {
        // Store the App pointer (CreateWindowExW lpParam) so every later
        // message can recover it — there is no global instance.
        const cs: *const w.CREATESTRUCTW = @ptrFromInt(@as(usize, @intCast(lparam)));
        platform.setUserPointer(hwnd, cs.lpCreateParams);
    }
    const app_ptr = platform.userPointer(hwnd) orelse
        return platform.defaultProc(hwnd, msg, wparam, lparam);
    const a: *App = @ptrCast(@alignCast(app_ptr));
    switch (msg) {
        w.WM_DESTROY => {
            a.frames.dump(qpcFreqCached(a)); // P0b: 帧耗时分位数（未启用时空操作）
            shutdownBuild(a);
            // An async load still in flight would write into App state after
            // main returns (adversarial review r2, P1-5): join it first.
            joinAsyncLoad(a);
            saveSession(
                a,
            );
            destroyBackBuffer(
                a,
            );
            cleanupGlobals(
                a,
            );
            platform.quit();
            return 0;
        },
        w.WM_CLOSE => {
            // The X button (and any WM_CLOSE-generating path) funnels into
            // the single quit choke point: unsaved buffers are confirmed
            // first, and teardown always runs via DestroyWindow ->
            // WM_DESTROY (adversarial review r2, P0-6). Passing WM_CLOSE to
            // DefWindowProc here used to destroy the window without asking.
            render.trace("wm_close arrived", .{});
            @import("widgets/dialog.zig").requestQuit(a);
            return 0;
        },
        w.WM_APP + 1 => {
            finishAsyncLoad(a, hwnd);
            return 0;
        },
        build.WM_APP_BUILD_OUTPUT => {
            drainBuildOutput(a, hwnd);
            return 0;
        },
        build.WM_APP_BUILD_DONE => {
            finishBuild(a, hwnd);
            return 0;
        },
        w.WM_TIMER => {
            if (wparam == 1) {
                checkDiskModification(
                    a,
                );
            } else if (wparam == 2) {
                // Frame pump (focus runs a continuous vsynced loop; the port
                // approximates it with a 10ms timer). The per-frame widget
                // maintenance - scroll tween, scrollbar fade, stop the timer
                // when nothing animates - lives in the widget layer;
                // UpdateWindow there paints SYNCHRONOUSLY, bypassing the
                // WM_PAINT queue, so bursts of input can neither starve nor
                // clump frames.
                widgets.update(a);
            }
            return 0;
        },
        w.WM_GETICON => {
            // Taskbar / Alt-Tab / caption icon: hand out the HICONs the class
            // registered (RT_ICON #1). WM_GETICON with an explicit answer keeps
            // the taskbar button deterministic instead of relying on the
            // shell's class-icon fallback.
            return @intCast(platform.classIcon(hwnd, wparam == @as(w.WPARAM, @intCast(w.ICON_SMALL))));
        },
        // No WM_NCACTIVATE / WM_NCCALCSIZE / WM_NCHITTEST overrides: focus
        // keeps the standard frame, so DefWindowProc supplies caption drag,
        // double-click maximize, snap, resize edges and the caption buttons.
        w.WM_SIZE => {
            a.window.client_w = @intCast(lparam & 0xFFFF);
            a.window.client_h = @intCast((lparam >> 16) & 0xFFFF);
            // Opt-in diagnostics: the controlled driver needs the APP's client
            // size (it is DPI aware, the driver process is not, so GetClientRect
            // is virtualized there and cannot be used for click coordinates).
            render.trace("client {d}x{d}", .{ a.window.client_w, a.window.client_h });
            clampScroll(
                a,
            );
            // The pane rects (and with them the caret's client position) moved.
            _ = syncImePos(a, false);
            a.painter.need_full = true; // buffer will be recreated; no incremental
            a.painter.invalidated = true;
            platform.invalidate(winOf(hwnd));
            return 0;
        },
        w.WM_GETMINMAXINFO => {
            const mmi: *w.MINMAXINFO = @ptrFromInt(@as(usize, @bitCast(lparam)));
            platform.setMinTrackSize(mmi, 400.0 * a.renderer.dpi_scale, 300.0 * a.renderer.dpi_scale);
            return 0;
        },
        w.WM_ERASEBKGND => {
            // We paint the full client area ourselves in WM_PAINT;
            // skipping the default erase removes one flicker source.
            return 1;
        },
        // ---- IME composition/candidate window anchoring ----
        // A composition started (STARTCOMPOSITION) or advanced (COMPOSITION):
        // (re-)assert the caret anchor so the composition window and the
        // candidate list sit on the caret. The message is NOT consumed - it
        // still falls through to DefWindowProc below, so the default IME
        // behaviour (composition window, WM_CHAR delivery) stays untouched.
        w.WM_IME_STARTCOMPOSITION => {
            // A composition begins. From here until ENDCOMPOSITION the
            // per-frame syncs follow the caret; outside it they cost nothing
            // (App.window.ime_composing gates them).
            a.window.ime_composing = true;
            _ = syncImePos(a, true);
            // The composition string must not be drawn with the IME's own tiny
            // 96-dpi default (user report: "the pinyin is very small").
            syncImeFont(a);
        },
        w.WM_IME_COMPOSITION => {
            _ = syncImePos(a, true);
        },
        w.WM_IME_ENDCOMPOSITION => {
            a.window.ime_composing = false;
        },
        // Losing focus cancels any composition; clearing the gate here keeps a
        // missed ENDCOMPOSITION from leaving the per-frame syncs switched on.
        // The message still reaches DefWindowProc (no interception).
        w.WM_KILLFOCUS => {
            onKillFocus(a);
            render.trace("msg 0x{X} wp={d} lp={d}", .{ msg, wparam, lparam });
            traceViewport(a, "killfocus");
        },
        // Gaining the focus is traced for symmetry: the regression scenario
        // (tools/_regctl.ps1 -Scenario blur) compares the viewport state before
        // and after the whole blur/activate round trip.
        w.WM_SETFOCUS => {
            render.trace("msg 0x{X} wp={d} lp={d}", .{ msg, wparam, lparam });
            traceViewport(a, "setfocus");
        },
        // Every other message class that can move the viewport or re-layout the
        // panes: the blur bug hunt needs to know whether Windows sent a WM_SIZE
        // (or a DPI/frame change) while the window was losing the focus.
        w.WM_ACTIVATE, w.WM_NCACTIVATE, w.WM_ACTIVATEAPP, w.WM_WINDOWPOSCHANGED, w.WM_DPICHANGED, w.WM_SHOWWINDOW, w.WM_MOVE => {
            render.trace("msg 0x{X} wp={d} lp={d} client={d}x{d}", .{ msg, wparam, lparam, a.window.client_w, a.window.client_h });
        },
        // ---- input messages (P2b-2) ----
        // Every input message becomes an Event in the frame table; the effects
        // run after the pump returns (runInputFrame), so a burst of messages is
        // dispatched in order against one consistent frame. Non-input messages
        // keep their synchronous handling above and below.
        w.WM_KEYDOWN, w.WM_SYSKEYDOWN, w.WM_KEYUP, w.WM_SYSKEYUP, w.WM_CHAR, w.WM_LBUTTONDBLCLK, w.WM_LBUTTONDOWN, w.WM_LBUTTONUP, w.WM_MOUSEMOVE, w.WM_MOUSEWHEEL, 0x020E, 0x02A3 => {
            a.input.collect(msg, wparam, lparam);
            return 0;
        },
        // Driver-only synthetic key (FOCUSZ_TEST_INPUT=1): wparam = vk,
        // lparam = modifier bits (1 ctrl, 2 shift, 4 alt). See
        // Input.collectSyntheticKey for why the controlled driver needs it and
        // why it is inert without the switch.
        w.WM_APP + 0x51 => {
            if (platform.testInputEnabled()) {
                const bits: usize = @intCast(lparam);
                a.input.collectSyntheticKey(@intCast(wparam), .{
                    .ctrl = (bits & 1) != 0,
                    .shift = (bits & 2) != 0,
                    .alt = (bits & 4) != 0,
                });
            }
            return 0;
        },
        w.WM_PAINT => {
            const session = platform.paintBegin(winOf(hwnd));
            defer platform.paintEnd(session);
            paint(a, session.ps.hdc);
            return 0;
        },
        else => {},
    }
    return platform.defaultProc(hwnd, msg, wparam, lparam);
}

// ---- input dispatch (P2b-2) ----------------

/// Drain the frame's event table in message order and dispatch every event.
/// The caller brackets this with Input.beginFrame / Input.endFrame, in the
/// fixed order (plan 4.2): beginFrame -> pump (which pushes) -> drain/dispatch
/// -> endFrame. beginFrame clears the previous frame's derived state, so the
/// events of THIS frame - including ones a handler pushes while it runs - are
/// pushed after it and stay visible to this same drain.
///
/// The events themselves are the widget layer's business: widgets.dispatch
/// gives the active widget first refusal and otherwise runs the global key
/// table (focus main.jai's event loop order).
fn drainInputFrame(a: *App) void {
    while (a.input.next()) |ev| {
        const handled = widgets.dispatch(a, ev);
        a.input.noteKeyboardOutcome(ev, handled);
    }
}

// ---- file ops ----

// ---- init ----

// ---- benchmark (--bench): measures Buffer performance on a 100K-line file ----

fn benchReport(name: []const u8, start: u64, freq: u64, ops: usize) void {
    const total_ns = (qpcNow() - start) * 1_000_000_000 / freq;
    const per_op_us = if (ops > 0) total_ns / 1000 / ops else 0;
    std.debug.print("{s:<28} total {d:>9} us   {d:>6} us/op   ({d} ops)\n", .{ name, total_ns / 1000, per_op_us, ops });
}

fn lcgNext(state: *u64) u64 {
    state.* = state.* *% 6364136223846793005 +% 1442695040888963407;
    return state.* >> 33;
}

fn runBenchmark(allocator: std.mem.Allocator) !void {
    std.debug.print("== Buffer benchmark: 100K-line file ==\n", .{});
    const freq = qpcFreq();

    // Build the text: 100K lines, ~48 bytes each (~4.8 MB).
    var big = std.ArrayList(u8).empty;
    defer big.deinit(allocator);
    var i: usize = 0;
    while (i < 100_000) : (i += 1) {
        try big.appendSlice(allocator, "line 12345: const value = compute(idx); // c\n");
    }

    var t = qpcNow();
    var buf = try Buffer.init(allocator, big.items);
    defer buf.deinit();
    benchReport("load + index 100K lines", t, freq, 1);
    try std.testing.expectEqual(@as(usize, 100_001), buf.lineCount()); // trailing newline -> +1 empty line

    // Same-spot typing: the classic hot path (gap stays, line index touches 1 row).
    var mid = big.items.len / 2;
    t = qpcNow();
    i = 0;
    while (i < 1000) : (i += 1) {
        try buf.insert(mid, "x");
        mid += 1;
    }
    benchReport("1000 same-spot inserts", t, freq, 1000);
    try std.testing.expectEqual(@as(usize, 100_001), buf.lineCount());

    // Random-position single-char inserts (worst case: gap jumps across 4.8MB).
    var rng: u64 = 0x9E3779B97F4A7C15;
    t = qpcNow();
    i = 0;
    while (i < 200) : (i += 1) {
        const pos = lcgNext(&rng) % buf.len;
        try buf.insert(pos, "y");
    }
    benchReport("200 random-pos inserts", t, freq, 200);
    try std.testing.expectEqual(@as(usize, 100_001), buf.lineCount());

    // Multi-line pastes: 20 pastes of 50 lines each.
    var paste = std.ArrayList(u8).empty;
    defer paste.deinit(allocator);
    var k: usize = 0;
    while (k < 50) : (k += 1) try paste.appendSlice(allocator, "pasted line of text here\n");
    t = qpcNow();
    i = 0;
    while (i < 20) : (i += 1) {
        const pos = lcgNext(&rng) % buf.len;
        try buf.insert(pos, paste.items);
    }
    benchReport("20x 50-line pastes", t, freq, 20);
    try std.testing.expectEqual(@as(usize, 100_001 + 1000), buf.lineCount());

    // Cursor-jump lookups.
    t = qpcNow();
    i = 0;
    while (i < 10_000) : (i += 1) {
        const pos = lcgNext(&rng) % buf.len;
        _ = buf.byteToLineCol(pos);
    }
    benchReport("10000 byteToLineCol", t, freq, 10_000);

    // Content sanity on a known pasted row.
    var line_buf: [8192]u8 = undefined;
    var found = false;
    var ln: usize = 0;
    while (ln < buf.lineCount()) : (ln += 1) {
        const s = buf.lineSlice(ln, &line_buf);
        if (std.mem.startsWith(u8, s, "pasted line")) {
            found = true;
            break;
        }
    }
    try std.testing.expect(found);
    std.debug.print("== ok ==\n", .{});
}

// focus platform_setup: 1ms timer resolution so SetTimer's 10ms frame pump
// isn't quantized to the default 15.6ms (which caps animation at ~64fps and
// jitters). WIN32_LEAN_AND_MEAN excludes mmsystem.h, so declare it directly.
extern "winmm" fn timeBeginPeriod(uPeriod: u32) u32;

// The exe links as a GUI (WINDOWS) subsystem binary (build.zig) so launching
// it from Explorer never pops a console window. When it is started from a
// terminal instead, attach to that terminal's console and give stdout/stderr a
// handle to it, so `focused.exe --bench` and debug prints still show up.
// Explorer launch: AttachConsole fails, we return and stay silent.
fn attachParentConsole() void {
    if (platform.getConsoleWindow() != null) return; // console build, or already attached
    if (!platform.attachConsole(0xFFFFFFFF)) return; // ATTACH_PARENT_PROCESS

    // Reuse a handle the parent already provided (e.g. `--bench > out.txt`);
    // only fall back to CONOUT$ when that slot was left empty.
    const conout = openConOut();
    ensureStdHandle(w.STD_OUTPUT_HANDLE, conout);
    ensureStdHandle(w.STD_ERROR_HANDLE, conout);
}

fn ensureStdHandle(which: w.DWORD, fallback: w.HANDLE) void {
    const cur = platform.getStdHandle(which);
    if (cur != null and cur != w.INVALID_HANDLE_VALUE) return;
    platform.setStdHandle(which, fallback);
}

fn openConOut() w.HANDLE {
    const GENERIC_READ: u32 = 0x80000000;
    const GENERIC_WRITE: u32 = 0x40000000;
    const FILE_SHARE_READ: u32 = 0x00000001;
    const FILE_SHARE_WRITE: u32 = 0x00000002;
    const OPEN_EXISTING: u32 = 3;
    var name: [8:0]u16 = .{ 'C', 'O', 'N', 'O', 'U', 'T', '$', 0 };
    return platform.createFileW(@ptrCast(&name), GENERIC_READ | GENERIC_WRITE, FILE_SHARE_READ | FILE_SHARE_WRITE, null, OPEN_EXISTING, 0, null);
}

pub fn main() !void {
    // The single App instance: owned by main, threaded through wndProc
    // (GWLP_USERDATA) and every function as `a: *App`. No global state.
    var app_instance: App = .{};
    const a: *App = &app_instance;
    gpa = std.heap.DebugAllocator(.{}){};
    defer _ = gpa.deinit();
    app_instance.allocator = gpa.allocator();
    // focus-config: user keymap + settings (project config overrides the
    // exe-dir global), loaded before any window exists so the first frame
    // already honors it.
    config.loadConfig(a);

    attachParentConsole();

    // Declare DPI awareness BEFORE any window/DC is created: without this,
    // Windows bitmap-stretches our 96-dpi output on high-DPI displays and
    // text looks blurry (one reason focus looks sharper).
    platform.setup();
    _ = timeBeginPeriod(1);

    const allocator = a.allocator;

    // Parse command line: first non-flag arg = file, --theme <path> = theme.
    const argv = try file_io.argvAlloc(allocator);
    defer {
        for (argv) |arg| allocator.free(arg);
        allocator.free(argv);
    }
    var file_arg: ?[]const u8 = null;
    var theme_arg: ?[]const u8 = null;
    {
        var i: usize = 1;
        while (i < argv.len) : (i += 1) {
            if (std.mem.eql(u8, argv[i], "--theme")) {
                if (i + 1 < argv.len) {
                    theme_arg = argv[i + 1];
                    i += 1;
                }
            } else if (file_arg == null) {
                file_arg = argv[i];
            }
        }
    }

    for (argv) |arg| {
        if (std.mem.eql(u8, arg, "--bench")) {
            try runBenchmark(allocator);
            return;
        }
    }

    if (theme_arg) |tp| {
        var wbuf: [1024:0]u16 = @splat(0);
        const n = try std.unicode.utf8ToUtf16Le(wbuf[0..], tp);
        wbuf[n] = 0;
        if (file_io.loadFile(allocator, @ptrCast(&wbuf))) |theme_content| {
            defer allocator.free(theme_content);
            if (theme.parse(theme_content)) |t| a.theme = t;
        } else |_| {}
    }

    // Load file from command line, or use sample text.
    var initial: ?[]u8 = null;
    defer if (initial) |s| allocator.free(s);
    var loaded_path: ?[]u8 = null; // assigned to a.workspace.file_paths[0] after buffers exist
    var loaded_mtime: ?u64 = null;
    if (file_arg) |arg_path| {
        var wbuf: [1024:0]u16 = @splat(0);
        const n = try std.unicode.utf8ToUtf16Le(wbuf[0..], arg_path);
        wbuf[n] = 0;
        initial = file_io.loadFile(allocator, @ptrCast(&wbuf)) catch null;
        if (initial != null) {
            loaded_path = try allocator.dupe(u8, arg_path);
            loaded_mtime = fileMtime(@ptrCast(&wbuf));
        }
    }
    var first_had_crlf = false;
    if (initial) |txt| {
        const norm = stripCrlf(txt);
        first_had_crlf = norm.had_crlf;
        initial = txt[0..norm.len];
    }

    const first_buf = try allocator.create(Buffer);
    first_buf.* = try Buffer.init(allocator, if (initial) |s| s else sample_text);
    try a.workspace.buffers.append(allocator, first_buf);
    a.workspace.buffer = first_buf;
    const first_ed = try allocator.create(Editor);
    first_ed.* = Editor.init(allocator, a.workspace.buffer);
    try a.workspace.editors.append(allocator, first_ed);
    a.workspace.editor = first_ed;
    try a.workspace.file_paths.append(allocator, null); // untitled
    if (loaded_path) |lp| {
        a.workspace.file_paths.items[0] = lp;
        highlight.active_lang = langs_data.detect(lp);
    }
    try a.workspace.scroll_lines.append(allocator, 0);
    try a.workspace.file_mtimes.append(allocator, loaded_mtime);
    try a.workspace.had_crlf.append(allocator, first_had_crlf);
    a.workspace.active = 0;
    try a.layout.panes.append(allocator, .{ .editor_idx = 0, .scroll_line = 0, .scroll_x = 0 });
    a.layout.active_pane = 0;

    defer {
        for (a.workspace.buffers.items) |b| {
            b.deinit();
            allocator.destroy(b);
        }
        for (a.workspace.editors.items) |e| {
            e.deinit();
            allocator.destroy(e);
        }
        for (a.workspace.file_paths.items) |fp| {
            if (fp) |p| allocator.free(p);
        }
        a.workspace.buffers.deinit(allocator);
        a.workspace.editors.deinit(allocator);
        a.workspace.file_paths.deinit(allocator);
        a.workspace.scroll_lines.deinit(allocator);
        a.workspace.file_mtimes.deinit(allocator);
        a.layout.panes.deinit(allocator);
        for (a.search.file_list) |f| allocator.free(f);
        if (a.search.file_list.len > 0) allocator.free(a.search.file_list);
        if (a.search.file_list_root.len > 0) allocator.free(a.search.file_list_root);
    }

    // GDI+ init, then upgrade the window renderer to D2D/DWrite when available.
    // The overlay windows (palette/notify) get their own GDI+ renderers in
    // create() and are never upgraded — see Renderer.tryUpgradeToD2d.
    a.frames.init(); // P0b: FOCUSZ_FRAME_STATS=<file> 时才生效（帧耗时基线）
    try a.renderer.startup();
    a.renderer.tryUpgradeToD2d();
    defer a.renderer.shutdown();
    // Restore the persisted theme before resources are built so the first
    // frame (and every brush) already matches it.
    loadSavedTheme(a, allocator);
    var font_name: [64:0]u16 = @splat(0);
    const font_len = try std.unicode.utf8ToUtf16Le(font_name[0..], "Consolas");
    font_name[font_len] = 0;
    try a.renderer.makeResources(@ptrCast(&font_name), a.theme);

    // Window (platform layer owns class registration + creation)
    const win: platform.Window = try platform.createWindow(.{
        .class_name = std.unicode.utf8ToUtf16LeStringLiteral("FocusedEditorZig"),
        .title = std.unicode.utf8ToUtf16LeStringLiteral("Focused (Zig + GDI+)"),
        .client_w = @intFromFloat(1000.0 * a.renderer.dpi_scale),
        .client_h = @intFromFloat(700.0 * a.renderer.dpi_scale),
        .proc = wndProc,
        .user = a,
    });
    a.window.hwnd = win.handle;
    // focus platform_set_border_color: recolor the native caption to the theme
    // background (moved out of createWindow when the platform layer took over
    // window creation — behaviour must stay byte-identical, A6 pins it).
    applyDwmCaptionColor(a, win.handle);
    // GPU presentation binds to the window (flip-model swapchain); before
    // this the D2D renderer was window-less, so it must come after
    // createWindow and before the first paint.
    a.renderer.attachHwnd(win.handle);

    // Floating command palette window (focus-style separate window).
    // The palette's context-free callbacks reach the App through this
    // pointer (ap() in this file).
    a.palette.on_command = paletteCommand;
    a.palette.on_file = paletteOpenFile;
    a.palette.run_search = runSearch;
    a.palette.on_theme = commitThemeFile;
    a.palette.on_theme_preview = previewThemeFile;
    a.palette.on_theme_cancel = cancelThemePreview;
    a.palette.on_language = paletteChooseLanguage;
    a.palette.on_search_pick = onSearchPick;
    a.palette.on_close = freeSearchCache;
    a.palette.on_project = onProjectPick;
    try a.palette.create(a, win.handle);
    try a.notify.create(a, win.handle);
    // Long-lived measure context on the stable window DC (CS_OWNDC).
    // MUST be ready before win.show(): the first WM_PAINT measures line
    // numbers, and a missing context would misplace them (click repaint
    // then shifts them left).
    const win_dc = platform.getDC(win.handle);
    if (win_dc != null) {
        a.renderer.createMeasureContext(win_dc) catch {};
        platform.releaseDC(win.handle, win_dc);
    }
    // focus's char_size (font advance): sizes the scrollbar (floor(1.5 * char))
    a.viewport.char_advance = a.renderer.measureText("0");
    // restore the last session when launched without a file argument
    if (file_arg == null) {
        if (loadSession(a, allocator)) |sess| {
            defer {
                for (sess.paths) |pp| allocator.free(pp);
                allocator.free(sess.paths);
            }
            for (sess.paths) |sp| {
                openFile(a, sp) catch {};
            }
            // drop the pristine untitled placeholder (session files start at 0).
            // closeBuffer removes the ACTIVE buffer, and openFile just made
            // the last restored file active — point back at the placeholder.
            var dropped_placeholder = false;
            if (a.workspace.buffers.items.len > 1 and a.workspace.file_paths.items[0] == null and !a.workspace.editors.items[0].dirty) {
                a.workspace.active = 0;
                closeBuffer(a, win.handle);
                dropped_placeholder = true;
            }
            if (a.workspace.buffers.items.len > 0) {
                // sess.active was saved against the WITH-placeholder layout
                // (it is the live a.workspace.active); the drop shifted every buffer
                // down by one, so shift the restored index too .
                const active = if (dropped_placeholder and sess.active > 0) sess.active - 1 else sess.active;
                activateBuffer(a, @min(active, a.workspace.buffers.items.len - 1));
            }
        }
    }

    platform.showWindow(win);
    platform.setTimer(win, .disk_poll, 1000); // disk-modification poll
    updateTitle(a, win.handle);

    // Message loop (P2b-2): one iteration == one input frame.
    //   beginFrame -> pump (wndProc collects into the frame table) -> dispatch
    // beginFrame MUST come first: it clears the previous frame's derived state
    // and this frame's events are pushed AFTER it (plan 4.2). Painting, timers
    // and the other non-input messages keep running synchronously in the pump.
    while (true) {
        a.input.beginFrame();
        if (!platform.pumpMessage()) break;
        drainInputFrame(a);
        a.input.endFrame();
        // Anything that moved the caret this frame (typing, backspace, arrows,
        // Home/End, PgUp/PgDn, Ctrl+G, a click, the wheel, a pane switch, the
        // wrap toggle) re-anchors a running IME composition here - one call per
        // input frame, and syncImePos only touches IMM when the caret moved.
        _ = syncImePos(a, false);
    }
}

test "one input frame drives the key table, the overlay and the buffer" {
    // P2b-2 guard: the pump collects, runInputFrame drains and dispatches.
    // This exercises the whole chain in-process - key table -> action ->
    // in-window overlay -> committed find -> buffer - without a window, which
    // is also the only way to prove the overlay path works, since the A6
    // overlay scenario's driver input never reaches the app (FINDINGS #2b).
    const alloc = std.testing.allocator;
    const ev = @import("input/event.zig");
    const io = @import("input/input.zig");
    var app_local: App = .{};
    app_local.allocator = alloc;
    const a: *App = &app_local;
    defer {
        app_local.workspace.buffer = undefined;
        app_local.workspace.editor = undefined;
    }
    // long enough that the wheel has somewhere to scroll (maxScrollPx > 0)
    var buffer = try Buffer.init(alloc, "hello const world\n" ++ ("const again\n" ** 200));
    defer buffer.deinit();
    var editor = Editor.init(alloc, &buffer);
    defer editor.deinit();
    app_local.workspace.buffer = &buffer;
    app_local.workspace.editor = &editor;
    app_local.renderer.line_height = 27.5;
    app_local.renderer.dpi_scale = 1.0;
    // afterEdit -> updateTitle reads the active path, and the pane helpers
    // read the layout: both exist exactly like they do after main()'s setup.
    try app_local.workspace.file_paths.append(alloc, null);
    defer app_local.workspace.file_paths.deinit(alloc);
    try app_local.layout.panes.append(alloc, .{ .editor_idx = 0, .scroll_line = 0, .scroll_x = 0 });
    defer app_local.layout.panes.deinit(alloc);

    // Frame 1: Ctrl+F through the key table, then the messages Windows really
    // sends for it - the control echo (0x06, dropped at collection but spending
    // the key's text_input budget) and the typed filter characters.
    a.input.beginFrame();
    a.input.push(.{
        .kind = .keyboard,
        .key = ev.KeyCode.fromAscii('F'),
        .vk = 'F',
        .mods = .{ .ctrl = true },
        .text_input_count = 1,
    });
    a.input.collect(@import("c.zig").w.WM_CHAR, 0x06, 0);
    for ("const") |ch| a.input.collect(@import("c.zig").w.WM_CHAR, ch, 0);
    drainInputFrame(a);
    try std.testing.expectEqual(app_mod.OverlayKind.find, a.overlay.kind);
    try std.testing.expectEqualStrings("const", a.overlay.text[0..a.overlay.len]);

    // Frame 2: Enter commits the find through the key table and jumps to the
    // first match in the buffer.
    a.input.beginFrame();
    a.input.push(.{ .kind = .keyboard, .key = .enter, .vk = 13 });
    drainInputFrame(a);
    try std.testing.expectEqual(app_mod.OverlayKind.none, a.overlay.kind);
    try std.testing.expectEqual(@as(usize, 6), a.workspace.editor.cursor);
    try std.testing.expectEqual(@as(usize, 11), a.workspace.editor.anchor);

    // Frame 3: a wheel burst in one batch keeps every sub-notch delta, and the
    // frame is drained exactly once (the table survives until beginFrame).
    const fine = @as(usize, @as(u16, @bitCast(@as(i16, -8)))) << 16;
    a.input.beginFrame();
    a.input.collect(@import("c.zig").w.WM_MOUSEWHEEL, fine, 0);
    a.input.collect(@import("c.zig").w.WM_MOUSEWHEEL, fine, 0);
    const target_before = a.workspace.editor.viewport.scroll_px_target;
    drainInputFrame(a);
    try std.testing.expectEqual(@as(usize, 2), a.input.collected);
    try std.testing.expectEqual(@as(?io.Event, null), a.input.next());
    // wheel down (delta -8) twice: the sub-notch deltas accumulate (+16px)
    try std.testing.expectEqual(target_before + 16.0, a.workspace.editor.viewport.scroll_px_target);

    // Frame 4: the chord prefix must reach the key table while the EDITORS
    // widget is active (P4 regression: the legacy fall-through switch ran
    // before the key table and turned Ctrl+Alt+X - the split chord - into a
    // cut, which A6's split scenario caught as a 27055 px difference).
    a.input.beginFrame();
    a.input.push(.{
        .kind = .keyboard,
        .key = ev.KeyCode.fromAscii('X'),
        .vk = 'X',
        .mods = .{ .ctrl = true, .alt = true },
    });
    drainInputFrame(a);
    try std.testing.expectEqual(keymap_mod.ChordPrefix.split, a.keymap.chord);
    try std.testing.expectEqual(@as(usize, 6), a.workspace.editor.cursor); // untouched: no cut
}

test "plain characters typed in an overlay reach its field" {
    // User report (2026-09-11): with the find overlay open, direct English
    // typing never reached the field; IME commits did. overlay.handleKey
    // claimed EVERY key press, so noteKeyboardOutcome armed the echo budget
    // for each character key and Input.next() dropped the WM_CHAR that
    // followed its keydown (within the 50 ms TTL). The IME path worked only
    // because its commit lands after the TTL. The older "one input frame"
    // test above collects bare WM_CHARs without the per-character keydowns -
    // a sequence a real keyboard never produces - which is why it never
    // caught this.
    const alloc = std.testing.allocator;
    const ev = @import("input/event.zig");
    var app_local: App = .{};
    app_local.allocator = alloc;
    const a: *App = &app_local;
    defer {
        app_local.workspace.buffer = undefined;
        app_local.workspace.editor = undefined;
    }
    var buffer = try Buffer.init(alloc, "hello const world\n" ** 40);
    defer buffer.deinit();
    var editor = Editor.init(alloc, &buffer);
    defer editor.deinit();
    app_local.workspace.buffer = &buffer;
    app_local.workspace.editor = &editor;
    app_local.renderer.line_height = 27.5;
    app_local.renderer.dpi_scale = 1.0;
    try app_local.workspace.file_paths.append(alloc, null);
    defer app_local.workspace.file_paths.deinit(alloc);
    try app_local.layout.panes.append(alloc, .{ .editor_idx = 0, .scroll_line = 0, .scroll_x = 0 });
    defer app_local.layout.panes.deinit(alloc);

    // Frame 1: Ctrl+F opens the find overlay; its 0x06 echo spends the budget
    // the keydown armed (the same message sequence as the test above).
    a.input.beginFrame();
    a.input.push(.{
        .kind = .keyboard,
        .key = ev.KeyCode.fromAscii('F'),
        .vk = 'F',
        .mods = .{ .ctrl = true },
        .text_input_count = 1,
    });
    a.input.collect(@import("c.zig").w.WM_CHAR, 0x06, 0);
    drainInputFrame(a);
    try std.testing.expectEqual(app_mod.OverlayKind.find, a.overlay.kind);
    // Opening the overlay must itself schedule the paint (2026-09-22: the
    // quit confirm armed by WM_CLOSE painted nothing on an idle window and
    // the app looked unquittable - openOverlay is where the frame goes dirty).
    try std.testing.expect(a.painter.invalidated);

    // Frame 2: type "ok.@6" the way a real keyboard does - a KEYDOWN then its
    // WM_CHAR per character. The '.' keydown carries an OEM vk (0xBE) whose
    // KeyCode is not printable, covering the OEM half of the text-key test;
    // '@' arrives from AltGr (Windows reports Ctrl+Alt - the dialog must
    // decline it so the alt rule clears the budget), '6' from the numpad.
    a.input.beginFrame();
    a.input.push(.{
        .kind = .keyboard,
        .key = ev.KeyCode.fromAscii('O'),
        .vk = 'O',
        .text_input_count = 1,
    });
    a.input.collect(@import("c.zig").w.WM_CHAR, 'o', 0);
    a.input.push(.{
        .kind = .keyboard,
        .key = ev.KeyCode.fromAscii('K'),
        .vk = 'K',
        .text_input_count = 1,
    });
    a.input.collect(@import("c.zig").w.WM_CHAR, 'k', 0);
    a.input.push(.{
        .kind = .keyboard,
        .key = .oem_period,
        .vk = 0xBE,
    });
    a.input.collect(@import("c.zig").w.WM_CHAR, '.', 0);
    a.input.push(.{
        .kind = .keyboard,
        .key = ev.KeyCode.fromAscii('Q'),
        .vk = 'Q',
        .mods = .{ .ctrl = true, .alt = true }, // AltGr
        .text_input_count = 1,
    });
    a.input.collect(@import("c.zig").w.WM_CHAR, '@', 0);
    a.input.push(.{
        .kind = .keyboard,
        .key = .numpad_6,
        .vk = 0x66,
    });
    a.input.collect(@import("c.zig").w.WM_CHAR, '6', 0);
    drainInputFrame(a);
    try std.testing.expectEqualStrings("ok.@6", a.overlay.text[0..a.overlay.len]);

    // Frame 3: Enter still commits (the overlay keeps consuming it) and its
    // 0x0D echo never becomes field text. "ok.@6" is not in the buffer, so a
    // correct commit finds no match and leaves the cursor untouched.
    a.input.beginFrame();
    a.input.push(.{ .kind = .keyboard, .key = .enter, .vk = 13, .text_input_count = 0 });
    a.input.collect(@import("c.zig").w.WM_CHAR, 0x0D, 0);
    drainInputFrame(a);
    try std.testing.expectEqual(app_mod.OverlayKind.none, a.overlay.kind);
    try std.testing.expectEqual(@as(usize, 0), a.workspace.editor.cursor);
    try std.testing.expectEqual(@as(usize, 0), a.workspace.editor.anchor);
}

test "Enter in the editor breaks the line and inherits the auto-indent" {
    // Adversarial review r2, 0.1 (P0-1): plain(.enter, .open_entry) in the
    // EDITORS table consumed Enter before legacyKeySwitch's VK_RETURN branch
    // (the only newline path) could run, and open_entry does nothing outside
    // the files overlay - the editor could not break a line at all since the
    // P2b-2 event-layer rework. Same class as FINDINGS #2's dead F8, which
    // that batch fixed alone. focus's default table binds Enter to
    // break_line (config/default.focus-config:234).
    const alloc = std.testing.allocator;
    var app_local: App = .{};
    app_local.allocator = alloc;
    const a: *App = &app_local;
    defer {
        app_local.workspace.buffer = undefined;
        app_local.workspace.editor = undefined;
    }
    var buffer = try Buffer.init(alloc, "    aaa\nbbb\n");
    defer buffer.deinit();
    var editor = Editor.init(alloc, &buffer);
    defer editor.deinit();
    app_local.workspace.buffer = &buffer;
    app_local.workspace.editor = &editor;
    app_local.renderer.line_height = 27.5;
    app_local.renderer.dpi_scale = 1.0;
    try app_local.workspace.file_paths.append(alloc, null);
    defer app_local.workspace.file_paths.deinit(alloc);
    try app_local.layout.panes.append(alloc, .{ .editor_idx = 0, .scroll_line = 0, .scroll_x = 0 });
    defer app_local.layout.panes.deinit(alloc);

    // Cursor at the end of "    aaa"; Enter arrives as the Windows pair
    // WM_KEYDOWN VK_RETURN + WM_CHAR 0x0D.
    editor.cursor = 7;
    editor.anchor = 7;
    const lines_before = buffer.lineCount();
    a.input.beginFrame();
    a.input.push(.{ .kind = .keyboard, .key = .enter, .vk = 13, .text_input_count = 0 });
    a.input.collect(@import("c.zig").w.WM_CHAR, 0x0D, 0);
    drainInputFrame(a);

    try std.testing.expectEqual(lines_before + 1, buffer.lineCount());
    var out: [32]u8 = undefined;
    const text = buffer.copyRange(0, buffer.len, &out);
    try std.testing.expectEqualStrings("    aaa\n    \nbbb\n", text);
}

test "converting indentation to tabs emits tabs and keeps the tail honest" {
    // Adversarial review r2, P0-2: the to_tabs branch appended '\n' instead
    // of '\t' - "    a\n" became "\na\n" (indent erased into blank lines) -
    // and every line got a trailing newline even when the source had none.
    const alloc = std.testing.allocator;
    var app_local: App = .{};
    app_local.allocator = alloc;
    const a: *App = &app_local;
    defer {
        app_local.workspace.buffer = undefined;
        app_local.workspace.editor = undefined;
    }
    var buffer = try Buffer.init(alloc, "    a\n        b\nno indent\n");
    defer buffer.deinit();
    var editor = Editor.init(alloc, &buffer);
    defer editor.deinit();
    app_local.workspace.buffer = &buffer;
    app_local.workspace.editor = &editor;
    try app_local.workspace.file_paths.append(alloc, null);
    defer app_local.workspace.file_paths.deinit(alloc);
    try app_local.layout.panes.append(alloc, .{ .editor_idx = 0, .scroll_line = 0, .scroll_x = 0 });
    defer app_local.layout.panes.deinit(alloc);

    @import("editor_manager.zig").convertIndentation(a, true);
    var out: [64]u8 = undefined;
    const text = buffer.copyRange(0, buffer.len, &out);
    try std.testing.expectEqualStrings("\ta\n\t\tb\nno indent\n", text);

    // No trailing newline in the source: the conversion must not add one.
    var buffer2 = try Buffer.init(alloc, "    a");
    defer buffer2.deinit();
    var editor2 = Editor.init(alloc, &buffer2);
    defer editor2.deinit();
    app_local.workspace.buffer = &buffer2;
    app_local.workspace.editor = &editor2;
    @import("editor_manager.zig").convertIndentation(a, true);
    var out2: [16]u8 = undefined;
    const text2 = buffer2.copyRange(0, buffer2.len, &out2);
    try std.testing.expectEqualStrings("\ta", text2);
}

test "quitting with a dirty buffer asks first, and Cancel keeps the session" {
    // Adversarial review r2, P0-6: neither exit path checked for unsaved
    // buffers (X button: WM_CLOSE -> DefWindowProc -> DestroyWindow with no
    // question; Alt+F4: raw PostQuitMessage that even skipped WM_DESTROY).
    // requestQuit is the single choke point; the dirty case must confirm,
    // and Cancel must withdraw the quit without touching the session.
    // The confirm is focus's unsaved-buffers dialog (2026-09-22): buttons
    // Save (Y/S/A) / Don't Save (D/N) / Cancel (Escape/C), Enter takes the
    // FOCUSED button, and a stray letter answers nothing.
    const alloc = std.testing.allocator;
    const ev = @import("input/event.zig");
    const dlg = @import("widgets/dialog.zig");
    var app_local: App = .{};
    app_local.allocator = alloc;
    const a: *App = &app_local;
    defer {
        app_local.workspace.buffer = undefined;
        app_local.workspace.editor = undefined;
    }
    var buffer = try Buffer.init(alloc, "hello\n");
    defer buffer.deinit();
    var editor = Editor.init(alloc, &buffer);
    defer editor.deinit();
    app_local.workspace.buffer = &buffer;
    app_local.workspace.editor = &editor;
    try app_local.workspace.buffers.append(alloc, &buffer);
    defer app_local.workspace.buffers.deinit(alloc);
    try app_local.workspace.file_paths.append(alloc, null);
    defer app_local.workspace.file_paths.deinit(alloc);
    try app_local.workspace.file_mtimes.append(alloc, null);
    defer app_local.workspace.file_mtimes.deinit(alloc);
    try app_local.workspace.had_crlf.append(alloc, false);
    defer app_local.workspace.had_crlf.deinit(alloc);
    try app_local.workspace.editors.append(alloc, &editor);
    defer app_local.workspace.editors.deinit(alloc);
    try app_local.layout.panes.append(alloc, .{ .editor_idx = 0, .scroll_line = 0, .scroll_x = 0 });
    defer app_local.layout.panes.deinit(alloc);

    // Dirty buffer: the quit turns into the dialog (no prompt bar anymore).
    editor.dirty = true;
    dlg.requestQuit(a);
    try std.testing.expect(a.quit_pending);
    try std.testing.expect(a.quit_confirm.isActive());
    try std.testing.expectEqual(app_mod.OverlayKind.none, a.overlay.kind);
    try std.testing.expectEqual(@as(usize, 0), a.quit_confirm.focused_button_index); // Enter = "Save", focus parity

    // A stray letter answers NOTHING (a random 'x' must not save-and-quit).
    a.input.beginFrame();
    a.input.push(.{ .kind = .keyboard, .key = ev.KeyCode.fromAscii('X'), .vk = 'X' });
    drainInputFrame(a);
    try std.testing.expect(a.quit_confirm.isActive());
    try std.testing.expect(a.quit_pending);

    // Escape answers Cancel: the quit is withdrawn, the session keeps running.
    a.input.beginFrame();
    a.input.push(.{ .kind = .keyboard, .key = .escape, .vk = 0x1B });
    drainInputFrame(a);
    try std.testing.expect(!a.quit_pending);
    try std.testing.expect(!a.quit_confirm.isActive());
    try std.testing.expectEqualStrings("hello\n", blk: {
        var out: [16]u8 = undefined;
        break :blk buffer.copyRange(0, buffer.len, &out);
    });

    // 'D' / 'N' answer Don't Save: the quit proceeds (headless finalQuit is
    // inert with no window; the state says it went through).
    editor.dirty = true;
    dlg.requestQuit(a);
    try std.testing.expect(a.quit_confirm.isActive());
    a.input.beginFrame();
    a.input.push(.{ .kind = .keyboard, .key = ev.KeyCode.fromAscii('N'), .vk = 'N' });
    drainInputFrame(a);
    try std.testing.expect(!a.quit_pending);
    try std.testing.expect(!a.quit_confirm.isActive());
    try std.testing.expect(editor.dirty); // Don't Save discards in memory only

    // Clean buffers never show the dialog (with no window in the test the
    // destroy step is inert; the point is no confirm appears).
    editor.dirty = false;
    dlg.requestQuit(a);
    try std.testing.expect(!a.quit_confirm.isActive());
    try std.testing.expect(!a.quit_pending);
}

test "confirm dialog buttons track mouse hover" {
    // focus draw_button's hot state: the button under the pointer lights up.
    // The dialog tracks hover through mouse_move events against the SAME
    // shared layout the painter and the click hit-test use, change-gated so
    // wandering the message line costs no repaint.
    const alloc = std.testing.allocator;
    const dlg = @import("widgets/dialog.zig");
    const confirmDialogLayout = @import("paint.zig").confirmDialogLayout;
    var app_local: App = .{};
    app_local.allocator = alloc;
    const a: *App = &app_local;
    defer {
        app_local.workspace.buffer = undefined;
        app_local.workspace.editor = undefined;
    }
    var buffer = try Buffer.init(alloc, "hello\n");
    defer buffer.deinit();
    var editor = Editor.init(alloc, &buffer);
    defer editor.deinit();
    app_local.workspace.buffer = &buffer;
    app_local.workspace.editor = &editor;
    try app_local.workspace.buffers.append(alloc, &buffer);
    defer app_local.workspace.buffers.deinit(alloc);
    try app_local.workspace.file_paths.append(alloc, null);
    defer app_local.workspace.file_paths.deinit(alloc);
    try app_local.workspace.file_mtimes.append(alloc, null);
    defer app_local.workspace.file_mtimes.deinit(alloc);
    try app_local.workspace.had_crlf.append(alloc, false);
    defer app_local.workspace.had_crlf.deinit(alloc);
    try app_local.workspace.editors.append(alloc, &editor);
    defer app_local.workspace.editors.deinit(alloc);
    try app_local.layout.panes.append(alloc, .{ .editor_idx = 0, .scroll_line = 0, .scroll_x = 0 });
    defer app_local.layout.panes.deinit(alloc);
    app_local.window.client_w = 1200;
    app_local.window.client_h = 800;

    editor.dirty = true;
    dlg.requestQuit(a);
    try std.testing.expect(a.quit_confirm.isActive());
    try std.testing.expectEqual(@as(usize, std.math.maxInt(usize)), a.confirm_hover); // armed clean

    // Moving over buttons[1] lights exactly that button.
    const lay = confirmDialogLayout(a).?;
    a.input.beginFrame();
    a.input.push(.{ .kind = .mouse_move, .x = @intFromFloat(lay.buttons[1].x + 3), .y = @intFromFloat(lay.buttons[1].y + 3) });
    drainInputFrame(a);
    try std.testing.expectEqual(@as(usize, 1), a.confirm_hover);

    // Moving off the button row clears the hover.
    a.input.beginFrame();
    a.input.push(.{ .kind = .mouse_move, .x = 4, .y = 4 });
    drainInputFrame(a);
    try std.testing.expectEqual(@as(usize, std.math.maxInt(usize)), a.confirm_hover);

    // Hover rides on the shared layout: the point that lights buttons[1] is
    // inside the rect the click hit-test would also resolve to buttons[1].
    a.input.beginFrame();
    a.input.push(.{ .kind = .mouse_move, .x = @intFromFloat(lay.buttons[1].x + 3), .y = @intFromFloat(lay.buttons[1].y + 3) });
    drainInputFrame(a);
    try std.testing.expectEqual(@as(usize, 1), a.confirm_hover);
    a.input.beginFrame();
    a.input.push(.{ .kind = .mouse_button, .button = .mouse_left, .x = @intFromFloat(lay.buttons[1].x + 3), .y = @intFromFloat(lay.buttons[1].y + 3), .pressed = true });
    drainInputFrame(a);
    try std.testing.expect(!a.quit_confirm.isActive()); // same geometry answers the click
}

test "quitting with Save (Y) writes dirty buffers, then the gate sees them clean" {
    // focus's deferred quit: Save saves every dirty buffer and runs the quit
    // gate again - all clean quits, a still-dirty buffer (cancelled
    // save-as / failed save) re-arms the dialog instead of quitting.
    const alloc = std.testing.allocator;
    const ev = @import("input/event.zig");
    const dlg = @import("widgets/dialog.zig");
    var app_local: App = .{};
    app_local.allocator = alloc;
    const a: *App = &app_local;
    defer {
        app_local.workspace.buffer = undefined;
        app_local.workspace.editor = undefined;
    }
    var buffer = try Buffer.init(alloc, "typed before quitting\n");
    defer buffer.deinit();
    var editor = Editor.init(alloc, &buffer);
    defer editor.deinit();
    app_local.workspace.buffer = &buffer;
    app_local.workspace.editor = &editor;
    try app_local.workspace.buffers.append(alloc, &buffer);
    defer app_local.workspace.buffers.deinit(alloc);
    try app_local.workspace.file_paths.append(alloc, try alloc.dupe(u8, "._quit_save_test.txt"));
    defer {
        alloc.free(app_local.workspace.file_paths.items[0].?);
        _ = app_local.workspace.file_paths.pop();
        app_local.workspace.file_paths.deinit(alloc);
    }
    try app_local.workspace.file_mtimes.append(alloc, null);
    defer app_local.workspace.file_mtimes.deinit(alloc);
    try app_local.workspace.had_crlf.append(alloc, false);
    defer app_local.workspace.had_crlf.deinit(alloc);
    try app_local.workspace.editors.append(alloc, &editor);
    defer app_local.workspace.editors.deinit(alloc);
    try app_local.layout.panes.append(alloc, .{ .editor_idx = 0, .scroll_line = 0, .scroll_x = 0 });
    defer app_local.layout.panes.deinit(alloc);
    var wide: [24:0]u16 = @splat(0);
    const wn = std.unicode.utf8ToUtf16Le(wide[0..], "._quit_save_test.txt") catch unreachable;
    wide[wn] = 0;
    defer _ = platform.deleteFile(@ptrCast(&wide));

    editor.dirty = true;
    dlg.requestQuit(a);
    try std.testing.expect(a.quit_confirm.isActive());
    // 'Y' = Save: writes the buffer, then the re-run gate finds it clean.
    a.input.beginFrame();
    a.input.push(.{ .kind = .keyboard, .key = ev.KeyCode.fromAscii('Y'), .vk = 'Y' });
    drainInputFrame(a);
    try std.testing.expect(!editor.dirty);
    try std.testing.expect(!a.quit_pending); // gate passed through (headless finalQuit is inert)
    const saved = try @import("file_io.zig").loadFile(alloc, @ptrCast(&wide));
    defer alloc.free(saved);
    try std.testing.expectEqualStrings("typed before quitting\n", saved);
}

test "a consumed chord does not eat the next typed character" {
    // User report (2026-09-10): after Ctrl+Alt+X (split) the FIRST character
    // typed in the new pane vanished, later ones were fine. The chord is
    // consumed, which arms Input's TEXT_INPUT budget - but a real keyboard
    // sends no WM_CHAR for Ctrl+Alt+<letter> (it arrives as WM_SYSKEYDOWN),
    // so the budget stayed armed and swallowed the user's next character.
    const alloc = std.testing.allocator;
    const ev = @import("input/event.zig");
    var app_local: App = .{};
    app_local.allocator = alloc;
    const a: *App = &app_local;
    defer {
        app_local.workspace.buffer = undefined;
        app_local.workspace.editor = undefined;
    }
    var buffer = try Buffer.init(alloc, "hello const world\n" ** 40);
    defer buffer.deinit();
    var editor = Editor.init(alloc, &buffer);
    defer editor.deinit();
    app_local.workspace.buffer = &buffer;
    app_local.workspace.editor = &editor;
    app_local.renderer.line_height = 27.5;
    app_local.renderer.dpi_scale = 1.0;
    try app_local.workspace.file_paths.append(alloc, null);
    defer app_local.workspace.file_paths.deinit(alloc);
    try app_local.layout.panes.append(alloc, .{ .editor_idx = 0, .scroll_line = 0, .scroll_x = 0 });
    defer app_local.layout.panes.deinit(alloc);

    // Frame 1: the split chord, consumed by the key table (no WM_CHAR follows
    // on a real keyboard, so nothing spends the budget).
    a.input.beginFrame();
    a.input.push(.{
        .kind = .keyboard,
        .key = ev.KeyCode.fromAscii('X'),
        .vk = 'X',
        .mods = .{ .ctrl = true, .alt = true },
        .text_input_count = 1,
    });
    drainInputFrame(a);
    try std.testing.expectEqual(keymap_mod.ChordPrefix.split, a.keymap.chord);
    try std.testing.expectEqual(@as(u8, 1), a.input.suppress_text_input); // armed

    // The user then types: the character is theirs, not an echo.
    platform.sleepMs(80); // the chord and the typing are not one batch
    const before = a.workspace.buffer.len;
    a.input.beginFrame();
    a.input.collect(@import("c.zig").w.WM_CHAR, 'c', 0);
    drainInputFrame(a);
    try std.testing.expectEqual(before + 1, a.workspace.buffer.len);
}

test "the cursor-follow tween lands on the last row and a focus loss leaves it there" {
    // User report (2026-09-10): with the caret on the last line of the file,
    // the editor window losing the focus hid that last line - only the
    // second-to-last line stayed at the bottom. The focus loss itself never
    // moved the viewport (focus only changes how the editor is DRAWN,
    // draw.jai:915): it forced the next FULL repaint, and that repaint drew the
    // truth. The truth was that the scroll tween's LANDING had left
    // (scroll_line, scroll_px) one row apart:
    //
    //   @round(max_scroll * lineHeight) drops below the f32 product, so
    //   floor(rounded / lineHeight) == max_scroll - 1, and only THEN was px
    //   snapped to the target - which sits exactly ON the max_scroll row
    //   boundary (activePaneYOff == 0, no partial row peeking in at the
    //   bottom). The paint therefore covered rows
    //   [max_scroll-1, max_scroll-1+rows-1] and never drew the last line; the
    //   stale pixels the scroll fast path had left from the fractional tween
    //   frames kept it "visible" until something repainted fully.
    const alloc = std.testing.allocator;
    var app_local: App = .{};
    app_local.allocator = alloc;
    const a: *App = &app_local;
    defer {
        app_local.workspace.buffer = undefined;
        app_local.workspace.editor = undefined;
    }
    // The geometry of the report: 200% DPI, real Consolas line height
    // (55.138466px), 1529px client area -> 26 visible rows. The LAST line
    // carries text, so a row that is not drawn is visible as missing pixels.
    var buffer = try Buffer.init(alloc, ("line of text\n" ** 1110) ++ "THE LAST LINE");
    defer buffer.deinit();
    var editor = Editor.init(alloc, &buffer);
    defer editor.deinit();
    app_local.workspace.buffer = &buffer;
    app_local.workspace.editor = &editor;
    app_local.renderer.line_height = 55.138466;
    app_local.renderer.dpi_scale = 2.0;
    app_local.window.client_w = 700;
    app_local.window.client_h = 1529;
    try app_local.workspace.file_paths.append(alloc, null); // updateTitle reads it
    defer app_local.workspace.file_paths.deinit(alloc);
    try app_local.layout.panes.append(alloc, .{ .editor_idx = 0, .scroll_line = 0, .scroll_x = 0 });
    defer app_local.layout.panes.deinit(alloc);
    defer app_local.workspace.editor.viewport.scroll_anim_active = false;

    const rows = visibleRows(a);
    try std.testing.expectEqual(@as(usize, 26), rows);
    try std.testing.expectEqual(@as(usize, 1111), buffer.lineCount());

    // Ctrl+End: caret to the very end, then the cursor follow
    // (afterEdit -> clampScroll -> ensureCursorVisible -> scrollToLineTarget)
    // retargets the 0.1s chase tween - the same path a wheel burst to the
    // bottom ends in.
    editor.cursor = buffer.len;
    editor.anchor = editor.cursor;
    afterEdit(a, null);
    try std.testing.expect(app_local.workspace.editor.viewport.scroll_anim_active);
    // Land the tween (0.1s of qpc time in the app; jump the tween clock here).
    app_local.workspace.editor.viewport.scroll_anim_t0 = qpcNow() -| (qpcFreqCached(a) / 4);
    _ = updateScrollTween(a);
    try std.testing.expect(!app_local.workspace.editor.viewport.scroll_anim_active);

    const vp = &app_local.workspace.editor.viewport;
    // 1) The landing sits ON max scroll: the last line is the bottom row.
    try std.testing.expectEqual(buffer.lineCount() - rows, vp.scroll_line);
    // 2) ... and row and pixel agree (floor(px/lh) == scroll_line). Breaking
    //    this is what silently dropped the last line: pre-fix the landing left
    //    scroll_line == 1084 with px == 1085*lineHeight.
    try std.testing.expectEqual(vp.scroll_line, viewport.rowFromPx(a, vp.scroll_px));
    // 3) The paint window reaches the last line and its row ends INSIDE the
    //    pane (the P0 invariant of "last line is fully visible at max scroll").
    try std.testing.expect(vp.scroll_line + rows >= buffer.lineCount());
    const r = paneRect(a, 0);
    try std.testing.expect(padTop(a) + @as(f32, @floatFromInt(rows)) * lineHeight(a) <= r.h + 0.01);
    // ... and the caret's row is one of the rows that fit.
    const lc = buffer.byteToLineCol(editor.cursor);
    try std.testing.expectEqual(@as(usize, rows - 1), @import("paint.zig").caretRowOffset(a, lc));

    // Losing the focus runs the REAL handler the window proc calls.
    const sl = vp.scroll_line;
    const px = vp.scroll_px;
    const target = vp.scroll_px_target;
    onKillFocus(a);
    try std.testing.expectEqual(sl, vp.scroll_line);
    try std.testing.expectEqual(px, vp.scroll_px);
    try std.testing.expectEqual(target, vp.scroll_px_target);
    try std.testing.expect(!vp.scroll_anim_active);
    try std.testing.expect(!a.window.ime_composing); // the one thing it does do
}
