// Pixel/backend render tests, moved out of main.zig in P5. This file is the
// root of "zig build test-render".
//
// These tests drive the real paint path against offscreen DCs and read the
// pixels back, so this is the one place outside src/render*/src/platform that
// may touch raw GDI/GDI+ objects directly - see the src/test_render.zig
// exception in tools/check_layers.ps1.

const std = @import("std");
const repeatBytes = @import("test_support.zig").repeatBytes;
const platform = @import("platform/mod.zig");
const render = @import("render.zig");
const Buffer = @import("buffer.zig").Buffer;
const Editor = @import("editor.zig").Editor;
const file_io = @import("file_io.zig");
const commands = @import("commands.zig");
const palette = @import("palette.zig");
const theme = @import("theme.zig");
const highlight = @import("highlight.zig");
const w = @import("c.zig").w;
const app_mod = @import("app.zig");
const wchar = @import("wchar.zig");
const BufferSlot = app_mod.BufferSlot;
const App = app_mod.App;
const Pane = app_mod.Pane;
const activatePane = @import("editor_manager.zig").activatePane;
const afterEdit = @import("editor_manager.zig").afterEdit;
const destroyBackBuffer = @import("paint.zig").destroyBackBuffer;
const drawPaneBody = @import("paint.zig").drawPaneBody;
// Caret client geometry (the IME anchor) - see the caret-position tests below.
const caretClientPos = @import("paint.zig").caretClientPos;
const caretRowOffset = @import("paint.zig").caretRowOffset;
const syncImePos = @import("paint.zig").syncImePos; // IME anchor push (cached)
const ensureBackBuffer = @import("paint.zig").ensureBackBuffer;
const replaceAll = @import("overlay.zig").replaceAll;
const actions = @import("actions.zig");
const widgets = @import("widgets/mod.zig");
const openOverlay = @import("overlay.zig").openOverlay;
const overlayPaste = @import("overlay.zig").overlayPaste;
const paint = @import("paint.zig").paint;
const paintFullFrame = @import("paint.zig").paintFullFrame;
const scrollStepPaint = @import("paint.zig").scrollStepPaint;
const scrollbarOnlyPaint = @import("paint.zig").scrollbarOnlyPaint;
const splitPane = @import("editor_manager.zig").splitPane;
const stripCrlf = @import("editor_manager.zig").stripCrlf;
const updateTitle = @import("editor_manager.zig").updateTitle;
const viewport = @import("viewport.zig");
// The REAL focus-loss handler the window proc runs (main.zig WM_KILLFOCUS):
// the regression test below drives it instead of a hand-rolled stand-in.
const onKillFocus = @import("main.zig").onKillFocus;
const paneRect = viewport.paneRect;
const maxScrollPx = viewport.maxScrollPx;
const syncScrollPx = viewport.syncScrollPx;
const startScrollTween = viewport.startScrollTween;
const updateScrollTween = viewport.updateScrollTween;
const activePaneYOff = viewport.activePaneYOff;
const gutterWidth = viewport.gutterWidth;
const padLeft = viewport.padLeft;
const padTop = viewport.padTop;
const lineHeight = viewport.lineHeight;
const titleBarH = viewport.titleBarH;
const statusBarHeight = viewport.statusBarHeight;
const visibleRows = viewport.visibleRows;
const ensureCursorVisible = viewport.ensureCursorVisible;
const clampScroll = viewport.clampScroll;
const qpcNow = viewport.qpcNow;

test "scroll frames match a clean repaint at fractional positions in both directions" {
    const alloc = std.testing.allocator;
    var app_local: App = .{};
    app_local.allocator = alloc;
    const a: *App = &app_local;
    defer {
        app_local.clipboard_meta.deinit(alloc);
        app_local.workspace.buffer = undefined;
        app_local.workspace.editor = undefined;
    }
    var buffer = try Buffer.init(alloc, repeatBytes("const value = 123; // scrolling text and highlights\n\n", 40));
    defer buffer.deinit();
    var editor = Editor.init(alloc, &buffer);
    defer editor.deinit();
    app_local.workspace.buffer = &buffer;
    app_local.workspace.editor = &editor;
    // Keep selection and scrollbar visible without depending on blink time.
    editor.setSingleSelection(0, 80);
    app_local.viewport.sb_dragging = true;
    defer app_local.viewport.sb_dragging = false;
    app_local.window.client_w = 480;
    app_local.window.client_h = 320;
    const dc = platform.getDC(null);
    defer platform.releaseDC(null, dc);
    try std.testing.expect(ensureBackBuffer(a, dc, app_local.window.client_w, app_local.window.client_h));
    defer destroyBackBuffer(
        a,
    );
    try app_local.renderer.startup();
    app_local.renderer.tryUpgradeToD2d();
    defer app_local.renderer.shutdown();
    try app_local.renderer.beginBackFrame();
    try app_local.renderer.createMeasureContext(dc);
    try app_local.renderer.makeResources(std.unicode.utf8ToUtf16LeStringLiteral("Cascadia Mono"), app_local.theme);
    app_local.viewport.char_advance = app_local.renderer.measureText("0");
    const r = paneRect(a, 0);
    app_local.layout.draw_x0 = r.x;
    app_local.layout.draw_y0 = r.y;
    app_local.layout.draw_w = r.w;
    app_local.layout.draw_h = r.h;

    const Snapshot = struct {
        fn read(ma: std.mem.Allocator, app: *App) ![]u32 {
            app.renderer.flushGraphics();
            platform.gdiFlush();
            return app.renderer.readbackPixels(ma);
        }
        fn full(app: *App) !void {
            try app.renderer.beginBackFrame();
            app.renderer.beginFrame();
            app.renderer.clear(app.theme.background);
            app.renderer.fillRect(0, 0, @floatFromInt(app.window.client_w), titleBarH(), app.renderer.overlay_bg_brush);
            app.renderer.fillRect(
                0,
                @as(f32, @floatFromInt(app.window.client_h)) - statusBarHeight(app),
                @floatFromInt(app.window.client_w),
                statusBarHeight(app),
                app.renderer.overlay_bg_brush,
            );
            app.workspace.editor.viewport.scroll_yoff = activePaneYOff(app);
            drawPaneBody(app, true);
            app.painter.last_painted_px = app.workspace.editor.viewport.scroll_px;
        }
    };

    const positions = [_]f32{ 0.4, 0.8, 1.2, 8.7, 20.3, 41.8, 60.2, 40.6, 19.1, 2.7, 0.0 };
    var panes = [_]Pane{
        .{ .editor_idx = 0 },
        .{ .editor_idx = 1 },
    };
    defer {
        app_local.layout.panes = .empty;
        app_local.layout.active_pane = 0;
        app_local.layout.two_vertical = false;
        app_local.layout.line_wrap = false;
    }
    // Single pane, both horizontal/vertical split sides, and wrapped text.
    for (0..12) |scenario| {
        const layout = scenario % 6;
        const size_delta: i32 = @intCast(scenario / 6);
        app_local.window.client_w = 480 + size_delta;
        app_local.window.client_h = 320 + size_delta;
        if (app_local.window.client_w != app_local.renderer.backSize().w or app_local.window.client_h != app_local.renderer.backSize().h) {
            if (app_local.renderer.graphics) |graphics| _ = render.gdip.GdipDeleteGraphics(graphics);
            app_local.renderer.graphics = null;
            try std.testing.expect(ensureBackBuffer(a, dc, app_local.window.client_w, app_local.window.client_h));
        }
        app_local.layout.panes.items = if (layout > 0 and layout < 5) &panes else &.{};
        app_local.layout.active_pane = if (layout == 2 or layout == 4) 1 else 0;
        app_local.layout.two_vertical = layout == 3 or layout == 4;
        app_local.layout.line_wrap = layout == 5;
        const area = paneRect(a, app_local.layout.active_pane);
        app_local.layout.draw_x0 = area.x;
        app_local.layout.draw_y0 = area.y;
        app_local.layout.draw_w = area.w;
        app_local.layout.draw_h = area.h;
        app_local.workspace.editor.viewport.scroll_px = 0;
        app_local.workspace.editor.viewport.scroll_line = 0;
        // Warm number/text strips so cache-miss rasterization differences
        // do not obscure framebuffer history or alpha accumulation bugs.
        for (0..8) |_| try Snapshot.full(a);
        for (positions, 0..) |px, frame| {
            app_local.workspace.editor.viewport.scroll_px = 0;
            app_local.workspace.editor.viewport.scroll_line = 0;
            try Snapshot.full(a);
            // Replay a continuous sequence without clearing between frames.
            app_local.viewport.sb_dragging = true;
            for (positions[0 .. frame + 1]) |step_px| {
                app_local.workspace.editor.viewport.scroll_px = step_px;
                app_local.workspace.editor.viewport.scroll_line = @intFromFloat(@floor(step_px / lineHeight(
                    a,
                )));
                if (!scrollStepPaint(
                    a,
                )) try Snapshot.full(a);
            }
            // Repeated overdraw and the final fade-to-zero frame must both
            // restore the text/highlights below the translucent scrollbar.
            app_local.viewport.sb_dragging = frame % 2 == 0;
            for (0..3) |_| {
                if (!scrollbarOnlyPaint(
                    a,
                )) try Snapshot.full(a);
            }
            const actual = try Snapshot.read(alloc, a);
            defer alloc.free(actual);
            try Snapshot.full(a);
            const expected = try Snapshot.read(alloc, a);
            defer alloc.free(expected);
            var differences: usize = 0;
            for (actual, expected) |pa, pe| {
                if (pa != pe) differences += 1;
            }
            if (differences > 0) {
                // Report the region: a whole-frame spread points at paint state,
                // a single band at the incremental path's geometry.
                const bw3: usize = @intCast(app_local.renderer.backSize().w);
                var minx: usize = 1 << 30;
                var miny: usize = 1 << 30;
                var maxx: usize = 0;
                var maxy: usize = 0;
                for (actual, 0..) |pa, idx3| {
                    if (pa == expected[idx3]) continue;
                    const xx = idx3 % bw3;
                    const yy = idx3 / bw3;
                    if (xx < minx) minx = xx;
                    if (xx > maxx) maxx = xx;
                    if (yy < miny) miny = yy;
                    if (yy > maxy) maxy = yy;
                }
                std.debug.print("scenario={d}, scroll px={d:.1}: {d} px differ, bbox x[{d}..{d}] y[{d}..{d}]\n", .{ scenario, px, differences, minx, maxx, miny, maxy });
            }
            try std.testing.expectEqual(@as(usize, 0), differences);
        }
    }
}

test "tween shift frames (whole-pixel BitBlt fast path) match a clean repaint" {
    // The scroll fast path shifts the back buffer and redraws only the
    // exposed band + scrollbar column; its output must be pixel-identical
    // to a full recompose at the same position.
    const alloc = std.testing.allocator;
    var app_local: App = .{};
    app_local.allocator = alloc;
    const a: *App = &app_local;
    defer {
        app_local.clipboard_meta.deinit(alloc);
        app_local.workspace.buffer = undefined;
        app_local.workspace.editor = undefined;
    }
    var buffer = try Buffer.init(alloc, repeatBytes("const value = 123; // scrolling text and highlights\n\n", 60));
    defer buffer.deinit();
    var editor = Editor.init(alloc, &buffer);
    defer editor.deinit();
    app_local.workspace.buffer = &buffer;
    app_local.workspace.editor = &editor;
    editor.setSingleSelection(0, 80);
    app_local.viewport.sb_dragging = true; // scrollbar visible deterministically
    app_local.window.show_line_numbers = false; // ISOLATE: gutter digits off
    defer app_local.viewport.sb_dragging = false;
    app_local.window.client_w = 480;
    app_local.window.client_h = 320;
    const dc = platform.getDC(null);
    defer platform.releaseDC(null, dc);
    try std.testing.expect(ensureBackBuffer(a, dc, app_local.window.client_w, app_local.window.client_h));
    defer destroyBackBuffer(a);
    try app_local.renderer.startup();
    app_local.renderer.tryUpgradeToD2d();
    defer app_local.renderer.shutdown();
    try app_local.renderer.beginBackFrame();
    try app_local.renderer.createMeasureContext(dc);
    try app_local.renderer.makeResources(std.unicode.utf8ToUtf16LeStringLiteral("Cascadia Mono"), app_local.theme);
    app_local.viewport.char_advance = app_local.renderer.measureText("0");
    const r = paneRect(a, 0);
    app_local.layout.draw_x0 = r.x;
    app_local.layout.draw_y0 = r.y;
    app_local.layout.draw_w = r.w;
    app_local.layout.draw_h = r.h;

    const Snapshot2 = struct {
        fn read(ma: std.mem.Allocator, app: *App) ![]u32 {
            app.renderer.flushGraphics();
            platform.gdiFlush();
            return app.renderer.readbackPixels(ma);
        }
        fn full(app: *App) !void {
            try app.renderer.beginBackFrame();
            app.renderer.beginFrame();
            app.renderer.clear(app.theme.background);
            app.renderer.fillRect(0, 0, @floatFromInt(app.window.client_w), titleBarH(), app.renderer.overlay_bg_brush);
            app.renderer.fillRect(
                0,
                @as(f32, @floatFromInt(app.window.client_h)) - statusBarHeight(app),
                @floatFromInt(app.window.client_w),
                statusBarHeight(app),
                app.renderer.overlay_bg_brush,
            );
            app.workspace.editor.viewport.scroll_yoff = activePaneYOff(app);
            drawPaneBody(app, true);
            app.painter.last_painted_px = app.workspace.editor.viewport.scroll_px;
        }
    };

    // Whole-pixel deltas in both directions, wrap on and off. Each frame:
    // paint a clean baseline at `prev`, then advance to `px` through the
    // shift fast path and compare against a clean render at `px`.
    const lh = lineHeight(a);
    const steps = [_]f32{ 3, 5, 11, 26, 41, 68, 95, 60, 33, 12, 4, 0 };
    for ([_]bool{ false, true }) |wrap_mode| {
        app_local.layout.line_wrap = wrap_mode;
        app_local.painter.strip_salt +%= 1; // wrap strips never share keys
        var prev: f32 = 0;
        for (steps) |px| {
            const from = @as(i64, @intFromFloat(prev));
            const to = @as(i64, @intFromFloat(@round(px * lh * 0.25)));
            const target: f32 = @floatFromInt(to);
            app_local.window.last_input_tick = platform.nowTicks(); // caret deterministically on
            // baseline frame at `from`
            app_local.workspace.editor.viewport.scroll_px = @floatFromInt(from);
            app_local.workspace.editor.viewport.scroll_line = @intFromFloat(@floor(app_local.workspace.editor.viewport.scroll_px / lh));
            app_local.workspace.editor.viewport.scroll_yoff = 0;
            try Snapshot2.full(a);
            // tween frame at `target` through the fast path
            app_local.painter.scroll_frame_clean = true;
            app_local.workspace.editor.viewport.scroll_px = target;
            app_local.workspace.editor.viewport.scroll_line = @intFromFloat(@floor(target / lh));
            app_local.workspace.editor.viewport.scroll_yoff = activePaneYOff(a);
            const took_fast = scrollStepPaint(a);
            const actual = try Snapshot2.read(alloc, a);
            defer alloc.free(actual);
            try Snapshot2.full(a);
            const expected = try Snapshot2.read(alloc, a);
            defer alloc.free(expected);
            var differences: usize = 0;
            var minx: usize = 1 << 30;
            var miny: usize = 1 << 30;
            var maxx: usize = 0;
            var maxy: usize = 0;
            const bw2: usize = @intCast(app_local.renderer.backSize().w);
            for (actual, 0..) |pa, idx| {
                if (pa != expected[idx]) {
                    differences += 1;
                    const dx = idx % bw2;
                    const dy = idx / bw2;
                    if (dx < minx) minx = dx;
                    if (dx > maxx) maxx = dx;
                    if (dy < miny) miny = dy;
                    if (dy > maxy) maxy = dy;
                }
            }
            if (differences > 0) {
                std.debug.print("wrap={} from={d} to={d} fast={}: {d} px differ bbox x[{d}..{d}] y[{d}..{d}]\n", .{ wrap_mode, from, to, took_fast, differences, minx, maxx, miny, maxy });
                var shown: usize = 0;
                for (actual, 0..) |pa, idx| {
                    if (pa != expected[idx] and shown < 6) {
                        shown += 1;
                        std.debug.print("  ({d},{d}): got {x:0>6} want {x:0>6}\n", .{ idx % bw2, idx / bw2, pa, expected[idx] });
                    }
                }
            }
            try std.testing.expectEqual(@as(usize, 0), differences);
            prev = target;
        }
    }
}

test "gdi+ surfaces render CJK through the fallback font (palette/notify)" {
    // The palette and the notify strip own GDI+-ONLY renderers (layered
    // windows need the GDI+ DIB). GDI+ has NO automatic font fallback, so a
    // CJK run in Cascadia Mono drew BLANK there — Chinese command names and
    // prompts only materialized on the D2D path. The explicit second font
    // (renderer.cjk_font) plus per-run splitting fixes both surfaces.
    const th = theme.Theme{};
    var r: render.Renderer = .{};
    try r.startup();
    defer r.shutdown(); // deliberately NO d2d upgrade: exercises the GDI+ path
    const dc = platform.getDC(null);
    defer platform.releaseDC(null, dc);
    try std.testing.expect(r.resizeBackBuffer(dc, 320, 64));
    defer r.destroyBackBuffer();
    try r.makeResources(std.unicode.utf8ToUtf16LeStringLiteral("Cascadia Mono"), th);
    try std.testing.expect(r.backend != .d2d);
    try std.testing.expect(r.cjk_font != null); // test machine resolves a CJK family

    try r.beginBackFrame(); // creates the frame Graphics for GDI+ drawing
    r.beginFrame();
    r.clear(th.background);
    _ = r.drawText("中文命令", 4, 4, r.white_brush);
    // Measurement must use the CJK font's advances too (caret/column math)
    // — measured while the frame Graphics is alive (before the readback).
    const cjk_w = r.measureText("中文测试");
    const px = try r.readbackPixels(std.testing.allocator);
    defer std.testing.allocator.free(px);
    var ink: usize = 0;
    for (px) |p| {
        if ((p & 0x00FFFFFF) != (th.background & 0x00FFFFFF)) ink += 1;
    }
    if (ink <= 200 or cjk_w <= 4.0 * r.line_height * 0.5)
        std.debug.print("gdi+ cjk ink={d} cjk_w={d}\n", .{ ink, cjk_w });
    try std.testing.expect(cjk_w > 4.0 * r.line_height * 0.5);
    try std.testing.expect(ink > 200); // four dense han glyphs, not blanks
}

test "d2d font fallback maps CJK/emoji to real glyphs and paints them" {
    // The c9 migration listed "DWrite solves font fallback (CJK/emoji)" as
    // a goal, but the original port built the text format on the embedded-
    // font-only collection with no fallback chain — Chinese rendered as
    // tofu, exactly like GDI+. This locks the chain (probe) and the draw
    // path (real ink) in place.
    const alloc = std.testing.allocator;
    const th = theme.Theme{};
    var r: render.Renderer = .{};
    try r.startup();
    r.tryUpgradeToD2d();
    defer r.shutdown();
    // D2D-specific chain; skips when the backend is pinned to gdip.
    if (r.backend != .d2d) return error.SkipZigTest;
    const dc = platform.getDC(null);
    defer platform.releaseDC(null, dc);
    try std.testing.expect(r.resizeBackBuffer(dc, 320, 64));
    defer r.destroyBackBuffer();
    try r.beginBackFrame();
    try r.createMeasureContext(dc);
    var font_name: [64:0]u16 = @splat(0);
    _ = try wchar.toUtf16Z(font_name[0..], "Cascadia Mono");
    try r.makeResources(@ptrCast(&font_name), th);

    // Fallback chain: CJK and emoji map to a system font that HAS the
    // glyph; Latin is covered by the embedded font and maps to nothing.
    try std.testing.expect(render.fallbackGlyphAvailable(0x4E2D)); // 中
    try std.testing.expect(render.fallbackGlyphAvailable(0x1F600)); // 😀
    try std.testing.expect(!render.fallbackGlyphAvailable('A'));

    // Draw path: a real 中 is a dense 4-stroke glyph (~200 ink px at 14pt);
    // a tofu box outline would be far thinner. Emoji must be visible at
    // all (outline present in the monochrome case).
    const draws = [_][]const u8{ "中", "\u{1F600}" };
    // 中 is a dense 4-stroke glyph (~106 ink px at 14pt/100% DPI); a hollow
    // tofu box outline would be ~50. 80 separates them with margin on both
    // sides.
    const floors = [_]usize{ 80, 20 };
    for (draws, floors) |text, floor| {
        r.beginFrame();
        r.clear(th.background);
        _ = r.drawText(text, 4, 4, r.white_brush);
        const px = try r.readbackPixels(alloc);
        defer alloc.free(px);
        var ink: usize = 0;
        for (px) |p| {
            if ((p & 0x00FFFFFF) != (th.background & 0x00FFFFFF)) ink += 1;
        }
        if (ink <= floor) std.debug.print("draw {s}: ink={d} floor={d}\n", .{ text, ink, floor });
        try std.testing.expect(ink > floor);
    }

    // Measurement picks up fallback advances (full-width CJK ≈ 1em each,
    // well past half the line grid), so caret/column math stays honest.
    const cjk_w = r.measureText("中文测试");
    try std.testing.expect(cjk_w > 4.0 * r.line_height * 0.5);
}

test "d2d mixed CJK/Latin lines keep the line grid content-invariant" {
    // Regression (user report: 中英文混排显示高度不一致). Unpinned, DWrite
    // computes per-line metrics from the runs, so a line containing fallback
    // CJK lays out ~11% taller than a Latin-only line (YaHei's taller ascent:
    // 25.5 vs 23.0 px at 14pt/96dpi). DrawTextW happens to place runs on the
    // FORMAT's baseline, so the rendered grid hides the drift today - the
    // assertions below lock BOTH layers: rendered ink (the user-visible
    // property) and layout metrics (GetLineMetrics consumers, multi-line
    // layouts). focus derives line_height from the MAIN font only;
    // SetLineSpacing(UNIFORM) gives DWrite the same invariant.
    const th = theme.Theme{};
    var r: render.Renderer = .{};
    try r.startup();
    r.tryUpgradeToD2d();
    defer r.shutdown();
    if (r.backend != .d2d) return error.SkipZigTest;
    const dc = platform.getDC(null);
    defer platform.releaseDC(null, dc);
    try std.testing.expect(r.resizeBackBuffer(dc, 320, 64));
    defer r.destroyBackBuffer();
    var font_name: [64:0]u16 = @splat(0);
    _ = try wchar.toUtf16Z(font_name[0..], "Cascadia Mono");
    try r.makeResources(@ptrCast(&font_name), th);
    const fmt = r.text_format orelse return error.SkipZigTest;

    const latin = std.unicode.utf8ToUtf16LeStringLiteral("Mg");
    var mixed_buf: [8]u16 = undefined;
    const mixed_len = try std.unicode.utf8ToUtf16Le(mixed_buf[0..], "M\u{4E2D}g");
    const mixed = mixed_buf[0..mixed_len];

    const m_latin = render.dwriteLineMetrics(fmt, latin);
    const m_mixed = render.dwriteLineMetrics(fmt, mixed);

    try std.testing.expect(m_latin.height > 0);

    // RENDERED ink first (the user-visible symptom), then the layout metrics
    // underneath: draw both lines at the same y and compare the leading-gg
    // ink tops - what the user actually sees.
    const alloc = std.testing.allocator;
    const inkTop = struct {
        fn f(rr: *render.Renderer, a: std.mem.Allocator, text: []const u8, bg: u32) !usize {
            rr.beginFrame();
            rr.clear(bg);
            _ = rr.drawText(text, 4, 4, rr.white_brush);
            const px = try rr.readbackPixels(a);
            defer a.free(px);
            const wpx = 320;
            // leading-gg window: two Fira advances (~0.6em each) from x=4
            const adv = rr.measureText("g");
            const winR: usize = @intFromFloat(4.0 + 2.0 * adv);
            var top: usize = 9999;
            for (0..64) |y| {
                var x = @as(usize, 4);
                while (x < winR) : (x += 1) {
                    if ((px[y * wpx + x] & 0x00FFFFFF) != (bg & 0x00FFFFFF)) {
                        top = @min(top, y);
                        break;
                    }
                }
            }
            return top;
        }
    }.f;
    const top_latin = try inkTop(&r, alloc, "gggg", th.background);
    const top_mixed = try inkTop(&r, alloc, "gg\u{4E2D}gg", th.background);
    if (top_latin != top_mixed) {
        std.debug.print("rendered ink drift: latin gg top={d}, mixed gg top={d}\n", .{ top_latin, top_mixed });
    }
    try std.testing.expect(top_latin < 9999);
    try std.testing.expect(top_latin == top_mixed);

    if (m_latin.height != m_mixed.height or m_latin.baseline != m_mixed.baseline) {
        std.debug.print("line metrics drift: latin h={d} b={d}  mixed h={d} b={d}\n", .{ m_latin.height, m_latin.baseline, m_mixed.height, m_mixed.baseline });
    }
    try std.testing.expectEqual(m_latin.height, m_mixed.height);
    try std.testing.expectEqual(m_latin.baseline, m_mixed.baseline);

    // The pinned grid must also match what makeDWriteFormat probed with
    // ("Mg"): the editor line_height / dw_baseline the paint path uses.
    try std.testing.expectEqual(r.dw_line_h, m_mixed.height);
    try std.testing.expectEqual(r.dw_baseline, m_mixed.baseline);
}

test "mono fast path matches layout measurement" {
    // measureUtf16's cache misses used to pay a full CreateTextLayout per
    // string; pure base-font runs now measure as count x advance (the
    // TTextEditor "measure once, multiply" idea). This is the A/B lock:
    // whenever monoFastWidth claims a run, its result must equal what the
    // authoritative layout measures — including ligature pairs (Fira Code
    // ligatures span the same total advance) — and runs that need fallback
    // shaping must claim nothing.
    const th = theme.Theme{};
    var r: render.Renderer = .{};
    try r.startup();
    r.tryUpgradeToD2d();
    defer r.shutdown();
    if (r.backend != .d2d) return error.SkipZigTest;
    const dc = platform.getDC(null);
    defer platform.releaseDC(null, dc);
    try std.testing.expect(r.resizeBackBuffer(dc, 320, 64));
    defer r.destroyBackBuffer();
    var font_name: [64:0]u16 = @splat(0);
    _ = try wchar.toUtf16Z(font_name[0..], "Cascadia Mono");
    try r.makeResources(@ptrCast(&font_name), th);
    const fmt = r.text_format orelse return error.SkipZigTest;
    const size = fmt.lpVtbl[0].GetFontSize.?(fmt);

    // ASCII must take the fast path (Fira Code covers it at one advance).
    const ascii_corpus = [_][]const u8{
        "hello world",
        "fn main() -> !void {",
        "a => b == c != d >= e <= f",
        "0123456789 xXyYzZ",
        "// trailing spaces   ",
    };
    // Wider corpus: each entry A/B-compares when fast applies; combining
    // marks / control chars may or may not (zero advance, no glyph).
    const wide_corpus = [_][]const u8{
        "café ± × ÷",
        "e\u{301}x",
        "-> => == != >= <= |> <|",
        "日本語ABC",
        "emoji \u{1F600}x",
        "tab\there",
    };
    // These must NOT claim the fast path: fallback CJK/emoji, tab stops.
    const must_be_null = [_][]const u8{ "日本語", "\u{1F600}", "\t", "a\tb" };

    var buf: [128]u16 = undefined;
    for (ascii_corpus) |s| {
        const len = render.toUtf16(s, &buf);
        const units = buf[0..len];
        const fast = render.monoFastWidth(units, size);
        if (fast == null) std.debug.print("fast path missing for ASCII: {s}\n", .{s});
        try std.testing.expect(fast != null);
        try std.testing.expectApproxEqAbs(render.dwriteLayoutWidth(fmt, units), fast.?, 0.001);
    }
    for (wide_corpus) |s| {
        const len = render.toUtf16(s, &buf);
        const units = buf[0..len];
        if (render.monoFastWidth(units, size)) |fast|
            try std.testing.expectApproxEqAbs(render.dwriteLayoutWidth(fmt, units), fast, 0.001);
    }
    for (must_be_null) |s| {
        const len = render.toUtf16(s, &buf);
        if (render.monoFastWidth(buf[0..len], size) != null)
            std.debug.print("fast path wrongly claimed: {s}\n", .{s});
        try std.testing.expect(render.monoFastWidth(buf[0..len], size) == null);
    }
}

