"""Google's SDK guides with background GPS of its own, which kept a parked phone
awake for hours after the reconnect had given up on the dash.

It is paused then, and ONLY then: background location is the app's only
wakelock, so a pause in any other state gets a ride suspended. The condition
is read out of the Swift source and EVALUATED for every state; `Guidance`
mirrors `GoogleGuidance.pause` / `resume`, and the guards pin the wiring.
The Swift half is in `GoogleMapsTests.swift`.
"""

from __future__ import annotations

import itertools
import re
from pathlib import Path

import pytest

from tests.swift_source import decl_body, strip_comments
from tests.test_location_tokens import to_python

APP = Path(__file__).resolve().parents[3] / "TripperDashPP"
STATUS = strip_comments((APP / "App/AppStatus.swift").read_text("utf-8"))
GUIDANCE = strip_comments((APP / "Navigation/GoogleGuidance.swift").read_text("utf-8"))
LINK = strip_comments((APP / "Tripper/BikeLink.swift").read_text("utf-8"))

# ───────────────────────── when it may rest ─────────────────────────

RULE = decl_body(STATUS, "static func googleGpsMayRest(")
FLAGS = ["gaveUp", "inBackground", "navigating", "freeRiding", "demo", "startWanted"]
STATES = ["idle", "connecting", "handshaking", "reconnecting", "connected", "error"]


def may_rest(link: str, **flags) -> bool:
    only = re.search(r"guard case \.(\w+) = link else \{ return false \}\s+return (.+)", RULE)
    assert only, "the rule no longer has the shape this test evaluates"
    return link == only[1] and bool(eval(to_python(only[2]), {}, flags))   # noqa: S307 - our own source


def test_it_rests_in_exactly_one_state():
    rests = [(link, on) for link in STATES
             for on in itertools.product([False, True], repeat=len(FLAGS))
             if may_rest(link, **dict(zip(FLAGS, on)))]
    assert rests == [("error", (True, True, True, False, False, False))]


def test_the_rule_is_fed_from_the_live_state():
    call = " ".join(decl_body(STATUS, "func applyGooglePause(").split())
    for fed in ["link: bikeLink.state", "gaveUp: bikeLink.reconnectGaveUp",
                "navigating: activeNavigator.isNavigating && !activeNavigator.hasArrived",
                "freeRiding: isFreeRiding", "demo: bikeLink.demoMode",
                "UIApplication.shared.applicationState == .background"]:
        assert fed in call
    wanted = call[call.index("startWanted:"):]
    for request in ["pendingRideRequest", "pendingFollowTrack", "shortcutConnect", "handConnect"]:
        assert request in wanted


def test_gave_up_is_only_the_reconnect_budget_running_out():
    assert LINK.count("reconnectGaveUp = true") == 1
    loop = decl_body(LINK, "private func startReconnectLoop(")
    expired = loop[loop.index("Date() >= deadline"):]
    assert expired.index("reconnectGaveUp = true") < expired.index("self.state = .error(")
    assert "reconnectGaveUp = false" in decl_body(LINK, "func disconnect(")
    # The Connect button goes through here, never through `connect()`'s `.error`.
    assert "reconnectGaveUp = false" in decl_body(LINK, "func beginWifiJoin(")
    dropped = decl_body(LINK, "func handleLinkDropped(")
    assert dropped.index("reconnectGaveUp = false") < dropped.index("state = .reconnecting")


def test_it_is_asked_again_on_every_change_that_matters():
    link = decl_body(STATUS, "private func observeBikeLink(")
    # At once: a dash coming back must not wait for the stream to start...
    assert link.index("self.applyGooglePause()") < link.index("await ")
    # ...and after a dead connect's requests are dropped, or they would block it for good.
    assert link.rindex("self.applyGooglePause()") > link.rindex("self.handConnect = false")
    assert "self.applyGooglePause()" in decl_body(STATUS, "private func observeStreamingIntent(")
    app = decl_body(STATUS, "private func observeAppInBackground(")
    assert "(UIApplication.didEnterBackgroundNotification, true)" in app
    assert "(UIApplication.willEnterForegroundNotification, false)" in app
    assert "(UIApplication.didBecomeActiveNotification, false)" in app
    assert "observeAppInBackground()" in STATUS.replace("func observeAppInBackground()", "")


def test_our_own_location_slot_does_not_know_about_it():
    for own in ["private func applyKeepAwake("]:
        body = decl_body(STATUS, own)
        assert "Google" not in body and "reconnectGaveUp" not in body


# ───────────────────────── what a pause does ─────────────────────────


