"""Road hazards (speed bumps, level crossings, fords) from OSM.

Python mirror of the pure Swift logic (no Swift compiler on the host) plus
source drift guards on its wiring:
  - `RoadHazard.kind` (tags -> kind) and `RoadHazard.along` (route match),
  - `RoadHazardAnnouncer` (warn distances, cluster, town rule, MapKit
    railroad step), mirrored 1:1 and pinned on the same scenarios as the
    Swift tests in `SpeedCameraAnnouncerTests.swift`,
  - free ride gets the hazards in the camera query (no extra request), a
    route per ~20 km piece (any length; a reroute fetches only its new
    road), and the cache schema is bumped,
  - settings default ON with backward-compatible decoding, the toggles sit
    with the camera toggles, the voice is gated and retried, the map setter
    marks the frame dirty, every language has the phrases.
"""

from __future__ import annotations

import math
import re
from pathlib import Path

from tests.swift_source import decl_body, strip_comments

APP = Path(__file__).resolve().parents[3] / "TripperDashPP"


def _src(rel: str) -> str:
    return (APP / rel).read_text(encoding="utf-8")


# --- Mirror ---------------------------------------------------------------

BUMP_VALUES = {"bump", "hump", "table", "cushion", "mini_bumps", "dip", "double_dip"}
MAX_LATERAL = 15.0
BUMP_WARN, WARN, CLUSTER, BUMP_QUIET, FORGET = 200.0, 400.0, 150.0, 500.0, 700.0
HAZARD_MAX_BOX_KM2 = 5_000.0
ROCK_SIGNS = {"falling_rocks", "landslide", "rock_slide"}
SLIPPERY_SIGNS = {"slippery", "slippery_road", "ice", "loose_gravel"}
ANIMAL_SIGNS = {"animal_crossing", "wild_animals", "deer"}
OTHER_SIGNS = {"dangerous_junction", "road_narrows", "damaged_road", "pothole", "side_winds"}
WARNING_SIGNS = ROCK_SIGNS | SLIPPERY_SIGNS | ANIMAL_SIGNS | OTHER_SIGNS


def kind(tags: dict) -> str | None:
    if tags.get("railway") == "level_crossing":
        return "levelCrossing"
    if tags.get("ford") == "yes":
        return "ford"
    if tags.get("traffic_calming") in BUMP_VALUES:
        return "bump"
    if tags.get("hazard") in WARNING_SIGNS:
        return "warning"
    if tags.get("barrier") == "toll_booth":
        return "toll"
    if tags.get("barrier") == "border_control":
        return "border"
    return None


def haversine(lat1, lon1, lat2, lon2):
    r = 6_371_000.0
    dlat, dlon = math.radians(lat2 - lat1), math.radians(lon2 - lon1)
    a = math.sin(dlat / 2) ** 2 + math.cos(math.radians(lat1)) * math.cos(math.radians(lat2)) * math.sin(dlon / 2) ** 2
    return r * 2 * math.atan2(math.sqrt(a), math.sqrt(1 - a))


def along(route, hazards, max_m=MAX_LATERAL):
    """Mirror of `RoadHazard.along` (grid of 0.001 deg cells)."""
    if len(route) < 2 or not hazards:
        return []

    def meters(a_lat, a_lon, b_lat, b_lon):
        x = (b_lon - a_lon) * math.cos(a_lat * math.pi / 180)
        return math.hypot(x, b_lat - a_lat) * 111_320

    idx = lambda deg: math.floor(deg * 1000)
    grid: dict = {}
    for (alat, alon), (blat, blon) in zip(route, route[1:]):
        n = max(1, int(meters(alat, alon, blat, blon) / 10))
        for i in range(n + 1):
            t = i / n
            p = (alat + (blat - alat) * t, alon + (blon - alon) * t)
            grid.setdefault((idx(p[0]), idx(p[1])), []).append(p)
    out = []
    for h in hazards:
        cells = [(idx(h["lat"]) + dy, idx(h["lon"]) + dx) for dy in (-1, 0, 1) for dx in (-1, 0, 1)]
        if any(meters(h["lat"], h["lon"], q[0], q[1]) <= max_m for c in cells for q in grid.get(c, [])):
            out.append(h)
    return out