test "session win: line parses (negative coords, flags, CRLF)" {
    const em = @import("editor_manager.zig");
    const p = em.parseWinLine("win:-1920,50,1000,700,1") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(i32, -1920), p.x);
    try std.testing.expectEqual(@as(i32, 50), p.y);
    try std.testing.expectEqual(@as(i32, 1000), p.w);
    try std.testing.expectEqual(@as(i32, 700), p.h);
    try std.testing.expect(p.maximized);
    // CRLF tolerance and the unmaximized form
    const p2 = em.parseWinLine("win:5,6,7,8,0\r") orelse return error.TestUnexpectedResult;
    try std.testing.expect(!p2.maximized);
    // Malformed lines must yield null (fall back to default position),
    // not a crash or a zeroed placement.
    try std.testing.expect(em.parseWinLine("win:1,2,3") == null);
    try std.testing.expect(em.parseWinLine("win:a,b,c,d,e") == null);
    try std.testing.expect(em.parseWinLine("active:2") == null);
    try std.testing.expect(em.parseWinLine("") == null);
}

test "saved window placement validates against the monitor topology" {
    // Two monitors: 1080p left of primary (negative coords), 2560x1440
    // primary — the canonical multi-monitor layout.
    const mons = [_]platform.Rect{
        .{ .x = -1920, .y = 0, .w = 1920, .h = 1080 },
        .{ .x = 0, .y = 0, .w = 2560, .h = 1440 },
    };
    const P = platform.Placement;
    // Fully on either monitor
    try std.testing.expect(platform.validatePlacement(P{ .x = 100, .y = 100, .w = 1000, .h = 700 }, &mons));
    try std.testing.expect(platform.validatePlacement(P{ .x = -1500, .y = 50, .w = 1000, .h = 700 }, &mons));
    // Spanning the seam is fine as long as a strip sits on a monitor
    try std.testing.expect(platform.validatePlacement(P{ .x = -100, .y = 100, .w = 1200, .h = 700 }, &mons));
    // Edge overlap of exactly the title strip (min(w,100) x min(h,40))
    try std.testing.expect(platform.validatePlacement(P{ .x = 2460, .y = 0, .w = 1000, .h = 700 }, &mons));
    // 90px sliver past the right edge: nothing grabbable
    try std.testing.expect(!platform.validatePlacement(P{ .x = 2470, .y = 0, .w = 1000, .h = 700 }, &mons));
    // Saved on a monitor that no longer exists (far left / below)
    try std.testing.expect(!platform.validatePlacement(P{ .x = -4000, .y = 0, .w = 1000, .h = 700 }, &mons));
    try std.testing.expect(!platform.validatePlacement(P{ .x = 100, .y = 2000, .w = 1000, .h = 700 }, &mons));
    // Degenerate inputs
    try std.testing.expect(!platform.validatePlacement(P{ .x = 0, .y = 0, .w = 0, .h = 700 }, &mons));
    try std.testing.expect(!platform.validatePlacement(P{ .x = 0, .y = 0, .w = 1000, .h = 700 }, &[_]platform.Rect{}));
}

test "createWindow honors saved placement; capture round-trips" {
    // Live end-to-end: create a hidden window AT a placement (the restore
    // path), read its rect back, capture it through the persistence path
    // (workspace->screen conversion) and validate against the real
    // monitors — on whatever machine runs the suite.
    const proc = struct {
        fn p(hwnd: platform.Handle, msg: u32, wp: w.WPARAM, lp: w.LPARAM) callconv(.winapi) w.LRESULT {
            return platform.defaultProc(hwnd, msg, wp, lp);
        }
    }.p;
    var mons: [16]platform.Rect = undefined;
    const nm = platform.monitorRects(&mons);
    try std.testing.expect(nm > 0);
    const mon = mons[0];
    const pos = platform.Rect{ .x = mon.x + 40, .y = mon.y + 40, .w = 480, .h = 320 };
    const win = try platform.createWindow(.{
        .class_name = std.unicode.utf8ToUtf16LeStringLiteral("FocusZPlacementTest"),
        .title = std.unicode.utf8ToUtf16LeStringLiteral("placement"),
        .client_w = 100,
        .client_h = 100,
        .proc = proc,
        .pos = pos,
    });
    defer platform.destroyWindow(win);

    var wr: w.RECT = undefined;
    _ = w.GetWindowRect(win.handle, &wr);
    if (wr.left != pos.x or wr.top != pos.y or wr.right - wr.left != pos.w or wr.bottom - wr.top != pos.h) {
        std.debug.print("placement drift: asked {d},{d} {d}x{d} got {d},{d} {d}x{d}\n", .{ pos.x, pos.y, pos.w, pos.h, wr.left, wr.top, wr.right - wr.left, wr.bottom - wr.top });
    }
    try std.testing.expectEqual(pos.x, wr.left);
    try std.testing.expectEqual(pos.y, wr.top);
    try std.testing.expectEqual(pos.w, wr.right - wr.left);
    try std.testing.expectEqual(pos.h, wr.bottom - wr.top);

    const pl = platform.capturePlacement(win.handle) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(pos.x, pl.x);
    try std.testing.expectEqual(pos.y, pl.y);
    try std.testing.expectEqual(pos.w, pl.w);
    try std.testing.expectEqual(pos.h, pl.h);
    try std.testing.expect(!pl.maximized);
    try std.testing.expect(platform.validatePlacement(pl, mons[0..nm]));
}

test "confirm dialog hover lifts the hovered button" {
    // focus draw_button: hovering a button lifts its fill (alpha 0.6 -> 0.7).
    // The port paints the lift as a light wash over the tone color; drive the
    // real paint twice (hover none vs hover on buttons[1]) and require the
    // hovered button's pixels to change - and ONLY those to change.
    const alloc = std.testing.allocator;
    var app_local: App = .{};
    app_local.allocator = alloc;
    const a: *App = &app_local;
    defer {
        app_local.workspace.buffer = undefined;
        app_local.workspace.editor = undefined;
        app_local.deferred.deinit(alloc);
        app_local.layout.panes.deinit(alloc);
    }
    var buffer = try Buffer.init(alloc, "hello\n");
    defer buffer.deinit();
    var editor = Editor.init(alloc, &buffer);
    defer editor.deinit();
    app_local.workspace.buffer = &buffer;
    app_local.workspace.editor = &editor;
    try app_local.workspace.slots.append(alloc, .{ .buffer = &buffer, .editor = &editor });
    defer app_local.workspace.slots.deinit(alloc);
    try app_local.layout.panes.append(alloc, .{ .editor_idx = 0 });
    app_local.window.client_w = 640;
    app_local.window.client_h = 480;
    const dc = platform.getDC(null);
    defer platform.releaseDC(null, dc);
    // Paint through a MEMORY DC: paint() sizes the frame from the DC's client
    // rect, and the screen DC would render at desktop size instead of the
    // 640x480 the layout below assumes (the wheel test hits the same trap).
    const mem_dc = platform.createCompatibleDC(dc);
    defer platform.deleteDC(mem_dc);
    try std.testing.expect(ensureBackBuffer(a, dc, app_local.window.client_w, app_local.window.client_h));
    defer destroyBackBuffer(a);
    try app_local.renderer.startup();
    app_local.renderer.tryUpgradeToD2d();
    defer app_local.renderer.shutdown();
    try app_local.renderer.beginBackFrame();
    try app_local.renderer.createMeasureContext(dc);
    try app_local.renderer.makeResources(std.unicode.utf8ToUtf16LeStringLiteral("Cascadia Mono"), app_local.theme);
    app_local.viewport.char_advance = app_local.renderer.measureText("0");

    editor.dirty = true;
    @import("widgets/dialog.zig").requestQuit(a);
    @import("deferred.zig").execute(a); // frame tail: the gate dialog is up
    try std.testing.expect(a.quit_confirm.isActive());
    const lay = @import("paint.zig").confirmDialogLayout(a).?;
    const btn = lay.buttons[1]; // "Don't Save" (destructive tone)
    const bw: usize = @intCast(a.renderer.backSize().w);
    const x0: usize = @intFromFloat(@max(0, btn.x));
    const x1: usize = @intFromFloat(@min(@as(f32, @floatFromInt(app_local.window.client_w)), btn.x + btn.w));
    const y0: usize = @intFromFloat(@max(0, btn.y));
    const y1: usize = @intFromFloat(@min(@as(f32, @floatFromInt(app_local.window.client_h)), btn.y + btn.h));
    try std.testing.expect(x1 > x0 and y1 > y0); // sane rect inside the frame

    app_local.painter.need_full = true;
    app_local.painter.invalidated = false;
    paint(a, mem_dc);
    // Warm the strip cache: a cold render's directly-drawn lines differ from
    // later cache-hit blits by sub-pixel AA (see the wheel test) and would
    // swamp the wash comparison.
    app_local.painter.need_full = true;
    app_local.painter.invalidated = false;
    paint(a, mem_dc);
    const before = try a.renderer.readbackPixels(alloc);
    defer alloc.free(before);

    app_local.confirm_hover = 1;
    app_local.painter.need_full = true;
    app_local.painter.invalidated = false;
    paint(a, mem_dc);
    const after = try a.renderer.readbackPixels(alloc);
    defer alloc.free(after);

    var diff_in: usize = 0;
    var diff_out: usize = 0;
    // classify with a 2px margin: the rounded fill's AA reaches half a pixel
    // past the truncated int bbox
    const mx0 = x0 -| 2;
    const mx1 = @min(x1 + 2, bw);
    const my0 = y0 -| 2;
    const my1 = @min(y1 + 2, @as(usize, @intCast(a.renderer.backSize().h)));
    for (after, 0..) |pa, idx| {
        if (pa == before[idx]) continue;
        const yy = idx / bw;
        const xx = idx % bw;
        if (xx >= mx0 and xx < mx1 and yy >= my0 and yy < my1) diff_in += 1 else diff_out += 1;
    }
    if (diff_in == 0 or diff_out != 0) {
        var min_x: usize = 99999;
        var max_x: usize = 0;
        var min_y: usize = 99999;
        var max_y: usize = 0;
        for (after, 0..) |pa, idx| {
            if (pa == before[idx]) continue;
            const yy = idx / bw;
            const xx = idx % bw;
            if (xx < min_x) min_x = xx;
            if (xx > max_x) max_x = xx;
            if (yy < min_y) min_y = yy;
            if (yy > max_y) max_y = yy;
        }
        std.debug.print("hover wash: in={d} out={d} (rect x{d}-{d} y{d}-{d}) diff bbox x{d}-{d} y{d}-{d}\n", .{ diff_in, diff_out, x0, x1, y0, y1, min_x, max_x, min_y, max_y });
    }
    try std.testing.expect(diff_in > 0); // the hovered button visibly lifts
    try std.testing.expectEqual(@as(usize, 0), diff_out); // nothing else moves
}

test "confirm dialog colors follow the loaded theme" {
    // End-to-end for 弹框阴影颜色配有匹配主题: parse a solarized-style theme
    // (shadow_dark/ui_* set), makeResources with it, arm the quit dialog and
    // paint - the destructive button must render in the THEME's ui_error
    // (magenta FC32FF), not the built-in default (772222). Drives the whole
    // chain: parse -> Theme slots -> brushes -> paint.
    const alloc = std.testing.allocator;
    var app_local: App = .{};
    app_local.allocator = alloc;
    const a: *App = &app_local;
    defer {
        app_local.workspace.buffer = undefined;
        app_local.workspace.editor = undefined;
        app_local.deferred.deinit(alloc);
        app_local.layout.panes.deinit(alloc);
    }
    var buffer = try Buffer.init(alloc, "hello\n");
    defer buffer.deinit();
    var editor = Editor.init(alloc, &buffer);
    defer editor.deinit();
    app_local.workspace.buffer = &buffer;
    app_local.workspace.editor = &editor;
    try app_local.workspace.slots.append(alloc, .{ .buffer = &buffer, .editor = &editor });
    defer app_local.workspace.slots.deinit(alloc);
    try app_local.layout.panes.append(alloc, .{ .editor_idx = 0 });
    app_local.window.client_w = 640;
    app_local.window.client_h = 480;
    const dc = platform.getDC(null);
    defer platform.releaseDC(null, dc);
    const mem_dc = platform.createCompatibleDC(dc);
    defer platform.deleteDC(mem_dc);
    try std.testing.expect(ensureBackBuffer(a, dc, app_local.window.client_w, app_local.window.client_h));
    defer destroyBackBuffer(a);
    try app_local.renderer.startup();
    app_local.renderer.tryUpgradeToD2d();
    defer app_local.renderer.shutdown();
    try app_local.renderer.beginBackFrame();
    try app_local.renderer.createMeasureContext(dc);

    const themed = theme.parse(
        \\[25]
        \\[colors]
        \\background0:                            002B36FF
        \\background3:                            073642FF
        \\background4:                            0A4250FF
        \\shadow_dark:                            0E161C7F
        \\ui_default:                             93A1A1FF
        \\ui_warning:                             CB4B16FF
        \\ui_error:                               FC32FFFF
        \\ui_neutral:                             073642FF
        \\
    ).?;
    // The app always calls makeResources(a.theme) — mirror that so the
    // paint-side tone lookup (a.theme.ui_*) and the renderer brushes agree.
    app_local.theme = themed;
    try app_local.renderer.makeResources(std.unicode.utf8ToUtf16LeStringLiteral("Cascadia Mono"), app_local.theme);
    app_local.viewport.char_advance = app_local.renderer.measureText("0");

    editor.dirty = true;
    @import("widgets/dialog.zig").requestQuit(a);
    @import("deferred.zig").execute(a); // frame tail: the gate dialog is up
    try std.testing.expect(a.quit_confirm.isActive());
    const lay = @import("paint.zig").confirmDialogLayout(a).?;
    const btn = lay.buttons[1]; // "Don't Save" -> themed ui_error FC32FF
    const bw: usize = @intCast(a.renderer.backSize().w);
    app_local.painter.need_full = true;
    app_local.painter.invalidated = false;
    paint(a, mem_dc);
    app_local.painter.need_full = true;
    app_local.painter.invalidated = false;
    paint(a, mem_dc); // strip-warm, see the hover test
    const px = try a.renderer.readbackPixels(alloc);
    defer alloc.free(px);

    // Count pixels inside the button that match the THEME's ui_error BLENDED
    // with the themed box at focus's 0.6 fill alpha (FC32FF over 073642 at
    // 0.6 ~= 9A34B3) with a small AA tolerance — the button is no longer the
    // raw tone color since the focus-parity alpha fill.
    const x0: i32 = @intFromFloat(btn.x + 2);
    const x1: i32 = @intFromFloat(btn.x + btn.w - 2);
    const y0: i32 = @intFromFloat(btn.y + 2);
    const y1: i32 = @intFromFloat(btn.y + btn.h - 2);
    // theme ui_error FC32FF blended over themed box 073642 at focus's 0.6 fill
    const blendR: u32 = @intFromFloat(@round(0xFC * 0.6 + 0x07 * 0.4));
    const blendG: u32 = @intFromFloat(@round(0x32 * 0.6 + 0x36 * 0.4));
    const blendB: u32 = @intFromFloat(@round(0xFF * 0.6 + 0x42 * 0.4));
    var themed_px: usize = 0;
    var total: usize = 0;
    var yy = y0;
    while (yy < y1) : (yy += 1) {
        var xx = x0;
        while (xx < x1) : (xx += 1) {
            total += 1;
            const v = px[@as(usize, @intCast(yy)) * bw + @as(usize, @intCast(xx))];
            const rr = (v >> 16) & 0xFF;
            const gg = (v >> 8) & 0xFF;
            const bb = v & 0xFF;
            const d = @max(@max(@abs(@as(i32, @intCast(rr)) - @as(i32, @intCast(blendR))), @abs(@as(i32, @intCast(gg)) - @as(i32, @intCast(blendG)))), @abs(@as(i32, @intCast(bb)) - @as(i32, @intCast(blendB))));
            if (d <= 12) themed_px += 1;
        }
    }
    if (themed_px * 10 < total) {
        std.debug.print("themed dialog: ui_error px {d}/{d} in button rect\n", .{ themed_px, total });
    }
    try std.testing.expect(themed_px * 10 >= total); // >=90% of the button core
}

test "confirm dialog button text is vertically centered" {
    // User report: 弹框按钮文字没有居中，沉在按钮底部. drawText's y contract
    // is the LINE-CELL top (the D2D path centers the glyph line box inside
    // the cell itself); the dialog used to center the raw font height instead,
    // double-offsetting the text down by (dw_line_h - font_px)/2. The button
    // text's ink band must sit symmetric inside the button.
    const alloc = std.testing.allocator;
    var app_local: App = .{};
    app_local.allocator = alloc;
    const a: *App = &app_local;
    defer {
        app_local.workspace.buffer = undefined;
        app_local.workspace.editor = undefined;
        app_local.deferred.deinit(alloc);
        app_local.layout.panes.deinit(alloc);
    }
    var buffer = try Buffer.init(alloc, "hello\n");
    defer buffer.deinit();
    var editor = Editor.init(alloc, &buffer);
    defer editor.deinit();
    app_local.workspace.buffer = &buffer;
    app_local.workspace.editor = &editor;
    try app_local.workspace.slots.append(alloc, .{ .buffer = &buffer, .editor = &editor });
    defer app_local.workspace.slots.deinit(alloc);
    try app_local.layout.panes.append(alloc, .{ .editor_idx = 0 });
    app_local.window.client_w = 640;
    app_local.window.client_h = 480;
    const dc = platform.getDC(null);
    defer platform.releaseDC(null, dc);
    const mem_dc = platform.createCompatibleDC(dc);
    defer platform.deleteDC(mem_dc);
    try std.testing.expect(ensureBackBuffer(a, dc, app_local.window.client_w, app_local.window.client_h));
    defer destroyBackBuffer(a);
    try app_local.renderer.startup();
    app_local.renderer.tryUpgradeToD2d();
    defer app_local.renderer.shutdown();
    try app_local.renderer.beginBackFrame();
    try app_local.renderer.createMeasureContext(dc);
    try app_local.renderer.makeResources(std.unicode.utf8ToUtf16LeStringLiteral("Cascadia Mono"), app_local.theme);
    app_local.viewport.char_advance = app_local.renderer.measureText("0");

    editor.dirty = true;
    @import("widgets/dialog.zig").requestQuit(a);
    @import("deferred.zig").execute(a); // frame tail: the gate dialog is up
    try std.testing.expect(a.quit_confirm.isActive());
    const lay = @import("paint.zig").confirmDialogLayout(a).?;
    const btn = lay.buttons[1]; // "Don't Save": light text on the red tone
    const bw: usize = @intCast(a.renderer.backSize().w);

    app_local.painter.need_full = true;
    app_local.painter.invalidated = false;
    paint(a, mem_dc);
    app_local.painter.need_full = true;
    app_local.painter.invalidated = false;
    paint(a, mem_dc); // strip-warm, see the hover test
    const px = try a.renderer.readbackPixels(alloc);
    defer alloc.free(px);

    // Text ink inside the button: bright greyish pixels (the BFC9DB label)
    // against the 772222 destructive fill. "Don't Save" has no descenders, so
    // the ink band is the visible glyph box - centering it in the button is
    // the user-visible contract.
    const x0: usize = @intFromFloat(btn.x + 2);
    const x1: usize = @intFromFloat(btn.x + btn.w - 2);
    const by0: usize = @intFromFloat(btn.y);
    const by1: usize = @intFromFloat(btn.y + btn.h);
    var ink_top: usize = 99999;
    var ink_bottom: usize = 0;
    var yy = by0;
    while (yy < by1) : (yy += 1) {
        var xx = x0;
        while (xx < x1) : (xx += 1) {
            const v = px[yy * bw + xx];
            const rr = (v >> 16) & 0xFF;
            const gg = (v >> 8) & 0xFF;
            const bb = v & 0xFF;
            const greyish = @abs(@as(i32, @intCast(rr)) - @as(i32, @intCast(gg))) < 40 and
                @abs(@as(i32, @intCast(gg)) - @as(i32, @intCast(bb))) < 40;
            if (greyish and rr > 150) {
                ink_top = @min(ink_top, yy);
                ink_bottom = @max(ink_bottom, yy);
                break;
            }
        }
    }
    try std.testing.expect(ink_bottom > 0); // ink found at all
    const top_gap = ink_top - by0;
    const bottom_gap = by1 - 1 - ink_bottom;
    if (@abs(@as(i32, @intCast(top_gap)) - @as(i32, @intCast(bottom_gap))) > 2) {
        std.debug.print("button text not centered: ink y{d}-{d} in button y{d}-{d} (top gap {d}, bottom gap {d})\n", .{ ink_top, ink_bottom, by0, by1, top_gap, bottom_gap });
    }
    try std.testing.expect(@abs(@as(i32, @intCast(top_gap)) - @as(i32, @intCast(bottom_gap))) <= 2);
}

test "confirm dialog button fill blends with the box like focus" {
    // User report: Cancel 文字与按钮颜色一样看不到. focus draw_button fills
    // with the tone color at VEC4 ALPHA 0.6 (hover 0.7) over the dialog box
    // and labels every button UI_DEFAULT - the blend keeps the label readable
    // under any theme. The port used opaque tone fills, so a theme with a
    // light neutral + light ui_default rendered an invisible Cancel. This
    // locks the blended fill: cancel-fill pixel == tone*0.6 + box*0.4.
    const alloc = std.testing.allocator;
    var app_local: App = .{};
    app_local.allocator = alloc;
    const a: *App = &app_local;
    defer {
        app_local.workspace.buffer = undefined;
        app_local.workspace.editor = undefined;
        app_local.deferred.deinit(alloc);
        app_local.layout.panes.deinit(alloc);
    }
    var buffer = try Buffer.init(alloc, "hello\n");
    defer buffer.deinit();
    var editor = Editor.init(alloc, &buffer);
    defer editor.deinit();
    app_local.workspace.buffer = &buffer;
    app_local.workspace.editor = &editor;
    try app_local.workspace.slots.append(alloc, .{ .buffer = &buffer, .editor = &editor });
    defer app_local.workspace.slots.deinit(alloc);
    try app_local.layout.panes.append(alloc, .{ .editor_idx = 0 });
    app_local.window.client_w = 640;
    app_local.window.client_h = 480;
    const dc = platform.getDC(null);
    defer platform.releaseDC(null, dc);
    const mem_dc = platform.createCompatibleDC(dc);
    defer platform.deleteDC(mem_dc);
    try std.testing.expect(ensureBackBuffer(a, dc, app_local.window.client_w, app_local.window.client_h));
    defer destroyBackBuffer(a);
    try app_local.renderer.startup();
    app_local.renderer.tryUpgradeToD2d();
    defer app_local.renderer.shutdown();
    try app_local.renderer.beginBackFrame();
    try app_local.renderer.createMeasureContext(dc);
    try app_local.renderer.makeResources(std.unicode.utf8ToUtf16LeStringLiteral("Cascadia Mono"), app_local.theme);
    app_local.viewport.char_advance = app_local.renderer.measureText("0");

    editor.dirty = true;
    @import("widgets/dialog.zig").requestQuit(a);
    @import("deferred.zig").execute(a); // frame tail: the gate dialog is up
    const lay = @import("paint.zig").confirmDialogLayout(a).?;
    const cancel = lay.buttons[2]; // "Cancel" (neutral tone)
    const bw: usize = @intCast(a.renderer.backSize().w);
    // A fill-only sample point: left inset before the label (label starts at
    // x + margin), vertically centered (clear of the rounded corners).
    const sx: usize = @intFromFloat(cancel.x + 5);
    const sy: usize = @intFromFloat(cancel.y + cancel.h / 2);

    const expected = struct {
        fn blend(tone: u32, bg: u32, alpha: u32) u32 {
            const af = @as(f64, @floatFromInt(alpha)) / 255.0;
            const rt: f64 = @floatFromInt((tone >> 16) & 0xFF);
            const gt: f64 = @floatFromInt((tone >> 8) & 0xFF);
            const bt: f64 = @floatFromInt(tone & 0xFF);
            const rg: f64 = @floatFromInt((bg >> 16) & 0xFF);
            const gg: f64 = @floatFromInt((bg >> 8) & 0xFF);
            const bgb: f64 = @floatFromInt(bg & 0xFF);
            const r: u32 = @intFromFloat(@round(rt * af + rg * (1.0 - af)));
            const g: u32 = @intFromFloat(@round(gt * af + gg * (1.0 - af)));
            const b: u32 = @intFromFloat(@round(bt * af + bgb * (1.0 - af)));
            return (r << 16) | (g << 8) | b;
        }
    }.blend;

    app_local.painter.need_full = true;
    app_local.painter.invalidated = false;
    paint(a, mem_dc);
    const rest = blk: {
        const px0 = try a.renderer.readbackPixels(alloc);
        defer alloc.free(px0);
        break :blk try alloc.dupe(u32, px0);
    };
    defer alloc.free(rest);

    app_local.confirm_hover = 2; // hover Cancel: alpha 0.7
    app_local.painter.need_full = true;
    app_local.painter.invalidated = false;
    paint(a, mem_dc);
    const px = try a.renderer.readbackPixels(alloc);
    defer alloc.free(px);

    const tone = app_local.theme.ui_neutral;
    const box = app_local.theme.dialog_bg;
    const v_rest = rest[sy * bw + sx] | 0xFF000000;
    const v_hover = px[sy * bw + sx] | 0xFF000000;
    const e_rest = expected(tone, box, 0x99);
    const e_hover = expected(tone, box, 0xB3);
    const dr = struct {
        fn d(x1: u32, x2: u32) u32 {
            return @max(x1, x2) - @min(x1, x2);
        }
    }.d;
    const d_rest = @max(dr((v_rest >> 16) & 0xFF, (e_rest >> 16) & 0xFF), @max(dr((v_rest >> 8) & 0xFF, (e_rest >> 8) & 0xFF), dr(v_rest & 0xFF, e_rest & 0xFF)));
    const d_hover = @max(dr((v_hover >> 16) & 0xFF, (e_hover >> 16) & 0xFF), @max(dr((v_hover >> 8) & 0xFF, (e_hover >> 8) & 0xFF), dr(v_hover & 0xFF, e_hover & 0xFF)));
    if (d_rest > 3 or d_hover > 3) {
        std.debug.print("cancel fill: rest {x:0>6} want {x:0>6} (d={d}), hover {x:0>6} want {x:0>6} (d={d})\n", .{ v_rest & 0xFFFFFF, e_rest, d_rest, v_hover & 0xFFFFFF, e_hover, d_hover });
    }
    try std.testing.expect(d_rest <= 3);
    try std.testing.expect(d_hover <= 3);
}

test "horizontal scroll never draws text over the line numbers" {
    // User report: 往右移动光标后编辑器文字和行号栏重叠显示. Row content is
    // positioned at textOriginX (gutter right edge - scroll_x), so at
    // scroll_x > 0 the line strip's left end lands INSIDE the gutter unless
    // the text area is clipped (focus scopes editor + line numbers with
    // separate scissors).
    const alloc = std.testing.allocator;
    var app_local: App = .{};
    app_local.allocator = alloc;
    const a: *App = &app_local;
    defer {
        app_local.workspace.buffer = undefined;
        app_local.workspace.editor = undefined;
        app_local.deferred.deinit(alloc);
        app_local.layout.panes.deinit(alloc);
    }
    const long_line = repeatBytes("A", 300);
    var buffer = try Buffer.init(alloc, long_line ++ "\n");
    defer buffer.deinit();
    var editor = Editor.init(alloc, &buffer);
    defer editor.deinit();
    app_local.workspace.buffer = &buffer;
    app_local.workspace.editor = &editor;
    try app_local.workspace.slots.append(alloc, .{ .buffer = &buffer, .editor = &editor });
    defer app_local.workspace.slots.deinit(alloc);
    try app_local.layout.panes.append(alloc, .{ .editor_idx = 0 });
    app_local.window.client_w = 640;
    app_local.window.client_h = 480;
    app_local.layout.line_wrap = false;
    app_local.workspace.editor.viewport.scroll_x = 40.0 * 8.0; // scroll the line head out
    const dc = platform.getDC(null);
    defer platform.releaseDC(null, dc);
    const mem_dc = platform.createCompatibleDC(dc);
    defer platform.deleteDC(mem_dc);
    try std.testing.expect(ensureBackBuffer(a, dc, app_local.window.client_w, app_local.window.client_h));
    defer destroyBackBuffer(a);
    try app_local.renderer.startup();
    app_local.renderer.tryUpgradeToD2d();
    defer app_local.renderer.shutdown();
    try app_local.renderer.beginBackFrame();
    try app_local.renderer.createMeasureContext(dc);
    try app_local.renderer.makeResources(std.unicode.utf8ToUtf16LeStringLiteral("Cascadia Mono"), app_local.theme);
    app_local.viewport.char_advance = app_local.renderer.measureText("0");

    const gwr: usize = @intFromFloat(gutterWidth(a));
    const x0: usize = @intFromFloat(a.layout.draw_x0);
    try std.testing.expect(gwr > x0 + 10); // gutter wide enough to matter

    app_local.painter.need_full = true;
    app_local.painter.invalidated = false;
    paint(a, mem_dc);
    app_local.painter.need_full = true;
    app_local.painter.invalidated = false;
    paint(a, mem_dc); // strip-warm, see the hover test
    const px = try a.renderer.readbackPixels(alloc);
    defer alloc.free(px);

    // Bright text-colored pixels (E4E4E4-ish) inside the GUTTER span mean
    // line content leaked over the numbers. The line-number color (7A7A7A)
    // stays below the threshold.
    const bh: usize = @intCast(a.renderer.backSize().h);
    const bw2: usize = @intCast(a.renderer.backSize().w);
    var leaked: usize = 0;
    var y: usize = @intFromFloat(app_local.layout.draw_y0 + 10);
    while (y < bh - 10) : (y += 1) {
        var x = x0;
        while (x < gwr - 2) : (x += 1) {
            const v = px[y * bw2 + x];
            if ((v >> 16) & 0xFF > 200 and (v >> 8) & 0xFF > 200 and v & 0xFF > 200) leaked += 1;
        }
    }
    if (leaked > 0) {
        std.debug.print("h-scroll leak: {d} bright px in gutter x{d}-{d}\n", .{ leaked, x0, gwr });
    }
    try std.testing.expectEqual(@as(usize, 0), leaked);
}

