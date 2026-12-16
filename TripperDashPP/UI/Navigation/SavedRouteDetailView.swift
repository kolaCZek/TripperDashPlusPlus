//
//  SavedRouteDetailView.swift
//  TripperDashPP
//
//  feat/saved-routes-gpx — actions for a single saved route: preview its
//  shape on a map, rename, edit its points (add / reorder / delete), export
//  it as GPX, delete the route, and start navigation or Follow track (the
//  route drawn on the dash as it is: a free ride with a track, no routing).
//
//  Start flow (rider-confirmed design):
//    1. Analyse the route's points against the live GPS fix
//       (`RouteStartPlanner.analyze`).
//    2. If the nearest point isn't the first AND starting from first
//       would be a meaningful detour backwards (more than
//       `RouteStartPlanner.promptThresholdMeters`, 300 m, and the rider
//       isn't already at the end), ask the rider:
//       "From the first point" / "From the nearest point".
//    3. Hand the chosen point list to
//       `AppStatus.beginPlanningFromSavedRoute(...)`, which builds a
//       `PlannedRoute` (origin = live location) and kicks off leg
//       computation — exactly the same plan object the manual planner
//       produces, so the existing connect-first "Start navigation" CTA,
//       auto-start, reroute, arrival, and dash-glyph pipeline all apply
//       unchanged.
//    4. Dismiss back to the map picker, which now shows the planning UI
//       for the staged route.
//
//  Editing: points are mutated through `SavedRoutesStore.updatePoints`,
//  which writes a straight-line distance at once (the view then replaces it
//  with the routed distance for waypoint routes) and refuses to drop below 2
//  points. Reorder is offered only for `.waypoints` routes — reordering a
//  `.track` would scramble its recorded shape — while delete is allowed
//  for both (prune a stray via). The preview map reflects edits live.
//

import CoreLocation
import MapKit
import SwiftUI

struct SavedRouteDetailView: View {
    @Environment(AppStatus.self) private var status
    @Environment(SavedRoutesStore.self) private var store
    @Environment(\.dismiss) private var dismiss

    let routeId: UUID

    @State private var draftName = ""
    @State private var showDeleteConfirm = false
    @State private var showStartModeDialog = false
    @State private var pendingDecision: RouteStartDecision?
    @State private var nameCommitted = false
    @State private var editMode: EditMode = .inactive
    @State private var showAddStop = false
    /// GPX export temp-file URL, built on demand when the rider taps
    /// "Export as GPX". Nil until built / after a failed write.
    @State private var exportURL: URL?

    /// Current value from the store (so rename/delete/edit reflect live).
    private var route: SavedRoute? { store.route(id: routeId) }
    private var metric: Bool { status.dashNavSettings.units == .metric }

    var body: some View {
        Group {
            if let route {
                content(route)
            } else {
                // Route was deleted out from under us — pop.
                Color.clear.onAppear { dismiss() }
            }
        }
    }

