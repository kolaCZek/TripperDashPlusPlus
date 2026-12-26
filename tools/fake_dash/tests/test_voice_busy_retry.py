"""
A turn or camera prompt that finds the voice busy is spoken on a later tick
instead of being lost, and the near prompt names the distance of that tick
(no Swift compiler on the host).

`Scheduler` mirrors `VoicePromptScheduler`, ridden at 1 Hz with a voice that
is busy for given seconds; the per-language texts are a Swift test
(`VoicePhraseTests.nearPromptSaysTheRealDistance`).
"""

from __future__ import annotations

import re
from pathlib import Path

from tests.swift_source import decl_body, strip_comments
from tests.test_camera_route_progress import NewCameras

APP = Path(__file__).resolve().parents[3] / "TripperDashPP"
START, SPEED = 1200, 14             # metres before the first turn, m/s
NEAR_AT = next(t for t in range(200) if START - t * SPEED <= 350)
NOW_AT = next(t for t in range(200) if START - t * SPEED <= 40)
PASSED = next(t for t in range(200) if t * SPEED > START)


def _src(rel: str) -> str:
    return strip_comments((APP / rel).read_text(encoding="utf-8"))


class Scheduler:
    def __init__(self, retries=True):
        self.token = self.chained = self.before = None
        self.fired, self.last, self.retries = set(), float("inf"), retries
        self.near_dropped = False

    def on_tick(self, token, d):
        if token != self.token:
            self.token = token
            self.fired = set(["far", "near"]) if token == self.chained else set()
            self.chained, self.last = None, float("inf")
            self.near_dropped = False
        self.before = self.chained
        closing, self.last = d <= self.last, d
        if closing and d <= 40 and "now" not in self.fired:
            self.fired.add("now")
            return "now"
        if closing and 40 < d <= 350 and "near" not in self.fired and (not self.near_dropped or d >= NEAR_RETRY):
            self.fired.update(["near", "far"])
            return "near"
        if closing and 800 < d <= 1050 and "far" not in self.fired:
            self.fired.add("far")
            return "far"
        return None

    def chains(self, tier, next_token, gap):
        if tier == "far" or gap > 150:
            return False
        self.chained = next_token
        return True

    def not_spoken(self, tier):
        if self.retries:            # False = the old code
            self.fired.discard(tier)
            self.near_dropped = self.near_dropped or tier == "near"
            self.chained = self.before


NEAR_RETRY = 120


def test_a_dropped_near_prompt_is_not_retried_close_to_the_turn():
    s = Scheduler()
    assert s.on_tick(1, 130) == "near"
    s.not_spoken("near")
    assert s.on_tick(1, 100) is None and s.on_tick(1, 30) == "now"
    assert s.on_tick(2, 100) == "near"          # a first prompt that close is spoken
    src = _src("Navigation/VoicePromptScheduler.swift")
    assert f"static let nearRetryMeters: Double = {NEAR_RETRY}" in src
    assert "!nearDropped || d >= Self.nearRetryMeters" in decl_body(src, "mutating func onTick(")


def named_distance(meters):
    return 300 if meters >= 250 else 200 if meters >= 150 else 100


def ride(turns, busy, retries=True):
    """`turns` = metres past the first one. Returns what was spoken:
    (turn, tier, chained turn, named distance, real distance)."""
    s, said = Scheduler(retries), []
    for t in range(1000):
        pos = t * SPEED - START
        ahead = [i for i, at in enumerate(turns) if at >= pos]
        if not ahead:
            return said
        i, d = ahead[0], turns[ahead[0]] - pos
        tier = s.on_tick(i, d)
        if tier is None:
            continue
        chained = i + 1 if i + 1 < len(turns) and s.chains(tier, i + 1, turns[i + 1] - turns[i]) else None
        if busy(t):
            s.not_spoken(tier)
        else:
            said.append((i, tier, chained, named_distance(d) if tier == "near" else None, d))
    raise AssertionError("the ride never ends")


def test_a_free_voice_speaks_each_tier_once():
    assert [p[1:4] for p in ride([0], lambda t: False)] == [("far", None, None), ("near", None, 300), ("now", None, None)]


