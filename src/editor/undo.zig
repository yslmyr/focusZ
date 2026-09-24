//! Editor undo operations (A6 split of editor.zig; architecture review
//! 2026-09-23 A6): plain functions on Editor, wired into the Editor struct
//! as decl aliases by editor.zig. Cross-group calls go through
//! self.method() and keep working regardless of home file.

const ed = @import("../editor.zig");
const Editor = ed.Editor;
const Edit = ed.Edit;
const Buffer = @import("../buffer.zig").Buffer;
const CursorPos = Editor.CursorPos;
const DeleteDir = Editor.DeleteDir;
const max_undo_entries = Editor.max_undo_entries;
    /// Group every push between here and endUndoGroup into one undo step.
    pub fn beginUndoGroup(self: *Editor) void {
        self.undo_group = self.next_group;
        self.next_group +%= 1;
    }

    pub fn endUndoGroup(self: *Editor) void {
        self.undo_group = 0;
    }

    /// Reserve capacity for exactly one more undo record BEFORE a mutation:
    /// with the slot reserved, the post-mutation push cannot OOM, so the
    /// record and the mutation are effectively atomic (fixes-recheck P2 #7:
    /// the two orders each had a half-applied window).
    pub fn reserveUndo(self: *Editor, count: usize) !void {
        try self.undo_stack.ensureTotalCapacity(self.allocator, self.undo_stack.items.len + count);
    }

    pub fn pushUndo(self: *Editor, edit_in: Edit) !void {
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
        // Bound the stack : drop the oldest entry beyond the cap. Eviction
        // must not eat the OPEN group's head (fixes-recheck r4 P2 #7): walk
        // back to the start of the newest group and evict in whole-group
        // slices so a Ctrl+Z never stops mid-group on a huge ledger.
        while (self.undo_stack.items.len > max_undo_entries) {
            var cut: ?usize = self.undo_stack.items.len - 1;
            if (self.undo_group != 0) {
                // Eviction must not eat the OPEN group's head: if everything
                // up to the cut point belongs to the open group, evict
                // nothing this round (the ledger keeps growing until the
                // group closes — bounded by the single operation's size).
                while (cut.? > 0 and self.undo_stack.items[cut.?].group == self.undo_group) cut.? -= 1;
                if (self.undo_stack.items[cut.?].group == self.undo_group) cut = null;
            }
            if (cut == null) break;
            var i: usize = 0;
            while (i <= cut.?) : (i += 1) {
                var oldest = self.undo_stack.orderedRemove(0);
                oldest.deinit(self.allocator);
            }
        }
        // OUR mutation is now recorded: resync so the entry-level drift
        // check only fires on FOREIGN mutations (split-pane siblings on the
        // shared buffer, reload/convert wholesale replacement) — the read
        // side of the shared-buffer guard (fixes-recheck r3 P1 / r4 P0-1).
        self.last_seen_serial = self.buffer.edit_serial;
    }

    /// Drop ALL undo/redo history. For whole-buffer replacements that are
    /// not edits (reload from disk, indentation conversion): stale records
    /// would replay against offsets that no longer exist and silently
    /// corrupt the text (fixes-recheck r2 P3, same family as alignCursors).
    pub fn clearUndoRedo(self: *Editor) void {
        for (self.undo_stack.items) |*edit| edit.deinit(self.allocator);
        self.undo_stack.clearRetainingCapacity();
        self.clearRedo();
        self.undo_group = 0;
        // Extra cursors hold absolute offsets that are just as stale as the
        // dropped ledger (fixes-recheck r3 P3 #7).
        self.clearExtraCursors();
        self.last_seen_serial = self.buffer.edit_serial; // resync: the fresh state is the observed state
    }

    pub fn clearRedo(self: *Editor) void {
        for (self.redo_stack.items) |*e| e.deinit(self.allocator);
        self.redo_stack.clearRetainingCapacity();
    }

    pub fn undo(self: *Editor) !void {
        // Extra cursors hold absolute byte offsets that this content change
        // invalidates — keeping them corrupted the next multi-cursor insert
        // . Drop them; the primary caret lands on the edit.
        self.clearExtraCursors();
        // Shared-buffer drift guard (fixes-recheck r4 P0-1: this comparison
        // is the guard r3 CLAIMED but never wrote): a split-pane sibling or
        // a wholesale replacement moved the buffer under our ledger — every
        // recorded offset is stale. Drop the ledger instead of replaying
        // corrupted offsets.
        if (self.last_seen_serial != self.buffer.edit_serial) {
            self.clearUndoRedo();
            return;
        }
        const first = self.undo_stack.pop() orelse return;
        const group = first.group;
        // Reserve redo capacity for the whole group up front (fixes-recheck
        // r4 P2 #8: a mid-group redo append OOM used to strand the popped
        // records).
        var group_len: usize = 1;
        for (self.undo_stack.items) |e| {
            if (e.group == group) group_len += 1;
        }
        try self.redo_stack.ensureTotalCapacity(self.allocator, self.redo_stack.items.len + group_len);
        try self.applyUndoOne(first);
        // Rewind the whole group in one Ctrl+Z .
        while (self.undo_stack.items.len > 0) {
            if (self.undo_stack.items[self.undo_stack.items.len - 1].group != group) break;
            const edit = self.undo_stack.pop().?;
            try self.applyUndoOne(edit);
        }
        self.last_seen_serial = self.buffer.edit_serial; // our replay is the observed state now
        self.dirty = true;
    }

    pub fn applyUndoOne(self: *Editor, edit_in: Edit) !void {
        var edit = edit_in;
        defer edit.deinit(self.allocator);
        // dupe BEFORE the mutation so an OOM cannot leak it (fixes-recheck
        // r4 P2 #8b: the inline-literal dupe leaked when the append failed).
        const mirror_text = try self.allocator.dupe(u8, edit.text);
        errdefer self.allocator.free(mirror_text);
        switch (edit.kind) {
            .insert => self.buffer.deleteRange(edit.pos, edit.pos + edit.text.len),
            .delete => try self.buffer.insert(edit.pos, edit.text),
        }
        self.cursor = edit.pos;
        self.anchor = edit.pos;
        try self.redo_stack.append(self.allocator, .{
            .kind = if (edit.kind == .insert) .delete else .insert,
            .pos = edit.pos,
            .text = mirror_text,
            .group = edit.group,
        });
    }

    pub fn redo(self: *Editor) !void {
        self.clearExtraCursors(); // same staleness argument as undo
        if (self.last_seen_serial != self.buffer.edit_serial) {
            self.clearUndoRedo();
            return;
        }
        const first = self.redo_stack.pop() orelse return;
        const group = first.group;
        var group_len: usize = 1;
        for (self.redo_stack.items) |e| {
            if (e.group == group) group_len += 1;
        }
        try self.undo_stack.ensureTotalCapacity(self.allocator, self.undo_stack.items.len + group_len);
        try self.applyRedoOne(first);
        while (self.redo_stack.items.len > 0) {
            if (self.redo_stack.items[self.redo_stack.items.len - 1].group != group) break;
            const edit = self.redo_stack.pop().?;
            try self.applyRedoOne(edit);
        }
        self.last_seen_serial = self.buffer.edit_serial;
        self.dirty = true;
    }

    pub fn applyRedoOne(self: *Editor, edit_in: Edit) !void {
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
