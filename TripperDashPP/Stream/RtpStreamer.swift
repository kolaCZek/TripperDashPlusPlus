//
//  RtpStreamer.swift
//  TripperDashPP
//
//  High-level orchestrator for the Phase 4 video pipeline:
//
//    FrameSource → H264Encoder → RtpPacketizer → UDP socket on bike:5000
//
//  Owns the lifecycle (start/stop), wires the components together, and
//  publishes live metrics that the AppStatus / StreamingView read.
//
//  Threading: the FrameSource fires its callback (MapViewSource: on the
//  main actor); the encoder callback runs on a VideoToolbox-managed
//  thread and hops onto `sendQueue`, where `RtpSendPipe` packetizes and
//  sends without touching the main actor. The pipe's counters sit behind
//  a lock; the main actor reads them once a second (`flushMetrics`). The
//  only main-actor hop left on the path is the once-per-frame PROJ_FRAME kick
//  to BikeLink (4 Hz).
//

import Foundation
import Network
import CoreMedia
import os.log

/// Live counters surfaced to the UI. Updated and read on the main actor.
struct RtpStreamerMetrics: Sendable, Equatable {
    var encodedFps: Double = 0
    var kbpsOut: Double = 0
    var packetsSent: UInt64 = 0
    var packetsDropped: UInt64 = 0
    var nalsEmitted: UInt64 = 0
    var idrCount: UInt64 = 0
    var lastError: String?
}

@MainActor
final class RtpStreamer {

    enum State: String, Sendable {
        case idle
        case starting
        case running
        case stopping
        case failed
    }

    // MARK: - Inputs

    private let bikeHost: String
    private let bikePort: UInt16
    private let source: FrameSource
    private let encoder: H264Encoder
    /// Packetize + send, on `sendQueue`. One per streamer, so the RTP
    /// sequence number, SSRC and timestamp base survive a stop/start.
    private let pipe = RtpSendPipe(
        packetizer: RtpPacketizer(),
        // RTP timestamp base (90 kHz, per RFC 6184)
        timestampBase: UInt32.random(in: 0..<UInt32.max)
    )

    /// Hook into the BikeLink so the streamer can announce per-frame
    /// `PROJ_FRAME` (projection-frame) TLVs over the K1G control plane (UDP
    /// TX :2000). Weak to avoid a retain cycle — the link outlives any
    /// single streamer instance.
    weak var bikeLink: BikeLink?

    // MARK: - Networking

    private var connection: NWConnection?
    private let sendQueue = DispatchQueue(label: "TripperDashPP.RtpStreamer.send", qos: .userInitiated)

    // MARK: - State

    private(set) var state: State = .idle
    private(set) var metrics = RtpStreamerMetrics()
    /// Hook the UI uses to redraw when metrics change. Fires on the main actor.
    var onMetrics: ((RtpStreamerMetrics) -> Void)?

    // Throughput accounting (the counters themselves live in `pipe`)
    private var lastTickAt = Date()
    private var metricsTimer: Timer?

    private let log = Logger(subsystem: "eu.kolaczek.tripperdashpp", category: "RtpStreamer")

    init(bikeHost: String, bikePort: UInt16 = K1G.rtpPort, source: FrameSource) {
        self.bikeHost = bikeHost
        self.bikePort = bikePort
        self.source = source
        self.encoder = H264Encoder(
            width: Int32(source.frameSize.width),
            height: Int32(source.frameSize.height),
            fps: Int32(source.targetFps)
        )
    }

    deinit {
        // deinit may run off-main; tear down inline.
        pipe.end()
        connection?.cancel()
    }

    // MARK: - Lifecycle

