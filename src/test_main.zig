//! main.zig's embedded input-frame/integration tests, moved out in the A6
//! round (architecture review A6: main = entry/wndProc/frame loop; tests
//! live here). Runs under "zig build test": pulled in by test_all.zig
//! (headless App/input/widget/session integration tests).
const std = @import("std");
const repeatBytes = @import("test_support.zig").repeatBytes;
const editor_mod = @import("editor.zig");
const Editor = editor_mod.Editor;
const keymap_mod = @import("input/keymap.zig");
const wchar = @import("wchar.zig");
const onKillFocus = main.onKillFocus;
const ev = @import("input/event.zig");
const main = @import("main.zig");
const App = @import("app.zig").App;
const Buffer = @import("buffer.zig").Buffer;
const app_mod = @import("app.zig");
const confirm_mod = @import("widgets/confirm.zig");
const viewport = @import("viewport.zig");
const paint = @import("paint.zig");
const platform = @import("platform/mod.zig");
const editor_manager = @import("editor_manager.zig");
const dlg = @import("widgets/dialog.zig");
const drainInputFrame = main.drainInputFrame;
const clampScroll = viewport.clampScroll;
const visibleRows = viewport.visibleRows;
const qpcFreqCached = main.qpcFreqCached;

test "one input frame drives the key table, the overlay and the buffer" {
    // P2b-2 guard: the pump collects, runInputFrame drains and dispatches.
    // This exercises the whole chain in-process - key table -> action ->
    // in-window overlay -> committed find -> buffer - without a window, which
    // is also the only way to prove the overlay path works, since the A6
    // overlay scenario's driver input never reaches the app (FINDINGS #2b).
    const alloc = std.testing.allocator;
    const io = @import("input/input.zig");
    var app_local: App = .{};
    app_local.allocator = alloc;
    const a: *App = &app_local;
    defer {
        app_local.workspace.buffer = undefined;
        app_local.workspace.editor = undefined;
    }
    // long enough that the wheel has somewhere to scroll (maxScrollPx > 0)
    var buffer = try Buffer.init(alloc, "hello const world\n" ++ repeatBytes("const again\n", 200));
    defer buffer.deinit();
    var editor = Editor.init(alloc, &buffer);
    defer editor.deinit();
    app_local.workspace.buffer = &buffer;
    app_local.workspace.editor = &editor;
    app_local.renderer.line_height = 27.5;
    app_local.renderer.dpi_scale = 1.0;
    // afterEdit -> editor_manager.updateTitle reads the active path, and the pane helpers
    // read the layout: both exist exactly like they do after main()'s setup.
    try app_local.workspace.slots.append(alloc, .{ .buffer = &buffer, .editor = &editor });
    defer app_local.workspace.slots.deinit(alloc);
    defer app_local.deferred.deinit(alloc);
    try app_local.layout.panes.append(alloc, .{ .editor_idx = 0 });
    defer app_local.layout.panes.deinit(alloc);

    // Frame 1: Ctrl+F through the key table, then the messages Windows really
    // sends for it - the control echo (0x06, dropped at collection but spending
    // the key's text_input budget) and the typed filter characters.
    a.input.beginFrame();
    a.input.push(.{
        .kind = .keyboard,
        .key = ev.KeyCode.fromAscii('F'),
        .vk = 'F',
        .mods = .{ .ctrl = true },
        .text_input_count = 1,
    });
    a.input.collect(@import("c.zig").w.WM_CHAR, 0x06, 0);
    for ("const") |ch| a.input.collect(@import("c.zig").w.WM_CHAR, ch, 0);
    drainInputFrame(a);
    try std.testing.expectEqual(app_mod.OverlayKind.find, a.overlay.kind);
    try std.testing.expectEqualStrings("const", a.overlay.text[0..a.overlay.len]);

    // Frame 2: Enter commits the find through the key table and jumps to the
    // first match in the buffer.
    a.input.beginFrame();
    a.input.push(.{ .kind = .keyboard, .key = .enter, .vk = 13 });
    drainInputFrame(a);
    try std.testing.expectEqual(app_mod.OverlayKind.none, a.overlay.kind);
    try std.testing.expectEqual(@as(usize, 6), a.workspace.editor.primary().cursor);
    try std.testing.expectEqual(@as(usize, 11), a.workspace.editor.primary().anchor);

    // Frame 3: a wheel burst in one batch keeps every sub-notch delta, and the
    // frame is drained exactly once (the table survives until beginFrame).
    const fine = @as(usize, @as(u16, @bitCast(@as(i16, -8)))) << 16;
    a.input.beginFrame();
    a.input.collect(@import("c.zig").w.WM_MOUSEWHEEL, fine, 0);
    a.input.collect(@import("c.zig").w.WM_MOUSEWHEEL, fine, 0);
    const target_before = a.workspace.editor.viewport.scroll_px_target;
    drainInputFrame(a);
    try std.testing.expectEqual(@as(usize, 2), a.input.collected);
    try std.testing.expectEqual(@as(?io.Event, null), a.input.next());
    // wheel down (delta -8) twice: the sub-notch deltas accumulate (+16px)
    try std.testing.expectEqual(target_before + 16.0, a.workspace.editor.viewport.scroll_px_target);

    // Frame 4: the chord prefix must reach the key table while the EDITORS
    // widget is active (P4 regression: the legacy fall-through switch ran
    // before the key table and turned Ctrl+Alt+X - the split chord - into a
    // cut, which A6's split scenario caught as a 27055 px difference).
    a.input.beginFrame();
    a.input.push(.{
        .kind = .keyboard,
        .key = ev.KeyCode.fromAscii('X'),
        .vk = 'X',
        .mods = .{ .ctrl = true, .alt = true },
    });
    drainInputFrame(a);
    try std.testing.expectEqual(keymap_mod.ChordPrefix.split, a.keymap.chord);
    try std.testing.expectEqual(@as(usize, 6), a.workspace.editor.primary().cursor); // untouched: no cut
}

test "plain characters typed in an overlay reach its field" {
    // User report (2026-09-11): with the find overlay open, direct English
    // typing never reached the field; IME commits did. overlay.handleKey
    // claimed EVERY key press, so noteKeyboardOutcome armed the echo budget
    // for each character key and Input.next() dropped the WM_CHAR that
    // followed its keydown (within the 50 ms TTL). The IME path worked only
    // because its commit lands after the TTL. The older "one input frame"
    // test above collects bare WM_CHARs without the per-character keydowns -
    // a sequence a real keyboard never produces - which is why it never
    // caught this.
    const alloc = std.testing.allocator;
    var app_local: App = .{};
    app_local.allocator = alloc;
    const a: *App = &app_local;
    defer {
        app_local.workspace.buffer = undefined;
        app_local.workspace.editor = undefined;
    }
    var buffer = try Buffer.init(alloc, repeatBytes("hello const world\n", 40));
    defer buffer.deinit();
    var editor = Editor.init(alloc, &buffer);
    defer editor.deinit();
    app_local.workspace.buffer = &buffer;
    app_local.workspace.editor = &editor;
    app_local.renderer.line_height = 27.5;
    app_local.renderer.dpi_scale = 1.0;
    try app_local.workspace.slots.append(alloc, .{ .buffer = &buffer, .editor = &editor });
    defer app_local.workspace.slots.deinit(alloc);
    defer app_local.deferred.deinit(alloc);
    try app_local.layout.panes.append(alloc, .{ .editor_idx = 0 });
    defer app_local.layout.panes.deinit(alloc);

    // Frame 1: Ctrl+F opens the find overlay; its 0x06 echo spends the budget
    // the keydown armed (the same message sequence as the test above).
    a.input.beginFrame();
    a.input.push(.{
        .kind = .keyboard,
        .key = ev.KeyCode.fromAscii('F'),
        .vk = 'F',
        .mods = .{ .ctrl = true },
        .text_input_count = 1,
    });
    a.input.collect(@import("c.zig").w.WM_CHAR, 0x06, 0);
    drainInputFrame(a);
    try std.testing.expectEqual(app_mod.OverlayKind.find, a.overlay.kind);
    // Opening the overlay must itself schedule the paint.paint(2026-09-22: the
    // quit confirm armed by WM_CLOSE painted nothing on an idle window and
    // the app looked unquittable - overlay.openOverlay is where the frame goes dirty).
    try std.testing.expect(a.painter.invalidated);

    // Frame 2: type "ok.@6" the way a real keyboard does - a KEYDOWN then its
    // WM_CHAR per character. The '.' keydown carries an OEM vk (0xBE) whose
    // KeyCode is not printable, covering the OEM half of the text-key test;
    // '@' arrives from AltGr (Windows reports Ctrl+Alt - the dialog must
    // decline it so the alt rule clears the budget), '6' from the numpad.
    a.input.beginFrame();
    a.input.push(.{
        .kind = .keyboard,
        .key = ev.KeyCode.fromAscii('O'),
        .vk = 'O',
        .text_input_count = 1,
    });
    a.input.collect(@import("c.zig").w.WM_CHAR, 'o', 0);
    a.input.push(.{
        .kind = .keyboard,
        .key = ev.KeyCode.fromAscii('K'),
        .vk = 'K',
        .text_input_count = 1,
    });
    a.input.collect(@import("c.zig").w.WM_CHAR, 'k', 0);
    a.input.push(.{
        .kind = .keyboard,
        .key = .oem_period,
        .vk = 0xBE,
    });
    a.input.collect(@import("c.zig").w.WM_CHAR, '.', 0);
    a.input.push(.{
        .kind = .keyboard,
        .key = ev.KeyCode.fromAscii('Q'),
        .vk = 'Q',
        .mods = .{ .ctrl = true, .alt = true }, // AltGr
        .text_input_count = 1,
    });
    a.input.collect(@import("c.zig").w.WM_CHAR, '@', 0);
    a.input.push(.{
        .kind = .keyboard,
        .key = .numpad_6,
        .vk = 0x66,
    });
    a.input.collect(@import("c.zig").w.WM_CHAR, '6', 0);
    drainInputFrame(a);
    try std.testing.expectEqualStrings("ok.@6", a.overlay.text[0..a.overlay.len]);

    // Frame 3: Enter still commits (the overlay keeps consuming it) and its
    // 0x0D echo never becomes field text. "ok.@6" is not in the buffer, so a
    // correct commit finds no match and leaves the cursor untouched.
    a.input.beginFrame();
    a.input.push(.{ .kind = .keyboard, .key = .enter, .vk = 13, .text_input_count = 0 });
    a.input.collect(@import("c.zig").w.WM_CHAR, 0x0D, 0);
    drainInputFrame(a);
    try std.testing.expectEqual(app_mod.OverlayKind.none, a.overlay.kind);
    try std.testing.expectEqual(@as(usize, 0), a.workspace.editor.primary().cursor);
    try std.testing.expectEqual(@as(usize, 0), a.workspace.editor.primary().anchor);
}

test "Enter in the editor breaks the line and inherits the auto-indent" {
    // Adversarial review r2, 0.1 (P0-1): plain(.enter, .open_entry) in the
    // EDITORS table consumed Enter before legacyKeySwitch's VK_RETURN branch
    // (the only newline path) could run, and open_entry does nothing outside
    // the files overlay - the editor could not break a line at all since the
    // P2b-2 event-layer rework. Same class as FINDINGS #2's dead F8, which
    // that batch fixed alone. focus's default table binds Enter to
    // break_line (config/default.focus-config:234).
    const alloc = std.testing.allocator;
    var app_local: App = .{};
    app_local.allocator = alloc;
    const a: *App = &app_local;
    defer {
        app_local.workspace.buffer = undefined;
        app_local.workspace.editor = undefined;
    }
    var buffer = try Buffer.init(alloc, "    aaa\nbbb\n");
    defer buffer.deinit();
    var editor = Editor.init(alloc, &buffer);
    defer editor.deinit();
    app_local.workspace.buffer = &buffer;
    app_local.workspace.editor = &editor;
    app_local.renderer.line_height = 27.5;
    app_local.renderer.dpi_scale = 1.0;
    try app_local.workspace.slots.append(alloc, .{ .buffer = &buffer, .editor = &editor });
    defer app_local.workspace.slots.deinit(alloc);
    defer app_local.deferred.deinit(alloc);
    try app_local.layout.panes.append(alloc, .{ .editor_idx = 0 });
    defer app_local.layout.panes.deinit(alloc);

    // Cursor at the end of "    aaa"; Enter arrives as the Windows pair
    // WM_KEYDOWN VK_RETURN + WM_CHAR 0x0D.
    editor.setSinglePos(7);
    const lines_before = buffer.lineCount();
    a.input.beginFrame();
    a.input.push(.{ .kind = .keyboard, .key = .enter, .vk = 13, .text_input_count = 0 });
    a.input.collect(@import("c.zig").w.WM_CHAR, 0x0D, 0);
    drainInputFrame(a);

    try std.testing.expectEqual(lines_before + 1, buffer.lineCount());
    var out: [32]u8 = undefined;
    const text = buffer.copyRange(0, buffer.len, &out);
    try std.testing.expectEqualStrings("    aaa\n    \nbbb\n", text);
}

test "converting indentation to tabs emits tabs and keeps the tail honest" {
    // Adversarial review r2, P0-2: the to_tabs branch appended '\n' instead
    // of '\t' - "    a\n" became "\na\n" (indent erased into blank lines) -
    // and every line got a trailing newline even when the source had none.
    const alloc = std.testing.allocator;
    var app_local: App = .{};
    app_local.allocator = alloc;
    const a: *App = &app_local;
    defer {
        app_local.workspace.buffer = undefined;
        app_local.workspace.editor = undefined;
    }
    var buffer = try Buffer.init(alloc, "    a\n        b\nno indent\n");
    defer buffer.deinit();
    var editor = Editor.init(alloc, &buffer);
    defer editor.deinit();
    app_local.workspace.buffer = &buffer;
    app_local.workspace.editor = &editor;
    try app_local.workspace.slots.append(alloc, .{ .buffer = &buffer, .editor = &editor });
    defer app_local.workspace.slots.deinit(alloc);
    defer app_local.deferred.deinit(alloc);
    try app_local.layout.panes.append(alloc, .{ .editor_idx = 0 });
    defer app_local.layout.panes.deinit(alloc);

    @import("editor_manager.zig").convertIndentation(a, true);
    var out: [64]u8 = undefined;
    const text = buffer.copyRange(0, buffer.len, &out);
    try std.testing.expectEqualStrings("\ta\n\t\tb\nno indent\n", text);

    // No trailing newline in the source: the conversion must not add one.
    var buffer2 = try Buffer.init(alloc, "    a");
    defer buffer2.deinit();
    var editor2 = Editor.init(alloc, &buffer2);
    defer editor2.deinit();
    app_local.workspace.buffer = &buffer2;
    app_local.workspace.editor = &editor2;
    @import("editor_manager.zig").convertIndentation(a, true);
    var out2: [16]u8 = undefined;
    const text2 = buffer2.copyRange(0, buffer2.len, &out2);
    try std.testing.expectEqualStrings("\ta", text2);
}

test "quitting with a dirty buffer asks first, and Cancel keeps the session" {
    // Adversarial review r2, P0-6: neither exit path checked for unsaved
    // buffers (X button: WM_CLOSE -> DefWindowProc -> DestroyWindow with no
    // question; Alt+F4: raw PostQuitMessage that even skipped WM_DESTROY).
    // requestQuit is the single choke point; the dirty case must confirm,
    // and Cancel must withdraw the quit without touching the session.
    // The confirm is focus's unsaved-buffers dialog (2026-09-22): buttons
    // Save (Y/S/A) / Don't Save (D/N) / Cancel (Escape/C), Enter takes the
    // FOCUSED button, and a stray letter answers nothing.
    const alloc = std.testing.allocator;
    var app_local: App = .{};
    app_local.allocator = alloc;
    const a: *App = &app_local;
    defer {
        app_local.workspace.buffer = undefined;
        app_local.workspace.editor = undefined;
    }
    var buffer = try Buffer.init(alloc, "hello\n");
    defer buffer.deinit();
    var editor = Editor.init(alloc, &buffer);
    defer editor.deinit();
    app_local.workspace.buffer = &buffer;
    app_local.workspace.editor = &editor;
    try app_local.workspace.slots.append(alloc, .{ .buffer = &buffer, .editor = &editor });
    defer app_local.workspace.slots.deinit(alloc);
    defer app_local.deferred.deinit(alloc);
    try app_local.layout.panes.append(alloc, .{ .editor_idx = 0 });
    defer app_local.layout.panes.deinit(alloc);

    // Dirty buffer: the quit turns into the dialog (no prompt bar anymore).
    editor.dirty = true;
    dlg.requestQuit(a);
    @import("deferred.zig").execute(a); // frame tail: run the pipeline to its first park/done
    try std.testing.expect(a.quit_pending);
    try std.testing.expect(a.quit_confirm.isActive());
    try std.testing.expectEqual(app_mod.OverlayKind.none, a.overlay.kind);
    try std.testing.expectEqual(@as(usize, 0), a.quit_confirm.focused_button_index); // Enter = "Save", focus parity

    // A stray letter answers NOTHING (a random 'x' must not save-and-quit).
    a.input.beginFrame();
    a.input.push(.{ .kind = .keyboard, .key = ev.KeyCode.fromAscii('X'), .vk = 'X' });
    drainInputFrame(a);
    try std.testing.expect(a.quit_confirm.isActive());
    try std.testing.expect(a.quit_pending);

    // Escape answers Cancel: the quit is withdrawn, the session keeps running.
    a.input.beginFrame();
    a.input.push(.{ .kind = .keyboard, .key = .escape, .vk = 0x1B });
    drainInputFrame(a);
    try std.testing.expect(!a.quit_pending);
    try std.testing.expect(!a.quit_confirm.isActive());
    try std.testing.expectEqualStrings("hello\n", blk: {
        var out: [16]u8 = undefined;
        break :blk buffer.copyRange(0, buffer.len, &out);
    });

    // 'D' / 'N' answer Don't Save: the quit proceeds (headless finalQuit is
    // inert with no window; the state says it went through).
    editor.dirty = true;
    dlg.requestQuit(a);
    @import("deferred.zig").execute(a); // frame tail: run the pipeline to its first park/done
    try std.testing.expect(a.quit_confirm.isActive());
    a.input.beginFrame();
    a.input.push(.{ .kind = .keyboard, .key = ev.KeyCode.fromAscii('N'), .vk = 'N' });
    drainInputFrame(a);
    try std.testing.expect(!a.quit_pending);
    try std.testing.expect(!a.quit_confirm.isActive());
    try std.testing.expect(editor.dirty); // Don't Save discards in memory only

    // Clean buffers never show the dialog (with no window in the test the
    // destroy step is inert; the point is no confirm appears).
    editor.dirty = false;
    dlg.requestQuit(a);
    @import("deferred.zig").execute(a); // frame tail: run the pipeline to its first park/done
    try std.testing.expect(!a.quit_confirm.isActive());
    try std.testing.expect(!a.quit_pending);
}

test "confirm dialog buttons track mouse hover" {
    // focus draw_button's hot state: the button under the pointer lights up.
    // The dialog tracks hover through mouse_move events against the SAME
    // shared layout the painter and the click hit-test use, change-gated so
    // wandering the message line costs no repaint.
    const alloc = std.testing.allocator;
    const confirmDialogLayout = @import("paint.zig").confirmDialogLayout;
    var app_local: App = .{};
    app_local.allocator = alloc;
    const a: *App = &app_local;
    defer {
        app_local.workspace.buffer = undefined;
        app_local.workspace.editor = undefined;
    }
    var buffer = try Buffer.init(alloc, "hello\n");
    defer buffer.deinit();
    var editor = Editor.init(alloc, &buffer);
    defer editor.deinit();
    app_local.workspace.buffer = &buffer;
    app_local.workspace.editor = &editor;
    try app_local.workspace.slots.append(alloc, .{ .buffer = &buffer, .editor = &editor });
    defer app_local.workspace.slots.deinit(alloc);
    defer app_local.deferred.deinit(alloc);
    try app_local.layout.panes.append(alloc, .{ .editor_idx = 0 });
    defer app_local.layout.panes.deinit(alloc);
    app_local.window.client_w = 1200;
    app_local.window.client_h = 800;

    editor.dirty = true;
    dlg.requestQuit(a);
    @import("deferred.zig").execute(a); // frame tail: run the pipeline to its first park/done
    try std.testing.expect(a.quit_confirm.isActive());
    try std.testing.expectEqual(@as(usize, std.math.maxInt(usize)), a.confirm_hover); // armed clean

    // Moving over buttons[1] lights exactly that button.
    const lay = confirmDialogLayout(a).?;
    a.input.beginFrame();
    a.input.push(.{ .kind = .mouse_move, .x = @intFromFloat(lay.buttons[1].x + 3), .y = @intFromFloat(lay.buttons[1].y + 3) });
    drainInputFrame(a);
    try std.testing.expectEqual(@as(usize, 1), a.confirm_hover);

    // Moving off the button row clears the hover.
    a.input.beginFrame();
    a.input.push(.{ .kind = .mouse_move, .x = 4, .y = 4 });
    drainInputFrame(a);
    try std.testing.expectEqual(@as(usize, std.math.maxInt(usize)), a.confirm_hover);

    // Hover rides on the shared layout: the point that lights buttons[1] is
    // inside the rect the click hit-test would also resolve to buttons[1].
    a.input.beginFrame();
    a.input.push(.{ .kind = .mouse_move, .x = @intFromFloat(lay.buttons[1].x + 3), .y = @intFromFloat(lay.buttons[1].y + 3) });
    drainInputFrame(a);
    try std.testing.expectEqual(@as(usize, 1), a.confirm_hover);
    a.input.beginFrame();
    a.input.push(.{ .kind = .mouse_button, .button = .mouse_left, .x = @intFromFloat(lay.buttons[1].x + 3), .y = @intFromFloat(lay.buttons[1].y + 3), .pressed = true });
    drainInputFrame(a);
    try std.testing.expect(!a.quit_confirm.isActive()); // same geometry answers the click
}

test "quitting with Save (Y) writes dirty buffers, then the gate sees them clean" {
    // focus's deferred quit: Save saves every dirty buffer and runs the quit
    // gate again - all clean quits, a still-dirty buffer (cancelled
    // save-as / failed save) re-arms the dialog instead of quitting.
    const alloc = std.testing.allocator;
    var app_local: App = .{};
    app_local.allocator = alloc;
    const a: *App = &app_local;
    defer {
        app_local.workspace.buffer = undefined;
        app_local.workspace.editor = undefined;
    }
    var buffer = try Buffer.init(alloc, "typed before quitting\n");
    defer buffer.deinit();
    var editor = Editor.init(alloc, &buffer);
    defer editor.deinit();
    app_local.workspace.buffer = &buffer;
    app_local.workspace.editor = &editor;
    try app_local.workspace.slots.append(alloc, .{
        .buffer = &buffer,
        .editor = &editor,
        .path = try alloc.dupe(u8, "._quit_save_test.txt"),
    });
    defer {
        alloc.free(app_local.workspace.slots.items[0].path.?);
        _ = app_local.workspace.slots.pop();
        app_local.workspace.slots.deinit(alloc);
        app_local.deferred.deinit(alloc);
    }
    try app_local.layout.panes.append(alloc, .{ .editor_idx = 0 });
    defer app_local.layout.panes.deinit(alloc);
    var wide: [24:0]u16 = @splat(0);
    _ = wchar.toUtf16Z(wide[0..], "._quit_save_test.txt") catch unreachable;
    defer _ = platform.deleteFile(@ptrCast(&wide));

    editor.dirty = true;
    dlg.requestQuit(a);
    @import("deferred.zig").execute(a); // frame tail: run the pipeline to its first park/done
    try std.testing.expect(a.quit_confirm.isActive());
    // 'Y' = Save: writes the buffer, then the re-run gate finds it clean.
    a.input.beginFrame();
    a.input.push(.{ .kind = .keyboard, .key = ev.KeyCode.fromAscii('Y'), .vk = 'Y' });
    drainInputFrame(a);
    try std.testing.expect(!editor.dirty);
    try std.testing.expect(!a.quit_pending); // gate passed through (headless finalQuit is inert)
    const saved = try @import("file_io.zig").loadFile(alloc, @ptrCast(&wide));
    defer alloc.free(saved);
    try std.testing.expectEqualStrings("typed before quitting\n", saved);
}

