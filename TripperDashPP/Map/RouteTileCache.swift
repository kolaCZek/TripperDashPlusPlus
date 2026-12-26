//
//  RouteTileCache.swift
//  TripperDashPP
//
//  Pre-fetched OSM map tiles along a route line, stitched into 1280×1280
//  composite bitmaps so the BG render path never has to ask MapKit to
//  draw anything. (Bitmap side = gridSide × 256; gridSide is 5, ODD on
//  purpose — see the `gridSide` doc comment for why even sizes leave a
//  black wedge at the frame edge.)
//
//  Design (post-OSM-migration, late June 2026):
//
//    We used to call `MKMapSnapshotter.start` for each anchor, which
//    bit us on iOS 16+: MapKit's GPU compositor is blocked from
//    `.background` along with the rest of Metal. We had a state
//    machine + did-become-active drain queue + measured-geometry
//    persistence to work around it, and the whole thing was a tax
//    we paid on every reroute.
//
//    OSM raster tiles fix this at the source: they're plain HTTPS
//    PNG GETs (see `OSMTileFetcher`). URLSession works fine from
//    `.background`. The on-disk cache becomes a pile of standard
//    `{z}/{x}/{y}.png` files, browseable in Preview. Geometry is
//    fully deterministic (Web Mercator math, see `WebMercator`),
//    so we no longer persist any measured pxPerDeg headers.
//
//  Tile geometry:
//
//    * Anchor stride: ~700 m along the polyline.
//    * Per-anchor composite: 5×5 OSM tiles (each 256×256 native) →
//      1280×1280 px bitmap centered on the anchor. Span at z=15 is
//      ~3.9 km × 3.9 km at 50°N — comfortably wider than the dash
//      frame at the widest (highway) zoom, with symmetric margin on
//      every side so the frame is always fully covered.
//    * Lateral buffer: ±1500 m (left + right wings) on the base layer
//      only; the coarse / fine layers bake the main row alone.
//
//  Pre-fetch budget:
//
//    * 35 km route → ~50 main anchors + ~100 lateral = ~150 anchors in
//      total; only the fast-start window is baked up front, `extend(near:)`
//      bakes the rest as the rider approaches.
//    * Each anchor fetches up to 25 OSM tiles (49 on the 7×7 sibling
//      layers), deduped against neighbouring
//      anchors and the disk cache → in practice ~300-500 unique tiles
//      for a brand-new region, ~0 for a re-bake of familiar territory.
//    * Wall-clock: ~5-15 s on 4G cold, ~1-2 s warm-cache.
//    * Memory: decoded composites are held only in an NSCache(8), decoded
//      256² source tiles in `DecodedTileCache` (64); baked
//      composites live as PNG bytes in `RouteTile.jpeg` (misnomer kept
//      for compat), and `bakeAnchors` drops those more than
//      `evictBehindMeters` behind the rider, so the cache doesn't grow
//      with ride length.
//

import CoreGraphics
import CoreLocation
import CoreText
import Foundation
import ImageIO
import MapKit
import OSLog
import UIKit

/// One pre-rendered map tile composite + the geometry to place it.
///
/// The field name `jpeg` is a historical artifact — the bytes are
/// now PNG-encoded (OSM tiles are PNG natively, and re-encoding to
/// JPEG would discard the alpha channel + add encoding cost for no
/// memory savings on a 256-colour-palette PNG). Renamed inside
/// `MapViewSource` would ripple too far; the name is internal and
/// the contents are still self-describing image data.
///
/// `nonisolated`: built off the main actor by `RouteTileCache.composite`
/// and handed back to it; a plain immutable value.
nonisolated struct RouteTile: Sendable {
    /// Center coordinate of the tile composite.
    let center: CLLocationCoordinate2D
    /// Image bytes (PNG). Decoded lazily — see `RouteTileSnapshot.image(for:atIndex:)`.
    /// Empty for a position-fallback tile, whose decoded image is kept
    /// instead (`RouteTileSnapshot.positionFallbackDecodedImage`).
    let jpeg: Data
    /// Pixel dimensions of the decoded image. Always
    /// `(tilePixels, tilePixels)` for OSM stitches, but kept as a
    /// field for backward compatibility with the MapKit-era renderer.
    let pixelSize: CGSize
    /// Pixel coordinates inside the bitmap where `center` lands: within
    /// half a pixel of the midpoint (`stitch` paints whole-pixel tile
    /// offsets).
    let centerPixel: CGPoint
    /// Pixels per degree of longitude at `center`, derived analytically
    /// from `WebMercator.pixelsPerDegreeLongitude(zoom:)`. No probe,
    /// no measurement — Web Mercator is fully deterministic.
    let pxPerDegLon: Double
    /// Pixels per degree of latitude at `center`. Latitude-dependent
    /// (Mercator y-stretch) — see `WebMercator.pixelsPerDegreeLatitude`.
    let pxPerDegLat: Double
    /// OSM zoom level this composite was baked at (base 15, coarse 13,
    /// fine 16). The renderer scales `currentZoom` by
    /// `2^(baseZoom - osmZoom)` so a coarse tile (fewer px per metre)
    /// isn't drawn tiny and a fine tile isn't drawn huge — the on-screen
    /// ground scale stays consistent across layers.
    let osmZoom: Int
    /// Source tiles that could not be fetched, land-filled in the bitmap.
    /// Empty = complete; otherwise `extend` / `ensurePositionFallback` bake
    /// the composite again once one of them can be had.
    let missing: [TileXY]
}

/// Slippy-map address of a source tile (the zoom is the composite's).
nonisolated struct TileXY: Hashable, Sendable {
    let x: Int
    let y: Int
}

/// A stitched composite's bitmap handed from the off-main `stitch` to the
/// cache. `@unchecked Sendable`: a CGImage is immutable.
nonisolated final class CompositeImage: @unchecked Sendable {
    let cgImage: CGImage
    init(_ cgImage: CGImage) { self.cgImage = cgImage }
}

/// Decoded 256² source tiles shared by every composite build, so the
/// overlapping composites of one corridor (each z=15 tile sits in ~8 of
/// them) decode it once instead of once per composite. Keyed by (z, x, y)
/// only: raw tiles are palette-independent — the dark recolour runs on the
/// whole stitched bitmap afterwards (`composite` → `stitch`), and both
/// palettes share one disk namespace (`MapStyle.tileCacheNamespace`).
/// NSCache is thread-safe; the composites that use it run off the main
/// actor, several at a time.
nonisolated final class DecodedTileCache: @unchecked Sendable {
    static let shared = DecodedTileCache()

    /// ~64 tiles × 256 KB ≈ 16 MB.
    static let maxTiles = 64

    private let cache = NSCache<NSString, CGImage>()

    init() {
        cache.countLimit = Self.maxTiles
        cache.totalCostLimit = Self.maxTiles * WebMercator.tilePixels * WebMercator.tilePixels * 4
    }

    func image(z: Int, x: Int, y: Int) -> CGImage? {
        cache.object(forKey: Self.key(z: z, x: x, y: y))
    }

    func insert(_ image: CGImage, z: Int, x: Int, y: Int) {
        cache.setObject(image, forKey: Self.key(z: z, x: x, y: y), cost: image.bytesPerRow * image.height)
    }

    /// Decode PNG bytes now (not lazily at draw time), so the cached
    /// CGImage holds the pixels and a hit really skips the decode.
    static func decode(_ data: Data) -> CGImage? {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let options = [kCGImageSourceShouldCacheImmediately: true] as CFDictionary
        return CGImageSourceCreateImageAtIndex(src, 0, options)
    }

    private static func key(z: Int, x: Int, y: Int) -> NSString {
        "\(z)/\(x)/\(y)" as NSString
    }
}

/// Process-wide cap on composites being stitched at once (the CPU part:
/// CGContext, recolour, PNG encode — each holds a 6.5-12.8 MB bitmap).
/// While stitching ran on the main actor only one could run at a time,
/// whatever the number of caches baking; off the main actor the base, a
/// reroute bake, the fine layer and the rescue tile could otherwise all
/// stitch together. Tile fetches are not gated — waiting on the network
/// must not hold a slot.
actor CompositeGate {
    nonisolated static let shared = CompositeGate(limit: RouteTileCache.parallelism)

    private let limit: Int
    private var running = 0
    private var waiters: [CheckedContinuation<Void, Never>] = []
    /// Served first: the composite around the rider (on the dash now).
    private var urgentWaiters: [CheckedContinuation<Void, Never>] = []

    init(limit: Int) {
        self.limit = limit
    }

    /// Waiters in both lanes (tests).
    var queued: Int { waiters.count + urgentWaiters.count }

    func acquire(urgent: Bool = false) async {
        if running < limit {
            running += 1
            return
        }
        await withCheckedContinuation { cont in
            if urgent { urgentWaiters.append(cont) } else { waiters.append(cont) }
        }
    }

    /// Hands the slot straight to the oldest waiter, if any.
    func release() {
        if !urgentWaiters.isEmpty {
            urgentWaiters.removeFirst().resume()
        } else if !waiters.isEmpty {
            waiters.removeFirst().resume()
        } else {
            running -= 1
        }
    }
}

