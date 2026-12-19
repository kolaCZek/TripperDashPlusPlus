"""Roads closed to motorcycles (issue #239).

`tools/motorcycle_bans/build.py` turns the curated list + OSM tags into the
file the app downloads; its pure logic is tested here directly (it is
stdlib Python). The Swift side is pinned with source guards: every route
`RoutingService.calculateLeg` returns has passed the ban filter, and there
is no fallback onto a banned route.
"""

from __future__ import annotations

import importlib.util
import json
import pathlib
from pathlib import Path

from tests.swift_source import decl_body, strip_comments

REPO = Path(__file__).resolve().parents[3]
_spec = importlib.util.spec_from_file_location("mb_build", REPO / "tools" / "motorcycle_bans" / "build.py")
build = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(build)


def way(wid, highway="motorway", lat=28.5, **tags):
    return {"id": wid, "type": "way", "tags": {"highway": highway, **tags},
            "geometry": [{"lat": lat, "lon": 77.2}, {"lat": lat + 0.01, "lon": 77.2}]}


# --- build.py logic ---------------------------------------------------------

def test_rdp_drops_points_within_tolerance_keeps_corners():
    # A straight line with 1 m wobble collapses to its ends…
    line = [(28.5, 77.2), (28.501, 77.20001), (28.502, 77.2)]
    assert build.simplify(line) == [(28.5, 77.2), (28.502, 77.2)]
    # …a 100 m corner stays.
    corner = [(28.5, 77.2), (28.501, 77.2), (28.501, 77.201)]
    assert build.simplify(corner) == corner


def test_chain_joins_consecutive_ways_once():
    a, b, c, d = (1, 1), (1, 2), (1, 3), (2, 2)
    # b→c listed first: the chain still starts at the head a.
    assert build.chain([[b, c], [a, b]]) == [[a, b, c]]
    # A fork at b: one branch continues the chain, the other stays its own line.
    assert sorted(build.chain([[a, b], [b, c], [b, d]])) == [[a, b, c], [b, d]]
    # A loop terminates.
    assert build.chain([[a, b], [b, a]]) == [[a, b, a]]


# A 2 km banned line due north at lon 77.2 (0.001° lat ≈ 111 m).
BANNED = [(28.50, 77.2), (28.518, 77.2)]
M_LON = 1 / (111_320 * 0.8788)                    # degrees of lon per metre at 28.5°N


def _drop(*legal):
    return build.drop_ambiguous(BANNED, build.legal_index(list(legal)))


def test_elevated_over_a_ground_road_is_dropped():
    # The legal road below, same alignment, under the middle 1 km.
    # Cut: the 1 km plus up to AMBIGUOUS_M past each of its ends.
    kept, amb, _ = _drop([(28.5045, 77.2), (28.5135, 77.2)])
    assert 1000 < amb <= 1000 + 2 * build.AMBIGUOUS_M
    assert len(kept) == 2
    assert abs(sum(build.length_m(k) for k in kept) + amb - build.length_m(BANNED)) < 1


def test_service_lane_10m_away_is_dropped_whole():
    lane = [(28.49, 77.2 + 10 * M_LON), (28.52, 77.2 + 10 * M_LON)]
    kept, amb, _ = _drop(lane)
    assert kept == [] and amb > 1990


def test_legal_road_40m_away_is_kept():
    road = [(28.49, 77.2 + 40 * M_LON), (28.52, 77.2 + 40 * M_LON)]
    assert _drop(road) == ([BANNED], 0.0, 0.0)


def test_crossing_roads_and_touching_ramp_are_kept():
    # Cross streets every ~40 m under the banned line: always within
    # AMBIGUOUS_M of it, never heading along it.
    crossings = [[(28.5 + k * 0.00036, 77.199), (28.5 + k * 0.00036, 77.201)] for k in range(50)]
    # A ramp leaving the banned line's end at 20°: alongside < AMBIGUOUS_MIN_M.
    ramp = [BANNED[1], (28.518 + 0.003 * 0.94, 77.2 + 0.003 * 0.34 * 111_320 * M_LON)]
    assert _drop(*crossings, ramp) == ([BANNED], 0.0, 0.0)


