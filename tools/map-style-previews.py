#!/usr/bin/env python3
"""Pictures for Settings -> Map -> Map style (`MapLook.previewImage`).

Draws one place (Bormio, Italy) roughly the way the dash does, in every look,
by day (left) and at night (right). The colour matrices are read from
TileColorTransform.swift, so run it again after changing one:

    python3 tools/map-style-previews.py

Not the Road style: the app draws that one itself (VectorMapPainter.swift), so
its picture is made by hand.

Needs numpy and Pillow. Tiles are kept in ~/.cache/tripperdash-previews.
Map data (c) OpenStreetMap contributors, SRTM; map style (c) OpenTopoMap
(CC-BY-SA).
"""

import json
import math
import re
import time
import urllib.request
from pathlib import Path

import numpy as np
from PIL import Image, ImageDraw

APP = Path(__file__).resolve().parents[1] / "TripperDashPP"
CACHE = Path.home() / ".cache" / "tripperdash-previews"
USER_AGENT = "TripperDashPP-previews/1.0 (https://github.com/kolaCZek/TripperDashPlusPlus)"
TILES = {
    "osm": "https://tile.openstreetmap.org/{z}/{x}/{y}.png",
    "topo": "https://a.tile.opentopomap.org/{z}/{x}/{y}.png",
}
ZOOM = 16
FROM, TO = (46.4665, 10.3745), (46.5285, 10.4530)
START = 1700  # px along the route: town, forest and slopes in one picture

# DashPerspective.swift: frame, puck, ground buffer, camera.
W, H = 526, 300
PUCK = (262, 228)
GROUND = (768, 896)
ANCHOR = (384, 800)
TILT, FOV = 55, 45
SKY_ROW, SKY_FADE = 60, 14


def swift_matrix(name):
    """A matrix of the app (column-major for vImage) as (3x3, bias)."""
    src = (APP / "Map" / "TileColorTransform.swift").read_text("utf-8")
    body = re.search(r"static let " + name + r" = TileColorTransform\(\s*matrix: \[(.*?)\]", src, re.S).group(1)
    m = np.array([int(n) for n in re.findall(r"-?\d+", body)], float).reshape(4, 4) / 256
    return m[:3, :3].T, m[3, :3] * 255


# MapStyle.colorTransform: look -> tiles, day, night.
LOOKS = {
    "standard": ("osm", swift_matrix("contrast"), swift_matrix("darkInvert")),
    "highContrast": ("osm", swift_matrix("highContrast"), swift_matrix("highContrastDark")),
    "muted": ("osm", swift_matrix("muted"), swift_matrix("mutedDark")),
    "openTopoMap": ("topo", (np.eye(3), np.zeros(3)), swift_matrix("topoDark")),
}


def fetch(url, path):
    if not path.exists():
        path.parent.mkdir(parents=True, exist_ok=True)
        req = urllib.request.Request(url, headers={"User-Agent": USER_AGENT})
        path.write_bytes(urllib.request.urlopen(req, timeout=30).read())
        time.sleep(0.15)
    return path


def tile(src, x, y):
    url = TILES[src].format(z=ZOOM, x=x, y=y)
    return Image.open(fetch(url, CACHE / "tiles" / f"{src}-{ZOOM}-{x}-{y}.png")).convert("RGB")


def world_px(lat, lon):
    n = 256 * 2**ZOOM
    return (lon + 180) / 360 * n, (1 - math.asinh(math.tan(math.radians(lat))) / math.pi) / 2 * n


def load_route():
    url = (f"https://router.project-osrm.org/route/v1/driving/{FROM[1]},{FROM[0]};{TO[1]},{TO[0]}"
           "?overview=full&geometries=geojson")
    data = json.loads(fetch(url, CACHE / "route.json").read_text())
    return [world_px(lat, lon) for lon, lat in data["routes"][0]["geometry"]["coordinates"]]


def along(route, px):
    for a, b in zip(route, route[1:]):
        d = math.dist(a, b)
        if px <= d:
            return a[0] + (b[0] - a[0]) * px / d, a[1] + (b[1] - a[1]) * px / d
        px -= d
    return route[-1]


def recolour(img, transform):
    """The matrix, then `TileColorTransform.sharpenInPlace`."""
    m, bias = transform
    a = np.clip(np.asarray(img, float) @ m.T + bias, 0, 255)
    p = np.pad(a, ((1, 1), (1, 1), (0, 0)), "edge")
    a = 2 * a - (p[:-2, 1:-1] + p[2:, 1:-1] + p[1:-1, :-2] + p[1:-1, 2:]) / 4
    return Image.fromarray(np.clip(a, 0, 255).astype("uint8"))


