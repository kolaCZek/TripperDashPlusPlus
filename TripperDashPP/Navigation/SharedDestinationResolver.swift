//
//  SharedDestinationResolver.swift
//  TripperDashPP
//
//  "Share to TripperDash++" — Tesla-style. When the rider shares a place
//  or a route from Google Maps, Apple Maps, Kurviger or Calimoto into the app, this resolves
//  the shared payload (a URL or a plain-text blob) into an ordered list
//  of waypoints that pre-fill the planner.
//
//  Two halves:
//    • A PURE parser (`parse(...)`) — URL/text → [ResolvedWaypoint].
//      No I/O, fully unit-testable (Python mirror in
//      tools/fake_dash/tests/test_shared_destination_resolver.py).
//    • A thin async wrapper (`resolve(...)`) that first follows a
//      short-link redirect (maps.app.goo.gl carries NO coords —
//      it's a pure redirect) before handing the expanded URL to the
//      parser. Network only happens for the short-link case.
//
//  Graceful degradation (Martin, 8/2026): when nothing geocodable can be
//  extracted (offline short-link, unknown Google URL shape), we still
//  surface whatever human-readable label we found (place/road name) as a
//  `.searchHint` so the planner can open with its search field pre-filled
//  for a manual lookup — never a dead end.
//

import CoreLocation
import Foundation
import OSLog

private let log = Logger(subsystem: "eu.kolaczek.tripperdashpp", category: "ShareIntake")

/// One resolved stop from a shared link/text.
struct ResolvedWaypoint: Equatable, Sendable {
    /// Present when we recovered real coordinates.
    var coordinate: CLLocationCoordinate2D?
    /// Human-readable label (place/road name), when known.
    var name: String?
    /// The address the app found with a name-only stop's place.
    var addressLine: String?

    init(coordinate: CLLocationCoordinate2D? = nil, name: String? = nil) {
        self.coordinate = coordinate
        self.name = name
    }

    static func == (l: ResolvedWaypoint, r: ResolvedWaypoint) -> Bool {
        l.name == r.name
            && l.coordinate?.latitude == r.coordinate?.latitude
            && l.coordinate?.longitude == r.coordinate?.longitude
    }
}

/// Outcome of resolving a shared payload.
enum ShareResolution: Equatable, Sendable {
    /// One or more stops with coordinates — pre-fill the planner directly.
    /// A single element is a single destination; 2+ is a multi-stop route.
    case waypoints([ResolvedWaypoint])
    /// No coordinates recovered, but we have a label to search for —
    /// open the planner's search field pre-filled with this text.
    case searchHint(String)
    /// Nothing usable at all.
    case empty
}

/// What a shared route becomes once the app has looked up its name-only stops.
enum SharedRouteDecision: Equatable {
    /// Plan the stops that were found; `leftOut` names the others.
    case plan(leftOut: [String])
    /// The destination wasn't found. Planning the rest would lead to another
    /// place (often the rider's own position), so the rider picks it.
    case search(destination: String)
    case nothing

    /// `route` in order; a stop still without a coordinate wasn't found.
    static func decide(_ route: [ResolvedWaypoint]) -> SharedRouteDecision {
        guard let last = route.last else { return .nothing }
        guard last.coordinate != nil else {
            guard let name = last.name, !name.isEmpty else { return .nothing }
            return .search(destination: name)
        }
        return .plan(leftOut: route.filter { $0.coordinate == nil }.compactMap(\.name))
    }
}

enum SharedDestinationResolver {

    // MARK: - Public async entry

