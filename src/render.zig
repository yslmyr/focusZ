// Renderer: the drawing abstraction focusZ paints through (like focus's
// modules/Simp + src/draw.jai role). The GDI+ implementation below is the
// first backend; a Direct2D/DirectWrite backend plugs in behind the same
// surface. Backend-agnostic handles:
pub const Brush = *anyopaque; // opaque solid-color brush handle
pub const Strip = strips.Strip; // opaque pre-rendered line strip handle (render/strips.zig owns the cache)
pub const Backend = d2d.Backend;

const std = @import("std");

const wchar = @import("wchar.zig");
const num = @import("num.zig");
const platform = @import("platform/mod.zig");

pub const gdip = @import("c.zig").w;
const Theme = @import("theme.zig").Theme;
const highlight = @import("token.zig");
const token_kind_count = @typeInfo(highlight.TokenKind).@"enum".field_names.len;

// Font metrics (focus defaults: Cascadia Mono, 14pt, line height scale 120%).
// The embedded TTF and the 120% line-height scale live in render/text.zig
// (text.cascadia_mono_ttf / text.line_height_scale); runtime font_size_pt
// lives per-Renderer on `Renderer.font_size_pt`.

// mingw's gdiplusgpstubs.h declares handles as opaque types:
// typedef void GpGraphics;
// so pointers to them are ?*GpXxx in Zig.

const text = @import("render/text.zig");
const strips = @import("render/strips.zig");
const d2d = @import("render/d2d.zig");

// Shared D2D/DWrite COM interop helpers (defined in render/text.zig, the file
// that owns the factories); aliased so the D2D device chain below keeps
// calling them unqualified.
const comQueryInterface = text.comQueryInterface;
const comRelease = text.comRelease;
const asBase = text.asBase;
const asBrush = text.asBrush;
const asRenderTarget = text.asRenderTarget;

// Text pipeline public surface (implementations in src/render/text.zig).
pub const toUtf16 = text.toUtf16;
pub const fallbackGlyphAvailable = text.fallbackGlyphAvailable;
pub const dwriteLineMetrics = text.dwriteLineMetrics;
pub const monoFastWidth = text.monoFastWidth;
pub const dwriteLayoutWidth = text.dwriteLayoutWidth;
pub const utf16CodepointUnits = text.utf16CodepointUnits;
pub const utf16CodepointBytes = text.utf16CodepointBytes;

// D2D constants / backend override live in src/render/d2d.zig so d2d.zig never
// imports render.zig back; re-exported here for established call sites.
pub const d2derr_recreate_target = d2d.d2derr_recreate_target;

/// ARGB (0xAARRGGBB) -> D2D color.
pub fn argbToColorF(argb: u32) gdip.D2D1_COLOR_F {
    return .{
        .r = @as(f32, @floatFromInt((argb >> 16) & 0xFF)) / 255.0,
        .g = @as(f32, @floatFromInt((argb >> 8) & 0xFF)) / 255.0,
        .b = @as(f32, @floatFromInt(argb & 0xFF)) / 255.0,
        .a = @as(f32, @floatFromInt((argb >> 24) & 0xFF)) / 255.0,
    };
}

/// Physical desktop DPI via GetDeviceCaps (shared by both backends' font
/// sizing: DWrite formats take pixel sizes, GDI+ fonts take px at UnitPixel).
pub const desktopDpi = platform.desktopDpi;

/// FOCUSZ_BACKEND=gdip|d2d pins the backend (parity checks and bisecting a
/// rendering regression); unset/unknown means "try D2D, fall back to GDI+".
pub const forcedBackend = d2d.forcedBackend;

// Opt-in diagnostics live in platform; re-export render.trace as a facade.
pub const trace = platform.trace;

