//
//  BikeLink.swift
//  TripperDashPP
//
//  Top-level orchestrator that owns the K1G control-plane state machine.
//
//      idle ─→ connecting ─→ handshaking ─→ connected
//                                              │   ↑
//                          unexpected drop     ↓   │ reconnect succeeds
//                                          reconnecting
//
//  Any failure lands in `.error`; `connect()` or `disconnect()` clears it
//  back to `.idle`. `.reconnecting` gives up into `.error` after
//  `K1G.reconnectMaxDuration`.
//
//  - `connect()` (a fresh one) checks the Wi-Fi SSID, waits for a dash-subnet
//    address, opens the UDP socket, runs the RSA handshake, and starts the
//    inbound and heartbeat loops; demo mode fakes `.connected` instead. On success, `state` becomes `.connected` and we
//    expose the negotiated `aesKey` (not currently used by anything;
//    kept for future encrypted payloads).
//  - `disconnect()` cancels everything and returns to `.idle`.
//
//  We deliberately keep the API on the main actor because UI binds to
//  `@Observable` state. The actual networking lives in `DashSocket`
//  (own actor) and is called via `await`.
//

import Foundation
import Network
import NetworkExtension
import os
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

@MainActor
@Observable
final class BikeLink {

    // MARK: - Public state

    enum LinkState: Equatable, Sendable {
        case idle
        case connecting
        case handshaking
        case reconnecting     // dropped after being connected; auto-retrying
        case connected
        case error(String)
    }

    private(set) var state: LinkState = .idle {
        didSet { if case .error = state {} else { reconnectGaveUp = false } }
    }

    /// The `.error` is the auto-reconnect that ran out of its budget. Set just
    /// before that state; any other state clears it.
    private(set) var reconnectGaveUp = false

    /// Consecutive reconnect attempts where the datagrams left the phone but
    /// the dash never answered. Reset by any attempt that fails differently,
    /// and by a successful connect.
    ///
    /// The distinction matters because the two failure shapes need opposite
    /// things from the rider. `sendto` failing (`Host is down`, `No route to
    /// host`) means the phone cannot reach the dash's address at all —
    /// normal when riding away from the bike, and it fixes itself on return.
    /// `sendto` succeeding while the handshake times out with rx=0 means
    /// something IS at 192.168.1.1 answering at the link layer, but the K1G
    /// control plane is not replying: the dash's Wi-Fi and network stack are
    /// alive while its app-level server is wedged. No amount of retrying
    /// fixes that — only power-cycling the dash does.
    private(set) var consecutiveSilentAttempts = 0

    /// True when the dash looks reachable but its K1G server has stopped
    /// answering, so the UI can say something more useful than
    /// "Reconnecting…".
    ///
    /// Threshold is deliberately above the dash's own boot time: per
    /// `K1G.bootRaceMaxAttempts`, the Tripper brings its Wi-Fi AP up ~28 s
    /// before its control-plane task is ready, and every ordinary ignition-on
    /// produces exactly this rx=0 shape while that happens. At roughly
    /// `handshakeStepTimeout + bootRaceRetryInterval` (~7 s) per attempt,
    /// 8 attempts is ~56 s — twice the boot window, so a normal start never
    /// trips it.
    ///
    /// Field case that motivated it (2026-09-02, 16:23-16:36): a heartbeat
    /// drop after 63 minutes of a healthy link, then 110 reconnect attempts
    /// over 13 minutes, most of them sendto-OK/rx=0. The rider had no way to
    /// tell that from "out of range" and was left checking iOS Settings,
    /// which correctly showed Wi-Fi connected.
    var dashUnresponsive: Bool {
        consecutiveSilentAttempts >= Self.silentAttemptsBeforeUnresponsive
    }

    /// See `dashUnresponsive`.
    static let silentAttemptsBeforeUnresponsive = 8

    /// True only while `runConnectFlow` is blocked waiting for the Wi-Fi
    /// interface to become usable (DHCP lease) right after association, before
    /// the socket opens. Drives a distinct "Waiting for Wi-Fi…" label so the
    /// rider knows the app is waiting on the network handoff, not stalled. The
    /// coarse `state` stays `.connecting` throughout (no new enum case to thread
    /// through every switch).
    private(set) var isWaitingForWifi = false

    /// AES-256 session key the bike now also has (currently unused).
    private(set) var aesKey: Data?

    /// Last error description for the UI.
    private(set) var lastError: String?

    /// Configuration. `bikeHost` defaults to the real Tripper AP address;
    /// `ssid` starts empty and `AppStatus` sets it from the selected saved
    /// bike. Both are persisted in UserDefaults.
    var bikeHost: String {
        didSet {
            UserDefaults.standard.set(bikeHost, forKey: Self.bikeHostKey)
        }
    }
    var ssid: String {
        didSet {
            UserDefaults.standard.set(ssid, forKey: Self.ssidKey)
        }
    }


    /// Demo mode: when true, `connect()` FAKES an established link — no UDP
    /// socket, no RSA handshake, no heartbeat/reconnect — so the app can run
    /// its full real pipeline (real GPS, real routing, real map compositing,
    /// real voice) without the physical dash. The composited video frame and
    /// the native nav bubble are mirrored on-screen instead of shoved into the
    /// void over Wi-Fi (see `DemoDashModel` + `AppStatus` frame mirror).
    /// Persisted like `bikeHost`/`ssid` so a reviewer's choice survives relaunch.
    var demoMode: Bool {
        didSet {
            UserDefaults.standard.set(demoMode, forKey: Self.demoModeKey)
        }
    }

    private static let bikeHostKey = "BikeLink.bikeHost"
    private static let ssidKey = "BikeLink.ssid"
    private static let demoModeKey = "BikeLink.demoMode"

    /// True while the link is a faked demo link (persisted flag). Used by
    /// `AppStatus` to route the streaming path to the on-screen mirror instead
    /// of the UDP streamer, and by the UI to relabel the connect CTA / banner.
    var isDemo: Bool { demoMode }

    /// Convenience for downstream components (RTP streamer) that need
    /// the dash IP without poking at the link's internals. In demo mode we
    /// still return `bikeHost` while "connected" so callers that gate on a
    /// non-nil host (e.g. `AppStatus.startStreaming`) proceed — nothing real
    /// is ever sent to it.
    var dashHost: String? { state == .connected ? bikeHost : nil }

    // MARK: - Private

    private var socket: DashSocket?
    private var inboundTask: Task<Void, Never>?
    private var heartbeatTask: Task<Void, Never>?
    /// The connect→handshake flow itself, so `disconnect()` can yank it
    /// out of the middle of a `for await` on the inbound stream. Without
    /// this, a stuck handshake (e.g. user forgot to join the dash Wi-Fi)
    /// runs the full `K1G.handshakeStepTimeout` with no way to abort.
    private var connectTask: Task<Void, Never>?
    private let seq = RollingSeq()
    private let log = Logger(subsystem: "eu.kolaczek.tripperdashpp", category: "BikeLink")

    // MARK: - Reconnect

    /// The running auto-reconnect retry loop, if any.
    private var reconnectTask: Task<Void, Never>?

    /// Set by a shortcut's connect, which a Wi-Fi automation fires at AP-up.
    var patientBootRace = false

    /// True while we should auto-reconnect on an unexpected drop. Armed
    /// when a connect succeeds; cleared by a user-initiated disconnect()
    /// so we never fight the user's explicit "stop".
    private var shouldAutoReconnect = false

    /// Absolute deadline for the CURRENT reconnect episode. Set in
    /// `handleLinkDropped`, renewed by `renewReconnectBudget`, and
    /// deliberately NOT reset by `wakeReconnect`,
    /// so toggling Wi-Fi can't extend the reconnect budget past the moment
    /// the link first dropped. Also kept across a reconnect that drops again
    /// within `K1G.stableLinkDuration` (see `dropEpisodeDeadline`).
    private var reconnectDeadline: Date?

    /// When the current link reached `.connected`; how long it lasted
    /// decides whether its drop carries the running reconnect budget over.
    private var connectedAt: Date?

    /// Wi-Fi presence monitor. A dropped Wi-Fi path is a faster, cleaner
    /// drop signal than waiting for a heartbeat `sendto` to error, and
    /// its return lets us retry the instant the rider walks back in range
    /// instead of waiting out the retry interval.
    private let pathMonitor = NWPathMonitor(requiredInterfaceType: .wifi)
    private var pathMonitorStarted = false
    private var lastWifiSatisfied = true
    @ObservationIgnored private var wifiDownSince: Date?
    @ObservationIgnored private var pathDownCheck: Task<Void, Never>?
    /// When the current drop episode started, for "Reconnected after …".
    @ObservationIgnored private var droppedAt: Date?

    /// True while `runConnectFlow` is actively executing (socket open,
    /// handshake in progress). Guards `wakeReconnect()` against tearing down
    /// and restarting the reconnect loop while an attempt is already live.
    /// Cancelling a flow does not stop it synchronously: the handshake's
    /// `for await packet in socket.inbound` ends on cancellation (the stream
    /// returns nil, it does not throw), and the flow still has to unwind
    /// through its catch and close its socket. Until then the abandoned
    /// flow's DashSocket stays alive on the same local port (:2002, allowed
    /// to coexist via SO_REUSEADDR + SO_REUSEPORT), racing a brand-new flow's socket for the
    /// dash's replies. A count, not a flag, so a stale flow unwinding late
    /// can't clear it while a newer flow is still live. Field-tested
    /// 8/2026 (bike switched off/on mid free-ride, Wi-Fi flapping while the
    /// dash's AP came back up): the reconnect attempt counter visibly reset
    /// mid-sequence — proof of a second overlapping loop — with rx=0
    /// handshake timeouts on both flows, while the dash itself reported
    /// "iPhone connected" (one of the racing flows DID complete a real
    /// pairing) and the app stayed stuck cycling through `.reconnecting`.
    private var connectFlowsInFlight = 0
    private var connectFlowInFlight: Bool { connectFlowsInFlight > 0 }

