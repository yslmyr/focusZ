// command-bar overlay widgets (go-to-line / find / confirm).
const std = @import("std");

const render = @import("render.zig");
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
const OverlayKind = app_mod.OverlayKind;
const w = @import("c.zig").w;
const platform = @import("platform/mod.zig");

const viewport = @import("viewport.zig");
const PaneRect = viewport.PaneRect;

const afterEdit = @import("editor_manager.zig").afterEdit;
const clampScroll = @import("viewport.zig").clampScroll;
const ensureCursorVisible = @import("viewport.zig").ensureCursorVisible;
const executeCommand = @import("actions.zig").executeCommand;
const input = @import("input/input.zig");
const invalidate = @import("paint.zig").invalidate;
const lineContentBig = @import("paint.zig").lineContentBig;
const openFile = @import("editor_manager.zig").openFile;
const visibleRows = @import("viewport.zig").visibleRows;

// ---- overlay widget events (P4) ----------------

/// The overlay's client-space box, mirroring paint.paintOverlay exactly (bars
/// stacked bottom-up above the status bar; the command/file list sits on top).
/// The hit test and the drawing must agree, so both use these numbers.
pub const Rect = struct { x: f32, y: f32, w: f32, h: f32 };

fn barHeight(a: *App) f32 {
    return viewport.lineHeight(a) + 4.0 * viewport.padTop(a);
}

/// Rows currently in the list (commands: capped at 16 like paintOverlay, files
/// at 128); the other kinds have no list.
fn listCount(a: *App) usize {
    return switch (a.overlay.kind) {
        .commands => blk: {
            var list: [16]commands.Command = undefined;
            break :blk filteredCommands(a, &list);
        },
        .files => blk: {
            var list: [128][]const u8 = undefined;
            break :blk filteredFiles(a, &list);
        },
        else => 0,
    };
}

pub fn box(a: *App) Rect {
    const cw: f32 = @floatFromInt(a.window.client_w);
    const ch: f32 = @floatFromInt(a.window.client_h);
    const bar = barHeight(a);
    const base_y = ch - viewport.statusBarHeight(a);
    var top = base_y - (if (a.overlay.kind == .replace) bar * 2.0 else bar);
    top -= @as(f32, @floatFromInt(listCount(a))) * viewport.lineHeight(a);
    return .{ .x = 0, .y = top, .w = cw, .h = base_y - top };
}

pub fn contains(a: *App, x: i32, y: i32) bool {
    if (a.overlay.kind == .none) return false;
    const r = box(a);
    const fx: f32 = @floatFromInt(x);
    const fy: f32 = @floatFromInt(y);
    return fx >= r.x and fx < r.x + r.w and fy >= r.y and fy < r.y + r.h;
}

/// List row under a client point (commands / files), or null outside the list.
pub fn rowAt(a: *App, x: i32, y: i32) ?usize {
    const n = listCount(a);
    if (n == 0) return null;
    const r = box(a);
    const lh = viewport.lineHeight(a);
    if (lh <= 0) return null;
    const fx: f32 = @floatFromInt(x);
    const fy: f32 = @floatFromInt(y);
    if (fx < r.x or fx >= r.x + r.w) return null;
    const list_h = @as(f32, @floatFromInt(n)) * lh;
    if (fy < r.y or fy >= r.y + list_h) return null;
    const row: usize = @intFromFloat((fy - r.y) / lh);
    return if (row < n) row else null;
}

/// One event while an overlay is open. The overlay owns the keyboard (focus:
/// the active widget sees the event first) and the pointer inside its box;
/// anything else falls through to the editors.
pub fn handleEvent(a: *App, ev: input.Event) bool {
    return switch (ev.kind) {
        .keyboard => if (ev.pressed) handleKey(a, ev) else true,
        .text_input => handleText(a, @intCast(ev.utf32)),
        .mouse_button => blk: {
            if (ev.button != .mouse_left) break :blk true;
            break :blk if (ev.pressed) mousePress(a, ev) else mouseRelease(a, ev);
        },
        .mouse_dblclick => true, // double clicks never reach the editor below
        else => false,
    };
}

