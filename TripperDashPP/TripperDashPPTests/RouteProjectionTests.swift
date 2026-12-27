//
//  RouteProjectionTests.swift
//  TripperDashPPTests
//
//  Tests the along-route projection geometry AND the along-route speed-
//  camera selection it powers. The key scenario is the SHARP BEND: a camera
//  just past a hairpin is only ~170 m away in a straight line yet ~600 m
//  ahead ALONG THE ROAD, and the along-route distance is what must be
//  reported. Pure value types, headless (no CoreLocation/MapKit). The
//  file also holds the reroute-heading / wrong-way clock and the on-route
//  turn-arrow geometry tests (further down, on real MKPolylines / pixels).
//
//  Geometry note: 0.001° latitude ≈ 111 m; 0.001° longitude at ~50°N ≈
//  71 m. Fixtures use a simple L-shaped / hairpin polyline so along-route
//  arc-lengths are hand-verifiable.
//

import CoreLocation
import MapKit
import Testing
@testable import TripperDashPP

struct RouteProjectionTests {

    private typealias Point = RouteProjection.Point
    private typealias Target = RouteProjection.Target

    // MARK: - Follow track: nearest point and the line back

    /// The nearest point is the one a circle growing round the rider first
    /// touches: mid-segment on a sparse line (the foot of the
    /// perpendicular), not the nearest vertex, and a vertex past a segment end.
    @Test func nearestPointIsOnTheLineNotTheNearestVertex() {
        // Two points 2 km apart due north; the rider 150 m east of the middle.
        let proj = RouteProjection(coords: [Point(latitude: 50.000, longitude: 14.0),
                                            Point(latitude: 50.018, longitude: 14.0)])
        let p = proj.project(Point(latitude: 50.009, longitude: 14.0021))!
        #expect(abs(p.nearest.latitude - 50.009) < 0.00002)
        #expect(abs(p.nearest.longitude - 14.0) < 0.00002)
        #expect(abs(p.lateralMeters - 150) < 3)
        // Beyond the end: the end vertex.
        let q = proj.project(Point(latitude: 50.020, longitude: 14.001))!
        #expect(abs(q.nearest.latitude - 50.018) < 1e-9 && abs(q.nearest.longitude - 14.0) < 1e-9)
    }

    /// The back-line pill never sits on the puck ring, nor on the point a long
    /// line shows, and stays in the frame above the bottom row: every direction,
    /// short and long lines, a track straight behind the rider included.
    @Test func backLinePillClearsThePuckAndTheTarget() {
        let frame = CGSize(width: 526, height: 300), bottom: CGFloat = 25, ring: CGFloat = 25.8
        let a = CGPoint(x: 263, y: 234)
        for w: CGFloat in [56, 80] {
            let size = CGSize(width: w, height: 28)
            for len: CGFloat in [27, 40, 65, 110, 165, 216] {
                for deg in stride(from: CGFloat(0), to: 360, by: 5) {
                    let b = CGPoint(x: a.x + len * cos(deg * .pi / 180), y: a.y + len * sin(deg * .pi / 180))
                    let c = MapFrame.trackBackPillCenter(from: a, to: b, size: size, ring: ring,
                                                         frame: frame, bottomZone: bottom)
                    let pill = CGRect(x: c.x - w / 2, y: c.y - 14, width: w, height: 28)
                    let gap = hypot(max(abs(c.x - a.x) - w / 2, 0), max(abs(c.y - a.y) - 14, 0))
                    #expect(gap >= ring - 0.01, "on the puck: len \(len) at \(deg)°")
                    // A line shorter than the pill may end under it: it only points.
                    if len >= 165 { #expect(!pill.contains(b), "on the target: len \(len) at \(deg)°") }
                    #expect(pill.minX >= 0 && pill.maxX <= frame.width && pill.minY >= 0
                            && pill.maxY <= frame.height - bottom + 0.01, "off the frame: len \(len) at \(deg)°")
                }
            }
        }
    }