def ground(src, transform, route, night):
    """The flat, heading-up map with the route on it."""
    c, ahead = along(route, START), along(route, START + 130)
    heading = math.atan2(ahead[0] - c[0], c[1] - ahead[1])
    cos, sin = math.cos(heading), math.sin(heading)

    def to_world(x, y):
        dx, dy = x - ANCHOR[0], y - ANCHOR[1]
        return c[0] + dx * cos - dy * sin, c[1] + dx * sin + dy * cos

    corners = [to_world(x, y) for x in (0, GROUND[0]) for y in (0, GROUND[1])]
    xs = [int(p[0] // 256) for p in corners]
    ys = [int(p[1] // 256) for p in corners]
    x0, y0 = min(xs), min(ys)
    mosaic = Image.new("RGB", ((max(xs) - x0 + 1) * 256, (max(ys) - y0 + 1) * 256))
    for x in range(x0, max(xs) + 1):
        for y in range(y0, max(ys) + 1):
            mosaic.paste(tile(src, x, y), ((x - x0) * 256, (y - y0) * 256))
    ox, oy = to_world(0, 0)
    flat = recolour(mosaic, transform).transform(
        GROUND, Image.AFFINE, (cos, -sin, ox - x0 * 256, sin, cos, oy - y0 * 256), Image.BICUBIC)

    k = 3  # drawn larger for smooth edges
    big = flat.resize((GROUND[0] * k, GROUND[1] * k), Image.BICUBIC)
    line = []
    for i in range(400):
        x, y = along(route, START + i * 6)
        dx, dy = x - c[0], y - c[1]
        line.append(((dx * cos + dy * sin + ANCHOR[0]) * k, (-dx * sin + dy * cos + ANCHOR[1]) * k))
    draw = ImageDraw.Draw(big)
    draw.line(line, fill=(178, 178, 178) if night else (70, 70, 70), width=11 * k, joint="curve")
    draw.line(line, fill=(0, 158, 255) if night else (0, 122, 255), width=7 * k, joint="curve")
    return big.resize(GROUND, Image.LANCZOS)


def tilted(flat, night):
    """`DashPerspective.warp` and its sky."""
    pitch, ty = math.radians(90 - TILT), math.tan(math.radians(FOV / 2))
    s, c, tx = math.sin(pitch), math.cos(pitch), ty * W / H
    v_puck = 1 - 2 * PUCK[1] / H
    n_puck = s - v_puck * ty * c
    k = W * n_puck / (2 * tx)
    v = 1 - 2 * (np.arange(H) + 0.5) / H
    n = np.maximum(s - v * ty * c, 1e-3)
    flat_y = -((c + v * ty * s) / n - (c + v_puck * ty * s) / n_puck) * k
    x = np.clip((np.arange(W) + 0.5 - PUCK[0])[None] * (n_puck / n)[:, None] + ANCHOR[0], 0, GROUND[0] - 1.01)
    y = np.clip(np.repeat((flat_y + ANCHOR[1])[:, None], W, 1), 0, GROUND[1] - 1.01)
    x0, y0 = x.astype(int), y.astype(int)
    u, w = (x - x0)[..., None], (y - y0)[..., None]
    a = np.asarray(flat, float)
    out = (a[y0, x0] * (1 - u) + a[y0, x0 + 1] * u) * (1 - w) + (a[y0 + 1, x0] * (1 - u) + a[y0 + 1, x0 + 1] * u) * w
    top, horizon = [np.array(rgb, float) for rgb in
                    (((6, 10, 24), (26, 38, 64)) if night else ((52, 120, 214), (170, 205, 240)))]
    for r in range(SKY_ROW + SKY_FADE):
        t = min(1, r / SKY_ROW)
        sky = min(1, (SKY_ROW + SKY_FADE - r) / SKY_FADE)
        out[r] = out[r] * (1 - sky) + (top * (1 - t) + horizon * t) * sky
    return Image.fromarray(out.astype("uint8"))


def half(look, night, route):
    src, day, dark = LOOKS[look]
    img = tilted(ground(src, dark if night else day, route, night), night).resize((W * 2, H * 2), Image.BICUBIC)
    x, y = PUCK[0] * 2, PUCK[1] * 2
    ImageDraw.Draw(img).polygon([(x, y - 30), (x + 22, y + 22), (x, y + 10), (x - 22, y + 22)],
                                fill=(0, 122, 255), outline=(255, 255, 255), width=4)
    return img.crop((x - 302, 60, x + 302, 580))


def main():
    route = load_route()
    for look in LOOKS:
        out = Image.new("RGB", (1208, 520))
        out.paste(half(look, False, route), (0, 0))
        out.paste(half(look, True, route), (604, 0))
        ImageDraw.Draw(out).line([(604, 0), (604, 520)], fill=(255, 255, 255), width=4)
        name = f"MapStyle-{look}"
        folder = APP / "Assets.xcassets" / f"{name}.imageset"
        folder.mkdir(exist_ok=True)
        out.save(folder / f"{name}.jpg", quality=85, optimize=True)
        (folder / "Contents.json").write_text(json.dumps({
            "images": [{"filename": f"{name}.jpg", "idiom": "universal"}],
            "info": {"author": "xcode", "version": 1},
        }, indent=2) + "\n")


if __name__ == "__main__":
    main()
