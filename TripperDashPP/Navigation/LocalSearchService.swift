//
//  LocalSearchService.swift
//  TripperDashPP
//
//  Phase 7b — wrapper around MKLocalSearchCompleter for live
//  autocomplete + MKLocalSearch for resolving a completion to a real
//  coordinate. Owns its region bias (200 km box around the current
//  GPS, whole world without a fix). Also asks Photon (an OpenStreetMap
//  geocoder) for the same query, for places Apple Maps doesn't know
//  (issue #267: rural India).
//

import CoreLocation
import Foundation
import MapKit
import os
import SwiftUI

@MainActor
@Observable
final class LocalSearchService: NSObject {

    /// Current autocomplete results. Driven by MKLocalSearchCompleter
    /// delegate callbacks; UI observes this via @Observable.
    private(set) var completions: [MKLocalSearchCompletion] = []
    /// Any error from the most recent completer update.
    private(set) var lastError: String?
    /// OpenStreetMap matches (Photon) for the same query, already with
    /// coordinates. The previous query's rows stay until the next Photon
    /// answer (no flicker while typing); empty offline or when Photon fails.
    /// The Apple results never wait for it.
    private(set) var osmResults: [Destination] = []
    /// Google mode (#316): Places autocomplete rows instead of the Apple
    /// and OSM ones (no coordinate until `resolve`).
    private(set) var googleSuggestions: [PlaceSuggestion] = []

    /// Free-form text the user has typed. Setting this triggers the
    /// underlying MKLocalSearchCompleter.
    var query: String = "" {
        didSet {
            guard query != oldValue else { return }
            applyQuery()
        }
    }

    /// Centre of the search region (typically current GPS). UI sets
    /// this on appear. Setting it
    /// re-applies the current query so suggestions reflect the new
    /// area.
    var biasCenter: CLLocationCoordinate2D? {
        didSet { applyRegion() }
    }

    private let completer = MKLocalSearchCompleter()
    private var osmTask: Task<Void, Never>?
    private var googleTask: Task<Void, Never>?
    /// Autocomplete calls up to the pick's details call are one
    /// Places session; a new one starts after each pick.
    private var googleSession = UUID().uuidString
    private let log = Logger(subsystem: "eu.kolaczek.tripperdashpp", category: "LocalSearch")

    override init() {
        super.init()
        completer.delegate = self
        completer.resultTypes = [.address, .pointOfInterest]
        applyRegion()
    }

    // MARK: - Internals

