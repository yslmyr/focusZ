// command-bar overlay widgets (go-to-line / find / confirm).
const std = @import("std");

const field = @import("field.zig");
const render = @import("render.zig");
const commands = @import("commands.zig");
const file_io = @import("file_io.zig");
const app_mod = @import("app.zig");

const App = app_mod.App;
const OverlayKind = app_mod.OverlayKind;
const w = @import("c.zig").w;
const highlight = @import("highlight.zig");
const platform = @import("platform/mod.zig");
const i18n = @import("i18n.zig");
const SmallBuf = @import("small_buf.zig").SmallBuf;

const viewport = @import("viewport.zig");
const PaneRect = viewport.PaneRect;

const afterEdit = @import("editor_manager.zig").afterEdit;
const clampScroll = @import("viewport.zig").clampScroll;
const ensureCursorVisible = @import("viewport.zig").ensureCursorVisible;
const input = @import("input/input.zig");
const invalidate = app_mod.invalidate;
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
pub fn box(a: *App) Rect {
    // The input bar is the whole overlay (the old in-window command/file
    // LIST kinds never opened here - the palette window owns those flows,
    // FINDINGS #13 - and their machinery was removed).
    const cw: f32 = @floatFromInt(a.window.client_w);
    const ch: f32 = @floatFromInt(a.window.client_h);
    const bar = barHeight(a);
    const base_y = ch - viewport.statusBarHeight(a);
    const top = base_y - (if (a.overlay.kind == .replace) bar * 2.0 else bar);
    return .{ .x = 0, .y = top, .w = cw, .h = base_y - top };
}

pub fn contains(a: *App, x: i32, y: i32) bool {
    if (a.overlay.kind == .none) return false;
    return viewport.rectContains(box(a), @floatFromInt(x), @floatFromInt(y));
}

/// One event while an overlay is open. The overlay owns the keyboard (focus:
/// the active widget sees the event first) and the pointer inside its box;
/// anything else falls through to the editors.
pub fn handleEvent(a: *App, ev: input.Event) bool {
    return switch (ev.kind) {
        .keyboard => if (ev.pressed) handleKey(a, ev) else true,
        .text_input => handleText(a, @intCast(ev.utf32)),
        .mouse_button => blk: {
            if (ev.button != .mouse_left or !ev.pressed) break :blk true;
            // focus dialogs dismiss on an OUTSIDE click; a click inside the
            // input bar is consumed (the old in-window list selection is
            // gone with the .commands/.files kinds)
            if (!contains(a, ev.x, ev.y)) {
                closeOverlay(a);
                invalidate(a, a.window.hwnd); // without this the bar stayed painted until the next event (fixes-recheck P3)
            }
            break :blk true;
        },
        .mouse_dblclick => true, // double clicks never reach the editor below
        else => false,
    };
}

/// WM_KEYDOWN while an overlay is open (focus's overlay branch).
pub fn handleKey(a: *App, ev: input.Event) bool {
    const hwnd = a.window.hwnd;
    const vk = ev.vk;
    switch (vk) {
        w.VK_ESCAPE => closeOverlay(a),
        w.VK_RETURN => overlayCommit(a, hwnd),
        w.VK_BACK => overlayBackspace(a),
        w.VK_TAB => {
            if (a.overlay.kind == .replace) a.overlay.field ^= 1;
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
            _ = if (into_replace)
                field.insert(&a.overlay.replace_text, &a.overlay.replace_len, s)
            else
                field.insert(&a.overlay.text, &a.overlay.len, s);
            invalidate(a, hwnd);
        }
    }
    return true;
}

pub fn openOverlay(a: *App, kind: OverlayKind) void {
    a.overlay.kind = kind;
    a.overlay.len = 0;
    a.overlay.field = 0;
    a.overlay.replace_len = 0;
    a.window.last_input_tick = platform.nowTicks();
    // Opening an overlay is a visible change, and nothing else repaints an
    // idle window (no caret timer; the disk poll only paints on a state
    // flip). Without this the quit confirm armed by the X button never
    // reached the screen and the app looked unquittable - "无法退出程序，
    // 确认消息弹出很慢" (2026-09-22). Same for the find bar before its
    // first typed character.
    invalidate(a, a.window.hwnd);
}

/// Moved to the app state root (fixes-acceptance §六-4: breaks the last
/// overlay←editor_manager import edge); re-exported for call sites.
pub const closeOverlay = app_mod.closeOverlay;

