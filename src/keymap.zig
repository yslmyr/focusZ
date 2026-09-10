// focus default keymap + command dispatch; state lives in App (app.zig).
const std = @import("std");
const win32 = @import("win32.zig");
const render = @import("render.zig");
const file_io = @import("file_io.zig");
const commands = @import("commands.zig");
const wchar = @import("wchar.zig");
const palette = @import("palette.zig");
const build = @import("build.zig");
const regex = @import("regex.zig");
const theme = @import("theme.zig");
const highlight = @import("highlight.zig");
const langs_data = @import("langs_data.zig");
const app_mod = @import("app.zig");

const App = app_mod.App;
const cursor_history = app_mod.cursor_history;
const closed_max = app_mod.closed_max;
const w = win32.w;

const viewport = @import("viewport.zig");

const VK_OEM_PLUS: u32 = 0xBB;
const VK_OEM_MINUS: u32 = 0xBD;
const VK_OEM_2: u32 = 0xBF; // /?
const VK_OEM_COMMA: u32 = 0xBC;
const VK_OEM_4: u32 = 0xDB; // [
const VK_OEM_6: u32 = 0xDD; // ]

const activateBuffer = @import("editor_manager.zig").activateBuffer;
const activatePane = @import("editor_manager.zig").activatePane;
const afterEdit = @import("editor_manager.zig").afterEdit;
const clampScroll = @import("viewport.zig").clampScroll;
const clipboardCopy = @import("editor_manager.zig").clipboardCopy;
const closeActivePane = @import("editor_manager.zig").closeActivePane;
const closeBuffer = @import("editor_manager.zig").closeBuffer;
const closeOverlay = @import("overlay.zig").closeOverlay;
const configFilePath = @import("theme_manager.zig").configFilePath;
const convertIndentation = @import("editor_manager.zig").convertIndentation;
const cursorHistoryPush = @import("editor_manager.zig").cursorHistoryPush;
const doCopy = @import("editor_manager.zig").doCopy;
const doCut = @import("editor_manager.zig").doCut;
const doPaste = @import("editor_manager.zig").doPaste;
const freeSearchCache = @import("search.zig").freeSearchCache;
const gotoBuildError = @import("build_panel.zig").gotoBuildError;
const runBuildIndex = @import("build_panel.zig").runBuildIndex;
const killRunningBuild = @import("build_panel.zig").killRunningBuild;
const invalidate = @import("paint.zig").invalidate;
const isWordChar = @import("search.zig").isWordChar;
const openBufferList = @import("editor_manager.zig").openBufferList;
const openFile = @import("editor_manager.zig").openFile;
const openOverlay = @import("overlay.zig").openOverlay;
const openProjectPalette = @import("search.zig").openProjectPalette;
const openSearchPalette = @import("search.zig").openSearchPalette;
const overlayCommit = @import("overlay.zig").overlayCommit;
const paneCount = @import("viewport.zig").paneCount;
const promptSaveAs = @import("editor_manager.zig").promptSaveAs;
const rebuildRendererResources = @import("theme_manager.zig").rebuildRendererResources;
const refreshFileList = @import("search.zig").refreshFileList;
const refreshThemeList = @import("theme_manager.zig").refreshThemeList;
const saveFile = @import("editor_manager.zig").saveFile;
const scrollToLineTarget = @import("viewport.zig").scrollToLineTarget;
const splitPane = @import("editor_manager.zig").splitPane;
const stripCrlf = @import("editor_manager.zig").stripCrlf;
const updateTitle = @import("editor_manager.zig").updateTitle;
const visibleRows = @import("viewport.zig").visibleRows;
/// Palette callbacks: the palette passes its App pointer to every host
/// callback, so these are plain functions again (no context plumbing).
pub fn paletteCommand(a: *App, cmd: commands.Command) void {
    executeFocusCommand(a, a.window.hwnd, cmd.id);
}

pub fn paletteOpenFile(a: *App, path: []const u8) void {
    openFile(a, path) catch {};
    afterEdit(a, a.window.hwnd);
}

pub fn paletteChooseLanguage(a: *App, name: []const u8) void {
    for (langs_data.langs) |l| {
        if (std.mem.eql(u8, l.name, name)) {
            highlight.active_lang = &l;
            if (a.window.hwnd != null) invalidate(a, a.window.hwnd.?);
            return;
        }
    }
}

