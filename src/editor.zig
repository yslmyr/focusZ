// Editor state: cursor, selection, undo/redo.
// (focus's src/editors.jai + src/history.jai equivalent)
const std = @import("std");
const Allocator = std.mem.Allocator;
const Buffer = @import("buffer.zig").Buffer;

pub const ExtraCursor = struct {
    cursor: usize,
    anchor: usize,
    desired_col: usize = 0,
};

/// One caret position (file-level so Edit.cursor_before can reference it;
/// `Editor.CursorPos` is an alias kept for the existing call sites).
pub const CursorPos = struct { cursor: usize, anchor: usize, desired_col: usize = 0 };

pub const Edit = struct {
    kind: enum { insert, delete },
    pos: usize,
    text: []u8, // owned copy
    group: u32 = 0, // undo group: entries with the same id undo as ONE step
    /// The primary caret (cursor+anchor) when the GROUP started — set on the
    /// group's FIRST record only (null = record without a snapshot: undo
    /// falls back to the record pos). focus's cursors_before
    /// (buffer.jai:1872): undo replays land here, redo's two-phase check
    /// compares against it.
    cursor_before: ?CursorPos = null,
    /// The primary caret when the group FINISHED (focus's cursors_after).
    /// Back-filled by the NEXT group's first push or endUndoGroup — the
    /// writer knows where the caret stands after the last member op;
    /// derived values would lie for ops that park the caret explicitly.
    /// null on the newest group until then: undo falls back to the
    /// position heuristic (pos + len for insert, pos for delete).
    cursor_after: ?CursorPos = null,

    pub fn deinit(self: *Edit, allocator: Allocator) void {
        allocator.free(self.text);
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
    scroll_px: f32 = 0, // applied viewport top, in px
    scroll_px_target: f32 = 0, // tween target, in px
    scroll_anim_start: f32 = 0,
    scroll_anim_t0: u64 = 0,
    scroll_anim_active: bool = false,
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
    pub const clearUndoRedo = @import("editor/undo.zig").clearUndoRedo;
    pub const undo = @import("editor/undo.zig").undo;
    pub const redo = @import("editor/undo.zig").redo;
    pub const applyUndoOne = @import("editor/undo.zig").applyUndoOne;
    pub const applyRedoOne = @import("editor/undo.zig").applyRedoOne;
    // --- multicursor ---
    pub const cursorCount = @import("editor/multicursor.zig").cursorCount;
    pub const clearExtraCursors = @import("editor/multicursor.zig").clearExtraCursors;
    pub const getAllCursors = @import("editor/multicursor.zig").getAllCursors;
    pub const writeBackCursors = @import("editor/multicursor.zig").writeBackCursors;
    pub const sortDescByCursor = @import("editor/multicursor.zig").sortDescByCursor;
    pub const mergeCursors = @import("editor/multicursor.zig").mergeCursors;
    // --- linops ---
    pub const copyRangeBig = @import("editor/linops.zig").copyRangeBig;
    // --- edit ---
    pub const insertText = @import("editor/edit.zig").insertText;
    pub const insertNewlineAutoIndent = @import("editor/edit.zig").insertNewlineAutoIndent;
    pub const insertTextMulti = @import("editor/multicursor.zig").insertTextMulti;
    pub const deleteAtAllCursors = @import("editor/multicursor.zig").deleteAtAllCursors;
    pub const backspaceMulti = @import("editor/multicursor.zig").backspaceMulti;
    pub const deleteForwardMulti = @import("editor/multicursor.zig").deleteForwardMulti;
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
    pub const duplicateLinesBelow = @import("editor/linops.zig").duplicateLinesBelow;
    pub const moveLines = @import("editor/linops.zig").moveLines;
    pub const joinLines = @import("editor/linops.zig").joinLines;
    pub const indentLines = @import("editor/linops.zig").indentLines;
    pub const unindentLines = @import("editor/linops.zig").unindentLines;
    pub const toggleComment = @import("editor/linops.zig").toggleComment;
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
    pub const moveHome = @import("editor/motion.zig").moveHome;
    pub const moveEnd = @import("editor/motion.zig").moveEnd;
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
    cursor: usize = 0, // PRIMARY cursor (multi-cursor: extras live below)
    anchor: usize = 0,
    desired_col: usize = 0,
    extra_cursors: std.ArrayList(ExtraCursor) = .empty,
    undo_stack: std.ArrayList(Edit) = .empty,
    redo_stack: std.ArrayList(Edit) = .empty,
    dirty: bool = false,
    // Undo grouping : 0 = no group open (each push is its own step);
    // between begin/endUndoGroup every push shares one id and undo/redo
    // rewinds the whole group at once (multi-cursor input, indent, ...).
    undo_group: u32 = 0,
    next_group: u32 = 1,

    /// The buffer's edit_serial as of our last recorded/observed interaction.
    /// Split panes share ONE buffer across several Editors, each with its own
    /// undo ledger: when a sibling editor (or reload/convert, which replace
    /// the buffer wholesale) mutates the shared buffer, every recorded
    /// offset in OUR ledger goes stale. Compared at EDIT-PRIMITIVE entry
    /// and at undo()/redo() entry; the ledger is dropped on drift
    /// (fixes-recheck r3 P1 + r5 P1-2: the r5 redesign — pushUndo only
    /// WRITES the resync, it never compares).
    last_seen_serial: u64 = 0,
    /// Caret snapshot taken at EDIT-PRIMITIVE ENTRY (checkForeignDrift runs
    /// before any mutation): the before-state for the group's first undo
    /// record (report step #3, focus's cursors_before). Consumed by pushUndo.
    undo_cursor_pending: CursorPos = .{ .cursor = 0, .anchor = 0 },
    /// Set when the drift guard dropped a ledger (surfaces as a notify via
    /// the action layer — the Editor has no UI access) and when the
    /// 64-cursor fixed arrays truncated extras (r5 P1-5).
    history_dropped: bool = false,
    cursor_overflow: bool = false,

    pub fn init(allocator: Allocator, buffer: *Buffer) Editor {
        return .{ .allocator = allocator, .buffer = buffer, .last_seen_serial = buffer.edit_serial };
    }

    pub fn deinit(self: *Editor) void {
        for (self.undo_stack.items) |*e| e.deinit(self.allocator);
        for (self.redo_stack.items) |*e| e.deinit(self.allocator);
        self.undo_stack.deinit(self.allocator);
        self.redo_stack.deinit(self.allocator);
        self.extra_cursors.deinit(self.allocator);
    }

    pub const max_undo_entries = 4096; // bound undo memory on long sessions

    // ---- selection ----

    pub fn hasSelection(self: *const Editor) bool {
        return self.anchor != self.cursor;
    }

    pub fn selection(self: *const Editor) struct { start: usize, end: usize } {
        return .{ .start = @min(self.anchor, self.cursor), .end = @max(self.anchor, self.cursor) };
    }

    fn clearSelection(self: *Editor) void {
        self.anchor = self.cursor;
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
        self.anchor = self.cursor;
    }

    /// delete/cut to line start or end (clipboard copy + delete).
    pub fn cutToLineStart(self: *Editor, buf: *const Buffer, clipboard: []u8) ![]const u8 {
        const lc = buf.byteToLineCol(self.cursor);
        const start = buf.lineColToByte(lc.line, 0);
        if (start >= self.cursor) return clipboard[0..0];
        const copied = buf.copyRange(start, self.cursor, clipboard);
        try self.deleteRangeRecorded(start, self.cursor);
        return copied;
    }

    pub fn cutToLineEnd(self: *Editor, buf: *const Buffer, clipboard: []u8) ![]const u8 {
        const lc = buf.byteToLineCol(self.cursor);
        const end = buf.lineColToByte(lc.line, std.math.maxInt(usize));
        if (end <= self.cursor) return clipboard[0..0];
        const copied = buf.copyRange(self.cursor, end, clipboard);
        try self.deleteRangeRecorded(self.cursor, end);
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
const CharClass = struct {
    const word: u8 = 1;
    const number: u8 = 2; // digits AND '.', so "3.14" is one run
    const space: u8 = 4;
    const non_word: u8 = 8;
    const other: u8 = 16; // '\n' while a selection runs: runs stop at lines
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

fn charClass(cp: u21) u8 {
    if (cp >= '0' and cp <= '9') return CharClass.word | CharClass.number;
    if (cp == '.') return CharClass.non_word | CharClass.number;
    if (cp == '\n') return CharClass.other;
    if (isUnicodeSpace(cp)) return CharClass.space;
    if (!isSeparatorChar(cp)) return CharClass.word; // letters, '_', ALL of CJK
    return CharClass.non_word;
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

    ed.cursor = 4 + big.len / 2; // inside the big line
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

    ed.anchor = 0;
    ed.cursor = buf.len; // select all three lines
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
    ed.cursor = 3;
    ed.anchor = 3;
    try ed.extra_cursors.append(testing.allocator, .{ .cursor = 7, .anchor = 7 });
    try ed.insertText("X");
    try ed.insertText("Y");
    try testing.expectEqual(@as(usize, 1), ed.extra_cursors.items.len); // 2 cursors = primary + 1 extra
    try ed.undo();
    try ed.undo();
    // single further input must land cleanly (no stale-offset insert)
    ed.clearExtraCursors();
    ed.cursor = 0;
    ed.anchor = 0;
    try ed.insertText("Z");
    const got = try bufferText(testing.allocator, &buf);
    defer testing.allocator.free(got);
    try testing.expectEqualStrings("Zone\ntwo\n", got);
}

test "typing with overlapping multi-cursor selections applies the watermark" {
    // Adversarial review r2, P0-10: insertTextMulti had none of backspaceMulti's
    // overlap guards - a selection swallowing another cursor deleted/inserted at
    // stale offsets (Ctrl+D twice + Shift+End + type duplicated or dropped text).
    var buf = try Buffer.init(testing.allocator, "0123456789REST");
    defer buf.deinit();
    var ed = Editor.init(testing.allocator, &buf);
    defer ed.deinit();

    // Primary selects [0,10); a second cursor sits INSIDE that selection.
    ed.cursor = 10;
    ed.anchor = 0;
    try ed.extra_cursors.append(testing.allocator, .{ .cursor = 5, .anchor = 5 });
    try ed.insertText("X");

    const got = try bufferText(testing.allocator, &buf);
    defer testing.allocator.free(got);
    // Both cursors clamp to the deletion start (watermark 0) and each types
    // one X there, then merge (same end position). The stale-offset path
    // inserted the second X at 5 - past the deletion, at end-of-buffer
    // ("XRESTX") - duplicating text in the wrong place.
    try testing.expectEqualStrings("XXREST", got);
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
    ed.cursor = 3; // inside 中/文 run
    ed.anchor = 3;
    try ed.selectWordOrAddCursor(&buf);
    try testing.expectEqual(@as(usize, 0), ed.anchor);
    try testing.expectEqual(@as(usize, 12), ed.cursor);
    // a second Ctrl+D with the selection alive adds the next occurrence
    // (single-cursor case stays an occurrence-add, unchanged by this fix)
}

test {
    // pull the undo-group tests into zig build test (r5 §七-8)
    _ = @import("editor/undo.zig");
}
