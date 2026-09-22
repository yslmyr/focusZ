// paint pipeline: back buffer, panes, strips, status/overlay rendering
// (focus draw.jai); state lives in App (app.zig).
const std = @import("std");

const render = @import("render.zig");
const Editor = @import("editor.zig").Editor;
const file_io = @import("file_io.zig");
const commands = @import("commands.zig");
const wchar = @import("wchar.zig");
const build = @import("build.zig");
const regex = @import("regex.zig");
const theme = @import("theme.zig");
const highlight = @import("highlight.zig");
const langs_data = @import("langs_data.zig");
const app_mod = @import("app.zig");

const App = app_mod.App;
const w = @import("c.zig").w;
const platform = @import("platform/mod.zig");
const dialog_mod = @import("widgets/dialog.zig");

const viewport = @import("viewport.zig");
const PaneRect = viewport.PaneRect;

const activePaneYOff = @import("viewport.zig").activePaneYOff;
const buildPanelHeight = @import("viewport.zig").buildPanelHeight;
const cursorWidth = @import("viewport.zig").cursorWidth;
const displayPath = @import("search.zig").displayPath;
const filteredCommands = @import("overlay.zig").filteredCommands;
const filteredFiles = @import("overlay.zig").filteredFiles;
const gutterWidth = @import("viewport.zig").gutterWidth;
const lineHeight = @import("viewport.zig").lineHeight;
const updateScrollTween = @import("viewport.zig").updateScrollTween;
const measurePrefix = @import("viewport.zig").measurePrefix;
const measurePrefixBytes = @import("viewport.zig").measurePrefixBytes;
const padLeft = @import("viewport.zig").padLeft;
const padTop = @import("viewport.zig").padTop;
const paneCount = @import("viewport.zig").paneCount;
const paneRect = @import("viewport.zig").paneRect;
const sbOpacity = @import("viewport.zig").sbOpacity;
const sbThumbGeom = @import("viewport.zig").sbThumbGeom;
const scrollbarWidth = @import("viewport.zig").scrollbarWidth;
const statusBarHeight = @import("viewport.zig").statusBarHeight;
const textOriginX = @import("viewport.zig").textOriginX;
const wrapCharsPerRow = @import("viewport.zig").wrapCharsPerRow;

// ---- shared widget primitives (P4 finishing) ----
// focus draw.jai vocabulary (draw_rect / draw_rounded_rect / draw_button /
// draw_text_input / draw_scrollbar): thin forwards onto the backend-agnostic
// Renderer entry points, so widget code names the shape instead of the backend
// call. Every primitive is exactly the fillRect / fillRoundRectArgb / drawText
// sequence it replaces, so switching a call site over is pixel-identical by
// construction (verified by the pixel suite + A6 controlled comparison).

/// Text run at (x, y) in the caller brush (names, list rows, status text).
pub fn drawText(r: *render.Renderer, s: []const u8, x: f32, y: f32, brush: ?render.Brush) void {
    r.drawText(s, x, y, brush);
}

/// Filled rectangle (list rows, carets, separators, panel bands).
pub fn drawRect(r: *render.Renderer, x: f32, y: f32, width: f32, height: f32, brush: ?render.Brush) void {
    r.fillRect(x, y, width, height, brush);
}

/// Filled rounded rectangle with a per-call ARGB color: overlay panels, the
/// palette soft shadow bands and the scrollbar (whose alpha animates per frame).
pub fn drawRoundedRect(r: *render.Renderer, x: f32, y: f32, width: f32, height: f32, radius: f32, argb: u32) void {
    r.fillRoundRectArgb(x, y, width, height, radius, argb);
}

/// Frame of `thickness` px around the rect: four filled edges in the caller
/// brush (focus draw_rect with a line width; corners stay square like focus).
pub fn drawBorder(r: *render.Renderer, x: f32, y: f32, width: f32, height: f32, thickness: f32, brush: ?render.Brush) void {
    drawRect(r, x, y, width, thickness, brush); // top
    drawRect(r, x, y + height - thickness, width, thickness, brush); // bottom
    if (height > 2.0 * thickness) {
        drawRect(r, x, y + thickness, thickness, height - 2.0 * thickness, brush); // left
        drawRect(r, x + width - thickness, y + thickness, thickness, height - 2.0 * thickness, brush); // right
    }
}

/// Button: rounded background + a label inset by `pad` and vertically centered
/// (focus draw_button). Ready for the widget layer; the confirm dialog still
/// paints its buttons as an overlay prompt string.
pub fn drawButton(
    r: *render.Renderer,
    x: f32,
    y: f32,
    width: f32,
    height: f32,
    radius: f32,
    bg_argb: u32,
    label: []const u8,
    label_brush: ?render.Brush,
    pad: f32,
) void {
    drawRoundedRect(r, x, y, width, height, radius, bg_argb);
    drawText(r, label, x + pad, y + (height - r.line_height) * 0.5, label_brush);
}

/// Input row: prompt + text + block caret (focus draw_text_input). The caret
/// sits flush with the text origin at the full line height; `caret_w` is the
/// caller cursor width so the overlay and the palette keep their own metrics.
pub fn drawTextInput(
    r: *render.Renderer,
    x: f32,
    y: f32,
    prompt: []const u8,
    prompt_brush: ?render.Brush,
    text: []const u8,
    text_brush: ?render.Brush,
    caret_w: f32,
    caret_brush: ?render.Brush,
) void {
    drawText(r, prompt, x, y, prompt_brush);
    const pw = r.measureText(prompt);
    drawText(r, text, x + pw, y, text_brush);
    const tw = if (text.len > 0) r.measureText(text) else 0.0;
    drawRect(r, x + pw + tw, y, caret_w, r.line_height, caret_brush);
}

/// Scrollbar part - track or thumb (focus draw_scrollbar): a rounded rect whose
/// alpha the caller animates with hover proximity / fade-out.
pub fn drawScrollbar(r: *render.Renderer, x: f32, y: f32, width: f32, height: f32, radius: f32, argb: u32) void {
    drawRoundedRect(r, x, y, width, height, radius, argb);
}

/// Multiply the theme color's baked alpha by the fade opacity (0..1).
/// focus: color_vec4.w *= opacity. ARGB: alpha is the top byte.
pub fn mulAlpha(argb: u32, opacity: f32) u32 {
    if (opacity >= 1.0) return argb;
    if (opacity <= 0.0) return argb & 0x00FFFFFF;
    const scaled: f32 = @as(f32, @floatFromInt((argb >> 24) & 0xFF)) * opacity;
    return (argb & 0x00FFFFFF) | (@as(u32, @intFromFloat(scaled)) << 24);
}

/// FNV-1a 64 over bytes — strip cache key base.
pub fn stripHash(s: []const u8) u64 {
    var h: u64 = 0xcbf29ce484222325;
    for (s) |c| {
        h ^= c;
        h *%= 0x100000001b3;
    }
    return h;
}

pub fn ensureBackBuffer(a: *App, hdc: w.HDC, bw: i32, bh: i32) bool {
    const s = a.renderer.backSize();
    if (a.renderer.hasBackBuffer() and s.w == bw and s.h == bh) return true;
    if (!a.renderer.resizeBackBuffer(hdc, bw, bh)) return false;
    a.painter.last_painted_px = -1; // fresh buffer: needs a full paint
    return true;
}

pub fn destroyBackBuffer(a: *App) void {
    a.renderer.destroyBackBuffer();
}

pub fn invalidate(a: *App, hwnd: w.HWND) void {
    a.painter.scroll_frame_clean = false; // state changed: no shifting old pixels
    a.painter.need_full = true;
    a.painter.invalidated = true;
    platform.invalidate(.{ .handle = hwnd });
}

/// invalidate + SYNCHRONOUS present. For state the user must see the instant
/// it arms (the quit confirm): the queued WM_PAINT an ordinary invalidate
/// relies on can sit behind caption-button tracking on the real X-button
/// path, and the first quit attempt then showed nothing (user report
/// 2026-09-22). UpdateWindow dispatches WM_PAINT directly, bypassing the
/// queue.
pub fn invalidateNow(a: *App, hwnd: w.HWND) void {
    invalidate(a, hwnd);
    platform.updateWindow(.{ .handle = hwnd });
    render.trace("invalidateNow: done", .{});
}

/// Only the scroll position changed — allow the incremental scroll path.
pub fn invalidateScroll(a: *App, hwnd: w.HWND) void {
    if (a.painter.invalidated and a.painter.need_full) return; // a full repaint already covers it
    if (a.overlay.kind != .none) { // in-window overlay sits over the pane area
        invalidate(a, hwnd);
        return;
    }
    a.painter.inc_pending = .scroll; // scroll supersedes a pending scrollbar-only
    a.painter.invalidated = true;
    platform.invalidate(.{ .handle = hwnd });
}

/// Only scrollbar visuals changed (thumb position/opacity during fade).
pub fn invalidateScrollbar(a: *App, hwnd: w.HWND) void {
    if (a.painter.invalidated) return; // a full repaint or scroll already covers it
    if (a.workspace.editor.viewport.scroll_px != a.painter.last_painted_px) { // content still needs to catch up
        a.painter.inc_pending = .scroll;
    } else {
        a.painter.inc_pending = .scrollbar_only;
    }
    a.painter.invalidated = true;
    platform.invalidate(.{ .handle = hwnd });
}

