"""
Map tiles through a dead zone (audit TILE-2, TILE-4, TILE-5).

Old code: every tile asked for without signal queued first-in first-out and
stayed queued, so an hour offline left hundreds of tiles kilometres behind the
rider to download before the ones ahead; a composite baked with tiles missing
counted as baked and kept its grey holes; a 429 failed one tile and the next
queued one asked at once.

New (`OSMTileFetcher`, `TileBakeWindow`, `RouteTileCache`): the queue serves the
rider's surroundings, then the nearest ahead, and drops what they rode past or
whose ride ended; without signal nothing queues; a composite with holes is baked
again every 10 s until it is whole; a 403 / 429 stops all requests for a while.

`Ride` simulates the base layer (z=15, 5x5 tiles, route row + two wing rows) on a
straight road at 80 km/h: `RouteTileCache.extend` / `bakeAnchors` /
`composite` and the fetcher, old and new. `Policy` mirrors the back-off.
"""

from __future__ import annotations

import math
import pathlib
import re
from datetime import datetime, timedelta, timezone
from email.utils import parsedate_to_datetime

from tests.swift_source import decl_body, strip_comments

APP = pathlib.Path(__file__).resolve().parents[3] / "TripperDashPP"


def _src(rel):
    return strip_comments((APP / rel).read_text(encoding="utf-8"))


FETCHER, CACHE, VIEW = _src("Map/OSMTileFetcher.swift"), _src("Map/RouteTileCache.swift"), _src("Map/MapViewSource.swift")


def _const(src, name):
    return float(re.search(rf"let {name}(?:: \w+)? = ([\d_.]+)", src).group(1).replace("_", ""))


STRIDE, LATERAL = _const(CACHE, "stride"), _const(CACHE, "lateralOffset")
AHEAD, TRAIL = _const(CACHE, "rollingLookaheadMeters"), _const(CACHE, "rollingTrailMeters")
BAKE_AHEAD = _const(CACHE, "initialBakeAheadMeters")
PER_PASS, PARALLEL = int(_const(CACHE, "maxAnchorsPerExtend")), int(_const(CACHE, "parallelism"))
SLOTS = int(_const(FETCHER, "maxConcurrent"))
WING, RETRY = _const(FETCHER, "wingPenaltyMeters"), _const(CACHE, "repairRetrySeconds")
THROTTLE = _const(VIEW, "tileExtendThrottle")
TILE_M = 786.0        # a z=15 tile at 50 N
SPEED = 80 / 3.6
OK_S, DEAD_S = 0.15, 16.0   # a tile with signal; the resource timeout without


def rank(rider, is_open, offset, row):
    """Mirror of TileBakeWindow.rank."""
    if not is_open:
        return None
    if offset is None:
        return -1
    d, ahead = offset - rider, max(BAKE_AHEAD, AHEAD) + STRIDE
    if d < -TRAIL or d > ahead:
        return None
    return d + abs(row) * WING if d >= 0 else ahead + WING - d


