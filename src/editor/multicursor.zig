//! Editor multicursor operations (A6 split of editor.zig; architecture review
//! 2026-09-23 A6): plain functions on Editor, wired into the Editor struct
//! as decl aliases by editor.zig. Cross-group calls go through
//! self.method() and keep working regardless of home file.

const std = @import("std");
const ed = @import("../editor.zig");
const Editor = ed.Editor;
const Edit = ed.Edit;
const Buffer = @import("../buffer.zig").Buffer;
const CursorPos = @import("../editor.zig").CursorPos;
const DeleteDir = Editor.DeleteDir;
const SmallBuf = @import("../small_buf.zig").SmallBuf;
const linops = @import("linops.zig");
/// Multi-cursor helper routines operating on Editor's unified dynamic cursor slice.
pub fn sortDescByCursor(list: []CursorPos) void {
    std.mem.sort(CursorPos, list, {}, struct {
        fn lt(_: void, a: CursorPos, b: CursorPos) bool {
            return a.cursor > b.cursor;
        }
    }.lt);
}

fn findIndexBySeq(list: []const CursorPos, seq: u64) usize {
    for (list, 0..) |cp, i| {
        if (cp.seq == seq) return i;
    }
    return 0;
}

pub const CursorEditPlan = struct {
    del_start: usize,
    del_end: usize,
    insert: []const u8 = &.{},
    new_cursor: usize,
    new_anchor: usize,
    new_desired_col: usize = 0,
};

fn isEmptyPairAt(buf: *const Buffer, pos: usize) bool {
    if (pos == 0 or pos >= buf.len) return false;
    const prev = buf.atByte(pos - 1);
    const next = buf.atByte(pos);
    return (prev == '(' and next == ')') or
        (prev == '[' and next == ']') or
        (prev == '{' and next == '}') or
        (prev == '"' and next == '"') or
        (prev == '\'' and next == '\'');
}

