//! Pure LSP server/definition data types (Wave 2 DAG decoupling): depends
//! only on `std` and `lsp/client.zig` so `app.zig` can own `lsp_servers` and
//! `lsp_cfg_defs` without importing `lsp/manager.zig`.
const std = @import("std");
const client_mod = @import("client.zig");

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

pub fn cleanPathForCompare(raw: []const u8, buf: []u8) []const u8 {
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

pub fn rootsEqual(a_path: []const u8, b_path: []const u8) bool {
    var ba: [2048]u8 = undefined;
    var bb: [2048]u8 = undefined;
    const sa = cleanPathForCompare(a_path, &ba);
    const sb = cleanPathForCompare(b_path, &bb);
    if (sa.len == 0 or sb.len == 0) return false;
    return std.ascii.eqlIgnoreCase(sa, sb);
}

pub fn isPathUnderRoot(path: []const u8, root: []const u8) bool {
    var bp: [2048]u8 = undefined;
    var br: [2048]u8 = undefined;
    const sp = cleanPathForCompare(path, &bp);
    const sr = cleanPathForCompare(root, &br);
    if (sr.len == 0 or sp.len < sr.len) return false;
    if (!std.ascii.eqlIgnoreCase(sp[0..sr.len], sr)) return false;
    if (sp.len == sr.len) return true;
    return sr[sr.len - 1] == '\\' or sp[sr.len] == '\\';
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

    pub fn matches(self: *const Server, def: *const Definition, root: []const u8) bool {
        return self.def == def and rootsEqual(self.rootSlice(), root);
    }
};
