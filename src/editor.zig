// Editor state: cursor, selection, undo/redo.
// (focus's src/editors.jai + src/history.jai equivalent)
const std = @import("std");
const Allocator = std.mem.Allocator;
const Buffer = @import("buffer.zig").Buffer;
const types = @import("editor/types.zig");
const undo_ops = @import("editor/undo.zig");
const multicursor_ops = @import("editor/multicursor.zig");
const linops_ops = @import("editor/linops.zig");
const edit_ops = @import("editor/edit.zig");
const motion_ops = @import("editor/motion.zig");

pub const max_cursors = types.max_cursors;
pub const DeleteDir = types.DeleteDir;
pub const CursorPos = types.CursorPos;
pub const CursorSnapshot = types.CursorSnapshot;
pub const ColumnBoxState = types.ColumnBoxState;
pub const EditKind = types.EditKind;
pub const Edit = types.Edit;
pub const CursorEditPlan = types.CursorEditPlan;
pub const EditorViewport = types.EditorViewport;
pub const deinitSnapshot = types.deinitSnapshot;
pub const clampPosToBuffer = types.clampPosToBuffer;
pub const CharClass = types.CharClass;
pub const charClass = types.charClass;
pub const prevCluster = types.prevCluster;
pub const nextCluster = types.nextCluster;
pub const wordBoundaryLeft = types.wordBoundaryLeft;
pub const wordBoundaryRight = types.wordBoundaryRight;
pub const selectWordAt = types.selectWordAt;

