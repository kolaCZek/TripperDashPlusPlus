//
//  RideVideoTests.swift
//  TripperDashPPTests
//
//  The maths behind a ride video: what of the ride it shows, when, from where.
//

import CoreLocation
import Foundation
import ImageIO
import simd
import Testing
@testable import TripperDashPP

struct RideVideoTests {

    private static let start = Date(timeIntervalSince1970: 1_783_756_800)

    /// Due north from 47° N at 20 m/s, a fix every 5 s, 1 m up with each.
    private func ride(km: Double, standingAt stop: Int? = nil) -> RideStats {
        var stats = RideStats(), time = Self.start
        for i in 0...Int(km * 10) {
            func fix(speed: Double) -> Fix {
                Fix(CLLocation(coordinate: .init(latitude: 47 + Double(i) * 100 / 111_195, longitude: 12.8), altitude: 500 + Double(i),
                               horizontalAccuracy: 5, verticalAccuracy: 5, course: 0, speed: speed, timestamp: time))
            }
            stats = stats.folding(fix(speed: 20))
            if i == stop { for _ in 0..<60 { time += 10; stats = stats.folding(fix(speed: 0)) } }
            time += 5
        }
        return stats
    }

    // MARK: Track

    @Test func hidesAKilometreAtBothEnds() throws {
        let open = try #require(RideVideoTrack(ride(km: 20), hidesEnds: false))
        let hidden = try #require(RideVideoTrack(ride(km: 20), hidesEnds: true))
        #expect(abs(open.length - 20_000) < 60)
        #expect(hidden.length > 20_000 - 2 * 1600 - 260 && hidden.length < 18_000)
        #expect(hidden.time(at: 0) >= Self.start.addingTimeInterval(50))
        #expect(hidden.time(at: 1) <= Self.start.addingTimeInterval(950))
        #expect(RideVideoTrack(ride(km: 20), hidesEnds: true)?.points == hidden.points)     // the same each time
    }

    @Test func aShortRideHidesLess() throws {
        let t = try #require(RideVideoTrack(ride(km: 2), hidesEnds: true))
        #expect(t.length > 800 && t.length < 1500)           // 15 to 24 % at each end, to the next fix
    }

    /// Fixes every 100 m at 20 m/s along `corners` (metres north, east of home).
    private func ride(_ corners: [SIMD2<Double>], from start: Date = Self.start) -> RideStats {
        var stats = RideStats(), time = start
        for (a, b) in zip(corners, corners.dropFirst()) {
            let n = Int(simd_distance(a, b) / 100)
            for i in 0..<n {
                let p = a + (b - a) * (Double(i) / Double(n))
                stats = stats.folding(Fix(CLLocation(coordinate: .init(latitude: 47 + p.x / 111_195, longitude: 12.8 + p.y / 75_835), altitude: 500,
                                                     horizontalAccuracy: 5, verticalAccuracy: 5, course: 0, speed: 20, timestamp: time)))
                time += 5
            }
        }
        return stats
    }

    /// Out, home for lunch, out again and back: home is never in the video.
    @Test func hidesHomeInTheMiddleToo() throws {
        let day = ride([SIMD2(0, 0), SIMD2(9000, 0), SIMD2(9000, 3000), SIMD2(0, 0), SIMD2(-8000, 2000), SIMD2(0, 0)])
        let t = try #require(RideVideoTrack(day, hidesEnds: true)), home = t.world.point(.init(latitude: 47, longitude: 12.8))
        #expect(t.points.allSatisfy { simd_distance($0, home) > 950 })
        #expect(Set(t.pieces) == [0, 1])
        // Nor on the way from one piece to the next.
        #expect((0...20_000).allSatisfy { simd_distance(t.point(at: Double($0) / 20_000), home) > 950 })
        let open = try #require(RideVideoTrack(day, hidesEnds: false))
        #expect(Set(open.pieces) == [0])
        #expect(open.points.contains { simd_distance($0, open.world.point(.init(latitude: 47, longitude: 12.8))) < 100 })
    }

    /// The ends of a round trip are not equally far from home, and differ by ride.
    @Test func theEndsDontGiveHomeAway() throws {
        var starts: Set<Int> = [], steps: Set<Int> = []
        for i in 0..<12 {
            let trip = ride([SIMD2(0, 0), SIMD2(12_000, 0), SIMD2(12_000, 5000), SIMD2(0, 0)], from: Self.start.addingTimeInterval(Double(i) * 5437))
            let t = try #require(RideVideoTrack(trip, hidesEnds: true)), home = t.world.point(.init(latitude: 47, longitude: 12.8))
            let a = simd_distance(t.point(at: 0), home), b = simd_distance(t.point(at: 1), home)
            #expect(a > 1000 && a < 1710 && b > 1000 && b < 1710)
            starts.insert(Int(a / 100))
            steps.insert(Int((b - a + 600).truncatingRemainder(dividingBy: 600) / 100))
        }
        #expect(starts.count > 3)
        #expect(steps.count > 3)             // one end says nothing about the other
    }

