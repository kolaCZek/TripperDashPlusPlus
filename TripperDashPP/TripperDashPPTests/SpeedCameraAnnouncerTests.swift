//
//  SpeedCameraAnnouncerTests.swift
//  TripperDashPPTests
//
//  Tests the "when to speak" decision logic of `SpeedCameraAnnouncer.swift`:
//  a camera fires once when the rider enters the warning radius AND it is
//  ahead (by heading cone, or along the route polyline when there is
//  one), never fires for a camera behind the rider or on a parallel road,
//  warns once per pass, and resets cleanly. Also covers the average-speed
//  section tracker and Overpass section/device decoding, the section-end
//  camera filter, camera-data merging / bbox coverage, and the
//  `SpeedLimitWarner` ("Speed limit N") episode rules. Pure value types,
//  run headless (no CoreLocation).
//
//  Geometry note: 0.001° of latitude ≈ 111 m; 0.001° of longitude at
//  ~50°N ≈ 71 m. The fixtures below sit a rider at (50.0, 14.0) and place
//  cameras due north/south at known offsets so distance and bearing are
//  predictable.
//

import CoreLocation
import Foundation
import MapKit
import Testing
@testable import TripperDashPP

struct SpeedCameraAnnouncerTests {

    private typealias Target = SpeedCameraAnnouncer.Target

    // A camera ~222 m due north of the rider (0.002° lat). Well inside the
    // 400 m radius, bearing 0° (north).
    private let camNorth = Target(id: 1, latitude: 50.002, longitude: 14.0)
    // A camera ~222 m due south of the rider. Bearing 180°.
    private let camSouth = Target(id: 2, latitude: 49.998, longitude: 14.0)
    // A camera ~1.1 km due north — outside the warning radius.
    private let camFarNorth = Target(id: 3, latitude: 50.010, longitude: 14.0)

    private let riderLat = 50.0
    private let riderLon = 14.0

    @Test func firesOnceWhenAheadAndClose() {
        var a = SpeedCameraAnnouncer()
        // Heading north (0°), camera due north and close → fire.
        let hit = a.onTick(riderLat: riderLat, riderLon: riderLon,
                           headingDegrees: 0, cameras: [camNorth])
        #expect(hit?.id == 1)
        // Same tick data again → already fired, silence.
        let again = a.onTick(riderLat: riderLat, riderLon: riderLon,
                            headingDegrees: 0, cameras: [camNorth])
        #expect(again == nil)
    }

    @Test func aDroppedWarningIsAnnouncedAgain() {
        var a = SpeedCameraAnnouncer()
        let dropped = a.onTick(riderLat: riderLat, riderLon: riderLon,
                               headingDegrees: 0, cameras: [camNorth])
        a.notSpoken(camNorth)   // the voice was busy
        let retried = a.onTick(riderLat: riderLat + 0.0002, riderLon: riderLon,
                               headingDegrees: 0, cameras: [camNorth])
        let after = a.onTick(riderLat: riderLat + 0.0004, riderLon: riderLon,
                             headingDegrees: 0, cameras: [camNorth])
        #expect(dropped?.id == 1)
        #expect(retried?.id == 1)
        #expect(after == nil)
    }

    @Test func doesNotFireForCameraBehind() {
        var a = SpeedCameraAnnouncer()
        // Heading north (0°) but the camera is due south (bearing 180°) —
        // behind the rider, already passed → no warning.
        let hit = a.onTick(riderLat: riderLat, riderLon: riderLon,
                          headingDegrees: 0, cameras: [camSouth])
        #expect(hit == nil)
    }

    @Test func doesNotFireBeyondRadius() {
        var a = SpeedCameraAnnouncer()
        // Camera is ahead (north, heading north) but ~1.1 km away → silent.
        let hit = a.onTick(riderLat: riderLat, riderLon: riderLon,
                          headingDegrees: 0, cameras: [camFarNorth])
        #expect(hit == nil)
    }

    @Test func unknownHeadingFallsBackToProximity() {
        var a = SpeedCameraAnnouncer()
        // course = -1 (stationary / unknown). Ahead-check is skipped, so a
        // close camera in ANY direction warns. The south camera is close.
        let hit = a.onTick(riderLat: riderLat, riderLon: riderLon,
                          headingDegrees: -1, cameras: [camSouth])
        #expect(hit?.id == 2)
    }

    @Test func picksNearestWhenSeveralQualify() {
        var a = SpeedCameraAnnouncer()
        // Two cameras ahead (both north, heading north): one at 222 m, one
        // that is nearer. The nearest must be chosen first.
        let nearer = Target(id: 10, latitude: 50.001, longitude: 14.0)  // ~111 m
        let farther = camNorth                                          // ~222 m
        let hit = a.onTick(riderLat: riderLat, riderLon: riderLon,
                          headingDegrees: 0, cameras: [farther, nearer])
        #expect(hit?.id == 10)
        // Next tick the nearer one is already fired; the farther one is still
        // ahead and close → now it fires.
        let hit2 = a.onTick(riderLat: riderLat, riderLon: riderLon,
                           headingDegrees: 0, cameras: [farther, nearer])
        #expect(hit2?.id == 1)
    }

