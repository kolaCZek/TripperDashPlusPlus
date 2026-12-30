"""Follow track: a saved route ridden as a free ride with the route drawn on
the dash as it is (every point, no routing), purple, a flag at its end, and a
dashed line back to its nearest point while the rider is off it.

Source pins for the wiring the Swift tests can't reach (UI, lifecycle)."""
from __future__ import annotations

import pathlib

from tests.swift_source import decl_body, strip_comments

APP = pathlib.Path(__file__).resolve().parents[3] / "TripperDashPP"


def _src(rel: str) -> str:
    return strip_comments((APP / rel).read_text(encoding="utf-8"))


def test_track_is_drawn_whole_without_simplification():
    app = _src("App/AppStatus.swift")
    install = decl_body(app, "private func installFreeRideContent()")
    # Every point of the saved route: no Douglas-Peucker, no navigableCap.
    assert "let track = followedTrackCoords" in install
    start = decl_body(app, "func startFreeRide(following")
    assert "followedTrackCoords = track?.points.map(\\.coordinate) ?? []" in start
    assert "mapViewSource.setFollowedTrack(track)" in install
    for banned in ("reduce(", "douglasPeucker", "navigableCap"):
        assert banned not in install, banned


def test_track_is_cleared_on_stop_and_arrival():
    app = _src("App/AppStatus.swift")
    assert "followedTrackName = nil" in decl_body(app, "func stopFreeRide()")
    assert "followedTrackCoords = []" in decl_body(app, "func stopFreeRide()")
    assert "mapViewSource.setFollowedTrack([])" in decl_body(app, "func stopFreeRide()")
    # Any route install (navigation, plain free ride) drops the track look.
    full = decl_body(_src("Map/MapViewSource.swift"), "func setFullRoute(")
    assert "followingTrack = false" in full and "trackBackLine = nil" in full


def test_pending_follow_track_lifecycle():
    app = _src("App/AppStatus.swift")
    obs = decl_body(app, "private func observeBikeLink")
    # Dropped with a failed or cancelled connect...
    failed = obs[obs.index("case .idle, .error:"):obs.index("case .connected:")]
    assert "self.pendingFollowTrack = nil" in failed
    # ...started once the dash is up, unless something else started meanwhile.
    up = obs[obs.index("case .connected:"):]
    assert "if let track = self.pendingFollowTrack {" in up
    assert "await self.startFreeRide(following: track)" in up
    # Held awake while connecting (a pocketed phone must not stall the start),
    # cancelled by the Stop ride shortcut, and the latest tap wins.
    assert "pendingFollowTrack != nil" in decl_body(app, "func applyKeepAwake")
    stop = decl_body(app, "func stopRideFromShortcut")
    assert "pendingFollowTrack = nil" in stop and "if hadFollow { applyKeepAwake() }" in stop
    follow = decl_body(app, "func followTrack(")
    assert "if pendingRideRequest == .freeRide { pendingRideRequest = nil }" in follow
    assert "await wakeSleepingReconnect()" in follow
    # A shortcut/widget free ride arriving meanwhile doesn't override it.
    assert "requestPending: pendingRideRequest != nil || pendingFollowTrack != nil," in app
    # A reconnect redraws the track (installFreeRideContent reads it).
    assert "installFreeRideContent()" in decl_body(app, "private func resumeFreeRideAfterReconnect")


def test_back_line_uses_the_nearest_point_with_hysteresis():
    app = _src("App/AppStatus.swift")
    upd = decl_body(app, "private func updateTrackBackLine(")
    assert "RouteProjection.backLineVisible(lateralMeters: p.lateralMeters, wasVisible: trackBackLineShown)" in upd
    assert "p.nearest.latitude" in upd
    proj = _src("RideAlerts/RouteProjection.swift")
    assert "static let backLineShowMeters = 100.0" in proj
    assert "static let backLineHideMeters = 50.0" in proj
    # The dashes start past the puck ring; the pill is placed by
    # trackBackPillCenter (its geometry: RouteProjectionTests).
    draw = decl_body(_src("Map/MapViewSource.swift"), "private func drawTrackBackLine(")
    assert "let r = 14 * puckScale + 2" in draw and "if len > r {" in draw
    assert "Self.trackBackPillCenter(from: a, to: b, size: size, ring: r, frame: frameSize," in draw
    # The line is capped at the same length in every direction (the pill
    # carries the distance), and a target past the horizon is found by
    # bisection, not by halving (which made the length jump with the angle).
    assert "let f = min(1, (Self.trackBackLineMaxPx + 2 * ext - size.height) / flen)" in draw
    marks = decl_body(_src("Map/MapViewSource.swift"), "private func drawTrackMarks(")
    assert "for _ in 0..<12 {" in marks and "fx /= 2" not in marks
    assert "trackBackLineMaxPx: CGFloat = 165" in _src("Map/MapViewSource.swift")
    # White icon and title on the tinted buttons (a Label drew the icon in the accent colour).
    dv = _src("UI/Navigation/SavedRouteDetailView.swift")
    assert 'buttonLabel("Start navigation", "play.fill")' in dv
    label = decl_body(dv, "private func buttonLabel(")
    # ... but a disabled button keeps a dimmed label (white on its light grey fill is unreadable).
    assert "enabled ? AnyShapeStyle(.white) : AnyShapeStyle(.secondary)" in label
    assert "enabled: status.canFollowTrack(route)" in dv


