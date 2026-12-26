//
//  RouteProjection.swift
//  TripperDashPP
//
//  Along-route geometry so a speed-camera warning fires by DISTANCE ALONG
//  THE ROUTE, not by an as-the-crow-flies cone from the rider's GPS
//  heading. `SpeedSectionTracker` uses the same projection to decide
//  whether a section's `from` / `to` point is still ahead.
//
//  ── The problem it solves ─────────────────────────────────────────────
//
//  `SpeedCameraAnnouncer.onTick` decides "is this camera ahead?" with a
//  75° heading cone and measures proximity with a straight-line haversine
//  (it is now only the fallback when no route polyline is known). That
//  breaks on a sharp bend: a camera 300 m further along the road, but
//  sitting just past a hairpin, lies >75° off the rider's current heading
//  (the road doubles back), so the cone REJECTS it — the rider gets no
//  warning, or a late one only once the bend straightens out. Conversely a
//  camera on a parallel road the route never takes can fall INSIDE the cone
//  and warn spuriously.
//
//  ── The fix ──────────────────────────────────────────────────────────
//
//  When navigation is active we know the route polyline
//  (`SpeedCameraAnnouncer.onTickAlongRoute`). We project both
//  the rider and each camera onto that polyline and compare their
//  ALONG-ROUTE arc positions:
//
//    * A camera is "ahead" iff its projected arc-length is greater than the
//      rider's projected arc-length (it lies further down the route).
//    * Its warning distance is the arc-length BETWEEN the two projections
//      (sum of segment lengths along the polyline), never the straight
//      line. So the camera past the hairpin is correctly reported as ~300 m
//      ahead and warns on time.
//    * A camera whose nearest point on the route is far from the camera
//      itself (i.e. it isn't really on this road — a parallel-road false
//      positive) is rejected by an off-route lateral gate.
//
//  This whole type is PURE: plain `Double` lat/lon, no CoreLocation /
//  MapKit, so it unit-tests headless exactly like
//  `SpeedCameraAnnouncer`. `ActiveNavLoop` passes the navigator's
//  route-ahead coordinates as plain `(lat, lon)` tuples and
//  `SpeedCameraAnnouncer` / `SpeedSectionTracker` turn them into `[Point]`.
//
//  ── Performance ──────────────────────────────────────────────────────
//
//  Projecting a point onto the polyline is O(segments), and a long ride's
//  route has thousands of them (the later legs of a plan included), so the
//  camera and section checks must not project every target onto all of it
//  every second. `RiderAhead` places the rider once, on the first segment
//  (the caller passes `routeAheadCoordinates`, which starts at the rider's
//  current segment), and looks only at the next stretch; its callers drop
//  targets out of straight-line range first. Follow track
//  projects the rider onto a WHOLE saved track (thousands of points) once
//  per fix: still O(segments); window it around the last match if that
//  ever shows in the main-actor timing.
//

import Foundation

/// Pure along-route projector. Value type, no shared state — build one from
/// the current route polyline each tick (cheap) and query it.
struct RouteProjection {

    /// A plain lat/lon point — the polyline vertices and the query points.
    /// Kept free of CoreLocation so the whole type is off-device testable.
    struct Point: Equatable {
        let latitude: Double
        let longitude: Double
        init(latitude: Double, longitude: Double) {
            self.latitude = latitude
            self.longitude = longitude
        }
    }

    /// The result of projecting a query point onto the polyline.
    struct Projection: Equatable {
        /// Arc-length (metres) from the polyline START to the projected
        /// point, measured along the polyline.
        let alongMeters: Double
        /// Straight-line distance (metres) from the query point to its
        /// nearest point ON the polyline — the "how far off the route is
        /// this" lateral offset, used to reject points that aren't on it.
        let lateralMeters: Double
        /// That nearest point on the polyline (the foot of the perpendicular,
        /// or a segment end): where a circle growing round the query point
        /// first touches the line.
        let nearest: Point
    }

    /// Polyline vertices in order. Two or more points make a usable route.
    private let coords: [Point]
    /// Cumulative arc-length up to each vertex, `cumulative[i]` = metres
    /// from `coords[0]` to `coords[i]`. Precomputed once so a projection is
    /// a single pass with O(1) arc-length lookup per segment.
    private let cumulative: [Double]

