//
//  MotorcycleBans.swift
//  TripperDashPP
//
//  Roads closed to motorcycles (India first: access-controlled expressways
//  where two-wheelers are banned). Apple's routes are car routes, and so are
//  Google's where it has no two-wheeler route, so
//  `RoutingService.calculateLeg` drops every one of them that runs on one of
//  these roads (issue #239).
//
//  The list is built by tools/motorcycle_bans/build.py (curated research +
//  OSM motorcycle=no tags on motorways), bundled as `motorcycle-bans-in.json` and hosted
//  on tripperdash.kolaczek.cz, so it can be updated without an app release:
//  at launch, at most once per 24 h, the app downloads it and keeps the
//  higher `version` of the bundled and the downloaded copy. Only the
//  whole-country file is fetched; no location is sent.
//
//  The match is 2-D, so it can't tell a closed road from a legal one right
//  beside or under it. The build leaves such stretches out of the list
//  (a legal route must never fail): wherever a legal car road runs within
//  maxOffsetMeters + 5 m, heading along it, for 100 m or more. So a banned
//  elevated road over a legal one, or one with a legal service lane closer
//  than that, is not caught there. All constants below except `stepMeters` are
//  mirrored in build.py (a pytest fails if they drift).
//

import CoreLocation
import Foundation
import os