pub const Editor = struct {
    // Re-export pure types/constants on Editor for existing `Editor.*` callers.
    pub const CursorPos = types.CursorPos;
    pub const CursorSnapshot = types.CursorSnapshot;
    pub const ColumnBoxState = types.ColumnBoxState;
    pub const EditKind = types.EditKind;
    pub const Edit = types.Edit;
    pub const CursorEditPlan = types.CursorEditPlan;
    pub const EditorViewport = types.EditorViewport;
    pub const DeleteDir = types.DeleteDir;
    pub const max_undo_entries = types.max_undo_entries;
    pub const indent_unit = types.indent_unit;
    pub const clampPosToBuffer = types.clampPosToBuffer;
    pub const deinitSnapshot = types.deinitSnapshot;
    pub const LineSpan = linops_ops.LineSpan;
    pub const CaseMode = linops_ops.CaseMode;
    pub const sortDescByCursor = multicursor_ops.sortDescByCursor;
    pub const lineBlockRange = linops_ops.lineBlockRange;

    // NOTE: the ~60 operation methods live in editor/{undo,multicursor,linops,
    // motion,edit}.zig with `self: anytype` (keeping src/editor/ a strict DAG
    // with zero cycle back to editor.zig) and are exposed here via thin typed
    // wrappers so value/pointer callers keep exact `*Editor` method semantics.
    // --- undo ---
    pub fn beginUndoGroup(self: *Editor) void {
        undo_ops.beginUndoGroup(self);
    }
    pub fn endUndoGroup(self: *Editor) void {
        undo_ops.endUndoGroup(self);
    }
    pub fn pushUndo(self: *Editor, edit_in: types.Edit) !void {
        return undo_ops.pushUndo(self, edit_in);
    }
    pub fn reserveUndo(self: *Editor, count: usize) !void {
        return undo_ops.reserveUndo(self, count);
    }
    pub fn checkForeignDrift(self: *Editor) void {
        undo_ops.checkForeignDrift(self);
    }
    pub fn clearRedo(self: *Editor) void {
        undo_ops.clearRedo(self);
    }
    pub fn clearLedgersOnly(self: *Editor) void {
        undo_ops.clearLedgersOnly(self);
    }
    pub fn clearUndoRedo(self: *Editor) void {
        undo_ops.clearUndoRedo(self);
    }
    pub fn stampUndoAfter(self: *Editor) void {
        undo_ops.stampUndoAfter(self);
    }
    pub fn undo(self: *Editor) !void {
        return undo_ops.undo(self);
    }
    pub fn redo(self: *Editor) !void {
        return undo_ops.redo(self);
    }
    pub fn applyUndoOne(self: *Editor, edit_in: types.Edit) !void {
        return undo_ops.applyUndoOne(self, edit_in);
    }
    pub fn applyRedoOne(self: *Editor, edit_in: types.Edit) !void {
        return undo_ops.applyRedoOne(self, edit_in);
    }
    pub fn pushCursorHistory(self: *Editor) void {
        undo_ops.pushCursorHistory(self);
    }
    pub fn cursorUndo(self: *Editor, buf: *const Buffer) !void {
        return undo_ops.cursorUndo(self, buf);
    }
    // --- multicursor ---
    pub fn applyEditAcrossCursors(self: *Editor, buf: *const Buffer, plans: []const types.CursorEditPlan) !void {
        return multicursor_ops.applyEditAcrossCursors(self, buf, plans);
    }
    pub fn insertTextMulti(self: *Editor, text: []const u8) !void {
        return multicursor_ops.insertTextMulti(self, text);
    }
    pub fn deleteAtAllCursors(self: *Editor, dir: types.DeleteDir) !void {
        return multicursor_ops.deleteAtAllCursors(self, dir);
    }
    pub fn backspaceMulti(self: *Editor) !void {
        return multicursor_ops.backspaceMulti(self);
    }
    pub fn deleteForwardMulti(self: *Editor) !void {
        return multicursor_ops.deleteForwardMulti(self);
    }
    pub fn deleteWordLeft(self: *Editor, buf: *const Buffer) !void {
        return multicursor_ops.deleteWordLeft(self, buf);
    }
    pub fn deleteWordRight(self: *Editor, buf: *const Buffer) !void {
        return multicursor_ops.deleteWordRight(self, buf);
    }
    pub fn moveAllVertical(self: *Editor, up: bool) void {
        multicursor_ops.moveAllVertical(self, up);
    }
    pub fn selectWordOrAddCursor(self: *Editor, buf: *const Buffer) !void {
        return multicursor_ops.selectWordOrAddCursor(self, buf);
    }
    pub fn nextOccurrence(self: *Editor, buf: *const Buffer, text: []const u8, from_pos: usize) ?usize {
        return multicursor_ops.nextOccurrence(self, buf, text, from_pos);
    }
    pub fn addCursorsToLineEnds(self: *Editor, buf: *const Buffer) void {
        multicursor_ops.addCursorsToLineEnds(self, buf);
    }
    pub fn createCursorRelative(self: *Editor, buf: *const Buffer, up: bool) void {
        multicursor_ops.createCursorRelative(self, buf, up);
    }
    pub fn swapSelections(self: *Editor) void {
        multicursor_ops.swapSelections(self);
    }
    pub fn removeLastExtraCursor(self: *Editor) void {
        multicursor_ops.removeLastExtraCursor(self);
    }
    pub fn moveSelectionToNextWord(self: *Editor, buf: *const Buffer) !void {
        return multicursor_ops.moveSelectionToNextWord(self, buf);
    }
    pub fn selectAllOccurrences(self: *Editor, buf: *const Buffer) !void {
        return multicursor_ops.selectAllOccurrences(self, buf);
    }
    pub fn alignCursors(self: *Editor, buf: *const Buffer) !void {
        return multicursor_ops.alignCursors(self, buf);
    }
    pub fn addCursorsToLineStarts(self: *Editor, buf: *const Buffer) void {
        multicursor_ops.addCursorsToLineStarts(self, buf);
    }
    // --- edit ---
    pub fn insertText(self: *Editor, text: []const u8) !void {
        return edit_ops.insertText(self, text);
    }
    pub fn insertNewlineAutoIndent(self: *Editor, buf: *const Buffer) !void {
        return edit_ops.insertNewlineAutoIndent(self, buf);
    }
    pub fn deleteRangePublic(self: *Editor, start: usize, end: usize) !void {
        return edit_ops.deleteRangePublic(self, start, end);
    }
    pub fn deleteRangeRecorded(self: *Editor, start: usize, end: usize) !void {
        return edit_ops.deleteRangeRecorded(self, start, end);
    }
    pub fn deleteSelection(self: *Editor) !void {
        return edit_ops.deleteSelection(self);
    }
    pub fn backspace(self: *Editor) !void {
        return edit_ops.backspace(self);
    }
    pub fn deleteForward(self: *Editor) !void {
        return edit_ops.deleteForward(self);
    }
    // --- linops ---
    pub fn copyRangeBig(self: *Editor, buf: *const Buffer, start: usize, end: usize, stack: []u8, heap: *?[]u8) []const u8 {
        return linops_ops.copyRangeBig(self, buf, start, end, stack, heap);
    }
    pub fn currentLineRange(self: *Editor, buf: *const Buffer) struct { start: usize, end: usize } {
        return linops_ops.currentLineRange(self, buf);
    }
    pub fn selectionLineSpan(self: *Editor, buf: *const Buffer) struct { l1: usize, l2: usize } {
        return linops_ops.selectionLineSpan(self, buf);
    }
    pub fn insertAt(self: *Editor, pos: usize, text: []const u8) !void {
        return linops_ops.insertAt(self, pos, text);
    }
    pub fn collectMergedLineSpans(self: *const Editor, buf: *const Buffer, alloc: Allocator) ![]LineSpan {
        return linops_ops.collectMergedLineSpans(self, buf, alloc);
    }
    pub fn duplicateLinesBelow(self: *Editor, buf: *const Buffer) !void {
        return linops_ops.duplicateLinesBelow(self, buf);
    }
    pub fn moveLines(self: *Editor, buf: *const Buffer, up: bool) !void {
        return linops_ops.moveLines(self, buf, up);
    }
    pub fn joinLines(self: *Editor, buf: *const Buffer) !void {
        return linops_ops.joinLines(self, buf);
    }
    pub fn indentLines(self: *Editor, buf: *const Buffer) !void {
        return linops_ops.indentLines(self, buf);
    }
    pub fn indentLinesWithWidth(self: *Editor, buf: *const Buffer, raw_width: usize) !void {
        return linops_ops.indentLinesWithWidth(self, buf, raw_width);
    }
    pub fn indentOrNextTabstop(self: *Editor, buf: *const Buffer, raw_tab_size: usize) !void {
        return linops_ops.indentOrNextTabstop(self, buf, raw_tab_size);
    }
    pub fn unindentLines(self: *Editor, buf: *const Buffer) !void {
        return linops_ops.unindentLines(self, buf);
    }
    pub fn unindentLinesWithWidth(self: *Editor, buf: *const Buffer, raw_width: usize) !void {
        return linops_ops.unindentLinesWithWidth(self, buf, raw_width);
    }
    pub fn toggleComment(self: *Editor, buf: *const Buffer) !void {
        return linops_ops.toggleComment(self, buf);
    }
    pub fn toggleBlockComment(self: *Editor, buf: *const Buffer) !void {
        return linops_ops.toggleBlockComment(self, buf);
    }
    pub fn selectLine(self: *Editor, buf: *const Buffer) void {
        linops_ops.selectLine(self, buf);
    }
    pub fn deleteToLineEnd(self: *Editor, buf: *const Buffer) !void {
        return linops_ops.deleteToLineEnd(self, buf);
    }
    pub fn deleteToLineStart(self: *Editor, buf: *const Buffer) !void {
        return linops_ops.deleteToLineStart(self, buf);
    }
    pub fn changeCaseCycle(self: *Editor, buf: *const Buffer) !void {
        return linops_ops.changeCaseCycle(self, buf);
    }
    pub fn newLineBelow(self: *Editor, buf: *const Buffer) !void {
        return linops_ops.newLineBelow(self, buf);
    }
    pub fn sortLines(self: *Editor, buf: *const Buffer) !void {
        return linops_ops.sortLines(self, buf);
    }
    pub fn deleteLine(self: *Editor, buf: *const Buffer) !void {
        return linops_ops.deleteLine(self, buf);
    }
    pub fn deleteLineAndGoUp(self: *Editor, buf: *const Buffer) !void {
        return linops_ops.deleteLineAndGoUp(self, buf);
    }
    pub fn newLineAbove(self: *Editor, buf: *const Buffer) !void {
        return linops_ops.newLineAbove(self, buf);
    }
    pub fn joinLinesTight(self: *Editor, buf: *const Buffer) !void {
        return linops_ops.joinLinesTight(self, buf);
    }
    pub fn changeCase(self: *Editor, buf: *const Buffer, mode: CaseMode) !void {
        return linops_ops.changeCase(self, buf, mode);
    }
    pub fn stripTrailingWhitespace(self: *Editor, buf: *const Buffer) !void {
        return linops_ops.stripTrailingWhitespace(self, buf);
    }
    pub fn autoindentRegion(self: *Editor, buf: *const Buffer) !void {
        return linops_ops.autoindentRegion(self, buf);
    }
    // --- motion ---
    pub fn moveTo(self: *Editor, pos: usize, shift: bool) void {
        motion_ops.moveTo(self, pos, shift);
    }
    pub fn moveLeft(self: *Editor, shift: bool) void {
        motion_ops.moveLeft(self, shift);
    }
    pub fn moveRight(self: *Editor, shift: bool) void {
        motion_ops.moveRight(self, shift);
    }
    pub fn moveUp(self: *Editor, shift: bool) void {
        motion_ops.moveUp(self, shift);
    }
    pub fn moveDown(self: *Editor, shift: bool) void {
        motion_ops.moveDown(self, shift);
    }
    pub fn moveVerticalSteps(self: *Editor, steps: usize, up: bool, shift: bool) void {
        motion_ops.moveVerticalSteps(self, steps, up, shift);
    }
    pub fn moveHome(self: *Editor, shift: bool) void {
        motion_ops.moveHome(self, shift);
    }
    pub fn moveEnd(self: *Editor, shift: bool) void {
        motion_ops.moveEnd(self, shift);
    }
    pub fn moveByWord(self: *Editor, buf: *const Buffer, dir_right: bool, through_word: bool, shift: bool) void {
        motion_ops.moveByWord(self, buf, dir_right, through_word, shift);
    }
    pub fn moveToFileEdge(self: *Editor, end: bool, shift: bool) void {
        motion_ops.moveToFileEdge(self, end, shift);
    }
    pub fn selectAll(self: *Editor) void {
        motion_ops.selectAll(self);
    }
    pub fn jumpToMatchingBracket(self: *Editor, buf: *const Buffer) void {
        motion_ops.jumpToMatchingBracket(self, buf);
    }
    pub fn moveToEmptyLine(self: *Editor, buf: *const Buffer, up: bool, shift: bool) void {
        motion_ops.moveToEmptyLine(self, buf, up, shift);
    }
    viewport: types.EditorViewport = .{},
    allocator: Allocator,
    buffer: *Buffer,
    inline_primary: [1]types.CursorPos = .{.{}},
    cursors_buf: std.ArrayList(types.CursorPos) = .empty,
    primary_index: usize = 0,
    focus_index: usize = 0,
    next_cursor_seq: u64 = 1,
    cursor_limit_hit: bool = false,
    col_sel: ?types.ColumnBoxState = null,
    word_match_whole: ?bool = null,
    cursor_history: std.ArrayList(types.CursorSnapshot) = .empty,
    undo_stack: std.ArrayList(types.Edit) = .empty,
    redo_stack: std.ArrayList(types.Edit) = .empty,
    dirty: bool = false,
    // Undo grouping : 0 = no group open (each push is its own step);
    // between begin/endUndoGroup every push shares one id and undo/redo
    // rewinds the whole group at once (multi-cursor input, indent, ...).
    undo_group: u32 = 0,
    undo_group_depth: u32 = 0,
    next_group: u32 = 1,

    /// The buffer's edit_serial as of our last recorded/observed interaction.
    last_seen_serial: u64 = 0,
    pending_before_snapshot: ?types.CursorSnapshot = null,
    history_dropped: bool = false,

    pub fn init(allocator: Allocator, buffer: *Buffer) Editor {
        return .{ .allocator = allocator, .buffer = buffer, .last_seen_serial = buffer.edit_serial };
    }

    pub fn deinit(self: *Editor) void {
        for (self.undo_stack.items) |*e| e.deinit(self.allocator);
        for (self.redo_stack.items) |*e| e.deinit(self.allocator);
        for (self.cursor_history.items) |*s| types.deinitSnapshot(s, self.allocator);
        if (self.pending_before_snapshot) |*pbs| types.deinitSnapshot(pbs, self.allocator);
        self.undo_stack.deinit(self.allocator);
        self.redo_stack.deinit(self.allocator);
        self.cursor_history.deinit(self.allocator);
        self.cursors_buf.deinit(self.allocator);
    }

    // ---- unified cursor state ----

    pub fn allCursors(self: *const Editor) []const types.CursorPos {
        if (self.cursors_buf.items.len > 0) return self.cursors_buf.items;
        return &self.inline_primary;
    }

    pub fn cursorCount(self: *const Editor) usize {
        return self.allCursors().len;
    }

    pub fn isMultiCursor(self: *const Editor) bool {
        return self.allCursors().len > 1;
    }

    pub fn primary(self: *const Editor) types.CursorPos {
        const all = self.allCursors();
        return all[@min(self.primary_index, all.len - 1)];
    }

    pub fn focusCursor(self: *const Editor) types.CursorPos {
        const all = self.allCursors();
        return all[@min(self.focus_index, all.len - 1)];
    }

    pub fn setSingle(self: *Editor, pos: usize, anchor_pos: usize, desired: usize) void {
        self.inline_primary[0] = .{
            .cursor = pos,
            .anchor = anchor_pos,
            .desired_col = desired,
            .seq = self.nextSeq(),
        };
        self.cursors_buf.clearRetainingCapacity();
        self.primary_index = 0;
        self.focus_index = 0;
        self.col_sel = null;
        self.word_match_whole = null;
    }

    pub fn setSinglePos(self: *Editor, pos: usize) void {
        self.setSingle(pos, pos, 0);
    }

    pub fn setSingleSelection(self: *Editor, anchor_pos: usize, pos: usize) void {
        self.setSingle(pos, anchor_pos, 0);
    }

    pub fn setSingleKeepCol(self: *Editor, pos: usize, anchor_pos: usize) void {
        const dc = self.primary().desired_col;
        self.setSingle(pos, anchor_pos, dc);
    }

    pub fn setPrimaryAt(self: *Editor, pos: usize, anchor_pos: usize, desired: usize) void {
        self.col_sel = null;
        if (self.cursors_buf.items.len == 0) {
            self.inline_primary[0].cursor = pos;
            self.inline_primary[0].anchor = anchor_pos;
            self.inline_primary[0].desired_col = desired;
            return;
        }
        const idx = @min(self.primary_index, self.cursors_buf.items.len - 1);
        self.cursors_buf.items[idx].cursor = pos;
        self.cursors_buf.items[idx].anchor = anchor_pos;
        self.cursors_buf.items[idx].desired_col = desired;
        self.normalizeCursors();
    }

    pub fn setPrimaryDesiredCol(self: *Editor, col: usize) void {
        if (self.cursors_buf.items.len == 0) {
            self.inline_primary[0].desired_col = col;
        } else {
            const idx = @min(self.primary_index, self.cursors_buf.items.len - 1);
            self.cursors_buf.items[idx].desired_col = col;
        }
    }

    pub fn allCursorsMut(self: *Editor) []types.CursorPos {
        if (self.cursors_buf.items.len > 0) return self.cursors_buf.items;
        return self.inline_primary[0..1];
    }

    pub fn clearExtraCursors(self: *Editor) void {
        if (self.isMultiCursor()) self.pushCursorHistory();
        const p = self.primary();
        self.setSingle(p.cursor, p.anchor, p.desired_col);
        self.col_sel = null;
        self.word_match_whole = null;
    }

    pub fn nextSeq(self: *Editor) u64 {
        const s = self.next_cursor_seq;
        self.next_cursor_seq +%= 1;
        if (self.next_cursor_seq == 0) self.next_cursor_seq = 1;
        return s;
    }

    fn bumpNextSeqPast(self: *Editor, seq: u64) void {
        if (seq < std.math.maxInt(u64) - max_cursors and seq >= self.next_cursor_seq) {
            self.next_cursor_seq = seq + 1;
        }
    }

    fn ensureUniqueSeqs(self: *Editor, items: []types.CursorPos) void {
        if (items.len == 0) return;
        for (items) |cp| {
            if (cp.seq != 0) self.bumpNextSeqPast(cp.seq);
        }
        if (items.len == 1) {
            if (items[0].seq == 0) items[0].seq = self.nextSeq();
            return;
        }
        var idx_stack: [128]usize = undefined;
        var idx_heap: ?[]usize = null;
        defer if (idx_heap) |h| self.allocator.free(h);
        const idx_buf: []usize = if (items.len <= idx_stack.len) idx_stack[0..items.len] else blk: {
            idx_heap = self.allocator.alloc(usize, items.len) catch {
                for (items, 0..) |*cp, i| {
                    var unique = cp.seq != 0;
                    if (unique) {
                        for (items[0..i]) |prev| {
                            if (prev.seq == cp.seq) {
                                unique = false;
                                break;
                            }
                        }
                    }
                    if (!unique) cp.seq = self.nextSeq();
                }
                return;
            };
            break :blk idx_heap.?;
        };
        for (idx_buf, 0..) |*slot, i| slot.* = i;
        const SortCtx = struct {
            items: []const types.CursorPos,
            fn lt(ctx: @This(), a: usize, b: usize) bool {
                const sa = ctx.items[a].seq;
                const sb = ctx.items[b].seq;
                if (sa != sb) return sa < sb;
                return a < b;
            }
        };
        std.mem.sort(usize, idx_buf, SortCtx{ .items = items }, SortCtx.lt);
        var prev_orig: u64 = 0;
        for (idx_buf, 0..) |i, k| {
            const orig = items[i].seq;
            if (orig == 0 or (k > 0 and orig == prev_orig)) {
                items[i].seq = self.nextSeq();
            }
            prev_orig = orig;
        }
    }

    pub fn setCursors(self: *Editor, list: []const types.CursorPos, primary_idx: usize, focus_idx: usize) !void {
        if (list.len == 0) {
            self.setSingle(0, 0, 0);
            return;
        }
        var take_len = list.len;
        if (take_len > max_cursors) {
            self.cursor_limit_hit = true;
            take_len = max_cursors;
        }
        if (take_len == 1) {
            const only = list[0];
            self.setSingle(only.cursor, only.anchor, only.desired_col);
            if (only.seq > 0) {
                self.inline_primary[0].seq = only.seq;
                self.bumpNextSeqPast(only.seq);
            }
            return;
        }
        try self.cursors_buf.ensureTotalCapacity(self.allocator, take_len);
        self.cursors_buf.clearRetainingCapacity();
        self.cursors_buf.appendSliceAssumeCapacity(list[0..take_len]);
        self.ensureUniqueSeqs(self.cursors_buf.items);
        self.primary_index = @min(primary_idx, take_len - 1);
        self.focus_index = @min(focus_idx, take_len - 1);
        self.col_sel = null;
        self.normalizeCursors();
    }

    pub fn addCursor(self: *Editor, cp: types.CursorPos, make_focus: bool) !void {
        const cur_len = self.cursorCount();
        if (cur_len >= max_cursors) {
            self.cursor_limit_hit = true;
            return;
        }
        if (self.cursors_buf.items.len == 0) {
            try self.cursors_buf.ensureTotalCapacity(self.allocator, 2);
            if (self.inline_primary[0].seq == 0) self.inline_primary[0].seq = self.nextSeq();
            self.cursors_buf.appendAssumeCapacity(self.inline_primary[0]);
            self.primary_index = 0;
            self.focus_index = 0;
        }
        try self.cursors_buf.ensureTotalCapacity(self.allocator, self.cursors_buf.items.len + 1);
        var added = cp;
        var dup_seq = added.seq == 0;
        if (!dup_seq) {
            for (self.cursors_buf.items) |existing| {
                if (existing.seq == added.seq) {
                    dup_seq = true;
                    break;
                }
            }
        }
        if (dup_seq) added.seq = self.nextSeq();
        self.bumpNextSeqPast(added.seq);
        self.cursors_buf.appendAssumeCapacity(added);
        if (make_focus) self.focus_index = self.cursors_buf.items.len - 1;
        self.col_sel = null;
        self.normalizeCursors();
    }

    pub fn normalizeCursors(self: *Editor) void {
        if (self.cursors_buf.items.len == 0) {
            self.primary_index = 0;
            self.focus_index = 0;
            return;
        }
        if (self.cursors_buf.items.len == 1) {
            self.inline_primary[0] = self.cursors_buf.items[0];
            self.cursors_buf.clearRetainingCapacity();
            self.primary_index = 0;
            self.focus_index = 0;
            return;
        }
        self.ensureUniqueSeqs(self.cursors_buf.items);
        const items = self.cursors_buf.items;
        const p_idx = @min(self.primary_index, items.len - 1);
        const f_idx = @min(self.focus_index, items.len - 1);
        const prim_seq = items[p_idx].seq;
        const foc_seq = items[f_idx].seq;

        std.mem.sort(types.CursorPos, items, {}, struct {
            fn lt(_: void, a: types.CursorPos, b: types.CursorPos) bool {
                const as = a.start();
                const bs = b.start();
                if (as != bs) return as < bs;
                const ae = a.end();
                const be = b.end();
                if (ae != be) return ae < be;
                return a.seq < b.seq;
            }
        }.lt);

        var w: usize = 0;
        var w_has_prim = (items[0].seq == prim_seq);
        var w_has_foc = (items[0].seq == foc_seq);
        var new_prim: usize = 0;
        var new_foc: usize = 0;

        for (items[1..]) |item| {
            const a = items[w];
            const overlaps = item.start() < a.end() or
                (item.start() == a.end() and (a.isEmpty() or item.isEmpty()));
            if (overlaps) {
                const m_start = a.start();
                const m_end = @max(a.end(), item.end());
                const item_is_prim = (item.seq == prim_seq);
                const item_is_foc = (item.seq == foc_seq);
                const winner = if (w_has_prim) a else if (item_is_prim) item else if (item.seq >= a.seq) item else a;
                const rev = winner.isReversed();
                items[w] = .{
                    .cursor = if (rev) m_start else m_end,
                    .anchor = if (rev) m_end else m_start,
                    .desired_col = winner.desired_col,
                    .seq = if (w_has_prim) a.seq else if (item_is_prim) item.seq else @max(a.seq, item.seq),
                };
                w_has_prim = w_has_prim or item_is_prim;
                w_has_foc = w_has_foc or item_is_foc;
            } else {
                if (w_has_prim) new_prim = w;
                if (w_has_foc) new_foc = w;
                w += 1;
                items[w] = item;
                w_has_prim = (item.seq == prim_seq);
                w_has_foc = (item.seq == foc_seq);
            }
        }
        if (w_has_prim) new_prim = w;
        if (w_has_foc) new_foc = w;

        const new_len = w + 1;
        if (new_len == 1) {
            self.inline_primary[0] = items[0];
            self.cursors_buf.clearRetainingCapacity();
            self.primary_index = 0;
            self.focus_index = 0;
        } else {
            self.cursors_buf.items.len = new_len;
            self.primary_index = @min(new_prim, new_len - 1);
            self.focus_index = @min(new_foc, new_len - 1);
        }
    }

    pub fn captureSnapshot(self: *const Editor, alloc: Allocator) !types.CursorSnapshot {
        const all = self.allCursors();
        if (all.len <= 1) {
            return .{
                .primary_index = 0,
                .focus_index = 0,
                .one = all[0],
                .many = &.{},
            };
        }
        const dup = try alloc.dupe(types.CursorPos, all);
        return .{
            .primary_index = @min(self.primary_index, dup.len - 1),
            .focus_index = @min(self.focus_index, dup.len - 1),
            .one = .{},
            .many = dup,
        };
    }

    pub fn applySnapshot(self: *Editor, snap: *const types.CursorSnapshot, buf: *const Buffer) !void {
        if (snap.many.len == 0) {
            self.setSingle(
                types.clampPosToBuffer(buf, snap.one.cursor),
                types.clampPosToBuffer(buf, snap.one.anchor),
                snap.one.desired_col,
            );
            return;
        }
        try self.cursors_buf.ensureTotalCapacity(self.allocator, snap.many.len);
        self.cursors_buf.clearRetainingCapacity();
        for (snap.many) |cp| {
            var clamped = cp;
            clamped.cursor = types.clampPosToBuffer(buf, cp.cursor);
            clamped.anchor = types.clampPosToBuffer(buf, cp.anchor);
            self.cursors_buf.appendAssumeCapacity(clamped);
        }
        self.ensureUniqueSeqs(self.cursors_buf.items);
        self.primary_index = @min(snap.primary_index, self.cursors_buf.items.len - 1);
        self.focus_index = @min(snap.focus_index, self.cursors_buf.items.len - 1);
        self.normalizeCursors();
    }

    // ---- selection ----

    pub fn hasSelection(self: *const Editor) bool {
        return !self.primary().isEmpty();
    }

    pub fn hasAnySelection(self: *const Editor) bool {
        for (self.allCursors()) |c| {
            if (!c.isEmpty()) return true;
        }
        return false;
    }

    pub fn selection(self: *const Editor) struct { start: usize, end: usize } {
        const p = self.primary();
        return .{ .start = p.start(), .end = p.end() };
    }

    fn clearSelection(self: *Editor) void {
        const p = self.primary();
        self.setPrimaryAt(p.cursor, p.cursor, p.desired_col);
    }

    // ---- focus command primitives (actions.jai equivalents) ----

    /// toggle_expand: collapse the selection to its end (focus re-expands on
    /// repeat; we implement the collapse half which is the common need).
    pub fn collapseSelection(self: *Editor) void {
        const p = self.primary();
        self.setPrimaryAt(p.cursor, p.cursor, p.desired_col);
    }
};

