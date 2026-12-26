"""
Speed cameras and average-speed sections respect the rider's progress along
the route (audit ALERT-1, ALERT-2).

Old code projected the rider and every camera onto the WHOLE route ahead each
second and kept the single nearest point. On a loop or an out-and-back that is
often the wrong pass: the camera on the way out counted as standing on the way
back, thousands of metres ahead, and stayed silent. It also cost
cameras x vertices every tick, and a fresh camera set (every reroute) repeated
the warning just spoken.

New: `RouteProjection.RiderAhead` places the rider once, on the first segment
of the route ahead (the navigator's cursor), and looks at every pass of a
camera in the next few hundred metres; a fired camera is forgotten 700 m away,
or 600 m ridden after its warning (a loop that never gets that far away).

The mirrors below work on a flat metre grid (x = east, y = north) and are fed
by the mirror of the real cursor (`PolylineMath.nearestSegment`).
"""

from __future__ import annotations

import math
import pathlib

from tests.swift_source import decl_body, strip_comments
from tests.test_wrong_way_uturn import nearest_segment

ROOT = pathlib.Path(__file__).resolve().parents[3] / "TripperDashPP"
ANN = strip_comments((ROOT / "RideAlerts/SpeedCameraAnnouncer.swift").read_text(encoding="utf-8"))
PROJ = strip_comments((ROOT / "RideAlerts/RouteProjection.swift").read_text(encoding="utf-8"))
LOOP = strip_comments((ROOT / "Navigation/ActiveNavLoop.swift").read_text(encoding="utf-8"))

WARN, LATERAL, FORGET, NEARER = 400.0, 60.0, 700.0, 25.0
FORGET_RIDDEN, MIN_STEP = 600.0, 10.0
LOOKAHEAD, SLACK = 2000.0, 200.0
SPEED = 20.0

ops = 0   # point-on-segment projections, the unit of cost


def dist(a, b):
    return math.hypot(a[0] - b[0], a[1] - b[1])


def foot(p, a, b):
    global ops
    ops += 1
    dx, dy = b[0] - a[0], b[1] - a[1]
    seg = dx * dx + dy * dy
    t = max(0.0, min(1.0, ((p[0] - a[0]) * dx + (p[1] - a[1]) * dy) / seg)) if seg else 0.0
    return t, dist(p, (a[0] + t * dx, a[1] + t * dy))


class Line:
    """Mirror of RouteProjection."""

    def __init__(self, pts, trimmed_to=math.inf):
        self.pts, self.cum = [], []
        for p in pts:
            self.cum.append(self.cum[-1] + dist(self.pts[-1], p) if self.pts else 0.0)
            self.pts.append(p)
            if self.cum[-1] >= trimmed_to:
                break

    def project(self, p, rng=None):
        best = (0.0, math.inf)
        for i in range(len(self.pts) - 1):
            if rng and (self.cum[i + 1] < rng[0] or self.cum[i] > rng[1]):
                continue
            t, lat = foot(p, self.pts[i], self.pts[i + 1])
            if lat < best[1]:
                best = (self.cum[i] + t * (self.cum[i + 1] - self.cum[i]), lat)
        return best

    def passes(self, p, max_lateral, rng=None):
        out, cur = [], None
        for i in range(len(self.pts) - 1):
            if rng:
                if self.cum[i] > rng[1]:
                    break
                if self.cum[i + 1] < rng[0]:
                    continue
            t, lat = foot(p, self.pts[i], self.pts[i + 1])
            if lat > max_lateral:
                if cur:
                    out.append(cur)
                cur = None
                continue
            if cur is None or lat < cur[1]:
                cur = (self.cum[i] + t * (self.cum[i + 1] - self.cum[i]), lat)
        if cur:
            out.append(cur)
        return out


def first_pass(passes):
    best = None
    for p in passes:
        if best is None or p[1] <= best[1] - NEARER:
            best = p
    return best


