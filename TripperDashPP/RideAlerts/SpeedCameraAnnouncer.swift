//
//  SpeedCameraAnnouncer.swift
//  TripperDashPP
//
//  Pure decision logic for the spoken ride alerts, isolated from both the
//  synthesizer (`VoiceNavigator`) and the phrase templates (`VoicePhrase`)
//  so it is unit-testable headless, with no AVFoundation / CoreLocation
//  actor dependencies, exactly like `VoicePromptScheduler`. Four types:
//
//    * `SpeedCameraAnnouncer` — WHEN to speak a proximity warning for an
//      approaching speed camera (the rules below).
//    * `SpeedSectionTracker` — am I inside an average-speed section, and
//      how fast have I gone (feeds the dash's section panel, and tells the
//      announcer which section-end cameras to skip).
//    * `SpeedLimitWarner` — WHEN to speak "Speed limit N" once the rider
//      goes over the posted limit.
//    * `RoadHazardAnnouncer` — WHEN to speak a road hazard ahead (speed
//      bump, level crossing, ford, warning sign, toll booth, border; its
//      own rules, see the type).
//
//  ── Speed-camera warning ──────────────────────────────────────────────
//
//  Each tick `ActiveNavLoop.emitCameraVoice` feeds the announcer the
//  rider's plain lat/lon/heading, the cameras loaded for the route and,
//  while navigating, the route-ahead polyline; it answers with the camera
//  to announce, or nil. The warning is spoken ONCE per camera, when the
//  rider enters the warning radius AND the camera is genuinely ahead (not
//  one already passed, sitting behind the rider), then never repeats.
//
//  ── Firing rules ─────────────────────────────────────────────────────
//
//   1. Proximity — the camera must be within `warnRadiusMeters` (400 m).
//      Beyond that it is silent. With a usable route polyline
//      (`onTickAlongRoute`) that is the distance ALONG THE ROUTE;
//      without one (`onTick`) it is the straight-line distance.
//   2. Ahead, not behind — along the route, the camera must project onto
//      the polyline further on than the rider and within
//      `maxLateralOffsetMeters` of it (a parallel road never warns).
//      Without a polyline the bearing from the rider to the camera must
//      be within `aheadHalfAngleDegrees` of the rider's heading, so a
//      camera behind (bearing ~180° off) does not chime. When the heading
//      is unknown (course < 0, e.g. stationary) that check is skipped and
//      pure proximity decides, so a cold start near a camera still warns.
//   3. Once per pass — a camera fires once, also across a reroute or leg
//      advance (the merged fetch hands the same cameras again); it is
//      forgotten once the rider is `forgetMeters` from it or has ridden
//      `forgetRiddenMeters` since the warning, so the way back, a second
//      lap or a loop around the block warns again. `reset()` (nav stop,
//      free ride / arrival) forgets all. A warning the busy voice dropped
//      (`notSpoken`) doesn't count: the next tick answers it again.
//   4. Section ends — cameras at the end of an average-speed section being
//      approached or ridden are filtered out first
//      (`excludingSectionEnds`), so a section is announced once, at its
//      start.
//
//  All thresholds are plain constants; if they ever need to be
//  user-tunable they move to `DashNavSettings`, same discipline as
//  `VoicePromptScheduler`.
//

import Foundation

/// Pure, value-type announcer. `ActiveNavLoop` owns one instance; the
/// caller feeds it the rider fix + cameras each tick and it returns the
/// camera to announce or nil.
///
/// Geometry is done in plain Double lat/lon so the whole type is testable
/// off-device — no `CLLocationCoordinate2D`, no CoreLocation. The caller
/// (`ActiveNavLoop`) adapts its `Fix` / `SpeedCamera` values into these
/// primitives.
struct SpeedCameraAnnouncer {

    /// A camera reduced to the primitives this decider needs. The caller
    /// maps `SpeedCamera` → this so the announcer stays CoreLocation-free.
    struct Target: Equatable {
        let id: Int64
        let latitude: Double
        let longitude: Double
    }

