// Gap buffer text buffer with a block-summed line index.
// (focus's src/buffer.jai equivalent)
//
// Line index design (the 100K-line optimization): instead of storing an
// absolute byte offset per line — which forces shifting every entry after
// the edit on every keystroke — we store per-line LENGTHS (u32, newline
// included) grouped into blocks of line_block lines, with a cached byte
// total per block. Typing inside a line then touches exactly one length
// and one block sum: O(1). Only edits that add/remove newlines splice the
// length array (one memmove) and refresh block sums after the splice point.
const std = @import("std");
const Allocator = std.mem.Allocator;

const line_block = 256;

/// One text mutation in the {offset, delta} form (focus's Edit_Notification,
/// buffer.jai:1903): the uniform description every position-state consumer
/// applies — sibling editors' cursors, viewport anchors and undo ledgers.
/// Collected by insert/deleteRange/replaceAll, consumed and cleared by
/// editor_manager.flushSiblingEditors (report step #2).
pub const EditNotification = struct {
    /// Byte offset the edit happened AT (replaceAll: the old/new common
    /// prefix point, focus's normalization).
    offset: usize,
    /// Byte delta: +len inserted, -len deleted.
    delta: isize,
    /// Line delta for viewport anchors (newlines inside the edited text).
    lines_delta: isize,
    /// replaceAll / wholesale content swap: one {offset, delta} cannot shift
    /// an undo ledger across a whole new document — the consumer drops the
    /// ledger (the long-standing r5 stance) and only clamps cursors.
    full_replace: bool = false,
};

fn countNewlines(s: []const u8) isize {
    var n: isize = 0;
    for (s) |c| {
        if (c == '\n') n += 1;
    }
    return n;
}

