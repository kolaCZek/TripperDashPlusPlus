"""A Google leg that starts without signal: asked again until Google answers,
never charged for silence, never answered for a stop the rider has left; and
the handover to Apple when Google can't guide.

`Guidance` mirrors `GoogleGuidance.request` / `routeSet`, `answer` / `charged`
mirror `GoogleRouteAnswer`, `handover` mirrors `ActiveNavigator.handOverToApple`.
The Swift tests run the pure parts for real (`GoogleMapsTests`,
`RouteMissingLegsOnAppleTests`); the guards at the end pin the wiring."""
from pathlib import Path

import pytest

from tests.swift_source import decl_body, strip_comments

APP = Path(__file__).resolve().parents[3] / "TripperDashPP"

# GMSRouteStatus, SDK 11.4.0
INTERNAL, OK, NO_ROUTE, NETWORK, QUOTA, KEY, CANCELED = range(7)
NO_LOCATION = 9
MAX_UNCLEAR = 8


def answer(status, offline, has_token, unclear):
    if status == OK:
        return "guide"
    if status in (QUOTA, KEY):
        return "apple"
    if status in (NETWORK, NO_LOCATION) or offline:
        return "again"
    if status in (None, CANCELED):
        return "again?" if unclear < MAX_UNCLEAR else "apple"
    return "no token" if has_token else "apple"


def charged(status, offline, is_retry, hung=False):
    if status is None or offline or status in (NETWORK, QUOTA, KEY, NO_LOCATION):
        return False
    return not (is_retry or hung) if status == CANCELED else True


class Guidance:
    def __init__(self):
        self.id = self.failed = self.unclear = self.charges = 0
        self.pending = self.timer = None
        self.sent, self.outcome = [], None
        self.guiding, self.sdk_stop = False, None    # sdk_stop: where the SDK's turns lead

    def turn_shown(self):
        """The stop the SDK's next turn update leads to, None when it is ignored."""
        return self.sdk_stop if self.guiding else None

    def route(self, stop, token=None):
        if self.pending is None or self.pending[0] != stop:
            self.guiding = False
        self.pending, self.failed, self.unclear, self.outcome = [stop, token], 0, 0, None
        self._request()

    def _request(self):
        self.timer = None
        self.id += 1
        self.sent.append((self.id, *self.pending, self.failed > 0))

    def stop(self):
        self.timer = self.pending = None
        self.guiding = False
        self.id += 1

    def reply(self, status, offline=False, request=-1):
        rid, stop, token, is_retry = self.sent[request]
        self.charges += charged(status, offline, is_retry)
        if status == OK:
            self.sdk_stop = stop
        if rid != self.id:
            return
        what = answer(status, offline, token is not None, self.unclear)
        if what.startswith("again"):
            self.failed += 1
            self.unclear = self.unclear + 1 if what == "again?" else 0
            self.timer = self.id
        elif what == "no token":
            self.pending[1] = None
            self._request()
        else:
            self.outcome = what
            self.guiding = self.guiding or what == "guide"

    def fifteen_seconds(self):
        if self.timer is not None:
            self._request()


@pytest.mark.parametrize("status", [NETWORK, NO_LOCATION])
def test_a_dead_zone_is_ridden_out_at_the_cost_of_one_request(status):
    g = Guidance()
    g.route("A", "token")
    for _ in range(200):
        g.reply(status)
        g.fifteen_seconds()
    assert g.outcome is None and g.charges == 0
    assert g.sent[-1][2] == "token"          # still the rider's alternative
    g.reply(OK)
    assert g.outcome == "guide" and g.charges == 1
    g.fifteen_seconds()
    assert len(g.sent) == 201                # and it stops asking


def test_an_unroutable_stop_is_asked_twice_and_goes_to_apple():
    g = Guidance()
    g.route("island", "token")
    g.reply(NO_ROUTE)
    g.reply(NO_ROUTE)
    g.fifteen_seconds()
    assert g.outcome == "apple" and len(g.sent) == 2 and g.charges == 2


@pytest.mark.parametrize("status", [None, CANCELED])
def test_an_answer_that_says_nothing_does_not_loop_forever_or_spend(status):
    g = Guidance()
    g.route("A")
    for _ in range(50):
        if g.outcome:
            break
        g.reply(status)
        g.fifteen_seconds()
    assert g.outcome == "apple" and len(g.sent) == MAX_UNCLEAR + 1
    assert g.charges == (1 if status == CANCELED else 0)


