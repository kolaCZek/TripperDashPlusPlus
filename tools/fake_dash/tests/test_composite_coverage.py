"""
Regression for the "black wedge at the edge of the screen" bug
(field-reported 2026-06, route Zvoleneves → Slany).

Root cause: `RouteTileCache.gridSide` was EVEN (4). The composite block
is centred on the anchor's tile via

    tlx = floor(fx) - gridSide / 2          (integer division)
    paintOffsetX = bitmap/2 - (fx - tlx) * 256

With an even gridSide the `floor(fx) - gridSide/2 … floor(fx) + gridSide/2 - 1`
bracket is ASYMMETRIC — two tiles of margin on the left/top, only one on
the right/bottom. When the anchor's fractional tile position lands near
the right/bottom edge of its central tile, the painted region of the
composite stops up to a full tile (~785 m at z=15) short of the bitmap
edge on those two sides. At the wide highway zoom (0.8x) the dash frame
reaches past the painted data → the rider sees a black wedge, most
visibly at the end of a route where the last anchor sits offset from
centre.

Fix: gridSide must be ODD (now 5) so the bracket is symmetric (±N) and
every side carries equal margin.

fake_dash can't run Swift / Quartz, so this mirrors the composite
coverage math + the renderer's inverse frame->bitmap mapping in Python
and proves NO frame corner ever lands outside the painted region along a
real captured route. It also greps the Swift source so a future edit
back to an even gridSide fails loudly here.

See `osm-tile-cache-rendering-pitfalls.md` Pitfall 11.
"""

from __future__ import annotations

import math
import re
from pathlib import Path

import pytest


# ---------------------------------------------------------------------------
# Swift constants we mirror. Keep in sync with RouteTileCache.swift /
# MapViewSource.swift; the Swift-source sync tests below assert they still match.
# ---------------------------------------------------------------------------

TILE_PIXELS = 256
ZOOM = 15
STRIDE_M = 700.0
LATERAL_OFFSET_M = 1500.0

# MapViewSource render frame + tunables.
FRAME_W, FRAME_H = 526.0, 300.0
FORWARD_BIAS_FRACTION = 0.28
# Widest zoom the renderer ever uses (highway floor). This is the worst
# case for coverage: the frame covers the most ground, so it reaches
# furthest toward the unpainted composite edge.
MIN_ZOOM = 0.8

EARTH_R = 6_371_000.0


def _repo_root() -> Path:
    return Path(__file__).resolve().parents[3]


def _route_cache_src() -> str:
    return (_repo_root() / "TripperDashPP" / "Map" / "RouteTileCache.swift").read_text(
        encoding="utf-8"
    )


def _map_source_src() -> str:
    return (_repo_root() / "TripperDashPP" / "Map" / "MapViewSource.swift").read_text(
        encoding="utf-8"
    )


def _grid_side_from_swift() -> int:
    m = re.search(r"static let gridSide:\s*Int\s*=\s*(\d+)", _route_cache_src())
    assert m, "could not find gridSide in RouteTileCache.swift"
    return int(m.group(1))


# ---------------------------------------------------------------------------
# Web Mercator mirror (subset of WebMercator.swift).
# ---------------------------------------------------------------------------

def tile_for(lat: float, lon: float, zoom: int = ZOOM) -> tuple[float, float]:
    n = 2.0**zoom
    clamped = max(-85.0511, min(85.0511, lat))
    lr = math.radians(clamped)
    x = (lon + 180.0) / 360.0 * n
    y = (1.0 - math.log(math.tan(lr) + 1.0 / math.cos(lr)) / math.pi) / 2.0 * n
    return x, y


def px_per_deg_lon(zoom: int = ZOOM) -> float:
    return TILE_PIXELS * (2.0**zoom) / 360.0


def px_per_deg_lat(lat: float, zoom: int = ZOOM) -> float:
    n = 2.0**zoom
    probe = 0.0001

    def y(l: float) -> float:
        lr = math.radians(l)
        return (1.0 - math.log(math.tan(lr) + 1.0 / math.cos(lr)) / math.pi) / 2.0 * n

    return -(y(lat + probe) - y(lat - probe)) * TILE_PIXELS / (2.0 * probe)


def haversine(a, b) -> float:
    lat1, lon1 = math.radians(a[0]), math.radians(a[1])
    lat2, lon2 = math.radians(b[0]), math.radians(b[1])
    dlat, dlon = lat2 - lat1, lon2 - lon1
    h = math.sin(dlat / 2) ** 2 + math.cos(lat1) * math.cos(lat2) * math.sin(dlon / 2) ** 2
    return 2 * EARTH_R * math.asin(math.sqrt(h))


def bearing(a, b) -> float:
    lat1, lat2 = math.radians(a[0]), math.radians(b[0])
    dlon = math.radians(b[1] - a[1])
    x = math.sin(dlon) * math.cos(lat2)
    y = math.cos(lat1) * math.sin(lat2) - math.sin(lat1) * math.cos(lat2) * math.cos(dlon)
    return (math.degrees(math.atan2(x, y)) + 360.0) % 360.0


