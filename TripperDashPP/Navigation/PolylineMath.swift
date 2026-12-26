//
//  PolylineMath.swift
//  TripperDashPP
//
//  Phase 7f geometry helpers — on-route detection, nearest-segment
//  index, remaining distance along an MKPolyline. Apple gives us a
//  polyline but no convenient "am I on it?" query, so we compute it
//  here using Haversine on each segment.
//
//  Performance: ActiveNavigator caches the last lastSegmentIndex and
//  `nearestSegment` scans forward from there to the END of the polyline
//  each fix (segments already passed are skipped, the rest are not), so
//  cost is O(remaining segments) per fix.
//

import CoreLocation
import Foundation
import MapKit

enum PolylineMath {

    /// `nearestSegment(preferContinuity:)`: how far along the route counts
    /// as "where the rider is" (> 1 s at 200 km/h plus a GPS gap), how much
    /// closer a later stretch must be to take the cursor (above typical GPS
    /// error), and past which distance the near stretch is lost anyway
    /// (= the navigator's 60 m off-route corridor; a tunnel exit or a cut
    /// corner jumps as before).
    static let continuityWindow: CLLocationDistance = 300
    static let continuityJumpMargin: CLLocationDistance = 25
    static let continuityKeepWithin: CLLocationDistance = 60
    /// Inside the window, how much nearer a stretch against the rider's
    /// `course` may be and still lose to one along it (~GPS error).
    static let continuityCourseTieMeters: CLLocationDistance = 10

    /// Perpendicular distance (meters) from `coord` to the nearest
    /// segment of `polyline`, plus the index of that segment in the
    /// polyline's `points()` array.
    ///
    /// `searchFrom` lets the caller skip segments already passed
    /// (forward-only walking). Pass 0 for a cold lookup.
    ///
    /// `preferContinuity` (the live cursor): keep the best segment within
    /// `continuityWindow` of `searchFrom` unless a later one is
    /// `continuityJumpMargin` closer, or the near one is off the route. A
    /// later stretch of the route close by (the far carriageway after a
    /// turnaround, the way back of an out-and-back, the next leg of a
    /// hairpin) could otherwise steal the cursor through a few metres of GPS
    /// error, and the cursor never comes back: progress, turns and the
    /// wrong-way check then read the wrong stretch. `course` (the rider's
    /// last moving course, kept through stops) breaks near-ties inside the
    /// window; without one the earliest near-tie wins.
    static func nearestSegment(on polyline: MKPolyline,
                               from searchFrom: Int,
                               to coord: CLLocationCoordinate2D,
                               preferContinuity: Bool = false,
                               course: CLLocationDirection? = nil)
                              -> (distanceMeters: CLLocationDistance, segmentIndex: Int) {
        let count = polyline.pointCount
        guard count >= 2 else { return (.greatestFiniteMagnitude, 0) }
        let points = polyline.points()
        var bestDist = CLLocationDistance.greatestFiniteMagnitude
        var bestIdx = max(0, searchFrom)
        var window: [(i: Int, d: CLLocationDistance, a: CLLocationCoordinate2D, b: CLLocationCoordinate2D)] = []
        var along: CLLocationDistance = 0
        let start = max(0, searchFrom)
        for i in start..<(count - 1) {
            let a = points[i].coordinate
            let b = points[i + 1].coordinate
            let d = perpendicularDistance(point: coord, segmentStart: a, segmentEnd: b)
            if d < bestDist {
                bestDist = d
                bestIdx = i
            }
            // Counted from the END of the cursor segment, so a long one
            // (a straight before a hairpin) can't fill the window alone.
            if preferContinuity, along <= continuityWindow {
                window.append((i, d, a, b))
                if i > start { along += haversine(a, b) }
            }
        }
        guard preferContinuity, let nearest = window.min(by: { $0.d < $1.d }) else {
            return (bestDist, bestIdx)
        }
        // Within the window, a stretch running the rider's way beats a
        // nearer one running against it by GPS error (the way back of an
        // out-and-back next to the way out, the leg below a switchback).
        // No course (standing, e.g. a red light before an out-and-back
        // turnaround): the earliest near-tie, the stretch reached first.
        var candidates = [course == nil
                          ? window.first(where: { $0.d <= nearest.d + continuityCourseTieMeters }) ?? nearest
                          : nearest]
        if let course,
           let aligned = window.filter({ $0.d <= nearest.d + continuityCourseTieMeters
                                       && abs(ManeuverGeometry.signedDelta(
                                           from: ManeuverGeometry.bearing(from: $0.a, to: $0.b),
                                           to: course)) < 60 })
                             .min(by: { $0.d < $1.d }) {
            candidates.insert(aligned, at: 0)
        }
        // First that may keep the cursor; an aligned one that may not falls
        // back to the window's nearest, not straight to a far jump.
        for near in candidates {
            if near.i == bestIdx { break }
            if near.d <= continuityKeepWithin, near.d - bestDist < continuityJumpMargin {
                return (near.d, near.i)
            }
        }

        return (bestDist, bestIdx)
    }

