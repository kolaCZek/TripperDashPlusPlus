//
//  RoutingService.swift
//  TripperDashPP
//
//  Phase 7e — wrapper around MKDirections for one-shot route
//  calculation between the current location (or a user-chosen origin)
//  and a destination. Returns up to 3 alternatives.
//
//  Stateless — callers (the planner via `recompute`, AppStatus's
//  navigator hooks) store the resulting RouteOption array themselves.
//

import CoreLocation
import Foundation
import MapKit
import os

@MainActor
final class RoutingService {

    private let log = Logger(subsystem: "eu.kolaczek.tripperdashpp", category: "Routing")

    /// Unit tests only: answers a leg instead of Apple or Google.
    var legStub: (@MainActor (Waypoint?, Waypoint) async throws -> [RouteOption])?

    /// Calculate up to 3 alternative routes from origin → destination.
    /// `origin == nil` uses .forCurrentLocation() (CoreLocation must
    /// already be authorised + a fix should be available).
    ///
    /// Retained as the single-leg convenience used by AppStatus's navigator
    /// hooks (off-route reroute, periodic ETA refresh, live-traffic check).
    /// Internally a one-leg call. `alternates` / `timeout` as in
    /// `calculateLeg`.
    func calculate(from origin: CLLocationCoordinate2D?,
                   to destination: Destination,
                   preferences: RoutePreferences,
                   alternates: Bool = true,
                   timeout: TimeInterval? = nil) async throws -> [RouteOption] {
        let fromWp = origin.map { Waypoint(name: "Origin", coordinate: $0) }
        let toWp = Waypoint.from(destination: destination)
        // `origin` is the rider's GPS fix (reroute / ETA hooks): they may
        // already be on a closed road.
        return try await calculateLeg(from: fromWp, to: toWp, preferences: preferences,
                                      alternates: alternates, timeout: timeout, fromRider: true)
    }

