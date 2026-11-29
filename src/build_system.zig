// Build system (focus's build_system.jai model, c8):
// - [[build commands]] config sections are parsed by config.zig into
// BuildCommandCfg lists owned by App (focus: parse_build_line).
// - Commands run on a dedicated thread (focus: Thread_Group, 1 thread).
// Each phase spawns via CreateProcessW with stdout+stderr merged into ONE
// overlapped named pipe (focus: create_process_with_single_output_pipe),
// assigned to a Job Object with KILL_ON_JOB_CLOSE so children never
// outlive the editor; the kill path is TerminateJobObject (focus:
// build_kill_running_command -> kill_process).
// - The thread buffers output in `pending` under `mutex`; the UI thread
// drains it on WM_APP_BUILD_OUTPUT and finalizes on WM_APP_BUILD_DONE
// (focus: build_mutex + stdout String_Builder + build_system_update).
// - `parseErrors` extracts file:line[:col] references for jump navigation.
const std = @import("std");

const wchar = @import("wchar.zig");
const Allocator = std.mem.Allocator;
const w = @import("c.zig").w;
const platform = @import("platform/mod.zig");

/// Posted by the build thread when output is pending (WM_APP+1 is taken by
/// the async file loader).
pub const WM_APP_BUILD_OUTPUT = w.WM_APP + 2;
pub const WM_APP_BUILD_DONE = w.WM_APP + 3;

/// A parsed key combination. The types live in the event layer
/// (input/keymap.zig) so config.zig and the key tables share one definition:
/// user bindings and build-command bindings are matched by the same code.
pub const KeyCombo = @import("input/keymap.zig").KeyCombo;

/// One [[build commands]] entry (focus: Build_Command). Empty strings mean
/// unset. A command with no build_command and no run_command is skipped by
/// the config loader.
pub const BuildCommandCfg = struct {
    name: []const u8 = "Build",
    build_command: []const u8 = "",
    run_command: []const u8 = "",
    build_working_dir: []const u8 = "",
    run_working_dir: []const u8 = "",
    /// 0 = no timeout (focus converts 0 to -1 = wait forever). Applies to
    /// the build phase only, like focus.
    timeout_in_seconds: i64 = 0,
};

/// A key binding attached to a build command via `key_binding:` inside its
/// [[build commands]] sub-section (focus: add_keymap_for_build_command).
/// `index` refers to App.build_commands; 0 is also used for the synthesized
/// defaults-only command when no named sections exist.
pub const BuildKeyBinding = @import("input/keymap.zig").BuildBinding;

/// Shared between the UI thread and the build thread. The thread owns the
/// process handles and appends output; the UI thread reads `pending` (under
/// `mutex`), requests kills via `kill_requested`/TerminateJobObject, and
/// frees the whole struct on WM_APP_BUILD_DONE after joining the thread.
pub const ThreadWork = struct {
    alloc: Allocator,
    hwnd: w.HWND, // PostMessage target (both directions)
    name: []u8,
    build_command: []u8,
    build_working_dir: []u8,
    run_command: []u8, // empty = no run phase
    run_working_dir: []u8,
    timeout_ms: i64, // build phase only; < 0 = none

    mutex: w.SRWLOCK = std.mem.zeroes(w.SRWLOCK), // zeroed SRWLOCK is initialized
    pending: std.ArrayList(u8) = .empty,
    hproc: w.HANDLE = null, // current child (guarded by mutex)
    hjob: w.HANDLE = null,
    kill_requested: bool = false,
    // build-thread-only: trailing partial UTF-8 sequence from the last chunk
    carry: [4]u8 = undefined,
    carry_len: u8 = 0,

    // completion summary — written by the thread before the DONE post,
    // read by the UI thread after joining it.
    killed: bool = false,
    timed_out: bool = false,
    launch_failed: bool = false,
    build_exit_code: u32 = 0,
    run_exit_code: u32 = 0,
    elapsed_ms: u64 = 0,

    pub fn lock(self: *ThreadWork) void {
        w.AcquireSRWLockExclusive(&self.mutex);
    }

    pub fn unlock(self: *ThreadWork) void {
        w.ReleaseSRWLockExclusive(&self.mutex);
    }
};

