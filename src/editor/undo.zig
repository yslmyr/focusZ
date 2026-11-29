//! Editor undo operations (A6 split of editor.zig; architecture review
//! 2026-09-23 A6): plain functions on Editor, wired into the Editor struct
//! as decl aliases by editor.zig. Cross-group calls go through
//! self.method() and keep working regardless of home file.

const ed = @import("../editor.zig");
const Editor = ed.Editor;
const std = @import("std");
const Edit = ed.Edit;
const Buffer = @import("../buffer.zig").Buffer;
const CursorPos = ed.CursorPos;
const CursorSnapshot = ed.CursorSnapshot;
const DeleteDir = Editor.DeleteDir;
const max_undo_entries = Editor.max_undo_entries;

fn cloneSnapshot(alloc: std.mem.Allocator, src: *const CursorSnapshot) !CursorSnapshot {
    if (src.many.len == 0) {
        return .{
            .primary_index = 0,
            .focus_index = 0,
            .one = src.one,
            .many = &.{},
        };
    }
    const copy = try alloc.dupe(CursorPos, src.many);
    return .{
        .primary_index = src.primary_index,
        .focus_index = src.focus_index,
        .one = .{},
        .many = copy,
    };
}

fn nextNonZeroGroup(self: *Editor) u32 {
    var g = self.next_group;
    self.next_group +%= 1;
    if (g == 0) {
        g = self.next_group;
        self.next_group +%= 1;
    }
    return g;
}

/// Group every push between here and matching endUndoGroup into one undo step.
pub fn beginUndoGroup(self: *Editor) void {
    if (self.undo_group_depth == 0) {
        self.undo_group = nextNonZeroGroup(self);
        if (self.pending_before_snapshot) |*old| {
            Editor.deinitSnapshot(old, self.allocator);
            self.pending_before_snapshot = null;
        }
        self.pending_before_snapshot = self.captureSnapshot(self.allocator) catch null;
    }
    self.undo_group_depth += 1;
}

pub fn endUndoGroup(self: *Editor) void {
    if (self.undo_group_depth == 0) {
        self.undo_group = 0;
        if (self.pending_before_snapshot) |*pbs| {
            Editor.deinitSnapshot(pbs, self.allocator);
            self.pending_before_snapshot = null;
        }
        return;
    }
    self.undo_group_depth -= 1;
    if (self.undo_group_depth > 0) return;

    if (self.undo_group != 0 and self.undo_stack.items.len > 0) {
        const last = &self.undo_stack.items[self.undo_stack.items.len - 1];
        if (last.group == self.undo_group and last.cursors_after == null) {
            last.cursors_after = self.captureSnapshot(self.allocator) catch null;
        }
    }
    self.undo_group = 0;
    if (self.pending_before_snapshot) |*pbs| {
        Editor.deinitSnapshot(pbs, self.allocator);
        self.pending_before_snapshot = null;
    }
    self.col_sel = null;
    self.word_match_whole = null;
}

