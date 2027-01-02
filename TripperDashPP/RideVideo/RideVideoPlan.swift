//
//  RideVideoPlan.swift
//  TripperDashPP
//
//  The part of a ride video that is pure maths: the track it shows, when what
//  happens, where the camera is and where a photo belongs. Drawing is in
//  `RideVideoRenderer`.
//

import CoreGraphics
import CoreLocation
import Foundation
import simd

nonisolated struct RideVideoOptions: Sendable, Equatable {
    nonisolated enum Stat: String, CaseIterable, Identifiable, Sendable {
        case distance, movingTime, ascent, averageSpeed, maxSpeed
        var id: String { rawValue }
        var label: String {
            switch self {
            case .distance:     return "Distance"
            case .movingTime:   return "Moving time"
            case .ascent:       return "Ascent"
            case .averageSpeed: return "Average speed"
            case .maxSpeed:     return "Max speed"
            }
        }
    }

    nonisolated enum Look: String, CaseIterable, Identifiable, Sendable {
        case rider, satellite
        var id: String { rawValue }
        var label: String { self == .rider ? "Rider" : "Satellite" }
    }

    var title = "My ride"
    var look = Look.rider
    /// Max speed only when the rider asks for it: the video is for sharing.
    var stats: Set<Stat> = [.distance, .movingTime, .ascent, .averageSpeed]
    /// Leave out the surroundings of the start and the finish (home). Off: the
    /// rider sees the whole ride unless they ask.
    var hidesEnds = false
    var imperial = false
    var useCommaDecimal = false
    var is24Hour = true
}

/// Metres east / north of the ride's first point, on the same projection as
/// the map tiles.
nonisolated struct RideVideoWorld: Sendable {
    private let origin: (x: Double, y: Double)
    /// Metres the whole Mercator square is wide, at the ride's latitude.
    let size: Double

    init(origin c: CLLocationCoordinate2D) {
        origin = WebMercator.tile(for: c, zoom: 0)
        size = 40_075_016.686 * cos(c.latitude * .pi / 180)
    }

    func point(_ c: CLLocationCoordinate2D) -> SIMD2<Double> {
        let t = WebMercator.tile(for: c, zoom: 0)
        return SIMD2((t.x - origin.x) * size, (origin.y - t.y) * size)
    }

    /// North-west corner and side of a map tile.
    func tile(z: Int, x: Int, y: Int) -> (corner: SIMD2<Double>, side: Double) {
        let n = Double(1 << z)
        return (SIMD2((Double(x) / n - origin.x) * size, (origin.y - Double(y) / n) * size), size / n)
    }

    /// The tile at `p`, as a fractional address.
    func address(_ p: SIMD2<Double>, zoom: Int) -> (x: Double, y: Double) {
        let n = Double(1 << zoom)
        return ((p.x / size + origin.x) * n, (origin.y - p.y / size) * n)
    }
}