class RiderAhead:
    """Mirror of RouteProjection.RiderAhead."""

    def __init__(self, rider, ahead, reach):
        near = Line(ahead, dist(ahead[0], rider) + reach)
        along, lat = near.project(rider, (0.0, 0.0))
        self.line, self.reach = near, reach
        if lat > 60:
            self.line = Line(ahead)
            along = (first_pass(self.line.passes(rider, 60)) or self.line.project(rider))[0]
        self.along = along

    def passes(self, p):
        rng = (self.along, self.along + self.reach)
        return [q for q in self.line.passes(p, LATERAL, rng) if q[0] > self.along]


class NewCameras:
    """Mirror of SpeedCameraAnnouncer.onTickAlongRoute."""

    def __init__(self, forget_ridden=FORGET_RIDDEN):
        self.fired = {}             # id: (camera, ridden at the warning)
        self.ridden, self.anchor, self.forget_ridden = 0.0, None, forget_ridden

    def new_set(self):
        pass

    def tick(self, rider, ahead, cams):
        step = dist(self.anchor or rider, rider)
        if self.anchor is None or step >= MIN_STEP:
            self.ridden += step
            self.anchor = rider
        self.fired = {i: (c, at) for i, (c, at) in self.fired.items()
                      if self.ridden - at < self.forget_ridden and dist(c, rider) <= FORGET}
        near = {i: c for i, c in cams.items() if i not in self.fired and dist(c, rider) <= WARN + 2 * LATERAL}
        if not near:
            return None
        r, best = RiderAhead(rider, ahead, WARN + 200), None
        for i, c in near.items():
            p = first_pass(r.passes(c))
            if p and p[0] - r.along <= WARN and (best is None or p[0] - r.along < best[0]):
                best = (p[0] - r.along, i)
        if best is None:
            return None
        self.fired[best[1]] = (cams[best[1]], self.ridden)
        return best[1]

    def not_spoken(self, cam):
        self.fired.pop(cam, None)


class OldCameras:
    """The code before the fix."""

    def __init__(self):
        self.fired = set()

    def new_set(self):
        self.fired = set()

    def tick(self, rider, ahead, cams):
        line, best = Line(ahead), None
        for i, c in cams.items():
            if i in self.fired:
                continue
            r = line.project(rider)[0]
            along, lat = line.project(c)
            d = along - r
            if lat <= LATERAL and 0 < d <= WARN and (best is None or d < best[0]):
                best = (d, i)
        if best is None:
            return None
        self.fired.add(best[1])
        return best[1]


class NewSections:
    """Mirror of SpeedSectionTracker: sections = {id: (from, to)}."""

    def __init__(self):
        self.appr, self.inside, self.ends = {}, None, []

    def tick(self, rider, t, ahead, sections):
        near = {i: s for i, s in sections.items() if dist(rider, s[0]) <= LOOKAHEAD}
        play = list(near.values()) + ([self.inside["s"]] if self.inside else [])
        if not play:
            self.__init__()
            return None
        r = RiderAhead(rider, ahead, LOOKAHEAD + 1000 + 3 * max(dist(*s) for s in play))
        if self.inside:
            limit = r.along + self.inside["remaining"] + SLACK
            to = first_pass([p for p in r.passes(self.inside["s"][1]) if p[0] <= limit])
            if to:
                self.inside["remaining"] = to[0] - r.along
            else:
                self.inside = None
        nxt = {}
        for i, s in near.items():
            if self.inside and self.inside["id"] == i:
                continue
            to = first_pass(r.passes(s[1]))
            if not to:
                continue
            to_ahead = to[0] - r.along
            frm = first_pass([p for p in r.passes(s[0]) if p[0] < to[0]][::-1])
            prev = self.appr.get(i)
            if frm:
                nxt[i] = (frm[0] - r.along, to_ahead, t)
            elif not self.inside and prev and to_ahead <= prev[1] + SLACK:
                covered = prev[1] - to_ahead
                frac = min(1, prev[0] / covered) if covered > 0 else 1
                self.inside = {"id": i, "s": s, "length": prev[1] - prev[0],
                               "start": prev[2] + (t - prev[2]) * frac, "remaining": to_ahead}
        self.appr = nxt
        self.ends = [sections[i][1] for i in nxt] + ([self.inside["s"][1]] if self.inside else [])
        if not self.inside:
            return None
        el = t - self.inside["start"]
        avg = max(0, self.inside["length"] - self.inside["remaining"]) / el * 3.6 if el >= 3 else None
        return self.inside["id"], avg, self.inside["length"]


