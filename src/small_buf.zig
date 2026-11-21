//! Stack-first scratch buffer with self-owned heap fallback.
//! Pure leaf utility (depends only on std): carries the Allocator that
//! allocated `heap` so deinit() and growth never mismatch allocators.
const std = @import("std");

pub fn SmallBuf(comptime T: type, comptime N: usize) type {
    return struct {
        const Self = @This();

        stack: [N]T = undefined,
        heap: ?[]T = null,
        heap_alloc: ?std.mem.Allocator = null,

        /// Ensure writable backing slice of length `need`. Reuses `stack` when
        /// `need <= N`, reuses an existing `heap` buffer when large enough, or
        /// allocates from `alloc` (freeing any smaller previous heap buffer via
        /// the allocator that created it).
        pub fn ensure(self: *Self, alloc: std.mem.Allocator, need: usize) ![]T {
            if (need <= N) return self.stack[0..need];
            if (self.heap) |h| {
                if (h.len >= need) return h[0..need];
                const new_h = try alloc.alloc(T, need);
                self.heap_alloc.?.free(h);
                self.heap = new_h;
                self.heap_alloc = alloc;
                return new_h[0..need];
            }
            const new_h = try alloc.alloc(T, need);
            self.heap = new_h;
            self.heap_alloc = alloc;
            return new_h[0..need];
        }

        /// Best-effort variant: falls back to a truncated stack slice on OOM.
        pub fn ensureLossy(self: *Self, alloc: std.mem.Allocator, need: usize) []T {
            return self.ensure(alloc, need) catch self.stack[0..@min(need, N)];
        }

        pub fn deinit(self: *Self) void {
            if (self.heap) |h| {
                self.heap_alloc.?.free(h);
                self.heap = null;
                self.heap_alloc = null;
            }
        }
    };
}

test "SmallBuf stack path avoids heap allocation" {
    var sb: SmallBuf(u8, 16) = .{};
    defer sb.deinit();

    const s = try sb.ensure(std.testing.failing_allocator, 10);
    try std.testing.expectEqual(@as(usize, 10), s.len);
    try std.testing.expectEqual(@as(?[]u8, null), sb.heap);
}

test "SmallBuf heap promotion, reuse and growth" {
    var sb: SmallBuf(u8, 8) = .{};
    defer sb.deinit();

    const a = try sb.ensure(std.testing.allocator, 16);
    try std.testing.expectEqual(@as(usize, 16), a.len);
    const first_ptr = sb.heap.?.ptr;

    const b = try sb.ensure(std.testing.allocator, 12);
    try std.testing.expectEqual(@as(usize, 12), b.len);
    try std.testing.expectEqual(first_ptr, sb.heap.?.ptr);

    const c = try sb.ensure(std.testing.allocator, 32);
    try std.testing.expectEqual(@as(usize, 32), c.len);
    try std.testing.expectEqual(@as(usize, 32), sb.heap.?.len);
}

test "SmallBuf ensureLossy OOM fallback returns stack capacity" {
    var sb: SmallBuf(u8, 8) = .{};
    defer sb.deinit();

    const s = sb.ensureLossy(std.testing.failing_allocator, 64);
    try std.testing.expectEqual(@as(usize, 8), s.len);
    try std.testing.expectEqual(@as(?[]u8, null), sb.heap);
}

test "SmallBuf deinit and growth free with owning allocator" {
    var gpa_a: std.heap.DebugAllocator(.{}) = .init;
    defer std.debug.assert(gpa_a.deinit() == .ok);
    var gpa_b: std.heap.DebugAllocator(.{}) = .init;
    defer std.debug.assert(gpa_b.deinit() == .ok);

    var sb: SmallBuf(u32, 4) = .{};
    defer sb.deinit();

    const s1 = try sb.ensure(gpa_a.allocator(), 10);
    s1[0] = 42;
    const s2 = try sb.ensure(gpa_b.allocator(), 20);
    s2[0] = 99;
}
