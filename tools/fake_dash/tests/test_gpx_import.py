"""
Tests for GPX import geometry + saved-route start logic.

Mirrors `GPXParser.swift` (GPXGeometry) + `RouteStartPlanner.swift` via
`gpx_geometry_mirror.py`. These pin the behaviour the device relies on,
without booting Xcode:

  - extraction priority (rte > trk > wpt) and kind classification
  - lat/lon tolerance: namespaces, bad coords skipped, name capture
  - haversine path length on the FULL trace (not the reduced one)
  - Douglas–Peucker reduce: endpoints + named points always kept,
    hard cap respected, ordering preserved, idempotent under the cap
  - start-mode analyze: nearest-vs-first selection + prompt threshold
  - navigable_points truncation for from_nearest

The exact metre values come from real geometry (Prague-area coords), so
the asserts double as a regression pin on the haversine/RDP constants.
"""

from __future__ import annotations

import math
from pathlib import Path

import pytest

from tests.swift_source import decl_body, strip_comments
from tests.gpx_geometry_mirror import (
    EDITABLE_LIST_THRESHOLD,
    NAVIGABLE_CAP,
    STOPS_OVER_CAP,
    PROMPT_THRESHOLD_M,
    ParsedGPX,
    Pt,
    StartDecision,
    SavedRouteVM,
    analyze,
    bounding_span,
    douglas_peucker,
    haversine,
    import_route,
    is_valid,
    navigable_points,
    dropping_reached_start,
    parse,
    path_length,
    perpendicular_distance,
    planned_navigable_points,
    reduce,
    swiftui_row_rerenders,
)

APP = Path(__file__).resolve().parents[3] / "TripperDashPP"

# ─────────────────────────── helpers ────────────────────────────────


def gpx(body: str, *, header: bool = True) -> str:
    if header:
        return (
            '<?xml version="1.0" encoding="UTF-8"?>\n'
            '<gpx version="1.1" creator="test" '
            'xmlns="http://www.topografix.com/GPX/1/1">\n'
            f"{body}\n</gpx>"
        )
    return body


# ─────────────────────────── geometry ───────────────────────────────


class TestValidity:
    def test_rejects_nan_and_out_of_range(self):
        assert not is_valid(float("nan"), 14.0)
        assert not is_valid(91.0, 0.0)
        assert not is_valid(0.0, 181.0)
        assert not is_valid(0.0, -181.0)

    def test_accepts_extremes(self):
        assert is_valid(-90.0, -180.0)
        assert is_valid(90.0, 180.0)
        assert is_valid(0.0, 0.0)


class TestHaversine:
    def test_zero_distance(self):
        p = Pt(50.0, 14.0)
        assert haversine(p, p) == pytest.approx(0.0, abs=1e-6)

    def test_known_one_degree_latitude(self):
        # 1° latitude ≈ 111.19 km on a 6371 km sphere.
        d = haversine(Pt(50.0, 14.0), Pt(51.0, 14.0))
        assert d == pytest.approx(111_195, rel=0.001)

    def test_symmetry(self):
        a, b = Pt(50.08, 14.43), Pt(49.19, 16.61)  # Praha → Brno-ish
        assert haversine(a, b) == pytest.approx(haversine(b, a), abs=1e-6)

    def test_path_length_sums_segments(self):
        pts = [Pt(50.0, 14.0), Pt(50.0, 14.01), Pt(50.0, 14.02)]
        seg = haversine(pts[0], pts[1])
        assert path_length(pts) == pytest.approx(2 * seg, rel=1e-9)

    def test_path_length_trivial(self):
        assert path_length([]) == 0.0
        assert path_length([Pt(50, 14)]) == 0.0


class TestPerpendicularDistance:
    def test_point_on_segment_is_zero(self):
        a, b = Pt(50.0, 14.0), Pt(50.0, 14.1)
        mid = Pt(50.0, 14.05)
        assert perpendicular_distance(mid, a, b) == pytest.approx(0.0, abs=0.5)

    def test_offset_point_positive(self):
        a, b = Pt(50.0, 14.0), Pt(50.0, 14.1)
        off = Pt(50.001, 14.05)  # ~111 m north of the line
        d = perpendicular_distance(off, a, b)
        assert d == pytest.approx(111.3, rel=0.05)

    def test_degenerate_segment_falls_back_to_haversine(self):
        a = Pt(50.0, 14.0)
        p = Pt(50.0, 14.01)
        # a == b → distance to the point itself.
        assert perpendicular_distance(p, a, a) == pytest.approx(haversine(p, a), abs=1e-6)


