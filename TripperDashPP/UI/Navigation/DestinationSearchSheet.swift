//
//  DestinationSearchSheet.swift
//  TripperDashPP
//
//  Phase 7b — full-screen sheet with sticky search field + live
//  autocomplete list. Selecting a row resolves it to a Destination
//  and calls `onPick`.
//

import MapKit
import SwiftUI

struct DestinationSearchSheet: View {
    @Environment(AppStatus.self) private var status
    @Environment(\.dismiss) private var dismiss

    /// Caller hook. Sheet auto-dismisses after invoking this.
    let onPick: (Destination) -> Void

    /// Optional text to seed the search field with on first appear — used
    /// by "Share to TripperDash++" when a shared link couldn't be geocoded
    /// but yielded a place/road label to look up manually.
    var initialQuery: String? = nil

    /// Why Search opened by itself: the destination of a shared route that
    /// couldn't be found (`AppStatus.pendingSearchNote`).
    var note: String? = nil

    /// The home screen's hand-off for a pasted route link: the whole route,
    /// as a share plans it. nil where one place fits (add stop, quick slot).
    var onRoute: ((ShareResolution) -> Void)? = nil

    @State private var search = LocalSearchService()
    @State private var resolving: Bool = false
    @State private var resolveError: String?
    @State private var didSeed = false

