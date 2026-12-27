"""
Python mirror of GPX import geometry + start-mode logic.

Mirrors two Swift files so the math is pinned without booting Xcode:

  - `TripperDashPP/Navigation/GPXParser.swift`  → GPXGeometry enum
        (haversine, pathLength, Douglas–Peucker reduce, perpendicular
        distance, isValid)
  - `TripperDashPP/Navigation/RouteStartPlanner.swift` → analyze /
        navigable_points

The Swift uses an equirectangular projection for perpendicular distance
(metres) and a great-circle haversine for point-to-point length. Both are
reproduced exactly here so the tests assert against the same numbers the
device computes.

Also includes a minimal GPX parser that mirrors the EXTRACTION PRIORITY
of `GPXImporter.parse` (rte → trk → wpt) so the Python suite can pin the
"which geometry wins" rule against real XML, using only stdlib
xml.etree. The Swift uses a SAX XMLParser; the priority + tolerance rules
are what we mirror, not the parser class.

Keep in sync with GPXParser.swift + RouteStartPlanner.swift.
"""

from __future__ import annotations

import math
import xml.etree.ElementTree as ET
from dataclasses import dataclass, field
from typing import Optional

# ── Mirror of RoutePoint.navigableCap/.editableListThreshold + RouteStartPlanner.promptThresholdMeters ──
# The cap is applied at navigation time (beginPlanningFromSavedRoute), NOT at import.
NAVIGABLE_CAP = 40
STOPS_OVER_CAP = 10   # GPXGeometry.stopsOverCap
EDITABLE_LIST_THRESHOLD = 20
PROMPT_THRESHOLD_M = 300.0

EARTH_R = 6_371_000.0
M_PER_DEG = 111_320.0


@dataclass
class Pt:
    """Mirror of RoutePoint (id omitted — identity not needed in tests)."""
    lat: float
    lon: float
    name: Optional[str] = None


# ─────────────── SwiftUI row-memoisation model ───────────────────────
#
# Models the bug behind "renaming a saved route doesn't refresh the list
# until the sheet is reopened". SwiftUI memoises a child view (SavedRouteRow,
# whose `route` is a `let`) by comparing the OLD and NEW value with `==`.
# If `==` is identity-only (l.id == r.id), a renamed route compares EQUAL
# to its old self, so SwiftUI skips re-rendering the row and the stale name
# sticks. Value-based `==` (the Swift default synthesis, every stored field
# compared) reports "changed", so the row re-renders.
#
# The `mode` argument picks which SavedRoute conformance to model:
#   "value"    → synthesised, all fields  (the FIX)
#   "identity" → custom l.id == r.id       (the original BUG)


class SavedRouteVM:
    """Minimal mirror of SavedRoute's identity + equality for the row test."""

    def __init__(self, route_id: str, name: str, points: tuple = (),
                 distance_m: float = 0.0):
        self.id = route_id
        self.name = name
        self.points = points
        self.distance_m = distance_m

    def _key(self, mode: str):
        if mode == "identity":
            return (self.id,)
        # value-based: every stored property participates (mirrors Swift's
        # synthesised Equatable over id/name/points/distance/…).
        return (self.id, self.name, self.points, self.distance_m)

    def equals(self, other: "SavedRouteVM", mode: str) -> bool:
        return self._key(mode) == other._key(mode)


def swiftui_row_rerenders(old: SavedRouteVM, new: SavedRouteVM, mode: str) -> bool:
    """True if SwiftUI would redraw the row, i.e. it considers old != new.

    SwiftUI redraws a memoised value-typed child only when the new value is
    NOT equal to the previously rendered one.
    """
    return not old.equals(new, mode)


# ─────────────────────────── geometry ───────────────────────────────


def is_valid(lat: float, lon: float) -> bool:
    if not (math.isfinite(lat) and math.isfinite(lon)):
        return False
    return -90 <= lat <= 90 and -180 <= lon <= 180


def haversine(a: Pt, b: Pt) -> float:
    phi1 = math.radians(a.lat)
    phi2 = math.radians(b.lat)
    dphi = math.radians(b.lat - a.lat)
    dlam = math.radians(b.lon - a.lon)
    h = math.sin(dphi / 2) ** 2 + math.cos(phi1) * math.cos(phi2) * math.sin(dlam / 2) ** 2
    return EARTH_R * 2 * math.atan2(math.sqrt(h), math.sqrt(1 - h))


