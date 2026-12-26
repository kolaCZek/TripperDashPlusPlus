//
//  GPXParser.swift
//  TripperDashPP
//
//  feat/saved-routes-gpx — a dependency-free GPX importer built on
//  Foundation's SAX `XMLParser`. Turns a .gpx file into a `SavedRoute`
//  ready for the library.
//
//  Extraction priority (a GPX file may contain several of these):
//    1. <rte><rtept>   — an explicit planned route. Classified by COUNT
//                        (mirrors the planner's editableListThreshold):
//                        ≤ threshold points → RouteKind.waypoints (real
//                        stops, dash shows next-stop ETA); more → .track.
//    2. <trk><trkseg><trkpt> — a recorded track (all segments
//                        concatenated in document order) → .track. The
//                        jump between two segments (a recording gap) is
//                        not counted in the track's length, and the
//                        breaks are kept for export.
//    3. <wpt>          — standalone waypoints → RouteKind.waypoints
//
//  Rationale for the priority: a dense <trk> (or a long <rte>) describes
//  an intended *path*, so it navigates as a reduced via-point track. A
//  sparse <rte> and bare <wpt>s are ordered places the rider wants to
//  pass through, so each is kept as a real stop. If a file has BOTH a
//  track and loose waypoints, the track wins (it's the actual route);
//  the waypoints are ignored to avoid mixing two unrelated geometries.
//
//  The parser is deliberately tolerant: it reads `lat`/`lon` attributes
//  regardless of element namespace prefix (matches on the local name),
//  ignores unknown elements/extensions, and skips points with malformed
//  or out-of-range coordinates rather than failing the whole import.
//

import CoreLocation
import Foundation
import os

/// Result of parsing a GPX document, before persistence.
struct ParsedGPX {
    var name: String
    var kind: RouteKind
    /// Full, un-reduced ordered points exactly as they appeared.
    var rawPoints: [RoutePoint]
    /// Indices in `rawPoints` where a later `<trkseg>` starts. The step
    /// into each is a recording gap, not ridden road. Empty unless a track.
    var segmentStarts: [Int] = []
}

enum GPXImportError: LocalizedError {
    case unreadable
    case malformedXML(String)
    case noUsablePoints

    var errorDescription: String? {
        switch self {
        case .unreadable:
            return "Couldn't read the GPX file."
        case .malformedXML(let detail):
            return "The GPX file is not valid XML (\(detail))."
        case .noUsablePoints:
            return "No route, track, or waypoints were found in the GPX file."
        }
    }
}

/// Stateless façade. `importRoute(from:)` is the one entry point the UI
/// calls from the `.fileImporter` completion.
enum GPXImporter {

    private static let log = Logger(subsystem: "eu.kolaczek.tripperdashpp", category: "GPXImport")

    /// Read + parse a GPX file URL into a `SavedRoute` (full point set,
    /// no reduction — see `importRoute(from:filename:)`).
    ///
    /// Handles the security-scoped resource dance the document picker
    /// hands us (`startAccessingSecurityScopedResource`). Throws a
    /// `GPXImportError` the caller can surface in an alert.
    static func importRoute(from url: URL) throws -> SavedRoute {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }

