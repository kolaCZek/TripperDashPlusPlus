"""
The planner's dead end: closing Route preferences asked for every leg again,
changed or not, which can run a long plan into Apple's request limit; then the
button said "Calculating route..." for ever with nothing running, and the old
routes could be started under the new preferences.

`Status` mirrors `AppStatus.recomputeDirtyLegs` / `routePreferencesClosed` /
`retryMissingRoutes`, `recompute` mirrors `RoutingService.recompute` with the
network as a generator, so that recomputes can overlap.
"""

from __future__ import annotations

from pathlib import Path

from tests.swift_source import decl_body, strip_comments

APP = Path(__file__).resolve().parents[3] / "TripperDashPP"


def _src(rel: str) -> str:
    return strip_comments((APP / rel).read_text(encoding="utf-8"))


class Plan:
    def __init__(self, legs):
        self.legs = [None] * legs           # None or (engine, preferences asked with)
        self.preferences, self.stays_on_apple = None, False

    @property
    def computed(self):
        return None not in self.legs

    def ready(self, preferences):
        return self.computed and self.preferences in (None, preferences)


def recompute(plan, dirty, preferences, engine):
    """Yields (leg, engine) per request; send the answer: "ok", "none" (no
    route) or "throttled". Returns the error."""
    on_apple = plan.stays_on_apple or any(leg and leg[0] == "apple" for leg in plan.legs)
    provider = "apple" if on_apple else engine
    dirty = sorted(dirty)
    if plan.preferences != preferences:
        if plan.preferences is not None:
            plan.stays_on_apple = on_apple
            plan.legs = [None] * len(plan.legs)
            dirty = list(range(len(plan.legs)))
        plan.preferences = preferences
    if any(leg and leg[0] != provider for leg in plan.legs):
        plan.legs = [None if leg and leg[0] != provider else leg for leg in plan.legs]
        dirty = list(range(len(plan.legs)))
    failed, throttled = [], False
    for n, i in enumerate(dirty):
        if plan.preferences != preferences:
            return None
        answer = yield i, provider
        if answer == "throttled":
            failed, throttled = failed + dirty[n:], True
            break
        if plan.preferences != preferences:
            return None
        if answer == "none":
            failed.append(i)
        else:
            plan.legs[i] = (provider, preferences)
    if plan.preferences != preferences:
        return None
    return "throttled" if throttled else failed or None


class Status:
    def __init__(self, legs, engine="apple"):
        self.plan, self.engine, self.preferences = Plan(legs), engine, "any"
        self.runs, self.error, self.requests = {}, None, []
        self.armed = self.started = False

    # -- the app --

    def begin(self, dirty):
        run = Run(self, dirty)
        self.runs[run] = set(dirty)
        return run

    @property
    def recomputing(self):
        return set().union(*self.runs.values())

    @property
    def needs_retry(self):
        return self.plan.preferences is not None and not self.recomputing and not self.plan.ready(self.preferences)

    @property
    def button(self):
        if self.needs_retry:
            return "Try again"
        return "Start navigation" if self.plan.ready(self.preferences) else "Calculating route..."

    def close_preferences(self):
        if self.plan.preferences is None or self.plan.preferences == self.preferences:
            return None
        return self.begin(range(len(self.plan.legs)))

    def retry(self):
        if not self.needs_retry:
            return None
        missing = [i for i, leg in enumerate(self.plan.legs) if leg is None]
        return self.begin(missing or range(len(self.plan.legs)))

    def auto_start(self):
        """`tryAutoStartNavigation` with the dash connected."""
        if self.armed and self.plan.ready(self.preferences) and not self.recomputing:
            self.armed, self.started = False, True


class Run:
    """One `recomputeDirtyLegs`, answered request by request."""

    def __init__(self, status, dirty):
        self.status, self.preferences = status, status.preferences
        self.steps = recompute(status.plan, dirty, status.preferences, status.engine)
        self.done = False
        self._advance(None)

    def _advance(self, answer):
        try:
            self.asking = self.steps.send(answer)
            self.status.requests.append(self.asking)
        except StopIteration as end:
            self.done = True
            if self.status.plan.preferences == self.preferences:
                self.status.error = end.value

    def answer(self, *answers):
        for a in answers:
            assert not self.done
            self._advance(a)
        return self._finish()

    def all(self, answer="ok"):
        while not self.done:
            self._advance(answer)
        return self._finish()

    def _finish(self):
        if self.done:
            self.status.runs.pop(self, None)
            self.status.auto_start()
        return self