    /// Resolve a shared payload. `urlFollower` expands a short-link to its
    /// redirect target (injected so tests stay offline); defaults to a
    /// real bounded HEAD/GET follow. `placeLocator` finds the pin of a
    /// Google place shared by name only (the app passes
    /// `GooglePlaceLocator.locate`; the share extension has none).
    static func resolve(
        text: String?,
        url: URL?,
        placeLocator: ((URL) async -> URL?)? = nil,
        urlFollower: (URL) async -> URL? = Self.followRedirect
    ) async -> ShareResolution {
        // Prefer an explicit URL; otherwise scrape the first URL out of the
        // shared text (Google often shares "Name\nhttps://maps.app.goo.gl/…").
        let primaryURL = url ?? Self.firstURL(in: text)

        // Calimoto links carry no coordinates; the app fetches the route
        // track (CalimotoImporter). Nothing here, not even a search hint.
        if let u = primaryURL, isCalimoto(u) { return .empty }

        if let u = primaryURL {
            // Short-links carry no coords — expand first. Covers Google
            // (maps.app.goo.gl) AND the new Apple short form (maps.apple/p/…).
            if Self.isShortLink(u) {
                if let expanded = await urlFollower(u) {
                    if let r = await locatePlace(expanded, placeLocator) { return r }
                    let r = parse(url: expanded, text: text)
                    if case .empty = r {} else { return r }
                } else if placeLocator == nil {
                    // Share extension: the app retries with its own network, can
                    // then pin a place, and still has the share text to search.
                    return .empty
                }
            }
            // An unexpanded kurv.gr link: the text around it is a route title,
            // not a place, so no search hint; the app retries the raw link.
            if (u.host ?? "").lowercased() == "kurv.gr" { return .empty }
            if let r = await locatePlace(u, placeLocator) { return r }
            let r = parse(url: u, text: text)
            if case .empty = r {} else { return r }
        }

        // No URL, or URL yielded nothing → fall back to the text itself.
        return parse(url: nil, text: text)
    }

    /// A Google place shared by name (`?q=Name&ftid=…`) or by id (`?cid=…`)
    /// carries no coordinates, and searching the name with Apple often finds
    /// a different place. Google's own page knows the pin: the app loads it
    /// (`locator`). The share extension can't, so it returns `.empty` and the
    /// raw link goes to the app. If the locator fails, nil: search the name.
    private static func locatePlace(_ url: URL, _ locator: ((URL) async -> URL?)?) async -> ShareResolution? {
        guard isGooglePlaceByID(url) else { return nil }
        guard let locator else { return .empty }
        // The page must show the shared place (its id is in the rewritten URL).
        let ftid = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?
            .first { $0.name.lowercased() == "ftid" }?.value
        guard let pinned = await locator(url) else { return nil }
        let page = pinned.absoluteString.removingPercentEncoding ?? pinned.absoluteString
        guard ftid.map({ page.contains("!1s" + $0) }) ?? true else {
            log.warning("Google pin rejected: the page shows another place id; searching the name")
            return nil
        }
        if case .waypoints(let stops) = parse(url: pinned, text: nil),
           stops.count == 1, stops[0].coordinate != nil {
            return .waypoints(stops)
        }
        return nil
    }

    static func isGooglePlaceByID(_ url: URL) -> Bool {
        guard (url.host ?? "").lowercased().contains("google."),
              let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
              items.contains(where: { ["ftid", "cid"].contains($0.name.lowercased()) && !($0.value ?? "").isEmpty })
        else { return false }
        // A link that already has coordinates (or is a route) needs no lookup.
        guard let stops = parseGoogleMaps(url) else { return true }
        return stops.count == 1 && stops[0].coordinate == nil
    }

    // MARK: - Pure parser

    /// Pure: derive waypoints (or a search hint) from a URL and/or text.
    /// No I/O. This is the unit-tested core.
    static func parse(url: URL?, text: String?) -> ShareResolution {
        if let u = url {
            let host = (u.host ?? "").lowercased()

            // --- Apple Maps (incl. new maps.apple short host & /place) ---
            if host.contains("maps.apple") {
                if let wps = parseAppleMaps(u), !wps.isEmpty {
                    return .waypoints(wps)
                }
            }

            // --- Google Maps (expanded) ---
            if host.contains("google.") || host.contains("goo.gl") {
                if let wps = parseGoogleMaps(u), !wps.isEmpty {
                    return .waypoints(wps)
                }
            }

            // --- Kurviger (kurviger.de / .com / api.kurviger.de, expanded kurv.gr) ---
            if host.contains("kurviger.") {
                if let wps = parseKurviger(u), !wps.isEmpty {
                    return .waypoints(wps)
                }
            }

            // --- Generic geo: URI ---
            if u.scheme?.lowercased() == "geo", let c = parseGeoURI(u) {
                return .waypoints([ResolvedWaypoint(coordinate: c)])
            }
        }

        // --- Text fallbacks ---
        if let t = text?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty {
            // Bare "lat, lon" pair anywhere in the text.
            if let c = parseLatLonPair(t) {
                return .waypoints([ResolvedWaypoint(coordinate: c)])
            }
            // Otherwise the best human label we can offer for manual search:
            // strip any URLs out of the text, keep the first non-empty line.
            if let hint = searchHint(from: t) {
                return .searchHint(hint)
            }
        }

        return .empty
    }

