//! Window chrome painting (A6 split of paint.zig): build panel, status
//! bar, the in-window overlay prompt bar and the confirm dialog. Plain fns
//! on App, re-exported by paint.zig.

const std = @import("std");
const num = @import("../num.zig");
const app_mod = @import("../app.zig");
const App = app_mod.App;
const viewport = @import("../viewport.zig");
const confirm_mod = @import("../widgets/confirm.zig");
const overlay_mod = @import("../overlay.zig");
const prim = @import("primitives.zig");
const widgets_build_panel = @import("../widgets/build_panel.zig");
const statusBarHeight = viewport.statusBarHeight;
const lineHeight = viewport.lineHeight;
const gutterWidth = viewport.gutterWidth;
const padLeft = viewport.padLeft;
const padTop = viewport.padTop;
const buildPanelHeight = viewport.buildPanelHeight;
const displayPath = app_mod.displayPath;
const scrollbarWidth = viewport.scrollbarWidth;
const cursorWidth = viewport.cursorWidth;
const caret_mod = @import("caret.zig");
const i18n = @import("../i18n.zig");
const replace_prompt = caret_mod.replace_prompt;
const activePaneYOff = viewport.activePaneYOff;
pub const ConfirmRect = struct { x: f32, y: f32, w: f32, h: f32 };

pub fn paintBuildPanel(a: *App, wpx: i32, hpx: i32) void {
    _ = hpx; // geometry comes from build_panel.rect() (single source with the hit test)
    const rect = widgets_build_panel.rect(a);
    const ph = rect.h;
    const py = rect.y;
    a.renderer.fillRect(rect.x, py, rect.w, ph, a.renderer.overlay_bg_brush);
    a.renderer.fillRect(0, py, @as(f32, @floatFromInt(wpx)), 1.0 * a.renderer.dpi_scale, a.renderer.gutter_brush);

    const lh = lineHeight(
        a,
    );
    const pad = 4.0 * a.renderer.dpi_scale;

    var tbuf: [128]u8 = undefined;
    const title = if (a.build.running)
        i18n.bufFmt(&tbuf, .bp_running, .{a.build.name})
    else
        i18n.bufFmt(&tbuf, .bp_errors, .{ a.build.name, a.build.error_count });
    _ = a.renderer.drawText(title, padLeft(
        a,
    ), py + pad, a.renderer.line_no_brush);

    const rows_f: i32 = num.clampIntMin(i32, (ph - lh * 1.5) / lh, 0);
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
        const raw_line = a.build.text[s..e_raw];
        const text = raw_line[0..@import("../wchar.zig").truncateUtf8(raw_line, 300)];
        const is_err = std.mem.indexOf(u8, text, "error") != null;
        const y = py + lh * 1.5 + @as(f32, @floatFromInt(r)) * lh;
        _ = a.renderer.drawText(text, padLeft(
            a,
        ), y, if (is_err) a.renderer.cursor_brush else a.renderer.line_no_brush);
    }
}

fn totalSelectedCount(a: *const App) usize {
    const buf = a.workspace.buffer;
    const all = a.workspace.editor.allCursors();
    var total_bytes: usize = 0;
    for (all) |cp| total_bytes += cp.end() - cp.start();
    if (total_bytes == 0) return 0;
    // Fast path past 64KB avoids scanning huge buffers during status paint.
    if (total_bytes > 65536) return total_bytes;
    var count: usize = 0;
    var tmp: [4096]u8 = undefined;
    for (all) |cp| {
        if (cp.anchor == cp.cursor) continue;
        var pos = cp.start();
        const end = cp.end();
        while (pos < end) {
            const chunk_len = @min(end - pos, tmp.len);
            const s = buf.copyRange(pos, pos + chunk_len, &tmp);
            for (s) |b| {
                if ((b & 0xC0) != 0x80) count += 1;
            }
            pos += chunk_len;
        }
    }
    return count;
}

pub fn formatStatusPos(a: *const App, buf: []u8) []const u8 {
    const lc = a.workspace.buffer.byteToLineCol(a.workspace.editor.focusCursor().cursor);
    const n = a.workspace.editor.cursorCount();
    const sel = totalSelectedCount(a);
    if (n > 1) {
        return if (sel > 0)
            i18n.bufFmt(buf, .sb_cursors_sel, .{ n, sel })
        else
            i18n.bufFmt(buf, .sb_cursors, .{n});
    }
    return if (sel > 0)
        i18n.bufFmt(buf, .sb_pos_sel, .{ lc.line + 1, lc.col + 1, sel })
    else
        i18n.bufFmt(buf, .sb_pos, .{ lc.line + 1, lc.col + 1 });
}