/// What a dash frame reads of a `RouteTileCache`, copied on the main actor
/// when the frame is taken (`MapViewSource.makeFrame`), so the frame renders
/// off the main actor while bakes keep changing the live cache. The arrays
/// are copy-on-write: a snapshot is O(1). `@unchecked Sendable`: every
/// member is a `let`; `imageCache` is the live cache's NSCache (thread-safe,
/// keyed by `imageKey`) and a UIImage is immutable. A class, so
/// the frame tells its layers apart with `===` as it did the live caches.
nonisolated final class RouteTileSnapshot: @unchecked Sendable {
    let tiles: [RouteTile]
    let tileRowKind: [Int]
    let tileAnchorIndex: [Int]
    let imageCache: NSCache<NSNumber, UIImage>
    let positionFallbackTile: RouteTile?
    let positionFallbackImage: UIImage?
    let style: MapStyle
    let zoom: Int
    let gridSide: Int
    let anchorStride: CLLocationDistance
    let bakesLateralRows: Bool
    static let maxTileCentreDistance = RouteTileCache.maxTileCentreDistance
    static let positionFallbackValidRadius = RouteTileCache.positionFallbackValidRadius
    static func positionRadiusScale(zoom: Int, gridSide: Int) -> Double {
        RouteTileCache.positionRadiusScale(zoom: zoom, gridSide: gridSide)
    }

    @MainActor init(_ cache: RouteTileCache) {
        tiles = cache.tiles
        tileRowKind = cache.tileRowKind
        tileAnchorIndex = cache.tileAnchorIndex
        imageCache = cache.imageCache
        positionFallbackTile = cache.positionFallbackTile
        positionFallbackImage = cache.positionFallbackImage
        style = cache.style
        zoom = cache.zoom
        gridSide = cache.gridSide
        anchorStride = cache.anchorStride
        bakesLateralRows = cache.bakesLateralRows
    }

    // MARK: - Lookup

    /// Find the composite whose center is closest to `coord`. Returns
    /// `nil` if no tile centre is within `maxTileCentreDistance` (and, on
    /// a layer without wing rows, no main-row tile within 1.5 km) — the
    /// off-route / re-routing scenario.
    ///
    /// **Main-row preference**: a wing tile is centred 1.5 km lateral
    /// to the route. If the rider is on the route, both a main tile
    /// (~350 m away in route direction) and a wing tile (~1.5 km
    /// lateral) qualify under the 700 m hint guardrail — but only the
    /// main tile is visually correct (the wing tile's geographic centre
    /// sits 1.5 km off-route, so the rider would appear in the bitmap
    /// 1.5 km off the polyline). Bias the search toward main-row.
    /// **Hint validity**: `hintIndex` comes from the caller's *previous*
    /// call and may index a DIFFERENT cache instance. `MapViewSource`
    /// keeps one hint but renders from three sibling layers (base
    /// bakeAhead 8 km — 2 km after a mid-ride re-bake — coarse 3 km at
    /// 1400 m spacing, fine 2 km; only base has wing rows) whose `tiles` arrays have
    /// very different lengths, and a batch bake reorders `tiles` under a
    /// live hint too. A hint past the end of THIS array must therefore be
    /// discarded rather than clamped: clamping `lo` to a nonsensical
    /// window still searches the wrong tiles, whereas falling through to
    /// the full scan below is correct by construction. Crashed a rider
    /// mid-ride with `Range requires lowerBound <= upperBound` when a
    /// base-cache hint (~300) was applied to a freshly-installed fine
    /// layer (~80 tiles), making `lo=296 > hi=79`.
    func nearestTile(to coord: CLLocationCoordinate2D, hintIndex: Int? = nil) -> (RouteTile, Int)? {
        guard !tiles.isEmpty else { return nil }

        // Identify which tiles are main-row (lateralRow == 0). We
        // cached this at bake-time in `tileRowKind`.
        func isMain(_ i: Int) -> Bool {
            return tileRowKind[i] == 0
        }

        if let hint = hintIndex, hint < tiles.count {
            let lo = max(0, hint - 4)
            let hi = min(tiles.count - 1, hint + 4)
            // First pass: main-row only.
            var bestMain = -1
            var bestMainDist = CLLocationDistance.greatestFiniteMagnitude
            for i in lo...hi where isMain(i) {
                let d = PolylineMath.haversine(coord, tiles[i].center)
                if d < bestMainDist {
                    bestMainDist = d
                    bestMain = i
                }
            }
            // If a main-row tile is "close enough" (within this layer's
            // stride — an on-route rider is at most half a stride from a
            // main anchor), prefer it over any wing tile in the window.
            if bestMain >= 0 && bestMainDist < anchorStride {
                return (tiles[bestMain], bestMain)
            }
            // Otherwise fall back to ANY tile (main or wing) within window.
            // Seed with `greatestFiniteMagnitude` and iterate the whole
            // window rather than special-casing `lo` and starting at
            // `lo + 1`: the closed range `(lo + 1)...hi` traps when
            // `lo == hi`, which a single-tile cache reaches with a
            // perfectly valid hint of 0.
            var best = lo
            var bestDist = CLLocationDistance.greatestFiniteMagnitude
            for i in lo...hi {
                let d = PolylineMath.haversine(coord, tiles[i].center)
                if d < bestDist {
                    bestDist = d
                    best = i
                }
            }
            if bestDist < 700 {
                return (tiles[best], best)
            }
        }

        // Full-scan fallback: also bias toward main-row.
        var bestMainIdx = -1
        var bestMainDist = CLLocationDistance.greatestFiniteMagnitude
        for (i, t) in tiles.enumerated() where isMain(i) {
            let d = PolylineMath.haversine(coord, t.center)
            if d < bestMainDist {
                bestMainDist = d
                bestMainIdx = i
            }
        }
        if bestMainIdx >= 0 && bestMainDist < 1500 {
            return (tiles[bestMainIdx], bestMainIdx)
        }
        // A layer without wing rows (coarse / fine) has nothing near a
        // rider this far off the route — where the old wings would have
        // won. Miss, so the renderer retries the base layer, whose wings
        // cover it. (A fine main tile >1.5 km away would not even have the
        // rider on its ~2.7 km bitmap.)
        // ponytail: coarse's 22 km composite would still cover 1.5-1.8 km
        // off-route, but this hands it to base, which blacks the frame
        // edges below ~0.77×. Only matters when manually zoomed out while
        // off the route; give coarse its own limit if riders notice.
        guard bakesLateralRows else { return nil }
        // Final fallback: any tile within the draw-time limit. Same number
        // the renderer enforces (`drawTileCacheFrame`): a looser limit here
        // only hands it tiles it rejects — an error log and a full rescan
        // every frame between the two limits.
        var bestIdx = 0
        var bestDist = CLLocationDistance.greatestFiniteMagnitude
        for (i, t) in tiles.enumerated() {
            let d = PolylineMath.haversine(coord, t.center)
            if d < bestDist {
                bestDist = d
                bestIdx = i
            }
        }
        guard bestDist <= Self.maxTileCentreDistance else { return nil }
        return (tiles[bestIdx], bestIdx)
    }

    /// Return the position-fallback tile IF it currently covers `coord`
    /// (rider within `positionFallbackValidRadius` of its centre), else
    /// nil. Pure query — never triggers a bake. Call this from the
    /// off-corridor render path AFTER `nearestTile` has already missed (the
    /// z=16 / z=13 position caches in `MapViewSource` ask it directly).
    ///
    /// "Covers" uses the validity radius, not the earlier re-bake ring
    /// (`positionFallbackRefreshRadius`), so the answer is stable: a tile that
    /// says it covers you now won't flip to "stale" one fix later unless you
    /// actually moved.
    func coveringPositionFallbackTile(for coord: CLLocationCoordinate2D) -> RouteTile? {
        guard let tile = positionFallbackTile else { return nil }
        let d = PolylineMath.haversine(coord, tile.center)
        // Span only, not latitude: past the true reach the frame shows black
        // corners (as before), not the vector frame, and the refresh lead
        // stays ≥ 400 m at any latitude.
        return d <= Self.positionFallbackValidRadius * Self.positionRadiusScale(zoom: zoom, gridSide: gridSide) ? tile : nil
    }

    /// Decoded UIImage for `tile`. Cached; safe to call every frame.
    /// `idx` is the position in `tiles` that `nearestTile` just returned;
    /// the memo is keyed by the stable anchor index behind it (`imageKey`).
    func image(for tile: RouteTile, atIndex idx: Int) -> UIImage? {
        guard tileAnchorIndex.indices.contains(idx) else { return UIImage(data: tile.jpeg) }
        let key = Self.imageKey(anchor: tileAnchorIndex[idx], tile: tile)
        if let cached = imageCache.object(forKey: key) {
            return cached
        }
        guard let img = UIImage(data: tile.jpeg) else { return nil }
        imageCache.setObject(img, forKey: key)
        return img
    }

    /// Anchor index plus how many tiles are missing: a repaired composite
    /// misses fewer than the one it replaces, so a frame still drawing the
    /// old one can't leave its picture under the new one's key.
    static func imageKey(anchor: Int, tile: RouteTile) -> NSNumber {
        NSNumber(value: anchor * 64 + tile.missing.count)   // at most 7×7 tiles
    }

    /// Bitmap of the standalone `positionFallbackTile`, nil when none is
    /// baked. Safe to call every frame.
    func positionFallbackDecodedImage() -> UIImage? {
        positionFallbackTile == nil ? nil : positionFallbackImage
    }
}

/// Container + builder for `RouteTile`s along a route line (or a followed track).
@MainActor
final class RouteTileCache {

    // MARK: - Tunables

    /// Distance between successive composite anchors along the
    /// polyline. Tile composite span is ~3.9 km, so 700 m gives
    /// ~82 % overlap — enough that any rotation up to 360° still
    /// leaves the user position well inside a single composite.
    /// Default for the base layer; a sibling layer may override it per
    /// instance (`anchorStride`). `nonisolated` so it can be an init
    /// default argument, like `gridSide` / `zoom`.
    nonisolated static let stride: CLLocationDistance = 700

    /// How far AHEAD of `lastRiderRouteOffset` `snapToMainAnchor` will
    /// look for a matching anchor. Generous: it must survive a burst of
    /// missed fixes (tunnel, background suspension, patchy GPS) at
    /// motorway speed — 5 km is ~2 minutes at 150 km/h — while staying far
    /// below the distance at which a self-intersecting route would offer a
    /// false match.
    static let snapForwardWindow: CLLocationDistance = 5_000

    /// How far BEHIND `lastRiderRouteOffset` the same search will look.
    /// Small on purpose: riders move forward along a route, so a backward
    /// match is either GPS jitter (a couple of hundred metres at most) or
    /// a genuine turnaround, which is a reroute's job — not something to
    /// paper over by letting the map slide backwards.
    static let snapBackwardWindow: CLLocationDistance = 1_500

    /// How many OSM tiles per side of each composite. 5 × 256 = 1280 px,
    /// covers ~3.9 km at z=15, 50°N (latitude-dependent).
    ///
    /// MUST BE ODD. The block is centred on the anchor's tile via
    /// `floor(fx) - gridSide/2 … floor(fx) + gridSide/2`. With an EVEN
    /// gridSide the integer division `gridSide/2` makes that bracket
    /// ASYMMETRIC — e.g. gridSide=4 → `floor(fx)-2 … floor(fx)+1`, two
    /// tiles of margin on the left/top but only one on the right/bottom.
    /// When the anchor's fractional position lands near the right/bottom
    /// edge of its central tile, the composite then runs out of painted
    /// data up to a full tile (~785 m at z=15) short of the bitmap edge
    /// on those two sides. At the wide (highway 0.8×) zoom the dash frame
    /// reaches past the painted region and the rider sees a BLACK wedge
    /// at the edge of the screen — most visible at the end of a route
    /// where the last anchor often sits offset from the centre. An ODD
    /// gridSide makes the bracket symmetric (`±gridSide/2`), so every
    /// side carries equal margin and the frame is always fully covered.
    /// Field-reported 2026-06; reproduced + fixed via the PIL coverage
    /// simulation (see `osm-tile-cache-rendering-pitfalls.md` Pitfall 11).
    /// Default composite grid side (ODD — see doc above). Layers may
    /// override per instance, but every layer MUST stay odd.
    nonisolated static let gridSide: Int = 5

    /// OSM zoom level for the composites. Re-exposed here so callers
    /// (and tests) can find the source of truth in one place even
    /// though the value comes from `WebMercator.defaultZoom`.
    nonisolated static let zoom: Int = WebMercator.defaultZoom

    /// Max parallel composites being assembled. Each composite waits
    /// on up to 25 OSM tile fetches; capping the OUTER loop at 3
    /// composites in flight gives the fetcher's 4-way HTTP gate
    /// some breathing room and prevents progress from going
    /// "0% … 0% … 0% … 100%" in chunks. Also the process-wide stitch cap
    /// (`CompositeGate`).
    nonisolated static let parallelism = 3

