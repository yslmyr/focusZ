//! Editor linops operations (A6 split of editor.zig; architecture review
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
const indent_unit = Editor.indent_unit;
const SmallBuf = @import("../small_buf.zig").SmallBuf;
/// Copy [start, end) from the buffer without the silent-truncation data
/// loss of the old fixed [16384] stack buffers : ranges larger than
/// `stack` are copied through a heap allocation owned by the caller.
/// Usage:
/// var heap: ?[]u8 = null;
/// defer if (heap) |h| self.allocator.free(h);
/// const text = self.copyRangeBig(buf, start, end, &stack_buf, &heap);
pub fn copyRangeBig(self: *Editor, buf: *const Buffer, start: usize, end: usize, stack: []u8, heap: *?[]u8) []const u8 {
    const need = end - start;
    if (need <= stack.len) return buf.copyRange(start, end, stack);
    if (heap.*) |old| {
        self.allocator.free(old);
        heap.* = null;
    }
    // OOM must refuse, not hand back a truncated copy: callers delete the
    // full range afterwards, so the old fallback reintroduced the exact
    // H2 data-loss this helper exists to prevent.
    const h = self.allocator.alloc(u8, need) catch
        @panic("out of memory copying a large edit range ");
    heap.* = h;
    return buf.copyRange(start, end, h);
}

/// Copy [start, end) from the buffer into a `SmallBuf(u8, N)` backed by `self.allocator`.
pub fn copyRangeInto(self: *Editor, buf: *const Buffer, start: usize, end: usize, sb: anytype) ![]const u8 {
    const s = @min(start, buf.len);
    const e = @min(end, buf.len);
    const need = if (e > s) e - s else 0;
    const dst = try sb.ensure(self.allocator, need);
    return buf.copyRange(s, e, dst);
}

/// Line text of the line containing pos (with newline), for
/// whole-line copy/cut when nothing is selected (focus behavior).
pub fn currentLineRange(self: *Editor, buf: *const Buffer) struct { start: usize, end: usize } {
    const lc = buf.byteToLineCol(self.primary().cursor);
    const start = buf.lineColToByte(lc.line, 0);
    var end = start + buf.lineLenNoNewline(lc.line);
    if (lc.line + 1 < buf.lineCount()) end += 1; // include the newline
    return .{ .start = start, .end = end };
}

