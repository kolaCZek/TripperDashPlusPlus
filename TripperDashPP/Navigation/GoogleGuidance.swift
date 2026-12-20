//
//  GoogleGuidance.swift
//  TripperDashPP
//
//  Google mode guidance (#316): a headless Navigation SDK session drives
//  the ride leg by leg, each leg on the route token of the alternative the
//  rider picked. The SDK owns routing, off-route, reroutes, traffic and
//  arrival; its feed is mirrored into `ActiveNavigator`, so the dash, HUD,
//  Live Activity and our own voice read the same properties as for Apple.
//  Google's voice stays silent (the rider picks our voice's language).
//  Proven headless and with the screen locked in the spike (#316).
//

import CoreLocation
import GoogleNavigation
import os

@MainActor
final class GoogleGuidance: NSObject, GMSNavigatorListener, GMSRoadSnappedLocationProviderListener {
    #if DEBUG
    /// Settings → Map (Debug builds): drive the route with the SDK's
    /// simulator. Its locations replace the GPS for the whole app.
    static let simulateKey = "googleSimulateDrive"
    static var simulate: Bool { UserDefaults.standard.bool(forKey: simulateKey) }
    #endif

    private weak var navigator: ActiveNavigator?
    private var session: GMSNavigationSession?
    /// The first route change after `setDestinations` is the route we
    /// asked for, not a reroute.
    private var awaitingFirstRoute = false
    /// The request in flight, to retry once without the token.
    private var pending: (destination: Destination, token: String?, twoWheeler: Bool)?
    private let log = Logger(subsystem: "eu.kolaczek.tripperdashpp", category: "GoogleGuidance")

    init(navigator: ActiveNavigator) {
        self.navigator = navigator
    }

    /// Guide to `destination`, on `routeToken` when given (the planned
    /// alternative), else on Google's own route from here.
    func route(to destination: Destination, routeToken: String?, twoWheeler: Bool) {
        guard let nav = startSession() else {
            log.error("no Navigation SDK session (terms not accepted?)")
            fail("Google navigation couldn't start. Check Google's terms under Maps in Settings, or switch to Apple.")
            return
        }
        pending = (destination, routeToken, twoWheeler)
        session?.travelMode = twoWheeler ? .twoWheeler : .driving
        awaitingFirstRoute = true
        let done = { @Sendable [weak self] (route: (any NavigationRouteDescription)?, error: (any Error)?) in
            let status = route?.routeStatus ?? .internalError
            let message = error?.localizedDescription ?? ""
            MainActor.assumeIsolated {   // main queue per the SDK
                // Counted here, not in routeSet: a guidance stopped before the
                // answer still sent the request. A retry is a new request;
                // Google's own refusal is not counted.
                if status != .quotaExceeded, status != .apiKeyNotAuthorized {
                    Pro.shared.charge(GoogleMaps.navigationDestinationCredits)
                }
                self?.routeSet(status, message)
            }
        }
        if let routeToken {
            nav.setDestinationsWithToken(routeToken, completionHandler: done)
        } else if let waypoint = GMSNavigationWaypoint(location: destination.coordinate, title: destination.name) {
            nav.setDestinations([waypoint], completionHandler: done)
        }
        log.info("setDestinations to \(destination.name, privacy: .public) token=\(routeToken != nil, privacy: .public) twoWheeler=\(twoWheeler, privacy: .public)")
    }

    /// No guidance and no retry left: tell the rider instead of riding on
    /// a line with no turns.
    private func fail(_ message: String) {
        log.error("\(message, privacy: .public)")
        AppStatus.shared.showNotice(message)
    }

    func stop() {
        session?.locationSimulator?.stopSimulation()
        session?.navigator?.isGuidanceActive = false
        session?.navigator?.clearDestinations()
        session?.roadSnappedLocationProvider?.stopUpdatingLocation()
        session?.isStarted = false
        session = nil
        pending = nil
        #if DEBUG
        AppStatus.shared.locationService.simulating = false
        #endif
    }

    private func startSession() -> GMSNavigator? {
        if let nav = session?.navigator { return nav }
        guard GMSNavigationServices.areTermsAndConditionsAccepted(),
              let s = GMSNavigationServices.createNavigationSession(), let nav = s.navigator else { return nil }
        nav.add(self)
        nav.voiceGuidance = .silent
        nav.sendsBackgroundNotifications = false
        s.roadSnappedLocationProvider?.add(self)
        s.roadSnappedLocationProvider?.allowsBackgroundLocationUpdates = true
        s.roadSnappedLocationProvider?.startUpdatingLocation()
        s.isStarted = true
        session = s
        return nav
    }

