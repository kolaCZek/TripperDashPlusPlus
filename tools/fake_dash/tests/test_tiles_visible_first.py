"""Ride start: what the dash shows is fetched and published first.

A) `OSMTileFetcher` and `CompositeGate` serve what is on the dash now before
   the look-ahead; the rider-centred bake (`ensurePositionFallback`, which
   also feeds the z=16/z=13 position caches) is the only such caller.
B) The ride-start `prerender` bakes the route row of the first
   `firstBatchMeters` as its own batch (published at batch end), fires
   `firstBatch` (the picker starts the fine layer there), then the rest.
"""

from __future__ import annotations

from pathlib import Path

from tests.swift_source import decl_body, strip_comments

APP = Path(__file__).resolve().parents[3] / "TripperDashPP"


def _src(rel: str) -> str:
    return strip_comments((APP / rel).read_text(encoding="utf-8"))


def _serves_urgent_first(body: str) -> None:
    # Leading space: " waiters." never matches inside "urgentWaiters.".
    assert body.index("urgentWaiters.removeFirst().resume()") < body.index(" waiters.removeFirst()")
    assert body.index("if !urgentWaiters.isEmpty") < body.index("} else if !waiters.isEmpty")


def test_fetcher_and_stitch_gate_serve_urgent_first():
    fetcher = _src("Map/OSMTileFetcher.swift")
    # Around the rider ranks before every tile along the route
    # (order and drops: test_tile_dead_zone).
    rank = decl_body(fetcher, "func rank(offset: Double?, row: Int)")
    assert "guard let offset else { return -1 }" in rank
    release = decl_body(fetcher, "private func releaseSlot(")
    # The slot is handed to the woken waiter, never freed in between.
    assert "waiters.remove(at: best.index).cont.resume(returning: true)" in release
    assert release.rstrip().endswith("inFlight -= 1\n        }\n    }")
    assert decl_body(fetcher, "private func waitForSlot(").count("inFlight += 1") == 1
    # A request joining a queued fetch of the same tile can move it forward.
    fetch = decl_body(fetcher, "func fetch(style: MapStyle, z: Int, x: Int, y: Int, want: TileWant)")
    assert fetch.index("wants[key, default: []].append(want)") \
        < fetch.index("if let existing = inFlightTasks[key] { return try await existing.value }")
    cache = _src("Map/RouteTileCache.swift")
    _serves_urgent_first(decl_body(cache, "func release("))
    assert "if urgent { urgentWaiters.append(cont) } else { waiters.append(cont) }" in decl_body(cache, "func acquire(")


def test_only_the_rider_bake_is_urgent():
    cache = _src("Map/RouteTileCache.swift")
    comp = decl_body(cache, "nonisolated private static func composite(")
    assert comp.count("want: want)") == 2
    assert "CompositeGate.shared.acquire(urgent: urgent)" in comp
    pos = decl_body(cache, "func ensurePositionFallback(")
    assert "urgent: true" in pos and "want: TileWant(window: window)," in pos      # no offset
    # The corridor bakes wait their turn by distance ahead.
    bake = decl_body(cache, "private func bakeAnchors(")
    assert "urgent" not in bake
    assert bake.count("TileWant(window: window, offset: allAnchors[i].routeOffsetMeters, "
                      "row: allAnchors[i].lateralRow)") == 2
    assert cache.count("urgent: true") == 1


def test_ride_start_bakes_the_visible_route_row_first():
    cache = _src("Map/RouteTileCache.swift")
    pre = decl_body(cache, "func prerender(\n        route: MKPolyline,\n        firstBatch:")
    first = pre.index("allAnchors[$0].lateralRow == 0")
    assert "allAnchors[$0].routeOffsetMeters <= Self.firstBatchMeters" in pre[first:first + 200]
    b1 = pre.index("await bakeAnchors(at: first, progress: nil)")
    fired = pre.index("firstBatch?()")
    b2 = pre.index("await bakeAnchors(at: rest, progress: progress)")
    assert first < b1 < fired < b2
    # Nothing `extend` already baked or queued is baked twice.
    assert "bakedTileByIndex[$0] == nil && !inFlight.contains($0)" in pre[fired:b2]
    picker = _src("UI/MapPickerView.swift")
    bake = decl_body(picker, "private func prerenderRouteTiles(")
    cb = bake.index("firstBatch: {")
    assert cb < bake.index("status.mapViewSource.isInstalled(cache)") \
        < bake.index("status.mapViewSource.startFineLayer()") < bake.index("}) { _ in }")
    # Not a re-install: that would drop an already-baked coarse layer.
    assert "buildLayers: true" not in bake
