//! FNV-1a 64 (architecture review 2026-09-26, B2): the strip cache keys
//! (paint.zig, u8 content) and the measure cache (render/text.zig, u16
//! units) each rolled their own copy of the same constants. One
//! implementation, generic over the unit width.
const std = @import("std");

pub fn fnv1a(comptime T: type, data: []const T) u64 {
    var h: u64 = 0xcbf29ce484222325;
    for (data) |x| {
        h ^= @as(u64, x);
        h *%= 0x100000001b3;
    }
    return h;
}

test "fnv1a matches the historical constants" {
    // Same values the two inlined loops produced (spot-checked via the
    // strip cache hitting across a rebuild, kept here so a constants typo
    // cannot silently invalidate every cached strip).
    try std.testing.expectEqual(@as(u64, 0xcbf29ce484222325), fnv1a(u8, ""));
    const h1 = fnv1a(u8, "a");
    try std.testing.expectEqual(@as(u64, 0xaf63dc4c8601ec8c), h1);
    try std.testing.expect(h1 != fnv1a(u8, "b"));
    try std.testing.expectEqual(fnv1a(u16, &[_]u16{'a'}), h1); // unit width only changes chunking
    try std.testing.expect(fnv1a(u16, &[_]u16{ 0x100, 'a' }) != fnv1a(u16, &[_]u16{ 'a', 0x100 }));
}