# ---------------------------------------------------------------------------
# Mirror of RouteTileCache.composite() coverage geometry.
# ---------------------------------------------------------------------------

def painted_region(anchor, grid_side: int, zoom: int = ZOOM):
    """Return (xlo, xhi, ylo, yhi, center_px) — the sub-rect of the
    grid*256 bitmap that actually has tile data painted into it, exactly
    as `composite()` lays it out:

        tlx = floor(fx) - grid_side // 2
        paintOffsetX = bitmap/2 - (fx - tlx) * 256
        data spans [paintOffsetX, paintOffsetX + grid_side*256], clipped
        to the bitmap [0, grid_side*256].
    """
    fx, fy = tile_for(*anchor, zoom=zoom)
    bs = grid_side * TILE_PIXELS
    half = grid_side // 2
    tlx = math.floor(fx) - half
    tly = math.floor(fy) - half
    # Swift `.rounded()`: whole-pixel paint offsets (half away from zero).
    rnd = lambda v: math.copysign(math.floor(abs(v) + 0.5), v)
    po_x = rnd(bs / 2 - (fx - tlx) * TILE_PIXELS)
    po_y = rnd(bs / 2 - (fy - tly) * TILE_PIXELS)
    xlo, xhi = max(0.0, po_x), min(bs, po_x + bs)
    ylo, yhi = max(0.0, po_y), min(bs, po_y + bs)
    # `centerPixel`: where the anchor landed (within 0.5 px of the midpoint).
    return xlo, xhi, ylo, yhi, (po_x + (fx - tlx) * TILE_PIXELS, po_y + (fy - tly) * TILE_PIXELS)


def frame_corner_black_count(rider, heading_deg, zoom, anchor, grid_side: int, osm_zoom: int = ZOOM) -> int:
    """Mirror of MapViewSource.drawTileCacheFrame's inverse mapping:
    walk the four frame corners back into composite-bitmap pixel space
    and count how many land OUTSIDE the painted region (= black).

    `zoom` is the renderer's effective zoom (autozoom × bias). `osm_zoom`
    is the OSM tile level the layer was baked at (base 15, coarse 13,
    fine 16) — the renderer reads pxPerDeg from the tile, so the corner
    mapping must use the layer's own pxPerDeg, not the base z=15 value.
    """
    xlo, xhi, ylo, yhi, ctr = painted_region(anchor, grid_side, zoom=osm_zoom)
    pplon = px_per_deg_lon(zoom=osm_zoom)
    pplat = px_per_deg_lat(rider[0], zoom=osm_zoom)
    # tile.center - rider, in bitmap px (Y-DOWN: north = -y).
    dx = (anchor[1] - rider[1]) * pplon
    dy = -(anchor[0] - rider[0]) * pplat
    th = math.radians(heading_deg)
    cos_, sin_ = math.cos(th), math.sin(th)
    puck = (FRAME_W / 2, FRAME_H / 2 + FRAME_H * FORWARD_BIAS_FRACTION)
    black = 0
    for sx, sy in [(0, 0), (FRAME_W, 0), (0, FRAME_H), (FRAME_W, FRAME_H)]:
        # screen -> world offset from puck (undo translate, scale, rotate(-h))
        vx = (sx - puck[0]) / zoom
        vy = (sy - puck[1]) / zoom
        ox = vx * cos_ - vy * sin_
        oy = vx * sin_ + vy * cos_
        bx = ctr[0] + (ox - dx)
        by = ctr[1] + (oy - dy)
        if not (xlo <= bx <= xhi and ylo <= by <= yhi):
            black += 1
    return black


# ---------------------------------------------------------------------------
# Anchor sampling mirror (subset of RouteTileCache).
# ---------------------------------------------------------------------------

def anchors_along(coords, stride=STRIDE_M):
    out = [coords[0]]
    carry = 0.0
    for a, b in zip(coords, coords[1:]):
        seg = haversine(a, b)
        if seg < 1e-6:
            continue
        consumed = -carry
        while consumed + stride <= seg:
            consumed += stride
            t = consumed / seg
            out.append((a[0] + (b[0] - a[0]) * t, a[1] + (b[1] - a[1]) * t))
        carry = seg - consumed
    if haversine(out[-1], coords[-1]) > stride * 0.3:
        out.append(coords[-1])
    return out


def lateral(anchors, off):
    if len(anchors) < 2:
        return []
    avg = sum(a[0] for a in anchors) / len(anchors)
    mlat = 111_320.0
    mlon = 111_320.0 * math.cos(math.radians(avg))
    out = []
    for i in range(len(anchors)):
        p = anchors[max(0, i - 1)]
        n = anchors[min(len(anchors) - 1, i + 1)]
        dx = (n[1] - p[1]) * mlon
        dy = (n[0] - p[0]) * mlat
        L = math.hypot(dx, dy)
        if L < 1e-4:
            out.append(anchors[i])
            continue
        nx = dy / L * off
        ny = -dx / L * off
        out.append((anchors[i][0] + ny / mlat, anchors[i][1] + nx / mlon))
    return out