def routed(legs, engine="apple"):
    st = Status(legs, engine)
    st.begin(range(legs)).all()
    assert st.button == "Start navigation"
    st.requests.clear()
    return st


def test_closing_the_preferences_unchanged_asks_for_nothing():
    st = routed(30)
    assert st.close_preferences() is None
    st.preferences = "no highways"              # switched on and off again
    st.preferences = "any"
    assert st.close_preferences() is None
    assert st.requests == [] and st.button == "Start navigation"


def test_a_change_leaves_no_old_route_to_start():
    st = routed(4)
    st.armed = True
    st.preferences = "no highways"
    st.auto_start()                             # the dash connects while the sheet closes
    assert not st.started and st.button != "Start navigation"
    run = st.close_preferences()
    assert st.plan.legs == [None] * 4           # emptied before the first answer
    assert st.button == "Calculating route..."
    run.answer("ok", "none", "ok", "ok")
    assert st.error == [1] and not st.started and st.button == "Try again"
    st.retry().all()
    assert st.started                           # the armed start goes on by itself
    assert set(st.plan.legs) == {("apple", "no highways")}


def test_apples_limit_stops_the_requests_and_try_again_asks_for_the_rest():
    st = Status(40)
    run = st.begin(range(40))
    run.answer(*["ok"] * 25, "throttled")
    assert run.done and len(st.requests) == 26  # not 14 more that only fail
    assert st.error == "throttled" and st.button == "Try again"
    st.requests.clear()
    st.retry().answer("throttled")              # too early: one request, same message
    assert len(st.requests) == 1 and st.button == "Try again"
    st.requests.clear()
    st.retry().all()
    assert [leg for leg, _ in st.requests] == list(range(25, 40))
    assert st.error is None and st.button == "Start navigation"


def test_a_recompute_with_the_old_preferences_stops_and_changes_nothing():
    st = Status(3)
    old = st.begin(range(3))                    # leg 0 under way
    st.preferences = "no highways"
    new = st.close_preferences()
    new.answer("ok", "none")
    old.answer("ok")                            # the late reply for leg 0
    assert old.done and st.plan.legs[0] == ("apple", "no highways")
    # It is done, the new one isn't: neither ready nor "Try again".
    assert st.button == "Calculating route..." and st.recomputing == {0, 1, 2}
    assert st.retry() is None
    new.answer("ok")
    assert st.error == [1] and st.button == "Try again"


def test_google_mode_asks_google_for_the_missing_legs_only():
    st = Status(5, "google")
    st.begin(range(5)).answer("ok", "ok", "none", "ok", "ok")
    st.requests.clear()
    st.retry().all()
    assert st.requests == [(2, "google")]


def test_an_apple_plan_stays_on_apple_through_a_change_and_a_retry():
    # Planned on Apple while Google was out; Google is back. Its 60 stops were
    # never cut to Google's cap.
    st = routed(60)
    st.engine = "google"
    st.preferences = "no tolls"
    st.close_preferences().answer("throttled")
    assert st.plan.legs == [None] * 60          # nothing left that says "Apple"
    st.preferences = "any"
    st.close_preferences().answer("throttled")
    st.retry().all()
    assert set(engine for _, engine in st.requests) == {"apple"}


def test_swift_recompute_matches_the_mirror():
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


def test_swift_planner_matches_the_mirror():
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
    assert redirect.count("if case RoutingError.throttled = error {") == 2       # navigating, free ride
    # Edit route shows any LocalizedError's own words.
    sheet = decl_body(_src("UI/Navigation/EditRouteSheet.swift"), "private func apply(")
    assert "(error as? LocalizedError)?.errorDescription" in sheet
    assert 'errorText = reason + " Your current route is unchanged."' in sheet