pub const Renderer = struct {
    // A6 split: the D2D device chain lives in render/d2d.zig as plain fns
    // taking `self: anytype` (cycle-free); thin typed wrappers here keep
    // value-receiver auto-ref (`r.method()`) identical across all callers.
    pub fn releaseComDeviceObjects(self: *Renderer) void {
        d2d.releaseComDeviceObjects(self);
    }
    pub fn revertToGdip(self: *Renderer) void {
        d2d.revertToGdip(self);
    }
    pub fn endFrameDraw(self: *Renderer) void {
        d2d.endFrameDraw(self);
    }
    pub fn presentSwapchain(self: *Renderer, animated: bool) bool {
        return d2d.presentSwapchain(self, animated);
    }
    pub fn releaseDeviceChain(self: *Renderer) void {
        d2d.releaseDeviceChain(self);
    }
    pub fn recoverDeviceLost(self: *Renderer) bool {
        return d2d.recoverDeviceLost(self);
    }
    pub fn tryInitD2d(self: *Renderer) void {
        d2d.tryInitD2d(self);
    }
    pub fn resizeFrameBitmap(self: *Renderer, bw: i32, bh: i32) bool {
        return d2d.resizeFrameBitmap(self, bw, bh);
    }
    pub fn resizeSwapchain(self: *Renderer, bw: i32, bh: i32) bool {
        return d2d.resizeSwapchain(self, bw, bh);
    }
    pub fn resizeDeviceBitmaps(self: *Renderer, bw: i32, bh: i32) bool {
        return d2d.resizeDeviceBitmaps(self, bw, bh);
    }
    pub fn attachHwnd(self: *Renderer, hwnd: gdip.HWND) void {
        d2d.attachHwnd(self, hwnd);
    }
    pub const wpg = d2d.wpg;
    pub fn mapFramePixels(self: *Renderer, dst: []u32) !void {
        return d2d.mapFramePixels(self, dst);
    }
    pub fn readbackPixelsD2d(self: *Renderer, alloc: std.mem.Allocator) ![]u32 {
        return d2d.readbackPixelsD2d(self, alloc);
    }
    pub fn tryUpgradeToD2d(self: *Renderer) void {
        d2d.tryUpgradeToD2d(self);
    }
    token: usize = 0,
    backend: Backend = .gdip,
    graphics: ?*gdip.GpGraphics = null, // draw context (per-paint, memory DC)
    measure_graphics: ?*gdip.GpGraphics = null, // measure context (long-lived, window DC)
    font: ?*gdip.GpFont = null,
    /// GDI+ has NO automatic font fallback (unlike the DWrite chain): the
    /// GDI+-only surfaces (palette, notify) need an explicit CJK font for
    /// Chinese rows/prompts, or the runs draw blank. Null when no system
    /// CJK family resolves (degenerate machine: runs fall back to self.font).
    cjk_font: ?*gdip.GpFont = null,
    string_format: ?*gdip.GpStringFormat = null, // GenericTypographic
    font_collection: ?*gdip.GpFontCollection = null, // private collection holding Fira Code
    line_height: f32 = 0, // computed from font metrics * scale
    dpi_scale: f32 = 1.0, // physical_dpi / 96 (layout scaling factor)
    dpi_override: f32 = 0.0, // per-monitor DPI override from WM_DPICHANGED (0 = use desktopDpi)
    font_size_pt: f32 = 14.0, // runtime-adjustable (focus Ctrl+Plus/Minus/0)
    font_px: f32 = 0, // physical text height in pixels (IME composition font)
    theme_bg: u32 = 0xFF_1E_1E_1E, // theme background (palette clears to this)

    // ---- D2D/DWrite backend state (valid when backend == .d2d) ----
    // D3D11 -> D2D device -> device context; the frame surface is a
    // GDI-compatible device bitmap presented via GDI interop BitBlt, so the
    // WM_PAINT pipeline and the scroll fast path keep their shape.
    d3d_dev: ?*gdip.ID3D11Device = null,
    dxgi_dev: ?*gdip.IDXGIDevice = null,
    d2d_dev: ?*gdip.ID2D1Device = null,
    dctx: ?*gdip.ID2D1DeviceContext = null,
    d3d_ctx: ?*gdip.ID3D11DeviceContext = null, // immediate context (CopyResource present)
    // Windowed GPU presentation: a flip-model swapchain bound to `hwnd`.
    // Flip discards back-buffer contents every Present, but the incremental
    // scroll model needs the previous frame, so all drawing actually lands
    // on `canvas_tex` (a plain render-target texture) and present() copies
    // it into the back buffer — one GPU blit, no CPU readback. Headless
    // renderers (tests) have no hwnd and keep the device-bitmap path.
    hwnd: gdip.HWND = null,
    swapchain: ?*gdip.IDXGISwapChain1 = null,
    canvas_tex: ?*gdip.ID3D11Texture2D = null,
    // Strips rasterize on a second device context of the same D2D device.
    // The frame context cannot SetTarget while a pane clip is pushed, and
    // re-pushing the clip onto the strip target reinterprets its coordinates
    // in strip space (both measured: the strip then receives 0 pixels — the
    // white-window bug). An independent context sidesteps retargeting the
    // frame entirely: strips render clipless on their own target while the
    // pane clip stays live, exactly like the GDI+ path swaps in a strip
    // Graphics. Brushes and bitmaps are device resources, shared across the
    // contexts of one device.
    strip_ctx: ?*gdip.ID2D1DeviceContext = null,
    frame_bmp: ?*gdip.ID2D1Bitmap1 = null, // the D2D "back buffer" (front)
    // Second full-size target bitmap. ID2D1Bitmap::CopyFromBitmap documents
    // overlapping source/destination as undefined, and scroll shifts are
    // exactly that, so each shift copies through the other buffer and then
    // swaps the two. Allocating both up front means the swap itself is free.
    aux_bmp: ?*gdip.ID2D1Bitmap1 = null,
    frame_draw_open: bool = false, // a BeginDraw session is active on dctx
    // Pushed clip rects. D2D keeps the clip on the *device context*, not on the
    // target, and retargeting while a clip is pushed corrupts the context: the
    // next EndDraw fails with D2DERR_WRONG_STATE and nothing in the bitmap gets
    // flushed (this is what painted the window white). Strips retarget, so the
    // renderer remembers the stack and unwinds it around every SetTarget.
    clip_stack: [8][4]f32 = @splat(@splat(0)),
    clip_depth: usize = 0,
    clip_overflow: usize = 0,
    translate_stack: [4][2]f32 = @splat(@splat(0)),
    translate_depth: usize = 0,
    translate_overflow: usize = 0,

    text_format: ?*gdip.IDWriteTextFormat = null,
    dw_baseline: f32 = 0, // DWrite line baseline (px) for draw positioning
    gdip_line_h: f32 = 0, // GDI+ font line spacing (cell-centering on the gdip backend)
    dw_line_h: f32 = 0, // raw DWrite line height (px)
    strip_bmp_d2d: ?*gdip.ID2D1Bitmap1 = null, // strip being rendered
    scratch_brush: ?*gdip.ID2D1SolidColorBrush = null, // reused per-frame ARGB brush (scrollbar/rounded rects)
    // Device-loss recovery (TDR / driver upgrade): makeResources records the
    // last theme + family here so a rebuilt device chain can restore the
    // brush set without App cooperation.
    last_theme: Theme = .{},
    last_family: [64:0]u16 = @splat(0),
    d2d_device_lost: bool = false,
    d2d_recover_failures: u8 = 0, // consecutive failed recoveries
    last_present_occluded: bool = false,
    // Reused CPU buffer for D2D presentation (see present).
    present_alloc: std.mem.Allocator = std.heap.page_allocator,
    present_pixels: []u32 = &.{},

    // Allocator for lazily allocated measure_cache and strip_cache slices
    // (keeps Renderer small on the stack/App struct; freed in shutdown).
    cache_alloc: std.mem.Allocator = std.heap.c_allocator,

    // Direct-mapped hash->width cache for text measurement (FNV-1a over the
    // UTF-16 units). Widths depend only on (font, format), which are fixed
    // between makeResources calls; each frame measures the same tokens, line
    // numbers and prefixes over and over, and GDI+ MeasureString is about
    // half of the per-frame text cost. 64-bit collisions are negligible.
    measure_cache: []text.MeasureEntry = &.{},

    // Rendered-line strips: key = FNV-1a of the line bytes (line numbers and
    // wrap segments use their own key spaces); gen invalidates everything on
    // edits without freeing — bitmaps are released lazily on slot reuse.
    strip_cache: []strips.StripEntry = &.{},
    strip_gen: u64 = 1,

    strip_bmp: ?*gdip.GpBitmap = null, // strip being rendered (beginStrip..endStrip)
    strip_g: ?*gdip.GpGraphics = null,
    saved_graphics: ?*gdip.GpGraphics = null,
    strips_created_this_frame: u32 = 0, // miss-storm guard (fast drag jumps)

    white_brush: ?Brush = null,
    cursor_brush: ?Brush = null,
    gutter_brush: ?Brush = null,
    back_brush: ?Brush = null,
    line_no_brush: ?Brush = null, // gutter line numbers
    selection_brush: ?Brush = null, // selection highlight
    current_line_brush: ?Brush = null, // current line highlight
    overlay_bg_brush: ?Brush = null, // command palette input bar background
    keyword_brush: ?Brush = null,
    comment_brush: ?Brush = null,
    string_brush: ?Brush = null,
    number_brush: ?Brush = null,
    // One brush per highlight.TokenKind (focus Token_Type -> code_* colors).
    token_brushes: [token_kind_count]?Brush = @splat(null),
    search_brush: ?Brush = null,
    indent_guide_brush: ?Brush = null, // focus INDENT_GUIDE color
    list_hover_brush: ?Brush = null, // focus LIST_CURSOR_LITE (selection at half alpha)
    scrollbar_brush: ?Brush = null, // scrollbar thumb
    scrollbar_hover_brush: ?Brush = null, // thumb hovered/dragging
    scrollbar_track_brush: ?Brush = null, // scrollbar track
    dialog_bg_brush: ?Brush = null, // confirm dialog box (theme.dialog_bg)
    dialog_header_brush: ?Brush = null, // confirm dialog header strip
    dialog_shadow_brush: ?Brush = null, // one layer of the soft drop shadow
    ui_default_brush: ?Brush = null, // dialog button text / focus outlines
    ui_warning_brush: ?Brush = null, // "Save" button tone
    ui_error_brush: ?Brush = null, // "Don't Save" button tone
    ui_neutral_brush: ?Brush = null, // "Cancel" button tone

    // Owned back buffer + presentation. The frame surface is renderer-owned
    // so a backend can swap it (GDI+: compatible DC+bitmap; D2D: device
    // bitmap) without paint.zig knowing the details.
    back_dc: gdip.HDC = null,
    back_bmp: gdip.HBITMAP = null,
    back_old: gdip.HGDIOBJ = null,
    back_w: i32 = 0,
    back_h: i32 = 0,
    // Last resizeBackBuffer request. startup() may upgrade the backend to D2D
    // after the app already sized its buffer, and the two backends' buffers are
    // not interchangeable (GDIP: memory DC + DDB; D2D: device-context bitmap),
    // so switching backend re-runs the request through the new implementation.
    back_req_dc: gdip.HDC = null,
    back_req_w: i32 = 0,
    back_req_h: i32 = 0,

    pub fn beginFrame(self: *Renderer) void {
        strips.resetBudget(self);
    }

    pub fn hasBackBuffer(self: *Renderer) bool {
        return if (self.backend == .d2d) self.frame_bmp != null else self.back_dc != null;
    }

    pub fn backSize(self: *Renderer) struct { w: i32, h: i32 } {
        return .{ .w = self.back_w, .h = self.back_h };
    }

    /// (Re)create the back buffer at bw x bh; false when creation failed.
    pub fn resizeBackBuffer(self: *Renderer, hdc: gdip.HDC, bw: i32, bh: i32) bool {
        self.destroyBackBuffer();
        self.back_req_dc = hdc;
        self.back_req_w = bw;
        self.back_req_h = bh;
        if (bw <= 0 or bh <= 0) return false;
        if (self.backend == .d2d) return self.resizeFrameBitmap(bw, bh);
        self.back_dc = gdip.CreateCompatibleDC(hdc);
        if (self.back_dc == null) return false;
        self.back_bmp = gdip.CreateCompatibleBitmap(hdc, bw, bh);
        if (self.back_bmp == null) {
            _ = gdip.DeleteDC(self.back_dc);
            self.back_dc = null;
            return false;
        }
        self.back_old = gdip.SelectObject(self.back_dc, self.back_bmp);
        self.back_w = bw;
        self.back_h = bh;
        return true;
    }

    pub fn destroyBackBuffer(self: *Renderer) void {
        if (self.backend == .d2d) {
            if (self.frame_draw_open) self.endFrameDraw();
            if (self.dctx) |ctx| ctx.lpVtbl[0].SetTarget.?(ctx, null);
            if (self.frame_bmp) |b| comRelease(b);
            self.frame_bmp = null;
            if (self.aux_bmp) |b| comRelease(b);
            self.aux_bmp = null;
            if (self.canvas_tex) |t| comRelease(t);
            self.canvas_tex = null;
            self.back_w = 0;
            self.back_h = 0;
            return; // the swapchain survives; resizeSwapchain reuses it
        }
        if (self.back_dc != null) {
            _ = gdip.SelectObject(self.back_dc, self.back_old);
            _ = gdip.DeleteObject(self.back_bmp);
            _ = gdip.DeleteDC(self.back_dc);
        }
        self.back_dc = null;
        self.back_bmp = null;
        self.back_old = null;
        self.back_w = 0;
        self.back_h = 0;
    }

    /// Bind the draw context to the back buffer for one frame.
    pub fn beginBackFrame(self: *Renderer) !void {
        if (self.backend == .d2d) {
            if (self.frame_bmp == null or self.dctx == null) {
                return error.NoBackBuffer;
            }
            // D2D requires SetTarget to sit *between* draw sessions: changing the
            // target while a BeginDraw is open puts the context in a wrong state
            // and the next EndDraw fails (D2DERR_WRONG_STATE), leaving the bitmap
            // unflushed. So: close any session, switch target, then open one.
            if (self.frame_draw_open) self.endFrameDraw();
            const ctx = self.dctx.?;
            // ...and it must also happen with no clip pushed (see beginStripD2d).
            const dropped = self.dropClips();
            ctx.lpVtbl[0].SetTarget.?(ctx, asBase(gdip.ID2D1Image, self.frame_bmp.?));
            self.restoreClips(dropped);
            _ = asRenderTarget(ctx).lpVtbl[0].BeginDraw.?(asRenderTarget(ctx));
            self.frame_draw_open = true;
            return;
        }
        try self.createForHdc(self.back_dc);
    }

    /// Copy a rectangle within the back buffer (the integer-pixel
    /// displacement of the scroll fast path).
    pub fn shiftFrame(self: *Renderer, dst_x: i32, dst_y: i32, wpx: i32, hpx: i32, src_x: i32, src_y: i32) void {
        if (self.backend == .d2d) {
            // The shift reads pixels the device context just drew, so the
            // session closes (flushing them) before the copy and the
            // caller's session reopens after. CopyFromBitmap documents
            // overlapping source/destination as undefined; the region
            // bounces through aux — and frame_bmp never changes identity,
            // which the swapchain canvas requires.
            const was_open = self.frame_draw_open;
            self.endFrameDraw();
            const frame = self.frame_bmp orelse return;
            const aux = self.aux_bmp orelse return;
            const dst = gdip.D2D1_POINT_2U{ .x = @intCast(@max(dst_x, 0)), .y = @intCast(@max(dst_y, 0)) };
            const src = gdip.D2D1_RECT_U{
                .left = @intCast(@max(src_x, 0)),
                .top = @intCast(@max(src_y, 0)),
                .right = @intCast(@max(src_x + wpx, 0)),
                .bottom = @intCast(@max(src_y + hpx, 0)),
            };
            const same_place = gdip.D2D1_POINT_2U{ .x = src.left, .y = src.top };
            const frame_base = asBase(gdip.ID2D1Bitmap, frame);
            const aux_base = asBase(gdip.ID2D1Bitmap, aux);
            var hr = aux_base.lpVtbl[0].CopyFromBitmap.?(aux_base, &same_place, frame_base, &src);
            if (hr == 0)
                hr = frame_base.lpVtbl[0].CopyFromBitmap.?(frame_base, &dst, aux_base, &src);
            if (hr != 0) {
                // Best-effort: restoring the draw session can fail; fallback to full repaint on next frame.
                if (was_open) _ = self.beginBackFrame() catch {};
                return; // keep the old pixels: a failed shift only costs one full repaint
            }
            // Best-effort: restoring the draw session can fail; fallback to full repaint on next frame.
            if (was_open) _ = self.beginBackFrame() catch {};
            return;
        }
        if (self.back_dc == null) return;
        _ = gdip.BitBlt(self.back_dc, dst_x, dst_y, wpx, hpx, self.back_dc, src_x, src_y, gdip.SRCCOPY);
    }

    /// Show the finished back buffer on the window. Returns false when the
    /// D2D device was lost and recovery produced no working surface — the
    /// caller must invalidate for a full repaint next tick (the surviving
    /// backend, possibly GDI+, will handle it).
    ///
    /// Windowed D2D swapchain presentation always uses VSync sync interval 1;
    /// when occluded (DXGI_STATUS_OCCLUDED) or on non-swapchain CPU / `.gdip`
    /// paths, `last_present_occluded` is set true so the main loop can fall
    /// back to `dwmFlush()` VSync pacing.
    pub fn present(self: *Renderer, dst: gdip.HDC, wpx: i32, hpx: i32, animated: bool) bool {
        if (self.backend == .d2d) {
            if (self.frame_draw_open) self.endFrameDraw();
            // Windowed GPU present: one CopyResource carries the canvas
            // into the back buffer and Present flips. The old CPU path
            // (full-frame GPU->CPU readback + SetDIBitsToDevice, 11MB per
            // frame at 2000x1400) remains only for headless renderers —
            // ID2D1GdiInteropRenderTarget::GetDC corrupts the device
            // context, so it is not an option here either way.
            if (self.swapchain != null) {
                if (!self.d2d_device_lost and self.presentSwapchain(animated)) {
                    self.d2d_recover_failures = 0;
                    return true;
                }
                return self.recoverDeviceLost();
            }
            if (self.d2d_device_lost)
                return self.recoverDeviceLost();
            self.last_present_occluded = true;
            if (wpx <= 0 or hpx <= 0) return true;
            const needed: usize = @as(usize, @intCast(wpx)) * @as(usize, @intCast(hpx));
            if (self.present_pixels.len < needed) {
                const grown = self.present_alloc.alloc(u32, needed) catch return true;
                if (self.present_pixels.len > 0) self.present_alloc.free(self.present_pixels);
                self.present_pixels = grown;
            }
            const pixels = self.present_pixels[0..needed];
            self.mapFramePixels(pixels) catch return true;

            var info = std.mem.zeroes(gdip.BITMAPINFO);
            info.bmiHeader.biSize = @sizeOf(gdip.BITMAPINFOHEADER);
            info.bmiHeader.biWidth = wpx;
            info.bmiHeader.biHeight = -hpx; // top-down
            info.bmiHeader.biPlanes = 1;
            info.bmiHeader.biBitCount = 32;
            info.bmiHeader.biCompression = gdip.BI_RGB;
            _ = gdip.SetDIBitsToDevice(dst, 0, 0, wpg(wpx), wpg(hpx), 0, 0, 0, wpg(hpx), @ptrCast(pixels.ptr), &info, gdip.DIB_RGB_COLORS);
            return true;
        }
        self.last_present_occluded = true;
        if (self.back_dc == null) return true;
        _ = gdip.BitBlt(dst, 0, 0, wpx, hpx, self.back_dc, 0, 0, gdip.SRCCOPY);
        return true;
    }

    /// Read the back buffer as ARGB pixels (test verification); caller owns
    /// the slice.
    pub fn readbackPixels(self: *Renderer, alloc: std.mem.Allocator) ![]u32 {
        if (self.backend == .d2d) return self.readbackPixelsD2d(alloc);
        if (self.back_dc == null or self.back_bmp == null) return error.NoBackBuffer;
        const wpx = self.back_w;
        const hpx = self.back_h;
        const pixels = try alloc.alloc(u32, @intCast(wpx * hpx));
        errdefer alloc.free(pixels);

        var info = std.mem.zeroes(gdip.BITMAPINFO);
        info.bmiHeader.biSize = @sizeOf(gdip.BITMAPINFOHEADER);
        info.bmiHeader.biWidth = wpx;
        info.bmiHeader.biHeight = -hpx; // top-down
        info.bmiHeader.biPlanes = 1;
        info.bmiHeader.biBitCount = 32;
        info.bmiHeader.biCompression = gdip.BI_RGB;

        _ = gdip.SelectObject(self.back_dc, self.back_old);
        defer _ = gdip.SelectObject(self.back_dc, self.back_bmp);
        const got = gdip.GetDIBits(self.back_dc, self.back_bmp, 0, @intCast(hpx), pixels.ptr, &info, gdip.DIB_RGB_COLORS);
        if (got == 0) return error.ReadbackFailed;
        // DDB readback does not define the alpha byte.
        for (pixels) |*px| px.* &= 0x00FFFFFF;
        return pixels;
    }

    /// Pop every clip at the backend level, remembering the count so
    /// restoreClips can put them back. Call before any SetTarget.
    fn dropClips(self: *Renderer) usize {
        if (self.backend != .d2d) return 0;
        const ctx = self.dctx orelse return 0;
        for (0..self.clip_depth) |_| asRenderTarget(ctx).lpVtbl[0].PopAxisAlignedClip.?(asRenderTarget(ctx));
        const n = self.clip_depth;
        self.clip_depth = 0;
        return n;
    }

    /// Re-apply the clips dropped by dropClips.
    fn restoreClips(self: *Renderer, n: usize) void {
        if (self.backend != .d2d) return;
        const ctx = self.dctx orelse return;
        for (self.clip_stack[0..n]) |c| {
            const r = gdip.D2D1_RECT_F{ .left = c[0], .top = c[1], .right = c[0] + c[2], .bottom = c[1] + c[3] };
            asRenderTarget(ctx).lpVtbl[0].PushAxisAlignedClip.?(asRenderTarget(ctx), &r, gdip.D2D1_ANTIALIAS_MODE_ALIASED);
        }
        self.clip_depth = n;
    }

    pub fn startup(self: *Renderer) !void {
        var input = gdip.GdiplusStartupInput{
            .GdiplusVersion = 1,
            .DebugEventCallback = null,
            .SuppressBackgroundThread = 0,
            .SuppressExternalCodecs = 0,
        };
        var token: usize = 0;
        const status = gdip.GdiplusStartup(&token, &input, null);
        if (status != gdip.Ok) return error.GdiplusFailed;
        self.token = token;
    }

    /// Delete the font, string format, font collection and every brush.
    /// makeResources calls this before recreating them: live theme preview
    /// re-runs makeResources on every arrow key, so not releasing first would
    /// leak a GpFont + GpStringFormat + GpFontCollection + ~18 brushes per
    /// keystroke (and the old code overwrote the pointers silently).
    pub fn releaseResources(self: *Renderer) void {
        for ([_]*?Brush{
            &self.white_brush,           &self.cursor_brush,
            &self.gutter_brush,          &self.back_brush,
            &self.line_no_brush,         &self.selection_brush,
            &self.current_line_brush,    &self.overlay_bg_brush,
            &self.keyword_brush,         &self.comment_brush,
            &self.string_brush,          &self.number_brush,
            &self.search_brush,          &self.indent_guide_brush,
            &self.list_hover_brush,      &self.scrollbar_brush,
            &self.scrollbar_hover_brush, &self.scrollbar_track_brush,
            &self.dialog_bg_brush,       &self.dialog_header_brush,
            &self.dialog_shadow_brush,   &self.ui_default_brush,
            &self.ui_warning_brush,      &self.ui_error_brush,
            &self.ui_neutral_brush,
        }) |p| {
            if (p.*) |b| self.releaseBrush(b);
            p.* = null;
        }
        for (&self.token_brushes) |*b| {
            if (b.*) |x| self.releaseBrush(x);
            b.* = null;
        }
        if (self.backend == .d2d) {
            if (self.scratch_brush) |b| comRelease(b);
            self.scratch_brush = null;
            if (self.text_format) |f| comRelease(f);
            self.text_format = null;
        }
        if (self.font) |ft| _ = gdip.GdipDeleteFont(ft);
        if (self.cjk_font) |ft| _ = gdip.GdipDeleteFont(ft);
        self.cjk_font = null;
        self.font = null;
        if (self.string_format) |sf| _ = gdip.GdipDeleteStringFormat(sf);
        self.string_format = null;
        if (self.font_collection) |c| {
            var coll: ?*gdip.GpFontCollection = c;
            _ = gdip.GdipDeletePrivateFontCollection(&coll);
        }
        self.font_collection = null;
    }

    pub fn shutdown(self: *Renderer) void {
        // the present fast-path scratch buffer is page-owned and outlived
        // every previous exit (re-review §6, carried through two rounds)
        if (self.present_pixels.len > 0) self.present_alloc.free(self.present_pixels);
        self.present_pixels = &.{};
        self.releaseResources();
        self.destroyBackBuffer();
        strips.releaseAll(self);
        if (self.measure_cache.len > 0) self.cache_alloc.free(self.measure_cache);
        self.measure_cache = &.{};
        if (self.strip_cache.len > 0) self.cache_alloc.free(self.strip_cache);
        self.strip_cache = &.{};
        self.releaseComDeviceObjects();
        self.backend = .gdip;
        if (self.measure_graphics) |g| _ = gdip.GdipDeleteGraphics(g);
        if (self.graphics) |g| _ = gdip.GdipDeleteGraphics(g);
        if (self.token != 0) _ = gdip.GdiplusShutdown(self.token);
        self.token = 0;
        self.graphics = null;
        self.measure_graphics = null;
    }

    pub fn createForHdc(self: *Renderer, hdc: gdip.HDC) !void {
        // A D2D-backed renderer draws through its device context and never has a
        // GDI+ Graphics, so binding one to a caller-supplied DC is meaningless —
        // and silently inert: every drawing call no-ops and the caller uploads an
        // empty surface. This is exactly how the command palette went blank (it
        // paints into a 32bpp DIB via createForHdc, then hands that DIB to
        // UpdateLayeredWindow). Renderers that draw into an *external* DC — the
        // palette and notify windows — must therefore stay on GDI+; if one was
        // upgraded to D2D anyway, drop back for good rather than paint nothing.
        if (self.backend == .d2d) {
            trace("createForHdc on a D2D renderer: reverting to GDI+ (external DC drawing)", .{});
            self.revertToGdip();
        }
        if (self.graphics) |g| _ = gdip.GdipDeleteGraphics(g);
        var g: ?*gdip.GpGraphics = null;
        const status = gdip.GdipCreateFromHDC(hdc, &g);
        if (status != gdip.Ok) return error.GdiplusFailed;
        self.graphics = g;
        self.clip_depth = 0;
        self.clip_overflow = 0;
        self.translate_depth = 0;
        self.translate_overflow = 0;
        if (g) |gg| {
            // Grayscale antialiasing (closest to FreeType's default in focus;
            // ClearType fringes colors on dark backgrounds).
            _ = gdip.GdipSetTextRenderingHint(gg, gdip.TextRenderingHintAntiAliasGridFit);
            _ = gdip.GdipSetSmoothingMode(gg, gdip.SmoothingModeAntiAlias);
        }
    }

    /// Drop the current draw Graphics (NOT the measure context). Used by the
    /// palette after painting into its own memory DC: leaving the shared
    /// Graphics bound to a deleted DC was a latent dangling handle .
    pub fn releaseGraphics(self: *Renderer) void {
        if (self.graphics) |g| _ = gdip.GdipDeleteGraphics(g);
        self.graphics = null;
    }

    /// Create the long-lived measurement context bound to a stable window DC
    /// (CS_OWNDC guarantees the DC stays valid for the window's lifetime).
    /// Measurement must NOT use the per-paint memory DC, which is deleted
    /// after each frame.
    pub fn createMeasureContext(self: *Renderer, hdc: gdip.HDC) !void {
        if (self.measure_graphics) |g| _ = gdip.GdipDeleteGraphics(g);
        var g: ?*gdip.GpGraphics = null;
        if (gdip.GdipCreateFromHDC(hdc, &g) != gdip.Ok) return error.GdiplusFailed;
        self.measure_graphics = g;
        if (g) |gg| {
            _ = gdip.GdipSetTextRenderingHint(gg, gdip.TextRenderingHintAntiAliasGridFit);
            _ = gdip.GdipSetSmoothingMode(gg, gdip.SmoothingModeAntiAlias);
        }
    }

    /// Load Fira Code from the embedded TTF; fall back to the named system font.
    pub fn makeResources(self: *Renderer, fallback_family: [*:0]const u16, theme: Theme) !void {
        // Release the previous generation first (see releaseResources).
        self.releaseResources();
        self.theme_bg = theme.background;
        // Device-loss recovery re-runs makeResources with these.
        self.last_theme = theme;
        var fam_len: usize = 0;
        while (fam_len < self.last_family.len - 1 and fallback_family[fam_len] != 0) : (fam_len += 1) {}
        // recoverDeviceLost re-enters with last_family itself; copying it onto
        // itself aliases and panics in ReleaseSafe. The buffer already holds
        // the family in that case, so the copy is only for fresh callers.
        if (@intFromPtr(fallback_family) != @intFromPtr(&self.last_family))
            @memcpy(self.last_family[0..fam_len], fallback_family[0..fam_len]);

        const dpi = if (self.dpi_override > 0.0) self.dpi_override else desktopDpi();
        // Physical pixel font size: UnitPixel makes the font size independent
        // of the DC's DPI attribute (CreateCompatibleDC defaults to 96dpi,
        // the window DC is 192dpi — UnitPoint would render at two different
        // physical sizes between draw and measure contexts).
        const font_size_px = self.font_size_pt * dpi / 72.0;
        self.dpi_scale = dpi / 96.0;
        // Physical pixel height of the text: the IME composition window gets a
        // LOGFONT built from this (its own default is a 96-dpi-sized face, which
        // is unreadably small in a DPI-aware window - user report).
        self.font_px = font_size_px;

        if (self.backend == .d2d) {
            if (text.makeDWriteFormat(self, font_size_px)) |_| {
                if (self.measure_cache.len > 0) @memset(self.measure_cache, .{});
                self.invalidateStrips();
                self.createBrushes(theme);
                return;
            } else |_| {
                // No usable DWrite text pipeline: drop to GDI+ for good -
                // through the FULL revert, while the backend flag still says
                // d2d so every cached strip releases through its real type.
                // The bare flag flip left COM bitmaps in the strip cache that
                // later evictions passed to GdipDisposeImage (type confusion,
                // adversarial review r2, P1-8).
                self.revertToGdip();
            }
        }

        // GenericTypographic: no internal leading, tight metrics like focus.
        var typo_fmt: ?*gdip.GpStringFormat = null;
        if (gdip.GdipStringFormatGetGenericTypographic(&typo_fmt) != gdip.Ok)
            return error.GdiplusFailed;
        defer if (typo_fmt) |tf| {
            _ = gdip.GdipDeleteStringFormat(tf);
        };
        // Clone it so we can add MeasureTrailingSpaces + NoWrap WITHOUT mutating
        // the process-wide shared format. GDI+ ignores trailing whitespace when
        // measuring by default (which misplaced the caret after spaces/tabs), and
        // without NoWrap wide lines past the layout box wrap onto extra rows (P2-29).
        var fmt: ?*gdip.GpStringFormat = null;
        if (gdip.GdipCloneStringFormat(typo_fmt, &fmt) != gdip.Ok)
            return error.GdiplusFailed;
        errdefer if (fmt) |f| {
            _ = gdip.GdipDeleteStringFormat(f);
        };
        _ = gdip.GdipSetStringFormatFlags(
            fmt,
            gdip.StringFormatFlagsMeasureTrailingSpaces | gdip.StringFormatFlagsNoWrap,
        );

        // Private collection with the embedded Fira Code TTF.
        var collection: ?*gdip.GpFontCollection = null;
        if (gdip.GdipNewPrivateFontCollection(&collection) != gdip.Ok)
            return error.GdiplusFailed;
        errdefer if (collection) |c| {
            var coll: ?*gdip.GpFontCollection = c;
            _ = gdip.GdipDeletePrivateFontCollection(&coll);
        };
        if (gdip.GdipPrivateAddMemoryFont(collection, @ptrCast(&text.cascadia_mono_ttf), @intCast(text.cascadia_mono_ttf.len)) != gdip.Ok)
            return error.GdiplusFailed;

        // Family: the embedded asset's family from the private collection;
        // fallback to the system font of the same name (font switch 6306f0d
        // left a stale "Fira Code" here - the lookup failed silently and the
        // system fallback family carried the GDI+ path).
        var family: ?*gdip.GpFontFamily = null;
        var emb_name_buf: [64:0]u16 = @splat(0);
        _ = try wchar.toUtf16Z(emb_name_buf[0..], "Cascadia Mono");
        if (gdip.GdipCreateFontFamilyFromName(@ptrCast(&emb_name_buf), collection, &family) != gdip.Ok) {
            if (gdip.GdipCreateFontFamilyFromName(fallback_family, null, &family) != gdip.Ok)
                return error.GdiplusFailed;
        }
        defer if (family) |fam| {
            _ = gdip.GdipDeleteFontFamily(fam);
        };

        if (gdip.GdipCreateFont(family, font_size_px, gdip.FontStyleRegular, gdip.UnitPixel, &self.font) != gdip.Ok)
            return error.GdiplusFailed;
        // The GDI+ font's own line spacing: the cell-centering offset in
        // drawChunk mirrors the D2D path (which centers the DWrite line box).
        _ = gdip.GdipGetFontHeightGivenDPI(self.font, dpi, &self.gdip_line_h);
        if (self.gdip_line_h <= 0) self.gdip_line_h = font_size_px;

        // Explicit CJK fallback font (same candidate order as the DWrite
        // chain in render/text.zig, resolved in the SYSTEM collection).
        {
            const cjk_candidates = [_][*:0]const u16{
                std.unicode.utf8ToUtf16LeStringLiteral("Microsoft YaHei"),
                std.unicode.utf8ToUtf16LeStringLiteral("Microsoft YaHei UI"),
                std.unicode.utf8ToUtf16LeStringLiteral("Noto Sans CJK SC"),
                std.unicode.utf8ToUtf16LeStringLiteral("SimSun"),
                std.unicode.utf8ToUtf16LeStringLiteral("Yu Gothic UI"),
                std.unicode.utf8ToUtf16LeStringLiteral("Malgun Gothic"),
            };
            for (cjk_candidates) |cname| {
                var cfam: ?*gdip.GpFontFamily = null;
                if (gdip.GdipCreateFontFamilyFromName(cname, null, &cfam) == gdip.Ok) {
                    _ = gdip.GdipCreateFont(cfam.?, font_size_px, gdip.FontStyleRegular, gdip.UnitPixel, &self.cjk_font);
                    _ = gdip.GdipDeleteFontFamily(cfam.?);
                    break;
                }
            }
        }

        // Tab stops every 4 em so tabs align to columns (tab_size = 4).
        var tab_stops: [16]f32 = undefined;
        for (tab_stops[0..], 0..) |*t, i| {
            t.* = @as(f32, @floatFromInt(i + 1)) * 4.0 * font_size_px;
        }
        _ = gdip.GdipSetStringFormatTabStops(fmt, 0, 16, &tab_stops);

        // Line height from real font metrics: (ascent+descent)/em * px * scale
        var em: u16 = 0;
        var ascent: u16 = 0;
        var descent: u16 = 0;
        _ = gdip.GdipGetEmHeight(family, gdip.FontStyleRegular, &em);
        _ = gdip.GdipGetCellAscent(family, gdip.FontStyleRegular, &ascent);
        _ = gdip.GdipGetCellDescent(family, gdip.FontStyleRegular, &descent);

        self.line_height = @max(1.0, @round(text.calcLineHeight(ascent, descent, em, font_size_px)));

        if (self.string_format) |old_sf| _ = gdip.GdipDeleteStringFormat(old_sf);
        self.string_format = fmt;
        self.font_collection = collection;
        // New font/format: all cached widths and rendered strips are stale.
        if (self.measure_cache.len > 0) @memset(self.measure_cache, .{});
        self.invalidateStrips();

        self.createBrushes(theme);
    }

    /// Create every themed brush slot for the active backend.
    fn createBrushes(self: *Renderer, theme: Theme) void {
        self.makeBrush(theme.text, &self.white_brush);
        self.makeBrush(theme.cursor, &self.cursor_brush);
        self.makeBrush(theme.gutter_bg, &self.gutter_brush);
        self.makeBrush(theme.background, &self.back_brush);
        self.makeBrush(theme.line_no, &self.line_no_brush);
        self.makeBrush(theme.selection, &self.selection_brush);
        self.makeBrush(theme.current_line, &self.current_line_brush);
        self.makeBrush(theme.overlay_bg, &self.overlay_bg_brush);
        self.makeBrush(theme.keyword, &self.keyword_brush);
        self.makeBrush(theme.comment, &self.comment_brush);
        self.makeBrush(theme.string, &self.string_brush);
        self.makeBrush(theme.number, &self.number_brush);
        self.makeBrush(theme.search, &self.search_brush);
        self.makeBrush(theme.indent_guide, &self.indent_guide_brush);
        {
            // hover rows: the selection color at half alpha (focus LIST_CURSOR_LITE)
            const sel = theme.selection;
            const a = (sel >> 24) / 2;
            self.makeBrush((a << 24) | (sel & 0x00FFFFFF), &self.list_hover_brush);
        }
        self.makeBrush(theme.scrollbar, &self.scrollbar_brush);
        self.makeBrush(theme.scrollbar_hover, &self.scrollbar_hover_brush);
        self.makeBrush(theme.scrollbar_track, &self.scrollbar_track_brush);
        self.makeBrush(theme.dialog_bg, &self.dialog_bg_brush);
        self.makeBrush(theme.dialog_header, &self.dialog_header_brush);
        self.makeBrush(theme.dialog_shadow, &self.dialog_shadow_brush);
        self.makeBrush(theme.ui_default, &self.ui_default_brush);
        self.makeBrush(theme.ui_warning, &self.ui_warning_brush);
        self.makeBrush(theme.ui_error, &self.ui_error_brush);
        self.makeBrush(theme.ui_neutral, &self.ui_neutral_brush);

        // One brush per token kind (focus Token_Type -> code_* theme colors).
        for (&self.token_brushes, 0..) |*b, i| {
            self.makeBrush(tokenColor(theme, @fromBackingInt(@intCast(i))), b);
        }
    }

    fn makeBrush(self: *Renderer, argb: u32, slot: *?Brush) void {
        if (self.backend == .d2d) {
            const ctx = self.dctx orelse return;
            var b: ?*gdip.ID2D1SolidColorBrush = null;
            if (asRenderTarget(ctx).lpVtbl[0].CreateSolidColorBrush.?(asRenderTarget(ctx), &argbToColorF(argb), null, &b) != 0) return;
            slot.* = @ptrCast(b);
        } else {
            _ = gdip.GdipCreateSolidFill(argb, @ptrCast(slot));
        }
    }

    fn releaseBrush(self: *Renderer, b: Brush) void {
        if (self.backend == .d2d) {
            comRelease(b);
        } else {
            _ = gdip.GdipDeleteBrush(@ptrCast(b));
        }
    }

    /// Theme color for a token kind (mirrors focus's Token_Type -> code_* keys).
    fn tokenColor(theme: Theme, kind: highlight.TokenKind) u32 {
        return switch (kind) {
            .normal => theme.text,
            .identifier => theme.identifier,
            .keyword => theme.keyword,
            .type => theme.type,
            .value => theme.value,
            .modifier => theme.modifier,
            .attribute => theme.attribute,
            .function => theme.function,
            .punctuation => theme.punctuation,
            .operation => theme.operation,
            .string => theme.string,
            .char_literal => theme.char_literal,
            .number => theme.number,
            .comment => theme.comment,
            .multiline_comment => theme.multiline_comment,
        };
    }

    /// Brush for a token kind (used by the highlighter).
    pub fn tokenBrush(self: *Renderer, kind: highlight.TokenKind) ?Brush {
        return self.token_brushes[@backingInt(kind)];
    }

    /// Antialiasing mode for *geometric* primitives. GDI+ needs its per-draw
    /// Graphics flipped around hard-edged background fills; D2D antialiases
    /// primitives independently and its device context has no such state, so
    /// the D2D path ignores this. Routing it through the Renderer keeps paint
    /// code backend-agnostic — and, more importantly, keeps it from passing a
    /// null GDI+ Graphics (D2D frames never create one) into the flat API.
    pub fn setShapeSmoothing(self: *Renderer, on: bool) void {
        if (self.backend == .d2d) return;
        const g = self.graphics orelse return;
        _ = gdip.GdipSetSmoothingMode(g, if (on) gdip.SmoothingModeAntiAlias else gdip.SmoothingModeNone);
    }

    /// Flush pending drawing so a CPU readback sees it. D2D defers to its own
    /// EndDraw/Flush in readbackPixelsD2d.
    /// Font family the IME composition window should draw with: the
    /// system-installed fallback family ("Cascadia Mono"), NOT the embedded
    /// Code - the IME renders that window in another process, where our
    /// process-local font is not visible, and an unknown face would silently
    /// fall back to the tiny default this is meant to fix.
    pub fn imeFamily(self: *const Renderer) []const u16 {
        var n: usize = 0;
        while (n < self.last_family.len and self.last_family[n] != 0) n += 1;
        return self.last_family[0..n];
    }

    /// Physical pixel height for the IME composition font (see font_px).
    pub fn imeFontHeight(self: *const Renderer) i32 {
        if (self.font_px <= 0) return 0;
        return num.roundInt(i32, self.font_px);
    }

    pub fn flushGraphics(self: *Renderer) void {
        if (self.backend == .d2d) return;
        _ = gdip.GdipFlush(self.graphics, gdip.FlushIntentionSync);
    }

    pub fn clear(self: *Renderer, color_argb: u32) void {
        if (self.backend == .d2d) {
            const ctx = self.drawCtx() orelse return;
            var c = argbToColorF(color_argb);
            asRenderTarget(ctx).lpVtbl[0].Clear.?(asRenderTarget(ctx), &c);
            return;
        }
        _ = gdip.GdipGraphicsClear(self.graphics, color_argb);
    }

    pub fn fillRect(self: *Renderer, x: f32, y: f32, w: f32, h: f32, brush: ?Brush) void {
        if (self.backend == .d2d) {
            const ctx = self.drawCtx() orelse return;
            const r = gdip.D2D1_RECT_F{
                .left = @floor(x),
                .top = @floor(y),
                .right = @floor(x + w),
                .bottom = @floor(y + h),
            };

            asRenderTarget(ctx).lpVtbl[0].FillRectangle.?(asRenderTarget(ctx), &r, asBrush(brush));
            return;
        }
        var prev_sm: gdip.SmoothingMode = gdip.SmoothingModeDefault;
        _ = gdip.GdipGetSmoothingMode(self.graphics, &prev_sm);
        if (prev_sm != gdip.SmoothingModeNone) _ = gdip.GdipSetSmoothingMode(self.graphics, gdip.SmoothingModeNone);
        _ = gdip.GdipFillRectangleI(
            self.graphics,
            @ptrCast(brush),
            // floor (not trunc): strips scrolled part-way above the pane sit
            // at negative y, where truncation rounds toward zero and breaks
            // pixel-exactness of integer scroll shifts (floor commutes with
            // them; trunc does not).
            num.floorInt(c_int, x),
            num.floorInt(c_int, y),
            num.clampInt(c_int, w),
            num.clampInt(c_int, h),
        );
        if (prev_sm != gdip.SmoothingModeNone) _ = gdip.GdipSetSmoothingMode(self.graphics, prev_sm);
    }

    /// Filled rounded rectangle (focus draw_rounded_rect) — used for the
    /// scrollbar track/thumb.
    pub fn fillRoundRect(self: *Renderer, x: f32, y: f32, w: f32, h: f32, radius: f32, brush: ?Brush) void {
        if (self.backend == .d2d) {
            const ctx = self.drawCtx() orelse return;
            if (w <= 0 or h <= 0) return;
            const r = @min(radius, @min(w, h) / 2.0);
            const rr = gdip.D2D1_ROUNDED_RECT{
                .rect = .{ .left = x, .top = y, .right = x + w, .bottom = y + h },
                .radiusX = r,
                .radiusY = r,
            };
            asRenderTarget(ctx).lpVtbl[0].FillRoundedRectangle.?(asRenderTarget(ctx), &rr, asBrush(brush));
            return;
        }
        const g = self.graphics orelse return;
        if (w <= 0 or h <= 0) return;
        const r = @min(radius, @min(w, h) / 2.0);
        if (r <= 0.0) {
            self.fillRect(x, y, w, h, brush);
            return;
        }

        var path: ?*gdip.GpPath = null;
        if (gdip.GdipCreatePath(gdip.FillModeWinding, &path) != gdip.Ok) return;
        defer _ = gdip.GdipDeletePath(path);
        const p = path.?;

        _ = gdip.GdipAddPathArc(p, x, y, 2.0 * r, 2.0 * r, 180.0, 90.0); // top-left
        _ = gdip.GdipAddPathArc(p, x + w - 2.0 * r, y, 2.0 * r, 2.0 * r, 270.0, 90.0); // top-right
        _ = gdip.GdipAddPathArc(p, x + w - 2.0 * r, y + h - 2.0 * r, 2.0 * r, 2.0 * r, 0.0, 90.0); // bottom-right
        _ = gdip.GdipAddPathArc(p, x, y + h - 2.0 * r, 2.0 * r, 2.0 * r, 90.0, 90.0); // bottom-left
        _ = gdip.GdipClosePathFigure(p);

        _ = gdip.GdipFillPath(g, @ptrCast(brush), p);
    }

    /// Rounded rect drawn with a per-call ARGB color — used for the scrollbar,
    /// whose alpha animates with hover proximity / fade-out (focus opacity).
    pub fn fillRoundRectArgb(self: *Renderer, x: f32, y: f32, w: f32, h: f32, radius: f32, argb: u32) void {
        if (self.backend == .d2d) {
            const ctx = self.drawCtx() orelse return;
            const c = argbToColorF(argb);
            if (self.strip_bmp_d2d == null) {
                if (self.scratch_brush == null) {
                    var b: ?*gdip.ID2D1SolidColorBrush = null;
                    if (asRenderTarget(ctx).lpVtbl[0].CreateSolidColorBrush.?(asRenderTarget(ctx), &c, null, &b) != 0) return;
                    self.scratch_brush = b;
                } else {
                    self.scratch_brush.?.lpVtbl[0].SetColor.?(self.scratch_brush.?, &c);
                }
                self.fillRoundRect(x, y, w, h, radius, @ptrCast(self.scratch_brush.?));
                return;
            }
            var b: ?*gdip.ID2D1SolidColorBrush = null;
            if (asRenderTarget(ctx).lpVtbl[0].CreateSolidColorBrush.?(asRenderTarget(ctx), &c, null, &b) != 0) return;
            defer comRelease(b);
            self.fillRoundRect(x, y, w, h, radius, @ptrCast(b));
            return;
        }
        var brush: ?Brush = null;
        if (gdip.GdipCreateSolidFill(argb, &brush) != gdip.Ok) return;
        defer {
            if (brush) |bb| _ = gdip.GdipDeleteBrush(@ptrCast(bb));
        }
        self.fillRoundRect(x, y, w, h, radius, brush);
    }

    /// Restrict drawing to a rectangle (focus push_scissor); call popClip to
    /// restore. Used so partially scrolled rows don't bleed between panes.
    pub fn pushClip(self: *Renderer, x: f32, y: f32, w: f32, h: f32) void {
        if (self.clip_depth >= self.clip_stack.len) {
            self.clip_overflow += 1;
            return;
        }
        self.clip_stack[self.clip_depth] = .{ x, y, w, h };
        self.clip_depth += 1;
        if (self.backend == .d2d) {
            const ctx = self.dctx orelse return;
            const r = gdip.D2D1_RECT_F{ .left = x, .top = y, .right = x + w, .bottom = y + h };
            // ALIASED, not PER_PRIMITIVE: a "per primitive" clip is itself
            // antialiased, so anything whose edge lands on a fractional y gets a
            // blended border instead of a hard cut. GDI+ clips hard-edged
            // (GdipSetClipRect) and the incremental scroll path relies on the two
            // agreeing — its band boundary lands mid-row by construction, and
            // the part-scrolled strip at that boundary then rendered with a
            // soft edge instead of being cut.
            asRenderTarget(ctx).lpVtbl[0].PushAxisAlignedClip.?(asRenderTarget(ctx), &r, gdip.D2D1_ANTIALIAS_MODE_ALIASED);
            return;
        }
        const g = self.graphics orelse return;
        // PixelOffsetModeNone centers pixels on integers. Put the clip at
        // pixel boundaries so antialiased shapes cannot touch the first
        // pixel of the next pane/status bar at x+w or y+h.
        // Intersect nested clips (matching D2D PushAxisAlignedClip) so inner
        // text/caret clips never clobber an outer band_clip or pane clip.
        const mode: gdip.CombineMode = if (self.clip_depth <= 1) gdip.CombineModeReplace else gdip.CombineModeIntersect;
        _ = gdip.GdipSetClipRect(g, x - 0.5, y - 0.5, w, h, mode);
    }

    pub fn popClip(self: *Renderer) void {
        if (self.clip_overflow > 0) {
            self.clip_overflow -= 1;
            return;
        }
        if (self.clip_depth == 0) return;
        self.clip_depth -= 1;
        if (self.backend == .d2d) {
            const ctx = self.dctx orelse return;
            asRenderTarget(ctx).lpVtbl[0].PopAxisAlignedClip.?(asRenderTarget(ctx));
            return;
        }
        const g = self.graphics orelse return;
        _ = gdip.GdipResetClip(g);
        for (self.clip_stack[0..self.clip_depth], 0..) |c, idx| {
            const mode: gdip.CombineMode = if (idx == 0) gdip.CombineModeReplace else gdip.CombineModeIntersect;
            _ = gdip.GdipSetClipRect(g, c[0] - 0.5, c[1] - 0.5, c[2], c[3], mode);
        }
    }

    /// Offset all subsequent drawing by (dx, dy) — used by the palette to
    /// render its content at an inset inside the larger shadow surface.
    pub fn pushTranslate(self: *Renderer, dx: f32, dy: f32) void {
        if (self.translate_depth >= self.translate_stack.len) {
            self.translate_overflow += 1;
            return;
        }
        self.translate_stack[self.translate_depth] = .{ dx, dy };
        self.translate_depth += 1;
        if (self.backend == .d2d) {
            const ctx = self.dctx orelse return;
            var m = std.mem.zeroes(gdip.D2D1_MATRIX_3X2_F);
            asRenderTarget(ctx).lpVtbl[0].GetTransform.?(asRenderTarget(ctx), @ptrCast(&m));
            m.unnamed_0.m[2][0] += dx;
            m.unnamed_0.m[2][1] += dy;
            asRenderTarget(ctx).lpVtbl[0].SetTransform.?(asRenderTarget(ctx), @ptrCast(&m));
            return;
        }
        const g = self.graphics orelse return;
        _ = gdip.GdipTranslateWorldTransform(g, dx, dy, gdip.MatrixOrderPrepend);
    }

    pub fn popTranslate(self: *Renderer) void {
        if (self.translate_overflow > 0) {
            self.translate_overflow -= 1;
            return;
        }
        if (self.translate_depth == 0) return;
        self.translate_depth -= 1;
        var sum_x: f32 = 0.0;
        var sum_y: f32 = 0.0;
        for (self.translate_stack[0..self.translate_depth]) |t| {
            sum_x += t[0];
            sum_y += t[1];
        }
        if (self.backend == .d2d) {
            const ctx = self.dctx orelse return;
            const mat = gdip.D2D1_MATRIX_3X2_F{
                .unnamed_0 = .{ .m = .{ .{ 1, 0 }, .{ 0, 1 }, .{ sum_x, sum_y } } },
            };
            asRenderTarget(ctx).lpVtbl[0].SetTransform.?(asRenderTarget(ctx), @ptrCast(&mat));
            return;
        }
        const g = self.graphics orelse return;
        _ = gdip.GdipResetWorldTransform(g);
        if (sum_x != 0.0 or sum_y != 0.0) {
            _ = gdip.GdipTranslateWorldTransform(g, sum_x, sum_y, gdip.MatrixOrderPrepend);
        }
    }

    /// Draw s at (x, y); returns the width actually drawn (sum of chunk
    /// widths — exactly where the last glyph ended), so callers that place
    /// successive runs can accumulate instead of re-measuring prefixes.
    /// Chunked at codepoint granularity: the old fixed [4096]u16 buffer
    /// silently truncated ~2047+ char strings, cutting text and misplacing
    /// the caret. Kerning across a chunk boundary is lost — irrelevant at
    /// these lengths.
    pub fn drawText(self: *Renderer, s: []const u8, x: f32, y: f32, brush: ?Brush) f32 {
        var buf: [4096]u16 = undefined;
        var xi = x;
        var i: usize = 0;
        var n: usize = 0;
        while (wchar.nextCodepointLossy(s, &i)) |cp| {
            if (n + 2 >= buf.len) {
                xi += self.drawChunkSplit(buf[0..n], xi, y, brush);
                n = 0;
            }
            if (cp < 0x10000) {
                buf[n] = @intCast(cp);
                n += 1;
            } else {
                const v = cp - 0x10000;
                buf[n] = @intCast(0xD800 + (v >> 10));
                buf[n + 1] = @intCast(0xDC00 + (v & 0x3FF));
                n += 2;
            }
        }
        if (n > 0) xi += self.drawChunkSplit(buf[0..n], xi, y, brush);
        return xi - x;
    }

    /// One buffer flush: D2D draws it whole (the format carries the DWrite
    /// fallback chain); GDI+ has NO fallback, so the run is split into
    /// Latin/CJK segments drawn with their own fonts.
    fn drawChunkSplit(self: *Renderer, chunk: []const u16, x: f32, y: f32, brush: ?Brush) f32 {
        if (self.backend == .d2d or self.cjk_font == null) return self.drawChunk(chunk, x, y, brush);
        var xi = x;
        var i: usize = 0;
        while (i < chunk.len) {
            const cjk = text.unitNeedsCjk(chunk[i]);
            var j = i + 1;
            while (j < chunk.len and text.unitNeedsCjk(chunk[j]) == cjk) : (j += 1) {}
            xi += self.drawChunkF(chunk[i..j], xi, y, brush, if (cjk) self.cjk_font else self.font);
            i = j;
        }
        return xi - x;
    }

    /// Draw one UTF-16 chunk with the primary font; returns its width.
    fn drawChunk(self: *Renderer, chunk: []const u16, x: f32, y: f32, brush: ?Brush) f32 {
        return self.drawChunkF(chunk, x, y, brush, null);
    }

    /// Draw one UTF-16 chunk; `font` overrides the GDI+ font (CJK runs).
    fn drawChunkF(self: *Renderer, chunk: []const u16, x: f32, y: f32, brush: ?Brush, font: ?*gdip.GpFont) f32 {
        if (self.backend == .d2d) {
            const ctx = self.drawCtx() orelse return 0;
            const fmt = self.text_format orelse return 0;
            // Center the DWrite line box inside the editor's (taller) line
            // grid so the baseline sits where the GDI+ path put it.
            const top = y + (self.line_height - self.dw_line_h) * 0.5;
            const rect = gdip.D2D1_RECT_F{
                .left = x,
                .top = top,
                .right = x + 1e6,
                .bottom = top + self.dw_line_h + 8.0,
            };
            // DrawTextW is an ID2D1RenderTarget (base) method, not a device-context one.
            const rt = asRenderTarget(ctx);
            rt.lpVtbl[0].DrawTextW.?(
                rt,
                chunk.ptr,
                @intCast(chunk.len),
                fmt,
                &rect,
                asBrush(brush),
                gdip.D2D1_DRAW_TEXT_OPTIONS_NONE,
                gdip.DWRITE_MEASURING_MODE_NATURAL,
            );
            return self.measureUtf16(chunk, chunk.len);
        }
        // Center the GDI+ line box inside the cell exactly like the D2D path
        // centers the DWrite line box — without it, centered text (dialog
        // buttons/header) sat low and the GDI+ pixel-parity tests failed.
        const top = y + @floor((self.line_height - self.gdip_line_h) * 0.5);
        var rect = gdip.RectF{ .X = x, .Y = top, .Width = 10000.0, .Height = 10000.0 };
        _ = gdip.GdipDrawString(
            self.graphics,
            chunk.ptr,
            @intCast(chunk.len),
            font orelse self.font,
            &rect,
            self.string_format,
            @ptrCast(brush),
        );
        return self.measureUtf16(chunk, chunk.len);
    }

    /// Measure the width of the first n UTF-16 code units (cached).
    /// Implementation: src/render/text.zig (the cache lives in this struct).
    pub fn measureUtf16(self: *Renderer, buf: []const u16, n: usize) f32 {
        return text.measureUtf16(self, buf, n);
    }

    pub fn measureText(self: *Renderer, s: []const u8) f32 {
        // Chunked : sum of chunk widths; the old fixed buffer silently
        // truncated long strings, misplacing columns and selections.
        if (s.len <= 4096 / 3) {
            var buf: [4096]u16 = undefined;
            const len = toUtf16(s, &buf);
            return self.measureUtf16(&buf, len);
        }
        var buf: [4096]u16 = undefined;
        var total: f32 = 0;
        var i: usize = 0;
        var n: usize = 0;
        while (wchar.nextCodepointLossy(s, &i)) |cp| {
            if (n + 2 >= buf.len) {
                total += self.measureUtf16(buf[0..n], n);
                n = 0;
            }
            if (cp < 0x10000) {
                buf[n] = @intCast(cp);
                n += 1;
            } else {
                const v = cp - 0x10000;
                buf[n] = @intCast(0xD800 + (v >> 10));
                buf[n + 1] = @intCast(0xDC00 + (v & 0x3FF));
                n += 2;
            }
        }
        if (n > 0) total += self.measureUtf16(buf[0..n], n);
        return total;
    }

    /// The context draw calls go to right now: the frame context, or the
    /// strip context while a strip renders (the GDI+ path swaps
    /// self.graphics for the strip Graphics the same way). Public because the
    /// strip cache (src/render/strips.zig) blits through the same choice.
    pub fn drawCtx(self: *Renderer) ?*gdip.ID2D1DeviceContext {
        if (self.strip_bmp_d2d != null) return self.strip_ctx;
        return self.dctx;
    }

    // ---- rendered-line strip cache (implementation: src/render/strips.zig) ----
    // Thin typed wrappers: the renderer's public surface (paint.zig) and the
    // semantics of the incremental-scroll fast path are unchanged.

    /// Edits bump the strip generation: every cached line strip goes stale.
    pub fn invalidateStrips(self: *Renderer) void {
        strips.invalidateStrips(self);
    }

    /// A strip rendered for exactly this key and size, or null.
    pub fn findStrip(self: *Renderer, key: u64, w: i32, h: i32) ?Strip {
        return strips.findStrip(self, key, w, h);
    }

    /// A strip rendered for this key and row height, or null.
    pub fn findStripByKey(self: *Renderer, key: u64, h: i32) ?Strip {
        return strips.findStripByKey(self, key, h);
    }

    /// Redirect drawText into a fresh w x h transparent strip bitmap; finish
    /// with storeStrip. False when the per-frame budget is spent or the
    /// allocation failed - callers then draw directly.
    pub fn beginStrip(self: *Renderer, w: i32, h: i32) bool {
        return strips.beginStrip(self, w, h);
    }

    /// Finish the strip started by beginStrip and cache it under the key.
    pub fn storeStrip(self: *Renderer, key: u64, w: i32, h: i32) void {
        strips.storeStrip(self, key, w, h);
    }

    /// Abandon a strip in progress.
    pub fn abortStrip(self: *Renderer) void {
        strips.abortStrip(self);
    }

    /// Blit a cached strip at (x, y), unscaled.
    pub fn drawStrip(self: *Renderer, strip: Strip, x: f32, y: f32, w: i32, h: i32) void {
        strips.drawStrip(self, strip, x, y, w, h);
    }
};