/// Lines spanned by the selection (or the cursor's line when empty).
pub fn selectionLineSpan(self: *Editor, buf: *const Buffer) struct { l1: usize, l2: usize } {
    if (!self.hasSelection()) {
        const l = buf.byteToLineCol(self.primary().cursor).line;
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

pub fn lineBlockRange(buf: *const Buffer, l1: usize, l2: usize) struct { start: usize, end: usize } {
    const start = buf.lineColToByte(l1, 0);
    var end = buf.lineColToByte(l2, std.math.maxInt(usize));
    if (l2 + 1 < buf.lineCount()) end += 1; // include the newline
    return .{ .start = start, .end = end };
}

/// Insert text at an arbitrary position (not the cursor).
/// Atomic record+mutation (fixes-recheck 新P2-3): this is the FOURTH
/// write path the reserve pattern covers — the old order left a mutated
/// buffer with an undo record whose offset replayed wrongly on OOM.
pub fn insertAt(self: *Editor, pos: usize, text: []const u8) !void {
    if (text.len == 0) return;
    self.checkForeignDrift(); // r5 P1-2
    const record_text = try self.allocator.dupe(u8, text);
    errdefer self.allocator.free(record_text);
    try self.reserveUndo(1);
    try self.buffer.insert(pos, text);
    self.pushUndo(.{ .kind = .insert, .pos = pos, .text = record_text }) catch unreachable; // capacity reserved above
    self.clearRedo();
    self.dirty = true;
}

pub const LineSpan = struct {
    l1: usize,
    l2: usize,
};

fn cursorLineSpan(buf: *const Buffer, cp: ed.CursorPos) LineSpan {
    const s = cp.start();
    const e = cp.end();
    const l1 = buf.byteToLineCol(s).line;
    var l2 = buf.byteToLineCol(e).line;
    if (e > s and l2 > l1 and e == buf.lineColToByte(l2, 0)) {
        l2 -= 1;
    }
    return .{ .l1 = l1, .l2 = l2 };
}

pub fn collectMergedLineSpans(ed_ptr: *const Editor, buf: *const Buffer, alloc: std.mem.Allocator) ![]LineSpan {
    const all = ed_ptr.allCursors();
    var spans: std.ArrayListUnmanaged(LineSpan) = .empty;
    errdefer spans.deinit(alloc);
    try spans.ensureTotalCapacity(alloc, all.len);
    for (all) |cp| {
        const sp = cursorLineSpan(buf, cp);
        if (spans.items.len > 0 and sp.l1 <= spans.items[spans.items.len - 1].l2 + 1) {
            if (sp.l2 > spans.items[spans.items.len - 1].l2) {
                spans.items[spans.items.len - 1].l2 = sp.l2;
            }
        } else {
            try spans.append(alloc, sp);
        }
    }
    return spans.toOwnedSlice(alloc);
}

fn cloneCursors(self: *const Editor, sb: *SmallBuf(ed.CursorPos, 64)) ![]ed.CursorPos {
    const all = self.allCursors();
    const out = try sb.ensure(self.allocator, all.len);
    @memcpy(out, all);
    return out;
}

fn shiftEndpointDel(p: usize, pos: usize, del: usize) usize {
    if (p >= pos + del) return p - del;
    if (p > pos) return pos;
    return p;
}

/// Proper duplicate: insert a copy of each merged line block right after it.
pub fn duplicateLinesBelow(self: *Editor, buf: *const Buffer) !void {
    const spans = try collectMergedLineSpans(self, buf, self.allocator);
    defer self.allocator.free(spans);

    var cs_sb: SmallBuf(ed.CursorPos, 64) = .{};
    defer cs_sb.deinit();
    const cs = try cloneCursors(self, &cs_sb);
    const orig_primary = self.primary_index;
    const orig_focus = self.focus_index;

    var line_sb: SmallBuf(usize, 64) = .{};
    defer line_sb.deinit();
    const c_lines = try line_sb.ensure(self.allocator, cs.len);
    for (cs, 0..) |c, i| {
        c_lines[i] = buf.byteToLineCol(c.start()).line;
    }

    self.beginUndoGroup();
    defer self.endUndoGroup();

    var si = spans.len;
    while (si > 0) {
        si -= 1;
        const sp = spans[si];
        const block_start = buf.lineColToByte(sp.l1, 0);
        const has_trailing_nl = (sp.l2 + 1 < buf.lineCount());
        const block_end = if (has_trailing_nl) buf.lineColToByte(sp.l2 + 1, 0) else buf.len;
        const need_leading_nl: usize = if (has_trailing_nl) 0 else 1;

        var tmp: SmallBuf(u8, 16384) = .{};
        defer tmp.deinit();
        const text = try copyRangeInto(self, buf, block_start, block_end, &tmp);
        if (text.len == 0 and !has_trailing_nl) continue;

        if (need_leading_nl == 1) try self.insertAt(block_end, "\n");
        if (text.len > 0) try self.insertAt(block_end + need_leading_nl, text);
        const delta = text.len + need_leading_nl;

        for (cs, 0..) |*c, i| {
            const cl = c_lines[i];
            if (cl >= sp.l1 and cl <= sp.l2) {
                c.cursor += delta;
                c.anchor += delta;
            } else if (cl > sp.l2) {
                c.cursor += delta;
                c.anchor += delta;
            }
        }
    }
    try self.setCursors(cs, orig_primary, orig_focus);
    self.normalizeCursors();
}

/// Alt-Up / Alt-Down: move spanned line blocks up/down one line.
pub fn moveLines(self: *Editor, buf: *const Buffer, up: bool) !void {
    const spans = try collectMergedLineSpans(self, buf, self.allocator);
    defer self.allocator.free(spans);
    if (spans.len == 0) return;

    var cs_sb: SmallBuf(ed.CursorPos, 64) = .{};
    defer cs_sb.deinit();
    const cs = try cloneCursors(self, &cs_sb);
    const orig_primary = self.primary_index;
    const orig_focus = self.focus_index;

    var line_sb: SmallBuf(usize, 64) = .{};
    defer line_sb.deinit();
    const c_lines = try line_sb.ensure(self.allocator, cs.len);
    for (cs, 0..) |c, i| {
        c_lines[i] = buf.byteToLineCol(c.start()).line;
    }

    self.beginUndoGroup();
    defer self.endUndoGroup();

    if (up) {
        for (spans) |sp| {
            if (sp.l1 == 0) continue;
            const a_start = buf.lineColToByte(sp.l1 - 1, 0);
            const b_start = buf.lineColToByte(sp.l1, 0);
            const has_trailing_nl = (sp.l2 + 1 < buf.lineCount());
            const b_end = if (has_trailing_nl) buf.lineColToByte(sp.l2 + 1, 0) else buf.len;
            const a_len_with_nl = b_start - a_start;

            var tmp_b: SmallBuf(u8, 16384) = .{};
            defer tmp_b.deinit();
            const b_text = try copyRangeInto(self, buf, b_start, b_end, &tmp_b);

            if (has_trailing_nl) {
                const owned_b = try self.allocator.dupe(u8, b_text);
                defer self.allocator.free(owned_b);
                try self.deleteRangeRecorded(b_start, b_end);
                try self.insertAt(a_start, owned_b);
            } else {
                var tmp_a: SmallBuf(u8, 16384) = .{};
                defer tmp_a.deinit();
                const a_no_nl_end = if (b_start > a_start) b_start - 1 else a_start;
                const a_text = try copyRangeInto(self, buf, a_start, a_no_nl_end, &tmp_a);
                const owned_b = try self.allocator.dupe(u8, b_text);
                defer self.allocator.free(owned_b);
                const owned_a = try self.allocator.dupe(u8, a_text);
                defer self.allocator.free(owned_a);
                try self.deleteRangeRecorded(a_start, b_end);
                try self.insertAt(a_start, owned_b);
                try self.insertAt(a_start + owned_b.len, "\n");
                try self.insertAt(a_start + owned_b.len + 1, owned_a);
            }

            for (cs, 0..) |*c, i| {
                const cl = c_lines[i];
                if (cl >= sp.l1 and cl <= sp.l2) {
                    c.cursor -|= a_len_with_nl;
                    c.anchor -|= a_len_with_nl;
                }
            }
        }
    } else {
        var si = spans.len;
        while (si > 0) {
            si -= 1;
            const sp = spans[si];
            if (sp.l2 + 1 >= buf.lineCount()) continue;
            const b_start = buf.lineColToByte(sp.l1, 0);
            const c_start = buf.lineColToByte(sp.l2 + 1, 0);
            const has_c_nl = (sp.l2 + 2 < buf.lineCount());
            const c_end = if (has_c_nl) buf.lineColToByte(sp.l2 + 2, 0) else buf.len;
            const c_len = c_end - c_start;

            var tmp_c: SmallBuf(u8, 16384) = .{};
            defer tmp_c.deinit();
            const c_text = try copyRangeInto(self, buf, c_start, c_end, &tmp_c);
            const owned_c = try self.allocator.dupe(u8, c_text);
            defer self.allocator.free(owned_c);

            const delta: usize = if (has_c_nl) c_len else (c_len + 1);
            if (has_c_nl) {
                try self.deleteRangeRecorded(c_start, c_end);
                try self.insertAt(b_start, owned_c);
            } else {
                var tmp_b: SmallBuf(u8, 16384) = .{};
                defer tmp_b.deinit();
                const b_no_nl_end = if (c_start > b_start) c_start - 1 else b_start;
                const b_text = try copyRangeInto(self, buf, b_start, b_no_nl_end, &tmp_b);
                const owned_b = try self.allocator.dupe(u8, b_text);
                defer self.allocator.free(owned_b);
                try self.deleteRangeRecorded(b_start, c_end);
                try self.insertAt(b_start, owned_c);
                try self.insertAt(b_start + owned_c.len, "\n");
                try self.insertAt(b_start + owned_c.len + 1, owned_b);
            }

            const new_block_limit = buf.len;
            for (cs, 0..) |*c, i| {
                const cl = c_lines[i];
                if (cl >= sp.l1 and cl <= sp.l2) {
                    c.cursor = @min(c.cursor + delta, new_block_limit);
                    c.anchor = @min(c.anchor + delta, new_block_limit);
                }
            }
        }
    }

    try self.setCursors(cs, orig_primary, orig_focus);
    self.normalizeCursors();
}

/// Ctrl-J: join the spanned lines (or current + next line) across all cursors.
pub fn joinLines(self: *Editor, buf: *const Buffer) !void {
    return joinLinesImpl(self, buf, true);
}

fn joinLinesImpl(self: *Editor, buf: *const Buffer, spaces_between: bool) !void {
    const all = self.allCursors();
    if (buf.lineCount() <= 1) return;

    var joins: std.ArrayListUnmanaged(usize) = .empty;
    defer joins.deinit(self.allocator);

    var cs_sb: SmallBuf(ed.CursorPos, 64) = .{};
    defer cs_sb.deinit();
    const cs = try cloneCursors(self, &cs_sb);
    const orig_primary = self.primary_index;
    const orig_focus = self.focus_index;

    var single_join_sb: SmallBuf(?usize, 64) = .{};
    defer single_join_sb.deinit();
    const single_join = try single_join_sb.ensure(self.allocator, cs.len);

    for (all, 0..) |cp, i| {
        const s = cp.start();
        const e = cp.end();
        const s_lc = buf.byteToLineCol(s);
        const e_lc = buf.byteToLineCol(e);
        if (e > s and e_lc.line > s_lc.line) {
            single_join[i] = null;
            const end_line = if (e_lc.line - s_lc.line >= 2 and e == buf.lineColToByte(e_lc.line, 0)) e_lc.line - 1 else e_lc.line;
            var ln = s_lc.line;
            while (ln < end_line) : (ln += 1) {
                try joins.append(self.allocator, ln);
            }
        } else if (s_lc.line + 1 < buf.lineCount()) {
            single_join[i] = s_lc.line;
            try joins.append(self.allocator, s_lc.line);
        } else {
            single_join[i] = null;
        }
    }

    if (joins.items.len == 0) return;
    std.mem.sort(usize, joins.items, {}, comptime std.sort.asc(usize));
    var write_idx: usize = 0;
    for (joins.items) |ln| {
        if (write_idx == 0 or joins.items[write_idx - 1] != ln) {
            joins.items[write_idx] = ln;
            write_idx += 1;
        }
    }
    const unique_joins = joins.items[0..write_idx];

    self.beginUndoGroup();
    defer self.endUndoGroup();

    var j = unique_joins.len;
    while (j > 0) {
        j -= 1;
        const ln = unique_joins[j];
        const lstart = buf.lineColToByte(ln, 0);
        var nl_pos = buf.lineColToByte(ln, std.math.maxInt(usize));
        const raw_nl = nl_pos;
        if (nl_pos > lstart and buf.atByte(nl_pos - 1) == '\r') {
            nl_pos -= 1;
        }
        const next_start = raw_nl + 1;
        var next_tmp: [8192]u8 = undefined;
        const next_line = buf.lineSlice(ln + 1, &next_tmp);
        var ws: usize = 0;
        if (spaces_between) {
            while (ws < next_line.len and (next_line[ws] == ' ' or next_line[ws] == '\t')) ws += 1;
        }
        const del_end = @min(next_start + ws, buf.len);
        const prev_has_non_empty = nl_pos > lstart;
        const prev_ends_ws = prev_has_non_empty and (buf.atByte(nl_pos - 1) == ' ' or buf.atByte(nl_pos - 1) == '\t');
        const next_has_content = ws < next_line.len;
        const need_space = spaces_between and prev_has_non_empty and !prev_ends_ws and next_has_content;

        if (del_end > nl_pos) try self.deleteRangeRecorded(nl_pos, del_end);
        if (need_space) try self.insertAt(nl_pos, " ");

        const del_len = del_end - nl_pos;
        const ins_len: usize = if (need_space) 1 else 0;
        for (cs, 0..) |*c, ci| {
            if (single_join[ci]) |sl| {
                if (sl == ln and c.isEmpty()) {
                    c.cursor = nl_pos;
                    c.anchor = nl_pos;
                    c.desired_col = 0;
                    continue;
                }
            }
            if (c.cursor >= del_end) {
                c.cursor = c.cursor + ins_len - del_len;
            } else if (c.cursor > nl_pos) {
                c.cursor = nl_pos + ins_len;
            }
            if (c.anchor >= del_end) {
                c.anchor = c.anchor + ins_len - del_len;
            } else if (c.anchor > nl_pos) {
                c.anchor = nl_pos + ins_len;
            }
        }
    }
    try self.setCursors(cs, orig_primary, orig_focus);
    self.normalizeCursors();
}

/// Indent spanned lines across all cursors by `raw_width` spaces.
pub fn indentLinesWithWidth(self: *Editor, buf: *const Buffer, raw_width: usize) !void {
    const width = std.math.clamp(raw_width, 1, 64);
    const spans = try collectMergedLineSpans(self, buf, self.allocator);
    defer self.allocator.free(spans);

    var cs_sb: SmallBuf(ed.CursorPos, 64) = .{};
    defer cs_sb.deinit();
    const cs = try cloneCursors(self, &cs_sb);
    const orig_primary = self.primary_index;
    const orig_focus = self.focus_index;

    var spaces: [64]u8 = @splat(' ');
    const indent_str = spaces[0..width];

    self.beginUndoGroup();
    defer self.endUndoGroup();

    var si = spans.len;
    while (si > 0) {
        si -= 1;
        var ln = spans[si].l2 + 1;
        while (ln > spans[si].l1) {
            ln -= 1;
            const pos = buf.lineColToByte(ln, 0);
            try self.insertAt(pos, indent_str);
            for (cs) |*c| {
                const keep_start_col0 = !c.isEmpty() and c.start() == pos;
                if (c.cursor > pos or (c.cursor == pos and !keep_start_col0)) {
                    c.cursor += width;
                }
                if (c.anchor > pos or (c.anchor == pos and !keep_start_col0)) {
                    c.anchor += width;
                }
            }
        }
    }
    try self.setCursors(cs, orig_primary, orig_focus);
    self.normalizeCursors();
}

/// Tab: multi-line cursor indents spanned lines; single-line cursors advance to next `tab_size` stop.
pub fn indentOrNextTabstop(self: *Editor, buf: *const Buffer, raw_tab_size: usize) !void {
    const ts = std.math.clamp(raw_tab_size, 1, 64);
    const all = self.allCursors();
    for (all) |cp| {
        if (buf.byteToLineCol(cp.start()).line != buf.byteToLineCol(cp.end()).line) {
            return indentLinesWithWidth(self, buf, ts);
        }
    }
    var plans_sb: SmallBuf(ed.CursorEditPlan, 64) = .{};
    defer plans_sb.deinit();
    const plans = try plans_sb.ensure(self.allocator, all.len);
    var spaces: [64]u8 = @splat(' ');
    for (all, 0..) |cp, i| {
        const s = cp.start();
        const lstart = buf.lineColToByte(buf.byteToLineCol(s).line, 0);
        var col: usize = 0;
        var p = lstart;
        while (p < s) {
            if (buf.atByte(p) == '\t') {
                col += ts - (col % ts);
                p += 1;
            } else {
                col += 1;
                p = buf.nextChar(p);
            }
        }
        const n = ts - (col % ts);
        plans[i] = .{
            .del_start = s,
            .del_end = cp.end(),
            .insert = spaces[0..n],
            .new_cursor = s + n,
            .new_anchor = s + n,
            .new_desired_col = 0,
        };
    }
    try self.applyEditAcrossCursors(buf, plans);
}

/// Ctrl-] : indent the spanned lines by one default unit.
pub fn indentLines(self: *Editor, buf: *const Buffer) !void {
    return indentLinesWithWidth(self, buf, indent_unit.len);
}

/// Unindent spanned lines across all cursors by up to `raw_width` columns.
pub fn unindentLinesWithWidth(self: *Editor, buf: *const Buffer, raw_width: usize) !void {
    const target_width = std.math.clamp(raw_width, 1, 64);
    const spans = try collectMergedLineSpans(self, buf, self.allocator);
    defer self.allocator.free(spans);

    var cs_sb: SmallBuf(ed.CursorPos, 64) = .{};
    defer cs_sb.deinit();
    const cs = try cloneCursors(self, &cs_sb);
    const orig_primary = self.primary_index;
    const orig_focus = self.focus_index;

    self.beginUndoGroup();
    defer self.endUndoGroup();

    var si = spans.len;
    while (si > 0) {
        si -= 1;
        var ln = spans[si].l2 + 1;
        while (ln > spans[si].l1) {
            ln -= 1;
            var tmp: [8192]u8 = undefined;
            const content = buf.lineSlice(ln, &tmp);
            var n: usize = 0;
            var width: usize = 0;
            while (n < content.len and width < target_width) {
                if (content[n] == ' ') {
                    width += 1;
                    n += 1;
                } else if (content[n] == '\t') {
                    width = target_width;
                    n += 1;
                    break;
                } else break;
            }
            if (n > 0) {
                const pos = buf.lineColToByte(ln, 0);
                try self.deleteRangeRecorded(pos, pos + n);
                for (cs) |*c| {
                    c.cursor = shiftEndpointDel(c.cursor, pos, n);
                    c.anchor = shiftEndpointDel(c.anchor, pos, n);
                }
            }
        }
    }
    try self.setCursors(cs, orig_primary, orig_focus);
    self.normalizeCursors();
}

/// Ctrl-[ : unindent the spanned lines by up to one default unit.
pub fn unindentLines(self: *Editor, buf: *const Buffer) !void {
    return unindentLinesWithWidth(self, buf, indent_unit.len);
}

/// Ctrl-/ : toggle line comments across all cursors cleanly aligned at each span's min indent.
pub fn toggleComment(self: *Editor, buf: *const Buffer) !void {
    const lc = if (buf.lang) |l| l.line_comment else "//";
    if (lc.len == 0) return;

    const spans = try collectMergedLineSpans(self, buf, self.allocator);
    defer self.allocator.free(spans);

    var min_indents_sb: SmallBuf(usize, 64) = .{};
    defer min_indents_sb.deinit();
    const min_indents = try min_indents_sb.ensure(self.allocator, spans.len);

    var all_commented = true;
    var any_nonempty = false;
    for (spans, 0..) |sp, si| {
        var span_min: usize = std.math.maxInt(usize);
        var ln = sp.l1;
        while (ln <= sp.l2) : (ln += 1) {
            var tmp: SmallBuf(u8, 8192) = .{};
            defer tmp.deinit();
            const content = buf.lineContentInto(ln, &tmp);
            if (content.len < buf.lineLenNoNewline(ln)) return error.OutOfMemory;
            var i: usize = 0;
            while (i < content.len and (content[i] == ' ' or content[i] == '\t')) i += 1;
            if (i >= content.len) continue;
            any_nonempty = true;
            if (i < span_min) span_min = i;
            if (i + lc.len > content.len or !std.mem.eql(u8, content[i .. i + lc.len], lc)) {
                all_commented = false;
            }
        }
        min_indents[si] = if (span_min == std.math.maxInt(usize)) 0 else span_min;
    }
    if (!any_nonempty) return;

    var pfx_sb: SmallBuf(u8, 64) = .{};
    defer pfx_sb.deinit();
    const ins_len = lc.len + 1;
    const pfx_buf = try pfx_sb.ensure(self.allocator, ins_len);
    @memcpy(pfx_buf[0..lc.len], lc);
    pfx_buf[lc.len] = ' ';
    const prefix: []const u8 = pfx_buf;

    var cs_sb: SmallBuf(ed.CursorPos, 64) = .{};
    defer cs_sb.deinit();
    const cs = try cloneCursors(self, &cs_sb);
    const orig_primary = self.primary_index;
    const orig_focus = self.focus_index;

    self.beginUndoGroup();
    defer self.endUndoGroup();

    var si = spans.len;
    while (si > 0) {
        si -= 1;
        const sp = spans[si];
        var ln = sp.l2 + 1;
        while (ln > sp.l1) {
            ln -= 1;
            var tmp: SmallBuf(u8, 8192) = .{};
            defer tmp.deinit();
            const content = buf.lineContentInto(ln, &tmp);
            if (content.len < buf.lineLenNoNewline(ln)) return error.OutOfMemory;
            var i: usize = 0;
            while (i < content.len and (content[i] == ' ' or content[i] == '\t')) i += 1;
            if (i >= content.len) continue;

            if (all_commented) {
                const pos = buf.lineColToByte(ln, i);
                const has_space = i + lc.len < content.len and content[i + lc.len] == ' ';
                const del: usize = lc.len + @as(usize, if (has_space) 1 else 0);
                try self.deleteRangeRecorded(pos, pos + del);
                for (cs) |*c| {
                    c.cursor = shiftEndpointDel(c.cursor, pos, del);
                    c.anchor = shiftEndpointDel(c.anchor, pos, del);
                }
            } else {
                const lstart = buf.lineColToByte(ln, 0);
                const pos = buf.lineColToByte(ln, min_indents[si]);
                try self.insertAt(pos, prefix);
                for (cs) |*c| {
                    const keep_col0 = !c.isEmpty() and pos == lstart and c.start() == lstart and buf.byteToLineCol(c.end()).line > ln;
                    if (c.cursor > pos or (c.cursor == pos and !keep_col0)) {
                        c.cursor += ins_len;
                    }
                    if (c.anchor > pos or (c.anchor == pos and !keep_col0)) {
                        c.anchor += ins_len;
                    }
                }
            }
        }
    }
    try self.setCursors(cs, orig_primary, orig_focus);
    self.normalizeCursors();
}

/// Shift+Alt+A : toggle /* ... */ block comments around every cursor/selection.
pub fn toggleBlockComment(self: *Editor, buf: *const Buffer) !void {
    const src = self.allCursors();
    const n = src.len;
    const Span = struct { off: usize, len: usize };
    var plans_sb: SmallBuf(ed.CursorEditPlan, 64) = .{};
    defer plans_sb.deinit();
    const plans = try plans_sb.ensure(self.allocator, n);
    var spans_sb: SmallBuf(Span, 64) = .{};
    defer spans_sb.deinit();
    const spans = try spans_sb.ensure(self.allocator, n);

    var pool: std.ArrayListUnmanaged(u8) = .empty;
    defer pool.deinit(self.allocator);
    var tmp: SmallBuf(u8, 16384) = .{};
    defer tmp.deinit();

    var min_allowed_del: usize = 0;
    var last_unwrap_inner_s: usize = 0;
    var last_unwrap_inner_e: usize = 0;
    for (src, 0..) |cp, i| {
        if (cp.start() < min_allowed_del) {
            // Earlier unwrap already consumed this cursor's enclosing /* ... */:
            // emit a no-op edit at min_allowed_del and map the cursor cleanly into
            // the unwrapped span (offset +2 cancels the unwrap's -4 cum delta to -2).
            spans[i] = .{ .off = 0, .len = 0 };
            const mapped_cur = @min(@max(cp.cursor, last_unwrap_inner_s), last_unwrap_inner_e) + 2;
            const mapped_anc = @min(@max(cp.anchor, last_unwrap_inner_s), last_unwrap_inner_e) + 2;
            plans[i] = .{
                .del_start = min_allowed_del,
                .del_end = min_allowed_del,
                .new_cursor = mapped_cur,
                .new_anchor = mapped_anc,
                .new_desired_col = cp.desired_col,
            };
            continue;
        }
        if (!cp.isEmpty()) {
            const s = cp.start();
            const e = cp.end();
            const text = try copyRangeInto(self, buf, s, e, &tmp);
            const has_inner_pair = text.len >= 4 and std.mem.startsWith(u8, text, "/*") and std.mem.endsWith(u8, text, "*/");
            const has_outer_pair = !has_inner_pair and s >= min_allowed_del + 2 and e + 2 <= buf.len and
                buf.atByte(s - 2) == '/' and buf.atByte(s - 1) == '*' and
                buf.atByte(e) == '*' and buf.atByte(e + 1) == '/';

            if (has_inner_pair) {
                const off = pool.items.len;
                const inner = text[2 .. text.len - 2];
                try pool.appendSlice(self.allocator, inner);
                spans[i] = .{ .off = off, .len = inner.len };
                plans[i] = .{
                    .del_start = s,
                    .del_end = e,
                    .new_cursor = if (cp.isReversed()) s else s + inner.len,
                    .new_anchor = if (cp.isReversed()) s + inner.len else s,
                    .new_desired_col = cp.desired_col,
                };
                min_allowed_del = @max(min_allowed_del, e);
            } else if (has_outer_pair) {
                const off = pool.items.len;
                try pool.appendSlice(self.allocator, text);
                spans[i] = .{ .off = off, .len = text.len };
                const ns = s - 2;
                const ne = ns + text.len;
                plans[i] = .{
                    .del_start = ns,
                    .del_end = e + 2,
                    .new_cursor = if (cp.isReversed()) ns else ne,
                    .new_anchor = if (cp.isReversed()) ne else ns,
                    .new_desired_col = cp.desired_col,
                };
                last_unwrap_inner_s = s;
                last_unwrap_inner_e = e;
                min_allowed_del = @max(min_allowed_del, e + 2);
            } else {
                const off = pool.items.len;
                try pool.ensureUnusedCapacity(self.allocator, text.len + 4);
                try pool.appendSlice(self.allocator, "/*");
                try pool.appendSlice(self.allocator, text);
                try pool.appendSlice(self.allocator, "*/");
                spans[i] = .{ .off = off, .len = text.len + 4 };
                const inner_s = s + 2;
                const inner_e = inner_s + text.len;
                plans[i] = .{
                    .del_start = s,
                    .del_end = e,
                    .new_cursor = if (cp.isReversed()) inner_s else inner_e,
                    .new_anchor = if (cp.isReversed()) inner_e else inner_s,
                    .new_desired_col = cp.desired_col,
                };
                min_allowed_del = @max(min_allowed_del, e);
            }
        } else {
            // Empty caret: if inside /*...*/ on current line unwrap, else insert /**/ at caret.
            const lc = buf.byteToLineCol(cp.cursor);
            const lstart = buf.lineColToByte(lc.line, 0);
            const lend = buf.lineColToByte(lc.line, std.math.maxInt(usize));
            var found_open: ?usize = null;
            var found_close: ?usize = null;
            if (cp.cursor >= lstart + 2) {
                var p = cp.cursor - 2;
                while (true) {
                    if (buf.atByte(p) == '/' and buf.atByte(p + 1) == '*') {
                        found_open = p;
                        break;
                    }
                    if (buf.atByte(p) == '*' and buf.atByte(p + 1) == '/') break;
                    if (p == lstart) break;
                    p -= 1;
                }
            }
            if (found_open != null and cp.cursor + 2 <= lend) {
                var q = cp.cursor;
                while (q + 2 <= lend) : (q += 1) {
                    if (buf.atByte(q) == '*' and buf.atByte(q + 1) == '/') {
                        found_close = q;
                        break;
                    }
                    if (buf.atByte(q) == '/' and buf.atByte(q + 1) == '*') break;
                }
            }
            if (found_open != null and found_close != null and found_open.? >= min_allowed_del) {
                const op = found_open.?;
                const cl = found_close.?;
                const inner_s = op + 2;
                const inner_len = cl - inner_s;
                const inner_text = try copyRangeInto(self, buf, inner_s, cl, &tmp);
                const off = pool.items.len;
                try pool.appendSlice(self.allocator, inner_text);
                spans[i] = .{ .off = off, .len = inner_len };
                const caret_off = op + (cp.cursor - inner_s);
                plans[i] = .{
                    .del_start = op,
                    .del_end = cl + 2,
                    .new_cursor = caret_off,
                    .new_anchor = caret_off,
                    .new_desired_col = cp.desired_col,
                };
                last_unwrap_inner_s = inner_s;
                last_unwrap_inner_e = cl;
                min_allowed_del = @max(min_allowed_del, cl + 2);
            } else {
                const off = pool.items.len;
                try pool.appendSlice(self.allocator, "/**/");
                spans[i] = .{ .off = off, .len = 4 };
                plans[i] = .{
                    .del_start = cp.cursor,
                    .del_end = cp.cursor,
                    .new_cursor = cp.cursor + 2,
                    .new_anchor = cp.cursor + 2,
                    .new_desired_col = cp.desired_col,
                };
                min_allowed_del = @max(min_allowed_del, cp.cursor);
            }
        }
    }
    for (spans, 0..) |sp, i| {
        if (sp.len > 0) plans[i].insert = pool.items[sp.off .. sp.off + sp.len];
    }
    try self.applyEditAcrossCursors(buf, plans);
}

/// Ctrl-L : expand selection downward by one full line across all cursors.
pub fn selectLine(self: *Editor, buf: *const Buffer) void {
    self.col_sel = null;
    self.pushCursorHistory();
    const total_lines = buf.lineCount();
    if (total_lines == 0) return;
    for (self.allCursorsMut()) |*c| {
        const s = c.start();
        const e = c.end();
        const s_lc = buf.byteToLineCol(s);
        const e_lc = buf.byteToLineCol(e);
        const lstart = buf.lineColToByte(s_lc.line, 0);
        const target_end = if (e_lc.line + 1 < total_lines)
            buf.lineColToByte(e_lc.line + 1, 0)
        else
            buf.len;
        c.anchor = lstart;
        c.cursor = target_end;
        c.desired_col = buf.byteToLineCol(target_end).col;
    }
    self.normalizeCursors();
}

fn deleteLineSide(self: *Editor, buf: *const Buffer, to_end: bool) !void {
    const src = self.allCursors();
    const n = src.len;
    var plans_sb: SmallBuf(ed.CursorEditPlan, 64) = .{};
    defer plans_sb.deinit();
    const plans = try plans_sb.ensure(self.allocator, n);
    for (src, 0..) |cp, i| {
        if (!cp.isEmpty()) {
            const s = cp.start();
            plans[i] = .{ .del_start = s, .del_end = cp.end(), .new_cursor = s, .new_anchor = s };
            continue;
        }
        const lc = buf.byteToLineCol(cp.cursor);
        if (to_end) {
            var end = buf.lineColToByte(lc.line, std.math.maxInt(usize));
            if (end > 0 and end < buf.len and buf.atByte(end - 1) == '\r' and buf.atByte(end) == '\n') {
                end -= 1;
            }
            plans[i] = .{
                .del_start = cp.cursor,
                .del_end = if (end > cp.cursor) end else cp.cursor,
                .new_cursor = cp.cursor,
                .new_anchor = cp.cursor,
                .new_desired_col = lc.col,
            };
        } else {
            const start = buf.lineColToByte(lc.line, 0);
            const target = if (start < cp.cursor) start else cp.cursor;
            plans[i] = .{
                .del_start = target,
                .del_end = cp.cursor,
                .new_cursor = target,
                .new_anchor = target,
                .new_desired_col = 0,
            };
        }
    }
    try self.applyEditAcrossCursors(buf, plans);
}

/// Ctrl-Delete / Ctrl-Backspace: delete to line end / start across all cursors.
pub fn deleteToLineEnd(self: *Editor, buf: *const Buffer) !void {
    return deleteLineSide(self, buf, true);
}

pub fn deleteToLineStart(self: *Editor, buf: *const Buffer) !void {
    return deleteLineSide(self, buf, false);
}

const CaseMode = enum { upper, lower, caps };

fn transformCaseSlice(src: []const u8, dst: []u8, forced_mode: ?CaseMode) void {
    const mode: CaseMode = forced_mode orelse blk: {
        var has_lower = false;
        var has_upper = false;
        for (src) |ch| {
            if (ch >= 'a' and ch <= 'z') has_lower = true;
            if (ch >= 'A' and ch <= 'Z') has_upper = true;
        }
        break :blk if (has_lower) .upper else if (has_upper) .caps else .lower;
    };
    switch (mode) {
        .upper => for (src, 0..) |ch, i| {
            dst[i] = std.ascii.toUpper(ch);
        },
        .lower => for (src, 0..) |ch, i| {
            dst[i] = std.ascii.toLower(ch);
        },
        .caps => {
            var prev_letter = false;
            for (src, 0..) |ch, i| {
                if (std.ascii.isAlphabetic(ch)) {
                    dst[i] = if (prev_letter) std.ascii.toLower(ch) else std.ascii.toUpper(ch);
                    prev_letter = true;
                } else {
                    dst[i] = ch;
                    prev_letter = false;
                }
            }
        },
    }
}

fn applyCaseTransform(self: *Editor, buf: *const Buffer, forced_mode: ?CaseMode) !void {
    if (!self.hasAnySelection()) return;
    const src = self.allCursors();
    const n = src.len;
    const Span = struct { off: usize, len: usize };
    var plans_sb: SmallBuf(ed.CursorEditPlan, 64) = .{};
    defer plans_sb.deinit();
    const plans = try plans_sb.ensure(self.allocator, n);
    var spans_sb: SmallBuf(Span, 64) = .{};
    defer spans_sb.deinit();
    const spans = try spans_sb.ensure(self.allocator, n);

    var pool: std.ArrayListUnmanaged(u8) = .empty;
    defer pool.deinit(self.allocator);
    var tmp: SmallBuf(u8, 16384) = .{};
    defer tmp.deinit();

    for (src, 0..) |cp, i| {
        if (cp.isEmpty()) {
            spans[i] = .{ .off = 0, .len = 0 };
            plans[i] = .{
                .del_start = cp.cursor,
                .del_end = cp.cursor,
                .new_cursor = cp.cursor,
                .new_anchor = cp.anchor,
                .new_desired_col = cp.desired_col,
            };
            continue;
        }
        const s = cp.start();
        const e = cp.end();
        const text = try copyRangeInto(self, buf, s, e, &tmp);
        const off = pool.items.len;
        try pool.resize(self.allocator, off + text.len);
        transformCaseSlice(text, pool.items[off .. off + text.len], forced_mode);
        spans[i] = .{ .off = off, .len = text.len };
        const end_pos = s + text.len;
        plans[i] = .{
            .del_start = s,
            .del_end = e,
            .new_cursor = if (cp.isReversed()) s else end_pos,
            .new_anchor = if (cp.isReversed()) end_pos else s,
            .new_desired_col = cp.desired_col,
        };
    }
    for (spans, 0..) |sp, i| {
        if (sp.len > 0) plans[i].insert = pool.items[sp.off .. sp.off + sp.len];
    }
    try self.applyEditAcrossCursors(buf, plans);
}

/// Ctrl-Shift-U : cycle case lower -> UPPER -> Title over all selections.
pub fn changeCaseCycle(self: *Editor, buf: *const Buffer) !void {
    return applyCaseTransform(self, buf, null);
}

fn newLineImpl(self: *Editor, buf: *const Buffer, below: bool) !void {
    const all = self.allCursors();
    var lines_sb: SmallBuf(usize, 64) = .{};
    defer lines_sb.deinit();
    const lines = try lines_sb.ensure(self.allocator, all.len);
    var unique_count: usize = 0;
    var prim_u: usize = 0;
    var foc_u: usize = 0;
    for (all, 0..) |cp, i| {
        const ln = buf.byteToLineCol(cp.cursor).line;
        if (unique_count == 0 or lines[unique_count - 1] != ln) {
            lines[unique_count] = ln;
            unique_count += 1;
        }
        if (i == self.primary_index) prim_u = unique_count - 1;
        if (i == self.focus_index) foc_u = unique_count - 1;
    }
    const unique_lines = lines[0..unique_count];

    var out_sb: SmallBuf(ed.CursorPos, 64) = .{};
    defer out_sb.deinit();
    const out_cs = try out_sb.ensure(self.allocator, unique_count);

    self.beginUndoGroup();
    defer self.endUndoGroup();

    var k = unique_count;
    while (k > 0) {
        k -= 1;
        const ln = unique_lines[k];
        var indent_tmp: [8192]u8 = undefined;
        const content = buf.lineSlice(ln, &indent_tmp);
        var indent_len: usize = 0;
        while (indent_len < content.len and (content[indent_len] == ' ' or content[indent_len] == '\t')) indent_len += 1;
        const prefix = try self.allocator.dupe(u8, content[0..indent_len]);
        defer self.allocator.free(prefix);

        var delta: usize = 1 + prefix.len;
        var new_pos: usize = 0;
        if (below) {
            var ins_pos = buf.lineColToByte(ln, std.math.maxInt(usize));
            if (ins_pos > 0 and ins_pos < buf.len and buf.atByte(ins_pos - 1) == '\r' and buf.atByte(ins_pos) == '\n') {
                ins_pos -= 1;
            }
            try self.insertAt(ins_pos, "\n");
            if (prefix.len > 0) try self.insertAt(ins_pos + 1, prefix);
            new_pos = ins_pos + 1 + prefix.len;
        } else {
            const ins_pos = buf.lineColToByte(ln, 0);
            if (prefix.len > 0) try self.insertAt(ins_pos, prefix);
            try self.insertAt(ins_pos + prefix.len, "\n");
            new_pos = ins_pos + prefix.len;
            delta = prefix.len + 1;
        }
        for (out_cs[k + 1 ..]) |*c| {
            c.cursor += delta;
            c.anchor += delta;
        }
        out_cs[k] = .{
            .cursor = new_pos,
            .anchor = new_pos,
            .desired_col = prefix.len,
            .seq = 0,
        };
    }
    for (out_cs) |*c| c.seq = self.nextSeq();
    try self.setCursors(out_cs, prim_u, foc_u);
    self.normalizeCursors();
}

/// Ctrl-Enter : new line below without breaking the current one across all cursors.
pub fn newLineBelow(self: *Editor, buf: *const Buffer) !void {
    return newLineImpl(self, buf, true);
}

/// sort_lines: sort the spanned lines lexicographically across all cursor blocks.
pub fn sortLines(self: *Editor, buf: *const Buffer) !void {
    const spans = try collectMergedLineSpans(self, buf, self.allocator);
    defer self.allocator.free(spans);

    var cs_sb: SmallBuf(ed.CursorPos, 64) = .{};
    defer cs_sb.deinit();
    const cs = try cloneCursors(self, &cs_sb);
    const orig_primary = self.primary_index;
    const orig_focus = self.focus_index;

    self.beginUndoGroup();
    defer self.endUndoGroup();

    var si = spans.len;
    while (si > 0) {
        si -= 1;
        const sp = spans[si];
        if (sp.l2 <= sp.l1) continue;
        const block_start = buf.lineColToByte(sp.l1, 0);
        const block_end = buf.lineColToByte(sp.l2, std.math.maxInt(usize));
        var tmp: SmallBuf(u8, 16384) = .{};
        defer tmp.deinit();
        const text = try copyRangeInto(self, buf, block_start, block_end, &tmp);
        if (text.len == 0) continue;

        var lines = std.ArrayList([]const u8).empty;
        defer lines.deinit(self.allocator);
        var it = std.mem.splitScalar(u8, text, '\n');
        while (it.next()) |ln| try lines.append(self.allocator, ln);
        if (lines.items.len <= 1) continue;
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
        try self.deleteRangeRecorded(block_start, block_end);
        try self.insertAt(block_start, out.items);
    }
    for (cs) |*c| {
        c.cursor = Editor.clampPosToBuffer(buf, c.cursor);
        c.anchor = Editor.clampPosToBuffer(buf, c.anchor);
    }
    try self.setCursors(cs, orig_primary, orig_focus);
    self.normalizeCursors();
}

fn deleteLineImpl(self: *Editor, buf: *const Buffer, go_up: bool) !void {
    const spans = try collectMergedLineSpans(self, buf, self.allocator);
    defer self.allocator.free(spans);
    if (spans.len == 0) return;

    const all = self.allCursors();
    var col_sb: SmallBuf(usize, 64) = .{};
    defer col_sb.deinit();
    const cols = try col_sb.ensure(self.allocator, spans.len);
    var out_sb: SmallBuf(ed.CursorPos, 64) = .{};
    defer out_sb.deinit();
    const out_cs = try out_sb.ensure(self.allocator, spans.len);

    var prim_block: usize = 0;
    var foc_block: usize = 0;
    for (spans, 0..) |sp, k| {
        var chosen_col: usize = 0;
        var found = false;
        for (all, 0..) |cp, ci| {
            const ln = buf.byteToLineCol(cp.start()).line;
            if (ln >= sp.l1 and ln <= sp.l2) {
                if (!found) {
                    chosen_col = @max(cp.desired_col, buf.byteToLineCol(cp.cursor).col);
                    found = true;
                }
                if (ci == self.primary_index) {
                    chosen_col = @max(cp.desired_col, buf.byteToLineCol(cp.cursor).col);
                    prim_block = k;
                }
                if (ci == self.focus_index) foc_block = k;
            }
        }
        cols[k] = chosen_col;
    }

    self.beginUndoGroup();
    defer self.endUndoGroup();

    var k = spans.len;
    while (k > 0) {
        k -= 1;
        const sp = spans[k];
        var r = lineBlockRange(buf, sp.l1, sp.l2);
        if (sp.l2 + 1 == buf.lineCount() and r.start > 0 and (r.end == buf.len or buf.atByte(r.end - 1) != '\n')) {
            r.start -= 1;
            if (r.start > 0 and buf.atByte(r.start - 1) == '\r') r.start -= 1;
        }
        if (r.end > r.start) try self.deleteRangeRecorded(r.start, r.end);
        const del = r.end - r.start;
        const new_pos: usize = if (go_up) blk: {
            if (r.start > 0) {
                break :blk buf.lineColToByte(buf.byteToLineCol(r.start - 1).line, std.math.maxInt(usize));
            }
            break :blk 0;
        } else blk: {
            const lc = buf.lineCount();
            const target_line = if (lc == 0) 0 else @min(sp.l1, lc - 1);
            break :blk buf.lineColToByte(target_line, cols[k]);
        };
        for (out_cs[k + 1 ..]) |*c| {
            c.cursor -|= del;
            c.anchor -|= del;
        }
        out_cs[k] = .{
            .cursor = new_pos,
            .anchor = new_pos,
            .desired_col = if (go_up) 0 else cols[k],
            .seq = 0,
        };
    }
    for (out_cs) |*c| c.seq = self.nextSeq();
    try self.setCursors(out_cs, prim_block, foc_block);
    self.normalizeCursors();
}

/// delete_line: remove spanned line blocks across all cursors.
pub fn deleteLine(self: *Editor, buf: *const Buffer) !void {
    return deleteLineImpl(self, buf, false);
}

/// delete_line_and_go_up: remove spanned line blocks and move cursors to previous line ends.
pub fn deleteLineAndGoUp(self: *Editor, buf: *const Buffer) !void {
    return deleteLineImpl(self, buf, true);
}

/// new_line_above_without_breaking (focus Ctrl+Shift+Enter) across all cursors.
pub fn newLineAbove(self: *Editor, buf: *const Buffer) !void {
    return newLineImpl(self, buf, false);
}

/// join_lines_no_spaces_in_between (focus Ctrl+Shift+J) across all cursors.
pub fn joinLinesTight(self: *Editor, buf: *const Buffer) !void {
    return joinLinesImpl(self, buf, false);
}

/// change_case_to_upper / lower / caps over all selections.
pub fn changeCase(self: *Editor, buf: *const Buffer, mode: enum { upper, lower, caps }) !void {
    const mapped: CaseMode = switch (mode) {
        .upper => .upper,
        .lower => .lower,
        .caps => .caps,
    };
    return applyCaseTransform(self, buf, mapped);
}

/// strip_trailing_whitespace over the spanned lines (or whole buffer when
/// no selection is active, like focus).
pub fn stripTrailingWhitespace(self: *Editor, buf: *const Buffer) !void {
    var cs_sb: SmallBuf(ed.CursorPos, 64) = .{};
    defer cs_sb.deinit();
    const cs = try cloneCursors(self, &cs_sb);
    const orig_primary = self.primary_index;
    const orig_focus = self.focus_index;

    self.beginUndoGroup();
    defer self.endUndoGroup();

    const stripLine = struct {
        fn go(ed_ptr: *Editor, b: *const Buffer, cur_cs: []ed.CursorPos, ln: usize) !void {
            var tmp: SmallBuf(u8, 8192) = .{};
            defer tmp.deinit();
            const content = b.lineContentInto(ln, &tmp);
            if (content.len < b.lineLenNoNewline(ln)) return error.OutOfMemory;
            var ws: usize = 0;
            while (ws < content.len and (content[content.len - 1 - ws] == ' ' or content[content.len - 1 - ws] == '\t')) ws += 1;
            if (ws > 0) {
                const start = b.lineColToByte(ln, 0);
                const line_end = start + content.len;
                const pos = line_end - ws;
                try ed_ptr.deleteRangeRecorded(pos, line_end);
                for (cur_cs) |*c| {
                    c.cursor = shiftEndpointDel(c.cursor, pos, ws);
                    c.anchor = shiftEndpointDel(c.anchor, pos, ws);
                }
            }
        }
    }.go;

    if (self.hasAnySelection()) {
        const spans = try collectMergedLineSpans(self, buf, self.allocator);
        defer self.allocator.free(spans);
        var si = spans.len;
        while (si > 0) {
            si -= 1;
            var ln = spans[si].l2 + 1;
            while (ln > spans[si].l1) {
                ln -= 1;
                try stripLine(self, buf, cs, ln);
            }
        }
    } else {
        var ln = buf.lineCount();
        while (ln > 0) {
            ln -= 1;
            try stripLine(self, buf, cs, ln);
        }
    }
    try self.setCursors(cs, orig_primary, orig_focus);
    self.normalizeCursors();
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
        var tmp: SmallBuf(u8, 8192) = .{};
        defer tmp.deinit();
        const content = buf.lineContentInto(ln, &tmp);
        if (content.len < buf.lineLenNoNewline(ln)) return error.OutOfMemory;
        var i: usize = 0;
        var has_tab = false;
        while (i < content.len and (content[i] == ' ' or content[i] == '\t')) : (i += 1) {
            if (content[i] == '\t') has_tab = true;
        }
        var this_depth = depth;
        if (i < content.len and (content[i] == '}' or content[i] == ')')) {
            if (this_depth > 0) this_depth -= 1;
        }
        const want: usize = @intCast(@max(this_depth, 0));
        const want_bytes: usize = want * 4;
        if (i != want_bytes or has_tab) {
            const start = buf.lineColToByte(ln, 0);
            if (i > 0) try self.deleteRangeRecorded(start, start + i);
            if (want_bytes > 0) {
                const indent = try self.allocator.alloc(u8, want_bytes);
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

test "copyRangeInto and copyRangeBig free previous heap buffer across multi-cursor loop" {
    const alloc = std.testing.allocator;
    const big1 = try alloc.alloc(u8, 17_000);
    defer alloc.free(big1);
    @memset(big1, 'a');
    const big2 = try alloc.alloc(u8, 18_000);
    defer alloc.free(big2);
    @memset(big2, 'b');

    const initial = try std.fmt.allocPrint(alloc, "{s} {s}", .{ big1, big2 });
    defer alloc.free(initial);
    var buf = try Buffer.init(alloc, initial);
    defer buf.deinit();
    var editor = Editor.init(alloc, &buf);
    defer editor.deinit();

    // Direct copyRangeInto growth check
    {
        var sb: SmallBuf(u8, 16384) = .{};
        defer sb.deinit();
        const s1 = try copyRangeInto(&editor, &buf, 0, big1.len, &sb);
        try std.testing.expectEqual(big1.len, s1.len);
        const s2 = try copyRangeInto(&editor, &buf, big1.len + 1, initial.len, &sb);
        try std.testing.expectEqual(big2.len, s2.len);
    }

    // Legacy copyRangeBig still cleans up across growing ranges
    {
        var stack: [16384]u8 = undefined;
        var heap: ?[]u8 = null;
        defer if (heap) |h| editor.allocator.free(h);
        const s1 = editor.copyRangeBig(&buf, 0, big1.len, &stack, &heap);
        try std.testing.expectEqual(big1.len, s1.len);
        const s2 = editor.copyRangeBig(&buf, big1.len + 1, initial.len, &stack, &heap);
        try std.testing.expectEqual(big2.len, s2.len);
    }

    const cs = [_]ed.CursorPos{
        .{ .cursor = big1.len, .anchor = 0, .seq = 1 },
        .{ .cursor = initial.len, .anchor = big1.len + 1, .seq = 2 },
    };
    try editor.setCursors(&cs, 0, 1);
    try editor.toggleBlockComment(&buf);
    try editor.changeCase(&buf, .upper);

    var probe: [8]u8 = undefined;
    try std.testing.expectEqualStrings("/*AAAAAA", buf.copyRange(0, 8, &probe));
}

test "toggleComment respects buf.lang line_comment and skips empty line_comment" {
    const alloc = std.testing.allocator;
    const langs_data = @import("../langs_data.zig");

    // Python: '#'
    {
        var buf = try Buffer.init(alloc, "  x = 1\n  y = 2");
        defer buf.deinit();
        buf.lang = langs_data.detect("main.py");
        var editor = Editor.init(alloc, &buf);
        defer editor.deinit();
        editor.setSingleSelection(0, buf.len);
        try editor.toggleComment(&buf);
        var out: [64]u8 = undefined;
        try std.testing.expectEqualStrings("  # x = 1\n  # y = 2", buf.copyRange(0, buf.len, &out));
        try editor.toggleComment(&buf);
        try std.testing.expectEqualStrings("  x = 1\n  y = 2", buf.copyRange(0, buf.len, &out));
    }
    // Lua: '--'
    {
        var buf = try Buffer.init(alloc, "local x = 1");
        defer buf.deinit();
        buf.lang = langs_data.detect("init.lua");
        var editor = Editor.init(alloc, &buf);
        defer editor.deinit();
        try editor.toggleComment(&buf);
        var out: [64]u8 = undefined;
        try std.testing.expectEqualStrings("-- local x = 1", buf.copyRange(0, buf.len, &out));
        try editor.toggleComment(&buf);
        try std.testing.expectEqualStrings("local x = 1", buf.copyRange(0, buf.len, &out));
    }
    // Empty line_comment (e.g. CSS/XML/Markdown): no-op without mutation
    {
        const no_lc_lang = langs_data.Lang{
            .name = "css",
            .exts = &[_][]const u8{".css"},
            .line_comment = "",
            .keywords = &[_][]const u8{},
        };
        var buf = try Buffer.init(alloc, "body { color: red; }");
        defer buf.deinit();
        buf.lang = &no_lc_lang;
        var editor = Editor.init(alloc, &buf);
        defer editor.deinit();
        const serial0 = buf.edit_serial;
        try editor.toggleComment(&buf);
        try std.testing.expectEqual(serial0, buf.edit_serial);
        try std.testing.expect(!editor.dirty);
        try std.testing.expectEqual(@as(usize, 0), editor.undo_stack.items.len);
    }
}

test "stripTrailingWhitespace preserves mid-line spaces past 8KB" {
    const alloc = std.testing.allocator;
    const prefix = try alloc.alloc(u8, 8190);
    defer alloc.free(prefix);
    @memset(prefix, 'x');
    const suffix = try alloc.alloc(u8, 500);
    defer alloc.free(suffix);
    @memset(suffix, 'y');

    const text = try std.fmt.allocPrint(alloc, "{s}  {s}   \nend  ", .{ prefix, suffix });
    defer alloc.free(text);
    var buf = try Buffer.init(alloc, text);
    defer buf.deinit();
    var editor = Editor.init(alloc, &buf);
    defer editor.deinit();

    try editor.stripTrailingWhitespace(&buf);
    const want = try std.fmt.allocPrint(alloc, "{s}  {s}\nend", .{ prefix, suffix });
    defer alloc.free(want);
    const got = try alloc.alloc(u8, buf.len);
    defer alloc.free(got);
    _ = buf.copyRange(0, buf.len, got);
    try std.testing.expectEqualStrings(want, got);
}

test "autoindentRegion compares byte columns against indent_level * 4" {
    const alloc = std.testing.allocator;
    // Already-correct 4-space indentation must be a clean no-op (no spurious edits).
    {
        const clean = "fn main() {\n    x();\n}\n";
        var buf = try Buffer.init(alloc, clean);
        defer buf.deinit();
        var editor = Editor.init(alloc, &buf);
        defer editor.deinit();
        editor.setSingleSelection(0, buf.len);
        try editor.autoindentRegion(&buf);
        try std.testing.expectEqual(@as(usize, 0), editor.undo_stack.items.len);
        var out: [64]u8 = undefined;
        try std.testing.expectEqualStrings(clean, buf.copyRange(0, buf.len, &out));
    }
    // Under-indented (1 space), tab-indented, and over-indented (8 spaces) lines normalize to 4 spaces.
    {
        var buf = try Buffer.init(alloc, "fn main() {\n a();\n\tb();\n        c();\n    }\n");
        defer buf.deinit();
        var editor = Editor.init(alloc, &buf);
        defer editor.deinit();
        editor.setSingleSelection(0, buf.len);
        try editor.autoindentRegion(&buf);
        var out: [128]u8 = undefined;
        try std.testing.expectEqualStrings("fn main() {\n    a();\n    b();\n    c();\n}\n", buf.copyRange(0, buf.len, &out));
    }
}

test "sortLines clamps restored cursors and anchors to valid UTF-8 codepoint boundaries" {
    const alloc = std.testing.allocator;
    // "中\nzzzz": line 0 = "中\n" (bytes 0..4), line 1 = "zzzz" (bytes 4..8).
    // Cursor at line 1 col 2 = abs byte 6 ("zz|zz").
    // After sort -> "zzzz\n中": "zzzz\n" = bytes 0..5, '中' = bytes 5..8 (0xE4 0xB8 0xAD).
    // Abs byte 6 would land on continuation byte 0xB8; clamping snaps back to byte 5 (0xE4).
    {
        var buf = try Buffer.init(alloc, "中\nzzzz");
        defer buf.deinit();
        var editor = Editor.init(alloc, &buf);
        defer editor.deinit();
        editor.setSingleSelection(0, 6);
        try editor.sortLines(&buf);
        var out: [32]u8 = undefined;
        try std.testing.expectEqualStrings("zzzz\n中", buf.copyRange(0, buf.len, &out));
        const p = editor.primary();
        try std.testing.expectEqual(@as(usize, 5), p.cursor);
        try std.testing.expect((buf.at(p.cursor) & 0xC0) != 0x80);
        try std.testing.expectEqual(@as(u8, 0xE4), buf.at(p.cursor));
        // Typing at the clamped position keeps valid UTF-8.
        editor.setSinglePos(p.cursor);
        try editor.insertText("x");
        const after = buf.copyRange(0, buf.len, &out);
        try std.testing.expect(std.unicode.utf8ValidateSlice(after));
        try std.testing.expectEqualStrings("zzzz\nx中", after);
    }
    // Reversed selection (anchor at byte 6) and multi-cursor must also clamp both endpoints.
    {
        var buf = try Buffer.init(alloc, "中\nzzzz");
        defer buf.deinit();
        var editor = Editor.init(alloc, &buf);
        defer editor.deinit();
        editor.setSingleSelection(6, 0);
        try editor.sortLines(&buf);
        try std.testing.expectEqual(@as(usize, 5), editor.primary().anchor);
        try std.testing.expectEqual(@as(usize, 0), editor.primary().cursor);
    }
    {
        var buf = try Buffer.init(alloc, "中\nzzzz");
        defer buf.deinit();
        var editor = Editor.init(alloc, &buf);
        defer editor.deinit();
        const cs = [_]ed.CursorPos{
            .{ .cursor = 0, .anchor = 0, .seq = 1 },
            .{ .cursor = 6, .anchor = 6, .seq = 2 },
        };
        try editor.setCursors(&cs, 1, 1);
        try editor.sortLines(&buf);
        try std.testing.expectEqual(@as(usize, 2), editor.cursorCount());
        try std.testing.expectEqual(@as(usize, 5), editor.allCursors()[1].cursor);
        try std.testing.expectEqual(@as(usize, 5), editor.allCursors()[1].anchor);
    }
}

test "copyRangeInto returns OutOfMemory instead of panicking and handles inverted range" {
    const alloc = std.testing.allocator;
    const big = try alloc.alloc(u8, 17_000);
    defer alloc.free(big);
    @memset(big, 'x');
    var buf = try Buffer.init(alloc, big);
    defer buf.deinit();
    var editor = Editor.init(std.testing.failing_allocator, &buf);
    defer editor.deinit();

    var sb: SmallBuf(u8, 16384) = .{};
    defer sb.deinit();
    // >16KB copy fails cleanly with OutOfMemory (no @panic).
    try std.testing.expectError(error.OutOfMemory, copyRangeInto(&editor, &buf, 0, big.len, &sb));
    // Inverted range returns empty slice without allocating or underflowing.
    const empty = try copyRangeInto(&editor, &buf, 100, 10, &sb);
    try std.testing.expectEqual(@as(usize, 0), empty.len);
}
