"""
Tests for the planning-cancel lifecycle — the "Invalid Number Of Items In
Section" crash reported from TestFlight on 1.0.3.

CRASH REPORT (Ari, 2026-09-06, iPhone 14,7 / iOS 26.6.1, build 1.0.3 (1)):

    "První pád aplikace, při pokusu odejít z možnosti trasy a vytvořit
     nový cíl"
    ("first crash, trying to leave the route options and create a new
     destination")

    EXC_CRASH (SIGABRT), uptime 5 s, thread 0:
      -[UICollectionView _Bug_Detected_In_Client_Of_UICollectionView_
        Invalid_Number_Of_Items_In_Section:]
      UICollectionViewListCoordinatorBase.performUpdates(...)   <- SwiftUI List

TWO INDEPENDENT DEFECTS FEED IT.

(1) ORPHANED RECOMPUTE. `AppStatus.recomputeDirtyLegs(_:in:)` captures the
    `PlannedRoute` strongly, and `RoutingService.recompute` mutates it via
    `plan.setOptions(...)` AFTER each `await calculateLeg(...)` — roughly a
    1 s network round trip per leg. `cancelPlanning()` only does
    `plannedRoute = nil`; it cancels nothing. So the in-flight task resumes
    and writes into a plan that is detached from `AppStatus` but still
    `@Observable` and still carrying the SwiftUI observers registered by the
    Stops `List`. The late write pushes an observation change into a
    collection view SwiftUI has already started tearing down.

(2) STICKY SHEET FLAGS. `addingStopToPlan` / `slotToFill` are armed BEFORE
    the search sheet opens and were cleared ONLY inside
    `handlePickedDestination` — i.e. only when the rider actually picked
    something. Swiping the sheet away left them armed, so the NEXT search
    (the plain pill) was still routed as "add a stop to the current plan".
    Picking a destination then inserted a via-point instead of creating a
    new destination — changing `plan.waypoints.count`, which drives BOTH
    the Stops list's row count AND, at `RoutePoint.editableListThreshold`,
    whether the list exists at all. That is exactly Ari's wording: leaving
    the route options, then creating a new destination.

The fixes: identity guards (`plannedRoute === plan`) before and after every
suspension point, an `isStillLive` callback threaded into the per-leg loop
so writes stop at the source, and an `onDismiss` that disarms the one-shot
sheet flags.

This file mirrors the lifecycle rules in Python and pins the Swift source.
"""

from __future__ import annotations

from pathlib import Path

from tests.swift_source import decl_body, strip_comments


REPO = Path(__file__).resolve().parents[3]
APPSTATUS = REPO / "TripperDashPP" / "App" / "AppStatus.swift"
ROUTING = REPO / "TripperDashPP" / "Navigation" / "RoutingService.swift"
PICKER = REPO / "TripperDashPP" / "UI" / "MapPickerView.swift"


# --------------------------------------------------------------------------
# Python mirror of the recompute lifecycle.
# --------------------------------------------------------------------------

class FakePlan:
    """Stand-in for the @Observable PlannedRoute."""

    def __init__(self, waypoints: int) -> None:
        self.waypoints = waypoints
        self.writes: list[int] = []      # leg indices written back

    def set_options(self, leg_index: int) -> None:
        self.writes.append(leg_index)


class FakeStatus:
    """Mirror of AppStatus's plan lifecycle, including the identity guard."""

    def __init__(self) -> None:
        self.planned_route: FakePlan | None = None
        self.plan_error: str | None = None

    def begin_planning(self, waypoints: int) -> FakePlan:
        plan = FakePlan(waypoints)
        self.planned_route = plan
        return plan

    def cancel_planning(self) -> None:
        self.planned_route = None

    def recompute(self, plan: FakePlan, legs: list[int],
                  cancel_before_leg: int | None = None) -> None:
        """Mirror of recomputeDirtyLegs + RoutingService.recompute.

        `cancel_before_leg` simulates the rider tapping Cancel while the
        network call for that leg index is in flight.
        """
        if self.planned_route is not plan:            # entry guard
            return
        for i in legs:
            if self.planned_route is not plan:        # per-leg guard
                return
            if cancel_before_leg == i:                # await suspends here
                self.cancel_planning()
            if self.planned_route is not plan:        # post-await guard
                return
            plan.set_options(i)
        if self.planned_route is not plan:
            return
        self.plan_error = None


