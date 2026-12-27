"""Google's SDK guides with background GPS of its own, which kept a parked phone
awake for hours after the reconnect had given up on the dash.

It is paused then, and ONLY then: background location is the app's only
wakelock, so a pause in any other state gets a ride suspended. The condition
is read out of the Swift source and EVALUATED for every state; the guards pin
the wiring of the pause itself, which needs the SDK. The Swift half is in
`GoogleMapsTests.swift`.
"""

from __future__ import annotations

import itertools
from pathlib import Path

from tests.swift_source import decl_body, strip_comments
from tests.test_location_tokens import to_python

APP = Path(__file__).resolve().parents[3] / "TripperDashPP"
STATUS = strip_comments((APP / "App/AppStatus.swift").read_text("utf-8"))
GUIDANCE = strip_comments((APP / "Navigation/GoogleGuidance.swift").read_text("utf-8"))
LINK = strip_comments((APP / "Tripper/BikeLink.swift").read_text("utf-8"))

# ───────────────────────── when it may rest ─────────────────────────

FLAGS = ["gaveUp", "inBackground", "navigating", "startWanted"]


def test_it_rests_in_exactly_one_state():
    rule = to_python(decl_body(STATUS, "static func googleGpsMayRest(").split("{")[1].split("}")[0]).strip()
    rests = [on for on in itertools.product([False, True], repeat=len(FLAGS))
             if eval(rule, {}, dict(zip(FLAGS, on)))]   # noqa: S307 - our own source
    assert rests == [(True, True, True, False)]


def test_the_rule_is_fed_from_the_live_state():
    call = " ".join(decl_body(STATUS, "func applyGooglePause(").split())
    for fed in ["gaveUp: bikeLink.reconnectGaveUp",
                "navigating: activeNavigator.isNavigating && !activeNavigator.hasArrived",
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
    # Every other state clears it.
    assert "didSet { if case .error = state {} else { reconnectGaveUp = false } }" \
        in decl_body(LINK, "private(set) var state: LinkState")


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
    # A reroute the SDK made while paused was ignored: the route is taken again.
    assert resume.index("restart(session)") < resume.index("isGuidanceActive = true") \
        < resume.index("navigatorDidChangeRoute(nav)")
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
