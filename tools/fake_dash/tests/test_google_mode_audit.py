"""Google mode, second audit: the rider's avoid settings reach the Navigation
SDK, toll data is asked for when it is needed, one bad stop doesn't end
two-wheeler routing, a cold launch waits for Google, and a track's via point is
a turn. Mirrors of the pure rules plus guards on the Swift wiring; the Swift
side runs in TripperDashPPTests/GoogleMapsTests.swift (GoogleModeAuditTests)."""
import asyncio
import math
import re
from pathlib import Path

import pytest

from tests.maneuver_geometry_mirror import offset, turn
from tests.swift_source import decl_body, strip_comments

APP = Path(__file__).resolve().parents[3] / "TripperDashPP"


def _src(*p: str) -> str:
    return strip_comments((APP.joinpath(*p)).read_text("utf-8"))


APP_STATUS = _src("App", "AppStatus.swift")
GOOGLE_MAPS = _src("App", "GoogleMaps.swift")
NAVIGATOR = _src("Navigation", "ActiveNavigator.swift")
ROUTES = _src("Navigation", "GoogleRoutes.swift")
ROUTING = _src("Navigation", "RoutingService.swift")


# --- Avoid tolls / highways in the Navigation SDK ----------------------------

def test_every_sdk_request_carries_the_riders_avoid_settings():
    g = _src("Navigation", "GoogleGuidance.swift")
    body = decl_body(g, "private func request(")
    first_send = body.index("nav.setDestinations")
    assert body.index("AppStatus.shared.navigationStore.routePreferences") < first_send
    assert body.index("nav.avoidsHighways = preferences.avoidHighways") < first_send
    assert body.index("nav.avoidsTolls = preferences.avoidTolls") < first_send
    # No request goes out any other way, so retries carry them too.
    assert g.count(".setDestinations") == body.count(".setDestinations") == 2
    assert "avoidsFerries" not in g


# --- Toll data ---------------------------------------------------------------

def test_toll_data_is_asked_for_only_when_avoiding_tolls():
    body = decl_body(ROUTES, "static func body(")
    assert 'if preferences.avoidTolls { body["extraComputations"] = ["TOLLS"] }' in body
    assert body.count("extraComputations") == 1
    request = decl_body(ROUTES, "private static func request(")
    assert "json: body(from: origin, to: destination, preferences: preferences, mode: mode)" in request
    assert "routes.travelAdvisory.tollInfo" in request


# --- Two-wheeler coverage ----------------------------------------------------

class Coverage:
    """Mirror of `TwoWheelerCoverage`."""

    def __init__(self):
        self.legs, self.car_only, self.covered = {}, set(), set()

    @staticmethod
    def area(c):
        return math.floor(c[0] / 2), math.floor(c[1] / 2)

    @staticmethod
    def leg(a, b):
        return ((round(a[0] * 100), round(a[1] * 100)),
                (round(b[0] * 10_000), round(b[1] * 10_000)),
                (round(b[0] * 100), round(b[1] * 100)))

    @staticmethod
    def share_end(one, other):
        return any(abs(p[0] - q[0]) <= 1 and abs(p[1] - q[1]) <= 1
                   for p in (one[0], one[2]) for q in (other[0], other[2]))

    def asks(self, a, b):
        legs = self.legs.get(self.area(a))
        if legs is None:
            return True
        if self.leg(a, b) in legs:
            return False
        return self.area(a) in self.covered or self.area(a) not in self.car_only

    def found_two_wheeler(self, a):
        self.covered.add(self.area(a))

    def found_car_only(self, a, b):
        legs, leg = self.legs.setdefault(self.area(a), set()), self.leg(a, b)
        if any(not self.share_end(old, leg) for old in legs):
            self.car_only.add(self.area(a))
        legs.add(leg)


def compute(coverage, a, b, answers):
    """Mirror of `GoogleRoutes.compute`: the modes asked, and the one used."""
    asked, modes = coverage.asks(a, b), []
    if asked:
        modes.append("TWO_WHEELER")
        if "TWO_WHEELER" in answers:
            coverage.found_two_wheeler(a)
            return modes, "TWO_WHEELER"
    modes.append("DRIVE")
    if "DRIVE" not in answers:
        return modes, None
    if asked:
        coverage.found_car_only(a, b)
    return modes, "DRIVE"


DELHI, BAD_STOP = (28.61, 77.21), (28.9, 77.5)
BOTH, CAR, NONE = {"TWO_WHEELER", "DRIVE"}, {"DRIVE"}, set()


