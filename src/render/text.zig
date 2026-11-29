// Text pipeline, split out of render.zig (P3). Owns the embedded font
// collection, the DWrite fallback chain, UTF-16 conversion, the width
// measurement cache and the fallback-glyph probe.
//
// The Renderer is passed as `anytype`: a file under src/render/ must not
// import render.zig back (that would be an import cycle, and
// tools/check_layers.ps1 hard-C rejects it), and every field it reaches is
// public anyway. render.zig keeps thin typed wrappers so the renderer's public
// surface - and every caller in paint.zig / viewport.zig / widgets/ - stays
// unchanged.
//
// The shared D2D/DWrite COM helpers (guid/IIDs, QueryInterface/Release,
// up-casts) live here too: this is the file that creates the factories, and
// render.zig plus strips.zig both use them.
const std = @import("std");

const wchar = @import("../wchar.zig");

const gdip = @import("../c.zig").w;

// focus's default font, embedded into the binary (no external file dependency).
/// Cascadia Mono (OFL, microsoft/cascadia-code): the mono variant WITHOUT
/// ligatures — per-codepoint advance math needs no ligature caveats.
pub const cascadia_mono_ttf = @embedFile("../assets/CascadiaMono.ttf");

// focus's default line height scale (120%); render.zig multiplies the GDI+
// font metrics by the same constant for the line grid.
pub const line_height_scale: f32 = 1.2;

/// Compute pixel line height from GDI+ font metrics, guarding em == 0 or
/// degenerate metrics against NaN/Inf -> @intFromFloat UB.
pub fn calcLineHeight(ascent: u16, descent: u16, em: u16, font_size_px: f32) f32 {
    if (em == 0) return font_size_px * line_height_scale;
    const asc_desc: f32 = @as(f32, @floatFromInt(ascent)) + @as(f32, @floatFromInt(descent));
    if (asc_desc <= 0) return font_size_px * line_height_scale;
    return (asc_desc / @as(f32, @floatFromInt(em))) * font_size_px * line_height_scale;
}

// Text-measurement cache sizing (see Renderer.measure_cache).
pub const measure_cache_size: usize = 8192; // power of two
pub const MeasureEntry = struct { hash: u64 = 0, width: f32 = 0 };

/// UTF-8 -> UTF-16 into caller buffer; returns code unit count (null-terminated).
pub fn toUtf16(s: []const u8, buf: []u16) usize {
    if (buf.len == 0) return 0;
    var len: usize = 0;
    var i: usize = 0;
    while (wchar.nextCodepointLossy(s, &i)) |cp| {
        const units: usize = if (cp < 0x10000) 1 else 2;
        if (len + units + 1 > buf.len) break;
        if (cp < 0x10000) {
            buf[len] = @intCast(cp);
            len += 1;
        } else {
            const v = cp - 0x10000;
            buf[len] = @intCast(0xD800 + (v >> 10));
            buf[len + 1] = @intCast(0xDC00 + (v & 0x3FF));
            len += 2;
        }
    }
    buf[len] = 0;
    return len;
}

/// UTF-16 code units of the code point at s[i] (2 for a surrogate pair, 1
/// otherwise; a lone half-pair counts as one unit). Codepoints are the unit
/// the editor walks in: per-CODE-UNIT byte arithmetic counts a pair as 6
/// UTF-8 bytes and can stop between its halves (adversarial review r2, P0-9).
pub fn utf16CodepointUnits(s: []const u16, i: usize) usize {
    const hi = s[i];
    if (hi >= 0xD800 and hi <= 0xDBFF and i + 1 < s.len) {
        const lo = s[i + 1];
        if (lo >= 0xDC00 and lo <= 0xDFFF) return 2;
    }
    return 1;
}

