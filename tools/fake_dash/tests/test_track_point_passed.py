"""
A GPX track is navigated as a chain of legs between its points, and a leg ended
only when a fix landed within 30 m of its end. At 90 km/h with a 3 s GPS gap no
fix does: the rider was led back to a point already behind them. Now the leg
also ends when the rider was near the point, is getting away from it and rides
on the next leg in its direction (`ActiveNavigator.passedTrackPoint`), for
tracks only: a stop the rider added is never skipped.

The rides are replayed on a flat metre grid (x = east, y = north) with the
mirror of the route cursor from `test_wrong_way_uturn`.
"""

from __future__ import annotations

import math
from pathlib import Path

from tests.swift_source import decl_body, strip_comments
from tests.test_wrong_way_uturn import nearest_segment

NAV = strip_comments((Path(__file__).resolve().parents[3]
                      / "TripperDashPP/Navigation/ActiveNavigator.swift").read_text(encoding="utf-8"))

ARRIVED, OFF_ROUTE, OFF_SECONDS = 30.0, 60.0, 5.0       # legArrivalThreshold, reroute


def segments(line):
    return list(zip(line, line[1:]))


def length(line):
    return sum(math.dist(a, b) for a, b in segments(line))


def bearing(a, b):
    return math.degrees(math.atan2(b[0] - a[0], b[1] - a[1])) % 360


def offset(p, a, b):
    dx, dy = b[0] - a[0], b[1] - a[1]
    t = max(0.0, min(1.0, ((p[0] - a[0]) * dx + (p[1] - a[1]) * dy) / (dx * dx + dy * dy)))
    return math.hypot(p[0] - a[0] - t * dx, p[1] - a[1] - t * dy)


def closest_to_leg_end(closest, before, remaining, seconds, speed):
    """Mirror of ActiveNavigator.closestToLegEnd."""
    measured = min(closest, remaining)
    if seconds <= 1.5:
        return measured
    return min(measured, max(0.0, before - seconds * max(0.0, speed) * 1.25))


def follows(line, p, course):
    return any(offset(p, a, b) <= 25 and abs((bearing(a, b) - course + 540) % 360 - 180) <= 60
               for a, b in segments(line))


def passed_track_point(current, following, p, course, closest, remaining):
    """Mirror of ActiveNavigator.passedTrackPoint."""
    if course is None or closest > 150 or remaining <= closest + 15:
        return False
    return not follows(current, p, course) and follows(following, p, course)


def fixes(path, speed=25.0, gaps=(), start=0.5):
    """One fix a second along `path`; `gaps` = (from, to) in metres ridden."""
    s, t, total = start * speed, 0.0, length(path)
    while s < total:
        left = s
        for a, b in segments(path):
            if left <= math.dist(a, b):
                break
            left -= math.dist(a, b)
        k = left / math.dist(a, b)
        if not any(lo < s < hi for lo, hi in gaps):
            yield t, (a[0] + (b[0] - a[0]) * k, a[1] + (b[1] - a[1]) * k), bearing(a, b), speed
        s, t = s + speed, t + 1


GAP_KEPT = 5


def ride(legs, rider, track=True, new=True):
    """Returns (advances = [(leg that ended, where)], rerouted to the end of leg or None)."""
    leg, cursor, closest, before = 0, 0, math.inf, length(legs[0])
    last, off_since, advances, gap = None, None, [], None
    for t, p, course, speed in rider:
        segs = segments(legs[leg])
        away, cursor = nearest_segment(segs, p, cursor, True, course if speed >= 3 else None)
        remaining = math.dist(p, segs[cursor][1]) + sum(math.dist(a, b) for a, b in segs[cursor + 1:])
        seconds, top = (t - last[0], max(last[1], speed)) if last else (0, speed)
        near = closest_to_leg_end(closest, before, remaining, seconds, top)
        if seconds > 1.5:
            gap = (near, t)
        elif gap and t - gap[1] <= GAP_KEPT:
            near = min(near, gap[0])
        closest = min(closest, remaining)
        before, last = remaining, (t, speed)
        if leg + 1 < len(legs) and (
                remaining <= ARRIVED
                or new and track and passed_track_point(legs[leg], legs[leg + 1], p,
                                                        course if speed >= 3 else None, near, remaining)):
            advances.append((leg, p))
            leg, cursor, closest, off_since, gap = leg + 1, 0, math.inf, None, None
            before = length(legs[leg])
            continue
        off_since = (t if off_since is None else off_since) if away > OFF_ROUTE else None
        if off_since is not None and t - off_since >= OFF_SECONDS:
            return advances, leg
    return advances, None