# --- routes and rides --------------------------------------------------------

def dense(corners, step=50.0):
    out = [corners[0]]
    for a, b in zip(corners, corners[1:]):
        n = max(1, round(dist(a, b) / step))
        out += [(a[0] + (b[0] - a[0]) * k / n, a[1] + (b[1] - a[1]) * k / n) for k in range(1, n + 1)]
    return out


def at(line, s):
    i = 0
    while i < len(line.pts) - 2 and line.cum[i + 1] < s:
        i += 1
    a, b = line.pts[i], line.pts[i + 1]
    t = (s - line.cum[i]) / (line.cum[i + 1] - line.cum[i])
    return ((a[0] + t * (b[0] - a[0]), a[1] + t * (b[1] - a[1])),
            math.degrees(math.atan2(b[0] - a[0], b[1] - a[1])) % 360)


def ride(route, alongs=None):
    """(t, along, fix, route ahead) once a second, with the real cursor."""
    line = Line(route)
    segs = list(zip(route, route[1:]))
    cursor = 0
    alongs = alongs or [SPEED * k for k in range(1, int(line.cum[-1] / SPEED))]
    for t, s in enumerate(alongs):
        fix, course = at(line, s)
        cursor = nearest_segment(segs, fix, cursor, continuity=True, course=course)[1]
        yield t, s, fix, route[cursor:]


def warnings(announcer, route, cams, alongs=None):
    """[(camera id, metres along the ride)] of every callout."""
    out = []
    for _, s, fix, ahead in ride(route, alongs):
        hit = announcer.tick(fix, ahead, cams)
        if hit is not None:
            out.append((hit, s))
    return out


OUT_AND_BACK = dense([(0, 0), (0, 3000), (3, 3000), (3, 0)])   # 6,003 m
# One lap, 4 km round, ridden twice.
LAP = [(0, 0), (0, 1000), (1000, 1000), (1000, 0), (0, 0)]
TWO_LAPS = dense(LAP + LAP[1:])
# Up through (0, 0), a loop round, and across it from west to east.
EIGHT = dense([(0, -1500), (0, 1000), (-1500, 1000), (-1500, 0), (1500, 0)])


def test_out_and_back_warns_on_both_passes():
    cam = {1: (3, 1500)}   # mapped on the return line, 3 m from the way out
    got = warnings(NewCameras(), OUT_AND_BACK, cam)
    assert [i for i, _ in got] == [1, 1]
    assert 1080 <= got[0][1] <= 1120              # 400 m before it, on the way out
    assert 4083 <= got[1][1] <= 4123              # and again on the way back (it is at 4,503)
    # Old code: nothing on the way out, the camera "was" on the way back.
    assert [round(s, -3) for _, s in warnings(OldCameras(), OUT_AND_BACK, cam)] == [4000]


def test_two_laps_warn_on_each_lap():
    cam = {1: (5, 700)}
    got = [s for _, s in warnings(NewCameras(), TWO_LAPS, cam)]
    assert len(got) == 2 and abs(got[0] - 300) <= 20 and abs(got[1] - 4300) <= 20
    assert len(warnings(OldCameras(), TWO_LAPS, cam)) == 1


def test_figure_eight_warns_before_the_crossing_it_stands_past():
    # On the west-east road, 200 m past the crossing. Ridden up the south-north
    # road first (200 m away: silent), it warns once, on the way across.
    got = warnings(NewCameras(), EIGHT, {1: (200, 0)})
    along = 2500 + 1500 + 1000 + 1500 + 200
    assert len(got) == 1 and abs(got[0][1] - (along - 400)) <= 20
    # A camera on the crossing itself is passed twice and warns twice.
    got = [s for _, s in warnings(NewCameras(), EIGHT, {1: (2, 2)})]
    assert len(got) == 2 and abs(got[0] - 1100) <= 25 and abs(got[1] - 6100) <= 25


