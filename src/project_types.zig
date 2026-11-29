//! Pure project-registry data types (Wave 2 DAG decoupling): zero business
//! imports so `app.zig` can embed `ProjectRegistry` without pulling
//! `projects.zig` (and its 6 service imports) into SCC #1.
const std = @import("std");
const Allocator = std.mem.Allocator;

pub const ProjectEntry = struct {
    name: []u8,
    root: []u8,
    open_files: std.ArrayList([]u8) = .empty,
    active_file: usize = 0,

    pub fn deinit(self: *ProjectEntry, alloc: Allocator) void {
        if (self.name.len > 0) alloc.free(self.name);
        if (self.root.len > 0) alloc.free(self.root);
        for (self.open_files.items) |f| alloc.free(f);
        self.open_files.deinit(alloc);
        self.* = .{ .name = &.{}, .root = &.{} };
    }
};

pub const ProjectRegistry = struct {
    items: std.ArrayList(ProjectEntry) = .empty,
    active_idx: ?usize = null,

    pub fn deinit(self: *ProjectRegistry, alloc: Allocator) void {
        for (self.items.items) |*it| it.deinit(alloc);
        self.items.deinit(alloc);
        self.* = .{};
    }
};
