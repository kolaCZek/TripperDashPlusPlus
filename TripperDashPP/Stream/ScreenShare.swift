//
//  ScreenShare.swift
//  TripperDashPP
//
//  Another app's screen on the dash, instead of the map (iOS 27 and later).
//
//  ScreenCaptureKit hands us the phone's screen while another app is open.
//  `MapViewSource` asks `frame(on:pool:)` on each of its 4 Hz ticks: while the
//  rider is in another app it gets the chosen part of the screen, and nil
//  (draw the map) in every other case. So the stream, the link, navigation
//  and voice don't know about sharing, and whatever ends it (the rider, iOS,
//  the lock screen) leaves the dash on the map.
//

import CoreImage
import CoreImage.CIFilterBuiltins
import CoreMedia
import CoreVideo
import Foundation
import ImageIO
import Observation
import QuartzCore
import UIKit
import os.log
// Neither the simulator nor SDKs before iOS 27 have it: built without, the
// app has no screen share (`isSupported`).
#if canImport(ScreenCaptureKit)
import ScreenCaptureKit
#endif

/// The part of the screen that goes to the dash, always in the dash's shape.
nonisolated struct ScreenCrop: Codable, Equatable, Sendable {
    static let dashSize = CGSize(width: 526, height: 300)
    private static let aspect = dashSize.width / dashSize.height

    /// Centre, as a fraction of the screen.
    var x: CGFloat = 0.5
    var y: CGFloat = 0.5
    /// 1 = the largest part that fills the dash.
    var zoom: CGFloat = 1

    /// From the whole screen inside the dash's round glass to one pixel of the
    /// screen on one of the dash. `screen` in pixels.
    static func zoomRange(for screen: CGSize) -> ClosedRange<CGFloat> {
        wholeScreen(screen)...max(1, min(screen.width, screen.height * aspect) / dashSize.width)
    }

    /// The screen stands on the bottom edge (see `rect`) and its top corners
    /// touch the glass: with a scale s to the dash,
    /// (s·width / 2)² + (s·height - below)² = r².
    private static func wholeScreen(_ size: CGSize) -> CGFloat {
        let r = MapViewSource.visibleRadius - 1   // the glass is 1 px off the middle
        let below = dashSize.height - MapViewSource.visibleCenter.y
        let a = size.width * size.width / 4 + size.height * size.height, b = size.height * below
        let s = (b + (b * b + a * (r * r - below * below)).squareRoot()) / a
        return s * min(size.width, size.height * aspect) / dashSize.width
    }

    /// In a screen of `size`, origin top-left. Reaches outside it only where
    /// it is larger than the screen: on both sides alike, but only at the top,
    /// where the round glass is narrow. The screen gets the wide bottom.
    func rect(in size: CGSize) -> CGRect {
        let w = min(size.width, size.height * Self.aspect) / max(zoom, Self.wholeScreen(size))
        let h = w / Self.aspect
        return CGRect(x: w >= size.width ? (size.width - w) / 2 : min(max(x * size.width - w / 2, 0), size.width - w),
                      y: h >= size.height ? size.height - h : min(max(y * size.height - h / 2, 0), size.height - h),
                      width: w, height: h)
    }

    /// Dragged by `offset`. Stops at the edge, so dragging back moves at once.
    func moved(by offset: CGSize, in size: CGSize) -> ScreenCrop {
        let from = rect(in: size)
        var crop = self
        crop.x = (from.midX + offset.width) / size.width
        crop.y = (from.midY + offset.height) / size.height
        let to = crop.rect(in: size)
        // Nothing to drag where the whole screen is in: keep it for zooming in.
        crop.x = to.width < size.width - 0.01 ? to.midX / size.width : x
        crop.y = to.height < size.height - 0.01 ? to.midY / size.height : y
        return crop
    }
}

