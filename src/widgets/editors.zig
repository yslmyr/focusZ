//! Editors widget (plan 4.3, focus's src/widgets/editors.jai): the editor
//! panes own the keyboard and the pointer whenever no overlay/dialog does.
//!
//! Moved out of main.zig in P4 - the hit-test math, the legacy fall-through
//! switch and every mouse/wheel branch are the same code, byte for byte;
//! only the entry points are new (they take an event instead of a window
//! message).
// Focus editor re-implementation (Zig 0.16 + GDI+)
// editing core: cursor, selection, undo/redo, file load/save.
const std = @import("std");

const platform = @import("../platform/mod.zig");
const render = @import("../render.zig");
const Buffer = @import("../buffer.zig").Buffer;
const editor = @import("../editor.zig");
const Editor = editor.Editor;
const file_io = @import("../file_io.zig");
const commands = @import("../commands.zig");
const wchar = @import("../wchar.zig");
const palette = @import("../palette.zig");
const build = @import("../build_system.zig");
const regex = @import("../regex.zig");
const theme = @import("../theme.zig");
const highlight = @import("../highlight.zig");
const langs_data = @import("../langs_data.zig");

const w = @import("../c.zig").w;

const app_mod = @import("../app.zig");
const config = @import("../config.zig");
const App = app_mod.App;
const Pane = app_mod.Pane;

const activateBuffer = @import("../editor_manager.zig").activateBuffer;
const activatePane = @import("../editor_manager.zig").activatePane;
const afterEdit = @import("../editor_manager.zig").afterEdit;
const applyDwmCaptionColor = @import("../theme_manager.zig").applyDwmCaptionColor;
const cancelThemePreview = @import("../theme_manager.zig").cancelThemePreview;
const checkDiskModification = @import("../editor_manager.zig").checkDiskModification;
const cleanupGlobals = @import("../editor_manager.zig").cleanupGlobals;
const closeActivePane = @import("../editor_manager.zig").closeActivePane;
const closeBuffer = @import("../editor_manager.zig").closeBuffer;
const closeOverlay = @import("../overlay.zig").closeOverlay;
const commitThemeFile = @import("../theme_manager.zig").commitThemeFile;
const destroyBackBuffer = @import("../paint.zig").destroyBackBuffer;
const doCopy = @import("../editor_manager.zig").doCopy;
const doCut = @import("../editor_manager.zig").doCut;
const doPaste = @import("../editor_manager.zig").doPaste;
const drawPaneBody = @import("../paint.zig").drawPaneBody;
const ensureBackBuffer = @import("../paint.zig").ensureBackBuffer;
const fileMtime = @import("../editor_manager.zig").fileMtime;
const filteredCommands = @import("../overlay.zig").filteredCommands;
const filteredFiles = @import("../overlay.zig").filteredFiles;
const findNextMatch = @import("../overlay.zig").findNextMatch;
const replaceAll = @import("../overlay.zig").replaceAll;
const commitFindText = @import("../overlay.zig").commitFindText;
const finishAsyncLoad = @import("../editor_manager.zig").finishAsyncLoad;
const actions = @import("../actions.zig");
const input_mod = @import("../input/input.zig");
const keymap_mod = @import("../input/keymap.zig");
const freeSearchCache = @import("../search.zig").freeSearchCache;
const gotoBuildError = @import("../build_panel.zig").gotoBuildError;
const handleAutoClose = @import("../editor_manager.zig").handleAutoClose;
const invalidate = @import("../paint.zig").invalidate;
const invalidateScroll = @import("../paint.zig").invalidateScroll;
const invalidateScrollbar = @import("../paint.zig").invalidateScrollbar;
const loadSavedTheme = @import("../theme_manager.zig").loadSavedTheme;
const loadSession = @import("../editor_manager.zig").loadSession;
const onProjectPick = @import("../search.zig").onProjectPick;
const onSearchPick = @import("../search.zig").onSearchPick;
const openFile = @import("../editor_manager.zig").openFile;
const openOverlay = @import("../overlay.zig").openOverlay;
const openProjectPalette = @import("../search.zig").openProjectPalette;
const openSearchPalette = @import("../search.zig").openSearchPalette;
const overlayBackspace = @import("../overlay.zig").overlayBackspace;
const overlayPaste = @import("../overlay.zig").overlayPaste;
const overlayCommit = @import("../overlay.zig").overlayCommit;
const paint = @import("../paint.zig").paint;
const paintFullFrame = @import("../paint.zig").paintFullFrame;
const paletteChooseLanguage = @import("../actions.zig").paletteChooseLanguage;
const paletteCommand = @import("../actions.zig").paletteCommand;
const paletteOpenFile = @import("../actions.zig").paletteOpenFile;
const previewThemeFile = @import("../theme_manager.zig").previewThemeFile;
const drainBuildOutput = @import("../build_panel.zig").drainBuildOutput;
const finishBuild = @import("../build_panel.zig").finishBuild;
const shutdownBuild = @import("../build_panel.zig").shutdownBuild;
const refreshFileList = @import("../search.zig").refreshFileList;
const runBuild = @import("../build_panel.zig").runBuild;
const runBuildIndex = @import("../build_panel.zig").runBuildIndex;
const runSearch = @import("../search.zig").runSearch;
const saveFile = @import("../editor_manager.zig").saveFile;
const saveSession = @import("../editor_manager.zig").saveSession;
const scrollStepPaint = @import("../paint.zig").scrollStepPaint;
const scrollbarOnlyPaint = @import("../paint.zig").scrollbarOnlyPaint;
const splitPane = @import("../editor_manager.zig").splitPane;
const stripCrlf = @import("../editor_manager.zig").stripCrlf;
const updateTitle = @import("../editor_manager.zig").updateTitle;
const wrapSegments = @import("../viewport.zig").wrapSegments;
const wrapTextWidth = @import("../viewport.zig").wrapTextWidth;