# ─────────────────────── Douglas–Peucker reduce ─────────────────────


def _straightish_line(n: int) -> list[Pt]:
    """n points on a near-straight east-west line, tiny jitter."""
    return [Pt(50.0 + (0.000001 if i % 2 else 0.0), 14.0 + i * 0.001) for i in range(n)]


def _wiggly_line(n: int) -> list[Pt]:
    """n points with a real sawtooth so RDP must keep many vertices."""
    return [Pt(50.0 + (0.01 if i % 2 else -0.01), 14.0 + i * 0.001) for i in range(n)]


class TestReduce:
    def test_under_cap_is_unchanged(self):
        pts = _straightish_line(10)
        out = reduce(pts, NAVIGABLE_CAP)
        assert out == pts  # same objects, same order

    def test_endpoints_always_kept(self):
        pts = _wiggly_line(200)
        out = reduce(pts, NAVIGABLE_CAP)
        assert out[0] is pts[0]
        assert out[-1] is pts[-1]

    def test_respects_hard_cap(self):
        pts = _wiggly_line(500)
        out = reduce(pts, NAVIGABLE_CAP)
        assert len(out) <= NAVIGABLE_CAP

    def test_order_preserved(self):
        pts = _wiggly_line(300)
        out = reduce(pts, NAVIGABLE_CAP)
        lons = [p.lon for p in out]
        assert lons == sorted(lons)

    def test_named_points_are_force_kept(self):
        pts = _straightish_line(100)
        # Name a couple of interior points that RDP would otherwise drop
        # on a near-straight line.
        pts[37].name = "Fuel"
        pts[63].name = "Viewpoint"
        out = reduce(pts, NAVIGABLE_CAP)
        kept_names = {p.name for p in out if p.name}
        assert "Fuel" in kept_names
        assert "Viewpoint" in kept_names

    def test_straight_line_collapses_to_endpoints(self):
        # A perfectly straight line has zero perpendicular deviation, so
        # RDP keeps only the two endpoints.
        pts = [Pt(50.0, 14.0 + i * 0.001) for i in range(50)]
        out = reduce(pts, NAVIGABLE_CAP)
        assert len(out) == 2
        assert out[0] is pts[0] and out[-1] is pts[-1]

    def test_idempotent_once_under_cap(self):
        pts = _wiggly_line(400)
        once = reduce(pts, NAVIGABLE_CAP)
        twice = reduce(once, NAVIGABLE_CAP)
        assert [(p.lat, p.lon) for p in once] == [(p.lat, p.lon) for p in twice]

    def test_many_named_points_exceeding_cap_keeps_forced(self):
        # 40 named points + endpoints > cap → forced-only path; every
        # named point survives even though that's > cap.
        pts = _straightish_line(120)
        for i in range(1, 119, 3):  # ~40 names
            pts[i].name = f"stop{i}"
        out = reduce(pts, NAVIGABLE_CAP)
        named_in = {p.name for p in pts if p.name}
        named_out = {p.name for p in out if p.name}
        assert named_in <= named_out  # all names kept
        assert out[0] is pts[0] and out[-1] is pts[-1]

    def test_every_point_named_is_still_reduced(self):
        # Exporters that name each point ("RPT001") had no cap: 312 legs.
        pts = [Pt(50 + i * 0.002, 14 + math.sin(i / 12) * 0.05, f"RPT{i}") for i in range(313)]
        out = reduce(pts, NAVIGABLE_CAP)
        assert 2 <= len(out) <= NAVIGABLE_CAP
        assert out[0] is pts[0] and out[-1] is pts[-1]
        kept = {id(p) for p in out}
        assert out == [p for p in pts if id(p) in kept]      # ride order, the same points
        assert all(p.name for p in out)                      # with their names
        assert len(reduce(pts, 10, hard_cap=True)) == 10

    def test_a_few_stops_too_many_do_not_cost_most_of_them(self):
        # Straight road: shape reduction would keep two of 51 real stops.
        pts = [Pt(50 + i * 0.01, 14, f"Stop {i}") for i in range(51)]
        out = reduce(pts, NAVIGABLE_CAP)
        assert len(out) == NAVIGABLE_CAP + STOPS_OVER_CAP
        assert out[0] is pts[0] and out[-1] is pts[-1]

    def test_swift_reduce_has_the_same_limit(self):
        src = strip_comments((APP / "Navigation" / "GPXParser.swift").read_text("utf-8"))
        assert f"static let stopsOverCap = {STOPS_OVER_CAP}" in src
        body = decl_body(src, "static func reduce(")
        assert body.index("if hardCap { return evenlySample(named, cap: cap) }") \
            < body.index("guard named.count > most else { return named }") \
            < body.index("if named.count <= 2 * most { return evenlySample(named, cap: most) }") \
            < body.index("reduce(bare, cap: cap)") < body.index("return named.filter { kept.contains($0.id) }")