/// Whole-buffer snapshot for tests (exact copy).
fn bufferText(alloc: std.mem.Allocator, buf: *const Buffer) ![]u8 {
    const out = try alloc.alloc(u8, buf.len);
    _ = buf.copyRange(0, buf.len, out);
    return out;
}

// ---- regression tests for the adversarial-review fixes ----

const testing = std.testing;

test "H2: moveLines with a >16KB line block loses no bytes" {
    var buf = try Buffer.init(testing.allocator, "");
    defer buf.deinit();
    // line 0 small, line 1 huge (>16KB), line 2 small
    const big = try testing.allocator.alloc(u8, 20000);
    defer testing.allocator.free(big);
    @memset(big, 'x');
    try buf.insert(0, "aaa\n");
    try buf.insert(4, big);
    try buf.insert(4 + big.len, "\nzzz\n");
    var ed = Editor.init(testing.allocator, &buf);
    defer ed.deinit();

    ed.setSinglePos(4 + big.len / 2); // inside the big line
    try ed.moveLines(&buf, true); // move big line above "aaa"

    // the buffer content must be a permutation of the original bytes
    try testing.expectEqual(@as(usize, 4 + big.len + 5), buf.len);
    var counts: [256]usize = @splat(0);
    var line_buf: [40000]u8 = undefined;
    const all = buf.copyRange(0, buf.len, &line_buf);
    for (all) |ch| counts[ch] += 1;
    try testing.expectEqual(@as(usize, 3), counts['a']);
    try testing.expectEqual(@as(usize, 3), counts['z']);
    try testing.expectEqual(@as(usize, 20000), counts['x']);
}

