#!/usr/bin/env python3
"""Draws the app icon, in one place for the app and the website: the menu bar with
"● REC" in it, and below it a desktop with the circles from the website's background.

    tools/icon.py

writes
    screc/AppIcon.icon      for Xcode; light, dark, and one for macOS to colour itself
    screc/Assets.xcassets/DarkIcon.imageset   for the app's own dialogs in dark mode
    docs/icon.svg           light or dark, as the visitor's system is
    docs/live/icon.svg      the same for a browser tab: only the dot in the bar
"""
import json
import math
import pathlib

ROOT = pathlib.Path(__file__).resolve().parent.parent
RED = "#ff4538"

# "REC" in SF Heavy, 1000 units to the em, baseline at 0 (Core Text's outline).
LETTERS = "M53.4 -0.0L53.4 -704.6L358.4 -704.6Q443.8 -704.6 503.3 -677.2Q562.9 -649.7 594.1 -597.6Q625.3 -545.4 625.3 -470.7L625.3 -469.7Q625.3 -402.1 592.7 -347.7Q560.1 -293.3 505.4 -269.3L646.0 -0.0L444.5 -0.0L324.0 -242.5Q322.1 -242.5 320.0 -242.5Q317.8 -242.5 315.6 -242.5L232.6 -242.5L232.6 -0.0ZM232.6 -372.5L338.2 -372.5Q386.2 -372.5 414.3 -399.1Q442.4 -425.6 442.4 -470.4L442.4 -471.3Q442.4 -515.6 413.5 -542.4Q384.6 -569.2 337.3 -569.2L232.6 -569.2ZM715.4 -0.0L715.4 -704.6L1198.3 -704.6L1198.3 -560.3L894.6 -560.3L894.6 -421.5L1180.3 -421.5L1180.3 -286.5L894.6 -286.5L894.6 -144.2L1198.3 -144.2L1198.3 -0.0ZM1622.7 12.5Q1517.2 12.5 1440.2 -31.0Q1363.2 -74.4 1321.6 -156.0Q1280.0 -237.6 1280.0 -352.5L1280.0 -353.0Q1280.0 -468.0 1321.8 -549.3Q1363.6 -630.7 1440.5 -673.9Q1517.5 -717.1 1622.7 -717.1Q1715.1 -717.1 1785.4 -681.0Q1855.8 -644.9 1896.6 -582.6Q1937.5 -520.2 1940.5 -441.0L1940.8 -436.5L1768.0 -436.5L1766.9 -443.5Q1761.4 -480.5 1742.9 -508.6Q1724.4 -536.8 1694.2 -552.7Q1663.9 -568.6 1622.7 -568.6Q1573.7 -568.6 1537.8 -542.9Q1501.9 -517.1 1482.4 -469.1Q1462.8 -421.0 1462.8 -353.4L1462.8 -352.9Q1462.8 -285.1 1482.4 -236.3Q1501.9 -187.6 1538.1 -161.8Q1574.2 -136.0 1623.1 -136.0Q1661.9 -136.0 1692.3 -151.3Q1722.7 -166.7 1742.3 -195.2Q1761.9 -223.7 1768.1 -263.0L1768.8 -268.1L1941.5 -268.1L1941.3 -262.9Q1938.2 -183.9 1896.8 -121.7Q1855.5 -59.4 1785.0 -23.5Q1714.4 12.5 1622.7 12.5Z"
LEFT, WIDTH, HEIGHT = 53.2, 1888.7, 730.0

LOOKS = {
    "light": dict(bar="#f8fafc", line="#7f9cc4", text="#20242d", dot=RED, desk="#3f7fe0", glow=(255, 70, 56, .90),
                  circles=[(36, 120, 214, .80, 150, 940, 800), (120, 225, 255, .60, 880, 800, 480)]),
    "dark": dict(bar="#12161e", line="#000000", text="#f4f6f9", dot=RED, desk="#1f3f8c", glow=(255, 70, 56, .90),
                 circles=[(36, 120, 214, .95, 150, 940, 800), (30, 160, 180, .60, 880, 800, 480)]),
    # Clear and Tinted: macOS only keeps how bright each part is.
    "tinted": dict(bar="#101010", line="#000000", text="#ffffff", dot="#ffffff", desk="#3a3a3a", glow=(255, 255, 255, .55),
                   circles=[(0, 0, 0, .30, 150, 940, 800), (255, 255, 255, .30, 880, 800, 480)]),
}
# Everything is drawn on a canvas of 1024, on which the icon covers 100 to 924.
BAR = 452
SIZE, RIGHT, MIDDLE = 236, 858, 284


def rings(red, green, blue, strength, x, y, radius):
    """Six steps, each fainter, as on the website. Circles on top of each other: every
    one adds what is missing to the strength of its step."""
    out, below = "", 0
    for step in reversed(range(6)):
        wanted = strength * (1 - step / 6) ** 1.5
        out += (f'<circle cx="{x:.1f}" cy="{y}" r="{radius * (step + 1) / 6:.1f}" fill="#{red:02x}{green:02x}{blue:02x}" '
                f'fill-opacity="{1 - (1 - wanted) / (1 - below):.4f}"/>')
        below = wanted
    return out


