//
//  PermissionsView.swift
//  TripperDashPP
//
//  A self-contained sheet listing every OS permission the app needs, each
//  with a live green-check status and a "Set" button that requests it (or
//  routes to iOS Settings when the permission can only be changed there).
//
//  Presented from Settings → About → "Check permissions".
//
//  Permissions covered (Location, Local Network and Apple Music have usage
//  strings in TripperDashPP-Info.plist; Live Activities is declared there
//  via NSSupportsLiveActivities; Cellular Data needs neither):
//    • Location (When In Use → Always) — CLLocationManager. The app asks
//      for Always, but While Using already keeps the map/wakelock running
//      with the screen off.
//    • Apple Music — MPMediaLibrary. Dash shows the song and its joystick plays/pauses/skips via
//      MPMusicPlayerController.systemMusicPlayer.
//    • Local Network — talking to the dash AP at 192.168.1.1. iOS exposes
//      NO API to read this permission's state, so it's shown as
//      informational; "Set" opens Settings where the toggle lives.
//    • Live Activities — ActivityKit. Lock Screen / Dynamic Island ride
//      card; a Settings-only toggle (no in-app prompt).
//    • Cellular Data — CoreTelephony `CTCellularData`. Map tiles, routing
//      and ride alerts go over cellular while Wi-Fi is on the dash AP.
//      Settings-only toggle; "not restricted" doesn't prove there's a
//      signal or a SIM, only that the app is allowed to use it.
//    • Low Power Mode — not a permission, but iOS slows the CPU while it's
//      on and the dash map renders on the phone. Toggled only in Control
//      Center / Settings → Battery (no public deep link), so no "Set".
//

import SwiftUI
import ActivityKit
import CoreLocation
import CoreTelephony
import MediaPlayer

struct PermissionsView: View {
    @Environment(AppStatus.self) private var status
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase

    /// Apple Music authorization, re-read on appear / foreground.
    @State private var musicStatus: MPMediaLibraryAuthorizationStatus = MPMediaLibrary.authorizationStatus()
    /// Live Activities toggle, re-read on foreground (changed in Settings).
    @State private var liveActivitiesEnabled = ActivityAuthorizationInfo().areActivitiesEnabled
    /// Held for the sheet's lifetime; its state can read "unknown" for a
    /// moment right after creation.
    @State private var cellularData = CTCellularData()
    @State private var cellularState: CTCellularDataRestrictedState = .restrictedStateUnknown
    /// Re-read on foreground: pulling down Control Center to flip it
    /// makes the scene inactive and back.
    @State private var lowPowerMode = ProcessInfo.processInfo.isLowPowerModeEnabled