// Viewport/layout subsystem extracted to viewport.zig (focus: editors.jai
// Viewport + draw.jai scrollbar). Aliases keep call sites unchanged.
const viewport = @import("../viewport.zig");
const PaneRect = viewport.PaneRect;
const scrollbarWidth = viewport.scrollbarWidth;
const inScrollbar = viewport.inScrollbar;
const sbProximityT = viewport.sbProximityT;
const sbOpacity = viewport.sbOpacity;
const noteScrollActivity = viewport.noteScrollActivity;
const maxScrollPx = viewport.maxScrollPx;
const syncScrollPx = viewport.syncScrollPx;
const startScrollTween = viewport.startScrollTween;
const scrollToLineTarget = viewport.scrollToLineTarget;
const updateScrollTween = viewport.updateScrollTween;
const activePaneYOff = viewport.activePaneYOff;
const sbThumbGeom = viewport.sbThumbGeom;
const scrollFromTrackY = viewport.scrollFromTrackY;
const gutterWidth = viewport.gutterWidth;
const padLeft = viewport.padLeft;
const padTop = viewport.padTop;
const cursorWidth = viewport.cursorWidth;
const textOriginX = viewport.textOriginX;
const lineHeight = viewport.lineHeight;
const titleBarH = viewport.titleBarH;
const paneCount = viewport.paneCount;
const paneRect = viewport.paneRect;
const paneAt = viewport.paneAt;
const splitterAt = viewport.splitterAt;
const setSplitterPosition = viewport.setSplitterPosition;
const statusBarHeight = viewport.statusBarHeight;
const textAreaHeight = viewport.textAreaHeight;
const buildPanelHeight = viewport.buildPanelHeight;
const visibleRows = viewport.visibleRows;
const ensureCursorVisible = viewport.ensureCursorVisible;
const clampScroll = viewport.clampScroll;
const measurePrefix = viewport.measurePrefix;
const measurePrefixBytes = viewport.measurePrefixBytes;
const qpcNow = viewport.qpcNow;
const qpcFreq = viewport.qpcFreq;
const qpcFreqCached = viewport.qpcFreqCached;

// ---- editors widget events ----------------

/// TEXT_INPUT for the editor buffer: Tab inserts one indent unit, printable
/// characters go through the auto-close/insert path (focus editors.jai).
pub fn handleText(a: *App, cp: u16) bool {
    const hwnd = a.window.hwnd;
    // Tab inserts one indent unit (Tab used to be swallowed - Ctrl+Tab
    // switched buffers, plain Tab did nothing at all).
    if (cp == 0x09) {
        a.workspace.editor.insertText(a.tab_size_spaces()) catch {};
        afterEdit(a, hwnd);
        return true;
    }
    // Ignore control chars except tab (handled above; backspace arrives as a
    // key event).
    if (cp >= 0x20 and cp != 0x7F) {
        var buf: [4]u8 = undefined;
        if (a.window.surrogate_combiner.feed(cp, &buf)) |s| {
            // Opt-in diagnostics (FOCUSZ_TRACE): the WM_CHAR path delivered a
            // complete character. The controlled driver asserts on this line
            // for CJK/emoji injection (a surrogate pair reports once, with the
            // combined codepoint) and that the buffer really grew by the UTF-8
            // length of that codepoint.
            const full_cp = std.unicode.utf8Decode(s) catch 0xFFFD;
            @import("../render.zig").trace("text_input cp=0x{X} bytes={d} cursor={d}", .{
                full_cp,
                s.len,
                a.workspace.editor.cursor,
            });
            // focus: auto-close brackets/quotes + surround selection
            if (handleAutoClose(a, hwnd, s)) {
                afterEdit(a, hwnd);
                return true;
            }
            a.workspace.editor.insertText(s) catch |e| {
                std.debug.print("insertText failed: {}\n", .{e});
            };
            afterEdit(a, hwnd);
        }
    }
    return true;
}

