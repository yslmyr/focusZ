//! Project registry and workspace switching (`focused.projects`).
//!
//! Each registered project maps a display name + normalized directory root to
//! its remembered open-file session. Registry order is most-recently-used
//! (MRU); switching saves the current project's open files, closes clean
//! buffers while keeping unsaved ones, reloads `focus-config`, refreshes the
//! file finder list, and restores the target project's remembered files.
const std = @import("std");
const Allocator = std.mem.Allocator;

const app_mod = @import("app.zig");
const App = app_mod.App;
const project_types = @import("project_types.zig");
const platform = @import("platform/mod.zig");
const wchar = @import("wchar.zig");
const file_io = @import("file_io.zig");
const editor_manager = @import("editor_manager.zig");
const search = @import("search.zig");
const i18n = @import("i18n.zig");
const palette = @import("palette.zig");

pub const registry_filename = "focused.projects";

pub const ProjectEntry = project_types.ProjectEntry;
pub const ProjectRegistry = project_types.ProjectRegistry;

fn isDriveRoot(p: []const u8) bool {
    return p.len == 3 and std.ascii.isAlphabetic(p[0]) and p[1] == ':' and p[2] == '\\';
}

fn isUncPrefix(p: []const u8) bool {
    return p.len >= 2 and (p[0] == '\\' or p[0] == '/') and (p[1] == '\\' or p[1] == '/');
}

/// Normalize a Windows directory path: trim whitespace, strip `\\?\` prefix
/// (preserving UNC), normalize `/` -> `\`, collapse duplicate internal
/// slashes, expand `X:` -> `X:\`, and strip trailing `\` unless drive root.
pub fn normalizeDirPath(alloc: Allocator, raw: []const u8) ![]u8 {
    var s = std.mem.trim(u8, raw, " \t\r\n");
    if (s.len == 0) return error.EmptyPath;

    var unc_from_ext = false;
    if (s.len >= 4 and (s[0] == '\\' or s[0] == '/') and (s[1] == '\\' or s[1] == '/') and s[2] == '?' and (s[3] == '\\' or s[3] == '/')) {
        const rest = s[4..];
        if (rest.len >= 4 and std.ascii.eqlIgnoreCase(rest[0..3], "UNC") and (rest[3] == '\\' or rest[3] == '/')) {
            s = rest[4..];
            unc_from_ext = true;
        } else {
            s = rest;
        }
    }
    if (s.len == 0) return error.EmptyPath;

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);

    if (unc_from_ext or isUncPrefix(s)) {
        try out.appendSlice(alloc, "\\\\");
        var i: usize = 0;
        while (i < s.len and (s[i] == '\\' or s[i] == '/')) : (i += 1) {}
        s = s[i..];
    }

    var prev_slash = false;
    for (s) |ch| {
        const c: u8 = if (ch == '/') '\\' else ch;
        if (c == '\\') {
            if (!prev_slash) {
                try out.append(alloc, '\\');
                prev_slash = true;
            }
        } else {
            try out.append(alloc, c);
            prev_slash = false;
        }
    }

    if (out.items.len == 2 and std.ascii.isAlphabetic(out.items[0]) and out.items[1] == ':') {
        try out.append(alloc, '\\');
    } else {
        while (out.items.len > 1 and out.items[out.items.len - 1] == '\\' and !isDriveRoot(out.items)) {
            if (out.items.len == 2 and out.items[0] == '\\' and out.items[1] == '\\') break;
            _ = out.pop();
        }
    }

    if (out.items.len == 0) return error.EmptyPath;
    return out.toOwnedSlice(alloc);
}

fn normalizeFilePath(alloc: Allocator, raw: []const u8) ![]u8 {
    var s = std.mem.trim(u8, raw, " \t\r\n");
    if (s.len == 0) return error.EmptyPath;
    if (s.len >= 4 and (s[0] == '\\' or s[0] == '/') and (s[1] == '\\' or s[1] == '/') and s[2] == '?' and (s[3] == '\\' or s[3] == '/')) {
        const rest = s[4..];
        if (rest.len >= 4 and std.ascii.eqlIgnoreCase(rest[0..3], "UNC") and (rest[3] == '\\' or rest[3] == '/')) {
            const out = try alloc.alloc(u8, rest.len - 2);
            out[0] = '\\';
            out[1] = '\\';
            for (rest[4..], 2..) |ch, idx| out[idx] = if (ch == '/') '\\' else ch;
            return out;
        }
        s = rest;
    }
    const out = try alloc.dupe(u8, s);
    for (out) |*ch| {
        if (ch.* == '/') ch.* = '\\';
    }
    return out;
}

fn utf16UnitUpper(u: u16) u16 {
    if (u >= 'a' and u <= 'z') return u - 32;
    if (u >= 0xE0 and u <= 0xFE and u != 0xF7) return u - 32;
    return u;
}

fn stripForCompare(raw: []const u8, buf: []u8) []const u8 {
    var s = std.mem.trim(u8, raw, " \t\r\n");
    if (s.len == 0) return s;

    var unc = false;
    if (s.len >= 4 and (s[0] == '\\' or s[0] == '/') and (s[1] == '\\' or s[1] == '/') and s[2] == '?' and (s[3] == '\\' or s[3] == '/')) {
        const rest = s[4..];
        if (rest.len >= 4 and std.ascii.eqlIgnoreCase(rest[0..3], "UNC") and (rest[3] == '\\' or rest[3] == '/')) {
            s = rest[4..];
            unc = true;
        } else {
            s = rest;
        }
    }
    if (!unc and isUncPrefix(s)) {
        unc = true;
    }
    if (unc) {
        var k: usize = 0;
        while (k < s.len and (s[k] == '\\' or s[k] == '/')) : (k += 1) {}
        s = s[k..];
    }

    var out_len: usize = 0;
    if (unc) {
        if (buf.len < 2) return s;
        buf[0] = '\\';
        buf[1] = '\\';
        out_len = 2;
    }
    var prev_slash = false;
    for (s) |ch| {
        const c: u8 = if (ch == '/') '\\' else ch;
        if (c == '\\') {
            if (prev_slash) continue;
            prev_slash = true;
        } else {
            prev_slash = false;
        }
        if (out_len >= buf.len) return s;
        buf[out_len] = c;
        out_len += 1;
    }

    if (!unc and out_len == 2 and std.ascii.isAlphabetic(buf[0]) and buf[1] == ':') {
        if (out_len < buf.len) {
            buf[out_len] = '\\';
            out_len += 1;
        }
    } else {
        while (out_len > 1 and buf[out_len - 1] == '\\') {
            if (!unc and out_len == 3 and std.ascii.isAlphabetic(buf[0]) and buf[1] == ':') break;
            if (unc and out_len == 2) break;
            out_len -= 1;
        }
    }
    return buf[0..out_len];
}

/// Case-insensitive NTFS-aware path equality (`/` and `\` equivalent, ignores
/// `\\?\` / `\\?\UNC\`, consecutive slashes, and non-root trailing separators).
/// Also handles case-folding names.
pub fn pathsEqualIgnoreCase(a_path: []const u8, b_path: []const u8) bool {
    var ba: [2048]u8 = undefined;
    var bb: [2048]u8 = undefined;
    const sa = stripForCompare(a_path, &ba);
    const sb = stripForCompare(b_path, &bb);
    var wa: [1024:0]u16 = undefined;
    var wb: [1024:0]u16 = undefined;
    const la = wchar.toUtf16Z(wa[0..], sa) catch return std.ascii.eqlIgnoreCase(sa, sb);
    const lb = wchar.toUtf16Z(wb[0..], sb) catch return std.ascii.eqlIgnoreCase(sa, sb);
    if (la != lb) return false;
    for (wa[0..la], wb[0..lb]) |ua0, ub0| {
        if (utf16UnitUpper(ua0) != utf16UnitUpper(ub0)) return false;
    }
    return true;
}