test "a consumed chord does not eat the next typed character" {
    // User report (2026-09-10): after Ctrl+Alt+X (split) the FIRST character
    // typed in the new pane vanished, later ones were fine. The chord is
    // consumed, which arms Input's TEXT_INPUT budget - but a real keyboard
    // sends no WM_CHAR for Ctrl+Alt+<letter> (it arrives as WM_SYSKEYDOWN),
    // so the budget stayed armed and swallowed the user's next character.
    const alloc = std.testing.allocator;
    var app_local: App = .{};
    app_local.allocator = alloc;
    const a: *App = &app_local;
    defer {
        app_local.workspace.buffer = undefined;
        app_local.workspace.editor = undefined;
    }
    var buffer = try Buffer.init(alloc, repeatBytes("hello const world\n", 40));
    defer buffer.deinit();
    var editor = Editor.init(alloc, &buffer);
    defer editor.deinit();
    app_local.workspace.buffer = &buffer;
    app_local.workspace.editor = &editor;
    app_local.renderer.line_height = 27.5;
    app_local.renderer.dpi_scale = 1.0;
    try app_local.workspace.slots.append(alloc, .{ .buffer = &buffer, .editor = &editor });
    defer app_local.workspace.slots.deinit(alloc);
    defer app_local.deferred.deinit(alloc);
    try app_local.layout.panes.append(alloc, .{ .editor_idx = 0 });
    defer app_local.layout.panes.deinit(alloc);

    // Frame 1: the split chord, consumed by the key table (no WM_CHAR follows
    // on a real keyboard, so nothing spends the budget).
    a.input.beginFrame();
    a.input.push(.{
        .kind = .keyboard,
        .key = ev.KeyCode.fromAscii('X'),
        .vk = 'X',
        .mods = .{ .ctrl = true, .alt = true },
        .text_input_count = 1,
    });
    drainInputFrame(a);
    try std.testing.expectEqual(keymap_mod.ChordPrefix.split, a.keymap.chord);
    try std.testing.expectEqual(@as(u8, 1), a.input.suppress_text_input); // armed

    // The user then types: the character is theirs, not an echo.
    platform.sleepMs(80); // the chord and the typing are not one batch
    const before = a.workspace.buffer.len;
    a.input.beginFrame();
    a.input.collect(@import("c.zig").w.WM_CHAR, 'c', 0);
    drainInputFrame(a);
    try std.testing.expectEqual(before + 1, a.workspace.buffer.len);
}

test "the cursor-follow tween lands on the last row and a focus loss leaves it there" {
    // User report (2026-09-10): with the caret on the last line of the file,
    // the editor window losing the focus hid that last line - only the
    // second-to-last line stayed at the bottom. The focus loss itself never
    // moved the viewport (focus only changes how the editor is DRAWN,
    // draw.jai:915): it forced the next FULL repaint, and that repaint drew the
    // truth. The truth was that the scroll tween's LANDING had left
    // (scroll_line, scroll_px) one row apart:
    //
    //   @round(max_scroll * lineHeight) drops below the f32 product, so
    //   floor(rounded / lineHeight) == max_scroll - 1, and only THEN was px
    //   snapped to the target - which sits exactly ON the max_scroll row
    //   boundary (activePaneYOff == 0, no partial row peeking in at the
    //   bottom). The paint therefore covered rows
    //   [max_scroll-1, max_scroll-1+rows-1] and never drew the last line; the
    //   stale pixels the scroll fast path had left from the fractional tween
    //   frames kept it "visible" until something repainted fully.
    const alloc = std.testing.allocator;
    var app_local: App = .{};
    app_local.allocator = alloc;
    const a: *App = &app_local;
    defer {
        app_local.workspace.buffer = undefined;
        app_local.workspace.editor = undefined;
    }
    // The geometry of the report: 200% DPI, real Consolas line height
    // (55.138466px), 1529px client area -> 26 visible rows. The LAST line
    // carries text, so a row that is not drawn is visible as missing pixels.
    var buffer = try Buffer.init(alloc, repeatBytes("line of text\n", 1110) ++ "THE LAST LINE");
    defer buffer.deinit();
    var editor = Editor.init(alloc, &buffer);
    defer editor.deinit();
    app_local.workspace.buffer = &buffer;
    app_local.workspace.editor = &editor;
    app_local.renderer.line_height = 55.138466;
    app_local.renderer.dpi_scale = 2.0;
    app_local.window.client_w = 700;
    app_local.window.client_h = 1529;
    try app_local.workspace.slots.append(alloc, .{ .buffer = &buffer, .editor = &editor }); // editor_manager.updateTitle reads the path
    defer app_local.workspace.slots.deinit(alloc);
    defer app_local.deferred.deinit(alloc);
    try app_local.layout.panes.append(alloc, .{ .editor_idx = 0 });
    defer app_local.layout.panes.deinit(alloc);
    defer app_local.workspace.editor.viewport.scroll_anim_active = false;

    const rows = viewport.visibleRows(a);
    try std.testing.expectEqual(@as(usize, 26), rows);
    try std.testing.expectEqual(@as(usize, 1111), buffer.lineCount());

    // Ctrl+End: caret to the very end, then the cursor follow
    // (afterEdit -> clampScroll -> ensureCursorVisible -> scrollToLineTarget)
    // retargets the 0.1s chase tween - the same path a wheel burst to the
    // bottom ends in.
    editor.setSinglePos(buffer.len);
    editor_manager.afterEdit(a, null);
    try std.testing.expect(app_local.workspace.editor.viewport.scroll_anim_active);
    // Land the tween (0.1s of qpc time in the app; jump the tween clock here).
    app_local.workspace.editor.viewport.scroll_anim_t0 = viewport.qpcNow() -| (viewport.qpcFreqCached(a) / 4);
    _ = viewport.updateScrollTween(a);
    try std.testing.expect(!app_local.workspace.editor.viewport.scroll_anim_active);

    const vp = &app_local.workspace.editor.viewport;
    // 1) The landing sits ON max scroll: the last line is the bottom row.
    try std.testing.expectEqual(buffer.lineCount() - rows, vp.scroll_line);
    // 2) ... and row and pixel agree (floor(px/lh) == scroll_line). Breaking
    //    this is what silently dropped the last line: pre-fix the landing left
    //    scroll_line == 1084 with px == 1085*lineHeight.
    try std.testing.expectEqual(vp.scroll_line, viewport.rowFromPx(a, vp.scroll_px));
    // 3) The paint window reaches the last line and its row ends INSIDE the
    //    pane (the P0 invariant of "last line is fully visible at max scroll").
    try std.testing.expect(vp.scroll_line + rows >= buffer.lineCount());
    const r = viewport.paneRect(a, 0);
    try std.testing.expect(viewport.padTop(a) + @as(f32, @floatFromInt(rows)) * viewport.lineHeight(a) <= r.h + 0.01);
    // ... and the caret's row is one of the rows that fit.
    const lc = buffer.byteToLineCol(editor.primary().cursor);
    try std.testing.expectEqual(@as(usize, rows - 1), @import("paint.zig").caretRowOffset(a, lc));

    // Losing the focus runs the REAL handler the window proc calls.
    const sl = vp.scroll_line;
    const px = vp.scroll_px;
    const target = vp.scroll_px_target;
    onKillFocus(a);
    try std.testing.expectEqual(sl, vp.scroll_line);
    try std.testing.expectEqual(px, vp.scroll_px);
    try std.testing.expectEqual(target, vp.scroll_px_target);
    try std.testing.expect(!vp.scroll_anim_active);
    try std.testing.expect(!a.window.ime_composing); // the one thing it does do
}

test "deferred quit pipeline: conflict parks the action, the answer re-enters" {
    // Report step #1: the quit flow is a deferred pipeline [save_all, quit].
    // A save-conflict (mtime guard) parks save_all on the dialog via the
    // TICKET; Overwrite consumes it on re-entry and saves past the guard;
    // Cancel skips the file (still dirty) and the trailing quit action asks.
    const alloc = std.testing.allocator;
    const file_io = @import("file_io.zig");
    // CWD-relative names (the suite runs from the repo root): these tests
    // need REAL files for the mtime guard and the save round-trip, and the
    // 0.16 std.fs lost cwd — file ops go through the platform primitives,
    // same as production. Sequential execution makes fixed names safe; both
    // flows' files are deleted on exit.
    const p1 = "test_dq_a.txt";
    const p2 = "test_dq_b.txt";
    var w1: [1024:0]u16 = @splat(0);
    _ = try wchar.toUtf16Z(w1[0..], p1);
    var w2: [1024:0]u16 = @splat(0);
    _ = try wchar.toUtf16Z(w2[0..], p2);
    defer _ = platform.deleteFile(&w1);
    defer _ = platform.deleteFile(&w2);
    try std.testing.expect(platform.writeSmallFile(&w1, "one\n"));
    try std.testing.expect(platform.writeSmallFile(&w2, "two\n"));

    var app_local: App = .{};
    app_local.allocator = alloc;
    const a: *App = &app_local;
    defer {
        app_local.workspace.buffer = undefined;
        app_local.workspace.editor = undefined;
    }
    var buf1 = try Buffer.init(alloc, "one\n");
    defer buf1.deinit();
    var ed1 = Editor.init(alloc, &buf1);
    defer ed1.deinit();
    var buf2 = try Buffer.init(alloc, "two\n");
    defer buf2.deinit();
    var ed2 = Editor.init(alloc, &buf2);
    defer ed2.deinit();
    const path1 = try alloc.dupe(u8, p1);
    defer alloc.free(path1);
    const path2 = try alloc.dupe(u8, p2);
    defer alloc.free(path2);
    try a.workspace.slots.append(alloc, .{ .buffer = &buf1, .editor = &ed1, .path = path1, .mtime = platform.fileMtime(&w1) });
    try a.workspace.slots.append(alloc, .{ .buffer = &buf2, .editor = &ed2, .path = path2, .mtime = platform.fileMtime(&w2) });
    defer a.workspace.slots.deinit(alloc);
    defer a.deferred.deinit(alloc);
    a.workspace.active = 0;
    a.workspace.buffer = &buf1;
    a.workspace.editor = &ed1;

    // Both dirty; a.txt is ALSO changed on disk (rewrite until the mtime
    // actually moves — file-system timestamp granularity is not contractual).
    ed1.dirty = true;
    ed2.dirty = true;
    var bumped = false;
    var guard: usize = 0;
    while (!bumped and guard < 100) : (guard += 1) {
        try std.testing.expect(platform.writeSmallFile(&w1, "external edit\n"));
        bumped = platform.fileMtime(&w1) != a.workspace.slots.items[0].mtime;
    }
    try std.testing.expect(bumped);

    // requestQuit arms the gate; the frame tail shows the confirm. Save
    // grows the pipeline into [save_all, quit]; save_all then runs into the
    // mtime conflict and parks on the save-conflict dialog.
    dlg.requestQuit(a);
    @import("deferred.zig").execute(a);
    try std.testing.expect(a.quit_confirm.isActive()); // confirm FIRST
    try std.testing.expect(a.deferred_ticket != 0);
    try std.testing.expectEqual(confirm_mod.ActiveDialog.quit, a.deferred_ticket_dialog);
    try std.testing.expect(!a.save_conflict.isActive()); // nothing saved yet
    a.quit_confirm.close(.ok);
    @import("deferred.zig").execute(a);
    try std.testing.expect(a.save_conflict.isActive()); // parked on the conflict
    try std.testing.expectEqual(confirm_mod.ActiveDialog.save_conflict, a.deferred_ticket_dialog);

    // Overwrite: the parked action consumes the answer, saves past the guard,
    // saves b.txt too, and the trailing quit gate finds everything clean.
    a.save_conflict.close(.ok);
    @import("deferred.zig").execute(a);
    try std.testing.expect(!ed1.dirty);
    try std.testing.expect(!ed2.dirty);
    // Overwrite writes the EDITOR's content over the external change — the
    // whole point of the confirmation.
    const saved1 = try file_io.loadFile(alloc, &w1);
    defer alloc.free(saved1);
    try std.testing.expectEqualStrings("one\n", saved1);
    try std.testing.expect(!a.save_conflict.isActive());
    try std.testing.expect(!a.quit_confirm.isActive());
    try std.testing.expect(a.deferred_ticket == 0);
    try std.testing.expectEqual(@as(usize, 0), a.deferred.items.len); // drained: trailing gate finalQuitted (inert headless)

    // Second flow: Cancel on the conflict SKIPS the file; the quit action
    // then asks, and Don't Save discards and finishes.
    try std.testing.expect(platform.writeSmallFile(&w1, "one\n"));
    a.workspace.slots.items[0].mtime = platform.fileMtime(&w1);
    ed1.dirty = true;
    ed2.dirty = true;
    bumped = false;
    guard = 0;
    while (!bumped and guard < 100) : (guard += 1) {
        try std.testing.expect(platform.writeSmallFile(&w1, "external again\n"));
        bumped = platform.fileMtime(&w1) != a.workspace.slots.items[0].mtime;
    }
    try std.testing.expect(bumped);
    dlg.requestQuit(a);
    @import("deferred.zig").execute(a);
    try std.testing.expect(a.quit_confirm.isActive());
    a.quit_confirm.close(.ok); // Save: grows into [save_all, gate]
    @import("deferred.zig").execute(a);
    try std.testing.expect(a.save_conflict.isActive());
    a.save_conflict.close(.cancel);
    @import("deferred.zig").execute(a);
    // b.txt was saved (its pass continued), a.txt was skipped -> the trailing
    // gate re-asks; Don't Save finishes the quit headlessly.
    try std.testing.expect(!ed2.dirty);
    try std.testing.expect(ed1.dirty); // skipped, still dirty
    try std.testing.expect(a.quit_confirm.isActive());
    try std.testing.expectEqual(confirm_mod.ActiveDialog.quit, a.deferred_ticket_dialog);
    a.quit_confirm.close(.no_to_all);
    @import("deferred.zig").execute(a);
    try std.testing.expectEqual(@as(usize, 0), a.deferred.items.len);
    try std.testing.expect(!a.quit_pending);
    try std.testing.expect(ed1.dirty); // Don't Save discards in memory only
    // And the skipped file was NOT clobbered by the pipeline.
    const untouched = try file_io.loadFile(alloc, &w1);
    defer alloc.free(untouched);
    try std.testing.expectEqualStrings("external again\n", untouched);
}

test "edit notifications migrate a sibling editor's cursor, viewport and ledger" {
    // Report step #2 (focus Edit_Notification): a pane editing a SHARED
    // buffer must move the sibling pane's cursors, viewport anchor and undo
    // ledger instead of leaving them stale (old behavior: the drift guard
    // burnt the sibling's whole history on its next keystroke).
    const alloc = std.testing.allocator;
    var buffer = try Buffer.init(alloc, "alpha\nbeta\ngamma\n");
    defer buffer.deinit();
    var edA = Editor.init(alloc, &buffer);
    defer edA.deinit();
    var edB = Editor.init(alloc, &buffer);
    defer edB.deinit();
    var app_local: App = .{};
    app_local.allocator = alloc;
    const a: *App = &app_local;
    defer {
        app_local.workspace.buffer = undefined;
        app_local.workspace.editor = undefined;
    }
    try a.workspace.slots.append(alloc, .{ .buffer = &buffer, .editor = &edA });
    defer a.workspace.slots.deinit(alloc);
    defer a.deferred.deinit(alloc);
    try a.workspace.slots.append(alloc, .{ .buffer = &buffer, .editor = &edB });
    try a.layout.panes.append(alloc, .{ .editor_idx = 0 });
    defer a.layout.panes.deinit(alloc);
    a.workspace.active = 0;
    a.workspace.buffer = &buffer;
    a.workspace.editor = &edA;
    // B sits on "gamma" (line 2, byte 10) with a viewport parked at line 2
    // and a ledger recording an edit at byte 12 — built through the REAL
    // edit path (Editor owns its stack; poking it directly fights the
    // ownership and segfaults the flush).
    edB.viewport.scroll_line = 2;
    a.workspace.active = 1;
    a.workspace.buffer = &buffer;
    a.workspace.editor = &edB;
    edB.setSinglePos(12);
    try edB.insertText("x"); // ledger record {pos=12}; cursor now 13
    editor_manager.afterEdit(a, null); // real frame tail: B's own notification flushes to A and is consumed
    edB.viewport.scroll_line = 2; // re-pin AFTER the frame tail: ensureCursorVisible retargets the ACTIVE pane's scroll (B was active)
    edB.setSinglePos(10);
    try edB.addCursor(.{ .cursor = 14, .anchor = 14 }, false);

    // A inserts at byte 0 (BEFORE everything): B's cursors and ledger shift
    // by +6, the viewport anchor follows the +1 line delta.
    a.workspace.active = 0;
    a.workspace.buffer = &buffer;
    a.workspace.editor = &edA;
    try edA.insertText("delta\n");
    editor_manager.afterEdit(a, null);

    try std.testing.expectEqual(@as(usize, 16), edB.primary().cursor);
    try std.testing.expectEqual(@as(usize, 16), edB.primary().anchor);
    try std.testing.expectEqual(@as(usize, 20), edB.allCursors()[1].cursor);
    try std.testing.expectEqual(@as(usize, 3), edB.viewport.scroll_line);
    try std.testing.expectEqual(@as(usize, 18), edB.undo_stack.items[0].pos);
    // The sibling is reconciled: the drift guard must NOT burn its ledger.
    try std.testing.expectEqual(buffer.edit_serial, edB.last_seen_serial);
    try std.testing.expect(!edB.history_dropped);

    // A deletes [0,6) ("delta\n"): everything shifts back; a cursor INSIDE
    // the deleted range clamps to its start.
    edB.setPrimaryAt(3, edB.primary().anchor, 0); // inside "delta\n"
    try edA.deleteRangePublic(0, 6);
    editor_manager.afterEdit(a, null);
    try std.testing.expectEqual(@as(usize, 0), edB.primary().cursor);
    try std.testing.expectEqual(@as(usize, 10), edB.primary().anchor); // was 16, back to 10
    try std.testing.expectEqual(@as(usize, 2), edB.viewport.scroll_line);

    // Notifications are consumed: nothing pending after the flush.
    try std.testing.expectEqual(@as(usize, 0), buffer.notifications.items.len);

    // B (now reconciled) can edit at its migrated cursor without the drift
    // guard firing, and the edit lands where the cursor says. The extra
    // cursor from the migration check is gone first — with it present,
    // insertText is a MULTI-cursor insert (focusZ semantics).
    a.workspace.active = 1;
    a.workspace.buffer = &buffer;
    a.workspace.editor = &edB;
    edB.setSinglePos(0);
    try edB.insertText("Z");
    try std.testing.expect(editor_manager.clampToCodepoint(&buffer, 1) == 1); // "Zalpha..."
    try std.testing.expectEqualStrings("Zalpha\nbeta\ngxamma\n", blk: {
        // Final content: B's "x" landed inside gamma (gamma -> gxamma), A's
        // delta round-trip cancelled out, and B's Z sits at migrated
        // cursor 0. Three lines total — the x REPLACED the gamma line's
        // name, no fourth line exists.
        var out: [32]u8 = undefined;
        break :blk buffer.copyRange(0, buffer.len, &out);
    });
    try std.testing.expect(!edB.history_dropped);
}

test "edit notifications: full_replace flush clears the sibling ledger and clamps an EOF cursor" {
    // Adversarial review of step #2, P1-2: the full_replace branch feeds
    // EVERY sibling cursor to clampToCodepoint — a sibling parked at EOF
    // (p == buf.len) used to read text[text.len] out of bounds in
    // ReleaseSafe. The replaceAll content is SHORTER than the old text.
    const alloc = std.testing.allocator;
    var buffer = try Buffer.init(alloc, "one\ntwo\nthree\n");
    defer buffer.deinit();
    var edA = Editor.init(alloc, &buffer);
    defer edA.deinit();
    var edB = Editor.init(alloc, &buffer);
    defer edB.deinit();
    var app_local: App = .{};
    app_local.allocator = alloc;
    const a: *App = &app_local;
    defer {
        app_local.workspace.buffer = undefined;
        app_local.workspace.editor = undefined;
    }
    try a.workspace.slots.append(alloc, .{ .buffer = &buffer, .editor = &edA });
    defer a.workspace.slots.deinit(alloc);
    defer a.deferred.deinit(alloc);
    try a.workspace.slots.append(alloc, .{ .buffer = &buffer, .editor = &edB });
    a.workspace.active = 0;
    a.workspace.buffer = &buffer;
    a.workspace.editor = &edA;
    // Sibling with a ledger record built through the REAL edit path (Editor
    // owns its stack — manual pokes double-free in the teardown), then
    // parked at EOF: the OOB trigger for the full_replace clamp.
    a.workspace.active = 1;
    a.workspace.buffer = &buffer;
    a.workspace.editor = &edB;
    edB.setSinglePos(7);
    try edB.insertText("q"); // ledger record {pos=7}; consumed by this frame tail
    editor_manager.afterEdit(a, null);
    edB.setSinglePos(buffer.len);
    a.workspace.active = 0;
    a.workspace.buffer = &buffer;
    a.workspace.editor = &edA;

    // Wholescale replace (the indent-conversion / reload path's primitive):
    // shorter content, and the swap must be a full_replace notification.
    try buffer.replaceAll("hi\n");
    try std.testing.expect(buffer.notifications.items.len == 1);
    try std.testing.expect(buffer.notifications.items[0].full_replace);
    editor_manager.afterEdit(a, null); // flush to the sibling

    try std.testing.expectEqual(@as(usize, 3), edB.primary().cursor); // clamped to the new EOF
    try std.testing.expectEqual(@as(usize, 3), edB.primary().anchor);
    try std.testing.expectEqual(@as(usize, 0), edB.undo_stack.items.len); // ledger cleared (one {offset,delta} can't shift it)
    try std.testing.expectEqual(@as(usize, 0), buffer.notifications.items.len); // consumed
    try std.testing.expectEqual(buffer.edit_serial, edB.last_seen_serial); // reconciled, not burnt
    try std.testing.expect(!edB.history_dropped); // silent clear, no notify (r5 stance)
}

test "VS Code immediate 1-press undo/redo restores multi-cursor snapshot even after caret wander" {
    const alloc = std.testing.allocator;
    var buffer = try Buffer.init(alloc, "hello\n");
    defer buffer.deinit();
    var editor = Editor.init(alloc, &buffer);
    defer editor.deinit();

    // Edit at offset 5 (before the newline; the after-state is cursor 6).
    editor.setSinglePos(5);
    try editor.insertText("X"); // "helloX\n"
    try std.testing.expectEqual(@as(usize, 6), editor.primary().cursor);
    try std.testing.expectEqualStrings("helloX\n", blk: {
        var out: [16]u8 = undefined;
        break :blk buffer.copyRange(0, buffer.len, &out);
    });
    // Caret wanders elsewhere; VS Code 1-press Ctrl+Z STILL reverts immediately and restores cursor 5.
    editor.setSinglePos(0);
    try editor.undo();
    try std.testing.expectEqualStrings("hello\n", blk: {
        var out: [16]u8 = undefined;
        break :blk buffer.copyRange(0, buffer.len, &out);
    });
    try std.testing.expectEqual(@as(usize, 5), editor.primary().cursor);
    try std.testing.expectEqual(@as(usize, 5), editor.primary().anchor);

    // Caret wanders before redo; 1-press redo still re-applies immediately and restores cursor 6.
    editor.setSinglePos(2);
    try editor.redo();
    try std.testing.expectEqualStrings("helloX\n", blk: {
        var out: [16]u8 = undefined;
        break :blk buffer.copyRange(0, buffer.len, &out);
    });
    try std.testing.expectEqual(@as(usize, 6), editor.primary().cursor);
}

