//! LSP client (report: TypeScript LSP integration). One child process per
//! language server over stdio: a blocking reader thread parses
//! Content-Length frames + JSON on ITS side, converts everything to plain
//! data (diagnostics/hover text) and posts one window message; the UI
//! thread owns all sends. The model mirrors the LSP-Pascal library used by
//! TTextEditor (see its XLSPExecute/XLSPClient): messages sent before the
//! initialize handshake completes are buffered and flushed on initialized,
//! so callers never check state; diagnostics carry a version and stale
//! ones are dropped; document sync is FULL-text didChange (simplest to be
//! correct) with the version counter per document.
//!
//! Hard check A note: this file goes through platform.* for every Win32
//! call (process/pipes); it never calls w.<fn> directly.
const std = @import("std");
const builtin = @import("builtin");

const platform = @import("../platform/mod.zig");
const protocol = @import("protocol.zig");
const w = @import("../c.zig").w;

/// LSP URIs must be ABSOLUTE (a relative rootUri makes the TS server fail
/// initialize with ENOENT — seen live). Joins the CWD when needed.
/// REVIEW 2026-11-04 P0-4: this is also the canonical PATH KEY — diagnostics
/// arrive under absolute URIs, so every registry/version-slot lookup must
/// pass the absolute form or relative-opened files never match.
pub fn absPathInto(path: []const u8, out: []u8) ?[]const u8 {
    const is_drive_abs = path.len > 2 and path[1] == ':' and (path[2] == '/' or path[2] == '\\');
    const is_unc_or_ext = path.len >= 2 and (path[0] == '\\' or path[0] == '/') and (path[1] == '\\' or path[1] == '/');
    if (is_drive_abs or is_unc_or_ext) {
        if (path.len > out.len) return null;
        @memcpy(out[0..path.len], path);
        return out[0..path.len];
    }
    var cwd_w: [1024]u16 = undefined;
    const n = platform.getCurrentDirectory(cwd_w.len, &cwd_w);
    if (n == 0 or n >= cwd_w.len) return null;
    var cwd_u8: [1024 * 3]u8 = undefined;
    const cwd_len = @import("../wchar.zig").utf16LeToUtf8Bounded(&cwd_u8, cwd_w[0..n]) catch return null;
    const cwd = cwd_u8[0..cwd_len];
    const total = cwd.len + 1 + path.len;
    if (total > out.len) return null;
    @memcpy(out[0..cwd.len], cwd);
    out[cwd.len] = '\\';
    @memcpy(out[cwd.len + 1 ..][0..path.len], path);
    return out[0..total];
}

pub const max_diags_per_doc: usize = 128;
pub const max_diag_msg: usize = 240;
pub const max_compl_items: usize = 256;

/// One completion label (points into the client's private arena).
pub const ComplLabel = struct { off: u32, len: u16 };

/// One diagnostic, already converted from LSP shape: 0-based line, UTF-16
/// column/range (converted to bytes later, when the buffer is at hand).
pub const Diag = struct {
    line: u32,
    col_utf16: u32,
    end_col_utf16: u32,
    severity: u8, // 1 error .. 4 hint (LSP numbering)
    msg_len: u8,
    msg: [max_diag_msg]u8 = undefined,
};

/// Per-document diagnostics slot (single consumer: the UI drains with
/// takeDiagnostics; the reader thread overwrites wholesale under the lock).
pub const DocDiags = struct {
    path: [2048:0]u8 = @splat(0), // utf-8 file path
    path_len: u16 = 0,
    version: i64 = 0,
    count: u16 = 0,
    diags: [max_diags_per_doc]Diag = undefined,

    pub fn pathSlice(self: *const DocDiags) []const u8 {
        return self.path[0..self.path_len];
    }
};

pub const State = enum(u8) { starting, running, stopped };

