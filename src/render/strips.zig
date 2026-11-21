// Rendered-line strip cache, split out of render.zig (P3). Owns the strip
// entry type, the per-frame creation budget, the generation-based
// invalidation, the rasterization of one text line into a transparent bitmap
// and the playback blit.
//
// Why strips exist: GDI+ DrawString re-runs text layout on every call (the
// dominant paint cost, unlike focus's glyph atlas); strips let scrolling
// frames blit pre-rendered transparent lines instead. Edits bump strip_gen;
// entries are freed lazily when their slot is reused.
//
// CANONICAL REPRESENTATION IS PIXELS (Linux-port refactor): every cached
// strip stores its contents as a tightly-packed premultiplied-ARGB u32
// buffer (`pixels`) — backend-agnostic, directly consumable by a software
// compositor. The Windows backends keep a derived blit VIEW per entry
// (GDI+: a GpBitmap aliasing the buffer, zero copy; D2D: a one-time bitmap
// upload); the view is an optimization detail, rebuilt from the pixels at
// store time and released on evict. Pixelization failure (~never: OOM,
// LockBits/Map failure) falls back to caching the native scratch, keeping
// the line on screen at the cost of portability for that one entry.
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
//   - a strip's view (if backend-derived) is released BEFORE its pixels.
const std = @import("std");
const gdip = @import("../c.zig").w;
const num = @import("../num.zig");
const text = @import("text.zig");

const comRelease = text.comRelease;
const asBase = text.asBase;
const asRenderTarget = text.asRenderTarget;

/// Strip buffers outlive the GDI/GDI+ handles they feed (no Renderer-wide
/// allocator exists today) — libc is linked process-wide, and c_allocator
/// matches the untracked lifetime of the GDI objects it replaces.
const strip_alloc = std.heap.c_allocator;

pub const StripEntry = struct {
    key: u64 = 0,
    gen: u64 = 0,
    w: i32 = 0,
    h: i32 = 0,
    /// Canonical contents: premultiplied 32bpp ARGB, pitch == w.
    pixels: ?[]u32 = null,
    /// Backend blit view derived from `pixels` (or the native scratch on
    /// the pixelization-failure fallback): GpBitmap / ID2D1Bitmap1.
    view: ?*anyopaque = null,
};

/// Handle handed to drawStrip: a pointer into the cache (stable while the
/// entry stays cached — the caller uses it within the same paint pass).
pub const Strip = *StripEntry;

// Rendered-line strip cache sizing (see Renderer.strip_cache). Each entry is
// a transparent PARGB strip holding one rendered text line; scrolling blits
// cached strips instead of re-running GDI+ DrawString layout (the dominant
// per-frame cost - DrawString does full shaping every call, unlike focus's
// OpenGL glyph atlas). 512 entries ~ many screens of lines.
pub const strip_cache_size: usize = 512; // power of two; ~54 live strips (27 rows x content+number), direct-mapped wants headroom to keep birthday collisions ~3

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