def _project(route, lat, lon):
    """Mirror of `RouteProjection.project` -> (along, lateral)."""
    cum = [0.0]
    for (a, b) in zip(route, route[1:]):
        cum.append(cum[-1] + haversine(a[0], a[1], b[0], b[1]))
    best = (math.inf, 0.0)
    for i, (a, b) in enumerate(zip(route, route[1:])):
        mlat, mlon = 111_320.0, 111_320.0 * math.cos(math.radians(a[0]))
        bx, by = (b[1] - a[1]) * mlon, (b[0] - a[0]) * mlat
        px, py = (lon - a[1]) * mlon, (lat - a[0]) * mlat
        seg = bx * bx + by * by
        t = max(0.0, min(1.0, (px * bx + py * by) / seg)) if seg > 0 else 0.0
        foot = (a[0] + t * by / mlat, a[1] + t * bx / mlon)
        lateral = haversine(lat, lon, foot[0], foot[1])
        if lateral < best[0]:
            best = (lateral, cum[i] + t * (cum[i + 1] - cum[i]))
    return best[1], best[0]


class Announcer:
    """Mirror of `RoadHazardAnnouncer`."""

    def __init__(self):
        self.handled, self.last_bump = [], None

    def on_tick(self, rider, route, hazards, skip=None):
        r_along, _ = _project(route, *rider)
        dist = lambda h, lat, lon: haversine(h["lat"], h["lon"], lat, lon)
        self.handled = [x for x in self.handled if dist(x, *rider) <= FORGET]
        if self.last_bump is not None and dist(self.last_bump, *rider) > FORGET:
            self.last_bump = None
        in_range = []
        for h in hazards:
            if any(x["id"] == h["id"] for x in self.handled) or dist(h, *rider) > WARN:
                continue
            h_along, lateral = _project(route, h["lat"], h["lon"])
            ahead = h_along - r_along
            if lateral > MAX_LATERAL or ahead <= 0 or ahead > (BUMP_WARN if h["kind"] == "bump" else WARN):
                continue
            in_range.append((ahead, h))
        for _, h in sorted(in_range, key=lambda x: x[0]):
            silent = (
                any(x["kind"] == h["kind"] and dist(x, h["lat"], h["lon"]) <= CLUSTER for x in self.handled)
                or (h["kind"] == "bump" and self.last_bump is not None
                    and dist(self.last_bump, h["lat"], h["lon"]) <= BUMP_QUIET)
                or (h["kind"] == "levelCrossing" and skip is not None and dist(h, *skip) <= CLUSTER)
            )
            if not silent:
                return h
            self.handled.append(h)
        return None

    def did_speak(self, h):
        self.handled.append(h)
        if h["kind"] == "bump":
            self.last_bump = h


ROUTE = [(50.0, 14.0), (50.02, 14.0)]


def hz(i, dlat, k="bump", dlon=0.0):
    return {"id": i, "lat": 50.0 + dlat, "lon": 14.0 + dlon, "kind": k}


def ride(hazards, skip=None):
    a, spoken = Announcer(), []
    for step in range(90):
        h = a.on_tick((50.0 + step * 0.00018, 14.0), ROUTE, hazards, skip)
        if h:
            a.did_speak(h)
            spoken.append(h["id"])
    return spoken


# --- Mirror tests (same scenarios as the Swift tests) ---------------------

def test_tags_to_kind():
    for v in BUMP_VALUES:
        assert kind({"traffic_calming": v}) == "bump"
    for v in ("chicane", "choker", "island", "rumble_strip", "painted_table", "yes"):
        assert kind({"traffic_calming": v}) is None
    assert kind({"railway": "level_crossing"}) == "levelCrossing"
    assert kind({"railway": "crossing"}) is None
    assert kind({"railway": "tram_level_crossing"}) is None
    assert kind({"ford": "yes"}) == "ford"
    assert kind({"ford": "stepping_stones"}) is None
    for v in WARNING_SIGNS:
        assert kind({"hazard": v}) == "warning"
    for v in ("curve", "curves", "turn", "children", "pedestrians", "school_zone", "cattle", "rockfall"):
        assert kind({"hazard": v}) is None
    assert kind({"barrier": "toll_booth"}) == "toll"
    assert kind({"barrier": "border_control"}) == "border"
    assert kind({"barrier": "gate"}) is None