pub fn overlayBackspace(a: *App) void {
    if (a.overlay.kind == .replace and a.overlay.field == 1) {
        field.backspace(&a.overlay.replace_text, &a.overlay.replace_len);
    } else {
        field.backspace(&a.overlay.text, &a.overlay.len);
    }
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
    const text = file_io.clipboardReadText(null, a.allocator) orelse return;
    defer a.allocator.free(text);
    const into_replace = a.overlay.kind == .replace and a.overlay.field == 1;
    const buf = if (into_replace) &a.overlay.replace_text else &a.overlay.text;
    const len = if (into_replace) &a.overlay.replace_len else &a.overlay.len;
    field.pasteBytes(buf, len, text);
}

/// Find the next occurrence of app.overlay.find_text after the cursor; wraps around.
pub fn findNextMatch(a: *App) void {
    if (a.overlay.find_len == 0) return;
    const needle = a.overlay.find_text[0..a.overlay.find_len];
    var line_sb: SmallBuf(u8, 8192) = .{};
    defer line_sb.deinit();

    // Search after the current selection (so F3 advances past the hit).
    const search_origin = a.workspace.editor.primary().end();
    const start_line = a.workspace.buffer.byteToLineCol(search_origin).line;
    var pass: usize = 0;
    while (pass < 2) : (pass += 1) {
        var line_i = if (pass == 0) start_line else 0;
        const end_line = if (pass == 0) a.workspace.buffer.lineCount() else start_line;
        while (line_i < end_line) : (line_i += 1) {
            const content = a.workspace.buffer.lineContentInto(line_i, &line_sb);
            const from = if (pass == 0 and line_i == start_line)
                a.workspace.buffer.byteToLineCol(search_origin).col
            else
                0;
            if (from > content.len) continue;
            if (std.mem.indexOf(u8, content[from..], needle)) |idx| {
                const line_start = a.workspace.buffer.lineColToByte(line_i, 0);
                const hit = line_start + from + idx;
                a.workspace.editor.setSingleSelection(hit + needle.len, hit);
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
        .confirm => {
            // Enter defaults to the SAFE choice (the dialog's focused button):
            // cancel the close and take the confirm down.
            a.confirm.close(.cancel);
            app_mod.closeOverlay(a); // canonical reset — this copy forgot the len reset (fixes-recheck r2 P3)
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
                viewport.jumpToLine(a, line_no - 1);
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
    const p0 = a.workspace.editor.primary();
    const sel_start = p0.start();
    const sel_len = p0.end() - sel_start;
    if (sel_len == needle.len) {
        const buf = a.workspace.buffer;
        var probe: [256]u8 = undefined;
        const n = @min(sel_len, probe.len);
        _ = buf.copyRange(sel_start, sel_start + n, &probe);
        if (std.mem.eql(u8, probe[0..n], needle)) {
            // Same pre-clear as replaceAll (fixes-recheck r5 P2-7): a live
            // extra-cursor set dispatches insertText to insertTextMulti —
            // nested begin/end group + injection at every cursor.
            a.workspace.editor.setSingleSelection(sel_start + sel_len, sel_start);
            a.workspace.editor.beginUndoGroup();
            a.workspace.editor.insertText(repl) catch |err| {
                platform.trace("overlay replaceNext insertText failed: {}", .{err});
                a.notify.push(i18n.t(.n_op_failed));
            };
            a.workspace.editor.endUndoGroup();
        }
    }
    findNextMatch(
        a,
    );
}

/// Replace every occurrence in the buffer. Matches are collected first and
/// applied bottom-up so earlier offsets stay valid; the whole batch shares
/// ONE undo group (a single Ctrl+Z reverts the replace-all -- the function
/// doc used to claim per-step undo, the opposite of the implementation;
/// fixes-recheck r3 P3 #8).
pub fn replaceAll(a: *App) void {
    if (a.overlay.find_len == 0) return;
    const needle = a.overlay.find_text[0..a.overlay.find_len];
    const buf = a.workspace.buffer;

    var starts: [1024]usize = undefined;
    var count: usize = 0;
    var match_overflow = false; // set when the scan BREAKS on capacity, not when it exactly fills
    var line_sb: SmallBuf(u8, 8192) = .{};
    defer line_sb.deinit();
    var line_i: usize = 0;
    outer: while (line_i < buf.lineCount()) : (line_i += 1) {
        const content = buf.lineContentInto(line_i, &line_sb);
        var from: usize = 0;
        while (std.mem.indexOf(u8, content[from..], needle)) |idx| {
            if (count >= starts.len) {
                match_overflow = true;
                break :outer;
            }
            const abs = buf.lineColToByte(line_i, 0) + from + idx;
            starts[count] = abs;
            count += 1;
            from += idx + needle.len;
        }
    }

    if (count == 0) return; // zero matches: NO content change, keep cursors + history (fixes-recheck r5 P2-12)
    // bottom-up: replacing later matches first keeps earlier offsets valid.
    // One undo group for the whole batch: a single Ctrl+Z reverts the
    // replace-all (focus groups multi-edits the same way).
    // Extra cursors MUST go first (fixes-recheck r4 P2 #6): insertText
    // dispatches to insertTextMulti while they live, whose own
    // begin/endUndoGroup pair breaks this batch's group AND injects the
    // replacement at every extra cursor — text corruption, not just a
    // broken undo contract.
    a.workspace.editor.clearExtraCursors();
    a.workspace.editor.beginUndoGroup();
    var i = count;
    var applied: usize = 0;
    while (i > 0) {
        i -= 1;
        a.workspace.editor.setSingleSelection(starts[i] + needle.len, starts[i]);
        a.workspace.editor.insertText(a.overlay.replace_text[0..a.overlay.replace_len]) catch break;
        applied += 1;
    }
    if (count > 0) {
        // Park the caret BEFORE the group closes: endUndoGroup snapshots the
        // group's after-caret, and this 0 IS the op's final caret state —
        // closing first made the snapshot point at the last replacement,
        // so every Ctrl+Z just moved the caret instead of reverting
        // (report step #3's two-phase undo caught it).
        a.workspace.editor.setSinglePos(0);
    }
    a.workspace.editor.endUndoGroup();
    if (applied < count) {
        // OOM mid-batch: the completed prefix stays (one undo group), but
        // silence would read as a full replace (fixes-recheck r3 P3 #10).
        a.notify.push(i18n.t(.n_replace_partial));
    }
    if (match_overflow) {
        // The fixed starts[] buffer filled AND the scan broke on capacity
        // (fixes-recheck r5 P3: `count == starts.len` alone fired on exactly
        // 1024 matches — no skip, false alarm).
        a.notify.push(i18n.t(.n_replace_limit));
    }
}

test "overlay findNextMatch and replaceAll free lineContentInto SmallBuf with buffer allocator" {
    const t = std.testing;
    const Buffer = @import("buffer.zig").Buffer;
    const Editor = @import("editor.zig").Editor;

    var buf_gpa: std.heap.SafeAllocator = .init(std.heap.page_allocator, .{});
    defer std.debug.assert(buf_gpa.deinit() == 0);
    const buf_alloc = buf_gpa.allocator();

    const long_line = try t.allocator.alloc(u8, 9000);
    defer t.allocator.free(long_line);
    @memset(long_line, 'a');
    @memcpy(long_line[8500..8504], "NEED");

    var buffer = try Buffer.init(buf_alloc, long_line);
    defer buffer.deinit();
    var editor = Editor.init(t.allocator, &buffer);
    defer editor.deinit();

    var app_local: App = .{};
    app_local.allocator = t.allocator;
    const a: *App = &app_local;
    defer {
        a.workspace.slots.deinit(t.allocator);
        a.layout.panes.deinit(t.allocator);
        a.deferred.deinit(t.allocator);
    }
    try a.workspace.slots.append(t.allocator, .{ .buffer = &buffer, .editor = &editor });
    try a.layout.panes.append(t.allocator, .{ .editor_idx = 0 });
    a.workspace.active = 0;
    a.workspace.buffer = &buffer;
    a.workspace.editor = &editor;
    a.renderer.line_height = 20.0;

    @memcpy(a.overlay.find_text[0..4], "NEED");
    a.overlay.find_len = 4;
    findNextMatch(a);
    try t.expectEqual(@as(usize, 8500), editor.primary().start());
    try t.expectEqual(@as(usize, 8504), editor.primary().end());

    @memcpy(a.overlay.replace_text[0..4], "DONE");
    a.overlay.replace_len = 4;
    replaceAll(a);
    var probe: [4]u8 = undefined;
    try t.expectEqualStrings("DONE", buffer.copyRange(8500, 8504, &probe));
}