test "M1: indentLines is one undo step" {
    var buf = try Buffer.init(testing.allocator, "a\nb\nc\n");
    defer buf.deinit();
    var ed = Editor.init(testing.allocator, &buf);
    defer ed.deinit();

    ed.setSingleSelection(0, buf.len); // select all three lines
    try ed.indentLines(&buf);
    {
        const snap = try bufferText(testing.allocator, &buf);
        defer testing.allocator.free(snap);
        try testing.expectEqualStrings("    a\n    b\n    c\n", snap);
    }
    try ed.undo();
    {
        const snap = try bufferText(testing.allocator, &buf);
        defer testing.allocator.free(snap);
        try testing.expectEqualStrings("a\nb\nc\n", snap);
    }
}

test "H1: undo after multi-cursor input does not corrupt" {
    var buf = try Buffer.init(testing.allocator, "one\ntwo\n");
    defer buf.deinit();
    var ed = Editor.init(testing.allocator, &buf);
    defer ed.deinit();

    // two cursors: end of line 1 and end of line 2
    ed.setSinglePos(3);
    try ed.addCursor(.{ .cursor = 7, .anchor = 7 }, true);
    try ed.insertText("X");
    try ed.insertText("Y");
    try testing.expectEqual(@as(usize, 2), ed.cursorCount());
    try ed.undo();
    try ed.undo();
    // single further input must land cleanly (no stale-offset insert)
    ed.clearExtraCursors();
    ed.setSinglePos(0);
    try ed.insertText("Z");
    const got = try bufferText(testing.allocator, &buf);
    defer testing.allocator.free(got);
    try testing.expectEqualStrings("Zone\ntwo\n", got);
}

test "typing with overlapping multi-cursor selections collapses overlap on addCursor" {
    // Unified VS Code normalization: adding a caret INSIDE an existing selection
    // merges [0, 10) + [5, 5] into [0, 10) immediately instead of inserting twice.
    var buf = try Buffer.init(testing.allocator, "0123456789REST");
    defer buf.deinit();
    var ed = Editor.init(testing.allocator, &buf);
    defer ed.deinit();

    ed.setSingleSelection(0, 10);
    try ed.addCursor(.{ .cursor = 5, .anchor = 5 }, true);
    try testing.expectEqual(@as(usize, 1), ed.cursorCount());
    try ed.insertText("X");

    const got = try bufferText(testing.allocator, &buf);
    defer testing.allocator.free(got);
    try testing.expectEqualStrings("XREST", got);
}

test "selectWordAt: focus select_word parity (CJK, punctuation, whitespace, newline)" {
    // focus editors.jai select_word + utils.jai get_char_type: a word is ANY
    // non-separator codepoint (CJK included), '.' and digits share the number
    // bit, whitespace and separator runs select too, and a newline selects
    // nothing. The ASCII-only scan this replaced never selected a Chinese word
    // (user report: 双击选中单词失效了).
    const alloc = testing.allocator;
    //          0         1         2
    //          0123456789012345678901234567
    const s = "中文单词 alpha, ===  3.14\nnext";
    var buf = try Buffer.init(alloc, s);
    defer buf.deinit();

    const sel = struct {
        fn f(b: *const Buffer, pos: usize) struct { start: usize, end: usize } {
            const r = selectWordAt(b, pos).?; // asserts a selection exists
            return .{ .start = r.start, .end = r.end };
        }
    }.f;

    // CJK run (中=0..3, 词 ends at 12), stops at the space
    try testing.expectEqual(@as(usize, 0), sel(&buf, 3).start);
    try testing.expectEqual(@as(usize, 12), sel(&buf, 3).end);
    // latin word
    try testing.expectEqual(@as(usize, 13), sel(&buf, 15).start);
    try testing.expectEqual(@as(usize, 18), sel(&buf, 15).end);
    // separator just past a word: focus favors the word to the left - the ','
    // run itself is only reachable when no word precedes it
    try testing.expectEqual(@as(usize, 13), sel(&buf, 18).start);
    try testing.expectEqual(@as(usize, 18), sel(&buf, 18).end);
    // separator run: "==="
    try testing.expectEqual(@as(usize, 20), sel(&buf, 21).start);
    try testing.expectEqual(@as(usize, 23), sel(&buf, 21).end);
    // whitespace run: the two spaces (23, 24)
    try testing.expectEqual(@as(usize, 23), sel(&buf, 23).start);
    try testing.expectEqual(@as(usize, 25), sel(&buf, 23).end);
    // digits and '.' share the number bit: "3.14" selects from either
    try testing.expectEqual(@as(usize, 25), sel(&buf, 26).start);
    try testing.expectEqual(@as(usize, 29), sel(&buf, 26).end);
    try testing.expectEqual(@as(usize, 25), sel(&buf, 25).start);
    try testing.expectEqual(@as(usize, 29), sel(&buf, 25).end);
    // clicking the newline after "3.14" still favors the left word (focus's
    // order: favor-left runs BEFORE the newline early-return)
    try testing.expectEqual(@as(usize, 25), sel(&buf, 29).start);
    try testing.expectEqual(@as(usize, 29), sel(&buf, 29).end);
    // past EOF the left word still wins (favor-left runs before the null-char
    // return, same as focus); only an empty buffer selects nothing
    try testing.expectEqual(@as(usize, 30), sel(&buf, s.len).start);
    try testing.expectEqual(@as(usize, 34), sel(&buf, s.len).end);
    var empty = try Buffer.init(alloc, "");
    defer empty.deinit();
    try testing.expect(selectWordAt(&empty, 0) == null);
}

test "selectWordAt: click just past a word favors the word to the left" {
    const alloc = testing.allocator;
    var buf = try Buffer.init(alloc, "中文!");
    defer buf.deinit();
    // click ON '!' (pos 6): '!' is not a word char, 词 to the left is -> the
    // CJK run is selected, not the '!' run.
    const r = selectWordAt(&buf, 6).?;
    try testing.expectEqual(@as(usize, 0), r.start);
    try testing.expectEqual(@as(usize, 6), r.end);
}

test "selectWordAt: runs stop at line boundaries" {
    const alloc = testing.allocator;
    var buf = try Buffer.init(alloc, "word\nword");
    defer buf.deinit();
    const r = selectWordAt(&buf, 1).?;
    try testing.expectEqual(@as(usize, 0), r.start);
    try testing.expectEqual(@as(usize, 4), r.end);
    // trailing newline: the last line's word never swallows the next line's
    var buf2 = try Buffer.init(alloc, "中文\n中文");
    defer buf2.deinit();
    const r2 = selectWordAt(&buf2, 3).?;
    try testing.expectEqual(@as(usize, 0), r2.start);
    try testing.expectEqual(@as(usize, 6), r2.end);
    // a newline NOT preceded by a word selects nothing (favor-left declines,
    // then the newline early-return fires)
    var buf3 = try Buffer.init(alloc, "  \nrest");
    defer buf3.deinit();
    try testing.expect(selectWordAt(&buf3, 2) == null);
}

test "selectWordOrAddCursor selects a CJK word (Ctrl+D on 中文)" {
    const alloc = testing.allocator;
    var buf = try Buffer.init(alloc, "中文单词 rest");
    defer buf.deinit();
    var ed = Editor.init(alloc, &buf);
    defer ed.deinit();
    ed.setSinglePos(3); // inside 中/文 run
    try ed.selectWordOrAddCursor(&buf);
    try testing.expectEqual(@as(usize, 0), ed.primary().anchor);
    try testing.expectEqual(@as(usize, 12), ed.primary().cursor);
    // a second Ctrl+D with the selection alive adds the next occurrence
    // (single-cursor case stays an occurrence-add, unchanged by this fix)
}

test "unified cursor normalize preserves adjacent non-empty ranges and merges overlap/empty" {
    const alloc = testing.allocator;
    var buf = try Buffer.init(alloc, "0123456789abcdef");
    defer buf.deinit();
    var ed = Editor.init(alloc, &buf);
    defer ed.deinit();

    // Adjacent non-empty ranges [0, 2) and [2, 4) MUST NOT merge.
    const adjacent = [_]CursorPos{
        .{ .cursor = 2, .anchor = 0, .seq = 1 },
        .{ .cursor = 4, .anchor = 2, .seq = 2 },
    };
    try ed.setCursors(&adjacent, 0, 1);
    try testing.expectEqual(@as(usize, 2), ed.cursorCount());
    try testing.expectEqual(@as(usize, 0), ed.allCursors()[0].start());
    try testing.expectEqual(@as(usize, 2), ed.allCursors()[0].end());
    try testing.expectEqual(@as(usize, 2), ed.allCursors()[1].start());
    try testing.expectEqual(@as(usize, 4), ed.allCursors()[1].end());

    // Overlapping [0, 3) and [2, 5) merge into [0, 5) preserving primary direction (reversed).
    const overlapping = [_]CursorPos{
        .{ .cursor = 0, .anchor = 3, .seq = 1 }, // primary reversed
        .{ .cursor = 5, .anchor = 2, .seq = 2 },
    };
    try ed.setCursors(&overlapping, 0, 1);
    try testing.expectEqual(@as(usize, 1), ed.cursorCount());
    try testing.expect(!ed.isMultiCursor());
    try testing.expectEqual(@as(usize, 5), ed.primary().anchor);
    try testing.expectEqual(@as(usize, 0), ed.primary().cursor);

    // Non-empty [0, 2) touching empty [2, 2] merges into [0, 2).
    const touch_empty = [_]CursorPos{
        .{ .cursor = 2, .anchor = 0, .seq = 1 },
        .{ .cursor = 2, .anchor = 2, .seq = 2 },
    };
    try ed.setCursors(&touch_empty, 1, 1);
    try testing.expectEqual(@as(usize, 1), ed.cursorCount());
    try testing.expectEqual(@as(usize, 0), ed.primary().start());
    try testing.expectEqual(@as(usize, 2), ed.primary().end());

    // Duplicate empty [6, 6] + [6, 6] collapses to 1 cursor in inline storage.
    const dup_empty = [_]CursorPos{
        .{ .cursor = 6, .anchor = 6, .seq = 1 },
        .{ .cursor = 6, .anchor = 6, .seq = 2 },
    };
    try ed.setCursors(&dup_empty, 0, 0);
    try testing.expectEqual(@as(usize, 1), ed.cursorCount());
    try testing.expectEqual(@as(usize, 6), ed.primary().cursor);
}

