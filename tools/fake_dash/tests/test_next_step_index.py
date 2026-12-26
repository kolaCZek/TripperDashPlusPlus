"""
Tests for `PolylineMath.stepVertices` / `nextStepIndex` — the mapping of
each MKRoute.Step's start onto the route polyline that decides which maneuver
is surfaced next — and for the road distance to it.

Field bug (Slaný, 6/2026 ride): on the route from 50.232856,14.175982 to
50.232983,14.084437 the junction at 50.225171,14.114728 was dropped from
the instructions ENTIRELY. From 50.239272,14.162810 onward the dash showed
a roundabout glyph with NO exit number, and the moment the rider passed the
dropped junction the glyph flipped to a plain right arrow.

Root cause: the old mapping snapped each step start to the FIRST route
vertex within a hard 5 m threshold, advancing a SHARED monotonic cursor:

    while pointIdx < count:
        if haversine(routePoints[pointIdx], stepStart) < 5: break
        pointIdx += 1

Two failure modes, both live on a city route:

  1. The route polyline is decimated — vertices sit ~10-30 m apart, so a
     step's start frequently has NO vertex within 5 m. The `while` then ran
     the shared cursor to the END of the polyline, corrupting the index for
     every later step (they'd all map past `segmentIndex` or fall off).

  2. Two maneuvers closer together than the vertex pitch — MapKit's
     roundabout entry/exit split, or two junctions in quick succession —
     could match the SAME vertex, so one step was silently skipped. That is
     exactly the dropped junction + the roundabout that "lost" its exit
     number (the exit step's stale .roundabout classification leaked through
     as the next surfaced step was wrong).

Fix: snap each step start to the NEAREST route vertex (argmin) searching
forward from a cursor, then advance the cursor to bestIdx + 1 so two steps
can never collapse onto one vertex. This Python file mirrors the new Swift
algorithm, table-tests the skip scenarios, and pins a Swift-source drift
guard so the hard-threshold regression can't silently come back.

Second defect (audit 12/2026): that search stopped after 8 vertices in a row
that were no closer. On a pass a switchback leg runs away from the next turn
for longer than that, so the turn at its end was pinned to an early vertex and
vanished from the dash and the voice for the last kilometres. Now every step
is searched where the lengths of the steps before it say it starts
(`TestSwitchbacks`), once per route, and the distance to it is measured along
the road instead of in a straight line.

Same discipline as test_roundabout_carry.py / maneuver_geometry_mirror.py:
a faithful Python twin of the pure logic + a sync assertion against Swift.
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


def streak_next_step_index(route_points, step_starts, segment_index: int) -> int | None:
    """The rule before 12/2026, kept ONLY to show the switchback regression:
    nearest vertex, but give up after 8 in a row that are no closer."""
    count = len(route_points)
    cursor = 0
    for step_idx, start in enumerate(step_starts):
        if start is None:
            continue
        best_idx, best_dist, rising, i = cursor, float("inf"), 0, cursor
        while i < count:
            d = haversine(route_points[i], start)
            if d < best_dist:
                best_dist, best_idx, rising = d, i, 0
            else:
                rising += 1
                if rising >= 8:
                    break
            i += 1
        cursor = min(best_idx + 1, count - 1)
        if best_idx > segment_index:
            return step_idx
    return None


def old_next_step_index(route_points: list[tuple[float, float]],
                        step_starts: list[tuple[float, float]],
                        segment_index: int) -> int | None:
    """The OLD buggy algorithm, kept ONLY to demonstrate the regression in
    a test (so the fix is shown to actually change behaviour on the field
    case). First vertex within 5 m, shared monotonic cursor."""
    count = len(route_points)
    point_idx = 0
    for step_idx, start in enumerate(step_starts):
        while point_idx < count:
            if haversine(route_points[point_idx], start) < 5:
                break
            point_idx += 1
        if point_idx > segment_index:
            return step_idx
    return None


# ----------------------------------------------------------------------
# Synthetic route helpers.
# ----------------------------------------------------------------------

def line(a: tuple[float, float], b: tuple[float, float], n: int):
    """n evenly spaced vertices from a to b inclusive (decimated polyline)."""
    return [(a[0] + (b[0] - a[0]) * t, a[1] + (b[1] - a[1]) * t)
            for t in (k / (n - 1) for k in range(n))]


# ----------------------------------------------------------------------
# Core regression: a step whose start has no vertex within 5 m must still
# be found (and must not corrupt later steps).
# ----------------------------------------------------------------------

def test_off_grid_maneuver_does_not_corrupt_later_steps():
    """The cursor-blowout bug: a step start with NO route vertex within 5 m
    ran the OLD shared cursor to the end of the polyline. Once blown, the
    old algorithm can only ever return the EARLIEST step past segment_index
    — so once the rider has PASSED that off-grid maneuver, it keeps
    surfacing the stale, already-passed step instead of the next one.

    Decimated polyline ~22 m pitch; step 1 sits ~10 m from its nearest
    vertex (off-grid); the rider (segment_index=5) has already passed it.
    """
    route = line((50.2000, 14.1000), (50.2020, 14.1000), 11)   # ~22 m pitch
    off_grid = (50.20071, 14.1000)   # ~10 m from nearest vertex (v4) → off grid
    step_starts = [route[0], off_grid, route[7]]
    # Rider is at segment 5 — already past the off-grid maneuver (≈ vertex 4),
    # not yet at step 2's maneuver (vertex 7). The NEXT maneuver is step 2.
    assert next_step_index(route, step_starts, segment_index=5) == 2
    # The OLD algorithm blew the cursor to the end on the off-grid step and
    # surfaces the STALE, already-passed step 1 instead.
    assert old_next_step_index(route, step_starts, segment_index=5) == 1


def test_two_close_maneuvers_do_not_collapse():
    """Two junctions ~15 m apart on a 22 m-pitch polyline: both must map to
    DISTINCT vertices so neither maneuver is dropped. This is the Slaný
    dropped-junction shape (roundabout exit + immediate turn)."""
    route = line((50.2300, 14.1200), (50.2320, 14.1200), 11)  # ~22 m pitch
    j1 = (50.23085, 14.1200)   # near vertex ~4-5
    j2 = (50.230995, 14.1200)  # ~16 m past j1, near vertex ~5-6
    step_starts = [route[0], j1, j2]
    # From the start, the first upcoming maneuver is j1 (step 1).
    assert next_step_index(route, step_starts, segment_index=0) == 1
    # Once the rider is just past j1's vertex, j2 (step 2) must surface —
    # not be collapsed onto j1 and skipped.
    j1_vtx = min(range(len(route)), key=lambda i: haversine(route[i], j1))
    assert next_step_index(route, step_starts, segment_index=j1_vtx) == 2


def test_old_algorithm_skipped_a_close_maneuver():
    """Pin the actual regression: the OLD algorithm collapses j2 onto j1's
    vertex (or overshoots) and fails to surface step 2 from j1, while the
    NEW one does. If someone reverts the fix, this fails."""
    route = line((50.2300, 14.1200), (50.2320, 14.1200), 11)
    j1 = (50.23085, 14.1200)
    j2 = (50.230995, 14.1200)
    step_starts = [route[0], j1, j2]
    j1_vtx = min(range(len(route)), key=lambda i: haversine(route[i], j1))
    new = next_step_index(route, step_starts, segment_index=j1_vtx)
    old = old_next_step_index(route, step_starts, segment_index=j1_vtx)
    assert new == 2
    assert old != 2     # the bug: step 2 was not surfaced


# ----------------------------------------------------------------------
# Ordering + monotonicity: steps map to non-decreasing vertices and the
# returned index advances as the rider progresses.
# ----------------------------------------------------------------------

def test_steps_map_to_monotonic_nondecreasing_vertices():
    route = line((50.2000, 14.1000), (50.2100, 14.1300), 60)
    # Five step starts sampled in route order.
    step_starts = [route[0], route[12], route[25], route[40], route[58]]
    best = step_vertices(route, step_starts)
    assert best == sorted(best), f"step vertices not monotonic: {best}"
    assert len(set(best)) == len(best), f"two steps shared a vertex: {best}"


def test_returned_step_advances_with_progress():
    route = line((50.2000, 14.1000), (50.2100, 14.1000), 50)
    step_starts = [route[0], route[15], route[30], route[45]]
    seen = []
    for seg in (0, 14, 16, 29, 31, 44):
        seen.append(next_step_index(route, step_starts, seg))
    # As segment_index grows, the surfaced step index is non-decreasing.
    cleaned = [s for s in seen if s is not None]
    assert cleaned == sorted(cleaned), seen


def test_no_steps_returns_none():
    route = line((50.2000, 14.1000), (50.2100, 14.1000), 10)
    assert next_step_index(route, [], segment_index=0) is None


def test_empty_polyline_returns_none():
    assert next_step_index([], [(50.0, 14.0)], segment_index=0) is None


# ----------------------------------------------------------------------
# Switchbacks: a turn at the end of a pass (audit 12/2026).
# ----------------------------------------------------------------------

def xy(x: float, y: float) -> tuple[float, float]:
    """x metres east, y metres north of 50 N 14 E."""
    return 50 + y / 111_320, 14 + x / (111_320 * math.cos(math.radians(50)))


def mountain_pass(pitch: float, legs: int = 16, leg: float = 300, off_climb: float = 75):
    """`legs` switchback legs of `leg` metres, `off_climb` degrees either side
    of the climb, then a turn and 500 m straight. Returns (route, turn vertex)."""
    x = y = 0.0
    pts = [xy(0, 0)]
    for k in range(legs):
        a = math.radians(off_climb if k % 2 == 0 else -off_climb)
        n = max(1, round(leg / pitch))
        for _ in range(n):
            x += leg / n * math.sin(a)
            y += leg / n * math.cos(a)
            pts.append(xy(x, y))
    node = len(pts) - 1
    pts += [xy(x + 25 * i, y) for i in range(1, 21)]
    return pts, node


def length_of(pts) -> float:
    return sum(haversine(a, b) for a, b in zip(pts, pts[1:]))


class TestSwitchbacks:

    def test_the_turn_at_the_end_of_a_pass_is_never_lost(self) -> None:
        for pitch in (86, 46, 35, 29, 23):          # MapKit's one recorded leg: ~29 m
            route, node = mountain_pass(pitch)
            starts = [route[0], route[node], route[-1]]
            true = [length_of(route[:node + 1]), length_of(route[node:]), 0.0]
            for off in (0.95, 1.0, 1.05, 1.2):      # Apple's step length vs the drawn line
                vertices = step_vertices(route, starts, [m * off for m in true])
                assert vertices[1] == node, (pitch, off, vertices)
            for v in range(node):
                assert next_step_index(route, starts, v, true) == 1, (pitch, v)

    def test_the_old_search_lost_it(self) -> None:
        """If the streak rule comes back, this is what it does."""
        route, node = mountain_pass(29)
        starts = [route[0], route[node], route[-1]]
        lost = [v for v in range(node) if streak_next_step_index(route, starts, v) != 1]
        assert length_of(route[lost[0]:node + 1]) > 1000

    def test_every_turn_of_a_long_route_with_a_pass_in_the_middle(self) -> None:
        """One bad match must not drag the later steps along."""
        up, node = mountain_pass(25)
        lat, lon = up[-1][0] - up[0][0], up[-1][1] - up[0][1]
        route = up + [(a + lat, b + lon) for a, b in up[1:]]
        second = len(up) - 1 + node
        turns = [0, node, len(up) - 1, second, len(route) - 1]
        starts = [route[i] for i in turns]
        lengths = [length_of(route[a:b + 1]) * 1.02 for a, b in zip(turns, turns[1:])] + [0.0]
        assert step_vertices(route, starts, lengths) == turns

    def test_a_place_passed_twice_keeps_its_own_pass(self) -> None:
        """Out 2 km past a junction and back, turning there on the way back:
        both passes share the vertex, only the length tells them apart."""
        out = [xy(0, 25 * i) for i in range(121)]             # junction at vertex 40 (1 km)
        route = out + out[-2:39:-1] + [xy(25 * i, 1000) for i in range(1, 41)]
        turn = 200                                             # the way back is at the junction
        assert route[turn] == route[40]
        starts = [route[0], route[turn], route[-1]]
        for off in (0.97, 1.0, 1.03):
            lengths = [length_of(route[:turn + 1]) * off, 1000.0, 0.0]
            assert step_vertices(route, starts, lengths)[1] == turn
        # And the other way round: the turn on the FIRST pass, with the route
        # coming back through the junction later.
        route = out[:41] + [xy(25 * i, 1000) for i in range(1, 41)] + \
            [xy(25 * i, 1000) for i in range(39, -1, -1)] + [xy(0, 1000 + 25 * i) for i in range(1, 41)]
        starts = [route[0], route[40], route[80], route[120], route[-1]]
        assert step_vertices(route, starts, [1000.0] * 4 + [0.0]) == [0, 40, 80, 120, 160]

    def test_road_distance_falls_steadily_and_near_is_near(self) -> None:
        """In a straight line the turn is "300 m" away with 2 km to ride."""
        route, node = mountain_pass(25, legs=6, leg=400)
        turn = route[node]
        road = [road_distance(route, v, node, route[v]) for v in range(node)]
        assert all(b < a for a, b in zip(road, road[1:]))
        assert abs(road[0] - length_of(route[:node + 1])) < 0.01
        straight = [haversine(route[v], turn) for v in range(node)]
        early = next(v for v in range(node) if straight[v] <= 350)   # `nearUpperMeters`
        assert road[early] > 900, "the scenario no longer shows the difference"
        first_near = next(v for v in range(node) if road[v] <= 350)
        assert length_of(route[first_near:node + 1]) <= 350

    def test_a_turn_below_on_the_next_leg_is_not_now(self) -> None:
        """A turn 380 m into the lower leg, 35 m under the upper one."""
        upper = [xy(25 * i, 0) for i in range(33)]             # 800 m east
        lower = [xy(800 - 25 * i, -35) for i in range(33)]     # and back below it
        route = upper + lower
        node = 33 + 15                                         # 375 m into the lower leg
        above = 17                                             # right above it
        assert haversine(route[above], route[node]) < 40       # the old "now"
        assert road_distance(route, above, node, route[above]) > 700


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

def test_empty_step_polyline_is_skipped_not_dereferenced():
    """A step with an empty polyline (modelled as None) must be skipped,
    and the surrounding real steps must still map correctly."""
    route = line((50.2000, 14.1000), (50.2100, 14.1000), 50)
    # step 1 has an EMPTY polyline (None) — the crash trigger.
    step_starts = [route[0], None, route[30]]
    # From the start, the next real maneuver is the non-empty step 2.
    assert next_step_index(route, step_starts, segment_index=0) == 2


def test_all_empty_step_polylines_returns_none():
    route = line((50.2000, 14.1000), (50.2100, 14.1000), 20)
    assert next_step_index(route, [None, None], segment_index=0) is None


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
