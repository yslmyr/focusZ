//! Palette painting + geometry (A6 split of palette.zig): the GDI+ list/
//! input/footer painter and its row metrics. Plain fns on Palette, wired
//! into the Palette struct as decl aliases by palette.zig.

const std = @import("std");
const num = @import("../num.zig");
const commands = @import("../commands.zig");
const pal = @import("../palette.zig");
const Palette = pal.Palette;
const render = @import("../render.zig");
const w = @import("../c.zig").w;
const platform = @import("../platform/mod.zig");
const shadow_margin = Palette.shadow_margin;
const shadow_steps = Palette.shadow_steps;
const shadow_peak_alpha = Palette.shadow_peak_alpha;
const content_radius = Palette.content_radius;
const list_cap = Palette.list_cap;

fn drawText(r: *render.Renderer, s: []const u8, x: f32, y: f32, brush: ?render.Brush) void {
    _ = r.drawText(s, x, y, brush);
}

fn drawRect(r: *render.Renderer, x: f32, y: f32, width: f32, height: f32, brush: ?render.Brush) void {
    r.fillRect(x, y, width, height, brush);
}

fn drawRoundedRect(r: *render.Renderer, x: f32, y: f32, width: f32, height: f32, radius: f32, argb: u32) void {
    r.fillRoundRectArgb(x, y, width, height, radius, argb);
}