    @Test func resetRearmsFiredCameras() {
        var a = SpeedCameraAnnouncer()
        #expect(a.onTick(riderLat: riderLat, riderLon: riderLon,
                        headingDegrees: 0, cameras: [camNorth])?.id == 1)
        // Already fired → silent.
        #expect(a.onTick(riderLat: riderLat, riderLon: riderLon,
                        headingDegrees: 0, cameras: [camNorth]) == nil)
        a.reset()
        // After reset the same camera warns again (re-ride of the road).
        #expect(a.onTick(riderLat: riderLat, riderLon: riderLon,
                        headingDegrees: 0, cameras: [camNorth])?.id == 1)
    }

    @Test func emptyCamerasAndBadFixAreSafe() {
        var a = SpeedCameraAnnouncer()
        #expect(a.onTick(riderLat: riderLat, riderLon: riderLon,
                        headingDegrees: 0, cameras: []) == nil)
        // Non-finite rider fix → nil, no crash.
        #expect(a.onTick(riderLat: .nan, riderLon: riderLon,
                        headingDegrees: 0, cameras: [camNorth]) == nil)
    }

    // MARK: - Geometry helpers

    @Test func haversineKnownDistance() {
        // ~222 m for 0.002° latitude at this latitude band.
        let d = RouteProjection.haversineMeters(
            lat1: 50.0, lon1: 14.0, lat2: 50.002, lon2: 14.0)
        #expect(d > 210 && d < 235)
    }

    @Test func bearingDueNorthIsZero() {
        let b = SpeedCameraAnnouncer.bearingDegrees(
            lat1: 50.0, lon1: 14.0, lat2: 50.002, lon2: 14.0)
        #expect(b < 1 || b > 359)
    }

    @Test func angularDifferenceWraps() {
        #expect(SpeedCameraAnnouncer.angularDifference(350, 10) == 20)
        #expect(SpeedCameraAnnouncer.angularDifference(0, 180) == 180)
        #expect(SpeedCameraAnnouncer.angularDifference(90, 90) == 0)
    }

    // MARK: - Along-route (sharp-bend fix)

    // A hairpin route: north up lon 14.0000 to 50.004, then back south down
    // a leg ~43 m east. A camera on the second leg is only a few hundred
    // metres ahead along the road.
    private let hairpin: [(lat: Double, lon: Double)] = [
        (50.0000, 14.0000),
        (50.0040, 14.0000),
        (50.0000, 14.0006),
    ]

    @Test func alongRouteFiresForCameraPastSharpBend() {
        var a = SpeedCameraAnnouncer()
        // Rider heading NORTH near the start of leg 1.
        let rider = (lat: 50.0010, lon: 14.0000)
        // Camera on leg 2 at 50.0035 — ~280 m straight-line (bearing ~9°).
        // Along the road it's ~393 m ahead (inside the 400 m warn radius)
        // → must fire.
        let cam = Target(id: 100, latitude: 50.0035, longitude: 14.0006)
        let hit = a.onTickAlongRoute(
            riderLat: rider.lat, riderLon: rider.lon,
            routeAhead: hairpin, headingDegrees: 0, cameras: [cam])
        #expect(hit?.id == 100)
        // Fires once.
        let again = a.onTickAlongRoute(
            riderLat: rider.lat, riderLon: rider.lon,
            routeAhead: hairpin, headingDegrees: 0, cameras: [cam])
        #expect(again == nil)
    }

    @Test func alongRouteDoesNotFireForCameraBehindOnRoute() {
        var a = SpeedCameraAnnouncer()
        // Straight north line; rider well up it, camera further back.
        let route: [(lat: Double, lon: Double)] = [(50.000, 14.0), (50.010, 14.0)]
        let cam = Target(id: 101, latitude: 50.002, longitude: 14.0)
        let hit = a.onTickAlongRoute(
            riderLat: 50.006, riderLon: 14.0,
            routeAhead: route, headingDegrees: 0, cameras: [cam])
        #expect(hit == nil)
    }

    @Test func alongRouteRespectsWarnRadius() {
        var a = SpeedCameraAnnouncer()
        let route: [(lat: Double, lon: Double)] = [(50.000, 14.0), (50.020, 14.0)]
        // Camera ~1.1 km ahead along the road (0.010° ≈ 1113 m) → beyond the
        // 400 m warn radius → silent.
        let cam = Target(id: 102, latitude: 50.010, longitude: 14.0)
        let hit = a.onTickAlongRoute(
            riderLat: 50.000, riderLon: 14.0,
            routeAhead: route, headingDegrees: 0, cameras: [cam])
        #expect(hit == nil)
        // A closer camera (~334 m ahead) fires.
        let near = Target(id: 103, latitude: 50.003, longitude: 14.0)
        let hit2 = a.onTickAlongRoute(
            riderLat: 50.000, riderLon: 14.0,
            routeAhead: route, headingDegrees: 0, cameras: [near])
        #expect(hit2?.id == 103)
    }

    @Test func alongRouteFallsBackToConeWithoutPolyline() {
        var a = SpeedCameraAnnouncer()
        // Empty polyline → fall back to the cone logic: north camera, heading
        // north, close → fires exactly like the classic path.
        let hit = a.onTickAlongRoute(
            riderLat: riderLat, riderLon: riderLon,
            routeAhead: [], headingDegrees: 0, cameras: [camNorth])
        #expect(hit?.id == 1)
        // And a behind camera still doesn't (cone rejects south).
        var b = SpeedCameraAnnouncer()
        let miss = b.onTickAlongRoute(
            riderLat: riderLat, riderLon: riderLon,
            routeAhead: [], headingDegrees: 0, cameras: [camSouth])
        #expect(miss == nil)
    }

    @Test func alongRouteRejectsParallelRoadCamera() {
        var a = SpeedCameraAnnouncer()
        let route: [(lat: Double, lon: Double)] = [(50.000, 14.0), (50.010, 14.0)]
        // Camera ~350 m east of the route (parallel road) → lateral gate
        // rejects it even though it's "ahead" in latitude.
        let cam = Target(id: 104, latitude: 50.004, longitude: 14.005)
        let hit = a.onTickAlongRoute(
            riderLat: 50.001, riderLon: 14.0,
            routeAhead: route, headingDegrees: 0, cameras: [cam])
        #expect(hit == nil)
    }

    // MARK: - Average-speed sections

    /// Straight route due north along lon 14.0, a vertex every 0.001° lat
    /// (~111 m). Section `from` 50.010 → `to` 50.020 (~1.11 km), its nodes
    /// ~21 m off the line like real carriageway nodes. The opposite
    /// carriageway's relation runs the other way and must never engage.
    private let route = (0...30).map { (lat: 50.0 + Double($0) * 0.001, lon: 14.0) }
    private let northbound = SpeedSection(id: 10, fromLat: 50.010, fromLon: 14.0003,
                                          toLat: 50.020, toLon: 14.0003, maxspeedKmh: 80)
    private let southbound = SpeedSection(id: 11, fromLat: 50.020, fromLon: 13.9997,
                                          toLat: 50.010, toLon: 13.9997, maxspeedKmh: 80)

    /// Ride the route at a constant 20 m/s (72 km/h), 1 Hz, returning the
    /// per-tick readings.
    private func rideThrough(_ sections: [SpeedSection]) -> [SpeedSectionTracker.Reading?] {
        var tracker = SpeedSectionTracker()
        let t0 = Date(timeIntervalSince1970: 0)
        var readings: [SpeedSectionTracker.Reading?] = []
        for t in 0..<160 {
            let lat = 50.0005 + 20.0 / 111_195.0 * Double(t)
            guard lat < 50.029 else { break }
            let seg = Int((lat - 50.0) / 0.001)
            readings.append(tracker.onTick(
                riderLat: lat, riderLon: 14.0,
                time: t0.addingTimeInterval(Double(t)),
                routeAhead: Array(route[seg...]),
                sections: sections))
        }
        return readings
    }

    @Test func sectionAverageMatchesSteadySpeed() {
        let inside = rideThrough([northbound]).compactMap { $0 }
        // ~1.11 km at 20 m/s ≈ 55 ticks inside, then the panel goes away.
        #expect(inside.count > 50 && inside.count < 60)
        #expect(inside.first?.averageKmh == nil)          // first seconds: no figure yet
        #expect(inside.first?.limitKmh == 80)
        let averages = inside.compactMap(\.averageKmh)
        #expect(!averages.isEmpty)
        #expect(averages.allSatisfy { abs($0 - 72) < 2 })
        #expect(inside.last!.remainingMeters < 30)
        #expect(abs(inside.first!.lengthMeters - 1_112) < 15)
    }

    @Test func sectionPanelHidesAfterTheEndPoint() {
        let readings = rideThrough([northbound])
        let lastInside = readings.lastIndex { $0 != nil }!
        #expect(readings[(lastInside + 1)...].allSatisfy { $0 == nil })
    }

    @Test func oppositeCarriagewaySectionNeverEngages() {
        #expect(rideThrough([southbound]).allSatisfy { $0 == nil })
    }

    @Test func sectionsNeedFromAndToRoles() throws {
        let json = """
        {"elements":[
          {"type":"node","id":1,"lat":50.0,"lon":14.0,"tags":{"highway":"speed_camera"}},
          {"type":"relation","id":7,"tags":{"maxspeed":"50"},
           "members":[{"type":"node","ref":2,"role":"from"},{"type":"node","ref":3,"role":"to"}]},
          {"type":"relation","id":8,
           "members":[{"type":"node","ref":2,"role":""},{"type":"node","ref":3,"role":""}]},
          {"type":"node","id":2,"lat":50.01,"lon":14.0},
          {"type":"node","id":3,"lat":50.02,"lon":14.0}
        ]}
        """
        let elements = try JSONDecoder()
            .decode(SpeedCameraService.OverpassResponse.self, from: Data(json.utf8)).elements
        let sections = SpeedCameraService.makeSections(elements)
        #expect(sections.map(\.id) == [7])
        #expect(sections.first?.maxspeedKmh == 50)
        #expect(sections.first?.toLat == 50.02)
        // Bare from/to nodes are not cameras.
        #expect(SpeedCameraService.makeCameras(elements).map(\.id) == [1])
    }

    @Test func sectionDevicesBecomeSectionCameras() throws {
        // Shape of the Nove Ouholice II/608 section: no highway=speed_camera
        // node, only man_made=surveillance devices on the relation. Node 5 is
        // also a tagged camera and must not be emitted twice.
        let json = """
        {"elements":[
          {"type":"node","id":5,"lat":50.1,"lon":14.1,"tags":{"highway":"speed_camera"}},
          {"type":"relation","id":7,"tags":{"maxspeed":"50"},
           "members":[{"type":"node","ref":2,"role":"from"},{"type":"node","ref":4,"role":"device"},
                      {"type":"node","ref":5,"role":"device"},{"type":"node","ref":3,"role":"to"}]},
          {"type":"node","id":2,"lat":50.01,"lon":14.0},
          {"type":"node","id":3,"lat":50.02,"lon":14.0},
          {"type":"node","id":4,"lat":50.011,"lon":14.0},
          {"type":"node","id":5,"lat":50.1,"lon":14.1}
        ]}
        """
        let elements = try JSONDecoder()
            .decode(SpeedCameraService.OverpassResponse.self, from: Data(json.utf8)).elements
        let cams = SpeedCameraService.makeCameras(elements)
        #expect(cams.map(\.id) == [5, 4])
        #expect(cams.allSatisfy { $0.isSection && $0.maxspeedKmh == 50 })
    }

    @Test func sharedDeviceKeepsKnownLimitAndLimitlessDeviceStays() throws {
        let json = """
        {"elements":[
          {"type":"relation","id":7,"tags":{"maxspeed":"50"},
           "members":[{"type":"node","ref":4,"role":"device"}]},
          {"type":"relation","id":8,
           "members":[{"type":"node","ref":4,"role":"device"},{"type":"node","ref":6,"role":"device"}]},
          {"type":"node","id":4,"lat":50.011,"lon":14.0},
          {"type":"node","id":6,"lat":50.012,"lon":14.0}
        ]}
        """
        let elements = try JSONDecoder()
            .decode(SpeedCameraService.OverpassResponse.self, from: Data(json.utf8)).elements
        let cams = SpeedCameraService.makeCameras(elements)
        #expect(cams.map(\.id) == [4, 6])
        #expect(cams.map(\.maxspeedKmh) == [50, nil])
    }

    /// Short (~333 m, under the 400 m warn radius) two-way section with a
    /// device at each end, shared by both relations like II/608: only the
    /// start camera may be announced, never the end one.
    @Test func sectionEndCameraIsNotAnnounced() {
        let north = SpeedSection(id: 20, fromLat: 50.010, fromLon: 14.0003,
                                 toLat: 50.013, toLon: 14.0003, maxspeedKmh: 50)
        let south = SpeedSection(id: 21, fromLat: 50.013, fromLon: 14.0003,
                                 toLat: 50.010, toLon: 14.0003, maxspeedKmh: 50)
        let startCam = Target(id: 1, latitude: 50.010, longitude: 14.0003)
        let endCam = Target(id: 2, latitude: 50.013, longitude: 14.0003)
        var tracker = SpeedSectionTracker()
        var announcer = SpeedCameraAnnouncer()
        var fired: [Int64] = []
        let t0 = Date(timeIntervalSince1970: 0)
        for t in 0..<160 {
            let lat = 50.0005 + 20.0 / 111_195.0 * Double(t)
            guard lat < 50.029 else { break }
            let ahead = Array(route[Int((lat - 50.0) / 0.001)...])
            _ = tracker.onTick(riderLat: lat, riderLon: 14.0,
                               time: t0.addingTimeInterval(Double(t)),
                               routeAhead: ahead, sections: [north, south])
            let targets = SpeedCameraAnnouncer.excludingSectionEnds(
                [startCam, endCam], ends: tracker.endPoints)
            if let hit = announcer.onTickAlongRoute(riderLat: lat, riderLon: 14.0,
                                                    routeAhead: ahead, headingDegrees: 0,
                                                    cameras: targets) {
                fired.append(hit.id)
            }
        }
        #expect(fired == [1])
    }

    @Test func rerouteFetchMergesWithoutDuplicates() {
        let a = SpeedCameraData(cameras: [], sections: [northbound])
        let b = SpeedCameraData(cameras: [], sections: [northbound, southbound])
        #expect(a.merged(with: b).sections.map(\.id) == [10, 11])
    }

    @Test func coverageContainsOnlyRoutesInsideIt() {
        let covered = SpeedCameraService.BBox(south: 50.0, west: 14.0, north: 50.1, east: 14.1)
        #expect(covered.contains(.init(south: 50.02, west: 14.02, north: 50.08, east: 14.08)))
        #expect(!covered.contains(.init(south: 50.02, west: 14.02, north: 50.2, east: 14.08)))
    }
}