/// True when `path` equals `root` or resides strictly beneath `root` (respecting
/// directory separator boundaries so `D:\proj2\a.zig` is NOT under `D:\proj`).
pub fn isPathUnderRoot(path: []const u8, root: []const u8) bool {
    var bp: [2048]u8 = undefined;
    var br: [2048]u8 = undefined;
    const sp = stripForCompare(path, &bp);
    const sr = stripForCompare(root, &br);
    if (sr.len == 0 or sp.len < sr.len) return false;

    var wp: [1024:0]u16 = undefined;
    var wr: [1024:0]u16 = undefined;
    const lp = wchar.toUtf16Z(wp[0..], sp) catch {
        if (!std.ascii.eqlIgnoreCase(sp[0..sr.len], sr)) return false;
        if (sp.len == sr.len) return true;
        return sr[sr.len - 1] == '\\' or sp[sr.len] == '\\';
    };
    const lr = wchar.toUtf16Z(wr[0..], sr) catch {
        if (!std.ascii.eqlIgnoreCase(sp[0..sr.len], sr)) return false;
        if (sp.len == sr.len) return true;
        return sr[sr.len - 1] == '\\' or sp[sr.len] == '\\';
    };
    if (lr == 0 or lp < lr) return false;
    for (wp[0..lr], wr[0..lr]) |up, ur| {
        if (utf16UnitUpper(up) != utf16UnitUpper(ur)) return false;
    }
    if (lp == lr) return true;
    return wr[lr - 1] == '\\' or wp[lr] == '\\';
}

fn nameExists(reg: *const ProjectRegistry, candidate: []const u8) bool {
    for (reg.items.items) |it| {
        if (pathsEqualIgnoreCase(it.name, candidate)) return true;
    }
    return false;
}

/// Generate a collision-free project name from `norm_root`.
/// Uses the folder basename when unique; otherwise disambiguates with
/// `basename (parent)` and numeric suffixes if still needed.
pub fn makeUniqueName(alloc: Allocator, reg: *const ProjectRegistry, norm_root: []const u8) ![]u8 {
    const base0 = std.fs.path.basename(norm_root);
    const base = if (base0.len > 0) base0 else norm_root;
    if (!nameExists(reg, base)) return alloc.dupe(u8, base);

    const parent_dir = std.fs.path.dirname(norm_root);
    const parent_base = if (parent_dir) |pd| std.fs.path.basename(pd) else "";

    var buf: [512]u8 = undefined;
    if (parent_base.len > 0) {
        const with_parent = std.fmt.bufPrint(&buf, "{s} ({s})", .{ base, parent_base }) catch "";
        if (with_parent.len > 0 and !nameExists(reg, with_parent)) {
            return alloc.dupe(u8, with_parent);
        }
        var n: usize = 2;
        while (n < 1000) : (n += 1) {
            const numbered = std.fmt.bufPrint(&buf, "{s} ({s}) {d}", .{ base, parent_base, n }) catch break;
            if (!nameExists(reg, numbered)) return alloc.dupe(u8, numbered);
        }
    }

    var n: usize = 2;
    while (n < 1000) : (n += 1) {
        const numbered = std.fmt.bufPrint(&buf, "{s} ({d})", .{ base, n }) catch break;
        if (!nameExists(reg, numbered)) return alloc.dupe(u8, numbered);
    }
    return alloc.dupe(u8, norm_root);
}

pub fn findByRoot(reg: *const ProjectRegistry, root: []const u8) ?usize {
    for (reg.items.items, 0..) |it, i| {
        if (pathsEqualIgnoreCase(it.root, root)) return i;
    }
    return null;
}

pub fn activeProjectName(a: *const App) ?[]const u8 {
    if (a.projects.active_idx) |idx| {
        if (idx < a.projects.items.items.len) return a.projects.items.items[idx].name;
    }
    if (a.layout.project_root) |pr| {
        const base = std.fs.path.basename(pr);
        return if (base.len > 0) base else pr;
    }
    return null;
}

pub fn moveToFront(reg: *ProjectRegistry, idx: usize) void {
    if (idx >= reg.items.items.len or idx == 0) return;
    const moved = reg.items.orderedRemove(idx);
    reg.items.insertAssumeCapacity(0, moved);
    if (reg.active_idx) |ai| {
        if (ai == idx) {
            reg.active_idx = 0;
        } else if (ai < idx) {
            reg.active_idx = ai + 1;
        }
    }
}

pub fn registerOrTouch(alloc: Allocator, reg: *ProjectRegistry, raw_root: []const u8) !struct { idx: usize, added: bool } {
    const norm = try normalizeDirPath(alloc, raw_root);
    if (findByRoot(reg, norm)) |existing| {
        alloc.free(norm);
        return .{ .idx = existing, .added = false };
    }
    errdefer alloc.free(norm);

    const name = try makeUniqueName(alloc, reg, norm);
    errdefer alloc.free(name);

    try reg.items.insert(alloc, 0, .{
        .name = name,
        .root = norm,
    });
    if (reg.active_idx) |ai| reg.active_idx = ai + 1;
    return .{ .idx = 0, .added = true };
}

pub fn registryFilePath(alloc: Allocator) ![]u8 {
    var exe_dir_buf: [1024 * 3]u8 = undefined;
    if (platform.exeDirPath(&exe_dir_buf)) |dir| {
        return std.fs.path.join(alloc, &.{ dir, registry_filename });
    }
    return alloc.dupe(u8, registry_filename);
}

const PendingProject = struct {
    name: ?[]u8 = null,
    root: ?[]u8 = null,
    active: usize = 0,
    files: std.ArrayList([]u8) = .empty,

    fn deinit(self: *PendingProject, alloc: Allocator) void {
        if (self.name) |n| alloc.free(n);
        if (self.root) |r| alloc.free(r);
        for (self.files.items) |f| alloc.free(f);
        self.files.deinit(alloc);
        self.* = .{};
    }
};

fn flushPending(alloc: Allocator, reg: *ProjectRegistry, pending: *PendingProject) !void {
    defer pending.deinit(alloc);
    const raw_root = pending.root orelse return;
    const norm = normalizeDirPath(alloc, raw_root) catch return;
    if (findByRoot(reg, norm) != null) {
        alloc.free(norm);
        return;
    }
    errdefer alloc.free(norm);

    try reg.items.ensureUnusedCapacity(alloc, 1);

    const name = if (pending.name) |pn| blk: {
        const trimmed = std.mem.trim(u8, pn, " \t\r\n");
        if (trimmed.len > 0) {
            const duped = try alloc.dupe(u8, trimmed);
            break :blk duped;
        }
        break :blk try makeUniqueName(alloc, reg, norm);
    } else try makeUniqueName(alloc, reg, norm);
    errdefer alloc.free(name);

    var entry = ProjectEntry{
        .name = name,
        .root = norm,
        .open_files = pending.files,
        .active_file = 0,
    };
    pending.files = .empty;
    if (entry.open_files.items.len > 0) {
        entry.active_file = @min(pending.active, entry.open_files.items.len - 1);
    }
    reg.items.appendAssumeCapacity(entry);
}