def test_only_route_hazards_are_kept():
    kept = along(ROUTE, [hz(1, 0.005), hz(2, 0.005, dlon=0.00014), hz(5, 0.005, dlon=0.00028),
                         hz(3, 0.005, dlon=0.00084), hz(4, 0.03)])
    assert [h["id"] for h in kept] == [1, 2]


def test_along_is_fast_on_a_town_sized_set():
    # 8k hazards (more than the Praha-Plzen box's 6.7k) against a 200 km route: grid, not O(n*m).
    import time
    route = [(50.0 + i * 0.0018, 14.0) for i in range(1000)]
    hazards = [hz(i, (i % 1800) * 0.001, dlon=(i % 7) * 0.0002) for i in range(8000)]
    t = time.perf_counter()
    kept = along(route, hazards)
    assert time.perf_counter() - t < 10
    assert {h["id"] % 7 for h in kept} == {0, 1}   # 0, 14, 29, 43 … m off; 15 m gate


def test_warn_distances():
    a = Announcer()
    assert a.on_tick((50.0, 14.0), ROUTE, [hz(1, 0.0020)]) is None
    assert a.on_tick((50.0, 14.0), ROUTE, [hz(1, 0.0017)])["id"] == 1
    hit = a.on_tick((50.0, 14.0), ROUTE, [hz(3, 0.0038, "ford"), hz(2, 0.0035, "levelCrossing")])
    assert hit["id"] == 2


def test_parallel_street_is_silent():
    assert Announcer().on_tick((50.0, 14.0), ROUTE, [hz(1, 0.001, dlon=0.00056)]) is None


def test_series_town_and_crossing_rules():
    assert ride([hz(1, 0.003), hz(2, 0.004), hz(3, 0.005), hz(4, 0.006)]) == [1]
    assert ride([hz(1, 0.001), hz(2, 0.00325), hz(3, 0.00675)]) == [1, 3]
    assert ride([hz(2, 0.003, "levelCrossing"), hz(3, 0.0058, "levelCrossing")]) == [2, 3]
    assert ride([hz(2, 0.003), hz(3, 0.0058)]) == [2]
    assert ride([hz(2, 0.003, "levelCrossing"), hz(4, 0.0032, "levelCrossing")]) == [2]
    assert set(ride([hz(1, 0.003), hz(5, 0.0031, "ford")])) == {1, 5}


def test_mapkit_railroad_step_owns_the_crossing():
    assert ride([hz(2, 0.003, "levelCrossing")], skip=(50.0034, 14.0)) == []
    assert ride([hz(2, 0.003, "levelCrossing")]) == [2]


def test_busy_voice_retries():
    a = Announcer()
    assert a.on_tick((50.0, 14.0), ROUTE, [hz(1, 0.001)])["id"] == 1
    assert a.on_tick((50.0002, 14.0), ROUTE, [hz(1, 0.001)])["id"] == 1
    a.did_speak(hz(1, 0.001))
    assert a.on_tick((50.0004, 14.0), ROUTE, [hz(1, 0.001)]) is None


def test_announced_hazard_stays_quiet_until_left_behind():
    a, b = Announcer(), hz(1, 0.0017)
    assert a.on_tick((50.0, 14.0), ROUTE, [b])["id"] == 1
    a.did_speak(b)
    assert a.on_tick((50.0001, 14.0), ROUTE, [b]) is None      # reroute, still near
    a.on_tick((50.009, 14.0), ROUTE, [b])                       # ~800 m past: forgotten
    assert a.on_tick((50.0, 14.0), ROUTE, [b])["id"] == 1       # a later pass warns again


def _area_km2(s, w, n, e):
    return (n - s) * 111.32 * (e - w) * 111.32 * math.cos(math.radians((n + s) / 2))


