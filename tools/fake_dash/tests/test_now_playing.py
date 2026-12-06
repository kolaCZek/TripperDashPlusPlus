"""
Tests for the dash now-playing card (Music app song + play state).

The phone pushes single-segment K1G envelopes over the same UDP-2000 control
plane as the call state:

  05 17 0001 55|AA                         music source present / none
  05 19 0001 55|AA                         playing / paused (after 05 17 55)
  05 0D <len> album 00 title 00 artist     song text, fields <= 19 chars
  05 58 0001 AA                            no album art (after 05 0D)

PROVENANCE: interoperability analysis of the official app. Only `05 17 AA`
is in a capture (packet 7 of the connect burst); the rest is PINNED here, not
captured, and the dash rendering it is unverified on the bike.

The Swift side is `K1GPacket.makeMusicFlag` / `.makeNowPlayingText` /
`.makeMusicUpdate` plus `BikeLink.sendMusic` and `DashMediaControl`. This
file mirrors the builders and the change logic in Python and pins the bytes.
"""

from __future__ import annotations

import pathlib

from fake_dash.protocol import Segment, build_envelope, decode_packet

ROOT = pathlib.Path(__file__).resolve().parents[3]


def _src(rel: str) -> str:
    return (ROOT / "TripperDashPP" / rel).read_text()


# --- Python mirrors of the Swift builders -----------------------------------

def music_flag(sub: int, on: bool, seq: int = 0) -> bytes:
    return build_envelope([Segment(type=0x05, sub=sub, payload=bytes([0x55 if on else 0xAA]))], seq=seq)


def now_playing_text(title: str, artist: str, album: str, seq: int = 0) -> bytes:
    # ASCII inputs only: the Swift side folds through String.dashSafe first.
    if not title:
        album, title, artist = "", "Now Playing", ""
    payload = album[:19].encode() + b"\x00" + title[:19].encode() + b"\x00" + artist[:19].encode()
    return build_envelope([Segment(type=0x05, sub=0x0D, payload=payload)], seq=seq)


def music_update(now, last) -> list[bytes]:
    """Mirror of `K1GPacket.makeMusicUpdate`; `now`/`last` are
    (title, artist, album, playing) tuples or None. seq kept at 0."""
    if now == last:
        return []
    if now is None:
        return [music_flag(0x17, False)]
    out = []
    if last is None or last[:3] != now[:3]:
        out += [music_flag(0x17, True), now_playing_text(*now[:3]), music_flag(0x58, False)]
    if last is None or last[3] != now[3]:
        out += [music_flag(0x17, True), music_flag(0x19, now[3])]
    return out


# --- Pinned frames at seq 0 --------------------------------------------------

HDR = "0016000200000000020100054B31472000"
PINNED_SOURCE_ON = bytes.fromhex(HDR + "0517000155")
PINNED_SOURCE_OFF = bytes.fromhex(HDR + "05170001AA")
PINNED_PLAYING = bytes.fromhex(HDR + "0519000155")
PINNED_PAUSED = bytes.fromhex(HDR + "05190001AA")
PINNED_NO_ART = bytes.fromhex(HDR + "05580001AA")
# album "Album", title "Song", artist "Artist": 17 B payload, outer_len 0x26.
PINNED_TEXT = bytes.fromhex(
    "0026000200000000020100054B31472000050D0011416C62756D00536F6E6700417274697374"
)
# No title -> "Now Playing" with album and artist empty.
PINNED_TEXT_NO_TITLE = bytes.fromhex(
    "0022000200000000020100054B31472000050D000D004E6F7720506C6179696E6700"
)


def test_flag_frames_are_pinned():
    assert music_flag(0x17, True) == PINNED_SOURCE_ON
    assert music_flag(0x17, False) == PINNED_SOURCE_OFF
    assert music_flag(0x19, True) == PINNED_PLAYING
    assert music_flag(0x19, False) == PINNED_PAUSED
    assert music_flag(0x58, False) == PINNED_NO_ART


def test_connect_burst_packet_7_is_the_source_off_flag():
    # Captured connect burst packet 7 (seq 06) == our `05 17 AA` at seq 06,
    # which is why the dash starts every connection at "no music source".
    assert music_flag(0x17, False, seq=6) == bytes.fromhex("0016000200000000020100054b3147200605170001aa")
    assert '"0016000200000000020100054b3147200605170001aa"' in _src("Tripper/K1GPacket.swift")


def test_text_frame_layout():
    assert now_playing_text("Song", "Artist", "Album") == PINNED_TEXT
    assert now_playing_text("", "Artist", "Album") == PINNED_TEXT_NO_TITLE
    seg = decode_packet(PINNED_TEXT)[0]
    assert (seg.type, seg.sub) == (0x05, 0x0D)
    # album, title, artist, NUL-separated, no trailing NUL.
    assert seg.payload.split(b"\x00") == [b"Album", b"Song", b"Artist"]


def test_text_fields_cut_to_19_chars():
    long = "x" * 30
    seg = decode_packet(now_playing_text(long, long, long))[0]
    assert [len(f) for f in seg.payload.split(b"\x00")] == [19, 19, 19]


def test_update_sequence_and_dedupe():
    song = ("Song", "Artist", "Album", True)
    # First song after connect: source + text + no-art, then source + playing.
    assert music_update(song, None) == [
        PINNED_SOURCE_ON, PINNED_TEXT, PINNED_NO_ART, PINNED_SOURCE_ON, PINNED_PLAYING,
    ]
    assert music_update(song, song) == []
    # Pause only: source + paused, no text resend.
    assert music_update(song[:3] + (False,), song) == [PINNED_SOURCE_ON, PINNED_PAUSED]
    # New song, same play state: source + text + no-art only.
    assert music_update(("B", "Artist", "Album", True), song)[0] == PINNED_SOURCE_ON
    assert len(music_update(("B", "Artist", "Album", True), song)) == 3
    # Music gone (or permission revoked): source off only.
    assert music_update(None, song) == [PINNED_SOURCE_OFF]
    # Nothing playing right after connect: nothing to send (burst said AA).
    assert music_update(None, None) == []


