#!/usr/bin/env python3
"""Draws Kaimara's wordmark and its K as SVG: heavy slab letters set tight,
original shapes built here from rectangles and four-cornered strokes.
    python3 Scripts/make-brand.py        # writes docs/brand/*.svg
Letters live on a 100-unit cap height, y down."""
import os

T = 17      # slab thickness
TOP, BOT = 0, 100

def rect(x0, y0, x1, y1): return [(x0, y0), (x1, y0), (x1, y1), (x0, y1)]

def K():
    return 114, [
        rect(10, 0, 42, 100),                       # stem
        rect(0, 0, 52, T), rect(0, 100 - T, 52, 100),
        [(36, 58), (72, T - 2), (95, T - 2), (38, 82)],      # arm
        rect(64, 0, 103, T),
        [(54, 64), (72, 41), (108, 100 - T), (76, 100 - T)], # leg, starting on the arm
        rect(67, 100 - T, 114, 100),
    ]

def A():
    return 118, [
        [(42, 0), (58, 0), (31, 100 - T), (14, 100 - T)],    # lighter stroke
        [(42, 0), (72, 0), (106, 100 - T), (74, 100 - T)],   # heavier stroke
        rect(32, 57, 84, 69),                                # bar
        rect(0, 100 - T, 46, 100), rect(62, 100 - T, 118, 100),
    ]

def I():
    return 52, [rect(10, 0, 42, 100), rect(0, 0, 52, T), rect(0, 100 - T, 52, 100)]

def M():
    return 144, [
        rect(10, 0, 38, 100), rect(106, 0, 134, 100),
        rect(0, 0, 38, T), rect(106, 0, 144, T),
        rect(0, 100 - T, 48, 100), rect(96, 100 - T, 144, 100),
        [(12, 0), (44, 0), (82, 86), (64, 86)],              # heavier diagonal
        [(100, 0), (118, 0), (82, 86), (64, 86)],            # lighter diagonal
    ]

def R():
    # The bowl is a ring: an outer shape with a counter cut out (even-odd).
    return 116, [
        rect(10, 0, 42, 100), rect(0, 0, 52, T), rect(0, 100 - T, 52, 100),
        ("ring", (10, 0, 96, 56, 28), (42, T, 66, 56 - 15, 12)),
        [(50, 54), (80, 50), (108, 100 - T), (76, 100 - T)], # leg
        rect(68, 100 - T, 116, 100),
    ]

def rounded_right(x0, y0, x1, y1, r):
    return (f"M{x0},{y0} H{x1 - r} A{r},{r} 0 0 1 {x1},{y0 + r} V{y1 - r} "
            f"A{r},{r} 0 0 1 {x1 - r},{y1} H{x0} Z")

def path(shapes, dx=0.0):
    d = []
    for s in shapes:
        if s[0] == "ring":
            o, i = s[1], s[2]
            d.append(("evenodd", rounded_right(o[0] + dx, o[1], o[2] + dx, o[3], o[4]) + " " +
                      rounded_right(i[0] + dx, i[1], i[2] + dx, i[3], i[4])))
        else:
            d.append(("nonzero", "M" + " L".join(f"{x + dx:g},{y:g}" for x, y in s) + " Z"))
    return d

def svg(parts, width, height, fill, background=None, pad=0):
    out = [f'<svg xmlns="http://www.w3.org/2000/svg" viewBox="{-pad} {-pad} {width + 2 * pad:g} {height + 2 * pad:g}">']
    if background: out.append(f'<rect x="{-pad}" y="{-pad}" width="{width + 2 * pad:g}" height="{height + 2 * pad:g}" fill="{background}"/>')
    out.append(f'<g fill="{fill}" stroke="{fill}" stroke-width="3" stroke-linejoin="round">')
    for rule, d in parts: out.append(f'<path fill-rule="{rule}" d="{d}"/>')
    out.append('</g></svg>')
    return "\n".join(out)

def wordmark(gap=-5):
    """Set tight: neighbouring slabs run into each other, except where two
    upright stems meet (I and M), which would close up into one block."""
    parts, x = [], 0.0
    letters = (K, A, I, M, A, R, A)
    for n, letter in enumerate(letters):
        w, shapes = letter()
        parts += path(shapes, x)
        pair = (letter.__name__, letters[n + 1].__name__) if n + 1 < len(letters) else None
        after = {("I", "M"): 13, ("K", "A"): -9, ("R", "A"): -9, ("A", "I"): -3, ("M", "A"): -4, ("A", "R"): -3}.get(pair, gap)
        x += w + after
    return parts, x - gap

TEAL, SAND, INK, PAPER = "#45706b", "#e9dcc8", "#1b1e25", "#f7f3ec"
here = os.path.join(os.path.dirname(__file__), "..", "docs", "brand")
os.makedirs(here, exist_ok=True)
parts, width = wordmark()
for name, fill, bg in [("kaimara-wordmark", TEAL, None), ("kaimara-wordmark-on-light", TEAL, PAPER), ("kaimara-wordmark-on-dark", SAND, INK)]:
    open(os.path.join(here, name + ".svg"), "w").write(svg(parts, width, 100, fill, bg, pad=0 if bg is None else 26))
kw, kshapes = K()
open(os.path.join(here, "kaimara-k.svg"), "w").write(svg(path(kshapes), kw, 100, TEAL))
# The app icon as a drawing: the K on a warm tile.
tile = (f'<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 512 512"><defs><linearGradient id="g" x1="0" y1="0" x2="0" y2="1">'
        f'<stop offset="0" stop-color="#faf5ed"/><stop offset="1" stop-color="#e8e0d4"/></linearGradient></defs>'
        f'<rect x="51" y="51" width="410" height="410" rx="92" fill="url(#g)"/>'
        f'<g transform="translate(131,138) scale(2.2)" fill="{TEAL}" stroke="{TEAL}" stroke-width="3" stroke-linejoin="round">'
        + "".join(f'<path fill-rule="{r}" d="{d}"/>' for r, d in path(kshapes)) + '</g></svg>')
open(os.path.join(here, "kaimara-icon.svg"), "w").write(tile)
print("wrote", sorted(os.listdir(here)))