pub fn stampUndoAfter(self: *Editor) void {
    if (self.undo_group != 0 or self.undo_stack.items.len == 0) return;
    const last = &self.undo_stack.items[self.undo_stack.items.len - 1];
    if (last.cursors_after) |*old| {
        Editor.deinitSnapshot(old, self.allocator);
        last.cursors_after = null;
    }
    last.cursors_after = self.captureSnapshot(self.allocator) catch null;
    self.col_sel = null;
    self.word_match_whole = null;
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
    // Capture the full multi-cursor state BEFORE anything mutates so pushUndo
    // can attach it to the group's first record. Do not clobber an already
    // open group's before-snapshot.
    if (self.undo_group == 0) {
        if (self.pending_before_snapshot) |*old| {
            Editor.deinitSnapshot(old, self.allocator);
            self.pending_before_snapshot = null;
        }
        self.pending_before_snapshot = self.captureSnapshot(self.allocator) catch null;
    } else if (self.pending_before_snapshot == null) {
        self.pending_before_snapshot = self.captureSnapshot(self.allocator) catch null;
    }
    if (self.last_seen_serial != self.buffer.edit_serial) {
        const had_history = self.undo_stack.items.len > 0 or self.redo_stack.items.len > 0;
        const group = self.undo_group;
        const depth = self.undo_group_depth;
        const pbs = self.pending_before_snapshot;
        self.pending_before_snapshot = null;
        clearLedgersOnly(self);
        self.undo_group = group;
        self.undo_group_depth = depth;
        self.pending_before_snapshot = pbs;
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
    // Standalone edits get a unique non-zero group so undo rewinds exactly one;
    // inside begin/endUndoGroup everything shares the OPEN group id.
    if (edit.group == 0) {
        if (self.undo_group != 0) {
            edit.group = self.undo_group;
        } else {
            edit.group = nextNonZeroGroup(self);
        }
    }
    const group_start = self.undo_stack.items.len == 0 or
        self.undo_stack.items[self.undo_stack.items.len - 1].group != edit.group;
    if (group_start) {
        if (self.pending_before_snapshot) |pbs| {
            self.pending_before_snapshot = null;
            if (self.undo_stack.items.len > 0) {
                const prev_last = &self.undo_stack.items[self.undo_stack.items.len - 1];
                if (prev_last.cursors_after == null) {
                    prev_last.cursors_after = cloneSnapshot(self.allocator, &pbs) catch null;
                }
            }
            edit.cursors_before = pbs;
        }
    }
    errdefer edit.deinit(self.allocator);
    try self.undo_stack.append(self.allocator, edit);
    capLedger(self, &self.undo_stack, self.undo_group);
    self.last_seen_serial = self.buffer.edit_serial;
}

pub fn clearLedgersOnly(self: *Editor) void {
    for (self.undo_stack.items) |*edit| edit.deinit(self.allocator);
    self.undo_stack.clearRetainingCapacity();
    self.clearRedo();
    for (self.cursor_history.items) |*snap| Editor.deinitSnapshot(snap, self.allocator);
    self.cursor_history.clearRetainingCapacity();
    if (self.pending_before_snapshot) |*pbs| {
        Editor.deinitSnapshot(pbs, self.allocator);
        self.pending_before_snapshot = null;
    }
    self.undo_group = 0;
    self.undo_group_depth = 0;
    self.last_seen_serial = self.buffer.edit_serial;
}

/// Drop ALL undo/redo/cursor history. For whole-buffer replacements that are
/// not edits (reload from disk, indentation conversion): stale records and
/// extra cursors would replay against stale offsets.
pub fn clearUndoRedo(self: *Editor) void {
    clearLedgersOnly(self);
    self.clearExtraCursors();
}

pub fn clearRedo(self: *Editor) void {
    for (self.redo_stack.items) |*e| e.deinit(self.allocator);
    self.redo_stack.clearRetainingCapacity();
}

fn afterCursorOf(e: *const Edit) CursorPos {
    const c = if (e.kind == .insert) e.pos + e.text.len else e.pos;
    return .{ .cursor = c, .anchor = c };
}

pub fn undo(self: *Editor) !void {
    if (self.last_seen_serial != self.buffer.edit_serial) {
        const had_history = self.undo_stack.items.len > 0 or self.redo_stack.items.len > 0;
        self.clearUndoRedo();
        if (had_history) self.history_dropped = true;
        return;
    }
    if (self.undo_stack.items.len == 0) return;

    const group0 = self.undo_stack.items[self.undo_stack.items.len - 1].group;
    var group_len: usize = 0;
    var scan = self.undo_stack.items.len;
    while (scan > 0 and self.undo_stack.items[scan - 1].group == group0) {
        scan -= 1;
        group_len += 1;
    }

    var need_gap: usize = 0;
    var max_need_gap: usize = 0;
    var need_cursors: usize = 0;
    var idx = self.undo_stack.items.len;
    while (idx > scan) {
        idx -= 1;
        const item = &self.undo_stack.items[idx];
        if (item.kind == .delete) {
            need_gap += item.text.len;
            if (need_gap > max_need_gap) max_need_gap = need_gap;
        } else {
            need_gap -|= item.text.len;
        }
        if (item.cursors_before) |cb| {
            if (cb.many.len > need_cursors) need_cursors = cb.many.len;
        }
    }

    // Reserve capacity before popping/mutating so post-pop cursor restoration,
    // buffer gap growth, notifications, and redo transfers cannot OOM mid-group.
    if (need_cursors > 1) {
        try self.cursors_buf.ensureTotalCapacity(self.allocator, need_cursors);
    }
    try self.redo_stack.ensureTotalCapacity(self.allocator, self.redo_stack.items.len + group_len);
    try self.buffer.notifications.ensureUnusedCapacity(self.buffer.allocator, group_len);
    if (max_need_gap > 0) try self.buffer.ensureGap(max_need_gap);

    const first = self.undo_stack.pop().?;
    const group = first.group;
    try self.applyUndoOne(first);
    while (self.undo_stack.items.len > 0) {
        if (self.undo_stack.items[self.undo_stack.items.len - 1].group != group) break;
        const edit = self.undo_stack.pop().?;
        try self.applyUndoOne(edit);
    }

    if (self.redo_stack.items.len > 0) {
        if (self.redo_stack.items[self.redo_stack.items.len - 1].cursors_before) |*cb| {
            try self.applySnapshot(cb, self.buffer);
        }
    }
    self.col_sel = null;
    self.word_match_whole = null;
    self.last_seen_serial = self.buffer.edit_serial;
    self.dirty = true;
}

pub fn applyUndoOne(self: *Editor, edit_in: Edit) !void {
    var edit = edit_in;
    errdefer edit.deinit(self.allocator);
    try self.redo_stack.ensureTotalCapacity(self.allocator, self.redo_stack.items.len + 1);
    switch (edit.kind) {
        .insert => self.buffer.deleteRange(edit.pos, edit.pos + edit.text.len),
        .delete => try self.buffer.insert(edit.pos, edit.text),
    }
    self.setSinglePos(edit.pos);
    self.dirty = true;
    self.last_seen_serial = self.buffer.edit_serial;
    self.redo_stack.appendAssumeCapacity(edit);
    capLedger(self, &self.redo_stack, edit.group);
}

pub fn redo(self: *Editor) !void {
    if (self.last_seen_serial != self.buffer.edit_serial) {
        const had_history = self.undo_stack.items.len > 0 or self.redo_stack.items.len > 0;
        self.clearUndoRedo();
        if (had_history) self.history_dropped = true;
        return;
    }
    if (self.redo_stack.items.len == 0) return;

    const rgroup0 = self.redo_stack.items[self.redo_stack.items.len - 1].group;
    var rgroup_len: usize = 0;
    var scan = self.redo_stack.items.len;
    while (scan > 0 and self.redo_stack.items[scan - 1].group == rgroup0) {
        scan -= 1;
        rgroup_len += 1;
    }

    const fallback_after = afterCursorOf(&self.redo_stack.items[scan]);
    var need_gap: usize = 0;
    var max_need_gap: usize = 0;
    var need_cursors: usize = 0;
    var idx = self.redo_stack.items.len;
    while (idx > scan) {
        idx -= 1;
        const item = &self.redo_stack.items[idx];
        if (item.kind == .insert) {
            need_gap += item.text.len;
            if (need_gap > max_need_gap) max_need_gap = need_gap;
        } else {
            need_gap -|= item.text.len;
        }
        if (item.cursors_after) |ca| {
            if (ca.many.len > need_cursors) need_cursors = ca.many.len;
        }
    }
    if (need_cursors > 1) {
        try self.cursors_buf.ensureTotalCapacity(self.allocator, need_cursors);
    }
    try self.undo_stack.ensureTotalCapacity(self.allocator, self.undo_stack.items.len + rgroup_len);
    try self.buffer.notifications.ensureUnusedCapacity(self.buffer.allocator, rgroup_len);
    if (max_need_gap > 0) try self.buffer.ensureGap(max_need_gap);

    const first = self.redo_stack.pop().?;
    const group = first.group;
    try self.applyRedoOne(first);
    while (self.redo_stack.items.len > 0) {
        if (self.redo_stack.items[self.redo_stack.items.len - 1].group != group) break;
        const edit = self.redo_stack.pop().?;
        try self.applyRedoOne(edit);
    }

    if (self.undo_stack.items.len > 0) {
        if (self.undo_stack.items[self.undo_stack.items.len - 1].cursors_after) |*ca| {
            try self.applySnapshot(ca, self.buffer);
        } else {
            self.setSingle(fallback_after.cursor, fallback_after.anchor, fallback_after.desired_col);
        }
    } else {
        self.setSingle(fallback_after.cursor, fallback_after.anchor, fallback_after.desired_col);
    }
    self.col_sel = null;
    self.word_match_whole = null;
    self.last_seen_serial = self.buffer.edit_serial;
    self.dirty = true;
}

pub fn applyRedoOne(self: *Editor, edit_in: Edit) !void {
    var edit = edit_in;
    errdefer edit.deinit(self.allocator);
    try self.undo_stack.ensureTotalCapacity(self.allocator, self.undo_stack.items.len + 1);
    switch (edit.kind) {
        .insert => try self.buffer.insert(edit.pos, edit.text),
        .delete => self.buffer.deleteRange(edit.pos, edit.pos + edit.text.len),
    }
    self.setSinglePos(edit.pos + if (edit.kind == .insert) edit.text.len else 0);
    self.dirty = true;
    self.last_seen_serial = self.buffer.edit_serial;
    self.undo_stack.appendAssumeCapacity(edit);
    capLedger(self, &self.undo_stack, edit.group);
}

fn snapshotsMatchCurrent(self: *const Editor, snap: *const CursorSnapshot) bool {
    const cur = self.allCursors();
    const s_slice: []const CursorPos = if (snap.many.len > 0) snap.many else (&snap.one)[0..1];
    if (cur.len != s_slice.len) return false;
    if (cur.len > 1) {
        if (snap.primary_index != self.primary_index or snap.focus_index != self.focus_index) return false;
    }
    for (cur, s_slice) |a, b| {
        if (a.cursor != b.cursor or a.anchor != b.anchor) return false;
    }
    return true;
}

pub fn pushCursorHistory(self: *Editor) void {
    const n = self.cursor_history.items.len;
    if (n > 0 and snapshotsMatchCurrent(self, &self.cursor_history.items[n - 1])) {
        return;
    }
    const snap = self.captureSnapshot(self.allocator) catch return;
    if (self.cursor_history.items.len >= 256) {
        Editor.deinitSnapshot(&self.cursor_history.items[0], self.allocator);
        std.mem.copyForwards(CursorSnapshot, self.cursor_history.items[0..], self.cursor_history.items[1..]);
        self.cursor_history.items.len -= 1;
    }
    self.cursor_history.append(self.allocator, snap) catch {
        var tmp = snap;
        Editor.deinitSnapshot(&tmp, self.allocator);
    };
}

pub fn cursorUndo(self: *Editor, buf: *const Buffer) !void {
    while (self.cursor_history.items.len > 0) {
        var top = self.cursor_history.pop().?;
        defer Editor.deinitSnapshot(&top, self.allocator);
        if (snapshotsMatchCurrent(self, &top)) continue;
        try self.applySnapshot(&top, buf);
        self.col_sel = null;
        self.word_match_whole = null;
        return;
    }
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
    e.setSinglePos(5); // insert at the tail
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
    a.setSinglePos(4);
    try a.insertText("X"); // "abcdX", a's ledger: insert@4
    b.setSinglePos(0);
    try b.insertText("Y"); // "YabcdX" — a's offsets stale by 1
    a.setSinglePos(6);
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
    a.setSinglePos(3);
    try a.insertText("!"); // redoable state after an undo below
    try a.undo();
    try expectText("one", &buf);
    try std.testing.expect(a.redo_stack.items.len > 0);
    b.setSinglePos(0);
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
    e.setSinglePos(1);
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
    e.setSinglePos(1);
    try e.undo();
    try std.testing.expectEqual(@as(usize, 0), e.undo_stack.items.len);
}

test "redo after undo of a mid-line insert restores it (r6 P0-1)" {
    const alloc = std.testing.allocator;
    var buf = try @import("../buffer.zig").Buffer.init(alloc, "hello");
    defer buf.deinit();
    var e = Editor.init(alloc, &buf);
    defer e.deinit();
    e.setSinglePos(2);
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
    b.setSinglePos(0);
    try b.insertText(">");
    // A's composite op (indentLines = beginUndoGroup + insertAt per line)
    // must still land as ONE undo step despite the drift burn at its first
    // primitive entry.
    a.setSingleSelection(0, buf.len);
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
    b.setSinglePos(1);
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

test "multi-cursor grouped edit undo/redo restores all cursors and selections" {
    const alloc = std.testing.allocator;
    var buf = try @import("../buffer.zig").Buffer.init(alloc, "foo bar baz");
    defer buf.deinit();
    var e = Editor.init(alloc, &buf);
    defer e.deinit();

    // 3 cursors including reversed anchor/cursor and custom primary/focus indices
    const pre = [_]CursorPos{
        .{ .cursor = 0, .anchor = 3, .desired_col = 0, .seq = 1 }, // reversed selection "foo"
        .{ .cursor = 7, .anchor = 4, .desired_col = 7, .seq = 2 }, // "bar"
        .{ .cursor = 11, .anchor = 8, .desired_col = 11, .seq = 3 }, // "baz"
    };
    try e.setCursors(&pre, 1, 2);

    e.beginUndoGroup();
    try e.deleteRangeRecorded(8, 11);
    try e.insertAt(8, "Z");
    try e.deleteRangeRecorded(4, 7);
    try e.insertAt(4, "Y");
    try e.deleteRangeRecorded(0, 3);
    try e.insertAt(0, "X");
    const post = [_]CursorPos{
        .{ .cursor = 1, .anchor = 1, .desired_col = 1, .seq = 1 },
        .{ .cursor = 3, .anchor = 3, .desired_col = 3, .seq = 2 },
        .{ .cursor = 5, .anchor = 5, .desired_col = 5, .seq = 3 },
    };
    try e.setCursors(&post, 0, 1);
    e.endUndoGroup();
    try expectText("X Y Z", &buf);

    // Move caret away before undo: VS Code 1-press undo still reverts immediately and restores pre cursors.
    e.setSinglePos(0);
    try e.undo();
    try expectText("foo bar baz", &buf);
    const restored = e.allCursors();
    try std.testing.expectEqual(@as(usize, 3), restored.len);
    try std.testing.expectEqual(@as(usize, 0), restored[0].cursor);
    try std.testing.expectEqual(@as(usize, 3), restored[0].anchor);
    try std.testing.expectEqual(@as(usize, 7), restored[1].cursor);
    try std.testing.expectEqual(@as(usize, 4), restored[1].anchor);
    try std.testing.expectEqual(@as(usize, 11), restored[2].cursor);
    try std.testing.expectEqual(@as(usize, 8), restored[2].anchor);
    try std.testing.expectEqual(@as(usize, 1), e.primary_index);
    try std.testing.expectEqual(@as(usize, 2), e.focus_index);

    // Move caret away before redo: 1-press redo re-applies text and restores post cursors immediately.
    e.setSinglePos(0);
    try e.redo();
    try expectText("X Y Z", &buf);
    const redone = e.allCursors();
    try std.testing.expectEqual(@as(usize, 3), redone.len);
    try std.testing.expectEqual(@as(usize, 1), redone[0].cursor);
    try std.testing.expectEqual(@as(usize, 3), redone[1].cursor);
    try std.testing.expectEqual(@as(usize, 5), redone[2].cursor);
    try std.testing.expectEqual(@as(usize, 0), e.primary_index);
    try std.testing.expectEqual(@as(usize, 1), e.focus_index);
}

test "cursorUndo restores cursor history without mutating buffer" {
    const alloc = std.testing.allocator;
    var buf = try @import("../buffer.zig").Buffer.init(alloc, "one two three");
    defer buf.deinit();
    var e = Editor.init(alloc, &buf);
    defer e.deinit();

    e.setSinglePos(2);
    e.pushCursorHistory();
    e.pushCursorHistory(); // duplicate suppressed
    try std.testing.expectEqual(@as(usize, 1), e.cursor_history.items.len);

    try e.addCursor(.{ .cursor = 6, .anchor = 4 }, true);
    e.pushCursorHistory();

    e.setSingleSelection(8, 13);
    try e.cursorUndo(&buf);
    try std.testing.expectEqual(@as(usize, 2), e.cursorCount());
    try std.testing.expectEqual(@as(usize, 2), e.allCursors()[0].cursor);
    try std.testing.expectEqual(@as(usize, 6), e.allCursors()[1].cursor);
    try std.testing.expectEqual(@as(usize, 4), e.allCursors()[1].anchor);

    try e.cursorUndo(&buf);
    try std.testing.expectEqual(@as(usize, 1), e.cursorCount());
    try std.testing.expectEqual(@as(usize, 2), e.primary().cursor);
    try expectText("one two three", &buf);

    // Bounded at 256 without leak on overflow
    var i: usize = 0;
    while (i < 270) : (i += 1) {
        try e.setCursors(&.{
            .{ .cursor = i % 5, .anchor = i % 5, .seq = 1 },
            .{ .cursor = 6 + (i % 4), .anchor = 6 + (i % 4), .seq = 2 },
        }, 0, 1);
        e.pushCursorHistory();
    }
    try std.testing.expect(e.cursor_history.items.len <= 256);
}

test "undo and redo transfer edit.text ownership without extra allocation and stay atomic on OOM" {
    const alloc = std.testing.allocator;
    // 1. Grouped undo and redo perform zero heap allocations when target capacity exists.
    {
        var failing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = 10_000 });
        const fa = failing.allocator();
        var buf = try Buffer.init(fa, "hello world");
        defer buf.deinit();
        var e = Editor.init(fa, &buf);
        defer e.deinit();

        // Pre-size redo_stack and notifications so undo/redo require zero allocations.
        try e.redo_stack.ensureTotalCapacity(fa, 4);
        try buf.notifications.ensureTotalCapacity(fa, 8);
        e.beginUndoGroup();
        try e.insertAt(0, ">>> ");
        try e.deleteRangeRecorded(4, 9); // removes "hello"
        e.endUndoGroup();
        try expectText(">>>  world", &buf);

        // Fail every allocation from now on: undo and redo must still succeed via ownership transfer.
        failing.fail_index = failing.alloc_index;
        try e.undo();
        try expectText("hello world", &buf);
        try e.redo();
        try expectText(">>>  world", &buf);
    }

    // 2. OOM on target-stack reservation before pop leaves the entire group intact.
    {
        var failing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = 10_000 });
        const fa = failing.allocator();
        var buf = try Buffer.init(fa, "abcd");
        defer buf.deinit();
        var e = Editor.init(fa, &buf);
        defer e.deinit();

        e.beginUndoGroup();
        try e.insertAt(0, "X");
        try e.insertAt(5, "Y");
        e.endUndoGroup();
        try expectText("XabcdY", &buf);

        failing.fail_index = failing.alloc_index; // redo_stack.ensureTotalCapacity will OOM
        try std.testing.expectError(error.OutOfMemory, e.undo());
        try std.testing.expectEqual(@as(usize, 2), e.undo_stack.items.len);
        try std.testing.expectEqual(@as(usize, 0), e.redo_stack.items.len);
        try expectText("XabcdY", &buf);

        // Once allocator recovers, the intact group still undoes cleanly.
        failing.fail_index = 10_000;
        try e.undo();
        try expectText("abcd", &buf);
    }

    // 3. OOM on undo_stack reservation during redo leaves redo_stack intact.
    {
        var failing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = 10_000 });
        const fa = failing.allocator();
        var buf = try Buffer.init(fa, "abcd");
        defer buf.deinit();
        var e = Editor.init(fa, &buf);
        defer e.deinit();

        try e.redo_stack.append(fa, .{
            .kind = .insert,
            .pos = 4,
            .text = try fa.dupe(u8, "!"),
            .group = 7,
        });
        failing.fail_index = failing.alloc_index; // undo_stack.ensureTotalCapacity will OOM
        try std.testing.expectError(error.OutOfMemory, e.redo());
        try std.testing.expectEqual(@as(usize, 1), e.redo_stack.items.len);
        try expectText("abcd", &buf);
    }
}

