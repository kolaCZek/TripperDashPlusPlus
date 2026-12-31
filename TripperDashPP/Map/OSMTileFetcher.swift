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
//    - Identifiable User-Agent with app name, version and contact:
//      `appUserAgent`
//    - Local caching: every fetched tile is persisted by TileDiskCache
//      and served from there for up to `TileDiskCache.maxAgeDays` (30)
//      regardless of the response's HTTP caching headers — we don't
//      read Expires / Cache-Control, and we don't revalidate (no 304)
//    - Hard rate limit: max `maxConcurrent` requests in flight;
//      5xx / network errors retry `maxRetries` times with backoff;
//      429 / 403 (or a server answering nothing but 5xx) stops EVERY
//      request for the server's Retry-After, or 1 to 10 minutes without one
//    - Only what the rider still needs: a queued tile they rode past, or
//      whose ride ended, is dropped; without signal nothing queues up
//    - Disk-cache first → in practice only the FIRST trip into a
//      neighbourhood hits the network
//
//  Each end user runs their own copy from their own IP on their own
//  network, so tile requests are naturally distributed rather than
//  funnelled through one server — well within the policy's intent.
//

import CoreLocation
import Foundation
import OSLog

/// How the app introduces itself to the tile, search, weather and Overpass
/// servers. The OSM tile policy asks for it, and with the real version in it
/// a server can block one bad release instead of every rider.
nonisolated let appUserAgent: String = {
    let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
    return "TripperDashPP/\(version) (https://github.com/kolaCZek/TripperDashPlusPlus)"
}()

/// Errors that can come out of a tile fetch attempt. Surfaced to the
/// caller so it can decide whether to retry, give up, or leave that
/// tile's area land-filled in the composite.
enum OSMTileFetchError: Error {
    case http(status: Int)
    case rateLimited
    case network(underlying: Error)
    case cancelled
}

/// Where the rider is on the route one `RouteTileCache` bakes for. The cache
/// moves it on the main actor, the fetch queue reads it, so a tile queued a
/// while ago is judged by where the rider is NOW. `@unchecked Sendable`:
/// every access is under the lock.
nonisolated final class TileBakeWindow: @unchecked Sendable {
    /// A wing row (1.5 km beside the route) waits like the route row this
    /// much farther ahead.
    static let wingPenaltyMeters = 2_000.0

    private let behind: Double
    private let ahead: Double
    private let lock = NSLock()
    private var rider = 0.0
    private var open = true

    /// Wanted: from `behind` metres behind the rider to `ahead` ahead.
    init(behind: Double, ahead: Double) {
        self.behind = behind
        self.ahead = ahead
    }

    func move(to offset: Double) { lock.withLock { rider = offset } }
    /// The cache was replaced or its ride ended: nothing is wanted any more.
    func close() { lock.withLock { open = false } }
    var isOpen: Bool { lock.withLock { open } }

    /// Lower is fetched sooner, nil = not wanted. `offset` nil: around the
    /// rider, on the dash now.
    func rank(offset: Double?, row: Int) -> Double? {
        let (open, rider) = lock.withLock { (self.open, self.rider) }
        guard open else { return nil }
        guard let offset else { return -1 }
        let d = offset - rider
        guard d >= -behind, d <= ahead else { return nil }
        return d >= 0 ? d + Double(abs(row)) * Self.wingPenaltyMeters : ahead + Self.wingPenaltyMeters - d
    }
}

/// What a tile is fetched for: a composite `offset` metres along the route of
/// `window` (`row` 0 on the route, ±1 a wing), or around the rider (nil).
nonisolated struct TileWant: Sendable {
    let window: TileBakeWindow
    var offset: Double?
    var row = 0
    var rank: Double? { window.rank(offset: offset, row: row) }
}