# ─────────────────────── GPX extraction priority ────────────────────


class TestParsePriority:
    def test_waypoints_only(self):
        body = (
            '<wpt lat="50.0" lon="14.0"><name>A</name></wpt>'
            '<wpt lat="50.1" lon="14.1"><name>B</name></wpt>'
        )
        p = parse(gpx(body))
        assert p.kind == "waypoints"
        assert [pt.name for pt in p.raw_points] == ["A", "B"]

    def test_track_beats_waypoints(self):
        body = (
            '<wpt lat="10.0" lon="10.0"><name>loose</name></wpt>'
            "<trk><name>My Track</name><trkseg>"
            '<trkpt lat="50.0" lon="14.0"/>'
            '<trkpt lat="50.1" lon="14.1"/>'
            "</trkseg></trk>"
        )
        p = parse(gpx(body))
        assert p.kind == "track"
        assert len(p.raw_points) == 2
        # The loose waypoint is ignored when a track exists.
        assert all(pt.lat >= 50.0 for pt in p.raw_points)
        assert p.name == "My Track"

    def test_route_beats_track(self):
        body = (
            "<rte><name>Planned</name>"
            '<rtept lat="50.0" lon="14.0"/><rtept lat="50.2" lon="14.2"/>'
            "</rte>"
            "<trk><trkseg>"
            '<trkpt lat="10.0" lon="10.0"/><trkpt lat="10.1" lon="10.1"/>'
            "</trkseg></trk>"
        )
        p = parse(gpx(body))
        # A sparse <rte> (2 pts) beats the track AND classifies as
        # .waypoints (real stops → dash shows next-stop ETA).
        assert p.kind == "waypoints"
        assert p.name == "Planned"
        assert p.raw_points[0].lat == pytest.approx(50.0)

    def test_sparse_route_is_waypoints(self):
        # A short <rte> = a list of real stops → .waypoints so the dash
        # renders the "next stop + ETA" label (regression: a multi-stop
        # imported GPX showed no next-waypoint ETA because <rte> was always
        # classified .track — Martin, 2026-08).
        body = "<rte>" + "".join(
            f'<rtept lat="{50.0 + i*0.05}" lon="14.0"><name>Stop {i}</name></rtept>'
            for i in range(8)
        ) + "</rte>"
        p = parse(gpx(body))
        assert p.kind == "waypoints"
        assert len(p.raw_points) == 8

    def test_route_at_threshold_is_waypoints(self):
        # Exactly EDITABLE_LIST_THRESHOLD points → still a stop list.
        body = "<rte>" + "".join(
            f'<rtept lat="{50.0 + i*0.01}" lon="14.0"/>'
            for i in range(EDITABLE_LIST_THRESHOLD)
        ) + "</rte>"
        p = parse(gpx(body))
        assert len(p.raw_points) == EDITABLE_LIST_THRESHOLD
        assert p.kind == "waypoints"

    def test_dense_route_is_track(self):
        # More than the threshold → treated as a traced path (.track),
        # same as a <trk>.
        n = EDITABLE_LIST_THRESHOLD + 1
        body = "<rte>" + "".join(
            f'<rtept lat="{50.0 + i*0.001}" lon="14.0"/>'
            for i in range(n)
        ) + "</rte>"
        p = parse(gpx(body))
        assert len(p.raw_points) == n
        assert p.kind == "track"

    def test_multiple_track_segments_concatenated(self):
        body = (
            "<trk><trkseg>"
            '<trkpt lat="50.0" lon="14.0"/><trkpt lat="50.1" lon="14.1"/>'
            "</trkseg><trkseg>"
            '<trkpt lat="50.2" lon="14.2"/>'
            "</trkseg></trk>"
        )
        p = parse(gpx(body))
        assert len(p.raw_points) == 3


