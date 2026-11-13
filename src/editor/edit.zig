//! Editor edit operations (A6 split of editor.zig; architecture review
//! 2026-09-23 A6): plain functions on Editor, wired into the Editor struct
//! as decl aliases by editor.zig. Cross-group calls go through
//! self.method() and keep working regardless of home file.

const std = @import("std");
const ed = @import("../editor.zig");
const Editor = ed.Editor;
const Buffer = @import("../buffer.zig").Buffer;
const CursorEditPlan = ed.CursorEditPlan;
pub fn insertText(self: *Editor, text: []const u8) !void {
    return self.insertTextMulti(text);
}

/// Insert a newline, inheriting each cursor line's leading whitespace.
pub fn insertNewlineAutoIndent(self: *Editor, buf: *const Buffer) !void {
    const src = self.allCursors();
    const n = src.len;
    const Span = struct { off: usize, len: usize };
    var plans_stack: [64]CursorEditPlan = undefined;
    var spans_stack: [64]Span = undefined;
    var plans_heap: ?[]CursorEditPlan = null;
    var spans_heap: ?[]Span = null;
    defer if (plans_heap) |h| self.allocator.free(h);
    defer if (spans_heap) |h| self.allocator.free(h);
    const plans: []CursorEditPlan = if (n <= 64) plans_stack[0..n] else blk: {
        plans_heap = try self.allocator.alloc(CursorEditPlan, n);
        break :blk plans_heap.?;
    };
    const spans: []Span = if (n <= 64) spans_stack[0..n] else blk: {
        spans_heap = try self.allocator.alloc(Span, n);
        break :blk spans_heap.?;
    };

    var pool: std.ArrayListUnmanaged(u8) = .empty;
    defer pool.deinit(self.allocator);
    var line_buf: [8192]u8 = undefined;
    for (src, 0..) |cp, i| {
        const s = cp.start();
        const e = cp.end();
        const lc = buf.byteToLineCol(s);
        const content = buf.lineSlice(lc.line, &line_buf);
        var indent_len: usize = 0;
        while (indent_len < content.len and (content[indent_len] == ' ' or content[indent_len] == '\t')) {
            indent_len += 1;
        }
        if (lc.col < indent_len) indent_len = lc.col;
        const off = pool.items.len;
        try pool.ensureUnusedCapacity(self.allocator, 1 + indent_len);
        pool.appendAssumeCapacity('\n');
        pool.appendSliceAssumeCapacity(content[0..indent_len]);
        const ins_len = 1 + indent_len;
        spans[i] = .{ .off = off, .len = ins_len };
        plans[i] = .{
            .del_start = s,
            .del_end = e,
            .insert = &.{},
            .new_cursor = s + ins_len,
            .new_anchor = s + ins_len,
            .new_desired_col = indent_len,
        };
    }
    for (spans, 0..) |sp, i| {
        plans[i].insert = pool.items[sp.off .. sp.off + sp.len];
    }
    try self.applyEditAcrossCursors(buf, plans);
}

/// Delete [start, end) with undo recording (public, used by cut).
pub fn deleteRangePublic(self: *Editor, start: usize, end: usize) !void {
    try self.deleteRangeRecorded(start, end);
}

pub fn deleteRangeRecorded(self: *Editor, start: usize, end: usize) !void {
    if (start >= end) return;
    self.checkForeignDrift(); // r5 P1-2
    try self.reserveUndo(1); // first: a failed reserve cannot leak the copy below (fixes-recheck §五 P3)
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
    // Atomic record+mutation (fixes-recheck P2 #7): reserved above, the
    // push cannot fail; deleteRange itself is infallible.
    self.pushUndo(.{ .kind = .delete, .pos = start, .text = exact }) catch unreachable; // capacity reserved above
    self.clearRedo();
    self.buffer.deleteRange(start, end);
    // pushUndo's tail resync observed the PRE-delete serial (this is the
    // one push-before-mutate path); resync again post-delete or the next
    // undo() treats our own deletion as foreign drift and burns the whole
    // ledger (fixes-recheck r5 P0: backspace→Ctrl+Z destroyed history).
    self.last_seen_serial = self.buffer.edit_serial;
    self.setSinglePos(start);
    self.dirty = true;
    self.stampUndoAfter();
}

pub fn deleteSelection(self: *Editor) !void {
    if (!self.hasSelection()) return;
    const sel = self.selection();
    try self.deleteRangeRecorded(sel.start, sel.end);
}

pub fn backspace(self: *Editor) !void {
    return self.deleteAtAllCursors(.left);
}

pub fn deleteForward(self: *Editor) !void {
    return self.deleteAtAllCursors(.right);
}