def test_hazard_box_cap_matches_the_measured_boxes():
    # Measured 12/2026: Praha-Plzen box fine within 10 s; Praha-Brno timed out.
    assert _area_km2(49.70, 13.30, 50.15, 14.60) <= HAZARD_MAX_BOX_KM2
    assert _area_km2(49.18, 14.38, 50.12, 16.65) > HAZARD_MAX_BOX_KM2


# --- Drift guards -----------------------------------------------------------

def _num(src: str, name: str) -> float:
    m = re.search(rf"static let {name}: Double = ([\d_]+)", src)
    assert m, name
    return float(m.group(1).replace("_", ""))


def test_mirror_constants_match_swift():
    svc = _src("RideAlerts/SpeedCameraService.swift")
    ann = _src("RideAlerts/SpeedCameraAnnouncer.swift")
    assert _num(svc, "maxLateralMeters") == MAX_LATERAL
    assert _num(svc, "hazardMaxBoxKm2") == HAZARD_MAX_BOX_KM2
    for name, val in (("bumpWarnMeters", BUMP_WARN), ("warnMeters", WARN),
                      ("clusterMeters", CLUSTER), ("bumpQuietMeters", BUMP_QUIET)):
        assert _num(decl_body(ann, "struct RoadHazardAnnouncer"), name) == val, name
    assert _num(decl_body(ann, "struct RoadHazardAnnouncer"), "forgetMeters") == FORGET
    vals = re.search(r"bumpValues: Set<String> = \[(.*?)\]", svc, re.S).group(1)
    assert set(re.findall(r'"(\w+)"', vals)) == BUMP_VALUES
    for name, vals in (("rockSigns", ROCK_SIGNS), ("slipperySigns", SLIPPERY_SIGNS),
                       ("animalSigns", ANIMAL_SIGNS), ("otherSigns", OTHER_SIGNS)):
        got = re.search(rf"static let {name}: Set<String> = \[(.*?)\]", svc, re.S).group(1)
        assert set(re.findall(r'"(\w+)"', got)) == vals, name
    kind_body = strip_comments(decl_body(svc, "static func kind(tags:"))
    for needle in ('tags["railway"] == "level_crossing"', 'tags["ford"] == "yes"',
                   'tags["traffic_calming"], bumpValues.contains(t)',
                   'tags["hazard"], warningSigns.contains(h)', 'tags["barrier"] == "toll_booth"',
                   'tags["barrier"] == "border_control"'):
        assert needle in kind_body, needle


def _hazard_pieces(points, claimed=()):
    """Mirror of SpeedCameraService.hazardPieces (planar metres, 1 km
    buffer): a box per ~20 km piece, minus pieces with every segment inside
    one claimed box."""
    from tests.test_speed_limit_sign import _chunks

    def box(c):
        xs, ys = [p[0] for p in c], [p[1] for p in c]
        return (min(xs) - 1000, min(ys) - 1000, max(xs) + 1000, max(ys) + 1000)

    def inside(b, p):
        return b[0] <= p[0] <= b[2] and b[1] <= p[1] <= b[3]

    return [box(c) for c in _chunks(points, 20_000)
            if not all(any(inside(b, a) and inside(b, q) for b in claimed) for a, q in zip(c, c[1:]))]


def test_route_hazards_come_per_piece_and_a_reroute_fetches_only_new_road():
    # Same scenario as the Swift test: 100 km diagonal, its box 72x72 km
    # (over the cap), each piece under it, the whole route covered.
    long = [(i * 707, i * 707) for i in range(101)]
    boxes = _hazard_pieces(long)
    assert len(boxes) >= 4
    assert all((b[2] - b[0]) * (b[3] - b[1]) / 1e6 <= HAZARD_MAX_BOX_KM2 for b in boxes)
    assert all(any(b[0] <= p[0] <= b[2] and b[1] <= p[1] <= b[3] for b in boxes) for p in long)
    # Claimed: nothing again; a reroute 30 km in onto a road 10 km east
    # fetches its new pieces only.
    assert _hazard_pieces(long, boxes) == []
    x0 = 30 * 707
    reroute = long[:31] + [(x0 + 10_000 + i * 707, x0 + i * 707) for i in range(41)]
    fresh = _hazard_pieces(reroute, boxes)
    assert 0 < len(fresh) < len(_hazard_pieces(reroute))