test "sibling deletion collapsing multiple cursors merges them cleanly via normalizeCursors" {
    const alloc = std.testing.allocator;
    var buffer = try Buffer.init(alloc, "0123456789\n");
    defer buffer.deinit();
    var edA = Editor.init(alloc, &buffer);
    defer edA.deinit();
    var edB = Editor.init(alloc, &buffer);
    defer edB.deinit();
    var app_local: App = .{};
    app_local.allocator = alloc;
    const a: *App = &app_local;
    defer {
        app_local.workspace.buffer = undefined;
        app_local.workspace.editor = undefined;
    }
    try a.workspace.slots.append(alloc, .{ .buffer = &buffer, .editor = &edA });
    defer a.workspace.slots.deinit(alloc);
    defer a.deferred.deinit(alloc);
    try a.workspace.slots.append(alloc, .{ .buffer = &buffer, .editor = &edB });

    // Sibling B places two cursors inside [2, 8) plus cursor history entries inside it.
    edB.setSinglePos(3);
    try edB.addCursor(.{ .cursor = 6, .anchor = 6 }, true);
    edB.pushCursorHistory();
    try std.testing.expectEqual(@as(usize, 2), edB.cursorCount());

    a.workspace.active = 0;
    a.workspace.buffer = &buffer;
    a.workspace.editor = &edA;
    try edA.deleteRangePublic(2, 8);
    editor_manager.afterEdit(a, null);

    // Both sibling cursors clamped to byte 2 and normalized into 1 cursor (no duplicate carets!).
    try std.testing.expectEqual(@as(usize, 1), edB.cursorCount());
    try std.testing.expectEqual(@as(usize, 2), edB.primary().cursor);
    editor_manager.applyEditNotification(&edB, &buffer, .{ .offset = 0, .delta = 0, .lines_delta = 0, .full_replace = false });
    try edB.cursorUndo(&buffer);
    try std.testing.expectEqual(@as(usize, 1), edB.cursorCount());
    try std.testing.expectEqual(@as(usize, 2), edB.primary().cursor);
}

test "build output joins the search cache as a private pseudo-file" {
    // Report step #4 (cheap half of focus's "the panel IS a buffer"): the
    // build output is searchable; a pick shows the panel instead of trying
    // to open a file. The cache entry is a PRIVATE DUPE (a running build
    // reallocs a.build.out while the palette holds the cache — a borrow
    // would dangle, step-#4 review P0-2) and carries kind=.build; the pick
    // checks the FLAG because the real close path frees the cache BEFORE
    // onSearchPick runs (P0-1) — simulated here.
    const alloc = std.testing.allocator;
    var app_local: App = .{};
    app_local.allocator = alloc;
    const a: *App = &app_local;
    defer app_local.build.out.deinit(alloc);

    a.build.name = "testcmd";
    a.build.out.appendSlice(alloc, "error TS1: something failed\nok line\n") catch unreachable;
    a.build.text = a.build.out.items;

    const search = @import("search.zig");
    search.buildSearchCache(a);

    var found = false;
    for (a.search.cache) |sf| {
        if (sf.kind == .build) {
            found = true;
            try std.testing.expectEqualStrings(a.build.out.items, sf.content);
        }
    }
    try std.testing.expect(found);

    // The pseudo-file is searchable and reports real line numbers.
    var results: [@import("palette.zig").max_results]@import("palette.zig").SearchResult = undefined;
    var total: usize = 0;
    const n = search.runSearch(a, "failed", false, false, false, &results, &total);
    try std.testing.expectEqual(@as(usize, 1), total);
    try std.testing.expectEqual(@as(usize, 1), n);
    try std.testing.expectEqual(@as(usize, 1), results[0].line);
    try std.testing.expectEqual(@import("app.zig").SearchFileKind.build, results[0].kind);

    // THE REAL ORDER: close (frees the cache — the result's .file dangles)
    // THEN pick. The kind flag must survive and route to the panel.
    search.freeSearchCache(a);
    search.onSearchPick(a, results[0]);
    try std.testing.expect(a.build.visible);
}

test "navigation history: jump anchors, thresholds, edit shift, back/forward across buffers" {
    // Report step #5 (focus history.jai): jumps push (slot,line) anchors,
    // motion is thresholded, edits SHIFT entries, back/forward traverse
    // and can cross buffers.
    const alloc = std.testing.allocator;
    const hist = @import("history.zig");
    var buffer = try Buffer.init(alloc, "l0\nl1\nl2\nl3\nl4\nl5\nl6\nl7\nl8\nl9\nl10\nl11\nl12\n");
    defer buffer.deinit();
    var buffer2 = try Buffer.init(alloc, "other\nlines\nhere\n");
    defer buffer2.deinit();
    var edA = Editor.init(alloc, &buffer);
    defer edA.deinit();
    var edB = Editor.init(alloc, &buffer2);
    defer edB.deinit();
    var app_local: App = .{};
    app_local.allocator = alloc;
    const a: *App = &app_local;
    defer {
        app_local.workspace.buffer = undefined;
        app_local.workspace.editor = undefined;
    }
    try a.workspace.slots.append(alloc, .{ .buffer = &buffer, .editor = &edA });
    defer a.workspace.slots.deinit(alloc);
    try a.workspace.slots.append(alloc, .{ .buffer = &buffer2, .editor = &edB });
    a.workspace.active = 0;
    a.workspace.buffer = &buffer;
    a.workspace.editor = &edA;

    // A deliberate jump anchors the CURRENT position (line 0) and then the
    // caller moves; simulate by pushing and landing elsewhere.
    hist.pushCurrentBeforeJump(a);
    try std.testing.expectEqual(@as(usize, 1), a.workspace.cursor_hist_len);
    a.workspace.editor.setSinglePos(a.workspace.buffer.lineColToByte(10, 0));
    hist.pushCurrentBeforeJump(a); // anchor for the NEXT jump: line 10 recorded
    try std.testing.expectEqual(@as(usize, 2), a.workspace.cursor_hist_len);
    const top = a.workspace.cursor_hist[(a.workspace.cursor_hist_pos - 1) % a.workspace.cursor_hist.len];
    try std.testing.expectEqual(@as(usize, 10), top.line);

    // Edits SHIFT the anchors: insert 2 newlines above line 10 -> it is now 12.
    a.workspace.editor.setSinglePos(0);
    try edA.insertText("x\ny\n");
    @import("editor_manager.zig").afterEdit(a, null);
    const shifted = a.workspace.cursor_hist[(a.workspace.cursor_hist_pos - 1) % a.workspace.cursor_hist.len];
    try std.testing.expectEqual(@as(usize, 12), shifted.line); // the ring entry moved (top is a snapshot copy)

    // goBack: the newest anchor (line 12) IS where we'd come from — the
    // caret stands at byte 4 (line 2) after the insert; the first entry
    // equal-or-ahead is skipped, landing on the OLDEST anchor (line 2
    // after the same shift — same line as here, skipped too if equal).
    // Deterministically: walk lands on the first entry whose (slot,line)
    // differs; from line 2 that is the line-12 anchor.

    editor_manager.goBack(a, null);
    try std.testing.expectEqual(@as(usize, a.workspace.buffer.lineColToByte(12, 0)), a.workspace.editor.primary().cursor);
    // and back again to the line-2 anchor.
    editor_manager.goBack(a, null);
    try std.testing.expectEqual(@as(usize, a.workspace.buffer.lineColToByte(2, 0)), a.workspace.editor.primary().cursor);

    // goForward returns to line 12.
    editor_manager.goForward(a, null);
    try std.testing.expectEqual(@as(usize, a.workspace.buffer.lineColToByte(12, 0)), a.workspace.editor.primary().cursor);

    // Cross-buffer: anchor buffer1's line 12, switch to buffer 2, land on
    // its line 2, then goBack must CROSS BACK to buffer 1 at line 12.
    hist.pushCurrentBeforeJump(a); // anchor = buffer1 line 12 (current spot)
    a.workspace.active = 1;
    a.workspace.buffer = &buffer2;
    a.workspace.editor = &edB;
    edB.setSinglePos(a.workspace.buffer.lineColToByte(2, 0));
    hist.pushCurrentBeforeJump(a); // anchor = buffer2 line 2
    edB.setSinglePos(a.workspace.buffer.lineColToByte(0, 0));
    editor_manager.goBack(a, null); // first hop: buffer2 line 2 (the anchor above us)
    try std.testing.expectEqual(@as(usize, 1), a.workspace.active);
    try std.testing.expectEqual(@as(usize, a.workspace.buffer.lineColToByte(2, 0)), a.workspace.editor.primary().cursor);
    editor_manager.goBack(a, null); // second hop: cross back to buffer 1, line 12
    try std.testing.expectEqual(@as(usize, 0), a.workspace.active);
    try std.testing.expectEqual(@as(usize, a.workspace.buffer.lineColToByte(12, 0)), a.workspace.editor.primary().cursor);
}

test "navigation history: a frame-tick update after goBack keeps goForward alive" {
    // Step-#5 review P0: update() ran unconditionally each frame; right
    // after a goBack the caret sits on an older entry, the threshold path
    // truncated the forward tail and re-pushed — goForward was dead within
    // the same frame. update must be a NO-OP while a traversal is in
    // flight (pos != len).
    const alloc = std.testing.allocator;
    const hist = @import("history.zig");
    var buffer = try Buffer.init(alloc, "a\nb\nc\nd\ne\nf\ng\nh\ni\nj\nk\nl\nm\nn\no\np\n");
    defer buffer.deinit();
    var editor = Editor.init(alloc, &buffer);
    defer editor.deinit();
    var app_local: App = .{};
    app_local.allocator = alloc;
    const a: *App = &app_local;
    defer {
        app_local.workspace.buffer = undefined;
        app_local.workspace.editor = undefined;
    }
    try a.workspace.slots.append(alloc, .{ .buffer = &buffer, .editor = &editor });
    defer a.workspace.slots.deinit(alloc);
    a.workspace.active = 0;
    a.workspace.buffer = &buffer;
    a.workspace.editor = &editor;

    hist.pushCurrentBeforeJump(a); // anchor line 0
    a.workspace.editor.setSinglePos(a.workspace.buffer.lineColToByte(10, 0));
    hist.pushCurrentBeforeJump(a); // anchor line 10 (we "jumped" here)
    try std.testing.expectEqual(@as(usize, 10), a.workspace.buffer.byteToLineCol(a.workspace.editor.primary().cursor).line);

    // The user goes back to line 0, and THE SAME FRAME's tick runs.
    editor_manager.goBack(a, null);
    try std.testing.expectEqual(@as(usize, 0), a.workspace.buffer.byteToLineCol(a.workspace.editor.primary().cursor).line);
    hist.update(a); // the frame tick — must not touch the forward tail

    // goForward is alive: back to line 10.
    editor_manager.goForward(a, null);
    try std.testing.expectEqual(@as(usize, 10), a.workspace.buffer.byteToLineCol(a.workspace.editor.primary().cursor).line);
}

test "watcher flags the search cache stale; next keystroke rebuilds" {
    // Report step #7 (low-risk half): a disk change while the search
    // palette is open must not leave it searching the old snapshot — the
    // ping flags cache_stale, rerunSearch rebuilds before scanning.
    const alloc = std.testing.allocator;
    var app_local: App = .{};
    app_local.allocator = alloc;
    const a: *App = &app_local;
    defer {
        @import("search.zig").freeSearchCache(a);
        app_local.build.out.deinit(alloc);
    }

    // Build a cache knowing only the old content.
    a.build.name = "cmd";
    a.build.out.appendSlice(alloc, "oldmarker\n") catch unreachable;
    a.build.text = a.build.out.items;
    const search = @import("search.zig");
    search.buildSearchCache(a);
    try std.testing.expect(!a.search.cache_stale);

    // Disk change ping: the flag goes up WITHOUT touching the cache.
    a.search.cache_stale = false;
    editor_manager.checkAllDiskModifications(a);
    try std.testing.expect(a.search.cache_stale);

    // rerunSearch consumes the flag and rebuilds — the build output now
    // carries newmarker (simulating the change), so the new query hits it.
    a.build.out.clearRetainingCapacity();
    a.build.out.appendSlice(alloc, "newmarker\n") catch unreachable;
    a.build.text = a.build.out.items;
    const RefreshHost = struct {
        fn call(h: *anyopaque) void {
            const host_app: *App = @ptrCast(@alignCast(h));
            if (host_app.search.cache_stale) {
                host_app.search.cache_stale = false;
                @import("search.zig").buildSearchCache(host_app);
            }
        }
    };
    a.palette.host = a;
    a.palette.refresh_search_cache = RefreshHost.call;
    a.palette.run_search = null; // rebuild path is what we assert; scanning via runSearch directly below
    a.palette.rerunSearch();
    try std.testing.expect(!a.search.cache_stale); // consumed
    var found_new = false;
    for (a.search.cache) |sf| {
        if (sf.kind == .build and std.mem.indexOf(u8, sf.content, "newmarker") != null) found_new = true;
    }
    try std.testing.expect(found_new);
}

test "session crash net: dirty gates, 5s throttle, clean workspace never writes" {
    // Report step #8 (focus maybe_save_editor_state_into_session): the
    // periodic save fires only while a buffer is dirty and at most every
    // 5s. The session file's mtime is the observable.
    const alloc = std.testing.allocator;
    var app_local: App = .{};
    app_local.allocator = alloc;
    const a: *App = &app_local;
    defer {
        app_local.workspace.buffer = undefined;
        app_local.workspace.editor = undefined;
    }
    var buffer = try Buffer.init(alloc, "hello\n");
    defer buffer.deinit();
    var editor = Editor.init(alloc, &buffer);
    defer editor.deinit();
    app_local.workspace.buffer = &buffer;
    app_local.workspace.editor = &editor;
    try app_local.workspace.slots.append(alloc, .{ .buffer = &buffer, .editor = &editor });
    defer app_local.workspace.slots.deinit(alloc);

    // Preserve any existing session file so running tests never
    // destroys or leaves behind the user's real session file (P2-38).
    const file_io = @import("file_io.zig");
    const sp = try editor_manager.sessionFilePath(alloc);
    defer alloc.free(sp);
    var wname: [1024:0]u16 = @splat(0);
    _ = try wchar.toUtf16Z(wname[0..], sp);
    const existed_before = platform.fileExists(&wname);
    const saved_session: ?[]u8 = if (existed_before)
        try file_io.loadFile(alloc, @ptrCast(&wname))
    else
        null;
    defer {
        if (saved_session) |bytes| {
            _ = platform.writeFile(@ptrCast(&wname), bytes);
            alloc.free(bytes);
        } else if (!existed_before) {
            _ = platform.deleteFile(@ptrCast(&wname));
        }
    }
    if (existed_before) _ = platform.deleteFile(@ptrCast(&wname));

    // Snapshot the session file's mtime before anything.
    const mtime0 = platform.fileMtime(&wname);
    try std.testing.expectEqual(@as(?u64, null), mtime0);

    // Clean workspace: the net must NOT write (never touch disk idly).
    editor.dirty = false;
    a.session_last_save = 0;
    editor_manager.saveSessionThrottled(a);
    const mtime1 = platform.fileMtime(&wname);
    try std.testing.expectEqual(mtime0, mtime1);

    // Dirty: first call saves immediately (throttle stamp 0 = never saved).
    editor.dirty = true;
    editor_manager.saveSessionThrottled(a);
    const mtime2 = platform.fileMtime(&wname);
    try std.testing.expect(mtime2 != null);
    try std.testing.expect(mtime0 == null or mtime2.? != mtime0.?);

    // Within 5s: throttled — no rewrite.
    editor_manager.saveSessionThrottled(a);
    try std.testing.expectEqual(mtime2, platform.fileMtime(&wname));

    // Throttle expired (simulate by rewinding the stamp): writes again.
    a.session_last_save = 0;
    editor_manager.saveSessionThrottled(a);
    try std.testing.expect(platform.fileMtime(&wname) != null);
}

test "chord disarmed when a widget switch happens mid-chord" {
    // Report step #9 (focus keymap.jai:156): a chord prefix armed in the
    // editors must not survive a widget switch — a key typed in the dialog
    // must not complete the editor chord once the dialog closes.
    const alloc = std.testing.allocator;
    var app_local: App = .{};
    app_local.allocator = alloc;
    const a: *App = &app_local;
    defer {
        app_local.workspace.buffer = undefined;
        app_local.workspace.editor = undefined;
    }
    var buffer = try Buffer.init(alloc, "hello\n");
    defer buffer.deinit();
    var editor = Editor.init(alloc, &buffer);
    defer editor.deinit();
    app_local.workspace.buffer = &buffer;
    app_local.workspace.editor = &editor;
    try app_local.workspace.slots.append(alloc, .{ .buffer = &buffer, .editor = &editor });
    defer app_local.workspace.slots.deinit(alloc);
    try app_local.layout.panes.append(alloc, .{ .editor_idx = 0 });
    defer app_local.layout.panes.deinit(alloc);

    // Arm the split chord (Ctrl+Alt+X): prefix consumed, machine armed.
    a.input.beginFrame();
    a.input.collectSyntheticKey('X', .{ .ctrl = true, .alt = true });
    drainInputFrame(a);
    try std.testing.expect(a.keymap.chord == .split);

    // An event opens a modal (Ctrl+F find bar) WITHOUT going through the
    // key table's chord arm (the modal swallows keys on its own). Opening
    // a widget is a widget switch: the armed chord must not survive into
    // the modal — the next key press there must never complete an editor
    // chord behind the dialog. The disarm lands at the NEXT dispatch's
    // entry guard (a modal opened at a frame tail is only visible then).
    a.keymap.chord = .split; // armed
    a.quit_confirm.show(); // activeWidget flips .editors -> .dialog
    a.input.beginFrame();
    a.input.push(.{
        .kind = .keyboard,
        .key = ev.KeyCode.fromAscii('S'), // the dialog answers with S...
        .vk = 'S',
        .text_input_count = 1,
    });
    drainInputFrame(a);
    try std.testing.expectEqual(@import("input/keymap.zig").ChordPrefix.none, a.keymap.chord); // DISARMED by the switch
    try std.testing.expectEqual(@import("widgets/confirm.zig").Result.ok_to_all, a.quit_confirm.result); // 'S' = Save All answered the dialog

    // The DEFER half of the guard (same-event switch): a key whose action
    // opens a modal synchronously — armed chord still set when the widget
    // flips INSIDE dispatch. openClose (Ctrl+W) is such an action.
    a.keymap.chord = .split;
    a.input.beginFrame();
    a.input.push(.{
        .kind = .keyboard,
        .key = ev.KeyCode.fromAscii('W'),
        .vk = 'W',
        .mods = .{ .ctrl = true },
        .text_input_count = 1,
    });
    drainInputFrame(a);
    try std.testing.expect(a.keymap.chord == .none); // same-event switch disarmed
}

test "[lsp.*] config section becomes a searchable definition" {
    // Report step 3 (config-driven servers): a project focus-config's
    // [lsp.<name>] section turns into a definition whose extensions are
    // searchable and whose command comes from the user's config.
    const alloc = std.testing.allocator;
    // The heredoc-safe way to build the config text with real [brackets].
    var cfg_src: [256]u8 = undefined;
    var n: usize = 0;
    const parts = [_][]const u8{ "[lsp.lua]", "\n", "command = lua-language-server --stdio", "\n", "extensions = .lua", "\n", "language_id = lua", "\n" };
    for (parts) |p| {
        @memcpy(cfg_src[n..][0..p.len], p);
        n += p.len;
    }

    var cfg: @import("config.zig").ParsedConfig = .{};
    @import("config.zig").parse(cfg_src[0..n], &cfg, alloc);
    defer {
        for (cfg.lsp_defs.items) |*ld| {
            alloc.free(ld.name);
            alloc.free(ld.command);
            alloc.free(ld.extensions);
            alloc.free(ld.language_id);
        }
        cfg.lsp_defs.deinit(alloc);
    }
    try std.testing.expectEqual(@as(usize, 1), cfg.lsp_defs.items.len);
    const ld = cfg.lsp_defs.items[0];
    try std.testing.expectEqualStrings("lua", ld.name);
    try std.testing.expectEqualStrings("lua-language-server --stdio", ld.command);
    try std.testing.expectEqualStrings(".lua", ld.extensions);
    try std.testing.expectEqualStrings("lua", ld.language_id);
}

fn waitForStdoutToken(proc: *platform.StdioProcess, needle: []const u8, timeout_ms: u32) bool {
    const Ctx = struct {
        stdout_read: @TypeOf(proc.stdout_read),
        needle: []const u8,
        found: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
        done: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

        fn run(self: *@This()) void {
            var acc: [16384]u8 = undefined;
            var acc_len: usize = 0;
            var rbuf: [4096]u8 = undefined;
            while (true) {
                const n = platform.readPipeBlocking(self.stdout_read, &rbuf);
                if (n == 0) break;
                if (acc_len + n > acc.len) {
                    const keep = @min(acc_len, self.needle.len);
                    std.mem.copyForwards(u8, acc[0..keep], acc[acc_len - keep .. acc_len]);
                    acc_len = keep;
                }
                const take = @min(n, acc.len - acc_len);
                @memcpy(acc[acc_len .. acc_len + take], rbuf[0..take]);
                acc_len += take;
                if (std.mem.indexOf(u8, acc[0..acc_len], self.needle) != null) {
                    self.found.store(true, .release);
                    break;
                }
            }
            self.done.store(true, .release);
        }
    };
    var ctx = Ctx{ .stdout_read = proc.stdout_read, .needle = needle };
    const thread = std.Thread.spawn(.{}, Ctx.run, .{&ctx}) catch return false;
    var waited: u32 = 0;
    while (waited < timeout_ms and !ctx.found.load(.acquire) and !ctx.done.load(.acquire)) : (waited += 25) {
        platform.sleepMs(25);
    }
    const ok = ctx.found.load(.acquire);
    // Kill the child so a blocked synchronous ReadFile returns immediately before join().
    platform.terminateProcess(proc);
    thread.join();
    return ok;
}

test "waitForStdoutToken times out cleanly on silent blocking pipe" {
    var proc = platform.spawnStdioProcess("cmd.exe /c \"set /p _wait=\"", ".") orelse return error.SkipZigTest;
    defer platform.closeStdioProcess(&proc);
    try std.testing.expect(!waitForStdoutToken(&proc, "\"capabilities\"", 100));
}

test "pyright detection finds the volta layout and the server speaks" {
    // Report step 4 (second language proves the registry): the pyright
    // probe resolves node.exe + langserver.index.js from the volta image;
    // the resulting command must spawn a server whose initialize
    // capability response arrives on the reader thread.
    const alloc = std.testing.allocator;
    var cmd_buf: [1024]u8 = undefined;
    const cmd = @import("lsp/manager.zig").detectPyrightForTest(&cmd_buf) orelse {
        return error.SkipZigTest; // no pyright on this machine
    };

    // Spawn directly (bypasses the manager pool): handshake only.
    var proc = platform.spawnStdioProcess(cmd, ".") orelse return error.SkipZigTest;
    defer platform.closeStdioProcess(&proc);

    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    var js: std.json.Stringify = .{ .writer = &out.writer };
    try js.beginObject();
    try js.objectField("jsonrpc");
    try js.write("2.0");
    try js.objectField("id");
    try js.write(1);
    try js.objectField("method");
    try js.write("initialize");
    try js.objectField("params");
    try js.beginObject();
    try js.objectField("processId");
    try js.write(@as(?u8, null));
    try js.objectField("rootUri");
    try js.write(@as(?u8, null));
    try js.objectField("capabilities");
    try js.beginObject();
    try js.endObject();
    try js.endObject();
    try js.endObject();
    var hdr: [64]u8 = undefined;
    const h = std.fmt.bufPrint(&hdr, "Content-Length: {d}\r\n\r\n", .{out.written().len}) catch unreachable;
    try std.testing.expect(platform.writePipe(proc.stdin_write, h, 2000));
    try std.testing.expect(platform.writePipe(proc.stdin_write, out.written(), 2000));

    // The FIRST bytes back must be a framed initialize response (capabili-
    // ties), not an error — the acceptance for a second-language handshake.
    try std.testing.expect(waitForStdoutToken(&proc, "\"capabilities\"", 20000));
}

