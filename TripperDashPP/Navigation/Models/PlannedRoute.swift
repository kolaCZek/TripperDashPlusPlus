//
//  PlannedRoute.swift
//  TripperDashPP
//
//  feat/route-waypoints — the multi-stop route model.
//
//  Holds an ordered list of `Waypoint`s and, derived from them, an
//  ordered list of `RouteLeg`s. Each leg owns up to 3 `MKRoute`
//  alternatives (one `MKDirections` call) plus the index of the one
//  currently selected. "Pick the route between two points" == "set a
//  leg's selectedOptionIndex" — which is exactly what an in-map tap on
//  an alternative polyline mutates.
//
//  Why a reference type: the planning UI (map + waypoint list) and the
//  recompute driver all mutate the SAME live object and observe each
//  other's changes. @Observable + @MainActor gives us that without a
//  binding tangle. All mutation happens on the main actor — legs hold
//  `MKRoute`, which is main-thread-affined.
//
//  Leg invariant once computed: legs.count == waypoints.count - 1, and
//  legs[i] runs waypoints[i] -> waypoints[i+1].
//

import CoreLocation
import Foundation
import MapKit
import Observation

/// The numbers an alternative offers for roll-up totals. `RouteOption`
/// conforms; currently unused: `PlannedRoute`'s totals read
/// `RouteOption` directly.
protocol LegMetrics {
    var distanceMeters: CLLocationDistance { get }
    var travelTime: TimeInterval { get }
}

extension RouteOption: LegMetrics {}

/// One leg of a multi-stop route: the alternatives between two
/// adjacent waypoints, plus which one is selected.
struct RouteLeg: Identifiable {
    let id: UUID
    let fromWaypointId: UUID
    let toWaypointId: UUID
    /// ≤3 alternatives from a single MKDirections call. Empty while the
    /// leg is awaiting (re)computation.
    var options: [RouteOption]
    /// Index into `options`. Clamped on every mutation so it can never
    /// dangle past the array.
    var selectedOptionIndex: Int

    init(id: UUID = UUID(),
         fromWaypointId: UUID,
         toWaypointId: UUID,
         options: [RouteOption] = [],
         selectedOptionIndex: Int = 0) {
        self.id = id
        self.fromWaypointId = fromWaypointId
        self.toWaypointId = toWaypointId
        self.options = options
        self.selectedOptionIndex = selectedOptionIndex
    }

    /// Currently-selected alternative, or nil if the leg hasn't been
    /// computed yet.
    var selected: RouteOption? {
        guard options.indices.contains(selectedOptionIndex) else { return nil }
        return options[selectedOptionIndex]
    }

    var isComputed: Bool { !options.isEmpty }
}

@MainActor
@Observable
final class PlannedRoute {

    // MARK: - State

    private(set) var waypoints: [Waypoint]
    private(set) var legs: [RouteLeg]

    /// True when this plan came from a recorded/imported `.track` route —
    /// its intermediate waypoints are shape (pass-through via-points), NOT
    /// meaningful stops. The navigation HUD uses this to present the ride
    /// as a single start→finish leg: ETA/remaining scoped to the FINAL
    /// destination and the multi-stop "Stop X of Y / next …" + per-leg
    /// pills suppressed. Defaults false (manual multi-stop planning, where
    /// every waypoint is a real stop the rider chose).
    var isTrack: Bool = false

    /// True when this plan was started from Saved routes (any kind). Such a
    /// plan is never offered for saving again: after `.fromNearest` its
    /// leading stops are gone and unnamed points carry invented names
    /// ("Stop 2", "Route end") — the copy would be worse than the original.
    var isFromLibrary: Bool = false
    /// Stops of a saved or shared route left out because it has too many to
    /// plan (Google's leg cap, or far past Apple's); the planner says so.
    var droppedStops = 0
    /// Stops of a shared route the app found no place for, by name; the
    /// planner says so. Never its destination (`SharedRouteDecision`).
    var missingStops: [String] = []

    /// The Saved routes entry this plan was started from: the plan screen
    /// offers "Follow track" for it (the route as it is, no routing).
    var libraryRouteId: UUID?

    /// The Saved routes entry this plan was saved to from the planner.
    /// A second save (after editing the stops) overwrites that entry
    /// instead of piling up near-identical copies.
    var savedRouteId: UUID?

    /// What the routes were last asked for with (`RoutingService.recompute`);
    /// nil before that, and for legs carried over from another plan.
    var preferences: RoutePreferences?
    /// Its Apple routes were emptied for a preference change: it is still
    /// Apple's, also when Google is the engine now (see `recompute`).
    var staysOnApple = false

    // MARK: - Init