/// Line content for read-only paths : lines longer than `stack` get an
/// exact-size heap copy instead of the old silent 8KB truncation. `heap`
/// must be freed by the caller:
/// var heap: ?[]u8 = null;
/// defer if (heap) |h| app.allocator.free(h);
/// On allocation failure the truncated stack slice is returned — read-only
/// degradation, no data can be lost (unlike the H2 edit paths).
pub fn lineContentBig(a: *App, line: usize, stack: []u8, heap: *?[]u8) []const u8 {
    const need = a.workspace.buffer.lineLenNoNewline(line);
    if (need <= stack.len) return a.workspace.buffer.lineSlice(line, stack);
    const h = a.allocator.alloc(u8, need) catch return a.workspace.buffer.lineSlice(line, stack);
    heap.* = h;
    return a.workspace.buffer.lineSlice(line, h);
}

/// Opt-in frame dump (FOCUSZ_FRAME_DUMP=<path>): after every presented frame
/// write the back buffer as raw BGRA (top-down, w*h*4 bytes) plus
/// "<path>.size" holding "WxH". The controlled regression driver compares
/// these dumps: it is the frame the APP rendered, independent of DWM
/// composition (PrintWindow returns a stale surface for the flip-model
/// swapchain while the desktop is locked or the window is occluded).
/// Nothing happens unless the variable is set; it is a diagnostic, like
/// FOCUSZ_FRAME_STATS / FOCUSZ_TRACE.
var frame_dump: [512]u16 = @splat(0);
var frame_dump_len: usize = 0;
var frame_dump_checked: bool = false;
fn frameDumpPath() ?[*:0]const u16 {
    if (!frame_dump_checked) {
        frame_dump_checked = true;
        const n = platform.readEnv(std.unicode.utf8ToUtf16LeStringLiteral("FOCUSZ_FRAME_DUMP"), &frame_dump);
        if (n > 0 and n < frame_dump.len - 1) frame_dump_len = n;
    }
    if (frame_dump_len == 0) return null;
    return @ptrCast(&frame_dump);
}

fn dumpFrame(a: *App, wpx: i32, hpx: i32) void {
    const path = frameDumpPath() orelse return;
    if (wpx <= 0 or hpx <= 0) return;
    const pixels = a.renderer.readbackPixels(a.allocator) catch return;
    defer a.allocator.free(pixels);
    _ = platform.writeFile(path, std.mem.sliceAsBytes(pixels));
    // "<path>.size" carries the dimensions the raw dump does not.
    var sbuf: [512]u16 = @splat(0);
    var i: usize = 0;
    while (i < frame_dump_len and i + 8 < sbuf.len) : (i += 1) sbuf[i] = frame_dump[i];
    const suffix = std.unicode.utf8ToUtf16LeStringLiteral(".size");
    for (suffix, 0..) |c, k| sbuf[i + k] = c;
    sbuf[i + suffix.len] = 0;
    var nbuf: [32]u8 = undefined;
    const text = std.fmt.bufPrint(&nbuf, "{d}x{d}\n", .{ wpx, hpx }) catch return;
    _ = platform.writeFile(@ptrCast(&sbuf), text);
}

pub fn paint(a: *App, hdc: w.HDC) void {
    // P0b: 帧耗时样本（FOCUSZ_FRAME_STATS 未设置时 record 是空操作）
    const frame_t0 = viewport.qpcNow();
    defer a.frames.record(viewport.qpcNow() -% frame_t0);
    // Seed from the tracked client size: for a memory DC (tests) there is no
    // window, so the platform helper returns null and the tracked size is used
    // (this used to read unfiltered stack garbage).
    var wpx: i32 = a.window.client_w;
    var hpx: i32 = a.window.client_h;
    if (platform.dcClientRect(hdc)) |r| {
        wpx = r.w;
        hpx = r.h;
    }
    if (wpx <= 0 or hpx <= 0) return;

    // focus: while the wheel tween runs, viewport.top advances every frame
    // and a redraw is requested until it reaches the target. Here the frame
    // pump (WM_TIMER 2) advances the tween; paint only renders current state.
    a.viewport.sb_needs_repaint = false; // recomputed by the pane's scrollbar draw

    // Advance the tween BEFORE rendering: frames are time-based (qpc), so a
    // paint that arrives late — WM_TIMER is the lowest-priority message and
    // input bursts coalesce it — still shows the elapsed-correct position
    // instead of backtracking under the timer's feet.
    if (a.workspace.editor.viewport.scroll_anim_active) _ = updateScrollTween(a);

    // Persistent back buffer: scroll ticks recompose the active pane;
    // other state changes render the full frame into it, and
    // the completed frame is presented in one BitBlt (no flicker).
    if (!ensureBackBuffer(a, hdc, wpx, hpx)) return;

    // A paint without our outstanding invalidation (system exposure) or with
    // pending non-scroll state changes must render fully; otherwise take the
    // requested incremental path.
    const do_full = a.painter.need_full or !a.painter.invalidated;
    var rendered_incrementally = false;
    if (!do_full and a.painter.inc_pending == .scroll) {
        rendered_incrementally = scrollStepPaint(
            a,
        );
    } else if (!do_full and a.painter.inc_pending == .scrollbar_only) {
        rendered_incrementally = scrollbarOnlyPaint(
            a,
        );
    }
    if (!rendered_incrementally) {
        a.renderer.beginBackFrame() catch return;
        a.renderer.beginFrame(); // resets the strip-creation budget
        paintFullFrame(a, wpx, hpx);
        a.painter.last_painted_px = a.workspace.editor.viewport.scroll_px;
    }

    // Interactive frames (the incremental paths: scroll tween, scrollbar drag,
    // scrollbar fade) present WITHOUT waiting for vblank: the 10ms frame pump
    // already paces them, and blocking there only adds latency. Measured with
    // FOCUSZ_FRAME_DUMP off (its 14.5MB/frame write dominates any A9 number):
    // present p50 0.58ms with sync 0, frame dt p50 15.3ms / 65fps.
    const animated = rendered_incrementally or a.workspace.editor.viewport.scroll_anim_active or
        a.viewport.sb_dragging or a.viewport.sb_fade_active;
    if (!a.renderer.present(hdc, wpx, hpx, animated)) {
        // D2D device lost and recovery left no working surface: force a
        // full repaint next tick through whatever backend survived.
        a.painter.need_full = true;
        a.painter.invalidated = true;
        a.painter.scroll_frame_clean = false;
        a.painter.last_painted_px = -1;
        platform.invalidate(.{ .handle = a.window.hwnd });
    }
    // Consume the pending invalidation; the default next paint is full
    // unless a new incremental request arrives first.
    a.painter.invalidated = false;
    a.painter.inc_pending = .none;
    a.painter.need_full = false;
    a.painter.scroll_frame_clean = true; // back buffer matches current state
    dumpFrame(a, wpx, hpx); // FOCUSZ_FRAME_DUMP: no-op unless set
}

/// Full (non-incremental) render of the whole window into the back buffer.
pub fn paintFullFrame(a: *App, wpx: i32, hpx: i32) void {
    a.renderer.clear(a.theme.background);
    const anim_yoff = activePaneYOff(
        a,
    );

    // ---- native caption (focus-style): DWM draws the title bar and its
    // min/max/close buttons over a CAPTION_COLOR matching the theme, so no
    // client-side title strip exists; panes start at y = 0. ----

    // ---- panes: draw each with its own editor/buffer/scroll ----
    {
        const saved_buf = a.workspace.buffer;
        const saved_ed = a.workspace.editor;
        const saved_x0 = a.layout.draw_x0;
        const saved_y0 = a.layout.draw_y0;
        const saved_w = a.layout.draw_w;
        const saved_h = a.layout.draw_h;
        var i: usize = 0;
        while (i < paneCount(
            a,
        )) : (i += 1) {
            const r = paneRect(a, i);
            a.layout.draw_x0 = r.x;
            a.layout.draw_y0 = r.y;
            a.layout.draw_w = r.w;
            a.layout.draw_h = r.h;
            if (a.layout.panes.items.len > 0) {
                const pe = @min(a.layout.panes.items[i].editor_idx, a.workspace.buffers.items.len -| 1);
                a.workspace.buffer = a.workspace.buffers.items[pe];
                a.workspace.editor = a.workspace.editors.items[pe];
                // Scroll state rides on the swapped-in editor (focus:
                // viewport belongs to the editor) — nothing to save/restore.
            } else {
                a.layout.draw_y0 = r.y; // single pane: keep globals as-is
            }
            // Only the active pane carries the wheel tween's sub-row offset.
            a.workspace.editor.viewport.scroll_yoff = if (i == a.layout.active_pane) anim_yoff else 0.0;
            drawPaneBody(a, i == a.layout.active_pane);
        }
        a.workspace.buffer = saved_buf;
        a.workspace.editor = saved_ed;
        a.layout.draw_x0 = saved_x0;
        a.layout.draw_y0 = saved_y0;
        a.layout.draw_w = saved_w;
        a.layout.draw_h = saved_h;
    }

    drawPaneSplitters(a);

    // Build panel + status bar.
    {
        if (a.build.visible) paintBuildPanel(a, wpx, hpx);
        paintStatusBar(a, wpx, hpx);
    }

    // Command palette / go-to-line overlay on top.
    if (a.overlay.kind != .none) {
        paintOverlay(a, wpx, hpx);
    }
    // The self-drawn confirm dialog (quit / close) sits above everything.
    if (dialog_mod.activeDialog(a) != .none) {
        drawConfirmDialog(a);
    }
    // No self-drawn window border: the native frame supplies the edge line.
}

