"""
"Fewer voice prompts" wiring (no Swift compiler on the host).

The scheduler behaviour and the decode default are Swift tests; this pins
that the loop hands the setting to the scheduler every tick, that the
toggle sits in the voice section and that the flag gates only the far tier.
"""

from __future__ import annotations

from pathlib import Path

from tests.swift_source import decl_body, strip_comments

APP = Path(__file__).resolve().parents[3] / "TripperDashPP"


def _src(rel: str) -> str:
    return (APP / rel).read_text(encoding="utf-8")


def test_fewer_prompts_wiring():
    loop = _src("Navigation/ActiveNavLoop.swift")
    emit = strip_comments(decl_body(loop, "private func emitVoice("))
    assert "skipFar: settings.voiceFewerPrompts" in emit

    sched = strip_comments(_src("Navigation/VoicePromptScheduler.swift"))
    far = sched[sched.index("d <= Self.farUpperMeters") - 40:]
    assert "!skipFar" in far[:120], "the flag must gate the far tier"
    tick = sched[sched.index("mutating func onTick("):sched.index("mutating func reset()")]
    assert tick.count("skipFar") == 2, "skipFar: the parameter and the far gate only (near/now stay)"

    settings = _src("Navigation/Models/DashNavSettings.swift")
    assert "var voiceFewerPrompts: Bool = false" in settings
    assert "p.voiceFewerPrompts ?? false" in settings
    assert "voiceFewerPrompts: voiceFewerPrompts" in settings

    ui = strip_comments(_src("UI/StreamingView.swift"))
    voice = ui[ui.index('Text("Spoken turn-by-turn")'):ui.index('Text("Speed cameras")')]
    assert "voiceFewerPrompts" in voice and '"Fewer voice prompts"' in voice