def test_hazards_ride_in_the_camera_query_and_cache():
    svc = strip_comments(_src("RideAlerts/SpeedCameraService.swift"))
    fetch = decl_body(svc, "private func fetch(box: BBox, hazards kinds: Set<RoadHazard.Kind> = Set(RoadHazard.Kind.allCases))")
    assert fetch.count("overpass(") == 1, "one request for cameras + hazards"
    for needle in ('node["traffic_calming"]', 'node["railway"="level_crossing"]', 'node["ford"="yes"]',
                   "!union.isEmpty && box.areaKm2 <= Self.hazardMaxBoxKm2", "hazards: Self.makeHazards(elements)"):
        assert needle in fetch, needle
    # A route's query is cameras + sections only; its hazards come per piece.
    along = decl_body(svc, "func camerasAlong(route coords:")
    assert along.count("fetch(box:") == 1 and "try await fetch(box: box, hazards: [])" in along
    assert "saveCache" not in along[along.index("} catch {"):]
    # Free ride: crossings, fords, toll booths and borders around the rider;
    # no bumps (a town's every side street) and no warning signs (no route to
    # gate them on); under a key of its own.
    around = decl_body(svc, "func camerasAround(center:")
    assert "fetch(box: box, hazards: Self.aroundHazardKinds)" in around
    assert "static let aroundHazardKinds: Set<RoadHazard.Kind> = [.levelCrossing, .ford, .toll, .border]" in svc
    assert 'box.cacheKey + "-around"' in around
    for needle in ('(.warning, #"node["hazard"~"^("# + signs + #")$"]"#)', '(.toll, #"node["barrier"="toll_booth"]"#)',
                   '(.border, #"node["barrier"="border_control"]"#)', 'RoadHazard.warningSigns.sorted().joined(separator: "|")'):
        assert needle in fetch, needle
    assert "private static let cacheSchema = 4" in svc
    # A route's hazards: per piece (every kind), cached under the piece's own
    # key, nil on failure so the caller retries.
    piece = decl_body(svc, "func hazards(in box: BBox)")
    assert 'let key = box.cacheKey + "-hazards"' in piece
    assert "try await fetch(box: box)" in piece and "saveCache(key: key, data: data)" in piece
    assert "return nil" in piece[piece.index("} catch {"):]
    pieces = decl_body(svc, "nonisolated static func hazardPieces(")
    assert "SpeedLimitService.chunks(of: coords, meters: SpeedLimitService.chunkMeters)" in pieces
    assert "claimed.contains { $0.contains(a) && $0.contains(b) }" in pieces
    assert "hazards: env.hazards ?? []" in svc and "hazards: data.hazards" in svc
    assert "hazards: hazards + other.hazards.filter" in svc


def test_settings_default_on_and_decode_old_blobs():
    s = _src("Navigation/Models/DashNavSettings.swift")
    for name in ("roadHazardsEnabled", "voiceRoadHazardsEnabled", "hazardBumpsEnabled", "hazardCrossingsEnabled",
                 "hazardFordsEnabled", "hazardWarningsEnabled", "hazardTollsEnabled"):
        assert f"var {name}: Bool = true" in s
        assert f"var {name}: Bool?" in s
        assert f"self.{name} = p.{name} ?? true" in s
        assert f"{name}: {name}," in s


def test_last_kind_off_turns_the_layer_off_and_back_on_ticks_all():
    s = strip_comments(_src("Navigation/Models/DashNavSettings.swift"))
    master = decl_body(s, "var roadHazardsEnabled: Bool = true")
    assert "if roadHazardsEnabled && !oldValue && !anyHazardKind {" in master
    for k in ("hazardBumpsEnabled", "hazardCrossingsEnabled", "hazardFordsEnabled",
              "hazardWarningsEnabled", "hazardTollsEnabled"):
        assert f"{k} = true" in master, k
        assert "allHazardKindsOff(); persist()" in decl_body(s, f"var {k}: Bool = true"), k
    off = decl_body(s, "private func allHazardKindsOff()")
    assert "if !anyHazardKind { roadHazardsEnabled = false }" in off
    assert ("hazardBumpsEnabled || hazardCrossingsEnabled || hazardFordsEnabled || hazardWarningsEnabled"
            " || hazardTollsEnabled") in s


