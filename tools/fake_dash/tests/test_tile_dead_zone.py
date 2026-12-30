"""
Map tiles through a dead zone: composites with missing tiles are baked again,
nothing is fetched once the ride ended. The fetch queue, its back-off and the
retry rules are Swift tests (`TileFetchQueueTests`); this is the wiring.
"""

from __future__ import annotations

import pathlib

from tests.swift_source import decl_body, strip_comments

APP = pathlib.Path(__file__).resolve().parents[3] / "TripperDashPP"


def _src(rel):
    return strip_comments((APP / rel).read_text(encoding="utf-8"))


CACHE, VIEW = _src("Map/RouteTileCache.swift"), _src("Map/MapViewSource.swift")


def test_cache_repairs_and_retires():
    ext = decl_body(CACHE, "func extend(")
    assert "!inFlight.contains($0) && Self.needsBake(" in ext
    bake = decl_body(CACHE, "private func bakeAnchors(")
    assert "retryAt[idx] = complete ? nil : Date().addingTimeInterval(Self.repairRetrySeconds)" in bake
    comp = decl_body(CACHE, "nonisolated private static func composite(")
    assert comp.index("guard want.rank != nil else { return nil }") < comp.index("guard came else { return nil }") \
        < comp.index("repairing.isEmpty || missing.count < repairing.count else { return nil }") < comp.index("stitch(")
    assert "didSet { window.move(to: lastRiderRouteOffset) }" in CACHE
    pos = decl_body(CACHE, "func ensurePositionFallback(")
    assert "Self.needsBake(missing: tile.missing.count, retryAt: positionRetryAt, now: Date())" in pos
    assert "positionRetryAt = Self.positionRetry(repairing: !missing.isEmpty, " \
        "missing: baked?.tile.missing.count, now: Date())" in pos

    install = decl_body(VIEW, "func setTileCache(")
    assert "if cache == nil || currentRoute == nil {" in install
    assert "RouteTileCache.retireAll(except: [cache, finePositionCache, coarsePositionCache])" in install
    for c in ("routeTileCache", "coarseTileCache", "fineTileCache", "coarsePositionCache", "finePositionCache"):
        assert f"retire(oldValue, for: {c})" in VIEW, c
    for fn, guard in (("private func ensureCoarseLayer(", "!coarse.isRetired"),
                      ("private func buildFineLayer(", "!fine.isRetired"),
                      ("private func performStyleRebake(", "!fresh.isRetired"),
                      ("private func performPendingRebake(", "!fresh.isRetired")):
        assert guard in decl_body(VIEW, fn), fn
    # The ride's end reaches it on every way out.
    picker = _src("UI/MapPickerView.swift")
    for fn in ("private func stopNavigation(", "private func finishArrival("):
        assert "status.mapViewSource.setTileCache(nil)" in decl_body(picker, fn), fn
    assert "mapViewSource.setTileCache(nil)" in decl_body(_src("App/AppStatus.swift"), "func stopFreeRide(")


def test_style_switch_waits_for_a_map_as_whole_as_the_old_one():
    # Free ride / followed track, then navigation. Both swap only past the
    # comparison and try again after a pause.
    worse = "keepsOld(old, over: fresh, at: rider)"
    pause = "Task.sleep(for: .seconds(RouteTileCache.repairRetrySeconds))"
    free = decl_body(VIEW, "private func restyleCurrentRoute(")
    assert free.index("while true {") < free.index(worse + " else { break }") < free.index(pause) \
        < free.index("setTileCache(fresh)")
    nav = decl_body(VIEW, "private func performStyleRebake(")
    assert nav.index("while true {") < nav.index(worse + " else { break }") \
        < nav.index("await fresh.extend(near: rider)") < nav.index(pause) < nav.index("routeTileCache = fresh")
    # A newer switch ends the older one's loop, and nothing is kept after it.
    for body in (free, nav):
        assert "restyling === fresh" in body[body.index("while true {"):body.index(pause)]
        assert "defer { if restyling === fresh { restyling = nil } }" in body


def test_a_fine_tile_with_holes_does_not_cover_a_whole_base_tile():
    frame = decl_body(VIEW, "private func drawTileCacheFrame(")
    i = frame.index("if activeLayer == .fine, drawCache === cache, let fine = picked?.0, !fine.missing.isEmpty,")
    assert "whole.0.missing.isEmpty {" in frame[i:i + 400] and "picked = whole" in frame[i:i + 500]
    # The hint stays the fine layer's own, or the two would alternate.
    hint = frame.index("let layerHint = picked?.1 ?? 0")
    assert frame.index("var picked = cache.nearestTile(") < hint < frame.index("picked = base.nearestTile(")
    assert "lastTileHintIndex = layerHint" in frame[i:]
    layer = decl_body(VIEW, "private func positionLayerTile(")
    assert "activeLayer != .fine || tile.missing.isEmpty || routeTileCache?.holes(near: rider) != 0" in layer
