// Focus editor re-implementation (Zig 0.17 + GDI+/D2D)
// editing core: cursor, selection, undo/redo, file load/save.
const std = @import("std");

const num = @import("num.zig");
const platform = @import("platform/mod.zig");
const file_io = @import("file_io.zig");
const commands = @import("commands.zig");
const wchar = @import("wchar.zig");
const palette = @import("palette.zig");
const build = @import("build_system.zig");
const theme = @import("theme.zig");
const langs_data = @import("langs_data.zig");

const app_mod = @import("app.zig");
const build_run = @import("build_run.zig");
const Buffer = @import("buffer.zig").Buffer;
const Editor = @import("editor.zig").Editor;
const editor_manager = @import("editor_manager.zig");
const search = @import("search.zig");

const theme_manager = @import("theme_manager.zig");

const paint = @import("paint.zig");
const App = app_mod.App;
const w = @import("c.zig").w;
const config = @import("config.zig");

const actions = @import("actions.zig");
const i18n = @import("i18n.zig");
const widgets = @import("widgets/mod.zig");
const projects = @import("projects.zig");

// Viewport/layout subsystem extracted to viewport.zig (focus: editors.jai
// Viewport + draw.jai scrollbar). Aliases keep call sites unchanged.
const viewport = @import("viewport.zig");
const PaneRect = viewport.PaneRect;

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
    \\// Focus editor re-implementation (Zig 0.17 + GDI+/D2D)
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
    viewport.stopHoldSmoothScroll(a);
    a.viewport.hold_scroll_suppress_key = 0;
    a.window.ime_composing = false;
    a.window.mouse_dragging = false;
    a.window.drag_mode = .none;
    a.viewport.sb_dragging = false;
    a.viewport.sb_grab_off = null;
    a.viewport.sb_drag_dirty = false;
    a.viewport.splitter_dragging = false;
    _ = platform.releaseCapture();
}

var frame_paint_seq: u64 = 0;

