//! LSP manager: language -> server definitions + a small pool of running
//! client processes (report: multi-language LSP). One SERVER PROCESS per
//! (definition, root) pair — opening two files of the same language in the
//! same project shares the process, different languages/projects get their
//! own (TTextEditor Manager.pas FindInstance model).
//!
//! Built-in definitions: TypeScript (volta/npm probe) and Python
//! (pyright-langserver, same npm layout). focus-config `[lsp.<name>]`
//! sections add/override definitions (step 3).
//!
//! The protocol layer (client.zig) is language-agnostic; everything
//! language-specific lives in the Definition: extensions, the languageId
//! string sent in didOpen, the command line and the initializationOptions.
const std = @import("std");

const app_mod = @import("../app.zig");
const client_mod = @import("client.zig");
const platform = @import("../platform/mod.zig");
const viewport = @import("../viewport.zig");
const editor_manager = @import("../editor_manager.zig");
const protocol = @import("protocol.zig");
const w = @import("../c.zig").w;
const Buffer = @import("../buffer.zig").Buffer;

const App = app_mod.App;

/// ms to wait after the last edit before sending didChange.
pub const change_debounce_ms: u64 = 300;

/// Max simultaneously running server processes (per (def,root) pairs).
pub const max_servers: usize = 4;

/// One language's server description. `command` is a full quoted-ready
/// command line (the probe functions build it); `{TSSERVER}` inside it is
/// substituted with the detected tsserver library path when present.
pub const Definition = struct {
    name: []const u8,
    exts: []const []const u8,
    language_id: []const u8,
    command: []const u8,
    /// Non-null: probe fn that may fill `extra_out` (e.g. the tsserver
    /// library dir) — returned separately so initialize can route it into
    /// initializationOptions.
    detect: ?*const fn (cmd_out: []u8, extra_out: ?[]u8) ?[]const u8 = null,
    init_options_key: ?[]const u8 = null, // e.g. "tsserver" -> {tsserver:{path:...}}
};

/// Probe: pyright via the same volta/npm layout as TS (npm-global shim
/// cannot be spawned directly on Windows — resolve node.exe + cli.js).
pub fn detectPyrightForTest(cmd_out: []u8) ?[]const u8 {
    return detectPyright(cmd_out, null);
}

fn detectPyright(cmd_out: []u8, extra_out: ?[]u8) ?[]const u8 {
    _ = extra_out; // pyright needs no extra init path
    const wchar_mod = @import("../wchar.zig");
    var home_w: [520]u16 = undefined;
    const home_n = platform.readEnv(std.unicode.utf8ToUtf16LeStringLiteral("USERPROFILE"), &home_w);
    if (home_n == 0 or home_n >= home_w.len) return null;
    var home_u8: [520 * 3]u8 = undefined;
    const home_len = wchar_mod.utf16LeToUtf8Bounded(&home_u8, home_w[0..home_n]) catch return null;
    const home: []const u8 = home_u8[0..home_len];

    // node.exe: same FindFirstFile two-step as the TS probe.
    var dir_pat: [576:0]u16 = @splat(0);
    var pat_buf: [576]u8 = undefined;
    const pat8 = std.fmt.bufPrint(&pat_buf, "{s}\\AppData\\Local\\Volta\\tools\\image\\node\\*", .{home}) catch return null;
    _ = wchar_mod.toUtf16Z(dir_pat[0..], pat8) catch return null;
    var fd: w.WIN32_FIND_DATAW = std.mem.zeroes(w.WIN32_FIND_DATAW);
    const h = platform.findFirstFile(&dir_pat, &fd);
    if (h == w.INVALID_HANDLE_VALUE or h == null) return null;
    defer _ = platform.findClose(h);
    while (true) {
        const is_dir = (fd.dwFileAttributes & w.FILE_ATTRIBUTE_DIRECTORY) != 0;
        if (is_dir) {
            const cname: [*:0]const u16 = @ptrCast(&fd.cFileName);
            const cname_slice: []const u16 = cname[0..std.mem.len(cname)];
            var node_exe: [260 * 3]u8 = undefined;
            const name_len = wchar_mod.utf16LeToUtf8Bounded(&node_exe, cname_slice) catch 0;
            const ver: []const u8 = node_exe[0..name_len];
            if (ver.len > 0 and ver[0] != '.') {
                var full_buf: [1200]u8 = undefined;
                const node_path = std.fmt.bufPrint(&full_buf, "{s}\\AppData\\Local\\Volta\\tools\\image\\node\\{s}\\node.exe", .{ home, ver }) catch continue;
                var node_w: [1200:0]u16 = @splat(0);
                if ((@import("../wchar.zig").toUtf16Z(node_w[0..], node_path) catch null) != null) {
                    if (platform.fileAttributes(&node_w) != w.INVALID_FILE_ATTRIBUTES) {
                        var cli_buf: [700]u8 = undefined;
                        const cli_len = std.fmt.bufPrint(&cli_buf, "{s}\\AppData\\Local\\Volta\\tools\\image\\packages\\pyright\\node_modules\\pyright\\langserver.index.js", .{home}) catch return null;
                        var cli_w: [700:0]u16 = @splat(0);
                        _ = @import("../wchar.zig").toUtf16Z(cli_w[0..], cli_len) catch return null;
                        if (platform.fileAttributes(&cli_w) != w.INVALID_FILE_ATTRIBUTES) {
                            if (std.fmt.bufPrint(cmd_out, "\"{s}\" \"{s}\" --stdio", .{ node_path, cli_len })) |cmd| {
                                return cmd;
                            } else |_| {}
                        }
                    }
                }
            }
        }
        if (platform.findNextFile(h, &fd) == 0) break;
    }
    return null;
}