def badge(look):
    scale = SIZE / 1000
    radius, x = HEIGHT * scale * .57, RIGHT - WIDTH * scale
    centre = x - SIZE * .21 - radius
    return centre, (
        f'<circle cx="{centre:.1f}" cy="{MIDDLE}" r="{radius:.1f}" fill="{look["dot"]}"/>'
        f'<path transform="translate({x - LEFT * scale:.1f} {MIDDLE + HEIGHT * scale / 2 - 3:.1f}) scale({scale})" '
        f'd="{LETTERS}" fill="{look["text"]}"/>')


def layers(look, dot_only=False):
    centre, rec = badge(look)
    if dot_only:
        centre, rec = 512, f'<circle cx="512" cy="292" r="128" fill="{look["dot"]}"/>'
    desk = f'<rect width="1024" height="1024" fill="{look["desk"]}"/>'
    for circle in look["circles"] + [look["glow"] + (centre, MIDDLE, 860)]:
        desk += rings(*circle)
    bar = (f'<rect width="1024" height="{BAR}" fill="{look["bar"]}"/>'
           f'<rect y="{BAR}" width="1024" height="6" fill="{look["line"]}"/>')
    return {"rec": rec, "bar": bar, "desktop": desk}


def svg(body, head=""):
    return (f'<svg xmlns="http://www.w3.org/2000/svg" viewBox="100 100 824 824" width="1024" height="1024">'
            f'{head}{body}</svg>\n')


def shape():
    """The outline of a Mac icon: straight sides, corners that bend gradually."""
    extent, power, steps = 262, 2.55, 40
    corner = []
    for step in range(steps + 1):
        angle = math.pi / 2 * (1 - step / steps)
        x, y = max(math.cos(angle), 0) ** (2 / power), max(math.sin(angle), 0) ** (2 / power)
        corner.append((924 - extent + extent * x, 100 + extent - extent * y))
    flip = lambda sideways, over: [(1024 - x if sideways else x, 1024 - y if over else y) for x, y in corner]
    points = corner + flip(False, True)[::-1] + flip(True, True) + flip(True, False)[::-1]
    return "M" + "L".join(f"{x:.1f} {y:.1f}" for x, y in points) + "Z"


def for_the_web(dot_only=False):
    looks = {name: "".join(reversed(layers(LOOKS[name], dot_only).values())) for name in ("light", "dark")}
    head = ('<style>.dark{display:none}@media (prefers-color-scheme:dark){.dark{display:inline}.light{display:none}}</style>'
            f'<clipPath id="shape"><path d="{shape()}"/></clipPath>')
    return svg('<g clip-path="url(#shape)">' + "".join(f'<g class="{n}">{b}</g>' for n, b in looks.items()) + "</g>", head)


def for_dialogs(folder):
    """The dark one, with the margin around it that macOS leaves, too."""
    folder.mkdir(exist_ok=True)
    body = "".join(reversed(layers(LOOKS["dark"]).values()))
    (folder / "dark.svg").write_text(
        '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 1024 1024" width="256" height="256">'
        f'<defs><clipPath id="shape"><path d="{shape()}"/></clipPath></defs><g clip-path="url(#shape)">{body}</g>'
        f'<path d="{shape()}" fill="none" stroke="#ffffff" stroke-opacity=".22" stroke-width="5"/></svg>\n')
    (folder / "Contents.json").write_text(json.dumps({
        "images": [{"filename": "dark.svg", "idiom": "universal"}], "info": {"author": "xcode", "version": 1},
        "properties": {"preserves-vector-representation": True},
    }, indent=2) + "\n")


def for_xcode(folder):
    assets = folder / "Assets"
    assets.mkdir(parents=True, exist_ok=True)
    for name, look in LOOKS.items():
        for layer, body in layers(look).items():
            (assets / f"{layer}-{name}.svg").write_text(svg(body))
    groups = [{
        "name": layer,
        "layers": [{
            "name": layer, "glass": False,
            "image-name-specializations": [{"value": f"{layer}-light.svg"}] + [
                {"appearance": name, "value": f"{layer}-{name}.svg"} for name in ("dark", "tinted")],
        }],
        "shadow": {"kind": "none", "opacity": 0}, "specular": False,
        "translucency": {"enabled": False, "value": 0},
    } for layer in ("rec", "bar", "desktop")]
    (folder / "icon.json").write_text(json.dumps({
        "fill": {"solid": "srgb:0.24706,0.49804,0.87843,1.00000"},
        "groups": groups, "supported-platforms": {"squares": ["macOS"]},
    }, indent=2) + "\n")


for_xcode(ROOT / "screc/AppIcon.icon")
for_dialogs(ROOT / "screc/Assets.xcassets/DarkIcon.imageset")
(ROOT / "docs/icon.svg").write_text(for_the_web())
(ROOT / "docs/live/icon.svg").write_text(for_the_web(dot_only=True))