test "wrap-aware Up/Down move by visual row" {
    // User report: 第一行折行后，从第二行上移直接跳到第一行开头（逻辑行），
    // 应该到折行后的第一段. Up/Down must navigate VISUAL rows: within a
    // wrapped line, from segment k to segment k-1/k+1 keeping the
    // within-segment column; at segment 0 up goes to the PREVIOUS logical
    // line's LAST segment.
    var fx: CaretFx = .{};
    try fx.setup(repeatBytes("abcdefghij", 12) ++ "\n" ++ repeatBytes("x\n", 30));
    defer fx.teardown();
    const a = &fx.app;
    a.layout.line_wrap = true;
    fx.syncLayout();
    const text_w = viewport.wrapTextWidth(a);
    var content_buf: [8192]u8 = undefined;
    const content = a.workspace.buffer.lineSlice(0, &content_buf);
    var starts: [256]usize = undefined;
    const nsegs = viewport.wrapSegments(a, content, text_w, &starts);
    try std.testing.expect(nsegs >= 3);
    const ed = a.workspace.editor;

    // One char into segment 1 -> Up lands one char into segment 0.
    ed.setSinglePos(a.workspace.buffer.lineColToByte(0, starts[1] + 1));
    viewport.moveUpVisual(a, false);
    const up_lc = a.workspace.buffer.byteToLineCol(ed.primary().cursor);
    try std.testing.expectEqual(@as(usize, 0), up_lc.line);
    try std.testing.expectEqual(@as(usize, starts[0] + 1), up_lc.col);

    // Back down returns to the same spot in segment 1.
    viewport.moveDownVisual(a, false);
    try std.testing.expectEqual(@as(usize, starts[1] + 1), a.workspace.buffer.byteToLineCol(ed.primary().cursor).col);

    // Line 1 ("x", single segment) -> Up goes to the LAST segment of line 0.
    ed.setSinglePos(a.workspace.buffer.lineColToByte(1, 0));
    viewport.moveUpVisual(a, false);
    const lc0 = a.workspace.buffer.byteToLineCol(ed.primary().cursor);
    try std.testing.expectEqual(@as(usize, 0), lc0.line);
    try std.testing.expectEqual(@as(usize, starts[nsegs - 1]), lc0.col);

    // And Down from the last segment of line 0 returns to line 1.
    viewport.moveDownVisual(a, false);
    const lc1 = a.workspace.buffer.byteToLineCol(ed.primary().cursor);
    try std.testing.expectEqual(@as(usize, 1), lc1.line);
    try std.testing.expectEqual(@as(usize, 0), lc1.col);
}

test "wrap mode never scrolls horizontally in ensureCursorVisible" {
    // User report: 滚屏会导致编辑器内容与行号重叠显示. The wrap-unaware
    // horizontal follow measured the LINE prefix (huge for deep columns) and
    // pushed scroll_x up - shoving every row left over the numbers. Wrap
    // pins scroll_x to zero.
    var fx: CaretFx = .{};
    try fx.setup(repeatBytes("abcdefghij", 40) ++ "\n" ++ repeatBytes("x\n", 30));
    defer fx.teardown();
    const a = &fx.app;
    a.layout.line_wrap = true;
    fx.syncLayout();
    // A caret deep in the wrapped line: its LINE prefix is far beyond the
    // viewport width.
    a.workspace.editor.setSinglePos(a.workspace.buffer.lineColToByte(0, 300));
    a.workspace.editor.viewport.scroll_x = 0;
    viewport.ensureCursorVisible(a);
    try std.testing.expectEqual(@as(f32, 0), a.workspace.editor.viewport.scroll_x);
}

test "wrap fills the editor width with CJK text" {
    // User report: 折行在编辑器中央、撑不满整个编辑器. Byte-count segmentation
    // (cpr bytes calibrated on ASCII digits) wrapped CJK at ~half the width: a
    // CJK glyph is 3 bytes but ~1.7 ASCII columns wide. Width-based segments
    // must fill the text area (>= 85%) without overflowing it.
    var fx: CaretFx = .{};
    try fx.setup(repeatBytes("中", 60) ++ "\n");
    defer fx.teardown();
    const a = &fx.app;
    a.layout.line_wrap = true;
    fx.syncLayout();
    const text_w = viewport.wrapTextWidth(a);
    var content_buf: [8192]u8 = undefined;
    const content = a.workspace.buffer.lineSlice(0, &content_buf);
    var starts: [256]usize = undefined;
    const nsegs = viewport.wrapSegments(a, content, text_w, &starts);
    try std.testing.expect(nsegs >= 2); // 60 CJK glyphs overflow one row
    const w0 = a.renderer.measureText(content[0..starts[1]]);
    try std.testing.expect(w0 >= text_w * 0.85); // fills the editor width
    try std.testing.expect(w0 <= text_w + 1.0); // and does not overflow it
}

test "wrap row table: totals, row->line, click mapping" {
    // The visual-row scroll model: scroll_line (wrap) IS the first visible
    // absolute visual row; the row table backs totals, row->line-segment and
    // click mapping.
    var fx: CaretFx = .{};
    try fx.setup(repeatBytes("abcdefghij", 12) ++ "\n" ++ repeatBytes("x\n", 30)); // line 0 wraps
    defer fx.teardown();
    const a = &fx.app;
    a.layout.line_wrap = true;
    fx.syncLayout();
    const text_w = viewport.wrapTextWidth(a);
    var starts: [256]usize = undefined;
    var content_buf: [8192]u8 = undefined;
    const content = a.workspace.buffer.lineSlice(0, &content_buf);
    const nsegs0 = viewport.wrapSegments(a, content, text_w, &starts);
    try std.testing.expect(nsegs0 >= 3);

    const total = viewport.ensureWrapTable(a);
    try std.testing.expectEqual(@as(usize, nsegs0 + a.workspace.buffer.lineCount() - 1), total);
    try std.testing.expectEqual(@as(usize, 0), a.layout.wrap_first_row[0]);
    try std.testing.expectEqual(@as(usize, nsegs0), a.layout.wrap_first_row[1]);

    const mid = viewport.rowToLineSeg(a, nsegs0);
    try std.testing.expectEqual(@as(usize, 1), mid.line);
    try std.testing.expectEqual(@as(usize, 0), mid.seg);
    const last = viewport.rowToLineSeg(a, total - 1);
    try std.testing.expectEqual(@as(usize, a.workspace.buffer.lineCount() - 1), last.line);

    // Click mapping: visual row nsegs0 (the row after the wrapped line 0)
    // hits logical line 1; the next row hits line 2 ("x" rows are single).
    a.workspace.editor.viewport.scroll_line = 0;
    a.workspace.editor.viewport.scroll_px = 0;
    a.workspace.editor.viewport.scroll_yoff = 0;
    const hit = widgets.editors.hitTest(a, @intFromFloat(a.layout.draw_x0 + 100), @intFromFloat(padTop(a) + @as(f32, @floatFromInt(nsegs0)) * lineHeight(a) + 3));
    try std.testing.expectEqual(@as(usize, 1), hit.line);
    const hit2 = widgets.editors.hitTest(a, @intFromFloat(a.layout.draw_x0 + 100), @intFromFloat(padTop(a) + @as(f32, @floatFromInt(nsegs0 + 1)) * lineHeight(a) + 3));
    try std.testing.expectEqual(@as(usize, 2), hit2.line);
}

test "ensureCursorVisible scrolls by absolute visual row in wrap" {
    // The caret's absolute visual row drives the follow scroll: with a
    // multi-segment wrapped line 0 and R visible rows, a caret on line 2
    // (abs row nsegs+1) is inside the first screen — no scroll; a caret
    // beyond the window scrolls exactly to abs - (R - 1).
    var fx: CaretFx = .{};
    try fx.setup(repeatBytes("abcdefghij", 12) ++ "\n" ++ repeatBytes("x\n", 60));
    defer fx.teardown();
    const a = &fx.app;
    a.layout.line_wrap = true;
    fx.syncLayout();
    const text_w = viewport.wrapTextWidth(a);
    var content_buf: [8192]u8 = undefined;
    const content = a.workspace.buffer.lineSlice(0, &content_buf);
    var starts: [256]usize = undefined;
    const nsegs = viewport.wrapSegments(a, content, text_w, &starts);
    const rows = visibleRows(a);
    try std.testing.expect(rows >= 3);

    a.workspace.editor.viewport.scroll_line = 0;
    a.workspace.editor.viewport.scroll_px = 0;
    a.workspace.editor.setSinglePos(a.workspace.buffer.lineColToByte(2, 0));
    viewport.ensureCursorVisible(a);
    try std.testing.expectEqual(@as(usize, 0), a.workspace.editor.viewport.scroll_line);

    const far_line: usize = nsegs + rows + 5;
    a.workspace.editor.setSinglePos(a.workspace.buffer.lineColToByte(far_line, 0));
    viewport.ensureCursorVisible(a);
    const abs = viewport.cursorAbsRow(a, .{ .line = far_line, .col = 0 });
    // The follow scroll retargets the 0.1s pixel tween; the contract here is
    // the TARGET row (landing mechanics are covered by the tween tests).
    const want_scroll_row = abs -| (rows - 1 -| @as(usize, @intCast(viewport.cursorScrollMarginRows(@intCast(rows)))));
    try std.testing.expectEqual(@as(f32, @as(f32, @floatFromInt(want_scroll_row)) * lineHeight(a)), a.workspace.editor.viewport.scroll_px_target);
}

test "d2d windowed swapchain present path works" {
    // The completion criterion for the D2D backend: presentation through a
    // flip-model swapchain (CopyResource canvas -> back buffer, then
    // Present), not the full-frame CPU readback. Needs a real window,
    // created but never shown.
    const alloc = std.testing.allocator;
    const th = theme.Theme{};
    const inst = platform.moduleHandle();
    var cls_buf: [64:0]u16 = @splat(0);
    _ = try wchar.toUtf16Z(cls_buf[0..], "focusZ_present_test");
    const wc = w.WNDCLASSW{
        .style = 0,
        .lpfnWndProc = w.DefWindowProcW,
        .hInstance = inst,
        .hCursor = null,
        .lpszClassName = @ptrCast(&cls_buf),
        .hbrBackground = null,
        .hIcon = null,
        .cbClsExtra = 0,
        .cbWndExtra = 0,
        .lpszMenuName = null,
    };
    _ = platform.registerClass(&wc);
    const hwnd = platform.createWindowEx(0, @ptrCast(&cls_buf), @ptrCast(&cls_buf), w.WS_OVERLAPPEDWINDOW, 0, 0, 340, 100, null, null, inst, null) orelse return error.Win32Failed;
    defer platform.destroyWindowRaw(hwnd);

    var r: render.Renderer = .{};
    try r.startup();
    r.tryUpgradeToD2d();
    defer r.shutdown();
    if (r.backend != .d2d) return error.SkipZigTest; // pinned to gdip
    r.attachHwnd(hwnd);
    const dc = platform.getDC(hwnd);
    defer platform.releaseDC(hwnd, dc);
    try std.testing.expect(r.resizeBackBuffer(dc, 320, 64));
    defer r.destroyBackBuffer();
    try std.testing.expect(r.swapchain != null); // windowed means swapchain
    try r.createMeasureContext(dc);
    var font_name: [64:0]u16 = @splat(0);
    _ = try wchar.toUtf16Z(font_name[0..], "Cascadia Mono");
    try r.makeResources(@ptrCast(&font_name), th);

    // Two full cycles through the real present path (flip rotates the back
    // buffer between them), then verify the canvas content survived.
    var frame: usize = 0;
    while (frame < 2) : (frame += 1) {
        try r.beginBackFrame();
        r.beginFrame();
        r.clear(th.background);
        _ = r.drawText("swap", 4, 4, r.white_brush);
        try std.testing.expect(r.present(dc, 320, 64, false));
    }
    const px = try r.readbackPixels(alloc);
    defer alloc.free(px);
    var ink: usize = 0;
    for (px) |p| {
        if ((p & 0x00FFFFFF) != (th.background & 0x00FFFFFF)) ink += 1;
    }
    if (ink <= 100) std.debug.print("swapchain frame: ink={d}\n", .{ink});
    try std.testing.expect(ink > 100);
}

test "overlay and palette input fields accept clipboard paste" {
    // Ctrl+V used to fall into the empty else of both the in-window overlay
    // key router and the palette window's wndProc — paste was dead in every
    // popup (Ctrl+F/H/G, Alt+X, Ctrl+P, Ctrl+Shift+F). Lock the field-level
    // behavior in; this roundtrips through the REAL clipboard, so running
    // the tests briefly replaces clipboard content.
    const alloc = std.testing.allocator;
    const em = @import("editor_manager.zig");
    var app_local: App = .{};
    app_local.allocator = alloc;
    const a: *App = &app_local;
    defer {
        app_local.clipboard_meta.deinit(alloc);
        app_local.workspace.buffer = undefined;
        app_local.workspace.editor = undefined;
    }

    // copy -> read roundtrip (context-free read is what the popups use).
    // The REAL clipboard is a machine-wide resource: when another process
    // wedges it (OpenClipboard denied), that is environment - probe for it
    // explicitly and skip; with the clipboard accessible, a roundtrip
    // failure IS ours and must fail the gate (the old blanket skip masked
    // exactly that, rectification round test-guard note).
    if (!platform.clipboardAccessible()) return error.SkipZigTest;
    em.clipboardCopy(a, "paste me");
    const back = em.clipboardReadText(null, alloc) orelse return error.ClipboardFailed;
    defer alloc.free(back);
    try std.testing.expectEqualStrings("paste me", back);

    // multi-line paste collapses CR/LF into spaces in single-line fields
    em.clipboardCopy(a, "foo\r\nbar");
    openOverlay(a, .find);
    overlayPaste(a);
    try std.testing.expectEqualStrings("foo bar", a.overlay.text[0..a.overlay.len]);

    // replace overlay: field 1 edits the replacement, field 0 the pattern
    openOverlay(a, .replace);
    a.overlay.field = 1;
    overlayPaste(a);
    try std.testing.expectEqualStrings("foo bar", a.overlay.replace_text[0..a.overlay.replace_len]);
    a.overlay.field = 0;
    overlayPaste(a);
    try std.testing.expectEqualStrings("foo bar", a.overlay.text[0..a.overlay.len]);

    // go-to-line takes digits
    em.clipboardCopy(a, "42");
    openOverlay(a, .go_to_line);
    overlayPaste(a);
    try std.testing.expectEqualStrings("42", a.overlay.text[0..a.overlay.len]);

    // the Y/N confirm prompt has no input field: paste is a no-op
    em.clipboardCopy(a, "Y");
    a.confirm.show();
    openOverlay(a, .confirm);
    overlayPaste(a);
    try std.testing.expectEqual(@as(usize, 0), a.overlay.len);
    a.confirm.close(.cancel);

    // palette window input line (commands mode: no window/search, pure append)
    var p: palette.Palette = .{};
    p.allocator = alloc;
    p.created = true; // bare-wired test palette (the guard is for the real create path)
    p.mode = .commands;
    p.paste();
    try std.testing.expectEqualStrings("Y", p.text_buf[0..p.text_len]);
}

test "strip cache entries are pixel buffers (Linux-port refactor)" {
    // The strip cache's canonical representation is now a tightly-packed
    // premultiplied-ARGB u32 buffer per entry; the backend "view" (GDI+
    // zero-copy wrap / D2D one-time upload) is derived at store time.
    // This is the property a Linux software compositor depends on: paint
    // a pane, then every cached strip must hold REAL pixels with ink —
    // not just a native bitmap handle. Both backends are exercised.
    const th = theme.Theme{};
    const dc = platform.getDC(null);
    defer platform.releaseDC(null, dc);

    var backend: usize = 0;
    while (backend < 2) : (backend += 1) {
        const alloc = std.testing.allocator;
        var app_local: App = .{};
        app_local.allocator = alloc;
        const a: *App = &app_local;
        defer {
            app_local.workspace.buffer = undefined;
            app_local.workspace.editor = undefined;
        }
        var buffer = try Buffer.init(alloc, repeatBytes("const alpha = 1;\n", 40));
        defer buffer.deinit();
        var editor = Editor.init(alloc, &buffer);
        defer editor.deinit();
        app_local.workspace.buffer = &buffer;
        app_local.workspace.editor = &editor;
        app_local.window.client_w = 480;
        app_local.window.client_h = 320;
        editor.setSinglePos(0);

        try app_local.renderer.startup();
        if (backend == 0) app_local.renderer.tryUpgradeToD2d();
        defer app_local.renderer.shutdown();
        try std.testing.expect(ensureBackBuffer(a, dc, app_local.window.client_w, app_local.window.client_h));
        defer destroyBackBuffer(a);
        try app_local.renderer.beginBackFrame();
        try app_local.renderer.createMeasureContext(dc);
        try app_local.renderer.makeResources(std.unicode.utf8ToUtf16LeStringLiteral("Cascadia Mono"), th);
        const pane = paneRect(a, 0);
        app_local.layout.draw_x0 = pane.x;
        app_local.layout.draw_y0 = pane.y;
        app_local.layout.draw_w = pane.w;
        app_local.layout.draw_h = pane.h;
        app_local.renderer.beginFrame();
        app_local.renderer.clear(th.background);
        drawPaneBody(a, true);
        app_local.renderer.flushGraphics();

        var entries: usize = 0;
        var pixelized: usize = 0;
        var inked: usize = 0;
        for (app_local.renderer.strip_cache) |*e| {
            if (e.view == null) continue;
            entries += 1;
            if (e.pixels) |p| {
                pixelized += 1;
                for (p) |px| {
                    if ((px & 0xFF000000) != 0) {
                        inked += 1;
                        break;
                    }
                }
            }
        }
        if (entries == 0) std.debug.print("backend {d}: no strips cached (paint did not reach strips)\n", .{backend});
        try std.testing.expect(entries > 0);
        if (app_local.renderer.backend == .d2d) {
            try std.testing.expectEqual(@as(usize, 0), pixelized);
            const frame_px = try app_local.renderer.readbackPixels(alloc);
            defer alloc.free(frame_px);
            const bg_rgb = th.background & 0x00FFFFFF;
            var frame_inked: usize = 0;
            for (frame_px) |px| {
                if ((px & 0x00FFFFFF) != bg_rgb) frame_inked += 1;
            }
            try std.testing.expect(frame_inked > 0);
        } else {
            if (pixelized != entries) std.debug.print("backend {d}: {d}/{d} entries fell back to native-only\n", .{ backend, pixelized, entries });
            try std.testing.expectEqual(entries, pixelized);
            try std.testing.expectEqual(entries, inked);
        }
    }
}

test "overlay input bar casts a shadow and border above the editor" {
    // User report: the find/replace/goto bar had no border and no shadow,
    // blending into the editor text. The paint now drops a contact shadow
    // (8 alpha bands, t^2 falloff) plus a crisp top rule above the overlay
    // stack. Pixel gate: rows just above the overlay box must differ from
    // the cleared background, a far-away control row must not.
    const th = theme.Theme{};
    const alloc = std.testing.allocator;
    var app_local: App = .{};
    app_local.allocator = alloc;
    const a: *App = &app_local;
    defer {
        app_local.clipboard_meta.deinit(alloc);
        app_local.workspace.buffer = undefined;
        app_local.workspace.editor = undefined;
    }
    var buffer = try Buffer.init(alloc, repeatBytes("some text\n", 30));
    defer buffer.deinit();
    var editor = Editor.init(alloc, &buffer);
    defer editor.deinit();
    app_local.workspace.buffer = &buffer;
    app_local.workspace.editor = &editor;
    app_local.window.client_w = 480;
    app_local.window.client_h = 320;

    try app_local.renderer.startup();
    app_local.renderer.tryUpgradeToD2d();
    defer app_local.renderer.shutdown();
    const dc = platform.getDC(null);
    defer platform.releaseDC(null, dc);
    try std.testing.expect(ensureBackBuffer(a, dc, app_local.window.client_w, app_local.window.client_h));
    defer destroyBackBuffer(a);
    try app_local.renderer.beginBackFrame();
    try app_local.renderer.createMeasureContext(dc);
    try app_local.renderer.makeResources(std.unicode.utf8ToUtf16LeStringLiteral("Cascadia Mono"), th);
    const pane = paneRect(a, 0);
    app_local.layout.draw_x0 = pane.x;
    app_local.layout.draw_y0 = pane.y;
    app_local.layout.draw_w = pane.w;
    app_local.layout.draw_h = pane.h;

    // Baseline frame WITHOUT the overlay, then the same frame with it:
    // the differential is the shadow/border's doing alone (chrome like the
    // title bar or pane rows cancels out).
    app_local.renderer.beginFrame();
    app_local.renderer.clear(th.background);
    paintFullFrame(a, app_local.window.client_w, app_local.window.client_h);
    const base_px = try app_local.renderer.readbackPixels(alloc);

    defer alloc.free(base_px);

    openOverlay(a, .find);
    try app_local.renderer.beginBackFrame(); // readback closed the draw session
    app_local.renderer.beginFrame();
    app_local.renderer.clear(th.background);
    paintFullFrame(a, app_local.window.client_w, app_local.window.client_h);
    const px = try app_local.renderer.readbackPixels(alloc);
    defer alloc.free(px);
    const wpx: usize = @intCast(app_local.window.client_w);
    const sample_x: usize = wpx / 2;

    const obox = @import("overlay.zig").box(a);
    const top: usize = @intFromFloat(obox.y);
    // shadow band just above the overlay top: the overlay changed it
    const shadow_px = px[(top - 3) * wpx + sample_x] & 0x00FFFFFF;
    const shadow_base = base_px[(top - 3) * wpx + sample_x] & 0x00FFFFFF;
    if (shadow_px == shadow_base)
        std.debug.print("overlay shadow missing at top-3: px={x} base={x}\n", .{ shadow_px, shadow_base });
    try std.testing.expect(shadow_px != shadow_base);
    // the border row itself differs from the frame without the overlay
    const border_px = px[top * wpx + sample_x] & 0x00FFFFFF;
    const border_base = base_px[top * wpx + sample_x] & 0x00FFFFFF;
    try std.testing.expect(border_px != border_base);
}

test "copy never scrolls the viewport (half-visible caret line)" {
    // User report: scrolled to the bottom with the last line half-visible,
    // Ctrl+C jumped the view down to reveal the line fully. Copy mutates
    // nothing and must never run the cursor-follow. Also locks in focus
    // semantics: no selection copies the WHOLE line — which used to be
    // unreachable (the keymap consumed Ctrl+C and did nothing without a
    // selection).
    const alloc = std.testing.allocator;
    const command_mod = @import("actions.zig");
    const em = @import("editor_manager.zig");
    var app_local: App = .{};
    app_local.allocator = alloc;
    const a: *App = &app_local;
    defer {
        app_local.clipboard_meta.deinit(alloc);
        app_local.workspace.buffer = undefined;
        app_local.workspace.editor = undefined;
    }
    var buffer = try Buffer.init(alloc, repeatBytes("hello\n", 100));
    defer buffer.deinit();
    var editor = Editor.init(alloc, &buffer);
    defer editor.deinit();
    app_local.workspace.buffer = &buffer;
    app_local.workspace.editor = &editor;
    app_local.window.client_w = 480;
    app_local.window.client_h = 320;
    app_local.renderer.line_height = 27.5;
    app_local.renderer.dpi_scale = 1.0;

    // Caret on the last text row; the viewport shows it as the partial
    // bottom row (rows = floor means the row after the last full one is
    // always cut mid-height). Line-aligned scroll, the state clampScroll
    // keeps — only the cursor-follow would move it.
    const caret_line = buffer.lineCount() - 2; // "hello" row; -1 is the empty trailing row
    editor.setSinglePos(buffer.lineColToByte(caret_line, 0));
    const rows = visibleRows(a);
    const sl: usize = caret_line - rows + 1;
    a.workspace.editor.viewport.scroll_line = sl;
    clampScroll(a);
    const settled_px = a.workspace.editor.viewport.scroll_px;
    const settled_target = a.workspace.editor.viewport.scroll_px_target;
    try std.testing.expectEqual(sl, a.workspace.editor.viewport.scroll_line); // setup: clamp keeps it

    // no selection: whole-line copy, viewport must not move
    command_mod.execute(a, .copy);
    try std.testing.expectEqual(sl, a.workspace.editor.viewport.scroll_line);
    try std.testing.expectEqual(settled_px, a.workspace.editor.viewport.scroll_px);
    try std.testing.expectEqual(settled_target, a.workspace.editor.viewport.scroll_px_target);

    // selection ending on the partial caret row: selection copied,
    // viewport must not move
    editor.setSingleSelection(buffer.lineColToByte(caret_line - 1, 0), buffer.lineColToByte(caret_line, 0));
    a.workspace.editor.viewport.scroll_line = sl;
    clampScroll(a);
    command_mod.execute(a, .copy);
    try std.testing.expectEqual(sl, a.workspace.editor.viewport.scroll_line);
    try std.testing.expectEqual(settled_px, a.workspace.editor.viewport.scroll_px);
    try std.testing.expectEqual(settled_target, a.workspace.editor.viewport.scroll_px_target);
    if (!platform.clipboardAccessible()) return error.SkipZigTest;
    const sel = em.clipboardReadText(null, alloc) orelse return error.ClipboardFailed;
    defer alloc.free(sel);
    try std.testing.expect(std.mem.indexOf(u8, sel, "hello") != null);

    // no selection on a text line copies the whole line (focus semantics)
    editor.setSinglePos(buffer.lineColToByte(caret_line, 0));
    command_mod.execute(a, .copy);
    const line = em.clipboardReadText(null, alloc) orelse return error.ClipboardFailed;
    defer alloc.free(line);
    try std.testing.expect(std.mem.indexOf(u8, line, "hello") != null);
}

