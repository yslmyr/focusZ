// Editor state: cursor, selection, undo/redo.
// (focus's src/editors.jai + src/history.jai equivalent)
const std = @import("std");
const Allocator = std.mem.Allocator;
const Buffer = @import("buffer.zig").Buffer;

pub const max_cursors: usize = 10_000;
pub const CursorEditPlan = @import("editor/multicursor.zig").CursorEditPlan;

/// One caret position (file-level so Edit / CursorSnapshot can reference it;
/// `Editor.CursorPos` is an alias kept for existing call sites).
pub const CursorPos = struct {
    cursor: usize = 0,
    anchor: usize = 0,
    desired_col: usize = 0,
    seq: u64 = 0,

    pub fn start(self: CursorPos) usize {
        return @min(self.cursor, self.anchor);
    }

    pub fn end(self: CursorPos) usize {
        return @max(self.cursor, self.anchor);
    }

    pub fn isEmpty(self: CursorPos) bool {
        return self.cursor == self.anchor;
    }

    pub fn isReversed(self: CursorPos) bool {
        return self.cursor < self.anchor;
    }
};

pub const CursorSnapshot = struct {
    primary_index: usize = 0,
    focus_index: usize = 0,
    one: CursorPos = .{},
    many: []CursorPos = &.{},
};

pub const ColumnBoxState = struct {
    anchor_line: usize = 0,
    anchor_px: f32 = 0,
    active_line: usize = 0,
    active_px: f32 = 0,
};

pub const Edit = struct {
    kind: enum { insert, delete },
    pos: usize,
    text: []u8, // owned copy
    group: u32 = 0, // undo group: entries with the same id undo as ONE step
    /// Full multi-cursor state when the GROUP started — set on the group's
    /// FIRST record only (null falls back to the record pos).
    cursors_before: ?CursorSnapshot = null,
    /// Full multi-cursor state when the GROUP finished — stamped by
    /// `endUndoGroup()`, `stampUndoAfter()`, or back-filled when the next group starts.
    cursors_after: ?CursorSnapshot = null,

    pub fn deinit(self: *Edit, allocator: Allocator) void {
        allocator.free(self.text);
        if (self.cursors_before) |*cb| Editor.deinitSnapshot(cb, allocator);
        if (self.cursors_after) |*ca| Editor.deinitSnapshot(ca, allocator);
    }
};

/// focus keeps the viewport ON the editor (src/editors.jai: Editor has a
/// Viewport) — scroll state belongs to the viewing context, never to a
/// global that must be saved/restored across pane switches. splitPane
/// creates a NEW editor over the same buffer (focus's duplicate_editor
/// copies cursors and the viewport), so every pane scrolls independently.
pub const EditorViewport = struct {
    scroll_line: usize = 0,
    scroll_x: f32 = 0, // horizontal scroll in px
    scroll_x_target: f32 = 0, // horizontal tween target, in px
    scroll_x_anim_start: f32 = 0,
    scroll_x_anim_t0: u64 = 0,
    scroll_x_anim_active: bool = false,
    scroll_x_frame_qpc: u64 = 0,
    scroll_x_frame_start: f32 = 0,
    scroll_px: f32 = 0, // applied viewport top, in px
    scroll_px_target: f32 = 0, // tween target, in px
    scroll_anim_start: f32 = 0,
    scroll_anim_t0: u64 = 0,
    scroll_anim_active: bool = false,
    scroll_frame_qpc: u64 = 0,
    scroll_frame_start_px: f32 = 0,
    scroll_yoff: f32 = 0, // sub-row draw offset, in (-lh, 0]
};