/// The newest captured screen, written on the capture queue.
nonisolated final class ScreenFrames: @unchecked Sendable {
    struct Frame {
        let buffer: CVPixelBuffer
        let serial: Int
    }
    private let lock = NSLock()
    private var newest: Frame?
    private var serial = 0

    func put(_ buffer: CVPixelBuffer) {
        lock.withLock {
            serial += 1
            newest = Frame(buffer: buffer, serial: serial)
        }
    }
    func clear() { lock.withLock { newest = nil } }
    var latest: Frame? { lock.withLock { newest } }
}

/// One captured screen → one dash frame, off the main actor.
nonisolated final class ScreenFrameJob: @unchecked Sendable {
    /// On the CPU: iOS doesn't let an app in the background use the GPU, and
    /// sharing only ever draws in the background.
    private static let context = CIContext(options: [.useSoftwareRenderer: true, .workingColorSpace: NSNull()])
    /// Long side of `picture`, px.
    private static let pictureSide: CGFloat = 1600

    let frame: ScreenFrames.Frame
    let orientation: CGImagePropertyOrientation
    let crop: ScreenCrop
    let wantsPicture: Bool
    let pool: CVPixelBufferPool?
    /// Results, read once `render()` has returned.
    private(set) var renderMs = 0
    private(set) var output: CVPixelBuffer?
    /// The whole screen as captured, not turned.
    private(set) var picture: CGImage?

    init(frame: ScreenFrames.Frame, orientation: CGImagePropertyOrientation, crop: ScreenCrop, wantsPicture: Bool, pool: CVPixelBufferPool?) {
        self.frame = frame
        self.orientation = orientation
        self.crop = crop
        self.wantsPicture = wantsPicture
        self.pool = pool
    }

    func render() {
        let began = CACurrentMediaTime()
        defer { renderMs = Int((CACurrentMediaTime() - began) * 1000) }
        guard let pool else { return }
        let captured = CIImage(cvPixelBuffer: frame.buffer)
        let turned = captured.oriented(orientation)
        let screen = turned.transformed(by: CGAffineTransform(translationX: -turned.extent.minX, y: -turned.extent.minY))
        let size = screen.extent.size
        guard size.width > 0, size.height > 0 else { return }
        let crop = self.crop.rect(in: size)
        var made: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &made)
        guard let buffer = made else { return }
        // Core Image counts y from the bottom, the crop from the top.
        var left = -crop.minX, bottom = -(size.height - crop.maxY)
        var scale = ScreenCrop.dashSize.width / crop.width
        if abs(scale - 1) < 0.01 {   // 1:1: whole pixels, no resampling
            (scale, left, bottom) = (1, left.rounded(), bottom.rounded())
        }
        let moved = screen.clampedToExtent().transformed(by: CGAffineTransform(translationX: left, y: bottom))
        var part = scale == 1 ? moved : Self.scaled(moved, by: scale)
        if crop.width > size.width + 1 || crop.height > size.height + 1 {   // black bars
            part = part.cropped(to: CGRect(x: left * scale, y: bottom * scale, width: size.width * scale,
                                           height: size.height * scale).integral)
                .composited(over: .black)
        }
        Self.context.render(part, to: buffer, bounds: CGRect(origin: .zero, size: ScreenCrop.dashSize), colorSpace: nil)
        output = buffer
        guard wantsPicture else { return }
        let full = captured.extent.size
        let shrink = min(1, Self.pictureSide / max(full.width, full.height))
        picture = Self.context.createCGImage(Self.scaled(captured.clampedToExtent(), by: shrink),
                                             from: CGRect(x: 0, y: 0, width: (full.width * shrink).rounded(.down),
                                                          height: (full.height * shrink).rounded(.down)))
    }

    /// `picture` the way the rider wants it.
    static func turned(_ picture: CGImage, _ orientation: CGImagePropertyOrientation) -> CGImage? {
        let image = CIImage(cgImage: picture).oriented(orientation)
        return context.createCGImage(image, from: image.extent)
    }

    /// What the dash gets of `picture` (turned), black bars included.
    static func dash(_ picture: CGImage, _ crop: ScreenCrop) -> CGImage? {
        let size = CGSize(width: picture.width, height: picture.height)
        let r = crop.rect(in: size), scale = ScreenCrop.dashSize.width / r.width
        // Starts out black.
        guard let context = CGContext(data: nil, width: Int(ScreenCrop.dashSize.width), height: Int(ScreenCrop.dashSize.height),
                                      bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        context.interpolationQuality = .high
        context.draw(picture, in: CGRect(x: -r.minX * scale, y: -(size.height - r.maxY) * scale,
                                         width: size.width * scale, height: size.height * scale))
        return context.makeImage()
    }

    /// Lanczos: small text survives being shrunk to the dash.
    private static func scaled(_ image: CIImage, by scale: CGFloat) -> CIImage {
        let filter = CIFilter.lanczosScaleTransform()
        filter.inputImage = image
        filter.scale = Float(scale)
        filter.aspectRatio = 1
        return filter.outputImage ?? image
    }
}

