"""
`PolylineMath.stepVertices` / `nextStepIndex`: the mapping of each
MKRoute.Step's start onto the route polyline that decides which maneuver is
surfaced next, and the road distance to it.

Field bug (Slaný, 6/2026 ride): the first vertex within 5 m was taken with a
shared cursor. Vertices sit 10-30 m apart, so a step without one that close ran
the cursor to the end, two close junctions fell on one vertex, and a junction
was dropped from the instructions. Audit 12/2026: the nearest-vertex search
that replaced it gave up after 8 vertices, so the turn at the end of a
switchback leg was lost.

The rules run in `StepVertexTests` on the real code. Here: the mirror
`test_leg_tail_maneuver` rides on, and the source guards.
"""

from __future__ import annotations

import math
from pathlib import Path
from typing import Optional, Sequence

from tests.swift_source import decl_body, strip_comments


EARTH_R = 6_371_000.0


def haversine(a: tuple[float, float], b: tuple[float, float]) -> float:
    """Mirror of `PolylineMath.haversine` (metres between two lat/lon)."""
    lat1, lat2 = math.radians(a[0]), math.radians(b[0])
    dlat = math.radians(b[0] - a[0])
    dlon = math.radians(b[1] - a[1])
    h = math.sin(dlat / 2) ** 2 + math.cos(lat1) * math.cos(lat2) * math.sin(dlon / 2) ** 2
    return 2 * EARTH_R * math.asin(min(1.0, math.sqrt(h)))


# Must match the constants in `PolylineMath`.
STEP_OFFSET_WEIGHT = 0.02
STEP_MATCH_M = 50.0


def straight_lengths(route_points, step_starts) -> list[float]:
    """Step lengths for the nearly straight routes below: start to next start
    (the last one to the end of the route), 0 for an empty step."""
    out = []
    for i, start in enumerate(step_starts):
        later = [s for s in step_starts[i + 1:] if s is not None]
        out.append(0.0 if start is None
                   else haversine(start, later[0] if later else route_points[-1]))
    return out


def step_vertices(route_points: Sequence[tuple[float, float]],
                  step_starts: Sequence[Optional[tuple[float, float]]],
                  lengths: Optional[Sequence[float]] = None) -> list[Optional[int]]:
    """Faithful mirror of `PolylineMath.stepVertices(on:starts:lengths:)`.
    A None start models a step with an EMPTY polyline."""
    if not route_points:
        return [None] * len(step_starts)
    if lengths is None:
        lengths = straight_lengths(route_points, step_starts)
    n = len(route_points)
    along = [0.0]
    for i in range(1, n):
        along.append(along[-1] + haversine(route_points[i - 1], route_points[i]))

    out: list[Optional[int]] = []
    cursor, expected = 0, 0.0
    for start, length in zip(step_starts, lengths):
        if start is None:
            out.append(None)
        else:
            best, best_m, best_cost = cursor, float("inf"), float("inf")
            for i in range(cursor, n):
                offset = (along[i] - expected) * STEP_OFFSET_WEIGHT
                if offset >= best_cost:
                    break
                metres = haversine(route_points[i], start)
                if metres + abs(offset) < best_cost:
                    best, best_m, best_cost = i, metres, metres + abs(offset)
            if best_m <= STEP_MATCH_M:
                expected = along[best]
            cursor = min(best + 1, n - 1)
            out.append(best)
        expected += length
    return out


def next_step_index(route_points: Sequence[tuple[float, float]],
                    step_starts: Sequence[Optional[tuple[float, float]]],
                    segment_index: int,
                    lengths: Optional[Sequence[float]] = None) -> int | None:
    """Mirror of `nextStepIndex(in: stepVertices, afterPolylineIndex:)`."""
    for i, v in enumerate(step_vertices(route_points, step_starts, lengths)):
        if v is not None and v > segment_index:
            return i
    return None


def road_distance(route_points, segment_index: int, end_index: Optional[int],
                  coord: tuple[float, float]) -> float:
    """Mirror of `PolylineMath.remainingDistance(on:from:to:currentCoord:)`."""
    end = len(route_points) - 1 if end_index is None else min(end_index, len(route_points) - 1)
    if segment_index >= end:
        return 0.0
    return haversine(coord, route_points[segment_index + 1]) + sum(
        haversine(route_points[i], route_points[i + 1]) for i in range(segment_index + 1, end))