def test_reroute_does_not_repeat_the_warning():
    cam = {1: (0, 1500)}
    for cls, expected in ((NewCameras, 1), (OldCameras, 2)):
        a, said = cls(), 0
        for _, s, fix, ahead in ride(OUT_AND_BACK[:61]):   # the way out only
            if s == 1200:
                a.new_set()                                # the merged fetch after a reroute
                ahead = [fix, (0, 1500), (40, 1700), (40, 3000)]
            said += a.tick(fix, ahead, cam) is not None
        assert said == expected, cls.__name__


def test_camera_after_a_gps_gap_still_warns():
    # Fixes stop at 500 m and come back at 2,250 m: a warning for the camera
    # ahead, none for the one passed meanwhile, and one again on the way back
    # (it is at 3,403).
    alongs = [SPEED * k for k in range(1, 26)] + [2250 + SPEED * k for k in range(60)]
    got = warnings(NewCameras(), OUT_AND_BACK, {1: (0, 1500), 2: (0, 2600)}, alongs)
    assert [i for i, _ in got] == [2, 2] and got[0][1] == 2250
    assert abs(got[1][1] - 3010) <= 20


def around_the_block(side):
    """East past a camera at (-30, 0), once round a block, and past it again."""
    return dense([(0, -1500), (0, side), (-side, side), (-side, 0), (1500, 0)], step=20.0)


def test_a_block_ridden_round_warns_on_both_passes():
    # Never 700 m from the camera, so only the metres ridden can forget it.
    cam = {1: (-30, 0)}
    for side in (200, 400):
        second = 1500 + 3 * side + (side - 30)          # metres to the second pass
        got = [s for _, s in warnings(NewCameras(), around_the_block(side), cam)]
        assert len(got) == 2, side
        assert abs(got[0] - 1100) <= 25 and got[1] < second - 60, (side, got)
        assert len(warnings(NewCameras(math.inf), around_the_block(side), cam)) == 1   # before the fix


