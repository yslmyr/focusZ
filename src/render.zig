// Renderer: the drawing abstraction focusZ paints through (like focus's
// modules/Simp + src/draw.jai role). The GDI+ implementation below is the
// first backend; a Direct2D/DirectWrite backend plugs in behind the same
// surface. Backend-agnostic handles:
pub const Brush = *anyopaque; // opaque solid-color brush handle
pub const Strip = *anyopaque; // opaque pre-rendered line strip handle
pub const Backend = enum { gdip, d2d };

const std = @import("std");

pub const gdip = @import("c.zig").w;
const Theme = @import("theme.zig").Theme;
const highlight = @import("highlight.zig");
const token_kind_count = @typeInfo(highlight.TokenKind).@"enum".fields.len;

// focus's default font, embedded into the binary (no external file dependency).
const fira_code_ttf = @embedFile("assets/FiraCode-Retina.ttf");

// Font metrics (focus defaults: Fira Code, 14pt, line height scale 120%).
pub var font_size_pt: f32 = 14.0; // runtime-adjustable (focus Ctrl+Plus/Minus/0)
pub const line_height_scale: f32 = 1.2;

// mingw's gdiplusgpstubs.h declares handles as opaque types:
// typedef void GpGraphics;
// so pointers to them are ?*GpXxx in Zig.

// Text-measurement cache sizing (see Renderer.measure_cache).
const measure_cache_size: usize = 8192; // power of two
const MeasureEntry = struct { hash: u64 = 0, width: f32 = 0 };

// Rendered-line strip cache sizing (see Renderer.strip_cache). Each entry is
// a transparent PARGB bitmap holding one rendered text line; scrolling blits
// cached strips instead of re-running GDI+ DrawString layout (the dominant
// per-frame cost — DrawString does full shaping every call, unlike focus's
// OpenGL glyph atlas). 128 entries ≈ 2 screens of lines.
const strip_cache_size: usize = 512; // power of two; ~54 live strips (27 rows x content+number), direct-mapped wants headroom to keep birthday collisions ~3
const StripEntry = struct { key: u64 = 0, gen: u64 = 0, w: i32 = 0, h: i32 = 0, bmp: ?*gdip.GpBitmap = null };

/// UTF-8 -> UTF-16 into caller buffer; returns code unit count (null-terminated).
pub fn toUtf16(s: []const u8, buf: []u16) usize {
    var len: usize = 0;
    var it = std.unicode.Utf8Iterator{ .bytes = s, .i = 0 };
    while (it.nextCodepoint()) |cp| {
        if (cp < 0x10000) {
            buf[len] = @intCast(cp);
            len += 1;
        } else {
            const v = cp - 0x10000;
            buf[len] = @intCast(0xD800 + (v >> 10));
            buf[len + 1] = @intCast(0xDC00 + (v & 0x3FF));
            len += 2;
        }
        if (len + 2 >= buf.len) break;
    }
    buf[len] = 0;
    return len;
}

// ---- process-wide DWrite/D2D singletons ----
// Factory creation loads the COM DLLs (the slow part), so it happens once
// per process; renderers (one per window / test) own their own device chain.

var dw_factory: ?*gdip.IDWriteFactory = null;
var dw_factory2: ?*gdip.IDWriteFactory2 = null; // CreateFontFallbackBuilder
var dw_factory3: ?*gdip.IDWriteFactory3 = null;
var dw_factory5: ?*gdip.IDWriteFactory5 = null;
var d2d_factory1: ?*gdip.ID2D1Factory1 = null;
var mem_loader: ?*gdip.IDWriteInMemoryFontFileLoader = null;
var dwrite_font_collection: ?*gdip.IDWriteFontCollection1 = null;
var dw_fallback: ?*gdip.IDWriteFontFallback = null; // CJK/emoji chain for the embedded family
var dwrite_family: [64:0]u16 = @splat(0); // family name of the embedded font

// ---- IID constants MinGW leaves undefined ----
// DEFINE_GUID in the headers declares these as extern symbols, but mingw's
// libdwrite.a does not export them (libd2d1.a does export its own — those
// still come from the header). Defining the four dwrite GUIDs here keeps the
// link self-contained; the values are fixed by the Windows SDK headers.
fn guid(
    d1: u32,
    d2: u16,
    d3: u16,
    comptime d4: [8]u8,
) gdip.IID {
    var g: gdip.IID = .{
        .Data1 = d1,
        .Data2 = d2,
        .Data3 = d3,
        .Data4 = @splat(0),
    };
    g.Data4 = d4;
    return g;
}

const iid_id_write_factory: gdip.IID = guid(0xb859ee5a, 0xd838, 0x4b5b, .{ 0xa2, 0xe8, 0x1a, 0xdc, 0x7d, 0x93, 0xdb, 0x48 });
const iid_id_write_factory2: gdip.IID = guid(0x0439fc60, 0xca44, 0x4994, .{ 0x8d, 0xee, 0x3a, 0x9a, 0xf7, 0xb7, 0x32, 0xec });
const iid_id_write_factory3: gdip.IID = guid(0x9a1b41c3, 0xd3bb, 0x466a, .{ 0x87, 0xfc, 0xfe, 0x67, 0x55, 0x6a, 0x3b, 0x65 });
const iid_id_write_factory5: gdip.IID = guid(0x958db99a, 0xbe2a, 0x4f09, .{ 0xaf, 0x7d, 0x65, 0x18, 0x98, 0x03, 0xd1, 0xd3 });
const iid_id_write_text_format1: gdip.IID = guid(0x5f174b49, 0x0d8b, 0x4cfb, .{ 0x8b, 0xca, 0xf1, 0xcc, 0xe9, 0xd0, 0x6c, 0x67 });
const iid_id_write_font_fallback_builder: gdip.IID = guid(0xfd882d06, 0x8aba, 0x4fb8, .{ 0xb8, 0x49, 0x8b, 0xe8, 0xb7, 0x3e, 0x14, 0xde });
const iid_id_write_font_set_builder1: gdip.IID = guid(0x3ff7715f, 0x3cdc, 0x4dc6, .{ 0x9b, 0x72, 0xec, 0x56, 0x21, 0xdc, 0xca, 0xfd });

// winerror.h defines these via the _HRESULT_TYPEDEF_ macro, which cImport
// cannot evaluate; the values are fixed by the SDK.
const d2derr_recreate_target: c_long = @bitCast(@as(u32, 0x8899000C));

fn comQueryInterface(from: anytype, iid: *const gdip.IID, comptime To: type) ?*To {
    const unk: *gdip.IUnknown = @ptrCast(from);
    var r: ?*To = null;
    const hr = unk.lpVtbl[0].QueryInterface.?(unk, iid, @ptrCast(&r));
    if (hr != 0) return null;
    return r;
}

fn comRelease(x: anytype) void {
    const unk: *gdip.IUnknown = @ptrCast(@alignCast(x));
    _ = unk.lpVtbl[0].Release.?(unk);
}

/// The base-interface view of a derived COM object: the C headers give
/// derived vtbls a `Base` field rather than flattened methods, so every
/// inherited call goes through an explicit up-cast.
fn asBase(comptime T: type, x: anytype) *T {
    return @ptrCast(@alignCast(x));
}

