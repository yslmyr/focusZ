#!/usr/bin/env python
"""Generate focusZ.ico -- the focusZ editor's app icon.

Design: "golden concentric rings with a Z monogram" -- the focus family's
concentric-ring motif (see ../focus/images/focus.png), recoloured to the
gold-on-gold identity of this Zig port and carrying the port's Z monogram.

  three concentric discs, flat (no gradients -- same flat language as focus):
      outer  #9C700F  deep gold
      mid    #E0A81D  rich gold      (r = 0.705 R)
      inner  #FFEA9E  pale gold      (r = 0.440 R)
  monogram: a capital Z set in a STANDARD TYPEFACE chosen to be HEAVY and
  NEARLY SQUARE -- Arial Black by default: weight 900, stem thickness 0.215
  of the glyph height (Arial Bold is 0.168), ink box 0.949 as wide as it is
  tall. A square-ish, heavy Z fills the round centre evenly instead of
  leaving wedges of empty gold either side of a narrow letterform.
  #20262B near-black navy, dead centre. See FONT_CANDIDATES.

The Z never leaves the innermost ring
-------------------------------------
The glyph is sized so that its ink bounding box fits inside the pale inner
disc: an axis-aligned box centred on the disc centre lies inside the circle
exactly when its corners do, i.e.

    (w/2)^2 + (h/2)^2 <= (r_inner * (1 - margin))^2

which, with the glyph's own aspect ratio a = w/h, solves to

    h = 2 * r_inner * (1 - margin) / sqrt(1 + a^2)

The box is centred on the disc, so every point of the glyph -- not merely
the corners -- is inside the disc by construction. render() asserts this
per size; a size whose Z would overflow fails the build of the icon set
rather than silently shipping.

Ring geometry and palette were sampled from focus/images/focus-gold-z.png
(inner r 0.439 R, mid r 0.705 R, outer #87610A). The outer disc stays close
to that sampled value (#8A620C) deliberately: keeping it dark leaves the two
inner tones as the brightest thing in the mark, so the eye reads rings
rather than one flat gold disc.

One geometry, every size
------------------------
Nothing here is tuned per size. The icon has to be the SAME mark at 16px
and at 256px; an earlier revision dropped the mid ring and grew the pale
disc below 40px, which read as two different icons sitting side by side in
the contact sheet. MID_R / INNER_R / MARGIN are therefore single shared
constants and render() takes no geometry arguments at all, so no size can
drift from the others by accident.

The cost is deliberate: at 16px the Z is a ~4px mark and each gold tone is
a ~1px band, so the smallest size is soft. That is the price of the mark
being recognisably the same one everywhere.

Needs a TrueType face for the monogram; the generated focusZ.ico is
committed, so the build never depends on this script or on the font.
"""
import hashlib
import math
import struct
import zlib
import os

# ---------------------------------------------------------------- palette
OUTER = (0x8A, 0x62, 0x0C)   # deep gold, outermost disc
MID   = (0xE0, 0xA8, 0x1D)   # rich gold, concentric ring
INNER = (0xFF, 0xEA, 0x9E)   # pale gold, centre disc
ZCOL  = (0x20, 0x26, 0x2B)   # near-black navy monogram

GLYPH = "Z"

# Standard faces, best first. Any installed TrueType/OpenType face with
# 'glyf' outlines and a format-4 or -12 cmap works. The default is Arial
# Black: an archetypal neutral sans at weight 900 whose flat terminals
# match the flat concentric language of the rest of the icon, and whose Z
# ink box is the squarest of any heavy sans shipped with Windows (0.949;
# Segoe UI Black 0.839, Arial Bold 0.812). main() reports the stem weight
# and warns if the chosen face is not approximately square.
FONT_CANDIDATES = [
    r"C:\Windows\Fonts\ariblk.ttf",       # Arial Black      wght 900, Z 0.949
    r"C:\Windows\Fonts\seguibl.ttf",      # Segoe UI Black   wght 900, Z 0.839
    r"C:\Windows\Fonts\arialbd.ttf",      # Arial Bold       wght 700, Z 0.812
    r"C:\Windows\Fonts\verdanab.ttf",     # Verdana Bold     wght 700, Z 0.840
    r"/usr/share/fonts/truetype/dejavu/DejaVuSans-Bold.ttf",
    r"/Library/Fonts/Arial Black.ttf",
]