        guard let data = try? Data(contentsOf: url) else {
            throw GPXImportError.unreadable
        }
        let filename = url.lastPathComponent
        return try importRoute(from: data, filename: filename)
    }

    /// Testable core: parse raw bytes (filename only used for the name
    /// fallback + provenance).
    static func importRoute(from data: Data, filename: String?) throws -> SavedRoute {
        let parsed = try parse(data: data, filenameFallback: filename)
        guard !parsed.rawPoints.isEmpty else { throw GPXImportError.noUsablePoints }

        // Distance is always measured on the FULL trace, before reduction,
        // per recorded segment: the straight line across a recording gap
        // (GPS lost, pause, a second <trk>) isn't counted: it wasn't
        // recorded, and the road under it is unknown. The breaks are
        // saved too, so an export writes the same segments back.
        // A trailing empty <trkseg> leaves a break at the end: drop it.
        let starts = parsed.segmentStarts.filter { $0 < parsed.rawPoints.count }
        let fullDistance = GPXGeometry.pathLength(parsed.rawPoints.map(\.coordinate),
                                                  segmentStarts: starts)

        // Both kinds keep their FULL point set now: sparse `<wpt>` stops
        // are all real destinations, and a dense `<trk>` trace is preserved
        // at full precision so the preview map + GPX round-trip reproduce
        // the original ride. The Douglas–Peucker reduction to ≤navigableCap
        // is applied transiently at navigation time
        // (`beginPlanningFromSavedRoute`), NOT at import time.
        let points = parsed.rawPoints

        log.info("Imported GPX '\(parsed.name, privacy: .public)' kind=\(parsed.kind.rawValue, privacy: .public) points=\(points.count) dist=\(Int(fullDistance))m")

        return SavedRoute(name: parsed.name,
                          kind: parsed.kind,
                          points: points,
                          totalDistanceMeters: fullDistance,
                          segmentStarts: starts.isEmpty ? nil : starts,
                          sourceFilename: filename)
    }

    /// Parse the document and pick the highest-priority geometry present.
    static func parse(data: Data, filenameFallback: String?) throws -> ParsedGPX {
        let delegate = GPXParserDelegate()
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        parser.shouldProcessNamespaces = false  // we match on local names
        guard parser.parse() else {
            let err = parser.parserError?.localizedDescription ?? "unknown"
            throw GPXImportError.malformedXML(err)
        }

        // Priority: route points → track points → waypoints.
        //
        // `<rtept>` classification pivots on COUNT, mirroring the planner's
        // stop-list threshold (`RoutePoint.editableListThreshold`): a sparse
        // `<rte>` (≤ threshold points) is a list of real stops the rider
        // wants ETAs to, so it's `.waypoints` (the dash then shows the
        // "next stop + ETA" label — `.track` suppresses it). A dense `<rte>`
        // (> threshold) is really a traced path, so it's `.track` like a
        // `<trk>`. Point NAMES are irrelevant to the decision (Martin,
        // 2026-08) — only the count, exactly as the planner does it.
        let kind: RouteKind
        let pts: [RoutePoint]
        var segmentStarts: [Int] = []
        if !delegate.routePoints.isEmpty {
            kind = delegate.routePoints.count <= RoutePoint.editableListThreshold
                ? .waypoints : .track
            pts = delegate.routePoints
        } else if !delegate.trackPoints.isEmpty {
            kind = .track; pts = delegate.trackPoints
            segmentStarts = delegate.segmentStarts
        } else {
            kind = .waypoints; pts = delegate.waypoints
        }

        let fallback = (filenameFallback as NSString?)?
            .deletingPathExtension
            .replacingOccurrences(of: "_", with: " ")
        let name = delegate.bestName(fallback: fallback)

        return ParsedGPX(name: name, kind: kind, rawPoints: pts, segmentStarts: segmentStarts)
    }
}

/// SAX delegate — accumulates the three point streams + candidate names
/// in document order. We never hold the whole DOM; just append on each
/// closing point element.
private final class GPXParserDelegate: NSObject, XMLParserDelegate {

    // Collected geometry.
    var waypoints: [RoutePoint] = []
    var routePoints: [RoutePoint] = []
    var trackPoints: [RoutePoint] = []
    /// `trackPoints` index of each `<trkseg>` that starts after earlier
    /// track points (a second `<trk>` included).
    var segmentStarts: [Int] = []

    // Name candidates, by source (most-specific first when chosen).
    private var metadataName: String?
    private var routeName: String?
    private var trackName: String?

    // Parse cursor.
    private var currentLat: Double?
    private var currentLon: Double?
    private var currentPointName: String?
    /// Which point element we're inside, if any.
    private enum PointContext { case wpt, rtept, trkpt }
    private var pointContext: PointContext?
    /// Section we're inside, to attribute a <name> correctly.
    private enum Section { case metadata, route, track, none }
    private var section: Section = .none
    /// Accumulator for the text content of the current element.
    private var textBuffer = ""
    private var capturingNameFor: NameTarget?
    private enum NameTarget { case metadata, route, track, point }

