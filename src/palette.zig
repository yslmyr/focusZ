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
const platform = @import("platform/mod.zig");
const render = @import("render.zig");
const paint_mod = @import("paint.zig");
const commands = @import("commands.zig");
const wchar = @import("wchar.zig");
const app_mod = @import("app.zig");
const input_mod = @import("input/input.zig");
const keymap_mod = @import("input/keymap.zig");
const commands_mod = @import("commands.zig");

const App = app_mod.App;

pub const Mode = enum { commands, files, search, projects, themes, languages };

pub const SearchResult = struct {
    file: []const u8, // borrowed from main's file list (persists)
    line: usize, // 1-based
    text: []const u8, // borrowed from main's search arena
};

pub const max_results = 256;

pub const Palette = struct {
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

    /// Own GDI+ renderer. The palette paints into its own 32bpp DIB and hands it
    /// to UpdateLayeredWindow, which a D2D-backed renderer cannot do (it draws
    /// through its device context and has no GDI+ Graphics), so this one is
    /// never upgraded to D2D.
    renderer: render.Renderer = .{},
    owner: w.HWND = null,
    hwnd: w.HWND = null,
    visible: bool = false,
    mode: Mode = .commands,

    /// Host callbacks: every one receives the App instance, so no
    /// module-level back-pointer exists (the palette owns its manager
    /// reference, like focus's separate commands widget).
    app: *App = undefined, // set by self.create()
    on_command: ?*const fn (a: *App, cmd: commands.Command) void = null,
    on_file: ?*const fn (a: *App, path: []const u8) void = null,
    run_search: ?*const fn (
        a: *App,
        query: []const u8,
        case_sensitive: bool,
        whole_word: bool,
        regex: bool,
        out: *[max_results]SearchResult,
        total_matches: *usize,
    ) usize = null,
    on_search_pick: ?*const fn (a: *App, res: SearchResult) void = null,
    on_close: ?*const fn (a: *App) void = null, // main frees the search cache
    project_list: []const []const u8 = &.{}, // candidate project dirs
    on_project: ?*const fn (a: *App, dir: []const u8) void = null,
    file_list: []const []const u8 = &.{},
    theme_list: []const []const u8 = &.{}, // full paths; the name is shown
    on_theme: ?*const fn (a: *App, path: []const u8) void = null,
    /// Live preview: called whenever the theme selection moves (keyboard,
    /// typing a filter, or a click). The host applies the theme immediately;
    /// it must remember the pre-open theme so on_theme_cancel can put it back.
    on_theme_preview: ?*const fn (a: *App, path: []const u8) void = null,
    /// Palette closed without committing a theme (Esc, focus loss, empty
    /// list): the host restores the theme that was active before the list
    /// opened.
    on_theme_cancel: ?*const fn (a: *App) void = null,
    on_language: ?*const fn (a: *App, name: []const u8) void = null,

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

    const list_cap: usize = 12; // self.visible rows

    /// Soft-shadow parameters (focus draws its dialogs with a shader-soft
    /// SHADOW_DARK shadow ~2 chars wide; GDI+ has no blur, so the shadow is
    /// approximated with stacked low-alpha rounded rects inside this margin).
    const shadow_margin: f32 = 18.0; // px @96dpi on every side of the content
    const shadow_steps: usize = 12; // gradient bands from outer edge to content
    /// Alpha of the INNERMOST band; the bands stack (SourceOver), so the
    /// cumulative shadow density at the content edge is ~4.5x this value
    /// (~50%, focus's SHADOW_DARK).
    const shadow_peak_alpha: u32 = 0x1C;
    const content_radius: f32 = 8.0; // panel corner radius @96dpi

    /// Prompt of the input row (paint draws it, inputCaretPos measures it):
    /// one table, so the caret the IME follows is the caret that is painted.
    fn promptText(self: *const Palette) []const u8 {
        return switch (self.mode) {
            .commands => "\u{276F} ",
            .files => "Open: ",
            .search => "Search: ",
            .projects => "Project: ",
            .themes => "Theme: ",
            .languages => "Language: ",
        };
    }

    /// Client-pixel caret of the input row. The palette is its own top-level
    /// window, so this is the point the IME composition window / candidate list
    /// must be pinned to while the user composes there (the main window's
    /// anchor has nothing to do with this window's coordinates). Same geometry
    /// as paint(): content inset + pad + prompt width + text width.
    pub fn inputCaretPos(self: *Palette) platform.Point {
        const scale = self.renderer.dpi_scale;
        const inset = self.contentInset();
        const pad = 8.0 * scale;
        const ty = (self.rowHeight() - self.renderer.line_height) / 2.0;
        const prompt = self.promptText();
        const text = self.text_buf[0..self.text_len];
        const x = inset + pad + self.renderer.measureText(prompt) +
            (if (text.len > 0) self.renderer.measureText(text) else 0.0);
        return .{
            .x = @intFromFloat(@floor(x)),
            .y = @intFromFloat(@floor(inset + pad + ty)),
        };
    }

    /// Pin the IME to this window's input row (and, on a composition start,
    /// match its font to the palette's). Same platform calls the main window
    /// uses - the palette just has its own coordinates and renderer.
    pub fn syncIme(self: *Palette) void {
        if (self.hwnd == null) return;
        const win = platform.Window{ .handle = self.hwnd };
        const p = self.inputCaretPos();
        platform.setImeCompositionPos(win, p.x, p.y);
        platform.setImeCompositionFont(win, self.renderer.imeFamily(), self.renderer.imeFontHeight());
    }

    /// Selectable row height: one text line plus breathing room top/bottom —
    /// rows at exactly line_height looked cramped for a pointer target.
    fn rowHeight(self: *Palette) f32 {
        return self.renderer.line_height + 12.0 * self.renderer.dpi_scale;
    }

    /// Window-coordinate inset where the opaque panel starts (shadow margin).
    fn contentInset(self: *Palette) f32 {
        return shadow_margin * self.renderer.dpi_scale;
    }

    pub fn create(self: *Palette, a: *App, parent: w.HWND) !void {
        self.app = a;
        self.owner = parent;
        try self.renderer.startup();
        try self.renderer.makeResources(std.unicode.utf8ToUtf16LeStringLiteral("Consolas"), a.theme);

        var class_buf: [64:0]u16 = @splat(0);
        const n = try std.unicode.utf8ToUtf16Le(class_buf[0..], "FocusedPalette");
        class_buf[n] = 0;

        const wc = w.WNDCLASSW{
            .style = w.CS_HREDRAW | w.CS_VREDRAW,
            .lpfnWndProc = paletteProc,
            .hInstance = platform.moduleHandle(),
            .hCursor = platform.loadCursor(32512),
            .lpszClassName = @ptrCast(&class_buf),
            .hbrBackground = null,
            .hIcon = null,
            .cbClsExtra = 0,
            .cbWndExtra = 0,
            .lpszMenuName = null,
        };
        if (platform.registerClass(&wc) == 0) {
            const err = platform.lastError();
            if (err != 1410) return error.Win32Failed;
        }

        self.hwnd = platform.createWindowEx(
            // layered: per-pixel-alpha compositing (UpdateLayeredWindow) lets the
            // palette float on a soft drop shadow above the editor; toolwindow
            // keeps it off the taskbar while staying focusable
            w.WS_EX_TOOLWINDOW | w.WS_EX_LAYERED,
            @ptrCast(&class_buf),
            @ptrCast(&class_buf),
            w.WS_POPUP,
            100,
            100,
            600,
            400,
            self.owner,
            null,
            platform.moduleHandle(),
            self, // lpParam: wndProc stores it as GWLP_USERDATA
        ) orelse return error.Win32Failed;
    }

    /// Show the palette in a mode, positioned under the owner's title bar.
    pub fn open(self: *Palette, m: Mode) void {
        if (self.hwnd == null) return;
        self.mode = m;
        self.theme_committing = false;
        self.text_len = 0;
        self.char_combiner = .{}; // don't pair surrogates across open/close cycles
        self.select_idx = 0;
        self.result_count = 0;
        self.total_matches = 0;
        self.scroll = 0;
        self.hover_idx = null;
        self.press_idx = null;
        self.tracking_leave = false;
        self.case_override = null;
        self.whole_word = false;
        self.regex_search = false;

        var ow: w.RECT = undefined;
        _ = platform.getWindowRect(self.owner, &ow);
        const scale = self.renderer.dpi_scale;
        const width: i32 = @intFromFloat(@min(@as(f32, @floatFromInt(ow.right - ow.left)) * 0.72, 760.0 * scale));
        // input row + list rows (+ options footer for search)
        const row_h = self.rowHeight();
        const list_rows: usize = switch (m) {
            .search => list_cap,
            else => @min(self.itemCount(), list_cap),
        };
        const footer_h: f32 = if (m == .search) 2.0 * scale + self.renderer.line_height else 0.0;
        const height: i32 = @intFromFloat(
            8.0 * scale + row_h + // input row (padded like list rows)
                4.0 * scale +
                @as(f32, @floatFromInt(list_rows)) * row_h +
                footer_h +
                8.0 * scale,
        );
        const x = ow.left + @divTrunc(ow.right - ow.left - width, 2);
        const y = ow.top + @as(i32, @intFromFloat(34.0 * scale));
        // the window frame also carries the shadow margin around the content
        const mrg: i32 = @intFromFloat(shadow_margin * scale);

        platform.showWindowRaw(self.hwnd, w.SW_SHOWNOACTIVATE);
        _ = platform.setWindowPos(self.hwnd, w.HWND_TOP, x - mrg, y - mrg, width + 2 * mrg, height + 2 * mrg, w.SWP_SHOWWINDOW);
        _ = platform.setFocus(self.hwnd);
        self.visible = true;
        platform.invalidateRect(self.hwnd);
        platform.updateWindowRaw(self.hwnd);
        if (m == .themes) self.previewSelected();
    }

    /// Apply the highlighted theme immediately (live preview). No-op when the
    /// list is empty or the host did not install a preview callback.
    fn previewSelected(self: *Palette) void {
        if (self.mode != .themes) return;
        const cb = self.on_theme_preview orelse return;
        if (self.nthTheme(self.select_idx)) |t| cb(self.app, t);
    }

    pub fn close(self: *Palette, focus_owner: bool) void {
        self.visible = false;
        if (self.hwnd != null) platform.showWindowRaw(self.hwnd, w.SW_HIDE);
        // Leaving the theme list without committing (Esc / focus loss) must put
        // the pre-open theme back; self.commit() sets self.theme_committing first.
        if (self.mode == .themes and !self.theme_committing) {
            if (self.on_theme_cancel) |cb| cb(self.app);
        }
        self.theme_committing = false;
        if (self.on_close) |cb| cb(self.app);
        // Restore input robustly: hiding the focused popup can leave the
        // thread's focus NULL (all input dead). Give focus back to the owner
        // whenever it ended up nowhere, and on explicit closes also re-assert
        // window activation (the hide may have moved it elsewhere).
        if (self.owner != null) {
            const focus_now = platform.getFocus();
            if (focus_owner or focus_now == null or focus_now == self.hwnd) {
                _ = platform.setForegroundWindow(self.owner);
                _ = platform.setFocus(self.owner);
            }
        }
    }

    /// Selectable entries in the current self.mode (capped at max_results like the
    /// lists themselves — focus's dialog also windows its self.results).
    fn matchCount(self: *Palette) usize {
        return switch (self.mode) {
            .search => @min(self.result_count, max_results),
            .projects => self.project_list.len,
            else => @min(self.itemCount(), max_results),
        };
    }

    /// Total item count for sizing (NOT capped — counts every match).
    fn itemCount(self: *Palette) usize {
        const pattern = self.text_buf[0..self.text_len];
        return switch (self.mode) {
            .commands => blk: {
                var n: usize = 0;
                for (commands.all_commands) |cmd| {
                    if (commands.fuzzyMatch(pattern, cmd.name)) n += 1;
                }
                break :blk n;
            },
            .files => blk: {
                var n: usize = 0;
                for (self.file_list) |f| {
                    if (commands.fuzzyMatch(pattern, f)) n += 1;
                }
                break :blk n;
            },
            .search => self.result_count,
            .projects => self.project_list.len,
            .themes => blk: {
                var n: usize = 0;
                for (self.theme_list) |t| {
                    if (commands.fuzzyMatch(pattern, pathTail(t))) n += 1;
                }
                break :blk n;
            },
            .languages => blk: {
                var n: usize = 0;
                for (@import("langs_data.zig").langs) |l| {
                    if (commands.fuzzyMatch(pattern, l.name)) n += 1;
                }
                break :blk n;
            },
        };
    }

    fn nthTheme(self: *Palette, idx: usize) ?[]const u8 {
        var items: [64][]const u8 = undefined;
        var scores: [64]i32 = undefined;
        var n: usize = 0;
        const pattern = self.text_buf[0..self.text_len];
        for (self.theme_list) |t| {
            rankInsert([]const u8, items[0..], scores[0..], &n, t, commands.fuzzyScore(pattern, pathTail(t)));
        }
        if (idx < n) return items[idx];
        return null;
    }

    fn nthLanguage(self: *Palette, idx: usize) ?[]const u8 {
        var items: [64][]const u8 = undefined;
        var scores: [64]i32 = undefined;
        var n: usize = 0;
        const pattern = self.text_buf[0..self.text_len];
        for (@import("langs_data.zig").langs) |l| {
            rankInsert([]const u8, items[0..], scores[0..], &n, l.name, commands.fuzzyScore(pattern, l.name));
        }
        if (idx < n) return items[idx];
        return null;
    }

    /// Insert (item, score) into a parallel descending-score list, keeping at
    /// most items.len entries. Earlier entries win ties (focus keeps its stable
    /// array order among equals).
    fn rankInsert(comptime T: type, items: []T, scores: []i32, n: *usize, item: T, score: i32) void {
        if (score <= 0) return;
        if (n.* == items.len and score <= scores[n.* - 1]) return;
        var pos: usize = 0;
        while (pos < n.* and scores[pos] >= score) pos += 1;
        const cap = @min(items.len, n.* + 1);
        if (pos >= cap) return;
        // shift [pos, cap-1) right by one; when full this drops the old last item
        var end: usize = cap - 1;
        while (end > pos) : (end -= 1) {
            items[end] = items[end - 1];
            scores[end] = scores[end - 1];
        }
        items[pos] = item;
        scores[pos] = score;
        if (n.* < items.len) n.* += 1;
    }

    /// Collect matching commands ranked by focus's fuzzy score.
    fn filteredCommands(self: *Palette, out: []commands.Command) usize {
        const pattern = self.text_buf[0..self.text_len];
        var scores: [256]i32 = undefined;
        var n: usize = 0;
        const limit = @min(out.len, scores.len);
        for (commands.all_commands) |cmd| {
            rankInsert(commands.Command, out[0..limit], scores[0..limit], &n, cmd, commands.fuzzyScore(pattern, cmd.name));
        }
        return n;
    }

    fn filteredFiles(self: *Palette, out: [][]const u8) usize {
        const pattern = self.text_buf[0..self.text_len];
        var scores: [128]i32 = undefined;
        var n: usize = 0;
        const limit = @min(out.len, scores.len);
        for (self.file_list) |f| {
            rankInsert([]const u8, out[0..limit], scores[0..limit], &n, f, commands.fuzzyScore(pattern, f));
        }
        return n;
    }

    /// focus: smart case — sensitive iff the needle contains uppercase ASCII.
    fn effectiveCaseSensitive(self: *Palette) bool {
        if (self.case_override) |c| return c;
        for (self.text_buf[0..self.text_len]) |ch| {
            if (ch >= 'A' and ch <= 'Z') return true;
        }
        return false;
    }

    /// Live search (focus restarts the search on every input event).
    fn rerunSearch(self: *Palette) void {
        self.select_idx = 0;
        self.scroll = 0;
        self.total_matches = 0;
        self.result_count = if (self.run_search) |cb|
            cb(self.app, self.text_buf[0..self.text_len], self.effectiveCaseSensitive(), self.whole_word, self.regex_search, &self.results, &self.total_matches)
        else
            0;
        if (self.hwnd != null) platform.invalidateRect(self.hwnd);
    }

    fn commit(self: *Palette) void {
        switch (self.mode) {
            .commands => {
                var list: [max_results]commands.Command = undefined;
                const n = self.filteredCommands(&list);
                if (n == 0) {
                    self.close(true);
                    return;
                }
                const cmd = list[@min(self.select_idx, n - 1)];
                self.close(true);
                if (self.on_command) |cb| cb(self.app, cmd);
            },
            .files => {
                var list: [max_results][]const u8 = undefined;
                const n = self.filteredFiles(&list);
                if (n == 0) {
                    self.close(true);
                    return;
                }
                const f = list[@min(self.select_idx, n - 1)];
                self.close(true);
                if (self.on_file) |cb| cb(self.app, f);
            },
            .search => {
                // Live search: Enter always jumps to the selected result.
                if (self.result_count == 0) return;
                const res = self.results[@min(self.select_idx, self.result_count - 1)];
                self.close(true);
                if (self.on_search_pick) |cb| cb(self.app, res);
            },
            .projects => {
                if (self.project_list.len == 0) {
                    self.close(true);
                    return;
                }
                const d = self.project_list[@min(self.select_idx, self.project_list.len - 1)];
                self.close(true);
                if (self.on_project) |cb| cb(self.app, d);
            },
            .themes => {
                const t = self.nthTheme(self.select_idx) orelse {
                    self.close(true); // empty list: nothing to commit, cancel the preview
                    return;
                };
                self.theme_committing = true;
                self.close(true);
                if (self.on_theme) |cb| cb(self.app, t);
            },
            .languages => {
                const l = self.nthLanguage(self.select_idx) orelse {
                    self.close(true);
                    return;
                };
                self.close(true);
                if (self.on_language) |cb| cb(self.app, l);
            },
        }
    }

    fn backspace(self: *Palette) void {
        if (self.text_len == 0) return;
        var p = self.text_len - 1;
        while (p > 0 and (self.text_buf[p] & 0xC0) == 0x80) p -= 1;
        self.text_len = p;
        self.select_idx = 0;
        if (self.mode == .search) {
            self.rerunSearch(); // live
        } else if (self.mode == .themes) {
            self.previewSelected(); // filter changed -> the highlighted theme changed
        }
    }

    /// Paste the clipboard into the input line, then refresh exactly like
    /// the typed-input path (live search / list repaint + theme preview).
    /// Single-line field: CR/LF become spaces so a multi-line copy doesn't
    /// wedge the pattern. pub for the field-level paste test.
    pub fn paste(self: *Palette) void {
        const editor_manager = @import("editor_manager.zig");
        const text = editor_manager.clipboardReadText(self.hwnd, self.app.allocator) orelse return;
        defer self.app.allocator.free(text);
        for (text) |ch| {
            if (ch == '\r') continue; // CRLF collapses into the LF's space
            const c: u8 = if (ch == '\n') ' ' else ch;
            const need = std.unicode.utf8ByteSequenceLength(c) catch 1; // whole code point or skip
            if (self.text_len + need >= self.text_buf.len) break;
            self.text_buf[self.text_len] = c;
            self.text_len += 1;
        }
        self.select_idx = 0;
        if (self.mode == .search) {
            self.rerunSearch(); // live
        } else {
            if (self.hwnd != null) platform.invalidateRect(self.hwnd);
            if (self.mode == .themes) self.previewSelected();
        }
    }

    /// Keep the selection inside the self.visible window (focus-style scrolling list).
    fn clampScroll(self: *Palette) void {
        if (self.select_idx < self.scroll) self.scroll = self.select_idx;
        if (self.select_idx >= self.scroll + list_cap) self.scroll = self.select_idx + 1 - list_cap;
        const count = self.matchCount();
        const max_scroll = if (count > list_cap) count - list_cap else 0;
        if (self.scroll > max_scroll) self.scroll = max_scroll;
    }

    /// Drain this window's frame table through the palette key table. Returns
    /// true when something was consumed (the Alt fall-through needs to know).
    fn drainInput(self: *Palette) bool {
        var consumed = false;
        while (self.input.next()) |ev| {
            // Ctrl+V and character input are deliberately NOT in the table:
            // the palette owns typing (focus's search dialog does the same).
            if (ev.kind == .keyboard and ev.pressed and ev.mods.ctrl and ev.key == input_mod.KeyCode.fromAscii('V')) {
                self.paste();
                consumed = true;
                continue;
            }
            const d = self.keymap.mapEventToAction(.palette, ev);
            const action = d.action orelse continue;
            if (self.applyAction(action)) consumed = true;
        }
        return consumed;
    }

    /// Palette meaning of a mapped action (the table is the SCOPE default
    /// table: Esc/Enter/Backspace/Up/Down/PgUp/PgDn/Tab + Alt-C/W/R).
    fn applyAction(self: *Palette, action: commands_mod.CommandId) bool {
        switch (action) {
            .escape => self.close(true),
            .open_entry => self.commit(),
            .delete_left_char => {
                self.backspace();
                if (self.mode != .search) self.invalidate();
            },
            .move_up => self.moveSelect(-1, true),
            .move_down => self.moveSelect(1, true),
            .move_up_one_page => self.moveSelect(-@as(i32, list_cap), false),
            .move_down_one_page => self.moveSelect(@as(i32, list_cap), false),
            .toggle_case_sensitive => {
                if (self.mode != .search) return false;
                // first press flips the current behavior, then toggles
                self.case_override = !self.effectiveCaseSensitive();
                // Opt-in diagnostics (FOCUSZ_TRACE): the controlled driver
                // asserts the option state, not just a repaint.
                @import("render.zig").trace("palette option case={} word={} regex={}", .{ self.effectiveCaseSensitive(), self.whole_word, self.regex_search });
                self.rerunSearch();
            },
            .toggle_whole_word => {
                if (self.mode != .search) return false;
                self.whole_word = !self.whole_word;
                @import("render.zig").trace("palette option case={} word={} regex={}", .{ self.effectiveCaseSensitive(), self.whole_word, self.regex_search });
                self.rerunSearch();
            },
            .toggle_regex_search => {
                if (self.mode != .search) return false;
                self.regex_search = !self.regex_search;
                @import("render.zig").trace("palette option case={} word={} regex={}", .{ self.effectiveCaseSensitive(), self.whole_word, self.regex_search });
                self.rerunSearch();
            },
            // Tab has no palette meaning today (focus keeps it for the dialog
            // focus order); everything else is handled elsewhere.
            else => return false,
        }
        return true;
    }

    fn invalidate(self: *Palette) void {
        if (self.hwnd != null) platform.invalidateRect(self.hwnd);
    }

    /// The search-option toggles as a direct call (P4): the main window used to
    /// post a synthetic WM_SYSKEYDOWN to this window, which re-entered the
    /// message loop for what is a plain state change on the same thread.
    pub fn toggleSearchOption(self: *Palette, which: enum { case_sensitive, whole_word, regex }) void {
        switch (which) {
            .case_sensitive => {
                self.case_override = !self.effectiveCaseSensitive();
                self.rerunSearch();
            },
            .whole_word => {
                self.whole_word = !self.whole_word;
                self.rerunSearch();
            },
            .regex => {
                self.regex_search = !self.regex_search;
                self.rerunSearch();
            },
        }
    }

    fn moveSelect(self: *Palette, delta: i32, wrap: bool) void {
        const count: i32 = @intCast(self.matchCount());
        if (count == 0) return;
        var idx: i32 = @intCast(self.select_idx);
        idx += delta;
        if (wrap) {
            idx = @mod(idx, count);
        } else {
            if (idx < 0) idx = 0;
            if (idx >= count) idx = count - 1;
        }
        self.select_idx = @intCast(idx);
        self.clampScroll();
        if (self.hwnd != null) platform.invalidateRect(self.hwnd);
        if (self.mode == .themes) self.previewSelected(); // live theme preview
    }

    /// Client size in pixels (the popup draws in its own client space).
    fn clientSize(self: *Palette) ?struct { w: i32, h: i32 } {
        const r = platform.clientRectPx(self.hwnd) orelse return null;
        return .{ .w = r.right - r.left, .h = r.bottom - r.top };
    }

    /// Row index under client point (x, y), or null outside the list area.
    /// Mirrors self.paint(): client coords include the shadow margin around the
    /// content panel; the list starts below the input row.
    fn rowAt(self: *Palette, x: i32, y: i32) ?usize {
        if (self.hwnd == null) return null;
        const size = self.clientSize() orelse return null;
        const rect = struct { right: i32 }{ .right = size.w };
        const scale = self.renderer.dpi_scale;
        const inset = self.contentInset();
        const row_h = self.rowHeight();
        if (row_h <= 0) return null;
        const list_y = 8.0 * scale + row_h + 4.0 * scale; // content-relative
        const fx = @as(f32, @floatFromInt(x)) - inset;
        if (fx < 0 or fx >= @as(f32, @floatFromInt(rect.right)) - 2.0 * inset) return null;
        const fy = @as(f32, @floatFromInt(y)) - inset - list_y;
        if (fy < 0) return null;
        const row: usize = @intFromFloat(fy / row_h);
        if (row >= list_cap) return null;
        const idx = self.scroll + row;
        if (idx >= self.matchCount()) return null;
        return idx;
    }

    /// Recompute the hovered row from the last known mouse position (also after
    /// the list scrolls under a stationary cursor).
    fn updateHoverFromY(self: *Palette) void {
        // TrackMouseEvent is not needed for hover-within-window, only for leave;
        // WM_MOUSELEAVE is armed lazily here.
        if (!self.tracking_leave) {
            var tme = w.TRACKMOUSEEVENT{
                .cbSize = @sizeOf(w.TRACKMOUSEEVENT),
                .dwFlags = w.TME_LEAVE,
                .hwndTrack = self.hwnd,
                .dwHoverTime = 0,
            };
            if (platform.trackMouseEvent(&tme) != 0) self.tracking_leave = true;
        }
        const new_hover = self.rowAt(self.last_mouse_x, self.last_mouse_y);
        if (new_hover != self.hover_idx) {
            self.hover_idx = new_hover;
            if (self.hwnd != null) platform.invalidateRect(self.hwnd);
        }
    }

    /// focus: wheel scrolls the list window (3 rows per notch), selection stays.
    fn wheelScroll(self: *Palette, delta: i16) void {
        const count = self.matchCount();
        const max_scroll = if (count > list_cap) count - list_cap else 0;
        const notches: i32 = @divTrunc(@as(i32, delta), 40); // 120 per click -> 3 rows
        if (notches >= 0) {
            self.scroll = self.scroll -| @as(usize, @intCast(notches)); // wheel up
        } else {
            self.scroll += @intCast(-notches); // wheel down
        }
        if (self.scroll > max_scroll) self.scroll = max_scroll;
        if (self.hwnd != null) platform.invalidateRect(self.hwnd);
    }

    /// Winapi trampoline: recover the Palette from GWLP_USERDATA (stored during
    /// WM_NCCREATE from the CreateWindowExW lpParam), then dispatch to the
    /// method. Messages that arrive before NCCREATE have nothing to touch.
    fn paletteProc(h: w.HWND, msg: u32, wparam: w.WPARAM, lparam: w.LPARAM) callconv(.winapi) w.LRESULT {
        if (msg == w.WM_NCCREATE) {
            const cs: *const w.CREATESTRUCTW = @ptrFromInt(@as(usize, @intCast(lparam)));
            platform.setWindowLongPtr(h, w.GWLP_USERDATA, @intCast(@intFromPtr(cs.lpCreateParams)));
        }
        const raw = platform.getWindowLongPtr(h, w.GWLP_USERDATA);
        if (raw == 0) return platform.defaultProc(h, msg, wparam, lparam);
        const self: *Palette = @ptrFromInt(@as(usize, @intCast(raw)));
        return self.proc(h, msg, wparam, lparam);
    }

    fn proc(self: *Palette, h: w.HWND, msg: u32, wparam: w.WPARAM, lparam: w.LPARAM) w.LRESULT {
        switch (msg) {
            w.WM_ERASEBKGND => return 1,
            w.WM_KILLFOCUS => {
                if (self.visible) self.close(false);
                return 0;
            },
            w.WM_MOUSEMOVE => {
                // hover highlight (focus draws LIST_CURSOR_LITE under the cursor)
                self.last_mouse_x = @as(i16, @bitCast(@as(u16, @intCast(lparam & 0xFFFF))));
                self.last_mouse_y = @as(i16, @bitCast(@as(u16, @intCast((lparam >> 16) & 0xFFFF))));
                self.updateHoverFromY();
                return 0;
            },
            w.WM_MOUSEWHEEL => {
                // focus: wheel scrolls the list window, selection stays.
                const raw: u16 = @intCast((wparam >> 16) & 0xFFFF);
                const delta: i16 = @bitCast(raw);
                self.wheelScroll(delta);
                self.updateHoverFromY();
                return 0;
            },
            w.WM_LBUTTONDOWN => {
                // focus: press selects the row under the cursor.
                const mx: i32 = @as(i16, @bitCast(@as(u16, @intCast(lparam & 0xFFFF))));
                const my: i32 = @as(i16, @bitCast(@as(u16, @intCast((lparam >> 16) & 0xFFFF))));
                self.last_mouse_x = mx;
                self.last_mouse_y = my;
                if (self.rowAt(mx, my)) |row| {
                    self.press_idx = row;
                    if (self.select_idx != row) {
                        self.select_idx = row;
                        self.clampScroll();
                        if (self.mode == .themes) self.previewSelected();
                    }
                    _ = platform.setCapture(h);
                    if (self.hwnd != null) platform.invalidateRect(h);
                }
                return 0;
            },
            w.WM_LBUTTONUP => {
                // focus: releasing over the SAME row commits it.
                const mx: i32 = @as(i16, @bitCast(@as(u16, @intCast(lparam & 0xFFFF))));
                const my: i32 = @as(i16, @bitCast(@as(u16, @intCast((lparam >> 16) & 0xFFFF))));
                _ = platform.releaseCapture();
                if (self.press_idx != null) {
                    const pressed = self.press_idx;
                    self.press_idx = null;
                    if (self.rowAt(mx, my)) |row| {
                        if (row == pressed) {
                            if (self.select_idx != row) self.select_idx = row;
                            self.commit();
                            return 0;
                        }
                    }
                    if (self.hwnd != null) platform.invalidateRect(h);
                }
                return 0;
            },
            w.WM_MOUSELEAVE => {
                self.tracking_leave = false; // re-arm on the next move inside
                if (self.hover_idx != null) {
                    self.hover_idx = null;
                    if (self.hwnd != null) platform.invalidateRect(h);
                }
                return 0;
            },
            w.WM_CHAR => {
                const cp: u16 = @intCast(wparam & 0xFFFF);
                if (cp >= 0x20 and cp != 0x7F and self.text_len + 4 < self.text_buf.len) {
                    var b: [4]u8 = undefined;
                    // Combine surrogate pairs; invalid codepoints become U+FFFD
                    // instead of being silently dropped.
                    const s = self.char_combiner.feed(cp, &b) orelse return 0;
                    if (s.len > 0) {
                        @memcpy(self.text_buf[self.text_len..][0..s.len], s);
                        self.text_len += s.len;
                        self.select_idx = 0;
                        if (self.mode == .search) {
                            self.rerunSearch(); // live
                        } else {
                            platform.invalidateRect(h);
                            if (self.mode == .themes) self.previewSelected();
                        }
                    }
                }
                return 0;
            },

            w.WM_KEYDOWN, w.WM_SYSKEYDOWN => {
                // P4: keys go through the event layer's palette scope table
                // (input.collect -> mapEventToAction(.palette) -> apply).
                // Character input (WM_CHAR) and Ctrl+V stay hand-handled; an
                // unconsumed Alt combination still reaches DefWindowProc.
                self.input.beginFrame();
                self.input.collect(msg, wparam, lparam);
                const consumed = self.drainInput();
                if (msg == w.WM_SYSKEYDOWN and !consumed) return platform.defaultProc(h, msg, wparam, lparam);
                return 0;
            },
            // Driver-only synthetic key (FOCUSZ_TEST_INPUT=1): the palette
            // window has its own input table, so it needs the same hook the
            // main window has (wparam = vk, lparam = modifier bits).
            w.WM_APP + 0x51 => {
                // The palette proc runs "message == frame" (collect + drain in
                // one step, see the WM_KEYDOWN case), so the synthetic key has
                // to be drained right here as well.
                if (platform.testInputEnabled()) {
                    const bits: usize = @intCast(lparam);
                    self.input.beginFrame();
                    self.input.collectSyntheticKey(@intCast(wparam), .{
                        .ctrl = (bits & 1) != 0,
                        .shift = (bits & 2) != 0,
                        .alt = (bits & 4) != 0,
                    });
                    _ = self.drainInput();
                }
                return 0;
            },
            // ---- IME composition/candidate window anchoring ----
            // This window has its own input row, so the composition window and
            // the candidate list are pinned HERE (user report: "the palette and
            // the other widgets can be typed into but still show the same
            // problem"). The messages are not consumed: they still fall through
            // to DefWindowProc at the bottom, exactly like the main window.
            w.WM_IME_STARTCOMPOSITION, w.WM_IME_COMPOSITION, w.WM_IME_ENDCOMPOSITION => {
                if (msg != w.WM_IME_ENDCOMPOSITION) self.syncIme();
            },
            w.WM_PAINT => {
                var ps = platform.beginPaintRaw(h);
                defer platform.endPaintRaw(h, &ps);
                self.paint(ps.hdc);
                return 0;
            },
            else => {},
        }
        return platform.defaultProc(h, msg, wparam, lparam);
    }

    fn paint(self: *Palette, hdc: w.HDC) void {
        const size = self.clientSize() orelse return;
        const wpx: i32 = size.w;
        const hpx: i32 = size.h;
        if (wpx <= 0 or hpx <= 0) return;

        // 32bpp top-down DIB: the surface UpdateLayeredWindow composites with
        // per-pixel alpha — the shadow margin stays transparent, the content
        // panel is opaque. The platform owns the GDI objects and the
        // premultiplied blit (same surface as the notify popup).
        var surf = platform.LayeredSurface.create(self.hwnd, hdc, wpx, hpx) orelse return;
        defer surf.destroy();

        self.renderer.createForHdc(surf.mem) catch return;
        const scale = self.renderer.dpi_scale;
        const lh = self.renderer.line_height;
        const row_h = self.rowHeight();
        const ty = (row_h - lh) / 2.0; // vertical text inset inside a row
        const pad = 8.0 * scale;
        const inset = self.contentInset();
        const cw = @as(f32, @floatFromInt(wpx)) - 2.0 * inset;
        const ch = @as(f32, @floatFromInt(hpx)) - 2.0 * inset;
        if (cw <= 0 or ch <= 0) return;

        // Soft drop shadow: stacked low-alpha rounded rects expanding from the
        // content edge out to the margin (GDI+ has no blur, so focus's shader
        // softness is approximated by per-band alpha accumulating toward the
        // edge — a contact-shadow falloff).
        var band: usize = 0;
        while (band < shadow_steps) : (band += 1) {
            const t = @as(f32, @floatFromInt(band + 1)) / @as(f32, @floatFromInt(shadow_steps));
            const spread = inset * (1.0 - t);
            const alpha: u32 = @intFromFloat(@as(f32, @floatFromInt(shadow_peak_alpha)) * t * t);
            paint_mod.drawRoundedRect(&self.renderer, inset - spread, inset - spread, cw + 2.0 * spread, ch + 2.0 * spread, content_radius * scale + spread, alpha << 24); // black
        }

        // Follow the active theme: live preview of a light theme must not leave
        // dark text on a hard-coded dark palette background.
        paint_mod.drawRoundedRect(&self.renderer, inset, inset, cw, ch, content_radius * scale, self.renderer.theme_bg);

        // Everything below draws in CONTENT coordinates.
        self.renderer.pushTranslate(inset, inset);

        // input row
        const prompt: []const u8 = self.promptText();
        // Input row: prompt + text + block caret via the shared primitive
        // (same geometry: caret flush with the text origin, full line height).
        paint_mod.drawTextInput(&self.renderer, pad, pad + ty, prompt, self.renderer.line_no_brush, self.text_buf[0..self.text_len], self.renderer.white_brush, 2.0 * self.renderer.dpi_scale, self.renderer.cursor_brush);

        // list
        const list_y = pad + row_h + 4.0 * self.renderer.dpi_scale;
        if (self.mode == .commands) {
            var list: [max_results]commands.Command = undefined;
            const n = self.filteredCommands(&list);
            var drawn: usize = 0;
            while (drawn < list_cap and self.scroll + drawn < n) : (drawn += 1) {
                const i = self.scroll + drawn;
                const y = list_y + @as(f32, @floatFromInt(drawn)) * row_h;
                if (i == self.select_idx) {
                    paint_mod.drawRect(&self.renderer, 0, y, cw, row_h, self.renderer.selection_brush);
                } else if (self.hover_idx == i) {
                    paint_mod.drawRect(&self.renderer, 0, y, cw, row_h, self.renderer.list_hover_brush);
                }
                paint_mod.drawText(&self.renderer, list[i].name, pad * 2, y + ty, self.renderer.white_brush);
                const hk = list[i].hotkey;
                const hw = self.renderer.measureText(hk);
                paint_mod.drawText(&self.renderer, hk, cw - hw - pad, y + ty, self.renderer.line_no_brush);
            }
        } else if (self.mode == .themes or self.mode == .languages) {
            const is_theme = self.mode == .themes;
            var i: usize = self.scroll;
            var drawn: usize = 0;
            while (drawn < list_cap) : ({
                i += 1;
                drawn += 1;
            }) {
                const entry: ?[]const u8 = if (is_theme) self.nthTheme(i) else self.nthLanguage(i);
                const e = entry orelse break;
                const shown = if (is_theme) pathTail(e) else e;
                const y = list_y + @as(f32, @floatFromInt(drawn)) * row_h;
                if (i == self.select_idx) {
                    paint_mod.drawRect(&self.renderer, 0, y, cw, row_h, self.renderer.selection_brush);
                } else if (self.hover_idx == i) {
                    paint_mod.drawRect(&self.renderer, 0, y, cw, row_h, self.renderer.list_hover_brush);
                }
                paint_mod.drawText(&self.renderer, shown, pad * 2, y + ty, self.renderer.white_brush);
            }
        } else if (self.mode == .files) {
            var list: [max_results][]const u8 = undefined;
            const n = self.filteredFiles(&list);
            var drawn: usize = 0;
            while (drawn < list_cap and self.scroll + drawn < n) : (drawn += 1) {
                const i = self.scroll + drawn;
                const y = list_y + @as(f32, @floatFromInt(drawn)) * row_h;
                if (i == self.select_idx) {
                    paint_mod.drawRect(&self.renderer, 0, y, cw, row_h, self.renderer.selection_brush);
                } else if (self.hover_idx == i) {
                    paint_mod.drawRect(&self.renderer, 0, y, cw, row_h, self.renderer.list_hover_brush);
                }
                paint_mod.drawText(&self.renderer, pathTail(list[i]), pad * 2, y + ty, self.renderer.white_brush);
            }
        } else if (self.mode == .projects) {
            var i: usize = self.scroll;
            var drawn: usize = 0;
            while (drawn < list_cap and i < self.project_list.len) : ({
                i += 1;
                drawn += 1;
            }) {
                const y = list_y + @as(f32, @floatFromInt(drawn)) * row_h;
                if (i == self.select_idx) {
                    paint_mod.drawRect(&self.renderer, 0, y, cw, row_h, self.renderer.selection_brush);
                } else if (self.hover_idx == i) {
                    paint_mod.drawRect(&self.renderer, 0, y, cw, row_h, self.renderer.list_hover_brush);
                }
                paint_mod.drawText(&self.renderer, pathTail(self.project_list[i]), pad * 2, y + ty, self.renderer.white_brush);
            }
        } else {
            // search self.results with a scrolling window
            var i: usize = 0;
            while (i < list_cap and self.scroll + i < self.result_count) : (i += 1) {
                const idx = self.scroll + i;
                const y = list_y + @as(f32, @floatFromInt(i)) * row_h;
                if (idx == self.select_idx) {
                    paint_mod.drawRect(&self.renderer, 0, y, cw, row_h, self.renderer.selection_brush);
                } else if (self.hover_idx == idx) {
                    paint_mod.drawRect(&self.renderer, 0, y, cw, row_h, self.renderer.list_hover_brush);
                }
                var num: [96]u8 = undefined;
                const r = self.results[idx];
                const label = std.fmt.bufPrint(&num, "{s}:{d}: {s}", .{ pathTail(r.file), r.line, r.text }) catch continue;
                paint_mod.drawText(&self.renderer, label, pad * 2, y + ty, self.renderer.white_brush);
            }
            // options footer (focus-style toggle indicators)
            const foot_y = list_y + @as(f32, @floatFromInt(list_cap)) * row_h + 2.0 * self.renderer.dpi_scale;
            var fbuf: [160]u8 = undefined;
            const case_txt: []const u8 = if (self.case_override == null) "Aa:auto" else if (self.case_override.?) "Aa:ON" else "aa:off";
            const word_txt: []const u8 = if (self.whole_word) "W:ON" else "w:off";
            const re_txt: []const u8 = if (self.regex_search) ".*:ON" else "re:off";
            var count_txt: [64]u8 = undefined;
            const more: []const u8 = if (self.total_matches > self.result_count) "+" else "";
            const cnt = std.fmt.bufPrint(&count_txt, "{d} self.results{s}", .{ self.result_count, more }) catch "";
            const foot = std.fmt.bufPrint(&fbuf, "{s}  {s}  {s}  {s}  (Alt-C/W/R · Enter jump · Esc close)", .{ cnt, case_txt, word_txt, re_txt }) catch "";
            paint_mod.drawText(&self.renderer, foot, pad, foot_y, self.renderer.line_no_brush);
        }

        self.renderer.popTranslate();

        // The Graphics was bound to our memory DC, which the deferred
        // surface teardown is about to destroy — release it now so it never
        // dangles.
        self.renderer.releaseGraphics();
        // Premultiplied ARGB + UpdateLayeredWindow (the platform helper also
        // normalizes the antialiased edge pixels GDI+ leaves behind).
        surf.present(255);
    }

    fn pathTail(p: []const u8) []const u8 {
        if (std.mem.lastIndexOfScalar(u8, p, '\\')) |i| return p[i + 1 ..];
        if (std.mem.lastIndexOfScalar(u8, p, '/')) |i| return p[i + 1 ..];
        return p;
    }
};
