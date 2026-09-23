// Command execution (focus's handle_common_editor_action + editors_common_action
// table): ONE entry point, `execute(a, action)`, for every command the editor
// can run - the keymap (src/input/keymap.zig), the palette (Alt+X), the
// overlay command bar and the config-loaded bindings all funnel through it.
//
// Moved out of src/keymap.zig in P2b-2: the event layer does not import
// app.zig (hard-C), so the action tables live in the event layer while the
// action IMPLEMENTATIONS live here.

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
const cursor_history = app_mod.cursor_history;
const closed_max = app_mod.closed_max;
const w = @import("c.zig").w;
const platform = @import("platform/mod.zig");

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
const findNextMatch = @import("overlay.zig").findNextMatch;
const runBuild = @import("build_panel.zig").runBuild;
const freeSearchCache = @import("search.zig").freeSearchCache;
const gotoBuildError = @import("build_panel.zig").gotoBuildError;
const runBuildIndex = @import("build_panel.zig").runBuildIndex;
const killRunningBuild = @import("build_panel.zig").killRunningBuild;
const invalidate = @import("paint.zig").invalidate;
const isWordChar = @import("search.zig").isWordChar;
const newUntitledBuffer = @import("editor_manager.zig").newUntitledBuffer;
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
const saveFileNotify = @import("editor_manager.zig").saveFileNotify;
const notifySaveFailure = @import("editor_manager.zig").notifySaveFailure;
const scrollToLineTarget = @import("viewport.zig").scrollToLineTarget;
const splitPane = @import("editor_manager.zig").splitPane;
const stripCrlf = @import("editor_manager.zig").stripCrlf;
const updateTitle = @import("editor_manager.zig").updateTitle;
const visibleRows = @import("viewport.zig").visibleRows;

/// Palette callbacks: the palette passes its App pointer to every host
/// callback, so these are plain functions again (no context plumbing).
pub fn paletteCommand(a: *App, cmd: commands.Command) void {
    execute(a, cmd.id);
}

pub fn paletteOpenFile(a: *App, path: []const u8) void {
    openFile(a, path) catch {};
    afterEdit(a, a.window.hwnd);
}

pub fn paletteChooseLanguage(a: *App, name: []const u8) void {
    for (langs_data.langs) |l| {
        if (std.mem.eql(u8, l.name, name)) {
            highlight.active_lang = &l; // DEPRECATED global (tests)
            a.workspace.buffer.lang = &l;
            a.renderer.invalidateStrips(); // language changed with the same content: strips must not survive
            if (a.window.hwnd != null) invalidate(a, a.window.hwnd.?);
            return;
        }
    }
}

pub fn openPaletteFiles(a: *App) void {
    refreshFileList(
        a,
    ) catch {};
    a.palette.file_list = a.search.file_list;
    a.palette.open(.files);
}

/// Run a command bar / palette command (commands.CommandId wrapper).
pub fn executeCommand(a: *App, cmd: commands.Command) void {
    execute(a, cmd.id);
}

