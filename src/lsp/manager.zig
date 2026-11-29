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
const i18n = @import("../i18n.zig");
const Buffer = @import("../buffer.zig").Buffer;
const SmallBuf = @import("../small_buf.zig").SmallBuf;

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

/// Find the definition handling this path.
/// Config `[lsp.*]` definitions WIN over builtins, and later entries
/// (project-level overrides) win over earlier (global) entries (P1-5).
pub fn definitionFor(a: *App, path: []const u8) ?*const Definition {
    var i: usize = a.lsp_cfg_count;
    while (i > 0) {
        i -= 1;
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

fn cleanPathForCompare(raw: []const u8, buf: []u8) []const u8 {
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
    if (!unc and s.len >= 2 and (s[0] == '\\' or s[0] == '/') and (s[1] == '\\' or s[1] == '/')) {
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

fn rootsEqual(a_path: []const u8, b_path: []const u8) bool {
    var ba: [2048]u8 = undefined;
    var bb: [2048]u8 = undefined;
    const sa = cleanPathForCompare(a_path, &ba);
    const sb = cleanPathForCompare(b_path, &bb);
    if (sa.len == 0 or sb.len == 0) return false;
    return std.ascii.eqlIgnoreCase(sa, sb);
}

fn isPathUnderRoot(path: []const u8, root: []const u8) bool {
    var bp: [2048]u8 = undefined;
    var br: [2048]u8 = undefined;
    const sp = cleanPathForCompare(path, &bp);
    const sr = cleanPathForCompare(root, &br);
    if (sr.len == 0 or sp.len < sr.len) return false;
    if (!std.ascii.eqlIgnoreCase(sp[0..sr.len], sr)) return false;
    if (sp.len == sr.len) return true;
    return sr[sr.len - 1] == '\\' or sp[sr.len] == '\\';
}

fn hasRootMarker(dir: []const u8) bool {
    const wchar_mod = @import("../wchar.zig");
    const markers = [_][]const u8{
        ".git",
        "package.json",
        "tsconfig.json",
        "pyproject.toml",
        "focus-config",
        ".focus-config",
        "build.zig",
        "build.zig.zon",
        "Cargo.toml",
        "go.mod",
        "Makefile",
        "CMakeLists.txt",
    };
    var probe_u8: [1200]u8 = undefined;
    var probe_w: [1200:0]u16 = @splat(0);
    for (markers) |mk| {
        const joined = std.fmt.bufPrint(&probe_u8, "{s}\\{s}", .{ dir, mk }) catch continue;
        _ = wchar_mod.toUtf16Z(probe_w[0..], joined) catch continue;
        if (platform.getFileAttributes(@ptrCast(&probe_w)) != w.INVALID_FILE_ATTRIBUTES) return true;
    }
    return false;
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
        return self.def == def and rootsEqual(self.rootSlice(), root);
    }
};

/// Full buffer text into a fresh allocation (LSP sends whole documents).
fn bufferText(a: *App, buf: *Buffer) ?[]u8 {
    const text = a.allocator.alloc(u8, buf.len) catch return null;
    _ = buf.copyRange(0, buf.len, text);
    return text;
}

/// Root for a file under `def`: use `a.layout.project_root` ONLY when `path`
/// actually resides inside `project_root` (P1-4); otherwise derive the root
/// from `path`'s directory / nearest ancestor project marker so retained dirty
/// files from an old project never cross-attach to the new project's LSP server.
/// The returned key is ALWAYS absolute (stored in `buf`).
fn rootFor(a: *App, path: []const u8, buf: []u8) ?[]const u8 {
    var path_abs_buf: [2048]u8 = undefined;
    const path_abs = client_mod.absPathInto(path, &path_abs_buf) orelse path;

    if (a.layout.project_root) |pr| {
        var pr_abs_buf: [2048]u8 = undefined;
        const pr_abs = client_mod.absPathInto(pr, &pr_abs_buf) orelse pr;
        if (isPathUnderRoot(path_abs, pr_abs)) {
            if (pr_abs.len <= buf.len) {
                @memcpy(buf[0..pr_abs.len], pr_abs);
                return buf[0..pr_abs.len];
            }
            return pr;
        }
    }

    const dir = std.fs.path.dirname(path_abs) orelse return null;
    var chosen: []const u8 = dir;
    var cur: []const u8 = dir;
    while (cur.len > 3) {
        if (hasRootMarker(cur)) {
            chosen = cur;
            break;
        }
        const parent = std.fs.path.dirname(cur) orelse break;
        if (parent.len >= cur.len or parent.len <= 3) break;
        cur = parent;
    }
    if (chosen.len > buf.len) return null;
    @memcpy(buf[0..chosen.len], chosen);
    return buf[0..chosen.len];
}

fn hasOpenSlotUnderRoot(a: *App, root: []const u8) bool {
    if (root.len == 0) return false;
    for (a.workspace.slots.items) |slot| {
        const sp = slot.path orelse continue;
        var ab: [2048]u8 = undefined;
        const sp_abs = client_mod.absPathInto(sp, &ab) orelse sp;
        if (isPathUnderRoot(sp_abs, root)) return true;
    }
    return false;
}

/// Evict one idle server (whose root has no open buffer slots), preferring
/// servers whose root does not match the current `a.layout.project_root`.
fn evictIdleServer(a: *App) bool {
    var evict_idx: ?usize = null;
    for (a.lsp_servers.items, 0..) |*s, idx| {
        const root = s.rootSlice();
        if (hasOpenSlotUnderRoot(a, root)) continue;
        const is_current_proj = if (a.layout.project_root) |pr| rootsEqual(root, pr) else false;
        if (!is_current_proj) {
            evict_idx = idx;
            break;
        }
        if (evict_idx == null) evict_idx = idx;
    }
    const ei = evict_idx orelse return false;
    const s = &a.lsp_servers.items[ei];
    s.client.deinit();
    a.allocator.destroy(s.client);
    _ = a.lsp_servers.orderedRemove(ei);
    return true;
}

/// Stop and remove LSP servers that do not match the new `a.layout.project_root`
/// and have no open buffer slots under their root (P1-4).
pub fn onProjectSwitch(a: *App) void {
    var i: usize = 0;
    while (i < a.lsp_servers.items.len) {
        const s = &a.lsp_servers.items[i];
        const root = s.rootSlice();
        const matches_project = if (a.layout.project_root) |pr| rootsEqual(root, pr) else false;
        if (!matches_project and !hasOpenSlotUnderRoot(a, root)) {
            s.client.deinit();
            a.allocator.destroy(s.client);
            _ = a.lsp_servers.orderedRemove(i);
        } else {
            i += 1;
        }
    }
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
    if (a.window.hwnd == null) return null;

    var cmd_buf: [1024]u8 = undefined;
    var extra_buf: [600]u8 = @splat(0);
    // Command resolution: config-declared definitions carry a static
    // command line; builtin ones go through their probe fn.
    const cmd = if (def.detect) |probe|
        (probe(&cmd_buf, &extra_buf) orelse return null)
    else
        (std.fmt.bufPrint(&cmd_buf, "{s}", .{def.command}) catch return null);

    // P1-4: if the pool is at capacity, evict an idle server (no open slots
    // under its root) before giving up so switching across >4 projects never
    // permanently exhausts the pool.
    if (a.lsp_servers.items.len >= max_servers) {
        if (!evictIdleServer(a)) return null;
    }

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
    var root_buf: [2048]u8 = undefined;
    const root = rootFor(a, path, &root_buf) orelse return null;
    return serverFor(a, def, root);
}

/// Public accessor for command handlers (hover fires on the server that
/// owns this file's language+root).
pub fn serverForPathPublic(a: *App, path: []const u8) ?*Server {
    return serverForPath(a, path);
}

/// Stop and remove all config-backed servers (`def` pointing into
/// `a.lsp_cfg_defs`) before `config.loadConfig` frees/overwrites the table.
/// Builtin servers (`&builtin_defs[...]`) remain alive untouched.
pub fn stopConfigServers(a: *App) void {
    const base = @intFromPtr(&a.lsp_cfg_defs[0]);
    const end = base + @sizeOf(@TypeOf(a.lsp_cfg_defs));
    var i: usize = 0;
    while (i < a.lsp_servers.items.len) {
        const s = &a.lsp_servers.items[i];
        const ptr = @intFromPtr(s.def);
        if (ptr >= base and ptr < end) {
            s.client.deinit();
            a.allocator.destroy(s.client);
            _ = a.lsp_servers.orderedRemove(i);
        } else {
            i += 1;
        }
    }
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
            s.client.documentOpened(p, def.language_id, text) catch |err| {
                platform.trace("lsp tick documentOpened failed: {}", .{err});
            };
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
        const since_ms: u64 = if (freq == 0 or now <= a.lsp_pending_at)
            0
        else
            @intCast(@min(@as(u128, now - a.lsp_pending_at) * 1000 / freq, std.math.maxInt(u64)));
        if (since_ms >= change_debounce_ms) flushDidChange(a);
    }

    // Cross-file guard (review P1): if the active tab changed since the
    // request fired, consume-and-drop the answer from every server before
    // resetting serial so no compl_arena leaks in any server.
    if (a.compl_request_serial != 0) {
        var gbuf: [2048]u8 = undefined;
        if (!complBelongsToActive(a, &gbuf)) {
            for (a.lsp_servers.items) |*s| {
                var d_arena: []u8 = &.{};
                var d_items: [client_mod.max_compl_items]client_mod.ComplLabel = undefined;
                if (s.client.takeCompletion(a.compl_request_serial, &d_arena, &d_items)) |_| {
                    if (d_arena.len > 0) a.allocator.free(d_arena);
                }
            }
            a.compl_request_serial = 0;
            a.compl_retries = 0;
        }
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
                    var prefix_buf: [128]u8 = undefined;
                    const prefix = currentWordPrefix(a, &prefix_buf);
                    var count: usize = 0;
                    for (items[0..n]) |item| {
                        if (count >= a.compl_labels.len) break;
                        const label = arena[item.off..][0..item.len];
                        if (prefix.len > 0 and !matchesPrefix(label, prefix)) continue;
                        a.compl_labels[count] = label;
                        count += 1;
                    }
                    if (count == 0) {
                        if (a.compl_arena.len > 0) a.allocator.free(a.compl_arena);
                        a.compl_arena = &.{};
                    }
                    a.compl_count = count;
                    a.compl_sel = 0;
                    a.compl_open = count > 0;
                    a.compl_request_serial = 0;
                    a.compl_retries = 0;
                    if (a.window.hwnd) |h| app_mod.invalidate(a, h);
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
    if (drained_any) {
        if (a.window.hwnd) |h| app_mod.invalidate(a, h);
    }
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
    var root_buf: [2048]u8 = undefined;
    const root = rootFor(a, path, &root_buf) orelse return;
    const s = serverFor(a, def, root) orelse return;
    if (bufferText(a, buf)) |text| {
        defer a.allocator.free(text);
        s.client.documentOpened(path, def.language_id, text) catch |err| {
            platform.trace("lsp onOpen documentOpened failed: {}", .{err});
        };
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
    a.lsp_pending_buf.ensureTotalCapacity(a.allocator, buf.len) catch return;
    a.lsp_pending_buf.clearRetainingCapacity();
    a.lsp_pending_buf.items.len = buf.len;
    _ = buf.copyRange(0, buf.len, a.lsp_pending_buf.items);
    const n = @min(path.len, a.lsp_pending_path.len);
    @memcpy(a.lsp_pending_path[0..n], path[0..n]);
    a.lsp_pending_path_len = n;
    a.lsp_pending_at = viewport.qpcNow();
}

fn flushDidChange(a: *App) void {
    if (a.lsp_pending_path_len == 0) return;
    defer {
        a.lsp_pending_path_len = 0;
        a.lsp_pending_buf.clearRetainingCapacity();
    }
    const path = a.lsp_pending_path[0..a.lsp_pending_path_len];
    const s = serverForPath(a, path) orelse return;
    s.client.documentChanged(path, a.lsp_pending_buf.items) catch |err| {
        platform.trace("lsp flushDidChange documentChanged failed: {}", .{err});
    };
}

/// editor_manager hook: buffer closed.
pub fn onClose(a: *App, path: []const u8) void {
    if (definitionFor(a, path) == null) return;
    if (a.lsp_pending_path_len > 0 and
        std.ascii.eqlIgnoreCase(a.lsp_pending_path[0..a.lsp_pending_path_len], path))
    {
        a.lsp_pending_path_len = 0;
        a.lsp_pending_buf.clearRetainingCapacity();
    }
    const def = definitionFor(a, path).?;
    var root_buf: [2048]u8 = undefined;
    const root = rootFor(a, path, &root_buf);
    for (a.lsp_servers.items) |*s| {
        // Only close-document on a server that handles this language and
        // (when we know the root) the same project.
        if (s.def != def) continue;
        if (root) |r| {
            if (!s.matches(def, r)) continue;
        }
        s.client.documentClosed(path) catch {
            // Best-effort: didClose notification may drop if server exited.
        };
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

/// The word being typed at the caret (backwards scan) into caller-supplied `out`.
/// Empty when the caret is not in/after a word.
fn currentWordPrefix(a: *App, out: []u8) []const u8 {
    const buf = a.workspace.buffer;
    const cur = a.workspace.editor.focusCursor().cursor;
    var start = cur;
    while (start > 0) {
        const prev = buf.at(start - 1);
        if (!isWordChar(prev)) break;
        start -= 1;
    }
    if (start >= cur) return &.{};
    const n = @min(cur - start, out.len);
    return buf.copyRange(start, start + n, out);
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
    if (a.workspace.active >= a.workspace.slots.items.len) return;
    const path = a.workspace.slots.items[a.workspace.active].path orelse return;
    if (a.lsp_pending_path_len > 0) flushDidChange(a);
    const s = serverForPath(a, path) orelse return;
    const buf = a.workspace.buffer;
    const lc = buf.byteToLineCol(a.workspace.editor.focusCursor().cursor);
    var lb: SmallBuf(u8, 8192) = .{};
    defer lb.deinit();
    const content = buf.lineContentInto(lc.line, &lb);
    const col16: u32 = @intCast(protocol.byteToUtf16Units(content[0..@min(lc.col, content.len)]));
    a.compl_request_serial = a.nextLspComplSerial();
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
    s.client.completion(a.compl_request_serial, path, @intCast(lc.line), col16) catch |err| {
        platform.trace("lsp fireCompletion failed: {}", .{err});
        // P2-18: reset in-flight serial on send failure so warmup retries are not wedged.
        a.compl_request_serial = 0;
        a.compl_path_len = 0;
    };
}

/// True when the in-flight completion still belongs to the ACTIVE file
/// (no tab switch since it fired).
fn complBelongsToActive(a: *App, buf: []u8) bool {
    if (a.compl_path_len == 0) return true; // no request context: tolerate
    if (a.workspace.active >= a.workspace.slots.items.len) return false;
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
    if (n == 0) {
        closeCompletion(a, hwnd);
        return;
    }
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
    var g_start: usize = 0;
    while (g_start < n) {
        var cur_start = all[g_start].start();
        while (cur_start > 0 and isWordChar(buf.at(cur_start - 1))) cur_start -= 1;
        var cur_end = all[g_start].end();
        var g_end = g_start + 1;
        while (g_end < n) : (g_end += 1) {
            var next_start = all[g_end].start();
            while (next_start > 0 and isWordChar(buf.at(next_start - 1))) next_start -= 1;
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
    if (a.compl_arena.len > 0) {
        a.allocator.free(a.compl_arena);
        a.compl_arena = &.{};
    }
    if (!a.compl_open) return;
    a.compl_open = false;
    a.compl_count = 0;
    a.compl_sel = 0;
    if (hwnd != null) app_mod.invalidate(a, hwnd);
}

/// Move the popup selection (wrap-around).
pub fn moveCompletionSel(a: *App, delta: isize) void {
    if (a.compl_count == 0) return;
    const n: isize = @intCast(a.compl_count);
    var sel: isize = @as(isize, @intCast(a.compl_sel)) + delta;
    if (sel < 0) sel = n - 1;
    if (sel >= n) sel = 0;
    a.compl_sel = @intCast(sel);
    if (a.window.hwnd) |h| app_mod.invalidate(a, h);
}

/// Fire a definition request for the caret symbol (F12 / palette).
pub fn requestDefinition(a: *App) void {
    if (a.workspace.active >= a.workspace.slots.items.len) return;
    const path = a.workspace.slots.items[a.workspace.active].path orelse return;
    if (a.lsp_pending_path_len > 0) flushDidChange(a);
    const s = serverForPath(a, path) orelse return;
    const buf = a.workspace.buffer;
    const lc = buf.byteToLineCol(a.workspace.editor.focusCursor().cursor);
    var lb: SmallBuf(u8, 8192) = .{};
    defer lb.deinit();
    const content = buf.lineContentInto(lc.line, &lb);
    const col16: u32 = @intCast(protocol.byteToUtf16Units(content[0..@min(lc.col, content.len)]));
    a.lsp_def_req = a.nextLspDefSerial();
    s.client.definition(a.lsp_def_req, path, @intCast(lc.line), col16) catch |err| {
        platform.trace("lsp requestDefinition failed: {}", .{err});
        a.notify.push(i18n.t(.n_op_failed));
        a.lsp_def_req = 0;
    };
}

/// Land a definition answer: open the target file and jump to line/col.
fn jumpToDefinitionResult(a: *App, path: []const u8, line: u32, col16: u32) void {
    if (path.len == 0) return;
    // P2-18: push return anchor BEFORE jumping so Alt+- / goBack returns here.
    if (a.workspace.slots.items.len > 0) {
        @import("../history.zig").pushCurrentBeforeJump(a);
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

/// Auto-complete trigger from the typing path: a word char or "." (after
/// the caret) opens/refreshes the popup; anything else closes it. The
/// server not running / non-LSP files are silent no-ops.
pub fn onTextTyped(a: *App, cp: u16) void {
    if (a.workspace.active >= a.workspace.slots.items.len) return;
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
    if (a.compl_arena.len > 0) {
        a.allocator.free(a.compl_arena);
        a.compl_arena = &.{};
    }
    a.compl_open = false;
    a.compl_count = 0;
    a.compl_sel = 0;
    a.compl_retries = 0;
    a.compl_request_serial = 0;
    a.compl_path_len = 0;
    for (a.lsp_servers.items) |*s| {
        s.client.deinit();
        a.allocator.destroy(s.client);
    }
    a.lsp_servers.clearAndFree(a.allocator);
    a.lsp_pending_buf.deinit(a.allocator);
    a.lsp_pending_path_len = 0;
    a.lsp_diag_count = 0;
}

test "lsp manager: QPC equality does not premature-flush and flushDidChange clears on missing server" {
    const alloc = std.testing.allocator;
    const Editor = @import("../editor.zig").Editor;
    var buf = try Buffer.init(alloc, "const x = 1;");
    defer buf.deinit();
    var ed = Editor.init(alloc, &buf);
    defer ed.deinit();

    var a: App = .{};
    a.allocator = alloc;
    a.qpc_freq = 10_000_000;
    defer shutdown(&a);
    defer a.deferred.deinit(alloc);
    defer a.workspace.slots.deinit(alloc);
    var p_buf = "C:\\proj\\a.ts".*;
    try a.workspace.slots.append(alloc, .{ .buffer = &buf, .editor = &ed, .path = &p_buf });
    a.workspace.active = 0;
    a.workspace.buffer = &buf;
    a.workspace.editor = &ed;

    // Simulate tick running on the same QPC tick as onChange (lsp_pending_at == qpcNow() or slightly ahead).
    onChange(&a, "C:\\proj\\a.ts", &buf);
    a.lsp_pending_at = viewport.qpcNow() + a.qpc_freq; // strictly >= qpcNow()
    tick(&a);
    try std.testing.expect(a.lsp_pending_path_len > 0);

    // Once debounce expires with no available server (hwnd == null), flushDidChange must clear pending so it does not storm.
    a.lsp_pending_at = 0;
    tick(&a);
    try std.testing.expectEqual(@as(usize, 0), a.lsp_pending_path_len);
    try std.testing.expectEqual(@as(usize, 0), a.lsp_pending_buf.items.len);
}

test "lsp manager: onTextTyped and requestCompletion flush didChange before completion, tick/shutdown leak-free" {
    const alloc = std.testing.allocator;
    const Editor = @import("../editor.zig").Editor;
    var buf = try Buffer.init(alloc, "const foo = 1;\nfo");
    defer buf.deinit();
    var ed = Editor.init(alloc, &buf);
    defer ed.deinit();
    ed.setSinglePos(buf.len);

    var sink: std.ArrayListUnmanaged(u8) = .empty;
    defer sink.deinit(alloc);

    var a: App = .{};
    a.allocator = alloc;
    a.qpc_freq = 10_000_000;
    a.layout.project_root = @constCast("C:\\proj");
    defer {
        a.layout.project_root = null;
        shutdown(&a);
        a.deferred.deinit(alloc);
        a.workspace.slots.deinit(alloc);
    }
    var p_buf = "C:\\proj\\a.ts".*;
    try a.workspace.slots.append(alloc, .{ .buffer = &buf, .editor = &ed, .path = &p_buf });
    a.workspace.active = 0;
    a.workspace.buffer = &buf;
    a.workspace.editor = &ed;

    const c = try alloc.create(client_mod.Client);
    c.* = client_mod.Client.init(alloc);
    c.test_out = &sink;
    c.state.store(.running, .release);
    try c.documentOpened("C:\\proj\\a.ts", "typescript", "const foo = 1;\n");
    sink.clearRetainingCapacity();

    var srv = Server{ .def = &builtin_defs[0], .client = c };
    const root = "C:\\proj";
    srv.root_len = root.len;
    @memcpy(srv.root[0..root.len], root);
    try a.lsp_servers.append(alloc, srv);

    // Arm debounced change with recent timestamp, then call onTextTyped('o').
    onChange(&a, "C:\\proj\\a.ts", &buf);
    a.lsp_pending_at = viewport.qpcNow() + a.qpc_freq;
    onTextTyped(&a, 'o');
    try std.testing.expectEqual(@as(usize, 0), a.lsp_pending_path_len);

    const chg_pos = std.mem.indexOf(u8, sink.items, "\"method\":\"textDocument/didChange\"") orelse return error.MissingDidChange;
    const cmp_pos = std.mem.indexOf(u8, sink.items, "\"method\":\"textDocument/completion\"") orelse return error.MissingCompletion;
    try std.testing.expect(chg_pos < cmp_pos);

    // Deliver a matching completion response and harvest via tick (allocates compl_arena, checks prefix).
    var msg_buf: [256]u8 = undefined;
    const msg = try std.fmt.bufPrint(
        &msg_buf,
        "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"items\":[{{\"label\":\"fooBar\"}},{{\"label\":\"other\"}}]}}}}",
        .{a.compl_request_serial},
    );
    c.handleMessage(msg);
    tick(&a);
    try std.testing.expect(a.compl_open);
    try std.testing.expectEqual(@as(usize, 1), a.compl_count);
    try std.testing.expectEqualStrings("fooBar", a.compl_labels[0]);
    // shutdown frees a.compl_arena and destroys c without leaking.
}

test "lsp manager: overlapping multi-cursor acceptCompletion merges cleanly and undoes in 1 step" {
    const alloc = std.testing.allocator;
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

test "P1-4: rootFor isolates retained files outside project_root and resolves markers" {
    const t = std.testing;
    const alloc = t.allocator;
    const wchar_mod = @import("../wchar.zig");

    var a: App = .{};
    a.allocator = alloc;
    a.layout.project_root = @constCast("C:\\work\\projB");
    defer a.layout.project_root = null;

    var buf: [2048]u8 = undefined;

    // Inside project_root (case/slash variants): uses project_root.
    const r_in = rootFor(&a, "c:/work/projb/src/app.ts", &buf).?;
    try t.expect(rootsEqual(r_in, "C:\\work\\projB"));

    // Outside project_root (retained dirty file from projA): must NOT attach to projB!
    const r_out = rootFor(&a, "C:\\work\\projA\\dirty.ts", &buf).?;
    try t.expect(!rootsEqual(r_out, "C:\\work\\projB"));
    try t.expect(rootsEqual(r_out, "C:\\work\\projA"));

    // Prefix-collision sibling directory (projB2 vs projB): must NOT attach to projB!
    const r_sib = rootFor(&a, "C:\\work\\projB2\\main.ts", &buf).?;
    try t.expect(!rootsEqual(r_sib, "C:\\work\\projB"));
    try t.expect(rootsEqual(r_sib, "C:\\work\\projB2"));

    // Real temp tree with marker: file in nested subdir resolves up to marker dir when outside project_root.
    var tmp_w: [1024]u16 = @splat(0);
    var tmp_n = platform.readEnv(std.unicode.utf8ToUtf16LeStringLiteral("TEMP"), &tmp_w);
    if (tmp_n == 0) tmp_n = platform.readEnv(std.unicode.utf8ToUtf16LeStringLiteral("TMP"), &tmp_w);
    if (tmp_n == 0) tmp_n = platform.getCurrentDirectory(tmp_w.len, &tmp_w);
    try t.expect(tmp_n > 0 and tmp_n < tmp_w.len);
    const tmp_u8 = try wchar_mod.utf16LeToUtf8AllocExact(alloc, tmp_w[0..tmp_n]);
    defer alloc.free(tmp_u8);
    var tmp_base = tmp_u8;
    while (tmp_base.len > 3 and (tmp_base[tmp_base.len - 1] == '\\' or tmp_base[tmp_base.len - 1] == '/')) {
        tmp_base = tmp_base[0 .. tmp_base.len - 1];
    }

    const old_root = try std.fmt.allocPrint(alloc, "{s}\\focusz_lsp_root_{d}", .{ tmp_base, platform.currentProcessId() });
    defer alloc.free(old_root);
    const old_sub = try std.fs.path.join(alloc, &.{ old_root, "nested" });
    defer alloc.free(old_sub);
    const marker_file = try std.fs.path.join(alloc, &.{ old_root, "package.json" });
    defer alloc.free(marker_file);
    const nested_file = try std.fs.path.join(alloc, &.{ old_sub, "index.ts" });
    defer alloc.free(nested_file);

    var wr: [1024:0]u16 = @splat(0);
    var ws: [1024:0]u16 = @splat(0);
    var wm: [1024:0]u16 = @splat(0);
    _ = try wchar_mod.toUtf16Z(wr[0..], old_root);
    _ = try wchar_mod.toUtf16Z(ws[0..], old_sub);
    _ = try wchar_mod.toUtf16Z(wm[0..], marker_file);
    _ = platform.createDirectory(@ptrCast(&wr));
    _ = platform.createDirectory(@ptrCast(&ws));
    defer {
        _ = platform.deleteFile(@ptrCast(&wm));
        _ = platform.removeDirectory(@ptrCast(&ws));
        _ = platform.removeDirectory(@ptrCast(&wr));
    }
    try t.expect(platform.writeSmallFile(@ptrCast(&wm), "{}\n"));

    const r_marked = rootFor(&a, nested_file, &buf).?;
    try t.expect(rootsEqual(r_marked, old_root));
}

test "P1-4: onProjectSwitch stops idle cross-root builtin servers, preserves retained-slot servers, and evictIdleServer frees capacity" {
    const t = std.testing;
    const alloc = t.allocator;
    const Editor = @import("../editor.zig").Editor;

    var buf_kept = try Buffer.init(alloc, "export const k = 1;");
    defer buf_kept.deinit();
    var ed_kept = Editor.init(alloc, &buf_kept);
    defer ed_kept.deinit();

    var a: App = .{};
    a.allocator = alloc;
    a.layout.project_root = @constCast("C:\\projB");
    defer {
        a.layout.project_root = null;
        shutdown(&a);
        a.workspace.slots.deinit(alloc);
    }

    const addMockServer = struct {
        fn add(app: *App, al: std.mem.Allocator, root: []const u8) !void {
            const c = try al.create(client_mod.Client);
            c.* = client_mod.Client.init(al);
            c.state.store(.running, .release);
            var srv = Server{ .def = &builtin_defs[0], .client = c };
            srv.root_len = @intCast(root.len);
            @memcpy(srv.root[0..root.len], root);
            try app.lsp_servers.append(al, srv);
        }
    }.add;

    // 3 servers: projA (no open slots -> must stop), projC (has open retained dirty slot -> must stay), projB (active root -> must stay).
    try addMockServer(&a, alloc, "C:\\projA");
    try addMockServer(&a, alloc, "C:\\projC");
    try addMockServer(&a, alloc, "C:\\projB");

    var p_kept = "C:\\projC\\dirty.ts".*;
    try a.workspace.slots.append(alloc, .{ .buffer = &buf_kept, .editor = &ed_kept, .path = &p_kept });

    onProjectSwitch(&a);
    try t.expectEqual(@as(usize, 2), a.lsp_servers.items.len);
    try t.expect(rootsEqual(a.lsp_servers.items[0].rootSlice(), "C:\\projC"));
    try t.expect(rootsEqual(a.lsp_servers.items[1].rootSlice(), "C:\\projB"));

    // Fill pool to max_servers (4) with idle servers and verify evictIdleServer evicts an idle one
    // while preferring a non-current-project server.
    try addMockServer(&a, alloc, "C:\\projD");
    try addMockServer(&a, alloc, "C:\\projE");
    try t.expectEqual(@as(usize, max_servers), a.lsp_servers.items.len);
    try t.expect(evictIdleServer(&a));
    try t.expectEqual(@as(usize, max_servers - 1), a.lsp_servers.items.len);
    // projC (has open slot) and projB (active project) both survive the first eviction.
    try t.expect(rootsEqual(a.lsp_servers.items[0].rootSlice(), "C:\\projC"));
    try t.expect(rootsEqual(a.lsp_servers.items[1].rootSlice(), "C:\\projB"));
}

test "P1-5: definitionFor scans lsp_cfg_defs in reverse so later entries win" {
    const t = std.testing;
    var a: App = .{};
    const ext_py = [_][]const u8{".py"};
    a.lsp_cfg_defs[0] = .{ .name = "global_py", .exts = &ext_py, .language_id = "python", .command = "global-py" };
    a.lsp_cfg_defs[1] = .{ .name = "proj_py", .exts = &ext_py, .language_id = "python", .command = "proj-py" };
    a.lsp_cfg_count = 2;

    const picked = definitionFor(&a, "C:\\proj\\app.py").?;
    try t.expectEqualStrings("proj-py", picked.command);
}

test "P2-18: fireCompletion resets compl_request_serial to 0 on send failure so retries are not wedged" {
    const t = std.testing;
    const alloc = t.allocator;
    const Editor = @import("../editor.zig").Editor;

    var buf = try Buffer.init(alloc, "const foo = 1;\nfo");
    defer buf.deinit();
    var ed = Editor.init(alloc, &buf);
    defer ed.deinit();
    ed.setSinglePos(buf.len);

    var failing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = 0 });
    const fa = failing.allocator();

    var a: App = .{};
    a.allocator = alloc;
    a.layout.project_root = @constCast("C:\\proj");
    defer {
        a.layout.project_root = null;
        shutdown(&a);
        a.workspace.slots.deinit(alloc);
    }

    var p_buf = "C:\\proj\\a.ts".*;
    try a.workspace.slots.append(alloc, .{ .buffer = &buf, .editor = &ed, .path = &p_buf });
    a.workspace.active = 0;
    a.workspace.buffer = &buf;
    a.workspace.editor = &ed;

    // Client initialized with FailingAllocator fails on the first allocation inside completion().
    const c = try alloc.create(client_mod.Client);
    c.* = client_mod.Client.init(fa);
    c.state.store(.running, .release);

    var srv = Server{ .def = &builtin_defs[0], .client = c };
    const root = "C:\\proj";
    srv.root_len = root.len;
    @memcpy(srv.root[0..root.len], root);
    try a.lsp_servers.append(alloc, srv);

    fireCompletion(&a);
    try t.expectEqual(@as(u64, 0), a.compl_request_serial);
    try t.expectEqual(@as(usize, 0), a.compl_path_len);
}
