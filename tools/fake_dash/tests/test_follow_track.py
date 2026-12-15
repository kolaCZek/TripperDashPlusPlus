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
    follow = decl_body(cache, "func followTrack(")
    assert "followsTrack = true" in follow
    assert "computeAllAnchors(for: MKPolyline(coordinates: coords, count: coords.count))" in follow
    # No prerender of a window up front for a track: only `extend` bakes.
    assert "bakeAnchors" not in follow
    ext = decl_body(cache, "func extend(")
    assert "snapToMainAnchor(coord: coord, allowJump: followsTrack)" in ext
    assert "if followsTrack && snapResult == nil { return }" in ext
    # The anchor list takes a polyline: navigation passes its route's.
    assert cache.count("computeAllAnchors(for: route.polyline)") == 2
    app = _src("App/AppStatus.swift")
    install = decl_body(app, "private func installFreeRideContent()")
    assert "if track.count > 1 { emptyCache.followTrack(track) }" in install
    assert install.index("emptyCache.followTrack(track)") < install.index("mapViewSource.setTileCache(emptyCache)")
    # Free ride has no navigator ingest: the fix subscription tops the window up.
    assert "if self?.trackProjection != nil { self?.mapViewSource.extendTileCache(near: fix.coordinate) }" in install
    # The dash draws z=16 up to ~65 km/h: the fine corridor is a followed track too.
    assert "if track.count > 1 { mapViewSource.startFollowedTrackFineLayer(track) }" in install
    assert install.index("mapViewSource.setTileCache(emptyCache)") < install.index("startFollowedTrackFineLayer(track)")
    fine = decl_body(_src("Map/MapViewSource.swift"), "func startFollowedTrackFineLayer(")
    assert "zoom: Self.fineLayerZoom, gridSide: 7" in fine and "fine.followTrack(coords)" in fine
    assert "bakeAnchors" not in fine and "prerender" not in fine


def test_followed_track_corridor_survives_a_palette_switch():
    src = _src("Map/MapViewSource.swift")
    body = decl_body(src, "private func restyleCurrentRoute(")
    assert "old.tiles.isEmpty || old.followsTrack" in body
    assert "if old.followsTrack { fresh.followTrack(fullRouteCoords) }" in body
    assert "await fresh.extend(near: c)" in body
    assert "if !followed.isEmpty { startFollowedTrackFineLayer(followed) }" in body