    @ViewBuilder
    private func content(_ route: SavedRoute) -> some View {
        Form {
            Section {
                SavedRoutePreviewMap(points: route.points)
                    .frame(height: 200)
                    .listRowInsets(EdgeInsets())
            }

            Section("Name") {
                TextField("Route name", text: $draftName)
                    .onSubmit { commitName() }
                    .submitLabel(.done)
            }

            Section("Details") {
                LabeledContent("Start", value: route.startName)
                LabeledContent("End", value: route.endName)
                LabeledContent("Distance", value: route.distanceDisplay(metric: metric))
                LabeledContent("Type", value: route.kind == .waypoints ? "Waypoints" : "Track")
                if let file = route.sourceFilename {
                    LabeledContent("Source", value: file)
                }
            }

            pointsSection(route)

            // Two equal choices: blue = road navigation (the dash's route
            // blue), purple = the track as it is (the dash's track colour).
            Section {
                VStack(spacing: 10) {
                    Button {
                        beginStart(route)
                    } label: {
                        buttonLabel("Start navigation", "play.fill")
                    }
                    .tint(Color(cgColor: MapStyle.light.routeLineColor))
                    Button {
                        follow(route)
                    } label: {
                        buttonLabel("Follow track", "point.topleft.down.curvedto.point.bottomright.up",
                                    enabled: status.canFollowTrack(route))
                    }
                    .tint(Color(cgColor: MapStyle.light.trackLineColor))
                    .disabled(!status.canFollowTrack(route))
                }
                .buttonStyle(.borderedProminent)
                .listRowInsets(EdgeInsets())
                .listRowBackground(Color.clear)
                .disabled(editMode == .active)
            } footer: {
                Text("Start navigation: a route on roads (Apple or Google Maps, per Settings → Maps) through these points, from your current location, with turns and arrival time.\nFollow track: this route on the dash exactly as it is, every point, no turns or rerouting. For off-road. With several bikes, connect first.")
            }

            Section {
                if let url = exportURL {
                    ShareLink(item: url) {
                        Label("Export as GPX", systemImage: "square.and.arrow.up")
                            .frame(maxWidth: .infinity)
                    }
                } else {
                    Button {
                        exportURL = Self.writeGPX(route)
                    } label: {
                        Label("Export as GPX", systemImage: "square.and.arrow.up")
                            .frame(maxWidth: .infinity)
                    }
                }
            } footer: {
                Text("Write this route to a GPX file you can share or save to Files.")
            }

            Section {
                Button(role: .destructive) {
                    showDeleteConfirm = true
                } label: {
                    Label("Delete route", systemImage: "trash")
                        .frame(maxWidth: .infinity)
                }
            }
        }
        .navigationTitle(route.name)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                EditButton()
            }
        }
        .environment(\.editMode, $editMode)
        .onAppear {
            if !nameCommitted { draftName = route.name }
        }
        .onChange(of: route.points) { _, _ in
            // Points edited (delete / reorder) — a previously built GPX is
            // now stale, so drop it and make the rider re-tap Export.
            exportURL = nil
        }
        .onDisappear { commitName() }
        .sheet(isPresented: $showAddStop) {
            DestinationSearchSheet(onPick: { dest in addStop(dest) })
                .environment(status)
                .environment(status.navigationStore)
        }
        .confirmationDialog("Delete this route?",
                            isPresented: $showDeleteConfirm,
                            titleVisibility: .visible) {
            Button("Delete", role: .destructive) {
                store.remove(id: routeId)
                dismiss()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("“\(route.name)” will be removed from your saved routes. This can't be undone.")
        }
        .confirmationDialog("Start from where?",
                            isPresented: $showStartModeDialog,
                            titleVisibility: .visible) {
            Button("From the first point") { launch(route, mode: .fromFirst) }
            Button("From the nearest point") { launch(route, mode: .fromNearest) }
            Button("Cancel", role: .cancel) { pendingDecision = nil }
        } message: {
            if let d = pendingDecision {
                Text(startPromptMessage(d))
            }
        }
    }

    // MARK: - Points editor

    @ViewBuilder
    private func pointsSection(_ route: SavedRoute) -> some View {
        if route.points.count > RoutePoint.editableListThreshold {
            // Too many points to edit meaningfully (a recorded/imported
            // track has hundreds–thousands). The preview map at the top
            // already shows the shape; editing individual points here would
            // be an un-scrollable wall and, for a track, the points ARE the
            // shape, not editable stops. Just show a count + explanation.
            Section {
                Label("\(route.points.count) points",
                      systemImage: route.kind == .track ? "point.topleft.down.curvedto.point.bottomright.up" : "list.bullet")
                    .foregroundStyle(.secondary)
            } footer: {
                Text(route.kind == .track
                     ? "This route has too many points to edit individually — it's a recorded track, shown on the map above. It'll navigate as a single start→finish ride."
                     : "This route has too many points to edit individually. It's shown on the map above.")
            }
        } else {
            editablePointsSection(route)
        }
    }

    @ViewBuilder
    private func editablePointsSection(_ route: SavedRoute) -> some View {
        // Reorder only makes sense for waypoint routes; a recorded track's
        // order IS its shape. nil disables the drag handles entirely.
        // Explicitly typed so the ternary infers Optional, not a concrete
        // closure type (which wouldn't unify with nil).
        let moveAction: ((IndexSet, Int) -> Void)? =
            route.kind == .waypoints
            ? { from, to in movePoints(route, from: from, to: to) }
            : nil

        Section {
            ForEach(Array(route.points.enumerated()), id: \.element.id) { idx, point in
                pointRow(route: route, index: idx, point: point)
            }
            .onDelete { offsets in deletePoints(route, at: offsets) }
            .onMove(perform: moveAction)
        } header: {
            HStack {
                Text("Points (\(route.points.count))")
                Spacer()
                if editMode == .active && route.points.count <= 2 {
                    Text("min 2")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
        } footer: {
            if editMode == .active {
                Text(route.kind == .waypoints
                     ? "Swipe to delete a stop, or drag to reorder. A route keeps at least 2 points."
                     : "Swipe to delete a point. Recorded tracks can't be reordered (it would scramble the shape).")
            }
        }

        // Stops are waypoints only; a track's points are its recorded shape.
        // `- 1`: starting navigation prepends the live origin, and the planner's
        // stop list / mid-ride Edit route only exist up to the threshold.
        if route.kind == .waypoints && route.points.count < RoutePoint.editableListThreshold - 1 {
            Section {
                Button {
                    showAddStop = true
                } label: {
                    Label("Add stop", systemImage: "plus.circle.fill")
                }
            } footer: {
                Text("Search for a place; it's added before the end.")
            }
        }
    }

    @ViewBuilder
    private func pointRow(route: SavedRoute, index: Int, point: RoutePoint) -> some View {
        let isFirst = index == 0
        let isLast = index == route.points.count - 1
        HStack(spacing: 10) {
            Image(systemName: isFirst ? "location.fill"
                  : isLast ? "flag.checkered" : "circle.fill")
                .font(isFirst || isLast ? .footnote : .system(size: 7))
                .foregroundStyle(isFirst ? .green : isLast ? .red : .secondary)
                .frame(width: 18)

            VStack(alignment: .leading, spacing: 2) {
                Text(pointLabel(point, index: index, total: route.points.count))
                    .font(.subheadline)
                    .lineLimit(1)
                Text(String(format: "%.5f, %.5f", point.latitude, point.longitude))
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func pointLabel(_ p: RoutePoint, index: Int, total: Int) -> String {
        if let n = p.name, !n.isEmpty { return n }
        if index == 0 { return "Start" }
        if index == total - 1 { return "End" }
        return "Via \(index)"
    }

    private func deletePoints(_ route: SavedRoute, at offsets: IndexSet) {
        var pts = route.points
        // Honour the 2-point floor: never delete down past it.
        let removable = pts.count - 2
        guard removable > 0 else { return }
        let trimmed = Array(offsets.sorted().prefix(removable))
        for i in trimmed.sorted(by: >) where pts.indices.contains(i) {
            pts.remove(at: i)
        }
        store.updatePoints(id: route.id, points: pts)
        refreshRoadDistance(route.id, kind: route.kind, points: pts)
    }

    /// Insert a searched place as a new stop just before the end point, the
    /// same spot the in-ride Edit route sheet uses.
    private func addStop(_ dest: Destination) {
        guard let route else { return }
        var pts = route.points
        pts.insert(RoutePoint(coordinate: dest.coordinate, name: dest.name.isEmpty ? nil : dest.name),
                   at: max(pts.count - 1, 0))
        store.updatePoints(id: route.id, points: pts)
        refreshRoadDistance(route.id, kind: route.kind, points: pts)
    }

    /// `updatePoints` writes a straight-line distance at once; for a waypoint
    /// route, replace it with the road distance (best route per leg, the same
    /// MKDirections call the planner uses) so an edited route keeps a figure
    /// comparable to the one it was saved with. Tracks keep their trace length.
    /// ponytail: offline or a failed leg keeps the straight-line figure.
    private func refreshRoadDistance(_ id: UUID, kind: RouteKind, points: [RoutePoint]) {
        guard kind == .waypoints, points.count >= 2 else { return }
        let routing = status.routingService
        let prefs = status.navigationStore.routePreferences
        Task {
            var total = 0.0
            for (from, to) in zip(points, points.dropFirst()) {
                // Superseded by a later edit: stop before spending more of
                // MapKit's per-app quota (Start would hit the throttle).
                guard store.route(id: id)?.points == points else { return }
                let opts = try? await routing.calculateLeg(
                    from: Waypoint(name: from.name ?? "", coordinate: from.coordinate),
                    to: Waypoint(name: to.name ?? "", coordinate: to.coordinate),
                    preferences: prefs, timeout: 15,   // alternates on: same leg as the planner under an avoid filter
                    provider: .apple)                  // a phone-side figure: never spends Google calls
                guard let leg = opts?.first else { return }
                total += leg.distanceMeters
            }
            store.setRoadDistance(id: id, meters: total, forPoints: points)
        }
    }

    private func movePoints(_ route: SavedRoute, from source: IndexSet, to destination: Int) {
        var pts = route.points
        pts.move(fromOffsets: source, toOffset: destination)
        store.updatePoints(id: route.id, points: pts)
        refreshRoadDistance(route.id, kind: route.kind, points: pts)
    }

    // MARK: - Name editing

    private func commitName() {
        let trimmed = draftName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let route, !trimmed.isEmpty, trimmed != route.name else { return }
        store.rename(id: routeId, to: trimmed)
        // Show what was stored (the store caps the length).
        draftName = SavedRoutesStore.cleanName(trimmed)
        nameCommitted = true
    }

    // MARK: - Start flow

    /// Analyse the route against the live fix and either prompt for the
    /// start mode or launch straight from the first point.
    private func beginStart(_ route: SavedRoute) {
        commitName()  // don't lose an in-flight rename when we navigate away
        let rider = status.locationService.lastFix?.coordinate
        let decision = RouteStartPlanner.analyze(points: route.points, riderLocation: rider)
        if decision.shouldPrompt {
            pendingDecision = decision
            showStartModeDialog = true
        } else {
            launch(route, mode: .fromFirst)
        }
    }

    private func launch(_ route: SavedRoute, mode: RouteStartMode) {
        let nearestIndex = pendingDecision?.nearestIndex ?? 0
        pendingDecision = nil
        status.beginPlanningFromSavedRoute(route, mode: mode, nearestIndex: nearestIndex)
        // Dismiss the whole saved-routes sheet stack so the picker's
        // planning UI (staged plan) is visible underneath.
        dismiss()
        status.requestDismissSavedRoutes = true
    }

    /// White icon + title on the tinted button. A `Label` here drew its icon
    /// in the accent blue (low contrast on the blue and purple buttons). A
    /// disabled button keeps the style's dimmed label: a fixed white on its
    /// light grey fill is unreadable.
    private func buttonLabel(_ title: String, _ symbol: String, enabled: Bool = true) -> some View {
        HStack(spacing: 8) {
            Image(systemName: symbol).symbolRenderingMode(.monochrome).accessibilityHidden(true)
            Text(title)
        }
        .font(.headline)
        .foregroundStyle(enabled ? AnyShapeStyle(.white) : AnyShapeStyle(.secondary))
        .frame(maxWidth: .infinity, minHeight: 44)
    }

    /// "Follow track": the route drawn on the dash as it is, no routing.
    /// Connects first when the dash isn't up (`AppStatus.followTrack`).
    private func follow(_ route: SavedRoute) {
        commitName()
        let renamed = store.route(id: routeId) ?? route   // the name just committed
        Task { await status.followTrack(renamed) }
        dismiss()
        status.requestDismissSavedRoutes = true
    }

    private func startPromptMessage(_ d: RouteStartDecision) -> String {
        let first = formatDistance(d.distanceToFirst)
        let nearest = formatDistance(d.distanceToNearest)
        return "The route's first point is \(first) away; the nearest point on the route is \(nearest) away. Start from the first point to ride the whole route, or from the nearest point to skip the part you've already passed."
    }

    // MARK: - GPX export

    /// Serialise the route to a temp `.gpx` file and return its URL for a
    /// ShareLink. Nil on write failure. The filename is the route's
    /// slugified name (e.g. `Alps-day2.gpx`).
    static func writeGPX(_ route: SavedRoute) -> URL? {
        guard let xml = GPXExporter.gpx(from: route) else { return nil }
        let base = GPXExporter.fileBaseName(for: route.name)
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(base).gpx")
        do {
            try xml.data(using: .utf8)?.write(to: url, options: .atomic)
            return url
        } catch {
            return nil
        }
    }

    private func formatDistance(_ meters: Double) -> String {
        if metric {
            return meters < 1000
                ? String(format: "%.0f m", meters)
                : String(format: "%.1f km", meters / 1000)
        } else {
            let miles = meters / 1609.344
            return miles < 0.1
                ? String(format: "%.0f ft", meters * 3.280839895)
                : String(format: "%.1f mi", miles)
        }
    }
}