def path_length(pts: list[Pt]) -> float:
    if len(pts) < 2:
        return 0.0
    return sum(haversine(pts[i], pts[i + 1]) for i in range(len(pts) - 1))


def segmented_path_length(pts: list[Pt], segment_starts: list[int]) -> float:
    """Mirror GPXGeometry.pathLength(_:segmentStarts:): out-of-range starts
    ignored, the rest sorted; the jump into each piece isn't counted."""
    cuts = [0, *sorted(s for s in segment_starts if 0 < s < len(pts)), len(pts)]
    return sum(path_length(pts[a:b]) for a, b in zip(cuts, cuts[1:]) if a < b)


def bounding_span(
    coords: list[Pt],
    padding_factor: float = 1.35,
    min_span_degrees: float = 0.004,
) -> Optional[tuple[float, float, float, float]]:
    """Mirror of GPXGeometry.boundingSpan — center + padded lat/lon deltas.

    Returns (center_lat, center_lon, lat_delta, lon_delta) or None for an
    empty input. Antimeridian crossing is intentionally NOT handled (same
    as Swift).
    """
    if not coords:
        return None
    lats = [c.lat for c in coords]
    lons = [c.lon for c in coords]
    min_lat, max_lat = min(lats), max(lats)
    min_lon, max_lon = min(lons), max(lons)
    center_lat = (min_lat + max_lat) / 2
    center_lon = (min_lon + max_lon) / 2
    lat_delta = max((max_lat - min_lat) * padding_factor, min_span_degrees)
    lon_delta = max((max_lon - min_lon) * padding_factor, min_span_degrees)
    return (center_lat, center_lon, lat_delta, lon_delta)


def perpendicular_distance(p: Pt, a: Pt, b: Pt) -> float:
    mid_lat = math.radians((a.lat + b.lat) / 2)
    m_per_deg_lat = M_PER_DEG
    m_per_deg_lon = M_PER_DEG * math.cos(mid_lat)

    ax, ay = a.lon * m_per_deg_lon, a.lat * m_per_deg_lat
    bx, by = b.lon * m_per_deg_lon, b.lat * m_per_deg_lat
    px, py = p.lon * m_per_deg_lon, p.lat * m_per_deg_lat

    dx, dy = bx - ax, by - ay
    len_sq = dx * dx + dy * dy
    if len_sq <= 0:
        return haversine(p, a)
    t = max(0.0, min(1.0, ((px - ax) * dx + (py - ay) * dy) / len_sq))
    proj_x, proj_y = ax + t * dx, ay + t * dy
    ex, ey = px - proj_x, py - proj_y
    return math.sqrt(ex * ex + ey * ey)


def douglas_peucker(points: list[Pt], epsilon: float, forced: set[int]) -> list[Pt]:
    n = len(points)
    if n < 3:
        return list(points)
    keep = [False] * n
    keep[0] = True
    keep[n - 1] = True
    for i in forced:
        if 0 <= i < n:
            keep[i] = True

    def simplify(start: int, end: int) -> None:
        if end <= start + 1:
            return
        max_dist = 0.0
        idx = start
        for i in range(start + 1, end):
            d = perpendicular_distance(points[i], points[start], points[end])
            if d > max_dist:
                max_dist = d
                idx = i
        if max_dist > epsilon:
            keep[idx] = True
            simplify(start, idx)
            simplify(idx, end)

    anchors = [i for i in range(n) if keep[i]]
    for j in range(len(anchors) - 1):
        simplify(anchors[j], anchors[j + 1])

    return [points[i] for i in range(n) if keep[i]]


def evenly_sample(points: list[Pt], cap: int) -> list[Pt]:
    n = len(points)
    if n <= cap or cap < 2:
        return list(points)
    out: list[Pt] = []
    step = (n - 1) / (cap - 1)
    for i in range(cap):
        out.append(points[round(i * step)])
    if out[-1] is not points[-1]:
        out[-1] = points[-1]
    return out


