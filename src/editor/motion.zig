//! Editor motion operations (A6 split of editor.zig; architecture review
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
    pub fn moveTo(self: *Editor, pos: usize, shift: bool) void {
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