def test_short_piece_between_two_cuts_is_a_sliver():
    # Legal roads alongside 28.502–28.508 and 28.5098–28.516: 200 m between
    # them, ~150 m once each cut reaches AMBIGUOUS_M past its road's end.
    kept, amb, sliver = _drop([(28.502, 77.2), (28.508, 77.2)], [(28.5098, 77.2), (28.516, 77.2)])
    assert 140 < sliver < 170
    assert len(kept) == 2                         # the line's two ends, however short


def test_car_legal():
    assert build.car_legal({"highway": "trunk"}) and build.car_legal({"highway": "motorway_link"})
    assert build.car_legal({"highway": "service"})
    assert not build.car_legal({"highway": "service", "access": "private"})
    assert not build.car_legal({"highway": "footway"})
    assert not build.car_legal({"highway": "motorway", "motorcycle": "no"})


def test_legal_ways_skip_banned_ways_and_their_ramps():
    banned_mw = way(1, name="Some Expressway")
    split_off = way(2, name="Some Expressway")           # split from way 1 since the snapshot
    ramp = {"id": 3, "type": "way", "tags": {"highway": "motorway_link"},
            "geometry": [{"lat": 28.505, "lon": 77.2}, {"lat": 28.505, "lon": 77.21}]}
    banned_mw["geometry"].insert(1, {"lat": 28.505, "lon": 77.2})
    other_link = way(4, highway="trunk_link", lat=28.6)
    service = way(5, highway="service")
    banned_trunk = way(6, highway="trunk", lat=28.7)
    trunk_ramp = way(7, highway="trunk_link", lat=28.71)     # starts at way 6's end
    roads = [{"name": "Some Expressway (NE-9)", "status": "banned",
              "select": {"name": ["Some Expressway"], "highway": ["motorway"], "bbox": [28, 77, 29, 78]}}]
    legal = build.legal_ways([banned_mw, split_off, ramp, other_link, service, banned_trunk, trunk_ramp],
                             {1: "Some Expressway (NE-9)", 6: "Some Trunk Expressway"},
                             {1: banned_mw, 6: banned_trunk}, roads)
    assert sorted(legal) == [4, 5]


def test_matcher_constants_match_the_app():
    swift = (REPO / "TripperDashPP" / "Navigation" / "MotorcycleBans.swift").read_text(encoding="utf-8")
    for name, value in (("maxOffsetMeters", build.MAX_OFFSET_M), ("maxBearingDegrees", build.MAX_BEARING_DEG),
                        ("minRunMeters", build.MIN_RUN_M), ("leadingGapMeters", build.AMBIGUOUS_MIN_M)):
        assert f"static let {name}: Double = {value:g}\n" in swift, name
    # The kept junction stretches must stay unmatchable, even two in a row.
    assert 2 * (build.AMBIGUOUS_MIN_M + 2 * build.MAX_OFFSET_M) < build.MIN_RUN_M
    assert build.AROUND_M >= build.AMBIGUOUS_M


def test_tag_banned_only_on_motorways_and_not_toll_lanes():
    assert build.tag_banned({"highway": "motorway", "motorcycle": "no"})
    assert build.tag_banned({"highway": "motorway_link", "motor_vehicle": "no"})
    assert not build.tag_banned({"highway": "motorway", "motor_vehicle": "no", "motorcycle": "yes"})
    # Other classes: only curated roads (NH44 toll booths, MDRs were tagged wrong).
    for hw in ("trunk", "secondary", "footway", "busway", "construction"):
        assert not build.tag_banned({"highway": hw, "motorcycle": "no"})
    # NH44 Omalur: a toll-lane tag, not a ban.
    assert not build.tag_banned({"highway": "motorway", "motorcycle": "no", "toll:motorcycle": "no"})
    assert not build.tag_banned({"highway": "motorway"})