    /// Turning the line all the way round moves the pill smoothly: no jump
    /// between neighbouring angles, for a short, a mid and the longest line.
    /// (Straight behind the rider the pill can't pass under the puck and
    /// flips sides: ±1° round it are skipped.)
    @Test func backLinePillMovesSmoothlyWithTheAngle() {
        let frame = CGSize(width: 526, height: 300), bottom: CGFloat = 25, ring: CGFloat = 25.8
        let a = CGPoint(x: 263, y: 234), size = CGSize(width: 74, height: 28)
        for len: CGFloat in [60, 90, 165] {
            var prev: CGPoint?
            for deg in stride(from: CGFloat(0), to: 360, by: 0.5) {
                if abs(deg - 90) <= 1 { prev = nil; continue }   // the flip straight behind
                let b = CGPoint(x: a.x + len * cos(deg * .pi / 180), y: a.y + len * sin(deg * .pi / 180))
                let c = MapFrame.trackBackPillCenter(from: a, to: b, size: size, ring: ring,
                                                     frame: frame, bottomZone: bottom)
                if let p = prev { #expect(hypot(c.x - p.x, c.y - p.y) < 6, "jump at \(deg)° (len \(len))") }
                prev = c
            }
        }
    }

    @Test func backLineShowsPast100mAndHidesUnder50m() {
        var shown = false
        for (m, want) in [(40.0, false), (99.0, false), (101.0, true), (80.0, true),
                          (50.0, true), (49.0, false), (90.0, false), (150.0, true)] {
            shown = RouteProjection.backLineVisible(lateralMeters: m, wasVisible: shown)
            #expect(shown == want, "at \(m) m")
        }
    }

    // MARK: - Projection basics

    @Test func projectsOntoStraightLine() {
        // A due-north line from (50.000) to (50.010) at lon 14.0.
        let line = [
            Point(latitude: 50.000, longitude: 14.0),
            Point(latitude: 50.010, longitude: 14.0),
        ]
        let proj = RouteProjection(coords: line)
        #expect(proj.isUsable)
        // A point at 50.005 on the line → ~half the length along, ~0 lateral.
        let p = proj.project(Point(latitude: 50.005, longitude: 14.0))
        #expect(p != nil)
        let half = proj.totalMeters / 2
        #expect(abs((p?.alongMeters ?? 0) - half) < 5)
        #expect((p?.lateralMeters ?? 99) < 2)
    }

    @Test func lateralOffsetForPointBesideLine() {
        let line = [
            Point(latitude: 50.000, longitude: 14.0),
            Point(latitude: 50.010, longitude: 14.0),
        ]
        let proj = RouteProjection(coords: line)
        // A point 0.001° east of the midpoint (~71 m off) → lateral ~71 m.
        let p = proj.project(Point(latitude: 50.005, longitude: 14.001))
        #expect(p != nil)
        #expect((p?.lateralMeters ?? 0) > 60 && (p?.lateralMeters ?? 0) < 85)
    }

    @Test func unusablePolylineReturnsNil() {
        let proj = RouteProjection(coords: [Point(latitude: 50.0, longitude: 14.0)])
        #expect(!proj.isUsable)
        #expect(proj.project(Point(latitude: 50.0, longitude: 14.0)) == nil)
    }

    // MARK: - Along-route camera selection

    /// A hairpin: the road runs north, then doubles back south on a parallel
    /// leg slightly east. A camera on the SECOND leg is ~170 m away in a
    /// straight line but ~600 m ahead ALONG THE ROAD — the along-route
    /// distance is what must be reported.
    @Test func cameraPastSharpBendIsAhead() {
        // Leg 1: north up lon 14.000, from 50.000 to 50.004 (~444 m).
        // Leg 2: back south down lon 14.0006 (~43 m east), 50.004 → 50.000.
        let route = [
            Point(latitude: 50.000, longitude: 14.0000),
            Point(latitude: 50.004, longitude: 14.0000),
            Point(latitude: 50.000, longitude: 14.0006),
        ]
        let proj = RouteProjection(coords: route)
        // Rider near the start of leg 1.
        let rider = Point(latitude: 50.0005, longitude: 14.0000)
        // Camera on leg 2 at latitude 50.002 (past the bend). Straight-line
        // it's ~170 m away (bearing ~14°), but along the road it's: rest of
        // leg 1 up to 50.004, then down leg 2 to 50.002 — ~600 m ahead.
        let cam = Target(id: 1, latitude: 50.002, longitude: 14.0006)
        let ahead = proj.alongRouteDistanceAhead(
            rider: rider, target: cam, maxLateralMeters: 60)
        #expect(ahead != nil)
        // Roughly: (50.004-50.0005)=~389 m up + (50.004-50.002)=~222 m down
        // ≈ 611 m. Allow a wide band — the point is it's POSITIVE and in the
        // right ballpark, not the cone's "behind/reject".
        #expect((ahead ?? 0) > 400 && (ahead ?? 0) < 800)
    }

    @Test func cameraAlreadyPassedIsNotAhead() {
        let route = [
            Point(latitude: 50.000, longitude: 14.0),
            Point(latitude: 50.010, longitude: 14.0),
        ]
        let proj = RouteProjection(coords: route)
        // Rider well up the line; camera behind (further back down the road).
        let rider = Point(latitude: 50.006, longitude: 14.0)
        let cam = Target(id: 2, latitude: 50.002, longitude: 14.0)
        let ahead = proj.alongRouteDistanceAhead(
            rider: rider, target: cam, maxLateralMeters: 60)
        #expect(ahead == nil)   // behind → not ahead
    }

    @Test func cameraOnParallelRoadIsRejected() {
        let route = [
            Point(latitude: 50.000, longitude: 14.0),
            Point(latitude: 50.010, longitude: 14.0),
        ]
        let proj = RouteProjection(coords: route)
        let rider = Point(latitude: 50.002, longitude: 14.0)
        // Camera ~350 m east of the route (0.005° lon ≈ 357 m) — a parallel
        // road the route never takes. Lateral gate (60 m) rejects it.
        let cam = Target(id: 3, latitude: 50.005, longitude: 14.005)
        let ahead = proj.alongRouteDistanceAhead(
            rider: rider, target: cam, maxLateralMeters: 60)
        #expect(ahead == nil)
    }

    @Test func alongRouteDistanceMeasuresArcLength() {
        // Straight 0.010° north line ≈ 1113 m. Rider at start, camera at
        // 50.003 → ~334 m ahead along the road.
        let route = [
            Point(latitude: 50.000, longitude: 14.0),
            Point(latitude: 50.010, longitude: 14.0),
        ]
        let proj = RouteProjection(coords: route)
        let rider = Point(latitude: 50.000, longitude: 14.0)
        let cam = Target(id: 4, latitude: 50.003, longitude: 14.0)
        let ahead = proj.alongRouteDistanceAhead(
            rider: rider, target: cam, maxLateralMeters: 60)
        #expect(ahead != nil)
        #expect(abs((ahead ?? 0) - 334) < 15)
    }

    // MARK: - Along-route fuel pick

    /// Due north, 50.000 → 50.100 (~11.1 km) at lon 14.0; rider at 50.020.
    private let northLine = [
        Point(latitude: 50.000, longitude: 14.0),
        Point(latitude: 50.100, longitude: 14.0),
    ]
    private let rider = Point(latitude: 50.020, longitude: 14.0)

    @Test func fuelPickSkipsStationBehind() {
        let proj = RouteProjection(coords: northLine)
        let behind = Point(latitude: 50.015, longitude: 14.0)   // on the road, ~560 m back
        let ahead = Point(latitude: 50.050, longitude: 14.0)    // on the road, ~3.3 km on
        #expect(proj.bestAhead(of: rider, among: [behind, ahead], maxLateralMeters: 500) == 1)
        #expect(proj.bestAhead(of: rider, among: [behind], maxLateralMeters: 500) == nil)
    }

    @Test func fuelPickLateralGate() {
        let proj = RouteProjection(coords: northLine)
        let offRoad = Point(latitude: 50.025, longitude: 14.010)   // ~715 m off the route
        let onRoad = Point(latitude: 50.060, longitude: 14.0)
        #expect(proj.bestAhead(of: rider, among: [offRoad], maxLateralMeters: 500) == nil)
        #expect(proj.bestAhead(of: rider, among: [offRoad, onRoad], maxLateralMeters: 500) == 1)
    }

    @Test func fuelPickDetourPenalty() {
        let proj = RouteProjection(coords: northLine)
        // A: ~560 m ahead, ~360 m off the road — 660 m in a straight line,
        // the closest, but 560 + 2×360 ≈ 1280 m with the detour.
        // B: on the road ~1.1 km ahead — 1110 m. B wins.
        let sideRoad = Point(latitude: 50.025, longitude: 14.005)
        let onRoad = Point(latitude: 50.030, longitude: 14.0)
        #expect(proj.bestAhead(of: rider, among: [sideRoad, onRoad], maxLateralMeters: 500) == 1)
        // Without the penalty the side-road station is nearer along the road.
        #expect(proj.bestAhead(of: rider, among: [sideRoad, onRoad], maxLateralMeters: 500, detourFactor: 0) == 0)
    }

    @Test func fuelSearchCentresStepAlongRoute() {
        let proj = RouteProjection(coords: northLine)
        // ~2.2 km in, every 3 km: 2.2, 5.2, 8.2 km, then the route end
        // (11.1 km: the 8.2 km step stops 2.9 km short of it).
        let centres = proj.pointsAhead(of: rider, every: 3_000, upTo: 30_000).map { $0.point }
        #expect(centres.count == 4)
        #expect(abs((centres.first?.latitude ?? 0) - 50.020) < 0.0001)
        #expect(abs((centres.last?.latitude ?? 0) - 50.100) < 0.0001)
        for (a, b) in zip(centres, centres.dropFirst().dropLast()) {
            let d = RouteProjection.haversineMeters(lat1: a.latitude, lon1: a.longitude,
                                                    lat2: b.latitude, lon2: b.longitude)
            #expect(abs(d - 3_000) < 5)
        }
        // The horizon bounds the request count.
        #expect(proj.pointsAhead(of: rider, every: 3_000, upTo: 4_000).count == 2)
    }

    @Test func fuelSearchCoversTheEndOfTheRoute() {
        let proj = RouteProjection(coords: northLine)
        // A station in the last ~600 m: before, the last centre (8.2 km) was
        // 2.9 km away, outside its 2 km circle.
        let station = Point(latitude: 50.0945, longitude: 14.0)
        let centres = proj.pointsAhead(of: rider, every: 3_000, upTo: 30_000)
        let near = centres.first { c in
            RouteProjection.haversineMeters(lat1: c.point.latitude, lon1: c.point.longitude,
                                            lat2: station.latitude, lon2: station.longitude) <= 2_000
        }
        #expect(near != nil)
        if let near {
            #expect(proj.bestAhead(of: rider, among: [station], within: (near.along - 2_500)...(near.along + 2_500),
                                   maxLateralMeters: 500) == 0)
        }
        // Within 1.5 km of the end already: no extra circle.
        #expect(proj.pointsAhead(of: rider, every: 3_000, upTo: 4_000).count == 2)
    }

    /// 11.1 km north at lon 14.0, then back south on the other carriageway
    /// (lon 14.0003, ~21 m east): a GPX out-and-back. The GPS fix is 13 m
    /// east of the way out, so nearer to the way back.
    private let outAndBack = [
        Point(latitude: 50.000, longitude: 14.0),
        Point(latitude: 50.100, longitude: 14.0),
        Point(latitude: 50.100, longitude: 14.0003),
        Point(latitude: 50.000, longitude: 14.0003),
    ]
    private let riderOnWayOut = Point(latitude: 50.020, longitude: 14.00018)

    @Test func fuelSearchStaysOnTheWayOutOfAnOutAndBack() {
        let proj = RouteProjection(coords: outAndBack)
        let centres = proj.pointsAhead(of: riderOnWayOut, every: 3_000, upTo: 30_000)
        // Anchored on the head of the route, not the return leg (~20 km in).
        #expect(abs((centres.first?.along ?? 0) - 2_224) < 50)
        #expect(abs((centres.last?.along ?? 0) - proj.totalMeters) < 1)
        // Candidates only count near their own circle's centre along the
        // route. Both sit nearer the way back (7 m) than the way out (14 m).
        let window = (2_224.0 - 2_500)...(2_224.0 + 2_500)
        let behind = Point(latitude: 50.015, longitude: 14.0002)
        let ahead = Point(latitude: 50.030, longitude: 14.0002)
        #expect(proj.bestAhead(of: riderOnWayOut, among: [behind], within: window, maxLateralMeters: 500) == nil)
        #expect(proj.bestAhead(of: riderOnWayOut, among: [behind, ahead], within: window, maxLateralMeters: 500) == 1)
    }

    @Test func fuelSearchFallsBackWithoutRoute() {
        // No route (free ride): no circles and no pick, so `nearestFuel`
        // falls back to the straight-line search.
        let proj = RouteProjection(coords: [])
        #expect(proj.pointsAhead(of: rider, every: 3_000, upTo: 30_000).isEmpty)
        #expect(proj.bestAhead(of: rider, among: [Point(latitude: 50.03, longitude: 14.0)],
                               maxLateralMeters: 500) == nil)
    }
}

