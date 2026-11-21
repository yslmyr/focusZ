//! E2E against a REAL typescript-language-server (the acceptance gate for
//! the LSP branch): spawn, initialize handshake, didOpen -> diagnostics,
//! didChange -> diagnostics clear, orderly shutdown. Skips when no server
//! is installed/detected (CI machines without TS).
const std = @import("std");
const client_mod = @import("client.zig");
const platform = @import("../platform/mod.zig");
const w = @import("../c.zig").w;
const wchar = @import("../wchar.zig");

const root_dir = "test_lsp_e2e";
const bad_name = root_dir ++ "\\bad.ts";

var g_dir_w: [64:0]u16 = @splat(0);
var g_ts_w: [64:0]u16 = @splat(0);
var g_bad_w: [64:0]u16 = @splat(0);

/// Diagnostics are stored under ABSOLUTE paths (URIs are absolute);
/// the fixture's relative name resolves against the CWD for queries.
var g_bad_abs: [1100]u8 = undefined;
var g_bad_abs_len: usize = 0;
fn badAbs() []const u8 {
    return g_bad_abs[0..g_bad_abs_len];
}

fn writeFixture(bad: bool) !void {
    _ = platform.createDirectory(&g_dir_w); // ERROR_ALREADY_EXISTS is fine
    if (!platform.writeSmallFile(&g_ts_w, "{\"compilerOptions\":{\"strict\":true}}")) return error.WriteFailed;
    const content: []const u8 = if (bad)
        "const x: number = \"not a number\";\n"
    else
        "const x: number = 42;\n";
    if (!platform.writeSmallFile(&g_bad_w, content)) return error.WriteFailed;
}

test "typescript-language-server end to end: handshake, diagnostics, fix, shutdown" {
    const alloc = std.testing.allocator;
    var cmd_buf: [1024]u8 = undefined;
    var ts_buf: [600]u8 = undefined;
    const cmd = client_mod.detectTypeScriptServer(&cmd_buf, &ts_buf) orelse {
        return error.SkipZigTest; // no TS server on this machine
    };

    _ = wchar.toUtf16Z(g_dir_w[0..], root_dir) catch return error.SkipZigTest;
    _ = wchar.toUtf16Z(g_ts_w[0..], root_dir ++ "\\tsconfig.json") catch return error.SkipZigTest;
    _ = wchar.toUtf16Z(g_bad_w[0..], bad_name) catch return error.SkipZigTest;
    {
        var cwd_w: [1024]u16 = undefined;
        const n = platform.getCurrentDirectory(1024, &cwd_w);
        var cwd_u8: [1024 * 3]u8 = undefined;
        const cwd_len = if (n > 0 and n < 1024) (wchar.utf16LeToUtf8Bounded(&cwd_u8, cwd_w[0..n]) catch 0) else 0;
        const total = cwd_len + 1 + bad_name.len;
        if (total > g_bad_abs.len) return error.SkipZigTest;
        g_bad_abs_len = total;
        g_bad_abs[cwd_len] = '\\';
        @memcpy(g_bad_abs[0..cwd_len], cwd_u8[0..cwd_len]);
        @memcpy(g_bad_abs[cwd_len + 1 ..][0..bad_name.len], bad_name);
    }
    try writeFixture(true);
    defer {
        _ = platform.deleteFile(&g_bad_w);
        _ = platform.deleteFile(&g_ts_w);
        _ = platform.removeDirectory(&g_dir_w);
    }

    var c = client_mod.Client.init(alloc);
    // NOTE: Client.init's allocations use `alloc` (testing allocator); the
    // reader thread must be joined before the test ends — stop() does.
    // The probe NUL-terminates ts_buf when a TypeScript library was found.
    {
        var ts_len: usize = 0;
        while (ts_len < ts_buf.len and ts_buf[ts_len] != 0) ts_len += 1;
        if (ts_len > 0 and ts_len <= c.tsserver_path.len) {
            @memcpy(c.tsserver_path[0..ts_len], ts_buf[0..ts_len]);
            c.tsserver_len = @intCast(ts_len);
        }
    }
    try c.start(cmd, root_dir, null, 0);
    defer c.deinit(); // stop() joins threads; deinit frees splitter/pending buffers (the leak guard)
    // Wait for the initialize handshake (a cold tsserver load can take a
    // while on the first run).
    {
        var waited: u32 = 0;
        while (c.getState() != .running and waited < 60000) : (waited += 50) platform.sleepMs(50);
        try std.testing.expectEqual(client_mod.State.running, c.getState());
    }

    // didOpen a file with a type error; poll for a NON-empty diagnostic
    // batch (the server publishes an initial empty batch first).
    try c.documentOpened(badAbs(), "typescript", "const x: number = \"not a number\";\n");
    var got: client_mod.DocDiags = .{};
    var deadline: u32 = 0;
    var found_nonempty = false;
    outer: while (deadline < 30000) : (deadline += 50) {
        platform.sleepMs(50);
        while (c.takeDiagnostics(badAbs(), &got)) {
            if (got.count > 0) {
                found_nonempty = true;
                break :outer;
            }
            // empty batch: keep waiting for the real one
        }
    }
    try std.testing.expect(found_nonempty);

    // The diagnostic: line 0, severity error(1), mentions the type.
    const d = got.diags[0];
    try std.testing.expectEqual(@as(u32, 0), d.line);
    try std.testing.expectEqual(@as(u8, 1), d.severity);
    try std.testing.expect(d.msg_len > 0);
    try std.testing.expect(std.mem.indexOf(u8, d.msg[0..d.msg_len], "Type") != null or
        std.mem.indexOf(u8, d.msg[0..d.msg_len], "type") != null or
        std.mem.indexOf(u8, d.msg[0..d.msg_len], "'string'") != null);

    // Fix the file -> diagnostics clear (empty batch for the same path).
    try writeFixture(false);
    try c.documentChanged(badAbs(), "const x: number = 42;\n");
    var cleared = false;
    deadline = 0;
    outer2: while (deadline < 30000) : (deadline += 50) {
        platform.sleepMs(50);
        while (c.takeDiagnostics(badAbs(), &got)) {
            if (got.count == 0) {
                cleared = true;
                break :outer2;
            }
        }
    }
    try std.testing.expect(cleared);

    // Orderly shutdown: stop() sends shutdown+exit; the process must be
    // gone by the time stop() returns (it terminates only as the last
    // resort — assert we never had to: state flips on reader EOF).
    c.stop();
    try std.testing.expectEqual(client_mod.State.stopped, c.getState());
    try std.testing.expect(c.reader == null);
}

test {
    _ = @import("manager.zig");
}
