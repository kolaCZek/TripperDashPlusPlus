//
//  ActiveNavLoop.swift
//  TripperDashPP
//
//  Phase 9e — 1 Hz active-navigation pump.
//
//  While the rider is following a route this loop fires once per second
//  and does two things:
//
//   1. Snapshots the current navigation state from `ActiveNavigator`,
//      applies the user's dash-display preferences (`DashNavSettings`),
//      and sends a full active-nav K1G packet via `BikeLink.sendActiveNav`.
//
//   2. Pushes the same snapshot into `MapViewSource.setNavOverlay(...)`.
//      Of that state only the on-route turn arrow (`maneuverNode`) and
//      the sunset pill (`sunsetText`) are drawn; there is no maneuver
//      glyph + distance + road name overlay in the video.
//
//  The same tick also feeds the demo bubble and the Live Activity, the
//  ride progress bar, spoken guidance (maneuver, reroute, U-turn, speed
//  camera, speed limit) and the average-speed section panel.
//
//  Lifecycle is tied to streaming, not to having a route: when the
//  rider isn't navigating but we're still streaming the map (e.g.
//  free ride), the loop sends the route-card keep-alive and the number
//  in the turn circle (`sendFreeRideCircle`), refreshes the
//  speed-limit sign config and speaks the speed-limit warning; the RTP
//  streamer's per-frame
//  `sendProjectionFrame` keeps the dash's projection latch open.
//
//  All actor isolation: @MainActor. `ActiveNavigator` and `BikeLink`
//  are both MainActor-isolated so async calls go through cleanly with
//  no thread-hop.
//

import CoreLocation
import Foundation
import MapKit
import os.log

@MainActor
final class ActiveNavLoop {
    private let log = Logger(subsystem: "eu.kolaczek.tripperdashpp", category: "ActiveNavLoop")

    private weak var bikeLink: BikeLink?
    private weak var navigator: ActiveNavigator?
    private weak var mapSource: MapViewSource?
    /// Live GPS source for the speed-camera announcer: it needs the rider's
    /// coordinate AND course-over-ground each tick to reject cameras that
    /// sit behind the rider (already passed). The navigator only retains the
    /// coordinate, not the heading, so the loop reads the fix directly.
    private weak var location: LocationService?
    private let settings: DashNavSettings
    /// The distance in the dash's circle in a free ride: the one the phone shows.
    private weak var rideStats: RideStatsService?
    /// After a navigation the circle waits:
    /// a free ride's packets have no ETA, so the dash would keep the last one.
    /// ponytail: that the dash clears its card in this time is for a ride to confirm.
    private static let circleAfterNavigation: TimeInterval = 10
    /// Static: a reconnect builds a new loop.
    private static var lastNavigatingAt = -TimeInterval.infinity

    /// Tracks the previous tick's "next waypoint" label presence so the
    /// diagnostic only logs on a nil↔non-nil transition (feat/nav-polish
    /// investigation into the label vanishing mid-leg). `nil` = no tick yet.
    private var lastRoadNameWasNil: Bool?
    /// Maneuver token of the step the last packet showed a look-ahead
    /// for (drives its hysteresis); nil = none shown, or nav (re)started.
    private var lookaheadShownFor: Int?
    nonisolated static let lookaheadHysteresisMeters: Double = 30

    /// Optional spoken-guidance sink. Nil when the app was built/wired
    /// without voice; otherwise AppStatus injects the shared instance.
    /// Prompts only actually speak when `settings.voiceEnabled` is on —
    /// the loop re-checks that flag each tick so toggling voice mid-ride
    /// takes effect immediately.
    private weak var voice: VoiceNavigator?

    /// Optional demo-mode sink. Nil in normal (real-dash) operation; when the
    /// link is faked (`BikeLink.isDemo`), AppStatus injects the shared
    /// `DemoDashModel` so each tick also publishes a native-bubble snapshot
    /// (maneuver + ETA + distance-to-next) for the on-screen dash preview. This
    /// mirrors the values that would otherwise ride the K1G TLV bytes to the
    /// real dash firmware, which the video frame does NOT contain.
    private let demo: DemoDashModel?

    /// Optional Live Activity sink. AppStatus injects one for both real and demo
    /// streaming (it no-ops when the user disabled Live Activities); each tick pushes the same maneuver + distance
    /// + ETA snapshot that feeds the dash bubble to the Lock Screen / Dynamic
    /// Island. The controller throttles internally, so the raw 1 Hz feed here is
    /// fine. Lifecycle (start/end) is owned by AppStatus, not this loop.
    private let liveActivity: LiveActivityController?

    /// Pure "when to speak" decision state (per-maneuver fired tiers). Reset
    /// on stop() and whenever the upcoming maneuver identity changes.
    private var promptScheduler = VoicePromptScheduler()

    /// "Recalculating" and the wrong-way U-turn, each spoken once per episode.
    private var reroutePrompts = ReroutePrompts()

    /// Pure "when to warn about a speed camera" decision state. Fires the
    /// spoken camera callout ONCE per pass as the rider closes in on it
    /// from ahead. Reset on stop() and outside navigation, not on a reroute.
    private var cameraAnnouncer = SpeedCameraAnnouncer()

    /// "Speak the speed limit now?" state. Runs in free ride too; reset on
    /// stop() only, so a nav ⇄ free-ride switch doesn't re-warn.
    private var speedLimitWarner = SpeedLimitWarner()

    /// Speed cameras loaded for the current route, in the primitive form the
    /// announcer consumes. Pushed by AppStatus via `setSpeedCameras(_:)`
    /// when the loop is created (seeded from the last prefetch result),
    /// whenever a camera prefetch completes, or when the toggle flips. Held as a
    /// plain value so the announcer stays CoreLocation-free and the tick is a
    /// cheap array read.
    private var speedCameraTargets: [SpeedCameraAnnouncer.Target] = []

    /// Road hazards on the current route (`AppStatus.installRoadHazards`)
    /// and the "speak one now?" state.
    private var roadHazards: [RoadHazard] = []
    private var hazardAnnouncer = RoadHazardAnnouncer()