pub const Buffer = struct {
    allocator: Allocator,
    /// Per-document language (file-extension detect or manual pick); the
    /// tokenizer takes it explicitly — a global cannot represent split panes
    /// with different languages (architecture review 2026-09-23, P2).
    lang: ?*const @import("langs_data.zig").Lang = null,
    text: []u8 = &.{}, // [0..gap_start) content | [gap_start..gap_start+gap_len) gap | tail
    gap_start: usize = 0,
    gap_len: usize = 0,
    len: usize = 0, // logical content length
    line_lens: std.ArrayList(u32) = .empty, // per-line byte length incl. newline
    block_sums: std.ArrayList(u64) = .empty, // sum of line_lens per line_block lines
    /// Pending edit notifications (see EditNotification). Consumed and
    /// cleared by the flush point in editor_manager.afterEdit.
    notifications: std.ArrayList(EditNotification) = .empty,
    /// Bumped on every content mutation (insert/deleteRange/replaceAll).
    /// Render caches key strips by CONTENT, so consumers (afterEdit) use this
    /// to distinguish real edits from cursor-only movement: dropping the
    /// strip cache on plain arrow keys made every scroll frame rasterize
    /// cold (per-frame strip budget never caught up) — visible as jank.
    edit_serial: u64 = 0,

    const min_capacity = 64 * 1024;

    pub fn init(allocator: Allocator, initial_content: []const u8) !Buffer {
        var self = Buffer{ .allocator = allocator };
        try self.replaceAll(initial_content);
        // The initial load is not a CHANGE: no sibling ever held positions in
        // a not-yet-existing buffer, and the full_replace notification would
        // wrongly wipe the first consumer's ledger (double-free in tests).
        self.notifications.clearRetainingCapacity();
        return self;
    }

    pub fn deinit(self: *Buffer) void {
        if (self.text.len > 0) self.allocator.free(self.text);
        self.line_lens.deinit(self.allocator);
        self.block_sums.deinit(self.allocator);
        self.notifications.deinit(self.allocator);
    }

    // ---- gap machinery ----

    fn phys(self: *const Buffer, logical: usize) usize {
        return if (logical < self.gap_start) logical else logical + self.gap_len;
    }

    pub fn at(self: *const Buffer, logical: usize) u8 {
        return self.text[self.phys(logical)];
    }

    pub fn ensureGap(self: *Buffer, needed: usize) !void {
        if (self.gap_len >= needed) return;
        const new_cap = @max(self.len + needed, @max(self.len * 2, min_capacity));
        const new_text = try self.allocator.alloc(u8, new_cap);
        @memcpy(new_text[0..self.gap_start], self.text[0..self.gap_start]);
        const tail_len = self.text.len - (self.gap_start + self.gap_len);
        const new_gap_len = new_cap - self.len;
        const new_tail = self.gap_start + new_gap_len;
        @memcpy(new_text[new_tail .. new_tail + tail_len], self.text[self.gap_start + self.gap_len ..]);
        if (self.text.len > 0) self.allocator.free(self.text);
        self.text = new_text;
        self.gap_len = new_gap_len;
    }

    fn moveGap(self: *Buffer, logical: usize) void {
        const target = @min(logical, self.len);
        const gp = self.gap_start;
        const ge = self.gap_start + self.gap_len;
        if (target < gp) {
            std.mem.copyBackwards(u8, self.text[target + self.gap_len .. ge], self.text[target..gp]);
            self.gap_start = target;
        } else if (target > gp) {
            std.mem.copyForwards(u8, self.text[gp..target], self.text[ge .. target + self.gap_len]);
            self.gap_start = target;
        }
    }

    // ---- edits ----

    pub fn insert(self: *Buffer, pos: usize, s: []const u8) !void {
        if (s.len == 0) return;
        const p = @min(pos, self.len);
        // Bump only AFTER the fallible gap growth (fixes-recheck r6 P2-7):
        // bumping first poisoned the serial on an insert-OOM — the next
        // keystroke's drift check then burned a perfectly valid ledger and
        // the notify blamed a phantom "shared file changed". Same family as
        // the replaceAll fix (r5 P2-6), which had only fixed its own site.
        try self.ensureGap(s.len);
        // Reserve notification capacity before mutating serial/gap so sibling
        // split panes cannot miss an edit notification on OOM.
        try self.notifications.ensureUnusedCapacity(self.allocator, 1);
        self.edit_serial +%= 1;
        self.moveGap(p);
        @memcpy(self.text[self.gap_start .. self.gap_start + s.len], s);
        self.gap_start += s.len;
        self.gap_len -= s.len;
        self.len += s.len;
        // The text is already mutated here, exactly like deleteRange's
        // stance: a line index that no longer matches the content is worse
        // than a loud failure, and callers catch {} (adversarial review r2,
        // P2-19).
        self.rebuildLines(p, @intCast(s.len), p + s.len) catch @panic("line index rebuild failed after insert");
        self.notifications.appendAssumeCapacity(.{ .offset = p, .delta = @intCast(s.len), .lines_delta = countNewlines(s) });
    }

    pub fn deleteRange(self: *Buffer, start: usize, end: usize) void {
        const s = @min(start, end);
        const e = @min(@max(start, end), self.len);
        // A no-op delete changes nothing — don't bump the serial (r6 P3:
        // bumping before this early return was a latent drift trap, only
        // saved by every caller resyncing afterwards).
        if (s >= e) return;
        // Count the removed newlines BEFORE the gap move — via the GAP-AWARE
        // logical reader, not text[s..e]: the gap can sit INSIDE [s,e) (any
        // insert leaves it right after the insertion point), and a physical
        // slice then mixes stale gap bytes with a missed tail segment
        // (adversarial review of step #2, P1-1). The gap move carries the
        // range away, so this is the last chance.
        var removed_nl: isize = 0;
        {
            var i = s;
            while (i < e) : (i += 1) {
                if (self.at(i) == '\n') removed_nl += 1;
            }
        }
        self.edit_serial +%= 1;
        self.moveGap(s);
        self.gap_len += e - s;
        self.len -= e - s;
        // The text is already deleted at this point; a silent failure here
        // would leave the line index describing a buffer that no longer
        // exists (garbage reads downstream). OOM inside this operation is
        // not recoverable — fail loudly .
        self.rebuildLines(s, -@as(isize, @intCast(e - s)), s) catch @panic("line index rebuild failed after delete");
        // Infallible void path: edit_serial already bumped above so sibling
        // editors still fall back to resync if notification tracking hits OOM.
        self.notifications.append(self.allocator, .{ .offset = s, .delta = -@as(isize, @intCast(e - s)), .lines_delta = -removed_nl }) catch {};
    }

    pub fn replaceAll(self: *Buffer, content: []const u8) !void {
        // Allocate BEFORE freeing the old text: on failure the buffer stays
        // intact. The old order freed first, so a failed alloc left
        // self.text dangling and every later at()/copyRange read freed
        // memory while the callers' catch {} pretended nothing happened
        // (adversarial review r2, P0-7). The serial bump also moves AFTER
        // the alloc: bumping first poisoned the serial on OOM, and the
        // drift guard then burned a perfectly valid ledger on the next
        // undo (fixes-recheck r5 P2-6).
        const cap = @max(content.len, min_capacity);
        const new_text = try self.allocator.alloc(u8, cap);
        errdefer self.allocator.free(new_text);
        try self.notifications.ensureUnusedCapacity(self.allocator, 1);
        // Common-prefix point BEFORE the old text is freed (focus's
        // normalization): cursors/anchors before it survive the swap, so
        // that is where the notification anchors.
        var pfx: usize = 0;
        const old_len = self.len;
        const m = @min(old_len, content.len);
        while (pfx < m and self.at(pfx) == content[pfx]) pfx += 1;
        const old_lines: isize = @intCast(self.lineCount());
        self.edit_serial +%= 1;
        if (self.text.len > 0) self.allocator.free(self.text);
        self.text = new_text;
        self.line_lens.clearRetainingCapacity();
        self.block_sums.clearRetainingCapacity();
        @memcpy(self.text[0..content.len], content);
        self.gap_start = content.len;
        self.gap_len = cap - content.len;
        self.len = content.len;
        // Same stance as deleteRange/insert: the content is already replaced,
        // a silent index failure would describe a buffer that no longer
        // exists.
        self.rebuildLinesFull() catch @panic("line index rebuild failed after replaceAll");
        self.notifications.appendAssumeCapacity(.{
            .offset = pfx,
            .delta = @as(isize, @intCast(content.len)) - @as(isize, @intCast(old_len)),
            .lines_delta = @as(isize, @intCast(self.lineCount())) - old_lines,
            .full_replace = true,
        });
    }

    fn rebuildLinesFull(self: *Buffer) !void {
        self.line_lens.clearRetainingCapacity();
        var p: usize = 0;
        while (p < self.len) {
            var q = p;
            while (q < self.len and self.at(q) != '\n') q += 1;
            // +1 includes the newline; the last line may not have one.
            const raw_len = q - p + @intFromBool(q < self.len);
            if (raw_len > std.math.maxInt(u32)) {
                // clamping silently produced a line index that no longer
                // sums to the buffer length (every lookup after it misread).
                @panic("single line exceeds 4GB; line index cannot represent it");
            }
            const line_len: u32 = @intCast(raw_len);
            try self.line_lens.append(self.allocator, line_len);
            p += line_len;
        }
        // A text ending in newline (or empty) has a trailing empty row.
        if (self.len == 0 or self.at(self.len - 1) == '\n') {
            try self.line_lens.append(self.allocator, 0);
        }
        try self.rebuildBlockSums(0);
    }

    /// Recompute block sums from block of line \first onward.
    fn rebuildBlockSums(self: *Buffer, first: usize) !void {
        const first_block = first / line_block;
        const n_blocks = (self.line_lens.items.len + line_block - 1) / line_block;
        try self.block_sums.resize(self.allocator, n_blocks);
        var b = first_block;
        while (b < n_blocks) : (b += 1) {
            var sum: u64 = 0;
            const lo = b * line_block;
            const hi = @min(lo + line_block, self.line_lens.items.len);
            for (self.line_lens.items[lo..hi]) |l| sum += l;
            self.block_sums.items[b] = sum;
        }
    }

    /// Byte offset where line \n starts (O(#blocks + line_block)).
    pub fn lineStart(self: *const Buffer, n: usize) usize {
        var acc: u64 = 0;
        const b = n / line_block;
        for (self.block_sums.items[0..b]) |s| acc += s;
        const lo = b * line_block;
        for (self.line_lens.items[lo..n]) |l| acc += l;
        return @intCast(acc);
    }

    /// Incrementally fix the line index after an edit at edit_start with
    /// byte delta and region_end = first offset after the edited region.
    fn rebuildLines(self: *Buffer, edit_start: usize, delta: isize, region_end: usize) !void {
        const li = self.lineIndexOf(edit_start);
        const deleted: usize = if (delta < 0) @intCast(-delta) else 0;
        const old_end_line = if (deleted > 0) self.lineIndexOf(edit_start + deleted) else li;
        const rows_replaced = old_end_line - li + 1;

        // Scan the new line lengths over the affected region.
        var stack_rows: [64]u32 = undefined;
        var heap_rows: ?[]u32 = null;
        defer if (heap_rows) |h| self.allocator.free(h);
        var rows: []u32 = stack_rows[0..];
        var cap: usize = stack_rows.len;
        var m: usize = 0;

        var s = self.lineStart(li);
        while (true) {
            if (s > region_end) break;
            if (s == self.len) {
                // Trailing empty row exists iff the previous byte was a
                // newline (or the buffer is empty).
                if (s == 0 or self.at(s - 1) == '\n') {
                    if (m == cap) {
                        const nc = cap * 2;
                        const h = try self.allocator.alloc(u32, nc);
                        @memcpy(h[0..m], rows[0..m]);
                        if (heap_rows) |oh| self.allocator.free(oh);
                        heap_rows = h;
                        rows = h[0..];
                        cap = nc;
                    }
                    rows[m] = 0;
                    m += 1;
                }
                break;
            }
            var q = s;
            while (q < self.len and self.at(q) != '\n') q += 1;
            // Same loud failure as the full-rebuild path: silently
            // clamping here would corrupt the line index for buffers whose
            // single line grew past 4GB through edits.
            const line_len_raw = q - s + @intFromBool(q < self.len);
            if (line_len_raw > std.math.maxInt(u32))
                @panic("single line exceeds 4GB; line index cannot represent it");
            const line_len: u32 = @intCast(line_len_raw);
            if (m == cap) {
                const new_cap = cap * 2;
                const h = try self.allocator.alloc(u32, new_cap);
                @memcpy(h[0..m], rows[0..m]);
                if (heap_rows) |oh| self.allocator.free(oh);
                heap_rows = h;
                rows = h[0..];
                cap = new_cap;
            }
            rows[m] = line_len;
            m += 1;
            s += line_len;
        }

        // Fast path: same row count (typing, no newline change) -> O(1).
        if (rows_replaced == 1 and m == 1) {
            const old_len = self.line_lens.items[li];
            const new_len = rows[0];
            if (old_len != new_len) {
                self.line_lens.items[li] = new_len;
                const bi = li / line_block;
                if (bi < self.block_sums.items.len) {
                    // u64 math, add-before-subtract: the block contains this
                    // line, so (sum + new_len) >= old_len — no underflow.
                    self.block_sums.items[bi] = self.block_sums.items[bi] + new_len - old_len;
                }
            }
            return;
        }

        // Splice: replace rows [li, li+rows_replaced) with the m scanned rows.
        const lens = self.line_lens.items;
        const tail_count = lens.len - (li + rows_replaced);
        const new_total = li + m + tail_count;
        // Extend BEFORE the move when growing; shrink AFTER the move so the
        // source indices stay readable during a shrinking splice.
        if (new_total > lens.len) {
            try self.line_lens.ensureTotalCapacity(self.allocator, new_total);
            self.line_lens.items.len = new_total;
        }
        const lens2 = self.line_lens.items; // refetch after possible realloc
        // move the surviving tail (direction-aware)
        if (tail_count > 0) {
            const dest = li + m;
            const src = li + rows_replaced;
            if (dest >= src) {
                var t = tail_count;
                while (t > 0) {
                    t -= 1;
                    lens2[dest + t] = lens2[src + t];
                }
            } else {
                var t: usize = 0;
                while (t < tail_count) : (t += 1) {
                    lens2[dest + t] = lens2[src + t];
                }
            }
        }
        @memcpy(lens2[li..][0..m], rows[0..m]);
        if (new_total < self.line_lens.items.len) {
            self.line_lens.items.len = new_total;
        }

        // Refresh block sums from the splice point on.
        try self.rebuildBlockSums(li);
    }

    // ---- queries ----

    pub fn lineCount(self: *const Buffer) usize {
        return self.line_lens.items.len;
    }

    fn lineIndexOf(self: *const Buffer, pos: usize) usize {
        const count = self.line_lens.items.len;
        if (count == 0) return 0;
        var acc: u64 = 0;
        var b: usize = 0;
        while (b < self.block_sums.items.len) : (b += 1) {
            const next = acc + self.block_sums.items[b];
            if (next > pos) break;
            acc = next;
        }
        if (b >= self.block_sums.items.len) return count - 1;
        var line = b * line_block;
        const hi = @min(line + line_block, count);
        while (line < hi and acc + self.line_lens.items[line] <= pos) {
            acc += self.line_lens.items[line];
            line += 1;
        }
        return @min(line, count - 1);
    }

    pub fn byteToLineCol(self: *const Buffer, pos: usize) struct { line: usize, col: usize } {
        const p = @min(pos, self.len);
        const line = self.lineIndexOf(p);
        return .{ .line = line, .col = p - self.lineStart(line) };
    }

    /// Line length excluding the trailing newline, in bytes.
    pub fn lineLenNoNewline(self: *const Buffer, line: usize) usize {
        const l = self.line_lens.items[line];
        const has_nl = line + 1 < self.line_lens.items.len;
        return if (has_nl and l > 0) l - 1 else l;
    }

    pub fn lineColToByte(self: *const Buffer, line: usize, col: usize) usize {
        const l = @min(line, self.lineCount() -| 1);
        const start = self.lineStart(l);
        var pos = start + @min(col, self.lineLenNoNewline(l));
        while (pos > start and pos < self.len and (self.at(pos) & 0xC0) == 0x80) {
            pos -= 1;
        }
        return pos;
    }

    /// Copy line content (no newline) into out. Returns the copied slice.
    pub fn lineSlice(self: *const Buffer, line: usize, out: []u8) []const u8 {
        const start = self.lineStart(line);
        const n = @min(self.lineLenNoNewline(line), out.len);
        var i: usize = 0;
        while (i < n) : (i += 1) out[i] = self.at(start + i);
        return out[0..n];
    }

    /// Copy logical range [start, end) into out. Returns the copied slice.
    /// Line content without the trailing newline; lines longer than `stack`
    /// fall back to a heap copy from the Buffer's own allocator (free
    /// `heap.*` with the same allocator when non-null). The single
    /// stack/heap reader shared by paint, hit-testing and wrap navigation
    /// (architecture review 2026-09-23: paint.lineContentBig and
    /// viewport.wrapLineContent were hand-copied twins).
    pub fn lineContentBig(self: *const Buffer, line: usize, stack: []u8, heap: *?[]u8) []const u8 {
        const need = self.lineLenNoNewline(line);
        if (need <= stack.len) return self.lineSlice(line, stack);
        heap.* = self.allocator.alloc(u8, need) catch return self.lineSlice(line, stack);
        return self.lineSlice(line, heap.*.?);
    }

    /// Read line content (no trailing newline) using a SmallBuf(u8, N) backed by
    /// the Buffer's own allocator so cleanup never mismatches allocators.
    pub fn lineContentInto(self: *const Buffer, line: usize, buf: anytype) []const u8 {
        const need = self.lineLenNoNewline(line);
        const dst = buf.ensureLossy(self.allocator, need);
        return self.lineSlice(line, dst);
    }

    pub fn copyRange(self: *const Buffer, start: usize, end: usize, out: []u8) []u8 {
        const s = @min(start, self.len);
        const e = @min(end, self.len);
        const n = @min(e - s, out.len);
        var i: usize = 0;
        while (i < n) : (i += 1) out[i] = self.at(s + i);
        return out[0..n];
    }

    /// UTF-8 safe prev/next char boundaries.
    /// Byte at a logical position (no bounds check beyond clamp).
    pub fn atByte(self: *const Buffer, pos: usize) u8 {
        if (pos >= self.len) return 0;
        return self.at(pos);
    }

    /// Byte just before a logical position.
    pub fn prevCharSlice(self: *const Buffer, pos: usize) u8 {
        if (pos == 0) return 0;
        const p = self.prevChar(pos);
        return self.at(p);
    }

    pub fn prevChar(self: *const Buffer, pos: usize) usize {
        var p = @min(pos, self.len);
        if (p == 0) return 0;
        p -= 1;
        while (p > 0 and (self.at(p) & 0xC0) == 0x80) p -= 1;
        return p;
    }

    pub fn nextChar(self: *const Buffer, pos: usize) usize {
        var p = @min(pos, self.len);
        if (p >= self.len) return self.len;
        p += 1;
        while (p < self.len and (self.at(p) & 0xC0) == 0x80) p += 1;
        return p;
    }

    /// Decode the UTF-8 codepoint starting at a logical position, reading one
    /// byte at a time (the gap can split a character's bytes, so no slicing).
    /// null at EOF; an invalid sequence yields its lead byte as-is.
    pub fn codepointAt(self: *const Buffer, pos: usize) ?u21 {
        if (pos >= self.len) return null;
        const lead = self.at(pos);
        // utf8ByteSequenceLength takes the LEAD BYTE; CodepointSequenceLength
        // takes a codepoint value (Zig 0.16: U+00E6 -> 2, not 0xE6-as-lead).
        const n = std.unicode.utf8ByteSequenceLength(lead) catch return lead;
        var raw: [4]u8 = undefined;
        var i: usize = 0;
        while (i < n) : (i += 1) {
            if (pos + i >= self.len) return lead;
            raw[i] = self.at(pos + i);
        }
        return std.unicode.utf8Decode(raw[0..n]) catch lead;
    }
};