/// Cameras and sections on routes that pass the same place twice, ridden with
/// the navigator's own cursor (`PolylineMath.nearestSegment`) so `routeAhead`
/// is what the app hands over. x = metres east, y = metres north of 50°N 14°E.
struct AlertsAlongRouteTests {

    private typealias Target = SpeedCameraAnnouncer.Target

    /// 3 km north, 3 m across, back south: 6,003 m.
    private let outAndBack: [(Double, Double)] = [(0, 0), (0, 3000), (3, 3000), (3, 0)]

    private func pt(_ x: Double, _ y: Double) -> CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: 50 + y / 111_195,
                               longitude: 14 + x / (111_195 * cos(50 * .pi / 180)))
    }

    private func camera(_ id: Int64, _ x: Double, _ y: Double) -> Target {
        Target(id: id, latitude: pt(x, y).latitude, longitude: pt(x, y).longitude)
    }

    /// Point `s` metres along `corners`, and the course there.
    private func position(_ corners: [(Double, Double)], _ s: Double) -> (at: CLLocationCoordinate2D, course: Double) {
        var left = s
        for i in 0..<(corners.count - 1) {
            let a = corners[i], b = corners[i + 1]
            let len = hypot(b.0 - a.0, b.1 - a.1)
            if left <= len || i == corners.count - 2 {
                let t = min(1, left / len)
                let course = atan2(b.0 - a.0, b.1 - a.1) * 180 / .pi
                return (pt(a.0 + (b.0 - a.0) * t, a.1 + (b.1 - a.1) * t), course < 0 ? course + 360 : course)
            }
            left -= len
        }
        return (pt(corners[0].0, corners[0].1), 0)
    }

    private func length(_ corners: [(Double, Double)]) -> Double {
        var total = 0.0
        for (a, b) in zip(corners, corners.dropFirst()) { total += hypot(b.0 - a.0, b.1 - a.1) }
        return total
    }

    /// A fix at each of `alongs` (default: 20 m/s, 1 Hz), the route's
    /// vertices ~50 m apart.
    private func ride(_ corners: [(Double, Double)], alongs: [Double]? = nil,
                      _ tick: (_ along: Double, _ time: Date, _ fix: CLLocationCoordinate2D,
                               _ ahead: [(lat: Double, lon: Double)]) -> Void) {
        let total = length(corners)
        var coords: [CLLocationCoordinate2D] = []
        for s in stride(from: 0.0, to: total, by: 50) { coords.append(position(corners, s).at) }
        coords.append(position(corners, total).at)
        let line = MKPolyline(coordinates: coords, count: coords.count)
        var cursor = 0
        for (i, s) in (alongs ?? Array(stride(from: 20.0, to: total - 20, by: 20))).enumerated() {
            let p = position(corners, s)
            cursor = PolylineMath.nearestSegment(on: line, from: cursor, to: p.at,
                                                 preferContinuity: true, course: p.course).segmentIndex
            tick(s, Date(timeIntervalSince1970: Double(i)), p.at,
                 coords[cursor...].map { (lat: $0.latitude, lon: $0.longitude) })
        }
    }

    /// Metres along the ride of every callout.
    private func callouts(_ corners: [(Double, Double)], _ cameras: [Target], alongs: [Double]? = nil) -> [Double] {
        var announcer = SpeedCameraAnnouncer()
        var said: [Double] = []
        ride(corners, alongs: alongs) { along, _, fix, ahead in
            let hit = announcer.onTickAlongRoute(riderLat: fix.latitude, riderLon: fix.longitude,
                                                 routeAhead: ahead, headingDegrees: 0, cameras: cameras)
            if hit != nil { said.append(along) }
        }
        return said
    }

    @Test func outAndBackWarnsOnBothPasses() {
        // Mapped on the return line, 3 m from the way out.
        let said = callouts(outAndBack, [camera(1, 3, 1500)])
        #expect(said.count == 2)
        #expect(abs((said.first ?? 0) - 1100) <= 25)
        #expect(abs((said.last ?? 0) - 4103) <= 25)
    }

    @Test func eachLapOfALoopWarns() {
        let lap: [(Double, Double)] = [(0, 0), (0, 1000), (1000, 1000), (1000, 0), (0, 0)]
        let said = callouts(lap + lap.dropFirst(), [camera(1, 5, 700)])
        #expect(said.count == 2)
        #expect(abs((said.last ?? 0) - 4300) <= 25)
    }

    @Test func figureEightWarnsForTheBranchTheCameraStandsOn() {
        // Up the south-north road, a loop round, then west-east across it;
        // the camera is 200 m east of the crossing.
        let eight: [(Double, Double)] = [(0, -1500), (0, 1000), (-1500, 1000), (-1500, 0), (1500, 0)]
        let said = callouts(eight, [camera(1, 200, 0)])
        #expect(said.count == 1)
        #expect(abs((said.first ?? 0) - 6300) <= 25)
        // On the crossing itself: one for each road.
        let onIt = callouts(eight, [camera(1, 2, 2)])
        #expect(onIt.count == 2)
        #expect(abs((onIt.first ?? 0) - 1100) <= 25 && abs((onIt.last ?? 0) - 6100) <= 25)
    }

    @Test func gpsGapWarnsOnlyForWhatIsStillAhead() {
        let before = Array(stride(from: 20.0, through: 500, by: 20))
        let after = Array(stride(from: 2250.0, to: 2900, by: 20))
        let said = callouts(outAndBack, [camera(1, 0, 1500), camera(2, 0, 2600)], alongs: before + after)
        let expected: [Double] = [2250]
        #expect(said == expected)
    }

    @Test func aRiderFarFromTheFirstSegmentIsFoundOnTheFirstPass() throws {
        let ahead = outAndBack.map { (lat: pt($0.0, $0.1).latitude, lon: pt($0.0, $0.1).longitude) }
        // The route's first 100 m are a side road: the rider is 2 km past it.
        let start = pt(-100, 0)
        let rider = try #require(RouteProjection.RiderAhead(
            rider: .init(latitude: pt(1, 2030).latitude, longitude: pt(1, 2030).longitude),
            routeAhead: [(lat: start.latitude, lon: start.longitude)] + ahead, reach: 600))
        #expect(abs(rider.alongMeters - 2130) < 5)
    }

    @Test func passedCameraWarnsAgainOnlyAfterItWasLeftBehind() {
        var a = SpeedCameraAnnouncer()
        let cam = camera(1, 0, 300)
        func tick(_ y: Double) -> Bool {
            let p = pt(0, y), end = pt(0, 5000)
            return a.onTickAlongRoute(riderLat: p.latitude, riderLon: p.longitude,
                                      routeAhead: [(lat: p.latitude, lon: p.longitude),
                                                   (lat: end.latitude, lon: end.longitude)],
                                      headingDegrees: 0, cameras: [cam]) != nil
        }
        let first = tick(0), reroute = tick(20), away = tick(1100), again = tick(0)
        #expect(first && !reroute && !away && again)
    }

    @Test func aBlockRiddenRoundWarnsOnBothPasses() {
        // Past the camera, once round the block and past it again, never
        // far away from it.
        for side in [200.0, 400.0] {
            let block: [(Double, Double)] = [(0, -1500), (0, side), (-side, side), (-side, 0), (1500, 0)]
            let said = callouts(block, [camera(1, -30, 0)])
            let secondPass = 1500 + 4 * side - 30
            #expect(said.count == 2, "side \(side)")
            #expect(abs((said.first ?? 0) - 1100) <= 25)
            #expect((said.last ?? 0) < secondPass - 60)
        }
    }

    @Test func standingNextToACameraDoesNotRepeatTheWarning() {
        var a = SpeedCameraAnnouncer()
        let cam = camera(1, 0, 300), end = pt(0, 5000)
        func warns(_ x: Double, _ y: Double) -> Bool {
            let p = pt(x, y)
            return a.onTickAlongRoute(riderLat: p.latitude, riderLon: p.longitude,
                                      routeAhead: [(lat: pt(0, 0).latitude, lon: pt(0, 0).longitude),
                                                   (lat: end.latitude, lon: end.longitude)],
                                      headingDegrees: 0, cameras: [cam]) != nil
        }
        let first = warns(0, 200)
        var repeated = 0
        for k in 0..<600 where warns(4 * sin(Double(k) * 2.1), 200 + 4 * cos(Double(k) * 1.7)) { repeated += 1 }
        #expect(first)
        #expect(repeated == 0)
    }

    @Test func outAndBackRidesEachDirectionOfASectionOnce() {
        let a = pt(2, 1000), b = pt(2, 2000)
        let up = SpeedSection(id: 10, fromLat: a.latitude, fromLon: a.longitude,
                              toLat: b.latitude, toLon: b.longitude, maxspeedKmh: 80)
        let down = SpeedSection(id: 11, fromLat: b.latitude, fromLon: b.longitude,
                                toLat: a.latitude, toLon: a.longitude, maxspeedKmh: 70)
        var tracker = SpeedSectionTracker()
        var announcer = SpeedCameraAnnouncer()
        var insideUp: [Double] = [], insideDown: [Double] = [], averages: [Double] = [], said: [Int64] = []
        ride(outAndBack) { along, time, fix, ahead in
            if let r = tracker.onTick(riderLat: fix.latitude, riderLon: fix.longitude, time: time,
                                      routeAhead: ahead, sections: [up, down]) {
                if r.limitKmh == 80 { insideUp.append(along) } else { insideDown.append(along) }
                if let avg = r.averageKmh { averages.append(avg) }
            }
            let targets = SpeedCameraAnnouncer.excludingSectionEnds(
                [camera(1, 2, 1000), camera(2, 2, 2000)], ends: tracker.endPoints)
            if let hit = announcer.onTickAlongRoute(riderLat: fix.latitude, riderLon: fix.longitude,
                                                    routeAhead: ahead, headingDegrees: 0, cameras: targets) {
                said.append(hit.id)
            }
        }
        #expect(abs((insideUp.first ?? 0) - 1000) <= 40 && abs((insideUp.last ?? 0) - 2000) <= 40)
        #expect(abs((insideDown.first ?? 0) - 4003) <= 40 && abs((insideDown.last ?? 0) - 5003) <= 40)
        #expect(!averages.isEmpty && averages.allSatisfy { abs($0 - 72) < 4 })
        // Each direction is announced at its own start, never at its end.
        let expected: [Int64] = [1, 2]
        #expect(said == expected)
    }

    @Test func aGapOverAWholeSectionDoesNotEnterIt() {
        let a = pt(2, 1000), b = pt(2, 2000)
        let up = SpeedSection(id: 10, fromLat: a.latitude, fromLon: a.longitude,
                              toLat: b.latitude, toLon: b.longitude, maxspeedKmh: 80)
        var tracker = SpeedSectionTracker()
        var inside = 0
        let before = Array(stride(from: 20.0, through: 940, by: 20))
        let after = Array(stride(from: 2200.0, through: 2800, by: 20))
        ride(outAndBack, alongs: before + after) { _, time, fix, ahead in
            let reading = tracker.onTick(riderLat: fix.latitude, riderLon: fix.longitude, time: time,
                                         routeAhead: ahead, sections: [up])
            if reading != nil { inside += 1 }
        }
        #expect(inside == 0)
    }
}