    /// Distance along the polyline from `segmentIndex` (and the projection
    /// onto that segment) to vertex `endIndex`; nil = the end of the line.
    static func remainingDistance(on polyline: MKPolyline,
                                  from segmentIndex: Int,
                                  to endIndex: Int? = nil,
                                  currentCoord: CLLocationCoordinate2D)
                                  -> CLLocationDistance {
        let last = polyline.pointCount - 1
        let end = min(endIndex ?? last, last)
        guard segmentIndex < end else { return 0 }
        let points = polyline.points()
        // From currentCoord projected onto [segmentIndex, segmentIndex+1]
        // to the segment end, then sum the rest of the segments.
        let segEnd = points[segmentIndex + 1].coordinate
        var total = haversine(currentCoord, segEnd)
        for i in (segmentIndex + 1)..<end {
            total += haversine(points[i].coordinate, points[i + 1].coordinate)
        }
        return total
    }

    // MARK: - Steps on the route line

    /// Picking a step's vertex: what a metre along the route away from where
    /// the step should start (the lengths of the steps before it) weighs
    /// against a metre between the vertex and the start. Small enough that
    /// neighbouring vertices (~10–30 m apart) are told apart by the start
    /// alone, big enough to tell two passes of the same place apart.
    private static let stepOffsetWeight = 0.02
    /// A vertex this close to a step's start is a sure match: the next
    /// step's length counts from there, so length errors don't add up.
    private static let stepMatchMeters: CLLocationDistance = 50

    /// The route vertex where each step starts; nil for a step with an EMPTY
    /// polyline (MapKit's terminal "arrive" step, occasionally one on a fresh
    /// reroute). Built once per installed route.
    static func stepVertices(in route: MKRoute) -> [Int?] {
        stepVertices(on: route.polyline,
                     starts: route.steps.map { $0.polyline.firstCoordinate },
                     lengths: route.steps.map { $0.distance })
    }