class TestRecomputeLifecycle:

    def test_cancel_mid_recompute_stops_writing_into_the_plan(self) -> None:
        """The crash's core: a cancelled plan must receive no further writes."""
        st = FakeStatus()
        plan = st.begin_planning(waypoints=5)
        st.recompute(plan, [0, 1, 2, 3], cancel_before_leg=2)

        assert plan.writes == [0, 1], (
            f"writes continued after cancel: {plan.writes} — a detached "
            "@Observable plan was mutated while SwiftUI tore down its List"
        )

    def test_uncancelled_recompute_still_writes_every_leg(self) -> None:
        """Regression guard: the happy path must be untouched."""
        st = FakeStatus()
        plan = st.begin_planning(waypoints=5)
        st.recompute(plan, [0, 1, 2, 3])
        assert plan.writes == [0, 1, 2, 3]
        assert st.plan_error is None

    def test_a_stale_plan_never_starts_recomputing(self) -> None:
        """Entry guard: a task queued for an already-replaced plan is a no-op."""
        st = FakeStatus()
        stale = st.begin_planning(waypoints=3)
        st.begin_planning(waypoints=7)      # rider started a different plan
        st.recompute(stale, [0, 1])
        assert stale.writes == []

    def test_starting_a_new_plan_mid_recompute_abandons_the_old_one(self) -> None:
        """Not just cancel — swapping plans must also stop the old writes."""
        st = FakeStatus()
        old = st.begin_planning(waypoints=4)

        def swap_then_continue() -> None:
            st.begin_planning(waypoints=9)

        # Leg 0 lands, then the rider stages a different route.
        if st.planned_route is old:
            old.set_options(0)
        swap_then_continue()
        # Remaining legs must not be written.
        for i in (1, 2):
            if st.planned_route is not old:
                break
            old.set_options(i)

        assert old.writes == [0]

    def test_plan_error_is_not_published_onto_a_dead_plan(self) -> None:
        """`planError` feeds the planning UI; writing it after teardown is
        the same class of late mutation as the leg write itself."""
        st = FakeStatus()
        plan = st.begin_planning(waypoints=3)
        st.plan_error = "previous error"
        st.recompute(plan, [0, 1], cancel_before_leg=0)
        assert st.plan_error == "previous error", (
            "planError was republished after the plan was cancelled"
        )


# --------------------------------------------------------------------------
# Editing the stops while the legs are being routed (audit 12/2026): the loop
# held leg INDICES across the network wait and trapped on `plan.legs[i]`.
# --------------------------------------------------------------------------

class EditablePlan:
    """Mirror of PlannedRoute: a leg keeps its id while its two stops stay
    neighbours (`rebuildLegPlaceholders`). A leg is [id, from, to, road]."""

    def __init__(self, stops: str) -> None:
        self.stops = list(stops)
        self.new_id = 0
        self.legs: list[list] = []
        self.rebuild()

    def rebuild(self) -> None:
        old = {(leg[1], leg[2]): leg for leg in self.legs}
        self.legs = []
        for a, b in zip(self.stops, self.stops[1:]):
            if (a, b) not in old:
                self.new_id += 1
            self.legs.append(old.get((a, b)) or [self.new_id, a, b, None])

    def leg_index(self, leg_id: int) -> int | None:
        return next((i for i, leg in enumerate(self.legs) if leg[0] == leg_id), None)

    def delete(self, stop: str) -> set[int]:
        i = self.stops.index(stop)
        self.stops.remove(stop)
        self.rebuild()
        return {max(0, min(i - 1, len(self.legs) - 1))}

    def insert(self, stop: str, at: int) -> set[int]:
        self.stops.insert(at, stop)
        self.rebuild()
        return {at - 1, at}

    def move(self, stop: str, to: int) -> None:
        self.stops.remove(stop)
        self.stops.insert(to, stop)
        self.rebuild()

    def roads(self) -> list:
        return [leg[3] for leg in self.legs]


