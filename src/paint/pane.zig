//! Pane text painting (A6 split of paint.zig): strip cache keys, the
//! shared row decorations, wrap/unwrap body loops, gutter numbers and the
//! per-pane scrollbar. Plain fns on App, re-exported by paint.zig.

const std = @import("std");
const num = @import("../num.zig");
const SmallBuf = @import("../small_buf.zig").SmallBuf;
const CursorPos = @import("../editor.zig").CursorPos;
const app_mod = @import("../app.zig");
const App = app_mod.App;
const Editor = @import("../editor.zig").Editor;
const viewport = @import("../viewport.zig");
const render = @import("../render.zig");
const highlight = @import("../highlight.zig");
const caret = @import("caret.zig");
const prim = @import("primitives.zig");
const statusBarHeight = viewport.statusBarHeight;
const gutterWidth = viewport.gutterWidth;
const lineHeight = viewport.lineHeight;
const padLeft = viewport.padLeft;
const padTop = viewport.padTop;
const textOriginX = viewport.textOriginX;
const caretClientPos = @import("caret.zig").caretClientPos;
const measurePrefix = viewport.measurePrefix;
const displayPath = app_mod.displayPath;
const paneCount = viewport.paneCount;
const sbThumbGeom = viewport.sbThumbGeom;

const cursorWidth = viewport.cursorWidth;
const sbOpacity = viewport.sbOpacity;
const platform = @import("../platform/mod.zig");
const i18n = @import("../i18n.zig");
const gutter_strip_salt: u64 = 0xAB1749C6D3F7A115;
const strip_lang_mix: u64 = 0xD6E8FEB86659FD93;
const strip_seg_mix: u64 = 0x9E3779B97F4A7C15;
const strip_width_mix: u64 = 0xC2B2AE3D27D4EB4F;
pub fn replace_prompt() []const u8 {
    return i18n.t(.p_replace);
}

/// FNV-1a 64 over bytes — strip cache key base. One implementation lives in
/// render/hash.zig now (the measure cache used to carry a second copy over
/// u16 units; architecture review 2026-09-26, B2).
pub fn stripHash(s: []const u8) u64 {
    return @import("../render/hash.zig").fnv1a(u8, s);
}

/// Content-strip key: content hash ^ segment ^ wrap width ^ language ^
/// painter salt. `seg` is 0 for the whole-line (non-wrap) layout and
/// `wrap_w` is the pane's text width there — both layouts share the SAME
/// formula, so a strip cached under one dialect can never be found under
/// another.
fn stripKey(a: *App, content: []const u8, seg: usize, wrap_w: f32) u64 {
    const lang_bits: u64 = @intFromPtr(a.workspace.buffer.lang); // full pointer width (B2)
    const clamped_w: u64 = if (wrap_w > 0.0 and std.math.isFinite(wrap_w))
        num.clampInt(u64, @min(wrap_w, 1e9))
    else
        0;
    return stripHash(content) ^ (@as(u64, seg) *% strip_seg_mix) ^
        (clamped_w *% strip_width_mix) ^ (lang_bits *% strip_lang_mix) ^ a.painter.strip_salt;
}

/// Get-or-render one cached strip (architecture review 2026-09-26, B2): the
/// gutter numbers, wrap segments and whole lines each ran this same
/// find/begin-store-draw three-step with their own render call. `render`
/// draws the strip content at (0,0) inside the active beginStrip target;
/// the strip is blitted at (x, y). Returns false when no strip slot was
/// free — the caller falls back to drawing directly into the pane.
fn getOrRenderStrip(
    a: *App,
    key: u64,
    sw: i32,
    sh: i32,
    x: f32,
    y: f32,
    comptime Ctx: type,
    ctx: Ctx,
    comptime render_into: fn (a: *App, ctx: Ctx) void,
) bool {
    if (a.renderer.findStrip(key, sw, sh)) |bmp| {
        a.renderer.drawStrip(bmp, x, y, sw, sh);
    } else if (a.renderer.beginStrip(sw, sh)) {
        render_into(a, ctx);
        a.renderer.storeStrip(key, sw, sh);
        if (a.renderer.findStrip(key, sw, sh)) |bmp| a.renderer.drawStrip(bmp, x, y, sw, sh);
    } else {
        return false;
    }
    return true;
}

const GutterNumCtx = struct { text: []const u8 };

