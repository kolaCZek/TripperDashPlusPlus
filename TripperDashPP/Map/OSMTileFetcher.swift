//
//  OSMTileFetcher.swift
//  TripperDashPP
//
//  Downloads OSM raster tiles via plain HTTPS GET. Replaces
//  MKMapSnapshotter for tile baking — gives us three things MapKit
//  can't:
//
//    1. Works in `.background` — URLSession requests are not subject
//       to the GPU-blocked-in-BG restriction that bit us on iOS 16+.
//    2. Disk-cacheable as plain {z}/{x}/{y}.png files (no need to
//       persist measured-geometry headers — Web Mercator is fully
//       deterministic).
//    3. Style-agnostic — swap a base URL and you get OpenTopoMap,
//       CyclOSM, or your own self-hosted style without touching
//       anything else.
//
//  Compliance with OSM tile usage policy
//  (https://operations.osmfoundation.org/policies/tiles/):
//    - Identifiable User-Agent containing app name + contact: ✅
//      "TripperDashPP/1.0 (https://github.com/kolaCZek/TripperDashPlusPlus)"
//    - Local caching: every fetched tile is persisted by TileDiskCache
//      and served from there for up to `TileDiskCache.maxAgeDays` (30)
//      regardless of the response's HTTP caching headers — we don't
//      read Expires / Cache-Control, and we don't revalidate (no 304)
//    - Hard rate limit: max `maxConcurrent` requests in flight;
//      5xx / network errors retry `maxRetries` times with backoff,
//      429 fails that tile immediately (no retry)
//    - Disk-cache first → in practice only the FIRST trip into a
//      neighbourhood hits the network
//
//  Each end user runs their own copy from their own IP on their own
//  network, so tile requests are naturally distributed rather than
//  funnelled through one server — well within the policy's intent.
//

import Foundation
import OSLog

/// Errors that can come out of a tile fetch attempt. Surfaced to the
/// caller so it can decide whether to retry, give up, or leave that
/// tile's area land-filled in the composite.
enum OSMTileFetchError: Error {
    case http(status: Int)
    case rateLimited
    case network(underlying: Error)
    case cancelled
}

