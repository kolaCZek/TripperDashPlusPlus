"""Who keeps the GPS on, at which accuracy, and for how long.

Background location is the app's only wakelock, so a location slot that is
missing suspends the app and one that leaks drains the battery. Four defects
of the 2026-12 audit shared that cause:

1. "Connect & start navigation", then the phone into the pocket: nothing held
   the app awake until `.connected`, so iOS suspended it mid-handshake. Now a
   hand connect holds it, for `connectHoldSeconds` at most.
2. The picker took its slot in the planner too but only the browsing map
   released it: full-power GPS through the ride and on after it.
3. With the dash link down the only slot left was the 100 m / 50 m wakelock
   one, while the phone kept navigating on it.
4. The trip computer stopped with the stream, though the ride went on.

There is no Swift compiler here, so the conditions are read out of the Swift
source and EVALUATED for each state (`swift_lets`), not only searched for. The
Swift half is `LinkDropRideTests` in `RideStatsPersistenceTests.swift`.
"""

from __future__ import annotations

import re
from pathlib import Path

import pytest

from tests.swift_source import decl_body, strip_comments

APP = Path(__file__).resolve().parents[3] / "TripperDashPP"
STATUS = strip_comments((APP / "App/AppStatus.swift").read_text())
PICKER = strip_comments((APP / "UI/MapPickerView.swift").read_text())
SERVICE = strip_comments((APP / "RideStats/RideStatsService.swift").read_text())
LOCATION = strip_comments((APP / "App/LocationService.swift").read_text())
CONSTANTS = strip_comments((APP / "Tripper/K1GConstants.swift").read_text())


# ───────────────────── evaluating Swift conditions ─────────────────────


def to_python(expr: str) -> str:
    """A Swift boolean expression (or `c ? .a : .b`) as Python."""
    expr = " ".join(expr.split()).replace("status.", "").replace("bikeLink.", "").replace("Self.", "")
    ternary = re.fullmatch(r"(.+?) \? (\S+) : (\S+)", expr)
    if ternary:
        c, a, b = map(to_python, ternary.groups())
        return f"({a}) if ({c}) else ({b})"
    expr = re.sub(r"(?<![\w)])\.(\w+)", r"'\1'", expr)      # .connected → 'connected'
    expr = re.sub(r"!(?!=)", " not ", expr)
    return expr.replace("&&", " and ").replace("||", " or ").replace("nil", "None").strip()


def swift_lets(body: str, env: dict) -> dict:
    """Run every `let x = …` of `body` (continuation lines included) on `env`."""
    env = dict(env)
    for m in re.finditer(r"^ *let (\w+)(?:: \w+)? = (.+(?:(?:\n *)+(?:&&|\|\|).+)*)", body, re.M):
        env[m[1]] = eval(to_python(m[2]), {}, env)   # noqa: S307 - our own source
    return env


KEEP_AWAKE = decl_body(STATUS, "private func applyKeepAwake(")
IDLE = dict(keepAwakeWhileStreaming=True, state="idle", demoMode=False, isStreaming=False,
            hasStreamingIntent=False, pendingRideRequest=None, pendingFollowTrack=None,
            handConnect=False, shortcutConnect=False, connectHoldExpired=False)


def held(**state) -> str | None:
    """The mode of AppStatus's slot in this state, None when it holds none."""
    env = swift_lets(KEEP_AWAKE, IDLE | state)
    return env["mode"] if env["shouldRun"] else None


# ───────────────────────── AppStatus's own slot ─────────────────────────


@pytest.mark.parametrize("state", ["connecting", "handshaking"])
def test_a_hand_connect_keeps_the_pocketed_phone_awake(state):
    assert held(state=state, handConnect=True) == "wakelock"


@pytest.mark.parametrize("state", ["connecting", "handshaking"])
def test_a_connect_that_never_ends_lets_go(state):
    assert held(state=state, handConnect=True, connectHoldExpired=True) is None
    # Follow track and a shortcut's connect hang on the same join dialog.
    assert held(state=state, handConnect=True, pendingFollowTrack="t", connectHoldExpired=True) is None
    assert held(state=state, shortcutConnect=True, pendingRideRequest="navigate", connectHoldExpired=True) is None


@pytest.mark.parametrize("state", ["idle", "error"])
def test_a_cancelled_or_failed_connect_lets_go(state):
    assert held(state=state, handConnect=True) is None


def test_a_hand_connect_hands_over_to_the_connected_dash():
    assert held(state="connected", handConnect=True) == "wakelock"
    assert held(state="connected") == "wakelock"


@pytest.mark.parametrize("state", ["connected", "reconnecting", "connecting", "handshaking"])
def test_a_ride_is_precise_whatever_the_link_does(state):
    assert held(state=state, hasStreamingIntent=True) == "mapping"