    /// Warn when a camera is at most this far ahead. 400 m gives a rider at
    /// 90 km/h (25 m/s) ~16 s of notice — enough to check the speedo, short
    /// enough that the callout is about THIS camera, not one two junctions
    /// away.
    static let warnRadiusMeters: Double = 400

    /// Half-angle (degrees) of the "ahead" cone around the rider's heading.
    /// 75° each side (150° total) treats anything roughly in front as
    /// ahead while rejecting a camera squarely behind (bearing ~180° off).
    /// Generous because GPS heading is noisy at low speed and cameras just
    /// off a curve should still warn.
    static let aheadHalfAngleDegrees: Double = 75

    /// A fired camera is forgotten this far (straight line) from the rider,
    /// like `RoadHazardAnnouncer.forgetMeters`: well past the warning radius,
    /// so it can't fire twice on one approach.
    static let forgetMeters: Double = 700

    /// Or after this much ridden since its warning: a loop that never gets
    /// `forgetMeters` away. Along the route that is 200 m past the camera.
    static let forgetRiddenMeters: Double = 600

    /// Riding is counted in steps of at least this, so the GPS jitter of a
    /// standing bike doesn't add up to a ride.
    static let minStepMeters: Double = 10

    /// Cameras already announced and not yet left behind, with `ridden` at
    /// the warning.
    private var fired: [Int64: (camera: Target, at: Double)] = [:]
    /// Metres ridden so far, and where the last counted step ended.
    private var ridden = 0.0
    private var anchor: (lat: Double, lon: Double)?

    init() {}

    /// Feed one tick, straight-line (heading cone) variant: the one used
    /// when no route polyline is available. Returns the camera to
    /// announce, or nil.
    ///
    /// - Parameters:
    ///   - riderLat/riderLon: current GPS fix.
    ///   - headingDegrees: rider course over ground in degrees (0 = north,
    ///     clockwise). Pass a negative value when unknown (CoreLocation
    ///     reports -1 for a stationary fix); the ahead-check is then skipped
    ///     and proximity alone decides.
    ///   - cameras: the cameras currently loaded for the route.
    ///
    /// When several cameras qualify on the same tick, the NEAREST is chosen
    /// so the most imminent hazard is spoken first; the others will fire on
    /// subsequent ticks as they become the nearest un-fired one.
    mutating func onTick(riderLat: Double,
                         riderLon: Double,
                         headingDegrees: Double,
                         cameras: [Target]) -> Target? {
        guard riderLat.isFinite, riderLon.isFinite else { return nil }

        forgetLeftBehind(riderLat, riderLon)
        let headingKnown = headingDegrees.isFinite && headingDegrees >= 0

        var best: Target?
        var bestDistance = Double.infinity

        for cam in cameras {
            if fired[cam.id] != nil { continue }
            let d = Self.haversineMeters(lat1: riderLat, lon1: riderLon,
                                         lat2: cam.latitude, lon2: cam.longitude)
            guard d.isFinite, d <= Self.warnRadiusMeters else { continue }

            if headingKnown {
                let bearing = Self.bearingDegrees(lat1: riderLat, lon1: riderLon,
                                                  lat2: cam.latitude, lon2: cam.longitude)
                let delta = Self.angularDifference(headingDegrees, bearing)
                if delta > Self.aheadHalfAngleDegrees { continue }
            }

            if d < bestDistance {
                bestDistance = d
                best = cam
            }
        }

        if let best {
            fired[best.id] = (camera: best, at: ridden)
        }
        return best
    }

    private mutating func forgetLeftBehind(_ lat: Double, _ lon: Double) {
        let last = anchor ?? (lat: lat, lon: lon)
        let step = Self.haversineMeters(lat1: last.lat, lon1: last.lon, lat2: lat, lon2: lon)
        if anchor == nil || step >= Self.minStepMeters {
            ridden += step
            anchor = (lat: lat, lon: lon)
        }
        guard !fired.isEmpty else { return }
        fired = fired.filter { _, warned in
            ridden - warned.at < Self.forgetRiddenMeters
                && Self.haversineMeters(lat1: lat, lon1: lon, lat2: warned.camera.latitude,
                                        lon2: warned.camera.longitude) <= Self.forgetMeters
        }
    }

