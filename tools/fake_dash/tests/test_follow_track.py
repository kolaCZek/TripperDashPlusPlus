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
    assert "followedTrack?.points.map(\\.coordinate) ?? []" in install
    assert "mapViewSource.setFollowedTrack(track)" in install
    for banned in ("reduce(", "douglasPeucker", "navigableCap"):
        assert banned not in install, banned


def test_track_is_cleared_on_stop_and_arrival():
    app = _src("App/AppStatus.swift")
    assert "followedTrack = nil" in decl_body(app, "func stopFreeRide()")
    assert "mapViewSource.setFollowedTrack([])" in decl_body(app, "func stopFreeRide()")
    assert "followedTrack = nil" in decl_body(app, "func transitionToFreeRideInPlace()")
    # Any route install (navigation, plain free ride) drops the track look.
    full = decl_body(_src("Map/MapViewSource.swift"), "func setFullRoute(")
    assert "followingTrack = false" in full and "trackBackLine = nil" in full


def test_back_line_uses_the_nearest_point_with_hysteresis():
    app = _src("App/AppStatus.swift")
    upd = decl_body(app, "private func updateTrackBackLine(")
    assert "RouteProjection.backLineVisible(lateralMeters: p.lateralMeters, wasVisible: trackBackLineShown)" in upd
    assert "p.nearest.latitude" in upd
    proj = _src("RideAlerts/RouteProjection.swift")
    assert "static let backLineShowMeters = 100.0" in proj
    assert "static let backLineHideMeters = 50.0" in proj


def test_track_is_purple_and_flagged_on_both_render_paths():
    ms = _src("Map/MapViewSource.swift")
    assert ms.count("ctx.setStrokeColor(routeFillColor)") == 2
    assert "followingTrack ? currentStyle.trackLineColor : currentStyle.routeLineColor" in ms
    assert ms.count("drawTrackMarks(into: ctx,") == 2


def test_follow_track_is_offered_in_the_detail_and_on_the_plan():
    detail = _src("UI/Navigation/SavedRouteDetailView.swift")
    assert "Label(\"Start navigation\"" in detail and "Label(\"Follow track\"" in detail
    assert "await status.followTrack(route)" in detail
    picker = _src("UI/MapPickerView.swift")
    assert "status.plannedRoute?.libraryRouteId" in picker
    assert picker.count("followPlanTrackButton") == 3   # declared + two plan arms
    app = _src("App/AppStatus.swift")
    assert "plan.libraryRouteId = route.id" in decl_body(app, "func savedRoutePlan(")