test "insert and delete" {
    var buf = try Buffer.init(std.testing.allocator, "hello\nworld");
    defer buf.deinit();
    try buf.insert(5, "!\n");
    var out: [64]u8 = undefined;
    const all = buf.copyRange(0, buf.len, &out);
    try std.testing.expectEqualStrings("hello!\n\nworld", all);
    buf.deleteRange(6, 7);
    const all2 = buf.copyRange(0, buf.len, &out);
    try std.testing.expectEqualStrings("hello!\nworld", all2);
    try std.testing.expectEqual(@as(usize, 2), buf.lineCount());
}

test "line index incremental" {
    var buf = try Buffer.init(std.testing.allocator, "abc\ndef\nghi");
    defer buf.deinit();
    try buf.insert(4, "XX\n");
    var out: [64]u8 = undefined;
    _ = buf.copyRange(0, buf.len, &out);
    try std.testing.expectEqual(@as(usize, 4), buf.lineCount());
    const lc = buf.byteToLineCol(9);
    try std.testing.expectEqual(@as(usize, 2), lc.line);
    try std.testing.expectEqual(@as(usize, 2), lc.col);
}

test "multi-line paste and block delete" {
    var buf = try Buffer.init(std.testing.allocator, "aa\nbb\ncc");
    defer buf.deinit();
    try buf.insert(6, "X1\nX2\nX3\n");
    var out: [64]u8 = undefined;
    const all = buf.copyRange(0, buf.len, &out);
    try std.testing.expectEqualStrings("aa\nbb\nX1\nX2\nX3\ncc", all);
    try std.testing.expectEqual(@as(usize, 6), buf.lineCount());
    // delete the pasted block back out ([6,15) = "X1\nX2\nX3\n")
    buf.deleteRange(6, 15);
    const all2 = buf.copyRange(0, buf.len, &out);
    try std.testing.expectEqualStrings("aa\nbb\ncc", all2);
    try std.testing.expectEqual(@as(usize, 3), buf.lineCount());
    // delete across lines entirely (join everything: [2,6) = "\nbb\n")
    buf.deleteRange(2, 6);
    const all3 = buf.copyRange(0, buf.len, &out);
    try std.testing.expectEqualStrings("aacc", all3);
    try std.testing.expectEqual(@as(usize, 1), buf.lineCount());
}

