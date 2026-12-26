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
    /// What the ride is being routed to: asked again until Google answers.
    private var pending: (destination: Destination, token: String?, twoWheeler: Bool)?
    /// The SDK guides to `pending`. Until its route is there the SDK goes on
    /// guiding to the stop before it: those turns are not for this leg.
    private var isGuiding = false
    /// Google has answered the latest request with a route: nothing is being
    /// asked or retried.
    private var isAnswered = false
    /// See `pause()`.
    private var isPaused = false
    /// The first route change after a `resume()` may be the same road again.
    private var justResumed = false
    /// The line of the SDK's last route change.
    private var knownRoute: [CLLocationCoordinate2D] = []
    /// Bumped by every request and by `stop()`: an answer to an older one is
    /// not acted on.
    private var requestID = 0
    /// Tries of `pending` in a row without an answer (no signal, no GPS), and
    /// the latest of them in a row that didn't say why.
    private var failedTries = 0
    private var unclearTries = 0
    /// The next try, or the reminder while a request hangs. Never outlives a
    /// new request or `stop()`: a stale one would steer to the old stop.
    private var waiting: Task<Void, Never>?
    private static let retrySeconds = 15.0
    private let log = Logger(subsystem: "eu.kolaczek.tripperdashpp", category: "GoogleGuidance")

    init(navigator: ActiveNavigator) {
        self.navigator = navigator
    }

    /// Guide to `destination`, on `routeToken` when given (the planned
    /// alternative), else on Google's own route from here. With no signal it
    /// is asked again until Google answers; what Google can't route goes on
    /// with Apple.
    func route(to destination: Destination, routeToken: String?, twoWheeler: Bool) {
        // The same stop again (an edit further on): what the SDK says still holds.
        let last = pending?.destination.coordinate
        if last?.latitude != destination.coordinate.latitude || last?.longitude != destination.coordinate.longitude {
            isGuiding = false
        }
        pending = (destination, routeToken, twoWheeler)
        failedTries = 0
        unclearTries = 0
        request()
    }

    private func request() {
        waiting?.cancel()
        isAnswered = false
        justResumed = false
        guard let p = pending else { return }
        guard let nav = startSession() else {
            log.error("no Navigation SDK session (terms not accepted?)")
            goOnWithApple("Google navigation couldn't start, so the ride goes on with Apple Maps. Check Google's terms under Maps in Settings.")
            return
        }
        session?.travelMode = p.twoWheeler ? .twoWheeler : .driving
        // A token carries the options it was planned with; the SDK's own
        // routes (no token, and their reroutes) know only these.
        let preferences = AppStatus.shared.navigationStore.routePreferences
        nav.avoidsHighways = preferences.avoidHighways
        nav.avoidsTolls = preferences.avoidTolls
        requestID += 1
        let id = requestID
        let isRetry = failedTries > 0
        // By a retry the rider has ridden on: its route is new geometry.
        awaitingFirstRoute = !isRetry
        let sentAt = ProcessInfo.processInfo.systemUptime
        let done = { @Sendable [weak self] (route: (any NavigationRouteDescription)?, error: (any Error)?) in
            let status = route?.routeStatus.rawValue
            let cause = error ?? route?.error
            let offline = GoogleRouteAnswer.isConnectionFailure(cause)
            let message = cause?.localizedDescription ?? ""
            MainActor.assumeIsolated {   // main queue per the SDK
                // Counted here, not in routeSet: a guidance stopped before the
                // answer still sent the request.
                let hung = ProcessInfo.processInfo.systemUptime - sentAt >= Self.retrySeconds
                if GoogleRouteAnswer.isCharged(status: status, offline: offline, isRetry: isRetry, hung: hung) {
                    Pro.shared.charge(GoogleMaps.navigationDestinationCredits)
                }
                if self?.requestID == id { self?.routeSet(status, offline: offline, message) }
            }
        }
        if let routeToken = p.token {
            nav.setDestinationsWithToken(routeToken, completionHandler: done)
        } else if let waypoint = GMSNavigationWaypoint(location: p.destination.coordinate, title: p.destination.name) {
            nav.setDestinations([waypoint], completionHandler: done)
        } else {
            goOnWithApple("Google can't navigate to \(p.destination.name), so the ride goes on with Apple Maps.")
            return
        }
        log.info("setDestinations to \(p.destination.name, privacy: .public) token=\(p.token != nil, privacy: .public) twoWheeler=\(p.twoWheeler, privacy: .public) retry=\(isRetry, privacy: .public)")
        // The SDK may sit on a request while there is no signal: the dash
        // says so meanwhile. The answer ends this.
        waiting = Task { [weak self] in
            while true {
                try? await Task.sleep(for: .seconds(Self.retrySeconds))
                guard !Task.isCancelled, let self else { return }
                self.navigator?.noRouteYet()
            }
        }
    }

    /// Google can't guide this leg: Apple does, instead of a line with no turns.
    private func goOnWithApple(_ message: String?) {
        if let message {
            log.error("\(message, privacy: .public)")
            AppStatus.shared.showNotice(message)
        }
        let nav = navigator
        Task { await nav?.handOverToApple() }
    }

    func stop() {
        waiting?.cancel()
        requestID += 1
        session?.locationSimulator?.stopSimulation()
        session?.navigator?.isGuidanceActive = false
        session?.navigator?.clearDestinations()
        session?.roadSnappedLocationProvider?.stopUpdatingLocation()
        session?.isStarted = false
        session = nil
        pending = nil
        isGuiding = false
        isAnswered = false
        isPaused = false
        #if DEBUG
        AppStatus.shared.locationService.simulating = false
        #endif
    }

    /// The dash is given up and the phone put away (`AppStatus.applyGooglePause`):
    /// stop the SDK's own background location, which would keep a parked phone
    /// awake for good. The destination, the route and the ride's plan stay.
    /// Not while Google is still being asked for a route.
    func pause() {
        guard !isPaused, isGuiding, isAnswered, let session else { return }
        log.info("paused: the dash is given up and the app is in the background")
        waiting?.cancel()
        isPaused = true
        session.roadSnappedLocationProvider?.stopUpdatingLocation()
        session.isStarted = false
    }

    /// Guidance goes on with the route it had: no new request, so nothing is
    /// charged. The SDK's header doesn't promise that the route outlives the
    /// pause, so a session without one goes on with Apple, which costs nothing.
    func resume() {
        guard isPaused, let session else { return }
        log.info("resumed")
        restart(session)
        justResumed = true
        session.navigator?.isGuidanceActive = true
        // A route change that arrived while paused was ignored: take it now.
        if let nav = session.navigator, let path = nav.currentRouteLeg?.path, path.count() > 1,
           !Self.isRest((0..<path.count()).map { path.coordinate(at: $0) }, of: knownRoute) {
            navigatorDidChangeRoute(nav)
        }
        waiting = Task { [weak self] in
            try? await Task.sleep(for: .seconds(Self.retrySeconds))
            guard !Task.isCancelled, let self, let nav = self.session?.navigator, nav.currentRouteLeg == nil else { return }
            self.goOnWithApple("Google lost the route while it was paused, so the ride goes on with Apple Maps.")
        }
    }

    private func restart(_ session: GMSNavigationSession) {
        isPaused = false
        session.isStarted = true   // the provider needs a started session
        session.roadSnappedLocationProvider?.startUpdatingLocation()
    }

    /// `line` is what is left of `route`: it starts at the rider, on the
    /// route, and keeps the route's own points from there to the end.
    static func isRest(_ line: [CLLocationCoordinate2D], of route: [CLLocationCoordinate2D]) -> Bool {
        guard let start = line.first, line.count > 1, route.count >= line.count else { return false }
        let ahead = Array(route.suffix(line.count))   // the segment the rider is on, and the rest
        let kept = zip(line, ahead).dropFirst().allSatisfy { $0.latitude == $1.latitude && $0.longitude == $1.longitude }
        let p = [start, ahead[0], ahead[1]].map { RouteProjection.Point(latitude: $0.latitude, longitude: $0.longitude) }
        guard kept, let on = RouteProjection(coords: [p[1], p[2]]).project(p[0]) else { return false }
        return on.lateralMeters <= 30
    }

    private func startSession() -> GMSNavigator? {
        if let session, let nav = session.navigator {
            if isPaused { restart(session) }
            return nav
        }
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

    private func routeSet(_ status: Int?, offline: Bool, _ message: String) {
        log.info("route status=\(status ?? -1, privacy: .public) offline=\(offline, privacy: .public) \(message, privacy: .public)")
        waiting?.cancel()
        switch GoogleRouteAnswer.of(status: status, offline: offline,
                                    hasToken: pending?.token != nil, unclearTries: unclearTries) {
        case .guide:
            break
        case .tryAgain(let unclear):   // same token: the rider's alternative
            failedTries += 1
            unclearTries = unclear ? unclearTries + 1 : 0
            navigator?.noRouteYet()
            waiting = Task { [weak self] in
                try? await Task.sleep(for: .seconds(Self.retrySeconds))
                guard !Task.isCancelled else { return }
                self?.request()
            }
            return
        case .tryWithoutToken:
            pending?.token = nil
            request()
            return
        case .useApple(let googleRefused):
            if googleRefused {
                GoogleMaps.pause()   // tells the rider
                goOnWithApple(nil)
            } else {
                goOnWithApple("Google has no route to \(pending?.destination.name ?? "the next stop"), so the ride goes on with Apple Maps.")
            }
            return
        }
        failedTries = 0
        unclearTries = 0
        isGuiding = true
        isAnswered = true
        navigator?.routeFound()
        session?.navigator?.isGuidanceActive = true
        #if DEBUG
        if Self.simulate, let sim = session?.locationSimulator {
            AppStatus.shared.locationService.simulating = true
            sim.simulateLocationsAlongExistingRoute()
        }
        #endif
        AppStatus.shared.applyGooglePause()   // answered only after the dash was given up
    }

    // MARK: - GMSNavigatorListener (main queue per the SDK)

    nonisolated func navigator(_ navigator: GMSNavigator, didUpdate navInfo: GMSNavigationNavInfo) {
        MainActor.assumeIsolated {
            guard self.isGuiding, !self.isPaused else { return }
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
            guard !self.isPaused, let path = navigator.currentRouteLeg?.path else { return }   // cleared, not changed
            let coords = (0..<path.count()).map { path.coordinate(at: $0) }
            let sameRoad = self.justResumed && Self.isRest(coords, of: self.knownRoute)
            self.justResumed = false
            if sameRoad { return }   // the pause was no reroute
            self.knownRoute = coords
            // The route we asked for with a token is the one the plan already
            // shows; without one (skipped stop, retry) it's new geometry.
            let first = self.awaitingFirstRoute && self.pending?.token != nil
            self.awaitingFirstRoute = false
            Task { await self.navigator?.googleRouteChanged(coords, isReroute: !first) }
        }
    }

    nonisolated func navigator(_ navigator: GMSNavigator, didArriveAt waypoint: GMSNavigationWaypoint) {
        MainActor.assumeIsolated {
            guard !self.isPaused else { return }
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

/// What the SDK's answer to a route request means for the ride. `status` is
/// the raw `GMSRouteStatus` (11.4.0 header), nil when no description came
/// back. Pure, so it is tested without the SDK.
nonisolated enum GoogleRouteAnswer: Equatable {
    case guide
    /// Nobody answered (no signal, no GPS), or it is `unclear` whether anyone did.
    case tryAgain(unclear: Bool)
    /// Google turned the planned alternative down: its own route from here.
    case tryWithoutToken
    case useApple(googleRefused: Bool)

    /// About two minutes of answers that don't say what is wrong. Apple's
    /// side keeps trying after that, so a long dead zone still ends no ride.
    static let maxUnclearTries = 8

    static func of(status: Int?, offline: Bool, hasToken: Bool, unclearTries: Int) -> GoogleRouteAnswer {
        switch status {
        case 1?: return .guide                               // OK
        case 4?, 5?: return .useApple(googleRefused: true)   // quota exceeded, key not authorized
        case 3?, 9?: return .tryAgain(unclear: false)        // network error, location unavailable
        case _ where offline: return .tryAgain(unclear: false)
        case nil, 6?:                                        // no description; canceled, but not by us
            return unclearTries < maxUnclearTries ? .tryAgain(unclear: true) : .useApple(googleRefused: false)
        default:                                             // no route found, internal or waypoint error, ...
            return hasToken ? .tryWithoutToken : .useApple(googleRefused: false)
        }
    }

    /// Only what Google answered counts against the allowance. A canceled
    /// request was sent, so it counts too, unless there was likely no signal
    /// to send it with: the try before it got no answer, or it `hung`.
    static func isCharged(status: Int?, offline: Bool, isRetry: Bool, hung: Bool = false) -> Bool {
        guard let status, !offline else { return false }
        switch status {
        case 3, 4, 5, 9: return false
        case 6: return !isRetry && !hung
        default: return true
        }
    }

    /// iOS's own network error, as it is or underneath the SDK's.
    static func isConnectionFailure(_ error: (any Error)?) -> Bool {
        var next = error as NSError?
        while let e = next {
            if e.domain == NSURLErrorDomain { return true }
            next = e.userInfo[NSUnderlyingErrorKey] as? NSError
        }
        return false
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