    /// Max lateral offset (metres) a camera's projection may sit off the
    /// route polyline and still be treated as "on this road." Beyond this
    /// the camera is on a parallel/adjacent road the route never takes and
    /// must not warn. 60 m clears dual carriageways and wide junctions
    /// while rejecting a genuinely different road. `SpeedSectionTracker`
    /// uses the same gate for a section's `from` / `to` points.
    static let maxLateralOffsetMeters: Double = 60

    /// Along-route variant of `onTick`. Used by `ActiveNavLoop` whenever
    /// the route-ahead polyline has at least two points: it decides "ahead" and
    /// "distance" by projecting the rider and each camera onto the route
    /// polyline and comparing arc-lengths, so a camera just past a sharp
    /// bend is correctly reported as (say) 300 m ahead instead of being
    /// rejected by a straight-line heading cone.
    ///
    /// - Parameters:
    ///   - riderLat/riderLon: current GPS fix.
    ///   - routeAhead: the route polyline from (around) the rider's current
    ///     position onward, as plain `[(lat, lon)]`. The caller passes the
    ///     navigator's route-ahead coordinates. When this has < 2 points
    ///     (no usable route) the method falls back to the cone-based
    ///     `onTick` using `headingDegrees`.
    ///   - headingDegrees: only used for the fallback path (see `onTick`).
    ///   - cameras: cameras currently loaded for the route.
    ///
    /// Firing discipline (once per pass, nearest-first, `reset()` clears)
    /// is identical to `onTick` — only the ahead/distance test changes.
    /// A tick with no camera in straight-line range never touches the
    /// polyline; otherwise the rider is placed on it once (`RiderAhead`).
    mutating func onTickAlongRoute(riderLat: Double,
                                   riderLon: Double,
                                   routeAhead: [(lat: Double, lon: Double)],
                                   headingDegrees: Double,
                                   cameras: [Target]) -> Target? {
        guard riderLat.isFinite, riderLon.isFinite else { return nil }

        // No usable polyline → fall back to the heading cone. Should not
        // normally happen while navigating, but it's the safe fallback.
        guard routeAhead.count >= 2 else {
            return onTick(riderLat: riderLat, riderLon: riderLon,
                          headingDegrees: headingDegrees, cameras: cameras)
        }

        forgetLeftBehind(riderLat, riderLon)
        // The straight line is never longer than the road, so this cheap cut
        // (with room for both lateral offsets) drops nothing that could fire.
        let near = cameras.filter {
            fired[$0.id] == nil
                && Self.haversineMeters(lat1: riderLat, lon1: riderLon, lat2: $0.latitude, lon2: $0.longitude)
                    <= Self.warnRadiusMeters + 2 * Self.maxLateralOffsetMeters
        }
        guard !near.isEmpty,
              let rider = RouteProjection.RiderAhead(
                rider: .init(latitude: riderLat, longitude: riderLon), routeAhead: routeAhead,
                reach: Self.warnRadiusMeters + 200)
        else { return nil }

        var best: Target?
        var bestDistance = Double.infinity

        for cam in near {
            guard let pass = RouteProjection.firstPass(rider.passes(
                of: .init(latitude: cam.latitude, longitude: cam.longitude),
                maxLateralMeters: Self.maxLateralOffsetMeters))
            else { continue }
            let ahead = pass.alongMeters - rider.alongMeters
            guard ahead <= Self.warnRadiusMeters else { continue }
            if ahead < bestDistance {
                bestDistance = ahead
                best = cam
            }
        }

        if let best {
            fired[best.id] = (camera: best, at: ridden)
        }
        return best
    }

    /// A camera this close to a section end point counts as that end's
    /// camera (OSM devices sit a few metres off the `to` node).
    static let sectionEndRadiusMeters: Double = 50

    /// `cameras` minus those at the end of a section being approached or
    /// ridden (`SpeedSectionTracker.endPoints`), so a section is announced
    /// once, at its start, and never again at its end.
    static func excludingSectionEnds(_ cameras: [Target],
                                     ends: [(lat: Double, lon: Double)]) -> [Target] {
        guard !ends.isEmpty else { return cameras }
        return cameras.filter { cam in
            !ends.contains {
                haversineMeters(lat1: cam.latitude, lon1: cam.longitude,
                                lat2: $0.lat, lon2: $0.lon) < sectionEndRadiusMeters
            }
        }
    }