    /// Average-speed sections along the route + the tracker that turns them
    /// into the dash section panel.
    private var speedSections: [SpeedSection] = []
    private var sectionTracker = SpeedSectionTracker()
    /// Last `ActiveNavigator.routeRecalculations` seen by the tick.
    private var seenRouteRecalculations = 0

    private var task: Task<Void, Never>?

    init(
        bikeLink: BikeLink,
        navigator: ActiveNavigator,
        mapSource: MapViewSource,
        settings: DashNavSettings,
        location: LocationService? = nil,
        rideStats: RideStatsService? = nil,
        voice: VoiceNavigator? = nil,
        demo: DemoDashModel? = nil,
        liveActivity: LiveActivityController? = nil
    ) {
        self.bikeLink = bikeLink
        self.navigator = navigator
        self.mapSource = mapSource
        self.settings = settings
        self.location = location
        self.rideStats = rideStats
        self.voice = voice
        self.demo = demo
        self.liveActivity = liveActivity
    }

    /// Start the 1 Hz pump. Idempotent — calling start twice without a
    /// stop in between is a no-op.
    func start() {
        guard task == nil else { return }
        log.info("ActiveNavLoop start")
        task = Task { [weak self] in
            // First tick fires immediately so the dash sees nav data
            // before the user has a chance to notice the lag.
            await self?.tick()
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                if Task.isCancelled { break }
                await self?.tick()
            }
        }
    }

    /// Cancel the pump and clear the overlay state on the map source.
    func stop() {
        log.info("ActiveNavLoop stop")
        task?.cancel()
        task = nil
        mapSource?.setNavOverlay(nil)
        mapSource?.setRideProgress(nil)
        // Demo mode: clear the on-screen native-bubble snapshot so the preview
        // stops showing a stale maneuver after the ride ends.
        demo?.bubble = nil
        // Reset the "when to speak" state so the next ride starts clean
        // (the voice itself is silenced by AppStatus.stopStreaming). NOTE:
        // final arrival does NOT come through here — AppStatus.onArrived
        // keeps the stream (and this loop) running and speaks the arrival
        // prompt; the loop then drops into its free-ride branch.
        promptScheduler.reset()
        reroutePrompts = ReroutePrompts()
        lookaheadShownFor = nil
        cameraAnnouncer.reset()
        hazardAnnouncer.reset()
        sectionTracker.reset()
        mapSource?.setSpeedSection(nil)
        sunsetPill = nil
        speedLimitWarner = SpeedLimitWarner()
    }

    // MARK: - Speed cameras

    /// Average-speed sections for the current route (toggle off → `[]`).
    func setSpeedSections(_ sections: [SpeedSection]) {
        speedSections = sections
    }

    /// Update the set of speed cameras the announcer considers each tick.
    /// Called by AppStatus when the loop is created (seeded from the last
    /// result), when a camera prefetch completes (incl. the extending,
    /// merged fetch after a reroute / leg advance), or when the toggle flips.
    /// Passing an empty array (toggle off) silences camera callouts. A fresh
    /// set does NOT re-arm the announcer: the merged fetch hands the same
    /// cameras again, and the one just announced must stay quiet (the
    /// announcer forgets cameras left behind itself).
    func setSpeedCameras(_ cameras: [SpeedCamera]) {
        speedCameraTargets = cameras.map {
            SpeedCameraAnnouncer.Target(
                id: $0.id,
                latitude: $0.coordinate.latitude,
                longitude: $0.coordinate.longitude
            )
        }
    }

    /// Hazards on the current route. `[]` (toggle off) silences them. Like
    /// the cameras, a fresh set does NOT re-arm the announcer: a reroute or
    /// leg change hands the same hazards again, and the bump just announced
    /// must stay quiet (the announcer forgets hazards left behind itself; a
    /// ride's end re-arms it, like the cameras).
    func setRoadHazards(_ hazards: [RoadHazard]) {
        roadHazards = hazards
    }

    private func tick() async {
        guard let bikeLink = bikeLink,
              let nav = navigator
        else { return }

        // Route-card keep-alive — MUST run in BOTH free-ride and active
        // navigation, so it sits above the `isNavigating` early-return
        // below. The dash's "destination still valid" watchdog tears the
        // nav decoder surface back down after ~15-20s without a `0x007E`
        // refresh, even while UDP/5000 keeps flowing (reference:
        // `better-dash`'s `route_card_keepalive_loop` doc, derived from
        // capture_bike_to_dash2.pcapng — symptom is loading dots then a
        // timeout on the dash despite a healthy stream). Sending the
        // initial pre-z2 burst (see `AppStatus.startStreaming`) only gets
        // the surface allocated; keeping it alive is a separate, ongoing
        // obligation. Title matches what `startStreaming` announced:
        // the ride's final stop when navigating, generic for free-ride.
        await bikeLink.sendRouteCardKeepalive(
            title: nav.rideTitle ?? "Free ride"
        )
        // Stopped during the await: nothing more after the nav-stop.
        guard !Task.isCancelled else { return }

        // Free-ride / no-route heartbeat: while streaming WITHOUT active
        // navigation (AppStatus.startFreeRide), there is no maneuver to
        // show. The dash keeps its projection latch open purely from the
        // RTP streamer's per-frame `sendProjectionFrame`, so the map keeps
        // flowing — we must clear any stale video overlay so the composited
        // frame is a clean map. Speed-limit config is still refreshed so
        // the limit sign keeps tracking the rider's settings.
        guard nav.isNavigating else {
            mapSource?.setNavOverlay(nil)
            mapSource?.setRideProgress(nil)   // free-ride / arrived → no bar
            sunsetPill = nil                  // the next navigation starts fresh
            // Demo: no maneuver while free-riding / arrived → clear the
            // on-screen native bubble so the preview shows a clean map.
            demo?.bubble = nil
            liveActivity?.showFreeRide()   // else it keeps the last navigation's turn and ETA
            // Not navigating (free-ride / arrived) → drop any speak state so
            // a later route start doesn't inherit stale fired tiers.
            promptScheduler.reset()
            reroutePrompts = ReroutePrompts()
            lookaheadShownFor = nil
            cameraAnnouncer.reset()
            hazardAnnouncer.reset()
            sectionTracker.reset()
            mapSource?.setSpeedSection(nil)
            mapSource?.setSpeedLimitConfig(
                mode: settings.speedLimitDisplay.rawValue,
                toleranceKmh: settings.speedLimitOverToleranceKmh,
                imperial: settings.units == .imperial
            )
            emitSpeedLimitVoice()
            // Not over a shared screen: it would cover the other app, and
            // the joystick doesn't zoom there.
            if let rideStats, mapSource?.screenShare?.state != .on,
               ProcessInfo.processInfo.systemUptime - Self.lastNavigatingAt >= Self.circleAfterNavigation {
                let fix = location?.lastFix
                // Last: a navigation can start during the await.
                await bikeLink.sendFreeRideCircle(ridden: rideStats.stats.distanceMeters,
                                                  altitude: fix?.hasAltitude == true ? fix?.altitude : nil,
                                                  settings: settings)
            }
            return
        }
        Self.lastNavigatingAt = ProcessInfo.processInfo.systemUptime

        // Snapshot — keep this synchronous so the values are consistent
        // across the wire packet and the overlay.
        //
        // `stepBeforeNext` (arriving) provides the maneuver text + incoming
        // leg; the maneuver the rider actually sees comes from the
        // navigator's DERIVED model (`upcomingManeuver` / `lookaheadManeuver`),
        // which resolves Apple's end-of-polyline text convention in one
        // place so the bubble text can't drift a maneuver ahead of the arrow.
        let maneuverNode = nav.upcomingNode   // the upcoming maneuver's node (Apple step end, or Google's)
        let distNext: Double = nav.distanceToNextStep
        let distTotal: Double = nav.remainingDistance
        let etaSec: TimeInterval = nav.etaSeconds
        // F2c: secondary snapshot. Always read, decision-to-emit
        // happens below.
        let distSecond: Double = nav.distanceToSecondNextStep
        let isRerouting: Bool = nav.isRerouting
        // No route to guide on yet: shown and spoken like a reroute, but the
        // line drawn on the dash still stands, so its cameras are announced.
        let recalculating = isRerouting || nav.isAwaitingRoute

        // The upcoming maneuver (text-family + geometry-direction) resolved
        // by the navigator. While a reroute is in flight the upcoming step
        // belongs to the STALE route (we're off it, waiting for
        // MKDirections), so showing its arrow would point the rider the
        // wrong way — override with the dash's spinning-compass
        // "recalculating" icon (0x1C) until the new route lands. Falls back
        // to `.straight` only in the brief pre-first-fix transient.
        let kind: ManeuverKind = {
            // A retry while the U-turn is up keeps the U-turn (the rider
            // rides on past a road with no junction: one every ~12 s).
            if isRerouting, !nav.isWrongWay { return .recalculating }
            return nav.upcomingManeuver ?? .straight
        }()

        // Pre-compute wire values.
        //
        // Bucket the PRIMARY maneuver distance first (metric: nearest
        // 1/25/100 m by proximity; imperial: feet / tenths of a mile — see
        // `bucketedManeuverDistance`) so the bubble's
        // "in N m" line stops twitching every GPS tick. The unit byte and
        // wire value are both derived from the BUCKETED meters so the
        // metric m↔km crossover stays consistent. The total-distance-to-
        // destination is intentionally NOT bucketed — it ticks down slowly
        // and a rounded value there would look wrong on a long route.
        let primaryBucketed = settings.bucketedManeuverDistance(meters: distNext)
        let primaryUnit = settings.primaryUnitWireByte(forMeters: primaryBucketed)
        let totalUnit = settings.totalDistanceUnitWireByte(forMeters: distTotal)
        let primaryDist = settings.distanceWireValue(meters: primaryBucketed, unitByte: primaryUnit)
        let totalDist = settings.distanceWireValue(meters: distTotal, unitByte: totalUnit)

        // F2c: secondary wire values. Only attach the chevron when:
        //   1. The feature is enabled in settings (default: yes).
        //   2. There IS a maneuver after the upcoming one (look-ahead
        //      exists — `nav.lookaheadManeuver != nil`; nil on the last leg).
        //   3. The primary maneuver is close enough that a look-ahead is
        //      actually useful — far enough out, the chevron is just noise.
        //   4. Not rerouting and not riding the wrong way (see the gate).
        // Distance/unit follow the same magnitude-based logic as the
        // primary block so units stay consistent across both chips.
        let lookahead: ManeuverKind? = nav.lookaheadManeuver
        // Hysteresis: on at the threshold, off only 30 m past it, so GPS
        // jitter around the threshold doesn't blink the look-ahead at 1 Hz
        // (it is cleared every packet now, no longer latched). Only for the
        // same step: a new step starts from the plain threshold.
        let stepToken = Self.maneuverToken(maneuverNode)
        let lookaheadInRange = distNext <= settings.lookaheadThresholdMeters
            || (lookaheadShownFor == stepToken && distNext <= settings.lookaheadThresholdMeters + Self.lookaheadHysteresisMeters)
        let emitSecondary = settings.lookaheadEnabled
            && !isRerouting   // stale route during reroute → no look-ahead
            && !nav.isWrongWay   // a U-turn first; the turn after it is far behind
            && lookahead != nil
            && lookaheadInRange
        lookaheadShownFor = emitSecondary ? stepToken : nil
        let secondaryManeuverByte: UInt8?
        let secondaryDistanceMeters: UInt16?
        let secondaryUnitByte: UInt8?
        if emitSecondary, let kind2 = lookahead {
            // `distanceToSecondNextStep` is already the rider→secondary-node
            // distance (distance-to-primary + the departing leg's length),
            // resolved in the navigator. Bucket it the same way as the
            // primary so the look-ahead chip's "in N m" doesn't twitch.
            let secondBucketed = settings.bucketedManeuverDistance(meters: distSecond)
            let unit2 = settings.primaryUnitWireByte(forMeters: secondBucketed)
            secondaryManeuverByte = kind2.wireByte
            secondaryDistanceMeters = settings.distanceWireValue(meters: secondBucketed, unitByte: unit2)
            secondaryUnitByte = unit2
        } else {
            secondaryManeuverByte = nil
            secondaryDistanceMeters = nil
            secondaryUnitByte = nil
        }

        // Mirror the OEM Tripper app's active-nav packet. The only
        // real-phone capture we have authority for (`_NAV_FULL` in
        // better-dash) sends the ETA (05 08), the total distance (05 09)
        // AND the remaining-time (05 0B) TLVs together in EVERY packet —
        // it does NOT omit one of them to pick the dash's bottom row.
        //
        // There is no `bottomLine` preference gating ETA vs remaining-time
        // (an XOR gate diverged from the OEM capture, the one wire layout
        // we know the dash accepts; Martin, 6/2026).
        //
        // Always emit ETA + remaining-time together whenever we have a
        // positive estimate (total distance is already sent unconditionally
        // downstream). The dash then renders its standard bubble exactly as
        // it does for the OEM app. Selecting WHICH field occupies the bottom
        // row (ETA vs km) is a dash-side concern we cannot drive by omitting
        // TLVs — the likely lever is the still-undecoded `05 0C` "extra
        // counter" field (see the skill's open-questions list); do NOT guess
        // it blind against the real dash.
        // The dash gets ONLY the FINAL-destination ETA, never the
        // per-leg one — `etaSec`/`nav.etaSeconds` is scoped to the
        // CURRENT LEG (see ActiveNavigator), which on a multi-stop plan
        // would make the bike's ETA field jump backward at every
        // intermediate waypoint. The phone HUD shows BOTH (etaCard's
        // per-leg ETA + the final-ETA pill); the dash bubble has no room
        // for two numbers, so it only ever shows the whole-trip arrival.
        // (Martin, 6/2026.) `etaSec` itself is untouched and still feeds
        // the multi-stop "next waypoint" label below.
        let finalEtaSec: TimeInterval = nav.finalDestinationEtaSeconds
        let etaDate: Date? = finalEtaSec > 0 ? Date(timeIntervalSinceNow: finalEtaSec) : nil
        let remainingSecs: TimeInterval? = finalEtaSec > 0 ? finalEtaSec : nil

        // Multi-stop "next waypoint" label (Martin, 7/2026 field request).
        // Repurposes the roadName TLV (`05 01`) — MKRoute.Step doesn't
        // expose a real road name (Apple bakes it into verb-heavy
        // `instructions`), so this field has no other use. `docs/maneuver-glyphs/
        // README.md` confirms this exact TLV is what rendered the burned
        // "SCAN 0xNN" label at the BOTTOM of the active-nav bubble during
        // the glyph-capture sessions — the same spot Martin's screenshot
        // shows — so it's the natural home for "how long to the next stop"
        // on a multi-stop plan.
        //
        // `remainingWaypoints > 1` means at least one MORE leg follows the
        // one ending at `nav.destination` — i.e. `destination` is an
        // INTERMEDIATE stop, not the final destination. On the last leg
        // of a plan (remainingWaypoints == 1) it names the final
        // destination (see the gate below). Every ride, single-destination
        // ones too, is a plan.
        //
        // `nav.destination` / `etaSec` (== `nav.etaSeconds`) are already
        // scoped to the CURRENT LEG (see ActiveNavigator's F6 doc-comment
        // and the k1g-active-nav-tlv-chain skill reference), so this is
        // exactly "time to the next waypoint", never the whole-trip ETA
        // the dash gets separately via `finalDestinationEtaSeconds`.
        //
        // NOTE: exact wording/length is a first guess, not field-verified.
        // The best hardware evidence for how much text the field renders
        // is better-dash's real capture (`_NAV_FULL`, road "Taille de Mas
        // du Gr" — 19 characters). `nextWaypointLabel` budgets 28
        // characters for this template, a bit more than that; the
        // 60-byte wire cap in `K1GPacket.tlvRoadName` sits behind it.
        // `nextWaypointLabel` puts the TIME first for
        // exactly this reason (Martin, 7/2026): if the real dash clips
        // narrower than our budget guess, only the waypoint NAME's tail
        // gets cut — the ETA a rider actually glances at can never be
        // pushed off-screen by a long name.
        let roadName: String? = {
            // Suppress the multi-stop "next waypoint" label for track routes:
            // their via-points are pass-through shape, not stops, so the dash
            // reads as a single start→finish leg (matches the phone HUD).
            guard nav.plan?.isTrack != true,
                  let nextName = nav.destination?.name,
                  etaSec > 0
            else { return nil }
            // Show the label whenever there IS a named target ahead:
            //   • remainingWaypoints > 1 → an intermediate stop ("… to Kokořín")
            //   • remainingWaypoints == 1 → the FINAL destination on the last
            //     leg, so the "N min to <place>" text persists all the way to
            //     the goal instead of vanishing after the last via-point
            //     (field request, 8/2026). A one-leg plan (a plain
            //     single-destination ride) therefore shows it too.
            guard nav.remainingWaypoints >= 1 else { return nil }
            return Self.nextWaypointLabel(name: nextName, etaSeconds: etaSec)
        }()

        // DIAGNOSTIC (feat/nav-polish): the "next waypoint" label vanished
        // mid-leg with ~30 min still to the stop (field report, Praha→Kokořín
        // →Sítná→Zvoleněves, 8/2026) — NOT at a leg boundary. Log every
        // transition of the label's presence with all four gating inputs so
        // the next ride pinpoints which one dropped (isTrack flip? waypoint
        // count? nil destination name? etaSec→0?). Cheap: fires only on change.
        if (roadName == nil) != (lastRoadNameWasNil ?? false) || lastRoadNameWasNil == nil {
            log.info("nextWaypointLabel \(roadName == nil ? "CLEARED" : "set", privacy: .public) — isTrack=\(nav.plan?.isTrack == true, privacy: .public) remainingWaypoints=\(nav.remainingWaypoints, privacy: .public) destName=\(nav.destination?.name ?? "nil", privacy: .public) etaSec=\(Int(etaSec), privacy: .public)")
            lastRoadNameWasNil = (roadName == nil)
        }

        // 1. Push to wire.
        await bikeLink.sendActiveNav(
            primaryManeuver: kind.wireByte,
            primaryDistanceMeters: primaryDist,
            primaryUnit: primaryUnit,
            secondaryManeuver: secondaryManeuverByte,
            secondaryDistanceMeters: secondaryDistanceMeters,
            secondaryUnit: secondaryUnitByte,
            totalDistanceMeters: totalDist,
            totalDistanceUnit: totalUnit,
            useCommaDecimal: settings.useCommaDecimal,
            decimalFmtOn: true,  // we DO want decimal formatting in the bubble
            roadName: roadName,
            eta: etaDate,
            is24Hour: settings.is24Hour,
            remainingSeconds: remainingSecs
        )

        // 2. Push to video compositor (turn arrow on the route + sunset
        //    pill; the glyph/distance/road-name overlay is not drawn).
        // The on-route turn arrow sits at the upcoming node, for a real
        // turn only. Not on a U-turn (the tip folds back over the shaft; a
        // wrong-way one's node is the stale one), nor on a zero-length step
        // (just after a route start/swap its node is the rider). Kind and
        // step read afresh: a fix or route swap can land during the await
        // above, and the route ahead is read after it too.
        // (A wrong-way ride's maneuver is a U-turn, so it is covered too.)
        let arrowKind = nav.isRerouting ? nil : nav.upcomingManeuver
        let arrowNode: CLLocationCoordinate2D? = {
            guard let arrowKind, nav.upcomingStepHasLength, let node = nav.upcomingNode else { return nil }
            switch arrowKind {
            case .straight, .arrive, .arriveLeft, .arriveRight, .recalculating, .ferry, .railroad,
                 .uTurnLeft, .uTurnRight:
                return nil
            default:
                return node
            }
        }()
        let overlay = MapViewSource.NavOverlayState(
            kind: arrowKind ?? kind,   // the arrow's kind (roundabout length) matches its node
            maneuverNode: arrowNode,
            sunsetText: settings.weatherAlertsEnabled ? cachedSunsetText(nav: nav, eta: etaDate) : nil
        )
        mapSource?.setNavOverlay(overlay)

        // 2-demo. Push the SAME semantic values to the on-screen dash preview's
        //     native-bubble snapshot. On real hardware these ride the K1G TLV
        //     bytes to the dash firmware (which draws the glyph-in-a-circle +
        //     ETA itself); the video frame does NOT contain them, so demo mode
        //     reproduces them here from the exact values we'd have sent. No-op
        //     (nil sink) in normal operation.
        demo?.bubble = DemoNavBubble(
            maneuver: kind,
            etaDate: etaDate,
            distanceToNextMeters: distNext,
            roadName: roadName,
            imperial: settings.units == .imperial,
            is24Hour: settings.is24Hour
        )

        // 2-live. Push the SAME snapshot to the Live Activity (Lock Screen +
        //     Dynamic Island). No-op inside the controller when the user has
        //     Live Activities disabled. The controller throttles internally, so
        //     the raw 1 Hz feed is fine — it only forwards changes a rider would
        //     notice (glyph, reroute flag, distance bucket, ETA minute, progress, …).
        liveActivity?.update(
            symbol: kind.sfSymbol,
            distanceMeters: distNext,
            etaDate: etaDate,
            maneuverText: roadName,
            remainingMeters: distTotal,
            progress: nav.rideProgressFraction,
            isRerouting: recalculating,
            destinationName: nav.editedDestinationName,
            imperial: settings.units == .imperial,
            is24Hour: settings.is24Hour
        )

        // 2a-pre. Travelled breadcrumb → "already ridden" line under the
        //     blue route ahead. Pushed every tick (cheap array handoff); the
        //     renderer paints it before the route ahead so that one
        //     stays blue even on an out-and-back over the same segment.
        mapSource?.setTraveled(nav.traveledCoordinates)
        // Route ahead → repaint blue over ridden road on out-and-back retraces.
        mapSource?.setRouteAhead(nav.routeAheadCoordinates)

        // 2a. Ride progress bar (feat/route-progress-bar). Push the trip
        //     fraction only while the bottom row is Route progress; else clear
        //     it so the bar disappears the same tick the setting flips. The
        //     fraction is a pure read off the navigator (breadcrumb vs.
        //     planned total) — no MapKit work here.
        if settings.bottomRow == .progress {
            // Locate a known weather hazard on the bar. `distanceAhead` is
            // how far along the route ahead of the rider the hazard sits; the
            // rider is at `rideProgressFraction` of `plannedTotalDistance`,
            // so the hazard's trip fraction is current + ahead/total. Only
            // when we have a positive planned total AND an ahead-distance
            // (a hazard AT the rider's position has distanceAhead == nil and
            // isn't a "somewhere on the route" marker).
            var hazardFraction: Double? = nil
            var hazardIsWarning = false
            var hazardStartFraction: Double? = nil
            var hazardEndFraction: Double? = nil
            if let alert = mapSource?.weatherAlert,
               let ahead = alert.distanceAhead,
               nav.plannedTotalDistance > 0 {
                let base = nav.rideProgressFraction
                let total = nav.plannedTotalDistance
                let hf = base + ahead / total
                hazardFraction = max(0, min(1, hf))
                hazardIsWarning = alert.severity == .warning
                // A contiguous hazard stretch → start/end fractions so the
                // bar paints the whole band, not just the near point.
                if let s = alert.spanStartMeters, let e = alert.spanEndMeters, e > s {
                    hazardStartFraction = max(0, min(1, base + s / total))
                    hazardEndFraction = max(0, min(1, base + e / total))
                }
            }
            mapSource?.setRideProgress(
                MapViewSource.RideProgress(
                    fraction: nav.rideProgressFraction,
                    waypointFractions: nav.plannedWaypointFractions,
                    stopsAhead: max(0, nav.remainingWaypoints - 1),   // less the destination
                    hazardFraction: hazardFraction,
                    hazardStartFraction: hazardStartFraction,
                    hazardEndFraction: hazardEndFraction,
                    hazardIsWarning: hazardIsWarning
                )
            )
        } else {
            mapSource?.setRideProgress(nil)
        }

        // 2b. Spoken guidance (feat/voice-nav). Re-check the enable flag
        //     every tick so toggling voice mid-ride takes effect at once.
        //     `voice` is a shared @MainActor sink; the phrase + "when to
        //     speak" decisions are pure (VoicePhrase / VoicePromptScheduler)
        //     and unit-tested off-device.
        emitVoice(kind: kind, distNext: distNext, isRerouting: recalculating,
                  isWrongWay: nav.isWrongWay, maneuverNode: maneuverNode)

        // Route recalculated or swapped → end the average-speed section and
        // hide its panel. The average is measured along the route line, so
        // after a swap it can read nonsense; no panel beats a wrong one.
        // The new route only re-enters a section it rides from the start.
        if nav.routeRecalculations != seenRouteRecalculations {
            seenRouteRecalculations = nav.routeRecalculations
            sectionTracker.reset()
            mapSource?.setSpeedSection(nil)
        }

        // 2b-cam. Spoken speed-camera proximity warning
        //     (feat/speed-camera-voice-alert): fires once per pass of a camera
        //     as the rider closes in on it. Suppressed during a
        //     reroute (stale route → don't chase cameras off the old line).
        if !isRerouting {
            // Section first: the camera voice skips section-end cameras
            // using this tick's `sectionTracker.endPoints`.
            updateSpeedSection()
            emitCameraVoice()
            emitHazardVoice(kind: kind, maneuverNode: maneuverNode)
        }

        // Keep the speed-limit sign's policy in sync with settings every
        // tick — a few cheap value writes, so flipping the display mode,
        // the over-limit tolerance, or km/h ⇄ mph mid-ride re-evaluates the
        // sign on the next frame without waiting for a route re-prefetch.
        // `imperial` here also re-labels the average-speed section panel,
        // which reads the same `speedLimitImperial` flag.
        mapSource?.setSpeedLimitConfig(
            mode: settings.speedLimitDisplay.rawValue,
            toleranceKmh: settings.speedLimitOverToleranceKmh,
            imperial: settings.units == .imperial
        )
        emitSpeedLimitVoice()
    }

    // MARK: - Spoken guidance

    /// Decide + fire spoken prompts for this tick. Pure decision logic lives
    /// in `VoicePromptScheduler` (when) and `VoicePhrase` (what); this method
    /// just wires them to the navigator state and the `VoiceNavigator` sink.
    ///
    /// Priority order on the wire:
    ///   - reroute "recalculating" → `.critical` (once per off-route episode)
    ///   - wrong-way U-turn        → `.critical` (once per episode)
    ///   - maneuver tier prompts   → `.maneuver`
    /// Arrival is spoken separately off `ActiveNavigator.onArrived` (wired in
    /// AppStatus), not here — arrival kinds are skipped below.
    private func emitVoice(kind: ManeuverKind,
                           distNext: Double,
                           isRerouting: Bool,
                           isWrongWay: Bool,
                           maneuverNode: CLLocationCoordinate2D?) {
        guard let voice, settings.voiceEnabled else { return }
        let lang = settings.voiceLanguage

        // The prompts about the route itself, each once per episode.
        let say = reroutePrompts.due(recalculating: isRerouting,
                                     offRoute: navigator?.isOffRoute == true,
                                     wrongWay: isWrongWay,
                                     route: navigator?.routeIdentity)
        if say != .turns {
            let phrase: String?
            switch say {
            case .recalculating: phrase = VoicePhrase.rerouting(lang)
            case .uTurn: phrase = VoicePhrase.maneuver(kind, tier: .now, language: lang)
            case .quiet, .turns: phrase = nil
            }
            // Dropped behind another critical sentence: next tick again.
            if let phrase, voice.speak(phrase, language: lang.rawValue, priority: .critical) {
                reroutePrompts.spoken(say)
            }
            return
        }

        // Don't voice a bogus arrival/straight heartbeat far out.
        if case .arrive = kind { return }
        if case .arriveLeft = kind { return }
        if case .arriveRight = kind { return }

        // Stable identity for the current maneuver so each tier fires once.
        let token = Self.maneuverToken(maneuverNode)
        guard let tier = promptScheduler.onTick(token: token, distanceMeters: distNext,
                                                skipFar: settings.voiceFewerPrompts) else {
            return
        }
        // A maneuver close after this one rides along ("turn right, then
        // turn left"). `nextStep` runs from this maneuver to that one, so its
        // length is the gap and its end node is that maneuver's token.
        var chained: ManeuverKind? = nil
        if let next = navigator?.lookaheadManeuver, let node = navigator?.lookaheadNode,
           let gap = navigator?.lookaheadGap,
           VoicePhrase.chainable(kind), VoicePhrase.chainable(next),
           promptScheduler.chains(tier, nextToken: Self.maneuverToken(node), gap: gap) {
            chained = next
        }
        guard let phrase = VoicePhrase.maneuver(kind, tier: tier, language: lang,
                                                imperial: settings.units == .imperial,
                                                distance: distNext,
                                                then: chained) else {
            return
        }
        if !voice.speak(phrase, language: lang.rawValue, priority: .maneuver) {
            promptScheduler.notSpoken(tier)
        }
    }

    // MARK: - Speed-camera voice

    /// Decide + fire the spoken speed-camera warning for this tick. Pure
    /// decision logic lives in `SpeedCameraAnnouncer` (when/which camera);
    /// this method wires it to the live GPS fix and the `VoiceNavigator`.
    ///
    /// Gated on THREE settings: voice output on, the camera map layer on
    /// (no layer → no cameras loaded), and the dedicated camera-voice
    /// toggle. Spoken at `.maneuver` priority — a safety callout worth
    /// hearing, but it must not cut through a `.critical` reroute/arrival
    /// sentence mid-word.
    private func emitCameraVoice() {
        guard let voice,
              settings.voiceEnabled,
              settings.speedCamerasEnabled,
              settings.voiceSpeedCameraEnabled,
              !speedCameraTargets.isEmpty,
              let fix = location?.lastFix
        else { return }

        // Along-route decision when we have the route polyline: a camera
        // just past a sharp bend is measured by DISTANCE ALONG THE ROAD, not
        // a straight-line heading cone (which would reject it). The
        // navigator's `routeAheadCoordinates` is already trimmed to the
        // rider's current segment onward, so the projection stays cheap and
        // the rider sits near the head of the polyline. Falls back to the
        // cone path inside the announcer when the polyline is unusable.
        let routeAhead: [(lat: Double, lon: Double)] = navigator?
            .routeAheadCoordinates
            .map { ($0.latitude, $0.longitude) } ?? []

        let targets = SpeedCameraAnnouncer.excludingSectionEnds(
            speedCameraTargets, ends: sectionTracker.endPoints)
        let cam: SpeedCameraAnnouncer.Target?
        if routeAhead.count >= 2 {
            cam = cameraAnnouncer.onTickAlongRoute(
                riderLat: fix.coordinate.latitude,
                riderLon: fix.coordinate.longitude,
                routeAhead: routeAhead,
                headingDegrees: fix.course,
                cameras: targets)
        } else {
            cam = cameraAnnouncer.onTick(
                riderLat: fix.coordinate.latitude,
                riderLon: fix.coordinate.longitude,
                headingDegrees: fix.course,
                cameras: targets)
        }
        guard let cam else { return }

        let lang = settings.voiceLanguage
        if !voice.speak(VoicePhrase.speedCamera(lang),
                        language: lang.rawValue, priority: .maneuver) {
            cameraAnnouncer.notSpoken(cam)
        }
    }

    /// Speak a road hazard ahead (any `RoadHazard.Kind`); `RoadHazardAnnouncer`
    /// decides when. `.advisory`: a turn prompt cuts it off instead of being
    /// dropped behind it, and a hazard dropped as busy is retried next tick.
    private func emitHazardVoice(kind: ManeuverKind, maneuverNode: CLLocationCoordinate2D?) {
        guard let voice, let navigator,
              settings.voiceEnabled,
              settings.roadHazardsEnabled,
              settings.voiceRoadHazardsEnabled,
              !roadHazards.isEmpty,
              let fix = location?.lastFix
        else { return }
        // A MapKit railroad step speaks "caution, railway crossing" itself.
        var railroadNode: CLLocationCoordinate2D?
        if case .railroad = kind { railroadNode = maneuverNode }
        // ponytail: only the upcoming step is checked; a railroad step behind
        // another turn can still double up with the hazard callout.
        guard let hazard = hazardAnnouncer.onTick(
            riderLat: fix.coordinate.latitude,
            riderLon: fix.coordinate.longitude,
            routeAhead: navigator.routeAheadCoordinates.map { ($0.latitude, $0.longitude) },
            hazards: roadHazards,
            skipCrossingNear: railroadNode.map { (lat: $0.latitude, lon: $0.longitude) })
        else { return }
        let lang = settings.voiceLanguage
        if voice.speak(VoicePhrase.roadHazard(hazard.kind, sign: hazard.sign, language: lang),
                       language: lang.rawValue, priority: .advisory) {
            hazardAnnouncer.didSpeak(hazard)
        }
    }

    // MARK: - Speed-limit voice

    /// Speak "Speed limit N" once per over-limit episode. "Over" is the map
    /// source's own `isOverSpeedLimit` (the state the dash sign uses: GPS
    /// speed > limit + tolerance), so there is no second threshold; N is the
    /// number the sign shows. `SpeedLimitWarner` decides when. Called from
    /// both the navigating and the free-ride branch of `tick`.
    private func emitSpeedLimitVoice() {
        guard let voice, let mapSource,
              settings.voiceEnabled,
              settings.voiceSpeedLimitEnabled
        else { return }
        let imperial = settings.units == .imperial
        // nil = no sign this tick; the warner treats it as a gap.
        let shown = mapSource.currentLimitKmh.map {
            MapViewSource.displayLimit(kmh: $0, imperial: imperial)
        }
        let now = Date()
        guard speedLimitWarner.shouldSpeak(limit: shown,
                                           over: mapSource.isOverSpeedLimit,
                                           now: now),
              let limit = shown
        else { return }
        let lang = settings.voiceLanguage
        // `.advisory`: a turn prompt cuts this off instead of being dropped
        // behind it. A phrase handed to the voice ends the episode (even if a
        // turn prompt then cuts it off); one dropped as busy is retried on
        // the next tick.
        if voice.speak(VoicePhrase.speedLimit(limit, language: lang),
                       language: lang.rawValue, priority: .advisory) {
            speedLimitWarner.didSpeak(limit: limit, now: now)
        }
    }

    /// Feed the section tracker and push its reading to the dash panel
    /// (nil outside a section). Skipped during a reroute: the panel was
    /// already cleared when the recalculation started (see the
    /// `routeRecalculations` check in `tick`).
    private func updateSpeedSection() {
        guard settings.speedCamerasEnabled, !speedSections.isEmpty,
              let fix = location?.lastFix, let navigator else {
            sectionTracker.reset()
            mapSource?.setSpeedSection(nil)
            return
        }
        let reading = sectionTracker.onTick(
            riderLat: fix.coordinate.latitude,
            riderLon: fix.coordinate.longitude,
            time: fix.timestamp,
            routeAhead: navigator.routeAheadCoordinates.map { ($0.latitude, $0.longitude) },
            sections: speedSections)
        mapSource?.setSpeedSection(reading)
    }

    /// Stable per-maneuver identity token from the maneuver node,
    /// quantised to ~1 m so GPS-driven polyline re-fetches don't spuriously
    /// reset the fired-tier set. Falls back to a sentinel when no node is
    /// known yet.
    private static func maneuverToken(_ node: CLLocationCoordinate2D?) -> Int {
        guard let last = node else { return -1 }
        let latq = Int((last.latitude * 1e5).rounded())
        let lonq = Int((last.longitude * 1e5).rounded())
        var hasher = Hasher()
        hasher.combine(latq)
        hasher.combine(lonq)
        return hasher.finalize()
    }

    /// "<time> to <name>" for the multi-stop roadName-TLV label — TIME
    /// FIRST, name last (Martin, 7/2026: a long waypoint name must never
    /// push the ETA out of view). Clips the NAME (never the time — the
    /// countdown is the actionable part a rider glances at) to fit a
    /// conservative total character budget. Because the time is always
    /// emitted whole and first, an overlong name can only ever eat into
    /// its OWN tail — the ETA's position and content are structurally
    /// unaffected by name length, independent of whether our character
    /// budget guess matches the real dash's render width. Time format
    /// mirrors `NavigationHUD.timeRemaining` ("1h 23m" / "15 min") so the
    /// phone and dash never show the same leg's ETA in different shapes.
    ///
    /// Clipping is by `Character` count (grapheme clusters), not UTF-8
    /// bytes — safe here because `K1GPacket.tlvRoadName` folds the text to
    /// ASCII (`dashSafe`) before its 60-byte cut, and a 28-character label
    /// stays within that, so this call site does not exercise the
    /// byte-prefix (which could otherwise split a multi-byte character).
    ///
    /// `nonisolated` — pure function of its arguments, no navigator/actor
    /// state touched. Mirrors the `RideStatsFormatting` / `MapViewSource.
    /// formatAheadDistance` convention so `RideStatsFormattingTests`-style
    /// unit tests can call it synchronously despite `ActiveNavLoop` being
    /// `@MainActor`. The character budget is a local constant (not a
    /// class-level `static let`) specifically so this function has zero
    /// dependency on the enclosing `@MainActor` type's isolation rules.
    nonisolated static func nextWaypointLabel(name: String, etaSeconds: TimeInterval) -> String {
        // Total characters targeted for the WHOLE label. Chosen
        // conservatively: the only real-hardware evidence for how much of
        // the roadName field the dash actually RENDERS (as opposed to
        // merely accepts on the wire) is better-dash's `_NAV_FULL`
        // capture, a 19-character road name ("Taille de Mas du Gr") that
        // already reads like it was trimmed rather than naturally short.
        // 28 gives the waypoint name a bit more room since we control
        // the whole template (unlike a real road name), but needs
        // on-bike confirmation — see the k1g-active-nav-tlv-chain skill
        // reference's open-questions list. Thanks to the time-first
        // ordering below, underestimating this only costs name
        // legibility — it can never cost the ETA.
        let dashLabelCharBudget = 28
        let total = Int(max(0, etaSeconds))
        let h = total / 3600
        let m = (total % 3600) / 60
        let timePart = h > 0 ? "\(h)h \(m)m" : "\(m) min"
        let joiner = " to "
        let nameBudget = max(3, dashLabelCharBudget - timePart.count - joiner.count)
        let clippedName = name.count > nameBudget
            ? String(name.prefix(nameBudget - 1)) + "…"
            : name
        return timePart + joiner + clippedName
    }

    /// Last sunset-pill result: the route walk runs at most every 30 s, or
    /// at once when the final ETA moves by > 2 min (reroute, traffic) or the
    /// 12/24 h format changes. Cleared between rides (`stop()`, free ride).
    /// Only consulted when the Weather alerts switch is on (see `tick`).
    private var sunsetPill: (text: String?, at: Date, eta: Date, is24Hour: Bool)?

    private func cachedSunsetText(nav: ActiveNavigator, eta: Date?) -> String? {
        guard let eta, let fix = location?.lastFix else {
            sunsetPill = nil
            return nil
        }
        let now = Date()
        if let c = sunsetPill, now.timeIntervalSince(c.at) < 30,
           abs(eta.timeIntervalSince(c.eta)) < 120, c.is24Hour == settings.is24Hour {
            return c.text
        }
        let text = Self.sunsetPillText(route: [fix.coordinate] + nav.routeAheadCoordinates,
                                       now: now, eta: eta, shown: sunsetPill?.text != nil,
                                       is24Hour: settings.is24Hour)
        sunsetPill = (text: text, at: now, eta: eta, is24Hour: settings.is24Hour)
        return text
    }

    /// Text for the dash's sunset pill ("18:40"), or `nil` to hide it.
    /// Shown when civil dusk (sun −6°) comes before the final ETA where the
    /// rider will be by then along `route` (rider first, then the route
    /// ahead incl. later legs); the text is the sunset (−0.833°) on that
    /// same predicted track. Hidden once the sun is down at the rider, on a
    /// white night (never −6°), on polar day and without an ETA. `shown`
    /// adds a ±60 s hysteresis around the ETA so the pill doesn't flicker.
    /// ponytail: free ride (no ETA) never shows it; could show within N min
    /// of sunset if riders ask.
    nonisolated static func sunsetPillText(route: [CLLocationCoordinate2D], now: Date,
                                           eta: Date?, shown: Bool = false, is24Hour: Bool,
                                           timeZone: TimeZone = .current) -> String? {
        guard let eta, eta > now, let rider = route.first,
              SolarClock.elevation(coord: rider, date: now) > SolarClock.sunsetElevation
        else { return nil }
        // ponytail: linear speed — the time left to the ETA is spread evenly
        // over the distance left; per-leg expected travel times would be
        // more exact on a mixed motorway/mountain plan.
        var cum = [0.0]
        for (a, b) in zip(route, route.dropFirst()) {
            cum.append(cum[cum.count - 1] + WeatherAlertService.haversine(a, b))
        }
        let n = 64
        var j = 0
        var track: [(coord: CLLocationCoordinate2D, date: Date)] = []
        for k in 0...n {
            let f = Double(k) / Double(n)
            let target = cum[cum.count - 1] * f
            var coord = rider
            if route.count > 1 {
                while j < route.count - 2, cum[j + 1] < target { j += 1 }
                let seg = cum[j + 1] - cum[j]
                let t = seg > 0 ? min(1, max(0, (target - cum[j]) / seg)) : 0
                coord = CLLocationCoordinate2D(
                    latitude: route[j].latitude + (route[j + 1].latitude - route[j].latitude) * t,
                    longitude: route[j].longitude + (route[j + 1].longitude - route[j].longitude) * t)
            }
            track.append((coord: coord, date: now.addingTimeInterval(eta.timeIntervalSince(now) * f)))
        }
        let hold: TimeInterval = 60
        track.append((coord: route[route.count - 1], date: eta.addingTimeInterval(hold)))
        guard let dusk = SolarClock.firstCrossing(along: track, below: SolarClock.civilDuskElevation),
              dusk <= eta.addingTimeInterval(shown ? hold : -hold),
              let sunset = SolarClock.firstCrossing(along: track, below: SolarClock.sunsetElevation)
        else { return nil }
        return LiveActivityController.clockText(sunset, is24Hour: is24Hour, timeZone: timeZone)
    }
}