/// Road hazards: OSM tags → kind, Overpass decode, matching to the route,
/// and when `RoadHazardAnnouncer` speaks (distances, cluster, town rule,
/// MapKit railroad step). Route: straight north from (50.0, 14.0), so
/// 0.001° lat ≈ 111 m ahead and 0.0001° lon ≈ 7.2 m sideways.
struct RoadHazardTests {

    private let route: [(lat: Double, lon: Double)] = [(50.0, 14.0), (50.02, 14.0)]
    private func bump(_ id: Int64, _ dLat: Double, _ dLon: Double = 0) -> RoadHazard {
        RoadHazard(id: id, lat: 50.0 + dLat, lon: 14.0 + dLon, kind: .bump)
    }

    @Test func longRouteFetchesHazardsPerPiece() {
        // ~110 km north-east from (50.0, 14.0), 1 km steps (five 20 km
        // pieces and a 10 km tail): its whole box (~80×81 km) is over the
        // cap; the pieces are each under it.
        let long = (0...110).map { CLLocationCoordinate2D(latitude: 50 + Double($0) * 0.0064,
                                                          longitude: 14 + Double($0) * 0.01) }
        #expect(SpeedCameraService.boundingBox(of: long, bufferMeters: SpeedCameraService.corridorBufferMeters)
            .areaKm2 > SpeedCameraService.hazardMaxBoxKm2)
        let boxes = SpeedCameraService.hazardPieces(of: long)
        #expect(boxes.count >= 4)
        #expect(boxes.allSatisfy { $0.areaKm2 <= SpeedCameraService.hazardMaxBoxKm2 })
        // The whole route is covered, the end included.
        #expect(long.allSatisfy { p in boxes.contains {
            $0.south <= p.latitude && p.latitude <= $0.north && $0.west <= p.longitude && p.longitude <= $0.east
        } })

        // Claimed: the same route fetches nothing again; a reroute that
        // leaves it 30 km in for a parallel road 10 km east fetches only
        // the new road's pieces.
        #expect(SpeedCameraService.hazardPieces(of: long, notIn: boxes).isEmpty)
        let reroute = long.prefix(31) + (0...40).map { CLLocationCoordinate2D(latitude: 50.192 + Double($0) * 0.0064,
                                                                           longitude: 14.44 + Double($0) * 0.01) }
        let fresh = SpeedCameraService.hazardPieces(of: Array(reroute), notIn: boxes)
        #expect(!fresh.isEmpty && fresh.count < SpeedCameraService.hazardPieces(of: Array(reroute)).count)
    }

    @Test func tagsToKind() {
        for v in ["bump", "hump", "table", "cushion", "mini_bumps", "dip", "double_dip"] {
            #expect(RoadHazard.kind(tags: ["traffic_calming": v]) == .bump, "\(v)")
        }
        for v in ["chicane", "choker", "island", "rumble_strip", "painted_table", "yes"] {
            #expect(RoadHazard.kind(tags: ["traffic_calming": v]) == nil, "\(v)")
        }
        #expect(RoadHazard.kind(tags: ["railway": "level_crossing"]) == .levelCrossing)
        #expect(RoadHazard.kind(tags: ["railway": "crossing"]) == nil)              // path–rail
        #expect(RoadHazard.kind(tags: ["railway": "tram_level_crossing"]) == nil)
        #expect(RoadHazard.kind(tags: ["ford": "yes"]) == .ford)
        #expect(RoadHazard.kind(tags: ["ford": "stepping_stones"]) == nil)
        #expect(RoadHazard.kind(tags: ["highway": "speed_camera"]) == nil)
    }

    @Test func overpassAnswerSplitsIntoCamerasAndHazards() throws {
        let json = """
        {"elements":[
          {"type":"node","id":1,"lat":50.0,"lon":14.0,"tags":{"highway":"speed_camera"}},
          {"type":"node","id":2,"lat":50.1,"lon":14.0,"tags":{"traffic_calming":"hump"}},
          {"type":"node","id":3,"lat":50.2,"lon":14.0,"tags":{"traffic_calming":"chicane"}},
          {"type":"node","id":4,"lat":50.3,"lon":14.0,"tags":{"railway":"level_crossing"}},
          {"type":"node","id":5,"lat":50.4,"lon":14.0,"tags":{"ford":"yes","highway":"ford"}},
          {"type":"node","id":2,"lat":50.1,"lon":14.0,"tags":{"traffic_calming":"hump"}}
        ]}
        """
        let elements = try JSONDecoder()
            .decode(SpeedCameraService.OverpassResponse.self, from: Data(json.utf8)).elements
        let hazards = SpeedCameraService.makeHazards(elements)
        #expect(hazards.map(\.id) == [2, 4, 5])
        #expect(hazards.map(\.kind) == [.bump, .levelCrossing, .ford])
        #expect(SpeedCameraService.makeCameras(elements).map(\.id) == [1])
    }

    @Test func signsTollsAndBordersFromTags() {
        #expect(RoadHazard.kind(tags: ["hazard": "falling_rocks"]) == .warning)
        #expect(RoadHazard.kind(tags: ["hazard": "curves"]) == nil)
        #expect(RoadHazard.kind(tags: ["hazard": "slippery_road"]) == .warning)
        #expect(RoadHazard.kind(tags: ["hazard": "cattle"]) == nil)
        #expect(RoadHazard.kind(tags: ["hazard": "pothole"]) == .warning)
        #expect(!SpeedCameraService.aroundHazardKinds.contains(.warning))
        #expect(RoadHazard.kind(tags: ["barrier": "toll_booth"]) == .toll)
        #expect(RoadHazard.kind(tags: ["barrier": "border_control"]) == .border)
        #expect(RoadHazard.kind(tags: ["barrier": "gate"]) == nil)
        let rocks = SpeedCameraService.OverpassResponse.Element(
            type: "node", id: 9, lat: 50, lon: 14, tags: ["hazard": "landslide"], members: nil)
        #expect(SpeedCameraService.makeHazards([rocks]).first?.sign == "landslide")
    }

    @Test func onlyHazardsOnTheRouteAreKept() {
        let kept = RoadHazard.along(route: route, [
            bump(1, 0.005),             // on the line
            bump(2, 0.005, 0.00014),    // ~10 m off: same road, other lane
            bump(5, 0.005, 0.00028),    // ~20 m off: the other carriageway
            bump(3, 0.005, 0.00084),    // ~60 m off: the parallel street
            bump(4, 0.03),              // past the route's end
        ])
        #expect(kept.map(\.id) == [1, 2])
        #expect(RoadHazard.along(route: [], [bump(1, 0)]).isEmpty)
    }

    @Test func mergeKeepsHazardsOnce() {
        let a = SpeedCameraData(cameras: [], sections: [], hazards: [bump(1, 0)])
        let b = SpeedCameraData(cameras: [], sections: [], hazards: [bump(1, 0), bump(2, 0.001)])
        #expect(a.merged(with: b).hazards.map(\.id) == [1, 2])
    }

    @Test func warnDistancesPerKind() {
        var a = RoadHazardAnnouncer()
        let farBump = a.onTick(riderLat: 50.0, riderLon: 14.0, routeAhead: route,
                               hazards: [bump(1, 0.0020)])                // ~222 m
        #expect(farBump == nil)
        let nearBump = a.onTick(riderLat: 50.0, riderLon: 14.0, routeAhead: route,
                                hazards: [bump(1, 0.0017)])               // ~189 m
        #expect(nearBump?.id == 1)
        let crossing = RoadHazard(id: 2, lat: 50.0035, lon: 14.0, kind: .levelCrossing)   // ~389 m
        let farCrossing = RoadHazard(id: 3, lat: 50.0038, lon: 14.0, kind: .ford)          // ~423 m
        let hit = a.onTick(riderLat: 50.0, riderLon: 14.0, routeAhead: route,
                           hazards: [farCrossing, crossing])
        #expect(hit?.id == 2)
    }

    @Test func parallelStreetBumpIsSilent() {
        var a = RoadHazardAnnouncer()
        let hit = a.onTick(riderLat: 50.0, riderLon: 14.0, routeAhead: route,
                           hazards: [bump(1, 0.001, 0.00056)])            // ~40 m off
        #expect(hit == nil)
    }

    /// Ride the route in 20 m steps, speaking whatever the announcer offers.
    private func ride(_ hazards: [RoadHazard], skip: (lat: Double, lon: Double)? = nil) -> [Int64] {
        var a = RoadHazardAnnouncer()
        var spoken: [Int64] = []
        for step in 0..<90 {
            let lat = 50.0 + Double(step) * 0.00018
            if let h = a.onTick(riderLat: lat, riderLon: 14.0, routeAhead: route,
                                hazards: hazards, skipCrossingNear: skip) {
                a.didSpeak(h)
                spoken.append(h.id)
            }
        }
        return spoken
    }

    @Test func seriesOfBumpsIsOneCallout() {
        // Bumps every ~110 m: one callout for the series.
        #expect(ride([bump(1, 0.003), bump(2, 0.004), bump(3, 0.005), bump(4, 0.006)]) == [1])
    }

    @Test func townBumpsStayQuietWithin500m() {
        // ~250 m apart (no cluster) but inside 500 m of the last spoken one:
        // silent; ~640 m after it: spoken again.
        #expect(ride([bump(1, 0.001), bump(2, 0.00325), bump(3, 0.00675)]) == [1, 3])
    }

    @Test func crossingsIgnoreTheTownRuleButCluster() {
        func crossing(_ id: Int64, _ dLat: Double) -> RoadHazard {
            RoadHazard(id: id, lat: 50.0 + dLat, lon: 14.0, kind: .levelCrossing)
        }
        // ~310 m apart: two bumps would be one callout, two crossings are two.
        #expect(ride([crossing(2, 0.003), crossing(3, 0.0058)]) == [2, 3])
        #expect(ride([bump(2, 0.003), bump(3, 0.0058)]) == [2])
        // A double-track crossing mapped as two nodes ~20 m apart: one.
        #expect(ride([crossing(2, 0.003), crossing(4, 0.0032)]) == [2])
        // A bump doesn't silence a ford (cluster is per kind).
        let ford = RoadHazard(id: 5, lat: 50.0031, lon: 14.0, kind: .ford)
        #expect(Set(ride([bump(1, 0.003), ford])) == [1, 5])
    }

    @Test func mapKitRailroadStepSpeaksTheCrossing() {
        let crossing = RoadHazard(id: 2, lat: 50.003, lon: 14.0, kind: .levelCrossing)
        #expect(ride([crossing], skip: (50.0034, 14.0)) == [])   // step node ~45 m off the OSM node
        #expect(ride([crossing]) == [2])
    }

    @Test func busyVoiceRetriesTheSameHazard() {
        var a = RoadHazardAnnouncer()
        let first = a.onTick(riderLat: 50.0, riderLon: 14.0, routeAhead: route, hazards: [bump(1, 0.001)])
        let again = a.onTick(riderLat: 50.0002, riderLon: 14.0, routeAhead: route, hazards: [bump(1, 0.001)])
        #expect(first?.id == 1 && again?.id == 1)
        a.didSpeak(bump(1, 0.001))
        let after = a.onTick(riderLat: 50.0004, riderLon: 14.0, routeAhead: route, hazards: [bump(1, 0.001)])
        #expect(after == nil)
    }

    @Test func announcedHazardStaysQuietUntilLeftBehind() {
        var a = RoadHazardAnnouncer()
        let b = bump(1, 0.0017)
        #expect(a.onTick(riderLat: 50.0, riderLon: 14.0, routeAhead: route, hazards: [b])?.id == 1)
        a.didSpeak(b)
        // A reroute hands the same hazard again, the rider still near it: quiet.
        #expect(a.onTick(riderLat: 50.0001, riderLon: 14.0, routeAhead: route, hazards: [b]) == nil)
        // ~800 m past it it is forgotten; a later ride towards it warns again.
        _ = a.onTick(riderLat: 50.009, riderLon: 14.0, routeAhead: route, hazards: [b])
        #expect(a.onTick(riderLat: 50.0, riderLon: 14.0, routeAhead: route, hazards: [b])?.id == 1)
    }

    @Test func outAndBackLegDoesNotHideTheWayOut() {
        // Out ~700 m and back, the return line ~1.4 m east (MapKit draws
        // the two directions apart): the bump on the way out sits exactly on
        // the return line, and must not be projected onto it (~1.2 km ahead).
        let outAndBack = [(lat: 50.0, lon: 14.0), (lat: 50.0063, lon: 14.0), (lat: 50.0, lon: 14.00002)]
        var a = RoadHazardAnnouncer()
        #expect(a.onTick(riderLat: 50.0, riderLon: 14.0, routeAhead: outAndBack,
                         hazards: [bump(1, 0.0015, 0.00002)])?.id == 1)
        // Farther up, the way back is in reach too: still ~170 m ahead.
        let nearTheEnd = a.onTick(riderLat: 50.003, riderLon: 14.0, routeAhead: outAndBack,
                                  hazards: [bump(2, 0.0045, 0.00002)])
        #expect(nearTheEnd?.id == 2)
    }

    @Test func aFixTowardsTheWayBackStillHearsTheHazardBeforeTheTurnaround() {
        // 500 m out and back, a vertex every 50 m, the way back 3 m east. The
        // rider is 200 m from the turnaround, the fix nearer to the way back,
        // the bump 150 m ahead on the way out.
        let out = (0...10).map { (lat: 50.0 + Double($0) * 0.00045, lon: 14.0) }
        let back = out.reversed().map { (lat: $0.lat, lon: 14.00004) }
        var a = RoadHazardAnnouncer()
        let hit = a.onTick(riderLat: 50.0027, riderLon: 14.00003, routeAhead: Array(out[6...]) + back,
                           hazards: [bump(1, 0.00405, 0.00002)])
        #expect(hit?.id == 1)
    }

    @Test func longStraightSegmentStillWarnsPastItsEnd() {
        // A 1 km straight, then a bend east; a crossing 65 m past the bend.
        // `routeAhead` starts at the straight's start, the rider 900 m in:
        // the crossing (~165 m ahead) must not fall off the trimmed line.
        let bend = [(lat: 50.0, lon: 14.0), (lat: 50.009, lon: 14.0), (lat: 50.009, lon: 14.01)]
        let crossing = RoadHazard(id: 7, lat: 50.009, lon: 14.00091, kind: .levelCrossing)
        var a = RoadHazardAnnouncer()
        #expect(a.onTick(riderLat: 50.0081, riderLon: 14.0, routeAhead: bend, hazards: [crossing])?.id == 7)
    }

    @Test func hazardTogglesDefaultOnForOlderSettings() {
        let d = UserDefaults(suiteName: "test.hazards.\(UUID().uuidString)")!
        // A blob written before the hazard toggles existed (imperial proves it decoded).
        d.set(Data(#"{"units":"imperial","decimalSeparator":"period","clockFormat":"h24"}"#.utf8),
              forKey: "dashNavSettings.v11")
        let s = DashNavSettings(defaults: d)
        #expect(s.units == .imperial)
        #expect(s.roadHazardsEnabled && s.voiceRoadHazardsEnabled)
        #expect(s.hazardBumpsEnabled && s.hazardCrossingsEnabled && s.hazardFordsEnabled)
        #expect(s.hazardWarningsEnabled && s.hazardTollsEnabled)
        s.hazardBumpsEnabled = false
        #expect(DashNavSettings(defaults: d).hazardBumpsEnabled == false)
        #expect(DashNavSettings(defaults: d).hazardFordsEnabled)
        // The last kind off turns the layer off; the layer back on ticks all five.
        s.hazardCrossingsEnabled = false
        #expect(s.roadHazardsEnabled)
        s.hazardFordsEnabled = false
        s.hazardWarningsEnabled = false
        #expect(s.roadHazardsEnabled)
        s.hazardTollsEnabled = false
        #expect(!s.roadHazardsEnabled)
        s.roadHazardsEnabled = true
        #expect(s.hazardBumpsEnabled && s.hazardCrossingsEnabled && s.hazardFordsEnabled
                && s.hazardWarningsEnabled && s.hazardTollsEnabled)
        #expect(DashNavSettings(defaults: d).roadHazardsEnabled && DashNavSettings(defaults: d).hazardBumpsEnabled)
        // A kind unticked before the layer went off stays off when it's back on.
        s.hazardBumpsEnabled = false
        s.roadHazardsEnabled = false
        s.roadHazardsEnabled = true
        #expect(!s.hazardBumpsEnabled && s.hazardFordsEnabled)
        s.voiceRoadHazardsEnabled = false
        #expect(DashNavSettings(defaults: d).voiceRoadHazardsEnabled == false)
        #expect(DashNavSettings(defaults: d).roadHazardsEnabled)
    }

    @Test func hazardPhrases() {
        #expect(VoicePhrase.roadHazard(.bump, language: .english) == "Caution, speed bump ahead.")
        #expect(VoicePhrase.roadHazard(.levelCrossing, language: .english) == "Caution, railway crossing.")
        #expect(VoicePhrase.roadHazard(.levelCrossing, language: .czech) == "Pozor, železniční přejezd.")
        #expect(VoicePhrase.roadHazard(.ford, language: .czech) == "Pozor, brod.")
        #expect(VoicePhrase.roadHazard(.levelCrossing, language: .hindi).hasSuffix("।"))
        #expect(VoicePhrase.roadHazard(.warning, sign: "falling_rocks", language: .czech) == "Pozor, padající kamení.")
        #expect(VoicePhrase.roadHazard(.warning, sign: "deer", language: .english) == "Caution, animals crossing.")
        #expect(VoicePhrase.roadHazard(.warning, sign: "side_winds", language: .english) == "Caution, danger ahead.")
        #expect(VoicePhrase.roadHazard(.toll, language: .english) == "Toll booth ahead.")
        for lang in VoiceLanguage.allCases {
            for kind in RoadHazard.Kind.allCases {
                #expect(VoicePhrase.roadHazard(kind, language: lang).count > 4, "\(lang.rawValue) \(kind)")
            }
            for sign in RoadHazard.warningSigns {
                #expect(VoicePhrase.roadHazard(.warning, sign: sign, language: lang).count > 4, "\(lang.rawValue) \(sign)")
            }
        }
    }
}

