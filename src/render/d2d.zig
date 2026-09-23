//! D2D device chain (A6 split of render.zig, architecture review A6:
//! "render/d2d.zig 收设备链"): D2D factory/device-context ownership, the
//! swapchain + frame bitmaps, D2D-side present/readback, device-lost
//! recovery and the revert-to-GDI+ path. Plain fns on Renderer, wired into
//! the Renderer struct as decl aliases by render.zig.

const std = @import("std");
const render = @import("../render.zig");
const Renderer = render.Renderer;
const gdip = @import("../c.zig").w;
const text = @import("text.zig");
const strips = @import("strips.zig");

const comQueryInterface = text.comQueryInterface;
const comRelease = text.comRelease;
const asBase = text.asBase;
const asBrush = text.asBrush;
const asRenderTarget = text.asRenderTarget;
const d2derr_recreate_target = render.d2derr_recreate_target;
const forcedBackend = render.forcedBackend;

    /// Drop the D2D device chain and go back to the GDI+ backend. Used when a
    /// renderer turns out to be needed for external-DC drawing (see
    /// createForHdc); the app's main renderer never takes this path.
    pub fn revertToGdip(self: *Renderer) void {
        self.destroyBackBuffer();
        strips.releaseAll(self);
        if (self.strip_bmp_d2d) |b| comRelease(b);
        self.strip_bmp_d2d = null;
        if (self.strip_ctx) |x| comRelease(x);
        self.strip_ctx = null;
        if (self.swapchain) |sc| comRelease(sc);
        self.swapchain = null;
        if (self.canvas_tex) |t| comRelease(t);
        self.canvas_tex = null;
        if (self.dctx) |x| comRelease(x);
        self.dctx = null;
        if (self.d2d_dev) |x| comRelease(x);
        self.d2d_dev = null;
        if (self.d3d_ctx) |x| comRelease(x);
        self.d3d_ctx = null;
        if (self.dxgi_dev) |x| comRelease(x);
        self.dxgi_dev = null;
        if (self.d3d_dev) |x| comRelease(x);
        self.d3d_dev = null;
        if (self.text_format) |f| comRelease(f);
        self.text_format = null;
        self.backend = .gdip;
    }

    pub fn endFrameDraw(self: *Renderer) void {
        const ctx = self.dctx orelse {
            self.frame_draw_open = false;
            return;
        };
        const hr = asRenderTarget(ctx).lpVtbl[0].EndDraw.?(asRenderTarget(ctx), null, null);
        self.frame_draw_open = false;
        if (hr == d2derr_recreate_target) {
            // The device died (TDR, driver upgrade): everything drawn on it
            // must be rebuilt. present() runs the recovery.
            self.d2d_device_lost = true;
            render.trace("endFrameDraw: D2DERR_RECREATE_TARGET", .{});
        }
    }

    /// CopyResource canvas -> back buffer, then flip. Every failure means
    /// the device chain is gone (DXGI_ERROR_DEVICE_REMOVED/RESET) or
    /// unsalvageable; the caller rebuilds.
    pub fn presentSwapchain(self: *Renderer, animated: bool) bool {
        const sc = self.swapchain orelse return false;
        const d3d = self.d3d_ctx orelse return false;
        const canvas = self.canvas_tex orelse return false;
        var back: ?*gdip.ID3D11Texture2D = null;
        if (sc.lpVtbl[0].GetBuffer.?(sc, 0, &gdip.IID_ID3D11Texture2D, @ptrCast(&back)) != 0) return false;
        defer comRelease(back.?);
        d3d.lpVtbl[0].CopyResource.?(d3d, @ptrCast(back.?), @ptrCast(canvas));
        // 0 = hand the frame over immediately (interactive animation), 1 = wait
        // for vblank (single repaints, where the latency does not matter).
        return sc.lpVtbl[0].Present.?(sc, if (animated) 0 else 1, 0) == 0;
    }

    /// Release every device-dependent resource (bitmap targets, brushes'
    /// device, strips, swapchain). Factory-level state (DWrite factory,
    /// font collection, fallback chain) survives.
    pub fn releaseDeviceChain(self: *Renderer) void {
        if (self.frame_draw_open) self.endFrameDraw();
        if (self.strip_bmp_d2d) |b| {
            if (self.strip_ctx) |sctx| _ = asRenderTarget(sctx).lpVtbl[0].EndDraw.?(asRenderTarget(sctx), null, null);
            comRelease(b);
            self.strip_bmp_d2d = null;
        }
        self.destroyBackBuffer();
        strips.releaseAll(self);
        if (self.swapchain) |sc| comRelease(sc);
        self.swapchain = null;
        if (self.strip_ctx) |x| comRelease(x);
        self.strip_ctx = null;
        if (self.dctx) |x| comRelease(x);
        self.dctx = null;
        if (self.d2d_dev) |x| comRelease(x);
        self.d2d_dev = null;
        if (self.d3d_ctx) |x| comRelease(x);
        self.d3d_ctx = null;
        if (self.dxgi_dev) |x| comRelease(x);
        self.dxgi_dev = null;
        if (self.d3d_dev) |x| comRelease(x);
        self.d3d_dev = null;
    }

    /// Rebuild after device loss (TDR / driver update). D2D comes back when
    /// it can; three consecutive failures (or a persistent loss) drop the
    /// renderer to GDI+ for good. True when a usable surface exists after
    /// the attempt.
    pub fn recoverDeviceLost(self: *Renderer) bool {
        self.d2d_device_lost = false;
        self.d2d_recover_failures += 1;
        const give_up = self.d2d_recover_failures >= 3;
        render.trace("d2d device lost: rebuilding the device chain (attempt {d})", .{self.d2d_recover_failures});
        self.releaseDeviceChain();
        self.releaseResources(); // brushes + format died with the device
        self.backend = .gdip;
        if (!give_up) self.tryInitD2d(); // rebuilds the back buffer too
        if (self.backend != .d2d) {
            self.revertToGdip(); // reset state consistently (idempotent here)
            if (self.back_req_w > 0 and self.back_req_h > 0)
                _ = self.resizeBackBuffer(self.back_req_dc, self.back_req_w, self.back_req_h);
        }
        if (self.last_family[0] != 0) {
            self.makeResources(self.last_family[0..].ptr, self.last_theme) catch return false;
        }
        const ok = self.hasBackBuffer();
        if (!ok) render.trace("d2d recovery failed: renderer has no back buffer", .{});
        return ok;
    }

    /// Try to bring up the D2D device chain. On any failure the renderer
    /// stays on the GDI+ backend (callers treat this as advisory).
    pub fn tryInitD2d(self: *Renderer) void {
        if (!text.ensureGraphicsGlobals()) {
            render.trace("d2d unavailable: DWrite/D2D factories or the embedded font collection failed", .{});
            return;
        }

        // D3D11 device with BGRA support (D2D requirement); WARP fallback
        // keeps software rendering machines working. SINGLETHREADED: every
        // D3D/D2D call in this program happens on the UI thread (paint,
        // timer, input); the build/file threads never touch the renderer —
        // the flag drops the per-call critical section D2D would take.
        var dev: ?*gdip.ID3D11Device = null;
        var fl: gdip.D3D_FEATURE_LEVEL = 0;
        const flags: gdip.UINT = gdip.D3D11_CREATE_DEVICE_BGRA_SUPPORT | gdip.D3D11_CREATE_DEVICE_SINGLETHREADED;
        var hr = gdip.D3D11CreateDevice(null, gdip.D3D_DRIVER_TYPE_HARDWARE, null, flags, null, 0, gdip.D3D11_SDK_VERSION, &dev, &fl, null);
        if (hr != 0 or dev == null) {
            hr = gdip.D3D11CreateDevice(null, gdip.D3D_DRIVER_TYPE_WARP, null, flags, null, 0, gdip.D3D11_SDK_VERSION, &dev, &fl, null);
            if (hr != 0 or dev == null) return;
        }
        self.d3d_dev = dev;
        var immediate: ?*gdip.ID3D11DeviceContext = null;
        dev.?.lpVtbl[0].GetImmediateContext.?(dev.?, &immediate);
        self.d3d_ctx = immediate;

        const dxgi = comQueryInterface(dev.?, &gdip.IID_IDXGIDevice, gdip.IDXGIDevice) orelse return;
        self.dxgi_dev = dxgi;
        var d2d_dev: ?*gdip.ID2D1Device = null;
        const factory1 = text.d2dFactory1() orelse return;
        if (factory1.lpVtbl[0].CreateDevice.?(factory1, @ptrCast(dxgi), &d2d_dev) != 0) return;
        self.d2d_dev = d2d_dev;

        var ctx: ?*gdip.ID2D1DeviceContext = null;
        if (d2d_dev.?.lpVtbl[0].CreateDeviceContext.?(d2d_dev.?, gdip.D2D1_DEVICE_CONTEXT_OPTIONS_NONE, &ctx) != 0) return;
        self.dctx = ctx;
        var sctx: ?*gdip.ID2D1DeviceContext = null;
        if (d2d_dev.?.lpVtbl[0].CreateDeviceContext.?(d2d_dev.?, gdip.D2D1_DEVICE_CONTEXT_OPTIONS_NONE, &sctx) != 0) return;
        self.strip_ctx = sctx;
        // 1 DIP == 1 physical pixel: the whole paint pipeline works in device
        // pixels (GDI+ UnitPixel semantics), and the frame/strip bitmaps are
        // created at 96 dpi. Without this the context's desktop dpi rescales
        // every coordinate and DrawBitmap blits.
        asRenderTarget(ctx.?).lpVtbl[0].SetDpi.?(asRenderTarget(ctx.?), 96.0, 96.0);
        asRenderTarget(sctx.?).lpVtbl[0].SetDpi.?(asRenderTarget(sctx.?), 96.0, 96.0);
        // Grayscale text AA on both contexts: GDI+ uses AntiAliasGridFit, and
        // ClearType fringes colors on transparent strip bitmaps (its filtering
        // assumes an opaque background).
        asRenderTarget(ctx.?).lpVtbl[0].SetTextAntialiasMode.?(asRenderTarget(ctx.?), gdip.D2D1_TEXT_ANTIALIAS_MODE_GRAYSCALE);
        asRenderTarget(sctx.?).lpVtbl[0].SetTextAntialiasMode.?(asRenderTarget(sctx.?), gdip.D2D1_TEXT_ANTIALIAS_MODE_GRAYSCALE);

        self.backend = .d2d;

        // The app may already have sized a GDI+ back buffer (startup() runs
        // before the first paint but after nothing guarantees ordering); that
        // memory DC is useless to D2D, so re-issue the recorded request.
        if (self.back_req_w > 0 and self.back_req_h > 0) {
            self.destroyBackBuffer();
            if (!self.resizeBackBuffer(self.back_req_dc, self.back_req_w, self.back_req_h)) {
                self.backend = .gdip; // fall back whole, not half-switched
                self.destroyBackBuffer();
                _ = self.resizeBackBuffer(self.back_req_dc, self.back_req_w, self.back_req_h);
                return;
            }
        }
    }

    /// The D2D frame surface. Windowed renderers draw on a canvas texture
    /// presented through a flip-model swapchain (see resizeSwapchain);
    /// headless ones (tests) draw on a plain device bitmap presented by the
    /// CPU copy in present().
    pub fn resizeFrameBitmap(self: *Renderer, bw: i32, bh: i32) bool {
        const ctx = self.dctx orelse return false;
        if (self.frame_draw_open) self.endFrameDraw();
        ctx.lpVtbl[0].SetTarget.?(ctx, null);
        if (self.frame_bmp) |b| comRelease(b);
        self.frame_bmp = null;
        if (self.aux_bmp) |b| comRelease(b);
        self.aux_bmp = null;
        if (self.canvas_tex) |t| comRelease(t);
        self.canvas_tex = null;

        if (self.hwnd != null)
            return self.resizeSwapchain(bw, bh);
        return self.resizeDeviceBitmaps(bw, bh);
    }

    /// Windowed path: resize-or-create the swapchain, then wrap a fresh
    /// canvas texture as the D2D target bitmap.
    pub fn resizeSwapchain(self: *Renderer, bw: i32, bh: i32) bool {
        const ctx = self.dctx orelse return false;
        if (self.swapchain) |sc| {
            // All back-buffer references are released by now (present
            // fetches the back buffer transiently), so ResizeBuffers is
            // legal. DXGI_FORMAT_UNKNOWN keeps the original format.
            if (sc.lpVtbl[0].ResizeBuffers.?(sc, 0, @intCast(bw), @intCast(bh), gdip.DXGI_FORMAT_UNKNOWN, 0) != 0) {
                render.trace("ResizeBuffers failed: recreating the swapchain", .{});
                comRelease(sc);
                self.swapchain = null;
            }
        }
        if (self.swapchain == null) {
            // Factory chain: DXGI device -> adapter -> factory2.
            const adapter: ?*gdip.IDXGIAdapter = blk: {
                var ad: ?*gdip.IDXGIAdapter = null;
                if (self.dxgi_dev.?.lpVtbl[0].GetAdapter.?(self.dxgi_dev.?, &ad) != 0) break :blk null;
                break :blk ad;
            };
            const factory: ?*gdip.IDXGIFactory2 = blk: {
                const ad = adapter orelse break :blk null;
                var f: ?*gdip.IDXGIFactory2 = null;
                // GetParent is an IDXGIObject (base) method.
                const obj: *gdip.IDXGIObject = @ptrCast(ad);
                if (obj.lpVtbl[0].GetParent.?(obj, &gdip.IID_IDXGIFactory2, @ptrCast(&f)) != 0) break :blk null;
                break :blk f;
            };
            defer if (adapter) |ad| comRelease(ad);
            defer if (factory) |f| comRelease(f);
            const f2 = factory orelse {
                render.trace("swapchain factory chain failed", .{});
                return false;
            };

            const desc = gdip.DXGI_SWAP_CHAIN_DESC1{
                .Width = @intCast(bw),
                .Height = @intCast(bh),
                .Format = gdip.DXGI_FORMAT_B8G8R8A8_UNORM,
                .Stereo = 0,
                .SampleDesc = .{ .Count = 1, .Quality = 0 },
                .BufferUsage = gdip.DXGI_USAGE_RENDER_TARGET_OUTPUT,
                .BufferCount = 2,
                .Scaling = gdip.DXGI_SCALING_NONE,
                .SwapEffect = gdip.DXGI_SWAP_EFFECT_FLIP_SEQUENTIAL,
                .AlphaMode = gdip.DXGI_ALPHA_MODE_UNSPECIFIED,
                .Flags = 0,
            };
            var sc: ?*gdip.IDXGISwapChain1 = null;
            if (f2.lpVtbl[0].CreateSwapChainForHwnd.?(
                f2,
                @ptrCast(self.d3d_dev.?),
                self.hwnd,
                &desc,
                null,
                null,
                &sc,
            ) != 0) {
                render.trace("CreateSwapChainForHwnd failed", .{});
                return false;
            }
            self.swapchain = sc;
        }

        // Canvas texture: the persistent frame store. Flip presents
        // discard the back buffer, so the incremental scroll model can't
        // draw there directly; one CopyResource per present carries the
        // canvas into whichever buffer flips next.
        const texdesc = gdip.D3D11_TEXTURE2D_DESC{
            .Width = @intCast(bw),
            .Height = @intCast(bh),
            .MipLevels = 1,
            .ArraySize = 1,
            .Format = gdip.DXGI_FORMAT_B8G8R8A8_UNORM,
            .SampleDesc = .{ .Count = 1, .Quality = 0 },
            .Usage = gdip.D3D11_USAGE_DEFAULT,
            .BindFlags = gdip.D3D11_BIND_RENDER_TARGET,
            .CPUAccessFlags = 0,
            .MiscFlags = 0,
        };
        var tex: ?*gdip.ID3D11Texture2D = null;
        if (self.d3d_dev.?.lpVtbl[0].CreateTexture2D.?(self.d3d_dev.?, &texdesc, null, &tex) != 0) {
            render.trace("canvas CreateTexture2D failed", .{});
            return false;
        }
        self.canvas_tex = tex;
        const surface: ?*gdip.IDXGISurface = comQueryInterface(tex.?, &gdip.IID_IDXGISurface, gdip.IDXGISurface) orelse {
            render.trace("canvas QI IDXGISurface failed", .{});
            return false;
        };
        defer comRelease(surface);
        const props = gdip.D2D1_BITMAP_PROPERTIES1{
            .pixelFormat = .{
                .format = gdip.DXGI_FORMAT_B8G8R8A8_UNORM,
                .alphaMode = gdip.D2D1_ALPHA_MODE_PREMULTIPLIED,
            },
            .dpiX = 96.0,
            .dpiY = 96.0,
            // TARGET alone is rejected for DXGI-surface bitmaps (measured
            // E_INVALIDARG); TARGET|CANNOT_DRAW is the supported pairing.
            // CANNOT_DRAW only blocks DrawBitmap-style use as a source —
            // CopyFromBitmap (shift + test readback) still works (measured).
            .bitmapOptions = gdip.D2D1_BITMAP_OPTIONS_TARGET | gdip.D2D1_BITMAP_OPTIONS_CANNOT_DRAW,
            .colorContext = null,
        };
        var bmp: ?*gdip.ID2D1Bitmap1 = null;
        const bhr = ctx.lpVtbl[0].CreateBitmapFromDxgiSurface.?(ctx, @ptrCast(surface), &props, &bmp);
        if (bhr != 0) {
            render.trace("CreateBitmapFromDxgiSurface failed: hr=0x{x:0>8}", .{@as(u32, @bitCast(bhr))});
            return false;
        }
        self.frame_bmp = bmp;
        return self.resizeDeviceBitmaps(bw, bh); // creates aux, sets back_w/h
    }

    /// Headless path (tests): two plain device bitmaps, one target + one
    /// shift scratch. Also used by the swapchain path to allocate aux.
    pub fn resizeDeviceBitmaps(self: *Renderer, bw: i32, bh: i32) bool {
        const ctx = self.dctx orelse return false;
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
        if (self.frame_bmp == null) {
            var bmp: ?*gdip.ID2D1Bitmap1 = null;
            if (ctx.lpVtbl[0].CreateBitmap.?(ctx, .{ .width = @intCast(bw), .height = @intCast(bh) }, null, 0, &props, &bmp) != 0)
                return false;
            self.frame_bmp = bmp;
        }
        var aux: ?*gdip.ID2D1Bitmap1 = null;
        if (ctx.lpVtbl[0].CreateBitmap.?(ctx, .{ .width = @intCast(bw), .height = @intCast(bh) }, null, 0, &props, &aux) != 0)
            return false;
        self.aux_bmp = aux;
        self.back_w = bw;
        self.back_h = bh;
        return true;
    }

    /// Bind a renderer to its window for GPU presentation (flip-model
    /// swapchain). Call before the first resizeBackBuffer; headless
    /// renderers never attach and keep the device-bitmap + CPU-copy
    /// present path.
    pub fn attachHwnd(self: *Renderer, hwnd: gdip.HWND) void {
        if (self.backend != .d2d) return; // GDI+ presents through the DC
        self.hwnd = hwnd;
        // A buffer created before attaching is a plain device bitmap; drop
        // it so the next ensureBackBuffer builds the swapchain path.
        if (self.frame_bmp != null) self.destroyBackBuffer();
    }

    pub fn wpg(v: i32) u32 {
        return @intCast(v);
    }

    /// Copy the current front buffer into `dst` (row-major, tightly packed).
    /// A CPU_READ staging bitmap is the only supported way back from a D2D
    /// target bitmap; it is created per call because it must match the target's
    /// size and pixel format.
    pub fn mapFramePixels(self: *Renderer, dst: []u32) !void {
        const ctx = self.dctx orelse return error.NoBackBuffer;
        const bmp = self.frame_bmp orelse return error.NoBackBuffer;
        const wpx: u32 = @intCast(self.back_w);
        const hpx: u32 = @intCast(self.back_h);
        if (self.frame_draw_open) self.endFrameDraw();
        _ = asRenderTarget(ctx).lpVtbl[0].Flush.?(asRenderTarget(ctx), 0, 0);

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
        if (ctx.lpVtbl[0].CreateBitmap.?(ctx, .{ .width = wpx, .height = hpx }, null, 0, &props, &staging) != 0)
            return error.ReadbackFailed;
        defer comRelease(staging);
        const staging_base: *gdip.ID2D1Bitmap = asBase(gdip.ID2D1Bitmap, staging.?);
        if (staging_base.lpVtbl[0].CopyFromBitmap.?(staging_base, null, asBase(gdip.ID2D1Bitmap, bmp), null) != 0)
            return error.ReadbackFailed;

        var mapped = gdip.D2D1_MAPPED_RECT{ .pitch = 0, .bits = null };
        if (staging.?.lpVtbl[0].Map.?(staging, gdip.D2D1_MAP_OPTIONS_READ, &mapped) != 0)
            return error.ReadbackFailed;
        defer _ = staging.?.lpVtbl[0].Unmap.?(staging);

        const row: usize = @intCast(wpx);
        var y: usize = 0;
        while (y < hpx) : (y += 1) {
            const src_row = mapped.bits.? + y * mapped.pitch;
            const src_u32: [*]const u32 = @ptrCast(@alignCast(src_row));
            @memcpy(dst[y * row ..][0..row], src_u32[0..row]);
        }
    }

    /// CPU readback of the D2D frame bitmap via a CPU_READ staging bitmap.
    pub fn readbackPixelsD2d(self: *Renderer, alloc: std.mem.Allocator) ![]u32 {
        const ctx = self.dctx orelse return error.NoBackBuffer;
        const bmp = self.frame_bmp orelse return error.NoBackBuffer;
        const wpx = self.back_w;
        const hpx = self.back_h;
        if (self.frame_draw_open) self.endFrameDraw();
        _ = asRenderTarget(ctx).lpVtbl[0].Flush.?(asRenderTarget(ctx), 0, 0);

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
        if (ctx.lpVtbl[0].CreateBitmap.?(ctx, .{ .width = @intCast(wpx), .height = @intCast(hpx) }, null, 0, &props, &staging) != 0)
            return error.ReadbackFailed;
        defer comRelease(staging);
        const src_base: *gdip.ID2D1Bitmap = asBase(gdip.ID2D1Bitmap, bmp);
        const staging_base: *gdip.ID2D1Bitmap = asBase(gdip.ID2D1Bitmap, staging.?);
        if (staging_base.lpVtbl[0].CopyFromBitmap.?(staging_base, null, src_base, null) != 0)
            return error.ReadbackFailed;

        var mapped = gdip.D2D1_MAPPED_RECT{ .pitch = 0, .bits = null };
        if (staging.?.lpVtbl[0].Map.?(staging, gdip.D2D1_MAP_OPTIONS_READ, &mapped) != 0)
            return error.ReadbackFailed;

        const pixels = try alloc.alloc(u32, @intCast(wpx * hpx));
        errdefer alloc.free(pixels);
        const row: usize = @intCast(wpx);
        var y: usize = 0;
        while (y < hpx) : (y += 1) {
            const src_row = mapped.bits.? + y * mapped.pitch;
            const src_u32: [*]const u32 = @ptrCast(@alignCast(src_row));
            @memcpy(pixels[y * row ..][0..row], src_u32[0..row]);
        }
        _ = staging.?.lpVtbl[0].Unmap.?(staging);
        return pixels;
    }

    /// Upgrade this renderer to the D2D/DWrite backend when available; failure
    /// is non-fatal (it stays on GDI+). Only the *window* renderer may do this:
    /// the palette and notify windows draw into their own memory DCs through
    /// GDI+, which a D2D-backed renderer cannot do (it has no GDI+ Graphics), so
    /// upgrading them paints nothing at all.
    pub fn tryUpgradeToD2d(self: *Renderer) void {
        if (forcedBackend() == .gdip) {
            render.trace("renderer up: backend=gdip (forced)", .{});
            return;
        }
        self.tryInitD2d();
        render.trace("renderer up: backend={s}", .{@tagName(self.backend)});
    }