/// Paint the draggable pane dividers. The line is deliberately kept outside
/// the pane clips so it remains visible regardless of which pane is active.
fn drawPaneSplitters(a: *App) void {
    if (paneCount(a) < 2) return;
    const line = @max(1.0, a.renderer.dpi_scale);
    const brush = if (a.viewport.splitter_hot) a.renderer.cursor_brush else a.renderer.indent_guide_brush;
    const first = paneRect(a, 0);
    const second = paneRect(a, 1);
    if (paneCount(a) == 2 and !a.layout.two_vertical) {
        a.renderer.fillRect(second.x - line * 0.5, first.y, line, first.h, brush);
    } else if (paneCount(a) == 2) {
        a.renderer.fillRect(first.x, second.y - line * 0.5, first.w, line, brush);
    } else {
        const third = paneRect(a, 2);
        a.renderer.fillRect(second.x - line * 0.5, first.y, line, first.h + third.h, brush);
        a.renderer.fillRect(first.x, third.y - line * 0.5, first.w + second.w, line, brush);
    }
}

/// Compute wrap segment start offsets for a line's content.
/// Returns count; starts[0] = 0, starts[k] are byte offsets.
pub fn wrapSegments(content: []const u8, cpr: usize, starts: []usize) usize {
    if (cpr == 0) return 1;
    starts[0] = 0;
    var n: usize = 1;
    var pos: usize = 0;
    while (pos < content.len) {
        var seg_end = @min(pos + cpr, content.len);
        // snap forward to a UTF-8 char boundary
        while (seg_end < content.len and (content[seg_end] & 0xC0) == 0x80) seg_end += 1;
        if (seg_end >= content.len) break;
        pos = seg_end;
        if (n >= starts.len) break;
        starts[n] = pos;
        n += 1;
    }
    return n;
}

/// Visual row offset of the cursor (col) when wrap is on: segments of
/// lines [scroll_line, lc.line) plus the segment containing the column.
pub fn wrapRowOfCursor(a: *App, lc: anytype) usize {
    const cpr = wrapCharsPerRow(
        a,
    );
    var seg_starts: [256]usize = undefined;
    var row: usize = 0;
    var ln = a.workspace.editor.viewport.scroll_line;
    while (ln < lc.line and ln < a.workspace.buffer.lineCount()) : (ln += 1) {
        var lb: [8192]u8 = undefined;
        var lb_heap: ?[]u8 = null;
        defer if (lb_heap) |h| a.allocator.free(h);
        const content = lineContentBig(a, ln, &lb, &lb_heap);
        const nsegs = wrapSegments(content, cpr, &seg_starts);
        row += nsegs;
    }
    var lb: [8192]u8 = undefined;
    var lb_heap: ?[]u8 = null;
    defer if (lb_heap) |h| a.allocator.free(h);
    const content = lineContentBig(a, lc.line, &lb, &lb_heap);
    const nsegs = wrapSegments(content, cpr, &seg_starts);
    var k: usize = 0;
    while (k + 1 < nsegs and seg_starts[k + 1] <= lc.col) k += 1;
    return row + k;
}

// ---- caret geometry: the ONE place the caret's client position is computed --
// The pane body paints the caret block with these coordinates, and the IME
// anchor (caretClientPos -> platform.setImeCompositionPos) is the same point
// floored to integers, so the composition window and the candidate list cannot
// drift away from the caret by construction.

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
        const cpr = wrapCharsPerRow(
            a,
        );
        var lb: [8192]u8 = undefined;
        var lb_heap: ?[]u8 = null;
        defer if (lb_heap) |h| a.allocator.free(h);
        const content = lineContentBig(a, lc.line, &lb, &lb_heap);
        var seg_starts: [256]usize = undefined;
        const nsegs = wrapSegments(content, cpr, &seg_starts);
        var k: usize = 0;
        while (k + 1 < nsegs and seg_starts[k + 1] <= col) k += 1;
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

/// Integer client pixel position (what IMM takes; see caretOrigin).
pub const CaretPos = struct { x: i32, y: i32 };

/// Prompt of an overlay input row (paintOverlay draws it, the IME anchor
/// measures it): shared so the two can never disagree about where the typed
/// text starts.
pub fn overlayPrompt(kind: app_mod.OverlayKind) []const u8 {
    return switch (kind) {
        .commands => "\u{276F} ",
        .go_to_line => "Go to line: ",
        .find, .replace => "Find: ", // the replace row has its own prompt below
        .files => "Open file: ",
        .confirm => "Unsaved changes. Close anyway? (Y/N)",
        .none => "",
    };
}

/// Prompt of the REPLACE row (the second, stacked bar of the replace overlay).
pub const replace_prompt = "Replace: ";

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
        prompt = replace_prompt;
        text = a.overlay.replace_text[0..a.overlay.replace_len];
        row_y = base_y - bar_h * 2.0 + 2.0 * padTop(a);
    }
    const x = px + a.renderer.measureText(prompt) +
        (if (text.len > 0) a.renderer.measureText(text) else 0.0);
    return .{ .x = @intFromFloat(@floor(x)), .y = @intFromFloat(@floor(row_y)) };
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
    const lc = a.workspace.buffer.byteToLineCol(a.workspace.editor.cursor);
    const r = paneRect(a, a.layout.active_pane);
    const p = caretOrigin(a, r.x, r.y, activePaneYOff(a), lc, caretRowOffset(a, lc));
    // IMM takes integers, and the anchor must be the block's FIRST PIXEL:
    // Renderer.fillRect floors both edges on both backends (render.zig), so
    // the drawn caret starts at (floor(x), floor(y)); the same rule here lands
    // the composition/candidate window exactly on it (@round would sit one
    // pixel right whenever a font advance leaves a fractional x).
    return .{ .x = @intFromFloat(@floor(p.x)), .y = @intFromFloat(@floor(p.y)) };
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

/// Wrapped-mode line rendering: walks logical lines, splits into segments,
/// draws each on its own visual row (number/current-line/selection/find/
/// tokens clipped per segment).
/// Tokens of `content[s..e]` (a wrap segment), drawn at (tx0, y).
pub fn drawSegTokens(a: *App, content: []const u8, s: usize, e: usize, tx0: f32, y: f32) void {
    var toks: [64]highlight.Token = undefined;
    const nt = highlight.tokenizeLine(content, &toks);
    var t: usize = 0;
    while (t < nt) : (t += 1) {
        const tok = toks[t];
        if (tok.start >= e) break;
        if (tok.start + tok.len <= s) continue;
        const vis_s = @max(tok.start, s);
        const vis_e = @min(tok.start + tok.len, e);
        const prefix = a.renderer.measureText(content[s..vis_s]);
        const brush = a.renderer.tokenBrush(tok.kind);
        a.renderer.drawText(content[vis_s..vis_e], tx0 + prefix, y, brush);
    }
    if (nt == 0) {
        a.renderer.drawText(content[s..e], tx0, y, a.renderer.white_brush);
    }
}