fn drawTextInput(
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

/// Command palette row label: the English `name` is the binding/config
/// token; zh users see the localized display name (commands.nameZh).
fn commandDisplayName(cmd: commands.Command) []const u8 {
    const i18n = @import("../i18n.zig");
    return if (i18n.lang == .zh) commands.nameZh(cmd.id) else cmd.name;
}

/// Prompt of the input row (paint draws it, inputCaretPos measures it):
/// one table, so the caret the IME follows is the caret that is painted.
pub fn promptText(self: *const Palette) []const u8 {
    const i18n = @import("../i18n.zig");
    return switch (self.mode) {
        .commands => "\u{276F} ",
        .files => i18n.t(.pal_open),
        .search => i18n.t(.pal_search),
        .projects => i18n.t(.pal_project),
        .projects_delete => i18n.t(.pal_delete_project),
        .themes => i18n.t(.pal_theme),
        .languages => i18n.t(.pal_language),
        .ui_langs => i18n.t(.pal_ui_language),
    };
}

/// Selectable row height: one text line plus breathing room top/bottom —
/// rows at exactly line_height looked cramped for a pointer target.
pub fn rowHeight(self: *Palette) f32 {
    return self.renderer.line_height + 12.0 * self.renderer.dpi_scale;
}

/// Window-coordinate inset where the opaque panel starts (shadow margin).
pub fn contentInset(self: *Palette) f32 {
    return shadow_margin * self.renderer.dpi_scale;
}

pub fn paint(self: *Palette, hdc: w.HDC) void {
    const size = self.clientSize() orelse return;
    const wpx: i32 = size.w;
    const hpx: i32 = size.h;
    if (wpx <= 0 or hpx <= 0) return;

    const scale = self.renderer.dpi_scale;
    const lh = self.renderer.line_height;
    const row_h = self.rowHeight();
    const ty = (row_h - lh) / 2.0; // vertical text inset inside a row
    const pad = 8.0 * scale;
    const inset = self.contentInset();
    const cw = @as(f32, @floatFromInt(wpx)) - 2.0 * inset;
    const ch = @as(f32, @floatFromInt(hpx)) - 2.0 * inset;
    if (cw <= 0 or ch <= 0) return;

    // 32bpp top-down DIB: the surface UpdateLayeredWindow composites with
    // per-pixel alpha — the shadow margin stays transparent, the content
    // panel is opaque. The platform owns the GDI objects and the
    // premultiplied blit (same surface as the notify popup).
    var surf = platform.LayeredSurface.create(self.hwnd, hdc, wpx, hpx) orelse return;
    defer surf.destroy();

    self.renderer.createForHdc(surf.mem) catch return;
    defer self.renderer.releaseGraphics();

    // Soft drop shadow: stacked low-alpha rounded rects expanding from the
    // content edge out to the margin (GDI+ has no blur, so focus's shader
    // softness is approximated by per-band alpha accumulating toward the
    // edge — a contact-shadow falloff).
    var band: usize = 0;
    while (band < shadow_steps) : (band += 1) {
        const t = @as(f32, @floatFromInt(band + 1)) / @as(f32, @floatFromInt(shadow_steps));
        const spread = inset * (1.0 - t);
        const alpha: u32 = num.clampIntRange(u32, @as(f32, @floatFromInt(shadow_peak_alpha)) * t * t, 0, 255);
        drawRoundedRect(&self.renderer, inset - spread, inset - spread, cw + 2.0 * spread, ch + 2.0 * spread, content_radius * scale + spread, alpha << 24); // black
    }

    // Follow the active theme: live preview of a light theme must not leave
    // dark text on a hard-coded dark palette background.
    drawRoundedRect(&self.renderer, inset, inset, cw, ch, content_radius * scale, self.renderer.theme_bg);

    // Everything below draws in CONTENT coordinates.
    self.renderer.pushTranslate(inset, inset);

    // input row
    const prompt: []const u8 = self.promptText();
    // Input row: prompt + text + block caret (flush with text origin, full line height).
    drawTextInput(&self.renderer, pad, pad + ty, prompt, self.renderer.line_no_brush, self.text_buf[0..self.text_len], self.renderer.white_brush, 2.0 * self.renderer.dpi_scale, self.renderer.cursor_brush);

    // list
    const list_y = pad + row_h + 4.0 * self.renderer.dpi_scale;
    if (self.mode == .commands) {
        const n = self.matchCount();
        var drawn: usize = 0;
        while (drawn < list_cap and self.scroll + drawn < n) : (drawn += 1) {
            const i = self.scroll + drawn;
            const cmd = self.nthCommand(i) orelse break;
            const y = list_y + @as(f32, @floatFromInt(drawn)) * row_h;
            if (i == self.select_idx) {
                drawRect(&self.renderer, 0, y, cw, row_h, self.renderer.selection_brush);
            } else if (self.hover_idx == i) {
                drawRect(&self.renderer, 0, y, cw, row_h, self.renderer.list_hover_brush);
            }
            drawText(&self.renderer, commandDisplayName(cmd), pad * 2, y + ty, self.renderer.white_brush);
            const hk = cmd.hotkey;
            const hw = self.renderer.measureText(hk);
            drawText(&self.renderer, hk, cw - hw - pad, y + ty, self.renderer.line_no_brush);
        }
    } else if (self.mode == .themes or self.mode == .languages or self.mode == .ui_langs) {
        const is_theme = self.mode == .themes;
        var i: usize = self.scroll;
        var drawn: usize = 0;
        while (drawn < list_cap) : ({
            i += 1;
            drawn += 1;
        }) {
            const entry: ?[]const u8 = if (is_theme) self.nthTheme(i) else if (self.mode == .ui_langs) self.nthUiLang(i) else self.nthLanguage(i);
            const e = entry orelse break;
            const shown = if (is_theme) pathTail(e) else e;
            const y = list_y + @as(f32, @floatFromInt(drawn)) * row_h;
            if (i == self.select_idx) {
                drawRect(&self.renderer, 0, y, cw, row_h, self.renderer.selection_brush);
            } else if (self.hover_idx == i) {
                drawRect(&self.renderer, 0, y, cw, row_h, self.renderer.list_hover_brush);
            }
            drawText(&self.renderer, shown, pad * 2, y + ty, self.renderer.white_brush);
        }
    } else if (self.mode == .files) {
        const n = self.matchCount();
        if (n == 0 and self.files_loading) {
            const i18n = @import("../i18n.zig");
            drawText(&self.renderer, i18n.t(.pal_indexing_files), pad * 2, list_y + ty, self.renderer.line_no_brush);
        }
        var drawn: usize = 0;
        while (drawn < list_cap and self.scroll + drawn < n) : (drawn += 1) {
            const i = self.scroll + drawn;
            const f = self.nthFile(i) orelse break;
            const y = list_y + @as(f32, @floatFromInt(drawn)) * row_h;
            if (i == self.select_idx) {
                drawRect(&self.renderer, 0, y, cw, row_h, self.renderer.selection_brush);
            } else if (self.hover_idx == i) {
                drawRect(&self.renderer, 0, y, cw, row_h, self.renderer.list_hover_brush);
            }
            const rel = self.fileDisplay(f);
            const name = pathTail(rel);
            drawText(&self.renderer, name, pad * 2, y + ty, self.renderer.white_brush);
            if (std.fs.path.dirname(rel)) |dir_rel| {
                if (dir_rel.len > 0) {
                    const nw = self.renderer.measureText(name);
                    const avail_dir_w = cw - (pad * 2 + nw + 16.0 * scale + pad);
                    var dir_buf: [512]u8 = undefined;
                    const shown_dir = trimPathPrefixToFit(&self.renderer, dir_rel, avail_dir_w, &dir_buf);
                    if (shown_dir.len > 0) {
                        const dw = self.renderer.measureText(shown_dir);
                        drawText(&self.renderer, shown_dir, cw - dw - pad, y + ty, self.renderer.line_no_brush);
                    }
                }
            }
        }
    } else if (self.mode == .projects or self.mode == .projects_delete) {
        const i18n = @import("../i18n.zig");
        const n = self.matchCount();
        var drawn: usize = 0;
        while (drawn < list_cap and self.scroll + drawn < n) : (drawn += 1) {
            const i = self.scroll + drawn;
            const item = self.nthProject(i) orelse break;
            const y = list_y + @as(f32, @floatFromInt(drawn)) * row_h;
            if (i == self.select_idx) {
                drawRect(&self.renderer, 0, y, cw, row_h, self.renderer.selection_brush);
            } else if (self.hover_idx == i) {
                drawRect(&self.renderer, 0, y, cw, row_h, self.renderer.list_hover_brush);
            }
            var name_buf: [256]u8 = undefined;
            const left_label = if (item.active)
                (std.fmt.bufPrint(&name_buf, "{s}  {s}", .{ item.name, i18n.t(.pal_project_active_tag) }) catch item.name)
            else
                item.name;
            drawText(&self.renderer, left_label, pad * 2, y + ty, self.renderer.white_brush);
            const lw = self.renderer.measureText(left_label);
            const avail_path_w = cw - (pad * 2 + lw + 16.0 * scale + pad);
            var path_buf: [512]u8 = undefined;
            const shown_path = trimPathPrefixToFit(&self.renderer, item.path, avail_path_w, &path_buf);
            if (shown_path.len > 0) {
                const pw = self.renderer.measureText(shown_path);
                drawText(&self.renderer, shown_path, cw - pw - pad, y + ty, self.renderer.line_no_brush);
            }
        }
    } else {
        // search self.results with a scrolling window
        var i: usize = 0;
        while (i < list_cap and self.scroll + i < self.result_count) : (i += 1) {
            const idx = self.scroll + i;
            const y = list_y + @as(f32, @floatFromInt(i)) * row_h;
            if (idx == self.select_idx) {
                drawRect(&self.renderer, 0, y, cw, row_h, self.renderer.selection_brush);
            } else if (self.hover_idx == idx) {
                drawRect(&self.renderer, 0, y, cw, row_h, self.renderer.list_hover_brush);
            }
            // 512 = the arenaPut text cap (160) + a long basename + line
            // digits; the old 96-byte buffer made every long hit row print
            // NOTHING (its highlight rect was already drawn) — silently
            // dropped results (re-review #palette label).
            var row_buf: [512]u8 = undefined;
            const r = self.results[idx];
            // Overflow fallback (fixes-recheck P3: 兑现 the promised
            // truncation): clip r.text on a code-point boundary instead
            // of dropping the whole row's text.
            const label = std.fmt.bufPrint(&row_buf, "{s}:{d}: {s}", .{ pathTail(r.file), r.line, r.text }) catch blk: {
                // Reuse notify.truncateCodepoint: the hand-rolled bound
                // check here inspected the INCLUDED byte (the same bug
                // shape notify already fixed) and could emit an invalid
                // UTF-8 tail into the renderer's unreachable walker.
                const plen = (std.fmt.bufPrint(&row_buf, "{s}:{d}: ", .{ pathTail(r.file), r.line }) catch continue).len;
                const tlen = @import("../notify.zig").truncateCodepoint(r.text, row_buf.len - plen);
                if (tlen == 0) continue;
                @memcpy(row_buf[plen..][0..tlen], r.text[0..tlen]);
                break :blk row_buf[0 .. plen + tlen];
            };
            drawText(&self.renderer, label, pad * 2, y + ty, self.renderer.white_brush);
        }
        // options footer (focus-style toggle indicators)
        const foot_y = list_y + @as(f32, @floatFromInt(list_cap)) * row_h + 2.0 * self.renderer.dpi_scale;
        var fbuf: [160]u8 = undefined;
        const case_txt: []const u8 = if (self.case_override == null) "Aa:auto" else if (self.case_override.?) "Aa:ON" else "aa:off";
        const word_txt: []const u8 = if (self.whole_word) "W:ON" else "w:off";
        const re_txt: []const u8 = if (self.regex_search) ".*:ON" else "re:off";
        var count_txt: [64]u8 = undefined;
        const more: []const u8 = if (self.total_matches > self.result_count) "+" else "";
        const cnt = std.fmt.bufPrint(&count_txt, "{d} results{s}", .{ self.result_count, more }) catch "";
        const foot = std.fmt.bufPrint(&fbuf, "{s}  {s}  {s}  {s}  (Alt-C/W/R · Enter jump · Esc close)", .{ cnt, case_txt, word_txt, re_txt }) catch "";
        drawText(&self.renderer, foot, pad, foot_y, self.renderer.line_no_brush);
    }

    self.renderer.popTranslate();

    // The Graphics was bound to our memory DC, which the deferred
    // surface teardown is about to destroy — release it now so it never
    // dangles.
    self.renderer.releaseGraphics();
    // Premultiplied ARGB + UpdateLayeredWindow (the platform helper also
    // normalizes the antialiased edge pixels GDI+ leaves behind).
    surf.present(255);
}

pub fn pathTail(p: []const u8) []const u8 {
    if (std.mem.lastIndexOfScalar(u8, p, '\\')) |i| return p[i + 1 ..];
    if (std.mem.lastIndexOfScalar(u8, p, '/')) |i| return p[i + 1 ..];
    return p;
}

fn snapUtf8Forward(s: []const u8, idx: usize) usize {
    var p = @min(idx, s.len);
    while (p < s.len and (s[p] & 0xC0) == 0x80) : (p += 1) {}
    return p;
}

fn nextUtf8Boundary(s: []const u8, idx: usize) usize {
    if (idx >= s.len) return s.len;
    const clen: usize = std.unicode.utf8ByteSequenceLength(s[idx]) catch 1;
    return @min(s.len, idx + clen);
}

/// Binary-search the longest UTF-8 suffix of `path` such that `"..." ++ suffix`
/// fits within `max_w` and `out` (`O(log N)` measureText calls instead of `O(N)`).
fn trimPathPrefixToFit(r: anytype, path: []const u8, max_w: f32, out: []u8) []const u8 {
    if (max_w <= 0) return "";
    if (r.measureText(path) <= max_w) return path;
    const prefix = "...";
    if (r.measureText(prefix) > max_w or out.len <= prefix.len) return "";
    const max_tail = out.len - prefix.len;
    var lo: usize = if (path.len > max_tail)
        snapUtf8Forward(path, path.len - max_tail)
    else
        nextUtf8Boundary(path, 0);
    var hi: usize = path.len;
    while (lo < hi) {
        const raw_mid = lo + (hi - lo) / 2;
        var mid = raw_mid;
        while (mid > lo and (path[mid] & 0xC0) == 0x80) : (mid -= 1) {}
        const candidate = std.fmt.bufPrint(out, "...{s}", .{path[mid..]}) catch {
            lo = @min(hi, nextUtf8Boundary(path, mid));
            continue;
        };
        if (r.measureText(candidate) <= max_w) {
            hi = mid;
        } else {
            lo = @min(hi, nextUtf8Boundary(path, mid));
        }
    }
    return std.fmt.bufPrint(out, "...{s}", .{path[hi..]}) catch "";
}

test "trimPathPrefixToFit trims ASCII and CJK paths in O(log N) measure calls" {
    const t = std.testing;
    const MockMeasurer = struct {
        calls: usize = 0,
        pub fn measureText(self: *@This(), s: []const u8) f32 {
            self.calls += 1;
            var wpx: f32 = 0;
            var i: usize = 0;
            while (i < s.len) {
                const clen: usize = std.unicode.utf8ByteSequenceLength(s[i]) catch 1;
                const end = @min(s.len, i + clen);
                wpx += if (end - i > 1) 16.0 else 8.0;
                i = end;
            }
            return wpx;
        }
    };

    var m: MockMeasurer = .{};
    var buf: [512]u8 = undefined;

    // Fits directly without ellipsis
    try t.expectEqualStrings("src/main.zig", trimPathPrefixToFit(&m, "src/main.zig", 200.0, &buf));

    // Long ASCII path (300 bytes) -> O(log N) calls instead of O(N)
    const seg = "a/b/c/d/e/f/g/h/i/j/";
    var long_path_buf: [seg.len * 15]u8 = undefined;
    for (0..15) |k| @memcpy(long_path_buf[k * seg.len ..][0..seg.len], seg);
    const long_path: []const u8 = &long_path_buf;
    m.calls = 0;
    const trimmed = trimPathPrefixToFit(&m, long_path, 80.0, &buf); // 10 ASCII chars max ("..." + 7)
    try t.expectEqualStrings(".../h/i/j/", trimmed);
    try t.expect(m.calls <= 16);

    // Multi-byte UTF-8 path never splits inside a codepoint
    m.calls = 0;
    const cjk_path = "目录甲/目录乙/中文子路径/文件";
    const cjk_trimmed = trimPathPrefixToFit(&m, cjk_path, 88.0, &buf); // "..." (24px) + "径/文件" (56px) = 80px <= 88px
    try t.expectEqualStrings("...径/文件", cjk_trimmed);
    try t.expect(std.unicode.utf8ValidateSlice(cjk_trimmed));
    try t.expect(m.measureText(cjk_trimmed) <= 88.0);
}