class Guidance:
    """The SDK's session (`started`, its route) and what the ride hears of it."""

    def __init__(self):
        self.guiding = self.answered = self.paused = self.resumed = False
        self.started, self.requests, self.engine = False, 0, "google"
        self.sdk_route, self.known, self.check = None, None, False
        self.heard = []

    def request(self):
        self.check = self.answered = self.resumed = False
        self.started, self.paused = True, False      # startSession
        self.requests += 1

    def answer(self, route):
        self.guiding = self.answered = True
        self.sdk_route = route
        self.route_changed(route)

    def pause(self):
        if self.paused or not (self.guiding and self.answered):
            return
        self.check, self.paused, self.started = False, True, False

    def resume(self):
        if not self.paused:
            return
        self.paused, self.started, self.resumed, self.check = False, True, True, True

    def fifteen_seconds(self):
        if self.check and self.sdk_route is None:
            self.engine = "apple"
        self.check = False

    def route_changed(self, route):
        if self.paused or route is None:
            return
        same = self.resumed and route == self.known[-len(route):]
        self.resumed = False
        if not same:
            self.known = route
            self.heard.append("route")

    def arrived(self):
        if not self.paused:
            self.heard.append("arrived")


def riding() -> Guidance:
    g = Guidance()
    g.request()
    g.answer("abcdef")
    g.heard.clear()
    return g


def test_a_pause_and_resume_is_no_arrival_no_reroute_and_no_request():
    g = riding()
    g.pause()
    assert not g.started
    g.route_changed("xyz")
    g.arrived()
    g.resume()
    g.route_changed("cdef")          # what is left of the same road
    g.fifteen_seconds()
    assert g.started and g.heard == [] and g.requests == 1 and g.engine == "google"


def test_a_real_reroute_after_a_resume_is_heard():
    g = riding()
    g.pause()
    g.resume()
    g.route_changed("cxyf")
    g.route_changed("yf")
    assert g.heard == ["route", "route"]


def test_a_route_the_sdk_lost_goes_on_with_apple_not_with_a_new_request():
    g = riding()
    g.pause()
    g.sdk_route = None
    g.resume()
    g.fifteen_seconds()
    assert g.engine == "apple" and g.requests == 1


def test_a_dead_zone_retry_is_never_paused():
    g = Guidance()
    g.request()                      # nobody has answered
    g.pause()
    assert g.started
    g = riding()
    g.request()                      # the next leg, still without an answer
    g.pause()
    assert g.started and not g.paused


@pytest.mark.parametrize("times", [2, 5])
def test_it_can_happen_again_and_again(times):
    g = riding()
    for _ in range(times):
        g.pause()
        g.pause()
        g.resume()
        g.resume()
    assert g.started and g.requests == 1


def test_a_new_leg_ends_a_pause():
    g = riding()
    g.pause()
    g.request()
    assert g.started and not g.paused


# ───────────────────────── the source does it ─────────────────────────


def test_pause_stops_the_location_and_keeps_the_route():
    pause = decl_body(GUIDANCE, "func pause()")
    assert "guard !isPaused, isGuiding, isAnswered, let session else { return }" in pause
    assert "roadSnappedLocationProvider?.stopUpdatingLocation()" in pause
    assert "session.isStarted = false" in pause
    for ends_the_route in ["clearDestinations", "isGuidanceActive", "pending", "requestID", "session = nil"]:
        assert ends_the_route not in pause


def test_resume_asks_google_for_nothing():
    resume = decl_body(GUIDANCE, "func resume()")
    assert "guard isPaused, let session else { return }" in resume
    assert resume.index("restart(session)") < resume.index("isGuidanceActive = true")
    assert "nav.currentRouteLeg == nil" in resume and "goOnWithApple(" in resume
    restart = decl_body(GUIDANCE, "private func restart(")
    assert "isPaused = false" in restart and "session.isStarted = true" in restart
    assert "startUpdatingLocation()" in restart
    for body in [resume, restart]:
        for asks in ["setDestinations", "request()", "charge("]:
            assert asks not in body
    assert "if isPaused { restart(session) }" in decl_body(GUIDANCE, "private func startSession(")


def test_the_flags_follow_the_request():
    assert "isAnswered = false" in decl_body(GUIDANCE, "private func request()")
    stop = decl_body(GUIDANCE, "func stop()")
    assert "isAnswered = false" in stop and "isPaused = false" in stop
    answered = decl_body(GUIDANCE, "private func routeSet(")
    assert answered.index("goOnWithApple(") < answered.index("isAnswered = true") \
        < answered.index("applyGooglePause()")      # given up while it was still asking


def test_a_paused_session_is_not_listened_to():
    for callback, acts in [("func navigator(_ navigator: GMSNavigator, didUpdate", "googleUpdate("),
                           ("func navigatorDidChangeRoute(", "googleRouteChanged("),
                           ("func navigator(_ navigator: GMSNavigator, didArriveAt", "googleArrived()")]:
        body = decl_body(GUIDANCE, callback)
        assert body.index("!self.isPaused") < body.index(acts)
