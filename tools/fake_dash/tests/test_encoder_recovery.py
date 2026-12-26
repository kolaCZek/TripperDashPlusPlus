"""
The H.264 encoder keeps trying for as long as the stream is wanted.

`H264Encoder.rebuildSession()` made one attempt. iOS can refuse a new session
right when it takes the old one away (screen lock); `session` then stayed nil,
`encode()` returned at its guard on every frame and the dash kept its last
picture for the rest of the ride, with the link and the turn card alive. Real
encoder errors reported by the callback were dropped without a trace.

`EncoderRecovery` (Swift, unit-tested in ReconnectBudgetTests.swift) decides
when to build a session; this mirror drives it at the frame rate.
"""

from __future__ import annotations

import re
from pathlib import Path

from tests.swift_source import decl_body, strip_comments

APP = Path(__file__).resolve().parents[3] / "TripperDashPP"
FPS = 4
RETRY_S = 1.0


def _src(rel: str) -> str:
    return strip_comments((APP / rel).read_text(encoding="utf-8"))


class Encoder:
    """Mirror of `H264Encoder` + `EncoderRecovery`. `builds(t)` says whether
    iOS hands out a session at t; `encodes(t)` is the result of a frame:
    "ok", "dead" (invalid session), "error" (returned) or "late" (callback)."""

    def __init__(self, builds, encodes=lambda t: "ok") -> None:
        self.builds, self.encodes = builds, encodes
        self.session = self.wanted = False
        self.failures, self.since_try, self.last_try = 0, 0, float("-inf")
        self.tries: list[float] = []
        self.pictures: list[float] = []

    def start(self, t: float) -> None:
        self.wanted, self.failures, self.since_try, self.last_try = True, 0, 0, float("-inf")
        self.build(t)

    def stop(self) -> None:
        self.wanted = False
        self.session = False

    def build(self, t: float) -> None:
        self.tries.append(t)
        self.session = self.builds(t)

    def rebuild_if_due(self, t: float, died: bool) -> None:
        if self.wanted and (not self.session or died or self.since_try >= FPS) and t - self.last_try >= RETRY_S:
            self.last_try, self.since_try = t, 0
            self.build(t)

    def encode(self, t: float) -> None:
        self.rebuild_if_due(t, died=False)
        if not self.session:
            return
        result = self.encodes(t)
        if result == "ok":
            self.failures = self.since_try = 0
            self.pictures.append(t)
            return
        self.failures += 1
        self.since_try += 1
        if result == "dead":
            self.rebuild_if_due(t, died=True)


def ride(enc: Encoder, seconds: float) -> None:
    enc.start(0.0)
    for k in range(int(seconds * FPS)):
        enc.encode(k / FPS)


def test_picture_returns_after_the_rebuild_is_refused():
    lock, back = 10.0, 15.0
    enc = Encoder(builds=lambda t: not lock <= t < back,
                  encodes=lambda t: "dead" if t == lock else "ok")
    ride(enc, 30)
    gap = [t for t in enc.pictures if t >= lock]
    assert gap[0] <= back + RETRY_S
    assert enc.pictures[-1] == 30 - 1 / FPS
    # One try a second, not one per frame.
    assert len([t for t in enc.tries if lock <= t < back]) <= (back - lock) / RETRY_S + 1


def test_a_first_start_that_fails_is_retried():
    enc = Encoder(builds=lambda t: t >= 3)
    ride(enc, 6)
    assert enc.pictures and enc.pictures[0] <= 3 + RETRY_S


def test_any_repeated_error_gets_a_new_session():
    """Whatever the status code, returned or only in the callback."""
    for kind in ("error", "late"):
        enc = Encoder(builds=lambda t: True)
        # Every frame of the session built at 0 fails from 5 s on.
        enc.encodes = lambda t: kind if t >= 5 and len(enc.tries) == 1 else "ok"
        ride(enc, 10)
        assert len(enc.tries) == 2 and 5 < enc.tries[1] <= 5 + 1 + 1 / FPS
        assert enc.pictures[-1] == 10 - 1 / FPS


def test_a_new_session_gets_its_own_second_before_the_next_one():
    enc = Encoder(builds=lambda t: True, encodes=lambda t: "error" if 2 <= t < 3.25 else "ok")
    ride(enc, 6)
    # Rebuilt after four bad frames; the new one's single bad frame costs nothing.
    assert len(enc.tries) == 2


def test_a_single_bad_frame_keeps_the_session():
    enc = Encoder(builds=lambda t: True, encodes=lambda t: "error" if t == 2 else "ok")
    ride(enc, 5)
    assert enc.tries == [0.0]


def test_a_stopped_stream_never_builds_a_session():
    enc = Encoder(builds=lambda t: False)
    enc.start(0.0)                        # refused: no session when stop comes
    enc.stop()
    tries = len(enc.tries)
    for k in range(20):
        enc.encode(5 + k / FPS)
    assert len(enc.tries) == tries


def test_swift_encoder_is_wired_like_the_mirror():
    src = _src("Stream/H264Encoder.swift")
    policy = decl_body(src, "nonisolated struct EncoderRecovery")
    assert f"static let retrySeconds: TimeInterval = {RETRY_S:.0f}" in policy
    due = " ".join(decl_body(policy, "mutating func shouldRebuild(").split())
    assert ("guard wanted, !hasSession || sessionDied || failuresSinceTry >= fps, "
            "now - lastTry >= Self.retrySeconds else { return false }") in due

    enc = decl_body(src, "func encode(pixelBuffer: CVPixelBuffer")
    assert enc.index("rebuildIfDue(sessionDied: false)") < enc.index("guard let session else { return }")
    failed = enc[enc.index("if status != noErr {"):]
    assert "noteFailedFrame(status)" in failed
    # SDK names, not numbers: the old literal for a malfunction was another error's.
    assert "status == kVTInvalidSessionErr || status == kVTVideoEncoderMalfunctionErr" in failed
    assert not re.search(r"-1\d{4}\b", src)

    # Errors that only the callback sees count too, also with the "dropped" flag.
    cb = decl_body(src, "private func handleEncoded(")
    assert "if status == noErr, flags.contains(.frameDropped) {" in cb
    guard = cb[cb.index("guard status == noErr"):]
    assert guard.index("noteFailedFrame(status)") < guard.index("return") < guard.index("recovery.frameEncoded()")

    # `stop()` withdraws the wish even when there is no session.
    stop = decl_body(src, "func stop()")
    assert stop.index("EncoderRecovery(wanted: false)") < stop.index("guard let session else { return }")
    assert src.count("EncoderRecovery(wanted: true)") == 1 and "EncoderRecovery(wanted: true)" in decl_body(src, "func start()")

    # A failed first build no longer ends the stream.
    start = decl_body(_src("Stream/RtpStreamer.swift"), "func start()")
    assert "        encoder.start()\n" in start and "Encoder start failed" not in start