# --- Swift drift guards ------------------------------------------------------

def test_swift_builders_match_mirror():
    src = _src("Tripper/K1GPacket.swift")
    assert "payload: Data([on ? 0x55 : 0xAA])" in src
    assert "sub: 0x0D, payload: payload" in src
    assert "s.dashSafe.prefix(19)" in src
    assert 'hasTitle ? np.title : "Now Playing"' in src
    body = src.split("static func makeMusicUpdate(", 1)[1].split("\n    }\n", 1)[0]
    assert "guard now != last else { return [] }" in body
    # Order: 05 17 55 always precedes 05 0D and 05 19; 05 58 follows 05 0D.
    i17, i0d, i58 = body.index("sub: 0x17, true"), body.index("makeNowPlayingText"), body.index("sub: 0x58, false")
    assert i17 < i0d < i58
    j17 = body.index("sub: 0x17, true", i58)
    assert j17 < body.index("sub: 0x19, now.playing")


def test_swift_resets_dedupe_on_connect_and_sends_only_when_connected():
    src = _src("Tripper/BikeLink.swift")
    flow = src.split("private func runConnectFlow(", 1)[1].split("let s = DashSocket(", 1)[0]
    assert "lastMusic = nil" in flow
    send = src.split("func sendMusic(", 1)[1].split("\n    }\n", 1)[0]
    assert "guard state == .connected, let s = socket else { return }" in send
    assert send.index("lastMusic = now") < send.index("try await s.send(p)")


def test_swift_music_source_never_prompts_and_rides_heartbeat():
    media = _src("Tripper/DashMediaControl.swift")
    assert "MPMediaLibrary.authorizationStatus() == .authorized" in media
    assert "requestAuthorization" not in media
    assert "MPMusicPlayerControllerNowPlayingItemDidChange" in media
    assert "MPMusicPlayerControllerPlaybackStateDidChange" in media
    assert "beginGeneratingPlaybackNotifications()" in media
    app = _src("App/AppStatus.swift")
    tele = app.split("bikeLink.telemetryProvider = {", 1)[1].split("\n        }\n", 1)[0]
    assert "await self?.syncDashMusic()" in tele
    assert "dashMediaControl.onChange = { [weak self] in self?.syncDashMusic() }" in app
    assert "wireDashMusic()" in app.split("wireDashButtons()\n", 1)[1][:40]


def test_swift_leaves_other_apps_audio_alone_and_retries_failed_sends():
    # PR #280 review round 1: (1) play/pause must not resume a stale Music
    # item over Spotify & co., (3) nor show it on the dash, (2) a send that
    # failed marks the dash state unknown, so the next heartbeat tick
    # re-sends the full state, "no source" (05 17 AA) included.
    media = _src("Tripper/DashMediaControl.swift")
    toggle = media.split("func togglePlayPause()", 1)[1].split("\n    }\n", 1)[0]
    assert toggle.index("guard ownsMusicNow() else {") < toggle.index("player.play()")
    assert "otherAudioPlaying: AVAudioSession.sharedInstance().isOtherAudioPlaying" in media
    owns = media.split("static func ownsMusic(", 1)[1].split("\n    }\n", 1)[0]
    assert "state == .playing || playedRecently || !otherAudioPlaying" in owns
    now = media.split("func nowPlaying()", 1)[1].split("\n    }\n", 1)[0]
    assert "ownsMusicNow()" in now
    # Bike log 2026-12-06: the pause fade read as other audio and the dash
    # flashed "no source" after every dash pause. A grace after playing.
    own_now = media.split("private func ownsMusicNow()", 1)[1].split("\n    }\n", 1)[0]
    assert "|| (lastState == .playing && Date().timeIntervalSince(lastPlayingAt) < Self.fadeGrace) {" in own_now
    assert own_now.index("lastPlayingAt = Date()") < own_now.index("lastState = state")
    assert "Date().timeIntervalSince(lastPlayingAt) < Self.fadeGrace" in own_now
    assert "static let fadeGrace: TimeInterval = 2" in media
    send = _src("Tripper/BikeLink.swift").split("func sendMusic(", 1)[1].split("\n    }\n", 1)[0]
    catch = send[send.index("} catch {"):]
    assert "musicUnknown = true" in catch
    assert "if musicUnknown && now == nil {" in send
    assert "last: musicUnknown ? nil : lastMusic" in send
    assert send.index("lastMusic = now") < send.index("musicUnknown = false")
    flow = _src("Tripper/BikeLink.swift").split("private func runConnectFlow(", 1)[1].split("let s = DashSocket(", 1)[0]
    assert "musicUnknown = false" in flow


def test_swift_music_observer_runs_on_main_without_a_task():
    # A `Task { @MainActor in self?... }` inside the observer captures the
    # weak `self` var in concurrently-executing code (Swift 6 error, Xcode
    # warning on 1.2.0 build 2). The observer is on `queue: .main`, so assume
    # the main actor instead, like DeviceTelemetry.
    media = _src("Tripper/DashMediaControl.swift")
    init = media.split("init() {", 1)[1].split("\n    }\n", 1)[0]
    assert "queue: .main) { [weak self] _ in" in init
    assert "MainActor.assumeIsolated { self?.onChange?() }" in init
    assert "Task {" not in init
