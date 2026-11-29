//! LSP high-level UI actions (Wave 2 DAG decoupling): sits ABOVE
//! `lsp/manager.zig`, `editor_manager.zig`, `history.zig`, and `viewport.zig`
//! so `lsp/manager.zig` never imports `editor_manager.zig` or `history.zig`.
const std = @import("std");

const app_mod = @import("../app.zig");
const manager = @import("manager.zig");
const protocol = @import("protocol.zig");
const editor_manager = @import("../editor_manager.zig");
const history = @import("../history.zig");
const viewport = @import("../viewport.zig");
const platform = @import("../platform/mod.zig");
const w = @import("../c.zig").w;
const i18n = @import("../i18n.zig");
const SmallBuf = @import("../small_buf.zig").SmallBuf;
const CursorEditPlan = @import("../editor.zig").CursorEditPlan;

const App = app_mod.App;

/// Periodic tick + notification drain: runs core LSP state sync and lands any
/// ready go-to-definition response via `jumpToDefinitionResult`.
pub fn tick(a: *App) void {
    manager.tickCore(a);
    var def_path: [2048]u8 = @splat(0);
    var def_line: u32 = 0;
    var def_col16: u32 = 0;
    if (manager.pollDefinition(a, &def_path, &def_line, &def_col16)) |plen| {
        jumpToDefinitionResult(a, def_path[0..plen], def_line, def_col16);
    }
}

/// WM notify (diagnostics/hover/definition/completion arrived): drain now —
/// keeps the UI responsive without waiting for the 1s tick.
pub fn onNotify(a: *App) void {
    tick(a);
}

/// Accept the selected label: replace the word prefix across every cursor.
pub fn acceptCompletion(a: *App, hwnd: w.HWND) void {
    if (!a.compl_open or a.compl_sel >= a.compl_count) return;
    var ab: [2048]u8 = undefined;
    if (!manager.complBelongsToActive(a, &ab)) { // P1: never accept cross-file
        manager.closeCompletion(a, hwnd);
        return;
    }
    const label = a.compl_labels[a.compl_sel];
    const buf = a.workspace.buffer;
    const ed = a.workspace.editor;
    const all = ed.allCursors();
    const n = all.len;
    if (n == 0) {
        manager.closeCompletion(a, hwnd);
        return;
    }
    var plans_stack: [64]CursorEditPlan = undefined;
    var plans_heap: ?[]CursorEditPlan = null;
    defer if (plans_heap) |h| ed.allocator.free(h);
    const plans: []CursorEditPlan = if (n <= 64) plans_stack[0..n] else blk: {
        plans_heap = ed.allocator.alloc(CursorEditPlan, n) catch {
            manager.closeCompletion(a, hwnd);
            return;
        };
        break :blk plans_heap.?;
    };
    var g_start: usize = 0;
    while (g_start < n) {
        var cur_start = all[g_start].start();
        while (cur_start > 0 and manager.isWordChar(buf.at(cur_start - 1))) cur_start -= 1;
        var cur_end = all[g_start].end();
        var g_end = g_start + 1;
        while (g_end < n) : (g_end += 1) {
            var next_start = all[g_end].start();
            while (next_start > 0 and manager.isWordChar(buf.at(next_start - 1))) next_start -= 1;
            const next_end = all[g_end].end();
            const overlaps = (next_start < cur_end) or
                (next_start == cur_end and (cur_start == cur_end or next_start == next_end));
            if (!overlaps) break;
            cur_start = @min(cur_start, next_start);
            cur_end = @max(cur_end, next_end);
        }
        plans[g_start] = .{
            .del_start = cur_start,
            .del_end = cur_end,
            .insert = label,
            .new_cursor = cur_start + label.len,
            .new_anchor = cur_start + label.len,
        };
        for (plans[g_start + 1 .. g_end]) |*noop| {
            noop.* = .{
                .del_start = cur_end,
                .del_end = cur_end,
                .insert = "",
                .new_cursor = cur_end,
                .new_anchor = cur_end,
            };
        }
        g_start = g_end;
    }
    ed.applyEditAcrossCursors(buf, plans) catch |err| {
        platform.trace("lsp acceptCompletion applyEditAcrossCursors failed: {}", .{err});
        a.notify.push(i18n.t(.n_op_failed));
    };
    manager.closeCompletion(a, hwnd);
    editor_manager.afterEdit(a, hwnd);
}