    /// Most anchors a single `extend()` will queue for baking.
    ///
    /// Chosen from the 2026-09-02 ride: steady-state windows baked 6-11
    /// anchors, so 12 leaves normal riding completely unchanged, while the
    /// post-hard-snap bursts of 84-99 anchors get split across several passes.
    /// Those bursts are where the 1.7-2.5 s main-actor hops and 0 fps RTP
    /// windows happened — back when the stitch ran on the main actor; it
    /// runs off it now (`composite`), and the cap keeps the tiles nearest
    /// the rider first in the fetch queue.
    ///
    /// Note this is per CACHE, and `MapViewSource.extendTileCache` extends
    /// every installed layer (base, fine, and coarse once a zoom-out has
    /// baked it), so one throttled pass can queue up to ~36 anchors.
    ///
    /// It is a per-PASS cap, not a rate limit: `extend()` is called
    /// continuously while navigating, so the remaining anchors are picked
    /// up on subsequent passes rather than dropped.
    static let maxAnchorsPerExtend = 12

    /// Lateral buffer distance — how far perpendicular to the route
    /// the wing anchor rows sit. 1500 m means the user can drift up
    /// to ~2 km from the centerline (lateral offset + ~half a tile
    /// span) before the cache misses and the off-corridor fallback kicks in.
    static let lateralOffset: CLLocationDistance = 1500

    /// Hard upper bound on how far a drawn tile's geographic centre may be
    /// from the live GPS fix. Enforced at draw time in
    /// `MapFrame.drawTileCacheFrame`; a violation rejects the tile and
    /// re-anchors on the fix.
    ///
    /// Derived, not guessed — it has to sit in the gap between two numbers:
    ///
    ///   * LOWER bound 1540 m — the worst LEGITIMATE distance. A rider on
    ///     the route can have a wing tile as their nearest tile, and a wing
    ///     is `lateralOffset` (1500 m) to the side; add up to half an anchor
    ///     stride along the route (350 m) and the honest worst case is
    ///     hypot(1500, 350) ≈ 1540 m. Anything at or below this would reject
    ///     correct tiles.
    ///   * UPPER bound 1965 m — half the tile span. A tile is a 5 × 256 px
    ///     stitch at z=15, ≈3931 m per side at 50°N (3.07 m/px), so beyond
    ///     ~1965 m from its centre the rider is off the bitmap entirely and
    ///     the frame would show blank map under the puck regardless.
    ///
    /// 1800 m is comfortably inside both. Note the km-scale desync this
    /// guards against is an order of magnitude past this limit, so the exact
    /// value within that window is not critical — what matters is that the
    /// check exists and runs against the raw fix on every frame.
    nonisolated static let maxTileCentreDistance: CLLocationDistance = 1800

    // MARK: - Rolling-window tunables

    /// How far ahead of the route start the initial `prerender` call
    /// bakes tiles. Picked so `prerender` finishes in ~3-5 s on 4G
    /// from cold (no disk hits): 8 km / 700 m stride = ~12 main +
    /// 24 wings = ~36 composites × 25 tiles = ~900 max tile fetches
    /// (heavily dedup'd by overlap → typically ~250 unique tiles).
    nonisolated static let initialBakeAheadMeters: CLLocationDistance = 8000

    /// The start of that window that is baked and published first: the
    /// route row only (no wing rows) up to here. `prerender` hands it to the
    /// renderer and fires `firstBatch` before baking the rest.
    nonisolated static let firstBatchMeters: CLLocationDistance = 2000

    /// How far ahead of the current rider position the rolling
    /// extender keeps the cache warm. 5 km is comfortable margin:
    /// at 130 km/h (highway top of guerrilla) that's ~2.3 minutes
    /// of buffer, far longer than any conceivable bake latency
    /// even on dodgy mobile data.
    nonisolated static let rollingLookaheadMeters: CLLocationDistance = 5000

    /// How far BEHIND the rider position we keep extending. Small
    /// margin so a temporary stop or u-turn doesn't immediately
    /// drop the trailing tile, which would look bad to the rider
    /// (renderer would fall back to the vector-only frame directly behind
    /// them). Must stay below `evictBehindMeters`, or `extend` would
    /// re-bake what `bakeAnchors` just evicted.
    static let rollingTrailMeters: CLLocationDistance = 500

    /// How far BEHIND the rider (by route offset) a baked composite is
    /// kept; `bakeAnchors` evicts anything further back. At least
    /// `snapForwardWindow` (5 km) + `maxTileCentreDistance` (1.8 km): where
    /// a route passes near itself the snap can falsely jump up to 5 km
    /// ahead of the real rider (review C3, not fixed), and the tiles around
    /// the real position must survive that (review L2). (`resumeOffset` can
    /// jump farther, after two agreeing fixes; those tiles are re-baked from
    /// disk if it was wrong.) That also covers
    /// `snapBackwardWindow` (1.5 km). Costs 5 km more of composites held
    /// than the old 2 km window: ~21 base (main row every 700 m + a wing on
    /// each side) and ~7 fine, ~20 MB of PNG at the sizes measured on a
    /// Prague ride (~0.65 MB base, ~0.9 MB fine composite). A forward ride
    /// then holds ~12 km (7 behind + 5 ahead): ~33 MB base + ~15 MB fine,
    /// plus coarse once zoomed out.
    static let evictBehindMeters: CLLocationDistance = 7_000

    // MARK: - Position-fallback tunables

    /// How far the rider can move from the position-fallback tile's
    /// centre before the tile stops being drawn. The composite covers
    /// 3.7 km on a side at UK latitudes (more nearer the equator — it is a
    /// fixed 5x5 grid of 256 px z=15 tiles, so a degree of longitude buys
    /// more ground the lower the latitude), so 800 m keeps the rider well
    /// inside the painted area — never near the edge where a blank wedge
    /// could show.
    ///
    /// The re-bake is triggered earlier, at `positionFallbackRefreshRadius`,
    /// so a replacement is already on its way before this one expires.
    ///
    /// This is deliberately SMALLER than `nearestTile`'s miss guardrail
    /// (`maxTileCentreDistance`, 1.8 km). The two don't overlap in purpose: `nearestTile` decides
    /// "am I still on the baked ROUTE corridor?", this decides "does my
    /// one-off rescue tile still cover me?". A rider 1 km off-route misses
    /// the corridor (→ fallback path) yet stays inside a fresh position
    /// tile (→ still drawn) until they drift 800 m from where it was baked.
    nonisolated static let positionFallbackValidRadius: CLLocationDistance = 800

    /// Distance from the tile's centre at which we start baking the NEXT
    /// position-fallback tile, while the current one is still valid.
    ///
    /// Must be strictly smaller than `positionFallbackValidRadius`, and the
    /// gap between them is the whole point. Baking only once the tile stops
    /// covering the rider means the render path has already fallen through
    /// to the bare vector frame by the time the fetch starts: the rider
    /// watches an empty background for as long as the composite takes, then
    /// the map reappears. A tester on a free ride — where this tile is the
    /// ONLY source of map imagery, so the miss repeats every 800 m — saw
    /// exactly that, reporting the screen going "blank and back 10/20/30
    /// seconds later" with full cellular coverage the whole time.
    ///
    /// The gap is a DISTANCE but what it really buys is TIME for the bake,
    /// so size it against the worst plausible combination of both. The
    /// binding constraint is a slow bake, not a fast rider:
    ///
    ///     lead  speed      time    covers a bake of
    ///     400 m 130 km/h   11.1 s  ~9 s  (2 s throttle + 7 s fetch)
    ///     400 m 200 km/h    7.2 s  ~5 s  (2 s throttle + 3 s fetch)
    ///
    /// 130 km/h is about all a Guerrilla 450 has; 200 km/h is well past it
    /// and still leaves room for a 3 s composite. A composite is ~25 tile
    /// fetches, so several seconds is realistic on poor mobile data — which
    /// is exactly when this matters. An earlier revision used 300 m, which
    /// is only 5.4 s at 200 km/h — too tight once the throttle is paid.
    /// `ponytail: fixed distance, not speed-scaled — if a rider on
    /// genuinely bad data still sees the gap, derive the ring from current
    /// speed rather than widening this again.`
    ///
    /// Spending 400 m instead of 300 m is close to free: the composite is
    /// 3.7 km on a side at UK latitudes and ~6 km near the equator (it is a
    /// fixed pixel grid, so it covers more ground the closer to the equator
    /// you are), putting the edge 1.8-3 km from centre. At 400 m the rider
    /// is nowhere near it.
    static let positionFallbackRefreshRadius: CLLocationDistance = 400

    // MARK: - Stored state

    // MARK: - Rolling-window state
    //
    // Rolling-window architecture (mid-2026):
    //
    //   The old `prerender` paid the full bake cost upfront — for a
    //   300 km road trip that meant fetching ~600 tiles and waiting
    //   30 s before the rider could press "Go". Worse, if you decided
    //   to ride 10 km then turn back home, you'd have wasted ~80 % of
    //   that bake on tiles you'd never see.
    //
    //   The new architecture:
    //     1. Compute *all* anchors upfront (main + wings). Cheap —
    //        just lat/lon arithmetic, no I/O.
    //     2. Bake only an initial **fast-start window** near the route
    //        start: ~8 km of main anchors with their wing tiles.
    //        Typical: 12 main + 24 wing = ~36 composites = ~3-5 s
    //        on 4G, well under the rider's tolerance for "tap → go".
    //        Baked in two batches: the route row of the first
    //        `firstBatchMeters` first (published on its own, so the
    //        corridor under the rider arrives in about a second), then
    //        the rest of the window and the wings.
    //        (Mid-ride re-bakes — reroute, palette switch — use a 2 km
    //        window around the rider instead, see
    //        `MapViewSource.rerouteBakeAheadMeters`.)
    //     3. Expose `extend(near:)`. The navigator hooks this into
    //        every GPS fix (throttled in the caller — we don't enforce
    //        that here). It bakes any not-yet-baked anchors that fall
    //        within the lookahead window of the rider's current
    //        position. Wings are baked along with their main anchor.
    //     4. `nearestTile(to:)` only returns baked tiles. Unbaked
    //        anchors are invisible to the renderer — the vector-only
    //        fallback you already see for off-route territory just
    //        extends to "ahead of the rolling window".
    //
    //   Net effect: instant nav start, scale-free behaviour for any
    //   route length, and rebuilds (reroute mid-trip) are also fast
    //   because `extend()` is idempotent and disk cache survives
    //   the cache instance going away.

    /// One anchor in the allAnchors array. Identifies position
    /// along the polyline + which lateral row (0=main, -1=left wing,
    /// +1=right wing, …). Indexing is by row: all main anchors first (in
    /// route order), then the left wing row, then the right; within a row
    /// anchor i+1 neighbours anchor i in the geometry.
    private struct Anchor: Sendable {
        let coord: CLLocationCoordinate2D
        /// Distance from the polyline START along the route (meters).
        /// Used to pick the "front edge" of the rolling window quickly.
        let routeOffsetMeters: CLLocationDistance
        /// 0 = main anchor on the polyline, ±1 = lateral wing
        /// offsets. Drives the main-row preference (`tileRowKind`,
        /// `snapToMainAnchor`); bake order treats main and wings equally.
        let lateralRow: Int
    }

