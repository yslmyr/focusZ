//! Pure editor types and buffer-only helpers (leaf under src/editor/).
//! Depends ONLY on `std` and `../buffer.zig` so editor/{undo,edit,motion,
//! linops,multicursor}.zig and editor.zig form a strict DAG with zero cycles.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Buffer = @import("../buffer.zig").Buffer;

pub const max_cursors: usize = 10_000;
pub const max_undo_entries: usize = 4096; // bound undo memory on long sessions
pub const indent_unit = "    "; // 4 spaces (focus tab_size)

/// Delete direction shared by backspace/delete-forward (B5).
pub const DeleteDir = enum { left, right };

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

pub const EditKind = enum { insert, delete };

pub const Edit = struct {
    kind: EditKind,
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
        if (self.cursors_before) |*cb| deinitSnapshot(cb, allocator);
        if (self.cursors_after) |*ca| deinitSnapshot(ca, allocator);
    }
};

pub const CursorEditPlan = struct {
    del_start: usize,
    del_end: usize,
    insert: []const u8 = &.{},
    new_cursor: usize,
    new_anchor: usize,
    new_desired_col: usize = 0,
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

pub fn deinitSnapshot(snap: *CursorSnapshot, alloc: Allocator) void {
    if (snap.many.len > 0) {
        alloc.free(snap.many);
        snap.many = &.{};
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

// ---- word selection & grapheme/word boundaries (focus editors.jai select_word) ----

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