/// Singleton fetcher. Holds the URLSession, the in-flight semaphore,
/// and the dedupe map for parallel requests of the same tile.
actor OSMTileFetcher {

    static let shared = OSMTileFetcher()
    /// OpenTopoMap's own: its queue, pauses and outages must not hold up the
    /// OSM map. No retries: a small server, and the OSM map takes
    /// over when it is down (`ownServerIsDown`).
    static let openTopoMap = OSMTileFetcher(maxRetries: 0)

    /// The vector tiles of the Rider style, another server than the OSM map's.
    /// One retry: a single hiccup must not switch the default map to it.
    static let shortbread = OSMTileFetcher(maxRetries: 1)

    nonisolated static func serving(_ style: MapStyle) -> OSMTileFetcher {
        switch style.look {
        case .rider:   return shortbread
        case .osm:     return shared
        case .terrain: return openTopoMap
        }
    }

    typealias Loader = @Sendable (URL) async throws -> (Data, URLResponse)
    private let loader: Loader?
    private let now: @Sendable () -> Date

    /// The app uses `shared`; tests pass their own transport and clock.
    init(maxRetries: Int = 2, loader: Loader? = nil, now: @escaping @Sendable () -> Date = { Date() }) {
        self.maxRetries = maxRetries
        self.loader = loader
        self.now = now
    }

    private let log = Logger(subsystem: "eu.kolaczek.tripperdashpp", category: "OSMTileFetcher")

    // Tile provider URL is no longer a single constant — it comes from
    // the `MapStyle` passed into `fetch` (`MapStyle.tileURLTemplate`). Both
    // palettes of the OSM look use the SAME source, recoloured at composite
    // time. One instance per provider (`serving`), the same
    // rate-limit / retry / dedupe machinery for all.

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
    private let maxRetries: Int

    /// No request before this. Set by `backOff`.
    private var blockedUntil: Date?
    static let firstBackoffSeconds: TimeInterval = 60
    static let maxBackoffSeconds: TimeInterval = 600
    /// Next pause when the server doesn't name one; doubles per episode,
    /// back to the first one with the first tile served.
    private var backoffSeconds = OSMTileFetcher.firstBackoffSeconds

    /// The last tile ran out of attempts with no answer from the server to
    /// anything: nothing queues (the composites are finished from the disk
    /// and repaired later, `RouteTileCache.extend`), and only a free slot
    /// asks, once. Any answer ends it.
    private(set) var offline = false
    /// HTTP answers / tiles received so far: whether anything came through
    /// while one tile was failing.
    private var answers = 0
    private var served = 0
    /// The tile that last ran out of attempts on server errors, until one is
    /// served: one bad tile is not a server that is down.
    private var erroredKey: String?

    /// Tiles that failed since the last one served. One bad tile is not an
    /// outage, three in a row may be (`ownServerIsDown` finds out).
    private var failedInARow = 0
    var isFailing: Bool { isBlocked || failedInARow >= 3 }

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
            "User-Agent": appUserAgent,
            "Accept": "image/png,application/vnd.mapbox-vector-tile,image/*;q=0.8"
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
    /// Resumed with true = you have the slot, false = dropped.
    private var waiters: [(key: String, cont: CheckedContinuation<Bool, Never>)] = []
    /// Everyone who asked for a tile being fetched; the most urgent one
    /// decides its place in the queue, and it is dropped once nobody wants it.
    private var wants: [String: [TileWant]] = [:]

    /// Queued fetches (tests).
    var queued: Int { waiters.count }

    /// Dedupe map — if two callers ask for the same tile at the same
    /// time (which happens when overlapping anchors converge on the
    /// same XYZ), we share the one in-flight Task instead of firing
    /// two HTTP requests. Network-efficient AND nicer to OSM.org.
    private var inFlightTasks: [String: Task<Data, Error>] = [:]

    /// Fetch the PNG bytes for tile (z, x, y) in the given `style`.
    /// Returns the raw PNG data — caller is responsible for caching to
    /// disk (via TileDiskCache, keyed by the same style) and decoding to
    /// CGImage.
    /// `want`: what for. Tiles the dash shows now go first, then the nearest
    /// ahead of the rider; a request joining a queued fetch of the same tile
    /// can move it forward (the rider's tiles overlap the route start's at
    /// ride start).
    func fetch(style: MapStyle, z: Int, x: Int, y: Int, want: TileWant) async throws -> Data {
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

        guard want.rank != nil else { throw OSMTileFetchError.cancelled }
        guard !isBlocked else { throw OSMTileFetchError.rateLimited }
        wants[key, default: []].append(want)

        // Dedupe — coalesce with any in-flight task for the same key. Its
        // failure is ours too: a retry of our own would only repeat it right
        // away; the composite is repaired later.
        if let existing = inFlightTasks[key] { return try await existing.value }

        let task = Task<Data, Error> {
            // In the task, not in the caller: gone before anyone else can
            // join a fetch that already ended.
            defer { self.inFlightTasks[key] = nil; self.wants[key] = nil }
            do {
                let data = try await self.fetchWithSlot(style: style, z: z, x: xWrapped, y: y, key: key)
                self.failedInARow = 0
                return data
            } catch OSMTileFetchError.cancelled {
                throw OSMTileFetchError.cancelled   // dropped, not failed
            } catch {
                self.failedInARow += 1
                throw error
            }
        }
        inFlightTasks[key] = task
        return try await task.value
    }

    private var isBlocked: Bool { blockedUntil.map { now() < $0 } ?? false }

    /// The most urgent of everyone waiting for `key`; nil = nobody wants it.
    private func rank(of key: String) -> Double? {
        wants[key]?.compactMap(\.rank).min()
    }

    /// Pick a deterministic subdomain shard for the `{s}` placeholder so
    /// the same (x, y) always resolves to the same host — keeps URLCache
    /// warm and spreads load across a provider's shard hosts. Returns nil
    /// when the style's template has no `{s}`, as OSM Carto's (single
    /// canonical host, empty `subdomains`).
    private func shard(forX x: Int, y: Int, subdomains: [String]) -> String? {
        guard !subdomains.isEmpty else { return nil }
        let idx = abs(x &+ y) % subdomains.count
        return subdomains[idx]
    }

    private func tileURL(style: MapStyle, z: Int, x: Int, y: Int) -> URL {
        var template = style.tileURLTemplate
        if let s = shard(forX: x, y: y, subdomains: style.subdomains) {
            template = template.replacingOccurrences(of: "{s}", with: s)
        }
        return URL(string: template
            .replacingOccurrences(of: "{z}", with: "\(z)")
            .replacingOccurrences(of: "{x}", with: "\(x)")
            .replacingOccurrences(of: "{y}", with: "\(y)")
        )!
    }

    /// A web page served with a 200 (a parked domain) is not a tile.
    private nonisolated static func isTile(_ data: Data, _ style: MapStyle, z: Int, x: Int, y: Int) -> Bool {
        // A vector tile we can't read would stay on the disk as a hole. One we
        // can is kept, so that drawing it doesn't read it again.
        style.look == .rider ? VectorTilePaths.load(z: z, x: x, y: y, data: data) != nil : data.starts(with: [0x89, 0x50, 0x4E, 0x47])
    }

    /// Whether the server gives out this tile right now: one request, past
    /// the queue and not from the RAM cache.
    func answers(style: MapStyle, z: Int, x: Int, y: Int) async -> Bool {
        guard !isBlocked else { return false }
        let url = tileURL(style: style, z: z, x: x, y: y)
        if loader == nil { session.configuration.urlCache?.removeCachedResponse(for: URLRequest(url: url)) }
        guard let (data, response) = try? await load(url),
              (response as? HTTPURLResponse)?.statusCode == 200, Self.isTile(data, style, z: z, x: x, y: y) else { return false }
        failedInARow = 0
        offline = false
        return true
    }

    /// Named, because Xcode warns about the `await` in a closure used as a default argument.
    @Sendable private nonisolated static func isOnDisk(_ style: MapStyle, z: Int, x: Int, y: Int) async -> Bool {
        await TileDiskCache.shared.read(style: style, z: z, x: x, y: y) != nil
    }

    /// Whether the OSM map should stand in for `look` around `coord`:
    /// its `own` server gives no tile while the OSM one does. With
    /// neither there is no signal, which says nothing about the server: stays
    /// as it `was`, unless only one of the two maps is on the disk here. Asked
    /// again at the end: the signal may have come back between the two.
    nonisolated static func ownServerIsDown(_ look: MapLook, was: Bool, near coord: CLLocationCoordinate2D,
                                            own: OSMTileFetcher, osm: OSMTileFetcher,
                                            onDisk: @Sendable (MapStyle, Int, Int, Int) async -> Bool = OSMTileFetcher.isOnDisk) async -> Bool {
        let z = VectorMapPainter.maxSourceZoom       // every server has it
        let tile = WebMercator.tile(for: coord, zoom: z)
        let x = Int(floor(tile.x)), y = Int(floor(tile.y))
        let style = MapStyle(palette: .light, look: look)
        if await own.answers(style: style, z: z, x: x, y: y) { return false }
        guard await osm.answers(style: .light, z: z, x: x, y: y) else {
            let shown = 15, near = WebMercator.tile(for: coord, zoom: shown)
            let nx = Int(floor(near.x)), ny = Int(floor(near.y))
            let source = style.sourceZoom(for: shown), shift = shown - source
            let ownThere = await onDisk(style, source, nx >> shift, ny >> shift)
            let osmThere = await onDisk(.light, shown, nx, ny)
            return ownThere == osmThere ? was : osmThere
        }
        return await !own.answers(style: style, z: z, x: x, y: y)
    }

    /// Wrap a single fetch with the concurrency-gate dance + retry
    /// loop. Split out so the dedupe wrapper above can share it.
    private func fetchWithSlot(style: MapStyle, z: Int, x: Int, y: Int, key: String) async throws -> Data {
        guard await waitForSlot(key: key) else { throw OSMTileFetchError.cancelled }
        defer { releaseSlot() }

        let url = tileURL(style: style, z: z, x: x, y: y)
        #if DEBUG
        log.debug("Tile URL [\(style.tileCacheNamespace, privacy: .public)]: \(url.absoluteString, privacy: .public)")
        #endif

        let answersBefore = answers, servedBefore = served
        var lastError: OSMTileFetchError?
        for attempt in 0...(offline ? 0 : maxRetries) {
            if attempt > 0 {
                // Exponential backoff: 500 ms, 1 s — bounded so
                // a stuck connection doesn't pause the whole bake.
                let delay = UInt64(0.5 * pow(2.0, Double(attempt - 1)) * 1_000_000_000)
                try? await Task.sleep(nanoseconds: delay)
            }
            // The rider rode past it, the ride ended, or the server asked for
            // a pause since this was queued.
            guard rank(of: key) != nil else { throw OSMTileFetchError.cancelled }
            guard !isBlocked else { throw OSMTileFetchError.rateLimited }
            do {
                let (data, response) = try await load(url)
                guard let http = response as? HTTPURLResponse else {
                    throw OSMTileFetchError.network(underlying: URLError(.badServerResponse))
                }
                answers += 1
                if offline { offline = false; log.info("Tile server answers again") }
                // Seconds only; a date counts as none (`backOff` has its own pause).
                let retryAfter = http.value(forHTTPHeaderField: "Retry-After").flatMap { Int($0) }.map { TimeInterval($0) }
                switch http.statusCode {
                case 200:
                    guard Self.isTile(data, style, z: z, x: x, y: y) else { throw OSMTileFetchError.http(status: 200) }
                    log.debug("OSM fetch OK \(key, privacy: .public) (\(data.count, privacy: .public) B, attempt \(attempt, privacy: .public))")
                    served += 1
                    erroredKey = nil
                    backoffSeconds = Self.firstBackoffSeconds
                    return data
                case 403, 429:
                    // Rate-limited or refused — no retry, and nothing else
                    // either until the pause is over. The caller treats it
                    // as a soft failure (land-fill the tile).
                    backOff(retryAfter, status: http.statusCode)
                    throw OSMTileFetchError.rateLimited
                case 503 where retryAfter != nil:
                    backOff(retryAfter, status: http.statusCode)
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
        // Every attempt failed. Nothing came back for anything meanwhile: no
        // signal. Only errors did, for a second tile in a row: the server is
        // down, leave it alone.
        if answers == answersBefore {
            if !offline { log.info("No answer from the tile server, \(self.waiters.count, privacy: .public) queued tiles dropped") }
            offline = true
            dropQueue()
        } else if served == servedBefore, case .http(let status)? = lastError {
            if let erroredKey, erroredKey != key { backOff(nil, status: status) }
            erroredKey = key
        }
        throw lastError ?? OSMTileFetchError.network(underlying: URLError(.unknown))
    }

    private func load(_ url: URL) async throws -> (Data, URLResponse) {
        if let loader { return try await loader(url) }
        return try await session.data(from: url)
    }

    /// Stop every request for `retryAfter`, or for a pause that doubles with
    /// each episode. The other answers to requests already on the wire when
    /// it began are the same episode.
    private func backOff(_ retryAfter: TimeInterval?, status: Int) {
        let wasBlocked = isBlocked
        if wasBlocked, retryAfter == nil { return }
        // At least a few seconds (a 0 would mean no pause at all), at most a
        // day (a nonsense value must not end the map for good).
        let pause = min(max(retryAfter ?? backoffSeconds, 10), 86_400)
        if retryAfter == nil { backoffSeconds = min(backoffSeconds * 2, Self.maxBackoffSeconds) }
        blockedUntil = max(blockedUntil ?? .distantPast, now().addingTimeInterval(pause))
        dropQueue()
        if !wasBlocked { log.warning("Tile server answered \(status, privacy: .public), no requests for \(Int(pause), privacy: .public) s") }
    }

    /// Suspend until a concurrency slot is free, then claim it. A woken
    /// waiter inherits the releaser's slot (`inFlight` is not touched), so
    /// no newcomer can take it between the release and the resume. False:
    /// dropped, no slot taken.
    private func waitForSlot(key: String) async -> Bool {
        if inFlight < maxConcurrent {
            inFlight += 1
            return true
        }
        if offline { return false }
        return await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
            waiters.append((key, cont))
        }
    }

    private func dropQueue() {
        for w in waiters { w.cont.resume(returning: false) }
        waiters = []
    }

    /// Release a slot: drop what nobody wants any more, hand the slot to the
    /// most urgent waiter (the longest-waiting of equals), or free it.
    private func releaseSlot() {
        var keep: [(key: String, cont: CheckedContinuation<Bool, Never>)] = []
        var best: (index: Int, rank: Double)?
        for w in waiters {
            guard let r = rank(of: w.key) else { w.cont.resume(returning: false); continue }
            if r < best?.rank ?? .infinity { best = (keep.count, r) }
            keep.append(w)
        }
        waiters = keep
        if let best {
            waiters.remove(at: best.index).cont.resume(returning: true)
        } else {
            inFlight -= 1
        }
    }
}
