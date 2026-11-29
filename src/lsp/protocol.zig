//! LSP wire-protocol helpers (pure logic — no OS, no threads): the
//! Content-Length frame splitter, the file URI codec and the UTF-8 ↔
//! UTF-16 position math. Everything here is unit-testable in isolation;
//! the client (client.zig) owns process/thread state.
//!
//! Position math matters: LSP counts `character` in UTF-16 code units
//! (the spec's default; typescript-language-server follows it), while
//! focusZ's buffer walks UTF-8 bytes. Diagnostic INCOMING positions are
//! converted with the document text at hand; requests we send (hover)
//! convert the caret the other way.
const std = @import("std");

// ---- Content-Length framing ----

/// Incremental frame splitter: feed raw pipe bytes, take complete JSON
/// bodies out one at a time. Tolerates extra headers (Content-Type),
/// partial headers, partial bodies and several messages in one read (the
/// LSP-Pascal library's regex-splitter semantics, without the regex).
/// Consumed bytes are compacted lazily on the NEXT feed, so each returned
/// body stays valid until then.
pub const FrameSplitter = struct {
    buf: std.ArrayListUnmanaged(u8) = .empty,
    cursor: usize = 0, // bytes of `buf` already handed out

    pub fn deinit(self: *FrameSplitter, alloc: std.mem.Allocator) void {
        self.buf.deinit(alloc);
    }

    /// Feed bytes; returns one complete body at a time until null. The
    /// returned slice points into the internal buffer and is valid until
    /// the NEXT `feed` call (feed compacts the consumed prefix).
    pub fn feed(self: *FrameSplitter, alloc: std.mem.Allocator, bytes: []const u8) !?[]const u8 {
        if (self.cursor > 0) {
            const rest = self.buf.items[self.cursor..];
            std.mem.copyForwards(u8, self.buf.allocatedSlice()[0..rest.len], rest);
            self.buf.items.len = rest.len;
            self.cursor = 0;
        }
        if (bytes.len > 0) try self.buf.appendSlice(alloc, bytes);
        return self.next();
    }

    fn next(self: *FrameSplitter) ?[]const u8 {
        const data = self.buf.items;
        const base = self.cursor;
        const live = data[base..];
        const term = std.mem.indexOf(u8, live, "\r\n\r\n") orelse {
            // Header not complete yet. Guard against a garbage stream that
            // never sends a terminator (prose on stdout): drop everything.
            if (live.len > 64 * 1024) {
                self.buf.clearRetainingCapacity();
                self.cursor = 0;
            }
            return null;
        };
        var content_len: ?usize = null;
        var hit = std.mem.splitSequence(u8, live[0..term], "\r\n");
        while (hit.next()) |line| {
            const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
            const name = std.mem.trim(u8, line[0..colon], " \t");
            if (std.ascii.eqlIgnoreCase(name, "Content-Length")) {
                const val = std.mem.trim(u8, line[colon + 1 ..], " \t");
                content_len = std.fmt.parseUnsigned(usize, val, 10) catch null;
            }
        }
        const body_start = term + 4;
        const cl = content_len orelse {
            // Complete header block without a length: unrecoverable desync.
            return self.desync();
        };
        // Sanity cap (review): a corrupt/hostile Content-Length near
        // usize max would overflow body_start + cl and slice out of
        // bounds. 64MB is ~1000x the largest real LSP message we expect.
        if (cl > 64 * 1024 * 1024) return self.desync();
        if (live.len < body_start + cl) return null; // body still streaming in
        const body = live[body_start .. body_start + cl];
        self.cursor = base + body_start + cl;
        return body;
    }

    /// Unrecoverable desync (no length / insane length): resynchronize by
    /// dropping everything up to the NEXT plausible header start — either
    /// "Content-Length:" occurring in the remainder, or the whole buffer
    /// when none is left. Dropping only the header block (the old fix)
    /// left its body bytes glued to the next header ("xContent-Length: 2"
    /// parsed as one line, the good message lost); dropping the whole
    /// buffer (the intermediate fix) ate a good message that shared the
    /// same read. The search keeps everything from the next header on.
    fn desync(self: *FrameSplitter) ?[]const u8 {
        const data = self.buf.items;
        const header_end = @min(self.cursor + 2, data.len); // past this bad header's ":" so a re-find cannot land on itself
        if (std.mem.indexOfPos(u8, data, header_end, "Content-Length:")) |at| {
            const rest = data[at..];
            std.mem.copyForwards(u8, self.buf.allocatedSlice()[0..rest.len], rest);
            self.buf.items.len = rest.len;
        } else {
            self.buf.clearRetainingCapacity();
        }
        self.cursor = 0;
        return null;
    }
};