def reduce(points: list[Pt], cap: int = NAVIGABLE_CAP, hard_cap: bool = False) -> list[Pt]:
    n = len(points)
    if n <= cap or cap < 2:
        return list(points)

    forced: set[int] = {0, n - 1}
    for i, p in enumerate(points):
        if p.name:
            forced.add(i)

    if len(forced) >= cap:
        named = [points[i] for i in range(n) if i in forced]
        if hard_cap:
            return evenly_sample(named, cap)
        most = cap + STOPS_OVER_CAP
        if len(named) <= most:
            return named
        if len(named) <= 2 * most:
            return evenly_sample(named, most)
        # Swift maps back by id; the index does that here.
        bare = [Pt(p.lat, p.lon) for p in named]
        index = {id(p): i for i, p in enumerate(bare)}
        return [named[index[id(p)]] for p in reduce(bare, cap)]

    epsilon = 10.0
    kept = douglas_peucker(points, epsilon, forced)
    guard = 0
    while len(kept) > cap and guard < 40:
        epsilon *= 1.6
        kept = douglas_peucker(points, epsilon, forced)
        guard += 1

    if len(kept) > cap:
        kept = evenly_sample(kept, cap)
    return kept


# ─────────────────────── start-mode planner ─────────────────────────


@dataclass
class StartDecision:
    nearest_index: int
    distance_to_first: float
    distance_to_nearest: float
    should_prompt: bool


def analyze(points: list[Pt], rider: Optional[Pt]) -> StartDecision:
    if rider is None or not points:
        return StartDecision(0, 0.0, 0.0, False)

    dist_first = haversine(rider, points[0])
    nearest_idx = 0
    nearest_dist = dist_first
    for i, p in enumerate(points):
        d = haversine(rider, p)
        if d < nearest_dist:
            nearest_dist = d
            nearest_idx = i

    at_destination = len(points) > 1 and haversine(rider, points[-1]) <= PROMPT_THRESHOLD_M
    should_prompt = (nearest_idx > 0 and not at_destination
                     and (dist_first - nearest_dist) > PROMPT_THRESHOLD_M)
    return StartDecision(nearest_idx, dist_first, nearest_dist, should_prompt)


def dropping_reached_start(points: list[Pt], rider: Optional[Pt], is_track: bool = False) -> list[Pt]:
    """Mirror of RouteStartPlanner.droppingReachedStart."""
    if not (len(points) > 1 and rider is not None and haversine(rider, points[0]) <= PROMPT_THRESHOLD_M):
        return list(points)
    if not is_track:
        return list(points[1:])
    first = next((i for i, p in enumerate(points) if haversine(rider, p) > PROMPT_THRESHOLD_M), len(points) - 1)
    return list(points[first:])


def navigable_points(points: list[Pt], mode: str, nearest_index: int) -> list[Pt]:
    if mode == "from_first":
        return list(points)
    if mode == "from_nearest":
        if 0 < nearest_index < len(points):
            return list(points[nearest_index:])
        return list(points)
    raise ValueError(f"unknown mode {mode!r}")


# ─────────────────── GPX extraction-priority mirror ──────────────────


@dataclass
class ParsedGPX:
    name: str
    kind: str  # "track" | "waypoints"
    raw_points: list[Pt] = field(default_factory=list)
    segment_starts: list[int] = field(default_factory=list)


def _local(tag: str) -> str:
    """Strip an XML namespace ('{ns}trkpt' or 'gpx:trkpt' → 'trkpt')."""
    if "}" in tag:
        tag = tag.split("}", 1)[1]
    if ":" in tag:
        tag = tag.split(":", 1)[1]
    return tag


def _points_under(root, *, point_tag: str) -> list[Pt]:
    pts: list[Pt] = []
    for el in root.iter():
        if _local(el.tag) != point_tag:
            continue
        lat = el.get("lat")
        lon = el.get("lon")
        if lat is None or lon is None:
            continue
        try:
            la, lo = float(lat), float(lon)
        except ValueError:
            continue
        if not is_valid(la, lo):
            continue
        name = None
        for child in el:
            if _local(child.tag) == "name" and child.text:
                name = child.text.strip()
                break
        pts.append(Pt(la, lo, name))
    return pts


