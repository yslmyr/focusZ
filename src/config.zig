// focus-config parsing (focus src/config_parser.jai model, v1 subset):
// [N] version header, [[settings]] `key: value` lines, [[keymap]] with
// `[context]` sub-sections and `Ctrl-Shift-A   action_name` binding lines.
// Everything else ([workspace], [ignore], [[build commands]], ...) is
// skipped by v1. Inline comments start with '#'.
//
// User bindings land in App.key_bindings and are consulted by focusKeymap
// BEFORE the hard-coded focus defaults — a config file fully rebinds any of
// the 205 commands. Contexts ([global]/[editors]/...) are collapsed into one
// table (our keymap is single-context).
const std = @import("std");
const Allocator = std.mem.Allocator;

const wchar = @import("wchar.zig");
const file_io = @import("file_io.zig");
const commands = @import("commands.zig");
const build = @import("build_system.zig");
const app_mod = @import("app.zig");

const App = app_mod.App;
const platform = @import("platform/mod.zig");

/// One parsed [[keymap]] line. The type lives in the event layer
/// (input/keymap.zig) so the key tables can match user bindings without the
/// event layer importing app.zig/config.zig (hard-C).
pub const KeyBinding = @import("input/keymap.zig").UserBinding;

/// One [lsp.<name>] section (report: config-driven language servers).
/// All strings heap-owned by the config's allocator.
pub const LspDefCfg = struct {
    name: []u8, // "python" — also matches the [lsp.python] header
    command: []u8, // full command line, e.g. "pyright-langserver --stdio"
    extensions: []u8, // ".py;.pyi" — ';'-separated
    language_id: []u8, // defaults to name
};

pub const ParsedConfig = struct {
    lsp_defs: std.ArrayList(LspDefCfg) = .empty,
    show_line_numbers: ?bool = null,
    draw_indent_guides: ?bool = null,
    line_wrap_by_default: ?bool = null,
    smooth_scrolling: ?bool = null,
    disable_viewport_chasing_cursor_near_the_edge: ?bool = null,
    tab_size: ?usize = null,
    bindings: std.ArrayList(KeyBinding) = .empty,

    /// [[build commands]] (focus: Build_Config.defaults + commands). Values
    /// before any `[name]` sub-section are the defaults each command inherits
    /// as a snapshot at its declaration. Non-empty string fields here are
    /// heap; `name` stays the static "Build".
    build_defaults: build.BuildCommandCfg = .{},
    build_commands: std.ArrayList(build.BuildCommandCfg) = .empty,
    build_key_bindings: std.ArrayList(build.BuildKeyBinding) = .empty,
};

fn dupeNonEmpty(alloc: std.mem.Allocator, s: []const u8) []const u8 {
    if (s.len == 0) return s;
    return alloc.dupe(u8, s) catch "";
}

/// Replace a build-command string field, freeing the previous heap value
/// (non-empty ⇒ heap, so later files/lines override without leaking).
fn assignDupe(alloc: std.mem.Allocator, slot: *[]const u8, val: []const u8) void {
    const nv = dupeNonEmpty(alloc, val);
    if (slot.*.len > 0) alloc.free(slot.*);
    slot.* = nv;
}

/// Free the heap strings of a defaults/config-owned command (never the
/// synthesized ones whose fields were moved into App).
fn freeDefaultsStrings(alloc: std.mem.Allocator, cmd: *build.BuildCommandCfg) void {
    inline for (.{ "build_command", "run_command", "build_working_dir", "run_working_dir" }) |f| {
        if (@field(cmd, f).len > 0) alloc.free(@field(cmd, f));
        @field(cmd, f) = "";
    }
}

fn actionByName(name: []const u8) ?commands.CommandId {
    for (commands.all_commands) |cmd| {
        if (std.mem.eql(u8, cmd.name, name)) return cmd.id;
    }
    return null;
}

/// Parse just the key part (`Ctrl-Shift-A`) of a binding line into a combo.
/// An UNMODIFIED key parses fine (`Y action` -> vk='Y', no modifiers) - focus
/// accepts those too, and both editors then fire the binding for every typed
/// occurrence of the key (while a dialog/overlay is open as well, because
/// declined text keys reach the global key table; the echo budget eats the
/// character). Any text field becomes untypable for that key, so config files
/// should only bind modified keys.
pub fn parseKeyCombo(key_str: []const u8) ?build.KeyCombo {
    var ctrl = false;
    var shift = false;
    var alt = false;
    var rest = key_str;
    // modifiers split from the LEFT (focus split_from_left): "Ctrl-Shift-D"
    // -> Ctrl, Shift, D. The final remainder is the key itself.
    while (std.mem.indexOfScalar(u8, rest, '-')) |dash| {
        const mod = rest[0..dash];
        if (std.ascii.eqlIgnoreCase(mod, "ctrl")) {
            ctrl = true;
        } else if (std.ascii.eqlIgnoreCase(mod, "shift")) {
            shift = true;
        } else if (std.ascii.eqlIgnoreCase(mod, "alt")) {
            alt = true;
        } else return null; // unknown modifier
        rest = rest[dash + 1 ..];
    }
    const vk = platform.keyNameToVk(rest) orelse return null;
    return .{ .vk = vk, .ctrl = ctrl, .shift = shift, .alt = alt };
}

/// Parse one keymap line `Ctrl-Shift-A action` into a binding.
fn parseBinding(line: []const u8, out: *std.ArrayList(KeyBinding), alloc: std.mem.Allocator) void {
    const trimmed = std.mem.trim(u8, line, " \t");
    if (trimmed.len == 0) return;
    // key part = up to the first run of 2+ spaces / tab
    var key_end: usize = 0;
    var i: usize = 0;
    while (i < trimmed.len) : (i += 1) {
        if (trimmed[i] == '\t' or (i + 1 < trimmed.len and trimmed[i] == ' ' and trimmed[i + 1] == ' ')) {
            key_end = i;
            break;
        }
    }
    if (key_end == 0) return;
    const key_str = trimmed[0..key_end];
    const action_str = std.mem.trim(u8, trimmed[key_end..], " \t");
    const action = actionByName(action_str) orelse return; // unknown action: ignore

    const combo = parseKeyCombo(key_str) orelse return;
    out.append(alloc, .{ .vk = combo.vk, .ctrl = combo.ctrl, .shift = combo.shift, .alt = combo.alt, .action = action }) catch |err| {
        platform.trace("config parseBinding append failed: {}", .{err});
    };
}

fn parseBool(v: []const u8) ?bool {
    if (std.ascii.eqlIgnoreCase(v, "true")) return true;
    if (std.ascii.eqlIgnoreCase(v, "false")) return false;
    return null;
}

fn freeLspDefCfg(alloc: Allocator, ld: *LspDefCfg) void {
    if (ld.name.len > 0) alloc.free(ld.name);
    if (ld.command.len > 0) alloc.free(ld.command);
    if (ld.extensions.len > 0) alloc.free(ld.extensions);
    if (ld.language_id.len > 0) alloc.free(ld.language_id);
    ld.* = .{ .name = &.{}, .command = &.{}, .extensions = &.{}, .language_id = &.{} };
}

