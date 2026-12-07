//
//  SpeedCameraService.swift
//  TripperDashPP
//
//  Best-effort speed-camera overlay for the dash map. Mirrors the kind of
//  radar awareness riders expect from a nav app, sourced from
//  OpenStreetMap (`highway=speed_camera`) via the public Overpass API.
//  Cameras along the active route are prefetched when navigation starts
//  (bbox query around the route corridor) and again when a reroute / leg
//  change leaves the covered area, cached on disk, and handed to
//  `MapViewSource` which draws a small camera pictograph at each
//  position (see `MapFrame.drawSpeedCameras`).
//
//  IMPORTANT — this is a BEST-EFFORT map enrichment, not a guaranteed
//  safety system. OSM speed-camera coverage is crowd-sourced and
//  incomplete: some real cameras are missing, some mapped ones are gone,
//  and mobile/temporary cameras are never in the data. The rider must
//  not treat an empty map as "no enforcement here."
//
//  Why Overpass + OSM (not a commercial radar DB):
//    - Keyless and free, consistent with the app's keyless
//      stance (see CLAUDE.md). Commercial radar feeds (TomTom, RadarBot)
//      need an API key + a paid plan + per-region licensing.
//    - OSM already underpins the basemap; staying in the OSM ecosystem
//      keeps attribution and licensing simple (ODbL).
//    - Verified Overpass shape (6/2026):
//        POST https://overpass-api.de/api/interpreter
//        data=[out:json][timeout:25];
//             node["highway"="speed_camera"](south,west,north,east);
//             out body;
//        → { elements: [ { type:"node", id, lat, lon,
//                          tags:{ highway:"speed_camera",
//                                 maxspeed?, direction?, note? } }, … ] }
//      The live query (`fetch`) also pulls average-speed relations and
//      their from/to/device nodes; see `makeCameras` / `makeSections`.
//    - Road hazards ride in the SAME query (no extra request): speed bumps
//      (`traffic_calming` nodes), road–rail level crossings
//      (`railway=level_crossing`) and fords (`ford=yes` nodes); see
//      `RoadHazard`. Only for boxes up to `hazardMaxBoxKm2`; a longer
//      route gets them per ~20 km piece (`hazardChunkBoxes`).
//

import CoreLocation
import Foundation
import OSLog

// MARK: - Model

/// One mapped speed camera. `id` is the OSM node id (stable across
/// fetches, used for de-duplication). `maxspeedKmh` is parsed from the
/// `maxspeed` tag when present, via the shared `MaxspeedParser` — so an
/// imperial "55 mph" camera is stored as 89 km/h, same as the limit
/// service. `isSection` flags average-speed / section-control cameras
/// (OSM `enforcement=average_speed` / `speed_camera=section`, a "section"
/// / "average" / Czech "úsekové měření" note, or a `device` member of an
/// average-speed relation); the renderer draws them in violet instead of
/// the red of a spot camera.
struct SpeedCamera: Equatable, Sendable, Identifiable {
    let id: Int64
    let coordinate: CLLocationCoordinate2D
    let maxspeedKmh: Int?
    let isSection: Bool

    static func == (lhs: SpeedCamera, rhs: SpeedCamera) -> Bool {
        lhs.id == rhs.id
            && lhs.coordinate.latitude == rhs.coordinate.latitude
            && lhs.coordinate.longitude == rhs.coordinate.longitude
            && lhs.maxspeedKmh == rhs.maxspeedKmh
            && lhs.isSection == rhs.isSection
    }
}

/// One OSM average-speed section (relation `type=enforcement` +
/// `enforcement=average_speed`), reduced to its `from` / `to` points and
/// posted limit. Direction matters: each carriageway has its own relation,
/// so a section only applies when the rider passes `from` with `to` still
/// ahead on the route (see `SpeedSectionTracker`).
nonisolated struct SpeedSection: Equatable, Sendable {
    let id: Int64
    let fromLat: Double, fromLon: Double
    let toLat: Double, toLon: Double
    let maxspeedKmh: Int?
}