    /// Compute ≤3 alternatives for a single leg `from → to`. A nil
    /// `from`, or a `from` flagged `isCurrentLocation`, resolves to
    /// `.forCurrentLocation()` (used for the origin leg).
    ///
    /// `alternates: false` returns the best legal route only (for callers
    /// that only read `.first`); Apple is still asked for alternates, so a
    /// banned best route falls back to a legal alternate, not to a second
    /// request. `timeout` caps the wait for MKDirections,
    /// which has none of its own: past it the request is cancelled and
    /// `RoutingError.timedOut` is thrown.
    func calculateLeg(from: Waypoint?,
                      to: Waypoint,
                      preferences: RoutePreferences,
                      alternates: Bool = true,
                      timeout: TimeInterval? = nil,
                      fromRider: Bool = false,
                      provider: MapProvider? = nil) async throws -> [RouteOption] {
        if let legStub { return try await legStub(from, to) }
        log.info("Calculating leg to \(to.name, privacy: .public) (avoid highways=\(preferences.avoidHighways), tolls=\(preferences.avoidTolls))")
        // Apple's routes are car routes. Roads closed to motorcycles are a
        // HARD filter with no fallback (issue #239): never navigate where a
        // motorcycle may not go. If every option uses one, ask once more
        // avoiding highways; still none → error, not a banned route.
        // ponytail: the retry gets its own `timeout`, so the worst case
        // waits twice as long.
        // From the rider's position they may already be ON a closed road:
        // that road doesn't count (MotorcycleBans.bannedRun ignoringLeadingRun).
        let fromRider = fromRider || (from?.isCurrentLocation ?? true)
        if (provider ?? MapProvider.current) == .google {
            return try await googleLeg(from: from, to: to, preferences: preferences, alternates: alternates,
                                       fromRider: fromRider)
        }
        var fetched = try await directionsRoutes(from: from, to: to, preferences: preferences,
                                                 avoidHighways: preferences.avoidHighways, timeout: timeout)
        var legal = await routesOpenToMotorcycles(fetched, to: to, fromRider: fromRider)
        if legal.routes.isEmpty, !fetched.isEmpty, !preferences.avoidHighways {
            log.warning("Every route to \(to.name, privacy: .public) uses a road closed to motorcycles — retrying avoiding highways")
            fetched = try await directionsRoutes(from: from, to: to, preferences: preferences, avoidHighways: true,
                                                 timeout: timeout)
            let retry = await routesOpenToMotorcycles(fetched, to: to, fromRider: fromRider)
            legal = (retry.routes, retry.closedRoad ?? legal.closedRoad)
        }
        if legal.routes.isEmpty, let road = legal.closedRoad {
            // Logged here for every caller: the reroute hooks swallow it.
            log.error("No route to \(to.name, privacy: .public) open to motorcycles (\(road, privacy: .public))")
            throw RoutingError.onlyRoadsClosedToMotorcycles(roadName: road)
        }

        // MKDirections treats `.avoid` as a SOFT preference — it will
        // still hand back highway/toll routes when it thinks they're
        // best. We promised the rider a HARD filter, so drop any route
        // that violates an active constraint, using MKRoute's own
        // `hasHighways` / `hasTolls` flags (authoritative, not the
        // localized instruction text).
        let allRoutes = legal.routes
        let filtered = allRoutes.filter { route in
            if preferences.avoidHighways && route.hasHighways { return false }
            if preferences.avoidTolls && route.hasTolls { return false }
            return true
        }

        // Fallback: if the constraint eliminates EVERYTHING (e.g. the
        // only way out of where the rider is genuinely uses a highway),
        // don't strand them with zero routes — keep the single best
        // original so navigation still works. The UI surfaces that the
        // filter couldn't be honoured (see RouteOption.violatesFilter).
        // Only routes open to motorcycles get here, so the fallback is too.
        let chosen: [MKRoute]
        if filtered.isEmpty && !allRoutes.isEmpty {
            log.warning("All \(allRoutes.count) route(s) to \(to.name, privacy: .public) violate the active filter — keeping best original as fallback")
            chosen = [allRoutes[0]]
        } else {
            chosen = filtered
        }

        let routes = Array(chosen.prefix(alternates ? 3 : 1))
        log.info("Got \(allRoutes.count) leg route(s), \(routes.count) after filter (avoid highways=\(preferences.avoidHighways), tolls=\(preferences.avoidTolls))")
        return routes.enumerated().map { (idx, route) in
            RouteOption(index: idx,
                        route: route,
                        violatesHighwayFilter: preferences.avoidHighways && route.hasHighways,
                        violatesTollFilter: preferences.avoidTolls && route.hasTolls)
        }
    }

    /// Google mode: one Routes API call for the leg. The `MotorcycleBans`
    /// filter is for car routes, so it runs only where Google had no
    /// two-wheeler route to offer; when every one is banned Google is asked
    /// once more avoiding highways, as Apple is. "Avoid tolls" drops toll
    /// routes unless that leaves none, as for Apple; Google can't flag highways,
    /// so "avoid highways" is only Google's preference. The live fix is
    /// the origin for a current-location start, else the waypoint (its
    /// coordinate is the fix at planning time).
    private func googleLeg(from: Waypoint?, to: Waypoint, preferences: RoutePreferences,
                           alternates: Bool, fromRider: Bool) async throws -> [RouteOption] {
        let fix = (from?.isCurrentLocation ?? true) ? AppStatus.shared.locationService.lastFix?.coordinate : nil
        guard let origin = fix ?? from?.coordinate else { throw RoutingError.legComputationFailed(legIndices: [0]) }
        log.info("Google leg to \(to.name, privacy: .public) (avoid highways=\(preferences.avoidHighways), tolls=\(preferences.avoidTolls))")
        var fetched = try await GoogleRoutes.compute(from: origin, to: to.coordinate, preferences: preferences)
        var legal = await googleRoutesOpenToMotorcycles(fetched, fromRider: fromRider)
        if legal.routes.isEmpty, !fetched.isEmpty, !preferences.avoidHighways {
            log.warning("Every Google route to \(to.name, privacy: .public) uses a road closed to motorcycles — retrying avoiding highways")
            var noHighways = preferences
            noHighways.avoidHighways = true
            fetched = try await GoogleRoutes.compute(from: origin, to: to.coordinate, preferences: noHighways)
            let retry = await googleRoutesOpenToMotorcycles(fetched, fromRider: fromRider)
            legal = (retry.routes, retry.closedRoad ?? legal.closedRoad)
        }
        if legal.routes.isEmpty, let road = legal.closedRoad {
            log.error("No Google route to \(to.name, privacy: .public) open to motorcycles (\(road, privacy: .public))")
            throw RoutingError.onlyRoadsClosedToMotorcycles(roadName: road)
        }
        fetched = legal.routes
        let noTolls = fetched.filter { !(preferences.avoidTolls && $0.hasTolls) }
        let chosen = noTolls.isEmpty ? Array(fetched.prefix(1)) : noTolls
        return chosen.prefix(alternates ? 3 : 1).enumerated().map { idx, r in
            RouteOption(index: idx, google: r, violatesTollFilter: preferences.avoidTolls && r.hasTolls)
        }
    }