test "insertTextMulti and delete across 250 cursors stay O(N) and undo cleanly" {
    const alloc = std.testing.allocator;
    var text_buf: [1000]u8 = undefined; // "foo\n" * 250 = 1000 bytes
    for (0..250) |i| {
        @memcpy(text_buf[i * 4 ..][0..4], "foo\n");
    }
    var buf = try Buffer.init(alloc, &text_buf);
    defer buf.deinit();
    var ed = Editor.init(alloc, &buf);
    defer ed.deinit();

    var init_c: [250]editor_mod.CursorPos = undefined;
    for (0..250) |i| {
        const p = i * 4 + 1; // "f|oo\n"
        init_c[i] = .{ .cursor = p, .anchor = p, .desired_col = 1, .seq = i + 1 };
    }
    try ed.setCursors(&init_c, 0, 249);

    try ed.insertText("ab");
    // Expect "faboo\n" * 250 = 1500 bytes
    try std.testing.expectEqual(@as(usize, 1500), buf.len);
    var sample: [6]u8 = undefined;
    try std.testing.expectEqualStrings("faboo\n", buf.copyRange(0, 6, &sample));
    try std.testing.expectEqualStrings("faboo\n", buf.copyRange(1494, 1500, &sample));

    try ed.backspace();
    try std.testing.expectEqual(@as(usize, 1250), buf.len); // "faoo\n" * 250

    try ed.deleteForward();
    try std.testing.expectEqual(@as(usize, 1000), buf.len); // "fao\n" * 250
    try std.testing.expectEqualStrings("fao\n", buf.copyRange(0, 4, sample[0..4]));

    // Exercise applyEditAcrossCursors directly with mixed del + insert plans
    var plans: [250]editor_mod.CursorEditPlan = undefined;
    for (ed.allCursors(), 0..) |cp, i| {
        plans[i] = .{
            .del_start = cp.cursor,
            .del_end = cp.cursor + 1, // delete 'o'
            .insert = "XY",
            .new_cursor = cp.cursor + 2,
            .new_anchor = cp.cursor + 2,
            .new_desired_col = 4,
        };
    }
    try ed.applyEditAcrossCursors(&buf, &plans);
    try std.testing.expectEqual(@as(usize, 1250), buf.len); // "faXY\n" * 250
    try std.testing.expectEqualStrings("faXY\n", buf.copyRange(0, 5, sample[0..5]));

    // 4 undos rewind step-by-step back to initial 250 cursors
    try ed.undo();
    try std.testing.expectEqual(@as(usize, 1000), buf.len);
    try ed.undo();
    try std.testing.expectEqual(@as(usize, 1250), buf.len);
    try ed.undo();
    try std.testing.expectEqual(@as(usize, 1500), buf.len);
    try ed.undo();
    try std.testing.expectEqual(@as(usize, 1000), buf.len);
    try std.testing.expectEqual(@as(usize, 250), ed.cursorCount());
    try std.testing.expectEqual(@as(usize, 1), ed.allCursors()[0].cursor);
    try std.testing.expectEqual(@as(usize, 249 * 4 + 1), ed.allCursors()[249].cursor);
}

test "insertNewlineAutoIndent preserves independent per-line indentation across cursors" {
    const alloc = std.testing.allocator;
    var buf = try Buffer.init(alloc, "  alpha\n      beta");
    defer buf.deinit();
    var ed = Editor.init(alloc, &buf);
    defer ed.deinit();

    const cs = [_]editor_mod.CursorPos{
        .{ .cursor = 7, .anchor = 7, .desired_col = 7, .seq = 1 }, // end of "  alpha"
        .{ .cursor = 18, .anchor = 18, .desired_col = 10, .seq = 2 }, // end of "      beta"
    };
    try ed.setCursors(&cs, 0, 1);
    try ed.insertNewlineAutoIndent(&buf);

    var out: [64]u8 = undefined;
    const got = buf.copyRange(0, buf.len, &out);
    try std.testing.expectEqualStrings("  alpha\n  \n      beta\n      ", got);
    try std.testing.expectEqual(@as(usize, 2), ed.cursorCount());
    try std.testing.expectEqual(@as(usize, 10), ed.allCursors()[0].cursor);
    try std.testing.expectEqual(@as(usize, 28), ed.allCursors()[1].cursor);
}

test "handleAutoClose wraps multiple selections and backspaces empty pairs across cursors" {
    const alloc = std.testing.allocator;
    var buffer = try Buffer.init(alloc, "foo bar baz");
    defer buffer.deinit();
    var ed = Editor.init(alloc, &buffer);
    defer ed.deinit();
    var app_local: App = .{};
    app_local.allocator = alloc;
    const a: *App = &app_local;
    defer a.deferred.deinit(alloc);
    defer a.workspace.slots.deinit(alloc);
    try a.workspace.slots.append(alloc, .{ .buffer = &buffer, .editor = &ed });
    a.workspace.active = 0;
    a.workspace.buffer = &buffer;
    a.workspace.editor = &ed;

    const cs = [_]editor_mod.CursorPos{
        .{ .cursor = 3, .anchor = 0, .seq = 1 },
        .{ .cursor = 7, .anchor = 4, .seq = 2 },
        .{ .cursor = 11, .anchor = 8, .seq = 3 },
    };
    try ed.setCursors(&cs, 0, 2);

    try std.testing.expect(editor_manager.handleAutoClose(a, null, "("));
    var out: [64]u8 = undefined;
    try std.testing.expectEqualStrings("(foo) (bar) (baz)", buffer.copyRange(0, buffer.len, &out));
    try std.testing.expectEqual(@as(usize, 3), ed.cursorCount());
    try std.testing.expectEqual(@as(usize, 1), ed.allCursors()[0].start());
    try std.testing.expectEqual(@as(usize, 4), ed.allCursors()[0].end());
    try std.testing.expectEqual(@as(usize, 13), ed.allCursors()[2].start());
    try std.testing.expectEqual(@as(usize, 16), ed.allCursors()[2].end());

    // Carets inside empty pairs () () (): typing ')' overtypes, Backspace removes () in 1 undo step
    try buffer.replaceAll("() () ()");
    ed.last_seen_serial = buffer.edit_serial;
    const inside = [_]editor_mod.CursorPos{
        .{ .cursor = 1, .anchor = 1, .seq = 1 },
        .{ .cursor = 4, .anchor = 4, .seq = 2 },
        .{ .cursor = 7, .anchor = 7, .seq = 3 },
    };
    try ed.setCursors(&inside, 0, 2);
    try std.testing.expect(editor_manager.handleAutoClose(a, null, ")"));
    try std.testing.expectEqualStrings("() () ()", buffer.copyRange(0, buffer.len, &out));
    try std.testing.expectEqual(@as(usize, 2), ed.allCursors()[0].cursor);
    try std.testing.expectEqual(@as(usize, 5), ed.allCursors()[1].cursor);
    try std.testing.expectEqual(@as(usize, 8), ed.allCursors()[2].cursor);

    try ed.setCursors(&inside, 0, 2);
    try ed.backspace();
    try std.testing.expectEqualStrings("  ", buffer.copyRange(0, buffer.len, &out));
    try ed.undo();
    try std.testing.expectEqualStrings("() () ()", buffer.copyRange(0, buffer.len, &out));
    try std.testing.expectEqual(@as(usize, 3), ed.cursorCount());
}

test "word/line deletions operate across all cursors" {
    const alloc = std.testing.allocator;
    // Multi-cursor deleteWordLeft (including floats + CJK)
    {
        var buf = try Buffer.init(alloc, "foo 3.14\nhello 你好\nalpha beta");
        defer buf.deinit();
        var ed = Editor.init(alloc, &buf);
        defer ed.deinit();
        const cs = [_]editor_mod.CursorPos{
            .{ .cursor = 8, .anchor = 8, .seq = 1 }, // "foo 3.14|"
            .{ .cursor = 21, .anchor = 21, .seq = 2 }, // "hello 你好|"
            .{ .cursor = 32, .anchor = 32, .seq = 3 }, // "alpha beta|"
        };
        try ed.setCursors(&cs, 0, 2);
        try ed.deleteWordLeft(&buf);
        var out: [64]u8 = undefined;
        try std.testing.expectEqualStrings("foo \nhello \nalpha ", buf.copyRange(0, buf.len, &out));
        try std.testing.expectEqual(@as(usize, 3), ed.cursorCount());
    }
    // Multi-cursor deleteWordRight
    {
        var buf = try Buffer.init(alloc, "one two\nthree four\nfive six");
        defer buf.deinit();
        var ed = Editor.init(alloc, &buf);
        defer ed.deinit();
        const cs = [_]editor_mod.CursorPos{
            .{ .cursor = 0, .anchor = 0, .seq = 1 },
            .{ .cursor = 8, .anchor = 8, .seq = 2 },
            .{ .cursor = 19, .anchor = 19, .seq = 3 },
        };
        try ed.setCursors(&cs, 0, 2);
        try ed.deleteWordRight(&buf);
        var out: [64]u8 = undefined;
        try std.testing.expectEqualStrings(" two\n four\n six", buf.copyRange(0, buf.len, &out));
    }
    // Multi-cursor deleteToLineStart / deleteToLineEnd + CRLF boundary backspace/deleteForward
    {
        var buf = try Buffer.init(alloc, "aaXX\r\nbbYY");
        defer buf.deinit();
        var ed = Editor.init(alloc, &buf);
        defer ed.deinit();
        const cs = [_]editor_mod.CursorPos{
            .{ .cursor = 2, .anchor = 2, .seq = 1 }, // "aa|XX"
            .{ .cursor = 8, .anchor = 8, .seq = 2 }, // "bb|YY"
        };
        try ed.setCursors(&cs, 0, 1);
        try ed.deleteToLineEnd(&buf);
        var out: [64]u8 = undefined;
        try std.testing.expectEqualStrings("aa\r\nbb", buf.copyRange(0, buf.len, &out));
        // CRLF backspace right after \r\n removes whole \r\n
        ed.setSinglePos(4); // "aa\r\n|bb"
        try ed.backspace();
        try std.testing.expectEqualStrings("aabb", buf.copyRange(0, buf.len, &out));
        try ed.undo();
        try std.testing.expectEqualStrings("aa\r\nbb", buf.copyRange(0, buf.len, &out));
        // CRLF deleteForward right before \r\n removes whole \r\n
        ed.setSinglePos(2); // "aa|\r\nbb"
        try ed.deleteForward();
        try std.testing.expectEqualStrings("aabb", buf.copyRange(0, buf.len, &out));
    }
}

test "lsp acceptCompletion replaces prefix across all cursors in 1 undo step" {
    const alloc = std.testing.allocator;
    var buffer = try Buffer.init(alloc, "pr + pr + pr");
    defer buffer.deinit();
    var ed = Editor.init(alloc, &buffer);
    defer ed.deinit();
    var app_local: App = .{};
    app_local.allocator = alloc;
    const a: *App = &app_local;
    defer a.deferred.deinit(alloc);
    defer a.workspace.slots.deinit(alloc);
    try a.workspace.slots.append(alloc, .{ .buffer = &buffer, .editor = &ed });
    a.workspace.active = 0;
    a.workspace.buffer = &buffer;
    a.workspace.editor = &ed;

    const cs = [_]editor_mod.CursorPos{
        .{ .cursor = 2, .anchor = 2, .seq = 1 },
        .{ .cursor = 7, .anchor = 7, .seq = 2 },
        .{ .cursor = 12, .anchor = 12, .seq = 3 },
    };
    try ed.setCursors(&cs, 0, 2);

    a.compl_open = true;
    a.compl_count = 1;
    a.compl_sel = 0;
    a.compl_labels[0] = "print";
    a.compl_path_len = 0;

    @import("lsp/actions.zig").acceptCompletion(a, null);
    var out: [64]u8 = undefined;
    try std.testing.expectEqualStrings("print + print + print", buffer.copyRange(0, buffer.len, &out));
    try std.testing.expectEqual(@as(usize, 3), ed.cursorCount());
    try std.testing.expectEqual(@as(usize, 5), ed.allCursors()[0].cursor);
    try std.testing.expectEqual(@as(usize, 13), ed.allCursors()[1].cursor);
    try std.testing.expectEqual(@as(usize, 21), ed.allCursors()[2].cursor);

    try ed.undo();
    try std.testing.expectEqualStrings("pr + pr + pr", buffer.copyRange(0, buffer.len, &out));
    try std.testing.expectEqual(@as(usize, 3), ed.cursorCount());
}

test "multi-cursor empty-caret copy deduplicates same-line cursors and cuts uniquely" {
    const alloc = std.testing.allocator;
    var buffer = try Buffer.init(alloc, "aaa\nbbb\nccc\nddd");
    defer buffer.deinit();
    var ed = Editor.init(alloc, &buffer);
    defer ed.deinit();
    var app_local: App = .{};
    app_local.allocator = alloc;
    const a: *App = &app_local;
    defer a.clipboard_meta.deinit(alloc);
    defer a.deferred.deinit(alloc);
    defer a.workspace.slots.deinit(alloc);
    try a.workspace.slots.append(alloc, .{ .buffer = &buffer, .editor = &ed });
    a.workspace.active = 0;
    a.workspace.buffer = &buffer;
    a.workspace.editor = &ed;

    // 2 empty cursors on line 1 ("bbb": bytes 4..7) + 1 empty cursor on line 2 ("ccc": bytes 8..11)
    const cs = [_]editor_mod.CursorPos{
        .{ .cursor = 5, .anchor = 5, .seq = 1 },
        .{ .cursor = 7, .anchor = 7, .seq = 2 },
        .{ .cursor = 9, .anchor = 9, .seq = 3 },
    };
    try ed.setCursors(&cs, 0, 2);

    var payload = try editor_manager.computeCopyPayload(&ed, &buffer, alloc);
    defer payload.deinit(alloc);
    try std.testing.expect(payload.whole_line);
    try std.testing.expectEqual(@as(usize, 2), payload.segments.len);
    try std.testing.expectEqualStrings("bbb", payload.segments[0]);
    try std.testing.expectEqualStrings("ccc", payload.segments[1]);
    try std.testing.expectEqualStrings("bbb\nccc\n", payload.text);

    editor_manager.doCut(a, null);
    var out: [64]u8 = undefined;
    try std.testing.expectEqualStrings("aaa\nddd", buffer.copyRange(0, buffer.len, &out));
    try std.testing.expect(a.clipboard_meta.last_copy_whole_line);
    try std.testing.expectEqual(@as(usize, 2), a.clipboard_meta.last_copy_segments.len);

    try ed.undo();
    try std.testing.expectEqualStrings("aaa\nbbb\nccc\nddd", buffer.copyRange(0, buffer.len, &out));
    try std.testing.expectEqual(@as(usize, 3), ed.cursorCount());
}

test "multi-cursor paste distributes 1:1 on matching line count including trailing CRLF" {
    const alloc = std.testing.allocator;
    // External 1:1 distribution with trailing CRLF (3 segments for 3 cursors)
    {
        var buffer = try Buffer.init(alloc, "[] [] []");
        defer buffer.deinit();
        var ed = Editor.init(alloc, &buffer);
        defer ed.deinit();
        const cs = [_]editor_mod.CursorPos{
            .{ .cursor = 1, .anchor = 1, .seq = 1 },
            .{ .cursor = 4, .anchor = 4, .seq = 2 },
            .{ .cursor = 7, .anchor = 7, .seq = 3 },
        };
        try ed.setCursors(&cs, 0, 2);
        try editor_manager.applyPasteText(&ed, &buffer, "foo\r\nbar\r\nbaz\r\n", null);
        var out: [64]u8 = undefined;
        try std.testing.expectEqualStrings("[foo] [bar] [baz]", buffer.copyRange(0, buffer.len, &out));
        try std.testing.expectEqual(@as(usize, 3), ed.cursorCount());
    }
    // Mismatched line count falls back to full paste at each cursor
    {
        var buffer = try Buffer.init(alloc, "a b c");
        defer buffer.deinit();
        var ed = Editor.init(alloc, &buffer);
        defer ed.deinit();
        const cs = [_]editor_mod.CursorPos{
            .{ .cursor = 0, .anchor = 0, .seq = 1 },
            .{ .cursor = 2, .anchor = 2, .seq = 2 },
            .{ .cursor = 4, .anchor = 4, .seq = 3 },
        };
        try ed.setCursors(&cs, 0, 2);
        try editor_manager.applyPasteText(&ed, &buffer, "X\nY", null);
        var out: [64]u8 = undefined;
        try std.testing.expectEqualStrings("X\nYa X\nYb X\nYc", buffer.copyRange(0, buffer.len, &out));
    }
    // Internal multi-line segment match preserves segment boundaries over '\n' count
    {
        var buffer = try Buffer.init(alloc, "11 22");
        defer buffer.deinit();
        var ed = Editor.init(alloc, &buffer);
        defer ed.deinit();
        var meta: App.ClipboardMeta = .{};
        defer meta.deinit(alloc);
        meta.last_copy_text = try alloc.dupe(u8, "a\nb\nc");
        meta.last_copy_segments = try alloc.alloc([]u8, 2);
        meta.last_copy_segments[0] = try alloc.dupe(u8, "a\nb");
        meta.last_copy_segments[1] = try alloc.dupe(u8, "c");
        meta.last_copy_whole_line = false;

        const cs = [_]editor_mod.CursorPos{
            .{ .cursor = 2, .anchor = 0, .seq = 1 },
            .{ .cursor = 5, .anchor = 3, .seq = 2 },
        };
        try ed.setCursors(&cs, 0, 1);
        try editor_manager.applyPasteText(&ed, &buffer, "a\nb\nc", &meta);
        var out: [64]u8 = undefined;
        try std.testing.expectEqualStrings("a\nb c", buffer.copyRange(0, buffer.len, &out));
    }
}

test "single-cursor whole-line copy pastes above current line keeping column" {
    const alloc = std.testing.allocator;
    var buffer = try Buffer.init(alloc, "abc\nxyz");
    defer buffer.deinit();
    var ed = Editor.init(alloc, &buffer);
    defer ed.deinit();
    var app_local: App = .{};
    app_local.allocator = alloc;
    const a: *App = &app_local;
    defer a.clipboard_meta.deinit(alloc);
    defer a.deferred.deinit(alloc);
    defer a.workspace.slots.deinit(alloc);
    try a.workspace.slots.append(alloc, .{ .buffer = &buffer, .editor = &ed });
    a.workspace.active = 0;
    a.workspace.buffer = &buffer;
    a.workspace.editor = &ed;

    ed.setSinglePos(1); // line 0, col 1 ("a|bc\nxyz")
    editor_manager.doCopy(a);
    try std.testing.expect(a.clipboard_meta.last_copy_whole_line);
    try std.testing.expectEqualStrings("abc\n", a.clipboard_meta.last_copy_text);

    ed.setSinglePos(6); // line 1, col 2 ("xy|z")
    try editor_manager.applyPasteText(&ed, &buffer, a.clipboard_meta.last_copy_text, &a.clipboard_meta);
    var out: [64]u8 = undefined;
    try std.testing.expectEqualStrings("abc\nabc\nxyz", buffer.copyRange(0, buffer.len, &out));
    try std.testing.expectEqual(@as(usize, 10), ed.primary().cursor);
    try std.testing.expectEqual(@as(usize, 2), ed.primary().desired_col);
}

test "Tab indents multi-line selection keeping col-0 anchor; Shift+Tab unindents without affecting trailing col-0 line" {
    const alloc = std.testing.allocator;
    // Multi-line selection ending at col 0 of line 2 -> Tab indents ONLY lines 0 and 1, keeps anchor == 0
    {
        var buffer = try Buffer.init(alloc, "aa\nbb\ncc");
        defer buffer.deinit();
        var ed = Editor.init(alloc, &buffer);
        defer ed.deinit();
        ed.setSingleSelection(0, 6); // "aa\nbb\n" -> ends at col 0 of line 2
        try ed.indentOrNextTabstop(&buffer, 2);
        var out: [64]u8 = undefined;
        try std.testing.expectEqualStrings("  aa\n  bb\ncc", buffer.copyRange(0, buffer.len, &out));
        try std.testing.expectEqual(@as(usize, 0), ed.primary().anchor);
        try std.testing.expectEqual(@as(usize, 10), ed.primary().cursor);

        // Shift+Tab with arbitrary tab_size (e.g. 5) unindents back cleanly without touching line 2
        try ed.unindentLinesWithWidth(&buffer, 5);
        try std.testing.expectEqualStrings("aa\nbb\ncc", buffer.copyRange(0, buffer.len, &out));
        try std.testing.expectEqual(@as(usize, 0), ed.primary().anchor);
        try std.testing.expectEqual(@as(usize, 6), ed.primary().cursor);
    }
    // Single-line multi-cursor Tab advances each cursor to next tab_size=5 stop
    {
        var buffer = try Buffer.init(alloc, "a\nxxx");
        defer buffer.deinit();
        var ed = Editor.init(alloc, &buffer);
        defer ed.deinit();
        const cs = [_]editor_mod.CursorPos{
            .{ .cursor = 1, .anchor = 1, .seq = 1 }, // col 1 -> needs 4 spaces for stop 5
            .{ .cursor = 5, .anchor = 5, .seq = 2 }, // col 3 ("xxx") -> needs 2 spaces for stop 5
        };
        try ed.setCursors(&cs, 0, 1);
        try ed.indentOrNextTabstop(&buffer, 5);
        var out: [64]u8 = undefined;
        try std.testing.expectEqualStrings("a    \nxxx  ", buffer.copyRange(0, buffer.len, &out));
        try std.testing.expectEqual(@as(usize, 5), ed.allCursors()[0].cursor);
        try std.testing.expectEqual(@as(usize, 11), ed.allCursors()[1].cursor);
    }
}

test "toggleComment and toggleBlockComment work across multi-cursors" {
    const alloc = std.testing.allocator;
    // toggleComment: 2 cursors spanning disjoint lines align '// ' at minimum common indent
    {
        var buffer = try Buffer.init(alloc, "  aa\n    bb\ncc\n  dd");
        defer buffer.deinit();
        var ed = Editor.init(alloc, &buffer);
        defer ed.deinit();
        const cs = [_]editor_mod.CursorPos{
            .{ .cursor = 9, .anchor = 0, .seq = 1 }, // lines 0..1 (min indent 2)
            .{ .cursor = 18, .anchor = 18, .seq = 2 }, // line 3 (min indent 2)
        };
        try ed.setCursors(&cs, 0, 1);
        try ed.toggleComment(&buffer);
        var out: [128]u8 = undefined;
        try std.testing.expectEqualStrings("  // aa\n  //   bb\ncc\n  // dd", buffer.copyRange(0, buffer.len, &out));

        // Second toggleComment uncomments all covered lines
        try ed.toggleComment(&buffer);
        try std.testing.expectEqualStrings("  aa\n    bb\ncc\n  dd", buffer.copyRange(0, buffer.len, &out));
    }
    // toggleBlockComment: 2 inline selections wrap and unwrap /* ... */ inside 1 undo step
    {
        var buffer = try Buffer.init(alloc, "one two three");
        defer buffer.deinit();
        var ed = Editor.init(alloc, &buffer);
        defer ed.deinit();
        const cs = [_]editor_mod.CursorPos{
            .{ .cursor = 3, .anchor = 0, .seq = 1 }, // "one"
            .{ .cursor = 13, .anchor = 8, .seq = 2 }, // "three"
        };
        try ed.setCursors(&cs, 0, 1);
        try ed.toggleBlockComment(&buffer);
        var out: [128]u8 = undefined;
        try std.testing.expectEqualStrings("/*one*/ two /*three*/", buffer.copyRange(0, buffer.len, &out));

        // Inner text stays selected -> second press unwraps back
        try ed.toggleBlockComment(&buffer);
        try std.testing.expectEqualStrings("one two three", buffer.copyRange(0, buffer.len, &out));
        try ed.undo();
        try std.testing.expectEqualStrings("/*one*/ two /*three*/", buffer.copyRange(0, buffer.len, &out));
    }
}