/// Brush handles are opaque (*anyopaque, alignment 1); D2D brush parameters
/// need the real COM pointer type.
fn asBrush(b: ?Brush) *gdip.ID2D1Brush {
    return @ptrCast(@alignCast(b));
}

/// The D2D C headers give derived interfaces ONLY their new methods; base
/// render-target calls go through a base-typed view of the same object
/// (the vtbl memory starts with the base methods).
fn asRenderTarget(ctx: anytype) *gdip.ID2D1RenderTarget {
    return @ptrCast(ctx);
}

/// One-time DWrite + D2D factory init; false when anything is unavailable
/// (caller stays on the GDI+ backend).
fn ensureGraphicsGlobals() bool {
    if (dwrite_font_collection != null and d2d_factory1 != null) return true;

    if (dw_factory == null) {
        var f: ?*gdip.IDWriteFactory = null;
        if (gdip.DWriteCreateFactory(gdip.DWRITE_FACTORY_TYPE_SHARED, &iid_id_write_factory, @ptrCast(&f)) != 0) return false;
        dw_factory = f;
        dw_factory2 = comQueryInterface(f.?, &iid_id_write_factory2, gdip.IDWriteFactory2);
        dw_factory3 = comQueryInterface(f.?, &iid_id_write_factory3, gdip.IDWriteFactory3);
        dw_factory5 = comQueryInterface(f.?, &iid_id_write_factory5, gdip.IDWriteFactory5);
        if (dw_factory3 == null or dw_factory5 == null) return false;
    }

    if (d2d_factory1 == null) {
        var base: ?*gdip.ID2D1Factory = null;
        if (gdip.D2D1CreateFactory(gdip.D2D1_FACTORY_TYPE_SINGLE_THREADED, &gdip.IID_ID2D1Factory, null, @ptrCast(&base)) != 0) return false;
        d2d_factory1 = comQueryInterface(base.?, &gdip.IID_ID2D1Factory1, gdip.ID2D1Factory1);
        if (d2d_factory1 == null) return false;
    }

    if (mem_loader == null) {
        // Load the embedded Fira Code TTF through the in-memory loader and
        // expose it as a custom font collection (focus compiles the font in
        // too; DWrite needs no on-disk font file this way).
        var loader: ?*gdip.IDWriteInMemoryFontFileLoader = null;
        if (dw_factory5.?.lpVtbl[0].CreateInMemoryFontFileLoader.?(dw_factory5.?, &loader) != 0) return false;
        mem_loader = loader;
        if (dw_factory.?.lpVtbl[0].RegisterFontFileLoader.?(dw_factory.?, @ptrCast(loader)) != 0) return false;

        var file: ?*gdip.IDWriteFontFile = null;
        // owner == null: DWrite keeps its own reference to @embedFile data,
        // which lives for the whole process (dwrite_3.h contract).
        if (loader.?.lpVtbl[0].CreateInMemoryFontFileReference.?(loader.?, dw_factory.?, fira_code_ttf.ptr, @intCast(fira_code_ttf.len), null, &file) != 0) return false;

        var builder: ?*gdip.IDWriteFontSetBuilder = null;
        if (dw_factory3.?.lpVtbl[0].CreateFontSetBuilder.?(dw_factory3.?, &builder) != 0) return false;
        const builder1 = comQueryInterface(builder.?, &iid_id_write_font_set_builder1, gdip.IDWriteFontSetBuilder1) orelse return false;
        if (builder1.lpVtbl[0].AddFontFile.?(builder1, file) != 0) return false;

        var set: ?*gdip.IDWriteFontSet = null;
        if (builder.?.lpVtbl[0].CreateFontSet.?(builder.?, &set) != 0) return false;

        var coll: ?*gdip.IDWriteFontCollection1 = null;
        if (dw_factory3.?.lpVtbl[0].CreateFontCollectionFromFontSet.?(dw_factory3.?, set, &coll) != 0) return false;
        dwrite_font_collection = coll;

        // Find the family the collection actually registered (Fira Code's
        // RIBBI family for the Retina weight is "Fira Code Retina").
        const candidates = [_][]const u8{ "Fira Code Retina", "Fira Code", "Consolas" };
        for (candidates) |name| {
            var wname: [64:0]u16 = @splat(0);
            const n = std.unicode.utf8ToUtf16Le(wname[0..], name) catch continue;
            wname[n] = 0;
            var idx: u32 = 0;
            var exists: gdip.BOOL = 0;
            if (coll.?.lpVtbl[0].FindFamilyName.?(coll.?, wname[0..n].ptr, &idx, &exists) == 0 and exists != 0) {
                dwrite_family = wname;
                break;
            }
        }
        if (dwrite_family[0] == 0) return false;

        // The embedded collection covers Latin/code only; build the fallback
        // chain so CJK and emoji render through system fonts instead of tofu
        // (the gap the c9 migration promised DWrite would close).
        if (dw_fallback == null) buildFontFallback();
    }
    return true;
}