/// Apply one edit plan per normalized cursor in linear O(N) time:
/// Pass 1 applies buffer mutations descending (with overlap watermark);
/// Pass 2 propagates cumulative signed deltas ascending and normalizes.
pub fn applyEditAcrossCursors(self: *Editor, buf: *const Buffer, plans: []const CursorEditPlan) !void {
    _ = buf;
    const src = self.allCursors();
    const n = plans.len;
    if (n == 0 or n != src.len) return;

    var has_buffer_edit = false;
    for (plans) |plan| {
        if (plan.del_end > plan.del_start or plan.insert.len > 0) {
            has_buffer_edit = true;
            break;
        }
    }

    var deltas_sb: SmallBuf(isize, 64) = .{};
    defer deltas_sb.deinit();
    var seqs_sb: SmallBuf(u64, 64) = .{};
    defer seqs_sb.deinit();
    var cursors_sb: SmallBuf(CursorPos, 64) = .{};
    defer cursors_sb.deinit();

    const deltas = try deltas_sb.ensure(self.allocator, n);
    const orig_seqs = try seqs_sb.ensure(self.allocator, n);
    const next_cursors = try cursors_sb.ensure(self.allocator, n);

    const old_primary_seq = self.primary().seq;
    const old_focus_seq = self.focusCursor().seq;
    for (src, 0..) |cp, i| orig_seqs[i] = cp.seq;

    if (n > 1) {
        try self.cursors_buf.ensureTotalCapacity(self.allocator, n);
    }

    if (!has_buffer_edit) {
        for (plans, 0..) |plan, idx| {
            next_cursors[idx] = .{
                .cursor = @min(plan.new_cursor, self.buffer.len),
                .anchor = @min(plan.new_anchor, self.buffer.len),
                .desired_col = plan.new_desired_col,
                .seq = orig_seqs[idx],
            };
        }
        const p_idx = findIndexBySeq(next_cursors, old_primary_seq);
        const f_idx = findIndexBySeq(next_cursors, old_focus_seq);
        try self.setCursors(next_cursors, p_idx, f_idx);
        return;
    }

    var net_growth: isize = 0;
    var max_need_gap: usize = 0;
    var sim_watermark: usize = std.math.maxInt(usize);
    var si: usize = n;
    while (si > 0) {
        si -= 1;
        const plan = plans[si];
        const s_raw = @min(plan.del_start, sim_watermark);
        const e_raw = @min(plan.del_end, sim_watermark);
        const eclipsed = (sim_watermark < plan.del_end) or (sim_watermark < plan.del_start);
        const s_clamped = @min(s_raw, self.buffer.len);
        const e_clamped = @min(e_raw, self.buffer.len);
        if (e_clamped > s_clamped) {
            net_growth -= @as(isize, @intCast(e_clamped - s_clamped));
        }
        sim_watermark = @min(sim_watermark, s_raw);
        if (!eclipsed and plan.insert.len > 0) {
            net_growth += @as(isize, @intCast(plan.insert.len));
            if (net_growth > 0) {
                max_need_gap = @max(max_need_gap, @as(usize, @intCast(net_growth)));
            }
        }
    }

    try self.reserveUndo(n * 2);
    try self.buffer.notifications.ensureUnusedCapacity(self.buffer.allocator, n * 2);
    if (max_need_gap > 0) try self.buffer.ensureGap(max_need_gap);
    self.checkForeignDrift();
    self.beginUndoGroup();
    var group_open = true;
    errdefer if (group_open) self.endUndoGroup();

    // Pass 1: apply mutations bottom-up (descending) so earlier offsets stay valid.
    var watermark: usize = std.math.maxInt(usize);
    var i: usize = n;
    while (i > 0) {
        i -= 1;
        const plan = plans[i];
        const s = @min(plan.del_start, watermark);
        const e = @min(plan.del_end, watermark);
        const eclipsed = (watermark < plan.del_end) or (watermark < plan.del_start);
        var actual_del: usize = 0;
        if (e > s) {
            try self.deleteRangeRecorded(s, e);
            actual_del = e - s;
        }
        watermark = @min(watermark, s);
        var actual_ins: usize = 0;
        if (!eclipsed and plan.insert.len > 0) {
            try self.insertAt(s, plan.insert);
            actual_ins = plan.insert.len;
        }
        deltas[i] = @as(isize, @intCast(actual_ins)) - @as(isize, @intCast(actual_del));
        const cur_local = if (eclipsed) watermark else plan.new_cursor;
        const anc_local = if (eclipsed) watermark else plan.new_anchor;
        next_cursors[i] = .{
            .cursor = cur_local,
            .anchor = anc_local,
            .desired_col = plan.new_desired_col,
            .seq = orig_seqs[i],
        };
    }

    // Pass 2: propagate cumulative signed deltas ascending in O(N).
    var cum: isize = 0;
    for (next_cursors, 0..) |*cp, idx| {
        const c_signed = @as(isize, @intCast(cp.cursor)) + cum;
        const a_signed = @as(isize, @intCast(cp.anchor)) + cum;
        cp.cursor = @min(@as(usize, @intCast(@max(@as(isize, 0), c_signed))), self.buffer.len);
        cp.anchor = @min(@as(usize, @intCast(@max(@as(isize, 0), a_signed))), self.buffer.len);
        cum += deltas[idx];
    }

    const p_idx = findIndexBySeq(next_cursors, old_primary_seq);
    const f_idx = findIndexBySeq(next_cursors, old_focus_seq);
    try self.setCursors(next_cursors, p_idx, f_idx);
    self.dirty = true;
    self.endUndoGroup();
    group_open = false;
}

/// Insert `text` at every cursor/selection inside one undo group.
pub fn insertTextMulti(self: *Editor, text: []const u8) !void {
    const src = self.allCursors();
    const n = src.len;
    var plans_sb: SmallBuf(CursorEditPlan, 64) = .{};
    defer plans_sb.deinit();
    const plans = try plans_sb.ensure(self.allocator, n);
    for (src, 0..) |cp, i| {
        const s = cp.start();
        const e = cp.end();
        plans[i] = .{
            .del_start = s,
            .del_end = e,
            .insert = text,
            .new_cursor = s + text.len,
            .new_anchor = s + text.len,
            .new_desired_col = 0,
        };
    }
    try self.applyEditAcrossCursors(self.buffer, plans);
}

