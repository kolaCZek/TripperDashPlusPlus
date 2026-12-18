#!/usr/bin/env python3
"""Build the list of roads closed to motorcycles for one country (stdlib only).

    python3 tools/motorcycle_bans/build.py                 # India, from Overpass
    python3 tools/motorcycle_bans/build.py --snapshot q.json --cache /tmp/ovp
    python3 tools/motorcycle_bans/build.py --snapshot q.json --cache /tmp/ovp --legal-from /tmp/ovp

banned ways = OSM motorcycle=no, or motor_vehicle=no without motorcycle=yes,
              on highway=motorway / motorway_link only
            ∪ the curated `banned` roads in tools/motorcycle_bans/<cc>.json
            − the curated `allowed` roads (by way ID; they override OSM tags)

Ways under construction / proposed are skipped. Connected ways are joined
and simplified (Ramer–Douglas–Peucker, 5 m).

The app matches in 2-D (MotorcycleBans.swift), so it can't tell a banned
road from a LEGAL one right beside or under it (a ground road below an
elevated expressway, a service lane next to the carriageway). Such stretches
are left out ("ambiguous"): the car-routable, not banned OSM ways around
every banned line are fetched (minus the banned motorways' own ramps),
and wherever one runs alongside (within
AMBIGUOUS_M, heading within MAX_BEARING_DEG) for AMBIGUOUS_MIN_M or more,
that part of the banned line is cut out. A legal route must never fail.
Exception: a curated road with `"keep_alongside": true` stays banned in
full. Those are expressways with service roads along the whole corridor
(Bengaluru–Mysuru, NH-48…), where the cut would remove almost all of the
road; a local ride on such a service road may then find no route.

The rest is rounded to 5 decimals and written to
website/site/data/motorcycle-bans/<cc>.json (served to the app) and copied
into the app bundle (TripperDashPP/Navigation/motorcycle-bans-<cc>.json).

`--snapshot` reads an Overpass JSON dump (`out tags geom`) that holds every
highway=motorway/motorway_link of the country plus every motorcycle=no /
motor_vehicle=no way; only curated roads it can't cover (other highway
classes, missing way IDs) are fetched from Overpass then.
"""
import argparse
import datetime
import glob
import hashlib
import json
import math
import os
import shutil
import sys
import time
import urllib.error
import urllib.parse
import urllib.request

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", ".."))
OVERPASS = "https://overpass-api.de/api/interpreter"
USER_AGENT = "TripperDashPP-build/1.0 (https://github.com/kolaCZek/TripperDashPlusPlus)"
NOT_BUILT = {"construction", "proposed"}
# The snapshot holds every way of these classes (and every tag-banned way).
SNAPSHOT_CLASSES = {"motorway", "motorway_link"}
SIMPLIFY_M = 5.0
# The app's matcher (MotorcycleBans.swift; tests/test_motorcycle_bans.py
# fails if they drift): a route point is ON a banned road within
# MAX_OFFSET_M of it, heading within MAX_BEARING_DEG; MIN_RUN_M ON in a row
# makes the route banned.
MAX_OFFSET_M = 20.0
MAX_BEARING_DEG = 30.0
MIN_RUN_M = 300.0
# A legal road this close to a banned line could match; the margin covers
# the 5 m simplification (and Apple's line not being OSM's).
AMBIGUOUS_M = MAX_OFFSET_M + SIMPLIFY_M
# Shorter alongside stretches are junctions (a ramp merging, a road meeting
# the expressway's end) and stay banned: a legal route by one is ON for at
# most AMBIGUOUS_MIN_M + 2 × MAX_OFFSET_M = 140 m, and even two of them back
# to back (at a fork) stay under MIN_RUN_M.
AMBIGUOUS_MIN_M = 100.0
SAMPLE_M = 10.0
# Where the legal ways are fetched from: within this of the banned lines.
AROUND_M = 30
# Car-routable highway classes (plus their _link).
CAR_ROADS = {"motorway", "trunk", "primary", "secondary", "tertiary", "unclassified",
             "residential", "service", "living_street", "road"}


# --- pure logic (tested directly by tools/fake_dash/tests/test_motorcycle_bans.py) ---

def tag_banned(tags):
    """OSM says no motorcycles on a motorway(_link). On other classes the tag
    is too often wrong to block routes with (NH44 toll booths, MDRs): only
    curated roads count there. `toll:motorcycle=no` marks a toll lane."""
    if tags.get("highway") not in ("motorway", "motorway_link") or tags.get("toll:motorcycle") == "no":
        return False
    if tags.get("motorcycle") == "no":
        return True
    return tags.get("motor_vehicle") == "no" and tags.get("motorcycle") != "yes"


