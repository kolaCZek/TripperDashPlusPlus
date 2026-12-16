//
//  GoogleNavSpikeView.swift
//  TripperDashPP
//
//  SPIKE for #316, never merged: does the Google Navigation SDK keep
//  guiding with the screen locked, next to our own background keep-alive?
//  Settings → Google navigation test (Debug and TestFlight builds only).
//  Starts a headless navigation session, logs every turn-by-turn update
//  and a 10 s heartbeat, and shows the longest gap between heartbeats, so
//  one look after unlocking says whether the app was suspended.
//

import CoreLocation
import GoogleNavigation
import StoreKit
import SwiftUI
import UIKit
import os

@Observable
final class GoogleNavSpike: NSObject, GMSNavigatorListener {
    static let shared = GoogleNavSpike()

    private(set) var status = "Idle"
    private(set) var running = false
    private(set) var simulating = false
    private(set) var navInfoCount = 0
    private(set) var lastStep = "–"
    private(set) var longestHeartbeatGap: TimeInterval = 0
    private(set) var keyEnvironment = "?"

    @ObservationIgnored private let log = Logger(subsystem: "eu.kolaczek.tripperdashpp", category: "GoogleNavSpike")
    @ObservationIgnored private var session: GMSNavigationSession?
    @ObservationIgnored private var locationToken: UUID?
    @ObservationIgnored private var heartbeat: Task<Void, Never>?
    @ObservationIgnored private var lastNavInfo: Date?
    @ObservationIgnored private var starting = false
    private static var keyProvided = false

    /// The TestFlight key (quota capped at the free tier) for Debug, Xcode and
    /// TestFlight builds, the production key only for App Store builds. Both
    /// come from the untracked Secrets.xcconfig via Google.xcconfig and Info.plist.
    nonisolated static func apiKey() async -> (key: String, env: String)? {
        let prod = await isAppStoreBuild()
        let name = prod ? "GMSApiKeyProd" : "GMSApiKeyTestFlight"
        guard let key = Bundle.main.object(forInfoDictionaryKey: name) as? String,
              !key.isEmpty, !key.hasPrefix("$(") else { return nil }
        return (key, prod ? "production" : "testflight")
    }

    nonisolated private static func isAppStoreBuild() async -> Bool {
        #if DEBUG
        return false
        #else
        return await isProductionEnvironment()
        #endif
    }

    // shortcut: no answer from StoreKit = TestFlight key, fine for the spike; the real gate turns Google off instead.
    nonisolated private static func isProductionEnvironment() async -> Bool {
        guard let result = try? await AppTransaction.shared else { return false }
        return result.unsafePayloadValue.environment == .production
    }

    func start(to destination: CLLocationCoordinate2D, twoWheeler: Bool, voice: Bool) async {
        guard !running, !starting else { return }
        starting = true
        defer { starting = false }
        guard let found = await Self.apiKey() else {
            status = "No API key in this build (Secrets.xcconfig)"
            return
        }
        let (key, env) = found
        keyEnvironment = env
        if !Self.keyProvided {
            Self.keyProvided = GMSServices.provideAPIKey(key)
            log.info("provideAPIKey env=\(env, privacy: .public) ok=\(Self.keyProvided, privacy: .public)")
        }
        status = "Waiting for Google terms…"
        let accepted = await acceptTerms()
        guard accepted, let session = GMSNavigationServices.createNavigationSession(),
              let navigator = session.navigator else {
            status = "Terms not accepted"
            return
        }
        self.session = session
        session.travelMode = twoWheeler ? .twoWheeler : .driving
        navigator.add(self)
        navigator.voiceGuidance = voice ? .alertsAndGuidance : .silent
        navigator.sendsBackgroundNotifications = false
        session.roadSnappedLocationProvider?.allowsBackgroundLocationUpdates = true
        session.roadSnappedLocationProvider?.startUpdatingLocation()
        session.isStarted = true
        // Our own keep-alive, exactly as a ride holds it.
        locationToken = AppStatus.shared.locationService.start(mode: .mapping)
        running = true
        navInfoCount = 0
        longestHeartbeatGap = 0
        status = "Routing…"
        startHeartbeat()

        guard let waypoint = GMSNavigationWaypoint(location: destination, title: "Spike destination") else {
            status = "Bad destination"
            return
        }
        log.info("setDestinations mode=\(twoWheeler ? "twoWheeler" : "driving", privacy: .public) voice=\(voice, privacy: .public)")
        // Called on the main queue (SDK docs), so no hop and no captured self in a Task.
        navigator.setDestinations([waypoint]) { [weak self] route, error in
            let routeStatus = route?.routeStatus ?? .internalError
            let message = error?.localizedDescription ?? ""
            MainActor.assumeIsolated { self?.routeSet(routeStatus, message) }
        }
    }

    /// The SDK presents its terms dialog on the key window's root view
    /// controller, which is already presenting the Settings sheet: it logged
    /// "already presenting" and dropped the callback. So it gets a key window
    /// of its own for the dialog.
    private func acceptTerms() async -> Bool {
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
        log.info("terms accepted=\(accepted, privacy: .public)")
        return accepted
    }

    private func routeSet(_ routeStatus: GMSRouteStatus, _ message: String) {
        log.info("route status=\(routeStatus.rawValue, privacy: .public) \(message, privacy: .public)")
        guard routeStatus == .OK else {
            status = "Route failed: status \(routeStatus.rawValue) \(message)"
            return
        }
        session?.navigator?.isGuidanceActive = true
        status = "Guiding"
    }

