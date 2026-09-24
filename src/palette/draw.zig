//! Palette painting + geometry (A6 split of palette.zig): the GDI+ list/
//! input/footer painter and its row metrics. Plain fns on Palette, wired
//! into the Palette struct as decl aliases by palette.zig.

const std = @import("std");
const commands = @import("../commands.zig");
const pal = @import("../palette.zig");
const Palette = pal.Palette;
const w = @import("../c.zig").w;
const platform = @import("../platform/mod.zig");
const paint_mod = @import("../paint/primitives.zig");
const shadow_margin = Palette.shadow_margin;
const shadow_steps = Palette.shadow_steps;
const shadow_peak_alpha = Palette.shadow_peak_alpha;
const content_radius = Palette.content_radius;
const max_results = pal.max_results;
const list_cap = Palette.list_cap;

    /// Prompt of the input row (paint draws it, inputCaretPos measures it):
    /// one table, so the caret the IME follows is the caret that is painted.
    pub fn promptText(self: *const Palette) []const u8 {
        return switch (self.mode) {
            .commands => "\u{276F} ",
            .files => "Open: ",
            .search => "Search: ",
            .projects => "Project: ",
            .themes => "Theme: ",
            .languages => "Language: ",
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

        // 32bpp top-down DIB: the surface UpdateLayeredWindow composites with
        // per-pixel alpha — the shadow margin stays transparent, the content
        // panel is opaque. The platform owns the GDI objects and the
        // premultiplied blit (same surface as the notify popup).
        var surf = platform.LayeredSurface.create(self.hwnd, hdc, wpx, hpx) orelse return;
        defer surf.destroy();

        self.renderer.createForHdc(surf.mem) catch return;
        const scale = self.renderer.dpi_scale;
        const lh = self.renderer.line_height;
        const row_h = self.rowHeight();
        const ty = (row_h - lh) / 2.0; // vertical text inset inside a row
        const pad = 8.0 * scale;
        const inset = self.contentInset();
        const cw = @as(f32, @floatFromInt(wpx)) - 2.0 * inset;
        const ch = @as(f32, @floatFromInt(hpx)) - 2.0 * inset;
        if (cw <= 0 or ch <= 0) return;

        // Soft drop shadow: stacked low-alpha rounded rects expanding from the
        // content edge out to the margin (GDI+ has no blur, so focus's shader
        // softness is approximated by per-band alpha accumulating toward the
        // edge — a contact-shadow falloff).
        var band: usize = 0;
        while (band < shadow_steps) : (band += 1) {
            const t = @as(f32, @floatFromInt(band + 1)) / @as(f32, @floatFromInt(shadow_steps));
            const spread = inset * (1.0 - t);
            const alpha: u32 = @intFromFloat(@as(f32, @floatFromInt(shadow_peak_alpha)) * t * t);
            paint_mod.drawRoundedRect(&self.renderer, inset - spread, inset - spread, cw + 2.0 * spread, ch + 2.0 * spread, content_radius * scale + spread, alpha << 24); // black
        }

        // Follow the active theme: live preview of a light theme must not leave
        // dark text on a hard-coded dark palette background.
        paint_mod.drawRoundedRect(&self.renderer, inset, inset, cw, ch, content_radius * scale, self.renderer.theme_bg);

        // Everything below draws in CONTENT coordinates.
        self.renderer.pushTranslate(inset, inset);

        // input row
        const prompt: []const u8 = self.promptText();
        // Input row: prompt + text + block caret via the shared primitive
        // (same geometry: caret flush with the text origin, full line height).
        paint_mod.drawTextInput(&self.renderer, pad, pad + ty, prompt, self.renderer.line_no_brush, self.text_buf[0..self.text_len], self.renderer.white_brush, 2.0 * self.renderer.dpi_scale, self.renderer.cursor_brush);

        // list
        const list_y = pad + row_h + 4.0 * self.renderer.dpi_scale;
        if (self.mode == .commands) {
            var list: [max_results]commands.Command = undefined;
            const n = self.filteredCommands(&list);
            var drawn: usize = 0;
            while (drawn < list_cap and self.scroll + drawn < n) : (drawn += 1) {
                const i = self.scroll + drawn;
                const y = list_y + @as(f32, @floatFromInt(drawn)) * row_h;
                if (i == self.select_idx) {
                    paint_mod.drawRect(&self.renderer, 0, y, cw, row_h, self.renderer.selection_brush);
                } else if (self.hover_idx == i) {
                    paint_mod.drawRect(&self.renderer, 0, y, cw, row_h, self.renderer.list_hover_brush);
                }
                paint_mod.drawText(&self.renderer, list[i].name, pad * 2, y + ty, self.renderer.white_brush);
                const hk = list[i].hotkey;
                const hw = self.renderer.measureText(hk);
                paint_mod.drawText(&self.renderer, hk, cw - hw - pad, y + ty, self.renderer.line_no_brush);
            }
        } else if (self.mode == .themes or self.mode == .languages) {
            const is_theme = self.mode == .themes;
            var i: usize = self.scroll;
            var drawn: usize = 0;
            while (drawn < list_cap) : ({
                i += 1;
                drawn += 1;
            }) {
                const entry: ?[]const u8 = if (is_theme) self.nthTheme(i) else self.nthLanguage(i);
                const e = entry orelse break;
                const shown = if (is_theme) pathTail(e) else e;
                const y = list_y + @as(f32, @floatFromInt(drawn)) * row_h;
                if (i == self.select_idx) {
                    paint_mod.drawRect(&self.renderer, 0, y, cw, row_h, self.renderer.selection_brush);
                } else if (self.hover_idx == i) {
                    paint_mod.drawRect(&self.renderer, 0, y, cw, row_h, self.renderer.list_hover_brush);
                }
                paint_mod.drawText(&self.renderer, shown, pad * 2, y + ty, self.renderer.white_brush);
            }
        } else if (self.mode == .files) {
            var list: [max_results][]const u8 = undefined;
            const n = self.filteredFiles(&list);
            var drawn: usize = 0;
            while (drawn < list_cap and self.scroll + drawn < n) : (drawn += 1) {
                const i = self.scroll + drawn;
                const y = list_y + @as(f32, @floatFromInt(drawn)) * row_h;
                if (i == self.select_idx) {
                    paint_mod.drawRect(&self.renderer, 0, y, cw, row_h, self.renderer.selection_brush);
                } else if (self.hover_idx == i) {
                    paint_mod.drawRect(&self.renderer, 0, y, cw, row_h, self.renderer.list_hover_brush);
                }
                paint_mod.drawText(&self.renderer, pathTail(list[i]), pad * 2, y + ty, self.renderer.white_brush);
            }
        } else if (self.mode == .projects) {
            var i: usize = self.scroll;
            var drawn: usize = 0;
            while (drawn < list_cap and i < self.project_list.len) : ({
                i += 1;
                drawn += 1;
            }) {
                const y = list_y + @as(f32, @floatFromInt(drawn)) * row_h;
                if (i == self.select_idx) {
                    paint_mod.drawRect(&self.renderer, 0, y, cw, row_h, self.renderer.selection_brush);
                } else if (self.hover_idx == i) {
                    paint_mod.drawRect(&self.renderer, 0, y, cw, row_h, self.renderer.list_hover_brush);
                }
                paint_mod.drawText(&self.renderer, pathTail(self.project_list[i]), pad * 2, y + ty, self.renderer.white_brush);
            }
        } else {
            // search self.results with a scrolling window
            var i: usize = 0;
            while (i < list_cap and self.scroll + i < self.result_count) : (i += 1) {
                const idx = self.scroll + i;
                const y = list_y + @as(f32, @floatFromInt(i)) * row_h;
                if (idx == self.select_idx) {
                    paint_mod.drawRect(&self.renderer, 0, y, cw, row_h, self.renderer.selection_brush);
                } else if (self.hover_idx == idx) {
                    paint_mod.drawRect(&self.renderer, 0, y, cw, row_h, self.renderer.list_hover_brush);
                }
                // 512 = the arenaPut text cap (160) + a long basename + line
                // digits; the old 96-byte buffer made every long hit row print
                // NOTHING (its highlight rect was already drawn) — silently
                // dropped results (re-review #palette label).
                var num: [512]u8 = undefined;
                const r = self.results[idx];
                // Overflow fallback (fixes-recheck P3: 兑现 the promised
                // truncation): clip r.text on a code-point boundary instead
                // of dropping the whole row's text.
                const label = std.fmt.bufPrint(&num, "{s}:{d}: {s}", .{ pathTail(r.file), r.line, r.text }) catch blk: {
                    // Reuse notify.truncateCodepoint: the hand-rolled bound
                    // check here inspected the INCLUDED byte (the same bug
                    // shape notify already fixed) and could emit an invalid
                    // UTF-8 tail into the renderer's unreachable walker.
                    const plen = (std.fmt.bufPrint(&num, "{s}:{d}: ", .{ pathTail(r.file), r.line }) catch continue).len;
                    const tlen = @import("../notify.zig").truncateCodepoint(r.text, num.len - plen);
                    if (tlen == 0) continue;
                    @memcpy(num[plen..][0..tlen], r.text[0..tlen]);
                    break :blk num[0..plen + tlen];
                };
                paint_mod.drawText(&self.renderer, label, pad * 2, y + ty, self.renderer.white_brush);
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
            paint_mod.drawText(&self.renderer, foot, pad, foot_y, self.renderer.line_no_brush);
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