test "arrow-key cursor follow starts a tween that survives afterEdit" {
    const alloc = std.testing.allocator;
    var app_local: App = .{};
    app_local.allocator = alloc;
    const a: *App = &app_local;
    defer {
        app_local.clipboard_meta.deinit(alloc);
        app_local.workspace.buffer = undefined;
        app_local.workspace.editor = undefined;
    }
    // Regression: afterEdit ran ensureCursorVisible(a, ) then clampScroll(a, );
    // clampScroll -> syncScrollPx(a, ) cancelled the cursor-chasing tween and
    // snapped px back to the stale app_local.workspace.editor.viewport.scroll_line, so holding Down moved the
    // caret off-screen without the viewport ever scrolling.
    var buffer = try Buffer.init(alloc, repeatBytes("line of text\n", 200));
    defer buffer.deinit();
    var editor = Editor.init(alloc, &buffer);
    defer editor.deinit();
    app_local.workspace.buffer = &buffer;
    app_local.workspace.editor = &editor;
    defer {
        app_local.layout.panes = .empty;
        app_local.layout.active_pane = 0;
        app_local.workspace.editor.viewport.scroll_anim_active = false;
        app_local.workspace.editor.viewport.scroll_line = 0;
        syncScrollPx(
            a,
        );
        app_local.workspace.editor.viewport.scroll_x = 0;
    }
    app_local.window.client_w = 480;
    app_local.window.client_h = 320;
    const dc = platform.getDC(null);
    defer platform.releaseDC(null, dc);
    try std.testing.expect(ensureBackBuffer(a, dc, app_local.window.client_w, app_local.window.client_h));
    defer destroyBackBuffer(
        a,
    );
    try app_local.renderer.startup();
    app_local.renderer.tryUpgradeToD2d();
    defer app_local.renderer.shutdown();
    try app_local.renderer.beginBackFrame();
    try app_local.renderer.createMeasureContext(dc);
    try app_local.renderer.makeResources(std.unicode.utf8ToUtf16LeStringLiteral("Cascadia Mono"), app_local.theme);
    app_local.viewport.char_advance = app_local.renderer.measureText("0");
    // Borrow a stack slot RECORD (updateTitle reads
    // slots.items[app_local.workspace.active].path): growing the list with the
    // testing allocator would flag its backing store as a test leak.
    var slot_borrow = [_]BufferSlot{.{ .buffer = &buffer, .editor = &editor }};
    const saved_slots = app_local.workspace.slots.items;
    defer app_local.workspace.slots.items = saved_slots;
    app_local.workspace.slots.items = slot_borrow[0..];

    app_local.workspace.editor.viewport.scroll_line = 0;
    syncScrollPx(
        a,
    );
    const rows = visibleRows(
        a,
    );
    try std.testing.expect(rows < buffer.lineCount()); // viewport smaller than file
    const below = rows + 3; // a few rows past the last visible line
    editor.setSinglePos(buffer.lineColToByte(below, 0));

    afterEdit(a, null);

    // The follow tween must still be alive with the caret row at the bottom
    // scroll margin — not cancelled and rewound to the old scroll position.
    try std.testing.expect(app_local.workspace.editor.viewport.scroll_anim_active);
    const margin: usize = @intCast(viewport.cursorScrollMarginRows(@intCast(rows)));
    const want_target = @as(f32, @floatFromInt(below -| (rows - 1 -| margin))) * lineHeight(
        a,
    );
    try std.testing.expectEqual(want_target, app_local.workspace.editor.viewport.scroll_px_target);
}

test "startup load path keeps the trailing empty row (real file)" {
    // Regression (user report): after launching with the file on the command
    // line, scrolling to the end stopped one line short; reopening via Ctrl+P
    // fixed it — the two paths disagreed about the trailing empty row.
    // Self-contained temp file in %TEMP% (fallback CWD) so test-render passes
    // from ANY working directory without depending on repo-relative paths (P3-13).
    const alloc = std.testing.allocator;
    var temp_w: [512]u16 = undefined;
    var wbuf: [1024:0]u16 = @splat(0);
    const env_name = std.unicode.utf8ToUtf16LeStringLiteral("TEMP");
    const n_env = platform.readEnv(env_name, &temp_w);
    var name_buf: [64]u8 = undefined;
    const fname = try std.fmt.bufPrint(&name_buf, "_focusz_trailing_row_{d}.txt", .{platform.queryCounter()});
    if (n_env > 0) {
        const temp_u8 = try wchar.utf16LeToUtf8AllocExact(alloc, temp_w[0..n_env]);
        defer alloc.free(temp_u8);
        const full_path = try std.fs.path.join(alloc, &.{ temp_u8, fname });
        defer alloc.free(full_path);
        _ = try wchar.toUtf16Z(wbuf[0..], full_path);
    } else {
        _ = try wchar.toUtf16Z(wbuf[0..], fname);
    }
    const fixture = "const std = @import(\"std\");\nline two\nline three with CJK: \xe4\xb8\xad\xe6\x96\x87\n\nlast non-empty\n";
    try std.testing.expect(platform.writeFile(@ptrCast(&wbuf), fixture));
    defer _ = platform.deleteFile(@ptrCast(&wbuf));

    const content = try file_io.loadFile(alloc, @ptrCast(&wbuf));
    defer alloc.free(content);
    try std.testing.expect(content.len > 0);
    try std.testing.expectEqual(@as(u8, '\n'), content[content.len - 1]);
    const norm = stripCrlf(content);
    var buf = try Buffer.init(alloc, content[0..norm.len]);
    defer buf.deinit();
    // 行数 = 磁盘换行数 + 1（文件以换行结尾时，buffer 模型保留尾部空行）。
    var newlines: usize = 0;
    for (content[0..norm.len]) |ch| {
        if (ch == '\n') newlines += 1;
    }
    try std.testing.expectEqual(@as(usize, 5), newlines);
    try std.testing.expectEqual(newlines + 1, buf.lineCount());
}

test "last line is fully visible at max scroll" {
    // Regression (user report): scrolling to the end clipped the last line
    // and left the SECOND-to-last as the bottom-most fully visible row.
    // visibleRows counted the full pane height, but rows start at padTop, so
    // it assumed one more row fits than the pane really shows.
    const alloc = std.testing.allocator;
    var app_local: App = .{};
    app_local.allocator = alloc;
    const a: *App = &app_local;
    defer {
        app_local.clipboard_meta.deinit(alloc);
        app_local.workspace.buffer = undefined;
        app_local.workspace.editor = undefined;
    }
    var buffer = try Buffer.init(alloc, repeatBytes("bottom line\n", 100));
    defer buffer.deinit();
    var editor = Editor.init(alloc, &buffer);
    defer editor.deinit();
    app_local.workspace.buffer = &buffer;
    app_local.workspace.editor = &editor;
    app_local.window.client_w = 480;
    app_local.window.client_h = 320;
    // Fractional line height like real DPI scaling (14pt * 1.2 * 200%).
    app_local.renderer.line_height = 33.6;
    app_local.renderer.dpi_scale = 2.0;

    // Wheel/drag both clamp through these; scroll far past the end.
    a.workspace.editor.viewport.scroll_line = 1_000_000;
    a.workspace.editor.viewport.scroll_px = 1e9;
    a.workspace.editor.viewport.scroll_px_target = 1e9;
    clampScroll(
        a,
    );

    const rows = visibleRows(
        a,
    );
    const r = paneRect(a, 0);
    try std.testing.expectEqual(buffer.lineCount() -| rows, a.workspace.editor.viewport.scroll_line);
    // The bottom-most visible row must end INSIDE the pane.
    const last_row_bottom = padTop(a) + @as(f32, @floatFromInt(rows)) * lineHeight(
        a,
    );
    try std.testing.expect(last_row_bottom <= r.h + 0.01);
    // And the max pixel scroll must reveal the final line's bottom edge.
    const max_px = maxScrollPx(
        a,
    );
    const content_bottom = padTop(a) + @as(f32, @floatFromInt(buffer.lineCount())) * lineHeight(
        a,
    );
    try std.testing.expect(max_px + r.h >= content_bottom - 0.01);
}

test "replace all swaps every occurrence and is undoable" {
    const alloc = std.testing.allocator;
    var app_local: App = .{};
    app_local.allocator = alloc;
    const a: *App = &app_local;
    defer {
        app_local.clipboard_meta.deinit(alloc);
        app_local.workspace.buffer = undefined;
        app_local.workspace.editor = undefined;
    }
    var buffer = try Buffer.init(alloc, "alpha beta gamma alpha\n");
    defer buffer.deinit();
    var editor = Editor.init(alloc, &buffer);
    defer editor.deinit();
    app_local.workspace.buffer = &buffer;
    app_local.workspace.editor = &editor;

    // Ctrl+H flow: find field -> committed needle, replace field -> repl
    const needle = "alpha";
    const repl = "omega";
    @memcpy(a.overlay.find_text[0..needle.len], needle);
    a.overlay.find_len = needle.len;
    @memcpy(a.overlay.replace_text[0..repl.len], repl);
    a.overlay.replace_len = repl.len;

    replaceAll(
        a,
    );
    var got: [64]u8 = undefined;
    const n1 = buffer.copyRange(0, buffer.len, &got).len;
    try std.testing.expectEqualStrings("omega beta gamma omega\n", got[0..n1]);
    try std.testing.expect(editor.dirty);

    // one undo group: a single Ctrl+Z reverts the whole replace-all
    try editor.undo();
    const n2 = buffer.copyRange(0, buffer.len, &got).len;
    try std.testing.expectEqualStrings("alpha beta gamma alpha\n", got[0..n2]);
}

test "click column mapping accounts for the pane origin" {
    // A click in the RIGHT pane must measure its column from that pane's
    // text origin (paneRect.x + gutter + pad); without r.x the caret always
    // landed at end-of-line in every non-first pane.
    const alloc = std.testing.allocator;
    var app_local: App = .{};
    app_local.allocator = alloc;
    const a: *App = &app_local;
    defer {
        app_local.workspace.buffer = undefined;
        app_local.workspace.editor = undefined;
        app_local.layout.panes = .empty;
        app_local.layout.active_pane = 0;
    }
    var buffer = try Buffer.init(alloc, repeatBytes("abcdefabcdefabcdef\n", 40));
    defer buffer.deinit();
    var editor = Editor.init(alloc, &buffer);
    defer editor.deinit();
    app_local.workspace.buffer = &buffer;
    app_local.workspace.editor = &editor;
    app_local.window.client_w = 480;
    app_local.window.client_h = 320;
    const dc = platform.getDC(null);
    defer platform.releaseDC(null, dc);
    try app_local.renderer.startup();
    app_local.renderer.tryUpgradeToD2d();
    defer app_local.renderer.shutdown();
    try app_local.renderer.createMeasureContext(dc);
    try app_local.renderer.makeResources(std.unicode.utf8ToUtf16LeStringLiteral("Cascadia Mono"), app_local.theme);
    app_local.viewport.char_advance = app_local.renderer.measureText("0");

    var panes = [_]Pane{
        .{ .editor_idx = 0 },
        .{ .editor_idx = 0 },
    };
    app_local.layout.panes.items = &panes;
    app_local.layout.active_pane = 1; // right pane (r.x = client_w/2)

    const r = paneRect(a, 1);
    const gutter = gutterWidth(
        a,
    );
    const pad = padLeft(
        a,
    );
    const line_len: usize = "abcdefabcdefabcdef".len;

    // click at the very start of the right pane's text -> col 0
    {
        const ht = widgets.editors.hitTest(a, @intFromFloat(r.x + gutter + pad + 1.0), @intFromFloat(r.y + 4.0));
        try std.testing.expectEqual(@as(usize, 0), ht.line);
        try std.testing.expect(ht.col <= 1);
    }
    // click ~3 chars in -> col around 3 (never end-of-line)
    {
        const ht = widgets.editors.hitTest(a, @intFromFloat(r.x + gutter + pad + app_local.viewport.char_advance * 3.0 + 2.0), @intFromFloat(r.y + 4.0));
        try std.testing.expect(ht.col >= 2 and ht.col <= 4);
    }
    // sanity: the same click x WITHOUT the pane offset (left pane semantics)
    // used to map past the whole line
    try std.testing.expect(line_len > 4);
}

test "clicking back to a pane after split shows its own scroll, not the other's" {
    // User repro: split right -> wheel right -> click left + wheel -> click
    // back right: the right pane showed the LEFT pane's view until scrolled.
    const alloc = std.testing.allocator;
    var app_local: App = .{};
    app_local.allocator = alloc;
    const a: *App = &app_local;
    defer {
        app_local.workspace.buffer = undefined;
        app_local.workspace.editor = undefined;
        app_local.layout.active_pane = 0;
        app_local.layout.two_vertical = false;
    }
    var buffer = try Buffer.init(alloc, repeatBytes("line number 000 of the file\n", 200));
    defer buffer.deinit();
    var editor = Editor.init(alloc, &buffer);
    defer editor.deinit();
    app_local.workspace.buffer = &buffer;
    app_local.workspace.editor = &editor;
    try app_local.workspace.slots.append(alloc, .{ .buffer = &buffer, .editor = &editor });
    defer {
        for (app_local.workspace.slots.items[1..]) |slot| {
            slot.editor.deinit();
            alloc.destroy(slot.editor);
            if (slot.path) |p| alloc.free(p);
        }
        app_local.workspace.slots.deinit(alloc);
    }
    app_local.window.client_w = 480;
    app_local.window.client_h = 320;
    const dc = platform.getDC(null);
    defer platform.releaseDC(null, dc);
    try std.testing.expect(ensureBackBuffer(a, dc, app_local.window.client_w, app_local.window.client_h));
    defer destroyBackBuffer(a);
    try app_local.renderer.startup();
    app_local.renderer.tryUpgradeToD2d();
    defer app_local.renderer.shutdown();
    try app_local.renderer.beginBackFrame();
    try app_local.renderer.createMeasureContext(dc);
    try app_local.renderer.makeResources(std.unicode.utf8ToUtf16LeStringLiteral("Cascadia Mono"), app_local.theme);
    app_local.viewport.char_advance = app_local.renderer.measureText("0");
    const mem_dc = platform.createCompatibleDC(dc);
    defer platform.deleteDC(mem_dc);

    try app_local.layout.panes.append(alloc, .{ .editor_idx = 0 });
    defer app_local.layout.panes.deinit(alloc);

    const Snap = struct {
        fn read(ma: std.mem.Allocator, app: *App) ![]u32 {
            app.renderer.flushGraphics();
            platform.gdiFlush();
            return app.renderer.readbackPixels(ma);
        }
        fn full(app: *App, hdc: w.HDC) void {
            app.window.last_input_tick = platform.nowTicks(); // caret deterministically on
            app.painter.need_full = true;
            app.painter.invalidated = false;
            app.painter.inc_pending = .none;
            paint(app, hdc);
        }
        fn wheel(app: *App, hdc: w.HDC, notches: i32) void {
            // Retarget and force-complete: the tween runs on real time
            // (qpcNow), which a test loop cannot advance — emulate the
            // user's final frame (tween landed, one incremental paint).
            var k: i32 = 0;
            while (k < notches) : (k += 1) {
                startScrollTween(app, app.workspace.editor.viewport.scroll_px_target + 120.0); // wheel down: target -= negative delta
                app.workspace.editor.viewport.scroll_px = app.workspace.editor.viewport.scroll_px_target;
                app.workspace.editor.viewport.scroll_line = @intFromFloat(@max(0.0, @floor(app.workspace.editor.viewport.scroll_px / lineHeight(app))));
                app.workspace.editor.viewport.scroll_anim_active = false;
                app.painter.invalidated = true;
                app.painter.inc_pending = .scroll;
                paint(app, hdc);
            }
        }
    };

    // 1) split right through the REAL command path: focus duplicates the
    // editor (independent viewport) over the same buffer
    splitPane(a, false);
    try std.testing.expectEqual(@as(usize, 2), a.layout.panes.items.len);
    try std.testing.expectEqual(@as(usize, 1), a.layout.active_pane);
    Snap.full(a, mem_dc);

    // 2) wheel the RIGHT pane — TWEEN FRAMES ONLY (no full paints between)
    Snap.wheel(a, mem_dc, 3);
    const right_scroll = a.workspace.editor.viewport.scroll_line;
    try std.testing.expect(right_scroll > 0);

    // 3) click LEFT (activate + full), wheel LEFT
    activatePane(a, 0);
    Snap.full(a, mem_dc);
    Snap.wheel(a, mem_dc, 2);
    const left_scroll = a.workspace.editor.viewport.scroll_line;
    try std.testing.expect(left_scroll > 0);

    // 4) click back RIGHT (activate + full) — exactly WM_LBUTTONDOWN
    activatePane(a, 1);
    Snap.full(a, mem_dc);

    const actual = try Snap.read(alloc, a);
    defer alloc.free(actual);

    // candidate A: clean render with each pane at ITS OWN scroll (correct)
    Snap.full(a, mem_dc);
    const correct = try Snap.read(alloc, a);
    defer alloc.free(correct);

    // guard: the render must match a clean paint with each pane at ITS OWN
    // editor's viewport (split = independent editors, focus semantics).
    const bw: usize = @intCast(app_local.renderer.backSize().w);
    var diff_correct: usize = 0;
    for (actual, 0..) |pa, idx| {
        if (idx % bw < bw / 2) continue; // left pane not under test
        if (pa != correct[idx]) diff_correct += 1;
    }
    try std.testing.expectEqual(@as(usize, 0), diff_correct);
}

test "wheel-scrolling the active pane in a two-pane layout repaints it" {
    // Regression (user report): after splitting, wheel-scrolling the new
    // (right) pane left the display stale until a click forced a full paint.
    // This drives the exact production sequence — two panes, right active,
    // wheel tween advanced by timer ticks through the real paint() dispatch —
    // and compares BOTH panes against a clean full render.
    const alloc = std.testing.allocator;
    var app_local: App = .{};
    app_local.allocator = alloc;
    const a: *App = &app_local;
    defer {
        app_local.workspace.buffer = undefined;
        app_local.workspace.editor = undefined;
        app_local.layout.panes = .empty;
        app_local.layout.active_pane = 0;
        app_local.layout.two_vertical = false;
    }
    var buffer_l = try Buffer.init(alloc, repeatBytes("LEFT left left left left\n", 120));
    defer buffer_l.deinit();
    var editor_l = Editor.init(alloc, &buffer_l);
    defer editor_l.deinit();
    var buffer_r = try Buffer.init(alloc, repeatBytes("RIGHT right right right\n", 120));
    defer buffer_r.deinit();
    var editor_r = Editor.init(alloc, &buffer_r);
    defer editor_r.deinit();
    app_local.workspace.buffer = &buffer_r;
    app_local.workspace.editor = &editor_r;
    try app_local.workspace.slots.append(alloc, .{ .buffer = &buffer_l, .editor = &editor_l });
    try app_local.workspace.slots.append(alloc, .{ .buffer = &buffer_r, .editor = &editor_r });
    defer app_local.workspace.slots.deinit(alloc);
    app_local.window.client_w = 480;
    app_local.window.client_h = 320;
    const dc = platform.getDC(null);
    defer platform.releaseDC(null, dc);
    try std.testing.expect(ensureBackBuffer(a, dc, app_local.window.client_w, app_local.window.client_h));
    defer destroyBackBuffer(a);
    try app_local.renderer.startup();
    app_local.renderer.tryUpgradeToD2d();
    defer app_local.renderer.shutdown();
    try app_local.renderer.beginBackFrame();
    try app_local.renderer.createMeasureContext(dc);
    try app_local.renderer.makeResources(std.unicode.utf8ToUtf16LeStringLiteral("Cascadia Mono"), app_local.theme);
    app_local.viewport.char_advance = app_local.renderer.measureText("0");

    // two side-by-side panes over the same buffer; the right one is active
    var panes = [_]Pane{
        .{ .editor_idx = 0 },
        .{ .editor_idx = 1 },
    };
    app_local.layout.panes.items = &panes;
    app_local.layout.active_pane = 1;

    const Snap = struct {
        fn read(ma: std.mem.Allocator, app: *App) ![]u32 {
            app.renderer.flushGraphics();
            platform.gdiFlush();
            return app.renderer.readbackPixels(ma);
        }
        fn clean(app: *App, hdc: w.HDC) void {
            // a full render at the CURRENT state, exactly like paintFullFrame
            // Caret deterministically on: the block caret blinks on a wall-clock
            // 5s phase (paint.zig), so a phase boundary landing between the two
            // compared frames shows up as one 11x27 caret cell per pane.
            app.window.last_input_tick = platform.nowTicks();
            app.painter.need_full = true;
            app.painter.invalidated = false;
            app.painter.inc_pending = .none;
            paint(app, hdc);
        }
    };

    // Baseline: full paint at the starting scroll (as after any real
    // invalidation — e.g. the mouse-move proximity handler).
    const mem_dc = platform.createCompatibleDC(dc);
    defer platform.deleteDC(mem_dc);
    app_local.painter.need_full = true;
    app_local.painter.invalidated = false;
    paint(a, mem_dc);

    // Wheel down over the active (right) pane: tween + timer-driven frames
    // through the REAL paint dispatch, exactly like WM_TIMER does.
    startScrollTween(a, app_local.workspace.editor.viewport.scroll_px_target - 120.0);
    var guard: usize = 0;
    while (app_local.workspace.editor.viewport.scroll_anim_active and guard < 100) : (guard += 1) {
        _ = updateScrollTween(a);
        app_local.painter.invalidated = true;
        app_local.painter.inc_pending = .scroll;
        paint(a, mem_dc);
    }
    try std.testing.expect(!app_local.workspace.editor.viewport.scroll_anim_active); // tween completed
    try std.testing.expect(app_local.workspace.editor.viewport.scroll_px_target < 120.0 + 1.0); // actually scrolled

    // The frame pump draws one final frame after the tween lands (WM_TIMER
    // keeps ticking until busy clears) — the loop above may exit with the
    // last fractional step still unrendered.
    app_local.painter.invalidated = true;
    app_local.painter.inc_pending = .scroll;
    paint(a, mem_dc);

    // Warm the strip cache with one throwaway full render: the first (cold)
    // render's directly-drawn lines differ from later cache-hit blits by
    // sub-pixel AA, so both sides of the comparison must be cache-warm.
    Snap.clean(a, mem_dc);

    const actual = try Snap.read(alloc, a);
    defer alloc.free(actual);
    Snap.clean(a, mem_dc);
    const expected = try Snap.read(alloc, a);
    defer alloc.free(expected);

    var diff_left: usize = 0;
    var diff_right: usize = 0;
    const bw: usize = @intCast(app_local.renderer.backSize().w);
    for (actual, 0..) |pa, idx| {
        if (pa != expected[idx]) {
            if (idx % bw < bw / 2) diff_left += 1 else diff_right += 1;
        }
    }
    if (diff_left > 0 or diff_right > 0) {
        var min_y: usize = 99999;
        var max_y: usize = 0;
        var min_x: usize = 99999;
        var max_x: usize = 0;
        for (actual, 0..) |pa, idx| {
            if (pa != expected[idx] and idx % bw < bw / 2) {
                const yy = idx / bw;
                const xx = idx % bw;
                if (yy < min_y) min_y = yy;
                if (yy > max_y) max_y = yy;
                if (xx < min_x) min_x = xx;
                if (xx > max_x) max_x = xx;
            }
        }
        std.debug.print("two-pane wheel: left pane {d} px differ (bbox x[{d}..{d}] y[{d}..{d}]), right pane {d}\n", .{ diff_left, min_x, max_x, min_y, max_y, diff_right });
    }
    try std.testing.expectEqual(@as(usize, 0), diff_left);
    try std.testing.expectEqual(@as(usize, 0), diff_right);
}

// ---- theme/tokenizer end-to-end (also covers the live-preview path) ----
// Live theme preview re-runs makeResources() on every arrow key, so this test
// switches themes repeatedly on the same Renderer and checks that each token
// kind really paints with its code_* theme color.

test "token kinds paint with their theme colors across theme switches" {
    const nord_src =
        \\[25]
        \\[colors]
        \\background0: 000000FF
        \\code_default: ECEFF4FF
        \\code_keyword: 81A1C1FF
        \\code_type: 8FBCBBFF
        \\code_function: 88C0D0FF
        \\code_number: D699B5FF
        \\code_comment: EBCB8BFF
        \\
    ;
    const light_src =
        \\[25]
        \\[colors]
        \\background0: FFFFFFFF
        \\code_default: 181818FF
        \\code_keyword: 0000FFFF
        \\code_type: 008000FF
        \\code_function: 800080FF
        \\code_number: FF0000FF
        \\code_comment: 416529FF
        \\
    ;
    const line = "const Foo = bar(1); // note";

    const wpx: i32 = 480;
    const hpx: i32 = 48;
    const dc = platform.getDC(null);
    defer platform.releaseDC(null, dc);
    const mem = platform.createCompatibleDC(dc);
    defer platform.deleteDC(mem);
    const bmp = platform.createCompatibleBitmap(dc, wpx, hpx);
    defer platform.deleteObject(bmp);
    const old_obj = platform.selectObject(mem, bmp);
    defer _ = platform.selectObject(mem, old_obj);

    var r: render.Renderer = .{};
    try r.startup();
    r.tryUpgradeToD2d();
    defer r.shutdown();
    try r.createForHdc(mem);
    try r.createMeasureContext(dc);

    const Probe = struct {
        fn probe(rend: *render.Renderer, mem_dc: w.HDC, bmp_: anytype, old_: anytype, w_: i32, h_: i32, text: []const u8, bg: u32) ![]u32 {
            rend.beginFrame();
            rend.clear(bg);
            var toks: [64]highlight.Token = undefined;
            const n = highlight.tokenizeLineLang(text, null, &toks);
            var x: f32 = 4;
            for (toks[0..n]) |tok| {
                const seg = text[tok.start .. tok.start + tok.len];
                _ = rend.drawText(seg, x, 4, rend.tokenBrush(tok.kind));
                x += rend.measureText(seg);
            }
            _ = render.gdip.GdipFlush(rend.graphics, render.gdip.FlushIntentionSync);
            platform.gdiFlush();
            const px = try std.testing.allocator.alloc(u32, @intCast(w_ * h_));
            errdefer std.testing.allocator.free(px);
            var info: w.BITMAPINFO = std.mem.zeroes(w.BITMAPINFO);
            info.bmiHeader.biSize = @sizeOf(w.BITMAPINFOHEADER);
            info.bmiHeader.biWidth = w_;
            info.bmiHeader.biHeight = -h_;
            info.bmiHeader.biPlanes = 1;
            info.bmiHeader.biBitCount = 32;
            info.bmiHeader.biCompression = w.BI_RGB;
            // GetDIBits requires the bitmap to be deselected first.
            _ = platform.selectObject(mem_dc, old_);
            defer _ = platform.selectObject(mem_dc, bmp_);
            if (platform.getDIBits(mem_dc, bmp_, 0, @intCast(h_), px.ptr, &info, w.DIB_RGB_COLORS) != h_)
                return error.ReadbackFailed;
            for (px) |*p| p.* &= 0x00FFFFFF; // DDB alpha byte is undefined
            return px;
        }
        fn count(px: []const u32, argb: u32) usize {
            var n: usize = 0;
            for (px) |p| {
                if (p == (argb & 0x00FFFFFF)) n += 1;
            }
            return n;
        }
    };

    // nord: keyword 81A1C1, type 8FBCBB, function 88C0D0, number D699B5,
    // comment EBCB8B - every kind must leave solid pixels behind.
    try r.makeResources(std.unicode.utf8ToUtf16LeStringLiteral("Cascadia Mono"), theme.parse(nord_src).?);
    {
        const px = try Probe.probe(&r, mem, bmp, old_obj, wpx, hpx, line, 0xFF000000);
        defer std.testing.allocator.free(px);
        for ([_]u32{ 0xFF81A1C1, 0xFF8FBCBB, 0xFF88C0D0, 0xFFD699B5, 0xFFEBCB8B }) |want| {
            try std.testing.expect(Probe.count(px, want) > 0);
        }
    }
    // Switch themes on the same renderer (exactly what live preview does per
    // keystroke): the new colors must appear and nord's must be gone.
    try r.makeResources(std.unicode.utf8ToUtf16LeStringLiteral("Cascadia Mono"), theme.parse(light_src).?);
    {
        const px = try Probe.probe(&r, mem, bmp, old_obj, wpx, hpx, line, 0xFFFFFFFF);
        defer std.testing.allocator.free(px);
        for ([_]u32{ 0xFF0000FF, 0xFF008000, 0xFF800080, 0xFFFF0000, 0xFF416529 }) |want| {
            try std.testing.expect(Probe.count(px, want) > 0);
        }
        try std.testing.expectEqual(@as(usize, 0), Probe.count(px, 0xFF81A1C1));
        try std.testing.expectEqual(@as(usize, 0), Probe.count(px, 0xFF8FBCBB));
    }
}

// ---- caret client position (the anchor the IME composition window follows) --
//
// Windows parks the IME composition window and the candidate list at ITS
// default position unless the app pins them to the caret; focusZ pins them to
// caretClientPos(). These tests pin that value twice: against the geometry
// formula and against the block the pane body actually PAINTS (pixel bbox), so
// the candidate list cannot silently drift away from the drawn caret.

