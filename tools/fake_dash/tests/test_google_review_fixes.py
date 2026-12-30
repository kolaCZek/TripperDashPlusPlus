"""#316 review fixes (PR #320), pinned in the source: the Swift side has no
host-side compiler, CI runs the behaviour tests."""
from pathlib import Path

from tests.swift_source import decl_body, strip_comments

APP = Path(__file__).resolve().parents[3] / "TripperDashPP"


def _src(*p: str) -> str:
    return strip_comments((APP.joinpath(*p)).read_text("utf-8"))


def test_google_nodes_are_fixed_per_step_so_the_voice_token_holds():
    nav = _src("Navigation", "ActiveNavigator.swift")
    upd = decl_body(nav, "func googleUpdate(")
    assert "keepingNodes(number: stepNumber, epoch: googleRouteEpoch)" in upd
    assert upd.index("keepingNodes") < upd.index("Self.point(along: ahead")
    assert "googleRouteEpoch += 1" in decl_body(nav, "func googleRouteChanged(")
    assert "stepNumber: step?.stepNumber" in _src("Navigation", "GoogleGuidance.swift")


def test_google_reroute_syncs_the_plan_before_the_hook():
    body = decl_body(_src("Navigation", "ActiveNavigator.swift"), "func googleRouteChanged(")
    assert body.index("plan.replaceLegRoute(legIndex: currentLegIndex, coordinates: coords)") \
        < body.index("await onActiveRouteChanged?(line)")


def test_a_plan_is_computed_on_one_engine_and_an_apple_leg_ends_the_sdk_session():
    routing = _src("Navigation", "RoutingService.swift")
    body = decl_body(routing, "func recompute(_ plan: PlannedRoute,")
    assert body.index("let provider: MapProvider =") < body.index("in ids.enumerated()")
    nav = _src("Navigation", "ActiveNavigator.swift")
    adv = decl_body(nav, "private func advanceToNextLeg(")
    assert "endGoogleGuidance()" in adv[adv.index("guard let route = leg.selected?.route"):]


def test_allowance_of_an_earlier_period_is_not_spent():
    pro = _src("App", "Pro.swift")
    assert "private var spentNow: Double { period == currentKey ? spent : 0 }" in pro
    assert "var exhausted: Bool { spentNow >=" in pro


def test_a_failed_google_route_retries_without_the_token_then_goes_to_apple():
    # The rules themselves: test_google_dead_zone.py.
    g = _src("Navigation", "GoogleGuidance.swift")
    body = decl_body(g, "private func routeSet(")
    no_token = body[body.index("case .tryWithoutToken:"):body.index("case .useApple(")]
    assert no_token.index("pending?.token = nil") < no_token.index("request()")
    assert "goOnWithApple(\"Google has no route to" in body[body.index("case .useApple("):]
    nav = decl_body(g, "func navigatorDidChangeRoute(")
    assert nav.index("let path = navigator.currentRouteLeg?.path else { return }") < nav.index("self.awaitingFirstRoute = false")


def test_maps_picker_shows_the_riders_choice_not_the_engine_in_use():
    s = _src("UI", "StreamingView.swift")
    assert "get: { shownMaps }" in s
    assert "Settings → Map." not in _src("App", "GoogleMaps.swift")


def test_the_clock_cannot_reset_the_allowance():
    pro = _src("App", "Pro.swift")
    # Monthly: the period is Apple's signed purchase date, not the calendar.
    key = decl_body(pro, "static func key(")
    assert 'if plan == .monthly { return "S' in key and "anchor" in key
    # Yearly: calendar months, plus one cap for the whole signed year.
    assert "var yearSpentUp: Bool { plan == .yearly && yearSpentNow >= allowance * Self.yearlyMonths }" in pro
    assert "var exhausted: Bool { spentNow >= allowance || yearSpentUp }" in pro
    charge = decl_body(pro, "func charge(")
    assert 'account: Self.yearAccount' in charge
    assert "t.purchaseDate" in pro


def test_a_token_less_first_route_is_a_route_change():
    g = _src("Navigation", "GoogleGuidance.swift")
    assert "let first = self.awaitingFirstRoute && self.pending?.token != nil" in g