/// Which limit the sign shows: not the one of a road the rider only crosses.
struct SpeedLimitHoldTests {

    /// One fix a second, `north` metres up the road.
    private func step(_ h: inout SpeedLimitHold, _ shown: Int?, _ kmh: Int, bearing: Double?,
                      course: Double?, north: Double, at second: TimeInterval) -> Int? {
        h.limit(shown: shown, match: SpeedLimitMatch(kmh: kmh, distanceMeters: 5, bearing: bearing),
                course: course,
                at: CLLocationCoordinate2D(latitude: 50 + north / 111_320, longitude: 14),
                time: Date(timeIntervalSince1970: second))
    }

    @Test func aCrossedRoadChangesNothingHoweverLongItIsNearest() {
        var h = SpeedLimitHold()
        var shown: Int? = 90
        for s in 0..<20 {
            shown = step(&h, shown, 30, bearing: s % 2 == 0 ? 90 : 270, course: 5,
                         north: Double(s) * 4, at: TimeInterval(s))
        }
        #expect(shown == 90)
        // Nor does it start a sign on a road without a limit.
        let started = step(&h, nil, 30, bearing: 90, course: 0, north: 100, at: 30)
        #expect(started == nil)
    }

    @Test func aRoadRiddenAlongShowsOnTheSecondFix() {
        var h = SpeedLimitHold()
        // Mapped the other way round: still the rider's road.
        let first = step(&h, 90, 50, bearing: 180, course: 2, north: 0, at: 0)
        let second = step(&h, 90, 50, bearing: 180, course: 2, north: 20, at: 1)
        #expect(first == 90)
        #expect(second == 50)
        // Nearest for one fix only: never shown.
        let slip = step(&h, 50, 70, bearing: 10, course: 0, north: 40, at: 2)
        let own = step(&h, 50, 50, bearing: 0, course: 0, north: 60, at: 3)
        let slipAgain = step(&h, 50, 70, bearing: 10, course: 0, north: 80, at: 4)
        #expect(slip == 50)
        #expect(own == 50)
        #expect(slipAgain == 50)
    }