/// Parse a whole focus-config file into cfg (later files override settings;
/// bindings accumulate — focus: first matching combination wins, so prepend
/// would be ideal; v1 appends and scans newest-first at dispatch).
pub fn parse(content: []const u8, cfg: *ParsedConfig, alloc: std.mem.Allocator) void {
    const Section = enum { other, settings, keymap, build, lsp };
    var lsp_cur: ?LspDefCfg = null;
    var section: Section = .other;
    var in_keymap_context = false;
    var in_named_build_cmd = false;

    var it = std.mem.splitScalar(u8, content, '\n');
    while (it.next()) |raw_line| {
        var line = raw_line;
        // strip full-line and trailing comments
        if (std.mem.indexOfScalar(u8, line, '#')) |hash| line = line[0..hash];
        line = std.mem.trim(u8, line, " \t\r");
        if (line.len == 0) continue;

        if (line[0] == '[') {
            if (std.mem.startsWith(u8, line, "[[settings]]")) {
                section = .settings;
                in_named_build_cmd = false;
            } else if (std.mem.startsWith(u8, line, "[[keymap]]")) {
                section = .keymap;
                in_keymap_context = false;
                in_named_build_cmd = false;
            } else if (std.mem.startsWith(u8, line, "[[build commands]]")) {
                section = .build;
                in_named_build_cmd = false;
            } else if (std.mem.startsWith(u8, line, "[lsp.") and line.len >= 6 and line[line.len - 1] == ']') {
                section = .lsp;
                in_named_build_cmd = false;
                const nm = std.mem.trim(u8, line[5 .. line.len - 1], " \t");
                if (lsp_cur) |*prev| {
                    // flush happens only when another [lsp.*] header arrives:
                    // non-lsp headers must not split the pending definition.
                    cfg.lsp_defs.append(alloc, prev.*) catch freeLspDefCfg(alloc, prev);
                    lsp_cur = null;
                }
                if (nm.len > 0) {
                    if (alloc.dupe(u8, nm)) |name_owned| {
                        lsp_cur = .{
                            .name = name_owned,
                            .command = &.{},
                            .extensions = &.{},
                            .language_id = &.{},
                        };
                    } else |err| {
                        platform.trace("config lsp section name dupe failed: {}", .{err});
                    }
                } else lsp_cur = null;
            } else if (section == .keymap and line.len >= 2 and line[0] == '[' and line[line.len - 1] == ']') {
                in_keymap_context = true; // [global], [editors], ...
            } else if (section == .build and line.len >= 2 and line[0] == '[' and line[line.len - 1] == ']') {
                // new named command: inherits the defaults as a SNAPSHOT
                // (focus parse_build_line: command.* = defaults)
                in_named_build_cmd = false;
                const nm = std.mem.trim(u8, line[1 .. line.len - 1], " \t");
                if (nm.len == 0) continue;
                const d = &cfg.build_defaults;
                const cmd_name = dupeNonEmpty(alloc, nm);
                if (cmd_name.len == 0) continue;
                var cmd: build.BuildCommandCfg = .{
                    .name = cmd_name,
                    .build_command = dupeNonEmpty(alloc, d.build_command),
                    .run_command = dupeNonEmpty(alloc, d.run_command),
                    .build_working_dir = dupeNonEmpty(alloc, d.build_working_dir),
                    .run_working_dir = dupeNonEmpty(alloc, d.run_working_dir),
                    .timeout_in_seconds = d.timeout_in_seconds,
                };
                cfg.build_commands.append(alloc, cmd) catch {
                    freeBuildCommandStrings(alloc, (&cmd)[0..1]);
                    continue;
                };
                in_named_build_cmd = true;
            } else {
                section = .other;
                in_named_build_cmd = false;
            }
            continue;
        }

        switch (section) {
            .lsp => {
                // [lsp.<name>] keys: command / extensions / language_id.
                const cur = &(lsp_cur orelse continue);
                const eq = std.mem.indexOfScalar(u8, line, '=') orelse continue;
                const key = std.mem.trim(u8, line[0..eq], " \t");
                const val = std.mem.trim(u8, line[eq + 1 ..], " \t\"");
                if (val.len == 0) continue;
                if (std.mem.eql(u8, key, "command")) {
                    const owned = alloc.dupe(u8, val) catch continue;
                    if (cur.command.len > 0) alloc.free(cur.command);
                    cur.command = owned;
                } else if (std.mem.eql(u8, key, "extensions")) {
                    const owned = alloc.dupe(u8, val) catch continue;
                    if (cur.extensions.len > 0) alloc.free(cur.extensions);
                    cur.extensions = owned;
                } else if (std.mem.eql(u8, key, "language_id")) {
                    const owned = alloc.dupe(u8, val) catch continue;
                    if (cur.language_id.len > 0) alloc.free(cur.language_id);
                    cur.language_id = owned;
                }
            },
            .settings => {
                const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
                const key = std.mem.trim(u8, line[0..colon], " \t");
                const val = std.mem.trim(u8, line[colon + 1 ..], " \t");
                if (std.mem.eql(u8, key, "show_line_numbers")) {
                    cfg.show_line_numbers = parseBool(val) orelse cfg.show_line_numbers;
                } else if (std.mem.eql(u8, key, "draw_indent_guides")) {
                    cfg.draw_indent_guides = parseBool(val) orelse cfg.draw_indent_guides;
                } else if (std.mem.eql(u8, key, "line_wrap_is_on_by_default")) {
                    cfg.line_wrap_by_default = parseBool(val) orelse cfg.line_wrap_by_default;
                } else if (std.mem.eql(u8, key, "smooth_scrolling")) {
                    cfg.smooth_scrolling = parseBool(val) orelse cfg.smooth_scrolling;
                } else if (std.mem.eql(u8, key, "disable_viewport_chasing_cursor_near_the_edge")) {
                    cfg.disable_viewport_chasing_cursor_near_the_edge = parseBool(val) orelse cfg.disable_viewport_chasing_cursor_near_the_edge;
                } else if (std.mem.eql(u8, key, "tab_size")) {
                    if (std.fmt.parseUnsigned(usize, val, 10)) |n| {
                        // 0 would divide by zero in the indent guides'
                        // (indent - 1) / tab_size on the first paint; 64 is
                        // far past any sane tab width (adversarial review r2,
                        // P1-2).
                        cfg.tab_size = @max(1, @min(64, n));
                    } else |_| {
                        // Best-effort: invalid tab_size leaves the previous/default value intact.
                    }
                }
            },
            .keymap => {
                if (in_keymap_context) parseBinding(line, &cfg.bindings, alloc);
            },
            .build => {
                const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
                const key = std.mem.trim(u8, line[0..colon], " \t");
                const val = std.mem.trim(u8, line[colon + 1 ..], " \t");
                // key:value lines hit the defaults until a [name] sub-section
                // is opened in THIS file/section (P2-13), then the last-declared
                // command (focus: target).
                const target: *build.BuildCommandCfg = if (in_named_build_cmd and cfg.build_commands.items.len > 0)
                    &cfg.build_commands.items[cfg.build_commands.items.len - 1]
                else
                    &cfg.build_defaults;
                if (std.mem.eql(u8, key, "build_command")) {
                    assignDupe(alloc, &target.build_command, val);
                } else if (std.mem.eql(u8, key, "run_command")) {
                    assignDupe(alloc, &target.run_command, val);
                } else if (std.mem.eql(u8, key, "build_working_dir")) {
                    assignDupe(alloc, &target.build_working_dir, val);
                } else if (std.mem.eql(u8, key, "run_working_dir")) {
                    assignDupe(alloc, &target.run_working_dir, val);
                } else if (std.mem.eql(u8, key, "timeout_in_seconds")) {
                    target.timeout_in_seconds = std.fmt.parseInt(i64, val, 10) catch target.timeout_in_seconds;
                } else if (std.mem.eql(u8, key, "key_binding")) {
                    // binds the command being declared (focus:
                    // add_keymap_for_build_command)
                    const combo = parseKeyCombo(val) orelse continue;
                    const index: usize = if (in_named_build_cmd and cfg.build_commands.items.len > 0)
                        cfg.build_commands.items.len - 1
                    else
                        0; // defaults-only: binds the synthesized command 0
                    cfg.build_key_bindings.append(alloc, .{ .combo = combo, .index = index }) catch |err| {
                        platform.trace("config build_key_bindings append failed: {}", .{err});
                    };
                }
            },
            .other => {},
        }
    }
    // End-of-parse flush: the last [lsp.*] definition has no following
    // header to trigger it (this flush used to sit INSIDE the while loop,
    // so every non-'[' line flushed a copy — defs=3 for one section).
    if (lsp_cur) |*prev| {
        cfg.lsp_defs.append(alloc, prev.*) catch freeLspDefCfg(alloc, prev);
    }
}