pub fn parseRegistry(alloc: Allocator, content: []const u8, reg: *ProjectRegistry) !void {
    var pending: PendingProject = .{};
    defer pending.deinit(alloc);
    var in_project = false;

    var it = std.mem.splitScalar(u8, content, '\n');
    while (it.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;

        if (std.mem.eql(u8, line, "[project]")) {
            if (in_project) try flushPending(alloc, reg, &pending);
            in_project = true;
            continue;
        }
        if (!in_project) continue;

        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        const key = std.mem.trim(u8, line[0..colon], " \t");
        const val = std.mem.trim(u8, line[colon + 1 ..], " \t");
        if (val.len == 0) continue;

        if (std.mem.eql(u8, key, "name")) {
            const owned = try alloc.dupe(u8, val);
            if (pending.name) |old| alloc.free(old);
            pending.name = owned;
        } else if (std.mem.eql(u8, key, "root")) {
            const owned = try alloc.dupe(u8, val);
            if (pending.root) |old| alloc.free(old);
            pending.root = owned;
        } else if (std.mem.eql(u8, key, "active")) {
            pending.active = std.fmt.parseUnsigned(usize, val, 10) catch 0;
        } else if (std.mem.eql(u8, key, "file")) {
            const owned = normalizeFilePath(alloc, val) catch continue;
            var dup = false;
            for (pending.files.items) |existing| {
                if (pathsEqualIgnoreCase(existing, owned)) {
                    dup = true;
                    break;
                }
            }
            if (dup) {
                alloc.free(owned);
            } else {
                pending.files.append(alloc, owned) catch |err| {
                    alloc.free(owned);
                    return err;
                };
            }
        }
    }
    if (in_project) try flushPending(alloc, reg, &pending);
}

pub fn serializeRegistry(alloc: Allocator, reg: *const ProjectRegistry) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);

    try out.appendSlice(alloc, "# focusZ projects registry\n");
    for (reg.items.items) |entry| {
        try out.appendSlice(alloc, "\n[project]\n");
        try out.appendSlice(alloc, "name: ");
        try out.appendSlice(alloc, entry.name);
        try out.append(alloc, '\n');
        try out.appendSlice(alloc, "root: ");
        try out.appendSlice(alloc, entry.root);
        try out.append(alloc, '\n');
        if (entry.open_files.items.len > 0) {
            var abuf: [32]u8 = undefined;
            const aline = std.fmt.bufPrint(&abuf, "active: {d}\n", .{@min(entry.active_file, entry.open_files.items.len - 1)}) catch "";
            try out.appendSlice(alloc, aline);
            for (entry.open_files.items) |fp| {
                try out.appendSlice(alloc, "file: ");
                try out.appendSlice(alloc, fp);
                try out.append(alloc, '\n');
            }
        }
    }
    return out.toOwnedSlice(alloc);
}

pub fn loadRegistry(a: *App) void {
    const alloc = a.allocator;
    const path = registryFilePath(alloc) catch return;
    defer alloc.free(path);

    var wbuf: [1024:0]u16 = @splat(0);
    _ = wchar.toUtf16Z(wbuf[0..], path) catch return;
    const content = file_io.loadFile(alloc, @ptrCast(&wbuf)) catch return;
    defer alloc.free(content);

    var fresh: ProjectRegistry = .{};
    parseRegistry(alloc, content, &fresh) catch |err| {
        fresh.deinit(alloc);
        platform.trace("projects parseRegistry failed: {}", .{err});
        return;
    };
    a.projects.deinit(alloc);
    a.projects = fresh;
}

pub fn saveRegistry(a: *App) void {
    const alloc = a.allocator;
    const bytes = serializeRegistry(alloc, &a.projects) catch |err| {
        platform.trace("projects serializeRegistry failed: {}", .{err});
        return;
    };
    defer alloc.free(bytes);

    const path = registryFilePath(alloc) catch return;
    defer alloc.free(path);
    var wbuf: [1024:0]u16 = @splat(0);
    _ = wchar.toUtf16Z(wbuf[0..], path) catch return;
    _ = platform.writeSmallFileAtomic(@ptrCast(&wbuf), bytes);
}

fn dirExistsOnDisk(dir: []const u8) bool {
    var wbuf: [1024:0]u16 = @splat(0);
    _ = wchar.toUtf16Z(wbuf[0..], dir) catch return false;
    return platform.isDirectory(@ptrCast(&wbuf));
}

pub fn captureCurrentSession(a: *App) void {
    const idx = a.projects.active_idx orelse return;
    if (idx >= a.projects.items.items.len) return;
    const alloc = a.allocator;
    const entry = &a.projects.items.items[idx];

    var files: std.ArrayList([]u8) = .empty;
    var active_idx: usize = 0;
    const active_slot_path: ?[]const u8 = if (a.workspace.active < a.workspace.slots.items.len)
        a.workspace.slots.items[a.workspace.active].path
    else
        null;

    for (a.workspace.slots.items) |slot| {
        const sp = slot.path orelse continue;
        const norm = normalizeFilePath(alloc, sp) catch continue;
        // P2-9: only record files belonging under this project's root so
        // retained dirty buffers from a previous project never pollute the
        // target project's saved session.
        if (!isPathUnderRoot(norm, entry.root)) {
            alloc.free(norm);
            continue;
        }
        var dup = false;
        for (files.items) |existing| {
            if (pathsEqualIgnoreCase(existing, norm)) {
                dup = true;
                break;
            }
        }
        if (dup) {
            alloc.free(norm);
            continue;
        }
        if (active_slot_path) |ap| {
            if (pathsEqualIgnoreCase(ap, norm)) active_idx = files.items.len;
        }
        files.append(alloc, norm) catch {
            alloc.free(norm);
            break;
        };
    }

    for (entry.open_files.items) |f| alloc.free(f);
    entry.open_files.deinit(alloc);
    entry.open_files = files;
    entry.active_file = if (entry.open_files.items.len > 0) @min(active_idx, entry.open_files.items.len - 1) else 0;
}

fn isEmptyPlaceholder(slot: app_mod.BufferSlot) bool {
    return slot.path == null and !slot.editor.dirty and slot.buffer.len == 0;
}

/// Close all clean buffers before switching/closing a project while preserving
/// dirty buffers. Returns true when at least one dirty buffer remains open.
pub fn closeCleanBuffersForSwitch(a: *App) bool {
    editor_manager.joinAsyncLoad(a);
    app_mod.closeOverlay(a);
    @import("lsp/manager.zig").closeCompletion(a, a.window.hwnd);

    while (true) {
        if (a.workspace.slots.items.len == 0) break;
        if (a.workspace.slots.items.len == 1) {
            const slot0 = a.workspace.slots.items[0];
            if (!slot0.editor.dirty and !isEmptyPlaceholder(slot0)) {
                a.workspace.active = 0;
                editor_manager.closeBuffer(a, a.window.hwnd);
            }
            break;
        }
        var closed = false;
        for (a.workspace.slots.items, 0..) |slot, i| {
            if (!slot.editor.dirty) {
                a.workspace.active = i;
                editor_manager.closeBuffer(a, a.window.hwnd);
                closed = true;
                break;
            }
        }
        if (!closed) break;
    }

    for (a.workspace.slots.items) |slot| {
        if (slot.editor.dirty) return true;
    }
    return false;
}

fn applyProjectRootState(a: *App, root: ?[]const u8) void {
    const alloc = a.allocator;
    if (a.layout.project_root) |old| alloc.free(old);
    a.layout.project_root = if (root) |r| (alloc.dupe(u8, r) catch null) else null;

    @import("config.zig").loadConfig(a);
    @import("lsp/manager.zig").onProjectSwitch(a);
    search.freeSearchCache(a);
    search.startRefreshFileListAsync(a, true);
}

