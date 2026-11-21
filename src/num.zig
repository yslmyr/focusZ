//! NaN/Inf/bounds-safe f32 -> integer conversion helpers.
//! Pure leaf utility (depends only on std): avoids @intFromFloat UB/panics on
//! negative, NaN, Inf, or out-of-range float coordinates.
const std = @import("std");

/// Clamp finite `v` into `[minInt(I), maxInt(I)]` using truncation toward zero.
/// Non-finite inputs (NaN, +Inf, -Inf) yield `0`.
pub fn clampInt(comptime I: type, v: f32) I {
    const info = @typeInfo(I).int;
    if (!std.math.isFinite(v)) return 0;

    if (info.signedness == .unsigned) {
        if (v <= 0.0) return 0;
        const hi_exclusive: f32 = comptime std.math.ldexp(@as(f32, 1.0), info.bits);
        if (v >= hi_exclusive) return std.math.maxInt(I);
        return @intFromFloat(v);
    } else {
        const hi_exclusive: f32 = comptime std.math.ldexp(@as(f32, 1.0), info.bits - 1);
        if (v >= hi_exclusive) return std.math.maxInt(I);
        if (v <= -hi_exclusive) return std.math.minInt(I);
        return @intFromFloat(v);
    }
}

/// Convert `v` with `@floor` semantics, safely clamped into `I`.
pub fn floorInt(comptime I: type, v: f32) I {
    if (!std.math.isFinite(v)) return 0;
    return clampInt(I, @floor(v));
}

/// Convert `v` with `@round` semantics, safely clamped into `I`.
pub fn roundInt(comptime I: type, v: f32) I {
    if (!std.math.isFinite(v)) return 0;
    return clampInt(I, @round(v));
}

/// Convert `v` truncated toward zero, clamped to at least `lo` (non-finite -> `lo`).
pub fn clampIntMin(comptime I: type, v: f32, lo: I) I {
    if (!std.math.isFinite(v)) return lo;
    return @max(lo, clampInt(I, v));
}

/// Convert `v` truncated toward zero, clamped to `[lo, hi]` (non-finite -> `lo`).
pub fn clampIntRange(comptime I: type, v: f32, lo: I, hi: I) I {
    std.debug.assert(lo <= hi);
    if (!std.math.isFinite(v)) return lo;
    return @min(hi, @max(lo, clampInt(I, v)));
}

test "clampInt handles NaN, Inf, negatives and upper boundaries across int types" {
    const nan = std.math.nan(f32);
    const pinf = std.math.inf(f32);
    const ninf = -std.math.inf(f32);

    inline for ([_]type{ i32, c_int, c_long }) |T| {
        try std.testing.expectEqual(@as(T, 0), clampInt(T, nan));
        try std.testing.expectEqual(@as(T, 0), clampInt(T, pinf));
        try std.testing.expectEqual(@as(T, 0), clampInt(T, ninf));
        try std.testing.expectEqual(std.math.maxInt(T), clampInt(T, 1e30));
        try std.testing.expectEqual(std.math.maxInt(T), clampInt(T, 2147483648.0));
        try std.testing.expectEqual(@as(T, 2147483520), clampInt(T, 2147483520.0));
        try std.testing.expectEqual(std.math.minInt(T), clampInt(T, -1e30));
        try std.testing.expectEqual(std.math.minInt(T), clampInt(T, -2147483648.0));
        try std.testing.expectEqual(@as(T, -3), clampInt(T, -3.9));
        try std.testing.expectEqual(@as(T, 3), clampInt(T, 3.9));
    }

    try std.testing.expectEqual(@as(u8, 0), clampInt(u8, nan));
    try std.testing.expectEqual(@as(u8, 0), clampInt(u8, -1.0));
    try std.testing.expectEqual(@as(u8, 255), clampInt(u8, 255.9));
    try std.testing.expectEqual(@as(u8, 255), clampInt(u8, 256.0));
    try std.testing.expectEqual(@as(u8, 255), clampInt(u8, 1e30));

    try std.testing.expectEqual(@as(u32, 0), clampInt(u32, -5.0));
    try std.testing.expectEqual(std.math.maxInt(u32), clampInt(u32, 4294967296.0));
    try std.testing.expectEqual(std.math.maxInt(u32), clampInt(u32, 1e30));

    try std.testing.expectEqual(@as(u64, 0), clampInt(u64, -1.0));
    try std.testing.expectEqual(std.math.maxInt(u64), clampInt(u64, 18446744073709551616.0));
    try std.testing.expectEqual(std.math.maxInt(u64), clampInt(u64, 1e30));

    try std.testing.expectEqual(@as(usize, 0), clampInt(usize, -0.5));
    try std.testing.expectEqual(std.math.maxInt(usize), clampInt(usize, 18446744073709551616.0));
}

test "floorInt, roundInt, clampIntMin, clampIntRange edge cases" {
    const nan = std.math.nan(f32);
    const pinf = std.math.inf(f32);

    try std.testing.expectEqual(@as(i32, -4), floorInt(i32, -3.1));
    try std.testing.expectEqual(@as(usize, 0), floorInt(usize, -0.1));
    try std.testing.expectEqual(@as(u8, 255), roundInt(u8, 255.5));
    try std.testing.expectEqual(@as(i32, 0), roundInt(i32, nan));

    try std.testing.expectEqual(@as(i32, 1), clampIntMin(i32, nan, 1));
    try std.testing.expectEqual(@as(i32, 1), clampIntMin(i32, pinf, 1));
    try std.testing.expectEqual(@as(i32, 1), clampIntMin(i32, -10.0, 1));
    try std.testing.expectEqual(@as(i32, 7), clampIntMin(i32, 7.9, 1));

    try std.testing.expectEqual(@as(u32, 10), clampIntRange(u32, nan, 10, 255));
    try std.testing.expectEqual(@as(u32, 10), clampIntRange(u32, -5.0, 10, 255));
    try std.testing.expectEqual(@as(u32, 255), clampIntRange(u32, 999.0, 10, 255));
    try std.testing.expectEqual(@as(u32, 128), clampIntRange(u32, 128.7, 10, 255));
}
