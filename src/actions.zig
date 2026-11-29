// Command execution (focus's handle_common_editor_action + editors_common_action
// table): ONE entry point, `execute(a, action)`, for every command the editor
// can run - the keymap (src/input/keymap.zig), the palette (Alt+X), the
// overlay command bar and the config-loaded bindings all funnel through it.
//
// Moved out of src/keymap.zig in P2b-2: the event layer does not import
// app.zig (hard-C), so the action tables live in the event layer while the
// action IMPLEMENTATIONS live here.

const std = @import("std");

const file_io = @import("file_io.zig");
const commands = @import("commands.zig");
const wchar = @import("wchar.zig");
const i18n = @import("i18n.zig");
const build = @import("build_system.zig");
const regex = @import("regex.zig");
const theme = @import("theme.zig");
const theme_manager = @import("theme_manager.zig");
const langs_data = @import("langs_data.zig");
const SmallBuf = @import("small_buf.zig").SmallBuf;
const editor_manager = @import("editor_manager.zig");
const paint = @import("paint.zig");
const search = @import("search.zig");
const projects = @import("projects.zig");
const build_run = @import("build_run.zig");
const overlay = @import("overlay.zig");
const app_mod = @import("app.zig");
const App = app_mod.App;
const closed_max = app_mod.closed_max;

const platform = @import("platform/mod.zig");

const viewport = @import("viewport.zig");

const VK_OEM_PLUS: u32 = 0xBB;
const VK_OEM_MINUS: u32 = 0xBD;
const VK_OEM_2: u32 = 0xBF; // /?
const VK_OEM_COMMA: u32 = 0xBC;
const VK_OEM_4: u32 = 0xDB; // [
const VK_OEM_6: u32 = 0xDD; // ]

fn reportErr(a: *App, op: []const u8, err: anyerror, key: i18n.Key) void {
    platform.trace("actions {s} failed: {}", .{ op, err });
    a.notify.push(i18n.t(key));
}

fn reportEditErr(a: *App, op: []const u8, err: anyerror) void {
    reportErr(a, op, err, .n_op_failed);
}

fn reportOpenErr(a: *App, op: []const u8, err: anyerror) void {
    reportErr(a, op, err, .n_open_failed);
}

fn reportRefreshErr(a: *App, op: []const u8, err: anyerror) void {
    reportErr(a, op, err, .n_refresh_failed);
}

/// Palette callbacks: the palette passes its App pointer to every host
/// callback, so these are plain functions again (no context plumbing).
pub fn paletteCommand(a: *App, cmd: commands.Command) void {
    execute(a, cmd.id);
}

pub fn paletteOpenFile(a: *App, path: []const u8) void {
    editor_manager.openFile(a, path) catch |err| {
        reportOpenErr(a, "paletteOpenFile", err);
        return;
    };
    editor_manager.afterEdit(a, a.window.hwnd);
}

/// Case-insensitive path equality for the same-file guard (r5 P2-11 fixed
/// for real, r6 P2-9): compare UTF-16 CODE UNITS after a BMP fold, because
/// NTFS case-folds on the wide form. The r5 attempt folded raw UTF-8 bytes
/// — Latin-1 case pairs live in the continuation bytes (0x80-0xBF), which
/// no fold branch touches, so every non-ASCII variant still fell through
/// to save+deleteFile. Paths longer than the stack buffer fall back to an
/// exact byte compare (registered residual: case-only renames of >1023
/// UTF-16-unit paths stay unprotected).
fn utf16UnitUpper(u: u16) u16 {
    if (u >= 'a' and u <= 'z') return u - 32;
    if (u >= 0xE0 and u <= 0xFE and u != 0xF7) return u - 32;
    return u;
}

fn pathsEqualCaseInsensitive(a_path: []const u8, b_path: []const u8) bool {
    var wa: [1024:0]u16 = undefined;
    var wb: [1024:0]u16 = undefined;
    const la = wchar.toUtf16Z(wa[0..], a_path) catch return std.mem.eql(u8, a_path, b_path);
    const lb = wchar.toUtf16Z(wb[0..], b_path) catch return std.mem.eql(u8, a_path, b_path);
    if (la != lb) return false;
    for (wa[0..la], wb[0..lb]) |ua, ub| {
        if (utf16UnitUpper(ua) != utf16UnitUpper(ub)) return false;
    }
    return true;
}

// ---- interface language (i18n): apply + persist (focused.lang follows
// the focused.theme convention — exe-dir-relative (P2-8), tiny, parse-tolerant).
pub fn saveUiLangPref(s: i18n.Setting) void {
    var path_buf: [1024 * 3]u8 = undefined;
    const pref_path = editor_manager.exeRelativePathBuf(&path_buf, i18n.pref_file);
    var wname: [1024:0]u16 = @splat(0);
    _ = wchar.toUtf16Z(wname[0..], pref_path) catch return;
    _ = platform.writeSmallFile(@ptrCast(&wname), i18n.settingBytes(s));
}

/// Startup preference; null keeps the default (system language).
/// Reads `<exe_dir>\focused.lang`, falling back to CWD `focused.lang` (P2-8).
pub fn loadUiLangPref(allocator: std.mem.Allocator) ?i18n.Setting {
    const content = editor_manager.loadExeRelativeFile(allocator, i18n.pref_file) orelse return null;
    defer allocator.free(content);
    return i18n.parseSetting(content);
}

/// Palette callback target: switch language, persist, and repaint the
/// localized chrome (confirm.zig reads i18n.lang dynamically).
pub fn applyUiLanguage(a: *App, s: i18n.Setting) void {
    _ = i18n.applySetting(s);
    saveUiLangPref(s);
    var msg: [96]u8 = undefined;
    const note = i18n.bufFmt(&msg, .n_lang, .{i18n.settingLabel(s)});
    a.notify.push(note);
    if (a.window.hwnd != null) paint.invalidate(a, a.window.hwnd.?);
}

pub fn paletteChooseLanguage(a: *App, name: []const u8) void {
    // iterate by POINTER into the const global: `|l|` copies each element
    // onto the stack, and the `&l` stored below was a dangling frame
    // pointer that tokenizeLineLang dereferenced every frame afterwards
    // (rectification re-review #3).
    for (&langs_data.langs) |*l| {
        if (std.mem.eql(u8, l.name, name)) {
            a.workspace.buffer.lang = l;
            a.renderer.invalidateStrips(); // language changed with the same content: strips must not survive
            if (a.window.hwnd != null) paint.invalidate(a, a.window.hwnd.?);
            return;
        }
    }
}