fn switchToProjectInner(a: *App, raw_root: []const u8, auto_open_finder: bool, custom_added_toast: bool) void {
    const alloc = a.allocator;
    const norm = normalizeDirPath(alloc, raw_root) catch return;
    defer alloc.free(norm);

    if (!dirExistsOnDisk(norm)) {
        var msg: [256]u8 = undefined;
        a.notify.push(i18n.bufFmt(&msg, .n_project_dir_missing, .{norm}));
        return;
    }

    const idx = findByRoot(&a.projects, norm) orelse blk: {
        const res = registerOrTouch(alloc, &a.projects, norm) catch |err| {
            platform.trace("switchToProject registerOrTouch failed: {}", .{err});
            a.notify.push(i18n.t(.n_op_failed));
            return;
        };
        break :blk res.idx;
    };

    if (a.projects.active_idx != null and a.projects.active_idx.? == idx) {
        moveToFront(&a.projects, idx);
        a.projects.active_idx = 0;
        applyProjectRootState(a, a.projects.items.items[0].root);
        saveRegistry(a);
        editor_manager.updateTitle(a, a.window.hwnd);
        app_mod.invalidate(a, a.window.hwnd);
        var msg: [160]u8 = undefined;
        a.notify.push(i18n.bufFmt(&msg, .n_project_switched, .{a.projects.items.items[0].name}));
        return;
    }

    captureCurrentSession(a);
    const kept_dirty = closeCleanBuffersForSwitch(a);

    moveToFront(&a.projects, idx);
    a.projects.active_idx = 0;

    const active_root = a.projects.items.items[0].root;
    applyProjectRootState(a, active_root);

    const had_placeholder = (a.workspace.slots.items.len == 1 and isEmptyPlaceholder(a.workspace.slots.items[0]));
    var opened_count: usize = 0;
    var async_pending = false;
    const saved_active_file = a.projects.items.items[0].active_file;
    var target_active_path: ?[]const u8 = null;
    if (saved_active_file < a.projects.items.items[0].open_files.items.len) {
        target_active_path = a.projects.items.items[0].open_files.items[saved_active_file];
    }

    for (a.projects.items.items[0].open_files.items) |fp| {
        const prev_slots = a.workspace.slots.items.len;
        const had_loader = a.loader.thread != null;
        editor_manager.openFile(a, fp) catch |err| {
            platform.trace("switchToProject openFile '{s}' failed: {}", .{ fp, err });
            continue;
        };
        if (a.workspace.slots.items.len > prev_slots) {
            opened_count += 1;
        } else if (!had_loader and a.loader.thread != null) {
            // P2-4: large file started async load; do not count as synchronously
            // opened or prematurely delete the empty placeholder slot.
            async_pending = true;
        } else {
            for (a.workspace.slots.items) |slot| {
                if (slot.path) |sp| {
                    if (pathsEqualIgnoreCase(sp, fp)) {
                        opened_count += 1;
                        break;
                    }
                }
            }
        }
    }

    if (opened_count > 0 and had_placeholder and a.workspace.slots.items.len > 1 and isEmptyPlaceholder(a.workspace.slots.items[0])) {
        a.workspace.active = 0;
        editor_manager.closeBuffer(a, a.window.hwnd);
    }

    if (target_active_path) |tp| {
        for (a.workspace.slots.items, 0..) |slot, si| {
            if (slot.path) |sp| {
                if (pathsEqualIgnoreCase(sp, tp)) {
                    editor_manager.activateBuffer(a, si);
                    break;
                }
            }
        }
    } else if (a.workspace.slots.items.len > 0) {
        editor_manager.activateBuffer(a, @min(a.workspace.active, a.workspace.slots.items.len - 1));
    }

    saveRegistry(a);
    editor_manager.saveSession(a);
    editor_manager.updateTitle(a, a.window.hwnd);
    app_mod.invalidate(a, a.window.hwnd);

    var msg: [160]u8 = undefined;
    if (kept_dirty) {
        a.notify.push(i18n.t(.n_project_dirty_kept));
    } else if (custom_added_toast) {
        a.notify.push(i18n.bufFmt(&msg, .n_project_added, .{a.projects.items.items[0].name}));
    } else {
        a.notify.push(i18n.bufFmt(&msg, .n_project_switched, .{a.projects.items.items[0].name}));
    }

    if (auto_open_finder and opened_count == 0 and !async_pending and a.window.hwnd != null) {
        a.palette.file_list = a.search.file_list;
        a.palette.file_list_root = a.search.file_list_root;
        a.palette.files_loading = a.search.indexing;
        a.palette.open(.files);
    }
}

pub fn switchToProject(a: *App, raw_root: []const u8, auto_open_finder: bool) void {
    switchToProjectInner(a, raw_root, auto_open_finder, false);
}

pub fn addProjectByPath(a: *App, raw_root: []const u8, auto_open_finder: bool) void {
    const alloc = a.allocator;
    const norm = normalizeDirPath(alloc, raw_root) catch return;
    defer alloc.free(norm);

    if (!dirExistsOnDisk(norm)) {
        var msg: [256]u8 = undefined;
        a.notify.push(i18n.bufFmt(&msg, .n_project_dir_missing, .{norm}));
        return;
    }

    const res = registerOrTouch(alloc, &a.projects, norm) catch |err| {
        platform.trace("addProjectByPath registerOrTouch failed: {}", .{err});
        a.notify.push(i18n.t(.n_op_failed));
        return;
    };
    saveRegistry(a);
    switchToProjectInner(a, norm, auto_open_finder, res.added);
}

pub fn addProjectInteractive(a: *App) void {
    const picked = blk: {
        // P2-12: defer async slot-mutating Win32 messages while the nested
        // modal folder-picker message loop is running.
        a.window.in_modal_dialog = true;
        defer a.window.in_modal_dialog = false;
        break :blk platform.pickFolderDialog(a.allocator, a.window.hwnd, i18n.t(.dlg_pick_project_dir));
    } orelse return;
    defer a.allocator.free(picked);
    addProjectByPath(a, picked, true);
}

fn copyProjectNameTruncated(dst: []u8, src: []const u8) []const u8 {
    const ncopy = wchar.truncateUtf8(src, dst.len);
    @memcpy(dst[0..ncopy], src[0..ncopy]);
    return dst[0..ncopy];
}

pub fn deleteProjectByPath(a: *App, raw_root: []const u8) void {
    const alloc = a.allocator;
    const norm = normalizeDirPath(alloc, raw_root) catch return;
    defer alloc.free(norm);

    const idx = findByRoot(&a.projects, norm) orelse return;
    var name_buf: [128]u8 = undefined;
    const deleted_name = copyProjectNameTruncated(&name_buf, a.projects.items.items[idx].name);

    const was_active = (a.projects.active_idx != null and a.projects.active_idx.? == idx);
    a.projects.items.items[idx].deinit(alloc);
    _ = a.projects.items.orderedRemove(idx);

    if (was_active) {
        a.projects.active_idx = null;
        applyProjectRootState(a, null);
        editor_manager.updateTitle(a, a.window.hwnd);
        app_mod.invalidate(a, a.window.hwnd);
    } else if (a.projects.active_idx) |ai| {
        if (ai > idx) a.projects.active_idx = ai - 1;
    }

    saveRegistry(a);
    editor_manager.saveSession(a);

    var msg: [192]u8 = undefined;
    a.notify.push(i18n.bufFmt(&msg, .n_project_deleted, .{deleted_name}));
}

pub fn closeActiveProject(a: *App) void {
    const closed_name_src = activeProjectName(a) orelse {
        a.notify.push(i18n.t(.n_project_no_active));
        return;
    };
    var name_buf: [128]u8 = undefined;
    const closed_name = copyProjectNameTruncated(&name_buf, closed_name_src);

    captureCurrentSession(a);
    saveRegistry(a);
    _ = closeCleanBuffersForSwitch(a);

    a.projects.active_idx = null;
    applyProjectRootState(a, null);
    editor_manager.saveSession(a);
    editor_manager.updateTitle(a, a.window.hwnd);
    app_mod.invalidate(a, a.window.hwnd);

    var msg: [192]u8 = undefined;
    a.notify.push(i18n.bufFmt(&msg, .n_project_closed, .{closed_name}));
}