def recompute(plan: EditablePlan, dirty, ask):
    """Mirror of `RoutingService.recompute`. `ask(from, to)` is the network
    (and whatever the rider does meanwhile): a road, "" for no route, or an
    exception. Returns what it would throw."""
    ids = [plan.legs[i][0] for i in sorted(dirty)]
    failed, closed = [], []
    for n, leg_id in enumerate(ids):
        i = plan.leg_index(leg_id)
        if i is None:
            continue
        _, a, b, _ = plan.legs[i]
        try:
            road = ask(a, b)
        except TimeoutError:
            failed += ids[n:]
            break
        except PermissionError:                         # closed to motorcycles
            closed.append(leg_id)
        except ConnectionError:
            failed.append(leg_id)
        else:
            now = plan.leg_index(leg_id)
            if not road:
                failed.append(leg_id)
            elif now is not None:
                plan.legs[now][3] = road
    if any(plan.leg_index(x) is not None for x in closed):
        return "closed road"
    return sorted(i for i in map(plan.leg_index, failed) if i is not None) or None


def index_recompute(plan: EditablePlan, dirty, ask) -> None:
    """The loop before the fix (success path)."""
    for i in sorted(dirty):
        _, a, b, _ = plan.legs[i]
        road = ask(a, b)
        if i < len(plan.legs):
            plan.legs[i][3] = road


class TestEditingStopsWhileRouting:

    @staticmethod
    def network(plan: EditablePlan, during: str, edit, fail=None):
        """Answers "ab" for a → b. The rider's `edit` lands while `during`
        is asked for; that request then raises `fail`, if given."""
        def ask(a: str, b: str) -> str:
            if a + b == during:
                edit()
                if fail:
                    raise fail
            return a + b
        return ask

    def test_the_old_loop_crashed_on_a_deleted_stop(self) -> None:
        plan = EditablePlan("OABCD")
        try:
            index_recompute(plan, range(4), self.network(plan, "OA", lambda: plan.delete("B")))
        except IndexError:
            return
        raise AssertionError("the scenario no longer reproduces the crash")

    def test_the_old_loop_put_a_road_on_the_wrong_leg(self) -> None:
        plan = EditablePlan("OABC")
        index_recompute(plan, {0}, self.network(plan, "OA", lambda: plan.insert("X", 1)))
        assert plan.legs[0][1:] == ["O", "X", "OA"]

    def test_every_edit_at_every_moment_leaves_right_or_empty_legs(self) -> None:
        edits = {
            "delete": lambda p: [lambda s=s: p.delete(s) for s in "ABCD"],
            "insert": lambda p: [lambda i=i: p.insert("X", i) for i in range(1, 6)],
            "move": lambda p: [lambda s=s, i=i: p.move(s, i) for s in "ABCD" for i in range(5)],
        }
        runs = 0
        for make in edits.values():
            for k in range(len(make(EditablePlan("OABCD")))):
                for during in ("OA", "AB", "BC", "CD"):
                    plan = EditablePlan("OABCD")
                    before = {leg[0] for leg in plan.legs}
                    err = recompute(plan, range(4), self.network(plan, during, make(plan)[k]))
                    assert err is None
                    for leg_id, a, b, road in plan.legs:
                        # Legs that survived the edit are routed, each with its
                        # own road; the edit's new legs wait for its request.
                        assert road == (a + b if leg_id in before else None), (during, plan.legs)
                        runs += 1
        assert runs > 300

    def test_the_edit_request_fills_the_rest(self) -> None:
        plan = EditablePlan("OABCD")
        dirty: set[int] = set()
        recompute(plan, range(4), self.network(plan, "OA", lambda: dirty.update(plan.delete("B"))))
        assert plan.roads() == ["OA", None, "CD"]
        assert recompute(plan, dirty, lambda a, b: a + b) is None
        assert plan.roads() == ["OA", "AC", "CD"]

    def test_errors_name_the_legs_as_they_are_now(self) -> None:
        # A timeout fails the rest: legs AB, BC, CD, one further down by then.
        plan = EditablePlan("OABCD")
        assert recompute(plan, range(4), self.network(plan, "AB", lambda: plan.insert("X", 1), TimeoutError())) == [2, 3, 4]
        plan = EditablePlan("OABCD")
        assert recompute(plan, range(4), self.network(plan, "BC", lambda: plan.delete("A"), ConnectionError())) == [1]

    def test_a_leg_edited_away_takes_its_error_along(self) -> None:
        for error in (TimeoutError(), ConnectionError(), PermissionError()):
            plan = EditablePlan("OAB")
            assert recompute(plan, {1}, self.network(plan, "AB", lambda: plan.delete("A"), error)) is None
        plan = EditablePlan("OAB")
        assert recompute(plan, {1}, self.network(plan, "AB", lambda: None, PermissionError())) == "closed road"

    def test_a_stop_added_by_long_press_is_routed_before_its_name_arrives(self) -> None:
        """Set as destination, then delete another stop while the name is
        looked up: with routing after the lookup, index 2 was gone and the
        new last leg was never asked for."""
        def run(route_first: bool) -> list:
            plan = EditablePlan("OAB")
            recompute(plan, range(2), lambda a, b: a + b)
            plan.stops.append("C")
            plan.rebuild()
            dirty = {2}

            def route():
                recompute(plan, {i for i in dirty if i < len(plan.legs)}, lambda a, b: a + b)

            def lookup():                                # the edit lands during it
                recompute(plan, plan.delete("A"), lambda a, b: a + b)

            for step in ((route, lookup) if route_first else (lookup, route)):
                step()
            return plan.roads()

        assert run(route_first=False) == ["OB", None]    # before
        assert run(route_first=True) == ["OB", "BC"]


