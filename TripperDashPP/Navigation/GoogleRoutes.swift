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

enum GoogleRoutes {
    /// Set once Google answers that two-wheeler routing isn't available
    /// here; later legs go straight to car routes.
    /// shortcut: kept for the app's lifetime, a rider crossing into a
    /// two-wheeler country mid-session gets car routes until relaunch.
    private static var twoWheelerUnavailable = false

    static func compute(from origin: CLLocationCoordinate2D, to destination: CLLocationCoordinate2D,
                        preferences: RoutePreferences) async throws -> [GoogleRoute] {
        if !twoWheelerUnavailable {
            do {
                let routes = try await request(from: origin, to: destination, preferences: preferences, mode: "TWO_WHEELER")
                if !routes.isEmpty { return routes }
            } catch GoogleAPIError.http(400) {}
            twoWheelerUnavailable = true
        }
        return try await request(from: origin, to: destination, preferences: preferences, mode: "DRIVE")
    }

    private static func request(from origin: CLLocationCoordinate2D, to destination: CLLocationCoordinate2D,
                                preferences: RoutePreferences, mode: String) async throws -> [GoogleRoute] {
        func point(_ c: CLLocationCoordinate2D) -> [String: Any] {
            ["location": ["latLng": ["latitude": c.latitude, "longitude": c.longitude]]]
        }
        let body: [String: Any] = [
            "origin": point(origin),
            "destination": point(destination),
            "travelMode": mode,
            "routingPreference": "TRAFFIC_AWARE",
            "computeAlternativeRoutes": true,
            "routeModifiers": ["avoidHighways": preferences.avoidHighways, "avoidTolls": preferences.avoidTolls],
        ]
        let data = try await GoogleMaps.request(
            URL(string: "https://routes.googleapis.com/directions/v2:computeRoutes")!, json: body,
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
