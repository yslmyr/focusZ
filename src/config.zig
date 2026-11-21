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
            } else if (std.mem.startsWith(u8, line, "[[keymap]]")) {
                section = .keymap;
                in_keymap_context = false;
            } else if (std.mem.startsWith(u8, line, "[[build commands]]")) {
                section = .build;
            } else if (std.mem.startsWith(u8, line, "[lsp.") and line.len >= 6 and line[line.len - 1] == ']') {
                section = .lsp;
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
                };
            } else {
                section = .other;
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
                // key:value lines hit the defaults until the first [name]
                // sub-section, then the last-declared command (focus: target)
                const target: *build.BuildCommandCfg = if (cfg.build_commands.items.len > 0)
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
                    const index: usize = if (cfg.build_commands.items.len > 0)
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

/// Load + merge config files (earlier entries = lower priority): the exe-dir
/// `global.focus-config` / `focus-config`, then the project root and CWD
/// `focus-config` (focus: project config overrides global).
pub fn loadConfig(a: *App) void {
    const alloc = a.allocator;
    // READ-THEN-SWAP (rectification re-review #config:373): the previous
    // pass's tables are only released AFTER a successful parse — the old
    // free-at-top order wiped the keymap/build commands whenever a reload
    // found no config file at all (半新半旧 state). Idempotent since the
    // 0926 A7 batch: startup loads once with no project root, then AGAIN
    // after the session restore names one (and on project switches).
    var cfg = ParsedConfig{};
    defer cfg.bindings.deinit(alloc);
    defer cfg.build_commands.deinit(alloc);
    defer freeBuildCommandStrings(alloc, cfg.build_commands.items);
    defer cfg.build_key_bindings.deinit(alloc);
    // heap strings in defaults; command entries were already moved into App
    defer freeDefaultsStrings(alloc, &cfg.build_defaults);
    // LSP definition strings (review 2026-11-04 P1): the App table holds
    // its OWN copies (lsp_cfg_owned), so free the parse-side strings here —
    // the old code never released this table, leaking on every reload.
    defer {
        for (cfg.lsp_defs.items) |*ld| freeLspDefCfg(alloc, ld);
        cfg.lsp_defs.deinit(alloc);
    }

    var loaded_any = false;
    // Global candidates: exe-dir ABSOLUTE paths first — the comment always
    // said "exe-dir" but these were bare relative names that resolved
    // against the CWD, so launching from anywhere else silently found
    // nothing (architecture review 2026-09-26, A7). The CWD-relative
    // spellings stay as a fallback for repo-root launches.
    var cand = std.ArrayList([]u8).empty;
    defer {
        for (cand.items) |cp| alloc.free(cp);
        cand.deinit(alloc);
    }
    var exe_dir_buf: [1024 * 3]u8 = undefined;
    var exe_dir: ?[]const u8 = null;
    if (platform.exeDirPath(&exe_dir_buf)) |dir| {
        exe_dir = dir;
        for ([_][]const u8{ "global.focus-config", "focus-config" }) |rel| {
            if (std.fs.path.join(alloc, &.{ dir, rel })) |p| {
                cand.append(alloc, p) catch |err| {
                    platform.trace("config candidate append failed: {}", .{err});
                    alloc.free(p);
                };
            } else |err| {
                platform.trace("config exe-dir path.join failed: {}", .{err});
            }
        }
    }
    // Dedupe (rectification re-review #config:345): with the CWD == exe dir
    // (the shipped root layout) the two plain names were parsed TWICE —
    // doubling every keymap/build-command entry and shifting key_binding
    // indices.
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
    const cwd_is_exe = if (cwd_opt) |c| (exe_dir != null and std.mem.eql(u8, c, exe_dir.?)) else false;
    for (platform.config_search_dirs) |rel| {
        if (cwd_is_exe and (std.mem.eql(u8, rel, "global.focus-config") or std.mem.eql(u8, rel, "focus-config"))) continue;
        const owned = alloc.dupe(u8, rel) catch continue;
        cand.append(alloc, owned) catch alloc.free(owned);
    }
    for (cand.items) |cpath| {
        var wbuf: [1024:0]u16 = @splat(0);
        _ = wchar.toUtf16Z(wbuf[0..], cpath) catch continue;
        const content = file_io.loadFile(alloc, @ptrCast(&wbuf)) catch continue;
        defer alloc.free(content);
        parse(content, &cfg, alloc);
        loaded_any = true;
    }
    // project-level config wins
    if (a.layout.project_root) |root| {
        const path = std.fs.path.join(alloc, &.{ root, "focus-config" }) catch null;
        if (path) |p| {
            defer alloc.free(p);
            var wbuf: [1024:0]u16 = @splat(0);
            const wlen = wchar.toUtf16Z(wbuf[0..], p) catch 0;
            if (wlen > 0) {
                if (file_io.loadFile(alloc, @ptrCast(&wbuf)) catch null) |cc| {
                    defer alloc.free(cc);
                    parse(cc, &cfg, alloc);
                    loaded_any = true;
                }
            }
        }
    }
    // Value settings reset BEFORE the loaded_any gate too (fixes-recheck
    // P3): a reload that finds NO config must still drop the previous
    // project's values — "no config" means focus defaults, and keeping the
    // old project's tab_size/wrap alive here was the same 串味 as before.
    a.window.show_line_numbers = true;
    a.window.show_indent_guides = false;
    a.painter.tab_size = 4;
    a.layout.line_wrap = false;

    if (!loaded_any) return;
    applyParsedConfig(a, &cfg);
}

/// Swap a parsed configuration into `a`, stopping config-backed LSP servers
/// and releasing previous heap strings before overwriting the App tables.
pub fn applyParsedConfig(a: *App, cfg: *ParsedConfig) void {
    const alloc = a.allocator;

    // SWAP point: a pass parsed successfully — release the previous tables
    // (deeply: each build command owns 5 heap strings; the outer-array-only
    // free leaked all of them per reload, re-review #config:316).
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

    // Value settings reset to focus DEFAULTS before each successful apply:
    // without this, a value the OLD project set persisted after switching to
    // one that does not set it (跨项目串味, rectification re-review
    // #config:373). The merge already layered global < project.
    a.window.show_line_numbers = true;
    a.window.show_indent_guides = false;
    a.painter.tab_size = 4;
    a.layout.line_wrap = false;
    if (cfg.show_line_numbers) |v| a.window.show_line_numbers = v;
    if (cfg.draw_indent_guides) |v| a.window.show_indent_guides = v;
    if (cfg.line_wrap_by_default) |v| a.layout.line_wrap = v;
    if (cfg.tab_size) |v| a.painter.tab_size = v;
    if (cfg.bindings.items.len > 0) {
        a.keymap.user = cfg.bindings.toOwnedSlice(alloc) catch &.{};
    }
    // [lsp.<name>] definitions into the fixed App table (report: config-
    // driven servers). extension strings split on ';'. language_id defaults
    // to the section name. Cap 8 = App table size; extras silently dropped.
    for (cfg.lsp_defs.items) |ld| {
        if (a.lsp_cfg_count >= a.lsp_cfg_defs.len or ld.command.len == 0) continue;
        const di = a.lsp_cfg_count;
        a.lsp_cfg_owned[di] = @splat(&.{});
        a.lsp_cfg_exts[di] = @splat(&.{});

        var ok = true;
        a.lsp_cfg_owned[di][0] = alloc.dupe(u8, ld.name) catch blk: {
            ok = false;
            break :blk &.{};
        };
        if (ok) {
            a.lsp_cfg_owned[di][1] = alloc.dupe(u8, ld.command) catch blk: {
                ok = false;
                break :blk &.{};
            };
        }
        if (ok and ld.language_id.len > 0) {
            a.lsp_cfg_owned[di][3] = alloc.dupe(u8, ld.language_id) catch blk: {
                ok = false;
                break :blk &.{};
            };
        }

        var en: usize = 0;
        if (ok) {
            var it = std.mem.splitScalar(u8, ld.extensions, ';');
            while (it.next()) |raw| {
                const trimmed = std.mem.trim(u8, raw, " \t");
                if (trimmed.len == 0 or en >= a.lsp_cfg_exts[di].len) continue;
                a.lsp_cfg_exts[di][en] = alloc.dupe(u8, trimmed) catch {
                    ok = false;
                    break;
                };
                en += 1;
            }
        }

        if (!ok or en == 0) {
            for (&a.lsp_cfg_owned[di]) |*o| {
                if (o.*.len > 0) alloc.free(o.*);
                o.* = &.{};
            }
            for (&a.lsp_cfg_exts[di]) |*e| {
                if (e.*.len > 0) alloc.free(e.*);
                e.* = &.{};
            }
            continue;
        }

        const d = &a.lsp_cfg_defs[di];
        d.* = .{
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