/// Map matching and reroute-heading statics behind the wrong-way U-turn
/// (PR #191), on real MKPolylines. Python mirrors of the same scenarios live
/// in tools/fake_dash/tests/test_wrong_way_uturn.py.
@MainActor
struct RerouteHeadingTests {

    /// x metres east, y metres north of 50°N 14°E.
    private func pt(_ x: Double, _ y: Double) -> CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: 50 + y / 111_320,
                               longitude: 14 + x / (111_320 * cos(50 * .pi / 180)))
    }

    private func line(_ xy: [(Double, Double)]) -> MKPolyline {
        let c = xy.map { pt($0.0, $0.1) }
        return MKPolyline(coordinates: c, count: c.count)
    }

    /// Up carriageway A (x = 0), across, back down B (x = 20); 100 m segments.
    private var dividedTurnaround: MKPolyline {
        line(stride(from: 0.0, through: 1000, by: 100).map { (0, $0) }
             + stride(from: 1000.0, through: 0, by: -100).map { (20, $0) })
    }

    @Test func gpsErrorTowardsFarCarriagewayKeepsCursor() {
        let route = dividedTurnaround
        let rider = pt(11, 450)
        #expect(PolylineMath.nearestSegment(on: route, from: 4, to: rider).segmentIndex > 10)
        #expect(PolylineMath.nearestSegment(on: route, from: 4, to: rider, preferContinuity: true).segmentIndex == 4)
    }

    @Test func longSegmentDoesNotFreezeCursor() {
        // 800 m approach, 15 m median crossing, return carriageway.
        let route = line([(0, 0), (0, 800), (15, 800), (15, 0)])
        for y in [790.0, 300, 50] {
            let r = PolylineMath.nearestSegment(on: route, from: 0, to: pt(15, y),
                                                preferContinuity: true, course: 180)
            #expect(r.segmentIndex == 2)
        }
    }

    @Test func outAndBackStandingTakesEarliestTie() {
        // Ways out (x = 0) and back (x = 3), 50 m vertices; rider standing at
        // y = 880, fix 2 m towards the way back.
        let route = line(stride(from: 0.0, through: 1000, by: 50).map { (0, $0) }
                         + stride(from: 1000.0, through: 0, by: -50).map { (3, $0) })
        let rider = pt(2, 880)
        #expect(PolylineMath.nearestSegment(on: route, from: 16, to: rider).segmentIndex > 20)
        #expect(PolylineMath.nearestSegment(on: route, from: 16, to: rider, preferContinuity: true).segmentIndex == 17)
        #expect(PolylineMath.nearestSegment(on: route, from: 16, to: rider,
                                            preferContinuity: true, course: 0).segmentIndex == 17)
    }

    @Test func forwardPickHonoursHeadingAndDetourCap() {
        let north = [pt(0, 0), pt(0, 111)]
        let south = [pt(0, 0), pt(0, -111)]
        #expect(ActiveNavigator.forwardRouteIndex([(south, 600), (north, 600)], course: 0) == 1)
        #expect(ActiveNavigator.forwardRouteIndex([(south, 600), (north, 1320)], course: 0) == nil)
        #expect(ActiveNavigator.forwardRouteIndex([(south, 600), (south, 600)], course: 350) == nil)
    }

    @Test func wrongWayClock() {
        let t0 = Date(timeIntervalSince1970: 0)
        // Not active: anything at or below 120° stops the clock.
        #expect(ActiveNavigator.wrongWaySince(nil, offLine: 180, at: t0, active: false) == t0)
        #expect(ActiveNavigator.wrongWaySince(t0, offLine: 100, at: t0, active: false) == nil)
        // Active: 60–120° keeps it, under 60° clears it.
        #expect(ActiveNavigator.wrongWaySince(t0, offLine: 100, at: t0, active: true) == t0)
        #expect(ActiveNavigator.wrongWaySince(t0, offLine: 30, at: t0, active: true) == nil)
    }
}

