//
//  MapStyle.swift
//  TripperDashPP
//
//  The single source of truth for a rendered map palette: where its
//  raster tiles come from, how (if at all) the assembled composite is
//  recoloured, and what colours the renderer paints in the "no tile"
//  gaps so a dark map doesn't glow with light-coloured voids.
//
//  `MapStyle` is the RESOLVED palette the tile pipeline actually fetches
//  and paints (`.light` / `.dark`). It is NOT the user's preference —
//  that's `MapStyleSettings.mode`, which can additionally be `.auto`
//  (sun elevation). `MapStyleResolver` turns a mode + GPS + time into
//  one of these concrete styles; `MapStyleSettings.look` picks the look.
//  Road and OpenTopoMap have their own tiles, the rest of this header is
//  about the others.
//
//  Why ONE provider (OSM Carto) + a runtime recolour, not two providers:
//  Light and Dark are the SAME raster cartography — plain OSM Carto. The
//  dark palette is produced by running the assembled light composite
//  through one CPU colour matrix (`TileColorTransform.darkInvert`,
//  invert + 180° hue-rotate) at composite time. This beats fetching a
//  second "dark" basemap on two fronts:
//
//    1. One tile on the wire and on disk serves BOTH palettes (the raw
//       OSM bytes are palette-independent; the recolour is a local
//       post-process). Half the network traffic, half the disk, and
//       gentler on OSM's tile policy.
//    2. The light and dark maps are guaranteed to be the same geometry,
//       so an Auto dusk/dawn switch is a pure recolour with zero chance
//       of the two palettes disagreeing about where a road is.
//
//  History: an earlier revision shipped CARTO Positron/Darkmatter as two
//  separate providers. Both palettes came out almost contrast-free and
//  unreadable on the dash, so we reverted to OSM Carto for Light and
//  synthesise Dark with the invert/hue matrix (June 2026). Swapping the
//  provider later (self-host, a different XYZ source) is still a one-line
//  change to `tileURLTemplate`.
//
//  Attribution: OSM Carto requires "© OpenStreetMap contributors". It is
//  shown in Settings → Map; a stamp baked into the composite corner never
//  reached the dash glass (the corner is far outside the visible circle).
//

import CoreGraphics
import Foundation

/// Settings → Map → Map style. Road (the default) is drawn on the phone from
/// vector tiles (`VectorMapPainter`), OpenTopoMap is another tile server, the
/// rest are the same OSM Carto tiles, recoloured on the phone.
nonisolated enum MapLook: String, Sendable, CaseIterable, Identifiable {
    case road
    case standard
    case highContrast
    case muted
    case openTopoMap

    var id: String { rawValue }

    /// Road when none was chosen, or one this version doesn't know.
    init(saved: String?) { self = saved.flatMap(MapLook.init(rawValue:)) ?? .road }

    /// Not the standard map's server: when it is down, the standard map
    /// stands in (`AppStatus.checkMapServer`).
    var hasOwnServer: Bool { self == .road || self == .openTopoMap }

    var label: String {
        switch self {
        case .standard:     return "Standard"
        case .highContrast: return "High contrast"
        case .muted:        return "Muted"
        case .openTopoMap:  return "OpenTopoMap"
        case .road:         return "Road"
        }
    }

    var note: String {
        switch self {
        case .standard:     return "The OpenStreetMap look, with houses and paths."
        case .highContrast: return "Roads stand out more. Brighter at night."
        case .muted:        return "Soft colours, so your route stands out."
        case .openTopoMap:  return "Hills and contour lines. Best outside towns."
        case .road:         return "Drawn for the dash: wide roads, names always upright."
        }
    }

    /// Picture in the asset catalog (`tools/map-style-previews.py`).
    var previewImage: String { "MapStyle-\(rawValue)" }
}