/// WM_KEYDOWN while an overlay is open (focus's overlay branch).
pub fn handleKey(a: *App, ev: input.Event) bool {
    const hwnd = a.window.hwnd;
    const vk = ev.vk;
    var cmd_count: usize = 0;
    var cmd_list: [16]commands.Command = undefined;
    if (a.overlay.kind == .commands) cmd_count = filteredCommands(a, &cmd_list);
    var file_count: usize = 0;
    var file_list: [128][]const u8 = undefined;
    if (a.overlay.kind == .files) file_count = filteredFiles(a, &file_list);
    const list_count = @max(cmd_count, file_count);
    switch (vk) {
        w.VK_ESCAPE => closeOverlay(a),
        w.VK_RETURN => overlayCommit(a, hwnd),
        w.VK_BACK => overlayBackspace(a),
        w.VK_TAB => {
            if (a.overlay.kind == .replace) a.overlay.field ^= 1;
        },
        w.VK_PRIOR, w.VK_NEXT => {},
        w.VK_UP => {
            if (a.overlay.select > 0) a.overlay.select -= 1;
        },
        w.VK_DOWN => {
            if (a.overlay.select + 1 < list_count) a.overlay.select += 1;
        },
        'A' => {
            // Alt+A in the replace overlay = replace all
            if (a.overlay.kind == .replace and ev.mods.alt) {
                commitFindText(a);
                replaceAll(a);
                closeOverlay(a);
                afterEdit(a, hwnd);
            }
        },
        'V' => {
            // Paste into the active overlay input field.
            if (ev.mods.ctrl) overlayPaste(a);
        },
        else => {},
    }
    invalidate(a, hwnd);
    // focus's dialogs type through the TEXT_INPUT event: go_to_line_dialog
    // returns the inner Text_Input's verdict - false for plain keys - and the
    // character arrives as WM_CHAR (go_to_line_dialog.jai:16). Claiming such a
    // key here instead arms the echo budget in noteKeyboardOutcome, and
    // Input.next() drops that WM_CHAR within its 50 ms TTL: the 2026-09-11
    // report "Ctrl+F accepts IME commits but no direct English" (the IME only
    // worked because its commit lands after the TTL).
    if (wantsTextInput(ev)) return false;
    return true;
}

/// Whether this keydown's WM_CHAR is text the field should receive. focus's
/// dialogs decline plain keys AND AltGr combos (the inner Text_Input returns
/// false for everything it doesn't handle), and the dispatcher's alt rule
/// (noteKeyboardOutcome: budget cleared while alt is held) lets the character
/// through. KeyCode.isPrintable covers A-Z / 0-9 / space / punctuation; OEM
/// and numpad keys get named KeyCode values (not printable) but their WM_CHAR
/// is the typed character, so they are matched by vk.
fn wantsTextInput(ev: input.Event) bool {
    // AltGr arrives as Ctrl+Alt (Windows synthesizes both); its WM_CHAR is a
    // real character (@ [ \ on EU layouts). Plain Alt stays consumed: Alt+A
    // is replace-all and Alt+<key> accelerators must not type.
    if (ev.mods.ctrl and ev.mods.alt) return true;
    if (ev.mods.ctrl or ev.mods.alt) return false;
    if (ev.key.isPrintable()) return true;
    const vk = ev.vk;
    return (vk >= 0x60 and vk <= 0x69) or // VK_NUMPAD0..9 (NumLock on)
        (vk >= 0xBA and vk <= 0xC0) or // VK_OEM_1..VK_OEM_8 (;=,-./` etc.)
        (vk >= 0xDB and vk <= 0xDF) or // VK_OEM_4..VK_OEM_8 ([ \ ] ')
        vk == 0xE2; // VK_OEM_102 (<>| on non-US layouts)
}