/// Delete selection or one neighbor cluster (`\r\n`, empty auto-close pair on
/// backspace, or UTF-8 codepoint) at every cursor.
pub fn deleteAtAllCursors(self: *Editor, dir: DeleteDir) !void {
    const src = self.allCursors();
    const n = src.len;
    var plans_sb: SmallBuf(CursorEditPlan, 64) = .{};
    defer plans_sb.deinit();
    const plans = try plans_sb.ensure(self.allocator, n);
    for (src, 0..) |cp, i| {
        if (!cp.isEmpty()) {
            const s = cp.start();
            plans[i] = .{
                .del_start = s,
                .del_end = cp.end(),
                .new_cursor = s,
                .new_anchor = s,
            };
            continue;
        }
        if (dir == .left) {
            if (isEmptyPairAt(self.buffer, cp.cursor)) {
                plans[i] = .{
                    .del_start = cp.cursor - 1,
                    .del_end = cp.cursor + 1,
                    .new_cursor = cp.cursor - 1,
                    .new_anchor = cp.cursor - 1,
                };
            } else {
                const nb = ed.prevCluster(self.buffer, cp.cursor);
                plans[i] = .{
                    .del_start = nb,
                    .del_end = cp.cursor,
                    .new_cursor = nb,
                    .new_anchor = nb,
                    .new_desired_col = if (nb == cp.cursor) cp.desired_col else 0,
                };
            }
        } else {
            const nb = ed.nextCluster(self.buffer, cp.cursor);
            plans[i] = .{
                .del_start = cp.cursor,
                .del_end = nb,
                .new_cursor = cp.cursor,
                .new_anchor = cp.cursor,
                .new_desired_col = if (nb == cp.cursor) cp.desired_col else 0,
            };
        }
    }
    try self.applyEditAcrossCursors(self.buffer, plans);
}

fn deleteWordsAcrossCursors(self: *Editor, buf: *const Buffer, dir: DeleteDir) !void {
    const src = self.allCursors();
    const n = src.len;
    var plans_sb: SmallBuf(CursorEditPlan, 64) = .{};
    defer plans_sb.deinit();
    const plans = try plans_sb.ensure(self.allocator, n);
    for (src, 0..) |cp, i| {
        if (!cp.isEmpty()) {
            const s = cp.start();
            plans[i] = .{
                .del_start = s,
                .del_end = cp.end(),
                .new_cursor = s,
                .new_anchor = s,
            };
        } else if (dir == .left) {
            const b = ed.wordBoundaryLeft(buf, cp.cursor);
            plans[i] = .{
                .del_start = b,
                .del_end = cp.cursor,
                .new_cursor = b,
                .new_anchor = b,
            };
        } else {
            const b = ed.wordBoundaryRight(buf, cp.cursor);
            plans[i] = .{
                .del_start = cp.cursor,
                .del_end = b,
                .new_cursor = cp.cursor,
                .new_anchor = cp.cursor,
            };
        }
    }
    try self.applyEditAcrossCursors(buf, plans);
}

pub fn deleteWordLeft(self: *Editor, buf: *const Buffer) !void {
    return deleteWordsAcrossCursors(self, buf, .left);
}

pub fn deleteWordRight(self: *Editor, buf: *const Buffer) !void {
    return deleteWordsAcrossCursors(self, buf, .right);
}

/// Backspace at every cursor.
pub fn backspaceMulti(self: *Editor) !void {
    return self.deleteAtAllCursors(.left);
}

/// Delete-forward at every cursor.
pub fn deleteForwardMulti(self: *Editor) !void {
    return self.deleteAtAllCursors(.right);
}

/// Move every cursor vertically by one line.
pub fn moveAllVertical(self: *Editor, up: bool) void {
    self.moveVerticalSteps(1, up, false);
}

fn isWordCharClass(buf: *const Buffer, pos: usize) bool {
    const cp = buf.codepointAt(pos) orelse return false;
    return (ed.charClass(cp) & ed.CharClass.word) != 0;
}

fn isWholeWordMatch(buf: *const Buffer, start: usize, end: usize) bool {
    if (start > 0) {
        const p = buf.prevChar(start);
        if (isWordCharClass(buf, p)) return false;
    }
    if (end < buf.len and isWordCharClass(buf, end)) return false;
    return true;
}

fn overlapsOtherCursor(all: []const CursorPos, start: usize, end: usize, skip_idx: ?usize) bool {
    for (all, 0..) |cp, i| {
        if (skip_idx) |si| if (si == i) continue;
        const cs = cp.start();
        const ce = cp.end();
        if (cs == ce) {
            if (cs >= start and cs < end) return true;
        } else {
            if (!(end <= cs or start >= ce)) return true;
        }
    }
    return false;
}

