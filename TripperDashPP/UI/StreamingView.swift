//
//  StreamingView.swift
//  TripperDashPP
//
//  Settings surface. The actual stream lifecycle is driven from
//  MapPickerView: starting navigation (or a free ride) also starts the RTP
//  pipeline (MapViewSource → H264Encoder → RtpPacketizer), and ending it
//  tears it down. This view is settings only — manage bikes, pick units /
//  voice / alerts / map style, clear caches, read the build.
//

import CoreLocation
import OSLog
import StoreKit
import SwiftUI

struct StreamingView: View {
    @Environment(AppStatus.self) private var status
    @Environment(\.dismiss) private var dismiss

    /// Presents the "add bike" form sheet.
    @State private var showAddBike = false

    /// The bike whose name the edit sheet is changing (swipe → Edit).
    @State private var editingBike: SavedBike?

    /// Debug and TestFlight builds only, see `LogExportSection.isAvailable`.
    @State private var canExportLog = false

    /// Allow connecting/editing the garage only when we're not actively
    /// connected or mid-handshake. Idle and error states are both safe
    /// entry points for (re)connecting.
    private var isEditableState: Bool {
        switch status.bikeLink.state {
        case .idle, .error: return true
        case .connecting, .handshaking, .reconnecting, .connected: return false
        }
    }

    /// One bike in the garage list: the rider's name on top, its Wi-Fi SSID
    /// as a monospaced subtitle, a Connect button on the trail. Connect is
    /// disabled while demo mode is on (nothing to connect to) or the link
    /// is busy.
    @ViewBuilder
    private func bikeRow(_ bike: SavedBike) -> some View {
        HStack {
            Image(systemName: "bicycle")
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 2) {
                Text(bike.displayName)
                Text(bike.ssid)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button("Connect") {
                status.connect(to: bike)
                dismiss()
            }
            .buttonStyle(.borderless)
            .disabled(status.bikeLink.demoMode || !isEditableState)
        }
    }

    /// The "add a bike" row: a button that opens a short form sheet where the
    /// rider names the bike and enters its Wi-Fi SSID.
    @ViewBuilder
    private var addBikeRow: some View {
        Button {
            showAddBike = true
        } label: {
            Label("Add bike", systemImage: "plus.circle.fill")
        }
    }

    @State private var showPaywall = false

    /// Apple, or Google when nothing has to be asked first, is set in the
    /// same pass as the tap: a Task here made the segmented control slide to
    /// the new segment, snap back to the old value and slide again.
    private func pickMaps(_ provider: MapProvider) {
        if provider == .apple || (Pro.shared.googleAllowed && GoogleMaps.termsAccepted) {
            status.dashNavSettings.mapProvider = provider
        } else {
            Task { await chooseMaps(provider) }
        }
    }

    private func chooseMaps(_ provider: MapProvider) async {
        if provider == .google {
            guard Pro.shared.isActive else { showPaywall = true; return }
            guard !Pro.shared.exhausted, await GoogleMaps.acceptTerms() else { return }
        }
        status.dashNavSettings.mapProvider = provider
    }

    /// The rider's choice, so tapping Apple while the allowance is spent
    /// sticks; during a ride, the engine it runs on.
    private var shownMaps: MapProvider {
        if status.activeNavigator.isNavigating { return MapProvider.current }
        return status.dashNavSettings.mapProvider == .google && Pro.shared.isActive ? .google : .apple
    }

    private var mapsFooter: String {
        let pro = Pro.shared
        if pro.isActive, pro.exhausted {
            return "This period's Google allowance is used up until \(pro.resetDate.formatted(date: .abbreviated, time: .omitted))."
        }
        return "Google (TripperDash++ Pro): place search, routes and turn-by-turn from Google Maps. The dash map stays OpenStreetMap. Can't be changed while navigating."
    }

    /// A category row: icon and name, the current setting on the trail.
    private func categoryRow(_ title: String, icon: String, value: String) -> some View {
        LabeledContent {
            Text(value)
        } label: {
            Label(title, systemImage: icon)
        }
    }