nonisolated struct MotorcycleBans: Sendable {

    /// YYYYMMDDHH of the build; the higher one wins.
    let version: Int
    /// Road name per line (parallel to `lines`).
    private let roadNames: [String]
    /// Per line: a legal service road runs alongside (build.py
    /// `keep_alongside`), so a leading run is never skipped there.
    private let keepAlongside: [Bool]
    private let lines: [[CLLocationCoordinate2D]]
    private let grid: SegmentGrid
    private let detours: [String: Detour]

    /// A point on a legal road beside a closed one (build.py `detour`, from
    /// the curated list). With only closed routes on offer the planner adds
    /// it as a stop, so the route has to take that road.
    nonisolated struct Detour: Decodable, Sendable {
        let name: String
        let lat: Double
        let lon: Double
        var coordinate: CLLocationCoordinate2D { CLLocationCoordinate2D(latitude: lat, longitude: lon) }
    }

    /// The way past `road` (a name this list returned), if one is known.
    func detour(for road: String) -> Detour? { detours[road] }

    /// A route point is ON a closed road within this distance of it (the
    /// list is simplified to 5 m; frontage roads run 20–40 m beside)…
    static let maxOffsetMeters: Double = 20
    /// …and when it heads along it (either direction): crossings don't count.
    static let maxBearingDegrees: Double = 30
    /// Consecutive ON stretch that means the route uses the road. Longer
    /// than a ramp brushing past it or a bridge over / under it.
    static let minRunMeters: Double = 300
    /// The route is checked every ≤ 25 m.
    static let stepMeters: Double = 25
    /// While skipping a leading run, an OFF gap shorter than this (route
    /// distance between ON samples) doesn't end the skip even if a
    /// DIFFERENT closed road follows (a toll plaza, an interchange hop).
    /// = build.py AMBIGUOUS_MIN_M (pinned by a pytest).
    static let leadingGapMeters: Double = 100

    private nonisolated struct File: Decodable {
        nonisolated struct Road: Decodable {
            let name: String
            /// Flat [lat, lon, lat, lon, …] per OSM way.
            let lines: [[Double]]
            let keepAlongside: Bool?
            let detour: Detour?
        }
        let version: Int
        let roads: [Road]
    }

    init(json: Data) throws {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let file = try decoder.decode(File.self, from: json)
        var names: [String] = []
        var keep: [Bool] = []
        var lines: [[CLLocationCoordinate2D]] = []
        var detours: [String: Detour] = [:]
        for road in file.roads {
            if let detour = road.detour { detours[road.name] = detour }
            for flat in road.lines {
                guard flat.count >= 4, flat.count.isMultiple(of: 2) else {
                    throw DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "Bad line in \(road.name)"))
                }
                names.append(road.name)
                keep.append(road.keepAlongside ?? false)
                lines.append(stride(from: 0, to: flat.count, by: 2).map {
                    CLLocationCoordinate2D(latitude: flat[$0], longitude: flat[$0 + 1])
                })
            }
        }
        // An empty list would silently switch the filter off.
        guard !lines.isEmpty else {
            throw DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "No roads"))
        }
        version = file.version
        roadNames = names
        keepAlongside = keep
        self.detours = detours
        self.lines = lines
        grid = SegmentGrid(lines: lines)
    }

    /// build.py's name for closed ways without a name or ref.
    static let unnamedRoad = "Road closed to motorcycles"

    /// Name of the first closed road `polyline` runs on for at least
    /// `minRunMeters`, or nil when the route is open to motorcycles.
    /// `ignoringLeadingRun` (a route from the rider's position): if the
    /// route's FIRST sample is on a closed road that isn't `keepAlongside`
    /// (where the rider may be on the legal service road), the rider is
    /// already on it and can't leave before the next exit, so that road
    /// doesn't count. The skip follows connected closed roads: a hop
    /// < `leadingGapMeters` onto any closed road adds that road to the
    /// rider's roads (ramp → expressway), and OFF gaps of any length back
    /// onto one of the rider's roads continue it (the build's 2-D cuts
    /// leave gaps). It ends at a `keepAlongside` line, or at a road reached
    /// after a gap ≥ `leadingGapMeters` that isn't one of the rider's roads
    /// or is `unnamedRoad` (one name for every nameless ramp in the
    /// country, so it can't link ramps far apart); that run counts. A route
    /// starting off every closed road gets no skip.
    /// ponytail: no length limit on the same road (no next-exit data), so a
    /// U-turn back along it is accepted too. Upgrade: exits from OSM.
    /// ponytail: lat/lon interpolation, no antimeridian handling (India).
    func bannedRun(on polyline: [CLLocationCoordinate2D], ignoringLeadingRun: Bool = false) -> String? {
        var run = 0.0
        var lastOn: CLLocationCoordinate2D?
        var leading = ignoringLeadingRun
        var started = false
        var leadingRoads: Set<String> = []      // closed roads connected to the route's start
        var offRun = 0.0                        // metres OFF since the last ON sample, while leading
        var lastSample: CLLocationCoordinate2D?
        for (a, b) in zip(polyline, polyline.dropFirst()) {
            let length = PolylineMath.haversine(a, b)
            guard length > 0 else { continue }
            let heading = Self.bearing(a, b)
            let steps = max(1, Int((length / Self.stepMeters).rounded(.up)))
            for k in 0..<steps {
                let t = Double(k) / Double(steps)
                let p = CLLocationCoordinate2D(latitude: a.latitude + (b.latitude - a.latitude) * t,
                                               longitude: a.longitude + (b.longitude - a.longitude) * t)
                let closed = closedLine(at: p, heading: heading)
                if !started {
                    started = true
                    if let closed, !keepAlongside[closed] { leadingRoads = [roadNames[closed]] } else { leading = false }
                }
                let step = lastSample.map { PolylineMath.haversine($0, p) } ?? 0
                lastSample = p
                guard let line = closed else {
                    run = 0
                    lastOn = nil
                    if leading { offRun += step }
                    continue
                }
                if leading {
                    let gap = offRun + step
                    offRun = 0
                    let name = roadNames[line]
                    if !keepAlongside[line],
                       gap < Self.leadingGapMeters || (name != Self.unnamedRoad && leadingRoads.contains(name)) {
                        leadingRoads.insert(name)
                        continue
                    }
                    leading = false
                }
                if let q = lastOn { run += PolylineMath.haversine(q, p) }
                if run >= Self.minRunMeters { return roadNames[line] }
                lastOn = p
            }
        }
        return nil
    }

    /// `bannedRun` for each polyline, off the main actor.
    @concurrent nonisolated func bannedRuns(on polylines: [[CLLocationCoordinate2D]],
                                            ignoringLeadingRun: Bool) async -> [String?] {
        polylines.map { bannedRun(on: $0, ignoringLeadingRun: ignoringLeadingRun) }
    }

    /// ponytail: asks only the NEAREST segment, so a closed ramp crossing
    /// 5 m away hides the aligned carriageway 15 m away and short closed
    /// flyovers with ramps can be missed (never a wrong rejection). Upgrade:
    /// a grid query returning every segment within maxOffsetMeters.
    private func closedLine(at p: CLLocationCoordinate2D, heading: Double) -> Int? {
        guard let hit = grid.nearestWithinWindow(to: p), hit.distanceMeters <= Self.maxOffsetMeters else { return nil }
        let line = lines[hit.line]
        // remainder(_, 180): a road is the same road in both directions.
        let off = abs(remainder(Self.bearing(line[hit.segment], line[hit.segment + 1]) - heading, 180))
        return off <= Self.maxBearingDegrees ? hit.line : nil
    }

    /// Flat-earth bearing (degrees) — plenty for comparing two headings.
    private static func bearing(_ a: CLLocationCoordinate2D, _ b: CLLocationCoordinate2D) -> Double {
        atan2((b.longitude - a.longitude) * cos(a.latitude * .pi / 180), b.latitude - a.latitude) * 180 / .pi
    }
}