def in_bbox(bbox, geometry):
    s, w, n, e = bbox
    return any(s <= p["lat"] <= n and w <= p["lon"] <= e for p in geometry)


def selects(sel, way):
    """True when the curated selector picks this way: one of its `way_ids`,
    or name / name:en / ref in the lists, highway class in `highway` and a
    vertex inside `bbox`."""
    if way["id"] in sel.get("way_ids", ()):
        return True
    t = way.get("tags", {})
    names, refs = sel.get("name", ()), sel.get("ref", ())
    if not (t.get("name") in names or t.get("name:en") in names or t.get("ref") in refs):
        return False
    return t.get("highway") in sel.get("highway", ()) and in_bbox(sel["bbox"], way.get("geometry", ()))


def banned_ways(ways, roads):
    """{way id: road name}: tag-banned ∪ curated banned − curated allowed.
    Ways not yet built never count. A curated name wins over the OSM name."""
    out = {}
    for road in roads:
        if road["status"] == "banned":
            for w in ways.values():
                if w["id"] not in out and w.get("tags", {}).get("highway") not in NOT_BUILT \
                        and selects(road["select"], w):
                    out[w["id"]] = road["name"]
    for w in ways.values():
        if w["id"] not in out and tag_banned(w.get("tags", {})):
            t = w["tags"]
            out[w["id"]] = t.get("name:en") or t.get("name") or t.get("ref") or "Road closed to motorcycles"
    for road in roads:
        if road["status"] == "allowed":
            for wid in [i for i in out if selects(road["select"], ways[i])]:
                del out[wid]
    return out


def simplify(points, tolerance_m=SIMPLIFY_M):
    """Ramer–Douglas–Peucker on [(lat, lon)] in local metres."""
    if len(points) < 3:
        return list(points)
    lat0 = math.radians(points[0][0])
    xy = [(lon * 111_320.0 * math.cos(lat0), lat * 111_320.0) for lat, lon in points]
    keep = [False] * len(points)
    keep[0] = keep[-1] = True
    stack = [(0, len(points) - 1)]
    while stack:
        a, b = stack.pop()
        (ax, ay), (bx, by) = xy[a], xy[b]
        dx, dy = bx - ax, by - ay
        seg2 = dx * dx + dy * dy
        best, best_d = None, tolerance_m
        for i in range(a + 1, b):
            px, py = xy[i]
            t = 0.0 if seg2 == 0 else max(0.0, min(1.0, ((px - ax) * dx + (py - ay) * dy) / seg2))
            d = math.hypot(px - ax - t * dx, py - ay - t * dy)
            if d > best_d:
                best, best_d = i, d
        if best is not None:
            keep[best] = True
            stack += [(a, best), (best, b)]
    return [p for p, k in zip(points, keep) if k]


def chain(lines):
    """Join lines where one ends at the node another starts at (OSM splits a
    road into many short ways), so RDP can drop the joints and the file
    doesn't repeat them. Chains start at nodes nothing ends at, where possible."""
    starts = {}
    for i, line in enumerate(lines):
        starts.setdefault(line[0], []).append(i)
    ends = {line[-1] for line in lines}
    used, out = set(), []
    for i in sorted(range(len(lines)), key=lambda i: lines[i][0] in ends):
        if i in used:
            continue
        used.add(i)
        cur = list(lines[i])
        while (j := next((j for j in starts.get(cur[-1], ()) if j not in used), None)) is not None:
            used.add(j)
            cur += lines[j][1:]
        out.append(cur)
    return out


def car_legal(tags):
    """A car could be routed here and OSM doesn't ban motorcycles."""
    hw = tags.get("highway", "")
    if hw.removesuffix("_link") not in CAR_ROADS or tags.get("area") == "yes" or tag_banned(tags):
        return False
    return all(tags.get(k) not in ("no", "private") for k in ("access", "motor_vehicle", "motorcar"))


