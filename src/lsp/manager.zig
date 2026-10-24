//! LSP manager: the App-side glue over lsp/client. Owns ONE TypeScript
//! server process (started lazily on the first .ts/.tsx/.js/.jsx/.mjs
//! open, root = the project root or the file's directory), feeds it
//! document sync events from editor_manager, and exposes the latest
//! diagnostics for painting (gutter marks + a status-bar count).
//!
//! Debounce: didChange is coalesced to one send per edit burst (focus
//! TTextEditor CHANGE_DEBOUNCE_MS); the WM notify drains diagnostics
//! immediately, the 1s tick is the fallback cadence.
const std = @import("std");

const app_mod = @import("../app.zig");
const client_mod = @import("client.zig");
const platform = @import("../platform/mod.zig");
const viewport = @import("../viewport.zig");
const Buffer = @import("../buffer.zig").Buffer;

const App = app_mod.App;

/// ms to wait after the last edit before sending didChange.
pub const change_debounce_ms: u64 = 300;

/// True when this path is a TypeScript-family file the server handles.
pub fn isTsPath(path: []const u8) bool {
    const exts = [_][]const u8{ ".ts", ".tsx", ".js", ".jsx", ".mjs" };
    for (exts) |e| {
        if (std.ascii.endsWithIgnoreCase(path, e)) return true;
    }
    return false;
}

/// Full buffer text into a fresh allocation (LSP sends whole documents).
fn bufferText(a: *App, buf: *Buffer) ?[]u8 {
    const text = a.allocator.alloc(u8, buf.len) catch return null;
    _ = buf.copyRange(0, buf.len, text);
    return text;
}

/// Called from the 1s timer AND the WM notify: lazy-start, debounce
/// flush, drain diagnostics into paintable state.
pub fn tick(a: *App) void {
    // Lazy start: the first open TS file brings the server up.
    if (a.lsp == null and a.window.hwnd != null) {
        for (a.workspace.slots.items) |slot| {
            const path = slot.path orelse continue;
            if (!isTsPath(path)) continue;
            var cmd_buf: [1024]u8 = undefined;
            var ts_buf: [600]u8 = @splat(0);
            const cmd = client_mod.detectTypeScriptServer(&cmd_buf, &ts_buf) orelse return;
            const c = a.allocator.create(client_mod.Client) catch return;
            c.* = client_mod.Client.init(a.allocator);
            var ts_len: usize = 0;
            while (ts_len < ts_buf.len and ts_buf[ts_len] != 0) ts_len += 1;
            if (ts_len > 0 and ts_len <= c.tsserver_path.len) {
                @memcpy(c.tsserver_path[0..ts_len], ts_buf[0..ts_len]);
                c.tsserver_len = @intCast(ts_len);
            }
            const root = a.layout.project_root orelse std.fs.path.dirname(path) orelse ".";
            c.start(cmd, root, a.window.hwnd, app_mod.lsp_notify_code) catch {
                c.deinit();
                a.allocator.destroy(c);
                return;
            };
            a.lsp = c;
            // Initial sync of every already-open TS file.
            for (a.workspace.slots.items) |slot2| {
                const p2 = slot2.path orelse continue;
                if (!isTsPath(p2)) continue;
                if (bufferText(a, slot2.buffer)) |text| {
                    defer a.allocator.free(text);
                    c.documentOpened(p2, "typescript", text) catch {};
                }
            }
            break;
        }
    }

    // Debounced didChange flush.
    if (a.lsp != null and a.lsp_pending_path_len > 0) {
        const now = viewport.qpcNow();
        const freq = viewport.qpcFreqCached(a);
        const since_ms = if (now > a.lsp_pending_at) (now - a.lsp_pending_at) * 1000 / freq else 1 << 30;
        if (since_ms >= change_debounce_ms) flushDidChange(a);
    }

    // Drain arrived diagnostics into the paintable snapshot.
    if (a.lsp) |c| {
        var doc: client_mod.DocDiags = .{};
        var drained_any = false;
        while (takeOne(a, c, &doc)) {
            drained_any = true;
            storeDiags(a, &doc);
        }
        if (drained_any) app_mod.invalidate(a, a.window.hwnd);

        // Hover answer: current serial only (stale ones are dropped inside
        // the client) — surface through the notify stack.
        if (a.lsp_hover_serial != 0) {
            var hbuf: [1024]u8 = undefined;
            if (c.takeHover(a.lsp_hover_serial, &hbuf)) |n| {
                a.lsp_hover_serial = 0;
                if (n > 0) a.notify.push(hbuf[0..n]);
            }
        }
    }
}

fn takeOne(a: *App, c: *client_mod.Client, out: *client_mod.DocDiags) bool {
    for (a.lsp_diag_paths[0..a.lsp_diag_count]) |*p| {
        if (c.takeDiagnostics(p[0..pathLen(p)], out)) return true;
    }
    // First publish for a path we have not registered yet: try every open
    // file (order barely matters — one take per call).
    for (a.workspace.slots.items) |slot| {
        const p = slot.path orelse continue;
        if (c.takeDiagnostics(p, out)) return true;
    }
    return false;
}

