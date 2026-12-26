//
//  SavedRoutesStore.swift
//  TripperDashPP
//
//  feat/saved-routes-gpx — main-actor owner of the imported-route
//  library. UI observes it via @Environment(SavedRoutesStore.self).
//
//  Storage: one JSON file per route in Application Support/SavedRoutes,
//  named by the route's id. Not UserDefaults: a `.track` route keeps its
//  full-precision trace (a 2-hour ride is ~0.7 MB of JSON), and a handful of
//  them reach the size UserDefaults refuses. One file per route also means
//  that an unreadable one costs only itself, and that a save can't damage
//  another route.
//
//  Every write is synchronous: a route the rider was told is saved is on
//  disk even if the app is killed the next moment, and one route is less to
//  encode than the whole library was. (Writes happen on taps and imports,
//  never per GPS fix.)
//
//  Up to 2.0.0 build 2 the library was one value in UserDefaults
//  (`SavedRoutesStore.v1`). `takeOverV1` copies it into files and leaves the
//  value alone: it is the backup, and what an older build shows after a
//  downgrade.
//

import CoreLocation
import Foundation
import os

/// The library as builds up to 2.0.0 (2) stored it: one UserDefaults value.
/// Routes are decoded one by one, so an unreadable one costs only itself.
struct SavedRoutesPayload: Codable, Sendable {
    var schemaVersion: Int = 1
    var routes: [SavedRoute] = []

    init(routes: [SavedRoute] = []) {
        self.schemaVersion = 1
        self.routes = routes
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try c.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? 1
        routes = try c.decode([Readable].self, forKey: .routes).compactMap(\.route)
    }

    private enum CodingKeys: String, CodingKey {
        case schemaVersion, routes
    }

    private struct Readable: Decodable {
        let route: SavedRoute?
        init(from decoder: Decoder) throws {
            route = try? SavedRoute(from: decoder)
        }
    }
}

/// One route's file. `position` keeps the library's order, which is not the
/// order of `createdAt`.
private struct StoredRoute: Codable {
    let position: Int
    let route: SavedRoute
}

@MainActor
@Observable
final class SavedRoutesStore {

    private(set) var routes: [SavedRoute] = []

    private let defaults: UserDefaults
    private let directory: URL
    /// Each route's place in the library's order.
    @ObservationIgnored private var positions: [UUID: Int] = [:]
    /// Routes whose last write failed (a full disk): written again with the
    /// next change.
    @ObservationIgnored private var unsaved: Set<UUID> = []
    private let v1Key = "SavedRoutesStore.v1"
    /// The v1 value as it was when all of it had been written to files. Equal
    /// to the value in UserDefaults: nothing to take over.
    private var v1CopyURL: URL { directory.appending(path: "v1-migrated.json") }
    private let log = Logger(subsystem: "eu.kolaczek.tripperdashpp", category: "SavedRoutesStore")

    // MARK: - Init