/// Search [range_start, range_end) for exact byte sequence `text`.
fn scanRangeNextMatch(self: *const Editor, buf: *const Buffer, text: []const u8, range_start: usize, range_end: usize) ?usize {
    if (text.len == 0 or range_end <= range_start or range_end - range_start < text.len) return null;
    if (std.mem.indexOfScalar(u8, text, '\n') == null) {
        var line_sb: SmallBuf(u8, 16384) = .{};
        defer line_sb.deinit();

        const start_line = buf.byteToLineCol(range_start).line;
        const end_line = buf.byteToLineCol(range_end - 1).line;
        var line_i = start_line;
        while (line_i <= end_line) : (line_i += 1) {
            const lstart = buf.lineColToByte(line_i, 0);
            const need = buf.lineLenNoNewline(line_i) + 1;
            const dst = line_sb.ensureLossy(self.allocator, need);
            const content = buf.lineSlice(line_i, dst);

            const lo = if (line_i == start_line) range_start - lstart else 0;
            const hi = if (line_i == end_line) @min(content.len, range_end - lstart) else content.len;
            if (lo >= hi or hi - lo < text.len) continue;
            if (std.mem.indexOf(u8, content[lo..hi], text)) |idx| {
                return lstart + lo + idx;
            }
        }
        return null;
    }

    // Multi-line search: scan byte-by-byte over [range_start .. range_end - text.len + 1).
    const limit = range_end - text.len + 1;
    var p = range_start;
    while (p < limit) : (p += 1) {
        if (buf.atByte(p) != text[0]) continue;
        var k: usize = 1;
        while (k < text.len and buf.atByte(p + k) == text[k]) : (k += 1) {}
        if (k == text.len) return p;
    }
    return null;
}

fn findValidOccurrence(
    self: *const Editor,
    buf: *const Buffer,
    text: []const u8,
    from_pos: usize,
    whole_word: bool,
    skip_idx: ?usize,
) ?usize {
    const all = self.allCursors();
    const pass_starts = [2]usize{ @min(from_pos, buf.len), 0 };
    const pass_ends = [2]usize{ buf.len, @min(from_pos + text.len -| 1, buf.len) };
    for (0..2) |pass| {
        var pos = pass_starts[pass];
        const limit = pass_ends[pass];
        while (scanRangeNextMatch(self, buf, text, pos, limit)) |m| {
            if ((!whole_word or isWholeWordMatch(buf, m, m + text.len)) and
                !overlapsOtherCursor(all, m, m + text.len, skip_idx))
            {
                return m;
            }
            pos = m + 1;
            if (pos >= limit) break;
        }
    }
    return null;
}

/// Ctrl-D: select word under empty caret(s), or add the next occurrence (wrapping around).
pub fn selectWordOrAddCursor(self: *Editor, buf: *const Buffer) !void {
    self.col_sel = null;
    self.pushCursorHistory();
    var any_empty = false;
    for (self.allCursors()) |cp| {
        if (cp.isEmpty()) {
            any_empty = true;
            break;
        }
    }
    if (any_empty) {
        var any_expanded = false;
        var all_word = true;
        for (self.allCursorsMut()) |*c| {
            if (!c.isEmpty()) continue;
            if (ed.selectWordAt(buf, c.cursor)) |r| {
                const cp0 = buf.codepointAt(r.start) orelse 0;
                const cls = ed.charClass(cp0);
                if ((cls & ed.CharClass.space) != 0) continue;
                if ((cls & ed.CharClass.word) == 0) all_word = false;
                c.anchor = r.start;
                c.cursor = r.end;
                c.desired_col = buf.byteToLineCol(r.end).col;
                any_expanded = true;
            }
        }
        if (any_expanded) {
            self.word_match_whole = all_word;
            self.normalizeCursors();
        } else {
            self.word_match_whole = false;
        }
        return;
    }

    const fc = self.focusCursor();
    var tmp: SmallBuf(u8, 16384) = .{};
    defer tmp.deinit();
    const text = try linops.copyRangeInto(self, buf, fc.start(), fc.end(), &tmp);
    if (text.len == 0) return;

    if (self.word_match_whole == null) self.word_match_whole = false;
    if (self.cursorCount() >= ed.max_cursors) {
        self.cursor_limit_hit = true;
        return;
    }
    if (findValidOccurrence(self, buf, text, fc.end(), self.word_match_whole.?, null)) |pos| {
        const end_pos = pos + text.len;
        const new_cp: CursorPos = if (fc.isReversed())
            .{ .cursor = pos, .anchor = end_pos, .desired_col = buf.byteToLineCol(pos).col }
        else
            .{ .cursor = end_pos, .anchor = pos, .desired_col = buf.byteToLineCol(end_pos).col };
        self.addCursor(new_cp, true) catch |err| {
            if (err == error.TooManyCursors) self.cursor_limit_hit = true;
        };
    }
}