pub fn freeWork(alloc: Allocator, work: *ThreadWork) void {
    work.pending.deinit(alloc);
    alloc.free(work.name);
    alloc.free(work.build_command);
    alloc.free(work.build_working_dir);
    if (work.run_command.len > 0) alloc.free(work.run_command);
    if (work.run_working_dir.len > 0) alloc.free(work.run_working_dir);
    alloc.destroy(work);
}

fn emit(work: *ThreadWork, s: []const u8) void {
    if (s.len == 0) return;
    work.lock();
    defer work.unlock();
    work.pending.appendSlice(work.alloc, s) catch |err| {
        platform.trace("build_system emit appendSlice failed: {}", .{err});
    };
}

/// Append one output chunk, CR-stripped and UTF-8-sanitized: children on
/// Chinese Windows emit GBK console output, and the renderer's UTF-8 walker
/// panics on invalid sequences. Invalid bytes become U+FFFD; a sequence
/// truncated at the chunk edge is carried into `carry` for the next chunk
/// (a codepoint can straddle pipe reads).
fn emitChunk(work: *ThreadWork, chunk: []const u8) void {
    var combined: [8200]u8 = undefined;
    var total: usize = work.carry_len;
    if (work.carry_len > 0) @memcpy(combined[0..work.carry_len], work.carry[0..work.carry_len]);
    work.carry_len = 0;
    const cl = @min(chunk.len, combined.len - total);
    @memcpy(combined[total .. total + cl], chunk[0..cl]);
    total += cl;

    // worst case: every byte becomes a 3-byte replacement char
    var out: [24608]u8 = undefined;
    var n: usize = 0;
    var i: usize = 0;
    while (i < total) {
        const b = combined[i];
        if (b == '\r') {
            i += 1;
            continue;
        }
        if (b < 0x80) {
            out[n] = b;
            n += 1;
            i += 1;
            continue;
        }
        const seq_len = std.unicode.utf8ByteSequenceLength(b) catch {
            out[n] = 0xEF;
            out[n + 1] = 0xBF;
            out[n + 2] = 0xBD;
            n += 3;
            i += 1;
            continue;
        };
        if (i + seq_len > total) {
            // partial sequence at the edge: carry it (verified UTF-8 chunks
            // only hit this when a codepoint splits across reads)
            @memcpy(work.carry[0 .. total - i], combined[i..total]);
            work.carry_len = @intCast(total - i);
            break;
        }
        if (std.unicode.utf8Decode(combined[i .. i + seq_len])) |_| {
            @memcpy(out[n .. n + seq_len], combined[i .. i + seq_len]);
            n += seq_len;
            i += seq_len;
        } else |_| {
            out[n] = 0xEF;
            out[n + 1] = 0xBF;
            out[n + 2] = 0xBD;
            n += 3;
            i += 1; // skip the lead byte; continuation bytes get re-examined
        }
    }
    if (n > 0) emit(work, out[0..n]);
}

/// A phase ended with an unterminated sequence in the carry: emit one
/// replacement char so it can't bleed into the summary line.
fn flushCarry(work: *ThreadWork) void {
    if (work.carry_len == 0) return;
    work.carry_len = 0;
    emit(work, "\u{FFFD}");
}

/// UI thread: request termination of the running command (focus:
/// build_kill_running_command locks the mutex and kills running_process).
pub fn requestKill(work: *ThreadWork) void {
    work.lock();
    defer work.unlock();
    work.kill_requested = true;
    // Kill BOTH the job and the direct child: an AssignProcessToJobObject
    // that failed leaves an EMPTY job whose TerminateJobObject "succeeds"
    // while killing nothing (and the else-if below never ran), and a
    // grandchild that escaped the job can hold the pipe write end forever
    // (adversarial review r2, P1-4).
    if (work.hjob != null) {
        _ = w.TerminateJobObject(work.hjob, 1);
    }
    if (work.hproc != null) {
        _ = w.TerminateProcess(work.hproc, 1);
    }
}

