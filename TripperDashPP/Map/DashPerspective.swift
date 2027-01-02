//
//  DashPerspective.swift
//  TripperDashPP
//
//  Tilted ("3D") dash map. This camera model maps every dash pixel back
//  onto the ground plane, so the map lies down in the direction of travel
//  and shows more road ahead. The map is looked up right in its bitmap
//  (`drawMap`); the lines and the puck come from a larger, see-through
//  ground buffer (`groundSize`, puck at `groundAnchor`, same scale as the
//  flat frame), where `MapViewSource` draws them flat and heading-up
//  (`drawGround`). The puck stays where it is on the flat frame, at the
//  same scale across.
//
//  Camera: pinhole, `verticalFOV` high, pitched `tilt` degrees away from
//  straight down (0 = the flat map, pixel for pixel). The top
//  `skyFraction` of the frame (scaled with the tilt) is painted as sky:
//  the blurred far map fading into a blue gradient, which hides the far
//  rows, where the raster is minified to mush and the tiles end.
//
//  Pure maths + byte loops, no UIKit / GPU: it runs on the CPU in the
//  background render loop, where iOS forbids GPU work.
//

import Accelerate
import CoreGraphics
import Foundation

nonisolated struct DashPerspective: Sendable {

    /// Full tilt, degrees from straight down. Must stay below
    /// 90° − verticalFOV/2 (67.5°) or the top rows look past the horizon.
    static let maxTilt: Double = 55
    static let verticalFOV: Double = 45
    /// Share of the frame height that is sky at full tilt.
    static let skyFraction: Double = 0.20
    /// Haze below the sky line (px at full tilt) where the map fades in.
    static let skyFadePx: Double = 14
    /// Autozoom range for the tilt: full tilt at `fullTiltZoom` and above
    /// (all of the autozoom, which never goes below 0.8), easing to flat at `flatZoom` on
    /// a manual zoom-out, as Google Maps does.
    static let fullTiltZoom: CGFloat = 0.8
    static let flatZoom: CGFloat = 0.4

    /// Ground buffer, in flat-frame px. Holds the visible footprint at every
    /// tilt 0…maxTilt (flat x −358…354, y −788…72 around the puck; the test
    /// `footprintFitsGroundBuffer` guards it). anchor − puck is whole
    /// pixels, so tilt 0 copies pixels 1:1.
    static let groundSize = CGSize(width: 768, height: 896)
    static let groundAnchor = CGPoint(x: 384, y: 800)

    let tilt: Double
    let frame: CGSize
    let puck: CGPoint

    private let sinP: Double, cosP: Double
    private let tx: Double, ty: Double
    /// −rz of the puck row's ray, and the ground→flat-px scale `k`.
    private let nrzPuck: Double, k: Double, groundYPuck: Double

    init(tilt: Double, frame: CGSize, puck: CGPoint) {
        self.tilt = min(max(tilt, 0), Self.maxTilt)
        self.frame = frame
        self.puck = puck
        let pitch = (90 - self.tilt) * .pi / 180     // below the horizon
        sinP = sin(pitch); cosP = cos(pitch)
        ty = tan(Self.verticalFOV / 2 * .pi / 180)
        tx = ty * Double(frame.width) / Double(frame.height)
        let vPuck = 1 - 2 * Double(puck.y) / Double(frame.height)
        nrzPuck = sinP - vPuck * ty * cosP
        k = Double(frame.width) * nrzPuck / (2 * tx)
        groundYPuck = (cosP + vPuck * ty * sinP) / nrzPuck
    }

    /// The tilt for the current zoom (before the tile-coverage cap).
    static func targetTilt(zoom: CGFloat) -> Double {
        let t = (zoom - flatZoom) / (fullTiltZoom - flatZoom)
        return maxTilt * Double(min(max(t, 0), 1))
    }

    // MARK: Projection

    /// For the screen row at `y` (Y-down, pixel centres are +0.5): flat px
    /// per screen px across (1 at the puck, grows towards the top), and the
    /// row's flat y relative to the puck (negative = ahead).
    func row(_ y: Double) -> (scale: Double, flatY: Double) {
        let v = 1 - 2 * y / Double(frame.height)
        let nrz = sinP - v * ty * cosP
        let groundY = (cosP + v * ty * sinP) / nrz
        return (nrzPuck / nrz, -(groundY - groundYPuck) * k)
    }

    /// Screen point → flat-frame point relative to the puck (heading-up,
    /// Y-down px, the space the flat map is drawn in).
    func flat(fromScreen p: CGPoint) -> CGPoint {
        let r = row(Double(p.y))
        return CGPoint(x: (Double(p.x) - Double(frame.width) / 2) * r.scale, y: r.flatY)
    }

    /// Inverse of `flat(fromScreen:)`. nil when the point is at or beyond
    /// the horizon (no screen position).
    func screen(fromFlat p: CGPoint) -> CGPoint? {
        let gx = Double(p.x) / k
        let gy = groundYPuck - Double(p.y) / k
        let den = ty * (sinP + gy * cosP)
        guard den > 0 else { return nil }
        let v = (gy * sinP - cosP) / den
        let nrz = sinP - v * ty * cosP
        guard nrz > 0 else { return nil }
        let u = gx * nrz / tx
        return CGPoint(x: (u + 1) * Double(frame.width) / 2, y: (1 - v) * Double(frame.height) / 2)
    }

    // MARK: Sky

    /// Rows above this are sky (scales with the tilt; 0 when flat).
    var skyRow: Double { Double(frame.height) * Self.skyFraction * tilt / Self.maxTilt }
    var skyBand: Double { skyRow + Self.skyFadePx * tilt / Self.maxTilt }
    /// Rows above this are fully covered by sky, so no map shows there
    /// (`eachRow` skips them).
    var opaqueRow: Double { skyBand * 0.24 }

    /// Blend weights for row `y`: how much of the blurred map replaces the
    /// sharp one, and how much sky covers the result. Both 0 below the band.
    func skyWeights(row y: Double) -> (blur: Double, sky: Double) {
        let band = skyBand
        guard band > 0, y < band else { return (0, 0) }
        let t = (band - y) / band
        return (min(1, 2 * t), min(1, 1.25 * pow(t, 0.8)))
    }

    // MARK: Coverage

    /// Screen polygon enclosing every pixel the round glass shows below the
    /// opaque sky. Convex, so its corners are enough for a containment test.
    func visibleOutline(glassCenter c: CGPoint, glassRadius radius: CGFloat) -> [CGPoint] {
        let r = Double(radius) + 2                   // the glass geometry's ±3 px
        let cx = Double(c.x), cy = Double(c.y)
        let top = opaqueRow, bottom = Double(frame.height)
        var pts: [CGPoint] = []
        for i in 0..<60 {                            // 6° steps, chord sag < 1 px
            let a = Double(i) * .pi / 30
            let y = cy + r * sin(a)
            if y >= top && y <= bottom { pts.append(CGPoint(x: cx + r * cos(a), y: y)) }
        }
        if top < cy {
            let dx = (r * r - (cy - top) * (cy - top)).squareRoot()
            pts += [CGPoint(x: cx - dx, y: top), CGPoint(x: cx + dx, y: top)]
        }
        pts += [CGPoint(x: 0, y: bottom), CGPoint(x: Double(frame.width), y: bottom)]
        return pts
    }

    /// Do all `points` (flat frame, puck-relative) land on a tile bitmap
    /// `rect` (the tile's own px, rider at the origin) drawn at `scale` and
    /// rotated by −`headingDegrees`, as `MapViewSource` draws it?
    static func covers(rect: CGRect, scale: CGFloat, headingDegrees: CGFloat,
                       points: [CGPoint]) -> Bool {
        let a = Double(headingDegrees) * .pi / 180   // undoes rotate(by: −heading)
        let c = cos(a), s = sin(a), z = Double(scale)
        return points.allSatisfy { p in
            let x = Double(p.x), y = Double(p.y)
            return rect.contains(CGPoint(x: (x * c - y * s) / z, y: (x * s + y * c) / z))
        }
    }

    // MARK: Pixels (BGRA, premultiplied)

    /// One map bitmap under the camera: `rect` is where it lies in its own px
    /// with the rider at the origin, `scale` its flat px per own px.
    nonisolated struct MapLayer {
        let sheet: MapSheet
        let rect: CGRect
        let scale: CGFloat
    }

    /// Where the round glass shows the frame.
    nonisolated struct Glass {
        let center: CGPoint
        let radius: CGFloat

        /// The columns of row `y` to draw: the visible ones and 8 px around,
        /// for the measured ±3 px, the sky's blur and the encoder's blocks.
        func columns(row y: Int, width: Int) -> Range<Int> {
            let r = Double(radius) + 8, dy = Double(y) + 0.5 - Double(center.y)
            guard abs(dy) < r else { return 0..<0 }
            let half = (r * r - dy * dy).squareRoot(), x = Double(center.x)
            return max(0, Int(x - half))..<max(0, min(width, Int(x + half) + 1))
        }
    }

    /// Draw the map straight from its bitmaps, turned by −`headingDegrees`:
    /// every visible frame pixel is looked up once, in the first of `layers`
    /// that has it. Pixels no layer has stay as they are.
    func drawMap(_ layers: [MapLayer], headingDegrees: Double, glass: Glass,
                 into out: UnsafeMutablePointer<UInt32>, rowPixels: Int) {
        let a = headingDegrees * .pi / 180, c = cos(a), s = sin(a)
        eachRow(glass) { y, seen, sums in
            let mid = row(Double(y) + 0.5), left = 0.5 - Double(frame.width) / 2
            let ahead = abs(row(Double(y) + 1).flatY - row(Double(y)).flatY)
            var gaps = [seen]
            for layer in layers where !gaps.isEmpty {
                // Flat px → the layer's own px. `at` = column 0 of the row.
                let k = 1 / Double(layer.scale), minX = Double(layer.rect.minX), minY = Double(layer.rect.minY)
                guard k.isFinite, k > 0, minX.isFinite, minY.isFinite else { continue }
                func at(_ r: (scale: Double, flatY: Double)) -> (x: Double, y: Double) {
                    let fx = left * r.scale
                    return ((fx * c - r.flatY * s) * k - minX, (fx * s + r.flatY * c) * k - minY)
                }
                let start = at(mid), dx = mid.scale * c * k, dy = mid.scale * s * k
                let has = Self.columns(from: start.x, step: dx, size: Double(layer.rect.width), in: seen)
                    .clamped(to: Self.columns(from: start.y, step: dy, size: Double(layer.rect.height), in: seen))
                guard !has.isEmpty else { continue }
                // Shrunk (far away, or zoomed out): from a half-size copy, so
                // that fine roads don't flicker.
                let level = layer.sheet.level(shrunkBy: mid.scale * k), f = level.shrink
                let taps = Self.taps(step: ahead * k / f)
                for part in gaps.map({ $0.clamped(to: has) }) where !part.isEmpty {
                    sums.clear(part)
                    for t in 0..<taps {
                        let r = row(Double(y) + (Double(t) + 0.5) / Double(taps)), p = at(r)
                        level.pixels.add(x: p.x / f, y: p.y / f, dx: r.scale * c * k / f, dy: r.scale * s * k / f,
                                         columns: part, to: sums)
                    }
                    let to = out + y * rowPixels, shift = UInt32(taps.trailingZeroBitCount)
                    for x in part { to[x] = sums.pixel(x, shift) }
                }
                gaps = gaps.flatMap { [$0.clamped(to: 0..<has.lowerBound), $0.clamped(to: has.upperBound..<Int.max)] }
                    .filter { !$0.isEmpty }
            }
        }
    }

    /// Lay the ground buffer (lines and puck, see-through elsewhere) over the
    /// frame through the camera.
    func drawGround(_ ground: MapSheet.Pixels, anchor: CGPoint, glass: Glass,
                    into out: UnsafeMutablePointer<UInt32>, rowPixels: Int) {
        let left = 0.5 - Double(frame.width) / 2
        eachRow(glass) { y, seen, sums in
            let taps = Self.taps(step: abs(row(Double(y) + 1).flatY - row(Double(y)).flatY))
            sums.clear(seen)
            for t in 0..<taps {
                let r = row(Double(y) + (Double(t) + 0.5) / Double(taps))
                ground.add(x: Double(anchor.x) + left * r.scale, y: Double(anchor.y) + r.flatY, dx: r.scale, dy: 0,
                           columns: seen, to: sums)
            }
            let to = out + y * rowPixels, shift = UInt32(taps.trailingZeroBitCount)
            for x in seen {
                let over = sums.pixel(x, shift), alpha = over >> 24
                guard alpha > 0 else { continue }
                // Premultiplied: over + under · (1 − alpha), two channels at a time.
                let keep = 256 - alpha - alpha >> 7, under = to[x]
                let rb = ((under & 0xFF00FF) &* keep) >> 8 & 0xFF00FF
                let ag = ((under >> 8 & 0xFF00FF) &* keep) & 0xFF00FF00
                to[x] = (over &+ (rb | ag)) | 0xFF000000
            }
        }
    }

    /// Every row below the opaque sky with the columns the glass shows. Rows
    /// fully under the sky are painted over by `applySky`; only the 4 its 9×9
    /// blur reads from above that line are needed.
    private func eachRow(_ glass: Glass, _ body: (Int, Range<Int>, RowSums) -> Void) {
        let w = Int(frame.width), h = Int(frame.height), sums = RowSums(width: w)
        defer { sums.free() }
        for y in max(0, Int(opaqueRow) - 5)..<h {
            let seen = glass.columns(row: y, width: w)
            if !seen.isEmpty { body(y, seen, sums) }
        }
    }

    /// Looks along the road per frame row: one, or 2 / 4 where a row steps
    /// over more, so roads far ahead don't step and crawl.
    private static func taps(step: Double) -> Int { step > 2.5 ? 4 : step > 1.25 ? 2 : 1 }

    /// The columns whose `from + column · step` lies in 0..<size.
    private static func columns(from: Double, step: Double, size: Double, in range: Range<Int>) -> Range<Int> {
        guard abs(step) > 1e-9 else { return from >= 0 && from < size ? range : 0..<0 }
        let ends = [-from / step, (size - from) / step].map { min(max($0, Double(range.lowerBound)), Double(range.upperBound)) }
        let lo = Int(ends.min()!.rounded(.up)), hi = Int(ends.max()!.rounded(.up))
        return lo..<max(lo, hi)
    }

    /// Paint the sky over the top band: the map blurred (9×9 box), fading
    /// into a vertical gradient from `top` to `horizon` (RGB 0–255).
    /// `scratch` is reused across frames so the render loop doesn't allocate.
    func applySky(frame out: UnsafeMutablePointer<UInt8>, bytesPerRow bpr: Int,
                  top: SIMD3<Double>, horizon: SIMD3<Double>, scratch: inout [UInt8]) {
        let w = Int(frame.width)
        let band = min(Int(frame.height), Int(skyBand.rounded(.up)))
        guard band > 0 else { return }
        // 9×9 box blur of the band (edge-clamped) by vImage: the hand-rolled
        // loop took ~290 ms of every 3D frame on the main actor (Debug).
        if scratch.count < w * 4 * band { scratch = [UInt8](repeating: 0, count: w * 4 * band) }
        scratch.withUnsafeMutableBytes { raw in
            var src = vImage_Buffer(data: out, height: vImagePixelCount(band),
                                    width: vImagePixelCount(w), rowBytes: bpr)
            var dst = vImage_Buffer(data: raw.baseAddress, height: src.height,
                                    width: src.width, rowBytes: w * 4)
            guard vImageBoxConvolve_ARGB8888(&src, &dst, nil, 0, 0, 9, 9, nil,
                                             vImage_Flags(kvImageEdgeExtend)) == kvImageNoError else { return }
            let blurred = raw.baseAddress!.assumingMemoryBound(to: UInt8.self)
            let skyLine = max(1, skyRow)
            for y in 0..<band {
                let wt = skyWeights(row: Double(y) + 0.5)
                let g = min(1, (Double(y) + 0.5) / skyLine)
                let rgb = top * (1 - g) + horizon * g
                // out = (map·(1−blur) + blurred·blur)·(1−sky) + skyColour·sky, BGRA
                let keep = (1 - wt.blur) * (1 - wt.sky), mix = wt.blur * (1 - wt.sky)
                let b = rgb.z * wt.sky + 0.5, gr = rgb.y * wt.sky + 0.5, r = rgb.x * wt.sky + 0.5
                let d = out + y * bpr, s = blurred + y * w * 4
                for x in 0..<w {
                    let i = x * 4
                    d[i] = UInt8(min(255, Double(d[i]) * keep + Double(s[i]) * mix + b))
                    d[i + 1] = UInt8(min(255, Double(d[i + 1]) * keep + Double(s[i + 1]) * mix + gr))
                    d[i + 2] = UInt8(min(255, Double(d[i + 2]) * keep + Double(s[i + 2]) * mix + r))
                }
            }
        }
    }
}