test "unified cursor scale exceeds 64 limit up to dynamic storage" {
    const alloc = testing.allocator;
    var text: [1000]u8 = undefined;
    @memset(&text, 'a');
    var buf = try Buffer.init(alloc, &text);
    defer buf.deinit();
    var ed = Editor.init(alloc, &buf);
    defer ed.deinit();

    ed.setSinglePos(0);
    var i: usize = 1;
    while (i < 200) : (i += 1) {
        try ed.addCursor(.{ .cursor = i * 2, .anchor = i * 2 }, true);
    }
    try testing.expectEqual(@as(usize, 200), ed.cursorCount());
    try testing.expect(ed.isMultiCursor());
    try testing.expect(!ed.cursor_limit_hit);
    try testing.expectEqual(@as(usize, 398), ed.focusCursor().cursor);
    try testing.expectEqual(@as(usize, 0), ed.primary().cursor);
}

test "sequence dedup handles maxInt(u64), duplicates, zeros, and 10k scale without overflow or quadratic blowup" {
    const alloc = testing.allocator;
    var text: [25000]u8 = undefined;
    @memset(&text, 'a');
    var buf = try Buffer.init(alloc, &text);
    defer buf.deinit();
    var ed = Editor.init(alloc, &buf);
    defer ed.deinit();

    // 1. maxInt(u64), duplicate seqs, and 0s must not overflow-panic and must yield strictly unique non-zero seqs
    const max_u64 = std.math.maxInt(u64);
    const tricky = [_]CursorPos{
        .{ .cursor = 0, .anchor = 0, .seq = max_u64 },
        .{ .cursor = 2, .anchor = 2, .seq = max_u64 },
        .{ .cursor = 4, .anchor = 4, .seq = 5 },
        .{ .cursor = 6, .anchor = 6, .seq = 5 },
        .{ .cursor = 8, .anchor = 8, .seq = 0 },
    };
    try ed.setCursors(&tricky, 0, 0);
    try ed.addCursor(.{ .cursor = 10, .anchor = 10, .seq = max_u64 }, true);
    const got = ed.allCursors();
    try testing.expectEqual(@as(usize, 6), got.len);
    for (got, 0..) |c, i| {
        try testing.expect(c.seq != 0);
        for (got[0..i]) |prev| try testing.expect(prev.seq != c.seq);
    }

    // 2. Single-cursor setCursors with maxInt(u64) must not overflow
    const single_max = [_]CursorPos{.{ .cursor = 1, .anchor = 1, .seq = max_u64 }};
    try ed.setCursors(&single_max, 0, 0);
    _ = ed.nextSeq();

    // 3. 10,000 cursors through setCursors + ensureUniqueSeqs stays fast and unique
    const many = try alloc.alloc(CursorPos, max_cursors);
    defer alloc.free(many);
    for (0..max_cursors) |k| {
        many[k] = .{ .cursor = k * 2, .anchor = k * 2, .seq = if (k % 2 == 0) 0 else k + 10 };
    }
    try ed.setCursors(many, 0, max_cursors - 1);
    try testing.expectEqual(max_cursors, ed.cursorCount());
}

test "clearLedgersOnly preserves multi-cursors and programmatic cursor APIs clear col_sel" {
    const alloc = testing.allocator;
    var buf = try Buffer.init(alloc, "alpha\nbeta\ngamma");
    defer buf.deinit();
    var ed = Editor.init(alloc, &buf);
    defer ed.deinit();

    const cs = [_]CursorPos{
        .{ .cursor = 0, .anchor = 0, .seq = 1 },
        .{ .cursor = 6, .anchor = 6, .seq = 2 },
    };
    try ed.setCursors(&cs, 0, 1);
    try ed.insertText("!");
    try testing.expect(ed.undo_stack.items.len > 0);
    ed.pushCursorHistory();
    try testing.expect(ed.cursor_history.items.len > 0);

    // clearLedgersOnly drops ledgers/history while keeping all cursors intact.
    ed.clearLedgersOnly();
    try testing.expectEqual(@as(usize, 0), ed.undo_stack.items.len);
    try testing.expectEqual(@as(usize, 0), ed.redo_stack.items.len);
    try testing.expectEqual(@as(usize, 0), ed.cursor_history.items.len);
    try testing.expectEqual(@as(usize, 2), ed.cursorCount());

    // setPrimaryAt, setCursors (multi), and addCursor all clear stale col_sel.
    const dummy_box = ColumnBoxState{ .anchor_line = 0, .anchor_px = 10, .active_line = 1, .active_px = 20 };
    ed.col_sel = dummy_box;
    ed.setPrimaryAt(2, 2, 2);
    try testing.expect(ed.col_sel == null);

    ed.col_sel = dummy_box;
    try ed.setCursors(&cs, 0, 1);
    try testing.expect(ed.col_sel == null);

    ed.col_sel = dummy_box;
    try ed.addCursor(.{ .cursor = 12, .anchor = 12 }, true);
    try testing.expect(ed.col_sel == null);

    // Single-cursor path of setPrimaryAt also clears col_sel.
    ed.setSinglePos(1);
    ed.col_sel = dummy_box;
    ed.setPrimaryAt(3, 3, 3);
    try testing.expect(ed.col_sel == null);
}

fn expectText(want: []const u8, b: *const Buffer) !void {
    var tmp: [128]u8 = undefined;
    const got = b.copyRange(0, @min(b.len, tmp.len), &tmp);
    try std.testing.expectEqualStrings(want, got);
}

// ---- tests migrated from editor/undo.zig (keeps src/editor/ a strict DAG) ----

test "delete then undo restores text (r5 P0 repro)" {
    const alloc = std.testing.allocator;
    var buf = try Buffer.init(alloc, "hello");
    defer buf.deinit();
    var e = Editor.init(alloc, &buf);
    defer e.deinit();
    e.setSinglePos(5);
    try e.insertText(" world");
    try expectText("hello world", &buf);
    try e.deleteRangeRecorded(5, 11);
    try expectText("hello", &buf);
    try e.undo();
    try expectText("hello world", &buf);
    try e.undo();
    try expectText("hello", &buf);
}

test "interleaved sibling edit does not replay stale offsets (r5 P1-2)" {
    const alloc = std.testing.allocator;
    var buf = try Buffer.init(alloc, "abcd");
    defer buf.deinit();
    var a = Editor.init(alloc, &buf);
    defer a.deinit();
    var b = Editor.init(alloc, &buf);
    defer b.deinit();
    a.setSinglePos(4);
    try a.insertText("X");
    b.setSinglePos(0);
    try b.insertText("Y");
    a.setSinglePos(6);
    try a.insertText("Z");
    try a.undo();
    try expectText("YabcdX", &buf);
    try a.undo();
    try expectText("YabcdX", &buf);
}

test "redo guard drops ledger on drift (r5 P2-10)" {
    const alloc = std.testing.allocator;
    var buf = try Buffer.init(alloc, "one");
    defer buf.deinit();
    var a = Editor.init(alloc, &buf);
    defer a.deinit();
    var b = Editor.init(alloc, &buf);
    defer b.deinit();
    a.setSinglePos(3);
    try a.insertText("!");
    try a.undo();
    try expectText("one", &buf);
    try std.testing.expect(a.redo_stack.items.len > 0);
    b.setSinglePos(0);
    try b.insertText(">>");
    try a.redo();
    try expectText(">>one", &buf);
    try std.testing.expectEqual(@as(usize, 0), a.redo_stack.items.len);
}

test "4097th standalone keystroke keeps a rolling window (r5 P1-3)" {
    const alloc = std.testing.allocator;
    var buf = try Buffer.init(alloc, "");
    defer buf.deinit();
    var e = Editor.init(alloc, &buf);
    defer e.deinit();
    var i: usize = 0;
    const cap = Editor.max_undo_entries;
    while (i < cap + 1) : (i += 1) {
        try e.pushUndo(.{ .kind = .insert, .pos = 0, .text = try alloc.dupe(u8, "k") });
    }
    try std.testing.expectEqual(cap, e.undo_stack.items.len);
    e.setSinglePos(1);
    try e.undo();
    try std.testing.expectEqual(cap - 1, e.undo_stack.items.len);
}

test "closed huge group then keystroke: evicted as a WHOLE group, never cut mid-group (r6 P2-5)" {
    const alloc = std.testing.allocator;
    var buf = try Buffer.init(alloc, "");
    defer buf.deinit();
    var e = Editor.init(alloc, &buf);
    defer e.deinit();
    const cap = Editor.max_undo_entries;
    e.beginUndoGroup();
    var i: usize = 0;
    while (i < cap + 500) : (i += 1) {
        try e.pushUndo(.{ .kind = .insert, .pos = 0, .text = try alloc.dupe(u8, "g") });
    }
    e.endUndoGroup();
    try e.pushUndo(.{ .kind = .insert, .pos = 0, .text = try alloc.dupe(u8, "s") });
    try std.testing.expectEqual(@as(usize, 1), e.undo_stack.items.len);
    e.setSinglePos(1);
    try e.undo();
    try std.testing.expectEqual(@as(usize, 0), e.undo_stack.items.len);
}

test "redo after undo of a mid-line insert restores it (r6 P0-1)" {
    const alloc = std.testing.allocator;
    var buf = try Buffer.init(alloc, "hello");
    defer buf.deinit();
    var e = Editor.init(alloc, &buf);
    defer e.deinit();
    e.setSinglePos(2);
    try e.insertText("X");
    try e.undo();
    try e.redo();
    try expectText("heXllo", &buf);
}

test "redo after undo of a delete re-deletes, not duplicates (r6 P0-1)" {
    const alloc = std.testing.allocator;
    var buf = try Buffer.init(alloc, "hello");
    defer buf.deinit();
    var e = Editor.init(alloc, &buf);
    defer e.deinit();
    try e.deleteRangeRecorded(2, 3);
    try e.undo();
    try e.redo();
    try expectText("helo", &buf);
}

test "drift burn keeps OUR open group whole (r6 P2-6)" {
    const alloc = std.testing.allocator;
    var buf = try Buffer.init(alloc, "a\nb\n");
    defer buf.deinit();
    var a = Editor.init(alloc, &buf);
    defer a.deinit();
    var b = Editor.init(alloc, &buf);
    defer b.deinit();
    b.setSinglePos(0);
    try b.insertText(">");
    a.setSingleSelection(0, buf.len);
    try a.indentLines(&buf);
    try expectText("    >a\n    b\n", &buf);
    try a.undo();
    try expectText(">a\nb\n", &buf);
}