var pipe_serial = std.atomic.Value(u64).init(0);

fn utf8ToUtf16Z(comptime N: usize, buf: *[N:0]u16, s: []const u8) ?usize {
    // wchar.toUtf16Z bounds-checks BEFORE writing (the raw conversion
    // function does not) and writes the NUL itself.
    return wchar.toUtf16Z(buf[0..], s) catch null;
}

const PipePair = struct {
    ours: w.HANDLE, // stays in this process
    child: w.HANDLE, // becomes the child's stdio handle (inheritable)
};

/// Named-pipe pair via CreateNamedPipeW + CreateFileW so OUR end can be
/// opened FILE_FLAG_OVERLAPPED (anonymous CreatePipe handles cannot).
/// `inbound` = data flows child -> us (stdout); otherwise us -> child
/// (stdin; we never write, we just close our end so the child sees EOF).
fn createPipePair(inbound: bool, inherit_client: bool) !PipePair {
    const serial = pipe_serial.fetchAdd(1, .monotonic);
    var name8: [96]u8 = undefined;
    const name = std.fmt.bufPrint(
        &name8,
        "\\\\.\\pipe\\focusZ_build_{d}_{d}",
        .{ w.GetCurrentProcessId(), serial },
    ) catch return error.BadName;
    var name_buf: [96:0]u16 = undefined;
    if (utf8ToUtf16Z(96, &name_buf, name) == null) return error.BadName;
    var sa = w.SECURITY_ATTRIBUTES{
        .nLength = @sizeOf(w.SECURITY_ATTRIBUTES),
        .lpSecurityDescriptor = null,
        .bInheritHandle = 1,
    };
    // Parent end (server) is ALWAYS non-inheritable; child end (client) is
    // inheritable iff inherit_client is set (both stdout and stdin).
    const open_mode: u32 = if (inbound) w.PIPE_ACCESS_INBOUND | w.FILE_FLAG_OVERLAPPED else w.PIPE_ACCESS_OUTBOUND;
    const server = w.CreateNamedPipeW(
        @ptrCast(name_buf[0..].ptr),
        open_mode,
        w.PIPE_TYPE_BYTE | w.PIPE_READMODE_BYTE | w.PIPE_WAIT,
        1,
        8192,
        8192,
        0,
        null,
    );
    if (server == w.INVALID_HANDLE_VALUE or server == null) return error.PipeCreateFailed;
    errdefer _ = platform.closeHandle(server);
    if (w.SetHandleInformation(server, w.HANDLE_FLAG_INHERIT, 0) == 0) return error.PipeCreateFailed;
    const client_access: u32 = if (inbound) w.GENERIC_WRITE else w.GENERIC_READ;
    const client = platform.createFileW(
        @ptrCast(name_buf[0..].ptr),
        client_access,
        0,
        if (inherit_client) &sa else null,
        w.OPEN_EXISTING,
        0,
        null,
    );
    if (client == w.INVALID_HANDLE_VALUE or client == null) return error.PipeConnectFailed;
    return .{ .ours = server, .child = client };
}

const PhaseResult = enum { exited, launch_failed, killed, timed_out };

const Spawned = struct {
    hproc: w.HANDLE,
    hthread: w.HANDLE,
    hjob: w.HANDLE,
    out_read: w.HANDLE, // our overlapped read end
};