@MainActor
@Observable
final class ScreenShare {
    enum State { case off, asking, on }

    static var isSupported: Bool {
        #if canImport(ScreenCaptureKit)
        if #available(iOS 27.0, *) { return true }
        #endif
        return false
    }

    private(set) var state: State = .off
    /// Why sharing didn't start, or ended other than by our Stop.
    private(set) var problem: String?
    /// What the other app looked like, turned as chosen, to place the crop on.
    private(set) var picture: CGImage?
    @ObservationIgnored private var captured: CGImage? { didSet { turnPicture() } }
    /// `picture` is from this share.
    private var seen = false

    /// The part of the shared app the dash showed last, for the demo dash:
    /// back in the app the real one shows the map, so a demo that did the same
    /// would never show the share. nil = not sharing, or nothing seen yet.
    var dashPreview: CGImage? {
        guard state == .on, seen, let picture else { return nil }
        return ScreenFrameJob.dash(picture, crop)
    }

    /// How the iPhone sits in its mount, chosen by the rider: the captured
    /// picture keeps the shape of the upright phone, and iOS 27.3 doesn't say
    /// when an app is shown sideways.
    var sideways: Bool { didSet { defaults.set(sideways, forKey: "screenShare.sideways"); turnPicture() } }
    /// Sideways with the phone's top edge to the right instead of the left.
    var topToTheRight: Bool { didSet { defaults.set(topToTheRight, forKey: "screenShare.topToTheRight"); turnPicture() } }

    var orientation: CGImagePropertyOrientation { !sideways ? .up : topToTheRight ? .right : .left }

    private func turnPicture() {
        picture = orientation == .up ? captured : captured.flatMap { ScreenFrameJob.turned($0, orientation) }
    }

    /// The crop in use.
    var crop: ScreenCrop {
        get { sideways ? landscape : portrait }
        set { if sideways { landscape = newValue } else { portrait = newValue } }
    }

    /// One crop for the phone held upright, one for sideways.
    var portrait: ScreenCrop { didSet { save(portrait, "screenShare.portrait") } }
    var landscape: ScreenCrop { didSet { save(landscape, "screenShare.landscape") } }