    /// The voice was busy and dropped the warning for `camera` (from this
    /// tick): it is announced again as long as it is still ahead.
    mutating func notSpoken(_ camera: Target) {
        fired[camera.id] = nil
    }

    /// Forget all announced cameras (nav stopped or free ride). Next tick
    /// starts fresh so the same road can warn again.
    mutating func reset() {
        fired = [:]
    }

    // MARK: - Geometry (pure, testable)

    /// Great-circle distance in metres between two lat/lon points.
    static func haversineMeters(lat1: Double, lon1: Double,
                                lat2: Double, lon2: Double) -> Double {
        let earthRadius = 6_371_000.0
        let dLat = (lat2 - lat1) * .pi / 180
        let dLon = (lon2 - lon1) * .pi / 180
        let a = sin(dLat / 2) * sin(dLat / 2)
            + cos(lat1 * .pi / 180) * cos(lat2 * .pi / 180)
            * sin(dLon / 2) * sin(dLon / 2)
        let c = 2 * atan2(sqrt(a), sqrt(1 - a))
        return earthRadius * c
    }

    /// Initial bearing (degrees, 0 = north, clockwise) from point 1 to
    /// point 2 — the compass direction the rider must face to reach the
    /// camera.
    static func bearingDegrees(lat1: Double, lon1: Double,
                               lat2: Double, lon2: Double) -> Double {
        let phi1 = lat1 * .pi / 180
        let phi2 = lat2 * .pi / 180
        let dLon = (lon2 - lon1) * .pi / 180
        let y = sin(dLon) * cos(phi2)
        let x = cos(phi1) * sin(phi2) - sin(phi1) * cos(phi2) * cos(dLon)
        let deg = atan2(y, x) * 180 / .pi
        return (deg + 360).truncatingRemainder(dividingBy: 360)
    }

    /// Smallest absolute difference between two compass bearings, in
    /// [0, 180]. Handles the 350°↔10° wrap.
    static func angularDifference(_ a: Double, _ b: Double) -> Double {
        var diff = abs(a - b).truncatingRemainder(dividingBy: 360)
        if diff > 180 { diff = 360 - diff }
        return diff
    }
}

// MARK: - Road hazards

/// Pure "speak a road-hazard warning now?" decision for every road hazard
/// kind (`RoadHazard.Kind`). Fed once per nav tick with the rider
/// fix, the route ahead and the hazards on the route; returns the hazard to
/// announce, or nil. Rules:
///   - Distance ALONG the route, like the cameras, and only hazards within
///     `RoadHazard.maxLateralMeters` (15 m) of the line.
///   - Bumps at `bumpWarnMeters` (200 m: ~14 s at 50 km/h, the town speed
///     they sit at; earlier and the rider forgets it by the bump). The other
///     kinds at `warnMeters` (400 m, the camera distance): they sit on
///     90 km/h country roads, and a ford or a toll booth may need a stop.
///   - Cluster: a hazard within `clusterMeters` (150 m) of one of the same
///     kind already handled (spoken or silenced) is silent, so a series of
///     bumps, or the two nodes of a double-track crossing, is one callout.
///   - Towns: a bump within `bumpQuietMeters` (500 m) of the last SPOKEN bump
///     is silent too. A traffic-calmed street has a bump every 100–300 m; the
///     first callout says "bumps here", the dash triangles mark the rest.
///     Crossings and fords are rare and always spoken.
///   - `skipCrossingNear`: the node of a MapKit railroad step, whose own
///     prompt already says "caution, railway crossing"; crossings within
///     `clusterMeters` of it stay silent.
///   - A hazard is announced once, also across reroutes and leg changes
///     (the same set is handed again); it is forgotten once the rider is
///     `forgetMeters` (700 m = town rule + bump distance) from it, or when
///     the ride ends, so a later pass warns again.
/// `onTick` handles the silent ones itself; the one it returns only counts
/// once `didSpeak` is called, so a busy voice retries it on the next tick.
struct RoadHazardAnnouncer {
    static let bumpWarnMeters: Double = 200
    static let warnMeters: Double = 400
    static let clusterMeters: Double = 150
    static let bumpQuietMeters: Double = 500
    static let forgetMeters: Double = 700

