// Floating command palette window (mimics focus's separate commands widget).
// A WS_POPUP child-of-owner window with its own wndProc, double-buffered
// GDI+ rendering, keyboard-driven filtering. Hosts three modes:
//.commands — run a command (Alt+X)
//.files — fuzzy-open a file (Ctrl+P)
//.search — workspace text search with jump-to-result (Ctrl+Shift+F)
//
// Search follows focus's finder model: live (re-runs as you type),
// smart case sensitivity (Alt-C to override), whole-word matching (Alt-W),
// page/wrap navigation, and searches run against a preloaded in-memory
// snapshot of the workspace instead of re-reading files per keystroke.
const std = @import("std");
const w = @import("c.zig").w;
const render = @import("render.zig");
const commands = @import("commands.zig");
const wchar = @import("wchar.zig");
const input_mod = @import("input/input.zig");
const keymap_mod = @import("input/keymap.zig");
const SearchFileKind = @import("app.zig").SearchFileKind;

pub const Mode = enum { commands, files, search, projects, projects_delete, themes, languages, ui_langs };

pub const ProjectItem = struct {
    name: []const u8,
    path: []const u8,
    active: bool = false,
};

pub const SearchResult = struct {
    file: []const u8, // borrowed from main's file list (persists)
    line: usize, // 1-based
    text: []const u8, // borrowed from main's search arena
    /// file = open the path; build = show the build panel (report step #4).
    /// Copied from SearchFile.kind — checked AFTER the palette closed, so a
    /// flag beats a string compare on possibly-freed bytes.
    kind: SearchFileKind = .file,
};

pub const max_results = 256;