pub fn freePaletteProjectList(a: *App) void {
    const alloc = a.allocator;
    if (a.palette.project_list.len > 0) {
        for (a.palette.project_list) |it| {
            if (it.name.len > 0) alloc.free(@constCast(it.name));
            if (it.path.len > 0) alloc.free(@constCast(it.path));
        }
        alloc.free(@constCast(a.palette.project_list));
        a.palette.project_list = &.{};
    }
}

fn populatePaletteProjectsInner(a: *App) !bool {
    const alloc = a.allocator;
    freePaletteProjectList(a);
    const items = a.projects.items.items;
    if (items.len == 0) return false;

    const out = try alloc.alloc(palette.ProjectItem, items.len);
    var built: usize = 0;
    errdefer {
        for (out[0..built]) |it| {
            alloc.free(@constCast(it.name));
            alloc.free(@constCast(it.path));
        }
        alloc.free(out);
    }

    for (items, 0..) |entry, i| {
        const nm = try alloc.dupe(u8, entry.name);
        errdefer alloc.free(nm);
        const pt = try alloc.dupe(u8, entry.root);
        out[built] = .{
            .name = nm,
            .path = pt,
            .active = (a.projects.active_idx != null and a.projects.active_idx.? == i),
        };
        built += 1;
    }

    a.palette.project_list = out;
    return true;
}

fn populatePaletteProjects(a: *App) bool {
    return populatePaletteProjectsInner(a) catch false;
}

pub fn openSwitchProjectPalette(a: *App) void {
    if (a.projects.items.items.len == 0) {
        addProjectInteractive(a);
        return;
    }
    if (!populatePaletteProjects(a)) return;
    a.palette.open(.projects);
}

pub fn openDeleteProjectPalette(a: *App) void {
    if (a.projects.items.items.len == 0) {
        a.notify.push(i18n.t(.n_project_none));
        return;
    }
    if (!populatePaletteProjects(a)) return;
    a.palette.open(.projects_delete);
}

/// Reconcile a session-restored `a.layout.project_root` against the registry.
pub fn syncStartupProject(a: *App) void {
    const pr = a.layout.project_root orelse return;
    const alloc = a.allocator;
    const norm = normalizeDirPath(alloc, pr) catch return;
    defer alloc.free(norm);

    if (findByRoot(&a.projects, norm)) |idx| {
        a.projects.active_idx = idx;
        return;
    }
    if (!dirExistsOnDisk(norm)) return;

    const res = registerOrTouch(alloc, &a.projects, norm) catch return;
    a.projects.active_idx = res.idx;
    saveRegistry(a);
}

fn teardownProjectTestApp(a: *App, alloc: Allocator) void {
    editor_manager.joinAsyncLoad(a);
    for (a.workspace.slots.items, 0..) |slot, i| {
        var seen = false;
        for (a.workspace.slots.items[0..i]) |prev| {
            if (prev.buffer == slot.buffer) {
                seen = true;
                break;
            }
        }
        if (seen) continue;
        slot.buffer.deinit();
        alloc.destroy(slot.buffer);
    }
    for (a.workspace.slots.items) |slot| {
        slot.editor.deinit();
        alloc.destroy(slot.editor);
        if (slot.path) |p| alloc.free(p);
    }
    a.workspace.slots.deinit(alloc);
    a.layout.panes.deinit(alloc);
    search.cleanupFileIndex(a);
    editor_manager.freeClosedPaths(a);
    a.deferred.deinit(alloc);
    @import("config.zig").freeLspCfg(a);
    editor_manager.cleanupGlobals(a);
}

test "normalizeDirPath and makeUniqueName handle slashes, prefixes, drive roots, and duplicates" {
    const t = std.testing;
    const alloc = t.allocator;

    const p1 = try normalizeDirPath(alloc, "  \\\\?\\D:/code/work/app/  ");
    defer alloc.free(p1);
    try t.expectEqualStrings("D:\\code\\work\\app", p1);

    const p2 = try normalizeDirPath(alloc, "C:");
    defer alloc.free(p2);
    try t.expectEqualStrings("C:\\", p2);

    const p3 = try normalizeDirPath(alloc, "c:/");
    defer alloc.free(p3);
    try t.expectEqualStrings("c:\\", p3);

    const unc = try normalizeDirPath(alloc, "\\\\?\\UNC\\server\\share\\proj\\");
    defer alloc.free(unc);
    try t.expectEqualStrings("\\\\server\\share\\proj", unc);

    try t.expect(pathsEqualIgnoreCase("D:\\Code\\App\\", "d:/code/app"));

    var reg: ProjectRegistry = .{};
    defer reg.deinit(alloc);

    const r1 = try registerOrTouch(alloc, &reg, "D:\\work\\alpha\\app");
    try t.expect(r1.added);
    try t.expectEqualStrings("app", reg.items.items[r1.idx].name);

    const r2 = try registerOrTouch(alloc, &reg, "D:\\work\\beta\\app");
    try t.expect(r2.added);
    try t.expectEqualStrings("app (beta)", reg.items.items[0].name);

    const r3 = try registerOrTouch(alloc, &reg, "E:\\other\\beta\\app");
    try t.expect(r3.added);
    try t.expectEqualStrings("app (beta) 2", reg.items.items[0].name);

    const dup = try registerOrTouch(alloc, &reg, "D:/work/alpha/app/");
    try t.expect(!dup.added);
    try t.expectEqual(@as(usize, 3), reg.items.items.len);
}

test "serializeRegistry and parseRegistry round-trip, deduplicate, and survive OOM" {
    const t = std.testing;
    const alloc = t.allocator;

    var reg: ProjectRegistry = .{};
    defer reg.deinit(alloc);

    const f1 = try alloc.dupe(u8, "D:\\项目\\alpha\\main.zig");
    const f2 = try alloc.dupe(u8, "D:\\项目\\alpha\\sub\\util.zig");
    var files1: std.ArrayList([]u8) = .empty;
    try files1.append(alloc, f1);
    try files1.append(alloc, f2);
    try reg.items.append(alloc, .{
        .name = try alloc.dupe(u8, "alpha"),
        .root = try alloc.dupe(u8, "D:\\项目\\alpha"),
        .open_files = files1,
        .active_file = 1,
    });
    try reg.items.append(alloc, .{
        .name = try alloc.dupe(u8, "beta"),
        .root = try alloc.dupe(u8, "E:\\beta"),
    });

    const text = try serializeRegistry(alloc, &reg);
    defer alloc.free(text);

    var parsed: ProjectRegistry = .{};
    defer parsed.deinit(alloc);
    try parseRegistry(alloc, text, &parsed);
    try t.expectEqual(@as(usize, 2), parsed.items.items.len);
    try t.expectEqualStrings("alpha", parsed.items.items[0].name);
    try t.expectEqualStrings("D:\\项目\\alpha", parsed.items.items[0].root);
    try t.expectEqual(@as(usize, 2), parsed.items.items[0].open_files.items.len);
    try t.expectEqual(@as(usize, 1), parsed.items.items[0].active_file);
    try t.expectEqualStrings("beta", parsed.items.items[1].name);

    // Duplicate root in raw text is ignored.
    const dup_text =
        \\[project]
        \\name: one
        \\root: C:\repo\one
        \\[project]
        \\name: one-dup
        \\root: c:/repo/one/
        \\
    ;
    var deduped: ProjectRegistry = .{};
    defer deduped.deinit(alloc);
    try parseRegistry(alloc, dup_text, &deduped);
    try t.expectEqual(@as(usize, 1), deduped.items.items.len);
    try t.expectEqualStrings("one", deduped.items.items[0].name);

    // OOM sweep across parseRegistry leaks nothing.
    for (0..35) |fail_idx| {
        var failing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = fail_idx });
        const fa = failing.allocator();
        var oom_reg: ProjectRegistry = .{};
        defer oom_reg.deinit(fa);
        parseRegistry(fa, text, &oom_reg) catch {};
    }
}

