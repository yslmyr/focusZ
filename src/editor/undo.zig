//! Editor undo operations (A6 split of editor.zig; architecture review
//! 2026-09-23 A6): plain functions on Editor, wired into the Editor struct
//! as decl aliases by editor.zig. Cross-group calls go through
//! self.method() and keep working regardless of home file.

const ed = @import("../editor.zig");
const Editor = ed.Editor;
const std = @import("std");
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
    /// Entry-point drift check for EDIT primitives (fixes-recheck r5
    /// P1-2): call BEFORE the op's first own mutation. At that moment any
    /// serial drift is FOREIGN (sibling pane / wholesale replace since our
    /// last recorded op) — the whole ledger is stale, drop it and let the
    /// new edit start a clean one. This closes the laundering window the
    /// undo/redo-entry-only guard left: sibling mutates → we type → push
    /// resynced blindly → Ctrl+Z replayed stale offsets.
    /// NOT inside pushUndo: our own mutate→push sequences would self-trigger
    /// (the r3 report's trap).
    /// The burn keeps OUR open group alive (fixes-recheck r6 P2-6):
    /// composite ops (sortLines/moveLines/replace-all/multi-cursor deletes)
    /// reach their first primitive AFTER beginUndoGroup — clearing
    /// undo_group there scattered the rest of the batch into per-record
    /// undo steps with "text temporarily gone" intermediate states.
    pub fn checkForeignDrift(self: *Editor) void {
        if (self.last_seen_serial != self.buffer.edit_serial) {
            const had_history = self.undo_stack.items.len > 0 or self.redo_stack.items.len > 0;
            const group = self.undo_group;
            self.clearUndoRedo();
            self.undo_group = group;
            if (had_history) {
                self.history_dropped = true; // surfaced as a notify by afterEdit (empty ledgers have nothing to drop — r6 P3)
            }
        }
    }

    pub fn reserveUndo(self: *Editor, count: usize) !void {
        try self.undo_stack.ensureTotalCapacity(self.allocator, self.undo_stack.items.len + count);
    }

    /// Cap a ledger stack by evicting WHOLE groups from the front (r5 P1-3
    /// rolling window + r6 P2-5: cutting a CLOSED group at the window edge
    /// left its head evicted and Ctrl+Z silently half-reverting the op).
    /// `exempt_group` protects a currently-open group's trailing run — it
    /// may exceed the cap until it closes (bounded by the single op's size).
    /// Single prefix move = O(n), not orderedRemove(0) per entry.
    fn capLedger(self: *Editor, stack: *std.ArrayListUnmanaged(Edit), exempt_group: u32) void {
        if (stack.items.len <= max_undo_entries) return;
        var evictable: usize = stack.items.len; // no open group: everything is fair game (front-evicted, tail survives)
        if (exempt_group != 0) {
            var g0 = stack.items.len;
            while (g0 > 0 and stack.items[g0 - 1].group == exempt_group) g0 -= 1;
            evictable = g0;
        }
        // Evict whole groups from the front until back at/under the cap.
        var k: usize = 0;
        while (stack.items.len - k > max_undo_entries and k < evictable) {
            const boundary = stack.items[k].group;
            k += 1;
            while (k < evictable and stack.items[k].group == boundary) k += 1;
        }
        if (k == 0) return;
        const items = stack.items;
        for (items[0..k]) |*oldest| oldest.deinit(self.allocator);
        std.mem.copyForwards(@TypeOf(items[0]), items[0..], items[k..]);
        stack.items.len -= k;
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
        capLedger(self, &self.undo_stack, self.undo_group);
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
            const had_history = self.undo_stack.items.len > 0 or self.redo_stack.items.len > 0;
            self.clearUndoRedo();
            if (had_history) self.history_dropped = true; // surfaced by afterEdit (r5 P3; empty ledgers don't notify — r6 P3)
            return;
        }
        if (self.undo_stack.items.len == 0) return;
        // Reserve BEFORE the first pop (fixes-recheck r5 P2-9): a reserve
        // OOM after the pop stranded the record — evaporated AND leaked.
        const group0 = self.undo_stack.items[self.undo_stack.items.len - 1].group;
        var group_len: usize = 0;
        for (self.undo_stack.items) |e| {
            if (e.group == group0) group_len += 1;
        }
        try self.redo_stack.ensureTotalCapacity(self.allocator, self.redo_stack.items.len + group_len);
        const first = self.undo_stack.pop().?;
        const group = first.group;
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
        self.dirty = true; // set per applied step (r6 P3): a mid-group OOM used to leave an applied half unmarked
        self.last_seen_serial = self.buffer.edit_serial; // per-step resync (r5 P2-8)
        // The redo mirror KEEPS the record's kind (fixes-recheck r6 P0-1):
        // applyRedoOne re-applies the original edit (insert => insert,
        // delete => deleteRange). The old mirror FLIPPED the kind while the
        // apply side stayed original-semantics — every successful redo ran
        // the INVERSE operation: redo of an undone insert ate the neighbor
        // byte, redo of an undone delete duplicated the text (dormant since
        // the initial commit; no test ever ran a successful redo).
        try self.redo_stack.append(self.allocator, .{
            .kind = edit.kind,
            .pos = edit.pos,
            .text = mirror_text,
            .group = edit.group,
        });
        capLedger(self, &self.redo_stack, edit.group); // exempt the group UNDER TRANSFER: undoing a >cap group must not truncate the redo side mid-build (self-review catch on r6 P2-8)
    }

    pub fn redo(self: *Editor) !void {
        self.clearExtraCursors(); // same staleness argument as undo
        if (self.last_seen_serial != self.buffer.edit_serial) {
            const had_history = self.undo_stack.items.len > 0 or self.redo_stack.items.len > 0;
            self.clearUndoRedo();
            if (had_history) self.history_dropped = true; // surfaced by afterEdit (empty ledgers don't notify — r6 P3)
            return;
        }
        if (self.redo_stack.items.len == 0) return;
        const rgroup0 = self.redo_stack.items[self.redo_stack.items.len - 1].group;
        var rgroup_len: usize = 0;
        for (self.redo_stack.items) |e| {
            if (e.group == rgroup0) rgroup_len += 1;
        }
        try self.undo_stack.ensureTotalCapacity(self.allocator, self.undo_stack.items.len + rgroup_len);
        const first = self.redo_stack.pop().?;
        const group = first.group;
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
        // Mirror the applyUndoOne fix (fixes-recheck r5 P2-9c): dupe BEFORE
        // the mutation with an errdefer, or a redo-append OOM left the just-
        // deleted text permanently lost with a missing ledger entry.
        const mirror_text = try self.allocator.dupe(u8, edit.text);
        errdefer self.allocator.free(mirror_text);
        switch (edit.kind) {
            .insert => try self.buffer.insert(edit.pos, edit.text),
            .delete => self.buffer.deleteRange(edit.pos, edit.pos + edit.text.len),
        }
        self.cursor = edit.pos + if (edit.kind == .insert) edit.text.len else 0;
        self.anchor = self.cursor;
        self.dirty = true; // set per applied step (r6 P3)
        // Resync per applied step (fixes-recheck r5 P2-8): a mid-group OOM
        // used to skip the tail resync while the applied half already moved
        // the serial — the retry then burned the remaining history.
        self.last_seen_serial = self.buffer.edit_serial;
        // Re-applying an edit pushes its record back onto the undo stack in
        // the ORIGINAL semantics (insert record => it inserted text) — the
        // redo mirror already kept the kind (r6 P0-1), so push it straight
        // through and cap like pushUndo does (the redo path used to bypass
        // the cap entirely — r6 P2-8).
        try self.undo_stack.append(self.allocator, .{
            .kind = edit.kind,
            .pos = edit.pos,
            .text = mirror_text,
            .group = edit.group,
        });
        capLedger(self, &self.undo_stack, edit.group); // same trailing-run exemption for the group being re-pushed
    }