class TestParseTolerance:
    def test_skips_points_missing_coords(self):
        body = (
            '<wpt lat="50.0"><name>noLon</name></wpt>'
            '<wpt lat="50.1" lon="14.1"><name>ok</name></wpt>'
        )
        p = parse(gpx(body))
        assert [pt.name for pt in p.raw_points] == ["ok"]

    def test_skips_out_of_range_coords(self):
        body = (
            '<wpt lat="999.0" lon="14.0"/>'
            '<wpt lat="50.1" lon="14.1"/>'
        )
        p = parse(gpx(body))
        assert len(p.raw_points) == 1
        assert p.raw_points[0].lat == pytest.approx(50.1)

    def test_namespaced_elements(self):
        # Garmin-style default namespace already in gpx(); add an explicit
        # prefix on the trkpt to prove local-name matching works.
        raw = (
            '<?xml version="1.0"?>'
            '<gpx xmlns:g="http://www.topografix.com/GPX/1/1">'
            "<g:trk><g:trkseg>"
            '<g:trkpt lat="50.0" lon="14.0"/>'
            '<g:trkpt lat="50.1" lon="14.1"/>'
            "</g:trkseg></g:trk></gpx>"
        )
        p = parse(raw)
        assert p.kind == "track"
        assert len(p.raw_points) == 2

    def test_name_fallback_to_metadata_then_filename(self):
        body = (
            "<metadata><name>Meta Route</name></metadata>"
            '<trk><trkseg><trkpt lat="50.0" lon="14.0"/>'
            '<trkpt lat="50.1" lon="14.1"/></trkseg></trk>'
        )
        p = parse(gpx(body))
        assert p.name == "Meta Route"

    def test_name_filename_fallback(self):
        body = (
            '<trk><trkseg><trkpt lat="50.0" lon="14.0"/>'
            '<trkpt lat="50.1" lon="14.1"/></trkseg></trk>'
        )
        p = parse(gpx(body), "alps_day2.gpx")
        assert p.name == "alps day2"


# ─────────────────────────── import_route ───────────────────────────


class TestImportRoute:
    def test_waypoints_kept_in_full(self):
        body = "".join(
            f'<wpt lat="{50.0 + i*0.01}" lon="14.0"><name>w{i}</name></wpt>'
            for i in range(40)
        )
        r = import_route(gpx(body))
        assert r["kind"] == "waypoints"
        assert len(r["points"]) == 40  # NOT reduced

    def test_track_kept_at_full_precision_on_import(self):
        # Import NO LONGER reduces — a dense track keeps every point so the
        # preview map + GPX export reproduce the real ride. The reduction to
        # NAVIGABLE_CAP now happens at navigation time (see
        # TestPlannedNavigablePoints below / beginPlanningFromSavedRoute).
        body = (
            "<trk><trkseg>"
            + "".join(
                f'<trkpt lat="{50.0 + (0.01 if i%2 else -0.01)}" lon="{14.0 + i*0.001}"/>'
                for i in range(400)
            )
            + "</trkseg></trk>"
        )
        r = import_route(gpx(body))
        assert r["kind"] == "track"
        assert len(r["points"]) == 400  # full precision, NOT reduced

    def test_distance_measured_on_full_trace(self):
        # Distance reflects the full trace; since import keeps all points,
        # the stored point list length matches the full trace exactly.
        pts = [Pt(50.0 + (0.01 if i % 2 else -0.01), 14.0 + i * 0.001) for i in range(400)]
        full = path_length(pts)
        body = (
            "<trk><trkseg>"
            + "".join(f'<trkpt lat="{p.lat}" lon="{p.lon}"/>' for p in pts)
            + "</trkseg></trk>"
        )
        r = import_route(gpx(body))
        assert r["total_distance_m"] == pytest.approx(full, rel=1e-9)
        # Full precision retained → stored path length equals the full trace.
        assert path_length(r["points"]) == pytest.approx(full, rel=1e-9)

    def test_empty_raises(self):
        with pytest.raises(ValueError):
            import_route(gpx("<metadata><name>empty</name></metadata>"))


# ─────────────────────── start-mode planner ─────────────────────────


def _route_line() -> list[Pt]:
    # 11 points heading east from (50.0, 14.0), ~70 m spacing.
    return [Pt(50.0, 14.0 + i * 0.001) for i in range(11)]


