"""
Mirror + drift guards for `SharedDestinationResolver.swift` and
`SharedDeepLink.swift` — the "Share to TripperDash++" parser.

The Swift resolver turns a shared Google/Apple Maps payload (URL or text)
into an ordered list of waypoints (or a search hint) that pre-fills the
planner. This mirror re-implements the PURE parsing (no network redirect
follow) and pins it against the real URL shapes both apps emit, so a Swift
refactor that breaks parsing trips CI on the Linux box (no Xcode here).

It also drift-guards the two Swift files: the presence of each URL shape's
handling and the deep-link round-trip contract.
"""
import re
import unittest
from pathlib import Path
from urllib.parse import urlparse, parse_qs, unquote

SWIFT_RESOLVER = (
    Path(__file__).resolve().parents[3]
    / "TripperDashPP/Navigation/SharedDestinationResolver.swift"
)
SWIFT_DEEPLINK = (
    Path(__file__).resolve().parents[3]
    / "TripperDashPP/Navigation/SharedDeepLink.swift"
)
SWIFT_GPX = (
    Path(__file__).resolve().parents[3]
    / "TripperDashPP/Navigation/GPXParser.swift"
)
SWIFT_APP_STATUS = (
    Path(__file__).resolve().parents[3]
    / "TripperDashPP/App/AppStatus.swift"
)
APP_INFO_PLIST = (
    Path(__file__).resolve().parents[3]
    / "TripperDashPP/TripperDashPP-Info.plist"
)
SWIFT_SHARE = (
    Path(__file__).resolve().parents[3]
    / "TripperDashPP/TripperDashShare/ShareViewController.swift"
)


# ---------------------------------------------------------------------------
# Python mirror of the pure parser
# ---------------------------------------------------------------------------

def valid_coord(lat, lon):
    if lat is None or lon is None:
        return None
    if -90 <= lat <= 90 and -180 <= lon <= 180 and not (lat == 0 and lon == 0):
        return (lat, lon)
    return None


def parse_latlon_pair(s):
    parts = s.split(",", 2)
    if len(parts) < 2:
        return None
    try:
        lat = float(parts[0].strip())
        lon = float(parts[1].strip())
    except ValueError:
        return None
    return valid_coord(lat, lon)


def parse_at_coord(s):
    i = s.find("@")
    if i < 0:
        return None
    tail = s[i + 1:]
    head = ""
    for ch in tail:
        if ch.isdigit() or ch in ".-,":
            head += ch
        else:
            break
    return parse_latlon_pair(head)


def parse_bang_coord(s):
    matches = list(re.finditer(r"!3d(-?\d+(?:\.\d+)?)!4d(-?\d+(?:\.\d+)?)(?=[!/?#&]|$)", s))
    if not matches:
        return None
    match = matches[-1]
    return valid_coord(float(match[1]), float(match[2]))


def parse_apple(url):
    q = parse_qs(urlparse(url).query)
    def val(k):
        for key in q:
            if key.lower() == k:
                return q[key][0]
        return None
    out = []
    for key in ("saddr", "daddr"):
        v = val(key)
        if v is not None:
            c = parse_latlon_pair(v)
            if c:
                out.append({"coord": c, "name": None})
            elif v:
                out.append({"coord": None, "name": v})
    if out:
        return out
    name = None
    nv = val("name")
    if nv:
        name = nv
    else:
        qv = val("q")
        if qv and parse_latlon_pair(qv) is None:
            name = qv
    for key in ("ll", "sll", "q", "coordinate"):
        v = val(key)
        if v:
            c = parse_latlon_pair(v)
            if c:
                return [{"coord": c, "name": name}]
    if name:
        return [{"coord": None, "name": name}]
    return None