fn detectTypeScriptWrapped(cmd_out: []u8, extra_out: ?[]u8) ?[]const u8 {
    return client_mod.detectTypeScriptServer(cmd_out, extra_out);
}

/// Built-in definitions (config `[lsp.*]` sections can add more, step 3).
pub const builtin_defs = [_]Definition{
    .{
        .name = "typescript",
        .exts = &[_][]const u8{ ".ts", ".tsx", ".js", ".jsx", ".mjs" },
        .language_id = "typescript",
        .command = "", // filled by detect
        .detect = detectTypeScriptWrapped,
        .init_options_key = "tsserver",
    },
    .{
        .name = "python",
        .exts = &[_][]const u8{ ".py", ".pyi" },
        .language_id = "python",
        .command = "",
        .detect = detectPyright,
    },
};

/// Find the definition handling this path (first ext match wins).
/// Config [lsp.*] definitions WIN over builtins (project overrides), but
/// they are per-App state, so definitionFor takes the App. The no-App
/// variant (tests/startup) sees builtins only.
pub fn definitionFor(a: *App, path: []const u8) ?*const Definition {
    var i: usize = 0;
    while (i < a.lsp_cfg_count) : (i += 1) {
        const d = &a.lsp_cfg_defs[i];
        for (d.exts) |e| {
            if (std.ascii.endsWithIgnoreCase(path, e)) return d;
        }
    }
    for (&builtin_defs) |*d| {
        for (d.exts) |e| {
            if (std.ascii.endsWithIgnoreCase(path, e)) return d;
        }
    }
    return null;
}

/// True when some definition handles this path.
pub fn isLspPath(a: *App, path: []const u8) bool {
    return definitionFor(a, path) != null;
}

/// Back-compat shim for existing callers (tests use it).
pub fn isTsPath(a: *App, path: []const u8) bool {
    const d = definitionFor(a, path) orelse return false;
    return std.mem.eql(u8, d.name, "typescript");
}

/// One running server: which definition + what root it was started for.
pub const Server = struct {
    def: *const Definition,
    root: [1024]u8 = undefined,
    root_len: u16 = 0,
    client: *client_mod.Client,

    pub fn rootSlice(self: *const Server) []const u8 {
        return self.root[0..self.root_len];
    }

    fn matches(self: *const Server, def: *const Definition, root: []const u8) bool {
        return self.def == def and std.mem.eql(u8, self.rootSlice(), root);
    }
};

