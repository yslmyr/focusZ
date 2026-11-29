//! Interface localization (en / zh-Hans). One table, runtime switch.
//!
//! Layering: depends on nothing above platform (system-language detection
//! goes through platform/mod.zig). The resolved language is a module global
//! so deep, App-free modules (confirm.zig) can look strings up; it is only
//! written by applySetting at startup or from the language picker.
//!
//! Table rule: every key's en/zh templates carry the SAME placeholder set
//! (same count, same order) — callers format with one argument list. Word
//!-level differences (English plurals) are separate keys composed by the
//! caller, never baked into a shared template.

const std = @import("std");
const platform = @import("platform/mod.zig");
const wchar = @import("wchar.zig");

pub const Lang = enum { en, zh };

/// The persisted choice (focused.lang next to focused.theme/session).
pub const Setting = enum { system, en, zh };

/// Resolved UI language. Default en until startup applies the preference.
pub var lang: Lang = .en;

pub const Key = enum {
    // ---- dialogs (confirm.zig) ----
    d_close_question,
    d_close_message,
    d_quit_question,
    d_quit_message,
    d_conflict_question,
    d_conflict_message,
    b_save,
    b_dont_save,
    b_cancel,
    b_overwrite,
    // ---- overlay input prompts ----
    p_find,
    p_replace,
    p_goto,
    o_confirm_close,
    // ---- palette prompts ----
    pal_open,
    pal_search,
    pal_project,
    pal_theme,
    pal_language,
    pal_ui_language,
    // ---- language picker entries ----
    lang_system,
    lang_en,
    lang_zh,
    // ---- status bar / build panel ----
    sb_pos,
    sb_pos_sel,
    sb_pos_cursors,
    sb_cursors,
    sb_cursors_sel,
    bp_running,
    bp_errors,
    // ---- notifies ----
    n_close_others,
    n_close_all,
    n_block_big,
    n_build_running,
    n_spawn_fail,
    n_build_cfg,
    n_no_cmd,
    n_undo_dropped,
    n_cursor_limit,
    n_replace_partial,
    n_replace_limit,
    n_theme,
    n_saved,
    n_saved_conv,
    n_save_failed,
    n_lsp_no_definition,
    n_build_killed,
    n_build_timeout,
    n_build_launch,
    n_build_exit,
    n_build_errors,
    n_keybind_run,
    n_lang,
    n_open_failed,
    n_op_failed,
    n_refresh_failed,
    w_error,
    w_errors,
    // ---- projects ----
    pal_delete_project,
    pal_project_active_tag,
    dlg_pick_project_dir,
    n_project_added,
    n_project_switched,
    n_project_deleted,
    n_project_closed,
    n_project_none,
    n_project_no_active,
    n_project_dirty_kept,
    n_project_dir_missing,
    pal_indexing_files,
};

const Entry = struct { en: []const u8, zh: []const u8 };