    func toggleSimulation() {
        guard let simulator = session?.locationSimulator else { return }
        if simulating {
            simulator.stopSimulation()
        } else {
            simulator.speedMultiplier = 2
            simulator.simulateLocationsAlongExistingRoute()
        }
        simulating.toggle()
        log.info("simulation=\(self.simulating, privacy: .public)")
    }

    func stop() {
        heartbeat?.cancel()
        session?.locationSimulator?.stopSimulation()
        session?.navigator?.isGuidanceActive = false
        session?.navigator?.clearDestinations()
        session?.roadSnappedLocationProvider?.stopUpdatingLocation()
        session?.isStarted = false
        session = nil
        if let token = locationToken { AppStatus.shared.locationService.stop(token: token) }
        locationToken = nil
        running = false
        simulating = false
        status = "Stopped"
        log.info("stopped navInfo=\(self.navInfoCount, privacy: .public) longestGap=\(Int(self.longestHeartbeatGap), privacy: .public)s")
    }

    /// A suspended app skips beats: the gap between two beats is how long
    /// the process was frozen.
    private func startHeartbeat() {
        heartbeat = Task { [weak self] in
            var last = Date()
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(10))
                guard !Task.isCancelled, let self else { return }
                let now = Date()
                let gap = now.timeIntervalSince(last)
                last = now
                self.longestHeartbeatGap = max(self.longestHeartbeatGap, gap)
                let age = self.lastNavInfo.map { Int(now.timeIntervalSince($0)) } ?? -1
                let state = UIApplication.shared.applicationState == .background ? "background" : "foreground"
                self.log.info("heartbeat gap=\(Int(gap), privacy: .public)s app=\(state, privacy: .public) navInfo=\(self.navInfoCount, privacy: .public) lastNavInfoAge=\(age, privacy: .public)s")
            }
        }
    }

    // MARK: GMSNavigatorListener (main queue per the SDK; snapshot, then hop)

    nonisolated func navigator(_ navigator: GMSNavigator, didUpdate navInfo: GMSNavigationNavInfo) {
        let state = navInfo.navState.rawValue
        let maneuver = navInfo.currentStep.map { Int($0.maneuver.rawValue) } ?? -1
        let road = navInfo.currentStep?.simpleRoadName ?? ""
        let roundabout = navInfo.currentStep?.roundaboutTurnNumber ?? 0
        let meters = Int(navInfo.distanceToCurrentStepMeters)
        Task { @MainActor in
            self.navInfoCount += 1
            self.lastNavInfo = Date()
            self.lastStep = "state \(state) · maneuver \(maneuver) · \(meters) m · \(road)"
            self.log.info("navInfo state=\(state, privacy: .public) maneuver=\(maneuver, privacy: .public) roundabout=\(roundabout, privacy: .public) dist=\(meters, privacy: .public)m road=\(road, privacy: .public)")
        }
    }

    nonisolated func navigator(_ navigator: GMSNavigator, didArriveAt waypoint: GMSNavigationWaypoint) {
        Task { @MainActor in
            self.status = "Arrived"
            self.log.info("arrived")
        }
    }

    nonisolated func navigatorDidChangeRoute(_ navigator: GMSNavigator) {
        Task { @MainActor in self.log.info("route changed (reroute)") }
    }
}

struct GoogleNavSpikeView: View {
    private let spike = GoogleNavSpike.shared
    @State private var destinationText = ""
    @State private var twoWheeler = false
    @State private var voice = false

    var body: some View {
        Form {
            Section {
                TextField("Destination: lat, lon", text: $destinationText)
                    .keyboardType(.numbersAndPunctuation)
                Toggle("Two-wheeler mode (India etc.)", isOn: $twoWheeler)
                Toggle("Google voice guidance", isOn: $voice)
            } footer: {
                Text("Prefilled with your last destination. Two-wheeler routes don't exist in Europe: use car mode there.")
            }
            Section {
                if spike.running {
                    Button(spike.simulating ? "Stop simulated drive" : "Simulate drive along route") {
                        spike.toggleSimulation()
                    }
                    Button("Stop", role: .destructive) { spike.stop() }
                } else {
                    Button("Start Google navigation") {
                        guard let c = coordinate else { return }
                        Task { await spike.start(to: c, twoWheeler: twoWheeler, voice: voice) }
                    }
                    .disabled(coordinate == nil)
                }
            }
            Section("Result") {
                LabeledContent("Status", value: spike.status)
                LabeledContent("Key", value: spike.keyEnvironment)
                LabeledContent("Turn-by-turn updates", value: "\(spike.navInfoCount)")
                LabeledContent("Longest pause", value: "\(Int(spike.longestHeartbeatGap)) s")
                Text(spike.lastStep).font(.footnote).foregroundStyle(.secondary)
            }
        }
        .navigationTitle("Google navigation test")
        .onAppear {
            guard destinationText.isEmpty,
                  let last = AppStatus.shared.recentDestinationsStore.items.first else { return }
            destinationText = String(format: "%.6f, %.6f", last.latitude, last.longitude)
        }
    }

    private var coordinate: CLLocationCoordinate2D? {
        let parts = destinationText.split(separator: ",").compactMap {
            Double($0.trimmingCharacters(in: .whitespaces))
        }
        guard parts.count == 2, abs(parts[0]) <= 90, abs(parts[1]) <= 180 else { return nil }
        return CLLocationCoordinate2D(latitude: parts[0], longitude: parts[1])
    }
}