def chain(*points):
    return [list(pair) for pair in zip(points, points[1:])]


STRAIGHT = chain((0, 0), (0, 500), (0, 1000), (0, 1500))


def test_a_three_second_gap_over_a_point():
    # 35 m before it, then 40 m past it.
    rider = lambda: fixes([(0, 0), (0, 1500)], start=0.6, gaps=[(466, 539)])
    assert ride(STRAIGHT, rider(), new=False) == ([], 0)        # led back to the first point
    advances, back = ride(STRAIGHT, rider())
    assert back is None and [leg for leg, _ in advances] == [0, 1]
    assert advances[0][1][1] < 600


def test_a_tunnel_over_a_point():
    rider = lambda: fixes([(0, 0), (0, 1500)], gaps=[(150, 650)])       # 20 s without GPS
    assert ride(STRAIGHT, rider(), new=False) == ([], 0)
    advances, back = ride(STRAIGHT, rider())
    assert back is None and [leg for leg, _ in advances] == [0, 1]


def test_a_gap_before_a_point_does_not_skip_it():
    for gap in ((100, 300), (250, 460), (400, 470)):
        advances, back = ride(STRAIGHT, fixes([(0, 0), (0, 1500)], gaps=[gap]))
        assert back is None and [leg for leg, _ in advances] == [0, 1]
        assert advances[0][1][1] >= 470, "the point was not reached yet"


def test_a_long_stop_before_a_side_road_does_not_skip_it():
    # Main road, a dead-end side road up to the point and back, main road on.
    legs = [[(0, 0), (0, 500), (300, 500)], [(300, 500), (0, 500), (0, 1000)]]
    for stopped in (20, 3600):
        rider = [(t, (0.0, 12.0 * t), 0, 12.0) for t in range(34)]                       # to 396 m
        rider += [(33 + stopped + t, (0.0, 396 + 12.0 * t), 0, 12.0) for t in range(1, 9)]
        t = rider[-1][0]
        rider += [(t + i, (12.0 * i, 500.0), 90, 12.0) for i in range(1, 26)]            # up to the point
        advances, back = ride(legs, rider)
        assert back is None and [leg for leg, _ in advances] == [0] and advances[0][1][0] >= 270


def test_a_poor_first_fix_after_a_tunnel():
    for poor in ("no course", "off the road"):
        rider = list(fixes([(0, 0), (0, 1500)], gaps=[(150, 650)]))
        i = next(n for n, f in enumerate(rider) if f[1][1] >= 650)
        t, (x, y), course, speed = rider[i]
        rider[i] = (t, (x, y), None, speed) if poor == "no course" else (t, (x + 40, y), course, speed)
        advances, back = ride(STRAIGHT, rider)
        assert back is None and [leg for leg, _ in advances] == [0, 1], poor


def test_a_cut_corner():
    # The track's point sits 60 m outside the bend the road takes.
    legs = chain((0, 0), (0, 500), (500, 500))
    path = [(0, 0), (0, 420), (80, 500), (500, 500)]
    assert ride(legs, fixes(path), new=False) == ([], 0)
    advances, back = ride(legs, fixes(path))
    assert back is None and [leg for leg, _ in advances] == [0]


OUT_AND_BACK = chain((0, 0), (0, 500), (0, 1000), (0, 500.5), (0, 0.5))


def test_out_and_back_reaches_the_turning_point():
    path = [(0, 0), (0, 1000), (0, 0)]
    for gaps in ((), [(850, 930)], [(560, 700)], [(380, 480)]):
        advances, back = ride(OUT_AND_BACK, fixes(path, gaps=gaps))
        assert back is None and [leg for leg, _ in advances] == [0, 1, 2]
        assert advances[1][1][1] >= 970, "the way back must not start on the way out"
    # No fix at the turning point itself.
    advances, back = ride(OUT_AND_BACK, fixes(path, start=0.4, gaps=[(955, 1045)]))
    assert back is None and [leg for leg, _ in advances] == [0, 1, 2]