fn renderGutterNumIntoStrip(a: *App, ctx: GutterNumCtx) void {
    const num_w = a.renderer.measureText(ctx.text);
    _ = a.renderer.drawText(ctx.text, gutterWidth(a) - padLeft(a) - num_w - 6.0, 0, a.renderer.line_no_brush);
}

/// LSP diagnostic mark on the gutter's left edge (severity color bar) —
/// drawn OUTSIDE the cached number strip (content-keyed; diagnostics
/// change without the number changing). Called by both row loops.
/// The file THIS pane is showing (review 2026-11-04 P1): paint loops set
/// a.workspace.buffer per pane without touching workspace.active — reading
/// `active` here painted the ACTIVE file's diagnostic marks onto EVERY
/// split pane. Shared buffers (split slots) resolve to the same file.
fn panePathFor(a: *App) ?[]const u8 {
    const buf = a.workspace.buffer;
    for (a.workspace.slots.items) |*slot| {
        if (slot.buffer == buf) return slot.path;
    }
    return null;
}

fn drawLspGutterMark(a: *App, line: usize, y: f32, lh: f32) void {
    const path = panePathFor(a) orelse return;
    const diag = @import("../lsp/manager.zig").diagsFor(a, path) orelse return;
    var worst: u8 = 5;
    var msg_start: u32 = 0;
    var msg_end: u32 = 0;
    for (diag.diags[0..diag.count]) |d| {
        if (d.line == line and d.severity < worst) {
            worst = d.severity;
            msg_start = d.col_utf16;
            msg_end = d.end_col_utf16;
        }
    }
    if (worst > 4) return;
    const brush = if (worst == 1) a.renderer.cursor_brush else a.renderer.ui_warning_brush;
    a.renderer.fillRect(a.layout.draw_x0 + 1.0, y + 2.0, 3.0, lh - 4.0, brush);
    // SQUIGGLE SUBSTITUTE: a 2px underline across the diagnostic range
    // (a true wavy line needs per-pixel work; a solid bar reads fine and
    // survives the strip cache — drawn outside it like the gutter mark).
    // Unwrapped mode only: wrapped rows would need per-segment range
    // clipping (the gutter bar covers those).
    if (a.layout.line_wrap) return;
    const buf = a.workspace.buffer;
    const line_start = buf.lineColToByte(line, 0);
    const line_len = buf.lineLenNoNewline(line);
    if (line_len == 0) return;
    var lb: SmallBuf(u8, 8192) = .{};
    defer lb.deinit();
    const content = buf.lineContentInto(line, &lb);
    const protocol = @import("../lsp/protocol.zig");
    const s_off = protocol.utf16UnitsToByte(content, msg_start);
    const e_off = protocol.utf16UnitsToByte(content, @max(msg_end, msg_start + 1));
    const proto_x = @import("../viewport.zig").measurePrefixBytes(a, line_start, s_off);
    const proto_x1 = @import("../viewport.zig").measurePrefixBytes(a, line_start, e_off);
    const x0 = textOriginX(a) + proto_x;
    const x1 = @max(textOriginX(a) + proto_x1, x0 + 6.0);
    a.renderer.fillRect(x0, y + lh - 2.0, x1 - x0, 2.0, brush);
}

const SegTokensCtx = struct { content: []const u8, s: usize, e: usize };

fn renderSegTokensIntoStrip(a: *App, ctx: SegTokensCtx) void {
    drawTokens(a, ctx.content, ctx.s, ctx.e, 0.0, 0.0, false);
}

const LineTokensCtx = struct { content: []const u8 };

fn renderLineTokensIntoStrip(a: *App, ctx: LineTokensCtx) void {
    drawTokens(a, ctx.content, 0, ctx.content.len, 0.0, 0.0, true);
}