/// The ride as `count` evenly spaced points. A place on it is a fraction 0…1.
nonisolated struct RideVideoTrack: Sendable {
    static let count = 2000
    /// Hidden around the start and the finish, or this part of a short ride:
    /// at least this much, up to `hiddenSpread` times more. How much differs
    /// at each end and from ride to ride, or two circles around the ends of
    /// the line would cross at the rider's home.
    static let hiddenRadius = 1000.0
    static let hiddenShare = 0.15
    static let hiddenSpread = 0.6
    /// The first fix can be an old one, from wherever the app was last used.
    static let staleGap = 60.0

    let world: RideVideoWorld
    let hidesEnds: Bool
    let points: [SIMD2<Double>]
    /// Which piece each point is in: hiding the rider's home can cut the ride
    /// into several. Nothing is drawn between two.
    let pieces: [Int]
    let altitudes: [Double]
    let times: [Date]
    /// Share of the moving time up to each point.
    let moved: [Double]
    /// Metres.
    let length: Double

    /// nil = nothing to show: no track, or a ride that never got away from
    /// the hidden surroundings of its start and finish.
    init?(_ ride: RideStats, hidesEnds: Bool) {
        var raw: [RideStats.TrackPoint] = []
        for p in ride.trackPoints where CLLocationCoordinate2DIsValid(.init(latitude: p.latitude, longitude: p.longitude)) {
            if let last = raw.last {                        // a GPS jump, as in `RideStats`
                let dt = p.timestamp.timeIntervalSince(last.timestamp)
                guard dt > 0, Self.meters(last, p) / dt <= RideStats.teleportSpeedMps else { continue }
            }
            raw.append(p)
        }
        while raw.count > 1, raw[1].timestamp.timeIntervalSince(raw[0].timestamp) > Self.staleGap { raw.removeFirst() }
        guard raw.count > 1 else { return nil }
        var starts: Set<Int> = []
        if hidesEnds {
            let total = zip(raw, raw.dropFirst()).reduce(0) { $0 + Self.meters($1.0, $1.1) }
            (raw, starts) = Self.hideEnds(raw, within: min(Self.hiddenRadius, total * Self.hiddenShare))
            guard raw.count > 1 else { return nil }
        }

        let world = RideVideoWorld(origin: .init(latitude: raw[0].latitude, longitude: raw[0].longitude))
        let path = raw.map { world.point(.init(latitude: $0.latitude, longitude: $0.longitude)) }
        var along = [0.0], moving = [0.0]
        for i in 1..<raw.count {
            along.append(along[i - 1] + (starts.contains(i) ? 0 : simd_distance(path[i - 1], path[i])))
            let dt = raw[i].timestamp.timeIntervalSince(raw[i - 1].timestamp)
            let speed = raw[i].speedMps >= 0 ? raw[i].speedMps : simd_distance(path[i - 1], path[i]) / dt
            moving.append(moving[i - 1] + (speed >= RideStats.movingThresholdMps ? min(dt, RideStats.maxStepSeconds) : 0))
        }
        guard let length = along.last, length > RideHistoryStore.minimumDistanceMeters,
              let allMoving = moving.last else { return nil }

        var points: [SIMD2<Double>] = [], altitudes: [Double] = [], times: [Date] = [], moved: [Double] = [], pieces: [Int] = []
        var j = 0, piece = 0
        for i in 0...Self.count {
            let s = length * Double(i) / Double(Self.count)
            while j < raw.count - 2, along[j + 1] < s {
                j += 1
                if starts.contains(j) { piece += 1 }
            }
            pieces.append(piece)
            let f = min(1, max(0, (s - along[j]) / max(0.001, along[j + 1] - along[j])))
            points.append(path[j] + (path[j + 1] - path[j]) * f)
            altitudes.append(raw[j].altitude + (raw[j + 1].altitude - raw[j].altitude) * f)
            times.append(raw[j].timestamp.addingTimeInterval(raw[j + 1].timestamp.timeIntervalSince(raw[j].timestamp) * f))
            moved.append(allMoving > 0 ? (moving[j] + (moving[j + 1] - moving[j]) * f) / allMoving : s / length)
        }
        self.world = world
        self.hidesEnds = hidesEnds
        self.points = points
        self.pieces = pieces
        self.altitudes = Self.smooth(altitudes, 12)
        self.times = times
        self.moved = moved
        self.length = length
    }

    /// What is left of the ride away from its start and finish, also when it
    /// comes by them on the way, and where each piece after the first begins.
    private static func hideEnds(_ ride: [RideStats.TrackPoint], within least: Double) -> ([RideStats.TrackPoint], Set<Int>) {
        let first = ride[0], last = ride[ride.count - 1]
        let away = ride.map { min(meters(first, $0), meters(last, $0)) }
        // Random to a viewer, the same each time for one ride. SplitMix64: each
        // radius has to tell nothing about the next, or the cut ends together
        // give home away. The exact place is what makes the seed unguessable.
        var n = first.latitude.bitPattern ^ (first.longitude.bitPattern &* 0x9E37_79B9_7F4A_7C15) ^ first.timestamp.timeIntervalSince1970.bitPattern
        func radius() -> Double {
            n &+= 0x9E37_79B9_7F4A_7C15
            var z = n
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            z ^= z >> 31
            return least * (1 + hiddenSpread * Double(z >> 11) / Double(UInt64(1) << 53))
        }
        var out: [RideStats.TrackPoint] = [], starts: Set<Int> = [], i = 0
        while let from = ride.indices[i...].first(where: { away[$0] > least }) {
            let end = ride.indices[from...].first { away[$0] <= least } ?? ride.count
            i = end
            let head = radius(), tail = radius()
            guard let a = (from..<end).first(where: { away[$0] > head }), let b = (from..<end).last(where: { away[$0] > tail }), a < b else { continue }
            if !out.isEmpty { starts.insert(out.count) }
            out += ride[a...b]
        }
        return (out, starts)
    }

    private static func meters(_ a: RideStats.TrackPoint, _ b: RideStats.TrackPoint) -> Double {
        PolylineMath.haversine(.init(latitude: a.latitude, longitude: a.longitude),
                                    .init(latitude: b.latitude, longitude: b.longitude))
    }

    /// Bell-shaped moving average over ±`window` values.
    static func smooth(_ v: [Double], _ window: Int) -> [Double] {
        let step = max(1, window / 16)
        let weights = stride(from: -window, through: window, by: step).map { (at: $0, w: exp(-4.5 * pow(Double($0) / Double(window), 2))) }
        let sum = weights.reduce(0) { $0 + $1.w }
        return v.indices.map { i in
            weights.reduce(0) { $0 + v[min(v.count - 1, max(0, i + $1.at))] * $1.w } / sum
        }
    }

    static func value(_ v: [Double], at fraction: Double) -> Double {
        let x = min(1, max(0, fraction)) * Double(v.count - 1), i = min(v.count - 2, Int(x))
        return v[i] + (v[i + 1] - v[i]) * (x - Double(i))
    }

    func point(at fraction: Double) -> SIMD2<Double> {
        let x = min(1, max(0, fraction)) * Double(points.count - 1), i = min(points.count - 2, Int(x))
        guard pieces[i] == pieces[i + 1] else { return points[i] }
        return points[i] + (points[i + 1] - points[i]) * (x - Double(i))
    }

    func time(at fraction: Double) -> Date {
        times[Int((min(1, max(0, fraction)) * Double(times.count - 1)).rounded())]
    }

    /// Where a photo belongs: when it was taken, else where. nil = neither
    /// fits this ride, so the rider has to say.
    func fraction(takenAt date: Date?, near coordinate: CLLocationCoordinate2D?) -> Double? {
        if let date, let first = times.first, let last = times.last,
           date >= first.addingTimeInterval(-Self.slack), date <= last.addingTimeInterval(Self.slack) {
            let i = times.firstIndex { $0 >= date } ?? times.count - 1
            return Double(i) / Double(times.count - 1)
        }
        guard let coordinate, CLLocationCoordinate2DIsValid(coordinate) else { return nil }
        let p = world.point(coordinate)
        guard let i = points.indices.min(by: { simd_distance_squared(points[$0], p) < simd_distance_squared(points[$1], p) }),
              simd_distance(points[i], p) <= Self.nearMeters else { return nil }
        return Double(i) / Double(points.count - 1)
    }

    /// A photo taken while getting ready or after parking, or in the hidden part.
    static let slack = 15 * 60.0
    static let nearMeters = 1000.0
}