/// Full buffer text into a fresh allocation (LSP sends whole documents).
fn bufferText(a: *App, buf: *Buffer) ?[]u8 {
    const text = a.allocator.alloc(u8, buf.len) catch return null;
    _ = buf.copyRange(0, buf.len, text);
    return text;
}

/// Root-key buffer (UI thread only — rootFor's result must outlive the
/// call because Server.matches compares against it lazily).
var root_key_buf: [2048]u8 = undefined;

/// Root for a file under `def`: the explicit project root when set, else
/// the file's directory (per-language root markers are v2 — the explicit
/// root + file-dir cover the E2E'd cases). The key is ABSOLUTE (review
/// P1-5): dirname of a relative slot path ("gui-test") used to key a
/// different server than the absolute project root that appears after the
/// session restore re-runs loadConfig — two live servers for one file,
/// diagnostics racing between them (seen live: two node children of one
/// editor process).
fn rootFor(a: *App, path: []const u8) ?[]const u8 {
    if (a.layout.project_root) |pr| return pr;
    const dir = std.fs.path.dirname(path) orelse return null;
    return client_mod.absPathInto(dir, &root_key_buf) orelse dir;
}

/// Find a running server for (def, root), else lazily start one. Null =
/// nothing found/detected for this language (caller skips silently).
fn serverFor(a: *App, def: *const Definition, root: []const u8) ?*Server {
    // Recycle dead instances first (review 2026-11-04 P0-3): a crashed
    // server's reader hits EOF and flips isAlive() false, but the corpse
    // used to stay in the pool forever — later lookups kept returning it,
    // sends were silently dropped, and the language went permanently dead
    // (the pool cap made that self-amplifying across projects). Removing
    // the corpse here lets the lazy-start below respawn a fresh process,
    // and manager.tick's didOpen self-heal re-syncs its documents.
    {
        var i: usize = 0;
        while (i < a.lsp_servers.items.len) {
            const s = &a.lsp_servers.items[i];
            if (s.client.isAlive()) {
                i += 1;
                continue;
            }
            s.client.deinit(); // joins the already-finished reader thread
            a.allocator.destroy(s.client);
            _ = a.lsp_servers.orderedRemove(i);
        }
    }
    for (a.lsp_servers.items) |*s| {
        if (s.matches(def, root)) return s;
    }
    if (a.lsp_servers.items.len >= max_servers) return null;
    if (a.window.hwnd == null) return null;

    var cmd_buf: [1024]u8 = undefined;
    var extra_buf: [600]u8 = @splat(0);
    // Command resolution: config-declared definitions carry a static
    // command line; builtin ones go through their probe fn.
    const cmd = if (def.detect) |probe|
        (probe(&cmd_buf, &extra_buf) orelse return null)
    else
        (std.fmt.bufPrint(&cmd_buf, "{s}", .{def.command}) catch return null);

    const c = a.allocator.create(client_mod.Client) catch return null;
    c.* = client_mod.Client.init(a.allocator);
    if (extra_buf[0] != 0 and def.init_options_key != null) {
        // Route the probe's extra (e.g. the tsserver library dir) into the
        // initializationOptions under the definition's key.
        if (std.mem.eql(u8, def.init_options_key.?, "tsserver")) {
            var n: usize = 0;
            while (n < extra_buf.len and extra_buf[n] != 0) n += 1;
            if (n > 0 and n <= c.tsserver_path.len) {
                @memcpy(c.tsserver_path[0..n], extra_buf[0..n]);
                c.tsserver_len = @intCast(n);
            }
        }
    }
    c.start(cmd, root, a.window.hwnd, app_mod.lsp_notify_code) catch {
        c.deinit();
        a.allocator.destroy(c);
        return null;
    };
    var s = Server{ .def = def, .client = c };
    s.root_len = @intCast(@min(root.len, s.root.len - 1));
    @memcpy(s.root[0..s.root_len], root[0..s.root_len]);
    a.lsp_servers.append(a.allocator, s) catch {
        c.deinit();
        a.allocator.destroy(c);
        return null;
    };
    // The list may have reallocated: re-derive the pointer for the caller.
    for (a.lsp_servers.items) |*st| {
        if (st.matches(def, root)) return st;
    }
    return null;
}

