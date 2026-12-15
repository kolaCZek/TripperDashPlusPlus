"""Route marks on the dash: the chequered flag ends every route (navigation
and a followed track), and via-stop pins are red and carry the plan's stop
number, kept when passed stops drop off the dash."""
from __future__ import annotations

import pathlib

from tests.swift_source import decl_body, strip_comments

APP = pathlib.Path(__file__).resolve().parents[3] / "TripperDashPP"


def _src(rel: str) -> str:
    return strip_comments((APP / rel).read_text(encoding="utf-8"))


def test_flag_ends_every_route_and_the_back_line_stays_follow_track_only():
    marks = decl_body(_src("Map/MapViewSource.swift"), "private func drawTrackMarks(")
    assert "guard followingTrack else { return }" not in marks
    assert "if let last = routeDrawCoords.last {" in marks
    assert "if followingTrack, let back = trackBackLine," in marks


def test_stop_pins_are_numbered_with_the_plan_numbers_on_both_render_paths():
    ms = _src("Map/MapViewSource.swift")
    assert ms.count("for (i, wp) in waypointDots.enumerated() {") == 2
    assert ms.count("number: waypointFirstNumber + i)") == 2
    assert "f.waypointFirstNumber = waypointFirstNumber" in ms
    assert "waypointFirstNumber = firstNumber" in decl_body(ms, "func setFullRoute(")
    install = decl_body(_src("UI/MapPickerView.swift"), "private func installFullRouteContext(")
    # dots start at waypoint firstAhead; waypoint 0 is the origin, so it's stop no. firstAhead
    assert "waypoints: dots, firstNumber: firstAhead)" in install
    assert "wps[firstAhead..<(wps.count - 1)]" in install


def test_stop_pin_is_not_route_blue():
    style = _src("Map/MapStyle.swift")
    assert "var waypointDotColor: CGColor { routeLineColor }" not in style
    assert "var waypointRingColor: CGColor {" in style
    pin = decl_body(_src("Map/MapViewSource.swift"), "private func drawWaypointPin(")
    assert "ctx.setStrokeColor(currentStyle.waypointRingColor)" in pin
    assert "ctx.setFillColor(currentStyle.waypointDotColor)" in pin
