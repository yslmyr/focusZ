//! Editor undo operations (A6 split of editor.zig; architecture review
//! 2026-09-23 A6): plain functions on Editor (passed as `anytype` to keep
//! src/editor/ a strict DAG with zero cycle back to editor.zig).

const std = @import("std");
const Buffer = @import("../buffer.zig").Buffer;
const types = @import("types.zig");
const Edit = types.Edit;
const CursorPos = types.CursorPos;
const CursorSnapshot = types.CursorSnapshot;
const max_undo_entries = types.max_undo_entries;
const deinitSnapshot = types.deinitSnapshot;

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

fn nextNonZeroGroup(self: anytype) u32 {
    var g = self.next_group;
    self.next_group +%= 1;
    if (g == 0) {
        g = self.next_group;
        self.next_group +%= 1;
    }
    return g;
}

/// Group every push between here and matching endUndoGroup into one undo step.
pub fn beginUndoGroup(self: anytype) void {
    if (self.undo_group_depth == 0) {
        self.undo_group = nextNonZeroGroup(self);
        if (self.pending_before_snapshot) |*old| {
            deinitSnapshot(old, self.allocator);
            self.pending_before_snapshot = null;
        }
        self.pending_before_snapshot = self.captureSnapshot(self.allocator) catch null;
    }
    self.undo_group_depth += 1;
}

pub fn endUndoGroup(self: anytype) void {
    if (self.undo_group_depth == 0) {
        self.undo_group = 0;
        if (self.pending_before_snapshot) |*pbs| {
            deinitSnapshot(pbs, self.allocator);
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
        deinitSnapshot(pbs, self.allocator);
        self.pending_before_snapshot = null;
    }
    self.col_sel = null;
    self.word_match_whole = null;
}

pub fn stampUndoAfter(self: anytype) void {
    if (self.undo_group != 0 or self.undo_stack.items.len == 0) return;
    const last = &self.undo_stack.items[self.undo_stack.items.len - 1];
    if (last.cursors_after) |*old| {
        deinitSnapshot(old, self.allocator);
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
pub fn checkForeignDrift(self: anytype) void {
    // Capture the full multi-cursor state BEFORE anything mutates so pushUndo
    // can attach it to the group's first record. Do not clobber an already
    // open group's before-snapshot.
    if (self.undo_group == 0) {
        if (self.pending_before_snapshot) |*old| {
            deinitSnapshot(old, self.allocator);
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

pub fn reserveUndo(self: anytype, count: usize) !void {
    try self.undo_stack.ensureTotalCapacity(self.allocator, self.undo_stack.items.len + count);
}

/// Cap a ledger stack by evicting WHOLE groups from the front (r5 P1-3
/// rolling window + r6 P2-5: cutting a CLOSED group at the window edge
/// left its head evicted and Ctrl+Z silently half-reverting the op).
/// `exempt_group` protects a currently-open group's trailing run — it
/// may exceed the cap until it closes (bounded by the single op's size).
/// Single prefix move = O(n), not orderedRemove(0) per entry.
fn capLedger(self: anytype, stack: *std.ArrayListUnmanaged(Edit), exempt_group: u32) void {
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

pub fn pushUndo(self: anytype, edit_in: Edit) !void {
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

pub fn clearLedgersOnly(self: anytype) void {
    for (self.undo_stack.items) |*edit| edit.deinit(self.allocator);
    self.undo_stack.clearRetainingCapacity();
    self.clearRedo();
    for (self.cursor_history.items) |*snap| deinitSnapshot(snap, self.allocator);
    self.cursor_history.clearRetainingCapacity();
    if (self.pending_before_snapshot) |*pbs| {
        deinitSnapshot(pbs, self.allocator);
        self.pending_before_snapshot = null;
    }
    self.undo_group = 0;
    self.undo_group_depth = 0;
    self.last_seen_serial = self.buffer.edit_serial;
}

/// Drop ALL undo/redo/cursor history. For whole-buffer replacements that are
/// not edits (reload from disk, indentation conversion): stale records and
/// extra cursors would replay against stale offsets.
pub fn clearUndoRedo(self: anytype) void {
    clearLedgersOnly(self);
    self.clearExtraCursors();
}

pub fn clearRedo(self: anytype) void {
    for (self.redo_stack.items) |*e| e.deinit(self.allocator);
    self.redo_stack.clearRetainingCapacity();
}

fn afterCursorOf(e: *const Edit) CursorPos {
    const c = if (e.kind == .insert) e.pos + e.text.len else e.pos;
    return .{ .cursor = c, .anchor = c };
}

pub fn undo(self: anytype) !void {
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

pub fn applyUndoOne(self: anytype, edit_in: Edit) !void {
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

pub fn redo(self: anytype) !void {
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

pub fn applyRedoOne(self: anytype, edit_in: Edit) !void {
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

fn snapshotsMatchCurrent(self: anytype, snap: *const CursorSnapshot) bool {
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

pub fn pushCursorHistory(self: anytype) void {
    const n = self.cursor_history.items.len;
    if (n > 0 and snapshotsMatchCurrent(self, &self.cursor_history.items[n - 1])) {
        return;
    }
    const snap = self.captureSnapshot(self.allocator) catch return;
    if (self.cursor_history.items.len >= 256) {
        deinitSnapshot(&self.cursor_history.items[0], self.allocator);
        std.mem.copyForwards(CursorSnapshot, self.cursor_history.items[0..], self.cursor_history.items[1..]);
        self.cursor_history.items.len -= 1;
    }
    self.cursor_history.append(self.allocator, snap) catch {
        var tmp = snap;
        deinitSnapshot(&tmp, self.allocator);
    };
}

pub fn cursorUndo(self: anytype, buf: *const Buffer) !void {
    while (self.cursor_history.items.len > 0) {
        var top = self.cursor_history.pop().?;
        defer deinitSnapshot(&top, self.allocator);
        if (snapshotsMatchCurrent(self, &top)) continue;
        try self.applySnapshot(&top, buf);
        self.col_sel = null;
        self.word_match_whole = null;
        return;
    }
}
