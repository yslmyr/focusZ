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
const actions = @import("actions.zig");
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

fn wmCharToUtf8(a: *App, cp: u16, out: *[4]u8) ?[]const u8 {
    return a.window.surrogate_combiner.feed(cp, out);
}

// ---- mouse hit test ----

fn hitTest(a: *App, x: i32, y: i32) struct { line: usize, col: usize } {
    // Map to the ACTIVE pane's local coordinates; clicks below the text
    // area (build panel region) clamp to the last row.
    const r = paneRect(a, a.layout.active_pane);
    var ty = @as(f32, @floatFromInt(y)) - r.y;
    if (ty >= r.h) ty = r.h - 1.0;
    if (ty < 0.0) ty = 0.0;
    // account for the partially scrolled top row (a.workspace.editor.viewport.scroll_yoff <= 0)
    const row_f = (ty - a.workspace.editor.viewport.scroll_yoff) / lineHeight(
        a,
    );
    const row_i: usize = @intFromFloat(@max(0.0, row_f));
    var line: usize = undefined;
    var seg_base: usize = 0;
    var line_buf: [8192]u8 = undefined;

    if (a.layout.line_wrap) {
        // walk logical lines accumulating wrap segments
        const cpr = wrapCharsPerRow(
            a,
        );
        var seg_starts: [256]usize = undefined;
        line = a.workspace.editor.viewport.scroll_line;
        var consumed: usize = 0;
        var found = false;
        while (line < a.workspace.buffer.lineCount()) : (line += 1) {
            var heap0: ?[]u8 = null;
            defer if (heap0) |hh| a.allocator.free(hh);
            const content0 = lineContentBig(a, line, &line_buf, &heap0);
            const nsegs = wrapSegments(content0, cpr, &seg_starts);
            if (consumed + nsegs > row_i) {
                const seg = row_i - consumed;
                seg_base = if (seg < nsegs) seg_starts[seg] else 0;
                found = true;
                break;
            }
            consumed += nsegs;
        }
        if (!found) line = a.workspace.buffer.lineCount() -| 1;
    } else {
        line = @min(a.workspace.editor.viewport.scroll_line + row_i, a.workspace.buffer.lineCount() -| 1);
        seg_base = 0;
    }
    // column: linear scan measuring UTF-8 prefixes (within the segment)
    var content_heap: ?[]u8 = null;
    defer if (content_heap) |hh| a.allocator.free(hh);
    const content = lineContentBig(a, line, &line_buf, &content_heap);
    // r.x matters for non-first panes: without it a click in the right pane
    // measures its column from the LEFT pane's text origin — hundreds of px
    // past the click — and the caret always clamps to end-of-line.
    const target_x = @as(f32, @floatFromInt(x)) - r.x - gutterWidth(
        a,
    ) - padLeft(
        a,
    ) + a.workspace.editor.viewport.scroll_x;
    if (target_x <= 0) return .{ .line = line, .col = 0 };

    // UTF-16 mirror sized to the content (the fixed [8192]u16 mapped
    // clicks past ~8K units to a truncated prefix; UTF-16 units never
    // exceed the UTF-8 byte count, so content.len always suffices).
    var w16: [8192]u16 = undefined;
    var w16_heap: ?[]u16 = null;
    defer if (w16_heap) |hh| a.allocator.free(hh);
    const w16_dst: []u16 = if (content.len <= w16.len) w16[0..] else blk: {
        const hh = a.allocator.alloc(u16, content.len) catch break :blk w16[0..];
        w16_heap = hh;
        break :blk hh;
    };
    const n16 = render.toUtf16(content, w16_dst);
    // Walk characters; put the caret on the nearer boundary (midpoint rule).
    var byte_pos: usize = seg_base; // start of current char
    var i: usize = 0;
    // advance i until the byte offset reaches the segment base
    var byte_track: usize = 0;
    while (i < n16 and byte_track < seg_base) : (i += 1) {
        const cp0: u21 = w16_dst[i];
        byte_track += std.unicode.utf8CodepointSequenceLength(cp0) catch 1;
    }
    while (i < n16) : (i += 1) {
        const char_end = a.renderer.measureUtf16(w16_dst[0 .. i + 1], i + 1);
        const char_start = if (i == 0) 0.0 else a.renderer.measureUtf16(w16_dst[0..i], i);
        if (target_x < (char_start + char_end) / 2.0) break; // left half -> caret before char
        const cp: u21 = w16_dst[i];
        byte_pos += std.unicode.utf8CodepointSequenceLength(cp) catch 1;
    }
    return .{ .line = line, .col = byte_pos };
}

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
                // Frame pump (focus runs a continuous vsynced loop; we
                // approximate it with a 10ms timer). UpdateWindow paints
                // SYNCHRONOUSLY, bypassing the WM_PAINT queue, so bursts of
                // input messages can neither starve nor clump frames.
                const busy = a.workspace.editor.viewport.scroll_anim_active or a.viewport.sb_dragging or
                    a.viewport.sb_hold_until != 0 or a.viewport.sb_fade_active;
                if (busy) {
                    _ = updateScrollTween(
                        a,
                    );
                    if (a.workspace.editor.viewport.scroll_anim_active or a.viewport.sb_dragging) {
                        invalidateScroll(a, hwnd); // content moved: incremental
                    } else {
                        invalidateScrollbar(a, hwnd); // just the fade walking
                    }
                    platform.updateWindow(winOf(hwnd));
                } else {
                    platform.killTimer(winOf(hwnd), .frame_pump);
                }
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
            clampScroll(
                a,
            );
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
        // ---- input messages (P2b-2) ----
        // Every input message becomes an Event in the frame table; the effects
        // run after the pump returns (runInputFrame), so a burst of messages is
        // dispatched in order against one consistent frame. Non-input messages
        // keep their synchronous handling above and below.
        w.WM_KEYDOWN, w.WM_SYSKEYDOWN, w.WM_KEYUP, w.WM_SYSKEYUP, w.WM_CHAR, w.WM_LBUTTONDBLCLK, w.WM_LBUTTONDOWN, w.WM_LBUTTONUP, w.WM_MOUSEMOVE, w.WM_MOUSEWHEEL, 0x020E, 0x02A3 => {
            a.input.collect(msg, wparam, lparam);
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

// ---- input dispatch (P2b-2) ----

/// Drain the frame's event table in message order and dispatch every event.
/// The caller brackets this with Input.beginFrame / Input.endFrame, in the
/// fixed order (plan 4.2): beginFrame -> pump (which pushes) -> drain/dispatch
/// -> endFrame. beginFrame clears the previous frame's derived state, so the
/// events of THIS frame - including ones a handler pushes while it runs - are
/// pushed after it and stay visible to this same drain.
fn drainInputFrame(a: *App) void {
    while (a.input.next()) |ev| {
        const handled = dispatchEvent(a, ev);
        a.input.noteKeyboardOutcome(ev, handled);
    }
}

/// Route one event to the component that owns it. The return value is focus's
/// `handled`: it also drives the TEXT_INPUT bookkeeping, which drops the
/// character echo of a key press that was consumed.
fn dispatchEvent(a: *App, ev: input_mod.Event) bool {
    switch (ev.kind) {
        .keyboard => {
            // A release never runs a command; it only carries the modifier
            // state change into the frame.
            if (!ev.pressed) return false;
            a.window.last_input_tick = platform.nowTicks();
            // Install the triggering event's modifiers: commands read
            // a.input.mods (what used to be GetKeyState(VK_SHIFT)), so with a
            // batched press/release pair the key's own state must win over the
            // keyboard state at dispatch time.
            a.input.mods = ev.mods;
            // System keys never take the overlay branch: the old WM_SYSKEYDOWN
            // path went straight to the focus keymap.
            if (!ev.system and a.overlay.kind != .none) return overlayKey(a, ev);
            const decision = a.keymap.mapEventToAction(.editors, ev);
            if (decision.build_index) |idx| {
                runBuildIndex(a, a.window.hwnd, idx);
                return true;
            }
            if (decision.action) |action| {
                actions.execute(a, action);
                return true;
            }
            if (decision.consumed) return true; // chord prefix armed
            if (ev.system) {
                if (systemKeyFallback(a, ev)) return true;
                // Unhandled system keys belong to DefWindowProc (Alt+F4 closes,
                // Alt+Space opens the window menu). The OS-neutral event cannot
                // replay a message, so the raw WM_SYSKEYDOWN collect() kept is
                // handed back to the default proc.
                if (a.input.syskey) |raw| _ = platform.defaultProc(a.window.hwnd, raw.code, raw.wparam, raw.lparam);
                return false;
            }
            return legacyKeySwitch(a, ev);
        },
        .text_input => return dispatchText(a, ev),
        .mouse_dblclick => return mouseDoubleClick(a, ev),
        .mouse_button => {
            // Only the left button was ever handled; the others fall through
            // to DefWindowProc exactly as before.
            if (ev.button != .mouse_left) return false;
            return if (ev.pressed) mouseDown(a, ev) else mouseUp(a, ev);
        },
        .mouse_move => return mouseMove(a, ev),
        .wheel => {
            if (ev.axis == .horizontal) return wheelHorizontal(a, ev);
            return wheelVertical(a, ev);
        },
        .mouse_leave => return mouseLeave(a, ev),
        .window, .quit, .drag_drop_files => return false,
    }
}

/// WM_CHAR path: the confirm prompt's Y/N answer, the overlay input fields
/// (find / replace / go-to-line / command filter), then the editor buffer
/// (Tab inserts one indent unit; control characters never get this far).
fn dispatchText(a: *App, ev: input_mod.Event) bool {
    const hwnd = a.window.hwnd;
    const cp: u16 = @intCast(ev.utf32);
    if (a.overlay.kind == .confirm) {
        // The Ctrl+W keystroke itself echoes a control char (0x17)
        // as WM_CHAR right after the overlay opens — control chars
        // must not answer the question.
        if (cp < 0x20) return true;
        const ch = std.ascii.toUpper(@intCast(cp & 0xFF));
        if (ch == 'Y') {
            a.overlay.kind = .none;
            closeBuffer(a, hwnd);
        } else {
            a.overlay.kind = .none;
            a.overlay.pending_close = false;
            invalidate(a, hwnd);
        }
        return true;
    }
    if (a.overlay.kind != .none) {
        // Overlay input: the replace overlay's second field edits
        // the replacement text instead of the find pattern.
        const into_replace = a.overlay.kind == .replace and a.overlay.field == 1;
        if (cp >= 0x20 and cp != 0x7F) {
            var buf: [4]u8 = undefined;
            if (wmCharToUtf8(a, cp, &buf)) |s| {
                if (into_replace and a.overlay.replace_len + s.len < a.overlay.replace_text.len) {
                    @memcpy(a.overlay.replace_text[a.overlay.replace_len..][0..s.len], s);
                    a.overlay.replace_len += s.len;
                } else if (!into_replace and a.overlay.len + s.len < a.overlay.text.len) {
                    @memcpy(a.overlay.text[a.overlay.len..][0..s.len], s);
                    a.overlay.len += s.len;
                    a.overlay.select = 0;
                }
                invalidate(a, hwnd);
            }
        }
        return true;
    }
    // Tab inserts one indent unit (Tab used to be swallowed —
    // Ctrl+Tab switched buffers, plain Tab did nothing at all).
    if (cp == 0x09) {
        a.workspace.editor.insertText(a.tab_size_spaces()) catch {};
        afterEdit(a, hwnd);
        return true;
    }
    // Ignore control chars except backspace/tab/newline (handled in WM_KEYDOWN
    // for backspace; here we allow tab and printable chars).
    if (cp >= 0x20 and cp != 0x7F) {
        var buf: [4]u8 = undefined;
        if (wmCharToUtf8(a, cp, &buf)) |s| {
            // focus: auto-close brackets/quotes + surround selection
            if (handleAutoClose(a, hwnd, s)) {
                afterEdit(a, hwnd);
                return true;
            }
            a.workspace.editor.insertText(s) catch |e| {
                std.debug.print("insertText failed: {}\n", .{e});
            };
            afterEdit(a, hwnd);
        }
    }
    return true;
}

/// Keyboard handling while an overlay is open: it takes the keys before the
/// editor keymap (focus: the active widget sees the event first).
fn overlayKey(a: *App, ev: input_mod.Event) bool {
    const hwnd = a.window.hwnd;
    const vk = ev.vk;
    var cmd_count: usize = 0;
    var cmd_list: [16]commands.Command = undefined;
    if (a.overlay.kind == .commands) cmd_count = filteredCommands(a, &cmd_list);
    var file_count: usize = 0;
    var file_list: [128][]const u8 = undefined;
    if (a.overlay.kind == .files) file_count = filteredFiles(a, &file_list);
    const list_count = @max(cmd_count, file_count);
    switch (vk) {
        w.VK_ESCAPE => closeOverlay(
            a,
        ),
        w.VK_RETURN => overlayCommit(a, hwnd),
        w.VK_BACK => overlayBackspace(
            a,
        ),
        w.VK_TAB => {
            if (a.overlay.kind == .replace) a.overlay.field ^= 1;
        },
        w.VK_PRIOR, w.VK_NEXT => {},
        w.VK_UP => {
            if (a.overlay.select > 0) a.overlay.select -= 1;
        },
        w.VK_DOWN => {
            if (a.overlay.select + 1 < list_count) a.overlay.select += 1;
        },
        'A' => {
            // Alt+A in the replace overlay = replace all
            if (a.overlay.kind == .replace and ev.mods.alt) {
                commitFindText(
                    a,
                );
                replaceAll(
                    a,
                );
                closeOverlay(
                    a,
                );
                afterEdit(a, hwnd);
            }
        },
        'V' => {
            // Paste into the active overlay input field. Without
            // this the key fell through to the (masked) buffer
            // paste below and did nothing at all.
            if (ev.mods.ctrl) overlayPaste(a);
        },
        else => {},
    }
    invalidate(a, hwnd);
    return true;
}

/// The legacy fall-through switch: what focus's keymap leaves unbound. Keys the
/// keymap consumed never reach here (focus main.jai: the common action table is
/// consulted only after the active widget returned "not handled").
fn legacyKeySwitch(a: *App, ev: input_mod.Event) bool {
    const hwnd = a.window.hwnd;
    const vk = ev.vk;
    const shift = ev.mods.shift;
    const ctrl = ev.mods.ctrl;
    const alt = ev.mods.alt;
    var handled = true;
    switch (vk) {
        w.VK_HOME => a.workspace.editor.moveHome(shift),
        w.VK_END => a.workspace.editor.moveEnd(shift),
        w.VK_BACK => {
            if (ctrl) {
                a.workspace.editor.deleteToLineStart(a.workspace.buffer) catch {};
            } else if (a.workspace.editor.cursorCount() > 1) {
                a.workspace.editor.backspaceMulti() catch {};
            } else {
                a.workspace.editor.backspace() catch {};
            }
        },
        w.VK_DELETE => {
            if (ctrl) {
                a.workspace.editor.deleteToLineEnd(a.workspace.buffer) catch {};
            } else if (a.workspace.editor.cursorCount() > 1) {
                a.workspace.editor.deleteForwardMulti() catch {};
            } else {
                a.workspace.editor.deleteForward() catch {};
            }
        },
        w.VK_RETURN => {
            if (ctrl) {
                a.workspace.editor.newLineBelow(a.workspace.buffer) catch {};
            } else {
                a.workspace.editor.insertNewlineAutoIndent(a.workspace.buffer) catch {};
            }
        },
        'A' => {
            if (ctrl) a.workspace.editor.selectAll() else handled = false;
        },
        'C' => {
            // Copy mutates nothing: leave handled=false so the
            // shared afterEdit (ensureCursorVisible) never runs —
            // otherwise a copy on a half-visible last line snaps
            // the viewport down to reveal it fully. Cut keeps
            // afterEdit: it is a real edit.
            if (ctrl) doCopy(
                a,
            );
            handled = false;
        },
        'D' => {
            if (ctrl and shift) {
                a.workspace.editor.duplicateLinesBelow(a.workspace.buffer) catch {};
            } else if (ctrl) {
                a.workspace.editor.selectWordOrAddCursor(a.workspace.buffer) catch {};
            } else handled = false;
        },
        'J' => {
            if (ctrl) a.workspace.editor.joinLines(a.workspace.buffer) catch {} else handled = false;
        },
        'L' => {
            if (ctrl) a.workspace.editor.selectLine(a.workspace.buffer) else handled = false;
        },
        'U' => {
            if (ctrl) a.workspace.editor.changeCaseCycle(a.workspace.buffer) catch {} else handled = false;
        },
        0xDD => { // Ctrl-] indent
            if (ctrl) a.workspace.editor.indentLines(a.workspace.buffer) catch {} else handled = false;
        },
        0xDB => { // Ctrl-[ unindent
            if (ctrl) a.workspace.editor.unindentLines(a.workspace.buffer) catch {} else handled = false;
        },
        0xBF => { // Ctrl-/ toggle comment
            if (ctrl) a.workspace.editor.toggleComment(a.workspace.buffer) catch {} else handled = false;
        },
        'X' => {
            if (ctrl) doCut(a, hwnd) else handled = false;
        },
        'V' => {
            if (ctrl) doPaste(a, hwnd) else handled = false;
        },
        'S' => {
            if (ctrl) saveFile(
                a,
            ) catch {} else handled = false;
        },
        'G' => {
            if (ctrl) openOverlay(a, .go_to_line) else handled = false;
        },
        'F' => {
            if (ctrl and shift) {
                openSearchPalette(
                    a,
                );
            } else if (ctrl) {
                openOverlay(a, .find);
            } else handled = false;
        },
        'P' => {
            if (ctrl and alt) {
                openProjectPalette(
                    a,
                );
            } else if (ctrl) {
                refreshFileList(
                    a,
                ) catch {};
                a.palette.file_list = a.search.file_list;
                a.palette.open(.files);
            } else handled = false;
        },
        'W' => {
            if (ctrl and shift) {
                closeActivePane(
                    a,
                );
                afterEdit(a, hwnd);
            } else if (ctrl) {
                if (a.workspace.editor.dirty) {
                    a.overlay.pending_close = true;
                    openOverlay(a, .confirm);
                } else {
                    closeBuffer(a, hwnd);
                }
            } else handled = false;
        },
        w.VK_PRIOR => {
            if (ctrl) {
                activateBuffer(a, (a.workspace.active + a.workspace.buffers.items.len - 1) % a.workspace.buffers.items.len);
                afterEdit(a, hwnd);
            } else {
                // focus: PageUp moves the cursor up a page while the
                // viewport glides after it (same relative row), so the
                // cursor-chasing tween scrolls instead of yanking back.
                const rows = visibleRows(
                    a,
                );
                const lc0 = a.workspace.buffer.byteToLineCol(a.workspace.editor.cursor);
                const nl = lc0.line -| rows;
                a.workspace.editor.cursor = a.workspace.buffer.lineColToByte(nl, lc0.col);
                if (!shift) a.workspace.editor.anchor = a.workspace.editor.cursor;
                scrollToLineTarget(a, a.workspace.editor.viewport.scroll_line -| rows);
                invalidate(a, hwnd);
            }
        },
        w.VK_NEXT => {
            if (ctrl) {
                activateBuffer(a, (a.workspace.active + 1) % a.workspace.buffers.items.len);
                afterEdit(a, hwnd);
            } else {
                // focus: PageDown moves the cursor down a page while
                // the viewport glides after it (same relative row).
                const rows = visibleRows(
                    a,
                );
                const lc0 = a.workspace.buffer.byteToLineCol(a.workspace.editor.cursor);
                const nl = @min(lc0.line + rows, a.workspace.buffer.lineCount() - 1);
                a.workspace.editor.cursor = a.workspace.buffer.lineColToByte(nl, lc0.col);
                if (!shift) a.workspace.editor.anchor = a.workspace.editor.cursor;
                scrollToLineTarget(a, a.workspace.editor.viewport.scroll_line + rows);
                invalidate(a, hwnd);
            }
        },
        w.VK_TAB => {
            if (ctrl) {
                activateBuffer(a, (a.workspace.active + 1) % a.workspace.buffers.items.len);
                afterEdit(a, hwnd);
            } else handled = false;
        },
        w.VK_F3 => {
            findNextMatch(
                a,
            );
        },
        w.VK_ESCAPE => {
            if (a.workspace.editor.cursorCount() > 1) {
                a.workspace.editor.clearExtraCursors();
                invalidate(a, hwnd);
            }
        },
        w.VK_LEFT => {
            if (ctrl and alt and shift) {
                activatePane(a, a.layout.active_pane -| 1);
            } else if (ctrl and alt) {
                splitPane(a, false);
            } else a.workspace.editor.moveLeft(shift);
        },
        w.VK_RIGHT => {
            if (ctrl and alt and shift) {
                activatePane(a, @min(a.layout.active_pane + 1, paneCount(
                    a,
                ) - 1));
            } else if (ctrl and alt) {
                splitPane(a, false);
            } else a.workspace.editor.moveRight(shift);
        },
        w.VK_UP => {
            if (ctrl and alt and shift) {
                activatePane(a, a.layout.active_pane -| 2);
            } else if (ctrl and alt) {
                splitPane(a, true);
            } else if (ctrl and shift) {
                a.workspace.editor.createCursorRelative(a.workspace.buffer, true);
            } else a.workspace.editor.moveUp(shift);
        },
        w.VK_DOWN => {
            if (ctrl and alt and shift) {
                activatePane(a, @min(a.layout.active_pane + 2, paneCount(
                    a,
                ) - 1));
            } else if (ctrl and alt) {
                splitPane(a, true);
            } else if (ctrl and shift) {
                a.workspace.editor.createCursorRelative(a.workspace.buffer, false);
            } else a.workspace.editor.moveDown(shift);
        },
        w.VK_F5 => runBuild(a, hwnd),
        // NOTE: there used to be a VK_F8 branch here toggling the build
        // panel. It was dead code: keymap.zig maps F8 to
        // go_to_next_build_error and consumes the key first, so this
        // branch was unreachable (proved by tools/_f8_probe.ps1: pressing
        // F8 never hides the panel). focus's default config binds
        // Ctrl-B = toggle_build_panel, F8 = next error, Shift-F8 = prev,
        // which is what the keymap already implements - so the branch is
        // deleted rather than kept as a second, contradictory binding.
        w.VK_F4 => gotoBuildError(a, hwnd, !shift),
        'Z' => {
            if (ctrl) a.workspace.editor.undo() catch {} else handled = false;
        },
        'Y' => {
            if (ctrl) a.workspace.editor.redo() catch {} else handled = false;
        },
        else => handled = false,
    }
    if (handled) afterEdit(a, hwnd);
    return handled;
}

/// WM_SYSKEYDOWN fall-through (Alt+X palette, Alt+D duplicate lines, Alt+I
/// cursors, Alt+Z wrap, Alt+Up/Down move lines). Returns false when the key
/// still belongs to DefWindowProc.
fn systemKeyFallback(a: *App, ev: input_mod.Event) bool {
    const hwnd = a.window.hwnd;
    const vk = ev.vk;
    if (ev.mods.alt and a.overlay.kind == .none) {
        switch (vk) {
            'X' => {
                a.palette.open(.commands);
                return true;
            },
            'D' => {
                a.workspace.editor.duplicateLinesBelow(a.workspace.buffer) catch {};
                afterEdit(a, hwnd);
                return true;
            },
            'I' => {
                if (ev.mods.shift) {
                    a.workspace.editor.addCursorsToLineEnds(a.workspace.buffer);
                    invalidate(a, hwnd);
                    return true;
                }
            },
            'Z' => {
                a.layout.line_wrap = !a.layout.line_wrap;
                a.painter.strip_salt +%= 0x9E3779B97F4A7C15; // wrap layout changed: new strip keys
                clampScroll(
                    a,
                );
                invalidate(a, hwnd);
                return true;
            },
            w.VK_UP => {
                a.workspace.editor.moveLines(a.workspace.buffer, true) catch {};
                afterEdit(a, hwnd);
                return true;
            },
            w.VK_DOWN => {
                a.workspace.editor.moveLines(a.workspace.buffer, false) catch {};
                afterEdit(a, hwnd);
                return true;
            },
            else => {},
        }
    }
    return false;
}

/// WM_LBUTTONDBLCLK: select the word under the pointer.
fn mouseDoubleClick(a: *App, ev: input_mod.Event) bool {
    const hwnd = a.window.hwnd;
    a.window.last_input_tick = platform.nowTicks();
    const x = ev.x;
    const y = ev.y;
    const ht = hitTest(a, x, y);
    const pos = a.workspace.buffer.lineColToByte(ht.line, ht.col);
    // expand to the [A-Za-z0-9_]* run around the click
    const isWord = struct {
        fn f(ch: u8) bool {
            return std.ascii.isAlphanumeric(ch) or ch == '_';
        }
    }.f;
    var s = pos;
    while (s > 0 and isWord(a.workspace.buffer.prevCharSlice(s))) s = a.workspace.buffer.prevChar(s);
    var e = pos;
    while (e < a.workspace.buffer.len and isWord(a.workspace.buffer.atByte(e))) e = a.workspace.buffer.nextChar(e);
    if (e > s) {
        a.workspace.editor.clearExtraCursors();
        a.workspace.editor.anchor = s;
        a.workspace.editor.cursor = e;
        invalidate(a, hwnd);
    }
    return true;
}

/// WM_LBUTTONDOWN: activate the clicked pane, grab the scrollbar thumb or
/// start a text selection drag.
fn mouseDown(a: *App, ev: input_mod.Event) bool {
    const hwnd = a.window.hwnd;
    a.window.last_input_tick = platform.nowTicks();
    const x = ev.x;
    const y = ev.y;
    // activate the pane that was clicked
    const pr = paneRect(a, paneAt(a, @as(f32, @floatFromInt(x)), @as(f32, @floatFromInt(y))));
    _ = pr;
    const clicked = paneAt(a, @as(f32, @floatFromInt(x)), @as(f32, @floatFromInt(y)));
    if (clicked != a.layout.active_pane) {
        activatePane(a, clicked);
        updateTitle(a, hwnd);
    }
    if (inScrollbar(a, x, y)) {
        a.viewport.sb_dragging = true;
        _ = platform.setCapture(hwnd);
        // focus: grab the thumb where it was clicked; clicking the
        // track outside the thumb jumps (thumb centered at cursor).
        // Both fy2 and sc2.ty are ABSOLUTE client-space y.
        const fr = paneRect(a, a.layout.active_pane);
        const fy2 = @as(f32, @floatFromInt(y));
        const content_h2 = @as(f32, @floatFromInt(a.workspace.buffer.lineCount())) * lineHeight(
            a,
        );
        if (content_h2 > fr.h and fr.h > 0) {
            const sc2 = sbThumbGeom(a, fr.y, fr.h, a.workspace.editor.viewport.scroll_px);
            if (fy2 >= sc2.ty and fy2 <= sc2.ty + sc2.th) {
                a.viewport.sb_grab_off = fy2 - sc2.ty;
            } else {
                a.viewport.sb_grab_off = 0;
            }
        } else {
            a.viewport.sb_grab_off = 0;
        }
        scrollFromTrackY(a, y);
        invalidate(a, hwnd);
        return true;
    }
    a.window.mouse_dragging = true;
    _ = platform.setCapture(hwnd);
    const ht = hitTest(a, x, y);
    a.workspace.editor.clearExtraCursors();
    a.workspace.editor.cursor = a.workspace.buffer.lineColToByte(ht.line, ht.col);
    a.workspace.editor.anchor = a.workspace.editor.cursor;
    invalidate(a, hwnd);
    return true;
}

/// WM_LBUTTONUP: end the drag and release the capture.
fn mouseUp(a: *App, _: input_mod.Event) bool {
    const hwnd = a.window.hwnd;
    a.window.mouse_dragging = false;
    a.viewport.sb_dragging = false;
    _ = platform.releaseCapture();
    invalidate(a, hwnd);
    return true;
}

/// WM_MOUSEMOVE: arm the leave tracking, drag the scrollbar or the selection,
/// and drive the scrollbar hover/fade repaint.
fn mouseMove(a: *App, ev: input_mod.Event) bool {
    const hwnd = a.window.hwnd;
    if (!a.window.tracking_mouse) {
        var tme = w.TRACKMOUSEEVENT{
            .cbSize = @sizeOf(w.TRACKMOUSEEVENT),
            .dwFlags = w.TME_LEAVE,
            .hwndTrack = hwnd,
            .dwHoverTime = 0,
        };
        if (platform.trackMouseEvent(&tme) != 0) a.window.tracking_mouse = true;
    }
    if (a.viewport.sb_dragging) {
        const sy = ev.y;
        scrollFromTrackY(a, sy);
        invalidateScroll(a, hwnd);
        return true;
    }
    {
        // scrollbar hover (focus scrollbar_hover thumb color)
        const mx = ev.x;
        const my = ev.y;
        const hot = inScrollbar(a, mx, my);
        if (hot != a.viewport.sb_hot) {
            a.viewport.sb_hot = hot;
            invalidate(a, hwnd);
        }
        // focus's fade-in is driven by its continuous frame loop; in
        // this event-driven loop the mouse move itself must request
        // the repaint while the proximity opacity is changing.
        const pt = sbProximityT(
            a,
        );
        if (@abs(pt - a.viewport.sb_prox_prev) > 0.01) {
            a.viewport.sb_prox_prev = pt;
            invalidate(a, hwnd);
        }
    }
    if (a.window.mouse_dragging) {
        a.window.last_input_tick = platform.nowTicks();
        const x = ev.x;
        const y = ev.y;
        const ht = hitTest(a, x, y);
        a.workspace.editor.cursor = a.workspace.buffer.lineColToByte(ht.line, ht.col);
        ensureCursorVisible(
            a,
        );
        clampScroll(
            a,
        );
        invalidate(a, hwnd);
    }
    return true;
}

/// WM_MOUSEWHEEL: the wheel acts on the pane under the cursor (screen coords in
/// the message); a whole notch starts the tween, finer deltas snap directly.
fn wheelVertical(a: *App, ev: input_mod.Event) bool {
    const hwnd = a.window.hwnd;
    // Wheel delta is a SIGNED i16 in the high word; negative (scroll
    // down) must not go through @intCast to i16 (overflow panic).
    const delta = ev.wheel_delta;
    if (ev.mods.shift) {
        // Shift+wheel = horizontal scroll
        a.workspace.editor.viewport.scroll_x -= @as(f32, @floatFromInt(delta)) * 0.5 * a.renderer.dpi_scale;
        if (a.workspace.editor.viewport.scroll_x < 0) a.workspace.editor.viewport.scroll_x = 0;
        invalidate(a, hwnd);
        return true;
    }
    // focus: scroll_y.target -= wheel delta, 1:1 wheel units to px
    // (WHEEL_SENSITIVITY = 1.0, not DPI-scaled). A plain notch is a
    // multiple of WHEEL_DELTA (120) and starts the 0.1s tween;
    // high-resolution wheels send small deltas in rapid succession
    // and snap directly (mouse.smooth_scroll check in draw.jai).
    const delta_px: f32 = @floatFromInt(delta);
    // focus: the wheel acts on the pane UNDER THE CURSOR. The
    // viewport is global (active-pane scoped), so target the hovered
    // pane by activating it — without this, wheeling a newly split
    // pane silently scrolls the active one and the hovered pane
    // looks frozen until the next click.
    {
        var pt = w.POINT{ .x = ev.screen_x, .y = ev.screen_y };
        _ = platform.screenToClient(hwnd, &pt);
        const hovered = paneAt(a, @floatFromInt(pt.x), @floatFromInt(pt.y));
        if (hovered != a.layout.active_pane) {
            activatePane(a, hovered);
            invalidate(a, hwnd); // full repaint: both panes' slots changed
        }
    }
    if (@mod(delta, 120) == 0) {
        startScrollTween(a, a.workspace.editor.viewport.scroll_px_target - delta_px);
    } else {
        a.workspace.editor.viewport.scroll_px_target = @min(@max(a.workspace.editor.viewport.scroll_px_target - delta_px, 0.0), maxScrollPx(
            a,
        ));
        a.workspace.editor.viewport.scroll_px = a.workspace.editor.viewport.scroll_px_target;
        a.workspace.editor.viewport.scroll_anim_active = false;
        a.workspace.editor.viewport.scroll_line = @intFromFloat(@max(0.0, @floor(a.workspace.editor.viewport.scroll_px / lineHeight(
            a,
        ))));
        noteScrollActivity(
            a,
        );
    }
    invalidateScroll(a, hwnd);
    return true;
}

/// WM_MOUSEHWHEEL (tilt wheel): horizontal scroll.
fn wheelHorizontal(a: *App, ev: input_mod.Event) bool {
    const hwnd = a.window.hwnd;
    const delta_h = ev.wheel_delta;
    a.workspace.editor.viewport.scroll_x += @as(f32, @floatFromInt(delta_h)) * 1.5 * a.renderer.dpi_scale;
    if (a.workspace.editor.viewport.scroll_x < 0) a.workspace.editor.viewport.scroll_x = 0;
    invalidate(a, hwnd);
    return true;
}

/// WM_MOUSELEAVE: clear the scrollbar hover state.
fn mouseLeave(a: *App, _: input_mod.Event) bool {
    const hwnd = a.window.hwnd;
    a.window.tracking_mouse = false;
    if (a.viewport.sb_hot) {
        a.viewport.sb_hot = false;
        invalidate(a, hwnd);
    }
    return true;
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
}
test "scroll frames match a clean repaint at fractional positions in both directions" {
    const alloc = std.testing.allocator;
    var app_local: App = .{};
    app_local.allocator = alloc;
    const a: *App = &app_local;
    defer {
        app_local.workspace.buffer = undefined;
        app_local.workspace.editor = undefined;
    }
    var buffer = try Buffer.init(alloc, ("const value = 123; // scrolling text and highlights\n\n" ** 40));
    defer buffer.deinit();
    var editor = Editor.init(alloc, &buffer);
    defer editor.deinit();
    app_local.workspace.buffer = &buffer;
    app_local.workspace.editor = &editor;
    // Keep selection and scrollbar visible without depending on blink time.
    editor.anchor = 0;
    editor.cursor = 80;
    app_local.viewport.sb_dragging = true;
    defer app_local.viewport.sb_dragging = false;
    app_local.window.client_w = 480;
    app_local.window.client_h = 320;
    const dc = platform.getDC(null);
    defer platform.releaseDC(null, dc);
    try std.testing.expect(ensureBackBuffer(a, dc, app_local.window.client_w, app_local.window.client_h));
    defer destroyBackBuffer(
        a,
    );
    try app_local.renderer.startup();
    app_local.renderer.tryUpgradeToD2d();
    defer app_local.renderer.shutdown();
    try app_local.renderer.beginBackFrame();
    try app_local.renderer.createMeasureContext(dc);
    try app_local.renderer.makeResources(std.unicode.utf8ToUtf16LeStringLiteral("Consolas"), app_local.theme);
    app_local.viewport.char_advance = app_local.renderer.measureText("0");
    const r = paneRect(a, 0);
    app_local.layout.draw_x0 = r.x;
    app_local.layout.draw_y0 = r.y;
    app_local.layout.draw_w = r.w;
    app_local.layout.draw_h = r.h;

    const Snapshot = struct {
        fn read(ma: std.mem.Allocator, app: *App) ![]u32 {
            app.renderer.flushGraphics();
            platform.gdiFlush();
            return app.renderer.readbackPixels(ma);
        }
        fn full(app: *App) !void {
            try app.renderer.beginBackFrame();
            app.renderer.beginFrame();
            app.renderer.clear(app.theme.background);
            app.renderer.fillRect(0, 0, @floatFromInt(app.window.client_w), titleBarH(), app.renderer.overlay_bg_brush);
            app.renderer.fillRect(
                0,
                @as(f32, @floatFromInt(app.window.client_h)) - statusBarHeight(app),
                @floatFromInt(app.window.client_w),
                statusBarHeight(app),
                app.renderer.overlay_bg_brush,
            );
            app.workspace.editor.viewport.scroll_yoff = activePaneYOff(app);
            drawPaneBody(app, true);
            app.painter.last_painted_px = app.workspace.editor.viewport.scroll_px;
        }
    };

    const positions = [_]f32{ 0.4, 0.8, 1.2, 8.7, 20.3, 41.8, 60.2, 40.6, 19.1, 2.7, 0.0 };
    var panes = [_]Pane{
        .{ .editor_idx = 0, .scroll_line = 0, .scroll_x = 0 },
        .{ .editor_idx = 1, .scroll_line = 0, .scroll_x = 0 },
    };
    defer {
        app_local.layout.panes = .empty;
        app_local.layout.active_pane = 0;
        app_local.layout.two_vertical = false;
        app_local.layout.line_wrap = false;
    }
    // Single pane, both horizontal/vertical split sides, and wrapped text.
    for (0..12) |scenario| {
        const layout = scenario % 6;
        const size_delta: i32 = @intCast(scenario / 6);
        app_local.window.client_w = 480 + size_delta;
        app_local.window.client_h = 320 + size_delta;
        if (app_local.window.client_w != app_local.renderer.backSize().w or app_local.window.client_h != app_local.renderer.backSize().h) {
            if (app_local.renderer.graphics) |graphics| _ = render.gdip.GdipDeleteGraphics(graphics);
            app_local.renderer.graphics = null;
            try std.testing.expect(ensureBackBuffer(a, dc, app_local.window.client_w, app_local.window.client_h));
        }
        app_local.layout.panes.items = if (layout > 0 and layout < 5) &panes else &.{};
        app_local.layout.active_pane = if (layout == 2 or layout == 4) 1 else 0;
        app_local.layout.two_vertical = layout == 3 or layout == 4;
        app_local.layout.line_wrap = layout == 5;
        const area = paneRect(a, app_local.layout.active_pane);
        app_local.layout.draw_x0 = area.x;
        app_local.layout.draw_y0 = area.y;
        app_local.layout.draw_w = area.w;
        app_local.layout.draw_h = area.h;
        app_local.workspace.editor.viewport.scroll_px = 0;
        app_local.workspace.editor.viewport.scroll_line = 0;
        // Warm number/text strips so cache-miss rasterization differences
        // do not obscure framebuffer history or alpha accumulation bugs.
        for (0..8) |_| try Snapshot.full(a);
        for (positions, 0..) |px, frame| {
            app_local.workspace.editor.viewport.scroll_px = 0;
            app_local.workspace.editor.viewport.scroll_line = 0;
            try Snapshot.full(a);
            // Replay a continuous sequence without clearing between frames.
            app_local.viewport.sb_dragging = true;
            for (positions[0 .. frame + 1]) |step_px| {
                app_local.workspace.editor.viewport.scroll_px = step_px;
                app_local.workspace.editor.viewport.scroll_line = @intFromFloat(@floor(step_px / lineHeight(
                    a,
                )));
                if (!scrollStepPaint(
                    a,
                )) try Snapshot.full(a);
            }
            // Repeated overdraw and the final fade-to-zero frame must both
            // restore the text/highlights below the translucent scrollbar.
            app_local.viewport.sb_dragging = frame % 2 == 0;
            for (0..3) |_| {
                if (!scrollbarOnlyPaint(
                    a,
                )) try Snapshot.full(a);
            }
            const actual = try Snapshot.read(alloc, a);
            defer alloc.free(actual);
            try Snapshot.full(a);
            const expected = try Snapshot.read(alloc, a);
            defer alloc.free(expected);
            var differences: usize = 0;
            for (actual, expected) |pa, pe| {
                if (pa != pe) differences += 1;
            }
            if (differences > 0) {
                // Report the region: a whole-frame spread points at paint state,
                // a single band at the incremental path's geometry.
                const bw3: usize = @intCast(app_local.renderer.backSize().w);
                var minx: usize = 1 << 30;
                var miny: usize = 1 << 30;
                var maxx: usize = 0;
                var maxy: usize = 0;
                for (actual, 0..) |pa, idx3| {
                    if (pa == expected[idx3]) continue;
                    const xx = idx3 % bw3;
                    const yy = idx3 / bw3;
                    if (xx < minx) minx = xx;
                    if (xx > maxx) maxx = xx;
                    if (yy < miny) miny = yy;
                    if (yy > maxy) maxy = yy;
                }
                std.debug.print("scenario={d}, scroll px={d:.1}: {d} px differ, bbox x[{d}..{d}] y[{d}..{d}]\n", .{ scenario, px, differences, minx, maxx, miny, maxy });
            }
            try std.testing.expectEqual(@as(usize, 0), differences);
        }
    }
}

test "tween shift frames (whole-pixel BitBlt fast path) match a clean repaint" {
    // The scroll fast path shifts the back buffer and redraws only the
    // exposed band + scrollbar column; its output must be pixel-identical
    // to a full recompose at the same position.
    const alloc = std.testing.allocator;
    var app_local: App = .{};
    app_local.allocator = alloc;
    const a: *App = &app_local;
    defer {
        app_local.workspace.buffer = undefined;
        app_local.workspace.editor = undefined;
    }
    var buffer = try Buffer.init(alloc, ("const value = 123; // scrolling text and highlights\n\n" ** 60));
    defer buffer.deinit();
    var editor = Editor.init(alloc, &buffer);
    defer editor.deinit();
    app_local.workspace.buffer = &buffer;
    app_local.workspace.editor = &editor;
    editor.anchor = 0;
    editor.cursor = 80;
    app_local.viewport.sb_dragging = true; // scrollbar visible deterministically
    app_local.window.show_line_numbers = false; // ISOLATE: gutter digits off
    defer app_local.viewport.sb_dragging = false;
    app_local.window.client_w = 480;
    app_local.window.client_h = 320;
    const dc = platform.getDC(null);
    defer platform.releaseDC(null, dc);
    try std.testing.expect(ensureBackBuffer(a, dc, app_local.window.client_w, app_local.window.client_h));
    defer destroyBackBuffer(a);
    try app_local.renderer.startup();
    app_local.renderer.tryUpgradeToD2d();
    defer app_local.renderer.shutdown();
    try app_local.renderer.beginBackFrame();
    try app_local.renderer.createMeasureContext(dc);
    try app_local.renderer.makeResources(std.unicode.utf8ToUtf16LeStringLiteral("Consolas"), app_local.theme);
    app_local.viewport.char_advance = app_local.renderer.measureText("0");
    const r = paneRect(a, 0);
    app_local.layout.draw_x0 = r.x;
    app_local.layout.draw_y0 = r.y;
    app_local.layout.draw_w = r.w;
    app_local.layout.draw_h = r.h;

    const Snapshot2 = struct {
        fn read(ma: std.mem.Allocator, app: *App) ![]u32 {
            app.renderer.flushGraphics();
            platform.gdiFlush();
            return app.renderer.readbackPixels(ma);
        }
        fn full(app: *App) !void {
            try app.renderer.beginBackFrame();
            app.renderer.beginFrame();
            app.renderer.clear(app.theme.background);
            app.renderer.fillRect(0, 0, @floatFromInt(app.window.client_w), titleBarH(), app.renderer.overlay_bg_brush);
            app.renderer.fillRect(
                0,
                @as(f32, @floatFromInt(app.window.client_h)) - statusBarHeight(app),
                @floatFromInt(app.window.client_w),
                statusBarHeight(app),
                app.renderer.overlay_bg_brush,
            );
            app.workspace.editor.viewport.scroll_yoff = activePaneYOff(app);
            drawPaneBody(app, true);
            app.painter.last_painted_px = app.workspace.editor.viewport.scroll_px;
        }
    };

    // Whole-pixel deltas in both directions, wrap on and off. Each frame:
    // paint a clean baseline at `prev`, then advance to `px` through the
    // shift fast path and compare against a clean render at `px`.
    const lh = lineHeight(a);
    const steps = [_]f32{ 3, 5, 11, 26, 41, 68, 95, 60, 33, 12, 4, 0 };
    for ([_]bool{ false, true }) |wrap_mode| {
        app_local.layout.line_wrap = wrap_mode;
        app_local.painter.strip_salt +%= 1; // wrap strips never share keys
        var prev: f32 = 0;
        for (steps) |px| {
            const from = @as(i64, @intFromFloat(prev));
            const to = @as(i64, @intFromFloat(@round(px * lh * 0.25)));
            const target: f32 = @floatFromInt(to);
            app_local.window.last_input_tick = platform.nowTicks(); // caret deterministically on
            // baseline frame at `from`
            app_local.workspace.editor.viewport.scroll_px = @floatFromInt(from);
            app_local.workspace.editor.viewport.scroll_line = @intFromFloat(@floor(app_local.workspace.editor.viewport.scroll_px / lh));
            app_local.workspace.editor.viewport.scroll_yoff = 0;
            try Snapshot2.full(a);
            // tween frame at `target` through the fast path
            app_local.painter.scroll_frame_clean = true;
            app_local.workspace.editor.viewport.scroll_px = target;
            app_local.workspace.editor.viewport.scroll_line = @intFromFloat(@floor(target / lh));
            app_local.workspace.editor.viewport.scroll_yoff = activePaneYOff(a);
            const took_fast = scrollStepPaint(a);
            const actual = try Snapshot2.read(alloc, a);
            defer alloc.free(actual);
            try Snapshot2.full(a);
            const expected = try Snapshot2.read(alloc, a);
            defer alloc.free(expected);
            var differences: usize = 0;
            var minx: usize = 1 << 30;
            var miny: usize = 1 << 30;
            var maxx: usize = 0;
            var maxy: usize = 0;
            const bw2: usize = @intCast(app_local.renderer.backSize().w);
            for (actual, 0..) |pa, idx| {
                if (pa != expected[idx]) {
                    differences += 1;
                    const dx = idx % bw2;
                    const dy = idx / bw2;
                    if (dx < minx) minx = dx;
                    if (dx > maxx) maxx = dx;
                    if (dy < miny) miny = dy;
                    if (dy > maxy) maxy = dy;
                }
            }
            if (differences > 0) {
                std.debug.print("wrap={} from={d} to={d} fast={}: {d} px differ bbox x[{d}..{d}] y[{d}..{d}]\n", .{ wrap_mode, from, to, took_fast, differences, minx, maxx, miny, maxy });
                var shown: usize = 0;
                for (actual, 0..) |pa, idx| {
                    if (pa != expected[idx] and shown < 6) {
                        shown += 1;
                        std.debug.print("  ({d},{d}): got {x:0>6} want {x:0>6}\n", .{ idx % bw2, idx / bw2, pa, expected[idx] });
                    }
                }
            }
            try std.testing.expectEqual(@as(usize, 0), differences);
            prev = target;
        }
    }
}

test "d2d font fallback maps CJK/emoji to real glyphs and paints them" {
    // The c9 migration listed "DWrite solves font fallback (CJK/emoji)" as
    // a goal, but the original port built the text format on the embedded-
    // font-only collection with no fallback chain — Chinese rendered as
    // tofu, exactly like GDI+. This locks the chain (probe) and the draw
    // path (real ink) in place.
    const alloc = std.testing.allocator;
    const th = theme.Theme{};
    var r: render.Renderer = .{};
    try r.startup();
    r.tryUpgradeToD2d();
    defer r.shutdown();
    // D2D-specific chain; skips when the backend is pinned to gdip.
    if (r.backend != .d2d) return error.SkipZigTest;
    const dc = platform.getDC(null);
    defer platform.releaseDC(null, dc);
    try std.testing.expect(r.resizeBackBuffer(dc, 320, 64));
    defer r.destroyBackBuffer();
    try r.beginBackFrame();
    try r.createMeasureContext(dc);
    var font_name: [64:0]u16 = @splat(0);
    const fn_len = try std.unicode.utf8ToUtf16Le(font_name[0..], "Consolas");
    font_name[fn_len] = 0;
    try r.makeResources(@ptrCast(&font_name), th);

    // Fallback chain: CJK and emoji map to a system font that HAS the
    // glyph; Latin is covered by the embedded font and maps to nothing.
    try std.testing.expect(render.fallbackGlyphAvailable(0x4E2D)); // 中
    try std.testing.expect(render.fallbackGlyphAvailable(0x1F600)); // 😀
    try std.testing.expect(!render.fallbackGlyphAvailable('A'));

    // Draw path: a real 中 is a dense 4-stroke glyph (~200 ink px at 14pt);
    // a tofu box outline would be far thinner. Emoji must be visible at
    // all (outline present in the monochrome case).
    const draws = [_][]const u8{ "中", "\u{1F600}" };
    // 中 is a dense 4-stroke glyph (~106 ink px at 14pt/100% DPI); a hollow
    // tofu box outline would be ~50. 80 separates them with margin on both
    // sides.
    const floors = [_]usize{ 80, 20 };
    for (draws, floors) |text, floor| {
        r.beginFrame();
        r.clear(th.background);
        r.drawText(text, 4, 4, r.white_brush);
        const px = try r.readbackPixels(alloc);
        defer alloc.free(px);
        var ink: usize = 0;
        for (px) |p| {
            if ((p & 0x00FFFFFF) != (th.background & 0x00FFFFFF)) ink += 1;
        }
        if (ink <= floor) std.debug.print("draw {s}: ink={d} floor={d}\n", .{ text, ink, floor });
        try std.testing.expect(ink > floor);
    }

    // Measurement picks up fallback advances (full-width CJK ≈ 1em each,
    // well past half the line grid), so caret/column math stays honest.
    const cjk_w = r.measureText("中文测试");
    try std.testing.expect(cjk_w > 4.0 * r.line_height * 0.5);
}

test "d2d windowed swapchain present path works" {
    // The completion criterion for the D2D backend: presentation through a
    // flip-model swapchain (CopyResource canvas -> back buffer, then
    // Present), not the full-frame CPU readback. Needs a real window,
    // created but never shown.
    const alloc = std.testing.allocator;
    const th = theme.Theme{};
    const inst = platform.moduleHandle();
    var cls_buf: [64:0]u16 = @splat(0);
    const cl = try std.unicode.utf8ToUtf16Le(cls_buf[0..], "focusZ_present_test");
    cls_buf[cl] = 0;
    const wc = w.WNDCLASSW{
        .style = 0,
        .lpfnWndProc = w.DefWindowProcW,
        .hInstance = inst,
        .hCursor = null,
        .lpszClassName = @ptrCast(&cls_buf),
        .hbrBackground = null,
        .hIcon = null,
        .cbClsExtra = 0,
        .cbWndExtra = 0,
        .lpszMenuName = null,
    };
    _ = platform.registerClass(&wc);
    const hwnd = platform.createWindowEx(0, @ptrCast(&cls_buf), @ptrCast(&cls_buf), w.WS_OVERLAPPEDWINDOW, 0, 0, 340, 100, null, null, inst, null) orelse return error.Win32Failed;
    defer platform.destroyWindowRaw(hwnd);

    var r: render.Renderer = .{};
    try r.startup();
    r.tryUpgradeToD2d();
    defer r.shutdown();
    if (r.backend != .d2d) return error.SkipZigTest; // pinned to gdip
    r.attachHwnd(hwnd);
    const dc = platform.getDC(hwnd);
    defer platform.releaseDC(hwnd, dc);
    try std.testing.expect(r.resizeBackBuffer(dc, 320, 64));
    defer r.destroyBackBuffer();
    try std.testing.expect(r.swapchain != null); // windowed means swapchain
    try r.createMeasureContext(dc);
    var font_name: [64:0]u16 = @splat(0);
    const fl = try std.unicode.utf8ToUtf16Le(font_name[0..], "Consolas");
    font_name[fl] = 0;
    try r.makeResources(@ptrCast(&font_name), th);

    // Two full cycles through the real present path (flip rotates the back
    // buffer between them), then verify the canvas content survived.
    var frame: usize = 0;
    while (frame < 2) : (frame += 1) {
        try r.beginBackFrame();
        r.beginFrame();
        r.clear(th.background);
        r.drawText("swap", 4, 4, r.white_brush);
        try std.testing.expect(r.present(dc, 320, 64));
    }
    const px = try r.readbackPixels(alloc);
    defer alloc.free(px);
    var ink: usize = 0;
    for (px) |p| {
        if ((p & 0x00FFFFFF) != (th.background & 0x00FFFFFF)) ink += 1;
    }
    if (ink <= 100) std.debug.print("swapchain frame: ink={d}\n", .{ink});
    try std.testing.expect(ink > 100);
}

test "overlay and palette input fields accept clipboard paste" {
    // Ctrl+V used to fall into the empty else of both the in-window overlay
    // key router and the palette window's wndProc — paste was dead in every
    // popup (Ctrl+F/H/G, Alt+X, Ctrl+P, Ctrl+Shift+F). Lock the field-level
    // behavior in; this roundtrips through the REAL clipboard, so running
    // the tests briefly replaces clipboard content.
    const alloc = std.testing.allocator;
    const em = @import("editor_manager.zig");
    var app_local: App = .{};
    app_local.allocator = alloc;
    const a: *App = &app_local;
    defer {
        app_local.workspace.buffer = undefined;
        app_local.workspace.editor = undefined;
    }

    // copy -> read roundtrip (context-free read is what the popups use)
    em.clipboardCopy(a, "paste me");
    const back = em.clipboardReadText(null, alloc) orelse return error.ClipboardFailed;
    defer alloc.free(back);
    try std.testing.expectEqualStrings("paste me", back);

    // multi-line paste collapses CR/LF into spaces in single-line fields
    em.clipboardCopy(a, "foo\r\nbar");
    openOverlay(a, .find);
    overlayPaste(a);
    try std.testing.expectEqualStrings("foo bar", a.overlay.text[0..a.overlay.len]);

    // replace overlay: field 1 edits the replacement, field 0 the pattern
    openOverlay(a, .replace);
    a.overlay.field = 1;
    overlayPaste(a);
    try std.testing.expectEqualStrings("foo bar", a.overlay.replace_text[0..a.overlay.replace_len]);
    a.overlay.field = 0;
    overlayPaste(a);
    try std.testing.expectEqualStrings("foo bar", a.overlay.text[0..a.overlay.len]);

    // go-to-line takes digits
    em.clipboardCopy(a, "42");
    openOverlay(a, .go_to_line);
    overlayPaste(a);
    try std.testing.expectEqualStrings("42", a.overlay.text[0..a.overlay.len]);

    // the Y/N confirm prompt has no input field: paste is a no-op
    em.clipboardCopy(a, "Y");
    openOverlay(a, .confirm);
    overlayPaste(a);
    try std.testing.expectEqual(@as(usize, 0), a.overlay.len);

    // palette window input line (commands mode: no window/search, pure append)
    var p: palette.Palette = .{};
    p.app = a;
    p.mode = .commands;
    p.paste();
    try std.testing.expectEqualStrings("Y", p.text_buf[0..p.text_len]);
}

test "copy never scrolls the viewport (half-visible caret line)" {
    // User report: scrolled to the bottom with the last line half-visible,
    // Ctrl+C jumped the view down to reveal the line fully. Copy mutates
    // nothing and must never run the cursor-follow. Also locks in focus
    // semantics: no selection copies the WHOLE line — which used to be
    // unreachable (the keymap consumed Ctrl+C and did nothing without a
    // selection).
    const alloc = std.testing.allocator;
    const command_mod = @import("actions.zig");
    const em = @import("editor_manager.zig");
    var app_local: App = .{};
    app_local.allocator = alloc;
    const a: *App = &app_local;
    defer {
        app_local.workspace.buffer = undefined;
        app_local.workspace.editor = undefined;
    }
    var buffer = try Buffer.init(alloc, "hello\n" ** 100);
    defer buffer.deinit();
    var editor = Editor.init(alloc, &buffer);
    defer editor.deinit();
    app_local.workspace.buffer = &buffer;
    app_local.workspace.editor = &editor;
    app_local.window.client_w = 480;
    app_local.window.client_h = 320;
    app_local.renderer.line_height = 27.5;
    app_local.renderer.dpi_scale = 1.0;

    // Caret on the last text row; the viewport shows it as the partial
    // bottom row (rows = floor means the row after the last full one is
    // always cut mid-height). Line-aligned scroll, the state clampScroll
    // keeps — only the cursor-follow would move it.
    const caret_line = buffer.lineCount() - 2; // "hello" row; -1 is the empty trailing row
    editor.cursor = buffer.lineColToByte(caret_line, 0);
    editor.anchor = editor.cursor;
    const rows = visibleRows(a);
    const sl: usize = caret_line - rows + 1;
    a.workspace.editor.viewport.scroll_line = sl;
    clampScroll(a);
    const settled_px = a.workspace.editor.viewport.scroll_px;
    const settled_target = a.workspace.editor.viewport.scroll_px_target;
    try std.testing.expectEqual(sl, a.workspace.editor.viewport.scroll_line); // setup: clamp keeps it

    // no selection: whole-line copy, viewport must not move
    command_mod.execute(a, .copy);
    try std.testing.expectEqual(sl, a.workspace.editor.viewport.scroll_line);
    try std.testing.expectEqual(settled_px, a.workspace.editor.viewport.scroll_px);
    try std.testing.expectEqual(settled_target, a.workspace.editor.viewport.scroll_px_target);

    // selection ending on the partial caret row: selection copied,
    // viewport must not move
    editor.anchor = buffer.lineColToByte(caret_line - 1, 0);
    editor.cursor = buffer.lineColToByte(caret_line, 0);
    a.workspace.editor.viewport.scroll_line = sl;
    clampScroll(a);
    command_mod.execute(a, .copy);
    try std.testing.expectEqual(sl, a.workspace.editor.viewport.scroll_line);
    try std.testing.expectEqual(settled_px, a.workspace.editor.viewport.scroll_px);
    try std.testing.expectEqual(settled_target, a.workspace.editor.viewport.scroll_px_target);
    const sel = em.clipboardReadText(null, alloc) orelse return error.ClipboardFailed;
    defer alloc.free(sel);
    try std.testing.expect(std.mem.indexOf(u8, sel, "hello") != null);

    // no selection on a text line copies the whole line (focus semantics)
    editor.cursor = buffer.lineColToByte(caret_line, 0);
    editor.anchor = editor.cursor;
    command_mod.execute(a, .copy);
    const line = em.clipboardReadText(null, alloc) orelse return error.ClipboardFailed;
    defer alloc.free(line);
    try std.testing.expect(std.mem.indexOf(u8, line, "hello") != null);
}

test "arrow-key cursor follow starts a tween that survives afterEdit" {
    const alloc = std.testing.allocator;
    var app_local: App = .{};
    app_local.allocator = alloc;
    const a: *App = &app_local;
    defer {
        app_local.workspace.buffer = undefined;
        app_local.workspace.editor = undefined;
    }
    // Regression: afterEdit ran ensureCursorVisible(a, ) then clampScroll(a, );
    // clampScroll -> syncScrollPx(a, ) cancelled the cursor-chasing tween and
    // snapped px back to the stale app_local.workspace.editor.viewport.scroll_line, so holding Down moved the
    // caret off-screen without the viewport ever scrolling.
    var buffer = try Buffer.init(alloc, ("line of text\n") ** 200);
    defer buffer.deinit();
    var editor = Editor.init(alloc, &buffer);
    defer editor.deinit();
    app_local.workspace.buffer = &buffer;
    app_local.workspace.editor = &editor;
    defer {
        app_local.layout.panes = .empty;
        app_local.layout.active_pane = 0;
        app_local.workspace.editor.viewport.scroll_anim_active = false;
        app_local.workspace.editor.viewport.scroll_line = 0;
        syncScrollPx(
            a,
        );
        app_local.workspace.editor.viewport.scroll_x = 0;
    }
    app_local.window.client_w = 480;
    app_local.window.client_h = 320;
    const dc = platform.getDC(null);
    defer platform.releaseDC(null, dc);
    try std.testing.expect(ensureBackBuffer(a, dc, app_local.window.client_w, app_local.window.client_h));
    defer destroyBackBuffer(
        a,
    );
    try app_local.renderer.startup();
    app_local.renderer.tryUpgradeToD2d();
    defer app_local.renderer.shutdown();
    try app_local.renderer.beginBackFrame();
    try app_local.renderer.createMeasureContext(dc);
    try app_local.renderer.makeResources(std.unicode.utf8ToUtf16LeStringLiteral("Consolas"), app_local.theme);
    app_local.viewport.char_advance = app_local.renderer.measureText("0");
    // Borrow a stack slot for app_local.workspace.file_paths.items (updateTitle reads
    // items[app_local.workspace.active]): growing the global list with the testing allocator
    // would flag its backing store as a test leak.
    var paths = [_]?[]u8{null};
    const saved_paths = app_local.workspace.file_paths.items;
    defer app_local.workspace.file_paths.items = saved_paths;
    app_local.workspace.file_paths.items = paths[0..];

    app_local.workspace.editor.viewport.scroll_line = 0;
    syncScrollPx(
        a,
    );
    const rows = visibleRows(
        a,
    );
    try std.testing.expect(rows < buffer.lineCount()); // viewport smaller than file
    const below = rows + 3; // a few rows past the last visible line
    editor.cursor = buffer.lineColToByte(below, 0);
    editor.anchor = editor.cursor;

    afterEdit(a, null);

    // The follow tween must still be alive with the caret row as the last
    // visible row — not cancelled and rewound to the old scroll position.
    try std.testing.expect(app_local.workspace.editor.viewport.scroll_anim_active);
    const want_target = @as(f32, @floatFromInt(below - rows + 1)) * lineHeight(
        a,
    );
    try std.testing.expectEqual(want_target, app_local.workspace.editor.viewport.scroll_px_target);
}

test "startup load path keeps the trailing empty row (real file)" {
    // Regression (user report): after launching with the file on the command
    // line, scrolling to the end stopped one line short; reopening via Ctrl+P
    // fixed it — the two paths disagreed about the trailing empty row.
    const alloc = std.testing.allocator;
    var wbuf: [1024:0]u16 = @splat(0);
    const n = try std.unicode.utf8ToUtf16Le(wbuf[0..], "src/paint.zig");
    wbuf[n] = 0;
    const content = try file_io.loadFile(alloc, @ptrCast(&wbuf));
    defer alloc.free(content);
    try std.testing.expect(content.len > 0);
    try std.testing.expectEqual(@as(u8, '\n'), content[content.len - 1]);
    const norm = stripCrlf(content);
    var buf = try Buffer.init(alloc, content[0..norm.len]);
    defer buf.deinit();
    // 行数 = 磁盘换行数 + 1（文件以换行结尾时，buffer 模型保留尾部空行）。
    // 断言按读到的内容推导，不再硬编码 1127：这条回归与源文件行数无关，硬编码
    // 会让任何对 src/paint.zig 的增删（P3/P4 会动这个文件）变成假红。
    var newlines: usize = 0;
    for (content[0..norm.len]) |ch| {
        if (ch == '\n') newlines += 1;
    }
    try std.testing.expectEqual(newlines + 1, buf.lineCount());
}

test "last line is fully visible at max scroll" {
    // Regression (user report): scrolling to the end clipped the last line
    // and left the SECOND-to-last as the bottom-most fully visible row.
    // visibleRows counted the full pane height, but rows start at padTop, so
    // it assumed one more row fits than the pane really shows.
    const alloc = std.testing.allocator;
    var app_local: App = .{};
    app_local.allocator = alloc;
    const a: *App = &app_local;
    defer {
        app_local.workspace.buffer = undefined;
        app_local.workspace.editor = undefined;
    }
    var buffer = try Buffer.init(alloc, ("bottom line\n") ** 100);
    defer buffer.deinit();
    var editor = Editor.init(alloc, &buffer);
    defer editor.deinit();
    app_local.workspace.buffer = &buffer;
    app_local.workspace.editor = &editor;
    app_local.window.client_w = 480;
    app_local.window.client_h = 320;
    // Fractional line height like real DPI scaling (14pt * 1.2 * 200%).
    app_local.renderer.line_height = 33.6;
    app_local.renderer.dpi_scale = 2.0;

    // Wheel/drag both clamp through these; scroll far past the end.
    a.workspace.editor.viewport.scroll_line = 1_000_000;
    a.workspace.editor.viewport.scroll_px = 1e9;
    a.workspace.editor.viewport.scroll_px_target = 1e9;
    clampScroll(
        a,
    );

    const rows = visibleRows(
        a,
    );
    const r = paneRect(a, 0);
    try std.testing.expectEqual(buffer.lineCount() -| rows, a.workspace.editor.viewport.scroll_line);
    // The bottom-most visible row must end INSIDE the pane.
    const last_row_bottom = padTop(a) + @as(f32, @floatFromInt(rows)) * lineHeight(
        a,
    );
    try std.testing.expect(last_row_bottom <= r.h + 0.01);
    // And the max pixel scroll must reveal the final line's bottom edge.
    const max_px = maxScrollPx(
        a,
    );
    const content_bottom = padTop(a) + @as(f32, @floatFromInt(buffer.lineCount())) * lineHeight(
        a,
    );
    try std.testing.expect(max_px + r.h >= content_bottom - 0.01);
}

test "replace all swaps every occurrence and is undoable" {
    const alloc = std.testing.allocator;
    var app_local: App = .{};
    app_local.allocator = alloc;
    const a: *App = &app_local;
    defer {
        app_local.workspace.buffer = undefined;
        app_local.workspace.editor = undefined;
    }
    var buffer = try Buffer.init(alloc, "alpha beta gamma alpha\n");
    defer buffer.deinit();
    var editor = Editor.init(alloc, &buffer);
    defer editor.deinit();
    app_local.workspace.buffer = &buffer;
    app_local.workspace.editor = &editor;

    // Ctrl+H flow: find field -> committed needle, replace field -> repl
    const needle = "alpha";
    const repl = "omega";
    @memcpy(a.overlay.find_text[0..needle.len], needle);
    a.overlay.find_len = needle.len;
    @memcpy(a.overlay.replace_text[0..repl.len], repl);
    a.overlay.replace_len = repl.len;

    replaceAll(
        a,
    );
    var got: [64]u8 = undefined;
    const n1 = buffer.copyRange(0, buffer.len, &got).len;
    try std.testing.expectEqualStrings("omega beta gamma omega\n", got[0..n1]);
    try std.testing.expect(editor.dirty);

    // one undo group: a single Ctrl+Z reverts the whole replace-all
    try editor.undo();
    const n2 = buffer.copyRange(0, buffer.len, &got).len;
    try std.testing.expectEqualStrings("alpha beta gamma alpha\n", got[0..n2]);
}

test "click column mapping accounts for the pane origin" {
    // A click in the RIGHT pane must measure its column from that pane's
    // text origin (paneRect.x + gutter + pad); without r.x the caret always
    // landed at end-of-line in every non-first pane.
    const alloc = std.testing.allocator;
    var app_local: App = .{};
    app_local.allocator = std.heap.page_allocator;
    const a: *App = &app_local;
    defer {
        app_local.workspace.buffer = undefined;
        app_local.workspace.editor = undefined;
        app_local.layout.panes = .empty;
        app_local.layout.active_pane = 0;
    }
    var buffer = try Buffer.init(alloc, "abcdefabcdefabcdef\n" ** 40);
    defer buffer.deinit();
    var editor = Editor.init(alloc, &buffer);
    defer editor.deinit();
    app_local.workspace.buffer = &buffer;
    app_local.workspace.editor = &editor;
    app_local.window.client_w = 480;
    app_local.window.client_h = 320;
    const dc = platform.getDC(null);
    defer platform.releaseDC(null, dc);
    try app_local.renderer.startup();
    app_local.renderer.tryUpgradeToD2d();
    defer app_local.renderer.shutdown();
    try app_local.renderer.createMeasureContext(dc);
    try app_local.renderer.makeResources(std.unicode.utf8ToUtf16LeStringLiteral("Consolas"), app_local.theme);
    app_local.viewport.char_advance = app_local.renderer.measureText("0");

    var panes = [_]Pane{
        .{ .editor_idx = 0, .scroll_line = 0, .scroll_x = 0 },
        .{ .editor_idx = 0, .scroll_line = 0, .scroll_x = 0 },
    };
    app_local.layout.panes.items = &panes;
    app_local.layout.active_pane = 1; // right pane (r.x = client_w/2)

    const r = paneRect(a, 1);
    const gutter = gutterWidth(
        a,
    );
    const pad = padLeft(
        a,
    );
    const line_len: usize = "abcdefabcdefabcdef".len;

    // click at the very start of the right pane's text -> col 0
    {
        const ht = hitTest(a, @intFromFloat(r.x + gutter + pad + 1.0), @intFromFloat(r.y + 4.0));
        try std.testing.expectEqual(@as(usize, 0), ht.line);
        try std.testing.expect(ht.col <= 1);
    }
    // click ~3 chars in -> col around 3 (never end-of-line)
    {
        const ht = hitTest(a, @intFromFloat(r.x + gutter + pad + app_local.viewport.char_advance * 3.0 + 2.0), @intFromFloat(r.y + 4.0));
        try std.testing.expect(ht.col >= 2 and ht.col <= 4);
    }
    // sanity: the same click x WITHOUT the pane offset (left pane semantics)
    // used to map past the whole line
    try std.testing.expect(line_len > 4);
}

test "clicking back to a pane after split shows its own scroll, not the other's" {
    // User repro: split right -> wheel right -> click left + wheel -> click
    // back right: the right pane showed the LEFT pane's view until scrolled.
    const alloc = std.testing.allocator;
    var app_local: App = .{};
    app_local.allocator = std.heap.page_allocator; // render caches
    const a: *App = &app_local;
    defer {
        app_local.workspace.buffer = undefined;
        app_local.workspace.editor = undefined;
        app_local.layout.panes = .empty;
        app_local.layout.active_pane = 0;
        app_local.layout.two_vertical = false;
    }
    var buffer = try Buffer.init(alloc, "line number 000 of the file\n" ** 200);
    defer buffer.deinit();
    var editor = Editor.init(alloc, &buffer);
    defer editor.deinit();
    app_local.workspace.buffer = &buffer;
    app_local.workspace.editor = &editor;
    // manager arrays grow via a.allocator (splitPane), so seed/free them with
    // the same allocator (page); the buffer/editor live on this stack frame.
    const m_alloc = app_local.allocator;
    try app_local.workspace.buffers.append(m_alloc, &buffer);
    try app_local.workspace.editors.append(m_alloc, &editor);
    try app_local.workspace.file_paths.append(m_alloc, null); // parallel-array invariant
    defer {
        app_local.workspace.buffers.clearRetainingCapacity();
        app_local.workspace.buffers.deinit(m_alloc);
        app_local.workspace.editors.clearRetainingCapacity();
        app_local.workspace.editors.deinit(m_alloc);
        app_local.workspace.file_paths.clearRetainingCapacity();
        app_local.workspace.file_paths.deinit(m_alloc);
        app_local.workspace.scroll_lines.clearRetainingCapacity();
        app_local.workspace.scroll_lines.deinit(m_alloc);
        app_local.workspace.had_crlf.clearRetainingCapacity();
        app_local.workspace.had_crlf.deinit(m_alloc);
        app_local.workspace.file_mtimes.clearRetainingCapacity();
        app_local.workspace.file_mtimes.deinit(m_alloc);
    }
    app_local.window.client_w = 480;
    app_local.window.client_h = 320;
    const dc = platform.getDC(null);
    defer platform.releaseDC(null, dc);
    try std.testing.expect(ensureBackBuffer(a, dc, app_local.window.client_w, app_local.window.client_h));
    defer destroyBackBuffer(a);
    try app_local.renderer.startup();
    app_local.renderer.tryUpgradeToD2d();
    defer app_local.renderer.shutdown();
    try app_local.renderer.beginBackFrame();
    try app_local.renderer.createMeasureContext(dc);
    try app_local.renderer.makeResources(std.unicode.utf8ToUtf16LeStringLiteral("Consolas"), app_local.theme);
    app_local.viewport.char_advance = app_local.renderer.measureText("0");
    const mem_dc = platform.createCompatibleDC(dc);
    defer platform.deleteDC(mem_dc);

    var panes_storage: [4]Pane = undefined;
    panes_storage[0] = .{ .editor_idx = 0, .scroll_line = 0, .scroll_x = 0 };
    app_local.layout.panes.items = panes_storage[0..1];
    defer app_local.layout.panes = .empty;

    const Snap = struct {
        fn read(ma: std.mem.Allocator, app: *App) ![]u32 {
            app.renderer.flushGraphics();
            platform.gdiFlush();
            return app.renderer.readbackPixels(ma);
        }
        fn full(app: *App, hdc: w.HDC) void {
            app.painter.need_full = true;
            app.painter.invalidated = false;
            app.painter.inc_pending = .none;
            paint(app, hdc);
        }
        fn wheel(app: *App, hdc: w.HDC, notches: i32) void {
            // Retarget and force-complete: the tween runs on real time
            // (qpcNow), which a test loop cannot advance — emulate the
            // user's final frame (tween landed, one incremental paint).
            var k: i32 = 0;
            while (k < notches) : (k += 1) {
                startScrollTween(app, app.workspace.editor.viewport.scroll_px_target + 120.0); // wheel down: target -= negative delta
                app.workspace.editor.viewport.scroll_px = app.workspace.editor.viewport.scroll_px_target;
                app.workspace.editor.viewport.scroll_line = @intFromFloat(@max(0.0, @floor(app.workspace.editor.viewport.scroll_px / lineHeight(app))));
                app.workspace.editor.viewport.scroll_anim_active = false;
                app.painter.invalidated = true;
                app.painter.inc_pending = .scroll;
                paint(app, hdc);
            }
        }
    };

    // 1) split right through the REAL command path: focus duplicates the
    // editor (independent viewport) over the same buffer
    splitPane(a, false);
    try std.testing.expectEqual(@as(usize, 2), a.layout.panes.items.len);
    try std.testing.expectEqual(@as(usize, 1), a.layout.active_pane);
    Snap.full(a, mem_dc);

    // 2) wheel the RIGHT pane — TWEEN FRAMES ONLY (no full paints between)
    Snap.wheel(a, mem_dc, 3);
    const right_scroll = a.workspace.editor.viewport.scroll_line;
    try std.testing.expect(right_scroll > 0);

    // 3) click LEFT (activate + full), wheel LEFT
    activatePane(a, 0);
    Snap.full(a, mem_dc);
    Snap.wheel(a, mem_dc, 2);
    const left_scroll = a.workspace.editor.viewport.scroll_line;
    try std.testing.expect(left_scroll > 0);

    // 4) click back RIGHT (activate + full) — exactly WM_LBUTTONDOWN
    activatePane(a, 1);
    Snap.full(a, mem_dc);

    const actual = try Snap.read(alloc, a);
    defer alloc.free(actual);

    // candidate A: clean render with each pane at ITS OWN scroll (correct)
    Snap.full(a, mem_dc);
    const correct = try Snap.read(alloc, a);
    defer alloc.free(correct);

    // guard: the render must match a clean paint with each pane at ITS OWN
    // editor's viewport (split = independent editors, focus semantics).
    const bw: usize = @intCast(app_local.renderer.backSize().w);
    var diff_correct: usize = 0;
    for (actual, 0..) |pa, idx| {
        if (idx % bw < bw / 2) continue; // left pane not under test
        if (pa != correct[idx]) diff_correct += 1;
    }
    try std.testing.expectEqual(@as(usize, 0), diff_correct);
}

test "wheel-scrolling the active pane in a two-pane layout repaints it" {
    // Regression (user report): after splitting, wheel-scrolling the new
    // (right) pane left the display stale until a click forced a full paint.
    // This drives the exact production sequence — two panes, right active,
    // wheel tween advanced by timer ticks through the real paint() dispatch —
    // and compares BOTH panes against a clean full render.
    const alloc = std.testing.allocator;
    var app_local: App = .{};
    // paint() drives the real dispatcher, whose caches allocate with the
    // App allocator and live for the process lifetime — an arena-style
    // allocator keeps the leak checker out of the render cache's business.
    const cache_alloc = std.heap.page_allocator;
    app_local.allocator = cache_alloc;
    const a: *App = &app_local;
    defer {
        app_local.workspace.buffer = undefined;
        app_local.workspace.editor = undefined;
        app_local.layout.panes = .empty;
        app_local.layout.active_pane = 0;
        app_local.layout.two_vertical = false;
    }
    var buffer_l = try Buffer.init(alloc, ("LEFT left left left left\n") ** 120);
    defer buffer_l.deinit();
    var editor_l = Editor.init(alloc, &buffer_l);
    defer editor_l.deinit();
    var buffer_r = try Buffer.init(alloc, ("RIGHT right right right\n") ** 120);
    defer buffer_r.deinit();
    var editor_r = Editor.init(alloc, &buffer_r);
    defer editor_r.deinit();
    app_local.workspace.buffer = &buffer_r;
    app_local.workspace.editor = &editor_r;
    try app_local.workspace.buffers.append(alloc, &buffer_l);
    try app_local.workspace.buffers.append(alloc, &buffer_r);
    try app_local.workspace.editors.append(alloc, &editor_l);
    try app_local.workspace.editors.append(alloc, &editor_r);
    defer {
        app_local.workspace.buffers.clearRetainingCapacity();
        app_local.workspace.buffers.deinit(alloc);
        app_local.workspace.editors.clearRetainingCapacity();
        app_local.workspace.editors.deinit(alloc);
    }
    app_local.window.client_w = 480;
    app_local.window.client_h = 320;
    const dc = platform.getDC(null);
    defer platform.releaseDC(null, dc);
    try std.testing.expect(ensureBackBuffer(a, dc, app_local.window.client_w, app_local.window.client_h));
    defer destroyBackBuffer(a);
    try app_local.renderer.startup();
    app_local.renderer.tryUpgradeToD2d();
    defer app_local.renderer.shutdown();
    try app_local.renderer.beginBackFrame();
    try app_local.renderer.createMeasureContext(dc);
    try app_local.renderer.makeResources(std.unicode.utf8ToUtf16LeStringLiteral("Consolas"), app_local.theme);
    app_local.viewport.char_advance = app_local.renderer.measureText("0");

    // two side-by-side panes over the same buffer; the right one is active
    var panes = [_]Pane{
        .{ .editor_idx = 0, .scroll_line = 0, .scroll_x = 0 },
        .{ .editor_idx = 1, .scroll_line = 0, .scroll_x = 0 },
    };
    app_local.layout.panes.items = &panes;
    app_local.layout.active_pane = 1;

    const Snap = struct {
        fn read(ma: std.mem.Allocator, app: *App) ![]u32 {
            app.renderer.flushGraphics();
            platform.gdiFlush();
            return app.renderer.readbackPixels(ma);
        }
        fn clean(app: *App, hdc: w.HDC) void {
            // a full render at the CURRENT state, exactly like paintFullFrame
            app.painter.need_full = true;
            app.painter.invalidated = false;
            app.painter.inc_pending = .none;
            paint(app, hdc);
        }
    };

    // Baseline: full paint at the starting scroll (as after any real
    // invalidation — e.g. the mouse-move proximity handler).
    const mem_dc = platform.createCompatibleDC(dc);
    defer platform.deleteDC(mem_dc);
    app_local.painter.need_full = true;
    app_local.painter.invalidated = false;
    paint(a, mem_dc);

    // Wheel down over the active (right) pane: tween + timer-driven frames
    // through the REAL paint dispatch, exactly like WM_TIMER does.
    startScrollTween(a, app_local.workspace.editor.viewport.scroll_px_target - 120.0);
    var guard: usize = 0;
    while (app_local.workspace.editor.viewport.scroll_anim_active and guard < 100) : (guard += 1) {
        _ = updateScrollTween(a);
        app_local.painter.invalidated = true;
        app_local.painter.inc_pending = .scroll;
        paint(a, mem_dc);
    }
    try std.testing.expect(!app_local.workspace.editor.viewport.scroll_anim_active); // tween completed
    try std.testing.expect(app_local.workspace.editor.viewport.scroll_px_target < 120.0 + 1.0); // actually scrolled

    // The frame pump draws one final frame after the tween lands (WM_TIMER
    // keeps ticking until busy clears) — the loop above may exit with the
    // last fractional step still unrendered.
    app_local.painter.invalidated = true;
    app_local.painter.inc_pending = .scroll;
    paint(a, mem_dc);

    // Warm the strip cache with one throwaway full render: the first (cold)
    // render's directly-drawn lines differ from later cache-hit blits by
    // sub-pixel AA, so both sides of the comparison must be cache-warm.
    Snap.clean(a, mem_dc);

    const actual = try Snap.read(alloc, a);
    defer alloc.free(actual);
    Snap.clean(a, mem_dc);
    const expected = try Snap.read(alloc, a);
    defer alloc.free(expected);

    var diff_left: usize = 0;
    var diff_right: usize = 0;
    const bw: usize = @intCast(app_local.renderer.backSize().w);
    for (actual, 0..) |pa, idx| {
        if (pa != expected[idx]) {
            if (idx % bw < bw / 2) diff_left += 1 else diff_right += 1;
        }
    }
    if (diff_left > 0 or diff_right > 0) {
        var min_y: usize = 99999;
        var max_y: usize = 0;
        var min_x: usize = 99999;
        var max_x: usize = 0;
        for (actual, 0..) |pa, idx| {
            if (pa != expected[idx] and idx % bw < bw / 2) {
                const yy = idx / bw;
                const xx = idx % bw;
                if (yy < min_y) min_y = yy;
                if (yy > max_y) max_y = yy;
                if (xx < min_x) min_x = xx;
                if (xx > max_x) max_x = xx;
            }
        }
        std.debug.print("two-pane wheel: left pane {d} px differ (bbox x[{d}..{d}] y[{d}..{d}]), right pane {d}\n", .{ diff_left, min_x, max_x, min_y, max_y, diff_right });
    }
    try std.testing.expectEqual(@as(usize, 0), diff_left);
    try std.testing.expectEqual(@as(usize, 0), diff_right);
}

// ---- theme/tokenizer end-to-end (also covers the live-preview path) ----
// Live theme preview re-runs makeResources() on every arrow key, so this test
// switches themes repeatedly on the same Renderer and checks that each token
// kind really paints with its code_* theme color.

test "token kinds paint with their theme colors across theme switches" {
    const nord_src =
        \\[25]
        \\[colors]
        \\background0: 000000FF
        \\code_default: ECEFF4FF
        \\code_keyword: 81A1C1FF
        \\code_type: 8FBCBBFF
        \\code_function: 88C0D0FF
        \\code_number: D699B5FF
        \\code_comment: EBCB8BFF
        \\
    ;
    const light_src =
        \\[25]
        \\[colors]
        \\background0: FFFFFFFF
        \\code_default: 181818FF
        \\code_keyword: 0000FFFF
        \\code_type: 008000FF
        \\code_function: 800080FF
        \\code_number: FF0000FF
        \\code_comment: 416529FF
        \\
    ;
    const line = "const Foo = bar(1); // note";

    const wpx: i32 = 480;
    const hpx: i32 = 48;
    const dc = platform.getDC(null);
    defer platform.releaseDC(null, dc);
    const mem = platform.createCompatibleDC(dc);
    defer platform.deleteDC(mem);
    const bmp = platform.createCompatibleBitmap(dc, wpx, hpx);
    defer platform.deleteObject(bmp);
    const old_obj = platform.selectObject(mem, bmp);
    defer _ = platform.selectObject(mem, old_obj);

    var r: render.Renderer = .{};
    try r.startup();
    r.tryUpgradeToD2d();
    defer r.shutdown();
    try r.createForHdc(mem);
    try r.createMeasureContext(dc);

    const Probe = struct {
        fn probe(rend: *render.Renderer, mem_dc: w.HDC, bmp_: anytype, old_: anytype, w_: i32, h_: i32, text: []const u8, bg: u32) ![]u32 {
            rend.beginFrame();
            rend.clear(bg);
            var toks: [64]highlight.Token = undefined;
            const n = highlight.tokenizeLine(text, &toks);
            var x: f32 = 4;
            for (toks[0..n]) |tok| {
                const seg = text[tok.start .. tok.start + tok.len];
                rend.drawText(seg, x, 4, rend.tokenBrush(tok.kind));
                x += rend.measureText(seg);
            }
            _ = render.gdip.GdipFlush(rend.graphics, render.gdip.FlushIntentionSync);
            platform.gdiFlush();
            const px = try std.testing.allocator.alloc(u32, @intCast(w_ * h_));
            errdefer std.testing.allocator.free(px);
            var info: w.BITMAPINFO = std.mem.zeroes(w.BITMAPINFO);
            info.bmiHeader.biSize = @sizeOf(w.BITMAPINFOHEADER);
            info.bmiHeader.biWidth = w_;
            info.bmiHeader.biHeight = -h_;
            info.bmiHeader.biPlanes = 1;
            info.bmiHeader.biBitCount = 32;
            info.bmiHeader.biCompression = w.BI_RGB;
            // GetDIBits requires the bitmap to be deselected first.
            _ = platform.selectObject(mem_dc, old_);
            defer _ = platform.selectObject(mem_dc, bmp_);
            if (platform.getDIBits(mem_dc, bmp_, 0, @intCast(h_), px.ptr, &info, w.DIB_RGB_COLORS) != h_)
                return error.ReadbackFailed;
            for (px) |*p| p.* &= 0x00FFFFFF; // DDB alpha byte is undefined
            return px;
        }
        fn count(px: []const u32, argb: u32) usize {
            var n: usize = 0;
            for (px) |p| {
                if (p == (argb & 0x00FFFFFF)) n += 1;
            }
            return n;
        }
    };

    // nord: keyword 81A1C1, type 8FBCBB, function 88C0D0, number D699B5,
    // comment EBCB8B - every kind must leave solid pixels behind.
    try r.makeResources(std.unicode.utf8ToUtf16LeStringLiteral("Consolas"), theme.parse(nord_src).?);
    {
        const px = try Probe.probe(&r, mem, bmp, old_obj, wpx, hpx, line, 0xFF000000);
        defer std.testing.allocator.free(px);
        for ([_]u32{ 0xFF81A1C1, 0xFF8FBCBB, 0xFF88C0D0, 0xFFD699B5, 0xFFEBCB8B }) |want| {
            try std.testing.expect(Probe.count(px, want) > 0);
        }
    }
    // Switch themes on the same renderer (exactly what live preview does per
    // keystroke): the new colors must appear and nord's must be gone.
    try r.makeResources(std.unicode.utf8ToUtf16LeStringLiteral("Consolas"), theme.parse(light_src).?);
    {
        const px = try Probe.probe(&r, mem, bmp, old_obj, wpx, hpx, line, 0xFFFFFFFF);
        defer std.testing.allocator.free(px);
        for ([_]u32{ 0xFF0000FF, 0xFF008000, 0xFF800080, 0xFFFF0000, 0xFF416529 }) |want| {
            try std.testing.expect(Probe.count(px, want) > 0);
        }
        try std.testing.expectEqual(@as(usize, 0), Probe.count(px, 0xFF81A1C1));
        try std.testing.expectEqual(@as(usize, 0), Probe.count(px, 0xFF8FBCBB));
    }
}
