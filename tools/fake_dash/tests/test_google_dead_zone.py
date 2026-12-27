"""A Google leg that starts without signal: asked again until Google answers,
never charged for silence, never answered for a stop the rider has left; and
the handover to Apple when Google can't guide.

Wiring only: the rules run in `GoogleMapsTests` and
`RouteMissingLegsOnAppleTests`; the SDK session itself can't."""
from pathlib import Path

from tests.swift_source import decl_body, strip_comments

APP = Path(__file__).resolve().parents[3] / "TripperDashPP"


def _src(*p: str) -> str:
    return strip_comments((APP.joinpath(*p)).read_text("utf-8"))


def test_the_sdk_turns_wait_for_the_route_they_belong_to():
    g = _src("Navigation", "GoogleGuidance.swift")
    route = decl_body(g, "func route(to destination")
    assert route.index("let last = pending?.destination.coordinate") < route.index("isGuiding = false") \
        < route.index("pending = (destination, routeToken, twoWheeler)")
    assert "last?.latitude != destination.coordinate.latitude || " \
        "last?.longitude != destination.coordinate.longitude" in route
    assert "isGuiding" not in decl_body(g, "private func request()")
    answered = decl_body(g, "private func routeSet(")
    assert answered.index("goOnWithApple(") < answered.index("isGuiding = true") < answered.index("routeFound()")
    assert "isGuiding = false" in decl_body(g, "func stop()")
    update = decl_body(g, "nonisolated func navigator(_ navigator: GMSNavigator, didUpdate")
    assert update.index("guard self.isGuiding, !self.isPaused else { return }") < update.index("googleUpdate(")


def test_a_newer_request_and_stop_retire_the_old_one():
    g = _src("Navigation", "GoogleGuidance.swift")
    req = decl_body(g, "private func request()")
    assert req.index("waiting?.cancel()") < req.index("requestID += 1") < req.index("let id = requestID")
    # An answer after a stop is counted, but not acted on.
    assert req.index("GoogleRouteAnswer.isCharged(") < req.index("if self?.requestID == id { self?.routeSet(")
    stop = decl_body(g, "func stop()")
    assert "waiting?.cancel()" in stop
    assert stop.index("requestID += 1") < stop.index("clearDestinations()")   # which may answer "canceled"
    answered = decl_body(g, "private func routeSet(")
    assert answered.index("waiting?.cancel()") < answered.index("switch GoogleRouteAnswer.of(")
    retry = answered[answered.index("waiting = Task"):]
    assert retry.index("Task.isCancelled") < retry.index("self?.request()")


def test_the_rest_of_the_legs_is_asked_for_while_riding():
    nav = _src("Navigation", "ActiveNavigator.swift")
    over = decl_body(nav, "func handOverToApple()")
    assert over.index("if missing?.leg != 0, await replacePlan(apple, allowingMissingLegs: true) {") \
        < over.index("await completeLegs(of: apple)") \
        < over.index("missing.leg == 0, refusals.isFinal(missing.gap, leg: 0)")
    rest = decl_body(nav, "private func completeLegs(")
    assert "self.plan === ridden" in rest and "routeMissingLegsOnApple(" in rest
    assert rest.index("let covered = ") < rest.index("routeMissingLegsOnApple(") < rest.index("await legsAheadChanged(")
    assert "refusals.isFinal(missing.gap, leg: missing.leg), missing.leg > currentLegIndex" in rest
    assert "newPlan.isComputed || allowingMissingLegs" in decl_body(nav, "func replacePlan(")
    # The later legs reach the line ahead; the leg's ridden part counts once.
    assert rest.index("await legsAheadChanged(in: ridden") < rest.index("if isLegFinished")
    ahead = decl_body(nav, "private func legsAheadChanged(")
    for step in ("setProgressBaseline(", "refreshOverviewCaches()", "refreshNextLegFirstStep()",
                 "onActiveRouteChanged?("):
        assert step in ahead, step
    assert "- remainingDistance)" in decl_body(nav, "private func coveredSoFar(")
    # A closed road known from the handover ends the ride without asking again.
    assert over.index("if missing.gap == .closedToMotorcycles {") \
        < over.index("await endRide(of: apple, before: missing.leg") < over.index("await completeLegs(of: apple)")
    # A stop passed while the next leg was missing: no reroute back, move on when it comes.
    assert "finishedLegID = plan.legs[currentLegIndex].id" in decl_body(nav, "private func advanceToNextLeg(")
    assert "if isLegFinished { await skipCurrentLeg() }" in rest
    assert "!isRerouting, !isLegFinished" in decl_body(nav, "func ingest(fix: Fix)")


def test_the_rider_sees_that_there_is_no_route_yet():
    nav = _src("Navigation", "ActiveNavigator.swift")
    for getter in ("var upcomingManeuver: ManeuverKind?", "var upcomingInstructions: String?"):
        body = decl_body(nav, getter)
        assert body.index("if isAwaitingRoute { return") < body.index("googleStep")
    told = decl_body(nav, "func noRouteYet(")
    assert "guard isNavigating, !hasArrived else { return }" in told
    assert "mapViewSource.showNotice(DashNotice(" in told
    for f in ("private func seed(", "private func seedGoogle(", "func stop()", "func routeFound()"):
        assert "isAwaitingRoute = false" in decl_body(nav, f), f
    loop = _src("Navigation", "ActiveNavLoop.swift")
    assert "let recalculating = isRerouting || nav.isAwaitingRoute" in loop


def test_the_ride_stays_on_record_between_the_two_engines():
    ingest = decl_body(_src("Navigation", "ActiveNavigator.swift"), "func ingest(fix: Fix)")
    assert ingest.index("self.currentCoordinate = coord") < ingest.index("appendBreadcrumb(coord)") \
        < ingest.index("if googleGuidance != nil {") < ingest.index("guard let route = activeRoute else { return }")
