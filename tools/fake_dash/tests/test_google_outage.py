"""When Google itself refuses (a quota in the Cloud project, billing off, the
key refused), Apple takes over for a while instead of the app failing."""
from pathlib import Path

from tests.swift_source import decl_body, strip_comments

APP = Path(__file__).resolve().parents[3] / "TripperDashPP"


def _src(*p: str) -> str:
    return strip_comments((APP.joinpath(*p)).read_text("utf-8"))


def test_a_refused_rest_call_pauses_google_and_the_gate_reads_it():
    g = _src("App", "GoogleMaps.swift")
    req = decl_body(g, "static func request(")
    refuse = "guard code != 429, code != 403 else { pause(); throw GoogleAPIError.unavailable }"
    assert refuse in req
    assert req.index(refuse) < req.index("Pro.shared.charge(")           # a refusal isn't counted
    assert req.index("guard !paused else { throw GoogleAPIError.unavailable }") < req.index("URLSession.shared.data")
    gate = decl_body(g, "static var current: MapProvider")
    assert "&& !GoogleMaps.paused" in gate
    assert gate.index("nav.isGoogleGuided") < gate.index("GoogleMaps.paused")   # a ride on Google keeps it
    assert "case .unavailable, .allowanceUsedUp: true" in g
    # Geocoding refuses with a 200: read before it is counted
    body = req[req.index('["OVER_QUERY_LIMIT", "OVER_DAILY_LIMIT", "REQUEST_DENIED"].contains(s)'):]
    assert body.index("pause()") < body.index("Pro.shared.charge(")


def test_planning_and_search_fall_back_to_apple_on_a_refusal():
    search = _src("Navigation", "LocalSearchService.swift")
    auto = decl_body(search, "private func searchGoogle(")
    fb = auto[auto.index("catch GoogleAPIError.unavailable"):]
    fb = fb[:fb.index("} catch {")]
    assert "completer.queryFragment = text" in fb and "searchOSM(text)" in fb and "lastError = nil" in fb
    assert "catch let e as GoogleAPIError where e.handsOverToApple && MapProvider.current == .apple {}" in \
        decl_body(search, "static func nearestFuel(")
    pick = decl_body(search, "func resolve(_ suggestion: PlaceSuggestion)")
    refused = pick[pick.index("catch GoogleAPIError.unavailable"):]
    assert refused.index("applyGoogle([])") < refused.index("applyQuery()") < refused.index("throw")


def test_a_refused_ride_goes_on_with_apple_not_a_line_without_turns():
    src = _src("Navigation", "GoogleGuidance.swift")
    gg = decl_body(src, "private func routeSet(")
    refused = gg[gg.index("if googleRefused {"):]
    refused = refused[:refused.index("} else {")]
    assert "GoogleMaps.pause()" in refused and "goOnWithApple(nil)" in refused
    assert "request()" not in refused                                    # no token-less retry on Google
    assert "handOverToApple()" in decl_body(src, "private func goOnWithApple(")
    # counted once, in the SDK's completion before the weak self, never for a refusal
    charge = "Pro.shared.charge(GoogleMaps.navigationDestinationCredits)"
    assert src.count(charge) == 1 and charge not in gg
    route = decl_body(src, "private func request()")
    done = route[route.index("let done = {"):route.index("self?.routeSet(")]
    assert done.index("if GoogleRouteAnswer.isCharged(") < done.index(charge)
    an = _src("Navigation", "ActiveNavigator.swift")
    nav = decl_body(an, "func handOverToApple(")
    ask = nav.index("await AppStatus.shared.routingService.routeMissingLegsOnApple(")
    assert nav.index("endGoogleGuidance()") < ask                        # Apple is the engine
    # a skip during the request may have started Google again: then the Apple plan must not land
    live = nav[nav.index("let isLive:"):nav.index("while isLive() {")]
    for c in ("self.isNavigating", "!self.hasArrived", "self.plan === plan",
              "self.currentLegIndex == leg", "!self.isGoogleGuided"):
        assert c in live, c
    assert nav.index("let leg = currentLegIndex") < ask
    assert ask < nav.index("guard isLive() else { return }") < nav.index("replacePlan(apple)")
    assert "showNotice(" in nav[nav.index("replacePlan(apple)"):]
    # a Google "rerouting" left set would make replacePlan refuse the Apple plan
    assert nav.index("isRerouting = false") < nav.index("replacePlan(apple)")
    rp = decl_body(an, "func replacePlan(")
    apple = rp[rp.index("if let route = option.route {"):rp.index("} else if let google = option.google {")]
    assert apple.index("endGoogleGuidance()") < apple.index("seed(route:")


def test_a_refused_reverse_geocode_names_the_place_on_apple():
    picker = decl_body(_src("UI", "MapPickerView.swift"), "private static func placeName(")
    assert "if google != nil || !GoogleMaps.paused { return google }" in picker
    assert picker.index("GoogleMaps.paused") < picker.index("CLGeocoder()")
    save = decl_body(_src("App", "AppStatus.swift"), "func draftPlanSave(")
    assert "} else if MapProvider.current == .google, !GoogleMaps.paused {" in save
    assert save.index("!GoogleMaps.paused") < save.index("CLGeocoder()")