/// WM_CHAR while an overlay is open: the replace overlay's second field edits
/// the replacement text, every other kind edits the pattern.
pub fn handleText(a: *App, cp: u16) bool {
    const hwnd = a.window.hwnd;
    const into_replace = a.overlay.kind == .replace and a.overlay.field == 1;
    if (cp >= 0x20 and cp != 0x7F) {
        var buf: [4]u8 = undefined;
        if (a.window.surrogate_combiner.feed(cp, &buf)) |s| {
            // Opt-in diagnostics (FOCUSZ_TRACE): a character reached the
            // overlay's field through the WM_CHAR path. The controlled driver
            // asserts on this line for direct (non-IME, non-paste) typing.
            render.trace("overlay text cp=0x{X} bytes={d} kind={s}", .{ cp, s.len, @tagName(a.overlay.kind) });
            if (into_replace and a.overlay.replace_len + s.len < a.overlay.replace_text.len) {
                @memcpy(a.overlay.replace_text[a.overlay.replace_len..][0..s.len], s);
                a.overlay.replace_len += s.len;
            } else if (!into_replace and a.overlay.len + s.len < a.overlay.text.len) {
                @memcpy(a.overlay.text[a.overlay.len..][0..s.len], s);
                a.overlay.len += s.len;
                a.overlay.select = 0;
            }
            invalidate(a, hwnd);
        }
    }
    return true;
}

/// Press: select the row under the pointer (commands / files); a press OUTSIDE
/// the box closes the overlay (focus dialogs dismiss on an outside click).
fn mousePress(a: *App, ev: input.Event) bool {
    const hwnd = a.window.hwnd;
    if (!contains(a, ev.x, ev.y)) {
        closeOverlay(a);
        invalidate(a, hwnd);
        return true;
    }
    if (rowAt(a, ev.x, ev.y)) |row| {
        a.overlay.mouse_press = row;
        if (a.overlay.select != row) {
            a.overlay.select = row;
            invalidate(a, hwnd);
        }
    }
    return true;
}

/// Release over the SAME row commits it (focus dialog semantics: press selects,
/// release over the same row activates).
fn mouseRelease(a: *App, ev: input.Event) bool {
    const hwnd = a.window.hwnd;
    const pressed = a.overlay.mouse_press orelse return true;
    a.overlay.mouse_press = null;
    if (rowAt(a, ev.x, ev.y)) |row| {
        if (row == pressed) {
            a.overlay.select = row;
            overlayCommit(a, hwnd);
            return true;
        }
    }
    if (a.overlay.kind != .none) invalidate(a, hwnd);
    return true;
}
pub fn openOverlay(a: *App, kind: OverlayKind) void {
    a.overlay.kind = kind;
    a.overlay.len = 0;
    a.overlay.select = 0;
    a.overlay.field = 0;
    a.overlay.replace_len = 0;
    a.overlay.mouse_press = null;
    a.window.last_input_tick = platform.nowTicks();
    // Opening an overlay is a visible change, and nothing else repaints an
    // idle window (no caret timer; the disk poll only paints on a state
    // flip). Without this the quit confirm armed by the X button never
    // reached the screen and the app looked unquittable - "无法退出程序，
    // 确认消息弹出很慢" (2026-09-22). Same for the find bar before its
    // first typed character.
    invalidate(a, a.window.hwnd);
}

pub fn closeOverlay(a: *App) void {
    a.overlay.kind = .none;
    a.overlay.len = 0;
    a.overlay.mouse_press = null;
}

/// Collect commands matching the current overlay text into out; returns count.
pub fn filteredCommands(a: *App, out: []commands.Command) usize {
    const pattern = a.overlay.text[0..a.overlay.len];
    var n: usize = 0;
    for (commands.all_commands) |cmd| {
        if (n >= out.len) break;
        if (commands.fuzzyMatch(pattern, cmd.name)) {
            out[n] = cmd;
            n += 1;
        }
    }
    return n;
}

/// Files matching the overlay pattern; returns count. Display strips the root.
pub fn filteredFiles(a: *App, out: [][]const u8) usize {
    const pattern = a.overlay.text[0..a.overlay.len];
    var n: usize = 0;
    for (a.search.file_list) |f| {
        if (n >= out.len) break;
        if (commands.fuzzyMatch(pattern, f)) {
            out[n] = f;
            n += 1;
        }
    }
    return n;
}

pub fn overlayBackspace(a: *App) void {
    if (a.overlay.kind == .replace and a.overlay.field == 1) {
        if (a.overlay.replace_len == 0) return;
        var p = a.overlay.replace_len - 1;
        while (p > 0 and (a.overlay.replace_text[p] & 0xC0) == 0x80) p -= 1;
        a.overlay.replace_len = p;
        return;
    }
    if (a.overlay.len == 0) return;
    // step back one UTF-8 char
    var p = a.overlay.len - 1;
    while (p > 0 and (a.overlay.text[p] & 0xC0) == 0x80) p -= 1;
    a.overlay.len = p;
    a.overlay.select = 0;
}