def legal_ways(fetched, banned, ways, roads):
    """The fetched ways a legal route could drive along: car_legal, not
    banned (neither in `banned` nor by the same rules on this fresher copy:
    OSM splits ways), and not a ramp of a banned motorway / trunk road: a
    *_link with an end on a banned motorway(_link) or trunk(_link) way is
    that interchange, and any route over it drives the banned road anyway.
    ponytail: assumes banned motorway / trunk roads are grade-separated; a
    slip lane running alongside from an at-grade junction would be missed."""
    fresh_banned = banned_ways({w["id"]: w for w in fetched}, roads)
    ramp_nodes = {(p["lat"], p["lon"]) for wid in banned
                  if ways[wid]["tags"].get("highway") in ("motorway", "motorway_link", "trunk", "trunk_link")
                  for p in ways[wid]["geometry"]}
    out = {}
    for w in fetched:
        t, g = w.get("tags", {}), w.get("geometry")
        if not g or w["id"] in banned or w["id"] in fresh_banned or not car_legal(t):
            continue
        if t["highway"].endswith("_link") and {(g[0]["lat"], g[0]["lon"]), (g[-1]["lat"], g[-1]["lon"])} & ramp_nodes:
            continue
        out[w["id"]] = w
    return out


def _xy(p, lat0):
    return p[1] * 111_320.0 * math.cos(math.radians(lat0)), p[0] * 111_320.0


def _bearing(a, b):
    return math.degrees(math.atan2((b[1] - a[1]) * math.cos(math.radians(a[0])), b[0] - a[0]))


def legal_index(lines):
    """Grid of the legal lines, cut into ≤ 50 m pieces filed under their
    midpoint's 0.001° cell, so a point's 3 × 3 cells hold every piece within
    AMBIGUOUS_M of it."""
    grid = {}
    for line in lines:
        for a, b in zip(line, line[1:]):
            n = max(1, math.ceil(length_m([a, b]) / 50.0))
            pts = [(a[0] + (b[0] - a[0]) * k / n, a[1] + (b[1] - a[1]) * k / n) for k in range(n + 1)]
            heading = _bearing(a, b)
            for c, d in zip(pts, pts[1:]):
                key = (math.floor((c[0] + d[0]) / 2 * 1000), math.floor((c[1] + d[1]) / 2 * 1000))
                grid.setdefault(key, []).append((c, d, heading))
    return grid


def _alongside(p, heading, grid):
    """A legal piece within AMBIGUOUS_M of p, heading within MAX_BEARING_DEG
    of `heading` (either direction)."""
    ci, cj = math.floor(p[0] * 1000), math.floor(p[1] * 1000)
    px, py = _xy(p, p[0])
    for i in (ci - 1, ci, ci + 1):
        for j in (cj - 1, cj, cj + 1):
            for a, b, h in grid.get((i, j), ()):
                if abs(math.remainder(h - heading, 180)) > MAX_BEARING_DEG:
                    continue
                (ax, ay), (bx, by) = _xy(a, p[0]), _xy(b, p[0])
                dx, dy = bx - ax, by - ay
                seg2 = dx * dx + dy * dy
                t = 0.0 if seg2 == 0 else max(0.0, min(1.0, ((px - ax) * dx + (py - ay) * dy) / seg2))
                if math.hypot(ax + t * dx - px, ay + t * dy - py) <= AMBIGUOUS_M:
                    return True
    return False


def _sub(line, cum, a, b):
    """The part of `line` from a to b metres along it (cum = metres at each vertex)."""
    def at(d):
        i = max(0, min(len(line) - 2, next((k for k in range(1, len(cum)) if cum[k] >= d), len(cum) - 1) - 1))
        t = 0.0 if cum[i + 1] == cum[i] else (d - cum[i]) / (cum[i + 1] - cum[i])
        return (line[i][0] + (line[i + 1][0] - line[i][0]) * t, line[i][1] + (line[i + 1][1] - line[i][1]) * t)
    return [at(a)] + [p for p, c in zip(line, cum) if a < c < b] + [at(b)]