pub fn openPaletteFiles(a: *App) void {
    if (search.fileListMatchesCurrentRoot(a)) {
        if (a.search.file_list_stale and !a.search.indexing) {
            search.startRefreshFileListAsync(a, false);
        }
    } else if (!search.indexerMatchesCurrentRoot(a)) {
        search.startRefreshFileListAsync(a, true);
    }
    a.palette.file_list = a.search.file_list;
    a.palette.file_list_root = a.search.file_list_root;
    a.palette.files_loading = a.search.indexing;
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
    platform.trace("action {s}", .{@tagName(action)});
    const hwnd = a.window.hwnd;
    // Shift comes from the event that triggered the command (P2b-2): the
    // dispatcher installs the triggering event's modifiers on a.input before
    // calling in, so a batched press/release pair cannot leak the wrong shift
    // state into the command.
    // Non-column actions leave column box mode so a later Ctrl+Alt+Shift+Arrow
    // starts from the updated caret instead of stale box bounds.
    switch (action) {
        .column_select_up, .column_select_down, .column_select_left, .column_select_right => {},
        else => a.workspace.editor.col_sel = null,
    }
    const shift = a.input.mods.shift;
    switch (action) {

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
        .add_project => {
            projects.addProjectInteractive(a);
            return;
        },
        .delete_project => {
            projects.openDeleteProjectPalette(a);
            return;
        },
        .open_project, .switch_to_project => {
            projects.openSwitchProjectPalette(a);
            return;
        },
        .close_project => {
            projects.closeActiveProject(a);
            return;
        },
        .reload_workspace => {
            search.freeSearchCache(a);
            search.startRefreshFileListAsync(a, false);
            @import("config.zig").loadConfig(a);
            @import("lsp/manager.zig").onProjectSwitch(a);
        },
        .choose_theme => {
            theme_manager.refreshThemeList(
                a,
            );
            a.palette.theme_list = a.themes.list;
            a.palette.open(.themes);
        },
        .edit_current_theme => {
            if (theme_manager.resolveCurrentThemePath(a, a.allocator)) |path| {
                defer a.allocator.free(path);
                editor_manager.openFile(a, path) catch |err| reportOpenErr(a, "edit_current_theme", err);
            }
        },
        .choose_language => a.palette.open(.languages),
        .choose_interface_language => a.palette.open(.ui_langs),
        .open_projects_directory => {
            if (projects.registryFilePath(a.allocator)) |path| {
                defer a.allocator.free(path);
                var wbuf: [1024:0]u16 = @splat(0);
                if (wchar.toUtf16Z(wbuf[0..], path)) |_| {
                    if (!platform.fileExists(@ptrCast(&wbuf))) {
                        projects.saveRegistry(a);
                    }
                } else |_| {}
                editor_manager.openFile(a, path) catch |err| reportOpenErr(a, "open_projects_directory", err);
            } else |err| {
                reportOpenErr(a, "open_projects_directory", err);
            }
        },
        .open_project_config => {
            const root = a.layout.project_root orelse {
                a.notify.push(i18n.t(.n_project_no_active));
                return;
            };
            if (std.fs.path.join(a.allocator, &.{ root, "focus-config" })) |path| {
                defer a.allocator.free(path);
                var wbuf: [1024:0]u16 = @splat(0);
                if (wchar.toUtf16Z(wbuf[0..], path)) |_| {
                    if (!platform.fileExists(@ptrCast(&wbuf))) {
                        _ = platform.writeSmallFile(@ptrCast(&wbuf), "[0]\r\n[[settings]]\r\n");
                    }
                } else |_| {}
                editor_manager.openFile(a, path) catch |err| reportOpenErr(a, "open_project_config", err);
            } else |err| {
                reportOpenErr(a, "open_project_config", err);
            }
        },
        .open_global_config, .show_default_config => {
            const rel: []const u8 = if (action == .open_global_config) "global.focus-config" else platform.default_config_rel;
            if (theme_manager.configFilePath(a.allocator, rel)) |path| {
                defer a.allocator.free(path);
                editor_manager.openFile(a, path) catch {
                    editor_manager.openFile(a, rel) catch |err| reportOpenErr(a, @tagName(action), err);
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
            viewport.clampScroll(
                a,
            );
        },
        .toggle_build_panel => {
            a.build.visible = !a.build.visible;
            viewport.clampScroll(
                a,
            );
        },
        .toggle_build_panel_focus => {
            a.build.visible = true;
            viewport.clampScroll(
                a,
            );
        },
        .build_kill_running_command => build_run.killRunningBuild(a, hwnd),
        .build_clear_output => {
            a.build.out.clearRetainingCapacity();
            a.build.text = &.{};
            a.build.error_count = 0;
        },

        // ---- palettes / dialogs ----
        .show_commands => a.palette.open(.commands),
        .search_in_buffer, .search_in_buffer_dropdown_mode => overlay.openOverlay(a, .find),
        .replace_in_buffer => overlay.openOverlay(a, .replace),
        .search_in_project => search.openSearchPalette(
            a,
        ),
        .go_to_line => overlay.openOverlay(a, .go_to_line),
        .open_file_by_name => openPaletteFiles(
            a,
        ),
        .navigate_to_file, .navigate_to_file_from_root => openPaletteFiles(
            a,
        ),
        .switch_between_open_files => editor_manager.openBufferList(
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
            _ = editor_manager.copyRangeToClipboard(a);
            return;
        },
        .cut => editor_manager.doCut(a, hwnd),
        .paste => editor_manager.doPaste(a, hwnd),
        .undo => a.workspace.editor.undo() catch |err| reportEditErr(a, "undo", err), // flags surface in afterEdit (r6 P1-4)
        .redo => a.workspace.editor.redo() catch |err| reportEditErr(a, "redo", err),
        .cursor_undo => a.workspace.editor.cursorUndo(a.workspace.buffer) catch |err| reportEditErr(a, "cursor_undo", err),
        .select_word => a.workspace.editor.selectWordOrAddCursor(a.workspace.buffer) catch |err| reportEditErr(a, "select_word", err),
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
            const rows = viewport.visibleRows(a);
            if (a.layout.line_wrap) {
                viewport.moveVisualSteps(a, rows, true, shift);
            } else {
                a.workspace.editor.moveVerticalSteps(rows, true, shift);
            }
            const base = if (a.workspace.editor.viewport.scroll_anim_active)
                viewport.rowFromPx(a, a.workspace.editor.viewport.scroll_px_target)
            else
                a.workspace.editor.viewport.scroll_line;
            viewport.scrollToLineTarget(a, base -| rows);
            paint.invalidate(a, hwnd);
        },
        // .open_entry / .open_entry_in_side_pane committed the removed
        // in-window files overlay; the palette window handles its own Enter.
        .open_entry, .open_entry_in_side_pane => {},
        .move_down => {
            if (a.layout.line_wrap) viewport.moveDownVisual(a, shift) else a.workspace.editor.moveDown(shift);
        },
        .move_down_fast => a.workspace.editor.moveDown(shift),
        .move_down_one_page => {
            const rows = viewport.visibleRows(a);
            if (a.layout.line_wrap) {
                viewport.moveVisualSteps(a, rows, false, shift);
            } else {
                a.workspace.editor.moveVerticalSteps(rows, false, shift);
            }
            const base = if (a.workspace.editor.viewport.scroll_anim_active)
                viewport.rowFromPx(a, a.workspace.editor.viewport.scroll_px_target)
            else
                a.workspace.editor.viewport.scroll_line;
            viewport.scrollToLineTarget(a, base + rows);
            paint.invalidate(a, hwnd);
        },
        .move_left => a.workspace.editor.moveLeft(shift),
        .move_left_by_character_type, .move_left_by_character_type_fast => a.workspace.editor.moveByWord(a.workspace.buffer, false, false, shift),
        .move_left_through_word_throttled, .move_left_through_word => a.workspace.editor.moveByWord(a.workspace.buffer, false, true, shift),
        .move_right => a.workspace.editor.moveRight(shift),
        .move_right_by_character_type, .move_right_by_character_type_fast => a.workspace.editor.moveByWord(a.workspace.buffer, true, false, shift),
        .move_right_through_word_throttled, .move_right_through_word => a.workspace.editor.moveByWord(a.workspace.buffer, true, true, shift),
        .jump_to_line_start => a.workspace.editor.moveHome(shift),
        .jump_to_line_end => a.workspace.editor.moveEnd(shift),
        .jump_to_file_start => a.workspace.editor.moveToFileEdge(false, shift),
        .jump_to_file_end => a.workspace.editor.moveToFileEdge(true, shift),
        .jump_to_matching_bracket => {
            @import("history.zig").pushCurrentBeforeJump(a);
            a.workspace.editor.jumpToMatchingBracket(a.workspace.buffer);
        },
        .move_up_to_empty_line => a.workspace.editor.moveToEmptyLine(a.workspace.buffer, true, shift),
        .move_down_to_empty_line => a.workspace.editor.moveToEmptyLine(a.workspace.buffer, false, shift),

        // ---- deletion ----
        .delete_left_char => a.workspace.editor.backspace() catch |err| reportEditErr(a, "delete_left_char", err),
        .delete_left_by_character_type, .delete_left_by_character_type_fast, .delete_left_through_word, .delete_left_through_word_throttled => {
            a.workspace.editor.deleteWordLeft(a.workspace.buffer) catch |err| reportEditErr(a, "delete_word_left", err);
        },
        .delete_right_char => a.workspace.editor.deleteForward() catch |err| reportEditErr(a, "delete_right_char", err),
        .delete_right_by_character_type, .delete_right_by_character_type_fast, .delete_right_through_word, .delete_right_through_word_throttled => {
            a.workspace.editor.deleteWordRight(a.workspace.buffer) catch |err| reportEditErr(a, "delete_word_right", err);
        },
        .delete_to_start_of_line => a.workspace.editor.deleteToLineStart(a.workspace.buffer) catch |err| reportEditErr(a, "delete_to_start_of_line", err),
        .delete_to_end_of_line => a.workspace.editor.deleteToLineEnd(a.workspace.buffer) catch |err| reportEditErr(a, "delete_to_end_of_line", err),
        .cut_to_start_of_line => editor_manager.doCutLineSide(a, hwnd, false),
        .cut_to_end_of_line => editor_manager.doCutLineSide(a, hwnd, true),

        // ---- font ----
        .increase_font_size => {
            a.window.font_size_pt = @min(a.window.font_size_pt + 1.0, 40.0);
            theme_manager.rebuildRendererResources(
                a,
            );
            viewport.clampScroll(
                a,
            );
        },
        .decrease_font_size => {
            a.window.font_size_pt = @max(a.window.font_size_pt - 1.0, 8.0);
            theme_manager.rebuildRendererResources(
                a,
            );
            viewport.clampScroll(
                a,
            );
        },
        .reset_font_size_to_default => {
            a.window.font_size_pt = 14.0;
            theme_manager.rebuildRendererResources(
                a,
            );
            viewport.clampScroll(
                a,
            );
        },

        .strip_trailing_whitespace => a.workspace.editor.stripTrailingWhitespace(a.workspace.buffer) catch |err| reportEditErr(a, "strip_trailing_whitespace", err),

        // ---- editors open/close ----
        .close_editor => {
            // Ctrl+W on a dirty buffer goes through the unsaved-changes
            // confirm (focus's unsaved dialog on Ctrl+W); clean buffers
            // close directly. The confirm machinery (openClose/answer) was
            // complete but its only caller died with the legacy switch, so
            // Ctrl+W silently destroyed unsaved edits (rectification
            // re-review, P0 #1).
            if (a.workspace.editor.dirty) {
                @import("widgets/dialog.zig").openClose(a);
            } else {
                editor_manager.closeBuffer(a, hwnd);
            }
        },
        .close_other_editors_in_pane, .keep_editor => {
            // Close every other CLEAN buffer; dirty ones stay open instead
            // of being silently destroyed (fixes-recheck P1 #3 — the P0 fix
            // only covered single-buffer Ctrl+W).
            // The KEPT buffer is anchored by POINTER, not index: closeBuffer
            // shifts indices, and the old active INDEX can drift onto a
            // buffer that was supposed to be closed (fixes-recheck 新P2-2:
            // [A,B,C] active=A closed A and kept B).
            const keep_buf = a.workspace.slots.items[a.workspace.active].buffer;
            var skipped_dirty = false;
            var progressed = true;
            while (progressed) {
                progressed = false;
                for (a.workspace.slots.items, 0..) |slot, i| {
                    if (slot.buffer == keep_buf) continue;
                    if (slot.editor.dirty) {
                        // Report the REAL reason a slot survived (fixes-recheck
                        // r3 P3 #6: a split sibling of the kept buffer made the
                        // old !closed_any condition fire a false warning).
                        skipped_dirty = true;
                        continue;
                    }
                    a.workspace.active = i;
                    editor_manager.closeBuffer(a, hwnd);
                    progressed = true;
                    break;
                }
            }
            // re-locate the kept buffer by identity; fall back to 0 if the
            // sweep could not keep it (it was dirty — still open somewhere)
            var kept = false;
            for (a.workspace.slots.items, 0..) |slot, i| {
                if (slot.buffer == keep_buf) {
                    a.workspace.active = i;
                    editor_manager.activateBuffer(a, i);
                    kept = true;
                    break;
                }
            }
            if (!kept and a.workspace.slots.items.len > 0) {
                a.workspace.active = 0;
                editor_manager.activateBuffer(a, 0);
            }
            // Condition = "skipped a dirty slot" (fixes-recheck r3 P3 #6):
            // !closed_any fired a FALSE warning when the only "other" slot
            // was a split sibling of the kept buffer (nothing closed,
            // nothing dirty either).
            if (skipped_dirty) {
                a.notify.push(i18n.t(.n_close_others));
            }
        },
        .close_all_editors => {
            // Clean-only sweep (fixes-recheck P1 #3): every buffer whose
            // editor is clean closes; the sweep stops when only dirty ones
            // remain — they STAY open (data-loss guard), and the user is
            // told why the command apparently did nothing.
            var closed_any = false;
            var progressed = true;
            while (a.workspace.slots.items.len > 1 and progressed) {
                progressed = false;
                for (a.workspace.slots.items[1..], 1..) |slot, i| {
                    if (!slot.editor.dirty) {
                        a.workspace.active = i;
                        editor_manager.closeBuffer(a, hwnd);
                        closed_any = true;
                        progressed = true;
                        break;
                    }
                }
            }
            if (a.workspace.slots.items.len == 1 and !a.workspace.slots.items[0].editor.dirty) {
                a.workspace.active = 0;
                editor_manager.closeBuffer(a, hwnd); // drops to a fresh untitled buffer
            } else {
                if (!closed_any) a.notify.push(i18n.t(.n_close_all));
                if (a.workspace.slots.items.len > 0) {
                    a.workspace.active = 0;
                    editor_manager.activateBuffer(a, 0);
                }
            }
        },
        .reopen_closed_editor => {
            if (a.workspace.closed_len == 0) return;
            const idx = (a.workspace.closed_next + closed_max - 1) % closed_max;
            const path = a.workspace.closed_paths[idx];
            const opened = editor_manager.openFile(a, path);
            if (opened) {
                // openFile dupes the path; the history slot's copy ends here.
                a.allocator.free(path);
                a.workspace.closed_paths[idx] = &.{};
                a.workspace.closed_next = idx;
                a.workspace.closed_len -= 1;
            } else |err| {
                // failed reopen keeps the history entry for a later retry
                reportOpenErr(a, "reopen_closed_editor", err);
            }
        },

        // ---- panes ----
        .close_pane => editor_manager.closeActivePane(
            a,
        ),
        .close_left_pane => if (a.layout.panes.items.len > 1 and !a.layout.two_vertical) {
            _ = a.layout.panes.orderedRemove(0);
            editor_manager.activatePane(a, 0);
        },
        .close_right_pane => if (a.layout.panes.items.len > 1 and !a.layout.two_vertical) {
            _ = a.layout.panes.orderedRemove(1);
            editor_manager.activatePane(a, 0);
        },
        .close_top_pane => if (a.layout.panes.items.len > 1 and a.layout.two_vertical) {
            _ = a.layout.panes.orderedRemove(0);
            editor_manager.activatePane(a, 0);
        },
        .close_bottom_pane => if (a.layout.panes.items.len > 1 and a.layout.two_vertical) {
            _ = a.layout.panes.orderedRemove(1);
            editor_manager.activatePane(a, 0);
        },
        .close_other_panes => {
            while (a.layout.panes.items.len > 1) {
                _ = a.layout.panes.orderedRemove(a.layout.panes.items.len - 1);
            }
            editor_manager.activatePane(a, 0);
        },
        .close_dialog, .escape => {
            if (a.overlay.kind != .none) {
                overlay.closeOverlay(
                    a,
                );
            } else {
                a.workspace.editor.clearExtraCursors();
            }
        },
        .go_to_next_build_error, .go_to_next_build_error_in_side_pane => build_run.gotoBuildError(a, hwnd, true),
        .go_to_previous_build_error, .go_to_previous_build_error_in_side_pane => build_run.gotoBuildError(a, hwnd, false),
        // F3/F5 used to live only in the legacy VK switch (architecture
        // review 2026-09-26, A4).
        .find_next_match => overlay.findNextMatch(a),
        .build_default => build_run.runBuild(a, hwnd),
        .focus_next_ui_element => editor_manager.activatePane(a, (a.layout.active_pane + 1) % viewport.paneCount(
            a,
        )),
        .focus_previous_ui_element => editor_manager.activatePane(a, (a.layout.active_pane + viewport.paneCount(
            a,
        ) - 1) % viewport.paneCount(
            a,
        )),
        .switch_to_left_pane, .switch_to_top_pane => editor_manager.activatePane(a, 0),
        .switch_to_right_pane, .switch_to_bottom_pane, .switch_to_side_pane => editor_manager.activatePane(a, @min(1, a.layout.panes.items.len - 1)),
        .switch_to_pane_1 => editor_manager.activatePane(a, 0),
        .switch_to_pane_2 => editor_manager.activatePane(a, @min(1, a.layout.panes.items.len - 1)),
        .switch_to_pane_3 => editor_manager.activatePane(a, @min(2, a.layout.panes.items.len - 1)),
        .switch_to_pane_4 => editor_manager.activatePane(a, @min(3, a.layout.panes.items.len - 1)),

        // ---- multi-cursor / selection ----
        .select_word_or_create_another_cursor => a.workspace.editor.selectWordOrAddCursor(a.workspace.buffer) catch |err| reportEditErr(a, "select_word_or_create_another_cursor", err),
        .revert_select_word_or_create_another_cursor => a.workspace.editor.removeLastExtraCursor(),
        .move_selection_to_next_word => a.workspace.editor.moveSelectionToNextWord(a.workspace.buffer) catch |err| reportEditErr(a, "move_selection_to_next_word", err),
        .select_all_occurrences => a.workspace.editor.selectAllOccurrences(a.workspace.buffer) catch |err| reportEditErr(a, "select_all_occurrences", err),
        .create_cursor_above => a.workspace.editor.createCursorRelative(a.workspace.buffer, true),
        .create_cursor_below => a.workspace.editor.createCursorRelative(a.workspace.buffer, false),
        .create_cursors_around => {
            a.workspace.editor.createCursorRelative(a.workspace.buffer, true);
            a.workspace.editor.createCursorRelative(a.workspace.buffer, false);
        },
        .align_cursors => a.workspace.editor.alignCursors(a.workspace.buffer) catch |err| reportEditErr(a, "align_cursors", err), // overflow noted at the primitive, surfaced in afterEdit (r6 P1-4)
        .change_case_to_upper => a.workspace.editor.changeCase(a.workspace.buffer, .upper) catch |err| reportEditErr(a, "change_case_to_upper", err),
        .change_case_to_lower => a.workspace.editor.changeCase(a.workspace.buffer, .lower) catch |err| reportEditErr(a, "change_case_to_lower", err),
        .change_case_to_caps => a.workspace.editor.changeCase(a.workspace.buffer, .caps) catch |err| reportEditErr(a, "change_case_to_caps", err),
        .change_case_cycle => a.workspace.editor.changeCaseCycle(a.workspace.buffer) catch |err| reportEditErr(a, "change_case_cycle", err),
        .add_cursors_to_line_ends => a.workspace.editor.addCursorsToLineEnds(a.workspace.buffer),
        .add_cursors_to_line_starts => a.workspace.editor.addCursorsToLineStarts(a.workspace.buffer),
        .column_select_up => viewport.columnSelectStep(a, .up),
        .column_select_down => viewport.columnSelectStep(a, .down),
        .column_select_left => viewport.columnSelectStep(a, .left),
        .column_select_right => viewport.columnSelectStep(a, .right),
        .remove_additional_cursors => a.workspace.editor.clearExtraCursors(),

        // ---- line ops ----
        .duplicate_lines => a.workspace.editor.duplicateLinesBelow(a.workspace.buffer) catch |err| reportEditErr(a, "duplicate_lines", err),
        .delete_line_and_go_up => a.workspace.editor.deleteLineAndGoUp(a.workspace.buffer) catch |err| reportEditErr(a, "delete_line_and_go_up", err),
        .delete_line => a.workspace.editor.deleteLine(a.workspace.buffer) catch |err| reportEditErr(a, "delete_line", err),
        .move_selected_lines_up => a.workspace.editor.moveLines(a.workspace.buffer, true) catch |err| reportEditErr(a, "move_selected_lines_up", err),
        .move_selected_lines_down => a.workspace.editor.moveLines(a.workspace.buffer, false) catch |err| reportEditErr(a, "move_selected_lines_down", err),
        .join_lines => a.workspace.editor.joinLines(a.workspace.buffer) catch |err| reportEditErr(a, "join_lines", err),
        .join_lines_no_spaces_in_between => a.workspace.editor.joinLinesTight(a.workspace.buffer) catch |err| reportEditErr(a, "join_lines_no_spaces_in_between", err),
        .sort_lines => a.workspace.editor.sortLines(a.workspace.buffer) catch |err| reportEditErr(a, "sort_lines", err),
        .indent_or_go_to_next_tabstop => a.workspace.editor.indentOrNextTabstop(a.workspace.buffer, a.painter.tab_size) catch |err| reportEditErr(a, "indent_or_go_to_next_tabstop", err),
        .unindent, .indent => {
            if (action == .indent) {
                a.workspace.editor.indentLinesWithWidth(a.workspace.buffer, a.painter.tab_size) catch |err| reportEditErr(a, "indent", err);
            } else {
                a.workspace.editor.unindentLinesWithWidth(a.workspace.buffer, a.painter.tab_size) catch |err| reportEditErr(a, "unindent", err);
            }
        },
        .autoindent_region => a.workspace.editor.autoindentRegion(a.workspace.buffer) catch |err| reportEditErr(a, "autoindent_region", err),
        .toggle_comment => a.workspace.editor.toggleComment(a.workspace.buffer) catch |err| reportEditErr(a, "toggle_comment", err),
        .toggle_block_comment => a.workspace.editor.toggleBlockComment(a.workspace.buffer) catch |err| reportEditErr(a, "toggle_block_comment", err),
        .select_line => a.workspace.editor.selectLine(a.workspace.buffer),

        // ---- viewport ----
        .scroll_viewport_up, .scroll_viewport_up_fast => {
            const rows = viewport.visibleRows(
                a,
            );
            const base = if (a.workspace.editor.viewport.scroll_anim_active)
                viewport.rowFromPx(a, a.workspace.editor.viewport.scroll_px_target)
            else
                a.workspace.editor.viewport.scroll_line;
            viewport.scrollToLineTarget(a, base -| (if (action == .scroll_viewport_up_fast) rows else 1));
            paint.invalidateScroll(a, hwnd);
            return;
        },
        .scroll_viewport_down, .scroll_viewport_down_fast => {
            const rows = viewport.visibleRows(
                a,
            );
            const base = if (a.workspace.editor.viewport.scroll_anim_active)
                viewport.rowFromPx(a, a.workspace.editor.viewport.scroll_px_target)
            else
                a.workspace.editor.viewport.scroll_line;
            viewport.scrollToLineTarget(a, base + (if (action == .scroll_viewport_down_fast) rows else 1));
            paint.invalidateScroll(a, hwnd);
            return;
        },
        .scroll_viewport_left => {
            const vp = &a.workspace.editor.viewport;
            const next_x: f32 = if (a.layout.line_wrap)
                0
            else
                @max(vp.scroll_x - 40.0 * a.renderer.dpi_scale, 0);
            vp.scroll_x = next_x;
            vp.scroll_x_target = next_x;
            vp.scroll_x_anim_start = next_x;
            vp.scroll_x_anim_active = false;
            vp.scroll_x_frame_qpc = 0;
            paint.invalidate(a, hwnd);
            return;
        },
        .scroll_viewport_right => {
            const vp = &a.workspace.editor.viewport;
            const next_x: f32 = if (a.layout.line_wrap) 0 else vp.scroll_x + 40.0 * a.renderer.dpi_scale;
            vp.scroll_x = next_x;
            vp.scroll_x_target = next_x;
            vp.scroll_x_anim_start = next_x;
            vp.scroll_x_anim_active = false;
            vp.scroll_x_frame_qpc = 0;
            paint.invalidate(a, hwnd);
            return;
        },
        .center_viewport_on_cursor => {
            const lc = a.workspace.buffer.byteToLineCol(a.workspace.editor.focusCursor().cursor);
            const rows = viewport.visibleRows(
                a,
            );
            const row = if (a.layout.line_wrap) viewport.cursorAbsRow(a, lc) else lc.line;
            viewport.scrollToLineTarget(a, row -| (rows / 2));
            paint.invalidateScroll(a, hwnd);
            return;
        },
        .move_cursor_to_viewport_center => {
            const p0 = a.workspace.editor.primary();
            const lc = a.workspace.buffer.byteToLineCol(p0.cursor);
            const rows = viewport.visibleRows(
                a,
            );
            const target_line = a.workspace.editor.viewport.scroll_line + rows / 2;
            const pos = a.workspace.buffer.lineColToByte(@min(target_line, a.workspace.buffer.lineCount() -| 1), lc.col);
            a.workspace.editor.setPrimaryAt(pos, pos, p0.desired_col);
        },

        // ---- buffers / files ----
        .break_line => a.workspace.editor.insertNewlineAutoIndent(a.workspace.buffer) catch |err| reportEditErr(a, "break_line", err),
        .new_line_below_without_breaking => a.workspace.editor.newLineBelow(a.workspace.buffer) catch |err| reportEditErr(a, "new_line_below_without_breaking", err),
        .new_line_above_without_breaking => a.workspace.editor.newLineAbove(a.workspace.buffer) catch |err| reportEditErr(a, "new_line_above_without_breaking", err),
        .create_new_file, .create_new_file_in_side_pane => {
            if (action == .create_new_file_in_side_pane) editor_manager.splitPane(a, false);
            // focus create_new_file makes an empty UNTITLED buffer. Passing ""
            // to openFile asked CreateFileW to open the empty path, which
            // always fails, so the command silently did nothing.
            editor_manager.newUntitledBuffer(a) catch |err| reportEditErr(a, "newUntitledBuffer", err);
        },
        .cursor_go_back => editor_manager.goBack(a, hwnd),
        .lsp_goto_definition => @import("lsp/manager.zig").requestDefinition(a),
        .lsp_completion_trigger => @import("lsp/manager.zig").requestCompletion(a),
        .lsp_hover => {
            const lsp = @import("lsp/manager.zig");
            const slot_path = a.workspace.slots.items[a.workspace.active].path orelse return;
            if (!lsp.isLspPath(a, slot_path)) return;
            const c0 = (lsp.serverForPathPublic(a, slot_path) orelse return).client;
            // cursor byte offset -> (line, UTF-16 column) for the LSP position
            const protocol = @import("lsp/protocol.zig");
            const buf = a.workspace.buffer;
            const lc = buf.byteToLineCol(a.workspace.editor.focusCursor().cursor);
            var lb: SmallBuf(u8, 8192) = .{};
            defer lb.deinit();
            const content = buf.lineContentInto(lc.line, &lb);
            const col16: u32 = @intCast(protocol.byteToUtf16Units(content[0..@min(lc.col, content.len)]));
            const serial = a.nextLspHoverSerial();
            a.lsp_hover_serial = serial;
            c0.hover(serial, slot_path, @intCast(lc.line), col16) catch {
                // Best-effort: hover tooltip is advisory; omit on transport/OOM failure.
            };
        },
        .cursor_go_forward => editor_manager.goForward(a, hwnd),
        .go_to_previous_buffer => editor_manager.activateBuffer(a, (a.workspace.active + a.workspace.slots.items.len - 1) % a.workspace.slots.items.len),
        .go_to_next_buffer => editor_manager.activateBuffer(a, (a.workspace.active + 1) % a.workspace.slots.items.len),
        .toggle_line_wrap => {
            a.layout.line_wrap = !a.layout.line_wrap;
            a.painter.strip_salt +%= 0x9E3779B97F4A7C15;
            viewport.clampScroll(
                a,
            );
        },
        .toggle_line_numbers, .toggle_pane_numbers => a.window.show_line_numbers = !a.window.show_line_numbers,
        .toggle_indent_guides => a.window.show_indent_guides = !a.window.show_indent_guides,
        .copy_current_line_info => {
            const lc = a.workspace.buffer.byteToLineCol(a.workspace.editor.focusCursor().cursor);
            var buf: [2048]u8 = undefined;
            const info = std.fmt.bufPrint(&buf, "{s}:{d}:{d}", .{
                a.workspace.slots.items[a.workspace.active].path orelse "untitled", lc.line + 1, lc.col + 1,
            }) catch return;
            editor_manager.clipboardCopy(a, info);
        },
        .copy_current_file_path => {
            if (a.workspace.slots.items[a.workspace.active].path) |path| editor_manager.clipboardCopy(a, path);
        },
        .indentation_use_defaults_for_buffer => {},
        .indentation_convert_to_tabs_for_buffer => editor_manager.convertIndentation(a, true),
        .indentation_convert_to_spaces_for_buffer => editor_manager.convertIndentation(a, false),
        .reload_from_disk => {
            const path = a.workspace.slots.items[a.workspace.active].path orelse return;
            var wbuf: [1024:0]u16 = @splat(0);
            _ = wchar.toUtf16Z(wbuf[0..], path) catch return;
            var enc: file_io.Encoding = .utf8;
            const content = file_io.loadFileEnc(a.allocator, @ptrCast(&wbuf), &enc) catch return;
            defer a.allocator.free(content);
            const norm = editor_manager.stripCrlf(content);
            // Whole-buffer replacement that is NOT an edit. replaceAll is
            // atomic (alloc-then-swap): on failure the buffer is untouched —
            // RETURN, keeping the ledger, the metadata and the dirty flag as
            // they were (fixes-recheck r4 P3 #a/#f/#g: the previous
            // `catch {}` burned the ledger, refreshed mtime/had_crlf and
            // kept a stale dirty on the unchanged buffer).
            a.workspace.buffer.replaceAll(content[0..norm.len]) catch return;
            // The reload discarded any local edits: content == disk now.
            const new_mtime = platform.fileMtime(@ptrCast(&wbuf));
            a.workspace.editor.dirty = false;
            a.workspace.slots.items[a.workspace.active].had_crlf = norm.had_crlf;
            a.workspace.slots.items[a.workspace.active].encoding = enc;
            a.workspace.slots.items[a.workspace.active].mtime = new_mtime;
            editor_manager.syncSiblingDirty(a, a.workspace.buffer, false);
            editor_manager.syncSiblingHadCrlf(a, a.workspace.buffer, norm.had_crlf);
            editor_manager.syncSiblingEncoding(a, a.workspace.buffer, enc);
            editor_manager.syncSiblingMtime(a, a.workspace.buffer, new_mtime);
            a.workspace.editor.clearUndoRedo();
            // The new content may be shorter: clamp to a CODEPOINT boundary
            // before the next keystroke records against a stale cursor — a
            // byte-granular @min could land mid-UTF-8 and split the char
            // (fixes-recheck r4 P3 #h, codepoint-aware per r6 P3).
            const clamp = editor_manager.clampToCodepoint;
            if (a.workspace.editor.cursors_buf.items.len > 0) {
                for (a.workspace.editor.cursors_buf.items) |*cp| {
                    cp.cursor = clamp(a.workspace.buffer, cp.cursor);
                    cp.anchor = clamp(a.workspace.buffer, cp.anchor);
                }
                a.workspace.editor.normalizeCursors();
            } else {
                const p0 = a.workspace.editor.primary();
                a.workspace.editor.setSingle(
                    clamp(a.workspace.buffer, p0.cursor),
                    clamp(a.workspace.buffer, p0.anchor),
                    p0.desired_col,
                );
            }
        },
        .convert_buffer_to_crlf => {
            if (a.workspace.slots.items.len > a.workspace.active) {
                a.workspace.slots.items[a.workspace.active].had_crlf = true;
                editor_manager.syncSiblingHadCrlf(a, a.workspace.buffer, true);
            }
            a.workspace.editor.dirty = true;
            editor_manager.syncSiblingDirty(a, a.workspace.buffer, true);
        },
        .convert_buffer_to_lf => {
            if (a.workspace.slots.items.len > a.workspace.active) {
                a.workspace.slots.items[a.workspace.active].had_crlf = false;
                editor_manager.syncSiblingHadCrlf(a, a.workspace.buffer, false);
            }
            a.workspace.editor.dirty = true;
            editor_manager.syncSiblingDirty(a, a.workspace.buffer, true);
        },
        .save => editor_manager.saveFileNotify(
            a,
        ),
        .save_as => {
            const picked = editor_manager.promptSaveAs(
                a,
            ) orelse return;
            if (a.workspace.slots.items[a.workspace.active].path) |old| a.allocator.free(old);
            a.workspace.slots.items[a.workspace.active].path = picked;
            // the recorded mtime belongs to the OLD file: keeping it made
            // Save As over an existing file arm a bogus conflict dialog
            // (fixes-recheck P2 #9)
            a.workspace.slots.items[a.workspace.active].mtime = null;
            editor_manager.syncSiblingPath(a, a.workspace.buffer, a.workspace.active, picked);
            editor_manager.syncSiblingMtime(a, a.workspace.buffer, null);
            editor_manager.updateTitle(a, hwnd);
            editor_manager.saveFileNotify(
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
                    editor_manager.activateBuffer(a, i);
                    editor_manager.saveFileNotify(
                        a,
                    );
                }
            }
            if (a.workspace.active != saved) editor_manager.activateBuffer(a, saved);
            editor_manager.updateTitle(a, hwnd);
        },
        .open_file_directory => {
            const path = a.workspace.slots.items[a.workspace.active].path orelse return;
            const dir = std.fs.path.dirname(path) orelse return;
            var wbuf: [1024:0]u16 = @splat(0);
            _ = wchar.toUtf16Z(wbuf[0..], dir) catch return;
            _ = platform.shellExecute(hwnd, null, @ptrCast(&wbuf), null, null, 1);
        },
        .move_current_file => {
            const path = a.workspace.slots.items[a.workspace.active].path orelse return;
            var picked_owned: ?[]u8 = editor_manager.promptSaveAs(
                a,
            ) orelse return;
            defer if (picked_owned) |po| a.allocator.free(po);
            const picked = picked_owned.?;
            // Same path = plain save: without this guard the flow fell
            // through to deleteFile and destroyed the file it had just
            // saved — silently, because the clean slot kept dirty=false
            // (fixes-recheck r2 新发现 P3). Windows filesystems are
            // case-insensitive: "README.txt" vs "readme.txt" is the SAME
            // file, so the comparison ignores case (fixes-recheck r3 P3 #5).
            if (pathsEqualCaseInsensitive(picked, path)) {
                if (a.workspace.slots.items[a.workspace.active].path) |old_path| a.allocator.free(old_path);
                a.workspace.slots.items[a.workspace.active].path = picked;
                picked_owned = null;
                editor_manager.syncSiblingPath(a, a.workspace.buffer, a.workspace.active, picked);
                editor_manager.updateTitle(a, hwnd);
                editor_manager.saveFileNotify(a);
                return;
            }
            // save to the new path, then remove the old file
            var wbuf: [1024:0]u16 = @splat(0);
            _ = wchar.toUtf16Z(wbuf[0..], path) catch return;
            const saved_active = a.workspace.active;
            const saved_path = a.workspace.slots.items[a.workspace.active].path;
            const saved_mtime = a.workspace.slots.items[a.workspace.active].mtime;
            a.workspace.slots.items[a.workspace.active].path = picked;
            // The recorded mtime belongs to the OLD file: moving it here (at
            // the swap, BEFORE saveFile) is what kills the false conflict
            // dialog. The previous round put this AFTER saveFile, where (a)
            // the save still compared against the stale baseline and (b) it
            // clobbered the fresh baseline saveFile had just recorded
            // (fixes-acceptance 退回#1).
            a.workspace.slots.items[a.workspace.active].mtime = null;
            editor_manager.saveFile(
                a,
            ) catch |e| {
                editor_manager.notifySaveFailure(
                    a,
                    e,
                );
                a.workspace.slots.items[a.workspace.active].path = saved_path;
                a.workspace.slots.items[a.workspace.active].mtime = saved_mtime;
                _ = saved_active;
                return;
            };
            _ = platform.deleteFile(@ptrCast(&wbuf));
            // Swap ownership without an extra fallible dupe: free the OLD path
            // and transfer `picked` directly into the active slot, then sync
            // path & fresh mtime across all siblings so no sibling can ever
            // write back to or resurrect the deleted old path (P1-1).
            if (saved_path) |old_path| a.allocator.free(old_path);
            picked_owned = null;
            editor_manager.syncSiblingMtime(a, a.workspace.buffer, a.workspace.slots.items[a.workspace.active].mtime);
            editor_manager.syncSiblingPath(a, a.workspace.buffer, a.workspace.active, picked);
            editor_manager.updateTitle(a, hwnd);
        },
        .delete_current_file => {
            const path = a.workspace.slots.items[a.workspace.active].path orelse return;
            var wbuf: [1024:0]u16 = @splat(0);
            _ = wchar.toUtf16Z(wbuf[0..], path) catch return;
            _ = platform.deleteFile(@ptrCast(&wbuf));
            // the owned path string must be freed, not just detached
            // (re-review §六 delete_current_file)
            a.allocator.free(path);
            a.workspace.slots.items[a.workspace.active].path = null;
            a.workspace.slots.items[a.workspace.active].mtime = null;
            editor_manager.syncSiblingPath(a, a.workspace.buffer, a.workspace.active, null);
            editor_manager.syncSiblingMtime(a, a.workspace.buffer, null);
            editor_manager.updateTitle(a, hwnd);
        },

        // ---- splits ----
        .split_left, .split_right => editor_manager.splitPane(a, false),
        .split_top, .split_bottom => editor_manager.splitPane(a, true),
        .duplicate_editor, .duplicate_editor_left, .duplicate_editor_right, .duplicate_editor_top, .duplicate_editor_bottom => {
            const prev_panes = a.layout.panes.items.len;
            editor_manager.splitPane(a, action == .duplicate_editor_top or action == .duplicate_editor_bottom);
            if (a.layout.panes.items.len > prev_panes) {
                a.layout.panes.items[a.layout.panes.items.len - 1].editor_idx = a.workspace.active;
                editor_manager.activatePane(a, a.layout.panes.items.len - 1);
            }
        },
        .move_editor_left, .move_editor_right, .move_editor_top, .move_editor_bottom => {
            if (a.layout.panes.items.len < 2) return;
            const other: usize = if (a.layout.active_pane == 0) 1 else 0;
            a.layout.panes.items[other].editor_idx = a.workspace.active;
            editor_manager.activatePane(a, other);
        },
        .rotate_panes_clockwise, .rotate_panes_counterclockwise => {
            if (a.layout.panes.items.len < 2) return;
            const first = a.layout.panes.items[0].editor_idx;
            a.layout.panes.items[0].editor_idx = a.layout.panes.items[1].editor_idx;
            a.layout.panes.items[1].editor_idx = first;
        },

        // ---- file dialog / search dialog aux actions ----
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
    editor_manager.afterEdit(a, hwnd);
}

test "viewport scroll actions do not snap back to cursor and clamp/invalidate cleanly" {
    const t = std.testing;
    const Buffer = @import("buffer.zig").Buffer;
    const Editor = @import("editor.zig").Editor;

    var text_list: std.ArrayList(u8) = .empty;
    defer text_list.deinit(t.allocator);
    for (0..100) |_| {
        try text_list.appendSlice(t.allocator, "01234567890123456789\n");
    }
    var buffer = try Buffer.init(t.allocator, text_list.items);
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
    a.renderer.dpi_scale = 1.0;
    a.viewport.char_advance = 8.0;
    a.window.client_w = 400;
    a.window.client_h = 220; // ~9-10 visible rows
    a.window.show_status_bar = false;

    const rows = viewport.visibleRows(a);
    try t.expect(rows >= 8 and rows <= 12);

    // Cursor stays at line 0 col 0 throughout vertical & horizontal scrolls.
    editor.setSinglePos(0);
    a.painter.invalidated = false;
    execute(a, .scroll_viewport_down);
    try t.expectEqual(@as(f32, 20.0), editor.viewport.scroll_px_target);
    try t.expect(a.painter.invalidated);

    a.painter.invalidated = false;
    execute(a, .scroll_viewport_down_fast);
    try t.expectEqual(@as(f32, @floatFromInt(1 + rows)) * 20.0, editor.viewport.scroll_px_target);
    try t.expect(a.painter.invalidated);

    a.painter.invalidated = false;
    execute(a, .scroll_viewport_up);
    try t.expectEqual(@as(f32, @floatFromInt(rows)) * 20.0, editor.viewport.scroll_px_target);
    try t.expect(a.painter.invalidated);

    a.painter.invalidated = false;
    execute(a, .scroll_viewport_up_fast);
    try t.expectEqual(@as(f32, 0.0), editor.viewport.scroll_px_target);
    try t.expect(a.painter.invalidated);

    // Horizontal scroll does not snap back to col 0 cursor.
    a.painter.invalidated = false;
    execute(a, .scroll_viewport_right);
    try t.expectEqual(@as(f32, 40.0), editor.viewport.scroll_x);
    try t.expect(a.painter.invalidated);

    a.painter.invalidated = false;
    execute(a, .scroll_viewport_left);
    try t.expectEqual(@as(f32, 0.0), editor.viewport.scroll_x);
    try t.expect(a.painter.invalidated);

    // center_viewport_on_cursor centers even when cursor is already visible.
    editor.viewport.scroll_line = 20;
    viewport.syncScrollPx(a);
    editor.setSinglePos(buffer.lineColToByte(25, 0));
    a.painter.invalidated = false;
    execute(a, .center_viewport_on_cursor);
    try t.expectEqual(@as(f32, @floatFromInt(25 -| (rows / 2))) * 20.0, editor.viewport.scroll_px_target);
    try t.expect(a.painter.invalidated);
}

test "repeated arrow down/up past viewport edge scrolls monotonically without backward jump" {
    const t = std.testing;
    const Buffer = @import("buffer.zig").Buffer;
    const Editor = @import("editor.zig").Editor;

    var text_list: std.ArrayList(u8) = .empty;
    defer text_list.deinit(t.allocator);
    for (0..180) |_| {
        try text_list.appendSlice(t.allocator, "0123456789 smooth arrow scroll line content\n");
    }
    var buffer = try Buffer.init(t.allocator, text_list.items);
    defer buffer.deinit();
    var editor = Editor.init(t.allocator, &buffer);
    defer editor.deinit();

    var app_local: App = .{};
    app_local.allocator = t.allocator;
    const a: *App = &app_local;
    defer {
        if (a.layout.wrap_first_row.len > 0) {
            std.heap.page_allocator.free(a.layout.wrap_first_row);
            a.layout.wrap_first_row = &.{};
        }
        a.workspace.slots.deinit(t.allocator);
        a.layout.panes.deinit(t.allocator);
        a.deferred.deinit(t.allocator);
    }
    try a.workspace.slots.append(t.allocator, .{ .buffer = &buffer, .editor = &editor });
    try a.layout.panes.append(t.allocator, .{ .editor_idx = 0 });
    a.workspace.active = 0;
    a.workspace.buffer = &buffer;
    a.workspace.editor = &editor;
    a.renderer.dpi_scale = 1.0;
    a.viewport.char_advance = 8.0;
    a.window.client_w = 500;
    a.window.client_h = 400;
    a.window.show_status_bar = false;

    const freq = viewport.qpcFreqCached(a);
    const vp = &editor.viewport;

    for ([_]f32{ 27.569233, 55.138466 }) |lh| {
        a.renderer.line_height = lh;
        a.layout.line_wrap = false;
        vp.* = .{};

        const rows = viewport.visibleRows(a);
        const margin: usize = @intCast(viewport.cursorScrollMarginRows(@intCast(rows)));
        try t.expect(rows >= 4);
        // Park caret on the last row before the bottom scroll margin triggers.
        editor.setSinglePos(buffer.lineColToByte(rows - 1 -| margin, 0));

        // Hold Down arrow: 12 presses at 30ms repeat interval (< 100ms tween duration),
        // with 10ms frame-pump ticks between repeats. scroll_px must NEVER jump backwards.
        var prev_px: f32 = vp.scroll_px;
        var saw_mid_tween_key = false;
        for (0..12) |_| {
            if (vp.scroll_anim_active and vp.scroll_px > 0.0 and vp.scroll_line == 0) {
                saw_mid_tween_key = true;
            }
            execute(a, .move_down);
            try t.expect(vp.scroll_px >= prev_px);
            prev_px = vp.scroll_px;

            // Advance 3 x 10ms timer ticks before the next key repeat.
            for (0..3) |_| {
                vp.scroll_anim_t0 -|= freq * 10 / 1000;
                _ = viewport.updateScrollTween(a);
                try t.expect(vp.scroll_px >= prev_px);
                prev_px = vp.scroll_px;
            }
        }
        try t.expect(saw_mid_tween_key);

        // Let the final tween land and verify exact landing invariant.
        vp.scroll_anim_t0 = viewport.qpcNow() -| (freq / 4);
        _ = viewport.updateScrollTween(a);
        try t.expect(!vp.scroll_anim_active);
        try t.expectEqual(@as(usize, 12), vp.scroll_line);
        try t.expectEqual(@as(f32, 0.0), viewport.activePaneYOff(a));

        // Now move to top margin boundary and hold Up arrow: scroll_px must stay non-increasing.
        editor.setSinglePos(buffer.lineColToByte(vp.scroll_line + margin, 0));
        prev_px = vp.scroll_px;
        for (0..6) |_| {
            execute(a, .move_up);
            try t.expect(vp.scroll_px <= prev_px);
            prev_px = vp.scroll_px;
            for (0..3) |_| {
                vp.scroll_anim_t0 -|= freq * 10 / 1000;
                _ = viewport.updateScrollTween(a);
                try t.expect(vp.scroll_px <= prev_px);
                prev_px = vp.scroll_px;
            }
        }
        vp.scroll_anim_t0 = viewport.qpcNow() -| (freq / 4);
        _ = viewport.updateScrollTween(a);
        try t.expectEqual(@as(usize, 6), vp.scroll_line);

        // Sub-row wheel/scrollbar offset: moving within interior rows preserves the offset,
        // and stepping past the bottom margin scrolls smoothly forward without snapping backwards.
        const subrow_px = 4.0 * lh + lh * 0.45;
        _ = viewport.setScrollPxDirect(a, subrow_px);
        const applied_subrow = vp.scroll_px;
        editor.setSinglePos(buffer.lineColToByte(4 + margin + 1, 0));
        execute(a, .move_down); // still inside interior [view_top + margin, view_bot - margin]
        try t.expectEqual(applied_subrow, vp.scroll_px);
        try t.expect(!vp.scroll_anim_active);

        // Step into bottom margin from sub-row position: must start from applied_subrow (no backward kick).
        editor.setSinglePos(buffer.lineColToByte(4 + rows - 1 -| margin, 0));
        execute(a, .move_down); // crosses bottom margin
        try t.expect(vp.scroll_anim_active);
        try t.expect(vp.scroll_px >= applied_subrow);
        try t.expect(vp.scroll_px_target > applied_subrow);

        // Moving into top margin (or clipped top row when margin == 0) from a sub-row offset
        // smoothly scrolls UP to reveal it.
        _ = viewport.setScrollPxDirect(a, subrow_px);
        const applied_subrow2 = vp.scroll_px;
        editor.setSinglePos(buffer.lineColToByte(5 + margin, 0));
        execute(a, .move_up); // line 4 + margin: < view_top + margin
        try t.expect(vp.scroll_anim_active);
        try t.expect(vp.scroll_px <= applied_subrow2);
        try t.expectApproxEqAbs(4.0 * lh, vp.scroll_px_target, 0.01);

        // Wrap mode: repeated Down past bottom margin also stays monotonic.
        a.layout.line_wrap = true;
        vp.* = .{};
        editor.setSinglePos(buffer.lineColToByte(rows - 1 -| margin, 0));
        prev_px = 0.0;
        for (0..8) |_| {
            execute(a, .move_down);
            try t.expect(vp.scroll_px >= prev_px);
            prev_px = vp.scroll_px;
            for (0..3) |_| {
                vp.scroll_anim_t0 -|= freq * 10 / 1000;
                _ = viewport.updateScrollTween(a);
                try t.expect(vp.scroll_px >= prev_px);
                prev_px = vp.scroll_px;
            }
        }
    }
}

test "cursor margin starts at rows - margin with frame-0 lead-in advance and Ctrl+End max scroll clamping" {
    const t = std.testing;
    const Buffer = @import("buffer.zig").Buffer;
    const Editor = @import("editor.zig").Editor;

    var text_list: std.ArrayList(u8) = .empty;
    defer text_list.deinit(t.allocator);
    for (0..120) |_| {
        try text_list.appendSlice(t.allocator, "0123456789012345678901234567890123456789012345678901234567890123456789\n");
    }
    var buffer = try Buffer.init(t.allocator, text_list.items);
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
    a.renderer.dpi_scale = 1.0;
    a.viewport.char_advance = 8.0;
    a.window.client_w = 400; // gutter=52 + pad=8 => view_w=340, 5-char margin=40px
    a.window.client_h = 400; // rows=19 => margin=4
    a.window.show_status_bar = false;

    const rows = viewport.visibleRows(a);
    const margin: usize = @intCast(viewport.cursorScrollMarginRows(@intCast(rows)));
    try t.expectEqual(@as(usize, 19), rows);
    try t.expectEqual(@as(usize, 4), margin);

    const freq = viewport.qpcFreqCached(a);
    const vp = &editor.viewport;
    a.window.frame_time_qpc = 50_000_000;
    a.window.frame_dt_sec = viewport.max_frame_dt_sec;

    // Caret inside safe zone (row 13) -> move_down to row 14 (last row before rows - margin = 15): no scroll.
    editor.setSinglePos(buffer.lineColToByte(rows - 2 - margin, 0));
    execute(a, .move_down);
    try t.expect(!vp.scroll_anim_active);
    try t.expectEqual(@as(f32, 0.0), vp.scroll_px);

    // Cross margin start row (rows - margin = 15): scroll_px advances immediately on frame 0 via lead-in.
    const prev_px = vp.scroll_px;
    execute(a, .move_down);
    try t.expectEqual(@as(usize, rows - margin), buffer.byteToLineCol(editor.primary().cursor).line);
    try t.expect(vp.scroll_anim_active);
    try t.expectEqual(@as(f32, 20.0), vp.scroll_px_target);
    try t.expect(vp.scroll_px > prev_px);

    // Horizontal right movement past 5-char margin initiates horizontal tween with frame-0 lead-in.
    editor.setSinglePos(buffer.lineColToByte(0, 37)); // 37 * 8 = 296 <= 340 - 40 = 300
    execute(a, .move_right); // col 38 -> 304 > 300
    try t.expect(vp.scroll_x_anim_active);
    try t.expect(vp.scroll_x > 0.0);
    try t.expect(vp.scroll_x_target > 0.0);

    // Ctrl+End clamps target to maxScrollPx and lands cleanly on buffer.lineCount() - rows.
    execute(a, .jump_to_file_end);
    const max_px = viewport.maxScrollPx(a);
    try t.expect(vp.scroll_px_target <= max_px);
    try t.expectEqual(max_px, vp.scroll_px_target);
    a.window.frame_time_qpc += freq / 4;
    _ = viewport.updateScrollTween(a);
    try t.expect(!vp.scroll_anim_active);
    try t.expectEqual(buffer.lineCount() - rows, vp.scroll_line);
    try t.expectEqual(max_px, vp.scroll_px);
    try t.expectEqual(vp.scroll_line, viewport.rowFromPx(a, vp.scroll_px));
}

test "P2-5: duplicate_editor respects 4-pane cap without overwriting pane 3" {
    const t = std.testing;
    const alloc = t.allocator;
    const Buffer = @import("buffer.zig").Buffer;
    const Editor = @import("editor.zig").Editor;

    var bufs: [4]Buffer = undefined;
    var eds: [4]Editor = undefined;
    for (0..4) |i| {
        bufs[i] = try Buffer.init(alloc, "hello\n");
        eds[i] = Editor.init(alloc, &bufs[i]);
    }
    defer for (0..4) |i| {
        eds[i].deinit();
        bufs[i].deinit();
    };

    var app_local: App = .{};
    app_local.allocator = alloc;
    const a: *App = &app_local;
    defer {
        a.workspace.slots.deinit(alloc);
        a.layout.panes.deinit(alloc);
        a.deferred.deinit(alloc);
    }
    for (0..4) |i| {
        try a.workspace.slots.append(alloc, .{ .buffer = &bufs[i], .editor = &eds[i] });
        try a.layout.panes.append(alloc, .{ .editor_idx = i });
    }
    a.renderer.line_height = 20.0;
    a.window.client_w = 800;
    a.window.client_h = 600;
    editor_manager.activatePane(a, 0);
    try t.expectEqual(@as(usize, 0), a.layout.active_pane);
    try t.expectEqual(@as(usize, 0), a.workspace.active);

    execute(a, .duplicate_editor_right);
    try t.expectEqual(@as(usize, 4), a.layout.panes.items.len);
    try t.expectEqual(@as(usize, 3), a.layout.panes.items[3].editor_idx);
    try t.expectEqual(@as(usize, 0), a.layout.active_pane);
    try t.expectEqual(@as(usize, 0), a.workspace.active);
}

test "P1-1 and P2-6: split actions sync metadata/dirty and close_editor avoids pane aliasing" {
    const t = std.testing;
    const alloc = t.allocator;
    const Buffer = @import("buffer.zig").Buffer;
    const Editor = @import("editor.zig").Editor;

    const tmp_path = "test_actions_split_sync.txt";
    var wtmp: [1024:0]u16 = @splat(0);
    _ = try wchar.toUtf16Z(wtmp[0..], tmp_path);
    defer _ = platform.deleteFile(@ptrCast(&wtmp));
    try t.expect(platform.writeSmallFile(@ptrCast(&wtmp), "line1\r\nline2\r\n"));

    var app_local: App = .{};
    app_local.allocator = alloc;
    const a: *App = &app_local;
    defer {
        for (a.workspace.slots.items, 0..) |slot, i| {
            var seen_buf = false;
            for (a.workspace.slots.items[0..i]) |prev| {
                if (prev.buffer == slot.buffer) {
                    seen_buf = true;
                    break;
                }
            }
            slot.editor.deinit();
            alloc.destroy(slot.editor);
            if (!seen_buf) {
                slot.buffer.deinit();
                alloc.destroy(slot.buffer);
            }
            if (slot.path) |p| alloc.free(p);
        }
        a.workspace.slots.deinit(alloc);
        a.layout.panes.deinit(alloc);
        a.deferred.deinit(alloc);
        editor_manager.freeClosedPaths(a);
    }

    const bp = try alloc.create(Buffer);
    bp.* = try Buffer.init(alloc, "initial\n");
    const ep = try alloc.create(Editor);
    ep.* = Editor.init(alloc, bp);
    const p0 = try alloc.dupe(u8, tmp_path);
    try a.workspace.slots.append(alloc, .{
        .buffer = bp,
        .editor = ep,
        .path = p0,
        .had_crlf = false,
        .mtime = platform.fileMtime(@ptrCast(&wtmp)),
    });
    try a.layout.panes.append(alloc, .{ .editor_idx = 0 });
    a.renderer.line_height = 20.0;
    a.window.client_w = 800;
    a.window.client_h = 600;
    editor_manager.activatePane(a, 0);

    // Split pane: 2 panes, 2 slots sharing the same *Buffer.
    execute(a, .split_right);
    try t.expectEqual(@as(usize, 2), a.layout.panes.items.len);
    try t.expectEqual(@as(usize, 2), a.workspace.slots.items.len);
    try t.expectEqual(a.workspace.slots.items[0].buffer, a.workspace.slots.items[1].buffer);

    // convert_buffer_to_crlf / lf syncs had_crlf + dirty across siblings.
    execute(a, .convert_buffer_to_crlf);
    try t.expect(a.workspace.slots.items[0].had_crlf);
    try t.expect(a.workspace.slots.items[1].had_crlf);
    try t.expect(a.workspace.slots.items[0].editor.dirty);
    try t.expect(a.workspace.slots.items[1].editor.dirty);

    execute(a, .convert_buffer_to_lf);
    try t.expect(!a.workspace.slots.items[0].had_crlf);
    try t.expect(!a.workspace.slots.items[1].had_crlf);
    try t.expect(a.workspace.slots.items[0].editor.dirty);
    try t.expect(a.workspace.slots.items[1].editor.dirty);

    // reload_from_disk syncs dirty=false, had_crlf=true (disk file is CRLF), encoding, mtime.
    execute(a, .reload_from_disk);
    try t.expect(!a.workspace.slots.items[0].editor.dirty);
    try t.expect(!a.workspace.slots.items[1].editor.dirty);
    try t.expect(a.workspace.slots.items[0].had_crlf);
    try t.expect(a.workspace.slots.items[1].had_crlf);
    try t.expectEqual(a.workspace.slots.items[0].encoding, a.workspace.slots.items[1].encoding);
    try t.expectEqual(a.workspace.slots.items[0].mtime, a.workspace.slots.items[1].mtime);

    // delete_current_file clears path & mtime across ALL sibling slots.
    execute(a, .delete_current_file);
    try t.expect(a.workspace.slots.items[0].path == null);
    try t.expect(a.workspace.slots.items[1].path == null);
    try t.expect(a.workspace.slots.items[0].mtime == null);
    try t.expect(a.workspace.slots.items[1].mtime == null);

    // Ctrl+W (.close_editor) in 2nd split pane removes the redundant pane instead of aliasing slot 0.
    execute(a, .close_editor);
    try t.expectEqual(@as(usize, 1), a.layout.panes.items.len);
    try t.expectEqual(@as(usize, 0), a.layout.active_pane);
    try t.expectEqual(@as(usize, 0), a.layout.panes.items[0].editor_idx);
    try t.expectEqual(@as(usize, 1), a.workspace.slots.items.len);
}

test {
    _ = @import("overlay.zig");
    _ = @import("theme_manager.zig");
}
