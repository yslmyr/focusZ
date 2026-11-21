// WM_CHAR delivers non-BMP characters (emoji, CJK ext) as TWO UTF-16
// messages: a high surrogate followed by a low surrogate. This combiner
// buffers the high half until the low half arrives, then emits the full
// codepoint as UTF-8.
const std = @import("std");

/// UTF-8 -> NUL-terminated UTF-16, erroring instead of truncating
/// (architecture review 2026-09-26, B4). The two-line
/// `utf8ToUtf16Le + buf[n] = 0` boilerplate this replaces had two hazards:
/// the NUL write went out of bounds on an exactly-full conversion, and
/// std's utf8ToUtf16Le does NOT bounds-check its output slice at all (an
/// over-long input wrote past the buffer). Counts the units first, so an
/// over-long string fails BEFORE any write; returns the string length.
pub fn toUtf16Z(buf: []u16, s: []const u8) !usize {
    if (!std.unicode.utf8ValidateSlice(s)) return error.InvalidUtf8;
    var units: usize = 0;
    var it = std.unicode.Utf8Iterator{ .bytes = s, .i = 0 };
    while (it.nextCodepoint()) |cp| units += if (cp < 0x10000) @as(usize, 1) else 2;
    if (units + 1 > buf.len) return error.NoSpaceLeft;
    const n = try std.unicode.utf8ToUtf16Le(buf, s);
    buf[n] = 0;
    return n;
}

/// Iterate UTF-8 codepoints lossily without panicking on malformed byte
/// sequences: invalid bytes/sequences emit U+FFFD and advance by 1 byte.
pub fn nextCodepointLossy(bytes: []const u8, i: *usize) ?u21 {
    if (i.* >= bytes.len) return null;
    const b0 = bytes[i.*];
    if (b0 < 0x80) {
        i.* += 1;
        return b0;
    }
    const seq_len = std.unicode.utf8ByteSequenceLength(b0) catch {
        i.* += 1;
        return 0xFFFD;
    };
    if (i.* + seq_len <= bytes.len) {
        if (std.unicode.utf8Decode(bytes[i.* .. i.* + seq_len])) |cp| {
            i.* += seq_len;
            return cp;
        } else |_| {
            // Best-effort: malformed UTF-8 sequence falls through to emit U+FFFD and advance 1 byte.
        }
    }
    i.* += 1;
    return 0xFFFD;
}

/// Longest prefix of `text` no longer than `cap` bytes that stops cleanly on a
/// UTF-8 codepoint boundary (never leaves a truncated multi-byte tail).
pub fn truncateUtf8(text: []const u8, cap: usize) usize {
    var n = @min(text.len, cap);
    if (n < text.len) {
        while (n > 0 and (text[n] & 0xC0) == 0x80) n -= 1;
    }
    return n;
}

fn decodeNextUtf16(src: []const u16, i: *usize) u21 {
    var cp: u21 = src[i.*];
    i.* += 1;
    if (cp >= 0xD800 and cp <= 0xDBFF) {
        if (i.* < src.len and src[i.*] >= 0xDC00 and src[i.*] <= 0xDFFF) {
            cp = 0x10000 + ((@as(u21, cp - 0xD800) << 10) | (src[i.*] - 0xDC00));
            i.* += 1;
        } else {
            cp = 0xFFFD;
        }
    } else if (cp >= 0xDC00 and cp <= 0xDFFF) {
        cp = 0xFFFD;
    }
    return cp;
}

/// Capacity-checked UTF-16LE -> UTF-8 conversion with surrogate-pair merging
/// and lone-surrogate replacement (U+FFFD). Checks destination room before
/// writing each codepoint, returning error.NoSpaceLeft instead of overflowing.
pub fn utf16LeToUtf8Bounded(out: []u8, src: []const u16) error{NoSpaceLeft}!usize {
    var pos: usize = 0;
    var i: usize = 0;
    while (i < src.len) {
        const cp = decodeNextUtf16(src, &i);
        const need: usize = std.unicode.utf8CodepointSequenceLength(cp) catch 3;
        if (pos + need > out.len) return error.NoSpaceLeft;
        pos += encodeOrFffd(cp, out[pos..]);
    }
    return pos;
}

/// Two-pass exact-length UTF-16LE -> UTF-8 heap conversion. Avoids over-allocating
/// and shrinking into sub-slices so Debug/SafeAllocator frees always match.
pub fn utf16LeToUtf8AllocExact(alloc: std.mem.Allocator, src: []const u16) ![]u8 {
    var total_bytes: usize = 0;
    var i: usize = 0;
    while (i < src.len) {
        const cp = decodeNextUtf16(src, &i);
        total_bytes += std.unicode.utf8CodepointSequenceLength(cp) catch 3;
    }
    const out = try alloc.alloc(u8, total_bytes);
    _ = utf16LeToUtf8Bounded(out, src) catch unreachable;
    return out;
}