# --------------------------------------------------------------------------
# Sticky sheet flags (defect 2).
# --------------------------------------------------------------------------

class SheetFlags:
    """Mirror of MapPickerView's one-shot search-routing flags."""

    def __init__(self) -> None:
        self.adding_stop_to_plan = False
        self.slot_to_fill: str | None = None
        self.shared_search_seed: str | None = None

    def open_search_to_add_stop(self) -> None:
        self.adding_stop_to_plan = True

    def open_search_plain(self) -> None:
        pass

    def dismiss(self) -> None:
        """The new onDismiss — disarms every one-shot flag."""
        self.adding_stop_to_plan = False
        self.slot_to_fill = None
        self.shared_search_seed = None

    def route_pick(self) -> str:
        if self.slot_to_fill is not None:
            return "quick-slot"
        if self.adding_stop_to_plan:
            return "insert-via-point"
        return "new-destination"


class TestSheetFlagLifecycle:

    def test_swiping_the_sheet_away_disarms_add_stop(self) -> None:
        """Ari's path: open 'add stop', back out, then search a new target."""
        f = SheetFlags()
        f.open_search_to_add_stop()
        f.dismiss()                     # rider swipes the sheet away
        f.open_search_plain()           # taps the plain search pill
        assert f.route_pick() == "new-destination", (
            "a dismissed 'add stop' sheet left the flag armed — the next "
            "search silently inserted a via-point, changing waypoints.count"
        )

    def test_add_stop_still_works_when_not_dismissed(self) -> None:
        """Regression guard: the intended flow must be unaffected."""
        f = SheetFlags()
        f.open_search_to_add_stop()
        assert f.route_pick() == "insert-via-point"

    def test_dismiss_clears_the_quick_slot_too(self) -> None:
        f = SheetFlags()
        f.slot_to_fill = "home"
        f.dismiss()
        f.open_search_plain()
        assert f.route_pick() == "new-destination"


# --------------------------------------------------------------------------
# Swift source drift guards.
# --------------------------------------------------------------------------