class TestAnalyze:
    def test_no_fix_never_prompts(self):
        d = analyze(_route_line(), None)
        assert d.should_prompt is False
        assert d.nearest_index == 0

    def test_at_start_no_prompt(self):
        route = _route_line()
        d = analyze(route, Pt(50.0, 14.0))  # exactly the first point
        assert d.nearest_index == 0
        assert d.should_prompt is False

    def test_near_start_within_threshold_no_prompt(self):
        route = _route_line()
        # ~100 m north of the first point: nearest is still index 0.
        d = analyze(route, Pt(50.0009, 14.0))
        assert d.nearest_index == 0
        assert d.should_prompt is False

    def test_partway_along_prompts(self):
        route = _route_line()
        # Sit right on point index 5 → far from first (≈ 5×70 m = 350 m),
        # nearest is index 5, saving > threshold → prompt.
        d = analyze(route, Pt(50.0, 14.005))
        assert d.nearest_index == 5
        assert d.distance_to_first > PROMPT_THRESHOLD_M
        assert d.distance_to_nearest == pytest.approx(0.0, abs=1.0)
        assert d.should_prompt is True

    def test_just_over_threshold_boundary(self):
        # Construct a route where nearest is index 1 and the saving is
        # just above 300 m. Spacing 400 m between pt0 and pt1; a third
        # point beyond, so the rider on pt1 isn't within 300 m of the
        # last point (at the destination → never prompted).
        step = 400 / 111_320 / math.cos(math.radians(50))
        route = [Pt(50.0, 14.0), Pt(50.0, 14.0 + step), Pt(50.0, 14.0 + 2 * step)]
        # Rider sits on pt1 → dist_first ≈ 400 m, nearest 0 → saving 400.
        d = analyze(route, route[1])
        assert d.nearest_index == 1
        assert d.should_prompt is True


    def test_one_way_route_joined_near_its_end_still_prompts(self):
        # Review 2 of #151: A → B → C, C 80 km past B, rider 30 km short of
        # C → nearest is the LAST point; must ask, not send them back to A.
        route = [Pt(50.00, 14.0), Pt(50.10, 14.0), Pt(50.82, 14.0)]
        d = analyze(route, Pt(50.55, 14.0))
        assert d.nearest_index == 2
        assert d.should_prompt is True

    def test_loop_saved_at_home_started_at_home_no_prompt_home_skipped(self):
        # A loop saved from the planner starts with home; ends at a home
        # favourite a few metres off. At the bike: no prompt, and the
        # first point (where the rider stands) is not navigated to.
        home = Pt(50.2385, 14.2011, name="Zvoleněves")
        loop = [home, Pt(50.3505, 14.4741, name="Mělník"), Pt(50.4330, 14.5780, name="Kokořín"),
                Pt(50.2386, 14.2012, name="Home")]
        bike = Pt(50.2387, 14.2015)
        d = analyze(loop, bike)
        assert d.should_prompt is False
        out = planned_navigable_points(loop, "from_first", d.nearest_index, "waypoints", rider=bike)
        assert [p.name for p in out] == ["Mělník", "Kokořín", "Home"]

    def test_loop_without_origin_started_at_its_end_never_prompts(self):
        # Review 3 of #151: [Mělník, Kokořín, Home] started at home — the
        # nearest point is the destination the rider stands on; "from the
        # nearest point" would be ['Home'] → instant arrival. Ride it from
        # the first point instead, no prompt.
        loop = [Pt(50.3505, 14.4741, name="Mělník"), Pt(50.4330, 14.5780, name="Kokořín"),
                Pt(50.2386, 14.2012, name="Home")]
        d = analyze(loop, Pt(50.2387, 14.2015))
        assert d.nearest_index == 2
        assert d.should_prompt is False
        # A 2-point route started within 300 m of its end: same.
        assert analyze([Pt(50.0, 14.0), Pt(50.1, 14.0)], Pt(50.101, 14.0)).should_prompt is False

    def test_dense_track_started_at_its_end_never_prompts(self):
        # Review 4 of #151: 500 points ~22 m apart, rider 43 m from the end
        # is NEAREST to point 497, not the last — must still count as "at
        # the destination" (else "from nearest" = 3 points, instant arrival).
        step = 22 / 111_320 / math.cos(math.radians(50))
        track = [Pt(50.0, 14.0 + i * step) for i in range(500)]
        rider = Pt(50.0, 14.0 + 497 * step + 0.00001)
        d = analyze(track, rider)
        assert d.nearest_index == 497
        assert d.should_prompt is False
        # 1 km short of the end it's a real mid-route join → prompt.
        assert analyze(track, track[450]).should_prompt is True

    def test_first_point_kept_when_rider_is_not_there(self):
        route = _route_line()
        assert dropping_reached_start(route, Pt(50.01, 14.0)) == route   # ~1.1 km off
        assert dropping_reached_start(route, None) == route
        assert dropping_reached_start(route[:1], route[0]) == route[:1]
        assert dropping_reached_start(route, route[0]) == route[1:]

    def test_a_track_never_leads_back_to_a_point_behind_the_rider(self):
        # A point every 31 m, 6 km, heading north. The rider stands beside
        # point 0, 5, 9 (279 m in) or joins at the nearest point, 15 or 19.
        track = [Pt(50.0 + i * 31 / 111_195, 14.0) for i in range(200)]
        for at in (0, 5, 9, 15, 19):
            rider = track[at]
            d = analyze(track, rider)
            mode = "from_nearest" if d.should_prompt else "from_first"
            nav = dropping_reached_start(navigable_points(track, mode, d.nearest_index), rider, is_track=True)
            behind = track[:at + 1]
            if at < 11:                 # the first point is within the threshold, no question asked
                old = dropping_reached_start(navigable_points(track, mode, d.nearest_index), rider)
                assert at == 0 or old[0] in behind      # the old code led back to point 1
            assert nav[0] not in behind, at
            assert haversine(rider, nav[0]) > PROMPT_THRESHOLD_M
            assert nav == track[track.index(nav[0]):], "nothing after the leading run is lost"

    def test_a_track_loop_keeps_its_end(self):
        north = [Pt(50.0 + i * 45 / 111_195, 14.0) for i in range(40)]      # 1.8 km out, back beside it
        loop = north + [Pt(p.lat, 14.001) for p in reversed(north)]
        nav = dropping_reached_start(loop, loop[0], is_track=True)
        assert nav[-1] == loop[-1] and haversine(loop[0], nav[-1]) <= PROMPT_THRESHOLD_M
        assert nav == loop[7:]

    def test_a_track_inside_the_threshold_keeps_its_last_point(self):
        track = [Pt(50.0 + i * 10 / 111_195, 14.0) for i in range(20)]      # 190 m
        assert dropping_reached_start(track, track[4], is_track=True) == track[-1:]

    def test_a_list_of_stops_drops_the_first_only(self):
        stops = [Pt(50.0 + i * 100 / 111_195, 14.0) for i in range(3)]
        assert dropping_reached_start(stops, stops[0]) == stops[1:]

    def test_swift_start_rules(self):
        src = (Path(__file__).resolve().parents[3] / "TripperDashPP" / "Navigation"
               / "RouteStartPlanner.swift").read_text()
        body = strip_comments(decl_body(src, "static func analyze"))
        assert "nearestIdx < points.count - 1" not in body, "a far-off destination must be promptable"
        assert "GPXGeometry.haversine(rider, points[points.count - 1].coordinate) <= promptThresholdMeters" in body
        assert "!atDestination" in body
        drop = strip_comments(decl_body(src, "static func droppingReachedStart"))
        assert "points.count > 1" in drop and "<= promptThresholdMeters" in drop
        assert "guard isTrack else { return Array(points.dropFirst()) }" in drop
        assert "return Array(ahead.isEmpty ? points.suffix(1) : ahead)" in drop
        app = (Path(__file__).resolve().parents[3] / "TripperDashPP" / "App"
               / "AppStatus.swift").read_text()
        begin = strip_comments(decl_body(app, "func savedRoutePlan"))
        assert begin.index("droppingReachedStart") < begin.index("isTrack: route.kind == .track") \
            < begin.index("GPXGeometry.reduce")


