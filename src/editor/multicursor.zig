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
    var undo_ops: usize = 0;
    for (plans) |plan| {
        if (plan.del_end > plan.del_start) {
            has_buffer_edit = true;
            undo_ops += 1;
        }
        if (plan.insert.len > 0) {
            has_buffer_edit = true;
            undo_ops += 1;
        }
    }

    var deltas_stack: [64]isize = undefined;
    var seqs_stack: [64]u64 = undefined;
    var cursors_stack: [64]CursorPos = undefined;
    var deltas_heap: ?[]isize = null;
    var seqs_heap: ?[]u64 = null;
    var cursors_heap: ?[]CursorPos = null;
    defer if (deltas_heap) |h| self.allocator.free(h);
    defer if (seqs_heap) |h| self.allocator.free(h);
    defer if (cursors_heap) |h| self.allocator.free(h);

    const deltas: []isize = if (n <= 64) deltas_stack[0..n] else blk: {
        deltas_heap = try self.allocator.alloc(isize, n);
        break :blk deltas_heap.?;
    };
    const orig_seqs: []u64 = if (n <= 64) seqs_stack[0..n] else blk: {
        seqs_heap = try self.allocator.alloc(u64, n);
        break :blk seqs_heap.?;
    };
    const next_cursors: []CursorPos = if (n <= 64) cursors_stack[0..n] else blk: {
        cursors_heap = try self.allocator.alloc(CursorPos, n);
        break :blk cursors_heap.?;
    };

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

    try self.reserveUndo(undo_ops);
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
    var plans_stack: [64]CursorEditPlan = undefined;
    var plans_heap: ?[]CursorEditPlan = null;
    defer if (plans_heap) |h| self.allocator.free(h);
    const plans: []CursorEditPlan = if (n <= 64) plans_stack[0..n] else blk: {
        plans_heap = try self.allocator.alloc(CursorEditPlan, n);
        break :blk plans_heap.?;
    };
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
    var plans_stack: [64]CursorEditPlan = undefined;
    var plans_heap: ?[]CursorEditPlan = null;
    defer if (plans_heap) |h| self.allocator.free(h);
    const plans: []CursorEditPlan = if (n <= 64) plans_stack[0..n] else blk: {
        plans_heap = try self.allocator.alloc(CursorEditPlan, n);
        break :blk plans_heap.?;
    };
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
    var plans_stack: [64]CursorEditPlan = undefined;
    var plans_heap: ?[]CursorEditPlan = null;
    defer if (plans_heap) |h| self.allocator.free(h);
    const plans: []CursorEditPlan = if (n <= 64) plans_stack[0..n] else blk: {
        plans_heap = try self.allocator.alloc(CursorEditPlan, n);
        break :blk plans_heap.?;
    };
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

/// Move every cursor vertically by delta lines (per-cursor desired col).
pub fn moveAllVertical(self: *Editor, up: bool) void {
    const src = self.allCursors();
    const out = self.allocator.dupe(CursorPos, src) catch return;
    defer self.allocator.free(out);
    for (out) |*cp| {
        const lc = self.buffer.byteToLineCol(cp.cursor);
        var target_line = lc.line;
        if (up) {
            if (lc.line == 0) {
                cp.cursor = self.buffer.lineColToByte(0, 0);
                cp.anchor = cp.cursor;
                cp.desired_col = 0;
                continue;
            }
            target_line -= 1;
        } else {
            if (lc.line + 1 >= self.buffer.lineCount()) continue;
            target_line += 1;
        }
        cp.cursor = self.buffer.lineColToByte(target_line, cp.desired_col);
        cp.anchor = cp.cursor;
    }
    self.setCursors(out, self.primary_index, self.focus_index) catch {};
}

/// Ctrl-D: select word, or add the next occurrence as another cursor.
pub fn selectWordOrAddCursor(self: *Editor, buf: *const Buffer) !void {
    if (!self.hasSelection()) {
        // select word under the primary cursor
        if (ed.selectWordAt(buf, self.primary().cursor)) |r| {
            self.setSingleSelection(r.start, r.end);
        }
        return;
    }
    var tmp: [16384]u8 = undefined;
    var heap: ?[]u8 = null;
    defer if (heap) |h| self.allocator.free(h);
    const sel = self.selection();
    const text = self.copyRangeBig(buf, sel.start, sel.end, &tmp, &heap);
    if (text.len == 0) return;
    // continue from the FARTHEST selection end among all cursors
    var from_pos = sel.end;
    for (self.allCursors()) |cp| {
        if (cp.anchor != cp.cursor) {
            const e = cp.end();
            if (e > from_pos) from_pos = e;
        }
    }
    var at: ?usize = self.nextOccurrence(buf, text, from_pos);
    if (at == null) at = self.nextOccurrence(buf, text, 0); // wrap
    if (at) |pos| {
        // skip occurrences already covered by a cursor's selection
        var dup = false;
        for (self.allCursors()) |cp| {
            if (cp.start() == pos) dup = true;
        }
        if (!dup) {
            self.addCursor(.{
                .cursor = pos + text.len,
                .anchor = pos,
            }, true) catch {};
        }
    }
}

