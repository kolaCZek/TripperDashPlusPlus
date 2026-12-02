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


def test_tag_banned_needs_a_car_road_and_respects_motorcycle_yes():
    assert build.tag_banned({"highway": "motorway", "motorcycle": "no"})
    assert build.tag_banned({"highway": "trunk", "motor_vehicle": "no"})
    assert not build.tag_banned({"highway": "trunk", "motor_vehicle": "no", "motorcycle": "yes"})
    for hw in ("footway", "path", "cycleway", "busway", "track", "steps", "pedestrian", "construction"):
        assert not build.tag_banned({"highway": hw, "motorcycle": "no"})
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
    for road in doc["roads"]:
        for line in road["lines"]:
            assert len(line) >= 4 and len(line) % 2 == 0
            assert all(round(c, 5) == c for c in line)


# --- Swift guards -------------------------------------------------------------

def _routing() -> str:
    return strip_comments((REPO / "TripperDashPP" / "Navigation" / "RoutingService.swift").read_text(encoding="utf-8"))


def test_calculate_leg_filters_banned_routes_without_fallback():
    leg = decl_body(_routing(), "func calculateLeg(")
    first = leg.index("var legal = await routesOpenToMotorcycles(fetched, to: to)")
    retry = leg.index("avoidHighways: true,")
    rechecked = leg.index("let retry = await routesOpenToMotorcycles(fetched, to: to)")
    thrown = leg.index("throw RoutingError.onlyRoadsClosedToMotorcycles(roadName: road)")
    assert first < retry < rechecked < thrown
    # Everything after the ban filter (incl. the avoid-highways/tolls
    # keep-best fallback) only sees routes open to motorcycles.
    assert "let allRoutes = legal.routes" in leg
    assert "response.routes" not in leg and "fetched[" not in leg
    assert leg.count("directionsRoutes(") == 2


def test_ban_filter_drops_every_hit_and_runs_off_main():
    body = decl_body(_routing(), "private func routesOpenToMotorcycles(")
    assert "await MotorcycleBans.current()" in body
    assert "await bans.bannedRuns(on: routes.map { $0.polyline.coordinateList() })" in body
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


def test_list_refreshes_at_launch():
    app = (REPO / "TripperDashPP" / "App" / "TripperDashPPApp.swift").read_text(encoding="utf-8")
    assert ".task { await MotorcycleBans.refreshIfStale() }" in app