/// Handle one WM_KEYDOWN against focus's default bindings; returns true when
/// consumed. Chord prefixes arm `app.overlay.chord`, the next key resolves it.
pub fn focusKeymap(a: *App, hwnd: w.HWND, vk: u32, ctrl: bool, alt: bool, shift: bool) bool {
    // User bindings from focus-config ([[keymap]]) take priority over the
    // hard-coded focus defaults; scanned newest-first so later config files
    // (project overrides global) win, matching focus's first-match-wins.
    {
        var i = a.key_bindings.len;
        while (i > 0) {
            i -= 1;
            const b = a.key_bindings[i];
            if (b.vk == vk and b.ctrl == ctrl and b.alt == alt and b.shift == shift) {
                executeFocusCommand(a, hwnd, b.action);
                return true;
            }
        }
    }
    // key_binding entries inside [[build commands]] (focus:
    // add_keymap_for_build_command — bound build commands run directly)
    {
        var i = a.build_bindings.len;
        while (i > 0) {
            i -= 1;
            const bb = a.build_bindings[i];
            const combo = bb.combo;
            if (combo.vk == vk and combo.ctrl == ctrl and combo.alt == alt and combo.shift == shift) {
                runBuildIndex(a, hwnd, bb.index);
                return true;
            }
        }
    }
    const C = commands.CommandId;

    if (a.overlay.chord != .none) {
        const armed = a.overlay.chord;
        a.overlay.chord = .none;
        const cmd: ?C = switch (armed) {
            .close_pane => switch (vk) {
                w.VK_LEFT => .close_left_pane,
                w.VK_RIGHT => .close_right_pane,
                w.VK_UP => .close_top_pane,
                w.VK_DOWN => .close_bottom_pane,
                else => null,
            },
            .move_editor => switch (vk) {
                w.VK_LEFT => .move_editor_left,
                w.VK_RIGHT => .move_editor_right,
                w.VK_UP => .move_editor_top,
                w.VK_DOWN => .move_editor_bottom,
                w.VK_RETURN => .keep_editor,
                else => null,
            },
            .split => switch (vk) {
                w.VK_LEFT => .split_left,
                w.VK_RIGHT => .split_right,
                w.VK_UP => .split_top,
                w.VK_DOWN => .split_bottom,
                else => null,
            },
            .duplicate => switch (vk) {
                w.VK_LEFT => .duplicate_editor_left,
                w.VK_RIGHT => .duplicate_editor_right,
                w.VK_UP => .duplicate_editor_top,
                w.VK_DOWN => .duplicate_editor_bottom,
                else => null,
            },
            .none => null,
        };
        if (cmd) |c| {
            executeFocusCommand(a, hwnd, c);
            return true;
        }
        return false;
    }

    if (ctrl and alt) {
        if (shift) {
            // Ctrl-Alt-Shift-Arrows: switch panes
            const c: ?C = switch (vk) {
                w.VK_LEFT => .switch_to_left_pane,
                w.VK_RIGHT => .switch_to_right_pane,
                w.VK_UP => .switch_to_top_pane,
                w.VK_DOWN => .switch_to_bottom_pane,
                else => null,
            };
            if (c) |cc| {
                executeFocusCommand(a, hwnd, cc);
                return true;
            }
            return false;
        }
        const c: ?C = switch (vk) {
            'W' => blk: {
                a.overlay.chord = .close_pane;
                break :blk null;
            },
            'S' => blk: {
                a.overlay.chord = .move_editor;
                break :blk null;
            },
            'X' => blk: {
                a.overlay.chord = .split;
                break :blk null;
            },
            'D' => blk: {
                a.overlay.chord = .duplicate;
                break :blk null;
            },
            'P' => .switch_to_project,
            'A' => .select_all_occurrences,
            w.VK_UP => .scroll_viewport_up,
            w.VK_DOWN => .scroll_viewport_down,
            w.VK_LEFT => .scroll_viewport_left,
            w.VK_RIGHT => .scroll_viewport_right,
            'N' => .open_another_editor_instance,
            else => null,
        };
        if (c) |cc| {
            executeFocusCommand(a, hwnd, cc);
            return true;
        }
        return a.overlay.chord != .none; // prefix armed: consumed
    }

    if (ctrl and !alt) {
        const c: ?C = if (shift) switch (vk) {
            'Z' => .redo,
            'S' => .save_as,
            'F' => .search_in_project,
            'D' => .duplicate_lines,
            'J' => .join_lines_no_spaces_in_between,
            'A' => .select_all_occurrences,
            'O' => .navigate_to_file_from_root,
            'P' => .show_commands,
            'W' => .close_pane,
            'L' => .toggle_expand,
            'T' => .reopen_closed_editor,
            'N' => .create_new_file_in_side_pane,
            VK_OEM_COMMA => .duplicate_editor,
            w.VK_RETURN => .new_line_above_without_breaking,
            w.VK_TAB => .focus_previous_ui_element,
            else => null,
        } else switch (vk) {
            'X' => .cut,
            'C' => .copy,
            'V' => .paste,
            'Z' => .undo,
            'Y' => .move_selection_to_next_word,
            'A' => .select_all,
            'S' => .save,
            'W' => .close_editor,
            'K' => .cut_to_end_of_line,
            'D' => .select_word_or_create_another_cursor,
            'R' => .revert_select_word_or_create_another_cursor,
            'F' => .search_in_buffer,
            'H' => .replace_in_buffer,
            'G' => .go_to_line,
            'P' => .open_file_by_name,
            'O' => .navigate_to_file,
            'N' => .create_new_file,
            'J' => .join_lines,
            'U' => .change_case_cycle,
            'L' => .select_line,
            'M' => .jump_to_matching_bracket,
            'B' => .toggle_build_panel,
            'T' => .reopen_closed_editor,
            VK_OEM_2 => .toggle_comment,
            VK_OEM_4 => .unindent,
            VK_OEM_6 => .indent,
            VK_OEM_PLUS => .increase_font_size,
            VK_OEM_MINUS => .decrease_font_size,
            '0' => .reset_font_size_to_default,
            '1' => .switch_to_pane_1,
            '2' => .switch_to_pane_2,
            '3' => .switch_to_pane_3,
            '4' => .switch_to_pane_4,
            w.VK_HOME => .jump_to_file_start,
            w.VK_END => .jump_to_file_end,
            w.VK_TAB => .switch_between_open_files,
            w.VK_PRIOR => .go_to_previous_buffer,
            w.VK_NEXT => .go_to_next_buffer,
            w.VK_BACK => .delete_left_by_character_type_fast,
            w.VK_DELETE => .delete_right_by_character_type_fast,
            w.VK_RETURN => .new_line_below_without_breaking,
            else => null,
        };
        if (c) |cc| {
            executeFocusCommand(a, hwnd, cc);
            return true;
        }
        return false;
    }

    if (alt and !ctrl) {
        if (shift) {
            const c: ?C = switch (vk) {
                'I' => .add_cursors_to_line_ends,
                'L' => .toggle_line_numbers,
                w.VK_UP => .create_cursor_above,
                w.VK_DOWN => .create_cursor_below,
                'W' => .close_other_panes,
                'N' => .open_another_editor_instance,
                else => null,
            };
            if (c) |cc| {
                executeFocusCommand(a, hwnd, cc);
                return true;
            }
            return false;
        }
        const c: ?C = switch (vk) {
            'X' => .show_commands,
            'F' => .search_in_buffer_dropdown_mode,
            0x73 => .quit, // VK_F4
            'A' => .align_cursors,
            'V' => .move_cursor_to_viewport_center,
            'Z' => .toggle_line_wrap,
            'K' => .scroll_viewport_up,
            'J' => .scroll_viewport_down,
            'E' => .scroll_viewport_up_fast,
            'D' => .scroll_viewport_down_fast,
            'H' => .scroll_viewport_left,
            'L' => .scroll_viewport_right,
            w.VK_PRIOR => .scroll_viewport_up_fast,
            w.VK_NEXT => .scroll_viewport_down_fast,
            VK_OEM_MINUS => .cursor_go_back,
            VK_OEM_PLUS => .cursor_go_forward,
            else => null,
        };
        if (c) |cc| {
            executeFocusCommand(a, hwnd, cc);
            return true;
        }
        return false;
    }

    // no modifiers
    const c: ?C = switch (vk) {
        w.VK_F11 => .toggle_fullscreen,
        w.VK_F8 => .go_to_next_build_error,
        w.VK_RETURN => .open_entry,
        w.VK_TAB => .focus_next_ui_element,
        w.VK_DELETE => .delete_right_char,
        else => null,
    };
    if (shift and vk == w.VK_F8) {
        executeFocusCommand(a, hwnd, .go_to_previous_build_error);
        return true;
    }
    if (c) |cc| {
        executeFocusCommand(a, hwnd, cc);
        return true;
    }
    return false;
}

