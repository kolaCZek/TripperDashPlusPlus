"""Ride start: what the dash shows is fetched and published first.

A) `OSMTileFetcher` and `CompositeGate` serve an urgent lane before the
   normal FIFO; the rider-centred bake (`ensurePositionFallback`, which also
   feeds the z=16/z=13 position caches) is the only urgent caller.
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
    release = decl_body(fetcher, "private func releaseSlot(")
    _serves_urgent_first(release)
    # The slot is handed to the woken waiter, never freed in between.
    assert release.rstrip().endswith("inFlight -= 1\n        }\n    }")
    wait = decl_body(fetcher, "private func waitForSlot(")
    assert "if urgent { urgentWaiters.append(cont) } else { waiters.append((key, cont)) }" in wait
    assert wait.count("inFlight += 1") == 1
    assert "await waitForSlot(key: key, urgent: urgent)" in decl_body(fetcher, "private func fetchWithSlot(")
    # An urgent request joining a queued normal fetch of the same tile
    # promotes it.
    fetch = decl_body(fetcher, "func fetch(style: MapStyle, z: Int, x: Int, y: Int, urgent: Bool")
    dedupe = fetch.index("if let existing = inFlightTasks[key] {")
    assert "if urgent { promote(key) }" in fetch[dedupe:dedupe + 120]
    promote = decl_body(fetcher, "private func promote(")
    assert "urgentWaiters.append(waiters.remove(at: i).cont)" in promote
    # Not queued yet: the mark is picked up by `waitForSlot`, cleared at the end.
    assert "promotedKeys.insert(key)" in promote
    assert "let urgent = urgent || promotedKeys.contains(key)" in wait
    assert "if inFlightTasks[key] == task { inFlightTasks[key] = nil; promotedKeys.remove(key) }" in fetch
    cache = _src("Map/RouteTileCache.swift")
    _serves_urgent_first(decl_body(cache, "func release("))
    assert "if urgent { urgentWaiters.append(cont) } else { waiters.append(cont) }" in decl_body(cache, "func acquire(")


def test_only_the_rider_bake_is_urgent():
    cache = _src("Map/RouteTileCache.swift")
    comp = decl_body(cache, "nonisolated private static func composite(")
    assert "fetch(style: style, z: z, x: absX, y: absY, urgent: urgent)" in comp
    assert "CompositeGate.shared.acquire(urgent: urgent)" in comp
    assert "urgent: true" in decl_body(cache, "func ensurePositionFallback(")
    # The corridor bakes keep the default (normal) lane.
    assert "urgent" not in decl_body(cache, "private func bakeAnchors(")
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
