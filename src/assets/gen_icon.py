#!/usr/bin/env python
"""Generate focused.ico — the zig-editor app icon.

Design (2026-09-08, rev 2 — "金色同心圆环加中间Z字"):
  circular badge: near-black disc #0D0D0D (editor background), TWO gold
  concentric rings — outer #FFD700 (caret gold), inner #D4AF37 (metallic
  gold) — centered white adapted-Z (equal-weight strokes, flat terminals;
  Zig logo spirit, not a copy). focus's concentric "lens" motif recolored
  to this port's gold-on-black identity.
  Per-size optical tuning: below 32px the inner ring drops out (it would
  turn to mud) — single ring + a proportionally larger Z survives there.

Zero dependencies: software rasterizer with 16x supersampled coverage AA,
PNG (zlib) + ICO (BMP DIB for <=48px, PNG for >=64px) packers.
"""
import math
import struct
import zlib
import os

BG = (0x0D, 0x0D, 0x0D, 0xFF)   # editor background disc
GOLD = (0xFF, 0xD7, 0x00, 0xFF)  # outer ring (caret gold)
GOLD_DIM = (0xD4, 0xAF, 0x37, 0xFF)  # inner concentric ring (metallic gold)
WHITE = (0xFF, 0xFF, 0xFF, 0xFF)  # Z glyph (pure white, per spec)
TRANS = (0, 0, 0, 0)

SS = 16  # supersample factor


def lerp(a, b, t):
    return a + (b - a) * t


def in_disc(px, py, cx, cy, r):
    return (px - cx) ** 2 + (py - cy) ** 2 <= r * r


def z_coverage(px, py, x0, x1, y0, y1, stroke, diag_d):
    """Coverage of the adapted Z: two bars + corner-to-corner diagonal band.
    px,py are sample coords; stroke = bar height; diag_d = horizontal
    thickness of the diagonal band. Flat terminals: bars span [x0,x1]."""
    # top bar
    if y0 <= py < y0 + stroke and x0 <= px < x1:
        return True
    # bottom bar
    if y1 - stroke <= py < y1 and x0 <= px < x1:
        return True
    # diagonal: horizontal band of width diag_d sliding from top-right to
    # bottom-left; at height t (0..1) its left edge is at lerp(x1-d, x0, t)
    span_y = y1 - y0
    if span_y <= 0:
        return False
    t = (py - y0) / span_y
    if t < 0.0 or t >= 1.0:
        return False
    left = lerp(x1 - diag_d, x0, t)
    if left <= px < left + diag_d:
        return True
    return False


def render(size, ring_px, inner_px, inner_r_frac, z_frac, stroke_frac, diag_frac, pad_frac):
    """Render one size. All *_px params are tuned per size (the whole point).
    inner_px = 0 disables the concentric inner ring (small sizes).
    Geometry is evaluated in SUPERSAMPLE space: every coordinate is scaled
    by SS to match the sample grid."""
    z_span = size * z_frac
    stroke = max(2.0, size * stroke_frac) * SS
    diag_d = stroke * diag_frac
    # Z box centered, sits inside the inner ring
    x0 = (size - z_span) / 2.0 * SS
    x1 = x0 + z_span * SS
    y0 = (size - z_span) / 2.0 * SS
    y1 = y0 + z_span * SS

    disc_r = (size * 0.5 - 0.5) * SS
    cx = cy = size * 0.5 * SS
    ring_w = ring_px * SS
    ring_inner = disc_r - ring_w
    # concentric inner ring, centered on inner_r_frac*size, inner_px wide
    inner_w = inner_px * SS
    inner_mid = size * inner_r_frac * SS
    inner_lo = inner_mid - inner_w / 2.0
    inner_hi = inner_mid + inner_w / 2.0

    n = size * SS
    img = [[TRANS] * size for _ in range(size)]
    for yi in range(size):
        for xi in range(size):
            cov = {"disc": 0, "ring": 0, "inner": 0, "z": 0}
            for sy in range(SS):
                py = yi * SS + sy + 0.5
                for sx in range(SS):
                    px = xi * SS + sx + 0.5
                    if not in_disc(px, py, cx, cy, disc_r):
                        continue
                    cov["disc"] += 1
                    if not in_disc(px, py, cx, cy, ring_inner):
                        cov["ring"] += 1  # outer annulus
                        continue
                    if inner_w > 0.0:
                        d = math.hypot(px - cx, py - cy)
                        if inner_lo <= d <= inner_hi:
                            cov["inner"] += 1  # concentric inner ring
                            continue
                    if z_coverage(px, py, x0, x1, y0, y1, stroke, diag_d):
                        cov["z"] += 1  # interior
            total = SS * SS
            if cov["disc"] == 0:
                continue
            # layered composite: disc under rings under Z.
            # Disc/ring/Z samples are DISJOINT, so the disc layer's coverage
            # must exclude ring and Z samples — otherwise ring pixels double-
            # count (BG+GOLD = #FFE40D instead of #FFD700).
            a_bg = (cov["disc"] - cov["ring"] - cov["inner"] - cov["z"]) / total
            a_ring = cov["ring"] / total
            a_inner = cov["inner"] / total
            a_z = cov["z"] / total
            col = [0.0, 0.0, 0.0, 0.0]
            for layer, alpha, c in ((BG, a_bg, BG), (GOLD, a_ring, GOLD), (GOLD_DIM, a_inner, GOLD_DIM), (WHITE, a_z, WHITE)):
                col[0] += c[0] * alpha
                col[1] += c[1] * alpha
                col[2] += c[2] * alpha
                col[3] += c[3] * alpha
            img[yi][xi] = (
                int(min(255, col[0]) + 0.5),
                int(min(255, col[1]) + 0.5),
                int(min(255, col[2]) + 0.5),
                int(min(255, col[3]) + 0.5),
            )
    return img