def test_a_ride_that_ended_is_not_precise_any_more():
    assert held(state="connected") == "wakelock"
    assert held(state="reconnecting") is None
    assert held(state="reconnecting", handConnect=True) is None
    assert held(state="error", hasStreamingIntent=True) is None      # gave up: bike parked


def test_demo_holds_only_for_a_ride():
    assert held(state="connected", demoMode=True) is None
    assert held(state="connected", demoMode=True, hasStreamingIntent=True, isStreaming=True) == "mapping"


def test_the_mode_changes_without_letting_go():
    # stop + start would end the updates, which a While Using app can't
    # start again with the phone locked.
    branch = KEEP_AWAKE[KEEP_AWAKE.index("if wakelockToken == nil"):KEEP_AWAKE.index("if let token = wakelockToken")]
    assert "locationService.setMode(mode, token: held)" in branch
    assert "locationService.stop(" not in branch
    body = decl_body(LOCATION, "func setMode(")
    assert "consumers[token] = mode" in body and "reconcile()" in body
    assert "removeValue" not in body and "stopUpdates" not in body


def _constant(name: str, src: str = CONSTANTS) -> float:
    return float(re.search(rf"static let {name}(?:: TimeInterval)? = ([\d.]+)", src)[1])


def test_the_hold_outlasts_the_slowest_connect_that_still_succeeds():
    tries = int(_constant("bootRaceMaxAttempts")) * 2          # a shortcut's
    one_try = 5 + 2 * _constant("handshakeStepTimeout")        # DHCP wait, steps 1 and 3
    slowest = 15 + tries * one_try + (tries - 1) * _constant("bootRaceRetryInterval")
    limit = _constant("connectHoldSeconds", STATUS)
    assert slowest < limit <= 300


def test_the_hold_is_armed_expires_and_is_dropped_with_the_connect():
    connect = decl_body(STATUS, "func connect(to bike: SavedBike")
    assert connect.index("handConnect = !fromShortcut") < connect.index("if !rejoin { limitConnectHold() }") \
        < connect.index("joinTask = Task")
    limit = decl_body(STATUS, "private func limitConnectHold(")
    order = ["endConnectHold()", "Task.sleep(for: .seconds(Self.connectHoldSeconds))",
             "guard !Task.isCancelled", "self.connectHoldExpired = true", "self.applyKeepAwake()"]
    at = [limit.index(t) for t in order]
    assert at == sorted(at)
    end = decl_body(STATUS, "private func endConnectHold(")
    assert "connectHoldTask?.cancel()" in end and "connectHoldExpired = false" in end
    # .idle / .error and .connected.
    assert decl_body(STATUS, "private func observeBikeLink(").count("self.endConnectHold()") == 2


# ───────────────────────── the picker's slot ─────────────────────────


def picker_wants(phase: str, mode: str, state: str, ride: bool) -> bool:
    decl = decl_body(PICKER, "private var wantsPickerLocation: Bool", include_signature=False)
    return eval(to_python(decl.strip("{} \n")), {},   # noqa: S307
                dict(scenePhase=phase, mode=mode, state=state, hasStreamingIntent=ride))


STATES = ["idle", "connecting", "handshaking", "connected", "reconnecting", "error"]


@pytest.mark.parametrize("phase", ["active", "inactive", "background"])
@pytest.mark.parametrize("mode", ["picking", "transitioning", "navigating", "freeRiding"])
def test_the_picker_slot_lives_as_long_as_the_picker_is_on_screen(phase, mode):
    for state in STATES:
        ride = mode in ("navigating", "freeRiding")
        gave_up = ride and state not in ("connected", "reconnecting")
        assert picker_wants(phase, mode, state, ride) is (phase == "active" and (mode == "picking" or gave_up)), state


@pytest.mark.parametrize("state", STATES)
def test_an_open_app_navigates_on_precise_gps_whatever_the_link_does(state):
    """Also after the reconnect gave up: the ride is still on, AppStatus's
    slot is gone (rightly: the phone may be in a pocket at home), and without
    one of its own the open app got no fixes at all."""
    ride = dict(state=state, hasStreamingIntent=True)
    for expired in (False, True):
        own = held(**ride, connectHoldExpired=expired)
        assert own == "mapping" or picker_wants("active", "navigating", state, True)
        # In the background nothing changes: only AppStatus's slot counts.
        assert not picker_wants("background", "navigating", state, True)


def test_the_picker_slot_has_one_owner():
    owner = decl_body(PICKER, "private func updatePickerLocation(")
    assert ".start(mode: .mapping)" in owner and ".stop(token: token)" in owner
    rest = PICKER.replace(owner, "")
    assert "locationService.start(" not in rest and "locationService.stop(" not in rest
    assert re.findall(r"locationToken\b.*", rest) == ["locationToken: UUID?"]
    # `initial`: the app can open on the picker with the scene already active.
    assert ".onChange(of: wantsPickerLocation, initial: true) { _, want in updatePickerLocation(want) }" in PICKER