    func parser(_ parser: XMLParser,
                didStartElement elementName: String,
                namespaceURI: String?,
                qualifiedName qName: String?,
                attributes attributeDict: [String: String] = [:]) {
        let name = localName(elementName)
        textBuffer = ""

        switch name {
        case "metadata":
            section = .metadata
        case "rte":
            section = .route
        case "trk":
            section = .track
        case "trkseg":
            // An empty segment adds no point, so a repeated index is skipped.
            if !trackPoints.isEmpty, segmentStarts.last != trackPoints.count {
                segmentStarts.append(trackPoints.count)
            }
        case "wpt", "rtept", "trkpt":
            currentLat = attributeDict.firstValue("lat").flatMap(Double.init)
            currentLon = attributeDict.firstValue("lon").flatMap(Double.init)
            currentPointName = nil
            pointContext = (name == "wpt") ? .wpt : (name == "rtept" ? .rtept : .trkpt)
        case "name":
            // Attribute the upcoming text to the nearest enclosing scope.
            if pointContext != nil {
                capturingNameFor = .point
            } else {
                switch section {
                case .metadata: capturingNameFor = .metadata
                case .route:    capturingNameFor = .route
                case .track:    capturingNameFor = .track
                case .none:     capturingNameFor = nil
                }
            }
        default:
            break
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        textBuffer += string
    }

    func parser(_ parser: XMLParser,
                didEndElement elementName: String,
                namespaceURI: String?,
                qualifiedName qName: String?) {
        let name = localName(elementName)

        switch name {
        case "name":
            let text = textBuffer.trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty {
                switch capturingNameFor {
                case .metadata: if metadataName == nil { metadataName = text }
                case .route:    if routeName == nil { routeName = text }
                case .track:    if trackName == nil { trackName = text }
                case .point:    currentPointName = text
                case .none:     break
                }
            }
            capturingNameFor = nil

        case "wpt", "rtept", "trkpt":
            if let lat = currentLat, let lon = currentLon,
               GPXGeometry.isValid(lat: lat, lon: lon) {
                let p = RoutePoint(latitude: lat, longitude: lon, name: currentPointName)
                switch pointContext {
                case .wpt:   waypoints.append(p)
                case .rtept: routePoints.append(p)
                case .trkpt: trackPoints.append(p)
                case .none:  break
                }
            }
            currentLat = nil; currentLon = nil; currentPointName = nil
            pointContext = nil

        case "metadata", "rte", "trk":
            section = .none

        default:
            break
        }
        textBuffer = ""
    }

    /// Choose the best route name: route/track name → metadata name →
    /// caller's filename fallback → a generic default.
    func bestName(fallback: String?) -> String {
        let candidates = [routeName, trackName, metadataName, fallback]
        for c in candidates {
            if let c, !c.trimmingCharacters(in: .whitespaces).isEmpty { return c }
        }
        return "Imported route"
    }

    /// Strip any namespace prefix ("gpx:trkpt" → "trkpt").
    private func localName(_ raw: String) -> String {
        if let colon = raw.lastIndex(of: ":") {
            return String(raw[raw.index(after: colon)...])
        }
        return raw
    }
}

private extension Dictionary where Key == String, Value == String {
    /// Case-insensitive, namespace-tolerant attribute lookup
    /// ("lat"/"LAT"/"gpx:lat" all match "lat").
    func firstValue(_ key: String) -> String? {
        if let v = self[key] { return v }
        let lk = key.lowercased()
        for (k, v) in self {
            let local = k.contains(":") ? String(k[k.index(after: k.lastIndex(of: ":")!)...]) : k
            if local.lowercased() == lk { return v }
        }
        return nil
    }
}

/// Calimoto shares a route as a link (`m.calimoto.com/r/<id>`,
/// `calimoto.com/calimotour/<slug>-r-<id>`) with no coordinates in it. The
/// route page names the tour in its `<title>` and links the full track as a
/// `…_points.json` file (`{"points":[[lat,lon],…]}`), imported as a `.track`
/// SavedRoute exactly like a GPX `<trk>`.
// ponytail: scrapes Calimoto's public route page, so a redesign of it
// breaks this (the import fails with a notice); their API if they open one.
enum CalimotoImporter {

    struct NoRoute: LocalizedError {
        var errorDescription: String? { "Couldn't read the Calimoto route." }
    }