// Ordered by Key (comptime-checked below).
const table = [_]Entry{
    .{ .en = "Unsaved file. Continue?", .zh = "文件未保存。继续吗？" },
    .{ .en = "Please decide what to do with this file:", .zh = "请决定如何处理此文件：" },
    .{ .en = "Unsaved files. Continue?", .zh = "有未保存的文件。继续吗？" },
    .{ .en = "Please decide what to do with the following files:", .zh = "请决定如何处理以下文件：" },
    .{ .en = "File changed on disk. Overwrite?", .zh = "文件已在磁盘上被修改。要覆盖吗？" },
    .{ .en = "Saving replaces the external changes with this buffer.", .zh = "保存将用当前缓冲区内容覆盖磁盘上的外部修改。" },
    .{ .en = "Save", .zh = "保存" },
    .{ .en = "Don't Save", .zh = "不保存" },
    .{ .en = "Cancel", .zh = "取消" },
    .{ .en = "Overwrite", .zh = "覆盖" },

    .{ .en = "Find: ", .zh = "查找：" },
    .{ .en = "Replace: ", .zh = "替换：" },
    .{ .en = "Go to line: ", .zh = "跳转到行：" },
    .{ .en = "Unsaved changes. Close anyway? (Y/N)", .zh = "有未保存的修改。仍要关闭吗？(Y/N)" },

    .{ .en = "Open: ", .zh = "打开：" },
    .{ .en = "Search: ", .zh = "搜索：" },
    .{ .en = "Project: ", .zh = "项目：" },
    .{ .en = "Theme: ", .zh = "主题：" },
    .{ .en = "Language: ", .zh = "语言：" },
    .{ .en = "UI Language: ", .zh = "界面语言：" },

    .{ .en = "System", .zh = "跟随系统" },
    .{ .en = "English", .zh = "English" },
    .{ .en = "中文", .zh = "中文" },

    .{ .en = "Ln {d}, Col {d}", .zh = "行 {d}，列 {d}" },
    .{ .en = "Ln {d}, Col {d} ({d} selected)", .zh = "行 {d}，列 {d}（已选 {d}）" },
    .{ .en = "Ln {d}, Col {d} (+{d} cursors)", .zh = "行 {d}，列 {d}（+{d} 个光标）" },
    .{ .en = "{d} cursors", .zh = "{d} 个光标" },
    .{ .en = "{d} cursors ({d} selected)", .zh = "{d} 个光标（已选 {d}）" },
    .{ .en = "[{s}]  running…  (Ctrl+B hide)", .zh = "[{s}]  运行中…（Ctrl+B 隐藏）" },
    .{ .en = "[{s}]  errors: {d}  (F4 next / Shift-F4 prev / Ctrl+B hide)", .zh = "[{s}]  错误：{d}（F4 下一个 / Shift-F4 上一个 / Ctrl+B 隐藏）" },

    .{ .en = "close others: buffers with unsaved changes were kept open", .zh = "关闭其他：含未保存修改的缓冲区已保留" },
    .{ .en = "close all: buffers with unsaved changes were kept open", .zh = "全部关闭：含未保存修改的缓冲区已保留" },
    .{ .en = "block comment: selection too large (32000 byte limit)", .zh = "块注释：选区过大（上限 32000 字节）" },
    .{ .en = "Build already running (build_kill_running_command to stop)", .zh = "构建已在运行（可用 build_kill_running_command 停止）" },
    .{ .en = "failed to spawn build thread", .zh = "构建线程启动失败" },
    .{ .en = "build_command or run_command must be set in the config", .zh = "配置中必须设置 build_command 或 run_command" },
    .{ .en = "No command is currently running", .zh = "当前没有正在运行的命令" },
    .{ .en = "undo history dropped: the shared file changed elsewhere", .zh = "撤销历史已丢弃：共享文件在别处被修改" },
    .{ .en = "cursor limit: max 10000 cursors", .zh = "光标上限：最多支持 10000 个光标" },
    .{ .en = "replace all: partially completed", .zh = "全部替换：部分完成" },
    .{ .en = "replace all: match limit reached, later matches skipped", .zh = "全部替换：已达匹配上限，后续匹配已跳过" },
    .{ .en = "Theme: {s}", .zh = "主题：{s}" },
    .{ .en = "Saved {s}", .zh = "已保存 {s}" },
    .{ .en = "Saved {s} as UTF-8 (source: {s})", .zh = "已将 {s} 保存为 UTF-8（原编码：{s}）" },
    .{ .en = "Save failed ({s}): {s}", .zh = "保存失败（{s}）：{s}" },
    .{ .en = "No definition found", .zh = "未找到定义" },
    .{ .en = "Build killed", .zh = "构建已终止" },
    .{ .en = "Build TIMED OUT", .zh = "构建超时" },
    .{ .en = "Couldn't launch build command", .zh = "无法启动构建命令" },
    .{ .en = "{s}: exit {d}", .zh = "{s}：退出码 {d}" },
    .{ .en = "{s}: {d} {s}", .zh = "{s}：{d} {s}" },
    .{ .en = "key binding: run '{s}' (focus-config)", .zh = "快捷键：运行“{s}”（focus-config）" },
    .{ .en = "Interface language: {s}", .zh = "界面语言：{s}" },
    .{ .en = "Open failed", .zh = "打开失败" },
    .{ .en = "Operation failed (out of memory)", .zh = "操作失败（内存不足）" },
    .{ .en = "Workspace refresh failed", .zh = "工作区刷新失败" },
    .{ .en = "error", .zh = "个错误" },
    .{ .en = "errors", .zh = "个错误" },

    .{ .en = "Delete Project: ", .zh = "删除项目：" },
    .{ .en = "[active]", .zh = "[当前]" },
    .{ .en = "Select Project Folder", .zh = "选择项目文件夹" },
    .{ .en = "Added project: {s}", .zh = "已添加项目：{s}" },
    .{ .en = "Project: {s}", .zh = "已切换项目：{s}" },
    .{ .en = "Removed project: {s}", .zh = "已移除项目：{s}" },
    .{ .en = "Closed project: {s}", .zh = "已关闭项目：{s}" },
    .{ .en = "No projects registered", .zh = "暂无已添加的项目" },
    .{ .en = "No active project", .zh = "当前没有打开的项目" },
    .{ .en = "Project switched: unsaved buffers were kept open", .zh = "已切换项目：含未保存修改的缓冲区已保留" },
    .{ .en = "Project folder not found: {s}", .zh = "项目目录不存在：{s}" },
    .{ .en = "Indexing files...", .zh = "正在索引文件..." },
};