    /// Built tiles only — `nearestTile` walks this. Sparse w.r.t.
    /// `allAnchors` (only baked-so-far entries appear).
    private(set) var tiles: [RouteTile] = [] { didSet { generation &+= 1 } }
    /// Bumped on every change of `tiles` or the position tile (a batch can
    /// evict and add the same number): the render loop compares it to know
    /// whether the cache looks different. `MapViewSource.CacheKey`.
    private(set) var generation = 0
    /// Parallel-indexed array of `Anchor.lateralRow` for each entry of
    /// `tiles[]`. 0 = main row (on-route), ±1 = lateral wing. Used by
    /// `nearestTile(to:hintIndex:)` to prefer main-row tiles even when
    /// a wing tile is geometrically closer.
    private(set) var tileRowKind: [Int] = []
    /// Parallel-indexed `allAnchors` index of each entry of `tiles[]`.
    /// Stable for the life of the route (an anchor's place never changes),
    /// unlike the position in `tiles[]`, which every batch reshuffles —
    /// so it is what the `imageCache` key is made of (`imageKey`).
    fileprivate var tileAnchorIndex: [Int] = []

    /// A followed track (a saved route ridden as a free ride) instead of a
    /// navigation route (`init(following:)`): the corridor along every point
    /// of it, nothing baked up front; `extend(near:)` bakes the stretch ahead
    /// of the rider, like navigation does along its route, from wherever
    /// they join it (`riderOffset`).
    // ponytail: ahead means higher route offset: a track ridden against its
    // direction only gets the 500 m trail on the rider's side (the window
    // ahead is behind them; `bakeAnchors` evicts it), plus the rescue tile.
    let followedTrack: [CLLocationCoordinate2D]?
    var followsTrack: Bool { followedTrack != nil }

    /// How near a followed track the rider must be for its corridor to bake.
    static let trackSnapMeters: CLLocationDistance = 1_000

    /// All anchors for the current route. `allAnchors[i]` is unbaked
    /// unless `bakedTileByIndex[i]` is set. Used as the source of truth
    /// for `extend()` — we never re-derive anchors per fix, that'd
    /// be wasteful.
    private var allAnchors: [Anchor] = []

    /// Which indices into `allAnchors` have a successfully baked tile.
    /// `bakedTileByIndex[idx]` gives the actual `RouteTile`.
    private var bakedTileByIndex: [Int: RouteTile] = [:]

    /// Indices currently being baked. Prevents `extend()` from
    /// re-issuing fetches for tiles already in flight when two GPS
    /// fixes arrive close together.
    private var inFlight: Set<Int> = []

    /// When an anchor whose last bake missed tiles (or got none at all) may
    /// be baked again.
    private var retryAt: [Int: Date] = [:]
    /// Same for the position tile.
    private var positionRetryAt: Date?

    /// Pause before a composite with missing tiles is baked again: long
    /// enough not to ask a dead network all the time, short enough that the
    /// holes are gone soon after the signal is back.
    static let repairRetrySeconds: TimeInterval = 10

    /// `missing`: of the baked composite, nil = not baked.
    nonisolated static func needsBake(missing: Int?, retryAt: Date?, now: Date) -> Bool {
        guard missing != 0 else { return false }
        return retryAt.map { now >= $0 } ?? true
    }

    /// When the position tile may be baked again, nil = at once. A new one
    /// with holes is what the dash shows now, so it is asked for again with
    /// the next fix; a repair that didn't finish, or no tile at all, waits.
    /// `missing`: of the new composite, nil = not baked.
    nonisolated static func positionRetry(repairing: Bool, missing: Int?, now: Date) -> Date? {
        !repairing && missing != nil ? nil : now.addingTimeInterval(repairRetrySeconds)
    }

    /// Distance (along route) of the latest GPS fix snapped to the
    /// closest main anchor. We extend `[snapped - rollingTrailMeters,
    /// snapped + lookahead]` and the lateral wings of every main in that range.
    private var lastRiderRouteOffset: CLLocationDistance = 0 {
        didSet { window.move(to: lastRiderRouteOffset) }
    }
    /// Where the previous fix would have resumed the corridor (`riderOffset`).
    private var pendingResume: CLLocationDistance?

    /// What this cache still wants from the network, given where the rider
    /// is: a queued tile outside it is dropped (`OSMTileFetcher`).
    private let window: TileBakeWindow

    /// Every cache alive, the ones still baking and not installed anywhere
    /// included, so the end of a ride stops them too (`retireAll`).
    private static let live = NSHashTable<RouteTileCache>(options: [.weakMemory, .objectPointerPersonality])

    /// Replaced, or its ride ended: it fetches and bakes nothing more, and
    /// must not be installed.
    var isRetired: Bool { !window.isOpen }
    func retire() { window.close() }

    static func retireAll(except keep: [RouteTileCache?]) {
        for cache in live.allObjects where !keep.contains(where: { $0 === cache }) { cache.retire() }
    }

    // MARK: - Position-fallback state
    //
    // A SINGLE rescue tile, baked around the rider's raw GPS position
    // (NOT the route), used when the rider has left the baked route
    // corridor entirely — the case `nearestTile(to:)` returns nil for —
    // and, in the z=16 / z=13 position caches (`MapViewSource.positionCache`),
    // wherever the route has no tile of that layer.
    // Without it the renderer drops straight to `drawVectorOnlyFrame`
    // (bare polyline on a flat background); with it the rider keeps real
    // map context under them even while off-route.
    //
    // Kept deliberately OUT of `tiles[]` / `bakedTileByIndex` because it
    // has no `routeOffsetMeters` — it isn't on the polyline. Splicing it
    // into the route-ordered arrays would break the `nearestTile`
    // hint-index locality invariant and the anchor-index-keyed `imageCache`
    // (see `tileAnchorIndex`). One standalone slot avoids
    // all of that.

    /// The current position-fallback tile, or nil if none is baked yet
    /// (or the last bake failed / went fully offline).
    private(set) var positionFallbackTile: RouteTile? { didSet { generation &+= 1 } }

    /// Bitmap of `positionFallbackTile`, installed with it straight from
    /// the stitch (the tile carries no PNG). The standalone slot can't use
    /// the index-keyed `imageCache` (it has no array index).
    fileprivate var positionFallbackImage: UIImage?

    /// Guards against overlapping position-fallback bakes when several
    /// off-corridor frames render before the first bake finishes.
    private var positionFallbackInFlight = false

    fileprivate let imageCache = NSCache<NSNumber, UIImage>()
    private let log = Logger(subsystem: "eu.kolaczek.tripperdashpp", category: "RouteTileCache")

    /// The map palette this cache instance is bound to. One instance ==
    /// one style, for the whole life of the instance. Switching palette
    /// (manual toggle or Auto at dusk/dawn) creates a FRESH instance and
    /// discards this one — never reuse an instance across styles. Reasons:
    ///   * `composite()` fetches + disk-caches tiles for exactly this
    ///     style, so a mixed-style instance could stitch a half-light /
    ///     half-dark composite;
    ///   * `imageCache` is keyed by anchor index, not by style, so a
    ///     style swap inside one instance would serve wrong-palette
    ///     bitmaps (same failure shape as the reorder bug in Pitfall #2).
    let style: MapStyle

    /// OSM zoom level for THIS layer's composites. Defaults to the base
    /// z=15; the coarse overview layer uses a lower z (wider area per
    /// tile) and the fine layer a higher z (sharper close-in). Instance
    /// value shadows `Self.zoom` inside composite geometry.
    let zoom: Int

    /// Composite grid side for THIS layer (MUST be ODD — Pitfall 11).
    let gridSide: Int

    /// Fast-start + rolling bake-ahead window for THIS layer. The base
    /// layer bakes the full `initialBakeAheadMeters` (8 km) so the rider
    /// can press Go and ride. The coarse/fine sibling layers only need to
    /// cover the immediate surroundings for their zoom band, so they use
    /// a much shorter window to keep tile fetches + RAM down (each coarse
    /// z=13 tile already covers ~4× the span of a z=15 tile, and the
    /// fine z=16 layer is only shown from `MapViewSource.fineEdge` zoom up,
    /// standstill to ~65 km/h). Defaults to the base window.
    let bakeAheadMeters: CLLocationDistance

    /// Main-row anchor spacing for THIS layer. Base keeps `Self.stride`
    /// (700 m — widening it shows black corners at 0.77-0.8×). The coarse
    /// z=13 layer uses 1400 m: its 7×7 composite spans ~22 km, and the
    /// multi-heading harness (test_composite_coverage) shows 0 black
    /// frames at 1400 m but some at 2100 m.
    let anchorStride: CLLocationDistance

    /// Whether THIS layer bakes the ±`lateralOffset` wing rows. Only base
    /// needs them: they are what covers a rider 1.5-2 km off the route.
    /// Coarse and fine are drawn only near the route, and when a
    /// main-only layer has no covering tile `nearestTile` returns nil so
    /// the renderer falls back to base (which has the wings).
    let bakesLateralRows: Bool

    /// Composite bitmap side in px, DERIVED from this layer's gridSide so
    /// the two can never drift apart (Pitfall 11).
    var tilePixels: Int { gridSide * WebMercator.tilePixels }

    init(
        style: MapStyle,
        zoom: Int = RouteTileCache.zoom,
        gridSide: Int = RouteTileCache.gridSide,
        bakeAheadMeters: CLLocationDistance = RouteTileCache.initialBakeAheadMeters,
        anchorStride: CLLocationDistance = RouteTileCache.stride,
        bakesLateralRows: Bool = true,
        following track: [CLLocationCoordinate2D]? = nil
    ) {
        precondition(gridSide % 2 == 1, "gridSide must be ODD (Pitfall 11); got \(gridSide)")
        self.style = style
        self.zoom = zoom
        self.gridSide = gridSide
        self.bakeAheadMeters = bakeAheadMeters
        self.anchorStride = anchorStride
        self.bakesLateralRows = bakesLateralRows
        self.followedTrack = track
        self.window = TileBakeWindow(behind: Self.rollingTrailMeters,
                                     ahead: max(bakeAheadMeters, Self.rollingLookaheadMeters) + anchorStride)
        imageCache.countLimit = 8
        Self.live.add(self)
        if let track { allAnchors = computeAllAnchors(for: MKPolyline(coordinates: track, count: track.count)) }
    }

    // MARK: - Build