/// Keyboard entry point (the global key table already had its chance).
pub fn handleKey(a: *App, ev: input_mod.Event) bool {
    return legacyKeySwitch(a, ev);
}

// ---- mouse hit test ----
pub fn hitTest(a: *App, x: i32, y: i32) struct { line: usize, col: usize } {
    // Map to the ACTIVE pane's local coordinates; clicks below the text
    // area (build panel region) clamp to the last row.
    const r = paneRect(a, a.layout.active_pane);
    var ty = @as(f32, @floatFromInt(y)) - r.y;
    if (ty >= r.h) ty = r.h - 1.0;
    if (ty < 0.0) ty = 0.0;
    // account for the partially scrolled top row (a.workspace.editor.viewport.scroll_yoff <= 0)
    const row_f = (ty - a.workspace.editor.viewport.scroll_yoff) / lineHeight(
        a,
    );
    const row_i: usize = @intFromFloat(@max(0.0, row_f));
    var line: usize = undefined;
    var seg_base: usize = 0;
    var line_buf: [8192]u8 = undefined;

    if (a.layout.line_wrap) {
        // The scroll position IS an absolute visual row: row_i is the offset
        // within the visible window, so the clicked absolute row is
        // scroll_line + row_i; the wrap row table maps it back to (logical
        // line, segment). (The old loop re-walked lines from scroll_line
        // treating it as a LOGICAL line — off by every visual row the
        // wrapped lines above add.)
        const abs_row = a.workspace.editor.viewport.scroll_line + row_i;
        const hit = viewport.rowToLineSeg(a, abs_row);
        line = hit.line;
        var seg_starts0: [256]usize = undefined;
        var heap0: ?[]u8 = null;
        defer if (heap0) |hh| a.workspace.buffer.allocator.free(hh);
        const content0 = a.workspace.buffer.lineContentBig(line, &line_buf, &heap0);
        _ = wrapSegments(a, content0, wrapTextWidth(a), &seg_starts0);
        seg_base = if (hit.seg < seg_starts0.len) seg_starts0[hit.seg] else 0;
    } else {
        line = @min(a.workspace.editor.viewport.scroll_line + row_i, a.workspace.buffer.lineCount() -| 1);
        seg_base = 0;
    }
    // column: linear scan measuring UTF-8 prefixes (within the segment)
    var content_heap: ?[]u8 = null;
    defer if (content_heap) |hh| a.workspace.buffer.allocator.free(hh);
    const content = a.workspace.buffer.lineContentBig(line, &line_buf, &content_heap);
    // r.x matters for non-first panes: without it a click in the right pane
    // measures its column from the LEFT pane's text origin — hundreds of px
    // past the click — and the caret always clamps to end-of-line.
    const target_x = @as(f32, @floatFromInt(x)) - r.x - gutterWidth(
        a,
    ) - padLeft(
        a,
    ) + a.workspace.editor.viewport.scroll_x;
    if (target_x <= 0) return .{ .line = line, .col = seg_base }; // segment's left edge

    // UTF-16 mirror sized to the content (the fixed [8192]u16 mapped
    // clicks past ~8K units to a truncated prefix; UTF-16 units never
    // exceed the UTF-8 byte count, so content.len always suffices).
    var w16: [8192]u16 = undefined;
    var w16_heap: ?[]u16 = null;
    defer if (w16_heap) |hh| a.allocator.free(hh);
    const w16_dst: []u16 = if (content.len <= w16.len) w16[0..] else blk: {
        const hh = a.allocator.alloc(u16, content.len) catch break :blk w16[0..];
        w16_heap = hh;
        break :blk hh;
    };
    const n16 = render.toUtf16(content, w16_dst);
    // Walk CODE POINTS (a surrogate pair is one character): per-unit byte
    // arithmetic counted an emoji as 6 UTF-8 bytes and could stop between
    // its halves - the caret landed mid-sequence and Backspace then deleted
    // half of it, saving invalid UTF-8 (adversarial review r2, P0-9).
    var byte_pos: usize = seg_base; // start of current char
    var i: usize = 0;
    // advance i until the byte offset reaches the segment base
    var byte_track: usize = 0;
    while (i < n16 and byte_track < seg_base) {
        byte_track += render.utf16CodepointBytes(w16_dst, i);
        i += render.utf16CodepointUnits(w16_dst, i);
    }
    // Within-SEGMENT measurement: the segment is drawn at the text origin,
    // so its first char's x is 0. Measuring from the LINE start compared the
    // click against a prefix that includes every earlier segment, and the
    // first comparison already won — clicks after the first wrap segment
    // always landed on the segment's first char (architecture review
    // 2026-09-23, P1 折行点击). Without wrap seg_base is 0 and this is the
    // plain line-relative scan.
    var prev_end: f32 = 0.0;
    while (i < n16) {
        const units = render.utf16CodepointUnits(w16_dst, i);
        const char_end = prev_end + a.renderer.measureUtf16(w16_dst[i..], units);
        if (target_x < (prev_end + char_end) / 2.0) break; // left half -> caret before char
        byte_pos += render.utf16CodepointBytes(w16_dst, i);
        prev_end = char_end;
        i += units;
    }
    return .{ .line = line, .col = byte_pos };
}

