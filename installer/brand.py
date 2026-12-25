"""Regenerate the DLDM setup header with Pillow and Windows Segoe UI.

Coordinates are design pixels. Supersampling smooths the vector paths before
writing matching 3x RGB resources for the wizard and high-DPI previews.
"""
from math import hypot
from pathlib import Path
import os

from PIL import Image, ImageColor, ImageDraw, ImageFont


OUTPUT = Path(__file__).resolve().parent
FONTS = Path(os.environ.get("WINDIR", r"C:\Windows")) / "Fonts"
WIDTH, HEIGHT, EXPORT = 560, 116, 3
SCALE = EXPORT * 3
SIZE = WIDTH * SCALE, HEIGHT * SCALE
AMBER, INK = "#FFB434", "#372100"


def pt(point):
    return tuple(round(v * SCALE) for v in point)


def points(path):
    return [pt(p) for p in path]


def curve(*nodes):
    """Chain cubic Beziers, each with a pair of control points and an end."""
    assert (len(nodes) - 1) % 3 == 0
    sampled = [nodes[0]]
    for a in range(0, len(nodes)-1, 3):
        for k in range(1, 65):
            t = k / 64
            s = 1-t
            weights = (s**3, 3*s*s*t, 3*s*t*t, t**3)
            sampled.append(tuple(sum(nodes[a+i][axis] * weights[i] for i in range(4))
                                 for axis in range(2)))
    return sampled


def gradient(start, end, top, bottom, horizontal=False):
    x, y = ImageColor.getrgb(start), ImageColor.getrgb(end)
    length = SIZE[int(not horizontal)]
    axis = Image.new("RGB", (length, 1) if horizontal else (1, length))
    def color(i):
        t = max(0, min(1, (i/SCALE - top)/(bottom-top)))
        return tuple(round(a*(1-t) + b*t) for a, b in zip(x, y))
    axis.putdata([color(i) for i in range(length)])
    return axis.resize(SIZE, Image.Resampling.NEAREST)


