"""
"Recalculating" is said once per off-route episode, not once per attempt:
without signal every attempt fails and the next one follows seconds later
(no Swift compiler on the host).

`Prompts` mirrors `ReroutePrompts` (VoicePromptScheduler.swift), `OldPrompts`
the flags it replaced; both are ridden at 1 Hz. The same cases are a Swift
test (`ReroutePromptsTests`).
"""

from __future__ import annotations

import re
from pathlib import Path

from tests.swift_source import decl_body, strip_comments

APP = Path(__file__).resolve().parents[3] / "TripperDashPP"


def _src(rel: str) -> str:
    return strip_comments((APP / rel).read_text(encoding="utf-8"))


class Prompts:
    def __init__(self):
        self.recalculating = self.u_turn = False
        self.route = None

    def due(self, recalculating, off_route, wrong_way, route=None):
        if recalculating:
            return "quiet" if self.recalculating or wrong_way else "recalculating"
        if route is not self.route:
            self.route, self.recalculating = route, False
        if not off_route:
            self.recalculating = False
        if wrong_way:
            return "quiet" if self.u_turn else "uTurn"
        self.u_turn = False
        return "quiet" if self.recalculating else "turns"

    def spoken(self, say):
        self.recalculating = self.recalculating or say == "recalculating"
        self.u_turn = self.u_turn or say == "uTurn"


class OldPrompts(Prompts):
    """Re-armed whenever no request was in flight."""

    def due(self, recalculating, off_route, wrong_way, route=None):
        if not recalculating:
            self.recalculating = False
        say = super().due(recalculating, off_route, wrong_way, route)
        if say == "recalculating":
            self.recalculating = True           # even if the voice drops it
        return say


ON = (False, False, False)          # on the route
OFF = (False, True, False)          # off it, between two attempts
ASK = (True, True, False)           # off it, a request in flight
ASK_ON = (True, False, False)       # a request while on the route (no route yet)
WRONG = (False, False, True)        # riding against the line
ASK_WRONG = (True, False, True)     # ... and a U-turn retry


def ride(ticks, busy=(), prompts=Prompts):
    p, said = prompts(), []
    for t, tick in enumerate(ticks):
        say = p.due(*tick)
        if say in ("recalculating", "uTurn") and t not in busy:
            p.spoken(say)
            said.append(say)
        elif say == "turns":
            said.append("turns")
    return said


def prompts_only(said):
    return [s for s in said if s != "turns"]


NO_SIGNAL = [ON] + [OFF] * 5 + ([ASK] * 3 + [OFF] * 12) * 20     # five minutes of failing


def test_failing_reroutes_are_announced_once():
    assert prompts_only(ride(NO_SIGNAL)) == ["recalculating"]
    assert len(prompts_only(ride(NO_SIGNAL, prompts=OldPrompts))) == 20      # the old code


def test_the_old_routes_turns_stay_silent_between_two_attempts():
    # Off the route the scheduler's next turn is on a road left behind.
    said = ride(NO_SIGNAL)
    assert said.index("recalculating") == len(said) - 1


def test_a_new_episode_is_announced_again():
    # Back on the old route, or a new one installed (it clears `isOffRoute`
    # with the request still in flight), then off again.
    back = NO_SIGNAL + [ON] * 3 + [OFF] * 5 + [ASK] * 3
    assert prompts_only(ride(back)) == ["recalculating"] * 2
    found = NO_SIGNAL + [ASK, ASK_ON, ON] + [OFF] * 5 + [ASK] * 3
    assert prompts_only(ride(found)) == ["recalculating"] * 2
    assert ride(NO_SIGNAL + [ASK, ASK_ON, ON])[-1] == "turns"


def test_a_new_route_ends_the_episode_before_any_tick_is_on_it():
    # Rerouted, but the new line is off too before the next tick.
    old, new = object(), object()
    ticks = [(*t, old) for t in NO_SIGNAL] + [(*t, new) for t in [OFF] * 3 + [ASK] * 3]
    assert prompts_only(ride(ticks)) == ["recalculating"] * 2
    assert ride(ticks[:len(NO_SIGNAL) + 1])[-1] == "turns"      # the new route's turns