    @ObservationIgnored private let defaults: UserDefaults
    /// A new one for each capture: what an ended one still delivers while it
    /// stops goes nowhere.
    @ObservationIgnored private var frames = ScreenFrames()
    /// The running `ScreenCapture` (its type needs iOS 27).
    @ObservationIgnored private var capture: AnyObject?
    /// The last frame made, sent again while neither screen nor crop changes.
    @ObservationIgnored private var last: (serial: Int, orientation: CGImagePropertyOrientation, crop: ScreenCrop, output: CVPixelBuffer)?
    /// Taken, but shown only when the next one comes: the newest picture may
    /// already be the app switcher on the way back to us.
    @ObservationIgnored private var newestPicture: CGImage?
    @ObservationIgnored private var pictureAt = -TimeInterval.infinity
    private static let pictureEvery: TimeInterval = 2
    @ObservationIgnored private let log = Logger(subsystem: "eu.kolaczek.tripperdashpp", category: "ScreenShare")

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        func load(_ key: String) -> ScreenCrop {
            defaults.data(forKey: key).flatMap { try? JSONDecoder().decode(ScreenCrop.self, from: $0) } ?? ScreenCrop()
        }
        portrait = load("screenShare.portrait")
        landscape = load("screenShare.landscape")
        sideways = defaults.bool(forKey: "screenShare.sideways")
        topToTheRight = defaults.bool(forKey: "screenShare.topToTheRight")
        // iOS should end the capture on lock by itself; don't depend on it, a
        // frozen picture would hide the map. (Posted with a passcode set.)
        // Never removed: lives as long as the app.
        _ = NotificationCenter.default.addObserver(forName: UIApplication.protectedDataWillBecomeUnavailableNotification,
                                                   object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.phoneLocked() }
        }
    }

    private func phoneLocked() {
        guard state != .off else { return }
        stop()
        problem = Self.endedByIOS
    }

    /// iOS 27.3.1 ends the capture on lock with the same error as a stop in its
    /// own controls (`userStopped`), so name both.
    nonisolated static let endedByIOS = "Sharing ended. Locking the iPhone ends it, and so does stopping it in iOS."

    private func save(_ crop: ScreenCrop, _ key: String) {
        defaults.set(try? JSONEncoder().encode(crop), forKey: key)
    }

    /// Asks with the system's sheet, every time: iOS has no "always allow".
    func start() {
        #if canImport(ScreenCaptureKit)
        guard state == .off, #available(iOS 27.0, *) else { return }
        problem = nil
        state = .asking
        let new = ScreenCapture(frames: frames)
        new.onEvent = { [weak self, weak new] event in
            guard let self, let new, self.capture === new else { return }   // an older one
            switch event {
            case .started:
                self.state = .on
                self.log.info("screen share on")
            case .ended(let reason):
                self.problem = reason
                self.end()
            }
        }
        capture = new
        new.ask()
        #endif
    }

    func stop() {
        problem = nil
        guard state != .off else { return }
        #if canImport(ScreenCaptureKit)
        if #available(iOS 27.0, *) { (capture as? ScreenCapture)?.stop() }
        #endif
        end()
    }

    private func end() {
        capture = nil
        state = .off
        frames = ScreenFrames()
        last = nil
        newestPicture = nil
        seen = false
        log.info("screen share off")
    }

    /// The dash frame for this tick, or nil = draw the map: not sharing, or
    /// the rider is in TripperDash++ (its own screen is no use on the dash).
    /// `renderMs` nil = the last one again.
    func frame(on queue: DispatchQueue, pool: CVPixelBufferPool?) async -> (buffer: CVPixelBuffer, renderMs: Int?)? {
        guard state == .on, UIApplication.shared.applicationState == .background, let frame = frames.latest else {
            newestPicture = nil
            return nil
        }
        let now = ProcessInfo.processInfo.systemUptime
        let wantsPicture = now - pictureAt >= Self.pictureEvery
        if let last, last.serial == frame.serial, last.orientation == orientation, last.crop == crop, !wantsPicture {
            return (last.output, nil)
        }
        let job = ScreenFrameJob(frame: frame, orientation: orientation, crop: crop, wantsPicture: wantsPicture, pool: pool)
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            queue.async { job.render(); done.resume() }
        }
        guard state == .on else { return nil }   // ended while it rendered
        guard let output = job.output else { return nil }
        last = (frame.serial, job.orientation, job.crop, output)
        if let picture = job.picture {
            if let shown = newestPicture {
                captured = shown
                seen = true
            }
            newestPicture = picture
            pictureAt = now
        }
        return (output, job.renderMs)
    }
}