test "delete then undo restores text (r5 P0 repro)" {
    // The r4 guard resynced to the PRE-delete serial inside pushUndo; after
    // every backspace the first Ctrl+Z burned the whole ledger instead of
    // reverting the deletion. This exact sequence was absent from all 212
    // tests.
    const alloc = std.testing.allocator;
    var buf = try @import("../buffer.zig").Buffer.init(alloc, "hello");
    defer buf.deinit();
    var e = Editor.init(alloc, &buf);
    defer e.deinit();
    e.cursor = 5; // insert at the tail
    e.anchor = 5;
    try e.insertText(" world");
    try expectText("hello world", &buf);
    try e.deleteRangeRecorded(5, 11);
    try expectText("hello", &buf);
    try e.undo();
    try expectText("hello world", &buf); // deletion reverted, NOT history burned
    try e.undo();
    try expectText("hello", &buf); // the insert also still undoable
}

test "interleaved sibling edit does not replay stale offsets (r5 P1-2)" {
    // A records -> sibling B mutates the shared buffer -> A types again ->
    // A's undo must revert only A's LAST keystroke on the fresh offsets —
    // the r4 guard laundled the drift via pushUndo's unconditional resync.
    const alloc = std.testing.allocator;
    var buf = try @import("../buffer.zig").Buffer.init(alloc, "abcd");
    defer buf.deinit();
    var a = Editor.init(alloc, &buf);
    defer a.deinit();
    var b = Editor.init(alloc, &buf);
    defer b.deinit();
    a.cursor = 4;
    a.anchor = 4;
    try a.insertText("X"); // "abcdX", a's ledger: insert@4
    b.cursor = 0;
    b.anchor = 0;
    try b.insertText("Y"); // "YabcdX" — a's offsets stale by 1
    a.cursor = 6;
    a.anchor = 6;
    try a.insertText("Z"); // drift check fires: a's stale ledger dropped; fresh: insert@6
    try a.undo();
    try expectText("YabcdX", &buf); // only Z reverted; no byte-eating from stale replay
    // SECOND undo: the pre-drift ledger (insert@4, stale by B's shift) must
    // have been dropped by the entry check — replaying it here would eat a
    // wrong byte ("YabcX"). This is the assertion that catches the r4
    // laundering defect.
    try a.undo();
    try expectText("YabcdX", &buf);
}

