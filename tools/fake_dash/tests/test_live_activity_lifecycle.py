"""The Lock Screen / Dynamic Island card of a ride.

iOS starts a Live Activity only for an app in the foreground. The card was ended
with every link drop and started again with the next stream, so with the phone
locked it was gone for the rest of the ride. It now stays ("Reconnecting") while
the ride may come back on the dash, and ends on every real end. In a free ride
and after arrival it says so, instead of a dash or the last navigation's turn.

Wiring only; when it survives and what it shows run in
`SavedRouteFromPlanTests.swift` (`liveActivity…`).
"""
from pathlib import Path

from tests.swift_source import decl_body, strip_comments

APP = Path(__file__).resolve().parents[3] / "TripperDashPP"


def _src(*p: str) -> str:
    return strip_comments(APP.joinpath(*p).read_text("utf-8"))


def test_only_settle_ends_the_card():
    app = _src("App", "AppStatus.swift")
    settle = decl_body(app, "private func settleLiveActivity(")
    assert "LiveActivityController.survives(rideOn: hasStreamingIntent, link: bikeLink.state)" in settle
    assert settle.index("showReconnecting()") < settle.index("liveActivity?.end()") < settle.index("liveActivity = nil")
    assert app.count("liveActivity?.end()") == 1


def test_settle_runs_wherever_a_stream_or_a_ride_ends():
    app = _src("App", "AppStatus.swift")
    assert decl_body(app, "func stopStreaming(").count("settleLiveActivity()") == 2      # demo and real
    assert "if sessionEnded { self.settleLiveActivity() }" in decl_body(app, "private func observeBikeLink(")
    assert "if !self.hasStreamingIntent, !self.isStreaming { self.settleLiveActivity() }" \
        in decl_body(app, "private func observeStreamingIntent(")


def test_the_next_stream_takes_the_same_card():
    app = _src("App", "AppStatus.swift")
    assert decl_body(app, "func startStreaming(").count("let liveAct = liveActivity ?? LiveActivityController()") == 2
    assert app.count("LiveActivityController()") == 2
    start = decl_body(_src("LiveActivity", "LiveActivityController.swift"), "func start(destinationName")
    assert start.index("activityState == .ended { end() }") < start.index("guard activity == nil else { return }")
    assert "restoreLiveActivity()" in decl_body(app, "private func observeAppInBackground(")


def test_reconnecting_and_free_ride_count_as_pushed():
    # Else the first turn after a reconnect is compared with the one before the
    # drop, and the card can stay on "Reconnecting".
    ctl = _src("LiveActivity", "LiveActivityController.swift")
    assert "lastPushed = state" in decl_body(ctl, "private func push(")
    assert ctl.count("activity.update(") == 1
    assert "state != lastPushed" in decl_body(ctl, "private func show(")


def test_no_navigation_shows_the_free_ride_card():
    tick = decl_body(_src("Navigation", "ActiveNavLoop.swift"), "func tick(")
    assert "liveActivity?.showFreeRide()" in decl_body(tick, "guard nav.isNavigating else")
    widget = _src("TripperDashWidgets", "RideLiveActivity.swift")
    assert widget.count("ProgressView(") == widget.count("remainingText != nil") == 2   # no empty bar