class TestNavigablePoints:
    def test_from_first_returns_all(self):
        route = _route_line()
        out = navigable_points(route, "from_first", nearest_index=4)
        assert out == route

    def test_from_nearest_truncates_leading(self):
        route = _route_line()
        out = navigable_points(route, "from_nearest", nearest_index=4)
        assert len(out) == len(route) - 4
        assert out[0] is route[4]
        assert out[-1] is route[-1]

    def test_from_nearest_index_zero_returns_all(self):
        route = _route_line()
        out = navigable_points(route, "from_nearest", nearest_index=0)
        assert out == route

    def test_from_nearest_out_of_range_returns_all(self):
        route = _route_line()
        out = navigable_points(route, "from_nearest", nearest_index=999)
        assert out == route

    def test_unknown_mode_raises(self):
        with pytest.raises(ValueError):
            navigable_points(_route_line(), "sideways", 0)


class TestPlannedNavigablePoints:
    """Nav-time reduction (beginPlanningFromSavedRoute): a track is reduced
    to <= NAVIGABLE_CAP via-points only when navigation starts; waypoints
    are never reduced; the stored route is unaffected."""

    def _dense_track(self, n=400):
        return [Pt(50.0 + (0.01 if i % 2 else -0.01), 14.0 + i * 0.001) for i in range(n)]

    def test_track_reduced_at_nav_start(self):
        route = self._dense_track(400)
        out = planned_navigable_points(route, "from_first", 0, "track")
        assert len(out) <= NAVIGABLE_CAP
        # Endpoints preserved so the ride still starts/ends where recorded.
        assert out[0] is route[0]
        assert out[-1] is route[-1]

    def test_track_under_cap_unchanged(self):
        route = self._dense_track(10)
        out = planned_navigable_points(route, "from_first", 0, "track")
        assert out == route

    def test_waypoints_a_little_over_the_cap_are_all_kept(self):
        # 50 sparse stops (cap + margin) stay intact — every one is a real stop.
        route = [Pt(50.0 + i * 0.01, 14.0, name=f"Stop {i}") for i in range(50)]
        out = planned_navigable_points(route, "from_first", 0, "waypoints")
        assert len(out) == 50

    def test_hundreds_of_waypoints_are_thinned_so_they_can_be_planned(self):
        # A file with only <wpt>s, however many, is a `.waypoints` route.
        route = [Pt(50.0 + i * 0.01, 14.0, name=f"WPT{i}") for i in range(300)]
        out = planned_navigable_points(route, "from_first", 0, "waypoints")
        assert len(out) == NAVIGABLE_CAP
        assert out[0] is route[0] and out[-1] is route[-1]
        body = decl_body(strip_comments((APP / "App" / "AppStatus.swift").read_text("utf-8")),
                         "func savedRoutePlan(")
        assert "let stopLimit = RoutePoint.navigableCap + (google ? 0 : GPXGeometry.stopsOverCap)" in body
        assert "selected.count > stopLimit ? GPXGeometry.evenlySample(selected, cap: RoutePoint.navigableCap) : selected" in body

    def test_from_nearest_then_reduced(self):
        route = self._dense_track(400)
        out = planned_navigable_points(route, "from_nearest", 100, "track")
        assert len(out) <= NAVIGABLE_CAP
        # First kept point is the nearest-index slice start, not route[0].
        assert out[0] is route[100]
        assert out[-1] is route[-1]

    def test_stored_route_untouched(self):
        route = self._dense_track(400)
        _ = planned_navigable_points(route, "from_first", 0, "track")
        assert len(route) == 400  # transient reduction, source intact