def test_editing_a_saved_route_never_spends_google_calls():
    d = _src("UI", "Navigation", "SavedRouteDetailView.swift")
    body = decl_body(d, "private func refreshRoadDistance(")
    assert "provider: .apple" in body


def test_every_google_rest_call_checks_the_allowance_first():
    # A ride on Google keeps its engine, so the gate has to sit in the one helper.
    req = decl_body(_src("App", "GoogleMaps.swift"), "static func request(")
    assert req.index("guard Pro.shared.googleAllowed else { throw GoogleAPIError.allowanceUsedUp }") \
        < req.index("URLSession.shared.data")


def test_a_retried_destination_and_place_details_are_counted_per_request():
    g = _src("Navigation", "GoogleGuidance.swift")
    assert "if !isRetry" not in g and "Pro.shared.charge(GoogleMaps.navigationDestinationCredits)" in g
    assert "return 50" in decl_body(_src("App", "GoogleMaps.swift"), "static func credits(")


def test_the_count_follows_the_apple_id_through_icloud_keychain():
    pro = _src("App", "Pro.swift")
    assert "kSecAttrSynchronizable as String: kSecAttrSynchronizableAny" in pro   # finds old unsynced items too
    assert "add[kSecAttrSynchronizable as String] = true" in pro


def test_google_caps_stop_lists_and_named_points_too():
    app = _src("App", "AppStatus.swift")
    assert "hardCap: google" in app and "GPXGeometry.evenlySample(selected, cap: RoutePoint.navigableCap)" in app
    assert "if hardCap { return evenlySample(named, cap: cap) }" in _src("Navigation", "GPXParser.swift")
    assert "hardCap: MapProvider.current == .google" in app    # shared Kurviger route
    from tests.gpx_geometry_mirror import Pt, reduce
    pts = [Pt(50 + i * 0.001, 14.0, f"p{i}") for i in range(50)]
    assert len(reduce(pts, 40)) == 50                  # Apple: names win while they can be planned
    out = reduce(pts, 10, hard_cap=True)               # Google: every leg is a request
    assert len(out) == 10 and out[0] is pts[0] and out[-1] is pts[-1]


def test_an_allowance_spent_mid_plan_moves_the_whole_plan_to_apple():
    body = decl_body(_src("Navigation", "RoutingService.swift"), "func recompute(_ plan: PlannedRoute,")
    c = body[body.index("catch let e as GoogleAPIError where e.handsOverToApple"):]
    assert "guard MapProvider.current == .apple else { throw e }" in c
    assert "dirtyLegIndices: plan.allLegIndices" in c


def test_a_synced_count_never_takes_the_count_back():
    pro = _src("App", "Pro.swift")
    load = decl_body(pro, "private func loadSpent(")
    assert "max(localSpent," in load and "max(yearSpent, localYear)" in load
    assert load.index("localSpent = spentNow") < load.index("period = key")   # read before the key moves
    write = decl_body(pro, "static func keychainWrite(")
    # the synced item is written first; the old unsynced one goes only after that succeeded
    assert write.index("SecItemAdd(") < write.index("SecItemDelete(")
    assert "if status == errSecSuccess" in write[write.index("SecItemAdd("):write.index("SecItemDelete(")]


def test_a_plan_never_keeps_a_leg_of_the_other_engine():
    body = decl_body(_src("Navigation", "RoutingService.swift"), "func recompute(_ plan: PlannedRoute,")
    assert "($0.google != nil) != (provider == .google)" in body
    assert body.index("plan.setOptions([], forLegIndex: i)") < body.index("let ids = dirty.map")
    assert "dirty = Array(plan.legs.indices)" in body


def test_the_used_up_allowance_reaches_the_rider_not_a_generic_error():
    app = _src("App", "AppStatus.swift")
    assert "catch let e as GoogleAPIError {\n                        missing = e.localizedDescription" in app   # fuel
    search = decl_body(_src("Navigation", "LocalSearchService.swift"), "func geocode(")
    assert "catch let e as GoogleAPIError where e.handsOverToApple" in search   # Siri falls back to Apple
    fall = search[search.index("catch let e as GoogleAPIError where e.handsOverToApple"):]
    assert "return" not in fall[:fall.index("} catch {")]                     # ... instead of answering nil


