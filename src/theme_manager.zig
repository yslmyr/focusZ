// theme list, live preview, persistence.
const std = @import("std");

const render = @import("render.zig");
const file_io = @import("file_io.zig");
const wchar = @import("wchar.zig");
const i18n = @import("i18n.zig");
const palette = @import("palette.zig");
const app_mod = @import("app.zig");

const theme = @import("theme.zig");
const App = app_mod.App;
const w = @import("c.zig").w;
const platform = @import("platform/mod.zig");

const viewport = @import("viewport.zig");
const PaneRect = viewport.PaneRect;

const invalidate = @import("app.zig").invalidate; // the painter bookkeeping lives on the state root (A5)
/// Re-apply the current theme and rebuild font/brush resources after a
/// font-size, DPI, or theme change.
pub fn rebuildRendererResources(a: *App) void {
    var font_name: [64:0]u16 = @splat(0);
    _ = wchar.toUtf16Z(font_name[0..], "Cascadia Mono") catch return;
    if (a.window.hwnd != null and a.window.dpi > 0) {
        const dpi_f: f32 = @floatFromInt(a.window.dpi);
        a.renderer.dpi_override = dpi_f;
        a.palette.renderer.dpi_override = dpi_f;
        a.notify.renderer.dpi_override = dpi_f;
    }
    a.renderer.font_size_pt = a.window.font_size_pt;
    a.renderer.makeResources(@ptrCast(&font_name), a.theme) catch |err| {
        platform.trace("rebuildRendererResources: main renderer makeResources failed: {}", .{err});
        a.notify.push(i18n.t(.n_op_failed));
    };
    // The overlay windows paint with their own GDI+ renderers, so their brushes
    // (and the font size they lay out with) have to follow the theme too.
    a.palette.renderer.font_size_pt = a.window.font_size_pt;
    a.palette.renderer.makeResources(@ptrCast(&font_name), a.theme) catch |err| {
        platform.trace("rebuildRendererResources: palette renderer makeResources failed: {}", .{err});
    };
    a.notify.renderer.font_size_pt = a.window.font_size_pt;
    a.notify.renderer.makeResources(@ptrCast(&font_name), a.theme) catch |err| {
        platform.trace("rebuildRendererResources: notify renderer makeResources failed: {}", .{err});
    };
    a.viewport.char_advance = a.renderer.measureText("0");
}

/// Path of a file next to the executable's directory tree (config files).
pub fn configFilePath(alloc: std.mem.Allocator, rel: []const u8) ?[]u8 {
    var buf: [1024]u16 = undefined;
    const n = platform.getModuleFileName(null, &buf, buf.len);
    if (n == 0) return null;
    const exe_w = buf[0..n];
    const exe8 = file_io.utf16ToUtf8Alloc(alloc, exe_w) catch return null;
    defer alloc.free(exe8);
    const dir = std.fs.path.dirname(exe8) orelse return null;
    // resolve (not join): callers pass "..\\themes" style relatives, and
    // listFilesRecursive prefixes its root with \\?\ which turns OFF the OS
    // path normalization, so a literal ".." component never matched anything.
    const joined = std.fs.path.resolve(alloc, &.{ dir, rel }) catch return null;
    return joined;
}

/// Collect *.focus-theme files for the theme palette. Each candidate is
/// resolved relative to the executable's directory (see configFilePath).
pub fn refreshThemeList(a: *App) void {
    const alloc = a.allocator;
    const old_list = a.themes.list;
    if (old_list.len > 0 and a.palette.theme_list.ptr == old_list.ptr) {
        a.palette.theme_list = &.{};
    }
    for (old_list) |t| alloc.free(t);
    if (old_list.len > 0) alloc.free(old_list);
    a.themes.list = &.{};
    var list = std.ArrayList([]u8).empty;
    // Closest first: themes/ ships next to the editor, so both
    // zig-editor/focused.exe and zig-editor/zig-out/bin/focused.exe find the
    // bundled copy. The config/themes entries keep a parent focus checkout
    // (the Jai project) working when the editor is run from inside it.
    const candidates = platform.theme_search_dirs[0..];
    for (candidates) |rel| {
        const dir = configFilePath(alloc, rel) orelse continue;
        defer alloc.free(dir);
        var wbuf: [1024:0]u16 = @splat(0);
        _ = wchar.toUtf16Z(wbuf[0..], dir) catch continue;
        const found = file_io.listFilesRecursive(alloc, @ptrCast(&wbuf), 1) catch continue;
        for (found) |f| {
            if (std.mem.endsWith(u8, f, ".focus-theme")) {
                list.append(alloc, f) catch {
                    alloc.free(f);
                };
            } else {
                alloc.free(f);
            }
        }
        alloc.free(found);
        if (list.items.len > 0) break;
    }
    a.themes.list = list.toOwnedSlice(alloc) catch blk: {
        for (list.items) |item| alloc.free(item);
        list.deinit(alloc);
        break :blk &.{};
    };
}

