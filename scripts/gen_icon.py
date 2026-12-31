#!/usr/bin/env python3
"""Generate a clean 1024x1024 RGBA PNG treemap icon for DiskTree (stdlib only)."""
import math
import struct
import sys
import zlib


def write_png(path: str, w: int, h: int, pixels: bytearray) -> None:
    def chunk(tag: bytes, data: bytes) -> bytes:
        crc = zlib.crc32(tag + data) & 0xFFFFFFFF
        return struct.pack(">I", len(data)) + tag + data + struct.pack(">I", crc)

    raw = bytearray()
    stride = w * 4
    for y in range(h):
        raw.append(0)  # filter byte None
        raw.extend(pixels[y * stride : (y + 1) * stride])

    ihdr = struct.pack(">IIBBBBB", w, h, 8, 6, 0, 0, 0)
    data = (
        b"\x89PNG\r\n\x1a\n"
        + chunk(b"IHDR", ihdr)
        + chunk(b"IDAT", zlib.compress(bytes(raw), 6))
        + chunk(b"IEND", b"")
    )
    with open(path, "wb") as f:
        f.write(data)


def rounded_rect_alpha(x: float, y: float, x0: float, y0: float, x1: float, y1: float, r: float) -> float:
    cx = min(max(x, x0 + r), x1 - r)
    cy = min(max(y, y0 + r), y1 - r)
    dist = math.hypot(x - cx, y - cy)
    if dist <= r - 0.8:
        return 1.0
    if dist >= r + 0.8:
        return 0.0
    return (r + 0.8 - dist) / 1.6


def cushion(x: float, y: float, x0: float, y0: float, x1: float, y1: float, base_rgb: tuple[int, int, int]) -> tuple[float, float, float]:
    w = max(x1 - x0, 1.0)
    h = max(y1 - y0, 1.0)
    u = (x - x0) / w * 2.0 - 1.0
    v = (y - y0) / h * 2.0 - 1.0
    nx = 0.72 * u
    ny = 0.72 * v
    nz = 1.0
    inv = 1.0 / math.sqrt(nx * nx + ny * ny + nz * nz)
    nx, ny, nz = nx * inv, ny * inv, nz * inv
    lx, ly, lz = -0.38, -0.40, 0.835
    dot = max(0.0, nx * lx + ny * ly + nz * lz)
    lum = 0.42 + 0.66 * dot
    return (
        min(255.0, base_rgb[0] * lum),
        min(255.0, base_rgb[1] * lum),
        min(255.0, base_rgb[2] * lum),
    )


def main() -> None:
    out_path = sys.argv[1]
    size = 1024
    pixels = bytearray(size * size * 4)

    # Outer macOS icon squircle margin (leaves clean transparent padding).
    pad = 86.0
    bx0, by0, bx1, by1 = pad, pad, size - pad, size - pad
    outer_r = 192.0

    # Inner treemap tile grid.
    ip = 148.0
    gap = 18.0
    ix0, iy0, ix1, iy1 = ip, ip, size - ip, size - ip
    mid_x = ix0 + (ix1 - ix0) * 0.56
    mid_y_l = iy0 + (iy1 - iy0) * 0.60
    mid_y_r = iy0 + (iy1 - iy0) * 0.40
    mid_x_b = mid_x + gap + (ix1 - (mid_x + gap)) * 0.52

    tiles = [
        # (x0, y0, x1, y1, rgb)
        (ix0, iy0, mid_x - gap * 0.5, mid_y_l - gap * 0.5, (59, 130, 246)),       # blue
        (ix0, mid_y_l + gap * 0.5, mid_x - gap * 0.5, iy1, (45, 212, 191)),       # teal
        (mid_x + gap * 0.5, iy0, ix1, mid_y_r - gap * 0.5, (249, 115, 22)),       # orange
        (mid_x + gap * 0.5, mid_y_r + gap * 0.5, mid_x_b - gap * 0.5, iy1, (168, 85, 247)),  # purple
        (mid_x_b + gap * 0.5, mid_y_r + gap * 0.5, ix1, iy1, (250, 204, 21)),     # amber
    ]
    tile_r = 38.0

    for y in range(size):
        fy = y + 0.5
        row_off = y * size * 4
        for x in range(size):
            fx = x + 0.5
            oa = rounded_rect_alpha(fx, fy, bx0, by0, bx1, by1, outer_r)
            if oa <= 0.0:
                continue
            # Dark charcoal background with subtle top-to-bottom sheen.
            t = (fy - by0) / (by1 - by0)
            r = 28.0 - 8.0 * t
            g = 30.0 - 8.0 * t
            b = 38.0 - 8.0 * t

            # Subtle inner rim highlight.
            inner_a = rounded_rect_alpha(fx, fy, bx0 + 4.0, by0 + 4.0, bx1 - 4.0, by1 - 4.0, outer_r - 4.0)
            if oa > inner_a:
                rim = (1.0 - t) * 0.25 + 0.06
                r = r * (1.0 - rim) + 180.0 * rim
                g = g * (1.0 - rim) + 200.0 * rim
                b = b * (1.0 - rim) + 230.0 * rim

            for tx0, ty0, tx1, ty1, color in tiles:
                ta = rounded_rect_alpha(fx, fy, tx0, ty0, tx1, ty1, tile_r)
                if ta > 0.0:
                    cr, cg, cb = cushion(fx, fy, tx0, ty0, tx1, ty1, color)
                    r = r * (1.0 - ta) + cr * ta
                    g = g * (1.0 - ta) + cg * ta
                    b = b * (1.0 - ta) + cb * ta
                    break

            p = row_off + x * 4
            pixels[p] = int(max(0.0, min(255.0, r)))
            pixels[p + 1] = int(max(0.0, min(255.0, g)))
            pixels[p + 2] = int(max(0.0, min(255.0, b)))
            pixels[p + 3] = int(max(0.0, min(255.0, oa * 255.0)))

    write_png(out_path, size, size, pixels)


if __name__ == "__main__":
    main()
