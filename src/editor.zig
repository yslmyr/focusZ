// Editor state: cursor, selection, undo/redo.
// (focus's src/editors.jai + src/history.jai equivalent)
const std = @import("std");
const Allocator = std.mem.Allocator;
const Buffer = @import("buffer.zig").Buffer;

pub const ExtraCursor = struct {
    cursor: usize,
    anchor: usize,
    desired_col: usize = 0,
};

const Edit = struct {
    kind: enum { insert, delete },
    pos: usize,
    text: []u8, // owned copy
    group: u32 = 0, // undo group: entries with the same id undo as ONE step

    fn deinit(self: *Edit, allocator: Allocator) void {
        allocator.free(self.text);
    }
};

/// focus keeps the viewport ON the editor (src/editors.jai: Editor has a
/// Viewport) — scroll state belongs to the viewing context, never to a
/// global that must be saved/restored across pane switches. splitPane
/// creates a NEW editor over the same buffer (focus's duplicate_editor
/// copies cursors and the viewport), so every pane scrolls independently.
pub const EditorViewport = struct {
    scroll_line: usize = 0,
    scroll_x: f32 = 0, // horizontal scroll in px
    scroll_px: f32 = 0, // applied viewport top, in px
    scroll_px_target: f32 = 0, // tween target, in px
    scroll_anim_start: f32 = 0,
    scroll_anim_t0: u64 = 0,
    scroll_anim_active: bool = false,
    scroll_yoff: f32 = 0, // sub-row draw offset, in (-lh, 0]
};