pub fn drawWrappedLines(a: *App, rows: usize, cursor_lc: anytype, all_cursors: []Editor.CursorPos, cursor_n: usize) void {
    const lh = lineHeight(
        a,
    );
    const cpr = wrapCharsPerRow(
        a,
    );
    const y0 = a.layout.draw_y0 + padTop(
        a,
    );
    var seg_starts: [256]usize = undefined;
    var line_buf: [8192]u8 = undefined;
    var num_buf: [16]u8 = undefined;

    var row: usize = 0;
    var line = a.workspace.editor.viewport.scroll_line;
    outer: while (line < a.workspace.buffer.lineCount()) : (line += 1) {
        const start = a.workspace.buffer.lineColToByte(line, 0);
        var content_heap: ?[]u8 = null;
        defer if (content_heap) |h| a.allocator.free(h);
        const content = lineContentBig(a, line, &line_buf, &content_heap);
        const nsegs = wrapSegments(content, cpr, &seg_starts);

        var seg: usize = 0;
        while (seg < nsegs) : (seg += 1) {
            if (row >= rows) break :outer;
            const y = y0 + @as(f32, @floatFromInt(row)) * lh + a.workspace.editor.viewport.scroll_yoff;
            const s = seg_starts[seg];
            const e = if (seg + 1 < nsegs) seg_starts[seg + 1] else content.len;

            // current line highlight (each segment row)
            if (line == cursor_lc.line) {
                a.renderer.fillRect(a.layout.draw_x0 + gutterWidth(
                    a,
                ), y, a.layout.draw_w - gutterWidth(
                    a,
                ), lh, a.renderer.current_line_brush);
            }

            // selections (clipped to segment)
            for (all_cursors[0..cursor_n]) |cp| {
                if (cp.anchor == cp.cursor) continue;
                const cs = @min(cp.anchor, cp.cursor);
                const ce = @max(cp.anchor, cp.cursor);
                const rs = @max(cs, start);
                const re = @min(ce, start + (e - s));
                if (re <= rs) continue;
                const col0 = rs - start;
                const col1 = re - start;
                const x0 = textOriginX(
                    a,
                ) + measurePrefix(a, content[s .. s + col0], col0);
                const x1 = textOriginX(
                    a,
                ) + measurePrefix(a, content[s .. s + col1], col1);
                a.renderer.fillRect(x0, y, x1 - x0, lh, a.renderer.selection_brush);
            }

            // line number on the first segment only (cached strip)
            if (seg == 0 and a.window.show_line_numbers) {
                const num = std.fmt.bufPrint(&num_buf, "{d}", .{line + 1}) catch "";
                const gw: i32 = @intFromFloat(@max(1.0, gutterWidth(
                    a,
                )));
                const sh: i32 = @intFromFloat(@max(1.0, lh));
                const key = stripHash(num) ^ 0xAB1749C6D3F7A115 ^ a.painter.strip_salt;
                if (a.renderer.findStrip(key, gw, sh)) |bmp| {
                    a.renderer.drawStrip(bmp, a.layout.draw_x0, y, gw, sh);
                } else if (a.renderer.beginStrip(gw, sh)) {
                    const num_w = a.renderer.measureText(num);
                    a.renderer.drawText(num, gutterWidth(
                        a,
                    ) - padLeft(
                        a,
                    ) - num_w - 6.0, 0, a.renderer.line_no_brush);
                    a.renderer.storeStrip(key, gw, sh);
                    if (a.renderer.findStrip(key, gw, sh)) |bmp|
                        a.renderer.drawStrip(bmp, a.layout.draw_x0, y, gw, sh);
                } else {
                    const num_w = a.renderer.measureText(num);
                    a.renderer.drawText(num, a.layout.draw_x0 + gutterWidth(
                        a,
                    ) - padLeft(
                        a,
                    ) - num_w - 6.0, y, a.renderer.line_no_brush);
                }
            }

            // find highlights within the segment
            if (a.overlay.find_len > 0) {
                const needle = a.overlay.find_text[0..a.overlay.find_len];
                var from: usize = s;
                while (from < e) {
                    if (e - from < needle.len) break;
                    if (std.mem.indexOf(u8, content[from..e], needle)) |idx| {
                        const abs = from + idx;
                        const x0 = textOriginX(
                            a,
                        ) + measurePrefix(a, content[s..abs], abs - s);
                        const x1 = textOriginX(
                            a,
                        ) + measurePrefix(a, content[s .. abs + needle.len], abs + needle.len - s);
                        a.renderer.fillRect(x0, y, x1 - x0, lh, a.renderer.search_brush);
                        from = abs + needle.len;
                    } else break;
                }
            }

            // tokens clipped to the segment (cached strip keyed by content +
            // segment index + wrap width, so resizing re-wraps to new keys)
            {
                const text_w = a.layout.draw_w - gutterWidth(
                    a,
                );
                const sw: i32 = @intFromFloat(@max(1.0, text_w)); // wrap never scrolls horizontally
                const sh: i32 = @intFromFloat(@max(1.0, lh));
                const key = stripHash(content) ^ (@as(u64, seg) *% 0x9E3779B97F4A7C15) ^
                    (@as(u64, cpr) *% 0xC2B2AE3D27D4EB4F) ^ a.painter.strip_salt;
                if (a.renderer.findStrip(key, sw, sh)) |bmp| {
                    a.renderer.drawStrip(bmp, textOriginX(
                        a,
                    ), y, sw, sh);
                } else if (a.renderer.beginStrip(sw, sh)) {
                    drawSegTokens(a, content, s, e, 0.0, 0.0);
                    a.renderer.storeStrip(key, sw, sh);
                    if (a.renderer.findStrip(key, sw, sh)) |bmp|
                        a.renderer.drawStrip(bmp, textOriginX(
                            a,
                        ), y, sw, sh);
                } else {
                    drawSegTokens(a, content, s, e, textOriginX(
                        a,
                    ), y);
                }
            }

            row += 1;
        }
    }
}

/// Tokenized line content, drawn at (tx0, y). Used both on-screen and inside
/// strip rendering (tx0=0 there). Adjacent tokens with the same brush merge
/// into one DrawString (most bytes of a code line are one color, and each
/// GDI+ DrawString call pays full layout cost).
pub fn drawLineTokens(a: *App, content: []const u8, tx0: f32, y: f32) void {
    var toks: [64]highlight.Token = undefined;
    const nt = highlight.tokenizeLine(content, &toks);
    if (nt == 0) {
        a.renderer.drawText(content, tx0, y, a.renderer.white_brush);
        return;
    }
    var tx = tx0;
    var i: usize = 0;
    while (i < nt) {
        const brush = a.renderer.tokenBrush(toks[i].kind);
        var j = i;
        while (j + 1 < nt and a.renderer.tokenBrush(toks[j + 1].kind) == brush) : (j += 1) {}
        const seg = content[toks[i].start .. toks[j].start + toks[j].len];
        a.renderer.drawText(seg, tx, y, brush);
        tx += a.renderer.measureText(seg);
        i = j + 1;
    }
}

