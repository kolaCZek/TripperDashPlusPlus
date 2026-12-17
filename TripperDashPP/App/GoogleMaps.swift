//
//  GoogleMaps.swift
//  TripperDashPP
//
//  2.0.0 Google Maps provider (#316): the one switch every Google code
//  path checks (`MapProvider.current`), the API key of this build and the
//  Navigation SDK terms dialog. With Apple selected (the default) or in a
//  build without keys (CI, forks) nothing Google runs.
//

import GoogleNavigation
import StoreKit
import UIKit
import os

/// Who provides search, routing, guidance and the in-app maps. The dash
/// map tiles stay OpenStreetMap either way.
nonisolated enum MapProvider: String, Codable, CaseIterable, Identifiable, Sendable {
    case apple
    case google

    var id: String { rawValue }
    var label: String { self == .apple ? "Apple" : "Google" }

    /// The one gate: Google needs this build's key, TripperDash++ Pro and
    /// allowance left. A ride keeps the engine it started on, so running
    /// out of either mid-ride never mixes engines.
    @MainActor static var current: MapProvider {
        guard GoogleMaps.apiKey != nil else { return .apple }
        let nav = AppStatus.shared.activeNavigator
        if nav.isNavigating { return nav.isGoogleGuided ? .google : .apple }
        return AppStatus.shared.dashNavSettings.mapProvider == .google && Pro.shared.googleAllowed ? .google : .apple
    }
}

@MainActor
enum GoogleMaps {
    private static let log = Logger(subsystem: "eu.kolaczek.tripperdashpp", category: "GoogleMaps")

    /// nil before `resolveKey()` ran, in builds without keys, and when
    /// StoreKit can't tell where a Release build came from.
    private(set) static var apiKey: String?

    /// Once per launch. The TestFlight key for Debug, Xcode and TestFlight builds; the production key only for
    /// App Store builds. Both come from the untracked Secrets.xcconfig via
    /// Google.xcconfig and Info.plist.
    static func resolveKey() async {
        guard apiKey == nil, let appStore = await isAppStoreBuild() else { return }
        let name = appStore ? "GMSApiKeyProd" : "GMSApiKeyTestFlight"
        guard let key = Bundle.main.object(forInfoDictionaryKey: name) as? String,
              !key.isEmpty, !key.hasPrefix("$(") else {
            log.info("no Google key in this build")
            return
        }
        apiKey = key
        let ok = GMSServices.provideAPIKey(key)
        log.info("Google key env=\(appStore ? "production" : "testflight", privacy: .public) ok=\(ok, privacy: .public)")
    }

    /// nil = unknown: Google stays off rather than spend the wrong key.
    nonisolated private static func isAppStoreBuild() async -> Bool? {
        #if DEBUG
        return false
        #else
        guard let result = try? await AppTransaction.shared else { return nil }
        return result.unsafePayloadValue.environment == .production
        #endif
    }

    /// One call to a Google Maps Platform REST API (Places, Routes,
    /// Geocoding) with this build's key. POST when `json` is given; a GET
    /// also carries the key as `key=` (Geocoding wants it there). The iOS
    /// bundle header is what the key's app restriction checks.
    static func request(_ url: URL, json: [String: Any]? = nil, fieldMask: String? = nil) async throws -> Data {
        guard let key = apiKey else { throw GoogleAPIError.noKey }
        // The ride-in-progress rule in `MapProvider.current` keeps Google for
        // a ride already started; this is what stops it paying for new calls
        // (edit route, search, fuel) once the allowance is spent.
        guard Pro.shared.googleAllowed else { throw GoogleAPIError.allowanceUsedUp }
        var url = url
        if json == nil { url.append(queryItems: [URLQueryItem(name: "key", value: key)]) }
        var req = URLRequest(url: url, timeoutInterval: 15)
        req.setValue(key, forHTTPHeaderField: "X-Goog-Api-Key")
        req.setValue(Bundle.main.bundleIdentifier, forHTTPHeaderField: "X-Ios-Bundle-Identifier")
        if let fieldMask { req.setValue(fieldMask, forHTTPHeaderField: "X-Goog-FieldMask") }
        if let json {
            req.httpMethod = "POST"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONSerialization.data(withJSONObject: json)
        }
        let (data, response) = try await URLSession.shared.data(for: req)
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        // One line per billable call (path only, never the key): the
        // exported log is how we count the calls a ride makes.
        log.info("google \(url.host() ?? "", privacy: .public)\(url.path(), privacy: .public) → \(code, privacy: .public)")
        guard code == 200 else {   // Google bills successful calls only
            if code != 429 { log.error("google error: \(String(decoding: data.prefix(300), as: UTF8.self), privacy: .public)") }
            throw code == 429 ? GoogleAPIError.quotaExceeded : GoogleAPIError.http(code)
        }
        Pro.shared.charge(price(for: url))
        return data
    }

    /// List price in USD of one call (Google's first paid tier), counted
    /// against the Pro allowance. Routes are Enterprise (two-wheeler, tolls).
    /// shortcut: autocomplete is charged per request although a session
    /// that ends in a pick is free; refine if the allowance feels tight.
    nonisolated static func price(for url: URL) -> Double {
        let path = url.path()
        if path.hasSuffix(":computeRoutes") { return 0.015 }
        if path.hasSuffix(":autocomplete") { return 0.00283 }
        if path.hasSuffix(":searchText") || path.hasSuffix(":searchNearby") { return 0.032 }
        if path.contains("/geocode/") { return 0.005 }
        return 0.025   // Place Details Enterprise + Atmosphere: what a session-ending call bills, whatever the fields
    }

    /// One Navigation SDK destination (Navigation Request SKU).
    static let navigationDestinationPrice = 0.025

    static var termsAccepted: Bool { GMSNavigationServices.areTermsAndConditionsAccepted() }

    /// Shows the Navigation SDK terms if not accepted yet. The SDK presents
    /// on the key window's root view controller; when that already presents
    /// a sheet (Settings) it logs "already presenting" and drops the
    /// callback, so the dialog gets a temporary window of its own.
    static func acceptTerms() async -> Bool {
        if GMSNavigationServices.areTermsAndConditionsAccepted() { return true }
        guard let scene = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene })
            .first(where: { $0.activationState == .foregroundActive }) else { return false }
        let previousKey = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIViewController()
        window.windowLevel = .alert
        window.makeKeyAndVisible()
        let accepted = await withCheckedContinuation { cont in
            let options = GMSNavigationTermsAndConditionsOptions(companyName: "TripperDash++")
            GMSNavigationServices.showTermsAndConditionsDialogIfNeeded(with: options) { cont.resume(returning: $0) }
        }
        window.isHidden = true
        previousKey?.makeKey()
        log.info("Google terms accepted=\(accepted, privacy: .public)")
        return accepted
    }
}

enum GoogleAPIError: LocalizedError {
    case noKey
    case quotaExceeded
    case allowanceUsedUp
    case http(Int)

    var errorDescription: String? {
        switch self {
        case .noKey: "Google Maps isn't available in this build."
        case .quotaExceeded: "Google Maps is over its request limit right now. Try again later, or switch to Apple under Maps in Settings."
        case .allowanceUsedUp: "Google isn't available: the allowance is used up (or Pro has ended), so this ride can't be changed on Google. Apple Maps takes over from the next ride until it resets (the date is under the Maps switch in Settings)."
        case .http(let code): "Google Maps request failed (\(code))."
        }
    }
}
