// App state root — focus organizes its editor state into layered structs
// (Editor_Manager, Workspace, Window, Viewport...); this is the Zig
// equivalent. main.zig owns ONE App instance and passes it down, replacing
// the former ~102 scattered `g_*` globals. Each sub-struct keeps its
// cluster's invariants in one place (see the per-cluster comments).
const std = @import("std");

const render = @import("render.zig");
const theme_mod = @import("theme.zig");
const Buffer = @import("buffer.zig").Buffer;
const Editor = @import("editor.zig").Editor;
const build = @import("build_system.zig");
const file_io = @import("file_io.zig");
const wchar = @import("wchar.zig");
const palette_mod = @import("palette.zig");
const notify_mod = @import("notify.zig");
const input_mod = @import("input/input.zig");
const keymap_mod = @import("input/keymap.zig");
const confirm_mod = @import("confirm_dialog.zig");
const lsp_types = @import("lsp/types.zig");
const project_types = @import("project_types.zig");

const w = @import("c.zig").w;
const platform = @import("platform/mod.zig");

/// Bumped on every delivery so the title bar always answers "which build?".
pub const build_stamp = "r26-11-30-dag-w2";

/// Posted by the async file loader when its content is ready.
pub const WM_APP_LOAD_DONE = platform.wm_app_load_done;
/// Posted by the background workspace file indexer when finished.
pub const WM_APP_FILES_DONE = platform.wm_app_files_done;
pub const lsp_notify_code = platform.lsp_notify_code;

/// One layout slot: which editor it shows. The scroll lives on that slot's
/// Editor (EditorViewport) — focus keeps the viewport on the editor, so pane
/// switches transfer nothing (the former Pane.scroll_* fields were written
/// once at creation and never read; architecture review 2026-09-26, A3).
pub const Pane = struct {
    editor_idx: usize,
};

/// Overlay kinds (command bar / go-to-line / find / file list / confirm).
/// Overlay kinds. The old in-window command/file LIST kinds were removed
/// (they never opened in this window - the palette window owns those flows,
/// FINDINGS #13); the palette window keeps its own modes.
pub const OverlayKind = enum { none, go_to_line, find, confirm, replace };

/// Pending incremental repaint kind (see Painter).
/// Incremental repaint kind requested since the last paint:
/// .full: redraw everything (any state change);
/// .scroll: only the vertical scroll position changed — redraw the active
/// pane from cached text strips on a clean background;
/// .scrollbar_only: only scrollbar opacity/position changed (fade-out).
/// The pending flags keep "an invalidation is outstanding" and "the default
/// next paint is full" distinct — conflating them silently dropped every
/// pump-driven scroll repaint.
pub const IncKind = enum { none, scroll, scrollbar_only };

/// Strip the search cache's root prefix for display (finder list rows).
/// Lives on the state root beside the Search state it reads; paint and
/// search both already import app (architecture review 2026-09-26, A5).
pub fn displayPath(a: *App, full_in: []const u8) []const u8 {
    var full = full_in;
    if (!std.mem.startsWith(u8, full, "\\\\?\\UNC\\") and std.mem.startsWith(u8, full, "\\\\?\\")) {
        full = full[4..];
    }
    const root = a.search.file_list_root;
    if (root.len > 0 and full.len >= root.len and std.ascii.eqlIgnoreCase(full[0..root.len], root)) {
        return full[root.len..];
    }
    return full;
}

/// One workspace-search snapshot entry (path borrowed from the file list).
/// Search-cache entry kind (report step #4): file = a real workspace file
/// (path is the open/jump target); build = the build panel's output as a
/// pseudo-file (a pick shows the panel; the content is a private dupe —
/// the live a.build.out reallocs under a running build). Re-exported from
/// `palette/types.zig` so `palette.zig` never imports `app.zig`.
pub const SearchFileKind = @import("palette/types.zig").SearchFileKind;

pub const DeferredKind = enum {
    quit_gate,
    quit_save_all,
};

pub const DeferredAction = struct {
    id: u64,
    kind: DeferredKind,
    slot: usize = 0,
    saved_active: usize = 0,
};

pub const SearchFile = struct {
    path: []const u8,
    content: []const u8, // owned
    kind: SearchFileKind = .file,
};