const FmtKind = enum(u8) { s, d };

const FmtSig = struct {
    items: [16]FmtKind = undefined,
    len: usize = 0,

    fn eql(a: FmtSig, b: FmtSig) bool {
        if (a.len != b.len) return false;
        for (a.items[0..a.len], b.items[0..b.len]) |x, y| {
            if (x != y) return false;
        }
        return true;
    }
};

fn parseFmtSig(s: []const u8) error{InvalidPlaceholder}!FmtSig {
    var sig: FmtSig = .{};
    var i: usize = 0;
    while (i < s.len) {
        if (s[i] == '{') {
            if (i + 2 >= s.len or s[i + 2] != '}') return error.InvalidPlaceholder;
            const kind: FmtKind = switch (s[i + 1]) {
                's' => .s,
                'd' => .d,
                else => return error.InvalidPlaceholder,
            };
            if (sig.len >= sig.items.len) return error.InvalidPlaceholder;
            sig.items[sig.len] = kind;
            sig.len += 1;
            i += 3;
        } else if (s[i] == '}') {
            return error.InvalidPlaceholder;
        } else {
            i += 1;
        }
    }
    return sig;
}

comptime {
    @setEvalBranchQuota(20_000);
    if (table.len != @typeInfo(Key).@"enum".field_names.len)
        @compileError("i18n table out of sync with Key enum");
    for (table) |e| {
        const en_sig = parseFmtSig(e.en) catch @compileError("i18n invalid placeholder in en template");
        const zh_sig = parseFmtSig(e.zh) catch @compileError("i18n invalid placeholder in zh template");
        if (!en_sig.eql(zh_sig))
            @compileError("i18n placeholder sequence mismatch between en and zh");
    }
}

/// Localized text for `key` in a specific language (comptime-callable).
pub fn tFor(l: Lang, key: Key) []const u8 {
    return switch (l) {
        .en => table[@backingInt(key)].en,
        .zh => table[@backingInt(key)].zh,
    };
}

/// Localized text for `key` in the current language.
pub fn t(key: Key) []const u8 {
    return tFor(lang, key);
}

/// Runtime-format a localized template into `buf`. std.fmt requires comptime
/// format strings; localized templates are DATA, so this implements the
/// table's whole mini-language: {s} and {d} placeholders, consumed in order
/// (the placeholder-parity test pins both languages to the same shape).
/// Never fails — truncates at the buffer edge.
pub fn bufFmt(buf: []u8, key: Key, args: anytype) []const u8 {
    return fmtT(buf, t(key), args);
}