    /// Pre-fetch the **fast-start** window for `route` — enough tiles
    /// to start moving immediately, without waiting for a full-route
    /// bake. Subsequent `extend(near:)` calls top up the cache as
    /// the rider progresses.
    ///
    /// Two batches: the route row of the first `firstBatchMeters` (then
    /// `firstBatch` fires), then the rest of the window and the wing
    /// rows. `progress` fires `0…1` over that second batch only. The
    /// rolling extender keeps the buffer ahead of the rider from then on.
    func prerender(
        route: MKPolyline,
        firstBatch: (@MainActor () -> Void)? = nil,
        progress: @MainActor @escaping (Double) -> Void
    ) async {
        // Reset all rolling state for the new route.
        tiles.removeAll(keepingCapacity: true)
        tileRowKind.removeAll(keepingCapacity: true)
        tileAnchorIndex.removeAll(keepingCapacity: true)
        // Memo keys are indices into the OLD anchor list.
        imageCache.removeAllObjects()
        bakedTileByIndex.removeAll(keepingCapacity: true)
        inFlight.removeAll(keepingCapacity: true)
        retryAt.removeAll()
        allAnchors = computeAllAnchors(for: route)
        lastRiderRouteOffset = 0
        pendingResume = nil
        log.info("Route has \(self.allAnchors.count, privacy: .public) total anchors (main + wings); fast-start window = \(self.bakeAheadMeters, privacy: .public) m")
        progress(0)

        // Fast start: bake every anchor (main + wings) whose
        // routeOffset falls within [0, bakeAheadMeters].
        let initialIndices = anchorIndices(
            withinOffsetRange: 0...bakeAheadMeters
        )
        // Visible first: the route row of the first `firstBatchMeters` is
        // its own batch, so it is published (`bakeAnchors` rebuilds `tiles`
        // per batch) without waiting for the rest of the window and the
        // wing rows.
        let first = initialIndices.filter {
            allAnchors[$0].lateralRow == 0
                && allAnchors[$0].routeOffsetMeters <= Self.firstBatchMeters
        }
        await bakeAnchors(at: first, progress: nil)
        firstBatch?()
        // `extend` may have queued part of the rest meanwhile.
        let rest = initialIndices.filter { bakedTileByIndex[$0] == nil && !inFlight.contains($0) }
        await bakeAnchors(at: rest, progress: progress)
        progress(1)
    }

    /// Pre-fetch the fast-start window centred on `coord` (the rider's
    /// CURRENT position) rather than the route start. Used when a style
    /// switch (manual toggle or Auto at dusk/dawn) happens mid-ride: we
    /// need a fresh full bake of the new palette around where the rider
    /// actually is, not back at the origin they left an hour ago.
    ///
    /// Mirrors `prerender(route:firstBatch:progress:)` (in one batch) but picks the initial window
    /// by route-offset proximity to `coord`: `[snap - rollingTrailMeters,
    /// snap + bakeAheadMeters]`. Also used by the reroute re-bake and the
    /// fine/coarse sibling layers. The rolling `extend(near:)` then keeps
    /// the buffer ahead exactly as in the start-of-ride case.
    func prerender(
        route: MKPolyline,
        around coord: CLLocationCoordinate2D,
        progress: @MainActor @escaping (Double) -> Void
    ) async {
        // Reset all rolling state for the new route + style.
        tiles.removeAll(keepingCapacity: true)
        tileRowKind.removeAll(keepingCapacity: true)
        tileAnchorIndex.removeAll(keepingCapacity: true)
        // Memo keys are indices into the OLD anchor list.
        imageCache.removeAllObjects()
        bakedTileByIndex.removeAll(keepingCapacity: true)
        inFlight.removeAll(keepingCapacity: true)
        retryAt.removeAll()
        allAnchors = computeAllAnchors(for: route)
        progress(0)

        // Snap the rider to the nearest main anchor to get a route offset;
        // fall back to the route start if they're somehow off every main
        // anchor (shouldn't happen mid-ride, but keeps us safe).
        //
        // `allowJump: true` — this runs on a style re-bake, where
        // `allAnchors` was just recomputed for (possibly) a different
        // route. There is no meaningful continuity with the previous
        // `lastRiderRouteOffset`, so the continuity gate must not apply or
        // the rider could be locked out of every anchor on the new route.
        let snapped = snapToMainAnchor(coord: coord, allowJump: true) ?? 0
        lastRiderRouteOffset = snapped
        let backEdge = max(0, snapped - Self.rollingTrailMeters)
        let frontEdge = snapped + bakeAheadMeters
        log.info("Around-rider bake: \(self.style.tileCacheNamespace, privacy: .public), rider @ \(Int(snapped), privacy: .public) m, window \(Int(backEdge), privacy: .public)…\(Int(frontEdge), privacy: .public) m")

        let initialIndices = anchorIndices(withinOffsetRange: backEdge...frontEdge)
        await bakeAnchors(at: initialIndices, progress: progress)
        progress(1)
    }

    /// The rider's offset along the route or track, snapped to the closest
    /// **main** anchor (wings would give a misleading offset for someone
    /// briefly drifting); nil = bake nothing.
    private func riderOffset(near coord: CLLocationCoordinate2D) -> CLLocationDistance? {
        // Navigation: the continuity gate, so the map never teleports to a
        // far-away part of a self-intersecting route. When no anchor in reach
        // has the rider on its tile, but the rider is on another stretch of
        // the route, they got there unseen (no GPS in a long tunnel or on a
        // ferry, or a bake that took minutes): go on from there. Otherwise
        // they are off the route: a miss holds the last offset, and a real
        // excursion is the reroute's job (it re-bakes with `allowJump: true`).
        guard followsTrack else {
            if let near = snapToMainAnchor(coord: coord, maxDistance: Self.maxTileCentreDistance) {
                pendingResume = nil
                return near
            }
            let route = allAnchors.filter { $0.lateralRow == 0 }
                .map { (offset: $0.routeOffsetMeters, meters: PolylineMath.haversine(coord, $0.coord)) }
            let resumed = Self.resumeOffset(route, last: lastRiderRouteOffset, reach: anchorStride)
            // Two fixes in a row: one wild fix after a tunnel moves nothing.
            let first = pendingResume
            pendingResume = resumed
            if let resumed, let first, abs(resumed - first) <= 2 * anchorStride {
                pendingResume = nil
                log.info("Corridor goes on at \(Int(resumed), privacy: .public) m, was at \(Int(self.lastRiderRouteOffset), privacy: .public) m")
                return resumed
            }
            return snapToMainAnchor(coord: coord) ?? lastRiderRouteOffset
        }
        // A followed track, joined anywhere: gated first (an out-and-back or
        // a loop shares its road with itself, and the ungated nearest anchor
        // would flip between the passes, re-baking each), then a jump. Both
        // within `trackSnapMeters` of the rider: a fresh cache starts at
        // offset 0 (a 3 km gate held a loop's start while the rider rode its
        // end), and a rider 1-3 km off, between two stretches, flipped the
        // jump between them every fix. Farther off: nothing.
        return snapToMainAnchor(coord: coord, maxDistance: Self.trackSnapMeters)
            ?? snapToMainAnchor(coord: coord, allowJump: true, maxDistance: Self.trackSnapMeters)
    }

    /// Where along the route the corridor goes on for a rider the continuity
    /// gate lost: the nearest anchor of the FIRST stretch past `last` that
    /// comes within `reach` of them. Not the nearest anchor of all: an
    /// out-and-back passes the same spot twice, and GPS noise would pick the
    /// pass. With none ahead, the last stretch before `last` (the rider
    /// turned back, or an earlier jump was wrong). nil: not on the route.
    /// `route`: the main anchors in route order, `meters` from the rider.
    nonisolated static func resumeOffset(_ route: [(offset: CLLocationDistance, meters: CLLocationDistance)],
                                         last: CLLocationDistance,
                                         reach: CLLocationDistance) -> CLLocationDistance? {
        var best: (offset: CLLocationDistance, meters: CLLocationDistance)?
        var inStretch = false
        for anchor in route {
            guard anchor.meters < reach else {
                if let found = best, found.offset > last { break }
                inStretch = false
                continue
            }
            if inStretch, let found = best, found.meters <= anchor.meters { continue }
            best = anchor
            inStretch = true
        }
        return best?.offset
    }

    /// Top up the cache to cover `near` + `lookaheadMeters` along the
    /// route. Idempotent — anchors already baked or in flight are
    /// skipped. Safe to call from every GPS fix (`MapViewSource` throttles
    /// it to once per `tileExtendThrottle`, 2 s).
    ///
    /// No progress callback: this is background work, the rider
    /// is already navigating and the progress sheet is gone.
    func extend(
        near coord: CLLocationCoordinate2D,
        lookaheadMeters: CLLocationDistance = RouteTileCache.rollingLookaheadMeters
    ) async {
        guard !allAnchors.isEmpty else { return }

        // The window's back edge: the rider's offset along the route.
        guard let snappedOffset = riderOffset(near: coord) else { return }
        lastRiderRouteOffset = snappedOffset

        let frontEdge = snappedOffset + lookaheadMeters
        // Also keep a small backwards margin so a rider who briefly
        // stops or reverses keeps the tiles just behind them (eviction in
        // `bakeAnchors` only starts at `evictBehindMeters`).
        let backEdge = max(0, snappedOffset - Self.rollingTrailMeters)

        let candidateIndices = anchorIndices(withinOffsetRange: backEdge...frontEdge)
        // Not baked, or baked with tiles missing (a dead zone, a failed
        // fetch) and due for another try.
        let now = Date()
        let allMissing = candidateIndices.filter {
            !inFlight.contains($0) && Self.needsBake(
                missing: bakedTileByIndex[$0]?.missing.count, retryAt: retryAt[$0], now: now)
        }
        guard !allMissing.isEmpty else { return }

        // Cap how much a single extend() may queue.
        //
        // When this cap was added the stitch still ran on the main actor,
        // so a large batch was a long main-thread occupation (it now runs
        // off the main actor, see `composite`; the cap still keeps the
        // nearest tiles first in the fetch queue). Normally extend() finds a
        // handful of new anchors as the rider rolls forward, but after a
        // hard-snap — the since-removed motion interpolator jumping the
        // displayed position km back onto the GPS fix — the rider's route
        // offset moved by a large distance at once and the whole new window
        // was missing.
        //
        // Measured on the 2026-09-02 ride: snaps of 1769 m / 3275 m / 5313 m
        // were each followed within seconds by bake bursts of 130-180/min and
        // main-actor hops of 1.7-2.5 s, during which RTP throughput fell to
        // 0 fps. Windows above ~90 bakes/min showed a stall 43% of the time
        // versus 4% below it.
        //
        // The remainder is not dropped: extend() is called continuously
        // while navigating, so the next call picks up where this one stopped.
        // Spreading the work costs a little latency on tiles far ahead of the
        // rider and keeps the ones under them arriving on time.
        //
        // Nearest-first so the cap always spends its budget on the tiles the
        // rider is about to need, not on whatever the index order happens to
        // put first.
        let missing: [Int]
        if allMissing.count > Self.maxAnchorsPerExtend {
            missing = Array(
                allMissing.sorted { a, b in
                    abs(allAnchors[a].routeOffsetMeters - snappedOffset)
                        < abs(allAnchors[b].routeOffsetMeters - snappedOffset)
                }.prefix(Self.maxAnchorsPerExtend)
            )
        } else {
            missing = allMissing
        }

        log.debug("extend: rider @ \(Int(snappedOffset), privacy: .public) m, baking \(missing.count, privacy: .public) new anchors (window \(Int(backEdge), privacy: .public)…\(Int(frontEdge), privacy: .public) m)")
        await bakeAnchors(at: missing, progress: nil)
    }