def test_union_minus_allowed_and_construction_skipped():
    ways = {w["id"]: w for w in [
        way(1, motorcycle="no", name="Tagged Flyover"),           # OSM tag only
        way(2, name="Some Expressway"),                            # curated banned
        way(3, highway="construction", name="Some Expressway"),    # not built yet
        way(4, motorcycle="no", name="Open Flyover"),              # wrong OSM tag
        way(5, name="Some Expressway", lat=10.0),                  # outside the bbox
        way(6, name="Other Road"),                                 # nothing
        way(7, highway="footway", motorcycle="no"),                # not a road
    ]}
    roads = [
        {"name": "Some Expressway (NE-9)", "status": "banned",
         "select": {"name": ["Some Expressway"], "highway": ["motorway", "construction"], "bbox": [28, 77, 29, 78]}},
        {"name": "Open Flyover", "status": "allowed", "select": {"way_ids": [4]}},
    ]
    assert build.banned_ways(ways, roads) == {1: "Tagged Flyover", 2: "Some Expressway (NE-9)"}


def test_curated_list_is_well_formed():
    curated = json.loads((REPO / "tools" / "motorcycle_bans" / "in.json").read_text(encoding="utf-8"))
    assert curated["country"] == "IN"
    names = [r["name"] for r in curated["roads"]]
    assert len(names) == len(set(names)), "duplicate road"
    for r in curated["roads"]:
        assert r["status"] in ("banned", "allowed"), r["name"]
        assert r["evidence"] and all(e["url"].startswith("http") for e in r["evidence"]), r["name"]
        sel = r["select"]
        if r.get("osm_missing"):
            continue
        assert sel.get("way_ids") or sel.get("name") or sel.get("ref"), r["name"]
        if sel.get("name") or sel.get("ref"):
            # A name/ref alone matches roads all over the country.
            s, w, n, e = sel["bbox"]
            assert s < n and w < e and sel["highway"], r["name"]
            assert "construction" not in sel["highway"], r["name"]
    # Mis-named OSM ways on the existing NH-27/NH-28 must never be banned.
    assert "Gorakhpur–Mehsi-Siliguri Expressway" not in json.dumps(curated, ensure_ascii=False)


def test_generated_file_matches_the_bundled_copy_and_format():
    site = REPO / "website" / "site" / "data" / "motorcycle-bans" / "in.json"
    bundled = REPO / "TripperDashPP" / "Navigation" / "motorcycle-bans-in.json"
    assert site.read_bytes() == bundled.read_bytes()
    doc = json.loads(site.read_text(encoding="utf-8"))
    assert doc["country"] == "IN" and len(str(doc["version"])) == 10
    assert doc["roads"]
    # The app never skips a leading run on these (service road alongside).
    curated = json.loads((REPO / "tools" / "motorcycle_bans" / "in.json").read_text(encoding="utf-8"))
    keep = {r["name"] for r in curated["roads"] if r.get("keep_alongside")}
    assert keep and {r["name"] for r in doc["roads"] if r.get("keep_alongside")} == keep
    for road in doc["roads"]:
        for line in road["lines"]:
            assert len(line) >= 4 and len(line) % 2 == 0
            assert all(round(c, 5) == c for c in line)


# --- Swift guards -------------------------------------------------------------

def _routing() -> str:
    return strip_comments((REPO / "TripperDashPP" / "Navigation" / "RoutingService.swift").read_text(encoding="utf-8"))


def test_calculate_leg_filters_banned_routes_without_fallback():
    leg = decl_body(_routing(), "func calculateLeg(")
    first = leg.index("var legal = await routesOpenToMotorcycles(fetched, to: to, fromRider: fromRider)")
    retry = leg.index("avoidHighways: true,")
    rechecked = leg.index("let retry = await routesOpenToMotorcycles(fetched, to: to, fromRider: fromRider)")
    thrown = leg.index("throw RoutingError.onlyRoadsClosedToMotorcycles(roadName: road)")
    assert first < retry < rechecked < thrown
    # Everything after the ban filter (incl. the avoid-highways/tolls
    # keep-best fallback) only sees routes open to motorcycles.
    assert "let allRoutes = legal.routes" in leg
    assert "response.routes" not in leg
    # The unfiltered routes are only ever handed to the ban filter.
    rest = leg
    for use in ("var fetched = try await", "fetched = try await", "routesOpenToMotorcycles(fetched,", "!fetched.isEmpty"):
        rest = rest.replace(use, "")
    assert "fetched" not in rest
    assert leg.count("directionsRoutes(") == 2
    # A best-only caller gets the best LEGAL route: Apple always sends alternates.
    assert "Array(chosen.prefix(alternates ? 3 : 1))" in leg
    assert "req.requestsAlternateRoutes = true" in decl_body(_routing(), "private func directionsRoutes(")
    assert "let fromRider = fromRider || (from?.isCurrentLocation ?? true)" in leg
    # The reroute / ETA hooks go through calculate(from:) with the rider's
    # GPS fix as a plain waypoint: it must say so.
    calc = decl_body(_routing(), "func calculate(from origin:")
    assert "alternates: alternates, timeout: timeout, fromRider: true)" in calc