    /// Build from an ordered polyline, optionally cut after the first vertex
    /// at or past `maxMeters` along it (bounds the cost on a long track).
    /// Fewer than two points yields an empty projector whose `project`
    /// always returns nil (the caller then falls back to the cone logic).
    init(coords: [Point], trimmedTo maxMeters: Double = .infinity) {
        var kept: [Point] = []
        var cum: [Double] = []
        for p in coords {
            if let last = kept.last {
                cum.append(cum[cum.count - 1] + Self.haversineMeters(
                    lat1: last.latitude, lon1: last.longitude, lat2: p.latitude, lon2: p.longitude))
            } else {
                cum.append(0)
            }
            kept.append(p)
            if cum[cum.count - 1] >= maxMeters { break }
        }
        self.coords = kept
        self.cumulative = cum
    }

    /// Whether this projector has a usable polyline (≥ 2 points).
    var isUsable: Bool { coords.count >= 2 }

    /// Total polyline length in metres.
    var totalMeters: Double { cumulative.last ?? 0 }

    /// Project `p` onto the polyline: find the nearest point across all
    /// segments and return its along-route arc-length plus the lateral
    /// offset. Returns nil when the polyline is unusable (< 2 points).
    /// `alongRange` limits it to the segments overlapping that arc-length
    /// window, so a return leg or a switchback outside it can't win.
    func project(_ p: Point, alongRange: ClosedRange<Double>? = nil) -> Projection? {
        guard coords.count >= 2 else { return nil }

        var bestLateral = Double.infinity
        var bestAlong = 0.0
        var bestFoot = coords[0]

        for i in 0..<(coords.count - 1) {
            if let r = alongRange, cumulative[i + 1] < r.lowerBound || cumulative[i] > r.upperBound { continue }
            let a = coords[i]
            let b = coords[i + 1]
            // Project onto segment a→b in a local equirectangular plane
            // (metres) centred on `a`. Good to sub-metre over the short
            // segments a road polyline uses; avoids full geodesics.
            let (t, foot) = Self.projectOntoSegment(p: p, a: a, b: b)
            let lateral = Self.haversineMeters(
                lat1: p.latitude, lon1: p.longitude,
                lat2: foot.latitude, lon2: foot.longitude)
            if lateral < bestLateral {
                bestLateral = lateral
                bestFoot = foot
                let segLen = cumulative[i + 1] - cumulative[i]
                bestAlong = cumulative[i] + t * segLen
            }
        }

        return Projection(alongMeters: bestAlong, lateralMeters: bestLateral, nearest: bestFoot)
    }

    // MARK: - Follow track: the line back to the track

    /// The dashed line back to a followed track shows once the rider is
    /// over `backLineShowMeters` off it and goes under `backLineHideMeters`;
    /// in between it stays as it was, so it doesn't blink on the edge.
    static let backLineShowMeters = 100.0
    static let backLineHideMeters = 50.0

    static func backLineVisible(lateralMeters: Double, wasVisible: Bool) -> Bool {
        wasVisible ? lateralMeters >= backLineHideMeters : lateralMeters > backLineShowMeters
    }

    // MARK: - Along-route camera selection

    /// A camera reduced to the primitives this projector needs.
    struct Target: Equatable {
        let id: Int64
        let latitude: Double
        let longitude: Double
        init(id: Int64, latitude: Double, longitude: Double) {
            self.id = id
            self.latitude = latitude
            self.longitude = longitude
        }
    }

    /// Along-route distance (metres) from `rider` to `target`, or nil when
    /// the target is not usefully ahead on THIS route. Returns nil if:
    ///   * the polyline is unusable (< 2 points),
    ///   * the target projects further than `maxLateralMeters` off the
    ///     route (it's on a different road — a false positive), or
    ///   * the target's arc-length is at or behind the rider's (already
    ///     passed).
    /// Otherwise returns `targetAlong - riderAlong`, the true remaining
    /// distance along the road.
    func alongRouteDistanceAhead(rider: Point,
                                 target: Target,
                                 maxLateralMeters: Double) -> Double? {
        guard let riderProj = project(rider) else { return nil }
        let targetPoint = Point(latitude: target.latitude, longitude: target.longitude)
        guard let targetProj = project(targetPoint) else { return nil }
        guard targetProj.lateralMeters <= maxLateralMeters else { return nil }
        let ahead = targetProj.alongMeters - riderProj.alongMeters
        guard ahead > 0 else { return nil }
        return ahead
    }

