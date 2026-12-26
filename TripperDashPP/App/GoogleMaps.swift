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

    /// The one gate: Google needs this build's key, TripperDash++ Pro,
    /// allowance left and Google itself answering (`GoogleMaps.paused`).
    /// A ride keeps the engine it started on, so none of these running out
    /// mid-ride mixes engines; only a ride Google refuses to guide moves to
    /// Apple (`ActiveNavigator.handOverToApple`).
    @MainActor static var current: MapProvider {
        guard GoogleMaps.apiKey != nil else { return .apple }
        let nav = AppStatus.shared.activeNavigator
        if nav.isNavigating { return nav.isGoogleGuided ? .google : .apple }
        return AppStatus.shared.dashNavSettings.mapProvider == .google && Pro.shared.googleAllowed
            && !GoogleMaps.paused ? .google : .apple
    }
}

@MainActor
enum GoogleMaps {
    private static let log = Logger(subsystem: "eu.kolaczek.tripperdashpp", category: "GoogleMaps")

    /// nil before `resolveKey()` ran, in builds without keys, and when
    /// StoreKit can't tell where a Release build came from.
    private(set) static var apiKey: String?

    /// This build's key and the rider's subscription, read once per launch by
    /// whoever needs them first (Siri may launch the app without a screen).
    static func prepare() async {
        if preparing == nil {
            preparing = Task {
                let subscription = Task { await Pro.shared.refresh() }
                await resolveKey()
                await subscription.value
                prepared = true
            }
        }
        await preparing?.value
    }
    private static var preparing: Task<Void, Never>?
    private static var prepared = false
    private static var waitEnds: ContinuousClock.Instant?

    /// For a widget, Siri or a share that may have just launched the app:
    /// `MapProvider.current` is Apple until `prepare` is done. At most 3 s in
    /// all per launch, and only for a rider who chose Google in a build with a
    /// key; everyone else goes straight on.
    static func waitUntilReady() async {
        guard !prepared, inThisBuild, AppStatus.shared.dashNavSettings.mapProvider == .google else { return }
        Task { await prepare() }
        let ends = waitEnds ?? ContinuousClock.now.advanced(by: .seconds(3))
        waitEnds = ends
        while !prepared, !Task.isCancelled, ContinuousClock.now < ends {
            try? await Task.sleep(for: .milliseconds(100))
        }
        log.info("waited for Google, ready=\(prepared, privacy: .public)")
    }

    /// False in builds without keys (CI, forks).
    static var inThisBuild: Bool { bundledKey(appStore: true) != nil || bundledKey(appStore: false) != nil }

    private static func bundledKey(appStore: Bool) -> String? {
        usableKey(Bundle.main.object(forInfoDictionaryKey: appStore ? "GMSApiKeyProd" : "GMSApiKeyTestFlight"))
    }

    /// Without Secrets.xcconfig the Info.plist value is empty or "$(NAME)".
    nonisolated static func usableKey(_ value: Any?) -> String? {
        guard let key = value as? String, !key.isEmpty, !key.hasPrefix("$(") else { return nil }
        return key
    }

    /// At launch, and again when the app comes forward if StoreKit couldn't
    /// answer then. The TestFlight key for Debug, Xcode and TestFlight builds; the production key only for
    /// App Store builds. Both come from the untracked Secrets.xcconfig via
    /// Google.xcconfig and Info.plist.
    static func resolveKey() async {
        guard apiKey == nil, inThisBuild, let appStore = await isAppStoreBuild(),
              apiKey == nil else { return }   // another caller may have been faster
        guard let key = bundledKey(appStore: appStore) else {
            log.info("no Google key for this environment")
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
        // a ride already started; this is what stops new calls
        // (edit route, search, fuel) once the allowance is spent.
        guard Pro.shared.googleAllowed else { throw GoogleAPIError.allowanceUsedUp }
        guard !paused else { throw GoogleAPIError.unavailable }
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
        guard code == 200 else {   // only successful calls count
            log.error("google error: \(String(decoding: data.prefix(300), as: UTF8.self), privacy: .public)")
            // 429: a quota in the Cloud project; 403: billing off or the key refused.
            guard code != 429, code != 403 else { pause(); throw GoogleAPIError.unavailable }
            throw GoogleAPIError.http(code)
        }
        // Geocoding refuses with a 200 and the reason in the body.
        if json == nil, let s = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["status"] as? String,
           ["OVER_QUERY_LIMIT", "OVER_DAILY_LIMIT", "REQUEST_DENIED"].contains(s) {
            pause()
            throw GoogleAPIError.unavailable
        }
        Pro.shared.charge(credits(for: url))
        return data
    }

    /// Set when Google itself refuses (a quota, billing or the key): Apple
    /// takes over until then, and then Google is tried again. Memory only.
    private(set) static var pausedUntil: Date?
    static var paused: Bool { pausedUntil.map { $0 > .now } ?? false }

    /// Google refused on its side: Apple from now on, for half an hour
    /// (a per-minute quota is long over by then; a daily one refuses again).
    static func pause() {
        if !paused { AppStatus.shared.showNotice(GoogleAPIError.unavailable.localizedDescription) }
        pausedUntil = .now + 30 * 60
        log.error("Google refused: Apple for the next 30 min")
    }

    /// Credits one call takes from the Pro allowance, by its kind (routes
    /// are the two-wheeler, toll-aware kind).
    /// shortcut: autocomplete is counted per request although a session
    /// that ends in a pick takes none; refine if the allowance feels tight.
    nonisolated static func credits(for url: URL) -> Double {
        let path = url.path()
        if path.hasSuffix(":computeRoutes") { return 30 }
        if path.hasSuffix(":autocomplete") { return 6 }
        if path.hasSuffix(":searchText") || path.hasSuffix(":searchNearby") { return 64 }
        if path.contains("/geocode/") { return 10 }
        return 50   // a place's details: ends the search session, whatever the fields
    }

    /// One Navigation SDK destination.
    static let navigationDestinationCredits = 50.0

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
    case unavailable
    case allowanceUsedUp
    case http(Int)

    /// Google is off for now, so Apple takes the request over.
    nonisolated var handsOverToApple: Bool {
        switch self {
        case .unavailable, .allowanceUsedUp: true
        default: false
        }
    }

    var errorDescription: String? {
        switch self {
        case .noKey: "Google Maps isn't available in this build."
        case .unavailable: "Google Maps isn't available right now. Apple Maps takes over as soon as no ride is on Google, for about half an hour."
        case .allowanceUsedUp: "The Google allowance is used up (or Pro has ended), so Google can't be used for this any more. Apple Maps takes over as soon as no ride is on Google, until it resets (the date is under the Maps switch in Settings)."
        case .http(let code): "Google Maps request failed (\(code))."
        }
    }
}