/// Free every cached strip (view first, then pixels) and empty the table
/// (backend switch, device-loss rebuild, shutdown).
pub fn releaseAll(self: anytype) void {
    for (self.strip_cache) |*e| {
        releaseEntry(self, e);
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
    if (self.strip_cache.len == 0) return null;
    const e = &self.strip_cache[stripSlot(key)];
    if (e.key == key and e.gen == self.strip_gen and e.w == w and e.h == h and e.view != null)
        return e;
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

/// Evict one entry: view first (the GDI+ view may alias the pixels), then
/// the canonical pixel buffer.
fn releaseEntry(self: anytype, e: *StripEntry) void {
    if (e.view) |v| releaseView(self, v);
    e.view = null;
    if (e.pixels) |p| strip_alloc.free(p);
    e.pixels = null;
}

fn releaseView(self: anytype, view: *anyopaque) void {
    if (self.backend == .d2d) {
        comRelease(view);
    } else {
        const img: ?*gdip.GpImage = @ptrCast(view);
        _ = gdip.GdipDisposeImage(img);
    }
}

/// Read the finished scratch strip into a fresh pixel buffer. Null when
/// the backend read fails or the allocation does (the caller then keeps
/// the native scratch as the entry's view instead).
fn pixelizeGdip(bmp: *gdip.GpBitmap, w: i32, h: i32) ?[]u32 {
    const n: usize = @intCast(w * h);
    const pixels = strip_alloc.alloc(u32, n) catch return null;
    var bd = gdip.BitmapData{
        .Width = 0,
        .Height = 0,
        .Stride = 0,
        .PixelFormat = 0,
        .Scan0 = null,
        .Reserved = 0,
    };
    var rect = gdip.Rect{ .X = 0, .Y = 0, .Width = w, .Height = h };
    if (gdip.GdipBitmapLockBits(@ptrCast(bmp), &rect, gdip.ImageLockModeRead, gdip.PixelFormat32bppPARGB, &bd) != gdip.Ok) {
        strip_alloc.free(pixels);
        return null;
    }
    const row: usize = @intCast(w);
    const src: [*]u8 = @ptrCast(bd.Scan0.?);
    const stride: usize = @intCast(bd.Stride);
    var y: usize = 0;
    while (y < @as(usize, @intCast(h))) : (y += 1) {
        const src_row: [*]u32 = @ptrCast(@alignCast(src + y * stride));
        @memcpy(pixels[y * row .. (y + 1) * row], src_row[0..row]);
    }
    _ = gdip.GdipBitmapUnlockBits(@ptrCast(bmp), &bd);
    return pixels;
}

/// CPU readback of the finished D2D strip scratch via a CPU_READ staging
/// bitmap (the same pattern readbackPixelsD2d uses for the frame).
fn pixelizeD2d(sctx: *gdip.ID2D1DeviceContext, bmp: *gdip.ID2D1Bitmap1, w: i32, h: i32) ?[]u32 {
    const props = gdip.D2D1_BITMAP_PROPERTIES1{
        .pixelFormat = .{
            .format = gdip.DXGI_FORMAT_B8G8R8A8_UNORM,
            .alphaMode = gdip.D2D1_ALPHA_MODE_PREMULTIPLIED,
        },
        .dpiX = 96.0,
        .dpiY = 96.0,
        .bitmapOptions = gdip.D2D1_BITMAP_OPTIONS_CPU_READ | gdip.D2D1_BITMAP_OPTIONS_CANNOT_DRAW,
        .colorContext = null,
    };
    var staging: ?*gdip.ID2D1Bitmap1 = null;
    if (sctx.lpVtbl[0].CreateBitmap.?(sctx, .{ .width = @intCast(w), .height = @intCast(h) }, null, 0, &props, &staging) != 0)
        return null;
    defer comRelease(staging.?);
    const src_base: *gdip.ID2D1Bitmap = asBase(gdip.ID2D1Bitmap, bmp);
    const staging_base: *gdip.ID2D1Bitmap = asBase(gdip.ID2D1Bitmap, staging.?);
    if (staging_base.lpVtbl[0].CopyFromBitmap.?(staging_base, null, src_base, null) != 0)
        return null;
    var mapped = gdip.D2D1_MAPPED_RECT{ .pitch = 0, .bits = null };
    if (staging.?.lpVtbl[0].Map.?(staging, gdip.D2D1_MAP_OPTIONS_READ, &mapped) != 0)
        return null;

    const n: usize = @intCast(w * h);
    const pixels = strip_alloc.alloc(u32, n) catch {
        _ = staging.?.lpVtbl[0].Unmap.?(staging);
        return null;
    };
    const row: usize = @intCast(w);
    var y: usize = 0;
    while (y < @as(usize, @intCast(h))) : (y += 1) {
        const src_row: [*]u32 = @ptrCast(@alignCast(mapped.bits.? + y * mapped.pitch));
        @memcpy(pixels[y * row .. (y + 1) * row], src_row[0..row]);
    }
    _ = staging.?.lpVtbl[0].Unmap.?(staging);
    return pixels;
}

/// Finish the strip started by beginStrip and cache it under `key`:
/// pixelize the scratch into the canonical buffer, derive the backend
/// blit view from those pixels, release the scratch.
pub fn storeStrip(self: anytype, key: u64, w: i32, h: i32) void {
    if (self.backend == .d2d) {
        const bmp = self.strip_bmp_d2d orelse return;
        const sctx = self.strip_ctx orelse return;
        _ = asRenderTarget(sctx).lpVtbl[0].EndDraw.?(asRenderTarget(sctx), null, null); // flush the strip
        sctx.lpVtbl[0].SetTarget.?(sctx, null); // detach before reading back
        if (self.strip_cache.len == 0) {
            const buf = self.cache_alloc.alloc(StripEntry, strip_cache_size) catch {
                // OOM: dispose the finished scratch strip cleanly and return without caching.
                comRelease(bmp);
                self.strip_bmp_d2d = null;
                return;
            };
            @memset(buf, .{});
            self.strip_cache = buf;
        }
        const e = &self.strip_cache[stripSlot(key)];
        releaseEntry(self, e);
        if (pixelizeD2d(sctx, bmp, w, h)) |pixels| {
            // Derived view: one-time upload the blits replay.
            const view_props = gdip.D2D1_BITMAP_PROPERTIES1{
                .pixelFormat = .{
                    .format = gdip.DXGI_FORMAT_B8G8R8A8_UNORM,
                    .alphaMode = gdip.D2D1_ALPHA_MODE_PREMULTIPLIED,
                },
                .dpiX = 96.0,
                .dpiY = 96.0,
                .bitmapOptions = gdip.D2D1_BITMAP_OPTIONS_NONE,
                .colorContext = null,
            };
            var view: ?*gdip.ID2D1Bitmap1 = null;
            if (sctx.lpVtbl[0].CreateBitmap.?(sctx, .{ .width = @intCast(w), .height = @intCast(h) }, pixels.ptr, @intCast(4 * w), &view_props, &view) == 0) {
                comRelease(bmp); // scratch's job is done: pixels are the truth
                e.* = .{ .key = key, .gen = self.strip_gen, .w = w, .h = h, .pixels = pixels, .view = view };
                self.strip_bmp_d2d = null;
                return;
            }
            // upload failed: keep the scratch as the view (fallback below)
            strip_alloc.free(pixels);
            e.* = .{ .key = key, .gen = self.strip_gen, .w = w, .h = h, .pixels = null, .view = bmp };
            self.strip_bmp_d2d = null;
            return;
        }
        // readback failed: cache the native scratch (portability skipped,
        // the line still renders)
        e.* = .{ .key = key, .gen = self.strip_gen, .w = w, .h = h, .pixels = null, .view = bmp };
        self.strip_bmp_d2d = null;
        // The frame draw session was never touched; the pane blit that
        // follows (drawStrip) simply continues on it, inside the clip.
        return;
    }
    const bmp = self.strip_bmp orelse return;
    if (self.strip_g) |g| _ = gdip.GdipDeleteGraphics(g);
    self.graphics = self.saved_graphics;
    if (self.strip_cache.len == 0) {
        const buf = self.cache_alloc.alloc(StripEntry, strip_cache_size) catch {
            // OOM: dispose the finished scratch strip cleanly and return without caching.
            const scratch: ?*gdip.GpImage = @ptrCast(bmp);
            _ = gdip.GdipDisposeImage(scratch);
            self.strip_bmp = null;
            self.strip_g = null;
            return;
        };
        @memset(buf, .{});
        self.strip_cache = buf;
    }
    const e = &self.strip_cache[stripSlot(key)];
    releaseEntry(self, e);
    if (pixelizeGdip(bmp, w, h)) |pixels| {
        // Derived view: a GpBitmap ALIASING the pixel buffer (zero copy).
        var view: ?*gdip.GpBitmap = null;
        if (gdip.GdipCreateBitmapFromScan0(w, h, 4 * w, gdip.PixelFormat32bppPARGB, @ptrCast(pixels.ptr), &view) == gdip.Ok) {
            const scratch: ?*gdip.GpImage = @ptrCast(bmp);
            _ = gdip.GdipDisposeImage(scratch);
            e.* = .{ .key = key, .gen = self.strip_gen, .w = w, .h = h, .pixels = pixels, .view = view };
            self.strip_bmp = null;
            self.strip_g = null;
            return;
        }
        strip_alloc.free(pixels);
        // wrap failed: fall through to caching the scratch
    }
    e.* = .{ .key = key, .gen = self.strip_gen, .w = w, .h = h, .pixels = null, .view = bmp };
    self.strip_bmp = null;
    self.strip_g = null;
}

/// Abandon a strip in progress (after a failed begin-less render path).
pub fn abortStrip(self: anytype) void {
    if (self.backend == .d2d) {
        if (self.strip_bmp_d2d) |b| {
            if (self.strip_ctx) |sctx| {
                _ = asRenderTarget(sctx).lpVtbl[0].EndDraw.?(asRenderTarget(sctx), null, null);
                sctx.lpVtbl[0].SetTarget.?(sctx, null);
            }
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
    const view = strip.view orelse return;
    if (self.backend == .d2d) {
        const ctx = drawCtx(self) orelse return;
        const bmp: *gdip.ID2D1Bitmap1 = asBase(gdip.ID2D1Bitmap1, view);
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
    const bmp: *gdip.GpBitmap = @ptrCast(view);
    _ = gdip.GdipDrawImageRectRectI(
        self.graphics,
        @ptrCast(bmp),
        num.clampInt(c_int, x),
        num.clampInt(c_int, y),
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

test "strip cache: slot hashing, hit/miss, generation invalidation and releaseAll" {
    const FakeRenderer = struct {
        backend: enum { gdip, d2d } = .gdip,
        strip_cache: []StripEntry = &.{},
        strip_gen: u64 = 1,
        strips_created_this_frame: u32 = 0,
    };

    // Empty strip_cache behaves safely for findStrip and releaseAll.
    var empty_r: FakeRenderer = .{};
    try std.testing.expectEqual(@as(?Strip, null), findStrip(&empty_r, 0xCAFE_BABE_1234_5678, 120, 24));
    releaseAll(&empty_r);

    // 1. Fibonacci slot hashing bounds and low-bit/consecutive spread.
    var seen_consec: [strip_cache_size]bool = @splat(false);
    var seen_lowbits: [strip_cache_size]bool = @splat(false);
    for (0..64) |i| {
        const s1 = stripSlot(@as(u64, i) + 1000);
        try std.testing.expect(s1 < strip_cache_size);
        try std.testing.expect(!seen_consec[s1]);
        seen_consec[s1] = true;

        const s2 = stripSlot((@as(u64, i) << 12) | 0x2A);
        try std.testing.expect(s2 < strip_cache_size);
        try std.testing.expect(!seen_lowbits[s2]);
        seen_lowbits[s2] = true;
    }

    // 2. Cache hit/miss on key, dimensions, and non-null view.
    var strip_backing: [strip_cache_size]StripEntry = @splat(.{});
    var r: FakeRenderer = .{ .strip_cache = &strip_backing };
    var sentinel: u8 = 0;
    const key: u64 = 0xCAFE_BABE_1234_5678;
    const slot = stripSlot(key);
    r.strip_cache[slot] = .{
        .key = key,
        .gen = r.strip_gen,
        .w = 120,
        .h = 24,
        .pixels = null,
        .view = @ptrCast(&sentinel),
    };
    try std.testing.expectEqual(&r.strip_cache[slot], findStrip(&r, key, 120, 24).?);
    try std.testing.expectEqual(@as(?Strip, null), findStrip(&r, key +% 1, 120, 24));
    try std.testing.expectEqual(@as(?Strip, null), findStrip(&r, key, 119, 24));
    try std.testing.expectEqual(@as(?Strip, null), findStrip(&r, key, 120, 25));

    r.strip_cache[slot].view = null;
    try std.testing.expectEqual(@as(?Strip, null), findStrip(&r, key, 120, 24));
    r.strip_cache[slot].view = @ptrCast(&sentinel);
    try std.testing.expect(findStrip(&r, key, 120, 24) != null);

    // 3. Generation invalidation (including u64 wraparound).
    invalidateStrips(&r);
    try std.testing.expectEqual(@as(u64, 2), r.strip_gen);
    try std.testing.expectEqual(@as(?Strip, null), findStrip(&r, key, 120, 24));
    r.strip_cache[slot].gen = r.strip_gen;
    try std.testing.expect(findStrip(&r, key, 120, 24) != null);

    r.strip_gen = std.math.maxInt(u64);
    r.strip_cache[slot].gen = std.math.maxInt(u64);
    try std.testing.expect(findStrip(&r, key, 120, 24) != null);
    invalidateStrips(&r);
    try std.testing.expectEqual(@as(u64, 0), r.strip_gen);
    try std.testing.expectEqual(@as(?Strip, null), findStrip(&r, key, 120, 24));
    r.strip_cache[slot].gen = 0;
    try std.testing.expect(findStrip(&r, key, 120, 24) != null);

    // 4. Budget tracking and releaseAll pixel cleanup.
    try std.testing.expect(stripBudgetLeft(&r));
    r.strips_created_this_frame = 8;
    try std.testing.expect(!stripBudgetLeft(&r));
    resetBudget(&r);
    try std.testing.expect(stripBudgetLeft(&r));

    r.strip_cache[slot].view = null; // avoid passing stack sentinel to GdipDisposeImage
    const pixels = try strip_alloc.alloc(u32, 4);
    @memset(pixels, 0xFF112233);
    r.strip_cache[slot].pixels = pixels;
    releaseAll(&r);
    try std.testing.expectEqual(@as(?[]u32, null), r.strip_cache[slot].pixels);
    try std.testing.expectEqual(@as(u64, 0), r.strip_cache[slot].key);
    try std.testing.expectEqual(@as(u64, 0), r.strip_cache[slot].gen);
    try std.testing.expectEqual(@as(i32, 0), r.strip_cache[slot].w);
}
