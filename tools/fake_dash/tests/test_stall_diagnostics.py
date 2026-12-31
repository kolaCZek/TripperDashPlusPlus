"""
Stall diagnostics: when the dash picture freezes, the ride log has to say
which stage stopped. Each stage logs one line, only when it stalls:

    fix gap N s        LocationService   GPS fixes > 1.5 s apart
    render stall N ms  MapViewSource     render ticks > 500 ms apart
    rtp gap N ms       RtpStreamer       coded frames sent > 750 ms apart
    dash rx gap N ms   DashSocket        nothing from the dash for > 2 s

These guards keep a refactor from silently dropping a line, and keep each
threshold above the stage's normal cadence (so a healthy ride logs nothing).
"""

from __future__ import annotations

import pathlib
import re

from tests.swift_source import decl_body, strip_comments

APP = pathlib.Path(__file__).resolve().parents[3] / "TripperDashPP"


def _src(rel: str) -> str:
    return strip_comments((APP / rel).read_text(encoding="utf-8"))


def _fps() -> int:
    return int(re.search(r"let targetFps = (\d+)", _src("Map/MapViewSource.swift")).group(1))


def test_render_stall_logged_in_render_loop():
    src = _src("Map/MapViewSource.swift")
    loop = decl_body(src, "private func startTimer()")
    assert 'log.notice("render stall' in loop
    assert "if gapMs > Self.renderStallLogMs {" in loop
    # The previous tick time must be recorded after the check, or the
    # line never fires (nil) / always measures 0.
    assert loop.index("if let lastTickAt {") < loop.index("lastTickAt = tickAt") < loop.index("await self?.tickOnMain()")
    ms = int(re.search(r"static let renderStallLogMs = (\d+)", src).group(1))
    # Two frame slots: one late tick is jitter, two is a stall.
    assert ms == 2 * 1000 // _fps(), ms


def test_missing_frame_is_logged_once_per_run():
    tick = decl_body(_src("Map/MapViewSource.swift"), "private func tickOnMain()")
    miss = tick[tick.index("guard let buffer = rendered else {"):]
    assert re.search(r'if framesMissed == 0 \{\s*log\.error\("render produced no frame', miss)
    assert "framesMissed += 1" in miss[: miss.index("return")]
    assert "framesMissed = 0" in miss[miss.index("return"):]


def test_slow_render_logged_with_mode_and_source():
    """A render over its 250 ms slot names 3D/flat and the drawn layer, so a
    ride log tells which path made the dash stutter (3D frame ~0.75 s)."""
    src = _src("Map/MapViewSource.swift")
    tick = decl_body(src, "private func tickOnMain()")
    i = tick.index("rendered = frame.buffer")
    assert i < tick.index("let renderMs = frame.renderMs") < tick.index("guard let buffer = rendered else {")
    # Timed around the pixel work itself, on the render queue.
    render = decl_body(src, "func render()")
    assert re.search(r"let t0 = CACurrentMediaTime\(\)\s*buffer = renderMapViewToPixelBuffer\(\)\s*"
                     r"renderMs = Int\(\(CACurrentMediaTime\(\) - t0\) \* 1000\)", render)
    assert "if renderMs > 1000 / targetFps {" in tick
    assert re.search(r'log\.notice\("render \\\(renderMs.*3D=\\\(frame\.activeGround != nil.*self\.drawnSource', tick)


def test_rtp_gap_logged_per_frame():
    src = _src("Stream/RtpStreamer.swift")
    handle = decl_body(src, "func handle(_ nal: EncodedNAL)")
    assert 'log.notice("rtp gap' in handle
    assert "if let frameGap, frameGap > Self.rtpGapLogSeconds {" in handle
    # Measured between frames only — SPS/PPS NALs ride with an IDR.
    assert re.search(r"if isFrame \{\s*if let last = lastFrameUptime \{ gap = now - last \}\s*lastFrameUptime = now", handle)
    # A send path that never recovers is reported when the stream stops.
    end = decl_body(src, "func end()")
    assert 'log.notice("rtp gap' in end and "(at stop)" in end
    assert "pending > Self.rtpGapLogSeconds" in end
    # `end()` runs twice per stream (stop, then deinit): only the live call
    # logs, or a flushed NAL shows as a phantom stream / a stale gap.
    assert "let live = connection != nil" in end
    assert "live && stats.frames > 0" in end
    assert "return (live ? lastFrameUptime" in end
    secs = float(re.search(r"static let rtpGapLogSeconds: TimeInterval = ([\d.]+)", src).group(1))
    assert secs > 1.0 / _fps() * 2, secs  # above the render-stall slot
    # Reset per stream, or the first frame after a restart logs the pause.
    assert "lastFrameUptime = nil" in decl_body(src, "func begin(connection: NWConnection")


