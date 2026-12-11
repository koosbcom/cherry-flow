#!/usr/bin/env python3
# Usage: python3 scripts/make-icon.py Assets/AppIcon-source.png Assets/AppIcon.png Assets/AppIcon.icns [cx cy side]  (needs Pillow)
# cx, cy, side: the square of the source picture to use, in its pixels. Defaults frame the cherry of the current source.
# Builds the macOS icon from the source picture: the Big Sur grid (824 px tile on a 1024 canvas), a continuous-corner tile, a soft shadow.
import sys
from PIL import Image, ImageDraw, ImageFilter
src, out_png, out_icns = sys.argv[1:4]
im = Image.open(src).convert("RGB")
cx, cy, side = (int(v) for v in sys.argv[4:7]) if len(sys.argv) >= 7 else (620, 575, 880)  # around the cherry (source of 2026-12-11)
art = im.crop((cx - side // 2, cy - side // 2, cx + side // 2, cy + side // 2)).resize((824, 824), Image.LANCZOS)
S, n, a = 4, 5.0, 412 * 4                         # supersampled superellipse
m = Image.new("L", (824 * S, 824 * S), 0)
pts = []
import math
for i in range(2000):
    t = 2 * math.pi * i / 2000
    c, s = math.cos(t), math.sin(t)
    pts.append((a + a * math.copysign(abs(c) ** (2 / n), c), a + a * math.copysign(abs(s) ** (2 / n), s)))
ImageDraw.Draw(m).polygon(pts, fill=255)
mask = m.resize((824, 824), Image.LANCZOS)
canvas = Image.new("RGBA", (1024, 1024), (0, 0, 0, 0))
shadow = Image.new("RGBA", (1024, 1024), (0, 0, 0, 0))
shadow.paste((0, 0, 0, 90), (100, 112), mask)
canvas = Image.alpha_composite(canvas, shadow.filter(ImageFilter.GaussianBlur(14)))
tile = art.convert("RGBA"); tile.putalpha(mask)
canvas.alpha_composite(tile, (100, 100))
canvas.save(out_png)
canvas.save(out_icns, sizes=[(16, 16), (32, 32), (64, 64), (128, 128), (256, 256), (512, 512), (1024, 1024)])