    @Test func theSameFixAgainIsNotASecondOne() {
        var h = SpeedLimitHold()
        _ = step(&h, 90, 50, bearing: 0, course: 0, north: 0, at: 7)
        let again = step(&h, 90, 50, bearing: 0, course: 0, north: 0, at: 7)
        #expect(again == 90)
    }

    @Test func withoutACourseDistanceDecides() {
        var h = SpeedLimitHold()
        var waiting: Int? = 90
        for s in 0..<60 {                      // at the light, in the crossing
            waiting = step(&h, waiting, 30, bearing: 90, course: nil, north: Double(s % 3), at: TimeInterval(s))
        }
        #expect(waiting == 90)
        let on = step(&h, 90, 30, bearing: 90, course: nil, north: 30, at: 61)
        #expect(on == 30)
        // The first limit shows at once.
        var fresh = SpeedLimitHold()
        let first = step(&fresh, nil, 50, bearing: 0, course: nil, north: 0, at: 0)
        #expect(first == 50)
    }
}

/// "Speak the speed limit now?" — once per over-limit episode (after two
/// over ticks in a row), re-armed by time back under the limit or a new
/// limit, with a global cooldown; only a spoken warning counts.
struct SpeedLimitWarnerTests {

    private let t0 = Date(timeIntervalSince1970: 1_000_000)
    private func at(_ s: TimeInterval) -> Date { t0.addingTimeInterval(s) }