fn pathLen(p: *const [521]u8) usize {
    return std.mem.indexOfScalar(u8, p, 0) orelse p.len;
}

fn storeDiags(a: *App, doc: *const client_mod.DocDiags) void {
    var idx: ?usize = null;
    for (a.lsp_diag_paths[0..a.lsp_diag_count], 0..) |*p, i| {
        if (std.ascii.eqlIgnoreCase(p[0..pathLen(p)], doc.pathSlice())) {
            idx = i;
            break;
        }
    }
    if (idx == null) {
        if (a.lsp_diag_count < a.lsp_diag_paths.len) {
            idx = a.lsp_diag_count;
            a.lsp_diag_count += 1;
        } else {
            idx = 0; // recycle the first slot (bounded ring)
        }
    }
    const i = idx.?;
    a.lsp_diag_paths[i] = @splat(0);
    const n = @min(doc.path_len, a.lsp_diag_paths[i].len - 1);
    @memcpy(a.lsp_diag_paths[i][0..n], doc.path[0..n]);
    a.lsp_diag_diags[i] = doc.*;
}

/// editor_manager hook: a buffer was opened.
pub fn onOpen(a: *App, path: []const u8, buf: *Buffer) void {
    if (!isTsPath(path)) return;
    const c = a.lsp orelse return; // not up yet: tick()'s lazy start + initial sync covers it
    if (bufferText(a, buf)) |text| {
        defer a.allocator.free(text);
        c.documentOpened(path, "typescript", text) catch {};
    }
}

/// editor_manager hook (afterEdit): debounced — keep only the newest
/// text of the last edited TS path; tick() sends it after the quiet gap.
pub fn onChange(a: *App, path: []const u8, buf: *Buffer) void {
    if (!isTsPath(path)) return;
    if (a.lsp == null) return;
    a.lsp_pending_buf.clearRetainingCapacity();
    a.lsp_pending_buf.ensureTotalCapacity(a.allocator, buf.len) catch return;
    a.lsp_pending_buf.items.len = buf.len;
    _ = buf.copyRange(0, buf.len, a.lsp_pending_buf.items);
    const n = @min(path.len, a.lsp_pending_path.len);
    @memcpy(a.lsp_pending_path[0..n], path[0..n]);
    a.lsp_pending_path_len = n;
    a.lsp_pending_at = viewport.qpcNow();
}

fn flushDidChange(a: *App) void {
    const c = a.lsp orelse return;
    const path = a.lsp_pending_path[0..a.lsp_pending_path_len];
    c.documentChanged(path, a.lsp_pending_buf.items) catch {};
    a.lsp_pending_path_len = 0;
    a.lsp_pending_buf.clearRetainingCapacity();
}

/// editor_manager hook: buffer closed.
pub fn onClose(a: *App, path: []const u8) void {
    if (!isTsPath(path)) return;
    if (a.lsp) |c| c.documentClosed(path) catch {};
    // Drop its diagnostics (swap-remove).
    var i: usize = 0;
    while (i < a.lsp_diag_count) {
        if (std.ascii.eqlIgnoreCase(a.lsp_diag_paths[i][0..pathLen(&a.lsp_diag_paths[i])], path)) {
            a.lsp_diag_count -= 1;
            a.lsp_diag_paths[i] = a.lsp_diag_paths[a.lsp_diag_count];
            a.lsp_diag_diags[i] = a.lsp_diag_diags[a.lsp_diag_count];
        } else {
            i += 1;
        }
    }
}

/// WM notify (diagnostics/hover arrived): drain now — keeps the UI
/// responsive without waiting for the 1s tick.
pub fn onNotify(a: *App) void {
    tick(a);
}

/// Diagnostics for a path (for painting; null = none).
pub fn diagsFor(a: *App, path: []const u8) ?*const client_mod.DocDiags {
    for (a.lsp_diag_paths[0..a.lsp_diag_count], 0..) |*p, i| {
        if (std.ascii.eqlIgnoreCase(p[0..pathLen(p)], path)) return &a.lsp_diag_diags[i];
    }
    return null;
}

/// Error+warning count across open files (status bar).
pub fn errorCount(a: *App) usize {
    var n: usize = 0;
    for (a.lsp_diag_diags[0..a.lsp_diag_count]) |*d| {
        for (d.diags[0..d.count]) |dg| {
            if (dg.severity <= 2) n += 1;
        }
    }
    return n;
}

/// Teardown (WM_DESTROY): stop the server, free everything.
pub fn shutdown(a: *App) void {
    if (a.lsp) |c| {
        c.deinit();
        a.allocator.destroy(c);
        a.lsp = null;
    }
    a.lsp_pending_buf.deinit(a.allocator);
    a.lsp_pending_path_len = 0;
    a.lsp_diag_count = 0;
}