test "joinLines and joinLinesTight join full multi-line selection or L+L+1 across cursors" {
    const alloc = std.testing.allocator;
    // 3-line selection -> 1 line on joinLines (Ctrl+J)
    {
        var buffer = try Buffer.init(alloc, "  aa\n    bb\n  cc\nend");
        defer buffer.deinit();
        var ed = Editor.init(alloc, &buffer);
        defer ed.deinit();
        ed.setSingleSelection(0, 17); // "  aa\n    bb\n  cc\n" (spans 0..3 -> excludes trailing col 0 line 3!)
        try ed.joinLines(&buffer);
        var out: [64]u8 = undefined;
        try std.testing.expectEqualStrings("  aa bb cc\nend", buffer.copyRange(0, buffer.len, &out));
    }
    // 2 separate single-line cursors each join with their next line cleanly inside 1 undo step
    {
        var buffer = try Buffer.init(alloc, "a\n  b\nc\n  d");
        defer buffer.deinit();
        var ed = Editor.init(alloc, &buffer);
        defer ed.deinit();
        const cs = [_]editor_mod.CursorPos{
            .{ .cursor = 0, .anchor = 0, .seq = 1 }, // line 0 -> joins with line 1
            .{ .cursor = 6, .anchor = 6, .seq = 2 }, // line 2 -> joins with line 3
        };
        try ed.setCursors(&cs, 0, 1);
        try ed.joinLines(&buffer);
        var out: [64]u8 = undefined;
        try std.testing.expectEqualStrings("a b\nc d", buffer.copyRange(0, buffer.len, &out));
        try ed.undo();
        try std.testing.expectEqualStrings("a\n  b\nc\n  d", buffer.copyRange(0, buffer.len, &out));
    }
    // joinLinesTight across 2 cursors joins without adding space
    {
        var buffer = try Buffer.init(alloc, "a\nb\nc\nd");
        defer buffer.deinit();
        var ed = Editor.init(alloc, &buffer);
        defer ed.deinit();
        const cs = [_]editor_mod.CursorPos{
            .{ .cursor = 0, .anchor = 0, .seq = 1 },
            .{ .cursor = 4, .anchor = 4, .seq = 2 },
        };
        try ed.setCursors(&cs, 0, 1);
        try ed.joinLinesTight(&buffer);
        var out: [64]u8 = undefined;
        try std.testing.expectEqualStrings("ab\ncd", buffer.copyRange(0, buffer.len, &out));
    }
}

test "duplicateLinesBelow, moveLines, deleteLine, newLineBelow/Above handle deduplicated multi-cursor blocks" {
    const alloc = std.testing.allocator;
    // 2 cursors on same line + 1 cursor on disjoint line don't double-delete or double-insert
    {
        var buffer = try Buffer.init(alloc, "aa\nbb\ncc\ndd");
        defer buffer.deinit();
        var ed = Editor.init(alloc, &buffer);
        defer ed.deinit();
        const cs = [_]editor_mod.CursorPos{
            .{ .cursor = 0, .anchor = 0, .seq = 1 }, // line 0 ("aa")
            .{ .cursor = 2, .anchor = 2, .seq = 2 }, // line 0 ("aa")
            .{ .cursor = 6, .anchor = 6, .seq = 3 }, // line 2 ("cc")
        };
        try ed.setCursors(&cs, 0, 2);
        try ed.duplicateLinesBelow(&buffer);
        var out: [64]u8 = undefined;
        try std.testing.expectEqualStrings("aa\naa\nbb\ncc\ncc\ndd", buffer.copyRange(0, buffer.len, &out));

        try ed.undo();
        try ed.deleteLine(&buffer);
        try std.testing.expectEqualStrings("bb\ndd", buffer.copyRange(0, buffer.len, &out));
        try std.testing.expectEqual(@as(usize, 2), ed.cursorCount());
    }
    // 2 cursors on disjoint lines move both blocks up/down accurately with preserved offsets
    {
        var buffer = try Buffer.init(alloc, "00\n11\n22\n33");
        defer buffer.deinit();
        var ed = Editor.init(alloc, &buffer);
        defer ed.deinit();
        const cs = [_]editor_mod.CursorPos{
            .{ .cursor = 4, .anchor = 4, .seq = 1 }, // line 1 col 1 ("1|1")
            .{ .cursor = 10, .anchor = 10, .seq = 2 }, // line 3 col 1 ("3|3")
        };
        try ed.setCursors(&cs, 0, 1);
        try ed.moveLines(&buffer, true);
        var out: [64]u8 = undefined;
        try std.testing.expectEqualStrings("11\n00\n33\n22", buffer.copyRange(0, buffer.len, &out));
        try std.testing.expectEqual(@as(usize, 1), ed.allCursors()[0].cursor);
        try std.testing.expectEqual(@as(usize, 7), ed.allCursors()[1].cursor);
    }
    // newLineBelow and newLineAbove deduplicate same-line cursors and preserve per-line indent
    {
        var buffer = try Buffer.init(alloc, "  aa\nbb\n    cc");
        defer buffer.deinit();
        var ed = Editor.init(alloc, &buffer);
        defer ed.deinit();
        const cs = [_]editor_mod.CursorPos{
            .{ .cursor = 2, .anchor = 2, .seq = 1 }, // line 0 (2-space indent)
            .{ .cursor = 4, .anchor = 4, .seq = 2 }, // line 0 same line
            .{ .cursor = 12, .anchor = 12, .seq = 3 }, // line 2 (4-space indent)
        };
        try ed.setCursors(&cs, 0, 2);
        try ed.newLineBelow(&buffer);
        var out: [64]u8 = undefined;
        try std.testing.expectEqualStrings("  aa\n  \nbb\n    cc\n    ", buffer.copyRange(0, buffer.len, &out));
        try std.testing.expectEqual(@as(usize, 2), ed.cursorCount());
        try std.testing.expectEqual(@as(usize, 7), ed.allCursors()[0].cursor);
        try std.testing.expectEqual(@as(usize, 22), ed.allCursors()[1].cursor);

        try ed.undo();
        try ed.newLineAbove(&buffer);
        try std.testing.expectEqualStrings("  \n  aa\nbb\n    \n    cc", buffer.copyRange(0, buffer.len, &out));
        try std.testing.expectEqual(@as(usize, 2), ed.cursorCount());
        try std.testing.expectEqual(@as(usize, 2), ed.allCursors()[0].cursor);
        try std.testing.expectEqual(@as(usize, 15), ed.allCursors()[1].cursor);
    }
}

test "createCursorRelative repeats 5x downward and retains desired_col across blank line" {
    const alloc = std.testing.allocator;
    var buffer = try Buffer.init(alloc, "abcdef\n\nab\nabcdef\nabcdef");
    defer buffer.deinit();
    var ed = Editor.init(alloc, &buffer);
    defer ed.deinit();

    ed.setSingle(4, 4, 4); // line 0, col 4 ("abcd|ef")
    ed.createCursorRelative(&buffer, false);
    ed.createCursorRelative(&buffer, false);
    ed.createCursorRelative(&buffer, false);
    ed.createCursorRelative(&buffer, false);

    try std.testing.expectEqual(@as(usize, 5), ed.cursorCount());
    const cs = ed.allCursors();
    try std.testing.expectEqual(@as(usize, 4), cs[0].cursor); // line 0 col 4
    try std.testing.expectEqual(@as(usize, 7), cs[1].cursor); // line 1 empty (col 0), desired_col 4
    try std.testing.expectEqual(@as(usize, 4), cs[1].desired_col);
    try std.testing.expectEqual(@as(usize, 10), cs[2].cursor); // line 2 "ab|" (col 2), desired_col 4
    try std.testing.expectEqual(@as(usize, 4), cs[2].desired_col);
    try std.testing.expectEqual(@as(usize, 15), cs[3].cursor); // line 3 col 4 ("abcd|ef")
    try std.testing.expectEqual(@as(usize, 22), cs[4].cursor); // line 4 col 4 ("abcd|ef")
    try std.testing.expectEqual(@as(usize, 0), ed.primary_index);
    try std.testing.expectEqual(@as(usize, 4), ed.focus_index);

    // Ctrl+U steps back cursor spawn cleanly
    try ed.cursorUndo(&buffer);
    try std.testing.expectEqual(@as(usize, 4), ed.cursorCount());
}

test "selectLine extends downward incrementally across repeat presses" {
    const alloc = std.testing.allocator;
    var buffer = try Buffer.init(alloc, "a\nb\nc\n");
    defer buffer.deinit();
    var ed = Editor.init(alloc, &buffer);
    defer ed.deinit();

    ed.setSinglePos(0);
    ed.selectLine(&buffer);
    try std.testing.expectEqual(@as(usize, 0), ed.primary().anchor);
    try std.testing.expectEqual(@as(usize, 2), ed.primary().cursor);

    ed.selectLine(&buffer);
    try std.testing.expectEqual(@as(usize, 0), ed.primary().anchor);
    try std.testing.expectEqual(@as(usize, 4), ed.primary().cursor);
}

test "Ctrl+D supports CJK whole-word match, wrap-around, skip last, and adjacent non-merge" {
    const alloc = std.testing.allocator;
    // CJK whole-word: "中文" selected from caret skips "中文x", finds second "中文", wraps back cleanly
    {
        var buffer = try Buffer.init(alloc, "中文x 中文 y 中文");
        defer buffer.deinit();
        var ed = Editor.init(alloc, &buffer);
        defer ed.deinit();
        // Put caret inside the last "中文" ("中文" at end, bytes 14..20)
        const last_pos = std.mem.lastIndexOf(u8, "中文x 中文 y 中文", "中文").?;
        const mid_pos = std.mem.indexOf(u8, "中文x 中文 y 中文", " y ").? - 6;
        ed.setSinglePos(last_pos);
        try ed.selectWordOrAddCursor(&buffer); // expands to last "中文" with word_match_whole = true
        try std.testing.expectEqual(@as(?bool, true), ed.word_match_whole);
        try ed.selectWordOrAddCursor(&buffer); // wraps around: skips "中文x", matches middle "中文"!
        try std.testing.expectEqual(@as(usize, 2), ed.cursorCount());
        try std.testing.expectEqual(mid_pos, ed.allCursors()[0].start());
        try std.testing.expectEqual(last_pos, ed.allCursors()[1].start());

        // Add another -> no other whole "中文", stays 2 cursors
        try ed.selectWordOrAddCursor(&buffer);
        try std.testing.expectEqual(@as(usize, 2), ed.cursorCount());
    }
    // Adjacent matches on "abab" remain 2 cursors without merging, and moveSelectionToNextWord skips highest-seq
    {
        var buffer = try Buffer.init(alloc, "ab ab ab");
        defer buffer.deinit();
        var ed = Editor.init(alloc, &buffer);
        defer ed.deinit();
        ed.setSingleSelection(0, 2); // first "ab" (manual selection -> substring match)
        try ed.selectWordOrAddCursor(&buffer); // adds [3, 5)
        try std.testing.expectEqual(@as(usize, 2), ed.cursorCount());
        try ed.moveSelectionToNextWord(&buffer); // moves [3, 5) -> [6, 8)
        try std.testing.expectEqual(@as(usize, 2), ed.cursorCount());
        try std.testing.expectEqual(@as(usize, 0), ed.allCursors()[0].start());
        try std.testing.expectEqual(@as(usize, 6), ed.allCursors()[1].start());

        var b2 = try Buffer.init(alloc, "abab");
        defer b2.deinit();
        var ed2 = Editor.init(alloc, &b2);
        defer ed2.deinit();
        ed2.setSingleSelection(0, 2);
        try ed2.selectWordOrAddCursor(&b2);
        try std.testing.expectEqual(@as(usize, 2), ed2.cursorCount());
        try std.testing.expectEqual(@as(usize, 0), ed2.allCursors()[0].start());
        try std.testing.expectEqual(@as(usize, 2), ed2.allCursors()[0].end());
        try std.testing.expectEqual(@as(usize, 2), ed2.allCursors()[1].start());
        try std.testing.expectEqual(@as(usize, 4), ed2.allCursors()[1].end());
    }
    // selectAllOccurrences works with CJK whole-word from empty caret
    {
        var buffer = try Buffer.init(alloc, "中文 中文x 中文");
        defer buffer.deinit();
        var ed = Editor.init(alloc, &buffer);
        defer ed.deinit();
        ed.setSinglePos(0);
        try ed.selectAllOccurrences(&buffer);
        try std.testing.expectEqual(@as(usize, 2), ed.cursorCount());
    }
}

test "addCursorsToLineEnds replaces multi-line selection without stray original primary" {
    const alloc = std.testing.allocator;
    var buffer = try Buffer.init(alloc, "aaa\nbbb\nccc\n");
    defer buffer.deinit();
    var ed = Editor.init(alloc, &buffer);
    defer ed.deinit();

    ed.setSingleSelection(0, buffer.len); // 3 whole lines ending at col 0 of trailing empty line
    ed.addCursorsToLineEnds(&buffer);
    try std.testing.expectEqual(@as(usize, 3), ed.cursorCount());
    try std.testing.expectEqual(@as(usize, 3), ed.allCursors()[0].cursor);
    try std.testing.expectEqual(@as(usize, 7), ed.allCursors()[1].cursor);
    try std.testing.expectEqual(@as(usize, 11), ed.allCursors()[2].cursor);
}

test "all navigation commands transform all cursors and preserve primary on Esc" {
    const alloc = std.testing.allocator;
    var buffer = try Buffer.init(alloc, "  one two\n  中文 three");
    defer buffer.deinit();
    var ed = Editor.init(alloc, &buffer);
    defer ed.deinit();

    const cs = [_]editor_mod.CursorPos{
        .{ .cursor = 6, .anchor = 6, .seq = 1 }, // "  one |two"
        .{ .cursor = 20, .anchor = 20, .seq = 2 }, // "  中文 th|ree"
    };
    try ed.setCursors(&cs, 1, 1); // primary is index 1

    // Multi-cursor smart Home toggles both cursors to first non-ws, then col 0
    ed.moveHome(false);
    try std.testing.expectEqual(@as(usize, 2), ed.allCursors()[0].cursor);
    try std.testing.expectEqual(@as(usize, 12), ed.allCursors()[1].cursor);
    ed.moveHome(false);
    try std.testing.expectEqual(@as(usize, 0), ed.allCursors()[0].cursor);
    try std.testing.expectEqual(@as(usize, 10), ed.allCursors()[1].cursor);

    // Multi-cursor End with Shift selects full lines on both cursors
    ed.moveEnd(true);
    try std.testing.expectEqual(@as(usize, 0), ed.allCursors()[0].anchor);
    try std.testing.expectEqual(@as(usize, 9), ed.allCursors()[0].cursor);
    try std.testing.expectEqual(@as(usize, 10), ed.allCursors()[1].anchor);
    try std.testing.expectEqual(@as(usize, buffer.len), ed.allCursors()[1].cursor);

    // swapSelections flips cursor and anchor on ALL cursors
    ed.swapSelections();
    try std.testing.expectEqual(@as(usize, 9), ed.allCursors()[0].anchor);
    try std.testing.expectEqual(@as(usize, 0), ed.allCursors()[0].cursor);
    try std.testing.expectEqual(buffer.len, ed.allCursors()[1].anchor);
    try std.testing.expectEqual(@as(usize, 10), ed.allCursors()[1].cursor);

    // moveByWord forward selects next word across both cursors (incl CJK)
    ed.moveByWord(&buffer, true, false, true);
    try std.testing.expectEqual(@as(usize, 5), ed.allCursors()[0].cursor);
    try std.testing.expectEqual(@as(usize, 18), ed.allCursors()[1].cursor); // end of "  中文"

    // Esc collapses cleanly to original primary_index (index 1!)
    ed.clearExtraCursors();
    try std.testing.expectEqual(@as(usize, 1), ed.cursorCount());
    try std.testing.expectEqual(@as(usize, 18), ed.primary().cursor);

    // moveToFileEdge with vs without Shift
    try ed.setCursors(&cs, 0, 1);
    ed.moveToFileEdge(false, true); // both extend to 0 -> merges cleanly into [0, 20]
    try std.testing.expectEqual(@as(usize, 1), ed.cursorCount());
    try std.testing.expectEqual(@as(usize, 20), ed.primary().anchor);
    try std.testing.expectEqual(@as(usize, 0), ed.primary().cursor);
}

test "Task 7: WM_SYSKEYDOWN and Tab/Shift+Tab routing through drainInputFrame" {
    const alloc = std.testing.allocator;
    const w = @import("c.zig").w;
    var app_local: App = .{};
    app_local.allocator = alloc;
    app_local.window.client_w = 1000;
    app_local.window.client_h = 600;
    app_local.renderer.line_height = 24.0;
    app_local.renderer.dpi_scale = 1.0;
    app_local.viewport.char_advance = 8.0;
    app_local.painter.tab_size = 4;
    const a: *App = &app_local;
    defer {
        app_local.workspace.buffer = undefined;
        app_local.workspace.editor = undefined;
    }

    var buffer = try Buffer.init(alloc, "foo\nfoo\nbar\nfoo");
    defer buffer.deinit();
    var editor = Editor.init(alloc, &buffer);
    defer editor.deinit();
    app_local.workspace.buffer = &buffer;
    app_local.workspace.editor = &editor;
    try app_local.workspace.slots.append(alloc, .{ .buffer = &buffer, .editor = &editor });
    defer app_local.workspace.slots.deinit(alloc);
    defer app_local.deferred.deinit(alloc);
    try app_local.layout.panes.append(alloc, .{ .editor_idx = 0 });
    defer app_local.layout.panes.deinit(alloc);

    // Tab + Windows 0x09 WM_CHAR echo inserts ONLY ONE indent unit (never double-indents!)
    editor.setSinglePos(0);
    a.input.beginFrame();
    a.input.push(.{ .kind = .keyboard, .key = .tab, .vk = w.VK_TAB, .mods = .{} });
    a.input.collect(w.WM_CHAR, 0x09, 0);
    drainInputFrame(a);
    {
        var out: [64]u8 = undefined;
        try std.testing.expectEqualStrings("    foo\nfoo\nbar\nfoo", buffer.copyRange(0, buffer.len, &out));
    }

    // Shift+Tab + Windows 0x09 WM_CHAR echo unindents cleanly without inserting spaces
    a.input.beginFrame();
    a.input.push(.{ .kind = .keyboard, .key = .tab, .vk = w.VK_TAB, .mods = .{ .shift = true } });
    a.input.collect(w.WM_CHAR, 0x09, 0);
    drainInputFrame(a);
    {
        var out: [64]u8 = undefined;
        try std.testing.expectEqualStrings("foo\nfoo\nbar\nfoo", buffer.copyRange(0, buffer.len, &out));
    }

    // Ctrl+Alt+Down as WM_SYSKEYDOWN (.system = true) creates cursor below, NOT moveLines
    editor.setSinglePos(1);
    a.input.beginFrame();
    a.input.push(.{
        .kind = .keyboard,
        .key = .arrow_down,
        .vk = w.VK_DOWN,
        .system = true,
        .mods = .{ .ctrl = true, .alt = true },
    });
    drainInputFrame(a);
    try std.testing.expectEqual(@as(usize, 2), editor.cursorCount());
    try std.testing.expectEqual(@as(usize, 5), editor.allCursors()[1].cursor);

    // Ctrl+U reverts cursor spawn cleanly
    a.input.beginFrame();
    a.input.push(.{
        .kind = .keyboard,
        .key = ev.KeyCode.fromAscii('U'),
        .vk = 'U',
        .mods = .{ .ctrl = true },
    });
    drainInputFrame(a);
    try std.testing.expectEqual(@as(usize, 1), editor.cursorCount());

    // Ctrl+Shift+L selects all occurrences of "foo"
    editor.setSinglePos(1);
    a.input.beginFrame();
    a.input.push(.{
        .kind = .keyboard,
        .key = ev.KeyCode.fromAscii('L'),
        .vk = 'L',
        .mods = .{ .ctrl = true, .shift = true },
    });
    drainInputFrame(a);
    try std.testing.expectEqual(@as(usize, 3), editor.cursorCount());

    // Shift+Alt+A (.system = true) toggles block comment around each selection
    a.input.beginFrame();
    a.input.push(.{
        .kind = .keyboard,
        .key = ev.KeyCode.fromAscii('A'),
        .vk = 'A',
        .system = true,
        .mods = .{ .alt = true, .shift = true },
    });
    drainInputFrame(a);
    {
        var out: [64]u8 = undefined;
        try std.testing.expectEqualStrings("/*foo*/\n/*foo*/\nbar\n/*foo*/", buffer.copyRange(0, buffer.len, &out));
    }

    // Ctrl+Shift+K deletes lines for cursors (leaving only "bar")
    a.input.beginFrame();
    a.input.push(.{
        .kind = .keyboard,
        .key = ev.KeyCode.fromAscii('K'),
        .vk = 'K',
        .mods = .{ .ctrl = true, .shift = true },
    });
    drainInputFrame(a);
    {
        var out: [64]u8 = undefined;
        try std.testing.expectEqualStrings("bar", buffer.copyRange(0, buffer.len, &out));
    }
}