    // MARK: - Init

    /// Optional reference to the user's dash-display settings.
    /// Currently consulted only for `callStateEnabled` (see
    /// `sendCallState`). BikeLink is created
    /// at AppStatus init time (inline stored property), but the
    /// settings object is itself a property of AppStatus — so we can't
    /// reference it from BikeLink's inline initializer. AppStatus
    /// assigns this right after both are constructed. `nil` is
    /// tolerated by all read paths.
    var settings: DashNavSettings?

    /// Live phone-status source for the 1 Hz heartbeat (battery / charging
    /// / GPS-fix / cell-signal presence). A `@Sendable` async closure so
    /// the heartbeat `Task` can snapshot `DeviceTelemetry` on the main
    /// actor each tick. AppStatus assigns this right after construction,
    /// alongside `settings`. `nil` → the heartbeat falls back to its
    /// built-in OEM-safe placeholder provider, so the link still beats
    /// normally before wiring (or in tests).
    var telemetryProvider: (@Sendable () async -> PhoneTelemetry)?

    /// Called on the main actor for each decoded joystick / button event
    /// from the dash (after the wire ack has been sent). AppStatus wires
    /// this to map zoom, music (track skip, play/pause, volume), skipping
    /// the next stop and ending the ride. `nil` → events are still acked and
    /// logged, just not routed anywhere (e.g. before wiring, or in tests).
    var onButton: ((K1GPacket.DashButton) -> Void)?

    init() {
        let d = UserDefaults.standard
        self.bikeHost = d.string(forKey: Self.bikeHostKey) ?? K1G.bikeIPv4
        self.ssid = d.string(forKey: Self.ssidKey) ?? ""
        self.demoMode = d.bool(forKey: Self.demoModeKey)
    }

    // MARK: - API

    /// Begin the connect → handshake → connected transition. Returns
    /// immediately; observe `state` for progress.
    ///
    /// Allowed from `.idle` or `.error` — in the latter case we do a
    /// silent teardown first (same as `disconnect()` would do) so the
    /// retry is clean. From `.reconnecting` it wakes the retry loop, and
    /// from a pre-join `.connecting` (no connect task yet) it starts the
    /// flow. Rejected from any other in-progress or connected state
    /// because that's almost always a UI double-tap.
    func connect() {
        startPathMonitorIfNeeded()
        switch state {
        case .idle:
            break
        case .error:
            // Clean slate before retrying — same cleanup as disconnect(),
            // minus the user-facing "disconnected" log line.
            connectTask?.cancel(); connectTask = nil
            reconnectTask?.cancel(); reconnectTask = nil
            inboundTask?.cancel(); inboundTask = nil
            heartbeatTask?.cancel(); heartbeatTask = nil
            Task { [socket] in await socket?.cancel() }
            socket = nil
            aesKey = nil
            lastError = nil
            state = .idle
        case .reconnecting:
            // User tapped Connect while we're already auto-retrying —
            // honour it as "retry now" instead of rejecting it.
            wakeReconnect()
            return
        case .connecting where connectTask == nil:
            // Pre-join state set by `beginWifiJoin()` before the Wi-Fi
            // associate completes — no connect flow is running yet, so this
            // is the real start of the handshake, not a duplicate. Fall
            // through and begin the connect flow.
            break
        case .connecting, .handshaking, .connected:
            log.warning("connect() called while in state \(String(describing: self.state), privacy: .public)")
            return
        }
        // Demo mode: fake an established link. We skip the socket + RSA
        // handshake entirely, jump straight to `.connected`, and start NONE of
        // the real machinery (path monitor already armed above is harmless — it
        // never drives a demo link because we never arm `shouldAutoReconnect`).
        // Everything downstream keys off `state == .connected`; the send
        // helpers either check `demoMode` or no-op because there is no
        // socket, so the rest of the app runs its real pipeline against a
        // link that sends nothing.
        if demoMode {
            lastError = nil
            state = .connected
            // Deliberately do NOT set shouldAutoReconnect / heartbeat /
            // inbound loop — there is no socket to beat on or listen to.
            log.info("Demo mode: fake link connected (no socket, no handshake)")
            return
        }
        connectTask = Task { await self.runInitialConnect() }
    }

    /// Drive a FRESH (non-reconnect) connect attempt, silently retrying up to
    /// `K1G.bootRaceMaxAttempts` times (twice that for a shortcut's connect,
    /// see `patientBootRace`) if — and only if — the failure is the
    /// dash-still-booting race (`.bootRaceMissingReply`, covering BOTH
    /// `HandshakeError.noReplyAtAll` — step1 got zero reply packets at all —
    /// AND `.authNotReady` — step3 got no auth-OK despite the dash actively
    /// sending other traffic the whole time — AND step1's `.missingSegment`,
    /// see `runConnectFlow`). Any OTHER failure (bad reply,
    /// wrong Wi-Fi, cancellation) surfaces immediately as before — this is
    /// narrowly scoped to race conditions that are expected and self-
    /// resolving within a few seconds of the dash finishing its own boot.
    ///
    /// Field evidence (8/2026): connecting right as the dash's screen showed
    /// "iPhone connected" (Wi-Fi/AP layer ready) but its K1G control-plane
    /// task wasn't listening yet — step 1 got rx=0 and timed out after 5s.
    /// Previously that single failure dropped straight to `.error`, forcing
    /// the rider to notice and tap Connect again by hand. A second flavour
    /// surfaced later the same month: step1 succeeded (pubkey exchanged)
    /// but step3 timed out with rx=33 — the dash was chattering normally
    /// (status/telemetry broadcasts) while still finishing its OWN internal
    /// auth processing, so 07/01 never arrived in time. Same root cause
    /// (dash mid-boot), same fix (retry the whole handshake fresh).
    private func runInitialConnect() async {
        // A shortcut's connect starts at AP-up, about as long before the
        // dash answers as the normal retries last; give it twice the tries.
        let maxAttempts = K1G.bootRaceMaxAttempts * (patientBootRace ? 2 : 1)
        patientBootRace = false   // one connect only
        var attempt = 0
        while true {
            attempt += 1
            let result = await runConnectFlow(isReconnect: false)
            // Cancelled = superseded by disconnect() or a newer connect(),
            // which already own `state` and `connectTask`. Touching either
            // here would error-pill a cancelled attempt or nil the NEW flow's
            // task.
            guard !Task.isCancelled else { return }
            switch result {
            case .connected, .cancelled:
                connectTask = nil
                return
            case .otherFailure:
                connectTask = nil
                return
            case .bootRaceMissingReply(let msg):
                if attempt >= maxAttempts {
                    log.warning("Boot-race retries exhausted (\(attempt) attempts) — surfacing error")
                    lastError = msg
                    state = .error(msg)
                    connectTask = nil
                    return
                }
                log.info("Dash not answering yet (boot race, attempt \(attempt)/\(maxAttempts)) — retrying silently")
                try? await Task.sleep(nanoseconds: UInt64(K1G.bootRaceRetryInterval * 1_000_000_000))
                // `try?` swallows CancellationError from the sleep above, so
                // disconnect() cancelling this Task mid-pause would otherwise
                // be silently ignored and the loop would keep retrying after
                // the user backed out. Check explicitly and bail like the
                // `.cancelled` branch would.
                if Task.isCancelled {
                    log.info("Boot-race retry loop cancelled by user")
                    connectTask = nil
                    return
                }
                // Loop: state stays .connecting/.handshaking, no error flash.
            }
        }
    }

    /// Report a Wi-Fi join failure from the app layer (AppStatus.connect):
    /// the phone couldn't associate with the bike's AP, so there's no point
    /// starting the handshake. Surface it as a normal link error so the UI
    /// shows the reason and offers a retry.
    ///
    /// No-op unless still in the pre-join state `beginWifiJoin()` set: after a
    /// Cancel (`.idle`) or once a newer connect flow owns the link, a late
    /// join failure must not flip it to `.error`.
    func reportJoinFailure(_ message: String) {
        patientBootRace = false
        guard state == .connecting, connectTask == nil else {
            log.info("Wi-Fi join failure ignored — attempt no longer current (state=\(String(describing: self.state), privacy: .public))")
            return
        }
        log.error("Wi-Fi join failed: \(message, privacy: .public)")
        lastError = message
        state = .error(message)
    }

    /// Move the link into the "connecting" (Wi-Fi joining) state up front, so
    /// the UI shows "Connecting…" during the several-second AP join+verify
    /// BEFORE the socket/handshake begins. Without this the state stays
    /// `.idle` through the whole join and the button reads "Connect to…"
    /// until the join finally fails/succeeds — looking like nothing happened.
    func beginWifiJoin() {
        lastError = nil
        state = .connecting
        log.info("Wi-Fi join starting — state → connecting")
    }

    /// Tear everything down and return to `.idle`. Safe to call at any
    /// time — including mid-handshake, in which case it cancels the
    /// in-flight connect Task so the user isn't stuck staring at a
    /// "Connecting…" pill until the K1G timeout fires.
    func disconnect() {
        // User-initiated stop: clear the auto-reconnect intent FIRST so a
        // drop signal racing in right now can't re-arm the retry loop.
        log.info("BikeLink disconnected (auto-reconnect cleared)")
        patientBootRace = false
        pathDownCheck?.cancel(); pathDownCheck = nil
        shouldAutoReconnect = false
        reconnectDeadline = nil
        connectedAt = nil
        reconnectTask?.cancel(); reconnectTask = nil
        connectTask?.cancel(); connectTask = nil
        inboundTask?.cancel(); inboundTask = nil
        heartbeatTask?.cancel(); heartbeatTask = nil
        Task { [socket] in await socket?.cancel() }
        socket = nil
        aesKey = nil
        lastError = nil
        state = .idle
    }

    // MARK: - Nav projection lifecycle
    //
    // Public hooks for the streamer. Fire-and-forget on the link's seq
    // counter — failures just log; the streamer will start anyway and
    // the worst case is the dash stays on the home screen, which is
    // recoverable by toggling streaming off+on.