pub const Editor = struct {
    // NOTE: the ~60 operation methods are split across editor/{undo,
    // multicursor,linops,motion,edit}.zig and wired below as decl aliases
    // (architecture review A6). Cross-group calls keep the self.method()
    // form; the group files are plain fns on Editor.
    // A6 split: the operation groups live in editor/*.zig as plain fns on
    // Editor, wired in as decl aliases (self.method() resolves identically).
    // --- undo ---
    pub const beginUndoGroup = @import("editor/undo.zig").beginUndoGroup;
    pub const endUndoGroup = @import("editor/undo.zig").endUndoGroup;
    pub const pushUndo = @import("editor/undo.zig").pushUndo;
    pub const reserveUndo = @import("editor/undo.zig").reserveUndo;
    pub const checkForeignDrift = @import("editor/undo.zig").checkForeignDrift;
    pub const clearRedo = @import("editor/undo.zig").clearRedo;
    pub const clearLedgersOnly = @import("editor/undo.zig").clearLedgersOnly;
    pub const clearUndoRedo = @import("editor/undo.zig").clearUndoRedo;
    pub const stampUndoAfter = @import("editor/undo.zig").stampUndoAfter;
    pub const undo = @import("editor/undo.zig").undo;
    pub const redo = @import("editor/undo.zig").redo;
    pub const applyUndoOne = @import("editor/undo.zig").applyUndoOne;
    pub const applyRedoOne = @import("editor/undo.zig").applyRedoOne;
    pub const pushCursorHistory = @import("editor/undo.zig").pushCursorHistory;
    pub const cursorUndo = @import("editor/undo.zig").cursorUndo;
    // --- multicursor ---
    pub const sortDescByCursor = @import("editor/multicursor.zig").sortDescByCursor;
    // --- linops ---
    pub const copyRangeBig = @import("editor/linops.zig").copyRangeBig;
    // --- edit ---
    pub const CursorEditPlan = @import("editor/multicursor.zig").CursorEditPlan;
    pub const applyEditAcrossCursors = @import("editor/multicursor.zig").applyEditAcrossCursors;
    pub const insertText = @import("editor/edit.zig").insertText;
    pub const insertNewlineAutoIndent = @import("editor/edit.zig").insertNewlineAutoIndent;
    pub const insertTextMulti = @import("editor/multicursor.zig").insertTextMulti;
    pub const deleteAtAllCursors = @import("editor/multicursor.zig").deleteAtAllCursors;
    pub const backspaceMulti = @import("editor/multicursor.zig").backspaceMulti;
    pub const deleteForwardMulti = @import("editor/multicursor.zig").deleteForwardMulti;
    pub const deleteWordLeft = @import("editor/multicursor.zig").deleteWordLeft;
    pub const deleteWordRight = @import("editor/multicursor.zig").deleteWordRight;
    pub const moveAllVertical = @import("editor/multicursor.zig").moveAllVertical;
    pub const selectWordOrAddCursor = @import("editor/multicursor.zig").selectWordOrAddCursor;
    pub const nextOccurrence = @import("editor/multicursor.zig").nextOccurrence;
    pub const addCursorsToLineEnds = @import("editor/multicursor.zig").addCursorsToLineEnds;
    pub const createCursorRelative = @import("editor/multicursor.zig").createCursorRelative;
    pub const currentLineRange = @import("editor/linops.zig").currentLineRange;
    pub const deleteRangePublic = @import("editor/edit.zig").deleteRangePublic;
    pub const selectionLineSpan = @import("editor/linops.zig").selectionLineSpan;
    pub const lineBlockRange = @import("editor/linops.zig").lineBlockRange;
    pub const insertAt = @import("editor/linops.zig").insertAt;
    pub const LineSpan = @import("editor/linops.zig").LineSpan;
    pub const collectMergedLineSpans = @import("editor/linops.zig").collectMergedLineSpans;
    pub const duplicateLinesBelow = @import("editor/linops.zig").duplicateLinesBelow;
    pub const moveLines = @import("editor/linops.zig").moveLines;
    pub const joinLines = @import("editor/linops.zig").joinLines;
    pub const indentLines = @import("editor/linops.zig").indentLines;
    pub const indentLinesWithWidth = @import("editor/linops.zig").indentLinesWithWidth;
    pub const indentOrNextTabstop = @import("editor/linops.zig").indentOrNextTabstop;
    pub const unindentLines = @import("editor/linops.zig").unindentLines;
    pub const unindentLinesWithWidth = @import("editor/linops.zig").unindentLinesWithWidth;
    pub const toggleComment = @import("editor/linops.zig").toggleComment;
    pub const toggleBlockComment = @import("editor/linops.zig").toggleBlockComment;
    pub const selectLine = @import("editor/linops.zig").selectLine;
    pub const deleteToLineEnd = @import("editor/linops.zig").deleteToLineEnd;
    pub const deleteToLineStart = @import("editor/linops.zig").deleteToLineStart;
    pub const changeCaseCycle = @import("editor/linops.zig").changeCaseCycle;
    pub const newLineBelow = @import("editor/linops.zig").newLineBelow;
    pub const deleteRangeRecorded = @import("editor/edit.zig").deleteRangeRecorded;
    pub const deleteSelection = @import("editor/edit.zig").deleteSelection;
    pub const backspace = @import("editor/edit.zig").backspace;
    pub const deleteForward = @import("editor/edit.zig").deleteForward;
    // --- motion ---
    pub const moveTo = @import("editor/motion.zig").moveTo;
    pub const moveLeft = @import("editor/motion.zig").moveLeft;
    pub const moveRight = @import("editor/motion.zig").moveRight;
    pub const moveUp = @import("editor/motion.zig").moveUp;
    pub const moveDown = @import("editor/motion.zig").moveDown;
    pub const moveVerticalSteps = @import("editor/motion.zig").moveVerticalSteps;
    pub const moveHome = @import("editor/motion.zig").moveHome;
    pub const moveEnd = @import("editor/motion.zig").moveEnd;
    pub const moveByWord = @import("editor/motion.zig").moveByWord;
    pub const moveToFileEdge = @import("editor/motion.zig").moveToFileEdge;
    pub const selectAll = @import("editor/motion.zig").selectAll;
    pub const swapSelections = @import("editor/multicursor.zig").swapSelections;
    pub const removeLastExtraCursor = @import("editor/multicursor.zig").removeLastExtraCursor;
    pub const moveSelectionToNextWord = @import("editor/multicursor.zig").moveSelectionToNextWord;
    pub const selectAllOccurrences = @import("editor/multicursor.zig").selectAllOccurrences;
    pub const jumpToMatchingBracket = @import("editor/motion.zig").jumpToMatchingBracket;
    pub const alignCursors = @import("editor/multicursor.zig").alignCursors;
    pub const sortLines = @import("editor/linops.zig").sortLines;
    pub const deleteLine = @import("editor/linops.zig").deleteLine;
    pub const deleteLineAndGoUp = @import("editor/linops.zig").deleteLineAndGoUp;
    pub const newLineAbove = @import("editor/linops.zig").newLineAbove;
    pub const joinLinesTight = @import("editor/linops.zig").joinLinesTight;
    pub const moveToEmptyLine = @import("editor/motion.zig").moveToEmptyLine;
    pub const changeCase = @import("editor/linops.zig").changeCase;
    pub const addCursorsToLineStarts = @import("editor/multicursor.zig").addCursorsToLineStarts;
    pub const stripTrailingWhitespace = @import("editor/linops.zig").stripTrailingWhitespace;
    pub const autoindentRegion = @import("editor/linops.zig").autoindentRegion;
    viewport: EditorViewport = .{},
    allocator: Allocator,
    buffer: *Buffer,
    inline_primary: [1]CursorPos = .{.{}},
    cursors_buf: std.ArrayList(CursorPos) = .empty,
    primary_index: usize = 0,
    focus_index: usize = 0,
    next_cursor_seq: u64 = 1,
    cursor_limit_hit: bool = false,
    col_sel: ?ColumnBoxState = null,
    word_match_whole: ?bool = null,
    cursor_history: std.ArrayList(CursorSnapshot) = .empty,
    undo_stack: std.ArrayList(Edit) = .empty,
    redo_stack: std.ArrayList(Edit) = .empty,
    dirty: bool = false,
    // Undo grouping : 0 = no group open (each push is its own step);
    // between begin/endUndoGroup every push shares one id and undo/redo
    // rewinds the whole group at once (multi-cursor input, indent, ...).
    undo_group: u32 = 0,
    undo_group_depth: u32 = 0,
    next_group: u32 = 1,

    /// The buffer's edit_serial as of our last recorded/observed interaction.
    last_seen_serial: u64 = 0,
    pending_before_snapshot: ?CursorSnapshot = null,
    history_dropped: bool = false,

    pub fn init(allocator: Allocator, buffer: *Buffer) Editor {
        return .{ .allocator = allocator, .buffer = buffer, .last_seen_serial = buffer.edit_serial };
    }

    pub fn deinit(self: *Editor) void {
        for (self.undo_stack.items) |*e| e.deinit(self.allocator);
        for (self.redo_stack.items) |*e| e.deinit(self.allocator);
        for (self.cursor_history.items) |*s| deinitSnapshot(s, self.allocator);
        if (self.pending_before_snapshot) |*pbs| deinitSnapshot(pbs, self.allocator);
        self.undo_stack.deinit(self.allocator);
        self.redo_stack.deinit(self.allocator);
        self.cursor_history.deinit(self.allocator);
        self.cursors_buf.deinit(self.allocator);
    }

    pub const max_undo_entries = 4096; // bound undo memory on long sessions

    // ---- unified cursor state ----

    pub fn allCursors(self: *const Editor) []const CursorPos {
        if (self.cursors_buf.items.len > 0) return self.cursors_buf.items;
        return &self.inline_primary;
    }

    pub fn cursorCount(self: *const Editor) usize {
        return self.allCursors().len;
    }

    pub fn isMultiCursor(self: *const Editor) bool {
        return self.allCursors().len > 1;
    }

    pub fn primary(self: *const Editor) CursorPos {
        const all = self.allCursors();
        return all[@min(self.primary_index, all.len - 1)];
    }

    pub fn focusCursor(self: *const Editor) CursorPos {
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

    pub fn allCursorsMut(self: *Editor) []CursorPos {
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

    fn ensureUniqueSeqs(self: *Editor, items: []CursorPos) void {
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
            items: []const CursorPos,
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

    pub fn setCursors(self: *Editor, list: []const CursorPos, primary_idx: usize, focus_idx: usize) !void {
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

    pub fn addCursor(self: *Editor, cp: CursorPos, make_focus: bool) !void {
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

        std.mem.sort(CursorPos, items, {}, struct {
            fn lt(_: void, a: CursorPos, b: CursorPos) bool {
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

    pub fn clampPosToBuffer(buf: *const Buffer, raw: usize) usize {
        var pos = @min(raw, buf.len);
        if (pos < buf.len) {
            while (pos > 0 and (buf.at(pos) & 0xC0) == 0x80) pos -= 1;
        }
        if (pos > 0 and pos < buf.len and buf.at(pos - 1) == '\r' and buf.at(pos) == '\n') {
            pos -= 1;
        }
        return pos;
    }

    pub fn captureSnapshot(self: *const Editor, alloc: Allocator) !CursorSnapshot {
        const all = self.allCursors();
        if (all.len <= 1) {
            return .{
                .primary_index = 0,
                .focus_index = 0,
                .one = all[0],
                .many = &.{},
            };
        }
        const dup = try alloc.dupe(CursorPos, all);
        return .{
            .primary_index = @min(self.primary_index, dup.len - 1),
            .focus_index = @min(self.focus_index, dup.len - 1),
            .one = .{},
            .many = dup,
        };
    }

    pub fn applySnapshot(self: *Editor, snap: *const CursorSnapshot, buf: *const Buffer) !void {
        if (snap.many.len == 0) {
            self.setSingle(
                clampPosToBuffer(buf, snap.one.cursor),
                clampPosToBuffer(buf, snap.one.anchor),
                snap.one.desired_col,
            );
            return;
        }
        try self.cursors_buf.ensureTotalCapacity(self.allocator, snap.many.len);
        self.cursors_buf.clearRetainingCapacity();
        for (snap.many) |cp| {
            var clamped = cp;
            clamped.cursor = clampPosToBuffer(buf, cp.cursor);
            clamped.anchor = clampPosToBuffer(buf, cp.anchor);
            self.cursors_buf.appendAssumeCapacity(clamped);
        }
        self.ensureUniqueSeqs(self.cursors_buf.items);
        self.primary_index = @min(snap.primary_index, self.cursors_buf.items.len - 1);
        self.focus_index = @min(snap.focus_index, self.cursors_buf.items.len - 1);
        self.normalizeCursors();
    }

    pub fn deinitSnapshot(snap: *CursorSnapshot, alloc: Allocator) void {
        if (snap.many.len > 0) {
            alloc.free(snap.many);
            snap.many = &.{};
        }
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

    // ---- multi-cursor ----

    // CursorPos now lives at file scope (Edit.cursor_before needs it).

    // ---- edits ----

    /// Backspace at every cursor (bottom-up).
    /// Delete direction shared by backspace/delete-forward (B5).
    pub const DeleteDir = enum { left, right };

    // ---- line operations (focus's editing commands) ----

    pub const indent_unit = "    "; // 4 spaces (focus tab_size)

    // ---- cursor movement ----

    // ---- focus command primitives (actions.jai equivalents) ----

    /// toggle_expand: collapse the selection to its end (focus re-expands on
    /// repeat; we implement the collapse half which is the common need).
    pub fn collapseSelection(self: *Editor) void {
        const p = self.primary();
        self.setPrimaryAt(p.cursor, p.cursor, p.desired_col);
    }

    /// delete/cut to line start or end (clipboard copy + delete).
    pub fn cutToLineStart(self: *Editor, buf: *const Buffer, clipboard: []u8) ![]const u8 {
        const cur = self.primary().cursor;
        const lc = buf.byteToLineCol(cur);
        const start = buf.lineColToByte(lc.line, 0);
        if (start >= cur) return clipboard[0..0];
        const copied = buf.copyRange(start, cur, clipboard);
        try self.deleteRangeRecorded(start, cur);
        return copied;
    }

    pub fn cutToLineEnd(self: *Editor, buf: *const Buffer, clipboard: []u8) ![]const u8 {
        const cur = self.primary().cursor;
        const lc = buf.byteToLineCol(cur);
        const end = buf.lineColToByte(lc.line, std.math.maxInt(usize));
        if (end <= cur) return clipboard[0..0];
        const copied = buf.copyRange(cur, end, clipboard);
        try self.deleteRangeRecorded(cur, end);
        return copied;
    }

    // ---- undo/redo ----
};

/// Whole-buffer snapshot for tests (exact copy).
fn bufferText(alloc: std.mem.Allocator, buf: *const Buffer) ![]u8 {
    const out = try alloc.alloc(u8, buf.len);
    _ = buf.copyRange(0, buf.len, out);
    return out;
}

// ---- word selection (focus editors.jai select_word) ----

/// focus's char classes (src/utils/utils.jai get_char_type_raw) as bit flags,
/// so a run scan can narrow as it walks (`skippable &= get_char_type(ch)`).
pub const CharClass = struct {
    pub const word: u8 = 1;
    pub const number: u8 = 2; // digits AND '.', so "3.14" is one run
    pub const space: u8 = 4;
    pub const non_word: u8 = 8;
    pub const other: u8 = 16; // '\n' while a selection runs: runs stop at lines
};

/// focus src/utils/unicode.jai is_unicode_space (line breaks join them, focus
/// counts them as whitespace too).
fn isUnicodeSpace(cp: u21) bool {
    return switch (cp) {
        0x09, 0x20, 0xA0, 0x1680, 0x2000...0x200A, 0x202F, 0x205F, 0x3000 => true,
        0x0B, 0x0C, 0x85, 0x2028, 0x2029 => true, // is_unicode_linebreak
        else => false,
    };
}

/// focus src/utils/utils.jai is_separator_char: the punctuation that forms
/// non-word runs. '_' is NOT here - it stays a word char.
fn isSeparatorChar(cp: u21) bool {
    return switch (cp) {
        '`', '~', '!', '@', '#', '%', '^', '&', '*', '(', ')', '-', '=', '+', '[', '{', ']', '}', '$', '|', ';', ':', '\'', '?', ',', '<', '>', '/', '"' => true,
        else => false,
    };
}

pub fn charClass(cp: u21) u8 {
    if (cp >= '0' and cp <= '9') return CharClass.word | CharClass.number;
    if (cp == '.') return CharClass.non_word | CharClass.number;
    if (cp == '\n') return CharClass.other;
    if (isUnicodeSpace(cp)) return CharClass.space;
    if (!isSeparatorChar(cp)) return CharClass.word; // letters, '_', ALL of CJK
    return CharClass.non_word;
}

/// Step left by one grapheme/newline cluster (treats CRLF `\r\n` as a single step).
pub fn prevCluster(buf: *const Buffer, pos: usize) usize {
    const p = buf.prevChar(pos);
    if (p > 0 and p < buf.len and buf.atByte(p) == '\n' and buf.atByte(p - 1) == '\r') {
        return p - 1;
    }
    return p;
}

/// Step right by one grapheme/newline cluster (treats CRLF `\r\n` as a single step).
pub fn nextCluster(buf: *const Buffer, pos: usize) usize {
    if (pos + 1 < buf.len and buf.atByte(pos) == '\r' and buf.atByte(pos + 1) == '\n') {
        return pos + 2;
    }
    return buf.nextChar(pos);
}

fn consumeSameClassLeft(buf: *const Buffer, start: usize, initial_cp: u21) usize {
    var p = start;
    var acc = charClass(initial_cp);
    while (p > 0) {
        const p2 = prevCluster(buf, p);
        if (buf.atByte(p2) == '\n' or buf.atByte(p2) == '\r') break;
        const c2 = buf.codepointAt(p2) orelse break;
        const merged = acc & charClass(c2);
        if (merged == 0) break;
        acc = merged;
        p = p2;
    }
    return p;
}

fn consumeSameClassRight(buf: *const Buffer, after_first: usize, initial_cp: u21) usize {
    var e = after_first;
    var acc = charClass(initial_cp);
    while (e < buf.len) {
        if (buf.atByte(e) == '\r' or buf.atByte(e) == '\n') break;
        const c2 = buf.codepointAt(e) orelse break;
        const merged = acc & charClass(c2);
        if (merged == 0) break;
        acc = merged;
        e = buf.nextChar(e);
    }
    return e;
}

/// VS Code / CharClass word boundary moving left from `pos`.
pub fn wordBoundaryLeft(buf: *const Buffer, pos: usize) usize {
    if (pos == 0) return 0;
    const p0 = prevCluster(buf, pos);
    if (buf.atByte(p0) == '\n' or buf.atByte(p0) == '\r') return p0;
    var p = p0;
    const cp0 = buf.codepointAt(p) orelse return p;
    if ((charClass(cp0) & CharClass.space) != 0) {
        while (p > 0) {
            const p2 = prevCluster(buf, p);
            if (buf.atByte(p2) == '\n' or buf.atByte(p2) == '\r') break;
            const c2 = buf.codepointAt(p2) orelse break;
            if ((charClass(c2) & CharClass.space) == 0) break;
            p = p2;
        }
        if (p == 0) return 0;
        const left_start = prevCluster(buf, p);
        if (buf.atByte(left_start) == '\n' or buf.atByte(left_start) == '\r') return p;
        const left_cp = buf.codepointAt(left_start) orelse return p;
        return consumeSameClassLeft(buf, left_start, left_cp);
    }
    return consumeSameClassLeft(buf, p, cp0);
}

/// VS Code / CharClass word boundary moving right from `pos`.
pub fn wordBoundaryRight(buf: *const Buffer, pos: usize) usize {
    if (pos >= buf.len) return buf.len;
    if (buf.atByte(pos) == '\r' or buf.atByte(pos) == '\n') return nextCluster(buf, pos);
    var e = buf.nextChar(pos);
    const cp0 = buf.codepointAt(pos) orelse return e;
    if ((charClass(cp0) & CharClass.space) != 0) {
        while (e < buf.len) {
            if (buf.atByte(e) == '\r' or buf.atByte(e) == '\n') break;
            const c2 = buf.codepointAt(e) orelse break;
            if ((charClass(c2) & CharClass.space) == 0) break;
            e = buf.nextChar(e);
        }
        if (e >= buf.len or buf.atByte(e) == '\r' or buf.atByte(e) == '\n') return e;
        const next_cp = buf.codepointAt(e) orelse return e;
        return consumeSameClassRight(buf, buf.nextChar(e), next_cp);
    }
    return consumeSameClassRight(buf, e, cp0);
}

/// focus editors.jai select_word, the run selection behind double-click and
/// Ctrl+D. The class of the clicked character decides the run: a word (any
/// non-separator codepoint - CJK included - plus digits and '_'), a
/// punctuation run, a whitespace run; a newline (or an unknown char) selects
/// nothing. Clicking just past a word favors that word. Returns [start, end).
pub fn selectWordAt(buf: *const Buffer, pos: usize) ?struct { start: usize, end: usize } {
    var p = pos;
    var ch = buf.codepointAt(p);
    const ch_left = if (p > 0) buf.codepointAt(buf.prevChar(p)) else null;
    const isWord = struct {
        fn f(cp: u21) bool {
            return charClass(cp) & CharClass.word != 0;
        }
    }.f;
    if ((ch == null or !isWord(ch.?)) and ch_left != null and isWord(ch_left.?)) {
        p = buf.prevChar(p); // favor the word to the left
        ch = ch_left;
    }
    const cp = ch orelse return null;
    if (cp == '\n') return null;
    const t = charClass(cp);
    if (t == CharClass.other) return null;
    var acc = t;
    var e = buf.nextChar(p);
    while (e < buf.len) {
        const c2 = buf.codepointAt(e) orelse break;
        if (c2 == '\n') break;
        acc &= charClass(c2);
        if (acc == 0) break;
        e = buf.nextChar(e);
    }
    var s = p;
    acc = t;
    while (s > 0) {
        const sp = buf.prevChar(s);
        const c2 = buf.codepointAt(sp) orelse break;
        if (c2 == '\n') break;
        acc &= charClass(c2);
        if (acc == 0) break;
        s = sp;
    }
    if (e <= s) return null;
    return .{ .start = s, .end = e };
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

test {
    // pull the undo-group, linops, and multicursor tests into zig build test (r5 §七-8)
    _ = @import("editor/undo.zig");
    _ = @import("editor/linops.zig");
    _ = @import("editor/multicursor.zig");
}