def parse_google(url):
    parsed = urlparse(url)
    path = parsed.path
    full = url

    m = re.search(r"/dir/", path)
    if m:
        tail = path[m.end():]
        segs = [s for s in tail.split("/")
                if s and not s.startswith("@") and not s.startswith("data=")]
        out = []
        for seg in segs:
            decoded = unquote(seg).replace("+", " ")
            c = parse_latlon_pair(decoded)
            if c:
                out.append({"coord": c, "name": None})
            elif decoded:
                out.append({"coord": None, "name": decoded})
        if out:
            return out

    # saddr/daddr query route (Google's "directions" share).
    q0 = parse_qs(parsed.query)

    def qv(k):
        for key in q0:
            if key.lower() == k:
                return q0[key][0]
        return None

    route = []
    for key in ("saddr", "daddr"):
        v = qv(key)
        if not v:
            continue
        # Google joins multiple destinations in one daddr with "to:".
        decoded = unquote(v).replace("+", " ")
        for seg in decoded.split("to:"):
            seg = seg.strip()
            if not seg:
                continue
            c = parse_latlon_pair(seg)
            if c:
                route.append({"coord": c, "name": None})
            else:
                route.append({"coord": None, "name": seg})
    if route:
        return route

    place_name = None
    m = re.search(r"/place/", path)
    if m:
        tail = path[m.end():]
        seg = tail.split("/")[0] if tail.split("/") else ""
        decoded = unquote(seg).replace("+", " ")
        if decoded and not decoded.startswith("@"):
            place_name = decoded

    q = parse_qs(parsed.query)
    for key in q:
        if key.lower() in ("q", "query", "destination"):
            v = q[key][0]
            c = parse_latlon_pair(v)
            if c:
                return [{"coord": c, "name": place_name}]
            elif place_name is None and v:
                place_name = v

    c = parse_bang_coord(unquote(full))
    if c:
        return [{"coord": c, "name": place_name}]

    c = parse_at_coord(full)
    if c:
        return [{"coord": c, "name": place_name}]
    if place_name:
        return [{"coord": None, "name": place_name}]
    return None


def parse_kurviger(url):
    """Mirror of Swift parseKurviger: every `point` in order, named by `pname.N`."""
    q = parse_qs(urlparse(url).query)
    points = q.get("point", [])
    truncated = any(
        k.startswith(pre) and (int(k[len(pre):]) if k[len(pre):].isdigit() else 0) >= len(points)
        for k in q for pre in ("pname.", "shaping."))
    out = []
    for i, p in enumerate(points):
        c = parse_latlon_pair(p)
        if c:
            shaping = (q.get(f"shaping.{i}") or [""])[0] == "true"
            name = None if truncated or shaping else ((q.get(f"pname.{i}") or [None])[0] or None)
            out.append({"coord": c, "name": name})
    return out or None


def is_calimoto(url):
    h = (urlparse(url).netloc or "").lower()
    return h == "calimoto.com" or h.endswith(".calimoto.com")


# Mirror of Swift CalimotoImporter's pure parts.
CALIMOTO_POINTS_RE = r'https://[^"\\\s]+_points\.json'
CALIMOTO_TITLE_RE = r'(?<=<title>)[^<]+(?=</title>)'
ENTITIES = [("&lt;", "<"), ("&gt;", ">"), ("&quot;", '"'), ("&#x27;", "'"), ("&#39;", "'"), ("&amp;", "&")]


def calimoto_points_url(page):
    m = re.search(CALIMOTO_POINTS_RE, page)
    return m.group(0) if m else None


def calimoto_title(page):
    m = re.search(CALIMOTO_TITLE_RE, page)
    if not m:
        return None
    t = m.group(0)
    for e, c in ENTITIES:
        t = t.replace(e, c)
    return t.strip() or None


def is_supported_maps_url(url):
    """Mirror of Swift SharedDestinationResolver.isSupportedMapsURL: True for
    Google Maps / Apple Maps / geo: URLs, False for everything else."""
    parsed = urlparse(url)
    scheme = (parsed.scheme or "").lower()
    if scheme == "geo":
        return True
    host = (parsed.netloc or "").lower()
    if "google." in host or "goo.gl" in host:
        return True
    if "maps.apple" in host:
        return True
    if "kurviger." in host or host == "kurv.gr":
        return True
    return is_calimoto(url)


def parse(url=None, text=None):
    if url and is_calimoto(url):
        return ("empty", None)  # the app fetches the track (CalimotoImporter)
    if url:
        host = (urlparse(url).netloc or "").lower()
        scheme = (urlparse(url).scheme or "").lower()
        if "maps.apple" in host:
            wps = parse_apple(url)
            if wps:
                return ("waypoints", wps)
        if "google." in host or "goo.gl" in host:
            wps = parse_google(url)
            if wps:
                return ("waypoints", wps)
        if "kurviger." in host:
            wps = parse_kurviger(url)
            if wps:
                return ("waypoints", wps)
        if scheme == "geo":
            body = url.replace("geo:", "").split("?")[0]
            c = parse_latlon_pair(body)
            if c:
                return ("waypoints", [{"coord": c, "name": None}])
    if text and text.strip():
        c = parse_latlon_pair(text.strip())
        if c:
            return ("waypoints", [{"coord": c, "name": None}])
        # search hint: strip URLs, first non-empty line
        stripped = re.sub(r"https?://\S+", "", text)
        for line in stripped.splitlines():
            line = line.strip()
            if line:
                return ("searchHint", line)
    return ("empty", None)