/// One OSM road hazard node: a speed bump, a road–rail level crossing, a
/// ford, a warning sign (`hazard=*`: falling rocks, slippery road, animals,
/// …), a toll booth or a border crossing. Announced along the route
/// (`RoadHazardAnnouncer`) and drawn on the dash map: a warning triangle,
/// or a blue sign for a toll booth / border crossing.
nonisolated struct RoadHazard: Equatable, Sendable, Codable {
    enum Kind: String, Codable, Sendable, CaseIterable {
        case bump, levelCrossing, ford, warning, toll, border
    }
    let id: Int64
    let lat: Double, lon: Double
    let kind: Kind
    /// The OSM `hazard` value of a `.warning` (picks the spoken phrase).
    var sign: String? = nil

    /// Max distance (m) of a hazard node from the route line to count as
    /// on it. The node sits on the OSM centreline, the MapKit line within a
    /// few metres of it; 15 m (not the cameras' 60 m, which sit on poles and
    /// across dual carriageways) keeps out the bumps of a parallel street,
    /// of the other carriageway, and the side-street crossings of a railway
    /// running beside the road. ponytail: not tuned on a ride yet.
    static let maxLateralMeters: Double = 15

    /// `traffic_calming` values that lift or drop the wheel: what a rider
    /// feels. Left out: horizontal calming (chicane, choker, island), only
    /// painted (painted_table), rumble_strip (felt, not a hazard) and the
    /// untyped `yes` (as often a chicane as a bump).
    static let bumpValues: Set<String> = ["bump", "hump", "table", "cushion",
                                          "mini_bumps", "dip", "double_dip"]

    /// `hazard=*` values announced, grouped by phrase: the ones with real
    /// node counts on taginfo (Dec 2026). Left out: curve / turn signs (every
    /// mountain bend has one; the route shows the bends), the town ones
    /// (children, pedestrians, school zone) and farm animals (the phrase
    /// says wild animals). ponytail: nodes only, while ~85% of `hazard=*`
    /// is on ways (animal_crossing 3.7k nodes vs 19k ways); fetch ways'
    /// first node if riders miss them.
    static let rockSigns: Set<String> = ["falling_rocks", "landslide", "rock_slide"]
    static let slipperySigns: Set<String> = ["slippery", "slippery_road", "ice", "loose_gravel"]
    static let animalSigns: Set<String> = ["animal_crossing", "wild_animals", "deer"]
    static let otherSigns: Set<String> = ["dangerous_junction", "road_narrows", "damaged_road", "pothole", "side_winds"]
    static var warningSigns: Set<String> { rockSigns.union(slipperySigns).union(animalSigns).union(otherSigns) }

    /// OSM tags → kind, nil when not a hazard we announce.
    /// `railway=level_crossing` is road–rail by definition (path–rail is
    /// `railway=crossing`, road–tram `railway=tram_level_crossing`, neither
    /// is fetched); `ford=stepping_stones` is a footpath.
    static func kind(tags: [String: String]) -> Kind? {
        if tags["railway"] == "level_crossing" { return .levelCrossing }
        if tags["ford"] == "yes" { return .ford }
        if let t = tags["traffic_calming"], bumpValues.contains(t) { return .bump }
        if let h = tags["hazard"], warningSigns.contains(h) { return .warning }
        if tags["barrier"] == "toll_booth" { return .toll }
        if tags["barrier"] == "border_control" { return .border }
        return nil
    }

    /// Hazards within `maxMeters` of the route polyline. The fetch box holds
    /// every bump in every town it covers (6.7k nodes for the Praha–Plzeň box), so
    /// the map and the announcer only get the ones on this route. Grid of
    /// 0.001° cells (≥ 38 m up to 70° N, more than `maxMeters`) over the route
    /// densified to ≤ 10 m steps; a hazard checks its own and the 8 adjacent
    /// cells, so it is O(route + hazards), not O(route × hazards).
    static func along(route: [(lat: Double, lon: Double)], _ hazards: [RoadHazard],
                      maxMeters: Double = RoadHazard.maxLateralMeters) -> [RoadHazard] {
        guard route.count >= 2, !hazards.isEmpty else { return [] }
        func idx(_ deg: Double) -> Int { Int((deg * 1000).rounded(.down)) }
        // Distinct cells may share a key; that only adds candidates.
        func key(_ y: Int, _ x: Int) -> Int { y &* 1_000_003 &+ x }
        // Equirectangular metres: exact enough at tens of metres, and
        // `RouteProjection` is main-actor isolated.
        func meters(_ aLat: Double, _ aLon: Double, _ bLat: Double, _ bLon: Double) -> Double {
            let x = (bLon - aLon) * cos(aLat * .pi / 180), y = bLat - aLat
            return (x * x + y * y).squareRoot() * 111_320
        }
        var grid: [Int: [(Double, Double)]] = [:]
        for (a, b) in zip(route, route.dropFirst()) {
            let n = max(1, Int(meters(a.lat, a.lon, b.lat, b.lon) / 10))
            for i in 0...n {
                let t = Double(i) / Double(n)
                let p = (a.lat + (b.lat - a.lat) * t, a.lon + (b.lon - a.lon) * t)
                grid[key(idx(p.0), idx(p.1)), default: []].append(p)
            }
        }
        return hazards.filter { h in
            for dy in -1...1 {
                for dx in -1...1 {
                    if grid[key(idx(h.lat) + dy, idx(h.lon) + dx)]?.contains(where: { meters(h.lat, h.lon, $0.0, $0.1) <= maxMeters }) == true {
                        return true
                    }
                }
            }
            return false
        }
    }
}