# ----------------------------------------------------------------------
# Swift-source drift guards.
# ----------------------------------------------------------------------

def _polyline_math_src() -> str:
    here = Path(__file__).resolve()
    repo_root = here.parents[3]
    swift = repo_root / "TripperDashPP" / "Navigation" / "PolylineMath.swift"
    return swift.read_text(encoding="utf-8")


def _navigator_src() -> str:
    repo_root = Path(__file__).resolve().parents[3]
    return (repo_root / "TripperDashPP" / "Navigation" / "ActiveNavigator.swift").read_text(encoding="utf-8")


def test_swift_maps_steps_like_the_mirror():
    src = strip_comments(_polyline_math_src())
    assert f"stepOffsetWeight = {STEP_OFFSET_WEIGHT}" in src
    assert f"stepMatchMeters: CLLocationDistance = {STEP_MATCH_M:.0f}" in src
    body = decl_body(src, "static func stepVertices(on polyline")
    assert "let offset = (along[i] - expected) * stepOffsetWeight" in body
    assert "let cost = meters + abs(offset)" in body
    assert "if bestMeters <= stepMatchMeters { expected = along[best] }" in body
    # Two steps never collapse onto one vertex.
    assert "cursor = min(best + 1, coords.count - 1)" in body
    # Neither the 5 m walk nor the "give up while it gets farther" rule.
    assert "pointIdx" not in src and "risingStreak" not in src


def test_swift_navigator_uses_road_distance_and_a_map_per_route():
    nav = strip_comments(_navigator_src())
    ingest = decl_body(nav, "func ingest(fix: Fix)")
    assert "PolylineMath.nextStepIndex(in: stepVertices, afterPolylineIndex: segIdx)" in ingest
    dist = ingest[ingest.index("self.distanceToNextStep = "):]
    dist = " ".join(dist[: dist.index("\n            )")].split())
    assert dist == ("self.distanceToNextStep = PolylineMath.remainingDistance( on: route.polyline, "
                    "from: segIdx, to: stepVertices[stepIdx], currentCoord: coord")
    # The map hangs on `activeRoute` itself: start, leg advance, reroute,
    # alternative, edit, Google (nil) and stop can't leave the old route's.
    prop = decl_body(nav, "private(set) var activeRoute: MKRoute?")
    assert "didSet { stepVertices = activeRoute.map { PolylineMath.stepVertices(in: $0) } ?? [] }" in prop
    assert nav.count("stepVertices = ") == 1, "a second place writes the map"


# ----------------------------------------------------------------------
# Empty-step-polyline crash guard (field crash, 8/2026): riding off the
# route triggered a reroute whose result carried a step with a ZERO-point
# polyline (MapKit's terminal "arrive" step, and occasionally a fresh
# reroute leg). `step.polyline.points()[0]` reads past the buffer and
# traps — the app crashed the moment the rider left the road. The fix
# skips empty step polylines instead of dereferencing them.
# ----------------------------------------------------------------------

def test_swift_guards_empty_step_polyline():
    """Drift guard: step starts are read through `firstCoordinate`, whose
    `pointCount > 0` check keeps the zero-point `points()[0]` crash away."""
    body = decl_body(_polyline_math_src(), "static func stepVertices(in route: MKRoute)")
    assert "$0.polyline.firstCoordinate" in body and "points()" not in body
    here = Path(__file__).resolve()
    ext = (here.parents[3] / "TripperDashPP" / "UI" / "Navigation" / "RouteLegPolyline.swift").read_text(encoding="utf-8")
    first = decl_body(ext, "var firstCoordinate: CLLocationCoordinate2D?")
    assert first.index("guard pointCount > 0 else { return nil }") < first.index("points()[0]")


def test_swift_active_navigator_never_derefs_a_step_polyline():
    assert "step.polyline.points()[0]" not in _navigator_src(), (
        "raw points()[0] deref is back in ActiveNavigator — off-route "
        "reroute with an empty step polyline will trap again"
    )