pub const Client = struct {
    alloc: std.mem.Allocator,
    proc: platform.StdioProcess = .{},
    reader: ?std.Thread = null,
    write_lock: w.SRWLOCK = std.mem.zeroes(w.SRWLOCK),
    out_lock: w.SRWLOCK = std.mem.zeroes(w.SRWLOCK),
    state: std.atomic.Value(State) = std.atomic.Value(State).init(.stopped),
    next_id: i64 = 1,
    init_id: i64 = 1,

    /// Messages framed while `starting` (flushed on initialized — the
    /// LSP-Pascal FTempOutput trick, so callers never gate on state).
    pending_out: std.ArrayListUnmanaged(u8) = .empty,

    /// Shared output slots.
    diags: [4]DocDiags = @splat(.{}), // ring of recent documents
    diags_version_serial: u64 = 0, // bumped on every publish (UI re-checks)
    hover_text: [1024]u8 = undefined,
    hover_len: u16 = 0,
    hover_serial: u64 = 0, // request serial this text answers

    /// Definition answer slots (kind-tagged id 2000-2999).
    def_found: bool = false,
    def_path: [2048:0]u8 = @splat(0),
    def_line: u32 = 0,
    def_col: u32 = 0,
    def_serial: u64 = 0,

    /// Completion answer slots (kind-tagged id 3000+).
    compl_items: [max_compl_items]ComplLabel = undefined,
    compl_count: usize = 0,
    compl_arena: []u8 = &.{},
    compl_serial: u64 = 0,

    /// Documents didOpen'd on THIS server instance (protected by out_lock).
    opened_paths: std.ArrayListUnmanaged([]u8) = .empty,

    /// Per-document version tracking for stale-diagnostic filtering (protected by out_lock).
    doc_versions: std.ArrayListUnmanaged(DocVersion) = .empty,
    doc_version_stamp: u64 = 0,

    /// Optional test transport sink (when non-null, writes append here instead of Win32 pipe).
    test_out: ?*std.ArrayListUnmanaged(u8) = null,

    notify_hwnd: w.HWND = null,
    on_diags_msg: u32 = 0, // posted when diagnostics arrive

    /// Optional tsserver library dir (passed as initializationOptions.
    /// tsserver.path — the 6.x CLI dropped --tsserver-path, learned live).
    tsserver_path: [600]u8 = undefined,
    tsserver_len: u16 = 0,

    splitter: protocol.FrameSplitter = .{},

    const DocVersion = struct {
        path: [2048:0]u8 = @splat(0),
        len: u16 = 0,
        version: i64 = 0,
        stamp: u64 = 0,
    };
    const max_doc_versions: usize = 256;

    pub fn init(alloc: std.mem.Allocator) Client {
        return .{ .alloc = alloc };
    }

    pub fn getState(self: *const Client) State {
        return self.state.load(.acquire);
    }

    pub fn deinit(self: *Client) void {
        self.stop(); // no-op when already stopped (but joins threads)
        self.pending_out.deinit(self.alloc);
        self.splitter.deinit(self.alloc);
        if (self.compl_arena.len > 0) {
            self.alloc.free(self.compl_arena);
            self.compl_arena = &.{};
        }
        for (self.opened_paths.items) |p| self.alloc.free(p);
        self.opened_paths.deinit(self.alloc);
        self.doc_versions.deinit(self.alloc);
    }

    // ---- lifecycle ----

    /// Spawn the server and run the initialize handshake (async: the
    /// response lands on the reader thread, which flips state and flushes).
    pub fn start(self: *Client, command: []const u8, root_dir: []const u8, notify_hwnd: w.HWND, diags_msg: u32) !void {
        if (self.state.load(.acquire) != .stopped) return;
        if (self.reader) |t| {
            t.join();
            self.reader = null;
        }
        platform.closeStdioProcess(&self.proc);

        self.pending_out.clearRetainingCapacity();
        self.splitter.buf.clearRetainingCapacity();
        self.splitter.cursor = 0;
        {
            platform.acquireSrwLockExclusive(&self.out_lock);
            defer platform.releaseSrwLockExclusive(&self.out_lock);
            for (self.opened_paths.items) |p| self.alloc.free(p);
            self.opened_paths.clearRetainingCapacity();
            self.doc_versions.clearRetainingCapacity();
            self.doc_version_stamp = 0;
            if (self.compl_arena.len > 0) {
                self.alloc.free(self.compl_arena);
                self.compl_arena = &.{};
            }
            self.compl_count = 0;
            self.compl_serial = 0;
            self.hover_len = 0;
            self.hover_serial = 0;
            self.def_found = false;
            self.def_serial = 0;
        }
        self.next_id = 1;

        var abs_buf: [2048]u8 = undefined;
        const root_abs = absPathInto(root_dir, &abs_buf) orelse return error.BadRoot;
        var uri_buf: [6200]u8 = undefined;
        const root_uri = protocol.pathToUri(root_abs, &uri_buf) orelse return error.BadRoot;

        const init_id = self.takeId();
        var out: std.Io.Writer.Allocating = .init(self.alloc);
        defer out.deinit();
        var js: std.json.Stringify = .{ .writer = &out.writer };
        try js.beginObject();
        try js.objectField("jsonrpc");
        try js.write("2.0");
        try js.objectField("id");
        try js.write(init_id);
        try js.objectField("method");
        try js.write("initialize");
        try js.objectField("params");
        try js.beginObject();
        {
            try js.objectField("processId");
            try js.write(@as(u32, @intCast(platform.currentProcessId())));
            try js.objectField("rootUri");
            try js.write(root_uri);
            try js.objectField("capabilities");
            try js.beginObject();
            {
                // The shape VSCode sends (learned live): a NESTED object —
                // the old bare "textDocumentSync":1 was malformed, and
                // without workspace.configuration:true the TS server's
                // workspace/configuration pull hangs and NO diagnostics
                // ever arrive (it waits for per-file configuration).
                try js.objectField("textDocument");
                try js.beginObject();
                {
                    try js.objectField("synchronization");
                    try js.beginObject();
                    {
                        try js.objectField("dynamicRegistration");
                        try js.write(false);
                    }
                    try js.endObject();
                    try js.objectField("publishDiagnostics");
                    try js.beginObject();
                    {
                        try js.objectField("relatedInformation");
                        try js.write(false);
                    }
                    try js.endObject();
                }
                try js.endObject();
                try js.objectField("workspace");
                try js.beginObject();
                {
                    try js.objectField("configuration");
                    try js.write(true);
                }
                try js.endObject();
            }
            try js.endObject();
            if (self.tsserver_len > 0) {
                // 6.x resolves tsserver via initializationOptions (the CLI
                // dropped --tsserver-path): point it at the installed
                // TypeScript library (volta keeps it in its own image).
                try js.objectField("initializationOptions");
                try js.beginObject();
                try js.objectField("tsserver");
                try js.beginObject();
                try js.objectField("path");
                try js.write(self.tsserver_path[0..self.tsserver_len]);
                try js.endObject();
                try js.endObject();
            }
        }
        try js.endObject();
        try js.endObject();

        self.notify_hwnd = notify_hwnd;
        self.on_diags_msg = diags_msg;
        self.init_id = init_id;
        self.proc = platform.spawnStdioProcess(command, root_dir) orelse return error.SpawnFailed;
        errdefer {
            platform.terminateProcess(&self.proc);
            platform.closeStdioProcess(&self.proc);
            self.state.store(.stopped, .release);
        }
        self.state.store(.starting, .release);
        try self.send(out.written(), true); // force: the handshake must not be buffered

        self.reader = std.Thread.spawn(.{}, readerMain, .{self}) catch return error.ReaderSpawnFailed;
    }

    /// Orderly shutdown: request -> exit -> terminate (TTextEditor's
    /// three-stage ladder, compressed). Capped at 500ms graceful + 200ms
    /// post-kill wait so 4 hung servers never stall UI teardown for 16s (P2-17).
    /// Idempotent.
    pub fn stop(self: *Client) void {
        const st = self.state.load(.acquire);
        if (st == .stopped and self.reader == null) return;
        if (st != .stopped) {
            _ = self.requestNoWait("shutdown", "{}");
            _ = self.notifyRaw("exit", "{}");
            if (!platform.waitProcess(&self.proc, 500)) {
                platform.terminateProcess(&self.proc);
                _ = platform.waitProcess(&self.proc, 200);
            }
        }
        if (self.reader) |t| {
            // Ensure pipe break on stuck/exiting paths before joining the reader thread.
            if (platform.processAlive(&self.proc)) platform.terminateProcess(&self.proc);
            t.join();
            self.reader = null;
        }
        platform.closeStdioProcess(&self.proc);
        self.state.store(.stopped, .release);
    }

    fn takeId(self: *Client) i64 {
        const id = self.next_id;
        self.next_id += 1;
        return id;
    }

    // ---- document sync (full-text; versioned) ----

    /// Scan for an existing matching path FIRST across all slots; only
    /// allocate an empty slot in a second pass (prevents duplicate slots &
    /// version regression). Caller MUST hold `self.out_lock`.
    fn versionSlotLocked(self: *Client, path: []const u8) !*DocVersion {
        for (self.doc_versions.items) |*d| {
            if (d.len != 0 and std.ascii.eqlIgnoreCase(d.path[0..d.len], path)) {
                self.doc_version_stamp +%= 1;
                d.stamp = self.doc_version_stamp;
                return d;
            }
        }
        for (self.doc_versions.items) |*d| {
            if (d.len == 0) {
                d.* = .{};
                d.len = @intCast(@min(path.len, d.path.len - 1));
                @memcpy(d.path[0..d.len], path[0..d.len]);
                self.doc_version_stamp +%= 1;
                d.stamp = self.doc_version_stamp;
                return d;
            }
        }
        if (self.doc_versions.items.len < max_doc_versions) {
            var fresh: DocVersion = .{};
            fresh.len = @intCast(@min(path.len, fresh.path.len - 1));
            @memcpy(fresh.path[0..fresh.len], path[0..fresh.len]);
            self.doc_version_stamp +%= 1;
            fresh.stamp = self.doc_version_stamp;
            try self.doc_versions.append(self.alloc, fresh);
            return &self.doc_versions.items[self.doc_versions.items.len - 1];
        }
        var lru = &self.doc_versions.items[0];
        for (self.doc_versions.items[1..]) |*d| {
            if (d.stamp < lru.stamp) lru = d;
        }
        lru.* = .{};
        lru.len = @intCast(@min(path.len, lru.path.len - 1));
        @memcpy(lru.path[0..lru.len], path[0..lru.len]);
        self.doc_version_stamp +%= 1;
        lru.stamp = self.doc_version_stamp;
        return lru;
    }

    fn clearVersionSlot(self: *Client, path: []const u8) void {
        platform.acquireSrwLockExclusive(&self.out_lock);
        defer platform.releaseSrwLockExclusive(&self.out_lock);
        for (self.doc_versions.items) |*d| {
            if (d.len != 0 and std.ascii.eqlIgnoreCase(d.path[0..d.len], path)) {
                d.len = 0;
                d.version = 0;
                d.stamp = 0;
            }
        }
    }

    /// Version we last SENT for `path` (null = unknown/closed).
    fn knownDocVersion(self: *Client, path: []const u8) ?i64 {
        platform.acquireSrwLockExclusive(&self.out_lock);
        defer platform.releaseSrwLockExclusive(&self.out_lock);
        for (self.doc_versions.items) |*d| {
            if (d.len != 0 and std.ascii.eqlIgnoreCase(d.path[0..d.len], path)) return d.version;
        }
        return null;
    }

    pub fn documentOpened(self: *Client, path: []const u8, language_id: []const u8, text: []const u8) !void {
        var abs_buf: [2048]u8 = undefined;
        const path_abs = absPathInto(path, &abs_buf) orelse return error.BadPath;
        var uri_buf: [6200]u8 = undefined;
        const uri = protocol.pathToUri(path_abs, &uri_buf) orelse return error.BadPath;

        // Pre-prepare opened_paths entry so post-send OOM cannot skip recording didOpen.
        var staged_path: ?[]u8 = null;
        defer if (staged_path) |p| self.alloc.free(p);
        if (!self.knowsDocument(path_abs)) {
            staged_path = try self.alloc.dupe(u8, path_abs);
            platform.acquireSrwLockExclusive(&self.out_lock);
            defer platform.releaseSrwLockExclusive(&self.out_lock);
            try self.opened_paths.ensureUnusedCapacity(self.alloc, 1);
        }

        const ver: i64 = blk: {
            platform.acquireSrwLockExclusive(&self.out_lock);
            defer platform.releaseSrwLockExclusive(&self.out_lock);
            const slot = try self.versionSlotLocked(path_abs); // absolute key (P0-4)
            slot.version = 1;
            break :blk slot.version;
        };

        var out: std.Io.Writer.Allocating = .init(self.alloc);
        defer out.deinit();
        var js: std.json.Stringify = .{ .writer = &out.writer };
        try js.beginObject();
        try js.objectField("jsonrpc");
        try js.write("2.0");
        try js.objectField("method");
        try js.write("textDocument/didOpen");
        try js.objectField("params");
        try js.beginObject();
        try js.objectField("textDocument");
        try js.beginObject();
        try js.objectField("uri");
        try js.write(uri);
        try js.objectField("languageId");
        try js.write(language_id);
        try js.objectField("version");
        try js.write(ver);
        try js.objectField("text");
        try js.write(text);
        try js.endObject();
        try js.endObject();
        try js.endObject();
        try self.send(out.written(), false);
        if (staged_path) |owned| {
            platform.acquireSrwLockExclusive(&self.out_lock);
            defer platform.releaseSrwLockExclusive(&self.out_lock);
            var exists = false;
            for (self.opened_paths.items) |p| {
                if (std.ascii.eqlIgnoreCase(p, owned)) {
                    exists = true;
                    break;
                }
            }
            if (!exists and self.opened_paths.items.len < self.opened_paths.capacity) {
                self.opened_paths.appendAssumeCapacity(owned);
                staged_path = null;
            } else if (!exists) {
                self.opened_paths.append(self.alloc, owned) catch |err| {
                    platform.trace("lsp client opened_paths.append failed: {}", .{err});
                };
                if (self.opened_paths.items.len > 0 and self.opened_paths.items[self.opened_paths.items.len - 1].ptr == owned.ptr) {
                    staged_path = null;
                }
            }
        }
    }

    /// Has this server seen didOpen for `path`? (case-insensitive — the
    /// TS server echoes drive letters in arbitrary case, learned live.)
    /// The version slots can't answer this: didChange creates them
    /// too. manager.tick self-heals missed didOpens against this list.
    pub fn knowsDocument(self: *Client, path: []const u8) bool {
        var kb: [2048]u8 = undefined;
        const key = absPathInto(path, &kb) orelse path; // absolute key (P0-4)
        platform.acquireSrwLockExclusive(&self.out_lock);
        defer platform.releaseSrwLockExclusive(&self.out_lock);
        for (self.opened_paths.items) |p| {
            if (std.ascii.eqlIgnoreCase(p, key)) return true;
        }
        return false;
    }

    fn unmarkOpened(self: *Client, path: []const u8) void {
        platform.acquireSrwLockExclusive(&self.out_lock);
        defer platform.releaseSrwLockExclusive(&self.out_lock);
        var i: usize = 0;
        while (i < self.opened_paths.items.len) : (i += 1) {
            if (std.ascii.eqlIgnoreCase(self.opened_paths.items[i], path)) {
                self.alloc.free(self.opened_paths.items[i]);
                _ = self.opened_paths.swapRemove(i);
                return;
            }
        }
    }

    pub fn documentChanged(self: *Client, path: []const u8, text: []const u8) !void {
        var abs_buf: [2048]u8 = undefined;
        const path_abs = absPathInto(path, &abs_buf) orelse return error.BadPath;
        var uri_buf: [6200]u8 = undefined;
        const uri = protocol.pathToUri(path_abs, &uri_buf) orelse return error.BadPath;
        const ver: i64 = blk: {
            platform.acquireSrwLockExclusive(&self.out_lock);
            defer platform.releaseSrwLockExclusive(&self.out_lock);
            const slot = try self.versionSlotLocked(path_abs); // absolute key (P0-4)
            slot.version += 1;
            break :blk slot.version;
        };

        var out: std.Io.Writer.Allocating = .init(self.alloc);
        defer out.deinit();
        var js: std.json.Stringify = .{ .writer = &out.writer };
        try js.beginObject();
        try js.objectField("jsonrpc");
        try js.write("2.0");
        try js.objectField("method");
        try js.write("textDocument/didChange");
        try js.objectField("params");
        try js.beginObject();
        try js.objectField("textDocument");
        try js.beginObject();
        try js.objectField("uri");
        try js.write(uri);
        try js.objectField("version");
        try js.write(ver);
        try js.endObject();
        try js.objectField("contentChanges");
        try js.beginArray();
        try js.beginObject();
        try js.objectField("text");
        try js.write(text); // full sync: one change = the whole document
        try js.endObject();
        try js.endArray();
        try js.endObject();
        try js.endObject();
        try self.send(out.written(), false);
    }

    pub fn documentClosed(self: *Client, path: []const u8) !void {
        var abs_buf: [2048]u8 = undefined;
        const path_abs = absPathInto(path, &abs_buf) orelse return error.BadPath;
        var uri_buf: [6200]u8 = undefined;
        const uri = protocol.pathToUri(path_abs, &uri_buf) orelse return error.BadPath;
        self.clearVersionSlot(path_abs); // absolute key (P0-4)

        var out: std.Io.Writer.Allocating = .init(self.alloc);
        defer out.deinit();
        var js: std.json.Stringify = .{ .writer = &out.writer };
        try js.beginObject();
        try js.objectField("jsonrpc");
        try js.write("2.0");
        try js.objectField("method");
        try js.write("textDocument/didClose");
        try js.objectField("params");
        try js.beginObject();
        try js.objectField("textDocument");
        try js.beginObject();
        try js.objectField("uri");
        try js.write(uri);
        try js.endObject();
        try js.endObject();
        try js.endObject();
        try self.send(out.written(), false);
        self.unmarkOpened(path_abs); // absolute key (P0-4)
    }

    /// Fire a hover request; the reader thread stores the result and bumps
    /// hover_serial — the UI matches serials (stale answers dropped).
    pub fn hover(self: *Client, serial: u64, path: []const u8, line: u32, col_utf16: u32) !void {
        try self.positionRequest(serial, "textDocument/hover", path, line, col_utf16);
    }

    /// Fire a definition request (id 2000-2999; response lands in the
    /// def_* slots via the reader thread).
    pub fn definition(self: *Client, serial: u64, path: []const u8, line: u32, col_utf16: u32) !void {
        try self.positionRequest(serial, "textDocument/definition", path, line, col_utf16);
    }

    /// Fire a completion request (id 3000+; response is a label list).
    pub fn completion(self: *Client, serial: u64, path: []const u8, line: u32, col_utf16: u32) !void {
        try self.positionRequest(serial, "textDocument/completion", path, line, col_utf16);
    }

    fn positionRequest(self: *Client, serial: u64, method: []const u8, path: []const u8, line: u32, col_utf16: u32) !void {
        var abs_buf: [2048]u8 = undefined;
        const path_abs = absPathInto(path, &abs_buf) orelse return error.BadPath;
        var uri_buf: [6200]u8 = undefined;
        const uri = protocol.pathToUri(path_abs, &uri_buf) orelse return error.BadPath;

        var out: std.Io.Writer.Allocating = .init(self.alloc);
        defer out.deinit();
        var js: std.json.Stringify = .{ .writer = &out.writer };
        try js.beginObject();
        try js.objectField("jsonrpc");
        try js.write("2.0");
        try js.objectField("id");
        try js.write(serial); // the id IS the serial: responses self-match
        try js.objectField("method");
        try js.write(method);
        try js.objectField("params");
        try js.beginObject();
        try js.objectField("textDocument");
        try js.beginObject();
        try js.objectField("uri");
        try js.write(uri);
        try js.endObject();
        try js.objectField("position");
        try js.beginObject();
        try js.objectField("line");
        try js.write(line);
        try js.objectField("character");
        try js.write(col_utf16);
        try js.endObject();
        try js.endObject();
        try js.endObject();
        try self.send(out.written(), false);
    }

    /// True while the transport can still carry messages (the reader
    /// flips state to .stopped on EOF — the server died). manager uses this
    /// to recycle dead instances instead of reusing them forever (review
    /// 2026-11-04 P0-3).
    pub fn isAlive(self: *const Client) bool {
        return self.state.load(.acquire) != .stopped;
    }

    // ---- raw send ----

    fn frame(bytes: []const u8, out: *std.ArrayListUnmanaged(u8), alloc: std.mem.Allocator) !void {
        var hdr: [48]u8 = undefined;
        const h = std.fmt.bufPrint(&hdr, "Content-Length: {d}\r\n\r\n", .{bytes.len}) catch unreachable;
        try out.appendSlice(alloc, h);
        try out.appendSlice(alloc, bytes);
    }

    fn writeTransport(self: *Client, bytes: []const u8, timeout_ms: u32) void {
        if (self.test_out) |sink| {
            sink.appendSlice(self.alloc, bytes) catch {
                // Best-effort: test transport sink drops writes under OOM injection.
            };
            return;
        }
        if (self.proc.stdin_write != null and platform.processAlive(&self.proc)) {
            _ = platform.writePipe(self.proc.stdin_write, bytes, timeout_ms);
        }
    }

    fn buildNotifyJson(js: *std.json.Stringify, method: []const u8, params_json: []const u8) bool {
        js.beginObject() catch return false;
        js.objectField("jsonrpc") catch return false;
        js.write("2.0") catch return false;
        js.objectField("method") catch return false;
        js.write(method) catch return false;
        if (params_json.len > 0) {
            js.objectField("params") catch return false;
            js.print("{s}", .{params_json}) catch return false;
        }
        js.endObject() catch return false;
        return true;
    }

    /// Send one JSON body. Frames into a buffer first (so the pipe write
    /// is one shot), buffering while `starting` EXCEPT for `force` sends
    /// (the initialize handshake itself and the stop() ladder — review:
    /// shutdown/exit used to be caught by the buffer when the server never
    /// finished the handshake, silently degrading to a TerminateProcess).
    fn send(self: *Client, body: []const u8, force: bool) !void {
        var buf: std.ArrayListUnmanaged(u8) = .empty;
        defer buf.deinit(self.alloc);
        try frame(body, &buf, self.alloc);

        platform.acquireSrwLockExclusive(&self.write_lock);
        defer platform.releaseSrwLockExclusive(&self.write_lock);

        if (!force and self.state.load(.acquire) == .starting) {
            try self.pending_out.appendSlice(self.alloc, buf.items);
            return;
        }
        // UI-side sends get a generous bound: normal servers answer
        // instantly, and 2s caps the worst freeze a stuck server can
        // cause (the old unbounded write could hang the editor).
        self.writeTransport(buf.items, 2000);
    }

    fn requestNoWait(self: *Client, method: []const u8, params_json: []const u8) bool {
        var out: std.Io.Writer.Allocating = .init(self.alloc);
        defer out.deinit();
        var js: std.json.Stringify = .{ .writer = &out.writer };
        js.beginObject() catch return false;
        js.objectField("jsonrpc") catch return false;
        js.write("2.0") catch return false;
        js.objectField("id") catch return false;
        js.write(self.takeId()) catch return false;
        js.objectField("method") catch return false;
        js.write(method) catch return false;
        js.objectField("params") catch return false;
        js.print("{s}", .{params_json}) catch return false;
        js.endObject() catch return false;
        // The stop ladder (shutdown) must bypass the starting-buffer.
        self.send(out.written(), std.mem.eql(u8, method, "shutdown")) catch return false;
        return true;
    }

    fn notifyRaw(self: *Client, method: []const u8, params_json: []const u8) bool {
        var out: std.Io.Writer.Allocating = .init(self.alloc);
        defer out.deinit();
        var js: std.json.Stringify = .{ .writer = &out.writer };
        if (!buildNotifyJson(&js, method, params_json)) return false;
        // Handshake (`initialized`) and stop ladder (`exit`) must bypass the starting-buffer.
        const force = std.mem.eql(u8, method, "exit") or std.mem.eql(u8, method, "initialized");
        self.send(out.written(), force) catch return false;
        return true;
    }

    // ---- reader thread ----

    fn readerMain(self: *Client) void {
        var rbuf: [64 * 1024]u8 = undefined;
        while (true) {
            const n = platform.readPipeBlocking(self.proc.stdout_read, &rbuf);
            if (n == 0) break; // EOF / broken pipe: process is gone
            var body = self.splitter.feed(self.alloc, rbuf[0..n]) catch break;
            while (body) |b| {
                self.handleMessage(b);
                body = self.splitter.feed(self.alloc, "") catch break;
            }
        }
        self.state.store(.stopped, .release);
    }

    pub fn handleMessage(self: *Client, body: []const u8) void {
        const parsed = std.json.parseFromSlice(std.json.Value, self.alloc, body, .{}) catch return;
        defer parsed.deinit();
        const obj = switch (parsed.value) {
            .object => |o| o,
            else => return,
        };

        // Server -> client REQUEST (has method + id): answer MethodNotFound
        // so nothing blocks on us (v1 consumes only notifications).
        if (obj.get("method")) |m| {
            if (obj.get("id") != null) {
                if (m == .string) self.replyServerRequest(obj.get("id").?, m.string);
                return;
            }
            if (m != .string) return;
            const method = m.string;
            if (std.mem.eql(u8, method, "textDocument/publishDiagnostics")) {
                self.handleDiagnostics(obj.get("params"));
            }
            return;
        }

        // RESPONSE: the id range self-describes the request kind
        // (1=initialize; 1000-1999 hover; 2000-2999 definition;
        // 3000+ completion — see the serial sources below).
        const id_v = obj.get("id") orelse return;
        const id: i64 = switch (id_v) {
            .integer => |i| i,
            else => return,
        };
        if (id == self.init_id) {
            // initialize response: send `initialized` BEFORE flushing
            // `pending_out` (didOpen/etc.), and transition state to
            // `.running` inside `write_lock` so no concurrent send can
            // append to `pending_out` after the flush.
            var init_out: std.Io.Writer.Allocating = .init(self.alloc);
            defer init_out.deinit();
            var init_frame: std.ArrayListUnmanaged(u8) = .empty;
            defer init_frame.deinit(self.alloc);
            var built_init = false;
            {
                var js: std.json.Stringify = .{ .writer = &init_out.writer };
                if (buildNotifyJson(&js, "initialized", "{}")) {
                    if (frame(init_out.written(), &init_frame, self.alloc)) |_| {
                        built_init = true;
                    } else |err| {
                        platform.trace("lsp client initialized frame build failed: {}", .{err});
                    }
                }
            }
            platform.acquireSrwLockExclusive(&self.write_lock);
            defer platform.releaseSrwLockExclusive(&self.write_lock);
            if (self.state.load(.acquire) != .starting) return;
            if (built_init) self.writeTransport(init_frame.items, 2000);
            if (self.pending_out.items.len > 0) {
                self.writeTransport(self.pending_out.items, 2000);
            }
            self.pending_out.clearRetainingCapacity();
            self.state.store(.running, .release);
            return;
        }
        if (id >= 1000 and id < 2000) {
            // Hover answer: extract plain-ish text (first content value;
            // markdown left as-is — the notify renderer shows it raw).
            var text: []const u8 = "";
            if (obj.get("result")) |res| {
                if (res == .object) {
                    if (res.object.get("contents")) |c| {
                        text = extractHoverText(c);
                    }
                }
            }
            platform.acquireSrwLockExclusive(&self.out_lock);
            defer platform.releaseSrwLockExclusive(&self.out_lock);
            const n = @min(text.len, self.hover_text.len);
            @memcpy(self.hover_text[0..n], text[0..n]);
            self.hover_len = @intCast(n);
            self.hover_serial = @intCast(id);
            if (self.notify_hwnd) |h| {
                _ = platform.postMessage(h, self.on_diags_msg, 1, 0);
            }
            return;
        }
        if (id >= 2000 and id < 3000) {
            // Definition answer: Location | Location[] | LocationLink[] —
            // take the FIRST location, store (path, line, utf16 col).
            var path_buf: [2048:0]u8 = @splat(0);
            var line: u32 = 0;
            var col: u32 = 0;
            var found = false;
            if (obj.get("result")) |res| {
                found = extractFirstLocation(res, &path_buf, &line, &col);
            }
            platform.acquireSrwLockExclusive(&self.out_lock);
            defer platform.releaseSrwLockExclusive(&self.out_lock);
            self.def_found = found;
            if (found) {
                @memcpy(&self.def_path, &path_buf);
                self.def_line = line;
                self.def_col = col;
            }
            self.def_serial = @intCast(id);
            if (self.notify_hwnd) |h| {
                _ = platform.postMessage(h, self.on_diags_msg, 2, 0);
            }
            return;
        }
        if (id >= 3000) {
            // Completion answer: result.items[].label strings — copy up to
            // max_compl_items labels into the private arena block.
            var labels: [max_compl_items][]const u8 = undefined;
            var count: usize = 0;
            var incomplete = false;
            if (obj.get("result")) |res| {
                switch (res) {
                    .array => |a| {
                        // bare array of items
                        for (a.items) |item| {
                            if (count >= max_compl_items) break;
                            if (item == .object) {
                                if (item.object.get("label")) |l| {
                                    if (l == .string) {
                                        labels[count] = l.string;
                                        count += 1;
                                    }
                                }
                            }
                        }
                    },
                    .object => |o| {
                        if (o.get("isIncomplete")) |inc| {
                            if (inc == .bool) incomplete = inc.bool;
                        }
                        if (o.get("items")) |items| {
                            if (items == .array) {
                                for (items.array.items) |item| {
                                    if (count >= max_compl_items) break;
                                    if (item == .object) {
                                        if (item.object.get("label")) |l| {
                                            if (l == .string) {
                                                labels[count] = l.string;
                                                count += 1;
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    },
                    else => {},
                }
            }
            // Arena: one block holding every label; items reference it.
            var total: usize = 0;
            for (labels[0..count]) |l| total += @min(l.len, std.math.maxInt(u16));
            const arena: []u8 = if (total == 0) &.{} else self.alloc.alloc(u8, total) catch return;
            var items: [max_compl_items]ComplLabel = undefined;
            var off: usize = 0;
            for (labels[0..count], 0..) |l, i| {
                const llen = @min(l.len, std.math.maxInt(u16));
                @memcpy(arena[off..][0..llen], l[0..llen]);
                items[i] = .{ .off = @intCast(off), .len = @intCast(llen) };
                off += llen;
            }
            platform.acquireSrwLockExclusive(&self.out_lock);
            defer platform.releaseSrwLockExclusive(&self.out_lock);
            // Free the PREVIOUS arena only now (its labels may have been
            // read by the UI between harvests).
            if (self.compl_arena.len > 0) self.alloc.free(self.compl_arena);
            self.compl_arena = arena;
            for (items[0..count], 0..) |item, i| self.compl_items[i] = item;
            self.compl_count = count;
            self.compl_serial = @intCast(id);
            if (self.notify_hwnd) |h| {
                _ = platform.postMessage(h, self.on_diags_msg, 3, 0);
            }
        }
    }

    /// Parse the definition result's FIRST location from any of the three
    /// legal shapes (Location, Location[], LocationLink[]).
    fn extractFirstLocation(res: std.json.Value, path_buf: *[2048:0]u8, out_line: *u32, out_col: *u32) bool {
        const proto = @import("protocol.zig");
        var loc: ?std.json.ObjectMap = null;
        switch (res) {
            .object => |o| {
                if (o.get("uri") != null) loc = o else if (o.get("targetUri") != null) loc = o;
            },
            .array => |a| {
                if (a.items.len > 0 and a.items[0] == .object) {
                    const first = a.items[0].object;
                    if (first.get("uri") != null or first.get("targetUri") != null) loc = first;
                }
            },
            else => {},
        }
        const l = loc orelse return false;
        const uri_v = l.get("uri") orelse l.get("targetUri") orelse return false;
        if (uri_v != .string) return false;
        _ = proto.uriToPath(uri_v.string, path_buf) orelse return false;
        const range_v = l.get("range") orelse l.get("targetSelectionRange") orelse return false;
        if (range_v != .object) return false;
        if (range_v.object.get("start")) |st| {
            if (st == .object) {
                if (st.object.get("line")) |ln| {
                    if (ln == .integer) out_line.* = @intCast(@max(0, ln.integer));
                }
                if (st.object.get("character")) |ch| {
                    if (ch == .integer) out_col.* = @intCast(@max(0, ch.integer));
                }
            }
        }
        return true;
    }

    fn extractHoverText(v: std.json.Value) []const u8 {
        // contents: string | {value: string} | MarkedString[] — take the
        // first string we can find.
        switch (v) {
            .string => |s| return s,
            .object => |o| {
                if (o.get("value")) |val| {
                    if (val == .string) return val.string;
                }
            },
            .array => |a| {
                for (a.items) |item| {
                    switch (item) {
                        .string => |s| return s,
                        .object => |o| {
                            if (o.get("value")) |val| {
                                if (val == .string) return val.string;
                            }
                        },
                        else => {},
                    }
                }
            },
            else => {},
        }
        return "";
    }

    /// Answer a server -> client request (learned live: the TS server's
    /// workspace/configuration pull must be answered or NO diagnostics ever
    /// arrive — it waits per-file). Unknown requests get a null result
    /// (safer than an error: servers vary in how they treat errors).
    fn replyServerRequest(self: *Client, id: std.json.Value, method: []const u8) void {
        var out: std.Io.Writer.Allocating = .init(self.alloc);
        defer out.deinit();
        var js: std.json.Stringify = .{ .writer = &out.writer };
        js.beginObject() catch return;
        js.objectField("jsonrpc") catch return;
        js.write("2.0") catch return;
        js.objectField("id") catch return;
        js.write(id) catch return; // echo whatever shape the server used
        js.objectField("result") catch return;
        if (std.mem.eql(u8, method, "workspace/configuration")) {
            // One default (empty) config object per requested item.
            if (js.beginArray()) |_| {} else |_| return;
            js.beginObject() catch return;
            js.endObject() catch return;
            js.endArray() catch return;
        } else {
            js.write(@as(?u8, null)) catch return; // JSON null
        }
        js.endObject() catch return;
        // P0-2 (final form): write the reply IMMEDIATELY — tsserver is
        // timing-sensitive about its workspace/configuration pull (a
        // 50ms-late answer made it silently drop every later didChange),
        // so queueing for another thread is not an option. The pipe write
        // itself is BOUNDED (500ms): a live-but-stuck server cancels the
        // write instead of freezing this reader thread forever while it
        // holds the write lock (the old unbounded WriteFile deadlock).
        var fbuf: std.ArrayListUnmanaged(u8) = .empty;
        defer fbuf.deinit(self.alloc);
        frame(out.written(), &fbuf, self.alloc) catch return;
        platform.acquireSrwLockExclusive(&self.write_lock);
        defer platform.releaseSrwLockExclusive(&self.write_lock);
        if (self.state.load(.acquire) == .starting) {
            self.pending_out.appendSlice(self.alloc, fbuf.items) catch |err| {
                platform.trace("lsp client replyServerRequest pending_out failed: {}", .{err});
            };
            return;
        }
        self.writeTransport(fbuf.items, 500);
    }

    fn handleDiagnostics(self: *Client, params: ?std.json.Value) void {
        const p = params orelse return;
        if (p != .object) return;
        const uri_v = p.object.get("uri") orelse return;
        if (uri_v != .string) return;
        var pbuf: [2048]u8 = undefined;
        const path = protocol.uriToPath(uri_v.string, &pbuf) orelse return;

        var doc: DocDiags = .{};
        doc.path_len = @intCast(@min(path.len, doc.path.len - 1));
        @memcpy(doc.path[0..doc.path_len], path[0..doc.path_len]);
        if (p.object.get("version")) |v| {
            if (v == .integer) {
                doc.version = v.integer;
                // Stale-publish filter (review 2026-11-04 P1): drop answers
                // for versions older than the one we last sent, instead of
                // letting late pre-edit diagnostics overwrite fresher ones.
                if (doc.version >= 1) {
                    if (self.knownDocVersion(path)) |cur| {
                        if (doc.version < cur) return;
                    }
                }
            }
        }
        if (p.object.get("diagnostics")) |d| {
            if (d == .array) {
                for (d.array.items) |item| {
                    if (item != .object or doc.count >= max_diags_per_doc) break;
                    var diag: Diag = .{ .line = 0, .col_utf16 = 0, .end_col_utf16 = 0, .severity = 1, .msg_len = 0 };
                    if (item.object.get("range")) |r| {
                        if (r == .object) {
                            if (r.object.get("start")) |s| {
                                if (s == .object) {
                                    diag.line = jsonU32(s.object.get("line"));
                                    diag.col_utf16 = jsonU32(s.object.get("character"));
                                }
                            }
                            if (r.object.get("end")) |e| {
                                if (e == .object) diag.end_col_utf16 = jsonU32(e.object.get("character"));
                            }
                        }
                    }
                    if (item.object.get("severity")) |sv| {
                        if (sv == .integer) diag.severity = @intCast(@max(1, @min(4, sv.integer)));
                    }
                    if (item.object.get("message")) |m| {
                        if (m == .string) {
                            const n = @min(m.string.len, max_diag_msg);
                            @memcpy(diag.msg[0..n], m.string[0..n]);
                            diag.msg_len = @intCast(n);
                        }
                    }
                    doc.diags[doc.count] = diag;
                    doc.count += 1;
                }
            }
        }

        platform.acquireSrwLockExclusive(&self.out_lock);
        defer platform.releaseSrwLockExclusive(&self.out_lock);
        // Ring: reuse the slot for this path, else the oldest.
        var slot: ?*DocDiags = null;
        for (&self.diags) |*d| {
            if (d.path_len != 0 and std.ascii.eqlIgnoreCase(d.pathSlice(), doc.pathSlice())) { // server echoes lowercased drive letters (d%3A)
                slot = d;
                break;
            }
        }
        if (slot == null) {
            for (&self.diags) |*d| {
                if (d.path_len == 0) {
                    slot = d;
                    break;
                }
            }
        }
        if (slot == null) slot = &self.diags[0];
        if (slot) |sp| sp.* = doc;
        self.diags_version_serial +%= 1;
        if (self.notify_hwnd) |h| {
            _ = platform.postMessage(h, self.on_diags_msg, 0, 0);
        }
    }

    fn jsonU32(v: ?std.json.Value) u32 {
        const val = v orelse return 0;
        return switch (val) {
            .integer => |i| if (i < 0) 0 else @intCast(@min(i, std.math.maxInt(u32))),
            else => 0,
        };
    }

    // ---- consumer side (UI thread / tests) ----

    /// Copy out (and clear) the diagnostics stored for `path`.
    pub fn takeDiagnostics(self: *Client, path: []const u8, out: *DocDiags) bool {
        platform.acquireSrwLockExclusive(&self.out_lock);
        defer platform.releaseSrwLockExclusive(&self.out_lock);
        for (&self.diags) |*d| {
            if (d.path_len != 0 and std.ascii.eqlIgnoreCase(d.pathSlice(), path)) { // windows paths: case-insensitive
                out.* = d.*;
                d.path_len = 0; // consumed
                return true;
            }
        }
        return false;
    }

    /// Poll-wait for diagnostics of `path` (tests; the UI uses messages).
    /// Returns false on timeout.
    pub fn waitDiagnostics(self: *Client, path: []const u8, timeout_ms: u32, out: *DocDiags) bool {
        var waited: u32 = 0;
        while (waited < timeout_ms) {
            if (self.takeDiagnostics(path, out)) return true;
            platform.sleepMs(20);
            waited += 20;
        }
        return false;
    }

    /// Take the pending hover answer for `serial` (false = none / stale).
    pub fn takeHover(self: *Client, serial: u64, out_buf: []u8) ?usize {
        platform.acquireSrwLockExclusive(&self.out_lock);
        defer platform.releaseSrwLockExclusive(&self.out_lock);
        if (self.hover_len == 0 or self.hover_serial != serial) return null;
        const n = @min(self.hover_len, out_buf.len);
        @memcpy(out_buf[0..n], self.hover_text[0..n]);
        self.hover_len = 0;
        return n;
    }

    /// True when the server ANSWERED this serial but found no location.
    pub fn defAnswerArrived(self: *Client, serial: u64) bool {
        platform.acquireSrwLockExclusive(&self.out_lock);
        defer platform.releaseSrwLockExclusive(&self.out_lock);
        return self.def_serial == serial and !self.def_found;
    }

    /// Take the definition answer for `serial` (false = none / stale).
    pub fn takeDefinition(self: *Client, serial: u64, out_path: []u8, out_line: *u32, out_col: *u32) bool {
        platform.acquireSrwLockExclusive(&self.out_lock);
        defer platform.releaseSrwLockExclusive(&self.out_lock);
        if (out_path.len == 0 or !self.def_found or self.def_serial != serial) return false;
        const n = @min(std.mem.sliceTo(&self.def_path, 0).len, out_path.len - 1);
        @memcpy(out_path[0..n], self.def_path[0..n]);
        out_path[n] = 0;
        out_line.* = self.def_line;
        out_col.* = self.def_col;
        self.def_found = false;
        return true;
    }

    /// Drain the completion answer for `serial` into caller-owned storage
    /// (labels copied into `arena`, which the caller frees on close/re-request).
    /// Returns null while the answer has not arrived yet; otherwise the label
    /// count — 0 means the server ANSWERED EMPTY (tsserver semantic warmup),
    /// which is a different state from "not answered" and drives the retry.
    pub fn takeCompletion(self: *Client, serial: u64, arena: *[]u8, items: *[max_compl_items]ComplLabel) ?usize {
        platform.acquireSrwLockExclusive(&self.out_lock);
        defer platform.releaseSrwLockExclusive(&self.out_lock);
        // serial 0 means "no request live" — it would phantom-match the
        // cleared slot below and read as an endless stream of empty answers.
        if (serial == 0 or self.compl_serial != serial) return null;
        const n = self.compl_count;
        if (n > 0) {
            // OOM on the copy: leave the answer pending, retry next tick.
            const block = self.alloc.dupe(u8, self.compl_arena) catch return null;
            for (self.compl_items[0..n], 0..) |*item, i| items[i] = item.*;
            arena.* = block;
        } else {
            arena.* = &.{};
        }
        if (self.compl_arena.len > 0) self.alloc.free(self.compl_arena);
        self.compl_arena = &.{};
        self.compl_count = 0;
        self.compl_serial = 0;
        return n;
    }
};

/// Probe the machine for a runnable TypeScript server command line
/// (TTextEditor's DetectInstalledServers route for volta/npm layouts:
/// node.exe + cli.mjs, bypassing the .cmd/.sh shims CreateProcess can't
/// run). The result points into `command_out`; null when nothing found.
pub fn detectTypeScriptServer(command_out: []u8, ts_path_out: ?[]u8) ?[]const u8 {
    // Debug override first (0.17 has no std.posix.getenv — Win32 readEnv).
    const wchar_mod = @import("../wchar.zig");
    var env_w: [1024]u16 = undefined;
    const env_n = platform.readEnv(std.unicode.utf8ToUtf16LeStringLiteral("FOCUSZ_TS_LSP"), &env_w);
    if (env_n > 0 and env_n < env_w.len) {
        if (wchar_mod.utf16LeToUtf8Bounded(command_out, env_w[0..env_n])) |n| {
            if (n > 0) return command_out[0..n];
        } else |_| {
            // Best-effort: oversized/invalid FOCUSZ_TS_LSP env override falls through to auto-detection.
        }
    }
    var home_w: [520]u16 = undefined;
    const home_n = platform.readEnv(std.unicode.utf8ToUtf16LeStringLiteral("USERPROFILE"), &home_w);
    if (home_n == 0 or home_n >= home_w.len) return null;
    var home_u8: [520 * 3]u8 = undefined;
    const home_len = wchar_mod.utf16LeToUtf8Bounded(&home_u8, home_w[0..home_n]) catch return null;
    const home: []const u8 = home_u8[0..home_len];

    // volta: node under tools/image/node/<ver>, package under tools/image/packages.
    // 0.17's std.fs dropped the dir-iteration surface this needed — the
    // probe runs through the platform layer's FindFirstFile wrappers, in
    // TWO steps: wildcards are only honored in the FINAL path component,
    // so "<dir>\\*\\node.exe" fails with INVALID_NAME (learned live).
    {
        var dir_pat: [576:0]u16 = @splat(0);
        {
            var pat_buf: [576]u8 = undefined;
            const pat8 = std.fmt.bufPrint(&pat_buf, "{s}\\AppData\\Local\\Volta\\tools\\image\\node\\*", .{home}) catch return null;
            _ = wchar_mod.toUtf16Z(dir_pat[0..], pat8) catch return null;
        }
        var fd: w.WIN32_FIND_DATAW = std.mem.zeroes(w.WIN32_FIND_DATAW);
        const h = platform.findFirstFile(&dir_pat, &fd);
        if (h != platform.invalid_handle and h != null) {
            defer _ = platform.findClose(h);
            while (true) {
                const is_dir = (fd.dwFileAttributes & w.FILE_ATTRIBUTE_DIRECTORY) != 0;
                if (is_dir) {
                    const cname: [*:0]const u16 = @ptrCast(&fd.cFileName);
                    const cname_slice: []const u16 = cname[0..std.mem.len(cname)];
                    var node_exe: [260 * 3]u8 = undefined;
                    const name_len = wchar_mod.utf16LeToUtf8Bounded(&node_exe, cname_slice) catch 0;
                    const ver: []const u8 = node_exe[0..name_len];
                    if (ver.len > 0 and ver[0] != '.') { // skip ./.. entries
                        var full_buf: [1200]u8 = undefined;
                        const node_path = std.fmt.bufPrint(&full_buf, "{s}\\AppData\\Local\\Volta\\tools\\image\\node\\{s}\\node.exe", .{ home, ver }) catch continue;
                        var node_w: [1200:0]u16 = @splat(0);
                        if ((wchar_mod.toUtf16Z(node_w[0..], node_path) catch null) != null) {
                            if (platform.fileAttributes(&node_w) != w.INVALID_FILE_ATTRIBUTES) {
                                var cli_buf: [600]u8 = undefined;
                                const cli = std.fmt.bufPrint(&cli_buf, "{s}\\AppData\\Local\\Volta\\tools\\image\\packages\\typescript-language-server\\node_modules\\typescript-language-server\\lib\\cli.mjs", .{home}) catch return null;
                                var cli_w: [600:0]u16 = @splat(0);
                                _ = wchar_mod.toUtf16Z(cli_w[0..], cli) catch return null;
                                if (platform.fileAttributes(&cli_w) != w.INVALID_FILE_ATTRIBUTES) {
                                    // The server also needs the TypeScript library (tsserver).
                                    // Volta keeps it in its own package image; the 6.x CLI
                                    // dropped --tsserver-path, so it goes out as
                                    // initializationOptions.tsserver.path (the caller reads
                                    // `ts_path_out`).
                                    var ts_lib_buf: [600]u8 = undefined;
                                    const ts_lib = std.fmt.bufPrint(&ts_lib_buf, "{s}\\AppData\\Local\\Volta\\tools\\image\\packages\\typescript\\node_modules\\typescript\\lib", .{home}) catch "";
                                    var ts_w: [600:0]u16 = @splat(0);
                                    const ts_found = if ((wchar_mod.toUtf16Z(ts_w[0..], ts_lib) catch null) != null)
                                        platform.fileAttributes(&ts_w) != w.INVALID_FILE_ATTRIBUTES
                                    else
                                        false;
                                    if (ts_found) {
                                        if (ts_path_out) |tp| {
                                            if (ts_lib.len < tp.len) {
                                                @memset(tp, 0);
                                                @memcpy(tp[0..ts_lib.len], ts_lib);
                                            }
                                        }
                                    }
                                    if (std.fmt.bufPrint(command_out, "\"{s}\" \"{s}\" --stdio", .{ node_path, cli })) |cmd| {
                                        return cmd;
                                    } else |_| {
                                        // Best-effort: candidate command exceeds caller buffer; keep probing other versions.
                                    }
                                }
                            }
                        }
                    }
                }
                if (platform.findNextFile(h, &fd) == 0) break;
            }
        }
    }

    // npm-classic layouts (node on PATH) are v2 — FOCUSZ_TS_LSP covers
    // other layouts for now.
    return null;
}

test "lsp client: initialize handshake sends initialized BEFORE flushing pending didOpen" {
    const alloc = std.testing.allocator;
    var sink: std.ArrayListUnmanaged(u8) = .empty;
    defer sink.deinit(alloc);

    var c = Client.init(alloc);
    defer c.deinit();
    c.test_out = &sink;
    c.state.store(.starting, .release);
    try std.testing.expect(c.isAlive());
    try std.testing.expectEqual(State.starting, c.getState());

    try c.documentOpened("C:\\proj\\a.ts", "typescript", "const a = 1;");
    try std.testing.expectEqual(@as(usize, 0), sink.items.len);
    try std.testing.expect(c.pending_out.items.len > 0);

    c.handleMessage("{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"capabilities\":{}}}");
    try std.testing.expectEqual(State.running, c.getState());
    try std.testing.expectEqual(@as(usize, 0), c.pending_out.items.len);

    const init_pos = std.mem.indexOf(u8, sink.items, "\"method\":\"initialized\"") orelse return error.MissingInitialized;
    const open_pos = std.mem.indexOf(u8, sink.items, "\"method\":\"textDocument/didOpen\"") orelse return error.MissingDidOpen;
    try std.testing.expect(init_pos < open_pos);
}

test "lsp client: per-client doc_versions and versionSlot two-pass scan prevent regression" {
    const alloc = std.testing.allocator;
    var sink_a: std.ArrayListUnmanaged(u8) = .empty;
    defer sink_a.deinit(alloc);
    var sink_b: std.ArrayListUnmanaged(u8) = .empty;
    defer sink_b.deinit(alloc);

    var c1 = Client.init(alloc);
    defer c1.deinit();
    c1.test_out = &sink_a;
    c1.state.store(.running, .release);

    var c2 = Client.init(alloc);
    defer c2.deinit();
    c2.test_out = &sink_b;
    c2.state.store(.running, .release);

    try c1.documentOpened("C:\\proj\\a.ts", "typescript", "");
    try c1.documentOpened("C:\\proj\\b.ts", "typescript", "");
    try c1.documentChanged("C:\\proj\\b.ts", "1"); // v2
    try c1.documentChanged("C:\\proj\\b.ts", "2"); // v3
    try std.testing.expectEqual(@as(?i64, 3), c1.knownDocVersion("c:\\proj\\b.ts"));

    // c2 tracks its own independent version for the same path.
    try c2.documentOpened("C:\\proj\\b.ts", "typescript", "");
    try std.testing.expectEqual(@as(?i64, 1), c2.knownDocVersion("C:\\proj\\b.ts"));
    try std.testing.expectEqual(@as(?i64, 3), c1.knownDocVersion("C:\\proj\\b.ts"));

    // Close slot 0 (a.ts) then edit b.ts: must match slot 1 (b.ts) instead of taking empty slot 0.
    try c1.documentClosed("C:\\proj\\a.ts");
    try c1.documentChanged("C:\\proj\\b.ts", "3"); // v4
    try std.testing.expectEqual(@as(?i64, 4), c1.knownDocVersion("C:\\proj\\b.ts"));
    try std.testing.expectEqual(@as(usize, 2), c1.doc_versions.items.len);
    try std.testing.expectEqual(@as(u16, 0), c1.doc_versions.items[0].len);

    // Stale diagnostics (version 2 < 4) dropped; fresh diagnostics (version 4) accepted.
    c1.handleMessage("{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/publishDiagnostics\",\"params\":{\"uri\":\"file:///c:/proj/b.ts\",\"version\":2,\"diagnostics\":[{\"range\":{\"start\":{\"line\":0,\"character\":0},\"end\":{\"line\":0,\"character\":1}},\"severity\":1,\"message\":\"stale\"}]}}");
    var diags: DocDiags = .{};
    try std.testing.expect(!c1.takeDiagnostics("C:\\proj\\b.ts", &diags));

    c1.handleMessage("{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/publishDiagnostics\",\"params\":{\"uri\":\"file:///c:/proj/b.ts\",\"version\":4,\"diagnostics\":[{\"range\":{\"start\":{\"line\":0,\"character\":0},\"end\":{\"line\":0,\"character\":1}},\"severity\":1,\"message\":\"fresh\"}]}}");
    try std.testing.expect(c1.takeDiagnostics("C:\\proj\\b.ts", &diags));
    try std.testing.expectEqual(@as(u16, 1), diags.count);
    try std.testing.expectEqualStrings("fresh", diags.diags[0].msg[0..diags.diags[0].msg_len]);
}

test "lsp client: opened_paths tracks >8 live docs and deinit frees unconsumed compl_arena" {
    const alloc = std.testing.allocator;
    var sink: std.ArrayListUnmanaged(u8) = .empty;
    defer sink.deinit(alloc);

    var c = Client.init(alloc);
    defer c.deinit();
    c.test_out = &sink;
    c.state.store(.running, .release);

    var paths: [16][32]u8 = undefined;
    for (0..16) |i| {
        const p = std.fmt.bufPrint(&paths[i], "C:\\proj\\f{d}.ts", .{i}) catch unreachable;
        try c.documentOpened(p, "typescript", "const x = 1;");
    }
    for (0..16) |i| {
        const p = std.fmt.bufPrint(&paths[i], "C:\\proj\\f{d}.ts", .{i}) catch unreachable;
        try std.testing.expect(c.knowsDocument(p));
    }
    try c.documentClosed("C:\\proj\\f3.ts");
    try std.testing.expect(!c.knowsDocument("C:\\proj\\f3.ts"));
    try std.testing.expect(c.knowsDocument("C:\\proj\\f15.ts"));

    // Unconsumed completion response must be freed by Client.deinit without leaking.
    c.handleMessage("{\"jsonrpc\":\"2.0\",\"id\":3001,\"result\":{\"items\":[{\"label\":\"alpha\"},{\"label\":\"beta\"}]}}");
    try std.testing.expect(c.compl_arena.len > 0);

    // Oversized root fails before spawning any process.
    var bad_root: [2100]u8 = undefined;
    @memset(&bad_root, 'a');
    bad_root[0] = 'C';
    bad_root[1] = ':';
    bad_root[2] = '\\';
    var c_err = Client.init(alloc);
    defer c_err.deinit();
    try std.testing.expectError(error.BadRoot, c_err.start("nonexistent.exe", &bad_root, null, 0));
    try std.testing.expectEqual(State.stopped, c_err.getState());
}

test "P2-17: handleDiagnostics, DocVersion, and definition preserve >600-byte paths without truncation" {
    const t = std.testing;
    const alloc = t.allocator;
    var sink: std.ArrayListUnmanaged(u8) = .empty;
    defer sink.deinit(alloc);

    var c = Client.init(alloc);
    defer c.deinit();
    c.test_out = &sink;
    c.state.store(.running, .release);

    var path_arr: [700]u8 = undefined;
    const prefix = "C:\\long_workspace\\";
    @memcpy(path_arr[0..prefix.len], prefix);
    var pos: usize = prefix.len;
    while (pos + 24 < 660) {
        const seg = "nested_directory_level_\\";
        @memcpy(path_arr[pos..][0..seg.len], seg);
        pos += seg.len;
    }
    const tail = "module.ts";
    @memcpy(path_arr[pos..][0..tail.len], tail);
    pos += tail.len;
    const long_path = path_arr[0..pos];
    try t.expect(long_path.len > 600);

    try c.documentOpened(long_path, "typescript", "const x = 1;");
    try c.documentChanged(long_path, "const x = 2;"); // version 2
    try t.expect(c.knowsDocument(long_path));
    try t.expectEqual(@as(?i64, 2), c.knownDocVersion(long_path));

    var uri_buf: [2048]u8 = undefined;
    const uri = protocol.pathToUri(long_path, &uri_buf).?;

    // Stale version 1 diagnostic for >600-byte path must still be filtered out.
    var msg_buf: [4096]u8 = undefined;
    const stale_msg = try std.fmt.bufPrint(
        &msg_buf,
        "{{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/publishDiagnostics\",\"params\":{{\"uri\":\"{s}\",\"version\":1,\"diagnostics\":[{{\"range\":{{\"start\":{{\"line\":0,\"character\":0}},\"end\":{{\"line\":0,\"character\":1}}}},\"severity\":1,\"message\":\"stale\"}}]}}}}",
        .{uri},
    );
    c.handleMessage(stale_msg);
    var diags: DocDiags = .{};
    try t.expect(!c.takeDiagnostics(long_path, &diags));

    // Fresh version 2 diagnostic preserves the full >600-byte path and message.
    const fresh_msg = try std.fmt.bufPrint(
        &msg_buf,
        "{{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/publishDiagnostics\",\"params\":{{\"uri\":\"{s}\",\"version\":2,\"diagnostics\":[{{\"range\":{{\"start\":{{\"line\":0,\"character\":6}},\"end\":{{\"line\":0,\"character\":7}}}},\"severity\":2,\"message\":\"long path ok\"}}]}}}}",
        .{uri},
    );
    c.handleMessage(fresh_msg);
    try t.expect(c.takeDiagnostics(long_path, &diags));
    try t.expectEqualStrings(long_path, diags.pathSlice());
    try t.expectEqual(@as(u16, 1), diags.count);
    try t.expectEqualStrings("long path ok", diags.diags[0].msg[0..diags.diags[0].msg_len]);

    // Definition response for >600-byte path also round-trips without truncation.
    const def_msg = try std.fmt.bufPrint(
        &msg_buf,
        "{{\"jsonrpc\":\"2.0\",\"id\":2001,\"result\":{{\"uri\":\"{s}\",\"range\":{{\"start\":{{\"line\":3,\"character\":4}},\"end\":{{\"line\":3,\"character\":8}}}}}}}}",
        .{uri},
    );
    c.handleMessage(def_msg);
    var out_path: [2048]u8 = @splat(0);
    var out_line: u32 = 0;
    var out_col: u32 = 0;
    try t.expect(c.takeDefinition(2001, &out_path, &out_line, &out_col));
    const got_len = std.mem.indexOfScalar(u8, &out_path, 0) orelse out_path.len;
    try t.expectEqualStrings(long_path, out_path[0..got_len]);
    try t.expectEqual(@as(u32, 3), out_line);
    try t.expectEqual(@as(u32, 4), out_col);
}