# ───────────────────── preview-map bounding span ─────────────────────


class TestBoundingSpan:
    """Mirror of GPXGeometry.boundingSpan used by the route preview map."""

    def test_empty_returns_none(self):
        assert bounding_span([]) is None

    def test_center_is_midpoint_of_extent(self):
        pts = [Pt(50.0, 14.0), Pt(50.4, 14.6)]
        center_lat, center_lon, _, _ = bounding_span(pts)
        assert center_lat == pytest.approx(50.2)
        assert center_lon == pytest.approx(14.3)

    def test_padding_factor_applied(self):
        pts = [Pt(50.0, 14.0), Pt(50.0, 14.0), Pt(50.10, 14.20)]
        _, _, lat_delta, lon_delta = bounding_span(pts, padding_factor=1.35)
        # raw spans 0.10 lat / 0.20 lon, padded ×1.35.
        assert lat_delta == pytest.approx(0.135)
        assert lon_delta == pytest.approx(0.270)

    def test_single_point_uses_min_span(self):
        # A degenerate (single-point) route must not zoom to infinity —
        # both deltas clamp to the floor.
        center_lat, center_lon, lat_delta, lon_delta = bounding_span(
            [Pt(50.08, 14.43)], min_span_degrees=0.004
        )
        assert center_lat == pytest.approx(50.08)
        assert center_lon == pytest.approx(14.43)
        assert lat_delta == pytest.approx(0.004)
        assert lon_delta == pytest.approx(0.004)

    def test_tiny_route_clamps_to_min_span(self):
        # ~11 m apart → padded span still under the floor → clamped.
        pts = [Pt(50.0000, 14.0000), Pt(50.0001, 14.0001)]
        _, _, lat_delta, lon_delta = bounding_span(pts, min_span_degrees=0.004)
        assert lat_delta == pytest.approx(0.004)
        assert lon_delta == pytest.approx(0.004)

    def test_large_route_keeps_padded_span(self):
        # A big tour stays governed by the padded extent, not the floor.
        pts = [Pt(48.0, 14.0), Pt(50.0, 16.0)]
        _, _, lat_delta, lon_delta = bounding_span(pts)
        assert lat_delta == pytest.approx(2.7)   # 2.0 × 1.35
        assert lon_delta == pytest.approx(2.7)

    def test_span_independent_of_point_order(self):
        a = bounding_span([Pt(50.0, 14.0), Pt(50.5, 14.8)])
        b = bounding_span([Pt(50.5, 14.8), Pt(50.0, 14.0)])
        assert a == b


