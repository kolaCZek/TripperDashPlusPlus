//
//  GooglePlaces.swift
//  TripperDashPP
//
//  Google mode place search (#316): Places API (New) for autocomplete,
//  details, free-text lookup and fuel, Geocoding API for naming a dropped
//  pin. `LocalSearchService` and the pin-naming call sites pick these when
//  `MapProvider.current == .google`; the parsers are pure for tests.
//

import CoreLocation
import Foundation

/// One Google autocomplete row. No coordinate until `GooglePlaces.details`.
struct PlaceSuggestion: Identifiable, Equatable, Sendable {
    let id: String   // Google place id
    let title: String
    let subtitle: String
}

enum GooglePlaces {
    private static let places = "https://places.googleapis.com/v1/"
    private static let placeFields = "displayName,formattedAddress,location"

    // MARK: - Requests

    /// Autocomplete rows for `text`. Every call with the same `session`,
    /// plus the `details` call that ends it, is billed as one session.
    static func autocomplete(_ text: String, near: CLLocationCoordinate2D?,
                             session: String) async throws -> [PlaceSuggestion] {
        var body: [String: Any] = ["input": text, "sessionToken": session]
        if let near { body["locationBias"] = circle(near, radius: 50_000) }
        return try suggestions(try await GoogleMaps.request(URL(string: places + "places:autocomplete")!, json: body))
    }

    static func details(_ placeId: String, session: String) async throws -> Destination {
        var c = URLComponents(string: places + "places/" + placeId)!
        c.queryItems = [URLQueryItem(name: "sessionToken", value: session)]
        guard let d = destination(try await GoogleMaps.request(c.url!, fieldMask: placeFields)) else {
            throw LocalSearchService.LocalSearchError.noResults
        }
        return d
    }

    /// Best match for a free-text place (shared links, Siri), biased to `near`.
    static func searchText(_ text: String, near: CLLocationCoordinate2D?) async throws -> Destination? {
        var body: [String: Any] = ["textQuery": text, "pageSize": 1]
        if let near { body["locationBias"] = circle(near, radius: 50_000) }
        return try await placeList(body, endpoint: "places:searchText").first
    }

    /// Fuel station to ride to: one search along the next 30 km of `route`
    /// (sampled every 1 km), the best one ahead within 500 m of it as
    /// `LocalSearchService.nearestFuel` ranks them; else, or without a
    /// route, the nearest by straight line within 20 km.
    static func nearestFuel(to here: CLLocationCoordinate2D,
                            along route: [CLLocationCoordinate2D]) async throws -> Destination? {
        let projection = RouteProjection(coords: route.map { RouteProjection.Point(latitude: $0.latitude, longitude: $0.longitude) },
                                         trimmedTo: 33_000)
        let rider = RouteProjection.Point(latitude: here.latitude, longitude: here.longitude)
        let ahead = projection.pointsAhead(of: rider, every: 1_000, upTo: 30_000)
        if ahead.count >= 2 {
            let line = encodePolyline(ahead.map { CLLocationCoordinate2D(latitude: $0.point.latitude, longitude: $0.point.longitude) })
            let found = try await placeList(["textQuery": "gas station", "includedType": "gas_station",
                                             "strictTypeFiltering": true, "pageSize": 20,
                                             "searchAlongRouteParameters": ["polyline": ["encodedPolyline": line]]],
                                            endpoint: "places:searchText")
            let points = found.map { RouteProjection.Point(latitude: $0.coordinate.latitude, longitude: $0.coordinate.longitude) }
            if let i = projection.bestAhead(of: rider, among: points, maxLateralMeters: 500) { return found[i] }
        }
        return try await placeList(["includedTypes": ["gas_station"], "maxResultCount": 1,
                                    "rankPreference": "DISTANCE",
                                    "locationRestriction": circle(here, radius: 20_000)],
                                   endpoint: "places:searchNearby").first
    }

    /// Name and address line for a dropped pin; nil on any failure.
    static func placeName(_ coord: CLLocationCoordinate2D) async -> (name: String?, address: String?)? {
        var c = URLComponents(string: "https://maps.googleapis.com/maps/api/geocode/json")!
        c.queryItems = [URLQueryItem(name: "latlng", value: "\(coord.latitude),\(coord.longitude)")]
        guard let data = try? await GoogleMaps.request(c.url!) else { return nil }
        return placeName(data)
    }

