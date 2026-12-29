//
//  ScreenShareTests.swift
//  TripperDashPPTests
//
//  Screen share: which part of the phone's screen reaches the dash, and that
//  it arrives the right way up (`ScreenCrop`, `ScreenFrameJob`).
//

import CoreGraphics
import CoreVideo
import Foundation
import ImageIO
import Testing
@testable import TripperDashPP

struct ScreenShareTests {
    private let upright = CGSize(width: 390, height: 844)
    private let sideways = CGSize(width: 844, height: 390)

    @Test func theLargestCropFitsTheScreenInTheDashShape() {
        for size in [upright, sideways] {
            let r = ScreenCrop().rect(in: size)
            #expect(abs(r.width / r.height - 526.0 / 300.0) < 0.001)
            #expect(abs(r.midX - size.width / 2) < 0.001 && abs(r.midY - size.height / 2) < 0.001)
        }
        #expect(ScreenCrop().rect(in: upright).width == 390)     // the full width
        #expect(ScreenCrop().rect(in: sideways).height == 390)   // the full height
    }

    @Test func theCropNeverLeavesTheScreen() {
        for size in [upright, sideways] {
            for x in [-1.0, 0, 0.3, 1, 2] { for y in [-1.0, 0, 0.7, 1, 2] { for zoom in [1, 2.5, 4, 99] {
                let r = ScreenCrop(x: x, y: y, zoom: zoom).rect(in: size)
                #expect(r.minX >= 0 && r.minY >= 0)
                #expect(r.maxX <= size.width + 0.001 && r.maxY <= size.height + 0.001)
            } } }
        }
    }

    @Test func zoomGoesFromTheWholeScreenToOneToOne() {
        for size in [CGSize(width: 1179, height: 2556), CGSize(width: 2556, height: 1179)] {
            let range = ScreenCrop.zoomRange(for: size)
            #expect(range.contains(1))   // the default fills the dash
            let far = ScreenCrop(x: 0, y: 1, zoom: range.lowerBound).rect(in: size)
            #expect(far.insetBy(dx: -0.01, dy: -0.01).contains(CGRect(origin: .zero, size: size)))
            #expect(abs(far.midX - size.width / 2) < 0.01 && abs(far.maxY - size.height) < 0.01)   // no bar at the bottom
            // All four corners are inside the glass, the top ones at its edge.
            let scale = 526 / far.width, glass = MapViewSource.visibleCenter
            for x in [0, size.width] { for y in [0, size.height] {
                let off = hypot((x - far.minX) * scale - glass.x, (y - far.minY) * scale - glass.y)
                #expect(off <= MapViewSource.visibleRadius && (y > 0 || off > MapViewSource.visibleRadius - 3))
            } }
            #expect(abs(ScreenCrop(zoom: range.upperBound).rect(in: size).width - 526) < 0.01)
        }
    }

    @Test func aDragKeepsThePlaceWhereTheWholeScreenIsIn() {
        let far = ScreenCrop(x: 0.3, y: 0.7, zoom: 0).moved(by: CGSize(width: 50, height: 50), in: sideways)
        #expect(far.x == 0.3 && far.y == 0.7)
    }

    @Test func draggingPastTheEdgeStopsThereAndComesBackAtOnce() {
        let atTop = ScreenCrop().moved(by: CGSize(width: 0, height: -5000), in: upright)
        #expect(atTop.rect(in: upright).minY == 0)
        #expect(abs(atTop.moved(by: CGSize(width: 0, height: 10), in: upright).rect(in: upright).minY - 10) < 0.001)
    }

    @Test func sharingNeverStartsAFreeRideOverAnotherRide() {
        func can(_ streaming: Bool, _ connected: Bool, _ ride: Bool, _ plan: Bool) -> Bool {
            AppStatus.canShareScreen(streaming: streaming, connected: connected, rideActive: ride, hasPlan: plan)
        }
        #expect(can(true, true, true, false))        // a ride on the dash
        #expect(can(false, true, false, false))      // connected, nothing on: starts a free ride
        #expect(!can(false, true, true, false))      // navigation starting or coming back
        #expect(!can(false, true, false, true))      // a plan waits
        #expect(!can(false, false, false, false))    // no dash
    }

    @Test func cropsSurviveARestart() throws {
        let name = "ScreenShareTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let crop = ScreenCrop(x: 0.4, y: 0.2, zoom: 2)
        ScreenShare(defaults: defaults).landscape = crop
        let again = ScreenShare(defaults: defaults)
        #expect(again.landscape == crop && again.portrait == ScreenCrop())
    }

    // MARK: - Pixels

    private func buffer(_ width: Int, _ height: Int) throws -> CVPixelBuffer {
        var made: CVPixelBuffer?
        CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA,
                            [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &made)
        return try #require(made)
    }

