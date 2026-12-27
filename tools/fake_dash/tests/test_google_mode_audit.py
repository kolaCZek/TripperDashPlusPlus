"""Google mode, second audit: the rider's avoid settings reach the Navigation
SDK, toll data is asked for when it is needed, one bad stop doesn't end
two-wheeler routing, a cold launch waits for Google, and a track's via point is
a turn. Wiring only; the rules run in TripperDashPPTests/GoogleMapsTests.swift
(GoogleModeAuditTests)."""
import re
from pathlib import Path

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


# --- Requests to the Routes API ----------------------------------------------

def test_toll_data_is_asked_for_only_when_avoiding_tolls():
    body = decl_body(ROUTES, "static func body(")
    assert 'if preferences.avoidTolls { body["extraComputations"] = ["TOLLS"] }' in body
    assert body.count("extraComputations") == 1
    request = decl_body(ROUTES, "private static func request(")
    assert "json: body(from: origin, to: destination, preferences: preferences, mode: mode)" in request
    assert "routes.travelAdvisory.tollInfo" in request


def test_a_leg_with_no_route_at_all_says_nothing_about_two_wheelers():
    c = decl_body(ROUTES, "static func compute(")
    assert "if asked, !car.isEmpty { coverage.foundCarOnly(from: origin) }" in c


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

def test_the_wait_for_google_ends():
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

def test_the_track_point_rule_is_wired_into_every_google_update():
    upd = decl_body(NAVIGATOR, "func googleUpdate(")
    # The kept step and the new one, the current turn and the one after it.
    assert "kept.maneuver = turn ?? maneuver" in upd and "maneuver: turn ?? maneuver" in upd
    assert "kept.lookahead = nextTurn ?? lookahead" in upd and "lookahead: nextTurn ?? lookahead" in upd
    # Without a node the turn would be neither spoken nor drawn.
    assert "node: turn != nil ? activeRouteCoordsCache.last" in upd
    assert "lookaheadNode: nextTurn != nil ? activeRouteCoordsCache.last" in upd