    /// The last place the app knew, hours ago and elsewhere, is not the start.
    @Test func ignoresAnOldFirstFix() throws {
        var stats = RideStats().folding(Fix(CLLocation(coordinate: .init(latitude: 47.08, longitude: 12.8), altitude: 500, horizontalAccuracy: 5,
                                                       verticalAccuracy: 5, course: 0, speed: 0, timestamp: Self.start.addingTimeInterval(-36_000))))
        for p in ride([SIMD2(0, 0), SIMD2(0, 15_000)]).trackPoints {
            stats = stats.folding(Fix(CLLocation(coordinate: .init(latitude: p.latitude, longitude: p.longitude), altitude: 500, horizontalAccuracy: 5,
                                                 verticalAccuracy: 5, course: 0, speed: 20, timestamp: p.timestamp)))
        }
        #expect(stats.trackPoints.count == 151)
        for hides in [true, false] {
            let t = try #require(RideVideoTrack(stats, hidesEnds: hides))
            #expect(t.time(at: 0) >= Self.start && t.length < 15_100)
            if hides { #expect(simd_distance(t.point(at: 0), t.world.point(.init(latitude: 47, longitude: 12.8))) > 1000) }
        }
    }

    /// Round and round the yard: there is nothing away from home to show.
    @Test func aRideThatNeverLeavesHasNothingToShow() {
        var stats = RideStats()
        for i in 0..<400 {
            let a = Double(i) / 5
            stats = stats.folding(Fix(CLLocation(coordinate: .init(latitude: 47 + 0.0005 * sin(a), longitude: 12.8 + 0.0005 * cos(a)), altitude: 0,
                                                 horizontalAccuracy: 5, verticalAccuracy: 5, course: 0, speed: 10,
                                                 timestamp: Self.start.addingTimeInterval(Double(i)))))
        }
        #expect(RideVideoTrack(stats, hidesEnds: true) == nil)
        #expect(RideVideoTrack(stats, hidesEnds: false) != nil)
        #expect(RideVideoTrack(RideStats(), hidesEnds: false) == nil)
    }

    @Test func aBreakCountsAsNoMovingTime() throws {
        let t = try #require(RideVideoTrack(ride(km: 10, standingAt: 50), hidesEnds: false))
        #expect(abs(RideVideoTrack.value(t.moved, at: 0.5) - 0.5) < 0.02)
        #expect(t.moved.last == 1)
    }

    @Test func photosGoWhereTheyWereTaken() throws {
        let t = try #require(RideVideoTrack(ride(km: 20), hidesEnds: false))
        let half = Self.start.addingTimeInterval(500), middle = CLLocationCoordinate2D(latitude: 47 + 10_000 / 111_195, longitude: 12.801)
        #expect(abs(try #require(t.fraction(takenAt: half, near: nil)) - 0.5) < 0.01)
        #expect(t.fraction(takenAt: Self.start.addingTimeInterval(-600), near: nil) == 0)      // getting ready
        #expect(t.fraction(takenAt: Self.start.addingTimeInterval(-86_400), near: nil) == nil)
        #expect(abs(try #require(t.fraction(takenAt: nil, near: middle)) - 0.5) < 0.01)
        #expect(t.fraction(takenAt: nil, near: .init(latitude: 48, longitude: 14)) == nil)
    }

    // MARK: Timeline

    @Test func stopsAtEachPhoto() {
        let t = RideVideoTimeline(stops: [0.75, 0.25])
        #expect(t.stops == [0.25, 0.75])
        #expect(abs(t.duration - (4.6 + 17 + 2 * 1.9 + 5.6)) < 0.001)
        let first = 4.6 + 0.25 * 17
        #expect(t.moment(at: 1).fraction == 0)
        #expect(t.moment(at: first + 1).photo == 0)
        #expect(t.moment(at: first + 1).fraction == 0.25)
        #expect(t.moment(at: first + 2).photo == nil)
        #expect(t.moment(at: t.finish + 1).fraction == 1)
        #expect(abs((t.moment(at: t.finish + 1).ended ?? 0) - 1) < 0.001)
    }

    @Test func neverGoesBack() {
        for stops in [[], [0, 0, 1], [0.5, 0.5, 0.501], [0.1, 0.9]] {
            let t = RideVideoTimeline(stops: stops)
            let all = (0...t.frames).map { t.moment(at: Double($0) / 30) }
            #expect(zip(all, all.dropFirst()).allSatisfy { $0.fraction <= $1.fraction })
            #expect(Set(all.compactMap(\.photo)).count == stops.count)
        }
    }

    // MARK: Camera

    @Test func looksAtItsCentre() throws {
        let c = RideVideoCamera(width: 5000, center: SIMD3(100, 200, 300), pitch: 1, bearing: 0.7)
        let p = try #require(c.project(c.center))
        #expect(abs(p.x - 540) < 0.001 && abs(p.y - 960) < 0.001)
        // 2500 m to the right is the edge of the frame, farther ahead is higher up.
        #expect(abs(try #require(c.project(c.center + c.right * 2500)).x - 1080) < 0.001)
        #expect(try #require(c.project(c.center + SIMD3(sin(0.7), cos(0.7), 0) * 500)).y < 960)
        #expect(c.project(c.eye - c.forward) == nil)
    }

    /// The picture (Metal) and what is drawn on it (`project`) have to agree.
    @Test func matrixAgreesWithProject() throws {
        let c = RideVideoCamera(width: 5000, center: SIMD3(100, 200, 300), pitch: 1, bearing: 2.5)
        for d in [SIMD3(0.0, 0, 0), SIMD3(900, -700, 200), SIMD3(-1500, 1200, -100)] {
            let w = c.center + d, v = c.matrix * SIMD4<Float>(Float(w.x), Float(w.y), Float(w.z), 1), p = try #require(c.project(w))
            #expect(abs(Double(v.x / v.w) - (p.x / 540 - 1)) < 0.001)
            #expect(abs(Double(v.y / v.w) - (1 - p.y / 960)) < 0.001)
            #expect(v.z / v.w > 0 && v.z / v.w < 1)
        }
    }

    @Test func theWholeRideFitsTheOpeningView() throws {
        let t = try #require(RideVideoTrack(ride(km: 50), hidesEnds: false))
        let path = RideVideoCameraPath(track: t, heights: t.altitudes), line = RideVideoTimeline(stops: [])
        for time in [0.0, 1.5, line.duration - 0.1] {
            let c = path.camera(at: time, in: line)
            for (i, p) in t.points.enumerated() {
                let at = try #require(c.project(SIMD3(p.x, p.y, t.altitudes[i])))
                #expect(at.x > 0 && at.x < 1080 && at.y > 0 && at.y < 1920)
            }
        }
        // No jump between two frames.
        let all = (0..<line.frames).map { path.camera(at: Double($0) / 30, in: line) }
        #expect(zip(all, all.dropFirst()).allSatisfy { simd_distance($0.center, $1.center) < $0.width * 0.12 })
    }

    // MARK: Ground

    @Test func readsHeights() {
        #expect(RideVideoHeights.meters(red: 128, green: 0, blue: 0) == 0)
        #expect(RideVideoHeights.meters(red: 137, green: 196, blue: 128) == 2500.5)
        #expect(RideVideoHeights.meters(red: 127, green: 0, blue: 0) == 0)           // sea floor
        let slope = RideVideoHeights(meters: (0..<256 * 256).map { Float($0 % 256) })
        #expect(abs(slope.height(u: 0.5, v: 0.3) - 127.5) < 0.01)
        #expect(slope.height(u: 0, v: 0) == 0 && slope.height(u: 1, v: 1) == 255)
    }

    @Test func slopesFacingTheLightAreBright() {
        // Rising to the east: its slope faces west, to the light. Then the other way.
        for (rise, isLit) in [(Float(10), true), (-10, false)] {
            let h = RideVideoHeights(meters: (0..<256 * 256).map { 3000 + Float($0 % 256) * rise })
            let p = h.shade(metersPerPixel: 20, exaggeration: 1)
            let i = (100 * 256 + 100) * 4
            #expect(p[i + 3] > 20)
            #expect((p[i] == p[i + 3]) == isLit)             // white, else dark blue
        }
    }

    /// Everything in view is covered once, near ground finer than far.
    @Test func tilesCoverTheViewOnce() throws {
        let world = RideVideoWorld(origin: .init(latitude: 47, longitude: 12.8))
        let c = RideVideoCamera(width: 5200, center: SIMD3(0, 0, 1000), pitch: 61 * .pi / 180, bearing: 2)
        let tiles = RideVideoTileChoice.tiles(for: c, world: world)
        #expect(tiles.count > 5 && tiles.count < 60)
        for x in stride(from: 100.0, through: 980, by: 110) {
            for y in stride(from: 100.0, through: 1820, by: 110) {
                let way = c.forward + c.right * ((x / 540 - 1) * RideVideoCamera.tanX) + c.up * ((1 - y / 960) * RideVideoCamera.tanY)
                let p = c.eye + way * ((1000 - c.eye.z) / way.z)
                let over = tiles.filter {
                    let t = world.tile(z: $0.z, x: $0.x, y: $0.y)
                    return p.x >= t.corner.x && p.x < t.corner.x + t.side && p.y <= t.corner.y && p.y > t.corner.y - t.side
                }
                #expect(over.count == 1)
            }
        }
        #expect(try #require(tiles.map(\.z).max()) > (try #require(tiles.map(\.z).min())))
    }

    /// The four finer pictures cover exactly the tile, in reading order.
    @Test func satellitePartsFillTheTile() {
        let world = RideVideoWorld(origin: .init(latitude: 47, longitude: 12.8)), t = RideVideoTileID(z: 12, x: 2193, y: 1439)
        let all = world.tile(z: t.z, x: t.x, y: t.y), parts = RideVideoSatellite.parts(of: t)
        #expect(parts.count == 4)
        for (i, p) in parts.enumerated() {
            let part = world.tile(z: p.z, x: p.x, y: p.y)
            #expect(abs(part.side * 2 - all.side) < 0.01)
            #expect(simd_distance(part.corner, all.corner + SIMD2(Double(i % 2), -Double(i / 2)) * part.side) < 0.01)
        }
        #expect(RideVideoSatellite.parts(of: .init(z: 14, x: 1, y: 2)) == [.init(z: 14, x: 1, y: 2)])
    }

    /// What the server sends for the open sea: a PNG, not a JPEG.
    @Test func readsTheOpenSea() throws {
        let png = try #require(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA60e6kgAAAABJRU5ErkJggg=="))
        #expect(RideVideoSatellite.image(png)?.width == 1)
        #expect(RideVideoSatellite.image(Data("<html>busy</html>".utf8)) == nil)
    }

    private actor Server {
        private(set) var asked = 0
        private let busy: Range<Int>
        init(busy: Range<Int>) { self.busy = busy }
        func answer() -> Bool { asked += 1; return !busy.contains(asked) }
    }

    /// The server is busy for a while in the middle: the video waits for it.
    @Test func aBusyServerDoesNotEndTheVideo() async throws {
        let server = Server(busy: 50..<62)
        #expect(try await RideVideoScene.fetch(Array(0..<100), pauses: [0, 0.01, 0.01], progress: { _ in }) { _ in await server.answer() } == 0)
        #expect(await server.asked == 112)
    }

    /// Two tiles that never come are not worth the long pause.
    @Test func aFewMissingTilesDontHoldItUp() async throws {
        let server = Server(busy: 0..<0)
        let missing = try await RideVideoScene.fetch(Array(0..<100), pauses: [0, 0.01, 600], progress: { _ in }) { t in
            _ = await server.answer()
            return t != 7 && t != 70
        }
        #expect(missing == 2)
        #expect(await server.asked == 102)
    }

    /// One that is down is not asked for every tile, and some stay missing.
    @Test func aDeadServerIsLeftAlone() async throws {
        let server = Server(busy: 0..<100_000)
        #expect(try await RideVideoScene.fetch(Array(0..<400), pauses: [0, 0.01, 0.01], progress: { _ in }) { _ in await server.answer() } == 400)
        #expect(await server.asked < 3 * 50)
    }

    // MARK: Photo files

    @Test func readsPhotoTimes() throws {
        let india = try #require(TimeZone(secondsFromGMT: 19_800))
        let want = Date(timeIntervalSince1970: 1_783_745_645)            // 2026-07-11 04:54:05 UTC
        #expect(RideVideoPhotoFile.date("2026:07:11 10:24:05", offset: "+05:30", zone: .gmt) == want)
        #expect(RideVideoPhotoFile.date("2026:07:11 10:24:05", offset: nil, zone: india) == want)
        #expect(RideVideoPhotoFile.date(nil, offset: nil) == nil)
        #expect(RideVideoPhotoFile.date("nonsense", offset: "") == nil)
        let south = RideVideoPhotoFile.coordinate([kCGImagePropertyGPSLatitude: 33.5, kCGImagePropertyGPSLatitudeRef: "S",
                                                   kCGImagePropertyGPSLongitude: 70.5, kCGImagePropertyGPSLongitudeRef: "W"])
        #expect(south?.latitude == -33.5 && south?.longitude == -70.5)
    }
}