// ---- file URI codec (local: file:///D:/dir/file.ts; UNC: file://host/share/file.ts) ----

/// `D:\dir\a b.ts` -> `file:///D:/dir/a%20b.ts`,
/// `\\host\share\a b.ts` -> `file://host/share/a%20b.ts` (into `out`, NUL-free).
pub fn pathToUri(path: []const u8, out: []u8) ?[]const u8 {
    var n: usize = 0;
    const put = struct {
        fn f(o: []u8, i: *usize, b: []const u8) bool {
            if (i.* + b.len > o.len) return false;
            @memcpy(o[i.*..][0..b.len], b);
            i.* += b.len;
            return true;
        }
    }.f;

    var rest = path;
    var is_unc = false;
    if (rest.len >= 4 and (rest[0] == '\\' or rest[0] == '/') and (rest[1] == '\\' or rest[1] == '/') and rest[2] == '?' and (rest[3] == '\\' or rest[3] == '/')) {
        const after_ext = rest[4..];
        if (after_ext.len >= 4 and std.ascii.eqlIgnoreCase(after_ext[0..3], "UNC") and (after_ext[3] == '\\' or after_ext[3] == '/')) {
            is_unc = true;
            rest = after_ext[4..];
        } else {
            rest = after_ext;
        }
    } else if (rest.len >= 2 and (rest[0] == '\\' or rest[0] == '/') and (rest[1] == '\\' or rest[1] == '/')) {
        is_unc = true;
        rest = rest[2..];
    }

    if (is_unc) {
        var skip: usize = 0;
        while (skip < rest.len and (rest[skip] == '\\' or rest[skip] == '/')) : (skip += 1) {}
        rest = rest[skip..];
        if (rest.len == 0) return null;
        if (!put(out, &n, "file://")) return null;
    } else {
        if (!put(out, &n, "file:///")) return null;
    }

    const hex_digits = "0123456789ABCDEF";
    for (rest) |c| {
        // Unreserved chars go through; everything else percent-encodes
        // (upper hex, UTF-8 bytes pass individually — they are all >0x7F
        // and encode to %XX each, which is exactly RFC 3986 for UTF-8).
        // Windows separators normalize to '/' (RFC 8089); the drive colon
        // stays literal (file:///D:/ is the standard form TS LSP expects).
        if (c == '\\') {
            if (!put(out, &n, "/")) return null;
            continue;
        }
        const unreserved = (c >= 'A' and c <= 'Z') or (c >= 'a' and c <= 'z') or
            (c >= '0' and c <= '9') or c == '-' or c == '.' or c == '_' or c == '~' or
            c == ':' or c == '/';
        if (unreserved) {
            if (!put(out, &n, &[_]u8{c})) return null;
        } else {
            const hex = [3]u8{ '%', hex_digits[c >> 4], hex_digits[c & 0x0F] };
            if (!put(out, &n, &hex)) return null;
        }
    }
    return out[0..n];
}

/// `file:///D:/dir/a%20b.ts` -> `D:\dir\a b.ts`,
/// `file://host/share/a%20b.ts` -> `\\host\share\a b.ts` (into `out`).
pub fn uriToPath(uri: []const u8, out: []u8) ?[]const u8 {
    const scheme = "file://";
    if (!std.mem.startsWith(u8, uri, scheme)) return null;
    const after_scheme = uri[scheme.len..];
    if (after_scheme.len == 0) return null;

    var is_unc = false;
    var body: []const u8 = after_scheme;
    if (after_scheme[0] == '/') {
        if (after_scheme.len >= 2 and after_scheme[1] == '/') {
            // RFC 8089 4-slash (or 5-slash) UNC URI form: file:////host/share/path
            var skip: usize = 2;
            while (skip < after_scheme.len and after_scheme[skip] == '/') : (skip += 1) {}
            if (skip >= after_scheme.len) return null;
            is_unc = true;
            body = after_scheme[skip..];
        } else {
            body = after_scheme[1..];
        }
    } else if (after_scheme.len >= "localhost/".len and std.ascii.eqlIgnoreCase(after_scheme[0.."localhost/".len], "localhost/")) {
        body = after_scheme["localhost/".len..];
    } else {
        // RFC 8089 non-local authority: file://host/share/path -> \\host\share\path
        is_unc = true;
        body = after_scheme;
    }

    var n: usize = 0;
    if (is_unc) {
        if (out.len < 2) return null;
        out[0] = '\\';
        out[1] = '\\';
        n = 2;
    }
    var i: usize = 0;
    while (i < body.len) {
        const c = body[i];
        if (n >= out.len) return null;
        if (c == '%') {
            if (i + 3 > body.len) return null;
            const v = std.fmt.parseUnsigned(u8, body[i + 1 .. i + 3], 16) catch return null;
            out[n] = v;
            n += 1;
            i += 3;
        } else {
            out[n] = if (c == '/') '\\' else c;
            n += 1;
            i += 1;
        }
    }
    return out[0..n];
}