def test_dash_rx_gap_logged_on_receive():
    src = _src("Tripper/DashSocket.swift")
    assert src.count('log.notice("dash rx gap') == 2
    assert "ms (at stop)" in decl_body(src, "func cancel()")   # one that never ended
    assert "rxGap > 2 * K1G.heartbeatInterval" in src
    # Not on the first datagram: socket creation → first RX is the handshake.
    assert "rxDatagramCount > 1, rxGap" in src


def test_fix_gap_still_logged():
    assert 'log.info("fix gap' in _src("App/LocationService.swift")


def test_frame_reuse_is_wired_to_every_setter_and_bounded():
    """A frame is re-sent instead of re-rendered only when nothing visible
    changed. Every public setter that changes what a frame shows must mark it
    dirty, or the dash freezes on stale content; and no frame is older than
    `frameMaxAge` whatever else is missed."""
    src = _src("Map/MapViewSource.swift")
    for fn in ("applyZoomButton", "setTileCache", "setCurrentRoute", "setMapStyle", "setRoutePolyline",
               "setFullRoute", "setTraveled", "setRouteAhead", "setAlternativeRoutes", "setNavOverlay",
               "setRideProgress", "setWeatherAlert", "showNotice", "setSpeedSection", "setSpeedCameras", "setRoadHazards",
               "setSpeedLimits", "setSpeedLimitConfig", "setFollowedTrack", "setTrackBackLine"):
        body = decl_body(src, f"func {fn}(")
        assert "frameDirty = true" in strip_comments(body), fn
    assert "frameDirty = true" in decl_body(src, "private func installSpeedLimits(")
    assert "frameDirty = true" in src[src.index("var perspectiveEnabled"):][:200]
    assert "frameDirty = true" in src[src.index("var bottomRow"):][:120]
    tick = decl_body(src, "private func tickOnMain()")
    reuse = tick[tick.index("let reuse ="):tick.index("let rendered:")]
    for must in ("!frameDirty", "inputs == lastInputs", "perspectiveSettled", "activeNotice == nil",
                 "zoomOsd == nil", "now - lastRenderAt < Self.frameMaxAge"):
        assert must in reuse, must
    assert re.search(r"frameMaxAge: CFTimeInterval = ([\d.]+)", src) and \
        float(re.search(r"frameMaxAge: CFTimeInterval = ([\d.]+)", src).group(1)) <= 1.0
    # A restarted stream must never be handed the previous stream's last frame.
    assert "lastBuffer = nil" in decl_body(src, "func start(onFrame:")
    assert "lastBuffer = nil" in decl_body(src, "func stop()")
    # A failed render must not consume the pending change: cleared before the
    # render is awaited (a setter firing meanwhile dirties it again), set again
    # when no frame came out.
    assert tick.index("frameDirty = false") < tick.index("await withCheckedContinuation")
    assert re.search(r"if let rendered \{[^}]*\} else \{ frameDirty = true \}", tick)
    # A cache that swaps tiles without changing their number still counts as changed.
    rc = _src("Map/RouteTileCache.swift")
    assert "var tiles: [RouteTile] = [] { didSet { generation &+= 1 } }" in rc
    assert "var positionFallbackTile: RouteTile? { didSet { generation &+= 1 } }" in rc
    assert "generation = cache.generation" in src


def test_only_rows_the_sky_fully_covers_are_skipped():
    """The camera (`eachRow`) starts a few rows above `opaqueRow` (the sky blur reads 4 rows
    up). The sky weight must be 1 above that line, or skipped rows would show."""
    d = (APP / "Map/DashPerspective.swift").read_text(encoding="utf-8")
    assert "for y in max(0, Int(opaqueRow) - 5)..<h {" in strip_comments(d)
    k = float(re.search(r"var opaqueRow: Double \{ skyBand \* ([\d.]+) \}", d).group(1))
    gain, power = (float(x) for x in re.search(r"min\(1, ([\d.]+) \* pow\(t, ([\d.]+)\)\)", d).groups())
    assert gain * (1 - k) ** power >= 1.0, "sky not opaque at opaqueRow"


def test_partial_frame_tick_window_logged_at_stop():
    # The seconds before a drop: render / thermal numbers, once per stop.
    src = _src("Map/MapViewSource.swift")
    stop = decl_body(src, "func stop()")
    assert "if renderedFrames + reusedFrames > 0 { logTickWindow() }" in stop
    assert "renderedFrames = 0; reusedFrames = 0" in decl_body(src, "private func logTickWindow()")