# ---------------------------------------------------------------------------
# Tests — real-world URL shapes
# ---------------------------------------------------------------------------

class AppleMapsTests(unittest.TestCase):
    def test_single_place_ll(self):
        kind, wps = parse(url="https://maps.apple.com/?ll=50.0755,14.4378&q=Prague")
        self.assertEqual(kind, "waypoints")
        self.assertEqual(len(wps), 1)
        self.assertAlmostEqual(wps[0]["coord"][0], 50.0755)
        self.assertEqual(wps[0]["name"], "Prague")

    def test_route_saddr_daddr_coords(self):
        kind, wps = parse(
            url="https://maps.apple.com/?saddr=50.08,14.43&daddr=49.95,14.10")
        self.assertEqual(kind, "waypoints")
        self.assertEqual(len(wps), 2)
        self.assertAlmostEqual(wps[1]["coord"][0], 49.95)

    def test_place_name_only(self):
        kind, wps = parse(url="https://maps.apple.com/?q=Okor%20Castle")
        self.assertEqual(kind, "waypoints")
        self.assertIsNone(wps[0]["coord"])
        self.assertEqual(wps[0]["name"], "Okor Castle")

    def test_new_place_endpoint_coordinate_and_name(self):
        # New maps.apple.com/place?… form (what maps.apple/p/<id> redirects to).
        kind, wps = parse(
            url="https://maps.apple.com/place?address=Zvolen&coordinate=48.576456,19.122979&name=Zvolen&map=explore")
        self.assertEqual(kind, "waypoints")
        self.assertAlmostEqual(wps[0]["coord"][0], 48.576456, places=4)
        self.assertAlmostEqual(wps[0]["coord"][1], 19.122979, places=4)
        self.assertEqual(wps[0]["name"], "Zvolen")


class GoogleMapsTests(unittest.TestCase):
    def test_place_at_coord(self):
        kind, wps = parse(
            url="https://www.google.com/maps/place/Nizbor/@49.9541,14.0012,15z")
        self.assertEqual(kind, "waypoints")
        self.assertAlmostEqual(wps[0]["coord"][0], 49.9541)
        self.assertEqual(wps[0]["name"], "Nizbor")

    def test_place_bang_coord_wins_shape(self):
        kind, wps = parse(
            url="https://www.google.com/maps/place/X/@49.9,14.0,15z/data=!3d49.95!4d14.05")
        self.assertEqual(kind, "waypoints")
        self.assertEqual(wps[0]["coord"], (49.95, 14.05))

    def test_last_place_pin_wins_and_can_precede_query_parameter(self):
        kind, wps = parse(url="https://www.google.com/maps/place/X/@10,76,15z/"
                              "data=!3d10.1!4d76.1!3d10.2!4d76.2&hl=en")
        self.assertEqual(kind, "waypoints")
        self.assertEqual(wps, [{"coord": (10.2, 76.2), "name": "X"}])
        self.assertEqual(parse_bang_coord("!3d10!4d76&hl=en"), (10, 76))
        self.assertIsNone(parse_bang_coord("!3d10!4d76!3d91!4d77"))

    def test_reported_kerala_short_link_targets_use_pin_not_camera(self):
        for name, camera, pin in (
            ("Lulu+Cyber+Tower+1", "10.0100188,76.3631891", (10.0100135, 76.365764)),
            ("Royal+Enfield+Service+Center", "10.0320817,76.3101515", (10.0320764, 76.3127264)),
        ):
            kind, wps = parse(url=f"https://www.google.com/maps/place/{name}/@{camera},17z/"
                                  f"data=!3m1!4b1!4m6!3m5!8m2!3d{pin[0]}!4d{pin[1]}!16s")
            self.assertEqual(kind, "waypoints")
            self.assertEqual(wps[0]["coord"], pin)
            self.assertEqual(wps[0]["name"], name.replace("+", " "))

    def test_percent_encoded_negative_pin(self):
        _, wps = parse(url="https://www.google.com/maps/place/X/@10,76,15z/"
                           "data=%213d-33.86%214d-151.2%2116s")
        self.assertEqual(wps[0]["coord"], (-33.86, -151.2))

    def test_pin_must_be_one_complete_valid_pair(self):
        for raw in ("!3d10!2m1!4d76", "!3d10!4d76oops", "!3d91!4d76",
                    "!3d10!4d181", "!3dNaN!4d76", "!3d10!4dInfinity"):
            self.assertIsNone(parse_bang_coord(raw))

    def test_multi_stop_with_embedded_pin_keeps_all_stops(self):
        _, wps = parse(url="https://www.google.com/maps/dir/10,76/11,77/12,78/"
                           "@9,75,10z/data=!3d12!4d78")
        self.assertEqual([wp["coord"] for wp in wps], [(10, 76), (11, 77), (12, 78)])

    def test_dir_multi_wp(self):
        kind, wps = parse(
            url="https://www.google.com/maps/dir/Zvolenaves/Okor/49.95,14.00/Krivoklat")
        self.assertEqual(kind, "waypoints")
        self.assertEqual(len(wps), 4)
        self.assertEqual(wps[0]["name"], "Zvolenaves")
        self.assertAlmostEqual(wps[2]["coord"][0], 49.95)
        self.assertEqual(wps[3]["name"], "Krivoklat")

    def test_query_latlon(self):
        kind, wps = parse(url="https://maps.google.com/?q=50.1,14.2")
        self.assertEqual(kind, "waypoints")
        self.assertAlmostEqual(wps[0]["coord"][1], 14.2)

    def test_saddr_daddr_route(self):
        # Google "directions" share: start coords + named destination
        # (the exact shape from a real maps.app.goo.gl route link).
        kind, wps = parse(
            url="https://www.google.com/maps?saddr=50.2326281,14.1760057&daddr=Zvolen%C4%9Bves&dirflg=dh")
        self.assertEqual(kind, "waypoints")
        self.assertEqual(len(wps), 2)
        self.assertAlmostEqual(wps[0]["coord"][0], 50.2326281, places=4)
        self.assertIsNone(wps[0]["name"])
        self.assertIsNone(wps[1]["coord"])
        self.assertEqual(wps[1]["name"], "Zvoleněves")

    def test_saddr_daddr_multi_stop_to(self):
        # Google multi-stop share packs extra destinations into daddr via
        # "to:" — my location -> Zvoleněves -> Prague.
        kind, wps = parse(
            url="https://www.google.com/maps?saddr=50.2326535,14.1760055&daddr=Zvolen%C4%9Bves+to:Prague&dirflg=dh")
        self.assertEqual(kind, "waypoints")
        self.assertEqual(len(wps), 3)
        self.assertAlmostEqual(wps[0]["coord"][0], 50.2326535, places=4)
        self.assertEqual(wps[1]["name"], "Zvoleněves")
        self.assertEqual(wps[2]["name"], "Prague")