def test_ban_filter_drops_every_hit_and_runs_off_main():
    body = decl_body(_routing(), "private func routesOpenToMotorcycles(")
    assert "await MotorcycleBans.current()" in body
    assert "await bans.bannedRuns(on: routes.map { $0.polyline.coordinateList() }," in body
    assert "ignoringLeadingRun: fromRider)" in body
    assert "kept.append(route)" in body
    src = strip_comments((REPO / "TripperDashPP" / "Navigation" / "MotorcycleBans.swift").read_text(encoding="utf-8"))
    assert "@concurrent nonisolated func bannedRuns(" in src
    assert "nonisolated struct MotorcycleBans: Sendable" in src
    # Called from @concurrent loaders: extension members need their own
    # `nonisolated` (default MainActor isolation; a CI warning, Swift 6 error).
    assert "nonisolated static func newest(of files: [Data])" in src
    assert "nonisolated private static let cacheFile" in src


def test_recompute_surfaces_the_ban_error():
    rec = decl_body(_routing(), "func recompute(")
    assert "catch RoutingError.onlyRoadsClosedToMotorcycles(let road)" in rec
    assert rec.index("throw RoutingError.onlyRoadsClosedToMotorcycles(roadName: closedRoad)") \
        < rec.index("throw RoutingError.legComputationFailed(")
    err = decl_body(_routing(), "enum RoutingError")
    assert '"No route without roads closed to motorcycles (\\(road))."' in err
    # Siri / Shortcuts say why, not "Couldn't find a route".
    app = (REPO / "TripperDashPP" / "App" / "AppStatus.swift").read_text(encoding="utf-8")
    assert app.count("if case RoutingError.onlyRoadsClosedToMotorcycles = error {") == 2


def test_list_refreshes_at_launch():
    app = (REPO / "TripperDashPP" / "App" / "TripperDashPPApp.swift").read_text(encoding="utf-8")
    assert ".task { await MotorcycleBans.refreshIfStale() }" in app


def test_keep_alongside_roads_stay_banned_in_full():
    """Expressways with service roads along the whole corridor would lose
    almost everything to the ambiguity cut (Bengaluru–Mysuru kept 3.6 of
    233 km), so they opt out of it and stay banned in full."""
    import json
    root = pathlib.Path(__file__).resolve().parents[3]
    roads = json.loads((root / "tools/motorcycle_bans/in.json").read_text(encoding="utf-8"))["roads"]
    keep = {r["name"] for r in roads if r.get("keep_alongside")}
    assert "Bengaluru–Mysuru Expressway (NH-275)" in keep
    assert all(r["status"] == "banned" for r in roads if r.get("keep_alongside"))
    src = (root / "tools/motorcycle_bans/build.py").read_text(encoding="utf-8")
    assert "if name in keep_alongside:" in src


def test_unnamed_road_fallback_matches_swift():
    """bannedRun must not link far-apart ramps by build.py's shared fallback
    name, so the Swift constant has to be that exact string."""
    root = pathlib.Path(__file__).resolve().parents[3]
    py = (root / "tools/motorcycle_bans/build.py").read_text(encoding="utf-8")
    swift = (root / "TripperDashPP/Navigation/MotorcycleBans.swift").read_text(encoding="utf-8")
    assert 'or "Road closed to motorcycles"' in py
    assert 'static let unnamedRoad = "Road closed to motorcycles"' in swift
    assert "name != Self.unnamedRoad && leadingRoads.contains(name)" in swift


# --- detour: a legal point beside a closed road (Atal Setu, Goa) ------------

def _detour_of(doc, prefix="Atal Setu, Goa"):
    road = next(r for r in doc["roads"] if r["name"].startswith(prefix))
    return road, road["detour"]