/// Viewport/focus diagnostics (FOCUSZ_TRACE, a no-op unless the variable is
/// set). One line carries every input of viewport.visibleRows()/clampScroll, so a trace
/// can answer "who moved the first visible row, and which metric moved it":
/// the blur regression scenario (tools/_regctl.ps1 -Scenario blur) asserts
/// that losing the focus leaves all of it untouched, exactly like focus, where
/// a window losing focus only changes how the editor is DRAWN
/// (draw.jai:915 editor_is_active := ... && Input.input_application_has_focus).
fn traceViewport(a: *App, tag: []const u8) void {
    const r = viewport.paneRect(a, a.layout.active_pane);
    platform.trace("viewport {s} scroll_line={d} scroll_px={d:.4} scroll_px_target={d:.4} yoff={d:.4} rows={d} lines={d} client={d}x{d} client_real={d}x{d} pane_y={d:.4} pane_h={d:.4} lh={d:.6}", .{
        tag,
        a.workspace.editor.viewport.scroll_line,
        a.workspace.editor.viewport.scroll_px,
        a.workspace.editor.viewport.scroll_px_target,
        viewport.activePaneYOff(a),
        viewport.visibleRows(a),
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

/// Create the first buffer/editor and append the first slot. Kept in an
/// inner function so its errdefers DIE at scope exit once appendSlot has
/// taken ownership: armed past that point, the big cleanup defer (registered
/// later in main, runs EARLIER) frees the slot objects first and the
/// errdefers then double-free them on any later startup failure
/// (rectification re-review #6).
fn setupFirstSlot(a: *App, allocator: std.mem.Allocator, initial: ?[]const u8, had_crlf: bool, mtime: ?u64) !void {
    const first_buf = try allocator.create(Buffer);
    errdefer allocator.destroy(first_buf); // covers create→init failure
    first_buf.* = try Buffer.init(allocator, if (initial) |s| s else sample_text);
    errdefer first_buf.deinit();
    a.workspace.buffer = first_buf;
    a.painter.last_edit_serial = first_buf.edit_serial;
    const first_ed = try allocator.create(Editor);
    errdefer allocator.destroy(first_ed);
    first_ed.* = Editor.init(allocator, a.workspace.buffer);
    errdefer first_ed.deinit();
    a.workspace.editor = first_ed;
    // ATOMIC first slot append (see editor_manager.appendSlot): on failure
    // ownership stays here and the errdefers above are the single cleanup
    // path — sound exactly because this scope ends on success.
    _ = try editor_manager.appendSlot(a, first_buf, first_ed, null, .{
        .had_crlf = had_crlf,
        .mtime = mtime,
    });
}

/// Platform window handle with no extra state (what the timer/paint helpers take).
fn winOf(h: w.HWND) platform.Window {
    return .{ .handle = h };
}

// Palette host wrappers (architecture review 2026-09-26, A5): the palette
// is decoupled from app.zig, so its callbacks receive an opaque host
// pointer; these tiny adapters restore the typed App entry points.
fn paletteCommandHost(h: *anyopaque, cmd: commands.Command) void {
    actions.paletteCommand(@ptrCast(@alignCast(h)), cmd);
}
fn paletteOpenFileHost(h: *anyopaque, path: []const u8) void {
    actions.paletteOpenFile(@ptrCast(@alignCast(h)), path);
}
fn paletteChooseLanguageHost(h: *anyopaque, name: []const u8) void {
    actions.paletteChooseLanguage(@ptrCast(@alignCast(h)), name);
}
fn paletteChooseUiLangHost(h: *anyopaque, s: i18n.Setting) void {
    actions.applyUiLanguage(@ptrCast(@alignCast(h)), s);
}
fn runSearchHost(h: *anyopaque, query: []const u8, cs: bool, ww: bool, rx: bool, out: *[palette.max_results]palette.SearchResult, total: *usize) usize {
    return search.runSearch(@ptrCast(@alignCast(h)), query, cs, ww, rx, out, total);
}
fn onSearchPickHost(h: *anyopaque, res: palette.SearchResult) void {
    search.onSearchPick(@ptrCast(@alignCast(h)), res);
}
fn freeSearchCacheHost(h: *anyopaque) void {
    search.freeSearchCache(@ptrCast(@alignCast(h)));
}
fn refreshSearchCacheHost(h: *anyopaque) void {
    const a: *App = @ptrCast(@alignCast(h));
    if (a.search.cache_stale) {
        a.search.cache_stale = false;
        search.buildSearchCache(a);
    }
}
fn onProjectPickHost(h: *anyopaque, dir: []const u8) void {
    projects.switchToProject(@ptrCast(@alignCast(h)), dir, true);
}
fn onProjectDeleteHost(h: *anyopaque, dir: []const u8) void {
    projects.deleteProjectByPath(@ptrCast(@alignCast(h)), dir);
}
fn commitThemeFileHost(h: *anyopaque, path: []const u8) void {
    theme_manager.commitThemeFile(@ptrCast(@alignCast(h)), path);
}
fn previewThemeFileHost(h: *anyopaque, path: []const u8) void {
    theme_manager.previewThemeFile(@ptrCast(@alignCast(h)), path);
}
fn cancelThemePreviewHost(h: *anyopaque) void {
    theme_manager.cancelThemePreview(@ptrCast(@alignCast(h)));
}

fn hasPendingModalEvents(a: *const App) bool {
    return a.window.pending_modal_load_done or
        a.window.pending_modal_build_done or
        a.window.pending_modal_watch or
        a.window.pending_modal_lsp;
}

/// P2-12: Drain background completions/notifications latched while a native
/// Win32 modal dialog ran its nested message loop.
pub fn flushPendingModalEvents(a: *App) void {
    if (a.window.in_modal_dialog) return;
    if (a.window.pending_modal_load_done) {
        a.window.pending_modal_load_done = false;
        editor_manager.finishAsyncLoad(a, a.window.hwnd);
    }
    if (a.window.pending_modal_build_done) {
        a.window.pending_modal_build_done = false;
        build_run.finishBuild(a, a.window.hwnd);
    }
    if (a.window.pending_modal_watch) {
        a.window.pending_modal_watch = false;
        editor_manager.checkAllDiskModifications(a);
    }
    if (a.window.pending_modal_lsp) {
        a.window.pending_modal_lsp = false;
        @import("lsp/actions.zig").onNotify(a);
    }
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
            a.frames.dump(viewport.qpcFreqCached(a)); // P0b: 帧耗时分位数（未启用时空操作）
            build_run.shutdownBuild(a);
            // An async load still in flight would write into App state after
            // main returns (adversarial review r2, P1-5): join it first.
            editor_manager.joinAsyncLoad(a);
            search.joinFileIndexWorker(a);
            // Directory watchers own threads: stop+join before teardown
            // (report step #6).
            for (a.dir_watchers.items) |dw| platform.stopDirWatcher(dw);
            a.dir_watchers.deinit(a.allocator);
            // LSP server: stop + free before teardown.
            @import("lsp/manager.zig").shutdown(a);
            config.freeLspCfg(a);
            projects.captureCurrentSession(a);
            projects.saveRegistry(a);
            // P3-16: launching once with a CLI/Explorer file argument skipped
            // session restore (leaving project_root == null); do not overwrite
            // focused.session and erase the user's saved project: auto-restore.
            if (!(a.window.launched_with_file_arg and a.layout.project_root == null)) {
                editor_manager.saveSession(
                    a,
                );
            }
            paint.destroyBackBuffer(
                a,
            );
            // Only deinit a.deferred here when not inside deferred.execute()
            // (which still removes the completed quit_gate action on return;
            // main()'s defer unconditionally cleans up a.deferred on exit).
            if (!a.deferred_executing) a.deferred.deinit(a.allocator);
            editor_manager.cleanupGlobals(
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
            platform.trace("wm_close arrived", .{});
            @import("widgets/dialog.zig").requestQuit(a);
            return 0;
        },
        platform.watch_notify_code => {
            if (a.window.in_modal_dialog) {
                a.window.pending_modal_watch = true;
                return 0;
            }
            // Directory-watcher ping (report step #6): some file in a
            // watched dir changed — re-check every open file's mtime.
            editor_manager.checkAllDiskModifications(a);
            return 0;
        },
        platform.lsp_notify_code => {
            if (a.window.in_modal_dialog) {
                a.window.pending_modal_lsp = true;
                return 0;
            }
            // LSP diagnostics/hover arrived: drain into paintable state.
            @import("lsp/actions.zig").onNotify(a);
            return 0;
        },
        app_mod.WM_APP_LOAD_DONE => {
            if (a.window.in_modal_dialog) {
                a.window.pending_modal_load_done = true;
                return 0;
            }
            editor_manager.finishAsyncLoad(a, hwnd);
            return 0;
        },
        app_mod.WM_APP_FILES_DONE => {
            search.finishAsyncFileIndex(a, @intCast(wparam));
            return 0;
        },
        build.WM_APP_BUILD_OUTPUT => {
            build_run.drainBuildOutput(a, hwnd);
            return 0;
        },
        build.WM_APP_BUILD_DONE => {
            if (a.window.in_modal_dialog) {
                a.window.pending_modal_build_done = true;
                return 0;
            }
            build_run.finishBuild(a, hwnd);
            return 0;
        },
        w.WM_TIMER => {
            if (wparam == 1) {
                if (a.window.in_modal_dialog) return 0;
                editor_manager.checkDiskModification(
                    a,
                );
                // LSP housekeeping: lazy start, didChange debounce flush,
                // diagnostics drain (the WM notify is the fast path).
                @import("lsp/actions.zig").tick(a);
                // Crash safety net (report step #8, focus
                // maybe_save_editor_state_into_session): the session is
                // re-saved periodically while ANY buffer is dirty, not
                // only at WM_DESTROY — a crash keeps the file list + the
                // window placement. 1 Hz rewrite of a small text file is
                // nothing next to the mtime poll above.
                if (!(a.window.launched_with_file_arg and a.layout.project_root == null)) {
                    editor_manager.saveSessionThrottled(a);
                }
            } else if (wparam == 2) {
                // Idle scrollbar hold -> fade-out wakeup (P2-25): arriving here
                // already woke waitMessage(); widgets.stepFrame(a) runs right
                // after pumpMessagesNonBlocking() and requests a paint ONLY when
                // the fade-out actually starts or advances.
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
            platform.trace("client {d}x{d}", .{ a.window.client_w, a.window.client_h });
            viewport.clampScroll(
                a,
            );
            // The pane rects (and with them the caret's client position) moved.
            _ = paint.syncImePos(a, false);
            a.painter.need_full = true; // buffer will be recreated; no incremental
            a.painter.invalidated = true;
            a.window.redraw_requested = true;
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
            _ = paint.syncImePos(a, true);
            // The composition string must not be drawn with the IME's own tiny
            // 96-dpi default (user report: "the pinyin is very small").
            paint.syncImeFont(a);
        },
        w.WM_IME_COMPOSITION => {
            _ = paint.syncImePos(a, true);
        },
        w.WM_IME_ENDCOMPOSITION => {
            a.window.ime_composing = false;
        },
        // Losing focus cancels any composition; clearing the gate here keeps a
        // missed ENDCOMPOSITION from leaving the per-frame syncs switched on.
        // The message still reaches DefWindowProc (no interception).
        w.WM_KILLFOCUS => {
            onKillFocus(a);
            platform.trace("msg 0x{X} wp={d} lp={d}", .{ msg, wparam, lparam });
            traceViewport(a, "killfocus");
        },
        // Gaining the focus is traced for symmetry: the regression scenario
        // (tools/_regctl.ps1 -Scenario blur) compares the viewport state before
        // and after the whole blur/activate round trip.
        w.WM_SETFOCUS => {
            platform.trace("msg 0x{X} wp={d} lp={d}", .{ msg, wparam, lparam });
            traceViewport(a, "setfocus");
        },
        // Every other message class that can move the viewport or re-layout the
        // panes: the blur bug hunt needs to know whether Windows sent a WM_SIZE
        // (or a DPI/frame change) while the window was losing the focus.
        w.WM_ACTIVATE, w.WM_NCACTIVATE, w.WM_ACTIVATEAPP, w.WM_WINDOWPOSCHANGED, w.WM_SHOWWINDOW, w.WM_MOVE => {
            platform.trace("msg 0x{X} wp={d} lp={d} client={d}x{d}", .{ msg, wparam, lparam, a.window.client_w, a.window.client_h });
        },
        // P1-9: OS modal resize/move loops run inside DefWindowProcW without
        // returning to pumpMessagesNonBlocking(); leave the deferred paint fast
        // path while sizing/moving so WM_PAINT renders live frames immediately.
        w.WM_ENTERSIZEMOVE => {
            a.window.in_size_move = true;
            a.window.in_main_pump = false;
        },
        w.WM_EXITSIZEMOVE => {
            a.window.in_size_move = false;
        },
        // P1-10: Per-Monitor V2 DPI change: update all 3 renderers' DPI scale,
        // rebuild fonts/metrics/brushes, apply OS suggested rect, and repaint.
        w.WM_DPICHANGED => {
            platform.trace("msg 0x{X} wp={d} lp={d} client={d}x{d}", .{ msg, wparam, lparam, a.window.client_w, a.window.client_h });
            const new_dpi: u32 = @intCast(wparam & 0xFFFF);
            if (new_dpi > 0) {
                a.window.dpi = new_dpi;
                const dpi_f: f32 = @floatFromInt(new_dpi);
                const new_scale = dpi_f / 96.0;
                a.renderer.dpi_override = dpi_f;
                a.palette.renderer.dpi_override = dpi_f;
                a.notify.renderer.dpi_override = dpi_f;
                a.renderer.dpi_scale = new_scale;
                a.palette.renderer.dpi_scale = new_scale;
                a.notify.renderer.dpi_scale = new_scale;
                viewport.freeWrapTables(a);
                theme_manager.rebuildRendererResources(a);
                platform.applyDpiSuggestedRect(hwnd, lparam);
                viewport.clampScroll(a);
                if (a.window.ime_composing) {
                    paint.syncImeFont(a);
                    _ = paint.syncImePos(a, true);
                }
                a.painter.need_full = true;
                a.painter.scroll_frame_clean = false;
                a.painter.invalidated = true;
                a.window.redraw_requested = true;
                platform.invalidate(winOf(hwnd));
            }
            return 0;
        },
        // ---- input messages (P2b-2) ----
        // Every input message becomes an Event in the frame table; the effects
        // run after the pump returns (runInputFrame), so a burst of messages is
        // dispatched in order against one consistent frame. Non-input messages
        // keep their synchronous handling above and below.
        w.WM_KEYDOWN, w.WM_SYSKEYDOWN, w.WM_KEYUP, w.WM_SYSKEYUP, w.WM_CHAR, w.WM_LBUTTONDBLCLK, w.WM_LBUTTONDOWN, w.WM_LBUTTONUP, w.WM_MBUTTONDOWN, w.WM_MBUTTONUP, w.WM_MOUSEMOVE, w.WM_MOUSEWHEEL, 0x020E, 0x02A3 => {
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
            if (a.window.in_main_pump and !a.window.in_size_move) {
                const was_invalidated = a.painter.invalidated;
                const session = platform.paintBegin(winOf(hwnd));
                platform.paintEnd(session);
                if (!was_invalidated) {
                    a.painter.scroll_frame_clean = false;
                    a.painter.need_full = true;
                }
                a.painter.invalidated = true;
                a.window.redraw_requested = true;
                return 0;
            }
            const session = platform.paintBegin(winOf(hwnd));
            defer platform.paintEnd(session);
            paint.paint(a, session.ps.hdc);
            frame_paint_seq +%= 1;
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
pub fn drainInputFrame(a: *App) void {
    while (a.input.next()) |ev| {
        const handled = widgets.dispatch(a, ev);
        a.input.noteKeyboardOutcome(ev, handled);
    }
    // Deferred actions (report step #1): run AFTER event dispatch so an
    // action pushed while handling an event (requestQuit from WM_CLOSE)
    // advances THIS frame, and a dialog answer written during dispatch is
    // consumed by its parked action the same frame.
    @import("deferred.zig").execute(a);
    if (a.viewport.sb_drag_dirty) {
        a.viewport.sb_drag_dirty = false;
        a.window.redraw_requested = true;
    }
}

// ---- file ops ----

// ---- init ----

// ---- benchmark (--bench): measures Buffer performance on a 100K-line file ----

fn benchReport(name: []const u8, start: u64, freq: u64, ops: usize) void {
    const total_ns = (viewport.qpcNow() - start) * 1_000_000_000 / freq;
    const per_op_us = if (ops > 0) total_ns / 1000 / ops else 0;
    std.debug.print("{s:<28} total {d:>9} us   {d:>6} us/op   ({d} ops)\n", .{ name, total_ns / 1000, per_op_us, ops });
}

fn lcgNext(state: *u64) u64 {
    state.* = state.* *% 6364136223846793005 +% 1442695040888963407;
    return state.* >> 33;
}

fn runBenchmark(allocator: std.mem.Allocator) !void {
    std.debug.print("== Buffer benchmark: 100K-line file ==\n", .{});
    const freq = viewport.qpcFreq();

    // Build the text: 100K lines, ~48 bytes each (~4.8 MB).
    var big = std.ArrayList(u8).empty;
    defer big.deinit(allocator);
    var i: usize = 0;
    while (i < 100_000) : (i += 1) {
        try big.appendSlice(allocator, "line 12345: const value = compute(idx); // c\n");
    }

    var t = viewport.qpcNow();
    var buf = try Buffer.init(allocator, big.items);
    defer buf.deinit();
    benchReport("load + index 100K lines", t, freq, 1);
    try std.testing.expectEqual(@as(usize, 100_001), buf.lineCount()); // trailing newline -> +1 empty line

    // Same-spot typing: the classic hot path (gap stays, line index touches 1 row).
    var mid = big.items.len / 2;
    t = viewport.qpcNow();
    i = 0;
    while (i < 1000) : (i += 1) {
        try buf.insert(mid, "x");
        mid += 1;
    }
    benchReport("1000 same-spot inserts", t, freq, 1000);
    try std.testing.expectEqual(@as(usize, 100_001), buf.lineCount());

    // Random-position single-char inserts (worst case: gap jumps across 4.8MB).
    var rng: u64 = 0x9E3779B97F4A7C15;
    t = viewport.qpcNow();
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
    t = viewport.qpcNow();
    i = 0;
    while (i < 20) : (i += 1) {
        const pos = lcgNext(&rng) % buf.len;
        try buf.insert(pos, paste.items);
    }
    benchReport("20x 50-line pastes", t, freq, 20);
    try std.testing.expectEqual(@as(usize, 100_001 + 1000), buf.lineCount());

    // Cursor-jump lookups.
    t = viewport.qpcNow();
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
    const builtin = @import("builtin");
    const use_c_alloc = builtin.mode == .fast or builtin.mode == .small;
    var gpa: if (use_c_alloc) void else std.heap.SafeAllocator = if (use_c_alloc) {} else .init(std.heap.page_allocator, .{});
    defer if (!use_c_alloc) {
        _ = gpa.deinit();
    };
    const allocator = if (use_c_alloc) std.heap.c_allocator else gpa.allocator();

    // The single App instance: heap-allocated before all App defers so LIFO
    // teardown runs renderer.shutdown() and slot cleanup before destroy(a)
    // and gpa.deinit(). Threaded through wndProc (GWLP_USERDATA) as `a: *App`.
    const a: *App = try allocator.create(App);
    defer allocator.destroy(a);
    a.* = .{};
    a.allocator = allocator;
    a.renderer.cache_alloc = allocator;
    a.palette.renderer.cache_alloc = allocator;
    a.notify.renderer.cache_alloc = allocator;
    // Load the persistent project registry before session restore/config load.
    projects.loadRegistry(a);
    // focus-config: user keymap + settings (project config overrides the
    // exe-dir global), loaded before any window exists so the first frame
    // already honors it.
    config.loadConfig(a);
    // Ensure global/config/deferred allocations are always released even on
    // early exits (--bench or startup errors before WM_DESTROY; P2-3, P3-6).
    defer {
        config.freeLspCfg(a);
        a.deferred.deinit(allocator);
        editor_manager.cleanupGlobals(a);
    }

    attachParentConsole();

    // Declare DPI awareness BEFORE any window/DC is created: without this,
    // Windows bitmap-stretches our 96-dpi output on high-DPI displays and
    // text looks blurry (one reason focus looks sharper).
    platform.setup();
    platform.beginHighResTimer(1);
    defer platform.endHighResTimer(1);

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
    a.window.launched_with_file_arg = (file_arg != null);

    for (argv) |arg| {
        if (std.mem.eql(u8, arg, "--bench")) {
            try runBenchmark(allocator);
            return;
        }
    }

    if (theme_arg) |tp| {
        var wbuf: [1024:0]u16 = @splat(0);
        _ = try wchar.toUtf16Z(wbuf[0..], tp);
        if (file_io.loadFile(allocator, @ptrCast(&wbuf))) |theme_content| {
            defer allocator.free(theme_content);
            if (theme.parse(theme_content)) |t| a.theme = t;
        } else |err| {
            platform.trace("startup: failed to load --theme '{s}': {}", .{ tp, err });
        }
    }

    // Load file from command line, or use sample text.
    var initial_alloc: ?[]u8 = null;
    defer if (initial_alloc) |s| allocator.free(s);
    var initial_text: ?[]const u8 = null;
    var loaded_path: ?[]u8 = null; // assigned to the first slot's path after it exists
    var loaded_mtime: ?u64 = null;
    var loaded_encoding: file_io.Encoding = .utf8;
    if (file_arg) |arg_path| {
        var wbuf: [1024:0]u16 = @splat(0);
        _ = try wchar.toUtf16Z(wbuf[0..], arg_path);
        var loaded_enc: file_io.Encoding = .utf8;
        initial_alloc = file_io.loadFileEnc(allocator, @ptrCast(&wbuf), &loaded_enc) catch null;
        if (initial_alloc != null) {
            loaded_path = try allocator.dupe(u8, arg_path);
            loaded_mtime = platform.fileMtime(@ptrCast(&wbuf));
            loaded_encoding = loaded_enc;
        }
    }
    var first_had_crlf = false;
    if (initial_alloc) |txt| {
        const norm = editor_manager.stripCrlf(txt);
        first_had_crlf = norm.had_crlf;
        initial_text = txt[0..norm.len];
    }

    defer {
        for (a.workspace.slots.items, 0..) |slot, i| {
            // split panes append the SAME *Buffer into several slots: free
            // only the first occurrence, or the exit path double-frees
            // (architecture review 2026-09-23, P1 #1).
            var seen = false;
            for (a.workspace.slots.items[0..i]) |prev| {
                if (prev.buffer == slot.buffer) {
                    seen = true;
                    break;
                }
            }
            if (seen) continue;
            slot.buffer.deinit();
            allocator.destroy(slot.buffer);
        }
        for (a.workspace.slots.items) |slot| {
            slot.editor.deinit();
            allocator.destroy(slot.editor);
        }
        for (a.workspace.slots.items) |slot| {
            if (slot.path) |p| allocator.free(p);
        }
        a.workspace.slots.deinit(allocator);
        a.layout.panes.deinit(allocator);
        search.cleanupFileIndex(a);
        // Long-lived caches the old exit path missed (re-review §6):
        for (a.themes.list) |t| allocator.free(t);
        if (a.themes.list.len > 0) allocator.free(a.themes.list);
        editor_manager.freeClosedPaths(a);
        viewport.freeWrapTables(a);
        a.palette.renderer.shutdown();
        a.notify.renderer.shutdown();
    }
    try setupFirstSlot(a, allocator, initial_text, first_had_crlf, loaded_mtime);
    if (loaded_path) |lp| {
        a.workspace.slots.items[0].path = lp;
        a.workspace.slots.items[0].encoding = loaded_encoding;
        a.workspace.slots.items[a.workspace.active].buffer.lang = langs_data.detect(lp);
    }
    a.workspace.active = 0;
    try a.layout.panes.append(allocator, .{ .editor_idx = 0 });
    a.layout.active_pane = 0;

    // GDI+ init, then upgrade the window renderer to D2D/DWrite when available.
    // The overlay windows (palette/notify) get their own GDI+ renderers in
    // create() and are never upgraded — see Renderer.tryUpgradeToD2d.
    a.frames.init(); // P0b: FOCUSZ_FRAME_STATS=<file> 时才生效（帧耗时基线）
    try a.renderer.startup();
    a.renderer.tryUpgradeToD2d();
    defer a.renderer.shutdown();
    // Restore the persisted theme before resources are built so the first
    // frame (and every brush) already matches it.
    theme_manager.loadSavedTheme(a, allocator);
    // Interface language: focused.lang override, else the system UI
    // language, else English (every string the first frame paints is
    // already localized).
    _ = i18n.applySetting(actions.loadUiLangPref(allocator) orelse .system);
    a.renderer.font_size_pt = a.window.font_size_pt;
    a.palette.renderer.font_size_pt = a.window.font_size_pt;
    a.notify.renderer.font_size_pt = a.window.font_size_pt;
    var font_name: [64:0]u16 = @splat(0);
    _ = try wchar.toUtf16Z(font_name[0..], "Cascadia Mono");
    try a.renderer.makeResources(@ptrCast(&font_name), a.theme);

    // Session (paths + window placement) is read ONCE here: the placement
    // must be known before the window exists, and the path restore below
    // reuses the same read. With a file argument only the placement applies
    // (paths/project root stay untouched).
    const sess = if (file_arg == null) editor_manager.loadSession(a, allocator) else null;
    var saved_pos: ?platform.Rect = null;
    var saved_max = false;
    const saved_pl: ?platform.Placement = if (sess) |s| s.win else editor_manager.loadWinPlacement(allocator);
    if (saved_pl) |pl| {
        // Multi-monitor: the monitor the window lived on may be gone (or
        // shrank) since last close — fall back to the default position
        // unless a grabbable strip lands on a CURRENT monitor.
        var mons: [16]platform.Rect = undefined;
        const nm = platform.monitorRects(&mons);
        if (platform.validatePlacement(pl, mons[0..nm])) {
            saved_pos = .{ .x = pl.x, .y = pl.y, .w = pl.w, .h = pl.h };
            saved_max = pl.maximized;
        }
    }

    // Window (platform layer owns class registration + creation)
    const win: platform.Window = try platform.createWindow(.{
        .class_name = std.unicode.utf8ToUtf16LeStringLiteral("FocusedEditorZig"),
        .title = std.unicode.utf8ToUtf16LeStringLiteral("Focused (Zig + GDI+)"),
        .client_w = num.clampIntMin(i32, 1000.0 * a.renderer.dpi_scale, 1),
        .client_h = num.clampIntMin(i32, 700.0 * a.renderer.dpi_scale, 1),
        .proc = wndProc,
        .user = a,
        .pos = saved_pos,
    });
    a.window.hwnd = win.handle;
    a.window.dpi = platform.windowDpi(win.handle);
    const win_dpi_f: f32 = @floatFromInt(a.window.dpi);
    a.renderer.dpi_override = win_dpi_f;
    a.palette.renderer.dpi_override = win_dpi_f;
    a.notify.renderer.dpi_override = win_dpi_f;
    if (@abs(a.renderer.dpi_scale - win_dpi_f / 96.0) > 0.001) {
        try a.renderer.makeResources(@ptrCast(&font_name), a.theme);
    }
    // focus platform_set_border_color: recolor the native caption to the theme
    // background (moved out of createWindow when the platform layer took over
    // window creation — behaviour must stay byte-identical, A6 pins it).
    theme_manager.applyDwmCaptionColor(a, win.handle);
    // GPU presentation binds to the window (flip-model swapchain); before
    // this the D2D renderer was window-less, so it must come after
    // createWindow and before the first paint.
    a.renderer.attachHwnd(win.handle);

    // Floating command palette window (focus-style separate window).
    // The palette's context-free callbacks reach the App through this
    // pointer (ap() in this file).
    a.palette.on_command = paletteCommandHost;
    a.palette.on_file = paletteOpenFileHost;
    a.palette.run_search = runSearchHost;
    a.palette.refresh_search_cache = refreshSearchCacheHost;
    a.palette.on_theme = commitThemeFileHost;
    a.palette.on_theme_preview = previewThemeFileHost;
    a.palette.on_theme_cancel = cancelThemePreviewHost;
    a.palette.on_language = paletteChooseLanguageHost;
    a.palette.on_ui_lang = paletteChooseUiLangHost;
    a.palette.on_search_pick = onSearchPickHost;
    a.palette.on_close = freeSearchCacheHost;
    a.palette.on_project = onProjectPickHost;
    a.palette.on_project_delete = onProjectDeleteHost;
    try a.palette.create(a, allocator, a.theme, win.handle);
    try a.notify.create(a.theme, win.handle);
    // Long-lived measure context on the stable window DC (CS_OWNDC).
    // MUST be ready before win.show(): the first WM_PAINT measures line
    // numbers, and a missing context would misplace them (click repaint
    // then shifts them left).
    const win_dc = platform.getDC(win.handle);
    if (win_dc != null) {
        a.renderer.createMeasureContext(win_dc) catch |err| {
            platform.trace("startup: createMeasureContext failed: {}", .{err});
        };
        platform.releaseDC(win.handle, win_dc);
    }
    // focus's char_size (font advance): sizes the scrollbar (floor(1.5 * char))
    a.viewport.char_advance = a.renderer.measureText("0");
    // restore the last session (paths/project/active; the placement was
    // already applied at createWindow above) when launched without a file
    // argument
    if (sess) |s| {
        defer {
            for (s.paths) |pp| allocator.free(pp);
            allocator.free(s.paths);
        }
        // The session restored a project root (its "project:" line):
        // reconcile it with the registry and reload config before files open.
        projects.syncStartupProject(a);
        config.loadConfig(a);
        for (s.paths) |sp| {
            editor_manager.openFile(a, sp) catch |err| {
                platform.trace("startup: session openFile '{s}' failed: {}", .{ sp, err });
            };
        }
        // drop the pristine untitled placeholder (session files start at 0).
        // editor_manager.closeBuffer removes the ACTIVE buffer, and editor_manager.openFile just made
        // the last restored file active — point back at the placeholder.
        var dropped_placeholder = false;
        if (a.workspace.slots.items.len > 1 and a.workspace.slots.items[0].path == null and !a.workspace.slots.items[0].editor.dirty) {
            a.workspace.active = 0;
            editor_manager.closeBuffer(a, win.handle);
            dropped_placeholder = true;
        }
        if (a.workspace.slots.items.len > 0) {
            // sess.active was saved against the WITH-placeholder layout
            // (it is the live a.workspace.active); the drop shifted every buffer
            // down by one, so shift the restored index too .
            const active = if (dropped_placeholder and s.active > 0) s.active - 1 else s.active;
            editor_manager.activateBuffer(a, @min(active, a.workspace.slots.items.len - 1));
        }
    }

    platform.showWindow(win, saved_max);
    platform.setTimer(win, .disk_poll, 1000); // disk-modification poll
    editor_manager.updateTitle(a, win.handle);
    if (a.layout.project_root != null) {
        search.startRefreshFileListAsync(a, true);
    }

    // Demand-driven VSync frame loop (focus main.jai): block in waitMessage()
    // when idle, drain messages non-blocking, advance the frame clock, dispatch
    // input, step active animations/hold-scroll, paint if dirty (unless
    // minimized), and pace fallback/occluded paths via dwmFlush().
    a.window.redraw_requested = true;
    while (true) {
        if (!hasPendingModalEvents(a) and
            ((!a.window.redraw_requested and !a.painter.invalidated and !viewport.isAnimating(a)) or
                (!platform.testInputEnabled() and platform.isMinimized(.{ .handle = a.window.hwnd }))))
        {
            platform.waitMessage();
        }
        a.input.beginFrame();
        const paint_seq_before = frame_paint_seq;
        a.window.in_main_pump = true;
        const pump_ok = platform.pumpMessagesNonBlocking();
        a.window.in_main_pump = false;
        if (!pump_ok) break;
        flushPendingModalEvents(a);
        viewport.advanceFrameClock(a);
        drainInputFrame(a);
        const step_paint = widgets.stepFrame(a);
        a.input.endFrame();

        const needs_paint = a.painter.invalidated or a.window.redraw_requested or step_paint;
        a.window.redraw_requested = false;
        if (needs_paint and !platform.isMinimized(.{ .handle = a.window.hwnd })) {
            if (!a.painter.invalidated) {
                a.painter.invalidated = true;
                if (a.painter.scroll_frame_clean and a.overlay.kind == .none) {
                    a.painter.inc_pending = .scroll;
                } else {
                    a.painter.need_full = true;
                }
            }
            platform.invalidate(winOf(a.window.hwnd));
            platform.updateWindow(.{ .handle = a.window.hwnd });
        } else if (viewport.isAnimating(a)) {
            a.window.redraw_requested = true;
        }

        const painted_this_frame = frame_paint_seq != paint_seq_before;
        if (painted_this_frame and
            (a.renderer.backend != .d2d or a.renderer.swapchain == null or a.renderer.last_present_occluded))
        {
            platform.dwmFlush();
        }

        // Anything that moved the caret this frame (typing, backspace, arrows,
        // Home/End, PgUp/PgDn, Ctrl+G, a click, the wheel, a pane switch, the
        // wrap toggle) re-anchors a running IME composition here - one call per
        // frame, and paint.syncImePos only touches IMM when the caret moved.
        _ = paint.syncImePos(a, false);
        // Navigation-history thresholding (report step #5, focus
        // history_update): decides per frame whether the caret's new
        // position earned a history entry (idle >= 1s or a >= 10-line move).
        @import("history.zig").update(a);

        const frame_elapsed_sec: f64 = blk: {
            const freq = viewport.qpcFreqCached(a);
            if (freq == 0) break :blk 0.0;
            break :blk @as(f64, @floatFromInt(viewport.qpcNow() -| a.window.frame_time_qpc)) / @as(f64, @floatFromInt(freq));
        };
        if (!platform.testInputEnabled() and a.window.redraw_requested and frame_elapsed_sec <= viewport.quick_frame_dt_sec) {
            platform.sleepMs(2);
        }
    }
}