    func start() {
        guard state == .idle || state == .failed else { return }
        state = .starting
        metrics = RtpStreamerMetrics()
        log.info("RtpStreamer starting → udp://\(self.bikeHost, privacy: .public):\(self.bikePort)")

        // 1. UDP connection via Network.framework
        let endpoint = NWEndpoint.hostPort(
            host: NWEndpoint.Host(bikeHost),
            port: NWEndpoint.Port(integerLiteral: bikePort)
        )
        let params = NWParameters.udp
        let conn = NWConnection(to: endpoint, using: params)
        conn.stateUpdateHandler = { [weak self] s in
            Task { @MainActor [weak self] in self?.handleConnectionState(s) }
        }
        conn.start(queue: sendQueue)
        self.connection = conn

        // 2. Encoder callback → packetize → send, all on `sendQueue`.
        //    Tell the dash a new map bitmap was rendered (PROJ_FRAME) once per
        //    frame — without it the dash never refreshes the projection
        //    surface even though the RTP packets are arriving. That kick is
        //    BikeLink's (main actor), so it is the one hop per frame.
        pipe.begin(connection: conn, onFrame: { [weak self] in
            Task { @MainActor [weak self] in
                await self?.bikeLink?.sendProjectionFrame()
            }
        })
        lastTickAt = Date()
        let pipe = self.pipe
        let queue = sendQueue
        encoder.onNAL = { @Sendable nal in
            queue.async { pipe.handle(nal) }
        }
        do {
            try encoder.start()
        } catch {
            fail(reason: "Encoder start failed: \(error)")
            return
        }

        // 3. Source → encoder. Callback thread is the source's choice
        //    (MapViewSource: main actor); encoder serialises onto its own
        //    VideoToolbox queue.
        source.start { [weak self] pixelBuffer, pts in
            self?.encoder.encode(pixelBuffer: pixelBuffer, presentationTime: pts)
        }

        // 4. Metrics tick — once per second on main
        metricsTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in self?.flushMetrics() }
        }

        state = .running
    }

    func stop() {
        guard state == .running || state == .starting else { return }
        state = .stopping
        log.info("RtpStreamer stopping")
        metricsTimer?.invalidate()
        metricsTimer = nil
        source.stop()
        encoder.stop()
        // NALs still queued on `sendQueue` now count as dropped, as they
        // did when `send` found `connection == nil`.
        pipe.end()
        connection?.cancel()
        connection = nil
        state = .idle
    }

    // MARK: - Networking events

    private func handleConnectionState(_ s: NWConnection.State) {
        switch s {
        case .ready:
            log.info("UDP connection ready (\(self.bikeHost, privacy: .public):\(self.bikePort))")
        case .failed(let err):
            // Transport only (not an encoder that won't start, which would
            // reconnect in a loop). Not for a stream we stopped ourselves.
            if state != .idle { bikeLink?.reportStreamFailed() }
            fail(reason: "UDP failed: \(err.localizedDescription)")
        case .waiting(let err):
            log.warning("UDP waiting: \(err.localizedDescription, privacy: .public)")
        case .cancelled:
            log.info("UDP cancelled")
        default:
            break
        }
    }

    private func fail(reason: String) {
        log.error("\(reason, privacy: .public)")
        metrics.lastError = reason
        onMetrics?(metrics)
        // stop() first: it only tears down from .running/.starting, and it
        // ends in .idle, so .failed has to be set after it.
        stop()
        state = .failed
    }

    // MARK: - Metrics

    /// 1 Hz (the Timer in `start`): the only place the send path's
    /// counters reach the main actor.
    private func flushMetrics() {
        let now = Date()
        let dt = max(now.timeIntervalSince(lastTickAt), 0.001)
        let c = pipe.takeWindow()
        let fps = Double(c.windowFrames) / dt
        let kbps = Double(c.windowBytes * 8) / dt / 1000.0
        metrics.encodedFps = fps
        metrics.kbpsOut = kbps
        metrics.packetsSent = c.packetsSent
        metrics.packetsDropped = c.packetsDropped
        metrics.nalsEmitted = c.nalsEmitted
        metrics.idrCount = c.idrCount
        lastTickAt = now
        onMetrics?(metrics)
    }
}