/// Everything one Overpass query returns for a region.
nonisolated struct SpeedCameraData: Sendable {
    let cameras: [SpeedCamera]
    let sections: [SpeedSection]
    var hazards: [RoadHazard] = []
    static let empty = SpeedCameraData(cameras: [], sections: [])

    /// Union by OSM id (a reroute/leg fetch overlaps the earlier one).
    func merged(with other: SpeedCameraData) -> SpeedCameraData {
        let camIds = Set(cameras.map(\.id))
        let secIds = Set(sections.map(\.id))
        let hazIds = Set(hazards.map(\.id))
        return SpeedCameraData(
            cameras: cameras + other.cameras.filter { !camIds.contains($0.id) },
            sections: sections + other.sections.filter { !secIds.contains($0.id) },
            hazards: hazards + other.hazards.filter { !hazIds.contains($0.id) })
    }
}

// MARK: - Service

/// Fetches + caches OSM speed cameras along a route. The actor owns the
/// network session and the disk cache. Results are
/// `Sendable` value types so the MainActor renderer can hold them without
/// a hop.
actor SpeedCameraService {

    static let shared = SpeedCameraService()

    private let log = Logger(subsystem: "eu.kolaczek.tripperdashpp", category: "SpeedCamera")

    /// Public Overpass endpoints. We try them in order on failure — the
    /// main instance occasionally returns 504/429 under load, and the
    /// Kumi mirror is a courteous fallback. Both speak the identical API.
    private let endpoints = [
        "https://overpass-api.de/api/interpreter",
        "https://overpass.kumi.systems/api/interpreter",
    ]

    /// Lateral buffer (m) added around the route bbox so cameras just off
    /// the corridor (e.g. on a parallel carriageway, or right after a
    /// junction the route takes) are still captured. 1 km is generous
    /// without ballooning the query area.
    static let corridorBufferMeters: Double = 1_000

    /// Disk cache directory. Cameras change slowly; a 30-day TTL means a
    /// region is fetched roughly monthly. Keyed by a coarse bbox hash so
    /// re-riding the same area is a disk hit, not a network call.
    private let cacheDir: URL = {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        let dir = base.appendingPathComponent("SpeedCameras", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()
    private static let cacheTTL: TimeInterval = 30 * 24 * 3600
    /// Bump when `fetch`'s query shape changes (2: section `device` nodes,
    /// 3: road hazards — older caches have none, so they count as a miss).
    /// Also bump it when raising `hazardMaxBoxKm2`: a box over the old cap is
    /// cached as complete with no hazards. 4: warning signs, toll booths,
    /// border crossings. 5: hazards of a box over the cap, per route piece.
    private static let cacheSchema = 5

    private lazy var session: URLSession = {
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 25
        cfg.timeoutIntervalForResource = 40
        cfg.allowsCellularAccess = true
        cfg.waitsForConnectivity = true
        cfg.httpAdditionalHeaders = [
            "User-Agent": "TripperDashPP/1.0 (https://github.com/kolaCZek/TripperDashPlusPlus)"
        ]
        return cfg.makeSession()
    }()

    /// Fetch every speed camera and average-speed section within the
    /// bounding box of `route` (expanded by the corridor buffer). Disk-cache first; only the first
    /// ride through a region hits the network. Returns nil on total
    /// failure (no network, no cache) so the caller can retry later — a
    /// missing radar layer must never break navigation.
    func camerasAlong(route coords: [CLLocationCoordinate2D]) async -> SpeedCameraData? {
        guard coords.count >= 2 else { return .empty }
        let box = Self.boundingBox(of: coords, bufferMeters: Self.corridorBufferMeters)
        let key = box.cacheKey

        let cached = loadCache(key: key)
        if let cached, cached.complete {
            log.info("Speed cameras: disk-cache hit \(key, privacy: .private) (\(cached.data.cameras.count, privacy: .public) + \(cached.data.sections.count, privacy: .public) sections)")
            return cached.data
        }

        do {
            var data = try await fetch(box: box)
            // A box too big for the hazards (`fetch` left them out): fetch
            // them per piece of the route instead, nearest first.
            // ponytail: installed once every piece is in (a 500 km route
            // waits ~25 queries); hand each piece over if riders see late
            // triangles at the start of a long trip.
            var complete = true
            for piece in Self.hazardChunkBoxes(of: coords) {
                if let more = try? await fetch(box: piece) { data = data.merged(with: more) } else { complete = false }
            }
            // A failed piece: this ride goes without its hazards, the next
            // one fetches the route again.
            if complete { saveCache(key: key, data: data) }
            log.info("Speed cameras: fetched \(data.cameras.count, privacy: .public) + \(data.sections.count, privacy: .public) sections + \(data.hazards.count, privacy: .public) hazards for \(key, privacy: .private)\(complete ? "" : " (some hazard pieces failed)", privacy: .public)")
            return data
        } catch {
            log.warning("Speed cameras fetch failed: \(String(describing: error), privacy: .public)")
            // The hazard block can push a dense box (a whole conurbation)
            // past the server timeout, cameras and all: ask for the cameras
            // alone, not cached, so the next ride asks for the hazards again.
            // ponytail: this ride then has no hazards; return a `complete`
            // flag and keep retrying them if a log shows this happening.
            if box.areaKm2 <= Self.hazardMaxBoxKm2, let data = try? await fetch(box: box, hazards: []) {
                log.info("Speed cameras: fetched \(data.cameras.count, privacy: .public) without hazards for \(key, privacy: .private)")
                return data
            }
            return cached?.data
        }
    }

    // MARK: - Network

    /// The kinds free ride fetches and draws. No speed bumps (every side
    /// street in town) and no warning signs: free ride has no route to gate
    /// them on, and `hazard=*` nodes often mark an area beside the road.
    static let aroundHazardKinds: Set<RoadHazard.Kind> = [.levelCrossing, .ford, .toll, .border]

    /// Fetch every speed camera and the `aroundHazardKinds` hazards within a
    /// square bbox of `radiusMeters` around `center`. Used by FREE-RIDE
    /// (`AppStatus.refreshFreeRideAlerts`), which has no route corridor to
    /// query along — instead it shows them all in the rider's vicinity on
    /// the map (map overlay only, NO voice: free-ride has no turn-by-turn,
    /// so the announcer is never fed this set). No speed bumps: without a
    /// route every side street's bumps would be drawn (thousands in a town).
    /// Same fetch / disk-cache / `makeCameras` path as `camerasAlong`; only
    /// the bbox construction differs (a square around a point vs. a route
    /// corridor). Returns `.empty` on total failure.
    func camerasAround(center: CLLocationCoordinate2D,
                       radiusMeters: Double) async -> SpeedCameraData {
        guard center.latitude.isFinite, center.longitude.isFinite else { return .empty }
        let box = Self.boundingBox(around: center, radiusMeters: radiusMeters)
        // Its own key: this answer has no bumps, a route's must.
        let key = box.cacheKey + "-around"

        // Section devices are cameras too, so an older-schema cache is
        // re-fetched here as well; it still serves as the offline fallback.
        let cached = loadCache(key: key)
        if let cached, cached.complete {
            log.info("Speed cameras (around): disk-cache hit \(key, privacy: .private) (\(cached.data.cameras.count, privacy: .public) + \(cached.data.hazards.count, privacy: .public) hazards)")
            return cached.data
        }

        do {
            let data = try await fetch(box: box, hazards: Self.aroundHazardKinds)
            saveCache(key: key, data: data)
            log.info("Speed cameras (around): fetched \(data.cameras.count, privacy: .public) + \(data.hazards.count, privacy: .public) hazards for \(key, privacy: .private)")
            return data
        } catch {
            log.warning("Speed cameras (around) fetch failed: \(String(describing: error), privacy: .public)")
            return cached?.data ?? .empty
        }
    }

    // MARK: - Network

    // Internal (not private) so `makeCamera` — which is `internal` and
    // unit-testable — can take `Element` in its signature without tripping
    // "method cannot be declared internal because its parameter uses a
    // private type". Still namespaced under the actor.
    struct OverpassResponse: Decodable {
        struct Element: Decodable {
            let type: String?
            let id: Int64
            let lat: Double?
            let lon: Double?
            let tags: [String: String]?
            let members: [Member]?
        }
        struct Member: Decodable {
            let type: String
            let ref: Int64
            let role: String
        }
        let elements: [Element]
        /// Overpass reports a query timeout / out-of-memory as HTTP 200 +
        /// `"remark": "runtime error: …"`, with no or only SOME elements.
        let remark: String?
    }

    /// Road hazards are fetched only for boxes up to this area (km²).
    /// Measured on overpass-api.de (12/2026), cameras + hazards in one query:
    /// a Praha–Plzeň box (4,700 km², all of Prague) returned 6,666 nodes,
    /// 1.16 MB of JSON (183 KB gzipped), within a 10 s server timeout; a
    /// Praha–Brno box (17,000 km², 8,191 hazard nodes, 1.33 MB) and a
    /// Praha–München box (46,000 km², 11,197 nodes, 1.9 MB) ran out of time
    /// at 10 s and at the 25 s the app asks for, and a runtime-error
    /// remark fails the whole answer, cameras included. A bigger route box
    /// gets its hazards per piece of route (`hazardChunkBoxes`).
    static let hazardMaxBoxKm2: Double = 5_000

    /// Boxes to fetch a route's hazards in when its whole box is over
    /// `hazardMaxBoxKm2`: one per ~20 km of route (the speed limits'
    /// `SpeedLimitService.chunks`, at most ~16×16 km with the buffer even on
    /// a diagonal), so only the corridor is queried, not every bump of the
    /// region. Empty when the one route query carries them.
    /// ponytail: a detour inside the route box but off this corridor gets no
    /// hazards (the containment check skips its fetch); claim these boxes
    /// in `AppStatus.speedCameraCoverage` if a log shows it.
    nonisolated static func hazardChunkBoxes(of coords: [CLLocationCoordinate2D]) -> [BBox] {
        guard boundingBox(of: coords, bufferMeters: corridorBufferMeters).areaKm2 > hazardMaxBoxKm2 else { return [] }
        return SpeedLimitService.chunks(of: coords, meters: SpeedLimitService.chunkMeters)
            .map { boundingBox(of: $0, bufferMeters: corridorBufferMeters) }
    }

    /// ONE query for all layers: camera nodes, plus the average-speed
    /// section relations and (as bare `skel` nodes) their `from` / `to` /
    /// `device` members, plus the road-hazard nodes when the box is small
    /// enough. `makeCameras` keeps tagged camera nodes and the relations'
    /// `device` nodes; bare `from` / `to` nodes are not cameras.
    /// `traffic_calming` is fetched by key and its value filtered here
    /// (`RoadHazard.kind`): that is the query shape measured above.
    private func fetch(box: BBox, hazards kinds: Set<RoadHazard.Kind> = Set(RoadHazard.Kind.allCases)) async throws -> SpeedCameraData {
        let bbox = "(\(box.south),\(box.west),\(box.north),\(box.east))"
        let signs = RoadHazard.warningSigns.sorted().joined(separator: "|")
        let filters: [(RoadHazard.Kind, String)] = [(.bump, #"node["traffic_calming"]"#),
                                                    (.levelCrossing, #"node["railway"="level_crossing"]"#),
                                                    (.ford, #"node["ford"="yes"]"#),
                                                    (.warning, #"node["hazard"~"^("# + signs + #")$"]"#),
                                                    (.toll, #"node["barrier"="toll_booth"]"#),
                                                    (.border, #"node["barrier"="border_control"]"#)]
        let union = filters.filter { kinds.contains($0.0) }.map { $0.1 + bbox + ";" }.joined(separator: " ")
        let hazards = !union.isEmpty && box.areaKm2 <= Self.hazardMaxBoxKm2 ? """
        (\(union));
        out body;
        """ : ""
        let query = """
        [out:json][timeout:25];
        node["highway"="speed_camera"]\(bbox);
        out body;
        relation["type"="enforcement"]["enforcement"="average_speed"]\(bbox)->.sec;
        .sec out body;
        (node(r.sec:"from"); node(r.sec:"to"); node(r.sec:"device"););
        out skel;
        \(hazards)
        """
        let elements = try await overpass(query).elements
        return SpeedCameraData(cameras: Self.makeCameras(elements),
                               sections: Self.makeSections(elements),
                               hazards: Self.makeHazards(elements))
    }

    /// POST one Overpass query, trying each endpoint in turn.
    private func overpass(_ query: String) async throws -> OverpassResponse {
        var lastError: Error?
        for endpoint in endpoints {
            do {
                var req = URLRequest(url: URL(string: endpoint)!)
                req.httpMethod = "POST"
                req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
                req.httpBody = "data=\(query.addingPercentEncoding(withAllowedCharacters: .urlQueryValueAllowed) ?? "")"
                    .data(using: .utf8)
                let (data, response) = try await session.data(for: req)
                guard let http = response as? HTTPURLResponse else {
                    throw URLError(.badServerResponse)
                }
                guard http.statusCode == 200 else {
                    log.warning("Speed cameras: \(endpoint, privacy: .public) HTTP \(http.statusCode, privacy: .public)")
                    // 429/504 from a busy mirror — try the next endpoint.
                    lastError = URLError(.badServerResponse)
                    continue
                }
                let decoded = try JSONDecoder().decode(OverpassResponse.self, from: data)
                // An empty camera set is legitimate, so only the remark tells
                // a busy mirror apart; never cache that (as `complete`) for
                // 30 days, try the next endpoint instead.
                if let remark = decoded.remark, remark.contains("runtime error") {
                    log.warning("Speed cameras: \(endpoint, privacy: .public) remark: \(remark, privacy: .public)")
                    lastError = URLError(.badServerResponse)
                    continue
                }
                return decoded
            } catch {
                // One line per mirror, so a field log shows WHY each failed
                // (timeout / offline / cancelled), not just the last error.
                let ns = error as NSError
                log.warning("Speed cameras: \(endpoint, privacy: .public) failed: \(ns.domain, privacy: .public) \(ns.code, privacy: .public)")
                lastError = error
                continue
            }
        }
        throw lastError ?? URLError(.unknown)
    }

    /// Pure decode of one Overpass node → `SpeedCamera?`. Skips elements
    /// missing coordinates. `nonisolated static` so it's unit-testable
    /// against canned Overpass JSON without the actor or the network.
    nonisolated static func makeCamera(_ e: OverpassResponse.Element) -> SpeedCamera? {
        guard let lat = e.lat, let lon = e.lon else { return nil }
        let tags = e.tags ?? [:]
        // Shared parser with the limit service: handles "50", "50 km/h",
        // "80;100", and crucially "55 mph" → 89 (US/UK cameras). Before,
        // this took bare leading digits and rendered "55" for a 55 mph
        // zone.
        let maxspeed: Int? = MaxspeedParser.kmh(tags["maxspeed"])
        let note = (tags["note"] ?? "").lowercased()
        let isSection = tags["enforcement"] == "average_speed"
            || tags["speed_camera"] == "section"
            || note.contains("úsek")     // Czech "úsekové měření"
            || note.contains("section")
            || note.contains("average")
        return SpeedCamera(
            id: e.id,
            coordinate: CLLocationCoordinate2D(latitude: lat, longitude: lon),
            maxspeedKmh: maxspeed,
            isSection: isSection
        )
    }

    /// Camera nodes: `highway=speed_camera` nodes, plus the `device` members
    /// of average-speed relations. Czech sections are often mapped with
    /// `man_made=surveillance` devices and no `highway=speed_camera` node,
    /// so without them a section drew no marker at all. Skips the tagless
    /// `from`/`to` skel nodes. A node that is both (tagged camera AND a
    /// device) appears twice in the response; it is kept once.
    nonisolated static func makeCameras(_ elements: [OverpassResponse.Element]) -> [SpeedCamera] {
        var deviceLimit: [Int64: Int?] = [:]
        for e in elements where e.type == "relation" {
            let kmh = MaxspeedParser.kmh(e.tags?["maxspeed"])
            for m in e.members ?? [] where m.type == "node" && m.role == "device" {
                // A device shared by both carriageways' relations: keep a
                // known limit over a missing one. (`.some(nil)` = device
                // with no limit; the key's presence is what marks a device.)
                if deviceLimit[m.ref].flatMap({ $0 }) == nil { deviceLimit[m.ref] = .some(kmh) }
            }
        }
        var seen = Set<Int64>()
        var out: [SpeedCamera] = []
        for e in elements where e.tags?["highway"] == "speed_camera" {
            guard seen.insert(e.id).inserted, var cam = makeCamera(e) else { continue }
            if let limit = deviceLimit[e.id] {
                cam = SpeedCamera(id: cam.id, coordinate: cam.coordinate,
                                  maxspeedKmh: cam.maxspeedKmh ?? limit, isSection: true)
            }
            out.append(cam)
        }
        for e in elements where e.type == "node" && deviceLimit[e.id] != nil {
            guard let lat = e.lat, let lon = e.lon, seen.insert(e.id).inserted else { continue }
            out.append(SpeedCamera(id: e.id,
                                   coordinate: CLLocationCoordinate2D(latitude: lat, longitude: lon),
                                   maxspeedKmh: deviceLimit[e.id] ?? nil, isSection: true))
        }
        return out
    }

    /// Hazard nodes (`RoadHazard.kind`), once each.
    nonisolated static func makeHazards(_ elements: [OverpassResponse.Element]) -> [RoadHazard] {
        var seen = Set<Int64>()
        return elements.compactMap { e in
            guard e.type == "node", let lat = e.lat, let lon = e.lon,
                  let kind = RoadHazard.kind(tags: e.tags ?? [:]),
                  seen.insert(e.id).inserted else { return nil }
            return RoadHazard(id: e.id, lat: lat, lon: lon, kind: kind,
                              sign: kind == .warning ? e.tags?["hazard"] : nil)
        }
    }

    /// Average-speed relations → `SpeedSection`s. A relation needs a `from`
    /// AND a `to` node with known coordinates; the ~15% mapped with
    /// role-less members can't be oriented and are skipped. A missing
    /// `maxspeed` stays nil (the renderer falls back to the road limit).
    nonisolated static func makeSections(_ elements: [OverpassResponse.Element]) -> [SpeedSection] {
        var coords: [Int64: (Double, Double)] = [:]
        for e in elements where e.type == "node" {
            if let lat = e.lat, let lon = e.lon { coords[e.id] = (lat, lon) }
        }
        return elements.compactMap { e in
            guard e.type == "relation", let members = e.members else { return nil }
            func point(_ role: String) -> (Double, Double)? {
                members.first { $0.type == "node" && $0.role == role }.flatMap { coords[$0.ref] }
            }
            guard let from = point("from"), let to = point("to") else { return nil }
            return SpeedSection(id: e.id, fromLat: from.0, fromLon: from.1,
                                toLat: to.0, toLon: to.1,
                                maxspeedKmh: MaxspeedParser.kmh(e.tags?["maxspeed"]))
        }
    }

    // MARK: - Bounding box

    struct BBox: Sendable, Equatable {
        let south: Double, west: Double, north: Double, east: Double
        /// Coarse cache key — round to 2 decimals (~1.1 km) so nearby
        /// routes share a cached region instead of each cutting a new
        /// micro-bbox fetch.
        var cacheKey: String {
            String(format: "%.2f_%.2f_%.2f_%.2f", south, west, north, east)
        }
        func contains(_ o: BBox) -> Bool {
            o.south >= south && o.north <= north && o.west >= west && o.east <= east
        }
        var areaKm2: Double {
            (north - south) * 111.32 * (east - west) * 111.32 * cos((north + south) / 2 * .pi / 180)
        }

    }

    /// Axis-aligned bbox of `coords`, expanded by `bufferMeters` on every
    /// side. `nonisolated static` for testability.
    nonisolated static func boundingBox(of coords: [CLLocationCoordinate2D],
                                        bufferMeters: Double) -> BBox {
        var minLat = 90.0, maxLat = -90.0, minLon = 180.0, maxLon = -180.0
        for c in coords {
            minLat = min(minLat, c.latitude);  maxLat = max(maxLat, c.latitude)
            minLon = min(minLon, c.longitude); maxLon = max(maxLon, c.longitude)
        }
        let latBuf = bufferMeters / 111_320.0
        let midLat = (minLat + maxLat) / 2
        let lonBuf = bufferMeters / (111_320.0 * max(0.01, cos(midLat * .pi / 180)))
        return BBox(south: minLat - latBuf, west: minLon - lonBuf,
                    north: maxLat + latBuf, east: maxLon + lonBuf)
    }

    /// Square bbox of half-side `radiusMeters` centred on `center`. Used by
    /// free-ride's "cameras around me" fetch. `nonisolated static` for
    /// testability.
    nonisolated static func boundingBox(around center: CLLocationCoordinate2D,
                                        radiusMeters: Double) -> BBox {
        let latBuf = radiusMeters / 111_320.0
        let lonBuf = radiusMeters / (111_320.0 * max(0.01, cos(center.latitude * .pi / 180)))
        return BBox(south: center.latitude - latBuf, west: center.longitude - lonBuf,
                    north: center.latitude + latBuf, east: center.longitude + lonBuf)
    }

    // MARK: - Disk cache

    private struct CacheEnvelope: Codable {
        let savedAt: Date
        let cameras: [Cam]
        /// nil in caches written before sections existed → `complete: false`,
        /// so the route path re-fetches once but can fall back to the old
        /// cameras when offline.
        let sections: [Sec]?
        /// Query shape the cache was written with; older caches (nil) lack
        /// section `device` nodes, so they count as incomplete too.
        let schema: Int?
        /// Since schema 3; nil before (and empty for a box over
        /// `hazardMaxBoxKm2` before schema 5).
        let hazards: [RoadHazard]?
        struct Cam: Codable {
            let id: Int64, lat: Double, lon: Double
            let maxspeed: Int?, section: Bool
        }
        struct Sec: Codable {
            let id: Int64
            let fromLat: Double, fromLon: Double, toLat: Double, toLon: Double
            let maxspeed: Int?
        }
    }

    private func cacheURL(key: String) -> URL {
        cacheDir.appendingPathComponent("\(key).json")
    }

    private func loadCache(key: String) -> (data: SpeedCameraData, complete: Bool)? {
        let url = cacheURL(key: key)
        guard let data = try? Data(contentsOf: url),
              let env = try? JSONDecoder().decode(CacheEnvelope.self, from: data)
        else { return nil }
        guard Date().timeIntervalSince(env.savedAt) < Self.cacheTTL else {
            try? FileManager.default.removeItem(at: url)
            return nil
        }
        let cameras = env.cameras.map {
            SpeedCamera(id: $0.id,
                        coordinate: CLLocationCoordinate2D(latitude: $0.lat, longitude: $0.lon),
                        maxspeedKmh: $0.maxspeed,
                        isSection: $0.section)
        }
        let sections = (env.sections ?? []).map {
            SpeedSection(id: $0.id, fromLat: $0.fromLat, fromLon: $0.fromLon,
                         toLat: $0.toLat, toLon: $0.toLon, maxspeedKmh: $0.maxspeed)
        }
        return (SpeedCameraData(cameras: cameras, sections: sections, hazards: env.hazards ?? []),
                env.sections != nil && env.schema == Self.cacheSchema)
    }

    private func saveCache(key: String, data: SpeedCameraData) {
        let env = CacheEnvelope(
            savedAt: Date(),
            cameras: data.cameras.map {
                .init(id: $0.id, lat: $0.coordinate.latitude, lon: $0.coordinate.longitude,
                      maxspeed: $0.maxspeedKmh, section: $0.isSection)
            },
            sections: data.sections.map {
                .init(id: $0.id, fromLat: $0.fromLat, fromLon: $0.fromLon,
                      toLat: $0.toLat, toLon: $0.toLon, maxspeed: $0.maxspeedKmh)
            },
            schema: Self.cacheSchema,
            hazards: data.hazards
        )
        if let data = try? JSONEncoder().encode(env) {
            try? data.write(to: cacheURL(key: key), options: .atomic)
        }
    }

    // MARK: - Cache maintenance (Settings)

    /// (fileCount, totalBytes) for the on-disk speed-camera cache. Reuses
    /// `SpeedLimitService.dirStats` so the two RideAlerts caches count
    /// their `.json` files the exact same way.
    func diskCacheStats() -> (count: Int, bytes: Int) {
        SpeedLimitService.dirStats(cacheDir)
    }

    /// Nuke the whole speed-camera disk cache, then recreate the empty
    /// directory. Called from Settings → "Clear cache" so a rider who
    /// wants a clean slate clears cameras too, not just map tiles.
    func clearDiskCache() {
        let fm = FileManager.default
        do {
            try fm.removeItem(at: cacheDir)
            try fm.createDirectory(at: cacheDir, withIntermediateDirectories: true)
            log.info("Speed-camera disk cache CLEARED")
        } catch {
            log.warning("Speed-camera cache clear failed: \(error.localizedDescription, privacy: .public)")
        }
    }
}

// MARK: - Helpers

private extension URLSessionConfiguration {
    nonisolated func makeSession() -> URLSession { URLSession(configuration: self) }
}

extension CharacterSet {
    /// Percent-encoding set for an x-www-form-urlencoded VALUE — stricter
    /// than `.urlQueryAllowed`, which leaves `+`, `&`, `=` unescaped and
    /// would corrupt the Overpass query.
    nonisolated static let urlQueryValueAllowed: CharacterSet = {
        var set = CharacterSet.alphanumerics
        set.insert(charactersIn: "-._~")
        return set
    }()
}
