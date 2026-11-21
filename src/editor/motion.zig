//! Editor motion operations (A6 split of editor.zig; architecture review
//! 2026-09-23 A6): plain functions on Editor, wired into the Editor struct
//! as decl aliases by editor.zig. Cross-group calls go through
//! self.method() and keep working regardless of home file.

const std = @import("std");
const ed = @import("../editor.zig");
const Editor = ed.Editor;
const Buffer = @import("../buffer.zig").Buffer;

fn clampLineColNoCr(buf: *const Buffer, line: usize, col: usize) usize {
    const lstart = buf.lineColToByte(line, 0);
    var pos = buf.lineColToByte(line, col);
    if (pos > lstart and pos < buf.len and buf.atByte(pos - 1) == '\r' and buf.atByte(pos) == '\n') {
        pos -= 1;
    }
    return pos;
}

fn throughWordLeft(buf: *const Buffer, start_pos: usize) usize {
    var pos = start_pos;
    if (pos == 0) return 0;
    while (pos > 0) {
        const p2 = buf.prevChar(pos);
        const cp = buf.codepointAt(p2) orelse break;
        if ((ed.charClass(cp) & ed.CharClass.word) != 0) break;
        pos = p2;
    }
    while (pos > 0) {
        const p2 = buf.prevChar(pos);
        const cp = buf.codepointAt(p2) orelse break;
        if ((ed.charClass(cp) & ed.CharClass.word) == 0) break;
        pos = p2;
    }
    return pos;
}

fn throughWordRight(buf: *const Buffer, start_pos: usize) usize {
    var pos = start_pos;
    while (pos < buf.len) {
        const cp = buf.codepointAt(pos) orelse break;
        if ((ed.charClass(cp) & ed.CharClass.word) != 0) break;
        pos = buf.nextChar(pos);
    }
    while (pos < buf.len) {
        const cp = buf.codepointAt(pos) orelse break;
        if ((ed.charClass(cp) & ed.CharClass.word) == 0) break;
        pos = buf.nextChar(pos);
    }
    return pos;
}

pub fn moveTo(self: *Editor, pos: usize, shift: bool) void {
    self.col_sel = null;
    const prev = self.primary();
    const lc = self.buffer.byteToLineCol(pos);
    self.setSingle(pos, if (!shift) pos else prev.anchor, lc.col);
}

fn moveHorizontal(self: *Editor, right: bool, shift: bool) void {
    self.col_sel = null;
    for (self.allCursorsMut()) |*c| {
        if (!shift and !c.isEmpty()) {
            const pos = if (right) c.end() else c.start();
            c.cursor = pos;
            c.anchor = pos;
            c.desired_col = self.buffer.byteToLineCol(pos).col;
        } else {
            const pos = if (right) ed.nextCluster(self.buffer, c.cursor) else ed.prevCluster(self.buffer, c.cursor);
            c.cursor = pos;
            if (!shift) c.anchor = pos;
            c.desired_col = self.buffer.byteToLineCol(pos).col;
        }
    }
    self.normalizeCursors();
}

pub fn moveLeft(self: *Editor, shift: bool) void {
    moveHorizontal(self, false, shift);
}

pub fn moveRight(self: *Editor, shift: bool) void {
    moveHorizontal(self, true, shift);
}

pub fn moveVerticalSteps(self: *Editor, steps: usize, up: bool, shift: bool) void {
    self.col_sel = null;
    if (steps == 0) return;
    const total_lines = self.buffer.lineCount();
    if (total_lines == 0) return;
    for (self.allCursorsMut()) |*c| {
        if (!shift and !c.isEmpty()) {
            const base = if (up) c.start() else c.end();
            const base_lc = self.buffer.byteToLineCol(base);
            const sticky = @max(c.desired_col, base_lc.col);
            if ((up and base_lc.line == 0) or (!up and base_lc.line + 1 >= total_lines)) {
                c.cursor = base;
                c.anchor = base;
                c.desired_col = sticky;
            } else {
                const target_line = if (up) base_lc.line -| steps else @min(base_lc.line + steps, total_lines - 1);
                const pos = clampLineColNoCr(self.buffer, target_line, sticky);
                c.cursor = pos;
                c.anchor = pos;
                c.desired_col = sticky;
            }
        } else {
            const lc = self.buffer.byteToLineCol(c.cursor);
            const sticky = @max(c.desired_col, lc.col);
            if ((up and lc.line == 0) or (!up and lc.line + 1 >= total_lines)) {
                c.desired_col = sticky;
            } else {
                const target_line = if (up) lc.line -| steps else @min(lc.line + steps, total_lines - 1);
                const pos = clampLineColNoCr(self.buffer, target_line, sticky);
                c.cursor = pos;
                if (!shift) c.anchor = pos;
                c.desired_col = sticky;
            }
        }
    }
    self.normalizeCursors();
}

pub fn moveUp(self: *Editor, shift: bool) void {
    moveVerticalSteps(self, 1, true, shift);
}

pub fn moveDown(self: *Editor, shift: bool) void {
    moveVerticalSteps(self, 1, false, shift);
}