test "newline typing at end of file" {
    var buf = try Buffer.init(std.testing.allocator, "one\ntwo");
    defer buf.deinit();
    try buf.insert(7, "\n");
    try std.testing.expectEqual(@as(usize, 3), buf.lineCount());
    try buf.insert(8, "\n");
    try std.testing.expectEqual(@as(usize, 4), buf.lineCount());
    const lc = buf.byteToLineCol(8);
    try std.testing.expectEqual(@as(usize, 2), lc.line);
}

test "insert at start of multi-line text" {
    const text =
        \\line one
        \\line two
        \\line three
    ;
    var buf = try Buffer.init(std.testing.allocator, text);
    defer buf.deinit();
    try std.testing.expectEqual(@as(usize, 3), buf.lineCount());
    try buf.insert(0, "h");
    try std.testing.expectEqual(@as(usize, 3), buf.lineCount());
    var out: [64]u8 = undefined;
    const all = buf.copyRange(0, buf.len, &out);
    try std.testing.expectEqualStrings("hline one\nline two\nline three", all);
    const lc = buf.byteToLineCol(0);
    try std.testing.expectEqual(@as(usize, 0), lc.line);
    try std.testing.expectEqual(@as(usize, 0), lc.col);
    try buf.insert(12, "ZZ");
    try std.testing.expectEqual(@as(usize, 3), buf.lineCount());
    const all2 = buf.copyRange(0, buf.len, &out);
    try std.testing.expectEqualStrings("hline one\nliZZne two\nline three", all2);
}