/// `ActiveNavigator.passedTrackPoint` / `closestToLegEnd`: a track point ridden
/// past in a GPS gap ends its leg. Rides over whole tracks: Python,
/// tools/fake_dash/tests/test_track_point_passed.py.
@MainActor
struct PassedTrackPointTests {

    /// Metres east / north of 50° N, 14° E.
    private func at(_ x: Double, _ y: Double) -> CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: 50 + y / 111_195,
                               longitude: 14 + x / (111_195 * cos(50 * Double.pi / 180)))
    }

    private func passed(_ next: [CLLocationCoordinate2D], _ here: CLLocationCoordinate2D, course: Double?,
                        closest: Double, remaining: Double,
                        current: [CLLocationCoordinate2D] = []) -> Bool {
        ActiveNavigator.passedTrackPoint(current: current[...], next: next, at: here, course: course,
                                         closest: closest, remaining: remaining)
    }

    @Test func onlyOnTheNextLegInItsDirectionAndGettingAway() {
        // The leg ended at (0, 0), ridden northwards.
        let onward = [at(0, 0), at(0, 500)]
        #expect(passed(onward, at(5, 40), course: 10, closest: 20, remaining: 40))
        #expect(!passed(onward, at(5, 40), course: 10, closest: 30, remaining: 40))     // GPS noise
        #expect(!passed(onward, at(5, 40), course: nil, closest: 0, remaining: 40))     // standing
        #expect(!passed(onward, at(5, 40), course: 190, closest: 0, remaining: 40))     // riding back
        #expect(!passed(onward, at(60, 40), course: 10, closest: 0, remaining: 72))     // another road
        #expect(!passed(onward, at(5, 400), course: 10, closest: 200, remaining: 400))  // never near it
        #expect(!passed([], at(5, 40), course: 10, closest: 0, remaining: 40))          // no next route
        // Out and back: the next leg returns over this one. On the way out it
        // runs against the rider; turned round short of the point, with them.
        let back = [at(0, 0), at(0, -500)]
        #expect(!passed(back, at(0, -80), course: 0, closest: 0, remaining: 80))
        #expect(passed(back, at(0, -80), course: 180, closest: 50, remaining: 80))
        // A figure eight: the next leg crosses this one at a right angle.
        let crossing = [at(0, 0), at(300, 0), at(300, -100), at(-300, -100)]
        #expect(!passed(crossing, at(0, -100), course: 0, closest: 0, remaining: 100))
    }

    @Test func stillFollowingTheLegIsNotPassed() {
        // Both legs run along the main road to the side road at (0, 500).
        let toPoint = [at(0, 0), at(0, 500), at(300, 500)]
        let onward = [at(300, 500), at(0, 500), at(0, 0), at(0, 1000)]
        #expect(!passed(onward, at(0, 450), course: 0, closest: 0, remaining: 350, current: toPoint))
        #expect(passed(onward, at(0, 650), course: 0, closest: 0, remaining: 350, current: toPoint))
    }

    @Test func aGapCountsTheLineBetweenItsTwoFixes() {
        // The leg ends at (0, 0).
        func closest(from: CLLocationCoordinate2D?, to: CLLocationCoordinate2D, now: Double) -> Double {
            ActiveNavigator.closestToLegEnd(400, now: now, end: at(0, 0), from: from, to: to)
        }
        #expect(closest(from: at(0, -300), to: at(0, 200), now: 200) < 1)     // over the point
        #expect(abs(closest(from: at(100, -300), to: at(100, 300), now: 316) - 100) < 1)
        #expect(closest(from: nil, to: at(0, 200), now: 200) == 200)          // the first fix
        // Every second, on the serpentine 8 m below the end, still 350 m of road before it.
        #expect(closest(from: at(-10, -8), to: at(10, -8), now: 350) == 350)
    }
}