def test_no_retry_for_a_stop_the_rider_left():
    g = Guidance()
    g.route("A")
    g.reply(NETWORK)
    g.route("B")                             # skipped to the next stop
    g.fifteen_seconds()
    assert [s[1] for s in g.sent] == ["A", "B"]
    g.reply(CANCELED, request=0)             # the SDK reports A's end late
    assert g.outcome is None and g.timer is None
    g.reply(NETWORK)
    g.stop()                                 # ride ended, or Apple took over
    g.fifteen_seconds()
    assert len(g.sent) == 2


def test_turns_to_a_skipped_stop_are_not_shown():
    # Skipped without signal: the SDK goes on guiding to A until B's route is there.
    g = Guidance()
    g.route("A", "token")
    assert g.turn_shown() is None
    g.reply(OK)
    assert g.turn_shown() == "A"
    g.route("B", "token")
    assert g.turn_shown() is None
    for _ in range(3):
        g.reply(NETWORK)
        g.fifteen_seconds()
        assert g.turn_shown() is None
    g.reply(NO_ROUTE)                        # the planned alternative is gone: asked without its token
    assert g.turn_shown() is None
    g.reply(OK)
    assert g.turn_shown() == "B"
    g.stop()
    assert g.turn_shown() is None


def test_asking_for_the_same_stop_again_does_not_silence_its_guidance():
    # An edit further on re-asks for the leg being ridden; its turns still hold.
    g = Guidance()
    g.route("A", "token")
    g.reply(OK)
    g.route("A")
    assert g.turn_shown() == "A"
    g.reply(NETWORK)
    g.fifteen_seconds()
    assert g.turn_shown() == "A"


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


def test_an_answer_after_stop_is_counted_but_not_acted_on():
    g = Guidance()
    g.route("A")
    g.stop()
    g.reply(NO_ROUTE)
    assert g.charges == 1 and g.outcome is None and len(g.sent) == 1


# --- handover ---

def step(gap, leg, rounds):
    if gap == "unanswered" or (gap == "noRoute" and rounds < 3):
        return "retry"
    return "shorten" if leg > 0 else "retryAfterMoving"


def handover(n_legs, ask, live=lambda t: True, moved=lambda t: False):
    """`ask(leg, t)` -> None (a route) or a gap. Returns (outcome, legs, rounds asked)."""
    have, rounds, asked, last = set(), 0, 0, None
    waiting_to_move = False
    for t in range(1000):                    # one pass = 10 s
        if not live(t):
            return "left alone", 0, asked
        if waiting_to_move and not moved(t):
            continue
        waiting_to_move = False
        have.discard(0)                      # from here, not from the last round
        asked += 1
        gap = None
        for leg in range(n_legs):
            if leg in have:
                continue
            gap = ask(leg, t)
            if gap:
                break
            have.add(leg)
        if not live(t + 1):
            return "left alone", 0, asked
        if gap is None:
            return "apple", n_legs, asked
        rounds = (rounds + 1 if leg == last else 1) if gap == "noRoute" else 0
        last = leg if gap == "noRoute" else last
        what = step(gap, leg, rounds)
        if what == "retry" and leg > 0:          # ride what there is, ask for the rest
            return "partial", leg, asked
        if what == "shorten":
            return "apple", leg, asked
        waiting_to_move = what == "retryAfterMoving"
    return "still asking", 0, asked


def test_a_handover_in_a_dead_zone_lands_when_signal_is_back():
    assert handover(3, lambda leg, t: "unanswered" if t < 60 else None) == ("apple", 3, 61)


def test_a_later_leg_without_an_answer_does_not_hold_back_the_road_to_the_next_stop():
    assert handover(3, lambda leg, t: "unanswered" if leg == 2 else None) == ("partial", 2, 1)


def test_no_route_is_counted_per_leg():
    # Leg 0 has none twice, then does; leg 1's first "none" is not the third.
    gaps = lambda leg, t: "noRoute" if (leg == 0 and t < 2) or leg == 1 else None
    assert handover(2, gaps) == ("partial", 1, 3)