/// Free a build-command table INCLUDING its five heap strings per entry
/// (the strings are moved out of the parsed config, so whoever owns the
/// slice owns them). Mirrors editor_manager.cleanupGlobals.
fn freeBuildCommandStrings(alloc: Allocator, cmds: []build.BuildCommandCfg) void {
    for (cmds) |*cmd| {
        if (cmd.name.len > 0) alloc.free(cmd.name);
        inline for (.{ "build_command", "run_command", "build_working_dir", "run_working_dir" }) |f| {
            if (@field(cmd, f).len > 0) alloc.free(@field(cmd, f));
        }
    }
}

/// Stop any live config-backed LSP servers and release all `a.lsp_cfg_*`
/// heap strings BEFORE zeroing `a.lsp_cfg_count` or overwriting `a.lsp_cfg_defs`.
pub fn freeLspCfg(a: *App) void {
    const alloc = a.allocator;
    @import("lsp/manager.zig").stopConfigServers(a);
    for (0..a.lsp_cfg_defs.len) |i| {
        for (&a.lsp_cfg_owned[i]) |*o| {
            if (o.*.len > 0) alloc.free(o.*);
            o.* = &.{};
        }
        for (&a.lsp_cfg_exts[i]) |*e| {
            if (e.*.len > 0) alloc.free(e.*);
            e.* = &.{};
        }
    }
    a.lsp_cfg_count = 0;
}

/// Clear and free all config-owned tables and reset scalar settings to focus defaults.
fn resetConfigState(a: *App) void {
    const alloc = a.allocator;
    if (a.keymap.user.len > 0) alloc.free(@constCast(a.keymap.user));
    a.keymap.user = &.{};
    if (a.keymap.build.len > 0) alloc.free(@constCast(a.keymap.build));
    a.keymap.build = &.{};
    if (a.build_commands.len > 0) {
        freeBuildCommandStrings(alloc, a.build_commands);
        alloc.free(a.build_commands);
    }
    a.build_commands = &.{};

    // Stop config-backed servers and free old lsp_cfg strings BEFORE zeroing
    // lsp_cfg_count or overwriting a.lsp_cfg_defs.
    freeLspCfg(a);

    a.window.show_line_numbers = true;
    a.window.show_indent_guides = false;
    a.window.smooth_scrolling = true;
    a.window.disable_edge_chase = false;
    a.painter.tab_size = 4;
    a.layout.line_wrap = false;
}

fn utf16UnitUpper(u: u16) u16 {
    if (u >= 'a' and u <= 'z') return u - 32;
    if (u >= 0xE0 and u <= 0xFE and u != 0xF7) return u - 32;
    return u;
}