def test_a_route_that_changes_during_a_request_is_not_announced_again():
    old, new = object(), object()
    assert prompts_only(ride([(*ASK, old), (*ASK, new), (*ASK, None)])) == ["recalculating"]


def test_a_missing_first_route_is_announced_once():
    assert prompts_only(ride([ASK_ON] * 60 + [ON])) == ["recalculating"]


def test_one_the_busy_voice_dropped_is_said_on_a_later_tick():
    first = NO_SIGNAL.index(ASK)
    assert prompts_only(ride(NO_SIGNAL, busy=range(first + 2))) == ["recalculating"]
    # Even when the first attempt is over by then: with the second one.
    assert prompts_only(ride(NO_SIGNAL, busy=range(first + 4))) == ["recalculating"]


def test_the_u_turn_is_said_once_and_never_swallowed():
    # Its retries (one every ~12 s) say nothing and don't repeat it.
    assert prompts_only(ride([ON] + ([WRONG] * 12 + [ASK_WRONG] * 2) * 5)) == ["uTurn"]
    # A U-turn found by a reroute is said although that episode was announced.
    assert prompts_only(ride(NO_SIGNAL + [ASK, ASK_WRONG, WRONG])) == ["recalculating", "uTurn"]
    # Between two failed attempts too: near the line, or against it off the line.
    assert prompts_only(ride(NO_SIGNAL + [(False, True, True)] * 3)) == ["recalculating", "uTurn"]
    assert prompts_only(ride([WRONG, ON, WRONG])) == ["uTurn", "uTurn"]
    assert prompts_only(ride([WRONG] * 4, busy=(0, 1))) == ["uTurn"]


def test_swift_matches_the_mirror():
    swift = decl_body(_src("Navigation/VoicePromptScheduler.swift"), "struct ReroutePrompts")
    due = re.sub(r"\s+", " ", decl_body(swift, "mutating func due("))
    steps = ("if recalculating { return saidRecalculating || wrongWay ? .quiet : .recalculating }",
             "if route !== self.route { self.route = route saidRecalculating = false }",
             "if !offRoute { saidRecalculating = false }",
             "if wrongWay { return saidUTurn ? .quiet : .uTurn }",
             "saidUTurn = false",
             "return saidRecalculating ? .quiet : .turns")
    at = [due.index(s) for s in steps]
    assert at == sorted(at)
    spoken = decl_body(swift, "mutating func spoken(")
    assert "if say == .recalculating { saidRecalculating = true }" in spoken
    assert "if say == .uTurn { saidUTurn = true }" in spoken

    loop = _src("Navigation/ActiveNavLoop.swift")
    emit = decl_body(loop, "private func emitVoice(")
    assert "offRoute: navigator?.isOffRoute == true" in emit
    assert "route: navigator?.routeIdentity" in emit
    assert "case .recalculating: phrase = VoicePhrase.rerouting(lang)" in emit
    assert "case .uTurn: phrase = VoicePhrase.maneuver(kind, tier: .now, language: lang)" in emit
    # Marked only when the voice took it; a turn prompt never follows either.
    assert re.search(r"voice\.speak\(phrase,[^{]*\.critical\) \{\s*reroutePrompts\.spoken\(say\)\s*\}\s*return", emit)
    assert emit.index("reroutePrompts.spoken(say)") < emit.index("promptScheduler.onTick(")
    # A new ride starts from nothing.
    assert loop.count("reroutePrompts = ReroutePrompts()") == 3      # declaration, stop, not navigating
    # A new route ends the episode.
    nav = _src("Navigation/ActiveNavigator.swift")
    assert "self.isOffRoute = false" in decl_body(nav, "private func installSwappedRoute(")
