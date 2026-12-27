"""
Navigation's tile corridor goes on after a gap: no GPS in a long tunnel or on
a ferry, or a bake that took minutes without signal. The continuity gate
(5 km ahead of the last offset) lost the rider then, and the corridor stopped
baking until the next route change (no Swift compiler on the host).

A mirror of `RouteTileCache.riderOffset` (navigation), `resumeOffset`,
`extend` and the eviction of `bakeAnchors`; `resume=False` is the old rule.
`resumeOffset` itself is also a Swift test (`CorridorResumeTests`).
"""

from __future__ import annotations

import math
import re
from pathlib import Path

from tests.swift_source import decl_body, strip_comments

CACHE = Path(__file__).resolve().parents[3] / "TripperDashPP/Map/RouteTileCache.swift"

STRIDE, TRAIL, AHEAD, EVICT, CAP = 700.0, 500.0, 5000.0, 7000.0, 12
BACK_WIN, FWD_WIN = 1500.0, 5000.0
REACH, HOLD = 1800.0, 3000.0        # maxTileCentreDistance / snapToMainAnchor's default


def resume_offset(route, last, reach):
    """Mirror of `resumeOffset`; `route` = [(offset, metres from the rider)]."""
    best, in_stretch = None, False
    for offset, meters in route:
        if meters >= reach:
            if best is not None and best[0] > last:
                break
            in_stretch = False
            continue
        if in_stretch and best is not None and best[1] <= meters:
            continue
        best, in_stretch = (offset, meters), True
    return None if best is None else best[0]