pub fn legacyKeySwitch(a: *App, ev: input_mod.Event) bool {
    const hwnd = a.window.hwnd;
    const vk = ev.vk;
    const shift = ev.mods.shift;
    const ctrl = ev.mods.ctrl;
    const alt = ev.mods.alt;
    var handled = true;
    switch (vk) {
        w.VK_HOME => a.workspace.editor.moveHome(shift),
        w.VK_END => a.workspace.editor.moveEnd(shift),
        w.VK_BACK => {
            if (ctrl) {
                a.workspace.editor.deleteToLineStart(a.workspace.buffer) catch {};
            } else if (a.workspace.editor.cursorCount() > 1) {
                a.workspace.editor.backspaceMulti() catch {};
            } else {
                a.workspace.editor.backspace() catch {};
            }
        },
        w.VK_DELETE => {
            if (ctrl) {
                a.workspace.editor.deleteToLineEnd(a.workspace.buffer) catch {};
            } else if (a.workspace.editor.cursorCount() > 1) {
                a.workspace.editor.deleteForwardMulti() catch {};
            } else {
                a.workspace.editor.deleteForward() catch {};
            }
        },
        w.VK_RETURN => {
            if (ctrl) {
                a.workspace.editor.newLineBelow(a.workspace.buffer) catch {};
            } else {
                a.workspace.editor.insertNewlineAutoIndent(a.workspace.buffer) catch {};
            }
        },
        'A' => {
            if (ctrl) a.workspace.editor.selectAll() else handled = false;
        },
        'C' => {
            // Copy mutates nothing: leave handled=false so the
            // shared afterEdit (ensureCursorVisible) never runs —
            // otherwise a copy on a half-visible last line snaps
            // the viewport down to reveal it fully. Cut keeps
            // afterEdit: it is a real edit.
            if (ctrl) doCopy(
                a,
            );
            handled = false;
        },
        'D' => {
            if (ctrl and shift) {
                a.workspace.editor.duplicateLinesBelow(a.workspace.buffer) catch {};
            } else if (ctrl) {
                a.workspace.editor.selectWordOrAddCursor(a.workspace.buffer) catch {};
            } else handled = false;
        },
        'J' => {
            if (ctrl) a.workspace.editor.joinLines(a.workspace.buffer) catch {} else handled = false;
        },
        'L' => {
            if (ctrl) a.workspace.editor.selectLine(a.workspace.buffer) else handled = false;
        },
        'U' => {
            if (ctrl) a.workspace.editor.changeCaseCycle(a.workspace.buffer) catch {} else handled = false;
        },
        0xDD => { // Ctrl-] indent
            if (ctrl) a.workspace.editor.indentLines(a.workspace.buffer) catch {} else handled = false;
        },
        0xDB => { // Ctrl-[ unindent
            if (ctrl) a.workspace.editor.unindentLines(a.workspace.buffer) catch {} else handled = false;
        },
        0xBF => { // Ctrl-/ toggle comment
            if (ctrl) a.workspace.editor.toggleComment(a.workspace.buffer) catch {} else handled = false;
        },
        'X' => {
            if (ctrl) doCut(a, hwnd) else handled = false;
        },
        'V' => {
            if (ctrl) doPaste(a, hwnd) else handled = false;
        },
        'S' => {
            if (ctrl) saveFile(
                a,
            ) catch {} else handled = false;
        },
        'G' => {
            if (ctrl) openOverlay(a, .go_to_line) else handled = false;
        },
        'F' => {
            if (ctrl and shift) {
                openSearchPalette(
                    a,
                );
            } else if (ctrl) {
                openOverlay(a, .find);
            } else handled = false;
        },
        'P' => {
            if (ctrl and alt) {
                openProjectPalette(
                    a,
                );
            } else if (ctrl) {
                refreshFileList(
                    a,
                ) catch {};
                a.palette.file_list = a.search.file_list;
                a.palette.open(.files);
            } else handled = false;
        },
        'W' => {
            if (ctrl and shift) {
                closeActivePane(
                    a,
                );
                afterEdit(a, hwnd);
            } else if (ctrl) {
                if (a.workspace.editor.dirty) {
                    @import("dialog.zig").openClose(a);
                } else {
                    closeBuffer(a, hwnd);
                }
            } else handled = false;
        },
        w.VK_PRIOR => {
            if (ctrl) {
                activateBuffer(a, (a.workspace.active + a.workspace.buffers.items.len - 1) % a.workspace.buffers.items.len);
                afterEdit(a, hwnd);
            } else {
                // focus: PageUp moves the cursor up a page while the
                // viewport glides after it (same relative row), so the
                // cursor-chasing tween scrolls instead of yanking back.
                const rows = visibleRows(
                    a,
                );
                const lc0 = a.workspace.buffer.byteToLineCol(a.workspace.editor.cursor);
                // Wrap: pages move in VISUAL rows (the scroll position is an
                // absolute visual row, so the target row maps back to a
                // logical line+segment; without wrap rows == logical lines).
                const nl_row = viewport.cursorAbsRow(a, lc0) -| rows;
                const hit = viewport.rowToLineSeg(a, nl_row);
                a.workspace.editor.cursor = a.workspace.buffer.lineColToByte(hit.line, lc0.col);
                if (!shift) a.workspace.editor.anchor = a.workspace.editor.cursor;
                scrollToLineTarget(a, a.workspace.editor.viewport.scroll_line -| rows);
                invalidate(a, hwnd);
            }
        },
        w.VK_NEXT => {
            if (ctrl) {
                activateBuffer(a, (a.workspace.active + 1) % a.workspace.buffers.items.len);
                afterEdit(a, hwnd);
            } else {
                // focus: PageDown moves the cursor down a page while
                // the viewport glides after it (same relative row).
                const rows = visibleRows(
                    a,
                );
                const lc0 = a.workspace.buffer.byteToLineCol(a.workspace.editor.cursor);
                const nl_row = @min(viewport.cursorAbsRow(a, lc0) + rows, viewport.totalVisualRows(a) - 1);
                const hit = viewport.rowToLineSeg(a, nl_row);
                a.workspace.editor.cursor = a.workspace.buffer.lineColToByte(hit.line, lc0.col);
                if (!shift) a.workspace.editor.anchor = a.workspace.editor.cursor;
                scrollToLineTarget(a, a.workspace.editor.viewport.scroll_line + rows);
                invalidate(a, hwnd);
            }
        },
        w.VK_TAB => {
            if (ctrl) {
                activateBuffer(a, (a.workspace.active + 1) % a.workspace.buffers.items.len);
                afterEdit(a, hwnd);
            } else handled = false;
        },
        w.VK_F3 => {
            findNextMatch(
                a,
            );
        },
        w.VK_ESCAPE => {
            if (a.workspace.editor.cursorCount() > 1) {
                a.workspace.editor.clearExtraCursors();
                invalidate(a, hwnd);
            }
        },
        w.VK_LEFT => {
            if (ctrl and alt and shift) {
                activatePane(a, a.layout.active_pane -| 1);
            } else if (ctrl and alt) {
                splitPane(a, false);
            } else a.workspace.editor.moveLeft(shift);
        },
        w.VK_RIGHT => {
            if (ctrl and alt and shift) {
                activatePane(a, @min(a.layout.active_pane + 1, paneCount(
                    a,
                ) - 1));
            } else if (ctrl and alt) {
                splitPane(a, false);
            } else a.workspace.editor.moveRight(shift);
        },
        w.VK_UP => {
            if (ctrl and alt and shift) {
                activatePane(a, a.layout.active_pane -| 2);
            } else if (ctrl and alt) {
                splitPane(a, true);
            } else if (ctrl and shift) {
                a.workspace.editor.createCursorRelative(a.workspace.buffer, true);
            } else a.workspace.editor.moveUp(shift);
        },
        w.VK_DOWN => {
            if (ctrl and alt and shift) {
                activatePane(a, @min(a.layout.active_pane + 2, paneCount(
                    a,
                ) - 1));
            } else if (ctrl and alt) {
                splitPane(a, true);
            } else if (ctrl and shift) {
                a.workspace.editor.createCursorRelative(a.workspace.buffer, false);
            } else a.workspace.editor.moveDown(shift);
        },
        w.VK_F5 => runBuild(a, hwnd),
        // NOTE: there used to be a VK_F8 branch here toggling the build
        // panel. It was dead code: keymap.zig maps F8 to
        // go_to_next_build_error and consumes the key first, so this
        // branch was unreachable (proved by tools/_f8_probe.ps1: pressing
        // F8 never hides the panel). focus's default config binds
        // Ctrl-B = toggle_build_panel, F8 = next error, Shift-F8 = prev,
        // which is what the keymap already implements - so the branch is
        // deleted rather than kept as a second, contradictory binding.
        w.VK_F4 => gotoBuildError(a, hwnd, !shift),
        'Z' => {
            if (ctrl) a.workspace.editor.undo() catch {} else handled = false;
        },
        'Y' => {
            if (ctrl) a.workspace.editor.redo() catch {} else handled = false;
        },
        else => handled = false,
    }
    if (handled) afterEdit(a, hwnd);
    return handled;
}