test "empty ledger does not raise history_dropped on drift (r6 P3)" {
    const alloc = std.testing.allocator;
    var buf = try Buffer.init(alloc, "x");
    defer buf.deinit();
    var a = Editor.init(alloc, &buf);
    defer a.deinit();
    var b = Editor.init(alloc, &buf);
    defer b.deinit();
    b.setSinglePos(1);
    try b.insertText("y");
    a.undo() catch {};
    try std.testing.expect(!a.history_dropped);
}

test "undo+redo of a >cap group transfers it whole, both sides (r6 P2-8 self-review)" {
    const alloc = std.testing.allocator;
    var buf = try Buffer.init(alloc, "");
    defer buf.deinit();
    var e = Editor.init(alloc, &buf);
    defer e.deinit();
    const cap = Editor.max_undo_entries;
    e.beginUndoGroup();
    var i: usize = 0;
    while (i < cap + 500) : (i += 1) {
        try e.pushUndo(.{ .kind = .insert, .pos = 0, .text = try alloc.dupe(u8, "g") });
    }
    e.endUndoGroup();
    try e.undo();
    try std.testing.expectEqual(@as(usize, 0), e.undo_stack.items.len);
    try std.testing.expectEqual(cap + 500, e.redo_stack.items.len);
    try e.redo();
    try std.testing.expectEqual(cap + 500, e.undo_stack.items.len);
    try std.testing.expectEqual(@as(usize, 0), e.redo_stack.items.len);
}

test "multi-cursor grouped edit undo/redo restores all cursors and selections" {
    const alloc = std.testing.allocator;
    var buf = try Buffer.init(alloc, "foo bar baz");
    defer buf.deinit();
    var e = Editor.init(alloc, &buf);
    defer e.deinit();

    const pre = [_]CursorPos{
        .{ .cursor = 0, .anchor = 3, .desired_col = 0, .seq = 1 },
        .{ .cursor = 7, .anchor = 4, .desired_col = 7, .seq = 2 },
        .{ .cursor = 11, .anchor = 8, .desired_col = 11, .seq = 3 },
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
    var buf = try Buffer.init(alloc, "one two three");
    defer buf.deinit();
    var e = Editor.init(alloc, &buf);
    defer e.deinit();

    e.setSinglePos(2);
    e.pushCursorHistory();
    e.pushCursorHistory();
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
    {
        var failing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = 10_000 });
        const fa = failing.allocator();
        var buf = try Buffer.init(fa, "hello world");
        defer buf.deinit();
        var e = Editor.init(fa, &buf);
        defer e.deinit();

        try e.redo_stack.ensureTotalCapacity(fa, 4);
        try buf.notifications.ensureTotalCapacity(fa, 8);
        e.beginUndoGroup();
        try e.insertAt(0, ">>> ");
        try e.deleteRangeRecorded(4, 9);
        e.endUndoGroup();
        try expectText(">>>  world", &buf);

        failing.fail_index = failing.alloc_index;
        try e.undo();
        try expectText("hello world", &buf);
        try e.redo();
        try expectText(">>>  world", &buf);
    }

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

        failing.fail_index = failing.alloc_index;
        try std.testing.expectError(error.OutOfMemory, e.undo());
        try std.testing.expectEqual(@as(usize, 2), e.undo_stack.items.len);
        try std.testing.expectEqual(@as(usize, 0), e.redo_stack.items.len);
        try expectText("XabcdY", &buf);

        failing.fail_index = 10_000;
        try e.undo();
        try expectText("abcd", &buf);
    }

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
        failing.fail_index = failing.alloc_index;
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

    try e.redo_stack.ensureTotalCapacity(fa, 4);
    e.beginUndoGroup();
    try e.deleteRangeRecorded(0, 2);
    try e.insertAt(0, "XY");
    e.endUndoGroup();
    try expectText("XYcdef", &buf);
    try std.testing.expectEqual(@as(usize, 2), e.undo_stack.items.len);

    buf.notifications.deinit(fa);
    buf.notifications = .empty;
    failing.fail_index = failing.alloc_index;
    try std.testing.expectError(error.OutOfMemory, e.undo());
    try std.testing.expectEqual(@as(usize, 2), e.undo_stack.items.len);
    try std.testing.expectEqual(@as(usize, 0), e.redo_stack.items.len);
    try expectText("XYcdef", &buf);

    failing.fail_index = 10_000;
    try e.undo();
    try expectText("abcdef", &buf);
    try std.testing.expectEqual(@as(usize, 0), e.undo_stack.items.len);
    try std.testing.expectEqual(@as(usize, 2), e.redo_stack.items.len);

    buf.notifications.deinit(fa);
    buf.notifications = .empty;
    failing.fail_index = failing.alloc_index;
    try std.testing.expectError(error.OutOfMemory, e.redo());
    try std.testing.expectEqual(@as(usize, 0), e.undo_stack.items.len);
    try std.testing.expectEqual(@as(usize, 2), e.redo_stack.items.len);
    try expectText("abcdef", &buf);

    failing.fail_index = 10_000;
    try e.redo();
    try expectText("XYcdef", &buf);
    try std.testing.expectEqual(@as(usize, 2), e.undo_stack.items.len);
    try std.testing.expectEqual(@as(usize, 0), e.redo_stack.items.len);
}

// ---- tests migrated from editor/multicursor.zig ----

test "applyEditAcrossCursors preserves multi-cursors on pre-reserve and mid-loop OOM" {
    const alloc = std.testing.allocator;
    const orig_cs = [_]CursorPos{
        .{ .cursor = 3, .anchor = 0, .seq = 1 },
        .{ .cursor = 7, .anchor = 4, .seq = 2 },
        .{ .cursor = 11, .anchor = 8, .seq = 3 },
    };

    {
        var failing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = 10_000 });
        const fa = failing.allocator();
        var buf = try Buffer.init(fa, "aaa bbb ccc");
        defer buf.deinit();
        var e = Editor.init(fa, &buf);
        defer e.deinit();
        try e.setCursors(&orig_cs, 0, 2);
        try e.reserveUndo(orig_cs.len * 2);

        buf.notifications.deinit(fa);
        buf.notifications = .empty;
        failing.fail_index = failing.alloc_index;
        try std.testing.expectError(error.OutOfMemory, e.insertTextMulti("XX"));
        failing.fail_index = 10_000;

        var out: [32]u8 = undefined;
        try std.testing.expectEqualStrings("aaa bbb ccc", buf.copyRange(0, buf.len, &out));
        try std.testing.expectEqual(@as(usize, 3), e.cursorCount());
        try std.testing.expectEqual(@as(u32, 0), e.undo_group);
        try std.testing.expectEqual(@as(usize, 3), e.allCursors()[0].cursor);
        try std.testing.expectEqual(@as(usize, 7), e.allCursors()[1].cursor);
        try std.testing.expectEqual(@as(usize, 11), e.allCursors()[2].cursor);
    }

    {
        var failing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = 10_000 });
        const fa = failing.allocator();
        var buf = try Buffer.init(fa, "aaa bbb ccc");
        defer buf.deinit();
        var e = Editor.init(fa, &buf);
        defer e.deinit();
        try e.setCursors(&orig_cs, 0, 2);
        try e.reserveUndo(orig_cs.len * 2);
        try buf.notifications.ensureUnusedCapacity(fa, orig_cs.len * 2);

        const big = try alloc.alloc(u8, buf.gap_len + 16);
        defer alloc.free(big);
        @memset(big, 'Z');

        failing.fail_index = failing.alloc_index;
        try std.testing.expectError(error.OutOfMemory, e.insertTextMulti(big));
        failing.fail_index = 10_000;

        var out: [32]u8 = undefined;
        try std.testing.expectEqualStrings("aaa bbb ccc", buf.copyRange(0, buf.len, &out));
        try std.testing.expectEqual(@as(usize, 3), e.cursorCount());
        try std.testing.expectEqual(@as(u32, 0), e.undo_group);
    }

    var fail_off: usize = 0;
    while (fail_off < 16) : (fail_off += 1) {
        var failing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = 10_000 });
        const fa = failing.allocator();
        var buf = try Buffer.init(fa, "aaa bbb ccc");
        defer buf.deinit();
        var e = Editor.init(fa, &buf);
        defer e.deinit();
        try e.setCursors(&orig_cs, 0, 2);

        failing.fail_index = failing.alloc_index + fail_off;
        if (e.insertTextMulti("XX")) |_| {
            failing.fail_index = 10_000;
            var out: [32]u8 = undefined;
            try std.testing.expectEqualStrings("XX XX XX", buf.copyRange(0, buf.len, &out));
            try std.testing.expectEqual(@as(usize, 3), e.cursorCount());
            try std.testing.expectEqual(@as(u32, 0), e.undo_group);
            break;
        } else |err| {
            failing.fail_index = 10_000;
            try std.testing.expectEqual(error.OutOfMemory, err);
            try std.testing.expectEqual(@as(usize, 3), e.cursorCount());
            try std.testing.expectEqual(@as(u32, 0), e.undo_group);
        }
    }
    try std.testing.expect(fail_off < 16);
}

// ---- tests migrated from editor/linops.zig ----

test "copyRangeInto and copyRangeBig free previous heap buffer across multi-cursor loop" {
    const alloc = std.testing.allocator;
    const SmallBuf = @import("small_buf.zig").SmallBuf;
    const big1 = try alloc.alloc(u8, 17_000);
    defer alloc.free(big1);
    @memset(big1, 'a');
    const big2 = try alloc.alloc(u8, 18_000);
    defer alloc.free(big2);
    @memset(big2, 'b');

    const initial = try std.fmt.allocPrint(alloc, "{s} {s}", .{ big1, big2 });
    defer alloc.free(initial);
    var buf = try Buffer.init(alloc, initial);
    defer buf.deinit();
    var editor = Editor.init(alloc, &buf);
    defer editor.deinit();

    {
        var sb: SmallBuf(u8, 16384) = .{};
        defer sb.deinit();
        const s1 = try linops_ops.copyRangeInto(&editor, &buf, 0, big1.len, &sb);
        try std.testing.expectEqual(big1.len, s1.len);
        const s2 = try linops_ops.copyRangeInto(&editor, &buf, big1.len + 1, initial.len, &sb);
        try std.testing.expectEqual(big2.len, s2.len);
    }

    {
        var stack: [16384]u8 = undefined;
        var heap: ?[]u8 = null;
        defer if (heap) |h| editor.allocator.free(h);
        const s1 = editor.copyRangeBig(&buf, 0, big1.len, &stack, &heap);
        try std.testing.expectEqual(big1.len, s1.len);
        const s2 = editor.copyRangeBig(&buf, big1.len + 1, initial.len, &stack, &heap);
        try std.testing.expectEqual(big2.len, s2.len);
    }

    const cs = [_]CursorPos{
        .{ .cursor = big1.len, .anchor = 0, .seq = 1 },
        .{ .cursor = initial.len, .anchor = big1.len + 1, .seq = 2 },
    };
    try editor.setCursors(&cs, 0, 1);
    try editor.toggleBlockComment(&buf);
    try editor.changeCase(&buf, .upper);

    var probe: [8]u8 = undefined;
    try std.testing.expectEqualStrings("/*AAAAAA", buf.copyRange(0, 8, &probe));
}