def build_tiles(mains):
    return (
        [(c, 0) for c in mains]
        + [(c, -1) for c in lateral(mains, -LATERAL_OFFSET_M)]
        + [(c, 1) for c in lateral(mains, LATERAL_OFFSET_M)]
    )


def nearest_main_tile(tiles, rider):
    """Mirror of nearestTile's main-row preference (full-scan branch)."""
    best, best_d = None, float("inf")
    for c, row in tiles:
        if row == 0:
            d = haversine(rider, c)
            if d < best_d:
                best_d, best = d, c
    if best is not None and best_d < 1500:
        return best
    best, best_d = None, float("inf")
    for c, _row in tiles:
        d = haversine(rider, c)
        if d < best_d:
            best_d, best = d, c
    return best if best_d <= 1800 else None  # = RouteTileCache.maxTileCentreDistance


# ---------------------------------------------------------------------------
# A real captured route: Zvoleneves → the field-reported destination
# 50.23338,14.08448 (the exact ride that surfaced the bug). Densely
# sampled so the polyline is realistic; the last segment is intentionally
# short (mirrors the OSRM/MapKit habit of a tiny final hop to the pin).
# ---------------------------------------------------------------------------

ROUTE = [
    (50.25500, 14.13000),
    (50.25200, 14.12200),
    (50.24800, 14.11500),
    (50.24500, 14.10800),
    (50.24200, 14.10100),
    (50.23900, 14.09500),
    (50.23700, 14.09000),
    (50.23550, 14.08750),
    (50.23420, 14.08550),
    (50.23360, 14.08470),
    (50.233466, 14.084274),
    (50.23338469918033, 14.084476161641557),
]


def _route_distance(coords):
    return sum(haversine(a, b) for a, b in zip(coords, coords[1:]))


def _pos_and_heading(coords, dist):
    """Interpolate a rider position + heading at `dist` along `coords`."""
    cum = [0.0]
    for a, b in zip(coords, coords[1:]):
        cum.append(cum[-1] + haversine(a, b))
    total = cum[-1]
    d = max(0.0, min(dist, total))
    pos = coords[-1]
    for i in range(1, len(coords)):
        if cum[i] >= d:
            t = (d - cum[i - 1]) / (cum[i] - cum[i - 1] + 1e-9)
            a, b = coords[i - 1], coords[i]
            pos = (a[0] + (b[0] - a[0]) * t, a[1] + (b[1] - a[1]) * t)
            break
    # heading from a short look-back/look-ahead, skipping degenerate hops
    a = None
    for back in (40, 60, 80, 120):
        cand = _interp(coords, cum, max(0.0, d - back))
        if haversine(cand, pos) > 1.0:
            a = cand
            break
    b = _interp(coords, cum, min(total, d + 10))
    if a is None or haversine(a, b) < 0.5:
        a, b = coords[-2], coords[-1]
    return pos, bearing(a, b)


def _interp(coords, cum, d):
    for i in range(1, len(coords)):
        if cum[i] >= d:
            t = (d - cum[i - 1]) / (cum[i] - cum[i - 1] + 1e-9)
            a, b = coords[i - 1], coords[i]
            return (a[0] + (b[0] - a[0]) * t, a[1] + (b[1] - a[1]) * t)
    return coords[-1]


# ---------------------------------------------------------------------------
# The actual regression assertions.
# ---------------------------------------------------------------------------

def test_even_grid_side_leaves_a_black_wedge():
    """Documents the bug: gridSide=4 (the old value) DOES produce black
    frame corners on this route. If this ever stops being true the test
    below loses its teeth — so we pin the failing case too."""
    mains = anchors_along(ROUTE)
    tiles = build_tiles(mains)
    total = _route_distance(ROUTE)
    black_frames = 0
    samples = 0
    for dm in range(0, int(total) + 1, 10):
        rider, hdg = _pos_and_heading(ROUTE, dm)
        anchor = nearest_main_tile(tiles, rider)
        if anchor is None:
            continue
        samples += 1
        if frame_corner_black_count(rider, hdg, MIN_ZOOM, anchor, grid_side=4) > 0:
            black_frames += 1
    assert samples > 0
    assert black_frames > 0, "expected the even-grid bug to show black corners"


