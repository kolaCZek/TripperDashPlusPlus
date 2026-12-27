"""
A turn or camera prompt that finds the voice busy is spoken on a later tick
instead of being lost, and the near prompt names the distance of that tick.
Wiring only; the rules run in `VoicePromptSchedulerTests`,
`SpeedCameraAnnouncerTests` and `VoicePhraseTests`.
"""

from __future__ import annotations

import re
from pathlib import Path

from tests.swift_source import decl_body, strip_comments

APP = Path(__file__).resolve().parents[3] / "TripperDashPP"


def test_a_prompt_the_voice_dropped_is_handed_back():
    loop = strip_comments((APP / "Navigation/ActiveNavLoop.swift").read_text(encoding="utf-8"))
    emit = decl_body(loop, "private func emitVoice(")
    assert re.search(r"if !voice\.speak\(phrase,[^{]*\.maneuver\) \{\s*promptScheduler\.notSpoken\(tier\)", emit)
    assert "distance: distNext" in emit
    camera = decl_body(loop, "private func emitCameraVoice(")
    assert re.search(r"if !voice\.speak\(VoicePhrase\.speedCamera\(lang\),[^{]*\{\s*cameraAnnouncer\.notSpoken\(cam\)",
                     camera)