/// Scan for the next occurrence of text at/after from_pos (wraps once).
pub fn nextOccurrence(self: *Editor, buf: *const Buffer, text: []const u8, from_pos: usize) ?usize {
    var line_buf: [16384]u8 = undefined;
    var heap: ?[]u8 = null;
    var heap_cap: usize = 0;
    defer if (heap) |h| self.allocator.free(h);
    const start_line = buf.byteToLineCol(from_pos).line;
    var pass: usize = 0;
    while (pass < 2) : (pass += 1) {
        var line_i = if (pass == 0) start_line else 0;
        const end_line = if (pass == 0) buf.lineCount() else start_line;
        while (line_i < end_line) : (line_i += 1) {
            const content = if (buf.lineLenNoNewline(line_i) + 1 > line_buf.len) blk: {
                // long line: heap, grown to fit EACH line - reusing the
                // first allocation for a longer line sliced it past its
                // capacity and the copy overflowed the heap (adversarial
                // review r2, P0-8).
                const need = buf.lineLenNoNewline(line_i) + 1;
                if (need > heap_cap) {
                    if (heap) |h| self.allocator.free(h);
                    heap = self.allocator.alloc(u8, need) catch break :blk buf.lineSlice(line_i, &line_buf);
                    heap_cap = need;
                }
                break :blk buf.lineSlice(line_i, heap.?[0..need]);
            } else buf.lineSlice(line_i, &line_buf);
            const from_col = if (pass == 0 and line_i == start_line)
                buf.byteToLineCol(from_pos).col
            else
                0;
            if (from_col > content.len) continue;
            if (std.mem.indexOf(u8, content[from_col..], text)) |idx| {
                return buf.lineColToByte(line_i, 0) + from_col + idx;
            }
        }
    }
    return null;
}

/// Alt-Shift-I: add a cursor at the end of every spanned line.
pub fn addCursorsToLineEnds(self: *Editor, buf: *const Buffer) void {
    const span = self.selectionLineSpan(buf);
    var ln = span.l1;
    while (ln <= span.l2) : (ln += 1) {
        const end = buf.lineColToByte(ln, std.math.maxInt(usize));
        self.addCursor(.{ .cursor = end, .anchor = end }, true) catch break;
    }
}

/// Ctrl-Shift-Up/Down: add another cursor one line above/below.
pub fn createCursorRelative(self: *Editor, buf: *const Buffer, up: bool) void {
    const f = self.focusCursor();
    const lc = buf.byteToLineCol(f.cursor);
    var target = lc.line;
    if (up) {
        if (lc.line == 0) return;
        target -= 1;
    } else {
        if (lc.line + 1 >= buf.lineCount()) return;
        target += 1;
    }
    const pos = buf.lineColToByte(target, f.desired_col);
    self.addCursor(.{ .cursor = pos, .anchor = pos, .desired_col = f.desired_col }, true) catch return;
}

/// swap_selections: caret and anchor exchange places.
pub fn swapSelections(self: *Editor) void {
    const p = self.primary();
    self.setPrimaryAt(p.anchor, p.cursor, p.desired_col);
}

/// revert_select_word_or_create_another_cursor: drop the most recent
/// extra cursor (undoes one Ctrl+D).
pub fn removeLastExtraCursor(self: *Editor) void {
    if (!self.isMultiCursor()) return;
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

/// move_selection_to_next_word: move the primary selection to the next
/// occurrence of the selected word (Ctrl+Y in focus).
pub fn moveSelectionToNextWord(self: *Editor, buf: *const Buffer) !void {
    if (!self.hasSelection()) return;
    var tmp: [16384]u8 = undefined;
    var heap: ?[]u8 = null;
    defer if (heap) |h| self.allocator.free(h);
    const sel = self.selection();
    const text = self.copyRangeBig(buf, sel.start, sel.end, &tmp, &heap);
    if (text.len == 0) return;
    var at: ?usize = self.nextOccurrence(buf, text, sel.end);
    if (at == null) at = self.nextOccurrence(buf, text, 0);
    if (at) |pos| {
        self.setPrimaryAt(pos + text.len, pos, buf.byteToLineCol(pos + text.len).col);
    }
}

/// select_all_occurrences: add a selection over every occurrence of the
/// primary selection's text (focus Ctrl+Shift+A).
pub fn selectAllOccurrences(self: *Editor, buf: *const Buffer) !void {
    if (!self.hasSelection()) return;
    var tmp: [16384]u8 = undefined;
    var heap: ?[]u8 = null;
    defer if (heap) |h| self.allocator.free(h);
    const sel = self.selection();
    const text = self.copyRangeBig(buf, sel.start, sel.end, &tmp, &heap);
    if (text.len == 0) return;
    self.clearExtraCursors();
    var from: usize = 0;
    while (self.nextOccurrence(buf, text, from)) |pos| {
        if (pos != sel.start) {
            self.addCursor(.{ .cursor = pos + text.len, .anchor = pos }, false) catch break;
        }
        from = pos + text.len;
        if (from >= buf.len) break;
    }
}

/// align_cursors (focus Alt-A): pad each cursor's line so the cursors line up in the same column.
pub fn alignCursors(self: *Editor, buf: *const Buffer) !void {
    if (!self.isMultiCursor()) return;
    const all = self.allCursors();
    const n = all.len;
    var cols_stack: [64]usize = undefined;
    var cols_heap: ?[]usize = null;
    defer if (cols_heap) |h| self.allocator.free(h);
    const cols: []usize = if (n <= 64) cols_stack[0..n] else blk: {
        cols_heap = try self.allocator.alloc(usize, n);
        break :blk cols_heap.?;
    };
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

    var plans_stack: [64]CursorEditPlan = undefined;
    var plans_heap: ?[]CursorEditPlan = null;
    defer if (plans_heap) |h| self.allocator.free(h);
    const plans: []CursorEditPlan = if (n <= 64) plans_stack[0..n] else blk: {
        plans_heap = try self.allocator.alloc(CursorEditPlan, n);
        break :blk plans_heap.?;
    };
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
    const span = self.selectionLineSpan(buf);
    var ln = span.l1;
    while (ln <= span.l2) : (ln += 1) {
        const start = buf.lineColToByte(ln, 0);
        self.addCursor(.{ .cursor = start, .anchor = start }, true) catch break;
    }
}