def test_a_u_turn_short_of_the_point():
    # Turned round 50 m before the turning point (a closed car park): on the
    # way back already. The old code stayed on the leg to it.
    path = [(0, 0), (0, 950), (0, 0)]
    assert [leg for leg, _ in ride(OUT_AND_BACK, fixes(path), new=False)[0]] == [0]
    assert [leg for leg, _ in ride(OUT_AND_BACK, fixes(path))[0]] == [0, 1, 2]
    # Round 300 m before it: the rest of the track was not ridden.
    path = [(0, 0), (0, 700), (0, 0)]
    assert [leg for leg, _ in ride(OUT_AND_BACK, fixes(path))[0]] == [0]


def test_loop_and_two_laps_end_every_leg_at_its_point():
    lap = [(0, 0), (0, 600), (600, 600), (600, 0)]
    for laps in (1, 2):
        points = lap * laps + [(0, 0)]
        for gaps in ((), [(570, 632)], [(1760, 1850)]):
            advances, back = ride(chain(*points), fixes(points, gaps=gaps))
            assert back is None
            assert [leg for leg, _ in advances] == list(range(len(points) - 2))
            for leg, where in advances:
                assert math.dist(where, points[leg + 1]) <= 75


def test_figure_eight_crossing_does_not_end_the_leg():
    # The next leg comes back across this one 100 m before the point.
    first = [(0, 0), (0, 1000)]
    second = [(0, 1000), (300, 1000), (300, 900), (-300, 900)]
    path = first + second[1:]
    for gaps in ((), [(700, 890)], [(640, 910)]):       # the last two resume at the crossing
        advances, back = ride([first, second], fixes(path, gaps=gaps))
        assert back is None and [leg for leg, _ in advances] == [0]
        assert advances[0][1][1] >= 970


def test_a_rider_who_turns_off_before_the_point():
    # On to a side road 100 m short of it: that is a reroute, not a pass.
    for legs in (STRAIGHT, chain((0, 0), (0, 500), (500, 500))):
        for gaps in ((), [(380, 430)]):
            assert ride(legs, fixes([(0, 0), (0, 400), (800, 400)], gaps=gaps)) == ([], 0)


def test_standing_near_a_point_does_not_end_the_leg():
    jitter = [(t, ((t * 7) % 19 - 9, 440 + (t * 11) % 37 - 18), (t * 97) % 360, 0.8) for t in range(120)]
    assert ride(STRAIGHT, jitter) == ([], None)


def test_a_stop_the_rider_added_is_never_skipped():
    rider = fixes([(0, 0), (0, 1500)], start=0.6, gaps=[(466, 539)])
    assert ride(STRAIGHT, rider, track=False) == ([], 0)


def test_swift_matches_the_mirror():
    ingest = decl_body(NAV, "func ingest(fix: Fix)")
    rule = ingest.index("if let plan, plan.isTrack, currentLegIndex < plan.legs.count - 1,")
    assert ingest.index("remaining <= legArrivalThreshold") < rule < ingest.index("let nowOff =")
    assert ingest.index("var closest = Self.closestToLegEnd(legClosest, before: remainingDistance") \
        < ingest.index("self.remainingDistance = remaining")
    # The gap estimate is for this fix only; only the measured value is kept.
    assert "self.legClosest = min(legClosest, remaining)" in ingest
    assert f"static let gapEstimateSeconds: TimeInterval = {GAP_KEPT}" in NAV
    assert "gapEstimate = nil" in decl_body(NAV, "private func seed(")
    assert "current: activeRouteCoordsCache[...]" in ingest[rule:]
    assert "?.isTrackShape == true" in ingest[rule:]
    passed = decl_body(NAV, "static func passedTrackPoint(")
    assert "closest <= 150, remaining > closest + 15" in passed
    assert "!follows(current, at: coord, course: course)" in passed
    follows = decl_body(NAV, "private static func follows(")
    assert "<= 25" in follows and "<= 60" in follows and "ManeuverGeometry.signedDelta(from: course" in follows
    near = decl_body(NAV, "static func closestToLegEnd(")
    assert "guard seconds > 1.5" in near and "max(0, before - seconds * max(0, speed) * 1.25)" in near
    # A reroute keeps the same stop: what was reached before it still counts.
    assert "legClosest = .greatestFiniteMagnitude" in decl_body(NAV, "private func seed(")
    assert "legClosest" not in decl_body(NAV, "private func installSwappedRoute(")