test "project add, switch, session restore, dirty preservation, close, and delete lifecycle" {
    const t = std.testing;
    const alloc = t.allocator;
    const Buffer = @import("buffer.zig").Buffer;
    const Editor = @import("editor.zig").Editor;

    // Preserve any existing focused.session and focused.projects in exe_dir.
    const sess_path_opt = editor_manager.sessionFilePath(alloc) catch null;
    defer if (sess_path_opt) |sp| alloc.free(sp);
    const saved_sess: ?[]u8 = if (sess_path_opt) |sp| blk: {
        var sw: [1024:0]u16 = @splat(0);
        _ = wchar.toUtf16Z(sw[0..], sp) catch break :blk null;
        break :blk file_io.loadFile(alloc, @ptrCast(&sw)) catch null;
    } else null;
    const reg_path_opt = registryFilePath(alloc) catch null;
    defer if (reg_path_opt) |rp| alloc.free(rp);
    const saved_reg: ?[]u8 = if (reg_path_opt) |rp| blk: {
        var rw: [1024:0]u16 = @splat(0);
        _ = wchar.toUtf16Z(rw[0..], rp) catch break :blk null;
        break :blk file_io.loadFile(alloc, @ptrCast(&rw)) catch null;
    } else null;
    defer {
        if (sess_path_opt) |sp| {
            var sw: [1024:0]u16 = @splat(0);
            if (wchar.toUtf16Z(sw[0..], sp)) |_| {
                if (saved_sess) |s| {
                    _ = platform.writeSmallFile(&sw, s);
                } else {
                    _ = platform.deleteFile(&sw);
                }
            } else |_| {}
        }
        if (saved_sess) |s| alloc.free(s);
        if (reg_path_opt) |rp| {
            var rw: [1024:0]u16 = @splat(0);
            if (wchar.toUtf16Z(rw[0..], rp)) |_| {
                if (saved_reg) |sr| {
                    _ = platform.writeSmallFile(&rw, sr);
                } else {
                    _ = platform.deleteFile(&rw);
                }
            } else |_| {}
        }
        if (saved_reg) |sr| alloc.free(sr);
    }

    // P3-13: create temp workspace under %TEMP% (falling back to %TMP% / CWD)
    // so test.exe passes from ANY working directory without requiring .zig-cache\.
    var tmp_w: [1024]u16 = @splat(0);
    var tmp_n = platform.readEnv(std.unicode.utf8ToUtf16LeStringLiteral("TEMP"), &tmp_w);
    if (tmp_n == 0) tmp_n = platform.readEnv(std.unicode.utf8ToUtf16LeStringLiteral("TMP"), &tmp_w);
    if (tmp_n == 0) tmp_n = platform.getCurrentDirectory(tmp_w.len, &tmp_w);
    try t.expect(tmp_n > 0 and tmp_n < tmp_w.len);
    const tmp_u8 = try wchar.utf16LeToUtf8AllocExact(alloc, tmp_w[0..tmp_n]);
    defer alloc.free(tmp_u8);
    var tmp_base = tmp_u8;
    while (tmp_base.len > 3 and (tmp_base[tmp_base.len - 1] == '\\' or tmp_base[tmp_base.len - 1] == '/')) {
        tmp_base = tmp_base[0 .. tmp_base.len - 1];
    }

    const base_real = try std.fmt.allocPrint(alloc, "{s}\\focusz_test_projects_{d}", .{ tmp_base, platform.currentProcessId() });
    defer alloc.free(base_real);
    const dir_a = try std.fs.path.join(alloc, &.{ base_real, "projA" });
    defer alloc.free(dir_a);
    const dir_b = try std.fs.path.join(alloc, &.{ base_real, "projB" });
    defer alloc.free(dir_b);
    const file_a1 = try std.fs.path.join(alloc, &.{ dir_a, "a1.txt" });
    defer alloc.free(file_a1);
    const file_a2 = try std.fs.path.join(alloc, &.{ dir_a, "a2.txt" });
    defer alloc.free(file_a2);
    const file_acfg = try std.fs.path.join(alloc, &.{ dir_a, "focus-config" });
    defer alloc.free(file_acfg);
    const file_b1 = try std.fs.path.join(alloc, &.{ dir_b, "b1.txt" });
    defer alloc.free(file_b1);

    const toWide = struct {
        fn w(s: []const u8, out: *[1024:0]u16) ![*:0]const u16 {
            _ = try wchar.toUtf16Z(out[0..], s);
            return @ptrCast(out);
        }
    }.w;
    var w0: [1024:0]u16 = @splat(0);
    var wa: [1024:0]u16 = @splat(0);
    var wb: [1024:0]u16 = @splat(0);
    var wa1: [1024:0]u16 = @splat(0);
    var wa2: [1024:0]u16 = @splat(0);
    var wac: [1024:0]u16 = @splat(0);
    var wb1: [1024:0]u16 = @splat(0);

    _ = platform.createDirectory(try toWide(base_real, &w0));
    _ = platform.createDirectory(try toWide(dir_a, &wa));
    _ = platform.createDirectory(try toWide(dir_b, &wb));
    defer {
        _ = platform.deleteFile(@ptrCast(&wa1));
        _ = platform.deleteFile(@ptrCast(&wa2));
        _ = platform.deleteFile(@ptrCast(&wac));
        _ = platform.deleteFile(@ptrCast(&wb1));
        _ = platform.removeDirectory(@ptrCast(&wa));
        _ = platform.removeDirectory(@ptrCast(&wb));
        _ = platform.removeDirectory(@ptrCast(&w0));
    }

    try t.expect(platform.writeSmallFile(try toWide(file_a1, &wa1), "alpha one\n"));
    try t.expect(platform.writeSmallFile(try toWide(file_a2, &wa2), "alpha two\n"));
    try t.expect(platform.writeSmallFile(try toWide(file_acfg, &wac), "[0]\n[[settings]]\ntab_size: 2\n"));
    try t.expect(platform.writeSmallFile(try toWide(file_b1, &wb1), "beta one\n"));

    var a: App = .{};
    a.allocator = alloc;
    defer teardownProjectTestApp(&a, alloc);

    const b0 = try alloc.create(Buffer);
    b0.* = try Buffer.init(alloc, "");
    const e0 = try alloc.create(Editor);
    e0.* = Editor.init(alloc, b0);
    _ = try editor_manager.appendSlot(&a, b0, e0, null, .{});
    try a.layout.panes.append(alloc, .{ .editor_idx = 0 });
    a.workspace.active = 0;
    a.workspace.buffer = b0;
    a.workspace.editor = e0;

    // 1. Add projA -> active_idx=0, config tab_size=2 applied.
    addProjectByPath(&a, dir_a, false);
    try t.expectEqual(@as(?usize, 0), a.projects.active_idx);
    try t.expectEqualStrings("projA", activeProjectName(&a).?);
    try t.expectEqual(@as(usize, 2), a.painter.tab_size);

    // Open two files in projA; make a2 dirty to verify dirty retention on switch.
    try editor_manager.openFile(&a, file_a1);
    try editor_manager.openFile(&a, file_a2);
    a.workspace.editor.dirty = true;
    try t.expectEqual(@as(usize, 3), a.workspace.slots.items.len);

    // 2. Add projB -> saves projA session, closes clean a1, preserves dirty a2, resets tab_size=4.
    addProjectByPath(&a, dir_b, false);
    try t.expectEqual(@as(?usize, 0), a.projects.active_idx);
    try t.expectEqualStrings("projB", activeProjectName(&a).?);
    try t.expectEqual(@as(usize, 4), a.painter.tab_size);
    try t.expectEqual(@as(usize, 1), a.workspace.slots.items.len);
    try t.expect(a.workspace.slots.items[0].editor.dirty);
    try t.expect(pathsEqualIgnoreCase(a.workspace.slots.items[0].path.?, file_a2));

    // Open b1 in projB, clean dirty flag on a2 so next switch cleans cleanly.
    a.workspace.slots.items[0].editor.dirty = false;
    try editor_manager.openFile(&a, file_b1);
    try t.expectEqual(@as(usize, 2), a.workspace.slots.items.len);

    // 3. Switch back to projA -> closes clean projB files, restores projA files & tab_size=2.
    switchToProject(&a, dir_a, false);
    try t.expectEqual(@as(?usize, 0), a.projects.active_idx);
    try t.expectEqualStrings("projA", activeProjectName(&a).?);
    try t.expectEqual(@as(usize, 2), a.painter.tab_size);
    try t.expectEqual(@as(usize, 2), a.workspace.slots.items.len);
    try t.expect(pathsEqualIgnoreCase(a.workspace.slots.items[a.workspace.active].path.?, file_a2));
    // P2-9: projB's saved session must contain only file_b1, NOT retained file_a2 from projA.
    const proj_b_idx = findByRoot(&a.projects, dir_b).?;
    try t.expectEqual(@as(usize, 1), a.projects.items.items[proj_b_idx].open_files.items.len);
    try t.expect(pathsEqualIgnoreCase(a.projects.items.items[proj_b_idx].open_files.items[0], file_b1));

    // 4. Delete non-active projB -> projA stays active at idx 0.
    deleteProjectByPath(&a, dir_b);
    try t.expectEqual(@as(usize, 1), a.projects.items.items.len);
    try t.expectEqual(@as(?usize, 0), a.projects.active_idx);

    // 5. Delete active projA -> clears active_idx, project_root, and reverts tab_size=4; disk files intact.
    deleteProjectByPath(&a, dir_a);
    try t.expectEqual(@as(usize, 0), a.projects.items.items.len);
    try t.expect(a.projects.active_idx == null);
    try t.expect(a.layout.project_root == null);
    try t.expectEqual(@as(usize, 4), a.painter.tab_size);
    try t.expect(dirExistsOnDisk(dir_a));

    // 6. Re-add projA and test closeActiveProject.
    addProjectByPath(&a, dir_a, false);
    try t.expectEqual(@as(?usize, 0), a.projects.active_idx);
    try editor_manager.openFile(&a, file_a1);
    closeActiveProject(&a);
    try t.expect(a.projects.active_idx == null);
    try t.expect(a.layout.project_root == null);
    try t.expectEqual(@as(usize, 1), a.projects.items.items.len);
    try t.expectEqual(@as(usize, 1), a.workspace.slots.items.len);
    try t.expect(a.workspace.slots.items[0].path == null);
}