pub const Editor = struct {
    viewport: EditorViewport = .{},
    allocator: Allocator,
    buffer: *Buffer,
    cursor: usize = 0, // PRIMARY cursor (multi-cursor: extras live below)
    anchor: usize = 0,
    desired_col: usize = 0,
    extra_cursors: std.ArrayList(ExtraCursor) = .empty,
    undo_stack: std.ArrayList(Edit) = .empty,
    redo_stack: std.ArrayList(Edit) = .empty,
    dirty: bool = false,
    // Undo grouping : 0 = no group open (each push is its own step);
    // between begin/endUndoGroup every push shares one id and undo/redo
    // rewinds the whole group at once (multi-cursor input, indent, ...).
    undo_group: u32 = 0,
    next_group: u32 = 1,

    pub fn init(allocator: Allocator, buffer: *Buffer) Editor {
        return .{ .allocator = allocator, .buffer = buffer };
    }

    pub fn deinit(self: *Editor) void {
        for (self.undo_stack.items) |*e| e.deinit(self.allocator);
        for (self.redo_stack.items) |*e| e.deinit(self.allocator);
        self.undo_stack.deinit(self.allocator);
        self.redo_stack.deinit(self.allocator);
        self.extra_cursors.deinit(self.allocator);
    }

    const max_undo_entries = 4096; // bound undo memory on long sessions

    /// Group every push between here and endUndoGroup into one undo step.
    pub fn beginUndoGroup(self: *Editor) void {
        self.undo_group = self.next_group;
        self.next_group +%= 1;
    }

    pub fn endUndoGroup(self: *Editor) void {
        self.undo_group = 0;
    }

    // ---- selection ----

    pub fn hasSelection(self: *const Editor) bool {
        return self.anchor != self.cursor;
    }

    pub fn selection(self: *const Editor) struct { start: usize, end: usize } {
        return .{ .start = @min(self.anchor, self.cursor), .end = @max(self.anchor, self.cursor) };
    }

    fn clearSelection(self: *Editor) void {
        self.anchor = self.cursor;
    }

    // ---- multi-cursor ----

    pub const CursorPos = struct { cursor: usize, anchor: usize, desired_col: usize };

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

    fn writeBackCursors(self: *Editor, list: []CursorPos) void {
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

    fn sortDescByCursor(list: []CursorPos) void {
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

    /// Copy [start, end) from the buffer without the silent-truncation data
    /// loss of the old fixed [16384] stack buffers : ranges larger than
    /// `stack` are copied through a heap allocation owned by the caller.
    /// Usage:
    /// var heap: ?[]u8 = null;
    /// defer if (heap) |h| self.allocator.free(h);
    /// const text = self.copyRangeBig(buf, start, end, &stack_buf, &heap);
    fn copyRangeBig(self: *Editor, buf: *const Buffer, start: usize, end: usize, stack: []u8, heap: *?[]u8) []const u8 {
        const need = end - start;
        if (need <= stack.len) return buf.copyRange(start, end, stack);
        // OOM must refuse, not hand back a truncated copy: callers delete the
        // full range afterwards, so the old fallback reintroduced the exact
        // H2 data-loss this helper exists to prevent.
        const h = self.allocator.alloc(u8, need) catch
            @panic("out of memory copying a large edit range ");
        heap.* = h;
        return buf.copyRange(start, end, h);
    }

    // ---- edits ----

    pub fn insertText(self: *Editor, text: []const u8) !void {
        if (self.extra_cursors.items.len > 0) return self.insertTextMulti(text);
        if (self.hasSelection()) try self.deleteSelection();
        const pos = self.cursor;
        // Record BEFORE the mutation (same OOM hole as deleteRangeRecorded):
        // dupe + push first, so a failed allocation cannot leave inserted
        // text without an undo entry.
        try self.pushUndo(.{ .kind = .insert, .pos = pos, .text = try self.allocator.dupe(u8, text) });
        self.clearRedo();
        try self.buffer.insert(pos, text);
        self.cursor = pos + text.len;
        self.anchor = self.cursor;
        self.dirty = true;
    }

    /// Insert a newline, inheriting the current line's leading whitespace
    /// (focus-style auto-indent).
    pub fn insertNewlineAutoIndent(self: *Editor, buf: *const Buffer) !void {
        var line_buf: [8192]u8 = undefined;
        const lc = buf.byteToLineCol(self.cursor);
        const content = buf.lineSlice(lc.line, &line_buf);
        // leading whitespace up to the cursor column (or full indent)
        var indent_len: usize = 0;
        while (indent_len < content.len and (content[indent_len] == ' ' or content[indent_len] == '\t')) {
            indent_len += 1;
        }
        // if cursor is inside the indent region, only indent up to the cursor
        if (lc.col < indent_len) indent_len = lc.col;
        // +2 slack: 1 newline byte + up to 8192 indent bytes (the old
        // [8192] buffer overflowed by exactly one byte on a full-width
        // all-whitespace line).
        var with_nl: [8194]u8 = undefined;
        with_nl[0] = '\n';
        @memcpy(with_nl[1 .. 1 + indent_len], content[0..indent_len]);
        try self.insertText(with_nl[0 .. 1 + indent_len]);
    }

    /// Insert at EVERY cursor (typed with multi-cursors). Applies
    /// bottom-up so earlier positions stay valid.
    fn insertTextMulti(self: *Editor, text: []const u8) !void {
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
            try self.buffer.insert(pos, text);
            try self.pushUndo(.{ .kind = .insert, .pos = pos, .text = try self.allocator.dupe(u8, text) });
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

    /// Backspace at every cursor (bottom-up).
    /// Delete direction shared by backspace/delete-forward (B5).
    pub const DeleteDir = enum { left, right };

    /// Delete at every cursor — the shared body of backspaceMulti and
    /// deleteForwardMulti (architecture review 2026-09-26, B5): the two
    /// clones differed only in which neighbor char bounds the deletion and
    /// which side the caret lands on.
    pub fn deleteAtAllCursors(self: *Editor, dir: DeleteDir) !void {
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
            if (selectWordAt(buf, self.cursor)) |r| {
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
    fn nextOccurrence(self: *Editor, buf: *const Buffer, text: []const u8, from_pos: usize) ?usize {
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

    /// Line text of the line containing pos (with newline), for
    /// whole-line copy/cut when nothing is selected (focus behavior).
    pub fn currentLineRange(self: *Editor, buf: *const Buffer) struct { start: usize, end: usize } {
        const lc = buf.byteToLineCol(self.cursor);
        const start = buf.lineColToByte(lc.line, 0);
        var end = start + buf.lineLenNoNewline(lc.line);
        if (lc.line + 1 < buf.lineCount()) end += 1; // include the newline
        return .{ .start = start, .end = end };
    }

    /// Delete [start, end) with undo recording (public, used by cut).
    pub fn deleteRangePublic(self: *Editor, start: usize, end: usize) !void {
        try self.deleteRangeRecorded(start, end);
    }

    // ---- line operations (focus's editing commands) ----

    /// Lines spanned by the selection (or the cursor's line when empty).
    fn selectionLineSpan(self: *Editor, buf: *const Buffer) struct { l1: usize, l2: usize } {
        if (!self.hasSelection()) {
            const l = buf.byteToLineCol(self.cursor).line;
            return .{ .l1 = l, .l2 = l };
        }
        const sel = self.selection();
        const l1 = buf.byteToLineCol(sel.start).line;
        var l2 = buf.byteToLineCol(sel.end).line;
        if (l2 > l1) {
            const end_lc = buf.byteToLineCol(sel.end);
            if (end_lc.col == 0) l2 -= 1; // ends at line start: exclude it
        }
        if (l2 < l1) l2 = l1;
        return .{ .l1 = l1, .l2 = l2 };
    }

    fn lineBlockRange(buf: *const Buffer, l1: usize, l2: usize) struct { start: usize, end: usize } {
        const start = buf.lineColToByte(l1, 0);
        var end = buf.lineColToByte(l2, std.math.maxInt(usize));
        if (l2 + 1 < buf.lineCount()) end += 1; // include the newline
        return .{ .start = start, .end = end };
    }

    /// Insert text at an arbitrary position (not the cursor).
    fn insertAt(self: *Editor, pos: usize, text: []const u8) !void {
        try self.buffer.insert(pos, text);
        try self.pushUndo(.{ .kind = .insert, .pos = pos, .text = try self.allocator.dupe(u8, text) });
        self.clearRedo();
        self.dirty = true;
    }

    /// Proper duplicate: insert a copy of the line block right after it.
    pub fn duplicateLinesBelow(self: *Editor, buf: *const Buffer) !void {
        const span = self.selectionLineSpan(buf);
        const r = lineBlockRange(buf, span.l1, span.l2);
        var tmp: [16384]u8 = undefined;
        var heap: ?[]u8 = null;
        defer if (heap) |h| self.allocator.free(h);
        const text = self.copyRangeBig(buf, r.start, r.end, &tmp, &heap);
        if (text.len == 0) return;
        self.beginUndoGroup();
        defer self.endUndoGroup();
        try self.insertAt(r.end, text);
        self.cursor = r.end + text.len;
        self.anchor = r.end; // select the duplicate
    }

    /// Alt-Up / Alt-Down: move the spanned lines up/down one line.
    pub fn moveLines(self: *Editor, buf: *const Buffer, up: bool) !void {
        const span = self.selectionLineSpan(buf);
        const r = lineBlockRange(buf, span.l1, span.l2);
        self.beginUndoGroup();
        defer self.endUndoGroup();
        if (up) {
            if (span.l1 == 0) return;
            const prev_start = buf.lineColToByte(span.l1 - 1, 0);
            var tmp: [16384]u8 = undefined;
            var heap: ?[]u8 = null;
            defer if (heap) |h| self.allocator.free(h);
            const text = self.copyRangeBig(buf, r.start, r.end, &tmp, &heap);
            try self.deleteRangeRecorded(r.start, r.end);
            try self.insertAt(prev_start, text);
            self.anchor = prev_start;
            self.cursor = prev_start + text.len;
        } else {
            if (span.l2 + 1 >= buf.lineCount()) return;
            const next_r = lineBlockRange(buf, span.l2 + 1, span.l2 + 1);
            var tmp: [16384]u8 = undefined;
            var tmp2: [16384]u8 = undefined;
            var heap1: ?[]u8 = null;
            var heap2: ?[]u8 = null;
            defer if (heap1) |h| self.allocator.free(h);
            defer if (heap2) |h| self.allocator.free(h);
            const cur_text = self.copyRangeBig(buf, r.start, r.end, &tmp, &heap1);
            const next_text = self.copyRangeBig(buf, r.end, next_r.end, &tmp2, &heap2);
            try self.deleteRangeRecorded(r.start, next_r.end);
            try self.insertAt(r.start, next_text);
            try self.insertAt(r.start + next_text.len, cur_text);
            self.anchor = r.start + next_text.len;
            self.cursor = self.anchor + cur_text.len;
        }
    }

    /// Ctrl-J: join the current line with the next (drop newline + indent).
    pub fn joinLines(self: *Editor, buf: *const Buffer) !void {
        const lc = buf.byteToLineCol(self.cursor);
        if (lc.line + 1 >= buf.lineCount()) return;
        const nl_pos = buf.lineColToByte(lc.line, std.math.maxInt(usize));
        const next_start = nl_pos + 1;
        var tmp: [8192]u8 = undefined;
        const next_line = buf.lineSlice(lc.line + 1, &tmp);
        var ws: usize = 0;
        while (ws < next_line.len and (next_line[ws] == ' ' or next_line[ws] == '\t')) ws += 1;
        const del_end = if (next_start + ws < buf.len) next_start + ws else buf.len;
        if (del_end > nl_pos) try self.deleteRangeRecorded(nl_pos, del_end);
        self.cursor = nl_pos;
        self.anchor = nl_pos;
    }

    const indent_unit = "    "; // 4 spaces (focus tab_size)

    /// Ctrl-] : indent the spanned lines by one unit.
    pub fn indentLines(self: *Editor, buf: *const Buffer) !void {
        const span = self.selectionLineSpan(buf);
        self.beginUndoGroup(); // whole-block indent = one undo step
        defer self.endUndoGroup();
        var ln = span.l1;
        while (ln <= span.l2) : (ln += 1) {
            const pos = buf.lineColToByte(ln, 0);
            try self.insertAt(pos, indent_unit);
        }
    }

    /// Ctrl-[ : unindent the spanned lines by up to one unit.
    pub fn unindentLines(self: *Editor, buf: *const Buffer) !void {
        const span = self.selectionLineSpan(buf);
        self.beginUndoGroup();
        defer self.endUndoGroup();
        var ln = span.l1;
        while (ln <= span.l2) : (ln += 1) {
            var tmp: [8192]u8 = undefined;
            const content = buf.lineSlice(ln, &tmp);
            var n: usize = 0;
            var width: usize = 0;
            while (n < content.len and width < indent_unit.len) {
                if (content[n] == ' ') {
                    width += 1;
                    n += 1;
                } else if (content[n] == '\t') {
                    width = indent_unit.len; // a tab consumes the whole unit
                    n += 1;
                    break;
                } else break;
            }
            if (n > 0) {
                const pos = buf.lineColToByte(ln, 0);
                try self.deleteRangeRecorded(pos, pos + n);
            }
        }
    }

    /// Ctrl-/ : toggle line comments (//) over the spanned lines.
    pub fn toggleComment(self: *Editor, buf: *const Buffer) !void {
        const span = self.selectionLineSpan(buf);
        // are all non-empty lines commented?
        var all_commented = true;
        var any_nonempty = false;
        {
            var ln = span.l1;
            while (ln <= span.l2) : (ln += 1) {
                var tmp: [8192]u8 = undefined;
                const content = buf.lineSlice(ln, &tmp);
                var i: usize = 0;
                while (i < content.len and (content[i] == ' ' or content[i] == '\t')) i += 1;
                if (i >= content.len) continue; // blank line: ignore
                any_nonempty = true;
                if (i + 1 < content.len and content[i] == '/' and content[i + 1] == '/') continue;
                all_commented = false;
            }
        }
        if (!any_nonempty) return;
        self.beginUndoGroup();
        defer self.endUndoGroup();
        var ln = span.l1;
        while (ln <= span.l2) : (ln += 1) {
            var tmp: [8192]u8 = undefined;
            const content = buf.lineSlice(ln, &tmp);
            var i: usize = 0;
            while (i < content.len and (content[i] == ' ' or content[i] == '\t')) i += 1;
            if (i >= content.len) continue;
            const pos = buf.lineColToByte(ln, i);
            if (all_commented) {
                // remove "// " or "//"
                const del: usize = if (i + 2 < content.len and content[i + 2] == ' ') 3 else 2;
                try self.deleteRangeRecorded(pos, pos + del);
            } else {
                try self.insertAt(pos, "// ");
            }
        }
    }

    /// Ctrl-L : select the spanned lines.
    pub fn selectLine(self: *Editor, buf: *const Buffer) void {
        const lc = buf.byteToLineCol(self.cursor);
        self.anchor = buf.lineColToByte(lc.line, 0);
        self.cursor = self.anchor + buf.lineLenNoNewline(lc.line);
    }

    /// Ctrl-Delete / Ctrl-Backspace: delete to line end / start.
    pub fn deleteToLineEnd(self: *Editor, buf: *const Buffer) !void {
        if (self.hasSelection()) {
            try self.deleteSelection();
            return;
        }
        const lc = buf.byteToLineCol(self.cursor);
        const end = buf.lineColToByte(lc.line, std.math.maxInt(usize));
        if (end > self.cursor) try self.deleteRangeRecorded(self.cursor, end);
    }

    pub fn deleteToLineStart(self: *Editor, buf: *const Buffer) !void {
        if (self.hasSelection()) {
            try self.deleteSelection();
            return;
        }
        const lc = buf.byteToLineCol(self.cursor);
        const start = buf.lineColToByte(lc.line, 0);
        if (start < self.cursor) try self.deleteRangeRecorded(start, self.cursor);
    }

    /// Ctrl-U : cycle case lower -> UPPER -> Title over the selection.
    pub fn changeCaseCycle(self: *Editor, buf: *const Buffer) !void {
        if (!self.hasSelection()) return;
        const sel = self.selection();
        var tmp: [16384]u8 = undefined;
        var heap: ?[]u8 = null;
        defer if (heap) |h| self.allocator.free(h);
        const text = self.copyRangeBig(buf, sel.start, sel.end, &tmp, &heap);
        if (text.len == 0) return;
        // detect current state: any lowercase -> to upper; else any upper -> title; else lower
        var has_lower = false;
        var has_upper = false;
        for (text) |ch| {
            if (ch >= 'a' and ch <= 'z') has_lower = true;
            if (ch >= 'A' and ch <= 'Z') has_upper = true;
        }
        // Case output can exceed the stack buffer when the selection is
        // huge — write into a heap buffer mirroring `text` .
        var out_stack: [16384]u8 = undefined;
        var out_heap: ?[]u8 = null;
        defer if (out_heap) |h| self.allocator.free(h);
        const out: []u8 = if (text.len > out_stack.len) blk: {
            const h = self.allocator.alloc(u8, text.len) catch return;
            out_heap = h;
            break :blk h;
        } else out_stack[0..text.len];
        if (has_lower) {
            for (text, 0..) |ch, i| out[i] = std.ascii.toUpper(ch);
        } else if (has_upper) {
            // Title: capitalize first letter of each word
            var prev_letter = false;
            for (text, 0..) |ch, i| {
                if (std.ascii.isAlphabetic(ch)) {
                    out[i] = if (prev_letter) std.ascii.toLower(ch) else std.ascii.toUpper(ch);
                    prev_letter = true;
                } else {
                    out[i] = ch;
                    prev_letter = false;
                }
            }
        } else {
            for (text, 0..) |ch, i| out[i] = std.ascii.toLower(ch);
        }
        self.beginUndoGroup();
        defer self.endUndoGroup();
        try self.deleteRangeRecorded(sel.start, sel.end);
        try self.insertAt(sel.start, out[0..text.len]);
        self.anchor = sel.start;
        self.cursor = sel.start + text.len;
    }

    /// Ctrl-Enter : new line below without breaking the current one.
    pub fn newLineBelow(self: *Editor, buf: *const Buffer) !void {
        const lc = buf.byteToLineCol(self.cursor);
        const line_end = buf.lineColToByte(lc.line, std.math.maxInt(usize));
        self.cursor = line_end;
        self.anchor = line_end;
        try self.insertNewlineAutoIndent(buf);
    }

    fn deleteRangeRecorded(self: *Editor, start: usize, end: usize) !void {
        if (start >= end) return;
        const alloc_len = end - start;
        const text = try self.allocator.alloc(u8, alloc_len);
        const copied = self.buffer.copyRange(start, end, text);
        // The undo entry must own an EXACT-length allocation: copyRange may
        // copy fewer bytes than requested, and freeing a sub-slice trips the
        // allocator canary . Shrink in place when they differ.
        const exact: []u8 = if (copied.len == alloc_len)
            text
        else if (self.allocator.realloc(text, copied.len)) |shrunk|
            shrunk
        else |_|
            text[0..copied.len]; // realloc failed: keep full alloc, free matches
        // Record BEFORE the mutation: a failed pushUndo after deleteRange
        // used to leave the text deleted with NO undo entry and dirty false
        // (rectification re-review §六 OOM hole). The record is data — the
        // undo replay does not depend on ordering with the mutation.
        try self.pushUndo(.{ .kind = .delete, .pos = start, .text = exact });
        self.clearRedo();
        self.buffer.deleteRange(start, end);
        self.cursor = start;
        self.anchor = start;
        self.dirty = true;
    }

    pub fn deleteSelection(self: *Editor) !void {
        if (!self.hasSelection()) return;
        const sel = self.selection();
        try self.deleteRangeRecorded(sel.start, sel.end);
    }

    pub fn backspace(self: *Editor) !void {
        if (self.hasSelection()) {
            try self.deleteSelection();
            return;
        }
        const p = self.buffer.prevChar(self.cursor);
        if (p == self.cursor) return;
        try self.deleteRangeRecorded(p, self.cursor);
    }

    pub fn deleteForward(self: *Editor) !void {
        if (self.hasSelection()) {
            try self.deleteSelection();
            return;
        }
        const n = self.buffer.nextChar(self.cursor);
        if (n == self.cursor) return;
        try self.deleteRangeRecorded(self.cursor, n);
    }

    // ---- cursor movement ----

    fn moveTo(self: *Editor, pos: usize, shift: bool) void {
        self.cursor = pos;
        if (!shift) self.anchor = self.cursor;
        const lc = self.buffer.byteToLineCol(self.cursor);
        self.desired_col = lc.col;
    }

    pub fn moveLeft(self: *Editor, shift: bool) void {
        if (!shift and self.hasSelection()) {
            self.cursor = self.selection().start;
            self.anchor = self.cursor;
            return;
        }
        self.moveTo(self.buffer.prevChar(self.cursor), shift);
    }

    pub fn moveRight(self: *Editor, shift: bool) void {
        if (!shift and self.hasSelection()) {
            self.cursor = self.selection().end;
            self.anchor = self.cursor;
            return;
        }
        self.moveTo(self.buffer.nextChar(self.cursor), shift);
    }

    pub fn moveUp(self: *Editor, shift: bool) void {
        if (!shift and self.hasSelection()) {
            self.cursor = self.selection().start;
            self.anchor = self.cursor;
            return;
        }
        const lc = self.buffer.byteToLineCol(self.cursor);
        if (lc.line == 0) {
            if (!shift) self.anchor = self.cursor;
            return;
        }
        const target = self.buffer.lineColToByte(lc.line - 1, self.desired_col);
        self.cursor = target;
        if (!shift) self.anchor = self.cursor;
    }

    pub fn moveDown(self: *Editor, shift: bool) void {
        if (!shift and self.hasSelection()) {
            self.cursor = self.selection().end;
            self.anchor = self.cursor;
            return;
        }
        const lc = self.buffer.byteToLineCol(self.cursor);
        if (lc.line + 1 >= self.buffer.lineCount()) {
            if (!shift) self.anchor = self.cursor;
            return;
        }
        const target = self.buffer.lineColToByte(lc.line + 1, self.desired_col);
        self.cursor = target;
        if (!shift) self.anchor = self.cursor;
    }

    pub fn moveHome(self: *Editor, shift: bool) void {
        const lc = self.buffer.byteToLineCol(self.cursor);
        self.moveTo(self.buffer.lineColToByte(lc.line, 0), shift);
    }

    pub fn moveEnd(self: *Editor, shift: bool) void {
        const lc = self.buffer.byteToLineCol(self.cursor);
        self.moveTo(self.buffer.lineColToByte(lc.line, std.math.maxInt(usize)), shift);
    }

    pub fn selectAll(self: *Editor) void {
        self.anchor = 0;
        self.cursor = self.buffer.len;
    }

    // ---- focus command primitives (actions.jai equivalents) ----

    /// swap_selections: caret and anchor exchange places.
    pub fn swapSelections(self: *Editor) void {
        const t = self.anchor;
        self.anchor = self.cursor;
        self.cursor = t;
    }

    /// toggle_expand: collapse the selection to its end (focus re-expands on
    /// repeat; we implement the collapse half which is the common need).
    pub fn collapseSelection(self: *Editor) void {
        self.anchor = self.cursor;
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

    /// jump_to_matching_bracket (focus Ctrl+M).
    pub fn jumpToMatchingBracket(self: *Editor, buf: *const Buffer) void {
        const pairs = [_][2]u8{ .{ '(', ')' }, .{ '[', ']' }, .{ '{', '}' }, .{ '<', '>' } };
        const at = if (self.cursor < buf.len) self.cursor else buf.len -| 1;
        const ch = buf.atByte(@min(at, buf.len -| 1));
        var open: u8 = 0;
        var close: u8 = 0;
        var forward = false;
        for (pairs) |pr| {
            if (ch == pr[0]) {
                open = pr[0];
                close = pr[1];
                forward = true;
                break;
            }
            if (ch == pr[1]) {
                open = pr[0];
                close = pr[1];
                forward = false;
                break;
            }
        }
        if (open == 0) return;
        var depth: usize = 0;
        var i = at;
        var steps: usize = 0;
        while (i < buf.len and steps < 1_000_000) {
            const c = buf.atByte(i);
            if (c == open) depth += 1;
            if (c == close) {
                depth -= 1;
                if (depth == 0) {
                    self.cursor = i;
                    self.anchor = i;
                    return;
                }
            }
            if (forward) i = buf.nextChar(i) else i = buf.prevChar(i);
            steps += 1;
        }
    }

    /// align_cursors (focus Alt-A): pad each extra cursor's line so the
    /// cursors line up in the same column.
    pub fn alignCursors(self: *Editor, buf: *Buffer) !void {
        if (self.extra_cursors.items.len == 0) return;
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
        for (idx[0..n]) |i| {
            const pad = max_col - cols[i];
            if (pad == 0) continue;
            const spaces = try self.allocator.alloc(u8, pad);
            defer self.allocator.free(spaces);
            @memset(spaces, ' ');
            try self.buffer.insert(all[i].cursor, spaces);
        }
        self.dirty = true;
    }

    /// sort_lines: sort the spanned lines lexicographically.
    pub fn sortLines(self: *Editor, buf: *const Buffer) !void {
        const span = self.selectionLineSpan(buf);
        const r = lineBlockRange(buf, span.l1, span.l2);
        var tmp: [16384]u8 = undefined;
        var heap: ?[]u8 = null;
        defer if (heap) |h| self.allocator.free(h);
        const text = self.copyRangeBig(buf, r.start, r.end, &tmp, &heap);
        if (text.len == 0) return;
        var lines = std.ArrayList([]const u8).empty;
        defer lines.deinit(self.allocator);
        var it = std.mem.splitScalar(u8, text, '\n');
        while (it.next()) |ln| try lines.append(self.allocator, ln);
        if (lines.items.len == 0) return;
        std.mem.sort([]const u8, lines.items, {}, struct {
            fn lt(_: void, a: []const u8, b: []const u8) bool {
                return std.mem.order(u8, a, b) == .lt;
            }
        }.lt);
        var out = std.ArrayList(u8).empty;
        defer out.deinit(self.allocator);
        for (lines.items, 0..) |ln, i| {
            try out.appendSlice(self.allocator, ln);
            if (i + 1 < lines.items.len) try out.append(self.allocator, '\n');
        }
        self.beginUndoGroup();
        defer self.endUndoGroup();
        try self.deleteRangeRecorded(r.start, r.end);
        try self.insertAt(r.start, out.items);
        self.anchor = r.start;
        self.cursor = r.start + out.items.len;
    }

    /// delete_line: remove the spanned lines entirely.
    pub fn deleteLine(self: *Editor, buf: *const Buffer) !void {
        const span = self.selectionLineSpan(buf);
        const r = lineBlockRange(buf, span.l1, span.l2);
        if (r.end > r.start) try self.deleteRangeRecorded(r.start, r.end);
    }

    /// delete_line_and_go_up: like deleteLine but the caret moves to the end
    /// of the previous line.
    pub fn deleteLineAndGoUp(self: *Editor, buf: *const Buffer) !void {
        const span = self.selectionLineSpan(buf);
        const r = lineBlockRange(buf, span.l1, span.l2);
        if (r.end > r.start) try self.deleteRangeRecorded(r.start, r.end);
        if (r.start > 0) {
            self.cursor = r.start - 1; // sit on the previous newline
            self.cursor = buf.lineColToByte(buf.byteToLineCol(self.cursor).line, std.math.maxInt(usize));
            self.anchor = self.cursor;
        } else {
            self.cursor = 0;
            self.anchor = 0;
        }
    }

    /// new_line_above_without_breaking (focus Ctrl+Shift+Enter).
    pub fn newLineAbove(self: *Editor, buf: *const Buffer) !void {
        const lc = buf.byteToLineCol(self.cursor);
        const line_start = buf.lineColToByte(lc.line, 0);
        self.cursor = line_start;
        self.anchor = line_start;
        var indent_copy: [8192]u8 = undefined;
        const lc2 = buf.byteToLineCol(self.cursor);
        const content = buf.lineSlice(lc2.line, &indent_copy);
        var indent_len: usize = 0;
        while (indent_len < content.len and (content[indent_len] == ' ' or content[indent_len] == '\t')) indent_len += 1;
        const prefix = try self.allocator.dupe(u8, content[0..indent_len]);
        defer self.allocator.free(prefix);
        try self.insertText("\n");
        try self.insertText(prefix);
    }

    /// join_lines_no_spaces_in_between (focus Ctrl+Shift+J).
    pub fn joinLinesTight(self: *Editor, buf: *const Buffer) !void {
        const lc = buf.byteToLineCol(self.cursor);
        if (lc.line + 1 >= buf.lineCount()) return;
        const nl_pos = buf.lineColToByte(lc.line, std.math.maxInt(usize));
        const next_start = nl_pos + 1;
        if (next_start <= buf.len) try self.deleteRangeRecorded(nl_pos, next_start);
        self.cursor = nl_pos;
        self.anchor = nl_pos;
    }

    /// move_up_to_empty_line / move_down_to_empty_line.
    pub fn moveToEmptyLine(self: *Editor, buf: *const Buffer, up: bool, shift: bool) void {
        const lc = buf.byteToLineCol(self.cursor);
        var line_buf: [8192]u8 = undefined;
        var ln = lc.line;
        while (true) {
            if (up) {
                if (ln == 0) break;
                ln -= 1;
            } else {
                if (ln + 1 >= buf.lineCount()) break;
                ln += 1;
            }
            const content = buf.lineSlice(ln, &line_buf);
            if (content.len == 0) break;
        }
        const pos = buf.lineColToByte(ln, 0);
        self.cursor = pos;
        if (!shift) self.anchor = pos;
    }

    /// change_case_to_upper / lower / caps over the selection.
    pub fn changeCase(self: *Editor, buf: *const Buffer, mode: enum { upper, lower, caps }) !void {
        if (!self.hasSelection()) return;
        const sel = self.selection();
        var tmp: [16384]u8 = undefined;
        var heap: ?[]u8 = null;
        defer if (heap) |h| self.allocator.free(h);
        const text = self.copyRangeBig(buf, sel.start, sel.end, &tmp, &heap);
        if (text.len == 0) return;
        const out = try self.allocator.alloc(u8, text.len);
        defer self.allocator.free(out);
        switch (mode) {
            .upper => {
                for (text, 0..) |ch, i| out[i] = std.ascii.toUpper(ch);
            },
            .lower => {
                for (text, 0..) |ch, i| out[i] = std.ascii.toLower(ch);
            },
            .caps => {
                var prev_letter = false;
                for (text, 0..) |ch, i| {
                    if (std.ascii.isAlphabetic(ch)) {
                        out[i] = if (prev_letter) std.ascii.toLower(ch) else std.ascii.toUpper(ch);
                        prev_letter = true;
                    } else {
                        out[i] = ch;
                        prev_letter = false;
                    }
                }
            },
        }
        self.beginUndoGroup();
        defer self.endUndoGroup();
        try self.deleteRangeRecorded(sel.start, sel.end);
        try self.insertAt(sel.start, out);
        self.anchor = sel.start;
        self.cursor = sel.start + out.len;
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

    /// strip_trailing_whitespace over the spanned lines (or whole buffer when
    /// nothing is selected, like focus).
    pub fn stripTrailingWhitespace(self: *Editor, buf: *const Buffer) !void {
        var l1: usize = 0;
        var l2: usize = buf.lineCount() -| 1;
        if (self.hasSelection()) {
            const span = self.selectionLineSpan(buf);
            l1 = span.l1;
            l2 = span.l2;
        }
        self.beginUndoGroup();
        defer self.endUndoGroup();
        var ln = l2 + 1;
        while (ln > l1) {
            ln -= 1;
            var tmp: [8192]u8 = undefined;
            const content = buf.lineSlice(ln, &tmp);
            var ws: usize = 0;
            while (ws < content.len and (content[content.len - 1 - ws] == ' ' or content[content.len - 1 - ws] == '\t')) ws += 1;
            if (ws > 0) {
                const start = buf.lineColToByte(ln, 0);
                const line_end = start + content.len;
                try self.deleteRangeRecorded(line_end - ws, line_end);
            }
        }
    }

    /// autoindent_region: recompute leading indentation for the spanned
    /// lines from brace nesting (simple heuristic: +1 after '{', -1 before '}').
    pub fn autoindentRegion(self: *Editor, buf: *const Buffer) !void {
        const span = self.selectionLineSpan(buf);
        var depth: isize = 0;
        self.beginUndoGroup();
        defer self.endUndoGroup();
        var ln = span.l1;
        while (ln <= span.l2) : (ln += 1) {
            var tmp: [8192]u8 = undefined;
            const content = buf.lineSlice(ln, &tmp);
            var i: usize = 0;
            while (i < content.len and (content[i] == ' ' or content[i] == '\t')) i += 1;
            var this_depth = depth;
            if (i < content.len and (content[i] == '}' or content[i] == ')')) {
                if (this_depth > 0) this_depth -= 1;
            }
            const want: usize = @intCast(@max(this_depth, 0));
            if (i != want) {
                const start = buf.lineColToByte(ln, 0);
                if (i > 0) try self.deleteRangeRecorded(start, start + i);
                if (want > 0) {
                    const indent = try self.allocator.alloc(u8, want * 4);
                    defer self.allocator.free(indent);
                    @memset(indent, ' ');
                    try self.insertAt(start, indent);
                }
            }
            // update nesting from this line's content
            var j = i;
            while (j < content.len) : (j += 1) {
                if (content[j] == '{') depth += 1;
                if (content[j] == '}') depth -= 1;
            }
        }
    }

    /// delete/cut to line start or end (clipboard copy + delete).
    pub fn cutToLineStart(self: *Editor, buf: *const Buffer, clipboard: []u8) ![]const u8 {
        const lc = buf.byteToLineCol(self.cursor);
        const start = buf.lineColToByte(lc.line, 0);
        if (start >= self.cursor) return clipboard[0..0];
        const copied = buf.copyRange(start, self.cursor, clipboard);
        try self.deleteRangeRecorded(start, self.cursor);
        return copied;
    }

    pub fn cutToLineEnd(self: *Editor, buf: *const Buffer, clipboard: []u8) ![]const u8 {
        const lc = buf.byteToLineCol(self.cursor);
        const end = buf.lineColToByte(lc.line, std.math.maxInt(usize));
        if (end <= self.cursor) return clipboard[0..0];
        const copied = buf.copyRange(self.cursor, end, clipboard);
        try self.deleteRangeRecorded(self.cursor, end);
        return copied;
    }

    // ---- undo/redo ----

    fn pushUndo(self: *Editor, edit_in: Edit) !void {
        var edit = edit_in;
        // Standalone edits get a unique group so undo rewinds exactly one;
        // inside begin/endUndoGroup everything shares the OPEN group id .
        if (edit.group == 0) {
            if (self.undo_group != 0) {
                edit.group = self.undo_group;
            } else {
                edit.group = self.next_group;
                self.next_group +%= 1;
            }
        }
        try self.undo_stack.append(self.allocator, edit);
        // Bound the stack : drop the oldest entry beyond the cap.
        if (self.undo_stack.items.len > max_undo_entries) {
            var oldest = self.undo_stack.orderedRemove(0);
            oldest.deinit(self.allocator);
        }
    }

    fn clearRedo(self: *Editor) void {
        for (self.redo_stack.items) |*e| e.deinit(self.allocator);
        self.redo_stack.clearRetainingCapacity();
    }

    pub fn undo(self: *Editor) !void {
        // Extra cursors hold absolute byte offsets that this content change
        // invalidates — keeping them corrupted the next multi-cursor insert
        // . Drop them; the primary caret lands on the edit.
        self.clearExtraCursors();
        const first = self.undo_stack.pop() orelse return;
        const group = first.group;
        try self.applyUndoOne(first);
        // Rewind the whole group in one Ctrl+Z .
        while (self.undo_stack.items.len > 0) {
            if (self.undo_stack.items[self.undo_stack.items.len - 1].group != group) break;
            const edit = self.undo_stack.pop().?;
            try self.applyUndoOne(edit);
        }
        self.dirty = true;
    }

    fn applyUndoOne(self: *Editor, edit_in: Edit) !void {
        var edit = edit_in;
        defer edit.deinit(self.allocator);
        switch (edit.kind) {
            .insert => self.buffer.deleteRange(edit.pos, edit.pos + edit.text.len),
            .delete => try self.buffer.insert(edit.pos, edit.text),
        }
        self.cursor = edit.pos;
        self.anchor = edit.pos;
        try self.redo_stack.append(self.allocator, .{
            .kind = if (edit.kind == .insert) .delete else .insert,
            .pos = edit.pos,
            .text = try self.allocator.dupe(u8, edit.text),
            .group = edit.group,
        });
    }

    pub fn redo(self: *Editor) !void {
        self.clearExtraCursors(); // same staleness argument as undo
        const first = self.redo_stack.pop() orelse return;
        const group = first.group;
        try self.applyRedoOne(first);
        while (self.redo_stack.items.len > 0) {
            if (self.redo_stack.items[self.redo_stack.items.len - 1].group != group) break;
            const edit = self.redo_stack.pop().?;
            try self.applyRedoOne(edit);
        }
        self.dirty = true;
    }

    fn applyRedoOne(self: *Editor, edit_in: Edit) !void {
        var edit = edit_in;
        defer edit.deinit(self.allocator);
        switch (edit.kind) {
            .insert => try self.buffer.insert(edit.pos, edit.text),
            .delete => self.buffer.deleteRange(edit.pos, edit.pos + edit.text.len),
        }
        self.cursor = edit.pos + if (edit.kind == .insert) edit.text.len else 0;
        self.anchor = self.cursor;
        try self.undo_stack.append(self.allocator, .{
            .kind = if (edit.kind == .insert) .delete else .insert,
            .pos = edit.pos,
            .text = try self.allocator.dupe(u8, edit.text),
            .group = edit.group,
        });
    }
};

/// Whole-buffer snapshot for tests (exact copy).
fn bufferText(alloc: std.mem.Allocator, buf: *const Buffer) ![]u8 {
    const out = try alloc.alloc(u8, buf.len);
    _ = buf.copyRange(0, buf.len, out);
    return out;
}

// ---- word selection (focus editors.jai select_word) ----

/// focus's char classes (src/utils/utils.jai get_char_type_raw) as bit flags,
/// so a run scan can narrow as it walks (`skippable &= get_char_type(ch)`).
const CharClass = struct {
    const word: u8 = 1;
    const number: u8 = 2; // digits AND '.', so "3.14" is one run
    const space: u8 = 4;
    const non_word: u8 = 8;
    const other: u8 = 16; // '\n' while a selection runs: runs stop at lines
};

/// focus src/utils/unicode.jai is_unicode_space (line breaks join them, focus
/// counts them as whitespace too).
fn isUnicodeSpace(cp: u21) bool {
    return switch (cp) {
        0x09, 0x20, 0xA0, 0x1680, 0x2000...0x200A, 0x202F, 0x205F, 0x3000 => true,
        0x0B, 0x0C, 0x85, 0x2028, 0x2029 => true, // is_unicode_linebreak
        else => false,
    };
}

/// focus src/utils/utils.jai is_separator_char: the punctuation that forms
/// non-word runs. '_' is NOT here - it stays a word char.
fn isSeparatorChar(cp: u21) bool {
    return switch (cp) {
        '`', '~', '!', '@', '#', '%', '^', '&', '*', '(', ')', '-', '=', '+', '[', '{', ']', '}', '$', '|', ';', ':', '\'', '?', ',', '<', '>', '/', '"' => true,
        else => false,
    };
}

fn charClass(cp: u21) u8 {
    if (cp >= '0' and cp <= '9') return CharClass.word | CharClass.number;
    if (cp == '.') return CharClass.non_word | CharClass.number;
    if (cp == '\n') return CharClass.other;
    if (isUnicodeSpace(cp)) return CharClass.space;
    if (!isSeparatorChar(cp)) return CharClass.word; // letters, '_', ALL of CJK
    return CharClass.non_word;
}

/// focus editors.jai select_word, the run selection behind double-click and
/// Ctrl+D. The class of the clicked character decides the run: a word (any
/// non-separator codepoint - CJK included - plus digits and '_'), a
/// punctuation run, a whitespace run; a newline (or an unknown char) selects
/// nothing. Clicking just past a word favors that word. Returns [start, end).
pub fn selectWordAt(buf: *const Buffer, pos: usize) ?struct { start: usize, end: usize } {
    var p = pos;
    var ch = buf.codepointAt(p);
    const ch_left = if (p > 0) buf.codepointAt(buf.prevChar(p)) else null;
    const isWord = struct {
        fn f(cp: u21) bool {
            return charClass(cp) & CharClass.word != 0;
        }
    }.f;
    if ((ch == null or !isWord(ch.?)) and ch_left != null and isWord(ch_left.?)) {
        p = buf.prevChar(p); // favor the word to the left
        ch = ch_left;
    }
    const cp = ch orelse return null;
    if (cp == '\n') return null;
    const t = charClass(cp);
    if (t == CharClass.other) return null;
    var acc = t;
    var e = buf.nextChar(p);
    while (e < buf.len) {
        const c2 = buf.codepointAt(e) orelse break;
        if (c2 == '\n') break;
        acc &= charClass(c2);
        if (acc == 0) break;
        e = buf.nextChar(e);
    }
    var s = p;
    acc = t;
    while (s > 0) {
        const sp = buf.prevChar(s);
        const c2 = buf.codepointAt(sp) orelse break;
        if (c2 == '\n') break;
        acc &= charClass(c2);
        if (acc == 0) break;
        s = sp;
    }
    if (e <= s) return null;
    return .{ .start = s, .end = e };
}

// ---- regression tests for the adversarial-review fixes ----

const testing = std.testing;

test "H2: moveLines with a >16KB line block loses no bytes" {
    var buf = try Buffer.init(testing.allocator, "");
    defer buf.deinit();
    // line 0 small, line 1 huge (>16KB), line 2 small
    const big = try testing.allocator.alloc(u8, 20000);
    defer testing.allocator.free(big);
    @memset(big, 'x');
    try buf.insert(0, "aaa\n");
    try buf.insert(4, big);
    try buf.insert(4 + big.len, "\nzzz\n");
    var ed = Editor.init(testing.allocator, &buf);
    defer ed.deinit();

    ed.cursor = 4 + big.len / 2; // inside the big line
    try ed.moveLines(&buf, true); // move big line above "aaa"

    // the buffer content must be a permutation of the original bytes
    try testing.expectEqual(@as(usize, 4 + big.len + 5), buf.len);
    var counts: [256]usize = @splat(0);
    var line_buf: [40000]u8 = undefined;
    const all = buf.copyRange(0, buf.len, &line_buf);
    for (all) |ch| counts[ch] += 1;
    try testing.expectEqual(@as(usize, 3), counts['a']);
    try testing.expectEqual(@as(usize, 3), counts['z']);
    try testing.expectEqual(@as(usize, 20000), counts['x']);
}

test "M1: indentLines is one undo step" {
    var buf = try Buffer.init(testing.allocator, "a\nb\nc\n");
    defer buf.deinit();
    var ed = Editor.init(testing.allocator, &buf);
    defer ed.deinit();

    ed.anchor = 0;
    ed.cursor = buf.len; // select all three lines
    try ed.indentLines(&buf);
    {
        const snap = try bufferText(testing.allocator, &buf);
        defer testing.allocator.free(snap);
        try testing.expectEqualStrings("    a\n    b\n    c\n", snap);
    }
    try ed.undo();
    {
        const snap = try bufferText(testing.allocator, &buf);
        defer testing.allocator.free(snap);
        try testing.expectEqualStrings("a\nb\nc\n", snap);
    }
}

test "H1: undo after multi-cursor input does not corrupt" {
    var buf = try Buffer.init(testing.allocator, "one\ntwo\n");
    defer buf.deinit();
    var ed = Editor.init(testing.allocator, &buf);
    defer ed.deinit();

    // two cursors: end of line 1 and end of line 2
    ed.cursor = 3;
    ed.anchor = 3;
    try ed.extra_cursors.append(testing.allocator, .{ .cursor = 7, .anchor = 7 });
    try ed.insertText("X");
    try ed.insertText("Y");
    try testing.expectEqual(@as(usize, 1), ed.extra_cursors.items.len); // 2 cursors = primary + 1 extra
    try ed.undo();
    try ed.undo();
    // single further input must land cleanly (no stale-offset insert)
    ed.clearExtraCursors();
    ed.cursor = 0;
    ed.anchor = 0;
    try ed.insertText("Z");
    const got = try bufferText(testing.allocator, &buf);
    defer testing.allocator.free(got);
    try testing.expectEqualStrings("Zone\ntwo\n", got);
}

test "typing with overlapping multi-cursor selections applies the watermark" {
    // Adversarial review r2, P0-10: insertTextMulti had none of backspaceMulti's
    // overlap guards - a selection swallowing another cursor deleted/inserted at
    // stale offsets (Ctrl+D twice + Shift+End + type duplicated or dropped text).
    var buf = try Buffer.init(testing.allocator, "0123456789REST");
    defer buf.deinit();
    var ed = Editor.init(testing.allocator, &buf);
    defer ed.deinit();

    // Primary selects [0,10); a second cursor sits INSIDE that selection.
    ed.cursor = 10;
    ed.anchor = 0;
    try ed.extra_cursors.append(testing.allocator, .{ .cursor = 5, .anchor = 5 });
    try ed.insertText("X");

    const got = try bufferText(testing.allocator, &buf);
    defer testing.allocator.free(got);
    // Both cursors clamp to the deletion start (watermark 0) and each types
    // one X there, then merge (same end position). The stale-offset path
    // inserted the second X at 5 - past the deletion, at end-of-buffer
    // ("XRESTX") - duplicating text in the wrong place.
    try testing.expectEqualStrings("XXREST", got);
}

test "selectWordAt: focus select_word parity (CJK, punctuation, whitespace, newline)" {
    // focus editors.jai select_word + utils.jai get_char_type: a word is ANY
    // non-separator codepoint (CJK included), '.' and digits share the number
    // bit, whitespace and separator runs select too, and a newline selects
    // nothing. The ASCII-only scan this replaced never selected a Chinese word
    // (user report: 双击选中单词失效了).
    const alloc = testing.allocator;
    //          0         1         2
    //          0123456789012345678901234567
    const s = "中文单词 alpha, ===  3.14\nnext";
    var buf = try Buffer.init(alloc, s);
    defer buf.deinit();

    const sel = struct {
        fn f(b: *const Buffer, pos: usize) struct { start: usize, end: usize } {
            const r = selectWordAt(b, pos).?; // asserts a selection exists
            return .{ .start = r.start, .end = r.end };
        }
    }.f;

    // CJK run (中=0..3, 词 ends at 12), stops at the space
    try testing.expectEqual(@as(usize, 0), sel(&buf, 3).start);
    try testing.expectEqual(@as(usize, 12), sel(&buf, 3).end);
    // latin word
    try testing.expectEqual(@as(usize, 13), sel(&buf, 15).start);
    try testing.expectEqual(@as(usize, 18), sel(&buf, 15).end);
    // separator just past a word: focus favors the word to the left - the ','
    // run itself is only reachable when no word precedes it
    try testing.expectEqual(@as(usize, 13), sel(&buf, 18).start);
    try testing.expectEqual(@as(usize, 18), sel(&buf, 18).end);
    // separator run: "==="
    try testing.expectEqual(@as(usize, 20), sel(&buf, 21).start);
    try testing.expectEqual(@as(usize, 23), sel(&buf, 21).end);
    // whitespace run: the two spaces (23, 24)
    try testing.expectEqual(@as(usize, 23), sel(&buf, 23).start);
    try testing.expectEqual(@as(usize, 25), sel(&buf, 23).end);
    // digits and '.' share the number bit: "3.14" selects from either
    try testing.expectEqual(@as(usize, 25), sel(&buf, 26).start);
    try testing.expectEqual(@as(usize, 29), sel(&buf, 26).end);
    try testing.expectEqual(@as(usize, 25), sel(&buf, 25).start);
    try testing.expectEqual(@as(usize, 29), sel(&buf, 25).end);
    // clicking the newline after "3.14" still favors the left word (focus's
    // order: favor-left runs BEFORE the newline early-return)
    try testing.expectEqual(@as(usize, 25), sel(&buf, 29).start);
    try testing.expectEqual(@as(usize, 29), sel(&buf, 29).end);
    // past EOF the left word still wins (favor-left runs before the null-char
    // return, same as focus); only an empty buffer selects nothing
    try testing.expectEqual(@as(usize, 30), sel(&buf, s.len).start);
    try testing.expectEqual(@as(usize, 34), sel(&buf, s.len).end);
    var empty = try Buffer.init(alloc, "");
    defer empty.deinit();
    try testing.expect(selectWordAt(&empty, 0) == null);
}

test "selectWordAt: click just past a word favors the word to the left" {
    const alloc = testing.allocator;
    var buf = try Buffer.init(alloc, "中文!");
    defer buf.deinit();
    // click ON '!' (pos 6): '!' is not a word char, 词 to the left is -> the
    // CJK run is selected, not the '!' run.
    const r = selectWordAt(&buf, 6).?;
    try testing.expectEqual(@as(usize, 0), r.start);
    try testing.expectEqual(@as(usize, 6), r.end);
}

test "selectWordAt: runs stop at line boundaries" {
    const alloc = testing.allocator;
    var buf = try Buffer.init(alloc, "word\nword");
    defer buf.deinit();
    const r = selectWordAt(&buf, 1).?;
    try testing.expectEqual(@as(usize, 0), r.start);
    try testing.expectEqual(@as(usize, 4), r.end);
    // trailing newline: the last line's word never swallows the next line's
    var buf2 = try Buffer.init(alloc, "中文\n中文");
    defer buf2.deinit();
    const r2 = selectWordAt(&buf2, 3).?;
    try testing.expectEqual(@as(usize, 0), r2.start);
    try testing.expectEqual(@as(usize, 6), r2.end);
    // a newline NOT preceded by a word selects nothing (favor-left declines,
    // then the newline early-return fires)
    var buf3 = try Buffer.init(alloc, "  \nrest");
    defer buf3.deinit();
    try testing.expect(selectWordAt(&buf3, 2) == null);
}

test "selectWordOrAddCursor selects a CJK word (Ctrl+D on 中文)" {
    const alloc = testing.allocator;
    var buf = try Buffer.init(alloc, "中文单词 rest");
    defer buf.deinit();
    var ed = Editor.init(alloc, &buf);
    defer ed.deinit();
    ed.cursor = 3; // inside 中/文 run
    ed.anchor = 3;
    try ed.selectWordOrAddCursor(&buf);
    try testing.expectEqual(@as(usize, 0), ed.anchor);
    try testing.expectEqual(@as(usize, 12), ed.cursor);
    // a second Ctrl+D with the selection alive adds the next occurrence
    // (single-cursor case stays an occurrence-add, unchanged by this fix)
}
