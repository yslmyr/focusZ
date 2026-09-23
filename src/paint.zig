// paint pipeline: back buffer, panes, strips, status/overlay rendering
// (focus draw.jai); state lives in App (app.zig).
const std = @import("std");

const render = @import("render.zig");
const Editor = @import("editor.zig").Editor;
const commands = @import("commands.zig");
const build = @import("build_system.zig");
const regex = @import("regex.zig");
const theme = @import("theme.zig");
const app_mod = @import("app.zig");
const highlight = @import("highlight.zig");

const App = app_mod.App;
const w = @import("c.zig").w;
const platform = @import("platform/mod.zig");

// A6 split: pane text / caret+IME / chrome painting live in paint/*.zig;
// re-exported below for the established call sites.
const caret = @import("paint/caret.zig");
const pane = @import("paint/pane.zig");
const chrome = @import("paint/chrome.zig");
// Pure confirm-dialog state (A5): paint reads the dialog TYPES without
// importing the App-coupled orchestration in widgets/dialog.zig.
const confirm_mod = @import("widgets/confirm.zig");

const viewport = @import("viewport.zig");
const PaneRect = viewport.PaneRect;

const activePaneYOff = @import("viewport.zig").activePaneYOff;
const buildPanelHeight = @import("viewport.zig").buildPanelHeight;
const cursorWidth = @import("viewport.zig").cursorWidth;
const displayPath = app_mod.displayPath;
const filteredCommands = @import("overlay.zig").filteredCommands;
const widgets_build_panel = @import("widgets/build_panel.zig");
const filteredFiles = @import("overlay.zig").filteredFiles;
const overlay_mod = @import("overlay.zig");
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

// ---- shared widget primitives (P4 finishing) ----
// focus draw.jai vocabulary (draw_rect / draw_rounded_rect / draw_button /
// draw_text_input / draw_scrollbar): thin forwards onto the backend-agnostic
// Renderer entry points, so widget code names the shape instead of the backend
// call. Every primitive is exactly the fillRect / fillRoundRectArgb / drawText
// sequence it replaces, so switching a call site over is pixel-identical by
// construction (verified by the pixel suite + A6 controlled comparison).

// Draw primitives live in paint/primitives.zig (widgets import them
// without the painter; architecture review 2026-09-26, A5). Re-exported
// here for the established call sites.
pub const drawText = @import("paint/primitives.zig").drawText;
pub const drawRect = @import("paint/primitives.zig").drawRect;
pub const drawRoundedRect = @import("paint/primitives.zig").drawRoundedRect;
pub const drawBorder = @import("paint/primitives.zig").drawBorder;
pub const drawButton = @import("paint/primitives.zig").drawButton;
pub const drawTextInput = @import("paint/primitives.zig").drawTextInput;
pub const drawScrollbar = @import("paint/primitives.zig").drawScrollbar;
pub const mulAlpha = @import("paint/primitives.zig").mulAlpha;


// ---- strip cache keys (architecture review 2026-09-26, B2) ----
// ONE key constructor for content strips. The three users used to hash the
// painter salt with three different formulas (gutter numbers / wrap
// segments / whole lines); the whole-line key carried neither width nor
// segment, and the language only entered as the pointer's low 16 bits (an
// ASLR collision window between two languages sharing those bits).
const strip_lang_mix: u64 = 0xD6E8FEB86659FD93;
const strip_seg_mix: u64 = 0x9E3779B97F4A7C15;
const strip_width_mix: u64 = 0xC2B2AE3D27D4EB4F;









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

// Invalidation bookkeeping lives ON the App state root now (architecture
// review 2026-09-26, A5 paint/overlay 单向化): the widgets (overlay/dialog)
// request repaints without importing the painter. Re-exported here for the
// established call sites.
pub const invalidate = app_mod.invalidate;
pub const invalidateNow = app_mod.invalidateNow;
pub const invalidateScroll = app_mod.invalidateScroll;
pub const invalidateScrollbar = app_mod.invalidateScrollbar;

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


