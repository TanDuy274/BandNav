#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""make_arrows.py: draw the 10 turn arrows for the Band Nav quick app (Pillow, runs on a Mac).

Ra:
  watch-app/band-nav/src/common/arrows/<m>.png        150x150, ~20px rounded white stroke, transparent background
  watch-app/band-nav/src/common/arrows/small/<m>.png  48x48 ("Then" row)
<m> is one of: straight, slight-left, left, sharp-left, slight-right, right, sharp-right, uturn, roundabout, arrive.
Run by hand when the artwork changes, then commit the PNGs (NOT generated at build time):  python3 tools/make_arrows.py
Drawn at SS=8 times the resolution; the stroke is a dense chain of round dots (diameter = stroke width) along the path, then downscaled with LANCZOS
(multi-segment ImageDraw.line is avoided because the outer edge of curved segments gets jagged). Written from scratch, no external assets.
Preview of all 10 icons:  python3 tools/make_arrows.py --preview watch-app/band-nav/preview/arrows_preview.png
"""
import math
import os
import sys

from PIL import Image, ImageDraw, ImageOps

SIZE = 150
SS = 8                      # supersampling (>= 4)
STROKE = 20                 # stroke width (px at 150x150)
WHITE = (255, 255, 255, 255)
GRAY = (138, 138, 138, 255)  # #8A8A8A: roundabout ring
OUT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "watch-app", "band-nav", "src", "common", "arrows")


def bez(p0, p1, p2, n=64):
    return [((1 - t) ** 2 * p0[0] + 2 * (1 - t) * t * p1[0] + t * t * p2[0],
             (1 - t) ** 2 * p0[1] + 2 * (1 - t) * t * p1[1] + t * t * p2[1])
            for t in [i / n for i in range(n + 1)]]


def rounded(pts, r):
    """Polyline with corners rounded by a quadratic bezier (max radius r, smaller if the segment is short)."""
    out = [pts[0]]
    for i in range(1, len(pts) - 1):
        a, b, c = pts[i - 1], pts[i], pts[i + 1]
        la, lc = math.dist(a, b), math.dist(b, c)
        k = min(r, la / 2, lc / 2)
        p_in = (b[0] + (a[0] - b[0]) * k / la, b[1] + (a[1] - b[1]) * k / la)
        p_out = (b[0] + (c[0] - b[0]) * k / lc, b[1] + (c[1] - b[1]) * k / lc)
        out += bez(p_in, b, p_out)
    out.append(pts[-1])
    return out


def densify(pts, step=0.4):
    out = [pts[0]]
    for a, b in zip(pts, pts[1:]):
        n = max(1, int(math.dist(a, b) / step))
        out += [(a[0] + (b[0] - a[0]) * i / n, a[1] + (b[1] - a[1]) * i / n) for i in range(1, n + 1)]
    return out


class Canvas:
    def __init__(self):
        self.img = Image.new("RGBA", (SIZE * SS, SIZE * SS), (0, 0, 0, 0))
        self.d = ImageDraw.Draw(self.img)

    def line(self, pts, w=STROKE, color=WHITE):
        """Stroke of width w: stamp round dots of diameter w about 0.4px apart (in the 150x150 frame) along the path."""
        rr = w * SS / 2
        for x, y in densify(pts):
            self.d.ellipse([x * SS - rr, y * SS - rr, x * SS + rr, y * SS + rr], fill=color)

    def head(self, tip, frm, length=36, spread=45, w=STROKE):
        """V-shaped arrow head (two strokes) at tip, pointing from frm to tip."""
        ang = math.atan2(tip[1] - frm[1], tip[0] - frm[0])
        for s in (-1, 1):
            a = ang + math.pi + s * math.radians(spread)
            self.line([tip, (tip[0] + length * math.cos(a), tip[1] + length * math.sin(a))], w)

    def arrow(self, pts, r=26, **kw):
        path = rounded(pts, r)
        self.line(path)
        self.head(pts[-1], pts[-2], **kw)

    def result(self, size=SIZE):
        return self.img.resize((size, size), Image.LANCZOS)


def straight():
    c = Canvas(); c.arrow([(75, 134), (75, 26)]); return c

def left():
    c = Canvas(); c.arrow([(106, 134), (106, 76), (34, 76)]); return c

def slight_left():
    c = Canvas(); c.arrow([(98, 134), (98, 92), (52, 40)], r=30); return c

def sharp_left():
    c = Canvas(); c.arrow([(112, 22), (112, 66), (40, 112)], r=24); return c

def uturn():
    c = Canvas(); c.arrow([(108, 134), (108, 62), (44, 62), (44, 118)], r=34); return c

ROUND_CENTER = (75, 88)     # centre of the roundabout ring in the 150x150 icon (nav.ux puts the exit number here: top = 88 - 20)
ROUND_R = 34                # radius of the ring centre line (68px diameter)


def roundabout(ring_w=6):
    """The familiar roundabout icon: a THIN grey ring (#8A8A8A, ring_w px) with ONE continuous thick white stroke (STROKE px) on top:
    it enters from the bottom going straight up to touch the ring at its lowest point, follows the RIGHT HALF of the ring counter-clockwise
    (right-hand traffic) to the top, then exits straight up, arrow head at the very top. The left half of the ring stays grey only.
    The ring centre is left empty for the exit number (nav.ux). A larger ring_w is used for the 48px version so the grey ring stays visible."""
    c = Canvas()
    cx, cy = ROUND_CENTER
    r = ROUND_R
    # grey ring is drawn first, the white stroke on top
    ring = [(cx + r * math.cos(math.radians(a)), cy + r * math.sin(math.radians(a))) for a in range(0, 361, 1)]
    c.line(ring, ring_w, GRAY)
    # white stroke: bottom -> up to the ring at its lowest point, smoothly into the right half (from 60 degrees to -60 degrees, y points down on screen,
    # i.e. counter-clockwise) -> smoothly out at the top of the ring -> straight up, arrow head at the very top
    def on_ring(deg):
        return (cx + r * math.cos(math.radians(deg)), cy + r * math.sin(math.radians(deg)))
    enter = bez((cx, cy + r + 20), (cx, cy + r), on_ring(60))
    arc = [on_ring(a) for a in range(60, -61, -1)]
    leave = bez(on_ring(-60), (cx, cy - r), (cx, cy - r - 22))
    tip = (cx, 12)
    c.line([(cx, 136), (cx, cy + r + 20)] + enter + arc + leave + [tip])
    c.head(tip, (cx, cy - r), length=32, spread=42)
    return c


def arrive():
    c = Canvas()
    d = c.d
    pole = [(42, 136), (42, 18)]
    c.line(pole)
    # solid flag, edges rounded with an outline stroke
    tri = [(42, 20), (118, 44), (42, 68)]
    d.polygon([(x * SS, y * SS) for x, y in tri], fill=WHITE)
    c.line(tri + [tri[0]], w=12)
    return c


BUILD = {
    "straight": straight,
    "left": left,
    "slight-left": slight_left,
    "sharp-left": sharp_left,
    "uturn": uturn,
    "roundabout": roundabout,
    "arrive": arrive,
}


ORDER = ["straight", "slight-left", "left", "sharp-left", "uturn",
         "slight-right", "right", "sharp-right", "roundabout", "arrive"]


def preview(images, smalls, path):
    """Compose all 10 icons (150 and 48) on a black background for a visual check."""
    cell = 170
    sheet = Image.new("RGBA", (5 * cell, 2 * cell + 70), (0, 0, 0, 255))
    for k, name in enumerate(ORDER):
        im = images[name]
        sheet.paste(im, ((k % 5) * cell + 10, (k // 5) * cell + 10), im)
        sm = smalls[name]
        sheet.paste(sm, (k * 70 + 10, 2 * cell + 10), sm)
    os.makedirs(os.path.dirname(os.path.abspath(path)), exist_ok=True)
    sheet.convert("RGB").save(path)
    print("Preview:", path)


def main():
    os.makedirs(os.path.join(OUT, "small"), exist_ok=True)
    images = {name: fn().result(SIZE) for name, fn in BUILD.items()}
    for side in ("left", "slight-left", "sharp-left"):         # right = horizontal flip of left
        images[side.replace("left", "right")] = ImageOps.mirror(images[side])
    smalls = {}
    for name, im in images.items():
        im.save(os.path.join(OUT, name + ".png"))
        # the small version is redrawn from the large image (LANCZOS) so the strokes stay crisp; roundabout is drawn separately with a thicker grey ring
        if name == "roundabout":
            smalls[name] = roundabout(ring_w=11).result(SIZE).resize((48, 48), Image.LANCZOS)
        else:
            smalls[name] = im.resize((48, 48), Image.LANCZOS)
        smalls[name].save(os.path.join(OUT, "small", name + ".png"))
    print("Created", len(images), "arrows 150x150 + 48x48 in", os.path.normpath(OUT))
    if "--preview" in sys.argv:
        preview(images, smalls, sys.argv[sys.argv.index("--preview") + 1])


if __name__ == "__main__":
    sys.exit(main())
