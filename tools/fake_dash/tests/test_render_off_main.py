"""The dash frame renders off the main actor (1.2.0).

`MapViewSource.tickOnMain` used to run the whole CGContext composite on the
main thread, 4x/s (33-57 ms a frame in the field: the GUI froze that long).
Now the main actor copies the render state into a `MapFrame`, the frame
renders on the source's serial `queue`, and the main actor applies what comes
back. A regression back to main never fails to compile; it only shows up as
UI stalls on a ride, so pin the shape here.
"""

from __future__ import annotations

import pathlib
import re

from tests.swift_source import decl_body, strip_comments

APP = pathlib.Path(__file__).resolve().parents[3] / "TripperDashPP"
SRC = strip_comments((APP / "Map/MapViewSource.swift").read_text(encoding="utf-8"))


def _frame_code() -> str:
    """The MapFrame class plus every extension of it."""
    found = re.finditer(r"^(?:nonisolated )?(?:final class|extension) MapFrame\b", SRC, re.M)
    return "\n".join(decl_body(SRC[m.start():], m.group(0)) for m in found)


def test_frame_and_its_draw_code_are_nonisolated():
    assert "nonisolated final class MapFrame: @unchecked Sendable {" in SRC
    assert re.search(r"^extension MapFrame\b", SRC, re.M) is None, "a plain extension is @MainActor"
    assert SRC.count("nonisolated extension MapFrame {") >= 5
    assert "nonisolated final class RenderScratch: @unchecked Sendable {" in SRC
    cache = (APP / "Map/RouteTileCache.swift").read_text(encoding="utf-8")
    assert "nonisolated final class RouteTileSnapshot: @unchecked Sendable {" in cache


def test_a_shared_screen_keeps_the_riders_map_tile_baked():
    # No map frame renders meanwhile, and only those ask for the tile around
    # the rider: without this a free ride's map comes back empty.
    tick = decl_body(SRC, "func tickOnMain(")
    share = tick[tick.index("screenShare?.frame("):tick.index("emit(shared.buffer)")]
    assert "keepRiderTileFresh()" in share
    keep = decl_body(SRC, "func keepRiderTileFresh(")
    assert "ensurePositionFallbackTile(near:" in keep and "positionCache(zoom:" in keep


def test_frame_never_bakes_or_hops_to_main():
    frame = _frame_code()
    assert "func drawTileCacheFrame(" in frame and "func compositePerspective(" in frame
    for banned in ("@MainActor", "Task {", "RouteTileCache(", "MainActor.assumeIsolated"):
        assert banned not in frame, banned


def test_tick_renders_on_the_queue_and_clears_dirty_before_the_await():
    tick = decl_body(SRC, "private func tickOnMain()")
    assert "renderMapViewToPixelBuffer()" not in tick
    assert re.search(r"await withCheckedContinuation \{[^}]*queue\.async \{ frame\.render\(\); done\.resume\(\) \}",
                     tick)
    assert tick.index("frameDirty = false") < tick.index("let frame = makeFrame()") \
        < tick.index("await withCheckedContinuation")
    # A late frame of a stopped / restarted stream is dropped before it is used.
    late = tick.index("guard generation == streamGeneration else { return }")
    assert tick.index("await withCheckedContinuation") < late < tick.index("apply(frame,")
    assert "streamGeneration &+= 1" in decl_body(SRC, "func start(onFrame:")
    assert "streamGeneration &+= 1" in decl_body(SRC, "func stop()")


def test_apply_starts_the_frames_bakes_unless_a_cache_was_installed_meanwhile():
    apply = decl_body(SRC, "private func apply(")
    guard = apply.index("guard tileInstallEpoch == epoch else { return }")
    for seam in ("activeLayer = f.activeLayer", "ensureCoarseLayer()",
                 "ensurePositionFallbackTile(near:", "positionCache(zoom:"):
        assert guard < apply.index(seam), seam
    for cache in ("routeTileCache", "coarseTileCache", "fineTileCache"):
        assert f"private var {cache}: RouteTileCache? {{ didSet {{ tileInstallEpoch &+= 1; " \
            f"retire(oldValue, for: {cache}) }} }}" in SRC, cache
    frame = _frame_code()
    assert "MapViewSource?" not in frame and "MapViewSource!" not in frame, "the frame must not reach back"