/// Scan for the next occurrence of text at/after from_pos (wraps once across same line too).
pub fn nextOccurrence(self: *Editor, buf: *const Buffer, text: []const u8, from_pos: usize) ?usize {
    if (text.len == 0) return null;
    if (scanRangeNextMatch(self, buf, text, @min(from_pos, buf.len), buf.len)) |m| return m;
    return scanRangeNextMatch(self, buf, text, 0, @min(from_pos + text.len -| 1, buf.len));
}

fn addCursorsToLineBoundary(self: *Editor, buf: *const Buffer, to_end: bool) void {
    self.col_sel = null;
    self.pushCursorHistory();
    const spans = linops.collectMergedLineSpans(self, buf, self.allocator) catch return;
    defer self.allocator.free(spans);

    var out: std.ArrayListUnmanaged(CursorPos) = .empty;
    defer out.deinit(self.allocator);
    for (spans) |sp| {
        var ln = sp.l1;
        while (ln <= sp.l2) : (ln += 1) {
            if (out.items.len >= ed.max_cursors) {
                self.cursor_limit_hit = true;
                break;
            }
            const lstart = buf.lineColToByte(ln, 0);
            var pos = if (to_end) lstart + buf.lineLenNoNewline(ln) else lstart;
            if (to_end and pos > lstart and pos < buf.len and buf.atByte(pos - 1) == '\r' and buf.atByte(pos) == '\n') {
                pos -= 1;
            }
            out.append(self.allocator, .{
                .cursor = pos,
                .anchor = pos,
                .desired_col = buf.byteToLineCol(pos).col,
                .seq = 0,
            }) catch break;
        }
        if (out.items.len >= ed.max_cursors) break;
    }
    if (out.items.len == 0) return;
    // Best-effort cursor placement: on OOM, existing cursors remain intact.
    self.setCursors(out.items, 0, out.items.len - 1) catch {};
}

/// Alt-Shift-I: replace selection/cursors with one caret at EOL of each spanned line.
pub fn addCursorsToLineEnds(self: *Editor, buf: *const Buffer) void {
    addCursorsToLineBoundary(self, buf, true);
}

/// Ctrl-Alt-Up/Down: advance every cursor to the adjacent line preserving sticky desired_col.
pub fn createCursorRelative(self: *Editor, buf: *const Buffer, up: bool) void {
    self.col_sel = null;
    const lc_total = buf.lineCount();
    if (lc_total <= 1) return;
    self.pushCursorHistory();

    const orig_prim_seq = self.primary().seq;
    const orig_foc_seq = self.focusCursor().seq;
    const src = self.allCursors();
    var next_list: std.ArrayListUnmanaged(CursorPos) = .empty;
    defer next_list.deinit(self.allocator);
    next_list.ensureTotalCapacity(self.allocator, @min(ed.max_cursors, src.len * 2)) catch return;
    for (src) |cp| next_list.appendAssumeCapacity(cp);

    var frontier_seq: u64 = orig_foc_seq;
    var frontier_pos: usize = if (up) std.math.maxInt(usize) else 0;
    var added_any = false;

    for (src) |cp| {
        const lc = buf.byteToLineCol(cp.cursor);
        if (up and lc.line == 0) continue;
        if (!up and lc.line + 1 >= lc_total) continue;
        const target = if (up) lc.line - 1 else lc.line + 1;
        const sticky = @max(cp.desired_col, lc.col);
        const lstart = buf.lineColToByte(target, 0);
        var pos = buf.lineColToByte(target, sticky);
        if (pos > lstart and pos < buf.len and buf.atByte(pos - 1) == '\r' and buf.atByte(pos) == '\n') {
            pos -= 1;
        }
        if (next_list.items.len >= ed.max_cursors) {
            self.cursor_limit_hit = true;
            break;
        }
        const seq = self.nextSeq();
        next_list.appendAssumeCapacity(.{
            .cursor = pos,
            .anchor = pos,
            .desired_col = sticky,
            .seq = seq,
        });
        if (!added_any or (up and pos < frontier_pos) or (!up and pos > frontier_pos)) {
            frontier_pos = pos;
            frontier_seq = seq;
            added_any = true;
        }
    }
    if (!added_any) return;
    self.setCursors(next_list.items, self.primary_index, self.focus_index) catch return;
    const all = self.allCursors();
    self.primary_index = findIndexBySeq(all, orig_prim_seq);
    self.focus_index = findIndexBySeq(all, frontier_seq);
}