    private func pool() throws -> CVPixelBufferPool {
        var made: CVPixelBufferPool?
        CVPixelBufferPoolCreate(nil, nil, [kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
                                           kCVPixelBufferWidthKey: 526, kCVPixelBufferHeightKey: 300,
                                           kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &made)
        return try #require(made)
    }

    /// Four bands, top to bottom: blue, green, red, white.
    private func banded(_ width: Int, _ height: Int) throws -> CVPixelBuffer {
        let b = try buffer(width, height)
        CVPixelBufferLockBaseAddress(b, [])
        defer { CVPixelBufferUnlockBaseAddress(b, []) }
        let base = try #require(CVPixelBufferGetBaseAddress(b)).assumingMemoryBound(to: UInt8.self)
        let row = CVPixelBufferGetBytesPerRow(b)
        let bands: [[UInt8]] = [[255, 0, 0, 255], [0, 255, 0, 255], [0, 0, 255, 255], [255, 255, 255, 255]]
        for y in 0..<height { for x in 0..<width { for c in 0..<4 {
            base[y * row + x * 4 + c] = bands[y * 4 / height][c]
        } } }
        return b
    }

    private func color(_ b: CVPixelBuffer, _ x: Int, _ y: Int) throws -> String {
        CVPixelBufferLockBaseAddress(b, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(b, .readOnly) }
        let p = try #require(CVPixelBufferGetBaseAddress(b)).assumingMemoryBound(to: UInt8.self)
            + y * CVPixelBufferGetBytesPerRow(b) + x * 4
        switch (p[0] > 200, p[1] > 200, p[2] > 200) {
        case (true, false, false): return "blue"
        case (false, true, false): return "green"
        case (false, false, true): return "red"
        case (true, true, true): return "white"
        default: return "\(p[0]),\(p[1]),\(p[2])"
        }
    }

    private func rendered(_ b: CVPixelBuffer, _ o: CGImagePropertyOrientation, _ crop: ScreenCrop) throws -> CVPixelBuffer {
        let job = ScreenFrameJob(frame: .init(buffer: b, serial: 1), orientation: o, crop: crop, wantsPicture: true, pool: try pool())
        job.render()
        // The picture for placing the crop: kept as captured, turned to show.
        let picture = try #require(job.picture)
        #expect(picture.width < picture.height)
        let shown = try #require(ScreenFrameJob.turned(picture, o))
        #expect((shown.width > shown.height) == (o != .up))
        return try #require(job.output)
    }

    @Test func theDashGetsTheChosenPartTheRightWayUp() throws {
        // 400×1200: the crop is 400×228, a quarter is 300 px high.
        let screen = try banded(400, 1200)
        let top = try rendered(screen, .up, ScreenCrop(y: 0))
        #expect(CVPixelBufferGetWidth(top) == 526 && CVPixelBufferGetHeight(top) == 300)
        #expect(try color(top, 263, 150) == "blue")
        #expect(try color(try rendered(screen, .up, ScreenCrop(y: 1)), 263, 150) == "white")
        // Across the blue / green edge: blue is above green, to the corners.
        let edge = try rendered(screen, .up, ScreenCrop(y: 0.25))
        #expect(try color(edge, 2, 2) == "blue")
        #expect(try color(edge, 523, 297) == "green")
    }

    @Test func theWholeScreenHasBlackBars() throws {
        // 400×1200 in the glass: a column 98×295 px in the middle.
        let out = try rendered(try banded(400, 1200), .up, ScreenCrop(zoom: 0))
        #expect(try color(out, 263, 20) == "blue")
        #expect(try color(out, 263, 280) == "white")
        #expect(try color(out, 200, 20) == "0,0,0")
        #expect(try color(out, 325, 280) == "0,0,0")
        // Sideways, 1200×400: 469×156 px, at the bottom.
        let wide = try rendered(try banded(400, 1200), .right, ScreenCrop(zoom: 0))
        #expect(try color(wide, 450, 298) == "blue")
        #expect(try color(wide, 450, 150) == "blue")
        #expect(try color(wide, 450, 137) == "0,0,0")
        #expect(try color(wide, 505, 298) == "0,0,0")
    }

    @Test func aPhoneHeldSidewaysIsTurnedTheChosenWay() throws {
        // Turned to the right the captured top (blue) ends up on the right,
        // to the left on the left.
        let screen = try banded(400, 1200)
        #expect(try color(try rendered(screen, .right, ScreenCrop(x: 1)), 500, 150) == "blue")
        #expect(try color(try rendered(screen, .left, ScreenCrop(x: 0)), 20, 150) == "blue")
    }

    @Test func theRiderChoosesTheTurnAndEachHasItsOwnCrop() throws {
        let name = "ScreenShareTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let share = ScreenShare(defaults: defaults)
        #expect(share.orientation == .up)
        share.sideways = true
        #expect(share.orientation == .left)   // the phone's top points left
        share.topToTheRight = true
        #expect(share.orientation == .right)
        share.crop.zoom = 2
        #expect(share.landscape.zoom == 2 && share.portrait == ScreenCrop())
        #expect(ScreenShare(defaults: defaults).orientation == .right)   // after a restart
    }
}