/// Fallback mappings for the embedded family. Targets resolve in the SYSTEM
/// collection (AddMapping collection = null), so the custom collection stays
/// embedded-font-only; each target list is tried in order, covering locale
/// differences (YaHei is an optional feature on non-zh Windows, where the
/// Japanese/Korean system fonts step in).
fn buildFontFallback() void {
    const fb2 = dw_factory2 orelse return;
    var builder: ?*gdip.IDWriteFontFallbackBuilder = null;
    if (fb2.lpVtbl[0].CreateFontFallbackBuilder.?(fb2, &builder) != 0) return;
    defer comRelease(builder.?);
    const b = builder.?;

    const emoji_ranges = [_]gdip.DWRITE_UNICODE_RANGE{
        .{ .first = 0x1F000, .last = 0x1FBFF }, // supplementary emoji/symbol blocks
        .{ .first = 0x2600, .last = 0x27BF }, // misc symbols + dingbats
        .{ .first = 0x2B00, .last = 0x2BFF }, // misc symbols and arrows
        .{ .first = 0xFE00, .last = 0xFE0F }, // variation selectors (emoji presentation)
    };
    const emoji_targets = [_][*c]const u16{
        std.unicode.utf8ToUtf16LeStringLiteral("Segoe UI Emoji"),
    };
    const cjk_ranges = [_]gdip.DWRITE_UNICODE_RANGE{
        .{ .first = 0x2E80, .last = 0x2FDF }, // CJK radicals, Kangxi
        .{ .first = 0x3000, .last = 0x30FF }, // CJK punctuation + kana
        .{ .first = 0x3100, .last = 0x312F }, // Bopomofo
        .{ .first = 0x31A0, .last = 0x31EF }, // Bopomofo ext + CJK strokes
        .{ .first = 0x3200, .last = 0x9FFF }, // enclosed CJK + unified ideographs
        .{ .first = 0xF900, .last = 0xFAFF }, // compat ideographs
        .{ .first = 0xFE10, .last = 0xFE4F }, // vertical + CJK compat forms
        .{ .first = 0xFF00, .last = 0xFFEF }, // fullwidth forms
        .{ .first = 0x20000, .last = 0x2FA1F }, // supplement
        .{ .first = 0x30000, .last = 0x3134F }, // ext G+
    };
    const cjk_targets = [_][*c]const u16{
        std.unicode.utf8ToUtf16LeStringLiteral("Microsoft YaHei"),
        std.unicode.utf8ToUtf16LeStringLiteral("Microsoft YaHei UI"),
        std.unicode.utf8ToUtf16LeStringLiteral("Noto Sans CJK SC"),
        std.unicode.utf8ToUtf16LeStringLiteral("SimSun"),
        std.unicode.utf8ToUtf16LeStringLiteral("Yu Gothic UI"),
        std.unicode.utf8ToUtf16LeStringLiteral("Malgun Gothic"),
    };
    const any_ranges = [_]gdip.DWRITE_UNICODE_RANGE{.{ .first = 0, .last = 0x10FFFF }};
    const any_targets = [_][*c]const u16{
        std.unicode.utf8ToUtf16LeStringLiteral("Segoe UI Symbol"),
        std.unicode.utf8ToUtf16LeStringLiteral("Segoe UI"),
    };
    const locale = std.unicode.utf8ToUtf16LeStringLiteral("en-US");

    // Order matters: MapCharacters walks the mappings and the first whose
    // target covers the character wins, so the narrow emoji/CJK entries
    // must come before the catch-all.
    _ = b.lpVtbl[0].AddMapping.?(b, @ptrCast(@constCast(&emoji_ranges)), emoji_ranges.len, @ptrCast(@constCast(&emoji_targets)), emoji_targets.len, null, locale.ptr, dwrite_family[0..].ptr, 1.0);
    _ = b.lpVtbl[0].AddMapping.?(b, @ptrCast(@constCast(&cjk_ranges)), cjk_ranges.len, @ptrCast(@constCast(&cjk_targets)), cjk_targets.len, null, locale.ptr, dwrite_family[0..].ptr, 1.0);
    _ = b.lpVtbl[0].AddMapping.?(b, @ptrCast(@constCast(&any_ranges)), any_ranges.len, @ptrCast(@constCast(&any_targets)), any_targets.len, null, locale.ptr, dwrite_family[0..].ptr, 1.0);

    var fb: ?*gdip.IDWriteFontFallback = null;
    if (b.lpVtbl[0].CreateFontFallback.?(b, &fb) == 0) dw_fallback = fb;
}

// ---- fallback probe (test hook) ----

/// MapCharacters needs an IDWriteTextAnalysisSource; this is a minimal one
/// over a fixed UTF-16 buffer (the probe only reads text + locale from it).
/// Signatures mirror the C vtable exactly ([*c] pointers, c_ushort WCHAR,
/// c_long HRESULT, callconv(.c) = STDMETHODCALLTYPE on x64).
const ProbeSource = struct {
    lpVtbl: *const gdip.IDWriteTextAnalysisSourceVtbl,
    text: []const u16,

    fn from(this: [*c]gdip.IDWriteTextAnalysisSource) *ProbeSource {
        return @ptrCast(@alignCast(this));
    }

    fn queryInterface(this: [*c]gdip.IDWriteTextAnalysisSource, riid: [*c]const gdip.IID, ppv: [*c]?*anyopaque) callconv(.c) c_long {
        _ = this;
        _ = riid;
        if (ppv != null) ppv.* = null;
        return @bitCast(@as(u32, 0x80004002)); // E_NOINTERFACE
    }
    fn addRef(this: [*c]gdip.IDWriteTextAnalysisSource) callconv(.c) gdip.ULONG {
        _ = this;
        return 1;
    }
    fn release(this: [*c]gdip.IDWriteTextAnalysisSource) callconv(.c) gdip.ULONG {
        _ = this;
        return 1;
    }
    fn getTextAtPosition(this: [*c]gdip.IDWriteTextAnalysisSource, position: gdip.UINT32, text: [*c][*c]const gdip.WCHAR, text_len: [*c]gdip.UINT32) callconv(.c) gdip.HRESULT {
        const s = from(this);
        if (position > s.text.len) {
            if (text != null) text.* = null;
            if (text_len != null) text_len.* = 0;
            return 0;
        }
        if (text != null) text.* = @ptrCast(s.text.ptr + position);
        if (text_len != null) text_len.* = @intCast(s.text.len - position);
        return 0;
    }
    fn getTextBeforePosition(this: [*c]gdip.IDWriteTextAnalysisSource, position: gdip.UINT32, text: [*c][*c]const gdip.WCHAR, text_len: [*c]gdip.UINT32) callconv(.c) gdip.HRESULT {
        const s = from(this);
        const upto: u32 = @intCast(@min(position, s.text.len));
        if (upto == 0) {
            if (text != null) text.* = null;
            if (text_len != null) text_len.* = 0;
            return 0;
        }
        if (text != null) text.* = @ptrCast(s.text.ptr);
        if (text_len != null) text_len.* = upto;
        return 0;
    }
    fn getParagraphReadingDirection(this: [*c]gdip.IDWriteTextAnalysisSource) callconv(.c) c_uint {
        _ = this;
        return 0; // DWRITE_READING_DIRECTION_LEFT_TO_RIGHT
    }
    fn getLocaleName(this: [*c]gdip.IDWriteTextAnalysisSource, position: gdip.UINT32, text_len: [*c]gdip.UINT32, locale: [*c][*c]const gdip.WCHAR) callconv(.c) gdip.HRESULT {
        const s = from(this);
        _ = position;
        if (locale != null) locale.* = @ptrCast(std.unicode.utf8ToUtf16LeStringLiteral("en-US"));
        if (text_len != null) text_len.* = @intCast(s.text.len);
        return 0;
    }
    fn getNumberSubstitution(this: [*c]gdip.IDWriteTextAnalysisSource, position: gdip.UINT32, text_len: [*c]gdip.UINT32, substitution: [*c][*c]gdip.IDWriteNumberSubstitution) callconv(.c) gdip.HRESULT {
        const s = from(this);
        _ = position;
        if (substitution != null) substitution.* = null;
        if (text_len != null) text_len.* = @intCast(s.text.len);
        return 0;
    }

    const vtbl = gdip.IDWriteTextAnalysisSourceVtbl{
        .QueryInterface = &queryInterface,
        .AddRef = &addRef,
        .Release = &release,
        .GetTextAtPosition = &getTextAtPosition,
        .GetTextBeforePosition = &getTextBeforePosition,
        .GetParagraphReadingDirection = &getParagraphReadingDirection,
        .GetLocaleName = &getLocaleName,
        .GetNumberSubstitution = &getNumberSubstitution,
    };
};

