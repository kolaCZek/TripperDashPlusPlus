//
//  RideVideoRenderer.swift
//  TripperDashPP
//
//  Makes the MP4 of a ride on the phone: the ground (`RideVideoScene`), then
//  the line, the photos and the numbers drawn on each picture.
//

import AVFoundation
import UIKit

/// A photo the rider added, already scaled down.
nonisolated struct RideVideoPhoto: @unchecked Sendable {     // a CGImage doesn't change
    var image: CGImage
    /// Place on the ride, 0…1.
    var fraction: Double
}

nonisolated final class RideVideoRenderer {
    nonisolated enum Progress: Sendable {
        case loading(Double)
        case drawing(Double, preview: UIImage?)
    }

    private static let size = RideVideoCamera.frame
    private static let blue = UIColor(red: 0, green: 0.478, blue: 1, alpha: 1)
    private static let edge = UIColor(red: 0.08, green: 0.16, blue: 0.35, alpha: 1)
    private static let soft = UIColor(red: 0.79, green: 0.83, blue: 0.89, alpha: 1)
    static let credit = "© OpenStreetMap contributors · Heights: Mapzen Terrain Tiles"

    private let ride: RideStats
    private let options: RideVideoOptions
    private let photos: [RideVideoPhoto]
    private let track: RideVideoTrack
    private let timeline: RideVideoTimeline
    private let scene: RideVideoScene
    private let logo = UIImage(named: "LaunchLogo")
    private let pins: [CGImage?]
    private let profile: (line: CGPath, area: CGPath, low: Double, high: Double)

    init(ride: RideStats, track: RideVideoTrack, options: RideVideoOptions, photos: [RideVideoPhoto]) throws {
        self.ride = ride
        self.options = options
        self.track = track
        self.photos = photos.sorted { $0.fraction < $1.fraction }
        timeline = RideVideoTimeline(stops: photos.map(\.fraction))
        scene = try RideVideoScene(world: track.world, rideWidth: RideVideoCameraPath.rideWidth(length: track.length), look: options.look)
        pins = self.photos.map { Self.pin($0.image) }
        profile = Self.profile(track.altitudes)
    }

    /// Draws the whole video to `url`.
    func make(_ url: URL, progress: @escaping @Sendable (Progress) -> Void) async throws {
        progress(.loading(0))
        let heights = try await groundHeights()
        let path = RideVideoCameraPath(track: track, heights: heights)
        let views = stride(from: 0, to: timeline.frames, by: 6).map { path.camera(at: Double($0) / Double(RideVideoTimeline.fps), in: timeline) }
        try await RideVideoScene.download(views, world: track.world, look: options.look) { progress(.loading($0)) }

        try? FileManager.default.removeItem(at: url)
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        writer.shouldOptimizeForNetworkUse = true
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: Int(Self.size.width), AVVideoHeightKey: Int(Self.size.height),
            AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: 9_000_000, AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel],
            AVVideoColorPropertiesKey: [AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                                        AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                                        AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2],
        ])
        input.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: Int(Self.size.width), kCVPixelBufferHeightKey as String: Int(Self.size.height),
            kCVPixelBufferMetalCompatibilityKey as String: true, kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
        ])
        writer.add(input)
        guard writer.startWriting() else { throw writer.error ?? RideVideoError.drawing("") }
        writer.startSession(atSourceTime: .zero)
        do {
            for i in 0..<timeline.frames {
                try Task.checkCancellation()
                let time = Double(i) / Double(RideVideoTimeline.fps)
                try await scene.prepare(path.camera(at: time, in: timeline))
                while !input.isReadyForMoreMediaData {
                    guard writer.status == .writing else { throw writer.error ?? RideVideoError.drawing("") }
                    try await Task.sleep(for: .milliseconds(3))
                }
                var buffer: CVPixelBuffer?
                guard let pool = adaptor.pixelBufferPool, CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer) == kCVReturnSuccess,
                      let buffer else { throw writer.error ?? RideVideoError.drawing("Not enough memory.") }
                let preview = try autoreleasepool { try draw(time, path, into: buffer, preview: i % 15 == 0) }
                guard adaptor.append(buffer, withPresentationTime: CMTime(value: CMTimeValue(i), timescale: CMTimeScale(RideVideoTimeline.fps))) else {
                    throw writer.error ?? RideVideoError.drawing("")
                }
                if i % 15 == 0 { progress(.drawing(Double(i) / Double(timeline.frames), preview: preview)) }
            }
        } catch {
            writer.cancelWriting()
            throw error
        }
        input.markAsFinished()
        await writer.finishWriting()
        guard writer.status == .completed else { throw writer.error ?? RideVideoError.drawing("") }
    }

    /// The ground under each track point, for the camera's height.
    private func groundHeights() async throws -> [Double] {
        let width = RideVideoCameraPath.rideWidth(length: track.length), exaggeration = RideVideoScene.exaggeration(rideWidth: width)
        let zoom = max(0, RideVideoScene.rideZoom(rideWidth: width, world: track.world) - 1)
        var tiles: [RideVideoTileID: RideVideoHeights] = [:], out: [Double] = []
        for p in track.points {
            let at = track.world.address(p, zoom: zoom), id = RideVideoTileID(z: zoom, x: Int(at.x), y: Int(at.y))
            if tiles[id] == nil {
                guard let loaded = await RideVideoHeights.load(id) else { throw Task.isCancelled ? CancellationError() : RideVideoError.noMap }
                tiles[id] = loaded
            }
            out.append((tiles[id]?.height(u: at.x - at.x.rounded(.down), v: at.y - at.y.rounded(.down)) ?? 0) * exaggeration)
        }
        return out
    }

    // MARK: - One picture

    private func draw(_ time: Double, _ path: RideVideoCameraPath, into buffer: CVPixelBuffer, preview: Bool) throws -> UIImage? {
        let camera = path.camera(at: time, in: timeline)
        try scene.draw(camera, into: buffer)
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let ctx = CGContext(data: CVPixelBufferGetBaseAddress(buffer), width: Int(Self.size.width), height: Int(Self.size.height),
                                  bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(buffer), space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) else {
            throw RideVideoError.drawing("Not enough memory.")
        }
        ctx.saveGState()
        ctx.translateBy(x: 0, y: Self.size.height)
        ctx.scaleBy(x: 1, y: -1)
        UIGraphicsPushContext(ctx)
        overlay(time, timeline.moment(at: time), camera, ctx)
        UIGraphicsPopContext()
        ctx.restoreGState()
        guard preview else { return nil }
        // A copy: the buffer goes back to the pool.
        return ctx.makeImage().flatMap { Self.scaled($0, toWidth: 360) }.map { UIImage(cgImage: $0) }
    }

    private func overlay(_ time: Double, _ now: RideVideoTimeline.Moment, _ camera: RideVideoCamera, _ ctx: CGContext) {
        let ease = RideVideoTimeline.ease, ended = now.ended ?? 0
        let intro = 1 - ease((time - 2.5) / 0.8)
        let riding = ease((time - 3.6) / 0.7) * (1 - ease(ended / 0.7))
        let closing = ease((ended - 1.7) / 0.8)
        func onGround(_ fraction: Double) -> SIMD3<Double> {
            let p = track.point(at: fraction)
            return SIMD3(p.x, p.y, scene.height(at: p))
        }

        let line = drawLine(now.fraction, camera, ctx)
        shadow(ctx, top: max(intro, 0.4 * (1 - ease(ended / 1.5))), bottom: hasNumbers ? riding : 0)
        drawNames(camera, line: line, above: now.ended != nil ? cardTop : hasNumbers && riding > 0 ? 1440 : 1860, ctx)

        for (i, photo) in photos.enumerated() where now.fraction > photo.fraction || (now.photo ?? -1) > i || (now.photo == i && now.photoProgress > 0.86) || now.ended != nil {
            guard let pin = pins[i], let p = camera.project(onGround(photo.fraction)) else { continue }
            ctx.drawUpright(pin, in: CGRect(x: p.x - 52, y: p.y - 118, width: 104, height: 104))
        }
        let puck = ease((time - 3.4) / 0.6) * (1 - ease(ended / 0.8))
        if puck > 0, let p = camera.project(onGround(now.fraction)) {
            let from = camera.project(onGround(min(now.fraction, 0.994))), to = camera.project(onGround(min(now.fraction, 0.994) + 0.005))
            drawPuck(at: p, heading: from.flatMap { a in to.map { atan2($0.x - a.x, a.y - $0.y) } } ?? 0, alpha: puck, ctx)
        }
        if riding > 0 { ctx.faded(riding) { drawNumbers(now.fraction, ctx) } }
        if let i = now.photo, let p = camera.project(onGround(photos[i].fraction)) { drawPhoto(i, now.photoProgress, from: p, ctx) }

        if closing < 1 {
            ctx.faded(1 - closing) {
                logo?.draw(in: CGRect(x: 48, y: 56, width: 84, height: 84))
                text("TripperDash++", 40, .semibold).draw(at: CGPoint(x: 150, y: 74))
            }
        }
        if intro > 0 {
            ctx.faded(intro) {
                let title = text(options.title, 104, .bold, width: .condensed), width = Self.size.width - 104
                let height = min(250, title.boundingRect(with: CGSize(width: width, height: 250), options: .usesLineFragmentOrigin, context: nil).height)
                title.draw(with: CGRect(x: 52, y: 184, width: width, height: height), options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine], context: nil)
                text((ride.startedAt ?? track.times[0]).formatted(.dateTime.weekday(.wide).day().month(.wide).year().locale(Locale(identifier: "en_GB"))), 42, .medium)
                    .draw(at: CGPoint(x: 52, y: 184 + height + 12))
            }
        }
        if closing > 0 { ctx.faded(closing) { drawCard(dropped: (1 - closing) * 80, ctx) } }
        let onDark = hasNumbers && riding > 0.4
        for (i, line) in ([Self.credit] + (options.look == .satellite ? [RideVideoSatellite.credit] : [])).enumerated() {
            let credit = text(line, i == 0 ? 21 : 17, .medium, color: onDark ? .white : UIColor(white: 0.1, alpha: 1), halo: onDark ? nil : .white)
            credit.draw(at: CGPoint(x: Self.size.width - 24 - credit.size().width, y: Self.size.height - 38 - Double(i) * 26))
        }
    }

    /// The whole way white, the ridden part blue. Behind a mountain it shines through.
    private func drawLine(_ fraction: Double, _ camera: RideVideoCamera, _ ctx: CGContext) -> [CGPoint] {
        let all = CGMutablePath(), front = CGMutablePath(), ridden = CGMutablePath(), riddenFront = CGMutablePath()
        var points: [CGPoint] = []
        let last = track.points.count - 1, upTo = fraction * Double(last)
        let canvas = CGRect(origin: .zero, size: Self.size).insetBy(dx: -400, dy: -400)
        var before: (point: CGPoint, seen: Bool)?
        func add(_ p: SIMD2<Double>, isRidden: Bool) {
            let q = SIMD3(p.x, p.y, scene.height(at: p))
            guard let at = camera.project(q), canvas.contains(at) else { before = nil; return }
            let seen = !scene.isHidden(q + SIMD3(0, 0, camera.distance * 0.006), from: camera)
            if let before {
                for (path, wanted) in [(all, true), (front, seen || before.seen), (ridden, isRidden), (riddenFront, isRidden && (seen || before.seen))] where wanted {
                    if path.isEmpty || path.currentPoint != before.point { path.move(to: before.point) }
                    path.addLine(to: at)
                }
            }
            before = (at, seen)
            points.append(at)
        }
        for i in 0...last {
            if Double(i) > upTo, Double(i - 1) <= upTo { add(track.point(at: fraction), isRidden: true) }
            if i > 0, track.pieces[i] != track.pieces[i - 1] { before = nil }
            add(track.points[i], isRidden: Double(i) <= upTo)
        }
        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)
        func stroke(_ path: CGPath, _ color: UIColor, _ width: CGFloat) {
            ctx.addPath(path)
            ctx.setStrokeColor(color.cgColor)
            ctx.setLineWidth(width)
            ctx.strokePath()
        }
        ctx.faded(0.35) { stroke(all, Self.edge, 15); stroke(all, .white, 9); stroke(ridden, Self.blue, 13) }
        stroke(front, Self.edge, 15)
        stroke(front, .white, 9)
        stroke(riddenFront, Self.edge, 19)
        stroke(riddenFront, Self.blue, 13)
        return points
    }

    private func drawPuck(at p: CGPoint, heading: CGFloat, alpha: Double, _ ctx: CGContext) {
        ctx.saveGState()
        ctx.setAlpha(alpha)
        ctx.translateBy(x: p.x, y: p.y)
        ctx.setShadow(offset: CGSize(width: 0, height: -5), blur: 12, color: UIColor(white: 0, alpha: 0.5).cgColor)
        ctx.setFillColor(UIColor.white.cgColor)
        ctx.fillEllipse(in: CGRect(x: -42, y: -42, width: 84, height: 84))
        ctx.setShadow(offset: .zero, blur: 0, color: nil)
        ctx.setFillColor(Self.blue.cgColor)
        ctx.fillEllipse(in: CGRect(x: -34, y: -34, width: 68, height: 68))
        ctx.rotate(by: heading)
        ctx.addLines(between: [CGPoint(x: 0, y: -22), CGPoint(x: 18, y: 18), CGPoint(x: 0, y: 8), CGPoint(x: -18, y: 18)])
        ctx.setFillColor(UIColor.white.cgColor)
        ctx.fillPath()
        ctx.restoreGState()
    }

    /// Place names come and go slowly: name → how visible it is.
    private var names: [String: Double] = [:]

    private func drawNames(_ camera: RideVideoCamera, line: [CGPoint], above bottom: CGFloat, _ ctx: CGContext) {
        let most = camera.width > 25_000 ? 1 : camera.width > 4000 ? 2 : 3
        var best: [String: (label: MapLabel, at: CGPoint)] = [:]
        for label in scene.shown.flatMap(\.labels) where label.rank <= most && (best[label.text].map { label.rank < $0.label.rank } ?? true) {
            let p = track.world.point(label.coordinate), q = SIMD3(p.x, p.y, scene.height(at: p))
            guard let at = camera.project(q), at.y > 0, at.y < bottom,
                  simd_distance(q, camera.eye) < camera.distance * 2, !scene.isHidden(q + SIMD3(0, 0, camera.distance * 0.01), from: camera) else { continue }
            best[label.text] = (label, at)
        }
        var taken: [CGRect] = [], now: [String: Double] = [:]
        let order = best.values.sorted { a, b in
            let x = (names[a.label.text] == nil ? 1 : 0, a.label.rank, -a.at.y, a.label.text), y = (names[b.label.text] == nil ? 1 : 0, b.label.rank, -b.at.y, b.label.text)
            return x < y
        }
        for (label, at) in order {
            let string = text(label.text, label.rank == 0 ? 38 : 32, .semibold, color: UIColor(white: 0.11, alpha: 1), halo: .white), size = string.size()
            let box = CGRect(x: at.x - size.width / 2, y: at.y - size.height / 2, width: size.width, height: size.height)
            let near = box.insetBy(dx: -14, dy: -14)
            let fits = box.minX > 24 && box.maxX < Self.size.width - 24 && box.minY > 400 && box.maxY < bottom - 10
            let isFree = fits && taken.count < 6 && !taken.contains { $0.intersects(near) } && !line.contains { near.contains($0) }
            let alpha = min(1, max(0, (names[label.text] ?? 0) + (isFree ? 0.1 : -0.1)))
            guard alpha > 0 else { continue }
            now[label.text] = alpha
            if isFree { taken.append(box) }
            ctx.faded(alpha) { string.draw(at: box.origin) }
        }
        names = now
    }

    private func shadow(_ ctx: CGContext, top: Double, bottom: Double) {
        func fade(_ alpha: Double, from: CGFloat, to: CGFloat) {
            guard alpha > 0, let g = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB), colors: [
                UIColor(red: 0.04, green: 0.07, blue: 0.13, alpha: 0.9 * alpha).cgColor, UIColor(red: 0.04, green: 0.07, blue: 0.13, alpha: 0.72 * alpha).cgColor,
                UIColor(red: 0.04, green: 0.07, blue: 0.13, alpha: 0).cgColor] as CFArray, locations: [0, 0.45, 1]) else { return }
            ctx.drawLinearGradient(g, start: CGPoint(x: 0, y: from), end: CGPoint(x: 0, y: to), options: [])
        }
        fade(top, from: 0, to: 700)
        fade(bottom, from: Self.size.height, to: Self.size.height - 680)
    }

    /// Average and max speed are only on the closing card.
    private var hasNumbers: Bool { !options.stats.isDisjoint(with: [.distance, .movingTime, .ascent]) }

    /// What the rider wants to see, as it grows during the ride.
    private func drawNumbers(_ fraction: Double, _ ctx: CGContext) {
        typealias F = RideStatsFormatting
        var columns: [(value: String, name: String)] = []
        if options.stats.contains(.distance) {
            columns.append((F.distance(ride.distanceMeters * fraction, imperial: options.imperial, useCommaDecimal: options.useCommaDecimal), "Distance"))
        }
        if options.stats.contains(.movingTime) {
            columns.append((F.duration(ride.movingSeconds * RideVideoTrack.value(track.moved, at: fraction)), "Moving time"))
        }
        let altitude = RideVideoTrack.value(track.altitudes, at: fraction)
        let showsAltitude = options.stats.contains(.ascent)
        if showsAltitude { columns.append((F.elevation(altitude, imperial: options.imperial), "Altitude")) }
        let left = 52.0, width = Self.size.width - 104, top = Self.size.height - 420
        for (i, c) in columns.enumerated() {
            let x = left + width * Double(i) / Double(columns.count)
            number(c.value, 84).draw(at: CGPoint(x: x, y: top))
            text(c.name, 30, .medium, color: Self.soft).draw(at: CGPoint(x: x, y: top + 98))
        }
        guard showsAltitude else { return }
        ctx.saveGState()
        ctx.translateBy(x: left, y: Self.size.height - 236)
        ctx.addPath(profile.area)
        ctx.setFillColor(UIColor(white: 1, alpha: 0.18).cgColor)
        ctx.fillPath()
        let x = width * fraction
        ctx.saveGState()
        ctx.clip(to: CGRect(x: 0, y: 0, width: x, height: Self.profileHeight))
        ctx.addPath(profile.area)
        ctx.setFillColor(Self.blue.withAlphaComponent(0.53).cgColor)
        ctx.fillPath()
        ctx.addPath(profile.line)
        ctx.setStrokeColor(UIColor(red: 0.36, green: 0.69, blue: 1, alpha: 1).cgColor)
        ctx.setLineWidth(6)
        ctx.strokePath()
        ctx.restoreGState()
        let dot = CGRect(x: x - 12, y: Self.profileY(altitude, profile.low, profile.high) - 12, width: 24, height: 24)
        ctx.setFillColor(UIColor.white.cgColor)
        ctx.fillEllipse(in: dot)
        ctx.setStrokeColor(Self.blue.cgColor)
        ctx.strokeEllipse(in: dot)
        ctx.restoreGState()
    }

    static let profileHeight = 148.0
    private static func profileY(_ altitude: Double, _ low: Double, _ high: Double) -> Double {
        profileHeight - 12 - (profileHeight - 28) * min(1, max(0, (altitude - low) / (high - low)))
    }
    private static func profile(_ altitudes: [Double]) -> (line: CGPath, area: CGPath, low: Double, high: Double) {
        let low = altitudes.min() ?? 0, high = max(altitudes.max() ?? 0, low + 50)      // a flat ride stays flat
        let width = size.width - 104, line = CGMutablePath(), area = CGMutablePath()
        let points = stride(from: 0, to: altitudes.count, by: 8).map {
            CGPoint(x: width * Double($0) / Double(altitudes.count - 1), y: profileY(altitudes[$0], low, high))
        }
        line.addLines(between: points)
        area.addLines(between: [CGPoint(x: 0, y: profileHeight)] + points + [CGPoint(x: width, y: profileHeight)])
        area.closeSubpath()
        return (line, area, low, high)
    }

    /// Grows out of its place on the map, stays, and shrinks back.
    private func drawPhoto(_ i: Int, _ progress: Double, from p: CGPoint, _ ctx: CGContext) {
        let ease = RideVideoTimeline.ease, open = ease(progress / 0.2) * (1 - ease((progress - 0.84) / 0.16))
        guard open > 0.01 else { return }
        let image = photos[i].image, w = Double(image.width), h = Double(image.height)
        let fit = min(856 / w, 900 / h), photo = CGSize(width: w * fit, height: h * fit)
        let card = CGRect(x: -photo.width / 2 - 24, y: -photo.height / 2 - 62, width: photo.width + 48, height: photo.height + 124)
        ctx.saveGState()
        ctx.translateBy(x: p.x + (Self.size.width / 2 - p.x) * open, y: p.y + (800 - p.y) * open)
        ctx.rotate(by: (i % 2 == 0 ? -2.2 : 2.2) * open * .pi / 180)
        let scale = 0.08 + (0.92 + 0.03 * progress) * open
        ctx.scaleBy(x: scale, y: scale)
        ctx.setShadow(offset: CGSize(width: 0, height: -24), blur: 70, color: UIColor(white: 0, alpha: 0.6).cgColor)
        ctx.addPath(CGPath(roundedRect: card, cornerWidth: 16, cornerHeight: 16, transform: nil))
        ctx.setFillColor(UIColor.white.cgColor)
        ctx.fillPath()
        ctx.setShadow(offset: .zero, blur: 0, color: nil)
        ctx.drawUpright(image, in: CGRect(origin: CGPoint(x: card.minX + 24, y: card.minY + 24), size: photo))
        let dark = UIColor(red: 0.09, green: 0.13, blue: 0.17, alpha: 1), y = card.maxY - 78
        let at = photos[i].fraction
        text(RideStatsFormatting.clock(track.time(at: at), is24Hour: options.is24Hour), 40, .semibold, color: dark).draw(at: CGPoint(x: card.minX + 32, y: y))
        guard options.stats.contains(.ascent) else { return ctx.restoreGState() }
        let high = text(RideStatsFormatting.elevation(RideVideoTrack.value(track.altitudes, at: at), imperial: options.imperial), 40, .semibold, color: dark)
        high.draw(at: CGPoint(x: card.maxX - 32 - high.size().width, y: y))
        ctx.restoreGState()
    }

    private var cardTop: Double { Self.size.height - 426 - Double((options.stats.count + 1) / 2) * 158 }

    private func drawCard(dropped: Double, _ ctx: CGContext) {
        typealias F = RideStatsFormatting
        let cells: [(String, String)] = RideVideoOptions.Stat.allCases.filter(options.stats.contains).map { stat in
            switch stat {
            case .distance:     return (F.distance(ride.distanceMeters, imperial: options.imperial, useCommaDecimal: options.useCommaDecimal), stat.label)
            case .movingTime:   return (F.duration(ride.movingSeconds), stat.label)
            case .ascent:       return (F.elevation(ride.elevationGainMeters, imperial: options.imperial), stat.label)
            case .averageSpeed: return (F.speed(ride.averageSpeedMps, imperial: options.imperial), stat.label)
            case .maxSpeed:     return (F.speed(ride.maxSpeedMps, imperial: options.imperial), stat.label)
            }
        }
        let card = CGRect(x: 48, y: cardTop + dropped, width: Self.size.width - 96, height: Self.size.height - 96 - cardTop)
        ctx.addPath(CGPath(roundedRect: card, cornerWidth: 52, cornerHeight: 52, transform: nil))
        ctx.setFillColor(UIColor(red: 0.055, green: 0.086, blue: 0.137, alpha: 0.95).cgColor)
        ctx.fillPath()
        text(options.title, 70, .bold, width: .condensed)
            .draw(with: CGRect(x: card.minX + 56, y: card.minY + 48, width: card.width - 112, height: 88), options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine], context: nil)
        for (i, c) in cells.enumerated() {
            let x = card.minX + 56 + Double(i % 2) * (card.width - 92) / 2, y = card.minY + 160 + Double(i / 2) * 158
            number(c.0, 84).draw(at: CGPoint(x: x, y: y))
            text(c.1, 32, .medium, color: Self.soft).draw(at: CGPoint(x: x, y: y + 96))
        }
        let y = card.maxY - 132
        ctx.setFillColor(UIColor(white: 1, alpha: 0.13).cgColor)
        ctx.fill(CGRect(x: card.minX + 56, y: y - 24, width: card.width - 112, height: 2))
        logo?.draw(in: CGRect(x: card.minX + 52, y: y, width: 96, height: 96))
        text("TripperDash++", 42, .semibold).draw(at: CGPoint(x: card.minX + 168, y: y + 2))
        text("Navigation for the Royal Enfield Tripper dash", 28, .medium, color: Self.soft).draw(at: CGPoint(x: card.minX + 168, y: y + 54))
    }

    // MARK: - Small things

    private func text(_ s: String, _ size: CGFloat, _ weight: UIFont.Weight, width: UIFont.Width = .standard, color: UIColor = .white, halo: UIColor? = nil) -> NSAttributedString {
        var a: [NSAttributedString.Key: Any] = [.font: UIFont.systemFont(ofSize: size, weight: weight, width: width), .foregroundColor: color]
        if let halo {
            let glow = NSShadow()
            glow.shadowColor = halo
            glow.shadowBlurRadius = 6
            a[.shadow] = glow
        }
        return NSAttributedString(string: s, attributes: a)
    }

    /// "51.9 km" with a small unit.
    private func number(_ s: String, _ size: CGFloat) -> NSAttributedString {
        let parts = s.split(separator: " ", maxSplits: 1).map(String.init)
        let digits = UIFont.systemFont(ofSize: size, weight: .bold, width: .condensed)
        let even = digits.fontDescriptor.addingAttributes([.featureSettings: [[UIFontDescriptor.FeatureKey.type: kNumberSpacingType,
                                                                                UIFontDescriptor.FeatureKey.selector: kMonospacedNumbersSelector]]])
        let out = NSMutableAttributedString(string: parts.first ?? s, attributes: [.font: UIFont(descriptor: even, size: size), .foregroundColor: UIColor.white])
        if parts.count > 1 { out.append(text(" " + parts[1], size * 0.48, .semibold, width: .condensed, color: Self.soft)) }
        return out
    }

    private static func scaled(_ image: CGImage, toWidth width: Int) -> CGImage? {
        let height = image.height * width / max(1, image.width)
        guard let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) else { return nil }
        ctx.interpolationQuality = .medium
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return ctx.makeImage()
    }

    /// The photo as a round pin with a white edge.
    private static func pin(_ image: CGImage) -> CGImage? {
        let side = 104.0, w = Double(image.width), h = Double(image.height), k = (side - 12) / min(w, h)
        guard let ctx = CGContext(data: nil, width: Int(side), height: Int(side), bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) else { return nil }
        ctx.setFillColor(UIColor.white.cgColor)
        ctx.fillEllipse(in: CGRect(x: 0, y: 0, width: side, height: side))
        ctx.addEllipse(in: CGRect(x: 6, y: 6, width: side - 12, height: side - 12))
        ctx.clip()
        ctx.interpolationQuality = .high
        ctx.draw(image, in: CGRect(x: (side - w * k) / 2, y: (side - h * k) / 2, width: w * k, height: h * k))
        return ctx.makeImage()
    }
}

private extension CGContext {
    /// `draw(_:in:)` puts a picture upside down in a y-down context.
    nonisolated func drawUpright(_ image: CGImage, in rect: CGRect) {
        saveGState()
        translateBy(x: rect.minX, y: rect.maxY)
        scaleBy(x: 1, y: -1)
        interpolationQuality = .high
        draw(image, in: CGRect(origin: .zero, size: rect.size))
        restoreGState()
    }

    /// Draw it all as one see-through layer.
    nonisolated func faded(_ alpha: Double, _ body: () -> Void) {
        guard alpha < 1 else { return body() }
        saveGState()
        setAlpha(alpha)
        beginTransparencyLayer(auxiliaryInfo: nil)
        body()
        endTransparencyLayer()
        restoreGState()
    }
}