def test_one_unroutable_leg_keeps_two_wheeler_routes():
    c = Coverage()
    assert compute(c, DELHI, BAD_STOP, CAR) == (["TWO_WHEELER", "DRIVE"], "DRIVE")
    assert compute(c, DELHI, (28.3, 77.1), BOTH) == (["TWO_WHEELER"], "TWO_WHEELER")
    # The bad stop again (a plan is recomputed often): one request, not two.
    assert compute(c, (28.6101, 77.2101), BAD_STOP, CAR) == (["DRIVE"], "DRIVE")
    # Bad stops after a good leg never switch the area.
    for i in range(5):
        compute(c, DELHI, (28.0 + i / 10, 77.5), CAR)
    assert compute(c, DELHI, (28.35, 77.1), BOTH)[1] == "TWO_WHEELER"


def test_a_car_only_country_is_learnt_after_two_separate_legs():
    c, prague = Coverage(), (50.08, 14.42)
    compute(c, prague, (50.2, 14.5), CAR)
    compute(c, (50.3, 14.6), (50.4, 14.7), CAR)
    assert compute(c, prague, (50.5, 14.8), CAR)[0] == ["DRIVE"]
    assert compute(c, DELHI, (28.3, 77.1), BOTH)[1] == "TWO_WHEELER"   # a border later


def test_one_bad_stop_fails_two_legs_and_proves_nothing():
    # A -> X -> B with X closed to motorcycles: the leg to it and the leg from it.
    c, b = Coverage(), (28.4, 77.0)
    compute(c, DELHI, BAD_STOP, CAR)
    compute(c, (28.9049, 77.4951), b, CAR)                  # the next cell of the ~1 km grid
    assert compute(c, DELHI, b, BOTH) == (["TWO_WHEELER"], "TWO_WHEELER")


def test_a_bad_start_point_proves_nothing():
    # A fix in a car park no motorcycle route leaves: every leg from it fails.
    c = Coverage()
    for i in range(4):
        compute(c, DELHI, (28.0 + i / 10, 77.5), CAR)
    assert compute(c, (28.7, 77.3), (28.3, 77.1), BOTH) == (["TWO_WHEELER"], "TWO_WHEELER")


def test_a_leg_with_no_route_at_all_says_nothing():
    c = Coverage()
    for i in range(4):
        compute(c, DELHI, (28.0 + i / 10, 77.5), NONE)
    assert compute(c, DELHI, (28.3, 77.1), BOTH)[1] == "TWO_WHEELER"


def test_the_swift_coverage_rule_is_the_mirrored_one():
    s = decl_body(ROUTES, "struct TwoWheelerCoverage")
    assert "guard let legs = carOnlyLegs[area] else { return true }" in s
    assert "if legs.contains(Leg(from, to)) { return false }" in s
    assert "return covered.contains(area) || !carOnly.contains(area)" in s
    assert "abs(lat - other.lat) <= 1 && abs(lon - other.lon) <= 1" in s
    assert "[from, toArea].contains { $0.isNear(other.from) || $0.isNear(other.toArea) }" in s
    assert "toArea = Place(to, cells: 100)" in s
    found = decl_body(s, "mutating func foundCarOnly(")
    assert found.index("contains(where: { !$0.sharesEnd(with: leg) }) == true { carOnly.insert(area) }") \
        < found.index("default: []].insert(leg)")
    assert "(c.latitude / 2).rounded(.down)" in s
    assert "Place(from, cells: 100)" in s and "Place(to, cells: 10_000)" in s
    c = decl_body(ROUTES, "static func compute(")
    assert "if asked, !car.isEmpty { coverage.foundCarOnly(from: origin, to: destination) }" in c
    assert c.index("coverage.foundTwoWheeler(from: origin)") < c.index('mode: "DRIVE"')
    assert "twoWheelerUnavailable" not in ROUTES


def google_leg(compute_routes, avoid_highways=False):
    """Mirror of the ban handling in `RoutingService.googleLeg`.
    `compute_routes(avoid)` -> [(name, two-wheeler, closed road or None)]."""
    def legal(routes):
        if not routes or routes[0][1]:
            return routes, None
        return [r for r in routes if not r[2]], next((r[2] for r in routes if r[2]), None)
    fetched = compute_routes(avoid_highways)
    routes, closed = legal(fetched)
    if not routes and fetched and not avoid_highways:
        routes, again = legal(compute_routes(True))
        closed = again or closed
    if not routes and closed:
        return f"closed: {closed}"
    return [r[0] for r in routes]