pub fn drawPaneBody(a: *App, active: bool) void {
    // Recompose the pane from its background at the exact viewport position.
    // Transparent text, selections and the scrollbar must never accumulate
    // over pixels from a previous animation frame.
    const clip: app_mod.Band = a.painter.band_clip orelse .{ .x = a.layout.draw_x0, .y = a.layout.draw_y0, .w = a.layout.draw_w, .h = a.layout.draw_h };
    a.renderer.pushClip(clip.x, clip.y, clip.w, clip.h);
    defer a.renderer.popClip();
    // Background replacement must cover edge pixels completely. An
    // antialiased rectangle blends its boundary with the previous frame.
    a.renderer.setShapeSmoothing(false);
    a.renderer.fillRect(a.layout.draw_x0, a.layout.draw_y0, a.layout.draw_w, a.layout.draw_h, a.renderer.back_brush);
    // The gutter fill is also a background overlay: antialiased edges blend
    // with the text background per frame, which the scroll shift fast path
    // cannot reproduce (its position is static while content moves under
    // it) — keep it hard-edged like the pane background.
    a.renderer.fillRect(a.layout.draw_x0, a.layout.draw_y0, gutterWidth(
        a,
    ), a.layout.draw_h, a.renderer.gutter_brush);
    a.renderer.setShapeSmoothing(true);
    const lh = lineHeight(
        a,
    );
    const rows: usize = @intFromFloat(@max(1.0, a.layout.draw_h / lh));
    const extra: usize = if (a.workspace.editor.viewport.scroll_yoff < 0) 1 else 0; // partial row peeking in at the bottom
    var all_cursors: [64]Editor.CursorPos = undefined;
    const cursor_n = a.workspace.editor.getAllCursors(&all_cursors);
    const cursor_lc = a.workspace.buffer.byteToLineCol(a.workspace.editor.cursor);

    var line_buf: [8192]u8 = undefined;
    var num_buf: [16]u8 = undefined;
    a.window.indent_current = null; // scan restarts at the top visible line

    // FOCUSZ_TRACE witness for "which lines this paint actually puts on the
    // pane": first/last are the row indices the loop below covers. The blur
    // regression scenario asserts that a full repaint after a focus loss still
    // covers the LAST line of the file (last == lines-1) — the state assertion
    // a pixel comparison alone cannot make (FINDINGS #2b).
    {
        const lines = a.workspace.buffer.lineCount();
        const first = @min(a.workspace.editor.viewport.scroll_line, lines -| 1);
        const want_last = a.workspace.editor.viewport.scroll_line + rows + extra;
        const last = if (want_last == 0) 0 else @min(want_last - 1, lines -| 1);
        render.trace("pane draw first={d} last={d} lines={d} rows={d} extra={d} scroll_line={d} yoff={d:.3} band={s} pane_h={d:.2} lh={d:.3}", .{
            first,
            last,
            lines,
            rows,
            extra,
            a.workspace.editor.viewport.scroll_line,
            a.workspace.editor.viewport.scroll_yoff,
            if (a.painter.band_clip != null) "clip" else "full",
            a.layout.draw_h,
            lh,
        });
    }
    if (a.layout.line_wrap) {
        drawWrappedLines(a, rows + extra, cursor_lc, &all_cursors, cursor_n);
    } else {
        var line = a.workspace.editor.viewport.scroll_line;
        while (line < a.workspace.buffer.lineCount() and line < a.workspace.editor.viewport.scroll_line + rows + extra) : (line += 1) {
            const y = a.layout.draw_y0 + padTop(
                a,
            ) + @as(f32, @floatFromInt(line - a.workspace.editor.viewport.scroll_line)) * lh + a.workspace.editor.viewport.scroll_yoff;
            const start = a.workspace.buffer.lineColToByte(line, 0);
            const end = a.workspace.buffer.lineColToByte(line, std.math.maxInt(usize));
            var content_heap: ?[]u8 = null;
            defer if (content_heap) |h| a.allocator.free(h);
            const content = lineContentBig(a, line, &line_buf, &content_heap);

            // Line number FIRST, in its own gutter zone (focus scopes the two
            // zones with separate scissors: push_scissor(rect) for the editor
            // and push_scissor(line_number_panel) for the numbers). The text
            // below is then clipped to the area RIGHT of the gutter, so at
            // scroll_x > 0 no content bleeds over the numbers (user report:
            // 编辑器文字和行号栏重叠显示).
            if (a.window.show_line_numbers) {
                const num = std.fmt.bufPrint(&num_buf, "{d}", .{line + 1}) catch continue;
                const gw: i32 = @intFromFloat(@max(1.0, gutterWidth(
                    a,
                )));
                const sh: i32 = @intFromFloat(@max(1.0, lh));
                const key = stripHash(num) ^ 0xAB1749C6D3F7A115 ^ a.painter.strip_salt;
                if (a.renderer.findStrip(key, gw, sh)) |bmp| {
                    a.renderer.drawStrip(bmp, a.layout.draw_x0, y, gw, sh);
                } else if (a.renderer.beginStrip(gw, sh)) {
                    const num_w = a.renderer.measureText(num);
                    a.renderer.drawText(num, gutterWidth(
                        a,
                    ) - padLeft(
                        a,
                    ) - num_w - 6.0, 0, a.renderer.line_no_brush);
                    a.renderer.storeStrip(key, gw, sh);
                    if (a.renderer.findStrip(key, gw, sh)) |bmp|
                        a.renderer.drawStrip(bmp, a.layout.draw_x0, y, gw, sh);
                } else {
                    const num_w = a.renderer.measureText(num);
                    a.renderer.drawText(num, a.layout.draw_x0 + gutterWidth(
                        a,
                    ) - padLeft(
                        a,
                    ) - num_w - 6.0, y, a.renderer.line_no_brush);
                }
            }

            // Everything below belongs to the TEXT area: clip it to the span
            // right of the gutter for this row.
            const text_clip_x = a.layout.draw_x0 + gutterWidth(
                a,
            );
            a.renderer.pushClip(text_clip_x, a.layout.draw_y0, a.layout.draw_w - gutterWidth(
                a,
            ), a.layout.draw_h);
            defer a.renderer.popClip();

            // current line highlight
            if (line == cursor_lc.line) {
                a.renderer.fillRect(a.layout.draw_x0 + gutterWidth(
                    a,
                ), y, a.layout.draw_w - gutterWidth(
                    a,
                ), lineHeight(
                    a,
                ), a.renderer.current_line_brush);
            }

            // indent guides (focus draw.jai): level = (visual_indent-1)/a.painter.tab_size,
            // blank lines inherit the previous line's level; a 1px guide per level.
            if (a.window.show_indent_guides) {
                // local clamp: config already clamps, this guards a painter
                // default of 0 (division by zero, adversarial review r2 P1-2).
                const tab = @max(1, a.painter.tab_size);
                var indent: usize = 0;
                var only_ws = true;
                for (content) |ch| {
                    if (ch == ' ') {
                        indent += 1;
                    } else if (ch == '\t') {
                        indent += tab;
                    } else {
                        only_ws = false;
                        break;
                    }
                }
                if (!only_ws) a.window.indent_current = if (indent > 0) (indent - 1) / tab else null;
                if (a.window.indent_current) |n| {
                    var gi: usize = 0;
                    while (gi <= n) : (gi += 1) {
                        const gx = textOriginX(
                            a,
                        ) + @as(f32, @floatFromInt(gi * a.painter.tab_size)) * a.viewport.char_advance;
                        a.renderer.fillRect(gx, y, 1.0, lineHeight(
                            a,
                        ), a.renderer.indent_guide_brush);
                    }
                }
            }

            // selection highlight: every cursor's selection intersecting this line
            for (all_cursors[0..cursor_n]) |cp| {
                if (cp.anchor == cp.cursor) continue;
                const s = @min(cp.anchor, cp.cursor);
                const e = @max(cp.anchor, cp.cursor);
                if (s >= end or e <= start) continue;
                const col_start = @max(s, start) - start;
                const col_end = @min(e, end) - start;
                const x0 = textOriginX(
                    a,
                ) + measurePrefix(a, content, col_start);
                const x1 = textOriginX(
                    a,
                ) + measurePrefix(a, content, col_end);
                a.renderer.fillRect(x0, y, x1 - x0, lineHeight(
                    a,
                ), a.renderer.selection_brush);
            }

            // find-match highlights (under text)
            if (a.overlay.find_len > 0) {
                const needle = a.overlay.find_text[0..a.overlay.find_len];
                var search_from: usize = 0;
                while (std.mem.indexOf(u8, content[search_from..], needle)) |idx| {
                    const abs = search_from + idx;
                    const x0 = textOriginX(
                        a,
                    ) + measurePrefix(a, content, abs);
                    const x1 = textOriginX(
                        a,
                    ) + measurePrefix(a, content, abs + needle.len);
                    a.renderer.fillRect(x0, y, x1 - x0, lineHeight(
                        a,
                    ), a.renderer.search_brush);
                    search_from = abs + needle.len;
                    if (search_from >= content.len) break;
                }
            }

            // line content with syntax highlighting (cached strip: scrolling
            // blits pre-rendered lines, only newly exposed lines rasterize;
            // strip width tracks the line's own width — cheap to allocate and
            // deterministic for cache hits)
            {
                const text_w = a.layout.draw_w - gutterWidth(
                    a,
                );
                const max_w = text_w + 600.0;
                const line_w = a.renderer.measureText(content) + 40.0;
                const w_f = @max(@min(line_w, max_w), 1.0);
                const sw: i32 = @intFromFloat(w_f);
                const sh: i32 = @intFromFloat(@max(1.0, lh));
                const key = stripHash(content) ^ a.painter.strip_salt;
                // The strip holds the whole line when it fits under the cap; a
                // capped (very long) line only works while the visible window is
                // inside the strip's column range.
                const strip_covers = (line_w <= max_w) or (a.workspace.editor.viewport.scroll_x + text_w <= w_f);
                if (strip_covers) {
                    if (a.renderer.findStrip(key, sw, sh)) |bmp| {
                        a.renderer.drawStrip(bmp, textOriginX(
                            a,
                        ), y, sw, sh);
                    } else {
                        if (a.renderer.beginStrip(sw, sh)) {
                            drawLineTokens(a, content, 0.0, 0.0);
                            a.renderer.storeStrip(key, sw, sh);
                            if (a.renderer.findStrip(key, sw, sh)) |bmp|
                                a.renderer.drawStrip(bmp, textOriginX(
                                    a,
                                ), y, sw, sh);
                        } else {
                            drawLineTokens(a, content, textOriginX(
                                a,
                            ), y);
                        }
                    }
                } else {
                    drawLineTokens(a, content, textOriginX(
                        a,
                    ), y);
                }
            }
        }
    } // else (no wrap)

    // carets: one block cursor per cursor (skip selecting ones). Clipped to
    // the text area like the row content: at scroll_x > 0 a caret on a
    // scrolled-off column must not draw over the line numbers.
    {
        const tick = platform.nowTicks();
        const since_input = tick -| a.window.last_input_tick;
        const blink_on = (tick % 5000) < 2500; // focus: 5s blink period
        const show = since_input < 1000 or blink_on;
        a.renderer.pushClip(a.layout.draw_x0 + gutterWidth(
            a,
        ), a.layout.draw_y0, a.layout.draw_w - gutterWidth(
            a,
        ), a.layout.draw_h);
        defer a.renderer.popClip();
        if (show) {
            for (all_cursors[0..cursor_n]) |cp| {
                if (cp.anchor != cp.cursor) continue; // has selection: no caret
                const lc = a.workspace.buffer.byteToLineCol(cp.cursor);
                // Visibility guards (unchanged): a no-wrap caret outside the
                // visible rows, or a wrap caret below the last row, is skipped.
                if (!a.layout.line_wrap and
                    (lc.line < a.workspace.editor.viewport.scroll_line or lc.line > a.workspace.editor.viewport.scroll_line + rows)) continue;
                const row_off = caretRowOffset(a, lc);
                if (a.layout.line_wrap and row_off > rows) continue;
                // Position comes from the shared caret geometry (caretOrigin /
                // caretRowOffset above) — the same values caretClientPos() hands
                // to the IME, so the anchor cannot drift from the drawn block.
                const caret = caretOrigin(a, a.layout.draw_x0, a.layout.draw_y0, a.workspace.editor.viewport.scroll_yoff, lc, row_off);
                const x = caret.x;
                const y = caret.y;
                const line_end_byte = a.workspace.buffer.lineColToByte(lc.line, std.math.maxInt(usize));
                var cw: f32 = 9.0 * a.renderer.dpi_scale;
                var char_len: usize = 0;
                if (cp.cursor < line_end_byte) {
                    const nxt = a.workspace.buffer.nextChar(cp.cursor);
                    char_len = nxt - cp.cursor;
                    const w_full = caretPrefixWidth(a, lc, lc.col + char_len);
                    cw = w_full - (x - textOriginX(
                        a,
                    ));
                    if (cw < 2.0) cw = 2.0;
                }
                a.renderer.fillRect(x, y, cw, lineHeight(
                    a,
                ), a.renderer.cursor_brush);
                if (char_len > 0) {
                    var cbuf2: [8]u8 = undefined;
                    const ch_text = a.workspace.buffer.copyRange(cp.cursor, cp.cursor + char_len, &cbuf2);
                    a.renderer.drawText(ch_text, x, y, a.renderer.back_brush);
                }
            }
        }
    }

    drawPaneScrollbar(a, active);

    // active pane border (focus active_pane_border)
    if (active and paneCount(
        a,
    ) > 1) {
        const bw = 1.5 * a.renderer.dpi_scale;
        a.renderer.fillRect(a.layout.draw_x0, a.layout.draw_y0, a.layout.draw_w, bw, a.renderer.cursor_brush);
        a.renderer.fillRect(a.layout.draw_x0, a.layout.draw_y0 + a.layout.draw_h - bw, a.layout.draw_w, bw, a.renderer.cursor_brush);
        a.renderer.fillRect(a.layout.draw_x0, a.layout.draw_y0, bw, a.layout.draw_h, a.renderer.cursor_brush);
        a.renderer.fillRect(a.layout.draw_x0 + a.layout.draw_w - bw, a.layout.draw_y0, bw, a.layout.draw_h, a.renderer.cursor_brush);
    }
}

