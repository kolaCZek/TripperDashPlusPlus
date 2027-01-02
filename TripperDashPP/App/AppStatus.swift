//
//  AppStatus.swift
//  TripperDashPP
//
//  Shared application state — observable, injected as @Environment.
//

import CoreImage
import CoreLocation
import Foundation
import MapKit
import Observation
import os
import UIKit

private let shareLog = Logger(subsystem: "eu.kolaczek.tripperdashpp", category: "ShareIntake")
private let connectLog = Logger(subsystem: "eu.kolaczek.tripperdashpp", category: "Connect")
private let mapStyleLog = Logger(subsystem: "eu.kolaczek.tripperdashpp", category: "MapStyle")

/// High-level connection lifecycle as seen by the UI. Mirrors the
/// `BikeLink` state machine.
enum BikeConnectionState: String, Sendable {
    case disconnected
    case wifiJoining       // Joining the Tripper AP / opening the link
    case handshaking       // RSA exchange in flight
    case reconnecting      // Link dropped after being connected; retrying
    case connected         // Heartbeats flowing, no video yet
    case streaming         // RTP video in flight
    case error             // See AppStatus.lastError
}

/// Live counters from the encoder + RTP packetizer (Phase 4).
struct StreamMetrics: Sendable, Equatable {
    var encodedFps: Double = 0
    var kbpsOut: Double = 0
    var packetsSent: UInt64 = 0
    var packetsDropped: UInt64 = 0
    var nalsEmitted: UInt64 = 0
    var idrCount: UInt64 = 0
    var lastError: String?

    static let zero = StreamMetrics()
}

@MainActor
@Observable
final class AppStatus {

    /// The app's one instance. The scene and the Shortcuts / Siri intents
    /// (`RideIntents.swift`) must act on the same state, and an intent can
    /// run before any view exists.
    static let shared = AppStatus()

    // MARK: - Connection

    /// Live K1G control-plane orchestrator. Phase 3+ reads `bikeLink.state`
    /// and mirrors it into `connectionState` for the UI.
    let bikeLink: BikeLink = BikeLink()

    /// Joins the phone to a Tripper's Wi-Fi AP from inside the app (paid
    /// Hotspot Configuration entitlement). Used to register the network when
    /// a bike is added and to auto-join it right before connecting.
    let wifiJoiner = WiFiJoiner()

    /// Computed view of the link state in UI-friendly terms.
    var connectionState: BikeConnectionState {
        if streamer?.state == .running { return .streaming }
        switch bikeLink.state {
        case .idle:         return .disconnected
        case .connecting:   return .wifiJoining
        case .handshaking:  return .handshaking
        case .reconnecting: return .reconnecting
        case .connected:    return .connected
        case .error:        return .error
        }
    }

    /// SSID shown in the status banner. In demo mode there is no real
    /// network, so surface a clearly-synthetic placeholder instead of the
    /// last real SSID. When nothing is configured yet (no bike, no demo),
    /// return nil so the banner shows no SSID chip at all.
    var bikeSsid: String? {
        if bikeLink.demoMode { return "RE_DEMO_000001" }
        let s = bikeLink.ssid
        return s.isEmpty ? nil : s
    }
    var lastError: String? { bikeLink.lastError ?? metrics.lastError }

    /// Connect to a specific saved bike: make it the active bike, ensure the
    /// phone is on that bike's Wi-Fi (joining it if needed — the AP has no
    /// internet, so we must be associated before the dash handshake), then
    /// start the K1G connect flow. Demo mode skips the Wi-Fi step entirely
    /// (there's no real AP to join).
    func connect(to bike: SavedBike, fromShortcut: Bool = false) {
        if !fromShortcut {
            // The rider's own connect wins over a shortcut still starting.
            shortcutConnect = false
            if pendingRideRequest == .freeRide { pendingRideRequest = nil }
        }
        handConnect = !fromShortcut
        bikeLink.patientBootRace = fromShortcut
        savedBikes.select(id: bike.id)
        bikeLink.ssid = bike.ssid

        // A newer connect supersedes a join still in flight.
        joinTask?.cancel(); joinTask = nil

        if bikeLink.demoMode {
            bikeLink.connect()
            return
        }

        // Connect tapped mid-ride while the link is still reconnecting: join
        // the Wi-Fi (the reconnect loop only waits for iOS to auto-join), then
        // retry now. The loop and its state stay (no second flow); a joined
        // tap renews the budget like the shortcut wake does.
        let rejoin = bikeLink.state == .reconnecting
        let joining: BikeLink.LinkState = rejoin ? .reconnecting : .connecting
        if !rejoin { limitConnectHold() }
        if rejoin {
            connectLog.info("Hand Connect mid-reconnect — joining \(bike.ssid, privacy: .public), then retry now")
            rejoinFailure = nil
        }
        // Owned by this join only: a newer connect replaces it, and a
        // cancelled older join's `defer` must not clear the newer one's.
        joinGeneration &+= 1
        let generation = joinGeneration
        rejoinInFlight = rejoin
        joinTask = Task { @MainActor in
            defer { if joinGeneration == generation { rejoinInFlight = false } }
            // Flip to "Connecting…" up front so the UI reflects the several-
            // second Wi-Fi join+verify instead of sitting on "Connect to…".
            if !rejoin { bikeLink.beginWifiJoin() }
            let outcome = await wifiJoiner.ensureJoined(ssid: bike.ssid)
            // The join can take ~15 s. If the rider hit Cancel meanwhile
            // (`disconnect()` → `.idle`) or something else already moved the
            // link on, the outcome is stale: don't bring the link up by
            // itself or show an error pill for a cancelled attempt.
            guard !Task.isCancelled, bikeLink.state == joining else {
                connectLog.info("Wi-Fi join outcome dropped — link moved on (state=\(String(describing: self.bikeLink.state), privacy: .public))")
                return
            }
            switch outcome {
            case .alreadyJoined, .joined:
                // A hand tap is a fresh signal: renew the budget so a tap
                // near its end doesn't wake a loop that gives up at once.
                if rejoin { bikeLink.renewReconnectBudget() }
                bikeLink.connect()   // .reconnecting: retry now (wakeReconnect)
            case .failed(let reason) where rejoin:
                // Not `reportJoinFailure`: it only acts on a fresh
                // `.connecting` attempt. The loop keeps retrying; the rider
                // sees why the tap didn't help.
                connectLog.error("Hand rejoin failed: \(reason, privacy: .public) — reconnect loop continues")
                rejoinFailure = "Couldn't join \(bike.displayName)'s Wi-Fi: \(reason)"
            case .failed(let reason):
                bikeLink.reportJoinFailure("Couldn't join \(bike.displayName)'s Wi-Fi: \(reason)")
            }
        }
    }

    /// The Wi-Fi join started by `connect(to:)`, so a newer connect can
    /// cancel a stale one.
    @ObservationIgnored private var joinTask: Task<Void, Never>?
    @ObservationIgnored private var joinGeneration = 0

    /// A Connect tapped mid-reconnect is joining the Wi-Fi (the link stays
    /// `.reconnecting`, so the ride bar shows this instead of Connect again).
    private(set) var rejoinInFlight = false
    /// Why the last mid-reconnect join failed; shown while still reconnecting.
    private(set) var rejoinFailure: String?

    /// Add a bike to the garage AND register its Wi-Fi network with iOS, so
    /// the phone knows the AP (fixed WPA2 passphrase) and can auto-join it on
    /// later rides. SSID + name come from the add-bike form.
    func addBike(name: String, ssid: String) {
        guard let bike = savedBikes.add(name: name, ssid: ssid) else { return }
        Task { @MainActor in await wifiJoiner.register(ssid: bike.ssid) }
    }

    /// Remove a bike from the garage AND drop its Wi-Fi configuration from
    /// iOS, so we don't leave orphan networks behind.
    func removeBike(id: UUID) {
        guard let bike = savedBikes.bikes.first(where: { $0.id == id }) else { return }
        let ssid = bike.ssid
        savedBikes.remove(id: id)
        wifiJoiner.unregister(ssid: ssid)
    }

    // MARK: - Streaming

    var metrics: StreamMetrics = .zero
    private(set) var streamer: RtpStreamer?
    /// True while a demo-mode projection is running (no RtpStreamer exists —
    /// frames are mirrored to `demoDashModel` instead of encoded to UDP).
    private(set) var isDemoStreaming: Bool = false
    var isStreaming: Bool { streamer?.state == .running || isDemoStreaming }

    // MARK: - Background keep-alive (Phase 6)

    /// Master switch for the wakelock: when true, we hold a CoreLocation
    /// background wakelock while a ride is wanted or a dash is connected
    /// (see `applyKeepAwake`) so
    /// the iPhone screen can lock without iOS suspending the app (which
    /// kills the VTCompressionSession with `kVTInvalidSessionErr` / -12903).
    /// Defaults to ON and no view changes it today.
    var keepAwakeWhileStreaming: Bool = true {
        didSet { applyKeepAwake() }
    }

    /// True while the rider has an ACTIVE projection session — navigating a
    /// route or free-riding — regardless of whether RTP frames are flowing
    /// at this instant.
    ///
    /// This is the "intent to stream", as opposed to `isStreaming`, which is
    /// the "currently streaming" fact (`streamer?.state == .running`). The
    /// two diverge exactly during a reconnect, and that gap is what this
    /// property exists to cover — see `applyKeepAwake` for the deadlock it
    /// fixes.
    var hasStreamingIntent: Bool {
        isFreeRiding
            || (activeNavigator.isNavigating && !activeNavigator.hasArrived)
    }

    /// Reflects whether the location wakelock is active right now. No view
    /// reads it today. Background survival is owned entirely by CoreLocation
    /// background updates.
    var backgroundKeepAliveActive: Bool {
        wakelockToken != nil
    }

    /// Shared CLLocationManager: serves the wakelock, the Phase 5 map
    /// source, and (Phase 7+) the nav engine. Single owner avoids racing
    /// two managers for the same authorization + indicator pill.
    let locationService = LocationService()

    /// GPS trip computer — folds the shared location fix stream into live
    /// ride totals (distance / moving time / avg+max speed / ascent). Same
    /// fix stream as the map/nav/telemetry; no second manager. Phone-side
    /// only — not wired to any K1G dash TLV.
    let rideStats: RideStatsService

    /// Every ride of the last 30 days (feat/ride-history), fed by
    /// `rideStats` at each teardown. Backs the picker's Ride history sheet.
    let rideHistory = RideHistoryStore()

    /// The rider's garage — saved bikes (by Wi-Fi SSID), add/remove/select.
    /// Drives which SSID the connect flow targets; the dash IP is a global
    /// constant (192.168.1.1), never per-bike. Owned here as the single
    /// source of truth for both the settings list and the home-screen picker.
    let savedBikes = SavedBikesStore()

    private var wakelockToken: UUID?

    /// Spoken turn-by-turn guidance. Owns the shared `AVAudioSession`,
    /// holding it in `.playback` + `.mixWithOthers` and keeping it active
    /// for the ride so prompts play over the lock screen. Held for the
    /// app's lifetime; only actually speaks while `dashNavSettings.voiceEnabled`.
    let voiceNavigator = VoiceNavigator()

    /// Demo-mode presentation model — the on-screen stand-in for the physical
    /// Tripper dash. Populated only while `bikeLink.isDemo` is streaming: the
    /// mapViewSource frame callback mirrors the composited video into
    /// `latestFrame`, and `ActiveNavLoop` pushes the native-bubble snapshot.
    /// Held for the app's lifetime (cheap, empty when not in demo); the
    /// `DashPreviewPanel` binds to it.
    let demoDashModel = DemoDashModel()

    /// Another app's screen on the dash instead of the map (iOS 27+).
    let screenShare = ScreenShare()

    /// Reused Core Image context for converting demo-mirror CVPixelBuffers
    /// (BGRA) into CGImages. Creating a CIContext is expensive, so we cache a
    /// single instance and reuse it for every 4 Hz frame. `@ObservationIgnored`
    /// — it's plumbing, never observed by the UI.
    @ObservationIgnored private lazy var demoCIContext = CIContext(options: nil)

    init() {
        // The trip computer shares the one LocationService (already
        // initialised as an inline stored property). Assigned here rather
        // than inline because a stored-property default can't reference
        // another property (`self` isn't available yet at that point).
        rideStats = RideStatsService(location: locationService, history: rideHistory)

        // Wire BikeLink → DashNavSettings so the link can read the
        // `callStateEnabled` toggle. Both objects
        // exist as inline stored properties, so this is the first
        // moment we can connect them.
        bikeLink.settings = dashNavSettings

        // Point the link at the active bike (if any) so the banner + connect
        // flow agree from the start.
        if let active = savedBikes.selected {
            bikeLink.ssid = active.ssid
        }

        // NOTE: `BikeLink` deliberately has NO way to re-join the AP. The
        // reconnect loop waits for iOS auto-join instead of forcing an
        // association, because forcing one can raise a system join dialog and
        // the rider is typically riding off with the phone in their pocket —
        // see the long note in `BikeLink.runConnectFlow`. `WiFiJoiner` only
        // joins from `connect(to:)` (an explicit, foreground user action)
        // and registers from `addBike()` (which persists the network with
        // joinOnce = false so iOS can auto-join it forever after). Shortcuts
        // only read its current SSID, and `removeBike()` unregisters.

        // Watch `bikeLink.state` so the wakelock follows the link, not
        // just the streamer. When the bike disconnects mid-ride, we
        // tear the wakelock (and the now-pointless streamer) down within
        // one observation tick — no point burning battery and shoving
        // UDP into a black hole.
        observeBikeLink()
        observeAppInBackground()
        wireNavigation()
        wireCallObserver()
        wireDeviceTelemetry()
        wireRideAlerts()
        wireDashButtons()
        wireDashMusic()
    }

    /// Re-registers itself on every state change — that's the standard
    /// iOS 17 `withObservationTracking` idiom for "watch this property
    /// continuously", since the closure fires exactly once per trigger.
    private func observeBikeLink() {
        withObservationTracking {
            _ = bikeLink.state
        } onChange: { [weak self] in
            guard let self else { return }
            Task { @MainActor in
                let state = self.bikeLink.state
                // A hand-rejoin (its failure, its Joining row) belongs to
                // that outage only; its outcome is dropped once we leave it.
                if state != .reconnecting { self.rejoinFailure = nil; self.rejoinInFlight = false }
                // Re-arm BEFORE any await below: a resume awaits
                // `startStreaming()` for ~1.5 s, and a drop inside that window
                // must still be seen (and torn down). Re-entrancy is safe —
                // `startStreaming` re-checks the link and its streamer right
                // before `s.start()`, so a stale resume bails.
                self.observeBikeLink()
                self.applyGooglePause()   // before the waits below: a dash coming back ends a pause at once
                // Session teardown detector: the link reached a terminal
                // down-state. `.idle` = user disconnect; `.error` = a connect
                // failed or auto-reconnect gave up after its reconnect budget
                // (motorcycle switched off). Both end the ride session.
                let sessionEnded: Bool
                switch state {
                case .idle, .error: sessionEnded = true
                case .connecting, .handshaking, .reconnecting, .connected: sessionEnded = false
                }
                if sessionEnded && self.rideStats.stats.startedAt != nil {
                    // Zero the trip computer so the next connected ride starts
                    // fresh and the post-arrival panel stops showing stale
                    // totals. (`reset()` also clears the last-ride copy
                    // persisted to UserDefaults.) Frozen totals from a plain arrival are kept: this
                    // fires only on a real teardown, not on stopStreaming() at
                    // a waypoint.
                    self.rideStats.reset()
                }
                // Before the wakelock goes below. A ride left on after a
                // give-up gets a new Live Activity with its next stream.
                if sessionEnded { self.settleLiveActivity() }
                if sessionEnded { self.screenShare.stop() }   // no dash left to show it
                if self.isStreaming && state != .connected {
                    // Link left .connected (dropped → reconnecting) while
                    // streaming — kill the RTP pipeline; RtpStreamer doesn't
                    // watch the link itself and would keep encoding into the
                    // void. The stream re-arms below once we're back.
                    self.stopStreaming()
                } else if state != .connected, self.streamer != nil {
                    // SAME cleanup, for the case `isStreaming` already went
                    // false on its own. THIS is the reconnect-hang bug
                    // (field log, 8/2026, free-ride):
                    //
                    //   19:09:26.132  RtpStreamer failed: NWError 57
                    //                 (Socket is not connected)
                    //                 → fail() → stop() → state = .idle
                    //   19:09:26.227  Link dropped (wifi-path-down)   [+95 ms]
                    //
                    // The trigger is the ordinary, expected one: the rider
                    // switching the motorcycle off and on again (the AP goes
                    // away with it). Not an exotic radio failure — this is
                    // the normal petrol-stop / restart case the whole
                    // auto-reconnect path exists to survive, and it is
                    // trivially reproducible on demand.
                    //
                    // `isStreaming` is derived purely from
                    // `streamer?.state == .running`, so the streamer's own
                    // failure had ALREADY flipped it false 95 ms before the
                    // link-drop observation arrived. The branch above
                    // therefore did not fire, `stopStreaming()` never ran,
                    // and `streamer` was left non-nil holding a dead
                    // RtpStreamer. Both resume paths guard on
                    // `streamer == nil`, so on reconnect:
                    //
                    //   19:09:41.218  Free-ride resume skipped —
                    //                 state=connected streamer=present
                    //
                    // …no RTP was ever started and the dash sat on Timeout.
                    // The dead streamer would have blocked EVERY subsequent
                    // start for the rest of the app session, not just this
                    // reconnect.
                    //
                    // Ordering note: this is deliberately a second branch
                    // rather than a relaxed condition on the first, so the
                    // healthy case (still .running when the link drops)
                    // keeps its existing behaviour untouched.
                    self.stopStreaming()
                } else if state == .connected
                            && self.activeNavigator.isNavigating
                            && !self.activeNavigator.hasArrived
                            && !self.isStreaming {
                    // Reconnected mid-ride → bring the dash projection back
                    // automatically so navigation reappears without the
                    // rider touching the phone (e.g. walked back from the
                    // petrol-station till). The tile cache survived the drop
                    // (never released on stop), so there's no re-bake.
                    //
                    // The `!hasArrived` guard is load-bearing: on final
                    // arrival `ActiveNavigator` leaves
                    // `isNavigating == true` for the HUD's ~4 s dismiss beat.
                    // Without this guard, a link flap inside that window would
                    // re-arm navigation for a route that is already finished;
                    // `finishArrival()` is about to clear it and switch to
                    // free ride. `hasArrived` resets on the next
                    // start()/stop(), so legitimate reconnects still fire.
                    //
                    // Field report (8/2026): this branch fires (dash shows
                    // "iPhone connected"), but the dash then sits on
                    // "Timeout" and the phone UI stays on "Connected — idle"
                    // for tens of seconds — i.e. `startStreaming()` never
                    // reaches `.running`. (The diagnostic logging once added
                    // around this path to chase it has since been removed.)
                    await self.startStreaming()
                } else if state == .connected
                            && self.isFreeRiding
                            && !self.isStreaming {
                    // Reconnected mid-free-ride → resume projection
                    // automatically, mirroring the navigation-resume branch
                    // above. `isFreeRiding` is the rider's persistent INTENT
                    // (set by startFreeRide(), cleared only by an explicit
                    // stopFreeRide() — never by the involuntary stopStreaming()
                    // a drop triggers), so it correctly survives the drop.
                    // Without this branch the phone's UI kept showing
                    // "free-riding" (isFreeRiding still true) while no RTP
                    // stream was actually running — the dash timed out
                    // waiting for frames that never came (rider feedback
                    // 8/2026: reconnect after the bike was switched off).
                    await self.resumeFreeRideAfterReconnect()
                } else {
                    // A reconnect where NEITHER resume branch fired starts no
                    // RTP, so the dash sits on its loading dots until it times out.
                    self.applyKeepAwake()
                }
                // A Shortcuts request waiting for the link. Handled here, not
                // in a view, so it still happens once the rider has pocketed
                // the phone. A failed or cancelled connect drops it.
                switch state {
                case .idle, .error:
                    self.rideWithoutDash = nil
                    // A shortcut's navigation whose connect failed (bike off at
                    // home): drop its plan, or it would block the bike's Wi-Fi
                    // automation later ("A planned route is…").
                    if case .error = state, self.shortcutConnect, self.ownPlanStaged { self.cancelPlanning() }
                    self.pendingRideRequest = nil
                    self.pendingFollowTrack = nil
                    self.shortcutConnect = false
                    self.handConnect = false
                    self.handSession = false
                    self.endConnectHold()
                case .connected:
                    self.rideWithoutDash = nil
                    // Not when the connect resumed a ride already running.
                    if self.handConnect && !self.hasStreamingIntent { self.handSession = true }
                    self.handConnect = false
                    self.shortcutConnect = false
                    self.endConnectHold()
                    if self.pendingRideRequest == .freeRide {
                        self.pendingRideRequest = nil
                        if !self.rideActive && self.plannedRoute == nil { await self.startFreeRide() }
                    }
                    if let track = self.pendingFollowTrack {
                        self.pendingFollowTrack = nil
                        if !self.rideActive && self.plannedRoute == nil { await self.startFreeRide(following: track) }
                    }
                default:
                    break
                }
                self.applyGooglePause()   // again: the requests above are settled now
            }
        }
    }