test "toUtf16Z errors before clobbering and always terminates" {
    var buf: [4]u16 = undefined;
    const n = try toUtf16Z(&buf, "ab");
    try std.testing.expectEqual(@as(usize, 2), n);
    try std.testing.expectEqual(@as(u16, 0), buf[2]);
    // exactly full: NUL still fits
    const n2 = try toUtf16Z(&buf, "abc");
    try std.testing.expectEqual(@as(usize, 3), n2);
    try std.testing.expectEqual(@as(u16, 0), buf[3]);
    // one unit over: rejected whole, nothing written
    buf = @splat(0xAA);
    try std.testing.expectError(error.NoSpaceLeft, toUtf16Z(&buf, "\u{1F600}xy"));
    try std.testing.expectEqual(@as(u16, 0xAA), buf[0]); // untouched
    // multi-byte content round-trips
    var big: [8]u16 = undefined;
    const n3 = try toUtf16Z(&big, "\u{1F600}");
    try std.testing.expectEqual(@as(usize, 2), n3);
    try std.testing.expectEqual(@as(u16, 0), big[2]);
}

/// Encode one codepoint as UTF-8; surrogate halves and other invalid
/// codepoints become U+FFFD so the "text is valid UTF-8" invariant can never
/// break. `out` must have room for 3 bytes (4 for astral). Returns bytes
/// written (0 only when out is too small even for U+FFFD).
///
/// This replaces the old `utf8Encode(...) catch 1` idiom, which on invalid
/// input advanced the write pointer WITHOUT writing any byte — feeding
/// uninitialized memory into buffers and paths (/N1 root cause).
pub fn encodeOrFffd(cp: u21, out: []u8) usize {
    const c: u21 = if (cp >= 0xD800 and cp <= 0xDFFF) 0xFFFD else if (cp > 0x10FFFF) 0xFFFD else cp;
    if (std.unicode.utf8Encode(c, out)) |n| {
        return n;
    } else |_| {
        if (out.len >= 3) {
            out[0] = 0xEF;
            out[1] = 0xBF;
            out[2] = 0xBD;
            return 3;
        }
        return 0;
    }
}

pub const SurrogateCombiner = struct {
    pending_high: u16 = 0,

    /// Feed one WM_CHAR code unit. Returns the UTF-8 bytes of a complete
    /// codepoint, or null while waiting for the second half of a pair
    /// (or when a stray surrogate is dropped).
    pub fn feed(self: *SurrogateCombiner, cp: u16, out: *[4]u8) ?[]const u8 {
        if (cp >= 0xD800 and cp <= 0xDBFF) { // high surrogate: wait
            self.pending_high = cp;
            return null;
        }
        if (cp >= 0xDC00 and cp <= 0xDFFF) { // low surrogate: combine
            const high = self.pending_high;
            self.pending_high = 0;
            if (high == 0) return null; // stray low surrogate: drop
            const v: u21 = 0x10000 + ((@as(u21, high - 0xD800) << 10) | (cp - 0xDC00));
            const n = std.unicode.utf8Encode(v, out) catch return null;
            return out[0..n];
        }
        self.pending_high = 0;
        // An interrupted pair can leave a lone high surrogate here — emit
        // U+FFFD instead of advancing with no bytes written.
        const n = encodeOrFffd(cp, out);
        return out[0..n];
    }
};

test "surrogate pair combines to 4-byte UTF-8" {
    var c = SurrogateCombiner{};
    var out: [4]u8 = undefined;
    // U+1F600 (grinning face) = D83D DE00
    try std.testing.expectEqual(@as(?[]const u8, null), c.feed(0xD83D, &out));
    const s = c.feed(0xDE00, &out).?;
    try std.testing.expectEqual(@as(usize, 4), s.len);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0xF0, 0x9F, 0x98, 0x80 }, s);
}

test "BMP char passes through directly" {
    var c = SurrogateCombiner{};
    var out: [4]u8 = undefined;
    const s = c.feed(0xE9, &out).?; // e-acute
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0xC3, 0xA9 }, s);
}

test "stray low surrogate is dropped" {
    var c = SurrogateCombiner{};
    var out: [4]u8 = undefined;
    try std.testing.expectEqual(@as(?[]const u8, null), c.feed(0xDE00, &out));
    // combiner still usable afterwards
    const s = c.feed('a', &out).?;
    try std.testing.expectEqualStrings("a", s);
}

test "aborted pair resets on next BMP char" {
    var c = SurrogateCombiner{};
    var out: [4]u8 = undefined;
    _ = c.feed(0xD83D, &out); // high, then a BMP char interrupts
    const s = c.feed('x', &out).?;
    try std.testing.expectEqualStrings("x", s);
    // a following lone low surrogate must not combine with the stale high
    try std.testing.expectEqual(@as(?[]const u8, null), c.feed(0xDE00, &out));
}