    var body: some View {
        Form {
            Section {
                if status.savedBikes.bikes.isEmpty {
                    Text("No bikes yet. Add your Tripper's Wi-Fi network below (RE_XXXX_XXXXXX).")
                        .foregroundStyle(.secondary)
                        .font(.footnote)
                } else {
                    ForEach(status.savedBikes.bikes) { bike in
                        bikeRow(bike)
                            .swipeActions {
                                // Deleting drops the iOS Wi-Fi config too —
                                // not while the link is using it. Renaming
                                // is a label only, so it's always offered.
                                if isEditableState {
                                    Button("Delete", role: .destructive) {
                                        status.removeBike(id: bike.id)
                                    }
                                }
                                Button("Edit") { editingBike = bike }
                                    .tint(.blue)
                            }
                    }
                }
                addBikeRow

                Toggle("Demo mode", isOn: Binding(
                    get: { status.bikeLink.demoMode },
                    set: { status.bikeLink.demoMode = $0 }
                ))
                .disabled(!isEditableState)
            } header: {
                Text("Bikes")
            } footer: {
                Text("Demo mode simulates the dash on-screen without the bike — for trying the app without hardware. Everything else (GPS, routing, voice) stays real; nothing is sent over Wi-Fi.")
            }

            // Everything else lives one level down, one page per category, so
            // each page has room for its own explanations.
            Section {
                NavigationLink {
                    MapSettings()
                } label: {
                    categoryRow("Map", icon: "map",
                                value: status.mapStyleSettings.mode.label
                                    + (status.mapStyleSettings.perspective ? " · 3D" : ""))
                }
                NavigationLink {
                    DashDisplaySettings()
                } label: {
                    categoryRow("Dash display", icon: "speedometer",
                                value: status.dashNavSettings.units == .metric ? "km" : "mi")
                }
                NavigationLink {
                    NavigationSettings()
                } label: {
                    categoryRow("Navigation", icon: "arrow.triangle.turn.up.right.diamond",
                                value: status.dashNavSettings.voiceEnabled
                                    ? status.dashNavSettings.voiceLanguage.label : "Voice off")
                }
            }

            // Apple / Google (#316). Google needs TripperDash++ Pro: without
            // it, picking Google opens the paywall and the choice stays Apple.
            if GoogleMaps.apiKey != nil {
                Section {
                    Picker("Maps", selection: Binding(
                        get: { shownMaps },
                        set: { pickMaps($0) }
                    )) {
                        ForEach(MapProvider.allCases) { Text($0.label).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .disabled(status.activeNavigator.isNavigating)
                    if Pro.shared.isActive { AllowanceBar() }
                } header: {
                    Text("Maps")
                } footer: {
                    Text(mapsFooter)
                }
            }

            // Debug and TestFlight builds only, never the App Store: the log
            // carries destination and street names and Wi-Fi network names.
            // On the root page so testers find it first time.
            if canExportLog {
                LogExportSection()
            }

            if GoogleMaps.apiKey != nil {
                Section {
                    NavigationLink {
                        ProSettings()
                    } label: {
                        categoryRow("TripperDash++ Pro", icon: "star.circle",
                                    value: Pro.shared.plan.map(ProSettings.label) ?? "")
                    }
                }
            }

            Section {
                NavigationLink {
                    AboutSettings()
                } label: {
                    categoryRow("About", icon: "info.circle", value: status.buildVersion)
                }
            }

            Section {
                NavigationLink {
                    SupportView()
                } label: {
                    Label {
                        Text("Support TripperDash++")
                    } icon: {
                        Image(systemName: "heart.fill").foregroundStyle(.red)
                    }
                }
            }
        }
        .navigationTitle("Settings")
        .task { canExportLog = await LogExportSection.isAvailable() }
        .sheet(isPresented: $showPaywall) { ProPaywall() }
        .navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $showAddBike) {
            AddBikeSheet { name, ssid in
                status.addBike(name: name, ssid: ssid)
            }
        }
        .sheet(item: $editingBike) { bike in
            AddBikeSheet(editing: bike) { name, _ in
                status.savedBikes.rename(id: bike.id, to: name)
            }
        }
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                Button("Done") { dismiss() }
            }
        }
    }
}

/// Settings → Map.
private struct MapSettings: View {
    @Environment(AppStatus.self) private var status
    #if DEBUG
    @AppStorage("googleSimulateDrive") private var googleSimulate = false
    #endif