/// CreateProcessW with merged stdio pipes + job object (focus:
/// create_process_with_single_output_pipe). Our copies of the child-side
/// handles are closed on return so EOF works.
fn spawnChild(work: *ThreadWork, command: []const u8, working_dir: []const u8) !Spawned {
    var cl_buf: [4096:0]u16 = undefined;
    if (utf8ToUtf16Z(4096, &cl_buf, command) == null) return error.TooLong;
    var dir_buf: [1024:0]u16 = undefined;
    var dir_ptr: ?[*:0]const u16 = null;
    if (working_dir.len > 0) {
        if (utf8ToUtf16Z(1024, &dir_buf, working_dir) == null) return error.BadDir;
        dir_ptr = @ptrCast(&dir_buf);
    }

    const out = try createPipePair(true, true);
    errdefer { // every early exit below must release the pipe pair
        _ = platform.closeHandle(out.ours);
        _ = platform.closeHandle(out.child);
    }
    const stdin = try createPipePair(false, true);
    errdefer {
        _ = platform.closeHandle(stdin.ours);
        _ = platform.closeHandle(stdin.child);
    }

    var si = w.STARTUPINFOW{
        .cb = @sizeOf(w.STARTUPINFOW),
        .dwFlags = w.STARTF_USESTDHANDLES,
        .hStdInput = stdin.child,
        .hStdOutput = out.child,
        .hStdError = out.child,
    };
    var pi = w.PROCESS_INFORMATION{ .hProcess = null, .hThread = null, .dwProcessId = 0, .dwThreadId = 0 };

    // Kill the whole tree if the editor dies (focus: kill_process_if_parent_exits).
    const job = w.CreateJobObjectW(null, null);
    if (job == w.INVALID_HANDLE_VALUE or job == null) return error.JobFailed;
    var ji = std.mem.zeroes(w.JOBOBJECT_EXTENDED_LIMIT_INFORMATION);
    ji.BasicLimitInformation.LimitFlags = w.JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;
    if (w.SetInformationJobObject(
        job,
        w.JobObjectExtendedLimitInformation,
        &ji,
        @sizeOf(w.JOBOBJECT_EXTENDED_LIMIT_INFORMATION),
    ) == 0) {
        _ = platform.closeHandle(job);
        return error.JobFailed;
    }

    if (w.CreateProcessW(null, @ptrCast(&cl_buf), null, null, 1, w.CREATE_NO_WINDOW, null, dir_ptr, &si, &pi) == 0) {
        _ = platform.closeHandle(job);
        return error.SpawnFailed;
    }
    if (w.AssignProcessToJobObject(job, pi.hProcess) == 0) {
        // The child may have exited before we could assign it (focus has the
        // same race); keep going so we still reap the exit code.
    }
    // Close our copies of the child-side ends: EOF arrives when the child
    // (and anything it spawned, once the job is dead) closes them.
    _ = platform.closeHandle(out.child);
    _ = platform.closeHandle(stdin.child);
    _ = platform.closeHandle(stdin.ours);

    work.lock();
    work.hproc = pi.hProcess;
    work.hjob = job;
    const kill_now = work.kill_requested;
    work.unlock();
    if (kill_now) requestKill(work);

    return .{ .hproc = pi.hProcess, .hthread = pi.hThread, .hjob = job, .out_read = out.ours };
}

