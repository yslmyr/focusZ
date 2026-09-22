// build output panel (focus's build panel): commands run on a background
// thread (focus build_threadproc) — output streams into the panel live via
// WM_APP_BUILD_OUTPUT, WM_APP_BUILD_DONE finalizes (summary, error parse,
// notification), and the kill command terminates the job object.
const std = @import("std");

const file_io = @import("file_io.zig");
const commands = @import("commands.zig");
const wchar = @import("wchar.zig");
const palette = @import("palette.zig");
const build = @import("build_system.zig");
const regex = @import("regex.zig");
const theme = @import("theme.zig");
const highlight = @import("highlight.zig");
const langs_data = @import("langs_data.zig");
const app_mod = @import("app.zig");

const App = app_mod.App;
const w = @import("c.zig").w;
const platform = @import("platform/mod.zig");

const viewport = @import("viewport.zig");
const PaneRect = viewport.PaneRect;

const clampScroll = @import("viewport.zig").clampScroll;
const invalidate = @import("paint.zig").invalidate;
const openFile = @import("editor_manager.zig").openFile;
const updateTitle = @import("editor_manager.zig").updateTitle;
const visibleRows = @import("viewport.zig").visibleRows;

const WM_APP_BUILD_OUTPUT = build.WM_APP_BUILD_OUTPUT;
const WM_APP_BUILD_DONE = build.WM_APP_BUILD_DONE;

/// F5: run the default build command (focus: `build` runs the default one —
/// the first [[build commands]] entry, or the defaults-only synthesized one).
pub fn runBuild(a: *App, hwnd: w.HWND) void {
    runBuildIndex(a, hwnd, 0);
}

/// Launch build_commands[index] on the background thread.
pub fn runBuildIndex(a: *App, hwnd: w.HWND, index: usize) void {
    if (a.build.running) {
        a.notify.push("Build already running (build_kill_running_command to stop)");
        return;
    }
    const cfg: build.BuildCommandCfg = if (index < a.build_commands.len) a.build_commands[index] else .{};
    if (cfg.build_command.len == 0 and cfg.run_command.len == 0 and index >= a.build_commands.len) {
        // no config at all: fall back to the obvious default
        startBuildThread(a, hwnd, "Build", "zig build", "", "", "", 0) catch {
            a.notify.push("failed to spawn build thread");
        };
        return;
    }
    if (cfg.build_command.len == 0 and cfg.run_command.len == 0) {
        a.notify.push("build_command or run_command must be set in the config");
        return;
    }
    startBuildThread(
        a,
        hwnd,
        cfg.name,
        cfg.build_command,
        cfg.build_working_dir,
        cfg.run_command,
        cfg.run_working_dir,
        cfg.timeout_in_seconds,
    ) catch a.notify.push("failed to spawn build thread");
}

fn startBuildThread(
    a: *App,
    hwnd: w.HWND,
    name: []const u8,
    build_command: []const u8,
    build_working_dir: []const u8,
    run_command: []const u8,
    run_working_dir: []const u8,
    timeout_s: i64,
) !void {
    const alloc = a.allocator;
    const work = try alloc.create(build.ThreadWork);
    errdefer alloc.destroy(work);

    // Thread-owned copies: the config strings may be replaced/freed while
    // the build runs (focus copies every field into Build_Thread_Work).
    const name_c = try alloc.dupe(u8, name);
    errdefer alloc.free(name_c);
    const bc = try alloc.dupe(u8, build_command);
    errdefer alloc.free(bc);
    const bwd = try alloc.dupe(u8, build_working_dir);
    errdefer alloc.free(bwd);
    const rc = try alloc.dupe(u8, run_command);
    errdefer alloc.free(rc);
    const rwd = try alloc.dupe(u8, run_working_dir);
    errdefer alloc.free(rwd);

    work.* = .{
        .alloc = alloc,
        .hwnd = a.window.hwnd,
        .name = name_c,
        .build_command = bc,
        .build_working_dir = bwd,
        .run_command = rc,
        .run_working_dir = rwd,
        // focus: 0 means "no timeout" — people expect that, not instant kill
        .timeout_ms = if (timeout_s > 0) timeout_s * 1000 else -1,
    };

    // reset the panel for the new run (focus: build_clear_output + header)
    if (a.build.name_owned) alloc.free(a.build.name);
    a.build.name = try alloc.dupe(u8, name);
    a.build.name_owned = true;
    a.build.out.clearRetainingCapacity();
    a.build.text = &.{};
    a.build.error_count = 0;
    a.build.error_idx = 0;
    a.build.running = true;
    a.build.visible = true;

    a.build_thread = std.Thread.spawn(.{}, build.threadMain, .{work}) catch |e| {
        a.build.running = false;
        build.freeWork(alloc, work);
        return e;
    };
    a.build_work = work;

    clampScroll(
        a,
    );
    invalidate(a, hwnd);
}

/// WM_APP_BUILD_OUTPUT: move pending bytes from the thread into the panel
/// (focus: build_system_update drains the mutex-guarded String_Builder).
pub fn drainBuildOutput(a: *App, hwnd: w.HWND) void {
    const work = a.build_work orelse return;
    work.lock();
    if (work.pending.items.len == 0) {
        work.unlock();
        return;
    }
    const bytes = work.pending.toOwnedSlice(a.allocator) catch {
        // drop the buffer so the run isn't stuck carrying it
        work.pending.clearRetainingCapacity();
        work.unlock();
        return;
    };
    work.unlock();
    defer a.allocator.free(bytes);
    a.build.out.appendSlice(a.allocator, bytes) catch {};
    a.build.text = a.build.out.items;
    invalidate(a, hwnd);
}