pub fn moveHome(self: *Editor, shift: bool) void {
    self.col_sel = null;
    for (self.allCursorsMut()) |*c| {
        const lc = self.buffer.byteToLineCol(c.cursor);
        const lstart = self.buffer.lineColToByte(lc.line, 0);
        const no_nl = self.buffer.lineLenNoNewline(lc.line);
        var ws: usize = 0;
        while (ws < no_nl) : (ws += 1) {
            const ch = self.buffer.atByte(lstart + ws);
            if (ch != ' ' and ch != '\t') break;
        }
        const first_non_ws = lstart + ws;
        const target = if (c.cursor == first_non_ws or ws == no_nl) lstart else first_non_ws;
        c.cursor = target;
        if (!shift) c.anchor = target;
        c.desired_col = self.buffer.byteToLineCol(target).col;
    }
    self.normalizeCursors();
}

pub fn moveEnd(self: *Editor, shift: bool) void {
    self.col_sel = null;
    for (self.allCursorsMut()) |*c| {
        const lc = self.buffer.byteToLineCol(c.cursor);
        const lstart = self.buffer.lineColToByte(lc.line, 0);
        var target = lstart + self.buffer.lineLenNoNewline(lc.line);
        if (target > lstart and target < self.buffer.len and self.buffer.atByte(target - 1) == '\r' and self.buffer.atByte(target) == '\n') {
            target -= 1;
        }
        c.cursor = target;
        if (!shift) c.anchor = target;
        c.desired_col = self.buffer.byteToLineCol(target).col;
    }
    self.normalizeCursors();
}

pub fn moveByWord(self: *Editor, buf: *const Buffer, dir_right: bool, through_word: bool, shift: bool) void {
    self.col_sel = null;
    self.word_match_whole = null;
    self.pushCursorHistory();
    for (self.allCursorsMut()) |*c| {
        const pos = if (through_word)
            (if (dir_right) throughWordRight(buf, c.cursor) else throughWordLeft(buf, c.cursor))
        else
            (if (dir_right) ed.wordBoundaryRight(buf, c.cursor) else ed.wordBoundaryLeft(buf, c.cursor));
        c.cursor = pos;
        if (!shift) c.anchor = pos;
        c.desired_col = buf.byteToLineCol(pos).col;
    }
    self.normalizeCursors();
}

pub fn moveToFileEdge(self: *Editor, end: bool, shift: bool) void {
    self.col_sel = null;
    self.pushCursorHistory();
    const target = if (end) self.buffer.len else 0;
    const dcol = if (end) self.buffer.byteToLineCol(target).col else 0;
    if (!shift) {
        self.setSingle(target, target, dcol);
        return;
    }
    for (self.allCursorsMut()) |*c| {
        c.cursor = target;
        c.desired_col = dcol;
    }
    self.normalizeCursors();
}

pub fn selectAll(self: *Editor) void {
    self.col_sel = null;
    self.pushCursorHistory();
    self.setSingleSelection(0, self.buffer.len);
}

/// jump_to_matching_bracket (focus Ctrl+M) across all cursors.
pub fn jumpToMatchingBracket(self: *Editor, buf: *const Buffer) void {
    self.col_sel = null;
    if (buf.len == 0) return;
    self.pushCursorHistory();
    const pairs = [_][2]u8{ .{ '(', ')' }, .{ '[', ']' }, .{ '{', '}' }, .{ '<', '>' } };
    for (self.allCursorsMut()) |*c| {
        const at = if (c.cursor < buf.len) c.cursor else buf.len - 1;
        const ch = buf.atByte(at);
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
        if (open == 0) continue;
        var depth: isize = 0;
        var i = at;
        var steps: usize = 0;
        while (i < buf.len and steps < 1_000_000) {
            const b = buf.atByte(i);
            if (b == open) depth += 1;
            if (b == close) depth -= 1;
            if (depth == 0) {
                c.cursor = i;
                c.anchor = i;
                c.desired_col = buf.byteToLineCol(i).col;
                break;
            }
            if (forward) {
                if (i + 1 >= buf.len) break;
                i = buf.nextChar(i);
            } else {
                if (i == 0) break;
                i = buf.prevChar(i);
            }
            steps += 1;
        }
    }
    self.normalizeCursors();
}

/// move_up_to_empty_line / move_down_to_empty_line across all cursors.
pub fn moveToEmptyLine(self: *Editor, buf: *const Buffer, up: bool, shift: bool) void {
    self.col_sel = null;
    self.pushCursorHistory();
    var line_buf: [8192]u8 = undefined;
    const lc_total = buf.lineCount();
    for (self.allCursorsMut()) |*c| {
        const lc = buf.byteToLineCol(c.cursor);
        var ln = lc.line;
        while (true) {
            if (up) {
                if (ln == 0) break;
                ln -= 1;
            } else {
                if (ln + 1 >= lc_total) break;
                ln += 1;
            }
            const content = buf.lineSlice(ln, &line_buf);
            if (content.len == 0) break;
        }
        const pos = buf.lineColToByte(ln, 0);
        c.cursor = pos;
        if (!shift) c.anchor = pos;
        c.desired_col = 0;
    }
    self.normalizeCursors();
}