    init(defaults: UserDefaults = .standard,
         directory: URL = URL.applicationSupportDirectory
            .appending(path: "SavedRoutes", directoryHint: .isDirectory)) {
        self.defaults = defaults
        self.directory = directory
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        } catch {
            log.error("No folder for saved routes: \(error.localizedDescription, privacy: .public)")
        }
        // Files that can't be read at all (a phone not unlocked since it was
        // switched on) say nothing about what is in them: change nothing.
        if load() { takeOverV1() }
    }

    // MARK: - Persistence

    private func fileURL(_ id: UUID) -> URL {
        directory.appending(path: "\(id.uuidString).json")
    }

    private var nextPosition: Int { (positions.values.max() ?? -1) + 1 }

    /// Every route file, each on its own. One that doesn't decode is logged
    /// and stays on disk: nothing writes to it, its id is not in the library.
    /// False if something couldn't be read from disk at all.
    private func load() -> Bool {
        var allRead = true
        var stored: [StoredRoute] = []
        do {
            let urls = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            for url in urls where url.pathExtension == "json" {
                guard let data = try? Data(contentsOf: url) else {
                    log.error("Can't read \(url.lastPathComponent, privacy: .public)")
                    allRead = false
                    continue
                }
                guard UUID(uuidString: url.deletingPathExtension().lastPathComponent) != nil else { continue }
                do {
                    stored.append(try JSONDecoder().decode(StoredRoute.self, from: data))
                } catch {
                    log.error("Unreadable saved route \(url.lastPathComponent, privacy: .public), kept on disk: \(error.localizedDescription, privacy: .public)")
                }
            }
        } catch {
            log.error("Can't list the saved routes: \(error.localizedDescription, privacy: .public)")
            // No folder (it couldn't be made): nothing in it either, and the
            // v1 routes are still shown.
            var isDirectory: ObjCBool = false
            let exists = FileManager.default.fileExists(
                atPath: directory.path(percentEncoded: false), isDirectory: &isDirectory)
            allRead = !(exists && isDirectory.boolValue)
        }
        for s in stored { positions[s.route.id] = s.position }
        routes = stored.map(\.route)
        sortRoutes()
        log.info("Loaded \(self.routes.count, privacy: .public) saved route(s)")
        return allRead
    }

    private func sortRoutes() {
        routes.sort {
            (positions[$0.id] ?? 0, $0.createdAt) < (positions[$1.id] ?? 0, $1.createdAt)
        }
    }

    /// Copies the v1 library into files. The value itself is never changed or
    /// removed. Until every route is written (a crash, a full disk) there is no
    /// `v1CopyURL`, so the next launch carries on where this one stopped;
    /// meanwhile the rider sees all of them.
    ///
    /// After that it runs again only when an older build wrote to the library
    /// (a downgrade and back): what it added comes in, what it edited comes in
    /// as another route beside this build's, and what it deleted stays.
    private func takeOverV1() {
        guard let v1 = defaults.data(forKey: v1Key) else { return }
        let copy = try? Data(contentsOf: v1CopyURL)
        guard v1 != copy else { return }
        let decoder = JSONDecoder()
        let library: [SavedRoute]
        do {
            library = try decoder.decode(SavedRoutesPayload.self, from: v1).routes
        } catch {
            log.error("Unreadable v1 route library, left as it is: \(error.localizedDescription, privacy: .public)")
            return
        }
        let takenBefore = Set((copy.flatMap { try? decoder.decode(SavedRoutesPayload.self, from: $0) })?.routes ?? [])
        var allWritten = true
        for (i, old) in library.enumerated() where !takenBefore.contains(old) {
            var route = old
            if let here = self.route(id: old.id) {
                // First time round: written by a launch that didn't finish,
                // perhaps edited since. Later: edited by the older build.
                guard copy != nil, here != old else { continue }
                // Brought in by a launch that then failed to write the marker.
                guard !routes.contains(where: {
                    $0.id != old.id && $0.name == old.name && $0.kind == old.kind
                        && $0.points == old.points && $0.createdAt == old.createdAt
                }) else { continue }
                route = SavedRoute(id: UUID(), name: old.name, kind: old.kind, points: old.points,
                                   totalDistanceMeters: old.totalDistanceMeters, segmentStarts: old.segmentStarts,
                                   sourceFilename: old.sourceFilename, createdAt: old.createdAt)
            }
            // A file by that name that isn't in the library is unreadable.
            let url = fileURL(route.id)
            try? FileManager.default.moveItem(at: url, to: url.appendingPathExtension("unreadable"))
            positions[route.id] = copy == nil ? i : nextPosition
            routes.append(route)
            if !write(route) {
                unsaved.insert(route.id)
                allWritten = false
            }
        }
        sortRoutes()
        guard allWritten else { return }
        do {
            try v1.write(to: v1CopyURL, options: .atomic)
            log.info("Took over \(library.count, privacy: .public) saved route(s) from v1")
        } catch {
            log.error("v1 route library taken over, but not marked so: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// True once the route's file is on disk and reads back the same.
    private func write(_ route: SavedRoute) -> Bool {
        let url = fileURL(route.id)
        do {
            let data = try JSONEncoder().encode(StoredRoute(position: positions[route.id] ?? 0, route: route))
            try data.write(to: url, options: .atomic)
            guard try Data(contentsOf: url) == data else { throw CocoaError(.fileWriteUnknown) }
            return true
        } catch {
            log.error("Failed to write saved route \(url.lastPathComponent, privacy: .public): \(error.localizedDescription, privacy: .public)")
            return false
        }
    }

    /// Write `id`'s route, and any whose last write failed.
    private func persist(_ id: UUID) {
        unsaved.insert(id)
        for route in routes where unsaved.contains(route.id) && write(route) {
            unsaved.remove(route.id)
        }
        if unsaved.contains(id) {
            AppStatus.shared.showNotice("The route couldn't be saved. Check the free space on your iPhone.")
        }
    }

    // MARK: - CRUD

    /// Append a freshly-imported route. Returns the stored value.
    @discardableResult
    func add(_ route: SavedRoute) -> SavedRoute {
        positions[route.id] = nextPosition
        routes.append(route)
        persist(route.id)
        return route
    }

    /// Overwrite a route with a new version of itself (planner re-save),
    /// keeping its id and createdAt. nil if the id is gone.
    @discardableResult
    func replace(id: UUID, with route: SavedRoute) -> SavedRoute? {
        guard let idx = routes.firstIndex(where: { $0.id == id }) else { return nil }
        let old = routes[idx]
        routes[idx] = SavedRoute(id: id,
                                 name: route.name,
                                 kind: route.kind,
                                 points: route.points,
                                 totalDistanceMeters: route.totalDistanceMeters,
                                 segmentStarts: route.segmentStarts,
                                 sourceFilename: route.sourceFilename,
                                 createdAt: old.createdAt)
        persist(id)
        return routes[idx]
    }

    /// Planner save: store `route` under `name` (`cleanName`; blank keeps
    /// the route's automatic name), overwriting `id` if it's still in the
    /// library (keeps id + createdAt), else adding it.
    @discardableResult
    func save(_ route: SavedRoute, named name: String, replacing id: UUID?) -> SavedRoute {
        var route = route
        let typed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        // The unedited automatic name stays whole: capped (or trimmed, if a
        // stop label has a stray blank), it would no longer match
        // `automaticName` and stick to changed stops as "custom".
        if !typed.isEmpty, typed != route.name.trimmingCharacters(in: .whitespacesAndNewlines) {
            route.name = Self.cleanName(typed)
        }
        if let id, let updated = replace(id: id, with: route) { return updated }
        return add(route)
    }

    /// A pasted essay would wreck the library rows and the detail title.
    static let maxNameLength = 80

    /// Trimmed and capped at `maxNameLength` (re-trimmed, so a cut at a
    /// space leaves no trailing blank). `prefix` counts Characters, so an
    /// emoji or accented letter is never split.
    static func cleanName(_ name: String) -> String {
        String(name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(maxNameLength))
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Rename in place. No-op (logged) if the id is gone.
    func rename(id: UUID, to newName: String) {
        guard let idx = routes.firstIndex(where: { $0.id == id }) else {
            log.warning("rename: id not found \(id)")
            return
        }
        let trimmed = Self.cleanName(newName)
        routes[idx].name = trimmed.isEmpty ? routes[idx].name : trimmed
        persist(id)
    }

    func remove(id: UUID) {
        guard route(id: id) != nil else { return }
        routes.removeAll { $0.id == id }
        positions[id] = nil
        // Never written (a full disk): there is no file to remove.
        let path = fileURL(id).path(percentEncoded: false)
        if unsaved.remove(id) != nil, !FileManager.default.fileExists(atPath: path) { return }
        do {
            try FileManager.default.removeItem(at: fileURL(id))
        } catch {
            log.error("Failed to delete saved route \(id, privacy: .public): \(error.localizedDescription, privacy: .public)")
        }
    }

    /// Replace a route's ordered points (used by the detail editor:
    /// add / reorder / delete individual points). Writes the straight-line
    /// distance of the new geometry (the detail view then replaces it with the
    /// routed distance for waypoint routes) and no-ops if the id is gone or the
    /// edit would leave fewer than 2 points (a route needs a start + end).
    func updatePoints(id: UUID, points: [RoutePoint]) {
        guard let idx = routes.firstIndex(where: { $0.id == id }) else {
            log.warning("updatePoints: id not found \(id)")
            return
        }
        guard points.count >= 2 else {
            log.warning("updatePoints: refusing to leave <2 points")
            return
        }
        routes[idx].points = points
        // ponytail: an edit drops the recording-gap breaks (their indices no
        // longer match), so an edited multi-segment track is re-measured and
        // exported as one piece; remap the breaks if riders edit such tracks.
        routes[idx].segmentStarts = nil
        routes[idx].totalDistanceMeters =
            GPXGeometry.pathLength(points.map(\.coordinate))
        persist(id)
    }

    /// Store a routed (road) distance for a route, but only if its points are
    /// still `points`: a later edit already wrote its own straight-line figure.
    func setRoadDistance(id: UUID, meters: Double, forPoints points: [RoutePoint]) {
        guard let idx = routes.firstIndex(where: { $0.id == id }),
              routes[idx].points == points else { return }
        routes[idx].totalDistanceMeters = meters
        persist(id)
    }

    func route(id: UUID) -> SavedRoute? {
        routes.first { $0.id == id }
    }

    /// Routes most-recent-first for the list view.
    var sortedByNewest: [SavedRoute] {
        routes.sorted { $0.createdAt > $1.createdAt }
    }
}
