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

/// Insert at EVERY cursor (typed with multi-cursors). Applies
/// bottom-up so earlier positions stay valid.
pub fn insertTextMulti(self: *Editor, text: []const u8) !void {
    self.checkForeignDrift(); // r5 P1-2: before the group opens
    const src = self.allCursors();
    const n = src.len;
    const all = try self.allocator.dupe(CursorPos, src);
    defer self.allocator.free(all);
    const old_primary_seq = self.primary().seq;
    const old_focus_seq = self.focusCursor().seq;
    sortDescByCursor(all);
    self.beginUndoGroup(); // one Ctrl+Z undoes the whole multi-insert
    defer self.endUndoGroup();
    const out = try self.allocator.alloc(CursorPos, n);
    defer self.allocator.free(out);
    var watermark: usize = std.math.maxInt(usize);
    for (all, 0..) |cp, i| {
        // Overlap guard (backspaceMulti's M11 pattern): when one
        // selection swallows another cursor, positions below an applied
        // deletion are stale - clamp to the deletion watermark instead of
        // deleting/inserting at offsets that no longer exist (adversarial
        // review r2, P0-10).
        var pos = @min(cp.cursor, watermark);
        const anchor = @min(cp.anchor, watermark);
        if (anchor != pos) {
            const s = @min(anchor, pos);
            const e = @max(anchor, pos);
            try self.deleteRangeRecorded(s, e);
            watermark = @min(watermark, s);
            pos = s;
        }
        // Atomic record+mutation per cursor (fixes-recheck P2 #7).
        try self.reserveUndo(1); // before dupe: a failed reserve cannot leak the copy
        const record_text = try self.allocator.dupe(u8, text);
        self.buffer.insert(pos, text) catch |e| {
            self.allocator.free(record_text); // insert OOM used to leak the record copy (fixes-recheck §五 P3)
            return e;
        };
        self.pushUndo(.{ .kind = .insert, .pos = pos, .text = record_text }) catch unreachable; // capacity reserved above
        self.clearRedo();
        out[i] = .{
            .cursor = pos + text.len,
            .anchor = pos + text.len,
            .desired_col = 0,
            .seq = cp.seq,
        };
    }
    const p_idx = findIndexBySeq(out, old_primary_seq);
    const f_idx = findIndexBySeq(out, old_focus_seq);
    self.dirty = true;
    self.setCursors(out, p_idx, f_idx) catch {};
}

/// Delete at every cursor — the shared body of backspaceMulti and
/// deleteForwardMulti (architecture review 2026-09-26, B5): the two
/// clones differed only in which neighbor char bounds the deletion and
/// which side the caret lands on.
pub fn deleteAtAllCursors(self: *Editor, dir: DeleteDir) !void {
    self.checkForeignDrift(); // r6 P3: BEFORE the group opens, matching insertTextMulti
    const src = self.allCursors();
    const n = src.len;
    const all = try self.allocator.dupe(CursorPos, src);
    defer self.allocator.free(all);
    const old_primary_seq = self.primary().seq;
    const old_focus_seq = self.focusCursor().seq;
    sortDescByCursor(all);
    const out = try self.allocator.alloc(CursorPos, n);
    defer self.allocator.free(out);
    // Overlap guard : when one cursor's selection contains another
    // cursor, positions below an applied deletion are stale. Applied
    // desc, so clamp every later cursor to the highest deleted start.
    var watermark: usize = std.math.maxInt(usize);
    self.beginUndoGroup();
    defer self.endUndoGroup();
    for (all, 0..) |cp, i| {
        const cur = @min(cp.cursor, watermark);
        const anc = @min(cp.anchor, watermark);
        if (anc != cur) {
            const s = @min(anc, cur);
            const e = @max(anc, cur);
            try self.deleteRangeRecorded(s, e);
            watermark = @min(watermark, s);
            out[i] = .{ .cursor = s, .anchor = s, .desired_col = 0, .seq = cp.seq };
            continue;
        }
        // the neighbor char bounds the deletion; the caret lands on its
        // far side (back of the deleted span for backspace, front for
        // delete-forward)
        const nb = if (dir == .left) self.buffer.prevChar(cur) else self.buffer.nextChar(cur);
        if (nb == cur) {
            out[i] = .{ .cursor = cur, .anchor = cur, .desired_col = cp.desired_col, .seq = cp.seq };
            continue;
        }
        if (dir == .left) {
            try self.deleteRangeRecorded(nb, cur);
            watermark = @min(watermark, nb);
            out[i] = .{ .cursor = nb, .anchor = nb, .desired_col = 0, .seq = cp.seq };
        } else {
            try self.deleteRangeRecorded(cur, nb);
            watermark = @min(watermark, cur);
            out[i] = .{ .cursor = cur, .anchor = cur, .desired_col = 0, .seq = cp.seq };
        }
    }
    const p_idx = findIndexBySeq(out, old_primary_seq);
    const f_idx = findIndexBySeq(out, old_focus_seq);
    self.dirty = true;
    self.setCursors(out, p_idx, f_idx) catch {};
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

/// align_cursors (focus Alt-A): pad each extra cursor's line so the
/// cursors line up in the same column.
pub fn alignCursors(self: *Editor, buf: *Buffer) !void {
    if (!self.isMultiCursor()) return;
    self.checkForeignDrift(); // r5 P1-2: before the group opens
    const all = self.allCursors();
    const n = all.len;
    const cols = try self.allocator.alloc(usize, n);
    defer self.allocator.free(cols);
    var max_col: usize = 0;
    for (all, 0..) |cp, i| {
        cols[i] = buf.byteToLineCol(cp.cursor).col;
        if (cols[i] > max_col) max_col = cols[i];
    }
    // apply bottom-up
    const idx = try self.allocator.alloc(usize, n);
    defer self.allocator.free(idx);
    for (0..n) |i| idx[i] = i;
    std.mem.sort(usize, idx, all, struct {
        fn lt(list: []const CursorPos, a: usize, b: usize) bool {
            return list[a].cursor > list[b].cursor;
        }
    }.lt);
    // Atomic record+mutation per cursor (fixes-recheck r2 P1 #1: this
    // was the FIFTH unrecorded write path — align then Ctrl+Z replayed
    // stale offsets, silently corrupting text). One undo group so the
    // whole alignment rewinds as a single step, mirroring
    // insertTextMulti; reserve covers the pushes (max one per cursor).
    self.beginUndoGroup();
    defer self.endUndoGroup();
    var idx_count: usize = 0;
    for (idx) |i| {
        if (max_col > cols[i]) idx_count += 1;
    }
    if (idx_count == 0) return; // nothing to pad: keep redo + clean flag intact (fixes-recheck r4 P3 #b)
    try self.reserveUndo(idx_count); // exactly one push per padding cursor (fixes-recheck r3 P3 #4)
    for (idx) |i| {
        const pad = max_col - cols[i];
        if (pad == 0) continue;
        const spaces = try self.allocator.alloc(u8, pad);
        defer self.allocator.free(spaces);
        @memset(spaces, ' ');
        // dupe BEFORE the mutation (fixes-recheck r3 P2 #2: the old
        // order left an applied-but-unrecorded insert on dupe OOM)
        const record_text = try self.allocator.dupe(u8, spaces);
        errdefer self.allocator.free(record_text);
        try self.buffer.insert(all[i].cursor, spaces);
        self.pushUndo(.{ .kind = .insert, .pos = all[i].cursor, .text = record_text }) catch unreachable; // capacity reserved above
    }
    self.clearRedo();
    self.dirty = true;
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
