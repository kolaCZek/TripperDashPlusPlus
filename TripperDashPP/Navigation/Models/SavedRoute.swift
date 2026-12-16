//
//  SavedRoute.swift
//  TripperDashPP
//
//  feat/saved-routes-gpx — a route the rider imported (GPX) and saved
//  to the on-device library. Distinct from the transient `PlannedRoute`
//  used while actively planning: a `SavedRoute` is the persisted,
//  Codable record; navigating it rebuilds a fresh `PlannedRoute` from
//  these points (origin = live GPS) and lets MKDirections compute the
//  legs, so the existing turn-by-turn / reroute / dash-glyph engine is
//  reused verbatim — no parallel navigation stack.
//
//  Two import shapes funnel into the SAME model (rider-confirmed
//  6/2026):
//    - `.waypoints` — a handful of standalone <wpt> stops. Every point
//      is kept; MKDirections routes between them.
//    - `.track` — a dense <trk>/<rte> trace (potentially thousands of
//      points). Kept at FULL precision in `points` so the preview map,
//      GPX export and Follow track (drawn as is, every point) reproduce the
//      real ride; the Douglas–Peucker reduction to ≤`RoutePoint.navigableCap`
//      via-points is applied transiently at road-navigation time
//      (`beginPlanningFromSavedRoute`), NOT at save time.
//      `totalDistanceMeters` is measured along the trace.
//

import CoreLocation
import Foundation

/// A single navigable point of a saved route. Value type, Codable.
struct RoutePoint: Codable, Identifiable, Hashable, Sendable {
    let id: UUID
    var latitude: Double
    var longitude: Double
    /// Optional label carried from a GPX `<name>` (named <wpt>/<rtept>).
    /// nil for anonymous trackpoints.
    var name: String?

    init(id: UUID = UUID(), latitude: Double, longitude: Double, name: String? = nil) {
        self.id = id
        self.latitude = latitude
        self.longitude = longitude
        self.name = name
    }

    init(id: UUID = UUID(), coordinate: CLLocationCoordinate2D, name: String? = nil) {
        self.id = id
        self.latitude = coordinate.latitude
        self.longitude = coordinate.longitude
        self.name = name
    }

    var coordinate: CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
    }
}

/// Where the route's geometry came from — drives the navigation-time
/// reduction strategy and a small badge in the UI.
enum RouteKind: String, Codable, Sendable {
    /// Standalone GPX `<wpt>` stops: sparse, every one is a real
    /// destination. Kept as-is.
    case waypoints
    /// A dense `<trk>`/`<rte>` trace: simplified to via-points for road navigation.
    case track
}

/// A persisted, importable route in the on-device library.
struct SavedRoute: Codable, Identifiable, Hashable, Sendable {
    let id: UUID
    var name: String
    var kind: RouteKind
    /// Ordered points at full precision. For `.track` the reduction to
    /// ≤`RoutePoint.navigableCap` happens only at road-navigation time
    /// (Follow track uses every point).
    var points: [RoutePoint]
    /// Length measured along the ORIGINAL trace (haversine sum), metres,
    /// without the jumps between recorded segments (`segmentStarts`).
    /// Stored at import so the list doesn't have to recompute, and so a
    /// reduced track still reports its true on-the-ground length. A
    /// planner save or an edited waypoint route stores the routed road
    /// distance instead when it is known (`fromPlan`, `setRoadDistance`).
    var totalDistanceMeters: Double
    /// `points` index where each later recorded GPX `<trkseg>` starts (the
    /// step into it is a recording gap, not ridden road). nil for anything
    /// that isn't a multi-segment track, and for routes saved before it existed.
    var segmentStarts: [Int]?
    /// Original filename (e.g. "alps-day2.gpx"), for display.
    var sourceFilename: String?
    var createdAt: Date

    init(id: UUID = UUID(),
         name: String,
         kind: RouteKind,
         points: [RoutePoint],
         totalDistanceMeters: Double,
         segmentStarts: [Int]? = nil,
         sourceFilename: String? = nil,
         createdAt: Date = .now) {
        self.id = id
        self.name = name
        self.kind = kind
        self.points = points
        self.totalDistanceMeters = totalDistanceMeters
        self.segmentStarts = segmentStarts
        self.sourceFilename = sourceFilename
        self.createdAt = createdAt
    }

    // MARK: - Equatable / Hashable
    //
    // Synthesised (value-based) on purpose — every stored property is
    // Hashable, so SwiftUI sees a row as "changed" when the name, points,
    // or distance change, even though the id is stable. An identity-only
    // `==`/`hash` (l.id == r.id) was the original bug: SavedRouteRow is a
    // separate child view whose `route` is a `let`, so SwiftUI memoises it
    // by equating the old and new value. Identity-only equality reported
    // "unchanged" after a rename/edit, so the row kept the stale name
    // until the list was rebuilt from scratch (sheet reopen). Do NOT
    // reintroduce a custom identity-only conformance here; if a
    // Set<SavedRoute>/dictionary keyed by identity is ever needed, wrap
    // the id instead.

    // MARK: - Derived display

    /// First point's coordinate (route start). nil only for an empty
    /// (malformed) route, which the importer rejects.
    var startCoordinate: CLLocationCoordinate2D? { points.first?.coordinate }
    var endCoordinate: CLLocationCoordinate2D? { points.last?.coordinate }