class Fetcher:
    """Mirror of OSMTileFetcher's queue. `rank_of(want)` judges a want now."""

    def __init__(self, new, signal, rank_of):
        self.new, self.signal, self.rank_of = new, signal, rank_of
        self.disk, self.queue, self.running = set(), [], {}
        self.wants, self.listeners = {}, {}
        self.offline = False
        self.answers = self.requests = 0
        self.max_queue = 0
        self.log = []           # (time, key) of every request put on the air

    def rank(self, key):
        if not self.new:
            return 0
        rs = [r for r in map(self.rank_of, self.wants[key]) if r is not None]
        return min(rs) if rs else None

    def fetch(self, key, want, done, t):
        if self.new and self.rank_of(want) is None:
            return done(key, False, t)
        self.wants.setdefault(key, []).append(want)
        if key in self.listeners:
            return self.listeners[key].append(done)
        self.listeners[key] = [done]
        if len(self.running) < SLOTS:
            self.start(key, t)
        elif self.new and self.offline:
            self.end(key, False, t)
        else:
            self.queue.append(key)
            self.max_queue = max(self.max_queue, len(self.queue))

    def start(self, key, t):
        self.running[key] = {"n": 0, "before": self.answers, "tries": 1 if self.offline else 3}
        self.attempt(key, t)

    def attempt(self, key, t):
        r = self.running[key]
        if self.rank(key) is None:
            return self.finish(key, False, t)
        self.log.append((t, key))
        back = self.signal(t)          # seconds until there is signal
        r["ok"] = back < DEAD_S
        r["at"] = t + (back + OK_S if r["ok"] else DEAD_S)
        r["n"] += 1
        r["sleep"] = False

    def step(self, t):
        for key in [k for k, r in self.running.items() if r["at"] <= t]:
            r = self.running[key]
            if r["sleep"]:
                self.attempt(key, t)
            elif r["ok"]:
                self.answers += 1
                self.offline = False
                self.disk.add(key)
                self.finish(key, True, t)
            elif r["n"] < r["tries"]:
                r["sleep"], r["at"] = True, t + 0.5 * 2 ** (r["n"] - 1)
            else:
                if self.new and self.answers == r["before"]:
                    self.offline = True
                    dropped, self.queue = self.queue, []
                    for k in dropped:
                        self.end(k, False, t)
                self.finish(key, False, t)

    def end(self, key, ok, t):
        del self.wants[key]
        for done in self.listeners.pop(key):
            done(key, ok, t)

    def finish(self, key, ok, t):
        del self.running[key]
        # Release the slot: drop the unwanted, then the most urgent (old: the oldest).
        ranks = [(k, self.rank(k)) for k in self.queue]
        gone = [k for k, r in ranks if r is None]
        left = [(k, r) for k, r in ranks if r is not None]
        self.queue = [k for k, _ in left]
        if left:
            best = min(range(len(left)), key=lambda i: left[i][1])
            self.start(self.queue.pop(best), t)
        for k in gone:
            self.end(k, False, t)
        self.end(key, ok, t)


class Ride:
    def __init__(self, new, signal, km):
        self.new = new
        n = int(km * 1000 / STRIDE)
        self.anchors = [(k * STRIDE, row) for row in (0, -1, 1) for k in range(n)]
        self.rider, self.open = 0.0, True
        self.net = Fetcher(new, signal, lambda w: rank(self.rider, self.open, *w))
        self.baked, self.busy, self.retry_at = {}, set(), {}

    def tiles(self, i):
        off, row = self.anchors[i]
        cx, cy = math.floor(off / TILE_M), math.floor((row * LATERAL + TILE_M / 2) / TILE_M)
        return {(cx + dx, cy + dy) for dx in range(-2, 3) for dy in range(-2, 3)}

    def needs(self, i, t):
        if i in self.busy:
            return False
        if not self.new:
            return i not in self.baked
        return self.baked.get(i) != set() and t >= self.retry_at.get(i, 0)

    def extend(self, t):
        self.rider = round(SPEED * t / STRIDE) * STRIDE
        todo = [i for i, (o, _) in enumerate(self.anchors)
                if self.rider - TRAIL <= o <= self.rider + AHEAD and self.needs(i, t)]
        todo = sorted(todo, key=lambda i: abs(self.anchors[i][0] - self.rider))[:PER_PASS]
        self.busy.update(todo)
        for _ in range(min(PARALLEL, len(todo))):
            self.composite(todo, t)

    def composite(self, batch, t):
        if not batch:
            return
        i = batch.pop(0)

        def installed(missing, t):
            self.busy.discard(i)
            if missing is not None:
                self.baked[i] = missing
            if self.baked.get(i) == set():
                self.retry_at.pop(i, None)
            else:
                self.retry_at[i] = t + RETRY
            self.composite(batch, t)

        def gather(keys, then, t):
            left, missing = set(keys), set()

            def done(key, ok, t):
                left.discard(key)
                if not ok:
                    missing.add(key)
                if not left:
                    then(missing, t)
            for key in sorted(keys):
                if key in self.net.disk:
                    done(key, True, t)
                else:
                    self.net.fetch(key, self.anchors[i], done, t)

        holes, every = (self.baked.get(i) or set()) if self.new else set(), self.tiles(i)

        def stitched(missing, t):
            worse = len(missing) == len(every) or (holes and len(missing) >= len(holes))
            installed(None if worse else missing, t)

        if self.new and rank(self.rider, self.open, *self.anchors[i]) is None:
            installed(None, t)
        elif holes:
            gather(holes, lambda m, t: installed(None, t) if len(m) == len(holes)
                   else gather(every, stitched, t), t)
        else:
            gather(every, stitched, t)

    def run(self, seconds, start=0.0, each=None):
        t = start
        while t < start + seconds:
            if self.open and t % 2 == 0:
                self.extend(t)
            self.net.step(t)
            if each:
                each(t)
            t += 0.25
        return t

    def window(self):
        """Anchors the rider can need in the next minute: the route row."""
        return [i for i, (o, row) in enumerate(self.anchors) if row == 0 and self.rider <= o <= self.rider + 1500]