    private func applyQuery() {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            // Same non-animated path as the delegate callbacks — clearing
            // the field is the single biggest row-count change the List
            // ever sees (N → 0), so it must not animate either.
            applyCompletions([])
            completer.cancel()
            completer.queryFragment = ""
            osmTask?.cancel()
            applyOSM([])
            googleTask?.cancel()
            applyGoogle([])
            return
        }
        if MapProvider.current == .google {
            searchGoogle(trimmed)
            return
        }
        completer.queryFragment = trimmed
        searchOSM(trimmed)
    }

    /// Photon allows search-as-you-type (public Nominatim forbids it), but
    /// it's a free fair-use service: one request 0.5 s after the last key,
    /// from 3 characters, the previous one cancelled.
    /// ponytail: Photon has no SLA; on failure the OSM section just stays
    /// empty. Self-host or switch endpoint if it ever throttles us.
    private func searchOSM(_ text: String) {
        osmTask?.cancel()
        guard text.count >= 3 else { applyOSM([]); return }
        var c = URLComponents(string: "https://photon.komoot.io/api/")!
        c.queryItems = [URLQueryItem(name: "q", value: text), URLQueryItem(name: "limit", value: "8")]
        if let b = biasCenter {
            c.queryItems! += [URLQueryItem(name: "lat", value: String(format: "%.2f", b.latitude)),
                              URLQueryItem(name: "lon", value: String(format: "%.2f", b.longitude))]   // ~1 km: bias only
        }
        var req = URLRequest(url: c.url!, timeoutInterval: 10)
        req.setValue("TripperDashPP/1.0 (https://github.com/kolaCZek/TripperDashPlusPlus)", forHTTPHeaderField: "User-Agent")
        osmTask = Task { [req] in
            try? await Task.sleep(for: .milliseconds(500))
            guard !Task.isCancelled else { return }
            do {
                let (data, _) = try await URLSession.shared.data(for: req)
                guard !Task.isCancelled else { return }
                applyOSM(try Self.photonDestinations(data))
            } catch {
                guard !Task.isCancelled else { return }
                log.debug("photon failed: \(error.localizedDescription, privacy: .public)")
                applyOSM([])
            }
        }
    }

    /// Google autocomplete 0.25 s after the last key, the previous request
    /// cancelled (each one counts inside the session).
    private func searchGoogle(_ text: String) {
        googleTask?.cancel()
        let near = biasCenter, session = googleSession
        googleTask = Task {
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled else { return }
            do {
                let rows = try await GooglePlaces.autocomplete(text, near: near, session: session)
                guard !Task.isCancelled else { return }
                applyGoogle(rows)
                lastError = nil
            } catch GoogleAPIError.unavailable {
                guard !Task.isCancelled else { return }
                applyGoogle([])
                lastError = nil
                completer.queryFragment = text   // Google refused: these keys on Apple
                searchOSM(text)
            } catch {
                guard !Task.isCancelled else { return }
                applyGoogle([])
                lastError = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            }
        }
    }

    /// Photon GeoJSON → destinations. Unnamed hits use "street number";
    /// hits with neither, and repeats of the same name + address (OSM often
    /// has a node and a building for one place), are dropped.
    static func photonDestinations(_ data: Data) throws -> [Destination] {
        let root = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        var seen = Set<String>()
        return (root?["features"] as? [[String: Any]] ?? []).compactMap { f in
            let p = f["properties"] as? [String: Any] ?? [:]
            func s(_ k: String) -> String? { (p[k] as? String).flatMap { $0.isEmpty ? nil : $0 } }
            guard let ll = (f["geometry"] as? [String: Any])?["coordinates"] as? [Double], ll.count == 2
            else { return nil }   // [lon, lat]
            let street = s("street").map { [$0, s("housenumber")].compactMap { $0 }.joined(separator: " ") } ?? ""
            guard let name = s("name") ?? (street.isEmpty ? nil : street) else { return nil }
            let address = [s("name") == nil || street.isEmpty ? nil : street,
                           s("city") ?? s("county"), s("state"), s("country")]
                .compactMap { $0 }.joined(separator: ", ")
            guard seen.insert("\(name)\u{1F}\(address)").inserted else { return nil }
            return Destination(name: name, addressLine: address.isEmpty ? nil : address,
                               coordinate: CLLocationCoordinate2D(latitude: ll[1], longitude: ll[0]))
        }
    }

    /// OSM hits Apple's suggestions don't already list (same title,
    /// case-insensitive), so the OSM section only adds places.
    var osmOnly: [Destination] {
        osmResults.filter { r in
            !completions.contains { $0.title.caseInsensitiveCompare(r.name) == .orderedSame }
        }
    }

    private func applyRegion() {
        // A 200 km square around the rider when we have GPS. Without a fix,
        // the whole world: no guessed country, so a rider anywhere (India,
        // Brazil…) isn't biased towards places far from them.
        if let center = biasCenter {
            completer.region = MKCoordinateRegion(
                center: center,
                latitudinalMeters: 200_000,
                longitudinalMeters: 200_000
            )
        } else {
            completer.region = MKCoordinateRegion(.world)
        }
        // Re-fire the in-flight query so suggestions reflect the new
        // bias.
        if !query.isEmpty { applyQuery() }
    }

    /// Geocode a free-text place name (e.g. a shared "Share to
    /// TripperDash++" label from Google/Apple Maps that carried no
    /// coordinates) into a concrete `Destination`. Natural-language
    /// MKLocalSearch; biased toward `near` when given so an ambiguous name
    /// resolves to the nearby match (e.g. "Zvoleněves" near Prague rather
    /// than "Zvolen" in Slovakia). Returns nil on no results / failure.
    func geocode(_ text: String,
                 near: CLLocationCoordinate2D? = nil) async -> Destination? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        await GoogleMaps.waitUntilReady()   // Siri or a share may have just launched the app
        if MapProvider.current == .google {
            do { return try await GooglePlaces.searchText(trimmed, near: near) } catch let e as GoogleAPIError where e.handsOverToApple {
                log.info("Google off: geocoding on Apple")   // falls through to MapKit below
            } catch {
                log.debug("google geocode failed for \(trimmed, privacy: .public): \(error.localizedDescription, privacy: .public)")
                return nil
            }
        }
        let request = MKLocalSearch.Request()
        request.naturalLanguageQuery = trimmed
        if let near {
            request.region = MKCoordinateRegion(
                center: near,
                latitudinalMeters: 200_000,
                longitudinalMeters: 200_000)
        }
        do {
            let response = try await MKLocalSearch(request: request).start()
            guard let item = response.mapItems.first else { return nil }
            return Destination.from(mapItem: item)
        } catch {
            log.debug("geocode failed for \(trimmed, privacy: .public): \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    /// Fuel station to ride to from `here`, nil when there is none; throws
    /// when the search fails (no network). With `route` (the route ahead
    /// while navigating, or only the current leg on an editable plan) it's
    /// the nearest one ALONG it: 2 km POI circles (MapKit's maxRadius,
    /// reportedly 2 km) centred every 3 km along the route up to 30 km ahead
    /// (plus the end of the route or leg when the last step stops over 1.5 km
    /// short) — at most 11 requests, stopping at the first circle with a
    /// station ahead within 500 m of the route, ranked by
    /// `RouteProjection.bestAhead`. A circle only counts stations whose
    /// projection lies within 2.5 km along the route of its centre, so a
    /// return leg can't make a station behind look ahead. Without a route,
    /// or when nothing qualifies, the straight-line nearest within 20 km.
    /// ponytail: that fallback may be behind the rider or across a river,
    /// and a later circle's slightly-closer station is never seen once one
    /// qualifies.
    static func nearestFuel(to here: CLLocationCoordinate2D,
                            along route: [CLLocationCoordinate2D] = []) async throws -> Destination? {
        if MapProvider.current == .google {
            do { return try await GooglePlaces.nearestFuel(to: here, along: route) }
            catch let e as GoogleAPIError where e.handsOverToApple && MapProvider.current == .apple {}   // Google off: Apple below
        }
        // 33 km = the 30 km horizon + 2 km circle + 500 m gate.
        let projection = RouteProjection(coords: route.map { RouteProjection.Point(latitude: $0.latitude, longitude: $0.longitude) },
                                         trimmedTo: 33_000)
        let rider = RouteProjection.Point(latitude: here.latitude, longitude: here.longitude)
        for (along, centre) in projection.pointsAhead(of: rider, every: 3_000, upTo: 30_000) {
            let items = try await gasStations(around: CLLocationCoordinate2D(latitude: centre.latitude, longitude: centre.longitude),
                                              radius: 2_000)
            let points = items.map {
                RouteProjection.Point(latitude: $0.placemark.coordinate.latitude,
                                      longitude: $0.placemark.coordinate.longitude)
            }
            if let i = projection.bestAhead(of: rider, among: points, within: (along - 2_500)...(along + 2_500),
                                            maxLateralMeters: 500) {
                return Destination.from(mapItem: items[i])
            }
        }
        let items = try await gasStations(around: here, radius: 20_000)
        let origin = CLLocation(latitude: here.latitude, longitude: here.longitude)
        func dist(_ item: MKMapItem) -> CLLocationDistance {
            let c = item.placemark.coordinate
            return CLLocation(latitude: c.latitude, longitude: c.longitude).distance(from: origin)
        }
        return items.min { dist($0) < dist($1) }.map(Destination.from(mapItem:))
    }

    /// Fuel stations within `radius` of `center`; empty on MapKit's "no
    /// results".
    private static func gasStations(around center: CLLocationCoordinate2D,
                                    radius: CLLocationDistance) async throws -> [MKMapItem] {
        let request = MKLocalPointsOfInterestRequest(center: center, radius: radius)   // MapKit caps it at maxRadius
        request.pointOfInterestFilter = MKPointOfInterestFilter(including: [.gasStation])
        do {
            return try await MKLocalSearch(request: request).start().mapItems
        } catch let error as MKError where error.code == .placemarkNotFound {
            return []
        }
    }

    // MARK: - Resolve

    /// `resolve`'s place, or nil when the pick no longer counts: the text was
    /// cleared (closing the sheet does that) or edited while it was looked up.
    /// Then a failure isn't reported either.
    func resolveUnlessEdited(_ resolve: () async throws -> Destination) async throws -> Destination? {
        let typed = query
        do {
            let dest = try await resolve()
            return query == typed ? dest : nil
        } catch {
            guard query == typed else { return nil }
            throw error
        }
    }

    /// Turn an autocomplete row into a real MKMapItem (with coords).
    /// Throws on network failure or zero results.
    func resolve(_ completion: MKLocalSearchCompletion) async throws -> Destination {
        let request = MKLocalSearch.Request(completion: completion)
        let response = try await MKLocalSearch(request: request).start()
        guard let item = response.mapItems.first else {
            throw LocalSearchError.noResults
        }
        return Destination.from(mapItem: item)
    }

    /// Google mode: the row's place details; ends the billing session.
    func resolve(_ suggestion: PlaceSuggestion) async throws -> Destination {
        defer { googleSession = UUID().uuidString }
        do { return try await GooglePlaces.details(suggestion.id, session: googleSession) } catch GoogleAPIError.unavailable {
            applyGoogle([])   // Google refused: its rows are dead, the same text again on Apple
            applyQuery()
            throw GoogleAPIError.unavailable
        }
    }

    /// Reverse-geocode a tapped coordinate into an address line (best
    /// effort — returns nil silently on failure).
    func reverseGeocode(_ coord: CLLocationCoordinate2D) async -> String? {
        let geocoder = CLGeocoder()
        let location = CLLocation(latitude: coord.latitude, longitude: coord.longitude)
        do {
            let placemarks = try await geocoder.reverseGeocodeLocation(location)
            return placemarks.first?.formattedOneLine
        } catch {
            log.debug("reverse-geocode failed: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    enum LocalSearchError: LocalizedError {
        case noResults
        var errorDescription: String? {
            switch self {
            case .noResults: return "No results for that search."
            }
        }
    }
}

// MARK: - MKLocalSearchCompleterDelegate

extension LocalSearchService: MKLocalSearchCompleterDelegate {
    nonisolated func completerDidUpdateResults(_ completer: MKLocalSearchCompleter) {
        let results = completer.results
        Task { @MainActor in
            self.applyCompletions(results)
            self.lastError = nil
        }
    }
    nonisolated func completer(_ completer: MKLocalSearchCompleter, didFailWithError error: Error) {
        let nsError = error as NSError
        let msg = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        // MKErrorDomain code 5 = MKError.directionsNotFound;
        // MKLocalSearchCompleter routinely throws it on empty or single-character
        // queries (Apple's server rejects them). Don't surface to the UI or warn —
        // just clear results so the dropdown closes cleanly.
        let isTransient = nsError.domain == MKErrorDomain && nsError.code == 5
        Task { @MainActor in
            self.applyCompletions([])
            if isTransient {
                self.lastError = nil
            } else {
                self.lastError = msg
                self.log.warning("completer failed: \(msg, privacy: .public)")
            }
        }
    }
}

// MARK: - Completion publishing

private extension LocalSearchService {
    /// Publish a new completer snapshot to the UI.
    ///
    /// Crash this guards against (TestFlight 1.0.2, iPhone 13 Pro Max,
    /// iOS 26.6.1, 76 s after launch on cellular — i.e. someone poking at
    /// the search field): `NSInternalInconsistencyException`
    /// "Invalid Number Of Items In Section" aborting inside
    /// `UICollectionView _endItemAnimationsWithInvalidationContext:`, under
    /// SwiftUI's `UpdateCoalescingCollectionView.performBatchUpdates`. The
    /// whole stack is SwiftUI/UIKit — no app frame beyond `main` — which is
    /// the signature of a List whose backing collection view was told one
    /// item count and handed another.
    ///
    /// `MKLocalSearchCompleter` calls its delegate on every keystroke AND
    /// asynchronously as network results land, and the delegate hop is
    /// `Task { @MainActor in … }` — scheduled at an arbitrary point, with no
    /// coordination with SwiftUI's update cycle. If that write lands while
    /// the List is mid-animation, the counts disagree and UIKit aborts.
    ///
    /// Two mitigations here, neither changing what the user sees:
    ///   1. Skip the write entirely when the visible content is unchanged.
    ///      The completer re-emits identical result sets often (repeat
    ///      keystrokes, throttled retries); every one of those was a free
    ///      chance to collide for no UI benefit.
    ///   2. Apply the change with animations disabled, so the List swaps
    ///      rows outright instead of running a batch-update animation that
    ///      can be invalidated by the next delegate callback mid-flight.
    ///
    /// NOT claimed to be proven: the crash report names no view, so this is
    /// the most probable candidate hardened on reasoning, not a confirmed
    /// root cause. It cannot regress behaviour — worst case the real cause
    /// is elsewhere and this is simply a no-op made cheaper.
    func applyCompletions(_ new: [MKLocalSearchCompletion]) {
        // Compare on what's actually rendered (title + subtitle);
        // MKLocalSearchCompletion has no stable identity of its own and
        // reference equality would defeat the check.
        let unchanged = new.count == completions.count
            && zip(new, completions).allSatisfy {
                $0.title == $1.title && $0.subtitle == $1.subtitle
            }
        guard !unchanged else { return }
        var tx = Transaction()
        tx.disablesAnimations = true
        withTransaction(tx) { completions = new }
    }

    /// Same crash guard as `applyCompletions`.
    func applyGoogle(_ new: [PlaceSuggestion]) {
        guard new != googleSuggestions else { return }
        var tx = Transaction()
        tx.disablesAnimations = true
        withTransaction(tx) { googleSuggestions = new }
    }

    /// Same crash guard as `applyCompletions`: skip unchanged snapshots,
    /// swap rows without animation.
    func applyOSM(_ new: [Destination]) {
        let unchanged = new.map(\.name) == osmResults.map(\.name)
            && new.map(\.addressLine) == osmResults.map(\.addressLine)
        guard !unchanged else { return }
        var tx = Transaction()
        tx.disablesAnimations = true
        withTransaction(tx) { osmResults = new }
    }
}

// MARK: - Helpers

private extension CLPlacemark {
    /// One-line address, defensively built from whatever CLGeocoder
    /// gave us. Czech address order: street + number, postal code,
    /// city.
    var formattedOneLine: String {
        var parts: [String] = []
        if let street = thoroughfare {
            if let num = subThoroughfare {
                parts.append("\(street) \(num)")
            } else {
                parts.append(street)
            }
        }
        if let pc = postalCode, let city = locality {
            parts.append("\(pc) \(city)")
        } else if let city = locality {
            parts.append(city)
        }
        if parts.isEmpty, let name { parts.append(name) }
        return parts.joined(separator: ", ")
    }
}