pub fn paintStatusBar(a: *App, wpx: i32, hpx: i32) void {
    const sb_h = statusBarHeight(
        a,
    );
    if (sb_h <= 0) return; // toggle_status_bar hides it entirely
    const sb_y = @as(f32, @floatFromInt(hpx)) - sb_h;
    a.renderer.fillRect(0, sb_y, @as(f32, @floatFromInt(wpx)), sb_h, a.renderer.overlay_bg_brush);
    a.renderer.fillRect(0, sb_y, @as(f32, @floatFromInt(wpx)), 1.0 * a.renderer.dpi_scale, a.renderer.gutter_brush);

    var left_buf: [192]u8 = undefined;
    const left = blk: {
        if (@import("../projects.zig").activeProjectName(a)) |proj| {
            var pos_buf: [128]u8 = undefined;
            const pos_txt = formatStatusPos(a, &pos_buf);
            break :blk std.fmt.bufPrint(&left_buf, "[{s}]  {s}", .{ proj, pos_txt }) catch pos_txt;
        }
        break :blk formatStatusPos(a, &left_buf);
    };
    // Vertical centering (user report: the text sat low and its box even
    // crossed the bar's bottom edge): drawText's y is the TOP of a
    // line_height cell (the renderer centers the glyph box inside it), so
    // centering means centering that cell in the bar — same formula as the
    // button labels (primitives.drawTextInput's height - line_height) * 0.5.
    // The old sb_h * 0.12 nudge put the glyph box bottom past the bar.
    const text_y = sb_y + (sb_h - a.renderer.line_height) * 0.5;
    _ = a.renderer.drawText(left, padLeft(
        a,
    ), text_y, a.renderer.line_no_brush);

    // right: file name + dirty + LSP problems + total lines (file_paths can
    // be empty in headless test setups; the app itself keeps it parallel to
    // buffers)
    const path_opt: ?[]u8 = if (a.workspace.slots.items.len > a.workspace.active) a.workspace.slots.items[a.workspace.active].path else null;
    const name = if (path_opt) |fp| std.fs.path.basename(fp) else "untitled";
    const lsp_errs = @import("../lsp/manager.zig").errorCount(a);
    var errbuf: [32]u8 = undefined;
    const err_note = if (lsp_errs > 0)
        std.fmt.bufPrint(&errbuf, " [{d} problems]", .{lsp_errs}) catch ""
    else
        "";
    var right_buf: [192]u8 = undefined;
    const right = std.fmt.bufPrint(&right_buf, "{s}{s}{s}{s}{s}  {d} lines", .{
        name,
        if (a.workspace.editor.dirty) " *" else "",
        if (a.workspace.disk_modified) " [modified on disk]" else "",
        if (a.search.truncated) " [regex budget exceeded: results incomplete]" else "",
        err_note,
        a.workspace.buffer.lineCount(),
    }) catch "";
    const rw = a.renderer.measureText(right);
    _ = a.renderer.drawText(right, @as(f32, @floatFromInt(wpx)) - rw - padLeft(
        a,
    ), text_y, a.renderer.line_no_brush);
}

