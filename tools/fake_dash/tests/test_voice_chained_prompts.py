"""
Chained voice prompts ("turn right, then turn left") wiring (no Swift
compiler on the host).

Threshold, near-prompt suppression and per-language composition are Swift
tests; this pins the loop wiring a refactor could silently drop and that
every language table carries a connector.
"""

from __future__ import annotations

from pathlib import Path

from tests.swift_source import decl_body, strip_comments

APP = Path(__file__).resolve().parents[3] / "TripperDashPP"


def _src(rel: str) -> str:
    return (APP / rel).read_text(encoding="utf-8")


def test_chained_prompt_wiring():
    loop = _src("Navigation/ActiveNavLoop.swift")
    emit = strip_comments(decl_body(loop, "private func emitVoice("))
    for needle in ("navigator?.lookaheadManeuver", "navigator?.lookaheadNode", "navigator?.lookaheadGap",
                   "VoicePhrase.chainable(kind)", "VoicePhrase.chainable(next)",
                   "promptScheduler.chains(tier, nextToken: Self.maneuverToken(node), gap: gap)",
                   "then: chained"):
        assert needle in emit, needle
    # Apple: the look-ahead node/gap are `nextStep`'s end and length, as before #316.
    nav = strip_comments(_src("Navigation/ActiveNavigator.swift"))
    assert "return Self.endNode(of: nextStep)" in nav
    assert "(nextStep?.distance ?? 0)" in nav
    # The chain is decided only after the scheduler picked a tier.
    assert emit.index("promptScheduler.onTick(") < emit.index("promptScheduler.chains(")

    sched = strip_comments(_src("Navigation/VoicePromptScheduler.swift"))
    assert "static let chainMeters: Double = 150" in sched
    assert "guard tier != .far, gap <= Self.chainMeters" in sched
    assert "fired = token == chainedToken ? [tierKey(.far), tierKey(.near)] : []" in sched
    assert "chainedToken = nil" in strip_comments(decl_body(sched, "mutating func reset()"))
    assert "chainedToken = nil" in strip_comments(decl_body(sched, "mutating func onTick("))

    phrases = _src("Navigation/VoicePhrase.swift")
    assert phrases.count(', then: "') == 12
    assert 'then: ""' not in phrases
