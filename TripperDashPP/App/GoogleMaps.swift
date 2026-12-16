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

    /// The one gate. Later also: an active subscription.
    @MainActor static var current: MapProvider {
        GoogleMaps.apiKey == nil ? .apple : AppStatus.shared.dashNavSettings.mapProvider
    }
}

@MainActor
enum GoogleMaps {
    private static let log = Logger(subsystem: "eu.kolaczek.tripperdashpp", category: "GoogleMaps")

    /// nil before `resolveKey()` ran, in builds without keys, and when
    /// StoreKit can't tell where a Release build came from.
    private(set) static var apiKey: String?

    /// Once per launch. The TestFlight key (quota capped at the free tier)
    /// for Debug, Xcode and TestFlight builds; the production key only for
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