    /// `routes` minus the car ones on a road closed to motorcycles, plus the
    /// first such road for the error.
    private func googleRoutesOpenToMotorcycles(_ routes: [GoogleRoute],
                                               fromRider: Bool) async -> (routes: [GoogleRoute], closedRoad: String?) {
        guard let first = routes.first, !first.twoWheeler, let bans = await MotorcycleBans.current() else {
            return (routes, nil)
        }
        let hits = await bans.bannedRuns(on: routes.map(\.coordinates), ignoringLeadingRun: fromRider)
        return (routes.indices.filter { hits[$0] == nil }.map { routes[$0] }, hits.compactMap { $0 }.first)
    }

    /// One MKDirections request for the leg, alternates included (≤3 routes).
    private func directionsRoutes(from: Waypoint?,
                                  to: Waypoint,
                                  preferences: RoutePreferences,
                                  avoidHighways: Bool,
                                  timeout: TimeInterval?) async throws -> [MKRoute] {
        let req = MKDirections.Request()
        if let from, !from.isCurrentLocation {
            req.source = MKMapItem(placemark: MKPlacemark(coordinate: from.coordinate))
        } else {
            req.source = .forCurrentLocation()
        }
        req.destination = MKMapItem(placemark: MKPlacemark(coordinate: to.coordinate))
        req.transportType = .automobile
        req.requestsAlternateRoutes = true
        req.highwayPreference = avoidHighways ? .avoid : .any
        req.tollPreference = preferences.avoidTolls ? .avoid : .any
        let directions = MKDirections(request: req)
        if let timeout {
            return try await Self.calculate(directions, timeout: timeout).routes
        }
        return try await directions.calculate().routes
    }

    /// `routes` minus those that run on a road closed to motorcycles
    /// (`MotorcycleBans`, matched off the main actor), plus the first such
    /// road for the error.
    private func routesOpenToMotorcycles(_ routes: [MKRoute], to: Waypoint,
                                         fromRider: Bool) async -> (routes: [MKRoute], closedRoad: String?) {
        guard !routes.isEmpty, let bans = await MotorcycleBans.current() else { return (routes, nil) }
        let hits = await bans.bannedRuns(on: routes.map { $0.polyline.coordinateList() },
                                         ignoringLeadingRun: fromRider)
        var kept: [MKRoute] = []
        var closedRoad: String?
        for (i, (route, road)) in zip(routes, hits).enumerated() {
            if let road {
                log.warning("Route \(i, privacy: .public) to \(to.name, privacy: .public) uses \(road, privacy: .public), closed to motorcycles — dropped")
                closedRoad = closedRoad ?? road
            } else {
                kept.append(route)
            }
        }
        return (kept, closedRoad)
    }