GAP = (120.0, 3720.0)       # signal for two minutes, then an hour without


def dead_zone(t):
    return GAP[1] - t if GAP[0] <= t < GAP[1] else 0.0


def whole_again(r, start, limit):
    """Seconds after `start` until the route around the rider has no hole."""
    hit = []

    def each(t):
        if not hit and all(r.baked.get(i) == set() for i in r.window()):
            hit.append(t - start)
    r.run(limit, start, each)
    return hit[0] if hit else None


def test_an_hour_without_signal_then_signal():
    new = Ride(True, dead_zone, km=110)
    t = new.run(GAP[1])
    asked = len([1 for at, _ in new.net.log if GAP[0] + 60 < at < GAP[1]])
    # Offline: four probes at a time (one per 16 s and slot), nothing queued.
    assert len(new.net.queue) == 0 and len(new.net.running) <= SLOTS
    assert new.net.max_queue < 600
    assert asked <= SLOTS * 3600 / DEAD_S + SLOTS
    # The signal is back: the map around the rider is whole within half a
    # minute, and only the current window was fetched for it.
    back = whole_again(new, t, 60)
    burst = {k for at, k in new.net.log if t - DEAD_S <= at < t + 60}
    behind = [k for k in burst if (k[0] + 3) * TILE_M < SPEED * t - TRAIL - 2 * STRIDE]
    assert back is not None and back <= 30
    assert len(burst) <= 250 and len(behind) <= 2 * SLOTS

    old = Ride(False, dead_zone, km=110)
    t = old.run(GAP[1])
    gone = [k for k in old.net.queue if (k[0] + 3) * TILE_M < SPEED * t - TRAIL - 2 * STRIDE]
    assert len(old.net.queue) > 600 and len(gone) > 500   # served first, oldest first
    assert whole_again(old, t, 60) > 2 * back


def test_holes_are_repaired_not_kept():
    # A minute without signal while the first window bakes.
    def blip(t):
        return 60.0 if 1 <= t < 60 else 0.0
    new, old = Ride(True, blip, km=20), Ride(False, blip, km=20)
    for r in (new, old):
        r.run(180)
    near = [i for i, (o, _) in enumerate(new.anchors) if new.rider - TRAIL <= o <= new.rider + 3000]
    assert all(new.baked.get(i) == set() for i in near)
    assert any(old.baked.get(i) for i in old.baked), "the old code kept composites with holes"
    # A whole composite is never baked again.
    before = len(new.net.log)
    i = near[0]
    assert not new.needs(i, 10_000) and before == len(new.net.log)


def position_retry(repairing, missing, now):
    """Mirror of RouteTileCache.positionRetry."""
    return None if not repairing and missing is not None else now + RETRY