def corridor(length, pos, fixes, resume=True):
    """`pos(offset)` -> (x, y) of the route. `fixes`: offsets the rider is
    seen at, or (x, y) points off the route. Returns, per fix, the corridor's
    offset and the metres to the nearest baked main tile, plus totals."""
    offsets = [i * STRIDE for i in range(int(length // STRIDE) + 1)]
    anchors = [(o, row) for row in (0, -1, 1) for o in offsets]
    baked, last, out = set(), 0.0, dict(at=[], tile=[], composites=0, peak=0, most=0)

    def snap(x, limit):
        near = [(math.dist(pos(o), x), o) for o in offsets if last - BACK_WIN <= o <= last + FWD_WIN]
        d, o = min(near, default=(math.inf, None))
        return o if d < limit else None

    pending = None

    def rider_offset(x):
        nonlocal pending
        if not resume:
            held = snap(x, HOLD)
            return last if held is None else held
        near = snap(x, REACH)
        if near is not None:
            pending = None
            return near
        found = resume_offset([(o, math.dist(pos(o), x)) for o in offsets], last, STRIDE)
        first, pending = pending, found
        if found is not None and first is not None and abs(found - first) <= 2 * STRIDE:
            pending = None
            return found
        held = snap(x, HOLD)
        return last if held is None else held

    for f in fixes:
        x = f if isinstance(f, tuple) else pos(f)
        last = rider_offset(x)
        missing = [i for i, (o, _) in enumerate(anchors)
                   if max(0.0, last - TRAIL) <= o <= last + AHEAD and i not in baked]
        missing = sorted(missing, key=lambda i: abs(anchors[i][0] - last))[:CAP]
        if missing:
            baked.update(missing)
            baked = {i for i in baked if last - EVICT <= anchors[i][0] <= last + AHEAD + EVICT}
        out["composites"] += len(missing)
        out["most"] = max(out["most"], len(missing))
        out["peak"] = max(out["peak"], len(baked))
        out["at"].append(last)
        out["tile"].append(min((math.dist(pos(anchors[i][0]), x) for i in baked if anchors[i][1] == 0),
                               default=math.inf))
    return out


def steps(a, b, step=40.0):
    return [a + step * k for k in range(int((b - a) // step) + 1)]


def straight(o):
    return (o, 0.0)


def out_and_back(o, turn=15_000.0):
    return (o, 0.0) if o <= turn else (2 * turn - o, 0.0)


LONG = 60_000.0


def test_the_corridor_goes_on_after_a_gap_of_any_length():
    for gap in (2_000, 5_000, 8_000, 12_000, 25_000):
        fixes = steps(0, 10_000) + steps(10_000 + gap, 50_000)
        after = len(steps(0, 10_000))
        new = corridor(LONG, straight, fixes)
        # From the second fix: a jump takes two that agree (2 s).
        assert max(new["tile"][after + 1:]) < REACH, gap
        # One cap's worth per pass, and what is held stays bounded.
        assert new["most"] <= CAP and new["peak"] <= 60, (gap, new["peak"])
        assert new["composites"] <= 3 * (LONG / STRIDE + 1), gap
    old = corridor(LONG, straight, steps(0, 10_000) + steps(20_000, 50_000), resume=False)
    assert old["tile"][-1] > 20_000             # it never came back


def test_a_bake_that_took_minutes_does_not_leave_the_corridor_at_the_start():
    # The first fix the cache gets is already 9 km into the route.
    assert corridor(LONG, straight, steps(9_000, 20_000))["tile"][-1] < REACH
    assert corridor(LONG, straight, steps(9_000, 20_000), resume=False)["tile"][-1] > 5_000


def test_out_and_back_goes_on_with_the_pass_the_rider_is_on():
    # A gap on the way out: the way back runs over the same road, and here it
    # even has the nearer anchor. The corridor stays on the first pass.
    # (Within 5 km of the turning point the gate itself may take either pass:
    # the same place, the same tiles.)
    seen = [(o, math.dist(out_and_back(o), out_and_back(9_000))) for o in (i * STRIDE for i in range(43))]
    assert min(seen, key=lambda a: a[1])[0] == 21_000 and resume_offset(seen, 1_000, STRIDE) == 9_100
    new = corridor(30_000, out_and_back, steps(0, 1_000) + steps(9_000, 12_000))
    assert max(new["at"]) <= 12_600 and new["tile"][-1] < REACH
    # Without a gap the whole ride goes exactly as before.
    ride = steps(0, 30_000)
    assert corridor(30_000, out_and_back, ride) == corridor(30_000, out_and_back, ride, resume=False)


def test_a_loop_or_a_crossing_does_not_jump_without_a_gap():
    r = LONG / (2 * math.pi)
    loop = lambda o: (r * math.sin(o / r), r * (1 - math.cos(o / r)))
    # A figure of eight crossing itself at offset 0, 30 km and 60 km.
    eight = lambda o: (r * math.sin(2 * math.pi * o / LONG), r / 2 * math.sin(4 * math.pi * o / LONG))
    for shape in (loop, eight):
        ride = corridor(LONG, shape, steps(0, LONG - 100))
        assert max(abs(b - a) for a, b in zip(ride["at"], ride["at"][1:])) <= 2 * STRIDE
        assert max(ride["tile"]) < REACH


def test_a_wrong_jump_ahead_is_taken_back():
    # Off the first leg by 2 km for a while, next to the second one: the
    # corridor may go there, and comes back with the rider, tiles and all.
    legs = lambda o: (o, 0.0) if o <= 25_000 else (50_000 - o, 2_300.0)
    ride = steps(0, 10_000) + [(10_000.0, 2_200.0)] * 5 + steps(10_000, 20_000)
    new = corridor(50_000, legs, ride)
    assert max(new["at"]) > 35_000               # it did jump
    assert abs(new["at"][-1] - 20_000) <= STRIDE and new["tile"][-1] < REACH
    assert new["peak"] <= 60


def test_one_wild_fix_does_not_move_the_corridor():
    legs = lambda o: (o, 0.0) if o <= 25_000 else (50_000 - o, 2_300.0)
    clean = corridor(50_000, legs, steps(0, 20_000))
    wild = corridor(50_000, legs, steps(0, 10_000) + [(10_000.0, 2_200.0)] + steps(10_000, 20_000))
    assert max(wild["at"]) <= max(clean["at"])


def test_off_the_route_the_corridor_holds_still():
    # Nowhere near any stretch: the reroute's job, nothing is baked meanwhile.
    away = [(10_000.0, float(y)) for y in range(0, 9_000, 40)]
    ride = corridor(LONG, straight, steps(0, 10_000) + away)
    assert abs(ride["at"][-1] - 10_000) <= STRIDE
    assert ride["composites"] == corridor(LONG, straight, steps(0, 10_000) + away[:1])["composites"]


def test_swift_matches_the_mirror():
    src = strip_comments(CACHE.read_text(encoding="utf-8"))
    rider = decl_body(src, "private func riderOffset(")
    nav = rider[:rider.index("return snapToMainAnchor(coord: coord, maxDistance: Self.trackSnapMeters)")]
    order = ("snapToMainAnchor(coord: coord, maxDistance: Self.maxTileCentreDistance) { pendingResume = nil return near }",
             "Self.resumeOffset(route, last: lastRiderRouteOffset, reach: anchorStride)",
             "if let resumed, let first, abs(resumed - first) <= 2 * anchorStride {",
             "return snapToMainAnchor(coord: coord) ?? lastRiderRouteOffset")
    nav = " ".join(nav.split())
    at = [nav.index(s) for s in order]
    assert at == sorted(at)
    assert "allAnchors.filter { $0.lateralRow == 0 }" in nav
    resume = re.sub(r"\s+", " ", decl_body(src, "nonisolated static func resumeOffset("))
    steps_ = ("guard anchor.meters < reach else {",
              "if let found = best, found.offset > last { break }",
              "inStretch = false continue }",
              "if inStretch, let found = best, found.meters <= anchor.meters { continue }",
              "best = anchor inStretch = true }",
              "return best?.offset")
    at = [resume.index(s) for s in steps_]
    assert at == sorted(at)
    for line in ("static let rollingLookaheadMeters: CLLocationDistance = 5000",
                 "static let rollingTrailMeters: CLLocationDistance = 500",
                 "static let evictBehindMeters: CLLocationDistance = 7_000",
                 "static let maxAnchorsPerExtend = 12",
                 "static let snapForwardWindow: CLLocationDistance = 5_000",
                 "static let snapBackwardWindow: CLLocationDistance = 1_500",
                 "nonisolated static let maxTileCentreDistance: CLLocationDistance = 1800",
                 "maxDistance: CLLocationDistance = 3000",
                 "nonisolated static let stride: CLLocationDistance = 700"):
        assert line in src, line