test "palette project modes filter by name and path and commit switch/delete callbacks" {
    const t = std.testing;
    const alloc = t.allocator;

    const Ctx = struct {
        picked: ?[]const u8 = null,
        deleted: ?[]const u8 = null,
        fn onPick(h: *anyopaque, dir: []const u8) void {
            const self: *@This() = @ptrCast(@alignCast(h));
            self.picked = dir;
        }
        fn onDel(h: *anyopaque, dir: []const u8) void {
            const self: *@This() = @ptrCast(@alignCast(h));
            self.deleted = dir;
        }
    };
    var ctx: Ctx = .{};

    var pal: palette.Palette = .{};
    pal.host = &ctx;
    pal.allocator = alloc;
    pal.on_project = Ctx.onPick;
    pal.on_project_delete = Ctx.onDel;

    const items = [_]palette.ProjectItem{
        .{ .name = "focusZ", .path = "D:\\code\\awesome-editor\\focusZ", .active = true },
        .{ .name = "backend-api", .path = "D:\\services\\backend-api", .active = false },
        .{ .name = "notes", .path = "D:\\vault\\awesome-notes", .active = false },
    };
    pal.project_list = &items;

    // Empty query preserves order; "awesome" matches both focusZ (path) and notes (path), "back" matches backend-api.
    pal.mode = .projects;
    pal.text_len = 0;
    try t.expectEqual(@as(usize, 3), pal.matchCount());

    @memcpy(pal.text_buf[0..4], "back");
    pal.text_len = 4;
    try t.expectEqual(@as(usize, 1), pal.matchCount());
    var out: [8]palette.ProjectItem = undefined;
    try t.expectEqual(@as(usize, 1), pal.filteredProjects(&out));
    try t.expectEqualStrings("backend-api", out[0].name);

    pal.select_idx = 0;
    pal.commit();
    try t.expectEqualStrings("D:\\services\\backend-api", ctx.picked.?);
    try t.expect(ctx.deleted == null);

    // Delete mode filters and invokes on_project_delete.
    pal.mode = .projects_delete;
    @memcpy(pal.text_buf[0..5], "vault");
    pal.text_len = 5;
    pal.select_idx = 0;
    try t.expectEqual(@as(usize, 1), pal.matchCount());
    pal.commit();
    try t.expectEqualStrings("D:\\vault\\awesome-notes", ctx.deleted.?);
}

test "P2-16: stripForCompare handles \\\\?\\UNC\\ and consecutive slashes, and isPathUnderRoot respects boundaries" {
    const t = std.testing;
    try t.expect(pathsEqualIgnoreCase("\\\\?\\UNC\\Server\\Share\\Proj\\", "\\\\server\\share\\proj"));
    try t.expect(pathsEqualIgnoreCase("D://Code\\\\Work///App//", "d:\\code\\work\\app"));
    try t.expect(pathsEqualIgnoreCase("\\\\?\\C:\\", "c:"));

    try t.expect(isPathUnderRoot("D:\\work\\projB\\src\\main.zig", "d:/work/projb/"));
    try t.expect(isPathUnderRoot("\\\\?\\D:\\work\\projB\\a.zig", "D:\\work\\projB"));
    try t.expect(isPathUnderRoot("C:\\top.zig", "C:\\"));
    try t.expect(isPathUnderRoot("\\\\?\\UNC\\srv\\share\\proj\\a.zig", "\\\\srv\\share\\proj"));
    // Directory boundary: sibling with shared prefix must NOT match!
    try t.expect(!isPathUnderRoot("D:\\work\\projB2\\a.zig", "D:\\work\\projB"));
    try t.expect(!isPathUnderRoot("D:\\work\\projA\\dirty.zig", "D:\\work\\projB"));
    try t.expect(!isPathUnderRoot("D:\\work\\projB\\a.zig", ""));
}