def test_track_is_purple_and_flagged_on_both_render_paths():
    ms = _src("Map/MapViewSource.swift")
    assert ms.count("ctx.setStrokeColor(routeFillColor)") == 2
    assert "followingTrack ? currentStyle.trackLineColor : currentStyle.routeLineColor" in ms
    assert ms.count("drawTrackMarks(into: ctx,") == 2


def test_follow_track_is_offered_in_the_detail_and_on_the_plan():
    detail = _src("UI/Navigation/SavedRouteDetailView.swift")
    assert "Label(\"Start navigation\"" in detail and "Label(\"Follow track\"" in detail
    assert "await status.followTrack(renamed)" in detail
    assert "let renamed = store.route(id: routeId) ?? route" in detail
    picker = _src("UI/MapPickerView.swift")
    # The HUD reads the coordinates converted once, not per body evaluation.
    assert "track: status.followedTrackCoords" in picker
    assert "status.plannedRoute?.libraryRouteId" in picker
    # Same offer rule everywhere: one bike, demo or connected (several bikes
    # connect first, picking the bike), no ride running.
    assert "status.canFollowTrack(route)" in picker and "status.canFollowTrack(route)" in detail
    rule = decl_body(_src("App/AppStatus.swift"), "func canFollowTrack(")
    assert "savedBikes.bikes.count == 1" in rule and "!rideActive" in rule
    assert picker.count("followPlanTrackButton") == 3   # declared + two plan arms
    app = _src("App/AppStatus.swift")
    assert "plan.libraryRouteId = route.id" in decl_body(app, "func savedRoutePlan(")


def test_followed_track_bakes_its_corridor_ahead_of_the_rider_like_navigation():
    """The corridor along the saved track is baked as the rider rides it (the
    same rolling `extend` as navigation: a few km ahead, nothing downloaded
    in advance), and not at all while the rider is not near it."""
    cache = _src("Map/RouteTileCache.swift")
    init = decl_body(cache, "init(\n        style: MapStyle,")
    # The track's anchors, nothing baked up front: only `extend` bakes.
    assert "self.followedTrack = track" in init
    assert "computeAllAnchors(for: MKPolyline(coordinates: track, count: track.count))" in init
    assert "bakeAnchors" not in init and "prerender" not in init
    # A miss bakes nothing (the mirror below models the snap itself).
    assert "guard let snappedOffset = riderOffset(near: coord) else { return }" in decl_body(cache, "func extend(")
    # The anchor list takes a polyline: navigation passes its route's.
    assert cache.count("computeAllAnchors(for: route)") == 2
    app = _src("App/AppStatus.swift")
    install = decl_body(app, "private func installFreeRideContent()")
    assert "following: track.count > 1 ? track : nil" in install
    assert install.index("following: track") < install.index("mapViewSource.setTileCache(emptyCache)")
    # Free ride has no navigator ingest: the fix subscription tops the window up.
    assert "mapViewSource.extendTileCache(near: fix.coordinate)" in install
    # The dash draws z=16 up to ~65 km/h: the cache brings its fine corridor
    # when installed, like navigation's route brings its fine layer.
    ms = _src("Map/MapViewSource.swift")
    st = decl_body(ms, "func setTileCache(")
    assert st.index("if let route = currentRoute { buildFineLayer(") \
        < st.index("else if let track = cache.followedTrack { startFollowedTrackFineLayer(track, style: cache.style) }")
    fine = decl_body(ms, "private func startFollowedTrackFineLayer(")
    assert "Self.fineLayerZoom" in fine and "following: track" in fine
    assert "bakeAnchors" not in fine and "prerender" not in fine


def test_followed_track_corridor_survives_a_palette_switch():
    src = _src("Map/MapViewSource.swift")
    body = decl_body(src, "private func restyleCurrentRoute(")
    # The trigger: an empty free-ride cache, or a followed track's.
    assert "old.tiles.isEmpty || old.followsTrack, old.style != style" in body
    # Re-created along the same track, baked round the rider, then installed
    # (which brings the z=16 corridor in the new palette).
    assert body.index("RouteTileCache(style: style, following: old.followedTrack)") \
        < body.index("await fresh.extend(near: rider)") < body.index("setTileCache(fresh)")