    var body: some View {
        NavigationStack {
            List {
                Section {
                    row(
                        title: "Location",
                        detail: locationDetail,
                        granted: locationGranted,
                        actionable: locationActionable,
                        action: requestLocation
                    )
                    row(
                        title: "Apple Music",
                        detail: musicDetail,
                        granted: musicStatus == .authorized,
                        actionable: musicStatus != .authorized,
                        action: requestMusic
                    )
                    row(
                        title: "Local Network",
                        detail: "Needed to reach the Tripper dash at 192.168.1.1 over Wi-Fi. iOS can't report this one — check the toggle in Settings.",
                        granted: nil,
                        actionable: true,
                        action: openSettings
                    )
                    row(
                        title: "Cellular Data",
                        detail: cellularDetail,
                        granted: cellularGranted,
                        actionable: cellularState != .notRestricted,
                        action: openSettings
                    )
                    row(
                        title: "Live Activities",
                        detail: liveActivitiesEnabled
                            ? "On — the ride shows on the Lock Screen and in the Dynamic Island."
                            : "Off. Turn on Live Activities in Settings to see the ride on the Lock Screen.",
                        granted: liveActivitiesEnabled,
                        actionable: !liveActivitiesEnabled,
                        action: openSettings
                    )
                } footer: {
                    Text("A green check means the permission is granted. “Set” asks the system for it; if it was denied earlier, iOS only lets you change it in Settings.")
                }
                Section {
                    row(
                        title: "Low Power Mode",
                        detail: lowPowerMode
                            ? "On. iOS slows the phone down, so the dash map can stutter. Turn it off in Control Center or Settings → Battery."
                            : "Off — the phone runs at full speed for the dash.",
                        granted: !lowPowerMode,
                        actionable: false,
                        action: {}
                    )
                } header: {
                    Text("Phone")
                } footer: {
                    Text("Not a permission: a red cross means Low Power Mode is on.")
                }
            }
            .navigationTitle("Permissions")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                musicStatus = MPMediaLibrary.authorizationStatus()
                liveActivitiesEnabled = ActivityAuthorizationInfo().areActivitiesEnabled
                cellularState = cellularData.restrictedState
                lowPowerMode = ProcessInfo.processInfo.isLowPowerModeEnabled
            }
        }
        // Polled, not the update notifier: that callback runs on a
        // background queue, and under default MainActor isolation a closure
        // written here would be MainActor-isolated and trap when called
        // off-main.
        .onAppear { cellularState = cellularData.restrictedState }
    }

    // MARK: - Row builder

    @ViewBuilder
    private func row(
        title: String,
        detail: String,
        granted: Bool?,
        actionable: Bool,
        action: @escaping () -> Void
    ) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                statusIcon(granted)
                Text(title).font(.body.weight(.medium))
                Spacer()
                if actionable {
                    Button("Set", action: action)
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                }
            }
            Text(detail)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(.vertical, 2)
    }

    @ViewBuilder
    private func statusIcon(_ granted: Bool?) -> some View {
        switch granted {
        case .some(true):
            Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
        case .some(false):
            Image(systemName: "xmark.circle.fill").foregroundStyle(.red)
        case .none:
            Image(systemName: "questionmark.circle.fill").foregroundStyle(.secondary)
        }
    }

    // MARK: - Location

    private var locationGranted: Bool {
        let s = status.locationService.authorizationStatus
        return s == .authorizedAlways || s == .authorizedWhenInUse
    }

    /// Actionable (show "Set") until Always is granted. When denied/restricted
    /// the button routes to Settings; otherwise it escalates in-app.
    private var locationActionable: Bool {
        status.locationService.authorizationStatus != .authorizedAlways
    }

    private var locationDetail: String {
        switch status.locationService.authorizationStatus {
        case .authorizedAlways:
            return "Always — the map keeps streaming to the dash with the screen off."
        case .authorizedWhenInUse:
            return "While Using — enough to ride with the screen off. Tap Set for Always if you like."
        case .denied, .restricted:
            return "Denied. Open Settings to allow location (Always)."
        case .notDetermined:
            return "Not set yet. Tap Set to allow location."
        @unknown default:
            return "Unknown state."
        }
    }

    private func requestLocation() {
        switch status.locationService.authorizationStatus {
        case .denied, .restricted:
            openSettings()
        default:
            status.locationService.requestAuthorization()
        }
    }

    // MARK: - Apple Music

    private var musicDetail: String {
        switch musicStatus {
        case .authorized:
            return "Granted — the dash shows the Music app's song and controls playback."
        case .denied, .restricted:
            return "Denied. Open Settings to allow Media & Apple Music."
        case .notDetermined:
            return "Not set yet. Tap Set to allow music control."
        @unknown default:
            return "Unknown state."
        }
    }

    private func requestMusic() {
        switch musicStatus {
        case .notDetermined:
            MPMediaLibrary.requestAuthorization { newStatus in
                Task { @MainActor in musicStatus = newStatus }
            }
        default:
            openSettings()
        }
    }

    // MARK: - Cellular data

    private var cellularGranted: Bool? {
        switch cellularState {
        case .notRestricted: return true
        case .restricted: return false
        default: return nil
        }
    }

    private var cellularDetail: String {
        switch cellularState {
        case .notRestricted:
            return "Allowed — map tiles, routing and ride alerts load over cellular while Wi-Fi is on the dash."
        case .restricted:
            return "Off for this app. Without it nothing loads while the phone is on the dash Wi-Fi — turn it on in Settings."
        default:
            return "Unknown — iOS hasn't reported it yet. Map tiles, routing and ride alerts need cellular data while Wi-Fi is on the dash."
        }
    }

    // MARK: - Settings deep link

    private func openSettings() {
        if let url = URL(string: UIApplication.openSettingsURLString) {
            UIApplication.shared.open(url)
        }
    }
}