    /// `directions.calculate()` raced against `timeout`: whichever lands
    /// first resumes the caller; on timeout the request is cancelled. Not a
    /// task-group race — the async `calculate()` ignores task cancellation,
    /// so a group would still wait for MapKit's reply.
    /// ponytail: a late MapKit reply after the timeout is simply dropped.
    ///
    /// MapKit runs the completion handler on the main thread (documented
    /// for `calculate(completionHandler:)`), so it handles the reply in
    /// place instead of hopping through a Task — no extra main-actor hop,
    /// and the non-Sendable response never crosses isolation. Off main it
    /// falls back to the old Task hop instead of trapping. The reply
    /// cancels the timer (`finish`), so no sleeping Task outlives a request.
    private static func calculate(_ directions: MKDirections,
                                  timeout: TimeInterval) async throws -> MKDirections.Response {
        let race = DirectionsRace()
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            race.waiter = cont
            race.timeoutTask = Task { @MainActor in
                try? await Task.sleep(nanoseconds: UInt64(max(0, timeout) * 1_000_000_000))
                guard !Task.isCancelled, race.waiter != nil else { return }
                race.timedOut = true
                directions.cancel()
                race.finish()
            }
            directions.calculate { response, error in
                guard Thread.isMainThread else {
                    // Not expected (documented main); hop rather than
                    // trap mid-ride if a future iOS ever changes it.
                    Task { @MainActor in race.deliver(response, error) }
                    return
                }
                MainActor.assumeIsolated { race.deliver(response, error) }
            }
        }
        if race.timedOut { throw RoutingError.timedOut(seconds: timeout) }
        if let response = race.response { return response }
        if let error = race.error { throw error }
        throw RoutingError.timedOut(seconds: timeout)
    }

    /// Recompute only the legs flagged in `dirtyLegIndices`, mutating
    /// `plan` in place. Runs sequentially on the main actor — for the
    /// common case (a mutation dirties 1–2 legs) that's as fast as
    /// concurrent, and it sidesteps Swift 6 strict-concurrency issues
    /// with `MKRoute` (non-Sendable) crossing task boundaries. MapKit
    /// throttles concurrent `MKDirections` calls anyway, so little is
    /// lost. Selected-option indices on untouched legs are preserved by
    /// `PlannedRoute.setOptions`.
    ///
    /// Legs that DO compute are written back even if a sibling fails,
    /// so a partial network blip doesn't wipe a half-good plan; the
    /// failure is reported after all legs are attempted.
    ///
    /// `isStillLive` is consulted after every network round trip. Each
    /// `calculateLeg` suspends for ~1 s, and `plan.setOptions` on resume
    /// mutates an `@Observable` object the planning UI is bound to. If the
    /// rider cancelled planning during that window the plan is detached but
    /// its SwiftUI observers are mid-teardown, and the late write aborts
    /// with "Invalid Number Of Items In Section" (TestFlight, 1.0.3).
    /// Bailing out here stops the writes at the source rather than only at
    /// the caller. `nil` means "always live", so existing callers and tests
    /// keep the old behaviour.
    ///
    /// The stops stay editable while a leg is being routed, so legs are
    /// followed by id: an index from before the wait may name another leg or
    /// none (a deleted stop crashed here). A leg edited away is dropped,
    /// result and error alike; the edit asks for the legs it made.
    ///
    /// Other `preferences` than the plan's routes were asked for with: they
    /// are all emptied and asked for again, so none of them can be started
    /// meanwhile, and a recompute still running with the old ones stops.
    ///
    /// `timeout` caps each leg's request as in `calculateLeg` (a timed-out
    /// leg counts as failed). nil — the planner — waits as long as MapKit.
    func recompute(_ plan: PlannedRoute,
                   dirtyLegIndices: Set<Int>,
                   preferences: RoutePreferences,
                   timeout: TimeInterval? = nil,
                   isStillLive: (@MainActor () -> Bool)? = nil) async throws {
        var dirty = dirtyLegIndices.filter { plan.legs.indices.contains($0) }.sorted()
        guard !dirty.isEmpty else { return }
        func stillLive() -> Bool { plan.preferences == preferences && (isStillLive?() ?? true) }

        // One engine for the whole plan: a leg's Google call can spend the
        // allowance, which must not turn the remaining legs into Apple ones.
        // A plan that already has Apple legs stays on Apple even when Google
        // is the engine now: its stops were not cut to Google's cap.
        let onApple = plan.staysOnApple || plan.legs.contains { $0.selected.map { $0.google == nil } ?? false }
        let provider: MapProvider = onApple ? .apple : MapProvider.current
        if plan.preferences != preferences {
            if plan.preferences != nil {
                plan.staysOnApple = onApple   // the legs that said so are emptied here
                for i in plan.legs.indices { plan.setOptions([], forLegIndex: i) }
                dirty = Array(plan.legs.indices)
            }
            plan.preferences = preferences
        }
        // A leg of the other engine is emptied and every leg is computed again:
        // a leg that then fails can't be started on its old engine (an empty
        // leg keeps `isComputed` false, so Start stays off).
        let otherEngine = plan.legs.indices.filter {
            plan.legs[$0].selected.map { ($0.google != nil) != (provider == .google) } ?? false
        }
        if !otherEngine.isEmpty {
            guard stillLive() else { return }
            for i in otherEngine { plan.setOptions([], forLegIndex: i) }
            dirty = Array(plan.legs.indices)
        }

        let ids = dirty.map { plan.legs[$0].id }
        var failed: [UUID] = []
        var closed: [(leg: UUID, road: String)] = []
        var throttled = false
        for (n, id) in ids.enumerated() {
            guard stillLive() else { return }
            guard let i = plan.legIndex(id: id) else { continue }
            let leg = plan.legs[i]   // `i` is stale after the await: below it is for the log only
            guard let fromWp = plan.waypoint(id: leg.fromWaypointId),
                  let toWp = plan.waypoint(id: leg.toWaypointId) else {
                failed.append(id)
                continue
            }
            do {
                let opts = try await calculateLeg(from: fromWp, to: toWp, preferences: preferences,
                                                  timeout: timeout, provider: provider)
                // Re-check AFTER the await — this is the window the crash
                // lands in. Returning without throwing is deliberate: the
                // work was abandoned, not failed, so no error is surfaced
                // into a UI that no longer exists.
                guard stillLive() else { return }
                if opts.isEmpty {
                    failed.append(id)
                } else if let now = plan.legIndex(id: id) {
                    plan.setOptions(opts, forLegIndex: now)
                }
            } catch RoutingError.timedOut {
                // No connectivity: fail the remaining legs now instead of
                // waiting out one timeout per leg.
                log.error("Leg \(i) recompute timed out — failing the remaining legs")
                failed += ids[n...]
                break
            } catch let e as MKError where e.code == .loadingThrottled {
                // Apple answers no request for up to a minute: every further
                // one would only fail too and prolong it.
                log.error("Leg \(i) recompute throttled by Apple — failing the remaining legs")
                failed += ids[n...]
                throttled = true
                break
            } catch let e as GoogleAPIError where e.handsOverToApple {
                // A leg spent the allowance or Google refused. Planning: the whole
                // plan again on Apple (one engine per plan). A ride stays on Google: say why.
                guard stillLive() else { return }   // a replaced run says nothing
                guard MapProvider.current == .apple else { throw e }
                try await recompute(plan, dirtyLegIndices: plan.allLegIndices, preferences: preferences,
                                    timeout: timeout, isStillLive: isStillLive)
                return
            } catch RoutingError.onlyRoadsClosedToMotorcycles(let road) {
                // Not a connectivity problem: tell the rider why.
                log.error("Leg \(i) has no route open to motorcycles (\(road, privacy: .public))")
                closed.append((leg: id, road: road))
            } catch {
                log.error("Leg \(i) recompute failed: \(error.localizedDescription, privacy: .public)")
                failed.append(id)
            }
        }

        guard stillLive() else { return }
        // Numbered as the rider sees the plan now.
        let failedNow = failed.compactMap { plan.legIndex(id: $0) }.sorted()
        // Before a closed road, whose way past would be asked for at once.
        if throttled, !failedNow.isEmpty { throw RoutingError.throttled }
        if let road = closed.first(where: { plan.legIndex(id: $0.leg) != nil })?.road {
            throw RoutingError.onlyRoadsClosedToMotorcycles(roadName: road)
        }
        if !failedNow.isEmpty {
            throw RoutingError.legComputationFailed(legIndices: failedNow)
        }
    }

    /// For a ride Google can't guide any further: asks Apple for each leg of
    /// `plan` that has no route, in order, and stops at the first it gets none
    /// for, saying which and why (`recompute` reports one error for the whole
    /// plan, a closed road before anything else). nil: every leg has a route,
    /// or the ride moved on (`isStillLive`).
    func routeMissingLegsOnApple(_ plan: PlannedRoute, preferences: RoutePreferences, timeout: TimeInterval,
                                 isStillLive: @MainActor () -> Bool) async -> (leg: Int, gap: AppleLegGap)? {
        for (i, leg) in plan.legs.enumerated() where !leg.isComputed {
            guard let from = plan.waypoint(id: leg.fromWaypointId),
                  let to = plan.waypoint(id: leg.toWaypointId) else { return (i, .noRoute) }
            do {
                let options = try await calculateLeg(from: from, to: to, preferences: preferences,
                                                     timeout: timeout, provider: .apple)
                guard isStillLive() else { return nil }
                guard !options.isEmpty else { return (i, .noRoute) }
                plan.setOptions(options, forLegIndex: i)
            } catch RoutingError.onlyRoadsClosedToMotorcycles {
                return (i, .closedToMotorcycles)
            } catch let e as MKError where e.code == .directionsNotFound || e.code == .placemarkNotFound {
                log.error("Apple leg \(i): \(e.localizedDescription, privacy: .public)")
                return (i, .noRoute)
            } catch {
                log.error("Apple leg \(i): \(error.localizedDescription, privacy: .public)")
                return (i, .unanswered)
            }
        }
        return nil
    }
}