/// WM_APP_BUILD_DONE: join the thread, print the summary line, parse errors,
/// notify, and free the work struct (focus: the finished-work branch of
/// build_system_update).
pub fn finishBuild(a: *App, hwnd: w.HWND) void {
    const work = a.build_work orelse return;
    if (a.build_thread) |t| {
        t.join();
        a.build_thread = null;
    }
    a.build_work = null;
    a.build.running = false;

    // last chunks may have landed between the final OUTPUT post and DONE
    {
        work.lock();
        const bytes = work.pending.toOwnedSlice(a.allocator) catch &.{};
        work.unlock();
        defer if (bytes.len > 0) a.allocator.free(bytes);
        a.build.out.appendSlice(a.allocator, bytes) catch {};
    }

    var sbuf: [256]u8 = undefined;
    const secs = @as(f64, @floatFromInt(work.elapsed_ms)) / 1000.0;
    const summary: []const u8 = if (work.killed)
        "\nKILLED"
    else if (work.timed_out)
        "\nTIMED OUT"
    else if (work.launch_failed)
        std.fmt.bufPrint(&sbuf, "\nERROR: couldn't launch '{s}'", .{
            if (work.build_command.len > 0) work.build_command else work.run_command,
        }) catch "\nERROR: couldn't launch"
    else if (work.build_exit_code != 0)
        std.fmt.bufPrint(&sbuf, "\nexit code {d} in {d:.1}s", .{ work.build_exit_code, secs }) catch ""
    else
        std.fmt.bufPrint(&sbuf, "\nFinished in {d:.1}s", .{secs}) catch "";
    a.build.out.appendSlice(a.allocator, summary) catch {};
    a.build.text = a.build.out.items;

    a.build.error_count = build.parseErrors(a.build.text, &a.build.errors);
    a.build.error_idx = 0;
    // Opt-in diagnostics (FOCUSZ_TRACE): the controlled driver asserts the
    // whole build lifecycle on this line instead of guessing from pixels.
    @import("render.zig").trace("build done exit={d} errors={d} bytes={d}", .{
        work.build_exit_code,
        a.build.error_count,
        a.build.text.len,
    });

    var msg: [96]u8 = undefined;
    const note = blk: {
        if (work.killed) break :blk "Build killed";
        if (work.timed_out) break :blk "Build TIMED OUT";
        if (work.launch_failed) break :blk "Couldn't launch build command";
        if (work.build_exit_code != 0) {
            break :blk std.fmt.bufPrint(&msg, "{s}: exit {d}", .{ work.name, work.build_exit_code }) catch "Build failed";
        }
        const plural: []const u8 = if (a.build.error_count == 1) "" else "s";
        break :blk std.fmt.bufPrint(&msg, "{s}: {d} error{s}", .{ work.name, a.build.error_count, plural }) catch "Build finished";
    };
    a.notify.push(note);

    build.freeWork(a.allocator, work);
    invalidate(a, hwnd);
}

/// Shutdown path (WM_DESTROY): kill the tree, join, free (focus:
/// deinit_build_system).
pub fn shutdownBuild(a: *App) void {
    if (a.build_work) |work| {
        build.requestKill(work);
        if (a.build_thread) |t| t.join();
        a.build_thread = null;
        a.build_work = null;
        build.freeWork(a.allocator, work);
    }
}

pub fn killRunningBuild(a: *App, hwnd: w.HWND) void {
    const work = a.build_work orelse {
        a.notify.push("No command is currently running");
        return;
    };
    build.requestKill(work);
    invalidate(a, hwnd);
}

pub fn gotoBuildError(a: *App, hwnd: w.HWND, forward: bool) void {
    if (a.build.error_count == 0) return;
    if (forward) {
        a.build.error_idx = (a.build.error_idx + 1) % a.build.error_count;
    } else {
        a.build.error_idx = (a.build.error_idx + a.build.error_count - 1) % a.build.error_count;
    }
    const err = a.build.errors[a.build.error_idx];
    // Opt-in diagnostics (FOCUSZ_TRACE): exact error-navigation evidence (the
    // pixel effect is only a caret move when the target file is already open).
    @import("render.zig").trace("build error jump file={s} line={d} idx={d}/{d}", .{
        err.file,
        err.line,
        a.build.error_idx,
        a.build.error_count,
    });
    openFile(a, err.file) catch {
        // relative path? try as-is relative to cwd (already the case)
        return;
    };
    const line = @min(err.line -| 1, a.workspace.buffer.lineCount() -| 1);
    a.workspace.editor.clearExtraCursors();
    a.workspace.editor.cursor = a.workspace.buffer.lineColToByte(line, 0);
    a.workspace.editor.anchor = a.workspace.editor.cursor;
    const rows = visibleRows(
        a,
    );
    // wrap: scroll in VISUAL rows — start at the target line's first segment
    a.workspace.editor.viewport.scroll_line = viewport.lineStartRow(a, line) -| (rows / 2);
    clampScroll(
        a,
    );
    updateTitle(a, hwnd);
    invalidate(a, hwnd);
}