/// Fixture: a 480x320 app with a real renderer + measure context (the widths
/// come from the actual font), a buffer/editor pair and a two-slot pane list.
const CaretFx = struct {
    app: App = .{},
    buffer: Buffer = undefined,
    editor: Editor = undefined,
    panes: [2]Pane = .{
        .{ .editor_idx = 0 },
        .{ .editor_idx = 0 },
    },
    dc: w.HDC = null,
    up: bool = false,

    fn setup(self: *CaretFx, text: []const u8) !void {
        const a = &self.app;
        a.allocator = std.testing.allocator;
        self.buffer = try Buffer.init(std.testing.allocator, text);
        self.editor = Editor.init(std.testing.allocator, &self.buffer);
        a.workspace.buffer = &self.buffer;
        a.workspace.editor = &self.editor;
        a.window.client_w = 480;
        a.window.client_h = 320;
        self.dc = platform.getDC(null);
        try a.renderer.startup();
        a.renderer.tryUpgradeToD2d();
        self.up = true;
        try a.renderer.createMeasureContext(self.dc);
        try a.renderer.makeResources(std.unicode.utf8ToUtf16LeStringLiteral("Cascadia Mono"), a.theme);
        a.viewport.char_advance = a.renderer.measureText("0");
    }

    fn teardown(self: *CaretFx) void {
        const a = &self.app;
        destroyBackBuffer(
            a,
        );
        if (self.up) a.renderer.shutdown();
        if (self.dc != null) platform.releaseDC(null, self.dc);
        self.editor.deinit();
        self.buffer.deinit();
        a.deferred.deinit(std.testing.allocator);
        a.clipboard_meta.deinit(std.testing.allocator);
        if (a.layout.wrap_first_row.len > 0) {
            std.heap.page_allocator.free(a.layout.wrap_first_row);
            a.layout.wrap_first_row = &.{};
        }
        a.workspace.buffer = undefined;
        a.workspace.editor = undefined;
        a.layout.panes = .empty;
        a.layout.active_pane = 0;
        a.layout.two_vertical = false;
        a.layout.line_wrap = false;
    }

    /// What paintFullFrame does to the transient layout clone before it calls
    /// drawPaneBody for the active pane.
    fn syncLayout(self: *CaretFx) void {
        const a = &self.app;
        const r = paneRect(a, a.layout.active_pane);
        a.layout.draw_x0 = r.x;
        a.layout.draw_y0 = r.y;
        a.layout.draw_w = r.w;
        a.layout.draw_h = r.h;
        a.workspace.editor.viewport.scroll_yoff = activePaneYOff(a);
    }

    /// Paint the active pane body into the back buffer and return its pixels
    /// (top-down, alpha byte masked off).
    fn paintAndRead(self: *CaretFx) ![]u32 {
        const a = &self.app;
        if (!ensureBackBuffer(a, self.dc, a.window.client_w, a.window.client_h)) return error.NoBackBuffer;
        try a.renderer.beginBackFrame();
        a.renderer.beginFrame();
        a.renderer.clear(a.theme.background);
        self.syncLayout();
        drawPaneBody(a, true);
        a.renderer.flushGraphics();
        platform.gdiFlush();
        const px = try a.renderer.readbackPixels(std.testing.allocator);
        for (px) |*p| p.* &= 0x00FFFFFF;
        return px;
    }
};

/// Bounding box of the pixels carrying an exact opaque color.
const ColorBox = struct { min_x: usize = 0, min_y: usize = 0, max_x: usize = 0, max_y: usize = 0, count: usize = 0 };
fn colorBox(px: []const u32, wpx: usize, argb: u32) ColorBox {
    const want = argb & 0x00FFFFFF;
    var b = ColorBox{
        .min_x = std.math.maxInt(usize),
        .min_y = std.math.maxInt(usize),
        .max_x = 0,
        .max_y = 0,
        .count = 0,
    };
    for (px, 0..) |p, i| {
        if (p != want) continue;
        const x = i % wpx;
        const y = i / wpx;
        if (x < b.min_x) b.min_x = x;
        if (x > b.max_x) b.max_x = x;
        if (y < b.min_y) b.min_y = y;
        if (y > b.max_y) b.max_y = y;
        b.count += 1;
    }
    return b;
}

test "caret client position matches the painted cursor block" {
    // Geometry AND pixels: caretClientPos() is the point the IME window is
    // pinned to, so it must equal the cursor block's top-left, gutter/pad and
    // the line offset included.
    var fx: CaretFx = .{};
    try fx.setup(repeatBytes("hello world abcdefgh\n", 40));
    defer fx.teardown();
    const a = &fx.app;
    const line: usize = 2;
    const line_start = a.workspace.buffer.lineColToByte(line, 0);
    // End of line: the block is drawn over nothing, so its pixels stay solid
    // (mid-line the character is repainted on top of it).
    const col = a.workspace.buffer.lineLenNoNewline(line);
    a.workspace.editor.setSinglePos(line_start + col);

    const r = paneRect(a, 0);
    const want_x = r.x + gutterWidth(a) + padLeft(a) - a.workspace.editor.viewport.scroll_x +
        viewport.measurePrefixBytes(a, line_start, col);
    const want_y = r.y + padTop(a) + @as(f32, @floatFromInt(line)) * lineHeight(a);
    const got = caretClientPos(a);
    try std.testing.expectEqual(@as(i32, @intFromFloat(@floor(want_x))), got.x);
    try std.testing.expectEqual(@as(i32, @intFromFloat(@floor(want_y))), got.y);

    a.window.last_input_tick = platform.nowTicks(); // 5s blink cycle: force visible
    const px = try fx.paintAndRead();
    defer std.testing.allocator.free(px);
    const bw: usize = @intCast(a.renderer.backSize().w);
    const box = colorBox(px, bw, a.theme.cursor);
    try std.testing.expect(box.count > 0);
    // The anchor IS the block's first pixel. Both D2D and the anchor floor the
    // float position, so that backend matches exactly; the GDI+ fallback paints
    // its rectangles half a pixel down-right (an integral fillRect(10,12,20,8)
    // lands on solid pixels (11,13) there, measured with a probe), so on that
    // backend the block may sit one pixel away - the candidate window is a
    // separate top-level window, where 1px is invisible.
    const tol: usize = if (a.renderer.backend == .d2d) 0 else 1;
    const dx = if (box.min_x >= @as(usize, @intCast(got.x))) box.min_x - @as(usize, @intCast(got.x)) else @as(usize, @intCast(got.x)) - box.min_x;
    const dy = if (box.min_y >= @as(usize, @intCast(got.y))) box.min_y - @as(usize, @intCast(got.y)) else @as(usize, @intCast(got.y)) - box.min_y;
    try std.testing.expect(dx <= tol and dy <= tol);
    // Block size: default caret width (9 * dpi_scale, no character after it)
    // and one line height. 1px of slack: the rasterizer's edge pixel, and on
    // the GDI+ backend the half-pixel offset above eats one row/column.
    const block_w: f32 = @floatFromInt(box.max_x - box.min_x + 1);
    const block_h: f32 = @floatFromInt(box.max_y - box.min_y + 1);
    try std.testing.expect(@abs(block_w - 9.0 * a.renderer.dpi_scale) <= 2.0);
    try std.testing.expect(@abs(block_h - lineHeight(
        a,
    )) <= 2.0);
}

test "caret client position follows the active pane origin in a split" {
    // A regression guard for the pre-fix symptom: everything was anchored at
    // the window origin, so in a split the candidate list belonged to the
    // wrong pane's corner.
    var fx: CaretFx = .{};
    try fx.setup(repeatBytes("0123456789 abcdefghij\n", 40));
    defer fx.teardown();
    const a = &fx.app;
    a.layout.panes.items = &fx.panes;
    a.layout.active_pane = 1;
    const line: usize = 3;
    const col: usize = 4;
    a.workspace.editor.setSinglePos(a.workspace.buffer.lineColToByte(line, col));
    const line_start = a.workspace.buffer.lineColToByte(line, 0);
    const prefix = viewport.measurePrefixBytes(a, line_start, col);

    // side by side: the right pane starts at client_w/2
    a.layout.two_vertical = false;
    {
        const r = paneRect(a, 1);
        const got = caretClientPos(a);
        try std.testing.expectEqual(@as(i32, @intFromFloat(@floor(r.x + gutterWidth(a) + padLeft(a) + prefix))), got.x);
        try std.testing.expectEqual(@as(i32, @intFromFloat(@floor(r.y + padTop(a) + @as(f32, @floatFromInt(line)) * lineHeight(a)))), got.y);
        try std.testing.expect(got.x > @as(i32, @intFromFloat(r.x)));
    }
    // stacked: the bottom pane starts at half the text area height
    a.layout.two_vertical = true;
    {
        const r = paneRect(a, 1);
        const got = caretClientPos(a);
        try std.testing.expectEqual(@as(i32, @intFromFloat(@floor(r.x + gutterWidth(a) + padLeft(a) + prefix))), got.x);
        try std.testing.expectEqual(@as(i32, @intFromFloat(@floor(r.y + padTop(a) + @as(f32, @floatFromInt(line)) * lineHeight(a)))), got.y);
        try std.testing.expect(got.y > @as(i32, @intFromFloat(r.y)));
    }
}

test "caret client position tracks the gutter toggle and horizontal scroll" {
    var fx: CaretFx = .{};
    try fx.setup(repeatBytes("aa bb cc dd ee ff\n", 40));
    defer fx.teardown();
    const a = &fx.app;
    a.workspace.editor.setSinglePos(a.workspace.buffer.lineColToByte(1, 6));

    a.window.show_line_numbers = true;
    const with_gutter = caretClientPos(a);
    a.window.show_line_numbers = false;
    const no_gutter = caretClientPos(a);
    try std.testing.expectEqual(@as(i32, @intFromFloat(@floor(52.0 * a.renderer.dpi_scale))), with_gutter.x - no_gutter.x);
    a.window.show_line_numbers = true;

    a.workspace.editor.viewport.scroll_x = 30.0;
    const scrolled = caretClientPos(a);
    try std.testing.expectEqual(with_gutter.x - 30, scrolled.x);
    try std.testing.expectEqual(with_gutter.y, scrolled.y); // horizontal scroll never moves the row
}

test "caret client position uses the wrap segment row" {
    // Soft wrap: the caret's VISUAL row is the wrap segment, not the logical
    // line, or the candidate list would sit rows above the caret.
    var fx: CaretFx = .{};
    try fx.setup(repeatBytes("abcdefghij", 12) ++ "\n" ++ repeatBytes("x\n", 30));
    defer fx.teardown();
    const a = &fx.app;
    a.layout.line_wrap = true;
    fx.syncLayout(); // wrapTextWidth reads layout.draw_w (paintFullFrame sets it)
    const text_w = viewport.wrapTextWidth(a);
    var content_buf: [8192]u8 = undefined;
    const content = a.workspace.buffer.lineSlice(0, &content_buf);
    var starts: [256]usize = undefined;
    const nsegs = viewport.wrapSegments(a, content, text_w, &starts);
    try std.testing.expect(nsegs >= 2); // 120 chars vs the estimated chars-per-row
    const seg = @min(nsegs - 1, 2);
    a.workspace.editor.setSinglePos(a.workspace.buffer.lineColToByte(0, starts[seg] + 1));
    const lc = a.workspace.buffer.byteToLineCol(a.workspace.editor.primary().cursor);
    try std.testing.expectEqual(@as(usize, seg), caretRowOffset(a, lc));

    const r = paneRect(a, 0);
    const base = r.y + padTop(a);
    const want_y = base + @as(f32, @floatFromInt(seg)) * lineHeight(a);
    try std.testing.expectEqual(@as(i32, @intFromFloat(@floor(want_y))), caretClientPos(a).y);

    // Without wrap the same caret is on visual row 0 - the wrap row really is
    // what the anchor follows.
    a.layout.line_wrap = false;
    try std.testing.expectEqual(@as(i32, @intFromFloat(@floor(base))), caretClientPos(a).y);
}

test "caret x resets to the wrap segment start when crossing a wrap boundary" {
    // User report: 折行后光标移到行末再右移，到了下一行但横向位置还在折行前
    // 的地方. The caret x used to measure the prefix from the LINE START, so
    // a caret one char into segment k sat (k segments) too far right. It must
    // measure within the segment: one char into segment 1 = one char from the
    // text origin. caretClientPos is the shared geometry (paint + IME anchor).
    var fx: CaretFx = .{};
    try fx.setup(repeatBytes("abcdefghij", 12) ++ "\n" ++ repeatBytes("x\n", 30));
    defer fx.teardown();
    const a = &fx.app;
    a.layout.line_wrap = true;
    fx.syncLayout();
    const text_w = viewport.wrapTextWidth(a);
    var content_buf: [8192]u8 = undefined;
    const content = a.workspace.buffer.lineSlice(0, &content_buf);
    var starts: [256]usize = undefined;
    const nsegs = viewport.wrapSegments(a, content, text_w, &starts);
    try std.testing.expect(nsegs >= 2);
    const seg = 1;
    a.workspace.editor.setSinglePos(a.workspace.buffer.lineColToByte(0, starts[seg] + 1)); // one char into segment 1

    const r = paneRect(a, 0);
    const text_left = r.x + gutterWidth(a) + padLeft(a);
    const want_x = @floor(text_left + a.renderer.measureText("a")); // one char into the segment
    const got = caretClientPos(a).x;
    if (@abs(@as(i32, got) - @as(i32, @intFromFloat(want_x))) > 2) {
        std.debug.print("wrap caret x: got {d}, want ~{d} (segment start {d})\n", .{ got, @as(i32, @intFromFloat(want_x)), starts[seg] });
    }
    try std.testing.expect(@abs(@as(i32, got) - @as(i32, @intFromFloat(want_x))) <= 2);
}

test "caret client position keeps the sub-row scroll remainder" {
    // During the wheel tween the content sits on a fractional pixel; the IME
    // anchor must carry that remainder, otherwise the candidate list lags a
    // row behind while the view slides.
    var fx: CaretFx = .{};
    try fx.setup(repeatBytes("line abcdefghij\n", 60));
    defer fx.teardown();
    const a = &fx.app;
    const lh = lineHeight(a);
    const scroll_rows: usize = 3;
    a.workspace.editor.viewport.scroll_line = scroll_rows;
    a.workspace.editor.viewport.scroll_px = @as(f32, @floatFromInt(scroll_rows)) * lh + lh * 0.5;
    a.workspace.editor.setSinglePos(a.workspace.buffer.lineColToByte(scroll_rows + 1, 2));
    const yoff = activePaneYOff(a);
    try std.testing.expectApproxEqAbs(-lh * 0.5, yoff, 0.001);

    const r = paneRect(a, 0);
    const base = r.y + padTop(a);
    try std.testing.expectEqual(@as(i32, @intFromFloat(@floor(base + lh + yoff))), caretClientPos(a).y);
    // ... and that is strictly above the whole-row position (the remainder is
    // applied, not truncated away).
    try std.testing.expect(caretClientPos(a).y < @as(i32, @intFromFloat(@floor(base + lh))));
}

test "IME anchor sync only pushes when the caret moved" {
    // The IME composition window / candidate list follow the caret, but the
    // IMM calls must not run on every frame: syncImePos caches the position it
    // last pushed. The fixture has no HWND, so what is pinned here is the
    // cache and the return value every caller uses.
    var fx: CaretFx = .{};
    try fx.setup(repeatBytes("hello world abcdefgh\n", 40));
    defer fx.teardown();
    const a = &fx.app;
    a.workspace.editor.setSinglePos(a.workspace.buffer.lineColToByte(3, 2));

    // Outside a composition the per-frame syncs cost NOTHING: no measurement,
    // no IMM call (this gate is what keeps wheel scrolling / scrollbar dragging
    // free of IME work).
    try std.testing.expect(!syncImePos(a, false));
    a.window.ime_composing = true;

    try std.testing.expect(!a.window.ime_anchor_valid);
    try std.testing.expect(syncImePos(a, false)); // nothing cached yet: push
    const pos = caretClientPos(a);
    try std.testing.expectEqual(pos.x, a.window.ime_anchor_x);
    try std.testing.expectEqual(pos.y, a.window.ime_anchor_y);
    try std.testing.expect(!syncImePos(a, false)); // caret unmoved: skip IMM
    try std.testing.expect(syncImePos(a, true)); // forced (composition starts)

    // Typing / arrows move the caret: the anchor follows.
    a.workspace.editor.setSinglePos(a.workspace.editor.primary().cursor + 1);
    try std.testing.expect(syncImePos(a, false));
    try std.testing.expect(caretClientPos(a).x != pos.x);

    // The wheel tween leaves the content on a fractional pixel; the anchor
    // must move with it (one whole pixel here) instead of staying put.
    const before = a.window.ime_anchor_y;
    a.workspace.editor.viewport.scroll_px = 1.0;
    try std.testing.expect(syncImePos(a, false));
    try std.testing.expectEqual(before - 1, a.window.ime_anchor_y);
}

test "the scrollbar hold skips repaints until the fade starts" {
    // The 1s post-scroll hold used to repaint ~60 identical, vsync-blocked
    // frames per second (measured: 152 frames for one wheel burst, 112 of them
    // scrollbar-only). Nothing can change during the hold, so the frame pump
    // must skip the paint - and must still notice the expiry that starts the
    // fade (that transition is what sbPaintNeeded runs sbOpacity for).
    var fx: CaretFx = .{};
    try fx.setup(repeatBytes("hello world abcdefgh\n", 40));
    defer fx.teardown();
    const a = &fx.app;
    viewport.noteScrollActivity(a);
    try std.testing.expect(a.viewport.sb_hold_until != 0);
    try std.testing.expect(!viewport.sbPaintNeeded(a)); // hold: no pixels can change
    a.viewport.sb_hold_until = 1; // ... until the hold expires
    try std.testing.expect(viewport.sbPaintNeeded(a));
    try std.testing.expect(a.viewport.sb_fade_active); // the fade just started
}
test "IME positioning no-ops without a window and survives a real HWND" {
    // Machines without an IME, the palette/notify popups (separate windows)
    // and every headless test app walk this path: no HWND or no input context
    // must never crash or hang. The real-HWND half is a smoke test - whether
    // an input context exists depends on the installed IMEs, so the probe is
    // printed as evidence rather than asserted - but BOTH calls run.
    platform.setImeCompositionPos(.{}, 10, 20); // empty handle: silent no-op
    try std.testing.expect(!platform.imeCompositionPosSupported(.{}));

    const inst = platform.moduleHandle();
    var cls_buf: [64:0]u16 = @splat(0);
    _ = try wchar.toUtf16Z(cls_buf[0..], "focusZ_ime_test");
    const wc = w.WNDCLASSW{
        .style = 0,
        .lpfnWndProc = w.DefWindowProcW,
        .hInstance = inst,
        .hCursor = null,
        .lpszClassName = @ptrCast(&cls_buf),
        .hbrBackground = null,
        .hIcon = null,
        .cbClsExtra = 0,
        .cbWndExtra = 0,
        .lpszMenuName = null,
    };
    _ = platform.registerClass(&wc);
    const hwnd = platform.createWindowEx(0, @ptrCast(&cls_buf), @ptrCast(&cls_buf), w.WS_OVERLAPPEDWINDOW, 0, 0, 200, 80, null, null, inst, null) orelse return error.Win32Failed;
    defer platform.destroyWindowRaw(hwnd);
    const win = platform.Window{ .handle = hwnd };
    const supported = platform.imeCompositionPosSupported(win);
    platform.setImeCompositionPos(win, 12, 34);
    platform.setImeCompositionPos(win, 400, 300);
    platform.setImeCompositionPos(win, -5, -5); // off-client point: harmless
    // The calls above must not have leaked or broken the context.
    try std.testing.expectEqual(supported, platform.imeCompositionPosSupported(win));

    // The composition FONT really reaches the IME (reading it back proves the
    // LOGFONT was accepted, not merely that the setter ran): the user report
    // "the pinyin is very small" means lfHeight must be the editor's pixel size.
    if (supported) {
        var face_buf: [16]u16 = undefined;
        const face = try std.unicode.utf8ToUtf16Le(&face_buf, "Consolas");
        platform.setImeCompositionFont(win, face_buf[0..face], 37);
        var lf: w.LOGFONTW = undefined;
        try std.testing.expect(platform.imeCompositionFont(win, &lf));
        try std.testing.expectEqual(@as(i32, -37), lf.lfHeight);
        var n: usize = 0;
        while (n < lf.lfFaceName.len and lf.lfFaceName[n] != 0) : (n += 1) {}
        try std.testing.expectEqual(face, n);
        try std.testing.expectEqualSlices(u16, face_buf[0..face], lf.lfFaceName[0..face]);
        var face_utf8: [96]u8 = undefined;
        const face_bytes = wchar.utf16LeToUtf8Bounded(&face_utf8, lf.lfFaceName[0..n]) catch 0;
        try std.testing.expectEqualStrings("Consolas", face_utf8[0..face_bytes]);
    }
}
test "IME anchor follows the overlay input row while an overlay is open" {
    // Ctrl+F / Ctrl+H / Ctrl+G type into an IN-WINDOW row, not into the pane:
    // the composition window must sit on that row (user report: the other
    // widgets still show the same problem).
    var fx: CaretFx = .{};
    try fx.setup(repeatBytes("hello world abcdefgh\n", 40));
    defer fx.teardown();
    const a = &fx.app;
    a.window.ime_composing = true;
    const editor_pos = caretClientPos(a);
    try std.testing.expect(editor_pos.y < 100); // pane row, near the top

    openOverlay(a, .find);
    const find_pos = caretClientPos(a);
    // the input bar sits at the bottom of the client area, above the status bar
    try std.testing.expect(find_pos.y > a.window.client_h - 90);
    try std.testing.expect(find_pos.y < a.window.client_h);
    try std.testing.expect(find_pos.y != editor_pos.y);

    // typed filter text pushes the caret right, same row
    a.overlay.text[0] = 'c';
    a.overlay.text[1] = 'o';
    a.overlay.len = 2;
    const typed = caretClientPos(a);
    try std.testing.expect(typed.x > find_pos.x);
    try std.testing.expectEqual(find_pos.y, typed.y);

    // the replace overlay's SECOND field is the stacked row above it
    openOverlay(a, .replace);
    a.overlay.field = 1;
    const rep_pos = caretClientPos(a);
    try std.testing.expect(rep_pos.y < find_pos.y);

    // the confirm prompt has no field: the editor caret is the anchor again
    a.overlay.kind = .confirm;
    try std.testing.expectEqual(editor_pos.y, caretClientPos(a).y);
    a.overlay.kind = .none;
}

test "status bar text is vertically centered" {
    // User report: the status bar text sat low (a sb_h*0.12 nudge put the
    // glyph box bottom past the bar's bottom edge). The bar is 0.9x the
    // line grid; drawText's y is the top of a line_height cell, so centering
    // means (sb_h - line_height)*0.5. Pixel lock: the INK bounding box of a
    // descender-free sample must sit centered in the bar (tolerance 3px —
    // digits' cap ink rides ~1-2px above the box center) and must not cross
    // either bar edge.
    var fx: CaretFx = .{};
    try fx.setup(repeatBytes("hello world abcdefgh\n", 40));
    defer fx.teardown();
    const a = &fx.app;
    a.window.show_status_bar = true;

    if (!ensureBackBuffer(a, fx.dc, a.window.client_w, a.window.client_h)) return error.NoBackBuffer;
    try a.renderer.beginBackFrame();
    a.renderer.beginFrame();
    a.renderer.clear(a.theme.background);
    fx.syncLayout();
    const sb_h = viewport.statusBarHeight(a);
    try std.testing.expect(sb_h > 0);
    @import("paint.zig").paintStatusBar(a, a.window.client_w, a.window.client_h);
    a.renderer.flushGraphics();
    platform.gdiFlush();
    const px = try a.renderer.readbackPixels(std.testing.allocator);
    defer std.testing.allocator.free(px);
    const bw: usize = @intCast(a.renderer.backSize().w);
    const bh: usize = @intCast(a.renderer.backSize().h);

    // Ink scan across the bar's TEXT rows only, against the BAR's own
    // background (theme.overlay_bg — the bar is painted with overlay_bg_brush,
    // NOT theme.background; comparing against the editor background reads the
    // whole bar as "ink" and the test degenerates to a no-op). Skip the 1px
    // top separator rule (gutter brush at bar_top) and its AA halo. Left
    // text region only (right side has the filename block on the same row).
    const bar_top: usize = @intFromFloat(@as(f32, @floatFromInt(bh)) - sb_h);
    const scan_from = bar_top + 2;
    const bar_bg = a.theme.overlay_bg & 0x00FFFFFF;
    var min_y: usize = std.math.maxInt(usize);
    var max_y: usize = 0;
    for (scan_from..bh) |y| {
        var x: usize = 0;
        while (x < bw / 2) : (x += 1) {
            if ((px[y * bw + x] & 0x00FFFFFF) != bar_bg) {
                if (y < min_y) min_y = y;
                if (y > max_y) max_y = y;
                break;
            }
        }
    }
    try std.testing.expect(max_y > min_y); // there IS text
    try std.testing.expect(max_y - min_y < @as(usize, @intFromFloat(sb_h))); // ink is not the whole bar
    const ink_top_f: f32 = @floatFromInt(min_y);
    const ink_bot_f: f32 = @floatFromInt(max_y + 1);
    const bar_top_f: f32 = @as(f32, @floatFromInt(bh)) - sb_h;
    const center_off = (ink_top_f + ink_bot_f) * 0.5 - (bar_top_f + @as(f32, @floatFromInt(bh))) * 0.5;
    try std.testing.expect(@abs(center_off) < 3.0);
    try std.testing.expect(min_y >= scan_from); // no ink above the text rows
    try std.testing.expect(max_y < bh); // no ink below the client
}

test "palette command count agrees with the bilingual filter (zh input)" {
    // The palette omission bug: itemCount tested only the English name
    // while filteredCommands scored both — a Chinese pattern matched N
    // entries but counted 0, so clampScroll gated scrolling/selection to
    // nothing and entries were unreachable. Both now share commandScore.
    const i18n = @import("i18n.zig");
    const prev = i18n.lang;
    defer i18n.lang = prev;
    i18n.lang = .zh;
    var p: palette.Palette = .{};
    p.mode = .commands;
    const pat = "保存";
    @memcpy(p.text_buf[0..pat.len], pat);
    p.text_len = pat.len;
    var list: [palette.max_results]commands.Command = undefined;
    const ranked = p.filteredCommands(&list);
    try std.testing.expect(ranked > 0); // the filter finds zh display names
    try std.testing.expectEqual(ranked, p.matchCount()); // the count agrees
    // and the matched entry really is the save command
    try std.testing.expectEqual(commands.CommandId.save, list[0].id);
}

test "palette IME anchor sits on the palette's own input row" {
    // The palette is a separate top-level window with its own renderer and its
    // own coordinates; its composition window has to be pinned there.
    var fx: CaretFx = .{};
    try fx.setup(repeatBytes("hello\n", 10));
    defer fx.teardown();
    const a = &fx.app;
    var p: palette.Palette = .{};
    try p.renderer.startup();
    defer p.renderer.shutdown();
    try p.renderer.createMeasureContext(fx.dc);
    try p.renderer.makeResources(std.unicode.utf8ToUtf16LeStringLiteral("Cascadia Mono"), a.theme);
    p.mode = .commands;

    const empty = p.inputCaretPos();
    try std.testing.expect(empty.x > 0 and empty.y > 0);
    p.text_buf[0] = 'a';
    p.text_buf[1] = 'b';
    p.text_len = 2;
    const typed = p.inputCaretPos();
    try std.testing.expect(typed.x > empty.x); // the caret follows the text
    try std.testing.expectEqual(empty.y, typed.y); // same row

    // a wider prompt shifts it (one prompt table, shared with paint)
    p.mode = .search; // 'Search: ' is wider than the command arrow
    try std.testing.expect(p.inputCaretPos().x > typed.x);

    // the palette's own font metrics feed the composition font
    try std.testing.expect(p.renderer.imeFontHeight() > 0);
    try std.testing.expect(p.renderer.imeFamily().len > 0);
    p.syncIme(); // no window in this test: must be a silent no-op
}

/// Glyph ink inside a client rect: bright pixels (the theme background is
/// 0x0D0D0D and the row highlights are dark, text art is bright).
fn brightInk(pixels: []const u32, wpx: usize, x0: usize, y0: usize, x1: usize, y1: usize) usize {
    var n: usize = 0;
    var y = y0;
    while (y < y1 and y < pixels.len / wpx) : (y += 1) {
        var x = x0;
        while (x < x1) : (x += 1) {
            const p = pixels[y * wpx + x] & 0x00FFFFFF;
            const sum = (p & 0xFF) + ((p >> 8) & 0xFF) + ((p >> 16) & 0xFF);
            if (sum > 300) n += 1;
        }
    }
    return n;
}