# ──────────────── saved-route list refresh on rename ─────────────────


class TestRowRerenderOnRename:
    """Pins the fix for: renaming a saved route didn't refresh the list
    row until the sheet was closed & reopened.

    SwiftUI memoises SavedRouteRow (a value-typed child) by `==`-ing the
    old and new SavedRoute. The model originally shipped an identity-only
    `==` (l.id == r.id), so a rename compared EQUAL to the stale row and
    the redraw was skipped. The fix is value-based equality (synthesised),
    which these tests lock in. `swiftui_row_rerenders` returns whether the
    framework would redraw, i.e. old != new.
    """

    def test_identity_equality_skips_rerender_on_rename(self):
        # Reproduces the BUG: same id, new name, identity-only == → no redraw.
        old = SavedRouteVM("R1", "Alps day 1")
        new = SavedRouteVM("R1", "Alps day 2")
        assert swiftui_row_rerenders(old, new, "identity") is False

    def test_value_equality_rerenders_on_rename(self):
        # The FIX: value-based == sees the name change → redraw.
        old = SavedRouteVM("R1", "Alps day 1")
        new = SavedRouteVM("R1", "Alps day 2")
        assert swiftui_row_rerenders(old, new, "value") is True

    def test_value_equality_rerenders_on_points_edit(self):
        # Editing points (delete/reorder) must also refresh the row's
        # "N pts" / distance, which identity-only equality also broke.
        old = SavedRouteVM("R1", "Route", points=("a", "b", "c"), distance_m=1000.0)
        new = SavedRouteVM("R1", "Route", points=("a", "c"), distance_m=600.0)
        assert swiftui_row_rerenders(old, new, "value") is True
        assert swiftui_row_rerenders(old, new, "identity") is False

    def test_value_equality_no_rerender_when_truly_unchanged(self):
        # Guard against the over-correction: an identical value must NOT
        # force a redraw (that would defeat memoisation entirely).
        old = SavedRouteVM("R1", "Route", points=("a", "b"), distance_m=900.0)
        new = SavedRouteVM("R1", "Route", points=("a", "b"), distance_m=900.0)
        assert swiftui_row_rerenders(old, new, "value") is False

    def test_distinct_ids_always_differ(self):
        # Different routes are never collapsed under either mode.
        old = SavedRouteVM("R1", "Route")
        new = SavedRouteVM("R2", "Route")
        assert swiftui_row_rerenders(old, new, "value") is True
        assert swiftui_row_rerenders(old, new, "identity") is True


def test_track_length_skips_the_gap_between_segments():
    seg = lambda la: f'<trkseg><trkpt lat="{la}" lon="14.0"/><trkpt lat="{la}" lon="14.01"/></trkseg>'
    gpx = f'<gpx><trk>{seg(50.0)}<trkseg></trkseg>{seg(50.1)}</trk><trk>{seg(50.2)}</trk></gpx>'
    r = import_route(gpx, "gap.gpx")
    one = lambda la: haversine(Pt(la, 14.0), Pt(la, 14.01))
    assert len(r["points"]) == 6
    assert r["total_distance_m"] == pytest.approx(one(50.0) + one(50.1) + one(50.2))
    assert r["segment_starts"] == [2, 4]


def test_rte_wins_and_drops_the_track_segment_starts():
    gpx = ('<gpx><rte><rtept lat="50.0" lon="14.0"/><rtept lat="50.1" lon="14.0"/></rte>'
           '<trk><trkseg><trkpt lat="49.0" lon="14.0"/></trkseg>'
           '<trkseg><trkpt lat="49.5" lon="14.0"/></trkseg></trk></gpx>')
    r = import_route(gpx, "both.gpx")
    assert r["segment_starts"] is None
    assert r["total_distance_m"] == pytest.approx(haversine(Pt(50.0, 14.0), Pt(50.1, 14.0)))


def test_trailing_empty_segment_stores_no_break():
    gpx = ('<gpx><trk><trkseg><trkpt lat="50.0" lon="14.0"/><trkpt lat="50.0" lon="14.01"/></trkseg>'
           '<trkseg/></trk><trk><trkseg></trkseg></trk></gpx>')
    assert import_route(gpx, "t.gpx")["segment_starts"] is None
