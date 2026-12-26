//
//  GoogleRoutes.swift
//  TripperDashPP
//
//  Google mode routing (#316): one Routes API `computeRoutes` call per leg,
//  alternatives included, two-wheeler where Google has it. The route token
//  lets the Navigation SDK drive exactly the alternative the rider picked.
//  Parsers are pure for tests.
//

import CoreLocation
import Foundation

/// One Routes API alternative.
struct GoogleRoute {
    var coordinates: [CLLocationCoordinate2D]
    var distance: CLLocationDistance
    var duration: TimeInterval
    /// Google's short label, e.g. "D7".
    var description: String
    var warnings: [String]
    var hasTolls: Bool
    /// For `GMSNavigator.setDestinationsWithToken(_:completionHandler:)`.
    var routeToken: String?
    /// Asked as TWO_WHEELER (the guidance session must use the same mode).
    var twoWheeler = false
}

/// Where Google has car routes only, learnt from its answers and kept for the
/// app's lifetime, so later legs there skip the two-wheeler request. One leg
/// proves nothing (its stop may just not be reachable by motorcycle), nor do
/// two that share an end: a bad stop fails the leg to it and the leg from it.
/// An area is car-only after two failed legs with no end in common, and never
/// once a two-wheeler route was found in it.
/// shortcut: two such stops before the first good leg still turn an area of a
/// two-wheeler country car-only until relaunch.
nonisolated struct TwoWheelerCoverage {
    /// 2° cell of a leg's start.
    nonisolated private struct Area: Hashable {
        let lat: Int, lon: Int
        init(_ c: CLLocationCoordinate2D) {
            lat = Int((c.latitude / 2).rounded(.down))
            lon = Int((c.longitude / 2).rounded(.down))
        }
    }
    /// A place on a grid of `cells` per degree.
    nonisolated private struct Place: Hashable {
        let lat: Int, lon: Int
        init(_ c: CLLocationCoordinate2D, cells: Double) {
            lat = Int((c.latitude * cells).rounded())
            lon = Int((c.longitude * cells).rounded())
        }
        /// The same or the next cell: one spot can round to either.
        func isNear(_ other: Place) -> Bool { abs(lat - other.lat) <= 1 && abs(lon - other.lon) <= 1 }
    }
    nonisolated private struct Leg: Hashable {
        let from: Place, to: Place
        /// `to` on the grid of `from`, to compare the ends of two legs.
        let toArea: Place
        /// The start to ~1 km (the rider's fix moves between two plans), the end to ~10 m.
        init(_ from: CLLocationCoordinate2D, _ to: CLLocationCoordinate2D) {
            self.from = Place(from, cells: 100)
            self.to = Place(to, cells: 10_000)
            toArea = Place(to, cells: 100)
        }
        func sharesEnd(with other: Leg) -> Bool {
            [from, toArea].contains { $0.isNear(other.from) || $0.isNear(other.toArea) }
        }
    }

    private var carOnlyLegs: [Area: Set<Leg>] = [:]
    /// Two failed legs with no end in common.
    private var carOnly: Set<Area> = []
    private var covered: Set<Area> = []

    func asksTwoWheeler(from: CLLocationCoordinate2D, to: CLLocationCoordinate2D) -> Bool {
        let area = Area(from)
        guard let legs = carOnlyLegs[area] else { return true }
        if legs.contains(Leg(from, to)) { return false }
        return covered.contains(area) || !carOnly.contains(area)
    }

    mutating func foundTwoWheeler(from: CLLocationCoordinate2D) {
        covered.insert(Area(from))
    }

    /// No two-wheeler route, but one for a car. (With neither, the leg says nothing.)
    mutating func foundCarOnly(from: CLLocationCoordinate2D, to: CLLocationCoordinate2D) {
        let area = Area(from), leg = Leg(from, to)
        if carOnlyLegs[area]?.contains(where: { !$0.sharesEnd(with: leg) }) == true { carOnly.insert(area) }
        carOnlyLegs[area, default: []].insert(leg)
    }
}

enum GoogleRoutes {
    private static var coverage = TwoWheelerCoverage()

