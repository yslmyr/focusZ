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
    // OOM must refuse, not hand back a truncated copy: callers delete the
    // full range afterwards, so the old fallback reintroduced the exact
    // H2 data-loss this helper exists to prevent.
    const h = self.allocator.alloc(u8, need) catch
        @panic("out of memory copying a large edit range ");
    heap.* = h;
    return buf.copyRange(start, end, h);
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
    self.checkForeignDrift(); // r5 P1-2
    const record_text = try self.allocator.dupe(u8, text);
    errdefer self.allocator.free(record_text);
    try self.reserveUndo(1);
    try self.buffer.insert(pos, text);
    self.pushUndo(.{ .kind = .insert, .pos = pos, .text = record_text }) catch unreachable; // capacity reserved above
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
    self.setSingleSelection(r.end, r.end + text.len); // select the duplicate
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
        self.setSingleSelection(prev_start, prev_start + text.len);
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
        self.setSingleSelection(r.start + next_text.len, r.start + next_text.len + cur_text.len);
    }
}

/// Ctrl-J: join the current line with the next (drop newline + indent).
pub fn joinLines(self: *Editor, buf: *const Buffer) !void {
    const lc = buf.byteToLineCol(self.primary().cursor);
    if (lc.line + 1 >= buf.lineCount()) return;
    const nl_pos = buf.lineColToByte(lc.line, std.math.maxInt(usize));
    const next_start = nl_pos + 1;
    var tmp: [8192]u8 = undefined;
    const next_line = buf.lineSlice(lc.line + 1, &tmp);
    var ws: usize = 0;
    while (ws < next_line.len and (next_line[ws] == ' ' or next_line[ws] == '\t')) ws += 1;
    const del_end = if (next_start + ws < buf.len) next_start + ws else buf.len;
    if (del_end > nl_pos) try self.deleteRangeRecorded(nl_pos, del_end);
    self.setSinglePos(nl_pos);
}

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
    const lc = buf.byteToLineCol(self.primary().cursor);
    const s = buf.lineColToByte(lc.line, 0);
    self.setSingleSelection(s, s + buf.lineLenNoNewline(lc.line));
}

fn deleteLineSide(self: *Editor, buf: *const Buffer, to_end: bool) !void {
    const src = self.allCursors();
    const n = src.len;
    var plans_stack: [64]ed.CursorEditPlan = undefined;
    var plans_heap: ?[]ed.CursorEditPlan = null;
    defer if (plans_heap) |h| self.allocator.free(h);
    const plans: []ed.CursorEditPlan = if (n <= 64) plans_stack[0..n] else blk: {
        plans_heap = try self.allocator.alloc(ed.CursorEditPlan, n);
        break :blk plans_heap.?;
    };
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
    var plans_stack: [64]ed.CursorEditPlan = undefined;
    var spans_stack: [64]Span = undefined;
    var plans_heap: ?[]ed.CursorEditPlan = null;
    var spans_heap: ?[]Span = null;
    defer if (plans_heap) |h| self.allocator.free(h);
    defer if (spans_heap) |h| self.allocator.free(h);
    const plans: []ed.CursorEditPlan = if (n <= 64) plans_stack[0..n] else blk: {
        plans_heap = try self.allocator.alloc(ed.CursorEditPlan, n);
        break :blk plans_heap.?;
    };
    const spans: []Span = if (n <= 64) spans_stack[0..n] else blk: {
        spans_heap = try self.allocator.alloc(Span, n);
        break :blk spans_heap.?;
    };

    var pool: std.ArrayListUnmanaged(u8) = .empty;
    defer pool.deinit(self.allocator);
    var tmp: [16384]u8 = undefined;
    var tmp_heap: ?[]u8 = null;
    defer if (tmp_heap) |h| self.allocator.free(h);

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
        const text = self.copyRangeBig(buf, s, e, &tmp, &tmp_heap);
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

/// Ctrl-Enter : new line below without breaking the current one.
pub fn newLineBelow(self: *Editor, buf: *const Buffer) !void {
    const lc = buf.byteToLineCol(self.primary().cursor);
    const line_end = buf.lineColToByte(lc.line, std.math.maxInt(usize));
    self.setSinglePos(line_end);
    try self.insertNewlineAutoIndent(buf);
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
    self.setSingleSelection(r.start, r.start + out.items.len);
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
    // Wrapped in a group so the parked caret below is SNAPSHOTTED as the
    // after-state at close: the op deletes as one record then moves the
    // caret OUTSIDE it — without the group the stored after is missing and
    // the heuristic (deletion start) never matches, forcing every Ctrl+Z
    // into the re-arm phase first (adversarial review of step #3, P2-2 —
    // the replaceAll lesson).
    self.beginUndoGroup();
    defer self.endUndoGroup();
    const span = self.selectionLineSpan(buf);
    const r = lineBlockRange(buf, span.l1, span.l2);
    if (r.end > r.start) try self.deleteRangeRecorded(r.start, r.end);
    if (r.start > 0) {
        const prev_pos = buf.lineColToByte(buf.byteToLineCol(r.start - 1).line, std.math.maxInt(usize));
        self.setSinglePos(prev_pos);
    } else {
        self.setSinglePos(0);
    }
}

/// new_line_above_without_breaking (focus Ctrl+Shift+Enter).
pub fn newLineAbove(self: *Editor, buf: *const Buffer) !void {
    const lc = buf.byteToLineCol(self.primary().cursor);
    const line_start = buf.lineColToByte(lc.line, 0);
    self.setSinglePos(line_start);
    var indent_copy: [8192]u8 = undefined;
    const lc2 = buf.byteToLineCol(self.primary().cursor);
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
    const lc = buf.byteToLineCol(self.primary().cursor);
    if (lc.line + 1 >= buf.lineCount()) return;
    const nl_pos = buf.lineColToByte(lc.line, std.math.maxInt(usize));
    const next_start = nl_pos + 1;
    if (next_start <= buf.len) try self.deleteRangeRecorded(nl_pos, next_start);
    self.setSinglePos(nl_pos);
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