    /// Human label for the start point: its GPX name, else lat/lon.
    var startName: String { Self.label(for: points.first) }
    /// Human label for the destination point.
    var endName: String { Self.label(for: points.last) }

    /// `First → Last` (the destination alone for a single point) — the
    /// name a planner save gets unless the rider types one.
    static func automaticName(for points: [RoutePoint]) -> String {
        points.count == 1 ? label(for: points[0])
            : "\(label(for: points.first)) → \(label(for: points.last))"
    }

    /// The name, if the rider chose it (typed on save or renamed in the
    /// library) rather than it being `automaticName` of these points.
    var customName: String? {
        name == Self.automaticName(for: points) ? nil : name
    }

    private static func label(for p: RoutePoint?) -> String {
        guard let p else { return "—" }
        if let n = p.name, !n.isEmpty { return n }
        return String(format: "%.4f, %.4f", p.latitude, p.longitude)
    }

    /// "62 km" / "38 mi" / "850 m" — honours the rider's unit choice.
    func distanceDisplay(metric: Bool) -> String {
        let m = totalDistanceMeters
        if metric {
            if m < 1000 { return String(format: "%.0f m", m) }
            if m < 10_000 { return String(format: "%.1f km", m / 1000) }
            return String(format: "%.0f km", m / 1000)
        } else {
            let miles = m / 1609.344
            if miles < 0.1 { return String(format: "%.0f ft", m * 3.280839895) }
            if miles < 10 { return String(format: "%.1f mi", miles) }
            return String(format: "%.0f mi", miles)
        }
    }

    /// Bridge each point into a `Waypoint`. An unnamed first point gets the
    /// "Route start" name; callers can choose to replace it with the live-GPS origin.
    func waypoints() -> [Waypoint] {
        points.enumerated().map { idx, p in
            Waypoint(name: p.name ?? (idx == 0 ? "Route start"
                                      : idx == points.count - 1 ? "Route end"
                                      : "Via \(idx)"),
                     addressLine: nil,
                     coordinate: p.coordinate,
                     isCurrentLocation: false)
        }
    }
}

extension SavedRoute {
    /// A `.waypoints` route built from ALL the planner's points — "plan it
    /// at home, save it, just start it at the bike".
    ///
    /// The live-GPS origin is kept as an ordinary fixed point at
    /// `currentLocation` (the latest fix; the waypoint's own snapshot if
    /// nil), named `currentLocationName` — "Current location" means
    /// nothing in the library. The rider removes it from the plan if they
    /// don't want it. At start, `beginPlanningFromSavedRoute` prepends the
    /// live position again and skips the first point if the rider is
    /// already there (`RouteStartPlanner.droppingReachedStart`).
    ///
    /// Only the points are kept, not the computed `MKRoute`s (not Codable,
    /// and stale by ride day) — legs are recomputed at start with fresh
    /// traffic, so a hand-picked grey alternative is not remembered.
    ///
    /// `roadDistanceMeters` is the plan's routed total when computed;
    /// otherwise the straight-line length between the points, like a GPX
    /// `<wpt>` import. A plan of nothing but the live origin saves nothing.
    static func fromPlan(_ waypoints: [Waypoint],
                         roadDistanceMeters: Double?,
                         currentLocation: CLLocationCoordinate2D? = nil,
                         currentLocationName: String? = nil,
                         now: Date = .now) -> SavedRoute? {
        guard waypoints.contains(where: { !$0.isCurrentLocation }) else { return nil }
        // An empty name (possible from MKMapItem, or a failed geocode) is
        // stored as nil, so labels fall back to coordinates / "Stop N".
        let points = waypoints.map { wp in
            let name = wp.isCurrentLocation ? (currentLocationName ?? "") : wp.name
            return RoutePoint(coordinate: wp.isCurrentLocation ? (currentLocation ?? wp.coordinate) : wp.coordinate,
                              name: name.isEmpty ? nil : name)
        }
        return SavedRoute(
            name: automaticName(for: points),
            kind: .waypoints,
            points: points,
            totalDistanceMeters: roadDistanceMeters
                ?? GPXGeometry.pathLength(points.map(\.coordinate)),
            createdAt: now
        )
    }
}

extension RoutePoint {
    /// Hard cap on navigable via-points for a `.track` route. MKDirections
    /// is called once per leg (point→point), so this bounds the network /
    /// recompute cost. A recorded/imported track keeps its FULL precise
    /// geometry in `SavedRoute.points` (for the preview map, GPX export and
    /// Follow track, which draws every point); this cap is applied only
    /// transiently when a track is handed to the planner
    /// (`beginPlanningFromSavedRoute`; also a long shared Kurviger route),
    /// where Douglas–Peucker picks the 40 most significant points so
    /// MKDirections stays within Apple's rate limits while still hugging the
    /// original line. Google mode: 10 (user decision, #316): every leg is a
    /// route request plus a navigation request, so a track uses as much of
    /// the allowance as it has legs.
    @MainActor static var navigableCap: Int { MapProvider.current == .google ? 10 : 40 }

    /// Above this many points a route's point list is no longer offered
    /// for inline editing (reorder/delete) in the detail view, and its
    /// plan's stop list is hidden during planning — the list would be too
    /// long to scroll and, for a recorded track, the points are shape, not
    /// editable stops. At/below it (a handful of imported `<wpt>` stops)
    /// the editable list is shown. See SavedRouteDetailView / planning UI.
    static let editableListThreshold = 20
}