/// One open-document slot (architecture review 2026-09-26, A3): the former
/// five parallel ArrayLists keyed by index are one record now — a list that
/// outgrows the others is structurally impossible. `path` is an owned UTF-8
/// string (null = untitled); `had_crlf` restores the on-disk line-ending
/// style on save; `mtime` is the last-known file time.
pub const BufferSlot = struct {
    buffer: *Buffer,
    editor: *Editor,
    path: ?[]u8 = null,
    had_crlf: bool = false,
    mtime: ?u64 = null,
    /// The encoding the file was detected as on load. Saves always write
    /// UTF-8; the save path surfaces this so a conversion is never silent
    /// (rectification re-review #12).
    encoding: file_io.Encoding = .utf8,
};

/// One navigation-history entry (report step #5, focus history.jai): the
/// buffer the caret was in plus a LINE anchor — lines survive edits (the
/// shift by EditNotification lines_delta), raw byte offsets do not.
pub const HistoryEntry = struct {
    slot: usize = 0, // index into Workspace.slots at record time
    line: usize = 0,
};

/// Focus's multi-editor manager: one slot list + the active slot's entries
/// mirrored into `buffer`/`editor` so hot paths avoid double indirection;
/// switch via activate() keeps them in sync.
pub const Workspace = struct {
    slots: std.ArrayList(BufferSlot) = .empty,
    disk_modified: bool = false, // active file changed on disk
    active: usize = 0,
    buffer: *Buffer = undefined, // points at active slot's buffer
    editor: *Editor = undefined, // points at active slot's editor

    /// Navigation history — see history.zig (report step #5).
    // Report step #5 upgrades it to the focus history.jai model: entries
    // carry the buffer + line (not just a byte offset — edits and buffer
    // switches shift lines, not bytes), recording is thresholded
    // (1s idle or a >=10-line jump; see history.zig) and jumps push.
    cursor_hist: [cursor_history]HistoryEntry = @splat(.{}),
    cursor_hist_head: usize = 0,
    cursor_hist_len: usize = 0,
    cursor_hist_pos: usize = 0,

    // closed editor stack (reopen_closed_editor)
    closed_paths: [closed_max][]u8 = @splat(&.{}),
    closed_len: usize = 0,
    closed_next: usize = 0,
};

/// The active pane's viewport + scrollbar state machines. focus scrolls a
/// pixel viewport: the wheel retargets `scroll_px_target` and a 0.1s lerp
/// tween moves `scroll_px` toward it, deriving `scroll_line` (the integer
/// first visible row that all logic uses) each frame. The scrollbar fades
/// in by pointer proximity and out after a 1s post-scroll hold.
/// Scrollbar/overlay state for the ACTIVE pane plus font metrics. The
/// scroll position itself lives on each Editor (EditorViewport) — focus
/// keeps the viewport on the editor, so pane switches transfer nothing.
pub const SplitterAxis = enum { vertical, horizontal };
pub const SmoothScrollDir = enum { none, up, down, left, right, page_up, page_down };

pub const Viewport = struct {
    char_advance: f32 = 0, // font advance cache (focus char_size)

    sb_dragging: bool = false, // thumb drag in progress
    sb_hot: bool = false, // mouse over the scrollbar (thumb uses hover color)
    sb_grab_off: ?f32 = null, // focus scrollbar_grab_point: mouse.y - thumb top while dragging
    sb_down_y: i32 = 0, // pointer y at scrollbar mouseDown (drag threshold for track clicks)
    sb_drag_dirty: bool = false, // coalesced per-frame synchronous paint flag during drag
    frame_pump_armed: bool = false, // avoid resetting 1000ms idle timer on every event
    frame_pump_deadline_qpc: u64 = 0, // target QPC for pending .frame_pump wakeup
    sb_hold_until: u64 = 0, // qpc until which the scrollbar stays fully visible
    sb_fade_start: u64 = 0, // qpc when the post-hold fade-out began
    sb_fade_active: bool = false,
    sb_needs_repaint: bool = false, // keep invalidating while the fade animates
    sb_prox_prev: f32 = 0, // last painted proximity opacity (mouse-move repaint driver)

    hold_scroll_dir: SmoothScrollDir = .none,
    hold_scroll_fast: bool = false,
    hold_scroll_key: u32 = 0,
    hold_scroll_mods: input_mod.Mods = .{},
    hold_scroll_suppress_key: u32 = 0,
    hold_scroll_t0: u64 = 0,
    hold_scroll_start_px: f32 = 0,
    hold_scroll_start_x: f32 = 0,

    splitter_dragging: bool = false,
    splitter_hot: bool = false,
    splitter_axis: SplitterAxis = .vertical,
};