def _dist_m(p, line):
    import math
    lat0 = math.radians(p[0])
    def xy(la, lo):
        return (math.radians(lo) * 6371000 * math.cos(lat0), math.radians(la) * 6371000)
    q = xy(*p)
    best = 1e18
    for i in range(0, len(line) - 2, 2):
        (ax, ay), (bx, by) = xy(line[i], line[i + 1]), xy(line[i + 2], line[i + 3])
        dx, dy = bx - ax, by - ay
        t = 0 if dx == dy == 0 else max(0, min(1, ((q[0] - ax) * dx + (q[1] - ay) * dy) / (dx * dx + dy * dy)))
        best = min(best, math.hypot(q[0] - ax - t * dx, q[1] - ay - t * dy))
    return best


def test_the_goa_detour_is_in_every_copy_and_not_on_the_closed_road():
    curated = json.loads((REPO / "tools" / "motorcycle_bans" / "in.json").read_text(encoding="utf-8"))
    site = json.loads((REPO / "website" / "site" / "data" / "motorcycle-bans" / "in.json").read_text(encoding="utf-8"))
    croad, cdet = _detour_of(curated)
    sroad, sdet = _detour_of(site)
    assert cdet == sdet and cdet["name"] and croad["status"] == "banned"
    # The stop must not read as the closed road itself: farther from every
    # line of it than the matcher's offset (the list is what the app checks).
    for line in sroad["lines"]:
        assert _dist_m((cdet["lat"], cdet["lon"]), line) > build.MAX_OFFSET_M


def test_build_carries_only_the_curated_detours():
    src = (REPO / "tools" / "motorcycle_bans" / "build.py").read_text(encoding="utf-8")
    assert 'detours = {r["name"]: r["detour"] for r in roads if r.get("detour")}' in src
    assert '**({"detour": detours[name]} if name in detours else {})' in src


def test_detour_is_added_once_per_crossing_by_the_planner_and_never_on_a_track():
    app = strip_comments((REPO / "TripperDashPP" / "App" / "AppStatus.swift").read_text(encoding="utf-8"))
    add = decl_body(app, "private func addDetourStop(")
    assert "!plan.isTrack" in add and "MotorcycleBans.current()?.detour(for: road)" in add
    pr = strip_comments((REPO / "TripperDashPP" / "Navigation" / "Models" / "PlannedRoute.swift").read_text(encoding="utf-8"))
    leg = decl_body(pr, "func legForDetour(")
    # a leg that already touches the detour is skipped: no loop, one stop per crossing of the bridge
    assert "guard ap >= 100, pb >= 100 else { return nil }" in leg
    assert "dirty.sorted().compactMap" in leg                               # a tie is the lower index, every run
    # not a plan-wide check (it left a round trip's second crossing unrouted), in any spelling
    assert "waypoints.contains" not in add and "PolylineMath.haversine" not in add
    # the `defer` already has one: the second is the one before the second pass
    assert decl_body(app, "func recomputeDirtyLegs(").count("recomputingLegs.subtract(dirty)") == 2
    assert "plan.addWaypoint(Waypoint(name: detour.name, coordinate: detour.coordinate), at: leg + 1)" in add
    # the leg it lies on, not the first one that failed for any reason
    assert "let leg = plan.legForDetour(detour.coordinate, among: dirty)" in add
    # a Shortcut recognises its own plan by the stop ids: the added stop must not orphan it
    assert add.index("let own = ownPlanStaged") < add.index("plan.addWaypoint(")
    assert "if own { shortcutStopIds = plan.waypoints.map(\\.id) }" in add
    rec = decl_body(app, "func recomputeDirtyLegs(")
    assert "if case RoutingError.onlyRoadsClosedToMotorcycles(let road) = error," in rec
    # every leg still without a route is tried again, not just the two new halves
    assert "recomputeDirtyLegs(Set(plan.legs.indices.filter { !plan.legs[$0].isComputed }), in: plan)" in rec
    # the detour is tried BEFORE the error is shown, and a ride's own routing
    # (RoutingService.recompute, replacePlan) never adds a stop to a running plan
    assert rec.index("addDetourStop(past: road") < rec.index("planError = (error as?")
    assert "addDetourStop" not in _routing()