/// Why a leg has no Apple route (`RoutingService.routeMissingLegsOnApple`).
nonisolated enum AppleLegGap: Equatable {
    /// No signal, a timeout, too many requests: ask again.
    case unanswered
    /// Apple knows of none.
    case noRoute
    /// Every route uses a road closed to motorcycles.
    case closedToMotorcycles
}

/// Result slot for `RoutingService.calculate(_:timeout:)`: the first of
/// MapKit's reply or the timeout resumes `waiter`; the other is a no-op.
private final class DirectionsRace {
    var response: MKDirections.Response?
    var error: Error?
    var timedOut = false
    var waiter: CheckedContinuation<Void, Never>?
    var timeoutTask: Task<Void, Never>?

    func deliver(_ response: MKDirections.Response?, _ error: Error?) {
        self.response = response
        self.error = error
        finish()
    }

    func finish() {
        waiter?.resume()
        waiter = nil
        timeoutTask?.cancel()
        timeoutTask = nil
    }
}

/// Errors surfaced by multi-leg recomputation and bounded route requests.
enum RoutingError: LocalizedError {
    case legComputationFailed(legIndices: [Int])
    case timedOut(seconds: TimeInterval)
    /// Apple refuses requests for a while (too many in a minute).
    case throttled
    /// Every route Apple offered (also avoiding highways), or every car
    /// route Google fell back to, uses a road closed to motorcycles
    /// (`MotorcycleBans`).
    case onlyRoadsClosedToMotorcycles(roadName: String)

