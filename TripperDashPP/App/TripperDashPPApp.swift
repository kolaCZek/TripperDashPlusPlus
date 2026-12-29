//
//  TripperDashPPApp.swift
//  TripperDashPP
//
//  App entry point. Sets up the root scene and shared app state.
//

import AppIntents
import SwiftUI

@main
struct TripperDashPPApp: App {

    /// Single source of truth for global app state (connection status,
    /// streaming counters, planned route). Injected as
    /// `@Environment(AppStatus.self)` into every screen via
    /// `.environment(_:)` on the root scene.
    @State private var status = AppStatus.shared

    init() {
        LiveActivityController.endOrphanedActivities()
        // Let Siri learn the current favorite and saved-route names for the
        // phrases that take them. ponytail: launch-time only — a name added
        // mid-session reaches Siri on the next launch.
        TripperDashShortcuts.updateAppShortcutParameters()
        // 2.1's news is the screen share alone: riders who can't have it yet
        // see the sheet once they update to iOS 27.
        WhatsNew.pending = WhatsNew.evaluate() && ScreenShare.isSupported
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(status)
                .onOpenURL { url in
                    // "Share to TripperDash++": the share extension posts a
                    // tripperdash:// deep link; the OS may also hand us raw
                    // geo:/maps URLs. Both funnel through AppStatus, which
                    // resolves and stages a plan (pre-filling the planner).
                    // A tripperdash://quick?to=… link comes from the home-
                    // screen widgets and runs a widget action instead.
                    status.handleIncomingURL(url)
                }
                .task {
                    // Once-per-launch eviction sweep — removes stale
                    // map tiles and brings the cache under its size
                    // cap. Runs on the actor so it can't race with
                    // live reads/writes from the prerender loop.
                    await TileDiskCache.shared.evictIfNeeded()
                }
                .task { await Tips.finishUpdates() }
                // Google Maps key for this build (TestFlight vs App Store)
                // and the Pro subscription, #316.
                .task { await GoogleMaps.prepare() }
                // The log is for testers (Settings → Export log): an App Store
                // build has no way to send it, so it doesn't keep one.
                .task { if await GoogleMaps.isAppStoreBuild() == true { LogFile.shared.stop() } }
                // Roads closed to motorcycles: load the list, re-download
                // it at most once a day (routing filters on it).
                .task { await MotorcycleBans.refreshIfStale() }
        }
    }
}
