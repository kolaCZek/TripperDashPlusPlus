"""
Speed cameras respect the rider's progress along the route. The logic is a
Swift test (`AlertsAlongRouteTests`); this is only what it can't see.
"""

from __future__ import annotations

import pathlib

from tests.swift_source import decl_body, strip_comments

ROOT = pathlib.Path(__file__).resolve().parents[3] / "TripperDashPP"


def test_a_new_camera_set_forgets_nothing_and_far_cameras_cost_nothing():
    # A reroute hands the same cameras again: the warning just spoken stands.
    loop = strip_comments((ROOT / "Navigation/ActiveNavLoop.swift").read_text(encoding="utf-8"))
    assert "cameraAnnouncer.reset()" not in decl_body(loop, "func setSpeedCameras(")
    # The route (thousands of vertices) is touched only with a camera near.
    ann = strip_comments((ROOT / "RideAlerts/SpeedCameraAnnouncer.swift").read_text(encoding="utf-8"))
    tick = decl_body(ann, "mutating func onTickAlongRoute(")
    assert tick.index("guard !near.isEmpty") < tick.index("RouteProjection.RiderAhead(")