    static func importRoute(from link: URL) async throws -> SavedRoute {
        let page = String(decoding: try await fetch(link), as: UTF8.self)
        guard let pointsURL = pointsURL(inPage: page) else { throw NoRoute() }
        let points = try parsePoints(try await fetch(pointsURL))
        guard !points.isEmpty else { throw NoRoute() }
        return SavedRoute(name: title(inPage: page) ?? "Calimoto route",
                          kind: .track,
                          points: points,
                          totalDistanceMeters: GPXGeometry.pathLength(points.map(\.coordinate)))
    }

    /// The track file linked from the page (inside its escaped JSON).
    static func pointsURL(inPage page: String) -> URL? {
        guard let r = page.range(of: #"https://[^"\\\s]+_points\.json"#, options: .regularExpression)
        else { return nil }
        return URL(string: String(page[r]))
    }

    /// The page `<title>` is the tour name.
    static func title(inPage page: String) -> String? {
        guard let r = page.range(of: #"(?<=<title>)[^<]+(?=</title>)"#, options: .regularExpression)
        else { return nil }
        var t = String(page[r])
        for (entity, char) in [("&lt;", "<"), ("&gt;", ">"), ("&quot;", "\""), ("&#x27;", "'"), ("&#39;", "'"), ("&amp;", "&")] {
            t = t.replacingOccurrences(of: entity, with: char)
        }
        t = t.trimmingCharacters(in: .whitespaces)
        return t.isEmpty ? nil : t
    }

    static func parsePoints(_ data: Data) throws -> [RoutePoint] {
        struct File: Decodable { let points: [[Double]] }
        return try JSONDecoder().decode(File.self, from: data).points.compactMap { p in
            guard p.count >= 2, GPXGeometry.isValid(lat: p[0], lon: p[1]) else { return nil }
            return RoutePoint(latitude: p[0], longitude: p[1])
        }
    }

    private static func fetch(_ url: URL) async throws -> Data {
        var request = URLRequest(url: url)
        request.timeoutInterval = 15
        let (data, response) = try await URLSession.shared.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw NoRoute() }
        return data
    }
}

/// Pure geometry helpers for GPX import — haversine length, validity,
/// and Douglas–Peucker reduction. Kept free of UIKit/MapKit so the math
/// can be mirrored 1:1 in the Python test suite (no Mac needed).
enum GPXGeometry {

    /// Reject NaN / infinite / out-of-range coordinates.
    static func isValid(lat: Double, lon: Double) -> Bool {
        guard lat.isFinite, lon.isFinite else { return false }
        return lat >= -90 && lat <= 90 && lon >= -180 && lon <= 180
    }

    /// Great-circle distance between two coordinates, metres. Same
    /// formula as PolylineMath.haversine — duplicated here to keep this
    /// enum dependency-free + independently testable.
    static func haversine(_ a: CLLocationCoordinate2D, _ b: CLLocationCoordinate2D) -> CLLocationDistance {
        let R = 6_371_000.0
        let φ1 = a.latitude * .pi / 180
        let φ2 = b.latitude * .pi / 180
        let dφ = (b.latitude - a.latitude) * .pi / 180
        let dλ = (b.longitude - a.longitude) * .pi / 180
        let h = sin(dφ/2) * sin(dφ/2) + cos(φ1) * cos(φ2) * sin(dλ/2) * sin(dλ/2)
        return R * 2 * atan2(sqrt(h), sqrt(1 - h))
    }

    /// Length of a recorded track split at `segmentStarts` (indices where a
    /// later piece starts): the jump into each piece is not counted. Starts
    /// outside `coords` are ignored; the rest are sorted, not trusted.
    static func pathLength(_ coords: [CLLocationCoordinate2D], segmentStarts: [Int]) -> Double {
        let cuts = [0] + segmentStarts.filter { $0 > 0 && $0 < coords.count }.sorted() + [coords.count]
        return zip(cuts, cuts.dropFirst()).reduce(0.0) { sum, piece in
            piece.0 < piece.1 ? sum + pathLength(Array(coords[piece.0..<piece.1])) : sum
        }
    }

    /// Sum of segment lengths along an ordered coordinate list, metres.
    static func pathLength(_ coords: [CLLocationCoordinate2D]) -> Double {
        guard coords.count >= 2 else { return 0 }
        var total = 0.0
        for i in 0..<(coords.count - 1) {
            total += haversine(coords[i], coords[i + 1])
        }
        return total
    }