def test_google_is_asked_once_more_when_every_car_route_is_banned():
    asked = []

    def google(by_avoid):
        def answer(avoid):
            asked.append(avoid)
            return by_avoid[avoid]
        return answer
    motorway, back_road = ("motorway", False, "D1"), ("back road", False, None)
    assert google_leg(google({False: [motorway], True: [back_road]})) == ["back road"]
    assert asked == [False, True]
    asked.clear()
    assert google_leg(google({False: [motorway], True: [motorway]})) == "closed: D1"
    assert google_leg(google({False: [motorway], True: []})) == "closed: D1"
    assert asked == [False, True] * 2                        # once more, not for ever
    asked.clear()
    # Already avoiding highways, one legal route, or a two-wheeler route: one request.
    assert google_leg(google({True: [motorway]}), avoid_highways=True) == "closed: D1"
    assert google_leg(google({False: [motorway, back_road]})) == ["back road"]
    assert google_leg(google({False: [("lane", True, "D1")]})) == ["lane"]
    assert google_leg(google({False: []})) == []
    assert asked == [True, False, False, False]


def test_googles_car_routes_obey_the_motorcycle_bans():
    filt = decl_body(ROUTING, "private func googleRoutesOpenToMotorcycles(")
    assert filt.index("!first.twoWheeler, let bans = await MotorcycleBans.current()") < filt.index("bans.bannedRuns(")
    assert "ignoringLeadingRun: fromRider" in filt
    body = decl_body(ROUTING, "private func googleLeg(")
    order = ["googleRoutesOpenToMotorcycles(fetched, fromRider: fromRider)",
             "if legal.routes.isEmpty, !fetched.isEmpty, !preferences.avoidHighways {",
             "noHighways.avoidHighways = true",
             "GoogleRoutes.compute(from: origin, to: to.coordinate, preferences: noHighways)",
             "let retry = await googleRoutesOpenToMotorcycles(fetched, fromRider: fromRider)",
             "legal = (retry.routes, retry.closedRoad ?? legal.closedRoad)",
             "if legal.routes.isEmpty, let road = legal.closedRoad {",
             "throw RoutingError.onlyRoadsClosedToMotorcycles(roadName: road)",
             "fetched = legal.routes", "let noTolls"]
    at = [body.index(step) for step in order]
    assert at == sorted(at)


# --- Cold launch -------------------------------------------------------------

class Launch:
    """Mirror of `GoogleMaps.waitUntilReady` and of `AppStatus.waitToStart` /
    `stopRideFromShortcut`, on a simulated clock (1 tick = 100 ms)."""

    def __init__(self, *, chose_google=True, has_key=True, ready_at=None, fix_at=0):
        self.chose_google, self.has_key = chose_google, has_key
        self.ready_at, self.fix_at = ready_at, fix_at
        self.now, self.wait_ends, self.waiting = 0, None, set()

    @property
    def ready(self):
        return self.ready_at is not None and self.now >= self.ready_at

    async def tick(self):
        self.now += 1
        await asyncio.sleep(0)

    async def wait_until_ready(self):
        if self.ready or not self.has_key or not self.chose_google:
            return
        if self.wait_ends is None:
            self.wait_ends = self.now + 30
        while not self.ready and self.now < self.wait_ends:
            await self.tick()

    async def wait_for_first_fix(self):
        ends = self.now + 30
        await self.wait_until_ready()
        while self.now < self.fix_at and self.now < ends:
            await self.tick()

    async def start(self):
        token = object()
        self.waiting.add(token)
        await self.wait_for_first_fix()
        if token not in self.waiting:
            return "cancelled"
        self.waiting.remove(token)
        return "google" if self.ready and self.chose_google and self.has_key else "apple"

    def stop(self):
        """The rider's Stop, Cancel or dash Exit (`cancelWaitingStarts`)."""
        self.waiting = set()

    def make_room(self):
        """The app's own `stopFreeRide()` / `cancelPlanning()`: the start that
        got through ends the free ride, a failed one drops its plan."""


@pytest.mark.parametrize("kw, engine, ticks", [
    (dict(ready_at=8), "google", 8),                       # as soon as it is ready
    (dict(ready_at=None), "apple", 30),                    # 3 s, then on with Apple
    (dict(ready_at=None, fix_at=99), "apple", 30),         # one 3 s for both, not 6
    (dict(ready_at=5, fix_at=12), "google", 12),
    (dict(ready_at=99, chose_google=False), "apple", 0),   # an Apple rider never waits
    (dict(ready_at=None, has_key=False), "apple", 0),      # nor does a build without keys
])
def test_a_cold_start_waits_for_google_but_not_for_long(kw, engine, ticks):
    launch = Launch(**kw)
    assert asyncio.run(launch.start()) == engine
    assert launch.now == ticks