test "Renderer pushClip/popClip and pushTranslate/popTranslate stay balanced past stack capacity" {
    const t = std.testing;
    var r: Renderer = .{};
    try t.expectEqual(@as(f32, 0.0), r.dpi_override);

    // Push past clip_stack.len (8) and unwind; depth/overflow must balance cleanly.
    for (0..10) |i| {
        const fi: f32 = @floatFromInt(i);
        r.pushClip(fi, fi, 100.0, 50.0);
    }
    try t.expectEqual(r.clip_stack.len, r.clip_depth);
    try t.expectEqual(@as(usize, 2), r.clip_overflow);

    r.popClip();
    try t.expectEqual(r.clip_stack.len, r.clip_depth);
    try t.expectEqual(@as(usize, 1), r.clip_overflow);
    r.popClip();
    try t.expectEqual(r.clip_stack.len, r.clip_depth);
    try t.expectEqual(@as(usize, 0), r.clip_overflow);

    for (0..8) |_| r.popClip();
    try t.expectEqual(@as(usize, 0), r.clip_depth);
    try t.expectEqual(@as(usize, 0), r.clip_overflow);
    // Extra pop on empty stack is a safe no-op.
    r.popClip();
    try t.expectEqual(@as(usize, 0), r.clip_depth);

    // Translate stack balances past capacity as well.
    for (0..6) |_| r.pushTranslate(4.0, 8.0);
    try t.expectEqual(r.translate_stack.len, r.translate_depth);
    try t.expectEqual(@as(usize, 2), r.translate_overflow);
    for (0..7) |_| r.popTranslate();
    try t.expectEqual(@as(usize, 0), r.translate_depth);
    try t.expectEqual(@as(usize, 0), r.translate_overflow);
}