    /// Spoken or silenced since the last `reset()`.
    private var handled: [RoadHazard] = []
    private var handledIDs: Set<Int64> = []
    private var lastSpokenBump: RoadHazard?

    mutating func reset() {
        handled = []
        handledIDs = []
        lastSpokenBump = nil
    }

    mutating func onTick(riderLat: Double, riderLon: Double,
                         routeAhead: [(lat: Double, lon: Double)],
                         hazards: [RoadHazard],
                         skipCrossingNear: (lat: Double, lon: Double)? = nil) -> RoadHazard? {
        // Only the first stretch: on a loop or out-and-back route the
        // return leg would otherwise claim a hazard on the way out. Counted
        // from the rider: `routeAhead` starts at the start of the rider's
        // segment, which on a long straight can be far behind.
        let intoSegment = routeAhead.first.map {
            RouteProjection.haversineMeters(lat1: $0.lat, lon1: $0.lon, lat2: riderLat, lon2: riderLon)
        } ?? 0
        let projection = RouteProjection(coords: routeAhead.map {
            RouteProjection.Point(latitude: $0.lat, longitude: $0.lon)
        }, trimmedTo: Self.warnMeters + 200 + intoSegment)
        guard projection.isUsable, riderLat.isFinite, riderLon.isFinite else { return nil }
        let rider = RouteProjection.Point(latitude: riderLat, longitude: riderLon)
        func meters(_ h: RoadHazard, _ lat: Double, _ lon: Double) -> Double {
            RouteProjection.haversineMeters(lat1: h.lat, lon1: h.lon, lat2: lat, lon2: lon)
        }
        if !handled.isEmpty {
            handled.removeAll { meters($0, riderLat, riderLon) > Self.forgetMeters }
            handledIDs = Set(handled.map(\.id))
        }
        if let b = lastSpokenBump, meters(b, riderLat, riderLon) > Self.forgetMeters { lastSpokenBump = nil }
        // The straight line is never longer than the road, so this cheap
        // cut drops nothing in range before the O(route) projection.
        let inRange = hazards.compactMap { h -> (RoadHazard, Double)? in
            guard !handledIDs.contains(h.id),
                  meters(h, riderLat, riderLon) <= Self.warnMeters,
                  let ahead = projection.alongRouteDistanceAhead(
                      rider: rider,
                      target: .init(id: h.id, latitude: h.lat, longitude: h.lon),
                      maxLateralMeters: RoadHazard.maxLateralMeters),
                  ahead <= (h.kind == .bump ? Self.bumpWarnMeters : Self.warnMeters)
            else { return nil }
            return (h, ahead)
        }.sorted { $0.1 < $1.1 }

        for (h, _) in inRange {
            let silent = handled.contains { $0.kind == h.kind && meters($0, h.lat, h.lon) <= Self.clusterMeters }
                || (h.kind == .bump
                    && lastSpokenBump.map { meters($0, h.lat, h.lon) <= Self.bumpQuietMeters } == true)
                || (h.kind == .levelCrossing
                    && skipCrossingNear.map { meters(h, $0.lat, $0.lon) <= Self.clusterMeters } == true)
            guard silent else { return h }
            handled.append(h)
            handledIDs.insert(h.id)
        }
        return nil
    }

    /// `h` (from `onTick`) was handed to the voice.
    mutating func didSpeak(_ h: RoadHazard) {
        handled.append(h)
        handledIDs.insert(h.id)
        if h.kind == .bump { lastSpokenBump = h }
    }
}

// MARK: - Average-speed sections