pub fn executeCommand(a: *App, hwnd: w.HWND, cmd: commands.Command) void {
    executeFocusCommand(a, hwnd, cmd.id);
}

pub fn openPaletteFiles(a: *App) void {
    refreshFileList(
        a,
    ) catch {};
    a.palette.file_list = a.search.file_list;
    a.palette.open(.files);
}

pub fn executeFocusCommand(a: *App, hwnd: w.HWND, cmd: commands.CommandId) void {
    const shift = w.GetKeyState(w.VK_SHIFT) < 0;
    switch (cmd) {
        .do_nothing => {},

        // ---- app / workspace ----
        .quit => w.PostQuitMessage(0),
        .open_another_editor_instance => {
            var exe_buf: [1024]u16 = undefined;
            const n = w.GetModuleFileNameW(null, &exe_buf, exe_buf.len);
            if (n > 0) {
                var si = std.mem.zeroes(w.STARTUPINFOW);
                si.cb = @sizeOf(w.STARTUPINFOW);
                var pi = std.mem.zeroes(w.PROCESS_INFORMATION);
                var cmd_line: [1100]u16 = @splat(0);
                @memcpy(cmd_line[0..n], exe_buf[0..n]);
                cmd_line[n] = 0;
                if (w.CreateProcessW(null, &cmd_line, null, null, 0, 0, null, null, &si, &pi) != 0) {
                    _ = w.CloseHandle(pi.hProcess);
                    _ = w.CloseHandle(pi.hThread);
                }
            }
        },
        .open_project, .switch_to_project => openProjectPalette(
            a,
        ),
        .close_project => {
            if (a.layout.project_root) |pr| {
                a.allocator.free(pr);
                a.layout.project_root = null;
            }
        },
        .reload_workspace => {
            refreshFileList(
                a,
            ) catch {};
            freeSearchCache(a);
        },
        .choose_theme => {
            refreshThemeList(
                a,
            );
            a.palette.theme_list = a.themes.list;
            a.palette.open(.themes);
        },
        .edit_current_theme => {
            // Open every available theme (focus opens the ACTIVE one; we have
            // no persistent theme setting yet, so offer the first found).
            if (a.themes.list.len > 0) openFile(a, a.themes.list[0]) catch {};
        },
        .choose_language => a.palette.open(.languages),
        .open_projects_directory, .open_global_config, .open_project_config, .show_default_config => {
            const rel: []const u8 = switch (cmd) {
                .open_projects_directory => "projects",
                .open_global_config => "global.focus-config",
                .open_project_config => "focus-config",
                else => "..\\config\\default.focus-config",
            };
            if (configFilePath(a.allocator, rel)) |path| {
                defer a.allocator.free(path);
                openFile(a, path) catch {
                    // project config may live in the CWD
                    openFile(a, rel) catch {};
                };
            }
        },
        .toggle_fullscreen => {
            // focus toggle_fullscreen (Window_Creation/windows.jai): remember
            // rect+styles, strip WS_CAPTION|WS_THICKFRAME (+ dialog edges) and
            // cover the whole monitor; restore everything on the way back.
            a.window.fullscreen = !a.window.fullscreen;
            if (a.window.fullscreen) {
                a.window.fs_saved_style = w.GetWindowLongW(hwnd, w.GWL_STYLE);
                a.window.fs_saved_ex_style = w.GetWindowLongW(hwnd, w.GWL_EXSTYLE);
                var wr = w.RECT{ .left = 0, .top = 0, .right = 0, .bottom = 0 };
                _ = w.GetWindowRect(hwnd, &wr);
                a.window.fs_saved_rect = wr;
                _ = w.SetWindowLongW(hwnd, w.GWL_STYLE, a.window.fs_saved_style & ~@as(i32, w.WS_CAPTION | w.WS_THICKFRAME));
                const bare_ex = a.window.fs_saved_ex_style & ~@as(
                    i32,
                    w.WS_EX_DLGMODALFRAME | w.WS_EX_WINDOWEDGE | w.WS_EX_CLIENTEDGE | w.WS_EX_STATICEDGE,
                );
                _ = w.SetWindowLongW(hwnd, w.GWL_EXSTYLE, bare_ex);
                const mon = w.MonitorFromWindow(hwnd, w.MONITOR_DEFAULTTONEAREST);
                var mi = std.mem.zeroes(w.MONITORINFO);
                mi.cbSize = @sizeOf(w.MONITORINFO);
                if (w.GetMonitorInfoW(mon, &mi) != 0) {
                    _ = w.SetWindowPos(
                        hwnd,
                        w.HWND_TOP,
                        mi.rcMonitor.left,
                        mi.rcMonitor.top,
                        mi.rcMonitor.right - mi.rcMonitor.left,
                        mi.rcMonitor.bottom - mi.rcMonitor.top,
                        w.SWP_NOZORDER | w.SWP_NOACTIVATE | w.SWP_FRAMECHANGED,
                    );
                }
            } else {
                _ = w.SetWindowLongW(hwnd, w.GWL_STYLE, a.window.fs_saved_style);
                _ = w.SetWindowLongW(hwnd, w.GWL_EXSTYLE, a.window.fs_saved_ex_style);
                const sr = a.window.fs_saved_rect;
                _ = w.SetWindowPos(
                    hwnd,
                    w.HWND_TOP,
                    sr.left,
                    sr.top,
                    sr.right - sr.left,
                    sr.bottom - sr.top,
                    w.SWP_FRAMECHANGED,
                );
            }
        },
        .toggle_status_bar => {
            a.window.show_status_bar = !a.window.show_status_bar;
            clampScroll(
                a,
            );
        },
        .toggle_build_panel => {
            a.build.visible = !a.build.visible;
            clampScroll(
                a,
            );
        },
        .toggle_build_panel_focus => {
            a.build.visible = true;
            clampScroll(
                a,
            );
        },
        .build_kill_running_command => killRunningBuild(a, hwnd),
        .build_clear_output => {
            a.build.out.clearRetainingCapacity();
            a.build.text = &.{};
            a.build.error_count = 0;
        },
        .show_troubleshooting_info => {},

        // ---- palettes / dialogs ----
        .show_commands => a.palette.open(.commands),
        .search_in_buffer, .search_in_buffer_dropdown_mode => openOverlay(a, .find),
        .replace_in_buffer => openOverlay(a, .replace),
        .search_in_project => openSearchPalette(
            a,
        ),
        .go_to_line => openOverlay(a, .go_to_line),
        .open_file_by_name => openPaletteFiles(
            a,
        ),
        .navigate_to_file, .navigate_to_file_from_root => openPaletteFiles(
            a,
        ),
        .switch_between_open_files => openBufferList(
            a,
        ),

        // ---- clipboard / basic edits ----
        .copy => {
            // focus semantics: no selection copies the WHOLE LINE. The old
            // early-return made plain Ctrl+C a no-op — the legacy switch's
            // doCopy was unreachable because this keymap consumes the key
            // first. Copy mutates nothing either way, so return before the
            // shared afterEdit below: its ensureCursorVisible would snap the
            // viewport to fully reveal the caret line, jumping the view on a
            // mere copy when the last line sits half-visible.
            if (a.workspace.editor.hasSelection()) {
                const text = a.allocator.alloc(u8, a.workspace.editor.selection().end - a.workspace.editor.selection().start) catch return;
                defer a.allocator.free(text);
                const copied = a.workspace.buffer.copyRange(a.workspace.editor.selection().start, a.workspace.editor.selection().end, text);
                clipboardCopy(a, copied);
            } else {
                doCopy(a);
            }
            return;
        },
        .cut => doCut(a, hwnd),
        .paste => doPaste(a, hwnd),
        .undo => a.workspace.editor.undo() catch {},
        .redo => a.workspace.editor.redo() catch {},
        .select_word => _ = a.workspace.editor.selectWordOrAddCursor(a.workspace.buffer) catch {},
        .select_all => a.workspace.editor.selectAll(),
        .swap_selections => a.workspace.editor.swapSelections(),
        .toggle_expand => a.workspace.editor.collapseSelection(),

        // ---- movement ----
        .move_up => a.workspace.editor.moveUp(shift),
        .move_up_fast => a.workspace.editor.moveUp(shift), // fast == page in this port
        .move_up_one_page => {
            const rows = visibleRows(
                a,
            );
            const lc = a.workspace.buffer.byteToLineCol(a.workspace.editor.cursor);
            const target = lc.line -| rows;
            a.workspace.editor.cursor = a.workspace.buffer.lineColToByte(target, a.workspace.editor.desired_col);
            if (!shift) a.workspace.editor.anchor = a.workspace.editor.cursor;
        },
        .move_down => a.workspace.editor.moveDown(shift),
        .move_down_fast => a.workspace.editor.moveDown(shift),
        .move_down_one_page => {
            const rows = visibleRows(
                a,
            );
            const lc = a.workspace.buffer.byteToLineCol(a.workspace.editor.cursor);
            const target = @min(lc.line + rows, a.workspace.buffer.lineCount() -| 1);
            a.workspace.editor.cursor = a.workspace.buffer.lineColToByte(target, a.workspace.editor.desired_col);
            if (!shift) a.workspace.editor.anchor = a.workspace.editor.cursor;
        },
        .move_left => a.workspace.editor.moveLeft(shift),
        .move_left_by_character_type, .move_left_by_character_type_fast, .move_left_through_word_throttled, .move_left_through_word => {
            // word-left: to the start of the previous word
            var pos = a.workspace.editor.cursor;
            const prev = a.workspace.buffer.prevChar(pos);
            if (prev == pos) return;
            pos = prev;
            // skip whitespace back, then non-word back
            while (pos > 0) {
                const p2 = a.workspace.buffer.prevChar(pos);
                if (!isWordChar(a.workspace.buffer.atByte(p2))) break;
                pos = p2;
            }
            while (pos > 0) {
                const p2 = a.workspace.buffer.prevChar(pos);
                if (isWordChar(a.workspace.buffer.atByte(p2))) break;
                pos = p2;
            }
            a.workspace.editor.cursor = pos;
            if (!shift) a.workspace.editor.anchor = pos;
        },
        .move_right => a.workspace.editor.moveRight(shift),
        .move_right_by_character_type, .move_right_by_character_type_fast, .move_right_through_word_throttled, .move_right_through_word => {
            var pos = a.workspace.editor.cursor;
            while (pos < a.workspace.buffer.len and !isWordChar(a.workspace.buffer.atByte(pos))) pos = a.workspace.buffer.nextChar(pos);
            while (pos < a.workspace.buffer.len and isWordChar(a.workspace.buffer.atByte(pos))) pos = a.workspace.buffer.nextChar(pos);
            a.workspace.editor.cursor = pos;
            if (!shift) a.workspace.editor.anchor = pos;
        },
        .jump_to_line_start => a.workspace.editor.moveHome(shift),
        .jump_to_line_end => a.workspace.editor.moveEnd(shift),
        .jump_to_file_start => {
            a.workspace.editor.cursor = 0;
            if (!shift) a.workspace.editor.anchor = 0;
        },
        .jump_to_file_end => {
            a.workspace.editor.cursor = a.workspace.buffer.len;
            if (!shift) a.workspace.editor.anchor = a.workspace.buffer.len;
        },
        .jump_to_matching_bracket => {
            cursorHistoryPush(a, a.workspace.editor.cursor);
            a.workspace.editor.jumpToMatchingBracket(a.workspace.buffer);
        },
        .move_up_to_empty_line => a.workspace.editor.moveToEmptyLine(a.workspace.buffer, true, shift),
        .move_down_to_empty_line => a.workspace.editor.moveToEmptyLine(a.workspace.buffer, false, shift),

        // ---- deletion ----
        .delete_left_char => {
            if (a.workspace.editor.cursorCount() > 1) a.workspace.editor.backspaceMulti() catch {} else a.workspace.editor.backspace() catch {};
        },
        .delete_left_by_character_type, .delete_left_by_character_type_fast, .delete_left_through_word, .delete_left_through_word_throttled => {
            const start = a.workspace.editor.cursor;
            const wcmd = .move_left_through_word;
            executeFocusCommand(a, hwnd, wcmd);
            if (a.workspace.editor.cursor < start) a.workspace.editor.deleteRangePublic(a.workspace.editor.cursor, start) catch {};
        },
        .delete_right_char => {
            if (a.workspace.editor.cursorCount() > 1) {
                a.workspace.editor.deleteForwardMulti() catch {};
            } else {
                a.workspace.editor.deleteForward() catch {};
            }
        },
        .delete_right_by_character_type, .delete_right_by_character_type_fast, .delete_right_through_word, .delete_right_through_word_throttled => {
            const start = a.workspace.editor.cursor;
            executeFocusCommand(a, hwnd, .move_right_through_word);
            if (a.workspace.editor.cursor > start) a.workspace.editor.deleteRangePublic(start, a.workspace.editor.cursor) catch {};
        },
        .delete_to_start_of_line => a.workspace.editor.deleteToLineStart(a.workspace.buffer) catch {},
        .delete_to_end_of_line => a.workspace.editor.deleteToLineEnd(a.workspace.buffer) catch {},
        .cut_to_start_of_line => {
            var buf: [64 * 1024]u8 = undefined;
            const text = a.workspace.editor.cutToLineStart(a.workspace.buffer, &buf) catch return;
            clipboardCopy(a, text);
        },
        .cut_to_end_of_line => {
            var buf: [64 * 1024]u8 = undefined;
            const text = a.workspace.editor.cutToLineEnd(a.workspace.buffer, &buf) catch return;
            clipboardCopy(a, text);
        },

        // ---- font ----
        .increase_font_size => {
            a.window.font_size_pt = @min(a.window.font_size_pt + 1.0, 40.0);
            rebuildRendererResources(
                a,
            );
            clampScroll(
                a,
            );
        },
        .decrease_font_size => {
            a.window.font_size_pt = @max(a.window.font_size_pt - 1.0, 8.0);
            rebuildRendererResources(
                a,
            );
            clampScroll(
                a,
            );
        },
        .reset_font_size_to_default => {
            a.window.font_size_pt = 14.0;
            rebuildRendererResources(
                a,
            );
            clampScroll(
                a,
            );
        },

        .strip_trailing_whitespace => a.workspace.editor.stripTrailingWhitespace(a.workspace.buffer) catch {},

        // ---- editors open/close ----
        .close_editor => closeBuffer(a, hwnd),
        .close_other_editors_in_pane, .keep_editor => {
            // close every other buffer shown in the panes
            var i: usize = a.workspace.buffers.items.len - 1;
            while (i > 0) : (i -= 1) {
                if (i != a.workspace.active) {
                    a.workspace.active = i;
                    closeBuffer(a, hwnd);
                }
            }
            if (a.workspace.active != 0) {
                a.workspace.active = 0;
                activateBuffer(a, 0);
            }
        },
        .close_all_editors => {
            while (a.workspace.buffers.items.len > 1) {
                a.workspace.active = 1;
                closeBuffer(a, hwnd);
            }
            a.workspace.active = 0;
            closeBuffer(a, hwnd); // drops to a fresh untitled buffer
        },
        .reopen_closed_editor => {
            if (a.workspace.closed_len == 0) return;
            const idx = (a.workspace.closed_next + closed_max - 1) % closed_max;
            const path = a.workspace.closed_paths[idx];
            openFile(a, path) catch {};
            a.workspace.closed_next = idx;
            a.workspace.closed_len -= 1;
        },

        // ---- panes ----
        .close_pane => closeActivePane(
            a,
        ),
        .close_left_pane => if (a.layout.panes.items.len > 1 and !a.layout.two_vertical) {
            _ = a.layout.panes.orderedRemove(0);
            activatePane(a, 0);
        },
        .close_right_pane => if (a.layout.panes.items.len > 1 and !a.layout.two_vertical) {
            _ = a.layout.panes.orderedRemove(1);
            activatePane(a, 0);
        },
        .close_top_pane => if (a.layout.panes.items.len > 1 and a.layout.two_vertical) {
            _ = a.layout.panes.orderedRemove(0);
            activatePane(a, 0);
        },
        .close_bottom_pane => if (a.layout.panes.items.len > 1 and a.layout.two_vertical) {
            _ = a.layout.panes.orderedRemove(1);
            activatePane(a, 0);
        },
        .close_other_panes => {
            while (a.layout.panes.items.len > 1) {
                _ = a.layout.panes.orderedRemove(a.layout.panes.items.len - 1);
            }
            activatePane(a, 0);
        },
        .close_dialog, .escape => {
            if (a.overlay.kind != .none) {
                closeOverlay(
                    a,
                );
            } else {
                a.workspace.editor.clearExtraCursors();
            }
        },
        .go_to_next_build_error, .go_to_next_build_error_in_side_pane => gotoBuildError(a, hwnd, true),
        .go_to_previous_build_error, .go_to_previous_build_error_in_side_pane => gotoBuildError(a, hwnd, false),
        .focus_next_ui_element => activatePane(a, (a.layout.active_pane + 1) % paneCount(
            a,
        )),
        .focus_previous_ui_element => activatePane(a, (a.layout.active_pane + paneCount(
            a,
        ) - 1) % paneCount(
            a,
        )),
        .open_entry => {
            if (a.overlay.kind == .files) overlayCommit(a, hwnd);
        },
        .open_entry_in_side_pane => {
            if (a.overlay.kind == .files) {
                splitPane(a, false);
                overlayCommit(a, hwnd);
            }
        },
        .switch_to_left_pane, .switch_to_top_pane => activatePane(a, 0),
        .switch_to_right_pane, .switch_to_bottom_pane, .switch_to_side_pane => activatePane(a, @min(1, a.layout.panes.items.len - 1)),
        .switch_to_pane_1 => activatePane(a, 0),
        .switch_to_pane_2 => activatePane(a, @min(1, a.layout.panes.items.len - 1)),
        .switch_to_pane_3 => activatePane(a, @min(2, a.layout.panes.items.len - 1)),
        .switch_to_pane_4 => activatePane(a, @min(3, a.layout.panes.items.len - 1)),
        .switch_to_pane_5, .switch_to_pane_6, .switch_to_pane_7, .switch_to_pane_8, .switch_to_pane_9, .switch_to_pane_10 => {},

        // ---- multi-cursor / selection ----
        .select_word_or_create_another_cursor => _ = a.workspace.editor.selectWordOrAddCursor(a.workspace.buffer) catch {},
        .revert_select_word_or_create_another_cursor => a.workspace.editor.removeLastExtraCursor(),
        .move_selection_to_next_word => a.workspace.editor.moveSelectionToNextWord(a.workspace.buffer) catch {},
        .select_all_occurrences => a.workspace.editor.selectAllOccurrences(a.workspace.buffer) catch {},
        .create_cursor_above => a.workspace.editor.createCursorRelative(a.workspace.buffer, true),
        .create_cursor_below => a.workspace.editor.createCursorRelative(a.workspace.buffer, false),
        .create_cursors_around => {
            a.workspace.editor.createCursorRelative(a.workspace.buffer, true);
            a.workspace.editor.createCursorRelative(a.workspace.buffer, false);
        },
        .align_cursors => a.workspace.editor.alignCursors(a.workspace.buffer) catch {},
        .change_case_to_upper => a.workspace.editor.changeCase(a.workspace.buffer, .upper) catch {},
        .change_case_to_lower => a.workspace.editor.changeCase(a.workspace.buffer, .lower) catch {},
        .change_case_to_caps => a.workspace.editor.changeCase(a.workspace.buffer, .caps) catch {},
        .change_case_cycle => a.workspace.editor.changeCaseCycle(a.workspace.buffer) catch {},
        .add_cursors_to_line_ends => a.workspace.editor.addCursorsToLineEnds(a.workspace.buffer),
        .add_cursors_to_line_starts => a.workspace.editor.addCursorsToLineStarts(a.workspace.buffer),
        .remove_additional_cursors => a.workspace.editor.clearExtraCursors(),

        // ---- line ops ----
        .duplicate_lines => a.workspace.editor.duplicateLinesBelow(a.workspace.buffer) catch {},
        .delete_line_and_go_up => a.workspace.editor.deleteLineAndGoUp(a.workspace.buffer) catch {},
        .delete_line => a.workspace.editor.deleteLine(a.workspace.buffer) catch {},
        .move_selected_lines_up => a.workspace.editor.moveLines(a.workspace.buffer, true) catch {},
        .move_selected_lines_down => a.workspace.editor.moveLines(a.workspace.buffer, false) catch {},
        .join_lines => a.workspace.editor.joinLines(a.workspace.buffer) catch {},
        .join_lines_no_spaces_in_between => a.workspace.editor.joinLinesTight(a.workspace.buffer) catch {},
        .sort_lines => a.workspace.editor.sortLines(a.workspace.buffer) catch {},
        .indent_or_go_to_next_tabstop => a.workspace.editor.insertText("    ") catch {},
        .unindent, .indent => {
            const do_indent = cmd == .indent;
            if (do_indent) {
                a.workspace.editor.indentLines(a.workspace.buffer) catch {};
            } else {
                a.workspace.editor.unindentLines(a.workspace.buffer) catch {};
            }
        },
        .autoindent_region => a.workspace.editor.autoindentRegion(a.workspace.buffer) catch {},
        .toggle_comment => a.workspace.editor.toggleComment(a.workspace.buffer) catch {},
        .toggle_block_comment => {
            // wrap the selection (or word) in /* */ like focus
            const sel = a.workspace.editor.selection();
            var out_buf: [33000]u8 = undefined;
            const text = a.workspace.buffer.copyRange(sel.start, sel.end, out_buf[2 .. 2 + @min(sel.end - sel.start, 32000)]);
            const total = 4 + text.len;
            if (total >= out_buf.len) return;
            out_buf[0] = '/';
            out_buf[1] = '*';
            out_buf[2 + text.len] = '*';
            out_buf[3 + text.len] = '/';
            a.workspace.editor.anchor = sel.start;
            a.workspace.editor.cursor = sel.end;
            a.workspace.editor.insertText(out_buf[0..total]) catch {};
        },
        .select_line => a.workspace.editor.selectLine(a.workspace.buffer),

        // ---- viewport ----
        .scroll_viewport_up, .scroll_viewport_up_fast => {
            const rows = visibleRows(
                a,
            );
            scrollToLineTarget(a, a.workspace.editor.viewport.scroll_line -| (if (cmd == .scroll_viewport_up_fast) rows else 1));
        },
        .scroll_viewport_down, .scroll_viewport_down_fast => {
            const rows = visibleRows(
                a,
            );
            scrollToLineTarget(a, a.workspace.editor.viewport.scroll_line + (if (cmd == .scroll_viewport_down_fast) rows else 1));
        },
        .scroll_viewport_left => {
            a.workspace.editor.viewport.scroll_x = @max(a.workspace.editor.viewport.scroll_x - 40.0 * a.renderer.dpi_scale, 0);
        },
        .scroll_viewport_right => a.workspace.editor.viewport.scroll_x += 40.0 * a.renderer.dpi_scale,
        .center_viewport_on_cursor => {
            const lc = a.workspace.buffer.byteToLineCol(a.workspace.editor.cursor);
            const rows = visibleRows(
                a,
            );
            scrollToLineTarget(a, @intFromFloat(@as(f32, @floatFromInt(lc.line)) - @as(f32, @floatFromInt(rows)) / 2.0));
        },
        .move_cursor_to_viewport_center => {
            const lc = a.workspace.buffer.byteToLineCol(a.workspace.editor.cursor);
            const rows = visibleRows(
                a,
            );
            const target_line = a.workspace.editor.viewport.scroll_line + rows / 2;
            a.workspace.editor.cursor = a.workspace.buffer.lineColToByte(@min(target_line, a.workspace.buffer.lineCount() -| 1), lc.col);
            a.workspace.editor.anchor = a.workspace.editor.cursor;
        },

        // ---- buffers / files ----
        .break_line => a.workspace.editor.insertNewlineAutoIndent(a.workspace.buffer) catch {},
        .new_line_below_without_breaking => a.workspace.editor.newLineBelow(a.workspace.buffer) catch {},
        .new_line_above_without_breaking => a.workspace.editor.newLineAbove(a.workspace.buffer) catch {},
        .create_new_file, .create_new_file_in_side_pane => {
            if (cmd == .create_new_file_in_side_pane) splitPane(a, false);
            openFile(a, "") catch {};
        },
        .cursor_go_back => {
            if (a.workspace.cursor_hist_pos > 1) {
                a.workspace.cursor_hist_pos -= 1;
                const pos = a.workspace.cursor_hist[(a.workspace.cursor_hist_pos - 1) % cursor_history];
                a.workspace.editor.cursor = @min(pos, a.workspace.buffer.len);
                a.workspace.editor.anchor = a.workspace.editor.cursor;
            }
        },
        .cursor_go_forward => {
            if (a.workspace.cursor_hist_pos < a.workspace.cursor_hist_len) {
                a.workspace.cursor_hist_pos += 1;
                const pos = a.workspace.cursor_hist[(a.workspace.cursor_hist_pos - 1) % cursor_history];
                a.workspace.editor.cursor = @min(pos, a.workspace.buffer.len);
                a.workspace.editor.anchor = a.workspace.editor.cursor;
            }
        },
        .go_to_previous_buffer => activateBuffer(a, (a.workspace.active + a.workspace.buffers.items.len - 1) % a.workspace.buffers.items.len),
        .go_to_next_buffer => activateBuffer(a, (a.workspace.active + 1) % a.workspace.buffers.items.len),
        .toggle_line_wrap => {
            a.layout.line_wrap = !a.layout.line_wrap;
            a.painter.strip_salt +%= 0x9E3779B97F4A7C15;
            clampScroll(
                a,
            );
        },
        .toggle_line_numbers, .toggle_pane_numbers => a.window.show_line_numbers = !a.window.show_line_numbers,
        .toggle_indent_guides => a.window.show_indent_guides = !a.window.show_indent_guides,
        .copy_current_line_info => {
            const lc = a.workspace.buffer.byteToLineCol(a.workspace.editor.cursor);
            var buf: [128]u8 = undefined;
            const info = std.fmt.bufPrint(&buf, "{s}:{d}:{d}", .{
                a.workspace.file_paths.items[a.workspace.active] orelse "untitled", lc.line + 1, lc.col + 1,
            }) catch return;
            clipboardCopy(a, info);
        },
        .copy_current_file_path => {
            if (a.workspace.file_paths.items[a.workspace.active]) |path| clipboardCopy(a, path);
        },
        .indentation_detect_from_buffer_contents => {}, // the port always uses 4-space indent
        .indentation_use_defaults_for_buffer => {},
        .indentation_convert_to_tabs_for_buffer => convertIndentation(a, true),
        .indentation_convert_to_spaces_for_buffer => convertIndentation(a, false),
        .reload_from_disk => {
            const path = a.workspace.file_paths.items[a.workspace.active] orelse return;
            var wbuf: [1024:0]u16 = @splat(0);
            const n = std.unicode.utf8ToUtf16Le(wbuf[0..], path) catch return;
            wbuf[n] = 0;
            const content = file_io.loadFile(a.allocator, @ptrCast(&wbuf)) catch return;
            defer a.allocator.free(content);
            const norm = stripCrlf(content);
            a.workspace.buffer.replaceAll(content[0..norm.len]) catch {};
            a.workspace.had_crlf.items[a.workspace.active] = norm.had_crlf;
        },
        .convert_buffer_to_crlf => {
            if (a.workspace.had_crlf.items.len > a.workspace.active) a.workspace.had_crlf.items[a.workspace.active] = true;
            a.workspace.editor.dirty = true;
        },
        .convert_buffer_to_lf => {
            if (a.workspace.had_crlf.items.len > a.workspace.active) a.workspace.had_crlf.items[a.workspace.active] = false;
            a.workspace.editor.dirty = true;
        },
        .save => saveFile(
            a,
        ) catch {},
        .save_as => {
            const picked = promptSaveAs(
                a,
            ) orelse return;
            if (a.workspace.file_paths.items[a.workspace.active]) |old| a.allocator.free(old);
            a.workspace.file_paths.items[a.workspace.active] = picked;
            updateTitle(a, hwnd);
            saveFile(
                a,
            ) catch {};
        },
        .save_all => {
            var i: usize = 0;
            while (i < a.workspace.buffers.items.len) : (i += 1) {
                if (a.workspace.file_paths.items[i] != null and a.workspace.editors.items[i].dirty) {
                    const saved = a.workspace.active;
                    a.workspace.active = i;
                    saveFile(
                        a,
                    ) catch {};
                    a.workspace.active = saved;
                }
            }
            updateTitle(a, hwnd);
        },
        .open_file_directory => {
            const path = a.workspace.file_paths.items[a.workspace.active] orelse return;
            const dir = std.fs.path.dirname(path) orelse return;
            var wbuf: [1024:0]u16 = @splat(0);
            const n = std.unicode.utf8ToUtf16Le(wbuf[0..], dir) catch return;
            wbuf[n] = 0;
            _ = w.ShellExecuteW(hwnd, null, @ptrCast(&wbuf), null, null, 1);
        },
        .move_current_file => {
            const path = a.workspace.file_paths.items[a.workspace.active] orelse return;
            const picked = promptSaveAs(
                a,
            ) orelse return;
            defer a.allocator.free(picked);
            // save to the new path, then remove the old file
            var wbuf: [1024:0]u16 = @splat(0);
            const n = std.unicode.utf8ToUtf16Le(wbuf[0..], path) catch return;
            wbuf[n] = 0;
            const saved_active = a.workspace.active;
            const saved_path = a.workspace.file_paths.items[a.workspace.active];
            a.workspace.file_paths.items[a.workspace.active] = picked;
            saveFile(
                a,
            ) catch {
                a.workspace.file_paths.items[a.workspace.active] = saved_path;
                _ = saved_active;
                return;
            };
            _ = w.DeleteFileW(@ptrCast(&wbuf));
            a.workspace.file_paths.items[a.workspace.active] = a.allocator.dupe(u8, picked) catch saved_path;
            updateTitle(a, hwnd);
        },
        .delete_current_file => {
            const path = a.workspace.file_paths.items[a.workspace.active] orelse return;
            var wbuf: [1024:0]u16 = @splat(0);
            const n = std.unicode.utf8ToUtf16Le(wbuf[0..], path) catch return;
            wbuf[n] = 0;
            _ = w.DeleteFileW(@ptrCast(&wbuf));
            a.workspace.file_paths.items[a.workspace.active] = null;
            updateTitle(a, hwnd);
        },

        // ---- splits ----
        .split_left, .split_right => splitPane(a, false),
        .split_top, .split_bottom => splitPane(a, true),
        .duplicate_editor, .duplicate_editor_left, .duplicate_editor_right, .duplicate_editor_top, .duplicate_editor_bottom => {
            splitPane(a, cmd == .duplicate_editor_top or cmd == .duplicate_editor_bottom);
            a.layout.panes.items[a.layout.panes.items.len - 1].editor_idx = a.workspace.active;
            activatePane(a, a.layout.panes.items.len - 1);
        },
        .move_editor_left, .move_editor_right, .move_editor_top, .move_editor_bottom => {
            if (a.layout.panes.items.len < 2) return;
            const other: usize = if (a.layout.active_pane == 0) 1 else 0;
            a.layout.panes.items[other].editor_idx = a.workspace.active;
            activatePane(a, other);
        },
        .rotate_panes_clockwise, .rotate_panes_counterclockwise => {
            if (a.layout.panes.items.len < 2) return;
            const first = a.layout.panes.items[0].editor_idx;
            a.layout.panes.items[0].editor_idx = a.layout.panes.items[1].editor_idx;
            a.layout.panes.items[1].editor_idx = first;
        },
        .center_pane_splitter, .center_all_pane_splitters => {}, // the port always splits 50/50

        // ---- file dialog / search dialog aux actions ----
        .open_entry_in_explorer => {
            if (a.overlay.kind == .files and a.search.file_list.len > 0 and a.overlay.select < a.search.file_list.len) {
                const p = a.search.file_list[a.overlay.select];
                const full = if (a.search.file_list_root.len > 0)
                    (std.fs.path.join(a.allocator, &.{ a.search.file_list_root, p }) catch return)
                else
                    a.allocator.dupe(u8, p) catch return;
                defer a.allocator.free(full);
                var wbuf: [1024:0]u16 = @splat(0);
                const n = std.unicode.utf8ToUtf16Le(wbuf[0..], full) catch return;
                wbuf[n] = 0;
                _ = w.ShellExecuteW(hwnd, null, @ptrCast(&wbuf), null, null, 1);
            }
        },
        .open_directory, .pop_directory => {}, // handled inside the palette itself
        .toggle_case_sensitive, .toggle_whole_word, .toggle_regex_search => {
            // These act on the open search dialog (focus); forward the
            // corresponding Alt-hotkey to the palette window.
            if (a.palette.visible and a.palette.mode == .search) {
                const key: w.WPARAM = switch (cmd) {
                    .toggle_case_sensitive => 'C',
                    .toggle_whole_word => 'W',
                    else => 'R',
                };
                _ = w.PostMessageW(a.palette.hwnd, w.WM_SYSKEYDOWN, key, @as(w.LPARAM, 1) << 29);
            }
        },
    }
    afterEdit(a, hwnd);
}