/// What happens when. The whole ride takes the same time however long it was.
nonisolated struct RideVideoTimeline: Sendable {
    static let fps = 30
    static let intro = 4.6, ride = 17.0, hold = 1.9, outro = 5.6

    nonisolated struct Moment: Equatable, Sendable {
        /// Place on the ride.
        var fraction: Double
        /// The photo being shown and how far through its `hold`.
        var photo: Int?
        var photoProgress = 0.0
        /// Seconds since the finish.
        var ended: Double?
    }

    /// Where the photos are, in riding order.
    let stops: [Double]
    private let legs: [(from: Double, to: Double, seconds: Double)]

    init(stops: [Double]) {
        self.stops = stops.sorted()
        let marks = [0] + self.stops + [1]
        legs = zip(marks, marks.dropFirst()).map { ($0, $1, max(($1 - $0) * Self.ride, $1 > $0 ? 0.5 : 0)) }
    }

    var finish: Double { Self.intro + legs.reduce(0) { $0 + $1.seconds } + Double(stops.count) * Self.hold }
    var duration: Double { finish + Self.outro }
    var frames: Int { Int((duration * Double(Self.fps)).rounded()) }

    func moment(at time: Double) -> Moment {
        var t = time - Self.intro
        guard t > 0 else { return Moment(fraction: 0) }
        for (i, leg) in legs.enumerated() {
            if t < leg.seconds {
                let x = t / leg.seconds
                return Moment(fraction: leg.from + (leg.to - leg.from) * (0.55 * x + 0.45 * Self.ease(x)))
            }
            t -= leg.seconds
            guard i < stops.count else { break }
            if t < Self.hold { return Moment(fraction: leg.to, photo: i, photoProgress: t / Self.hold) }
            t -= Self.hold
        }
        return Moment(fraction: 1, ended: t)
    }

    /// 0…1 with a soft start and end.
    static func ease(_ x: Double) -> Double { let x = min(1, max(0, x)); return x * x * (3 - 2 * x) }
}