    /// Bounding region (center + lat/lon span in degrees) that frames all
    /// points with padding — used by the saved-route preview map to pick
    /// an `MKCoordinateRegion`. Returns nil for an empty input.
    ///
    /// `paddingFactor` enlarges the raw min/max box so the trace isn't
    /// flush against the edges; `minSpanDegrees` stops a single point or a
    /// tiny route from zooming in absurdly far. Antimeridian crossing is
    /// NOT handled (motorcycle routes don't wrap ±180°); a route spanning
    /// the date line would frame the long way round.
    static func boundingSpan(_ coords: [CLLocationCoordinate2D],
                             paddingFactor: Double = 1.35,
                             minSpanDegrees: Double = 0.004)
        -> (center: CLLocationCoordinate2D, latDelta: Double, lonDelta: Double)? {
        guard let first = coords.first else { return nil }
        var minLat = first.latitude, maxLat = first.latitude
        var minLon = first.longitude, maxLon = first.longitude
        for c in coords {
            minLat = min(minLat, c.latitude); maxLat = max(maxLat, c.latitude)
            minLon = min(minLon, c.longitude); maxLon = max(maxLon, c.longitude)
        }
        let center = CLLocationCoordinate2D(latitude: (minLat + maxLat) / 2,
                                            longitude: (minLon + maxLon) / 2)
        let latDelta = max((maxLat - minLat) * paddingFactor, minSpanDegrees)
        let lonDelta = max((maxLon - minLon) * paddingFactor, minSpanDegrees)
        return (center, latDelta, lonDelta)
    }

    /// Apple mode: this many points past the cap are still all kept when each
    /// is a stop (named, or of a `.waypoints` route). Every leg is a request
    /// and Apple throttles them, so a route with hundreds couldn't be planned.
    static let stopsOverCap = 10

    /// Points with a name: the ones whose loss the rider is told about.
    static func namedCount(_ points: [RoutePoint]) -> Int {
        points.filter { $0.name?.isEmpty == false }.count
    }

    /// Reduce a dense ordered point list to at most `cap` points,
    /// preserving shape. Strategy:
    ///   1. Douglas–Peucker with an initial epsilon, growing epsilon ×1.6
    ///      until the result fits under `cap` (RDP alone can't take a
    ///      hard count, so we binary-feel our way to ≤cap).
    ///   2. First + last point are ALWAYS retained.
    ///   3. Any point carrying a GPX `<name>` is force-kept (riders name
    ///      the stops that matter — a fuel halt, a viewpoint), so a named
    ///      via never gets simplified away (unless `hardCap`, Google mode).
    ///      Only up to `stopsOverCap` past the cap: beyond that the exporter
    ///      named every point ("RPT001"), and the named points are reduced
    ///      by shape too. The kept ones keep their names.
    ///
    /// Returns the kept points in original order. Fresh UUIDs are NOT
    /// minted — the original RoutePoint identities are preserved.
    static func reduce(_ points: [RoutePoint], cap: Int, hardCap: Bool = false) -> [RoutePoint] {
        guard points.count > cap, cap >= 2 else { return points }

        // Indices that must survive: endpoints + named points.
        var forced = Set<Int>([0, points.count - 1])
        for (i, p) in points.enumerated() where (p.name?.isEmpty == false) {
            forced.insert(i)
        }

        // If the forced set alone already meets/exceeds the cap, just
        // take the forced points (endpoints + names) in order — we can't
        // honour the cap AND keep every named point, and names win while
        // they are few enough to plan (`stopsOverCap`).
        // `hardCap` (Google: every leg is a request) trims evenly instead.
        if forced.count >= cap {
            let named = points.enumerated()
                .filter { forced.contains($0.offset) }
                .map { $0.element }
            if hardCap { return evenlySample(named, cap: cap) }
            let most = cap + stopsOverCap
            guard named.count > most else { return named }
            // Somewhat over: likely real stops, which shape reduction would
            // drop wholesale on a straight road.
            if named.count <= 2 * most { return evenlySample(named, cap: most) }
            let bare = named.map { RoutePoint(id: $0.id, latitude: $0.latitude, longitude: $0.longitude) }
            let kept = Set(reduce(bare, cap: cap).map(\.id))
            return named.filter { kept.contains($0.id) }
        }

        var epsilon = 10.0  // metres
        var kept = douglasPeucker(points, epsilon: epsilon, forced: forced)
        var guardCount = 0
        while kept.count > cap && guardCount < 40 {
            epsilon *= 1.6
            kept = douglasPeucker(points, epsilon: epsilon, forced: forced)
            guardCount += 1
        }

        // Epsilon growth can overshoot below cap; that's fine (≤cap). If
        // it somehow still exceeds cap (pathological forced set), trim
        // evenly while keeping endpoints.
        if kept.count > cap {
            kept = evenlySample(kept, cap: cap)
        }
        return kept
    }