/// True when the embedded base family itself covers `cp`.
fn baseFontHasCharacter(cp: u21) bool {
    const coll = dwrite_font_collection orelse return false;
    var idx: u32 = 0;
    var exists: gdip.BOOL = 0;
    if (coll.lpVtbl[0].FindFamilyName.?(coll, dwrite_family[0..].ptr, &idx, &exists) != 0 or exists == 0) return false;
    var family: ?*gdip.IDWriteFontFamily = null;
    if (coll.lpVtbl[0].GetFontFamily.?(coll, idx, &family) != 0) return false;
    defer comRelease(family.?);
    var font: ?*gdip.IDWriteFont = null;
    if (family.?.lpVtbl[0].GetFirstMatchingFont.?(family.?, gdip.DWRITE_FONT_WEIGHT_NORMAL, gdip.DWRITE_FONT_STRETCH_NORMAL, gdip.DWRITE_FONT_STYLE_NORMAL, &font) != 0) return false;
    defer comRelease(font.?);
    var has: gdip.BOOL = 0;
    if (font.?.lpVtbl[0].HasCharacter.?(font.?, cp, &has) != 0) return false;
    return has != 0;
}

/// True when the DWrite fallback chain resolves `cp` to a real glyph: a
/// mapped font exists and it contains the character. Mirrors what the text
/// analyzer does: characters the embedded font already covers never reach
/// the fallback (MapCharacters itself would map them via the catch-all);
/// CJK/emoji must map to a system font that has them.
pub fn fallbackGlyphAvailable(cp: u21) bool {
    if (baseFontHasCharacter(cp)) return false;
    const fb = dw_fallback orelse return false;
    var units: [2]u16 = undefined;
    var nlen: u32 = 0;
    if (cp < 0x10000) {
        units[0] = @intCast(cp);
        nlen = 1;
    } else {
        const v = cp - 0x10000;
        units[0] = @intCast(0xD800 + (v >> 10));
        units[1] = @intCast(0xDC00 + (v & 0x3FF));
        nlen = 2;
    }
    var probe = ProbeSource{ .lpVtbl = &ProbeSource.vtbl, .text = units[0..nlen] };
    var mapped: ?*gdip.IDWriteFont = null;
    var mapped_len: u32 = 0;
    var scale: f32 = 1.0;
    const hr = fb.lpVtbl[0].MapCharacters.?(
        fb,
        @ptrCast(&probe),
        0,
        nlen,
        @ptrCast(dwrite_font_collection),
        dwrite_family[0..].ptr,
        gdip.DWRITE_FONT_WEIGHT_NORMAL,
        gdip.DWRITE_FONT_STYLE_NORMAL,
        gdip.DWRITE_FONT_STRETCH_NORMAL,
        &mapped_len,
        &mapped,
        &scale,
    );
    if (hr != 0) return false;
    defer if (mapped) |f| comRelease(f);
    const font = mapped orelse return false;
    var has: gdip.BOOL = 0;
    if (font.lpVtbl[0].HasCharacter.?(font, cp, &has) != 0) return false;
    return has != 0;
}

/// ARGB (0xAARRGGBB) -> D2D color.
fn argbToColorF(argb: u32) gdip.D2D1_COLOR_F {
    return .{
        .r = @as(f32, @floatFromInt((argb >> 16) & 0xFF)) / 255.0,
        .g = @as(f32, @floatFromInt((argb >> 8) & 0xFF)) / 255.0,
        .b = @as(f32, @floatFromInt(argb & 0xFF)) / 255.0,
        .a = @as(f32, @floatFromInt((argb >> 24) & 0xFF)) / 255.0,
    };
}

/// Physical desktop DPI via GetDeviceCaps (shared by both backends' font
/// sizing: DWrite formats take pixel sizes, GDI+ fonts take px at UnitPixel).
fn desktopDpi() f32 {
    const dc = gdip.GetDC(null);
    if (dc == null) return 96.0;
    const d = gdip.GetDeviceCaps(dc, gdip.LOGPIXELSY);
    _ = gdip.ReleaseDC(null, dc);
    return @floatFromInt(d);
}

/// FOCUSZ_BACKEND=gdip|d2d pins the backend (parity checks and bisecting a
/// rendering regression); unset/unknown means "try D2D, fall back to GDI+".
pub fn forcedBackend() ?Backend {
    var buf: [16]u16 = @splat(0);
    const n = gdip.GetEnvironmentVariableW(std.unicode.utf8ToUtf16LeStringLiteral("FOCUSZ_BACKEND"), &buf, buf.len);
    if (n == 0 or n >= buf.len) return null;
    if (std.mem.eql(u16, buf[0..n], std.unicode.utf8ToUtf16LeStringLiteral("gdip"))) return .gdip;
    if (std.mem.eql(u16, buf[0..n], std.unicode.utf8ToUtf16LeStringLiteral("d2d"))) return .d2d;
    return null;
}

// Opt-in diagnostics: FOCUSZ_TRACE=<path> appends one line per rendering step
// to that file. A file (rather than std.debug.print) is used because the app is
// a GUI-subsystem binary with no console, and stdout/stderr are not reliably
// collectable from a packaged or under-a-runner process.
var trace_handle: gdip.HANDLE = null;
var trace_checked: bool = false;
fn traceFile() gdip.HANDLE {
    if (!trace_checked) {
        trace_checked = true;
        var wbuf: [512]u16 = @splat(0);
        const n = gdip.GetEnvironmentVariableW(std.unicode.utf8ToUtf16LeStringLiteral("FOCUSZ_TRACE"), &wbuf, wbuf.len);
        if (n == 0 or n >= wbuf.len) return null;
        trace_handle = gdip.CreateFileW(
            &wbuf,
            gdip.GENERIC_WRITE,
            gdip.FILE_SHARE_READ | gdip.FILE_SHARE_WRITE,
            null,
            gdip.OPEN_ALWAYS,
            gdip.FILE_ATTRIBUTE_NORMAL,
            null,
        );
    }
    return trace_handle;
}

pub fn trace(comptime fmt: []const u8, args: anytype) void {
    const h = traceFile() orelse return;
    var buf: [1024]u8 = undefined;
    const line = std.fmt.bufPrint(&buf, fmt ++ "\r\n", args) catch return;
    _ = gdip.SetFilePointer(h, 0, null, gdip.FILE_END);
    var written: gdip.DWORD = 0;
    _ = gdip.WriteFile(h, line.ptr, @intCast(line.len), &written, null);
}