    /// Whether Google's SDK may stop its own location. It guides with
    /// background GPS of its own, so a ride left on after the reconnect gave up
    /// (bike parked for 30 min) kept the phone awake for hours. ONLY then: in
    /// every other state something is running or coming that must not be
    /// suspended. Our own location slots are not decided here.
    nonisolated static func googleGpsMayRest(gaveUp: Bool, inBackground: Bool, navigating: Bool,
                                             startWanted: Bool) -> Bool {
        gaveUp && inBackground && navigating && !startWanted
    }

    /// Pause or resume Google's guidance for the current state: on every link
    /// change, when the app leaves or enters the foreground and when a
    /// Shortcuts request comes or goes. (A route request still running holds
    /// the pause off, see `GoogleGuidance.pause`.)
    func applyGooglePause(inBackground: Bool? = nil) {
        activeNavigator.setGooglePaused(Self.googleGpsMayRest(
            gaveUp: bikeLink.reconnectGaveUp,
            inBackground: inBackground ?? (UIApplication.shared.applicationState == .background),
            navigating: activeNavigator.isNavigating && !activeNavigator.hasArrived,
            startWanted: pendingRideRequest != nil || pendingFollowTrack != nil || shortcutConnect || handConnect))
    }

    private func observeAppInBackground() {
        _ = NotificationCenter.default.addObserver(forName: UIApplication.willTerminateNotification,
                                                   object: nil, queue: nil) { _ in   // inline, on the main thread
            MainActor.assumeIsolated { LiveActivityController.endAllBeforeTermination() }
        }
        let changes = [(UIApplication.didEnterBackgroundNotification, true),
                       (UIApplication.willEnterForegroundNotification, false),
                       (UIApplication.didBecomeActiveNotification, false)]
        for (name, inBackground) in changes {
            // Never removed: AppStatus lives as long as the app.
            _ = NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.applyGooglePause(inBackground: inBackground)
                    if name == UIApplication.didBecomeActiveNotification { self?.restoreLiveActivity() }
                }
            }
        }
    }

    /// Strong reference to the dash frame source (tile cache + CGContext
    /// renderer). Created lazily
    /// on first access. Lives for the duration of the app session so
    /// the FG-baked tile cache persists across start/stop streaming
    /// cycles.
    @ObservationIgnored private var _mapViewSource: MapViewSource?
    var mapViewSource: MapViewSource {
        if let s = _mapViewSource { return s }
        let s = MapViewSource(locationService: locationService,
                              activeNavigator: activeNavigator)
        s.perspectiveEnabled = mapStyleSettings.perspective
        s.dashZoom = mapStyleSettings.dashZoom
        s.bottomRow = dashNavSettings.bottomRow
        s.screenShare = screenShare
        _mapViewSource = s
        return s
    }
    /// Spin up the RTP pipeline pointed at the currently-connected dash.
    /// No-op if the link isn't connected yet.
    ///
    /// `async` (not fire-and-forget) so callers that need the dash to have
    /// actually entered nav projection before doing anything else (there
    /// currently are none downstream of the await point, but the ordering
    /// guarantee inside this function — nav-start MUST land before the
    /// first RTP packets, see the comment at the `await
    /// bikeLink.sendNavStart()` call below — needs `startStreaming` itself
    /// to be awaitable for that to be real rather than cosmetic).
    func startStreaming() async {
        guard bikeLink.dashHost != nil else { return }

        // ── Demo mode: fake dash, no UDP ────────────────────────────────
        // In demo mode there is no RtpStreamer and no encoder — instead we
        // start the SAME MapViewSource frame pump and mirror each composited
        // 526×300 buffer onto `demoDashModel.latestFrame` for the on-screen
        // dash preview. The ActiveNavLoop still runs (its K1G TLV sends are
        // no-ops via BikeLink's demo guards) and pushes the native-bubble
        // snapshot into `demoDashModel.bubble`. Everything else (GPS, MapKit
        // routing, tile bake, voice) is fully real.
        if bikeLink.isDemo {
            guard !isDemoStreaming else { return }
            isDemoStreaming = true

            let ctx = demoCIContext
            let model = demoDashModel
            mapViewSource.start { pixelBuffer, _ in
                // Fires from MapViewSource's main-actor render tick. Convert
                // the BGRA CVPixelBuffer to a CGImage here, then publish via
                // a main-actor Task for SwiftUI.
                let ci = CIImage(cvPixelBuffer: pixelBuffer)
                let w = CVPixelBufferGetWidth(pixelBuffer)
                let h = CVPixelBufferGetHeight(pixelBuffer)
                guard let cg = ctx.createCGImage(ci, from: CGRect(x: 0, y: 0, width: w, height: h)) else { return }
                Task { @MainActor in model.latestFrame = cg }
            }

            let liveAct = liveActivity ?? LiveActivityController()
            liveAct.start(destinationName: activeNavigator.rideTitle)
            self.liveActivity = liveAct

            let loop = ActiveNavLoop(
                bikeLink: bikeLink,
                navigator: activeNavigator,
                mapSource: mapViewSource,
                settings: dashNavSettings,
                location: locationService,
                rideStats: rideStats,
                voice: voiceNavigator,
                demo: demoDashModel,
                liveActivity: liveAct
            )
            voiceNavigator.enabled = dashNavSettings.voiceEnabled
            voiceNavigator.startSession()   // re-activate: a call while connected may have ended it
            loop.start()
            activeNavLoop = loop
            rideStats.begin()
            applyKeepAwake()
            return
        }

        // A streamer that exists but is NOT running is dead weight — it can
        // never produce frames again (RtpStreamer.start() only accepts
        // .idle/.failed, and this instance's encoder + UDP connection are
        // already torn down by fail()/stop()). Holding onto it makes the
        // guard below reject every future start for the rest of the app
        // session. Clear it and carry on rather than returning.
        //
        // Field log 8/2026: `RtpStreamer failed: NWError 57 (Socket is not
        // connected)` left exactly this state behind, and the next
        // reconnect logged "Free-ride resume skipped — streamer=present"
        // and never started RTP → dash Timeout. The observer in
        // `observeBikeLink` now also clears it on a link drop, but this
        // covers the case where the streamer dies while the link stays
        // .connected, where no state-change observation fires at all.
        if let existing = streamer, existing.state != .running, existing.state != .starting {
            existing.stop()
            streamer = nil
        }

        guard streamer == nil, let host = bikeLink.dashHost else {
            // Silent no-op: if `streamer` is non-nil (still running or
            // starting) or `dashHost` came back nil (link state raced this
            // call), `startStreaming` returns having done NOTHING — no route
            // card, no nav-start, no RTP — with zero trace anywhere. That is
            // indistinguishable in the field from every step below actually
            // running and silently stalling.
            return
        }

        let source = mapViewSource   // shared instance, lazily created
        let s = RtpStreamer(bikeHost: host, source: source)
        s.bikeLink = bikeLink
        s.onMetrics = { [weak self] m in
            guard let self else { return }
            self.metrics = StreamMetrics(
                encodedFps: m.encodedFps,
                kbpsOut: m.kbpsOut,
                packetsSent: m.packetsSent,
                packetsDropped: m.packetsDropped,
                nalsEmitted: m.nalsEmitted,
                idrCount: m.idrCount,
                lastError: m.lastError
            )
        }
        streamer = s
        // Route card FIRST, then nav-start, then the RTP stream — the dash
        // gates its UDP/5000 decoder surface on ALL THREE happening in
        // that order (see `BikeLink.sendRouteCard`'s doc / the
        // `royal-enfield-tripper-dash` skill's network-transport
        // reference). Field report (8/2026): free-ride reconnects kept
        // landing on the dash's "Press the cast button on RE App!" idle
        // screen even after the nav-start-ordering and post-z2-warmup
        // fixes below, because THIS packet was never sent for free-ride at
        // all — `ActiveNavLoop.tick()` then only sent anything route-shaped
        // (`sendActiveNav`) while `nav.isNavigating`, so free-ride (by
        // design, no route) announced no destination whatsoever. Use the
        // ride's final stop (`ActiveNavigator.rideTitle`) when navigating;
        // fall back to a generic "Free ride" title, as the reference
        // implementation falls back to its own default ("Navigation").
        await bikeLink.sendRouteCard(
            title: activeNavigator.rideTitle ?? "Free ride",
            includeManeuverPlaceholders: !isFreeRiding
        )
        // Superseded (Stop, or a newer start) while the card was going out:
        // don't interleave nav-start into the newer session. Nav-start hasn't
        // gone out yet and `stopStreaming()` already sent its nav-stop.
        guard streamer === s else { return }
        // Kick the dash into nav projection BEFORE starting the RTP
        // stream — without START_NAV + NAV_CTX the dash never switches off
        // the home widgets and treats UDP/5000 as noise.
        //
        // MUST be awaited here, not fire-and-forget. It used to be
        // `Task { await link.sendNavStart() }` immediately followed by
        // `s.start()` — spawning the send and starting the RTP stream
        // ran CONCURRENTLY, not in the sequence the comment above
        // describes, so there was no actual ordering guarantee that
        // nav-start reached the dash before the first video packets did.
        // Under normal conditions the K1G send (~1ms) easily wins that
        // race against RTP spin-up, so this went unnoticed for months.
        // Field report (8/2026): right after a reconnect that needed
        // several boot-race retries (dash's K1G control-plane task
        // visibly still catching up — see the reconnect fast-retry fix
        // two commits ago), the dash showed a plain Wi-Fi "share" screen
        // instead of entering nav projection, exactly the failure mode
        // this comment warns about. A dash still finishing its own
        // internal recovery is far more likely to be slow to process
        // START_NAV/NAV_CTX, which is exactly when this unenforced ordering
        // actually matters. Awaiting a UDP send is cheap (single-digit
        // ms in practice) — no perceptible startup delay for the normal
        // case, and a real ordering guarantee for the racy one.
        await bikeLink.sendNavStart()
        // Post-z2 confirmation route card — ONE more 0x007E immediately
        // after nav-start, mirroring the reference (`_enter_nav_mode`:
        // "Post-z2 confirmation route card", and
        // `tripper_app_like_nav.py` step 4: "one more 0x007E right after
        // z2, mirroring the phone (frame 1475, 22ms after z2). Acts as a
        // 'destination still valid' confirmation while the dash allocates
        // the decoder surface."). Distinct from both the pre-z2 burst
        // above and the 1Hz keep-alive in ActiveNavLoop: this one lands
        // inside the window where the dash is actually setting the surface
        // up, which is exactly when its "is there still a destination?"
        // check runs.
        await bikeLink.sendRouteCardKeepalive(title: activeNavigator.rideTitle ?? "Free ride")
        // Post-z2 warm-up (see K1G.postZ2Warmup's doc for the pcap-derived
        // 450ms and why the ordering fix above wasn't sufficient on its
        // own): give the dash's firmware time to actually allocate its
        // nav-decoder surface before the first RTP/H.264 packets arrive,
        // not just time for our UDP send() to return. Field report
        // (8/2026): even with nav-start correctly ordered before
        // s.start(), the dash still bounced back to its "Press the cast
        // button on RE App!" idle screen on some reconnects — the decoder
        // surface plainly wasn't ready yet when the video hit the wire.
        try? await Task.sleep(nanoseconds: UInt64(K1G.postZ2Warmup * 1_000_000_000))
        // The awaits above take ~1.5 s. In that window the link can drop, the
        // rider can tap Stop, or an overlapping resume can install its own
        // streamer. Starting anyway would stream into a dead link or leave an
        // orphan nothing can stop, so bail before `s.start()` and before the
        // nav loop / Live Activity / ride stats below. `isFreeRiding` is left
        // as-is, like a mid-ride drop: a reconnect resumes the ride.
        // `hasStreamingIntent` catches a nav Stop: `stopNavigation` skips
        // `stopStreaming()` while the new streamer isn't running yet.
        let link = bikeLink
        guard streamer === s, link.state == .connected, hasStreamingIntent else {
            if streamer === s { streamer = nil }
            // Nav-start already went out, so leave projection unless a newer
            // start owns the session. Also after a Stop in the window: its
            // nav-stop went out BEFORE our nav-start. Re-checked when the send
            // runs, and a no-op if the link is down.
            Task { if self.streamer == nil { await link.sendNavStop() } }
            applyKeepAwake()
            return
        }
        s.start()
        // Latch the "projection on" flag shortly after start so the
        // dash has the PROJ_ON hint while the first frames are landing.
        // 250 ms gives the encoder time to emit its first NAL and the
        // RTP UDP connection to reach .ready.
        Task {
            try? await Task.sleep(nanoseconds: 250_000_000)
            await link.sendProjectionOn()
        }

        // Regular 1 Hz active-nav pump — feeds the route turn arrow +
        // sunset pill onto the streamed map frames and sends
        // the K1G active-nav TLV bursts to the dash bubble.
        // After a link drop the Live Activity is still there
        // (`settleLiveActivity`): a locked phone can't start a new one.
        let liveAct = liveActivity ?? LiveActivityController()
        liveAct.start(destinationName: activeNavigator.rideTitle)
        self.liveActivity = liveAct

        let loop = ActiveNavLoop(
            bikeLink: bikeLink,
            navigator: activeNavigator,
            mapSource: mapViewSource,
            settings: dashNavSettings,
            location: locationService,
            rideStats: rideStats,
            voice: voiceNavigator,
            liveActivity: liveAct
        )
        // Keep the synth's cheap enable gate in sync with the setting so a
        // stale prompt can't slip out between ticks after the rider toggles
        // voice off. The loop also re-checks the flag each tick.
        voiceNavigator.enabled = dashNavSettings.voiceEnabled
        // The wakelock (and its session) may date from the connect, before
        // a call that deactivated it: re-activate for the ride's prompts.
        voiceNavigator.startSession()
        loop.start()
        activeNavLoop = loop
        rideStats.begin()   // start folding GPS fixes into the trip computer
        applyKeepAwake()
    }

    func stopStreaming() {
        // ── Demo mode teardown ──────────────────────────────────────────
        if isDemoStreaming {
            isDemoStreaming = false
            activeNavLoop?.stop()
            activeNavLoop = nil
            settleLiveActivity()
            voiceNavigator.stop()
            mapViewSource.stop()
            demoDashModel.clear()
            endOrHoldRideStats()
            metrics = .zero
            applyKeepAwake()
            return
        }

        // Tell the dash to leave nav projection BEFORE we yank the
        // encoder — it expects (h, x) before the frames stop, otherwise
        // it sometimes wedges on the last bitmap until the next reboot.
        let link = bikeLink
        activeNavLoop?.stop()
        activeNavLoop = nil
        settleLiveActivity()
        // Silence spoken guidance on teardown. On a MANUAL stop this cuts any
        // prompt mid-sentence (rider ended the ride — no reason to keep
        // talking). ARRIVAL no longer comes through here — the stream stays
        // up and onArrived speaks its confirmation, so the line is not cut.
        voiceNavigator.stop()
        Task { await link.sendNavStop() }
        streamer?.stop()
        streamer = nil
        endOrHoldRideStats()
        // mapViewSource is intentionally NOT released — its tile cache
        // should survive stop/start cycles so the next ride doesn't have
        // to re-bake.
        metrics = .zero
        applyKeepAwake()
    }

    /// No stream (any more): the Live Activity says "Reconnecting" while the
    /// ride may come back on the dash, else it ends. Called when the stream
    /// stops, and where a ride ends without one: the rider stops or arrives
    /// during a reconnect (`observeStreamingIntent`), or the link gives up or
    /// is cancelled (`observeBikeLink`).
    private func settleLiveActivity() {
        if LiveActivityController.survives(rideOn: hasStreamingIntent, link: bikeLink.state) {
            liveActivity?.showReconnecting()
        } else {
            liveActivity?.end()
            liveActivity = nil
        }
    }

    /// iOS refuses a Live Activity from the background (a ride that began with
    /// the phone already locked): try again once the rider opens the app.
    /// No-op with one up, or one the rider swiped away.
    private func restoreLiveActivity() {
        guard let card = liveActivity, hasStreamingIntent else { return }
        card.start(destinationName: activeNavigator.rideTitle)
        if !isStreaming { card.showReconnecting() }
    }

    /// The stream went down. With the ride still on it was the link: the
    /// trip computer goes on (`observeStreamingIntent` ends it if the rider
    /// stops or arrives before the link is back). Every stop path clears the
    /// ride intent before it stops the stream.
    private func endOrHoldRideStats() {
        if hasStreamingIntent { rideStats.linkDropped() } else { rideStats.end() }
        if !hasStreamingIntent { screenShare.stop() }
    }

    // MARK: - Screen share

    var canShareScreen: Bool {
        Self.canShareScreen(streaming: isStreaming, connected: bikeLink.state == .connected,
                            rideActive: rideActive, hasPlan: plannedRoute != nil)
    }

    /// Sharing replaces the map of a running stream. Without one it starts a
    /// free ride, so not over a navigation that is just starting or coming
    /// back, nor over a plan waiting to be started.
    nonisolated static func canShareScreen(streaming: Bool, connected: Bool, rideActive: Bool, hasPlan: Bool) -> Bool {
        streaming || (connected && !rideActive && !hasPlan)
    }

    /// With no ride running, a free ride starts first: it is what the dash
    /// shows before, after and between the shared app. A dropped link keeps
    /// the share, like the ride; the ride's end stops it.
    func startScreenShare() async {
        guard canShareScreen else { return }
        if !isStreaming { await startFreeRide() }
        guard isStreaming else { return }
        screenShare.start()
    }

    // MARK: - Free ride (map projection without a planned route)

    /// True while a free-ride session is projecting the map to the dash
    /// with NO planned route and NO active navigation — just a live,
    /// heading-up map baked around the rider's GPS position. Drives the
    /// picker's display mode (the live MKMapView must be unmounted while
    /// we stream, same GPU-pool rule as navigation) and the control
    /// button's "Stop free ride" state.
    private(set) var isFreeRiding: Bool = false

    /// The saved route a free ride follows ("Follow track"), drawn on the
    /// dash as-is, every point, no routing: its name and its points as
    /// coordinates, converted once at the start (the phone HUD is
    /// re-evaluated every stats tick). nil / empty = a plain free ride.
    private(set) var followedTrackName: String?
    private(set) var followedTrackCoords: [CLLocationCoordinate2D] = []
    /// A Follow track tapped while the dash wasn't connected; started by
    /// `observeBikeLink` once the link is up, dropped if the connect fails.
    @ObservationIgnored private var pendingFollowTrack: SavedRoute?
    /// The followed track's projector (built once per ride, the track is
    /// long) and whether the dashed line back to it shows (hysteresis).
    @ObservationIgnored private var trackProjection: RouteProjection?
    @ObservationIgnored private var trackBackLineShown = false

    /// Start projecting the map to the dash WITHOUT a route. Mirrors the
    /// route-start path (`startStreaming` + the nav-mode kick + the 1 Hz
    /// ActiveNavLoop), but installs an EMPTY `RouteTileCache`
    /// instead of a baked corridor.
    ///
    /// The empty cache is the whole trick: the BG renderer's
    /// `drawTileCacheFrame` calls `nearestTile`, which misses on an empty
    /// tile list, so every frame falls through to the position-fallback
    /// path — which bakes a live OSM tile around the rider's raw GPS and
    /// keeps it fresh as they move (`ensurePositionFallback` +
    /// `positionFallbackValidRadius`). That path already exists for the
    /// off-corridor rescue case during navigation; free-ride just makes it
    /// the ONLY source, so we get a real heading-up map with zero route
    /// geometry.
    ///
    /// `ActiveNavLoop` already handles the "streaming but not navigating"
    /// case: with `activeNavigator.isNavigating == false` it sends the
    /// 1 Hz route-card keep-alive and the number in the dash's turn circle
    /// (`sendFreeRideCircle`), and clears the map overlays; the projection latch stays open
    /// through the RTP streamer's per-frame `PROJ_FRAME`.
    ///
    /// No-op if not connected, already streaming, or already free-riding.
    func startFreeRide(following track: SavedRoute? = nil) async {
        // Same "dead streamer isn't a live stream" reasoning as
        // `resumeFreeRideAfterReconnect` — a corpse left in .idle/.failed
        // must not block the rider's manual "Start free ride" tap either.
        // `startStreaming()` discards it.
        let alive = streamer.map { $0.state == .running || $0.state == .starting } ?? false
        guard bikeLink.state == .connected, !alive, !isFreeRiding else { return }
        isFreeRiding = true
        followedTrackName = track?.name
        followedTrackCoords = track?.points.map(\.coordinate) ?? []
        installFreeRideContent()
        await startStreaming()
        if track != nil {
            mapViewSource.showNotice(DashNotice(text: "Track only - no turns", level: .info, duration: 5))
        }
    }

    /// Follow track is offered with a dash to show it on and no ride
    /// running: connected, the demo link, or exactly one saved bike to
    /// connect to (with several, the rider connects first, picking the bike
    /// like Connect does, instead of the tap silently choosing one).
    func canFollowTrack(_ route: SavedRoute) -> Bool {
        !rideActive && route.points.count > 1
            && (bikeLink.state == .connected || bikeLink.demoMode || savedBikes.bikes.count == 1)
    }

    /// "Follow track" from a saved route: a free ride with the route drawn
    /// on the dash as it is. Connects first when the dash isn't up (the
    /// selected bike, or the demo link), then `observeBikeLink` starts it.
    /// A staged plan gives way: the rider picked the track instead.
    func followTrack(_ route: SavedRoute) async {
        guard canFollowTrack(route) else { return }
        if plannedRoute != nil { cancelPlanning() }
        if bikeLink.state == .connected {
            await startFreeRide(following: route)
            return
        }
        // The latest tap wins over a shortcut's free ride still waiting.
        if pendingRideRequest == .freeRide { pendingRideRequest = nil }
        pendingFollowTrack = route
        switch bikeLink.state {
        case .idle, .error:
            if bikeLink.demoMode { bikeLink.connect() } else if let bike = savedBikes.bikes.first { connect(to: bike) }
        case .reconnecting:
            await wakeSleepingReconnect()   // now, not whenever the loop retries
        default:
            break   // already connecting: started on .connected
        }
        applyKeepAwake()
    }

    /// Resume a free-ride projection after the link drops and reconnects.
    /// Deliberately does NOT go through `startFreeRide()`: that guards on
    /// `!isFreeRiding`, but `isFreeRiding` is the rider's persistent INTENT
    /// and is still `true` here (a drop never clears it) — routing through
    /// `startFreeRide()` would be a silent no-op. `isFreeRiding` is already
    /// `true`, so only reinstall the content (fresh empty tile cache + the
    /// camera/limit fetch around the rider — cheap, no re-bake needed) and
    /// restart the stream.
    private func resumeFreeRideAfterReconnect() async {
        // Only a RUNNING (or starting) streamer means "already projecting"
        // and should suppress the resume. A streamer left behind in
        // .idle/.failed/.stopping is dead weight — `startStreaming()` now
        // discards it — and must NOT block the resume.
        //
        // Field log 8/2026, the exact line this fixes:
        //   19:09:41.218 Free-ride resume skipped — state=connected
        //                streamer=present
        // The "present" streamer there was a corpse: it had failed 15 s
        // earlier with NWError 57 and was sitting in .idle. The old
        // `streamer == nil` guard could not tell that apart from a healthy
        // live stream, so it skipped the resume, no RTP was ever sent, and
        // the dash timed out.
        let alive = streamer.map { $0.state == .running || $0.state == .starting } ?? false
        guard bikeLink.state == .connected, !alive else {
            return
        }
        installFreeRideContent()
        await startStreaming()
    }

    /// Swap the streamed content from active-navigation to free-ride WITHOUT
    /// tearing the RTP stream down. Used on arrival: the dash stays in
    /// projection the whole time (no `sendNavStop`/`sendProjectionOff`, no
    /// encoder restart), so the display never blinks between "arrived" and the
    /// live free-ride map. The already-running `ActiveNavLoop` drops into its
    /// free-ride branch (route-card keep-alive, number in the turn circle)
    /// automatically once `activeNavigator.isNavigating`
    /// goes false (via `stop()` in `finishArrival`). No-op if the stream isn't
    /// up or we're already free-riding.
    func transitionToFreeRideInPlace() {
        guard isStreaming, !isFreeRiding else { return }
        isFreeRiding = true
        installFreeRideContent()
        applyKeepAwake()
    }

    /// Shared free-ride content setup: empty tile cache (position-fallback
    /// bake), cleared route geometry, camera prefetch. Does NOT touch the
    /// stream — callers decide whether to start one (`startFreeRide`) or reuse
    /// the running one (`transitionToFreeRideInPlace`).
    private func installFreeRideContent() {
        // Resolve Light/Dark/Auto for the current position+time before the
        // first bake, so free-ride opens in the right palette (same as the
        // navigation start path).
        primeMapStyleForStart()

        // Install an EMPTY tile cache in the renderer's current style. With
        // no baked corridor, the render path routes every frame through the
        // position-fallback bake around the rider's GPS. Clear any stale
        // route polyline so no old route line ghosts onto the free-ride map.
        mapViewSource.setRoutePolyline(nil)
        // The route's hazards (bumps included) go; the free-ride fetch draws
        // the crossings, fords, toll booths and borders around the rider.
        mapViewSource.setRoadHazards([])
        // Follow track: the saved route, every point (no simplification),
        // in the track colour; a plain free ride clears the route line.
        let track = followedTrackCoords
        mapViewSource.setFollowedTrack(track)
        // Follow track: the corridor along it, baked ahead of the rider like
        // navigation does (`extendTileCache` from the fix subscription).
        let emptyCache = RouteTileCache(style: mapViewSource.currentStyle,
                                        following: track.count > 1 ? track : nil)
        trackProjection = track.count > 1
            ? RouteProjection(coords: track.map { RouteProjection.Point(latitude: $0.latitude, longitude: $0.longitude) })
            : nil
        trackBackLineShown = false
        mapViewSource.setAlternativeRoutes([])
        mapViewSource.setTraveled([])
        mapViewSource.setRouteAhead([])
        mapViewSource.setCurrentRoute(nil)
        // Weather is polled along the route during navigation only, so any
        // pill left from a navigation (or an earlier session) is stale here.
        // ponytail: no weather in free ride; poll around the rider from the
        // free-ride fix subscription if that is ever wanted.
        clearWeather()
        mapViewSource.setTileCache(emptyCache)   // + a track's z=16 corridor

        // Free-ride has no route corridor to prefetch along, so cameras and
        // speed limits are fetched AROUND the rider instead, and again each
        // time they've moved `freeRideAlertRefetchMeters` from the last
        // centre. The fix subscription replays the last fix at once, so this
        // also covers "no GPS fix yet at free-ride start". A nav-route limit
        // fetch still in flight must not land on the free-ride map; the
        // route's limits stay until the first free-ride set replaces them.
        speedLimitPrefetchTask?.cancel()
        freeRideAlertCenter = nil
        freeRideLimitsFailed = false
        freeRideLimitRetryDelay = Self.freeRideAlertRetrySeconds
        freeRideFixSubscription = locationService.subscribeFixes { [weak self] fix in
            Task { @MainActor in
                self?.refreshFreeRideAlerts(near: fix.coordinate)
                self?.updateTrackBackLine(near: fix.coordinate)
                self?.mapViewSource.extendTileCache(near: fix.coordinate)   // a track's corridor
                self?.maybeUpdateMapStyle(fix)   // Auto: `navigatorIngest` does it while navigating
                self?.keepReconnectingWhileRiding(fix)
            }
        }
    }

    /// The dashed line from the rider to the nearest point of the followed
    /// track (the first point a circle growing round the rider touches),
    /// with the distance on it: shown past 100 m, gone under 50 m.
    // ponytail: one O(points) projection per fix on the main actor; window
    // it around the last match if a very long track ever shows in `main max`.
    private func updateTrackBackLine(near coord: CLLocationCoordinate2D) {
        guard isFreeRiding, let projection = trackProjection,
              let p = projection.project(RouteProjection.Point(latitude: coord.latitude, longitude: coord.longitude))
        else { return }
        trackBackLineShown = RouteProjection.backLineVisible(lateralMeters: p.lateralMeters, wasVisible: trackBackLineShown)
        guard trackBackLineShown else {
            mapViewSource.setTrackBackLine(nil)
            return
        }
        let label = DashNavSettings.maneuverDistanceText(meters: p.lateralMeters,
                                                         imperial: dashNavSettings.units == .imperial,
                                                         useCommaDecimal: dashNavSettings.decimalSeparator == .comma)
        mapViewSource.setTrackBackLine((CLLocationCoordinate2D(latitude: p.nearest.latitude, longitude: p.nearest.longitude),
                                        label))
    }

    /// Half-side (m) of the square fetched around the rider in free-ride.
    static let freeRideAlertRadiusMeters: Double = 6_000
    /// Refetch once the rider is this far from the last centre, i.e. still
    /// 3 km inside the loaded square.
    static let freeRideAlertRefetchMeters: Double = 3_000
    /// First retry of a FAILED limit fetch (Overpass busy / timed out),
    /// doubled after each further failure up to `freeRideAlertRetryMaxSeconds`.
    static let freeRideAlertRetrySeconds: TimeInterval = 60
    static let freeRideAlertRetryMaxSeconds: TimeInterval = 600
    @ObservationIgnored private var freeRideFixSubscription: LocationSubscription?
    @ObservationIgnored private var freeRideAlertCenter: CLLocationCoordinate2D?
    @ObservationIgnored private var freeRideAlertAt = Date.distantPast
    @ObservationIgnored private var freeRideLimitsFailed = false
    @ObservationIgnored private var freeRideLimitRetryDelay = AppStatus.freeRideAlertRetrySeconds

    /// Per-fix free-ride hook: fetch cameras + limits around the rider on
    /// the first fix and after `freeRideAlertRefetchMeters` of travel; in
    /// between, retry ONLY a failed limit fetch (not an untagged region),
    /// for the same box, with backoff.
    private func refreshFreeRideAlerts(near coord: CLLocationCoordinate2D) {
        guard isFreeRiding, !activeNavigator.isNavigating else { return }
        // Link gave up (`.error`) but free ride is still on: no dash to show
        // anything on, so don't keep querying Overpass.
        guard bikeLink.state == .connected || bikeLink.state == .reconnecting else { return }
        let now = Date()
        if let center = freeRideAlertCenter {
            let moved = CLLocation(latitude: center.latitude, longitude: center.longitude)
                .distance(from: CLLocation(latitude: coord.latitude, longitude: coord.longitude))
            if moved < Self.freeRideAlertRefetchMeters {
                if freeRideLimitsFailed, dashNavSettings.speedLimitDisplay != .off,
                   now.timeIntervalSince(freeRideAlertAt) >= freeRideLimitRetryDelay {
                    freeRideAlertAt = now
                    freeRideLimitRetryDelay = min(freeRideLimitRetryDelay * 2,
                                                  Self.freeRideAlertRetryMaxSeconds)
                    prefetchFreeRideSpeedLimits(around: center)
                }
                return
            }
        }
        // Snap the centre to the 0.01° grid the cache keys use, so riding
        // the same area again hits the disk cache instead of a fresh box
        // every time. Shifts it ≲ 0.8 km; `moved` is measured from the
        // snapped centre, so the rider still refetches 3 km inside the edge.
        let center = CLLocationCoordinate2D(latitude: (coord.latitude * 100).rounded() / 100,
                                            longitude: (coord.longitude * 100).rounded() / 100)
        freeRideAlertCenter = center
        freeRideAlertAt = now
        prefetchFreeRideCameras(around: center)
        prefetchFreeRideSpeedLimits(around: center)
    }

    /// Fetch the speed-limit layer around `center` for free-ride. Shares
    /// `speedLimitPrefetchTask`, so a nav start cancels it. A failed fetch
    /// (no roads) keeps whatever is loaded and arms the retry above; an
    /// untagged region (roads, no limits) is a success and is installed.
    private func prefetchFreeRideSpeedLimits(around center: CLLocationCoordinate2D) {
        speedLimitPrefetchTask?.cancel()
        pushSpeedLimitConfig()
        guard dashNavSettings.speedLimitDisplay != .off else {
            mapViewSource.setSpeedLimits(.empty)
            return
        }
        speedLimitPrefetchTask = Task { @MainActor [weak self] in
            let data = await SpeedLimitService.shared.limitsAround(
                center: center, radiusMeters: Self.freeRideAlertRadiusMeters)
            guard let self, !Task.isCancelled,
                  self.isFreeRiding, !self.activeNavigator.isNavigating,
                  self.dashNavSettings.speedLimitDisplay != .off else { return }
            self.freeRideLimitsFailed = data.roads.isEmpty
            // Time the backoff from the failure, not the start: a fetch can
            // take ~80 s to fail across both mirrors.
            guard !data.roads.isEmpty else { self.freeRideAlertAt = Date(); return }
            self.freeRideLimitRetryDelay = Self.freeRideAlertRetrySeconds
            self.mapViewSource.setSpeedLimits(data)
        }
    }

    /// Fetch speed cameras and the `aroundHazardKinds` hazards around `center`
    /// and hand them to the renderer
    /// ONLY (map overlay, no voice) for free-ride. When the camera toggle is
    /// off it only clears any stale camera markers (hazards are still fetched
    /// while a kind is ticked). 6 km half-side square
    /// around the centre — a generous neighbourhood without a huge Overpass
    /// query. MAP ONLY — never handed to `activeNavLoop`, so no camera voice
    /// fires (free-ride has no turn-by-turn).
    private func prefetchFreeRideCameras(around center: CLLocationCoordinate2D) {
        speedCameraPrefetchTask?.cancel()
        // Retire the finished route's camera/section set: a reroute fetch
        // still in flight (those aren't cancellable) must not land on the
        // free-ride map, and a later nav loop must not be seeded with it.
        speedCameraGeneration += 1
        speedCameraData = .empty
        speedCameraCoverage = []
        // No route, so nothing for the loop's hazard voice. The map keeps
        // the last free-ride set until this fetch replaces it, like cameras.
        roadHazardsOnRoute = []
        activeNavLoop?.setRoadHazards([])
        if !dashNavSettings.speedCamerasEnabled { mapViewSource.setSpeedCameras([]) }
        // None of the kinds free ride draws is ticked (or the layer is off):
        // clear now, the gate below may skip the fetch that would.
        if shownHazardKinds.isDisjoint(with: SpeedCameraService.aroundHazardKinds) { mapViewSource.setRoadHazards([]) }
        // Free ride draws `aroundHazardKinds` only: nothing to fetch for a
        // rider who ticked none of them with cameras off.
        guard dashNavSettings.speedCamerasEnabled
              || !shownHazardKinds.isDisjoint(with: SpeedCameraService.aroundHazardKinds) else { return }
        speedCameraPrefetchTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let data = await SpeedCameraService.shared.camerasAround(
                center: center, radiusMeters: Self.freeRideAlertRadiusMeters)
            guard !Task.isCancelled else { return }
            // Re-check the toggles after the network await, and that we're
            // still free-riding (a nav start during the await owns the layer).
            guard self.isFreeRiding else { return }
            // MAP ONLY — deliberately NOT handed to activeNavLoop so the
            // announcer never speaks these in free-ride.
            if self.dashNavSettings.speedCamerasEnabled { self.mapViewSource.setSpeedCameras(data.cameras) }
            if self.dashNavSettings.roadHazardsEnabled {
                // Also drops kinds an older cache entry still holds (free ride
                // fetched warning signs in earlier builds of this branch).
                let kinds = self.shownHazardKinds.intersection(SpeedCameraService.aroundHazardKinds)
                self.mapViewSource.setRoadHazards(data.hazards.filter { kinds.contains($0.kind) })
            }
        }
    }

    /// Tear down a free-ride projection: stop the stream (which sends the
    /// dash's nav-stop sequence, stops the ActiveNavLoop, and freezes the
    /// ride totals for the post-ride summary panel) and clear the
    /// free-ride flag so the picker remounts the live map. Also drops the
    /// free-ride fix subscription and the camera markers.
    func stopFreeRide() {
        guard isFreeRiding else { return }
        isFreeRiding = false
        followedTrackName = nil
        followedTrackCoords = []
        trackProjection = nil
        freeRideFixSubscription = nil
        mapViewSource.setFollowedTrack([])
        // Free-ride markers must not linger onto a later nav map (a nav
        // start whose camera fetch fails never replaces them).
        mapViewSource.setSpeedCameras([])
        mapViewSource.setRoadHazards([])
        stopStreaming()
        mapViewSource.setTileCache(nil)              // free the tiles baked around the rider
    }

    /// A ride video is being made (`RideVideoView`): iOS stops it on the lock
    /// screen, so the screen stays on.
    var isMakingVideo = false {
        didSet { if isMakingVideo != oldValue { applyKeepAwake() } }
    }

    /// Re-evaluate whether the wakelock should be active. Called any
    /// time `keepAwakeWhileStreaming` toggles, the streaming state
    /// changes, the ride intent or a pending Shortcuts request changes, or
    /// `bikeLink.state` flips. The wakelock only burns battery while:
    ///   1. user wants screen-off survival, AND
    ///   2. a real (non-demo) dash is connected, with or without a ride, so
    ///      its music controls and phone-status cards keep working with the
    ///      phone locked; or the link is up, reconnecting or coming up for a
    ///      wanted ride (streaming, `hasStreamingIntent`, `pendingRideRequest`,
    ///      `pendingFollowTrack`), or a connect is running (`handConnect`,
    ///      `shortcutConnect`; for `connectHoldSeconds` at most). Otherwise we'd be
    ///      shoving UDP into a black hole and holding the app alive for no
    ///      reason.
    /// While a ride is on it asks for precise fixes too: with the link down
    /// `MapViewSource` has let go of its slot, and the phone's navigation and
    /// the trip computer live on this one.
    private func applyKeepAwake() {
        // `isStreaming` alone is the WRONG gate here, and it caused a
        // self-sustaining deadlock in the field (log 1/9/2026):
        //
        //   1. the bike is switched off → Wi-Fi drops
        //   2. RtpStreamer fails → `isStreaming` goes false
        //   3. the link leaves .connected → `.reconnecting`
        //   4. BOTH old conditions are now false → the wakelock is RELEASED
        //   5. with the screen off and the phone in a pocket, iOS suspends
        //      the app within seconds
        //   6. the reconnect loop can no longer run at any useful rate, so
        //      the stream never comes back → step 4 stays true forever
        //
        // The measurement that proves it: `waitForWifiReady` has a HARD
        // ceiling of 5 s (20 × 250 ms), yet the log shows
        //     08:29:12.944  [0ms]      Waiting for Wi-Fi to be ready…
        //     08:32:12.055  [179112ms] Wi-Fi ready after 3750ms
        // — 15 iterations of a 250 ms sleep taking 179 REAL seconds
        // (~12 s per sleep), and it only completed at the instant the rider
        // picked the phone up (`scenePhase → inactive` 0.5 s earlier).
        //
        // So the wakelock was dropped at exactly the moment it was most
        // needed. Gate on the rider's INTENT to stream instead: while a
        // ride is in progress we must stay alive across the reconnect gap,
        // not just while frames happen to be flowing. Once the rider stops
        // (or arrives), intent goes false and the wakelock is released as
        // before, unless a real dash is still connected (below).
        //
        // The link condition is relaxed the same way: `.reconnecting` is
        // precisely the state we must survive. `.idle`/`.error` are not —
        // there is nothing to come back to, so we stop burning battery.
        // A shortcut's connect (the Wi-Fi automation fires at AP-up, ~28 s
        // before the dash answers) or a ride's reconnect after a give-up
        // runs through these: a phone pocketed meanwhile was suspended
        // mid-handshake and the ride never started. A pending request holds
        // it on to the ride's start (a navigation's clears when it runs).
        // Bounded, see `connectHoldSeconds`.
        let connecting = bikeLink.state == .connecting || bikeLink.state == .handshaking
        let linkComingUp = connecting && !connectHoldExpired
        let rideWanted = isStreaming || hasStreamingIntent || pendingRideRequest != nil || pendingFollowTrack != nil
        // A real dash connected without a ride is held too (#286): a locked
        // phone is suspended within seconds and the dash drops, taking its
        // music controls with it. Only while it answers: a drop without a
        // ride lets go (the 3 s Wi-Fi blip grace stays `.connected`), not
        // after the 30 min reconnect budget. Demo mode never drops, so it
        // holds only for a ride.
        let idleDashUp = bikeLink.state == .connected && !bikeLink.demoMode
        let linkWorthStayingAwakeFor = bikeLink.state == .connected
            || bikeLink.state == .reconnecting
        let shouldRun = keepAwakeWhileStreaming
            && (idleDashUp
                || (rideWanted && (linkWorthStayingAwakeFor || linkComingUp))
                // The rider tapped Connect and pocketed the phone. Taken on
                // `.connecting`, still in the foreground, as While Using needs.
                || (handConnect && linkComingUp)
                || (shortcutConnect && (linkComingUp || bikeLink.state == .reconnecting)))
        // The audio session follows the wakelock EDGES, not every call: a
        // re-assert here would run `setCategory` without `.duckOthers` and
        // un-duck music mid-prompt (e.g. the arrival prompt, spoken just
        // before the intent observer lands here).
        if shouldRun {
            let mode: LocationMode = hasStreamingIntent ? .mapping : .wakelock
            if wakelockToken == nil {
                wakelockToken = locationService.start(mode: mode)
                voiceNavigator.startSession()
            } else if let held = wakelockToken {
                locationService.setMode(mode, token: held)
            }
            // Screen kept on only for a ride (as before): an idle connected
            // app in the foreground still auto-locks.
            UIApplication.shared.isIdleTimerDisabled = rideWanted || shortcutConnect || isMakingVideo
        } else {
            if let token = wakelockToken {
                locationService.stop(token: token)
                wakelockToken = nil
                // Arriving mid-reconnect releases the wakelock right after
                // `onArrived` started "You have arrived"; `stopSession()`
                // would cut it. Let it finish — the idle session is harmless
                // and the next ride's wakelock take re-asserts it.
                if !activeNavigator.hasArrived {
                    voiceNavigator.stopSession()
                }
            }
            UIApplication.shared.isIdleTimerDisabled = isMakingVideo
        }
    }

    // MARK: - Navigation (Phase 7)

    /// Persisted favorites + route preferences. UI binds the search
    /// sheet / favorites tiles / preferences panel to this directly.
    let navigationStore = NavigationStore()

    /// Persisted library of saved routes (imported GPX files and plans
    /// saved from the planner). The "Saved routes" sheet binds to this;
    /// navigating one builds a fresh `PlannedRoute` via
    /// `beginPlanningFromSavedRoute`.
    let savedRoutesStore = SavedRoutesStore()

    /// Persisted recent-search history (feat/search-history). The
    /// destination search sheet shows this in its empty state and records a
    /// pick here on selection.
    let recentDestinationsStore = RecentDestinationsStore()

    /// One-shot signal from the saved-route detail screen asking the
    /// picker to tear down the (possibly multi-level) Saved Routes sheet
    /// after a route was staged for navigation, so the planning UI is
    /// visible underneath. The picker observes this, dismisses, and
    /// resets it to false.
    var requestDismissSavedRoutes = false

    /// Active turn-by-turn session. `start(plan:)` flips `isNavigating` true;
    /// stop() resets. Reroute requests are wired through `onRerouteRequested`
    /// in `wireNavigation()`.
    let activeNavigator = ActiveNavigator()

    /// System music player for the dash now-playing screen: prev/next/
    /// play-pause buttons and the song card. See DashMediaControl.
    let dashMediaControl = DashMediaControl()

    /// User-facing dash display preferences (units, decimal separator,
    /// clock format, alert / voice toggles, speed-limit display, traffic
    /// reroute). Persisted, observable.
    let dashNavSettings = DashNavSettings()

    /// User-facing map appearance preference (Light / Dark / Auto).
    /// Persisted, observable. `MapStyleResolver` maps this + the live GPS
    /// fix + clock onto `effectiveMapStyle`.
    let mapStyleSettings = MapStyleSettings()

    /// The palette currently driving the renderer (`applyMapStyle` adds the
    /// look); kept here so the settings UI can show "Currently: Dark" under
    /// the Auto picker.
    private(set) var effectiveMapStyle: MapStyle = .light

    /// The chosen look's own server is down, or without signal only the
    /// OSM map is on the phone here: that one is drawn until the look's
    /// own map can be had again. The rider's choice stays.
    private(set) var mapServerDown = false
    @ObservationIgnored private var mapServerCheck: Task<Void, Never>?
    @ObservationIgnored private var nextMapServerCheck = Date.distantPast

    /// When the palette was last checked against the sun (once a minute) and
    /// last changed (the resolver's dwell lock, so Auto can't strobe).
    @ObservationIgnored private var styleClock = MapStyleResolver.Clock()

    /// Active-nav 1 Hz pump. Created when streaming starts (real or demo)
    /// and held here so `stopStreaming()` can stop it.
    @ObservationIgnored private var activeNavLoop: ActiveNavLoop? {
        // The camera prefetch usually finishes (disk-cache hit) BEFORE
        // `startStreaming` creates the loop, so seed a new loop with the
        // last result instead of relying on the prefetch to find it.
        didSet {
            activeNavLoop?.setSpeedCameras(speedCameraData.cameras)
            activeNavLoop?.setSpeedSections(speedCameraData.sections)
            activeNavLoop?.setRoadHazards(roadHazardsOnRoute)
        }
    }
    /// Cameras + sections + hazards collected for the current ride
    /// (`.empty` when both layers were off at the fetch decision). Seeds
    /// `activeNavLoop` on creation; the loop gates the camera voice and the
    /// section panel on the camera toggle itself.
    @ObservationIgnored private var speedCameraData: SpeedCameraData = .empty
    /// The route the hazards are matched to (the latest `prefetchSpeedCameras`
    /// call: nav start, reroute, leg advance) and the hazards on it.
    @ObservationIgnored private var hazardRoute: [CLLocationCoordinate2D] = []
    @ObservationIgnored private var roadHazardsOnRoute: [RoadHazard] = []
    /// Areas already fetched (or being fetched) for this ride. A reroute or
    /// leg whose route fits inside one of them needs no new query.
    @ObservationIgnored private var speedCameraCoverage: [SpeedCameraService.BBox] = []
    /// Bumped on every fresh start / toggle-off so a late fetch from an
    /// earlier ride can't merge into the current one.
    @ObservationIgnored private var speedCameraGeneration = 0
    /// Route-piece boxes whose hazards are loaded or being fetched
    /// (`prefetchHazardPieces`), for the ride of `hazardPieceGeneration`.
    @ObservationIgnored private var hazardPiecesClaimed: [SpeedCameraService.BBox] = []
    @ObservationIgnored private var hazardPieceGeneration = -1

    /// Live Activity controller (Lock Screen + Dynamic Island ride card).
    /// Created on `startStreaming` (real and demo), fed by `ActiveNavLoop`,
    /// kept through a link drop, ended with the ride (`settleLiveActivity`).
    @ObservationIgnored private var liveActivity: LiveActivityController?

    /// Route calculator used by the planner's leg routing, Edit route, saved
    /// route detail, the Shortcuts / widget actions and the navigator's
    /// reroute callbacks.
    let routingService = RoutingService()

    // MARK: - Multi-stop planning (feat/route-waypoints)

    /// The live multi-stop plan being built in the picker's planning
    /// mode. nil when not planning. The PlanningMapView + WaypointListView
    /// both bind to this same instance; mutating it redraws both.
    var plannedRoute: PlannedRoute? = nil

    /// Leg indices currently being recomputed — surfaced to the
    /// waypoint list so it can show per-row spinners.
    var recomputingLegs: Set<Int> { recomputes.values.reduce(into: []) { $0.formUnion($1) } }
    /// One entry per running `recomputeDirtyLegs`: they can overlap, and one
    /// that ends must not pass the legs of another off as done.
    private var recomputes: [UUID: Set<Int>] = [:]

    /// Begin planning from a single destination (the n=2 case): origin
    /// = current location, destination = `dest`. Builds the plan and
    /// kicks off the initial leg computation. Returns immediately; the
    /// plan fills in asynchronously.
    func beginPlanning(to dest: Destination) {
        let originCoord = locationService.lastFix?.coordinate
            ?? CLLocationCoordinate2D(latitude: dest.coordinate.latitude,
                                      longitude: dest.coordinate.longitude)
        let origin = Waypoint.currentLocation(originCoord)
        let destination = Waypoint.from(destination: dest)
        let plan = PlannedRoute(origin: origin, destination: destination)
        plannedRoute = plan
        Task { await recomputeDirtyLegs(plan.allLegIndices, in: plan) }
    }

    /// Begin planning from a saved (imported) route. Builds a
    /// `PlannedRoute` whose origin is the live GPS fix and whose via /
    /// destination waypoints are the saved route's points (truncated to
    /// the chosen start mode), then kicks off leg computation.
    ///
    /// This produces the SAME `PlannedRoute` shape the manual planner
    /// makes, so everything downstream — the connect-first "Start
    /// navigation" CTA, auto-start on connect, per-leg recompute,
    /// reroute, arrival teardown, and the dash maneuver-glyph pump — is
    /// reused with zero changes. A saved route is just a pre-seeded plan.
    ///
    /// `.fromNearest` drops the leading points before `nearestIndex` so
    /// the rider joins the route at the closest point; `.fromFirst` keeps
    /// the whole route. The origin is ALWAYS the live location (so
    /// MKDirections has a real source and the first leg routes the rider
    /// onto the saved geometry).
    func beginPlanningFromSavedRoute(_ route: SavedRoute,
                                     mode: RouteStartMode,
                                     nearestIndex: Int) {
        guard let plan = savedRoutePlan(route, mode: mode, nearestIndex: nearestIndex) else { return }
        plannedRoute = plan
        Task { await recomputeDirtyLegs(plan.allLegIndices, in: plan) }
    }

    /// The `PlannedRoute` for riding a saved route: live location as the
    /// origin, then the route's points from the chosen start. Not yet
    /// routed. Shared by the Saved Routes sheet and the Shortcuts intent.
    func savedRoutePlan(_ route: SavedRoute,
                        mode: RouteStartMode,
                        nearestIndex: Int) -> PlannedRoute? {
        let selected = RouteStartPlanner.droppingReachedStart(
            RouteStartPlanner.navigablePoints(route.points, mode: mode, nearestIndex: nearestIndex),
            riderLocation: locationService.lastFix?.coordinate, isTrack: route.kind == .track)
        // A `.track` route carries its FULL precise geometry (potentially
        // thousands of points). MKDirections is one call per leg and Apple
        // rate-limits it, so reduce a track to ≤navigableCap significant
        // via-points HERE, at navigation time, with Douglas–Peucker. The
        // saved route's own `points` stay untouched (preview map + GPX keep
        // full precision). `.waypoints` routes are already sparse real
        // stops: all kept, unless there are too many to plan (more than the cap
        // in Google mode, where every leg is a Google request). Then evenly
        // sampled down to the cap.
        let google = MapProvider.current == .google
        let stopLimit = RoutePoint.navigableCap + (google ? 0 : GPXGeometry.stopsOverCap)
        let navPoints = route.kind == .track
            ? GPXGeometry.reduce(selected, cap: RoutePoint.navigableCap, hardCap: google)
            : selected.count > stopLimit ? GPXGeometry.evenlySample(selected, cap: RoutePoint.navigableCap) : selected
        guard navPoints.count >= 1 else { return nil }

        let originCoord = locationService.lastFix?.coordinate
            ?? navPoints[0].coordinate
        let origin = Waypoint.currentLocation(originCoord)

        // Map saved RoutePoints → Waypoints. First/last get friendly
        // fallback names; named GPX points keep their label.
        let routeWaypoints: [Waypoint] = navPoints.enumerated().map { idx, p in
            let fallback = idx == navPoints.count - 1 ? "Route end"
                         : (route.kind == .waypoints ? "Stop \(idx + 1)" : "Via \(idx + 1)")
            return Waypoint(name: p.name ?? fallback,
                            addressLine: nil,
                            coordinate: p.coordinate,
                            isCurrentLocation: false,
                            isTrackShape: route.kind == .track)
        }

        let plan = PlannedRoute(waypoints: [origin] + routeWaypoints)
        // A track's unnamed points are only shape: thinning them is no news.
        plan.droppedStops = route.kind == .waypoints ? selected.count - navPoints.count
            : GPXGeometry.namedCount(selected) - GPXGeometry.namedCount(navPoints)
        // Track via-points are shape, not stops → HUD presents start→finish.
        plan.isTrack = (route.kind == .track)
        plan.isFromLibrary = true
        plan.libraryRouteId = route.id
        return plan
    }

    /// Draft a save of the live plan to Saved routes, so a route planned at
    /// home can be started later from the library. Every point is kept, the live
    /// "Current location" origin included — as a fixed point at the latest
    /// fix, named after the place (reverse geocode; coordinates offline).
    /// A rider who doesn't want it removes it from the plan first.
    /// Skipped for a plan launched FROM the library (`isFromLibrary`).
    /// Saving the same plan again (stops edited, a pin got its real name)
    /// overwrites the entry it was saved to — re-reading the fix, so the
    /// saved origin follows the rider if they re-save elsewhere; if the
    /// rider deleted that entry, it is added anew.
    ///
    /// Two steps around the planner's name prompt: this one builds the
    /// route (the geocode is the slow part) and suggests a name — a custom
    /// one the plan was saved under before (typed, or renamed in the
    /// library), else the automatic `First → Last` of the points as they are
    /// now, so an old automatic name doesn't stick to changed stops;
    /// `commitPlanSave` stores it.
    /// `plan` is returned and held strongly, so a Start/Cancel during the
    /// geocode doesn't lose what the rider asked to save.
    func draftPlanSave() async -> (plan: PlannedRoute, route: SavedRoute, suggestedName: String)? {
        guard let plan = plannedRoute, !plan.isFromLibrary else { return nil }
        var here: CLLocationCoordinate2D?
        var hereName: String?
        if let origin = plan.waypoints.first(where: \.isCurrentLocation) {
            let coord = locationService.lastFix?.coordinate ?? origin.coordinate
            here = coord
            if MapProvider.current == .google, let google = await GooglePlaces.placeName(coord) {
                hereName = google.name
            } else if MapProvider.current == .google, !GoogleMaps.paused {
                hereName = nil
            } else {   // Apple, or Google refused
                let placemark = try? await CLGeocoder().reverseGeocodeLocation(
                    CLLocation(latitude: coord.latitude, longitude: coord.longitude)).first
                hereName = placemark?.name ?? placemark?.locality
            }
        }
        guard let route = SavedRoute.fromPlan(
                  plan.waypoints,
                  roadDistanceMeters: plan.isComputed ? plan.totalDistanceMeters : nil,
                  currentLocation: here,
                  currentLocationName: hereName)
        else { return nil }
        let previous = savedRoutesStore.routes.first { $0.id == plan.savedRouteId }
        return (plan, route, previous?.customName ?? route.name)
    }

    /// Store a `draftPlanSave` route under the rider's name (blank → the
    /// automatic one).
    @discardableResult
    func commitPlanSave(_ route: SavedRoute, named name: String, for plan: PlannedRoute) -> SavedRoute {
        let saved = savedRoutesStore.save(route, named: name, replacing: plan.savedRouteId)
        plan.savedRouteId = saved.id
        return saved
    }

    /// Every route of a leg ran on `road`, closed to motorcycles. If the ban
    /// list knows a legal road beside it (`MotorcycleBans.Detour`), add that
    /// point as a stop in the leg it lies on. True if one was added; false:
    /// no detour known, a track, or no leg left to put it in (a leg that
    /// already starts or ends at the detour is skipped, so each insert
    /// shrinks the legs it can go into: no loop, and a round trip over the
    /// same bridge gets one stop per crossing). A stop whose route then fails
    /// again stays in the plan next to the error: it shows what was tried.
    private func addDetourStop(past road: String, to plan: PlannedRoute, legs: Set<UUID>) async -> Bool {
        guard !plan.isTrack,
              let detour = await MotorcycleBans.current()?.detour(for: road),
              plannedRoute === plan else { return false }
        let dirty = Set(plan.legs.indices.filter { legs.contains(plan.legs[$0].id) })
        guard let leg = plan.legForDetour(detour.coordinate, among: dirty) else { return false }
        // A shortcut's own plan is recognised by its stop ids: keep it its own.
        let own = ownPlanStaged
        plan.addWaypoint(Waypoint(name: detour.name, coordinate: detour.coordinate), at: leg + 1)
        if own { shortcutStopIds = plan.waypoints.map(\.id) }
        return true
    }

    /// Recompute the given dirty legs of `plan` (defaults to the live
    /// `plannedRoute`). Tracks `recomputingLegs` for the UI spinner and
    /// surfaces failures into `planError`.
    ///
    /// The `plan` argument is captured strongly and `RoutingService`
    /// mutates it AFTER each `await calculateLeg(...)` — a network round
    /// trip of ~1 s per leg. If the rider cancels planning (or starts a
    /// different plan) while that is in flight, the task resumes and
    /// writes into a `PlannedRoute` that is no longer `plannedRoute`.
    /// That object is still `@Observable` and still has the SwiftUI
    /// observers registered by the Stops `List`, so the late write fires
    /// an observation change into a view SwiftUI has already begun
    /// tearing down — the "Invalid Number Of Items In Section" abort
    /// reported from TestFlight on 1.0.3.
    ///
    /// The guard is to stop as soon as the plan is no longer live.
    /// Checked BOTH before and after the await: before, so an already
    /// stale call never starts; after, because that is the window the
    /// crash actually lands in.
    func recomputeDirtyLegs(_ dirty: Set<Int>, in plan: PlannedRoute? = nil) async {
        guard let plan = plan ?? plannedRoute, !dirty.isEmpty else { return }
        // Identity, not equality — `PlannedRoute` is a reference type and
        // this asks "is this still the plan the UI is bound to?".
        guard plannedRoute === plan else { return }
        let run = UUID()
        recomputes[run] = dirty
        defer { recomputes[run] = nil }
        let preferences = navigationStore.routePreferences
        // The stops can be edited during the wait: by id (see `recompute`).
        let dirtyLegs = Set(dirty.filter { plan.legs.indices.contains($0) }.map { plan.legs[$0].id })
        do {
            try await routingService.recompute(
                plan,
                dirtyLegIndices: dirty,
                preferences: preferences,
                // Stop writing into the plan the moment it stops being the
                // live one — checked inside the per-leg loop, so a cancel
                // mid-recompute abandons the remaining legs instead of
                // mutating a detached @Observable the UI is tearing down.
                isStillLive: { [weak self] in self?.plannedRoute === plan }
            )
            // The rider may have cancelled while the legs were computing.
            // Publishing `planError`/clearing it would mutate state the
            // torn-down planning UI is still observing.
            // Nor may one a preference change has replaced clear its error.
            guard plannedRoute === plan, plan.preferences == preferences else { return }
            planError = nil
        } catch {
            guard plannedRoute === plan else { return }
            // Only closed roads on offer, and the list knows a way past: add
            // it as a stop and route again. No loop: a leg that already touches
            // the detour is never picked again (`legForDetour`), so a round trip
            // over the bridge gets one stop per crossing and then stops.
            if case RoutingError.onlyRoadsClosedToMotorcycles(let road) = error,
               await addDetourStop(past: road, to: plan, legs: dirtyLegs) {
                // Every leg still without a route, not only the two new halves:
                // a first pass that threw left the others unrouted too.
                recomputes[run] = nil   // the legs of the first pass are no longer all busy
                await recomputeDirtyLegs(Set(plan.legs.indices.filter { !plan.legs[$0].isComputed }), in: plan)
                return
            }
            planError = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            // A shortcut's navigation with no route can't start: drop its
            // request, or it would hold the wakelock and every later
            // automation would answer "Already starting".
            if ownPlanStaged, pendingRideRequest == .navigate {
                // Its connect still running (rider not looking): drop the plan
                // too, or it blocks the bike's automation ("A planned route…").
                if shortcutConnect {
                    // and its connect: a dash with no ride and no message
                    // after "Starting navigation" is worse than none.
                    switch bikeLink.state {
                    case .connecting, .handshaking: bikeLink.disconnect()
                    default: break
                    }
                    cancelPlanning()
                } else {
                    pendingRideRequest = nil
                }
            }
        }
    }

    /// The Route preferences sheet closed: ask for the staged plan's routes
    /// again, but only if a preference really changed. (Closing it unchanged
    /// used to spend a request per leg and could run into Apple's limit.)
    func routePreferencesClosed() {
        guard let plan = plannedRoute, let asked = plan.preferences,
              asked != navigationStore.routePreferences else { return }
        Task { await recomputeDirtyLegs(plan.allLegIndices, in: plan) }
    }

    /// The staged plan has legs without a route and nothing is asking for them.
    var planNeedsRetry: Bool {
        guard let plan = plannedRoute, plan.preferences != nil else { return false }   // nil: not asked yet
        return recomputingLegs.isEmpty && !plan.isReady(for: navigationStore.routePreferences)
    }

    /// "Try again" on such a plan: only the missing legs. An armed start
    /// (Connect & start, a widget) goes on once they are there.
    func retryMissingRoutes() {
        guard planNeedsRetry, let plan = plannedRoute else { return }
        let missing = Set(plan.legs.indices.filter { !plan.legs[$0].isComputed })
        Task { await recomputeDirtyLegs(missing.isEmpty ? plan.allLegIndices : missing, in: plan) }
    }

    /// Last planning/recompute error, surfaced in the planning UI.
    var planError: String? = nil

    // MARK: - Shared-destination entry ("Share to TripperDash++")

    /// A label from a shared link we couldn't geocode: the picker opens Search
    /// pre-filled with it (and `note` above the results), so the rider can
    /// finish the lookup manually. Cleared once consumed.
    struct PendingSearch: Equatable {
        let query: String
        var note: String? = nil
    }
    var pendingSearch: PendingSearch? = nil

    /// A share that arrived mid-ride, parked (latest wins) until the picker
    /// is back and replays it through `beginPlanningFromShared`. Staging
    /// during a ride would be wiped by the next `stopNavigation()`.
    var pendingShare: ShareResolution? = nil

    private var rideActive: Bool { activeNavigator.isNavigating || isFreeRiding }

    /// Parks a share if a ride is running, or if a replayed one would replace a
    /// plan the rider started while it was looked up (that one just waits again:
    /// it was announced when first parked).
    /// A share waits while a ride is on; a replayed one also while a plan is open.
    nonisolated static func parksShare(rideActive: Bool, replay: Bool, hasPlan: Bool) -> Bool {
        rideActive || (replay && hasPlan)
    }

    private func parkIfBusy(_ share: ShareResolution, replay: Bool) -> Bool {
        guard Self.parksShare(rideActive: rideActive, replay: replay, hasPlan: plannedRoute != nil) else {
            return false
        }
        if rideActive {
            pendingSearch = nil   // older than this share
            mapViewSource.showNotice(DashNotice(text: "Share saved for later", level: .info, duration: 5))
        }
        pendingShare = share
        return true
    }

    /// Pre-fill the planner from a resolved shared payload (Google/Apple
    /// Maps "Share to TripperDash++"). Coordinates → staged `PlannedRoute`
    /// exactly like a saved-route import (origin = live location, shared
    /// stops as waypoints). A name-only payload (Google frequently shares a
    /// place name with NO coordinates) is first geocoded via MKLocalSearch
    /// and, if that lands, routed to directly; only if geocoding fails do we
    /// fall back to `pendingSearch` so the rider can finish by hand.
    /// Returns whether anything actionable was staged.
    @discardableResult
    func beginPlanningFromShared(_ resolution: ShareResolution, replay: Bool = false) async -> Bool {
        // Nothing actionable: leave a parked share alone.
        guard resolution != .empty else { return false }
        if parkIfBusy(resolution, replay: replay) { return true }
        // Latest wins: a share handled now supersedes one parked earlier
        // (e.g. the ride ended under an open sheet, then the rider shared again).
        pendingShare = nil
        switch resolution {
        case .empty:
            return false

        case .searchHint(let hint):
            // Try to turn the bare label into a real routed destination
            // before falling back to the manual search field.
            if let dest = await geocodeSharedName(hint) {
                stagePlan(to: [Waypoint(name: dest.name,
                                        addressLine: dest.addressLine,
                                        coordinate: dest.coordinate,
                                        isCurrentLocation: false)], replay: replay)
                return true
            }
            pendingSearch = PendingSearch(query: hint)
            return true

        case .waypoints(var resolved):
            // Launched cold by the share, location has only just started:
            // wait for a fix so a route starting at the rider (e.g. Home)
            // drops that first stop below instead of keeping a 0 m leg. Before
            // the cap, which is the engine's.
            await waitForFirstFix()
            // A name-only stop (Google's route share carries daddr=<place name>
            // with no coords) is looked up first. Bias each lookup to the
            // previous located stop (or the live fix) so an ambiguous name
            // resolves near the route.
            var lastCoord = locationService.lastFix?.coordinate
            for i in resolved.indices {
                if resolved[i].coordinate == nil, let name = resolved[i].name, !name.isEmpty,
                   let dest = await geocodeSharedStop(name, near: lastCoord) {
                    resolved[i].coordinate = dest.coordinate
                    resolved[i].name = dest.name
                    resolved[i].addressLine = dest.addressLine
                }
                lastCoord = resolved[i].coordinate ?? lastCoord
            }
            // Google's saddr is the rider's own start; if the first stop is
            // essentially the live fix, drop it so stagePlan's origin isn't
            // duplicated. Otherwise keep every shared stop.
            if resolved.count >= 2, let start = resolved[0].coordinate,
               let fix = locationService.lastFix?.coordinate, Self.isSameSpot(start, fix) {
                resolved.removeFirst()
            }
            // What is parked if a ride started meanwhile: the replay looks up
            // only what is still missing.
            let lookedUp = ShareResolution.waypoints(resolved)
            let leftOut: [String]
            switch SharedRouteDecision.decide(resolved) {
            case .nothing:
                return false
            case .search(let destination):
                if parkIfBusy(lookedUp, replay: replay) { return true }
                // Search opens for the destination, never a route to the stop
                // before it. The note says so, and whether other stops are lost.
                pendingSearch = PendingSearch(query: destination, note: resolved.count > 1
                    ? "Couldn't find “\(destination)”, the destination of the shared route. Pick it here, then add the route's other stops again."
                    : "Couldn't find “\(destination)” from the shared link. Pick it here.")
                return true
            case .plan(let names):
                leftOut = names
            }

            // A long Kurviger route (kurv.gr/LbLaJ: 50 points) is one
            // MKDirections call per leg and Apple throttles them: thin it like
            // a GPX track. `reduce` keeps named points (Kurviger's real stops;
            // parseKurviger leaves shaping points unnamed) unless there are too
            // many of them to plan.
            var dropped = 0
            if resolved.count > RoutePoint.navigableCap {
                let located = resolved.compactMap { r in r.coordinate.map { RoutePoint(coordinate: $0, name: r.name) } }
                let kept = GPXGeometry.reduce(located, cap: RoutePoint.navigableCap, hardCap: MapProvider.current == .google)
                resolved = kept.map { ResolvedWaypoint(coordinate: $0.coordinate, name: $0.name) }
                // Apple: usually only shaping points go, which is no news.
                dropped = MapProvider.current == .google ? located.count - kept.count
                    : GPXGeometry.namedCount(located) - GPXGeometry.namedCount(kept)
            }
            var stops: [Waypoint] = []
            for r in resolved {
                guard let c = r.coordinate else { continue }   // in `leftOut`
                stops.append(Waypoint(name: r.name?.isEmpty == false ? r.name! : "Stop \(stops.count + 1)",
                                      addressLine: r.addressLine,
                                      coordinate: c,
                                      isCurrentLocation: false))
            }
            stagePlan(to: stops, replay: replay, droppedStops: dropped, missingStops: leftOut, parking: lookedUp)
            return true
        }
    }

    /// A whole route handed over: a GPX file opened from another app or a
    /// Calimoto link. Added to Saved routes like Import GPX, then staged
    /// like a Shortcuts saved-route ride (joined at the nearest point when
    /// that skips a real part). Mid-ride it is only saved.
    func importSharedRoute(_ load: () async throws -> SavedRoute) async {
        let route: SavedRoute
        do {
            route = savedRoutesStore.add(try await load())
        } catch {
            shareLog.error("shared route import failed: \(error.localizedDescription, privacy: .public)")
            mapViewSource.showNotice(DashNotice(text: "Couldn't import the route", level: .warning, duration: 5))
            sharedImportError = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            return
        }
        shareLog.info("imported shared route points=\(route.points.count, privacy: .public)")
        await waitForFirstFix()
        guard !rideActive else {
            pendingShare = nil   // latest wins here too
            mapViewSource.showNotice(DashNotice(text: "Route saved to Saved routes", level: .info, duration: 5))
            return
        }
        let decision = RouteStartPlanner.analyze(points: route.points,
                                                 riderLocation: locationService.lastFix?.coordinate)
        guard let plan = savedRoutePlan(route,
                                        mode: decision.shouldPrompt ? .fromNearest : .fromFirst,
                                        nearestIndex: decision.nearestIndex) else { return }
        plannedRoute = plan
        pendingSearch = nil
        pendingShare = nil   // latest wins, as in beginPlanningFromShared
        Task { await recomputeDirtyLegs(plan.allLegIndices, in: plan) }
    }

    /// Why the last GPX / Calimoto import failed, or that a share held no
    /// place or route; the picker shows it as an alert (the dash notice
    /// alone is unseen with no bike connected).
    var sharedImportError: String? = nil

    /// Two coordinates within 150 m of each other (used to detect that a
    /// shared route's start point is just the rider's current location, or
    /// that a widget Fuel station already is the next stop).
    private static func isSameSpot(_ a: CLLocationCoordinate2D,
                                   _ b: CLLocationCoordinate2D) -> Bool {
        let la = CLLocation(latitude: a.latitude, longitude: a.longitude)
        let lb = CLLocation(latitude: b.latitude, longitude: b.longitude)
        return la.distance(from: lb) < 150
    }

    /// Give a fix that isn't there yet up to 3 s, for callers launched
    /// cold (the picker starts location only as it appears): a shared
    /// route, or a Shortcuts intent, so a route is joined where the rider
    /// is rather than at its start. In the same 3 s Google gets ready for a
    /// rider who chose it: read `MapProvider.current` only after this.
    private func waitForFirstFix() async {
        // ponytail: polls up to 3 s; an async first-fix API on LocationService if more callers need one
        func fresh() -> Bool { (locationService.lastFix.map { -$0.timestamp.timeIntervalSinceNow < 30 }) ?? false }
        let ends = ContinuousClock.now.advanced(by: .seconds(3))
        await GoogleMaps.waitUntilReady()
        while !fresh(), !Task.isCancelled, ContinuousClock.now < ends {
            try? await Task.sleep(for: .milliseconds(100))
        }
    }

    /// Widget and Shortcuts starts still waiting for a fix, for Google or for
    /// the fuel search; a start no longer in it gives up.
    @ObservationIgnored private var waitingStarts: Set<UUID> = []
    /// Only for the rider's own Stop, Cancel or dash Exit. The app's own
    /// `stopFreeRide()` / `cancelPlanning()` make room for a start or clean up
    /// after one; another start still waiting must survive them.
    func cancelWaitingStarts() { waitingStarts = [] }
    private static let startCancelledReply = "Ride cancelled."

    /// `waitForFirstFix` for a start; false: the rider stopped it meanwhile.
    private func waitToStart() async -> Bool {
        let start = UUID()
        waitingStarts.insert(start)
        await waitForFirstFix()
        return waitingStarts.remove(start) != nil
    }

    /// A shared stop's name to a place. A Google place share starting with a
    /// Plus Code is the exact spot: the address after it only fixes the area
    /// (a search for the address alone can land on another place).
    func geocodeSharedStop(_ name: String, near: CLLocationCoordinate2D?) async -> Destination? {
        let search = LocalSearchService()
        guard let (code, rest) = SharedDestinationResolver.splitPlusCode(name) else {
            return await search.geocode(name, near: near)
        }
        // A business Apple doesn't know: the town after the first comma still fixes the area.
        var area = await search.geocode(rest, near: near)
        if area == nil, let comma = rest.firstIndex(of: ",") {
            area = await search.geocode(String(rest[rest.index(after: comma)...]), near: near)
        }
        guard let area else { return nil }
        guard let spot = SharedDestinationResolver.recoverPlusCode(code, near: area.coordinate) else { return area }
        let title = rest.split(separator: ",").first.map { $0.trimmingCharacters(in: .whitespaces) } ?? rest
        return Destination(name: title, addressLine: rest, coordinate: spot)
    }

    /// Geocode a shared place label into a routable destination, biased to
    /// the rider's current location so an ambiguous name resolves nearby.
    private func geocodeSharedName(_ name: String) async -> Destination? {
        let near = locationService.lastFix?.coordinate
        return await LocalSearchService().geocode(name, near: near)
    }

    /// Stage a `PlannedRoute` from the live location through the given stops
    /// and kick off leg routing. Shared by the coordinate and geocoded-name
    /// paths so both behave identically.
    private func stagePlan(to stops: [Waypoint], replay: Bool = false, droppedStops: Int = 0,
                           missingStops: [String] = [], parking whole: ShareResolution? = nil) {
        let shared = whole ?? ShareResolution.waypoints(stops.map { ResolvedWaypoint(coordinate: $0.coordinate, name: $0.name) })
        // A ride or a plan may have started while the shared name was geocoding.
        if parkIfBusy(shared, replay: replay) { return }
        let originCoord = locationService.lastFix?.coordinate
            ?? stops[0].coordinate
        let origin = Waypoint.currentLocation(originCoord)
        let plan = PlannedRoute(waypoints: [origin] + stops)
        plan.droppedStops = droppedStops
        plan.missingStops = missingStops
        plannedRoute = plan
        pendingSearch = nil
        Task { await recomputeDirtyLegs(plan.allLegIndices, in: plan) }
    }

    /// Handle a `tripperdash://` deep link (posted by the share extension
    /// after it resolves a payload, or a direct `geo:` / maps URL the OS
    /// routes to us). Resolves and stages a plan; a `tripperdash://quick`
    /// link from a home-screen widget runs `runWidgetAction` instead. The
    /// work runs in a `Task` because a short link may need a redirect
    /// follow.
    func handleIncomingURL(_ url: URL) {
        // Came in with a task (widget, share, Live Activity): "What's new"
        // waits for the next calm launch, not marked seen.
        WhatsNew.pending = false
        if url.scheme?.lowercased() == "tripperdash", (url.host ?? "").lowercased() == "quick" {
            let to = URLComponents(url: url, resolvingAgainstBaseURL: false)?
                .queryItems?.first(where: { $0.name == "to" })?.value ?? ""
            Task { await runWidgetAction(to) }
            return
        }
        // A real share (not the Live Activity's tripperdash://ride tap) replaces
        // an older failure still held for the picker.
        let isShare = url.scheme?.lowercased() != "tripperdash"
            || ["open", "plan", "search"].contains((url.host ?? "").lowercased())
        if isShare { sharedImportError = nil }
        // A GPX file from another app ("Open in", the .gpx document type).
        if url.isFileURL {
            Task {
                shareProgress = "Importing the shared route…"
                defer { shareProgress = nil }
                await importSharedRoute { try GPXImporter.importRoute(from: url) }
                // "Open in" copies into Documents/Inbox (not in place): ours to drop.
                if url.path.contains("/Inbox/") { try? FileManager.default.removeItem(at: url) }
            }
            return
        }
        // Our own scheme carries the already-resolved payload in the query
        // (coords/labels the extension extracted). Everything else is a
        // raw shared URL we resolve here.
        Task {
            // A Calimoto link (passed through raw by the extension) has no
            // coordinates: its full track is fetched and imported like a GPX.
            let isPassthrough = url.scheme?.lowercased() == "tripperdash"
                && (url.host ?? "").lowercased() == "open"
            let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            let shared: URL? = isPassthrough
                ? items.first(where: { $0.name == "url" })?.value.flatMap { URL(string: $0) }
                : url
            if let shared, SharedDestinationResolver.isCalimoto(shared) {
                shareProgress = "Importing the shared route…"
                defer { shareProgress = nil }
                await importSharedRoute { try await CalimotoImporter.importRoute(from: shared) }
                return
            }
            // A Google place can take ~5 s (its web page), plus the fix and
            // geocode waits: say so instead of a map where nothing happens.
            // shortcut: a second share mid-lookup clears it early; a counter if that matters.
            if isShare { shareProgress = "Finding the shared place…" }
            defer { shareProgress = nil }
            var unopened: URL?   // a short link whose address didn't open
            let follow: (URL) async -> URL? = {
                let target = await SharedDestinationResolver.followRedirect($0)
                if target == nil { unopened = $0 }
                return target
            }
            let resolution: ShareResolution
            if isPassthrough, let raw = shared {
                // Extension couldn't resolve the short-link under its
                // network sandbox and passed the raw maps URL through —
                // resolve it here (normal network, full redirect follow).
                shareLog.info("passthrough resolve raw=\(raw.absoluteString, privacy: .private)")
                resolution = await SharedDestinationResolver.resolve(
                    text: items.first(where: { $0.name == "text" })?.value, url: raw,
                    placeLocator: { await self.googlePlacePin($0) }, urlFollower: follow)
            } else if url.scheme?.lowercased() == "tripperdash" {
                resolution = SharedDeepLink.decode(url)
            } else {
                resolution = await SharedDestinationResolver.resolve(
                    text: nil, url: url, placeLocator: { await self.googlePlacePin($0) }, urlFollower: follow)
            }
            shareLog.info("resolution=\(String(describing: resolution), privacy: .private)")
            let staged = await beginPlanningFromShared(resolution)
            shareLog.info("beginPlanningFromShared staged=\(staged, privacy: .public)")
            // Never a silent dead end (e.g. a kurv.gr link that won't expand),
            // but only for real shares: tripperdash://ride (the Live Activity's
            // tap) just opens the app and decodes to .empty too.
            if !staged && isShare { sharedImportError = unopened.map { SharedDestinationResolver.unopenedMessage($0) }
                ?? "Couldn't find a place or route in this share." }
        }
    }


    /// Google's web page for a place shared by name; not during a ride (a full
    /// web map next to the dash stream), where the name is searched instead.
    func googlePlacePin(_ url: URL) async -> URL? {
        if rideActive { return nil }
        return await GooglePlaceLocator.locate(url)
    }

    // MARK: - Shortcuts / Siri (RideIntents.swift)

    /// A ride a Shortcuts / Siri intent or widget tap asked for, waiting for
    /// the link. `.freeRide` starts in `observeBikeLink`; `.navigate` rides on
    /// the staged `plannedRoute` and the picker starts it
    /// (`MapPickerView.consumeRideRequest`).
    enum ShortcutRideRequest { case freeRide, navigate }
    var pendingRideRequest: ShortcutRideRequest?
    /// Stop ids of the plan a shortcut staged. The staged plan is the
    /// shortcut's only while its stops still match: once the rider adds,
    /// removes or reorders one it's theirs, and shortcuts leave it alone.
    @ObservationIgnored private var shortcutStopIds: [UUID] = []
    /// A connect a shortcut started, which Stop Ride may cancel; a connect
    /// the rider started by hand is left alone.
    @ObservationIgnored private var shortcutConnect = false
    /// The link was brought up by the rider's own Connect and no ride has
    /// run on it since. The app's own Wi-Fi join (and any rejoin after a
    /// blip) fires a "joined the bike's Wi-Fi" automation, which must not
    /// turn the rider's session into a free ride.
    @ObservationIgnored private var handSession = false
    @ObservationIgnored private var hadStreamingIntent = false
    /// A connect the rider started (`connect(to:)` not from a shortcut);
    /// a reconnect after a drop isn't one.
    @ObservationIgnored private var handConnect = false
    /// How long one connect may hold the wakelock. Longer than
    /// the slowest connect that still succeeds (~150 s: a 15 s Wi-Fi join,
    /// then a shortcut's 8 tries of up to 15 s with 2 s between). Past it only
    /// something that never returns is left, e.g. a system "Join Wi-Fi?"
    /// dialog on a locked phone, and that must not keep the GPS on. The
    /// attempt itself goes on once the rider opens the app.
    static let connectHoldSeconds: TimeInterval = 180
    @ObservationIgnored private var connectHoldTask: Task<Void, Never>?
    @ObservationIgnored private var connectHoldExpired = false

    private func limitConnectHold() {
        endConnectHold()
        connectHoldTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(Self.connectHoldSeconds))
            guard !Task.isCancelled, let self else { return }
            connectLog.notice("Still connecting after \(Int(Self.connectHoldSeconds), privacy: .public) s — no longer keeping the phone awake for it")
            self.connectHoldExpired = true
            self.applyKeepAwake()
        }
    }

    private func endConnectHold() {
        connectHoldTask?.cancel()
        connectHoldTask = nil
        connectHoldExpired = false
    }
    /// No answer from the dash for this long on a `.connected` link: the app
    /// was suspended and the dash rebooted meanwhile (worst healthy RX gap
    /// measured: 3.5 s; the heartbeat drops it after ~10 s of silence anyway).
    static let silentLinkSeconds: TimeInterval = 10
    /// A `.reconnecting` drop at least this old means the bike was switched
    /// off and on (the dash boots for ~28 s after its AP is up), not a blip.
    static let bikeBackAfterSeconds: TimeInterval = 28

    private var ownPlanStaged: Bool {
        plannedRoute.map { $0.waypoints.map(\.id) == shortcutStopIds } ?? false
    }
    /// A plan the rider built or edited by hand is staged.
    var handPlanStaged: Bool { plannedRoute != nil && !ownPlanStaged }

    static let planStagedReply = "A route is planned. Start it or cancel it in TripperDash++."

    private var canConnect: Bool { bikeLink.demoMode || !savedBikes.bikes.isEmpty }

    /// Connect to the bike whose Wi-Fi the phone is on (the network that
    /// fired the automation), else the selected one, else the first saved
    /// bike, like the picker's Connect button without the chooser. Joining
    /// another saved bike would
    /// pull the phone off this one behind a "Join …?" dialog. ponytail: iOS
    /// often reads no SSID (`NEHotspotNetwork.fetchCurrent` nil), and then
    /// it's the selected bike; ask the rider if that bites with two bikes.
    private func connectSelectedBike() async {
        shortcutConnect = true
        if bikeLink.demoMode {
            bikeLink.connect()
            return
        }
        let ssid = await wifiJoiner.currentSSID()
        // Something else connected or cancelled during the lookup.
        guard shortcutConnect else { return }
        switch bikeLink.state {
        case .idle, .error: break
        default: shortcutConnect = false; return   // someone else connected
        }
        if let bike = savedBikes.bikes.first(where: { $0.ssid == ssid }) ?? savedBikes.selected ?? savedBikes.bikes.first {
            connect(to: bike, fromShortcut: true)
        }
    }

    /// The phone is on another saved bike's Wi-Fi than the link's: every dash
    /// is 192.168.1.1, so the reconnect handshakes as that bike instead.
    private func adoptCurrentBike() async {
        guard let ssid = await wifiJoiner.currentSSID(), ssid != bikeLink.ssid,
              let bike = savedBikes.bikes.first(where: { $0.ssid == ssid }) else { return }
        savedBikes.select(id: bike.id)
        bikeLink.ssid = bike.ssid
    }

    /// The bike came back while the app slept on a `.reconnecting` link:
    /// fresh budget (it may have run out meanwhile) and retry now. Marked as
    /// the shortcut's, so the wakelock holds and Stop Ride may cancel it.
    /// Never from a pre-join `.connecting`, which would handshake early.
    private func wakeSleepingReconnect() async {
        // Never re-pick the bike under a connect in flight (a hand connect
        // to another bike would then fail its SSID preflight).
        guard bikeLink.state == .reconnecting else { return }
        await adoptCurrentBike()
        guard bikeLink.state == .reconnecting else { return }
        shortcutConnect = true
        bikeLink.renewReconnectBudget()
        bikeLink.connect()
        applyKeepAwake()
    }

    /// A `.connected` link the dash stopped answering (see `silentLinkSeconds`).
    private func linkIsSilent() async -> Bool {
        guard bikeLink.state == .connected, let rx = await bikeLink.secondsSinceDashAnswered() else { return false }
        return rx > Self.silentLinkSeconds
    }

    private func freeRideDecision() async -> ShortcutPolicy.FreeRide {
        let silent = await linkIsSilent()
        // A drop shorter than a dash boot is a Wi-Fi blip, not the bike
        // switched off and on: the link comes back by itself.
        let bikeBack = bikeLink.state == .reconnecting
            && (bikeLink.secondsSinceDrop ?? 0) > Self.bikeBackAfterSeconds
        return ShortcutPolicy.freeRide(rideActive: rideActive,
                                       requestPending: pendingRideRequest != nil || pendingFollowTrack != nil,
                                       planStaged: plannedRoute != nil,
                                       link: bikeLink.state,
                                       shortcutConnect: shortcutConnect,
                                       handSession: handSession,
                                       linkSilent: silent,
                                       bikeBack: bikeBack,
                                       canConnect: canConnect)
    }

    /// Why "Start free ride" does nothing now, or nil when it would start
    /// one. Checked in the background, before the app is brought forward:
    /// a "joined the bike's Wi-Fi" automation fires again when the phone
    /// rejoins after a drop mid-ride, and that repeat must not open the app.
    func freeRideShortcutRefusal(_ decided: ShortcutPolicy.FreeRide? = nil) async -> String? {
        let decision: ShortcutPolicy.FreeRide
        if let decided { decision = decided } else { decision = await freeRideDecision() }
        return switch decision {
        case .alreadyRiding: "Already riding."
        case .alreadyStarting: "Already starting your ride."
        case .planStaged: "A planned route is in TripperDash++, so free ride wasn't started."
        case .handConnecting: "TripperDash++ is connecting to your bike, so free ride wasn't started."   // also a reconnect after a short Wi-Fi drop
        case .handConnected: "You connected to your bike in TripperDash++, so free ride wasn't started. Start it in the app."
        case .noBike: "Add your bike in TripperDash++ first."
        case .startNow, .waitForLink, .connect, .reconnect, .reconnectLink: nil
        }
    }

    /// "Start free ride", with the app in the foreground. Re-decides: the
    /// state may have changed while iOS asked to open the app. `decided`:
    /// a caller already in the foreground (a widget tap) decided once.
    func startFreeRideFromShortcut(_ decided: ShortcutPolicy.FreeRide? = nil) async {
        let decision: ShortcutPolicy.FreeRide
        if let decided { decision = decided } else { decision = await freeRideDecision() }
        switch decision {
        case .alreadyRiding, .alreadyStarting, .planStaged, .handConnecting, .handConnected, .noBike:
            return
        case .startNow:
            await startFreeRide()
        case .waitForLink:
            pendingRideRequest = .freeRide
            await wakeSleepingReconnect()
        case .reconnectLink:
            pendingRideRequest = .freeRide
            await adoptCurrentBike()
            await bikeLink.dropSilentLink()
        case .connect:
            pendingRideRequest = .freeRide
            await connectSelectedBike()
        case .reconnect:
            await connectSelectedBike()   // observeBikeLink resumes the ride on .connected
        }
    }

    /// `running`: the navigation the intent decided to redirect (nil = it
    /// decided to start one). Acting on any other ride is refused.
    func navigateFromShortcut(to dest: Destination, running: PlannedRoute?, riderOwned: Bool = false) async -> String {
        guard await waitToStart() else { return Self.startCancelledReply }
        let origin = Waypoint.currentLocation(locationService.lastFix?.coordinate ?? dest.coordinate)
        return await navigateFromShortcut(PlannedRoute(origin: origin, destination: .from(destination: dest)), running: running,
                                          riderOwned: riderOwned)
    }

    /// Ride a saved route, joining it at the nearest point when that skips
    /// a real part of it (the case where the app's Start asks).
    func navigateFromShortcut(to route: SavedRoute, running: PlannedRoute?) async -> String {
        guard await waitToStart() else { return Self.startCancelledReply }
        let decision = RouteStartPlanner.analyze(points: route.points,
                                                 riderLocation: locationService.lastFix?.coordinate)
        guard let plan = savedRoutePlan(route,
                                        mode: decision.shouldPrompt ? .fromNearest : .fromFirst,
                                        nearestIndex: decision.nearestIndex)
        else { return "That route has no points." }
        return await navigateFromShortcut(plan, running: running)
    }

    /// Why there is no route: what the rider can act on in the error's own
    /// words, anything else as "couldn't find".
    static func routeFailure(_ error: Error, _ dest: String) -> String {
        switch error {
        case RoutingError.onlyRoadsClosedToMotorcycles, RoutingError.throttled, is GoogleAPIError:
            return error.localizedDescription
        default:
            return "Couldn't find a route to \(dest)."
        }
    }

    /// Navigate `plan` (origin = live location). Mid-navigation it replaces
    /// the running route, like Edit route (a widget Fuel tap on an editable
    /// plan passes the running stops with the station first, so the rest of
    /// the ride stays); in free ride it ends the free ride and starts navigation;
    /// otherwise it stages the plan and connects, and the picker starts it.
    /// `riderOwned`: the rider is looking (a widget tap), so the staged plan
    /// is theirs from the start: a route that fails, even during the
    /// connect's first await, stays on screen with its error instead of the
    /// unattended teardown (plan and connect dropped).
    /// `legIndex`: the leg `plan` was built from (a Fuel stop); a stop
    /// reached during routing makes it stale, like Edit route's `isStale`.
    /// `label`: what the replies name, when not the final stop.
    private func navigateFromShortcut(_ plan: PlannedRoute, running: PlannedRoute?, riderOwned: Bool = false,
                                      legIndex: Int? = nil, label: String? = nil) async -> String {
        let dest = label ?? plan.waypoints.last?.name ?? "your destination"
        switch ShortcutPolicy.navigate(navigating: activeNavigator.isNavigating,
                                       arrived: activeNavigator.hasArrived,
                                       handPlanStaged: handPlanStaged,
                                       rideChanged: activeNavigator.plan !== running) {
        case .rideChanged:
            return "Your ride changed. Nothing was rerouted."
        case .handPlanStaged:
            return Self.planStagedReply
        case .finishingArrival:
            return "Just arrived. Try again in a moment."
        case .redirect:
            let nav = activeNavigator
            let isLive: @MainActor () -> Bool = {
                nav.plan === running && (legIndex == nil || nav.currentLegIndex == legIndex)
            }
            do {
                try await routingService.recompute(plan,
                                                   // Only the legs a carried-over plan (Fuel stop) lacks.
                                                   dirtyLegIndices: Set(plan.legs.indices.filter { !plan.legs[$0].isComputed }),
                                                   preferences: navigationStore.routePreferences,
                                                   timeout: ActiveNavigator.routeRequestTimeout,
                                                   isStillLive: isLive)
            } catch {
                return "\(Self.routeFailure(error, dest)) Your current route is unchanged."
            }
            guard isLive(), await nav.replacePlan(plan) else {
                return "Couldn't switch routes right now. Your current route is unchanged."
            }
            return "Rerouting to \(dest)."
        case .stage:
            if isFreeRiding {
                // Route first, like the redirect: ending the free ride for a
                // route that then fails would leave the dash with no map.
                do {
                    try await routingService.recompute(plan,
                                                       dirtyLegIndices: plan.allLegIndices,
                                                       preferences: navigationStore.routePreferences,
                                                       timeout: ActiveNavigator.routeRequestTimeout,
                                                       isStillLive: { [weak self] in self?.isFreeRiding == true })
                } catch {
                    return "\(Self.routeFailure(error, dest)) Free ride continues."
                }
                guard isFreeRiding, plan.isComputed else { return "Your ride changed. Nothing was started." }
                stopFreeRide()
            }
            pendingShare = nil   // this ride supersedes a share parked earlier
            plannedRoute = plan
            shortcutStopIds = riderOwned ? [] : plan.waypoints.map(\.id)
            if !plan.isComputed { Task { await recomputeDirtyLegs(plan.allLegIndices, in: plan) } }
            guard canConnect else { return "Route planned. Add your bike in TripperDash++ to start." }
            pendingRideRequest = .navigate
            switch bikeLink.state {
            case .idle, .error: await connectSelectedBike()
            case .connected:
                // The dash rebooted while the app slept: reconnect now
                // rather than send the route to a dead session.
                if await linkIsSilent() {
                    await adoptCurrentBike()
                    await bikeLink.dropSilentLink()
                }
            default: await wakeSleepingReconnect()
            }
            return "Starting navigation to \(dest)."
        }
    }

    /// Home-screen widget tap (`tripperdash://quick?to=home|work|free|fuel`):
    /// the same start paths as the Shortcuts actions, the app already in
    /// the foreground. Only a refusal or failure is shown (`widgetNotice`).
    /// `fuel` searches the nearest fuel station (along the route ahead while
    /// navigating, `LocalSearchService.nearestFuel`); mid-navigation (on an
    /// editable plan) it becomes the next stop and the rest of the route
    /// stays, otherwise it starts a navigation there like Home / Work.
    func runWidgetAction(_ to: String) async {
        // A new tap: an earlier tap's notice no longer applies.
        widgetNoticeClear?.cancel()
        widgetNotice = nil
        let reply: String?
        if to == "free" {
            // A deliberate tap: a link the rider brought up (or is bringing
            // up) by hand is theirs to ride; those refusals are for a
            // Wi-Fi-join automation.
            // Decided once: the app is already in the foreground.
            let decision = await freeRideDecision()
            switch decision {
            case .handConnected:
                await startFreeRide()
                reply = nil
            case .handConnecting:
                pendingRideRequest = .freeRide   // observeBikeLink starts it on .connected
                reply = nil
            default:
                reply = await freeRideShortcutRefusal(decision)
                if reply == nil { await startFreeRideFromShortcut(decision) }
            }
        } else if handPlanStaged && !activeNavigator.isNavigating {
            // Decided at the tap, like the intents: a Start the rider taps
            // during the fuel search must not then be redirected.
            reply = Self.planStagedReply
        } else {
            let running = activeNavigator.isNavigating ? activeNavigator.plan : nil
            // Before any await: a leg advance during the fuel search must
            // fail the isLive check, not move the leg this is applied to.
            let legIndex = activeNavigator.currentLegIndex
            var dest: Destination?
            let missing: String
            if let slot = QuickAccessSlot(rawValue: to) {
                dest = navigationStore.favorite(in: slot)?.asDestination
                missing = "\(slot.displayName) isn't set yet. Set it in Quick Access."
            } else if to == "fuel" {
                let start = UUID()
                waitingStarts.insert(start)
                await waitForFirstFix()
                if let fix = locationService.lastFix, -fix.timestamp.timeIntervalSinceNow < 30 {
                    do {
                        // Nearest along the route ahead while navigating. On an
                        // editable plan the station becomes the next stop, so only
                        // the current leg counts: one past the next stop would be
                        // ridden to first. ponytail: insert it in route order if
                        // riders want the whole plan searched.
                        let route: [CLLocationCoordinate2D] = !activeNavigator.isNavigating ? []
                            : running?.isEditableMidRide == true ? activeNavigator.legAheadCoordinates
                            : activeNavigator.routeAheadCoordinates
                        dest = try await LocalSearchService.nearestFuel(to: fix.coordinate, along: route)
                        missing = "No fuel station nearby."
                    } catch let e as GoogleAPIError {
                        missing = e.localizedDescription
                    } catch {
                        missing = "Couldn't search for fuel stations. Check your connection."
                    }
                } else {
                    missing = "No GPS fix yet. Try again in a moment."
                }
                guard waitingStarts.remove(start) != nil else {
                    showNotice(Self.startCancelledReply)
                    return
                }
            } else { return }
            if let dest {
                let said: String
                let ahead = running.map { PlannedRoute.remainingStops(of: $0, fromLegIndex: legIndex) } ?? []
                if to == "fuel", running?.isEditableMidRide == true,
                   let next = ahead.first, Self.isSameSpot(next.coordinate, dest.coordinate) {
                    // The next stop already is this station (a planned fuel
                    // stop): the rider is heading there, nothing to add.
                    said = "Rerouting to \(dest.name)."
                } else if to == "fuel", let running, running.isEditableMidRide,
                   let here = locationService.lastFix?.coordinate,
                   let wps = PlannedRoute.replacementWaypoints(
                       currentLocation: here,
                       stops: [Waypoint.from(destination: dest)] + ahead) {
                    // Mid-navigation the station becomes the next stop and the
                    // rest of the plan stays: the Edit route swap, untouched
                    // legs carried. ponytail: a track (or dense) plan isn't
                    // editable mid-ride, so there Fuel still replaces the whole
                    // route with a route to the station alone.
                    let plan = PlannedRoute(waypoints: wps)
                    PlannedRoute.carryComputedLegs(from: running, into: plan)
                    said = await navigateFromShortcut(plan, running: running, legIndex: legIndex, label: dest.name)
                } else {
                    said = await navigateFromShortcut(to: dest, running: running, riderOwned: true)
                }
                reply = said.hasPrefix("Starting navigation") || said.hasPrefix("Rerouting to") ? nil : said
            } else {
                reply = missing
            }
        }
        guard let reply else { return }
        showNotice(reply)
    }

    /// A short notice over the map for 6 s (a widget tap's refusal, a
    /// Google route that failed).
    func showNotice(_ reply: String) {
        widgetNotice = reply
        UIAccessibility.post(notification: .announcement, argument: reply)
        widgetNoticeClear?.cancel()
        widgetNoticeClear = Task { [weak self] in
            try? await Task.sleep(for: .seconds(6))
            guard !Task.isCancelled else { return }
            self?.widgetNotice = nil
        }
    }

    /// What a share is doing while the app resolves it, shown over the map.
    var shareProgress: String? {
        didSet { if let shareProgress { UIAccessibility.post(notification: .announcement, argument: shareProgress) } }
    }
    /// A widget tap's refusal or failure, shown for 6 s over the map.
    var widgetNotice: String?
    @ObservationIgnored private var widgetNoticeClear: Task<Void, Never>?

    /// "Stop ride": the same teardown as the dash's exit button or the
    /// app's hold-to-stop button, and drops a ride still waiting to start.
    func stopRideFromShortcut() -> String {
        let hadRequest = pendingRideRequest != nil || pendingFollowTrack != nil || !waitingStarts.isEmpty
        cancelWaitingStarts()
        let hadNavigate = pendingRideRequest == .navigate
        pendingRideRequest = nil
        let hadFollow = pendingFollowTrack != nil
        pendingFollowTrack = nil
        // Also stops a shortcut connect still looking up the Wi-Fi name.
        let ownConnect = shortcutConnect
        shortcutConnect = false
        // `pendingFollowTrack` isn't observed: let its wakelock go now.
        if hadFollow { applyKeepAwake() }
        // First: the ride branches below return, and a connect a shortcut
        // started for a ride (after a give-up) must not finish without one.
        switch bikeLink.state {
        case .connecting, .handshaking: if ownConnect { bikeLink.disconnect() }
        // A reconnect the shortcut only woke was there before it: keep it,
        // and let the wakelock go (`shortcutConnect` isn't observed).
        case .reconnecting: if ownConnect { applyKeepAwake() }
        default: break
        }
        if activeNavigator.isNavigating, let exit = activeNavigator.onExitNavRequested {
            exit()
            return "Navigation stopped."
        }
        if isFreeRiding {
            stopFreeRide()
            return "Free ride stopped."
        }
        // Not riding yet. Dropping the route a shortcut staged also disarms
        // the picker's armed navigation auto-start (it watches
        // `plannedRoute`), which may already have taken over the request. A
        // plan and a connect the rider started by hand are left alone.
        let ownPlan = ownPlanStaged
        guard hadRequest || ownPlan else {
            // A plan the rider built is theirs (its Start may be in its
            // 500 ms beat right now): left alone, and said so.
            return plannedRoute != nil ? "Your planned route in TripperDash++ was left as is." : "No ride in progress."
        }
        if ownPlan { cancelPlanning() }
        // A widget-staged plan is the rider's: only its connect is stopped.
        return ownPlan || plannedRoute == nil || !hadNavigate ? "Ride cancelled." : "Navigation won't start. Your planned route was left as is."
    }

    /// "How far to go?" — spoken by Siri, so whole words, no H:MM:SS.
    func rideStatusForShortcut() -> String {
        let imperial = dashNavSettings.units == .imperial
        let comma = dashNavSettings.decimalSeparator == .comma
        func dist(_ m: Double) -> String {
            RideStatsFormatting.distance(m, imperial: imperial, useCommaDecimal: comma)
        }
        func hm(_ seconds: Double) -> String {
            if seconds < 60 { return "less than a minute" }
            let f = DateComponentsFormatter()
            f.allowedUnits = seconds >= 3600 ? [.hour, .minute] : [.minute]
            f.unitsStyle = .full   // "1 hour, 5 minutes"
            var english = Calendar.current
            english.locale = Locale(identifier: "en")   // the dialog is English
            f.calendar = english
            return f.string(from: max(0, seconds)) ?? ""
        }
        if activeNavigator.isNavigating, activeNavigator.hasArrived {
            return "You've arrived."
        }
        if activeNavigator.isNavigating {
            let eta = Date().addingTimeInterval(activeNavigator.finalDestinationEtaSeconds)
            let name = activeNavigator.plan?.waypoints.last?.name ?? "your destination"
            return "\(dist(activeNavigator.finalDestinationRemainingDistance)) to \(name), "
                + "arriving at \(RideStatsFormatting.clock(eta, is24Hour: dashNavSettings.is24Hour))."
        }
        if isFreeRiding {
            let s = rideStats.stats
            return "Free ride: \(dist(s.distanceMeters)) in \(hm(s.elapsedSeconds))."
        }
        return "No ride in progress."
    }

    /// Exit planning mode and drop the staged plan.
    func cancelPlanning() {
        plannedRoute = nil
        recomputes = [:]
        planError = nil
        // A navigation a shortcut was starting is gone with its plan: let go
        // of its request and of a reconnect it woke (wakelock).
        if pendingRideRequest == .navigate { pendingRideRequest = nil }
        if shortcutConnect {
            shortcutConnect = false
            applyKeepAwake()
        }
    }

    /// Wire ActiveNavigator's reroute callback to our RoutingService
    /// and NavigationStore preferences. Done once, from `init`.
    private func wireNavigation() {
        // ETA-only refresh + an off-route reroute with no GPS course yet:
        // both read `.first` only (the best legal route), and a hard timeout —
        // MKDirections has none, and the dash shows "recalculating" for as
        // long as a reroute waits. (With a course, the reroute asks the
        // alternatives hook below to pick a road ahead.)
        activeNavigator.onRerouteRequested = { [weak self] origin, dest in
            guard let self else { return nil }
            do {
                let opts = try await self.routingService.calculate(
                    from: origin,
                    to: dest,
                    preferences: self.navigationStore.routePreferences,
                    alternates: false,
                    timeout: ActiveNavigator.routeRequestTimeout
                )
                return opts.first?.route
            } catch {
                return nil
            }
        }

        // Live-traffic reroute: hand the navigator Apple's full current
        // traffic-aware alternative set from the rider's live position.
        // The navigator's pure decision core compares the current
        // corridor against the fastest DISTINCT alternative and swaps
        // only when the saving clears the user's threshold.
        activeNavigator.onTrafficRoutesRequested = { [weak self] origin, dest in
            guard let self else { return [] }
            do {
                let opts = try await self.routingService.calculate(
                    from: origin,
                    to: dest,
                    preferences: self.navigationStore.routePreferences,
                    timeout: ActiveNavigator.routeRequestTimeout
                )
                return opts.compactMap(\.route)
            } catch {
                return []
            }
        }

        // Seed the navigator's traffic-reroute knobs from settings and
        // keep them in sync when the rider changes them mid-ride.
        activeNavigator.trafficRerouteEnabled = dashNavSettings.trafficRerouteEnabled
        activeNavigator.trafficRerouteSavingSeconds = dashNavSettings.trafficRerouteSavingSeconds
        observeTrafficRerouteSettings()
        observeStreamingIntent()

        // Final-destination arrival: keep the stream UP so the dash never
        // blinks out of projection. We DON'T tear the stream down or drop the
        // route/tile artefacts here anymore — the route + "arrived" state stay
        // on the live map through the HUD's dismiss beat, then MapPickerView's
        // finishArrival() swaps to free-ride IN PLACE (no stream restart). Only
        // the spoken arrival confirmation fires here.
        activeNavigator.onArrived = { [weak self] in
            guard let self else { return }
            // Spoken arrival confirmation. The ActiveNavLoop is still running
            // (stream up), but a `.critical` prompt pre-empts any lower-tier
            // guidance in flight. Gated on the voice setting like every other
            // prompt.
            if self.dashNavSettings.voiceEnabled {
                let lang = self.dashNavSettings.voiceLanguage
                self.voiceNavigator.speak(VoicePhrase.arrived(lang),
                                          language: lang.rawValue, priority: .critical)
            }
        }
    }

    /// Re-evaluate the wakelock whenever the ride intent flips — navigation
    /// stop, arrival, dash exit button. During `.reconnecting` `isStreaming`
    /// is already false, so a stop path that only calls `stopStreaming()`
    /// `if isStreaming` would otherwise leave the location wakelock held
    /// until the next link-state change (up to the 30 min reconnect budget).
    private func observeStreamingIntent() {
        withObservationTracking {
            _ = hasStreamingIntent
            _ = pendingRideRequest
        } onChange: { [weak self] in
            guard let self else { return }
            Task { @MainActor in
                // A ride ran on the rider's session: later rejoins are the
                // bike coming back, as for a shortcut's session.
                if self.hasStreamingIntent {
                    self.handSession = false
                    if self.pendingRideRequest == .navigate { self.pendingRideRequest = nil }
                } else if self.hadStreamingIntent, self.bikeLink.state == .connected {
                    // The rider ended the ride on a live link: a Wi-Fi blip
                    // the link rides out must not start it again. A bike
                    // switched off and on comes back silent or reconnecting,
                    // which ignore this.
                    self.handSession = true
                }
                self.hadStreamingIntent = self.hasStreamingIntent
                // Stopped or arrived while the link was down: there is no
                // stream teardown left to end the trip computer.
                if !self.hasStreamingIntent, !self.isStreaming, self.rideStats.state == .running {
                    self.rideStats.end()
                }
                if !self.hasStreamingIntent, !self.isStreaming { self.settleLiveActivity() }
                if !self.hasStreamingIntent, !self.isStreaming { self.screenShare.stop() }
                self.applyKeepAwake()
                self.applyGooglePause()
                self.observeStreamingIntent()
            }
        }
    }

    /// Keep the navigator's live-traffic-reroute knobs in sync with the
    /// user settings while a ride is in progress. Same self-re-registering
    /// `withObservationTracking` idiom as `observeCallStateToggle()`. Both
    /// the enable flag and the saving threshold are mirrored, so flipping
    /// the toggle or nudging the minutes stepper mid-ride takes effect on
    /// the next periodic check without restarting navigation.
    private func observeTrafficRerouteSettings() {
        withObservationTracking {
            _ = dashNavSettings.trafficRerouteEnabled
            _ = dashNavSettings.trafficRerouteSavingSeconds
        } onChange: { [weak self] in
            guard let self else { return }
            Task { @MainActor in
                self.activeNavigator.trafficRerouteEnabled = self.dashNavSettings.trafficRerouteEnabled
                self.activeNavigator.trafficRerouteSavingSeconds = self.dashNavSettings.trafficRerouteSavingSeconds
                self.observeTrafficRerouteSettings()
            }
        }
    }

    // MARK: - Call-state observer (incoming-call card on the dash)

    /// Owns the CallKit bridge for the app's lifetime. Held here (not a
    /// local) so the `CXCallObserver` inside keeps its delegate alive — a
    /// dropped observer silently stops delivering call events.
    @ObservationIgnored private var callObserver: CallStateObserver?

    // MARK: - Ride alerts (weather pill + speed cameras)

    /// Keyless weather provider for the dash weather pill. Owned for the
    /// app's lifetime so its URLSession persists across start/stop streaming
    /// (`clearWeather()` resets its throttle). Polled (throttled) from `navigatorIngest`
    /// using the rider's live position + the route-ahead polyline.
    @ObservationIgnored private let weatherService = WeatherAlertService()

    /// Guards against overlapping speed-camera prefetches when several
    /// route installs land close together (start + immediate reroute).
    @ObservationIgnored private var speedCameraPrefetchTask: Task<Void, Never>?
    @ObservationIgnored private var speedLimitPrefetchTask: Task<Void, Never>?
    /// Speed-limit ways loaded for this route (chunks merged), the chunk
    /// boxes they came from, and those plus the boxes still being fetched.
    @ObservationIgnored private var speedLimitLoaded = SpeedLimitData.empty
    @ObservationIgnored private var speedLimitLoadedBoxes: [SpeedLimitService.BBox] = []
    @ObservationIgnored private var speedLimitClaimed: [SpeedLimitService.BBox] = []
    /// `speedLimitLoaded` holds chunks not yet on the dash.
    @ObservationIgnored private var speedLimitInstallPending = false
    /// Speed-limit display mode when `observeSpeedLimitMode` last registered.
    @ObservationIgnored private var speedLimitModeSeen: DashNavSettings.SpeedLimitDisplay = .always

    /// Start observing system call state and forwarding it to the dash.
    /// Like the stock app, call changes become K1G
    /// `05 21`/`05 4D` bursts over the existing nav control plane. No-op
    /// when not connected (handled inside `BikeLink.sendCallState`), so it's
    /// safe to start once at launch and leave running for the whole session.
    private func wireCallObserver() {
        let obs = CallStateObserver(link: bikeLink)
        callObserver = obs
        obs.start()
        observeCallStateToggle()
    }

    /// Watch the `callStateEnabled` preference so that turning the card OFF
    /// while one is lit clears it on the dash immediately. We push a `.none`
    /// (which `BikeLink.sendCallState` lets through even when disabled) on
    /// the OFF transition. Turning it back ON does nothing here — the next
    /// real CallKit event re-syncs the live state. Same self-re-registering
    /// `withObservationTracking` idiom as `observeBikeLink()`.
    private func observeCallStateToggle() {
        withObservationTracking {
            _ = dashNavSettings.callStateEnabled
        } onChange: { [weak self] in
            guard let self else { return }
            Task { @MainActor in
                if self.dashNavSettings.callStateEnabled == false {
                    await self.bikeLink.sendCallState(.none)
                }
                self.observeCallStateToggle()
            }
        }
    }

    // MARK: - Device telemetry (phone status → dash heartbeat)

    /// Owns the live phone-status provider for the app's lifetime. Held
    /// here (not a local) so its battery-notification observers and the
    /// `NWPathMonitor` inside keep running — a dropped provider silently
    /// stops sampling and the heartbeat would freeze on stale values.
    @ObservationIgnored private var deviceTelemetry: DeviceTelemetry?

    /// Stand up the phone-status provider and hand `BikeLink` a `@Sendable`
    /// snapshot closure it can call once per heartbeat tick, so the phone's
    /// own status goes into the dash heartbeat, matching the stock app's
    /// 1 Hz status frames
    /// (battery / GPS / charging / signal). Always on — the stock app
    /// reports unconditionally and so do we; there's no user setting.
    /// Safe to call once at launch: the provider runs for the whole session
    /// and `BikeLink` only consults it while the heartbeat loop is alive
    /// (i.e. while connected).
    private func wireDeviceTelemetry() {
        let tele = DeviceTelemetry(location: locationService)
        deviceTelemetry = tele
        tele.start()
        // `snapshot()` is main-actor isolated; the closure stays valid for
        // the whole session.
        bikeLink.telemetryProvider = { @Sendable [weak tele, weak self] in
            // Rides the 1 Hz heartbeat: the fallback check for the dash
            // now-playing card (first tick = right after connect; later
            // ticks catch Music app notifications that came late or never
            // in the background). Fire-and-forget, sends only on change.
            await self?.syncDashMusic()
            guard let tele else { return .placeholder }
            return await tele.snapshot()
        }
    }

    /// Push the Music app's song / play state to the dash now-playing card
    /// on every Music app change. The 1 Hz fallback check and the push
    /// after each connect ride the heartbeat (`wireDeviceTelemetry`).
    private func wireDashMusic() {
        dashMediaControl.onChange = { [weak self] in self?.syncDashMusic() }
    }

    /// Snapshot the Music app (nil without the media-library permission;
    /// never prompts) and let `BikeLink.sendMusic` send what changed.
    func syncDashMusic() {
        let now = dashMediaControl.nowPlaying()
        Task { await bikeLink.sendMusic(now) }
    }

    /// Route decoded dash joystick events to app behaviour. Runs once at
    /// launch; `BikeLink` invokes `onButton` on the main actor after it has
    /// already sent the wire ack.
    ///
    /// The dash sends CONTEXT-DEPENDENT codes (it knows which of its own
    /// screens is up), so each maps to a semantic action rather than a raw
    /// stick direction. Confirmed from on-bike captures 2026-08-11:
    ///   Map screen:
    ///     RIGHT → zoom in    LEFT → zoom out
    ///     DOWN  → reserved    CLICK → reserved (Phase 3 on-map menu)
    ///   Now-playing screen (same stick, different codes):
    ///     nextTrack → skip forward   prevTrack → skip back
    ///     playPause → toggle (0x05)   volumeUp / volumeDown → ±1/16 (0x06 / 0x07)
    ///   In-menu:
    ///     removeWaypoint → skip the upcoming intermediate stop
    ///     exitNav        → end the whole ride (same as the app's hold-to-stop)
    ///
    /// The dash handles "open menu" and the "up" that opens it locally and
    /// never sends them to the phone, so there is nothing to wire for those.
    private func wireDashButtons() {
        bikeLink.onButton = { [weak self] button in
            guard let self else { return }
            switch button {
            case .right:
                self.mapViewSource.applyZoomButton(zoomIn: true)
            case .left:
                self.mapViewSource.applyZoomButton(zoomIn: false)
            case .down, .click:
                // Reserved — no action yet (see Phase 3 menu idea).
                break
            case .nextTrack:
                self.dashMediaControl.skipToNext()
            case .prevTrack:
                self.dashMediaControl.skipToPrevious()
            case .playPause:
                self.dashMediaControl.togglePlayPause()
            case .volumeUp:
                self.dashMediaControl.changeVolume(up: true)
            case .volumeDown:
                self.dashMediaControl.changeVolume(up: false)
            case .removeWaypoint:
                Task { await self.activeNavigator.skipCurrentLeg() }
            case .exitNav:
                self.cancelWaitingStarts()
                if self.activeNavigator.isNavigating {
                    self.activeNavigator.onExitNavRequested?()
                } else {
                    self.stopFreeRide()   // also the ride after an arrival; no-op when not riding
                }
            }
        }
    }

    /// Forward GPS fixes into ActiveNavigator. Called from the picker
    /// once per LocationService update.
    func navigatorIngest(_ fix: Fix) {
        // Top up the rolling tile-bake window. Throttled inside
        // MapViewSource so we don't hammer URLSession on every fix.
        mapViewSource.extendTileCache(near: fix.coordinate)
        // Re-evaluate the Auto map style (sun position). Throttled to
        // ~60 s — far coarser than the GPS fix rate, fine for the sun.
        maybeUpdateMapStyle(fix)
        // Ride-relevant weather, throttled inside the service (≥5 min,
        // sooner after moving to a new ~1 km grid cell). Only while
        // navigating with the toggle on; otherwise the
        // pill is cleared so a stale warning doesn't linger.
        refreshWeather(at: fix.coordinate)
        keepReconnectingWhileRiding(fix)
        Task { @MainActor in
            await activeNavigator.ingest(fix: fix)
        }
    }

    /// The dash is gone but the bike rides on: count the reconnect budget
    /// from the last fix at riding speed, not from the drop. Giving up ends
    /// the wakelock and the trip, and that must not happen on the road. A
    /// parked bike (or a rider walking off, or driving off in a car later:
    /// `RideWithoutDash`) still ends 30 min after the ride.
    private func keepReconnectingWhileRiding(_ fix: Fix) {
        guard bikeLink.state == .reconnecting, hasStreamingIntent else { return }
        var ride = rideWithoutDash ?? RideWithoutDash(since: Date(timeIntervalSinceNow: -(bikeLink.secondsSinceDrop ?? 0)))
        let counts = ride.counts(fix)
        rideWithoutDash = ride
        guard counts, fix.timestamp.timeIntervalSince(budgetRenewedAt) >= 60 else { return }
        budgetRenewedAt = fix.timestamp
        bikeLink.renewReconnectBudget()
    }
    @ObservationIgnored private var budgetRenewedAt = Date.distantPast
    /// From the first fix after a drop until the dash is back or given up on.
    @ObservationIgnored private var rideWithoutDash: RideWithoutDash?

    /// Poll the weather service (throttled) and push the result into the
    /// renderer's weather pill. No-op + cleared pill when the rider has
    /// turned Weather alerts off or is not navigating.
    private func refreshWeather(at position: CLLocationCoordinate2D) {
        // Navigation only: weather is sampled along the route ahead, and a
        // free ride has none (the one fix that still arrives after Stop
        // must not poll or paint).
        guard dashNavSettings.weatherAlertsEnabled, activeNavigator.isNavigating else {
            if mapViewSource.weatherAlert != nil {
                mapViewSource.setWeatherAlert(nil)
            }
            return
        }
        let ahead = activeNavigator.routeAheadCoordinates
        Task { @MainActor [weak self] in
            guard let self else { return }
            let alert = await self.weatherService.refresh(position: position, routeAhead: ahead)
            // Re-check the toggle: the rider may have flipped it OFF during
            // the await, in which case we must NOT paint a stale pill. Same
            // for navigation: a fetch that lands after Stop must not paint
            // its along-route pill onto the free-ride map.
            let paint = self.dashNavSettings.weatherAlertsEnabled
                && self.activeNavigator.isNavigating
            self.mapViewSource.setWeatherAlert(
                paint ? alert : nil,
                imperial: self.dashNavSettings.units == .imperial
            )
        }
    }

    /// End-of-navigation weather reset: drop the pill and the service's
    /// cached alert and throttle. Called when navigation stops or arrives
    /// and when a free ride starts, so no ride inherits another's pill (or
    /// its span on the progress bar) and the next navigation polls at once.
    func clearWeather() {
        mapViewSource.setWeatherAlert(nil)
        weatherService.reset()
    }

    /// Prefetch speed cameras + average-speed sections along `route` and
    /// hand them to the renderer and the nav loop. Best-effort: a failed or
    /// empty fetch just leaves the map without markers. No-op (and the
    /// existing markers cleared) when both the camera and the road-hazard
    /// layers are off.
    ///
    /// `extending: false` (nav start, toggle re-enabled) starts the ride's
    /// set from scratch. `extending: true` (reroute, leg advance, alt
    /// switch — the route-changed hook) fetches only when the new route
    /// leaves the area already covered, and MERGES the result, so the
    /// cameras and sections of a new road or the next leg show up too.
    func prefetchSpeedCameras(for route: MKPolyline, extending: Bool = false) {
        let coords = route.coordinateList()
        guard coords.count >= 2 else { return }
        let routeBox = SpeedCameraService.boundingBox(of: coords, bufferMeters: 0)
        // The hazards fetched are shown along this route only.
        hazardRoute = coords
        // The hazards come per route piece, on every path out of here (after
        // a fresh start's reset): only the pieces not yet fetched.
        defer { prefetchHazardPieces() }
        if extending, speedCameraCoverage.contains(where: { $0.contains(routeBox) }) {
            installRoadHazards()
            return
        }
        if !extending {
            speedCameraPrefetchTask?.cancel()
            speedCameraGeneration += 1
            speedCameraData = .empty
            speedCameraCoverage = []
        }
        // Re-match to the new route now, not only when a fetch lands (it may
        // never): no triangles of the last ride or of the old route.
        installRoadHazards()
        guard dashNavSettings.speedCamerasEnabled || !shownHazardKinds.isEmpty else {
            speedCameraGeneration += 1
            speedCameraData = .empty
            speedCameraCoverage = []
            mapViewSource.setSpeedCameras([])
            activeNavLoop?.setSpeedCameras([])
            activeNavLoop?.setSpeedSections([])
            return
        }
        let box = SpeedCameraService.boundingBox(of: coords,
                                                 bufferMeters: SpeedCameraService.corridorBufferMeters)
        // Cameras off: this query has nothing else (the hazards come per
        // piece). (Install first: cameras turned off mid-ride must leave the map.)
        if !dashNavSettings.speedCamerasEnabled {
            installRideAlerts()
            return
        }
        // Claimed up front so the hook firing right after nav start (same
        // route) doesn't queue a duplicate fetch of the same corridor.
        speedCameraCoverage.append(box)
        let generation = speedCameraGeneration
        // Extending fetches don't cancel each other (or the start fetch):
        // results merge, so two quick reroutes both land.
        let task = Task { @MainActor [weak self] in
            var retryDelay = AppStatus.speedLimitRetrySeconds
            while true {
                let fetched = await SpeedCameraService.shared.camerasAlong(route: coords)
                guard let self, !Task.isCancelled, generation == self.speedCameraGeneration else { return }
                if let fetched {
                    // Each layer re-checks its toggle after the network await
                    // (`installRideAlerts`).
                    self.speedCameraData = self.speedCameraData.merged(with: fetched)
                    self.installRideAlerts()
                    return
                }
                // Total failure (both mirrors down, no cache). Before, only
                // the next route change outside the box retried, so a ride
                // whose start fetch timed out (field log 2026-09-28 21:11)
                // had no cameras at all. Retry on the speed limits' cadence
                // (60 s, doubling to 600 s) while navigating with the toggle
                // on. The claim is held meanwhile (released if cameras are
                // off when the retry wakes), so route changes inside this box
                // don't start parallel fetches; a new ride / free ride bumps
                // the generation and ends the loop.
                // ponytail: a failed box stays claimed, so a reroute inside it
                // won't try its own smaller box; only the whole-route box
                // retries. Track retrying boxes separately and exclude them
                // from the containment skip if a log shows a camera query
                // failing on size (`Speed cameras: … remark: runtime error`).
                try? await Task.sleep(for: .seconds(retryDelay))
                retryDelay = min(retryDelay * 2, AppStatus.speedLimitRetryMaxSeconds)
                guard !Task.isCancelled, generation == self.speedCameraGeneration,
                      self.activeNavigator.isNavigating else { return }
                // Cameras off: release the claim, so turning them back on
                // takes the fetch path instead of a covered no-op.
                guard self.dashNavSettings.speedCamerasEnabled else {
                    self.speedCameraCoverage.removeAll { $0 == box }
                    return
                }
            }
        }
        if !extending { speedCameraPrefetchTask = task }
    }

    /// Hand the ride's set to the renderer and the nav loop, each layer
    /// behind its own toggle: the cameras to the map (the loop gates the
    /// camera voice and the section panel itself), the hazards on the route.
    private func installRideAlerts() {
        mapViewSource.setSpeedCameras(dashNavSettings.speedCamerasEnabled ? speedCameraData.cameras : [])
        // The voice announcer warns when the rider approaches a camera; the
        // average-speed sections feed the dash section panel.
        activeNavLoop?.setSpeedCameras(speedCameraData.cameras)
        activeNavLoop?.setSpeedSections(speedCameraData.sections)
        installRoadHazards()
    }

    /// The hazard kinds the rider ticked in Settings → Alerts; none with the
    /// layer off. The fetch keeps all of them (one cache), this filters.
    private var shownHazardKinds: Set<RoadHazard.Kind> {
        let s = dashNavSettings
        guard s.roadHazardsEnabled else { return [] }
        var kinds: Set<RoadHazard.Kind> = []
        if s.hazardBumpsEnabled { kinds.insert(.bump) }
        if s.hazardCrossingsEnabled { kinds.insert(.levelCrossing) }
        if s.hazardFordsEnabled { kinds.insert(.ford) }
        if s.hazardWarningsEnabled { kinds.insert(.warning) }
        if s.hazardTollsEnabled { kinds.formUnion([.toll, .border]) }
        return kinds
    }

    /// Match the fetched hazards to `hazardRoute` and install them (map +
    /// voice); none when the hazard toggle is off.
    private func installRoadHazards() {
        let kinds = shownHazardKinds
        roadHazardsOnRoute = dashNavSettings.roadHazardsEnabled
            ? RoadHazard.along(route: hazardRoute.map { ($0.latitude, $0.longitude) },
                               speedCameraData.hazards.filter { kinds.contains($0.kind) })
            : []
        mapViewSource.setRoadHazards(roadHazardsOnRoute)
        activeNavLoop?.setRoadHazards(roadHazardsOnRoute)
    }

    /// Fetch the road hazards along `hazardRoute` per ~20 km piece
    /// (`SpeedCameraService.hazardPieces`, disk-cached per piece), in route
    /// order (the rider's piece first), installing each as it lands. A one
    /// query over a long route's box timed out; per piece any length works,
    /// and the cameras don't wait for it. Pieces already loaded or in flight
    /// for this ride are skipped (every segment inside one claimed box), so a
    /// reroute, an alternative or the next leg fetches only its new road.
    /// A failed piece ends the pass (Overpass busy: don't fire the rest at
    /// it); it resumes there after `speedLimitRetrySeconds`, doubling up to
    /// `speedLimitRetryMaxSeconds`, while navigating with a kind shown. A new
    /// ride / free ride / both layers off bump `speedCameraGeneration`: the
    /// claims reset and a running pass stops after its current piece.
    private func prefetchHazardPieces() {
        if hazardPieceGeneration != speedCameraGeneration {
            hazardPieceGeneration = speedCameraGeneration
            hazardPiecesClaimed = []
        }
        guard !shownHazardKinds.isEmpty else { return }
        let boxes = SpeedCameraService.hazardPieces(of: hazardRoute, notIn: hazardPiecesClaimed)
        guard !boxes.isEmpty else { return }
        hazardPiecesClaimed += boxes
        let generation = speedCameraGeneration
        Task { @MainActor [weak self] in
            var pending = boxes
            var retryDelay = AppStatus.speedLimitRetrySeconds
            while true {
                while let box = pending.first {
                    // A new ride has reset the claims. No ride or no kind
                    // shown: unclaim, so turning the hazards back on fetches.
                    guard let self, generation == self.speedCameraGeneration else { return }
                    guard self.activeNavigator.isNavigating, !self.shownHazardKinds.isEmpty else {
                        self.hazardPiecesClaimed.removeAll { pending.contains($0) }
                        return
                    }
                    // A reroute left this piece: skip it (the new road's
                    // pieces have their own pass).
                    if !self.hazardRoute.contains(where: { box.contains($0) }) {
                        self.hazardPiecesClaimed.removeAll { $0 == box }
                        pending.removeFirst()
                        continue
                    }
                    guard let hazards = await SpeedCameraService.shared.hazards(in: box) else { break }
                    // Ride over or replaced meanwhile: the checks above end it.
                    guard generation == self.speedCameraGeneration, self.activeNavigator.isNavigating else { continue }
                    self.speedCameraData = self.speedCameraData.merged(
                        with: SpeedCameraData(cameras: [], sections: [], hazards: hazards))
                    self.installRoadHazards()
                    pending.removeFirst()
                }
                if pending.isEmpty { return }
                try? await Task.sleep(for: .seconds(retryDelay))
                retryDelay = min(retryDelay * 2, AppStatus.speedLimitRetryMaxSeconds)
            }
        }
    }

    /// Prefetch OSM `maxspeed` ways along the freshly-installed route so
    /// the renderer can map-match the rider's position to a posted limit.
    /// Same lifecycle as `prefetchSpeedCameras`. No-op (and the sign
    /// cleared) when the display mode is `.off`. Always pushes the current
    /// display config first so the renderer's mode/units are fresh even if
    /// the fetch returns nothing.
    ///
    /// The route is fetched in chunks of `SpeedLimitService.chunkMeters`
    /// along it, in route order (the route starts at the rider, so nearest
    /// first), each its own Overpass box (300 m buffer): one box over a
    /// whole long route times out (all drivable roads of a region), so a
    /// 500 km trip used to get no limits at all. Each chunk is merged into
    /// the loaded set; the dash layer is installed after the first two
    /// chunks, every 10th and at the end of each pass (each install rebuilds
    /// the renderer's segment grids, so not once per chunk). (Suggested by
    /// Eduardo, Himalayan 450 rider, Brazil.)
    ///
    /// `extending` (reroute / leg advance / alternative switch, from the
    /// route-changed hook): only the chunks of the new route not already
    /// loaded or in flight are fetched, and the loaded ways are kept; when
    /// there are none (incl. the hook firing right after nav start with the
    /// same route) the running fetch is left alone. A new route (not
    /// extending) starts from nothing.
    ///
    /// A failed chunk (Overpass busy — both field rides of 2026-09-28 lost
    /// their start fetch this way) is retried after
    /// `speedLimitRetrySeconds`, then with the delay doubling up to
    /// `speedLimitRetryMaxSeconds`, while navigating, until it lands or the
    /// task is replaced or navigation stops. A pass stops at the first
    /// failed chunk (Overpass busy: don't fire the rest of the route at it
    /// before the backoff) and resumes there. When the head chunk fails
    /// twice in a row, the next one is probed: if it loads, the head (a
    /// ferry leg?) goes last so it doesn't hold back the rest; if it fails
    /// too, Overpass is down and the route order stays. Failure = no
    /// limits AND no roads: a region with no `maxspeed` tags still returns
    /// its roads, and must not refetch.
    // ponytail: a chunk with no road at all (a ferry leg) counts as failed
    // and is retried every 10 min; skip it by length if a log shows it.
    func prefetchSpeedLimits(for route: MKPolyline, extending: Bool = false) {
        let coords = route.coordinateList()
        let chunks = SpeedLimitService.chunks(of: coords, meters: SpeedLimitService.chunkMeters)
        // Every segment inside one box (boxes are convex), not just every
        // point: a straight shortcut between two boxes can leave both.
        func covered(_ chunk: [CLLocationCoordinate2D], by boxes: [SpeedLimitService.BBox]) -> Bool {
            zip(chunk, chunk.dropFirst()).allSatisfy { a, b in
                boxes.contains { $0.contains(a) && $0.contains(b) }
            }
        }
        if extending, chunks.allSatisfy({ covered($0, by: speedLimitClaimed) }) { return }
        speedLimitPrefetchTask?.cancel()
        if !extending {
            speedLimitLoaded = .empty
            speedLimitLoadedBoxes = []
            speedLimitInstallPending = false
        } else if speedLimitInstallPending {
            installLoadedSpeedLimits()   // chunks the cancelled task merged
        }
        speedLimitClaimed = speedLimitLoadedBoxes
        pushSpeedLimitConfig()
        guard dashNavSettings.speedLimitDisplay != .off else {
            mapViewSource.setSpeedLimits(.empty)
            return
        }
        if !extending { mapViewSource.setSpeedLimits(.empty) }
        let boxes = chunks
            .filter { !covered($0, by: speedLimitLoadedBoxes) }
            .map { SpeedLimitService.boundingBox(of: $0, bufferMeters: SpeedLimitService.corridorBufferMeters) }
        guard !boxes.isEmpty else { return }
        speedLimitClaimed += boxes
        speedLimitPrefetchTask = Task { @MainActor [weak self] in
            var pending = boxes
            var retryDelay = AppStatus.speedLimitRetrySeconds
            var lastFailed: SpeedLimitService.BBox?
            while true {
                var failedBoxes: [SpeedLimitService.BBox] = []
                var skipped: SpeedLimitService.BBox?   // head that failed twice
                for (i, box) in pending.enumerated() {
                    let data = await SpeedLimitService.shared.limits(in: box)
                    // Stop also ends the fetch (stopNavigation, arrival).
                    guard let self, !Task.isCancelled, self.activeNavigator.isNavigating else { return }
                    if data.limits.isEmpty && data.roads.isEmpty {
                        // Head failed twice in a row: probe the next chunk.
                        if i == 0, box == lastFailed, pending.count > 1 { skipped = box; continue }
                        // Keep route order (the rider's chunk first). The
                        // probe failing too = Overpass down: keep the head
                        // first; a later failure = the head goes last.
                        let tail = skipped.map { [$0] } ?? []
                        failedBoxes = i == 1 && !tail.isEmpty ? pending : Array(pending[i...]) + tail
                        lastFailed = failedBoxes[0]
                        break
                    }
                    self.speedLimitLoaded = self.speedLimitLoaded.merged(with: data)
                    self.speedLimitLoadedBoxes.append(box)
                    self.speedLimitInstallPending = true
                    // The rider's chunk and the next one at once, then every
                    // 10th and the pass's end: each install rebuilds grids.
                    if i < 2 || i % 10 == 9 { self.installLoadedSpeedLimits() }
                }
                if self?.speedLimitInstallPending == true { self?.installLoadedSpeedLimits() }
                if failedBoxes.isEmpty, let skipped { failedBoxes = [skipped] }
                guard !failedBoxes.isEmpty else { return }
                try? await Task.sleep(for: .seconds(retryDelay))
                // Back off: Overpass may be busy for a while; don't hammer it.
                retryDelay = min(retryDelay * 2, AppStatus.speedLimitRetryMaxSeconds)
                guard let self, !Task.isCancelled, self.activeNavigator.isNavigating else { return }
                pending = failedBoxes
            }
        }
    }

    /// Show the loaded speed-limit ways on the dash (mode re-checked: a
    /// fetch may land after the rider turned the sign off).
    private func installLoadedSpeedLimits() {
        speedLimitInstallPending = false
        if dashNavSettings.speedLimitDisplay != .off {
            mapViewSource.setSpeedLimits(speedLimitLoaded)
        }
    }

    /// First retry of a failed speed-limit fetch during navigation, doubled
    /// after each further failure up to `speedLimitRetryMaxSeconds`.
    static let speedLimitRetrySeconds: Double = 60
    static let speedLimitRetryMaxSeconds: Double = 600

    /// Push the speed-limit display policy (mode + tolerance + units) to
    /// the renderer. Cheap; safe to call on prefetch and whenever settings
    /// change. Units are derived from the same `units` setting the camera
    /// labels use.
    func pushSpeedLimitConfig() {
        mapViewSource.setSpeedLimitConfig(
            mode: dashNavSettings.speedLimitDisplay.rawValue,
            toleranceKmh: dashNavSettings.speedLimitOverToleranceKmh,
            imperial: dashNavSettings.units == .imperial
        )
    }

    /// Watch the weather and speed-camera toggles and the speed-limit mode
    /// so switching one OFF mid-ride
    /// clears its overlay immediately (rather than waiting for the next
    /// fix / route install). Turning the weather toggle back ON does nothing
    /// here — the next fix re-polls; the camera and speed-limit observers
    /// backfill the current route (or the free-ride area) at once. Same
    /// self-re-registering `withObservationTracking` idiom
    /// as the call-state observer.
    private func wireRideAlerts() {
        observeWeatherToggle()
        observeSpeedCameraToggle()
        observeSpeedLimitMode()
    }

    private func observeWeatherToggle() {
        withObservationTracking {
            _ = dashNavSettings.weatherAlertsEnabled
        } onChange: { [weak self] in
            guard let self else { return }
            Task { @MainActor in
                if self.dashNavSettings.weatherAlertsEnabled == false {
                    self.mapViewSource.setWeatherAlert(nil)
                }
                self.observeWeatherToggle()
            }
        }
    }

    /// The camera and the road-hazard toggles. Mid-ride, inside the covered
    /// area (cameras off: always, while a kind is shown) a flip only
    /// re-filters what was fetched and fetches the hazard pieces not yet in;
    /// outside it, or with both layers off, it re-runs the fetch.
    private func observeSpeedCameraToggle() {
        withObservationTracking {
            _ = dashNavSettings.speedCamerasEnabled
            _ = dashNavSettings.roadHazardsEnabled
            _ = dashNavSettings.hazardBumpsEnabled
            _ = dashNavSettings.hazardCrossingsEnabled
            _ = dashNavSettings.hazardFordsEnabled
            _ = dashNavSettings.hazardWarningsEnabled
            _ = dashNavSettings.hazardTollsEnabled
        } onChange: { [weak self] in
            guard let self else { return }
            Task { @MainActor in
                if self.activeNavigator.isNavigating,
                   let route = self.activeNavigator.activeRoutePolyline {
                    // The fetch has every layer and kind: inside the covered
                    // area a flip only re-filters. A refetch would re-arm the
                    // camera voice (a camera just announced, again) and empty
                    // the section panel until it lands.
                    // Both layers off goes through the fetch path too: it
                    // clears the coverage, so turning them back on refetches
                    // (a failed first fetch whose retry loop gave up meanwhile).
                    // Cameras off: no route query to cover; the hazard
                    // pieces track their own claims.
                    let box = SpeedCameraService.boundingBox(of: route.coordinateList(), bufferMeters: 0)
                    if self.dashNavSettings.speedCamerasEnabled
                        ? self.speedCameraCoverage.contains(where: { $0.contains(box) })
                        : !self.shownHazardKinds.isEmpty {
                        self.mapViewSource.setSpeedCameras(
                            self.dashNavSettings.speedCamerasEnabled ? self.speedCameraData.cameras : [])
                        self.installRoadHazards()
                        self.prefetchHazardPieces()   // hazards turned on
                    } else {
                        // Cameras turned on with hazards shown: add the
                        // cameras, keep the hazards (no fresh start).
                        self.prefetchSpeedCameras(for: route, extending: !self.shownHazardKinds.isEmpty)
                    }
                } else if self.isFreeRiding {
                    // A layer turned off goes at once; the next fix refetches
                    // around the rider through the one gated path (link
                    // state, retry clock) for the ones still on.
                    if !self.dashNavSettings.speedCamerasEnabled { self.mapViewSource.setSpeedCameras([]) }
                    if !self.dashNavSettings.roadHazardsEnabled { self.mapViewSource.setRoadHazards([]) }
                    // A kind turned off (master still on) goes with that refetch.
                    self.freeRideAlertCenter = nil
                } else if self.dashNavSettings.speedCamerasEnabled == false {
                    self.speedCameraPrefetchTask?.cancel()
                    self.mapViewSource.setSpeedCameras([])
                }
                self.observeSpeedCameraToggle()
            }
        }
    }

    /// Observe the speed-limit display mode + tolerance. Any change pushes
    /// fresh config to the renderer. `.off` clears the sign + cancels the
    /// fetch; flipping back to a visible mode mid-ride backfills the ways
    /// for the current route. Self-re-registering, same idiom as the
    /// camera toggle.
    private func observeSpeedLimitMode() {
        speedLimitModeSeen = dashNavSettings.speedLimitDisplay
        withObservationTracking {
            _ = dashNavSettings.speedLimitDisplay
            _ = dashNavSettings.speedLimitOverToleranceKmh
            _ = dashNavSettings.units
        } onChange: { [weak self] in
            guard let self else { return }
            Task { @MainActor in
                self.pushSpeedLimitConfig()
                let turnedOn = self.speedLimitModeSeen == .off
                if self.dashNavSettings.speedLimitDisplay == .off {
                    self.speedLimitPrefetchTask?.cancel()
                    self.mapViewSource.setSpeedLimits(.empty)
                } else if turnedOn,
                          self.activeNavigator.isNavigating,
                          let route = self.activeNavigator.activeRoutePolyline {
                    // Turned on mid-ride (`.off` cleared the ways) → backfill.
                    // Not on a units/tolerance change: in a region with no
                    // `maxspeed` tags the ways are empty too, and that would
                    // refetch the whole route.
                    self.prefetchSpeedLimits(for: route)
                } else if self.mapViewSource.speedLimitWaysEmpty, self.isFreeRiding {
                    self.freeRideAlertCenter = nil   // next fix refetches (gated path)
                }
                self.observeSpeedLimitMode()
            }
        }
    }

    /// Throttled Auto-style re-evaluation. For manual modes the resolver
    /// is a pass-through (still cheap). When the effective palette changes
    /// we drive `MapViewSource.setMapStyle`, which holds the old tile
    /// cache visible until the new one can replace it.
    private func maybeUpdateMapStyle(_ fix: Fix) {
        checkMapServer(near: fix.coordinate)
        let now = Date()
        guard styleClock.isDue(now) else { return }
        let next = MapStyleResolver.resolve(
            mode: mapStyleSettings.mode,
            coord: fix.coordinate,
            date: fix.timestamp,
            current: effectiveMapStyle,
            lastSwitch: styleClock.lastSwitch
        )
        styleClock.evaluated(switched: next != effectiveMapStyle, hadFix: true, now: now)
        guard next != effectiveMapStyle else { return }
        effectiveMapStyle = next
        applyMapStyle()
    }

    /// Resolve the effective palette right now (used at navigation start,
    /// before the first prerender, so the ride opens in the correct
    /// Light/Dark style) and push it to the renderer's `currentStyle`
    /// WITHOUT triggering a re-bake (there's no cache yet — the imminent
    /// prerender will use it).
    func primeMapStyleForStart() {
        let coord = locationService.lastFix?.coordinate
        let next = MapStyleResolver.resolve(
            mode: mapStyleSettings.mode,
            coord: coord,
            date: Date(),
            current: effectiveMapStyle,
            lastSwitch: styleClock.lastSwitch
        )
        styleClock.evaluated(switched: next != effectiveMapStyle, hadFix: coord != nil, now: Date())
        effectiveMapStyle = next
        applyMapStyle()
        if let coord { checkMapServer(near: coord, atOnce: true) }
    }

    /// Hand the palette and the look to the renderer.
    private func applyMapStyle() {
        let look = mapStyleSettings.look
        mapViewSource.setMapStyle(MapStyle(palette: effectiveMapStyle.palette,
                                           look: look.hasOwnServer && mapServerDown ? .osm : look))
    }

    /// Settings → Map → Map style. Persists and applies at once.
    func setMapLook(_ look: MapLook) {
        guard look != mapStyleSettings.look else { return }
        mapStyleSettings.look = look
        mapServerDown = false
        applyMapStyle()
        if let coord = locationService.lastFix?.coordinate { checkMapServer(near: coord, atOnce: true) }
    }

    /// Rider and Terrain: the OSM map when their server is down (or
    /// without signal, `ownServerIsDown`), and back once it answers. Called per GPS fix; asks the servers only when
    /// tiles keep failing, every 5 minutes while down, and `atOnce` at a
    /// ride start or when the rider picks it.
    private func checkMapServer(near coord: CLLocationCoordinate2D, atOnce: Bool = false) {
        let look = mapStyleSettings.look
        guard look.hasOwnServer, mapServerCheck == nil,
              atOnce || Date() >= nextMapServerCheck else { return }
        nextMapServerCheck = Date().addingTimeInterval(5)
        mapServerCheck = Task {
            defer { mapServerCheck = nil }
            let own = OSMTileFetcher.serving(MapStyle(palette: .light, look: look))
            if !atOnce, !mapServerDown {
                guard await own.isFailing else { return }
            }
            let down = await OSMTileFetcher.ownServerIsDown(look, was: mapServerDown, near: coord,
                                                            own: own, osm: .shared)
            guard mapStyleSettings.look == look else { return }
            if down { nextMapServerCheck = Date().addingTimeInterval(300) }
            guard down != mapServerDown else { return }
            mapServerDown = down
            mapStyleLog.info("\(look.label, privacy: .public) map: \(down ? "OSM map instead" : "own map again", privacy: .public)")
            applyMapStyle()
        }
    }

    /// Apply a manual change of the appearance picker (Light/Dark/Auto).
    /// Persists the mode and re-resolves immediately (no 60 s throttle —
    /// the rider just tapped, they expect an instant response). For Auto
    /// this resolves against the current sun position.
    func setMapStyleMode(_ mode: MapStyleSettings.Mode) {
        mapStyleSettings.mode = mode
        let coord = locationService.lastFix?.coordinate
        let next = MapStyleResolver.resolve(
            mode: mode,
            coord: coord,
            date: Date(),
            current: effectiveMapStyle,
            lastSwitch: nil   // manual action bypasses the dwell lock
        )
        styleClock.evaluated(switched: next != effectiveMapStyle, hadFix: coord != nil, now: Date())
        guard next != effectiveMapStyle else { return }
        effectiveMapStyle = next
        applyMapStyle()
    }

    /// Settings → Map → 3D map. Persists and applies from the next frame.
    func setMapPerspective(_ on: Bool) {
        mapStyleSettings.perspective = on
        mapViewSource.perspectiveEnabled = on
    }

    /// Settings → Map → Dash zoom. Persists; the map eases over to it.
    func setDashZoom(_ zoom: MapStyleSettings.DashZoom) {
        mapStyleSettings.dashZoom = zoom
        mapViewSource.dashZoom = zoom
    }

    /// Settings → Map → Bottom row. Persists and applies from the next frame.
    func setBottomRow(_ row: DashNavSettings.BottomRow) {
        dashNavSettings.bottomRow = row
        mapViewSource.bottomRow = row
    }

    // MARK: - Build info (shown in Settings → About)

    let buildVersion: String = Bundle.main
        .object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"

    /// Short git commit SHA the build was produced from. Stamped into the
    /// Info.plist at build time by `tools/stamp-git-sha.sh` (a Run Script
    /// build phase). Falls back to "dev" for the unstamped source plist or
    /// "unknown" if the stamp script could not reach git.
    let buildCommitSHA: String = Bundle.main
        .object(forInfoDictionaryKey: "GitCommitSHA") as? String ?? "unknown"
}