pub fn fmtT(buf: []u8, tmpl: []const u8, args: anytype) []const u8 {
    var w: usize = 0;
    var ai: usize = 0;
    var i: usize = 0;
    while (i < tmpl.len) {
        if (tmpl[i] == '{' and i + 2 < tmpl.len and
            (tmpl[i + 1] == 's' or tmpl[i + 1] == 'd') and tmpl[i + 2] == '}')
        {
            var fit = true;
            inline for (args, 0..) |arg, k| {
                if (k == ai) fit = appendArg(buf, &w, arg);
            }
            if (!fit) break;
            ai += 1;
            i += 3;
        } else {
            const seq_len: usize = std.unicode.utf8ByteSequenceLength(tmpl[i]) catch 1;
            const step = @min(seq_len, tmpl.len - i);
            if (w + step > buf.len) break;
            @memcpy(buf[w .. w + step], tmpl[i .. i + step]);
            w += step;
            i += step;
        }
    }
    return buf[0..w];
}

fn isUtf8String(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .pointer => |p| switch (p.size) {
            .slice => p.child == u8,
            .one => switch (@typeInfo(p.child)) {
                .array => |a| a.child == u8,
                else => false,
            },
            else => false,
        },
        else => false,
    };
}

fn appendArg(buf: []u8, w: *usize, arg: anytype) bool {
    const T = @TypeOf(arg);
    const rem = buf[w.*..];
    if (comptime isUtf8String(T)) {
        const s: []const u8 = if (comptime @typeInfo(T).pointer.size == .slice) arg else arg[0..];
        if (s.len <= rem.len) {
            @memcpy(rem[0..s.len], s);
            w.* += s.len;
            return true;
        }
        const n = wchar.truncateUtf8(s, rem.len);
        @memcpy(rem[0..n], s[0..n]);
        w.* += n;
        return false;
    } else {
        const piece = switch (@typeInfo(T)) {
            .int, .comptime_int => std.fmt.bufPrint(rem, "{d}", .{arg}) catch return false,
            else => std.fmt.bufPrint(rem, "{}", .{arg}) catch return false,
        };
        w.* += piece.len;
        return true;
    }
}

/// The picker entry shown for a setting ("System" localizes; the concrete
/// languages name themselves).
pub fn settingLabel(s: Setting) []const u8 {
    return switch (s) {
        .system => t(.lang_system),
        .en => t(.lang_en),
        .zh => t(.lang_zh),
    };
}

/// Resolve a setting to a concrete language (system → Win32 UI language;
/// anything the app does not ship falls back to English).
pub fn resolve(s: Setting) Lang {
    return switch (s) {
        .en => .en,
        .zh => .zh,
        .system => detectSystem(),
    };
}

fn detectSystem() Lang {
    // LANGID's primary language: 0x04 = Chinese (any sublang). Every other
    // primary language has no translation shipped → English.
    const primary = platform.userDefaultUiLangId() & 0x3FF;
    return if (primary == 0x04) .zh else .en;
}

/// Apply a setting: set the resolved language. Callers that change it at
/// runtime trigger a repaint; confirm.zig resolves labels dynamically from
/// `i18n.lang`.
pub fn applySetting(s: Setting) Lang {
    lang = resolve(s);
    return lang;
}

/// Persisted preference file name (next to focused.theme/focused.session).
pub const pref_file = "focused.lang";

/// Parse one line of focused.lang. Unknown text → system (never crashes on
/// a hand-edited file; the picker rewrites it on the next choice anyway).
pub fn parseSetting(text: []const u8) Setting {
    const s = std.mem.trim(u8, text, " \t\r\n");
    if (std.mem.eql(u8, s, "en")) return .en;
    if (std.mem.eql(u8, s, "zh")) return .zh;
    return .system;
}

/// The bytes written back for a setting.
pub fn settingBytes(s: Setting) []const u8 {
    return switch (s) {
        .system => "system",
        .en => "en",
        .zh => "zh",
    };
}

