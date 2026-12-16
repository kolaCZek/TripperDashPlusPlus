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
    assert body.index("let provider = MapProvider.current") < body.index("for i in dirty")
    nav = _src("Navigation", "ActiveNavigator.swift")
    adv = decl_body(nav, "private func advanceToNextLeg(")
    assert "endGoogleGuidance()" in adv[adv.index("guard let route = leg.selected?.route"):]


def test_allowance_of_an_earlier_period_is_not_spent():
    pro = _src("App", "Pro.swift")
    assert "period == Self.periodKey(.now, weekly: plan?.weekly ?? false) ? spent : 0" in pro
    assert "var exhausted: Bool { spentNow >=" in pro


def test_a_failed_google_route_retries_without_the_token_then_tells_the_rider():
    g = _src("Navigation", "GoogleGuidance.swift")
    body = decl_body(g, "private func routeSet(")
    assert "routeToken: nil, twoWheeler: p.twoWheeler, isRetry: true" in body
    assert "fail(" in body
    nav = decl_body(g, "func navigatorDidChangeRoute(")
    assert nav.index("guard let path") < nav.index("self.awaitingFirstRoute = false")


def test_maps_picker_shows_the_riders_choice_not_the_engine_in_use():
    s = _src("UI", "StreamingView.swift")
    assert "get: { shownMaps }" in s
    assert "Settings → Map." not in _src("App", "GoogleMaps.swift")