/// Secondary per-pane wrap table cache entry (P2-27): swapped into the
/// primary `wrap_first_row`/`wrap_key`/`wrap_total` slot in O(1) when
/// painting split panes so multi-pane `line_wrap` never rebuilds every frame.
pub const WrapCacheSlot = struct {
    first_row: []usize = &.{},
    key: u64 = 0,
    total: usize = 0,
};

/// Pane grid + per-paint draw origin. `draw_*` is transient state set during
/// paint for the pane currently being drawn.
pub const PaneLayout = struct {
    panes: std.ArrayList(Pane) = .empty,
    active_pane: usize = 0,
    two_vertical: bool = false, // 2-pane layout: true = stacked rows
    split_ratio_x: f32 = 0.5, // vertical divider position in the text area
    split_ratio_y: f32 = 0.5, // horizontal divider position in the text area
    line_wrap: bool = false, // soft line wrap (Alt-Z toggles)
    // Wrap row table (the visual-row scroll model): wrap_first_row[line] =
    // the absolute visual row of that line's FIRST segment; wrap_total = all
    // visual rows of the file. Rebuilt when wrapTableKey changes (edit serial,
    // line count, wrap width, wrap toggle); capacity is reused across paints.
    wrap_first_row: []usize = &.{},
    wrap_key: u64 = 0,
    wrap_total: usize = 0,
    wrap_cache: [3]WrapCacheSlot = @splat(.{}),
    project_root: ?[]u8 = null, // explicit workspace root (project switch)
    draw_x0: f32 = 0,
    draw_y0: f32 = 0,
    draw_w: f32 = 0,
    draw_h: f32 = 0,
};

/// Native window + chrome state.
pub const DragMode = enum { none, normal, add_drag, column_box };

pub const WindowChrome = struct {
    hwnd: w.HWND = null,
    client_w: i32 = 1000,
    client_h: i32 = 700,
    mouse_dragging: bool = false,
    drag_mode: DragMode = .none,
    col_drag_anchor_line: usize = 0,
    col_drag_anchor_x: f32 = 0,
    add_drag_anchor: usize = 0,
    tracking_mouse: bool = false, // TrackMouseEvent active (for WM_MOUSELEAVE)
    surrogate_combiner: wchar.SurrogateCombiner = .{},
    last_input_tick: u64 = 0, // force cursor visible shortly after input

    fullscreen: bool = false,
    // focus Saved_Window_Info: pre-toggle rect + styles for toggle_fullscreen.
    fs_saved_style: i32 = 0,
    fs_saved_ex_style: i32 = 0,
    fs_saved_rect: w.RECT = .{ .left = 0, .top = 0, .right = 0, .bottom = 0 },
    font_size_pt: f32 = 14.0, // focus default; +/- via Ctrl+Plus/Minus/0

    // IME anchor cache (see paint.syncImePos): the client-pixel caret position
    // most recently pushed to the IME through platform.setImeCompositionPos.
    // The per-frame sync compares against it and skips the IMM calls while the
    // caret has not moved; ime_anchor_valid separates "never pushed" from a
    // legitimate (0, 0) caret.
    ime_anchor_x: i32 = 0,
    ime_anchor_y: i32 = 0,
    ime_anchor_valid: bool = false,
    /// A composition is in flight (set by WM_IME_STARTCOMPOSITION, cleared by
    /// WM_IME_ENDCOMPOSITION). While false the per-frame IME syncs do nothing
    /// at all: no caret measurement and no IMM call, which is what keeps wheel
    /// scrolling and scrollbar dragging free of IME work (the per-frame poke
    /// measured +22% on the wheel paint p50).
    ime_composing: bool = false,

    show_status_bar: bool = true,
    show_line_numbers: bool = true,
    show_indent_guides: bool = false,
    smooth_scrolling: bool = true,
    disable_edge_chase: bool = false,
    redraw_requested: bool = false,
    in_main_pump: bool = false,
    in_size_move: bool = false,
    in_modal_dialog: bool = false,
    pending_modal_load_done: bool = false,
    pending_modal_build_done: bool = false,
    pending_modal_watch: bool = false,
    pending_modal_lsp: bool = false,
    launched_with_file_arg: bool = false,
    dpi: u32 = 96,
    frame_time_qpc: u64 = 0,
    frame_dt_sec: f64 = 0.0,
    // indent-guide scan state: focus carries current_level across the visible
    // range so blank lines inherit the previous non-blank line's level.
    indent_current: ?usize = null,
    // Last window title pushed via SetWindowTextW: avoids redundant WM_SETTEXT
    // non-client repaints on every cursor-movement key repeat.
    last_title_hwnd: w.HWND = null,
    last_title_hash: u64 = 0,
    last_title_len: usize = 0,
};