    // MARK: - Apple Maps

    /// `https://maps.apple.com/?...` — coords live in `ll` / `sll` / `q`
    /// (`lat,lon`); multi-stop uses `saddr`/`daddr` (address OR `lat,lon`).
    static func parseAppleMaps(_ url: URL) -> [ResolvedWaypoint]? {
        guard let comps = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        let items = comps.queryItems ?? []
        func value(_ k: String) -> String? {
            items.first { $0.name.lowercased() == k }?.value
        }
        var out: [ResolvedWaypoint] = []

        // Ordered start → destination when present (a shared route).
        for key in ["saddr", "daddr"] {
            if let v = value(key) {
                if let c = parseLatLonPair(v) {
                    out.append(ResolvedWaypoint(coordinate: c))
                } else if !v.isEmpty {
                    out.append(ResolvedWaypoint(name: v))
                }
            }
        }
        if !out.isEmpty { return out }

        // Single place: ll / sll / q / coordinate + optional name.
        // The new maps.apple.com/place?… form carries `name=` and
        // `coordinate=lat,lon`; older forms use `q`.
        let name = value("name") ?? value("q").flatMap { v -> String? in
            // `q` can be "lat,lon" OR a place name.
            parseLatLonPair(v) == nil ? v : nil
        }
        for key in ["ll", "sll", "q", "coordinate"] {
            if let v = value(key), let c = parseLatLonPair(v) {
                return [ResolvedWaypoint(coordinate: c, name: name)]
            }
        }
        if let name { return [ResolvedWaypoint(name: name)] }
        return nil
    }

    // MARK: - Google Maps