/// Overlapped read loop with 100ms wakeups so kill/timeout stay responsive
/// (focus: run_command_while_monitoring_output). On return the child has
/// exited and been reaped.
fn runMonitored(work: *ThreadWork, command: []const u8, working_dir: []const u8, timeout_ms: i64, exit_code: *u32) PhaseResult {
    const spawned = spawnChild(work, command, working_dir) catch {
        work.launch_failed = true;
        return .launch_failed;
    };
    defer _ = platform.closeHandle(spawned.hproc);
    defer _ = platform.closeHandle(spawned.hthread);
    defer {
        work.lock();
        work.hproc = null;
        work.hjob = null;
        work.unlock();
        _ = platform.closeHandle(spawned.hjob); // KILL_ON_JOB_CLOSE: nothing survives us
    }

    const start = platform.nowTicks();
    const deadline: u64 = if (timeout_ms > 0) start + @as(u64, @intCast(timeout_ms)) else 0;
    // After a kill, give the tree 5s to die and the pipe 5s to hit EOF; an
    // orphaned grandchild holding the write end would otherwise spin this
    // loop forever ("running..." for eternity + the UI thread joins it on
    // quit, freezing the window; adversarial review r2, P1-4).
    var kill_deadline: u64 = 0;
    // Our read end must close too: it is a named-pipe instance that used to
    // leak on every build (adversarial review r2, P3-1).
    defer _ = platform.closeHandle(spawned.out_read);
    const ev = w.CreateEventW(null, 0, 0, null) orelse {
        requestKill(work);
        _ = w.WaitForSingleObject(spawned.hproc, 5000);
        _ = w.GetExitCodeProcess(spawned.hproc, exit_code);
        return .killed;
    };
    defer _ = platform.closeHandle(ev);

    var result: PhaseResult = .exited;
    // OVERLAPPED + read buffer live at FUNCTION scope: a pending read whose
    // cancellation completes after our 2s grace would otherwise write into a
    // dead stack frame (rectification re-review #10).
    var ovl = std.mem.zeroes(w.OVERLAPPED);
    var buf: [8192]u8 = undefined;
    read_loop: while (true) {
        ovl = std.mem.zeroes(w.OVERLAPPED);
        ovl.hEvent = ev;
        var got: u32 = 0;
        var completed = false;

        const rok = platform.readFile(spawned.out_read, &buf, @intCast(buf.len), &got, &ovl);
        if (rok != 0) {
            completed = true; // synchronous completion (data already buffered)
        } else if (w.GetLastError() != w.ERROR_IO_PENDING) {
            break; // ERROR_BROKEN_PIPE / ERROR_NO_DATA: child end is gone
        } else {
            while (true) {
                const rc = w.WaitForSingleObject(ev, 100);
                if (rc == w.WAIT_OBJECT_0) {
                    if (w.GetOverlappedResult(spawned.out_read, &ovl, &got, 0) == 0) break :read_loop;
                    completed = true;
                    break;
                }
                if (rc != w.WAIT_TIMEOUT) {
                    _ = w.CancelIoEx(spawned.out_read, &ovl);
                    var cancel_got: w.DWORD = 0;
                    _ = w.GetOverlappedResult(spawned.out_read, &ovl, &cancel_got, 1);
                    break :read_loop;
                }
                work.lock();
                const kill = work.kill_requested;
                work.unlock();
                if (kill) {
                    requestKill(work);
                    if (kill_deadline == 0) kill_deadline = platform.nowTicks() + 5000;
                    if (platform.nowTicks() >= kill_deadline) {
                        // EOF is never coming (the write end outlives the
                        // tree). Cancel and drain synchronously before returning.
                        _ = w.CancelIoEx(spawned.out_read, &ovl);
                        var cancel_got: w.DWORD = 0;
                        _ = w.GetOverlappedResult(spawned.out_read, &ovl, &cancel_got, 1);
                        break :read_loop;
                    }
                    continue; // wait for the EOF this kill produces
                }
                if (deadline != 0 and platform.nowTicks() >= deadline) {
                    requestKill(work);
                    result = .timed_out;
                    if (kill_deadline == 0) kill_deadline = platform.nowTicks() + 5000;
                    if (platform.nowTicks() >= kill_deadline) {
                        _ = w.CancelIoEx(spawned.out_read, &ovl);
                        var cancel_got: w.DWORD = 0;
                        _ = w.GetOverlappedResult(spawned.out_read, &ovl, &cancel_got, 1);
                        break :read_loop;
                    }
                    continue; // EOF will arrive once the tree is dead
                }
            }
        }

        if (completed) {
            if (got == 0) break; // EOF
            emitChunk(work, buf[0..got]);
            _ = platform.postMessage(work.hwnd, WM_APP_BUILD_OUTPUT, 0, 0);
        }
    }

    if (result != .timed_out) {
        work.lock();
        const was_killed = work.kill_requested;
        work.unlock();
        if (was_killed) result = .killed;
    }
    flushCarry(work);
    _ = w.WaitForSingleObject(spawned.hproc, 0xFFFFFFFF);
    _ = w.GetExitCodeProcess(spawned.hproc, exit_code);
    return result;
}