/// Draw the command palette (Alt+X) or go-to-line (Ctrl+G) overlay.
pub fn paintOverlay(a: *App, wpx: i32, hpx: i32) void {
    _ = hpx; // geometry comes from overlay.box() (single source with the hit test)
    const lh = lineHeight(
        a,
    );
    const bar_h = lh + 4.0 * padTop(
        a,
    );
    const scale = a.renderer.dpi_scale;
    // SINGLE GEOMETRY SOURCE: the hit test (overlay.contains) uses the same
    // overlay.box() — the two must never drift (architecture review 2026-09-23).
    const obox = overlay_mod.box(a);
    const base_y = obox.y + obox.h; // bottom of the overlay stack

    // Input bar at the bottom (above status bar).
    const bar_y = base_y - bar_h;
    const stack_top: f32 = if (a.overlay.kind == .replace) base_y - bar_h * 2.0 else bar_y;
    // Contact shadow cast onto the editor content above the overlay stack
    // (user report: the bar had no border or shadow and blended into the
    // text). Same falloff family as the palette shadow: per-band black at
    // alpha t^2, strongest at the edge, fading upward.
    const shadow_rows: usize = 8;
    const shadow_peak: f32 = 0x2E;
    var srow: usize = 0;
    while (srow < shadow_rows) : (srow += 1) {
        const t = @as(f32, @floatFromInt(srow + 1)) / @as(f32, @floatFromInt(shadow_rows));
        const alpha: u32 = num.clampIntRange(u32, shadow_peak * t * t, 0, 255);
        const ry = stack_top - @as(f32, @floatFromInt(shadow_rows - srow)) * 1.0 * scale;
        a.renderer.fillRoundRectArgb(0, ry, @as(f32, @floatFromInt(wpx)), 1.0 * scale, 0.0, alpha << 24); // black
    }
    a.renderer.fillRect(0, bar_y, @as(f32, @floatFromInt(wpx)), bar_h, a.renderer.overlay_bg_brush);
    a.renderer.fillRect(0, bar_y, @as(f32, @floatFromInt(wpx)), 1.0 * scale, a.renderer.gutter_brush);
    // Crisp top border on the whole stack: the 1px gutter hairline alone
    // read as nothing on low-contrast themes; a dark rule under the shadow
    // separates the panel from the editor on every theme.
    a.renderer.fillRoundRectArgb(0, stack_top, @as(f32, @floatFromInt(wpx)), 1.0 * scale, 0.0, 0x50 << 24);

    const prompt: []const u8 = caret_mod.overlayPrompt(a.overlay.kind);
    const px = padLeft(
        a,
    ) * 2;
    // Replace overlay: two stacked bars (find + replace); Tab switches.
    if (a.overlay.kind == .replace) {
        const rep_y = stack_top;
        a.renderer.fillRect(0, rep_y, @as(f32, @floatFromInt(wpx)), bar_h, a.renderer.overlay_bg_brush);
        a.renderer.fillRect(0, rep_y, @as(f32, @floatFromInt(wpx)), 1.0 * scale, a.renderer.gutter_brush);
        const rep_prompt: []const u8 = i18n.t(.p_replace);
        _ = a.renderer.drawText(rep_prompt, px, rep_y + 2.0 * padTop(
            a,
        ), a.renderer.line_no_brush);
        const rp_w = a.renderer.measureText(rep_prompt);
        if (a.overlay.replace_len > 0)
            _ = a.renderer.drawText(a.overlay.replace_text[0..a.overlay.replace_len], px + rp_w, rep_y + 2.0 * padTop(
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
    prim.drawTextInput(&a.renderer, px, bar_y + 2.0 * padTop(
        a,
    ), prompt, a.renderer.line_no_brush, a.overlay.text[0..a.overlay.len], a.renderer.white_brush, cursorWidth(
        a,
    ), a.renderer.cursor_brush);
}

pub const ConfirmLayout = struct {
    box: ConfirmRect,
    header_h: f32,
    entry_y: f32,
    entry_h: f32,
    buttons: [8]ConfirmRect,
    results: [8]confirm_mod.Result,
    focused: usize = std.math.maxInt(usize),
    count: usize,
};

pub fn confirmDialogLayout(a: *App) ?ConfirmLayout {
    const buttons = app_mod.activeButtons(a) orelse return null;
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
    lay.focused = switch (app_mod.activeDialog(a)) {
        .quit => a.quit_confirm.focused_button_index,
        .save_conflict => a.save_conflict.focused_button_index,
        .close => a.confirm.focused_button_index,
        .none => std.math.maxInt(usize),
    };
    return lay;
}

/// focus draw_generic_confirm_dialog: rounded box, header strip + divider,
/// one message line, and a right-aligned button row; the focused button
/// carries the outline ring (focus's draw_button outline).
pub fn drawConfirmDialog(a: *App) void {
    const lay = confirmDialogLayout(a) orelse return;
    const r = &a.renderer;
    const scale: f32 = @max(1.0, r.dpi_scale);
    const margin: f32 = @floor(12.0 * scale);
    const radius = @floor(r.measureText("0") / 2.0); // focus: rounding_radius = char_size / 2
    const header: []const u8 = switch (app_mod.activeDialog(a)) {
        .quit => confirm_mod.QuitDialog.question(),
        .save_conflict => confirm_mod.SaveConflictDialog.question(),
        .close => confirm_mod.CloseDialog.question(),
        .none => return,
    };
    const message: []const u8 = switch (app_mod.activeDialog(a)) {
        .quit => confirm_mod.QuitDialog.message(),
        .save_conflict => confirm_mod.SaveConflictDialog.message(),
        .close => confirm_mod.CloseDialog.message(),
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
    _ = r.drawText(header, lay.box.x + 2.0 * margin, lay.box.y + (lay.header_h - r.line_height) / 2.0, r.ui_default_brush);
    r.fillRect(lay.box.x, lay.box.y + lay.header_h - scale, lay.box.w, scale, r.back_brush);
    _ = r.drawText(message, lay.box.x + margin, lay.entry_y + (lay.entry_h - r.line_height) / 2.0, r.ui_default_brush);

    const buttons = app_mod.activeButtons(a) orelse return;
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
        _ = r.drawText(b.label, rect.x + margin, rect.y + (rect.h - r.line_height) / 2.0, text_brush);
    }
}