    /// One loop tick: ask, and commit when told to speak (the phrase played).
    private func step(_ w: inout SpeedLimitWarner, _ limit: Int?, over: Bool,
                      _ s: TimeInterval) -> Bool {
        let speak = w.shouldSpeak(limit: limit, over: over, now: at(s))
        if speak, let limit { w.didSpeak(limit: limit, now: at(s)) }
        return speak
    }

    @Test func speaksOncePerEpisode() {
        var w = SpeedLimitWarner()
        do { let spoke = step(&w, 50, over: false, 0); #expect(!spoke) }
        do { let spoke = step(&w, 50, over: true, 1); #expect(!spoke) }   // 1st over tick
        do { let spoke = step(&w, 50, over: true, 2); #expect(spoke) }
        for s in 3...300 {
            do { let spoke = step(&w, 50, over: true, TimeInterval(s)); #expect(!spoke) }
        }
    }

    @Test func singleOverTickIsIgnored() {
        var w = SpeedLimitWarner()
        for s in 0..<20 {   // GPS spikes: over, under, over, under, …
            do { let spoke = step(&w, 50, over: s % 2 == 0, TimeInterval(s)); #expect(!spoke) }
        }
        do { let spoke = step(&w, 50, over: true, 20); #expect(!spoke) }
        do { let spoke = step(&w, 50, over: true, 21); #expect(spoke) }
    }

    @Test func droppedWarningIsRetried() {
        var w = SpeedLimitWarner()
        do { let ask = w.shouldSpeak(limit: 50, over: true, now: at(0)); #expect(!ask) }
        do { let ask = w.shouldSpeak(limit: 50, over: true, now: at(1)); #expect(ask) }
        // Synth was busy, so no didSpeak: the next tick asks again.
        do { let ask = w.shouldSpeak(limit: 50, over: true, now: at(2)); #expect(ask) }
        w.didSpeak(limit: 50, now: at(2))
        do { let ask = w.shouldSpeak(limit: 50, over: true, now: at(3)); #expect(!ask) }
    }

    @Test func shortDipUnderDoesNotRearm() {
        var w = SpeedLimitWarner()
        do { let spoke = step(&w, 50, over: true, 0); #expect(!spoke) }
        do { let spoke = step(&w, 50, over: true, 1); #expect(spoke) }
        do { let spoke = step(&w, 50, over: false, 100); #expect(!spoke) }
        do { let spoke = step(&w, 50, over: false, 105); #expect(!spoke) }   // 5 s < rearm
        do { let spoke = step(&w, 50, over: true, 106); #expect(!spoke) }
        do { let spoke = step(&w, 50, over: true, 107); #expect(!spoke) }
    }

    @Test func rearmsAfterTimeUnder() {
        var w = SpeedLimitWarner()
        do { let spoke = step(&w, 50, over: true, 0); #expect(!spoke) }
        do { let spoke = step(&w, 50, over: true, 1); #expect(spoke) }
        do { let spoke = step(&w, 50, over: false, 100); #expect(!spoke) }
        do { let spoke = step(&w, 50, over: false, 100 + SpeedLimitWarner.rearmSeconds); #expect(!spoke) }
        do { let spoke = step(&w, 50, over: true, 115); #expect(!spoke) }
        do { let spoke = step(&w, 50, over: true, 116); #expect(spoke) }
    }

    @Test func signGapIsNotTimeUnder() {
        var w = SpeedLimitWarner()
        do { let spoke = step(&w, 50, over: true, 0); #expect(!spoke) }
        do { let spoke = step(&w, 50, over: true, 1); #expect(spoke) }
        do { let spoke = step(&w, 50, over: false, 100); #expect(!spoke) }
        for s in 101...114 {   // sign drops out
            do { let spoke = step(&w, nil, over: false, TimeInterval(s)); #expect(!spoke) }
        }
        // Back under for one tick only: the 15 s gap must not re-arm.
        do { let spoke = step(&w, 50, over: false, 115); #expect(!spoke) }
        do { let spoke = step(&w, 50, over: true, 116); #expect(!spoke) }
        do { let spoke = step(&w, 50, over: true, 117); #expect(!spoke) }
    }

    @Test func limitChangeRearms() {
        var w = SpeedLimitWarner()
        do { let spoke = step(&w, 90, over: true, 0); #expect(!spoke) }
        do { let spoke = step(&w, 90, over: true, 1); #expect(spoke) }
        do { let spoke = step(&w, 90, over: true, 70); #expect(!spoke) }
        // Same episode, but a new sign → warn again (cooldown has passed),
        // after its own two over ticks: one tick on a new limit is not enough.
        do { let spoke = step(&w, 50, over: true, 71); #expect(!spoke) }
        do { let spoke = step(&w, 50, over: true, 72); #expect(spoke) }
    }

    @Test func limitFlickerDoesNotRepeatTheWarning() {
        var w = SpeedLimitWarner()
        do { let spoke = step(&w, 90, over: true, 0); #expect(!spoke) }
        do { let spoke = step(&w, 90, over: true, 1); #expect(spoke) }
        // One fix matches a 50 slip road, then the 90 road again: still the
        // same episode, so nothing is said even after the cooldown.
        do { let spoke = step(&w, 50, over: true, 70); #expect(!spoke) }
        for s in 71...140 {
            do { let spoke = step(&w, 90, over: true, TimeInterval(s)); #expect(!spoke) }
        }
    }

    @Test func cooldownHoldsEvenWhenRearmed() {
        var w = SpeedLimitWarner()
        do { let spoke = step(&w, 90, over: true, 0); #expect(!spoke) }
        do { let spoke = step(&w, 90, over: true, 1); #expect(spoke) }
        // New limit re-arms, but only 20 s since the last warning.
        do { let spoke = step(&w, 50, over: true, 21); #expect(!spoke) }
        do { let spoke = step(&w, 50, over: true, 60); #expect(!spoke) }
        // Still over, still armed: speaks once the cooldown is over.
        do { let spoke = step(&w, 50, over: true, 1 + SpeedLimitWarner.cooldownSeconds); #expect(spoke) }
    }
}