    /// Expanded Google URLs come in several shapes:
    ///   • `/maps/dir/A/B/C/...`            → multi-stop route (each seg a WP)
    ///   • `/maps/place/Name/@lat,lng,z`    → single place
    ///   • `?q=lat,lng` / `?query=lat,lng`  → single place
    ///   • `...!3dLAT!4dLNG...`             → embedded place coords
    static func parseGoogleMaps(_ url: URL) -> [ResolvedWaypoint]? {
        let full = url.absoluteString
        let path = url.path

        // --- /dir/ multi-stop ---
        if let range = path.range(of: "/dir/") {
            let tail = String(path[range.upperBound...])
            let segs = tail.split(separator: "/").map(String.init)
                .filter { !$0.hasPrefix("@") && !$0.hasPrefix("data=") && !$0.isEmpty }
            var out: [ResolvedWaypoint] = []
            for seg in segs {
                let decoded = seg.removingPercentEncoding ?? seg
                let cleaned = decoded.replacingOccurrences(of: "+", with: " ")
                if let c = parseLatLonPair(cleaned) {
                    out.append(ResolvedWaypoint(coordinate: c))
                } else if !cleaned.isEmpty {
                    out.append(ResolvedWaypoint(name: cleaned))
                }
            }
            // Also honor destination coords in the @lat,lng if the last seg
            // was a name but we can still anchor the view — skip: keep names.
            if !out.isEmpty { return out }
        }

        // --- saddr/daddr query route (Google's "directions" share) ---
        // e.g. ?saddr=50.23,14.17&daddr=Zvoleněves — start + destination,
        // each either "lat,lon" or a place name (name geocoded downstream).
        if let comps = URLComponents(url: url, resolvingAgainstBaseURL: false) {
            func qval(_ k: String) -> String? {
                comps.queryItems?.first { $0.name.lowercased() == k }?.value
            }
            var route: [ResolvedWaypoint] = []
            for key in ["saddr", "daddr"] {
                guard let raw = qval(key), !raw.isEmpty else { continue }
                // Google packs multiple destinations into one daddr joined by
                // "to:" (e.g. "Zvoleněves to:Prague"). Split into segments.
                let decoded = (raw.removingPercentEncoding ?? raw)
                    .replacingOccurrences(of: "+", with: " ")
                let segments = decoded
                    .components(separatedBy: "to:")
                    .map { $0.trimmingCharacters(in: .whitespaces) }
                    .filter { !$0.isEmpty }
                for seg in segments {
                    if let c = parseLatLonPair(seg) {
                        route.append(ResolvedWaypoint(coordinate: c))
                    } else {
                        route.append(ResolvedWaypoint(name: seg))
                    }
                }
            }
            if !route.isEmpty { return route }
        }

        // --- /place/ single ---
        var placeName: String?
        if let r = path.range(of: "/place/") {
            let tail = String(path[r.upperBound...])
            if let nameSeg = tail.split(separator: "/").first {
                let decoded = (String(nameSeg).removingPercentEncoding ?? String(nameSeg))
                    .replacingOccurrences(of: "+", with: " ")
                if !decoded.hasPrefix("@") { placeName = decoded }
            }
        }

        // Query q=/query= (may be lat,lon or a name). Google writes spaces as
        // `+` here ("q=The+Pickle+Yard"), so decode form-style: `+` first, then
        // the escapes, so a real "+" (sent as %2B) survives.
        if let comps = URLComponents(url: url, resolvingAgainstBaseURL: false) {
            for item in comps.percentEncodedQueryItems ?? [] {
                let n = item.name.lowercased()
                if (n == "q" || n == "query" || n == "destination"),
                   let raw = item.value,
                   let v = raw.replacingOccurrences(of: "+", with: " ").removingPercentEncoding {
                    if let c = parseLatLonPair(v) {
                        return [ResolvedWaypoint(coordinate: c, name: placeName)]
                    } else if placeName == nil, !v.isEmpty {
                        placeName = v
                    }
                }
            }
        }

        // The embedded pin is the destination; @lat,lng is only the camera
        // centre, often hundreds of metres away. Keep route parsing above
        // this so a multi-stop share is never collapsed to a single pin.
        if let c = parseBangCoord(full.removingPercentEncoding ?? full) {
            return [ResolvedWaypoint(coordinate: c, name: placeName)]
        }

        // Camera-centre fallback for links without a destination pin.
        if let c = parseAtCoord(full) {
            return [ResolvedWaypoint(coordinate: c, name: placeName)]
        }
        if let placeName { return [ResolvedWaypoint(name: placeName)] }
        return nil
    }

    // MARK: - Plus Codes