test "a full repaint after a focus loss keeps the last line's pixels on screen" {
    // Pixel half of the user report (2026-09-10): with the caret on the last
    // line of the file, the editor window losing the focus hid that last line -
    // only the second-to-last stayed at the bottom. The focus loss never moved
    // the viewport; it forced the next FULL repaint, which drew what the scroll
    // tween's LANDING had left behind: scroll_line one row short of max_scroll
    // while scroll_px sat exactly ON the max_scroll row boundary, so the paint
    // covered rows [max_scroll-1, max_scroll+rows-2] and never drew the last
    // line. State half, same geometry, without a renderer: main.zig
    // "the cursor-follow tween lands on the last row and a focus loss leaves it
    // there".
    var fx: CaretFx = .{};
    try fx.setup(repeatBytes("line of text\n", 1110) ++ "THE LAST LINE");
    defer fx.teardown();
    const a = &fx.app;
    a.window.client_w = 700;
    a.window.client_h = 1529;
    a.renderer.line_height = 55.138466;
    a.renderer.dpi_scale = 2.0;
    // Borrow a stack slot RECORD (afterEdit -> updateTitle reads
    // slots.items[active].path).
    var slot_borrow = [_]BufferSlot{.{ .buffer = &fx.buffer, .editor = &fx.editor }};
    const saved_slots = a.workspace.slots.items;
    defer a.workspace.slots.items = saved_slots;
    a.workspace.slots.items = slot_borrow[0..];
    defer a.workspace.editor.viewport.scroll_anim_active = false;

    const rows = visibleRows(a);
    try std.testing.expectEqual(@as(usize, 26), rows);
    const last_line = a.workspace.buffer.lineCount() - 1;
    // Ctrl+End, exactly like the user: caret to the end, the cursor follow
    // starts the 0.1s chase tween.
    a.workspace.editor.setSinglePos(a.workspace.buffer.len);
    afterEdit(a, null);
    a.workspace.editor.viewport.scroll_anim_t0 = qpcNow() -| (viewport.qpcFreqCached(a) / 4);
    _ = updateScrollTween(a);

    // The row of the last line, in client pixels, exactly as the paint places
    // it (row index below the first visible row + the sub-row offset).
    const r = paneRect(a, 0);
    const row_off = last_line - a.workspace.editor.viewport.scroll_line;
    const row_y = r.y + padTop(a) + @as(f32, @floatFromInt(row_off)) * lineHeight(a) + activePaneYOff(a);
    const y0: usize = @intFromFloat(@ceil(row_y));
    const y1: usize = @intFromFloat(@floor(@min(row_y + lineHeight(a) - 1.0, r.y + r.h - 1.0)));
    a.window.last_input_tick = platform.nowTicks(); // caret visible (5s blink)
    const before = try fx.paintAndRead();
    defer std.testing.allocator.free(before);
    const bw: usize = @intCast(a.renderer.backSize().w);
    const x0: usize = @as(usize, @intFromFloat(viewport.textOriginX(a))) + 40; // past the caret block
    const x1: usize = @min(bw - 60, x0 + 400); // and short of the scrollbar column
    // Gutter band of the SAME row: the line number is drawn there for every row
    // the paint covers and nothing else is (the caret block sits right of the
    // gutter), so it is an exact witness of "this row was drawn at all".
    const gx0: usize = 20;
    const gx1: usize = @as(usize, @intFromFloat(gutterWidth(a))) - 8;
    const ink_before = brightInk(before, bw, x0, y0, x1, y1);
    const gut_before = brightInk(before, bw, gx0, y0, gx1, y1);
    // 1) PIXEL: the last line is on screen (pre-fix: scroll_line was 1084, the
    //    paint covered rows 1084..1109, so this row carried no line number and
    //    no text at all).
    try std.testing.expect(gut_before > 30); // the row exists (gutter number)
    try std.testing.expect(ink_before > 200); // and so does the line's text
    // 2) STATE: the landing sits ON max scroll and row and pixel agree.
    try std.testing.expectEqual(a.workspace.buffer.lineCount() - rows, a.workspace.editor.viewport.scroll_line);
    try std.testing.expectEqual(a.workspace.editor.viewport.scroll_line, viewport.rowFromPx(a, a.workspace.editor.viewport.scroll_px));
    // 3) GEOMETRY: the last line's row ends INSIDE the pane (nothing is clipped
    //    away at max scroll).
    try std.testing.expect(row_y + lineHeight(a) <= r.y + r.h + 0.01);

    // Losing the focus (the real handler), then the full repaint the exposure
    // triggers: the row must still be there, unchanged.
    onKillFocus(a);
    a.window.last_input_tick = platform.nowTicks();
    const after = try fx.paintAndRead();
    defer std.testing.allocator.free(after);
    const ink_after = brightInk(after, bw, x0, y0, x1, y1);
    const gut_after = brightInk(after, bw, gx0, y0, gx1, y1);
    try std.testing.expect(gut_after > 30);
    try std.testing.expect(ink_after > 200);
    // Byte-for-byte the same row: the focus loss moved NOTHING.
    try std.testing.expectEqual(ink_before, ink_after);
    try std.testing.expectEqual(gut_before, gut_after);
    try std.testing.expectEqual(a.workspace.buffer.lineCount() - rows, a.workspace.editor.viewport.scroll_line);
}

test "hit test columns never land inside a UTF-8 sequence" {
    // Adversarial review r2, P0-9: the column walk counted UTF-16 CODE UNITS
    // as code points, so an emoji counted as 6 UTF-8 bytes and the caret could
    // stop between its surrogate halves - Backspace then deleted half of it
    // and a save wrote invalid UTF-8. Every column must be a real boundary.
    const alloc = std.testing.allocator;
    var app_local: App = .{};
    app_local.allocator = alloc;
    const a: *App = &app_local;
    defer {
        app_local.workspace.buffer = undefined;
        app_local.workspace.editor = undefined;
        app_local.layout.panes = .empty;
        app_local.layout.active_pane = 0;
    }
    var buffer = try Buffer.init(alloc, "\u{1F600}\u{6F22}x\n"); // emoji + CJK + ascii
    defer buffer.deinit();
    var editor = Editor.init(alloc, &buffer);
    defer editor.deinit();
    app_local.workspace.buffer = &buffer;
    app_local.workspace.editor = &editor;
    app_local.window.client_w = 480;
    app_local.window.client_h = 320;
    const dc = platform.getDC(null);
    defer platform.releaseDC(null, dc);
    try app_local.renderer.startup();
    app_local.renderer.tryUpgradeToD2d();
    defer app_local.renderer.shutdown();
    try app_local.renderer.createMeasureContext(dc);
    try app_local.renderer.makeResources(std.unicode.utf8ToUtf16LeStringLiteral("Cascadia Mono"), app_local.theme);
    app_local.viewport.char_advance = app_local.renderer.measureText("0");

    var panes = [_]Pane{.{ .editor_idx = 0 }};
    app_local.layout.panes.items = &panes;
    app_local.layout.active_pane = 0;

    const r = paneRect(a, 0);
    const x0 = r.x + gutterWidth(a) + padLeft(a);
    // boundaries: emoji = 4 bytes, CJK = 3 bytes, 'x' = 1 byte
    const allowed = [_]usize{ 0, 4, 7, 8 };
    var step: usize = 0;
    while (step <= 160) : (step += 2) {
        const ht = widgets.editors.hitTest(a, @intFromFloat(x0 + @as(f32, @floatFromInt(step))), @intFromFloat(r.y + 4.0));
        try std.testing.expectEqual(@as(usize, 0), ht.line);
        var ok = false;
        for (allowed) |b| {
            if (ht.col == b) ok = true;
        }
        if (!ok) return std.testing.expectEqual(@as(usize, allowed[0]), ht.col); // print the offender
    }
}

test "appendSlot failure is a clean no-op (nothing added, nothing popped)" {
    // Regression (rectification re-review #3): appendSlot carried an
    // unconditional `errdefer slots.pop()` from the five-array era — on a
    // failed append (NOTHING was added) it ejected the last LEGITIMATE
    // slot, leaking its buffer/editor and pushing `active` past the end.
    const em = @import("editor_manager.zig");
    const alloc = std.testing.allocator;

    // Case A: empty table, allocation fails immediately. The old errdefer
    // popped an EMPTY list here (ReleaseSafe panic).
    {
        var app_local: App = .{};
        defer app_local.workspace.slots.deinit(alloc);
        const a: *App = &app_local;
        var failing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = 0 });
        app_local.allocator = failing.allocator();
        const b = try alloc.create(Buffer);
        b.* = try Buffer.init(alloc, "x");
        defer {
            b.deinit();
            alloc.destroy(b);
        }
        const e = try alloc.create(Editor);
        e.* = Editor.init(alloc, b);
        defer {
            e.deinit();
            alloc.destroy(e);
        }
        try std.testing.expectError(error.OutOfMemory, em.appendSlot(a, b, e, null, .{}));
        try std.testing.expectEqual(@as(usize, 0), a.workspace.slots.items.len);
    }

    // Case B: two healthy slots; the append's array growth fails. The old
    // errdefer ejected slot[1] (leak + dangling `active`). The table is
    // hand-built with capacity == len == 2 so the next append cannot grow
    // in place (DebugAllocator size classes would otherwise let it dodge
    // the injection entirely).
    {
        var app_local: App = .{};
        const a: *App = &app_local;
        const backing = try alloc.alloc(BufferSlot, 2);
        const b0 = try alloc.create(Buffer);
        b0.* = try Buffer.init(alloc, "slot\n");
        const e0 = try alloc.create(Editor);
        e0.* = Editor.init(alloc, b0);
        const b1 = try alloc.create(Buffer);
        b1.* = try Buffer.init(alloc, "slot\n");
        const e1 = try alloc.create(Editor);
        e1.* = Editor.init(alloc, b1);
        backing[0] = .{ .buffer = b0, .editor = e0 };
        backing[1] = .{ .buffer = b1, .editor = e1 };
        a.workspace.slots = .fromOwnedSlice(backing);
        defer {
            for (a.workspace.slots.items) |slot| {
                slot.editor.deinit();
                alloc.destroy(slot.editor);
                slot.buffer.deinit();
                alloc.destroy(slot.buffer);
            }
            alloc.free(a.workspace.slots.items);
        }
        var failing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = 0 }); // first allocation fails
        app_local.allocator = failing.allocator();
        const b = try alloc.create(Buffer);
        b.* = try Buffer.init(alloc, "x");
        defer {
            b.deinit();
            alloc.destroy(b);
        }
        const e = try alloc.create(Editor);
        e.* = Editor.init(alloc, b);
        defer {
            e.deinit();
            alloc.destroy(e);
        }
        try std.testing.expectError(error.OutOfMemory, em.appendSlot(a, b, e, null, .{}));
        try std.testing.expectEqual(@as(usize, 2), a.workspace.slots.items.len);
        try std.testing.expectEqual(@as(usize, 5), a.workspace.slots.items[1].buffer.len); // slot[1] intact
    }
}

test "wrap table key changes with the font metric" {
    // Rectification re-review #16: Ctrl+Plus/Minus changed measureText but
    // not the key, so the wrap row table stayed stale until the next edit.
    const alloc = std.testing.allocator;
    var app_local: App = .{};
    app_local.allocator = alloc;
    const a: *App = &app_local;
    var buffer = try Buffer.init(alloc, "wrap key font dimension\n");
    defer buffer.deinit();
    app_local.workspace.buffer = &buffer;
    defer app_local.workspace.buffer = undefined;

    a.viewport.char_advance = 8.0;
    const k1 = viewport.wrapTableKey(a);
    a.viewport.char_advance = 12.0;
    const k2 = viewport.wrapTableKey(a);
    try std.testing.expect(k1 != k2);
}

test "shared-buffer drift guard: sibling edit drops OUR stale undo ledger" {
    // fixes-recheck r4 P0-1/P1-5: THE guard test. Two Editors share one
    // Buffer (the splitPane layout). A records an edit, B mutates the
    // shared buffer, then A's undo MUST drop its ledger instead of
    // replaying stale offsets (the old behavior corrupted the shared text
    // silently).
    const alloc = std.testing.allocator;
    var buffer = try Buffer.init(alloc, "hello world\n");
    defer buffer.deinit();
    var a = Editor.init(alloc, &buffer);
    defer a.deinit();
    var b = Editor.init(alloc, &buffer);
    defer b.deinit();

    // A records one edit (tail insert "X" at offset 11)
    a.setSinglePos(11);
    try a.insertText("X");
    try std.testing.expectEqual(@as(usize, 1), a.undo_stack.items.len);

    // B (the sibling pane) edits the SHARED buffer: head insert "Y" shifts
    // every offset A recorded by one.
    b.setSinglePos(0);
    try b.insertText("Y");
    const probe0 = try buffer_copy(alloc, &buffer);
    defer alloc.free(probe0);
    try std.testing.expectEqualStrings("Yhello worldX\n", probe0);

    // A's undo must detect the drift and DROP the ledger — replaying the
    // stale deleteRange(11,12) would eat the 'o' the sibling's insert moved.
    a.undo() catch {};
    try std.testing.expectEqual(@as(usize, 0), a.undo_stack.items.len);
    // and the shared text is intact apart from B's own edit
    const snap = try buffer_copy(alloc, &buffer);
    defer alloc.free(snap);
    try std.testing.expectEqualStrings("Yhello worldX\n", snap);
}

test "shared-buffer drift guard: reload clears the sibling ledger via drift" {
    // r4 P1-2: reload_from_disk replaces the whole buffer; the SIBLING
    // pane's ledger must die on its next undo (drift), not replay stale
    // offsets over the fresh content.
    const alloc = std.testing.allocator;
    var buffer = try Buffer.init(alloc, "old content\n");
    defer buffer.deinit();
    var a = Editor.init(alloc, &buffer);
    defer a.deinit();
    var sibling = Editor.init(alloc, &buffer);
    defer sibling.deinit();

    // sibling has history against the OLD content
    sibling.setSinglePos(4);
    try sibling.insertText("!");
    // the "reload": whole-buffer replace (exactly what replaceAll does).
    // The reload action clears the ACTIVE editor's ledger (a, here) — the
    // sibling's ledger must die on the guard, not on manual cleanup (r6
    // P1-2: the old test called sibling.clearUndoRedo() itself, which
    // resynced the serial and made the drift branch unreachable — the test
    // passed with the guard deleted).
    try buffer.replaceAll("brand new content\n");
    a.clearUndoRedo();

    // sibling's undo must hit the drift guard and no-op (empty ledger)
    sibling.undo() catch {};
    try std.testing.expectEqual(@as(usize, 0), sibling.undo_stack.items.len);
    const snap = try buffer_copy(alloc, &buffer);
    defer alloc.free(snap);
    try std.testing.expectEqualStrings("brand new content\n", snap);
}

test "undo group eviction never eats the open group's head" {
    // r4 P2 #7: a huge grouped operation (>max entries) must not evict the
    // group's own head mid-group — Ctrl+Z then stopped half-way.
    const alloc = std.testing.allocator;
    var buffer = try Buffer.init(alloc, "");
    defer buffer.deinit();
    var e = Editor.init(alloc, &buffer);
    defer e.deinit();
    e.beginUndoGroup();
    var i: usize = 0;
    while (i < 4500) : (i += 1) {
        try e.pushUndo(.{ .kind = .insert, .pos = 0, .text = try alloc.dupe(u8, "z") });
    }
    e.endUndoGroup();
    // Distinguishing invariants (fixes-recheck r5 P2-10: the old
    // `groups == 1` passed on the UNFIXED eviction code too): the open
    // group is exempt while open, so the FULL 4500 survive--
    try std.testing.expectEqual(@as(usize, 4500), e.undo_stack.items.len);
    // --and undo rewinds the WHOLE group (a partially-eaten head would stop
    // the loop early and leave records behind).
    e.undo() catch {};
    try std.testing.expectEqual(@as(usize, 0), e.undo_stack.items.len);
}

fn buffer_copy(alloc: std.mem.Allocator, buf: *const Buffer) ![]u8 {
    const out = try alloc.alloc(u8, buf.len);
    _ = buf.copyRange(0, buf.len, out);
    return out;
}

test "armed save_conflict owns the keyboard like its siblings" {
    // fixes-recheck r2 P1 #1 follow-up: the acceptance round verified this
    // gate survives the closeOverlay move to the app state root.
    var app_local: App = .{};
    const a: *App = &app_local;
    defer {
        app_local.clipboard_meta.deinit(app_local.allocator);
        app_local.workspace.buffer = undefined;
        app_local.workspace.editor = undefined;
    }
    try std.testing.expectEqual(widgets.ActiveWidget.editors, widgets.activeWidget(a));
    a.save_conflict.show();
    try std.testing.expectEqual(widgets.ActiveWidget.dialog, widgets.activeWidget(a));
    a.save_conflict.close(.cancel);
    try std.testing.expectEqual(widgets.ActiveWidget.editors, widgets.activeWidget(a));
}

test "save conflict arms on the edited slot and Overwrite lands there" {
    // fixes-recheck 验收 §六-2: the answer chain had zero coverage — the
    // overwrite used to target the ACTIVE slot instead of the recorded one.
    const em = @import("editor_manager.zig");
    const alloc = std.testing.allocator;
    var app_local: App = .{};
    app_local.allocator = alloc;
    const a: *App = &app_local;
    defer {
        for (a.workspace.slots.items) |slot| {
            slot.editor.deinit();
            alloc.destroy(slot.editor);
            slot.buffer.deinit();
            alloc.destroy(slot.buffer);
            if (slot.path) |pp| alloc.free(pp);
        }
        a.workspace.slots.deinit(alloc);
    }
    // slot 0: a.txt (will stay background); slot 1: b.txt (the conflicted one)
    var paths: [2][]u8 = undefined;
    // contents CROSSED on purpose: slot 1's BUFFER holds "modified\n"
    // (the dirty edit) while its DISK file holds "external\n" -- identical
    // contents made the overwrite content assertion pass under ANY routing
    // (fixes-recheck r2 P2: the assertion was spinning idle).
    const modified: []const u8 = "modified\n";
    for (0..2) |i| {
        paths[i] = try alloc.print("._sconf_{d}.txt", .{i});
        var wbuf: [64:0]u16 = @splat(0);
        _ = try wchar.toUtf16Z(wbuf[0..], paths[i]);
        const disk_init: []const u8 = if (i == 1) "external\n" else "aaa\n";
        if (!platform.writeFile(@ptrCast(&wbuf), disk_init)) return error.WriteFailed;
    }
    defer for (paths) |pp| {
        var wbuf: [64:0]u16 = @splat(0);
        _ = wchar.toUtf16Z(wbuf[0..], pp) catch continue;
        _ = platform.deleteFile(@ptrCast(&wbuf));
    };
    for (0..2) |i| {
        const b = try alloc.create(Buffer);
        b.* = try Buffer.init(alloc, if (i == 1) modified else "aaa\n");
        const e = try alloc.create(Editor);
        e.* = Editor.init(alloc, b);
        try a.workspace.slots.append(alloc, .{ .buffer = b, .editor = e, .path = paths[i] });
    }
    a.workspace.active = 0;
    a.workspace.buffer = a.workspace.slots.items[0].buffer;
    a.workspace.editor = a.workspace.slots.items[0].editor;

    // mark slot 1 dirty, give it a STALE mtime so saveFile arms the conflict
    a.workspace.slots.items[1].editor.dirty = true;
    a.workspace.slots.items[1].mtime = 12345;

    // quit save-all equivalent: activate slot 1, save (arms conflict on 1),
    // then restore active to slot 0 -- the exact sequence that used to
    // misroute the Overwrite answer (fixes-recheck r2 P2: the asserts
    // spun idle because buffer and disk contents were identical).
    em.activateBuffer(a, 1);
    em.saveFileNotify(a);
    try std.testing.expect(a.save_conflict.isActive());
    try std.testing.expectEqual(@as(usize, 1), a.save_conflict_slot);
    em.activateBuffer(a, 0);

    // Overwrite lands on slot 1: disk must receive the BUFFER text
    // ("modified"), the slot must be clean, and slot 0 untouched.
    em.saveFileOverwrite(a);
    try std.testing.expect(!a.workspace.slots.items[1].editor.dirty); // sharp: misrouting leaves slot 1 dirty
    var wp1: [64:0]u16 = @splat(0);
    _ = try wchar.toUtf16Z(wp1[0..], paths[1]);
    const saved = try file_io.loadFile(alloc, @ptrCast(&wp1));
    defer alloc.free(saved);
    try std.testing.expectEqualStrings("modified\n", saved);
    var wp0: [64:0]u16 = @splat(0);
    _ = try wchar.toUtf16Z(wp0[0..], paths[0]);
    const untouched = try file_io.loadFile(alloc, @ptrCast(&wp0));
    defer alloc.free(untouched);
    try std.testing.expectEqualStrings("aaa\n", untouched);

    // Cancel branch (zero coverage in 6be6483): re-arm with a stale
    // mtime, answer Cancel -- Cancel WRITES NOTHING, so the disk keeps
    // the content the earlier Overwrite left ("modified") and the slot
    // stays dirty (a pending quit gate would re-ask).
    a.workspace.slots.items[1].editor.dirty = true;
    a.workspace.slots.items[1].mtime = 12345;
    em.activateBuffer(a, 1);
    em.saveFileNotify(a);
    try std.testing.expect(a.save_conflict.isActive());
    @import("widgets/dialog.zig").saveConflictAnswered(a, .cancel);
    try std.testing.expect(a.workspace.slots.items[1].editor.dirty);
    const still_modified = try file_io.loadFile(alloc, @ptrCast(&wp1));
    defer alloc.free(still_modified);
    try std.testing.expectEqualStrings("modified\n", still_modified);
    try std.testing.expectEqual(widgets.ActiveWidget.editors, widgets.activeWidget(a));
    a.save_conflict.show();
    try std.testing.expectEqual(widgets.ActiveWidget.dialog, widgets.activeWidget(a));
    a.save_conflict.close(.cancel);
    try std.testing.expectEqual(widgets.ActiveWidget.editors, widgets.activeWidget(a));
}

test "overlay replace-field backspace keeps the pattern consistent" {
    // B3 follow-up (rectification re-review §四): the replace field used to
    // keep a stale `select` while the main field reset it.
    var app_local: App = .{};
    app_local.allocator = std.testing.allocator;
    const a: *App = &app_local;
    openOverlay(a, .replace);
    defer @import("overlay.zig").closeOverlay(a);
    a.overlay.field = 1;
    @memcpy(a.overlay.replace_text[0..3], "abc");
    a.overlay.replace_len = 3;
    @import("overlay.zig").overlayBackspace(a);
    try std.testing.expectEqual(@as(usize, 2), a.overlay.replace_len);
}

test "Task 8: multi-cursor rendering supports >64 cursors (80 visible+offscreen) and blank-line sliver" {
    const alloc = std.testing.allocator;
    var text_list: std.ArrayListUnmanaged(u8) = .empty;
    defer text_list.deinit(alloc);
    // Line 0: "alpha", Line 1: "", Line 2..119: "row line text" (for 80 cursors + blank line selection)
    try text_list.appendSlice(alloc, "alpha\n\nomega\n");
    for (3..120) |_| try text_list.appendSlice(alloc, "row line text\n");

    var fx: CaretFx = .{};
    try fx.setup(text_list.items);
    defer fx.teardown();
    const a = &fx.app;

    // 1. Blank-line selection sliver: select from line 0 col 2 across empty line 1 to line 2 col 2
    a.workspace.editor.setSingleSelection(2, 9);
    {
        const px = try fx.paintAndRead();
        defer alloc.free(px);
        const bw: usize = @intCast(a.renderer.backSize().w);
        const lh = viewport.lineHeight(a);
        const y_blank: usize = @intFromFloat(@floor(viewport.padTop(a) + lh + lh * 0.5));
        const x_text0: usize = @intFromFloat(@floor(viewport.textOriginX(a) + 2.0));
        const bg_rgb = a.theme.background & 0x00FFFFFF;
        var found_sliver = false;
        var sx = x_text0;
        while (sx < x_text0 + 10 and sx < bw) : (sx += 1) {
            if (px[y_blank * bw + sx] != bg_rgb) {
                found_sliver = true;
                break;
            }
        }
        try std.testing.expect(found_sliver);
    }

    // 2. 80 empty cursors spanning lines 0..79 (far past old 64 cap, mix of visible and offscreen)
    var cs: [80]@import("editor.zig").CursorPos = undefined;
    for (0..80) |li| {
        const line_end = a.workspace.buffer.lineColToByte(li, std.math.maxInt(usize));
        cs[li] = .{ .cursor = line_end, .anchor = line_end, .seq = li + 1 };
    }
    try a.workspace.editor.setCursors(&cs, 0, 79);
    a.window.last_input_tick = platform.nowTicks();

    // Scroll to bottom lines (around line 75..79 — indices past 64!) so cursors #75..79 are visible
    a.workspace.editor.viewport.scroll_line = 75;
    viewport.syncScrollPx(a);
    {
        const px = try fx.paintAndRead();
        defer alloc.free(px);
        const bw: usize = @intCast(a.renderer.backSize().w);
        const lh = viewport.lineHeight(a);
        const want = a.theme.cursor & 0x00FFFFFF;
        // Row 4 in viewport corresponds to line 79 (80th cursor!)
        const row4_y0: usize = @intFromFloat(@floor(viewport.padTop(a) + 4.0 * lh + 2.0));
        const row4_y1: usize = @intFromFloat(@floor(viewport.padTop(a) + 4.5 * lh));
        var row4_caret_px: usize = 0;
        var yy = row4_y0;
        while (yy < row4_y1 and yy < @as(usize, @intCast(a.window.client_h))) : (yy += 1) {
            for (0..bw) |xx| {
                if (px[yy * bw + xx] == want) row4_caret_px += 1;
            }
        }
        try std.testing.expect(row4_caret_px > 0);
    }
}

test "Task 8: syncImePos follows focusCursor rather than stale cursor 0" {
    var fx: CaretFx = .{};
    try fx.setup(repeatBytes("hello world abcdefgh\n", 15));
    defer fx.teardown();
    const a = &fx.app;
    a.window.ime_composing = true;

    const p0 = a.workspace.buffer.lineColToByte(1, 2);
    const p1 = a.workspace.buffer.lineColToByte(5, 7);
    const cs = [_]@import("editor.zig").CursorPos{
        .{ .cursor = p0, .anchor = p0, .seq = 1 },
        .{ .cursor = p1, .anchor = p1, .seq = 2 },
    };
    try a.workspace.editor.setCursors(&cs, 0, 1); // focus is cursor 1 (line 5 col 7)

    try std.testing.expect(syncImePos(a, true));
    const lc_foc = a.workspace.buffer.byteToLineCol(p1);
    const want_foc = @import("paint.zig").caretOrigin(a, 0, 0, 0, lc_foc, lc_foc.line);
    try std.testing.expectEqual(@as(i32, @intFromFloat(@floor(want_foc.y))), a.window.ime_anchor_y);
    try std.testing.expectEqual(@as(i32, @intFromFloat(@floor(want_foc.x))), a.window.ime_anchor_x);

    // Adding a new cursor above (focused at line 0 col 1) moves the IME anchor up cleanly
    a.workspace.editor.createCursorRelative(a.workspace.buffer, true);
    const new_foc_lc = a.workspace.buffer.byteToLineCol(a.workspace.editor.focusCursor().cursor);
    try std.testing.expect(syncImePos(a, false));
    const want_up = @import("paint.zig").caretOrigin(a, 0, 0, 0, new_foc_lc, new_foc_lc.line);
    try std.testing.expectEqual(@as(i32, @intFromFloat(@floor(want_up.y))), a.window.ime_anchor_y);
}

test "Phase 0 regression: renderer tolerates invalid UTF-8, negative wrap_w, and bottom wrap hit-test" {
    const alloc = std.testing.allocator;

    // 1. Invalid UTF-8 in short fast-path and >1365-byte chunked path must not panic in measureText/drawText
    {
        var fx: CaretFx = .{};
        try fx.setup("hello\n");
        defer fx.teardown();
        const a = &fx.app;
        try std.testing.expect(ensureBackBuffer(a, fx.dc, a.window.client_w, a.window.client_h));
        try a.renderer.beginBackFrame();
        a.renderer.beginFrame();
        const short_bad = &[_]u8{ 'a', 0xFF, 0x80, 0xE4, 0xB8, 'b' };
        _ = a.renderer.measureText(short_bad);
        _ = a.renderer.drawText(short_bad, 0, 0, a.renderer.white_brush);
        const long_bad: [1500]u8 = @splat(0xFF);
        _ = a.renderer.measureText(&long_bad);
        _ = a.renderer.drawText(&long_bad, 0, 0, a.renderer.white_brush);
    }

    // 2. Narrow pane making wrap_w < 0 paints cleanly without @intFromFloat negative panic in stripKey
    {
        var fx: CaretFx = .{};
        try fx.setup("hello world\nsecond line");
        defer fx.teardown();
        const a = &fx.app;
        defer if (a.layout.wrap_first_row.len > 0) {
            std.heap.page_allocator.free(a.layout.wrap_first_row);
            a.layout.wrap_first_row = &.{};
        };
        a.window.client_w = 20;
        a.layout.line_wrap = true;
        const px = try fx.paintAndRead();
        alloc.free(px);
    }

    // 3. Clicking far below last wrapped line clamps to valid visual segment without uninit read
    {
        var fx: CaretFx = .{};
        try fx.setup("short line\nlast line");
        defer fx.teardown();
        const a = &fx.app;
        defer if (a.layout.wrap_first_row.len > 0) {
            std.heap.page_allocator.free(a.layout.wrap_first_row);
            a.layout.wrap_first_row = &.{};
        };
        a.layout.line_wrap = true;
        fx.syncLayout();
        const lc = widgets.editors.hitTest(a, 100, 1000);
        try std.testing.expectEqual(@as(usize, 1), lc.line);
    }
}

