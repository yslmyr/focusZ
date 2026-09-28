//! Palette filtering / search / commit (A6 split of palette.zig): the
//! mode-specific list builders, live search, the input editing primitives
//! and the action commit path. Plain fns on Palette, wired into the
//! Palette struct as decl aliases by palette.zig.

const std = @import("std");
const pal = @import("../palette.zig");
const Palette = pal.Palette;
const commands = @import("../commands.zig");
const field = @import("../field.zig");
const file_io = @import("../file_io.zig");
const render = @import("../render.zig");
const platform = @import("../platform/mod.zig");
const commands_mod = @import("../commands.zig");
const max_results = pal.max_results;
const list_cap = Palette.list_cap;
const draw = @import("draw.zig");
const pathTail = draw.pathTail;
const Mode = pal.Mode;

/// Apply the highlighted theme immediately (live preview). No-op when the
/// list is empty or the host did not install a preview callback.
pub fn previewSelected(self: *Palette) void {
    if (self.mode != .themes) return;
    const cb = self.on_theme_preview orelse return;
    if (self.nthTheme(self.select_idx)) |t| cb(self.host, t);
}

/// Selectable entries in the current self.mode (capped at max_results like the
/// lists themselves — focus's dialog also windows its self.results).
pub fn matchCount(self: *Palette) usize {
    return switch (self.mode) {
        .search => @min(self.result_count, max_results),
        .projects => self.project_list.len,
        else => @min(self.itemCount(), max_results),
    };
}