/// focus draw_scrollbar: rounded translucent track + thumb; thumb =
/// area.h*(area.h/content_h), 5px floor, 1px shrink, drawn with the HOVER
/// color; opacity = max(proximity fade-in, post-scroll fade-out after 1s) —
/// focus scrollbar_min/max_opacity + fade delay. Uses the layout draw_* fields.
pub fn drawPaneScrollbar(a: *App, active: bool) void {
    const sbw = scrollbarWidth(
        a,
    );
    const tx = a.layout.draw_x0 + a.layout.draw_w - sbw;
    const lines: f32 = @floatFromInt(a.workspace.buffer.lineCount());
    const content_h = lines * lineHeight(
        a,
    );
    if (content_h > a.layout.draw_h and a.layout.draw_h > 0) {
        const op = if (active) sbOpacity(
            a,
        ) else 1.0;
        if (op > 0.01) {
            const radius = @max(a.viewport.char_advance / 3.0, 1.0); // focus rounding_radius_small
            drawScrollbar(&a.renderer, tx, a.layout.draw_y0, sbw, a.layout.draw_h, radius, mulAlpha(a.theme.scrollbar_track, op));
            const px = if (active) a.workspace.editor.viewport.scroll_px else @as(f32, @floatFromInt(a.workspace.editor.viewport.scroll_line)) * lineHeight(
                a,
            );
            const sc = sbThumbGeom(a, a.layout.draw_y0, a.layout.draw_h, px);
            drawScrollbar(&a.renderer, tx + 1.0, sc.ty + 1.0, sbw - 2.0, sc.th, radius, mulAlpha(a.theme.scrollbar_hover, op));
        }
    } else {
        _ = sbOpacity(
            a,
        ); // keep the fade state machine ticking
    }
}

/// Repaint the active pane at the current floating-point scroll position.
/// Reuse cached text strips, not the previous frame's composited pixels:
/// integer pixel shifts lose fractional motion and preserve stale alpha.
pub fn scrollStepPaint(a: *App) bool {
    if (!a.renderer.hasBackBuffer() or a.painter.last_painted_px < 0) return false;
    const r = paneRect(a, a.layout.active_pane);
    // Odd window sizes / fractional DPI can split a physical pixel between
    // panes. Recompose the whole frame in that case to avoid stale seams.
    if (@floor(r.x) != r.x or @floor(r.y) != r.y or
        @floor(r.w) != r.w or @floor(r.h) != r.h) return false;
    // Fast path (focus reuses the last frame when only the viewport moves):
    // shift the back buffer by the whole-pixel delta and recompose just the
    // exposed band plus the scrollbar column. A full recompose re-blits
    // every strip (~15-25ms); this is one BitBlt and one or two rows.
    const dy_f = a.workspace.editor.viewport.scroll_px - a.painter.last_painted_px;
    // (No wrap mode: wrapped segment layout does not tolerate the raw
    // pixel shift — recompose there.)
    if (!a.layout.line_wrap and a.painter.scroll_frame_clean and dy_f == @trunc(dy_f) and dy_f != 0.0 and @abs(dy_f) < r.h) {
        const dyi: i32 = @intFromFloat(dy_f);
        const lh_: f32 = lineHeight(a);
        const x0: i32 = @intFromFloat(r.x);
        const y0: i32 = @intFromFloat(r.y);
        const wi: i32 = @intFromFloat(r.w);
        const hi: i32 = @intFromFloat(r.h);
        a.renderer.beginBackFrame() catch return false;
        a.renderer.beginFrame();
        if (dyi > 0) {
            a.renderer.shiftFrame(x0, y0, wi, hi - dyi, x0, y0 + dyi);
        } else {
            a.renderer.shiftFrame(x0, y0 - dyi, wi, hi + dyi, x0, y0);
        }
        const saved_fx0 = a.layout.draw_x0;
        const saved_fy0 = a.layout.draw_y0;
        const saved_fw = a.layout.draw_w;
        const saved_fh = a.layout.draw_h;
        const saved_fyoff = a.workspace.editor.viewport.scroll_yoff;
        defer {
            a.layout.draw_x0 = saved_fx0;
            a.layout.draw_y0 = saved_fy0;
            a.layout.draw_w = saved_fw;
            a.layout.draw_h = saved_fh;
            a.workspace.editor.viewport.scroll_yoff = saved_fyoff;
        }
        a.layout.draw_x0 = r.x;
        a.layout.draw_y0 = r.y;
        a.layout.draw_w = r.w;
        a.layout.draw_h = r.h;
        a.workspace.editor.viewport.scroll_yoff = activePaneYOff(a);
        // Exposed band, ROW-ALIGNED: a band that cuts through a row leaves
        // that row's upper half shifted and lower half fresh — sub-pixel AA
        // differs at the seam. Extend the band outward to whole rows.
        const top_y = r.y + padTop(a) + a.workspace.editor.viewport.scroll_yoff; // scroll_line's row top
        if (dyi > 0) {
            const raw_top = r.y + r.h - @as(f32, @floatFromInt(dyi));
            const row: f32 = @floor((raw_top - top_y) / lh_);
            const band_y = @max(r.y, top_y + row * lh_);
            a.painter.band_clip = .{ .x = r.x, .y = band_y, .w = r.w, .h = r.y + r.h - band_y };
        } else {
            const raw_bot = r.y + @as(f32, @floatFromInt(-dyi));
            const row: f32 = @floor((raw_bot - top_y) / lh_) + 1.0;
            const band_b = @min(r.y + r.h, top_y + row * lh_);
            a.painter.band_clip = .{ .x = r.x, .y = r.y, .w = r.w, .h = band_b - r.y };
        }
        drawPaneBody(a, true);
        // Partially-scrolled edge rows: their strips straddle the pane
        // edges, and shifted strip pixels vs a fresh draw differ by
        // sub-pixel AA at those boundaries. The top edge row only exists
        // when the target position cuts through a row (scroll_yoff < 0).
        if (a.workspace.editor.viewport.scroll_yoff < 0) {
            a.painter.band_clip = .{ .x = r.x, .y = r.y, .w = r.w, .h = lineHeight(a) };
            drawPaneBody(a, true);
        }
        // Bottom edge band: scrolling up repaints only the exposed band at
        // the TOP, so the pane's bottom partial row keeps stale shifted
        // pixels — and when the target is row-aligned (scroll_yoff == 0)
        // a clean repaint draws nothing there at all. Recompose the band in
        // both of those cases (scrolling down already repaints it as its
        // exposed band).
        if (a.workspace.editor.viewport.scroll_yoff < 0 or dyi < 0) {
            a.painter.band_clip = .{ .x = r.x, .y = r.y + r.h - lineHeight(a), .w = r.w, .h = lineHeight(a) };
            drawPaneBody(a, true);
        }
        // scrollbar column: the thumb moved with the scroll, so the column
        // beneath it must be recomposed over the full pane height
        const sbw = scrollbarWidth(a);
        a.painter.band_clip = .{ .x = r.x + r.w - sbw, .y = r.y, .w = sbw, .h = r.h };
        drawPaneBody(a, true);
        a.painter.band_clip = null;
        a.painter.last_painted_px = a.workspace.editor.viewport.scroll_px;
        return true;
    }

    a.renderer.beginBackFrame() catch return false;
    a.renderer.beginFrame();
    const saved_x0 = a.layout.draw_x0;
    const saved_y0 = a.layout.draw_y0;
    const saved_w = a.layout.draw_w;
    const saved_h = a.layout.draw_h;
    const saved_yoff = a.workspace.editor.viewport.scroll_yoff;
    defer {
        a.layout.draw_x0 = saved_x0;
        a.layout.draw_y0 = saved_y0;
        a.layout.draw_w = saved_w;
        a.layout.draw_h = saved_h;
        a.workspace.editor.viewport.scroll_yoff = saved_yoff;
    }
    a.layout.draw_x0 = r.x;
    a.layout.draw_y0 = r.y;
    a.layout.draw_w = r.w;
    a.layout.draw_h = r.h;
    a.workspace.editor.viewport.scroll_yoff = activePaneYOff(
        a,
    );
    drawPaneBody(a, true);
    a.painter.last_painted_px = a.workspace.editor.viewport.scroll_px;
    return true;
}