test "block sums stay consistent across many edits" {
    var buf = try Buffer.init(std.testing.allocator, "");
    defer buf.deinit();
    // build 700 lines (> 2 blocks) by repeated newline typing at the end
    var i: usize = 0;
    while (i < 700) : (i += 1) {
        try buf.insert(buf.len, "ab\n");
    }
    try std.testing.expectEqual(@as(usize, 701), buf.lineCount());
    // cross-check lineStart against a manual scan for a sample of lines
    var expected: usize = 0;
    for (0..buf.lineCount()) |ln| {
        const st = buf.lineStart(ln);
        try std.testing.expectEqual(expected, st);
        expected += buf.line_lens.items[ln];
    }
    // edit in the middle block
    try buf.insert(buf.lineStart(400), "XY");
    try std.testing.expectEqual(@as(usize, 701), buf.lineCount());
    var expected2: usize = 0;
    for (0..buf.lineCount()) |ln| {
        const st = buf.lineStart(ln);
        try std.testing.expectEqual(expected2, st);
        expected2 += buf.line_lens.items[ln];
    }
    try std.testing.expectEqual(expected2, buf.len);
}

test "a failed replaceAll leaves the buffer fully usable" {
    // Adversarial review r2, P0-7: replaceAll freed the old text BEFORE the
    // new allocation, so an OOM left self.text dangling (and the line index
    // cleared) while every caller's catch {} carried on. After the fix the
    // failed call is a no-op: content, length and line count all intact.
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 100 });
    var buf = try Buffer.init(failing.allocator(), "alpha\nbeta\n");
    defer buf.deinit();
    const lines_before = buf.lineCount();
    const len_before = buf.len;

    failing.fail_index = failing.alloc_index; // the very next allocation (replaceAll's) fails
    try std.testing.expectError(error.OutOfMemory, buf.replaceAll("replacement"));
    try std.testing.expectEqual(lines_before, buf.lineCount());
    try std.testing.expectEqual(len_before, buf.len);
    var out: [16]u8 = undefined;
    try std.testing.expectEqualStrings("alpha\nbeta\n", buf.copyRange(0, buf.len, &out));
    // ...and the buffer still edits afterwards (allocator healthy again).
    failing.fail_index = 100;
    try buf.insert(0, "!");
    var out2: [16]u8 = undefined;
    try std.testing.expectEqualStrings("!alpha\nbeta\n", buf.copyRange(0, buf.len, &out2));
}