    var body: some View {
        Form {
            // The Apple / Google switch is on the root page (#316).
            if MapProvider.current == .google {
                Section("Google Maps") {
                    // Google's terms: the rider must reach them from the app.
                    Link("Google Maps Terms of Service", destination: URL(string: "https://maps.google.com/help/terms_maps/")!)
                    Link("Google Privacy Policy", destination: URL(string: "https://policies.google.com/privacy")!)
                    #if DEBUG
                    Toggle("Simulate the drive (Debug)", isOn: $googleSimulate)
                    #endif
                }
            }

            Section {
                NavigationLink {
                    MapStylePage()
                } label: {
                    LabeledContent("Map style", value: status.mapStyleSettings.look.label)
                }
                Picker("Appearance", selection: Binding(
                    get: { status.mapStyleSettings.mode },
                    set: { status.setMapStyleMode($0) }
                )) {
                    ForEach(MapStyleSettings.Mode.allCases) { m in
                        Text(m.label).tag(m)
                    }
                }
                if status.mapStyleSettings.mode == .auto {
                    LabeledContent("Currently",
                                   value: status.effectiveMapStyle == .dark ? "Dark" : "Light")
                }
                Toggle(isOn: Binding(
                    get: { status.mapStyleSettings.perspective },
                    set: { status.setMapPerspective($0) }
                )) {
                    Text("3D map")
                }
                Picker("Bottom row", selection: Binding(
                    get: { status.dashNavSettings.bottomRow },
                    set: { status.setBottomRow($0) }
                )) {
                    ForEach(DashNavSettings.BottomRow.allCases) { row in
                        Text(row.label).tag(row)
                    }
                }
                Text("Auto follows local sunrise and sunset from your GPS position. 3D tilts the map towards the road ahead and flattens it when you zoom out. Route progress shows the compass in free ride.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                MapCredits(look: status.mapStyleSettings.look)
            }

            MapCacheSection()
        }
        .navigationTitle("Map")
    }
}

private struct MapCredits: View {
    let look: MapLook

    var body: some View {
        Link("Map data © OpenStreetMap contributors",
             destination: URL(string: "https://www.openstreetmap.org/copyright")!)
            .font(.caption)
        if look == .openTopoMap {
            Link("Map style © OpenTopoMap (CC-BY-SA), elevation data SRTM",
                 destination: URL(string: "https://opentopomap.org/about")!)
                .font(.caption)
        }
    }
}

/// Settings → Map → Map style: each look by day (left) and at night (right).
private struct MapStylePage: View {
    @Environment(AppStatus.self) private var status

    var body: some View {
        Form {
            Section {
                ForEach(MapLook.allCases) { row($0) }
            } footer: {
                Text("Left by day, right at night: Appearance decides which one you see. If the server of Road or OpenTopoMap is down, the dash shows the standard map.")
            }
            Section { MapCredits(look: .openTopoMap) }   // its picture is above
        }
        .navigationTitle("Map style")
    }

    private func row(_ look: MapLook) -> some View {
        let chosen = status.mapStyleSettings.look == look
        return Button {
            status.setMapLook(look)
        } label: {
            VStack(alignment: .leading, spacing: 8) {
                Image(look.previewImage)
                    .resizable()
                    .scaledToFit()
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                    .accessibilityHidden(true)
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(look.label).font(.headline)
                        Text(look.note).font(.subheadline).foregroundStyle(.secondary)
                        if chosen, status.mapServerDown {
                            Text("The server doesn't answer now, so the dash shows the standard map.")
                                .font(.subheadline)
                                .foregroundStyle(.orange)
                        }
                    }
                    Spacer()
                    if chosen {
                        Image(systemName: "checkmark").foregroundStyle(.tint).accessibilityHidden(true)
                    }
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(chosen ? .isSelected : [])
    }
}

/// Settings → Dash display: what the dash shows besides the map.
private struct DashDisplaySettings: View {
    @Environment(AppStatus.self) private var status