test "redo guard drops ledger on drift (r5 P2-10)" {
    const alloc = std.testing.allocator;
    var buf = try @import("../buffer.zig").Buffer.init(alloc, "one");
    defer buf.deinit();
    var a = Editor.init(alloc, &buf);
    defer a.deinit();
    var b = Editor.init(alloc, &buf);
    defer b.deinit();
    a.cursor = 3;
    a.anchor = 3;
    try a.insertText("!"); // redoable state after an undo below
    try a.undo();
    try expectText("one", &buf);
    try std.testing.expect(a.redo_stack.items.len > 0);
    b.cursor = 0;
    b.anchor = 0;
    try b.insertText(">>"); // drift: a's redo offsets stale
    try a.redo(); // must no-op via the guard, not replay
    try expectText(">>one", &buf);
    try std.testing.expectEqual(@as(usize, 0), a.redo_stack.items.len);
}

test "4097th standalone keystroke keeps a rolling window (r5 P1-3)" {
    // The r4 eviction rewrite wiped the WHOLE stack on the 4097th standalone
    // push. Rolling window: len stays at cap and the just-pushed record
    // survives at the tail.
    const alloc = std.testing.allocator;
    var buf = try @import("../buffer.zig").Buffer.init(alloc, "");
    defer buf.deinit();
    var e = Editor.init(alloc, &buf);
    defer e.deinit();
    var i: usize = 0;
    const cap = max_undo_entries;
    while (i < cap + 1) : (i += 1) {
        try e.pushUndo(.{ .kind = .insert, .pos = 0, .text = try alloc.dupe(u8, "k") });
    }
    try std.testing.expectEqual(cap, e.undo_stack.items.len); // not 0, not 1
    // the just-pushed record is the newest: undo rewinds it
    try e.undo();
    try std.testing.expectEqual(cap - 1, e.undo_stack.items.len);
}

test "closed huge group then keystroke: evicted as a WHOLE group, never cut mid-group (r6 P2-5)" {
    const alloc = std.testing.allocator;
    var buf = try @import("../buffer.zig").Buffer.init(alloc, "");
    defer buf.deinit();
    var e = Editor.init(alloc, &buf);
    defer e.deinit();
    const cap = max_undo_entries;
    e.beginUndoGroup();
    var i: usize = 0;
    while (i < cap + 500) : (i += 1) {
        try e.pushUndo(.{ .kind = .insert, .pos = 0, .text = try alloc.dupe(u8, "g") });
    }
    e.endUndoGroup();
    // group closed: the oversized group leaves as ONE unit at the next
    // push (cutting it at the cap would leave a Ctrl+Z that silently
    // half-reverts the op) — the keystroke's own record survives alone.
    try e.pushUndo(.{ .kind = .insert, .pos = 0, .text = try alloc.dupe(u8, "s") });
    try std.testing.expectEqual(@as(usize, 1), e.undo_stack.items.len);
    // and that survivor is undoable
    try e.undo();
    try std.testing.expectEqual(@as(usize, 0), e.undo_stack.items.len);
}

