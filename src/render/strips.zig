// Rendered-line strip cache, split out of render.zig (P3). Owns the strip
// entry type, the per-frame creation budget, the generation-based
// invalidation, the rasterization of one text line into a transparent bitmap
// and the playback blit.
//
// Why strips exist: GDI+ DrawString re-runs text layout on every call (the
// dominant paint cost, unlike focus's glyph atlas); strips let scrolling
// frames blit pre-rendered transparent lines instead. Edits bump strip_gen;
// bitmaps are freed lazily when their slot is reused.
//
// The Renderer is passed as `anytype`: a file under src/render/ must not
// import render.zig back (that would be an import cycle, and
// tools/check_layers.ps1 hard-C rejects it). render.zig keeps thin typed
// wrappers so every caller in paint.zig is unchanged.
//
// Immutable invariants (see tools/baseline/REMAINING-WORK.md P3):
//   - the D2D path rasterizes on the renderer's SECOND device context
//     (strip_ctx), never on the frame context while a pane clip is pushed;
//   - the GDI+ path swaps self.graphics for the strip Graphics and restores it;
//   - strip bitmaps are bitmaps owned by this cache, released on slot reuse.
const gdip = @import("../c.zig").w;
const text = @import("text.zig");

const comRelease = text.comRelease;
const asBase = text.asBase;
const asRenderTarget = text.asRenderTarget;

pub const Strip = *anyopaque; // opaque pre-rendered line strip handle

// Rendered-line strip cache sizing (see Renderer.strip_cache). Each entry is
// a transparent PARGB bitmap holding one rendered text line; scrolling blits
// cached strips instead of re-running GDI+ DrawString layout (the dominant
// per-frame cost - DrawString does full shaping every call, unlike focus's
// OpenGL glyph atlas). 512 entries ~ many screens of lines.
pub const strip_cache_size: usize = 512; // power of two; ~54 live strips (27 rows x content+number), direct-mapped wants headroom to keep birthday collisions ~3
pub const StripEntry = struct { key: u64 = 0, gen: u64 = 0, w: i32 = 0, h: i32 = 0, bmp: ?*gdip.GpBitmap = null };

/// A strip bitmap costs a full text layout; rendering one costs more than it
/// saves; the cache warms up as scrolling slows.
pub fn stripBudgetLeft(self: anytype) bool {
    return self.strips_created_this_frame < 8;
}

/// Start of frame: reset the per-frame strip creation budget.
pub fn resetBudget(self: anytype) void {
    self.strips_created_this_frame = 0;
}

/// Edits bump the generation: every cached strip becomes stale at once
/// without walking (or freeing) the table.
pub fn invalidateStrips(self: anytype) void {
    self.strip_gen +%= 1;
}

/// Free every cached strip bitmap and empty the table (backend switch,
/// device-loss rebuild, shutdown).
pub fn releaseAll(self: anytype) void {
    for (&self.strip_cache) |*e| {
        if (e.bmp) |b| releaseStrip(self, b);
        e.* = .{};
    }
}

/// Slot for a strip key. Fibonacci hashing (multiply + take HIGH bits):
/// FNV-1a's LOW bits are its weak bits - consecutive line numbers
/// produced keys sharing low bits, and a plain `key & mask` made those
/// strips evict each other every frame (constant re-render thrash).
fn stripSlot(key: u64) usize {
    const shifted = (key *% 0x9E3779B97F4A7C15) >> (64 - 9); // top 9 bits
    return @as(usize, @intCast(shifted)) & (strip_cache_size - 1);
}

/// Find a strip rendered for this key at exactly this size.
pub fn findStrip(self: anytype, key: u64, w: i32, h: i32) ?Strip {
    const e = &self.strip_cache[stripSlot(key)];
    if (e.key == key and e.gen == self.strip_gen and e.w == w and e.h == h and e.bmp != null)
        return @ptrCast(e.bmp);
    return null;
}

/// The context draw calls go to right now: the frame context, or the
/// strip context while a strip renders (the GDI+ path swaps
/// self.graphics for the strip Graphics the same way).
fn drawCtx(self: anytype) ?*gdip.ID2D1DeviceContext {
    if (self.strip_bmp_d2d != null) return self.strip_ctx;
    return self.dctx;
}

/// Begin rendering a strip: drawText calls are redirected into a fresh
/// transparent PARGB bitmap of size w x h (draw at x=0, y=0); finish with
/// storeStrip. Fails when the per-frame strip budget is exhausted or
/// allocation fails - callers then draw directly.
pub fn beginStrip(self: anytype, w: i32, h: i32) bool {
    if (w <= 0 or h <= 0) return false;
    if (!stripBudgetLeft(self)) return false;
    if (self.backend == .d2d) return beginStripD2d(self, w, h);
    var bmp: ?*gdip.GpBitmap = null;
    if (gdip.GdipCreateBitmapFromScan0(w, h, 0, gdip.PixelFormat32bppPARGB, null, &bmp) != gdip.Ok)
        return false;
    var g: ?*gdip.GpGraphics = null;
    if (gdip.GdipGetImageGraphicsContext(@ptrCast(bmp), &g) != gdip.Ok) {
        const img: ?*gdip.GpImage = @ptrCast(bmp);
        _ = gdip.GdipDisposeImage(img);
        return false;
    }
    _ = gdip.GdipSetTextRenderingHint(g, gdip.TextRenderingHintAntiAliasGridFit);
    self.strips_created_this_frame += 1;
    self.saved_graphics = self.graphics;
    self.graphics = g;
    self.strip_bmp = bmp;
    self.strip_g = g;
    return true;
}