    var errorDescription: String? {
        switch self {
        case .legComputationFailed(let idx):
            let list = idx.map { "\($0 + 1)" }.joined(separator: ", ")
            return "Couldn't calculate route segment(s) \(list). Check your connection and try again."
        case .timedOut(let seconds):
            return "No route from Apple within \(Int(seconds)) s. Check your connection and try again."
        case .throttled:
            return "Apple Maps is limiting route requests. Try again in a minute."
        case .onlyRoadsClosedToMotorcycles(let road):
            return "No route without roads closed to motorcycles (\(road))."
        }
    }
}

/// UI-facing wrapper around an `MKRoute`, or a Google route in Google
/// mode (#316): exactly one of `route` / `google` is set. Adds a stable
/// index for the "Route 1/2/3" labelling and exposes display strings so
/// the UI layer doesn't have to redo NumberFormatter ceremony per render.
struct RouteOption: Identifiable, Equatable {
    let id: UUID = UUID()
    let index: Int
    /// Apple's route; nil for a Google one (Apple navigation needs it).
    let route: MKRoute?
    let google: GoogleRoute?

    /// True when this route still uses a highway despite an active
    /// "avoid highways" filter — only ever true on the fallback route
    /// kept when EVERY alternative violated the filter (so the rider
    /// isn't stranded). The UI badges it so the compromise is visible.
    var violatesHighwayFilter: Bool = false
    /// Same, for the "avoid tolls" filter.
    var violatesTollFilter: Bool = false