// ---- UTF-8 bytes <-> UTF-16 code units (within ONE line) ----

/// Byte offset of (line_start + `units` UTF-16 code units) in a line's
/// UTF-8 bytes. Runs past the line end clamp to it (servers sometimes
/// report the column after a trailing newline).
pub fn utf16UnitsToByte(line: []const u8, units: usize) usize {
    var unit: usize = 0;
    var byte: usize = 0;
    while (byte < line.len) {
        if (unit >= units) break;
        const seq_len: usize = std.unicode.utf8ByteSequenceLength(line[byte]) catch 1;
        if (byte + seq_len > line.len) break;
        // A code point above BMP costs two UTF-16 units.
        const cp_len: usize = if (seq_len == 4) 2 else 1;
        if (unit + cp_len > units) break; // asked to stop mid-surrogate: clamp
        unit += cp_len;
        byte += seq_len;
    }
    return byte;
}

/// UTF-16 unit count of a UTF-8 slice (inverse of the above).
pub fn byteToUtf16Units(s: []const u8) usize {
    var unit: usize = 0;
    var byte: usize = 0;
    while (byte < s.len) {
        const seq_len: usize = std.unicode.utf8ByteSequenceLength(s[byte]) catch 1;
        if (byte + seq_len > s.len) {
            unit += 1;
            break;
        }
        unit += if (seq_len == 4) 2 else 1;
        byte += seq_len;
    }
    return unit;
}

test "frame splitter: header, split reads, multiple messages, extra headers" {
    const t = std.testing;
    var sp: FrameSplitter = .{};
    defer sp.deinit(t.allocator);

    // Partial header then rest.
    try t.expectEqual(@as(?[]const u8, null), try sp.feed(t.allocator, "Content-Len"));
    try t.expectEqual(@as(?[]const u8, null), try sp.feed(t.allocator, "gth: 7\r\nContent-Type: application/vscode-jsonrpc; charset=utf-8\r\n\r\n{\"a\":1"));
    const m1 = try sp.feed(t.allocator, "}");
    try t.expectEqualStrings("{\"a\":1}", m1.?);

    // Two messages arriving in ONE read: the first feed returns the first
    // body, the next call (no new bytes) returns the second.
    const two = "Content-Length: 2\r\n\r\n{}Content-Length: 3\r\n\r\n[2]";
    const first = try sp.feed(t.allocator, two);
    try t.expectEqualStrings("{}", first.?);
    const second = try sp.feed(t.allocator, "");
    try t.expectEqualStrings("[2]", second.?);
    try t.expectEqual(@as(?[]const u8, null), try sp.feed(t.allocator, ""));
}

test "frame splitter: hostile content-length is dropped, stream recovers" {
    const t = std.testing;
    var sp: FrameSplitter = .{};
    defer sp.deinit(t.allocator);
    // A corrupt huge length must not slice out of bounds; the block is
    // dropped and the NEXT complete message still parses.
    const bad = "Content-Length: 18446744073709551615\r\n\r\nx";
    try t.expectEqual(@as(?[]const u8, null), try sp.feed(t.allocator, bad));
    const m = try sp.feed(t.allocator, "Content-Length: 2\r\n\r\nok");
    try t.expectEqualStrings("ok", m.?);
    // A header block without any Content-Length: dropped, and the GOOD
    // message that shared the same read resurfaces on the next drain
    // (desync recovery never resurrects bytes within the same call).
    const nolength = "X-Note: hi\r\n\r\nContent-Length: 2\r\n\r\nhi";
    try t.expectEqual(@as(?[]const u8, null), try sp.feed(t.allocator, nolength));
    const m2 = try sp.feed(t.allocator, "");
    try t.expectEqualStrings("hi", m2.?);
}