    private func routeSet(_ status: GMSRouteStatus, _ message: String) {
        log.info("route status=\(status.rawValue, privacy: .public) \(message, privacy: .public)")
        // Google's own refusal (its quota, or the key): nothing to retry on
        // Google, the ride carries on with Apple.
        guard status != .quotaExceeded, status != .apiKeyNotAuthorized else {
            GoogleMaps.pause()
            let nav = navigator
            Task { await nav?.handOverToApple() }
            return
        }
        guard status != .canceled else { return }   // a newer request replaced it
        guard status == .OK else {
            // A rejected token: once more on Google's own route from here.
            if let p = pending, p.token != nil {
                route(to: p.destination, routeToken: nil, twoWheeler: p.twoWheeler)
            } else {
                fail("Google couldn't find a route. Check your connection or switch to Apple.")
            }
            return
        }
        session?.navigator?.isGuidanceActive = true
        #if DEBUG
        if Self.simulate, let sim = session?.locationSimulator {
            AppStatus.shared.locationService.simulating = true
            sim.simulateLocationsAlongExistingRoute()
        }
        #endif
    }

    // MARK: - GMSNavigatorListener (main queue per the SDK)

    nonisolated func navigator(_ navigator: GMSNavigator, didUpdate navInfo: GMSNavigationNavInfo) {
        MainActor.assumeIsolated {
            let rerouting = navInfo.navState == .rerouting
            let step = navInfo.currentStep
            let next = navInfo.remainingSteps.first
            self.navigator?.googleUpdate(
                maneuver: step.map { GoogleManeuver.kind($0.maneuver.rawValue, roundaboutExit: $0.roundaboutTurnNumber) },
                instructions: step?.fullInstructionText ?? "",
                stepNumber: step?.stepNumber ?? 0,
                distanceToStep: navInfo.distanceToCurrentStepMeters,
                lookahead: next.map { GoogleManeuver.kind($0.maneuver.rawValue, roundaboutExit: $0.roundaboutTurnNumber) },
                lookaheadGap: next?.distanceFromPrevStepMeters,
                distanceToDestination: navInfo.distanceToFinalDestinationMeters,
                timeToDestination: navInfo.timeToFinalDestinationSeconds,
                rerouting: rerouting)
        }
    }

    nonisolated func navigatorDidChangeRoute(_ navigator: GMSNavigator) {
        MainActor.assumeIsolated {
            guard let path = navigator.currentRouteLeg?.path else { return }   // cleared, not changed
            // The route we asked for with a token is the one the plan already
            // shows; without one (skipped stop, retry) it's new geometry.
            let first = self.awaitingFirstRoute && self.pending?.token != nil
            self.awaitingFirstRoute = false
            let coords = (0..<path.count()).map { path.coordinate(at: $0) }
            Task { await self.navigator?.googleRouteChanged(coords, isReroute: !first) }
        }
    }

    nonisolated func navigator(_ navigator: GMSNavigator, didArriveAt waypoint: GMSNavigationWaypoint) {
        MainActor.assumeIsolated {
            self.log.info("arrived at \(waypoint.title, privacy: .public)")
            self.session?.locationSimulator?.stopSimulation()
            Task { await self.navigator?.googleArrived() }
        }
    }

    // MARK: - GMSRoadSnappedLocationProviderListener

    nonisolated func locationProvider(_ locationProvider: GMSRoadSnappedLocationProvider,
                                      didUpdate location: CLLocation) {
        #if DEBUG
        MainActor.assumeIsolated {
            // Simulated drive: the SDK's positions become the app's GPS.
            if AppStatus.shared.locationService.simulating {
                AppStatus.shared.locationService.injectSimulated(location)
            }
        }
        #endif
    }
}

/// `GMSNavigationManeuver` (an unsigned enum, raw values from the 11.4.0
/// header) → our dash glyph. Pure, so it is tested without the SDK.
enum GoogleManeuver {
    static func kind(_ raw: UInt, roundaboutExit: Int) -> ManeuverKind {
        switch raw {
        case 2: return .arrive
        case 3: return .arriveLeft
        case 4: return .arriveRight
        case 6: return .left
        case 7: return .right
        case 8: return .forkLeft            // keep left
        case 9: return .forkRight           // keep right
        case 10: return .slightLeft
        case 11: return .slightRight
        case 12: return .sharpLeft
        case 13: return .sharpRight
        case 14, 30, 41: return .uTurnRight // clockwise U-turns
        case 15, 31, 42: return .uTurnLeft  // counter-clockwise
        case 16, 18: return .mergeRight     // unspecified merges: Apple's text default
        case 17: return .mergeLeft
        case 19: return .forkLeft
        case 20: return .forkRight
        case 22, 24, 26, 28, 33, 35, 37, 39: return .exitLeft     // on/off ramps, left side
        case 21, 23, 25, 27, 29, 32, 34, 36, 38, 40: return .exitRight
        case 43...62:                       // odd = clockwise (left-hand traffic)
            return .roundabout(exit: max(0, roundaboutExit), clockwise: raw % 2 == 1)
        case 63, 64: return .ferry          // boat or car train
        default: return .straight           // unknown, depart, straight, name change
        }
    }
}