    // MARK: - Passes (loops, out-and-back)

    /// The nearest point of EVERY separate stretch of the polyline that goes
    /// by `p` within `maxLateralMeters`, in riding order. A loop or an
    /// out-and-back passes the same camera twice; `project` keeps only one of
    /// the two, and not always the one the rider reaches first.
    func passes(of p: Point, alongRange: ClosedRange<Double>? = nil,
                maxLateralMeters: Double) -> [Projection] {
        guard coords.count >= 2 else { return [] }
        var out: [Projection] = []
        var current: Projection?
        for i in 0..<(coords.count - 1) {
            if let r = alongRange {
                if cumulative[i] > r.upperBound { break }
                if cumulative[i + 1] < r.lowerBound { continue }
            }
            let (t, foot) = Self.projectOntoSegment(p: p, a: coords[i], b: coords[i + 1])
            let lateral = Self.haversineMeters(lat1: p.latitude, lon1: p.longitude,
                                               lat2: foot.latitude, lon2: foot.longitude)
            guard lateral <= maxLateralMeters else {
                if let done = current { out.append(done) }
                current = nil
                continue
            }
            if lateral < current?.lateralMeters ?? .infinity {
                current = Projection(alongMeters: cumulative[i] + t * (cumulative[i + 1] - cumulative[i]),
                                     lateralMeters: lateral, nearest: foot)
            }
        }
        if let current { out.append(current) }
        return out
    }

    /// The first of `passes`, unless a later one is clearly nearer: a camera
    /// on the far leg of a hairpin is also within the lateral gate of the
    /// near leg, but it stands on the far one.
    static let clearlyNearerMeters = 25.0
    static func firstPass(_ passes: [Projection]) -> Projection? {
        var best: Projection?
        for p in passes {
            guard let b = best else { best = p; continue }
            if p.lateralMeters <= b.lateralMeters - clearlyNearerMeters { best = p }
        }
        return best
    }

    /// The rider placed once on the route ahead, and the next `reach` metres
    /// of it. The rider is on the FIRST segment (the navigator's cursor, which
    /// only moves forward), so a return leg next to them can't pull them past
    /// everything in between. Over `onLineMeters` off it (the cursor stands
    /// still, e.g. after a GPS gap) they are looked up on the whole line.
    struct RiderAhead {
        /// Along-route metres of the rider; a pass at `alongMeters` + d is d ahead.
        let alongMeters: Double
        private let line: RouteProjection
        private let reach: Double

        init?(rider: Point, routeAhead: [(lat: Double, lon: Double)], reach: Double,
              onLineMeters: Double = 60) {
            guard let head = routeAhead.first, routeAhead.count >= 2,
                  rider.latitude.isFinite, rider.longitude.isFinite else { return nil }
            let points = routeAhead.map { Point(latitude: $0.lat, longitude: $0.lon) }
            // The first segment can start far behind the rider.
            let into = RouteProjection.haversineMeters(lat1: head.lat, lon1: head.lon,
                                                       lat2: rider.latitude, lon2: rider.longitude)
            let near = RouteProjection(coords: points, trimmedTo: into + reach)
            if let p = near.project(rider, alongRange: 0...0), p.lateralMeters <= onLineMeters {
                self.line = near
                self.alongMeters = p.alongMeters
            } else {
                let whole = RouteProjection(coords: points)
                let found = RouteProjection.firstPass(whole.passes(of: rider, maxLateralMeters: onLineMeters))
                guard let p = found ?? whole.project(rider) else { return nil }
                self.line = whole
                self.alongMeters = p.alongMeters
            }
            self.reach = reach
        }

        /// `RouteProjection.passes`, only those ahead of the rider within `reach`.
        func passes(of p: Point, maxLateralMeters: Double) -> [Projection] {
            line.passes(of: p, alongRange: alongMeters...(alongMeters + reach), maxLateralMeters: maxLateralMeters)
                .filter { $0.alongMeters > alongMeters }
        }
    }

    // MARK: - Along-route stop pick (Fuel)