test "undo and redo pre-reserve buffer notifications so OOM keeps group atomic" {
    const alloc = std.testing.allocator;
    var failing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = 10_000 });
    const fa = failing.allocator();
    var buf = try Buffer.init(fa, "abcdef");
    defer buf.deinit();
    var e = Editor.init(fa, &buf);
    defer e.deinit();

    // Pre-reserve redo_stack and gap so ONLY buffer.notifications needs to allocate.
    try e.redo_stack.ensureTotalCapacity(fa, 4);
    e.beginUndoGroup();
    try e.deleteRangeRecorded(0, 2); // removes "ab"
    try e.insertAt(0, "XY"); // "XYcdef"
    e.endUndoGroup();
    try expectText("XYcdef", &buf);
    try std.testing.expectEqual(@as(usize, 2), e.undo_stack.items.len);

    // Force notifications to have zero capacity so undo must grow it before popping.
    buf.notifications.deinit(fa);
    buf.notifications = .empty;
    failing.fail_index = failing.alloc_index;
    try std.testing.expectError(error.OutOfMemory, e.undo());
    try std.testing.expectEqual(@as(usize, 2), e.undo_stack.items.len);
    try std.testing.expectEqual(@as(usize, 0), e.redo_stack.items.len);
    try expectText("XYcdef", &buf);

    // Recover allocator: full group undoes cleanly.
    failing.fail_index = 10_000;
    try e.undo();
    try expectText("abcdef", &buf);
    try std.testing.expectEqual(@as(usize, 0), e.undo_stack.items.len);
    try std.testing.expectEqual(@as(usize, 2), e.redo_stack.items.len);

    // Force notifications to have zero capacity again so redo must grow it before popping.
    buf.notifications.deinit(fa);
    buf.notifications = .empty;
    failing.fail_index = failing.alloc_index;
    try std.testing.expectError(error.OutOfMemory, e.redo());
    try std.testing.expectEqual(@as(usize, 0), e.undo_stack.items.len);
    try std.testing.expectEqual(@as(usize, 2), e.redo_stack.items.len);
    try expectText("abcdef", &buf);

    // Recover allocator: full group redoes cleanly.
    failing.fail_index = 10_000;
    try e.redo();
    try expectText("XYcdef", &buf);
    try std.testing.expectEqual(@as(usize, 2), e.undo_stack.items.len);
    try std.testing.expectEqual(@as(usize, 0), e.redo_stack.items.len);
}