    /// Google's place share starts its `q=` with the place's short Plus Code
    /// ("RG6M+7GV Rann Retreat, Dhordo, …", the `+` turned into a space by
    /// the query decoding): the code and the address after it, or nil.
    /// The first group must hold a letter: "3625 32 St NE, Calgary" is a street
    /// address. shortcut: an all-digit code (about 1 in 40) is searched as text.
    static func splitPlusCode(_ s: String) -> (code: String, rest: String)? {
        let alphabet = "23456789CFGHJMPQRVWX"
        let pattern = "^(?=[2-9]{0,3}[CFGHJMPQRVWX])([\(alphabet)]{4})[+ ]([\(alphabet)]{2,3})[\\s,]+(\\S.*)$"
        guard let re = try? NSRegularExpression(pattern: pattern),
              let m = re.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)),
              let a = Range(m.range(at: 1), in: s), let b = Range(m.range(at: 2), in: s),
              let rest = Range(m.range(at: 3), in: s) else { return nil }
        return ("\(s[a])+\(s[b])", String(s[rest]))
    }

    /// The centre of a short Plus Code ("RG6M+7GV", 4 digits before the `+`)
    /// in the 1° cell nearest `reference` (Open Location Code "recover
    /// nearest"): exact as long as the reference is within ~50 km.
    static func recoverPlusCode(_ code: String, near reference: CLLocationCoordinate2D) -> CLLocationCoordinate2D? {
        let alphabet = Array("23456789CFGHJMPQRVWX")
        let short = Array(code.replacingOccurrences(of: "+", with: ""))
        guard code.firstIndex(of: "+").map({ code.distance(from: code.startIndex, to: $0) }) == 4,
              short.count == 6 || short.count == 7 else { return nil }
        // Encode the reference's first two pairs (20° and 1° cells) as the prefix.
        let rLat = min(max(reference.latitude, -90), 89.999999) + 90
        let rLon = (reference.longitude + 180).truncatingRemainder(dividingBy: 360)
        let prefix = [alphabet[Int(rLat / 20)], alphabet[Int(rLon / 20)],
                      alphabet[Int(rLat.truncatingRemainder(dividingBy: 20))],
                      alphabet[Int(rLon.truncatingRemainder(dividingBy: 20))]]
        var lat = -90.0, lon = -180.0, res = 20.0
        let digits = prefix + short
        for i in stride(from: 0, to: 10, by: 2) {
            guard let y = alphabet.firstIndex(of: digits[i]), let x = alphabet.firstIndex(of: digits[i + 1]) else { return nil }
            lat += Double(y) * res; lon += Double(x) * res
            if i < 8 { res /= 20 }
        }
        var latRes = res, lonRes = res
        if digits.count == 11 {     // grid refinement: 5 rows × 4 columns
            guard let g = alphabet.firstIndex(of: digits[10]) else { return nil }
            latRes /= 5; lonRes /= 4
            lat += Double(g / 4) * latRes; lon += Double(g % 4) * lonRes
        }
        lat += latRes / 2; lon += lonRes / 2
        // The cell of the prefix may be the wrong neighbour: move by 1° toward the reference.
        if reference.latitude + 0.5 < lat, lat - 1 >= -90 { lat -= 1 }
        else if reference.latitude - 0.5 > lat, lat + 1 <= 90 { lat += 1 }
        if reference.longitude + 0.5 < lon { lon -= 1 }
        else if reference.longitude - 0.5 > lon { lon += 1 }
        if lon > 180 { lon -= 360 } else if lon < -180 { lon += 360 }
        return validCoord(lat: lat, lon: lon)
    }

    // MARK: - Kurviger

    /// `https://kurviger.de/?point=lat,lon&point=…&pname.0=Name&shaping.1=true`
    /// — every `point` in order (start, stops and shaping points), named by
    /// the matching `pname.N` (shaping points unnamed). Shaping points are
    /// kept as stops so the Apple-routed legs still follow the curvy roads
    /// the rider planned.
    // ponytail: shaping points become plain stops (named "Stop N"); a real
    // via kind in PlannedRoute if riders want them skipped on arrival.
    static func parseKurviger(_ url: URL) -> [ResolvedWaypoint]? {
        guard let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?
            .queryItems else { return nil }
        let points = items.filter { $0.name == "point" }.compactMap(\.value)
        // A `pname.N` / `shaping.N` index past the last point means the link
        // lost points (seen live: kurv.gr/3GJsM, 3 points, names up to .7), so
        // the names no longer line up with the points: drop them all.
        let truncated = items.contains { item in
            ["pname.", "shaping."].contains { item.name.hasPrefix($0)
                && (Int(item.name.dropFirst($0.count)) ?? 0) >= points.count }
        }
        var out: [ResolvedWaypoint] = []
        for (i, p) in points.enumerated() {
            guard let c = parseLatLonPair(p) else { continue }
            // Shaping points stay unnamed: their pname is a road ("L 400"),
            // and unnamed is what lets a long route thin them before real stops.
            let shaping = items.contains { $0.name == "shaping.\(i)" && $0.value == "true" }
            let name = truncated || shaping ? nil : items.first(where: { $0.name == "pname.\(i)" })?.value
            out.append(ResolvedWaypoint(coordinate: c, name: name?.isEmpty == false ? name : nil))
        }
        return out.isEmpty ? nil : out
    }

    // MARK: - Coordinate scanners

    /// `@37.33,-122.03,15z` → first coord pair after an `@`.
    static func parseAtCoord(_ s: String) -> CLLocationCoordinate2D? {
        guard let at = s.range(of: "@") else { return nil }
        let tail = String(s[at.upperBound...])
        let head = tail.prefix { $0.isNumber || $0 == "." || $0 == "-" || $0 == "," }
        return parseLatLonPair(String(head))
    }

    /// `!3d50.0755!4d14.4378` → Google's embedded place pin.
    static func parseBangCoord(_ s: String) -> CLLocationCoordinate2D? {
        let pattern = #"!3d(-?\d+(?:\.\d+)?)!4d(-?\d+(?:\.\d+)?)(?=[!/?#&]|$)"#
        // ponytail: last pair wins; every real link seen has one pair (the
        // place's `!8m2` block), which pair wins with several is unverified.
        // Explicit `.last`: `.backwards` is ignored for `.regularExpression`
        // searches and would silently return the first.
        guard let re = try? NSRegularExpression(pattern: pattern),
              let m = re.matches(in: s, range: NSRange(s.startIndex..., in: s)).last,
              let latR = Range(m.range(at: 1), in: s), let lonR = Range(m.range(at: 2), in: s),
              let lat = Double(s[latR]), let lon = Double(s[lonR]) else { return nil }
        return validCoord(lat: lat, lon: lon)
    }

    /// `geo:lat,lon` / `geo:lat,lon?q=...`.
    static func parseGeoURI(_ url: URL) -> CLLocationCoordinate2D? {
        // scheme is "geo", the "path"/opaque holds "lat,lon".
        let body = url.absoluteString
            .replacingOccurrences(of: "geo:", with: "")
            .split(separator: "?").first.map(String.init) ?? ""
        return parseLatLonPair(body)
    }

    /// Parse a "lat,lon" (or "lat, lon") pair with validation.
    static func parseLatLonPair(_ s: String) -> CLLocationCoordinate2D? {
        // Find the first two comma-separated numeric tokens.
        let parts = s.split(separator: ",", maxSplits: 2, omittingEmptySubsequences: true)
        guard parts.count >= 2 else { return nil }
        let latStr = parts[0].trimmingCharacters(in: .whitespaces)
        let lonStr = parts[1].trimmingCharacters(in: .whitespaces)
        guard let lat = Double(latStr), let lon = Double(lonStr) else { return nil }
        return validCoord(lat: lat, lon: lon)
    }

    static func validCoord(lat: Double, lon: Double) -> CLLocationCoordinate2D? {
        guard lat >= -90, lat <= 90, lon >= -180, lon <= 180,
              !(lat == 0 && lon == 0) else { return nil }
        return CLLocationCoordinate2D(latitude: lat, longitude: lon)
    }

    // MARK: - Text helpers

    /// Whether a shared URL comes from a source we can actually parse:
    /// Google Maps (incl. short-links), Apple Maps (incl. the maps.apple/p/
    /// short form), Kurviger (incl. kurv.gr short-links), Calimoto, or a bare
    /// `geo:` URI. Anything else (Waze, a browser
    /// sharing a random article, another navigation app) is unsupported and
    /// the Share extension surfaces a friendly "Unsupported share"
    /// message instead of silently handing junk to the app.
    static func isSupportedMapsURL(_ url: URL) -> Bool {
        if url.scheme?.lowercased() == "geo" { return true }
        let h = (url.host ?? "").lowercased()
        if h.contains("google.") || h.contains("goo.gl") { return true }
        if h.contains("maps.apple") { return true }
        if h.contains("kurviger.") || h == "kurv.gr" { return true }
        return isCalimoto(url)
    }

    /// `m.calimoto.com/r/<id>`, `calimoto.com/calimotour/<slug>-r-<id>`.
    static func isCalimoto(_ url: URL) -> Bool {
        let h = (url.host ?? "").lowercased()
        return h == "calimoto.com" || h.hasSuffix(".calimoto.com")
    }

    static func isShortLink(_ url: URL) -> Bool {
        let h = (url.host ?? "").lowercased()
        // Google short-links.
        if h == "maps.app.goo.gl" || h == "goo.gl" || h.hasSuffix(".app.goo.gl") {
            return true
        }
        // Kurviger short-links: kurv.gr/<code> → kurviger.de/?point=…
        if h == "kurv.gr" { return true }
        // New Apple short form: https://maps.apple/p/<id> (host has no .com,
        // path starts with /p/). Redirects to maps.apple.com/place?…
        if h == "maps.apple" && url.path.hasPrefix("/p/") {
            return true
        }
        return false
    }

    /// First http(s) URL embedded in free text.
    static func firstURL(in text: String?) -> URL? {
        guard let text else { return nil }
        let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)
        let range = NSRange(text.startIndex..., in: text)
        let match = detector?.firstMatch(in: text, options: [], range: range)
        return match?.url
    }

    /// Best human-readable label for a manual search fallback: strip URLs,
    /// return the first non-empty line.
    static func searchHint(from text: String) -> String? {
        var stripped = text
        if let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) {
            let range = NSRange(text.startIndex..., in: text)
            for m in detector.matches(in: text, options: [], range: range).reversed() {
                if let r = Range(m.range, in: stripped) {
                    stripped.replaceSubrange(r, with: "")
                }
            }
        }
        let line = stripped
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .first { !$0.isEmpty }
        return (line?.isEmpty == false) ? line : nil
    }

    /// What to tell the rider when a short link's address couldn't be opened
    /// (no network, something on the phone blocks the host, or a dead link).
    static func unopenedMessage(_ link: URL) -> String {
        "Couldn't open this \(link.host ?? "short") link. Check your internet connection, "
            + "and whether an ad blocker, VPN or DNS filter blocks it. The link may also no longer exist."
    }

    // MARK: - Redirect follow (real network)

    /// Follow a short-link's redirect to its expanded URL, ~15 s at most. A
    /// delegate grabs the `Location` of the FIRST 3xx (works even when
    /// URLSession's auto-follow chokes on a cross-host hop like maps.apple →
    /// maps.apple.com); `response.url` is the fallback. Sends an iOS
    /// User-Agent because some map endpoints only emit the 301 for a mobile
    /// UA. Returns nil on any failure so the caller degrades to the text fallback.
    static func followRedirect(_ url: URL) async -> URL? {
        let ua = "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) "
            + "AppleWebKit/605.1.15 (KHTML, like Gecko) Mobile/15E148"
        let deadline = Date.now + 15

        func request(_ method: String) -> URLRequest {
            var r = URLRequest(url: url)
            r.httpMethod = method
            // A host that never answers: the tries share the deadline.
            r.timeoutInterval = min(10, max(1, deadline.timeIntervalSinceNow))
            r.setValue(ua, forHTTPHeaderField: "User-Agent")
            return r
        }

        let config = URLSessionConfiguration.ephemeral
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        // Fail at once instead of waiting for a network: a blocked or unknown
        // host counts as "waiting" too, so the rider sat out the whole limit
        // and the real error never surfaced (#325).
        config.waitsForConnectivity = false
        config.timeoutIntervalForResource = 15

        let capture = RedirectCapturer()
        let session = URLSession(configuration: config, delegate: capture, delegateQueue: nil)
        var failed = false
        for method in ["HEAD", "GET", "HEAD", "GET"] {
            // A network that is just coming back gets a moment between tries.
            if failed { try? await Task.sleep(for: .seconds(1)) }
            guard Date.now < deadline else { break }
            failed = false
            let outcome: String
            do {
                let (_, resp) = try await session.data(for: request(method))
                if let loc = capture.location, loc != url { return loc }
                if let final = resp.url, final != url { return final }
                outcome = "no redirect, HTTP \((resp as? HTTPURLResponse)?.statusCode ?? 0)"
            } catch {
                if let loc = capture.location, loc != url { return loc }
                failed = true
                let e = error as NSError
                outcome = "\(e.domain) \(e.code)"
            }
            // The host and the error code only, never the link itself.
            log.warning("short link try failed: \(method, privacy: .public) \(url.host ?? "-", privacy: .public): \(outcome, privacy: .public)")
        }
        return nil
    }
}

/// Captures the `Location` target of the first HTTP redirect it sees and
/// lets the redirect proceed. Used by `followRedirect` so a short-link's
/// expanded URL is recovered even when a plain `response.url` read misses it.
private final class RedirectCapturer: NSObject, URLSessionTaskDelegate {
    private(set) var location: URL?
    func urlSession(_ session: URLSession,
                    task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        if location == nil { location = request.url }
        completionHandler(request)   // keep following
    }
}
