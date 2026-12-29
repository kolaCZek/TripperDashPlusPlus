"""
The H.264 encoder keeps trying for as long as the stream is wanted.

`H264Encoder.rebuildSession()` made one attempt. iOS can refuse a new session
right when it takes the old one away (screen lock); `session` then stayed nil,
`encode()` returned at its guard on every frame and the dash kept its last
picture for the rest of the ride, with the link and the turn card alive. Real
encoder errors reported by the callback were dropped without a trace.

`EncoderRecovery` decides when to build a session (`EncoderRecoveryTests`);
this checks that the encoder asks it.
"""

from __future__ import annotations

import re
from pathlib import Path

from tests.swift_source import decl_body, strip_comments

APP = Path(__file__).resolve().parents[3] / "TripperDashPP"


def _src(rel: str) -> str:
    return strip_comments((APP / rel).read_text(encoding="utf-8"))


def test_the_encoder_asks_encoder_recovery():
    src = _src("Stream/H264Encoder.swift")
    enc = decl_body(src, "func encode(pixelBuffer: CVPixelBuffer")
    assert enc.index("rebuildIfDue(sessionDied: false)") < enc.index("guard let session else { return }")
    # A dead session is replaced at once and the same frame goes to the new one.
    assert enc.index("guard submit(") < enc.index("rebuildIfDue(sessionDied: true)") < enc.index("to: fresh)")
    failed = decl_body(src, "private func submit(")
    assert "if status != noErr { noteFailedFrame(status) }" in failed
    # SDK names, not numbers: the old literal for a malfunction was another error's.
    assert "status == kVTInvalidSessionErr || status == kVTVideoEncoderMalfunctionErr" in failed
    assert not re.search(r"-1\d{4}\b", src)

    # iOS can hand out a session that is already dead: that is a failed build,
    # retried on the next frame, not a session to wait a second of frames on.
    create = decl_body(src, "private func createSession(")
    assert create.index("if s == kVTInvalidSessionErr {") < create.index("self.session = session")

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