    // MARK: - Bake helpers

    /// Bake `indices` into `allAnchors`, updating `tiles` /
    /// `bakedTileByIndex` as each completes. `progress` is fed with
    /// `0…1` of THIS batch when non-nil (passed on by `prerender`; the
    /// callers ignore it now, and `extend` leaves it nil).
    private func bakeAnchors(
        at indices: [Int],
        progress: (@MainActor (Double) -> Void)?
    ) async {
        guard !indices.isEmpty else {
            progress?(1)
            return
        }
        // Mark in-flight before we await so a concurrent extend()
        // call doesn't double up.
        for i in indices { inFlight.insert(i) }
        let total = indices.count
        var completed = 0
        // Sendable snapshots for the off-main children (no `self` in them).
        let z = zoom, g = gridSide, style = self.style, window = self.window

        await withTaskGroup(of: (Int, RouteTile?).self) { group in
            var nextSlot = 0
            // Prime the pool.
            for _ in 0..<min(Self.parallelism, total) {
                let i = indices[nextSlot]
                nextSlot += 1
                let center = allAnchors[i].coord
                let want = TileWant(window: window, offset: allAnchors[i].routeOffsetMeters, row: allAnchors[i].lateralRow)
                let missing = bakedTileByIndex[i]?.missing ?? []
                group.addTask {
                    let tile = await RouteTileCache.composite(center: center, zoom: z, gridSide: g, style: style, want: want, repairing: missing)?.tile
                    return (i, tile)
                }
            }
            for await (idx, tile) in group {
                inFlight.remove(idx)
                if let tile = tile {
                    bakedTileByIndex[idx] = tile
                }
                // Tiles missing, or no composite at all: again after a pause.
                let complete = bakedTileByIndex[idx]?.missing.isEmpty == true
                retryAt[idx] = complete ? nil : Date().addingTimeInterval(Self.repairRetrySeconds)
                completed += 1
                progress?(Double(completed) / Double(total))
                if nextSlot < total {
                    let i = indices[nextSlot]
                    nextSlot += 1
                    let center = allAnchors[i].coord
                    let want = TileWant(window: window, offset: allAnchors[i].routeOffsetMeters, row: allAnchors[i].lateralRow)
                    let missing = bakedTileByIndex[i]?.missing ?? []
                    // Yield before queueing the next composite so the main
                    // actor can service anything waiting behind us.
                    //
                    // The stitch itself now runs off the main actor (see the
                    // static `composite`), but installing each result and
                    // queueing the next still hop here; back-to-back hops
                    // were what starved the RTP metrics timer and the
                    // CoreLocation delivery hop on the 2026-09-02 ride
                    // (hops of 1.7-2.5 s, RTP at 0 fps during heavy bake
                    // windows, back when the stitch ran on main). Kept as
                    // cheap insurance.
                    await Task.yield()
                    group.addTask {
                        let tile = await RouteTileCache.composite(center: center, zoom: z, gridSide: g, style: style, want: want, repairing: missing)?.tile
                        return (i, tile)
                    }
                }
            }
        }
        // Rebuild `tiles` in route order from the baked set. We do this
        // once per batch (not per tile) because `nearestTile(hintIndex:)`
        // assumes `tiles[i+1]` is geometrically near `tiles[i]` — sparse
        // / append-order arrays would silently break the heading-up
        // composite path. Rebuilding is cheap (~100 entries, O(n)).
        //
        // Ordering: primary key = routeOffsetMeters, secondary =
        // lateralRow. That groups every position into a (main,
        // left, right) triplet block ordered along the route, which
        // gives `nearestTile`'s hint ± 4 window good
        // geometric locality.
        //
        // SIDE EFFECT: this reorders `tiles`, so any cached
        // `lastTileHintIndex` over in `MapViewSource` is stale after
        // a batch finishes. `nearestTile(hintIndex:)` falls back to
        // a full scan when the hint window has no tile close enough,
        // so correctness is preserved — the cost is one extra full
        // scan per batch, well under one frame.
        //
        // Evict first: composites more than `evictBehindMeters` behind the
        // rider (by route offset) are never drawn again on a forward ride,
        // and on a long ride they were the whole of the cache's growth
        // (each is a ~0.65-0.9 MB PNG). `tiles` / `tileRowKind` /
        // `tileAnchorIndex` are rebuilt from `bakedTileByIndex` just below,
        // so dropping the key here keeps all four consistent. Its decoded
        // image goes too; an evicted anchor that comes back into the
        // `extend` window (a U-turn) is simply baked again.
        let evictBefore = lastRiderRouteOffset - Self.evictBehindMeters
        // A followed track can be ridden against its direction, and a route's
        // corridor can go back after a jump ahead (`riderOffset`): then the
        // tiles left behind lie at HIGHER offsets (beyond the window ahead).
        let evictAfter = lastRiderRouteOffset + Self.rollingLookaheadMeters + Self.evictBehindMeters
        let evicted = bakedTileByIndex.keys.filter {
            let o = allAnchors[$0].routeOffsetMeters
            return o < evictBefore || o > evictAfter
        }
        for idx in evicted {
            guard let gone = bakedTileByIndex.removeValue(forKey: idx) else { continue }
            imageCache.removeObject(forKey: RouteTileSnapshot.imageKey(anchor: idx, tile: gone))
        }
        let sortedIdxs = bakedTileByIndex.keys.sorted { a, b in
            let aa = allAnchors[a]
            let bb = allAnchors[b]
            if aa.routeOffsetMeters != bb.routeOffsetMeters {
                return aa.routeOffsetMeters < bb.routeOffsetMeters
            }
            return aa.lateralRow < bb.lateralRow
        }
        tiles = sortedIdxs.map { bakedTileByIndex[$0]! }
        tileRowKind = sortedIdxs.map { allAnchors[$0].lateralRow }
        // The decoded-image memo is keyed by anchor index, not by position
        // in `tiles`, so this reorder leaves it valid — no purge, no
        // re-decode of the composite under the rider after every batch.
        // (A position key would hand back the picture of some other anchor
        // after the shuffle: right pixels, wrong place.)
        tileAnchorIndex = sortedIdxs
        let compositeBytes = tiles.reduce(0) { $0 + $1.jpeg.count }
        log.info("Baked batch: \(completed, privacy: .public) anchors, evicted \(evicted.count, privacy: .public), total tiles now = \(self.tiles.count, privacy: .public)/\(self.allAnchors.count, privacy: .public), \(compositeBytes / 1024, privacy: .public) KB")
    }

    /// Build the full anchor list for `route` — every main anchor
    /// along the polyline + every lateral wing anchor — without
    /// baking anything. Pure arithmetic, runs in microseconds.
    private func computeAllAnchors(for polyline: MKPolyline) -> [Anchor] {
        guard polyline.pointCount > 0 else { return [] }
        let mainCoords = anchorsAlongPolyline(polyline, stride: anchorStride)
        // Tag each main anchor with its routeOffset (distance along
        // the polyline from start). We need this to define the
        // rolling window — Euclidean distance to the rider doesn't
        // know which direction is "ahead".
        var mainOffsets: [CLLocationDistance] = []
        mainOffsets.reserveCapacity(mainCoords.count)
        var prev: CLLocationCoordinate2D? = nil
        var acc: CLLocationDistance = 0
        for c in mainCoords {
            if let p = prev {
                acc += PolylineMath.haversine(p, c)
            }
            mainOffsets.append(acc)
            prev = c
        }
        // Build wing rows with the same offsets as their main counterparts
        // (base layer only — see `bakesLateralRows`).
        let leftCoords = bakesLateralRows
            ? lateralAnchors(mainCoords, offsetMeters: -Self.lateralOffset) : []
        let rightCoords = bakesLateralRows
            ? lateralAnchors(mainCoords, offsetMeters: +Self.lateralOffset) : []
        var out: [Anchor] = []
        out.reserveCapacity(mainCoords.count * 3)
        for (i, c) in mainCoords.enumerated() {
            out.append(Anchor(coord: c, routeOffsetMeters: mainOffsets[i], lateralRow: 0))
        }
        for (i, c) in leftCoords.enumerated() {
            out.append(Anchor(coord: c, routeOffsetMeters: mainOffsets[i], lateralRow: -1))
        }
        for (i, c) in rightCoords.enumerated() {
            out.append(Anchor(coord: c, routeOffsetMeters: mainOffsets[i], lateralRow: +1))
        }
        return out
    }

    /// Filter `allAnchors` to those whose `routeOffsetMeters` falls
    /// within `range`. Used by both `prerender` (initial window) and
    /// `extend` (rolling window).
    private func anchorIndices(
        withinOffsetRange range: ClosedRange<CLLocationDistance>
    ) -> [Int] {
        var out: [Int] = []
        for (i, a) in allAnchors.enumerated() where range.contains(a.routeOffsetMeters) {
            out.append(i)
        }
        return out
    }

    /// Find the main-row anchor closest to `coord` and return its
    /// `routeOffsetMeters`. Used to snap the rider position to a
    /// well-defined "distance along route" value.
    ///
    /// Snap a GPS fix to the route offset of the nearest MAIN-row anchor.
    ///
    /// `allowJump` defaults to false, which constrains the search to
    /// anchors near `lastRiderRouteOffset` — see below. Pass true only
    /// when there is no continuity to preserve (first fix of a ride, or a
    /// fresh route after a reroute), where the rider genuinely can be
    /// anywhere along the new polyline.
    ///
    /// WHY THE CONSTRAINT (field report, 8/2026): the rider's position on
    /// the streamed map jumped several km ahead of where they actually
    /// were, while the dash's maneuver glyph kept navigating correctly.
    /// That split is the tell — the two consume different position logic:
    ///
    ///   * the glyph goes through `PolylineMath.nearestSegment(from:)`,
    ///     which carries a forward cursor (`lastSegmentIndex`) and so never
    ///     moves backwards. It is NOT bounded ahead, though: it takes the
    ///     nearest segment anywhere from the cursor to the route end, so
    ///     where the route passes near itself GPS noise can still make it
    ///     jump forward, and it can never come back (review item C3, not
    ///     fixed) — but it did not jump in the field report above;
    ///   * this function scanned EVERY anchor on the whole route, took the
    ///     global argmin and accepted anything within 3 km, with no
    ///     reference at all to where the rider was a moment ago.
    ///
    /// So anywhere the route passes near itself — a loop, a switchback, an
    /// out-and-back, or simply a parallel carriageway — the global argmin
    /// can pick an anchor kilometres away along the route while the glyph
    /// stays right. The 3 km tolerance made it worse: it is more than four
    /// anchor strides (700 m), so a large jump was well inside tolerance.
    ///
    /// The window is asymmetric on purpose: a rider moves forward along
    /// the route between fixes, so allow a generous forward reach but only
    /// a small backward one (GPS jitter, or genuinely turning around,
    /// which a reroute will handle properly).
    private func snapToMainAnchor(
        coord: CLLocationCoordinate2D,
        allowJump: Bool = false,
        maxDistance: CLLocationDistance = 3000
    ) -> CLLocationDistance? {
        var bestOffset: CLLocationDistance = 0
        var bestDist = CLLocationDistance.greatestFiniteMagnitude
        let lowerBound = lastRiderRouteOffset - Self.snapBackwardWindow
        let upperBound = lastRiderRouteOffset + Self.snapForwardWindow
        for a in allAnchors where a.lateralRow == 0 {
            if !allowJump {
                // Continuity gate: ignore anchors that are not plausibly
                // reachable from the last known route offset. This is what
                // stops a self-intersecting route teleporting the map.
                guard a.routeOffsetMeters >= lowerBound,
                      a.routeOffsetMeters <= upperBound else { continue }
            }
            let d = PolylineMath.haversine(coord, a.coord)
            if d < bestDist {
                bestDist = d
                bestOffset = a.routeOffsetMeters
            }
        }
        return bestDist < maxDistance ? bestOffset : nil
    }