/// Land a definition answer: open the target file and jump to line/col.
pub fn jumpToDefinitionResult(a: *App, path: []const u8, line: u32, col16: u32) void {
    if (path.len == 0) return;
    // P2-18: push return anchor BEFORE jumping so Alt+- / goBack returns here.
    if (a.workspace.slots.items.len > 0) {
        history.pushCurrentBeforeJump(a);
    }
    editor_manager.openFile(a, path) catch return;
    const buf = a.workspace.buffer;
    const target_line = @min(line, buf.lineCount() -| 1);
    const line_start = buf.lineColToByte(target_line, 0);
    const line_len = buf.lineLenNoNewline(target_line);
    var lb: SmallBuf(u8, 8192) = .{};
    defer lb.deinit();
    const content = buf.lineContentInto(target_line, &lb);
    // UTF-16 units -> BYTE offset (review 2026-11-04 P0-1): the old call used
    // byteToUtf16Units (the inverse), which happens to be the identity on
    // ASCII lines but lands mid-multibyte-character on CJK/emoji lines.
    // utf16UnitsToByte clamps past-EOL columns itself.
    const col_byte = protocol.utf16UnitsToByte(content[0..@min(line_len, content.len)], col16);
    viewport.jumpToLineNoAnchor(a, target_line);
    a.workspace.editor.setSinglePos(line_start + col_byte);
    // Ensure horizontal/wrapped cursor visibility after landing on target col (P2-18).
    viewport.ensureCursorVisible(a);
    if (a.window.hwnd) |h| {
        editor_manager.updateTitle(a, h);
        app_mod.invalidate(a, h);
    }
}

test "lsp manager: overlapping multi-cursor acceptCompletion merges cleanly and undoes in 1 step" {
    const alloc = std.testing.allocator;
    const Buffer = @import("../buffer.zig").Buffer;
    const Editor = @import("../editor.zig").Editor;
    const CursorPos = @import("../editor.zig").CursorPos;

    var buf = try Buffer.init(alloc, "pr + pr");
    defer buf.deinit();
    var ed = Editor.init(alloc, &buf);
    defer ed.deinit();

    var a: App = .{};
    a.allocator = alloc;
    defer a.deferred.deinit(alloc);
    defer a.workspace.slots.deinit(alloc);
    try a.workspace.slots.append(alloc, .{ .buffer = &buf, .editor = &ed });
    a.workspace.active = 0;
    a.workspace.buffer = &buf;
    a.workspace.editor = &ed;

    // Two cursors inside the first "pr" (byte 1 and byte 2) + one in the second "pr" (byte 7).
    const cs = [_]CursorPos{
        .{ .cursor = 1, .anchor = 1, .seq = 1 },
        .{ .cursor = 2, .anchor = 2, .seq = 2 },
        .{ .cursor = 7, .anchor = 7, .seq = 3 },
    };
    try ed.setCursors(&cs, 0, 2);

    a.compl_open = true;
    a.compl_count = 1;
    a.compl_sel = 0;
    a.compl_labels[0] = "print";
    a.compl_path_len = 0;

    acceptCompletion(&a, null);
    var out: [64]u8 = undefined;
    try std.testing.expectEqualStrings("print + print", buf.copyRange(0, buf.len, &out));
    try std.testing.expectEqual(@as(usize, 2), ed.cursorCount());
    try std.testing.expectEqual(@as(usize, 5), ed.allCursors()[0].cursor);
    try std.testing.expectEqual(@as(usize, 13), ed.allCursors()[1].cursor);

    try ed.undo();
    try std.testing.expectEqualStrings("pr + pr", buf.copyRange(0, buf.len, &out));
    try std.testing.expectEqual(@as(usize, 3), ed.cursorCount());

    // Also test |pr (0) + pr| (2) boundary overlap: must not double-insert.
    try ed.setCursors(&[_]CursorPos{
        .{ .cursor = 0, .anchor = 0, .seq = 10 },
        .{ .cursor = 2, .anchor = 2, .seq = 11 },
    }, 0, 1);
    a.compl_open = true;
    a.compl_count = 1;
    a.compl_sel = 0;
    a.compl_labels[0] = "print";
    acceptCompletion(&a, null);
    try std.testing.expectEqualStrings("print + pr", buf.copyRange(0, buf.len, &out));
    try std.testing.expectEqual(@as(usize, 1), ed.cursorCount());
    try std.testing.expectEqual(@as(usize, 5), ed.allCursors()[0].cursor);
}