def test_standing_next_to_a_camera_does_not_repeat_the_warning():
    # Ten minutes at a red light 100 m before it, the fix wandering a few metres.
    route, cams, ann = OUT_AND_BACK, {1: (0, 1500)}, NewCameras()
    said = [ann.tick((0, 1100 + 20 * k), route[22 + k // 3:], cams) for k in range(16)]
    assert said.count(1) == 1
    for k in range(600):
        wander = (4 * math.sin(k * 2.1), 1400 + 4 * math.cos(k * 1.7))
        assert ann.tick(wander, route[27:], cams) is None, k
    assert ann.ridden < 400
    # Every fix counted would be a ride of kilometres.
    assert sum(dist((4 * math.sin(k * 2.1), 4 * math.cos(k * 1.7)),
                    (4 * math.sin((k + 1) * 2.1), 4 * math.cos((k + 1) * 1.7))) for k in range(600)) > 2000


def test_frozen_cursor_recovers_on_the_nearest_pass():
    # The navigator is not moving its cursor (still at the start of the route)
    # and the rider is 2 km on: looked up on the whole line, on the way out.
    r = RiderAhead((1, 2030), OUT_AND_BACK, WARN + 200)
    assert abs(r.along - 2030) < 1
    assert NewCameras().tick((1, 2030), OUT_AND_BACK, {1: (3, 2300)}) == 1


# --- average-speed sections --------------------------------------------------

UP, DOWN = ((2, 1000), (2, 2000)), ((2, 2000), (2, 1000))


def test_out_and_back_rides_each_direction_of_a_section_once():
    tr, seen, cams, said = NewSections(), [], NewCameras(), []
    start_cam, end_cam = (2, 1000), (2, 2000)
    for t, s, fix, ahead in ride(OUT_AND_BACK):
        got = tr.tick(fix, t, ahead, {10: UP, 11: DOWN})
        if got:
            seen.append((got[0], s))
            assert abs(got[2] - 1000) < 5
            assert got[1] is None or abs(got[1] - 72) < 3
        targets = {i: c for i, c in {1: start_cam, 2: end_cam}.items()
                   if not any(dist(c, e) < 50 for e in tr.ends)}
        hit = cams.tick(fix, ahead, targets)
        if hit:
            said.append((hit, round(s, -2)))
    up, down = [s for i, s in seen if i == 10], [s for i, s in seen if i == 11]
    assert 1000 <= up[0] <= 1040 and 1960 <= up[-1] <= 2000
    assert 4003 <= down[0] <= 4040 and 4960 <= down[-1] <= 5003
    # Each direction is announced at its own start, never at its end.
    assert said == [(1, 600), (2, 3600)]


def test_gap_over_a_whole_section_does_not_enter_it():
    tr = NewSections()
    alongs = [SPEED * k for k in range(1, 48)] + [2200 + SPEED * k for k in range(30)]
    got = [tr.tick(fix, t, ahead, {10: UP}) for t, _, fix, ahead in ride(OUT_AND_BACK, alongs)]
    assert got == [None] * len(got)


# --- cost --------------------------------------------------------------------

def test_cost_on_a_500_km_route_with_200_cameras():
    global ops
    route = [(500.0 * math.sin(k / 40), 33.4 * k) for k in range(15_000)]   # ~500 km
    cams = {k: route[k * 74 + 20] for k in range(200)}
    fix = route[10]

    def cost(run):
        global ops
        ops = 0
        run()
        return ops

    old = cost(lambda: OldCameras().tick(fix, route, cams))
    far = cost(lambda: NewCameras().tick(route[45], route[45:], cams))      # next camera > 520 m
    near = cost(lambda: NewCameras().tick(fix, route[10:], cams))
    assert old == 2 * 200 * 14_999                                          # ~6 million a second
    assert far == 0
    assert 0 < near < 60


# --- the Swift source --------------------------------------------------------

def test_swift_matches_the_mirror():
    assert "cameraAnnouncer.reset()" not in decl_body(LOOP, "func setSpeedCameras(")
    cam = decl_body(ANN, "mutating func onTickAlongRoute(")
    assert cam.index("guard !near.isEmpty") < cam.index("RouteProjection.RiderAhead(") \
        < cam.index("RouteProjection.firstPass(rider.passes(")
    assert "reach: Self.warnRadiusMeters + 200)" in cam
    assert "alongRouteDistanceAhead" not in cam
    assert "static let forgetMeters: Double = 700" in ANN
    cams = decl_body(ANN, "struct SpeedCameraAnnouncer")
    assert f"static let forgetRiddenMeters: Double = {FORGET_RIDDEN:g}\n" in cams
    assert f"static let minStepMeters: Double = {MIN_STEP:g}\n" in cams
    forget = decl_body(cams, "private mutating func forgetLeftBehind(")
    assert forget.index("if anchor == nil || step >= Self.minStepMeters {") < forget.index("ridden += step") \
        < forget.index("guard !fired.isEmpty") < forget.index("ridden - warned.at < Self.forgetRiddenMeters")
    assert "<= Self.forgetMeters" in forget
    assert cams.count("fired[best.id] = (camera: best, at: ridden)") == 2      # route and heading cone
    sec = decl_body(ANN, "struct SpeedSectionTracker")
    assert "guard inside != nil || !near.isEmpty" in sec
    assert "RouteProjection.firstPass(froms.reversed())" in sec
    assert "static let samePassSlackMeters: Double = 200" in sec
    assert "alongRouteDistanceAhead" not in sec
    assert "static let clearlyNearerMeters = 25.0" in PROJ
    ahead = decl_body(PROJ, "struct RiderAhead")
    assert "near.project(rider, alongRange: 0...0)" in ahead and "trimmedTo: into + reach" in ahead
    assert ".filter { $0.alongMeters > alongMeters }" in ahead