fn cleanConfigPath(raw: []const u8, buf: []u8) []const u8 {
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

fn configPathsEqual(a_path: []const u8, b_path: []const u8) bool {
    var ba: [2048]u8 = undefined;
    var bb: [2048]u8 = undefined;
    const sa = cleanConfigPath(a_path, &ba);
    const sb = cleanConfigPath(b_path, &bb);
    var wa: [1024:0]u16 = undefined;
    var wb: [1024:0]u16 = undefined;
    const la = wchar.toUtf16Z(wa[0..], sa) catch return std.ascii.eqlIgnoreCase(sa, sb);
    const lb = wchar.toUtf16Z(wb[0..], sb) catch return std.ascii.eqlIgnoreCase(sa, sb);
    if (la != lb) return false;
    for (wa[0..la], wb[0..lb]) |ua, ub| {
        if (utf16UnitUpper(ua) != utf16UnitUpper(ub)) return false;
    }
    return true;
}

fn appendUniqueCandidate(alloc: Allocator, cand: *std.ArrayList([]u8), path: []u8, move_to_end: bool) void {
    var i: usize = 0;
    while (i < cand.items.len) {
        if (configPathsEqual(cand.items[i], path)) {
            if (!move_to_end) {
                alloc.free(path);
                return;
            }
            alloc.free(cand.orderedRemove(i));
        } else {
            i += 1;
        }
    }
    cand.append(alloc, path) catch |err| {
        platform.trace("config candidate append failed: {}", .{err});
        alloc.free(path);
    };
}

fn loadConfigWithDirs(a: *App, exe_dir: ?[]const u8, cwd_opt: ?[]const u8) void {
    const alloc = a.allocator;
    // READ-THEN-SWAP (rectification re-review #config:373) + full cleanup on
    // !loaded_any (P1-2): switching from a configured project to an unconfigured
    // project must clear previous keymap/build_commands/lsp_cfg and stop old
    // config-backed LSP servers.
    var cfg = ParsedConfig{};
    defer cfg.bindings.deinit(alloc);
    defer cfg.build_commands.deinit(alloc);
    defer freeBuildCommandStrings(alloc, cfg.build_commands.items);
    defer cfg.build_key_bindings.deinit(alloc);
    // heap strings in defaults; command entries were already moved into App
    defer freeDefaultsStrings(alloc, &cfg.build_defaults);
    // LSP definition strings (review 2026-11-04 P1): the App table holds
    // its OWN copies (lsp_cfg_owned), so free the parse-side strings here.
    defer {
        for (cfg.lsp_defs.items) |*ld| freeLspDefCfg(alloc, ld);
        cfg.lsp_defs.deinit(alloc);
    }

    var loaded_any = false;
    var cand = std.ArrayList([]u8).empty;
    defer {
        for (cand.items) |cp| alloc.free(cp);
        cand.deinit(alloc);
    }

    // 1) exe-dir absolute candidates (lowest priority).
    if (exe_dir) |dir| {
        for ([_][]const u8{ "global.focus-config", "focus-config" }) |rel| {
            if (std.fs.path.resolveAlloc(alloc, &.{ dir, rel })) |p| {
                appendUniqueCandidate(alloc, &cand, p, false);
            } else |err| {
                platform.trace("config exe-dir path.resolve failed: {}", .{err});
            }
        }
    }
    // 2) CWD-relative fallback candidates, resolved against cwd_opt before
    // deduplicating so CWD == exe_dir or CWD == project_root (including `..`)
    // never double-parses the same file regardless of casing/slashes (P1-3).
    for (platform.config_search_dirs) |rel| {
        const resolved = if (cwd_opt) |cwd|
            std.fs.path.resolveAlloc(alloc, &.{ cwd, rel })
        else
            alloc.dupe(u8, rel);
        if (resolved) |p| {
            appendUniqueCandidate(alloc, &cand, p, false);
        } else |err| {
            platform.trace("config cwd candidate resolve failed: {}", .{err});
        }
    }
    // 3) project-level config always wins (highest priority, parsed last,
    // deduplicated against any earlier exe_dir/CWD candidate).
    if (a.layout.project_root) |root| {
        if (std.fs.path.resolveAlloc(alloc, &.{ root, "focus-config" })) |p| {
            appendUniqueCandidate(alloc, &cand, p, true);
        } else |err| {
            platform.trace("config project_root path.resolve failed: {}", .{err});
        }
    }

    for (cand.items) |cpath| {
        var wbuf: [1024:0]u16 = @splat(0);
        _ = wchar.toUtf16Z(wbuf[0..], cpath) catch continue;
        const content = file_io.loadFile(alloc, @ptrCast(&wbuf)) catch continue;
        defer alloc.free(content);
        parse(content, &cfg, alloc);
        loaded_any = true;
    }

    if (!loaded_any) {
        resetConfigState(a);
        return;
    }
    applyParsedConfig(a, &cfg);
}

/// Load + merge config files (earlier entries = lower priority): the exe-dir
/// `global.focus-config` / `focus-config`, then the CWD search paths, then
/// `project_root/focus-config` (focus: project config overrides global).
pub fn loadConfig(a: *App) void {
    var exe_dir_buf: [1024 * 3]u8 = undefined;
    const exe_dir = platform.exeDirPath(&exe_dir_buf);

    var cwd_buf: [1024 * 3]u8 = undefined;
    var cwd_opt: ?[]const u8 = null;
    {
        var wbuf: [1024]u16 = undefined;
        const n = platform.getCurrentDirectory(wbuf.len, &wbuf);
        if (n > 0 and n < wbuf.len) {
            const out = wchar.utf16LeToUtf8Bounded(&cwd_buf, wbuf[0..n]) catch 0;
            if (out > 0 and out < cwd_buf.len) cwd_opt = cwd_buf[0..out];
        }
    }
    loadConfigWithDirs(a, exe_dir, cwd_opt);
}

fn removeLspCfgSlot(a: *App, idx: usize) void {
    const alloc = a.allocator;
    if (idx >= a.lsp_cfg_count) return;
    for (&a.lsp_cfg_owned[idx]) |*o| {
        if (o.*.len > 0) alloc.free(o.*);
        o.* = &.{};
    }
    for (&a.lsp_cfg_exts[idx]) |*e| {
        if (e.*.len > 0) alloc.free(e.*);
        e.* = &.{};
    }
    var j = idx;
    while (j + 1 < a.lsp_cfg_count) : (j += 1) {
        a.lsp_cfg_owned[j] = a.lsp_cfg_owned[j + 1];
        a.lsp_cfg_exts[j] = a.lsp_cfg_exts[j + 1];
        const ext_len = a.lsp_cfg_defs[j + 1].exts.len;
        a.lsp_cfg_defs[j] = a.lsp_cfg_defs[j + 1];
        a.lsp_cfg_defs[j].exts = a.lsp_cfg_exts[j][0..ext_len];
    }
    a.lsp_cfg_count -= 1;
    a.lsp_cfg_owned[a.lsp_cfg_count] = @splat(&.{});
    a.lsp_cfg_exts[a.lsp_cfg_count] = @splat(&.{});
}

/// Swap a parsed configuration into `a`, stopping config-backed LSP servers
/// and releasing previous heap strings before overwriting the App tables.
pub fn applyParsedConfig(a: *App, cfg: *ParsedConfig) void {
    const alloc = a.allocator;

    // SWAP point: release previous tables/LSP config and reset scalar defaults.
    resetConfigState(a);

    if (cfg.show_line_numbers) |v| a.window.show_line_numbers = v;
    if (cfg.draw_indent_guides) |v| a.window.show_indent_guides = v;
    if (cfg.line_wrap_by_default) |v| a.layout.line_wrap = v;
    if (cfg.smooth_scrolling) |v| a.window.smooth_scrolling = v;
    if (cfg.disable_viewport_chasing_cursor_near_the_edge) |v| a.window.disable_edge_chase = v;
    if (cfg.tab_size) |v| a.painter.tab_size = v;
    if (cfg.bindings.items.len > 0) {
        a.keymap.user = cfg.bindings.toOwnedSlice(alloc) catch &.{};
    }
    // [lsp.<name>] definitions into the fixed App table (report: config-
    // driven servers). extension strings split on ';'. language_id defaults
    // to the section name. Later entries (project-level) override earlier
    // (global) entries with matching name or overlapping extensions (P1-5).
    for (cfg.lsp_defs.items) |ld| {
        if (ld.command.len == 0) continue;
        var owned: [4][]u8 = @splat(&.{});
        var exts: [8][]u8 = @splat(&.{});

        var ok = true;
        owned[0] = alloc.dupe(u8, ld.name) catch blk: {
            ok = false;
            break :blk &.{};
        };
        if (ok) {
            owned[1] = alloc.dupe(u8, ld.command) catch blk: {
                ok = false;
                break :blk &.{};
            };
        }
        if (ok and ld.language_id.len > 0) {
            owned[3] = alloc.dupe(u8, ld.language_id) catch blk: {
                ok = false;
                break :blk &.{};
            };
        }

        var en: usize = 0;
        if (ok) {
            var it = std.mem.splitScalar(u8, ld.extensions, ';');
            while (it.next()) |raw| {
                const trimmed = std.mem.trim(u8, raw, " \t");
                if (trimmed.len == 0 or en >= exts.len) continue;
                var dup_ext = false;
                for (exts[0..en]) |prev_e| {
                    if (std.ascii.eqlIgnoreCase(prev_e, trimmed)) {
                        dup_ext = true;
                        break;
                    }
                }
                if (dup_ext) continue;
                exts[en] = alloc.dupe(u8, trimmed) catch {
                    ok = false;
                    break;
                };
                en += 1;
            }
        }

        if (!ok or en == 0) {
            for (&owned) |*o| {
                if (o.*.len > 0) alloc.free(o.*);
            }
            for (&exts) |*e| {
                if (e.*.len > 0) alloc.free(e.*);
            }
            continue;
        }

        var k: usize = 0;
        while (k < a.lsp_cfg_count) {
            if (std.ascii.eqlIgnoreCase(a.lsp_cfg_defs[k].name, owned[0])) {
                removeLspCfgSlot(a, k);
                continue;
            }
            var cur_en = a.lsp_cfg_defs[k].exts.len;
            var ei: usize = 0;
            while (ei < cur_en) {
                var overlaps = false;
                for (exts[0..en]) |new_e| {
                    if (std.ascii.eqlIgnoreCase(a.lsp_cfg_exts[k][ei], new_e)) {
                        overlaps = true;
                        break;
                    }
                }
                if (overlaps) {
                    alloc.free(a.lsp_cfg_exts[k][ei]);
                    var shift = ei;
                    while (shift + 1 < cur_en) : (shift += 1) {
                        a.lsp_cfg_exts[k][shift] = a.lsp_cfg_exts[k][shift + 1];
                    }
                    cur_en -= 1;
                    a.lsp_cfg_exts[k][cur_en] = &.{};
                } else {
                    ei += 1;
                }
            }
            if (cur_en == 0) {
                removeLspCfgSlot(a, k);
            } else {
                a.lsp_cfg_defs[k].exts = a.lsp_cfg_exts[k][0..cur_en];
                k += 1;
            }
        }

        if (a.lsp_cfg_count >= a.lsp_cfg_defs.len) {
            removeLspCfgSlot(a, 0);
        }

        const di = a.lsp_cfg_count;
        a.lsp_cfg_owned[di] = owned;
        a.lsp_cfg_exts[di] = exts;
        a.lsp_cfg_defs[di] = .{
            .name = a.lsp_cfg_owned[di][0],
            .language_id = if (ld.language_id.len > 0) a.lsp_cfg_owned[di][3] else a.lsp_cfg_owned[di][0], // defaults to name (freed once, via [0])
            .command = a.lsp_cfg_owned[di][1],
            .exts = a.lsp_cfg_exts[di][0..en],
            .init_options_key = null,
        };
        a.lsp_cfg_count += 1;
    }

    // Build commands: named sections win; a defaults-only config synthesizes
    // command 0 from the defaults (focus: F5 runs the default build command).
    if (cfg.build_commands.items.len > 0) {
        a.build_commands = cfg.build_commands.toOwnedSlice(alloc) catch blk: {
            freeBuildCommandStrings(alloc, cfg.build_commands.items);
            break :blk &.{};
        };
    } else if (cfg.build_defaults.build_command.len > 0 or cfg.build_defaults.run_command.len > 0) {
        var synth: [1]build.BuildCommandCfg = .{cfg.build_defaults};
        // The name must be HEAP: exit cleanup and reload both free
        // cmd.name whenever len>0, and a .rodata literal here crashed the
        // exit path with an invalid free (rectification re-review #5).
        if (alloc.dupe(u8, "Build")) |nm| {
            synth[0].name = nm;
            if (alloc.dupe(build.BuildCommandCfg, &synth)) |cmds| {
                a.build_commands = cmds;
                // the strings were MOVED into the synthesized command — stop cfg's
                // cleanup from freeing them
                cfg.build_defaults.build_command = "";
                cfg.build_defaults.run_command = "";
                cfg.build_defaults.build_working_dir = "";
                cfg.build_defaults.run_working_dir = "";
            } else |_| {
                alloc.free(nm);
                a.build_commands = &.{};
            }
        } else |_| {
            a.build_commands = &.{};
        }
    }
    if (cfg.build_key_bindings.items.len > 0) {
        a.keymap.build = cfg.build_key_bindings.toOwnedSlice(alloc) catch &.{};
    }
}

test "tab_size is clamped to a range the painter can divide by" {
    // Adversarial review r2, P1-2: tab_size: 0 parsed fine and the indent
    // guides divided by it ((indent - 1) / tab_size) - a two-line config
    // crashed the first paint. 0 clamps up to 1, absurd values cap at 64.
    const alloc = std.testing.allocator;
    var cfg = ParsedConfig{};
    defer cfg.bindings.deinit(alloc);
    parse("[[settings]]\ntab_size: 0\n", &cfg, alloc);
    try std.testing.expectEqual(@as(usize, 1), cfg.tab_size.?);
    parse("[[settings]]\ntab_size: 999999\n", &cfg, alloc);
    try std.testing.expectEqual(@as(usize, 64), cfg.tab_size.?);
    parse("[[settings]]\ntab_size: not_a_number\n", &cfg, alloc);
    try std.testing.expectEqual(@as(usize, 64), cfg.tab_size.?); // parse failure keeps the previous value
}

test "parse settings and keymap bindings" {
    const alloc = std.testing.allocator;
    var cfg = ParsedConfig{};
    defer cfg.bindings.deinit(alloc);
    const sample =
        \\[0]
        \\[[settings]]
        \\show_line_numbers:    true   # comment
        \\draw_indent_guides:   true
        \\smooth_scrolling:     false
        \\disable_viewport_chasing_cursor_near_the_edge: true
        \\tab_size:             2
        \\unknown_setting:      whatever
        \\[[keymap]]
        \\[editors]
        \\Ctrl-Shift-D          duplicate_lines
        \\Alt-F4                quit
        \\Ctrl-,                duplicate_editor
        \\Ctrl-Bogus-X          undo
        \\Ctrl-Shift-Q          no_such_action
        \\
    ;
    parse(sample, &cfg, alloc);
    try std.testing.expectEqual(true, cfg.show_line_numbers.?);
    try std.testing.expectEqual(true, cfg.draw_indent_guides.?);
    try std.testing.expectEqual(false, cfg.smooth_scrolling.?);
    try std.testing.expectEqual(true, cfg.disable_viewport_chasing_cursor_near_the_edge.?);
    try std.testing.expectEqual(@as(usize, 2), cfg.tab_size.?);
    try std.testing.expectEqual(@as(usize, 3), cfg.bindings.items.len); // bogus key + unknown action dropped
    const b2 = cfg.bindings.items[2];
    try std.testing.expectEqual(commands.CommandId.duplicate_editor, b2.action);
    try std.testing.expectEqual(@as(u32, 0xBC), b2.vk); // Comma
    try std.testing.expect(b2.ctrl);
    const b0 = cfg.bindings.items[0];
    try std.testing.expectEqual(commands.CommandId.duplicate_lines, b0.action);
    try std.testing.expectEqual(@as(u32, 'D'), b0.vk);
    try std.testing.expect(b0.ctrl and b0.shift and !b0.alt);
    const b1 = cfg.bindings.items[1];
    try std.testing.expectEqual(commands.CommandId.quit, b1.action);
    try std.testing.expectEqual(platform.keyNameToVk("F4").?, b1.vk);
    try std.testing.expect(b1.alt and !b1.ctrl and !b1.shift);

    // applyParsedConfig applies smooth_scrolling & disable_edge_chase and resets to defaults on reload.
    var app_local: App = .{};
    app_local.allocator = alloc;
    defer if (app_local.keymap.user.len > 0) alloc.free(@constCast(app_local.keymap.user));
    try std.testing.expectEqual(true, app_local.window.smooth_scrolling);
    try std.testing.expectEqual(false, app_local.window.disable_edge_chase);
    applyParsedConfig(&app_local, &cfg);
    try std.testing.expectEqual(false, app_local.window.smooth_scrolling);
    try std.testing.expectEqual(true, app_local.window.disable_edge_chase);

    var empty_cfg = ParsedConfig{};
    applyParsedConfig(&app_local, &empty_cfg);
    try std.testing.expectEqual(true, app_local.window.smooth_scrolling);
    try std.testing.expectEqual(false, app_local.window.disable_edge_chase);
}

test "parse [[build commands]] with defaults inheritance and key_binding" {
    const alloc = std.testing.allocator;
    var cfg = ParsedConfig{};
    defer cfg.bindings.deinit(alloc);
    defer cfg.build_commands.deinit(alloc);
    defer cfg.build_key_bindings.deinit(alloc);
    defer freeDefaultsStrings(alloc, &cfg.build_defaults);

    const sample =
        \\[0]
        \\[[build commands]]
        \\timeout_in_seconds:  120
        \\build_working_dir:..
        \\[zig build]
        \\build_command:       zig build test
        \\key_binding:         Ctrl-F7
        \\[just run]
        \\run_command:         zig-out/bin/focusZ.exe
        \\
    ;
    parse(sample, &cfg, alloc);
    defer for (cfg.build_commands.items) |*cmd| {
        alloc.free(cmd.name);
        freeDefaultsStrings(alloc, cmd);
    };

    try std.testing.expectEqual(@as(usize, 2), cfg.build_commands.items.len);
    const c0 = cfg.build_commands.items[0];
    try std.testing.expectEqualStrings("zig build", c0.name);
    try std.testing.expectEqualStrings("zig build test", c0.build_command);
    try std.testing.expectEqualStrings("..", c0.build_working_dir); // inherited snapshot
    try std.testing.expectEqual(@as(i64, 120), c0.timeout_in_seconds);
    try std.testing.expectEqualStrings("", c0.run_command);
    const c1 = cfg.build_commands.items[1];
    try std.testing.expectEqualStrings("just run", c1.name);
    try std.testing.expectEqualStrings("zig-out/bin/focusZ.exe", c1.run_command);
    try std.testing.expectEqualStrings("..", c1.build_working_dir); // same snapshot
    try std.testing.expectEqual(@as(usize, 1), cfg.build_key_bindings.items.len);
    try std.testing.expectEqual(platform.keyNameToVk("F7").?, cfg.build_key_bindings.items[0].combo.vk);
    try std.testing.expect(cfg.build_key_bindings.items[0].combo.ctrl);
    try std.testing.expectEqual(@as(usize, 0), cfg.build_key_bindings.items[0].index);
}

test "lsp config parse handles duplicate keys, unknown keys, malformed header, and OOM without leaks" {
    const alloc = std.testing.allocator;
    const text =
        \\[lsp.unclosed
        \\command = ignored
        \\[lsp.lua]
        \\unknown = ignored_alloc
        \\command = first-cmd
        \\command = lua-language-server --stdio
        \\extensions = .lua
        \\extensions = .lua;.luau
        \\language_id = lua
        \\[lsp.empty_ext]
        \\command = some-lsp --stdio
        \\extensions =  ; ;
        \\
    ;

    {
        var cfg = ParsedConfig{};
        defer {
            for (cfg.lsp_defs.items) |*ld| freeLspDefCfg(alloc, ld);
            cfg.lsp_defs.deinit(alloc);
        }
        parse(text, &cfg, alloc);
        try std.testing.expectEqual(@as(usize, 2), cfg.lsp_defs.items.len);
        try std.testing.expectEqualStrings("lua-language-server --stdio", cfg.lsp_defs.items[0].command);
        try std.testing.expectEqualStrings(".lua;.luau", cfg.lsp_defs.items[0].extensions);
    }

    // Exercise OOM at every allocation point during parse.
    for (0..30) |fail_idx| {
        var failing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = fail_idx });
        const fa = failing.allocator();
        var cfg = ParsedConfig{};
        defer {
            for (cfg.lsp_defs.items) |*ld| freeLspDefCfg(fa, ld);
            cfg.lsp_defs.deinit(fa);
        }
        parse(text, &cfg, fa);
    }
}