/// UTF-8 bytes of the code point at s[i].
pub fn utf16CodepointBytes(s: []const u16, i: usize) usize {
    if (utf16CodepointUnits(s, i) == 2) return 4;
    return std.unicode.utf8CodepointSequenceLength(s[i]) catch 1;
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

/// The D2D factory created by ensureGraphicsGlobals; render.zig's device chain
/// needs it to create the ID2D1Device. Null until ensureGraphicsGlobals ran.
pub fn d2dFactory1() ?*gdip.ID2D1Factory1 {
    return d2d_factory1;
}

// ---- IID constants MinGW leaves undefined ----
// DEFINE_GUID in the headers declares these as extern symbols, but mingw's
// libdwrite.a does not export them (libd2d1.a does export its own - those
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

// ---- shared COM interop helpers (render.zig and strips.zig alias these) ----

pub fn comQueryInterface(from: anytype, iid: *const gdip.IID, comptime To: type) ?*To {
    const unk: *gdip.IUnknown = @ptrCast(from);
    var r: ?*To = null;
    const hr = unk.lpVtbl[0].QueryInterface.?(unk, iid, @ptrCast(&r));
    if (hr != 0) return null;
    return r;
}

pub fn comRelease(x: anytype) void {
    const unk: *gdip.IUnknown = @ptrCast(@alignCast(x));
    _ = unk.lpVtbl[0].Release.?(unk);
}

/// The base-interface view of a derived COM object: the C headers give
/// derived vtbls a `Base` field rather than flattened methods, so every
/// inherited call goes through an explicit up-cast.
pub fn asBase(comptime T: type, x: anytype) *T {
    return @ptrCast(@alignCast(x));
}

/// Brush handles are opaque (*anyopaque, alignment 1); D2D brush parameters
/// need the real COM pointer type.
pub fn asBrush(b: ?*anyopaque) *gdip.ID2D1Brush {
    return @ptrCast(@alignCast(b));
}

/// The D2D C headers give derived interfaces ONLY their new methods; base
/// render-target calls go through a base-typed view of the same object
/// (the vtbl memory starts with the base methods).
pub fn asRenderTarget(ctx: anytype) *gdip.ID2D1RenderTarget {
    return @ptrCast(ctx);
}

/// One-time DWrite + D2D factory init; false when anything is unavailable
/// (caller stays on the GDI+ backend).
pub fn ensureGraphicsGlobals() bool {
    if (dwrite_font_collection != null and d2d_factory1 != null) return true;

    if (dw_factory == null) {
        var f: ?*gdip.IDWriteFactory = null;
        if (gdip.DWriteCreateFactory(gdip.DWRITE_FACTORY_TYPE_SHARED, &iid_id_write_factory, @ptrCast(&f)) != 0) return false;
        const f2 = comQueryInterface(f.?, &iid_id_write_factory2, gdip.IDWriteFactory2);
        const f3 = comQueryInterface(f.?, &iid_id_write_factory3, gdip.IDWriteFactory3) orelse {
            if (f2) |x| comRelease(x);
            comRelease(f.?);
            return false;
        };
        const f5 = comQueryInterface(f.?, &iid_id_write_factory5, gdip.IDWriteFactory5) orelse {
            comRelease(f3);
            if (f2) |x| comRelease(x);
            comRelease(f.?);
            return false;
        };
        dw_factory = f;
        dw_factory2 = f2;
        dw_factory3 = f3;
        dw_factory5 = f5;
    }

    if (d2d_factory1 == null) {
        var base: ?*gdip.ID2D1Factory = null;
        if (gdip.D2D1CreateFactory(gdip.D2D1_FACTORY_TYPE_SINGLE_THREADED, &gdip.IID_ID2D1Factory, null, @ptrCast(&base)) != 0) return false;
        defer comRelease(base.?);
        d2d_factory1 = comQueryInterface(base.?, &gdip.IID_ID2D1Factory1, gdip.ID2D1Factory1);
        if (d2d_factory1 == null) return false;
    }

    if (mem_loader == null) {
        // Load the embedded Fira Code TTF through the in-memory loader and
        // expose it as a custom font collection (focus compiles the font in
        // too; DWrite needs no on-disk font file this way).
        var loader: ?*gdip.IDWriteInMemoryFontFileLoader = null;
        if (dw_factory5.?.lpVtbl[0].CreateInMemoryFontFileLoader.?(dw_factory5.?, &loader) != 0) return false;
        var ok = false;
        defer if (!ok) comRelease(loader.?);
        if (dw_factory.?.lpVtbl[0].RegisterFontFileLoader.?(dw_factory.?, @ptrCast(loader)) != 0) return false;
        defer if (!ok) {
            _ = dw_factory.?.lpVtbl[0].UnregisterFontFileLoader.?(dw_factory.?, @ptrCast(loader));
        };

        var file: ?*gdip.IDWriteFontFile = null;
        // owner == null: DWrite keeps its own reference to @embedFile data,
        // which lives for the whole process (dwrite_3.h contract).
        if (loader.?.lpVtbl[0].CreateInMemoryFontFileReference.?(loader.?, dw_factory.?, cascadia_mono_ttf.ptr, @intCast(cascadia_mono_ttf.len), null, &file) != 0) return false;
        defer comRelease(file.?);

        var builder: ?*gdip.IDWriteFontSetBuilder = null;
        if (dw_factory3.?.lpVtbl[0].CreateFontSetBuilder.?(dw_factory3.?, &builder) != 0) return false;
        defer comRelease(builder.?);
        const builder1 = comQueryInterface(builder.?, &iid_id_write_font_set_builder1, gdip.IDWriteFontSetBuilder1) orelse return false;
        defer comRelease(builder1);
        if (builder1.lpVtbl[0].AddFontFile.?(builder1, file) != 0) return false;

        var set: ?*gdip.IDWriteFontSet = null;
        if (builder.?.lpVtbl[0].CreateFontSet.?(builder.?, &set) != 0) return false;
        defer comRelease(set.?);

        var coll: ?*gdip.IDWriteFontCollection1 = null;
        if (dw_factory3.?.lpVtbl[0].CreateFontCollectionFromFontSet.?(dw_factory3.?, set, &coll) != 0) return false;
        defer if (!ok) comRelease(coll.?);

        // Find the family the collection actually registered (Fira Code's
        // RIBBI family for the Retina weight is "Fira Code Retina").
        const candidates = [_][]const u8{"Cascadia Mono"}; // the embedded asset's family
        for (candidates) |name| {
            var wname: [64:0]u16 = @splat(0);
            const wlen = wchar.toUtf16Z(wname[0..], name) catch continue;
            var idx: u32 = 0;
            var exists: gdip.BOOL = 0;
            if (coll.?.lpVtbl[0].FindFamilyName.?(coll.?, wname[0..wlen].ptr, &idx, &exists) == 0 and exists != 0) {
                dwrite_family = wname;
                break;
            }
        }
        if (dwrite_family[0] == 0) return false;

        mem_loader = loader;
        dwrite_font_collection = coll;
        ok = true;

        // The embedded collection covers Latin/code only; build the fallback
        // chain so CJK and emoji render through system fonts instead of tofu
        // (the gap the c9 migration promised DWrite would close).
        if (dw_fallback == null) buildFontFallback();
    }
    return true;
}

/// Fallback mappings for the embedded family (Cascadia Mono covers Latin
/// only; CJK/emoji resolve in the system collection). Targets resolve in the SYSTEM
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

/// UTF-16 unit the Latin font cannot cover: the CJK blocks up
/// (kana/hangul/han/fullwidth) plus surrogate halves (astral/emoji) route
/// to the GDI+ CJK font — the same cut the DWrite fallback chain covers
/// with its mappings.
pub fn unitNeedsCjk(u: u16) bool {
    return u >= 0x2E80 or (u >= 0xD800 and u <= 0xDFFF);
}

/// Measure the width of the first n UTF-16 code units (cached). The cache
/// lives on the Renderer (see Renderer.measure_cache): widths depend only on
/// (font, format), which are fixed between makeResources calls.
pub fn measureUtf16(self: anytype, buf: []const u16, n: usize) f32 {
    const units = buf[0..@min(n, buf.len)];
    const h = @import("hash.zig").fnv1a(u16, units); // shared FNV-1a (B2)
    const slot = h & (measure_cache_size - 1);
    if (self.measure_cache.len == 0) {
        if (self.cache_alloc.alloc(MeasureEntry, measure_cache_size)) |cache| {
            @memset(cache, .{});
            self.measure_cache = cache;
        } else |_| {} // best-effort cache alloc; measure directly on OOM
    }
    if (self.measure_cache.len > 0 and self.measure_cache[slot].hash == h) return self.measure_cache[slot].width;

    var width: f32 = 0;
    if (self.backend == .d2d) {
        const fmt = self.text_format orelse return 0;
        // Fast path first: a run the base font covers entirely at its one
        // mono advance needs no layout at all. Falls through to the
        // authoritative layout measure for everything else.
        if (monoFastWidth(units, fmt.lpVtbl[0].GetFontSize.?(fmt))) |fast| {
            width = fast;
        } else {
            width = dwriteLayoutWidth(fmt, units);
        }
    } else {
        const g = self.measure_graphics orelse self.graphics orelse return 0;
        const run = units;
        // GDI+ has no font fallback: split the run so CJK segments measure
        // with the CJK font (caret/column math must match what was drawn —
        // drawChunkSplit uses the same predicate).
        var i: usize = 0;
        while (i < run.len) {
            const cjk = unitNeedsCjk(run[i]);
            var j = i + 1;
            while (j < run.len and unitNeedsCjk(run[j]) == cjk) : (j += 1) {}
            const font = if (cjk) (self.cjk_font orelse self.font) else self.font;
            var rect = gdip.RectF{ .X = 0, .Y = 0, .Width = 100000.0, .Height = 100000.0 };
            var out_rect = gdip.RectF{ .X = 0, .Y = 0, .Width = 0, .Height = 0 };
            _ = gdip.GdipMeasureString(g, @ptrCast(run[i..j].ptr), @intCast(j - i), font, &rect, self.string_format, &out_rect, null, null);
            width += out_rect.Width;
            i = j;
        }
    }
    if (self.measure_cache.len > 0) self.measure_cache[slot] = .{ .hash = h, .width = width };
    return width;
}

// ---- monospace advance fast path ----
// The D2D backend always lays out on the embedded Cascadia Mono collection
// (makeDWriteFormat), which is monospaced: every base-font glyph carries
// the same design advance. A run whose every codepoint the base font
// covers at exactly that advance then measures as count x advance — no
// CreateTextLayout, no shaping, no fallback analysis (the TTextEditor
// "measure once, multiply" idea, verified per codepoint instead of
// assumed of the font). Per-codepoint verdicts are probed once through
// the font face (glyph exists AND advanceWidth equals the mono advance —
// this also rejects zero-width marks and double-width entries) and kept
// in a bitmap; anything else (CJK/emoji fallback, combining marks, tabs,
// astral/PUA) returns null and the caller uses the layout path, which
// stays authoritative there.

const mono_bitmap_cps: usize = 0x3000; // codepoints at/above this: never fast (CJK starts 0x2E80, PUA 0xE000, astral 0x10000)
var mono_face: ?*gdip.IDWriteFontFace = null;
var mono_adv: u32 = 0; // design units
var mono_upem: u32 = 0;
var mono_state: enum { uninit, unavailable, ready } = .uninit;
var mono_probed: [mono_bitmap_cps / 8]u8 = @splat(0);
var mono_ok: [mono_bitmap_cps / 8]u8 = @splat(0);

/// One-time: font face from the embedded collection + the mono advance
/// (design units) + unitsPerEm. False (latched) when anything is missing
/// or the probe glyphs disagree on advance — i.e. the font is not mono —
/// which keeps the fast path off if the embedded font ever changes.
fn ensureMonoFastPath() bool {
    switch (mono_state) {
        .ready => return true,
        .unavailable => return false,
        .uninit => {},
    }
    mono_state = .unavailable;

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
    var face: ?*gdip.IDWriteFontFace = null;
    if (font.?.lpVtbl[0].CreateFontFace.?(font.?, &face) != 0) return false;

    var fm: gdip.DWRITE_FONT_METRICS = undefined;
    face.?.lpVtbl[0].GetMetrics.?(face.?, &fm);
    if (fm.designUnitsPerEm == 0) {
        comRelease(face.?);
        return false;
    }

    const probes = [_]u32{ 'M', 'i', 'l', '.', '0', ' ' };
    var gi: [probes.len]u16 = @splat(0);
    if (face.?.lpVtbl[0].GetGlyphIndicesW.?(face.?, &probes, probes.len, &gi) != 0) {
        comRelease(face.?);
        return false;
    }
    var gm: [probes.len]gdip.DWRITE_GLYPH_METRICS = undefined;
    if (face.?.lpVtbl[0].GetDesignGlyphMetrics.?(face.?, &gi, gi.len, &gm, 0) != 0) {
        comRelease(face.?);
        return false;
    }
    for (gi, gm) |g, m| {
        if (g == 0 or m.advanceWidth != gm[0].advanceWidth) {
            comRelease(face.?);
            return false;
        }
    }

    mono_face = face; // kept for the process lifetime, like the other globals
    mono_adv = gm[0].advanceWidth;
    mono_upem = fm.designUnitsPerEm;
    mono_state = .ready;
    return true;
}

/// Bitmap verdict for one codepoint, probing the font face on first sight.
fn monoCodepointOk(cp: u32) bool {
    if (cp < 0x20 or cp == 0x7F) return false;
    if (cp >= mono_bitmap_cps) return false;
    const byte = cp >> 3;
    const bit = @as(u8, 1) << @intCast(cp & 7);
    if (mono_probed[byte] & bit != 0) return mono_ok[byte] & bit != 0;

    var verdict = false;
    if (mono_face) |face| {
        var one_cp = [_]u32{cp};
        var gi: [1]u16 = @splat(0);
        if (face.lpVtbl[0].GetGlyphIndicesW.?(face, &one_cp, 1, &gi) == 0 and gi[0] != 0) {
            var gm: [1]gdip.DWRITE_GLYPH_METRICS = undefined;
            if (face.lpVtbl[0].GetDesignGlyphMetrics.?(face, &gi, 1, &gm, 0) == 0)
                verdict = gm[0].advanceWidth == mono_adv;
        }
    }
    if (verdict) mono_ok[byte] |= bit;
    mono_probed[byte] |= bit;
    return verdict;
}

/// Width of `units` when every codepoint is base-font mono: count x advance
/// at the format's font size (DIPs). Null when the run needs real layout.
/// The accumulation is a plain float add per codepoint — the same repeated
/// addition a natural-mode layout performs, so the result matches the
/// layout path bit-for-bit (the A/B regression test in test_render.zig
/// locks that, ligatures included: Fira Code's ligature glyphs span the
/// same total advance as their characters).
pub fn monoFastWidth(units: []const u16, font_size_dip: f32) ?f32 {
    if (!ensureMonoFastPath()) return null;
    const adv = @as(f32, @floatFromInt(mono_adv)) * font_size_dip / @as(f32, @floatFromInt(mono_upem));

    var w: f32 = 0;
    var i: usize = 0;
    while (i < units.len) {
        var cp: u32 = units[i];
        var n: usize = 1;
        if (units[i] >= 0xD800 and units[i] <= 0xDBFF and i + 1 < units.len and
            units[i + 1] >= 0xDC00 and units[i + 1] <= 0xDFFF)
        {
            cp = 0x10000 + ((@as(u32, units[i]) - 0xD800) << 10) + (@as(u32, units[i + 1]) - 0xDC00);
            n = 2;
        }
        if (!monoCodepointOk(cp)) return null;
        w += adv;
        i += n;
    }
    return w;
}

/// Layout-measured width (widthIncludingTrailingWhitespace) — the path
/// measureUtf16 caches and falls back to; exported so the fast-path A/B
/// regression test measures through the very same call the editor uses.
pub fn dwriteLayoutWidth(format: *gdip.IDWriteTextFormat, units: []const u16) f32 {
    var layout: ?*gdip.IDWriteTextLayout = null;
    if (dw_factory.?.lpVtbl[0].CreateTextLayout.?(dw_factory.?, units.ptr, @intCast(units.len), format, 1e6, 1e6, &layout) != 0)
        return 0;
    defer _ = layout.?.lpVtbl[0].Release.?(layout.?);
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
    if (layout.?.lpVtbl[0].GetMetrics.?(layout.?, &m) != 0) return 0;
    return m.widthIncludingTrailingWhitespace;
}

/// Line metrics (height + baseline) DWrite reports for `units` laid out on
/// `format`. Zero height when the layout could not be created. The regression
/// test for the mixed-script line grid reads this; makeDWriteFormat probes
/// with it too.
pub fn dwriteLineMetrics(format: *gdip.IDWriteTextFormat, units: []const u16) struct { height: f32, baseline: f32 } {
    var layout: ?*gdip.IDWriteTextLayout = null;
    if (dw_factory.?.lpVtbl[0].CreateTextLayout.?(dw_factory.?, units.ptr, @intCast(units.len), format, 1e6, 1e6, &layout) != 0)
        return .{ .height = 0, .baseline = 0 };
    defer _ = layout.?.lpVtbl[0].Release.?(layout);
    var lm: [1]gdip.DWRITE_LINE_METRICS = undefined;
    var lm_count: u32 = 0;
    if (layout.?.lpVtbl[0].GetLineMetrics.?(layout.?, &lm, 1, &lm_count) != 0 or lm_count == 0)
        return .{ .height = 0, .baseline = 0 };
    return .{ .height = lm[0].height, .baseline = lm[0].baseline };
}

/// DWrite text format + line metrics for the d2d backend (Renderer.text_format,
/// dw_line_h, dw_baseline, line_height).
pub fn makeDWriteFormat(self: anytype, font_size_px: f32) !void {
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
    // system fonts - those characters would render as tofu, exactly like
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
    const probe = std.unicode.utf8ToUtf16LeStringLiteral("Mg");
    const m = dwriteLineMetrics(format.?, probe);
    if (m.height == 0) return error.DWriteFailed;
    self.dw_line_h = m.height;
    self.dw_baseline = m.baseline;
    // Snap to integer physical pixels so row tops, scroll targets, strip heights,
    // and tween landings stay pixel-aligned without 1px inter-line accordion jitter.
    self.line_height = @max(1.0, @round(m.height * line_height_scale));

    // Pin the line grid: by default DWrite sizes each line from its runs, so
    // a fallback CJK run (taller ascent - YaHei pushes it ~2.5px at 14pt)
    // sinks that line's baseline below every Latin-only line - the
    // mixed-script height drift. focus derives line_height from the main
    // font alone; UNIFORM forces height+baseline onto every layout whatever
    // the content. Set AFTER the probe above (which reads the natural box).
    _ = format.?.lpVtbl[0].SetLineSpacing.?(
        format.?,
        gdip.DWRITE_LINE_SPACING_METHOD_UNIFORM,
        m.height,
        m.baseline,
    );
}

test "toUtf16 guards small buffers, astral boundaries, and invalid UTF-8" {
    var empty: [0]u16 = .{};
    try std.testing.expectEqual(@as(usize, 0), toUtf16("abc", &empty));

    var one: [1]u16 = @splat(0xAA);
    try std.testing.expectEqual(@as(usize, 0), toUtf16("abc", &one));
    try std.testing.expectEqual(@as(u16, 0), one[0]);

    var two: [2]u16 = @splat(0xAA);
    try std.testing.expectEqual(@as(usize, 0), toUtf16("\u{1F600}", &two));
    try std.testing.expectEqual(@as(u16, 0), two[0]);

    var exact_astral: [3]u16 = @splat(0xAA);
    const na = toUtf16("\u{1F600}x", &exact_astral);
    try std.testing.expectEqual(@as(usize, 2), na);
    try std.testing.expectEqual(@as(u16, 0xD83D), exact_astral[0]);
    try std.testing.expectEqual(@as(u16, 0xDE00), exact_astral[1]);
    try std.testing.expectEqual(@as(u16, 0), exact_astral[2]);

    var bad_out: [8]u16 = @splat(0);
    const nb = toUtf16(&[_]u8{ 'a', 0xFF, 0x80, 'b' }, &bad_out);
    try std.testing.expectEqual(@as(usize, 4), nb);
    try std.testing.expectEqual(@as(u16, 'a'), bad_out[0]);
    try std.testing.expectEqual(@as(u16, 0xFFFD), bad_out[1]);
    try std.testing.expectEqual(@as(u16, 0xFFFD), bad_out[2]);
    try std.testing.expectEqual(@as(u16, 'b'), bad_out[3]);
    try std.testing.expectEqual(@as(u16, 0), bad_out[4]);
}

test "calcLineHeight guards zero em and zero ascent+descent against NaN" {
    const px: f32 = 18.0;
    const z_em = calcLineHeight(0, 0, 0, px);
    try std.testing.expect(!std.math.isNan(z_em));
    try std.testing.expect(!std.math.isInf(z_em));
    try std.testing.expectApproxEqAbs(px * line_height_scale, z_em, 0.001);
    const z_em_nonzero_asc = calcLineHeight(1000, 200, 0, px);
    try std.testing.expect(!std.math.isNan(z_em_nonzero_asc));
    try std.testing.expect(!std.math.isInf(z_em_nonzero_asc));
    try std.testing.expectApproxEqAbs(px * line_height_scale, z_em_nonzero_asc, 0.001);
    const z_asc = calcLineHeight(0, 0, 2048, px);
    try std.testing.expectApproxEqAbs(px * line_height_scale, z_asc, 0.001);

    const normal = calcLineHeight(1900, 500, 2048, px);
    const want = (@as(f32, 2400.0) / 2048.0) * px * line_height_scale;
    try std.testing.expectApproxEqAbs(want, normal, 0.001);
    try std.testing.expect(@as(i32, @intFromFloat(z_em)) > 0);
}

test "monoCodepointOk and monoFastWidth reject control characters" {
    const saved_state = mono_state;
    const saved_adv = mono_adv;
    const saved_upem = mono_upem;
    const saved_probed = mono_probed[0..5].*;
    const saved_ok = mono_ok[0..5].*;
    const saved_p12 = mono_probed[12];
    const saved_o12 = mono_ok[12];
    const saved_p15 = mono_probed[15];
    const saved_o15 = mono_ok[15];
    defer {
        mono_state = saved_state;
        mono_adv = saved_adv;
        mono_upem = saved_upem;
        mono_probed[0..5].* = saved_probed;
        mono_ok[0..5].* = saved_ok;
        mono_probed[12] = saved_p12;
        mono_ok[12] = saved_o12;
        mono_probed[15] = saved_p15;
        mono_ok[15] = saved_o15;
    }

    // Even if cached bitmap bits were set for C0 controls / DEL, control chars
    // must always bypass the mono fast path so DWrite expands tabs/controls.
    @memset(mono_probed[0..4], 0xFF);
    @memset(mono_ok[0..4], 0xFF);
    mono_probed[15] |= 0x80; // 0x7F
    mono_ok[15] |= 0x80;
    for (0..0x20) |cp| {
        try std.testing.expect(!monoCodepointOk(@intCast(cp)));
    }
    try std.testing.expect(!monoCodepointOk('\t'));
    try std.testing.expect(!monoCodepointOk(0x7F));
    try std.testing.expect(!monoCodepointOk(mono_bitmap_cps));

    // Printable ASCII stays fast-path eligible when probed ok, while any run
    // containing '\t' forces monoFastWidth to return null.
    mono_state = .ready;
    mono_adv = 1024;
    mono_upem = 2048;
    mono_probed[4] |= 0x01; // 0x20 (' ')
    mono_ok[4] |= 0x01;
    mono_probed[12] |= 0x02; // 0x61 ('a')
    mono_ok[12] |= 0x02;
    try std.testing.expect(monoCodepointOk(' '));
    try std.testing.expect(monoCodepointOk('a'));

    const plain = [_]u16{ 'a', ' ' };
    try std.testing.expectApproxEqAbs(@as(f32, 14.0), monoFastWidth(&plain, 14.0).?, 0.001);
    const tabbed = [_]u16{ 'a', '\t', ' ' };
    try std.testing.expectEqual(@as(?f32, null), monoFastWidth(&tabbed, 14.0));
}