/// Command-bar overlay + find state (focus's overlay widgets).
pub const Overlay = struct {
    kind: OverlayKind = .none,
    text: [256]u8 = undefined,
    len: usize = 0,
    find_text: [256]u8 = undefined, // last committed find text
    find_len: usize = 0,
    // replace overlay: the replacement text + which of the two fields is
    // active (0 = find, 1 = replace; Tab toggles).
    replace_text: [256]u8 = undefined,
    replace_len: usize = 0,
    field: u8 = 0,
    chord: enum { none, close_pane, move_editor, split, duplicate } = .none,
};

pub const FileIndexWorker = struct {
    thread: ?std.Thread = null,
    cancel: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    done: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    generation: u64 = 0,
    root_w: [1024:0]u16 = @splat(0),
    root_w_len: usize = 0,
    hwnd: w.HWND = null,
    result_arena: ?std.heap.ArenaAllocator = null,
    result_files: [][]u8 = &.{},
    result_root: []u8 = &.{},
    result_truncated: bool = false,
};

/// Workspace search snapshot (Ctrl+Shift+F): the workspace is preloaded into
/// memory once and the finder searches those buffers live (per keystroke)
/// instead of re-reading files.
pub const Search = struct {
    arena: [128 * 1024]u8 = undefined,
    arena_len: usize = 0,
    cache: []SearchFile = &.{},
    truncated: bool = false, // regex budget ran out: results incomplete
    /// The watcher saw disk changes since this cache was built (report
    /// step #7): the next keystroke rebuilds instead of searching a stale
    /// snapshot (focus finder.jai's need_to_refresh_results).
    cache_stale: bool = false,

    // finder (Ctrl+P) file list cache (arena-owned for O(1) teardown & worker safety)
    file_list: [][]u8 = &.{},
    file_list_root: []u8 = &.{}, // cwd prefix to strip for display
    file_list_arena: ?std.heap.ArenaAllocator = null,
    file_list_valid: bool = false,
    file_list_stale: bool = false,
    file_list_truncated: bool = false,
    indexing: bool = false,
    index_gen: u64 = 0,
    indexer: FileIndexWorker = .{},
};

/// Build panel state (focus's build panel equivalent). `out` owns the bytes;
/// `text` is a refreshed view of `out.items` so painting/error parsing keep
/// a stable slice to read.
pub const BuildPanel = struct {
    out: std.ArrayList(u8) = .empty,
    text: []const u8 = &.{},
    errors: [256]build.BuildError = undefined,
    error_count: usize = 0,
    visible: bool = false,
    error_idx: usize = 0,
    name: []const u8 = "Build", // literal until the first build, heap after
    name_owned: bool = false, // `name` must be freed on replace
    running: bool = false, // a command is executing on the build thread
};

/// Clip band for the scroll fast path (client-space rect).
pub const Band = struct { x: f32 = 0, y: f32 = 0, w: f32 = 0, h: f32 = 0 };