test "applyParsedConfig frees old lsp_cfg strings, skips empty extensions, handles OOM, and stops config servers on reload" {
    const alloc = std.testing.allocator;
    const lsp_mgr = @import("lsp/manager.zig");
    const lsp_client = @import("lsp/client.zig");

    var a: App = .{};
    a.allocator = alloc;
    defer {
        freeLspCfg(&a);
        lsp_mgr.shutdown(&a);
        if (a.keymap.user.len > 0) alloc.free(@constCast(a.keymap.user));
        if (a.keymap.build.len > 0) alloc.free(@constCast(a.keymap.build));
        if (a.build_commands.len > 0) {
            freeBuildCommandStrings(alloc, a.build_commands);
            alloc.free(a.build_commands);
        }
    }

    const cfg1_text =
        \\[lsp.empty_ext]
        \\command = bad-lsp --stdio
        \\extensions =  ;  ;
        \\[lsp.lua]
        \\command = lua-lsp-1 --stdio
        \\extensions = .lua;.luau
        \\[lsp.zig]
        \\command = zls-1
        \\extensions = .zig
        \\
    ;
    {
        var cfg = ParsedConfig{};
        defer {
            for (cfg.lsp_defs.items) |*ld| freeLspDefCfg(alloc, ld);
            cfg.lsp_defs.deinit(alloc);
        }
        parse(cfg1_text, &cfg, alloc);
        applyParsedConfig(&a, &cfg);
    }
    try std.testing.expectEqual(@as(usize, 2), a.lsp_cfg_count);
    try std.testing.expectEqualStrings("lua", a.lsp_cfg_defs[0].name);
    try std.testing.expectEqualStrings("lua-lsp-1 --stdio", a.lsp_cfg_defs[0].command);
    try std.testing.expectEqualStrings("zig", a.lsp_cfg_defs[1].name);

    // Attach one config-backed server (&a.lsp_cfg_defs[0]) and one builtin server (&lsp_mgr.builtin_defs[0]).
    const cfg_client = try alloc.create(lsp_client.Client);
    cfg_client.* = lsp_client.Client.init(alloc);
    try a.lsp_servers.append(alloc, .{ .def = &a.lsp_cfg_defs[0], .client = cfg_client });

    const builtin_client = try alloc.create(lsp_client.Client);
    builtin_client.* = lsp_client.Client.init(alloc);
    try a.lsp_servers.append(alloc, .{ .def = &lsp_mgr.builtin_defs[0], .client = builtin_client });

    // Reload config 2: old lsp_cfg strings must be freed AND config-backed server stopped/removed,
    // while the builtin server survives with a valid pointer.
    const cfg2_text =
        \\[lsp.rust]
        \\command = rust-analyzer
        \\extensions = .rs
        \\
    ;
    {
        var cfg = ParsedConfig{};
        defer {
            for (cfg.lsp_defs.items) |*ld| freeLspDefCfg(alloc, ld);
            cfg.lsp_defs.deinit(alloc);
        }
        parse(cfg2_text, &cfg, alloc);
        applyParsedConfig(&a, &cfg);
    }
    try std.testing.expectEqual(@as(usize, 1), a.lsp_cfg_count);
    try std.testing.expectEqualStrings("rust", a.lsp_cfg_defs[0].name);
    try std.testing.expectEqual(@as(usize, 1), a.lsp_servers.items.len);
    try std.testing.expectEqual(&lsp_mgr.builtin_defs[0], a.lsp_servers.items[0].def);

    // OOM during applyParsedConfig must not leak partially duped lsp_cfg_* or build command strings.
    for (0..25) |fail_idx| {
        var failing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = fail_idx });
        const fa = failing.allocator();
        var app_oom: App = .{};
        app_oom.allocator = fa;
        defer {
            freeLspCfg(&app_oom);
            if (app_oom.keymap.user.len > 0) fa.free(@constCast(app_oom.keymap.user));
            if (app_oom.keymap.build.len > 0) fa.free(@constCast(app_oom.keymap.build));
            if (app_oom.build_commands.len > 0) {
                freeBuildCommandStrings(fa, app_oom.build_commands);
                fa.free(app_oom.build_commands);
            }
        }
        var cfg = ParsedConfig{};
        defer cfg.bindings.deinit(alloc);
        defer cfg.build_commands.deinit(alloc);
        defer freeBuildCommandStrings(alloc, cfg.build_commands.items);
        defer cfg.build_key_bindings.deinit(alloc);
        defer freeDefaultsStrings(alloc, &cfg.build_defaults);
        defer {
            for (cfg.lsp_defs.items) |*ld| freeLspDefCfg(alloc, ld);
            cfg.lsp_defs.deinit(alloc);
        }
        parse(
            \\[lsp.go]
            \\command = gopls
            \\extensions = .go;.mod
            \\language_id = go
            \\[[build commands]]
            \\build_command: zig build
            \\
        , &cfg, alloc);
        applyParsedConfig(&app_oom, &cfg);
    }
}