def drop_ambiguous(line, grid):
    """Split a banned line around the stretches a legal road runs alongside.
    Returns (kept pieces, ambiguous m, sliver m). A piece left between two
    cuts that is too short to ever give MIN_RUN_M (< MIN_RUN_M − 2 ×
    MAX_OFFSET_M) is dropped as a sliver; pieces at the line's own ends stay,
    they may continue into another banned line."""
    cum = [0.0]
    for a, b in zip(line, line[1:]):
        cum.append(cum[-1] + length_m([a, b]))
    flags = []                                    # (metres along, ambiguous)
    for i, (a, b) in enumerate(zip(line, line[1:])):
        heading = _bearing(a, b)
        n = max(1, math.ceil((cum[i + 1] - cum[i]) / SAMPLE_M))
        last = i == len(line) - 2
        for k in range(n + (1 if last else 0)):
            t = k / n
            p = (a[0] + (b[0] - a[0]) * t, a[1] + (b[1] - a[1]) * t)
            flags.append((cum[i] + (cum[i + 1] - cum[i]) * t, _alongside(p, heading, grid)))
    cuts, start = [], None
    for d, amb in flags + [(cum[-1], False)]:
        if amb and start is None:
            start = d
        if amb:
            end = d
        elif start is not None:
            if end - start >= AMBIGUOUS_MIN_M:
                cuts.append((start, end))
            start = None
    if not cuts:
        return [line], 0.0, 0.0
    ambiguous = sum(b - a for a, b in cuts)
    bounds = [0.0] + [d for c in cuts for d in c] + [cum[-1]]
    kept, sliver = [], 0.0
    for k in range(0, len(bounds), 2):
        a, b = bounds[k], bounds[k + 1]
        if b - a <= 0:
            continue
        if 0 < k < len(bounds) - 2 and b - a < MIN_RUN_M - 2 * MAX_OFFSET_M:
            sliver += b - a
            continue
        kept.append(_sub(line, cum, a, b))
    return kept, ambiguous, sliver


def length_m(points):
    return sum(math.hypot((b[0] - a[0]) * 111_320.0,
                          (b[1] - a[1]) * 111_320.0 * math.cos(math.radians(a[0])))
               for a, b in zip(points, points[1:]))


# --- Overpass ---

def overpass(query, cache_dir=None):
    key = hashlib.sha1(query.encode()).hexdigest()
    path = cache_dir and os.path.join(cache_dir, key + ".json")
    if path and os.path.exists(path):
        with open(path) as f:
            return json.load(f)["elements"]
    data = urllib.parse.urlencode({"data": query}).encode()
    for attempt in range(7):
        req = urllib.request.Request(OVERPASS, data=data, headers={"User-Agent": USER_AGENT})
        try:
            with urllib.request.urlopen(req, timeout=180) as r:
                body = r.read()
            # A server-side timeout is HTTP 200 with a `remark` and no
            # elements: never take that for "no ways".
            remark = json.loads(body).get("remark", "")
            if "error" in remark:
                raise TimeoutError(remark)
            break
        except (urllib.error.URLError, TimeoutError) as e:
            code = getattr(e, "code", None)
            if code not in (None, 429, 502, 503, 504) or attempt == 6:
                raise
            wait = 15 * 2 ** attempt
            print(f"  overpass {code or e}: retry in {wait} s", file=sys.stderr)
            time.sleep(wait)
    if cache_dir:
        os.makedirs(cache_dir, exist_ok=True)
        with open(path, "wb") as f:
            f.write(body)
    return json.loads(body)["elements"]


def road_query(sel):
    """Small per-road query: its way IDs plus name/ref matches inside its bbox.
    The highway class is filtered locally (`selects`): a regex on it made the
    public server time out on big boxes."""
    parts = []
    if sel.get("way_ids"):
        parts.append("way(id:%s);" % ",".join(map(str, sel["way_ids"])))
    if sel.get("name") or sel.get("ref"):
        bbox = "(%s)" % ",".join(map(str, sel["bbox"]))
        for key, values in (("name", sel.get("name", ())), ("name:en", sel.get("name", ())), ("ref", sel.get("ref", ()))):
            for v in values:
                parts.append('way["%s"=%s]%s;' % (key, json.dumps(v, ensure_ascii=False), bbox))
    return "[out:json][timeout:120];(%s);out tags geom;" % "".join(parts)


def around_queries(lines, max_points=400):
    """Every highway way within AROUND_M of the lines, ≤ max_points vertices
    per query (Overpass `around` on a linestring)."""
    parts, n = [], 0
    for line in lines:
        for i in range(0, len(line) - 1, 150):
            chunk = line[i:i + 151]
            parts.append('way["highway"](around:%d,%s);' % (AROUND_M, ",".join("%.5f,%.5f" % p for p in chunk)))
            n += len(chunk)
            if n >= max_points:
                yield "[out:json][timeout:180];(%s);out tags geom;" % "".join(parts)
                parts, n = [], 0
    if parts:
        yield "[out:json][timeout:180];(%s);out tags geom;" % "".join(parts)