def test_the_wait_is_spent_once_per_launch():
    launch = Launch(ready_at=None)

    async def twice():
        await launch.start()
        spent = launch.now
        await launch.start()
        return spent, launch.now
    assert asyncio.run(twice()) == (30, 30)


def test_a_stop_during_the_wait_wins_and_a_later_start_still_runs():
    launch = Launch(ready_at=20)

    async def scenario():
        first = asyncio.create_task(launch.start())
        for _ in range(3):
            await asyncio.sleep(0)
        assert launch.waiting
        launch.stop()
        second = asyncio.create_task(launch.start())
        return await first, await second
    assert asyncio.run(scenario()) == ("cancelled", "google")


def test_the_apps_own_clean_up_keeps_the_start_still_waiting():
    # Free ride running; Home tapped, then Fuel while Home waits. Home gets
    # through first and ends the free ride: Fuel, the later tap, must survive.
    launch = Launch(ready_at=5)

    async def scenario(stopped_by_rider):
        launch.now, launch.wait_ends = 0, None

        async def home():
            said = await launch.start()
            launch.stop() if stopped_by_rider else launch.make_room()
            return said

        async def fuel():
            await asyncio.sleep(0)
            token = object()
            launch.waiting.add(token)
            for _ in range(20):                     # the search takes longer
                await asyncio.sleep(0)
            return token in launch.waiting
        return await asyncio.gather(home(), fuel())
    assert asyncio.run(scenario(False)) == ["google", True]
    assert asyncio.run(scenario(True)) == ["google", False]


def test_the_swift_wait_has_the_mirrored_exits():
    wait = decl_body(GOOGLE_MAPS, "static func waitUntilReady(")
    gate = wait.index("guard !prepared, inThisBuild, "
                      "AppStatus.shared.dashNavSettings.mapProvider == .google else { return }")
    assert gate < wait.index("await")
    assert "waitEnds ?? ContinuousClock.now.advanced(by: .seconds(3))" in wait
    assert "while !prepared, !Task.isCancelled, ContinuousClock.now < ends" in wait
    prepare = decl_body(GOOGLE_MAPS, "static func prepare(")
    assert prepare.index("await resolveKey()") < prepare.index("prepared = true")
    assert prepare.index("await subscription.value") < prepare.index("prepared = true")
    # A keyless build doesn't even ask StoreKit where it came from.
    key = decl_body(GOOGLE_MAPS, "static func resolveKey(")
    assert key.index("inThisBuild") < key.index("await isAppStoreBuild()")
    fix = decl_body(APP_STATUS, "private func waitForFirstFix(")
    assert fix.index("let ends =") < fix.index("await GoogleMaps.waitUntilReady()") < fix.index("while !fresh()")


def test_no_entry_point_picks_the_engine_before_the_wait():
    shared = decl_body(APP_STATUS, "func beginPlanningFromShared(")
    assert shared.index("await waitForFirstFix()") < shared.index("RoutePoint.navigableCap")
    assert shared.index("await waitForFirstFix()") < shared.index("MapProvider.current")
    imported = decl_body(APP_STATUS, "func importSharedRoute(")
    assert imported.index("await waitForFirstFix()") < imported.index("savedRoutePlan(")
    for start, engine in (("func navigateFromShortcut(to dest: Destination", "return await navigateFromShortcut("),
                          ("func navigateFromShortcut(to route: SavedRoute", "savedRoutePlan(")):
        body = decl_body(APP_STATUS, start)
        assert body.index("guard await waitToStart() else { return Self.startCancelledReply }") < body.index(engine)
    widget = decl_body(APP_STATUS, "func runWidgetAction(")
    assert widget.index("await waitForFirstFix()") < widget.index("LocalSearchService.nearestFuel(")
    geocode = decl_body(_src("Navigation", "LocalSearchService.swift"), "func geocode(")
    assert geocode.index("await GoogleMaps.waitUntilReady()") < geocode.index("MapProvider.current")


