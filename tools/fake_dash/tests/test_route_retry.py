"""
The planner's dead end: closing Route preferences asked for every leg again,
changed or not, which can run a long plan into Apple's request limit; then the
button said "Calculating route..." for ever with nothing running, and the old
routes could be started under the new preferences.

Wiring only; `RouteRetryTests` runs `RoutingService.recompute` itself.
"""

from __future__ import annotations

from pathlib import Path

from tests.swift_source import decl_body, strip_comments

APP = Path(__file__).resolve().parents[3] / "TripperDashPP"


def _src(rel: str) -> str:
    return strip_comments((APP / rel).read_text(encoding="utf-8"))


def test_recompute_empties_the_old_routes_and_stops_at_the_limit():
    rec = decl_body(_src("Navigation/RoutingService.swift"), "func recompute(_ plan")
    assert "plan.preferences == preferences && (isStillLive?() ?? true)" in rec
    changed = rec.index("if plan.preferences != preferences {")
    assert rec.index("let onApple = plan.staysOnApple ||") < changed < rec.index("let ids = dirty.map")
    block = rec[changed:rec.index("let otherEngine")]
    assert block.index("plan.staysOnApple = onApple") < block.index("plan.setOptions([], forLegIndex: i)") \
        < block.index("dirty = Array(plan.legs.indices)") < block.index("plan.preferences = preferences")
    limit = rec[rec.index("where e.code == .loadingThrottled {"):rec.index("catch let e as GoogleAPIError")]
    assert "failed += ids[n...]" in limit and "throttled = true" in limit and "break" in limit
    assert rec.index("throw RoutingError.throttled") < rec.index("throw RoutingError.onlyRoadsClosedToMotorcycles")
    # A superseded run must not start the plan over with its old preferences.
    over = rec[rec.index("where e.handsOverToApple {"):]
    assert over.index("guard stillLive() else { return }") < over.index("try await recompute(plan")
    assert "is limiting route requests" in decl_body(_src("Navigation/RoutingService.swift"), "enum RoutingError")


def test_the_planner_asks_again_only_when_needed():
    app = _src("App/AppStatus.swift")
    closed = decl_body(app, "func routePreferencesClosed(")
    assert closed.index("asked != navigationStore.routePreferences else { return }") < closed.index("recomputeDirtyLegs(")
    needs = decl_body(app, "var planNeedsRetry: Bool")
    assert "recomputingLegs.isEmpty && !plan.isReady(for: navigationStore.routePreferences)" in needs
    retry = decl_body(app, "func retryMissingRoutes(")
    assert "guard planNeedsRetry" in retry and "!plan.legs[$0].isComputed" in retry
    dirty = decl_body(app, "func recomputeDirtyLegs(")
    assert dirty.index("recomputes[run] = dirty") < dirty.index("defer { recomputes[run] = nil }")
    assert "guard plannedRoute === plan, plan.preferences == preferences else { return }\n            planError = nil" in dirty
    assert "recomputes = [:]" in decl_body(app, "func cancelPlanning(")

    picker = _src("UI/MapPickerView.swift")
    assert "isPresented: $showRoutePreferences, onDismiss: { status.routePreferencesClosed() })" in picker
    ready = "isReady(for: status.navigationStore.routePreferences)"
    for start in ("private var autoStartRouteReady", "private func tryAutoStartNavigation(",
                  "private func startNavigation(", "private var startPlanButton"):
        assert ready in decl_body(picker, start), start
    button = decl_body(picker, "private var startPlanButton")
    assert button.index("if status.planNeedsRetry {") < button.index('"Calculating route…"')
    assert "status.retryMissingRoutes()" in decl_body(picker, "private var retryRoutesButton")
    # Also before connecting: "Connect & start" alone would wait for a route nobody asks for.
    bar = decl_body(picker, "private var controlButton")
    idle = bar[bar.index("case (.picking, .idle), (.picking, .error):"):]
    assert idle.index("if status.planNeedsRetry { retryRoutesButton }") < idle.index("connectControl")


def test_the_limit_is_named_mid_ride_too():
    app = _src("App/AppStatus.swift")
    redirect = decl_body(app, "private func navigateFromShortcut(_ plan: PlannedRoute")
    assert redirect.count("Self.routeFailure(error, dest)") == 2       # navigating, free ride
    # Edit route shows any LocalizedError's own words.
    sheet = decl_body(_src("UI/Navigation/EditRouteSheet.swift"), "private func apply(")
    assert "(error as? LocalizedError)?.errorDescription" in sheet
    assert 'errorText = reason + " Your current route is unchanged."' in sheet