class KurvigerTests(unittest.TestCase):
    # Real expansion of https://kurv.gr/3GJsM (first 301 Location): three
    # points, pname indices beyond the point count (a Kurviger quirk) and
    # shaping flags.
    URL = ("https://kurviger.de/?point=53.245649%2C10.452933&point=52.565082%2C11.984711"
           "&point=51.403381%2C12.923763&locale=de&vehicle=motorcycle"
           "&weighting=curvaturefastest&pname.0=Elbebr%C3%BCcke%20D%C3%B6mitz"
           "&pname.1=Arendsee&pname.2=Brockenblick&pname.4=Schloss%20Altenhausen"
           "&shaping.3=true&document_title=Harburg%20-%20Falkenhain")

    def test_truncated_link_drops_names(self):
        # pname.4 / shaping.3 past the 3 points: the link lost points, so
        # "Elbebrücke Dömitz" etc. would sit ~50-150 km off. No names at all.
        kind, wps = parse(url=self.URL)
        self.assertEqual(kind, "waypoints")
        self.assertEqual(len(wps), 3)
        self.assertAlmostEqual(wps[0]["coord"][0], 53.245649, places=5)
        self.assertAlmostEqual(wps[2]["coord"][1], 12.923763, places=5)
        self.assertEqual([w["name"] for w in wps], [None, None, None])

    def test_aligned_link_names_real_stops_only(self):
        # kurv.gr/LbLaJ shape: shaping points carry road names ("L 409").
        kind, wps = parse(url="https://kurviger.de/?point=49.782494%2C7.9568&pname.0=Start"
                              "&point=49.793862%2C7.920515&pname.1=Neu-Bamberger%20Stra%C3%9Fe%2C%20L%20409&shaping.1=true"
                              "&point=49.8097%2C7.947189&pname.2=Lunch")
        self.assertEqual([w["name"] for w in wps], ["Start", None, "Lunch"])

    def test_index_on_last_point_is_not_truncation(self):
        # pname.N == count-1 is in range (boundary of the >= check).
        kind, wps = parse(url="https://kurviger.de/?point=50.1%2C14.1&point=50.2%2C14.2&pname.1=End")
        self.assertEqual(wps[1]["name"], "End")
        kind, wps = parse(url="https://kurviger.de/?point=50.1%2C14.1&point=50.2%2C14.2&pname.2=X&pname.1=End")
        self.assertIsNone(wps[1]["name"])

    def test_unnamed_shaping_points_kept(self):
        # Shaping points keep the curvy shape of the planned route.
        kind, wps = parse(url="https://kurviger.com/en?point=35.52355%2C-82.52869"
                              "&point=35.49974%2C-82.5217&shaping.1=true&weight.1=fastest")
        self.assertEqual(kind, "waypoints")
        self.assertEqual(len(wps), 2)
        self.assertIsNone(wps[1]["name"])
        # shaping.N=false is a real stop and keeps its name.
        kind, wps = parse(url="https://kurviger.de/?point=50.1%2C14.1&point=50.2%2C14.2&pname.1=End&shaping.1=false")
        self.assertEqual(wps[1]["name"], "End")

    def test_api_host_gpx_link(self):
        kind, wps = parse(url="https://api.kurviger.de/route?point=49.782494%2C7.9568"
                              "&pname.0=Continue&point=49.793862%2C7.920515")
        self.assertEqual(kind, "waypoints")
        self.assertEqual(len(wps), 2)

    def test_supported_and_short_link(self):
        self.assertTrue(is_supported_maps_url("https://kurv.gr/3GJsM"))
        self.assertTrue(is_supported_maps_url("https://kurviger.com/en?point=1,2"))

    def test_swift_guards(self):
        swift = SWIFT_RESOLVER.read_text(encoding="utf-8")
        # The parse branch itself and the short-link line (not just tokens).
        self.assertIn('if host.contains("kurviger.") {\n                if let wps = parseKurviger(u)', swift)
        self.assertIn('if h == "kurv.gr" { return true }', swift)
        self.assertIn('let shaping = items.contains { $0.name == "shaping.\\(i)" && $0.value == "true" }', swift)
        self.assertIn('let name = truncated || shaping ? nil :', swift)
        self.assertIn('["pname.", "shaping."]', swift)
        self.assertIn('>= points.count', swift)
        # Unexpanded kurv.gr: no search hint from the route title.
        self.assertIn('if (u.host ?? "").lowercased() == "kurv.gr" { return .empty }', swift)
        app = SWIFT_APP_STATUS.read_text(encoding="utf-8")
        # Long shared routes thinned like a GPX track; named (real) stops are
        # force-kept by reduce, shaping points come unnamed from parseKurviger.
        self.assertIn("if resolved.count > RoutePoint.navigableCap {", app)
        self.assertIn("RoutePoint(coordinate: $0, name: r.name)", app)
        self.assertIn("GPXGeometry.reduce(located, cap: RoutePoint.navigableCap, hardCap: MapProvider.current == .google)", app)