pub const Renderer = struct {
    token: usize = 0,
    backend: Backend = .gdip,
    graphics: ?*gdip.GpGraphics = null, // draw context (per-paint, memory DC)
    measure_graphics: ?*gdip.GpGraphics = null, // measure context (long-lived, window DC)
    font: ?*gdip.GpFont = null,
    string_format: ?*gdip.GpStringFormat = null, // GenericTypographic
    font_collection: ?*gdip.GpFontCollection = null, // private collection holding Fira Code
    line_height: f32 = 0, // computed from font metrics * scale
    dpi_scale: f32 = 1.0, // physical_dpi / 96 (layout scaling factor)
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

    text_format: ?*gdip.IDWriteTextFormat = null,
    dw_baseline: f32 = 0, // DWrite line baseline (px) for draw positioning
    dw_line_h: f32 = 0, // raw DWrite line height (px)
    strip_bmp_d2d: ?*gdip.ID2D1Bitmap1 = null, // strip being rendered
    // Device-loss recovery (TDR / driver upgrade): makeResources records the
    // last theme + family here so a rebuilt device chain can restore the
    // brush set without App cooperation.
    last_theme: Theme = .{},
    last_family: [64:0]u16 = @splat(0),
    d2d_device_lost: bool = false,
    d2d_recover_failures: u8 = 0, // consecutive failed recoveries
    // Reused CPU buffer for D2D presentation (see present).
    present_alloc: std.mem.Allocator = std.heap.page_allocator,
    present_pixels: []u32 = &.{},

    // Direct-mapped hash->width cache for text measurement (FNV-1a over the
    // UTF-16 units). Widths depend only on (font, format), which are fixed
    // between makeResources calls; each frame measures the same tokens, line
    // numbers and prefixes over and over, and GDI+ MeasureString is about
    // half of the per-frame text cost. 64-bit collisions are negligible.
    measure_cache: [measure_cache_size]MeasureEntry = @splat(.{}),

    // Rendered-line strips: key = FNV-1a of the line bytes (line numbers and
    // wrap segments use their own key spaces); gen invalidates everything on
    // edits without freeing — bitmaps are released lazily on slot reuse.
    strip_cache: [strip_cache_size]StripEntry = @splat(.{}),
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
        self.strips_created_this_frame = 0;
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

    /// Drop the D2D device chain and go back to the GDI+ backend. Used when a
    /// renderer turns out to be needed for external-DC drawing (see
    /// createForHdc); the app's main renderer never takes this path.
    fn revertToGdip(self: *Renderer) void {
        self.destroyBackBuffer();
        for (&self.strip_cache) |*e| {
            if (e.bmp) |b| self.releaseStrip(b);
            e.* = .{};
        }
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

    fn endFrameDraw(self: *Renderer) void {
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
            trace("endFrameDraw: D2DERR_RECREATE_TARGET", .{});
        }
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
                if (was_open) _ = self.beginBackFrame() catch {};
                return; // keep the old pixels: a failed shift only costs one full repaint
            }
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
    pub fn present(self: *Renderer, dst: gdip.HDC, wpx: i32, hpx: i32) bool {
        if (self.backend == .d2d) {
            if (self.frame_draw_open) self.endFrameDraw();
            // Windowed GPU present: one CopyResource carries the canvas
            // into the back buffer and Present flips. The old CPU path
            // (full-frame GPU->CPU readback + SetDIBitsToDevice, 11MB per
            // frame at 2000x1400) remains only for headless renderers —
            // ID2D1GdiInteropRenderTarget::GetDC corrupts the device
            // context, so it is not an option here either way.
            if (self.swapchain != null) {
                if (!self.d2d_device_lost and self.presentSwapchain()) {
                    self.d2d_recover_failures = 0;
                    return true;
                }
                return self.recoverDeviceLost();
            }
            if (self.d2d_device_lost)
                return self.recoverDeviceLost();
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
        if (self.back_dc == null) return true;
        _ = gdip.BitBlt(dst, 0, 0, wpx, hpx, self.back_dc, 0, 0, gdip.SRCCOPY);
        return true;
    }

    /// CopyResource canvas -> back buffer, then flip. Every failure means
    /// the device chain is gone (DXGI_ERROR_DEVICE_REMOVED/RESET) or
    /// unsalvageable; the caller rebuilds.
    fn presentSwapchain(self: *Renderer) bool {
        const sc = self.swapchain orelse return false;
        const d3d = self.d3d_ctx orelse return false;
        const canvas = self.canvas_tex orelse return false;
        var back: ?*gdip.ID3D11Texture2D = null;
        if (sc.lpVtbl[0].GetBuffer.?(sc, 0, &gdip.IID_ID3D11Texture2D, @ptrCast(&back)) != 0) return false;
        defer comRelease(back.?);
        d3d.lpVtbl[0].CopyResource.?(d3d, @ptrCast(back.?), @ptrCast(canvas));
        return sc.lpVtbl[0].Present.?(sc, 1, 0) == 0;
    }

    /// Release every device-dependent resource (bitmap targets, brushes'
    /// device, strips, swapchain). Factory-level state (DWrite factory,
    /// font collection, fallback chain) survives.
    fn releaseDeviceChain(self: *Renderer) void {
        if (self.frame_draw_open) self.endFrameDraw();
        if (self.strip_bmp_d2d) |b| {
            if (self.strip_ctx) |sctx| _ = asRenderTarget(sctx).lpVtbl[0].EndDraw.?(asRenderTarget(sctx), null, null);
            comRelease(b);
            self.strip_bmp_d2d = null;
        }
        self.destroyBackBuffer();
        for (&self.strip_cache) |*e| {
            if (e.bmp) |s| self.releaseStrip(s);
            e.* = .{};
        }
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
    fn recoverDeviceLost(self: *Renderer) bool {
        self.d2d_device_lost = false;
        self.d2d_recover_failures += 1;
        const give_up = self.d2d_recover_failures >= 3;
        trace("d2d device lost: rebuilding the device chain (attempt {d})", .{self.d2d_recover_failures});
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
        if (!ok) trace("d2d recovery failed: renderer has no back buffer", .{});
        return ok;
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

    /// Try to bring up the D2D device chain. On any failure the renderer
    /// stays on the GDI+ backend (callers treat this as advisory).
    pub fn tryInitD2d(self: *Renderer) void {
        if (!ensureGraphicsGlobals()) {
            trace("d2d unavailable: DWrite/D2D factories or the embedded font collection failed", .{});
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
        if (d2d_factory1.?.lpVtbl[0].CreateDevice.?(d2d_factory1.?, @ptrCast(dxgi), &d2d_dev) != 0) return;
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
    fn resizeFrameBitmap(self: *Renderer, bw: i32, bh: i32) bool {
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
    fn resizeSwapchain(self: *Renderer, bw: i32, bh: i32) bool {
        const ctx = self.dctx orelse return false;
        if (self.swapchain) |sc| {
            // All back-buffer references are released by now (present
            // fetches the back buffer transiently), so ResizeBuffers is
            // legal. DXGI_FORMAT_UNKNOWN keeps the original format.
            if (sc.lpVtbl[0].ResizeBuffers.?(sc, 0, @intCast(bw), @intCast(bh), gdip.DXGI_FORMAT_UNKNOWN, 0) != 0) {
                trace("ResizeBuffers failed: recreating the swapchain", .{});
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
                trace("swapchain factory chain failed", .{});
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
                trace("CreateSwapChainForHwnd failed", .{});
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
            trace("canvas CreateTexture2D failed", .{});
            return false;
        }
        self.canvas_tex = tex;
        const surface: ?*gdip.IDXGISurface = comQueryInterface(tex.?, &gdip.IID_IDXGISurface, gdip.IDXGISurface) orelse {
            trace("canvas QI IDXGISurface failed", .{});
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
            trace("CreateBitmapFromDxgiSurface failed: hr=0x{x:0>8}", .{@as(u32, @bitCast(bhr))});
            return false;
        }
        self.frame_bmp = bmp;
        return self.resizeDeviceBitmaps(bw, bh); // creates aux, sets back_w/h
    }

    /// Headless path (tests): two plain device bitmaps, one target + one
    /// shift scratch. Also used by the swapchain path to allocate aux.
    fn resizeDeviceBitmaps(self: *Renderer, bw: i32, bh: i32) bool {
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

    fn wpg(v: i32) u32 {
        return @intCast(v);
    }

    /// Copy the current front buffer into `dst` (row-major, tightly packed).
    /// A CPU_READ staging bitmap is the only supported way back from a D2D
    /// target bitmap; it is created per call because it must match the target's
    /// size and pixel format.
    fn mapFramePixels(self: *Renderer, dst: []u32) !void {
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
    fn readbackPixelsD2d(self: *Renderer, alloc: std.mem.Allocator) ![]u32 {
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
    /// once costs more than it saves; the cache warms up as scrolling slows.
    pub fn stripBudgetLeft(self: *Renderer) bool {
        return self.strips_created_this_frame < 8;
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

    /// Upgrade this renderer to the D2D/DWrite backend when available; failure
    /// is non-fatal (it stays on GDI+). Only the *window* renderer may do this:
    /// the palette and notify windows draw into their own memory DCs through
    /// GDI+, which a D2D-backed renderer cannot do (it has no GDI+ Graphics), so
    /// upgrading them paints nothing at all.
    pub fn tryUpgradeToD2d(self: *Renderer) void {
        if (forcedBackend() == .gdip) {
            trace("renderer up: backend=gdip (forced)", .{});
            return;
        }
        self.tryInitD2d();
        trace("renderer up: backend={s}", .{@tagName(self.backend)});
    }

    /// Delete the font, string format, font collection and every brush.
    /// makeResources calls this before recreating them: live theme preview
    /// re-runs makeResources on every arrow key, so not releasing first would
    /// leak a GpFont + GpStringFormat + GpFontCollection + ~18 brushes per
    /// keystroke (and the old code overwrote the pointers silently).
    fn releaseResources(self: *Renderer) void {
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
        }) |p| {
            if (p.*) |b| self.releaseBrush(b);
            p.* = null;
        }
        for (&self.token_brushes) |*b| {
            if (b.*) |x| self.releaseBrush(x);
            b.* = null;
        }
        if (self.backend == .d2d) {
            if (self.text_format) |f| comRelease(f);
            self.text_format = null;
        }
        if (self.font) |ft| _ = gdip.GdipDeleteFont(ft);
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
        self.releaseResources();
        self.destroyBackBuffer();
        for (&self.strip_cache) |*e| {
            if (e.bmp) |b| self.releaseStrip(b);
            e.* = .{};
        }
        if (self.backend == .d2d) {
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
            self.backend = .gdip;
        }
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
        @memcpy(self.last_family[0..fam_len], fallback_family[0..fam_len]);

        const dpi = desktopDpi();
        // Physical pixel font size: UnitPixel makes the font size independent
        // of the DC's DPI attribute (CreateCompatibleDC defaults to 96dpi,
        // the window DC is 192dpi — UnitPoint would render at two different
        // physical sizes between draw and measure contexts).
        const font_size_px = font_size_pt * dpi / 72.0;
        self.dpi_scale = dpi / 96.0;

        if (self.backend == .d2d) {
            if (self.makeDWriteFormat(font_size_px)) |_| {
                self.measure_cache = @splat(.{});
                self.invalidateStrips();
                self.createBrushes(theme);
                return;
            } else |_| {
                // No usable DWrite text pipeline: drop to GDI+ for good.
                self.backend = .gdip;
            }
        }

        // GenericTypographic: no internal leading, tight metrics like focus.
        var typo_fmt: ?*gdip.GpStringFormat = null;
        if (gdip.GdipStringFormatGetGenericTypographic(&typo_fmt) != gdip.Ok)
            return error.GdiplusFailed;
        // Clone it so we can add MeasureTrailingSpaces WITHOUT mutating the
        // process-wide shared format. GDI+ ignores trailing whitespace when
        // measuring by default, which misplaced the caret after spaces/tabs.
        var fmt: ?*gdip.GpStringFormat = null;
        if (gdip.GdipCloneStringFormat(typo_fmt, &fmt) != gdip.Ok)
            return error.GdiplusFailed;
        _ = gdip.GdipSetStringFormatFlags(fmt, gdip.StringFormatFlagsMeasureTrailingSpaces);

        // Private collection with the embedded Fira Code TTF.
        var collection: ?*gdip.GpFontCollection = null;
        if (gdip.GdipNewPrivateFontCollection(&collection) != gdip.Ok)
            return error.GdiplusFailed;
        if (gdip.GdipPrivateAddMemoryFont(collection, @ptrCast(&fira_code_ttf), @intCast(fira_code_ttf.len)) != gdip.Ok)
            return error.GdiplusFailed;

        // Family: "Fira Code" from the private collection; fallback to system font.
        var family: ?*gdip.GpFontFamily = null;
        var fira_name_buf: [64:0]u16 = @splat(0);
        const fn_len = try std.unicode.utf8ToUtf16Le(fira_name_buf[0..], "Fira Code");
        fira_name_buf[fn_len] = 0;
        if (gdip.GdipCreateFontFamilyFromName(@ptrCast(&fira_name_buf), collection, &family) != gdip.Ok) {
            if (gdip.GdipCreateFontFamilyFromName(fallback_family, null, &family) != gdip.Ok)
                return error.GdiplusFailed;
        }

        if (gdip.GdipCreateFont(family, font_size_px, gdip.FontStyleRegular, gdip.UnitPixel, &self.font) != gdip.Ok)
            return error.GdiplusFailed;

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
        if (family) |fam| _ = gdip.GdipDeleteFontFamily(fam);

        const asc_desc: f32 = @as(f32, @floatFromInt(ascent)) + @as(f32, @floatFromInt(descent));
        const em_f: f32 = @floatFromInt(em);
        self.line_height = (asc_desc / em_f) * font_size_px * line_height_scale;

        self.string_format = fmt;
        self.font_collection = collection;
        // New font/format: all cached widths and rendered strips are stale.
        self.measure_cache = @splat(.{});
        self.invalidateStrips();

        self.createBrushes(theme);
    }

    /// DWrite text format + line metrics for the d2d backend.
    fn makeDWriteFormat(self: *Renderer, font_size_px: f32) !void {
        const locale = std.unicode.utf8ToUtf16LeStringLiteral("en-US");
        var format: ?*gdip.IDWriteTextFormat = null;
        if (dw_factory.?.lpVtbl[0].CreateTextFormat.?(
            dw_factory.?,
            dwrite_family[0..].ptr,
            @ptrCast(dwrite_font_collection),
            gdip.DWRITE_FONT_WEIGHT_NORMAL,
            gdip.DWRITE_FONT_STYLE_NORMAL,
            gdip.DWRITE_FONT_STRETCH_NORMAL,
            font_size_px,
            locale.ptr,
            &format,
        ) != 0) return error.DWriteFailed;
        // Tab stops every 4 em so tabs align to columns (tab_size = 4).
        _ = format.?.lpVtbl[0].SetIncrementalTabStop.?(format.?, 4.0 * font_size_px);
        // Attach the fallback chain: the custom collection has no CJK/emoji
        // coverage, and without an explicit fallback DWrite does NOT consult
        // system fonts — those characters would render as tofu, exactly like
        // the GDI+ backend this one replaced.
        if (dw_fallback) |fb| {
            if (comQueryInterface(format.?, &iid_id_write_text_format1, gdip.IDWriteTextFormat1)) |fmt1| {
                defer comRelease(fmt1);
                _ = fmt1.lpVtbl[0].SetFontFallback.?(fmt1, fb);
            }
        }
        self.text_format = format;

        // Line metrics from a one-line layout: line height drives the grid,
        // the baseline positions text inside the (taller) editor line box.
        var layout: ?*gdip.IDWriteTextLayout = null;
        const probe = std.unicode.utf8ToUtf16LeStringLiteral("Mg");
        if (dw_factory.?.lpVtbl[0].CreateTextLayout.?(dw_factory.?, probe.ptr, 2, format.?, 1e6, 1e6, &layout) != 0)
            return error.DWriteFailed;
        defer _ = layout.?.lpVtbl[0].Release.?(layout);
        var lm: [1]gdip.DWRITE_LINE_METRICS = undefined;
        var lm_count: u32 = 0;
        if (layout.?.lpVtbl[0].GetLineMetrics.?(layout.?, &lm, 1, &lm_count) != 0 or lm_count == 0)
            return error.DWriteFailed;
        self.dw_line_h = lm[0].height;
        self.dw_baseline = lm[0].baseline;
        self.line_height = lm[0].height * line_height_scale;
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

        // One brush per token kind (focus Token_Type -> code_* theme colors).
        for (&self.token_brushes, 0..) |*b, i| {
            self.makeBrush(tokenColor(theme, @enumFromInt(i)), b);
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
        return self.token_brushes[@intFromEnum(kind)];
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
        _ = gdip.GdipFillRectangleI(
            self.graphics,
            @ptrCast(brush),
            // floor (not trunc): strips scrolled part-way above the pane sit
            // at negative y, where truncation rounds toward zero and breaks
            // pixel-exactness of integer scroll shifts (floor commutes with
            // them; trunc does not).
            @intFromFloat(@floor(x)),
            @intFromFloat(@floor(y)),
            @intFromFloat(w),
            @intFromFloat(h),
        );
    }

    /// Window edge line as a rounded-rect stroke. The Win11 DWM clip rounds
    /// the window corners, so four straight edge fillRects lose their corner
    /// pixels and the line breaks exactly at the four corners; a stroked path
    /// with a matching corner radius stays continuous all the way around.
    pub fn drawWindowBorder(self: *Renderer, fw: f32, fh: f32, argb: u32) void {
        if (self.backend == .d2d) {
            const ctx = self.drawCtx() orelse return;
            const ew = 1.0 * self.dpi_scale;
            const inset = ew / 2.0;
            const r = @max(8.0 * self.dpi_scale - inset, 0.0);
            const rr = gdip.D2D1_ROUNDED_RECT{
                .rect = .{ .left = inset, .top = inset, .right = fw - inset, .bottom = fh - inset },
                .radiusX = r,
                .radiusY = r,
            };
            var b: ?*gdip.ID2D1SolidColorBrush = null;
            if (asRenderTarget(ctx).lpVtbl[0].CreateSolidColorBrush.?(asRenderTarget(ctx), &argbToColorF(argb), null, &b) != 0) return;
            defer comRelease(b);
            asRenderTarget(ctx).lpVtbl[0].DrawRoundedRectangle.?(asRenderTarget(ctx), &rr, asBrush(@ptrCast(b)), ew, null);
            return;
        }
        const g = self.graphics orelse return;
        const ew = 1.0 * self.dpi_scale; // line thickness (as the old edge fillRects)

        var path: ?*gdip.GpPath = null;
        if (gdip.GdipCreatePath(gdip.FillModeWinding, &path) != gdip.Ok) return;
        defer _ = gdip.GdipDeletePath(path);
        const p = path.?;

        // Inset by half the stroke width so the line lands in the outermost
        // `ew` pixels, clear of the DWM clip; the corner radius shrinks by the
        // same amount so the arc tracks the system clip arc.
        const inset = ew / 2.0;
        const x0 = inset;
        const y0 = inset;
        const x1 = fw - inset;
        const y1 = fh - inset;
        // Win11 DWM corner radius: 8px @96dpi, scaling with DPI.
        const r = @max(8.0 * self.dpi_scale - inset, 0.0);

        _ = gdip.GdipAddPathArc(p, x0, y0, 2.0 * r, 2.0 * r, 180.0, 90.0); // top-left
        _ = gdip.GdipAddPathArc(p, x1 - 2.0 * r, y0, 2.0 * r, 2.0 * r, 270.0, 90.0); // top-right
        _ = gdip.GdipAddPathArc(p, x1 - 2.0 * r, y1 - 2.0 * r, 2.0 * r, 2.0 * r, 0.0, 90.0); // bottom-right
        _ = gdip.GdipAddPathArc(p, x0, y1 - 2.0 * r, 2.0 * r, 2.0 * r, 90.0, 90.0); // bottom-left
        _ = gdip.GdipClosePathFigure(p);

        var pen: ?*gdip.GpPen = null;
        if (gdip.GdipCreatePen1(argb, ew, gdip.UnitPixel, &pen) != gdip.Ok) return;
        defer _ = gdip.GdipDeletePen(pen);
        _ = gdip.GdipDrawPath(g, pen, p);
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
            var b: ?*gdip.ID2D1SolidColorBrush = null;
            if (asRenderTarget(ctx).lpVtbl[0].CreateSolidColorBrush.?(asRenderTarget(ctx), &argbToColorF(argb), null, &b) != 0) return;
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
        if (self.clip_depth < self.clip_stack.len) {
            self.clip_stack[self.clip_depth] = .{ x, y, w, h };
            self.clip_depth += 1;
        }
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
        _ = gdip.GdipSetClipRect(g, x - 0.5, y - 0.5, w, h, gdip.CombineModeReplace);
    }

    pub fn popClip(self: *Renderer) void {
        if (self.clip_depth > 0) self.clip_depth -= 1;
        if (self.backend == .d2d) {
            const ctx = self.dctx orelse return;
            asRenderTarget(ctx).lpVtbl[0].PopAxisAlignedClip.?(asRenderTarget(ctx));
            return;
        }
        const g = self.graphics orelse return;
        _ = gdip.GdipResetClip(g);
    }

    /// Offset all subsequent drawing by (dx, dy) — used by the palette to
    /// render its content at an inset inside the larger shadow surface.
    pub fn pushTranslate(self: *Renderer, dx: f32, dy: f32) void {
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
        if (self.backend == .d2d) {
            const ctx = self.dctx orelse return;
            const ident = gdip.D2D1_MATRIX_3X2_F{
                .unnamed_0 = .{ .m = .{ .{ 1, 0 }, .{ 0, 1 }, .{ 0, 0 } } },
            };
            asRenderTarget(ctx).lpVtbl[0].SetTransform.?(asRenderTarget(ctx), @ptrCast(&ident));
            return;
        }
        const g = self.graphics orelse return;
        _ = gdip.GdipResetWorldTransform(g);
    }

    pub fn drawText(self: *Renderer, s: []const u8, x: f32, y: f32, brush: ?Brush) void {
        // Chunked at codepoint granularity : the old fixed [4096]u16
        // buffer silently truncated ~2047+ char strings, cutting text and
        // misplacing the caret. Kerning across a chunk boundary is lost —
        // irrelevant at these lengths.
        var buf: [4096]u16 = undefined;
        var xi = x;
        var it = std.unicode.Utf8Iterator{ .bytes = s, .i = 0 };
        var n: usize = 0;
        while (it.nextCodepoint()) |cp| {
            if (n + 2 >= buf.len) {
                xi += self.drawChunk(buf[0..n], xi, y, brush);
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
        if (n > 0) _ = self.drawChunk(buf[0..n], xi, y, brush);
    }

    /// Draw one UTF-16 chunk; returns its measured width.
    fn drawChunk(self: *Renderer, chunk: []const u16, x: f32, y: f32, brush: ?Brush) f32 {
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
        var rect = gdip.RectF{ .X = x, .Y = y, .Width = 10000.0, .Height = 10000.0 };
        _ = gdip.GdipDrawString(
            self.graphics,
            chunk.ptr,
            @intCast(chunk.len),
            self.font,
            &rect,
            self.string_format,
            @ptrCast(brush),
        );
        return self.measureUtf16(chunk, chunk.len);
    }

    /// Measure the width of the first n UTF-16 code units (cached).
    pub fn measureUtf16(self: *Renderer, buf: []const u16, n: usize) f32 {
        const units = buf[0..@min(n, buf.len)];
        var h: u64 = 0xcbf29ce484222325; // FNV-1a 64
        for (units) |u| {
            h ^= u;
            h *%= 0x100000001b3;
        }
        const slot = h & (measure_cache_size - 1);
        if (self.measure_cache[slot].hash == h) return self.measure_cache[slot].width;

        var width: f32 = 0;
        if (self.backend == .d2d) {
            const fmt = self.text_format orelse return 0;
            var layout: ?*gdip.IDWriteTextLayout = null;
            if (dw_factory.?.lpVtbl[0].CreateTextLayout.?(dw_factory.?, units.ptr, @intCast(units.len), fmt, 1e6, 1e6, &layout) == 0) {
                var m = gdip.DWRITE_TEXT_METRICS{
                    .left = 0,
                    .top = 0,
                    .width = 0,
                    .widthIncludingTrailingWhitespace = 0,
                    .height = 0,
                    .layoutWidth = 0,
                    .layoutHeight = 0,
                    .maxBidiReorderingDepth = 0,
                    .lineCount = 0,
                };
                if (layout.?.lpVtbl[0].GetMetrics.?(layout.?, &m) == 0)
                    width = m.widthIncludingTrailingWhitespace;
                _ = layout.?.lpVtbl[0].Release.?(layout);
            }
        } else {
            const g = self.measure_graphics orelse self.graphics orelse return 0;
            var rect = gdip.RectF{ .X = 0, .Y = 0, .Width = 100000.0, .Height = 100000.0 };
            var out_rect = gdip.RectF{ .X = 0, .Y = 0, .Width = 0, .Height = 0 };
            _ = gdip.GdipMeasureString(g, @ptrCast(buf.ptr), @intCast(@min(n, buf.len)), self.font, &rect, self.string_format, &out_rect, null, null);
            width = out_rect.Width;
        }
        self.measure_cache[slot] = .{ .hash = h, .width = width };
        return width;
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
        var it = std.unicode.Utf8Iterator{ .bytes = s, .i = 0 };
        var n: usize = 0;
        while (it.nextCodepoint()) |cp| {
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

    // ---- rendered-line strip cache ----
    // GDI+ DrawString re-runs text layout on every call (the dominant paint
    // cost, unlike focus's glyph atlas); strips let scrolling frames blit
    // pre-rendered transparent lines instead. Edits bump strip_gen; bitmaps
    // are freed lazily when their slot is reused.

    pub fn invalidateStrips(self: *Renderer) void {
        self.strip_gen +%= 1;
    }

    /// The context draw calls go to right now: the frame context, or the
    /// strip context while a strip renders (the GDI+ path swaps
    /// self.graphics for the strip Graphics the same way).
    fn drawCtx(self: *Renderer) ?*gdip.ID2D1DeviceContext {
        if (self.strip_bmp_d2d != null) return self.strip_ctx;
        return self.dctx;
    }

    fn beginStripD2d(self: *Renderer, w: i32, h: i32) bool {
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

    fn releaseStrip(self: *Renderer, strip: Strip) void {
        if (self.backend == .d2d) {
            comRelease(strip);
        } else {
            const img: ?*gdip.GpImage = @ptrCast(strip);
            _ = gdip.GdipDisposeImage(img);
        }
    }

    /// Slot for a strip key. Fibonacci hashing (multiply + take HIGH bits):
    /// FNV-1a's LOW bits are its weak bits — consecutive line numbers
    /// produced keys sharing low bits, and a plain `key & mask` made those
    /// strips evict each other every frame (constant re-render thrash).
    fn stripSlot(key: u64) usize {
        const shifted = (key *% 0x9E3779B97F4A7C15) >> (64 - 9); // top 9 bits
        return @as(usize, @intCast(shifted)) & (strip_cache_size - 1);
    }

    /// Find a strip rendered for this key at exactly this size.
    pub fn findStrip(self: *Renderer, key: u64, w: i32, h: i32) ?Strip {
        const e = &self.strip_cache[stripSlot(key)];
        if (e.key == key and e.gen == self.strip_gen and e.w == w and e.h == h and e.bmp != null)
            return @ptrCast(e.bmp);
        return null;
    }

    /// Begin rendering a strip: drawText calls are redirected into a fresh
    /// transparent PARGB bitmap of size w x h (draw at x=0, y=0); finish with
    /// storeStrip. Fails when the per-frame strip budget is exhausted or
    /// allocation fails — callers then draw directly.
    pub fn beginStrip(self: *Renderer, w: i32, h: i32) bool {
        if (w <= 0 or h <= 0) return false;
        if (!self.stripBudgetLeft()) return false;
        if (self.backend == .d2d) return self.beginStripD2d(w, h);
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

    /// Finish the strip started by beginStrip and cache it under `key`.
    pub fn storeStrip(self: *Renderer, key: u64, w: i32, h: i32) void {
        if (self.backend == .d2d) {
            const bmp = self.strip_bmp_d2d orelse return;
            const sctx = self.strip_ctx orelse return;
            _ = asRenderTarget(sctx).lpVtbl[0].EndDraw.?(asRenderTarget(sctx), null, null); // flush the strip
            const e = &self.strip_cache[stripSlot(key)];
            if (e.bmp) |old| self.releaseStrip(old);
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
        if (e.bmp) |old| self.releaseStrip(old);
        e.* = .{ .key = key, .gen = self.strip_gen, .w = w, .h = h, .bmp = bmp };
        self.strip_bmp = null;
        self.strip_g = null;
    }

    /// Abandon a strip in progress (after a failed begin-less render path).
    pub fn abortStrip(self: *Renderer) void {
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
    pub fn drawStrip(self: *Renderer, strip: Strip, x: f32, y: f32, w: i32, h: i32) void {
        if (self.backend == .d2d) {
            const ctx = self.drawCtx() orelse return;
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
};