test "redo after undo of a mid-line insert restores it (r6 P0-1)" {
    const alloc = std.testing.allocator;
    var buf = try @import("../buffer.zig").Buffer.init(alloc, "hello");
    defer buf.deinit();
    var e = Editor.init(alloc, &buf);
    defer e.deinit();
    e.cursor = 2;
    e.anchor = 2;
    try e.insertText("X"); // "heXllo"
    try e.undo(); // "hello"
    try e.redo(); // must be "heXllo" again — the old flipped mirror ate 'l'
    try expectText("heXllo", &buf);
}

test "redo after undo of a delete re-deletes, not duplicates (r6 P0-1)" {
    const alloc = std.testing.allocator;
    var buf = try @import("../buffer.zig").Buffer.init(alloc, "hello");
    defer buf.deinit();
    var e = Editor.init(alloc, &buf);
    defer e.deinit();
    try e.deleteRangeRecorded(2, 3); // "helo"
    try e.undo(); // "hello"
    try e.redo(); // must be "helo" again — the old flipped mirror re-inserted
    try expectText("helo", &buf);
}

test "drift burn keeps OUR open group whole (r6 P2-6)" {
    const alloc = std.testing.allocator;
    var buf = try @import("../buffer.zig").Buffer.init(alloc, "a\nb\n");
    defer buf.deinit();
    var a = Editor.init(alloc, &buf);
    defer a.deinit();
    var b = Editor.init(alloc, &buf);
    defer b.deinit();
    // B mutates the shared buffer AFTER A already has history
    b.cursor = 0;
    b.anchor = 0;
    try b.insertText(">");
    // A's composite op (indentLines = beginUndoGroup + insertAt per line)
    // must still land as ONE undo step despite the drift burn at its first
    // primitive entry.
    a.anchor = 0;
    a.cursor = buf.len;
    try a.indentLines(&buf);
    try expectText("    >a\n    b\n", &buf);
    try a.undo(); // whole indent reverts in one step
    try expectText(">a\nb\n", &buf);
}

test "empty ledger does not raise history_dropped on drift (r6 P3)" {
    const alloc = std.testing.allocator;
    var buf = try @import("../buffer.zig").Buffer.init(alloc, "x");
    defer buf.deinit();
    var a = Editor.init(alloc, &buf);
    defer a.deinit();
    var b = Editor.init(alloc, &buf);
    defer b.deinit();
    b.cursor = 1;
    b.anchor = 1;
    try b.insertText("y");
    a.undo() catch {}; // A never edited: drift present, nothing to drop
    try std.testing.expect(!a.history_dropped);
}

test "undo+redo of a >cap group transfers it whole, both sides (r6 P2-8 self-review)" {
    const alloc = std.testing.allocator;
    var buf = try @import("../buffer.zig").Buffer.init(alloc, "");
    defer buf.deinit();
    var e = Editor.init(alloc, &buf);
    defer e.deinit();
    const cap = max_undo_entries;
    e.beginUndoGroup();
    var i: usize = 0;
    while (i < cap + 500) : (i += 1) {
        try e.pushUndo(.{ .kind = .insert, .pos = 0, .text = try alloc.dupe(u8, "g") });
    }
    e.endUndoGroup();
    try e.undo(); // rewinds the WHOLE oversized group
    try std.testing.expectEqual(@as(usize, 0), e.undo_stack.items.len);
    // the redo side received all cap+500 records — the mid-build cap must
    // exempt the group under transfer, not truncate it at 4096
    try std.testing.expectEqual(cap + 500, e.redo_stack.items.len);
    try e.redo(); // re-pushes the whole group back onto the undo side
    try std.testing.expectEqual(cap + 500, e.undo_stack.items.len);
    try std.testing.expectEqual(@as(usize, 0), e.redo_stack.items.len);
}

fn expectText(want: []const u8, b: *const @import("../buffer.zig").Buffer) !void {
    var tmp: [128]u8 = undefined;
    const got = b.copyRange(0, @min(b.len, tmp.len), &tmp);
    try std.testing.expectEqualStrings(want, got);
}
