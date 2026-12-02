#!/usr/bin/env python3
"""Build the list of roads closed to motorcycles for one country (stdlib only).

    python3 tools/motorcycle_bans/build.py                 # India, from Overpass
    python3 tools/motorcycle_bans/build.py --snapshot q.json --cache /tmp/ovp

banned ways = OSM motorcycle=no, or motor_vehicle=no without motorcycle=yes,
              on roads a car can drive
            ∪ the curated `banned` roads in tools/motorcycle_bans/<cc>.json
            − the curated `allowed` roads (by way ID; they override OSM tags)

Ways under construction / proposed are skipped. Connected ways are joined
and simplified (Ramer–Douglas–Peucker, 5 m) and rounded to 5 decimals, then written to
website/site/data/motorcycle-bans/<cc>.json (served to the app) and copied
into the app bundle (TripperDashPP/Navigation/motorcycle-bans-<cc>.json).

`--snapshot` reads an Overpass JSON dump (`out tags geom`) that holds every
highway=motorway/motorway_link of the country plus every motorcycle=no /
motor_vehicle=no way; only curated roads it can't cover (other highway
classes, missing way IDs) are fetched from Overpass then.
"""
import argparse
import datetime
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
# Not drivable by car: an OSM motorcycle=no there says nothing about routing.
NOT_ROADS = {"footway", "path", "cycleway", "bridleway", "steps", "pedestrian", "track",
             "busway", "bus_guideway", "corridor", "platform", "raceway", "escape"}
NOT_BUILT = {"construction", "proposed"}
# The snapshot holds every way of these classes (and every tag-banned way).
SNAPSHOT_CLASSES = {"motorway", "motorway_link"}
SIMPLIFY_M = 5.0


# --- pure logic (mirrored by tools/fake_dash/tests/test_motorcycle_bans_build.py) ---

def tag_banned(tags):
    """OSM says no motorcycles here, on a road a car could be routed along."""
    hw = tags.get("highway")
    if not hw or hw in NOT_ROADS or hw in NOT_BUILT:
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

    failed = []
    curated_names = set()
    print("\n%-70s %6s %9s" % ("curated road", "lines", "km"))
    for road in roads:
        if road["status"] != "banned":
            continue
        curated_names.add(road["name"])
        lines = by_road.get(road["name"], [])
        km = sum(length_m(l) for l in lines) / 1000
        flag = "  (osm_missing)" if road.get("osm_missing") else ""
        print("%-70s %6d %9.1f%s" % (road["name"][:70], len(lines), km, flag))
        if not lines and not road.get("osm_missing"):
            failed.append(road["name"])
    for road in roads:
        if road["status"] == "allowed":
            n = sum(1 for w in ways.values() if selects(road["select"], w))
            print("allowed: %-61s %6d ways in the input" % (road["name"][:61], n))

    osm_only = {k: v for k, v in by_road.items() if k not in curated_names}
    total_km = sum(length_m(l) for ls in by_road.values() for l in ls) / 1000
    osm_km = sum(length_m(l) for ls in osm_only.values() for l in ls) / 1000
    print(f"\ncurated banned roads: {len(curated_names)} ({sum(1 for r in roads if r.get('osm_missing'))} osm_missing), "
          f"allowed roads: {sum(1 for r in roads if r['status'] == 'allowed')}, "
          f"OSM-tag-only roads: {len(osm_only)} ({osm_km:.1f} km)")
    print(f"total: {len(by_road)} roads, {len(banned)} ways, "
          f"{sum(len(l) for ls in by_road.values() for l in ls)} points, {total_km:.1f} km")
    if failed:
        sys.exit("curated banned roads matching no OSM way (fix the selector or mark osm_missing): "
                 + "; ".join(failed))

    now = datetime.datetime.now(datetime.timezone.utc)
    doc = {
        "version": int(now.strftime("%Y%m%d%H")),
        "country": cc.upper(),
        "generated": now.strftime("%Y-%m-%dT%H:%M:%SZ"),
        "roads": [{"name": name, "lines": [[round(c, 5) for p in l for c in p] for l in lines]}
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