/// Fade frames must restore the same text, selection and current-line
/// background beneath the translucent scrollbar as a normal pane paint.
pub fn scrollbarOnlyPaint(a: *App) bool {
    return scrollStepPaint(
        a,
    );
}

pub fn paintBuildPanel(a: *App, wpx: i32, hpx: i32) void {
    const ph = buildPanelHeight(
        a,
    );
    const py = @as(f32, @floatFromInt(hpx)) - statusBarHeight(
        a,
    ) - ph;
    a.renderer.fillRect(0, py, @as(f32, @floatFromInt(wpx)), ph, a.renderer.overlay_bg_brush);
    a.renderer.fillRect(0, py, @as(f32, @floatFromInt(wpx)), 1.0 * a.renderer.dpi_scale, a.renderer.gutter_brush);

    const lh = lineHeight(
        a,
    );
    const pad = 4.0 * a.renderer.dpi_scale;

    var tbuf: [128]u8 = undefined;
    const title = if (a.build.running)
        std.fmt.bufPrint(&tbuf, "[{s}]  running…  (Ctrl+B hide)", .{a.build.name}) catch ""
    else
        std.fmt.bufPrint(&tbuf, "[{s}]  errors: {d}  (F4 next / Shift-F4 prev / Ctrl+B hide)", .{ a.build.name, a.build.error_count }) catch "";
    a.renderer.drawText(title, padLeft(
        a,
    ), py + pad, a.renderer.line_no_brush);

    const rows_f: i32 = @intFromFloat(@max(0.0, (ph - lh * 1.5) / lh));
    const rows: usize = @intCast(rows_f);
    if (rows == 0 or a.build.text.len == 0) return;

    // collect line starts (bounded), show the last few
    var line_starts_buf: [512]usize = undefined;
    var n: usize = 1;
    line_starts_buf[0] = 0;
    var i: usize = 0;
    while (i < a.build.text.len and n < line_starts_buf.len) : (i += 1) {
        if (a.build.text[i] == '\n') {
            line_starts_buf[n] = i + 1;
            n += 1;
        }
    }
    const first = if (n > rows) n - rows else 0;
    var r: usize = 0;
    while (first + r < n) : (r += 1) {
        const s = line_starts_buf[first + r];
        const e_raw = if (first + r + 1 < n) line_starts_buf[first + r + 1] - 1 else a.build.text.len;
        if (e_raw <= s) continue;
        const e = @min(e_raw, s + 300);
        const text = a.build.text[s..e];
        const is_err = std.mem.indexOf(u8, text, "error") != null;
        const y = py + lh * 1.5 + @as(f32, @floatFromInt(r)) * lh;
        a.renderer.drawText(text, padLeft(
            a,
        ), y, if (is_err) a.renderer.cursor_brush else a.renderer.line_no_brush);
    }
}

pub fn paintStatusBar(a: *App, wpx: i32, hpx: i32) void {
    const sb_h = statusBarHeight(
        a,
    );
    if (sb_h <= 0) return; // toggle_status_bar hides it entirely
    const sb_y = @as(f32, @floatFromInt(hpx)) - sb_h;
    a.renderer.fillRect(0, sb_y, @as(f32, @floatFromInt(wpx)), sb_h, a.renderer.overlay_bg_brush);
    a.renderer.fillRect(0, sb_y, @as(f32, @floatFromInt(wpx)), 1.0 * a.renderer.dpi_scale, a.renderer.gutter_brush);

    const lc = a.workspace.buffer.byteToLineCol(a.workspace.editor.cursor);
    var buf: [128]u8 = undefined;
    const left = if (a.workspace.editor.cursorCount() > 1)
        std.fmt.bufPrint(&buf, "Ln {d}, Col {d} (+{d} cursors)", .{ lc.line + 1, lc.col + 1, a.workspace.editor.cursorCount() - 1 }) catch ""
    else
        std.fmt.bufPrint(&buf, "Ln {d}, Col {d}", .{ lc.line + 1, lc.col + 1 }) catch "";
    a.renderer.drawText(left, padLeft(
        a,
    ), sb_y + sb_h * 0.12, a.renderer.line_no_brush);

    // right: file name + dirty + total lines (file_paths can be empty in
    // headless test setups; the app itself keeps it parallel to buffers)
    const path_opt: ?[]u8 = if (a.workspace.file_paths.items.len > a.workspace.active) a.workspace.file_paths.items[a.workspace.active] else null;
    const name = if (path_opt) |fp| std.fs.path.basename(fp) else "untitled";
    const right = std.fmt.bufPrint(buf[64..], "{s}{s}{s}{s}  {d} lines", .{
        name,
        if (a.workspace.editor.dirty) " *" else "",
        if (a.workspace.disk_modified) " [modified on disk]" else "",
        if (a.search.truncated) " [regex budget exceeded: results incomplete]" else "",
        a.workspace.buffer.lineCount(),
    }) catch "";
    const rw = a.renderer.measureText(right);
    a.renderer.drawText(right, @as(f32, @floatFromInt(wpx)) - rw - padLeft(
        a,
    ), sb_y + sb_h * 0.12, a.renderer.line_no_brush);
}

/// Draw the command palette (Alt+X) or go-to-line (Ctrl+G) overlay.
pub fn paintOverlay(a: *App, wpx: i32, hpx: i32) void {
    const lh = lineHeight(
        a,
    );
    const bar_h = lh + 4.0 * padTop(
        a,
    );
    const scale = a.renderer.dpi_scale;
    const base_y = @as(f32, @floatFromInt(hpx)) - statusBarHeight(
        a,
    ); // above status bar

    // Command list above the input bar.
    if (a.overlay.kind == .commands or a.overlay.kind == .files) {
        if (a.overlay.kind == .commands) {
            var list: [16]commands.Command = undefined;
            const n = filteredCommands(a, &list);
            const list_h = @as(f32, @floatFromInt(n)) * lh;
            const list_top = base_y - bar_h - list_h;
            var i: usize = 0;
            while (i < n) : (i += 1) {
                const y = list_top + @as(f32, @floatFromInt(i)) * lh;
                if (i == a.overlay.select) {
                    a.renderer.fillRect(0, y, @as(f32, @floatFromInt(wpx)), lh, a.renderer.selection_brush);
                }
                const label = list[i].name;
                a.renderer.drawText(label, padLeft(
                    a,
                ) * 2, y + padTop(
                    a,
                ), a.renderer.white_brush);
                const hk = list[i].hotkey;
                const hk_w = a.renderer.measureText(hk);
                a.renderer.drawText(hk, @as(f32, @floatFromInt(wpx)) - hk_w - padLeft(
                    a,
                ) * 2, y + padTop(
                    a,
                ), a.renderer.line_no_brush);
            }
        } else {
            var list: [128][]const u8 = undefined;
            const n = filteredFiles(a, &list);
            const list_h = @as(f32, @floatFromInt(n)) * lh;
            const list_top = base_y - bar_h - list_h;
            var i: usize = 0;
            while (i < n) : (i += 1) {
                const y = list_top + @as(f32, @floatFromInt(i)) * lh;
                if (i == a.overlay.select) {
                    a.renderer.fillRect(0, y, @as(f32, @floatFromInt(wpx)), lh, a.renderer.selection_brush);
                }
                const label = displayPath(a, list[i]);
                a.renderer.drawText(label, padLeft(
                    a,
                ) * 2, y + padTop(
                    a,
                ), a.renderer.white_brush);
            }
        }
    }

    // Input bar at the bottom (above status bar).
    const bar_y = base_y - bar_h;
    a.renderer.fillRect(0, bar_y, @as(f32, @floatFromInt(wpx)), bar_h, a.renderer.overlay_bg_brush);
    a.renderer.fillRect(0, bar_y, @as(f32, @floatFromInt(wpx)), 1.0 * scale, a.renderer.gutter_brush);

    const prompt: []const u8 = overlayPrompt(a.overlay.kind);
    const px = padLeft(
        a,
    ) * 2;
    // Replace overlay: two stacked bars (find + replace); Tab switches.
    if (a.overlay.kind == .replace) {
        const rep_y = base_y - bar_h * 2.0;
        a.renderer.fillRect(0, rep_y, @as(f32, @floatFromInt(wpx)), bar_h, a.renderer.overlay_bg_brush);
        a.renderer.fillRect(0, rep_y, @as(f32, @floatFromInt(wpx)), 1.0 * scale, a.renderer.gutter_brush);
        const rep_prompt: []const u8 = replace_prompt;
        a.renderer.drawText(rep_prompt, px, rep_y + 2.0 * padTop(
            a,
        ), a.renderer.line_no_brush);
        const rp_w = a.renderer.measureText(rep_prompt);
        if (a.overlay.replace_len > 0)
            a.renderer.drawText(a.overlay.replace_text[0..a.overlay.replace_len], px + rp_w, rep_y + 2.0 * padTop(
                a,
            ), a.renderer.white_brush);
        if (a.overlay.field == 1) {
            const rw = if (a.overlay.replace_len > 0) a.renderer.measureText(a.overlay.replace_text[0..a.overlay.replace_len]) else 0.0;
            a.renderer.fillRect(px + rp_w + rw, rep_y + 2.0 * padTop(
                a,
            ), cursorWidth(
                a,
            ), lh, a.renderer.cursor_brush);
        }
    }

    // Find row: prompt + text + caret through the shared input primitive.
    drawTextInput(&a.renderer, px, bar_y + 2.0 * padTop(
        a,
    ), prompt, a.renderer.line_no_brush, a.overlay.text[0..a.overlay.len], a.renderer.white_brush, cursorWidth(
        a,
    ), a.renderer.cursor_brush);
}