    var body: some View {
        Form {
            Section {
                Picker("Units", selection: Binding(
                    get: { status.dashNavSettings.units },
                    set: { status.dashNavSettings.units = $0 }
                )) {
                    ForEach(DashNavSettings.UnitSystem.allCases) { u in
                        Text(u.label).tag(u)
                    }
                }
                Picker("Decimal separator", selection: Binding(
                    get: { status.dashNavSettings.decimalSeparator },
                    set: { status.dashNavSettings.decimalSeparator = $0 }
                )) {
                    ForEach(DashNavSettings.DecimalSeparator.allCases) { d in
                        Text(d.label).tag(d)
                    }
                }
                Picker("Clock", selection: Binding(
                    get: { status.dashNavSettings.clockFormat },
                    set: { status.dashNavSettings.clockFormat = $0 }
                )) {
                    ForEach(DashNavSettings.ClockFormat.allCases) { c in
                        Text(c.label).tag(c)
                    }
                }
            }

            Section {
                Toggle(isOn: Binding(
                    get: { status.dashNavSettings.callStateEnabled },
                    set: { status.dashNavSettings.callStateEnabled = $0 }
                )) {
                    Text("Incoming call")
                }

                Toggle(isOn: Binding(
                    get: { status.dashNavSettings.weatherAlertsEnabled },
                    set: { status.dashNavSettings.weatherAlertsEnabled = $0 }
                )) {
                    Text("Weather alerts")
                }
            } header: {
                Text("Notifications")
            } footer: {
                Text("Incoming call shows the caller on the dash. Weather alerts show rain, ice, storms, strong wind or fog on the route ahead, and the sunset time when you'd arrive after dark. Weather is checked while navigating only.")
            }
        }
        .navigationTitle("Dash display")
    }
}

/// Settings → Navigation: voice, ride alerts along the road, live traffic.
private struct NavigationSettings: View {
    @Environment(AppStatus.self) private var status