/// `PolylineMath.stepVertices` / `nextStepIndex` and the road distance to a
/// step.
@MainActor
struct StepVertexTests {

    /// x metres east, y metres north of 50°N 14°E.
    private func pt(_ x: Double, _ y: Double) -> CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: 50 + y / 111_320,
                               longitude: 14 + x / (111_320 * cos(50 * .pi / 180)))
    }

    private func line(_ c: [CLLocationCoordinate2D]) -> MKPolyline {
        MKPolyline(coordinates: c, count: c.count)
    }

    /// 16 switchback legs of 300 m, a vertex every 30 m, then a turn and
    /// 500 m straight. The turn is vertex 160.
    private var mountainPass: [CLLocationCoordinate2D] {
        var x = 0.0, y = 0.0
        var c = [pt(0, 0)]
        for leg in 0..<16 {
            let a = (leg % 2 == 0 ? 75.0 : -75.0) * .pi / 180
            for _ in 0..<10 {
                x += 30 * sin(a)
                y += 30 * cos(a)
                c.append(pt(x, y))
            }
        }
        for i in 1...20 { c.append(pt(x + 25 * Double(i), y)) }
        return c
    }

    @Test func theTurnAtTheEndOfAPassIsFound() {
        let c = mountainPass
        let vertices = PolylineMath.stepVertices(on: line(c), starts: [c[0], c[160], nil],
                                                 lengths: [4800, 500, 0])
        #expect(vertices == [0, 160, nil])
        for off in [0.95, 1.2] {   // Apple's step length against the drawn line
            #expect(PolylineMath.stepVertices(on: line(c), starts: [c[0], c[160], nil],
                                              lengths: [4800 * off, 500, 0]) == vertices)
        }
        for v in 0..<160 {
            #expect(PolylineMath.nextStepIndex(in: vertices, afterPolylineIndex: v) == 1)
        }
        #expect(PolylineMath.nextStepIndex(in: vertices, afterPolylineIndex: 160) == nil)
    }

    @Test func twoCloseStepsKeepTheirOwnVertex() {
        let c = (0...10).map { pt(0, 22 * Double($0)) }
        let vertices = PolylineMath.stepVertices(on: line(c), starts: [c[0], pt(0, 95), pt(0, 111)],
                                                 lengths: [95, 16, 109])
        #expect(vertices == [0, 4, 5])
    }

    @Test func aPlacePassedTwiceKeepsItsOwnPass() {
        // 3 km out and back past the junction at 1 km, turning there on the way back.
        let out = (0...120).map { pt(0, 25 * Double($0)) }
        let back = Array(out[40..<120].reversed())
        let side = (1...40).map { pt(25 * Double($0), 1000) }
        let c: [CLLocationCoordinate2D] = out + back + side
        let vertices = PolylineMath.stepVertices(on: line(c), starts: [c[0], out[40]], lengths: [5000, 1000])
        #expect(vertices == [0, 200])
        // Turning there on the way out, and through it once more later.
        var through = Array(out[...40])
        through += side
        through += side.dropLast().reversed()
        through += out[40...80]
        let passes = PolylineMath.stepVertices(on: line(through), starts: [through[0], out[40], side[39], out[40]],
                                               lengths: [1000, 1000, 1000, 1000])
        let ownPass: [Int?] = [0, 40, 80, 120]
        #expect(passes == ownPass)
    }

    @Test func anEmptyLineHasNoSteps() {
        #expect(PolylineMath.stepVertices(on: line([]), starts: [pt(0, 0), nil], lengths: [1, 0]) == [nil, nil])
        #expect(PolylineMath.nextStepIndex(in: [], afterPolylineIndex: 0) == nil)
    }

    @Test func distanceToAStepFollowsTheRoad() {
        // The turn lies right below the rider, one switchback leg further on.
        let route = line([pt(0, 0), pt(400, 0), pt(800, 0), pt(800, -35), pt(400, -35), pt(0, -35)])
        let rider = pt(400, 0)
        #expect(PolylineMath.haversine(rider, pt(400, -35)) < 40)
        let road = PolylineMath.remainingDistance(on: route, from: 1, to: 4, currentCoord: rider)
        #expect(abs(road - 835) < 5)
        let toTheEnd = PolylineMath.remainingDistance(on: route, from: 1, currentCoord: rider)
        #expect(abs(toTheEnd - 1235) < 5)
        #expect(PolylineMath.remainingDistance(on: route, from: 4, to: 4, currentCoord: rider) == 0)
    }
}

/// The on-route turn arrow (`MapViewSource.routeArrow` / `routeIndex`):
/// pure geometry, path units = pixels, Y down.
struct RouteArrowGeometryTests {

    private func arrow(_ pts: [CGPoint], node: Int, before: CGFloat = 45, after: CGFloat = 40) -> (shaft: [CGPoint], head: [CGPoint])? {
        MapViewSource.routeArrow(along: pts, node: node, before: before, after: after,
                                 headLength: 13, headWidth: 21)
    }

    private func near(_ a: CGPoint, _ b: CGPoint) -> Bool { hypot(a.x - b.x, a.y - b.y) < 0.01 }