/// Incremental repaint bookkeeping. The frame surface itself is owned by
/// Renderer (render.zig); Painter tracks what the pipeline owes the next
/// paint.
pub const Painter = struct {
    need_full: bool = true, // next paint must render everything
    invalidated: bool = false, // an InvalidateRect is outstanding
    inc_pending: IncKind = .none, // incremental kind of the outstanding invalidate
    last_painted_px: f32 = -1, // scroll px baked into the back buffer

    /// Layout salt for strip keys: bumped when the wrap mode changes so
    /// no-wrap and wrap strips never share a key for the same bytes.
    strip_salt: u64 = 0,
    /// focus default tab size (config: settings tab_size).
    tab_size: usize = 4,
    /// Buffer.edit_serial as of the last strip invalidation: cursor-only
    /// movement (arrow keys) does NOT drop the strip cache (focus keeps its
    /// render caches across cursor moves); real text edits do.
    last_edit_serial: u64 = 0,

    /// Scroll fast path: when set, drawPaneBody clips to this band instead
    /// of the full pane rect (row positions still come from layout.draw_*).
    band_clip: ?Band = null,
    /// True when the back buffer holds the CURRENT state (only the scroll
    /// position may have moved since) — the precondition for shifting it
    /// instead of recomposing. Any full invalidation clears it.
    scroll_frame_clean: bool = false,
};

/// P0b 护栏：帧耗时统计（A9 的度量物）。仅当 FOCUSZ_FRAME_STATS=<file> 时启用，
/// 未启用时 record() 只有一次 bool 检查。退出时写一行分位数，供重构前后对比
/// —— --bench 只覆盖 Buffer 操作，不含渲染路径，不能当性能判据。
pub const FrameStats = struct {
    enabled: bool = false,
    path: [260]u16 = @splat(0),
    path_len: usize = 0,
    samples: [8192]u64 = @splat(0), // 每帧 paint() 的 QPC 耗时
    count: usize = 0,
    overflow: usize = 0,

    pub fn init(self: *FrameStats) void {
        var buf: [260]u16 = @splat(0);
        const n = platform.readEnv(std.unicode.utf8ToUtf16LeStringLiteral("FOCUSZ_FRAME_STATS"), &buf);
        if (n == 0) return;
        self.path = buf;
        self.path_len = n;
        self.enabled = true;
    }

    pub fn record(self: *FrameStats, ticks: u64) void {
        if (!self.enabled) return;
        if (self.count < self.samples.len) {
            self.samples[self.count] = ticks;
            self.count += 1;
        } else {
            self.overflow += 1;
        }
    }

    /// 退出路径调用：排序后写 p50/p95/max（毫秒）。
    pub fn dump(self: *FrameStats, freq: u64) void {
        if (!self.enabled or self.count == 0 or freq == 0) return;
        const slice = self.samples[0..self.count];
        std.mem.sort(u64, slice, {}, std.sort.asc(u64));
        const ms = struct {
            fn f(ticks: u64, fr: u64) f64 {
                return @as(f64, @floatFromInt(ticks)) * 1000.0 / @as(f64, @floatFromInt(fr));
            }
        }.f;
        const p50 = slice[(slice.len - 1) * 50 / 100];
        const p95 = slice[(slice.len - 1) * 95 / 100];
        const mx = slice[slice.len - 1];
        var line_buf: [256]u8 = undefined;
        const line = std.fmt.bufPrint(&line_buf, "frames={d} overflow={d} p50={d:.2}ms p95={d:.2}ms max={d:.2}ms\r\n", .{
            self.count, self.overflow, ms(p50, freq), ms(p95, freq), ms(mx, freq),
        }) catch return;
        var wbuf: [260:0]u16 = @splat(0);
        @memcpy(wbuf[0..self.path_len], self.path[0..self.path_len]);
        _ = platform.writeFile(&wbuf, line);
    }
};

/// Request a full repaint of the window (state changed: no shifting old
/// pixels). Lives on the state root so widgets (overlay/dialog) can request
/// repaints WITHOUT importing the painter (paint/overlay 单向化, A5).
pub fn invalidate(a: *App, hwnd: w.HWND) void {
    a.painter.scroll_frame_clean = false;
    a.painter.need_full = true;
    a.painter.invalidated = true;
    a.window.redraw_requested = true;
    platform.invalidate(.{ .handle = hwnd });
}