    /// Phone → bike: `0x007E` route card, announcing a destination BEFORE
    /// `sendNavStart()`'s START_NAV. See `K1GPacket.makeRouteCard`'s doc for
    /// why this exists — TL;DR: the dash refuses to allocate its
    /// nav-decoder surface without it, and `ActiveNavLoop` only reached
    /// for a route-shaped packet (`sendActiveNav`) while actually
    /// navigating, which silently starved free-ride of ANY destination
    /// announcement. Sends `K1G.routeCardBurstCount` copies with
    /// `K1G.routeCardBurstGap` between them, matching the reference
    /// implementation's captured cadence ("the real phone sends 4 copies
    /// over ~1.3s before nav-start" — `better-dash --route-card-pre-z2`
    /// help text). Call BEFORE `sendNavStart()`, not after — order matters
    /// the same way it does for nav-start vs. the RTP stream.
    func sendRouteCard(title: String, includeManeuverPlaceholders: Bool = true) async {
        guard !demoMode else { return }   // demo link has no socket — nothing to kick
        guard state == .connected, let s = socket else {
            // Silent no-op. `startStreaming` awaits this call assuming it
            // either sent the burst or is a clean no-op (demo mode) — a
            // guard failure here (state raced away from .connected between
            // the reconnect handler's check and this call, or the socket
            // was torn down concurrently) looks IDENTICAL to success from
            // the caller's side, and nothing is logged.
            return
        }
        do {
            for i in 0..<K1G.routeCardBurstCount {
                let pkt = K1GPacket.makeRouteCard(
                    title: title,
                    projectionOn: false,
                    seq: seq.consume(),
                    includeManeuverPlaceholders: includeManeuverPlaceholders
                )
                try await s.send(pkt)
                if i < K1G.routeCardBurstCount - 1 {
                    try? await Task.sleep(nanoseconds: UInt64(K1G.routeCardBurstGap * 1_000_000_000))
                }
            }
            log.info("Sent 0x007e route card x\(K1G.routeCardBurstCount, privacy: .public) (title=\(title, privacy: .public))")
        } catch {
            log.error("Route-card send failed: \(error.localizedDescription, privacy: .public)")
            // Logged to os.log only. A send failure here means the dash's
            // nav-decoder-surface gate never even got asked to open.
        }
    }

    /// Resend ONE `0x007E` route card as a keep-alive, with the
    /// projection-on flag SET (`0x55`) — unlike `sendRouteCard`'s pre-z2
    /// burst, which sends it clear (`0xAA`). Mirrors the reference
    /// implementation's split: `route_pkt` for the pre-z2 burst,
    /// `route_pkt_proj_on` for the keep-alive loop
    /// (`better-dash/dash_ui/bike_link.py` `_enter_nav_mode`).
    ///
    /// MUST be called at ~1 Hz for the WHOLE time the stream is live. The
    /// reference's `route_card_keepalive_loop` documents why, from a real
    /// packet capture: "Without this, the dash accepts the initial route
    /// card, allocates the nav decoder surface and starts consuming our
    /// RTP, but its 'destination still valid' watchdog fires after ~15-20s
    /// of no 007E refresh and tears the decoder back down → the user sees
    /// loading dots → timeout even though UDP/5000 was open the whole
    /// time." The real phone's cadence in `nav_open_ok.pcap` is ~1s
    /// (t=18.824, 19.830, 20.830, 21.850, 22.819, 23.860, 24.813).
    ///
    /// Sends the packet WITHOUT its HUD-bearing TLVs
    /// (`includeHudFields: false`) — see `K1GPacket.makeRouteCard`'s doc.
    /// The captured template carries a placeholder maneuver glyph and a
    /// placeholder ETA ("0303"), which at 1 Hz painted a bogus turn arrow
    /// and "ETA 03:03" onto the dash during free-ride (field report,
    /// 8/2026), and during real navigation would have fought
    /// `sendActiveNav`'s genuine values at the same rate. The watchdog only
    /// needs to see a route card; it does not need the HUD fields.
    func sendRouteCardKeepalive(title: String) async {
        guard !demoMode else { return }   // demo link has no socket
        guard state == .connected, let s = socket else {
            // This is the 1 Hz watchdog refresh — if THIS silently no-ops
            // while the rest of the app still thinks it's streaming, the
            // dash's "destination still valid" timer runs out with nobody
            // aware it was ever unfed. Nothing is logged here.
            return
        }
        let pkt = K1GPacket.makeRouteCard(
            title: title,
            projectionOn: true,
            seq: seq.consume(),
            includeHudFields: false
        )
        try? await s.send(pkt)
    }