test "table covers every key in both languages" {
    for (table) |e| {
        try std.testing.expect(e.en.len > 0);
        try std.testing.expect(e.zh.len > 0);
    }
}

test "placeholder parity between languages" {
    // Exact {s}/{d} sequence (count AND order) must match per key.
    for (0..table.len) |i| {
        const en_sig = try parseFmtSig(table[i].en);
        const zh_sig = try parseFmtSig(table[i].zh);
        try std.testing.expect(en_sig.eql(zh_sig));
    }
    // Verify signature check rejects swapped order, mismatched counts, and malformed placeholders.
    const sd = try parseFmtSig("{s}: {d}");
    const ds = try parseFmtSig("{d}: {s}");
    try std.testing.expect(!sd.eql(ds));
    const s_only = try parseFmtSig("{s}");
    try std.testing.expect(!sd.eql(s_only));
    try std.testing.expectError(error.InvalidPlaceholder, parseFmtSig("{x}"));
    try std.testing.expectError(error.InvalidPlaceholder, parseFmtSig("unclosed {s"));
    try std.testing.expectError(error.InvalidPlaceholder, parseFmtSig("stray }"));
}

test "parseSetting round trip" {
    try std.testing.expectEqual(Setting.en, parseSetting("en"));
    try std.testing.expectEqual(Setting.zh, parseSetting(" zh\r\n"));
    try std.testing.expectEqual(Setting.system, parseSetting("garbage"));
    try std.testing.expectEqualSlices(u8, "zh", settingBytes(.zh));
}

test "fmtT truncating Chinese template mid-character keeps valid UTF-8" {
    const tmpl = "中文模板测试 {d}";
    for (0..tmpl.len + 2) |cap| {
        var storage: [32]u8 = undefined;
        const res = fmtT(storage[0..cap], tmpl, .{42});
        try std.testing.expect(std.unicode.utf8ValidateSlice(res));
    }
}

test "P2-33: fmtT truncates overlong string args safely and stops without trailing template text" {
    // 1. ASCII string arg truncated into remaining capacity; trailing " OK" must NOT be appended.
    {
        var storage: [12]u8 = undefined;
        const name: []const u8 = "very_long_filename.zig";
        const res = fmtT(&storage, "Saved {s} OK", .{name});
        try std.testing.expectEqualStrings("Saved very_l", res);
    }
    // 2. Multi-byte UTF-8 string literal truncated mid-codepoint stays valid UTF-8 and stops cleanly.
    {
        var storage: [11]u8 = undefined;
        const res = fmtT(&storage, "Saved {s} OK", .{"中文文件名.zig"});
        try std.testing.expect(std.unicode.utf8ValidateSlice(res));
        try std.testing.expectEqualStrings("Saved 中", res);
    }
    // 3. Integer arg hitting NoSpaceLeft stops cleanly without appending trailing template text.
    {
        var storage: [6]u8 = undefined;
        const res = fmtT(&storage, "exit {d} done", .{@as(u32, 12345)});
        try std.testing.expectEqualStrings("exit ", res);
    }
    // 4. Exhaustive capacity sweep across multi-arg UTF-8 template always yields exact UTF-8 prefix.
    {
        const tmpl = tFor(.zh, .n_saved_conv);
        const path: []const u8 = "目录/中文文件.zig";
        const enc: []const u8 = "GBK";
        var full_buf: [128]u8 = undefined;
        const full = fmtT(&full_buf, tmpl, .{ path, enc });
        try std.testing.expect(std.unicode.utf8ValidateSlice(full));
        for (0..full.len + 2) |cap| {
            var storage: [128]u8 = undefined;
            const res = fmtT(storage[0..cap], tmpl, .{ path, enc });
            try std.testing.expect(std.unicode.utf8ValidateSlice(res));
            try std.testing.expect(res.len <= cap);
            try std.testing.expectEqualStrings(full[0..wchar.truncateUtf8(full, cap)], res);
        }
    }
}