    @Test func rightTurnFollowsTheRoute() throws {
        // Up the screen to (0,0), then right.
        let a = try #require(arrow([CGPoint(x: 0, y: 100), CGPoint(x: 0, y: 0), CGPoint(x: 100, y: 0)], node: 1))
        #expect(near(a.shaft.first!, CGPoint(x: 0, y: 45)))          // 45 before the node
        #expect(a.shaft.contains { near($0, CGPoint(x: 0, y: 0)) })   // bends at the node
        #expect(near(a.shaft.last!, CGPoint(x: 27, y: 0)))           // head base = tip − 13
        #expect(near(a.head[0], CGPoint(x: 40, y: 0)))                // tip 40 past the node
        #expect(near(a.head[1], CGPoint(x: 27, y: 10.5)) || near(a.head[1], CGPoint(x: 27, y: -10.5)))
        #expect(abs(a.head[1].y + a.head[2].y) < 0.01 && abs(abs(a.head[1].y - a.head[2].y) - 21) < 0.01)
    }

    @Test func headSpansSeveralDenseVertices() throws {
        // Dense vertices every 2 px after the node: the head base is 13 px
        // back from the tip along the line, and no shaft vertex is in the head.
        let pts = [CGPoint(x: 0, y: 50)] + (0...30).map { CGPoint(x: CGFloat($0) * 2, y: 0) }
        let a = try #require(arrow(pts, node: 1))
        #expect(near(a.head[0], CGPoint(x: 40, y: 0)))
        #expect(near(a.shaft.last!, CGPoint(x: 27, y: 0)))
        #expect(a.shaft.dropLast().allSatisfy { $0.x <= 27 })
    }

    @Test func headPointsAlongTheRouteAtTheTip() throws {
        // A hairpin inside the head: base → tip is sideways, the route's
        // last segment into the tip points down (+y).
        let pts = [CGPoint(x: 0, y: 50), CGPoint(x: 0, y: 0), CGPoint(x: 8, y: 0), CGPoint(x: 8, y: 8)]
        let a = try #require(arrow(pts, node: 1, after: 16))
        #expect(near(a.head[0], CGPoint(x: 8, y: 8)))
        #expect(abs(a.head[1].y - a.head[2].y) < 0.01)            // base across x
        #expect(abs(a.head[1].y - (8 - 13)) < 0.01)               // 13 back along −y
    }

    @Test func headStaysOnTheShaftJustPastACorner() throws {
        // The tip lands 0.5 px past a 90° corner: the head must keep pointing
        // the way the arrow travels (+x) and sit on the shaft's end.
        let pts = [CGPoint(x: -60, y: 0), CGPoint(x: 0, y: 0), CGPoint(x: 0, y: 10)]
        let a = try #require(arrow(pts, node: 0, after: 60.5))
        #expect(near(a.head[0], CGPoint(x: 0, y: 0.5)))
        let mid = CGPoint(x: (a.head[1].x + a.head[2].x) / 2, y: (a.head[1].y + a.head[2].y) / 2)
        #expect(hypot(mid.x - a.shaft.last!.x, mid.y - a.shaft.last!.y) < 1)
        #expect(abs(a.head[1].x - a.head[2].x) < 2)               // base across y, not x
    }

    @Test func clampsToTheRouteEnds() throws {
        // Node at the start: no shaft before it. Short tail: tip at the end.
        let a = try #require(arrow([CGPoint(x: 0, y: 0), CGPoint(x: 0, y: -20)], node: 0))
        #expect(near(a.shaft.first!, CGPoint(x: 0, y: 0)))
        #expect(near(a.head[0], CGPoint(x: 0, y: -20)))
        // Not enough route after the node for a head (arrival): no arrow.
        #expect(arrow([CGPoint(x: 0, y: 100), CGPoint(x: 0, y: 0), CGPoint(x: 5, y: 0)], node: 1)?.head == nil)
        #expect(arrow([CGPoint(x: 0, y: 0)], node: 3)?.head == nil)
    }

    @Test func nodeIndexIsTheFirstPassAndTheClosestVertex() {
        typealias C = CLLocationCoordinate2D
        // North in ~1.1 m steps, then back south over the same points.
        let up = (0...20).map { C(latitude: 50 + Double($0) * 0.00001, longitude: 14) }
        let route = up + up.reversed().dropFirst()
        let node = C(latitude: 50.0001, longitude: 14)   // vertex 10
        #expect(MapViewSource.routeIndex(nearest: node, in: route, withinMeters: 10) == 10)
        #expect(MapViewSource.routeIndex(nearest: C(latitude: 50.01, longitude: 14), in: route, withinMeters: 10) == nil)
        // A small ring passing ~4 m from the node before reaching it: the
        // exact vertex wins over the earlier near pass.
        let ring = [C(latitude: 50, longitude: 14), C(latitude: 50.00004, longitude: 14),
                    C(latitude: 50.00004, longitude: 14.0001), C(latitude: 50.00008, longitude: 14.0001),
                    C(latitude: 50.00008, longitude: 14)]
        #expect(MapViewSource.routeIndex(nearest: C(latitude: 50.00008, longitude: 14), in: ring, withinMeters: 10) == 4)
    }

    // MARK: - Alternative-route ETA pill placement

    private func pill(_ pts: [CGPoint], isFree: (CGRect) -> Bool = { _ in true }) -> CGPoint? {
        MapViewSource.etaPillCenter(along: pts, size: CGSize(width: 60, height: 28),
                                    minPx: 48, maxPx: 144, stepPx: 16,
                                    junctionClearance: 12, isFree: isFree)
    }

    private func near(_ p: CGPoint?, _ x: CGFloat, _ y: CGFloat) -> Bool {
        guard let p else { return false }
        return abs(p.x - x) < 1e-6 && abs(p.y - y) < 1e-6
    }

    @Test func etaPillSitsOnItsLinePastTheFork() {
        #expect(near(pill([CGPoint(x: 0, y: 0), CGPoint(x: 200, y: 0)]), 48, 0))
    }

    @Test func etaPillWalksOnPastABlockedSpot() {
        let c = pill([CGPoint(x: 0, y: 0), CGPoint(x: 200, y: 0)]) { $0.midX >= 70 }
        #expect(near(c, 80, 0))
    }

    @Test func etaPillNeverCoversTheFork() {
        // The line doubles straight back over the fork. The pill (60 wide +
        // 12 clearance) covers the fork while its centre is < 42 px from it:
        // 48…96 px along give x = 12, −4, −20, −36; 112 px gives −52.
        let c = pill([CGPoint(x: 0, y: 0), CGPoint(x: 30, y: 0), CGPoint(x: -200, y: 0)])
        #expect(near(c, -52, 0))
    }