test "P2-9: captureCurrentSession filters out retained dirty files from other projects and prefix-collision siblings" {
    const t = std.testing;
    const alloc = t.allocator;
    const Buffer = @import("buffer.zig").Buffer;
    const Editor = @import("editor.zig").Editor;

    var a: App = .{};
    a.allocator = alloc;
    defer teardownProjectTestApp(&a, alloc);

    _ = try registerOrTouch(alloc, &a.projects, "D:\\work\\projB");
    a.projects.active_idx = 0;

    const paths = [_][]const u8{
        "D:\\work\\projA\\retained_dirty.zig",
        "D:\\work\\projB2\\sibling_prefix.zig",
        "d:/work/projb/src/keep_one.zig",
        "D:\\work\\projB\\keep_two.zig",
    };
    for (paths) |p| {
        const b = try alloc.create(Buffer);
        b.* = try Buffer.init(alloc, "x");
        const e = try alloc.create(Editor);
        e.* = Editor.init(alloc, b);
        const dup_p = try alloc.dupe(u8, p);
        _ = try editor_manager.appendSlot(&a, b, e, dup_p, .{});
    }
    a.workspace.active = 3; // keep_two.zig

    captureCurrentSession(&a);
    const entry = &a.projects.items.items[0];
    try t.expectEqual(@as(usize, 2), entry.open_files.items.len);
    try t.expect(pathsEqualIgnoreCase(entry.open_files.items[0], "D:\\work\\projB\\src\\keep_one.zig"));
    try t.expect(pathsEqualIgnoreCase(entry.open_files.items[1], "D:\\work\\projB\\keep_two.zig"));
    try t.expectEqual(@as(usize, 1), entry.active_file);
}

test "P2-15: copyProjectNameTruncated preserves UTF-8 codepoint boundaries for >128-byte Chinese names" {
    const t = std.testing;
    // 56 CJK chars = 168 UTF-8 bytes; raw 128-byte slice would cut inside the 43rd char (bytes 126..129).
    const unit = "中文项目名称测试"; // 8 * 3 = 24 bytes
    var long_zh: [unit.len * 7]u8 = undefined;
    for (0..7) |i| @memcpy(long_zh[i * unit.len .. (i + 1) * unit.len], unit);
    try t.expect(long_zh.len > 128);
    var buf: [128]u8 = undefined;
    const trunc = copyProjectNameTruncated(&buf, &long_zh);
    try t.expect(trunc.len <= 128);
    try t.expectEqual(@as(usize, 126), trunc.len); // 42 * 3 bytes
    try t.expect(std.unicode.utf8ValidateSlice(trunc));
}

test "P2-4: switchToProject tracks async large-file load without miscounting or dropping placeholder" {
    const t = std.testing;
    const alloc = t.allocator;
    const Buffer = @import("buffer.zig").Buffer;
    const Editor = @import("editor.zig").Editor;

    // Backup/restore exe_dir session & registry files.
    const sess_path_opt = editor_manager.sessionFilePath(alloc) catch null;
    defer if (sess_path_opt) |sp| alloc.free(sp);
    const saved_sess: ?[]u8 = if (sess_path_opt) |sp| blk: {
        var sw: [1024:0]u16 = @splat(0);
        _ = wchar.toUtf16Z(sw[0..], sp) catch break :blk null;
        break :blk file_io.loadFile(alloc, @ptrCast(&sw)) catch null;
    } else null;
    const reg_path_opt = registryFilePath(alloc) catch null;
    defer if (reg_path_opt) |rp| alloc.free(rp);
    const saved_reg: ?[]u8 = if (reg_path_opt) |rp| blk: {
        var rw: [1024:0]u16 = @splat(0);
        _ = wchar.toUtf16Z(rw[0..], rp) catch break :blk null;
        break :blk file_io.loadFile(alloc, @ptrCast(&rw)) catch null;
    } else null;
    defer {
        if (sess_path_opt) |sp| {
            var sw: [1024:0]u16 = @splat(0);
            if (wchar.toUtf16Z(sw[0..], sp)) |_| {
                if (saved_sess) |s| {
                    _ = platform.writeSmallFile(&sw, s);
                } else {
                    _ = platform.deleteFile(&sw);
                }
            } else |_| {}
        }
        if (saved_sess) |s| alloc.free(s);
        if (reg_path_opt) |rp| {
            var rw: [1024:0]u16 = @splat(0);
            if (wchar.toUtf16Z(rw[0..], rp)) |_| {
                if (saved_reg) |sr| {
                    _ = platform.writeSmallFile(&rw, sr);
                } else {
                    _ = platform.deleteFile(&rw);
                }
            } else |_| {}
        }
        if (saved_reg) |sr| alloc.free(sr);
    }

    var tmp_w: [1024]u16 = @splat(0);
    var tmp_n = platform.readEnv(std.unicode.utf8ToUtf16LeStringLiteral("TEMP"), &tmp_w);
    if (tmp_n == 0) tmp_n = platform.readEnv(std.unicode.utf8ToUtf16LeStringLiteral("TMP"), &tmp_w);
    if (tmp_n == 0) tmp_n = platform.getCurrentDirectory(tmp_w.len, &tmp_w);
    try t.expect(tmp_n > 0 and tmp_n < tmp_w.len);
    const tmp_u8 = try wchar.utf16LeToUtf8AllocExact(alloc, tmp_w[0..tmp_n]);
    defer alloc.free(tmp_u8);
    var tmp_base = tmp_u8;
    while (tmp_base.len > 3 and (tmp_base[tmp_base.len - 1] == '\\' or tmp_base[tmp_base.len - 1] == '/')) {
        tmp_base = tmp_base[0 .. tmp_base.len - 1];
    }

    const base_real = try std.fmt.allocPrint(alloc, "{s}\\focusz_p24_async_{d}", .{ tmp_base, platform.currentProcessId() });
    defer alloc.free(base_real);
    const dir_big = try std.fs.path.join(alloc, &.{ base_real, "projBig" });
    defer alloc.free(dir_big);
    const big_file = try std.fs.path.join(alloc, &.{ dir_big, "large.txt" });
    defer alloc.free(big_file);

    var w0: [1024:0]u16 = @splat(0);
    var wd: [1024:0]u16 = @splat(0);
    var wf: [1024:0]u16 = @splat(0);
    _ = try wchar.toUtf16Z(w0[0..], base_real);
    _ = try wchar.toUtf16Z(wd[0..], dir_big);
    _ = try wchar.toUtf16Z(wf[0..], big_file);
    _ = platform.createDirectory(@ptrCast(&w0));
    _ = platform.createDirectory(@ptrCast(&wd));
    defer {
        _ = platform.deleteFile(@ptrCast(&wf));
        _ = platform.removeDirectory(@ptrCast(&wd));
        _ = platform.removeDirectory(@ptrCast(&w0));
    }

    // Create a file strictly larger than async_load_threshold (512KB) so openFile starts async load.
    const big_bytes = try alloc.alloc(u8, 600 * 1024);
    defer alloc.free(big_bytes);
    @memset(big_bytes, 'x');
    try t.expect(platform.writeSmallFile(@ptrCast(&wf), big_bytes));

    var a: App = .{};
    a.allocator = alloc;
    defer teardownProjectTestApp(&a, alloc);

    const b0 = try alloc.create(Buffer);
    b0.* = try Buffer.init(alloc, "");
    const e0 = try alloc.create(Editor);
    e0.* = Editor.init(alloc, b0);
    _ = try editor_manager.appendSlot(&a, b0, e0, null, .{});
    try a.layout.panes.append(alloc, .{ .editor_idx = 0 });
    a.workspace.active = 0;
    a.workspace.buffer = b0;
    a.workspace.editor = e0;

    // Pre-register projBig with large.txt as its remembered open file.
    const reg_res = try registerOrTouch(alloc, &a.projects, dir_big);
    const big_dup = try alloc.dupe(u8, big_file);
    try a.projects.items.items[reg_res.idx].open_files.append(alloc, big_dup);
    a.projects.items.items[reg_res.idx].active_file = 0;

    switchToProject(&a, dir_big, false);
    // Async load was initiated for large.txt, while placeholder slot remains intact until load completes.
    try t.expect(a.loader.thread != null);
    try t.expectEqual(@as(usize, 1), a.workspace.slots.items.len);
    try t.expect(isEmptyPlaceholder(a.workspace.slots.items[0]));
}