def test_toggles_sit_with_the_camera_toggles():
    ui = strip_comments(_src("UI/StreamingView.swift"))
    nav = decl_body(ui, "private struct NavigationSettings: View")
    order = ['Text("Speed cameras")', 'Text("Speak speed-camera alerts")', 'Text("Road hazards")',
             'Label("Speed bumps"', 'Label("Railway crossings"', 'Label("Fords"',
             'Label("Warning signs"', 'Label("Toll booths and borders"',
             'Text("Speak road-hazard alerts")', 'Picker("Speed limit"']
    assert [nav.index(x) for x in order] == sorted(nav.index(x) for x in order)
    speak = nav[:nav.index('Text("Speak road-hazard alerts")')]
    assert "voiceEnabled && status.dashNavSettings.roadHazardsEnabled" in speak[speak.rindex("if "):]


def test_voice_and_map_wiring():
    loop = strip_comments(_src("Navigation/ActiveNavLoop.swift"))
    emit = decl_body(loop, "private func emitHazardVoice(")
    for needle in ("settings.voiceEnabled", "settings.roadHazardsEnabled", "settings.voiceRoadHazardsEnabled",
                   "hazardAnnouncer.onTick(", "if case .railroad = kind", "VoicePhrase.roadHazard(",
                   "priority: .advisory", "if voice.speak(", "hazardAnnouncer.didSpeak(hazard)"):
        assert needle in emit, needle
    tick = loop[loop.index("if !isRerouting {"):]
    assert tick.index("emitCameraVoice()") < tick.index("emitHazardVoice(kind: kind, maneuverNode: maneuverNode)")
    # A reroute / leg change hands the same hazards again: not re-armed.
    assert "hazardAnnouncer.reset()" not in decl_body(loop, "func setRoadHazards(")

    app = strip_comments(_src("App/AppStatus.swift"))
    pf = decl_body(app, "func prefetchSpeedCameras(for route: MKPolyline, extending: Bool = false)")
    assert "hazardRoute = coords" in pf
    covered = pf[pf.index("if extending, speedCameraCoverage.contains"):]
    assert covered.index("installRoadHazards()") < covered.index("return")
    # Fetch only for a layer that shows something: cameras, or a ticked kind.
    assert "guard dashNavSettings.speedCamerasEnabled || !shownHazardKinds.isEmpty else {" in pf
    # The camera retry is for the cameras only (the route query has no hazards).
    assert "guard self.dashNavSettings.speedCamerasEnabled else {" in pf
    # Re-matched to the new route before any fetch (old triangles gone).
    fresh = pf[pf.index("if !extending {"):]
    assert fresh.index("speedCameraCoverage = []") < fresh.index("installRoadHazards()") < fresh.index("guard dashNavSettings")
    # The hazard pieces on every path out (after a fresh start's reset);
    # cameras off: no route query (it has only cameras), hazards still come.
    assert "defer { prefetchHazardPieces() }" in pf
    assert pf.index("hazardRoute = coords") < pf.index("defer { prefetchHazardPieces() }") < pf.index("if extending,")
    skip = pf[pf.index("if !dashNavSettings.speedCamerasEnabled {"):]
    assert skip.index("installRideAlerts()") < skip.index("return") < skip.index("speedCameraCoverage.append(box)")
    hp = decl_body(app, "private func prefetchHazardPieces()")
    for needle in ("hazardPiecesClaimed = []", "guard !shownHazardKinds.isEmpty else { return }",
                   "SpeedCameraService.hazardPieces(of: hazardRoute, notIn: hazardPiecesClaimed)",
                   "hazardPiecesClaimed += boxes", "await SpeedCameraService.shared.hazards(in: box)",
                   "generation == self.speedCameraGeneration", "self.installRoadHazards()",
                   "retryDelay = min(retryDelay * 2, AppStatus.speedLimitRetryMaxSeconds)",
                   "self.hazardPiecesClaimed.removeAll { pending.contains($0) }",
                   # Stops on a ride's end or the layer off, before each piece.
                   "guard self.activeNavigator.isNavigating, !self.shownHazardKinds.isEmpty else {",
                   # A piece a reroute left is skipped and unclaimed.
                   "if !self.hazardRoute.contains(where: { box.contains($0) }) {",
                   "self.hazardPiecesClaimed.removeAll { $0 == box }",
                   "guard generation == self.speedCameraGeneration, self.activeNavigator.isNavigating else { continue }",
                   "with: SpeedCameraData(cameras: [], sections: [], hazards: hazards))"):
        assert needle in hp, needle
    assert hp.index("if !self.hazardRoute.contains") < hp.index("await SpeedCameraService.shared.hazards(in: box)")
    # Each piece leaves `pending` on both paths (else the skip spins the main
    # actor with no await, and a merged piece is fetched forever).
    skip = hp[hp.index("if !self.hazardRoute.contains"):]
    assert skip.index("pending.removeFirst()") < skip.index("continue")
    merged = hp[hp.index("with: SpeedCameraData(cameras: [], sections: [], hazards: hazards))"):]
    assert merged.index("self.installRoadHazards()") < merged.index("pending.removeFirst()") < merged.index("if pending.isEmpty { return }")
    # A hazard kind turned on mid-ride inside the covered area fetches its pieces.
    obs = decl_body(app, "private func observeSpeedCameraToggle()")
    assert obs.index("self.installRoadHazards()") < obs.index("self.prefetchHazardPieces()") < obs.index("self.prefetchSpeedCameras(for: route")
    # A ride's end re-arms the hazard announcer (not a reroute: setRoadHazards).
    assert loop.count("cameraAnnouncer.reset()\n        hazardAnnouncer.reset()") == 1
    assert loop.count("cameraAnnouncer.reset()\n            hazardAnnouncer.reset()") == 1
    # The trim counts from the rider, not from the start of their segment.
    ann = strip_comments(_src("RideAlerts/SpeedCameraAnnouncer.swift"))
    assert "trimmedTo: Self.warnMeters + 200 + intoSegment)" in decl_body(ann, "struct RoadHazardAnnouncer")
    inst = decl_body(app, "private func installRoadHazards()")
    assert "RoadHazard.along(route: hazardRoute" in inst and "dashNavSettings.roadHazardsEnabled" in inst
    # Only the ticked kinds reach the map and the voice, on a route and in free ride.
    assert "speedCameraData.hazards.filter { kinds.contains($0.kind) }" in inst
    kinds = decl_body(app, "private var shownHazardKinds: Set<RoadHazard.Kind>")
    for flag, kind in (("hazardBumpsEnabled", ".bump"), ("hazardCrossingsEnabled", ".levelCrossing"),
                       ("hazardFordsEnabled", ".ford"), ("hazardWarningsEnabled", ".warning")):
        assert f"if s.{flag} {{ kinds.insert({kind}) }}" in kinds, flag
    assert "if s.hazardTollsEnabled { kinds.formUnion([.toll, .border]) }" in kinds
    free = decl_body(app, "private func prefetchFreeRideCameras(around center: CLLocationCoordinate2D)")
    assert "setRoadHazards(data.hazards.filter { kinds.contains($0.kind) })" in free
    assert "let kinds = self.shownHazardKinds.intersection(SpeedCameraService.aroundHazardKinds)" in free
    # Free ride: no route set for the loop's voice; fetch only what it draws.
    assert "roadHazardsOnRoute = []" in free and "activeNavLoop?.setRoadHazards([])" in free
    assert "!shownHazardKinds.isDisjoint(with: SpeedCameraService.aroundHazardKinds)" in free
    # Route bumps never reach free ride; free-ride crossings never reach nav.
    assert "mapViewSource.setRoadHazards([])" in decl_body(app, "private func installFreeRideContent()")
    assert "mapViewSource.setRoadHazards([])" in decl_body(app, "func stopFreeRide()")
    obs = decl_body(app, "private func observeSpeedCameraToggle()")
    for flag in ("speedCamerasEnabled", "roadHazardsEnabled", "hazardBumpsEnabled", "hazardCrossingsEnabled",
                 "hazardFordsEnabled", "hazardWarningsEnabled", "hazardTollsEnabled"):
        assert f"_ = dashNavSettings.{flag}" in obs, flag
    # Mid-ride flip inside the covered area: re-filter, no refetch (that
    # re-armed the camera voice and emptied the section panel).
    nav = obs[obs.index("if self.activeNavigator.isNavigating"):obs.index("} else if self.isFreeRiding")]
    covered = nav[nav.index("? self.speedCameraCoverage.contains"):]
    assert covered.index("self.installRoadHazards()") < covered.index("} else {") < covered.index("self.prefetchSpeedCameras(for: route")
    assert "self.dashNavSettings.speedCamerasEnabled ? self.speedCameraData.cameras : []" in covered
    # Cameras turned on with hazards shown: added, the hazards kept.
    assert "self.prefetchSpeedCameras(for: route, extending: !self.shownHazardKinds.isEmpty)" in covered
    # Cameras on: covered = inside the camera coverage; cameras off: a kind
    # shown is enough (the pieces track their own claims). Both layers off
    # takes the fetch path (it clears the coverage).
    assert nav.index("if self.dashNavSettings.speedCamerasEnabled") < nav.index("? self.speedCameraCoverage.contains(where: { $0.contains(box) })") < nav.index(": !self.shownHazardKinds.isEmpty {")
    # Free ride: a kind unticked is cleared even when the gate skips the fetch.
    assert ("if shownHazardKinds.isDisjoint(with: SpeedCameraService.aroundHazardKinds) { mapViewSource.setRoadHazards([]) }"
            in decl_body(app, "private func prefetchFreeRideCameras(around center: CLLocationCoordinate2D)"))
    obs = decl_body(app, "private func observeSpeedCameraToggle()")
    assert "_ = dashNavSettings.roadHazardsEnabled" in obs

    ms = _src("Map/MapViewSource.swift")
    assert "frameDirty = true" in decl_body(ms, "func setRoadHazards(")
    assert "f.roadHazards = roadHazards" in ms
    draw = decl_body(ms, "fileprivate func drawSpeedCameras(")
    assert "drawHazardMarker(into: ctx" in draw