    /// Points every `step` metres along the polyline, from `rider` out to
    /// `horizon` metres ahead (or the polyline's end), plus that end point
    /// when the last step stops over 1.5 km short of it (a 2 km circle
    /// covers the rest). Each comes with its along-route metres. Empty when
    /// the polyline is unusable. The rider is anchored on the FIRST segment
    /// only: the caller passes the route ahead, so the head is where they
    /// are, and a return leg passing by can't pull them forward.
    func pointsAhead(of rider: Point, every step: Double, upTo horizon: Double) -> [(along: Double, point: Point)] {
        guard let start = project(rider, alongRange: 0...0)?.alongMeters, step > 0 else { return [] }
        let end = min(start + horizon, totalMeters)
        var alongs = Array(stride(from: start, through: end, by: step))
        if let last = alongs.last, end - last > 1_500 { alongs.append(end) }
        var out: [(along: Double, point: Point)] = []
        var i = 0
        for s in alongs {
            while i < coords.count - 2, cumulative[i + 1] < s { i += 1 }
            let a = coords[i], b = coords[i + 1]
            let seg = cumulative[i + 1] - cumulative[i]
            let t = seg > 0 ? (s - cumulative[i]) / seg : 0
            out.append((s, Point(latitude: a.latitude + t * (b.latitude - a.latitude),
                                 longitude: a.longitude + t * (b.longitude - a.longitude))))
        }
        return out
    }

    /// Index of the candidate nearest AHEAD of `rider` along the route, or
    /// nil when none is ahead within `maxLateralMeters` of it. Cost = along-
    /// route distance + `detourFactor` × lateral offset (there and back).
    /// The rider is anchored on the first segment (see `pointsAhead`) and
    /// candidates are projected only onto `window` (along-route metres), so
    /// a station behind the rider can't snap to a return leg.
    /// ponytail: the lateral offset is a straight-line proxy for the detour —
    /// it can't see a station on the opposite motorway carriageway or behind
    /// a river; an MKDirections ETA per candidate if riders hit that.
    func bestAhead(of rider: Point, among candidates: [Point],
                   within window: ClosedRange<Double> = -Double.infinity ... Double.infinity,
                   maxLateralMeters: Double, detourFactor: Double = 2) -> Int? {
        guard let r = project(rider, alongRange: 0...0) else { return nil }
        var best: (index: Int, cost: Double)?
        for (i, c) in candidates.enumerated() {
            guard let p = project(c, alongRange: window), p.lateralMeters <= maxLateralMeters,
                  p.alongMeters > r.alongMeters else { continue }
            let cost = p.alongMeters - r.alongMeters + detourFactor * p.lateralMeters
            if cost < best?.cost ?? .infinity { best = (i, cost) }
        }
        return best?.index
    }

    // MARK: - Geometry (pure)

    /// Great-circle distance in metres. Same formula as
    /// `SpeedCameraAnnouncer.haversineMeters`; duplicated here so the type
    /// is self-contained and independently testable.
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

    /// Project point `p` onto segment `a`→`b` in a local equirectangular
    /// plane (x = east metres, y = north metres) centred on `a`. Returns
    /// the clamped parameter `t` ∈ [0, 1] (0 = at `a`, 1 = at `b`) and the
    /// foot of the perpendicular back in lat/lon. Equirectangular is exact
    /// enough over the tens-of-metres segments a road polyline uses.
    static func projectOntoSegment(p: Point, a: Point, b: Point) -> (t: Double, foot: Point) {
        let mPerDegLat = 111_320.0
        let mPerDegLon = 111_320.0 * cos(a.latitude * .pi / 180)

        let ax = 0.0, ay = 0.0
        let bx = (b.longitude - a.longitude) * mPerDegLon
        let by = (b.latitude - a.latitude) * mPerDegLat
        let px = (p.longitude - a.longitude) * mPerDegLon
        let py = (p.latitude - a.latitude) * mPerDegLat

        let dx = bx - ax, dy = by - ay
        let segLenSq = dx * dx + dy * dy
        var t = 0.0
        if segLenSq > 0 {
            t = ((px - ax) * dx + (py - ay) * dy) / segLenSq
            t = max(0, min(1, t))
        }
        let footX = ax + t * dx
        let footY = ay + t * dy
        let footLon = a.longitude + footX / mPerDegLon
        let footLat = a.latitude + footY / mPerDegLat
        return (t, Point(latitude: footLat, longitude: footLon))
    }
}