/// invalidate + SYNCHRONOUS present. For state the user must see the instant
/// it arms (the quit confirm): the queued WM_PAINT an ordinary invalidate
/// relies on can sit behind caption-button tracking on the real X-button
/// path, and the first quit attempt then showed nothing (user report
/// 2026-09-22). UpdateWindow dispatches WM_PAINT directly, bypassing the
/// queue.
pub fn invalidateNow(a: *App, hwnd: w.HWND) void {
    invalidate(a, hwnd);
    platform.updateWindow(.{ .handle = hwnd });
    platform.trace("invalidateNow: done", .{});
}

/// Only the scroll position changed — allow the incremental scroll path.
pub fn invalidateScroll(a: *App, hwnd: w.HWND) void {
    a.window.redraw_requested = true;
    if (a.painter.invalidated and a.painter.need_full) return; // a full repaint already covers it
    if (a.overlay.kind != .none) { // in-window overlay sits over the pane area
        invalidate(a, hwnd);
        return;
    }
    a.painter.inc_pending = .scroll; // scroll supersedes a pending scrollbar-only
    a.painter.invalidated = true;
    platform.invalidate(.{ .handle = hwnd });
}

/// Only scrollbar visuals changed (thumb position/opacity during fade).
pub fn invalidateScrollbar(a: *App, hwnd: w.HWND) void {
    a.window.redraw_requested = true;
    if (a.painter.invalidated) return; // a full repaint or scroll already covers it
    if (a.workspace.editor.viewport.scroll_px != a.painter.last_painted_px) { // content still needs to catch up
        a.painter.inc_pending = .scroll;
    } else {
        a.painter.inc_pending = .scrollbar_only;
    }
    a.painter.invalidated = true;
    platform.invalidate(.{ .handle = hwnd });
}

/// Take the overlay down (pure state reset). Lives on the state root so the
/// editor manager can close it without importing the overlay widget
/// (breaks the last behavioral edge of the overlay↔editor_manager
/// 互环, fixes-acceptance §六-4).
pub fn closeOverlay(a: *App) void {
    a.overlay.kind = .none;
    a.overlay.len = 0;
}

/// Which confirm dialog is armed (pure state read — the one shared copy;
/// paint and the dialog orchestration both carried identical clones,
/// rectification re-review DRY note on paint.zig).
pub fn activeDialog(a: *const App) confirm_mod.ActiveDialog {
    // save_conflict outranks quit: it arms DURING a quit's save-all pass,
    // and the user must answer the more immediate question first — after it
    // closes the still-armed quit dialog takes the keyboard back.
    if (a.save_conflict.isActive()) return .save_conflict;
    if (a.quit_confirm.isActive()) return .quit;
    if (a.confirm.isActive()) return .close;
    return .none;
}

/// The armed dialog's button table, or null when none is armed.
pub fn activeButtons(a: *const App) ?[]const confirm_mod.Button {
    return switch (activeDialog(a)) {
        .save_conflict => confirm_mod.SaveConflictDetails.buttons(),
        .quit => confirm_mod.QuitDetails.buttons(),
        .close => confirm_mod.CloseDetails.buttons(),
        .none => null,
    };
}

/// Theme list + live-preview bookkeeping (choose_theme palette).
pub const Themes = struct {
    list: [][]u8 = &.{}, // full .focus-theme paths
    previewing: bool = false,
    before_preview: theme_mod.Theme = undefined,
};

/// Async large-file loader: the thread fills `content` (page_allocator) and
/// posts WM_APP_LOAD_DONE; the UI thread swaps it into the manager.
pub const AsyncLoader = struct {
    thread: ?std.Thread = null,
    done: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    path: [1024:0]u16 = @splat(0),
    content: ?[]u8 = null, // allocated with page_allocator in the thread
    encoding: file_io.Encoding = .utf8, // detected by the thread pre-conversion
};

pub const cursor_history = 256;
pub const closed_max = 16;