def test_a_route_cut_to_the_cap_tells_the_rider():
    app = _src("App", "AppStatus.swift")
    # saved route: stops, or a track's named points
    assert "plan.droppedStops = route.kind == .waypoints ? selected.count - navPoints.count" in app
    assert ": GPXGeometry.namedCount(selected) - GPXGeometry.namedCount(navPoints)" in app
    # shared route; Apple's cut of shaping points is no news
    assert "dropped = MapProvider.current == .google ? located.count - kept.count" in app
    assert ": GPXGeometry.namedCount(located) - GPXGeometry.namedCount(kept)" in app
    assert "droppedStops: dropped" in app and "plan.droppedStops = droppedStops" in app
    picker = _src("UI", "MapPickerView.swift")
    assert "Self.leftOutNote(dropped: plan.droppedStops, missing: plan.missingStops)" in picker and "were left out" in picker


def test_start_routes_google_legs_again_on_apple_and_then_starts():
    start = decl_body(_src("UI", "MapPickerView.swift"), "private func startNavigation(")
    assert "MapProvider.current == .apple, plan.legs.contains(where: { $0.selected?.google != nil })" in start
    # the flag of an auto-start is spent before this runs: it must start itself after the re-route
    assert "if status.plannedRoute === plan, plan.isComputed { pendingAutoStart = true; tryAutoStartNavigation() }\n            }\n            return" in start
    assert start.index("recomputeDirtyLegs(plan.allLegIndices") < start.index("bikeLink.connect()")


def test_auto_start_waits_for_a_running_recompute():
    # Cleared before startNavigation, whose re-route guard would swallow it mid-recompute.
    picker = _src("UI", "MapPickerView.swift")
    auto = decl_body(picker, "private func tryAutoStartNavigation(")
    assert auto.index("status.recomputingLegs.isEmpty else { return }") < auto.index("pendingAutoStart = false")
    assert "status.plannedRoute?.isReady(for: status.navigationStore.routePreferences) == true && status.recomputingLegs.isEmpty" \
        in decl_body(picker, "private var autoStartRouteReady")
    retry = picker.split(".onChange(of: autoStartRouteReady) { _, _ in", 1)[1]
    assert retry.lstrip().startswith("tryAutoStartNavigation()")


def test_a_plan_with_apple_legs_stays_on_apple_when_google_is_current():
    rs = _src("Navigation", "RoutingService.swift")
    assert "$0.selected.map { $0.google == nil } ?? false" in rs and "? .apple : MapProvider.current" in rs


def test_a_line_away_from_the_rider_is_read_from_the_sdk_again():
    # When: GoogleLineCheckTests. A reroute's turns were right while the drawn
    # line was not where the rider went.
    nav = _src("Navigation", "ActiveNavigator.swift")
    ingest = decl_body(nav, "func ingest(fix: Fix)")
    assert "googleLineCheck.isDue(meters: near.distanceMeters, rerouting: isRerouting," in ingest
    # Installed in the same turn of the main actor: a leg change can't come between.
    assert ingest.index("googleLineCheck.isDue(") < ingest.index("let coords = googleGuidance?.readLineAgain(") \
        < ingest.index("await googleRouteChanged(coords, isReroute: true)")
    changed = decl_body(nav, "func googleRouteChanged(")
    assert "lastSegmentIndex = near?.segmentIndex ?? 0" in changed   # not its start: it can lie behind the rider
    assert "googleLineCheck = GoogleLineCheck()" in decl_body(nav, "private func seedGoogle(")
    again = decl_body(_src("Navigation", "GoogleGuidance.swift"), "func readLineAgain(")
    assert "guard isGuiding, isAnswered, !isPaused" in again
    assert "return isTaken ? coords : nil" in again
    assert "setDestinations" not in again   # a new request would be charged


def test_the_arrival_log_has_no_coordinates():
    # The SDK's waypoint title was "lat, lng" of the destination in a field log.
    arrived = decl_body(_src("Navigation", "GoogleGuidance.swift"), "didArriveAt waypoint: GMSNavigationWaypoint)")
    assert "log.info(" in arrived and "waypoint." not in arrived