fn recordPhaseResult(work: *ThreadWork, res: PhaseResult) void {
    if (res == .killed) work.killed = true;
    if (res == .timed_out) work.timed_out = true;
}

/// Build thread entry (focus: build_threadproc). Runs the build phase, then
/// (only on success) the run phase. Posts WM_APP_BUILD_DONE as its LAST act —
/// the UI thread joins and frees `work` on receipt.
pub fn threadMain(work: *ThreadWork) void {
    const t0 = platform.nowTicks();

    if (work.build_command.len > 0) {
        var hdr: [4200]u8 = undefined;
        const h = std.fmt.bufPrint(&hdr, "> {s}\n", .{work.build_command}) catch "> build\n";
        emit(work, h);
        const res = runMonitored(work, work.build_command, work.build_working_dir, work.timeout_ms, &work.build_exit_code);
        recordPhaseResult(work, res);
        if (res != .exited or work.build_exit_code != 0) {
            work.elapsed_ms = platform.nowTicks() - t0;
            _ = platform.postMessage(work.hwnd, WM_APP_BUILD_DONE, 0, 0);
            return;
        }
    }
    if (work.run_command.len > 0) {
        var hdr: [4200]u8 = undefined;
        const h = std.fmt.bufPrint(&hdr, "\n> {s}\n", .{work.run_command}) catch "\n> run\n";
        emit(work, h);
        const res = runMonitored(work, work.run_command, work.run_working_dir, -1, &work.run_exit_code);
        recordPhaseResult(work, res);
    }
    work.elapsed_ms = platform.nowTicks() - t0;
    _ = platform.postMessage(work.hwnd, WM_APP_BUILD_DONE, 0, 0);
}

pub const BuildError = struct {
    file: []const u8, // slice into the output text
    line: usize,
};

/// Extract file:line[:col] references from compiler output
/// (gcc/clang/zag style "path:line:col: message"; MSVC "path(line,col): msg").
/// "> command" header lines are skipped (focus parses only the command's
/// output range, not the echoed command line).
pub fn parseErrors(output: []const u8, out: []BuildError) usize {
    var n: usize = 0;
    var it = std.mem.splitScalar(u8, output, '\n');
    while (it.next()) |line0| {
        if (n >= out.len) break;
        const line = std.mem.trimStart(u8, line0, " \t");
        if (line.len > 0 and line[0] == '>') continue;
        if (findFileLineRef(line)) |ref| {
            out[n] = .{ .file = line[0..ref.file_end], .line = ref.line_no };
            n += 1;
        }
    }
    return n;
}

const FileLineRef = struct { file_end: usize, line_no: usize };

fn findFileLineRef(line: []const u8) ?FileLineRef {
    // MSVC form first: "path(line,col)" / "path(line)" (previously
    // promised by the comment above but never actually parsed).
    if (findMsvcRef(line)) |ref| return ref;
    // find "path:LINE:COL" — path contains no colon before the drive... keep simple:
    // scan for ':' followed by digits
    var i: usize = 0;
    // skip windows drive colon at position 1 (e.g. D:)
    while (i < line.len) : (i += 1) {
        if (line[i] != ':') continue;
        if (i == 1) continue; // drive colon
        // parse digits after colon
        var j = i + 1;
        var num: usize = 0;
        var digits: usize = 0;
        while (j < line.len and line[j] >= '0' and line[j] <= '9') {
            num = num * 10 + (line[j] - '0');
            digits += 1;
            j += 1;
        }
        if (digits == 0 or digits > 6) continue;
        // require some path before the colon
        if (i < 3) continue;
        return .{ .file_end = i, .line_no = num };
    }
    return null;
}