    var body: some View {
        Form {
            Section("Voice") {
                Toggle(isOn: Binding(
                    get: { status.dashNavSettings.voiceEnabled },
                    set: {
                        status.dashNavSettings.voiceEnabled = $0
                        // Keep the synth's cheap gate in lock-step so a
                        // just-toggled-off setting silences the next prompt
                        // immediately, and toggling off mid-ride stops any
                        // sentence in flight.
                        status.voiceNavigator.enabled = $0
                        if !$0 { status.voiceNavigator.stop() }
                    }
                )) {
                    Text("Spoken turn-by-turn")
                }

                if status.dashNavSettings.voiceEnabled {
                    Picker("Language", selection: Binding(
                        get: { status.dashNavSettings.voiceLanguage },
                        set: { status.dashNavSettings.voiceLanguage = $0 }
                    )) {
                        ForEach(VoiceLanguage.allCases) { l in
                            Text(l.label).tag(l)
                        }
                    }
                    // Waze's "less chatty": drop the ~1 km prompt.
                    Toggle(isOn: Binding(
                        get: { status.dashNavSettings.voiceFewerPrompts },
                        set: { status.dashNavSettings.voiceFewerPrompts = $0 }
                    )) {
                        Text("Fewer voice prompts")
                    }
                }
            }

            Section {
                Toggle(isOn: Binding(
                    get: { status.dashNavSettings.speedCamerasEnabled },
                    set: { status.dashNavSettings.speedCamerasEnabled = $0 }
                )) {
                    Text("Speed cameras")
                }
                // Each spoken alert sits under the alert it speaks, and only
                // shows when there is a voice and something to speak about.
                if status.dashNavSettings.voiceEnabled && status.dashNavSettings.speedCamerasEnabled {
                    Toggle(isOn: Binding(
                        get: { status.dashNavSettings.voiceSpeedCameraEnabled },
                        set: { status.dashNavSettings.voiceSpeedCameraEnabled = $0 }
                    )) {
                        Text("Speak speed-camera alerts")
                    }
                }
                Toggle(isOn: Binding(
                    get: { status.dashNavSettings.roadHazardsEnabled },
                    set: { status.dashNavSettings.roadHazardsEnabled = $0 }
                )) {
                    Text("Road hazards")
                }
                if status.dashNavSettings.roadHazardsEnabled {
                    Toggle(isOn: Binding(
                        get: { status.dashNavSettings.hazardBumpsEnabled },
                        set: { status.dashNavSettings.hazardBumpsEnabled = $0 }
                    )) {
                        Label("Speed bumps", systemImage: "chevron.compact.up")
                    }
                    Toggle(isOn: Binding(
                        get: { status.dashNavSettings.hazardCrossingsEnabled },
                        set: { status.dashNavSettings.hazardCrossingsEnabled = $0 }
                    )) {
                        Label("Railway crossings", systemImage: "xmark")
                    }
                    Toggle(isOn: Binding(
                        get: { status.dashNavSettings.hazardFordsEnabled },
                        set: { status.dashNavSettings.hazardFordsEnabled = $0 }
                    )) {
                        Label("Fords", systemImage: "water.waves")
                    }
                    Toggle(isOn: Binding(
                        get: { status.dashNavSettings.hazardWarningsEnabled },
                        set: { status.dashNavSettings.hazardWarningsEnabled = $0 }
                    )) {
                        Label("Warning signs", systemImage: "exclamationmark.triangle")
                    }
                    Toggle(isOn: Binding(
                        get: { status.dashNavSettings.hazardTollsEnabled },
                        set: { status.dashNavSettings.hazardTollsEnabled = $0 }
                    )) {
                        Label("Toll booths and borders", systemImage: "flag")
                    }
                }
                if status.dashNavSettings.voiceEnabled && status.dashNavSettings.roadHazardsEnabled {
                    Toggle(isOn: Binding(
                        get: { status.dashNavSettings.voiceRoadHazardsEnabled },
                        set: { status.dashNavSettings.voiceRoadHazardsEnabled = $0 }
                    )) {
                        Text("Speak road-hazard alerts")
                    }
                }

                Picker("Speed limit", selection: Binding(
                    get: { status.dashNavSettings.speedLimitDisplay },
                    set: { status.dashNavSettings.speedLimitDisplay = $0 }
                )) {
                    ForEach(DashNavSettings.SpeedLimitDisplay.allCases) { mode in
                        Text(mode.label).tag(mode)
                    }
                }
                if status.dashNavSettings.voiceEnabled && status.dashNavSettings.speedLimitDisplay != .off {
                    Toggle(isOn: Binding(
                        get: { status.dashNavSettings.voiceSpeedLimitEnabled },
                        set: { status.dashNavSettings.voiceSpeedLimitEnabled = $0 }
                    )) {
                        Text("Speak speed-limit warnings")
                    }
                }
                // The spoken warning uses the same tolerance in every sign mode.
                if status.dashNavSettings.speedLimitDisplay == .overOnly
                    || (status.dashNavSettings.voiceEnabled
                        && status.dashNavSettings.voiceSpeedLimitEnabled
                        && status.dashNavSettings.speedLimitDisplay != .off) {
                    Stepper(
                        "Speeding tolerance: +\(status.dashNavSettings.speedLimitOverToleranceDisplay) \(status.dashNavSettings.speedLimitToleranceUnit)",
                        value: Binding(
                            get: { status.dashNavSettings.speedLimitOverToleranceDisplay },
                            set: { status.dashNavSettings.speedLimitOverToleranceDisplay = $0 }
                        ),
                        in: 0...20
                    )
                }
            } header: {
                Text("Alerts")
            } footer: {
                Text("Speed cameras, road hazards (speed bumps, railway crossings, fords, warning signs such as falling rocks, toll booths, border crossings) and limits come from OpenStreetMap data. Road hazards: pick the kinds; in free ride, the railway crossings, fords, toll booths and borders around you, on the map only. Coverage varies and untagged roads show no sign, so treat a missing sign as unknown, not zero."
                     + (status.dashNavSettings.voiceEnabled ? "" : " Turn on spoken turn-by-turn to hear them too."))
            }

            Section {
                Toggle(isOn: Binding(
                    get: { status.dashNavSettings.trafficRerouteEnabled },
                    set: { status.dashNavSettings.trafficRerouteEnabled = $0 }
                )) {
                    Text("Auto-reroute around traffic")
                }
                if status.dashNavSettings.trafficRerouteEnabled {
                    Stepper(
                        "Only if it saves ≥ \(status.dashNavSettings.trafficRerouteSavingMinutes) min",
                        value: Binding(
                            get: { status.dashNavSettings.trafficRerouteSavingMinutes },
                            set: { status.dashNavSettings.trafficRerouteSavingMinutes = $0 }
                        ),
                        in: 1...30
                    )
                }
            } header: {
                Text("Live traffic")
            } footer: {
                Text("While navigating, checks Apple Maps traffic and switches to a faster route to the same destination on its own. With Google Maps, Google handles traffic and this setting has no effect.")
            }

            // Route preferences (avoid highways / tolls) are deliberately not
            // here: they live only behind the planning toolbar's sliders
            // button, so there's a single place to edit them.
        }
        .navigationTitle("Navigation")
    }
}

/// Settings → About: version, bug report, permissions.
private struct AboutSettings: View {
    @Environment(AppStatus.self) private var status