def test_an_unroutable_first_leg_is_not_asked_for_every_ten_seconds():
    assert handover(1, lambda leg, t: "closed") == ("still asking", 0, 1)
    assert handover(1, lambda leg, t: "closed" if t < 100 else None, moved=lambda t: t == 100) == ("apple", 1, 2)
    assert handover(1, lambda leg, t: "noRoute") == ("still asking", 0, 3)


def test_a_handover_ends_when_the_rider_stops_or_skips():
    assert handover(2, lambda leg, t: "unanswered", live=lambda t: t < 5)[0] == "left alone"
    assert handover(2, lambda leg, t: None, live=lambda t: t < 1)[0] == "left alone"


# --- the source does what the mirrors do ---

def _src(*p: str) -> str:
    return strip_comments((APP.joinpath(*p)).read_text("utf-8"))


def test_a_newer_request_and_stop_retire_the_old_one():
    g = _src("Navigation", "GoogleGuidance.swift")
    req = decl_body(g, "private func request()")
    assert req.index("waiting?.cancel()") < req.index("requestID += 1") < req.index("let id = requestID")
    assert "if self?.requestID == id { self?.routeSet(" in req
    stop = decl_body(g, "func stop()")
    assert "waiting?.cancel()" in stop
    assert stop.index("requestID += 1") < stop.index("clearDestinations()")   # which may answer "canceled"
    answered = decl_body(g, "private func routeSet(")
    assert answered.index("waiting?.cancel()") < answered.index("switch GoogleRouteAnswer.of(")
    retry = answered[answered.index("waiting = Task"):]
    assert retry.index("Task.isCancelled") < retry.index("self?.request()")


def test_the_pure_rules_match_the_mirror():
    g = _src("Navigation", "GoogleGuidance.swift")
    of = decl_body(g, "static func of(status:")
    order = ["case 1?: return .guide", "case 4?, 5?: return .useApple(googleRefused: true)",
             "case 3?, 9?: return .tryAgain(unclear: false)", "case _ where offline: return .tryAgain(unclear: false)",
             "case nil, 6?:", "default:"]
    at = [of.index(c) for c in order]
    assert at == sorted(at)
    assert f"static let maxUnclearTries = {MAX_UNCLEAR}" in g
    ch = decl_body(g, "static func isCharged(")
    assert "guard let status, !offline else { return false }" in ch
    assert "case 3, 4, 5, 9: return false" in ch and "case 6: return !isRetry && !hung" in ch
    st = decl_body(_src("Navigation", "ActiveNavigator.swift"), "static func handoverStep(")
    assert "case .noRoute where rounds < 3: return .retry" in st
    assert "return leg > 0 ? .shorten : .retryAfterMoving" in st


def test_the_rest_of_the_legs_is_asked_for_while_riding():
    nav = _src("Navigation", "ActiveNavigator.swift")
    over = decl_body(nav, "func handOverToApple()")
    part = over[over.index("case .retry:"):over.index("case .shorten:")]
    assert part.index("missing.leg > 0, await replacePlan(apple, allowingMissingLegs: true)") \
        < part.index("await completeLegs(of: apple)")
    rest = decl_body(nav, "private func completeLegs(")
    assert "self.plan === ridden" in rest and "routeMissingLegsOnApple(" in rest
    assert rest.index("let covered = ") < rest.index("routeMissingLegsOnApple(") < rest.index("await legsAheadChanged(")
    assert "newPlan.isComputed || allowingMissingLegs" in decl_body(nav, "func replacePlan(")
    # The later legs reach the line ahead; the leg's ridden part counts once.
    assert rest.index("await legsAheadChanged(in: ridden") < rest.index("if isLegFinished")
    ahead = decl_body(nav, "private func legsAheadChanged(")
    for step in ("setProgressBaseline(", "refreshOverviewCaches()", "refreshNextLegFirstStep()",
                 "onActiveRouteChanged?("):
        assert step in ahead, step
    assert "- remainingDistance)" in rest[rest.index("let covered = "):rest.index("routeMissingLegsOnApple(")]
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
    gap = ingest[ingest.index("guard let route = activeRoute else {"):]
    gap = gap[:gap.index("return")]
    assert "currentCoordinate = fix.coordinate" in gap and "appendBreadcrumb(fix.coordinate)" in gap