/// Wrapped-mode line rendering: walks logical lines, splits into segments,
/// draws each on its own visual row (number/current-line/selection/find/
/// tokens clipped per segment).
/// Tokens of content[s..e] drawn at (tx0, y) — ONE implementation for both
/// layouts (architecture review 2026-09-26, B1). merge=true (unwrapped
/// rows) folds adjacent same-brush tokens into a single draw (each draw
/// pays full layout cost, and most bytes of a code line are one color);
/// merge=false (wrapped segments) clips each token to the window. Both
/// accumulate the width drawText reports instead of re-measuring prefixes
/// from the window start (TTextEditor note: position follows what was
/// actually drawn — O(tokens) measurements, and placement stays exact
/// where the glyphs landed).
pub fn drawTokens(a: *App, content: []const u8, s: usize, e: usize, tx0: f32, y: f32, comptime merge: bool) void {
    var toks: [64]highlight.Token = undefined;
    const nt = highlight.tokenizeLineLang(content, a.workspace.buffer.lang, &toks);
    if (nt == 0) {
        _ = a.renderer.drawText(content[s..e], tx0, y, a.renderer.white_brush);
        return;
    }
    var tx = tx0;
    if (merge) {
        var i: usize = 0;
        while (i < nt) {
            const brush = a.renderer.tokenBrush(toks[i].kind);
            var j = i;
            while (j + 1 < nt and a.renderer.tokenBrush(toks[j + 1].kind) == brush) : (j += 1) {}
            const seg = content[toks[i].start .. toks[j].start + toks[j].len];
            tx += a.renderer.drawText(seg, tx, y, brush);
            i = j + 1;
        }
    } else {
        var t: usize = 0;
        while (t < nt) : (t += 1) {
            const tok = toks[t];
            if (tok.start >= e) break;
            if (tok.start + tok.len <= s) continue;
            const vis_s = @max(tok.start, s);
            const vis_e = @min(tok.start + tok.len, e);
            const brush = a.renderer.tokenBrush(tok.kind);
            tx += a.renderer.drawText(content[vis_s..vis_e], tx, y, brush);
        }
    }
}

/// Row decorations shared by both layouts (architecture review 2026-09-26,
/// B1): current-line highlight, selection rectangles and find matches, all
/// measured against one row's visible byte window [s, e) WITHIN the line —
/// the wrapped pipeline passes the segment's window, the unwrapped pipeline
/// the whole line (s=0, e=content.len). Cursor anchors are absolute buffer
/// bytes, offset by `line_start` here. The two copies had already drifted
/// once (the wrapped selection byte base, 2026-09-23 P1).
/// Binary-search `all_cursors` (sorted, non-overlapping) for cursors touching
/// `[range_start, range_end]`. Keeps per-row & caret paint `O(log N + K_vis)`.
fn visibleCursorSlice(all_cursors: []const CursorPos, range_start: usize, range_end: usize) []const CursorPos {
    if (all_cursors.len == 0 or range_end < range_start) return &.{};
    var l: usize = 0;
    var r: usize = all_cursors.len;
    while (l < r) {
        const m = l + (r - l) / 2;
        if (all_cursors[m].end() < range_start) {
            l = m + 1;
        } else {
            r = m;
        }
    }
    const lo = l;
    r = all_cursors.len;
    while (l < r) {
        const m = l + (r - l) / 2;
        if (all_cursors[m].start() <= range_end) {
            l = m + 1;
        } else {
            r = m;
        }
    }
    return all_cursors[lo..l];
}

fn drawRowDecorations(
    a: *App,
    content: []const u8,
    s: usize,
    e: usize,
    line: usize,
    line_start: usize,
    cursor_lc: anytype,
    all_cursors: []const CursorPos,
    y: f32,
    lh: f32,
) void {
    const row_cursors = visibleCursorSlice(all_cursors, line_start + s, line_start + e);
    const line_cursors = if (s == 0 and e == content.len)
        row_cursors
    else
        visibleCursorSlice(all_cursors, line_start, line_start + content.len);

    // current line highlight (every segment row in wrap mode; highlight active cursor lines)
    var line_active = (line == cursor_lc.line);
    if (!line_active) {
        const line_end = line_start + content.len;
        for (line_cursors) |cp| {
            if (cp.cursor >= line_start and cp.cursor <= line_end) {
                line_active = true;
                break;
            }
        }
    }
    if (line_active) {
        a.renderer.fillRect(a.layout.draw_x0 + gutterWidth(
            a,
        ), y, a.layout.draw_w - gutterWidth(
            a,
        ), lh, a.renderer.current_line_brush);
    }

    // selections, clipped to the window (measurements start at the window's
    // first byte, so every row's prefix is its own)
    for (row_cursors) |cp| {
        if (cp.anchor == cp.cursor) continue;
        const cs = @min(cp.anchor, cp.cursor);
        const ce = @max(cp.anchor, cp.cursor);
        if (s == 0 and content.len == 0 and cs <= line_start and ce > line_start) {
            const sliver_w = @max(4.0 * a.renderer.dpi_scale, a.viewport.char_advance * 0.5);
            a.renderer.fillRect(textOriginX(
                a,
            ), y, sliver_w, lh, a.renderer.selection_brush);
            continue;
        }
        const rs = @max(cs, line_start + s);
        const re = @min(ce, line_start + e);
        if (re <= rs) continue;
        const col0 = rs - (line_start + s);
        const col1 = re - (line_start + s);
        const x0 = textOriginX(
            a,
        ) + measurePrefix(a, content[s .. s + col0], col0);
        const x1 = textOriginX(
            a,
        ) + measurePrefix(a, content[s .. s + col1], col1);
        a.renderer.fillRect(x0, y, x1 - x0, lh, a.renderer.selection_brush);
    }

    // find highlights within the window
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
}

