"""The Lock Screen / Dynamic Island card of a ride.

iOS starts a Live Activity only for an app in the foreground. The card was ended
with every link drop and started again with the next stream, so with the phone
locked it was gone for the rest of the ride. It now stays ("Reconnecting") while
the ride may come back on the dash, and ends on every real end. In a free ride
and after arrival it says so, instead of a dash or the last navigation's turn.

The model below mirrors `AppStatus` + `LiveActivityController`; the guards pin
the call sites it relies on.
"""
from pathlib import Path

import pytest

from tests.swift_source import decl_body, strip_comments

APP = Path(__file__).resolve().parents[3] / "TripperDashPP"

FREE, DOWN = "Free ride", "Reconnecting"


def _src(*p: str) -> str:
    return strip_comments(APP.joinpath(*p).read_text("utf-8"))


class Ride:
    """One ride. `card` is what the Lock Screen shows (None: no card)."""

    def __init__(self, destination=None, keeps_card=True):
        self.keeps_card = keeps_card      # False: the old code
        self.intent, self.streaming, self.link = True, False, "connected"
        self.destination, self.locked = destination, False
        self.card, self.pushes = None, 0
        self.stream_starts()

    # LiveActivityController
    def _show(self, text):
        if self.card is not None and self.card != text:
            self.card, self.pushes = text, self.pushes + 1

    def _settle(self):
        if self.keeps_card and self.intent and self.link not in ("idle", "error"):
            self._show(DOWN)
        else:
            self.card = None

    # AppStatus
    def stream_starts(self):
        self.streaming = True
        if self.card is None and not self.locked:   # a locked phone is refused
            self.card = self.destination or FREE
        self.tick()

    def tick(self):
        if self.streaming:
            self._show(self.destination or FREE)

    def link_becomes(self, state):
        self.link = state
        if state in ("idle", "error"):
            self._settle()
        if state != "connected" and self.streaming:
            self.streaming = False
            self._settle()
        if state == "connected" and self.intent and not self.streaming:
            self.stream_starts()

    def rider_stops(self):
        self.intent = self.streaming = False
        self._settle()

    def arrives(self):      # the stream goes on as a free ride
        self.destination = None
        self.tick()


def test_the_card_survives_a_drop_with_the_phone_locked():
    for keeps, after in ((True, "Doksy"), (False, None)):     # None: the bug
        r = Ride("Doksy", keeps_card=keeps)
        r.locked = True
        r.link_becomes("reconnecting")
        assert r.card == (DOWN if keeps else None)
        r.link_becomes("handshaking")
        r.link_becomes("connected")
        assert r.card == after


def test_a_drop_costs_one_update_each_way():
    r = Ride("Doksy")
    before = r.pushes
    r.link_becomes("reconnecting")
    r.link_becomes("handshaking")
    r.link_becomes("reconnecting")
    assert r.pushes == before + 1
    r.link_becomes("connected")
    assert r.pushes == before + 2


@pytest.mark.parametrize("down_first", [False, True])
@pytest.mark.parametrize("end", ["stop", "error", "idle"])     # rider, give-up, cancel
def test_every_real_end_removes_the_card(end, down_first):
    r = Ride("Doksy")
    if down_first:
        r.link_becomes("reconnecting")
        assert r.card == DOWN
    if end == "stop":
        r.rider_stops()
    else:
        r.link_becomes(end)
    assert r.card is None


def test_a_free_ride_and_an_arrival_show_one_free_ride_card():
    r = Ride()
    assert r.card == FREE
    for _ in range(60):
        r.tick()
    assert r.pushes == 0
    r = Ride("Doksy")
    r.arrives()
    for _ in range(60):
        r.tick()
    assert r.card == FREE and r.pushes == 1


# ── the Swift side ──────────────────────────────────────────────────────

def test_only_settle_ends_the_card():
    app = _src("App", "AppStatus.swift")
    settle = decl_body(app, "private func settleLiveActivity(")
    assert "LiveActivityController.survives(rideOn: hasStreamingIntent, link: bikeLink.state)" in settle
    assert settle.index("showReconnecting()") < settle.index("liveActivity?.end()") < settle.index("liveActivity = nil")
    assert app.count("liveActivity?.end()") == 1
    survives = decl_body(_src("LiveActivity", "LiveActivityController.swift"), "static func survives(")
    assert "guard rideOn else { return false }" in survives
    assert "case .idle, .error: return false" in survives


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