# ------------------------------------------------- TrueType outline reader
class TrueType(object):
    """Just enough of the spec to pull one simple glyph's outline out of a
    'glyf'-based face: table directory, cmap formats 4/12, loca, glyf."""

    def __init__(self, path):
        self.d = open(path, "rb").read()
        d = self.d
        num_tables, = struct.unpack_from(">H", d, 4)
        self.tables = {}
        for i in range(num_tables):
            off = 12 + i * 16
            tag = d[off:off + 4].decode("latin1")
            _, o, ln = struct.unpack_from(">III", d, off + 4)
            self.tables[tag] = (o, ln)
        head, _ = self.tables["head"]
        self.units_per_em, = struct.unpack_from(">H", d, head + 18)
        self.loc_format, = struct.unpack_from(">h", d, head + 50)
        maxp, _ = self.tables["maxp"]
        self.num_glyphs, = struct.unpack_from(">H", d, maxp + 4)
        self._read_cmap()
        self._read_loca()
        self.name = self._read_name()

    def _read_name(self):
        try:
            o, _ = self.tables["name"]
            count, str_off = struct.unpack_from(">HH", self.d, o + 2)
            for i in range(count):
                pid, eid, _, nid, ln, off = struct.unpack_from(">HHHHHH", self.d, o + 6 + i * 12)
                if nid == 4 and pid == 3 and eid == 1:
                    raw = self.d[o + str_off + off:o + str_off + off + ln]
                    try:
                        return raw.decode("utf-16-be")
                    except Exception:
                        return raw.decode("latin1")
        except Exception:
            pass
        return "?"

    def _read_cmap(self):
        d = self.d
        o, _ = self.tables["cmap"]
        n, = struct.unpack_from(">H", d, o + 2)
        sub = None
        for i in range(n):
            pid, eid, off = struct.unpack_from(">HHI", d, o + 4 + i * 8)
            fmt, = struct.unpack_from(">H", d, o + off)
            if fmt == 4 and (pid, eid) in ((3, 1), (0, 3), (0, 4)) and sub is None:
                sub = o + off
            if fmt == 12 and (pid, eid) == (3, 10):
                sub = o + off
        if sub is None:
            raise ValueError("no usable cmap subtable")
        self.cmap_sub = sub
        self.cmap_fmt, = struct.unpack_from(">H", d, sub)

    def glyph_id(self, ch):
        d = self.d
        sub = self.cmap_sub
        cp = ord(ch)
        if self.cmap_fmt == 4:
            seg_x2, = struct.unpack_from(">H", d, sub + 6)
            seg = seg_x2 // 2
            ends = struct.unpack_from(">%dH" % seg, d, sub + 14)
            starts = struct.unpack_from(">%dH" % seg, d, sub + 16 + seg_x2)
            deltas = struct.unpack_from(">%dh" % seg, d, sub + 16 + seg_x2 * 2)
            ro_pos = sub + 16 + seg_x2 * 3
            ros = struct.unpack_from(">%dH" % seg, d, ro_pos)
            for i in range(seg):
                if starts[i] <= cp <= ends[i]:
                    if ros[i] == 0:
                        return (cp + deltas[i]) & 0xFFFF
                    g, = struct.unpack_from(">H", d, ro_pos + i * 2 + ros[i] + (cp - starts[i]) * 2)
                    return (g + deltas[i]) & 0xFFFF if g else 0
            return 0
        ngroups, = struct.unpack_from(">I", d, sub + 12)
        for i in range(ngroups):
            s, e, sg = struct.unpack_from(">III", d, sub + 16 + i * 12)
            if s <= cp <= e:
                return sg + (cp - s)
        return 0

    def _read_loca(self):
        o, _ = self.tables["loca"]
        n = self.num_glyphs + 1
        if self.loc_format == 0:
            self.loca = [x * 2 for x in struct.unpack_from(">%dH" % n, self.d, o)]
        else:
            self.loca = list(struct.unpack_from(">%dI" % n, self.d, o))

    def contours(self, gid):
        go, _ = self.tables["glyf"]
        start, end = self.loca[gid], self.loca[gid + 1]
        if start == end:
            return []
        off = go + start
        ncont, = struct.unpack_from(">h", self.d, off)
        if ncont < 0:
            raise ValueError("composite glyphs are not supported")
        ends = struct.unpack_from(">%dH" % ncont, self.d, off + 10)
        npts = ends[-1] + 1
        p = off + 10 + ncont * 2
        ilen, = struct.unpack_from(">H", self.d, p)
        p += 2 + ilen
        flags = []
        while len(flags) < npts:
            f = self.d[p]
            p += 1
            flags.append(f)
            if f & 0x08:
                flags.extend([f] * self.d[p])
                p += 1
        xs = []
        v = 0
        for f in flags:
            if f & 0x02:
                dx = self.d[p]
                p += 1
                v += dx if (f & 0x10) else -dx
            elif not (f & 0x10):
                dx, = struct.unpack_from(">h", self.d, p)
                p += 2
                v += dx
            xs.append(v)
        ys = []
        v = 0
        for f in flags:
            if f & 0x04:
                dy = self.d[p]
                p += 1
                v += dy if (f & 0x20) else -dy
            elif not (f & 0x20):
                dy, = struct.unpack_from(">h", self.d, p)
                p += 2
                v += dy
            ys.append(v)
        out, s = [], 0
        for e in ends:
            out.append([(xs[i], ys[i], bool(flags[i] & 1)) for i in range(s, e + 1)])
            s = e + 1
        return out


