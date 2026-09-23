//! Palette window lifecycle + message pump (A6 split of palette.zig):
//! create/open/close, the Win32 wndProc pair, pointer hit-testing, wheel
//! and IME plumbing. Plain fns on Palette, wired into the Palette struct
//! as decl aliases by palette.zig.

const std = @import("std");
const paint_mod = @import("../paint/primitives.zig");
const render = @import("../render.zig");
const commands_mod = @import("../commands.zig");
const commands = @import("../commands.zig");
const pal = @import("../palette.zig");
const Palette = pal.Palette;
const w = @import("../c.zig").w;
const platform = @import("../platform/mod.zig");
const input_mod = @import("../input/input.zig");
const keymap_mod = @import("../input/keymap.zig");
const field = @import("../field.zig");
const Mode = pal.Mode;
const list_cap = Palette.list_cap;
const shadow_margin = Palette.shadow_margin;

    /// Client-pixel caret of the input row. The palette is its own top-level
    /// window, so this is the point the IME composition window / candidate list
    /// must be pinned to while the user composes there (the main window's
    /// anchor has nothing to do with this window's coordinates). Same geometry
    /// as paint(): content inset + pad + prompt width + text width.
    pub fn inputCaretPos(self: *Palette) platform.Point {
        const scale = self.renderer.dpi_scale;
        const inset = self.contentInset();
        const pad = 8.0 * scale;
        const ty = (self.rowHeight() - self.renderer.line_height) / 2.0;
        const prompt = self.promptText();
        const text = self.text_buf[0..self.text_len];
        const x = inset + pad + self.renderer.measureText(prompt) +
            (if (text.len > 0) self.renderer.measureText(text) else 0.0);
        return .{
            .x = @intFromFloat(@floor(x)),
            .y = @intFromFloat(@floor(inset + pad + ty)),
        };
    }

    /// Pin the IME to this window's input row (and, on a composition start,
    /// match its font to the palette's). Same platform calls the main window
    /// uses - the palette just has its own coordinates and renderer.
    pub fn syncIme(self: *Palette) void {
        if (self.hwnd == null) return;
        const win = platform.Window{ .handle = self.hwnd };
        const p = self.inputCaretPos();
        platform.setImeCompositionPos(win, p.x, p.y);
        platform.setImeCompositionFont(win, self.renderer.imeFamily(), self.renderer.imeFontHeight());
    }

    pub fn create(self: *Palette, host: *anyopaque, allocator: std.mem.Allocator, theme: @import("../theme.zig").Theme, parent: w.HWND) !void {
        self.host = host;
        self.allocator = allocator;
        self.created = true;
        self.owner = parent;
        try self.renderer.startup();
        try self.renderer.makeResources(std.unicode.utf8ToUtf16LeStringLiteral("Consolas"), theme);

        var class_buf: [64:0]u16 = @splat(0);
        try platform.registerToolWindowClass(&class_buf, "FocusedPalette", paletteProc);

        self.hwnd = platform.createWindowEx(
            // layered: per-pixel-alpha compositing (UpdateLayeredWindow) lets the
            // palette float on a soft drop shadow above the editor; toolwindow
            // keeps it off the taskbar while staying focusable
            w.WS_EX_TOOLWINDOW | w.WS_EX_LAYERED,
            @ptrCast(&class_buf),
            @ptrCast(&class_buf),
            w.WS_POPUP,
            100,
            100,
            600,
            400,
            self.owner,
            null,
            platform.moduleHandle(),
            self, // lpParam: wndProc stores it as GWLP_USERDATA
        ) orelse return error.Win32Failed;
    }

    /// Show the palette in a mode, positioned under the owner's title bar.
    pub fn open(self: *Palette, m: Mode) void {
        if (self.hwnd == null) return;
        self.mode = m;
        self.theme_committing = false;
        self.text_len = 0;
        self.char_combiner = .{}; // don't pair surrogates across open/close cycles
        self.select_idx = 0;
        self.result_count = 0;
        self.total_matches = 0;
        self.scroll = 0;
        self.hover_idx = null;
        self.press_idx = null;
        self.tracking_leave = false;
        self.case_override = null;
        self.whole_word = false;
        self.regex_search = false;

        var ow: w.RECT = undefined;
        _ = platform.getWindowRect(self.owner, &ow);
        const scale = self.renderer.dpi_scale;
        const width: i32 = @intFromFloat(@min(@as(f32, @floatFromInt(ow.right - ow.left)) * 0.72, 760.0 * scale));
        // input row + list rows (+ options footer for search)
        const row_h = self.rowHeight();
        const list_rows: usize = switch (m) {
            .search => list_cap,
            else => @min(self.itemCount(), list_cap),
        };
        const footer_h: f32 = if (m == .search) 2.0 * scale + self.renderer.line_height else 0.0;
        const height: i32 = @intFromFloat(
            8.0 * scale + row_h + // input row (padded like list rows)
                4.0 * scale +
                @as(f32, @floatFromInt(list_rows)) * row_h +
                footer_h +
                8.0 * scale,
        );
        const x = ow.left + @divTrunc(ow.right - ow.left - width, 2);
        const y = ow.top + @as(i32, @intFromFloat(34.0 * scale));
        // the window frame also carries the shadow margin around the content
        const mrg: i32 = @intFromFloat(shadow_margin * scale);

        platform.showWindowRaw(self.hwnd, w.SW_SHOWNOACTIVATE);
        _ = platform.setWindowPos(self.hwnd, w.HWND_TOP, x - mrg, y - mrg, width + 2 * mrg, height + 2 * mrg, w.SWP_SHOWWINDOW);
        _ = platform.setFocus(self.hwnd);
        self.visible = true;
        platform.invalidateRect(self.hwnd);
        platform.updateWindowRaw(self.hwnd);
        if (m == .themes) self.previewSelected();
    }

    pub fn close(self: *Palette, focus_owner: bool) void {
        self.visible = false;
        if (self.hwnd != null) platform.showWindowRaw(self.hwnd, w.SW_HIDE);
        // Leaving the theme list without committing (Esc / focus loss) must put
        // the pre-open theme back; self.commit() sets self.theme_committing first.
        if (self.mode == .themes and !self.theme_committing) {
            if (self.on_theme_cancel) |cb| cb(self.host);
        }
        self.theme_committing = false;
        if (self.on_close) |cb| cb(self.host);
        // Restore input robustly: hiding the focused popup can leave the
        // thread's focus NULL (all input dead). Give focus back to the owner
        // whenever it ended up nowhere, and on explicit closes also re-assert
        // window activation (the hide may have moved it elsewhere).
        if (self.owner != null) {
            const focus_now = platform.getFocus();
            if (focus_owner or focus_now == null or focus_now == self.hwnd) {
                _ = platform.setForegroundWindow(self.owner);
                _ = platform.setFocus(self.owner);
            }
        }
    }

    /// Drain this window's frame table through the palette key table. Returns
    /// true when something was consumed (the Alt fall-through needs to know).
    pub fn drainInput(self: *Palette) bool {
        var consumed = false;
        while (self.input.next()) |ev| {
            // Ctrl+V and character input are deliberately NOT in the table:
            // the palette owns typing (focus's search dialog does the same).
            if (ev.kind == .keyboard and ev.pressed and ev.mods.ctrl and ev.key == input_mod.KeyCode.fromAscii('V')) {
                self.paste();
                consumed = true;
                continue;
            }
            const d = self.keymap.mapEventToAction(.palette, ev);
            const action = d.action orelse continue;
            if (self.applyAction(action)) consumed = true;
        }
        return consumed;
    }

    pub fn invalidate(self: *Palette) void {
        if (self.hwnd != null) platform.invalidateRect(self.hwnd);
    }

    /// The search-option toggles as a direct call (P4): the main window used to
    /// post a synthetic WM_SYSKEYDOWN to this window, which re-entered the
    /// message loop for what is a plain state change on the same thread.
    pub fn toggleSearchOption(self: *Palette, which: enum { case_sensitive, whole_word, regex }) void {
        switch (which) {
            .case_sensitive => {
                self.case_override = !self.effectiveCaseSensitive();
                self.rerunSearch();
            },
            .whole_word => {
                self.whole_word = !self.whole_word;
                self.rerunSearch();
            },
            .regex => {
                self.regex_search = !self.regex_search;
                self.rerunSearch();
            },
        }
    }

    /// Client size in pixels (the popup draws in its own client space).
    pub fn clientSize(self: *Palette) ?struct { w: i32, h: i32 } {
        const r = platform.clientRectPx(self.hwnd) orelse return null;
        return .{ .w = r.right - r.left, .h = r.bottom - r.top };
    }

    /// Row index under client point (x, y), or null outside the list area.
    /// Mirrors self.paint(): client coords include the shadow margin around the
    /// content panel; the list starts below the input row.
    pub fn rowAt(self: *Palette, x: i32, y: i32) ?usize {
        if (self.hwnd == null) return null;
        const size = self.clientSize() orelse return null;
        const rect = struct { right: i32 }{ .right = size.w };
        const scale = self.renderer.dpi_scale;
        const inset = self.contentInset();
        const row_h = self.rowHeight();
        if (row_h <= 0) return null;
        const list_y = 8.0 * scale + row_h + 4.0 * scale; // content-relative
        const fx = @as(f32, @floatFromInt(x)) - inset;
        if (fx < 0 or fx >= @as(f32, @floatFromInt(rect.right)) - 2.0 * inset) return null;
        const fy = @as(f32, @floatFromInt(y)) - inset - list_y;
        if (fy < 0) return null;
        const row: usize = @intFromFloat(fy / row_h);
        if (row >= list_cap) return null;
        const idx = self.scroll + row;
        if (idx >= self.matchCount()) return null;
        return idx;
    }

    /// Recompute the hovered row from the last known mouse position (also after
    /// the list scrolls under a stationary cursor).
    pub fn updateHoverFromY(self: *Palette) void {
        // TrackMouseEvent is not needed for hover-within-window, only for leave;
        // WM_MOUSELEAVE is armed lazily here.
        if (!self.tracking_leave) {
            var tme = w.TRACKMOUSEEVENT{
                .cbSize = @sizeOf(w.TRACKMOUSEEVENT),
                .dwFlags = w.TME_LEAVE,
                .hwndTrack = self.hwnd,
                .dwHoverTime = 0,
            };
            if (platform.trackMouseEvent(&tme) != 0) self.tracking_leave = true;
        }
        const new_hover = self.rowAt(self.last_mouse_x, self.last_mouse_y);
        if (new_hover != self.hover_idx) {
            self.hover_idx = new_hover;
            if (self.hwnd != null) platform.invalidateRect(self.hwnd);
        }
    }

    /// focus: wheel scrolls the list window (3 rows per notch), selection stays.
    pub fn wheelScroll(self: *Palette, delta: i16) void {
        const count = self.matchCount();
        const max_scroll = if (count > list_cap) count - list_cap else 0;
        const notches: i32 = @divTrunc(@as(i32, delta), 40); // 120 per click -> 3 rows
        if (notches >= 0) {
            self.scroll = self.scroll -| @as(usize, @intCast(notches)); // wheel up
        } else {
            self.scroll += @intCast(-notches); // wheel down
        }
        if (self.scroll > max_scroll) self.scroll = max_scroll;
        if (self.hwnd != null) platform.invalidateRect(self.hwnd);
    }

    /// Winapi trampoline: recover the Palette from GWLP_USERDATA (stored during
    /// WM_NCCREATE from the CreateWindowExW lpParam), then dispatch to the
    /// method. Messages that arrive before NCCREATE have nothing to touch.
    pub fn paletteProc(h: w.HWND, msg: u32, wparam: w.WPARAM, lparam: w.LPARAM) callconv(.winapi) w.LRESULT {
        if (msg == w.WM_NCCREATE) {
            const cs: *const w.CREATESTRUCTW = @ptrFromInt(@as(usize, @intCast(lparam)));
            platform.setWindowLongPtr(h, w.GWLP_USERDATA, @intCast(@intFromPtr(cs.lpCreateParams)));
        }
        const raw = platform.getWindowLongPtr(h, w.GWLP_USERDATA);
        if (raw == 0) return platform.defaultProc(h, msg, wparam, lparam);
        const self: *Palette = @ptrFromInt(@as(usize, @intCast(raw)));
        return self.proc(h, msg, wparam, lparam);
    }

    pub fn proc(self: *Palette, h: w.HWND, msg: u32, wparam: w.WPARAM, lparam: w.LPARAM) w.LRESULT {
        switch (msg) {
            w.WM_ERASEBKGND => return 1,
            w.WM_KILLFOCUS => {
                if (self.visible) self.close(false);
                return 0;
            },
            w.WM_MOUSEMOVE => {
                // hover highlight (focus draws LIST_CURSOR_LITE under the cursor)
                self.last_mouse_x = @as(i16, @bitCast(@as(u16, @intCast(lparam & 0xFFFF))));
                self.last_mouse_y = @as(i16, @bitCast(@as(u16, @intCast((lparam >> 16) & 0xFFFF))));
                self.updateHoverFromY();
                return 0;
            },
            w.WM_MOUSEWHEEL => {
                // focus: wheel scrolls the list window, selection stays.
                const raw: u16 = @intCast((wparam >> 16) & 0xFFFF);
                const delta: i16 = @bitCast(raw);
                self.wheelScroll(delta);
                self.updateHoverFromY();
                return 0;
            },
            w.WM_LBUTTONDOWN => {
                // focus: press selects the row under the cursor.
                const mx: i32 = @as(i16, @bitCast(@as(u16, @intCast(lparam & 0xFFFF))));
                const my: i32 = @as(i16, @bitCast(@as(u16, @intCast((lparam >> 16) & 0xFFFF))));
                self.last_mouse_x = mx;
                self.last_mouse_y = my;
                if (self.rowAt(mx, my)) |row| {
                    self.press_idx = row;
                    if (self.select_idx != row) {
                        self.select_idx = row;
                        self.clampScroll();
                        if (self.mode == .themes) self.previewSelected();
                    }
                    _ = platform.setCapture(h);
                    if (self.hwnd != null) platform.invalidateRect(h);
                }
                return 0;
            },
            w.WM_LBUTTONUP => {
                // focus: releasing over the SAME row commits it.
                const mx: i32 = @as(i16, @bitCast(@as(u16, @intCast(lparam & 0xFFFF))));
                const my: i32 = @as(i16, @bitCast(@as(u16, @intCast((lparam >> 16) & 0xFFFF))));
                _ = platform.releaseCapture();
                if (self.press_idx != null) {
                    const pressed = self.press_idx;
                    self.press_idx = null;
                    if (self.rowAt(mx, my)) |row| {
                        if (row == pressed) {
                            if (self.select_idx != row) self.select_idx = row;
                            self.commit();
                            return 0;
                        }
                    }
                    if (self.hwnd != null) platform.invalidateRect(h);
                }
                return 0;
            },
            w.WM_MOUSELEAVE => {
                self.tracking_leave = false; // re-arm on the next move inside
                if (self.hover_idx != null) {
                    self.hover_idx = null;
                    if (self.hwnd != null) platform.invalidateRect(h);
                }
                return 0;
            },
            w.WM_CHAR => {
                const cp: u16 = @intCast(wparam & 0xFFFF);
                if (cp >= 0x20 and cp != 0x7F) {
                    var b: [4]u8 = undefined;
                    // Combine surrogate pairs; invalid codepoints become U+FFFD
                    // instead of being silently dropped.
                    const s = self.char_combiner.feed(cp, &b) orelse return 0;
                    // field.insert: whole-code-point accept-or-reject, the
                    // same capacity guard as the overlay fields (the old
                    // text_len+4 precheck diverged at the edge and silently
                    // dropped).
                    if (s.len > 0 and field.insert(&self.text_buf, &self.text_len, s)) {
                        self.select_idx = 0;
                        if (self.mode == .search) {
                            self.rerunSearch(); // live
                        } else {
                            platform.invalidateRect(h);
                            if (self.mode == .themes) self.previewSelected();
                        }
                    }
                }
                return 0;
            },

            w.WM_KEYDOWN, w.WM_SYSKEYDOWN => {
                // P4: keys go through the event layer's palette scope table
                // (input.collect -> mapEventToAction(.palette) -> apply).
                // Ctrl+V goes through field.pasteBytes; WM_CHAR routes through field.insert; an
                // unconsumed Alt combination still reaches DefWindowProc.
                self.input.beginFrame();
                self.input.collect(msg, wparam, lparam);
                const consumed = self.drainInput();
                if (msg == w.WM_SYSKEYDOWN and !consumed) return platform.defaultProc(h, msg, wparam, lparam);
                return 0;
            },
            // Driver-only synthetic key (FOCUSZ_TEST_INPUT=1): the palette
            // window has its own input table, so it needs the same hook the
            // main window has (wparam = vk, lparam = modifier bits).
            w.WM_APP + 0x51 => {
                // The palette proc runs "message == frame" (collect + drain in
                // one step, see the WM_KEYDOWN case), so the synthetic key has
                // to be drained right here as well.
                if (platform.testInputEnabled()) {
                    const bits: usize = @intCast(lparam);
                    self.input.beginFrame();
                    self.input.collectSyntheticKey(@intCast(wparam), .{
                        .ctrl = (bits & 1) != 0,
                        .shift = (bits & 2) != 0,
                        .alt = (bits & 4) != 0,
                    });
                    _ = self.drainInput();
                }
                return 0;
            },
            // ---- IME composition/candidate window anchoring ----
            // This window has its own input row, so the composition window and
            // the candidate list are pinned HERE (user report: "the palette and
            // the other widgets can be typed into but still show the same
            // problem"). The messages are not consumed: they still fall through
            // to DefWindowProc at the bottom, exactly like the main window.
            w.WM_IME_STARTCOMPOSITION, w.WM_IME_COMPOSITION, w.WM_IME_ENDCOMPOSITION => {
                if (msg != w.WM_IME_ENDCOMPOSITION) self.syncIme();
            },
            w.WM_PAINT => {
                var ps = platform.beginPaintRaw(h);
                defer platform.endPaintRaw(h, &ps);
                self.paint(ps.hdc);
                return 0;
            },
            else => {},
        }
        return platform.defaultProc(h, msg, wparam, lparam);
    }

