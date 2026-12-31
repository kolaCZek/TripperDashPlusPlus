//
//  DashPerspectiveTests.swift
//  TripperDashPPTests
//
//  The tilted (3D) dash map's camera: tilt 0 is the flat frame pixel for
//  pixel, the puck stays put, every tilt's visible footprint fits the
//  ground buffer, and the coarse layer covers full tilt in any direction
//  (the "never black on the glass" guarantee rests on that). And the frame
//  without map tiles, flat and tilted: speed cameras and hazards still show.
//

import Testing
import CoreGraphics
import CoreLocation
import CoreVideo
import Foundation
import UIKit
@testable import TripperDashPP

@MainActor
struct DashPerspectiveTests {

    private let frame = CGSize(width: 526, height: 300)
    private let puck = CGPoint(x: 263, y: 234)
    private func cam(_ tilt: Double) -> DashPerspective {
        DashPerspective(tilt: tilt, frame: frame, puck: puck)
    }
    private func footprint(_ p: DashPerspective) -> [CGPoint] {
        p.visibleOutline(glassCenter: MapViewSource.visibleCenter, glassRadius: MapViewSource.visibleRadius)
            .map(p.flat(fromScreen:))
    }

    @Test func zeroTiltIsTheFlatFrame() {
        let p = cam(0)
        let f = p.flat(fromScreen: CGPoint(x: 100.5, y: 50.5))
        #expect(abs(f.x - (100.5 - 263)) < 1e-9)
        #expect(abs(f.y - (50.5 - 234)) < 1e-9)
        #expect(p.skyBand == 0)
    }

    @Test func screenAndFlatRoundTrip() {
        for tilt in [10.0, 30, 55] {
            let p = cam(tilt)
            for s in [CGPoint(x: 10, y: 200), CGPoint(x: 263, y: 20), CGPoint(x: 500, y: 299), puck] {
                let back = p.screen(fromFlat: p.flat(fromScreen: s))
                #expect(back != nil)
                if let back {
                    #expect(abs(back.x - s.x) < 1e-6)
                    #expect(abs(back.y - s.y) < 1e-6)
                }
            }
        }
    }

    @Test func puckStaysPutAtFlatScale() {
        let p = cam(55)
        let f = p.flat(fromScreen: puck)
        #expect(abs(f.x) < 1e-9 && abs(f.y) < 1e-9)
        #expect(abs(p.row(Double(puck.y)).scale - 1) < 1e-9)
        // More road per pixel towards the top, further ahead.
        #expect(p.row(0).scale > p.row(150).scale)
        #expect(p.row(150).scale > 1)
        #expect(p.row(0).flatY < p.row(150).flatY)
    }

    @Test func tiltFollowsZoom() {
        #expect(DashPerspective.targetTilt(zoom: 2.9) == 55)
        #expect(DashPerspective.targetTilt(zoom: 0.8) == 55)
        #expect(abs(DashPerspective.targetTilt(zoom: 0.6) - 27.5) < 1e-9)
        #expect(DashPerspective.targetTilt(zoom: 0.4) == 0)
        #expect(DashPerspective.targetTilt(zoom: 0.12) == 0)
    }

    @Test func footprintFitsGroundBuffer() {
        let g = DashPerspective.groundSize, a = DashPerspective.groundAnchor
        let corners = [CGPoint(x: 0, y: 0), CGPoint(x: 526, y: 0),
                       CGPoint(x: 0, y: 300), CGPoint(x: 526, y: 300)]
        var outside = 0
        for i in 0...110 {
            let p = cam(Double(i) / 2)
            for f in footprint(p) + corners.map(cam(0).flat(fromScreen:)) {
                let x = a.x + f.x, y = a.y + f.y
                if x < 4 || x > g.width - 4 || y < 4 || y > g.height - 4 { outside += 1 }
            }
        }
        #expect(outside == 0)
    }

    // MARK: Map and lines through the camera

    private let glass = DashPerspective.Glass(center: MapViewSource.visibleCenter, radius: MapViewSource.visibleRadius)
    private let untouched: UInt32 = 0xFF123456

