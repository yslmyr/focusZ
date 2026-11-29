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
const types = @import("palette/types.zig");
const win = @import("palette/win.zig");
const draw = @import("palette/draw.zig");
const filter = @import("palette/filter.zig");

pub const SearchFileKind = types.SearchFileKind;
pub const Mode = types.Mode;
pub const ProjectItem = types.ProjectItem;
pub const SearchResult = types.SearchResult;
pub const max_results = types.max_results;

pub const Palette = struct {
    // A6 split + Wave 2 DAG: window lifecycle (win), painting (draw) and
    // filtering (filter) live in palette/*.zig as generic fns on `anytype`
    // (importing only palette/types.zig, never palette.zig back), wired in
    // as decl aliases (self.method() resolves identically).
    // --- win ---
    pub const inputCaretPos = win.inputCaretPos;
    pub const syncIme = win.syncIme;
    pub const create = win.create;
    pub const open = win.open;
    pub const close = win.close;
    pub const drainInput = win.drainInput;
    pub const invalidate = win.invalidate;
    pub const toggleSearchOption = win.toggleSearchOption;
    pub const clientSize = win.clientSize;
    pub const rowAt = win.rowAt;
    pub const updateHoverFromY = win.updateHoverFromY;
    pub const wheelScroll = win.wheelScroll;
    pub const onFilesUpdated = win.onFilesUpdated;
    pub fn paletteProc(h: w.HWND, msg: u32, wparam: w.WPARAM, lparam: w.LPARAM) callconv(.winapi) w.LRESULT {
        return win.paletteProcImpl(Palette, h, msg, wparam, lparam);
    }
    pub const proc = win.proc;
    // --- draw ---
    pub const promptText = draw.promptText;
    pub const rowHeight = draw.rowHeight;
    pub const contentInset = draw.contentInset;
    pub const paint = draw.paint;
    pub const pathTail = draw.pathTail;
    // --- filter ---
    pub const invalidateFilterCache = filter.invalidateFilterCache;
    pub const previewSelected = filter.previewSelected;
    pub const matchCount = filter.matchCount;
    pub const itemCount = filter.itemCount;
    pub const nthCommand = filter.nthCommand;
    pub const nthFile = filter.nthFile;
    pub const nthProject = filter.nthProject;
    pub const nthTheme = filter.nthTheme;
    pub const nthLanguage = filter.nthLanguage;
    pub const nthUiLang = filter.nthUiLang;
    pub const nthUiLangSetting = filter.nthUiLangSetting;
    pub const rankInsert = filter.rankInsert;
    pub const filteredCommands = filter.filteredCommands;
    pub const filteredFiles = filter.filteredFiles;
    pub const fileDisplay = filter.fileDisplay;
    pub const filteredProjects = filter.filteredProjects;
    pub const effectiveCaseSensitive = filter.effectiveCaseSensitive;
    pub const rerunSearch = filter.rerunSearch;
    pub const commit = filter.commit;
    pub const onInputChanged = filter.onInputChanged;
    pub const backspace = filter.backspace;
    pub const paste = filter.paste;
    pub const clampScroll = filter.clampScroll;
    pub const applyAction = filter.applyAction;
    pub const moveSelect = filter.moveSelect;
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
    refresh_search_cache: ?*const fn (h: *anyopaque) void = null,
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

    pub const list_cap = types.list_cap;
    pub const shadow_margin = types.shadow_margin;
    pub const shadow_steps = types.shadow_steps;
    pub const shadow_peak_alpha = types.shadow_peak_alpha;
    pub const content_radius = types.content_radius;
};