test "lineColToByte snaps mid-codepoint columns back to codepoint boundary" {
    var buf = try Buffer.init(std.testing.allocator, "a中文\n\u{1F600}z");
    defer buf.deinit();
    // Line 0: 'a'(0) '中'(1..4) '文'(4..7) '\n'(7)
    try std.testing.expectEqual(@as(usize, 0), buf.lineColToByte(0, 0));
    try std.testing.expectEqual(@as(usize, 1), buf.lineColToByte(0, 1));
    try std.testing.expectEqual(@as(usize, 1), buf.lineColToByte(0, 2)); // mid '中'
    try std.testing.expectEqual(@as(usize, 1), buf.lineColToByte(0, 3)); // mid '中'
    try std.testing.expectEqual(@as(usize, 4), buf.lineColToByte(0, 4));
    try std.testing.expectEqual(@as(usize, 4), buf.lineColToByte(0, 5)); // mid '文'
    try std.testing.expectEqual(@as(usize, 7), buf.lineColToByte(0, 99)); // clamp to before '\n'

    // Line 1: emoji(0..4 at offsets 8..12) 'z'(12)
    try std.testing.expectEqual(@as(usize, 8), buf.lineColToByte(1, 0));
    try std.testing.expectEqual(@as(usize, 8), buf.lineColToByte(1, 3)); // mid emoji
    try std.testing.expectEqual(@as(usize, 12), buf.lineColToByte(1, 4));
    try std.testing.expectEqual(@as(usize, 13), buf.lineColToByte(1, 99)); // EOF
}