/// Apply a .focus-theme file and rebuild resources.
/// focus platform_set_border_color: repaint the native caption with the
/// theme background (DWMWA_CAPTION_COLOR=35) + dark-mode glyphs (=20) so the
/// system title bar blends with the editor. No-ops below Win11.
pub fn applyDwmCaptionColor(a: *App, hwnd: w.HWND) void {
    if (hwnd == null) return;
    platform.setDarkCaption(.{ .handle = hwnd }, a.theme.background);
}

/// Load and parse a .focus-theme file (null when unreadable/malformed).
pub fn loadThemeFile(alloc: std.mem.Allocator, path: []const u8) ?theme.Theme {
    var wbuf: [1024:0]u16 = @splat(0);
    _ = wchar.toUtf16Z(wbuf[0..], path) catch return null;
    const content = file_io.loadFile(alloc, @ptrCast(&wbuf)) catch return null;
    defer alloc.free(content);
    return theme.parse(content);
}

pub fn applyThemeFile(a: *App, path: []const u8) void {
    if (loadThemeFile(a.allocator, path)) |t| {
        a.theme = t;
        rebuildRendererResources(
            a,
        );
        applyDwmCaptionColor(a, a.window.hwnd);
    }
}

// ---- theme preference (survives restarts) ----
// Committed theme paths are written to focused.theme next to focused.session
// (same exe/CWD-relative convention) and re-applied on startup.
pub fn saveThemePref(path: []const u8) void {
    var wname: [64:0]u16 = @splat(0);
    _ = wchar.toUtf16Z(wname[0..], "focused.theme") catch return;
    _ = platform.writeSmallFile(@ptrCast(&wname), path);
}

/// Startup: set app.theme from focused.theme. Parse-only by design — the
/// caller's makeResources pass builds the brushes, and no window exists yet
/// for the caption color. A missing/stale path silently keeps the default.
pub fn loadSavedTheme(a: *App, allocator: std.mem.Allocator) void {
    var wname: [64:0]u16 = @splat(0);
    _ = wchar.toUtf16Z(wname[0..], "focused.theme") catch return;
    const content = file_io.loadFile(allocator, @ptrCast(&wname)) catch return;
    defer allocator.free(content);
    const path = std.mem.trim(u8, content, " \t\r\n");
    if (path.len == 0) return;
    if (loadThemeFile(allocator, path)) |t| a.theme = t;
}

pub fn previewThemeFile(a: *App, path: []const u8) void {
    if (!a.themes.previewing) {
        a.themes.before_preview = a.theme;
        a.themes.previewing = true;
    }
    applyThemeFile(a, path);
    if (a.window.hwnd != null) invalidate(a, a.window.hwnd.?);
}

pub fn cancelThemePreview(a: *App) void {
    if (!a.themes.previewing) return;
    a.themes.previewing = false;
    a.theme = a.themes.before_preview;
    rebuildRendererResources(
        a,
    );
    applyDwmCaptionColor(a, a.window.hwnd);
    if (a.window.hwnd != null) invalidate(a, a.window.hwnd.?);
}

pub fn commitThemeFile(a: *App, path: []const u8) void {
    a.themes.previewing = false; // the previewed theme is the final choice
    applyThemeFile(a, path);
    saveThemePref(path); // persist: the choice must survive a restart
    var msg: [128]u8 = undefined;
    var base = std.fs.path.basename(path);
    if (std.mem.endsWith(u8, base, ".focus-theme")) base = base[0 .. base.len - ".focus-theme".len];
    const note = i18n.bufFmt(&msg, .n_theme, .{base});
    a.notify.push(note);
    if (a.window.hwnd != null) invalidate(a, a.window.hwnd.?);
}