test "encodeOrFffd: surrogate half becomes U+FFFD, never zero bytes" {
    var out: [4]u8 = undefined;
    const n = encodeOrFffd(0xD800, &out);
    try std.testing.expectEqual(@as(usize, 3), n);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0xEF, 0xBF, 0xBD }, out[0..n]);
    // valid codepoints encode normally
    try std.testing.expectEqual(@as(usize, 1), encodeOrFffd('a', &out));
    try std.testing.expectEqual(@as(usize, 4), encodeOrFffd(0x1F600, &out));
}

test "toUtf16Z rejects invalid UTF-8 without modifying buffer" {
    var buf: [8]u16 = @splat(0xBEEF);
    try std.testing.expectError(error.InvalidUtf8, toUtf16Z(&buf, &[_]u8{ 'a', 0xFF, 'b' }));
    try std.testing.expectEqual(@as(u16, 0xBEEF), buf[0]);
}

test "nextCodepointLossy decodes valid and invalid sequences without panicking" {
    const data = "a中\u{1F600}" ++ &[_]u8{ 0x80, 0xFF, 0xE4, 0xB8 } ++ "z";
    var i: usize = 0;
    try std.testing.expectEqual(@as(?u21, 'a'), nextCodepointLossy(data, &i));
    try std.testing.expectEqual(@as(?u21, '中'), nextCodepointLossy(data, &i));
    try std.testing.expectEqual(@as(?u21, 0x1F600), nextCodepointLossy(data, &i));
    try std.testing.expectEqual(@as(?u21, 0xFFFD), nextCodepointLossy(data, &i));
    try std.testing.expectEqual(@as(?u21, 0xFFFD), nextCodepointLossy(data, &i));
    try std.testing.expectEqual(@as(?u21, 0xFFFD), nextCodepointLossy(data, &i));
    try std.testing.expectEqual(@as(?u21, 0xFFFD), nextCodepointLossy(data, &i));
    try std.testing.expectEqual(@as(?u21, 'z'), nextCodepointLossy(data, &i));
    try std.testing.expectEqual(@as(?u21, null), nextCodepointLossy(data, &i));
}

test "truncateUtf8 stops on codepoint boundaries" {
    const s = "a中\u{1F600}"; // 1 + 3 + 4 = 8 bytes
    try std.testing.expectEqual(@as(usize, 0), truncateUtf8(s, 0));
    try std.testing.expectEqual(@as(usize, 1), truncateUtf8(s, 1));
    try std.testing.expectEqual(@as(usize, 1), truncateUtf8(s, 2));
    try std.testing.expectEqual(@as(usize, 1), truncateUtf8(s, 3));
    try std.testing.expectEqual(@as(usize, 4), truncateUtf8(s, 4));
    try std.testing.expectEqual(@as(usize, 4), truncateUtf8(s, 7));
    try std.testing.expectEqual(@as(usize, 8), truncateUtf8(s, 8));
    try std.testing.expectEqual(@as(usize, 8), truncateUtf8(s, 100));
}

test "utf16LeToUtf8Bounded checks capacity and avoids overflow" {
    const cjk = [_]u16{ 0x4E2D, 0x6587 }; // 6 UTF-8 bytes
    var exact: [6]u8 = undefined;
    const n = try utf16LeToUtf8Bounded(&exact, &cjk);
    try std.testing.expectEqualStrings("中文", exact[0..n]);

    var too_small: [5]u8 = @splat(0xAA);
    try std.testing.expectError(error.NoSpaceLeft, utf16LeToUtf8Bounded(&too_small, &cjk));
    // Must not overflow 5th byte; first 3 bytes may have been written for first cp, 4th/5th untouched for second cp
    try std.testing.expectEqual(@as(u8, 0xAA), too_small[4]);

    const pair = [_]u16{ 'x', 0xD83D, 0xDE00, 0xD800 }; // x + U+1F600 + U+FFFD = 1 + 4 + 3 = 8 bytes
    var out: [8]u8 = undefined;
    const pn = try utf16LeToUtf8Bounded(&out, &pair);
    try std.testing.expectEqual(@as(usize, 8), pn);
    try std.testing.expect(std.unicode.utf8ValidateSlice(out[0..pn]));
}

test "utf16LeToUtf8AllocExact produces exact allocations" {
    const a = std.testing.allocator;
    const e = try utf16LeToUtf8AllocExact(a, &.{});
    defer a.free(e);
    try std.testing.expectEqual(@as(usize, 0), e.len);

    const s = try utf16LeToUtf8AllocExact(a, &[_]u16{ 'a', 0x4E2D, 0xD83D, 0xDE00, 0xDC00 });
    defer a.free(s);
    try std.testing.expectEqualStrings("a中\u{1F600}\u{FFFD}", s);
}