def flatten(contours, steps=10):
    """TrueType contours (quadratic, on/off-curve flags) -> closed polygons."""
    polys = []
    for c in contours:
        pts = list(c)
        if not pts:
            continue
        if not pts[0][2]:
            lx, ly, _ = pts[-1]
            pts.insert(0, ((lx + pts[0][0]) / 2.0, (ly + pts[0][1]) / 2.0, True))
        poly = [(pts[0][0], pts[0][1])]
        cur = poly[0]
        i, n = 1, len(pts)
        while i <= n:
            p = pts[i % n]
            if p[2]:
                poly.append((p[0], p[1]))
                i += 1
            else:
                nx, ny, _ = pts[(i + 1) % n]
                for s in range(1, steps + 1):
                    t = s / float(steps)
                    mt = 1.0 - t
                    poly.append((mt * mt * cur[0] + 2 * mt * t * p[0] + t * t * nx,
                                 mt * mt * cur[1] + 2 * mt * t * p[1] + t * t * ny))
                cur = (nx, ny)
                i += 2
        polys.append(poly)
    return polys


def load_monogram():
    """-> (polygons in a unit box with y up, aspect = w/h, font name)"""
    for path in FONT_CANDIDATES:
        if not os.path.exists(path):
            continue
        try:
            f = TrueType(path)
            polys = flatten(f.contours(f.glyph_id(GLYPH)), steps=10)
        except Exception:
            continue
        if not polys:
            continue
        xs = [p[0] for poly in polys for p in poly]
        ys = [p[1] for poly in polys for p in poly]
        x0, x1, y0, y1 = min(xs), max(xs), min(ys), max(ys)
        if x1 <= x0 or y1 <= y0:
            continue
        norm = [[((px - x0) / (x1 - x0), (py - y0) / (y1 - y0)) for (px, py) in poly]
                for poly in polys]
        return norm, (x1 - x0) / float(y1 - y0), f.name
    raise SystemExit("no usable font found; tried:\n  " + "\n  ".join(FONT_CANDIDATES))


def stem_ratio(polys):
    """Thickness of the monogram's horizontal bar as a fraction of its
    height, measured by casting a vertical ray through the middle of the
    glyph. This is the number that makes "bold" checkable rather than a
    matter of opinion (reference focus-gold-z.png Z: 0.226)."""
    ys = []
    for poly in polys:
        n = len(poly)
        for i in range(n):
            ax, ay = poly[i]
            bx, by = poly[(i + 1) % n]
            if (ax <= 0.5 < bx) or (bx <= 0.5 < ax):
                ys.append(ay + (0.5 - ax) / (bx - ax) * (by - ay))
    ys.sort()
    spans = [(ys[i], ys[i + 1]) for i in range(0, len(ys) - 1, 2)]
    return (spans[0][1] - spans[0][0]) if spans else 0.0