    static func compute(from origin: CLLocationCoordinate2D, to destination: CLLocationCoordinate2D,
                        preferences: RoutePreferences) async throws -> [GoogleRoute] {
        let asked = coverage.asksTwoWheeler(from: origin, to: destination)
        if asked {
            do {
                let routes = try await request(from: origin, to: destination, preferences: preferences, mode: "TWO_WHEELER")
                if !routes.isEmpty {
                    coverage.foundTwoWheeler(from: origin)
                    return routes
                }
            } catch GoogleAPIError.http(400) {}
        }
        let car = try await request(from: origin, to: destination, preferences: preferences, mode: "DRIVE")
        if asked, !car.isEmpty { coverage.foundCarOnly(from: origin, to: destination) }
        return car
    }

    /// The `computeRoutes` request. Google fills in `tollInfo` only when asked
    /// to; only a rider avoiding tolls needs it.
    static func body(from origin: CLLocationCoordinate2D, to destination: CLLocationCoordinate2D,
                     preferences: RoutePreferences, mode: String) -> [String: Any] {
        func point(_ c: CLLocationCoordinate2D) -> [String: Any] {
            ["location": ["latLng": ["latitude": c.latitude, "longitude": c.longitude]]]
        }
        var body: [String: Any] = [
            "origin": point(origin),
            "destination": point(destination),
            "travelMode": mode,
            "routingPreference": "TRAFFIC_AWARE",
            "computeAlternativeRoutes": true,
            "routeModifiers": ["avoidHighways": preferences.avoidHighways, "avoidTolls": preferences.avoidTolls],
        ]
        if preferences.avoidTolls { body["extraComputations"] = ["TOLLS"] }
        return body
    }

    private static func request(from origin: CLLocationCoordinate2D, to destination: CLLocationCoordinate2D,
                                preferences: RoutePreferences, mode: String) async throws -> [GoogleRoute] {
        let data = try await GoogleMaps.request(
            URL(string: "https://routes.googleapis.com/directions/v2:computeRoutes")!,
            json: body(from: origin, to: destination, preferences: preferences, mode: mode),
            fieldMask: "routes.distanceMeters,routes.duration,routes.polyline.encodedPolyline,routes.description,"
                + "routes.warnings,routes.travelAdvisory.tollInfo,routes.routeToken")
        return try routes(data).map { var r = $0; r.twoWheeler = mode == "TWO_WHEELER"; return r }
    }

    // MARK: - Parsers (pure)

    static func routes(_ data: Data) throws -> [GoogleRoute] {
        let root = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        return (root?["routes"] as? [[String: Any]] ?? []).compactMap { r in
            guard let line = (r["polyline"] as? [String: Any])?["encodedPolyline"] as? String else { return nil }
            let coords = decodePolyline(line)
            guard coords.count >= 2 else { return nil }
            return GoogleRoute(
                coordinates: coords,
                distance: (r["distanceMeters"] as? Double) ?? 0,
                duration: Double((r["duration"] as? String ?? "0s").dropLast()) ?? 0,   // "1234s"
                description: r["description"] as? String ?? "",
                warnings: r["warnings"] as? [String] ?? [],
                hasTolls: (r["travelAdvisory"] as? [String: Any])?["tollInfo"] != nil,
                routeToken: r["routeToken"] as? String)
        }
    }

    /// Google's encoded polyline format (5 decimals).
    static func decodePolyline(_ line: String) -> [CLLocationCoordinate2D] {
        var out: [CLLocationCoordinate2D] = []
        let bytes = Array(line.utf8)
        var i = 0, lat = 0, lon = 0
        func next() -> Int? {
            var result = 0, shift = 0
            while i < bytes.count {
                let b = Int(bytes[i]) - 63
                i += 1
                result |= (b & 0x1f) << shift
                shift += 5
                if b < 0x20 { return (result & 1) != 0 ? ~(result >> 1) : result >> 1 }
            }
            return nil
        }
        while i < bytes.count, let dLat = next(), let dLon = next() {
            lat += dLat
            lon += dLon
            out.append(CLLocationCoordinate2D(latitude: Double(lat) / 1e5, longitude: Double(lon) / 1e5))
        }
        return out
    }
}