/// Indent guides (focus draw.jai): level = (visual_indent-1)/tab_size,
/// blank lines inherit the previous line's level; a 1px guide per level.
/// Shared by both layouts (B1) — it used to exist only in the unwrapped
/// loop; the wrapped pipeline now draws it on the line's FIRST segment row.
fn drawIndentGuides(a: *App, content: []const u8, y: f32, lh: f32) void {
    if (!a.window.show_indent_guides) return;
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
            a.renderer.fillRect(gx, y, 1.0, lh, a.renderer.indent_guide_brush);
        }
    }
}

/// Match drawStrip's destination pixel snapping when falling back to direct
/// text draws (cold strip cache / strip budget exhausted), so rows never shift
/// vertically by up to 0.5px when transitioning from direct draw to cached strip.
fn snapStripCoord(a: *App, v: f32) f32 {
    return if (a.renderer.backend == .d2d) @round(v) else @floor(v);
}

/// The line-number strip for one row, right-aligned inside a gutter-wide
/// strip and cached by content. The shared form of the wrapped and
/// unwrapped row loops (was duplicated verbatim in both; architecture
/// review 2026-09-23).
fn drawGutterNumber(a: *App, line: usize, y: f32, lh: f32) void {
    var num_buf: [16]u8 = undefined;
    const text = std.fmt.bufPrint(&num_buf, "{d}", .{line + 1}) catch return;
    const gw: i32 = num.clampIntMin(i32, gutterWidth(a), 1);
    const sh: i32 = num.clampIntMin(i32, lh, 1);
    const key = stripHash(text) ^ gutter_strip_salt ^ a.painter.strip_salt;
    if (!getOrRenderStrip(a, key, gw, sh, a.layout.draw_x0, y, GutterNumCtx, .{ .text = text }, renderGutterNumIntoStrip)) {
        const num_w = a.renderer.measureText(text);
        _ = a.renderer.drawText(
            text,
            snapStripCoord(a, a.layout.draw_x0) + gutterWidth(a) - padLeft(a) - num_w - 6.0,
            snapStripCoord(a, y),
            a.renderer.line_no_brush,
        );
    }
}