# ------------------------------------------------------------ rasterisation
def clamp01(v):
    return 0.0 if v < 0.0 else (1.0 if v > 1.0 else v)


def clamp255(v):
    return 0.0 if v < 0.0 else (255.0 if v > 255.0 else v)


def disc_cov(px, py, cx, cy, r):
    """Coverage of a disc from its signed distance: a linear 1px ramp
    centred on the edge (the standard SDF antialiasing)."""
    return clamp01(0.5 - (math.hypot(px - cx, py - cy) - r))


def monogram_coverage(size, r_inner, margin, polys, aspect, sub=6):
    """Coverage grid for the fitted glyph.

    sub sub-scanlines per pixel row, each resolved exactly in x, so edges
    are analytically antialiased horizontally and 1/sub-sampled vertically.
    Fills by the nonzero winding rule, which handles multi-contour faces.
    """
    h = 2.0 * r_inner * (1.0 - margin) / math.sqrt(1.0 + aspect * aspect)
    w = aspect * h
    # the fitted box must sit inside the disc -- corners are the binding case
    assert (w * 0.5) ** 2 + (h * 0.5) ** 2 <= r_inner ** 2 + 1e-9, \
        "monogram overflows the inner ring at %dpx" % size
    x0 = size * 0.5 - w * 0.5
    y0 = size * 0.5 - h * 0.5

    edges = []
    for poly in polys:
        pts = [(x0 + nx * w, y0 + (1.0 - ny) * h) for (nx, ny) in poly]
        n = len(pts)
        for i in range(n):
            ax, ay = pts[i]
            bx, by = pts[(i + 1) % n]
            if ay != by:
                edges.append((ax, ay, bx, by))

    cov = [[0.0] * size for _ in range(size)]
    y_from = max(0, int(math.floor(y0)))
    y_to = min(size - 1, int(math.ceil(y0 + h)))
    x_from = max(0, int(math.floor(x0)))
    x_to = min(size - 1, int(math.ceil(x0 + w)))
    for py in range(y_from, y_to + 1):
        row = cov[py]
        for k in range(sub):
            sy = py + (k + 0.5) / sub
            xs = []
            for (ax, ay, bx, by) in edges:
                if (ay <= sy < by) or (by <= sy < ay):
                    xs.append((ax + (sy - ay) / (by - ay) * (bx - ax), 1 if by > ay else -1))
            if not xs:
                continue
            xs.sort()
            wind = 0
            for i in range(len(xs) - 1):
                wind += xs[i][1]
                if wind == 0:
                    continue
                sx0, sx1 = xs[i][0], xs[i + 1][0]
                for px in range(max(x_from, int(math.floor(sx0))),
                                min(x_to, int(math.ceil(sx1))) + 1):
                    ov = min(sx1, px + 1.0) - max(sx0, float(px))
                    if ov > 0.0:
                        row[px] += ov
    for py in range(y_from, y_to + 1):
        for px in range(x_from, x_to + 1):
            cov[py][px] = clamp01(cov[py][px] / sub)
    return cov


def over(dst, src, a):
    """Source-over compositing (non-premultiplied float RGBA, colour 0-255,
    alpha 0-1)."""
    if a <= 0.0:
        return dst
    na = a + dst[3] * (1.0 - a)
    if na <= 0.0:
        return (0.0, 0.0, 0.0, 0.0)
    w = dst[3] * (1.0 - a)
    return ((src[0] * a + dst[0] * w) / na,
            (src[1] * a + dst[1] * w) / na,
            (src[2] * a + dst[2] * w) / na,
            na)


