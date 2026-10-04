//! Compile-time fixture construction without array multiplication.
pub fn repeatBytes(comptime bytes: []const u8, comptime count: usize) *const [bytes.len * count:0]u8 {
    const repeated = comptime blk: {
        @setEvalBranchQuota(count + 1000);
        var result: [bytes.len * count:0]u8 = @splat(0);
        for (0..count) |i| {
            @memcpy(result[i * bytes.len ..][0..bytes.len], bytes);
        }
        break :blk result;
    };
    return &repeated;
}