fn findMsvcRef(line: []const u8) ?FileLineRef {
    var i: usize = 0;
    while (i < line.len) : (i += 1) {
        if (line[i] != '(') continue;
        if (i < 3) continue; // need some path before the paren
        var j = i + 1;
        var num: usize = 0;
        var digits: usize = 0;
        while (j < line.len and line[j] >= '0' and line[j] <= '9') {
            num = num * 10 + (line[j] - '0');
            digits += 1;
            j += 1;
        }
        if (digits == 0 or digits > 6) continue;
        if (j < line.len and (line[j] == ',' or line[j] == ')')) {
            return .{ .file_end = i, .line_no = num };
        }
    }
    return null;
}

test "N4: MSVC path(line,col) references parse" {
    var out: [8]BuildError = undefined;
    const n1 = parseErrors("src/main.cpp(42): error C2065: undeclared identifier", &out);
    try std.testing.expectEqual(@as(usize, 1), n1);
    try std.testing.expectEqual(@as(usize, 42), out[0].line);
    try std.testing.expectEqualStrings("src/main.cpp", out[0].file);

    const n2 = parseErrors("src/a.cpp(7,15): warning C4244", &out);
    try std.testing.expectEqual(@as(usize, 1), n2);
    try std.testing.expectEqual(@as(usize, 7), out[0].line);
}

test "N4: gcc path:line form still parses" {
    var out: [8]BuildError = undefined;
    const n = parseErrors("src/main.zig:12:9: error: bad", &out);
    try std.testing.expectEqual(@as(usize, 1), n);
    try std.testing.expectEqual(@as(usize, 12), out[0].line);
}

test "c8: GBK chunk sanitizes to replacement chars without panicking" {
    // Chinese Windows ping output is GBK: 0xD7 0xB4 etc. are invalid UTF-8
    const alloc = std.testing.allocator;
    var work = ThreadWork{
        .alloc = alloc,
        .hwnd = null,
        .name = &.{},
        .build_command = &.{},
        .build_working_dir = &.{},
        .run_command = &.{},
        .run_working_dir = &.{},
        .timeout_ms = -1,
    };
    defer work.pending.deinit(alloc);
    emitChunk(&work, "ok \xD7\xB4 \xE4( \xFF \r\nascii\r\n");
    flushCarry(&work);
    const got = work.pending.items;
    // D7 B4 happens to be a VALID 2-byte sequence (U+05F4) and passes
    // through; E4 followed by '(' and the lone FF are invalid -> U+FFFD
    try std.testing.expectEqualStrings("ok \u{5F4} \u{FFFD}( \u{FFFD} \nascii\n", got);
}

test "c8: UTF-8 codepoint split across chunks is reassembled" {
    const alloc = std.testing.allocator;
    var work = ThreadWork{
        .alloc = alloc,
        .hwnd = null,
        .name = &.{},
        .build_command = &.{},
        .build_working_dir = &.{},
        .run_command = &.{},
        .run_working_dir = &.{},
        .timeout_ms = -1,
    };
    defer work.pending.deinit(alloc);
    const euro = "\u{20AC}"; // E2 82 AC
    emitChunk(&work, "a"[0..1] ++ euro[0..1]); // 'a' + first byte only
    emitChunk(&work, euro[1..]); // remaining two bytes
    flushCarry(&work);
    try std.testing.expectEqualStrings("a\u{20AC}", work.pending.items);
}