pub const Palette = struct {
    // A6 split: window lifecycle (win), painting (draw) and filtering
    // (filter) live in palette/*.zig as plain fns on Palette, wired in as
    // decl aliases (self.method() resolves identically).
    // --- win ---
    pub const inputCaretPos = @import("palette/win.zig").inputCaretPos;
    pub const syncIme = @import("palette/win.zig").syncIme;
    pub const create = @import("palette/win.zig").create;
    pub const open = @import("palette/win.zig").open;
    pub const close = @import("palette/win.zig").close;
    pub const drainInput = @import("palette/win.zig").drainInput;
    pub const invalidate = @import("palette/win.zig").invalidate;
    pub const toggleSearchOption = @import("palette/win.zig").toggleSearchOption;
    pub const clientSize = @import("palette/win.zig").clientSize;
    pub const rowAt = @import("palette/win.zig").rowAt;
    pub const updateHoverFromY = @import("palette/win.zig").updateHoverFromY;
    pub const wheelScroll = @import("palette/win.zig").wheelScroll;
    pub const onFilesUpdated = @import("palette/win.zig").onFilesUpdated;
    pub const paletteProc = @import("palette/win.zig").paletteProc;
    pub const proc = @import("palette/win.zig").proc;
    // --- draw ---
    pub const promptText = @import("palette/draw.zig").promptText;
    pub const rowHeight = @import("palette/draw.zig").rowHeight;
    pub const contentInset = @import("palette/draw.zig").contentInset;
    pub const paint = @import("palette/draw.zig").paint;
    pub const pathTail = @import("palette/draw.zig").pathTail;
    // --- filter ---
    pub const invalidateFilterCache = @import("palette/filter.zig").invalidateFilterCache;
    pub const previewSelected = @import("palette/filter.zig").previewSelected;
    pub const matchCount = @import("palette/filter.zig").matchCount;
    pub const itemCount = @import("palette/filter.zig").itemCount;
    pub const nthCommand = @import("palette/filter.zig").nthCommand;
    pub const nthFile = @import("palette/filter.zig").nthFile;
    pub const nthProject = @import("palette/filter.zig").nthProject;
    pub const nthTheme = @import("palette/filter.zig").nthTheme;
    pub const nthLanguage = @import("palette/filter.zig").nthLanguage;
    pub const nthUiLang = @import("palette/filter.zig").nthUiLang;
    pub const nthUiLangSetting = @import("palette/filter.zig").nthUiLangSetting;
    pub const rankInsert = @import("palette/filter.zig").rankInsert;
    pub const filteredCommands = @import("palette/filter.zig").filteredCommands;
    pub const filteredFiles = @import("palette/filter.zig").filteredFiles;
    pub const fileDisplay = @import("palette/filter.zig").fileDisplay;
    pub const filteredProjects = @import("palette/filter.zig").filteredProjects;
    pub const effectiveCaseSensitive = @import("palette/filter.zig").effectiveCaseSensitive;
    pub const rerunSearch = @import("palette/filter.zig").rerunSearch;
    pub const commit = @import("palette/filter.zig").commit;
    pub const backspace = @import("palette/filter.zig").backspace;
    pub const paste = @import("palette/filter.zig").paste;
    pub const clampScroll = @import("palette/filter.zig").clampScroll;
    pub const applyAction = @import("palette/filter.zig").applyAction;
    pub const moveSelect = @import("palette/filter.zig").moveSelect;
    /// WM_CHAR splits astral characters (emoji, CJK ext-B) into two surrogate
    /// messages; this combiner reassembles them so palette input handles the
    /// full range like the main editor does instead of dropping both halves.
    char_combiner: wchar.SurrogateCombiner = .{},

    /// P4: the palette's own frame table + key table. Its window is a separate
    /// OS window, so its messages never share the main window's frame; the proc
    /// collects them here and drains them immediately (message == frame for
    /// this window). The key table is the palette SCOPE default table
    /// (Esc/Enter/Backspace/Up/Down/PgUp/PgDn/Tab + Alt-C/W/R); character input
    /// and Ctrl+V stay hand-handled below, exactly as before.
    input: input_mod.Input = .{},
    keymap: keymap_mod.Keymap = .{},

    /// Own GDI+ renderer. UpdateLayeredWindow composites a 32bpp
    /// premultiplied DIB, and this renderer's D2D path (device context +
    /// frame bitmap) does not land on such a DIB — GDI+ draws into it
    /// directly. D2D COULD drive a layered window (a DC render target on
    /// the DIB's memory DC, a bitmap copy, or DirectComposition), but for
    /// a <=16-row surface none of those pays for a third target shape:
    /// GDI+ is the minimal path here, with cjk_font covering its lack of
    /// automatic font fallback.
    renderer: render.Renderer = .{},
    owner: w.HWND = null,
    hwnd: w.HWND = null,
    visible: bool = false,
    mode: Mode = .commands,

    /// Host context + callbacks (architecture review 2026-09-26, A5): the
    /// palette no longer imports app.zig — the host is an opaque pointer the
    /// callbacks cast back (main.zig keeps the typed wrappers), and the one
    /// resource the palette itself needs (its allocator) is stored directly.
    host: *anyopaque = undefined, // set by self.create()
    allocator: std.mem.Allocator = undefined,
    /// Guard for the editing paths (paste allocates through `allocator`):
    /// a bare `Palette{}` has it undefined until create()/test wiring.
    created: bool = false,
    on_command: ?*const fn (h: *anyopaque, cmd: commands.Command) void = null,
    on_file: ?*const fn (h: *anyopaque, path: []const u8) void = null,
    run_search: ?*const fn (
        h: *anyopaque,
        query: []const u8,
        case_sensitive: bool,
        whole_word: bool,
        regex: bool,
        out: *[max_results]SearchResult,
        total_matches: *usize,
    ) usize = null,
    on_search_pick: ?*const fn (h: *anyopaque, res: SearchResult) void = null,
    on_close: ?*const fn (h: *anyopaque) void = null, // main frees the search cache
    project_list: []const ProjectItem = &.{}, // registered project entries
    on_project: ?*const fn (h: *anyopaque, dir: []const u8) void = null,
    on_project_delete: ?*const fn (h: *anyopaque, dir: []const u8) void = null,
    file_list: []const []const u8 = &.{},
    file_list_root: []const u8 = &.{},
    files_loading: bool = false,
    theme_list: []const []const u8 = &.{}, // full paths; the name is shown
    on_theme: ?*const fn (h: *anyopaque, path: []const u8) void = null,
    /// Live preview: called whenever the theme selection moves (keyboard,
    /// typing a filter, or a click). The host applies the theme immediately;
    /// it must remember the pre-open theme so on_theme_cancel can put it back.
    on_theme_preview: ?*const fn (h: *anyopaque, path: []const u8) void = null,
    /// Palette closed without committing a theme (Esc, focus loss, empty
    /// list): the host restores the theme that was active before the list
    /// opened.
    on_theme_cancel: ?*const fn (h: *anyopaque) void = null,
    on_language: ?*const fn (h: *anyopaque, name: []const u8) void = null,
    on_ui_lang: ?*const fn (h: *anyopaque, setting: @import("i18n.zig").Setting) void = null,

    text_buf: [256]u8 = undefined,
    text_len: usize = 0,
    select_idx: usize = 0,
    results: [max_results]SearchResult = undefined,
    result_count: usize = 0,
    total_matches: usize = 0,
    scroll: usize = 0,
    // mouse interaction (focus dialog: hover highlights, press selects,
    // release over the same row commits)
    hover_idx: ?usize = null,
    press_idx: ?usize = null,
    // true while self.commit() runs, so self.close() knows a theme was accepted and
    // must NOT fire on_theme_cancel (which would undo the selection).
    theme_committing: bool = false,
    last_mouse_x: i32 = -1,
    last_mouse_y: i32 = -1,
    tracking_leave: bool = false,

    // search options (focus: Alt-C / Alt-W toggles, smart case by default)
    case_override: ?bool = null, // null = smart (sensitive iff needle has uppercase)
    whole_word: bool = false,
    regex_search: bool = false,

    // Filter/rank cache (P1-6): rebuilt only when mode, query, UI language,
    // or backing list changes; WM_PAINT / WM_MOUSEMOVE / wheelScroll read O(1).
    filter_cache_valid: bool = false,
    filter_cache_mode: Mode = .commands,
    filter_cache_lang: @import("i18n.zig").Lang = .en,
    filter_cache_query: [256]u8 = undefined,
    filter_cache_query_len: usize = 0,
    filter_cache_query_hash: u64 = 0,
    filter_cache_file_ptr: usize = 0,
    filter_cache_file_len: usize = 0,
    filter_cache_file_root_ptr: usize = 0,
    filter_cache_file_root_len: usize = 0,
    filter_cache_theme_ptr: usize = 0,
    filter_cache_theme_len: usize = 0,
    filter_cache_proj_ptr: usize = 0,
    filter_cache_proj_len: usize = 0,
    filter_cache_indices: [max_results]u32 = undefined,
    filter_cache_count: usize = 0,
    filter_cache_total: usize = 0,
    filter_cache_rebuilds: usize = 0,

    pub const list_cap: usize = 12; // self.visible rows

    /// Soft-shadow parameters (focus draws its dialogs with a shader-soft
    /// SHADOW_DARK shadow ~2 chars wide; GDI+ has no blur, so the shadow is
    /// approximated with stacked low-alpha rounded rects inside this margin).
    pub const shadow_margin: f32 = 18.0; // px @96dpi on every side of the content
    pub const shadow_steps: usize = 12; // gradient bands from outer edge to content
    /// Alpha of the INNERMOST band; the bands stack (SourceOver), so the
    /// cumulative shadow density at the content edge is ~4.5x this value
    /// (~50%, focus's SHADOW_DARK).
    pub const shadow_peak_alpha: u32 = 0x1C;
    pub const content_radius: f32 = 8.0; // panel corner radius @96dpi

};