/// Encoded NAL → RTP datagrams → UDP, entirely on the streamer's
/// `sendQueue`, never on the main actor: per-NAL and per-datagram hops
/// would be dozens of main-actor jobs a second (frame rate × several FU-A
/// fragments), and any of them queued behind a tile bake would delay the
/// stream.
///
/// `@unchecked Sendable`: `connection`, `onFrame`, `counters`, `stats`, `failedRun` and
/// `lastFrameUptime` are only touched under `lock`; `packetizer` is not locked and is only used from
/// `handle`, which runs on the one serial `sendQueue`.
nonisolated final class RtpSendPipe: @unchecked Sendable {

    nonisolated struct Counters: Sendable {
        /// Reset by every `takeWindow` (the 1 Hz fps / kbps window).
        /// Coded frames (IDR / non-IDR), not parameter sets.
        var windowFrames: UInt64 = 0
        var windowBytes: UInt64 = 0
        /// Cumulative since `begin`.
        var packetsSent: UInt64 = 0
        var packetsDropped: UInt64 = 0
        var nalsEmitted: UInt64 = 0
        var idrCount: UInt64 = 0
    }

    private let packetizer: RtpPacketizer
    private let timestampBase: UInt32
    private let lock = NSLock()
    private var connection: NWConnection?
    private var onFrame: (@Sendable () -> Void)?
    private var counters = Counters()
    private var stats = StreamStats()
    /// Failed datagram sends in a row: the log gets the first and a count,
    /// not one line per datagram through a Wi-Fi blip.
    private var failedRun: UInt64 = 0
    /// Uptime of the last coded frame sent, for the `rtp gap` log.
    private var lastFrameUptime: TimeInterval?
    /// Frame-to-frame gap that counts as an outbound stall (3 frame slots
    /// at 4 fps). Without a matching `render stall` it points at the
    /// encoder or the send path.
    static let rtpGapLogSeconds: TimeInterval = 0.75
    private let log = Logger(subsystem: "eu.kolaczek.tripperdashpp", category: "RtpStreamer")

    init(packetizer: RtpPacketizer, timestampBase: UInt32) {
        self.packetizer = packetizer
        self.timestampBase = timestampBase
    }

    /// Start sending on `connection`; `onFrame` fires once per coded frame.
    func begin(connection: NWConnection, onFrame: @escaping @Sendable () -> Void) {
        lock.withLock {
            self.connection = connection
            self.onFrame = onFrame
            counters = Counters()
            stats = StreamStats()
            lastFrameUptime = nil
        }
    }

    /// Stop sending: later NALs are packetized and counted as dropped.
    func end() {
        // Called twice per stream (`stop()`, then `deinit`): only the first,
        // live one logs, or a NAL flushed in between shows as a phantom stream.
        let (pending, left): (TimeInterval?, (StreamStats, UInt64)?) = lock.withLock {
            let live = connection != nil
            connection = nil
            onFrame = nil
            let left = live && stats.frames > 0 ? (stats, counters.packetsDropped) : nil
            stats = StreamStats()
            return (live ? lastFrameUptime.map { ProcessInfo.processInfo.systemUptime - $0 } : nil, left)
        }
        // A stage that never recovered (e.g. the encoder silently stopped
        // emitting) never reaches `handle`, so its gap is only visible here.
        if let pending, pending > Self.rtpGapLogSeconds {
            log.notice("rtp gap \(Int(pending * 1000), privacy: .public) ms (at stop)")
        }
        // The partial window: the seconds before a link drop.
        if let left {
            log.info("rtp \(left.0.line, privacy: .public), \(left.1, privacy: .public) packets dropped total (at stop)")
        }
    }

    /// Snapshot of the counters; restarts the fps / kbps window.
    func takeWindow() -> Counters {
        lock.withLock {
            let snapshot = counters
            counters.windowFrames = 0
            counters.windowBytes = 0
            return snapshot
        }
    }

    /// Send-queue only.
    func handle(_ nal: EncodedNAL) {
        // 90 kHz RTP timestamp = PTS seconds × 90000, plus the base.
        let ptsSeconds = CMTimeGetSeconds(nal.timestamp)
        let rtpTs = timestampBase &+ UInt32(truncatingIfNeeded: Int64(ptsSeconds * 90_000))

        // Mark the last fragment of an access unit (the IDR / non-IDR
        // frame itself) with the marker bit, per RFC 6184.
        let markerOnLast: Bool
        let isFrame: Bool
        let isIDR: Bool
        switch nal.kind {
        case .idr:
            markerOnLast = true
            isFrame = true
            isIDR = true
        case .nonIDR:
            markerOnLast = true
            isFrame = true
            isIDR = false
        default:
            markerOnLast = false
            isFrame = false
            isIDR = false
        }

        // Taken before packetizing, so `queue max` is the wait alone.
        let now = ProcessInfo.processInfo.systemUptime
        let datagrams = packetizer.packetize(
            nal: nal.bytes, timestamp90kHz: rtpTs, markerOnLast: markerOnLast
        )

        let queueMs = nal.emittedAt > 0 ? Int((now - nal.emittedAt) * 1000) : 0
        let (link, frameGap, window): ((connection: NWConnection?, onFrame: (@Sendable () -> Void)?), TimeInterval?, (StreamStats, UInt64)?) = lock.withLock {
            if isIDR { counters.idrCount += 1 }
            counters.nalsEmitted += 1
            stats.queueMsMax = max(stats.queueMsMax, queueMs)
            var gap: TimeInterval?
            var cut: (StreamStats, UInt64)?
            if isFrame {
                if let last = lastFrameUptime { gap = now - last }
                lastFrameUptime = now
                // ponytail: one slice per frame (VT's default, nothing set in
                // createSession); a multi-slice encoder would count each slice
                // as a frame here. Count on a PTS change if that ever happens.
                counters.windowFrames += 1
                stats.addFrame(bytes: nal.bytes.count, packets: datagrams.count, isIDR: isIDR, encodeMs: nal.encodeMs)
                if stats.frames >= StreamStats.windowFrames {
                    cut = (stats, counters.packetsDropped)
                    stats = StreamStats()
                }
            }
            return ((connection: connection, onFrame: onFrame), gap, cut)
        }
        if let frameGap, frameGap > Self.rtpGapLogSeconds {
            log.notice("rtp gap \(Int(frameGap * 1000), privacy: .public) ms")
        }
        for datagram in datagrams {
            send(datagram, on: link.connection)
        }
        // After the sends: no logging in front of a frame.
        if let window {
            log.info("rtp \(window.0.line, privacy: .public), \(window.1, privacy: .public) packets dropped total")
        }

        // Once per frame, not once per NAL — parameter sets don't count.
        if isFrame {
            link.onFrame?()
        }
    }

    private func send(_ datagram: RtpDatagram, on connection: NWConnection?) {
        guard let connection else {
            lock.withLock { counters.packetsDropped += 1 }
            return
        }
        lock.withLock { counters.windowBytes += UInt64(datagram.bytes.count) }
        connection.send(content: datagram.bytes, completion: .contentProcessed { err in
            if let err {
                let first = self.lock.withLock { () -> Bool in
                    self.counters.packetsDropped += 1
                    self.failedRun += 1
                    return self.failedRun == 1
                }
                if first {
                    self.log.warning("UDP send failed (seq=\(datagram.sequence)): \(err.localizedDescription, privacy: .public)")
                }
            } else {
                let run = self.lock.withLock { () -> UInt64 in
                    self.counters.packetsSent += 1
                    defer { self.failedRun = 0 }
                    return self.failedRun
                }
                if run > 0 {
                    self.log.notice("UDP sends back after \(run, privacy: .public) failed")
                }
            }
        })
    }
}