/// WM_SYSKEYDOWN fall-through (Alt+X palette, Alt+D duplicate lines, Alt+I
/// cursors, Alt+Z wrap, Alt+Up/Down move lines). Returns false when the key
/// still belongs to DefWindowProc.
pub fn systemKeyFallback(a: *App, ev: input_mod.Event) bool {
    const hwnd = a.window.hwnd;
    const vk = ev.vk;
    if (ev.mods.alt and a.overlay.kind == .none) {
        switch (vk) {
            'X' => {
                a.palette.open(.commands);
                return true;
            },
            'D' => {
                a.workspace.editor.duplicateLinesBelow(a.workspace.buffer) catch {};
                afterEdit(a, hwnd);
                return true;
            },
            'I' => {
                if (ev.mods.shift) {
                    a.workspace.editor.addCursorsToLineEnds(a.workspace.buffer);
                    invalidate(a, hwnd);
                    return true;
                }
            },
            'Z' => {
                a.layout.line_wrap = !a.layout.line_wrap;
                a.painter.strip_salt +%= 0x9E3779B97F4A7C15; // wrap layout changed: new strip keys
                clampScroll(
                    a,
                );
                invalidate(a, hwnd);
                return true;
            },
            w.VK_UP => {
                a.workspace.editor.moveLines(a.workspace.buffer, true) catch {};
                afterEdit(a, hwnd);
                return true;
            },
            w.VK_DOWN => {
                a.workspace.editor.moveLines(a.workspace.buffer, false) catch {};
                afterEdit(a, hwnd);
                return true;
            },
            else => {},
        }
    }
    return false;
}

