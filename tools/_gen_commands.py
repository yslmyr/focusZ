# WARNING: DO NOT Rerun This Script Against src/commands.zig.
#
# This was a one-shot port-time generator (reads ../focus/src/actions.jai and
# ../focus/config/default.focus-config and OVERWRITES src/commands.zig).
# src/commands.zig has since been heavily hand-edited (replace_in_buffer,
# fuzzyScore/palette ranking, tests) — rerunning the generator deletes those
# and breaks the build (verified 2026-09-23: 10 insertions / 80 deletions).
# Kept for history only; src/commands.zig is now hand-maintained.

import re

# Parse actions.jai action lists
src = open('../focus/src/actions.jai', encoding='utf-8').read()

def extract_list(name):
    m = re.search(name + r' :: #run arrays_concat\(ACTIONS_COMMON, string\.\[(.*?)\]\)', src, re.S)
    if m:
        return re.findall(r'"([a-z_0-9]+)"', m.group(1))
    m = re.search(name + r' :: string\.\[(.*?)\]', src, re.S)
    return re.findall(r'"([a-z_0-9]+)"', m.group(1))

common = extract_list('ACTIONS_COMMON')
editors = extract_list('ACTIONS_EDITORS')
filedlg = extract_list('ACTIONS_OPEN_FILE_DIALOG')
searchdlg = extract_list('ACTIONS_SEARCH_DIALOG')

# Zig identifiers: reserved words get @"" escaping
zig_keywords = {'align', 'and', 'asm', 'break', 'callconv', 'catch', 'comptime', 'continue',
                'defer', 'else', 'enum', 'errdefer', 'export', 'extern', 'fn', 'for', 'if',
                'inline', 'noalias', 'noinline', 'nosuspend', 'or', 'orelse', 'packed', 'pub',
                'resume', 'return', 'linksection', 'struct', 'suspend', 'switch', 'test',
                'threadlocal', 'try', 'union', 'unreachable', 'usingnamespace', 'var', 'volatile', 'while'}

def ident(name):
    if name in zig_keywords or name[0].isdigit():
        return '@"' + name + '"'
    return name

# Parse the default keymap from default.focus-config
cfg = open('../focus/config/default.focus-config', encoding='utf-8').read()

section = None
binding = {}  # action -> key string (first binding wins; editors overrides common later — we'll prefer editors)
sections_order = []
for raw in cfg.splitlines():
    line = raw.split('#')[0].strip()
    if not line:
        continue
    if line.startswith('['):
        section = line.strip('[]').strip()
        sections_order.append(section)
        continue
    parts = line.split()
    if len(parts) >= 2 and section in ('editors', 'common', 'open file dialog', 'search dialog'):
        key, action = parts[0], parts[1]
        # prefer more specific section (editors) over common: keep first editors binding
        if action in binding and section == 'common':
            continue  # common only fills gaps
        if action not in binding:
            binding[action] = key
        else:
            # editors wins over an earlier common binding
            binding[action] = binding[action]

KEYPRETTY = {
    'ArrowUp': 'Up', 'ArrowDown': 'Down', 'ArrowLeft': 'Left', 'ArrowRight': 'Right',
    'Enter': 'Enter', 'Escape': 'Esc', 'Backspace': 'Bksp', 'Delete': 'Del',
    'PageUp': 'PgUp', 'PageDown': 'PgDn', 'Home': 'Home', 'End': 'End',
    'Tab': 'Tab', 'Space': 'Space', 'NumpadEnter': 'NumEnter',
}

def pretty_key(k):
    parts = k.split('-')
    out = []
    for p in parts:
        out.append(KEYPRETTY.get(p, p))
    return '+'.join(out)

# Build ordered unique command list: editors list = common + editors extras
all_cmds = []
for c in common + editors:
    if c not in all_cmds:
        all_cmds.append(c)

# Zig enum entries
lines = []
lines.append('// GENERATED from focus src/actions.jai + config/default.focus-config —')
lines.append('// the full focus command set with focus\'s default bindings.')
lines.append('// Regenerate via tools; hand-edit the dispatch in main.zig, not this table.')
lines.append('const std = @import("std");')
lines.append('')
lines.append('pub const CommandId = enum {')
for c in all_cmds:
    lines.append('    ' + ident(c) + ',')
lines.append('')
for c in filedlg + searchdlg:
    if c not in all_cmds:
        lines.append('    ' + ident(c) + ',')
lines.append('};')
lines.append('')
lines.append('pub const Command = struct { id: CommandId, name: []const u8, hotkey: []const u8 };')
lines.append('')
lines.append('pub const all_commands = [_]Command{')
for c in all_cmds + [x for x in filedlg + searchdlg if x not in all_cmds]:
    hk = pretty_key(binding[c]) if c in binding else ''
    lines.append('    .{ .id = .' + ident(c) + ', .name = "' + c + '", .hotkey = "' + hk + '" },')
lines.append('};')
lines.append('')
lines.append('''/// Case-insensitive subsequence match: "sve" matches "save_file".
pub fn fuzzyMatch(pattern: []const u8, text: []const u8) bool {
    if (pattern.len == 0) return true;
    var pi: usize = 0;
    for (text) |ch| {
        const a = std.ascii.toLower(ch);
        const b = std.ascii.toLower(pattern[pi]);
        if (a == b) {
            pi += 1;
            if (pi >= pattern.len) return true;
        }
    }
    return false;
}

test "fuzzy match" {
    try std.testing.expect(fuzzyMatch("svf", "save_file"));
    try std.testing.expect(fuzzyMatch("", "anything"));
    try std.testing.expect(!fuzzyMatch("xyz", "save_file"));
}
''')

open('src/commands.zig', 'w', encoding='utf-8', newline='\n').write('\n'.join(lines))
print("commands:", len(all_cmds) + len([x for x in filedlg + searchdlg if x not in all_cmds]))
print("with default hotkeys:", len([c for c in all_cmds + filedlg + searchdlg if c in binding]))