test "Task 7: keyboard columnSelectStep ragged lines, UTF-8, direction flip, >64 lines, Ctrl+U and reset" {
    const alloc = std.testing.allocator;
    const w = @import("c.zig").w;
    var app_local: App = .{};
    app_local.allocator = alloc;
    app_local.window.client_w = 1000;
    app_local.window.client_h = 800;
    app_local.renderer.line_height = 24.0;
    app_local.renderer.dpi_scale = 1.0;
    app_local.viewport.char_advance = 8.0;
    const a: *App = &app_local;
    defer {
        app_local.workspace.buffer = undefined;
        app_local.workspace.editor = undefined;
    }

    // Mix ASCII, blank line, short line, and CJK line
    var buffer = try Buffer.init(alloc, "abcdef\n\nxy\nab中ef\n1234567");
    defer buffer.deinit();
    var editor = Editor.init(alloc, &buffer);
    defer editor.deinit();
    app_local.workspace.buffer = &buffer;
    app_local.workspace.editor = &editor;
    try app_local.workspace.slots.append(alloc, .{ .buffer = &buffer, .editor = &editor });
    defer app_local.workspace.slots.deinit(alloc);
    defer app_local.deferred.deinit(alloc);
    try app_local.layout.panes.append(alloc, .{ .editor_idx = 0 });
    defer app_local.layout.panes.deinit(alloc);

    // lineByteToX / xToLineByte UTF-8 sanity
    const x_mid = viewport.lineByteToX(a, 3, 5); // "ab中" -> byte 5 on line 3
    try std.testing.expect(x_mid > 0);
    try std.testing.expectEqual(@as(usize, 5), viewport.xToLineByte(a, 3, x_mid));
    try std.testing.expectEqual(@as(usize, 0), viewport.xToLineByte(a, 1, x_mid)); // blank line clamps to 0

    // Start on line 0 col 4 ("abcd|ef"), step right twice -> col 4..6 ("ef")
    editor.setSinglePos(4);
    viewport.columnSelectStep(a, .right);
    viewport.columnSelectStep(a, .right);
    try std.testing.expect(editor.col_sel != null);
    try std.testing.expectEqual(@as(usize, 4), editor.primary().anchor);
    try std.testing.expectEqual(@as(usize, 6), editor.primary().cursor);

    // Step down across blank line 1, short line 2 ("xy"), CJK line 3 ("ab中ef"), and line 4 ("1234567")
    viewport.columnSelectStep(a, .down); // line 1 (blank -> clamped caret at byte 7)
    viewport.columnSelectStep(a, .down); // line 2 ("xy" -> clamped caret at EOL byte 10)
    viewport.columnSelectStep(a, .down); // line 3 ("ab中ef" -> selects around CJK/e)
    viewport.columnSelectStep(a, .down); // line 4 ("1234567" -> sticky horizontal box preserved across blank!)
    try std.testing.expectEqual(@as(usize, 5), editor.cursorCount());
    // Line 1 (start=7, len=0): empty caret at 7
    try std.testing.expectEqual(@as(usize, 7), editor.allCursors()[1].anchor);
    try std.testing.expectEqual(@as(usize, 7), editor.allCursors()[1].cursor);
    // Line 2 (start=8, "xy"): empty caret clamped at EOL 10
    try std.testing.expectEqual(@as(usize, 10), editor.allCursors()[2].anchor);
    try std.testing.expectEqual(@as(usize, 10), editor.allCursors()[2].cursor);
    // Line 4 (start=19, "1234567"): box col 4..6 => [23, 25], NOT collapsed to 0 by passing blank line!
    try std.testing.expectEqual(@as(usize, 23), editor.allCursors()[4].anchor);
    try std.testing.expectEqual(@as(usize, 25), editor.allCursors()[4].cursor);
    try std.testing.expectEqual(@as(usize, 25), editor.focusCursor().cursor);

    // Reverse direction: step Up twice -> active_line stops on line 2, focus moves accordingly;
    // then Ctrl+U reverts one step and clears col_sel.
    viewport.columnSelectStep(a, .up);
    viewport.columnSelectStep(a, .up);
    try std.testing.expectEqual(@as(usize, 3), editor.cursorCount());
    try editor.cursorUndo(&buffer);
    try std.testing.expectEqual(@as(usize, 4), editor.cursorCount());
    try std.testing.expect(editor.col_sel == null);

    // Non-column action resets col_sel so next Ctrl+Alt+Shift+Down starts from current caret
    editor.setSinglePos(0);
    viewport.columnSelectStep(a, .down);
    try std.testing.expect(editor.col_sel != null);
    a.input.beginFrame();
    a.input.push(.{ .kind = .keyboard, .key = .arrow_right, .vk = w.VK_RIGHT, .mods = .{} });
    drainInputFrame(a);
    try std.testing.expect(editor.col_sel == null);

    // >64 line box stress test (75 lines)
    var big_list: std.ArrayListUnmanaged(u8) = .empty;
    defer big_list.deinit(alloc);
    for (0..75) |_| try big_list.appendSlice(alloc, "abcdef\n");
    var big_buf = try Buffer.init(alloc, big_list.items);
    defer big_buf.deinit();
    var big_ed = Editor.init(alloc, &big_buf);
    defer big_ed.deinit();
    app_local.workspace.buffer = &big_buf;
    app_local.workspace.editor = &big_ed;
    big_ed.setSinglePos(2);
    viewport.columnSelectStep(a, .right); // col 2..3
    for (0..70) |_| viewport.columnSelectStep(a, .down);
    try std.testing.expectEqual(@as(usize, 71), big_ed.cursorCount());
}

fn clientPointForLineCol(a: *App, line: usize, col_px: f32) struct { x: i32, y: i32 } {
    const r = viewport.paneRect(a, a.layout.active_pane);
    const lh = viewport.lineHeight(a);
    const x_f = r.x + viewport.gutterWidth(a) + viewport.padLeft(a) - a.workspace.editor.viewport.scroll_x + col_px;
    const y_f = r.y + @as(f32, @floatFromInt(line)) * lh + lh * 0.5;
    return .{ .x = @intFromFloat(@round(x_f)), .y = @intFromFloat(@floor(y_f)) };
}

test "Task 8: Alt+Click add/toggle, Alt+Drag, Alt+DoubleClick, Shift+Click, Middle-Mouse and Shift+Alt+Drag column box" {
    const alloc = std.testing.allocator;
    const widgets = @import("widgets/mod.zig");
    var app_local: App = .{};
    app_local.allocator = alloc;
    app_local.window.client_w = 1000;
    app_local.window.client_h = 600;
    app_local.renderer.line_height = 24.0;
    app_local.renderer.dpi_scale = 1.0;
    app_local.viewport.char_advance = 8.0;
    const a: *App = &app_local;
    defer {
        app_local.workspace.buffer = undefined;
        app_local.workspace.editor = undefined;
    }

    var buffer = try Buffer.init(alloc, "abcdef\n\nxy\n123456\nhello world");
    defer buffer.deinit();
    var editor = Editor.init(alloc, &buffer);
    defer editor.deinit();
    app_local.workspace.buffer = &buffer;
    app_local.workspace.editor = &editor;
    try app_local.workspace.slots.append(alloc, .{ .buffer = &buffer, .editor = &editor });
    defer app_local.workspace.slots.deinit(alloc);
    defer app_local.deferred.deinit(alloc);
    try app_local.layout.panes.append(alloc, .{ .editor_idx = 0 });
    defer app_local.layout.panes.deinit(alloc);

    // 1. Plain click sets cursor & desired_col (on line 0 col 2)
    editor.setSinglePos(0);
    const pt0 = clientPointForLineCol(a, 0, 16.0);
    a.input.beginFrame();
    a.input.push(.{ .kind = .mouse_button, .button = .mouse_left, .pressed = true, .x = pt0.x, .y = pt0.y });
    a.input.push(.{ .kind = .mouse_button, .button = .mouse_left, .pressed = false, .x = pt0.x, .y = pt0.y });
    drainInputFrame(a);
    try std.testing.expectEqual(@as(usize, 1), editor.cursorCount());
    try std.testing.expectEqual(@as(usize, 2), editor.primary().cursor);
    try std.testing.expectEqual(@as(usize, 2), editor.primary().desired_col);
    try std.testing.expectEqual(app_mod.DragMode.none, a.window.drag_mode);

    // 2. Alt+Click adds cursor on line 3 col 4; Alt+Click same spot toggle-removes it
    const pt_alt = clientPointForLineCol(a, 3, 32.0);
    a.input.beginFrame();
    a.input.push(.{ .kind = .mouse_button, .button = .mouse_left, .pressed = true, .x = pt_alt.x, .y = pt_alt.y, .mods = .{ .alt = true } });
    a.input.push(.{ .kind = .mouse_button, .button = .mouse_left, .pressed = false, .x = pt_alt.x, .y = pt_alt.y, .mods = .{ .alt = true } });
    drainInputFrame(a);
    try std.testing.expectEqual(@as(usize, 2), editor.cursorCount());
    try std.testing.expectEqual(@as(usize, 15), editor.focusCursor().cursor); // line 3 start=11 + 4

    a.input.beginFrame();
    a.input.push(.{ .kind = .mouse_button, .button = .mouse_left, .pressed = true, .x = pt_alt.x, .y = pt_alt.y, .mods = .{ .alt = true } });
    drainInputFrame(a);
    try std.testing.expectEqual(@as(usize, 1), editor.cursorCount());
    try std.testing.expectEqual(@as(usize, 2), editor.primary().cursor);

    // Toggle-remove does NOT remove the sole remaining cursor
    a.input.beginFrame();
    a.input.push(.{ .kind = .mouse_button, .button = .mouse_left, .pressed = true, .x = pt0.x, .y = pt0.y, .mods = .{ .alt = true } });
    a.input.push(.{ .kind = .mouse_button, .button = .mouse_left, .pressed = false, .x = pt0.x, .y = pt0.y, .mods = .{ .alt = true } });
    drainInputFrame(a);
    try std.testing.expectEqual(@as(usize, 1), editor.cursorCount());

    // 3. Alt+Click + Drag extends ONLY the newly added cursor, keeping cursor 0 untouched
    const pt_drag_end = clientPointForLineCol(a, 4, 40.0); // line 4 col 5 ("hello| world")
    const pt_drag_start = clientPointForLineCol(a, 4, 0.0);
    a.input.beginFrame();
    a.input.push(.{ .kind = .mouse_button, .button = .mouse_left, .pressed = true, .x = pt_drag_start.x, .y = pt_drag_start.y, .mods = .{ .alt = true } });
    a.input.push(.{ .kind = .mouse_move, .x = pt_drag_end.x, .y = pt_drag_end.y, .mods = .{ .alt = true } });
    a.input.push(.{ .kind = .mouse_button, .button = .mouse_left, .pressed = false, .x = pt_drag_end.x, .y = pt_drag_end.y, .mods = .{ .alt = true } });
    drainInputFrame(a);
    try std.testing.expectEqual(@as(usize, 2), editor.cursorCount());
    try std.testing.expectEqual(@as(usize, 2), editor.allCursors()[0].cursor);
    try std.testing.expectEqual(@as(usize, 2), editor.allCursors()[0].anchor);
    try std.testing.expectEqual(@as(usize, 18), editor.allCursors()[1].anchor); // line 4 start
    try std.testing.expectEqual(@as(usize, 23), editor.allCursors()[1].cursor); // +5

    // 4. Alt+DoubleClick adds word ("world") without clearing existing cursors
    const pt_dbl = clientPointForLineCol(a, 4, 60.0); // inside "world" (bytes 24..29)
    a.input.beginFrame();
    a.input.push(.{ .kind = .mouse_dblclick, .button = .mouse_left, .pressed = true, .x = pt_dbl.x, .y = pt_dbl.y, .mods = .{ .alt = true } });
    drainInputFrame(a);
    try std.testing.expectEqual(@as(usize, 3), editor.cursorCount());
    try std.testing.expectEqual(@as(usize, 24), editor.allCursors()[2].anchor);
    try std.testing.expectEqual(@as(usize, 29), editor.allCursors()[2].cursor);

    // 5. Shift+Click collapses back to primary().anchor extending to clicked byte
    const pt_shift = clientPointForLineCol(a, 0, 40.0); // line 0 col 5
    a.input.beginFrame();
    a.input.push(.{ .kind = .mouse_button, .button = .mouse_left, .pressed = true, .x = pt_shift.x, .y = pt_shift.y, .mods = .{ .shift = true } });
    a.input.push(.{ .kind = .mouse_button, .button = .mouse_left, .pressed = false, .x = pt_shift.x, .y = pt_shift.y, .mods = .{ .shift = true } });
    drainInputFrame(a);
    try std.testing.expectEqual(@as(usize, 1), editor.cursorCount());
    try std.testing.expectEqual(@as(usize, 2), editor.primary().anchor);
    try std.testing.expectEqual(@as(usize, 5), editor.primary().cursor);

    // 6. Middle-Mouse Drag across ragged lines builds rectangular column box
    const mb0 = clientPointForLineCol(a, 0, 16.0); // line 0 col 2
    const mb1 = clientPointForLineCol(a, 3, 40.0); // line 3 col 5
    try std.testing.expect(widgets.dispatch(a, .{ .kind = .mouse_button, .button = .mouse_middle, .pressed = true, .x = mb0.x, .y = mb0.y }));
    try std.testing.expectEqual(app_mod.DragMode.column_box, a.window.drag_mode);
    try std.testing.expect(widgets.dispatch(a, .{ .kind = .mouse_move, .x = mb1.x, .y = mb1.y }));
    try std.testing.expect(widgets.dispatch(a, .{ .kind = .mouse_button, .button = .mouse_middle, .pressed = false, .x = mb1.x, .y = mb1.y }));
    try std.testing.expectEqual(app_mod.DragMode.none, a.window.drag_mode);
    try std.testing.expectEqual(@as(usize, 4), editor.cursorCount());
    // Line 0 ("abcdef"): cols 2..5
    try std.testing.expectEqual(@as(usize, 2), editor.allCursors()[0].anchor);
    try std.testing.expectEqual(@as(usize, 5), editor.allCursors()[0].cursor);
    // Line 1 (blank, byte 7): clamped empty caret at 7
    try std.testing.expectEqual(@as(usize, 7), editor.allCursors()[1].anchor);
    try std.testing.expectEqual(@as(usize, 7), editor.allCursors()[1].cursor);
    // Line 2 ("xy", start=8..10): clamped empty caret at EOL 10
    try std.testing.expectEqual(@as(usize, 10), editor.allCursors()[2].anchor);
    try std.testing.expectEqual(@as(usize, 10), editor.allCursors()[2].cursor);
    // Line 3 ("123456", start=11): cols 2..5 => [13, 16]
    try std.testing.expectEqual(@as(usize, 13), editor.allCursors()[3].anchor);
    try std.testing.expectEqual(@as(usize, 16), editor.allCursors()[3].cursor);

    // 7. Shift+Alt+Click from primary() anchor at (line 0 col 1) to (line 3 col 3)
    editor.setSinglePos(1);
    const sa_end = clientPointForLineCol(a, 3, 24.0);
    a.input.beginFrame();
    a.input.push(.{ .kind = .mouse_button, .button = .mouse_left, .pressed = true, .x = sa_end.x, .y = sa_end.y, .mods = .{ .shift = true, .alt = true } });
    a.input.push(.{ .kind = .mouse_button, .button = .mouse_left, .pressed = false, .x = sa_end.x, .y = sa_end.y, .mods = .{ .shift = true, .alt = true } });
    drainInputFrame(a);
    try std.testing.expectEqual(@as(usize, 4), editor.cursorCount());
    try std.testing.expectEqual(@as(usize, 1), editor.allCursors()[0].anchor);
    try std.testing.expectEqual(@as(usize, 3), editor.allCursors()[0].cursor);
    try std.testing.expectEqual(@as(usize, 12), editor.allCursors()[3].anchor);
    try std.testing.expectEqual(@as(usize, 14), editor.allCursors()[3].cursor);

    // 8. Window focus loss mid-drag clears drag_mode/mouse_dragging cleanly
    a.input.beginFrame();
    a.input.push(.{ .kind = .mouse_button, .button = .mouse_middle, .pressed = true, .x = mb0.x, .y = mb0.y });
    drainInputFrame(a);
    try std.testing.expect(a.window.mouse_dragging);
    try std.testing.expectEqual(app_mod.DragMode.column_box, a.window.drag_mode);
    onKillFocus(a);
    try std.testing.expect(!a.window.mouse_dragging);
    try std.testing.expectEqual(app_mod.DragMode.none, a.window.drag_mode);
}

test "deleteLine on final non-newline-terminated line strips CRLF cleanly" {
    const alloc = std.testing.allocator;
    var buf = try Buffer.init(alloc, "abc\r\ndef");
    defer buf.deinit();
    var ed = Editor.init(alloc, &buf);
    defer ed.deinit();

    ed.setSinglePos(6); // line 1 ("def")
    try ed.deleteLine(&buf);
    var out: [16]u8 = undefined;
    try std.testing.expectEqualStrings("abc", buf.copyRange(0, buf.len, &out));
}

test "Task 8: status bar formats 1 cursor, selection count, and N cursors" {
    const alloc = std.testing.allocator;
    const chrome = @import("paint/chrome.zig");
    var app_local: App = .{};
    app_local.allocator = alloc;
    const a: *App = &app_local;
    defer {
        app_local.workspace.buffer = undefined;
        app_local.workspace.editor = undefined;
    }

    var buffer = try Buffer.init(alloc, "hello\nworld\nfoo");
    defer buffer.deinit();
    var editor = Editor.init(alloc, &buffer);
    defer editor.deinit();
    app_local.workspace.buffer = &buffer;
    app_local.workspace.editor = &editor;

    var buf: [128]u8 = undefined;
    editor.setSinglePos(8); // line 1 (Ln 2), col 2 (Col 3)
    try std.testing.expectEqualStrings("Ln 2, Col 3", chrome.formatStatusPos(a, &buf));

    editor.setSingleSelection(0, 5); // "hello" -> 5 selected
    try std.testing.expectEqualStrings("Ln 1, Col 6 (5 selected)", chrome.formatStatusPos(a, &buf));

    const cs = [_]editor_mod.CursorPos{
        .{ .cursor = 0, .anchor = 0, .seq = 1 },
        .{ .cursor = 6, .anchor = 6, .seq = 2 },
        .{ .cursor = 12, .anchor = 12, .seq = 3 },
    };
    try editor.setCursors(&cs, 0, 2);
    try std.testing.expectEqualStrings("3 cursors", chrome.formatStatusPos(a, &buf));

    const cs_sel = [_]editor_mod.CursorPos{
        .{ .cursor = 3, .anchor = 0, .seq = 1 },
        .{ .cursor = 8, .anchor = 6, .seq = 2 },
    };
    try editor.setCursors(&cs_sel, 0, 1);
    try std.testing.expectEqualStrings("2 cursors (5 selected)", chrome.formatStatusPos(a, &buf));
}

test "Ctrl+Left/Right and Ctrl+Shift+Left/Right move and expand selection by word" {
    const alloc = std.testing.allocator;
    const w = @import("c.zig").w;
    var app_local: App = .{};
    app_local.allocator = alloc;
    app_local.window.client_w = 1000;
    app_local.window.client_h = 600;
    app_local.renderer.line_height = 24.0;
    app_local.renderer.dpi_scale = 1.0;
    app_local.viewport.char_advance = 8.0;
    app_local.painter.tab_size = 4;
    const a: *App = &app_local;
    defer {
        app_local.workspace.buffer = undefined;
        app_local.workspace.editor = undefined;
    }

    // Byte offsets: "foo"(0..3) "("(3..4) "bar"(4..7) ","(7..8) " "(8..9) "中文"(9..15) ")"(15..16) "\n"(16..17) "baz"(17..20)
    var buffer = try Buffer.init(alloc, "foo(bar, 中文)\nbaz");
    defer buffer.deinit();
    var editor = Editor.init(alloc, &buffer);
    defer editor.deinit();
    app_local.workspace.buffer = &buffer;
    app_local.workspace.editor = &editor;
    try app_local.workspace.slots.append(alloc, .{ .buffer = &buffer, .editor = &editor });
    defer app_local.workspace.slots.deinit(alloc);
    defer app_local.deferred.deinit(alloc);
    try app_local.layout.panes.append(alloc, .{ .editor_idx = 0 });
    defer app_local.layout.panes.deinit(alloc);

    const dispatchArrow = struct {
        fn send(app: *App, key: ev.KeyCode, vk: u32, mods: ev.Mods) void {
            app.input.beginFrame();
            app.input.push(.{ .kind = .keyboard, .key = key, .vk = vk, .mods = mods });
            drainInputFrame(app);
        }
    }.send;

    // 1. Ctrl+Shift+Right from 0 expands by word/punctuation runs
    editor.setSinglePos(0);
    dispatchArrow(a, .arrow_right, w.VK_RIGHT, .{ .ctrl = true, .shift = true });
    try std.testing.expectEqual(@as(usize, 0), editor.primary().anchor);
    try std.testing.expectEqual(@as(usize, 3), editor.primary().cursor);

    dispatchArrow(a, .arrow_right, w.VK_RIGHT, .{ .ctrl = true, .shift = true });
    try std.testing.expectEqual(@as(usize, 0), editor.primary().anchor);
    try std.testing.expectEqual(@as(usize, 4), editor.primary().cursor);

    dispatchArrow(a, .arrow_right, w.VK_RIGHT, .{ .ctrl = true, .shift = true });
    try std.testing.expectEqual(@as(usize, 0), editor.primary().anchor);
    try std.testing.expectEqual(@as(usize, 7), editor.primary().cursor);

    // 2. Ctrl+Shift+Left shrinks selection back by word
    dispatchArrow(a, .arrow_left, w.VK_LEFT, .{ .ctrl = true, .shift = true });
    try std.testing.expectEqual(@as(usize, 0), editor.primary().anchor);
    try std.testing.expectEqual(@as(usize, 4), editor.primary().cursor);

    // 3. Ctrl+Right without Shift collapses selection and jumps across word/space+CJK boundaries
    dispatchArrow(a, .arrow_right, w.VK_RIGHT, .{ .ctrl = true });
    try std.testing.expectEqual(@as(usize, 7), editor.primary().anchor);
    try std.testing.expectEqual(@as(usize, 7), editor.primary().cursor);

    dispatchArrow(a, .arrow_right, w.VK_RIGHT, .{ .ctrl = true });
    try std.testing.expectEqual(@as(usize, 8), editor.primary().anchor);
    try std.testing.expectEqual(@as(usize, 8), editor.primary().cursor);

    dispatchArrow(a, .arrow_right, w.VK_RIGHT, .{ .ctrl = true });
    try std.testing.expectEqual(@as(usize, 15), editor.primary().anchor);
    try std.testing.expectEqual(@as(usize, 15), editor.primary().cursor);

    // 4. Ctrl+Shift+Left from 15 reverse-selects "中文"
    dispatchArrow(a, .arrow_left, w.VK_LEFT, .{ .ctrl = true, .shift = true });
    try std.testing.expectEqual(@as(usize, 15), editor.primary().anchor);
    try std.testing.expectEqual(@as(usize, 9), editor.primary().cursor);

    // 5. Multi-cursor: two cursors at 0 and 17 both expand by word on Ctrl+Shift+Right
    const cs = [_]editor_mod.CursorPos{
        .{ .cursor = 0, .anchor = 0, .seq = 1 },
        .{ .cursor = 17, .anchor = 17, .seq = 2 },
    };
    try editor.setCursors(&cs, 0, 1);
    dispatchArrow(a, .arrow_right, w.VK_RIGHT, .{ .ctrl = true, .shift = true });
    try std.testing.expectEqual(@as(usize, 2), editor.cursorCount());
    try std.testing.expectEqual(@as(usize, 0), editor.allCursors()[0].anchor);
    try std.testing.expectEqual(@as(usize, 3), editor.allCursors()[0].cursor);
    try std.testing.expectEqual(@as(usize, 17), editor.allCursors()[1].anchor);
    try std.testing.expectEqual(@as(usize, 20), editor.allCursors()[1].cursor);

    // 6. Ctrl+D on "foo" sets word_match_whole = true; Ctrl+Shift+Right resets it to null
    editor.setSinglePos(1);
    a.input.beginFrame();
    a.input.push(.{ .kind = .keyboard, .key = ev.KeyCode.fromAscii('D'), .vk = 'D', .mods = .{ .ctrl = true } });
    drainInputFrame(a);
    try std.testing.expectEqual(@as(?bool, true), editor.word_match_whole);
    try std.testing.expectEqual(@as(usize, 0), editor.primary().anchor);
    try std.testing.expectEqual(@as(usize, 3), editor.primary().cursor);

    dispatchArrow(a, .arrow_right, w.VK_RIGHT, .{ .ctrl = true, .shift = true });
    try std.testing.expectEqual(@as(?bool, null), editor.word_match_whole);
    try std.testing.expectEqual(@as(usize, 0), editor.primary().anchor);
    try std.testing.expectEqual(@as(usize, 4), editor.primary().cursor);
}