/// WM_LBUTTONDBLCLK: select the word under the pointer.
pub fn mouseDoubleClick(a: *App, ev: input_mod.Event) bool {
    const hwnd = a.window.hwnd;
    a.window.last_input_tick = platform.nowTicks();
    const x = ev.x;
    const y = ev.y;
    const ht = hitTest(a, x, y);
    const pos = a.workspace.buffer.lineColToByte(ht.line, ht.col);
    // focus select_word semantics: any non-separator codepoint is a word
    // char (CJK included), punctuation and whitespace select as runs, a
    // newline selects nothing (editors.jai select_word / utils get_char_type).
    if (editor.selectWordAt(a.workspace.buffer, pos)) |r| {
        a.workspace.editor.clearExtraCursors();
        a.workspace.editor.anchor = r.start;
        a.workspace.editor.cursor = r.end;
        invalidate(a, hwnd);
    }
    return true;
}

/// WM_LBUTTONDOWN: activate the clicked pane, grab the scrollbar thumb or
/// start a text selection drag.
pub fn mouseDown(a: *App, ev: input_mod.Event) bool {
    const hwnd = a.window.hwnd;
    a.window.last_input_tick = platform.nowTicks();
    const x = ev.x;
    const y = ev.y;
    if (splitterAt(a, @floatFromInt(x), @floatFromInt(y))) |axis| {
        a.viewport.splitter_dragging = true;
        a.viewport.splitter_hot = true;
        a.viewport.splitter_axis = axis;
        _ = platform.setCapture(hwnd);
        invalidate(a, hwnd);
        return true;
    }
    // activate the pane that was clicked
    const pr = paneRect(a, paneAt(a, @as(f32, @floatFromInt(x)), @as(f32, @floatFromInt(y))));
    _ = pr;
    const clicked = paneAt(a, @as(f32, @floatFromInt(x)), @as(f32, @floatFromInt(y)));
    if (clicked != a.layout.active_pane) {
        activatePane(a, clicked);
        updateTitle(a, hwnd);
    }
    if (inScrollbar(a, x, y)) {
        a.viewport.sb_dragging = true;
        _ = platform.setCapture(hwnd);
        // focus: grab the thumb where it was clicked; clicking the
        // track outside the thumb jumps (thumb centered at cursor).
        // Both fy2 and sc2.ty are ABSOLUTE client-space y.
        const fr = paneRect(a, a.layout.active_pane);
        const fy2 = @as(f32, @floatFromInt(y));
        const content_h2 = @as(f32, @floatFromInt(a.workspace.buffer.lineCount())) * lineHeight(
            a,
        );
        if (content_h2 > fr.h and fr.h > 0) {
            const sc2 = sbThumbGeom(a, fr.y, fr.h, a.workspace.editor.viewport.scroll_px);
            if (fy2 >= sc2.ty and fy2 <= sc2.ty + sc2.th) {
                a.viewport.sb_grab_off = fy2 - sc2.ty;
            } else {
                a.viewport.sb_grab_off = 0;
            }
        } else {
            a.viewport.sb_grab_off = 0;
        }
        scrollFromTrackY(a, y);
        invalidate(a, hwnd);
        return true;
    }
    a.window.mouse_dragging = true;
    _ = platform.setCapture(hwnd);
    const ht = hitTest(a, x, y);
    a.workspace.editor.clearExtraCursors();
    a.workspace.editor.cursor = a.workspace.buffer.lineColToByte(ht.line, ht.col);
    a.workspace.editor.anchor = a.workspace.editor.cursor;
    invalidate(a, hwnd);
    return true;
}