/// Pure "am I inside an average-speed section, and how fast have I gone"
/// state. Fed once per nav tick with the rider's fix and the route ahead;
/// returns a `Reading` while inside a section, nil otherwise (the dash
/// panel shows only inside a section).
///
/// Entry = a section's `from` point flips from "ahead on the route" to
/// "behind" between two ticks while its `to` is still ahead. That also
/// settles direction: the opposite carriageway's relation has `to` before
/// `from`, so it never qualifies (on an out-and-back: not before the way
/// back, which rides it). Exit = `to` is no longer ahead (passed, or the
/// rider left the route); its LATER pass, on the way back, doesn't count.
///
/// The average is a GPS estimate — distance along the route since `from`
/// over elapsed time — not what the enforcement cameras measure.
struct SpeedSectionTracker {

    struct Reading: Equatable {
        /// km/h since `from`. nil for the first seconds, when a 1 Hz fix
        /// can't give a meaningful average.
        let averageKmh: Double?
        let remainingMeters: Double
        let lengthMeters: Double
        /// Posted section limit from OSM; nil when the relation has none.
        let limitKmh: Int?
    }

    /// Only sections whose `from` is within this straight-line distance
    /// get projected each tick — keeps the tick cheap on long routes. With
    /// none, and not inside one, the polyline isn't touched at all.
    static let lookaheadMeters: Double = 2_000
    /// How much farther than on the last tick `to` may read and still be the
    /// same pass of it (GPS error, a short roll back).
    static let samePassSlackMeters: Double = 200
    /// Hide the average until this many seconds into the section.
    static let minElapsedSeconds: Double = 3

    private struct Approach { let section: SpeedSection; let fromAhead: Double; let toAhead: Double; let time: Date }
    private struct Inside { let section: SpeedSection; let length: Double; let start: Date; var remaining: Double }

    private var approaching: [Int64: Approach] = [:]
    private var inside: Inside?

    /// `to` points of the sections the rider is approaching (in the right
    /// direction) or inside, as of the last tick. The camera announcer skips
    /// cameras here: the section's start camera is the warning, the end one
    /// would be a second callout while the dash panel is already up.
    private(set) var endPoints: [(lat: Double, lon: Double)] = []

    mutating func reset() {
        approaching = [:]
        inside = nil
        endPoints = []
    }

    mutating func onTick(riderLat: Double, riderLon: Double, time: Date,
                         routeAhead: [(lat: Double, lon: Double)],
                         sections: [SpeedSection]) -> Reading? {
        let near = sections.filter {
            RouteProjection.haversineMeters(lat1: riderLat, lon1: riderLon,
                                            lat2: $0.fromLat, lon2: $0.fromLon) <= Self.lookaheadMeters
        }
        // Enough route to see `to` of every section in play; the road between
        // its ends winds, hence the factor.
        var longest = 0.0
        for s in near + [inside?.section].compactMap({ $0 }) {
            longest = max(longest, RouteProjection.haversineMeters(
                lat1: s.fromLat, lon1: s.fromLon, lat2: s.toLat, lon2: s.toLon))
        }
        guard inside != nil || !near.isEmpty,
              let rider = RouteProjection.RiderAhead(
                rider: .init(latitude: riderLat, longitude: riderLon), routeAhead: routeAhead,
                reach: Self.lookaheadMeters + 1_000 + 3 * longest)
        else {
            reset()
            return nil
        }
        func passes(_ lat: Double, _ lon: Double) -> [RouteProjection.Projection] {
            rider.passes(of: .init(latitude: lat, longitude: lon),
                         maxLateralMeters: SpeedCameraAnnouncer.maxLateralOffsetMeters)
        }

        // Exit first, so a section starting exactly where this one ends
        // can be entered on the same tick.
        if let cur = inside {
            let limit = rider.alongMeters + cur.remaining + Self.samePassSlackMeters
            let to = RouteProjection.firstPass(
                passes(cur.section.toLat, cur.section.toLon).filter { $0.alongMeters <= limit })
            if let to {
                inside?.remaining = to.alongMeters - rider.alongMeters
            } else {
                inside = nil
            }
        }

        // Keep tracking approaches even while inside, for the same reason.
        var next: [Int64: Approach] = [:]
        for s in near where s.id != inside?.section.id {
            guard let to = RouteProjection.firstPass(passes(s.toLat, s.toLon)) else { continue }
            let toAhead = to.alongMeters - rider.alongMeters
            // The section starts at the last pass of `from` before that `to`.
            let froms = passes(s.fromLat, s.fromLon).filter { $0.alongMeters < to.alongMeters }
            if let from = RouteProjection.firstPass(froms.reversed()) {
                next[s.id] = Approach(section: s, fromAhead: from.alongMeters - rider.alongMeters,
                                      toAhead: toAhead, time: time)
            } else if inside == nil, let prev = approaching[s.id],
                      toAhead <= prev.toAhead + Self.samePassSlackMeters {
                // Crossed `from` since the last tick. Interpolate the
                // crossing time from the distance covered so the first
                // averages aren't skewed by up to a tick of latency.
                let covered = prev.toAhead - toAhead
                let frac = covered > 0 ? min(1, prev.fromAhead / covered) : 1
                inside = Inside(
                    section: s,
                    length: prev.toAhead - prev.fromAhead,
                    start: prev.time.addingTimeInterval(time.timeIntervalSince(prev.time) * frac),
                    remaining: toAhead)
            }
        }
        approaching = next
        endPoints = (approaching.values.map(\.section) + [inside?.section].compactMap { $0 })
            .map { (lat: $0.toLat, lon: $0.toLon) }

        guard let cur = inside else { return nil }
        let elapsed = time.timeIntervalSince(cur.start)
        let travelled = max(0, cur.length - cur.remaining)
        return Reading(
            averageKmh: elapsed >= Self.minElapsedSeconds ? travelled / elapsed * 3.6 : nil,
            remainingMeters: cur.remaining,
            lengthMeters: cur.length,
            limitKmh: cur.section.maxspeedKmh)
    }
}