test "toggleComment respects buf.lang line_comment and skips empty line_comment" {
    const alloc = std.testing.allocator;
    const langs_data = @import("langs_data.zig");

    {
        var buf = try Buffer.init(alloc, "  x = 1\n  y = 2");
        defer buf.deinit();
        buf.lang = langs_data.detect("main.py");
        var editor = Editor.init(alloc, &buf);
        defer editor.deinit();
        editor.setSingleSelection(0, buf.len);
        try editor.toggleComment(&buf);
        var out: [64]u8 = undefined;
        try std.testing.expectEqualStrings("  # x = 1\n  # y = 2", buf.copyRange(0, buf.len, &out));
        try editor.toggleComment(&buf);
        try std.testing.expectEqualStrings("  x = 1\n  y = 2", buf.copyRange(0, buf.len, &out));
    }
    {
        var buf = try Buffer.init(alloc, "local x = 1");
        defer buf.deinit();
        buf.lang = langs_data.detect("init.lua");
        var editor = Editor.init(alloc, &buf);
        defer editor.deinit();
        try editor.toggleComment(&buf);
        var out: [64]u8 = undefined;
        try std.testing.expectEqualStrings("-- local x = 1", buf.copyRange(0, buf.len, &out));
        try editor.toggleComment(&buf);
        try std.testing.expectEqualStrings("local x = 1", buf.copyRange(0, buf.len, &out));
    }
    {
        const no_lc_lang = langs_data.Lang{
            .name = "css",
            .exts = &[_][]const u8{".css"},
            .line_comment = "",
            .keywords = &[_][]const u8{},
        };
        var buf = try Buffer.init(alloc, "body { color: red; }");
        defer buf.deinit();
        buf.lang = &no_lc_lang;
        var editor = Editor.init(alloc, &buf);
        defer editor.deinit();
        const serial0 = buf.edit_serial;
        try editor.toggleComment(&buf);
        try std.testing.expectEqual(serial0, buf.edit_serial);
        try std.testing.expect(!editor.dirty);
        try std.testing.expectEqual(@as(usize, 0), editor.undo_stack.items.len);
    }
}

test "stripTrailingWhitespace preserves mid-line spaces past 8KB" {
    const alloc = std.testing.allocator;
    const prefix = try alloc.alloc(u8, 8190);
    defer alloc.free(prefix);
    @memset(prefix, 'x');
    const suffix = try alloc.alloc(u8, 500);
    defer alloc.free(suffix);
    @memset(suffix, 'y');

    const text = try std.fmt.allocPrint(alloc, "{s}  {s}   \nend  ", .{ prefix, suffix });
    defer alloc.free(text);
    var buf = try Buffer.init(alloc, text);
    defer buf.deinit();
    var editor = Editor.init(alloc, &buf);
    defer editor.deinit();

    try editor.stripTrailingWhitespace(&buf);
    const want = try std.fmt.allocPrint(alloc, "{s}  {s}\nend", .{ prefix, suffix });
    defer alloc.free(want);
    const got = try alloc.alloc(u8, buf.len);
    defer alloc.free(got);
    _ = buf.copyRange(0, buf.len, got);
    try std.testing.expectEqualStrings(want, got);
}

test "autoindentRegion compares byte columns against indent_level * 4" {
    const alloc = std.testing.allocator;
    {
        const clean = "fn main() {\n    x();\n}\n";
        var buf = try Buffer.init(alloc, clean);
        defer buf.deinit();
        var editor = Editor.init(alloc, &buf);
        defer editor.deinit();
        editor.setSingleSelection(0, buf.len);
        try editor.autoindentRegion(&buf);
        try std.testing.expectEqual(@as(usize, 0), editor.undo_stack.items.len);
        var out: [64]u8 = undefined;
        try std.testing.expectEqualStrings(clean, buf.copyRange(0, buf.len, &out));
    }
    {
        var buf = try Buffer.init(alloc, "fn main() {\n a();\n\tb();\n        c();\n    }\n");
        defer buf.deinit();
        var editor = Editor.init(alloc, &buf);
        defer editor.deinit();
        editor.setSingleSelection(0, buf.len);
        try editor.autoindentRegion(&buf);
        var out: [128]u8 = undefined;
        try std.testing.expectEqualStrings("fn main() {\n    a();\n    b();\n    c();\n}\n", buf.copyRange(0, buf.len, &out));
    }
}

test "sortLines clamps restored cursors and anchors to valid UTF-8 codepoint boundaries" {
    const alloc = std.testing.allocator;
    {
        var buf = try Buffer.init(alloc, "中\nzzzz");
        defer buf.deinit();
        var editor = Editor.init(alloc, &buf);
        defer editor.deinit();
        editor.setSingleSelection(0, 6);
        try editor.sortLines(&buf);
        var out: [32]u8 = undefined;
        try std.testing.expectEqualStrings("zzzz\n中", buf.copyRange(0, buf.len, &out));
        const p = editor.primary();
        try std.testing.expectEqual(@as(usize, 5), p.cursor);
        try std.testing.expect((buf.at(p.cursor) & 0xC0) != 0x80);
        try std.testing.expectEqual(@as(u8, 0xE4), buf.at(p.cursor));
        editor.setSinglePos(p.cursor);
        try editor.insertText("x");
        const after = buf.copyRange(0, buf.len, &out);
        try std.testing.expect(std.unicode.utf8ValidateSlice(after));
        try std.testing.expectEqualStrings("zzzz\nx中", after);
    }
    {
        var buf = try Buffer.init(alloc, "中\nzzzz");
        defer buf.deinit();
        var editor = Editor.init(alloc, &buf);
        defer editor.deinit();
        editor.setSingleSelection(6, 0);
        try editor.sortLines(&buf);
        try std.testing.expectEqual(@as(usize, 5), editor.primary().anchor);
        try std.testing.expectEqual(@as(usize, 0), editor.primary().cursor);
    }
    {
        var buf = try Buffer.init(alloc, "中\nzzzz");
        defer buf.deinit();
        var editor = Editor.init(alloc, &buf);
        defer editor.deinit();
        const cs = [_]CursorPos{
            .{ .cursor = 0, .anchor = 0, .seq = 1 },
            .{ .cursor = 6, .anchor = 6, .seq = 2 },
        };
        try editor.setCursors(&cs, 1, 1);
        try editor.sortLines(&buf);
        try std.testing.expectEqual(@as(usize, 2), editor.cursorCount());
        try std.testing.expectEqual(@as(usize, 5), editor.allCursors()[1].cursor);
        try std.testing.expectEqual(@as(usize, 5), editor.allCursors()[1].anchor);
    }
}

test "copyRangeInto returns OutOfMemory instead of panicking and handles inverted range" {
    const alloc = std.testing.allocator;
    const SmallBuf = @import("small_buf.zig").SmallBuf;
    const big = try alloc.alloc(u8, 17_000);
    defer alloc.free(big);
    @memset(big, 'x');
    var buf = try Buffer.init(alloc, big);
    defer buf.deinit();
    var editor = Editor.init(std.testing.failing_allocator, &buf);
    defer editor.deinit();

    var sb: SmallBuf(u8, 16384) = .{};
    defer sb.deinit();
    try std.testing.expectError(error.OutOfMemory, linops_ops.copyRangeInto(&editor, &buf, 0, big.len, &sb));
    const empty = try linops_ops.copyRangeInto(&editor, &buf, 100, 10, &sb);
    try std.testing.expectEqual(@as(usize, 0), empty.len);
}

// ---- P2-34 regression tests ----

test "P2-34: selectAllOccurrences scans incrementally across many lines, whole-word, reversed, and multiline patterns" {
    const alloc = testing.allocator;

    // 1. Many lines with multiple occurrences per line + partial word rejection (whole-word from empty caret).
    {
        var doc: std.ArrayList(u8) = .empty;
        defer doc.deinit(alloc);
        const line_str = "foo foobar foo barfoo foo\n";
        const n_lines: usize = 400;
        try doc.ensureTotalCapacity(alloc, line_str.len * n_lines);
        for (0..n_lines) |_| doc.appendSliceAssumeCapacity(line_str);

        var buf = try Buffer.init(alloc, doc.items);
        defer buf.deinit();
        var ed = Editor.init(alloc, &buf);
        defer ed.deinit();

        // Caret inside the 2nd whole-word "foo" on line 1 (offset = line_str.len + 11).
        const start_off = line_str.len + 12;
        ed.setSinglePos(start_off);
        try ed.selectAllOccurrences(&buf);

        try testing.expectEqual(n_lines * 3, ed.cursorCount());
        // Primary should stay on line 1's 2nd whole-word "foo" (index 4).
        try testing.expectEqual(@as(usize, 4), ed.primary_index);
        const cs = ed.allCursors();
        try testing.expectEqual(@as(usize, 0), cs[0].anchor);
        try testing.expectEqual(@as(usize, 3), cs[0].cursor);
        try testing.expectEqual(@as(usize, 3), cs[0].desired_col);
        try testing.expectEqual(@as(usize, 11), cs[1].anchor);
        try testing.expectEqual(@as(usize, 14), cs[1].cursor);
        try testing.expectEqual(@as(usize, 14), cs[1].desired_col);
        try testing.expectEqual(@as(usize, 22), cs[2].anchor);
        try testing.expectEqual(@as(usize, 25), cs[2].cursor);
        try testing.expectEqual(@as(usize, 25), cs[2].desired_col);
    }

    // 2. Reversed explicit selection preserves reversed orientation and desired_col.
    {
        var buf = try Buffer.init(alloc, "ab cd ab\nab");
        defer buf.deinit();
        var ed = Editor.init(alloc, &buf);
        defer ed.deinit();
        ed.setSingleSelection(8, 6); // reversed "ab" at col 6..8
        try ed.selectAllOccurrences(&buf);
        try testing.expectEqual(@as(usize, 3), ed.cursorCount());
        try testing.expectEqual(@as(usize, 1), ed.primary_index);
        for (ed.allCursors()) |c| {
            try testing.expect(c.isReversed());
            try testing.expectEqual(buf.byteToLineCol(c.cursor).col, c.desired_col);
        }
    }

    // 3. Multi-line pattern matches incrementally with accurate desired_col for both forward and reversed.
    {
        var buf = try Buffer.init(alloc, "xx\naa\nbb\nzz\naa\nbb\n");
        defer buf.deinit();
        var ed = Editor.init(alloc, &buf);
        defer ed.deinit();
        // Forward selection of "aa\nbb" (bytes 3..8).
        ed.setSingleSelection(3, 8);
        try ed.selectAllOccurrences(&buf);
        try testing.expectEqual(@as(usize, 2), ed.cursorCount());
        const fwd = ed.allCursors();
        try testing.expectEqual(@as(usize, 3), fwd[0].anchor);
        try testing.expectEqual(@as(usize, 8), fwd[0].cursor);
        try testing.expectEqual(@as(usize, 2), fwd[0].desired_col);
        try testing.expectEqual(@as(usize, 12), fwd[1].anchor);
        try testing.expectEqual(@as(usize, 17), fwd[1].cursor);
        try testing.expectEqual(@as(usize, 2), fwd[1].desired_col);

        // Reversed selection of "aa\nbb" (anchor 17, cursor 12).
        ed.setSingleSelection(17, 12);
        try ed.selectAllOccurrences(&buf);
        try testing.expectEqual(@as(usize, 2), ed.cursorCount());
        const rev = ed.allCursors();
        try testing.expectEqual(@as(usize, 3), rev[0].cursor);
        try testing.expectEqual(@as(usize, 0), rev[0].desired_col);
        try testing.expectEqual(@as(usize, 12), rev[1].cursor);
        try testing.expectEqual(@as(usize, 0), rev[1].desired_col);
    }
}

