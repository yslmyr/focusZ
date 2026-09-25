//! Editor multicursor operations (A6 split of editor.zig; architecture review
//! 2026-09-23 A6): plain functions on Editor, wired into the Editor struct
//! as decl aliases by editor.zig. Cross-group calls go through
//! self.method() and keep working regardless of home file.

const std = @import("std");
const ed = @import("../editor.zig");
const Editor = ed.Editor;
const Edit = ed.Edit;
const Buffer = @import("../buffer.zig").Buffer;
const CursorPos = Editor.CursorPos;
const DeleteDir = Editor.DeleteDir;
    pub fn cursorCount(self: *Editor) usize {
        return 1 + self.extra_cursors.items.len;
    }

    pub fn clearExtraCursors(self: *Editor) void {
        self.extra_cursors.clearRetainingCapacity();
    }

    /// Primary first, then extras. Returns count.
    pub fn getAllCursors(self: *Editor, out: []CursorPos) usize {
        if (out.len == 0) return 0;
        out[0] = .{ .cursor = self.cursor, .anchor = self.anchor, .desired_col = self.desired_col };
        var n: usize = 1;
        for (self.extra_cursors.items) |ec| {
            if (n >= out.len) break;
            out[n] = .{ .cursor = ec.cursor, .anchor = ec.anchor, .desired_col = ec.desired_col };
            n += 1;
        }
        return n;
    }

    pub fn writeBackCursors(self: *Editor, list: []CursorPos) void {
        self.cursor = list[0].cursor;
        self.anchor = list[0].anchor;
        self.desired_col = list[0].desired_col;
        self.extra_cursors.clearRetainingCapacity();
        for (list[1..]) |cp| {
            self.extra_cursors.append(self.allocator, .{
                .cursor = cp.cursor,
                .anchor = cp.anchor,
                .desired_col = cp.desired_col,
            }) catch break;
        }
    }

    pub fn sortDescByCursor(list: []CursorPos) void {
        std.mem.sort(CursorPos, list, {}, struct {
            fn lt(_: void, a: CursorPos, b: CursorPos) bool {
                return a.cursor > b.cursor;
            }
        }.lt);
    }

    /// Drop cursors at duplicate positions. The ORIGINAL primary (index 0
    /// before the sort) stays primary — re-electing the lowest position made
    /// the user's caret jump to another line .
    pub fn mergeCursors(self: *Editor) void {
        const Tagged = struct { cp: CursorPos, primary: bool };
        var all: [64]CursorPos = undefined;
        const n = self.getAllCursors(&all);
        if (n <= 1) return;
        var tagged: [64]Tagged = undefined;
        for (all[0..n], 0..) |cp, i| tagged[i] = .{ .cp = cp, .primary = i == 0 };
        std.mem.sort(Tagged, tagged[0..n], {}, struct {
            fn lt(_: void, a: Tagged, b: Tagged) bool {
                return a.cp.cursor < b.cp.cursor;
            }
        }.lt);
        var out: [64]CursorPos = undefined;
        var primary_seen = false;
        var m: usize = 0;
        var last: ?usize = null;
        for (tagged[0..n]) |t| {
            if (last != null and last.? == t.cp.cursor) continue; // duplicate position
            last = t.cp.cursor;
            if (t.primary) {
                // primary goes to slot 0; shift what's there to the end
                if (m > 0) {
                    out[m] = out[0];
                }
                out[0] = t.cp;
                if (m > 0) m += 1 else m = 1;
                primary_seen = true;
            } else {
                if (m == 0 and primary_seen) m = 1; // unreachable, keeps clarity
                out[m] = t.cp;
                m += 1;
            }
        }
        if (!primary_seen) m = m; // primary always exists (index 0 input)
        self.writeBackCursors(out[0..m]);
    }

    /// Insert at EVERY cursor (typed with multi-cursors). Applies
    /// bottom-up so earlier positions stay valid.
    pub fn insertTextMulti(self: *Editor, text: []const u8) !void {
        self.checkForeignDrift(); // r5 P1-2: before the group opens
        if (self.cursorCount() > 64) self.cursor_overflow = true; // r6 P1-4: every [64]-consuming op notes the cap here
        var all: [64]CursorPos = undefined;
        const n = self.getAllCursors(&all);
        sortDescByCursor(all[0..n]);
        self.beginUndoGroup(); // one Ctrl+Z undoes the whole multi-insert
        defer self.endUndoGroup();
        var new_pos: [64]usize = undefined;
        var new_anchor: [64]usize = undefined;
        var watermark: usize = std.math.maxInt(usize);
        for (all[0..n], 0..) |cp, i| {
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
            new_pos[i] = pos + text.len;
            new_anchor[i] = pos + text.len;
        }
        // rebuild: lowest position becomes the primary
        // (all[] was sorted desc; new_pos follows that order)
        self.extra_cursors.clearRetainingCapacity();
        const lowest = n - 1;
        self.cursor = new_pos[lowest];
        self.anchor = new_anchor[lowest];
        var i: usize = lowest;
        while (i > 0) {
            i -= 1;
            self.extra_cursors.append(self.allocator, .{ .cursor = new_pos[i], .anchor = new_anchor[i] }) catch break;
        }
        self.dirty = true;
        self.mergeCursors();
    }

    /// Delete at every cursor — the shared body of backspaceMulti and
    /// deleteForwardMulti (architecture review 2026-09-26, B5): the two
    /// clones differed only in which neighbor char bounds the deletion and
    /// which side the caret lands on.
    pub fn deleteAtAllCursors(self: *Editor, dir: DeleteDir) !void {
        self.checkForeignDrift(); // r6 P3: BEFORE the group opens, matching insertTextMulti
        if (self.cursorCount() > 64) self.cursor_overflow = true; // r6 P1-4: backspace/delete truncation notices too
        var all: [64]CursorPos = undefined;
        const n = self.getAllCursors(&all);
        sortDescByCursor(all[0..n]);
        var out: [64]CursorPos = undefined;
        // Overlap guard : when one cursor's selection contains another
        // cursor, positions below an applied deletion are stale. Applied
        // desc, so clamp every later cursor to the highest deleted start.
        var watermark: usize = std.math.maxInt(usize);
        self.beginUndoGroup();
        defer self.endUndoGroup();
        for (all[0..n], 0..) |cp, i| {
            const cur = @min(cp.cursor, watermark);
            const anc = @min(cp.anchor, watermark);
            if (anc != cur) {
                const s = @min(anc, cur);
                const e = @max(anc, cur);
                try self.deleteRangeRecorded(s, e);
                watermark = @min(watermark, s);
                out[i] = .{ .cursor = s, .anchor = s, .desired_col = 0 };
                continue;
            }
            // the neighbor char bounds the deletion; the caret lands on its
            // far side (back of the deleted span for backspace, front for
            // delete-forward)
            const nb = if (dir == .left) self.buffer.prevChar(cur) else self.buffer.nextChar(cur);
            if (nb == cur) {
                out[i] = .{ .cursor = cur, .anchor = cur, .desired_col = cp.desired_col };
                continue;
            }
            if (dir == .left) {
                try self.deleteRangeRecorded(nb, cur);
                watermark = @min(watermark, nb);
                out[i] = .{ .cursor = nb, .anchor = nb, .desired_col = 0 };
            } else {
                try self.deleteRangeRecorded(cur, nb);
                watermark = @min(watermark, cur);
                out[i] = .{ .cursor = cur, .anchor = cur, .desired_col = 0 };
            }
        }
        // positions shifted only for cursors ABOVE deletions; applied desc so unshifted
        self.writeBackCursors(out[0..n]);
        self.dirty = true;
        self.mergeCursors();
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
        if (self.cursorCount() > 64) self.cursor_overflow = true; // r6 P1-4: movement truncation notices too
        var all: [64]CursorPos = undefined;
        const n = self.getAllCursors(&all);
        for (all[0..n]) |*cp| {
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
        self.writeBackCursors(all[0..n]);
        self.mergeCursors();
    }

    /// Ctrl-D: select word, or add the next occurrence as another cursor.
    pub fn selectWordOrAddCursor(self: *Editor, buf: *const Buffer) !void {
        if (!self.hasSelection()) {
            // select word under the primary cursor
            if (ed.selectWordAt(buf, self.cursor)) |r| {
                self.anchor = r.start;
                self.cursor = r.end;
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
        for (self.extra_cursors.items) |ec| {
            if (ec.anchor != ec.cursor) {
                const e = @max(ec.anchor, ec.cursor);
                if (e > from_pos) from_pos = e;
            }
        }
        var at: ?usize = self.nextOccurrence(buf, text, from_pos);
        if (at == null) at = self.nextOccurrence(buf, text, 0); // wrap
        if (at) |pos| {
            // skip occurrences already covered by a cursor's selection
            var dup = false;
            if (pos == sel.start) dup = true;
            for (self.extra_cursors.items) |ec| {
                if (@min(ec.anchor, ec.cursor) == pos) dup = true;
            }
            if (!dup) {
                self.extra_cursors.append(self.allocator, .{
                    .cursor = pos + text.len,
                    .anchor = pos,
                }) catch {};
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
            const col = buf.lineLenNoNewline(ln);
            _ = col;
            self.extra_cursors.append(self.allocator, .{ .cursor = end, .anchor = end }) catch break;
        }
        self.mergeCursors();
    }

    /// Ctrl-Shift-Up/Down: add another cursor one line above/below.
    pub fn createCursorRelative(self: *Editor, buf: *const Buffer, up: bool) void {
        const lc = buf.byteToLineCol(self.cursor);
        var target = lc.line;
        if (up) {
            if (lc.line == 0) return;
            target -= 1;
        } else {
            if (lc.line + 1 >= buf.lineCount()) return;
            target += 1;
        }
        const pos = buf.lineColToByte(target, self.desired_col);
        self.extra_cursors.append(self.allocator, .{ .cursor = pos, .anchor = pos, .desired_col = self.desired_col }) catch return;
        self.mergeCursors();
    }

    /// swap_selections: caret and anchor exchange places.
    pub fn swapSelections(self: *Editor) void {
        const t = self.anchor;
        self.anchor = self.cursor;
        self.cursor = t;
    }

    /// revert_select_word_or_create_another_cursor: drop the most recent
    /// extra cursor (undoes one Ctrl+D).
    pub fn removeLastExtraCursor(self: *Editor) void {
        if (self.extra_cursors.items.len > 0) {
            const last = self.extra_cursors.pop().?;
            _ = last;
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
            self.anchor = pos;
            self.cursor = pos + text.len;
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
                self.extra_cursors.append(self.allocator, .{ .cursor = pos + text.len, .anchor = pos }) catch break;
            }
            from = pos + text.len;
            if (from >= buf.len) break;
        }
    }

    /// align_cursors (focus Alt-A): pad each extra cursor's line so the
    /// cursors line up in the same column.
    pub fn alignCursors(self: *Editor, buf: *Buffer) !void {
        if (self.extra_cursors.items.len == 0) return;
        if (self.cursorCount() > 64) self.cursor_overflow = true; // r6 P1-4
        self.checkForeignDrift(); // r5 P1-2: before the group opens
        var all: [64]CursorPos = undefined;
        const n = self.getAllCursors(&all);
        // column of each cursor on its line
        var cols: [64]usize = undefined;
        var max_col: usize = 0;
        for (all[0..n], 0..) |cp, i| {
            cols[i] = buf.byteToLineCol(cp.cursor).col;
            if (cols[i] > max_col) max_col = cols[i];
        }
        // apply bottom-up
        var idx: [64]usize = undefined;
        for (0..n) |i| idx[i] = i;
        std.mem.sort(usize, idx[0..n], @as([]const CursorPos, all[0..n]), struct {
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
        for (idx[0..n]) |i| {
            if (max_col > cols[i]) idx_count += 1;
        }
        if (idx_count == 0) return; // nothing to pad: keep redo + clean flag intact (fixes-recheck r4 P3 #b)
        try self.reserveUndo(idx_count); // exactly one push per padding cursor (fixes-recheck r3 P3 #4)
        for (idx[0..n]) |i| {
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
            self.extra_cursors.append(self.allocator, .{ .cursor = start, .anchor = start }) catch break;
        }
        self.mergeCursors();
    }