test "palette .files strips root/prefix, supports O(1) empty filter, and caps matchCount" {
    const t = std.testing;
    const alloc = t.allocator;

    var pal_local: Palette = .{};
    pal_local.mode = .files;
    pal_local.file_list_root = "G:\\JingQi\\Code\\Tools\\";

    try t.expectEqualStrings("src\\main.zig", pal_local.fileDisplay("\\\\?\\g:\\jingqi\\code\\tools\\src\\main.zig"));
    try t.expectEqualStrings("D:\\other\\a.txt", pal_local.fileDisplay("D:\\other\\a.txt"));

    var files: [max_results + 20][]const u8 = undefined;
    var owned: [max_results + 20][]u8 = undefined;
    for (0..files.len) |i| {
        owned[i] = try std.fmt.allocPrint(alloc, "G:\\JingQi\\Code\\Tools\\src\\f_{d}.zig", .{i});
        files[i] = owned[i];
    }
    defer for (owned) |o| alloc.free(o);

    pal_local.file_list = &files;
    pal_local.text_len = 0;

    try t.expectEqual(@as(usize, max_results), pal_local.matchCount());
    try t.expectEqual(@as(usize, files.len), pal_local.itemCount());

    var out: [64][]const u8 = undefined;
    try t.expectEqual(@as(usize, 64), pal_local.filteredFiles(&out));
    try t.expectEqualStrings(files[0], out[0]);
    try t.expectEqualStrings(files[63], out[63]);
}

test "palette filter cache avoids redundant rebuilds across paint/hover/wheel queries and invalidates on edits" {
    const t = std.testing;
    const alloc = t.allocator;

    var files: [400][]const u8 = undefined;
    var owned: [400][]u8 = undefined;
    for (0..files.len) |i| {
        owned[i] = try std.fmt.allocPrint(alloc, "C:\\repo\\src\\mod_{d}.zig", .{i});
        files[i] = owned[i];
    }
    defer for (owned) |o| alloc.free(o);

    var pal_local: Palette = .{};
    pal_local.mode = .files;
    pal_local.file_list_root = "C:\\repo\\";
    pal_local.file_list = &files;
    @memcpy(pal_local.text_buf[0..5], "mod_4");
    pal_local.text_len = 5;

    // First query builds the cache once.
    const c1 = pal_local.matchCount();
    try t.expect(c1 > 0);
    const rebuilds_after_first = pal_local.filter_cache_rebuilds;
    try t.expectEqual(@as(usize, 1), rebuilds_after_first);

    // Repeated matchCount / itemCount / filteredFiles / nthFile read from cache in O(1).
    try t.expectEqual(c1, pal_local.matchCount());
    try t.expect(pal_local.itemCount() >= c1);
    var out: [32][]const u8 = undefined;
    const n = pal_local.filteredFiles(&out);
    try t.expectEqual(@min(c1, out.len), n);
    try t.expectEqualStrings(out[0], pal_local.nthFile(0).?);
    try t.expectEqual(rebuilds_after_first, pal_local.filter_cache_rebuilds);

    // Query edit triggers a single rebuild.
    @memcpy(pal_local.text_buf[0..6], "mod_42");
    pal_local.text_len = 6;
    const c2 = pal_local.matchCount();
    try t.expect(c2 > 0 and c2 < c1);
    try t.expectEqual(rebuilds_after_first + 1, pal_local.filter_cache_rebuilds);

    // Theme mode caches across repeated nthTheme lookups (WM_PAINT row loop).
    const themes = [_][]const u8{ "C:\\t\\dark.focus-theme", "C:\\t\\light.focus-theme", "C:\\t\\solar.focus-theme" };
    pal_local.mode = .themes;
    pal_local.theme_list = &themes;
    pal_local.text_len = 0;
    try t.expectEqualStrings(themes[0], pal_local.nthTheme(0).?);
    const theme_rebuilds = pal_local.filter_cache_rebuilds;
    try t.expectEqualStrings(themes[1], pal_local.nthTheme(1).?);
    try t.expectEqualStrings(themes[2], pal_local.nthTheme(2).?);
    try t.expectEqual(@as(usize, 3), pal_local.matchCount());
    try t.expectEqual(theme_rebuilds, pal_local.filter_cache_rebuilds);
}