test "insert empty string is a no-op without serial bump or notification" {
    var buf = try Buffer.init(std.testing.allocator, "abc");
    defer buf.deinit();
    const serial_before = buf.edit_serial;
    try buf.insert(1, "");
    try std.testing.expectEqual(serial_before, buf.edit_serial);
    try std.testing.expectEqual(@as(usize, 0), buf.notifications.items.len);
    try std.testing.expectEqual(@as(usize, 3), buf.len);
}

test "replaceAll respects gap when finding common prefix and emits signed shrink delta" {
    var buf = try Buffer.init(std.testing.allocator, "abcdef");
    defer buf.deinit();
    // Move the gap to index 2 by inserting and deleting there.
    try buf.insert(2, "XYZ");
    buf.deleteRange(2, 5);
    buf.notifications.clearRetainingCapacity();

    // Common prefix "abcd" crosses the gap at index 2.
    try buf.replaceAll("abcdZZ");
    try std.testing.expectEqual(@as(usize, 1), buf.notifications.items.len);
    try std.testing.expectEqual(@as(usize, 4), buf.notifications.items[0].offset);
    try std.testing.expectEqual(@as(isize, 0), buf.notifications.items[0].delta);

    buf.notifications.clearRetainingCapacity();
    // Shrinking from 6 bytes to 3 bytes must emit signed delta -3 (not 0).
    try buf.replaceAll("ab!");
    try std.testing.expectEqual(@as(usize, 1), buf.notifications.items.len);
    try std.testing.expectEqual(@as(usize, 2), buf.notifications.items[0].offset);
    try std.testing.expectEqual(@as(isize, -3), buf.notifications.items[0].delta);
    try std.testing.expect(buf.notifications.items[0].full_replace);

    buf.notifications.clearRetainingCapacity();
    // Growing from 3 bytes to 7 bytes must emit signed delta +4.
    try buf.replaceAll("ab!1234");
    try std.testing.expectEqual(@as(usize, 1), buf.notifications.items.len);
    try std.testing.expectEqual(@as(usize, 3), buf.notifications.items[0].offset);
    try std.testing.expectEqual(@as(isize, 4), buf.notifications.items[0].delta);
}