/// swap_selections: exchange cursor and anchor across ALL cursors.
pub fn swapSelections(self: *Editor) void {
    self.col_sel = null;
    for (self.allCursorsMut()) |*c| {
        const tmp = c.cursor;
        c.cursor = c.anchor;
        c.anchor = tmp;
        c.desired_col = self.buffer.byteToLineCol(c.cursor).col;
    }
}

/// revert_select_word_or_create_another_cursor: drop the highest-seq extra cursor.
pub fn removeLastExtraCursor(self: *Editor) void {
    self.col_sel = null;
    if (!self.isMultiCursor()) return;
    self.pushCursorHistory();
    const all = self.allCursors();
    var max_i: usize = 0;
    var max_seq: u64 = 0;
    for (all, 0..) |cp, i| {
        if (i == self.primary_index) continue;
        if (cp.seq >= max_seq) {
            max_seq = cp.seq;
            max_i = i;
        }
    }
    if (max_i == self.primary_index) return;
    _ = self.cursors_buf.orderedRemove(max_i);
    if (self.primary_index > max_i) self.primary_index -= 1;
    if (self.cursors_buf.items.len == 1) {
        const only = self.cursors_buf.items[0];
        self.setSingle(only.cursor, only.anchor, only.desired_col);
        return;
    }
    if (self.focus_index == max_i or self.focus_index >= self.cursors_buf.items.len) {
        var next_focus: usize = self.primary_index;
        var best_seq: u64 = 0;
        for (self.cursors_buf.items, 0..) |cp, i| {
            if (cp.seq >= best_seq) {
                best_seq = cp.seq;
                next_focus = i;
            }
        }
        self.focus_index = next_focus;
    } else if (self.focus_index > max_i) {
        self.focus_index -= 1;
    }
}

/// move_selection_to_next_word: replace highest-seq cursor with next valid occurrence (Ctrl+Y).
pub fn moveSelectionToNextWord(self: *Editor, buf: *const Buffer) !void {
    self.col_sel = null;
    const all = self.allCursors();
    var hi_i: usize = 0;
    var hi_seq: u64 = 0;
    for (all, 0..) |cp, i| {
        if (cp.seq >= hi_seq) {
            hi_seq = cp.seq;
            hi_i = i;
        }
    }
    const hi_cp = all[hi_i];
    if (hi_cp.isEmpty()) {
        try selectWordOrAddCursor(self, buf);
        return;
    }
    self.pushCursorHistory();
    var tmp: SmallBuf(u8, 16384) = .{};
    defer tmp.deinit();
    const text = try linops.copyRangeInto(self, buf, hi_cp.start(), hi_cp.end(), &tmp);
    if (text.len == 0) return;

    if (self.word_match_whole == null) self.word_match_whole = false;
    if (findValidOccurrence(self, buf, text, hi_cp.end(), self.word_match_whole.?, hi_i)) |pos| {
        const end_pos = pos + text.len;
        const mut_cs = self.allCursorsMut();
        const new_seq = self.nextSeq();
        const reversed = hi_cp.isReversed();
        const new_cur = if (reversed) pos else end_pos;
        const new_anc = if (reversed) end_pos else pos;
        mut_cs[hi_i] = .{
            .cursor = new_cur,
            .anchor = new_anc,
            .desired_col = buf.byteToLineCol(new_cur).col,
            .seq = new_seq,
        };
        const orig_prim_seq = if (hi_i == self.primary_index) new_seq else self.primary().seq;
        self.normalizeCursors();
        self.primary_index = findIndexBySeq(self.allCursors(), orig_prim_seq);
        self.focus_index = findIndexBySeq(self.allCursors(), new_seq);
    }
}