    // MARK: - Position fallback (off-corridor rescue tile)

    /// The position-fallback radii are tuned for the base 5×5 z=15 tile at
    /// 50°N. A wider tile (7×7 z=13: 5.6× the ground) re-bakes that much
    /// less often; further north every tile spans less ground, so the
    /// refresh ring (pass `latitude`) shrinks with it and the next tile is
    /// baked before the rider nears the edge (never grows south: the tiles
    /// get bigger there).
    nonisolated static func positionRadiusScale(zoom: Int, gridSide: Int, latitude: Double = 50) -> Double {
        let span = Double(gridSide) / Double(Self.gridSide) * pow(2, Double(Self.zoom - zoom))
        return max(1, span) * min(1, cos(latitude * .pi / 180) / cos(50 * .pi / 180))
    }

    /// Ensure a position-fallback tile exists that covers `coord`, baking
    /// a fresh one around the rider's raw GPS position if the current
    /// slot is missing or the rider has drifted more than
    /// `positionFallbackRefreshRadius` from it.
    ///
    /// This is the ONLY producer of position-fallback tiles. The z=15
    /// rescue tile is baked only off the route corridor (bad turn +
    /// failed/slow reroute, a deliberate detour, free ride); the z=16 /
    /// z=13 ones around the rider (`MapFrame.positionLayerTile`) also
    /// on route, while the route has no tile of that layer there (after a
    /// reroute, while the layer bakes). A rider on a fully baked corridor
    /// fetches nothing extra.
    ///
    /// Idempotent + self-throttling: a valid, complete covering tile is a
    /// no-op (one with missing tiles is baked again, `positionRetry`),
    /// and an in-flight bake blocks a second concurrent one. BG-safe
    /// (reuses `composite`, pure URLSession + CGContext). Fire-and-forget
    /// from the caller — the freshly baked tile shows on the NEXT frame,
    /// and until then the render path keeps using vector-only, so there's
    /// never a blank wait.
    func ensurePositionFallback(near coord: CLLocationCoordinate2D) async {
        // Already covered AND not yet near the refresh ring → nothing to do.
        // Note this checks the REFRESH radius, not the validity radius: the
        // point is to have the next tile ready BEFORE the current one stops
        // covering the rider, so the render path never falls through to the
        // bare vector frame while a fetch is in flight.
        // One with missing tiles is repaired where it is, so it keeps its ring.
        var center = coord
        var missing: [TileXY] = []
        if let tile = positionFallbackTile,
           PolylineMath.haversine(coord, tile.center) <= Self.positionFallbackRefreshRadius
               * Self.positionRadiusScale(zoom: zoom, gridSide: gridSide, latitude: coord.latitude) {
            guard Self.needsBake(missing: tile.missing.count, retryAt: positionRetryAt, now: Date()) else { return }
            center = tile.center
            missing = tile.missing
        }
        // A bake is already running; it'll install a tile shortly. Don't
        // start a second one — the rider isn't moving 800 m in the ~1 s a
        // composite takes, so the in-flight bake will cover them.
        guard !positionFallbackInFlight else { return }
        positionFallbackInFlight = true
        defer { positionFallbackInFlight = false }
        log.info("Baking position-fallback tile (z=\(self.zoom, privacy: .public)) around rider")
        // No PNG: a position tile is never persisted, so its bitmap is kept
        // as decoded instead of encoded here and decoded again per frame.
        // Urgent: this tile is what the dash shows now; it goes ahead of
        // any corridor look-ahead queued for the network and the stitch.
        let baked = await Self.composite(center: center, zoom: zoom, gridSide: gridSide, style: style,
                                         want: TileWant(window: window), repairing: missing,
                                         png: false, urgent: true)
        positionRetryAt = Self.positionRetry(repairing: !missing.isEmpty, missing: baked?.tile.missing.count, now: Date())
        if let baked = baked {
            positionFallbackTile = baked.tile
            positionFallbackImage = UIImage(cgImage: baked.image.cgImage)
            log.info("Position-fallback tile installed (z=\(self.zoom, privacy: .public))")
        } else {
            // Fully offline / every tile missed / nothing new for a repair. Leave the slot as-is
            // (a stale-but-nearby tile still beats nothing; a nil slot
            // means the renderer stays on vector-only). Don't thrash.
            log.warning("Position-fallback bake produced no tile (offline?) — keeping previous slot")
        }
    }

    // MARK: - Anchor sampling

    /// Walk the polyline and emit anchor coordinates spaced
    /// approximately `stride` meters apart along the great-circle
    /// path. The first polyline vertex is always emitted, the last one
    /// unless it lies within 0.3 × `stride` of the previous anchor.
    private func anchorsAlongPolyline(
        _ polyline: MKPolyline,
        stride: CLLocationDistance
    ) -> [CLLocationCoordinate2D] {
        let n = polyline.pointCount
        guard n > 0 else { return [] }
        let pts = polyline.points()
        var out: [CLLocationCoordinate2D] = [pts[0].coordinate]

        var carry: CLLocationDistance = 0
        for i in 0..<(n - 1) {
            let a = pts[i].coordinate
            let b = pts[i + 1].coordinate
            let segLen = PolylineMath.haversine(a, b)
            var consumed = -carry
            while consumed + stride <= segLen {
                consumed += stride
                let t = consumed / segLen
                let lat = a.latitude + (b.latitude - a.latitude) * t
                let lon = a.longitude + (b.longitude - a.longitude) * t
                out.append(CLLocationCoordinate2D(latitude: lat, longitude: lon))
            }
            carry = segLen - consumed
        }
        let last = pts[n - 1].coordinate
        if let tail = out.last, PolylineMath.haversine(tail, last) > stride * 0.3 {
            out.append(last)
        }
        return out
    }

    /// Produce a parallel row of anchors offset perpendicular to the
    /// main polyline by `offsetMeters`. Flat-earth approximation —
    /// fine for offsets ≤ a few km. (Unchanged from the MapKit era.)
    private func lateralAnchors(
        _ anchors: [CLLocationCoordinate2D],
        offsetMeters: CLLocationDistance
    ) -> [CLLocationCoordinate2D] {
        guard anchors.count >= 2 else { return [] }
        let avgLat = anchors.map(\.latitude).reduce(0, +) / Double(anchors.count)
        let metersPerDegLat = 111_320.0
        let metersPerDegLon = 111_320.0 * cos(avgLat * .pi / 180)
        var out: [CLLocationCoordinate2D] = []
        out.reserveCapacity(anchors.count)
        for i in 0..<anchors.count {
            let prev = anchors[max(0, i - 1)]
            let next = anchors[min(anchors.count - 1, i + 1)]
            let dxMeters = (next.longitude - prev.longitude) * metersPerDegLon
            let dyMeters = (next.latitude  - prev.latitude)  * metersPerDegLat
            let len = sqrt(dxMeters * dxMeters + dyMeters * dyMeters)
            guard len > 0.0001 else {
                out.append(anchors[i])
                continue
            }
            let nxMeters =  dyMeters / len * offsetMeters
            let nyMeters = -dxMeters / len * offsetMeters
            let dLon = nxMeters / metersPerDegLon
            let dLat = nyMeters / metersPerDegLat
            out.append(CLLocationCoordinate2D(
                latitude:  anchors[i].latitude  + dLat,
                longitude: anchors[i].longitude + dLon
            ))
        }
        return out
    }

    // MARK: - Composite rendering