// ---- self-drawn confirm dialog (focus draw.jai draw_generic_confirm_dialog) ----

pub const ConfirmRect = struct { x: f32, y: f32, w: f32, h: f32 };

/// The on-screen geometry of the ACTIVE confirm dialog. Paint and the mouse
/// hit-test share one computation (the scrollbar's sbThumbGeom pattern), so a
/// click always lands on the button the user sees. null when no dialog is up
/// or the metrics are not ready (headless tests before first paint).
pub const ConfirmLayout = struct {
    box: ConfirmRect,
    header_h: f32,
    entry_y: f32,
    entry_h: f32,
    buttons: [8]ConfirmRect,
    results: [8]dialog_mod.Result,
    focused: usize = std.math.maxInt(usize),
    count: usize,
};

pub fn confirmDialogLayout(a: *App) ?ConfirmLayout {
    const buttons = dialog_mod.activeButtons(a) orelse return null;
    if (buttons.len == 0 or buttons.len > 8) return null;
    if (a.window.client_w <= 0 or a.window.client_h <= 0) return null;
    const scale: f32 = @max(1.0, a.renderer.dpi_scale);
    const lh: f32 = @max(1.0, a.renderer.line_height);
    const margin: f32 = @floor(12.0 * scale);
    const padding: f32 = @floor(4.0 * scale);
    const wpx: f32 = @floatFromInt(a.window.client_w);
    const hpx: f32 = @floatFromInt(a.window.client_h);
    const button_h = lh + 2.0 * padding;
    const header_h = lh + 2.0 * margin;
    const entry_h = lh + 2.0 * padding;
    var box_w = @min(@max(wpx * 0.3, 600.0 * scale), 1500.0 * scale);
    box_w = @min(box_w, wpx - 2.0 * margin);
    var box_h = header_h + margin + entry_h + margin + button_h + margin;
    box_h = @min(box_h, hpx * 0.9);
    // Centered in the EDITOR area (client minus the status bar) - user
    // request 2026-09-22; focus anchors the box near the bottom, but the
    // port centers it where it cannot be mistaken for a status message.
    const editor_h = hpx - statusBarHeight(a);
    var lay: ConfirmLayout = .{
        .box = .{
            .x = @floor((wpx - box_w) / 2.0),
            .y = @floor((editor_h - box_h) / 2.0),
            .w = box_w,
            .h = box_h,
        },
        .header_h = header_h,
        .entry_y = 0,
        .entry_h = entry_h,
        .buttons = undefined,
        .results = undefined,
        .count = buttons.len,
    };
    lay.entry_y = lay.box.y + header_h + margin;
    // Buttons fill the row right-to-left, buttons[0] (focus's "Save") ending
    // at the right edge, siblings to its left (focus draw_button align=.right).
    var right = lay.box.x + lay.box.w - margin;
    const row_y = lay.box.y + lay.box.h - margin - button_h;
    for (buttons, 0..) |b, i| {
        const bw = a.renderer.measureText(b.label) + 2.0 * margin;
        lay.buttons[i] = .{ .x = right - bw, .y = row_y, .w = bw, .h = button_h };
        lay.results[i] = b.result;
        right -= bw + margin / 2.0;
    }
    lay.focused = switch (dialog_mod.activeDialog(a)) {
        .quit => a.quit_confirm.focused_button_index,
        .close => a.confirm.focused_button_index,
        .none => std.math.maxInt(usize),
    };
    return lay;
}

/// focus draw_generic_confirm_dialog: rounded box, header strip + divider,
/// one message line, and a right-aligned button row; the focused button
/// carries the outline ring (focus's draw_button outline).
fn drawConfirmDialog(a: *App) void {
    const lay = confirmDialogLayout(a) orelse return;
    const r = &a.renderer;
    const scale: f32 = @max(1.0, r.dpi_scale);
    const margin: f32 = @floor(12.0 * scale);
    const radius = @floor(r.measureText("0") / 2.0); // focus: rounding_radius = char_size / 2
    const header: []const u8 = switch (dialog_mod.activeDialog(a)) {
        .quit => dialog_mod.QuitDialog.question(),
        .close => dialog_mod.CloseDialog.question(),
        .none => return,
    };
    const message: []const u8 = switch (dialog_mod.activeDialog(a)) {
        .quit => dialog_mod.QuitDialog.message(),
        .close => dialog_mod.CloseDialog.message(),
        .none => return,
    };

    // Soft drop shadow (focus draw_rounded_rect_with_shadow: an expanded
    // rounded rect in shadow_dark; no blur primitive in GDI+/D2D, so 8
    // stacked low-alpha layers approximate the softness - densest at the
    // box edge, fading outward).
    const shadow_size = r.measureText("0") * 2.0; // focus: char_x_advance * 2
    const layers: usize = 8;
    const step = shadow_size / @as(f32, @floatFromInt(layers));
    var li: usize = 1;
    while (li <= layers) : (li += 1) {
        const e = @as(f32, @floatFromInt(li)) * step;
        r.fillRoundRect(lay.box.x - e, lay.box.y - e, lay.box.w + 2.0 * e, lay.box.h + 2.0 * e, radius + e, r.dialog_shadow_brush);
    }
    r.fillRoundRect(lay.box.x, lay.box.y, lay.box.w, lay.box.h, radius, r.dialog_bg_brush);
    // Header strip: ROUND top corners, square bottom (focus
    // draw_rounded_rect_with_corners tl/tr=.in, bl/br=.none). A plain
    // fillRect squared off the box's rounded top corners.
    r.fillRoundRect(lay.box.x, lay.box.y, lay.box.w, lay.header_h, radius, r.dialog_header_brush);
    r.fillRect(lay.box.x, lay.box.y + lay.header_h - radius, lay.box.w, radius, r.dialog_header_brush);
    // drawText's y contract is the LINE-CELL top (the renderer centers the
    // glyph line box inside the cell itself), so centering the CELL — not the
    // raw font height — is what centers the visible text. Centering font_px
    // here double-offset and sank the text toward the button's bottom edge
    // (user report: 弹框按钮文字沉在按钮底部).
    r.drawText(header, lay.box.x + 2.0 * margin, lay.box.y + (lay.header_h - r.line_height) / 2.0, r.ui_default_brush);
    r.fillRect(lay.box.x, lay.box.y + lay.header_h - scale, lay.box.w, scale, r.back_brush);
    r.drawText(message, lay.box.x + margin, lay.entry_y + (lay.entry_h - r.line_height) / 2.0, r.ui_default_brush);

    const buttons = dialog_mod.activeButtons(a) orelse return;
    for (buttons[0..lay.count], 0..) |b, i| {
        const rect = lay.buttons[i];
        // focus draw_button: the fill is SEMI-TRANSPARENT over the dialog box
        // (vec4 alpha 0.6, hover 0.7) and the label is always UI_DEFAULT —
        // that blend is what keeps the label readable under ANY theme (the
        // button color always mixes with the box color behind it). Opaque
        // fills broke exactly that: a light neutral + light ui_default theme
        // rendered an invisible Cancel (user report).
        const tone_argb = switch (b.tone) {
            .warning => a.theme.ui_warning,
            .destructive => a.theme.ui_error,
            .neutral => a.theme.ui_neutral,
        };
        const fill_alpha: u32 = if (i == a.confirm_hover) 0xB3 else 0x99; // 0.7 hover / 0.6 rest
        const text_brush = r.ui_default_brush; // focus passes UI_DEFAULT for every button
        if (i == lay.focused) {
            // focus: outline rect (expand 4) + inner background, then the fill
            r.fillRoundRect(rect.x - 4.0 * scale, rect.y - 4.0 * scale, rect.w + 8.0 * scale, rect.h + 8.0 * scale, radius + 4.0 * scale, r.ui_default_brush);
            r.fillRoundRect(rect.x - 2.0 * scale, rect.y - 2.0 * scale, rect.w + 4.0 * scale, rect.h + 4.0 * scale, radius, r.dialog_bg_brush);
        }
        r.fillRoundRectArgb(rect.x, rect.y, rect.w, rect.h, radius, (fill_alpha << 24) | (tone_argb & 0x00FFFFFF));
        r.drawText(b.label, rect.x + margin, rect.y + (rect.h - r.line_height) / 2.0, text_brush);
    }
}