    @Test func etaPillSkippedWhenNoSpotFits() {
        #expect(pill([CGPoint(x: 0, y: 0), CGPoint(x: 40, y: 0)]) == nil)   // line too short
        #expect(pill([CGPoint(x: 0, y: 0), CGPoint(x: 200, y: 0)]) { _ in false } == nil)
    }

    // A straight route north along lon 14.0; the fork at 50.003 (0.001° lat ≈ 111 m).
    private let ahead = (0...10).map { CLLocationCoordinate2D(latitude: 50.0 + Double($0) * 0.001, longitude: 14.0) }
    private let fork = CLLocationCoordinate2D(latitude: 50.003, longitude: 14.0)

    @Test func forkAheadOfTheRiderIsNotPassed() {
        let rider = CLLocationCoordinate2D(latitude: 50.0015, longitude: 14.0)
        #expect(!MapViewSource.forkPassed(fork, rider: rider, routeAhead: Array(ahead[1...])))
    }

    @Test func forkBehindTheRiderIsPassedEvenOffTheRouteAhead() {
        // Rider ~55 m past the fork on the segment that starts AT the fork,
        // and well past it (the fork no longer in the route ahead at all).
        let near = CLLocationCoordinate2D(latitude: 50.0035, longitude: 14.0)
        #expect(MapViewSource.forkPassed(fork, rider: near, routeAhead: Array(ahead[3...])))
        let far = CLLocationCoordinate2D(latitude: 50.0075, longitude: 14.0)
        #expect(MapViewSource.forkPassed(fork, rider: far, routeAhead: Array(ahead[7...])))
    }

    @Test func forkAtTheStartShowsUntilTheRiderLeavesIt() {
        let start = ahead[0]
        #expect(!MapViewSource.forkPassed(start, rider: start, routeAhead: ahead))
        let rider = CLLocationCoordinate2D(latitude: 50.0005, longitude: 14.0)   // ~55 m on
        #expect(MapViewSource.forkPassed(start, rider: rider, routeAhead: ahead))
    }
}

/// `RiderGlide`: the drawn rider trails the real fixes by one glide and never
/// runs past the latest one, so its error stays bounded and every fix
/// corrects it, forward or back.
struct RiderGlideTests {
    private let a = CLLocationCoordinate2D(latitude: 50.0, longitude: 14.0)
    /// ~28 m north of `a`: one second at 100 km/h.
    private let b = CLLocationCoordinate2D(latitude: 50.00025, longitude: 14.0)

    private func meters(_ p: CLLocationCoordinate2D?, _ q: CLLocationCoordinate2D) -> Double {
        guard let p else { return .infinity }
        return CLLocation(latitude: p.latitude, longitude: p.longitude)
            .distance(from: CLLocation(latitude: q.latitude, longitude: q.longitude))
    }

    @Test func firstFixIsDrawnWhereItIs() {
        var g = RiderGlide()
        #expect(g.position(at: 0) == nil)
        g.retarget(a, interval: .infinity, now: 10)
        #expect(meters(g.position(at: 10), a) < 0.01)
    }

    @Test func glidesToTheNextFixOverTheFixIntervalAndStops() {
        var g = RiderGlide()
        g.retarget(a, interval: .infinity, now: 0)
        g.retarget(b, interval: 1, now: 1)
        #expect(meters(g.position(at: 1), a) < 0.01)           // starts where it was
        let mid = meters(g.position(at: 1.5), a)
        #expect(abs(mid - meters(b, a) / 2) < 0.1)             // halfway after half the interval
        #expect(meters(g.position(at: 2), b) < 0.01)
        #expect(meters(g.position(at: 9), b) < 0.01)           // never past the fix
    }

    @Test func aNewFixMidGlideContinuesFromTheDrawnPositionEvenBackwards() {
        var g = RiderGlide()
        g.retarget(a, interval: .infinity, now: 0)
        g.retarget(b, interval: 1, now: 1)
        let before = g.position(at: 1.5)!
        g.retarget(a, interval: 0.5, now: 1.5)                  // the rider was actually behind
        #expect(meters(g.position(at: 1.5), before) < 0.01)     // no jump
        #expect(meters(g.position(at: 2.0), a) < 0.01)          // back on the real fix
    }

    @Test func farStepsLongSilencesAndTheAntimeridianJump() {
        var g = RiderGlide()
        g.retarget(a, interval: .infinity, now: 0)
        let far = CLLocationCoordinate2D(latitude: 50.002, longitude: 14.0)   // ~222 m
        g.retarget(far, interval: 1, now: 1)
        #expect(meters(g.position(at: 1), far) < 0.01)
        var s = RiderGlide()                                                   // 28 m step, but
        s.retarget(a, interval: .infinity, now: 0)                             // after GPS silence
        s.retarget(b, interval: RiderGlide.maxGlideSeconds + 1, now: 5)
        #expect(meters(s.position(at: 5), b) < 0.01)
        var w = RiderGlide()
        w.retarget(CLLocationCoordinate2D(latitude: 0, longitude: 179.9999), interval: .infinity, now: 0)
        let east = CLLocationCoordinate2D(latitude: 0, longitude: -179.9999)
        w.retarget(east, interval: 1, now: 1)
        #expect(meters(w.position(at: 1), east) < 0.01)
    }

    @Test func anOutOfOrderFixStillGlidesInsteadOfFreezing() {
        var g = RiderGlide()
        g.retarget(a, interval: .infinity, now: 0)
        g.retarget(b, interval: -0.5, now: 1)
        let half = meters(g.position(at: 1 + RiderGlide.minGlideSeconds / 2), a)
        #expect(abs(half - meters(b, a) / 2) < 0.1)
        #expect(meters(g.position(at: 1 + RiderGlide.minGlideSeconds), b) < 0.01)
    }