class CalimotoTests(unittest.TestCase):
    # Shape of a real calimoto.com/en/calimotour/<slug>-r-<id> page: the
    # tour JSON is escaped inside a Next.js payload.
    PAGE = ('<head><title>Étape 3 | Habay &gt; Vaux-sur-Sûre</title></head>'
            '...\\"points\\":{\\"__type\\":\\"File\\",\\"name\\":\\"10eef_points.json\\",'
            '\\"url\\":\\"https://parse-file-storage.s3.amazonaws.com/parse-files/'
            '10eef38e50972b5184535bf66db5ba3a_points.json\\"},\\"image\\":...')

    def test_points_url_from_escaped_json(self):
        self.assertEqual(
            calimoto_points_url(self.PAGE),
            "https://parse-file-storage.s3.amazonaws.com/parse-files/"
            "10eef38e50972b5184535bf66db5ba3a_points.json")

    def test_title_with_entities(self):
        self.assertEqual(calimoto_title(self.PAGE), "Étape 3 | Habay > Vaux-sur-Sûre")

    def test_host_match_is_exact(self):
        self.assertTrue(is_calimoto("https://app.calimoto.com/Wwfw/x"))
        self.assertTrue(is_calimoto("https://calimoto.com/r/abc"))
        self.assertFalse(is_calimoto("https://notcalimoto.com/r/abc"))

    def test_link_shapes_supported_but_not_parsed_here(self):
        for u in ("https://m.calimoto.com/r/nfRATd8B8l",
                  "https://calimoto.com/calimotour/tulleys-tea-room-out-r-XoxlGNhnAc"):
            self.assertTrue(is_supported_maps_url(u))
            # Text around the link must not turn into a search hint: the
            # extension passes the raw link to the app instead.
            self.assertEqual(parse(url=u, text="My route " + u)[0], "empty")

    def test_swift_matches_mirror(self):
        swift = SWIFT_GPX.read_text(encoding="utf-8")
        self.assertIn('#"https://[^"\\\\\\s]+_points\\.json"#', swift)
        self.assertIn('#"(?<=<title>)[^<]+(?=</title>)"#', swift)
        for e, _ in ENTITIES:
            self.assertIn(f'"{e}"', swift)
        self.assertIn("kind: .track", swift)
        resolver = SWIFT_RESOLVER.read_text(encoding="utf-8")
        self.assertIn('h == "calimoto.com" || h.hasSuffix(".calimoto.com")', resolver)
        self.assertIn("isCalimoto(u) { return .empty }", resolver)
        app = SWIFT_APP_STATUS.read_text(encoding="utf-8")
        self.assertIn("CalimotoImporter.importRoute(from: shared)", app)


