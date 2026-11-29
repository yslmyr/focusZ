//! Caret geometry + IME anchoring (A6 split of paint.zig): client-pixel
//! caret positions, wrap-aware prefix measurement and the per-frame IME
//! composition sync. Plain fns on App, re-exported by paint.zig.

const num = @import("../num.zig");
const SmallBuf = @import("../small_buf.zig").SmallBuf;
const app_mod = @import("../app.zig");
const App = app_mod.App;
const viewport = @import("../viewport.zig");
const render = @import("../render.zig");
const platform = @import("../platform/mod.zig");
const gutterWidth = viewport.gutterWidth;
const lineHeight = viewport.lineHeight;
const measurePrefixBytes = viewport.measurePrefixBytes;
const measurePrefix = viewport.measurePrefix;
const padLeft = viewport.padLeft;
const padTop = viewport.padTop;
const textOriginX = viewport.textOriginX;
const statusBarHeight = viewport.statusBarHeight;
const paneRect = viewport.paneRect;
const activePaneYOff = viewport.activePaneYOff;
const pane = @import("pane.zig");
pub const replace_prompt = pane.replace_prompt;
const visibleRows = viewport.visibleRows;

pub fn wrapRowOfCursor(a: *App, lc: anytype) usize {
    // The row table (viewport) holds every line's absolute first visual row;
    // the caret's row is its line's base + the segment containing the column,
    // minus the first visible row (the scroll position IS an absolute row in
    // wrap mode).
    return viewport.cursorAbsRow(a, lc) -| a.workspace.editor.viewport.scroll_line;
}

/// The caret's visual row inside its pane: the wrap segment row when soft wrap
/// is on (wrapRowOfCursor), otherwise how many rows the caret line sits below
/// the first visible one. The drawing path still applies its own visibility
/// guards on top (a caret outside the visible rows is skipped, not drawn).
pub fn caretRowOffset(a: *App, lc: anytype) usize {
    if (a.layout.line_wrap) return wrapRowOfCursor(a, lc);
    return lc.line -| a.workspace.editor.viewport.scroll_line;
}

/// Horizontal width of the prefix UP TO `col` measured WITHIN the caret's
/// wrap segment: with wrap on, the segment start (not the line start) is the
/// origin — measuring from the line start made a caret that crossed a wrap
/// boundary land at its pre-wrap horizontal position (user report). Without
/// wrap this is the plain line prefix.
pub fn caretPrefixWidth(a: *App, lc: anytype, col: usize) f32 {
    const line_start = a.workspace.buffer.lineColToByte(lc.line, 0);
    var from_col: usize = 0;
    if (a.layout.line_wrap) {
        const text_w = viewport.wrapTextWidth(a);
        var lb: SmallBuf(u8, 8192) = .{};
        defer lb.deinit();
        const content = a.workspace.buffer.lineContentInto(lc.line, &lb);
        var seg_buf: SmallBuf(usize, 256) = .{};
        defer seg_buf.deinit();
        const seg_starts = viewport.wrapSegmentsInto(a, content, text_w, &seg_buf);
        var k: usize = 0;
        while (k + 1 < seg_starts.len and seg_starts[k + 1] <= col) k += 1;
        from_col = seg_starts[k];
    }
    return measurePrefixBytes(a, line_start + from_col, col - from_col);
}

/// Caret block top-left in CLIENT pixels (floating point) for the pane drawn
/// at (origin_x, origin_y) with the sub-row vertical offset `yoff`.
/// `row_off` comes from caretRowOffset. Was inline in drawPaneBody:
/// x = textOriginX + measurePrefixBytes(line_start, col),
/// y = draw_y0 + padTop + row_off * lineHeight + scroll_yoff.
pub fn caretOrigin(a: *App, origin_x: f32, origin_y: f32, yoff: f32, lc: anytype, row_off: usize) struct { x: f32, y: f32 } {
    return .{
        .x = origin_x + gutterWidth(a) + padLeft(a) - a.workspace.editor.viewport.scroll_x +
            caretPrefixWidth(a, lc, lc.col),
        .y = origin_y + padTop(a) + @as(f32, @floatFromInt(row_off)) * lineHeight(a) + yoff,
    };
}

pub const CaretPos = struct { x: i32, y: i32 };

/// Prompt of an overlay input row (paintOverlay draws it, the IME anchor
/// measures it): shared so the two can never disagree about where the typed
/// text starts.
pub fn overlayPrompt(kind: app_mod.OverlayKind) []const u8 {
    const i18n = @import("../i18n.zig");
    return switch (kind) {
        .go_to_line => i18n.t(.p_goto),
        .find, .replace => i18n.t(.p_find), // the replace row has its own prompt below
        .confirm => i18n.t(.o_confirm_close),
        .none => "",
    };
}