/// select_all_occurrences: select all occurrences of focus selection (or token at empty caret).
pub fn selectAllOccurrences(self: *Editor, buf: *const Buffer) !void {
    self.col_sel = null;
    self.pushCursorHistory();
    var fc = self.focusCursor();
    const orig_prim_start = self.primary().start();
    var whole = self.word_match_whole orelse false;
    var pat_start = fc.start();
    var pat_end = fc.end();
    if (fc.isEmpty()) {
        const r = ed.selectWordAt(buf, fc.cursor) orelse return;
        const cp0 = buf.codepointAt(r.start) orelse 0;
        const cls = ed.charClass(cp0);
        if ((cls & ed.CharClass.space) != 0) return;
        whole = (cls & ed.CharClass.word) != 0;
        self.word_match_whole = whole;
        pat_start = r.start;
        pat_end = r.end;
    } else if (self.word_match_whole == null) {
        self.word_match_whole = false;
    }

    var tmp: SmallBuf(u8, 16384) = .{};
    defer tmp.deinit();
    const text = try linops.copyRangeInto(self, buf, pat_start, pat_end, &tmp);
    if (text.len == 0) return;

    var matches: std.ArrayListUnmanaged(CursorPos) = .empty;
    defer matches.deinit(self.allocator);
    var prim_idx: usize = 0;
    var from: usize = 0;
    const reversed = fc.isReversed();
    while (scanRangeNextMatch(self, buf, text, from, buf.len)) |pos| {
        const end_pos = pos + text.len;
        if (!whole or isWholeWordMatch(buf, pos, end_pos)) {
            if (matches.items.len >= ed.max_cursors) {
                self.cursor_limit_hit = true;
                break;
            }
            if (pos == orig_prim_start or (pos <= orig_prim_start and orig_prim_start < end_pos)) {
                prim_idx = matches.items.len;
            }
            const cur_p = if (reversed) pos else end_pos;
            const anc_p = if (reversed) end_pos else pos;
            try matches.append(self.allocator, .{
                .cursor = cur_p,
                .anchor = anc_p,
                .desired_col = buf.byteToLineCol(cur_p).col,
                .seq = 0,
            });
            from = end_pos;
        } else {
            from = pos + 1;
        }
        if (from >= buf.len) break;
    }
    if (matches.items.len == 0) return;
    try self.setCursors(matches.items, prim_idx, matches.items.len - 1);
}

/// align_cursors (focus Alt-A): pad each cursor's line so the cursors line up in the same column.
pub fn alignCursors(self: *Editor, buf: *const Buffer) !void {
    if (!self.isMultiCursor()) return;
    const all = self.allCursors();
    const n = all.len;
    var cols_sb: SmallBuf(usize, 64) = .{};
    defer cols_sb.deinit();
    const cols = try cols_sb.ensure(self.allocator, n);
    var max_col: usize = 0;
    for (all, 0..) |cp, i| {
        cols[i] = buf.byteToLineCol(cp.cursor).col;
        if (cols[i] > max_col) max_col = cols[i];
    }
    var max_pad: usize = 0;
    for (cols) |c| max_pad = @max(max_pad, max_col - c);
    if (max_pad == 0) return;

    const spaces = try self.allocator.alloc(u8, max_pad);
    defer self.allocator.free(spaces);
    @memset(spaces, ' ');

    var plans_sb: SmallBuf(CursorEditPlan, 64) = .{};
    defer plans_sb.deinit();
    const plans = try plans_sb.ensure(self.allocator, n);
    for (all, 0..) |cp, i| {
        const pad = max_col - cols[i];
        plans[i] = .{
            .del_start = cp.cursor,
            .del_end = cp.cursor,
            .insert = spaces[0..pad],
            .new_cursor = cp.cursor + pad,
            .new_anchor = cp.cursor + pad,
            .new_desired_col = max_col,
        };
    }
    try self.applyEditAcrossCursors(buf, plans);
}

/// add_cursors_to_line_starts (focus Alt-Shift-Ctrl-I).
pub fn addCursorsToLineStarts(self: *Editor, buf: *const Buffer) void {
    addCursorsToLineBoundary(self, buf, false);
}