/// Two channels of a pixel sum in one number (16 bits each), one frame row.
nonisolated struct RowSums {
    fileprivate let rb: UnsafeMutablePointer<UInt32>, ag: UnsafeMutablePointer<UInt32>

    fileprivate init(width: Int) {
        rb = .allocate(capacity: width); ag = .allocate(capacity: width)
        rb.initialize(repeating: 0, count: width); ag.initialize(repeating: 0, count: width)
    }
    fileprivate func free() { rb.deallocate(); ag.deallocate() }
    fileprivate func clear(_ columns: Range<Int>) {
        (rb + columns.lowerBound).update(repeating: 0, count: columns.count)
        (ag + columns.lowerBound).update(repeating: 0, count: columns.count)
    }
    /// The average of 1 << shift looks, as BGRA.
    @inline(__always) fileprivate func pixel(_ x: Int, _ shift: UInt32) -> UInt32 {
        (rb[x] >> shift & 0xFF00FF) | (ag[x] >> shift & 0xFF00FF) << 8
    }
}

/// A map bitmap the camera can read: its raw pixels, and copies at 1/2, 1/4
/// and 1/8 for the far part of the view.
nonisolated final class MapSheet {
    /// BGRA (premultiplied), as 0xAARRGGBB.
    nonisolated struct Pixels {
        let base: UnsafePointer<UInt32>
        let rowPixels: Int, width: Int, height: Int

        init?(_ ctx: CGContext) {
            guard let data = ctx.data else { return nil }
            base = UnsafePointer(data.assumingMemoryBound(to: UInt32.self))
            rowPixels = ctx.bytesPerRow / 4; width = ctx.width; height = ctx.height
        }

        /// Adds what a line across the bitmap sees (bilinear): column 0 is at
        /// (`x`, `y`), the next one `dx`, `dy` on. Edge pixels go on outside.
        fileprivate func add(x: Double, y: Double, dx: Double, dy: Double, columns: Range<Int>, to sums: RowSums) {
            // 16.16 fixed point, from pixel centres.
            let first = Double(columns.lowerBound)
            var u = Int(((x + first * dx - 0.5) * 65536).rounded()), v = Int(((y + first * dy - 0.5) * 65536).rounded())
            let du = Int((dx * 65536).rounded()), dv = Int((dy * 65536).rounded()), lastX = width - 1, lastY = height - 1
            for i in columns {
                let ux = u >> 16, vy = v >> 16
                let x0 = min(max(ux, 0), lastX), x1 = min(max(ux + 1, 0), lastX)
                let top = base + min(max(vy, 0), lastY) * rowPixels, low = base + min(max(vy + 1, 0), lastY) * rowPixels
                let wx = UInt32(truncatingIfNeeded: u >> 8 & 0xFF), wy = UInt32(truncatingIfNeeded: v >> 8 & 0xFF)
                u &+= du; v &+= dv
                let a = top[x0], b = top[x1], c = low[x0], d = low[x1]
                if a | b | c | d == 0 { continue }
                let ex = 256 &- wx, ey = 256 &- wy, half: UInt32 = 0x800080, two: UInt32 = 0xFF00FF
                let rb0 = ((a & two) &* ex &+ (b & two) &* wx &+ half) >> 8 & two
                let rb1 = ((c & two) &* ex &+ (d & two) &* wx &+ half) >> 8 & two
                let ag0 = ((a >> 8 & two) &* ex &+ (b >> 8 & two) &* wx &+ half) >> 8 & two
                let ag1 = ((c >> 8 & two) &* ex &+ (d >> 8 & two) &* wx &+ half) >> 8 & two
                sums.rb[i] &+= (rb0 &* ey &+ rb1 &* wy &+ half) >> 8 & two
                sums.ag[i] &+= (ag0 &* ey &+ ag1 &* wy &+ half) >> 8 & two
            }
        }
    }

    /// What it was made of, to find it again.
    let image: CGImage
    private let contexts: [CGContext]            // own the pixels
    private let levels: [(pixels: Pixels, shrink: Double)]

    /// Decodes `image` and makes the copies. nil: no memory for it.
    init?(_ image: CGImage) {
        func bitmap(_ width: Int, _ height: Int) -> CGContext? {
            CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                      space: CGColorSpaceCreateDeviceRGB(),
                      bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        }
        guard let full = bitmap(image.width, image.height) else { return nil }
        full.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        var contexts = [full]
        while contexts.count < 4, let from = contexts.last, from.width >= 2, from.height >= 2,
              let to = bitmap(from.width / 2, from.height / 2) {
            func buffer(_ c: CGContext) -> vImage_Buffer {
                vImage_Buffer(data: c.data, height: vImagePixelCount(c.height), width: vImagePixelCount(c.width), rowBytes: c.bytesPerRow)
            }
            var source = buffer(from), half = buffer(to)
            guard vImageScale_ARGB8888(&source, &half, nil, vImage_Flags(kvImageNoFlags)) == kvImageNoError else { break }
            contexts.append(to)
        }
        let levels = contexts.compactMap { c in Pixels(c).map { ($0, Double(image.width) / Double(c.width)) } }
        guard levels.count == contexts.count else { return nil }
        self.image = image
        self.contexts = contexts
        self.levels = levels
    }

    /// The copy for a view that takes `f` px of the bitmap for one: the last
    /// one that is still finer than that.
    fileprivate func level(shrunkBy f: Double) -> (pixels: Pixels, shrink: Double) {
        levels[min(max(0, Int(log2(f).rounded(.down))), levels.count - 1)]
    }
}