    /// Classic Douglas–Peucker, distance measured as cross-track metres
    /// via an equirectangular projection (fine at trace scale). `forced`
    /// indices are always kept by splitting the recursion at them.
    static func douglasPeucker(_ points: [RoutePoint],
                               epsilon: Double,
                               forced: Set<Int>) -> [RoutePoint] {
        guard points.count >= 3 else { return points }
        var keep = [Bool](repeating: false, count: points.count)
        keep[0] = true
        keep[points.count - 1] = true
        for i in forced { if i >= 0 && i < keep.count { keep[i] = true } }

        // Recurse over segments delimited by already-kept anchors so
        // forced points partition the run.
        func simplify(_ start: Int, _ end: Int) {
            guard end > start + 1 else { return }
            var maxDist = 0.0
            var idx = start
            for i in (start + 1)..<end {
                let d = perpendicularDistance(points[i].coordinate,
                                              segmentStart: points[start].coordinate,
                                              segmentEnd: points[end].coordinate)
                if d > maxDist { maxDist = d; idx = i }
            }
            if maxDist > epsilon {
                keep[idx] = true
                simplify(start, idx)
                simplify(idx, end)
            }
        }

        // Walk anchor-to-anchor so forced midpoints subdivide correctly.
        let anchors = (0..<points.count).filter { keep[$0] }
        for j in 0..<(anchors.count - 1) {
            simplify(anchors[j], anchors[j + 1])
        }

        return (0..<points.count).filter { keep[$0] }.map { points[$0] }
    }

    /// Evenly sample `cap` points (keeping endpoints) — last-resort trim.
    static func evenlySample(_ points: [RoutePoint], cap: Int) -> [RoutePoint] {
        guard points.count > cap, cap >= 2 else { return points }
        var out: [RoutePoint] = []
        let step = Double(points.count - 1) / Double(cap - 1)
        for i in 0..<cap {
            out.append(points[Int((Double(i) * step).rounded())])
        }
        // Guard against rounding dupes at the tail.
        if out.last?.id != points.last?.id { out[out.count - 1] = points[points.count - 1] }
        return out
    }

    /// Perpendicular (cross-track) distance from a point to a segment,
    /// metres. Equirectangular projection around the segment midpoint —
    /// same approach as PolylineMath.perpendicularDistance.
    static func perpendicularDistance(_ p: CLLocationCoordinate2D,
                                      segmentStart a: CLLocationCoordinate2D,
                                      segmentEnd b: CLLocationCoordinate2D) -> Double {
        let midLat = (a.latitude + b.latitude) / 2 * .pi / 180
        let mPerDegLat = 111_320.0
        let mPerDegLon = 111_320.0 * cos(midLat)

        let ax = a.longitude * mPerDegLon, ay = a.latitude * mPerDegLat
        let bx = b.longitude * mPerDegLon, by = b.latitude * mPerDegLat
        let px = p.longitude * mPerDegLon, py = p.latitude * mPerDegLat

        let dx = bx - ax, dy = by - ay
        let lenSq = dx*dx + dy*dy
        guard lenSq > 0 else { return haversine(p, a) }
        let t = max(0, min(1, ((px - ax) * dx + (py - ay) * dy) / lenSq))
        let projX = ax + t * dx, projY = ay + t * dy
        let ex = px - projX, ey = py - projY
        return sqrt(ex*ex + ey*ey)
    }
}