    /// Build from an ordered list of waypoints. Legs start empty —
    /// the caller runs `RoutingService.recompute(_:dirtyLegIndices:preferences:timeout:isStillLive:)`
    /// with `allLegIndices` to fill them.
    init(waypoints: [Waypoint]) {
        precondition(waypoints.count >= 2, "A PlannedRoute needs at least origin + destination")
        self.waypoints = waypoints
        self.legs = Self.makeEmptyLegs(for: waypoints)
    }

    /// Convenience: the classic single-destination case (origin +
    /// destination) so the existing search/preview flow is just n=2.
    convenience init(origin: Waypoint, destination: Waypoint) {
        self.init(waypoints: [origin, destination])
    }

    private static func makeEmptyLegs(for wps: [Waypoint]) -> [RouteLeg] {
        guard wps.count >= 2 else { return [] }
        return (0..<(wps.count - 1)).map { i in
            RouteLeg(fromWaypointId: wps[i].id, toWaypointId: wps[i + 1].id)
        }
    }

    // MARK: - Derived totals (roll-ups over selected options)

    /// Total distance across every selected leg option, meters. 0 until
    /// all legs are computed.
    var totalDistanceMeters: CLLocationDistance {
        legs.reduce(0) { $0 + ($1.selected?.distanceMeters ?? 0) }
    }

    /// Total travel time across every selected leg option, seconds.
    var totalTravelTime: TimeInterval {
        legs.reduce(0) { $0 + ($1.selected?.travelTime ?? 0) }
    }

    /// True once every leg has at least one option selected — i.e. the
    /// route is fully computed and navigable.
    var isComputed: Bool {
        legs.count == waypoints.count - 1
            && !legs.isEmpty
            && legs.allSatisfy { $0.selected != nil }
    }

    /// `isComputed`, and no preference has changed since: the plan may start.
    func isReady(for current: RoutePreferences) -> Bool {
        isComputed && (preferences ?? current) == current
    }

    /// All leg indices — pass to `recompute` for a full (re)build.
    var allLegIndices: Set<Int> { Set(legs.indices) }

    /// "1 h 12 min" across all stops.
    var totalTravelTimeDisplay: String {
        let total = Int(totalTravelTime)
        let h = total / 3600
        let m = (total % 3600) / 60
        if h > 0 { return "\(h) h \(m) min" }
        return "\(m) min"
    }

    // MARK: - Selection (no recompute)

    /// Select alternative `optionIndex` for `legIndex`. Out-of-range
    /// indices are ignored. This is what an in-map tap on a gray
    /// alternative calls.
    func setSelectedOption(legIndex: Int, optionIndex: Int) {
        guard legs.indices.contains(legIndex) else { return }
        guard legs[legIndex].options.indices.contains(optionIndex) else { return }
        legs[legIndex].selectedOptionIndex = optionIndex
    }

    /// Replace `legIndex`'s route with a freshly-computed one that is NOT
    /// one of the leg's existing alternatives — the OFF-route / live-
    /// traffic reroute case. The new `MKRoute` becomes the leg's single
    /// selected option (old alternatives are dropped: they departed from
    /// the pre-reroute position and no longer connect to the rider).
    ///
    /// Without this, `ActiveNavigator.installSwappedRoute` swaps
    /// `activeRoute` but leaves the plan holding the STALE leg geometry;
    /// the route-changed hook then rebuilds the whole-trip blue line from
    /// that stale plan and paints the old road the rider already left —
    /// so no line appears along the road they're actually on.
    func replaceLegRoute(legIndex: Int, with route: MKRoute) {
        guard legs.indices.contains(legIndex) else { return }
        legs[legIndex].options = [RouteOption(index: 0, route: route)]
        legs[legIndex].selectedOptionIndex = 0
    }

    /// Google counterpart: the leg now follows the SDK's new route (its
    /// token belonged to the old one).
    func replaceLegRoute(legIndex: Int, coordinates: [CLLocationCoordinate2D]) {
        guard legs.indices.contains(legIndex), var google = legs[legIndex].selected?.google else { return }
        let meters = GPXGeometry.pathLength(coordinates)
        if google.distance > 0 { google.duration *= meters / google.distance }
        google.distance = meters
        google.coordinates = coordinates
        google.routeToken = nil
        legs[legIndex].options = [RouteOption(index: 0, google: google)]
        legs[legIndex].selectedOptionIndex = 0
    }

    // MARK: - Mutation (returns the leg indices needing recompute)