    /// Presents the permissions checklist sheet.
    @State private var showPermissions = false
    @State private var showWhatsNew = false

    var body: some View {
        Form {
            Section("About") {
                // "1.1.0 · abc1234": marketing version, then the short git
                // commit SHA stamped by tools/stamp-git-sha.sh (the commit
                // names the build; the exported log still carries the number).
                LabeledContent("Version", value: "\(status.buildVersion) · \(status.buildCommitSHA)")
                Link(destination: URL(string: "https://github.com/kolaCZek/TripperDashPlusPlus/issues/new")!) {
                    Label("Report a bug", systemImage: "ladybug")
                }
                Button {
                    showPermissions = true
                } label: {
                    Label("Check permissions", systemImage: "checkmark.shield")
                }
                Button {
                    WhatsNew.markSeen()   // read here: don't show it again at launch
                    showWhatsNew = true
                } label: {
                    Label("What's new in \(WhatsNew.version)", systemImage: "sparkles")
                }
            }
        }
        .navigationTitle("About")
        .sheet(isPresented: $showPermissions) {
            PermissionsView()
        }
        .sheet(isPresented: $showWhatsNew) {
            WhatsNewView()
        }
    }
}

/// Settings cell that shows the total on-disk cache footprint (map tiles
/// + speed-limit + speed-camera data) and offers a single "Clear cache"
/// button that wipes all three. Kept as its own `View` (not inlined) so
/// the `@State` for the stats stays scoped — the parent Form re-renders
/// constantly when other settings change and we don't want every
/// keystroke to trigger another disk walk.
private struct MapCacheSection: View {
    @State private var stats: (count: Int, bytes: Int) = (0, 0)
    @State private var isClearing = false

    var body: some View {
        Section("Cache") {
            // One row for the whole on-disk footprint: OSM tiles plus the
            // RideAlerts JSON caches (speed limits + cameras). They all
            // live under Caches/ and are all safe to drop — the app just
            // re-fetches on the next ride.
            LabeledContent("Cached data") {
                statsView(stats)
            }
            Button(role: .destructive) {
                Task {
                    isClearing = true
                    // Clear all three caches. Map tiles are the bulk;
                    // clearing the speed-limit cache is also what fixes a
                    // stale pre-shadow-guard entry still showing a phantom
                    // limit (e.g. a 90 on a 50 street).
                    await TileDiskCache.shared.clearAll()
                    await SpeedLimitService.shared.clearDiskCache()
                    await SpeedCameraService.shared.clearDiskCache()
                    await refresh()
                    isClearing = false
                }
            } label: {
                Label("Clear cache", systemImage: "trash")
            }
            .disabled(isClearing || stats.bytes == 0)
        }
        .task {
            // First appearance: load real numbers (the stats calls are
            // actor-isolated, so the walks don't block the main thread).
            await refresh()
        }
    }

    @ViewBuilder
    private func statsView(_ s: (count: Int, bytes: Int)) -> some View {
        if isClearing {
            ProgressView()
        } else {
            Text(formatStats(s))
                .foregroundStyle(.secondary)
                .monospacedDigit()
        }
    }

    private func refresh() async {
        // Sum all three on-disk caches so the row reflects the true
        // footprint and the button enables whenever ANY cache has data
        // (not just map tiles).
        let tiles = await TileDiskCache.shared.statsAll()
        let limits = await SpeedLimitService.shared.diskCacheStats()
        let cameras = await SpeedCameraService.shared.diskCacheStats()
        stats = (count: tiles.count + limits.count + cameras.count,
                 bytes: tiles.bytes + limits.bytes + cameras.bytes)
    }

    /// Built once, not per render (main-actor-isolated like the view).
    private static let byteFormatter: ByteCountFormatter = {
        let fmt = ByteCountFormatter()
        fmt.allowedUnits = [.useKB, .useMB]
        fmt.countStyle = .file
        return fmt
    }()