def tag_queries(country):
    """Every motorcycle=no / motor_vehicle=no way of the country, in tiles
    (one country-wide query times out on the public server)."""
    area = 'area["ISO3166-1"="%s"][admin_level=2]->.c;' % country
    s, w, n, e = {"IN": (6.0, 68.0, 37.5, 97.5)}[country]
    step = 8.0
    lat = s
    while lat < n:
        lon = w
        while lon < e:
            bb = "(%g,%g,%g,%g)" % (lat, lon, min(lat + step, n), min(lon + step, e))
            yield ("[out:json][timeout:120];%s(way[\"highway\"][\"motorcycle\"=\"no\"](area.c)%s;"
                   "way[\"highway\"][\"motor_vehicle\"=\"no\"](area.c)%s;);out tags geom;" % (area, bb, bb))
            lon += step
        lat += step


def needs_network(sel, snapshot):
    if any(i not in snapshot for i in sel.get("way_ids", ())):
        return True
    return bool(sel.get("name") or sel.get("ref")) and not set(sel["highway"]) <= SNAPSHOT_CLASSES


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--country", default="in")
    ap.add_argument("--snapshot", help="Overpass JSON dump to use instead of the country-wide queries")
    ap.add_argument("--cache", help="directory to cache Overpass responses in (re-runs)")
    ap.add_argument("--legal-from", help="take the legal ways from every Overpass answer in this directory "
                    "(e.g. an older --cache) instead of querying; valid when it was fetched around a "
                    "superset of today's banned ways")
    args = ap.parse_args()
    cc = args.country.lower()

    with open(os.path.join(ROOT, "tools", "motorcycle_bans", cc + ".json")) as f:
        curated = json.load(f)
    roads = curated["roads"]

    ways = {}
    if args.snapshot:
        with open(args.snapshot) as f:
            ways = {w["id"]: w for w in json.load(f)["elements"] if w["type"] == "way"}
        print(f"snapshot: {len(ways)} ways")
    else:
        for i, q in enumerate(tag_queries(cc.upper())):
            got = overpass(q, args.cache)
            print(f"tag tile {i}: {len(got)} ways")
            ways.update((w["id"], w) for w in got)
    snapshot_ids = set(ways)
    for road in roads:
        sel = road["select"]
        if road["status"] == "banned" and not road.get("osm_missing") and \
                (not args.snapshot or needs_network(sel, snapshot_ids)):
            got = overpass(road_query(sel), args.cache)
            print(f"overpass {road['name']}: {len(got)} ways")
            ways.update((w["id"], w) for w in got)

    banned = banned_ways(ways, roads)

    by_road = {}
    for wid in sorted(banned):
        by_road.setdefault(banned[wid], []).append([(p["lat"], p["lon"]) for p in ways[wid]["geometry"]])
    by_road = {name: [simplify(l) for l in chain(lines)] for name, lines in by_road.items()}

    legal = {}
    # Per road, so editing one road re-fetches only its queries (--cache).
    queries = [q for name in sorted(by_road) for q in around_queries(by_road[name])]
    if args.legal_from:
        # Oldest first by file mtime (= fetch time, the cache is written once
        # per answer), so the newest copy of a way wins.
        # ponytail: still mixes the answers' fetch dates.
        known = {}
        for path in sorted(glob.glob(os.path.join(args.legal_from, "*.json")), key=os.path.getmtime):
            with open(path) as f:
                known.update((w["id"], w) for w in json.load(f).get("elements", ())
                             if w.get("type") == "way" and "geometry" in w)
        print(f"--legal-from: {len(known)} ways instead of {len(queries)} Overpass queries")
        legal = legal_ways(list(known.values()), banned, ways, roads)
        queries = []
    for i, q in enumerate(queries):
        got = overpass(q, args.cache)
        print(f"legal ways near banned lines {i + 1}/{len(queries)}: {len(got)} ways")
        legal.update(legal_ways(got, banned, ways, roads))
    grid = legal_index([[(p["lat"], p["lon"]) for p in w["geometry"]] for w in legal.values()])
    print(f"{len(legal)} legal car-routable ways near banned lines")

    stats = {}                                    # name: (km before, ambiguous km, sliver km)
    keep_alongside = {r["name"] for r in roads if r.get("keep_alongside")}
    detours = {r["name"]: r["detour"] for r in roads if r.get("detour")}
    for name, lines in by_road.items():
        if name in keep_alongside:
            stats[name] = (sum(length_m(l) for l in lines) / 1000, 0.0, 0.0)
            continue
        kept, amb, sliver = [], 0.0, 0.0
        for line in lines:
            k, a, s = drop_ambiguous(line, grid)
            kept += k
            amb += a
            sliver += s
        stats[name] = (sum(length_m(l) for l in lines) / 1000, amb / 1000, sliver / 1000)
        by_road[name] = kept
    by_road = {name: lines for name, lines in by_road.items() if lines}

    failed = []
    curated_names = set()
    row = "%-62s %6s %8s %9s %7s %8s %5s"
    print("\n" + row % ("road", "lines", "km", "ambiguous", "sliver", "kept", "drop%"))

    def report(name, flag=""):
        before, amb, sliver = stats.get(name, (0.0, 0.0, 0.0))
        kept = before - amb - sliver
        pct = "%5.0f" % (100 * (amb + sliver) / before) if before else "    -"
        print("%-62s %6d %8.1f %9.1f %7.1f %8.1f %s%s" % (name[:62], len(by_road.get(name, ())), before,
                                                          amb, sliver, kept, pct, flag))
    for road in roads:
        if road["status"] != "banned":
            continue
        curated_names.add(road["name"])
        report(road["name"], "  (osm_missing)" if road.get("osm_missing") else "")
        if road["name"] not in stats and not road.get("osm_missing"):
            failed.append(road["name"])
    for name in sorted(n for n in stats if n not in curated_names):
        report(name, "  (OSM tag)")
    for road in roads:
        if road["status"] == "allowed":
            n = sum(1 for w in ways.values() if selects(road["select"], w))
            print("allowed: %-61s %6d ways in the input" % (road["name"][:61], n))

    osm_only = {k: v for k, v in by_road.items() if k not in curated_names}
    total_km = sum(length_m(l) for ls in by_road.values() for l in ls) / 1000
    osm_km = sum(length_m(l) for ls in osm_only.values() for l in ls) / 1000
    before, amb, sliver = (sum(v[i] for v in stats.values()) for i in range(3))
    print(f"\nambiguous (a legal road alongside): {amb:.1f} km, slivers: {sliver:.1f} km, "
          f"of {before:.1f} km ({100 * (amb + sliver) / before:.1f} % dropped)")
    print("more than 50 % dropped: " + ("; ".join(
        f"{n} ({100 * (v[1] + v[2]) / v[0]:.0f} %)" for n, v in sorted(stats.items())
        if v[0] and (v[1] + v[2]) / v[0] > 0.5) or "none"))
    print(f"\ncurated banned roads: {len(curated_names)} ({sum(1 for r in roads if r.get('osm_missing'))} osm_missing), "
          f"allowed roads: {sum(1 for r in roads if r['status'] == 'allowed')}, "
          f"OSM-tag-only roads: {len(osm_only)} ({osm_km:.1f} km)")
    print(f"total: {len(by_road)} roads, {len(banned)} OSM ways, "
          f"{sum(len(l) for ls in by_road.values() for l in ls)} points, {total_km:.1f} km")
    if failed:
        sys.exit("curated banned roads matching no OSM way (fix the selector or mark osm_missing): "
                 + "; ".join(failed))

    now = datetime.datetime.now(datetime.timezone.utc)
    doc = {
        "version": int(now.strftime("%Y%m%d%H")),
        "country": cc.upper(),
        "generated": now.strftime("%Y-%m-%dT%H:%M:%SZ"),
        # keep_alongside: the app must not skip a leading run on these (a
        # ride from their service road would get onto the expressway).
        # detour: a point on a legal road beside it; with only closed routes
        # on offer the planner adds it as a stop (AppStatus.addDetourStop).
        "roads": [{"name": name, "lines": [[round(c, 5) for p in l for c in p] for l in lines],
                   **({"keep_alongside": True} if name in keep_alongside else {}),
                   **({"detour": detours[name]} if name in detours else {})}
                  for name, lines in sorted(by_road.items())],
    }
    out = os.path.join(ROOT, "website", "site", "data", "motorcycle-bans", cc + ".json")
    os.makedirs(os.path.dirname(out), exist_ok=True)
    with open(out, "w") as f:
        json.dump(doc, f, ensure_ascii=False, separators=(",", ":"))
    bundled = os.path.join(ROOT, "TripperDashPP", "Navigation", f"motorcycle-bans-{cc}.json")
    shutil.copyfile(out, bundled)
    print(f"wrote {out} ({os.path.getsize(out) / 1024:.0f} KB, version {doc['version']}) and {bundled}")


if __name__ == "__main__":
    main()