// MARK: - Loading and refresh

// Extension members don't inherit the struct's `nonisolated`: say it per member.
extension MotorcycleBans {

    nonisolated static let remoteURL = URL(string: "https://tripperdash.kolaczek.cz/data/motorcycle-bans/in.json")!
    nonisolated static let refreshInterval: TimeInterval = 24 * 3600
    nonisolated private static let lastFetchKey = "motorcycleBans.lastFetch"
    nonisolated private static let cacheFile = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("motorcycle-bans-in.json")
    nonisolated private static let log = Logger(subsystem: "eu.kolaczek.tripperdashpp", category: "MotorcycleBans")

    @MainActor private static var loaded: MotorcycleBans?

    /// The list with the highest `version` among `files`; a file that
    /// doesn't decode is logged and ignored. nil when none decodes.
    nonisolated static func newest(of files: [Data]) -> MotorcycleBans? {
        var best: MotorcycleBans?
        for data in files {
            do {
                let bans = try MotorcycleBans(json: data)
                if bans.version > best?.version ?? .min { best = bans }
            } catch {
                log.error("Ignoring an invalid motorcycle-ban list: \(String(describing: error), privacy: .public)")
            }
        }
        return best
    }

    /// The list in use: the bundled copy or the newer downloaded one.
    /// nil only if neither decodes (then routes aren't filtered).
    @MainActor static func current() async -> MotorcycleBans? {
        if let loaded { return loaded }
        let bans = await loadFromDisk()
        if loaded == nil { loaded = bans }
        if loaded == nil { log.fault("No motorcycle-ban list could be loaded") }
        return loaded
    }

    /// Launch hook: load the list, then at most once per 24 h GET the
    /// hosted copy (URLCache revalidates it with the ETag). Any failure
    /// keeps what we have, with no user-visible error.
    @MainActor static func refreshIfStale() async {
        let have = await current()
        let defaults = UserDefaults.standard
        if let last = defaults.object(forKey: lastFetchKey) as? Date,
           Date().timeIntervalSince(last) < refreshInterval { return }
        do {
            let (data, response) = try await URLSession.shared.data(from: remoteURL)
            guard (response as? HTTPURLResponse)?.statusCode == 200 else {
                log.error("Motorcycle-ban list download: HTTP \((response as? HTTPURLResponse)?.statusCode ?? 0, privacy: .public)")
                return
            }
            defaults.set(Date(), forKey: lastFetchKey)
            guard let fresh = await decode(data), fresh.version > have?.version ?? .min else { return }
            try data.write(to: cacheFile, options: .atomic)
            loaded = fresh
            log.info("Motorcycle-ban list updated to version \(fresh.version, privacy: .public)")
        } catch {
            log.error("Motorcycle-ban list download failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    @concurrent nonisolated private static func loadFromDisk() async -> MotorcycleBans? {
        let bundled = Bundle.main.url(forResource: "motorcycle-bans-in", withExtension: "json")
        return newest(of: [bundled, cacheFile].compactMap { $0 }.compactMap { try? Data(contentsOf: $0) })
    }

    @concurrent nonisolated private static func decode(_ data: Data) async -> MotorcycleBans? {
        newest(of: [data])
    }
}