    private static func placeList(_ body: [String: Any], endpoint: String) async throws -> [Destination] {
        let data = try await GoogleMaps.request(URL(string: places + endpoint)!, json: body,
                                                fieldMask: placeFields.split(separator: ",").map { "places.\($0)" }.joined(separator: ","))
        let root = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        return (root?["places"] as? [[String: Any]] ?? []).compactMap { destination(from: $0) }
    }

    private static func circle(_ c: CLLocationCoordinate2D, radius: Double) -> [String: Any] {
        let circle: [String: Any] = ["center": ["latitude": c.latitude, "longitude": c.longitude], "radius": radius]
        return ["circle": circle]
    }

    // MARK: - Parsers (pure)

    static func suggestions(_ data: Data) throws -> [PlaceSuggestion] {
        let root = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        var seen = Set<String>()
        return (root?["suggestions"] as? [[String: Any]] ?? []).compactMap { s in
            guard let p = s["placePrediction"] as? [String: Any], let id = p["placeId"] as? String,
                  seen.insert(id).inserted else { return nil }   // query predictions have no place
            let format = p["structuredFormat"] as? [String: Any]
            func text(_ o: Any?) -> String? { (o as? [String: Any])?["text"] as? String }
            guard let title = text(format?["mainText"]) ?? text(p["text"]) else { return nil }
            return PlaceSuggestion(id: id, title: title, subtitle: text(format?["secondaryText"]) ?? "")
        }
    }

    static func destination(_ data: Data) -> Destination? {
        (try? JSONSerialization.jsonObject(with: data) as? [String: Any]).flatMap { destination(from: $0) }
    }

    private static func destination(from p: [String: Any]) -> Destination? {
        guard let loc = p["location"] as? [String: Any],
              let lat = loc["latitude"] as? Double, let lon = loc["longitude"] as? Double else { return nil }
        let coord = CLLocationCoordinate2D(latitude: lat, longitude: lon)
        let name = (p["displayName"] as? [String: Any])?["text"] as? String
        return Destination(name: name ?? String(format: "Pin %.4f, %.4f", lat, lon),
                           addressLine: p["formattedAddress"] as? String, coordinate: coord)
    }

    /// Geocoding JSON → (name, "street, city"), the shape the pin-naming
    /// call sites build from a CLPlacemark: a POI or building name, else
    /// "street number".
    static func placeName(_ data: Data) -> (name: String?, address: String?)? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              root["status"] as? String == "OK",
              let parts = (root["results"] as? [[String: Any]])?.first?["address_components"] as? [[String: Any]]
        else { return nil }
        func part(_ type: String) -> String? {
            parts.first { ($0["types"] as? [String])?.contains(type) == true }?["long_name"] as? String
        }
        let street = part("route").map { [$0, part("street_number")].compactMap { $0 }.joined(separator: " ") }
        let name = part("point_of_interest") ?? part("establishment") ?? part("premise") ?? street
        let address = [part("route"), part("locality")].compactMap { $0 }.joined(separator: ", ")
        return (name, address.isEmpty ? nil : address)
    }

    /// Google's encoded polyline format (5 decimals).
    static func encodePolyline(_ coords: [CLLocationCoordinate2D]) -> String {
        var out = "", prevLat = 0, prevLon = 0
        func put(_ v: Int) {
            var v = v < 0 ? ~(v << 1) : v << 1
            while v >= 0x20 {
                out.unicodeScalars.append(UnicodeScalar(UInt8((0x20 | (v & 0x1f)) + 63)))
                v >>= 5
            }
            out.unicodeScalars.append(UnicodeScalar(UInt8(v + 63)))
        }
        for c in coords {
            let lat = Int((c.latitude * 1e5).rounded()), lon = Int((c.longitude * 1e5).rounded())
            put(lat - prevLat); put(lon - prevLon)
            prevLat = lat; prevLon = lon
        }
        return out
    }
}