test "uri codec round-trips windows paths with spaces and CJK" {
    const t = std.testing;
    var ubuf: [512]u8 = undefined;
    var pbuf: [512]u8 = undefined;
    const path = "D:\\proj\\a b\\中文\\x.ts";
    const uri = pathToUri(path, &ubuf).?;
    try t.expectEqualStrings("file:///D:/proj/a%20b/%E4%B8%AD%E6%96%87/x.ts", uri);
    try t.expectEqualStrings(path, uriToPath(uri, &pbuf).?);
}

test "P2-17: uri codec round-trips UNC and extended-length Windows paths" {
    const t = std.testing;
    var ubuf: [512]u8 = undefined;
    var pbuf: [512]u8 = undefined;

    // Standard UNC path: \\host\share\path -> file://host/share/path (NOT file://///)
    const unc = "\\\\host\\share\\dir\\a b\\中文\\x.ts";
    const unc_uri = pathToUri(unc, &ubuf).?;
    try t.expectEqualStrings("file://host/share/dir/a%20b/%E4%B8%AD%E6%96%87/x.ts", unc_uri);
    try t.expectEqualStrings(unc, uriToPath(unc_uri, &pbuf).?);

    // Extended-length UNC prefix: \\?\UNC\host\share\path -> file://host/share/path
    const ext_unc_uri = pathToUri("\\\\?\\UNC\\server\\vol\\src\\app.ts", &ubuf).?;
    try t.expectEqualStrings("file://server/vol/src/app.ts", ext_unc_uri);
    try t.expectEqualStrings("\\\\server\\vol\\src\\app.ts", uriToPath(ext_unc_uri, &pbuf).?);

    // Extended-length local path: \\?\D:\dir\x.ts -> file:///D:/dir/x.ts
    const ext_local_uri = pathToUri("\\\\?\\D:\\dir\\x.ts", &ubuf).?;
    try t.expectEqualStrings("file:///D:/dir/x.ts", ext_local_uri);
    try t.expectEqualStrings("D:\\dir\\x.ts", uriToPath(ext_local_uri, &pbuf).?);

    // RFC 8089 4-slash UNC URI and localhost authority also decode cleanly.
    try t.expectEqualStrings("\\\\host\\share\\x.ts", uriToPath("file:////host/share/x.ts", &pbuf).?);
    try t.expectEqualStrings("D:\\proj\\x.ts", uriToPath("file://localhost/D:/proj/x.ts", &pbuf).?);

    // Degenerate / non-file URIs rejected.
    try t.expectEqual(@as(?[]const u8, null), pathToUri("\\\\", &ubuf));
    try t.expectEqual(@as(?[]const u8, null), uriToPath("file://", &pbuf));
    try t.expectEqual(@as(?[]const u8, null), uriToPath("http://host/share/x.ts", &pbuf));
}

test "utf16 position math: ascii, CJK, emoji, clamping" {
    const t = std.testing;
    const line = "a中😀z"; // bytes: 1 + 3 + 4 + 1 = 9; units: 1 + 1 + 2 + 1 = 5
    try t.expectEqual(@as(usize, 0), utf16UnitsToByte(line, 0));
    try t.expectEqual(@as(usize, 1), utf16UnitsToByte(line, 1)); // after 'a' -> before 中
    try t.expectEqual(@as(usize, 4), utf16UnitsToByte(line, 2)); // after 中 -> before emoji
    try t.expectEqual(@as(usize, 8), utf16UnitsToByte(line, 4)); // after emoji
    try t.expectEqual(@as(usize, 9), utf16UnitsToByte(line, 5)); // after z
    try t.expectEqual(@as(usize, 9), utf16UnitsToByte(line, 99)); // clamp
    try t.expectEqual(@as(usize, 4), utf16UnitsToByte(line, 3)); // mid-surrogate: clamps to before the emoji (byte 4)
    try t.expectEqual(@as(usize, 5), byteToUtf16Units(line));
    try t.expectEqual(@as(usize, 2), byteToUtf16Units(line[0..4])); // a中

    // Truncated multi-byte UTF-8 never overshoots slice length
    const trunc = &[_]u8{ 'a', 0xE4, 0xB8 };
    try t.expectEqual(@as(usize, 1), utf16UnitsToByte(trunc, 5));
    try t.expectEqual(@as(usize, 2), byteToUtf16Units(trunc));
}
