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

    @State private var search = LocalSearchService()
    @State private var resolving: Bool = false
    @State private var resolveError: String?
    @State private var didSeed = false

    var body: some View {
        NavigationStack {
            List {
                if let err = search.lastError ?? resolveError {
                    Section {
                        Label(err, systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.red)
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
                    Button("Cancel") { dismiss() }
                }
            }
            .overlay {
                if resolving {
                    ProgressView("Resolving…")
                        .padding()
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
                }
            }
            // Cancels a pending Photon request once the sheet is gone.
            .onDisappear { search.query = "" }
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
        resolving = true
        resolveError = nil
        defer { resolving = false }
        let r = await SharedDestinationResolver.resolve(
            text: search.query, url: link, placeLocator: { await status.googlePlacePin($0) })
        // shortcut: a route link gives its last stop only; share it for the whole route.
        var hint: String?
        switch r {
        case .waypoints(let stops):
            if let c = stops.last?.coordinate {
                let name = stops.last?.name ?? ""
                let dest = name.isEmpty ? Destination.fromTap(c) : Destination(name: name, coordinate: c)
                status.recentDestinationsStore.record(dest)
                onPick(dest)
                dismiss()
                return
            }
            hint = stops.last?.name
        case .searchHint(let h):
            hint = h
        case .empty:
            break
        }
        if let hint, !hint.isEmpty {
            search.query = hint   // no pin in the link: its place name, searched as if typed
        } else {
            resolveError = "Couldn't find a place in this link."
        }
    }

    private func pick(_ completion: MKLocalSearchCompletion) async {
        await finishPick { try await search.resolve(completion) }
    }

    private func finishPick(_ resolve: () async throws -> Destination) async {
        resolving = true
        resolveError = nil
        defer { resolving = false }
        do {
            let dest = try await resolve()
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