def parse(gpx_text: str, filename_fallback: Optional[str] = None) -> ParsedGPX:
    """Mirror GPXImporter.parse: rte → trk → wpt priority + name pick."""
    root = ET.fromstring(gpx_text)

    rte_pts = _points_under(root, point_tag="rtept")
    trk_pts = _points_under(root, point_tag="trkpt")
    wpt_pts = _points_under(root, point_tag="wpt")

    segment_starts: list[int] = []
    if rte_pts:
        # Mirror GPXImporter: a sparse <rte> (<= threshold) is a stop list
        # (.waypoints, dash shows next-stop ETA); a dense one is a traced
        # path (.track). Count only — names are irrelevant.
        kind = "waypoints" if len(rte_pts) <= EDITABLE_LIST_THRESHOLD else "track"
        pts = rte_pts
    elif trk_pts:
        kind, pts = "track", trk_pts
        # Index of each later <trkseg> that adds points (mirrors segmentStarts).
        # Covers well-formed <trk>/<trkseg>/<trkpt> only: a <trkpt> outside a
        # <trkseg> is counted by Swift but not here.
        n = 0
        for seg in (el for el in root.iter() if _local(el.tag) == "trkseg"):
            if n and (not segment_starts or segment_starts[-1] != n):
                segment_starts.append(n)
            n += len(_points_under(seg, point_tag="trkpt"))
    else:
        kind, pts = "waypoints", wpt_pts

    # Name: <rte><name> / <trk><name> / <metadata><name> → fallback.
    route_name = _first_named_child(root, "rte")
    track_name = _first_named_child(root, "trk")
    meta_name = _first_named_child(root, "metadata")
    fallback = None
    if filename_fallback:
        fallback = filename_fallback.rsplit(".", 1)[0].replace("_", " ")
    name = next(
        (c for c in (route_name, track_name, meta_name, fallback) if c and c.strip()),
        "Imported route",
    )
    return ParsedGPX(name=name, kind=kind, raw_points=pts, segment_starts=segment_starts)


def _first_named_child(root, parent_tag: str) -> Optional[str]:
    for el in root.iter():
        if _local(el.tag) != parent_tag:
            continue
        for child in el:
            if _local(child.tag) == "name" and child.text:
                return child.text.strip()
    return None


def planned_navigable_points(points, mode, nearest_index, kind, rider=None):
    """Mirror AppStatus.savedRoutePlan point selection (used by beginPlanningFromSavedRoute).

    Select the start-mode slice, then — for a `.track` route only — reduce
    to <= NAVIGABLE_CAP significant via-points (Douglas–Peucker) so
    MKDirections stays within Apple's per-leg rate limit. `.waypoints`
    routes are real stops: all kept up to STOPS_OVER_CAP past the cap, evenly
    sampled beyond it. The saved route's own stored points are untouched
    (this is transient nav-time geometry). Apple mode only.
    """
    selected = navigable_points(points, mode, nearest_index)
    if rider is not None:
        selected = dropping_reached_start(selected, rider)
    if kind == "track":
        return reduce(selected, NAVIGABLE_CAP)
    if len(selected) > NAVIGABLE_CAP + STOPS_OVER_CAP:
        return evenly_sample(selected, NAVIGABLE_CAP)
    return selected


def import_route(gpx_text: str, filename: Optional[str] = None):
    """Mirror GPXImporter.importRoute: parse → measure full trace → keep all points.

    Both kinds now keep their FULL point set at import (the Douglas–Peucker
    reduction to NAVIGABLE_CAP moved to navigation time, in
    beginPlanningFromSavedRoute — see reduce()/navigable_points, still
    exercised by the planner tests). So a track round-trips at full
    precision through import/export.
    """
    parsed = parse(gpx_text, filename)
    if not parsed.raw_points:
        raise ValueError("no usable points")
    # Per recorded <trkseg>: a recording gap adds no straight line.
    # A trailing empty <trkseg> leaves a break at the end: drop it.
    starts = [s for s in parsed.segment_starts if s < len(parsed.raw_points)]
    full_distance = segmented_path_length(parsed.raw_points, starts)
    pts = parsed.raw_points
    return {
        "name": parsed.name,
        "kind": parsed.kind,
        "points": pts,
        "total_distance_m": full_distance,
        "segment_starts": starts or None,
        "source_filename": filename,
    }