# --- Rolling corridor along a followed track: a mirror of
# `RouteTileCache.extend` / `snapToMainAnchor` / `bakeAnchors` eviction ------

import math
import random

_STRIDE, _TRAIL, _AHEAD, _EVICT, _CAP = 700.0, 500.0, 5000.0, 7000.0, 12
_SNAP_MAX, _TRACK_SNAP = 3000.0, 1000.0  # snapToMainAnchor default / trackSnapMeters
_BACK_WIN, _FWD_WIN = 1500.0, 5000.0   # snapBackwardWindow / snapForwardWindow


def _xy(p):
    return p if isinstance(p, tuple) else (p, 0.0)


def _ride(length, pos, rider_offsets, gated_first=True, evict_ahead=True, gate_max=_TRACK_SNAP,
          jump_max=_TRACK_SNAP, hold_on_miss=False):
    """`pos(offset)` = where that point of the track lies (m, a number on a
    line or an (x, y) point), so a track can fold back onto itself. The rider
    is at `pos(o)` for each `o` in `rider_offsets`; the cache starts fresh
    (offset 0). Returns composites baked, peak tiles held, offset jumps, the
    offsets ever baked and the farthest the nearest baked main tile was from
    the rider once anything was baked. A tuple in `rider_offsets` is a
    rider position off the track."""
    offsets = [i * _STRIDE for i in range(int(length // _STRIDE) + 1)]
    anchors = [(o, row) for row in (0, -1, 1) for o in offsets]
    baked, composites, peak, jumps, last = set(), 0, 0, 0, 0.0
    ever, worst = set(), 0.0

    def snap(x, allow_jump, limit):
        best, best_d = None, float("inf")
        for o in offsets:
            if not allow_jump and not (last - _BACK_WIN <= o <= last + _FWD_WIN):
                continue
            d = math.dist(_xy(pos(o)), x)
            if d < best_d:
                best, best_d = o, d
        return best if best_d < limit else None

    for ro in rider_offsets:
        x = ro if isinstance(ro, tuple) else _xy(pos(ro))
        s = snap(x, False, gate_max) if gated_first else None
        if s is None:
            s = snap(x, True, jump_max)
        if s is None:
            if not hold_on_miss:
                continue
            s = last          # navigation's miss: hold the last offset
        if abs(s - last) > 2 * _STRIDE:
            jumps += 1
        last = s
        missing = [i for i, (o, _) in enumerate(anchors)
                   if max(0.0, s - _TRAIL) <= o <= s + _AHEAD and i not in baked]
        missing = sorted(missing, key=lambda i: abs(anchors[i][0] - s))[:_CAP]
        if missing:
            baked.update(missing)
            ever.update(anchors[i][0] for i in missing)
            composites += len(missing)
            after = last + _AHEAD + _EVICT if evict_ahead else float("inf")
            baked = {i for i in baked if last - _EVICT <= anchors[i][0] <= after}
            peak = max(peak, len(baked))
        mains = [anchors[i][0] for i in baked if anchors[i][1] == 0]
        if mains:
            worst = max(worst, min(math.dist(_xy(pos(o)), x) for o in mains))
    return dict(composites=composites, peak=peak, jumps=jumps, ever=ever, worst=worst)


def _steps(a, b, step=40.0):
    n = int(abs(b - a) // step)
    return [a + (step if b > a else -step) * k for k in range(n + 1)]


def test_followed_track_corridor_stays_bounded_in_every_direction():
    straight = lambda o: o
    fwd = _ride(100_000, straight, _steps(0, 100_000))
    back = _ride(100_000, straight, _steps(100_000, 0))
    assert fwd["peak"] <= 60 and back["peak"] <= 60, (fwd, back)
    # Before the fix nothing ahead of the window was ever evicted: riding
    # the track backwards kept every tile it baked (~0.7 MB each).
    assert _ride(100_000, straight, _steps(100_000, 0), evict_ahead=False)["peak"] > 300


def test_out_and_back_track_does_not_flip_between_its_two_passes():
    out_back = lambda o: o if o <= 15_000 else 30_000 - o
    anchors = 3 * (int(30_000 // _STRIDE) + 1)
    r = _ride(30_000, out_back, _steps(0, 30_000))
    assert r["composites"] <= anchors * 1.1 and r["jumps"] <= 2, (r, anchors)
    # An ungated nearest anchor flips between the passes and re-bakes.
    assert _ride(30_000, out_back, _steps(0, 30_000), gated_first=False)["composites"] > anchors * 2


def test_track_joined_mid_way_bakes_from_where_the_rider_is():
    r = _ride(100_000, lambda o: o, _steps(40_000, 60_000))
    assert r["composites"] > 0 and r["peak"] <= 60
    assert min(r["ever"]) >= 40_000 - _TRAIL, min(r["ever"])   # nothing of the start
    # Far from the track (the way there) nothing is baked; holding the last
    # offset like navigation would bake the track's first 5 km meanwhile.
    far = (100_000, lambda o: o + 10_000, _steps(-20_000, -9_000))
    assert _ride(*far)["composites"] == 0
    assert _ride(*far, hold_on_miss=True)["composites"] > 0


def test_fresh_cache_on_a_loop_end_follows_the_rider_not_the_start():
    """A 30 km circular loop, the cache re-created (reconnect, palette
    switch) with 3 km to go: it starts at offset 0, right next to the
    loop's end. The tile under the rider must stay within
    `maxTileCentreDistance` (1.8 km); a 3 km gate held the start."""
    r_loop = 30_000 / (2 * math.pi)
    loop = lambda o: (r_loop * math.cos(o / r_loop), r_loop * math.sin(o / r_loop))
    r = _ride(30_000, loop, _steps(27_000, 29_960))
    assert r["worst"] < 1_800, r["worst"]
    assert _ride(30_000, loop, _steps(27_000, 29_960), gate_max=_SNAP_MAX)["worst"] > 1_800


def test_rider_parked_between_two_stretches_does_not_flip_the_window():
    """A valley loop whose legs run 4 km apart, the rider stopped between
    them, 2 km from each, GPS jittering: both stretches are out of the
    rider's reach, so nothing flips and nothing is re-baked. A 3 km jump
    took whichever leg was nearer on each fix and baked both, over and over."""
    legs = lambda o: (o, 0.0) if o <= 20_000 else (40_000 - o, 4_000.0)
    rnd = random.Random(7)
    parked = [(10_000 + rnd.uniform(-30, 30), 2_000 + rnd.uniform(-30, 30)) for _ in range(300)]
    ride = _steps(0, 10_000) + parked   # ride the first leg, then stop off it
    assert _ride(40_000, legs, ride)["jumps"] == 0
    assert _ride(40_000, legs, ride, jump_max=_SNAP_MAX)["jumps"] > 20


def test_corridor_model_matches_the_swift_code():
    cache = _src("Map/RouteTileCache.swift")
    rider = decl_body(cache, "private func riderOffset(")
    # Navigation (inside the guard) has its own model: test_tile_gap_resume.
    track = rider[rider.index("snapToMainAnchor(coord: coord, maxDistance: Self.trackSnapMeters)"):]
    assert rider.index("guard followsTrack else {") \
        < rider.index("return snapToMainAnchor(coord: coord) ?? lastRiderRouteOffset") \
        < rider.index("return snapToMainAnchor(coord: coord, maxDistance: Self.trackSnapMeters)")
    assert "static let trackSnapMeters: CLLocationDistance = 1_000" in cache
    assert track.index("snapToMainAnchor(coord: coord, maxDistance: Self.trackSnapMeters)") \
        < track.index("?? snapToMainAnchor(coord: coord, allowJump: true, maxDistance: Self.trackSnapMeters)")
    assert "lastRiderRouteOffset" not in track                             # a track miss bakes nothing
    snap = decl_body(cache, "private func snapToMainAnchor(")
    assert "maxDistance: CLLocationDistance = 3000" in snap
    assert "return bestDist < maxDistance ? bestOffset : nil" in snap
    bake = decl_body(cache, "private func bakeAnchors(")
    # Beyond the window too, for a track and for navigation alike.
    assert "let evictAfter = lastRiderRouteOffset + Self.rollingLookaheadMeters + Self.evictBehindMeters" in bake
    assert "return o < evictBefore || o > evictAfter" in bake
    for line in ("static let rollingLookaheadMeters: CLLocationDistance = 5000",
                 "static let rollingTrailMeters: CLLocationDistance = 500",
                 "static let evictBehindMeters: CLLocationDistance = 7_000",
                 "static let maxAnchorsPerExtend = 12",
                 "static let snapForwardWindow: CLLocationDistance = 5_000",
                 "static let snapBackwardWindow: CLLocationDistance = 1_500",
                 "nonisolated static let stride: CLLocationDistance = 700"):
        assert line in cache, line
    # The palette re-bake stops once the cache it would replace is gone.
    restyle = decl_body(_src("Map/MapViewSource.swift"), "private func restyleCurrentRoute(")
    a = restyle.index("await fresh.ensurePositionFallback(near: rider)")
    assert restyle.index("routeTileCache === old else { return }", a) < restyle.index("await fresh.extend(near: rider)")