def position_tile_whole_after(retry):
    """Seconds until the tile around the rider has no hole, when it is first
    baked as the signal comes back (the fetcher still thinks it is offline, so
    only the free slots ask). Mirror of `ensurePositionFallback`, called every
    `tileExtendThrottle` seconds."""
    net = Fetcher(True, lambda t: 0.0, lambda want: -1)
    net.offline = True
    every = {(x, y) for x in range(5) for y in range(5)}
    tile = {"missing": None, "retry_at": None, "busy": False}

    def bake(t):
        holes = tile["missing"] or set()
        left, failed = set(holes or every), set()
        tile["busy"] = True

        def done(key, ok, t):
            left.discard(key)
            if not ok:
                failed.add(key)
            if not left:
                came = len(failed) < len(holes or every)
                if came:
                    tile["missing"] = set(failed)
                tile["retry_at"] = retry(bool(holes), len(failed) if came else None, t)
                tile["busy"] = False
        for key in sorted(holes or every):
            net.fetch(key, None, done, t)
    t = 0.0
    while t < 60:
        if tile["missing"] == set():
            return t
        if t % THROTTLE == 0 and not tile["busy"] \
                and (tile["missing"] is None or tile["retry_at"] is None or t >= tile["retry_at"]):
            bake(t)
        net.step(t)
        t += 0.25
    return None


def test_the_first_position_tile_with_holes_is_asked_for_again_at_once():
    assert position_tile_whole_after(position_retry) <= 2 * THROTTLE
    assert position_tile_whole_after(lambda repairing, missing, now: now + RETRY) >= RETRY   # before the fix
    # A repair that didn't finish, and no tile at all, still wait.
    assert position_retry(True, 3, 100) == position_retry(True, None, 100) == position_retry(False, None, 100) == 110


def test_nothing_is_fetched_after_the_ride():
    for signal, wire in ((lambda t: 0.0, OK_S), (dead_zone, DEAD_S)):
        r = Ride(True, signal, km=110)
        t = r.run(130 if signal is dead_zone else 3)
        r.open = False                     # setTileCache(nil) -> retireAll
        r.run(120, t)
        assert not r.net.running and not r.net.queue
        assert [1 for at, _ in r.net.log if at >= t] == []
    old = Ride(False, lambda t: 0.0, km=110)
    t = old.run(3)
    old.open = False
    old.run(120, t)
    assert [1 for at, _ in old.net.log if at >= t]


def test_rank_serves_the_rider_then_ahead_then_wings():
    r = lambda off, row=0: rank(10_000, True, off, row)
    assert r(None) < r(10_000) < r(10_700) < r(10_000, 1) < r(14_900) < r(9_600)
    assert r(9_400) is None and r(10_000 + 8_800) is None
    assert rank(10_000, False, None, 0) is None


# --- 403 / 429 ----------------------------------------------------------------

class Policy:
    """Mirror of OSMTileFetcher.backOff and of when a 5xx leads to it."""

    def __init__(self):
        self.until, self.next, self.errored = 0.0, 60.0, None

    def blocked(self, t):
        return t < self.until

    def refuse(self, t, retry_after=None):
        if self.blocked(t) and retry_after is None:
            return
        pause = min(max(retry_after if retry_after is not None else self.next, 10), 86_400)
        if retry_after is None:
            self.next = min(self.next * 2, 600)
        self.until = max(self.until, t + pause)

    def served(self):
        self.next, self.errored = 60.0, None

    def out_of_attempts(self, t, key, served_meanwhile=False):
        """Three 5xx for one tile."""
        if served_meanwhile:
            return
        if self.errored not in (None, key):
            self.refuse(t)
        self.errored = key


def test_one_broken_tile_does_not_stop_the_map():
    p = Policy()
    for t in range(0, 3600, 10):                # its composite is repaired again and again
        p.out_of_attempts(t, "broken")
        assert not p.blocked(t)
    p.served()                                  # another tile came in between
    p.out_of_attempts(3600, "other")
    assert not p.blocked(3600)
    p.out_of_attempts(3601, "broken", served_meanwhile=True)
    assert not p.blocked(3601)


def test_a_server_that_is_down_is_left_alone():
    p = Policy()
    p.out_of_attempts(0, "a")
    p.out_of_attempts(1, "b")
    assert p.blocked(60) and not p.blocked(61)
    p.out_of_attempts(61, "c")                  # still down after the pause: one tile is enough
    assert p.blocked(61 + 119) and not p.blocked(61 + 120)