    /// Kick the dash into nav projection mode. Call BEFORE starting the
    /// RTP stream. No-op if not connected.
    ///
    /// Sequence mirrors better-dash `send_nav_mode_kick`:
    /// `START_NAV` (begin nav projection) → `NAV_CTX` (enter nav context) →
    /// `EMPTY_LISTS` (favourite lists are empty).
    ///
    /// NOTE on EMPTY_LISTS: the reference sends all THREE of these together
    /// (`for hex_str in (Q3C_Z2_START_NAV, Q3C_Q_NAV_CTX,
    /// Q3C_R_EMPTY_LISTS)`), and its fuller `_enter_nav_mode` path sends
    /// NAV_CTX + EMPTY_LISTS as a pair too. We were only sending z2 + q, silently
    /// dropping EMPTY_LISTS since this function was written. Added while
    /// auditing the whole nav-entry sequence against the reference
    /// (8/2026) after the route-card discovery. "Lists are empty" is
    /// permanently true for this app (it never syncs its favourites to the
    /// dash), so there is no case where omitting it is correct.
    func sendNavStart() async {
        guard !demoMode else { return }   // demo link has no socket — nothing to kick
        guard state == .connected, let s = socket else {
            return
        }
        let z2 = K1GPacket.makeStartNav(seq: seq.consume())
        let q  = K1GPacket.makeNavContext(seq: seq.consume())
        let r  = K1GPacket.makeEmptyLists(seq: seq.consume())
        do {
            try await s.send(z2)
            try await s.send(q)
            try await s.send(r)
            log.info("Sent nav-mode kick (START_NAV + NAV_CTX + EMPTY_LISTS)")
        } catch {
            log.error("Nav-mode kick failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// Latch the "projection video is live" flag. Call right after the
    /// RTP UDP connection is .ready and the first H.264 frame is on the
    /// way. No-op if not connected.
    func sendProjectionOn() async {
        guard !demoMode else { return }   // demo: no socket, nothing to latch
        guard state == .connected, let s = socket else { return }
        let w = K1GPacket.makeProjectionOn(seq: seq.consume())
        do {
            try await s.send(w)
            log.info("Sent projection-on latch (PROJ_ON)")
        } catch {
            log.error("Projection-on send failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// Announce that a new H.264 frame was just pushed to UDP/5000. Call
    /// from the RTP streamer's per-frame callback. No-op if not connected.
    func sendProjectionFrame() async {
        guard state == .connected, let s = socket else { return }
        let g = K1GPacket.makeProjectionFrame(seq: seq.consume())
        try? await s.send(g)
    }

    /// Handle one decoded button event from the inbound loop: echo the
    /// wire ack (fire-and-forget) so the firmware keeps sending events,
    /// then route the recognised button to `onButton`. Unrecognised codes
    /// are still acked (the dash asked for it) but not routed.
    private func handleButton(code: UInt8) {
        // Ack every code the dash sends, recognised or not — the ack is
        // what keeps the event stream flowing on picky firmwares.
        if let s = socket {
            let ack = K1GPacket.makeButtonAck(code: code, seq: seq.consume())
            #if DEBUG
            self.log.info("BTN pipeline: code=0x\(String(format: "%02X", code), privacy: .public) → sending ack \(ack.prefix(16).hexString, privacy: .public)")
            #endif
            Task { try? await s.send(ack) }
        } else {
            #if DEBUG
            self.log.info("BTN pipeline: code=0x\(String(format: "%02X", code), privacy: .public) but socket==nil → NO ack sent")
            #endif
        }
        guard let button = K1GPacket.DashButton(code: code) else {
            log.info("RX button code 0x\(String(format: "%02X", code), privacy: .public) NOT mapped to a DashButton — acked only, no action")
            return
        }
        #if DEBUG
        self.log.info("BTN pipeline: code=0x\(String(format: "%02X", code), privacy: .public) → \(String(describing: button), privacy: .public) → routing to onButton (hooked=\(self.onButton != nil, privacy: .public))")
        #endif
        onButton?(button)
    }

    /// Tear down the nav projection. Call BEFORE stopping the RTP stream.
    /// No-op if not connected.
    ///
    /// Sequence (as in better-dash):
    /// `PROJ_STOP` (stop-frames) → `PROJ_OFF` (projection off).
    func sendNavStop() async {
        guard !demoMode else { return }   // demo: no socket, nothing to tear down
        guard state == .connected, let s = socket else { return }
        let h = K1GPacket.makeProjectionStop(seq: seq.consume())
        let x = K1GPacket.makeProjectionOff(seq: seq.consume())
        do {
            try await s.send(h)
            try await s.send(x)
            log.info("Sent nav-stop (PROJ_STOP + PROJ_OFF)")
        } catch {
            log.error("Nav-stop send failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// Push one active-navigation packet to the dash. Called ~1 Hz from
    /// `ActiveNavLoop` while the rider is following a route, and in a free
    /// ride by `sendFreeRideCircle`. Bundles
    /// maneuver code + distance + ETA + remaining time + road name into
    /// a single K1G envelope so the dash bubble updates atomically.
    ///
    /// All args are pre-encoded wire values (let the loop do the
    /// unit-system / decimal-separator math). No-op if not connected.
    func sendActiveNav(
        primaryManeuver: UInt8,
        primaryDistanceMeters: UInt16,
        primaryUnit: UInt8,
        secondaryManeuver: UInt8? = nil,
        secondaryDistanceMeters: UInt16? = nil,
        secondaryUnit: UInt8? = nil,
        totalDistanceMeters: UInt16,
        totalDistanceUnit: UInt8,
        useCommaDecimal: Bool,
        decimalFmtOn: Bool,
        roadName: String?,
        eta: Date?,
        is24Hour: Bool,
        remainingSeconds: TimeInterval?
    ) async {
        guard !demoMode else { return }   // demo: bubble is mirrored on-screen, not sent
        guard state == .connected, let s = socket else { return }
        let pkt = K1GPacket.makeActiveNav(
            seq: seq.consume(),
            primaryManeuver: primaryManeuver,
            primaryDistanceMeters: primaryDistanceMeters,
            primaryUnit: primaryUnit,
            secondaryManeuver: secondaryManeuver,
            secondaryDistanceMeters: secondaryDistanceMeters,
            secondaryUnit: secondaryUnit,
            totalDistanceMeters: totalDistanceMeters,
            totalDistanceUnit: totalDistanceUnit,
            useCommaDecimal: useCommaDecimal,
            projectionOn: true,
            decimalFmtOn: decimalFmtOn,
            roadName: roadName,
            eta: eta,
            is24Hour: is24Hour,
            remainingSeconds: remainingSeconds
        )
        try? await s.send(pkt)
    }

    /// Free ride, ~1 Hz: the rider's choice of number in the dash's turn
    /// circle (`DashNavSettings.freeRideCircle`). The dash passes the map's
    /// joystick codes (zoom) on only while it shows that circle, whatever is
    /// in it (#358: tried on a dash; none with the glyph hidden, all with it
    /// shown). No ETA: there is none to show.
    func sendFreeRideCircle(ridden: Double, altitude: Double?, settings: DashNavSettings) async {
        guard let c = settings.freeRideCircleContent(ridden: ridden, altitude: altitude) else { return }
        await sendActiveNav(
            primaryManeuver: c.glyph, primaryDistanceMeters: c.value, primaryUnit: c.unit,
            totalDistanceMeters: c.value, totalDistanceUnit: c.unit,
            useCommaDecimal: settings.useCommaDecimal, decimalFmtOn: true,
            roadName: c.text, eta: nil, is24Hour: settings.is24Hour, remainingSeconds: nil
        )
    }

    // MARK: - Call-state notification
    //
    // Push the phone's current call state to the dash so it shows the OEM
    // incoming-call card (see the
    // `call-notification-wire-protocol.md` skill reference). Driven by
    // `CallStateObserver` off `CXCallObserver`. Like the nav hooks, this is
    // fire-and-forget on the link's seq counter and a no-op when not
    // connected — a missed call card is cosmetic and must never disrupt the
    // ride or the nav stream.

    /// The last call state we pushed, so we can suppress duplicate sends
    /// (CallKit can fire several `callChanged` events for one logical
    /// transition). `nil` until the first push.
    private var lastCallState: K1GPacket.CallState?

    /// Send a call-state change to the dash as the OEM 2-packet burst
    /// (`05 21 <state>` then the `05 4D 32` commit).
    /// De-duplicates against the previously-sent state. No-op if not
    /// connected (we simply drop the card — it'll re-sync on the next
    /// distinct state once the link is back).
    ///
    /// Honours the user's `callStateEnabled` preference: when the card is
    /// switched off we never light a NEW card, but a `.none` (clear) is
    /// always allowed through, so toggling the setting off mid-call wipes a
    /// card that's lit right now instead of leaving it stuck on the dash.
    ///
    /// Guard order matters: we check `.connected` BEFORE updating
    /// `lastCallState`, so a state that arrives while disconnected is not
    /// recorded as "sent". `lastCallState` is reset on every (re)connect
    /// (`runConnectFlow`) so a fresh link always re-pushes the live state.
    func sendCallState(_ state: K1GPacket.CallState) async {
        // Respect the user toggle — but always let a `.none` clear through
        // so disabling the feature (or ending a call) can zero a live card.
        if state != .none {
            guard settings?.callStateEnabled ?? true else { return }
        }
        guard self.state == .connected, let s = socket else { return }
        guard state != lastCallState else { return }
        lastCallState = state
        let pkt    = K1GPacket.makeCallState(state, seq: seq.consume())
        let commit = K1GPacket.makeCallStateCommit(seq: seq.consume())
        do {
            try await s.send(pkt)
            try await s.send(commit)
            log.info("Sent call-state \(String(describing: state), privacy: .public) (05 21 + 05 4D commit)")
        } catch {
            log.error("Call-state send failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// What the dash was last told about the Music app; `nil` = no music
    /// source, which is what the connect burst's `05 17 AA` sets — hence the
    /// reset to `nil` on every (re)connect in `runConnectFlow`.
    private var lastMusic: K1GPacket.NowPlaying?
    /// A send failed, so what the dash shows is unknown: the next call
    /// re-sends the full state, "no source" included (`nil` alone can't say
    /// that, it means the dash already shows no source).
    private var musicUnknown = false

    /// Push the Music app's now-playing state to the dash's now-playing
    /// screen (see `K1GPacket.makeMusicUpdate`). Sends only what changed
    /// since the last push; no-op when not connected. Called from Music app
    /// notifications and once per heartbeat tick as the fallback check.
    /// `lastMusic` is updated before the awaits so an overlapping call
    /// can't send the same change twice.
    func sendMusic(_ now: K1GPacket.NowPlaying?) async {
        guard state == .connected, let s = socket else { return }
        let pkts: [Data]
        if musicUnknown && now == nil {
            pkts = [K1GPacket.makeMusicFlag(sub: 0x17, false, seq: seq.consume())]
        } else {
            pkts = K1GPacket.makeMusicUpdate(now, last: musicUnknown ? nil : lastMusic, seq: seq)
        }
        guard !pkts.isEmpty else { return }
        lastMusic = now
        musicUnknown = false
        do {
            for p in pkts { try await s.send(p) }
            log.info("Sent now-playing (\(pkts.count) packets, playing=\(now?.playing ?? false, privacy: .public), source=\(now != nil, privacy: .public))")
        } catch {
            log.error("Now-playing send failed: \(error.localizedDescription, privacy: .public)")
            // Not delivered (e.g. a Wi-Fi blip on a kept link): the next
            // heartbeat tick re-sends the full state (also right when two
            // sends overlapped).
            musicUnknown = true
        }
    }

    /// Outcome of one `runConnectFlow` attempt, distinguishing a failure
    /// where the dash likely just hasn't finished booting yet from any other
    /// failure. See `runInitialConnect`'s doc for why this distinction
    /// matters.
    private enum ConnectAttemptResult {
        case connected
        case cancelled
        /// Step 1 (waiting for the dash's RSA modulus+exponent reply) got
        /// NO usable reply at all before the timeout. On a FRESH (non-
        /// reconnect) connect this is the classic dash-still-booting race:
        /// the phone associates to the AP and the phone-side K1G socket
        /// opens well before the dash's own K1G control-plane task is alive
        /// to answer the handshake — meanwhile the dash's Wi-Fi/AP layer
        /// (a lower level, independent of K1G readiness) already reports
        /// "iPhone connected" on its screen. Retryable without surfacing an
        /// error to the rider. Also used for `HandshakeError.authNotReady`
        /// and `.missingSegment` (see `runConnectFlow`'s `isBootRace`).
        case bootRaceMissingReply(String)
        case otherFailure(String)
    }

    @discardableResult
    private func runConnectFlow(isReconnect: Bool = false) async -> ConnectAttemptResult {
        // Mark this attempt as live for the whole call, including every exit
        // path (return / throw) below. See connectFlowInFlight's doc: this is
        // what lets wakeReconnect() refuse to overlap a second attempt on top
        // of one that's still mid-handshake.
        connectFlowsInFlight += 1
        defer { connectFlowsInFlight -= 1 }
        let t0 = Date()
        func ms() -> Int { Int(Date().timeIntervalSince(t0) * 1000) }
        // This attempt's own socket. The catches close THIS one, never
        // whatever `self.socket` holds by then — a newer flow may own it.
        var flowSocket: DashSocket?
        do {
            // On a fresh connect we own the `.connecting` → `.handshaking`
            // progression. During a reconnect the retry loop has already
            // set `.reconnecting` and we keep it until we either reach
            // `.connected` or give up — so the UI shows one steady
            // "Reconnecting…" instead of flickering through the sub-states.
            if !isReconnect { state = .connecting }
            // Reset the rolling K1G sequence for this connect episode. The
            // better-dash authority builds a fresh RollingSeq per connection;
            // we keep one long-lived counter on BikeLink, so we reset it here
            // to honour the same "new connection starts the handshake from a
            // fresh sequence" contract. Without this, a reconnect after the
            // bike is power-cycled replays a stale mid-ride seq and the
            // freshly-rebooted dash drops our initial burst — the link never
            // re-establishes and we time out after the reconnect budget.
            seq.reset()
            // Forget the last call state we pushed so a fresh link re-syncs
            // the live state (the dash reboots its own call card on a new
            // session; replaying our last in-memory state would otherwise be
            // suppressed by the de-dup guard in `sendCallState`).
            lastCallState = nil
            // Same for the now-playing card: the burst's `05 17 AA` resets
            // the dash to "no music source", so re-push from scratch.
            lastMusic = nil
            musicUnknown = false
            // Preflight: verify we're actually associated with the bike's AP
            // BEFORE opening the socket and firing the handshake burst.
            // Without this, a "connect" attempted away from the bike (Wi-Fi
            // joined to some OTHER network, or NEHotspotConfiguration.apply
            // having merely *saved* the config without truly associating) sails
            // into the handshake and hangs — the dash never answers, rx stays
            // 0, and the UI spins on "Handshaking…" until the whole budget
            // elapses. Checking the live SSID up front turns that silent hang
            // into an immediate, honest error.
            if !isReconnect {
                // Only abort if we can positively confirm we're on a
                // DIFFERENT network. `NEHotspotNetwork.fetchCurrent` frequently
                // returns nil even while genuinely associated (Location cache
                // lag right after a join, precise-location quirks), so nil must
                // mean "SSID unknown" — NOT "not on Wi-Fi". Treating nil as a
                // failure false-negatived real bikes: WiFiJoiner reported
                // "Already associated" yet the preflight read nil and aborted
                // before the handshake ever ran. When the SSID is unreadable we
                // proceed and let the handshake's rx=0 timeout catch a network
                // that's genuinely dead.
                let liveSSID = await Self.currentWifiSSID()
                if let liveSSID, liveSSID != ssid {
                    log.error("[\(ms(), privacy: .public)ms] Preflight failed: expected SSID \"\(self.ssid, privacy: .public)\" but on \"\(liveSSID, privacy: .public)\"")
                    throw HandshakeError.notOnDashNetwork(expected: ssid, actual: liveSSID)
                }
            }
            // Wait for the Wi-Fi path to become usable before opening the
            // socket. Association (WiFiJoiner's "Already associated") only means
            // the link-layer is up — DHCP can still be in flight for another
            // 1-3s, so the phone may not yet have an IPv4 lease / default route
            // on en0. Firing the handshake burst into a not-yet-ready interface
            // means the datagrams go nowhere, the dash never answers, and we eat
            // the full rx=0 handshake timeout for no reason. Blocking briefly on
            // a dash-subnet IPv4 check closes that gap. Best-effort: if the wait
            // times out we proceed anyway and let the handshake timeout be the
            // backstop.
            //
            // ALSO run this on reconnect, not just a fresh connect. Field
            // evidence (8/2026): a `wifi-path-down` drop → reconnect while
            // mid-ride hit the EXACT same rx=0-forever pattern this wait was
            // built to fix, but every reconnect attempt skipped it on the
            // (wrong, for THIS trigger) assumption that "the path is already
            // up" on reconnect. A `wifi-path-down` drop means the radio itself
            // flapped — en0 has to re-associate AND re-acquire its DHCP lease
            // on the way back, same as a cold join, yet the dash's screen
            // already shows "iPhone connected" (AP/L2 layer) well before that
            // finishes, so there's no on-screen signal telling the rider
            // anything is still wrong. Without this wait the reconnect loop
            // burned its whole reconnect budget re-sending the burst into a dead
            // interface every 5s, always rx=0, never recovering on its own.
            isWaitingForWifi = true
            await waitForWifiReady(startedAt: t0)
            isWaitingForWifi = false
            try Task.checkCancellation()
            // NOTE: no AP re-join here, deliberately. An earlier revision
            // called `WiFiJoiner.ensureJoined()` from this point when the
            // interface check failed, which did fix the "reconnect never
            // recovers" bug — but `NEHotspotConfigurationManager.apply` can
            // raise a system "Do you want to join the Wi-Fi network …?"
            // dialog, and rate-limiting it was not enough: the rider's actual
            // scenario is walking up to the bike at a petrol station,
            // starting it and riding off WITHOUT taking the phone out of
            // their pocket, so nobody is ever there to tap "Join". A dialog
            // nobody can answer is worse than no dialog.
            //
            // We rely on iOS auto-join instead, which is sound because the
            // network is already persisted: `WiFiJoiner.register` runs when
            // the rider adds the bike and applies the configuration with
            // `joinOnce = false` precisely so iOS knows the AP and
            // re-associates on its own whenever the bike powers up in range.
            // The reconnect loop's job is therefore to WAIT for that to
            // happen, not to force it — `waitForWifiReady` above polls for a
            // dash-subnet address, and the retry loop keeps re-entering this
            // flow for the full reconnect budget, so a late auto-join is
            // picked up as soon as it lands.
            //
            // Reconnect only: with no dash-subnet address there is no route to
            // 192.168.1.1 over Wi-Fi (bike off / out of range), and the unpinned
            // socket would send the burst over cellular instead. That rx=0
            // then counted as a silent dash and tripped `dashUnresponsive`
            // ("try the ignition") for a bike that is simply off. Skip the
            // attempt as a non-silent failure. A fresh connect still proceeds
            // (the probe can lag right after a join).
            if isReconnect, bikeHost == K1G.bikeIPv4, !Self.wifiHasDashSubnetIPv4() {
                log.notice("[\(ms(), privacy: .public)ms] No dash-subnet IPv4 — skipping attempt, waiting for iOS auto-join (no dialog)")
                return .otherFailure("No dash Wi-Fi")
            }
            log.info("[\(ms(), privacy: .public)ms] Opening UDP socket to \(self.bikeHost, privacy: .public):\(K1G.txPort) (local-bind :\(K1G.rxPort)) on Wi-Fi (reconnect=\(isReconnect, privacy: .public))")
            let s = DashSocket(host: bikeHost, port: K1G.txPort, localPort: K1G.rxPort)
            flowSocket = s
            try await s.start()
            try Task.checkCancellation()
            self.socket = s
            log.info("[\(ms(), privacy: .public)ms] DashSocket ready, entering handshake")

            if !isReconnect { state = .handshaking }
            let outcome = try await runHandshake(socket: s, startedAt: t0)
            try Task.checkCancellation()
            self.aesKey = outcome.aesKey

            state = .connected
            connectedAt = Date()
            // Arm auto-reconnect for any FUTURE unexpected drop now that we
            // have a real established link.
            shouldAutoReconnect = true
            // A fresh connect always gets a full budget. A reconnect keeps
            // the episode's deadline so a quick re-drop can carry it over.
            if !isReconnect { reconnectDeadline = nil }
            log.info("[\(ms(), privacy: .public)ms] BikeLink connected (ssid=\(self.ssid, privacy: .public))")
            startInboundLoop(socket: s)
            startHeartbeat(socket: s)
            return .connected

        } catch is CancellationError {
            // disconnect() yanked us. State + cleanup already handled
            // there; just log and exit silently — no error pill.
            log.info("Connect flow cancelled by user")
            isWaitingForWifi = false
            await flowSocket?.cancel()
            if self.socket === flowSocket { self.socket = nil }
            return .cancelled
        } catch {
            let msg = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            await flowSocket?.cancel()
            // Cancellation ends the handshake's `for await` (AsyncStream
            // returns nil) instead of throwing CancellationError, so a
            // cancelled flow lands HERE with a "stream ended" error.
            // disconnect()/connect() already own state, lastError and the
            // socket, and may have started a newer flow — touch nothing.
            if Task.isCancelled {
                log.info("Connect flow cancelled (unwound via \(msg, privacy: .public))")
                if self.socket === flowSocket { self.socket = nil }
                return .cancelled
            }
            log.error("Connect flow failed: \(msg, privacy: .public)")
            isWaitingForWifi = false
            if self.socket === flowSocket { self.socket = nil }
            self.lastError = msg
            let isBootRace = (error as? HandshakeError).map {
                switch $0 {
                case .noReplyAtAll, .authNotReady: return true
                // `missingSegment` during step 1 (dash sent SOME traffic —
                // its own boot-time housekeeping segments, e.g. the field
                // log's 0C/03, 0C/05, 0C/06 — but not modulus+exponent
                // yet) is the SAME "K1G control-plane task still catching
                // up" race as `noReplyAtAll`/`authNotReady`, just with a
                // couple of stray packets landing first. Treating it as a
                // plain failure denied it the fast boot-race retry
                // interval on reconnect and the silent-retry treatment on
                // a fresh connect. Field log (8/2026): a reconnect's 2nd
                // attempt got exactly this (dash chattering `0C/xx`
                // housekeeping while the K1G handshake task wasn't ready)
                // and paid the full 5.0s `reconnectInterval` instead of
                // the 2.0s `bootRaceRetryInterval` — one contributor to a
                // reconnect during active navigation taking 50s and 5
                // attempts while the dash's own screen already showed
                // "iPhone connected" (AP/L2 layer, independent of K1G
                // readiness) the whole time.
                case .missingSegment: return true
                default: return false
                }
            } ?? false
            if isReconnect {
                // Stay in `.reconnecting`; the retry loop sleeps + tries
                // again (until it hits the reconnect deadline). Still tag
                // `bootRaceMissingReply` here too (not just on a fresh
                // connect) so the retry loop can use the SAME short
                // `bootRaceRetryInterval` for this specific failure shape
                // instead of the full `reconnectInterval` — see
                // `startReconnectLoop`'s doc for the field evidence this
                // fixes (rider reconnect during free-ride timed out on the
                // dash's own screen while the phone was still slow-
                // cycling through 5s handshake-timeout + 5s sleep pairs).
                return isBootRace ? .bootRaceMissingReply(msg) : .otherFailure(msg)
            } else if isBootRace {
                // Leave `state` as `.connecting`/`.handshaking` — the caller
                // (`runInitialConnect`) silently retries a few times before
                // ever surfacing an error pill. Setting `.error` here would
                // flash it on screen for the ~2s gap between attempts.
                return .bootRaceMissingReply(msg)
            } else {
                self.state = .error(msg)
                return .otherFailure(msg)
            }
        }
    }

    // MARK: - Reconnect machinery

    /// An established link went away unexpectedly (the heartbeat loop ended on
    /// a send error or RX silence, the Wi-Fi path stayed down, the RTP stream
    /// failed, or a shortcut found the dash silent). Tear down the dead socket + loops but
    /// NOT the reconnect intent, then start the retry loop. Idempotent:
    /// a second drop signal while already `.reconnecting` is ignored.
    /// `quietFor`: how long the dash had already been silent, so the drop is
    /// dated from its last answer (a resumed app notices it seconds late).
    private func handleLinkDropped(reason: String, quietFor: TimeInterval = 0) {
        guard shouldAutoReconnect else { return }
        guard state == .connected else {
            // Already reconnecting (or not in a droppable state) — ignore.
            return
        }
        let up = connectedAt.map { Int(Date().timeIntervalSince($0)) } ?? -1
        log.warning("Link dropped (\(reason, privacy: .public)) after \(up, privacy: .public) s up — starting auto-reconnect")
        pathDownCheck?.cancel(); pathDownCheck = nil
        droppedAt = Date().addingTimeInterval(-quietFor)
        inboundTask?.cancel(); inboundTask = nil
        heartbeatTask?.cancel(); heartbeatTask = nil
        Task { [socket] in await socket?.cancel() }
        socket = nil
        aesKey = nil
        state = .reconnecting
        // Fresh drop episode — don't inherit a stale silent-attempt run from
        // an earlier one, or the UI could claim the dash is wedged on this
        // episode's very first attempt.
        consecutiveSilentAttempts = 0
        // Absolute reconnect budget from the moment we dropped — survives
        // `wakeReconnect` so repeated Wi-Fi toggles can't extend it, and a
        // short-lived reconnect so a connect → drop cycle can't either.
        let now = Date()
        let deadline = Self.dropEpisodeDeadline(
            now: now, connectedAt: connectedAt, carriedDeadline: reconnectDeadline)
        if deadline == reconnectDeadline {
            log.notice("Link was up < \(K1G.stableLinkDuration, privacy: .public)s — carrying the reconnect budget over")
        }
        reconnectDeadline = deadline
        connectedAt = nil
        startReconnectLoop()
    }

    /// Deadline for the reconnect episode a drop at `now` starts: the
    /// `carriedDeadline` if the link that just dropped was up for less than
    /// `K1G.stableLinkDuration`, otherwise a fresh `reconnectMaxDuration`.
    /// Without the carry-over, a dash that handshakes and then stops ACKing
    /// reset the budget on every cycle and reconnected forever.
    nonisolated static func dropEpisodeDeadline(
        now: Date, connectedAt: Date?, carriedDeadline: Date?
    ) -> Date {
        if let carriedDeadline, let connectedAt,
           now.timeIntervalSince(connectedAt) < K1G.stableLinkDuration {
            return carriedDeadline
        }
        return now.addingTimeInterval(K1G.reconnectMaxDuration)
    }

    /// Retry `runConnectFlow(isReconnect:)` every `reconnectInterval`
    /// until it succeeds, the user cancels, or the reconnect deadline passes.
    /// A `bootRaceMissingReply` result (dash's K1G task not answering
    /// yet — same failure shape `runInitialConnect` silently fast-retries
    /// on a fresh connect) uses the shorter `bootRaceRetryInterval`
    /// instead of the full `reconnectInterval`. Field evidence (8/2026):
    /// a `wifi-path-down` drop mid-free-ride needed 2-3 reconnect attempts
    /// to succeed, EVERY one of them rx=0 (classic boot-race — the radio
    /// itself has to re-associate + the dash's K1G task has to notice and
    /// come back up, same as a cold connect), but each attempt was paying
    /// the full 5.0s handshake timeout PLUS the full 5.0s reconnectInterval
    /// sleep — 20-35s total before the phone recovered, well past the
    /// dash's own connection-timeout screen. Using the 2.0s
    /// bootRaceRetryInterval for this specific shape (unrelated to
    /// giving up early: the reconnect deadline check above still applies
    /// every iteration) cuts that gap roughly in half without touching
    /// the failure-classification logic itself.
    private func startReconnectLoop() {
        reconnectTask?.cancel()
        reconnectTask = Task { [weak self] in
            guard let self else { return }
            var attempt = 0
            while !Task.isCancelled, self.shouldAutoReconnect {
                // reconnect-budget hard cap. Give up → `.error`
                // so the bottom bar offers Connect again instead of
                // spinning forever and draining the battery.
                if let deadline = self.reconnectDeadline, Date() >= deadline {
                    self.log.warning("Reconnect gave up after \(K1G.reconnectMaxDuration, privacy: .public)s")
                    self.shouldAutoReconnect = false
                    self.reconnectGaveUp = true
                    self.reconnectDeadline = nil
                    // Derive the user-facing text from the constant rather
                    // than hardcoding a duration: it read "after 10 min" and
                    // silently became a lie when the budget was raised.
                    let mins = Int(K1G.reconnectMaxDuration / 60)
                    self.lastError = "Reconnect timed out after \(mins) min"
                    self.state = .error("Reconnect timed out after \(mins) min")
                    return
                }
                attempt += 1
                self.log.info("Reconnect attempt #\(attempt)")
                let result = await self.runConnectFlow(isReconnect: true)
                let retryDelay: TimeInterval
                switch result {
                case .connected:
                    let took = self.droppedAt.map { Int(Date().timeIntervalSince($0)) } ?? -1
                    self.log.info("Reconnected after \(attempt) attempt(s), \(took, privacy: .public) s after the dash went quiet")
                    self.consecutiveSilentAttempts = 0
                    return
                case .bootRaceMissingReply:
                    // Datagrams left the phone; the dash never replied. On a
                    // fresh ignition this is just the dash still booting, so
                    // only a sustained run of these means it is wedged — see
                    // `dashUnresponsive`.
                    self.consecutiveSilentAttempts += 1
                    retryDelay = K1G.bootRaceRetryInterval
                case .cancelled, .otherFailure:
                    // A different failure shape (sendto refused, cancelled,
                    // handshake error): whatever we were seeing before, this
                    // is not the wedged-dash pattern any more.
                    self.consecutiveSilentAttempts = 0
                    retryDelay = K1G.reconnectInterval
                }
                try? await Task.sleep(nanoseconds: UInt64(retryDelay * 1_000_000_000))
            }
        }
    }

    /// Seconds since the link last dropped (wall clock, so it counts while
    /// the app is suspended), nil before any drop.
    var secondsSinceDrop: TimeInterval? { droppedAt.map { Date().timeIntervalSince($0) } }

    /// Seconds since the dash last answered, nil with no socket (demo).
    func secondsSinceDashAnswered() async -> TimeInterval? {
        guard let socket else { return nil }
        return await socket.secondsSinceLastRx()
    }

    /// A ride asked for while the reconnect loop slept (bike off, app
    /// suspended): a fresh budget, so the next attempt doesn't give up on
    /// a deadline that ran out meanwhile. Then `connect()` retries now.
    /// Also about once a minute while the bike rides on without the dash
    /// (`AppStatus.keepReconnectingWhileRiding`).
    func renewReconnectBudget() {
        guard state == .reconnecting else { return }
        reconnectDeadline = Date().addingTimeInterval(K1G.reconnectMaxDuration)
        log.info("Reconnect budget renewed — \(Int(K1G.reconnectMaxDuration), privacy: .public) s from now")
    }

    /// A `.connected` link the dash stopped answering (the app was suspended
    /// and the bike rebooted meanwhile): reconnect now instead of after the
    /// heartbeat's silence check.
    func dropSilentLink() async {
        guard state == .connected, shouldAutoReconnect,
              let quiet = await secondsSinceDashAnswered() else { return }
        handleLinkDropped(reason: "silent-at-shortcut", quietFor: quiet)
    }

    /// Short-circuit the retry interval — restart the loop immediately so
    /// we attempt a connection right now (e.g. the rider walked back into
    /// Wi-Fi range, or tapped Connect). Preserves the existing
    /// `reconnectDeadline`, so the reconnect budget is not extended.
    ///
    /// Guarded on `!connectFlowInFlight`: cancelling `reconnectTask` here does
    /// NOT stop an attempt that's already inside `runConnectFlow` at once —
    /// its receive loop only ends on cancellation, and the flow still has to
    /// unwind and close its socket — so restarting the loop while one is
    /// live would open a SECOND DashSocket on the same port and race the
    /// abandoned one for the dash's replies, corrupting both (field-tested
    /// 8/2026: visible attempt-counter reset + rx=0 timeouts on both flows
    /// while the dash itself reported "iPhone connected"). If a wake signal arrives mid-attempt we
    /// just let that attempt run to completion; the path-monitor / Connect-tap
    /// triggers that call this are best-effort nudges, not a queue.
    func wakeReconnect() {
        guard state == .reconnecting, shouldAutoReconnect else { return }
        guard !connectFlowInFlight else {
            log.info("Reconnect wake skipped — an attempt is already in flight")
            return
        }
        log.info("Reconnect woken (retry now)")
        startReconnectLoop()
    }

    /// Wait (best-effort, bounded) for the Wi-Fi interface to become usable
    /// after association — i.e. DHCP has handed us an IPv4 lease on en0 in the
    /// dash's subnet — before we open the socket and fire the handshake. The
    /// dash AP is a fixed `192.168.1.x` network, so "usable" means en0 has a
    /// `192.168.1.*` address (not just any Wi-Fi address, and not a stale
    /// cellular/other-network one). Polls every 250 ms up to ~5 s. Returns as
    /// soon as the interface is ready; on timeout it returns anyway and lets the
    /// handshake's rx=0 timeout be the real backstop — we never want to block a
    /// genuine connect just because the address probe was unlucky.
    private func waitForWifiReady(startedAt t0: Date) async {
        func ms() -> Int { Int(Date().timeIntervalSince(t0) * 1000) }
        let maxTries = 20          // 20 × 250 ms ≈ 5 s
        for attempt in 0..<maxTries {
            if Self.wifiHasDashSubnetIPv4() {
                if attempt > 0 {
                    log.info("[\(ms(), privacy: .public)ms] Wi-Fi ready after \(attempt * 250, privacy: .public)ms wait (en0 has dash-subnet IPv4)")
                }
                return
            }
            try? await Task.sleep(nanoseconds: 250_000_000)
        }
        log.notice("[\(ms(), privacy: .public)ms] Wi-Fi not confirmed ready after \(self.maxWifiWaitMs, privacy: .public)ms — proceeding, handshake timeout is the backstop")
    }

    private let maxWifiWaitMs = 5000

    /// True when the Wi-Fi interface (en0) currently has an IPv4 address in the
    /// dash's `192.168.1.0/24` subnet — the positive signal that DHCP finished
    /// and the interface is routable to the bike. Uses `getifaddrs`; no
    /// permissions needed (unlike SSID reads). `nonisolated` because it reads
    /// no actor state, so it can be called from any isolation.
    nonisolated static func wifiHasDashSubnetIPv4() -> Bool {
        var ifaddrPtr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddrPtr) == 0, let first = ifaddrPtr else { return false }
        defer { freeifaddrs(ifaddrPtr) }
        var ptr: UnsafeMutablePointer<ifaddrs>? = first
        while let cur = ptr {
            defer { ptr = cur.pointee.ifa_next }
            let name = String(cString: cur.pointee.ifa_name)
            guard name == "en0", let sa = cur.pointee.ifa_addr,
                  sa.pointee.sa_family == sa_family_t(AF_INET) else { continue }
            var addr = sockaddr_in()
            memcpy(&addr, sa, MemoryLayout<sockaddr_in>.size)
            var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            inet_ntop(AF_INET, &addr.sin_addr, &buf, socklen_t(INET_ADDRSTRLEN))
            let ip = String(cString: buf)
            if ip.hasPrefix("192.168.1.") { return true }
        }
        return false
    }

    /// The SSID of the Wi-Fi network the phone is currently associated with,
    /// or nil when not on Wi-Fi (or the SSID can't be read). Backed by
    /// `NEHotspotNetwork.fetchCurrent`, which reports the *actual* associated
    /// network — unlike `NWPathMonitor`, which only says "Wi-Fi is up" without
    /// telling us *which* AP. Reading the SSID needs Location permission, which
    /// the app already holds for navigation. `nonisolated` so the preflight can
    /// await it without hopping actors.
    nonisolated static func currentWifiSSID() async -> String? {
        await withCheckedContinuation { cont in
            NEHotspotNetwork.fetchCurrent { network in
                cont.resume(returning: network?.ssid)
            }
        }
    }

    /// Start the Wi-Fi path monitor once. A `.unsatisfied` Wi-Fi path on
    /// an established link is re-checked after `K1G.wifiBlipGrace` and
    /// treated as a drop only if still down (`confirmWifiPathDown`); a
    /// `.satisfied` transition while reconnecting wakes the retry immediately.
    private func startPathMonitorIfNeeded() {
        guard !pathMonitorStarted else { return }
        pathMonitorStarted = true
        pathMonitor.pathUpdateHandler = { [weak self] path in
            let satisfied = path.status == .satisfied
            let why = String(describing: path.unsatisfiedReason)
            let interfaces = path.availableInterfaces.map(\.name).joined(separator: ",")
            Task { @MainActor [weak self] in
                guard let self else { return }
                defer { self.lastWifiSatisfied = satisfied }
                if satisfied != self.lastWifiSatisfied {
                    let link = String(describing: self.state)
                    if satisfied {
                        let down = self.wifiDownSince.map { Date().timeIntervalSince($0) } ?? 0
                        self.log.info("Wi-Fi path up after \(down, format: .fixed(precision: 1), privacy: .public) s (link \(link, privacy: .public))")
                    } else {
                        self.wifiDownSince = Date()
                        self.log.info("Wi-Fi path down (reason \(why, privacy: .public), interfaces [\(interfaces, privacy: .public)], dash subnet \(Self.wifiHasDashSubnetIPv4() ? "yes" : "no", privacy: .public), link \(link, privacy: .public))")
                    }
                }
                if !satisfied, self.state == .connected {
                    self.confirmWifiPathDown()
                } else if satisfied, !self.lastWifiSatisfied, self.state == .reconnecting {
                    // Wi-Fi came back — try right now instead of waiting
                    // out the interval. NOTE: a `.satisfied` Wi-Fi path
                    // only means "associated to *a* Wi-Fi", not necessarily
                    // the bike's AP (it has no internet). The handshake is
                    // the real test; a wrong-network attempt just fails and
                    // the loop keeps retrying. This is a latency win, not a
                    // correctness gate.
                    self.wakeReconnect()
                }
            }
        }
        pathMonitor.start(queue: DispatchQueue(label: "BikeLink.pathMonitor"))
        log.info("Wi-Fi path monitor started")
    }

    /// One `.unsatisfied` update used to drop the link at once. Drop only if,
    /// `wifiBlipGrace` later, the path is still down or the phone has no
    /// dash-subnet address; a blip keeps the session (and the dash off its
    /// no-phone screen). Back on another 192.168.1.x network (home Wi-Fi)
    /// the heartbeat's 10 s RX-silence check drops it.
    private func confirmWifiPathDown() {
        guard pathDownCheck == nil else { return }
        pathDownCheck = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(K1G.wifiBlipGrace * 1_000_000_000))
            guard let self, !Task.isCancelled else { return }
            self.pathDownCheck = nil
            // Decided with no await in between. No auto-reconnect (demo
            // link): nothing to drop.
            guard self.state == .connected, self.shouldAutoReconnect else { return }
            let subnet = Self.wifiHasDashSubnetIPv4()
            guard self.lastWifiSatisfied, subnet else {
                self.log.info("Wi-Fi still down after \(K1G.wifiBlipGrace, privacy: .public) s (path \(self.lastWifiSatisfied ? "up" : "down", privacy: .public), dash subnet \(subnet ? "yes" : "no", privacy: .public))")
                self.handleLinkDropped(reason: "wifi-path-down",
                                       quietFor: self.wifiDownSince.map { Date().timeIntervalSince($0) } ?? 0)
                return
            }
            self.log.notice("Wi-Fi path blip — link kept")
        }
    }

    /// The RTP connection failed while the link looked up (its UDP flow dies
    /// in a Wi-Fi loss ~100 ms before the path monitor says so, field log
    /// 8/2026). Nothing else restarts RTP with the link up, and the reconnect
    /// proves the dash answers before START_NAV goes out, so reconnect.
    /// ponytail: no grace and no in-place restart; rides with RTP running
    /// still end in a reconnect. Add them back only if a log shows RTP
    /// failing in blips the link would have survived.
    func reportStreamFailed() {
        handleLinkDropped(reason: "stream-failed")
    }

    private func runHandshake(socket: DashSocket, startedAt t0: Date) async throws -> HandshakeOutcome {
        func ms() -> Int { Int(Date().timeIntervalSince(t0) * 1000) }

        // 0) Initial burst — 9 capability/identity packets the real Tripper
        //    app fires on startup. The dash uses this exact sequence as a
        //    discovery handshake; if any are missing it never transitions
        //    out of "Connected to <phone>" pairing and the RSA handshake
        //    never completes. See InitialBurst doc + better-dash.
        let hostname = Self.deviceHostname()
        let burst = InitialBurst.packets(
            hostname: hostname,
            fixedTempC: 20,
            seq: seq
        )
        log.info("[\(ms(), privacy: .public)ms] Sending initial burst (\(burst.count) packets, hostname=\(hostname, privacy: .public))")
        for (i, pkt) in burst.enumerated() {
            try Task.checkCancellation()
            try await socket.send(pkt)
            log.debug("[\(ms(), privacy: .public)ms] TX burst #\(i + 1)/\(burst.count) (\(pkt.count) B): \(pkt.hexPreview, privacy: .public)")
            // 60 ms gap (better-dash's default --burst-pause is 20 ms).
            // Skip the gap after the last packet so the handshake can start
            // listening immediately.
            if i + 1 < burst.count {
                try? await Task.sleep(nanoseconds: 60_000_000)
            }
        }
        log.info("[\(ms(), privacy: .public)ms] Initial burst done, waiting for modulus+exponent (timeout=\(K1G.handshakeStepTimeout, privacy: .public)s)")

        // 1) Wait for modulus + exponent. The bike replies to REQUEST_PUBKEY (which
        //    was packet #1 in the burst above) with two segments. They may
        //    arrive in one packet or split across two.
        //
        //    The wait is a wall-clock timeout race. A plain
        //    `for await packet in socket.inbound` blocks on the NEXT element,
        //    so when the dash never answers (rx=0) an in-loop deadline check
        //    never runs and we'd hang until the socket is torn down (~18s in
        //    the field log). Racing the consume against a sleep guarantees we
        //    bail after handshakeStepTimeout even with zero packets. The
        //    consumer task RETURNS the pubkey (no shared-state mutation across
        //    the actor boundary — Swift 6 safe), but a `rxCountBox` is shared
        //    (NSLock-guarded, mirrors `RollingSeq`) so the TIMEOUT task can
        //    also tell "dash never replied at all" (rx=0 — the dash-boot
        //    race, retryable) from "dash replied but never sent a usable
        //    pair" (a real failure) when IT is the one that wins the race.
        let rxCountBox = RxCountBox()
        let pubkey = try await withThrowingTaskGroup(of: (modulus: Data, exponent: Data).self) { group in
            group.addTask { [socket] in
                var modulus: Data?
                var exponent: Data?
                var rxCount = 0
                for await packet in socket.inbound {
                    try Task.checkCancellation()
                    rxCount += 1
                    rxCountBox.value = rxCount
                    let segs = K1GPacket.decode(packet)
                    for seg in segs where seg.type == K1G.SegType.auth.rawValue {
                        if seg.sub == K1G.AuthSub.modulus.rawValue { modulus = seg.payload }
                        if seg.sub == K1G.AuthSub.exponent.rawValue { exponent = seg.payload }
                    }
                    if let modulus, let exponent { return (modulus, exponent) }
                }
                // Stream ended before we got both segments.
                if rxCount == 0 {
                    throw HandshakeError.noReplyAtAll("modulus or exponent (inbound stream ended)")
                }
                throw HandshakeError.missingSegment("modulus or exponent (inbound stream ended, rx=\(rxCount))")
            }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(K1G.handshakeStepTimeout * 1_000_000_000))
                if rxCountBox.value == 0 {
                    throw HandshakeError.noReplyAtAll("modulus+exponent within \(K1G.handshakeStepTimeout)s")
                }
                throw HandshakeError.missingSegment("modulus+exponent within \(K1G.handshakeStepTimeout)s")
            }
            // First task to finish wins; cancel the other (the timeout, or the
            // still-blocked stream consumer).
            do {
                guard let result = try await group.next() else {
                    throw HandshakeError.missingSegment("modulus or exponent")
                }
                group.cancelAll()
                return result
            } catch {
                group.cancelAll()
                log.error("[\(ms(), privacy: .public)ms] handshake step1 failed: \(error.localizedDescription, privacy: .public)")
                throw error
            }
        }

        let modulus = pubkey.modulus
        let exponent = pubkey.exponent
        log.info("[\(ms(), privacy: .public)ms] Got bike pubkey: modulus=\(modulus.count)B, exponent=\(exponent.hexString, privacy: .public)")

        // 2) Build SecKey, generate AES key, encrypt session payload.
        let pub = try RsaHandshake.makePublicKey(modulus: modulus, exponent: exponent)
        let aesKey = try RsaHandshake.makeAesKey()
        let ct = try RsaHandshake.encryptSessionKey(ssid: ssid, aesKey: aesKey, bikePublicKey: pub)
        let sessionKeyPacket = K1GPacket.makeSessionKey(ciphertext: ct, seq: seq.consume())
        try await socket.send(sessionKeyPacket)
        log.info("[\(ms(), privacy: .public)ms] TX SESSION_KEY (\(sessionKeyPacket.count) B, ciphertext=\(ct.count) B): \(sessionKeyPacket.hexPreview, privacy: .public)")

        // 3) Wait for auth-OK (07 01 01). Same wall-clock race as step 1:
        //    if the dash goes silent after step 1 (ignition off, session
        //    dropped) no packet ever arrives, an in-loop deadline check never
        //    runs, and a reconnect would sit in `.reconnecting` forever.
        //    The consumer stays on the MainActor for `log` / `isAuthOK`;
        //    `step3RxBox` lets the timeout report the rx count.
        let step3RxBox = RxCountBox()
        return try await withThrowingTaskGroup(of: HandshakeOutcome.self) { group in
            group.addTask { @MainActor [socket] in
                var step3Rx = 0
                for await packet in socket.inbound {
                    try Task.checkCancellation()
                    step3Rx += 1
                    step3RxBox.value = step3Rx
                    let segs = K1GPacket.decode(packet)
                    let segSummary = segs.isEmpty
                        ? "no decodable segments"
                        : segs.map { String(format: "%02X/%02X(\($0.payload.count)B)", $0.type, $0.sub) }.joined(separator: " ")
                    let t = Int(Date().timeIntervalSince(t0) * 1000)
                    self.log.info("[\(t, privacy: .public)ms] RX #\(step3Rx) handshake-step3 (\(packet.count) B): \(packet.hexPreview, privacy: .public) | segs=\(segSummary, privacy: .public)")
                    if RsaHandshake.isAuthOK(segs) {
                        self.log.info("[\(t, privacy: .public)ms] Got auth OK (07 01 01)")
                        return HandshakeOutcome(aesKey: aesKey, ssid: self.ssid)
                    }
                }
                throw HandshakeError.authNotReady("auth-OK (stream ended)")
            }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(K1G.handshakeStepTimeout * 1_000_000_000))
                throw HandshakeError.authNotReady("auth-OK within \(K1G.handshakeStepTimeout)s (rx=\(step3RxBox.value) other packets)")
            }
            // First task to finish wins; cancel the other.
            do {
                guard let result = try await group.next() else {
                    throw HandshakeError.authNotReady("auth-OK")
                }
                group.cancelAll()
                return result
            } catch {
                group.cancelAll()
                log.error("[\(ms(), privacy: .public)ms] handshake step3 failed (rx=\(step3RxBox.value) packets, no auth-OK): \(error.localizedDescription, privacy: .public)")
                throw error
            }
        }
    }

    /// Build the hostname the dash will show on its pairing screen.
    /// Like the stock app's pairing label: uses `UIDevice.current.name`,
    /// falls back to "TripperDashPP" when that is empty.
    private static func deviceHostname() -> String {
        #if canImport(UIKit)
        let name = UIDevice.current.name
        if !name.isEmpty { return name }
        #endif
        return "TripperDashPP"
    }

    private func startInboundLoop(socket: DashSocket) {
        inboundTask?.cancel()
        inboundTask = Task { [weak self] in
            guard let self else { return }
            self.log.info("Inbound loop started — waiting for bike → phone segments")
            var packetCount: UInt64 = 0
            var undecodable: UInt64 = 0
            var repeats = RepeatFilter()
            for await packet in socket.inbound {
                packetCount &+= 1
                let segs = K1GPacket.decode(packet)
                let news = segs.filter { repeats.isNews($0) }
                #if DEBUG
                if segs.isEmpty || !news.isEmpty {
                    let rawPreview = packet.prefix(64).hexString
                    self.log.info("RX raw #\(packetCount, privacy: .public): \(packet.count, privacy: .public) B  \(rawPreview, privacy: .public)\(packet.count > 64 ? " …" : "", privacy: .public)")
                }
                #endif
                if segs.isEmpty {
                    // At .info in every build, WITH the bytes: if the dash's
                    // button frame doesn't match our K1G decoder, this is the
                    // line that reveals its true shape. The first few per
                    // connection only, and just the envelope and first TLV
                    // header, never a payload that could hold a name.
                    undecodable &+= 1
                    if undecodable <= 5 {
                        self.log.info("RX packet #\(packetCount, privacy: .public): \(packet.count, privacy: .public) B, NO decodable segments — first bytes: \(packet.prefix(12).hexString, privacy: .public)")
                    }
                    continue
                }
                for seg in segs {
                    // Button segments (0x09 0x00 …) are the only inbound
                    // segments acted on; the rest are just logged, when
                    // they say something new. Log them at INFO so they're
                    // visible in the default Xcode console.
                    if seg.type == 0x09 && seg.sub == 0x00 {
                        // The button code is the LAST byte of the segment
                        // payload — as the DashButton doc says: "the trailing
                        // byte of the 09 00 0001 XX segment". The REAL dash
                        // sends len=0x0001 → a 1-byte payload (e.g. 0900 0001
                        // 14 = LEFT), NOT the 3-byte shape fake_dash happened
                        // to emit. Reading a fixed offset 2 dropped every real
                        // button on the floor (all unmapped → dead zoom). Take
                        // the last byte so both the 1-byte bike frame and the
                        // old 3-byte harness frame decode identically.
                        if let byte = seg.payload.last {
                            self.log.info("RX button: code=0x\(String(format: "%02X", byte), privacy: .public) (payload=\(seg.payload.hexString, privacy: .public))")
                            self.handleButton(code: byte)
                        } else {
                            self.log.info("RX button: EMPTY payload (0900 with no code byte)")
                        }
                    } else if seg.type == 0x09 {
                        // A 0x09 event with a DIFFERENT sub-type — the real dash
                        // may frame joystick events under a sub we don't handle.
                        // Surface it so we learn the actual sub byte.
                        self.log.info("RX 0x09 event with sub=0x\(String(format: "%02X", seg.sub), privacy: .public) (NOT 0x00): payload=\(seg.payload.hexString, privacy: .public)")
                    } else if news.contains(seg) {
                        self.log.info("RX seg type=0x\(String(format: "%02X", seg.type), privacy: .public) sub=0x\(String(format: "%02X", seg.sub), privacy: .public) len=\(seg.payload.count)")
                    }
                }
            }
            self.log.info("Inbound loop ended (received \(packetCount) packets, \(undecodable) undecodable)")
        }
    }

    private func startHeartbeat(socket: DashSocket) {
        heartbeatTask?.cancel()
        let provider = telemetryProvider
        heartbeatTask = Task { [weak self, seq] in
            var loop = HeartbeatLoop(socket: socket, seq: seq)
            if let provider { loop.telemetryProvider = provider }
            await loop.run()
            // `run()` returns on cancellation (clean — disconnect or a
            // drop we already handled) OR on a send error or RX silence
            // (the link is gone and nobody told us yet). Distinguish via the task's
            // own cancellation flag: only an UNcancelled return is a real
            // unexpected drop worth reconnecting on.
            guard let self else { return }
            if !Task.isCancelled {
                let quiet = await socket.secondsSinceLastRx()
                await MainActor.run {
                    guard !Task.isCancelled else { return }
                    self.handleLinkDropped(reason: "heartbeat", quietFor: quiet)
                }
            }
        }
    }
}

// MARK: - Helpers

/// What of the dash's packets is worth a log line. It sends about five a
/// second, nearly all of them the same status values over and over, which
/// filled the log. A silent dash shows as `dash rx gap` (`DashSocket`).
nonisolated struct RepeatFilter {
    private var last: [UInt16: Data] = [:]

    /// True for every button event, and for anything else when it comes for
    /// the first time or with a new value.
    mutating func isNews(_ seg: K1GSegment) -> Bool {
        if seg.type == 0x09 { return true }
        // 0x01 comes every second with a running counter: only the first.
        let value = seg.type == 0x01 ? Data() : seg.payload
        return last.updateValue(value, forKey: UInt16(seg.type) << 8 | UInt16(seg.sub)) != value
    }
}

private extension Data {
    nonisolated var hexString: String {
        return self.map { String(format: "%02x", $0) }.joined()
    }

    /// Short, log-friendly hex preview: first 32 bytes as space-separated
    /// hex pairs, with "… +N more" suffix if longer. Designed for OSLog
    /// where we want enough bytes to identify K1G headers + first TLV but
    /// not spam the log with 128 B RSA ciphertext.
    nonisolated var hexPreview: String {
        let cap = 32
        if count <= cap {
            return self.map { String(format: "%02X", $0) }.joined(separator: " ")
        }
        let head = self.prefix(cap).map { String(format: "%02X", $0) }.joined(separator: " ")
        return "\(head) … +\(count - cap) more"
    }
}