/// Client-pixel caret of the overlay's input row, or null when no input
/// overlay is open. Same coordinates paintOverlay uses: the input bar sits
/// above the status bar (the replace overlay stacks its second row on top),
/// the text starts after padLeft*2 + the prompt width.
/// The confirm prompt has no input field (focus's Y/N dialog), and
/// .commands/.files never open in this window (they use the palette window,
/// FINDINGS #13) - both return null.
pub fn overlayInputCaretPos(a: *App) ?CaretPos {
    const kind = a.overlay.kind;
    if (kind != .find and kind != .replace and kind != .go_to_line) return null;
    const lh = lineHeight(a);
    const bar_h = lh + 4.0 * padTop(a);
    const base_y = @as(f32, @floatFromInt(a.window.client_h)) - statusBarHeight(a);
    const px = padLeft(a) * 2.0;
    var prompt: []const u8 = overlayPrompt(kind);
    var text: []const u8 = a.overlay.text[0..a.overlay.len];
    var row_y = base_y - bar_h + 2.0 * padTop(a);
    if (kind == .replace and a.overlay.field == 1) {
        prompt = replace_prompt();
        text = a.overlay.replace_text[0..a.overlay.replace_len];
        row_y = base_y - bar_h * 2.0 + 2.0 * padTop(a);
    }
    const x = px + a.renderer.measureText(prompt) +
        (if (text.len > 0) a.renderer.measureText(text) else 0.0);
    return .{ .x = num.floorInt(i32, x), .y = num.floorInt(i32, row_y) };
}

/// The ACTIVE pane's caret block top-left in client pixels — the anchor for
/// the IME composition window and the candidate list. Reads paneRect (not the
/// transient layout.draw_* clone) so it is valid outside paint, and the pane's
/// own sub-row offset (activePaneYOff) so a running scroll tween cannot leave
/// the candidate list a row behind the caret.
///
/// Known parity quirk (kept deliberately: this function mirrors the DRAWN
/// caret, it does not fix it): in soft-wrap mode the draw code measures the
/// caret column over the WHOLE logical line, not from the start of the visual
/// segment, so the drawn caret (and therefore the IME anchor) sits at the
/// full-line prefix width. Fixing that is a separate, pixel-pinned change.
pub fn caretClientPos(a: *App) CaretPos {
    // An open input overlay owns the caret: composed text lands in ITS row, not
    // in the editor pane behind it (Ctrl+F / Ctrl+H / Ctrl+G typing).
    if (overlayInputCaretPos(a)) |p| return p;
    const lc = a.workspace.buffer.byteToLineCol(a.workspace.editor.focusCursor().cursor);
    const r = paneRect(a, a.layout.active_pane);
    const p = caretOrigin(a, r.x, r.y, activePaneYOff(a), lc, caretRowOffset(a, lc));
    // IMM takes integers, and the anchor must be the block's FIRST PIXEL:
    // Renderer.fillRect floors both edges on both backends (render.zig), so
    // the drawn caret starts at (floor(x), floor(y)); the same rule here lands
    // the composition/candidate window exactly on it (@round would sit one
    // pixel right whenever a font advance leaves a fractional x).
    return .{ .x = num.floorInt(i32, p.x), .y = num.floorInt(i32, p.y) };
}

/// Keep a running IME composition on the caret: compute the caret's client
/// position, push it to the IME (composition window + candidate list) and
/// remember it - but only when it actually moved, so the steady state costs
/// nothing. 'force' re-asserts an unchanged position (used when the IME starts
/// or advances a composition, where the context may be brand new). Returns true
/// when a position was pushed, which is what the tests pin the "only on move"
/// rule to.
///
/// Call sites (never per painted frame, but otherwise as wide as possible):
/// after every input frame (typing, backspace, arrows, Home/End, PgUp/PgDn,
/// Ctrl+G, mouse click, wheel, pane switch, wrap toggle), from the frame pump
/// while a scroll tween runs, on window resize, and forced on
/// WM_IME_STARTCOMPOSITION / WM_IME_COMPOSITION.
pub fn syncImePos(a: *App, force: bool) bool {
    // No composition in flight: the IME has nothing to follow, so skip BOTH the
    // caret measurement and the IMM calls. These syncs run on every input frame
    // and on every frame-pump tick, i.e. up to 100x/s while scrolling - poking
    // IMM that often is measurable (wheel paint p50 20.0ms -> 24.7ms) and is
    // pure waste when no composition exists.
    if (!force and !a.window.ime_composing) return false;
    const pos = caretClientPos(a);
    if (!force and a.window.ime_anchor_valid and
        a.window.ime_anchor_x == pos.x and a.window.ime_anchor_y == pos.y) return false;
    a.window.ime_anchor_x = pos.x;
    a.window.ime_anchor_y = pos.y;
    a.window.ime_anchor_valid = true;
    // No window (unit tests, headless app): the cache is still maintained, so
    // the callers' behaviour is testable without an HWND.
    if (a.window.hwnd != null) platform.setImeCompositionPos(.{ .handle = a.window.hwnd }, pos.x, pos.y);
    return true;
}

/// Match the IME composition font to the editor text (see
/// platform.setImeCompositionFont). Called when a composition starts: that is
/// the documented moment for it, and it also picks up a font-size change
/// (Ctrl+Plus/Minus) for the next composition. Cheap enough for every start
/// (one IMM call) and never called per frame.
pub fn syncImeFont(a: *App) void {
    if (a.window.hwnd == null) return;
    platform.setImeCompositionFont(
        .{ .handle = a.window.hwnd },
        a.renderer.imeFamily(),
        a.renderer.imeFontHeight(),
    );
}