    private func formatStats(_ s: (count: Int, bytes: Int)) -> String {
        if s.count == 0 { return "Empty" }
        let files = s.count == 1 ? "1 file" : "\(s.count) files"
        return "\(files) • \(Self.byteFormatter.string(fromByteCount: Int64(s.bytes)))"
    }
}

/// "Export log" (Debug and TestFlight builds only): the app's own log lines (every subsystem starting
/// with `eu.kolaczek`, info level and up) since this launch, as a text file for
/// the share sheet — so a rider can send a field log without a Mac.
/// iOS only lets an app read its current process's entries, so this must
/// be done before the app is quit or killed. `OSLogPreferences` in
/// Info.plist persists the info level, so a long ride isn't rolled out of
/// the memory buffer.
private struct LogExportSection: View {
    @State private var exportURL: URL?
    @State private var isPreparing = false
    @State private var failed = false

    /// Debug build, or a build that StoreKit says isn't from the App Store
    /// (TestFlight and App Review = `.sandbox`; a development-signed build =
    /// `.sandbox`, or `.xcode` with a StoreKit config). No answer (no App
    /// Store account, offline first launch) = hidden; `.task` asks again the
    /// next time Settings opens. The StoreKit check is its own function so
    /// it compiles in Debug too (CI builds Debug only) without a "will never
    /// be executed" warning there.
    nonisolated static func isAvailable() async -> Bool {
        #if DEBUG
        return true
        #else
        return await isNotAppStoreBuild()
        #endif
    }

    nonisolated private static func isNotAppStoreBuild() async -> Bool {
        // Unverified payload is fine: it only shows a button.
        guard let result = try? await AppTransaction.shared else { return false }
        return result.unsafePayloadValue.environment != .production
    }

    var body: some View {
        Section {
            if let url = exportURL {
                ShareLink(item: url) {
                    Label("Share log", systemImage: "square.and.arrow.up")
                }
            } else {
                Button {
                    Task {
                        isPreparing = true
                        exportURL = await Self.writeLog()
                        failed = exportURL == nil
                        isPreparing = false
                    }
                } label: {
                    // Reading a long ride's log takes a while: show it's working.
                    Label {
                        Text(isPreparing ? "Preparing log…" : "Export log")
                    } icon: {
                        if isPreparing { ProgressView() } else { Image(systemName: "doc.text") }
                    }
                }
                .disabled(isPreparing)
            }
        } header: {
            Text("Diagnostics")
        } footer: {
            Text(failed
                 ? "Couldn't read the log."
                 : "Everything the app logged since it was last launched, including destination and street names and Wi-Fi network names. Export it before you close the app.")
        }
    }

    /// Reads and formats off main: a ride's worth of entries takes a while.
    @concurrent nonisolated private static func writeLog() async -> URL? {
        do {
            let store = try OSLogStore(scope: .currentProcessIdentifier)
            let fmt = DateFormatter()
            fmt.locale = Locale(identifier: "en_US_POSIX")
            fmt.dateFormat = "HH:mm:ss.SSS"
            var text = ""
            var read = 0
            // Filtered here, not with an NSPredicate: iOS's OSLogStore doesn't
            // reliably honour a subsystem predicate (FB8518539) and returned
            // nothing at all, so the export was an empty file.
            for case let entry as OSLogEntryLog in try store.getEntries() {
                read += 1
                guard entry.subsystem.hasPrefix("eu.kolaczek") else { continue }
                text += "\(fmt.string(from: entry.date)) [\(entry.category)] \(entry.composedMessage)\n"
            }
            // Never an empty file again: if it's short, this says whether iOS
            // gave us nothing or none of it was ours.
            let info = Bundle.main.infoDictionary
            text = "TripperDash++ \(info?["CFBundleShortVersionString"] ?? "?") (\(info?["CFBundleVersion"] ?? "?")), "
                + "iOS \(ProcessInfo.processInfo.operatingSystemVersionString), "
                + "\(read) log entries read\n" + text
            fmt.dateFormat = "yyyy-MM-dd-HHmm"
            let url = FileManager.default.temporaryDirectory
                .appendingPathComponent("TripperDashPP-log-\(fmt.string(from: Date())).txt")
            try Data(text.utf8).write(to: url, options: .atomic)
            return url
        } catch {
            return nil
        }
    }
}

/// "What's new" sheet: shown once per minor version (1.2.0 and 1.2.1 share
/// one) to riders updating from an earlier version, never after a fresh
/// install. Lives here to avoid a new file in the hand-kept project file.
enum WhatsNew {
    /// Minor version the text below describes. A sheet whose text is for
    /// another version never shows (`test_whats_new.py` pins this to the
    /// app's marketing version, so a new minor release must update it).
    nonisolated static let version = "2.0"
    private static let seenKey = "whatsNew.lastSeen"
    /// Set once in `App.init` (before this launch can save a bike or a
    /// setting), cleared when the sheet is shown, or deferred to the next
    /// launch (not marked seen) by a URL or Siri/Shortcuts launch.
    static var pending = false