test "createPipePair sets child inheritable and parent non-inheritable for both stdout and stdin" {
    const out_pair = try createPipePair(true, true);
    defer {
        _ = platform.closeHandle(out_pair.ours);
        _ = platform.closeHandle(out_pair.child);
    }
    const in_pair = try createPipePair(false, true);
    defer {
        _ = platform.closeHandle(in_pair.ours);
        _ = platform.closeHandle(in_pair.child);
    }
    const no_inherit = try createPipePair(false, false);
    defer {
        _ = platform.closeHandle(no_inherit.ours);
        _ = platform.closeHandle(no_inherit.child);
    }

    var flags: w.DWORD = 0;
    try std.testing.expect(w.GetHandleInformation(out_pair.ours, &flags) != 0);
    try std.testing.expectEqual(@as(w.DWORD, 0), flags & w.HANDLE_FLAG_INHERIT);
    try std.testing.expect(w.GetHandleInformation(out_pair.child, &flags) != 0);
    try std.testing.expect((flags & w.HANDLE_FLAG_INHERIT) != 0);

    try std.testing.expect(w.GetHandleInformation(in_pair.ours, &flags) != 0);
    try std.testing.expectEqual(@as(w.DWORD, 0), flags & w.HANDLE_FLAG_INHERIT);
    try std.testing.expect(w.GetHandleInformation(in_pair.child, &flags) != 0);
    try std.testing.expect((flags & w.HANDLE_FLAG_INHERIT) != 0);

    try std.testing.expect(w.GetHandleInformation(no_inherit.ours, &flags) != 0);
    try std.testing.expectEqual(@as(w.DWORD, 0), flags & w.HANDLE_FLAG_INHERIT);
    try std.testing.expect(w.GetHandleInformation(no_inherit.child, &flags) != 0);
    try std.testing.expectEqual(@as(w.DWORD, 0), flags & w.HANDLE_FLAG_INHERIT);

    // Verify stdin pipe data flows ours -> child cleanly.
    const msg = "ok";
    var wn: w.DWORD = 0;
    try std.testing.expect(w.WriteFile(in_pair.ours, msg.ptr, msg.len, &wn, null) != 0);
    try std.testing.expectEqual(@as(w.DWORD, msg.len), wn);
    var rbuf: [4]u8 = undefined;
    var rn: w.DWORD = 0;
    try std.testing.expect(w.ReadFile(in_pair.child, &rbuf, msg.len, &rn, null) != 0);
    try std.testing.expectEqual(@as(w.DWORD, msg.len), rn);
    try std.testing.expectEqualStrings(msg, rbuf[0..rn]);
}

test "P2-14: recordPhaseResult sets killed and timed_out flags and threadMain records run_exit_code" {
    const alloc = std.testing.allocator;

    var work_k = ThreadWork{
        .alloc = alloc,
        .hwnd = null,
        .name = &.{},
        .build_command = &.{},
        .build_working_dir = &.{},
        .run_command = &.{},
        .run_working_dir = &.{},
        .timeout_ms = -1,
    };
    recordPhaseResult(&work_k, .exited);
    try std.testing.expect(!work_k.killed);
    try std.testing.expect(!work_k.timed_out);
    recordPhaseResult(&work_k, .killed);
    try std.testing.expect(work_k.killed);
    try std.testing.expect(!work_k.timed_out);

    var work_t = ThreadWork{
        .alloc = alloc,
        .hwnd = null,
        .name = &.{},
        .build_command = &.{},
        .build_working_dir = &.{},
        .run_command = &.{},
        .run_working_dir = &.{},
        .timeout_ms = 50,
    };
    recordPhaseResult(&work_t, .timed_out);
    try std.testing.expect(!work_t.killed);
    try std.testing.expect(work_t.timed_out);

    const bc = try alloc.dupe(u8, "cmd.exe /c exit 0");
    defer alloc.free(bc);
    const rc = try alloc.dupe(u8, "cmd.exe /c exit 7");
    defer alloc.free(rc);
    var work_run = ThreadWork{
        .alloc = alloc,
        .hwnd = null,
        .name = &.{},
        .build_command = bc,
        .build_working_dir = &.{},
        .run_command = rc,
        .run_working_dir = &.{},
        .timeout_ms = 5000,
    };
    defer work_run.pending.deinit(alloc);
    const th = try std.Thread.spawn(.{}, threadMain, .{&work_run});
    th.join();
    try std.testing.expect(!work_run.killed);
    try std.testing.expect(!work_run.timed_out);
    try std.testing.expect(!work_run.launch_failed);
    try std.testing.expectEqual(@as(u32, 0), work_run.build_exit_code);
    try std.testing.expectEqual(@as(u32, 7), work_run.run_exit_code);
}