test "Renderer and App stay compact; caches allocate lazily and clean up without leaking" {
    try std.testing.expect(@sizeOf(render.Renderer) < 4096);
    try std.testing.expect(@sizeOf(app_mod.App) < 450 * 1024);

    const dc = platform.getDC(null);
    defer platform.releaseDC(null, dc);
    const measure_cap = @import("render/text.zig").measure_cache_size;

    for ([_]bool{ false, true }) |try_d2d| {
        var r: render.Renderer = .{ .cache_alloc = std.testing.allocator };
        try std.testing.expectEqual(@as(usize, 0), r.measure_cache.len);
        try std.testing.expectEqual(@as(usize, 0), r.strip_cache.len);

        try r.startup();
        if (try_d2d) r.tryUpgradeToD2d();
        errdefer r.shutdown();

        try std.testing.expect(r.resizeBackBuffer(dc, 128, 64));
        errdefer r.destroyBackBuffer();
        try r.createMeasureContext(dc);
        try r.makeResources(std.unicode.utf8ToUtf16LeStringLiteral("Cascadia Mono"), theme.Theme{});
        try r.beginBackFrame();
        r.beginFrame();

        // makeResources must NOT eagerly allocate either cache.
        try std.testing.expectEqual(@as(usize, 0), r.measure_cache.len);
        try std.testing.expectEqual(@as(usize, 0), r.strip_cache.len);

        const w1 = r.measureText("lazy measure check");
        try std.testing.expect(w1 > 0);
        try std.testing.expectEqual(measure_cap, r.measure_cache.len);
        try std.testing.expectEqual(@as(usize, 0), r.strip_cache.len);

        const w2 = r.measureText("lazy measure check");
        try std.testing.expectEqual(w1, w2);

        _ = r.drawText("plain draw", 4, 4, r.white_brush);
        try std.testing.expectEqual(@as(usize, 0), r.strip_cache.len);

        // Rebuilding resources clears measure_cache without losing its slice.
        try r.makeResources(std.unicode.utf8ToUtf16LeStringLiteral("Cascadia Mono"), theme.Theme{});
        try std.testing.expectEqual(measure_cap, r.measure_cache.len);
        for (r.measure_cache) |entry| try std.testing.expectEqual(@as(u64, 0), entry.hash);

        // storeStrip OOM: disposes the scratch cleanly and keeps strip_cache empty.
        try r.beginBackFrame();
        r.beginFrame();
        r.cache_alloc = std.testing.failing_allocator;
        if (r.beginStrip(64, 24)) {
            _ = r.drawText("oom", 0, 0, r.white_brush);
            r.storeStrip(0x1234_5678, 64, 24);
        }
        r.cache_alloc = std.testing.allocator;
        try std.testing.expectEqual(@as(usize, 0), r.strip_cache.len);
        try std.testing.expectEqual(@as(?*render.gdip.GpBitmap, null), r.strip_bmp);
        try std.testing.expectEqual(@as(?*render.gdip.GpGraphics, null), r.strip_g);
        try std.testing.expectEqual(@as(?*render.gdip.ID2D1Bitmap1, null), r.strip_bmp_d2d);

        r.destroyBackBuffer();
        r.shutdown();
        try std.testing.expectEqual(@as(usize, 0), r.measure_cache.len);
        try std.testing.expectEqual(@as(usize, 0), r.strip_cache.len);
    }
}

test "scrollbar thumb drag renders sub-row pixel positions identical to clean full repaint" {
    const alloc = std.testing.allocator;
    var app_local: App = .{};
    app_local.allocator = alloc;
    const a: *App = &app_local;
    defer {
        app_local.clipboard_meta.deinit(alloc);
        app_local.workspace.buffer = undefined;
        app_local.workspace.editor = undefined;
    }
    var buffer = try Buffer.init(alloc, repeatBytes("const item = smooth_drag(px); // pixel test\n", 180));
    defer buffer.deinit();
    var editor = Editor.init(alloc, &buffer);
    defer editor.deinit();
    app_local.workspace.buffer = &buffer;
    app_local.workspace.editor = &editor;
    app_local.viewport.sb_dragging = true;
    defer app_local.viewport.sb_dragging = false;
    app_local.window.client_w = 480;
    app_local.window.client_h = 320;
    const dc = platform.getDC(null);
    defer platform.releaseDC(null, dc);
    try std.testing.expect(ensureBackBuffer(a, dc, app_local.window.client_w, app_local.window.client_h));
    defer destroyBackBuffer(a);
    try app_local.renderer.startup();
    app_local.renderer.tryUpgradeToD2d();
    defer app_local.renderer.shutdown();
    try app_local.renderer.beginBackFrame();
    try app_local.renderer.createMeasureContext(dc);
    try app_local.renderer.makeResources(std.unicode.utf8ToUtf16LeStringLiteral("Cascadia Mono"), app_local.theme);
    app_local.viewport.char_advance = app_local.renderer.measureText("0");
    const r = paneRect(a, 0);
    app_local.layout.draw_x0 = r.x;
    app_local.layout.draw_y0 = r.y;
    app_local.layout.draw_w = r.w;
    app_local.layout.draw_h = r.h;

    // Seed clean initial frame without passing the desktop DC to paint()
    // (which would resize the back buffer to the desktop rect). Two passes
    // warm the per-frame strip creation cap (8) across all initial gutter rows.
    for (0..2) |_| {
        try app_local.renderer.beginBackFrame();
        app_local.renderer.beginFrame();
        paintFullFrame(a, app_local.window.client_w, app_local.window.client_h);
    }
    app_local.painter.last_painted_px = editor.viewport.scroll_px;
    app_local.painter.scroll_frame_clean = true;
    app_local.painter.need_full = false;
    app_local.painter.invalidated = false;

    app_local.viewport.sb_grab_off = 0.0;
    const sc0 = viewport.sbThumbGeom(a, r.y, r.h, editor.viewport.scroll_px);
    const start_y: i32 = @intFromFloat(@round(sc0.ty));

    var saw_subrow = false;
    const drag_offsets = [_]i32{ 3, 7, 11, 6, 2 };
    for (drag_offsets) |off| {
        app_local.window.last_input_tick = platform.nowTicks();
        const prev_px = editor.viewport.scroll_px;
        const changed = viewport.scrollFromTrackY(a, start_y + off);
        try std.testing.expect(changed);
        if (activePaneYOff(a) < 0.0) saw_subrow = true;

        app_local.painter.inc_pending = .scroll;
        app_local.painter.invalidated = true;
        app_local.painter.need_full = false;
        const took_step = scrollStepPaint(a);
        try std.testing.expect(took_step);
        app_local.renderer.flushGraphics();
        platform.gdiFlush();
        const inc_px = try app_local.renderer.readbackPixels(alloc);
        defer alloc.free(inc_px);

        try app_local.renderer.beginBackFrame();
        app_local.renderer.beginFrame();
        paintFullFrame(a, app_local.window.client_w, app_local.window.client_h);
        app_local.renderer.flushGraphics();
        platform.gdiFlush();
        const full_px = try app_local.renderer.readbackPixels(alloc);
        defer alloc.free(full_px);

        var diffs: usize = 0;
        var minx: usize = 1 << 30;
        var maxx: usize = 0;
        var miny: usize = 1 << 30;
        var maxy: usize = 0;
        const bw: usize = @intCast(app_local.renderer.backSize().w);
        for (inc_px, 0..) |pa, idx| {
            if (pa != full_px[idx]) {
                diffs += 1;
                const dx = idx % bw;
                const dy = idx / bw;
                if (dx < minx) minx = dx;
                if (dx > maxx) maxx = dx;
                if (dy < miny) miny = dy;
                if (dy > maxy) maxy = dy;
            }
        }
        if (diffs > 0) {
            std.debug.print("drag off={d} prev={d:.1} now={d:.1} yoff={d:.2} lh={d:.2} bw={d} diffs={d} bbox x[{d}..{d}] y[{d}..{d}]\n", .{
                off, prev_px, editor.viewport.scroll_px, activePaneYOff(a), lineHeight(a), bw, diffs, minx, maxx, miny, maxy,
            });
        }
        try std.testing.expectEqual(@as(usize, 0), diffs);
        app_local.painter.scroll_frame_clean = true;
        app_local.painter.last_painted_px = editor.viewport.scroll_px;
    }
    try std.testing.expect(saw_subrow);
}

test "down arrow past bottom row draws partial row without pop-in and incremental frames match clean paint" {
    const alloc = std.testing.allocator;
    var app_local: App = .{};
    app_local.allocator = alloc;
    const a: *App = &app_local;
    defer {
        app_local.clipboard_meta.deinit(alloc);
        app_local.workspace.buffer = undefined;
        app_local.workspace.editor = undefined;
    }

    var text_list: std.ArrayList(u8) = .empty;
    defer text_list.deinit(alloc);
    for (0..80) |i| {
        var line_buf: [64]u8 = undefined;
        const line = std.fmt.bufPrint(&line_buf, "const row_{d:0>3} = value + {d}; // smooth scroll\n", .{ i, i }) catch unreachable;
        try text_list.appendSlice(alloc, line);
    }
    var buffer = try Buffer.init(alloc, text_list.items);
    defer buffer.deinit();
    var editor = Editor.init(alloc, &buffer);
    defer editor.deinit();
    try app_local.workspace.slots.append(alloc, .{ .buffer = &buffer, .editor = &editor });
    defer app_local.workspace.slots.deinit(alloc);
    try app_local.layout.panes.append(alloc, .{ .editor_idx = 0 });
    defer app_local.layout.panes.deinit(alloc);
    app_local.workspace.active = 0;
    app_local.workspace.buffer = &buffer;
    app_local.workspace.editor = &editor;

    app_local.window.client_w = 520;
    app_local.window.client_h = 315;
    app_local.window.show_status_bar = true;
    app_local.window.show_line_numbers = true;
    const dc = platform.getDC(null);
    defer platform.releaseDC(null, dc);
    try std.testing.expect(ensureBackBuffer(a, dc, app_local.window.client_w, app_local.window.client_h));
    defer destroyBackBuffer(a);
    try app_local.renderer.startup();
    app_local.renderer.tryUpgradeToD2d();
    defer app_local.renderer.shutdown();
    try app_local.renderer.beginBackFrame();
    try app_local.renderer.createMeasureContext(dc);
    try app_local.renderer.makeResources(std.unicode.utf8ToUtf16LeStringLiteral("Cascadia Mono"), app_local.theme);
    app_local.viewport.char_advance = app_local.renderer.measureText("0");

    const lh = lineHeight(a);
    const r = paneRect(a, 0);
    const rows = visibleRows(a);
    // Pick a height with a substantial partial bottom row (>= 10px visible) when yoff == 0.
    const partial_top = r.y + padTop(a) + @as(f32, @floatFromInt(rows)) * lh;
    if (r.y + r.h - partial_top < 10.0) {
        app_local.window.client_h += @intFromFloat(@ceil(lh * 0.6));
        try std.testing.expect(ensureBackBuffer(a, dc, app_local.window.client_w, app_local.window.client_h));
    }
    const r2 = paneRect(a, 0);
    const rows2 = visibleRows(a);
    const partial_y0: usize = @intFromFloat(@ceil(r2.y + padTop(a) + @as(f32, @floatFromInt(rows2)) * lh));
    const partial_y1: usize = @intFromFloat(@floor(r2.y + r2.h - 1.0));
    try std.testing.expect(partial_y1 > partial_y0 + 6);

    // Park caret at the last row before the bottom scroll margin (no selection: real block caret active).
    const margin2: usize = @intCast(viewport.cursorScrollMarginRows(@intCast(rows2)));
    editor.setSinglePos(buffer.lineColToByte(rows2 - 1 -| margin2, 2));
    app_local.painter.last_edit_serial = buffer.edit_serial;
    app_local.window.last_input_tick = platform.nowTicks();

    // Warm strips + baseline paint at scroll_px = 0 (yoff = 0).
    for (0..8) |_| {
        try app_local.renderer.beginBackFrame();
        app_local.renderer.beginFrame();
        paintFullFrame(a, app_local.window.client_w, app_local.window.client_h);
    }
    app_local.painter.last_painted_px = editor.viewport.scroll_px;
    app_local.painter.scroll_frame_clean = true;
    app_local.painter.need_full = false;
    app_local.painter.invalidated = false;

    app_local.renderer.flushGraphics();
    platform.gdiFlush();
    const base_px = try app_local.renderer.readbackPixels(alloc);
    defer alloc.free(base_px);
    const bw: usize = @intCast(app_local.renderer.backSize().w);
    const gx0: usize = 4;
    const gx1: usize = @as(usize, @intFromFloat(gutterWidth(a))) - 4;
    const tx0: usize = @as(usize, @intFromFloat(viewport.textOriginX(a))) + 4;
    const tx1: usize = @min(bw - 40, tx0 + 260);
    // Partial bottom row must already be drawn at yoff == 0 (no pop-in gap).
    try std.testing.expect(brightInk(base_px, bw, gx0, partial_y0, gx1, partial_y1) > 10);
    try std.testing.expect(brightInk(base_px, bw, tx0, partial_y0, tx1, partial_y1) > 40);

    // Press Down past the bottom row and step incrementally across tween ticks,
    // including a mid-tween 2nd Down press and landing on an integer row boundary.
    const freq = viewport.qpcFreqCached(a);
    const vp = &editor.viewport;
    actions.execute(a, .move_down);
    try std.testing.expect(vp.scroll_anim_active);

    // Paint the keystroke's full invalidation frame, then advance 3 x 10ms incremental steps.
    app_local.window.last_input_tick = platform.nowTicks();
    try app_local.renderer.beginBackFrame();
    app_local.renderer.beginFrame();
    paintFullFrame(a, app_local.window.client_w, app_local.window.client_h);
    app_local.painter.last_painted_px = vp.scroll_px;
    app_local.painter.scroll_frame_clean = true;
    app_local.painter.need_full = false;
    app_local.painter.invalidated = false;

    var prev_px = vp.scroll_px;
    for (0..3) |_| {
        app_local.window.last_input_tick = platform.nowTicks();
        vp.scroll_anim_t0 -|= freq * 10 / 1000;
        _ = updateScrollTween(a);
        try std.testing.expect(vp.scroll_px >= prev_px);
        prev_px = vp.scroll_px;
        if (vp.scroll_px != app_local.painter.last_painted_px) {
            try std.testing.expect(scrollStepPaint(a));
            app_local.renderer.flushGraphics();
            platform.gdiFlush();
            const inc = try app_local.renderer.readbackPixels(alloc);
            defer alloc.free(inc);

            try app_local.renderer.beginBackFrame();
            app_local.renderer.beginFrame();
            paintFullFrame(a, app_local.window.client_w, app_local.window.client_h);
            app_local.renderer.flushGraphics();
            platform.gdiFlush();
            const full = try app_local.renderer.readbackPixels(alloc);
            defer alloc.free(full);

            var diffs: usize = 0;
            var minx: usize = 1 << 30;
            var maxx: usize = 0;
            var miny: usize = 1 << 30;
            var maxy: usize = 0;
            for (inc, 0..) |pa, idx| {
                if (pa != full[idx]) {
                    diffs += 1;
                    const dx = idx % bw;
                    const dy = idx / bw;
                    if (dx < minx) minx = dx;
                    if (dx > maxx) maxx = dx;
                    if (dy < miny) miny = dy;
                    if (dy > maxy) maxy = dy;
                }
            }
            if (diffs > 0) {
                std.debug.print("step diffs={d} now={d:.2} yoff={d:.2} lh={d:.5} scroll_line={d} created={d} gen={d} bbox x[{d}..{d}] y[{d}..{d}]\n", .{
                    diffs, vp.scroll_px, activePaneYOff(a), lineHeight(a), vp.scroll_line, app_local.renderer.strips_created_this_frame, app_local.renderer.strip_gen, minx, maxx, miny, maxy,
                });
                var shown: usize = 0;
                for (inc, 0..) |pa, idx| {
                    if (pa != full[idx] and shown < 10) {
                        shown += 1;
                        std.debug.print("  ({d},{d}): inc={x:0>8} full={x:0>8}\n", .{ idx % bw, idx / bw, pa, full[idx] });
                    }
                }
            }
            try std.testing.expectEqual(@as(usize, 0), diffs);
            app_local.painter.scroll_frame_clean = true;
            app_local.painter.last_painted_px = vp.scroll_px;
        }
    }

    // 2nd Down press mid-tween: scroll_px must stay monotonic (no backward snap to 0).
    try std.testing.expect(vp.scroll_px > 0.0);
    actions.execute(a, .move_down);
    try std.testing.expect(vp.scroll_px >= prev_px);
    try std.testing.expect(vp.scroll_anim_active);

    // Verify integer-step BitBlt fast path landing squarely on a row boundary (yoff == 0, dyi > 0)
    // leaves zero ghost pixels in the padTop strip (paint.zig top-edge cleanup).
    a.renderer.line_height = 20.0;
    vp.scroll_anim_active = false;
    vp.scroll_px = 18.0;
    vp.scroll_px_target = 18.0;
    vp.scroll_line = viewport.rowFromPx(a, vp.scroll_px);
    editor.setSinglePos(buffer.lineColToByte(0, 0));
    app_local.window.last_input_tick = platform.nowTicks();
    for (0..8) |_| {
        try app_local.renderer.beginBackFrame();
        app_local.renderer.beginFrame();
        paintFullFrame(a, app_local.window.client_w, app_local.window.client_h);
    }
    app_local.painter.last_painted_px = 18.0;
    app_local.painter.scroll_frame_clean = true;

    vp.scroll_px = 20.0;
    vp.scroll_px_target = 20.0;
    vp.scroll_line = viewport.rowFromPx(a, vp.scroll_px);
    try std.testing.expectEqual(@as(f32, 0.0), activePaneYOff(a));
    try std.testing.expect(scrollStepPaint(a));
    app_local.renderer.flushGraphics();
    platform.gdiFlush();
    const inc_land = try app_local.renderer.readbackPixels(alloc);
    defer alloc.free(inc_land);

    try app_local.renderer.beginBackFrame();
    app_local.renderer.beginFrame();
    paintFullFrame(a, app_local.window.client_w, app_local.window.client_h);
    app_local.renderer.flushGraphics();
    platform.gdiFlush();
    const full_land = try app_local.renderer.readbackPixels(alloc);
    defer alloc.free(full_land);

    var land_diffs: usize = 0;
    var lminx: usize = 1 << 30;
    var lmaxx: usize = 0;
    var lminy: usize = 1 << 30;
    var lmaxy: usize = 0;
    for (inc_land, 0..) |pa, idx| {
        if (pa != full_land[idx]) {
            land_diffs += 1;
            const dx = idx % bw;
            const dy = idx / bw;
            if (dx < lminx) lminx = dx;
            if (dx > lmaxx) lmaxx = dx;
            if (dy < lminy) lminy = dy;
            if (dy > lmaxy) lmaxy = dy;
        }
    }
    if (land_diffs > 0) {
        std.debug.print("land diffs={d} bbox x[{d}..{d}] y[{d}..{d}] pane_h={d:.1}\n", .{
            land_diffs, lminx, lmaxx, lminy, lmaxy, paneRect(a, 0).h,
        });
    }
    try std.testing.expectEqual(@as(usize, 0), land_diffs);
}

test "down/up arrow scrolling stays rigid-body smooth without accordion jitter, cold-cache shimmer, or split-border smears" {
    const alloc = std.testing.allocator;
    const Helper = struct {
        fn diffFrames(a: []const u32, b: []const u32, bw: usize) struct { count: usize, minx: usize, maxx: usize, miny: usize, maxy: usize } {
            var diffs: usize = 0;
            var minx: usize = 1 << 30;
            var maxx: usize = 0;
            var miny: usize = 1 << 30;
            var maxy: usize = 0;
            for (a, 0..) |pa, idx| {
                if (pa != b[idx]) {
                    diffs += 1;
                    const dx = idx % bw;
                    const dy = idx / bw;
                    if (dx < minx) minx = dx;
                    if (dx > maxx) maxx = dx;
                    if (dy < miny) miny = dy;
                    if (dy > maxy) maxy = dy;
                }
            }
            return .{ .count = diffs, .minx = minx, .maxx = maxx, .miny = miny, .maxy = maxy };
        }
        fn firstInkY(pixels: []const u32, bw: usize, bh: usize, x0: usize, x1: usize, y_start: usize, y_end: usize) ?usize {
            var y = y_start;
            while (y < y_end and y < bh) : (y += 1) {
                var x = x0;
                while (x < x1 and x < bw) : (x += 1) {
                    const p = pixels[y * bw + x] & 0x00FFFFFF;
                    const sum = (p & 0xFF) + ((p >> 8) & 0xFF) + ((p >> 16) & 0xFF);
                    if (sum > 350) return y;
                }
            }
            return null;
        }
    };

    var text_list: std.ArrayList(u8) = .empty;
    defer text_list.deinit(alloc);
    for (0..120) |i| {
        var line_buf: [80]u8 = undefined;
        const line = if (i % 5 == 2)
            std.fmt.bufPrint(&line_buf, "        \n", .{}) catch unreachable
        else
            std.fmt.bufPrint(&line_buf, "    const HHHH_{d:0>3} = MMMM + {d}; // HHHH\n", .{ i, i }) catch unreachable;
        try text_list.appendSlice(alloc, line);
    }

    var fx: CaretFx = .{};
    try fx.setup(text_list.items);
    defer fx.teardown();
    const a = &fx.app;
    var slot_borrow = [_]BufferSlot{.{ .buffer = &fx.buffer, .editor = &fx.editor }};
    const saved_slots = a.workspace.slots.items;
    defer a.workspace.slots.items = saved_slots;
    a.workspace.slots.items = slot_borrow[0..];
    var pane_borrow = [_]Pane{.{ .editor_idx = 0 }};
    const saved_panes = a.layout.panes.items;
    defer a.layout.panes.items = saved_panes;
    a.layout.panes.items = pane_borrow[0..];

    // 1. Default line_height from makeResources must sit on the integer pixel grid.
    const default_lh = lineHeight(a);
    try std.testing.expectEqual(@round(default_lh), default_lh);
    try std.testing.expect(default_lh >= 12.0);

    // 2. Cold-cache first Down press (no 8x pre-warm): last_edit_serial stays in
    //    sync with Buffer.init, strips are not invalidated, and D2D incremental
    //    scroll matches full paint with 0 differing pixels.
    {
        a.window.client_w = 600;
        a.window.client_h = 400;
        a.window.show_status_bar = true;
        a.window.show_line_numbers = true;
        try std.testing.expect(ensureBackBuffer(a, fx.dc, a.window.client_w, a.window.client_h));
        const rows = visibleRows(a);
        const bw: usize = @intCast(a.renderer.backSize().w);
        const vp = &fx.editor.viewport;
        vp.* = .{};
        a.painter.last_edit_serial = fx.buffer.edit_serial;
        const gen_before = a.renderer.strip_gen;

        a.window.last_input_tick = platform.nowTicks();
        try a.renderer.beginBackFrame();
        a.renderer.beginFrame();
        paintFullFrame(a, a.window.client_w, a.window.client_h);
        a.painter.last_painted_px = vp.scroll_px;
        a.painter.scroll_frame_clean = true;

        const margin_c: usize = @intCast(viewport.cursorScrollMarginRows(@intCast(rows)));
        fx.editor.setSinglePos(fx.buffer.lineColToByte(rows - 1 -| margin_c, 0));
        actions.execute(a, .move_down);
        try std.testing.expectEqual(gen_before, a.renderer.strip_gen);
        a.window.last_input_tick = platform.nowTicks();
        try a.renderer.beginBackFrame();
        a.renderer.beginFrame();
        paintFullFrame(a, a.window.client_w, a.window.client_h);
        a.painter.last_painted_px = vp.scroll_px;
        a.painter.scroll_frame_clean = true;

        const freq = viewport.qpcFreqCached(a);
        for (0..12) |_| {
            a.window.last_input_tick = platform.nowTicks();
            vp.scroll_anim_t0 -|= freq * 10 / 1000;
            _ = updateScrollTween(a);
            if (vp.scroll_px != a.painter.last_painted_px) {
                try std.testing.expect(scrollStepPaint(a));
                if (a.renderer.backend == .d2d) {
                    a.renderer.flushGraphics();
                    platform.gdiFlush();
                    const inc = try a.renderer.readbackPixels(alloc);
                    defer alloc.free(inc);
                    try a.renderer.beginBackFrame();
                    a.renderer.beginFrame();
                    paintFullFrame(a, a.window.client_w, a.window.client_h);
                    a.renderer.flushGraphics();
                    platform.gdiFlush();
                    const full = try a.renderer.readbackPixels(alloc);
                    defer alloc.free(full);
                    try std.testing.expectEqual(@as(usize, 0), Helper.diffFrames(inc, full, bw).count);
                }
                a.painter.last_painted_px = vp.scroll_px;
                a.painter.scroll_frame_clean = true;
            }
            if (!vp.scroll_anim_active) break;
        }
    }

    // 3. Rigid-body smoothness: across 5 consecutive Down presses (through every
    //    tween tick + landing) and 3 Up presses at default integer lineHeight,
    //    every visible line moves by the exact same pixel delta (0 accordion,
    //    0 backward row jumps, 0 incremental-vs-full diffs) on BOTH D2D & GDI+.
    {
        a.renderer.line_height = default_lh;
        a.window.client_w = 600;
        a.window.client_h = 520;
        try std.testing.expect(ensureBackBuffer(a, fx.dc, a.window.client_w, a.window.client_h));
        const bw: usize = @intCast(a.renderer.backSize().w);
        const bh: usize = @intCast(a.renderer.backSize().h);
        const rows = visibleRows(a);
        const margin_r: usize = @intCast(viewport.cursorScrollMarginRows(@intCast(rows)));
        const vp = &fx.editor.viewport;
        vp.* = .{};
        a.painter.last_edit_serial = fx.buffer.edit_serial;
        fx.editor.setSinglePos(fx.buffer.lineColToByte(rows - 1 -| margin_r, 0));
        for (0..12) |_| {
            try a.renderer.beginBackFrame();
            a.renderer.beginFrame();
            paintFullFrame(a, a.window.client_w, a.window.client_h);
        }
        a.painter.last_painted_px = vp.scroll_px;
        a.painter.scroll_frame_clean = true;

        const tx0: usize = @intFromFloat(@floor(viewport.textOriginX(a)));
        const tx1: usize = @min(bw - 40, tx0 + 250);
        const freq = viewport.qpcFreqCached(a);
        var prev_y: [6]?usize = @splat(null);

        for (0..5) |_| {
            actions.execute(a, .move_down);
            a.window.last_input_tick = platform.nowTicks();
            try a.renderer.beginBackFrame();
            a.renderer.beginFrame();
            paintFullFrame(a, a.window.client_w, a.window.client_h);
            a.painter.last_painted_px = vp.scroll_px;
            a.painter.scroll_frame_clean = true;

            for (0..12) |tick| {
                a.window.last_input_tick = platform.nowTicks();
                if (tick > 0) {
                    vp.scroll_anim_t0 -|= freq * 10 / 1000;
                    _ = updateScrollTween(a);
                }
                if (tick > 0 and vp.scroll_px != a.painter.last_painted_px) {
                    try std.testing.expect(scrollStepPaint(a));
                    a.renderer.flushGraphics();
                    platform.gdiFlush();
                    const inc = try a.renderer.readbackPixels(alloc);
                    defer alloc.free(inc);
                    try a.renderer.beginBackFrame();
                    a.renderer.beginFrame();
                    paintFullFrame(a, a.window.client_w, a.window.client_h);
                    a.renderer.flushGraphics();
                    platform.gdiFlush();
                    const full = try a.renderer.readbackPixels(alloc);
                    defer alloc.free(full);
                    try std.testing.expectEqual(@as(usize, 0), Helper.diffFrames(inc, full, bw).count);
                    a.painter.last_painted_px = vp.scroll_px;
                    a.painter.scroll_frame_clean = true;
                }
                a.renderer.flushGraphics();
                platform.gdiFlush();
                const frame = try a.renderer.readbackPixels(alloc);
                defer alloc.free(frame);

                var cur_y: [6]?usize = @splat(null);
                var min_dy: i32 = 9999;
                var max_dy: i32 = -9999;
                var tracked: usize = 0;
                for (0..6) |ti| {
                    const ln = 6 + ti;
                    if (ln % 5 == 2) continue;
                    const expected_y = viewport.padTop(a) + @as(f32, @floatFromInt(ln)) * default_lh - vp.scroll_px;
                    if (expected_y < 4.0 or expected_y + default_lh > paneRect(a, 0).h - 4.0) continue;
                    const ys: usize = @intFromFloat(@max(0.0, @floor(expected_y) - 2.0));
                    const ye: usize = @intFromFloat(@min(@as(f32, @floatFromInt(bh)), @ceil(expected_y + default_lh) + 2.0));
                    cur_y[ti] = Helper.firstInkY(frame, bw, bh, tx0, tx1, ys, ye);
                    if (cur_y[ti] != null and prev_y[ti] != null) {
                        const dy: i32 = @as(i32, @intCast(cur_y[ti].?)) - @as(i32, @intCast(prev_y[ti].?));
                        if (dy < min_dy) min_dy = dy;
                        if (dy > max_dy) max_dy = dy;
                        try std.testing.expect(dy <= 0); // never jumps backwards
                        tracked += 1;
                    }
                }
                if (tracked >= 2) {
                    try std.testing.expectEqual(min_dy, max_dy); // rigid-body motion: 0 accordion
                }
                prev_y = cur_y;
                if (!vp.scroll_anim_active) break;
            }
        }

        // Scroll back UP 3 rows across the top scroll margin and verify 0 incremental diffs.
        fx.editor.setSinglePos(fx.buffer.lineColToByte(vp.scroll_line + margin_r, 0));
        for (0..3) |_| {
            actions.execute(a, .move_up);
            a.window.last_input_tick = platform.nowTicks();
            try a.renderer.beginBackFrame();
            a.renderer.beginFrame();
            paintFullFrame(a, a.window.client_w, a.window.client_h);
            a.painter.last_painted_px = vp.scroll_px;
            a.painter.scroll_frame_clean = true;
            for (0..12) |_| {
                a.window.last_input_tick = platform.nowTicks();
                vp.scroll_anim_t0 -|= freq * 10 / 1000;
                _ = updateScrollTween(a);
                if (vp.scroll_px != a.painter.last_painted_px) {
                    try std.testing.expect(scrollStepPaint(a));
                    a.renderer.flushGraphics();
                    platform.gdiFlush();
                    const inc = try a.renderer.readbackPixels(alloc);
                    defer alloc.free(inc);
                    try a.renderer.beginBackFrame();
                    a.renderer.beginFrame();
                    paintFullFrame(a, a.window.client_w, a.window.client_h);
                    a.renderer.flushGraphics();
                    platform.gdiFlush();
                    const full = try a.renderer.readbackPixels(alloc);
                    defer alloc.free(full);
                    try std.testing.expectEqual(@as(usize, 0), Helper.diffFrames(inc, full, bw).count);
                    a.painter.last_painted_px = vp.scroll_px;
                    a.painter.scroll_frame_clean = true;
                }
                if (!vp.scroll_anim_active) break;
            }
        }
    }

    // 4. Split-pane (horizontal & vertical) + indent guides + adversarial 1px
    //    border-alignment step at 200% DPI (r.h=525, lh=52, dyi=+1 onto yoff=0):
    //    shifted active-pane border must never smear into the editor text.
    {
        var editor2 = Editor.init(alloc, &fx.buffer);
        defer editor2.deinit();
        var slots2 = [_]BufferSlot{
            .{ .buffer = &fx.buffer, .editor = &fx.editor },
            .{ .buffer = &fx.buffer, .editor = &editor2 },
        };
        var panes2 = [_]Pane{ .{ .editor_idx = 0 }, .{ .editor_idx = 1 } };
        const saved_dpi = a.renderer.dpi_scale;
        a.workspace.slots.items = slots2[0..];
        a.layout.panes.items = panes2[0..];
        a.layout.active_pane = 1;
        a.workspace.editor = &editor2;
        a.workspace.active = 1;
        defer {
            a.layout.active_pane = 0;
            a.workspace.editor = &fx.editor;
            a.workspace.active = 0;
            a.workspace.slots.items = slot_borrow[0..];
            a.layout.panes.items = pane_borrow[0..];
            a.window.show_indent_guides = false;
            a.layout.two_vertical = false;
            a.renderer.dpi_scale = saved_dpi;
            a.renderer.line_height = default_lh;
        }
        a.window.show_indent_guides = true;
        a.window.show_status_bar = false;
        a.renderer.dpi_scale = 2.0;
        a.renderer.line_height = 52.0;
        a.window.client_w = 700;
        a.window.client_h = 525; // padTop=4 + 10*52 = 524, r.h-1=524 lands on row boundary!
        try std.testing.expect(ensureBackBuffer(a, fx.dc, a.window.client_w, a.window.client_h));
        const bw: usize = @intCast(a.renderer.backSize().w);

        for ([_]bool{ false, true }) |two_vert| {
            a.layout.two_vertical = two_vert;
            editor2.viewport = .{};
            editor2.viewport.scroll_px = 51.0;
            editor2.viewport.scroll_px_target = 51.0;
            editor2.viewport.scroll_line = viewport.rowFromPx(a, 51.0);
            editor2.setSinglePos(fx.buffer.lineColToByte(2, 2));
            a.painter.last_edit_serial = fx.buffer.edit_serial;
            for (0..12) |_| {
                try a.renderer.beginBackFrame();
                a.renderer.beginFrame();
                paintFullFrame(a, a.window.client_w, a.window.client_h);
            }
            a.painter.last_painted_px = 51.0;
            a.painter.scroll_frame_clean = true;

            // Step +1px onto exact row boundary (yoff=0): old bottom border shifts
            // up by 1px into [r.h-4..r.h-1) and must be cleaned without smearing.
            editor2.viewport.scroll_px = 52.0;
            editor2.viewport.scroll_px_target = 52.0;
            editor2.viewport.scroll_line = viewport.rowFromPx(a, 52.0);
            a.window.last_input_tick = platform.nowTicks();
            try std.testing.expect(scrollStepPaint(a));
            a.renderer.flushGraphics();
            platform.gdiFlush();
            const inc_dn = try a.renderer.readbackPixels(alloc);
            defer alloc.free(inc_dn);

            try a.renderer.beginBackFrame();
            a.renderer.beginFrame();
            paintFullFrame(a, a.window.client_w, a.window.client_h);
            a.renderer.flushGraphics();
            platform.gdiFlush();
            const full_dn = try a.renderer.readbackPixels(alloc);
            defer alloc.free(full_dn);
            const d_dn = Helper.diffFrames(inc_dn, full_dn, bw);
            if (d_dn.count != 0) {
                std.debug.print("split two_vert={} dn diff={} bbox x[{}..{}] y[{}..{}]\n", .{ two_vert, d_dn.count, d_dn.minx, d_dn.maxx, d_dn.miny, d_dn.maxy });
            }
            try std.testing.expectEqual(@as(usize, 0), d_dn.count);

            // Step -1px back up: old top border shifts down by 1px and must be cleaned.
            a.painter.last_painted_px = 52.0;
            a.painter.scroll_frame_clean = true;
            editor2.viewport.scroll_px = 51.0;
            editor2.viewport.scroll_px_target = 51.0;
            editor2.viewport.scroll_line = viewport.rowFromPx(a, 51.0);
            try std.testing.expect(scrollStepPaint(a));
            a.renderer.flushGraphics();
            platform.gdiFlush();
            const inc_up = try a.renderer.readbackPixels(alloc);
            defer alloc.free(inc_up);

            try a.renderer.beginBackFrame();
            a.renderer.beginFrame();
            paintFullFrame(a, a.window.client_w, a.window.client_h);
            a.renderer.flushGraphics();
            platform.gdiFlush();
            const full_up = try a.renderer.readbackPixels(alloc);
            defer alloc.free(full_up);
            const d_up = Helper.diffFrames(inc_up, full_up, bw);
            if (d_up.count != 0) {
                std.debug.print("split two_vert={} up diff={} bbox x[{}..{}] y[{}..{}]\n", .{ two_vert, d_up.count, d_up.minx, d_up.maxx, d_up.miny, d_up.maxy });
            }
            try std.testing.expectEqual(@as(usize, 0), d_up.count);
        }
    }
}