    nonisolated static func minor(_ v: String) -> String {
        v.split(separator: ".").prefix(2).joined(separator: ".")
    }

    nonisolated static func shouldShow(current: String, lastSeen: String?,
                                       existingUser: Bool, text: String = version) -> Bool {
        let m = minor(current)
        return m == text && lastSeen != m && (lastSeen != nil || existingUser)
    }

    /// Decide at launch. A rider who never saw any sheet counts as updating
    /// when an earlier version left a bike, a setting or a ride behind.
    /// ponytail: a 1.1 rider with none of those gets no sheet; fine, they
    /// have nothing to compare with.
    static func evaluate(_ d: UserDefaults = .standard,
                         current: String = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "") -> Bool {
        let existing = ["SavedBikes.v1", "dashNavSettings.v11", "mapStyleSettings.v1", "RideStats.lastRide.v1"]
            .contains { d.object(forKey: $0) != nil }
        let show = shouldShow(current: current, lastSeen: d.string(forKey: seenKey), existingUser: existing)
        // Fresh install or already seen: this version's sheet never shows.
        if !show { d.set(minor(current), forKey: seenKey) }
        return show
    }

    static func markSeen() {
        pending = false
        UserDefaults.standard.set(version, forKey: seenKey)
    }

    /// Makar Sankranti (15 Jan 2027) and the harvest festivals around it: the
    /// sheet greets riders in India on 13-17 January 2027. India is told by the
    /// phone's time zone, which needs no location; iOS knows it by two names.
    nonisolated static func isSankranti(_ now: Date = .now, in zone: TimeZone = .current) -> Bool {
        guard ["Asia/Kolkata", "Asia/Calcutta"].contains(zone.identifier) else { return false }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        let day = calendar.dateComponents([.year, .month, .day], from: now)
        return day.year == 2027 && day.month == 1 && (13...17).contains(day.day ?? 0)
    }
}

struct WhatsNewView: View {
    @Environment(\.dismiss) private var dismiss

    private typealias Item = (icon: String, title: String, text: String)

    private var items: [Item] { WhatsNew.isSankranti() ? [greeting] + news : news }

    private let greeting: Item = (
        "sun.max", "Happy Makar Sankranti!",
        "And happy Pongal, Uttarayan, Lohri and Magh Bihu. Wishing you and your family prosperity, and many safe rides in the new season.")

    private let news: [Item] = [
        ("road.lanes", "A map drawn for your dash",
         "Wide roads, road numbers, and names that stay upright whichever way you ride. Settings → Map → Map style has the old map and three more looks, one with hills and contour lines."),
        ("map", "Google Maps",
         "With TripperDash++ Pro, pick Google under Maps in Settings: search, routes, turn-by-turn and the maps in the app come from Google Maps. The dash map stays OpenStreetMap."),
        ("motorcycle", "Motorcycle routes",
         "Where Google Maps offers two-wheeler routes, for example in India, routes are planned for a motorcycle. Up to three alternatives, with traffic."),
        ("arrow.triangle.turn.up.right.diamond", "Turn-by-turn from Google",
         "Google reroutes you when you leave the route. The dash and the voice work as before, in your language."),
    ]

    var body: some View {
        NavigationStack {
            List {
                ForEach(items.indices, id: \.self) { i in
                    Label {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(items[i].title).font(.headline)
                            Text(items[i].text).font(.subheadline).foregroundStyle(.secondary)
                        }
                    } icon: {
                        Image(systemName: items[i].icon)
                    }
                    .padding(.vertical, 4)
                }
                Link(destination: URL(string: "https://tripperdash.kolaczek.cz/changelog")!) {
                    Label("Full changelog", systemImage: "list.bullet.rectangle")
                }
            }
            .navigationTitle("What's new in \(WhatsNew.version)")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Got it") { dismiss() }
                }
            }
        }
    }
}

#Preview {
    NavigationStack { StreamingView() }
        .environment(AppStatus())
}