fn testTempRoot(alloc: Allocator, tag: []const u8) ![]u8 {
    var base_w: [1024]u16 = @splat(0);
    var n = platform.readEnv(std.unicode.utf8ToUtf16LeStringLiteral("TEMP"), &base_w);
    if (n == 0) n = platform.readEnv(std.unicode.utf8ToUtf16LeStringLiteral("TMP"), &base_w);
    if (n == 0) n = platform.getCurrentDirectory(base_w.len, &base_w);
    if (n == 0 or n >= base_w.len) return error.NoTempDir;
    const base_u8 = try wchar.utf16LeToUtf8AllocExact(alloc, base_w[0..n]);
    defer alloc.free(base_u8);
    var trimmed = base_u8;
    while (trimmed.len > 3 and (trimmed[trimmed.len - 1] == '\\' or trimmed[trimmed.len - 1] == '/')) {
        trimmed = trimmed[0 .. trimmed.len - 1];
    }
    return std.fmt.allocPrint(alloc, "{s}\\focusz_cfg_{s}_{d}", .{ trimmed, tag, platform.currentProcessId() });
}

fn testWidePath(s: []const u8, out: *[1024:0]u16) ![*:0]const u16 {
    _ = try wchar.toUtf16Z(out[0..], s);
    return @ptrCast(out);
}

