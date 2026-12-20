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


def test_planning_and_search_fall_back_to_apple_on_a_refusal():
    search = _src("Navigation", "LocalSearchService.swift")
    auto = decl_body(search, "private func searchGoogle(")
    fb = auto[auto.index("catch GoogleAPIError.unavailable"):]
    assert fb.index("searchOSM(text)") < fb.index("} catch {")
    assert "catch GoogleAPIError.unavailable where MapProvider.current == .apple {}" in \
        decl_body(search, "static func nearestFuel(")


def test_a_refused_ride_goes_on_with_apple_not_a_line_without_turns():
    gg = decl_body(_src("Navigation", "GoogleGuidance.swift"), "private func routeSet(")
    refused = gg[:gg.index("Pro.shared.charge(")]
    assert "guard status != .quotaExceeded, status != .apiKeyNotAuthorized else {" in refused
    assert "GoogleMaps.pause()" in refused and "handOverToApple()" in refused
    assert "route(to:" not in refused                                    # no token-less retry on Google
    nav = decl_body(_src("Navigation", "ActiveNavigator.swift"), "func handOverToApple(")
    assert nav.index("endGoogleGuidance()") < nav.index("routingService.recompute(")   # Apple is the engine
    assert nav.index("guard self.plan === plan") < nav.index("replacePlan(apple)")
    assert "showNotice(" in nav[nav.index("replacePlan(apple)"):]