class GPXOpenInTests(unittest.TestCase):
    """A .gpx shared from another app reaches onOpenURL as a file URL."""

    def test_document_type_declared(self):
        plist = APP_INFO_PLIST.read_text(encoding="utf-8")
        self.assertIn("<key>CFBundleDocumentTypes</key>", plist)
        self.assertIn("<key>UTImportedTypeDeclarations</key>", plist)
        self.assertGreaterEqual(plist.count("<string>com.topografix.gpx</string>"), 2)
        self.assertIn("<string>gpx</string>", plist)
        # A copy into Inbox (deleted after import), never the sender's file.
        self.assertRegex(plist, r"<key>LSSupportsOpeningDocumentsInPlace</key>\s*<false/>")

    def test_file_url_imported_like_import_gpx(self):
        app = SWIFT_APP_STATUS.read_text(encoding="utf-8")
        self.assertIn("if url.isFileURL {", app)
        self.assertIn("try GPXImporter.importRoute(from: url)", app)
        self.assertIn("savedRoutesStore.add(try await load())", app)
        self.assertIn('url.path.contains("/Inbox/")', app)

    def test_failure_alert_and_latest_wins(self):
        app = SWIFT_APP_STATUS.read_text(encoding="utf-8")
        self.assertIn("sharedImportError = (error as? LocalizedError)?.errorDescription", app)
        body = app.split("func importSharedRoute", 1)[1].split("\n    }\n", 1)[0]
        self.assertIn("pendingShare = nil", body)
        self.assertIn("pendingShare = nil   // latest wins here too", body)
        self.assertIn('if !staged && isShare { sharedImportError = ', app)
        # The Live Activity's tripperdash://ride decodes to .empty: no alert.
        self.assertIn('["open", "plan", "search"].contains((url.host ?? "").lowercased())', app)
        # A newer real share clears an older held failure.
        self.assertIn("if isShare { sharedImportError = nil }", app)
        for f in (SWIFT_APP_STATUS.parents[1] / "TripperDashWidgets").glob("*.swift"):
            for host in re.findall(r'tripperdash://(\w+)', f.read_text(encoding="utf-8")):
                self.assertNotIn(host, ("open", "plan", "search"), f"{f.name}: host {host} would alert")
        picker = (SWIFT_APP_STATUS.parents[1] / "UI/MapPickerView.swift").read_text(encoding="utf-8")
        # Read in body (by value) so setting it with the gate open re-renders.
        self.assertIn(".sharedImportAlert(error: status.sharedImportError, gateOpen: shareGateOpen) {", picker)
        self.assertIn("get: { gateOpen && error != nil }", picker)
        self.assertIn("status.sharedImportError = nil", picker)
        self.assertIn('Text(error ?? "")', picker)

    def test_long_route_cap_behaviour(self):
        # Mirror of the >navigableCap thinning: 50 unnamed points (kurv.gr/LbLaJ
        # size) through the GPX reduce mirror -> <=40, both ends kept.
        from tests import gpx_geometry_mirror as g
        pts = [g.Pt(49.78 + i * 0.006, 7.95 + (0.01 if i % 2 else 0.0)) for i in range(50)]
        kept = g.reduce(pts, cap=40)
        self.assertLessEqual(len(kept), 40)
        self.assertIs(kept[0], pts[0])
        self.assertIs(kept[-1], pts[-1])
        # A real (named) stop on a straight stretch, where Douglas-Peucker
        # would drop it, survives; unnamed shaping points go first.
        line = [g.Pt(49.78 + i * 0.006, 7.95) for i in range(50)]
        line[25].name = "Lunch"
        kept = g.reduce(line, cap=40)
        self.assertLessEqual(len(kept), 40)
        self.assertIn(line[25], kept)
        self.assertLess(len(g.reduce([g.Pt(p.lat, p.lon) for p in line], cap=40)), len(kept))

    def test_extension_explains_file_shares(self):
        share = SWIFT_SHARE.read_text(encoding="utf-8")
        self.assertIn("shared.isFileURL", share)