test "applyEditAcrossCursors preserves multi-cursors on pre-reserve and mid-loop OOM" {
    const alloc = std.testing.allocator;
    const orig_cs = [_]CursorPos{
        .{ .cursor = 3, .anchor = 0, .seq = 1 },
        .{ .cursor = 7, .anchor = 4, .seq = 2 },
        .{ .cursor = 11, .anchor = 8, .seq = 3 },
    };

    // 1. OOM on buffer.notifications pre-reservation fails before touching buffer or cursors.
    {
        var failing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = 10_000 });
        const fa = failing.allocator();
        var buf = try Buffer.init(fa, "aaa bbb ccc");
        defer buf.deinit();
        var e = Editor.init(fa, &buf);
        defer e.deinit();
        try e.setCursors(&orig_cs, 0, 2);
        try e.reserveUndo(orig_cs.len * 2);

        buf.notifications.deinit(fa);
        buf.notifications = .empty;
        failing.fail_index = failing.alloc_index;
        try std.testing.expectError(error.OutOfMemory, e.insertTextMulti("XX"));
        failing.fail_index = 10_000;

        var out: [32]u8 = undefined;
        try std.testing.expectEqualStrings("aaa bbb ccc", buf.copyRange(0, buf.len, &out));
        try std.testing.expectEqual(@as(usize, 3), e.cursorCount());
        try std.testing.expectEqual(@as(u32, 0), e.undo_group);
        try std.testing.expectEqual(@as(usize, 3), e.allCursors()[0].cursor);
        try std.testing.expectEqual(@as(usize, 7), e.allCursors()[1].cursor);
        try std.testing.expectEqual(@as(usize, 11), e.allCursors()[2].cursor);
    }

    // 2. OOM on buffer.ensureGap pre-reservation fails before touching buffer or cursors.
    {
        var failing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = 10_000 });
        const fa = failing.allocator();
        var buf = try Buffer.init(fa, "aaa bbb ccc");
        defer buf.deinit();
        var e = Editor.init(fa, &buf);
        defer e.deinit();
        try e.setCursors(&orig_cs, 0, 2);
        try e.reserveUndo(orig_cs.len * 2);
        try buf.notifications.ensureUnusedCapacity(fa, orig_cs.len * 2);

        const big = try alloc.alloc(u8, buf.gap_len + 16);
        defer alloc.free(big);
        @memset(big, 'Z');

        failing.fail_index = failing.alloc_index;
        try std.testing.expectError(error.OutOfMemory, e.insertTextMulti(big));
        failing.fail_index = 10_000;

        var out: [32]u8 = undefined;
        try std.testing.expectEqualStrings("aaa bbb ccc", buf.copyRange(0, buf.len, &out));
        try std.testing.expectEqual(@as(usize, 3), e.cursorCount());
        try std.testing.expectEqual(@as(u32, 0), e.undo_group);
    }

    // 3. Exhaustive OOM sweep across every allocation (including mid-loop deleteRangeRecorded /
    // insertAt) must never collapse multi-cursors via deleteRangeRecorded's setSinglePos.
    var fail_off: usize = 0;
    while (fail_off < 16) : (fail_off += 1) {
        var failing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = 10_000 });
        const fa = failing.allocator();
        var buf = try Buffer.init(fa, "aaa bbb ccc");
        defer buf.deinit();
        var e = Editor.init(fa, &buf);
        defer e.deinit();
        try e.setCursors(&orig_cs, 0, 2);

        failing.fail_index = failing.alloc_index + fail_off;
        if (e.insertTextMulti("XX")) |_| {
            failing.fail_index = 10_000;
            var out: [32]u8 = undefined;
            try std.testing.expectEqualStrings("XX XX XX", buf.copyRange(0, buf.len, &out));
            try std.testing.expectEqual(@as(usize, 3), e.cursorCount());
            try std.testing.expectEqual(@as(u32, 0), e.undo_group);
            break;
        } else |err| {
            failing.fail_index = 10_000;
            try std.testing.expectEqual(error.OutOfMemory, err);
            try std.testing.expectEqual(@as(usize, 3), e.cursorCount());
            try std.testing.expectEqual(@as(u32, 0), e.undo_group);
        }
    }
    try std.testing.expect(fail_off < 16);
}