    private func bitmap(_ width: Int, _ height: Int, _ color: (Int, Int) -> UInt32) throws -> CGContext {
        let ctx = try #require(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                         space: CGColorSpaceCreateDeviceRGB(),
                                         bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue))
        let px = try #require(ctx.data).assumingMemoryBound(to: UInt32.self)
        for y in 0..<height { for x in 0..<width { px[y * ctx.bytesPerRow / 4 + x] = color(x, y) } }
        return ctx
    }
    /// A map of `width` px with the rider at (`x`, `y`) of it.
    private func layer(_ width: Int, riderAt x: Double, _ y: Double, scale: Double = 1,
                       _ color: (Int, Int) -> UInt32) throws -> DashPerspective.MapLayer {
        let image = try #require(bitmap(width, width, color).makeImage())
        return .init(sheet: try #require(MapSheet(image)), rect: CGRect(x: -x, y: -y, width: Double(width), height: Double(width)),
                     scale: scale)
    }
    /// The frame after `draw`, by column and row.
    private func picture(_ draw: (UnsafeMutablePointer<UInt32>) -> Void) -> (Int, Int) -> UInt32 {
        var out = [UInt32](repeating: untouched, count: 526 * 300)
        out.withUnsafeMutableBufferPointer { draw($0.baseAddress!) }
        return { out[$1 * 526 + $0] }
    }
    private func inGlass(_ x: Int, _ y: Int) -> Bool {
        hypot(Double(x) + 0.5 - glass.center.x, Double(y) + 0.5 - glass.center.y) <= glass.radius
    }
    private func noise(_ x: Int, _ y: Int) -> UInt32 { 0xFF000000 | UInt32(truncatingIfNeeded: ((y * 1000 + x) &* 2_654_435_761) >> 13 & 0xFFFFFF) }

    @Test func withoutTiltPixelsAreCopied() throws {
        let map = try layer(1024, riderAt: 512, 512, noise)
        let mapped = picture { cam(0).drawMap([map], headingDegrees: 0, glass: glass, into: $0, rowPixels: 526) }
        let anchor = DashPerspective.groundAnchor
        let ground = try bitmap(Int(DashPerspective.groundSize.width), Int(DashPerspective.groundSize.height), noise)
        let pixels = try #require(MapSheet.Pixels(ground))
        let lines = picture { cam(0).drawGround(pixels, anchor: anchor, glass: glass, into: $0, rowPixels: 526) }
        var wrong = 0
        for y in 0..<300 { for x in 0..<526 where inGlass(x, y) {
            if mapped(x, y) != noise(x - 263 + 512, y - 234 + 512) { wrong += 1 }
            if lines(x, y) != noise(x - 263 + Int(anchor.x), y - 234 + Int(anchor.y)) { wrong += 1 }
        } }
        #expect(wrong == 0)
        withExtendedLifetime(ground) {}
    }

    /// The colours say which map pixel is where, turned, tilted and shrunk.
    @Test(arguments: [(0.0, 55.0, 1.0), (37, 55, 0.5), (200, 30, 0.3), (270, 0, 2)])
    func theMapLiesWhereTheCameraLooks(heading: Double, tilt: Double, scale: Double) throws {
        let map = try layer(2048, riderAt: 1000, 1100, scale: scale) { x, y in 0xFF000000 | UInt32(x / 8) << 16 | UInt32(y / 8) << 8 }
        let p = cam(tilt), a = heading * .pi / 180
        let at = picture { p.drawMap([map], headingDegrees: heading, glass: glass, into: $0, rowPixels: 526) }
        var checked = 0
        for y in stride(from: 100, to: 300, by: 20) { for x in stride(from: 40, to: 500, by: 20) where inGlass(x, y) {
            let f = p.flat(fromScreen: CGPoint(x: Double(x) + 0.5, y: Double(y) + 0.5))
            let mx = (f.x * cos(a) - f.y * sin(a)) / scale + 1000, my = (f.x * sin(a) + f.y * cos(a)) / scale + 1100
            guard mx > 20, mx < 2020, my > 20, my < 2020 else { continue }
            #expect(abs(Double(at(x, y) >> 16 & 0xFF) - mx / 8) < 2.5 && abs(Double(at(x, y) >> 8 & 0xFF) - my / 8) < 2.5)
            checked += 1
        } }
        #expect(checked > 50)
    }

    @Test func aCoarserMapShowsOnlyWhereTheMainOneEnds() throws {
        let main = try layer(200, riderAt: 100, 100) { _, _ in 0xFFFF0000 }, under = try layer(300, riderAt: 150, 150) { _, _ in 0xFF00FF00 }
        let at = picture { cam(0).drawMap([main, under], headingDegrees: 0, glass: glass, into: $0, rowPixels: 526) }
        #expect(at(263, 234) == 0xFFFF0000 && at(164, 234) == 0xFFFF0000 && at(362, 234) == 0xFFFF0000)
        #expect(at(162, 234) == 0xFF00FF00 && at(363, 234) == 0xFF00FF00 && at(263, 120) == 0xFF00FF00)
        #expect(at(112, 234) == untouched && at(413, 234) == untouched)
    }

    @Test func brokenGeometryDrawsNothing() throws {
        let sheet = try layer(16, riderAt: 8, 8, noise).sheet
        let sound = CGRect(x: -8, y: -8, width: 16, height: 16)
        let broken = CGRect(x: CGFloat.nan, y: 0, width: 16, height: 16)
        let cases: [(CGRect, CGFloat, Double)] = [(sound, 0, 0), (sound, CGFloat.nan, 0), (sound, CGFloat.infinity, 0),
                                                  (sound, 1, Double.nan), (broken, 1, 0)]
        for (rect, scale, heading) in cases {
            let at = picture { cam(55).drawMap([.init(sheet: sheet, rect: rect, scale: scale)], headingDegrees: heading,
                                               glass: glass, into: $0, rowPixels: 526) }
            #expect(at(263, 234) == untouched)
        }
    }

    @Test func linesLieOverTheMap() throws {
        // Left third empty, then half see-through white, then blue.
        let ground = try bitmap(768, 896) { x, _ in x < 300 ? 0 : x < 400 ? 0x80808080 : 0xFF0000FF }
        let pixels = try #require(MapSheet.Pixels(ground))
        let at = picture { cam(0).drawGround(pixels, anchor: DashPerspective.groundAnchor, glass: glass, into: $0, rowPixels: 526) }
        #expect(at(100, 200) == untouched)
        #expect(at(450, 200) == 0xFF0000FF)
        let mixed = at(230, 200)
        #expect(mixed >> 24 == 0xFF && abs(Int(mixed >> 16 & 0xFF) - (0x80 + 0x12 / 2)) <= 1 && abs(Int(mixed & 0xFF) - (0x80 + 0x56 / 2)) <= 1)
        withExtendedLifetime(ground) {}
    }

    /// Never a hole on the round glass, and no work in the corners it hides.
    @Test func everythingTheGlassShowsIsDrawn() throws {
        let map = try layer(2048, riderAt: 1024, 1024) { _, _ in 0xFFFFFFFF }
        for tilt in [0.0, 20, 55] {
            let p = cam(tilt)
            let at = picture { p.drawMap([map], headingDegrees: 30, glass: glass, into: $0, rowPixels: 526) }
            var holes = 0
            for y in Int(p.opaqueRow)..<300 { for x in 0..<526 where inGlass(x, y) && at(x, y) != 0xFFFFFFFF { holes += 1 } }
            #expect(holes == 0)
            #expect(at(0, 40) == untouched && at(525, 40) == untouched)
        }
    }

    /// `MapSheet` is found again by its image: a new one each time would be
    /// decoded on every frame.
    @Test func aDecodedTileKeepsItsImage() throws {
        let made = try #require(bitmap(8, 8, noise).makeImage())
        let png = try #require(UIImage(cgImage: made).pngData())
        let image = try #require(UIImage(data: png))
        #expect(image.cgImage === image.cgImage)
    }

    @Test func skyCoversTheTopOnly() {
        let p = cam(55)
        #expect(p.skyWeights(row: p.opaqueRow).sky == 1)
        #expect(p.skyWeights(row: p.skyBand + 1).sky == 0)
        let bpr = 526 * 4
        var out = [UInt8](repeating: 128, count: bpr * 300)
        var scratch: [UInt8] = []
        out.withUnsafeMutableBufferPointer { f in
            p.applySky(frame: f.baseAddress!, bytesPerRow: bpr,
                       top: SIMD3(52, 120, 214), horizon: SIMD3(170, 205, 240), scratch: &scratch)
        }
        // Top-left pixel is the sky colour (BGRA)…
        #expect(abs(Int(out[0]) - 214) <= 1)
        #expect(abs(Int(out[1]) - 120) <= 1)
        #expect(abs(Int(out[2]) - 52) <= 2)
        // …and the map under the band is untouched.
        let below = Int(p.skyBand.rounded(.up)) + 1
        #expect(out[(below * bpr)..<((below + 1) * bpr)].allSatisfy { $0 == 128 })
    }

    /// A dash frame with no map tiles at all, as BGRA rows. The rider heads
    /// north; the markers are 300 m ahead (row 136 flat, 173 tilted).
    private func vectorFrame(route: Bool, tilted: Bool, camera: Bool = false, hazard: Bool = false) throws -> [UInt8] {
        let width = Int(frame.width), height = Int(frame.height)
        let attrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height,
        ]
        var pool: CVPixelBufferPool?
        CVPixelBufferPoolCreate(nil, nil, attrs as CFDictionary, &pool)
        let f = MapFrame(scratch: RenderScratch(), log: Logger(subsystem: "TripperDashPPTests", category: "frame"))
        f.frameSize = frame
        f.pixelBufferPool = pool
        f.lastFix = Fix(coordinate: CLLocationCoordinate2D(latitude: 50, longitude: 14), altitude: 0,
                        horizontalAccuracy: 5, speed: 10, course: 0, timestamp: .now)
        f.perspectiveEnabled = tilted
        f.displayedTilt = tilted ? DashPerspective.maxTilt : 0
        if route {
            f.fullRouteCoords = [CLLocationCoordinate2D(latitude: 49.99, longitude: 14),
                                 CLLocationCoordinate2D(latitude: 50.01, longitude: 14)]
        }
        let ahead = CLLocationCoordinate2D(latitude: 50 + 300 / 111_320.0, longitude: 14)
        if camera { f.speedCameras = [SpeedCamera(id: 1, coordinate: ahead, maxspeedKmh: 50, isSection: false)] }
        if hazard { f.roadHazards = [RoadHazard(id: 2, lat: ahead.latitude, lon: ahead.longitude, kind: .levelCrossing)] }
        f.render()
        let buffer = try #require(f.buffer)
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let base = try #require(CVPixelBufferGetBaseAddress(buffer))
        let bytesPerRow = CVPixelBufferGetBytesPerRow(buffer)
        var out: [UInt8] = []
        for y in 0..<height {
            out.append(contentsOf: UnsafeRawBufferPointer(start: UnsafeRawPointer(base + y * bytesPerRow), count: width * 4))
        }
        return out
    }

    /// Bytes that differ in the rows `rows`.
    private func changed(_ a: [UInt8], _ b: [UInt8], rows: Range<Int>) -> Int {
        let bpr = Int(frame.width) * 4
        var n = 0
        for i in (rows.lowerBound * bpr)..<(rows.upperBound * bpr) where a[i] != b[i] { n += 1 }
        return n
    }

    @Test func camerasAndHazardsShowWithoutMapTiles() throws {
        for route in [true, false] {              // navigation, free ride
            for tilted in [false, true] {
                let bare = try vectorFrame(route: route, tilted: tilted)
                let camera = try vectorFrame(route: route, tilted: tilted, camera: true)
                let hazard = try vectorFrame(route: route, tilted: tilted, hazard: true)
                let ahead = 0..<205               // above the puck
                let cameraBytes = changed(bare, camera, rows: ahead)
                let hazardBytes = changed(bare, hazard, rows: ahead)
                #expect(cameraBytes > 500, "route \(route), tilted \(tilted)")
                #expect(hazardBytes > 500, "route \(route), tilted \(tilted)")
                // Nowhere else: the puck and the bottom row are untouched.
                let below = changed(bare, camera, rows: 210..<300)
                #expect(below == 0, "route \(route), tilted \(tilted)")
            }
        }
    }

    @Test func finePositionTileCoversFlatViewInAnyDirection() {
        // z=16 tile baked around the rider (#257), rider on its refresh ring
        // (scaled for latitude), at the zoom where the fine layer is left
        // (edge − hysteresis): covers the flat view in every direction, from
        // 20°N to the North Cape.
        let pts = footprint(cam(0))
        let grid = MapViewSource.positionGridSide, fine = MapViewSource.fineLayerZoom
        let half = Double(grid * WebMercator.tilePixels) / 2
        let zoom = MapViewSource.fineEdge - MapViewSource.layerMargin
        let scale = zoom * pow(2, CGFloat(MapViewSource.baseLayerZoom - fine))
        for lat in [20.0, 50.0, 65.0, 71.0] {
            let ring = RouteTileCache.positionFallbackRefreshRadius
                * RouteTileCache.positionRadiusScale(zoom: fine, gridSide: grid, latitude: lat)
            let off = ring / WebMercator.metersPerPixel(latitude: lat, zoom: fine)
            var misses = 0
            for heading in stride(from: 0.0, to: 360, by: 15) {
                for dir in stride(from: 0.0, to: 360, by: 45) {
                    let c = CGPoint(x: off * cos(dir * .pi / 180), y: off * sin(dir * .pi / 180))
                    let rect = CGRect(x: c.x - half, y: c.y - half, width: 2 * half, height: 2 * half)
                    if !DashPerspective.covers(rect: rect, scale: scale, headingDegrees: heading, points: pts) {
                        misses += 1
                    }
                }
            }
            #expect(misses == 0, "lat \(lat)")
        }
    }

    @Test func positionRadiiScaleWithTileSpanAndLatitude() {
        // Base 5×5 z=15 at 50°N: the radii as tuned.
        #expect(abs(RouteTileCache.positionRadiusScale(zoom: 15, gridSide: 5, latitude: 50) - 1) < 1e-9)
        // z=16 7×7 spans less ground than base: never shrunk below 1 at 50°N.
        #expect(abs(RouteTileCache.positionRadiusScale(zoom: 16, gridSide: 7, latitude: 50) - 1) < 1e-9)
        // z=13 7×7 spans 5.6× the ground.
        #expect(abs(RouteTileCache.positionRadiusScale(zoom: 13, gridSide: 7, latitude: 50) - 5.6) < 1e-9)
        // North: shrinks with cos(lat); south: never grows.
        #expect(RouteTileCache.positionRadiusScale(zoom: 15, gridSide: 5, latitude: 70) < 0.6)
        #expect(abs(RouteTileCache.positionRadiusScale(zoom: 15, gridSide: 5, latitude: 20) - 1) < 1e-9)
    }

    @Test func coarseLayerCoversFullTiltInAnyDirection() {
        let pts = footprint(cam(55))
        // Coarse: 7×7 z=13 composite (1792 px), rider up to half its 1400 m
        // stride from the centre, at the autozoom floor 0.8 (× 2^(15−13)).
        let coarseMPerPx = 156_543.03392 * cos(50.0 * .pi / 180) / 8192
        let off = 700 / coarseMPerPx
        var misses = 0
        for heading in stride(from: 0.0, to: 360, by: 15) {
            for dir in stride(from: 0.0, to: 360, by: 45) {
                let c = CGPoint(x: off * cos(dir * .pi / 180), y: off * sin(dir * .pi / 180))
                let rect = CGRect(x: c.x - 896, y: c.y - 896, width: 1792, height: 1792)
                if !DashPerspective.covers(rect: rect, scale: 0.8 * 4, headingDegrees: heading, points: pts) {
                    misses += 1
                }
            }
        }
        #expect(misses == 0)
        // The base layer alone (5×5 z=15, centre 350 m behind) can't reach
        // that far: that is what the tilt cap is for.
        let baseOff = 350 / (156_543.03392 * cos(50.0 * .pi / 180) / 32768)
        let base = CGRect(x: -640, y: baseOff - 640, width: 1280, height: 1280)
        #expect(!DashPerspective.covers(rect: base, scale: 0.8, headingDegrees: 0, points: pts))
        #expect(DashPerspective.covers(rect: base, scale: 0.8, headingDegrees: 0, points: footprint(cam(0))))
    }
}

struct RenderStagesTests {
    @Test func averagesInMilliseconds() {
        var sum = RenderStages()
        sum.add(RenderStages(tiles: 0.030, lines: 0.004, warp: 0.010, sky: 0.001))
        sum.add(RenderStages(tiles: 0.020, lines: 0.002, warp: 0.006, sky: 0.0012))
        #expect(sum.average(over: 2) == "tiles 25 lines 3 warp 8 sky 1")
        #expect(RenderStages().average(over: 0) == "tiles 0 lines 0 warp 0 sky 0")
    }
}