/// WM_LBUTTONUP: end the drag and release the capture.
pub fn mouseUp(a: *App, _: input_mod.Event) bool {
    const hwnd = a.window.hwnd;
    const was_splitter = a.viewport.splitter_dragging;
    a.window.mouse_dragging = false;
    a.viewport.sb_dragging = false;
    a.viewport.splitter_dragging = false;
    _ = platform.releaseCapture();
    if (was_splitter) {
        a.viewport.splitter_hot = false;
        invalidate(a, hwnd);
        return true;
    }
    invalidate(a, hwnd);
    return true;
}

/// WM_MOUSEMOVE: arm the leave tracking, drag the scrollbar or the selection,
/// and drive the scrollbar hover/fade repaint.
pub fn mouseMove(a: *App, ev: input_mod.Event) bool {
    const hwnd = a.window.hwnd;
    if (!a.window.tracking_mouse) {
        var tme = w.TRACKMOUSEEVENT{
            .cbSize = @sizeOf(w.TRACKMOUSEEVENT),
            .dwFlags = w.TME_LEAVE,
            .hwndTrack = hwnd,
            .dwHoverTime = 0,
        };
        if (platform.trackMouseEvent(&tme) != 0) a.window.tracking_mouse = true;
    }
    if (a.viewport.splitter_dragging) {
        const pos = if (a.viewport.splitter_axis == .vertical) ev.x else ev.y;
        setSplitterPosition(a, a.viewport.splitter_axis, @floatFromInt(pos));
        invalidate(a, hwnd);
        return true;
    }
    if (a.viewport.sb_dragging) {
        const sy = ev.y;
        scrollFromTrackY(a, sy);
        invalidateScroll(a, hwnd);
        return true;
    }
    {
        const splitter_hot = splitterAt(a, @floatFromInt(ev.x), @floatFromInt(ev.y)) != null;
        if (splitter_hot != a.viewport.splitter_hot) {
            a.viewport.splitter_hot = splitter_hot;
            invalidate(a, hwnd);
        }
        // scrollbar hover (focus scrollbar_hover thumb color)
        const mx = ev.x;
        const my = ev.y;
        const hot = inScrollbar(a, mx, my);
        if (hot != a.viewport.sb_hot) {
            a.viewport.sb_hot = hot;
            invalidate(a, hwnd);
        }
        // focus's fade-in is driven by its continuous frame loop; in
        // this event-driven loop the mouse move itself must request
        // the repaint while the proximity opacity is changing.
        const pt = sbProximityT(
            a,
        );
        if (@abs(pt - a.viewport.sb_prox_prev) > 0.01) {
            a.viewport.sb_prox_prev = pt;
            invalidate(a, hwnd);
        }
    }
    if (a.window.mouse_dragging) {
        a.window.last_input_tick = platform.nowTicks();
        const x = ev.x;
        const y = ev.y;
        const ht = hitTest(a, x, y);
        a.workspace.editor.cursor = a.workspace.buffer.lineColToByte(ht.line, ht.col);
        ensureCursorVisible(
            a,
        );
        clampScroll(
            a,
        );
        invalidate(a, hwnd);
    }
    return true;
}