# per-size optical tuning:
#  (size, ring_px, inner_px, inner_r_frac, z_frac, stroke_frac, diag_ratio, pad)
#  - <48px: single ring, no inner ring (a second ring eats the Z's real
#    estate and turns to mud) — bigger Z wins there
#  - 48px+: two concentric gold rings with a visible black gap between
#    them; Z shrinks to clear the inner ring
PARAMS = [
    (16, 1.0, 0.0, 0.400, 0.62, 0.190, 1.45, 0.0),
    (20, 1.2, 0.0, 0.400, 0.60, 0.175, 1.45, 0.0),
    (24, 1.5, 0.0, 0.400, 0.58, 0.165, 1.42, 0.0),
    (32, 2.0, 0.0, 0.400, 0.58, 0.150, 1.40, 0.0),
    (40, 2.4, 0.0, 0.400, 0.58, 0.140, 1.40, 0.0),
    (48, 3.0, 0.0, 0.400, 0.58, 0.135, 1.40, 0.0),
    (64, 4.0, 2.2, 0.387, 0.46, 0.125, 1.38, 0.0),
    (128, 7.0, 4.0, 0.401, 0.49, 0.120, 1.38, 0.0),
    (256, 13.0, 8.0, 0.407, 0.50, 0.120, 1.38, 0.0),
]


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
    return b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", ihdr) + chunk(b"IDAT", comp) + chunk(b"IEND", b"")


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
    and_row = ((w + 31) // 32) * 4
    andmask = b"\x00" * (and_row * h)
    return header + xor + andmask


def ico_bytes(images):
    n = len(images)
    out = struct.pack("<HHH", 0, 1, n)
    offset = 6 + 16 * n
    body = b""
    for img in images:
        w = len(img[0])
        h = len(img)
        # BMP (DIB) for everything <=128 is the most broadly compatible
        # encoding; PNG-compressed entries are only reliably supported at
        # 256px (Vista+ shells).
        if w == 256:
            data = png_bytes(img)
        else:
            data = bmp_entry(img)
        wb = 0 if w == 256 else w
        hb = 0 if h == 256 else h
        out += struct.pack("<BBBBHHII", wb, hb, 0, 0, 1, 32, len(data), offset)
        body += data
        offset += len(data)
    return out + body


def contact_sheet(images, scale, path):
    """Nearest-neighbor blowup of every size side by side, on a mid-gray
    checker so transparency is visible."""
    pad = 8 * scale
    cell = 256 * scale + pad
    W = sum((len(i[0]) * scale + pad) for i in images) + pad
    H = 256 * scale + 2 * pad
    sheet = [[(((185, 185, 185, 255) if ((x // scale + y // scale) // 8) % 2 == 0 else (225, 225, 225, 255))) for x in range(W)] for y in range(H)]
    xoff = pad
    for img in images:
        for y in range(len(img) * scale):
            sy = y // scale
            for x in range(len(img[0]) * scale):
                sx = x // scale
                r, g, b, a = img[sy][sx]
                if a == 0:
                    continue
                px, py = xoff + x, pad + y
                if a == 255:
                    sheet[py][px] = (r, g, b, 255)
                else:
                    br, bg, bb, ba = sheet[py][px]
                    t = a / 255.0
                    sheet[py][px] = (int(br * (1 - t) + r * t), int(bg * (1 - t) + g * t), int(bb * (1 - t) + b * t), 255)
        xoff += len(img[0]) * scale + pad
    with open(path, "wb") as f:
        f.write(png_bytes(sheet))


def main():
    here = os.path.dirname(os.path.abspath(__file__))
    images = []
    for p in PARAMS:
        img = render(*p)
        images.append(img)
        print(f"rendered {p[0]}px")
    with open(os.path.join(here, "focused.ico"), "wb") as f:
        f.write(ico_bytes(images))
    print("wrote focused.ico")
    contact_sheet(images, 2, os.path.join(here, "icon_sheet.png"))
    print("wrote icon_sheet.png")


if __name__ == "__main__":
    main()