test "P1-2: switching from configured project to unconfigured project clears keymap, build_commands, and lsp_cfg" {
    const t = std.testing;
    const alloc = t.allocator;
    const lsp_mgr = @import("lsp/manager.zig");
    const lsp_client = @import("lsp/client.zig");

    const base = try testTempRoot(alloc, "p1_2");
    defer alloc.free(base);
    const proj_cfg = try std.fs.path.join(alloc, &.{ base, "proj_cfg" });
    defer alloc.free(proj_cfg);
    const proj_empty = try std.fs.path.join(alloc, &.{ base, "proj_empty" });
    defer alloc.free(proj_empty);
    const run_parent = try std.fs.path.join(alloc, &.{ base, "run" });
    defer alloc.free(run_parent);
    const run_cwd = try std.fs.path.join(alloc, &.{ run_parent, "cwd" });
    defer alloc.free(run_cwd);
    const exe_empty = try std.fs.path.join(alloc, &.{ base, "exe" });
    defer alloc.free(exe_empty);
    const cfg_file = try std.fs.path.join(alloc, &.{ proj_cfg, "focus-config" });
    defer alloc.free(cfg_file);

    var wb: [1024:0]u16 = @splat(0);
    var w1: [1024:0]u16 = @splat(0);
    var w2: [1024:0]u16 = @splat(0);
    var w3: [1024:0]u16 = @splat(0);
    var w4: [1024:0]u16 = @splat(0);
    var w5: [1024:0]u16 = @splat(0);
    var wf: [1024:0]u16 = @splat(0);

    _ = platform.createDirectory(try testWidePath(base, &wb));
    _ = platform.createDirectory(try testWidePath(proj_cfg, &w1));
    _ = platform.createDirectory(try testWidePath(proj_empty, &w2));
    _ = platform.createDirectory(try testWidePath(run_parent, &w3));
    _ = platform.createDirectory(try testWidePath(run_cwd, &w4));
    _ = platform.createDirectory(try testWidePath(exe_empty, &w5));
    defer {
        _ = platform.deleteFile(@ptrCast(&wf));
        _ = platform.removeDirectory(@ptrCast(&w5));
        _ = platform.removeDirectory(@ptrCast(&w4));
        _ = platform.removeDirectory(@ptrCast(&w3));
        _ = platform.removeDirectory(@ptrCast(&w2));
        _ = platform.removeDirectory(@ptrCast(&w1));
        _ = platform.removeDirectory(@ptrCast(&wb));
    }

    const cfg_text =
        \\[0]
        \\[[settings]]
        \\tab_size: 2
        \\[[keymap]]
        \\[global]
        \\Ctrl-Shift-D          duplicate_lines
        \\[[build commands]]
        \\[demo]
        \\build_command: zig build
        \\key_binding: Ctrl-F7
        \\[lsp.custom]
        \\command = custom-lsp --stdio
        \\extensions = .cust
        \\
    ;
    try t.expect(platform.writeSmallFile(try testWidePath(cfg_file, &wf), cfg_text));

    var a: App = .{};
    a.allocator = alloc;
    defer {
        if (a.layout.project_root) |pr| alloc.free(pr);
        a.layout.project_root = null;
        resetConfigState(&a);
        lsp_mgr.shutdown(&a);
    }

    // 1. Load configured project.
    a.layout.project_root = try alloc.dupe(u8, proj_cfg);
    loadConfigWithDirs(&a, exe_empty, run_cwd);
    try t.expectEqual(@as(usize, 2), a.painter.tab_size);
    try t.expectEqual(@as(usize, 1), a.keymap.user.len);
    try t.expectEqual(@as(usize, 1), a.keymap.build.len);
    try t.expectEqual(@as(usize, 1), a.build_commands.len);
    try t.expectEqual(@as(usize, 1), a.lsp_cfg_count);

    // Attach a config-backed server pointing into a.lsp_cfg_defs[0].
    const cfg_client = try alloc.create(lsp_client.Client);
    cfg_client.* = lsp_client.Client.init(alloc);
    try a.lsp_servers.append(alloc, .{ .def = &a.lsp_cfg_defs[0], .client = cfg_client });

    // 2. Switch to an unconfigured project -> loaded_any is false, ALL tables must clear!
    alloc.free(a.layout.project_root.?);
    a.layout.project_root = try alloc.dupe(u8, proj_empty);
    loadConfigWithDirs(&a, exe_empty, run_cwd);
    try t.expectEqual(@as(usize, 4), a.painter.tab_size);
    try t.expectEqual(@as(usize, 0), a.keymap.user.len);
    try t.expectEqual(@as(usize, 0), a.keymap.build.len);
    try t.expectEqual(@as(usize, 0), a.build_commands.len);
    try t.expectEqual(@as(usize, 0), a.lsp_cfg_count);
    try t.expectEqual(@as(usize, 0), a.lsp_servers.items.len);
}

