//! Editor undo operations (A6 split of editor.zig; architecture review
//! 2026-09-23 A6): plain functions on Editor, wired into the Editor struct
//! as decl aliases by editor.zig. Cross-group calls go through
//! self.method() and keep working regardless of home file.

const ed = @import("../editor.zig");
const Editor = ed.Editor;
const std = @import("std");
const Edit = ed.Edit;
const Buffer = @import("../buffer.zig").Buffer;
const CursorPos = @import("../editor.zig").CursorPos;
const DeleteDir = Editor.DeleteDir;
const max_undo_entries = Editor.max_undo_entries;
/// Group every push between here and endUndoGroup into one undo step.
pub fn beginUndoGroup(self: *Editor) void {
    self.undo_group = self.next_group;
    self.next_group +%= 1;
}

pub fn endUndoGroup(self: *Editor) void {
    // Group-close snapshot (report step #3): the caret as it stands after
    // the last member op IS the group's after-state — the writer knows it
    // exactly (ops that park the caret explicitly are covered; a heuristic
    // would lie). The back-fill in pushUndo handles the open-ended case.
    if (self.undo_group != 0 and self.undo_stack.items.len > 0) {
        const last = &self.undo_stack.items[self.undo_stack.items.len - 1];
        if (last.group == self.undo_group and last.cursor_after == null) {
            last.cursor_after = .{ .cursor = self.cursor, .anchor = self.anchor };
        }
    }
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
    // Snapshot the caret BEFORE anything mutates: this is the group-start
    // state pushUndo writes into the group's first record (report step #3).
    // Taken unconditionally — a burnt ledger still starts a fresh group
    // whose before-state is exactly the caret as it stands here.
    self.undo_cursor_pending = .{ .cursor = self.cursor, .anchor = self.anchor };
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
    // Group-start snapshot (report step #3): the FIRST record of a group —
    // standalone edits are their own group — carries the caret as it stood
    // at the edit primitive's entry (undo_cursor_pending). Two-phase undo
    // lands here on replay; redo compares against it. The PREVIOUS group's
    // last record also receives its after-caret here: the pending snapshot
    // is exactly "after the old group, before this one".
    const group_start = self.undo_stack.items.len == 0 or
        self.undo_stack.items[self.undo_stack.items.len - 1].group != edit.group;
    if (group_start) {
        if (self.undo_stack.items.len > 0) {
            const prev_last = &self.undo_stack.items[self.undo_stack.items.len - 1];
            if (prev_last.cursor_after == null) prev_last.cursor_after = self.undo_cursor_pending;
        }
        edit.cursor_before = self.undo_cursor_pending;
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

/// The caret a replayed record leaves behind: insert ends after its text,
/// delete ends at the deletion start. The group's LAST record therefore
/// describes where the user's caret stood when the group finished — the
/// "after" snapshot without storing one (report step #3).
fn afterCursorOf(e: *const Edit) CursorPos {
    const c = if (e.kind == .insert) e.pos + e.text.len else e.pos;
    return .{ .cursor = c, .anchor = c };
}

pub fn undo(self: *Editor) !void {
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
    // TWO-PHASE UNDO (report step #3, focus editors.jai:3104): when the
    // caret does NOT sit at the group's after-state, the first Ctrl+Z only
    // moves it there — "let people hit undo again to see the changes" —
    // and the second press replays. A caret already at the after-state
    // (the just-edited case) replays immediately, indistinguishable from
    // the old one-phase behavior. The after-state is the STORED one
    // (back-filled at group close / next push); the position heuristic
    // only covers the newest group whose after is not yet known.
    {
        const last = &self.undo_stack.items[self.undo_stack.items.len - 1];
        const after = last.cursor_after orelse afterCursorOf(last);
        if (self.cursor != after.cursor or self.anchor != after.anchor) {
            self.cursor = after.cursor;
            self.anchor = after.anchor;
            return;
        }
    }
    self.clearExtraCursors(); // extra cursors hold absolute offsets this content change invalidates
    // The group's FIRST record (deepest of the contiguous group segment)
    // carries the before-caret; grab it before the pops dismantle the range.
    const before: ?CursorPos = self.undo_stack.items[self.undo_stack.items.len - group_len].cursor_before;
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
    // Land the caret on the group's before-state (null = constructed
    // record: keep the replay's edit.pos landing).
    if (before) |cb| {
        self.cursor = cb.cursor;
        self.anchor = cb.anchor;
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
        .cursor_before = edit.cursor_before,
        .cursor_after = edit.cursor_after,
    });
    capLedger(self, &self.redo_stack, edit.group); // exempt the group UNDER TRANSFER: undoing a >cap group must not truncate the redo side mid-build (self-review catch on r6 P2-8)
}

pub fn redo(self: *Editor) !void {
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
    // TWO-PHASE REDO (mirror of undo): the replay must start from the
    // group's before-caret — the redo stack's TOP record is the group's
    // first and carries the snapshot. A caret elsewhere gets moved there
    // first (visual feedback), a caret already there replays immediately.
    const before = self.redo_stack.items[self.redo_stack.items.len - 1].cursor_before;
    if (before) |cb| {
        if (self.cursor != cb.cursor or self.anchor != cb.anchor) {
            self.cursor = cb.cursor;
            self.anchor = cb.anchor;
            return;
        }
    }
    self.clearExtraCursors(); // same staleness argument as undo
    // The group's LAST record (deepest of the contiguous redo segment) is
    // where the replay ends: land the caret at its after-state (stored, or
    // the position heuristic for a group that never got back-filled). The
    // value is COPIED before the replay — the pops invalidate the slot.
    const deepest_after: CursorPos = blk: {
        const d = self.redo_stack.items[self.redo_stack.items.len - rgroup_len];
        break :blk d.cursor_after orelse afterCursorOf(&d);
    };
    try self.undo_stack.ensureTotalCapacity(self.allocator, self.undo_stack.items.len + rgroup_len);
    const first = self.redo_stack.pop().?;
    const group = first.group;
    try self.applyRedoOne(first);
    while (self.redo_stack.items.len > 0) {
        if (self.redo_stack.items[self.redo_stack.items.len - 1].group != group) break;
        const edit = self.redo_stack.pop().?;
        try self.applyRedoOne(edit);
    }
    self.cursor = deepest_after.cursor;
    self.anchor = deepest_after.anchor;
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
        .cursor_before = edit.cursor_before,
        .cursor_after = edit.cursor_after,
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
    // the just-pushed record is the newest: undo rewinds it. (The caret is
    // parked at the record's after-state first — these pushes bypass the
    // edit primitives, so no caret snapshot was taken; a caret elsewhere
    // makes the two-phase undo only MOVE the caret, by design.)
    e.cursor = 1;
    e.anchor = 1;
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
    // and that survivor is undoable (caret parked at its after-state — see
    // the rolling-window test's note on bypassing the edit primitives)
    e.cursor = 1;
    e.anchor = 1;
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