/// Per-frame stream numbers for issue #304, logged as one `rtp …` line every
/// `windowFrames` coded frames (15 s at 4 fps) next to `frame tick`.
nonisolated struct StreamStats: Sendable {
    static let windowFrames = 60

    var frames = 0, idrFrames = 0
    var bytesSum = 0, bytesMax = 0, idrBytesMax = 0
    /// Datagrams per frame: the burst one frame puts on Wi-Fi at once (an
    /// IDR's SPS + PPS go out right before it as 2 more).
    var packetsMax = 0
    var encodeMsSum = 0, encodeMsMax = 0
    /// Longest a NAL waited on `sendQueue` after the encoder emitted it: the
    /// delay that can turn into an `rtp gap`. Not air time (UDP).
    var queueMsMax = 0

    mutating func addFrame(bytes: Int, packets: Int, isIDR: Bool, encodeMs: Int) {
        frames += 1
        bytesSum += bytes
        bytesMax = max(bytesMax, bytes)
        if isIDR { idrFrames += 1; idrBytesMax = max(idrBytesMax, bytes) }
        packetsMax = max(packetsMax, packets)
        encodeMsSum += encodeMs
        encodeMsMax = max(encodeMsMax, encodeMs)
    }

    var line: String {
        let n = max(1, frames)
        return "\(frames) frames (\(idrFrames) IDR), bytes avg \(bytesSum / n) max \(bytesMax) IDR max \(idrBytesMax), "
            + "packets max \(packetsMax), encode avg \(encodeMsSum / n) max \(encodeMsMax) ms, queue max \(queueMsMax) ms"
    }
}
