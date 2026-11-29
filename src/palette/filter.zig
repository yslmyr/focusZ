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

pub fn fileDisplay(self: *const Palette, full_in: []const u8) []const u8 {
    var full = full_in;
    if (!std.mem.startsWith(u8, full, "\\\\?\\UNC\\") and std.mem.startsWith(u8, full, "\\\\?\\")) {
        full = full[4..];
    }
    const root = self.file_list_root;
    if (root.len > 0 and full.len >= root.len and std.ascii.eqlIgnoreCase(full[0..root.len], root)) {
        return full[root.len..];
    }
    return full;
}

fn fnv1aBytes(s: []const u8) u64 {
    var h: u64 = 0xcbf29ce484222325;
    for (s) |b| {
        h ^= b;
        h *%= 0x100000001b3;
    }
    return h;
}

pub fn invalidateFilterCache(self: *Palette) void {
    self.filter_cache_valid = false;
}

fn canonicalCacheMode(mode: Mode) Mode {
    return if (mode == .projects_delete) .projects else mode;
}

/// Rebuild the cached ranked index list only when mode, query, UI language,
/// or backing slice identity changes (P1-6). Keeps WM_PAINT / WM_MOUSEMOVE /
/// wheelScroll O(1) even on 25,000-file workspaces.
fn ensureFilterCacheFor(self: *Palette, raw_mode: Mode) void {
    const mode = canonicalCacheMode(raw_mode);
    if (mode == .search) return;

    const qlen = @min(self.text_len, self.text_buf.len);
    const pattern = self.text_buf[0..qlen];
    const i18n = @import("../i18n.zig");
    const qhash = fnv1aBytes(pattern);
    const file_ptr: usize = if (self.file_list.len > 0) @intFromPtr(self.file_list.ptr) else 0;
    const root_ptr: usize = if (self.file_list_root.len > 0) @intFromPtr(self.file_list_root.ptr) else 0;
    const theme_ptr: usize = if (self.theme_list.len > 0) @intFromPtr(self.theme_list.ptr) else 0;
    const proj_ptr: usize = if (self.project_list.len > 0) @intFromPtr(self.project_list.ptr) else 0;

    if (self.filter_cache_valid and
        self.filter_cache_mode == mode and
        self.filter_cache_lang == i18n.lang and
        self.filter_cache_query_len == qlen and
        self.filter_cache_query_hash == qhash and
        std.mem.eql(u8, self.filter_cache_query[0..self.filter_cache_query_len], pattern) and
        self.filter_cache_file_ptr == file_ptr and
        self.filter_cache_file_len == self.file_list.len and
        self.filter_cache_file_root_ptr == root_ptr and
        self.filter_cache_file_root_len == self.file_list_root.len and
        self.filter_cache_theme_ptr == theme_ptr and
        self.filter_cache_theme_len == self.theme_list.len and
        self.filter_cache_proj_ptr == proj_ptr and
        self.filter_cache_proj_len == self.project_list.len)
    {
        return;
    }

    var scores: [max_results]i32 = undefined;
    var n: usize = 0;
    var total: usize = 0;
    switch (mode) {
        .commands => {
            for (commands.all_commands, 0..) |cmd, idx| {
                const sc = commandScore(pattern, cmd);
                if (sc > 0) {
                    total += 1;
                    rankInsert(u32, self.filter_cache_indices[0..], scores[0..], &n, @intCast(idx), sc);
                }
            }
        },
        .files => {
            if (pattern.len == 0) {
                const take = @min(self.file_list.len, max_results);
                for (0..take) |idx| self.filter_cache_indices[idx] = @intCast(idx);
                n = take;
                total = self.file_list.len;
            } else {
                for (self.file_list, 0..) |f, idx| {
                    const sc = commands.fuzzyScore(pattern, self.fileDisplay(f));
                    if (sc > 0) {
                        total += 1;
                        rankInsert(u32, self.filter_cache_indices[0..], scores[0..], &n, @intCast(idx), sc);
                    }
                }
            }
        },
        .projects => {
            for (self.project_list, 0..) |p, idx| {
                const sc = projectScore(pattern, p);
                if (sc > 0) {
                    total += 1;
                    rankInsert(u32, self.filter_cache_indices[0..], scores[0..], &n, @intCast(idx), sc);
                }
            }
        },
        .themes => {
            for (self.theme_list, 0..) |t, idx| {
                const sc = commands.fuzzyScore(pattern, pathTail(t));
                if (sc > 0) {
                    total += 1;
                    rankInsert(u32, self.filter_cache_indices[0..], scores[0..], &n, @intCast(idx), sc);
                }
            }
        },
        .languages => {
            for (@import("../langs_data.zig").langs, 0..) |l, idx| {
                const sc = commands.fuzzyScore(pattern, l.name);
                if (sc > 0) {
                    total += 1;
                    rankInsert(u32, self.filter_cache_indices[0..], scores[0..], &n, @intCast(idx), sc);
                }
            }
        },
        .ui_langs => {
            for (uiLangLabels(), 0..) |l, idx| {
                const sc = commands.fuzzyScore(pattern, l);
                if (sc > 0) {
                    total += 1;
                    rankInsert(u32, self.filter_cache_indices[0..3], scores[0..3], &n, @intCast(idx), sc);
                }
            }
        },
        .search, .projects_delete => unreachable,
    }

    self.filter_cache_count = n;
    self.filter_cache_total = total;
    self.filter_cache_valid = true;
    self.filter_cache_mode = mode;
    self.filter_cache_lang = i18n.lang;
    @memcpy(self.filter_cache_query[0..qlen], pattern);
    self.filter_cache_query_len = qlen;
    self.filter_cache_query_hash = qhash;
    self.filter_cache_file_ptr = file_ptr;
    self.filter_cache_file_len = self.file_list.len;
    self.filter_cache_file_root_ptr = root_ptr;
    self.filter_cache_file_root_len = self.file_list_root.len;
    self.filter_cache_theme_ptr = theme_ptr;
    self.filter_cache_theme_len = self.theme_list.len;
    self.filter_cache_proj_ptr = proj_ptr;
    self.filter_cache_proj_len = self.project_list.len;
    self.filter_cache_rebuilds += 1;
}