def test_only_the_rider_empties_the_waiting_starts():
    clear = "func cancelWaitingStarts() { waitingStarts = [] }"
    assert clear in APP_STATUS
    # Nowhere else in the app, so not in stopFreeRide / cancelPlanning, which
    # the app calls on its own too.
    assert "waitingStarts = []" not in APP_STATUS.replace(clear, "")
    assert "waitingStarts" not in decl_body(APP_STATUS, "func cancelPlanning(")
    assert "waitingStarts" not in decl_body(APP_STATUS, "func stopFreeRide(")
    # Every way the rider has to stop or cancel: Stop Ride, the dash's Exit...
    stop = decl_body(APP_STATUS, "func stopRideFromShortcut(")
    assert stop.index("|| !waitingStarts.isEmpty") < stop.index("cancelWaitingStarts()")   # "Ride cancelled.", not "No ride"
    dash = decl_body(APP_STATUS, "private func wireDashButtons(")
    exit_nav = dash[dash.index("case .exitNav:"):]
    assert exit_nav.index("self.cancelWaitingStarts()") < exit_nav.index("onExitNavRequested") < exit_nav.index("stopFreeRide()")
    assert APP_STATUS.count("cancelWaitingStarts()") == 3
    # ...and the app's buttons: Stop navigation, Stop free ride, Discard, the
    # planner's Cancel, and Cancel while connecting / reconnecting.
    picker = _src("UI", "MapPickerView.swift")
    assert "status.cancelWaitingStarts()" in decl_body(picker, "private func stopNavigation(")
    for action in ("status.stopFreeRide()", "status.cancelPlanning()"):
        assert picker.count(action) == len(re.findall(
            r"status\.cancelWaitingStarts\(\)\s*" + re.escape(action), picker)) > 0, action
    for control in ("private var connectingControl", "private var reconnectingControl"):
        body = decl_body(picker, control)
        assert re.search(r"status\.cancelWaitingStarts\(\)\s*status\.bikeLink\.disconnect\(\)", body), control


def test_a_start_gives_up_once_it_is_not_waiting_any_more():
    assert "return waitingStarts.remove(start) != nil" in decl_body(APP_STATUS, "private func waitToStart(")
    widget = decl_body(APP_STATUS, "func runWidgetAction(")
    assert widget.index("nearestFuel(") < widget.index("guard waitingStarts.remove(start) != nil") \
        < widget.index("if let dest {")


# --- A track's via point -----------------------------------------------------

def turn_through_track_point(kind, is_track, legs, leg, line):
    """Mirror of `ActiveNavigator.turnThroughTrackPoint`."""
    if kind not in ("arrive", "arriveLeft", "arriveRight"):
        return None
    if not is_track or leg + 1 >= len(legs) or line is None or len(legs[leg + 1]) < 2:
        return None
    return turn(line, legs[leg + 1])


START = (50.0, 14.0)
CORNER = offset(*START, 0, 500)


@pytest.mark.parametrize("bearing, expected", [
    (90, "right"), (270, "left"), (0, "straight"), (20, "slightRight"), (225, "sharpLeft")])
def test_a_track_point_shows_the_turn_the_rider_makes(bearing, expected):
    legs = [[START, CORNER], [CORNER, offset(*CORNER, bearing, 500)]]
    assert turn_through_track_point("arrive", True, legs, 0, legs[0]) == expected
    assert turn_through_track_point("arriveRight", True, legs, 0, legs[0]) == expected


def test_real_arrivals_and_real_turns_stand():
    legs = [[START, CORNER], [CORNER, offset(*CORNER, 90, 500)]]
    assert turn_through_track_point("arrive", True, legs, 1, legs[1]) is None    # the end of the track
    assert turn_through_track_point("arrive", False, legs, 0, legs[0]) is None   # a stop the rider chose
    assert turn_through_track_point("left", True, legs, 0, legs[0]) is None
    assert turn_through_track_point("arrive", True, [legs[0], []], 0, legs[0]) is None   # next leg unrouted


def test_the_swift_track_point_rule_is_wired_into_every_google_update():
    rule = decl_body(NAVIGATOR, "static func turnThroughTrackPoint(")
    assert "case .arrive?, .arriveLeft?, .arriveRight?: break" in rule
    assert "plan.isTrack, plan.legs.indices.contains(leg + 1)" in rule
    assert "previousStepPolyline: line" in rule
    upd = decl_body(NAVIGATOR, "func googleUpdate(")
    # The kept step and the new one, the current turn and the one after it.
    assert "kept.maneuver = turn ?? maneuver" in upd and "maneuver: turn ?? maneuver" in upd
    assert "kept.lookahead = nextTurn ?? lookahead" in upd and "lookahead: nextTurn ?? lookahead" in upd
    # Without a node the turn would be neither spoken nor drawn.
    assert "node: turn != nil ? activeRouteCoordsCache.last" in upd
    assert "lookaheadNode: nextTurn != nil ? activeRouteCoordsCache.last" in upd