pub const App = struct {
    /// The process-wide allocator (main's GPA). Subsystems (search cache,
    /// theme list, build output, heap line buffers) allocate through the
    /// App, not through the active Editor, so their lifetime is decoupled
    /// from buffer switches.
    allocator: std.mem.Allocator = undefined,
    renderer: render.Renderer = .{},
    theme: theme_mod.Theme = theme_mod.Theme.default(),

    workspace: Workspace = .{},
    viewport: Viewport = .{},
    layout: PaneLayout = .{},
    window: WindowChrome = .{},
    overlay: Overlay = .{},
    search: Search = .{},
    build: BuildPanel = .{},
    /// Live build thread + its shared work struct (focus: Thread_Group(1) +
    /// running_process). Valid only while a command runs.
    build_work: ?*build.ThreadWork = null,
    build_thread: ?std.Thread = null,
    /// [[build commands]] from focus-config, owned (strings freed on exit).
    build_commands: []build.BuildCommandCfg = &.{},
    painter: Painter = .{},
    /// P2a: event table (shadow mode - collected by wndProc, dispatched in P2b).
    input: input_mod.Input = .{},
    frames: FrameStats = .{},
    themes: Themes = .{},
    loader: AsyncLoader = .{},
    /// Directory watchers for the open files' folders (report step #6):
    /// bounded small — distinct dirs of open files usually 1-3.
    dir_watchers: std.ArrayList(*platform.DirWatcher) = .empty,
    /// LSP (lsp/manager.zig): server pool, one per (language, root).
    lsp_servers: std.ArrayList(lsp_types.Server) = .empty,
    /// Config-declared [lsp.*] definitions (loadConfig owns the strings and
    /// rewrites this fixed table; pointers into it stay stable between loads).
    lsp_cfg_defs: [8]lsp_types.Definition = undefined,
    lsp_cfg_count: usize = 0,
    /// Per-def ext slices live HERE (a loop-local stack array made the
    /// table's exts dangle — multi-language review P0) and the owned ext
    /// strings to free on reload.
    lsp_cfg_exts: [8][8][]u8 = @splat(@splat(&.{})),
    lsp_cfg_owned: [8][4][]u8 = @splat(@splat(&.{})),
    /// Debounced didChange payload (the newest text of the last edited TS file).
    lsp_pending_buf: std.ArrayList(u8) = .empty,
    lsp_pending_path: [1024]u8 = @splat(0),
    lsp_pending_path_len: usize = 0,
    lsp_pending_at: u64 = 0,
    /// Latest diagnostics per file (drained from the client by manager.tick).
    lsp_diag_paths: [4][2048]u8 = @splat(@splat(0)),
    lsp_diag_diags: [4]@import("lsp/client.zig").DocDiags = undefined,
    lsp_diag_count: usize = 0,
    /// Hover request serial in flight (stale answers dropped at drain).
    lsp_hover_serial: u64 = 0,
    /// Per-App LSP request serial sources, kind-tagged by band:
    /// hover 1001..1999, definition 2001..2999, completion 3001..3999.
    lsp_hover_serial_src: u64 = 1000,
    lsp_def_serial_src: u64 = 2000,
    lsp_compl_serial_src: u64 = 3000,
    /// Completion popup state (report: auto-complete). Items are
    /// FILTERED views of the client's label list; arena owns label bytes.
    compl_open: bool = false,
    compl_labels: [256][]const u8 = @splat(&.{}),
    compl_count: usize = 0,
    compl_sel: usize = 0,
    compl_arena: []u8 = &.{},
    compl_request_serial: u64 = 0,
    /// Absolute path of the file the in-flight completion belongs to
    /// (review 2026-11-04 P1: late answers must not cross files).
    compl_path: [2048]u8 = @splat(0),
    compl_path_len: usize = 0,
    /// Empty-completion retry state (tsserver semantic warmup takes seconds
    /// after didOpen; the first responses are legitimately empty).
    compl_retries: u8 = 0,
    compl_retry_at: u64 = 0,
    /// Definition request in flight (serial only — answers are consumed
    /// directly in tick; the old answer-mirror fields below were dead code,
    /// review 2026-11-04 P2, removed).
    lsp_def_req: u64 = 0,
    palette: palette_mod.Palette = .{},
    projects: project_types.ProjectRegistry = .{},
    notify: notify_mod.Notify = .{},

    /// Key tables + chord state (P2b-2). Owns the user [[keymap]] bindings from
    /// focus-config (consulted BEFORE the hard-coded focus defaults, focus's
    /// first-match-wins) and the [[build commands]] key_binding entries.
    keymap: keymap_mod.Keymap = .{},
    /// Close-unsaved-changes confirm dialog (P4: the generic confirm widget
    /// owns the answer state; OverlayKind.confirm is its painted form).
    confirm: confirm_mod.CloseDialog = .{},
    /// Quit-unsaved-changes variant: same generic widget, its own answer
    /// state, shown by dialog.requestQuit when any buffer is dirty
    /// (adversarial review r2, P0-6: neither exit path asked before).
    quit_confirm: confirm_mod.QuitDialog = .{},
    /// Save-conflict variant: armed when a save would replace a file that
    /// changed on disk since it was loaded (rectification re-review #11).
    save_conflict: confirm_mod.SaveConflictDialog = .{},
    /// The slot the armed save-conflict belongs to: the quit save-all loop
    /// restores the ORIGINAL active slot afterwards, so the Overwrite answer
    /// must target this index — not whatever is active when answered
    /// (fixes-recheck P2 #4: the wrong-slot overwrite ping-ponged forever
    /// and could clobber a THIRD file's external changes).
    save_conflict_slot: usize = 0,
    /// A quit is waiting on the quit_confirm answer (drawn as the confirm
    /// overlay with the quit wording, withdrawn by Cancel).
    quit_pending: bool = false,
    /// Deferred action queue (focus deferred_actions.jai, report step #1):
    /// re-run from the front each frame at the tail of drainInputFrame; a
    /// modal dialog parks the front action via the ticket below.
    deferred: std.ArrayList(DeferredAction) = .empty,
    deferred_next_id: u64 = 1,
    /// Crash safety net throttle (report step #8): qpcNow() stamp of the
    /// last periodic session save; 0 = never (save immediately when a
    /// dirty buffer first appears).
    session_last_save: u64 = 0,
    /// The dialog parked on a deferred action (ticket protocol): its answer
    /// is only RECORDED by the dialog glue; the parked action consumes it on
    /// re-entry. 0 = no ticket (dialog answers take their legacy paths).
    deferred_ticket: u64 = 0,
    deferred_ticket_dialog: confirm_mod.ActiveDialog = .none,
    /// Re-entrancy latch (deferred.zig): true while execute() walks the
    /// queue; requestQuit arriving in that window (nested Save-As message
    /// pump) latches quit_requested instead of mutating the live queue.
    deferred_executing: bool = false,
    quit_requested: bool = false,
    /// Confirm-dialog button under the pointer (index into the active
    /// dialog's buttons; maxInt = none). Tracked by dialog.handleEvent's
    /// mouse_move so drawConfirmDialog can lift the hovered button - focus
    /// draw_button's is_hovering_over state.
    confirm_hover: usize = std.math.maxInt(usize),
    /// QPC frequency is constant; cache it (avoids a syscall per frame).
    qpc_freq: u64 = 0,
    clipboard_meta: ClipboardMeta = .{},

    pub const ClipboardMeta = struct {
        last_copy_text: []u8 = &.{},
        last_copy_segments: [][]u8 = &.{},
        last_copy_whole_line: bool = false,

        pub fn deinit(self: *ClipboardMeta, alloc: std.mem.Allocator) void {
            if (self.last_copy_text.len > 0) alloc.free(self.last_copy_text);
            for (self.last_copy_segments) |seg| alloc.free(seg);
            if (self.last_copy_segments.len > 0) alloc.free(self.last_copy_segments);
            self.* = .{};
        }
    };

    pub fn nextLspHoverSerial(self: *App) u64 {
        self.lsp_hover_serial_src += 1;
        if (self.lsp_hover_serial_src >= 2000) self.lsp_hover_serial_src = 1001;
        return self.lsp_hover_serial_src;
    }

    pub fn nextLspDefSerial(self: *App) u64 {
        self.lsp_def_serial_src += 1;
        if (self.lsp_def_serial_src >= 3000) self.lsp_def_serial_src = 2001;
        return self.lsp_def_serial_src;
    }

    pub fn nextLspComplSerial(self: *App) u64 {
        self.lsp_compl_serial_src += 1;
        if (self.lsp_compl_serial_src >= 4000) self.lsp_compl_serial_src = 3001;
        return self.lsp_compl_serial_src;
    }

    pub fn tab_size_spaces(self: *const App) []const u8 {
        return switch (self.painter.tab_size) {
            1 => " ",
            2 => "  ",
            3 => "   ",
            8 => "        ",
            else => "    ",
        };
    }
};
