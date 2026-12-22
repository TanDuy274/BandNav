#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""make_me_arrows.py: draw the 24 POSITION arrows, pre-rotated every 15 degrees, for the "sparse background image + arrow moved in place" map (Pillow, runs on a Mac).

Ra:
  watch-app/band-nav/src/common/arrows/me_000.png ... me_345.png   28x28, transparent background, WHITE arrow with BLACK outline (distinct from the blue route colour)
  watch-app/band-nav/src/common/lab_map.png                        212x400, static background for the "Arrow lab" on the debug page (grey roads, blue route,
                                                                    thin red safe-area frame, test circle of radius 60 px)
  watch-app/band-nav/src/common/lab_slide.png                      212x720, static image for the "Slide lab" (prompt 38): grey background, tick + "y=NNN" label every 50 px,
                                                                    red line at y=270 (where the arrow stays still), blue line at y=590 (where the user was at capture time)
me_NNN = arrow rotated NNN degrees clockwise (000 = pointing up). Does not rely on a dynamic `transform: rotate` because it is not verified on Band 10.
Run by hand when the artwork changes, then commit the PNGs (NOT generated at build time):  python3 tools/make_me_arrows.py
Preview:  python3 tools/make_me_arrows.py --preview watch-app/band-nav/preview/me_arrows_preview.png
Written from scratch, no external assets.
"""
import math
import os
import sys

from PIL import Image, ImageDraw

SIZE = 28                    # px on the ring
SS = 16                      # supersampling
ROOT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "watch-app", "band-nav", "src", "common")
OUT = os.path.join(ROOT, "arrows")

# Navigation arrow (coordinates in a 28x28 cell, rotation centre (14,14)): tip on top, two wings, notched bottom.
SHAPE = [(14.0, 1.8), (23.2, 24.6), (14.0, 18.8), (4.8, 24.6)]
OUTLINE = 2.4                # black outline width (px at 28x28), the outline sits OUTSIDE the white shape


def one(angle):
    big = SIZE * SS
    pts = [(x * SS, y * SS) for x, y in SHAPE]
    # black outline: draw the filled shape + a black stroke twice OUTLINE wide (its inner half is then covered by the white shape)
    img = Image.new("RGBA", (big, big), (0, 0, 0, 0))
    d = ImageDraw.Draw(img)
    d.polygon(pts, fill=(0, 0, 0, 255))
    ring = pts + [pts[0]]
    r = OUTLINE * SS
    for (x0, y0), (x1, y1) in zip(ring, ring[1:]):
        n = max(1, int(math.dist((x0, y0), (x1, y1)) / 2))
        for i in range(n + 1):
            x = x0 + (x1 - x0) * i / n
            y = y0 + (y1 - y0) * i / n
            d.ellipse([x - r, y - r, x + r, y + r], fill=(0, 0, 0, 255))
    # white core: shrink the shape around its centre (approximate centroid) to leave room for the black outline
    cx = sum(p[0] for p in pts) / len(pts)
    cy = sum(p[1] for p in pts) / len(pts)
    k = 0.64
    inner = [(cx + (x - cx) * k, cy + (y - cy) * k) for x, y in pts]
    # shift the core so it sits in the middle of the filled shape (shrinking around the top vertex pushes the core down a little)
    d.polygon(inner, fill=(255, 255, 255, 255))
    if angle:
        img = img.rotate(-angle, resample=Image.BICUBIC, center=(big / 2, big / 2))   # PIL rotates COUNTER-clockwise -> minus sign
    return img.resize((SIZE, SIZE), Image.LANCZOS)


def lab_map():
    """Static 212x400 background for the Arrow lab (dark-map style: dark grey background, light grey roads, blue route with white outline)."""
    W, H, S = 212, 400, 4
    img = Image.new("RGB", (W * S, H * S), (38, 40, 44))
    d = ImageDraw.Draw(img)
    road = (74, 77, 84)
    for y in (60, 150, 250, 340):                       # horizontal roads
        d.rectangle([0, (y - 5) * S, W * S, (y + 5) * S], fill=road)
    for x in (30, 106, 182):                            # vertical roads
        d.rectangle([(x - 5) * S, 0, (x + 5) * S, H * S], fill=road)
    route = [(106, 400), (106, 250), (182, 250), (182, 150), (106, 150), (106, 0)]
    pts = [(x * S, y * S) for x, y in route]
    d.line(pts, fill=(255, 255, 255), width=8 * S, joint="curve")
    d.line(pts, fill=(41, 133, 255), width=5 * S, joint="curve")
    # safe-area frame (40..172, 70..380) and the lab test circle (centre (106,200), radius 60)
    red = (255, 82, 82)
    d.rectangle([40 * S, 70 * S, 172 * S, 380 * S], outline=red, width=S)
    d.ellipse([(106 - 60) * S, (200 - 60) * S, (106 + 60) * S, (200 + 60) * S], outline=(255, 179, 0), width=S)
    return img.resize((W, H), Image.LANCZOS)


def lab_slide():
    """212x720 image for the Slide lab: mid-grey background (clearly different from the black screen, so overflow beyond the 400 frame is obvious)."""
    from PIL import ImageFont
    W, H = 212, 720
    img = Image.new("RGB", (W, H), (70, 74, 80))
    d = ImageDraw.Draw(img)
    try:
        font = ImageFont.load_default(size=16)
    except TypeError:
        font = ImageFont.load_default()
    for y in range(0, H, 10):
        long_ = y % 50 == 0
        d.line([(0, y), (W if long_ else 24, y)], fill=(150, 156, 166) if long_ else (110, 116, 126), width=1)
        if long_:
            d.text((30, y + 2), "y=%d" % y, fill=(255, 255, 255), font=font)
    for x in range(0, W, 53):                            # a few vertical ticks to reveal sideways sliding, if any
        d.line([(x, 0), (x, H)], fill=(90, 96, 104), width=1)
    d.line([(0, 270), (W, 270)], fill=(255, 82, 82), width=2)       # where the arrow stays still
    d.line([(0, 590), (W, 590)], fill=(41, 133, 255), width=2)      # where the user was at capture time
    d.text((120, 252), "y=270", fill=(255, 130, 130), font=font)
    d.text((120, 572), "y=590", fill=(120, 180, 255), font=font)
    d.rectangle([0, 0, W - 1, H - 1], outline=(255, 179, 0), width=2)  # orange border: the image edge is clearly visible
    return img


def main():
    os.makedirs(OUT, exist_ok=True)
    ims = {}
    for a in range(0, 360, 15):
        im = one(a)
        im.save(os.path.join(OUT, "me_%03d.png" % a), optimize=True)
        ims[a] = im
    lab_map().save(os.path.join(ROOT, "lab_map.png"), optimize=True)
    lab_slide().save(os.path.join(ROOT, "lab_slide.png"), optimize=True)
    print("Created lab_slide.png 212x720;")
    print("Created 24 arrows 28x28 in", os.path.normpath(OUT), "and lab_map.png 212x400 in", os.path.normpath(ROOT))
    if "--preview" in sys.argv:
        path = sys.argv[sys.argv.index("--preview") + 1]
        cell = 64                                          # enlarge 2x on two backgrounds (dark for the top half, light for the bottom half) to check the outline
        sheet = Image.new("RGBA", (12 * cell, 4 * cell), (60, 64, 70, 255))
        ImageDraw.Draw(sheet).rectangle([0, 2 * cell, 12 * cell, 4 * cell], fill=(214, 216, 220, 255))
        for row in (0, 2):
            for k, a in enumerate(range(0, 360, 15)):
                im = ims[a].resize((SIZE * 2, SIZE * 2), Image.NEAREST)
                sheet.paste(im, ((k % 12) * cell + 4, (row + k // 12) * cell + 4), im)
        os.makedirs(os.path.dirname(os.path.abspath(path)), exist_ok=True)
        sheet.convert("RGB").save(path)
        print("Preview:", path)


if __name__ == "__main__":
    sys.exit(main())