def render():
    art = gradient("#FFF8E9", "#FFEBBC", 44, 527, horizontal=True)
    d = ImageDraw.Draw(art)

    def circle(x, y, r, fill):
        d.ellipse([pt((x-r, y-r)), pt((x+r, y+r))], fill)

    def stroke(path, width, color):
        d.line(points(path), fill=color, width=round(SCALE*width), joint="curve")
        for x, y in (path[0], path[-1]):
            circle(x, y, width/2, color)

    def shape(path, color, bottom=None):
        if bottom is None:
            d.polygon(points(path), fill=color)
            return
        mask = Image.new("L", SIZE)
        ImageDraw.Draw(mask).polygon(points(path), fill=255)
        levels = [p[1] for p in path]
        art.paste(gradient(color, bottom, min(levels), max(levels)), (0, 0), mask)

    def hill(start, end, *nodes):
        shape(curve(*nodes) + [(WIDTH, HEIGHT), (nodes[0][0], HEIGHT)], start, end)

    def cloud(x, y, w):
        # A continuous cloud contour with a long, quiet base.
        outline = curve((0, 0), (0, -4), (4, -7), (9, -6),
                        (13, -19), (28, -17), (31, -7),
                        (37, -10), (43, -5), (43, 0))
        shape([(x+u*w/43, y+v*w/43) for u, v in outline], "#FFFDFA")
        stroke([(x-3, y), (x+w+5, y)], 2, "#FFFDFA")

    def star(x, y, r, color):
        p = curve((0, -1), (.16, -.3), (.3, -.16), (1, 0))
        outline = []
        for _ in range(4):
            outline.extend((x+u*r, y+v*r) for u, v in p)
            p = [(-v, u) for u, v in p]
        shape(outline, color)

    # Sun and atmosphere, kept to the right to leave a clear text area.
    circle(416, 89, 68, "#FFE7A1")
    circle(416, 89, 54, "#FFDE81")
    circle(416, 89, 39, "#FFF7C7")
    cloud(361, 32, 29)
    cloud(511, 48, 39)
    stroke([(505, 53), (521, 53)], 1.6, "#FFFDF8")
    cloud(389, 74, 20)
    hill("#FFCF71", "#FFDE91", (223, 116), (275, 116), (293, 87), (332, 95),
         (357, 98), (371, 76), (394, 80), (426, 86), (440, 71), (459, 73),
         (493, 83), (514, 52), (560, 60))
    hill("#FFB346", "#FFD470", (253, 116), (287, 114), (328, 87), (357, 91),
         (383, 94), (401, 104), (436, 88), (478, 69), (505, 73), (560, 95))
    hill("#FF9F37", "#FFBC55", (280, 116), (331, 112), (343, 90), (370, 88),
         (406, 84), (427, 114), (473, 100), (517, 87), (526, 79), (560, 78))
    hill("#F48825", "#FAA83A", (311, 116), (341, 110), (370, 97), (396, 101),
         (449, 110), (478, 85), (510, 86), (534, 86), (544, 90), (560, 93))
    hill("#E67623", "#F28C2A", (405, 116), (469, 115), (515, 103), (560, 82))

    # Arc-length dashes keep the loop's cadence constant on tight bends.
    trail = curve((275, 44), (309, 37), (331, 84), (355, 68),
                  (375, 56), (345, 38), (344, 58),
                  (343, 86), (389, 68), (423, 51))
    remaining, drawing, dash = 3.9, True, [trail[0]]
    for a, b in zip(trail, trail[1:]):
        length = hypot(b[0]-a[0], b[1]-a[1])
        while length >= remaining:
            point = tuple(x+(y-x)*(remaining/length) for x, y in zip(a, b))
            if drawing:
                stroke(dash+[point], 1.65, "#E98B24")
            drawing = not drawing
            length -= remaining
            remaining = 3.9 if drawing else 3.7
            a, dash = point, [point]
        remaining -= length
        dash.append(b)
    if drawing:
        stroke(dash, 1.65, "#E98B24")

    # Paper glider. The inner folds are warmer and darker than the sunlit wings.
    tip = (500, 13)
    shape([(401, 37), tip, (439, 76), (428, 49)], "#FFB32E", "#F1801D")
    shape([(401, 37), tip, (428, 49)], "#FFFDF6", "#FFFAE8")
    shape([(428, 49), tip, (439, 76)], "#FFBB36", "#DA621A")
    shape([(439, 76), (440, 53), tip], "#D76713", "#AB4315")
    shape([(439, 76), (440, 53), (457, 60)], "#C74F0C")
    shape([(440, 53), tip, (479, 72)], "#FFFDF9", "#FFF5DB")
    shape([(440, 53), tip, (447, 56)], "#FFF4D0")
    stroke([(402, 37), (499, 13.1)], .75, "#FFFFFF")
    stroke([(440.5, 53.5), (479, 72), (499.8, 13.4)], .72, "#FFD179")
    stroke([(401.5, 37.5), (428, 49.2)], .72, "#FFCC65")

    star(323, 29, 5.5, "#FFAD24")
    star(379, 51, 3.8, "#FFFFFF")
    star(531, 19, 5.2, "#F89E25")
    star(490, 84, 4.6, "#FFF9D9")
    circle(309, 74, 2.2, "#FFBA39")
    circle(396, 19, 1.8, "#F49E26")
    circle(515, 70, 2, "#FFFFFF")

    # The original mark in scripts/build_icon.py uses a 16-unit grid,
    # corner radius 4.8, and round-ended two-unit strokes.
    left, top, size = 25, 26, 64
    unit = size/16
    d.rounded_rectangle([pt((left, top)), pt((left+size, top+size))],
                        round(4.8*unit*SCALE), fill=AMBER)
    def mark(*path):
        coords = [(left+x*unit, top+y*unit) for x, y in path]
        stroke(coords, 2*unit, INK)
        for x, y in coords[1:-1]:
            circle(x, y, unit, INK)
    mark((8, 3.5), (8, 9))
    mark((5, 6), (8, 9), (11, 6))
    mark((4, 10.5), (4, 12), (12, 12), (12, 10.5))

    def label(x, y, text, name, size, color):
        font = ImageFont.truetype(str(FONTS / name), round(size*SCALE))
        d.text(pt((x, y)), text, fill=color, font=font, anchor="lt")
    label(105, 34, "DLDM", "segoeuib.ttf", 32, INK)
    label(106, 69, "Direct Link Download Manager", "seguisb.ttf", 12.3, "#75501E")

    mask = Image.new("L", SIZE)
    ImageDraw.Draw(mask).rounded_rectangle((0, 0, SIZE[0]-1, SIZE[1]-1),
                                           radius=16*SCALE, fill=255)
    result = Image.new("RGB", SIZE, "white")
    result.paste(art, (0, 0), mask)
    return result.resize((WIDTH*EXPORT, HEIGHT*EXPORT), Image.Resampling.LANCZOS)


if __name__ == "__main__":
    image = render()
    image.save(OUTPUT / "banner.png", optimize=True, dpi=(288, 288))
    image.save(OUTPUT / "banner.bmp", dpi=(288, 288))