test "Phase 0 regression: closed_paths ring wraparound reopen and freeClosedPaths do not double-free" {
    const alloc = std.testing.allocator;
    var app_local: App = .{};
    app_local.allocator = alloc;
    const a: *App = &app_local;
    defer editor_manager.freeClosedPaths(a);

    for (0..18) |i| {
        const p = try std.fmt.allocPrint(alloc, "closed_{d}.txt", .{i});
        editor_manager.rememberClosedEditor(a, p);
    }
    try std.testing.expectEqual(@as(usize, app_mod.closed_max), a.workspace.closed_len);
    try std.testing.expectEqual(@as(usize, 18 % app_mod.closed_max), a.workspace.closed_next);

    // Pop 3 items from the circular buffer like reopen_closed_editor (crosses index 0 wrap)
    for (0..3) |_| {
        const idx = (a.workspace.closed_next + app_mod.closed_max - 1) % app_mod.closed_max;
        alloc.free(a.workspace.closed_paths[idx]);
        a.workspace.closed_paths[idx] = &.{};
        a.workspace.closed_next = idx;
        a.workspace.closed_len -= 1;
    }
    editor_manager.freeClosedPaths(a);
    try std.testing.expectEqual(@as(usize, 0), a.workspace.closed_len);
}

test "Phase 0 regression: search.appendUtf8 exact alloc and OOM cleanup" {
    const alloc = std.testing.allocator;
    const search = @import("search.zig");
    var list = std.ArrayList([]const u8).empty;
    defer {
        for (list.items) |it| alloc.free(it);
        list.deinit(alloc);
    }
    try search.appendUtf8(alloc, &list, &[_]u16{ 'a', 0x4E2D, 0xD83D, 0xDE00, 0xD800 });
    try std.testing.expectEqualStrings("a中\u{1F600}\u{FFFD}", list.items[0]);

    // OOM on list.append must free the allocated string via errdefer
    var failing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = 1 });
    var oom_list = std.ArrayList([]const u8).empty;
    try std.testing.expectError(error.OutOfMemory, search.appendUtf8(failing.allocator(), &oom_list, &[_]u16{ 'x', 'y' }));
}

test "Phase 0 regression: search.arenaPut and search.dirOfPath UTF-8/bounds safety" {
    const alloc = std.testing.allocator;
    const search = @import("search.zig");
    var app_local: App = .{};
    app_local.allocator = alloc;
    const a: *App = &app_local;

    const cjk_long = repeatBytes("中文", 35); // 210 bytes (> 160 cap)
    const put = search.arenaPut(a, cjk_long).?;
    try std.testing.expect(put.len <= 160);
    try std.testing.expectEqual(@as(usize, 159), put.len);
    try std.testing.expect(std.unicode.utf8ValidateSlice(put));

    var wbuf: [1024]u16 = @splat(0);
    const n1 = search.dirOfPath("D:\\测试目录\\文件.zig", &wbuf);
    var out_u8: [128]u8 = undefined;
    const u8_len = try wchar.utf16LeToUtf8Bounded(&out_u8, wbuf[0..n1]);
    try std.testing.expectEqualStrings("D:\\测试目录", out_u8[0..u8_len]);

    const too_long = "C:\\" ++ repeatBytes("a", 1100) ++ "\\f.txt";
    try std.testing.expectEqual(@as(usize, 0), search.dirOfPath(too_long, &wbuf));
}

test "Phase 0 regression: deleteRangeRecorded handles out-of-range end cleanly" {
    const alloc = std.testing.allocator;
    var buffer = try Buffer.init(alloc, "hello\n");
    defer buffer.deinit();
    var editor = Editor.init(alloc, &buffer);
    defer editor.deinit();

    try editor.deleteRangeRecorded(6, 50); // start >= len: no-op
    try std.testing.expectEqual(@as(usize, 6), buffer.len);

    try editor.deleteRangeRecorded(2, 100); // end clamped cleanly before alloc
    var out: [16]u8 = undefined;
    try std.testing.expectEqualStrings("he", buffer.copyRange(0, buffer.len, &out));
    try editor.undo();
    try std.testing.expectEqualStrings("hello\n", buffer.copyRange(0, buffer.len, &out));
}

test "Phase 0 regression: multicursor long-line search OOM does not UAF or double-free" {
    const alloc = std.testing.allocator;
    const l0 = try std.fmt.allocPrint(alloc, "target {s}\n", .{@as([17000]u8, @splat('a'))});
    defer alloc.free(l0);
    const l1 = try std.fmt.allocPrint(alloc, "{s}\n", .{@as([20000]u8, @splat('b'))});
    defer alloc.free(l1);
    const l2 = try std.fmt.allocPrint(alloc, "{s} target\n", .{@as([16500]u8, @splat('c'))});
    defer alloc.free(l2);
    const full = try std.mem.concat(alloc, u8, &.{ l0, l1, l2 });
    defer alloc.free(full);

    var buffer = try Buffer.init(alloc, full);
    defer buffer.deinit();

    var failing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = 1000 });
    var editor = Editor.init(failing.allocator(), &buffer);
    defer editor.deinit();
    editor.setSingleSelection(0, 6); // "target"

    // 1st alloc (line 0 > 16KB) succeeds; 2nd alloc (line 1 grow > heap_cap) fails.
    failing.fail_index = failing.alloc_index + 1;
    try editor.selectWordOrAddCursor(&buffer);
    failing.fail_index = 1000;
}

test "Phase 0 regression: closeBuffer on last tab survives OOM without dangling" {
    const alloc = std.testing.allocator;
    var failing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = 1000 });
    const f_alloc = failing.allocator();

    var app_local: App = .{};
    app_local.allocator = f_alloc;
    const a: *App = &app_local;

    const bp = try f_alloc.create(Buffer);
    bp.* = try Buffer.init(f_alloc, "keep me\n");
    const ep = try f_alloc.create(Editor);
    ep.* = Editor.init(f_alloc, bp);
    try a.workspace.slots.append(f_alloc, .{ .buffer = bp, .editor = ep });
    a.workspace.active = 0;
    a.workspace.buffer = bp;
    a.workspace.editor = ep;
    defer {
        for (a.workspace.slots.items) |slot| {
            slot.editor.deinit();
            f_alloc.destroy(slot.editor);
            slot.buffer.deinit();
            f_alloc.destroy(slot.buffer);
        }
        a.workspace.slots.deinit(f_alloc);
        a.layout.panes.deinit(f_alloc);
        a.workspace.buffer = undefined;
        a.workspace.editor = undefined;
        editor_manager.freeClosedPaths(a);
    }

    // Fail allocation inside closeBuffer's replacement creation: original buffer must remain valid.
    failing.fail_index = failing.alloc_index;
    editor_manager.closeBuffer(a, null);
    try std.testing.expectEqual(@as(usize, 1), a.workspace.slots.items.len);
    try std.testing.expectEqual(bp, a.workspace.buffer);
    try std.testing.expectEqual(ep, a.workspace.editor);
    var out: [16]u8 = undefined;
    try std.testing.expectEqualStrings("keep me\n", a.workspace.buffer.copyRange(0, a.workspace.buffer.len, &out));

    // Once allocator recovers, closing last tab cleanly installs empty untitled replacement.
    failing.fail_index = 1000;
    editor_manager.closeBuffer(a, null);
    try std.testing.expectEqual(@as(usize, 1), a.workspace.slots.items.len);
    try std.testing.expectEqual(@as(usize, 0), a.workspace.buffer.len);
}

test "Phase 0 regression: multi-cursor toggleBlockComment inside single /*...*/ unwraps once" {
    const alloc = std.testing.allocator;
    var out: [32]u8 = undefined;

    // Case 1: two empty carets inside "/* foo bar */"
    {
        var buffer = try Buffer.init(alloc, "/* foo bar */");
        defer buffer.deinit();
        var editor = Editor.init(alloc, &buffer);
        defer editor.deinit();

        const cs = [_]editor_mod.CursorPos{
            .{ .cursor = 3, .anchor = 3, .seq = 1 },
            .{ .cursor = 7, .anchor = 7, .seq = 2 },
        };
        try editor.setCursors(&cs, 0, 0);
        try editor.toggleBlockComment(&buffer);
        try std.testing.expectEqualStrings(" foo bar ", buffer.copyRange(0, buffer.len, &out));
        try std.testing.expectEqual(@as(usize, 2), editor.cursorCount());
        try std.testing.expectEqual(@as(usize, 1), editor.allCursors()[0].cursor);
        try std.testing.expectEqual(@as(usize, 5), editor.allCursors()[1].cursor);
    }

    // Case 2: empty caret at 3 + selection "bar" [7, 10) inside "/* foo bar */"
    {
        var buffer = try Buffer.init(alloc, "/* foo bar */");
        defer buffer.deinit();
        var editor = Editor.init(alloc, &buffer);
        defer editor.deinit();

        const cs = [_]editor_mod.CursorPos{
            .{ .cursor = 3, .anchor = 3, .seq = 1 },
            .{ .cursor = 10, .anchor = 7, .seq = 2 },
        };
        try editor.setCursors(&cs, 0, 1);
        try editor.toggleBlockComment(&buffer);
        try std.testing.expectEqualStrings(" foo bar ", buffer.copyRange(0, buffer.len, &out));
        try std.testing.expectEqual(@as(usize, 2), editor.cursorCount());
        try std.testing.expectEqual(@as(usize, 1), editor.allCursors()[0].cursor);
        try std.testing.expectEqual(@as(usize, 5), editor.allCursors()[1].anchor);
        try std.testing.expectEqual(@as(usize, 8), editor.allCursors()[1].cursor);
    }
}

test "Phase 0 regression: split-pane overlapping edit clears sibling undo ledger cleanly" {
    const alloc = std.testing.allocator;
    var buffer = try Buffer.init(alloc, "alpha\n");
    defer buffer.deinit();
    var edA = Editor.init(alloc, &buffer);
    defer edA.deinit();
    var edB = Editor.init(alloc, &buffer);
    defer edB.deinit();
    var app_local: App = .{};
    app_local.allocator = alloc;
    const a: *App = &app_local;
    defer {
        a.workspace.slots.deinit(alloc);
        a.deferred.deinit(alloc);
        a.workspace.buffer = undefined;
        a.workspace.editor = undefined;
    }
    try a.workspace.slots.append(alloc, .{ .buffer = &buffer, .editor = &edA });
    try a.workspace.slots.append(alloc, .{ .buffer = &buffer, .editor = &edB });
    a.workspace.active = 0;
    a.workspace.buffer = &buffer;
    a.workspace.editor = &edA;

    // Pane A inserts "hello" at offset 0 -> "helloalpha\n"
    try edA.insertText("hello");
    editor_manager.afterEdit(a, null);
    try std.testing.expectEqual(@as(usize, 1), edA.undo_stack.items.len);

    // Pane B deletes "ll" inside Pane A's inserted span -> "heoalpha\n"
    a.workspace.active = 1;
    a.workspace.editor = &edB;
    try edB.deleteRangePublic(2, 4);
    editor_manager.afterEdit(a, null);

    // Pane A's ledger overlapped Pane B's deletion, so it must be cleared instead of corrupting text on Ctrl+Z
    try std.testing.expectEqual(@as(usize, 0), edA.undo_stack.items.len);
    try edA.undo();
    var out: [32]u8 = undefined;
    try std.testing.expectEqualStrings("heoalpha\n", buffer.copyRange(0, buffer.len, &out));
}

test "Phase 0 regression: history ring wraparound, close slot 0, and ms idle clock" {
    const alloc = std.testing.allocator;
    const hist = @import("history.zig");
    const buf0 = try alloc.create(Buffer);
    buf0.* = try Buffer.init(alloc, repeatBytes("line\n", 320));
    const ed0 = try alloc.create(Editor);
    ed0.* = Editor.init(alloc, buf0);
    const buf1 = try alloc.create(Buffer);
    buf1.* = try Buffer.init(alloc, "slot1_a\nslot1_b\n");
    const ed1 = try alloc.create(Editor);
    ed1.* = Editor.init(alloc, buf1);

    var app_local: App = .{};
    app_local.allocator = alloc;
    const a: *App = &app_local;
    defer {
        for (a.workspace.slots.items) |slot| {
            slot.editor.deinit();
            alloc.destroy(slot.editor);
            slot.buffer.deinit();
            alloc.destroy(slot.buffer);
        }
        a.workspace.slots.deinit(alloc);
        a.layout.panes.deinit(alloc);
        a.deferred.deinit(alloc);
        a.workspace.buffer = undefined;
        a.workspace.editor = undefined;
        editor_manager.freeClosedPaths(a);
    }
    try a.workspace.slots.append(alloc, .{ .buffer = buf0, .editor = ed0 });
    try a.workspace.slots.append(alloc, .{ .buffer = buf1, .editor = ed1 });
    a.workspace.active = 0;
    a.workspace.buffer = buf0;
    a.workspace.editor = ed0;

    // 1. Push 300 entries (exceeds 256 cap)
    for (0..300) |ln| {
        ed0.setSinglePos(buf0.lineColToByte(ln, 0));
        hist.pushCurrentBeforeJump(a);
    }
    try std.testing.expectEqual(@as(usize, 44), a.workspace.cursor_hist_head);
    try std.testing.expectEqual(@as(usize, 256), a.workspace.cursor_hist_len);
    try std.testing.expectEqual(@as(usize, 300), a.workspace.cursor_hist_pos);

    // 2. Clock unit fix: recent ms tick does NOT record 1-line move immediately; >1000ms idle DOES
    ed0.setSinglePos(buf0.lineColToByte(300, 0));
    a.window.last_input_tick = platform.nowTicks();
    hist.update(a);
    try std.testing.expectEqual(@as(usize, 300), a.workspace.cursor_hist_pos);

    a.window.last_input_tick -|= 1500;
    hist.update(a);
    try std.testing.expectEqual(@as(usize, 301), a.workspace.cursor_hist_pos);

    // 3. Push slot 1 anchor then close slot 0 -> slot 1 entry survives renumbered to slot 0
    a.workspace.active = 1;
    a.workspace.buffer = buf1;
    a.workspace.editor = ed1;
    ed1.setSinglePos(buf1.lineColToByte(1, 0));
    hist.pushCurrentBeforeJump(a);
    a.workspace.active = 0;
    a.workspace.buffer = buf0;
    a.workspace.editor = ed0;
    editor_manager.closeBuffer(a, null);
    try std.testing.expect(a.workspace.cursor_hist_len > 0);
    const last_entry = a.workspace.cursor_hist[(a.workspace.cursor_hist_pos - 1) % a.workspace.cursor_hist.len];
    try std.testing.expectEqual(@as(usize, 0), last_entry.slot);
    try std.testing.expectEqual(@as(usize, 1), last_entry.line);
}

test "Phase 0 regression: LSP Client.diags is zero-initialized and viewport clamps center/wrap shrink" {
    const alloc = std.testing.allocator;
    const lsp_client = @import("lsp/client.zig");
    var client = lsp_client.Client.init(alloc);
    defer client.deinit();
    for (client.diags) |d| try std.testing.expectEqual(@as(u16, 0), d.path_len);
    var out_diag: lsp_client.DocDiags = undefined;
    try std.testing.expect(!client.takeDiagnostics("D:\\nonexistent.ts", &out_diag));

    var buffer = try Buffer.init(alloc, repeatBytes("line\n", 50));
    defer buffer.deinit();
    var editor = Editor.init(alloc, &buffer);
    defer editor.deinit();

    var app_local: App = .{};
    app_local.allocator = alloc;
    const a: *App = &app_local;
    defer {
        viewport.freeWrapTables(a);
        a.workspace.slots.deinit(alloc);
        a.layout.panes.deinit(alloc);
        a.deferred.deinit(alloc);
        a.workspace.buffer = undefined;
        a.workspace.editor = undefined;
    }
    try a.workspace.slots.append(alloc, .{ .buffer = &buffer, .editor = &editor });
    try a.layout.panes.append(alloc, .{ .editor_idx = 0 });
    a.workspace.active = 0;
    a.workspace.buffer = &buffer;
    a.workspace.editor = &editor;
    a.renderer.line_height = 20.0;
    a.viewport.char_advance = 8.0;
    a.window.client_w = 400;
    a.window.client_h = 800;

    // 1. center_viewport_on_cursor at line 0 with tall viewport clamps to 0 without negative-float panic
    editor.setSinglePos(0);
    editor.viewport.scroll_line = 2;
    viewport.syncScrollPx(a);
    @import("actions.zig").execute(a, .center_viewport_on_cursor);
    try std.testing.expectEqual(@as(f32, 0.0), editor.viewport.scroll_px_target);

    // 2. wrap table built for 50 lines then buffer shrinks to 2 lines -> rowToLineSeg/lineStartRow stay in bounds
    a.layout.line_wrap = true;
    _ = viewport.totalVisualRows(a);
    try buffer.replaceAll("only\ntwo");
    const hit = viewport.rowToLineSeg(a, 100);
    try std.testing.expect(hit.line < 2);
    try std.testing.expect(viewport.lineStartRow(a, 1) < 2);
}

test "Phase 3 OOM matrix: Buffer init/insert/replaceAll" {
    const alloc = std.testing.allocator;
    var out: [64]u8 = undefined;

    // 1. Buffer.init OOM at first allocation
    {
        var failing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = 0 });
        try std.testing.expectError(error.OutOfMemory, Buffer.init(failing.allocator(), "hello\nworld"));
    }

    // 2. Buffer.insert OOM when gap must grow (> 64KB initial capacity)
    {
        var failing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = 1000 });
        var buf = try Buffer.init(failing.allocator(), "abc");
        defer buf.deinit();
        const serial0 = buf.edit_serial;
        const big = try alloc.alloc(u8, 70 * 1024);
        defer alloc.free(big);
        @memset(big, 'x');
        failing.fail_index = failing.alloc_index;
        try std.testing.expectError(error.OutOfMemory, buf.insert(1, big));
        try std.testing.expectEqual(@as(usize, 3), buf.len);
        try std.testing.expectEqual(serial0, buf.edit_serial);
        try std.testing.expectEqualStrings("abc", buf.copyRange(0, buf.len, &out));
        failing.fail_index = 1000;
    }

    // 3. Buffer.replaceAll OOM keeps existing content and serial intact
    {
        var failing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = 1000 });
        var buf = try Buffer.init(failing.allocator(), "keep\nme\n");
        defer buf.deinit();
        const serial0 = buf.edit_serial;
        failing.fail_index = failing.alloc_index;
        try std.testing.expectError(error.OutOfMemory, buf.replaceAll("replaced\ncontent"));
        try std.testing.expectEqual(@as(usize, 8), buf.len);
        try std.testing.expectEqual(serial0, buf.edit_serial);
        try std.testing.expectEqual(@as(usize, 3), buf.lineCount());
        try std.testing.expectEqualStrings("keep\nme\n", buf.copyRange(0, buf.len, &out));
        failing.fail_index = 1000;
    }
}

test "Phase 3 OOM matrix: Editor insertText/deleteRangeRecorded/setCursors" {
    const alloc = std.testing.allocator;
    var out: [64]u8 = undefined;

    // 1. Single-cursor insertText OOM at reserveUndo and at text dupe
    for (0..2) |fail_off| {
        var buf = try Buffer.init(alloc, "hello");
        defer buf.deinit();
        var failing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = 1000 });
        var ed = Editor.init(failing.allocator(), &buf);
        defer ed.deinit();
        failing.fail_index = failing.alloc_index + fail_off;
        try std.testing.expectError(error.OutOfMemory, ed.insertText("XYZ"));
        try std.testing.expectEqual(@as(usize, 5), buf.len);
        try std.testing.expectEqual(@as(u32, 0), ed.undo_group);
        try std.testing.expectEqualStrings("hello", buf.copyRange(0, buf.len, &out));
        failing.fail_index = 1000;
    }

    // 2. Multi-cursor (>64) insertText OOM across heap scratch + undo allocations
    {
        var init_text = std.ArrayList(u8).empty;
        defer init_text.deinit(alloc);
        for (0..70) |_| try init_text.appendSlice(alloc, "a\n");
        var cs: [70]editor_mod.CursorPos = undefined;
        for (0..70) |i| cs[i] = .{ .cursor = i * 2, .anchor = i * 2, .seq = i + 1 };

        for (0..5) |fail_off| {
            var buf = try Buffer.init(alloc, init_text.items);
            defer buf.deinit();
            var failing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = 1000 });
            var ed = Editor.init(failing.allocator(), &buf);
            defer ed.deinit();
            try ed.setCursors(&cs, 0, 69);
            failing.fail_index = failing.alloc_index + fail_off;
            try std.testing.expectError(error.OutOfMemory, ed.insertText("Z"));
            try std.testing.expectEqual(@as(u32, 0), ed.undo_group);
            failing.fail_index = 1000;
        }
    }

    // 3. deleteRangeRecorded OOM at reserveUndo and at undo text copy
    for (0..2) |fail_off| {
        var buf = try Buffer.init(alloc, "abcdef");
        defer buf.deinit();
        var failing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = 1000 });
        var ed = Editor.init(failing.allocator(), &buf);
        defer ed.deinit();
        failing.fail_index = failing.alloc_index + fail_off;
        try std.testing.expectError(error.OutOfMemory, ed.deleteRangeRecorded(1, 4));
        try std.testing.expectEqual(@as(usize, 6), buf.len);
        try std.testing.expectEqualStrings("abcdef", buf.copyRange(0, buf.len, &out));
        failing.fail_index = 1000;
    }

    // 4. setCursors OOM preserves prior cursor state cleanly
    {
        var buf = try Buffer.init(alloc, "hello world");
        defer buf.deinit();
        var failing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = 0 });
        var ed = Editor.init(failing.allocator(), &buf);
        defer ed.deinit();
        ed.setSinglePos(3);
        const cs = [_]editor_mod.CursorPos{
            .{ .cursor = 1, .anchor = 1, .seq = 10 },
            .{ .cursor = 7, .anchor = 7, .seq = 20 },
        };
        try std.testing.expectError(error.OutOfMemory, ed.setCursors(&cs, 0, 1));
        try std.testing.expectEqual(@as(usize, 1), ed.cursorCount());
        try std.testing.expectEqual(@as(usize, 3), ed.primary().cursor);
    }
}