    @Test func theMapTurnsInStepWithThePositionTheShortWay() {
        var g = RiderGlide()
        g.retarget(a, course: 350, shownCourse: 350, interval: .infinity, now: 0)
        g.retarget(b, course: 80, shownCourse: 350, interval: 1, now: 1)     // 90° right, across north
        #expect(abs(g.heading(at: 1)! - 350) < 1e-9)
        #expect(abs(g.heading(at: 1.5)! - 35) < 1e-9)                        // halfway, the short way
        #expect(abs(g.heading(at: 2)! - 80) < 1e-9)
        #expect(abs(g.heading(at: 9)! - 80) < 1e-9)
        g.retarget(a, course: 350, shownCourse: 80, interval: 1, now: 3)      // 90° left across north
        #expect(abs(g.heading(at: 3.5)! - 35) < 1e-9)
        g.retarget(b, course: nil, shownCourse: 300, interval: 1, now: 5)     // slow: no course
        #expect(g.heading(at: 5.5) == nil)
    }

    @Test func aPositionJumpStillTurnsOverASecond() {
        var g = RiderGlide()
        g.retarget(a, course: 0, shownCourse: 0, interval: .infinity, now: 0)
        g.retarget(b, course: 0, shownCourse: 0, interval: 2, now: 1)        // a 2 s glide first
        let far = CLLocationCoordinate2D(latitude: 50.01, longitude: 14.0)   // ~1.1 km: jump
        g.retarget(far, course: 90, shownCourse: 0, interval: 1, now: 3)
        #expect(meters(g.position(at: 3), far) < 0.01)
        #expect(abs(g.heading(at: 3.5)! - 45) < 1e-9)                        // 1 s, not the 2 s before
    }

    @Test func onlyAMovingFixWithACourseSteersTheMap() {
        func fix(speed: Double, course: Double) -> Fix {
            Fix(coordinate: a, altitude: 0, horizontalAccuracy: 5, speed: speed, course: course, timestamp: .now)
        }
        #expect(fix(speed: Fix.courseMinSpeed, course: 42).usableCourse == 42)
        #expect(fix(speed: Fix.courseMinSpeed - 0.1, course: 42).usableCourse == nil)   // too slow
        #expect(fix(speed: 20, course: 0).usableCourse == 0)                             // due north
        #expect(fix(speed: 20, course: -1).usableCourse == nil)                          // unknown
        #expect(fix(speed: -1, course: 42).usableCourse == nil)                          // speed unknown
    }

    @Test func theGreyLineEndsAtTheDrawnRider() {
        let p0 = CLLocationCoordinate2D(latitude: 49.9997, longitude: 14.0)
        let shown = CLLocationCoordinate2D(latitude: 50.0001, longitude: 14.0)
        func lats(_ c: [CLLocationCoordinate2D]) -> [Double] { c.map(\.latitude) }
        // Ends at the latest fix (ahead of the rider): replaced.
        #expect(lats(RiderGlide.breadcrumb([p0, a, b], endingAt: shown, last: b, previous: a))
                == [p0.latitude, a.latitude, shown.latitude])
        // Ends at the fix before (a real vertex): kept, rider appended.
        #expect(lats(RiderGlide.breadcrumb([p0, a], endingAt: shown, last: b, previous: a))
                == [p0.latitude, a.latitude, shown.latitude])
        // Ends at an older point, or empty: untouched.
        #expect(lats(RiderGlide.breadcrumb([p0], endingAt: shown, last: b, previous: a)) == [p0.latitude])
        #expect(RiderGlide.breadcrumb([], endingAt: shown, last: b, previous: a).isEmpty)
    }

    @Test func aCourseJumpOverNinetyDegreesIsLeftToTheDampedLerp() {
        var g = RiderGlide()
        g.retarget(a, course: 0, shownCourse: 0, interval: .infinity, now: 0)
        g.retarget(b, course: 90, shownCourse: 0, interval: 1, now: 1)       // a corner: glides
        #expect(abs(g.heading(at: 1.5)! - 45) < 1e-9)
        g.retarget(a, course: 271, shownCourse: 90, interval: 1, now: 2)     // 179°: bad course
        #expect(g.heading(at: 2.5) == nil)
        g.retarget(b, course: 270, shownCourse: 90, interval: 1, now: 3)     // 180° flip, no short way
        #expect(g.heading(at: 3.5) == nil)
        #expect(RiderGlide.turn(from: 350, to: 80) == 90 && RiderGlide.turn(from: 80, to: 300) == -140)
    }

    /// A replayed ride at 1 Hz, 100 km/h with jittery fix timing, then a
    /// hard stop: the drawn rider is never more than one fix interval of road
    /// behind, and sits on the rider within one interval of stopping.
    @Test func replayedRideStaysWithinOneIntervalAndSettlesOnStop() {
        var g = RiderGlide()
        let v = 27.8                       // m/s
        let degPerM = 1 / 111_320.0        // latitude
        var t = 0.0, y = 0.0, prev: Double? = nil
        var fixes: [(t: Double, y: Double)] = []
        let gaps = [1.0, 0.9, 1.1, 1.0, 1.2, 0.8, 1.0, 1.0]
        for gap in gaps { t += gap; y += v * gap; fixes.append((t, y)) }
        for _ in 0..<3 { t += 1; fixes.append((t, y)) }   // stopped
        var worst = 0.0
        for (i, f) in fixes.enumerated() {
            g.retarget(CLLocationCoordinate2D(latitude: 50 + f.y * degPerM, longitude: 14),
                       interval: prev.map { f.t - $0 } ?? .infinity, now: f.t)
            prev = f.t
            let next = i + 1 < fixes.count ? fixes[i + 1].t : f.t + 1
            var s = f.t
            while s < next {                                 // 4 fps between fixes
                let truth = i + 1 < fixes.count ? f.y + (fixes[i + 1].y - f.y) * (s - f.t) / (next - f.t) : f.y
                let drawn = (g.position(at: s)!.latitude - 50) / degPerM
                #expect(drawn <= truth + 0.01)               // never ahead of the rider
                if i > 0 { worst = max(worst, truth - drawn) }
                s += 0.25
            }
        }
        #expect(worst <= v * 1.2 + 1)                       // one (longest) fix interval of road
        let last = fixes.last!
        #expect(abs((g.position(at: last.t + 0.01)!.latitude - 50) / degPerM - last.y) < 0.01)
    }
}