pub fn drawWrappedLines(a: *App, rows: usize, cursor_lc: anytype, all_cursors: []const CursorPos) void {
    const lh = lineHeight(
        a,
    );
    const text_w = viewport.wrapTextWidth(a);
    const y0 = a.layout.draw_y0 + padTop(
        a,
    );
    var seg_buf: SmallBuf(usize, 256) = .{};
    defer seg_buf.deinit();
    var line_buf: SmallBuf(u8, 8192) = .{};
    defer line_buf.deinit();

    var row: usize = 0;
    // The scroll position IS an absolute visual row: start at its (line,
    // segment) — the rows before it belong to earlier lines/segments.
    const first = viewport.rowToLineSeg(a, a.workspace.editor.viewport.scroll_line);
    var line = first.line;
    var seg_start_index: usize = first.seg;
    outer: while (line < a.workspace.buffer.lineCount()) : (line += 1) {
        const start = a.workspace.buffer.lineColToByte(line, 0);
        const content = a.workspace.buffer.lineContentInto(line, &line_buf);
        const seg_starts = viewport.wrapSegmentsInto(a, content, text_w, &seg_buf);
        const nsegs = seg_starts.len;

        var seg: usize = seg_start_index;
        seg_start_index = 0; // only the FIRST line starts mid-line
        while (seg < nsegs) : (seg += 1) {
            if (row >= rows) break :outer;
            const y = y0 + @as(f32, @floatFromInt(row)) * lh + a.workspace.editor.viewport.scroll_yoff;
            const s = seg_starts[seg];
            const e = if (seg + 1 < nsegs) seg_starts[seg + 1] else content.len;

            // shared row decorations (B1): current line / selections / find
            // highlights, clipped to this segment's byte window within the
            // line. s/e are offsets WITHIN the line, so the segment's byte
            // span is [start+s, start+e) — the old clip to [start,
            // start+(e-s)) measured every segment after the first from the
            // line start and dropped its selections (architecture review
            // 2026-09-23, P1 折行选区裁剪; now one implementation for both
            // layouts, 2026-09-26 B1).
            // indent guides on the line's first segment row (B1: shared with
            // the unwrapped loop; the ladder belongs to the line's head).
            // Guides go UNDER the tint layer, matching the unwrapped
            // pipeline's focus layering — the B1 merge left the two
            // pipelines in opposite orders (rectification re-review).
            if (seg == 0) drawIndentGuides(a, content, y, lh);

            drawRowDecorations(a, content, s, e, line, start, cursor_lc, all_cursors, y, lh);

            // line number on the first segment only (cached strip)
            if (a.window.show_line_numbers) drawGutterNumber(a, line, y, lh);
            if (seg == 0) drawLspGutterMark(a, line, y, lh);

            // tokens clipped to the segment (cached strip keyed by content +
            // segment index + wrap width, so resizing re-wraps to new keys)
            {
                const seg_span = a.layout.draw_w - gutterWidth(
                    a,
                );
                const sw: i32 = num.clampIntMin(i32, seg_span, 1); // wrap never scrolls horizontally
                const sh: i32 = num.clampIntMin(i32, lh, 1);
                const key = stripKey(a, content, seg, text_w);
                if (!getOrRenderStrip(a, key, sw, sh, textOriginX(
                    a,
                ), y, SegTokensCtx, .{ .content = content, .s = s, .e = e }, renderSegTokensIntoStrip)) {
                    drawTokens(a, content, s, e, snapStripCoord(a, textOriginX(a)), snapStripCoord(a, y), false);
                }
            }

            row += 1;
        }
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
    const rows: usize = num.clampIntMin(usize, a.layout.draw_h / lh, 1);
    // Cover every row that intersects the pane height (including any partial
    // bottom row when scroll_yoff == 0 or mid-scroll) so lines slide smoothly
    // in from the bottom edge instead of popping in/out when yoff crosses 0.
    const span = a.layout.draw_h - padTop(a) - a.workspace.editor.viewport.scroll_yoff;
    const draw_rows: usize = if (span > 0.0)
        @max(rows, num.clampIntMin(usize, @ceil(span / lh), 1))
    else
        rows;
    const extra: usize = draw_rows -| rows;
    const all_cursors = a.workspace.editor.allCursors();
    const cursor_lc = a.workspace.buffer.byteToLineCol(a.workspace.editor.focusCursor().cursor);

    a.window.indent_current = null; // scan restarts at the top visible line

    // FOCUSZ_TRACE witness for "which lines this paint actually puts on the
    // pane": first/last are the row indices the loop below covers. The blur
    // regression scenario asserts that a full repaint after a focus loss still
    // covers the LAST line of the file (last == lines-1) — the state assertion
    // a pixel comparison alone cannot make (FINDINGS #2b).
    {
        const lines = a.workspace.buffer.lineCount();
        const first = @min(a.workspace.editor.viewport.scroll_line, lines -| 1);
        const want_last = a.workspace.editor.viewport.scroll_line + draw_rows;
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
        drawWrappedLines(a, draw_rows, cursor_lc, all_cursors);
    } else {
        var line_buf: SmallBuf(u8, 8192) = .{};
        defer line_buf.deinit();
        var line = a.workspace.editor.viewport.scroll_line;
        while (line < a.workspace.buffer.lineCount() and line < a.workspace.editor.viewport.scroll_line + draw_rows) : (line += 1) {
            const y = a.layout.draw_y0 + padTop(
                a,
            ) + @as(f32, @floatFromInt(line - a.workspace.editor.viewport.scroll_line)) * lh + a.workspace.editor.viewport.scroll_yoff;
            // Skip rows completely outside band_clip during incremental scroll
            // passes: avoids redundant text/strip work and prevents 4-pass
            // strip-cache thrashing when two visible rows share a cache slot.
            if (a.painter.band_clip) |bc| {
                if (y >= bc.y + bc.h + 1.0) break;
                if (y + lh <= bc.y - 1.0) {
                    if (a.window.show_indent_guides) {
                        const content_skip = a.workspace.buffer.lineContentInto(line, &line_buf);
                        drawIndentGuides(a, content_skip, y, lh);
                    }
                    continue;
                }
            }
            const start = a.workspace.buffer.lineColToByte(line, 0);
            const content = a.workspace.buffer.lineContentInto(line, &line_buf);

            // Line number FIRST, in its own gutter zone (focus scopes the two
            // zones with separate scissors: push_scissor(rect) for the editor
            // and push_scissor(line_number_panel) for the numbers). The text
            // below is then clipped to the area RIGHT of the gutter, so at
            // scroll_x > 0 no content bleeds over the numbers (user report:
            // 编辑器文字和行号栏重叠显示).
            // Skip gutter draws when band_clip sits completely right of the
            // gutter (e.g. scrollbar-column pass) so we don't burn strip cache
            // slots on invisible clipped-out line numbers.
            const gutter_right = a.layout.draw_x0 + gutterWidth(a);
            const draw_gutter = if (a.painter.band_clip) |bc| (bc.x < gutter_right) else true;
            if (draw_gutter) {
                if (a.window.show_line_numbers) drawGutterNumber(a, line, y, lh);
                drawLspGutterMark(a, line, y, lh);
            }

            // Everything below belongs to the TEXT area: clip it to the span
            // right of the gutter for this row.
            const text_clip_x = gutter_right;
            a.renderer.pushClip(text_clip_x, a.layout.draw_y0, a.layout.draw_w - gutterWidth(
                a,
            ), a.layout.draw_h);
            defer a.renderer.popClip();

            // indent guides (under the selection/find tints, as focus
            // layers them); drawRowDecorations holds the shared
            // current-line/selection/find pass (B1: one implementation for
            // both layouts — the window here is the whole line).
            drawIndentGuides(a, content, y, lh);
            drawRowDecorations(a, content, 0, content.len, line, start, cursor_lc, all_cursors, y, lh);

            // line content with syntax highlighting (cached strip: scrolling
            // blits pre-rendered lines, only newly exposed lines rasterize;
            // strip width tracks the line's own width — cheap to allocate and
            // deterministic for cache hits)
            {
                const text_w = a.layout.draw_w - gutterWidth(
                    a,
                );
                const max_w = text_w + 600.0;
                const tx0 = textOriginX(a);
                const sh: i32 = num.clampIntMin(i32, lh, 1);
                const key = stripKey(a, content, 0, text_w);
                const max_sw: i32 = num.clampIntMin(i32, @max(max_w, 1.0), 1);
                if (a.renderer.findStripByKey(key, sh)) |bmp| {
                    const bw_f: f32 = @floatFromInt(bmp.w);
                    const strip_covers = (bmp.w < max_sw) or (a.workspace.editor.viewport.scroll_x + text_w <= bw_f);
                    if (strip_covers) {
                        const in_clip = if (a.painter.band_clip) |bc|
                            (tx0 < bc.x + bc.w and tx0 + bw_f > bc.x)
                        else
                            true;
                        if (in_clip) a.renderer.drawStrip(bmp, tx0, y, bmp.w, sh);
                    } else {
                        const line_w = a.renderer.measureText(content) + 40.0;
                        const in_clip = if (a.painter.band_clip) |bc|
                            (tx0 < bc.x + bc.w and tx0 + line_w > bc.x)
                        else
                            true;
                        if (in_clip) drawTokens(a, content, 0, content.len, snapStripCoord(a, tx0), snapStripCoord(a, y), true);
                    }
                } else {
                    const line_w = a.renderer.measureText(content) + 40.0;
                    const text_in_clip = if (a.painter.band_clip) |bc|
                        (tx0 < bc.x + bc.w and tx0 + line_w > bc.x)
                    else
                        true;
                    if (text_in_clip) {
                        const w_f = @max(@min(line_w, max_w), 1.0);
                        const sw: i32 = num.clampIntMin(i32, w_f, 1);
                        // The strip holds the whole line when it fits under the cap; a
                        // capped (very long) line only works while the visible window is
                        // inside the strip's column range.
                        const strip_covers = (line_w <= max_w) or (a.workspace.editor.viewport.scroll_x + text_w <= w_f);
                        if (!(strip_covers and getOrRenderStrip(a, key, sw, sh, tx0, y, LineTokensCtx, .{ .content = content }, renderLineTokensIntoStrip))) {
                            drawTokens(a, content, 0, content.len, snapStripCoord(a, tx0), snapStripCoord(a, y), true);
                        }
                    }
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
            const vis_cursors = blk: {
                const lc_max = a.workspace.buffer.lineCount() -| 1;
                if (a.layout.line_wrap) {
                    const tot = viewport.totalVisualRows(a);
                    const r0 = @min(a.workspace.editor.viewport.scroll_line, tot -| 1);
                    const r1 = @min(a.workspace.editor.viewport.scroll_line + draw_rows -| 1, tot -| 1);
                    const f0 = viewport.rowToLineSeg(a, r0);
                    const f1 = viewport.rowToLineSeg(a, r1);
                    const vs = a.workspace.buffer.lineColToByte(f0.line, 0);
                    const ve = a.workspace.buffer.lineColToByte(@min(f1.line, lc_max), std.math.maxInt(usize));
                    break :blk visibleCursorSlice(all_cursors, vs, ve);
                } else {
                    const l0 = @min(a.workspace.editor.viewport.scroll_line, lc_max);
                    const l1 = @min(a.workspace.editor.viewport.scroll_line + draw_rows -| 1, lc_max);
                    const vs = a.workspace.buffer.lineColToByte(l0, 0);
                    const ve = a.workspace.buffer.lineColToByte(l1, std.math.maxInt(usize));
                    break :blk visibleCursorSlice(all_cursors, vs, ve);
                }
            };
            for (vis_cursors) |cp| {
                if (cp.anchor != cp.cursor) continue; // has selection: no caret
                const lc = a.workspace.buffer.byteToLineCol(cp.cursor);
                // Visibility guards: match the drawn row span [scroll_line, scroll_line + draw_rows).
                if (!a.layout.line_wrap and
                    (lc.line < a.workspace.editor.viewport.scroll_line or lc.line >= a.workspace.editor.viewport.scroll_line + draw_rows)) continue;
                const row_off = caret.caretRowOffset(a, lc);
                if (a.layout.line_wrap and row_off >= draw_rows) continue;
                // Position comes from the shared caret geometry (caretOrigin /
                // caretRowOffset above) — the same values caret.caretClientPos() hands
                // to the IME, so the anchor cannot drift from the drawn block.
                const caret_pt = caret.caretOrigin(a, a.layout.draw_x0, a.layout.draw_y0, a.workspace.editor.viewport.scroll_yoff, lc, row_off);
                const x = caret_pt.x;
                const y = caret_pt.y;
                const line_end_byte = a.workspace.buffer.lineColToByte(lc.line, std.math.maxInt(usize));
                var cw: f32 = 9.0 * a.renderer.dpi_scale;
                var char_len: usize = 0;
                if (cp.cursor < line_end_byte) {
                    const nxt = a.workspace.buffer.nextChar(cp.cursor);
                    char_len = nxt - cp.cursor;
                    const w_full = caret.caretPrefixWidth(a, lc, lc.col + char_len);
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
                    _ = a.renderer.drawText(ch_text, x, y, a.renderer.back_brush);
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
    // Paint the portion of draggable pane dividers inside this pane/band clip
    // so incremental scroll passes redraw dividers cleanly on fresh pixels
    // without touching inactive panes or double-blending semi-transparent ink.
    drawPaneSplitters(a);
}

/// Paint the draggable pane dividers within the active renderer clip.
pub fn drawPaneSplitters(a: *App) void {
    if (paneCount(a) < 2) return;
    const line = @max(1.0, a.renderer.dpi_scale);
    const brush = if (a.viewport.splitter_hot) a.renderer.cursor_brush else a.renderer.indent_guide_brush;
    const first = viewport.paneRect(a, 0);
    const second = viewport.paneRect(a, 1);
    if (paneCount(a) == 2 and !a.layout.two_vertical) {
        a.renderer.fillRect(second.x - line * 0.5, first.y, line, first.h, brush);
    } else if (paneCount(a) == 2) {
        a.renderer.fillRect(first.x, second.y - line * 0.5, first.w, line, brush);
    } else {
        const third = viewport.paneRect(a, 2);
        a.renderer.fillRect(second.x - line * 0.5, first.y, line, first.h + third.h, brush);
        a.renderer.fillRect(first.x, third.y - line * 0.5, first.w + second.w, line, brush);
    }
}

/// focus draw_scrollbar: rounded translucent track + thumb; thumb =
/// area.h*(area.h/content_h), 5px floor, 1px shrink, drawn with the HOVER
/// color; opacity = max(proximity fade-in, post-scroll fade-out after 1s) —
/// focus scrollbar_min/max_opacity + fade delay. Uses the layout draw_* fields.
pub fn drawPaneScrollbar(a: *App, active: bool) void {
    const sbw = viewport.scrollbarWidth(
        a,
    );
    const tx = a.layout.draw_x0 + a.layout.draw_w - sbw;
    // wrap: the content height counts VISUAL rows (a wrapped line occupies
    // several), so the thumb length and range match what scrolling covers.
    const rows_total: f32 = @floatFromInt(viewport.totalVisualRows(a));
    const content_h = rows_total * lineHeight(
        a,
    );
    if (content_h > a.layout.draw_h and a.layout.draw_h > 0) {
        const op = if (active) sbOpacity(
            a,
        ) else 1.0;
        if (op > 0.01) {
            const radius = @max(a.viewport.char_advance / 3.0, 1.0); // focus rounding_radius_small
            prim.drawScrollbar(&a.renderer, tx, a.layout.draw_y0, sbw, a.layout.draw_h, radius, prim.mulAlpha(a.theme.scrollbar_track, op));
            const px = if (active) a.workspace.editor.viewport.scroll_px else @as(f32, @floatFromInt(a.workspace.editor.viewport.scroll_line)) * lineHeight(
                a,
            );
            const sc = sbThumbGeom(a, a.layout.draw_y0, a.layout.draw_h, px);
            prim.drawScrollbar(&a.renderer, tx + 1.0, sc.ty + 1.0, sbw - 2.0, sc.th, radius, prim.mulAlpha(a.theme.scrollbar_hover, op));
        }
    } else {
        _ = sbOpacity(
            a,
        ); // keep the fade state machine ticking
    }
}

/// LSP completion popup (report: auto-complete): a bordered label list
/// anchored at the CARET (caretClientPos is the IME anchor — same spot),
/// growing DOWN; the selected row carries the cursor brush. Bounded to
/// the client bottom minus one row.
pub fn drawCompletionPopup(a: *App, wpx: i32, hpx: i32) void {
    const lh = lineHeight(a);
    const pos = caretClientPos(a);
    const pad = 4.0 * a.renderer.dpi_scale;
    const visible = @min(a.compl_count, 8);
    const row_h = lh;
    var max_w: f32 = 10.0 * a.renderer.dpi_scale;
    for (a.compl_labels[0..a.compl_count]) |label| {
        max_w = @max(max_w, a.renderer.measureText(label) + 2.0 * pad);
    }
    const box_w = @min(max_w, @as(f32, @floatFromInt(wpx)) - 8.0);
    const box_h = @as(f32, @floatFromInt(visible)) * row_h + 2.0 * pad;
    var bx: f32 = @floatFromInt(pos.x);
    var by: f32 = @floatFromInt(pos.y);
    by += lh;
    if (bx + box_w > @as(f32, @floatFromInt(wpx))) bx = @as(f32, @floatFromInt(wpx)) - box_w - 2.0;
    const bottom_room = @as(f32, @floatFromInt(hpx)) - by - viewport.statusBarHeight(a) - 8.0;
    if (box_h > bottom_room) by = @max(@as(f32, @floatFromInt(pos.y)) - box_h, 2.0); // flip above the caret

    a.renderer.fillRoundRectArgb(bx, by, box_w, box_h, 6.0 * a.renderer.dpi_scale, 0xF2 << 24 | (a.theme.overlay_bg & 0x00FFFFFF));
    a.renderer.fillRect(bx, by, box_w, 1.0, a.renderer.gutter_brush);

    const scroll: usize = if (a.compl_sel >= visible) a.compl_sel - visible + 1 else 0;
    var i: usize = scroll;
    while (i < a.compl_count and i - scroll < visible) : (i += 1) {
        const row_y = by + pad + @as(f32, @floatFromInt(i - scroll)) * row_h;
        if (i == a.compl_sel) {
            a.renderer.fillRect(bx + 1.0, row_y, box_w - 2.0, row_h, a.renderer.selection_brush);
        }
        const brush = if (i == a.compl_sel) a.renderer.white_brush else a.renderer.line_no_brush;
        _ = a.renderer.drawText(a.compl_labels[i], bx + pad, row_y + (row_h - lh) * 0.5, brush);
    }
}