def render(size, polys, aspect):
    """Render one size. Takes no geometry arguments: every size shares the
    same MID_R / INNER_R / MARGIN, so the mark cannot vary between sizes."""
    cx = cy = size * 0.5
    R = size * 0.5
    r_inner = R * INNER_R
    cov = monogram_coverage(size, r_inner, MARGIN, polys, aspect)

    img = []
    for yy in range(size):
        row = []
        py = yy + 0.5
        for xx in range(size):
            px = xx + 0.5
            col = over((0.0, 0.0, 0.0, 0.0), OUTER, disc_cov(px, py, cx, cy, R))
            col = over(col, MID, disc_cov(px, py, cx, cy, R * MID_R))
            col = over(col, INNER, disc_cov(px, py, cx, cy, r_inner))
            col = over(col, ZCOL, cov[yy][xx])
            row.append((int(clamp255(col[0]) + 0.5),
                        int(clamp255(col[1]) + 0.5),
                        int(clamp255(col[2]) + 0.5),
                        int(clamp01(col[3]) * 255.0 + 0.5)))
        img.append(row)
    return img


# ONE geometry, shared by every size -- see "One geometry, every size" above.
# There is deliberately no per-size table here for a size to drift from.
MID_R = 0.705      # rich-gold ring radius, as a fraction of the outer radius
INNER_R = 0.440    # pale-gold centre disc radius (focus reference: 0.439 R)
MARGIN = 0.22      # Z ink-box corner sits this far inside the centre disc

# every size Explorer asks for, all rendered from the geometry above
SIZES = [16, 20, 24, 32, 40, 48, 64, 96, 128, 256]


# --------------------------------------------------------------- encoders
def png_bytes(img):
    h = len(img)
    w = len(img[0])
    raw = b""
    for row in img:
        raw += b"\x00" + b"".join(struct.pack("4B", *px) for px in row)
    comp = zlib.compress(raw, 9)

    def chunk(tag, data):
        c = struct.pack(">I", len(data)) + tag + data
        return c + struct.pack(">I", zlib.crc32(tag + data) & 0xFFFFFFFF)

    ihdr = struct.pack(">IIBBBBB", w, h, 8, 6, 0, 0, 0)
    return (b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", ihdr)
            + chunk(b"IDAT", comp) + chunk(b"IEND", b""))