/// A concrete rendered map style: the palette (light / dark) of a `MapLook`.
/// The tile pipeline (fetcher, disk cache, composite) is parameterised on
/// this. Each one is bound to a provider URL, an optional composite-time
/// colour transform, and a set of palette-aware chrome colours.
nonisolated struct MapStyle: Hashable, Sendable {
    nonisolated enum Palette: Sendable { case light, dark }

    var palette: Palette
    var look: MapLook = .standard

    static let light = MapStyle(palette: .light)
    static let dark = MapStyle(palette: .dark)

    /// For the log.
    var name: String { "\(look.rawValue) \(palette)" }

    /// On-disk cache namespace: the FIRST directory component in
    /// `TileDiskCache` (`Caches/RouteTiles/<namespace>/<z>/<x>/<y>.png`)
    /// and the prefix of the `OSMTileFetcher` in-flight and
    /// `DecodedTileCache` keys.
    ///
    /// One per tile PROVIDER, not per style: the recolour happens later, on
    /// the assembled composite, so every OSM Carto style and both palettes
    /// share ONE fetch and ONE cached PNG per (z, x, y). MUST be stable and
    /// filesystem-safe.
    var tileCacheNamespace: String {
        switch look {
        case .openTopoMap: return "opentopomap"
        case .road:        return "shortbread"
        default:           return "osm"
        }
    }

    /// Zoom of the tile that holds what a z = `zoom` tile shows.
    func sourceZoom(for zoom: Int) -> Int {
        look == .road ? min(zoom, VectorMapPainter.maxSourceZoom) : zoom
    }

    /// Tile provider URL template. `{s}` (optional) is a subdomain shard,
    /// `{z}`/`{x}`/`{y}` the slippy-map address. Substituted in
    /// `OSMTileFetcher`. All are keyless.
    var tileURLTemplate: String {
        switch look {
        case .openTopoMap: return "https://{s}.tile.opentopomap.org/{z}/{x}/{y}.png"
        case .road:        return "https://vector.openstreetmap.org/shortbread_v1/{z}/{x}/{y}.mvt"
        default:           return "https://tile.openstreetmap.org/{z}/{x}/{y}.png"
        }
    }

    /// Shards for the `{s}` placeholder. OSM Carto has none.
    var subdomains: [String] { look == .openTopoMap ? ["a", "b", "c"] : [] }

    /// Recolour applied to the assembled composite bitmap after the tiles
    /// are drawn; nil = as served (OpenTopoMap by day has contrast enough).
    /// Runs on the CPU via Accelerate so it works while the phone is
    /// locked; see `TileColorTransform`.
    var colorTransform: TileColorTransform? {
        switch (look, palette) {
        case (.standard, .light):     return .contrast
        case (.standard, .dark):      return .darkInvert
        case (.highContrast, .light): return .highContrast
        case (.highContrast, .dark):  return .highContrastDark
        case (.muted, .light):        return .muted
        case (.muted, .dark):         return .mutedDark
        case (.openTopoMap, .light):  return nil
        case (.openTopoMap, .dark):   return .topoDark
        case (.road, _):              return nil   // drawn in its final colours
        }
    }

    // MARK: - Style-aware chrome colours
    //
    // Some "background / no-tile / void" colours are painted INTO the
    // composite (before the dark recolour) and some are painted by the
    // renderer OUTSIDE it (never recoloured). They are handled
    // differently:
    //
    //   * `landFill` is drawn into the composite BEFORE `colorTransform`,
    //     so it is in the LIGHT (raw-tile) palette for both styles — the
    //     dark recolour inverts it along with the tiles, keeping
    //     missing-tile gaps matched to the visible (inverted) tiles.
    //   * `voidColor` / `vectorBackground` are drawn by `MapViewSource`
    //     OUTSIDE the composite and are NOT recoloured, so they carry
    //     explicit per-palette values.
    //
    // The map content itself (tiles) and the user puck are legible on
    // both palettes and stay hard-coded at their draw sites.

    /// Land fill painted behind missing tiles INSIDE a composite bitmap,
    /// before any colour transform. For all but Road the OSM Carto land colour
    /// (~#F2EFE9) by day and at night: for Dark it is inverted by
    /// `colorTransform` to a near-black that matches the recoloured tiles,
    /// so network drop-outs blend in instead of glaring. Palette-
    /// independent precisely because it is a PRE-transform colour.
    var landFill: CGColor {
        if look == .road { return VectorMapPainter.land(palette) }
        // OSM Carto land / populated-area fill. The dark palette inverts
        // this to ~#120F09 via the composite recolour.
        return CGColor(red: 242.0/255, green: 239.0/255, blue: 233.0/255, alpha: 1.0)
    }

    /// Frame clear colour in `renderMapViewToPixelBuffer`, visible at the
    /// corners outside the rotated tile composite. Drawn OUTSIDE the
    /// composite so it is NOT recoloured — explicit per palette.
    /// Near-black both ways; dark style nudges it a touch cooler/darker.
    var voidColor: CGColor {
        switch palette {
        case .light: return CGColor(red: 0.10, green: 0.10, blue: 0.10, alpha: 1.0)
        case .dark:  return CGColor(red: 0.06, green: 0.06, blue: 0.07, alpha: 1.0)
        }
    }

    /// Background for the pre-navigation / off-corridor vector-only frame
    /// (`drawVectorOnlyFrame`). Drawn OUTSIDE the composite so it is NOT
    /// recoloured — explicit per palette. Light = pale OSM stone (matches
    /// the land fill's visible tone), dark = slate.
    var vectorBackground: CGColor {
        switch palette {
        case .light: return CGColor(red: 0.90, green: 0.90, blue: 0.89, alpha: 1.0)
        case .dark:  return CGColor(red: 0.10, green: 0.12, blue: 0.16, alpha: 1.0)
        }
    }

    /// Sky of the tilted (3D) map, RGB 0–255: overhead, then at the
    /// horizon. Day is a clear blue; night stays dark so it doesn't glare.
    var skyColors: (top: SIMD3<Double>, horizon: SIMD3<Double>) {
        switch palette {
        case .light: return (SIMD3(52, 120, 214), SIMD3(170, 205, 240))
        case .dark:  return (SIMD3(6, 10, 24), SIMD3(26, 38, 64))
        }
    }

    // MARK: - Route-line colours (stroked by MapViewSource outside the
    // tile composite, so never recoloured: these are the FINAL on-screen
    // colours per palette.)

    /// Fill colour of the navigation route polyline. Bright blue on both
    /// palettes — legible over light OSM stone and over the dark recolour.
    var routeLineColor: CGColor {
        switch palette {
        case .light: return CGColor(red: 0.0, green: 0.48, blue: 1.0, alpha: 0.90)
        case .dark:  return CGColor(red: 0.0, green: 0.62, blue: 1.0, alpha: 0.95)
        }
    }

    /// Fill of a FOLLOWED TRACK ("Follow track": a saved route drawn as-is,
    /// no routing). Purple, never the navigation blue, so the rider can't
    /// mistake it for road navigation; the Follow track button uses it too.
    var trackLineColor: CGColor {
        switch palette {
        case .light: return CGColor(red: 0.58, green: 0.20, blue: 0.92, alpha: 0.90)
        case .dark:  return CGColor(red: 0.78, green: 0.52, blue: 1.0, alpha: 0.95)
        }
    }

    /// Casing (outline) stroked UNDER the route line so the blue pops
    /// against busy map content. Thin dark line on Light, thin white line
    /// on Dark — the classic "map app" route casing convention, flipped
    /// for night legibility (rider feedback 2026-08).
    var routeCasingColor: CGColor {
        switch palette {
        case .light: return CGColor(red: 0.0, green: 0.0, blue: 0.0, alpha: 0.55)
        case .dark:  return CGColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 0.70)
        }
    }

    /// Fill of the via-stop pin on the route line: red, so it never melts
    /// into the blue route it stands on.
    var waypointDotColor: CGColor { CGColor(red: 0.90, green: 0.22, blue: 0.27, alpha: 1) }

    /// Ring round the via-stop pin: white on Light, black on Dark.
    var waypointRingColor: CGColor {
        switch palette {
        case .light: return CGColor(red: 1, green: 1, blue: 1, alpha: 1)
        case .dark:  return CGColor(red: 0, green: 0, blue: 0, alpha: 1)
        }
    }

    /// Colour of the TRAVELLED breadcrumb — the stretch the rider has
    /// already ridden — drawn over the blue active route (under the blue
    /// route-ahead) so covered road reads as "done". A desaturated grey, distinct from the (bluer)
    /// alternative-line grey and clearly recessive vs the blue ahead.
    /// Slightly lighter on Dark for legibility over the recolour.
    var traveledLineColor: CGColor {
        switch palette {
        case .light: return CGColor(red: 0.55, green: 0.55, blue: 0.57, alpha: 0.85)
        case .dark:  return CGColor(red: 0.50, green: 0.52, blue: 0.55, alpha: 0.85)
        }
    }

    /// Colour of an ALTERNATIVE (not-currently-navigated) route line,
    /// drawn thin + grey so it's visibly secondary to the blue active
    /// route. Slightly lighter on Dark for legibility over the recolour.
    var alternativeLineColor: CGColor {
        switch palette {
        case .light: return CGColor(red: 0.45, green: 0.47, blue: 0.50, alpha: 0.85)
        case .dark:  return CGColor(red: 0.62, green: 0.65, blue: 0.70, alpha: 0.85)
        }
    }

    /// Backing colour of the ETA-delta bubble pinned to an alternative
    /// route ("+5 min" / "similar"). Dark pill on Light, light pill on
    /// Dark.
    var alternativeBubbleFill: CGColor {
        switch palette {
        case .light: return CGColor(red: 0.16, green: 0.17, blue: 0.19, alpha: 0.88)
        case .dark:  return CGColor(red: 0.92, green: 0.93, blue: 0.95, alpha: 0.90)
        }
    }

    /// Ink of the ETA-delta bubble text — inverse of its fill.
    var alternativeBubbleInk: CGColor {
        switch palette {
        case .light: return CGColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 1.0)
        case .dark:  return CGColor(red: 0.10, green: 0.11, blue: 0.13, alpha: 1.0)
        }
    }
}