fn serverForPath(a: *App, path: []const u8) ?*Server {
    const def = definitionFor(a, path) orelse return null;
    const root = rootFor(a, path) orelse return null;
    return serverFor(a, def, root);
}

/// Public accessor for command handlers (hover fires on the server that
/// owns this file's language+root).
pub fn serverForPathPublic(a: *App, path: []const u8) ?*Server {
    return serverForPath(a, path);
}

/// Called from the 1s timer AND the WM notify: debounce flush, drain
/// diagnostics into paintable state (lazy start happens in onOpen, which
/// knows the language; the tick only flushes/serves already-seen languages).
pub fn tick(a: *App) void {
    // Self-heal missed didOpen: argv-opened files (the first slot) bypass
    // editor_manager.openFile entirely, and any open racing window/server
    // creation silently drops the notification — either way the server
    // never sees the document and completions/definitions return empty
    // forever (live-chased root cause of "自动提示完全不起作用").
    for (a.workspace.slots.items) |*slot| {
        const p = slot.path orelse continue;
        const def = definitionFor(a, p) orelse continue;
        const s = serverForPath(a, p) orelse continue;
        if (s.client.knowsDocument(p)) continue;
        if (bufferText(a, slot.buffer)) |text| {
            defer a.allocator.free(text);
            s.client.documentOpened(p, def.language_id, text) catch {};
        }
    }
    // Empty-completion retry (warmup): `compl_retries` counts REMAINING
    // retries; a fresh request re-arms it, an empty answer decrements it.
    // The serial must be 0 for a retry to fire (it is cleared when the
    // empty answer is consumed, below).
    if (a.compl_retries > 0 and a.compl_request_serial == 0 and viewport.qpcNow() >= a.compl_retry_at) {
        fireCompletion(a); // P1: retry must NOT re-arm the budget
    }
    // Debounced didChange flush.
    if (a.lsp_pending_path_len > 0) {
        const now = viewport.qpcNow();
        const freq = viewport.qpcFreqCached(a);
        const since_ms = if (now > a.lsp_pending_at) (now - a.lsp_pending_at) * 1000 / freq else 1 << 30;
        if (since_ms >= change_debounce_ms) flushDidChange(a);
    }

    var drained_any = false;
    for (a.lsp_servers.items) |*s| {
        var doc: client_mod.DocDiags = .{};
        while (takeOne(a, s, &doc)) {
            drained_any = true;
            storeDiags(a, &doc);
        }
        // Hover answer: current serial only (stale ones dropped in client).
        if (a.lsp_hover_serial != 0) {
            var hbuf: [1024]u8 = undefined;
            if (s.client.takeHover(a.lsp_hover_serial, &hbuf)) |n| {
                a.lsp_hover_serial = 0;
                if (n > 0) a.notify.push(hbuf[0..n]);
            }
        }
        // Cross-file guard (review P1): if the active tab changed since the
        // request fired, consume-and-drop the answer instead of popping a
        // popup in (or installing labels for) the wrong document.
        if (a.compl_request_serial != 0) {
            var gbuf: [2048]u8 = undefined;
            if (!complBelongsToActive(a, &gbuf)) {
                var d_arena: []u8 = &.{};
                var d_items: [client_mod.max_compl_items]client_mod.ComplLabel = undefined;
                if (s.client.takeCompletion(a.compl_request_serial, &d_arena, &d_items)) |_| {
                    if (d_arena.len > 0) a.allocator.free(d_arena);
                }
                a.compl_request_serial = 0;
                a.compl_retries = 0;
            }
        }
        // Completion harvest: null = answer still in flight; 0 = the server
        // answered EMPTY (tsserver semantic warmup) — a retryable state.
        // No live request → skip entirely (serial 0 must not be probed).
        if (a.compl_request_serial != 0) {
            var arena: []u8 = &.{};
            var items: [client_mod.max_compl_items]client_mod.ComplLabel = undefined;
            if (s.client.takeCompletion(a.compl_request_serial, &arena, &items)) |n| {
                if (n > 0) {
                    // Adopt the new arena, build FILTERED label views against the
                    // current word prefix.
                    if (a.compl_arena.len > 0) a.allocator.free(a.compl_arena);
                    a.compl_arena = arena;
                    const prefix = currentWordPrefix(a);
                    var count: usize = 0;
                    for (items[0..n]) |item| {
                        if (count >= a.compl_labels.len) break;
                        const label = arena[item.off..][0..item.len];
                        if (prefix.len > 0 and !matchesPrefix(label, prefix)) continue;
                        a.compl_labels[count] = label;
                        count += 1;
                    }
                    a.compl_count = count;
                    a.compl_sel = 0;
                    a.compl_open = count > 0;
                    a.compl_request_serial = 0;
                    a.compl_retries = 0;
                    app_mod.invalidate(a, a.window.hwnd);
                } else {
                    // Empty answer: clear the serial so the retry gate above can
                    // re-fire, and arm the next retry while budget remains.
                    // Without this the first seconds after opening a file never
                    // show completions at all (user-visible "自动提示不起作用").
                    a.compl_request_serial = 0;
                    if (a.compl_retries > 0) {
                        a.compl_retries -= 1;
                        a.compl_retry_at = viewport.qpcNow() + 1500 * viewport.qpcFreqCached(a) / 1000;
                    }
                }
            }
        }
        // Definition harvest: jump when the answer matches the in-flight serial.
        var def_path: [1024]u8 = undefined;
        var def_line: u32 = 0;
        var def_col: u32 = 0;
        if (s.client.takeDefinition(a.lsp_def_req, &def_path, &def_line, &def_col)) {
            a.lsp_def_req = 0;
            const plen = std.mem.len(@as([*:0]const u8, @ptrCast(&def_path)));
            jumpToDefinitionResult(a, def_path[0..plen], def_line, def_col);
        } else if (a.lsp_def_req != 0 and s.client.defAnswerArrived(a.lsp_def_req)) {
            // The server ANSWERED with no location: tell the user instead
            // of silence (cold-start F12 felt completely dead).
            a.lsp_def_req = 0;
            a.notify.push(@import("../i18n.zig").t(.n_lsp_no_definition));
        }
    }
    if (drained_any) app_mod.invalidate(a, a.window.hwnd);
}