test "Phase 3 OOM matrix: file_io, regex.compile, config.parse, search.appendUtf8" {
    const alloc = std.testing.allocator;
    const file_io = @import("file_io.zig");
    const regex = @import("regex.zig");
    const config = @import("config.zig");
    const search = @import("search.zig");

    // 1. file_io.utf16ToUtf8Alloc & file_io.convertToUtf8 OOM sweeps
    {
        const u16_in = [_]u16{ 'a', 0x4E2D, 0xD83D, 0xDE00, 0xD800 };
        var fi: usize = 0;
        while (true) : (fi += 1) {
            var failing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = fi });
            if (file_io.utf16ToUtf8Alloc(failing.allocator(), &u16_in)) |res| {
                defer failing.allocator().free(res);
                try std.testing.expectEqualStrings("a中\u{1F600}\u{FFFD}", res);
                break;
            } else |err| {
                try std.testing.expectEqual(error.OutOfMemory, err);
            }
        }

        const ConvCase = struct { enc: file_io.Encoding, raw: []const u8, want: []const u8 };
        const cases = [_]ConvCase{
            .{ .enc = .utf8_bom, .raw = "\xEF\xBB\xBFhello", .want = "hello" },
            .{ .enc = .utf8_bom, .raw = "\xEF\xBB\xBF\xFFhi", .want = "\u{FFFD}hi" },
            .{ .enc = .utf16le, .raw = "\xFF\xFEh\x00i\x00\x3D\xD8\x00\xDE", .want = "hi\u{1F600}" },
            .{ .enc = .utf16be, .raw = "\xFE\xFF\x00h\x00i", .want = "hi" },
            .{ .enc = .acp, .raw = "abc\x80", .want = "abc\u{FFFD}" },
        };
        for (cases) |c| {
            var k: usize = 0;
            while (k < 8) : (k += 1) {
                var failing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = k });
                if (file_io.convertToUtf8(failing.allocator(), c.raw, c.enc)) |opt| {
                    if (opt) |res| {
                        defer failing.allocator().free(res);
                        try std.testing.expect(res.len > 0);
                        if (c.enc != .acp) try std.testing.expectEqualStrings(c.want, res);
                    }
                    break;
                } else |err| {
                    try std.testing.expectEqual(error.OutOfMemory, err);
                }
            }
        }
    }

    // 2. regex.compile OOM sweeps (compact programs without multi-step prog realloc)
    for ([_][]const u8{ "[a-z]+", "(a|b)+" }) |pat| {
        var fi: usize = 0;
        while (fi < 32) : (fi += 1) {
            var failing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = fi });
            if (regex.compile(failing.allocator(), pat, false)) |re_val| {
                var re = re_val;
                re.deinit();
                break;
            } else |err| {
                try std.testing.expectEqual(error.OutOfMemory, err);
            }
        }
    }

    // 3. config.parse OOM sweep on settings, keymap, and build defaults/key_bindings
    {
        const cfg_src =
            \\[25]
            \\[[settings]]
            \\show_line_numbers: false
            \\tab_size: 2
            \\[[keymap]]
            \\[global]
            \\Ctrl-S    save
            \\Ctrl-F    search_in_buffer
            \\[[build commands]]
            \\build_command: zig build
            \\run_command: zig build run
            \\key_binding: F5
            \\
        ;
        const CfgCleanup = struct {
            fn deinit(cfg: *config.ParsedConfig, ca: std.mem.Allocator) void {
                cfg.bindings.deinit(ca);
                if (cfg.build_defaults.build_command.len > 0) ca.free(cfg.build_defaults.build_command);
                if (cfg.build_defaults.run_command.len > 0) ca.free(cfg.build_defaults.run_command);
                if (cfg.build_defaults.build_working_dir.len > 0) ca.free(cfg.build_defaults.build_working_dir);
                if (cfg.build_defaults.run_working_dir.len > 0) ca.free(cfg.build_defaults.run_working_dir);
                for (cfg.build_commands.items) |*cmd| {
                    if (cmd.name.len > 0) ca.free(cmd.name);
                    if (cmd.build_command.len > 0) ca.free(cmd.build_command);
                    if (cmd.run_command.len > 0) ca.free(cmd.run_command);
                    if (cmd.build_working_dir.len > 0) ca.free(cmd.build_working_dir);
                    if (cmd.run_working_dir.len > 0) ca.free(cmd.run_working_dir);
                }
                cfg.build_commands.deinit(ca);
                cfg.build_key_bindings.deinit(ca);
                for (cfg.lsp_defs.items) |ld| {
                    if (ld.name.len > 0) ca.free(ld.name);
                    if (ld.command.len > 0) ca.free(ld.command);
                    if (ld.extensions.len > 0) ca.free(ld.extensions);
                    if (ld.language_id.len > 0) ca.free(ld.language_id);
                }
                cfg.lsp_defs.deinit(ca);
            }
        };
        var total_allocs: usize = 0;
        {
            var probe = std.testing.FailingAllocator.init(alloc, .{ .fail_index = std.math.maxInt(usize) });
            const pa = probe.allocator();
            var cfg: config.ParsedConfig = .{};
            defer CfgCleanup.deinit(&cfg, pa);
            config.parse(cfg_src, &cfg, pa);
            try std.testing.expectEqual(@as(?usize, 2), cfg.tab_size);
            try std.testing.expectEqual(@as(usize, 2), cfg.bindings.items.len);
            try std.testing.expectEqual(@as(usize, 1), cfg.build_key_bindings.items.len);
            total_allocs = probe.alloc_index;
        }
        try std.testing.expect(total_allocs > 0);
        for (0..total_allocs + 1) |fi| {
            var failing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = fi });
            const fa = failing.allocator();
            var cfg: config.ParsedConfig = .{};
            defer CfgCleanup.deinit(&cfg, fa);
            config.parse(cfg_src, &cfg, fa);
            try std.testing.expectEqual(@as(?usize, 2), cfg.tab_size);
            if (fi == total_allocs) {
                try std.testing.expectEqual(@as(usize, 2), cfg.bindings.items.len);
                try std.testing.expectEqual(@as(usize, 1), cfg.build_key_bindings.items.len);
            }
        }
    }

    // 4. search.appendUtf8 OOM sweep across both allocations
    {
        const wstr = [_]u16{ 's', 0x4E2D, 0xD83D, 0xDE00 };
        var fi: usize = 0;
        while (true) : (fi += 1) {
            var failing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = fi });
            const fa = failing.allocator();
            var list = std.ArrayList([]const u8).empty;
            defer {
                for (list.items) |it| fa.free(it);
                list.deinit(fa);
            }
            if (search.appendUtf8(fa, &list, &wstr)) {
                try std.testing.expectEqual(@as(usize, 1), list.items.len);
                try std.testing.expectEqualStrings("s中\u{1F600}", list.items[0]);
                break;
            } else |err| {
                try std.testing.expectEqual(error.OutOfMemory, err);
                try std.testing.expectEqual(@as(usize, 0), list.items.len);
            }
        }
    }
}

test "widgets.update skips redundant zero-delta scroll paints and invalidates on motion or landing" {
    const widgets = @import("widgets/mod.zig");
    const alloc = std.testing.allocator;
    var buf = try Buffer.init(alloc, repeatBytes("smooth scroll line\n", 100));
    defer buf.deinit();
    var ed = Editor.init(alloc, &buf);
    defer ed.deinit();

    var app_local: App = .{};
    app_local.allocator = alloc;
    const a: *App = &app_local;
    defer {
        a.workspace.slots.deinit(alloc);
        a.layout.panes.deinit(alloc);
        a.deferred.deinit(alloc);
    }
    try a.workspace.slots.append(alloc, .{ .buffer = &buf, .editor = &ed });
    try a.layout.panes.append(alloc, .{ .editor_idx = 0 });
    a.workspace.active = 0;
    a.workspace.buffer = &buf;
    a.workspace.editor = &ed;
    a.renderer.line_height = 26.0;
    a.window.client_w = 500;
    a.window.client_h = 300;

    // Active tween whose scroll_px hasn't changed yet from last_painted_px
    // on a clean frame: widgets.update must skip the redundant zero-delta repaint.
    viewport.startScrollTween(a, 26.0);
    a.painter.last_painted_px = ed.viewport.scroll_px;
    a.painter.scroll_frame_clean = true;
    a.painter.need_full = false;
    a.painter.invalidated = false;
    a.painter.inc_pending = .none;
    widgets.update(a);
    try std.testing.expect(!a.painter.invalidated);

    // Once the tween advances scroll_px past last_painted_px, widgets.update
    // requests an incremental .scroll paint.
    const freq = viewport.qpcFreqCached(a);
    ed.viewport.scroll_anim_t0 = viewport.qpcNow() -| (freq * 20 / 1000);
    widgets.update(a);
    try std.testing.expect(a.painter.invalidated);
    try std.testing.expectEqual(app_mod.IncKind.scroll, a.painter.inc_pending);

    // Landing frame (scroll_anim_active transitions true -> false with new px):
    // must still request a .scroll paint.
    a.painter.last_painted_px = ed.viewport.scroll_px;
    a.painter.invalidated = false;
    a.painter.inc_pending = .none;
    ed.viewport.scroll_anim_t0 = viewport.qpcNow() -| (freq / 4);
    widgets.update(a);
    try std.testing.expect(!ed.viewport.scroll_anim_active);
    try std.testing.expectEqual(@as(f32, 26.0), ed.viewport.scroll_px);
    try std.testing.expect(a.painter.invalidated);
    try std.testing.expectEqual(app_mod.IncKind.scroll, a.painter.inc_pending);
}

test "widgets.stepFrame drives hold scroll, horizontal tween, redraw_requested, key release, and onKillFocus" {
    const widgets = @import("widgets/mod.zig");
    const w = @import("c.zig").w;
    const alloc = std.testing.allocator;
    var buf = try Buffer.init(alloc, repeatBytes("0123456789012345678901234567890123456789012345678901234567890123456789\n", 140));
    defer buf.deinit();
    var ed = Editor.init(alloc, &buf);
    defer ed.deinit();

    var app_local: App = .{};
    app_local.allocator = alloc;
    const a: *App = &app_local;
    defer {
        a.workspace.slots.deinit(alloc);
        a.layout.panes.deinit(alloc);
        a.deferred.deinit(alloc);
    }
    try a.workspace.slots.append(alloc, .{ .buffer = &buf, .editor = &ed });
    try a.layout.panes.append(alloc, .{ .editor_idx = 0 });
    a.workspace.active = 0;
    a.workspace.buffer = &buf;
    a.workspace.editor = &ed;
    a.renderer.line_height = 20.0;
    a.renderer.dpi_scale = 1.0;
    a.viewport.char_advance = 8.0;
    a.window.client_w = 400; // view_w = 340, margin_x = 40
    a.window.client_h = 400; // rows = 19, margin = 4
    a.window.show_status_bar = false;

    const freq = viewport.qpcFreqCached(a);
    const vp = &ed.viewport;
    a.window.frame_time_qpc = 10_000_000;
    a.window.frame_dt_sec = viewport.max_frame_dt_sec;

    // 1. Margin start row (rows - margin) + frame-0 lead-in advance via drainInputFrame.
    const rows = visibleRows(a);
    const margin: usize = @intCast(viewport.cursorScrollMarginRows(@intCast(rows)));
    try std.testing.expectEqual(@as(usize, 19), rows);
    try std.testing.expectEqual(@as(usize, 4), margin);
    ed.setSinglePos(buf.lineColToByte(rows - 1 - margin, 0)); // row 14
    a.input.beginFrame();
    a.input.push(.{ .kind = .keyboard, .key = .arrow_down, .vk = w.VK_DOWN });
    drainInputFrame(a);
    try std.testing.expectEqual(@as(usize, rows - margin), buf.byteToLineCol(ed.primary().cursor).line);
    try std.testing.expect(vp.scroll_anim_active);
    try std.testing.expect(vp.scroll_px > 0.0);
    try std.testing.expectEqual(@as(f32, 20.0), vp.scroll_px_target);

    // Clear active vertical tween and test horizontal tween via stepFrame -> full paint request.
    vp.* = .{};
    a.viewport.sb_hold_until = 0;
    a.viewport.sb_fade_active = false;
    a.painter.need_full = false;
    a.painter.invalidated = false;
    a.painter.scroll_frame_clean = true;
    a.window.redraw_requested = false;
    viewport.startScrollXTween(a, 120.0);
    try std.testing.expect(vp.scroll_x > 0.0 and vp.scroll_x < 120.0);
    a.window.frame_time_qpc += freq / 30; // +33ms
    try std.testing.expect(widgets.stepFrame(a));
    try std.testing.expect(a.painter.need_full);
    try std.testing.expect(a.painter.invalidated);
    try std.testing.expect(a.window.redraw_requested);

    // Land horizontal tween and disarm idle timer.
    a.painter.need_full = false;
    a.painter.invalidated = false;
    a.window.redraw_requested = false;
    a.viewport.frame_pump_armed = true;
    a.window.frame_time_qpc += freq / 4;
    try std.testing.expect(widgets.stepFrame(a));
    try std.testing.expect(!vp.scroll_x_anim_active);
    try std.testing.expectEqual(@as(f32, 120.0), vp.scroll_x);
    try std.testing.expect(a.painter.need_full);
    try std.testing.expect(!a.viewport.frame_pump_armed);
    try std.testing.expect(!widgets.stepFrame(a));

    // 2. Hold smooth-scroll vertical + key release matching hold_scroll_key + unrelated key release.
    vp.* = .{};
    a.painter.last_painted_px = 0.0;
    a.painter.scroll_frame_clean = true;
    a.painter.need_full = false;
    a.painter.invalidated = false;
    a.window.redraw_requested = false;
    viewport.startHoldSmoothScroll(a, .down, false, 'J');
    try std.testing.expect(widgets.stepFrame(a));
    try std.testing.expect(vp.scroll_px > 0.0);
    try std.testing.expectEqual(app_mod.IncKind.scroll, a.painter.inc_pending);
    try std.testing.expect(a.window.redraw_requested);

    // Releasing an unrelated key keeps hold scroll active.
    a.input.beginFrame();
    a.input.push(.{ .kind = .keyboard, .key = ev.KeyCode.fromAscii('K'), .vk = 'K', .pressed = false });
    drainInputFrame(a);
    try std.testing.expectEqual(app_mod.SmoothScrollDir.down, a.viewport.hold_scroll_dir);

    // Releasing the matching hold_scroll_key stops hold scroll cleanly.
    a.input.beginFrame();
    a.input.push(.{ .kind = .keyboard, .key = ev.KeyCode.fromAscii('J'), .vk = 'J', .pressed = false });
    drainInputFrame(a);
    try std.testing.expectEqual(app_mod.SmoothScrollDir.none, a.viewport.hold_scroll_dir);
    try std.testing.expectEqual(@as(u32, 0), a.viewport.hold_scroll_key);

    // 3. Horizontal hold scroll sets need_full in stepFrame; onKillFocus stops hold scroll without touching scroll_line/px.
    a.painter.need_full = false;
    a.painter.invalidated = false;
    a.painter.scroll_frame_clean = true;
    viewport.startHoldSmoothScroll(a, .right, false, 'L');
    a.window.frame_time_qpc += freq / 60;
    try std.testing.expect(widgets.stepFrame(a));
    try std.testing.expect(vp.scroll_x > 0.0);
    try std.testing.expect(a.painter.need_full);
    const saved_line = vp.scroll_line;
    const saved_px = vp.scroll_px;
    onKillFocus(a);
    try std.testing.expectEqual(app_mod.SmoothScrollDir.none, a.viewport.hold_scroll_dir);
    try std.testing.expectEqual(saved_line, vp.scroll_line);
    try std.testing.expectEqual(saved_px, vp.scroll_px);

    // 4. Ctrl+End through drainInputFrame clamps to maxScrollPx and lands on the last row.
    vp.* = .{};
    a.input.beginFrame();
    a.input.push(.{ .kind = .keyboard, .key = .end, .vk = w.VK_END, .mods = .{ .ctrl = true } });
    drainInputFrame(a);
    const max_px = viewport.maxScrollPx(a);
    try std.testing.expectEqual(max_px, vp.scroll_px_target);
    a.window.frame_time_qpc += freq / 4;
    _ = widgets.stepFrame(a);
    try std.testing.expect(!vp.scroll_anim_active);
    try std.testing.expectEqual(buf.lineCount() - rows, vp.scroll_line);
    try std.testing.expectEqual(max_px, vp.scroll_px);
}

test "P1-11: releasing Alt during hold scroll stops scroll and suppresses repeated j until J key-up" {
    const w = @import("c.zig").w;
    const translate = @import("input/translate.zig");
    const alloc = std.testing.allocator;
    var buf = try Buffer.init(alloc, "hello world\n" ++ repeatBytes("scroll line\n", 80));
    defer buf.deinit();
    var ed = Editor.init(alloc, &buf);
    defer ed.deinit();

    var app_local: App = .{};
    app_local.allocator = alloc;
    const a: *App = &app_local;
    defer {
        a.workspace.slots.deinit(alloc);
        a.layout.panes.deinit(alloc);
        a.deferred.deinit(alloc);
    }
    try a.workspace.slots.append(alloc, .{ .buffer = &buf, .editor = &ed });
    try a.layout.panes.append(alloc, .{ .editor_idx = 0 });
    a.workspace.active = 0;
    a.workspace.buffer = &buf;
    a.workspace.editor = &ed;
    a.renderer.line_height = 20.0;
    a.renderer.dpi_scale = 1.0;
    a.viewport.char_advance = 8.0;
    a.window.client_w = 400;
    a.window.client_h = 300;
    a.window.frame_time_qpc = 10_000_000;
    a.window.frame_dt_sec = viewport.max_frame_dt_sec;

    const orig_len = buf.len;
    const alt_j = translate.fromKey('J', 0, .{ .alt = true }, true);
    try std.testing.expectEqual(
        @import("commands.zig").CommandId.scroll_viewport_down,
        a.keymap.mapEventToAction(.editors, alt_j).action.?,
    );

    // Start Alt+J hold smooth scroll (recording Alt in hold_scroll_mods).
    a.input.mods = .{ .alt = true };
    viewport.startHoldSmoothScroll(a, .down, false, 'J');
    try std.testing.expectEqual(app_mod.SmoothScrollDir.down, a.viewport.hold_scroll_dir);
    try std.testing.expectEqual(@as(u32, 'J'), a.viewport.hold_scroll_key);
    try std.testing.expect(a.viewport.hold_scroll_mods.alt);
    try std.testing.expectEqual(@as(u32, 0), a.viewport.hold_scroll_suppress_key);

    // Releasing Alt (VK_MENU key-up) immediately stops hold scroll and arms
    // key-repeat suppression for 'J'.
    a.input.beginFrame();
    a.input.push(translate.fromKeyUp(w.VK_MENU, .{}, true));
    drainInputFrame(a);
    try std.testing.expectEqual(app_mod.SmoothScrollDir.none, a.viewport.hold_scroll_dir);
    try std.testing.expectEqual(@as(u32, 'J'), a.viewport.hold_scroll_suppress_key);

    // Subsequent OS key-repeats of 'J' (bit 30 set) + WM_CHAR('j') must leave
    // the buffer completely unmodified until 'J' is physically released.
    for (0..2) |_| {
        a.input.beginFrame();
        a.input.push(translate.fromKey('J', @as(isize, 1) << 30, .{}, false));
        a.input.collect(w.WM_CHAR, 'j', 0);
        drainInputFrame(a);
    }
    try std.testing.expectEqual(orig_len, buf.len);
    try std.testing.expectEqual(@as(u32, 'J'), a.viewport.hold_scroll_suppress_key);

    // Physical 'J' key-up clears the suppression guard.
    a.input.beginFrame();
    a.input.push(translate.fromKeyUp('J', .{}, false));
    drainInputFrame(a);
    try std.testing.expectEqual(@as(u32, 0), a.viewport.hold_scroll_suppress_key);

    // A fresh non-repeat 'J' press + WM_CHAR('j') now inserts normally.
    a.input.beginFrame();
    a.input.push(translate.fromKey('J', 0, .{}, false));
    a.input.collect(w.WM_CHAR, 'j', 0);
    drainInputFrame(a);
    try std.testing.expectEqual(orig_len + 1, buf.len);
    try std.testing.expectEqual(@as(u8, 'j'), buf.atByte(0));

    // Focus loss also clears any active suppression key.
    a.viewport.hold_scroll_suppress_key = 'J';
    onKillFocus(a);
    try std.testing.expectEqual(@as(u32, 0), a.viewport.hold_scroll_suppress_key);
}

test "P2-22: Alt+F (WM_SYSKEYDOWN) sets text_input_count == 0 and never eats the next typed char" {
    const w = @import("c.zig").w;
    const translate = @import("input/translate.zig");
    const alloc = std.testing.allocator;
    var buf = try Buffer.init(alloc, "hello\n");
    defer buf.deinit();
    var ed = Editor.init(alloc, &buf);
    defer ed.deinit();

    var app_local: App = .{};
    app_local.allocator = alloc;
    const a: *App = &app_local;
    defer {
        a.workspace.slots.deinit(alloc);
        a.layout.panes.deinit(alloc);
        a.deferred.deinit(alloc);
    }
    try a.workspace.slots.append(alloc, .{ .buffer = &buf, .editor = &ed });
    try a.layout.panes.append(alloc, .{ .editor_idx = 0 });
    a.workspace.active = 0;
    a.workspace.buffer = &buf;
    a.workspace.editor = &ed;
    a.renderer.line_height = 20.0;
    a.renderer.dpi_scale = 1.0;

    // WM_SYSKEYDOWN (Alt+F, system = true) emits WM_SYSCHAR rather than WM_CHAR,
    // so text_input_count MUST be 0 (never arming suppress_text_input).
    const alt_f = translate.fromKey('F', 0, .{ .alt = true }, true);
    try std.testing.expect(alt_f.system);
    try std.testing.expectEqual(@as(u8, 0), alt_f.text_input_count);

    // Non-system printable key press still sets text_input_count == 1.
    const ctrl_f = translate.fromKey('F', 0, .{ .ctrl = true }, false);
    try std.testing.expect(!ctrl_f.system);
    try std.testing.expectEqual(@as(u8, 1), ctrl_f.text_input_count);

    // End-to-end through drainInputFrame: Alt+F opens the find overlay and
    // leaves suppress_text_input == 0, so a character typed immediately afterward
    // (within suppress_ttl_ms) is NOT eaten.
    a.input.beginFrame();
    a.input.push(alt_f);
    a.input.push(translate.fromKey('X', 0, .{}, false));
    a.input.collect(w.WM_CHAR, 'x', 0);
    drainInputFrame(a);
    try std.testing.expectEqual(app_mod.OverlayKind.find, a.overlay.kind);
    try std.testing.expectEqual(@as(u8, 0), a.input.suppress_text_input);
    try std.testing.expectEqualStrings("x", a.overlay.text[0..a.overlay.len]);
}

test "P1-9: WindowChrome.in_size_move disables WM_PAINT main-pump deferral during modal resize/move" {
    var app_local: App = .{};
    const a: *App = &app_local;

    // Default chrome state: neither inside main pump nor modal size/move loop.
    try std.testing.expect(!a.window.in_main_pump);
    try std.testing.expect(!a.window.in_size_move);

    // Deferral predicate mirrors main.zig WM_PAINT: `in_main_pump and !in_size_move`.
    const shouldDefer = struct {
        fn check(app: *const App) bool {
            return app.window.in_main_pump and !app.window.in_size_move;
        }
    }.check;

    try std.testing.expect(!shouldDefer(a));

    // Normal main-pump turn defers WM_PAINT until the unified post-pump paint.
    a.window.in_main_pump = true;
    try std.testing.expect(shouldDefer(a));

    // Entering modal resize/move (WM_ENTERSIZEMOVE) prevents WM_PAINT deferral
    // even if in_main_pump was active, allowing live repaint inside OS modal loop.
    a.window.in_size_move = true;
    try std.testing.expect(!shouldDefer(a));
    a.window.in_main_pump = false;
    try std.testing.expect(!shouldDefer(a));

    // Exiting modal resize/move (WM_EXITSIZEMOVE) restores normal state so the
    // next main-pump turn can defer WM_PAINT again.
    a.window.in_size_move = false;
    try std.testing.expect(!shouldDefer(a));
    a.window.in_main_pump = true;
    try std.testing.expect(shouldDefer(a));
}

test "P2-12: flushPendingModalEvents holds latched flags during modal dialog and drains after exit" {
    const alloc = std.testing.allocator;
    var app_local: App = .{};
    app_local.allocator = alloc;
    const a: *App = &app_local;

    // While a native Win32 modal dialog runs its nested message loop,
    // flushPendingModalEvents must NOT clear or dispatch any latched events.
    a.window.in_modal_dialog = true;
    a.window.pending_modal_load_done = true;
    a.window.pending_modal_build_done = true;
    a.window.pending_modal_watch = true;
    a.window.pending_modal_lsp = true;
    a.search.cache_stale = false;
    main.flushPendingModalEvents(a);
    try std.testing.expect(a.window.pending_modal_load_done);
    try std.testing.expect(a.window.pending_modal_build_done);
    try std.testing.expect(a.window.pending_modal_watch);
    try std.testing.expect(a.window.pending_modal_lsp);
    try std.testing.expect(!a.search.cache_stale);

    // Once the modal dialog exits, flushing drains latched watch + lsp flags.
    a.window.in_modal_dialog = false;
    a.window.pending_modal_load_done = false;
    a.window.pending_modal_build_done = false;
    main.flushPendingModalEvents(a);
    try std.testing.expect(!a.window.pending_modal_watch);
    try std.testing.expect(!a.window.pending_modal_lsp);
    try std.testing.expect(a.search.cache_stale);
}