    /// Insert a waypoint at `index` (clamped to [1, count] so the
    /// origin stays first and a new stop lands before the final
    /// destination by default when index == count-1 is requested via
    /// `insertBeforeDestination`). Returns the leg indices that must be
    /// recomputed.
    @discardableResult
    func addWaypoint(_ wp: Waypoint, at index: Int) -> Set<Int> {
        let clamped = max(1, min(index, waypoints.count))
        waypoints.insert(wp, at: clamped)
        rebuildLegPlaceholders(preservingAround: clamped)
        // Inserting at `clamped` splits the old leg (clamped-1) into two
        // legs (clamped-1) and (clamped). Both need computing.
        return legIndicesTouchingWaypoint(clamped)
    }

    /// Append a stop as the new final destination. Returns dirty legs.
    @discardableResult
    func appendWaypoint(_ wp: Waypoint) -> Set<Int> {
        waypoints.append(wp)
        rebuildLegPlaceholders(preservingAround: waypoints.count - 1)
        // The newly-added last leg is the only dirty one.
        return [legs.count - 1]
    }

    /// Insert a stop just before the final destination (the default
    /// "add a via stop" behaviour). Returns dirty legs.
    @discardableResult
    func insertBeforeDestination(_ wp: Waypoint) -> Set<Int> {
        addWaypoint(wp, at: waypoints.count - 1)
    }

    /// Remove a waypoint by id. Refuses to drop below 2 waypoints.
    /// Returns the leg indices that must be recomputed (the merged leg
    /// across the gap).
    @discardableResult
    func removeWaypoint(id: UUID) -> Set<Int> {
        guard waypoints.count > 2,
              let idx = waypoints.firstIndex(where: { $0.id == id })
        else { return [] }
        waypoints.remove(at: idx)
        rebuildLegPlaceholders(preservingAround: nil)
        // Removing waypoint idx merges legs (idx-1) and (idx) into a
        // single new leg at index (idx-1). Endpoints that survived keep
        // their options (restored in rebuildLegPlaceholders); the merged
        // leg is dirty.
        let merged = max(0, min(idx - 1, legs.count - 1))
        return legs.isEmpty ? [] : [merged]
    }

    /// Move a waypoint (drag-to-reorder in the list). Returns the leg
    /// indices adjacent to BOTH the old and new positions — those are
    /// the segments whose endpoints changed.
    @discardableResult
    func moveWaypoint(from source: Int, to destination: Int) -> Set<Int> {
        guard waypoints.indices.contains(source) else { return [] }
        let dest = max(0, min(destination, waypoints.count - 1))
        guard source != dest else { return [] }
        let wp = waypoints.remove(at: source)
        waypoints.insert(wp, at: dest)
        rebuildLegPlaceholders(preservingAround: nil)
        // Conservative: any leg whose endpoint pair changed. Recompute
        // legs touching the union of old + new neighbourhoods.
        var dirty = legIndicesTouchingWaypoint(source)
        dirty.formUnion(legIndicesTouchingWaypoint(dest))
        // Clamp to valid range.
        return Set(dirty.filter { legs.indices.contains($0) })
    }

    // MARK: - Leg placeholder rebuild

    /// Rebuild `legs` to match the current `waypoints`, preserving the
    /// computed `options`/`selectedOptionIndex` of any leg whose
    /// (fromWaypointId, toWaypointId) pair still exists. Legs whose
    /// endpoints changed come back empty (dirty), so a subsequent
    /// `recompute` only does the minimal MKDirections work.
    ///
    /// `preservingAround` is advisory; the (from,to) id match below is
    /// what actually decides preservation, so reorders/inserts/removes
    /// all reuse untouched legs correctly.
    private func rebuildLegPlaceholders(preservingAround: Int?) {
        // Index existing legs by their endpoint-id pair.
        var byPair: [Pair: RouteLeg] = [:]
        for leg in legs {
            byPair[Pair(leg.fromWaypointId, leg.toWaypointId)] = leg
        }
        var rebuilt: [RouteLeg] = []
        rebuilt.reserveCapacity(max(0, waypoints.count - 1))
        for i in 0..<max(0, waypoints.count - 1) {
            let fromId = waypoints[i].id
            let toId = waypoints[i + 1].id
            if let existing = byPair[Pair(fromId, toId)] {
                // Endpoint pair unchanged — keep its computed options.
                rebuilt.append(existing)
            } else {
                rebuilt.append(RouteLeg(fromWaypointId: fromId, toWaypointId: toId))
            }
        }
        legs = rebuilt
    }

    /// Leg indices that have `waypoints[wpIndex]` as an endpoint.
    private func legIndicesTouchingWaypoint(_ wpIndex: Int) -> Set<Int> {
        var s = Set<Int>()
        // Leg (wpIndex-1) ends at this waypoint; leg (wpIndex) starts at it.
        if legs.indices.contains(wpIndex - 1) { s.insert(wpIndex - 1) }
        if legs.indices.contains(wpIndex) { s.insert(wpIndex) }
        return s
    }

