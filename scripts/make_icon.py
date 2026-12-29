#!/usr/bin/env python3
"""Draw the bloodradio app icon (1024x1024 RGBA PNG) with no dependencies."""
import math, struct, sys, zlib

S = 1024          # final size
SS = 2            # supersampling factor
N = S * SS

BG = (30, 90, 168)        # blue rounded square
FG = (255, 255, 255)      # white broadcast glyph
RADIUS = 230 * SS


def inside_rounded(x, y):
    cx = min(max(x, RADIUS), N - RADIUS)
    cy = min(max(y, RADIUS), N - RADIUS)
    dx, dy = x - cx, y - cy
    return dx * dx + dy * dy <= RADIUS * RADIUS


def glyph(x, y):
    cx, cy = 512 * SS, 655 * SS
    dx, dy = x - cx, y - cy
    r = math.hypot(dx, dy)
    if r <= 62 * SS:
        return True
    if dy > 0:
        return False
    ang = math.degrees(math.atan2(dx, -dy))  # 0 = straight up, + right
    if abs(ang) > 62:
        return False
    for rad in (175 * SS, 300 * SS, 425 * SS):
        if abs(r - rad) <= 24 * SS:
            return True
    return False


def render():
    rows = []
    for y in range(S):
        row = bytearray()
        for x in range(S):
            bg = fg = tot = 0
            for sy in (0, SS - 1):
                for sx in (0, SS - 1):
                    px, py = x * SS + sx + SS // 2, y * SS + sy + SS // 2
                    tot += 1
                    if not inside_rounded(px, py):
                        continue
                    if glyph(px, py):
                        fg += 1
                    else:
                        bg += 1
            a = bg + fg
            if a == 0:
                row += bytes((0, 0, 0, 0))
                continue
            r = (BG[0] * bg + FG[0] * fg) // a
            g = (BG[1] * bg + FG[1] * fg) // a
            b = (BG[2] * bg + FG[2] * fg) // a
            row += bytes((r, g, b, a * 255 // tot))
        rows.append(bytes(row))
    return rows


def chunk(tag, data):
    return struct.pack(">I", len(data)) + tag + data + struct.pack(">I", zlib.crc32(tag + data) & 0xFFFFFFFF)


def png(rows):
    raw = b"".join(b"\x00" + r for r in rows)
    ihdr = struct.pack(">IIBBBBB", S, S, 8, 6, 0, 0, 0)
    return b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", ihdr) + chunk(b"IDAT", zlib.compress(raw, 9)) + chunk(b"IEND", b"")


if __name__ == "__main__":
    out = sys.argv[1] if len(sys.argv) > 1 else "assets/appicon.png"
    with open(out, "wb") as f:
        f.write(png(render()))
    print("wrote", out)
