//! Shared single-line input-field editing (architecture review 2026-09-26,
//! B3): the overlay's in-window fields and the palette window's input line
//! had grown identical backspace/paste/insert loops that had already
//! drifted once (the replace field forgot to reset its list selection).
//! One implementation; the byte buffers and lengths stay with the hosts,
//! who keep their own refresh callbacks (live search, theme preview).
//!
//! Pure bottom layer: no imports beyond std, no App, no windows.
const std = @import("std");

/// Delete the last UTF-8 character (never splits a multi-byte char).
pub fn backspace(buf: []const u8, len: *usize) void {
    if (len.* == 0) return;
    var p = len.* - 1;
    while (p > 0 and (buf[p] & 0xC0) == 0x80) p -= 1; // skip continuation bytes
    len.* = p;
}

/// Insert one already-encoded UTF-8 character; false when the field is
/// full (whole code point or nothing).
pub fn insert(buf: []u8, len: *usize, s: []const u8) bool {
    if (len.* + s.len >= buf.len) return false;
    @memcpy(buf[len.*..][0..s.len], s);
    len.* += s.len;
    return true;
}

/// Paste text into the field: CR is dropped and LF becomes a space
/// (single-line semantics — a multi-line copy must not wedge the pattern
/// with bytes the typing path never produces). Each code point is accepted
/// whole or skipped: the `len + need` guard reserves the full sequence
/// before the first byte is written, so a multi-byte character is never
/// truncated into invalid UTF-8 at the capacity edge.
pub fn pasteBytes(buf: []u8, len: *usize, text: []const u8) void {
    if (buf.len == 0) return;
    var i: usize = 0;
    while (i < text.len) {
        const ch = text[i];
        if (ch == '\r') {
            i += 1;
            continue;
        }
        if (ch == '\n') {
            if (len.* + 1 >= buf.len) break;
            buf[len.*] = ' ';
            len.* += 1;
            i += 1;
            continue;
        }
        const seq_len = std.unicode.utf8ByteSequenceLength(ch) catch {
            i += 1;
            continue;
        };
        if (i + seq_len > text.len or !std.unicode.utf8ValidateSlice(text[i .. i + seq_len])) {
            i += 1;
            continue;
        }
        if (len.* + seq_len >= buf.len) break;
        @memcpy(buf[len.* .. len.* + seq_len], text[i .. i + seq_len]);
        len.* += seq_len;
        i += seq_len;
    }
}

test "field backspace steps over whole UTF-8 chars" {
    var buf: [16]u8 = undefined;
    var len: usize = 0;
    try std.testing.expect(insert(&buf, &len, "中"));
    try std.testing.expect(insert(&buf, &len, "a"));
    try std.testing.expectEqualStrings("中a", buf[0..len]);
    backspace(&buf, &len);
    try std.testing.expectEqualStrings("中", buf[0..len]);
    backspace(&buf, &len);
    try std.testing.expectEqual(@as(usize, 0), len);
    backspace(&buf, &len); // empty: no-op
    try std.testing.expectEqual(@as(usize, 0), len);
}

test "field paste takes whole code points at the capacity edge" {
    var buf: [5]u8 = undefined;
    var len: usize = 0;
    pasteBytes(&buf, &len, "ab");
    pasteBytes(&buf, &len, "中"); // 2 + 3 >= 5: the code point is rejected WHOLE
    try std.testing.expectEqualStrings("ab", buf[0..len]);
    // CRLF collapses into the LF's space
    pasteBytes(&buf, &len, "\r\nx");
    try std.testing.expectEqualStrings("ab x", buf[0..len]);
    // past capacity: stops cleanly, never splits a char
    pasteBytes(&buf, &len, "cdefg");
    try std.testing.expectEqual(@as(usize, 4), len);
    try std.testing.expect(std.unicode.utf8ValidateSlice(buf[0..len]));

    // stray/malformed UTF-8 bytes are skipped while valid codepoints still land
    var buf2: [12]u8 = undefined;
    var len2: usize = 0;
    pasteBytes(&buf2, &len2, &[_]u8{ 0x80, 0xFF, 'h', 0xE4, 0xB8, 'i' } ++ "中");
    try std.testing.expectEqualStrings("hi中", buf2[0..len2]);
    try std.testing.expect(std.unicode.utf8ValidateSlice(buf2[0..len2]));
}