// MARK: - Speed-limit warning

/// Pure "speak the speed limit now?" decision, fed once per tick with the
/// sign's number (display unit, nil = no sign this tick) and the renderer's
/// over-limit state. Says it once per over-limit episode:
///   - only after `overTicksNeeded` over ticks in a row (one GPS spike is quiet);
///   - an episode ends only after `rearmSeconds` back under the limit;
///   - a posted limit other than the one last spoken is news and speaks
///     again (after its own over ticks), but a one-fix flicker to another
///     limit and back does not repeat the warning;
///   - never two warnings within `cooldownSeconds`.
/// A tick without a sign keeps the episode but restarts both counts, so the
/// gap counts as neither over nor under time. `shouldSpeak` doesn't consume
/// the warning: call `didSpeak(limit:now:)` once the phrase was handed to
/// the voice, else the next over tick asks again.
struct SpeedLimitWarner {
    static let overTicksNeeded = 2
    static let rearmSeconds: TimeInterval = 10
    static let cooldownSeconds: TimeInterval = 60

    private var armed = true
    private var lastLimit: Int?
    private var spokenLimit: Int?
    private var overTicks = 0
    private var underSince: Date?
    private var lastSpoken: Date?

    mutating func shouldSpeak(limit: Int?, over: Bool, now: Date) -> Bool {
        guard let limit else {
            overTicks = 0
            underSince = nil
            return false
        }
        if limit != lastLimit {
            lastLimit = limit
            // A new limit needs its own two over ticks: one wrong map-match
            // (a 50 slip road for one fix at an interchange) must not speak.
            overTicks = 0
        }
        guard over else {
            overTicks = 0
            let since = underSince ?? now
            underSince = since
            if now.timeIntervalSince(since) >= Self.rearmSeconds { armed = true }
            return false
        }
        underSince = nil
        overTicks = min(overTicks + 1, Self.overTicksNeeded)
        // Armed again after `rearmSeconds` under the limit; a limit other
        // than the one spoken is news in the same episode. Flickering to a
        // wrong limit for one fix and back leaves `spokenLimit` unchanged,
        // so it never repeats the warning.
        guard armed || limit != spokenLimit, overTicks >= Self.overTicksNeeded else { return false }
        if let lastSpoken, now.timeIntervalSince(lastSpoken) < Self.cooldownSeconds {
            return false
        }
        return true
    }

    /// The warning was spoken: end the episode and start the cooldown.
    mutating func didSpeak(limit: Int, now: Date) {
        armed = false
        spokenLimit = limit
        lastSpoken = now
    }
}