#if canImport(ScreenCaptureKit)
/// The ScreenCaptureKit half: the system's sheet, then the capture.
@available(iOS 27.0, *)
@MainActor
private final class ScreenCapture: NSObject {
    enum Event: Sendable { case started, ended(String?) }

    var onEvent: (Event) -> Void = { _ in }
    private let frames: ScreenFrames
    private let queue = DispatchQueue(label: "TripperDashPP.ScreenShare", qos: .userInitiated)
    private var stream: SCStream?
    private var stopped = false
    private let log = Logger(subsystem: "eu.kolaczek.tripperdashpp", category: "ScreenShare")

    init(frames: ScreenFrames) { self.frames = frames }

    func ask() {
        let picker = SCContentSharingPicker.shared
        guard picker.isAvailable else {
            onEvent(.ended("Screen sharing isn't available on this iPhone right now."))
            return
        }
        picker.add(self)
        picker.isActive = true
        picker.present()
    }

    func stop() {
        stopped = true
        closePicker()
        guard let stream else { return }
        self.stream = nil
        Task { try? await stream.stopCapture() }
    }

    private func closePicker() {
        let picker = SCContentSharingPicker.shared
        picker.remove(self)
        picker.isActive = false
    }

    private func begin(_ filter: SCContentFilter) async {
        guard !stopped, stream == nil else { return }
        let config = SCStreamConfiguration()
        // Every pixel: zoomed in all the way, the dash shows them 1:1.
        let screen = UIScreen.main.nativeBounds.size
        config.width = Int(screen.width / 2) * 2
        config.height = Int(screen.height / 2) * 2
        config.capturesAudio = false
        let new = SCStream(filter: filter, configuration: config, delegate: self)
        stream = new
        do {
            try new.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
            try await new.startCapture()
        } catch {
            fail(error)
            return
        }
        if stopped {   // while it was starting
            try? await new.stopCapture()
            return
        }
        closePicker()
        onEvent(.started)
    }

    private func fail(_ error: any Error) {
        guard !stopped else { return }
        stopped = true
        closePicker()
        stream = nil
        let e = error as NSError
        log.error("screen capture ended: \(e.domain, privacy: .public) \(e.code, privacy: .public) \(e.localizedDescription, privacy: .public)")
        let userStopped = (error as? SCStreamError)?.code == .userStopped
        onEvent(.ended(userStopped ? ScreenShare.endedByIOS : "Screen sharing ended: \(e.localizedDescription)"))
    }
}

@available(iOS 27.0, *)
extension ScreenCapture: SCContentSharingPickerObserver {
    nonisolated func contentSharingPicker(_ picker: SCContentSharingPicker, didUpdateWith filter: SCContentFilter, for stream: SCStream?) {
        nonisolated(unsafe) let filter = filter   // handed over, not used here again
        Task { @MainActor in await self.begin(filter) }
    }

    nonisolated func contentSharingPicker(_ picker: SCContentSharingPicker, didCancelFor stream: SCStream?) {
        Task { @MainActor in
            guard self.stream == nil, !self.stopped else { return }
            self.stop()
            self.onEvent(.ended(nil))
        }
    }

    nonisolated func contentSharingPickerStartDidFailWithError(_ error: any Error) {
        Task { @MainActor in self.fail(error) }
    }
}

@available(iOS 27.0, *)
extension ScreenCapture: SCStreamDelegate, SCStreamOutput {
    nonisolated func stream(_ stream: SCStream, didStopWithError error: any Error) {
        Task { @MainActor in self.fail(error) }
    }

    nonisolated func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen else { return }
        let info = (CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false)
            as? [[SCStreamFrameInfo: Any]])?.first
        // The screen went off or the capture is paused: back to the map.
        switch (info?[.status] as? Int).flatMap(SCFrameStatus.init(rawValue:)) {
        case .blank, .suspended, .stopped: frames.clear(); return
        default: break
        }
        // No image: nothing on the screen changed.
        guard let buffer = sampleBuffer.imageBuffer else { return }
        frames.put(buffer)
    }
}
#endif