test "palette .search commit skips duplicate close when on_search_pick already closed via focus loss (P2-19)" {
    const t = std.testing;
    const Ctx = struct {
        pal: *Palette = undefined,
        close_calls: usize = 0,
        pick_closes: bool = true,
        fn onPick(h: *anyopaque, _: SearchResult) void {
            const self: *@This() = @ptrCast(@alignCast(h));
            if (self.pick_closes) self.pal.close(false);
        }
        fn onClose(h: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(h));
            self.close_calls += 1;
        }
    };

    var p: Palette = .{};
    var ctx: Ctx = .{ .pal = &p };
    p.host = &ctx;
    p.mode = .search;
    p.visible = true;
    p.results[0] = .{ .file = "a.zig", .line = 1, .text = "hi" };
    p.result_count = 1;
    p.on_search_pick = Ctx.onPick;
    p.on_close = Ctx.onClose;

    p.commit();
    try t.expect(!p.visible);
    try t.expectEqual(@as(usize, 1), ctx.close_calls);

    // If on_search_pick did NOT close the palette, commit still closes it once.
    ctx.close_calls = 0;
    ctx.pick_closes = false;
    p.visible = true;
    p.commit();
    try t.expect(!p.visible);
    try t.expectEqual(@as(usize, 1), ctx.close_calls);
}

test "palette onInputChanged unifies refresh, theme preview, and search cache hook (P3-5)" {
    const t = std.testing;
    const Ctx = struct {
        refresh_calls: usize = 0,
        search_calls: usize = 0,
        preview_path: []const u8 = "",
        fn refreshCache(h: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(h));
            self.refresh_calls += 1;
        }
        fn runSearch(
            h: *anyopaque,
            _: []const u8,
            _: bool,
            _: bool,
            _: bool,
            _: *[max_results]SearchResult,
            total_matches: *usize,
        ) usize {
            const self: *@This() = @ptrCast(@alignCast(h));
            self.search_calls += 1;
            total_matches.* = 0;
            return 0;
        }
        fn previewTheme(h: *anyopaque, path: []const u8) void {
            const self: *@This() = @ptrCast(@alignCast(h));
            self.preview_path = path;
        }
    };

    var ctx: Ctx = .{};
    var p: Palette = .{};
    p.host = &ctx;
    p.refresh_search_cache = Ctx.refreshCache;
    p.run_search = Ctx.runSearch;
    p.on_theme_preview = Ctx.previewTheme;

    // .search mode: backspace -> onInputChanged resets selection/scroll and runs refresh+search hooks
    p.mode = .search;
    @memcpy(p.text_buf[0..3], "abc");
    p.text_len = 3;
    p.select_idx = 4;
    p.scroll = 2;
    p.filter_cache_valid = true;
    p.backspace();
    try t.expectEqualStrings("ab", p.text_buf[0..p.text_len]);
    try t.expectEqual(@as(usize, 0), p.select_idx);
    try t.expectEqual(@as(usize, 0), p.scroll);
    try t.expect(!p.filter_cache_valid);
    try t.expectEqual(@as(usize, 1), ctx.refresh_calls);
    try t.expectEqual(@as(usize, 1), ctx.search_calls);

    // .themes mode: onInputChanged resets selection/scroll, invalidates cache, and previews first match
    const themes = [_][]const u8{ "C:\\t\\dark.focus-theme", "C:\\t\\solar.focus-theme" };
    p.mode = .themes;
    p.theme_list = &themes;
    @memcpy(p.text_buf[0..5], "solar");
    p.text_len = 5;
    p.select_idx = 1;
    p.scroll = 1;
    p.onInputChanged();
    try t.expectEqual(@as(usize, 0), p.select_idx);
    try t.expectEqual(@as(usize, 0), p.scroll);
    try t.expectEqualStrings(themes[1], ctx.preview_path);
}