test "lsp manager: jumpToDefinitionResult applies def_col via UTF-16 conversion and frees >8KB line with buf.allocator" {
    const alloc = std.testing.allocator;
    const Buffer = @import("../buffer.zig").Buffer;
    const Editor = @import("../editor.zig").Editor;

    // Distinct buffer allocator to verify lineContentInto/SmallBuf frees with buf.allocator (not a.allocator).
    var buf_arena = std.heap.ArenaAllocator.init(alloc);
    defer buf_arena.deinit();

    var long_line: [9000]u8 = undefined;
    @memset(long_line[0..8900], ' ');
    // "😀" is 4 UTF-8 bytes / 2 UTF-16 units; "fn" follows at byte 8904 (UTF-16 col 8902).
    @memcpy(long_line[8900..8904], "😀");
    @memcpy(long_line[8904..8906], "fn");
    @memset(long_line[8906..], ' ');

    var initial = try alloc.alloc(u8, 4 + long_line.len);
    defer alloc.free(initial);
    @memcpy(initial[0..4], "top\n");
    @memcpy(initial[4..], &long_line);

    var buf = try Buffer.init(buf_arena.allocator(), initial);
    defer buf.deinit();
    var ed = Editor.init(alloc, &buf);
    defer ed.deinit();

    var a: App = .{};
    a.allocator = alloc;
    a.renderer.line_height = 20.0;
    a.viewport.char_advance = 8.0;
    a.window.client_w = 800;
    a.window.client_h = 600;
    defer {
        if (a.layout.wrap_first_row.len > 0) {
            std.heap.page_allocator.free(a.layout.wrap_first_row);
            a.layout.wrap_first_row = &.{};
        }
        a.deferred.deinit(alloc);
        a.workspace.slots.deinit(alloc);
    }
    var p_buf = "C:\\proj\\def.ts".*;
    try a.workspace.slots.append(alloc, .{ .buffer = &buf, .editor = &ed, .path = &p_buf });
    a.workspace.active = 0;
    a.workspace.buffer = &buf;
    a.workspace.editor = &ed;

    // Jump to line 1, UTF-16 column 8902 -> byte 8904 on line 1 (offset 4 + 8904 = 8908).
    jumpToDefinitionResult(&a, "C:\\proj\\def.ts", 1, 8902);
    try std.testing.expectEqual(@as(usize, 4 + 8904), ed.focusCursor().cursor);
    // P2-18: return anchor recorded in history AND horizontal scroll adjusted for far column.
    try std.testing.expectEqual(@as(usize, 1), a.workspace.cursor_hist_len);
    try std.testing.expectEqual(@as(usize, 0), a.workspace.cursor_hist[0].line);
    try std.testing.expect(ed.viewport.scroll_x_target > 0.0 or ed.viewport.scroll_x > 0.0);
}

test "lsp actions: tick drains definition answer to jump and pushes toast on empty result" {
    const alloc = std.testing.allocator;
    const Buffer = @import("../buffer.zig").Buffer;
    const Editor = @import("../editor.zig").Editor;
    const client_mod = @import("client.zig");

    var buf = try Buffer.init(alloc, "line0\nconst target = 1;\n");
    defer buf.deinit();
    var ed = Editor.init(alloc, &buf);
    defer ed.deinit();

    var a: App = .{};
    a.allocator = alloc;
    a.qpc_freq = 10_000_000;
    a.renderer.line_height = 20.0;
    a.viewport.char_advance = 8.0;
    a.window.client_w = 800;
    a.window.client_h = 600;
    a.layout.project_root = @constCast("C:\\proj");
    defer {
        a.layout.project_root = null;
        manager.shutdown(&a);
        a.deferred.deinit(alloc);
        a.workspace.slots.deinit(alloc);
    }

    var p_buf = "C:\\proj\\def_tick.ts".*;
    try a.workspace.slots.append(alloc, .{ .buffer = &buf, .editor = &ed, .path = &p_buf });
    a.workspace.active = 0;
    a.workspace.buffer = &buf;
    a.workspace.editor = &ed;

    const c = try alloc.create(client_mod.Client);
    c.* = client_mod.Client.init(alloc);
    c.state.store(.running, .release);
    try c.documentOpened("C:\\proj\\def_tick.ts", "typescript", "line0\nconst target = 1;\n");

    var srv = manager.Server{ .def = &manager.builtin_defs[0], .client = c };
    const root = "C:\\proj";
    srv.root_len = root.len;
    @memcpy(srv.root[0..root.len], root);
    try a.lsp_servers.append(alloc, srv);

    // 1. Found definition lands caret on line 1, col 6 ("target").
    a.lsp_def_req = a.nextLspDefSerial();
    var msg_buf: [256]u8 = undefined;
    const found_msg = try std.fmt.bufPrint(
        &msg_buf,
        "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"uri\":\"file:///C:/proj/def_tick.ts\",\"range\":{{\"start\":{{\"line\":1,\"character\":6}},\"end\":{{\"line\":1,\"character\":12}}}}}}}}",
        .{a.lsp_def_req},
    );
    c.handleMessage(found_msg);
    tick(&a);
    try std.testing.expectEqual(@as(u64, 0), a.lsp_def_req);
    try std.testing.expectEqual(@as(usize, 6 + 6), ed.focusCursor().cursor);

    // 2. Empty definition result clears lsp_def_req without moving caret.
    a.lsp_def_req = a.nextLspDefSerial();
    const empty_msg = try std.fmt.bufPrint(
        &msg_buf,
        "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":[]}}",
        .{a.lsp_def_req},
    );
    c.handleMessage(empty_msg);
    onNotify(&a);
    try std.testing.expectEqual(@as(u64, 0), a.lsp_def_req);
    try std.testing.expectEqual(@as(usize, 6 + 6), ed.focusCursor().cursor);
}