class TestSwiftSourceGuards:

    def test_recompute_dirty_legs_guards_plan_identity(self) -> None:
        src = APPSTATUS.read_text(encoding="utf-8")
        body = strip_comments(decl_body(src, "func recomputeDirtyLegs"))
        assert body.count("plannedRoute === plan") >= 3, (
            "recomputeDirtyLegs must re-check plan identity before the "
            "await and in BOTH the success and failure paths after it"
        )

    def test_recompute_dirty_legs_passes_a_liveness_callback(self) -> None:
        src = APPSTATUS.read_text(encoding="utf-8")
        body = strip_comments(decl_body(src, "func recomputeDirtyLegs"))
        assert "isStillLive:" in body, (
            "the per-leg liveness callback is no longer threaded into "
            "RoutingService.recompute — writes resume at the source"
        )

    def test_routing_service_checks_liveness_around_the_await(self) -> None:
        src = ROUTING.read_text(encoding="utf-8")
        body = strip_comments(decl_body(src, "func recompute"))
        assert "isStillLive" in body, "liveness parameter gone"
        # The check must exist AFTER the network call, before the mutation.
        assert "await calculateLeg" in body
        after = body.split("await calculateLeg", 1)[1]
        before_set = after.split("plan.setOptions", 1)[0]
        assert "stillLive()" in before_set, (
            "no liveness check between `await calculateLeg` and "
            "`plan.setOptions` — this is the exact crash window"
        )

    def test_routing_loop_follows_legs_by_id_in_every_branch(self) -> None:
        body = strip_comments(decl_body(ROUTING.read_text(encoding="utf-8"), "func recompute(_ plan"))
        head, loop = body.split("in ids.enumerated() {", 1)
        assert "let ids = dirty.map { plan.legs[$0].id }" in head
        assert "guard let i = plan.legIndex(id: id) else { continue }" in loop
        before, after = loop.split("try await calculateLeg(", 1)
        assert "else if let now = plan.legIndex(id: id) {" in after
        assert "plan.setOptions(opts, forLegIndex: now)" in after
        # Nothing after the wait reads or records the old index (logs aside).
        code = "\n".join(line for line in after.splitlines() if "log.error(" not in line)
        for stale in ("plan.legs[i]", "forLegIndex: i)", "append(i)", "$0 != i"):
            assert stale not in code, stale
        assert "failed.append(id)" in before             # a leg whose stop is missing
        assert "failed.compactMap { plan.legIndex(id: $0) }" in after
        assert "closed.first(where: { plan.legIndex(id: $0.leg) != nil })" in after

    def test_the_detour_stop_goes_into_a_leg_found_after_the_wait(self) -> None:
        src = strip_comments(APPSTATUS.read_text(encoding="utf-8"))
        rec = decl_body(src, "func recomputeDirtyLegs")
        assert rec.index("let dirtyLegs = Set(") < rec.index("try await routingService.recompute(")
        assert "addDetourStop(past: road, to: plan, legs: dirtyLegs)" in rec
        add = decl_body(src, "private func addDetourStop(")
        assert add.index("await MotorcycleBans.current()") < add.index("legs.contains(plan.legs[$0].id)")

    def test_long_press_routes_without_waiting_for_the_name(self) -> None:
        body = strip_comments(decl_body(PICKER.read_text(encoding="utf-8"), "private func commitLongPress("))
        assert "Task { await status.recomputeDirtyLegs(dirty, in: plan) }" in body
        assert "Task { await reverseGeocodeAndName(wp.id, coord, in: plan) }" in body

    def test_search_sheet_disarms_its_one_shot_flags_on_dismiss(self) -> None:
        src = PICKER.read_text(encoding="utf-8")
        assert "isPresented: $showSearch, onDismiss:" in src, (
            "the destination-search sheet lost its onDismiss — the "
            "addingStopToPlan / slotToFill flags stay armed after a swipe"
        )
        # Scope to the onDismiss closure by its real delimiters, not a fixed
        # character window (see test_swift_source_helper's meta-guard: a
        # fixed window silently stops covering the code it claims to check).
        start = src.index("isPresented: $showSearch, onDismiss:")
        block = src[start:src.index("DestinationSearchSheet(onPick:", start)]
        for flag in ("addingStopToPlan = false",
                     "slotToFill = nil",
                     "sharedSearchSeed = nil"):
            assert flag in block, f"onDismiss no longer clears {flag!r}"

    def test_cancel_planning_still_clears_the_live_plan(self) -> None:
        """The guards are keyed on `plannedRoute` becoming nil — if cancel
        stopped doing that, every guard above silently stops working."""
        src = APPSTATUS.read_text(encoding="utf-8")
        body = strip_comments(decl_body(src, "func cancelPlanning"))
        assert "plannedRoute = nil" in body