/// Paste the clipboard into the active overlay input field (find/replace/
/// go-to-line; the Y/N confirm prompt has no field, so it ignores paste).
/// These are single-line fields: CR/LF become spaces so a multi-line copy
/// doesn't wedge the pattern with bytes the input path never produces.
pub fn overlayPaste(a: *App) void {
    switch (a.overlay.kind) {
        .none, .confirm => return,
        else => {},
    }
    const text = @import("editor_manager.zig").clipboardReadText(null, a.allocator) orelse return;
    defer a.allocator.free(text);
    const into_replace = a.overlay.kind == .replace and a.overlay.field == 1;
    const buf = if (into_replace) &a.overlay.replace_text else &a.overlay.text;
    const len = if (into_replace) &a.overlay.replace_len else &a.overlay.len;
    for (text) |ch| {
        if (ch == '\r') continue; // CRLF collapses into the LF's space
        const c: u8 = if (ch == '\n') ' ' else ch;
        const need = std.unicode.utf8ByteSequenceLength(c) catch 1; // whole code point or skip
        if (len.* + need >= buf.len) break;
        buf[len.*] = c;
        len.* += 1;
    }
    a.overlay.select = 0;
}

/// Find the next occurrence of app.overlay.find_text after the cursor; wraps around.
pub fn findNextMatch(a: *App) void {
    if (a.overlay.find_len == 0) return;
    const needle = a.overlay.find_text[0..a.overlay.find_len];
    var line_buf: [8192]u8 = undefined;

    // Search after the current selection (so F3 advances past the hit).
    const search_origin = @max(a.workspace.editor.cursor, a.workspace.editor.anchor);
    const start_line = a.workspace.buffer.byteToLineCol(search_origin).line;
    var pass: usize = 0;
    while (pass < 2) : (pass += 1) {
        var line_i = if (pass == 0) start_line else 0;
        const end_line = if (pass == 0) a.workspace.buffer.lineCount() else start_line;
        while (line_i < end_line) : (line_i += 1) {
            var content_heap: ?[]u8 = null;
            defer if (content_heap) |h| a.allocator.free(h);
            const content = lineContentBig(a, line_i, &line_buf, &content_heap);
            const from = if (pass == 0 and line_i == start_line)
                a.workspace.buffer.byteToLineCol(search_origin).col
            else
                0;
            if (from > content.len) continue;
            if (std.mem.indexOf(u8, content[from..], needle)) |idx| {
                const line_start = a.workspace.buffer.lineColToByte(line_i, 0);
                a.workspace.editor.clearExtraCursors();
                a.workspace.editor.cursor = line_start + from + idx;
                a.workspace.editor.anchor = a.workspace.editor.cursor + needle.len;
                ensureCursorVisible(
                    a,
                );
                clampScroll(
                    a,
                );
                return;
            }
        }
    }
}

pub fn overlayCommit(a: *App, hwnd: w.HWND) void {
    switch (a.overlay.kind) {
        .commands => {
            var list: [16]commands.Command = undefined;
            const n = filteredCommands(a, &list);
            if (n == 0) {
                closeOverlay(
                    a,
                );
                invalidate(a, hwnd);
                return;
            }
            const idx = @min(a.overlay.select, n - 1);
            const cmd = list[idx];
            closeOverlay(
                a,
            );
            executeCommand(a, cmd);
        },
        .confirm => {
            // Enter defaults to the SAFE choice (the dialog's focused button):
            // cancel the close and take the confirm down.
            a.confirm.close(.cancel);
            a.overlay.kind = .none;
            invalidate(a, hwnd);
        },
        .files => {
            var list: [128][]const u8 = undefined;
            const n = filteredFiles(a, &list);
            closeOverlay(
                a,
            );
            if (n > 0) {
                const idx = @min(a.overlay.select, n - 1);
                openFile(a, list[idx]) catch {};
                afterEdit(a, hwnd);
            }
            invalidate(a, hwnd);
        },
        .find => {
            const text = a.overlay.text[0..a.overlay.len];
            closeOverlay(
                a,
            );
            if (text.len > 0) {
                @memcpy(a.overlay.find_text[0..text.len], text);
                a.overlay.find_len = text.len;
                findNextMatch(
                    a,
                );
            }
            invalidate(a, hwnd);
        },
        .replace => {
            // Enter: replace the current match (if selected), then jump to
            // the next one. The overlay stays open for repeated replaces;
            // Esc closes it.
            commitFindText(a);
            replaceNext(a);
            invalidate(a, hwnd);
        },
        .go_to_line => {
            const text = a.overlay.text[0..a.overlay.len];
            closeOverlay(
                a,
            );
            const line_no = std.fmt.parseUnsigned(usize, text, 10) catch 0;
            if (line_no > 0) {
                const line = @min(line_no - 1, a.workspace.buffer.lineCount() - 1);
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
                invalidate(a, hwnd);
            }
        },
        .none => {},
    }
}