class TextFallbackTests(unittest.TestCase):
    def test_bare_latlon(self):
        kind, wps = parse(text="50.0755, 14.4378")
        self.assertEqual(kind, "waypoints")
        self.assertAlmostEqual(wps[0]["coord"][0], 50.0755)

    def test_name_and_url_yields_hint_when_url_unparseable(self):
        kind, hint = parse(text="Cool Cafe\nhttps://example.com/nope")
        self.assertEqual(kind, "searchHint")
        self.assertEqual(hint, "Cool Cafe")

    def test_empty(self):
        kind, _ = parse(text="   ")
        self.assertEqual(kind, "empty")


class UnsupportedSourceTests(unittest.TestCase):
    def test_supported_google(self):
        self.assertTrue(is_supported_maps_url(
            "https://www.google.com/maps/place/X/@49.9,14.0,15z"))

    def test_supported_google_shortlink(self):
        self.assertTrue(is_supported_maps_url("https://maps.app.goo.gl/abcd"))

    def test_supported_apple(self):
        self.assertTrue(is_supported_maps_url(
            "https://maps.apple.com/?ll=50.07,14.43"))

    def test_supported_apple_shortform(self):
        self.assertTrue(is_supported_maps_url("https://maps.apple/p/xyz123"))

    def test_supported_geo_uri(self):
        self.assertTrue(is_supported_maps_url("geo:50.07,14.43"))

    def test_unsupported_waze(self):
        self.assertFalse(is_supported_maps_url(
            "https://waze.com/ul?ll=50.07,14.43"))

    def test_unsupported_random_article(self):
        self.assertFalse(is_supported_maps_url(
            "https://example.com/blog/best-roads"))

    def test_unsupported_bing_maps(self):
        self.assertFalse(is_supported_maps_url(
            "https://www.bing.com/maps?cp=50.07~14.43"))


class ValidationTests(unittest.TestCase):
    def test_null_island_rejected(self):
        self.assertIsNone(valid_coord(0, 0))

    def test_out_of_range_rejected(self):
        self.assertIsNone(valid_coord(91, 14))
        self.assertIsNone(valid_coord(50, 181))


# ---------------------------------------------------------------------------
# Drift guards — the Swift files still handle each shape
# ---------------------------------------------------------------------------