def test_markers_are_drawn_without_map_tiles_too():
    """No tiles (a dead zone, a failed bake, a fresh route): the vector frame
    still shows the cameras and hazards, with or without a route line. The
    pixels are a Swift test (`DashPerspectiveTests`)."""
    ms = strip_comments(_src("Map/MapViewSource.swift"))
    vector = decl_body(ms, "private func drawVectorOnlyFrame(")
    # Only a missing fix ends the frame early: a free ride has no route.
    assert "guard let fix = lastFix else {" in vector
    assert vector.count("return\n") == 1
    assert "if !routeDrawCoords.isEmpty {" in vector
    # After the 3D warp (which would overwrite them), under the puck, at the
    # scale the route line is drawn in.
    draw = vector.index("drawSpeedCameras(into: ctx,")
    assert vector.rindex("compositePerspective(") < draw < vector.index("drawTrackMarks(into: ctx,")
    assert draw < vector.index("drawHeadingArrow(into: ctx)")
    call = vector[draw:vector.index("if !waypointDots.isEmpty")]
    assert "pxPerDegLon: mPerDegLon / metersPerPx, pxPerDegLat: mPerDegLat / metersPerPx" in call
    assert "zoom: currentZoom" in call


def test_every_language_has_hazard_phrases():
    v = _src("Navigation/VoicePhrase.swift")
    n_lang = len(re.findall(r'^\s+case \w+\s+= "[a-z]{2}-[A-Z]{2}"', v, re.M))
    assert n_lang == 12
    phrases = re.findall(r'speedBump: "([^"]+)", ford: "([^"]+)",\s*tollBooth: "([^"]+)", borderCrossing: "([^"]+)",'
                         r'\s*fallingRocks: "([^"]+)", slippery: "([^"]+)", animals: "([^"]+)", danger: "([^"]+)",', v)
    assert len(phrases) == n_lang
    assert all(len(set(p)) == 8 and all(x.strip() for x in p) for p in phrases)
