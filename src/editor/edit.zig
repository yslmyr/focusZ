//! Editor edit operations (A6 split of editor.zig; architecture review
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

    /// Delete [start, end) with undo recording (public, used by cut).
    pub fn deleteRangePublic(self: *Editor, start: usize, end: usize) !void {
        try self.deleteRangeRecorded(start, end);
    }

    pub fn deleteRangeRecorded(self: *Editor, start: usize, end: usize) !void {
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