pub fn execute(a: *App, action: commands.CommandId) void {
    // Opt-in diagnostics (FOCUSZ_TRACE): one line per executed command. The
    // controlled driver asserts on this for keys whose effect is not a pixel
    // change (F8/Shift-F8 error navigation with no error list yet).
    render.trace("action {s}", .{@tagName(action)});
    const hwnd = a.window.hwnd;
    // Shift comes from the event that triggered the command (P2b-2): the
    // dispatcher installs the triggering event's modifiers on a.input before
    // calling in, so a batched press/release pair cannot leak the wrong shift
    // state into the command.
    const shift = a.input.mods.shift;
    switch (action) {
        .do_nothing => {},

        // ---- app / workspace ----
        // The single quit choke point (adversarial review r2, P0-6): posting
        // WM_QUIT here skipped WM_DESTROY entirely (no build shutdown, no
        // session save, no cleanup), and neither path asked about unsaved
        // buffers. requestQuit confirms when dirty and tears down via
        // DestroyWindow -> WM_DESTROY otherwise.
        .quit => @import("widgets/dialog.zig").requestQuit(a),
        .open_another_editor_instance => {
            platform.spawnSelf();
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
            const rel: []const u8 = switch (action) {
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
            platform.setFullscreen(
                .{ .handle = hwnd },
                a.window.fullscreen,
                &a.window.fs_saved_style,
                &a.window.fs_saved_ex_style,
                &a.window.fs_saved_rect,
            );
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
        // Wrap mode: Up/Down move by VISUAL row (wrap segment). The old
        // logical-line moveUp/Down skipped a whole wrapped line per
        // keypress (architecture review 2026-09-26, A4).
        .move_up => {
            if (a.layout.line_wrap) viewport.moveUpVisual(a, shift) else a.workspace.editor.moveUp(shift);
        },
        .move_up_fast => a.workspace.editor.moveUp(shift), // fast == page in this port
        .move_up_one_page => {
            // focus: PageUp moves the cursor up a page while the viewport
            // glides after it (same relative row). Wrap-aware: pages move in
            // VISUAL rows and the target row maps back to a logical line
            // (was logical-line math + desired_col here while the legacy
            // switch did visual rows — the behavior depended on which path
            // the key arrived through; architecture review 2026-09-26, A4).
            const rows = visibleRows(a);
            const lc0 = a.workspace.buffer.byteToLineCol(a.workspace.editor.cursor);
            const nl_row = viewport.cursorAbsRow(a, lc0) -| rows;
            const hit = viewport.rowToLineSeg(a, nl_row);
            a.workspace.editor.cursor = a.workspace.buffer.lineColToByte(hit.line, lc0.col);
            if (!shift) a.workspace.editor.anchor = a.workspace.editor.cursor;
            scrollToLineTarget(a, a.workspace.editor.viewport.scroll_line -| rows);
            invalidate(a, hwnd);
        },
        .move_down => {
            if (a.layout.line_wrap) viewport.moveDownVisual(a, shift) else a.workspace.editor.moveDown(shift);
        },
        .move_down_fast => a.workspace.editor.moveDown(shift),
        .move_down_one_page => {
            // Visual-row paging, mirroring .move_up_one_page (A4).
            const rows = visibleRows(a);
            const lc0 = a.workspace.buffer.byteToLineCol(a.workspace.editor.cursor);
            const nl_row = @min(viewport.cursorAbsRow(a, lc0) + rows, viewport.totalVisualRows(a) - 1);
            const hit = viewport.rowToLineSeg(a, nl_row);
            a.workspace.editor.cursor = a.workspace.buffer.lineColToByte(hit.line, lc0.col);
            if (!shift) a.workspace.editor.anchor = a.workspace.editor.cursor;
            scrollToLineTarget(a, a.workspace.editor.viewport.scroll_line + rows);
            invalidate(a, hwnd);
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
            execute(a, wcmd);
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
            execute(a, .move_right_through_word);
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
            var i: usize = a.workspace.slots.items.len - 1;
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
            while (a.workspace.slots.items.len > 1) {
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
            const opened = openFile(a, path);
            if (opened) {
                // openFile dupes the path; the history slot's copy ends here.
                a.allocator.free(path);
                a.workspace.closed_next = idx;
                a.workspace.closed_len -= 1;
            } else |_| {
                // failed reopen keeps the history entry for a later retry
            }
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
        // F3/F5 used to live only in the legacy VK switch (architecture
        // review 2026-09-26, A4).
        .find_next_match => findNextMatch(a),
        .build_default => runBuild(a, hwnd),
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
            const do_indent = action == .indent;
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
            scrollToLineTarget(a, a.workspace.editor.viewport.scroll_line -| (if (action == .scroll_viewport_up_fast) rows else 1));
        },
        .scroll_viewport_down, .scroll_viewport_down_fast => {
            const rows = visibleRows(
                a,
            );
            scrollToLineTarget(a, a.workspace.editor.viewport.scroll_line + (if (action == .scroll_viewport_down_fast) rows else 1));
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
            if (action == .create_new_file_in_side_pane) splitPane(a, false);
            // focus create_new_file makes an empty UNTITLED buffer. Passing ""
            // to openFile asked CreateFileW to open the empty path, which
            // always fails, so the command silently did nothing.
            newUntitledBuffer(a) catch {};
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
        .go_to_previous_buffer => activateBuffer(a, (a.workspace.active + a.workspace.slots.items.len - 1) % a.workspace.slots.items.len),
        .go_to_next_buffer => activateBuffer(a, (a.workspace.active + 1) % a.workspace.slots.items.len),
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
                a.workspace.slots.items[a.workspace.active].path orelse "untitled", lc.line + 1, lc.col + 1,
            }) catch return;
            clipboardCopy(a, info);
        },
        .copy_current_file_path => {
            if (a.workspace.slots.items[a.workspace.active].path) |path| clipboardCopy(a, path);
        },
        .indentation_detect_from_buffer_contents => {}, // the port always uses 4-space indent
        .indentation_use_defaults_for_buffer => {},
        .indentation_convert_to_tabs_for_buffer => convertIndentation(a, true),
        .indentation_convert_to_spaces_for_buffer => convertIndentation(a, false),
        .reload_from_disk => {
            const path = a.workspace.slots.items[a.workspace.active].path orelse return;
            var wbuf: [1024:0]u16 = @splat(0);
            const n = std.unicode.utf8ToUtf16Le(wbuf[0..], path) catch return;
            wbuf[n] = 0;
            const content = file_io.loadFile(a.allocator, @ptrCast(&wbuf)) catch return;
            defer a.allocator.free(content);
            const norm = stripCrlf(content);
            a.workspace.buffer.replaceAll(content[0..norm.len]) catch {};
            a.workspace.slots.items[a.workspace.active].had_crlf = norm.had_crlf;
        },
        .convert_buffer_to_crlf => {
            if (a.workspace.slots.items.len > a.workspace.active) a.workspace.slots.items[a.workspace.active].had_crlf = true;
            a.workspace.editor.dirty = true;
        },
        .convert_buffer_to_lf => {
            if (a.workspace.slots.items.len > a.workspace.active) a.workspace.slots.items[a.workspace.active].had_crlf = false;
            a.workspace.editor.dirty = true;
        },
        .save => saveFileNotify(
            a,
        ),
        .save_as => {
            const picked = promptSaveAs(
                a,
            ) orelse return;
            if (a.workspace.slots.items[a.workspace.active].path) |old| a.allocator.free(old);
            a.workspace.slots.items[a.workspace.active].path = picked;
            updateTitle(a, hwnd);
            saveFileNotify(
                a,
            );
        },
        .save_all => {
            var i: usize = 0;
            // activateBuffer, not a bare `active = i`: saveFile reads
            // a.workspace.buffer, which only activateBuffer swaps - the bare
            // index flip saved the CURRENT buffer's bytes into every dirty
            // file's path (same-class audit of the quit dialog's Save-All).
            const saved = a.workspace.active;
            while (i < a.workspace.slots.items.len) : (i += 1) {
                if (a.workspace.slots.items[i].path != null and a.workspace.slots.items[i].editor.dirty) {
                    activateBuffer(a, i);
                    saveFileNotify(
                        a,
                    );
                }
            }
            if (a.workspace.active != saved) activateBuffer(a, saved);
            updateTitle(a, hwnd);
        },
        .open_file_directory => {
            const path = a.workspace.slots.items[a.workspace.active].path orelse return;
            const dir = std.fs.path.dirname(path) orelse return;
            var wbuf: [1024:0]u16 = @splat(0);
            const n = std.unicode.utf8ToUtf16Le(wbuf[0..], dir) catch return;
            wbuf[n] = 0;
            _ = platform.shellExecute(hwnd, null, @ptrCast(&wbuf), null, null, 1);
        },
        .move_current_file => {
            const path = a.workspace.slots.items[a.workspace.active].path orelse return;
            const picked = promptSaveAs(
                a,
            ) orelse return;
            defer a.allocator.free(picked);
            // save to the new path, then remove the old file
            var wbuf: [1024:0]u16 = @splat(0);
            const n = std.unicode.utf8ToUtf16Le(wbuf[0..], path) catch return;
            wbuf[n] = 0;
            const saved_active = a.workspace.active;
            const saved_path = a.workspace.slots.items[a.workspace.active].path;
            a.workspace.slots.items[a.workspace.active].path = picked;
            saveFile(
                a,
            ) catch |e| {
                notifySaveFailure(
                    a,
                    e,
                );
                a.workspace.slots.items[a.workspace.active].path = saved_path;
                _ = saved_active;
                return;
            };
            _ = platform.deleteFile(@ptrCast(&wbuf));
            a.workspace.slots.items[a.workspace.active].path = a.allocator.dupe(u8, picked) catch saved_path;
            updateTitle(a, hwnd);
        },
        .delete_current_file => {
            const path = a.workspace.slots.items[a.workspace.active].path orelse return;
            var wbuf: [1024:0]u16 = @splat(0);
            const n = std.unicode.utf8ToUtf16Le(wbuf[0..], path) catch return;
            wbuf[n] = 0;
            _ = platform.deleteFile(@ptrCast(&wbuf));
            a.workspace.slots.items[a.workspace.active].path = null;
            updateTitle(a, hwnd);
        },

        // ---- splits ----
        .split_left, .split_right => splitPane(a, false),
        .split_top, .split_bottom => splitPane(a, true),
        .duplicate_editor, .duplicate_editor_left, .duplicate_editor_right, .duplicate_editor_top, .duplicate_editor_bottom => {
            splitPane(a, action == .duplicate_editor_top or action == .duplicate_editor_bottom);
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
                platform.openPath(@ptrCast(&wbuf));
            }
        },
        .open_directory, .pop_directory => {}, // handled inside the palette itself
        .toggle_case_sensitive, .toggle_whole_word, .toggle_regex_search => {
            // These act on the open search dialog (focus). P4: a DIRECT call
            // instead of posting a synthetic WM_SYSKEYDOWN back into our own
            // message loop - same thread, same state, one hop fewer (and the
            // palette's own key table no longer needs a forwarding path).
            if (a.palette.visible and a.palette.mode == .search) {
                a.palette.toggleSearchOption(switch (action) {
                    .toggle_case_sensitive => .case_sensitive,
                    .toggle_whole_word => .whole_word,
                    else => .regex,
                });
            }
        },
    }
    afterEdit(a, hwnd);
}