def bmp_entry(img):
    """ICO BMP entry: BITMAPINFOHEADER + bottom-up BGRA XOR + empty AND mask."""
    h = len(img)
    w = len(img[0])
    header = struct.pack(
        "<IiiHHIIiiII",
        40, w, h * 2, 1, 32, 0,
        w * h * 4 + h * ((w + 31) // 32) * 4,  # XOR + AND sizes
        0, 0, 0, 0,
    )
    xor = b""
    for y in range(h - 1, -1, -1):
        for x in range(w):
            r, g, b, a = img[y][x]
            xor += struct.pack("4B", b, g, r, a)
    andmask = b"\x00" * (((w + 31) // 32) * 4 * h)
    return header + xor + andmask


def ico_bytes(images):
    n = len(images)
    out = struct.pack("<HHH", 0, 1, n)
    offset = 6 + 16 * n
    body = b""
    for img in images:
        w = len(img[0])
        h = len(img)
        # BMP (DIB) is the most broadly compatible encoding for every size
        # the shell asks for; PNG-compressed entries are only reliably read
        # at 256px (Vista+), so that is the one place we use PNG.
        data = png_bytes(img) if w == 256 else bmp_entry(img)
        out += struct.pack("<BBBBHHII", 0 if w == 256 else w,
                           0 if h == 256 else h, 0, 0, 1, 32, len(data), offset)
        body += data
        offset += len(data)
    return out + body


def contact_sheet(images, path, bg=(0x2A, 0x2E, 0x33)):
    """Every size at a readable zoom on a flat mid-dark background. Since all
    sizes share one geometry, this sheet is the check that they really are
    the same mark -- any visible difference between cells is a bug."""
    pad = 12
    # target ~128px cells so every size is shown at a comparable scale; the
    # zoom stays an integer to keep the pixels honest (no resampling)
    cells = [(img, max(1, int(round(128.0 / len(img))))) for img in images]
    W = sum(len(im[0]) * sc + pad for im, sc in cells) + pad
    H = max(len(im) * sc for im, sc in cells) + 2 * pad
    sheet = [[(bg[0], bg[1], bg[2], 255)] * W for _ in range(H)]
    xoff = pad
    for im, sc in cells:
        for y in range(len(im) * sc):
            for x in range(len(im[0]) * sc):
                r, g, b, a = im[y // sc][x // sc]
                if a == 0:
                    continue
                t = a / 255.0
                br, bgc, bb, _ = sheet[pad + y][xoff + x]
                sheet[pad + y][xoff + x] = (int(br * (1 - t) + r * t),
                                            int(bgc * (1 - t) + g * t),
                                            int(bb * (1 - t) + b * t), 255)
        xoff += len(im[0]) * sc + pad
    with open(path, "wb") as f:
        f.write(png_bytes(sheet))


RC_TEMPLATE = """// App icon for focusZ.exe: resource id 2 — the lowest ALIGNED ordinal for
// MAKEINTRESOURCE in Zig (align 2), and the same id focus's own window class
// loads (RESOURCE_ID_FIRST_ICON). Explorer shows the lowest group icon.
//
// GENERATED by gen_icon.py -- do not hand-edit. The stamp below is
// load-bearing, not decoration: zig's rc step watches THIS file only, never
// the .ico it names, so when focusZ.ico was regenerated without touching
// icon.rc the build silently reused the cached resource and the exe kept
// shipping the previous icon. Stamping the digest makes every icon change
// invalidate that cache entry, while an unchanged icon leaves this file
// byte-identical and rebuilds stay cheap.
//
// focusZ.ico: %d bytes, sha256 %s
2 ICON "focusZ.ico"
"""


def write_rc(here, ico):
    """Write icon.rc with a digest stamp of the icon it references."""
    text = RC_TEMPLATE % (len(ico), hashlib.sha256(ico).hexdigest()[:16])
    path = os.path.join(here, "icon.rc")
    # explicit utf-8: the default locale codec is GBK on a zh-CN box and
    # cannot decode the em dash in the header comment
    old = open(path, encoding="utf-8").read() if os.path.exists(path) else None
    if old == text:
        print("icon.rc unchanged (icon identical) -- build cache stays warm")
        return
    with open(path, "w", encoding="utf-8", newline="\n") as f:
        f.write(text)
    print("wrote icon.rc (digest stamp updated -> build cache invalidated)")


def main():
    here = os.path.dirname(os.path.abspath(__file__))
    polys, aspect, font_name = load_monogram()
    stem = stem_ratio(polys)
    print("monogram: '%s' from %s" % (GLYPH, font_name))
    print("  ink box   %.3f wide / tall  (1.000 = square)%s"
          % (aspect, "" if 0.90 <= aspect <= 1.10 else "   <-- NOT approximately square"))
    print("  stem      %.3f of glyph height%s"
          % (stem, "" if stem >= 0.19 else "   <-- NOT a heavy weight"))
    if not (0.90 <= aspect <= 1.10):
        print("  WARNING: pick a heavier/squarer face -- the monogram will not")
        print("           fill the round centre evenly.")
    images = []
    for size in SIZES:
        img = render(size, polys, aspect)
        images.append(img)
        r_in = size * 0.5 * INNER_R
        h = 2.0 * r_in * (1.0 - MARGIN) / math.sqrt(1.0 + aspect * aspect)
        print("rendered %3dpx  inner ring r=%.1fpx  Z %.1fx%.1fpx (%.2f of icon)"
              % (size, r_in, aspect * h, h, h / size))
    ico = ico_bytes(images)
    with open(os.path.join(here, "focusZ.ico"), "wb") as f:
        f.write(ico)
    print("wrote focusZ.ico (%d bytes, sha256 %s)"
          % (len(ico), hashlib.sha256(ico).hexdigest()[:16]))
    write_rc(here, ico)
    with open(os.path.join(here, "focusZ.png"), "wb") as f:
        f.write(png_bytes(images[-1]))
    print("wrote focusZ.png (256px preview)")
    contact_sheet(images, os.path.join(here, "icon_sheet.png"))
    print("wrote icon_sheet.png")


if __name__ == "__main__":
    main()