/// Total item count for sizing (NOT capped — counts every match).
pub fn itemCount(self: *Palette) usize {
    const pattern = self.text_buf[0..self.text_len];
    return switch (self.mode) {
        .commands => blk: {
            var n: usize = 0;
            for (commands.all_commands) |cmd| {
                if (commandScore(pattern, cmd) > 0) n += 1;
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
        .ui_langs => blk: {
            const i18n = @import("../i18n.zig");
            var n: usize = 0;
            for ([_][]const u8{ i18n.settingLabel(.system), i18n.settingLabel(.en), i18n.settingLabel(.zh) }) |l| {
                if (commands.fuzzyMatch(pattern, l)) n += 1;
            }
            break :blk n;
        },
        .languages => blk: {
            var n: usize = 0;
            for (@import("../langs_data.zig").langs) |l| {
                if (commands.fuzzyMatch(pattern, l.name)) n += 1;
            }
            break :blk n;
        },
    };
}

pub fn nthTheme(self: *Palette, idx: usize) ?[]const u8 {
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

/// Interface-language picker entries (label form, for drawing/filtering).
fn uiLangLabels() [3][]const u8 {
    const i18n = @import("../i18n.zig");
    return .{ i18n.settingLabel(.system), i18n.settingLabel(.en), i18n.settingLabel(.zh) };
}

pub fn nthUiLang(self: *Palette, idx: usize) ?[]const u8 {
    var items: [3][]const u8 = undefined;
    var scores: [3]i32 = undefined;
    var n: usize = 0;
    const pattern = self.text_buf[0..self.text_len];
    for (uiLangLabels()) |l| {
        rankInsert([]const u8, items[0..], scores[0..], &n, l, commands.fuzzyScore(pattern, l));
    }
    if (idx < n) return items[idx];
    return null;
}

/// Same ranking over the SETTINGS themselves (for the commit callback).
pub fn nthUiLangSetting(self: *Palette, idx: usize) ?@import("../i18n.zig").Setting {
    const i18n = @import("../i18n.zig");
    var items: [3]i18n.Setting = undefined;
    var scores: [3]i32 = undefined;
    var n: usize = 0;
    const pattern = self.text_buf[0..self.text_len];
    const settings = [_]i18n.Setting{ .system, .en, .zh };
    for (settings, uiLangLabels()) |s, l| {
        rankInsert(i18n.Setting, items[0..], scores[0..], &n, s, commands.fuzzyScore(pattern, l));
    }
    if (idx < n) return items[idx];
    return null;
}

pub fn nthLanguage(self: *Palette, idx: usize) ?[]const u8 {
    var items: [64][]const u8 = undefined;
    var scores: [64]i32 = undefined;
    var n: usize = 0;
    const pattern = self.text_buf[0..self.text_len];
    for (@import("../langs_data.zig").langs) |l| {
        rankInsert([]const u8, items[0..], scores[0..], &n, l.name, commands.fuzzyScore(pattern, l.name));
    }
    if (idx < n) return items[idx];
    return null;
}

/// Insert (item, score) into a parallel descending-score list, keeping at
/// most items.len entries. Earlier entries win ties (focus keeps its stable
/// array order among equals).
pub fn rankInsert(comptime T: type, items: []T, scores: []i32, n: *usize, item: T, score: i32) void {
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

/// Bilingual command score: the English token always; zh mode adds the
/// localized display name (IME input finds commands). SHARED by the
/// ranking and the count — they drifted once (the count tested only the
/// English name, so a Chinese pattern matched N entries but counted 0 and
/// clampScroll gated the list to nothing reachable: the "missing entries"
/// palette bug).
fn commandScore(pattern: []const u8, cmd: commands.Command) i32 {
    var score = commands.fuzzyScore(pattern, cmd.name);
    if (@import("../i18n.zig").lang == .zh) {
        const zh = commands.fuzzyScore(pattern, commands.nameZh(cmd.id));
        if (zh > score) score = zh;
    }
    return score;
}

/// Collect matching commands ranked by focus's fuzzy score.
pub fn filteredCommands(self: *Palette, out: []commands.Command) usize {
    const pattern = self.text_buf[0..self.text_len];
    var scores: [256]i32 = undefined;
    var n: usize = 0;
    const limit = @min(out.len, scores.len);
    for (commands.all_commands) |cmd| {
        rankInsert(commands.Command, out[0..limit], scores[0..limit], &n, cmd, commandScore(pattern, cmd));
    }
    return n;
}

pub fn filteredFiles(self: *Palette, out: [][]const u8) usize {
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
pub fn effectiveCaseSensitive(self: *Palette) bool {
    if (self.case_override) |c| return c;
    for (self.text_buf[0..self.text_len]) |ch| {
        if (ch >= 'A' and ch <= 'Z') return true;
    }
    return false;
}

/// Live search (focus restarts the search on every input event).
pub fn rerunSearch(self: *Palette) void {
    self.select_idx = 0;
    self.scroll = 0;
    self.total_matches = 0;
    // Disk changed since the cache was built (watcher flagged, report
    // step #7): rebuild before scanning — focus finder.jai's
    // need_to_refresh_results semantics.
    {
        const a: *@import("../app.zig").App = @ptrCast(@alignCast(self.host));
        if (a.search.cache_stale) {
            a.search.cache_stale = false;
            @import("../search.zig").buildSearchCache(a);
        }
    }
    self.result_count = if (self.run_search) |cb|
        cb(self.host, self.text_buf[0..self.text_len], self.effectiveCaseSensitive(), self.whole_word, self.regex_search, &self.results, &self.total_matches)
    else
        0;
    if (self.hwnd != null) platform.invalidateRect(self.hwnd);
}

pub fn commit(self: *Palette) void {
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
            if (self.on_command) |cb| cb(self.host, cmd);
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
            if (self.on_file) |cb| cb(self.host, f);
        },
        .search => {
            // Live search: Enter always jumps to the selected result.
            // Callback BEFORE close: the pick handler must see the result
            // while the cache (its .file borrow) is still alive — close
            // frees the search cache, and a kind-checked but still-dangling
            // file pointer would be read by openFile afterwards
            // (adversarial review of step #4, P0-1).
            if (self.result_count == 0) return;
            const res = self.results[@min(self.select_idx, self.result_count - 1)];
            if (self.on_search_pick) |cb| cb(self.host, res);
            self.close(true);
        },
        .projects => {
            if (self.project_list.len == 0) {
                self.close(true);
                return;
            }
            const d = self.project_list[@min(self.select_idx, self.project_list.len - 1)];
            self.close(true);
            if (self.on_project) |cb| cb(self.host, d);
        },
        .themes => {
            const t = self.nthTheme(self.select_idx) orelse {
                self.close(true); // empty list: nothing to commit, cancel the preview
                return;
            };
            self.theme_committing = true;
            self.close(true);
            if (self.on_theme) |cb| cb(self.host, t);
        },
        .ui_langs => {
            const s = self.nthUiLangSetting(self.select_idx) orelse {
                self.close(true);
                return;
            };
            self.close(true);
            if (self.on_ui_lang) |cb| cb(self.host, s);
        },
        .languages => {
            const l = self.nthLanguage(self.select_idx) orelse {
                self.close(true);
                return;
            };
            self.close(true);
            if (self.on_language) |cb| cb(self.host, l);
        },
    }
}

pub fn backspace(self: *Palette) void {
    field.backspace(&self.text_buf, &self.text_len);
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
    std.debug.assert(self.created); // paste allocates through `allocator` (re-review §6 guard)
    const text = file_io.clipboardReadText(self.hwnd, self.allocator) orelse return;
    defer self.allocator.free(text);
    field.pasteBytes(&self.text_buf, &self.text_len, text);
    self.select_idx = 0;
    if (self.mode == .search) {
        self.rerunSearch(); // live
    } else {
        if (self.hwnd != null) platform.invalidateRect(self.hwnd);
        if (self.mode == .themes) self.previewSelected();
    }
}

/// Keep the selection inside the self.visible window (focus-style scrolling list).
pub fn clampScroll(self: *Palette) void {
    if (self.select_idx < self.scroll) self.scroll = self.select_idx;
    if (self.select_idx >= self.scroll + list_cap) self.scroll = self.select_idx + 1 - list_cap;
    const count = self.matchCount();
    const max_scroll = if (count > list_cap) count - list_cap else 0;
    if (self.scroll > max_scroll) self.scroll = max_scroll;
}

/// Palette meaning of a mapped action (the table is the SCOPE default
/// table: Esc/Enter/Backspace/Up/Down/PgUp/PgDn/Tab + Alt-C/W/R).
pub fn applyAction(self: *Palette, action: commands_mod.CommandId) bool {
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
            @import("../render.zig").trace("palette option case={} word={} regex={}", .{ self.effectiveCaseSensitive(), self.whole_word, self.regex_search });
            self.rerunSearch();
        },
        .toggle_whole_word => {
            if (self.mode != .search) return false;
            self.whole_word = !self.whole_word;
            @import("../render.zig").trace("palette option case={} word={} regex={}", .{ self.effectiveCaseSensitive(), self.whole_word, self.regex_search });
            self.rerunSearch();
        },
        .toggle_regex_search => {
            if (self.mode != .search) return false;
            self.regex_search = !self.regex_search;
            @import("../render.zig").trace("palette option case={} word={} regex={}", .{ self.effectiveCaseSensitive(), self.whole_word, self.regex_search });
            self.rerunSearch();
        },
        // Tab has no palette meaning today (focus keeps it for the dialog
        // focus order); everything else is handled elsewhere.
        else => return false,
    }
    return true;
}

pub fn moveSelect(self: *Palette, delta: i32, wrap: bool) void {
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