    /// `MKRoute.Step` has its own polyline but no index into the route's, so
    /// each step's start is snapped to the NEAREST route vertex: the route
    /// line is decimated and a start rarely lands on a vertex exactly. The
    /// search starts just past the previous step's vertex, so two steps
    /// closer than the vertex pitch (a roundabout's entry/exit, two quick
    /// junctions) can't share one and drop a maneuver (Slaný, 6/2026).
    ///
    /// A route can pass the same place twice, so the vertex must also fit the
    /// lengths of the steps before it. The previous rule, giving up after 8
    /// vertices in a row that were no closer, pinned the turn at the end of a
    /// pass to an early switchback leg, and it vanished from the dash and the
    /// voice.
    static func stepVertices(on polyline: MKPolyline,
                             starts: [CLLocationCoordinate2D?],
                             lengths: [CLLocationDistance]) -> [Int?] {
        let coords = polyline.coordinateList()
        guard !coords.isEmpty else { return [Int?](repeating: nil, count: starts.count) }
        var along: [CLLocationDistance] = [0]   // metres from the start of the line to each vertex
        along.reserveCapacity(coords.count)
        for i in coords.indices.dropFirst() {
            along.append(along[i - 1] + haversine(coords[i - 1], coords[i]))
        }

        var vertices: [Int?] = []
        var cursor = 0
        var expected: CLLocationDistance = 0   // where on the line this step should start
        for (stepStart, length) in zip(starts, lengths) {
            defer { expected += length }
            guard let start = stepStart else {
                vertices.append(nil)
                continue
            }
            var best = cursor
            var bestMeters = CLLocationDistance.greatestFiniteMagnitude
            var bestCost = CLLocationDistance.greatestFiniteMagnitude
            for i in cursor..<coords.count {
                let offset = (along[i] - expected) * stepOffsetWeight
                if offset >= bestCost { break }   // only grows from here on
                let meters = haversine(coords[i], start)
                let cost = meters + abs(offset)
                if cost < bestCost {
                    best = i
                    bestMeters = meters
                    bestCost = cost
                }
            }
            if bestMeters <= stepMatchMeters { expected = along[best] }
            // Just AFTER the match, so the next step can't collapse onto it.
            cursor = min(best + 1, coords.count - 1)
            vertices.append(best)
        }
        return vertices
    }

    /// Index of the next step whose start lies beyond `segmentIndex` (the
    /// upcoming maneuver), given the route's `stepVertices`.
    static func nextStepIndex(in stepVertices: [Int?], afterPolylineIndex segmentIndex: Int) -> Int? {
        stepVertices.firstIndex { vertex in
            guard let vertex else { return false }
            return vertex > segmentIndex
        }
    }

    // MARK: - Geometry primitives

    /// Great-circle distance between two coordinates in meters.
    /// `nonisolated`: the dash frame renders off the main actor (`MapFrame`).
    nonisolated static func haversine(_ a: CLLocationCoordinate2D, _ b: CLLocationCoordinate2D) -> CLLocationDistance {
        let R = 6_371_000.0
        let φ1 = a.latitude * .pi / 180
        let φ2 = b.latitude * .pi / 180
        let dφ = (b.latitude - a.latitude) * .pi / 180
        let dλ = (b.longitude - a.longitude) * .pi / 180
        let h = sin(dφ/2) * sin(dφ/2) +
                cos(φ1) * cos(φ2) * sin(dλ/2) * sin(dλ/2)
        let c = 2 * atan2(sqrt(h), sqrt(1 - h))
        return R * c
    }

    /// Perpendicular (cross-track) distance from a point to the line
    /// segment defined by start→end. Returns distance to nearer
    /// endpoint when the projection falls outside the segment.
    /// Approximation: treats the local area as flat (fine at <100 km).
    static func perpendicularDistance(point p: CLLocationCoordinate2D,
                                      segmentStart a: CLLocationCoordinate2D,
                                      segmentEnd b: CLLocationCoordinate2D) -> CLLocationDistance {
        // Convert lat/lon to local meters using equirectangular projection
        // around segment midpoint.
        let midLat = (a.latitude + b.latitude) / 2 * .pi / 180
        let mPerDegLat = 111_320.0
        let mPerDegLon = 111_320.0 * cos(midLat)

        let ax = a.longitude * mPerDegLon
        let ay = a.latitude * mPerDegLat
        let bx = b.longitude * mPerDegLon
        let by = b.latitude * mPerDegLat
        let px = p.longitude * mPerDegLon
        let py = p.latitude * mPerDegLat

        let dx = bx - ax
        let dy = by - ay
        let lenSq = dx*dx + dy*dy
        guard lenSq > 0 else { return haversine(p, a) }

        let t = max(0, min(1, ((px - ax) * dx + (py - ay) * dy) / lenSq))
        let projX = ax + t * dx
        let projY = ay + t * dy
        let ex = px - projX
        let ey = py - projY
        return sqrt(ex*ex + ey*ey)
    }
}