# ───────────────── the trip computer across a link drop ─────────────────

RIDING = 3.0     # Fix.courseMinSpeed
PARKED_AFTER = 600


class WithoutDash:
    """Mirror of RideWithoutDash: what counts as the ride with the link down."""

    def __init__(self, drop):
        self.last = drop

    def counts(self, t, speed):
        if speed < RIDING or t - self.last > PARKED_AFTER:
            return False
        self.last = max(self.last, t)
        return True


class Trip:
    """Mirror of RideStatsService + the AppStatus wiring, fixes as (t, speed)."""

    def __init__(self):
        self.running, self.without_dash, self.now = False, None, 0
        self.intent = self.streaming = False
        self.fixes: list[int] = []
        self.history: dict[int, list[int]] = {}

    # AppStatus
    def ride_on(self):
        self.intent = True
        self.stream_up()

    def stream_up(self):                    # startStreaming → begin()
        self.streaming, self.without_dash, self.running = True, None, True

    def stream_down(self):                  # stopStreaming → endOrHoldRideStats()
        self.streaming = False
        if self.intent:
            if self.running and self.without_dash is None:      # linkDropped()
                self.without_dash = WithoutDash(self.now)
        else:
            self.end()

    def ride_off(self):                     # observeStreamingIntent
        self.intent = False
        if self.streaming:
            self.stream_down()
        elif self.running:
            self.end()

    def give_up(self):                      # .error → reset()
        self._record()
        self.fixes, self.running = [], False

    # RideStatsService
    def end(self):
        self.running = False
        self._record()

    def _record(self):
        if self.fixes:
            self.history[self.fixes[0]] = list(self.fixes)

    def fix(self, t, speed=15.0):
        self.now = t
        if self.running and (self.without_dash is None or self.without_dash.counts(t, speed)):
            self.fixes.append(t)


def test_a_ride_records_through_a_drop_and_is_one_ride():
    trip = Trip()
    trip.ride_on()
    for t in range(60):
        if t == 20:
            trip.stream_down()
        if t == 40:
            trip.stream_up()
        trip.fix(t)
    trip.ride_off()
    trip.fix(60)
    assert trip.history == {0: list(range(60))}          # none lost, none twice


def test_stop_with_the_link_down_ends_the_trip():
    trip = Trip()
    trip.ride_on()
    trip.fix(0)
    trip.stream_down()
    trip.fix(1)
    trip.ride_off()
    trip.fix(2)
    assert trip.history == {0: [0, 1]}


def test_walking_away_from_the_parked_bike_is_not_the_ride():
    trip = Trip()
    trip.ride_on()
    trip.fix(0)
    trip.stream_down()                                    # ignition off
    for t in range(1, 1800):
        trip.fix(t, speed=1.4)
    trip.give_up()
    assert trip.history == {0: [0]}


def test_a_car_home_from_the_parked_bike_is_not_the_ride():
    trip = Trip()
    trip.ride_on()
    for t in range(60):
        trip.fix(t)
    trip.stream_down()                                    # ignition off
    for t in range(60, 760):
        trip.fix(t, speed=1.4)
    for t in range(760, 2000):                            # and then a car, for 20 minutes
        trip.fix(t, speed=25.0)
    trip.give_up()
    assert trip.history == {0: list(range(60))}


def test_a_coffee_stop_goes_on_with_the_dash():
    trip = Trip()
    trip.ride_on()
    trip.fix(0)
    trip.stream_down()
    for t in range(1, 1500):
        trip.fix(t, speed=0.0)
    trip.stream_up()                                      # ignition on, reconnected
    for t in range(1500, 1510):
        trip.fix(t)
    trip.ride_off()
    assert trip.history == {0: [0, *range(1500, 1510)]}


def test_a_dead_dash_records_on_through_short_stops():
    trip = Trip()
    trip.ride_on()
    trip.fix(0)
    trip.stream_down()
    ridden = [t for t in range(1, 7200) if t % 900 < 400]   # 500 s stops, for two hours
    for t in range(1, 7200):
        trip.fix(t, speed=15.0 if t % 900 < 400 else 0.0)
    trip.ride_off()
    assert trip.history == {0: [0, *ridden]}


def test_swift_parked_rule_matches_the_mirror():
    rule = decl_body(LOCATION, "struct RideWithoutDash")
    assert f"static let parkedAfter: TimeInterval = {PARKED_AFTER}\n" in rule
    assert "init(since drop: Date) { lastRiding = drop }" in rule
    counts = decl_body(rule, "mutating func counts(")
    assert counts.index("guard fix.isRiding, fix.timestamp.timeIntervalSince(lastRiding) <= Self.parkedAfter "
                        "else { return false }") < counts.index("lastRiding = max(lastRiding, fix.timestamp)")
    # One rule, two owners.
    assert "RideWithoutDash(" in SERVICE and "RideWithoutDash(" in STATUS


