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


def test_free_ride_palette_switch_without_signal_is_tried_again():
    restyle = decl_body(VIEW, "private func restyleCurrentRoute(")
    kept = restyle[restyle.index("guard fresh.positionFallbackTile != nil || old.positionFallbackTile == nil else {"):]
    assert kept.index("Task.sleep(for: .seconds(RouteTileCache.repairRetrySeconds))") \
        < kept.index("routeTileCache === old { restyleCurrentRoute() }") < kept.index("setTileCache(fresh)")