def test_odd_grid_side_fully_covers_every_frame():
    """The fix: with an odd gridSide NO frame corner is ever black,
    anywhere along the route, at the worst-case (widest) zoom."""
    grid = _grid_side_from_swift()
    assert grid % 2 == 1, f"gridSide must be ODD, got {grid}"
    mains = anchors_along(ROUTE)
    tiles = build_tiles(mains)
    total = _route_distance(ROUTE)
    worst = []
    for dm in range(0, int(total) + 1, 5):
        rider, hdg = _pos_and_heading(ROUTE, dm)
        anchor = nearest_main_tile(tiles, rider)
        if anchor is None:
            continue
        n = frame_corner_black_count(rider, hdg, MIN_ZOOM, anchor, grid_side=grid)
        if n > 0:
            worst.append((round(total - dm), n))
    assert not worst, f"black frame corners with gridSide={grid}: {worst[:8]}"


def test_painted_region_is_symmetric_for_odd_grid():
    """The geometric heart of the fix: for an odd gridSide the painted
    margin on the right/bottom equals the left/top (within one tile of
    fractional slack), so neither edge is systematically starved."""
    grid = _grid_side_from_swift()
    bs = grid * TILE_PIXELS
    # Worst fractional placements: anchor tile fraction near 0 and near 1.
    for anchor in [(50.2500, 14.1000), (50.2333, 14.0845), (50.2401, 14.1099)]:
        xlo, xhi, ylo, yhi, ctr = painted_region(anchor, grid)
        left, right = ctr[0] - xlo, xhi - ctr[0]
        top, bottom = ctr[1] - ylo, yhi - ctr[1]
        # Whole-pixel paint offsets: the centre stays within 0.5 px of the midpoint.
        assert abs(ctr[0] - bs / 2) <= 0.5 and abs(ctr[1] - bs / 2) <= 0.5, ctr
        # Each side must reach at least (grid//2 - 1) full tiles from the
        # centre — i.e. the frame (≈260 px half-diagonal at 0.8x) is far
        # inside the painted area on every side.
        min_reach = (grid // 2 - 1) * TILE_PIXELS
        assert left >= min_reach and right >= min_reach, (left, right)
        assert top >= min_reach and bottom >= min_reach, (top, bottom)


# ---------------------------------------------------------------------------
# Swift-source sync — fail loudly if someone reverts the fix.
# ---------------------------------------------------------------------------

def test_swift_grid_side_is_odd():
    grid = _grid_side_from_swift()
    assert grid % 2 == 1, (
        f"RouteTileCache.gridSide must be ODD to keep the composite "
        f"symmetric (black-wedge regression). Found {grid}."
    )
    # Sanity: must still cover the frame at the widest zoom. gridSide=3
    # (768 px) is the practical floor; 5 is the shipped value.
    assert grid >= 5, f"gridSide {grid} too small for full frame coverage at 0.8x zoom"


def test_swift_tile_pixels_derived_from_grid_side():
    """tilePixels must be DERIVED from gridSide so the two can't drift
    (a hardcoded mismatch silently shrinks the painted area)."""
    src = _route_cache_src()
    assert "gridSide * WebMercator.tilePixels" in src, (
        "tilePixels must be derived from gridSide, not hardcoded"
    )


def test_swift_block_uses_floor_not_round():
    """The paint-offset math relies on floor()-based top-left so the
    fraction stays in [0,1); a stray round() would reintroduce asymmetry."""
    src = _route_cache_src()
    assert "Int(floor(fx)) - half" in src
    assert "Int(floor(fy)) - half" in src


# ---------------------------------------------------------------------------
# Multi-zoom quality layers (coarse z=13 overview + fine z=16 detail).
#
# The renderer draws each layer's tile at `currentZoom * 2^(15 - osmZoom)`
# so the on-screen ground scale is identical whichever layer supplied the
# tile (MapViewSource.drawProjectedTile `layerScale`). These tests prove
# each layer FULLY covers the dash frame across the effective-zoom band it
# is selected for (MapViewSource.selectLayer), INCLUDING the hysteresis
# overlap at each handoff, so switching layers never exposes a black
# corner. If someone moves a band edge past a layer's real coverage the
# matching assertion fails loudly here.
# ---------------------------------------------------------------------------

BASE_OSM_ZOOM = 15
COARSE_OSM_ZOOM = 13
FINE_OSM_ZOOM = 16

# Composite grid sides per layer — MUST match the RouteTileCache(...) calls
# in MapViewSource.ensureCoarseLayer / buildFineLayer. Coarse uses a WIDER grid (7) so the
# higher-detail z=13 tiles still blanket the frame at the widest zoom-out.
COARSE_GRID = 7
BASE_GRID = 5
FINE_GRID = 7

# Band edges + hysteresis margin — MUST match MapViewSource.selectLayer.
COARSE_EDGE = 0.85
FINE_EDGE = 1.15
LAYER_MARGIN = 0.08


def _layer_black_frames(osm_zoom: int, grid_side: int, eff_zoom: float) -> tuple[int, int]:
    """Count black-corner frames along the whole route for a layer baked
    at `osm_zoom`, rendered at effective zoom `eff_zoom`. Mirrors the
    renderer's per-layer scale compensation 2^(15 - osm_zoom)."""
    mains = anchors_along(ROUTE)
    tiles = build_tiles(mains)
    total = _route_distance(ROUTE)
    render_zoom = eff_zoom * (2.0 ** (BASE_OSM_ZOOM - osm_zoom))
    black = samples = 0
    for dm in range(0, int(total) + 1, 25):
        rider, hdg = _pos_and_heading(ROUTE, dm)
        anchor = nearest_main_tile(tiles, rider)
        if anchor is None:
            continue
        samples += 1
        if frame_corner_black_count(rider, hdg, render_zoom, anchor,
                                    grid_side=grid_side, osm_zoom=osm_zoom) > 0:
            black += 1
    return black, samples


def test_coarse_layer_covers_wide_zoom_out():
    """Coarse z=13 fully covers the frame from the widest manual zoom-out
    (effective ~0.12 = autozoom floor 0.8 x bias floor 0.15) up through
    the coarse->base handoff (COARSE_EDGE + margin), where base takes over."""
    for eff in [0.12, 0.20, 0.35, 0.55, 0.77, COARSE_EDGE + LAYER_MARGIN]:
        black, samples = _layer_black_frames(COARSE_OSM_ZOOM, COARSE_GRID, eff)
        assert samples > 0
        assert black == 0, f"coarse layer black corners at eff={eff}: {black}/{samples}"


def test_base_layer_covers_its_band_including_handoffs():
    """Base z=15 fully covers from the coarse->base handoff (COARSE_EDGE -
    margin) up to the base->fine handoff (FINE_EDGE + margin). Below the
    lower bound the coarse layer is active; above the upper bound fine is."""
    for eff in [COARSE_EDGE - LAYER_MARGIN, 0.8, 1.2, 1.5, FINE_EDGE + LAYER_MARGIN]:
        black, samples = _layer_black_frames(BASE_OSM_ZOOM, 5, eff)
        assert samples > 0
        assert black == 0, f"base layer black corners at eff={eff}: {black}/{samples}"


def test_fine_layer_covers_close_zoom_in():
    """Fine z=16 fully covers the frame from the base->fine handoff
    (FINE_EDGE - margin) up to the maximum manual zoom-in (bias ceiling
    2.5). Below the handoff base is still active and fully covers."""
    for eff in [FINE_EDGE - LAYER_MARGIN, 2.0, 2.25, 2.5]:
        black, samples = _layer_black_frames(FINE_OSM_ZOOM, FINE_GRID, eff)
        assert samples > 0
        assert black == 0, f"fine layer black corners at eff={eff}: {black}/{samples}"


def test_base_layer_alone_cannot_cover_wide_zoom_out():
    """Proves WHY the coarse layer is needed: base z=15 DOES show black
    corners at the wide manual zoom-out, so a single-layer renderer can't
    satisfy the zoom-out range. This is the regression that motivated the
    coarse overview layer."""
    black, samples = _layer_black_frames(BASE_OSM_ZOOM, 5, 0.12)
    assert samples > 0
    assert black > 0, "expected base layer to black out at wide zoom-out (justifies coarse layer)"


def test_layer_band_edges_match_swift():
    """The Python band edges above must track MapViewSource.selectLayer so
    the coverage proof stays honest if someone retunes the Swift edges."""
    src = (_repo_root() / "TripperDashPP" / "Map" / "MapViewSource.swift").read_text()
    m_coarse = re.search(r"let coarseEdge: CGFloat = ([0-9.]+)", src)
    m_fine = re.search(r"let fineEdge: CGFloat = ([0-9.]+)", src)
    m_margin = re.search(r"let layerMargin: CGFloat = ([0-9.]+)", src)
    assert m_coarse and m_fine and m_margin, "could not find layer band edges in Swift"
    assert abs(float(m_coarse.group(1)) - COARSE_EDGE) < 1e-9, m_coarse.group(1)
    assert abs(float(m_fine.group(1)) - FINE_EDGE) < 1e-9, m_fine.group(1)
    assert abs(float(m_margin.group(1)) - LAYER_MARGIN) < 1e-9, m_margin.group(1)


def _select_layer(layer: str, z: float, bias: float) -> str:
    """Mirror of MapViewSource.selectLayer (hysteresis state machine)."""
    lo, hi = COARSE_EDGE - LAYER_MARGIN, COARSE_EDGE + LAYER_MARGIN
    if layer == "coarse":
        if z > hi or (bias >= 1.0 and z >= lo):
            layer = "fine" if z >= FINE_EDGE else "base"
    elif layer == "base":
        if z < lo:
            layer = "coarse"
        elif z > FINE_EDGE + LAYER_MARGIN:
            layer = "fine"
    elif z < FINE_EDGE - LAYER_MARGIN:
        layer = "coarse" if z <= COARSE_EDGE else "base"
    return layer


def _ride(kmh: float, presses: dict[int, bool], seconds: int = 120):
    """Replay the per-frame zoom loop at 4 fps (decayZoomBias -> targetZoom
    -> lerp in updateZoom, then selectLayer at draw) at a constant speed.
    `presses` maps frame -> zoom_in. Yields (layer, z, bias) per frame."""
    from tests.zoom_bias_mirror import ZoomBias

    zb, fps = ZoomBias(), 4
    speed_zoom = min(max(2.0 - kmh * 0.00923, 0.8), 2.0)
    z, layer = speed_zoom, "base"
    for f in range(seconds * fps):
        now = f / fps
        if f in presses:
            zb.nudge(presses[f], now)
        zb.decay(now)
        target = speed_zoom * zb.bias
        z += (target - z) * (0.22 if target > z else 0.075)
        layer = _select_layer(layer, z, zb.bias)
        yield layer, z, zb.bias


@pytest.mark.parametrize("kmh", [120, 130, 150])
def test_highway_zoom_out_does_not_stick_on_coarse(kmh):
    """Field report 9/2026: one LEFT press on a highway left the map on the
    upscaled z=13 layer ("roads like a splash of paint") until the rider
    zoomed in. Above ~116 km/h autozoom settles below the old coarse exit
    (COARSE_EDGE + margin), so coarse must also be left once the manual
    bias has reverted to neutral."""
    frames = list(_ride(kmh, {0: False}))
    assert any(layer == "coarse" for layer, _, _ in frames), "scenario never reached coarse"
    layer, z, bias = frames[-1]
    assert bias == 1.0 and layer == "base", f"{kmh} km/h: stuck on {layer} at z={z:.2f}"


def test_neutral_bias_exit_never_uses_base_below_its_coverage():
    """LEFT then RIGHT at highway speed snaps the bias back to 1.0 while
    the zoom is still far out; base must not be picked until z is back in
    the band it fully covers (>= COARSE_EDGE - margin), or the rider sees
    black corners for the ~2 s the zoom takes to climb back."""
    for layer, z, _ in _ride(130, {0: False, 8: True}, seconds=60):  # RIGHT 2 s later
        assert layer != "base" or z >= COARSE_EDGE - LAYER_MARGIN, z


def test_swift_coarse_exit_on_neutral_bias():
    src = (_repo_root() / "TripperDashPP" / "Map" / "MapViewSource.swift").read_text()
    assert "if z > coarseEdge + margin || (userZoomBias >= 1.0 && z >= coarseEdge - margin) {" in src


def test_layer_zoom_and_grid_match_swift():
    """The Python mirror's per-layer OSM zoom + composite gridSide MUST
    track MapViewSource so the coverage proof stays honest if someone
    retunes the Swift layers (e.g. bumps coarse detail z=12->13)."""
    src = (_repo_root() / "TripperDashPP" / "Map" / "MapViewSource.swift").read_text()
    m_cz = re.search(r"static let coarseLayerZoom = (\d+)", src)
    m_bz = re.search(r"static let baseLayerZoom = (\d+)", src)
    m_fz = re.search(r"static let fineLayerZoom = (\d+)", src)
    assert m_cz and m_bz and m_fz, "could not find layer zoom constants in Swift"
    assert int(m_cz.group(1)) == COARSE_OSM_ZOOM, m_cz.group(1)
    assert int(m_bz.group(1)) == BASE_OSM_ZOOM, m_bz.group(1)
    assert int(m_fz.group(1)) == FINE_OSM_ZOOM, m_fz.group(1)
    # Coarse composite gridSide is passed explicitly to RouteTileCache in
    # ensureCoarseLayer; assert it matches COARSE_GRID.
    m_cg = re.search(
        r"zoom: MapViewSource\.coarseLayerZoom,\s*\n\s*gridSide: (\d+)", src
    )
    assert m_cg, "could not find coarse gridSide in buildQualityLayers"
    assert int(m_cg.group(1)) == COARSE_GRID, m_cg.group(1)
    # Fine composite gridSide is likewise passed explicitly; assert it
    # matches FINE_GRID (bumped 5->7 so z=16 covers the frame from a
    # lower fineEdge without black corners).
    m_fg = re.search(
        r"zoom: MapViewSource\.fineLayerZoom,\s*\n\s*gridSide: (\d+)", src
    )
    assert m_fg, "could not find fine gridSide in buildQualityLayers"
    assert int(m_fg.group(1)) == FINE_GRID, m_fg.group(1)
    # Every gridSide MUST stay odd (Pitfall 11).
    assert COARSE_GRID % 2 == 1 and BASE_GRID % 2 == 1 and FINE_GRID % 2 == 1


def test_swift_renderer_compensates_layer_scale():
    """The renderer MUST scale currentZoom by 2^(baseZoom - tile.osmZoom)
    or coarse/fine tiles render at the wrong on-screen size."""
    src = (_repo_root() / "TripperDashPP" / "Map" / "MapViewSource.swift").read_text()
    assert "pow(2.0, CGFloat(MapViewSource.baseLayerZoom - tile.osmZoom))" in src, (
        "renderer must compensate per-layer pixel density via 2^(baseZoom - osmZoom)"
    )


# ---------------------------------------------------------------------------
# Multi-heading coverage + per-layer anchor geometry (review A2 / B3 / C9).
#
# The single-heading tests above follow the route's own heading. A rider
# turning, or a route bending between anchors, puts the frame at ANY
# rotation over a composite — so sweep 12 headings at every sample. The
# per-layer geometry (anchor stride + whether the ±lateralOffset wing rows
# are baked) is read from the Swift constructor calls, so this proves what
# actually ships.
# ---------------------------------------------------------------------------

from tests.swift_source import decl_body, strip_comments  # noqa: E402

HEADINGS = range(0, 360, 30)


def _zigzag_route():
    """~30 km of 1.5 km legs alternating NE / SE — a 90° bend every leg,
    so anchors sit on corners as well as mid-leg."""
    lat, lon = 50.10, 14.20
    pts = [(lat, lon)]
    for i in range(20):
        hdg = math.radians(45 if i % 2 == 0 else 135)
        lat += 1500.0 * math.cos(hdg) / 111_320.0
        lon += 1500.0 * math.sin(hdg) / (111_320.0 * math.cos(math.radians(lat)))
        pts.append((lat, lon))
    return pts


ZIGZAG = _zigzag_route()


def _layer_ctor_args(fn_anchor: str) -> tuple[float, bool]:
    """(anchorStride, bakesLateralRows) of the RouteTileCache(...) built in
    the MapViewSource function at `fn_anchor`; absent = base defaults."""
    body = strip_comments(decl_body(_map_source_src(), fn_anchor))
    call = body[body.index("RouteTileCache("):]
    call = call[: call.index(")")]
    m = re.search(r"anchorStride:\s*([0-9_.]+)", call)
    stride = float(m.group(1).replace("_", "")) if m else STRIDE_M
    lateral_rows = "bakesLateralRows: false" not in call
    return stride, lateral_rows


def _layer_tiles(route, stride, lateral_rows):
    """Mirror of RouteTileCache.computeAllAnchors with per-cache geometry."""
    mains = anchors_along(route, stride)
    out = [(c, 0) for c in mains]
    if lateral_rows:
        out += [(c, -1) for c in lateral(mains, -LATERAL_OFFSET_M)]
        out += [(c, 1) for c in lateral(mains, LATERAL_OFFSET_M)]
    return out


def _nearest_layer_tile(tiles, rider, lateral_rows):
    """Mirror of nearestTile's full scan: a main tile within 1500 m, then —
    only for a layer WITH wing rows — any tile within 1800 m."""
    best, best_d = None, float("inf")
    for c, row in tiles:
        d = haversine(rider, c)
        if row == 0 and d < best_d:
            best_d, best = d, c
    if best is not None and best_d < 1500:
        return best
    if not lateral_rows:
        return None
    return nearest_main_tile(tiles, rider)


def _multi_heading_black(route, osm_zoom, grid, stride, lateral_rows, effs, step=25):
    tiles = _layer_tiles(route, stride, lateral_rows)
    total = _route_distance(route)
    riders = []
    for dm in range(0, int(total) + 1, step):
        rider, _ = _pos_and_heading(route, dm)
        anchor = _nearest_layer_tile(tiles, rider, lateral_rows)
        assert anchor is not None, "an on-route rider must always find a tile"
        riders.append((rider, anchor))
    out = {}
    for eff in effs:
        rz = eff * (2.0 ** (BASE_OSM_ZOOM - osm_zoom))
        black = samples = 0
        for rider, anchor in riders:
            for h in HEADINGS:
                samples += 1
                if frame_corner_black_count(rider, h, rz, anchor,
                                            grid_side=grid, osm_zoom=osm_zoom) > 0:
                    black += 1
        out[eff] = (black, samples)
    return out


COARSE_BAND = [0.12, 0.20, 0.35, 0.55, 0.77, COARSE_EDGE, COARSE_EDGE + LAYER_MARGIN]
BASE_BAND = [COARSE_EDGE - LAYER_MARGIN, 0.8, 1.0, FINE_EDGE + LAYER_MARGIN]
# Fine is drawn from FINE_EDGE - margin (1.07, only while zooming out of
# fine) up to the 2.5 bias ceiling.
FINE_BAND = [FINE_EDGE - LAYER_MARGIN, FINE_EDGE, 1.18, FINE_EDGE + LAYER_MARGIN, 1.5, 2.0, 2.5]

# Today's multi-heading black-frame counts for geometry this change leaves
# alone — recorded, not wished away. Base 5x5 / 700 m / wings goes
# cosmetically black at the 0.77-0.8 coarse handoff (the review's C9); fine
# 7x7 / 700 m does the same at its lower hysteresis edge 1.07-1.15, with or
# without wing rows (an on-route rider's tile is always a main-row one).
# Both may only get better. Unlisted zooms must be 0.
BASE_TODAY = {
    "ROUTE": {COARSE_EDGE - LAYER_MARGIN: 4},
    "ZIGZAG": {COARSE_EDGE - LAYER_MARGIN: 38, 0.8: 4},
}
FINE_TODAY = {
    "ROUTE": {FINE_EDGE - LAYER_MARGIN: 24, FINE_EDGE: 2},
    "ZIGZAG": {FINE_EDGE - LAYER_MARGIN: 80, FINE_EDGE: 4},
}


@pytest.mark.parametrize("name,route", [("ROUTE", ROUTE), ("ZIGZAG", ZIGZAG)])
def test_multi_heading_coverage_per_layer(name, route):
    coarse_stride, coarse_wings = _layer_ctor_args("private func ensureCoarseLayer(")
    fine_stride, fine_wings = _layer_ctor_args("private func buildFineLayer(")

    coarse = _multi_heading_black(route, COARSE_OSM_ZOOM, COARSE_GRID,
                                  coarse_stride, coarse_wings, COARSE_BAND)
    assert all(b == 0 for b, _ in coarse.values()), f"coarse black frames: {coarse}"

    base = _multi_heading_black(route, BASE_OSM_ZOOM, BASE_GRID,
                                STRIDE_M, True, BASE_BAND)
    for eff, (b, _) in base.items():
        assert b <= BASE_TODAY[name].get(eff, 0), f"base worse than today at {eff}: {base}"

    fine = _multi_heading_black(route, FINE_OSM_ZOOM, FINE_GRID,
                                fine_stride, fine_wings, FINE_BAND)
    for eff, (b, _) in fine.items():
        assert b <= FINE_TODAY[name].get(eff, 0), f"fine worse than today at {eff}: {fine}"


def _composites_per_km(route, stride, lateral_rows):
    return len(_layer_tiles(route, stride, lateral_rows)) / (_route_distance(route) / 1000.0)


def test_coarse_and_fine_bake_main_row_only():
    """A2 + B3: coarse is 1400 m main-row only, fine 700 m main-row only.
    Fails on the old geometry (both at base 700 m + wings, ~4.4/km)."""
    coarse_args = _layer_ctor_args("private func ensureCoarseLayer(")
    fine_args = _layer_ctor_args("private func buildFineLayer(")
    assert coarse_args == (1400.0, False)
    assert fine_args == (STRIDE_M, False)
    coarse = _composites_per_km(ZIGZAG, *coarse_args)
    fine = _composites_per_km(ZIGZAG, *fine_args)
    base = _composites_per_km(ZIGZAG, STRIDE_M, True)
    assert coarse < 1.0 and fine < 1.6 and base > 4.0, (coarse, fine, base)


def test_base_geometry_defaults_unchanged():
    """Base 700 m / 5x5 / 1500 m wings must stay exactly as-is — widening it
    measurably blacks the frame corners. Every other RouteTileCache(...)
    call relies on these defaults."""
    src = strip_comments(_route_cache_src())
    assert "nonisolated static let stride: CLLocationDistance = 700" in src
    assert "static let lateralOffset: CLLocationDistance = 1500" in src
    assert "nonisolated static let gridSide: Int = 5" in src
    assert "anchorStride: CLLocationDistance = RouteTileCache.stride," in src
    assert "bakesLateralRows: Bool = true" in src
    anchors = decl_body(src, "private func computeAllAnchors(")
    assert "anchorsAlongPolyline(route.polyline, stride: anchorStride)" in anchors
    assert "bakesLateralRows" in anchors


def test_main_only_layer_misses_off_route_and_base_catches_it():
    """A rider 1.6 km off the route: a wingless layer must MISS (its main
    tile is no good there) and the base layer's wing must catch it. Swift
    side: nearestTile bails before the any-tile scan for a wingless layer,
    and drawTileCacheFrame retries base with a full scan."""
    mains = anchors_along(ROUTE)
    off_route = lateral(mains, -1600.0)[3]
    assert _nearest_layer_tile(_layer_tiles(ROUTE, STRIDE_M, False), off_route, False) is None
    assert _nearest_layer_tile(_layer_tiles(ROUTE, STRIDE_M, True), off_route, True) is not None

    nearest = strip_comments(decl_body(_route_cache_src(), "func nearestTile("))
    assert nearest.index("guard bakesLateralRows else { return nil }") < nearest.index(
        "guard bestDist <= Self.maxTileCentreDistance else { return nil }"
    )
    frame = strip_comments(decl_body(_map_source_src(), "private func drawTileCacheFrame("))
    assert "if picked == nil, let base = routeTileCache, base !== cache {" in frame
    assert "picked = base.nearestTile(to: fix.coordinate, hintIndex: nil)" in frame
    assert "drawCache.image(for: refTile, atIndex: idx)" in frame