/// Copy the overlay's find field into the committed find text (drives both
/// the match highlight and F3).
pub fn commitFindText(a: *App) void {
    const text = a.overlay.text[0..a.overlay.len];
    if (text.len > 0 and text.len <= a.overlay.find_text.len) {
        @memcpy(a.overlay.find_text[0..text.len], text);
        a.overlay.find_len = text.len;
    }
}

/// Replace the currently selected match (if it equals the needle) and jump
/// to the next occurrence.
pub fn replaceNext(a: *App) void {
    if (a.overlay.find_len == 0) return;
    const needle = a.overlay.find_text[0..a.overlay.find_len];
    const repl = a.overlay.replace_text[0..a.overlay.replace_len];
    const cur = a.workspace.editor.cursor;
    const anch = a.workspace.editor.anchor;
    const sel_start = @min(cur, anch);
    const sel_len = cur ^ anch ^ sel_start; // |cur - anch|
    if (sel_len == needle.len) {
        const buf = a.workspace.buffer;
        var probe: [256]u8 = undefined;
        const n = @min(sel_len, probe.len);
        _ = buf.copyRange(sel_start, sel_start + n, &probe);
        if (std.mem.eql(u8, probe[0..n], needle)) {
            a.workspace.editor.cursor = sel_start;
            a.workspace.editor.anchor = sel_start + sel_len;
            a.workspace.editor.beginUndoGroup();
            a.workspace.editor.insertText(repl) catch {};
            a.workspace.editor.endUndoGroup();
        }
    }
    findNextMatch(
        a,
    );
}

/// Replace every occurrence in the buffer. Matches are collected first and
/// applied bottom-up so earlier offsets stay valid; each replacement is its
/// own undo step (undo steps through them one by one).
pub fn replaceAll(a: *App) void {
    if (a.overlay.find_len == 0) return;
    const needle = a.overlay.find_text[0..a.overlay.find_len];
    const buf = a.workspace.buffer;

    var starts: [1024]usize = undefined;
    var count: usize = 0;
    var line_buf: [8192]u8 = undefined;
    var line_i: usize = 0;
    outer: while (line_i < buf.lineCount()) : (line_i += 1) {
        var content_heap: ?[]u8 = null;
        defer if (content_heap) |h| a.allocator.free(h);
        const content = lineContentBig(a, line_i, &line_buf, &content_heap);
        var from: usize = 0;
        while (std.mem.indexOf(u8, content[from..], needle)) |idx| {
            if (count >= starts.len) break :outer;
            const abs = buf.lineColToByte(line_i, 0) + from + idx;
            starts[count] = abs;
            count += 1;
            from += idx + needle.len;
        }
    }

    // bottom-up: replacing later matches first keeps earlier offsets valid.
    // One undo group for the whole batch: a single Ctrl+Z reverts the
    // replace-all (focus groups multi-edits the same way).
    a.workspace.editor.beginUndoGroup();
    var i = count;
    while (i > 0) {
        i -= 1;
        a.workspace.editor.cursor = starts[i];
        a.workspace.editor.anchor = starts[i] + needle.len;
        a.workspace.editor.insertText(a.overlay.replace_text[0..a.overlay.replace_len]) catch break;
    }
    a.workspace.editor.endUndoGroup();
    if (count > 0) {
        a.workspace.editor.cursor = 0;
        a.workspace.editor.anchor = 0;
    }
}