def test_swift_trip_wiring_matches_the_mirror():
    assert "if hasStreamingIntent { rideStats.linkDropped() } else { rideStats.end() }" \
        in decl_body(STATUS, "private func endOrHoldRideStats(")
    stop = decl_body(STATUS, "func stopStreaming(")
    assert stop.count("endOrHoldRideStats()") == 2 and "rideStats.end()" not in stop   # demo + real
    obs = decl_body(STATUS, "private func observeStreamingIntent(")
    ended = decl_body(obs, "if !self.hasStreamingIntent, !self.isStreaming, self.rideStats.state == .running")
    assert "self.rideStats.end()" in ended
    begin = decl_body(SERVICE, "func begin(")
    assert begin.index("withoutDash = nil") < begin.index("guard state != .running else { return }")
    assert "guard state == .running, withoutDash?.counts(fix) ?? true else { return }" \
        in decl_body(SERVICE, "private func ingest(")
    dropped = decl_body(SERVICE, "func linkDropped(")
    assert "if withoutDash == nil { withoutDash = RideWithoutDash(since: drop) }" in dropped and "state = " not in dropped and "sub = nil" not in dropped


def test_every_stop_clears_the_intent_before_the_stream():
    # Else `endOrHoldRideStats` takes a stop for a link drop.
    free = decl_body(STATUS, "func stopFreeRide(")
    assert free.index("isFreeRiding = false") < free.index("stopStreaming()")
    nav = decl_body(PICKER, "private func stopNavigation(")
    assert nav.index("status.activeNavigator.stop()") < nav.index("status.stopStreaming()")
    assert PICKER.count("status.stopStreaming()") == 1


# ─────────────── the reconnect budget while the bike rides on ───────────────


def gave_up_at(fixes: list[tuple[float, float]], until: float) -> float | None:
    """Mirror of `keepReconnectingWhileRiding` on a drop at t = 0."""
    budget = _constant("reconnectMaxDuration")
    deadline, renewed, ride = budget, float("-inf"), WithoutDash(0)
    for t, speed in fixes:
        if t >= deadline:
            return deadline
        if ride.counts(t, speed) and t - renewed >= 60:
            renewed, deadline = t, t + budget
    return deadline if deadline <= until else None


def test_the_reconnect_never_gives_up_on_the_road():
    two_hours = [(t, 20.0) for t in range(7200)]
    assert gave_up_at(two_hours, until=7200) is None


def test_a_parked_bike_still_ends_the_ride():
    parked = [(t, 20.0 if t < 600 else 1.4) for t in range(3600)]
    end = gave_up_at(parked, until=3600)
    assert end is not None and 540 + 1800 <= end <= 600 + 1800


def test_a_car_does_not_keep_a_parked_bike_reconnecting():
    # Parked at 10 min, driven away from at 25 min, for longer than the budget.
    fixes = [(t, 20.0 if t < 600 or t >= 1500 else 1.4) for t in range(7200)]
    end = gave_up_at(fixes, until=7200)
    assert end is not None and 540 + 1800 <= end <= 600 + 1800


def test_swift_budget_wiring_matches_the_mirror():
    body = decl_body(STATUS, "private func keepReconnectingWhileRiding(")
    order = ["guard bikeLink.state == .reconnecting, hasStreamingIntent else { return }",
             "rideWithoutDash ?? RideWithoutDash(since: Date(timeIntervalSinceNow: -(bikeLink.secondsSinceDrop ?? 0)))",
             "let counts = ride.counts(fix)", "rideWithoutDash = ride",
             "guard counts, fix.timestamp.timeIntervalSince(budgetRenewedAt) >= 60 else { return }",
             "bikeLink.renewReconnectBudget()"]
    at = [body.index(step) for step in order]
    assert at == sorted(at)
    # Dropped when the dash is back and when the link has given up.
    assert decl_body(STATUS, "private func observeBikeLink(").count("self.rideWithoutDash = nil") == 2
    # Navigation and free ride each have their own fix feed.
    assert "keepReconnectingWhileRiding(fix)" in decl_body(STATUS, "func navigatorIngest(")
    assert "keepReconnectingWhileRiding(fix)" in decl_body(STATUS, "private func installFreeRideContent(")
    assert f"static let courseMinSpeed: CLLocationSpeed = {RIDING:g}\n" in LOCATION
    assert "speed >= Self.courseMinSpeed" in decl_body(LOCATION, "var isRiding: Bool")