def test_a_dropped_turn_prompt_is_spoken_when_the_voice_is_free():
    for held in (1, 4, 8, 14):      # seconds another sentence takes
        def busy(t):
            return NEAR_AT <= t < NEAR_AT + held
        assert [p[1] for p in ride([0], busy, retries=False)] == ["far", "now"]
        late = ride([0], busy)
        assert [p[1] for p in late] == ["far", "near", "now"]
        named, real = late[1][3:]
        assert abs(named - real) <= 60, (named, real)       # not "300 metres" at 230 m


def test_a_dropped_now_is_spoken_before_the_turn():
    assert ride([0], lambda t: t == NOW_AT, retries=False)[-1][1] == "near"
    said = ride([0], lambda t: t == NOW_AT)
    assert said[-1][1] == "now" and said[-1][4] >= 0


def test_a_dropped_prompt_names_no_second_turn():
    # Turns 120 m apart, all prompts of the first one dropped: the second one
    # was never named, so it announces itself, 100 m before it.
    second = [p for p in ride([0, 120], lambda t: t < PASSED) if p[0] == 1]
    assert [p[1:4] for p in second] == [("near", None, 100), ("now", None, None)]
    # Near was spoken and named both, only "now" was dropped: the second one
    # keeps its mark and doesn't repeat it.
    said = ride([0, 120], lambda t: NEAR_AT < t < PASSED)
    assert [p[:3] for p in said] == [(0, "far", None), (0, "near", 1), (1, "now", None)]


def test_a_dropped_camera_warning_is_spoken_when_the_voice_is_free():
    route = [(0.0, float(y)) for y in range(0, 2001, 50)]
    cams = dict(cam=(0.0, 1000.0))

    def said(held, retries=True):
        announcer, out, first = NewCameras(), [], None
        for y in range(300, 1200, 20):
            hit = announcer.tick((0.0, float(y)), route[y // 50:], cams)
            if hit is None:
                continue
            first = y if first is None else first
            if y >= first + held:
                out.append(1000 - y)
            elif retries:
                announcer.not_spoken(hit)
        return out

    assert len(said(0)) == 1 and said(0)[0] > 350
    assert said(100, retries=False) == []                   # the old code: no warning at all
    assert len(said(100)) == 1 and 250 <= said(100)[0] <= 300
    assert said(1000) == []                                 # past the camera it is silent


def test_swift_matches_the_mirror():
    sched = _src("Navigation/VoicePromptScheduler.swift")
    undo = decl_body(sched, "mutating func notSpoken(")
    assert "fired.remove(tierKey(tier))" in undo and "chainedToken = chainedBefore" in undo
    tick = decl_body(sched, "mutating func onTick(")
    # After a token change consumed the mark, before this tick can set one.
    assert tick.index("chainedToken = nil") < tick.index("chainedBefore = chainedToken") < tick.index("return .now")

    loop = _src("Navigation/ActiveNavLoop.swift")
    emit = decl_body(loop, "private func emitVoice(")
    assert re.search(r"if !voice\.speak\(phrase,[^{]*\.maneuver\) \{\s*promptScheduler\.notSpoken\(tier\)", emit)
    assert "distance: distNext" in emit
    camera = decl_body(loop, "private func emitCameraVoice(")
    assert re.search(r"if !voice\.speak\(VoicePhrase\.speedCamera\(lang\),[^{]*\{\s*cameraAnnouncer\.notSpoken\(cam\)",
                     camera)
    cams = decl_body(_src("RideAlerts/SpeedCameraAnnouncer.swift"), "struct SpeedCameraAnnouncer")
    assert "fired[camera.id] = nil" in decl_body(cams, "mutating func notSpoken(")


def test_every_language_names_200_and_100_metres():
    phrases = _src("Navigation/VoicePhrase.swift")
    pick = decl_body(phrases, "func distance(_ tier")
    assert pick.index("if meters >= 250") < pick.index("if meters >= 150") < pick.index("near100Imperial ?? near100")
    for key in ("near", "near200", "near100"):
        texts = re.findall(r"\b" + key + r': "([^"]+)"', phrases)
        assert len(texts) == 12, key
        assert len(set(texts)) == 12, key