// --- A6 re-exports (bodies in paint/{pane,caret,chrome}.zig) ---
pub const stripHash = pane.stripHash;
pub const drawTokens = pane.drawTokens;
pub const drawPaneBody = pane.drawPaneBody;
pub const drawWrappedLines = pane.drawWrappedLines;
pub const drawPaneScrollbar = pane.drawPaneScrollbar;
pub const wrapRowOfCursor = caret.wrapRowOfCursor;
pub const caretRowOffset = caret.caretRowOffset;
pub const caretPrefixWidth = caret.caretPrefixWidth;
pub const caretOrigin = caret.caretOrigin;
pub const overlayPrompt = caret.overlayPrompt;
pub const overlayInputCaretPos = caret.overlayInputCaretPos;
pub const caretClientPos = caret.caretClientPos;
pub const syncImePos = caret.syncImePos;
pub const syncImeFont = caret.syncImeFont;
pub const CaretPos = caret.CaretPos;
pub const paintBuildPanel = chrome.paintBuildPanel;
pub const paintStatusBar = chrome.paintStatusBar;
pub const paintOverlay = chrome.paintOverlay;
pub const ConfirmLayout = chrome.ConfirmLayout;
pub const confirmDialogLayout = chrome.confirmDialogLayout;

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
                const pe = @min(a.layout.panes.items[i].editor_idx, a.workspace.slots.items.len -| 1);
                a.workspace.buffer = a.workspace.slots.items[pe].buffer;
                a.workspace.editor = a.workspace.slots.items[pe].editor;
                // Scroll state rides on the swapped-in editor (focus:
                // viewport belongs to the editor) — nothing to save/restore.
            } else {
                a.layout.draw_y0 = r.y; // single pane: keep globals as-is
            }
            // Only the active pane carries the wheel tween's sub-row offset.
            a.workspace.editor.viewport.scroll_yoff = if (i == a.layout.active_pane) anim_yoff else 0.0;
            pane.drawPaneBody(a, i == a.layout.active_pane);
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
        if (a.build.visible) chrome.paintBuildPanel(a, wpx, hpx);
        chrome.paintStatusBar(a, wpx, hpx);
    }

    // Command palette / go-to-line overlay on top.
    if (a.overlay.kind != .none) {
        chrome.paintOverlay(a, wpx, hpx);
    }
    // The self-drawn confirm dialog (quit / close) sits above everything.
    if (app_mod.activeDialog(a) != .none) {
        chrome.drawConfirmDialog(a);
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
/// Visual row offset of the cursor (col) when wrap is on: segments of
/// lines [scroll_line, lc.line) plus the segment containing the column.
pub const wrapSegments = viewport.wrapSegments;


// ---- caret geometry: the ONE place the caret's client position is computed --
// The pane body paints the caret block with these coordinates, and the IME
// anchor (caretClientPos -> platform.setImeCompositionPos) is the same point
// floored to integers, so the composition window and the candidate list cannot
// drift away from the caret by construction.




/// Integer client pixel position (what IMM takes; see caretOrigin).


/// Prompt of the REPLACE row (the second, stacked bar of the replace overlay).
pub const replace_prompt = pane.replace_prompt;








const gutter_strip_salt: u64 = 0xAB1749C6D3F7A115;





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
        pane.drawPaneBody(a, true);
        // Partially-scrolled edge rows: their strips straddle the pane
        // edges, and shifted strip pixels vs a fresh draw differ by
        // sub-pixel AA at those boundaries. The top edge row only exists
        // when the target position cuts through a row (scroll_yoff < 0).
        if (a.workspace.editor.viewport.scroll_yoff < 0) {
            a.painter.band_clip = .{ .x = r.x, .y = r.y, .w = r.w, .h = lineHeight(a) };
            pane.drawPaneBody(a, true);
        }
        // Bottom edge band: scrolling up repaints only the exposed band at
        // the TOP, so the pane's bottom partial row keeps stale shifted
        // pixels — and when the target is row-aligned (scroll_yoff == 0)
        // a clean repaint draws nothing there at all. Recompose the band in
        // both of those cases (scrolling down already repaints it as its
        // exposed band).
        if (a.workspace.editor.viewport.scroll_yoff < 0 or dyi < 0) {
            a.painter.band_clip = .{ .x = r.x, .y = r.y + r.h - lineHeight(a), .w = r.w, .h = lineHeight(a) };
            pane.drawPaneBody(a, true);
        }
        // scrollbar column: the thumb moved with the scroll, so the column
        // beneath it must be recomposed over the full pane height
        const sbw = scrollbarWidth(a);
        a.painter.band_clip = .{ .x = r.x + r.w - sbw, .y = r.y, .w = sbw, .h = r.h };
        pane.drawPaneBody(a, true);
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
    pane.drawPaneBody(a, true);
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




// ---- self-drawn confirm dialog (focus draw.jai draw_generic_confirm_dialog) ----

pub const ConfirmRect = struct { x: f32, y: f32, w: f32, h: f32 };