/// Singleton fetcher. Holds the URLSession, the in-flight semaphore,
/// and the dedupe map for parallel requests of the same tile.
actor OSMTileFetcher {

    static let shared = OSMTileFetcher()

    private let log = Logger(subsystem: "eu.kolaczek.tripperdashpp", category: "OSMTileFetcher")

    // Tile provider URL is no longer a single constant — it comes from
    // the `MapStyle` passed into `fetch`. Both palettes use the SAME OSM
    // Carto source (see `MapStyle.tileURLTemplate`); the dark palette is a
    // composite-time recolour, not a separate download. The fetcher is
    // style-agnostic: it substitutes `{s}/{z}/{x}/{y}` and applies the
    // same rate-limit / retry / dedupe machinery regardless of palette.

    /// Mandatory under OSM tile policy. Without an identifiable
    /// User-Agent OSM.org bans the IP within minutes.
    private let userAgent: String = "TripperDashPP/1.0 (https://github.com/kolaCZek/TripperDashPlusPlus)"

    /// Cap concurrent fetches. OSM policy is "no heavy use" — 4 in
    /// flight is conservative for a navigation app and matches the
    /// concurrency we had on MKMapSnapshotter. Higher values risk
    /// rate-limit responses on long route bakes.
    private let maxConcurrent: Int = 4

    /// Per-attempt timeout. Anything longer than this on a 4G/LTE
    /// motorbike data connection has already failed in practice;
    /// fast-failing keeps the bake pipeline moving.
    private let perRequestTimeout: TimeInterval = 8.0

    /// Max retry attempts on transient errors (5xx, network blip).
    /// On 429 (rate-limit) we don't retry — that's a "back off" signal.
    private let maxRetries: Int = 2

    /// Dedicated URLSession with a small in-RAM URLCache. It covers the
    /// short window where a tile was just fetched but TileDiskCache
    /// hasn't finished writing it yet, so a second request for the same
    /// tile (overlapping anchors) can still be served without a new
    /// download.
    private lazy var session: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = perRequestTimeout
        config.timeoutIntervalForResource = perRequestTimeout * 2
        // 4 MB RAM, no disk: TileDiskCache already persists every tile,
        // so an HTTP disk cache would only store each tile a second time.
        // (It never got to revalidate either — a tile on disk is read
        // from TileDiskCache and never re-requested.)
        config.urlCache = URLCache(
            memoryCapacity: 4 * 1024 * 1024,
            diskCapacity: 0,
            directory: nil
        )
        config.httpAdditionalHeaders = [
            "User-Agent": userAgent,
            "Accept": "image/png,image/*;q=0.8"
        ]
        // Allow tile fetches over cellular — this IS a motorbike nav app.
        config.allowsCellularAccess = true
        // A request started during a signal drop waits for connectivity
        // (bounded by the 16 s resource timeout) instead of failing at once.
        // The session is not a background URLSession: completions stay on
        // our normal queue, and the bake pipeline copes with BG itself.
        config.waitsForConnectivity = true
        return URLSession(configuration: config)
    }()

    /// Concurrency gate — never more than `maxConcurrent` HTTP fetches
    /// in flight at once. Implemented as a counter that callers
    /// increment/decrement; under contention they suspend on a
    /// continuation in `waitForSlot`.
    private var inFlight: Int = 0
    /// Keyed so an urgent request for the same tile can promote it.
    private var waiters: [(key: String, cont: CheckedContinuation<Void, Never>)] = []
    /// Served before `waiters`: tiles the dash shows right now (the bake
    /// around the rider), ahead of the corridor's look-ahead.
    private var urgentWaiters: [CheckedContinuation<Void, Never>] = []
    /// Promoted before their fetch reached `waitForSlot` (or while it holds
    /// a slot); cleared when the fetch ends.
    private var promotedKeys: Set<String> = []

    /// Dedupe map — if two callers ask for the same tile at the same
    /// time (which happens when overlapping anchors converge on the
    /// same XYZ), we share the one in-flight Task instead of firing
    /// two HTTP requests. Network-efficient AND nicer to OSM.org.
    private var inFlightTasks: [String: Task<Data, Error>] = [:]

    /// Fetch the PNG bytes for tile (z, x, y) in the given `style`.
    /// Returns the raw PNG data — caller is responsible for caching to
    /// disk (via TileDiskCache, keyed by the same style) and decoding to
    /// CGImage.
    /// `urgent`: the tile is on the dash now; it skips the queued look-ahead,
    /// and promotes a queued normal fetch of the same tile it joins (the
    /// rider's tiles overlap the route start's at ride start).
    func fetch(style: MapStyle, z: Int, x: Int, y: Int, urgent: Bool = false) async throws -> Data {
        // Sanity-clamp y to valid range (Web Mercator). x wraps around
        // the antimeridian but we don't expect any real-world route
        // to hit longitude ±180 within the lateral buffer.
        let n = 1 << z
        guard y >= 0 && y < n else { throw OSMTileFetchError.http(status: 400) }
        let xWrapped = ((x % n) + n) % n   // wrap negatives too

        // Dedupe / in-flight key is namespaced by the TILE cache
        // namespace (the provider), not the palette. Light and dark share
        // one OSM source (dark is a composite-time recolour), so a light
        // and a dark request for the same (z, x, y) SHOULD collapse onto
        // one shared fetch and one cached PNG — that's the efficiency win.
        let key = "\(style.tileCacheNamespace)/\(z)/\(xWrapped)/\(y)"

        // Dedupe — coalesce with any in-flight task for the same key.
        if let existing = inFlightTasks[key] {
            if urgent { promote(key) }
            do {
                return try await existing.value
            } catch {
                // The shared task failed; fall through and try our own.
                // (Don't propagate the SHARED failure — the original
                // caller already got it; we want our own retry chance.)
                log.debug("Dedupe peer failed, retrying solo: \(key, privacy: .public)")
            }
        }

        let task = Task<Data, Error> { [weak self] in
            guard let self else { throw OSMTileFetchError.cancelled }
            return try await self.fetchWithSlot(style: style, z: z, x: xWrapped, y: y, key: key, urgent: urgent)
        }
        inFlightTasks[key] = task

        // Only our own entry: a failed-peer retry may have replaced it (and
        // been promoted) by the time we finish.
        defer {
            if inFlightTasks[key] == task { inFlightTasks[key] = nil; promotedKeys.remove(key) }
        }
        return try await task.value
    }

    /// Pick a deterministic subdomain shard for the `{s}` placeholder so
    /// the same (x, y) always resolves to the same host — keeps URLCache
    /// warm and spreads load across a provider's shard hosts. Returns nil
    /// when the style's template has no `{s}` — which is the case for OSM
    /// Carto (single canonical host, empty `subdomains`), so today this
    /// always returns nil and `{s}` is left unsubstituted (there is none).
    private func shard(forX x: Int, y: Int, subdomains: [String]) -> String? {
        guard !subdomains.isEmpty else { return nil }
        let idx = abs(x &+ y) % subdomains.count
        return subdomains[idx]
    }

    /// Wrap a single fetch with the concurrency-gate dance + retry
    /// loop. Split out so the dedupe wrapper above can share it.
    private func fetchWithSlot(style: MapStyle, z: Int, x: Int, y: Int, key: String, urgent: Bool) async throws -> Data {
        await waitForSlot(key: key, urgent: urgent)
        defer { releaseSlot() }

        var template = style.tileURLTemplate
        if let s = shard(forX: x, y: y, subdomains: style.subdomains) {
            template = template.replacingOccurrences(of: "{s}", with: s)
        }
        let url = URL(string: template
            .replacingOccurrences(of: "{z}", with: "\(z)")
            .replacingOccurrences(of: "{x}", with: "\(x)")
            .replacingOccurrences(of: "{y}", with: "\(y)")
        )!
        #if DEBUG
        log.debug("Tile URL [\(style.tileCacheNamespace, privacy: .public)]: \(url.absoluteString, privacy: .public)")
        #endif

        var lastError: Error?
        for attempt in 0...maxRetries {
            if attempt > 0 {
                // Exponential backoff: 500 ms, 1 s — bounded so
                // a stuck connection doesn't pause the whole bake.
                let delay = UInt64(0.5 * pow(2.0, Double(attempt - 1)) * 1_000_000_000)
                try? await Task.sleep(nanoseconds: delay)
            }
            do {
                let (data, response) = try await session.data(from: url)
                guard let http = response as? HTTPURLResponse else {
                    throw OSMTileFetchError.network(underlying: URLError(.badServerResponse))
                }
                switch http.statusCode {
                case 200:
                    log.debug("OSM fetch OK \(key, privacy: .public) (\(data.count, privacy: .public) B, attempt \(attempt, privacy: .public))")
                    return data
                case 429:
                    // Rate-limited — bail immediately, no retry. Caller
                    // should treat this as a soft failure (land-fill
                    // the tile) and not hammer the server.
                    log.warning("OSM 429 rate-limited on \(key, privacy: .private)")
                    throw OSMTileFetchError.rateLimited
                case 500...599:
                    // Transient server error — retry per the backoff loop.
                    lastError = OSMTileFetchError.http(status: http.statusCode)
                    continue
                default:
                    // 4xx other than 429 = permanent client error;
                    // don't retry, surface to caller.
                    throw OSMTileFetchError.http(status: http.statusCode)
                }
            } catch let urlError as URLError where urlError.code == .cancelled {
                throw OSMTileFetchError.cancelled
            } catch let urlError as URLError {
                // Network blip — eligible for retry.
                lastError = OSMTileFetchError.network(underlying: urlError)
                continue
            } catch {
                // Already an OSMTileFetchError (e.g. rateLimited) —
                // propagate as-is, don't retry.
                throw error
            }
        }
        throw lastError ?? OSMTileFetchError.network(underlying: URLError(.unknown))
    }

    /// Suspend until a concurrency slot is free, then claim it. A woken
    /// waiter inherits the releaser's slot (`inFlight` is not touched), so
    /// no newcomer can take it between the release and the resume.
    private func waitForSlot(key: String, urgent: Bool) async {
        if inFlight < maxConcurrent {
            inFlight += 1
            return
        }
        let urgent = urgent || promotedKeys.contains(key)
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            if urgent { urgentWaiters.append(cont) } else { waiters.append((key, cont)) }
        }
    }

    /// Move `key`'s queued normal fetch to the urgent lane. If its task has
    /// not queued yet, `waitForSlot` picks the mark up; once it holds a
    /// slot there is nothing to do.
    private func promote(_ key: String) {
        guard let i = waiters.firstIndex(where: { $0.key == key }) else {
            promotedKeys.insert(key)
            return
        }
        urgentWaiters.append(waiters.remove(at: i).cont)
    }

    /// Release a slot: hand it to the next waiter (urgent ones first), or
    /// free it.
    private func releaseSlot() {
        if !urgentWaiters.isEmpty {
            urgentWaiters.removeFirst().resume()
        } else if !waiters.isEmpty {
            waiters.removeFirst().cont.resume()
        } else {
            inFlight -= 1
        }
    }
}
