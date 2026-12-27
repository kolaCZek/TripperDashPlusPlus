"""
"Recalculating" is said once per off-route episode, not once per attempt:
without signal every attempt fails and the next one follows seconds later.
Wiring only; the rules run in `ReroutePromptsTests`.
"""

from __future__ import annotations

import re
from pathlib import Path

from tests.swift_source import decl_body, strip_comments

APP = Path(__file__).resolve().parents[3] / "TripperDashPP"


def _src(rel: str) -> str:
    return strip_comments((APP / rel).read_text(encoding="utf-8"))


def test_the_loop_feeds_and_marks_the_prompts():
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