class SwiftDriftGuards(unittest.TestCase):
    def setUp(self):
        self.resolver = SWIFT_RESOLVER.read_text(encoding="utf-8")
        self.deeplink = SWIFT_DEEPLINK.read_text(encoding="utf-8")

    def test_apple_maps_handled(self):
        self.assertIn("maps.apple.com", self.resolver)
        for k in ("saddr", "daddr", "ll"):
            self.assertIn(k, self.resolver, f"Apple key {k} missing")

    def test_google_shapes_handled(self):
        for token in ("/dir/", "/place/", "!3d", "!4d", "@"):
            self.assertIn(token, self.resolver, f"Google token {token} missing")

    def test_google_pin_priority_matches_mirror(self):
        from tests.swift_source import decl_body, strip_comments
        body = decl_body(strip_comments(self.resolver), "static func parseGoogleMaps")
        self.assertLess(body.index('path.range(of: "/dir/")'), body.index("parseBangCoord("))
        self.assertLess(body.index('["saddr", "daddr"]'), body.index("parseBangCoord("))
        self.assertLess(body.index("parseBangCoord("), body.index("parseAtCoord("))
        self.assertIn("full.removingPercentEncoding ?? full", body)
        scanner = decl_body(strip_comments(self.resolver), "static func parseBangCoord")
        self.assertIn(r"!3d(-?\d+(?:\.\d+)?)!4d(-?\d+(?:\.\d+)?)(?=[!/?#&]|$)", scanner)
        self.assertIn(").last", scanner)
        self.assertNotIn(".backwards", scanner)

    def test_short_link_expanded(self):
        self.assertIn("maps.app.goo.gl", self.resolver)
        self.assertIn("followRedirect", self.resolver)

    def test_kurviger_handled(self):
        for token in ('"kurv.gr"', '"kurviger."', '"point"', '"pname.', "parseKurviger"):
            self.assertIn(token, self.resolver, f"Kurviger token {token} missing")
        share = SWIFT_SHARE.read_text(encoding="utf-8")
        self.assertIn("Kurviger", share)

    def test_null_island_guard_present(self):
        self.assertIn("lat == 0 && lon == 0", self.resolver)

    def test_graceful_search_hint_fallback(self):
        self.assertIn("searchHint", self.resolver)

    def test_unsupported_source_guard_present(self):
        # Resolver exposes the supported-source check; the Share extension
        # uses it to reject non-Maps shares with a friendly alert.
        self.assertIn("isSupportedMapsURL", self.resolver)
        share = SWIFT_SHARE.read_text(encoding="utf-8")
        self.assertIn("isSupportedMapsURL", share)
        self.assertIn("showUnsupported", share)

    def test_google_place_pin_lookup_only_in_the_app(self):
        # Both app resolve calls pass the locator; the share extension has no
        # web view to run it and hands the raw link over instead.
        app = SWIFT_APP_STATUS.read_text(encoding="utf-8")
        self.assertEqual(app.count("placeLocator: { await self.googlePlacePin($0) }, urlFollower: follow)"), 2)
        # Not during a ride: a full web map next to the dash stream.
        self.assertIn("if rideActive { return nil }\n        return await GooglePlaceLocator.locate(url)", app)
        share = SWIFT_SHARE.read_text(encoding="utf-8")
        self.assertNotIn("placeLocator", share)
        # The share text rides along with the raw link, and the app searches it
        # when the link gives nothing (failed expansion, no pin, ?cid= only).
        self.assertIn("Self.rawURLDeepLink(raw, text: text)", share)
        # ...and it is the link the extension already expanded, so a failed
        # second expansion in the app can't lose the place.
        self.assertIn("let raw = expanded ?? url ?? SharedDestinationResolver.firstURL(in: text)", share)
        self.assertIn("expanded = await SharedDestinationResolver.followRedirect($0)", share)
        self.assertIn('[URLQueryItem(name: "text", value: $0)]', share)
        # ...except a Kurviger route title, which must not become a place search.
        self.assertIn('(routeTitle ? [] : text.map {', share)
        self.assertIn('text: items.first(where: { $0.name == "text" })?.value, url: raw,', app)
        pbx = (SWIFT_APP_STATUS.parents[1] / "TripperDashPP.xcodeproj/project.pbxproj").read_text(encoding="utf-8")
        self.assertIn("GooglePlaceLocator.swift in Sources */,", pbx)

    def test_share_shows_progress_while_resolving(self):
        # The app opens on the map and the route appears seconds later (a
        # Google place's web page takes ~5 s): the rider must see it's working.
        app = SWIFT_APP_STATUS.read_text(encoding="utf-8")
        self.assertIn('if isShare { shareProgress = "Finding the shared place…" }\n            defer { shareProgress = nil }', app)
        self.assertIn('shareProgress = "Importing the shared route…"\n                defer { shareProgress = nil }', app)
        picker = (SWIFT_APP_STATUS.parents[1] / "UI/MapPickerView.swift").read_text(encoding="utf-8")
        self.assertIn("if let progress = status.shareProgress {", picker)
        # Mid-screen: at the top (build 4) it covered the favorites card under the search bar.
        # A direct child of the full-size ZStack (centred), not inside a top-pinned VStack.
        lead_in = picker.split("if let progress = status.shareProgress {", 1)[0].rsplit("\n\n", 1)[1]
        self.assertNotIn("VStack", lead_in)
        # The GPX "Open in" import and a parked share's replay wait for a fix too.
        self.assertIn('shareProgress = "Importing the shared route…"\n                defer { shareProgress = nil }\n                await importSharedRoute { try GPXImporter', app)
        self.assertIn('status.shareProgress = "Finding the shared place…"\n                defer { status.shareProgress = nil }\n                await status.beginPlanningFromShared(share, replay: true)', picker)
        # Observed (an @ObservationIgnored one would never show) and announced to VoiceOver.
        self.assertIn("    var shareProgress: String? {\n        didSet { if let shareProgress { UIAccessibility.post(notification: .announcement", app)

    def test_deeplink_roundtrip_contract(self):
        # encode + decode both present, scheme constant matches Info.plist
        self.assertIn('static let scheme = "tripperdash"', self.deeplink)
        self.assertIn("func encode", self.deeplink)
        self.assertIn("func decode", self.deeplink)
        self.assertIn('name: "wp"', self.deeplink)


if __name__ == "__main__":
    unittest.main()
