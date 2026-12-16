//
//  DashPerspective.swift
//  TripperDashPP
//
//  Tilted ("3D") dash map. `MapViewSource` draws the usual flat,
//  heading-up map into a larger ground buffer (`groundSize`, puck at
//  `groundAnchor`, same scale as the flat frame), then this camera model
//  maps every dash pixel back onto that ground plane, so the map lies
//  down in the direction of travel and shows more road ahead. The puck
//  stays where it is on the flat frame, at the same scale across.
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
    /// (the whole 0.8–2.0 autozoom band), easing to flat at `flatZoom` on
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
    /// (`warp` skips them).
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

    // MARK: Pixels (BGRA, premultiplied, opaque)

    /// Resample the ground buffer into the frame through the camera
    /// (bilinear). Indices clamp at the buffer edge, so a sizing slip shows
    /// smeared edge pixels, never a crash.
    /// Rows whose step through the ground is over 1.5 px (the far, minified
    /// part at full tilt: ~2× at mid-frame, up to 10× near the sky) take 2–3
    /// vertical taps instead of one, so roads there don't step and crawl.
    func warp(ground: UnsafePointer<UInt8>, groundBytesPerRow gbpr: Int,
              groundWidth gw: Int, groundHeight gh: Int, anchor: CGPoint,
              into out: UnsafeMutablePointer<UInt8>, frameBytesPerRow fbpr: Int) {
        let w = Int(frame.width), h = Int(frame.height)
        let ax = Double(anchor.x), ay = Double(anchor.y), cx = Double(frame.width) / 2
        // Per-row tap state in raw buffers and scalar sums, no Swift arrays
        // or SIMD4 subscripts in the per-pixel loop: this runs in the render
        // loop every 3D frame, and those calls weren't inlined (a 3D frame
        // took ~0.75 s, the dash fell to ~1 fps).
        let rows = UnsafeMutablePointer<UnsafePointer<UInt8>>.allocate(capacity: 6)   // row0 ×3, row1 ×3
        rows.initialize(repeating: ground, count: 6)
        let tap = UnsafeMutablePointer<Double>.allocate(capacity: 6)                   // wy ×3, scale ×3
        tap.initialize(repeating: 0, count: 6)
        defer { rows.deallocate(); tap.deallocate() }
        // Rows fully under the sky (`opaqueRow`) are overwritten by `applySky`;
        // only the 4 rows its 9×9 blur reads from above that line are needed.
        // The frame is void-filled first, so skipped rows are never stale.
        for y in max(0, Int(opaqueRow) - 5)..<h {
            let step = abs(row(Double(y) + 1).flatY - row(Double(y)).flatY)
            let n = step > 1.5 ? min(3, Int(step.rounded())) : 1
            for k in 0..<n {
                let r = row(Double(y) + (Double(k) + 0.5) / Double(n))
                let sy = ay + r.flatY - 0.5
                let y0f = sy.rounded(.down)
                tap[k] = sy - y0f
                tap[3 + k] = r.scale
                rows[k] = ground + min(max(Int(y0f), 0), gh - 1) * gbpr
                rows[3 + k] = ground + min(max(Int(y0f) + 1, 0), gh - 1) * gbpr
            }
            let inv = 1 / Double(n)
            let dst = out + y * fbpr
            for x in 0..<w {
                var s0 = 0.0, s1 = 0.0, s2 = 0.0, s3 = 0.0
                for k in 0..<n {
                    let sx = ax + (Double(x) + 0.5 - cx) * tap[3 + k] - 0.5
                    let x0f = sx.rounded(.down), wx = sx - x0f, wy = tap[k]
                    let x0 = min(max(Int(x0f), 0), gw - 1) * 4, x1 = min(max(Int(x0f) + 1, 0), gw - 1) * 4
                    let a = rows[k], b = rows[3 + k]
                    let w00 = (1 - wx) * (1 - wy), w01 = wx * (1 - wy), w10 = (1 - wx) * wy, w11 = wx * wy
                    s0 += Double(a[x0]) * w00 + Double(a[x1]) * w01 + Double(b[x0]) * w10 + Double(b[x1]) * w11
                    s1 += Double(a[x0 + 1]) * w00 + Double(a[x1 + 1]) * w01 + Double(b[x0 + 1]) * w10 + Double(b[x1 + 1]) * w11
                    s2 += Double(a[x0 + 2]) * w00 + Double(a[x1 + 2]) * w01 + Double(b[x0 + 2]) * w10 + Double(b[x1 + 2]) * w11
                    s3 += Double(a[x0 + 3]) * w00 + Double(a[x1 + 3]) * w01 + Double(b[x0 + 3]) * w10 + Double(b[x1 + 3]) * w11
                }
                let p = dst + x * 4
                p[0] = UInt8(min(255, s0 * inv + 0.5)); p[1] = UInt8(min(255, s1 * inv + 0.5))
                p[2] = UInt8(min(255, s2 * inv + 0.5)); p[3] = UInt8(min(255, s3 * inv + 0.5))
            }
        }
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