    /// The leg (among `dirty`, without a route yet) a detour point lies on:
    /// the one it makes the smallest detour from (the lower index on a tie).
    /// A leg that already starts or ends within 100 m of the point is skipped:
    /// it has its stop. nil if none is left. Another uncomputed leg is picked
    /// over the right one only if its straight line passes closer.
    func legForDetour(_ point: CLLocationCoordinate2D, among dirty: Set<Int>) -> Int? {
        func extra(_ i: Int) -> Double? {
            guard legs.indices.contains(i), !legs[i].isComputed,
                  let a = waypoint(id: legs[i].fromWaypointId)?.coordinate,
                  let b = waypoint(id: legs[i].toWaypointId)?.coordinate else { return nil }
            let ap = PolylineMath.haversine(a, point), pb = PolylineMath.haversine(point, b)
            guard ap >= 100, pb >= 100 else { return nil }
            return ap + pb - PolylineMath.haversine(a, b)
        }
        return dirty.sorted().compactMap { i in extra(i).map { (i, $0) } }.min { $0.1 < $1.1 }?.0
    }

    // MARK: - Writing back computed options

    /// Assign freshly-computed options to a leg (called by
    /// RoutingService after an MKDirections request). Resets the
    /// selection to the first (fastest) alternative unless a valid
    /// prior selection index still fits.
    func setOptions(_ options: [RouteOption], forLegIndex legIndex: Int) {
        guard legs.indices.contains(legIndex) else { return }
        let prior = legs[legIndex].selectedOptionIndex
        legs[legIndex].options = options
        legs[legIndex].selectedOptionIndex = options.indices.contains(prior) ? prior : 0
    }

    /// Where leg `id` is now; nil once an edit removed it. A leg keeps its
    /// id for as long as its two stops stay neighbours.
    func legIndex(id: UUID) -> Int? {
        legs.firstIndex { $0.id == id }
    }

    /// Waypoint lookup by id (used when seeding the navigator's
    /// per-leg destination).
    func waypoint(id: UUID) -> Waypoint? {
        waypoints.first { $0.id == id }
    }

    /// Update a waypoint's display name / address (e.g. after an async
    /// reverse-geocode of a long-pressed pin). Coordinate and id are
    /// unchanged, so no leg needs recomputing.
    func renameWaypoint(id: UUID, name: String, addressLine: String?) {
        guard let idx = waypoints.firstIndex(where: { $0.id == id }) else { return }
        waypoints[idx].name = name
        waypoints[idx].addressLine = addressLine
    }

    // MARK: - Mid-ride edit

    /// Whether the "Edit route" sheet is offered for this running plan.
    /// Not for a track (its via-points are shape, not stops) nor a dense
    /// plan past the planner's editable-list cutoff — the same reason the
    /// planner hides its stop list there: hundreds of rows aren't editable.
    var isEditableMidRide: Bool {
        !isTrack && waypoints.count <= RoutePoint.editableListThreshold
    }

    /// The stops still ahead while navigating leg `legIndex`: that leg's
    /// destination through the final one. Stops already reached (and the
    /// original origin) are gone.
    static func remainingStops(of plan: PlannedRoute, fromLegIndex legIndex: Int) -> [Waypoint] {
        let first = max(0, legIndex) + 1
        guard first < plan.waypoints.count else { return [] }
        return Array(plan.waypoints[first...])
    }

    /// Waypoints of the replacement plan: the live position as origin,
    /// then the edited stops. Any live-origin row the rider dragged among
    /// the stops is dropped. `nil` with no stop left — there'd be no
    /// route to ride.
    static func replacementWaypoints(currentLocation: CLLocationCoordinate2D,
                                     stops: [Waypoint]) -> [Waypoint]? {
        let real = stops.filter { !$0.isCurrentLocation }
        guard !real.isEmpty else { return nil }
        return [Waypoint.currentLocation(currentLocation)] + real
    }

    /// Reuse the routes (and the rider's picked alternative) of legs whose
    /// two stops are unchanged, so an Edit route Apply (or a widget Fuel
    /// stop) asks Apple only for what changed.
    static func carryComputedLegs(from source: PlannedRoute, into target: PlannedRoute) {
        for (i, leg) in target.legs.enumerated() {
            guard let old = source.legs.first(where: {
                $0.fromWaypointId == leg.fromWaypointId && $0.toWaypointId == leg.toWaypointId
            }), old.isComputed else { continue }
            target.setOptions(old.options, forLegIndex: i)
            target.setSelectedOption(legIndex: i, optionIndex: old.selectedOptionIndex)
        }
    }

    // MARK: - Pair key

    private struct Pair: Hashable {
        let a: UUID
        let b: UUID
        init(_ a: UUID, _ b: UUID) { self.a = a; self.b = b }
    }
}