    /// Fetch + stitch an OSM tile composite centered on `center`.
    ///
    /// Algorithm:
    ///   1. Project `center` to fractional tile coords (z, fx, fy).
    ///   2. Pick the gridSide × gridSide block of integer tiles that
    ///      brackets the center, centred on the anchor's tile
    ///      (block top-left = floor(fx) - gridSide/2 etc.). gridSide is
    ///      ODD so this bracket is symmetric — `floor(fx) - 2 …
    ///      floor(fx) + 2` at gridSide=5 — and the painted region
    ///      reaches the same distance on every side of the centre.
    ///   3. Fetch every tile (disk cache first → HTTP fallback via
    ///      OSMTileFetcher). Missing tiles show the land fill — better
    ///      than a black hole over network drop.
    ///   4. Paint into a tilePixels × tilePixels CGContext at the
    ///      whole-pixel offset that puts `center` nearest the midpoint.
    ///   5. PNG-encode (route tiles) and wrap in a RouteTile, with the
    ///      bitmap alongside.
    ///
    /// Geometry is fully deterministic — no probe, no measure. The
    /// renderer in `MapViewSource` reads `pxPerDeg` and `centerPixel`
    /// from the returned tile and gets pixel-exact results.
    ///
    /// `repairing`: the tiles the composite there now is missing (empty = a
    /// new one). Only those are asked for first, and without one of them
    /// there is nothing to stitch: nil, like for a composite the rider has
    /// ridden past (`want`), and the old one stays.
    ///
    /// Runs OFF the main actor (`@concurrent`): the stitch (CGContext
    /// setup, ~25-49 PNG decodes and blits, the dark palette's vImage
    /// colour matrix, the PNG encode) used to hold the main actor for the
    /// whole bake, starving the RTP stream and the CoreLocation hop. Takes
    /// only Sendable values and touches no cache state — the caller
    /// (`bakeAnchors` / `ensurePositionFallback`, on the main actor)
    /// installs the returned tile. Everything it calls is nonisolated too:
    /// `WebMercator`, `MapStyle`, `TileColorTransform`, `DecodedTileCache`,
    /// and the `TileDiskCache` / `OSMTileFetcher` actors.
    @concurrent nonisolated private static func composite(
        center: CLLocationCoordinate2D,
        zoom z: Int,
        gridSide: Int,
        style: MapStyle,
        want: TileWant,
        repairing: [TileXY],
        png: Bool = true,
        urgent: Bool = false
    ) async -> (tile: RouteTile, image: CompositeImage)? {
        guard want.rank != nil else { return nil }
        if !repairing.isEmpty {
            let came = await withTaskGroup(of: Bool.self) { group in
                for t in repairing {
                    group.addTask { await RouteTileCache.tileData(style: style, z: z, x: t.x, y: t.y, want: want) != nil }
                }
                return await group.reduce(false) { $0 || $1 }
            }
            guard came else { return nil }
        }

        // Fractional tile coords for the center. `WebMercator.tile` is
        // NaN-hardened: a non-finite coordinate used to trap in the
        // `Int(floor(fx))` below, which is a hard process kill.
        let (fx, fy) = WebMercator.tile(for: center, zoom: z)

        // Top-left tile index of the gridSide × gridSide block.
        // We center the block on the anchor: the anchor's fractional
        // position lands somewhere inside the central tile(s).
        let half = gridSide / 2
        let tlx = Int(floor(fx)) - half
        let tly = Int(floor(fy)) - half

        // Fetch all gridSide² (25 at gridSide=5) tiles in parallel. Each call
        // hits TileDiskCache first then OSMTileFetcher; misses are
        // rare on a re-bake of familiar territory.
        let tilesData: [(tx: Int, ty: Int, data: Data?)] = await withTaskGroup(
            of: (Int, Int, Data?).self
        ) { group in
            for ty in 0..<gridSide {
                for tx in 0..<gridSide {
                    let absX = tlx + tx
                    let absY = tly + ty
                    group.addTask {
                        (tx, ty, await RouteTileCache.tileData(style: style, z: z, x: absX, y: absY, want: want))
                    }
                }
            }
            var collected: [(Int, Int, Data?)] = []
            collected.reserveCapacity(gridSide * gridSide)
            for await result in group {
                collected.append(result)
            }
            return collected
        }

        // Bail if we didn't get a single tile — composite would be
        // nothing but land fill, useless to the renderer. A repair must beat
        // what is there (the OS may have purged the disk cache since).
        let missing = tilesData.filter { $0.data == nil }.map { TileXY(x: tlx + $0.tx, y: tly + $0.ty) }
        guard missing.count < tilesData.count,
              repairing.isEmpty || missing.count < repairing.count else { return nil }

        // Only the CPU part is gated (see `CompositeGate`); the fetches
        // above never hold a slot. `stitch` is synchronous and cannot
        // throw, so the slot is always released.
        await CompositeGate.shared.acquire(urgent: urgent)
        let tile = stitch(
            center: center, zoom: z, gridSide: gridSide, style: style,
            tlx: tlx, tly: tly, fx: fx, fy: fy,
            tiles: tilesData, missing: missing, png: png
        )
        await CompositeGate.shared.release()
        return tile
    }

    /// Tile bytes from the disk cache, else the network (then cached). nil on
    /// any error (network, 429, no longer wanted): the composite draws with
    /// that tile's area land-filled — degraded UX is better than a black
    /// screen — and is repaired later.
    nonisolated private static func tileData(style: MapStyle, z: Int, x: Int, y: Int, want: TileWant) async -> Data? {
        if let cached = await TileDiskCache.shared.read(style: style, z: z, x: x, y: y) { return cached }
        guard let data = try? await OSMTileFetcher.shared.fetch(style: style, z: z, x: x, y: y, want: want) else { return nil }
        await TileDiskCache.shared.write(style: style, z: z, x: x, y: y, pngData: data)
        return data
    }

    /// CPU half of `composite`: paint the fetched tiles into one bitmap,
    /// lift the contrast (light) or recolour (dark), sharpen, PNG-encode
    /// (unless `png` is false).
    /// Synchronous; its only shared state is the thread-safe
    /// `DecodedTileCache`.
    nonisolated private static func stitch(
        center: CLLocationCoordinate2D,
        zoom z: Int,
        gridSide: Int,
        style: MapStyle,
        tlx: Int,
        tly: Int,
        fx: Double,
        fy: Double,
        tiles tilesData: [(tx: Int, ty: Int, data: Data?)],
        missing: [TileXY],
        png: Bool
    ) -> (tile: RouteTile, image: CompositeImage)? {
        let pxPerDegLon = WebMercator.pixelsPerDegreeLongitude(zoom: z)
        let pxPerDegLat = WebMercator.pixelsPerDegreeLatitude(latitude: center.latitude, zoom: z)
        // Same derivation as the instance `tilePixels` (Pitfall 11).
        let bitmapSize = gridSide * WebMercator.tilePixels

        // Pixel offset of the requested center inside the assembled
        // bitmap, if we drew tile (tlx, tly) at (0, 0):
        //   centerPxInBlock_x = (fx - tlx) * 256
        //   centerPxInBlock_y = (fy - tly) * 256
        // We want the center to land at the bitmap midpoint
        // (bitmapSize/2, bitmapSize/2), so the paint offset is (rounded,
        // below: the centre lands within half a pixel of it):
        //   paintOffsetX = bitmapSize/2 - centerPxInBlock_x
        // Same for Y. Tiles drawn at (paintOffsetX + tx*256, paintOffsetY + ty*256)
        // for tx, ty in 0..<gridSide.
        let centerPxInBlockX = (fx - Double(tlx)) * Double(WebMercator.tilePixels)
        let centerPxInBlockY = (fy - Double(tly)) * Double(WebMercator.tilePixels)
        // Rounded to whole pixels so every tile is copied, not resampled
        // (no half-pixel blur, no land fill bleeding through the seams);
        // `centerPixel` carries the sub-pixel remainder instead.
        let paintOffsetX = (Double(bitmapSize) / 2.0 - centerPxInBlockX).rounded()
        let paintOffsetY = (Double(bitmapSize) / 2.0 - centerPxInBlockY).rounded()

        // Assemble into one bitmap. Background light grey (matches
        // OSM Carto land color, so missing tiles blend in instead
        // of glaring as black holes).
        let cs = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: bitmapSize,
            height: bitmapSize,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: cs,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return nil
        }
        // Land base colour painted under missing-tile gaps so network
        // drop-outs blend with the visible tiles instead of glaring. This
        // is the OSM Carto land colour (#F2EFE9) for BOTH palettes because
        // it is a PRE-transform colour: for `.dark` the composite recolour
        // below inverts it along with the tiles, keeping the gaps matched
        // to the (inverted) tiles automatically.
        ctx.setFillColor(style.landFill)
        ctx.fill(CGRect(x: 0, y: 0, width: bitmapSize, height: bitmapSize))

        // CGContext default coordinate system is Y-up. We want bitmap-
        // natural Y-down (tile row 0 at the TOP). Flip once for the
        // whole composite, draw normally inside.
        ctx.saveGState()
        ctx.translateBy(x: 0, y: CGFloat(bitmapSize))
        ctx.scaleBy(x: 1, y: -1)
        // Whole-pixel offsets (above): a plain copy, no resampling.
        ctx.interpolationQuality = .none

        for entry in tilesData {
            guard let data = entry.data else { continue }
            // Decoded-tile cache first: neighbouring composites share
            // most of their source tiles, so most lookups are hits.
            let absX = tlx + entry.tx
            let absY = tly + entry.ty
            let cgImg: CGImage
            if let hit = DecodedTileCache.shared.image(z: z, x: absX, y: absY) {
                cgImg = hit
            } else {
                guard let decoded = DecodedTileCache.decode(data) else { continue }
                DecodedTileCache.shared.insert(decoded, z: z, x: absX, y: absY)
                cgImg = decoded
            }
            let x = paintOffsetX + Double(entry.tx * WebMercator.tilePixels)
            let y = paintOffsetY + Double(entry.ty * WebMercator.tilePixels)
            let tileRect = CGRect(
                x: x,
                y: y,
                width: CGFloat(WebMercator.tilePixels),
                height: CGFloat(WebMercator.tilePixels)
            )
            // The outer saveGState flipped the whole canvas to Y-down so
            // OUR vector math (paintOffsets, tile rect coords) is natural.
            // But CGContext.draw(image:in:) anchors the image's
            // BOTTOM-LEFT at rect.origin in user-space — which in this
            // flipped frame is the visual TOP-LEFT — so the image lands
            // upside-down. Add a per-call local flip around the tile
            // rect to render it right-side-up (mirror of `MapFrame`'s
            // `drawImageUIKit` helper).
            ctx.saveGState()
            ctx.translateBy(x: 0, y: tileRect.midY)
            ctx.scaleBy(x: 1, y: -1)
            ctx.translateBy(x: 0, y: -tileRect.midY)
            ctx.draw(cgImg, in: tileRect)
            ctx.restoreGState()
        }
        ctx.restoreGState()

        // Recolour the assembled composite for the dark palette. The tiles
        // and the land fill behind missing-tile gaps were both drawn in
        // OSM Carto's LIGHT colours; for `.dark` we now run the whole
        // bitmap through one CPU colour matrix (invert + 180° hue-rotate)
        // so the map reads as a legible dark palette while keeping OSM's
        // semantics (water blue, parks green). `.light` has no transform
        // and skips this entirely. Done HERE — after the tiles + land
        // fill. CPU-only (vImage) so it runs while the phone is locked.
        // See `TileColorTransform`. The light palette gets the contrast lift
        // instead (#257: white roads on near-white land wash out in the
        // dash's 4:2:0 H.264); before the invert it would brighten the dark
        // map 1.5× (glare at night).
        (style.colorTransform ?? TileColorTransform.contrast).applyInPlace(to: ctx)
        TileColorTransform.sharpenInPlace(ctx)

        guard let outImage = ctx.makeImage() else { return nil }
        let image = CompositeImage(outImage)
        let centerPixel = CGPoint(x: paintOffsetX + centerPxInBlockX, y: paintOffsetY + centerPxInBlockY)
        guard png else {
            return (RouteTile(center: center, jpeg: Data(),
                              pixelSize: CGSize(width: bitmapSize, height: bitmapSize),
                              centerPixel: centerPixel, pxPerDegLon: pxPerDegLon,
                              pxPerDegLat: pxPerDegLat, osmZoom: z, missing: missing), image)
        }

        // PNG encode (lossless; OSM Carto's palette compresses well — a
        // base composite measured ~0.65 MB). ImageIO rather than `UIImage.pngData()`: no UIKit
        // off the main actor.
        let pngBuffer = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(pngBuffer as CFMutableData, "public.png" as CFString, 1, nil) else {
            return nil
        }
        CGImageDestinationAddImage(dest, outImage, nil)
        guard CGImageDestinationFinalize(dest) else { return nil }

        return (RouteTile(
            center: center,
            jpeg: pngBuffer as Data,
            pixelSize: CGSize(width: bitmapSize, height: bitmapSize),
            // Where `center` landed: within half a pixel of the midpoint.
            centerPixel: centerPixel,
            pxPerDegLon: pxPerDegLon,
            pxPerDegLat: pxPerDegLat,
            osmZoom: z,
            missing: missing
        ), image)
    }
}