fn beginStripD2d(self: anytype, w: i32, h: i32) bool {
    const sctx = self.strip_ctx orelse return false;
    const props = gdip.D2D1_BITMAP_PROPERTIES1{
        .pixelFormat = .{
            .format = gdip.DXGI_FORMAT_B8G8R8A8_UNORM,
            .alphaMode = gdip.D2D1_ALPHA_MODE_PREMULTIPLIED,
        },
        .dpiX = 96.0,
        .dpiY = 96.0,
        .bitmapOptions = gdip.D2D1_BITMAP_OPTIONS_TARGET,
        .colorContext = null,
    };
    var bmp: ?*gdip.ID2D1Bitmap1 = null;
    const hr = sctx.lpVtbl[0].CreateBitmap.?(sctx, .{ .width = @intCast(w), .height = @intCast(h) }, null, 0, &props, &bmp);
    if (hr != 0)
        return false;
    // The strip renders on its own device context with its own target;
    // the frame context's pane clips are never touched and the strip
    // itself rasterizes clipless at (0,0), like the GDI+ strip Graphics.
    sctx.lpVtbl[0].SetTarget.?(sctx, asBase(gdip.ID2D1Image, bmp));
    _ = asRenderTarget(sctx).lpVtbl[0].BeginDraw.?(asRenderTarget(sctx));
    // CreateBitmap leaves the contents undefined; strips are transparent
    // overlays, so clear explicitly before any text lands in them.
    const nothing = gdip.D2D1_COLOR_F{ .r = 0, .g = 0, .b = 0, .a = 0 };
    asRenderTarget(sctx).lpVtbl[0].Clear.?(asRenderTarget(sctx), &nothing);
    self.strips_created_this_frame += 1;
    self.strip_bmp_d2d = bmp;
    return true;
}

pub fn releaseStrip(self: anytype, strip: Strip) void {
    if (self.backend == .d2d) {
        comRelease(strip);
    } else {
        const img: ?*gdip.GpImage = @ptrCast(strip);
        _ = gdip.GdipDisposeImage(img);
    }
}

/// Finish the strip started by beginStrip and cache it under `key`.
pub fn storeStrip(self: anytype, key: u64, w: i32, h: i32) void {
    if (self.backend == .d2d) {
        const bmp = self.strip_bmp_d2d orelse return;
        const sctx = self.strip_ctx orelse return;
        _ = asRenderTarget(sctx).lpVtbl[0].EndDraw.?(asRenderTarget(sctx), null, null); // flush the strip
        const e = &self.strip_cache[stripSlot(key)];
        if (e.bmp) |old| releaseStrip(self, old);
        e.* = .{ .key = key, .gen = self.strip_gen, .w = w, .h = h, .bmp = @ptrCast(bmp) };
        self.strip_bmp_d2d = null;
        // The frame draw session was never touched; the pane blit that
        // follows (drawStrip) simply continues on it, inside the clip.
        return;
    }
    const bmp = self.strip_bmp orelse return;
    if (self.strip_g) |g| _ = gdip.GdipDeleteGraphics(g);
    self.graphics = self.saved_graphics;
    const e = &self.strip_cache[stripSlot(key)];
    if (e.bmp) |old| releaseStrip(self, old);
    e.* = .{ .key = key, .gen = self.strip_gen, .w = w, .h = h, .bmp = bmp };
    self.strip_bmp = null;
    self.strip_g = null;
}

/// Abandon a strip in progress (after a failed begin-less render path).
pub fn abortStrip(self: anytype) void {
    if (self.backend == .d2d) {
        if (self.strip_bmp_d2d) |b| {
            if (self.strip_ctx) |sctx| _ = asRenderTarget(sctx).lpVtbl[0].EndDraw.?(asRenderTarget(sctx), null, null);
            _ = b.lpVtbl[0].Release.?(b);
            self.strip_bmp_d2d = null;
        }
        return;
    }
    if (self.strip_g) |g| _ = gdip.GdipDeleteGraphics(g);
    if (self.strip_bmp) |b| {
        const img: ?*gdip.GpImage = @ptrCast(b);
        _ = gdip.GdipDisposeImage(img);
    }
    self.graphics = self.saved_graphics;
    self.strip_bmp = null;
    self.strip_g = null;
}

/// Blit a cached strip at (x, y), unscaled (dst size == strip size).
pub fn drawStrip(self: anytype, strip: Strip, x: f32, y: f32, w: i32, h: i32) void {
    if (self.backend == .d2d) {
        const ctx = drawCtx(self) orelse return;
        const bmp: *gdip.ID2D1Bitmap1 = asBase(gdip.ID2D1Bitmap1, strip);
        const dst = gdip.D2D1_RECT_F{
            .left = x,
            .top = y,
            .right = x + @as(f32, @floatFromInt(w)),
            .bottom = y + @as(f32, @floatFromInt(h)),
        };
        const src = gdip.D2D1_RECT_F{
            .left = 0,
            .top = 0,
            .right = @floatFromInt(w),
            .bottom = @floatFromInt(h),
        };
        _ = ctx.lpVtbl[0].DrawBitmap.?(
            ctx,
            asBase(gdip.ID2D1Bitmap, bmp),
            &dst,
            1.0,
            gdip.D2D1_INTERPOLATION_MODE_NEAREST_NEIGHBOR,
            &src,
            null,
        );
        return;
    }
    const bmp: *gdip.GpBitmap = @ptrCast(strip);
    _ = gdip.GdipDrawImageRectRectI(
        self.graphics,
        @ptrCast(bmp),
        @intFromFloat(x),
        @intFromFloat(y),
        w,
        h,
        0,
        0,
        w,
        h,
        gdip.UnitPixel,
        null,
        null,
        null,
    );
}