test "VSync pacing (60Hz/144Hz), margin start row, hold smooth scroll, horizontal tween, and Ctrl+End match full repaints with 0 diffs" {
    const alloc = std.testing.allocator;

    var text_list: std.ArrayList(u8) = .empty;
    defer text_list.deinit(alloc);
    for (0..55) |i| {
        var line_buf: [140]u8 = undefined;
        const line = std.fmt.bufPrint(
            &line_buf,
            "    const row_{d:0>3} = alpha_beta_gamma_{d} + horizontal_margin_probe_0123456789abcdefghijklmnopqrstuvwxyz_0123456789;\n",
            .{ i, i },
        ) catch unreachable;
        try text_list.appendSlice(alloc, line);
    }

    var buffer = try Buffer.init(alloc, text_list.items);
    defer buffer.deinit();
    var editor = Editor.init(alloc, &buffer);
    defer editor.deinit();

    const Helper = struct {
        fn syncState(app_p: *App) void {
            app_p.window.last_input_tick = platform.nowTicks();
            if (app_p.viewport.sb_hold_until != 0) {
                app_p.viewport.sb_hold_until = qpcNow() +% viewport.qpcFreqCached(app_p) * 60;
            }
            app_p.viewport.sb_fade_active = false;
        }
        fn seedFull(app_p: *App) !void {
            syncState(app_p);
            try app_p.renderer.beginBackFrame();
            app_p.renderer.beginFrame();
            paintFullFrame(app_p, app_p.window.client_w, app_p.window.client_h);
            app_p.painter.last_painted_px = app_p.workspace.editor.viewport.scroll_px;
            app_p.painter.scroll_frame_clean = true;
            app_p.painter.invalidated = false;
            app_p.painter.inc_pending = .none;
            app_p.painter.need_full = false;
            app_p.window.redraw_requested = false;
        }
        fn checkParity(al: std.mem.Allocator, app_p: *App, bw: usize, label: []const u8) !void {
            app_p.renderer.flushGraphics();
            platform.gdiFlush();
            const got = try app_p.renderer.readbackPixels(al);
            defer al.free(got);

            syncState(app_p);
            try app_p.renderer.beginBackFrame();
            app_p.renderer.beginFrame();
            paintFullFrame(app_p, app_p.window.client_w, app_p.window.client_h);
            app_p.renderer.flushGraphics();
            platform.gdiFlush();
            const want = try app_p.renderer.readbackPixels(al);
            defer al.free(want);

            var diffs: usize = 0;
            for (got, 0..) |px, idx| {
                if (px != want[idx]) diffs += 1;
            }
            if (diffs > 0) {
                std.debug.print("vsync parity diff label={s} backend={} diffs={} bw={}\n", .{ label, app_p.renderer.backend, diffs, bw });
            }
            try std.testing.expectEqual(@as(usize, 0), diffs);
        }
    };

    for ([_]bool{ true, false }) |try_d2d| {
        editor.viewport = .{};
        editor.setSinglePos(0);

        var app_local: App = .{};
        app_local.allocator = alloc;
        const a: *App = &app_local;

        var slot_borrow = [_]BufferSlot{.{ .buffer = &buffer, .editor = &editor }};
        var pane_borrow = [_]Pane{.{ .editor_idx = 0 }};
        a.workspace.slots.items = slot_borrow[0..];
        a.layout.panes.items = pane_borrow[0..];
        a.workspace.active = 0;
        a.workspace.buffer = &buffer;
        a.workspace.editor = &editor;
        a.window.client_w = 560;
        a.window.client_h = 420;

        const dc = platform.getDC(null);
        const mem_dc = platform.createCompatibleDC(dc);
        defer {
            destroyBackBuffer(a);
            a.renderer.shutdown();
            platform.deleteDC(mem_dc);
            platform.releaseDC(null, dc);
            a.deferred.deinit(alloc);
            a.clipboard_meta.deinit(alloc);
            a.workspace.slots.items = &.{};
            a.layout.panes.items = &.{};
            a.workspace.buffer = undefined;
            a.workspace.editor = undefined;
        }
        try std.testing.expect(ensureBackBuffer(a, dc, a.window.client_w, a.window.client_h));
        try a.renderer.startup();
        if (try_d2d) a.renderer.tryUpgradeToD2d();
        try a.renderer.createMeasureContext(dc);
        try a.renderer.makeResources(std.unicode.utf8ToUtf16LeStringLiteral("Cascadia Mono"), a.theme);
        a.viewport.char_advance = a.renderer.measureText("0");
        a.painter.last_edit_serial = buffer.edit_serial;

        const r = paneRect(a, 0);
        a.layout.draw_x0 = r.x;
        a.layout.draw_y0 = r.y;
        a.layout.draw_w = r.w;
        a.layout.draw_h = r.h;

        const bw: usize = @intCast(a.renderer.backSize().w);
        const rows = visibleRows(a);
        const margin: usize = @intCast(viewport.cursorScrollMarginRows(@intCast(rows)));
        try std.testing.expect(rows >= 12);
        try std.testing.expect(margin > 0);
        const lh = lineHeight(a);
        const freq = viewport.qpcFreqCached(a);
        const vp = &editor.viewport;

        // Warm top strips (rows 0..rows+8) so GDI+ subpixel AA matches strip cache hits.
        for ([_]f32{ 0.0, 6.0 * lh }) |warm_px| {
            vp.scroll_px = warm_px;
            vp.scroll_px_target = warm_px;
            vp.scroll_line = viewport.rowFromPx(a, warm_px);
            for (0..3) |_| {
                Helper.syncState(a);
                try a.renderer.beginBackFrame();
                a.renderer.beginFrame();
                paintFullFrame(a, a.window.client_w, a.window.client_h);
            }
        }

        // 1. Margin start row (rows - margin), frame-0 lead-in, and 60Hz VSync loop.
        vp.* = .{};
        editor.setSinglePos(buffer.lineColToByte(rows - 1 -| margin, 0));
        a.window.frame_time_qpc = 100_000_000;
        a.window.frame_dt_sec = 1.0 / 60.0;
        try Helper.seedFull(a);

        const prev_px0 = vp.scroll_px;
        actions.execute(a, .move_down);
        try std.testing.expectEqual(rows - margin, buffer.byteToLineCol(editor.primary().cursor).line);
        try std.testing.expect(vp.scroll_px > prev_px0);
        try std.testing.expect(vp.scroll_anim_active);
        try std.testing.expect(a.window.redraw_requested);

        // Frame 0 paint clears redraw_requested before painting and re-arms via isAnimating.
        a.window.redraw_requested = false;
        Helper.syncState(a);
        paint(a, mem_dc);
        try Helper.checkParity(alloc, a, bw, "60hz-frame0");
        try std.testing.expect(!viewport.isAnimating(a) or a.window.redraw_requested);

        const step60 = @max(@as(u64, 1), freq / 60);
        var saw_60hz_rearm = a.window.redraw_requested;
        for (0..32) |_| {
            if (!viewport.isAnimating(a) and !a.painter.invalidated and !a.window.redraw_requested) break;
            a.window.frame_time_qpc += step60;
            a.window.frame_dt_sec = 1.0 / 60.0;
            _ = widgets.stepFrame(a);
            if (a.painter.invalidated or a.window.redraw_requested) {
                a.window.redraw_requested = false;
                Helper.syncState(a);
                paint(a, mem_dc);
                try Helper.checkParity(alloc, a, bw, "60hz-step");
                if (viewport.isAnimating(a)) {
                    try std.testing.expect(a.window.redraw_requested);
                    saw_60hz_rearm = true;
                } else {
                    try std.testing.expect(!a.window.redraw_requested);
                    break;
                }
            }
        }
        try std.testing.expect(saw_60hz_rearm);
        try std.testing.expect(!viewport.isAnimating(a));
        try std.testing.expect(!a.window.redraw_requested);
        try std.testing.expectEqual(@as(usize, 1), vp.scroll_line);

        // 2. 144Hz VSync pacing scrolling back UP across top margin.
        vp.* = .{};
        vp.scroll_px = 4.0 * lh;
        vp.scroll_px_target = 4.0 * lh;
        vp.scroll_line = 4;
        editor.setSinglePos(buffer.lineColToByte(4 + margin, 0));
        a.window.frame_dt_sec = 1.0 / 144.0;
        try Helper.seedFull(a);

        const prev_up_px = vp.scroll_px;
        actions.execute(a, .move_up);
        try std.testing.expect(vp.scroll_px < prev_up_px);
        try std.testing.expect(vp.scroll_anim_active);
        a.window.redraw_requested = false;
        Helper.syncState(a);
        paint(a, mem_dc);
        try Helper.checkParity(alloc, a, bw, "144hz-frame0");

        const step144 = @max(@as(u64, 1), freq / 144);
        var saw_144hz_rearm = a.window.redraw_requested;
        for (0..64) |_| {
            if (!viewport.isAnimating(a) and !a.painter.invalidated and !a.window.redraw_requested) break;
            a.window.frame_time_qpc += step144;
            a.window.frame_dt_sec = 1.0 / 144.0;
            _ = widgets.stepFrame(a);
            if (a.painter.invalidated or a.window.redraw_requested) {
                a.window.redraw_requested = false;
                Helper.syncState(a);
                paint(a, mem_dc);
                try Helper.checkParity(alloc, a, bw, "144hz-step");
                if (viewport.isAnimating(a)) {
                    try std.testing.expect(a.window.redraw_requested);
                    saw_144hz_rearm = true;
                } else {
                    try std.testing.expect(!a.window.redraw_requested);
                    break;
                }
            }
        }
        try std.testing.expect(saw_144hz_rearm);
        try std.testing.expect(!viewport.isAnimating(a));
        try std.testing.expect(!a.window.redraw_requested);
        try std.testing.expectEqual(@as(usize, 3), vp.scroll_line);

        // 3. Keyboard hold smooth-scroll (vertical down, then horizontal right -> need_full).
        vp.* = .{};
        editor.setSinglePos(0);
        try Helper.seedFull(a);
        viewport.startHoldSmoothScroll(a, .down, false, 'J');
        a.window.redraw_requested = true;
        for (0..3) |_| {
            a.window.frame_time_qpc += step60;
            a.window.frame_dt_sec = 1.0 / 60.0;
            _ = widgets.stepFrame(a);
            a.window.redraw_requested = false;
            Helper.syncState(a);
            paint(a, mem_dc);
            try Helper.checkParity(alloc, a, bw, "hold-down");
            try std.testing.expect(a.window.redraw_requested);
        }
        try std.testing.expect(vp.scroll_px > 0.0);

        viewport.startHoldSmoothScroll(a, .right, false, 'L');
        for (0..3) |_| {
            a.window.frame_time_qpc += step60;
            a.window.frame_dt_sec = 1.0 / 60.0;
            _ = widgets.stepFrame(a);
            a.window.redraw_requested = false;
            Helper.syncState(a);
            paint(a, mem_dc);
            try Helper.checkParity(alloc, a, bw, "hold-right");
            try std.testing.expect(a.window.redraw_requested);
        }
        try std.testing.expect(vp.scroll_x > 0.0);

        viewport.stopHoldSmoothScroll(a);
        a.window.redraw_requested = false;
        Helper.syncState(a);
        paint(a, mem_dc);
        try std.testing.expect(!viewport.isAnimating(a));
        try std.testing.expect(!a.window.redraw_requested);

        // 4. Horizontal cursor-follow .lerp tween parity.
        vp.* = .{};
        editor.setSinglePos(buffer.lineColToByte(0, 75));
        vp.scroll_x = 0.0;
        vp.scroll_x_target = 0.0;
        a.window.frame_dt_sec = 1.0 / 60.0;
        try Helper.seedFull(a);

        viewport.ensureCursorVisible(a);
        try std.testing.expect(vp.scroll_x_anim_active);
        try std.testing.expect(vp.scroll_x > 0.0);
        try std.testing.expect(vp.scroll_x_target > 0.0);
        for (0..32) |_| {
            a.window.frame_time_qpc += step60;
            a.window.frame_dt_sec = 1.0 / 60.0;
            _ = widgets.stepFrame(a);
            if (a.painter.invalidated or a.window.redraw_requested) {
                a.window.redraw_requested = false;
                Helper.syncState(a);
                paint(a, mem_dc);
                try Helper.checkParity(alloc, a, bw, "horiz-tween");
                if (!viewport.isAnimating(a)) {
                    try std.testing.expect(!a.window.redraw_requested);
                    break;
                }
            } else if (!viewport.isAnimating(a)) {
                break;
            }
        }
        try std.testing.expect(!viewport.isAnimating(a));
        try std.testing.expectEqual(vp.scroll_x_target, vp.scroll_x);

        // 5. Ctrl+End max scroll clamping + landing parity.
        const max_px = maxScrollPx(a);
        vp.* = .{};
        vp.scroll_px = max_px;
        vp.scroll_px_target = max_px;
        vp.scroll_line = viewport.rowFromPx(a, max_px);
        for (0..3) |_| {
            Helper.syncState(a);
            try a.renderer.beginBackFrame();
            a.renderer.beginFrame();
            paintFullFrame(a, a.window.client_w, a.window.client_h);
        }

        vp.* = .{};
        editor.setSinglePos(0);
        try Helper.seedFull(a);
        actions.execute(a, .jump_to_file_end);
        try std.testing.expectEqual(max_px, vp.scroll_px_target);
        try std.testing.expect(vp.scroll_px > 0.0);

        a.window.redraw_requested = false;
        Helper.syncState(a);
        paint(a, mem_dc);
        for (0..32) |_| {
            if (!viewport.isAnimating(a) and !a.painter.invalidated and !a.window.redraw_requested) break;
            a.window.frame_time_qpc += step60;
            a.window.frame_dt_sec = 1.0 / 60.0;
            _ = widgets.stepFrame(a);
            if (a.painter.invalidated or a.window.redraw_requested) {
                a.window.redraw_requested = false;
                Helper.syncState(a);
                paint(a, mem_dc);
                if (a.renderer.backend == .d2d) {
                    try Helper.checkParity(alloc, a, bw, "ctrl-end-step");
                }
                if (!viewport.isAnimating(a)) {
                    try std.testing.expect(!a.window.redraw_requested);
                    break;
                }
            }
        }
        try std.testing.expect(!viewport.isAnimating(a));
        try std.testing.expect(!a.window.redraw_requested);
        try std.testing.expectEqual(max_px, vp.scroll_px);
        try std.testing.expectEqual(buffer.lineCount() - rows, vp.scroll_line);
        try Helper.checkParity(alloc, a, bw, "ctrl-end-land");
    }
}

test "P2-27: line_wrap split panes hit wrap_cache without rebuild and inactive pane visibleRows uses draw_h" {
    const alloc = std.testing.allocator;
    var app_local: App = .{};
    app_local.allocator = alloc;
    const a: *App = &app_local;
    defer {
        viewport.freeWrapTables(a);
        app_local.clipboard_meta.deinit(alloc);
        app_local.workspace.buffer = undefined;
        app_local.workspace.editor = undefined;
    }

    var buf0 = try Buffer.init(
        alloc,
        repeatBytes("pane zero wrapped content alpha beta gamma delta epsilon zeta eta theta iota kappa lambda\n", 18),
    );
    defer buf0.deinit();
    var ed0 = Editor.init(alloc, &buf0);
    defer ed0.deinit();

    var buf1 = try Buffer.init(
        alloc,
        repeatBytes("pane one different wrapped text 012345678901234567890123456789012345678901234567890123456\n", 26),
    );
    defer buf1.deinit();
    var ed1 = Editor.init(alloc, &buf1);
    defer ed1.deinit();

    try app_local.workspace.slots.append(alloc, .{ .buffer = &buf0, .editor = &ed0 });
    try app_local.workspace.slots.append(alloc, .{ .buffer = &buf1, .editor = &ed1 });
    defer app_local.workspace.slots.deinit(alloc);
    try app_local.layout.panes.append(alloc, .{ .editor_idx = 0 });
    try app_local.layout.panes.append(alloc, .{ .editor_idx = 1 });
    defer app_local.layout.panes.deinit(alloc);

    app_local.workspace.active = 0;
    app_local.workspace.buffer = &buf0;
    app_local.workspace.editor = &ed0;
    app_local.layout.active_pane = 0;
    app_local.layout.two_vertical = true;
    app_local.layout.split_ratio_y = 0.25;
    app_local.layout.line_wrap = true;
    app_local.window.client_w = 480;
    app_local.window.client_h = 560;

    const dc = platform.getDC(null);
    defer platform.releaseDC(null, dc);
    try std.testing.expect(ensureBackBuffer(a, dc, app_local.window.client_w, app_local.window.client_h));
    defer destroyBackBuffer(a);
    try app_local.renderer.startup();
    app_local.renderer.tryUpgradeToD2d();
    defer app_local.renderer.shutdown();
    try app_local.renderer.beginBackFrame();
    try app_local.renderer.createMeasureContext(dc);
    try app_local.renderer.makeResources(std.unicode.utf8ToUtf16LeStringLiteral("Cascadia Mono"), app_local.theme);
    app_local.viewport.char_advance = app_local.renderer.measureText("0");

    // 1. Inactive pane visibleRows must honor layout.draw_h when set (> 0).
    const r0 = paneRect(a, 0);
    const r1 = paneRect(a, 1);
    try std.testing.expect(r1.h > r0.h + lineHeight(a) * 2.0);
    a.layout.draw_h = 0.0;
    const rows_active = visibleRows(a);
    a.layout.draw_h = r1.h;
    const rows_inactive = visibleRows(a);
    a.layout.draw_h = 0.0;
    try std.testing.expect(rows_inactive > rows_active);

    // 2. Paint a full 2-pane wrapped frame so both panes populate primary + wrap_cache.
    try a.renderer.beginBackFrame();
    a.renderer.beginFrame();
    paintFullFrame(a, a.window.client_w, a.window.client_h);
    a.renderer.flushGraphics();

    // Capture Pane 0 and Pane 1 wrap table identities (key, total, slice ptr).
    a.workspace.buffer = &buf0;
    a.workspace.editor = &ed0;
    a.layout.draw_w = r0.w;
    a.layout.draw_h = r0.h;
    const total0 = viewport.ensureWrapTable(a);
    const key0 = a.layout.wrap_key;
    const ptr0 = a.layout.wrap_first_row.ptr;
    try std.testing.expect(total0 > buf0.lineCount());

    a.workspace.buffer = &buf1;
    a.workspace.editor = &ed1;
    a.layout.draw_w = r1.w;
    a.layout.draw_h = r1.h;
    const total1 = viewport.ensureWrapTable(a);
    const key1 = a.layout.wrap_key;
    const ptr1 = a.layout.wrap_first_row.ptr;
    try std.testing.expect(total1 > buf1.lineCount());
    try std.testing.expect(key0 != key1);
    try std.testing.expect(ptr0 != ptr1);

    // Switching back to Pane 0 MUST hit wrap_cache (same slice ptr0, zero rebuild),
    // while Pane 1's table stays parked in wrap_cache.
    a.workspace.buffer = &buf0;
    a.workspace.editor = &ed0;
    a.layout.draw_w = r0.w;
    a.layout.draw_h = r0.h;
    try std.testing.expectEqual(total0, viewport.ensureWrapTable(a));
    try std.testing.expectEqual(key0, a.layout.wrap_key);
    try std.testing.expectEqual(ptr0, a.layout.wrap_first_row.ptr);
    var pane1_cached = false;
    for (a.layout.wrap_cache) |slot| {
        if (slot.key == key1 and slot.first_row.ptr == ptr1 and slot.total == total1) {
            pane1_cached = true;
            break;
        }
    }
    try std.testing.expect(pane1_cached);

    // Switching back to Pane 1 MUST likewise hit wrap_cache with the exact ptr1.
    a.workspace.buffer = &buf1;
    a.workspace.editor = &ed1;
    a.layout.draw_w = r1.w;
    a.layout.draw_h = r1.h;
    try std.testing.expectEqual(total1, viewport.ensureWrapTable(a));
    try std.testing.expectEqual(key1, a.layout.wrap_key);
    try std.testing.expectEqual(ptr1, a.layout.wrap_first_row.ptr);

    a.layout.draw_w = 0.0;
    a.layout.draw_h = 0.0;
}