    /// True if this option breaks any active filter (fallback route).
    var violatesFilter: Bool { violatesHighwayFilter || violatesTollFilter }

    init(index: Int, route: MKRoute, violatesHighwayFilter: Bool = false, violatesTollFilter: Bool = false) {
        self.index = index
        self.route = route
        self.google = nil
        self.violatesHighwayFilter = violatesHighwayFilter
        self.violatesTollFilter = violatesTollFilter
    }

    init(index: Int, google: GoogleRoute, violatesTollFilter: Bool = false) {
        self.index = index
        self.route = nil
        self.google = google
        self.violatesTollFilter = violatesTollFilter
    }

    var label: String { "Route \(index + 1)" }

    var distanceMeters: CLLocationDistance { route?.distance ?? google?.distance ?? 0 }
    var travelTime: TimeInterval { route?.expectedTravelTime ?? google?.duration ?? 0 }
    var advisoryNotices: [String] { route?.advisoryNotices ?? google?.warnings ?? [] }
    var coordinates: [CLLocationCoordinate2D] { route?.polyline.coordinateList() ?? google?.coordinates ?? [] }

    /// "1 h 12 min" / "32 min"
    var travelTimeDisplay: String {
        let total = Int(travelTime)
        let h = total / 3600
        let m = (total % 3600) / 60
        if h > 0 { return "\(h) h \(m) min" }
        return "\(m) min"
    }

    /// ETA as a localised time string, e.g. "15:42"
    var arrivalDisplay: String {
        let arrival = Date().addingTimeInterval(travelTime)
        let f = DateFormatter()
        f.dateStyle = .none
        f.timeStyle = .short
        return f.string(from: arrival)
    }

    /// "via D7" — best-effort summary built from the longest step's
    /// instructions. MKRoute doesn't have a real `summary` property.
    var summary: String {
        if let google { return google.description.isEmpty ? "" : "via \(google.description)" }
        guard let route else { return "" }
        // First step often says "Proceed to <road>" or "Take <road>" —
        // not always parseable. As a heuristic, look at the longest
        // step's instructions and pull out the first capitalised
        // road-like token.
        let longest = route.steps.max(by: { $0.distance < $1.distance })
        let txt = longest?.instructions ?? ""
        if let match = txt.range(of: #"\b[DRER]\d+\b|\b[IDR]/\d+\b|\b\d{1,3}\b"#, options: .regularExpression) {
            return "via \(txt[match])"
        }
        return ""
    }

    static func == (l: RouteOption, r: RouteOption) -> Bool { l.id == r.id }
}