/// Looks at `center` from `distance` away.
nonisolated struct RideVideoCamera: Sendable {
    static let frame = CGSize(width: 1080, height: 1920)
    /// Half the frame at distance 1.
    static let tanY = 1.0 / 3, tanX = tanY * 1080 / 1920
    /// Camera distance that shows one metre across the frame.
    static let distancePerWidth = 0.5 / tanX

    /// Metres of ground across the middle of the frame.
    var width: Double
    var center: SIMD3<Double>
    /// Radians: 0 = straight down / north.
    var pitch: Double, bearing: Double

    var distance: Double { width * Self.distancePerWidth }
    var forward: SIMD3<Double> { SIMD3(sin(pitch) * sin(bearing), sin(pitch) * cos(bearing), -cos(pitch)) }
    var right: SIMD3<Double> { SIMD3(cos(bearing), -sin(bearing), 0) }
    var up: SIMD3<Double> { simd_cross(right, forward) }
    var eye: SIMD3<Double> { center - forward * distance }
    var near: Double { distance * 0.03 }
    var far: Double { distance * 12 }

    /// Pixels from the top left; nil = behind the camera.
    func project(_ p: SIMD3<Double>) -> CGPoint? {
        let d = p - eye, z = simd_dot(d, forward)
        guard z > near else { return nil }
        return CGPoint(x: (simd_dot(d, right) / (z * Self.tanX) + 1) / 2 * Self.frame.width,
                       y: (1 - simd_dot(d, up) / (z * Self.tanY)) / 2 * Self.frame.height)
    }

    /// World → Metal clip space (depth 0…1).
    var matrix: simd_float4x4 {
        let e = eye, r = right / Self.tanX, u = up / Self.tanY, f = forward, k = far / (far - near)
        func row(_ v: SIMD3<Double>, _ add: Double) -> SIMD4<Float> {
            SIMD4(Float(v.x), Float(v.y), Float(v.z), Float(add - simd_dot(v, e)))
        }
        return simd_float4x4(rows: [row(r, 0), row(u, 0), row(f * k, -near * k), row(f, 0)])
    }

    /// Whether any of the box can be in the picture.
    func sees(min a: SIMD3<Double>, max b: SIMD3<Double>) -> Bool {
        let e = eye, r = right, u = up, f = forward
        let sides = [f, f * Self.tanX + r, f * Self.tanX - r, f * Self.tanY + u, f * Self.tanY - u]
        return sides.allSatisfy { n in
            let farthest = SIMD3(n.x > 0 ? b.x : a.x, n.y > 0 ? b.y : a.y, n.z > 0 ? b.z : a.z)
            return simd_dot(farthest - e, n) > 0
        }
    }
}

