"""Baked composites far behind the rider are evicted (review C2).

`RouteTileCache` never pruned: every composite baked on a ride (~0.65-0.9 MB
PNG each measured, three layers) stayed in `bakedTileByIndex` / `tiles` until the
route changed. `bakeAnchors` now drops anchors more than `evictBehindMeters`
behind `lastRiderRouteOffset` before its route-order rebuild, so `tiles`,
`tileRowKind` and `tileAnchorIndex` (all rebuilt from `bakedTileByIndex`)
stay parallel, and it drops their decoded images from `imageCache`.

Python mirror of the eviction + rebuild, plus a drift guard pinning the
Swift to it.
"""

from __future__ import annotations

import pathlib
import re

from tests.swift_source import decl_body, strip_comments

CACHE = pathlib.Path(__file__).resolve().parents[3] / "TripperDashPP/Map/RouteTileCache.swift"


def _src() -> str:
    return strip_comments(CACHE.read_text(encoding="utf-8"))


def _const(name: str) -> float:
    m = re.search(rf"static let {name}: CLLocationDistance = ([\d_]+)", _src())
    assert m, name
    return float(m.group(1).replace("_", ""))


def evict_and_rebuild(baked, anchors, image_cache, rider_offset):
    """Mirror of the tail of `bakeAnchors`. `anchors[i]` = (routeOffset,
    lateralRow); `baked` = {anchor index: tile}; `image_cache` = set of
    anchor indices with a decoded image."""
    evict_before = rider_offset - _const("evictBehindMeters")
    evict_after = rider_offset + _const("rollingLookaheadMeters") + _const("evictBehindMeters")
    evicted = [i for i in baked if not evict_before <= anchors[i][0] <= evict_after]
    for i in evicted:
        del baked[i]
        image_cache.discard(i)
    order = sorted(baked, key=lambda i: (anchors[i][0], anchors[i][1]))
    tiles = [baked[i] for i in order]
    row_kind = [anchors[i][1] for i in order]
    return evicted, tiles, row_kind, order


def _corridor(km: float):
    anchors = []
    for k in range(int(km * 1000 / 700) + 1):
        for row in (0, -1, 1):
            anchors.append((k * 700.0, row))
    return anchors


def test_eviction_drops_only_far_behind_and_keeps_arrays_parallel():
    anchors = _corridor(20)       # to within the limit ahead of a rider at 10 km
    baked = {i: f"tile{i}" for i in range(len(anchors))}
    image_cache = set(baked)
    rider = 10_000.0

    evicted, tiles, row_kind, anchor_index = evict_and_rebuild(baked, anchors, image_cache, rider)

    assert evicted, "a rider 10 km in must shed the start of the route"
    keep_from = rider - _const("evictBehindMeters")
    assert all(anchors[i][0] < keep_from for i in evicted)
    assert all(anchors[i][0] >= keep_from for i in anchor_index)
    assert not image_cache & set(evicted)
    assert len(tiles) == len(row_kind) == len(anchor_index) == len(baked)
    assert tiles == [f"tile{i}" for i in anchor_index]
    assert row_kind == [anchors[i][1] for i in anchor_index]


def test_nothing_the_renderer_can_still_pick_is_evicted():
    """The snap can put the rider up to `snapBackwardWindow` back, and a drawn
    tile can be up to `maxTileCentreDistance` away; `extend` re-bakes from
    `rollingTrailMeters` back. All must sit inside the kept window, or a tile
    is evicted while still in use (or evicted and re-baked every pass)."""
    for name in ("snapBackwardWindow", "maxTileCentreDistance", "rollingTrailMeters"):
        assert _const(name) < _const("evictBehindMeters"), name
    # Review L2: a false forward snap (route passing near itself, C3 not
    # fixed) can put `lastRiderRouteOffset` up to `snapForwardWindow` ahead
    # of the real rider; the tiles within `maxTileCentreDistance` of the
    # real position must survive it.
    assert _const("evictBehindMeters") >= _const("snapForwardWindow") + _const("maxTileCentreDistance")

    # Nor may the limit ahead reach the windows baked there: the fast start's
    # and the rolling one.
    ahead = _const("rollingLookaheadMeters") + _const("evictBehindMeters")
    m = re.search(r"static let initialBakeAheadMeters: CLLocationDistance = ([\d_]+)", _src())
    fast_start = float(m.group(1).replace("_", ""))
    assert max(fast_start, _const("rollingLookaheadMeters")) < ahead

    anchors = [a for a in _corridor(20) if a[0] <= fast_start]
    baked = {i: i for i in range(len(anchors))}
    rider = 0.0
    evicted, *_ = evict_and_rebuild(baked, anchors, set(), rider)
    assert evicted == [], "the start of a ride evicts nothing"


def test_tiles_far_ahead_go_when_the_corridor_goes_back():
    """A corridor that jumped ahead and came back (`riderOffset`) must not
    keep the stretch it left: nothing else would ever drop it."""
    anchors = _corridor(60)
    baked = {i: i for i, a in enumerate(anchors) if 38_000 <= a[0] <= 45_000}
    held = set(baked)
    evicted, tiles, *_ = evict_and_rebuild(baked, anchors, set(), 10_000.0)
    assert set(evicted) == held and tiles == []


def test_swift_bake_anchors_matches_mirror():
    body = decl_body(_src(), "private func bakeAnchors(")
    evict = body.index("let evictBefore = lastRiderRouteOffset - Self.evictBehindMeters")
    rebuild = body.index("let sortedIdxs = bakedTileByIndex.keys.sorted")
    assert evict < rebuild
    block = body[evict:rebuild]
    assert "let evictAfter = lastRiderRouteOffset + Self.rollingLookaheadMeters + Self.evictBehindMeters" in block
    assert "return o < evictBefore || o > evictAfter" in block
    assert "guard let gone = bakedTileByIndex.removeValue(forKey: idx) else { continue }" in block
    assert "imageCache.removeObject(forKey: RouteTileSnapshot.imageKey(anchor: idx, tile: gone))" in block
    # The three parallel arrays still all come from the same sorted keys.
    tail = body[rebuild:]
    assert "tiles = sortedIdxs.map { bakedTileByIndex[$0]! }" in tail
    assert "tileRowKind = sortedIdxs.map { allAnchors[$0].lateralRow }" in tail
    assert "tileAnchorIndex = sortedIdxs" in tail
    assert "tiles.reduce(0) { $0 + $1.jpeg.count }" in tail


def test_false_forward_snap_keeps_tiles_around_the_real_rider():
    """Review L2: the snap jumps 5 km ahead on a loop; the real rider is
    still at 10 km, so every tile within 1.8 km of 10 km must stay baked."""
    anchors = _corridor(30)
    baked = {i: i for i in range(len(anchors))}
    real = 10_000.0
    false_snap = real + _const("snapForwardWindow")
    evicted, *_ = evict_and_rebuild(baked, anchors, set(), false_snap)
    reach = _const("maxTileCentreDistance")
    needed = [i for i, a in enumerate(anchors) if abs(a[0] - real) <= reach]
    assert needed and not set(needed) & set(evicted)