/// Selectable entries in the current self.mode (capped at max_results like the
/// lists themselves — focus's dialog also windows its self.results).
pub fn matchCount(self: *Palette) usize {
    if (self.mode == .search) return @min(self.result_count, max_results);
    ensureFilterCacheFor(self, self.mode);
    return self.filter_cache_count;
}

/// Total item count for sizing (NOT capped — counts every match).
pub fn itemCount(self: *Palette) usize {
    if (self.mode == .search) return self.result_count;
    ensureFilterCacheFor(self, self.mode);
    return self.filter_cache_total;
}

pub fn nthCommand(self: *Palette, idx: usize) ?commands.Command {
    ensureFilterCacheFor(self, .commands);
    if (idx >= self.filter_cache_count) return null;
    const src_idx: usize = self.filter_cache_indices[idx];
    if (src_idx < commands.all_commands.len) return commands.all_commands[src_idx];
    return null;
}

pub fn nthFile(self: *Palette, idx: usize) ?[]const u8 {
    ensureFilterCacheFor(self, .files);
    if (idx >= self.filter_cache_count) return null;
    const src_idx: usize = self.filter_cache_indices[idx];
    if (src_idx < self.file_list.len) return self.file_list[src_idx];
    return null;
}

pub fn nthProject(self: *Palette, idx: usize) ?pal.ProjectItem {
    ensureFilterCacheFor(self, .projects);
    if (idx >= self.filter_cache_count) return null;
    const src_idx: usize = self.filter_cache_indices[idx];
    if (src_idx < self.project_list.len) return self.project_list[src_idx];
    return null;
}

pub fn nthTheme(self: *Palette, idx: usize) ?[]const u8 {
    ensureFilterCacheFor(self, .themes);
    if (idx >= self.filter_cache_count) return null;
    const src_idx: usize = self.filter_cache_indices[idx];
    if (src_idx < self.theme_list.len) return self.theme_list[src_idx];
    return null;
}

/// Interface-language picker entries (label form, for drawing/filtering).
fn uiLangLabels() [3][]const u8 {
    const i18n = @import("../i18n.zig");
    return .{ i18n.settingLabel(.system), i18n.settingLabel(.en), i18n.settingLabel(.zh) };
}