/// Where the camera is at every moment of the video.
nonisolated struct RideVideoCameraPath: Sendable {
    private let x: [Double], y: [Double], z: [Double], bearing: [Double]
    /// Metres across the frame while riding.
    let rideWidth: Double
    private let overview: RideVideoCamera
    /// How far the closing view moves towards the viewer, to keep the ride
    /// above the card.
    private let lift: SIMD3<Double>

    /// `heights`: the ground under each track point, as drawn.
    init(track: RideVideoTrack, heights: [Double]) {
        let n = track.points.count
        x = RideVideoTrack.smooth(track.points.map(\.x), 70)
        y = RideVideoTrack.smooth(track.points.map(\.y), 70)
        z = RideVideoTrack.smooth(heights, 90)
        rideWidth = Self.rideWidth(length: track.length)

        // Calm: the direction of a much smoother line, then smoothed again.
        let sx = RideVideoTrack.smooth(track.points.map(\.x), 260), sy = RideVideoTrack.smooth(track.points.map(\.y), 260)
        var turn: [Double] = []
        for i in 0..<n {
            let a = max(0, i - 60), b = min(n - 1, i + 60)
            let raw = atan2(sx[b] - sx[a], sy[b] - sy[a])
            turn.append(turn.last.map { $0 + Self.shortest(raw - $0) } ?? raw)
        }
        bearing = RideVideoTrack.smooth(turn, 160)

        // The whole ride, its long side upright and the start at the bottom.
        let mean = track.points.reduce(SIMD2(0, 0), +) / Double(n)
        var xx = 0.0, yy = 0.0, xy = 0.0
        for p in track.points { let d = p - mean; xx += d.x * d.x; yy += d.y * d.y; xy += d.x * d.y }
        let angle = 0.5 * atan2(2 * xy, xx - yy)
        var axis = SIMD2(cos(angle), sin(angle))
        if simd_dot(track.points[n - 1] - track.points[0], axis) < 0 { axis = -axis }
        let side = SIMD2(axis.y, -axis.x)
        let long = track.points.map { simd_dot($0, axis) }, wide = track.points.map { simd_dot($0, side) }
        let l = (long.min() ?? 0, long.max() ?? 0), w = (wide.min() ?? 0, wide.max() ?? 0)
        let middle = axis * ((l.0 + l.1) / 2) + side * ((w.0 + w.1) / 2)
        let width = max((w.1 - w.0) * 1.6, (l.1 - l.0) * 0.86, rideWidth)
        overview = RideVideoCamera(width: width,
                                   center: SIMD3(middle.x, middle.y, heights.reduce(0, +) / Double(n)),
                                   pitch: 50 * .pi / 180, bearing: atan2(axis.x, axis.y))
        lift = SIMD3(axis.x, axis.y, 0) * (-0.42 * width)
    }

    static func rideWidth(length: Double) -> Double { min(60_000, max(1500, length / 10)) }

    private static func shortest(_ a: Double) -> Double { atan2(sin(a), cos(a)) }

    func camera(at time: Double, in timeline: RideVideoTimeline) -> RideVideoCamera {
        let m = timeline.moment(at: time), at = { RideVideoTrack.value($0, at: m.fraction) }
        let ride = RideVideoCamera(width: rideWidth, center: SIMD3(at(x), at(y), at(z)), pitch: 61 * .pi / 180, bearing: at(bearing))
        var all = overview, k = 0.0
        if let ended = m.ended {
            k = RideVideoTimeline.ease(ended / 2.4)
            all.bearing += ended * 2.2 * .pi / 180
            all.center += lift
            all.width *= 1.05
        } else if time < RideVideoTimeline.intro + 0.4 {
            k = 1 - RideVideoTimeline.ease((time - 2.3) / 2.5)
            all.bearing += (time * 3 - 8) * .pi / 180
        }
        guard k > 0 else { return ride }
        return RideVideoCamera(width: ride.width * pow(all.width / ride.width, k),
                               center: ride.center + (all.center - ride.center) * (k * k),
                               pitch: ride.pitch + (all.pitch - ride.pitch) * k,
                               bearing: ride.bearing + Self.shortest(all.bearing - ride.bearing) * k)
    }
}