    var body: some View {
        NavigationStack {
            List {
                if let err = resolveError ?? search.lastError {
                    Section {
                        Label(err, systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.red)
                    }
                }
                if let note {
                    Section {
                        Label(note, systemImage: "info.circle.fill").font(.footnote)
                    }
                }
                linkSection
                if search.query.isEmpty {
                    let recents = status.recentDestinationsStore.items
                    if recents.isEmpty {
                        Section("Tip") {
                            Text("Start typing an address, city, or place name, or paste a map link. Results are biased toward your current location.")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                    } else {
                        Section {
                            ForEach(recents) { r in
                                Button {
                                    onPick(r.destination)
                                    status.recentDestinationsStore.record(r.destination)
                                    dismiss()
                                } label: {
                                    Label {
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(r.name).foregroundStyle(.primary)
                                            if let line = r.addressLine, !line.isEmpty {
                                                Text(line).font(.footnote).foregroundStyle(.secondary)
                                            }
                                        }
                                    } icon: {
                                        Image(systemName: "clock.arrow.circlepath")
                                            .foregroundStyle(.secondary)
                                    }
                                }
                                .buttonStyle(.plain)
                                .contentShape(Rectangle())
                                .swipeActions(edge: .trailing) {
                                    Button(role: .destructive) {
                                        status.recentDestinationsStore.remove(id: r.id)
                                    } label: {
                                        Label("Delete", systemImage: "trash")
                                    }
                                }
                            }
                        } header: {
                            HStack {
                                Text("Recent")
                                Spacer()
                                Button("Clear") {
                                    status.recentDestinationsStore.clear()
                                }
                                .font(.footnote)
                                .textCase(nil)
                            }
                        }
                    }
                } else if search.completions.isEmpty && search.osmOnly.isEmpty && search.googleSuggestions.isEmpty && !resolving {
                    Section {
                        Text("No results yet…")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
                // Identify rows by offset + rendered content, not by the
                // element and not by offset alone. The completer
                // (MKLocalSearchCompleter) rewrites the whole array on every
                // keystroke and can emit content-duplicate rows; keying on the
                // element made SwiftUI's diff see a different item count than
                // it actually inserted into its backing UICollectionView,
                // crashing with "Invalid Number Of Items In Section".
                //
                // Bare offsets fixed the uniqueness half of that but are not
                // STABLE: when the array goes 5 → 3 items, offsets 0/1/2 now
                // address different places, so SwiftUI treats them as the same
                // rows with new content and animates a diff whose endpoints
                // disagree. A crash with this exact signature came back from
                // TestFlight on 1.0.2 (see `LocalSearchService.applyCompletions`
                // for the full report).
                //
                // `CompletionRow.id` therefore folds BOTH in: the offset keeps
                // content-duplicate rows distinct (the original bug), and the
                // title/subtitle make a changed place at the same offset read
                // as a genuinely different row (the new one). Dropping either
                // half reintroduces one of the two crashes.
                ForEach(CompletionRow.rows(from: search.completions)) { row in
                    let c = row.completion
                    Button {
                        Task { await pick(c) }
                    } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(c.title).foregroundStyle(.primary)
                            if !c.subtitle.isEmpty {
                                Text(c.subtitle).font(.footnote).foregroundStyle(.secondary)
                            }
                        }
                    }
                    // .plain stops the List/Form from tinting the whole row
                    // label with the accent colour — otherwise the result
                    // titles render blue (accent) and are hard to read.
                    // Setting .foregroundStyle(.primary) on the Text alone
                    // does NOT override the button tint inside a List.
                    .buttonStyle(.plain)
                    .contentShape(Rectangle())
                    .disabled(resolving)
                }
                osmSection
                googleSection
            }
            .searchable(text: $search.query, prompt: "Where to?")
            .navigationTitle("Search")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        search.query = ""   // a pick still resolving is off now, not once the sheet has slid away
                        dismiss()
                    }
                }
            }
            .overlay {
                if resolving {
                    ProgressView("Resolving…")
                        .padding()
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
                }
            }
            // Cancels a pending Photon request and a pick still resolving
            // once the sheet is gone.
            .onDisappear { search.query = "" }
            // An old pick or link error goes once the rider types something else.
            .onChange(of: search.query) { resolveError = nil }
            // The first fix can land after the sheet opened (cold launch):
            // bias to it then. Keyed on nil-ness, not the fix itself, so
            // later fixes don't reset the region and re-run the query.
            .onChange(of: status.locationService.lastFix == nil) {
                if search.biasCenter == nil { search.biasCenter = status.locationService.lastFix?.coordinate }
            }
            .task {
                // Seed the search bias from current GPS, if available.
                search.biasCenter = status.locationService.lastFix?.coordinate
                // "Share to TripperDash++" fallback: pre-fill the query with
                // the label recovered from an un-geocodable shared link so
                // the rider just picks from the results. Once only.
                if !didSeed, let seed = initialQuery,
                   !seed.trimmingCharacters(in: .whitespaces).isEmpty {
                    search.query = seed
                    didSeed = true
                }
            }
        }
    }

    @ViewBuilder private var linkSection: some View {
        if let link = pastedLink {
            Section {
                Button { Task { await openLink(link) } } label: {
                    Label("Go to this map link", systemImage: "link")
                }
                .disabled(resolving)
            }
        }
    }

    @ViewBuilder private var osmSection: some View {
        // Places Apple Maps doesn't know (#267). Photon hits carry
        // coordinates, so a tap picks directly, no resolve step.
        // Row ids fold offset + content, as for `CompletionRow`.
        let osm = search.osmOnly
        if !search.query.isEmpty && !osm.isEmpty {
            Section {
                ForEach(osm.enumerated().map { ("\($0.offset)\u{1F}\($0.element.name)\u{1F}\($0.element.addressLine ?? "")", $0.element) },
                        id: \.0) { _, d in
                    Button {
                        status.recentDestinationsStore.record(d)
                        onPick(d)
                        dismiss()
                    } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(d.name).foregroundStyle(.primary)
                            if let line = d.addressLine {
                                Text(line).font(.footnote).foregroundStyle(.secondary)
                            }
                        }
                    }
                    .buttonStyle(.plain)
                    .contentShape(Rectangle())
                    .disabled(resolving)
                }
            } header: {
                Text("OpenStreetMap")
            } footer: {
                Text("© OpenStreetMap contributors")
            }
        }
    }

    @ViewBuilder private var googleSection: some View {
        // Google mode (#316): the only rows. Place ids are unique within
        // a snapshot (the parser drops repeats) and stable across them.
        if !search.query.isEmpty && !search.googleSuggestions.isEmpty {
            Section {
                ForEach(search.googleSuggestions) { s in
                    Button {
                        Task { await finishPick { try await search.resolve(s) } }
                    } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(s.title).foregroundStyle(.primary)
                            if !s.subtitle.isEmpty {
                                Text(s.subtitle).font(.footnote).foregroundStyle(.secondary)
                            }
                        }
                    }
                    .buttonStyle(.plain)
                    .contentShape(Rectangle())
                    .disabled(resolving)
                }
            } footer: {
                Text("Google Maps")   // Places attribution when results aren't on a Google map
            }
        }
    }

    /// A Google / Apple Maps or Kurviger link pasted into the field (#325):
    /// resolved here as a share would be, for when the share screen fails.
    private var pastedLink: URL? {
        guard let url = SharedDestinationResolver.firstURL(in: search.query),
              SharedDestinationResolver.isSupportedMapsURL(url),
              !SharedDestinationResolver.isCalimoto(url) else { return nil }   // a whole track, no place
        return url
    }

    private func openLink(_ link: URL) async {
        let typed = search.query
        resolving = true
        resolveError = nil
        defer { resolving = false }
        var unopened: URL?   // a short link whose address didn't open
        let r = await SharedDestinationResolver.resolve(
            text: typed, url: link, placeLocator: { await status.googlePlacePin($0) }, urlFollower: {
                let target = await SharedDestinationResolver.followRedirect($0)
                if target == nil { unopened = $0 }
                return target
            })
        guard search.query == typed else { return }   // cancelled (onDisappear clears it) or edited meanwhile
        var hint: String?
        switch r {
        case .waypoints(let stops):
            if stops.count > 1, let onRoute {   // the whole route, as a share plans it
                onRoute(r)
                dismiss()
                return
            }
            // Adding one stop: a route link gives its destination, its last stop.
            if let c = stops.last?.coordinate {
                if stops.count > 1, let start = stops.first?.coordinate, isSameSpot(c, start) {
                    resolveError = "This link is a round trip. Paste it into Search on the home screen to plan the whole route."
                    return
                }
                let name = stops.last?.name ?? ""
                pickLinked(name.isEmpty ? Destination.fromTap(c) : Destination(name: name, coordinate: c))
                return
            }
            hint = stops.last?.name
        case .searchHint(let h):
            hint = h
        case .empty:
            break
        }
        guard let hint, !hint.isEmpty else {
            resolveError = unopened.map { SharedDestinationResolver.unopenedMessage($0) }
                ?? "Couldn't find a place in this link."
            return
        }
        // A Plus Code is the exact spot: placed as a share places it, not searched as text.
        if SharedDestinationResolver.splitPlusCode(hint) != nil,
           let dest = await status.geocodeSharedStop(hint, near: status.locationService.lastFix?.coordinate) {
            if search.query == typed { pickLinked(dest) }
            return
        }
        guard search.query == typed else { return }   // the geocode above awaited too
        search.query = hint   // no pin in the link: its place name, searched as if typed
    }

    private func pickLinked(_ dest: Destination) {
        status.recentDestinationsStore.record(dest)
        onPick(dest)
        dismiss()
    }

    /// Within 150 m, as a share's start is matched to the rider.
    private func isSameSpot(_ a: CLLocationCoordinate2D, _ b: CLLocationCoordinate2D) -> Bool {
        CLLocation(latitude: a.latitude, longitude: a.longitude)
            .distance(from: CLLocation(latitude: b.latitude, longitude: b.longitude)) < 150
    }

    private func pick(_ completion: MKLocalSearchCompletion) async {
        await finishPick { try await search.resolve(completion) }
    }

    private func finishPick(_ resolve: () async throws -> Destination) async {
        resolving = true
        resolveError = nil
        defer { resolving = false }
        do {
            guard let dest = try await search.resolveUnlessEdited(resolve) else { return }
            status.recentDestinationsStore.record(dest)
            onPick(dest)
            dismiss()
        } catch {
            resolveError = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        }
    }
}

// MARK: - Stable row identity for completer results

/// One autocomplete row, carrying an identity that is BOTH unique within a
/// snapshot AND stable in content — the two properties SwiftUI's `List` diff
/// needs, and which neither `\.self` nor `\.offset` provides on its own.
///
/// `MKLocalSearchCompletion` is a reference type with no usable identity: two
/// results for the same place compare unequal, while genuinely different
/// results can render identically. Keying on the element itself once crashed
/// the app with "Invalid Number Of Items In Section"; keying on bare offsets
/// fixed that but let a changed place reuse a row identity, which is the
/// shape the 1.0.2 TestFlight crash came back in. Combining both closes each
/// other's gap — see the `ForEach` above and
/// `LocalSearchService.applyCompletions`.
private struct CompletionRow: Identifiable {
    let id: String
    let completion: MKLocalSearchCompletion

    static func rows(from completions: [MKLocalSearchCompletion]) -> [CompletionRow] {
        completions.enumerated().map { offset, c in
            CompletionRow(id: "\(offset)\u{1F}\(c.title)\u{1F}\(c.subtitle)", completion: c)
        }
    }
}