def test_a_refusing_server_is_left_alone():
    p, asked, t = Policy(), 0, 0.0
    while t < 3600:
        if not p.blocked(t):
            asked += SLOTS                  # everything on the wire at once
            for _ in range(SLOTS):
                p.refuse(t)
        t += 1
    # 0, 60, 180, 420, 900, 1500, 2100, 2700, 3300 s: nine rounds of four an hour.
    assert asked == 9 * SLOTS
    t = p.until
    p.served()
    p.refuse(t)
    assert p.until == t + 60


def test_retry_after_is_respected():
    p = Policy()
    p.refuse(0, retry_after=1800)
    p.refuse(1)                             # the rest of the same burst
    assert p.blocked(1799) and not p.blocked(1800) and p.next == 60
    p.refuse(2000, retry_after=0)
    assert p.until == 2010                  # 0 still means a pause

    def seconds(v, now):
        return max(0, int(v)) if v.isdigit() else max(0, (parsedate_to_datetime(v) - now).total_seconds())
    now = datetime(2026, 9, 15, 10, 0, tzinfo=timezone.utc)
    assert seconds("120", now) == 120
    assert seconds("Tue, 15 Sep 2026 10:05:00 GMT", now) == 300
    assert seconds("Tue, 15 Sep 2026 09:00:00 GMT", now + timedelta(0)) == 0


# --- the Swift source -----------------------------------------------------------

def test_fetcher_matches_the_mirror():
    body = decl_body(FETCHER, "private func fetchWithSlot(")
    loop = body[body.index("for attempt in 0...(offline ? 0 : maxRetries)"):]
    # Judged again before every request, not only when it was queued.
    assert loop.index("guard rank(of: key) != nil else") < loop.index("guard !isBlocked else") \
        < loop.index("try await load(url)")
    refused = loop[loop.index("case 403, 429:"):loop.index("case 503 where retryAfter != nil:")]
    assert "backOff(retryAfter, status: http.statusCode)" in refused
    assert "throw OSMTileFetchError.rateLimited" in refused
    assert "if answers == answersBefore {" in loop and "offline = true\n            dropQueue()" in loop
    down = loop[loop.index("} else if served == servedBefore, case .http(let status)? = lastError {"):]
    assert down.index("if let erroredKey, erroredKey != key { backOff(nil, status: status) }") \
        < down.index("erroredKey = key")
    came = loop[loop.index("case 200:"):loop.index("case 403, 429:")]
    assert "erroredKey = nil" in came
    assert FETCHER.count("erroredKey = ") == 2
    assert "if offline { return false }" in decl_body(FETCHER, "private func waitForSlot(")
    release = decl_body(FETCHER, "private func releaseSlot(")
    assert "guard let r = rank(of: w.key) else { w.cont.resume(returning: false); continue }" in release
    rank_src = decl_body(FETCHER, "func rank(offset: Double?, row: Int)")
    assert "guard d >= -behind, d <= ahead else { return nil }" in rank_src
    assert "return d >= 0 ? d + Double(abs(row)) * Self.wingPenaltyMeters : ahead + Self.wingPenaltyMeters - d" in rank_src
    back = decl_body(FETCHER, "private func backOff(")
    assert "if wasBlocked, retryAfter == nil { return }" in back
    assert "min(max(retryAfter ?? backoffSeconds, 10), 86_400)" in back
    assert "backoffSeconds = min(backoffSeconds * 2, Self.maxBackoffSeconds)" in back
    assert _const(FETCHER, "firstBackoffSeconds") == 60 and _const(FETCHER, "maxBackoffSeconds") == 600


def test_cache_repairs_and_retires():
    ext = decl_body(CACHE, "func extend(")
    assert "!inFlight.contains($0) && Self.needsBake(" in ext
    needs = decl_body(CACHE, "nonisolated static func needsBake(")
    assert "guard missing != 0 else { return false }" in needs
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
    assert "!repairing && missing != nil ? nil : now.addingTimeInterval(repairRetrySeconds)" \
        in decl_body(CACHE, "nonisolated static func positionRetry(")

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