test "P2-34: createCursorRelative preserves focus_index and seq when all candidates merge into existing cursors" {
    const alloc = testing.allocator;

    // 1. Primary & focus on bottom line: pressing Down produces only a merging candidate -> focus stays on index 1.
    {
        var buf = try Buffer.init(alloc, "abcd\nefgh");
        defer buf.deinit();
        var ed = Editor.init(alloc, &buf);
        defer ed.deinit();

        const cs = [_]CursorPos{
            .{ .cursor = 2, .anchor = 2, .desired_col = 2, .seq = 10 },
            .{ .cursor = 7, .anchor = 7, .desired_col = 2, .seq = 20 },
        };
        try ed.setCursors(&cs, 1, 1);
        const foc_seq_before = ed.focusCursor().seq;

        ed.createCursorRelative(&buf, false);
        try testing.expectEqual(@as(usize, 2), ed.cursorCount());
        try testing.expectEqual(@as(usize, 1), ed.primary_index);
        try testing.expectEqual(@as(usize, 1), ed.focus_index);
        try testing.expectEqual(foc_seq_before, ed.focusCursor().seq);
    }

    // 2. 3-line buffer with focus in middle (index 1) and primary at bottom (index 2): pressing Down merges all -> focus stays at index 1.
    {
        var buf = try Buffer.init(alloc, "aaaa\nbbbb\ncccc");
        defer buf.deinit();
        var ed = Editor.init(alloc, &buf);
        defer ed.deinit();

        const cs = [_]CursorPos{
            .{ .cursor = 2, .anchor = 2, .desired_col = 2, .seq = 1 },
            .{ .cursor = 7, .anchor = 7, .desired_col = 2, .seq = 2 },
            .{ .cursor = 12, .anchor = 12, .desired_col = 2, .seq = 3 },
        };
        try ed.setCursors(&cs, 2, 1);
        const foc_seq_before = ed.focusCursor().seq;

        ed.createCursorRelative(&buf, false);
        try testing.expectEqual(@as(usize, 3), ed.cursorCount());
        try testing.expectEqual(@as(usize, 2), ed.primary_index);
        try testing.expectEqual(@as(usize, 1), ed.focus_index);
        try testing.expectEqual(foc_seq_before, ed.focusCursor().seq);
    }

    // 3. Pressing Up when all candidates merge into existing cursor 0 preserves focus_index = 1.
    {
        var buf = try Buffer.init(alloc, "abcd\nefgh");
        defer buf.deinit();
        var ed = Editor.init(alloc, &buf);
        defer ed.deinit();

        const cs = [_]CursorPos{
            .{ .cursor = 2, .anchor = 2, .desired_col = 2, .seq = 10 },
            .{ .cursor = 7, .anchor = 7, .desired_col = 2, .seq = 20 },
        };
        try ed.setCursors(&cs, 0, 1);
        const foc_seq_before = ed.focusCursor().seq;

        ed.createCursorRelative(&buf, true);
        try testing.expectEqual(@as(usize, 2), ed.cursorCount());
        try testing.expectEqual(@as(usize, 0), ed.primary_index);
        try testing.expectEqual(@as(usize, 1), ed.focus_index);
        try testing.expectEqual(foc_seq_before, ed.focusCursor().seq);
    }

    // 4. Two new candidates merging with EACH OTHER on a blank line still focus the new cursor (not 0).
    {
        var buf = try Buffer.init(alloc, "0123456789\n");
        defer buf.deinit();
        var ed = Editor.init(alloc, &buf);
        defer ed.deinit();

        const cs = [_]CursorPos{
            .{ .cursor = 2, .anchor = 2, .desired_col = 2, .seq = 1 },
            .{ .cursor = 7, .anchor = 7, .desired_col = 7, .seq = 2 },
        };
        try ed.setCursors(&cs, 0, 1);
        ed.createCursorRelative(&buf, false);
        try testing.expectEqual(@as(usize, 3), ed.cursorCount());
        try testing.expectEqual(@as(usize, 0), ed.primary_index);
        try testing.expectEqual(@as(usize, 2), ed.focus_index);
        try testing.expectEqual(@as(usize, 11), ed.focusCursor().cursor);
    }
}

test "P2-34: autoindentRegion preserves selection, multi-cursors, and undo/redo cursor snapshots" {
    const alloc = testing.allocator;

    // 1. Single selection covering whole block stays aligned to the full re-indented block.
    {
        var buf = try Buffer.init(alloc, "fn main() {\n a();\n    }\n");
        defer buf.deinit();
        var ed = Editor.init(alloc, &buf);
        defer ed.deinit();

        ed.setSingleSelection(0, buf.len);
        try ed.autoindentRegion(&buf);
        const got = try bufferText(alloc, &buf);
        defer alloc.free(got);
        try testing.expectEqualStrings("fn main() {\n    a();\n}\n", got);
        try testing.expectEqual(@as(usize, 0), ed.primary().anchor);
        try testing.expectEqual(buf.len, ed.primary().cursor);
    }

    // 2. Multi-cursor spanning two independent blocks autoindents both, preserves both selections,
    //    and round-trips cleanly through single-step undo/redo.
    {
        const initial = "fn a() {\n x();\n}\n\nfn b() {\n        y();\n}\n";
        var buf = try Buffer.init(alloc, initial);
        defer buf.deinit();
        var ed = Editor.init(alloc, &buf);
        defer ed.deinit();

        const b1_end = std.mem.indexOf(u8, initial, "\n\n").? + 1;
        const b2_start = b1_end + 1;
        const pre = [_]CursorPos{
            .{ .cursor = b1_end, .anchor = 0, .seq = 1 },
            .{ .cursor = initial.len, .anchor = b2_start, .seq = 2 },
        };
        try ed.setCursors(&pre, 0, 1);

        try ed.autoindentRegion(&buf);
        const want = "fn a() {\n    x();\n}\n\nfn b() {\n    y();\n}\n";
        {
            const got = try bufferText(alloc, &buf);
            defer alloc.free(got);
            try testing.expectEqualStrings(want, got);
        }
        try testing.expectEqual(@as(usize, 2), ed.cursorCount());
        const post = ed.allCursors();
        const want_b1_end = std.mem.indexOf(u8, want, "\n\n").? + 1;
        const want_b2_start = want_b1_end + 1;
        try testing.expectEqual(@as(usize, 0), post[0].anchor);
        try testing.expectEqual(want_b1_end, post[0].cursor);
        try testing.expectEqual(want_b2_start, post[1].anchor);
        try testing.expectEqual(want.len, post[1].cursor);
        try testing.expectEqual(@as(usize, 0), ed.primary_index);
        try testing.expectEqual(@as(usize, 1), ed.focus_index);

        // Single undo reverts both blocks AND restores both original selections.
        try ed.undo();
        {
            const got = try bufferText(alloc, &buf);
            defer alloc.free(got);
            try testing.expectEqualStrings(initial, got);
        }
        try testing.expectEqual(@as(usize, 2), ed.cursorCount());
        try testing.expectEqual(@as(usize, 0), ed.allCursors()[0].anchor);
        try testing.expectEqual(b1_end, ed.allCursors()[0].cursor);
        try testing.expectEqual(b2_start, ed.allCursors()[1].anchor);
        try testing.expectEqual(initial.len, ed.allCursors()[1].cursor);

        // Redo re-applies both blocks AND restores both migrated selections.
        try ed.redo();
        {
            const got = try bufferText(alloc, &buf);
            defer alloc.free(got);
            try testing.expectEqualStrings(want, got);
        }
        try testing.expectEqual(@as(usize, 2), ed.cursorCount());
        try testing.expectEqual(want.len, ed.allCursors()[1].cursor);
    }

    // 3. Selection starting AFTER leading whitespace keeps exact code selection (doesn't swallow indent).
    {
        const initial = "fn a() {\n  x();\n}\n";
        var buf = try Buffer.init(alloc, initial);
        defer buf.deinit();
        var ed = Editor.init(alloc, &buf);
        defer ed.deinit();

        const x_pos = std.mem.indexOf(u8, initial, "x();").?;
        const cs = [_]CursorPos{
            .{ .cursor = 0, .anchor = 0, .seq = 1 },
            .{ .cursor = x_pos + 4, .anchor = x_pos, .seq = 2 },
        };
        try ed.setCursors(&cs, 0, 1);
        try ed.autoindentRegion(&buf);
        try testing.expectEqual(@as(usize, 2), ed.cursorCount());
        const sel = ed.allCursors()[1];
        var out: [16]u8 = undefined;
        try testing.expectEqualStrings("x();", buf.copyRange(sel.start(), sel.end(), &out));
    }
}

test {
    // pull pure sub-module declarations into zig build test
    _ = @import("editor/types.zig");
    _ = @import("editor/undo.zig");
    _ = @import("editor/edit.zig");
    _ = @import("editor/motion.zig");
    _ = @import("editor/linops.zig");
    _ = @import("editor/multicursor.zig");
}