pub fn nthUiLang(self: *Palette, idx: usize) ?[]const u8 {
    ensureFilterCacheFor(self, .ui_langs);
    if (idx >= self.filter_cache_count) return null;
    const src_idx: usize = self.filter_cache_indices[idx];
    const labels = uiLangLabels();
    if (src_idx < labels.len) return labels[src_idx];
    return null;
}

/// Same ranking over the SETTINGS themselves (for the commit callback).
pub fn nthUiLangSetting(self: *Palette, idx: usize) ?@import("../i18n.zig").Setting {
    const i18n = @import("../i18n.zig");
    ensureFilterCacheFor(self, .ui_langs);
    if (idx >= self.filter_cache_count) return null;
    const src_idx: usize = self.filter_cache_indices[idx];
    const settings = [_]i18n.Setting{ .system, .en, .zh };
    if (src_idx < settings.len) return settings[src_idx];
    return null;
}

pub fn nthLanguage(self: *Palette, idx: usize) ?[]const u8 {
    ensureFilterCacheFor(self, .languages);
    if (idx >= self.filter_cache_count) return null;
    const src_idx: usize = self.filter_cache_indices[idx];
    const langs = @import("../langs_data.zig").langs;
    if (src_idx < langs.len) return langs[src_idx].name;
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

/// Collect matching commands ranked by focus's fuzzy score (cached O(1)).
pub fn filteredCommands(self: *Palette, out: []commands.Command) usize {
    ensureFilterCacheFor(self, .commands);
    const take = @min(out.len, self.filter_cache_count);
    for (0..take) |i| {
        out[i] = commands.all_commands[self.filter_cache_indices[i]];
    }
    return take;
}

pub fn filteredFiles(self: *Palette, out: [][]const u8) usize {
    ensureFilterCacheFor(self, .files);
    const take = @min(out.len, self.filter_cache_count);
    for (0..take) |i| {
        out[i] = self.file_list[self.filter_cache_indices[i]];
    }
    return take;
}

fn projectScore(pattern: []const u8, item: pal.ProjectItem) i32 {
    if (pattern.len == 0) return 1;
    const ns = commands.fuzzyScore(pattern, item.name);
    const ps = commands.fuzzyScore(pattern, item.path);
    if (ns > 0) return ns +| 10_000;
    return ps;
}

pub fn filteredProjects(self: *Palette, out: []pal.ProjectItem) usize {
    ensureFilterCacheFor(self, .projects);
    const take = @min(out.len, self.filter_cache_count);
    for (0..take) |i| {
        out[i] = self.project_list[self.filter_cache_indices[i]];
    }
    return take;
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
            const n = self.matchCount();
            if (n == 0) {
                self.close(true);
                return;
            }
            const cmd = self.nthCommand(@min(self.select_idx, n - 1)) orelse {
                self.close(true);
                return;
            };
            self.close(true);
            if (self.on_command) |cb| cb(self.host, cmd);
        },
        .files => {
            const n = self.matchCount();
            if (n == 0) {
                self.close(true);
                return;
            }
            const f = self.nthFile(@min(self.select_idx, n - 1)) orelse {
                self.close(true);
                return;
            };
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
            // Guard close with self.visible (P2-19): on_search_pick focusing
            // the owner can already close the palette via WM_KILLFOCUS.
            if (self.result_count == 0) return;
            const res = self.results[@min(self.select_idx, self.result_count - 1)];
            if (self.on_search_pick) |cb| cb(self.host, res);
            if (self.visible) self.close(true);
        },
        .projects, .projects_delete => {
            const n = self.matchCount();
            if (n == 0) {
                self.close(true);
                return;
            }
            const item = self.nthProject(@min(self.select_idx, n - 1)) orelse {
                self.close(true);
                return;
            };
            const is_delete = (self.mode == .projects_delete);
            self.close(true);
            if (is_delete) {
                if (self.on_project_delete) |cb| cb(self.host, item.path);
            } else {
                if (self.on_project) |cb| cb(self.host, item.path);
            }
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
    self.invalidateFilterCache();
    self.select_idx = 0;
    self.scroll = 0;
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
    self.invalidateFilterCache();
    self.select_idx = 0;
    self.scroll = 0;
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
        fn onPick(h: *anyopaque, _: pal.SearchResult) void {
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