test "P1-3: CWD == project_root and exe_dir == project_root deduplicate focus-config regardless of case/slashes" {
    const t = std.testing;
    const alloc = t.allocator;

    const base = try testTempRoot(alloc, "p1_3");
    defer alloc.free(base);
    const proj = try std.fs.path.join(alloc, &.{ base, "RepoDir" });
    defer alloc.free(proj);
    const sub = try std.fs.path.join(alloc, &.{ proj, "sub" });
    defer alloc.free(sub);
    const cfg_file = try std.fs.path.join(alloc, &.{ proj, "focus-config" });
    defer alloc.free(cfg_file);

    var wb: [1024:0]u16 = @splat(0);
    var wp: [1024:0]u16 = @splat(0);
    var ws: [1024:0]u16 = @splat(0);
    var wf: [1024:0]u16 = @splat(0);

    _ = platform.createDirectory(try testWidePath(base, &wb));
    _ = platform.createDirectory(try testWidePath(proj, &wp));
    _ = platform.createDirectory(try testWidePath(sub, &ws));
    defer {
        _ = platform.deleteFile(@ptrCast(&wf));
        _ = platform.removeDirectory(@ptrCast(&ws));
        _ = platform.removeDirectory(@ptrCast(&wp));
        _ = platform.removeDirectory(@ptrCast(&wb));
    }

    const cfg_text =
        \\[0]
        \\[[keymap]]
        \\[global]
        \\Ctrl-Shift-D          duplicate_lines
        \\[[build commands]]
        \\timeout_in_seconds: 30
        \\build_working_dir: default_dir
        \\[release]
        \\build_command: zig build -Doptimize=ReleaseFast
        \\build_working_dir: release_dir
        \\key_binding: Ctrl-F8
        \\[lsp.zig]
        \\command = zls
        \\extensions = .zig
        \\
    ;
    try t.expect(platform.writeSmallFile(try testWidePath(cfg_file, &wf), cfg_text));

    // Variant spelling of proj with lowercase + forward slashes + trailing slash.
    const proj_variant = try alloc.alloc(u8, proj.len + 1);
    defer alloc.free(proj_variant);
    for (proj, 0..) |ch, i| {
        proj_variant[i] = if (ch == '\\') '/' else std.ascii.toLower(ch);
    }
    proj_variant[proj.len] = '/';

    var a: App = .{};
    a.allocator = alloc;
    defer {
        if (a.layout.project_root) |pr| alloc.free(pr);
        a.layout.project_root = null;
        resetConfigState(&a);
    }
    a.layout.project_root = try alloc.dupe(u8, proj);

    // exe_dir == CWD == project_root (different casing/slashes): must parse ONCE!
    loadConfigWithDirs(&a, proj_variant, proj_variant);
    try t.expectEqual(@as(usize, 1), a.keymap.user.len);
    try t.expectEqual(@as(usize, 1), a.keymap.build.len);
    try t.expectEqual(@as(usize, 1), a.build_commands.len);
    try t.expectEqualStrings("release_dir", a.build_commands[0].build_working_dir);
    try t.expectEqual(@as(usize, 1), a.lsp_cfg_count);

    // CWD is a child dir whose `..\focus-config` resolves to project_root/focus-config: still parsed ONCE!
    loadConfigWithDirs(&a, null, sub);
    try t.expectEqual(@as(usize, 1), a.keymap.user.len);
    try t.expectEqual(@as(usize, 1), a.build_commands.len);
    try t.expectEqualStrings("release_dir", a.build_commands[0].build_working_dir);
}

test "P2-13: cross-file [[build commands]] defaults do not mutate prior file's named command" {
    const t = std.testing;
    const alloc = t.allocator;
    var cfg = ParsedConfig{};
    defer cfg.bindings.deinit(alloc);
    defer cfg.build_commands.deinit(alloc);
    defer freeBuildCommandStrings(alloc, cfg.build_commands.items);
    defer cfg.build_key_bindings.deinit(alloc);
    defer freeDefaultsStrings(alloc, &cfg.build_defaults);

    const global_cfg =
        \\[[build commands]]
        \\timeout_in_seconds: 60
        \\build_working_dir: global_dir
        \\[global_cmd]
        \\build_command: echo global
        \\
    ;
    const project_cfg =
        \\[[build commands]]
        \\timeout_in_seconds: 999
        \\build_working_dir: proj_default_dir
        \\[proj_cmd]
        \\build_command: echo proj
        \\
    ;
    parse(global_cfg, &cfg, alloc);
    parse(project_cfg, &cfg, alloc);

    try t.expectEqual(@as(usize, 2), cfg.build_commands.items.len);
    // File 1's named command must remain untouched by file 2's defaults header!
    try t.expectEqualStrings("global_cmd", cfg.build_commands.items[0].name);
    try t.expectEqualStrings("global_dir", cfg.build_commands.items[0].build_working_dir);
    try t.expectEqual(@as(i64, 60), cfg.build_commands.items[0].timeout_in_seconds);
    // File 2's named command inherits file 2's defaults!
    try t.expectEqualStrings("proj_cmd", cfg.build_commands.items[1].name);
    try t.expectEqualStrings("proj_default_dir", cfg.build_commands.items[1].build_working_dir);
    try t.expectEqual(@as(i64, 999), cfg.build_commands.items[1].timeout_in_seconds);
}

test "P1-5: project-level [lsp.*] overrides global [lsp.*] by name and by overlapping extension" {
    const t = std.testing;
    const alloc = t.allocator;
    const lsp_mgr = @import("lsp/manager.zig");

    var a: App = .{};
    a.allocator = alloc;
    defer resetConfigState(&a);

    var cfg = ParsedConfig{};
    defer {
        for (cfg.lsp_defs.items) |*ld| freeLspDefCfg(alloc, ld);
        cfg.lsp_defs.deinit(alloc);
    }

    const global_cfg =
        \\[lsp.python]
        \\command = global-pyright --stdio
        \\extensions = .py;.pyi
        \\[lsp.lua_global]
        \\command = global-lua-lsp --stdio
        \\extensions = .lua;.luau
        \\[lsp.rust_old]
        \\command = old-rls
        \\extensions = .rs
        \\
    ;
    const project_cfg =
        \\[lsp.python]
        \\command = project-basedpyright --stdio
        \\extensions = .py;.pyi
        \\[lsp.lua_proj]
        \\command = project-lua-lsp --stdio
        \\extensions = .lua
        \\[lsp.rust_new]
        \\command = rust-analyzer
        \\extensions = .rs
        \\
    ;
    parse(global_cfg, &cfg, alloc);
    parse(project_cfg, &cfg, alloc);
    applyParsedConfig(&a, &cfg);

    // python replaced in-place (1 slot), lua_global keeps .luau + lua_proj takes .lua (2 slots),
    // rust_old lost its only ext .rs so was evicted and replaced by rust_new (1 slot) -> 4 total!
    try t.expectEqual(@as(usize, 4), a.lsp_cfg_count);

    const py = lsp_mgr.definitionFor(&a, "C:\\proj\\main.py").?;
    try t.expectEqualStrings("project-basedpyright --stdio", py.command);

    const lua = lsp_mgr.definitionFor(&a, "C:\\proj\\init.lua").?;
    try t.expectEqualStrings("project-lua-lsp --stdio", lua.command);

    const luau = lsp_mgr.definitionFor(&a, "C:\\proj\\mod.luau").?;
    try t.expectEqualStrings("global-lua-lsp --stdio", luau.command);

    const rs = lsp_mgr.definitionFor(&a, "C:\\proj\\lib.rs").?;
    try t.expectEqualStrings("rust-analyzer", rs.command);
}