/// Absolute comparison key for diagnostics lookups (review 2026-11-04
/// P0-4): diagnostics arrive under ABSOLUTE URIs while slots may carry
/// relative paths (argv/session opens) — bare comparisons never matched,
/// so relative-opened files silently had no diagnostics at all.
fn diagKey(path: []const u8, buf: []u8) []const u8 {
    return client_mod.absPathInto(path, buf) orelse path;
}

fn takeOne(a: *App, s: *Server, out: *client_mod.DocDiags) bool {
    for (a.lsp_diag_paths[0..a.lsp_diag_count]) |*p| {
        if (s.client.takeDiagnostics(p[0..pathLen(p)], out)) return true;
    }
    // First publish for a path we have not registered yet: try every open
    // file handled by THIS server's definition.
    for (a.workspace.slots.items) |slot| {
        const p = slot.path orelse continue;
        if (definitionFor(a, p)) |d| {
            if (d != s.def) continue;
            var ab: [2048]u8 = undefined;
            const key = diagKey(p, &ab);
            if (s.client.takeDiagnostics(key, out)) return true;
        }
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

/// editor_manager hook: a buffer was opened (starts its language's server
/// if this is the first file of that language).
pub fn onOpen(a: *App, path: []const u8, buf: *Buffer) void {
    const def = definitionFor(a, path) orelse return;
    const root = rootFor(a, path) orelse return;
    const s = serverFor(a, def, root) orelse return;
    if (bufferText(a, buf)) |text| {
        defer a.allocator.free(text);
        s.client.documentOpened(path, def.language_id, text) catch {};
    }
}

/// editor_manager hook (afterEdit): debounced — keep only the newest text
/// of the last edited LSP path; tick() sends it after the quiet gap.
pub fn onChange(a: *App, path: []const u8, buf: *Buffer) void {
    if (definitionFor(a, path) == null) return;
    // A switch to a DIFFERENT file flushes the previous file's pending
    // didChange synchronously first: a single pending slot would otherwise
    // drop the old file's sync, leaving that server's version stale and
    // its diagnostics misattributed (multi-language review P1).
    if (a.lsp_pending_path_len > 0 and
        !std.ascii.eqlIgnoreCase(a.lsp_pending_path[0..a.lsp_pending_path_len], path))
    {
        flushDidChange(a);
    }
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
    const path = a.lsp_pending_path[0..a.lsp_pending_path_len];
    const s = serverForPath(a, path) orelse return;
    s.client.documentChanged(path, a.lsp_pending_buf.items) catch {};
    a.lsp_pending_path_len = 0;
    a.lsp_pending_buf.clearRetainingCapacity();
}

/// editor_manager hook: buffer closed.
pub fn onClose(a: *App, path: []const u8) void {
    if (definitionFor(a, path) == null) return;
    const def = definitionFor(a, path).?;
    const root = rootFor(a, path);
    for (a.lsp_servers.items) |*s| {
        // Only close-document on a server that handles this language and
        // (when we know the root) the same project.
        if (s.def != def) continue;
        if (root) |r| {
            if (!s.matches(def, r)) continue;
        }
        s.client.documentClosed(path) catch {};
    }
    // Drop its diagnostics (swap-remove) — compare in absolute form
    // (P0-4): the stored paths came from URIs and are always absolute.
    {
        var ab: [2048]u8 = undefined;
        const key = diagKey(path, &ab);
        var i: usize = 0;
        while (i < a.lsp_diag_count) {
            if (std.ascii.eqlIgnoreCase(a.lsp_diag_paths[i][0..pathLen(&a.lsp_diag_paths[i])], key)) {
                a.lsp_diag_count -= 1;
                a.lsp_diag_paths[i] = a.lsp_diag_paths[a.lsp_diag_count];
                a.lsp_diag_diags[i] = a.lsp_diag_diags[a.lsp_diag_count];
            } else {
                i += 1;
            }
        }
    }
}

fn isWordChar(c: u8) bool {
    return (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or
        (c >= '0' and c <= '9') or c == '_' or c == '$';
}

/// The word being typed at the caret (backwards scan). Result is HEAP
/// (caller frees); empty when the caret is not in/after a word.
fn currentWordPrefix(a: *App) []const u8 {
    const buf = a.workspace.buffer;
    const cur = a.workspace.editor.focusCursor().cursor;
    var start = cur;
    while (start > 0) {
        const prev = buf.at(start - 1);
        if (!isWordChar(prev)) break;
        start -= 1;
    }
    if (start >= cur) return &.{};
    var out: [128]u8 = undefined;
    const n = @min(cur - start, out.len);
    _ = buf.copyRange(start, start + n, &out);
    return a.allocator.dupe(u8, out[0..n]) catch &.{};
}

fn matchesPrefix(label: []const u8, prefix: []const u8) bool {
    if (prefix.len > label.len) return false;
    return std.ascii.eqlIgnoreCase(label[0..prefix.len], prefix);
}

/// Fire a completion request WITHOUT touching the retry budget. The tick
/// retry path re-fires an existing request — resetting `compl_retries`
/// there (the old code did, via requestCompletion) made the "2 retries"
/// cap meaningless: warmup-empty answers retried forever, 1.5s apart
/// (review 2026-11-04 P1).
fn fireCompletion(a: *App) void {
    const path = a.workspace.slots.items[a.workspace.active].path orelse return;
    const s = serverForPath(a, path) orelse return;
    const buf = a.workspace.buffer;
    const lc = buf.byteToLineCol(a.workspace.editor.focusCursor().cursor);
    var lb: [8192]u8 = undefined;
    var lb_heap: ?[]u8 = null;
    defer if (lb_heap) |h| a.allocator.free(h);
    const content = buf.lineContentBig(lc.line, &lb, &lb_heap);
    const col16: u32 = @intCast(protocol.byteToUtf16Units(content[0..@min(lc.col, content.len)]));
    a.compl_request_serial = client_mod.nextComplSerial();
    // Ownership (review P1): remember which FILE this request belongs to —
    // late answers must never pop a popup or insert labels into a
    // different document after the user switched tabs.
    {
        var ab: [2048]u8 = undefined;
        const key = client_mod.absPathInto(path, &ab) orelse path;
        const n = @min(key.len, a.compl_path.len);
        @memcpy(a.compl_path[0..n], key[0..n]);
        a.compl_path_len = n;
    }
    s.client.completion(a.compl_request_serial, path, @intCast(lc.line), col16) catch {};
}

/// True when the in-flight completion still belongs to the ACTIVE file
/// (no tab switch since it fired).
fn complBelongsToActive(a: *App, buf: []u8) bool {
    if (a.compl_path_len == 0) return true; // no request context: tolerate
    const path = a.workspace.slots.items[a.workspace.active].path orelse return false;
    const key = client_mod.absPathInto(path, buf) orelse path;
    return std.ascii.eqlIgnoreCase(key, a.compl_path[0..a.compl_path_len]);
}

/// Auto/ctrl-space trigger: fire a completion request for the caret
/// position (the popup opens when the response drains).
pub fn requestCompletion(a: *App) void {
    fireCompletion(a);
    a.compl_retries = 2; // fresh USER trigger: up to two empty-answer retries
}

/// Accept the selected label: replace the word prefix across every cursor.
pub fn acceptCompletion(a: *App, hwnd: @import("../c.zig").w.HWND) void {
    if (!a.compl_open or a.compl_sel >= a.compl_count) return;
    var ab: [2048]u8 = undefined;
    if (!complBelongsToActive(a, &ab)) { // P1: never accept cross-file
        closeCompletion(a, hwnd);
        return;
    }
    const label = a.compl_labels[a.compl_sel];
    const buf = a.workspace.buffer;
    const ed = a.workspace.editor;
    const all = ed.allCursors();
    const n = all.len;
    const CursorEditPlan = @import("../editor.zig").CursorEditPlan;
    var plans_stack: [64]CursorEditPlan = undefined;
    var plans_heap: ?[]CursorEditPlan = null;
    defer if (plans_heap) |h| ed.allocator.free(h);
    const plans: []CursorEditPlan = if (n <= 64) plans_stack[0..n] else blk: {
        plans_heap = ed.allocator.alloc(CursorEditPlan, n) catch {
            closeCompletion(a, hwnd);
            return;
        };
        break :blk plans_heap.?;
    };
    for (all, 0..) |cp, i| {
        var start = cp.start();
        while (start > 0) {
            const prev = buf.at(start - 1);
            if (!isWordChar(prev)) break;
            start -= 1;
        }
        plans[i] = .{
            .del_start = start,
            .del_end = cp.end(),
            .insert = label,
            .new_cursor = start + label.len,
            .new_anchor = start + label.len,
        };
    }
    ed.applyEditAcrossCursors(buf, plans) catch {};
    closeCompletion(a, hwnd);
    editor_manager.afterEdit(a, hwnd);
}

/// Close the popup and release its label memory.
pub fn closeCompletion(a: *App, hwnd: @import("../c.zig").w.HWND) void {
    // Also cancel any pending empty-answer retry AND the in-flight request
    // (review P1): Escape/click/accept must stop the popup from resurrecting
    // itself when a late answer drains on the next tick.
    a.compl_retries = 0;
    a.compl_request_serial = 0;
    a.compl_path_len = 0;
    if (!a.compl_open) return;
    a.compl_open = false;
    a.compl_count = 0;
    a.compl_sel = 0;
    if (a.compl_arena.len > 0) a.allocator.free(a.compl_arena);
    a.compl_arena = &.{};
    app_mod.invalidate(a, hwnd);
}

/// Move the popup selection (wrap-around).
pub fn moveCompletionSel(a: *App, delta: isize) void {
    if (a.compl_count == 0) return;
    const n: isize = @intCast(a.compl_count);
    var sel: isize = @as(isize, @intCast(a.compl_sel)) + delta;
    if (sel < 0) sel = n - 1;
    if (sel >= n) sel = 0;
    a.compl_sel = @intCast(sel);
    app_mod.invalidate(a, a.window.hwnd);
}

/// Fire a definition request for the caret symbol (F12 / palette).
pub fn requestDefinition(a: *App) void {
    const path = a.workspace.slots.items[a.workspace.active].path orelse return;
    const s = serverForPath(a, path) orelse return;
    const buf = a.workspace.buffer;
    const lc = buf.byteToLineCol(a.workspace.editor.focusCursor().cursor);
    var lb: [8192]u8 = undefined;
    var lb_heap: ?[]u8 = null;
    defer if (lb_heap) |h| a.allocator.free(h);
    const content = buf.lineContentBig(lc.line, &lb, &lb_heap);
    const col16: u32 = @intCast(protocol.byteToUtf16Units(content[0..@min(lc.col, content.len)]));
    a.lsp_def_req = client_mod.nextDefSerial();
    s.client.definition(a.lsp_def_req, path, @intCast(lc.line), col16) catch {};
}

/// Land a definition answer: open the target file and jump to line/col.
fn jumpToDefinitionResult(a: *App, path: []const u8, line: u32, col16: u32) void {
    if (path.len == 0) return;
    editor_manager.openFile(a, path) catch return;
    const buf = a.workspace.buffer;
    const target_line = @min(line, buf.lineCount() -| 1);
    const line_start = buf.lineColToByte(target_line, 0);
    const line_len = buf.lineLenNoNewline(target_line);
    var lb: [8192]u8 = undefined;
    var lb_heap: ?[]u8 = null;
    defer if (lb_heap) |h| a.allocator.free(h);
    const content = buf.lineContentBig(target_line, &lb, &lb_heap);
    // UTF-16 units -> BYTE offset (review 2026-11-04 P0-1): the old call used
    // byteToUtf16Units (the inverse), which happens to be the identity on
    // ASCII lines but lands mid-multibyte-character on CJK/emoji lines.
    // utf16UnitsToByte clamps past-EOL columns itself.
    const col_byte = protocol.utf16UnitsToByte(content[0..@min(line_len, content.len)], col16);
    a.workspace.editor.setSinglePos(line_start + col_byte);
    @import("../viewport.zig").jumpToLineNoAnchor(a, target_line);
    if (a.window.hwnd) |h| {
        editor_manager.updateTitle(a, h);
        app_mod.invalidate(a, h);
    }
}

/// Auto-complete trigger from the typing path: a word char or "." (after
/// the caret) opens/refreshes the popup; anything else closes it. The
/// server not running / non-LSP files are silent no-ops.
pub fn onTextTyped(a: *App, cp: u16) void {
    const path = a.workspace.slots.items[a.workspace.active].path orelse return;
    if (!isLspPath(a, path)) return;
    if (a.overlay.kind != .none) return; // modal owns the keys
    const is_word = (cp >= 'a' and cp <= 'z') or (cp >= 'A' and cp <= 'Z') or
        (cp >= '0' and cp <= '9') or cp == '_' or cp == '$' or cp == '.';
    if (!is_word) {
        closeCompletion(a, a.window.hwnd);
        return;
    }
    requestCompletion(a);
}

/// WM notify (diagnostics/hover arrived): drain now — keeps the UI
/// responsive without waiting for the 1s tick.
pub fn onNotify(a: *App) void {
    tick(a);
}

/// Diagnostics for a path (for painting; null = none).
pub fn diagsFor(a: *App, path: []const u8) ?*const client_mod.DocDiags {
    var ab: [2048]u8 = undefined;
    const key = diagKey(path, &ab); // P0-4: compare in absolute form
    for (a.lsp_diag_paths[0..a.lsp_diag_count], 0..) |*p, i| {
        if (std.ascii.eqlIgnoreCase(p[0..pathLen(p)], key)) return &a.lsp_diag_diags[i];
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

/// Teardown (WM_DESTROY): stop every server, free everything.
pub fn shutdown(a: *App) void {
    for (a.lsp_servers.items) |*s| {
        s.client.deinit();
    }
    a.lsp_servers.clearAndFree(a.allocator);
    a.lsp_pending_buf.deinit(a.allocator);
    a.lsp_pending_path_len = 0;
    a.lsp_diag_count = 0;
}