/// WM_MOUSEWHEEL: the wheel acts on the pane under the cursor (screen coords in
/// the message); a whole notch starts the tween, finer deltas snap directly.
pub fn wheelVertical(a: *App, ev: input_mod.Event) bool {
    const hwnd = a.window.hwnd;
    // Wheel delta is a SIGNED i16 in the high word; negative (scroll
    // down) must not go through @intCast to i16 (overflow panic).
    const delta = ev.wheel_delta;
    if (ev.mods.shift) {
        // Shift+wheel = horizontal scroll
        a.workspace.editor.viewport.scroll_x -= @as(f32, @floatFromInt(delta)) * 0.5 * a.renderer.dpi_scale;
        if (a.workspace.editor.viewport.scroll_x < 0) a.workspace.editor.viewport.scroll_x = 0;
        invalidate(a, hwnd);
        return true;
    }
    // focus: scroll_y.target -= wheel delta, 1:1 wheel units to px
    // (WHEEL_SENSITIVITY = 1.0, not DPI-scaled). A plain notch is a
    // multiple of WHEEL_DELTA (120) and starts the 0.1s tween;
    // high-resolution wheels send small deltas in rapid succession
    // and snap directly (mouse.smooth_scroll check in draw.jai).
    const delta_px: f32 = @floatFromInt(delta);
    // focus: the wheel acts on the pane UNDER THE CURSOR. The
    // viewport is global (active-pane scoped), so target the hovered
    // pane by activating it — without this, wheeling a newly split
    // pane silently scrolls the active one and the hovered pane
    // looks frozen until the next click.
    {
        var pt = w.POINT{ .x = ev.screen_x, .y = ev.screen_y };
        _ = platform.screenToClient(hwnd, &pt);
        const hovered = paneAt(a, @floatFromInt(pt.x), @floatFromInt(pt.y));
        if (hovered != a.layout.active_pane) {
            activatePane(a, hovered);
            invalidate(a, hwnd); // full repaint: both panes' slots changed
        }
    }
    if (@mod(delta, 120) == 0) {
        startScrollTween(a, a.workspace.editor.viewport.scroll_px_target - delta_px);
    } else {
        a.workspace.editor.viewport.scroll_px_target = @min(@max(a.workspace.editor.viewport.scroll_px_target - delta_px, 0.0), maxScrollPx(
            a,
        ));
        a.workspace.editor.viewport.scroll_px = a.workspace.editor.viewport.scroll_px_target;
        a.workspace.editor.viewport.scroll_anim_active = false;
        a.workspace.editor.viewport.scroll_line = viewport.rowFromPx(a, a.workspace.editor.viewport.scroll_px);
        noteScrollActivity(
            a,
        );
    }
    invalidateScroll(a, hwnd);
    return true;
}

/// WM_MOUSEHWHEEL (tilt wheel): horizontal scroll.
pub fn wheelHorizontal(a: *App, ev: input_mod.Event) bool {
    const hwnd = a.window.hwnd;
    const delta_h = ev.wheel_delta;
    a.workspace.editor.viewport.scroll_x += @as(f32, @floatFromInt(delta_h)) * 1.5 * a.renderer.dpi_scale;
    if (a.workspace.editor.viewport.scroll_x < 0) a.workspace.editor.viewport.scroll_x = 0;
    invalidate(a, hwnd);
    return true;
}

/// WM_MOUSELEAVE: clear the scrollbar hover state.
pub fn mouseLeave(a: *App, _: input_mod.Event) bool {
    const hwnd = a.window.hwnd;
    a.window.tracking_mouse = false;
    if (a.viewport.sb_hot) {
        a.viewport.sb_hot = false;
        invalidate(a, hwnd);
    }
    return true;
}
