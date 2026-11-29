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
//  one of these concrete styles.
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
//  Attribution: OSM Carto requires "© OpenStreetMap contributors".
//  `RouteTileCache.drawAttribution` bakes `style.attribution` into the
//  composite corner (AFTER the recolour, so its ink is in final palette)
//  so it survives heading-up rotation.
//

import CoreGraphics
import Foundation

/// A concrete rendered map palette. The tile pipeline (fetcher, disk
/// cache, composite) is parameterised on this. Each case is bound to a
/// provider URL, an optional composite-time colour transform, and a set
/// of style-aware chrome colours.
nonisolated enum MapStyle: String, Codable, Sendable, CaseIterable, Identifiable {
    case light
    case dark

    var id: String { rawValue }

    /// On-disk cache namespace — the FIRST directory component in
    /// `TileDiskCache` (`Caches/RouteTiles/<namespace>/<z>/<x>/<y>.png`)
    /// and the prefix of `OSMTileFetcher`'s in-flight dedupe key.
    ///
    /// Both palettes return the SAME namespace (`"osm"`) on purpose: they
    /// fetch the identical raw OSM tile and the dark recolour happens
    /// later, on the assembled composite, not on the cached tile. Sharing
    /// the namespace means a light and a dark request for the same
    /// (z, x, y) collapse onto ONE fetch and ONE cached PNG — the whole
    /// efficiency win of the runtime-recolour approach. MUST be stable
    /// and filesystem-safe. Change it only when the underlying tile
    /// PROVIDER changes (so stale tiles from the old provider don't get
    /// read as the new one).
    var tileCacheNamespace: String { "ofm-bright" }

    /// Tile provider URL template. `{s}` (optional) is a subdomain shard,
    /// `{z}`/`{x}`/`{y}` the slippy-map address. Substituted in
    /// `OSMTileFetcher`. Both palettes use the SAME source — OSM Carto —
    /// because Dark is synthesised from it (see `colorTransform`), not
    /// fetched separately.
    var tileURLTemplate: String {
        // OpenFreeMap "Bright" (OSM Bright on OpenMapTiles), rendered to
        // 256 px raster tiles by tileserver-gl behind nginx with a 30-day
        // cache. Same URL for both palettes: the bytes are
        // palette-independent.
        // ponytail: test host on our own server for the ride test; a real
        // release needs a production tile host (or a raster provider).
        return "https://hermes.kolaczek.cz/tiles/bright/{z}/{x}/{y}.png"
    }

    /// Subdomain shards for the `{s}` placeholder. OSM Carto's canonical
    /// endpoint has no shard hostnames, so this is empty for both styles
    /// and the fetcher leaves `{s}` unsubstituted (there is none in the
    /// template).
    var subdomains: [String] {
        switch self {
        case .light: return []
        case .dark:  return []
        }
    }

    /// Optional recolour applied to the assembled composite bitmap after
    /// the tiles are drawn and before attribution. `nil` for Light (the
    /// raw OSM tiles ARE the light palette — no work). `.darkInvert` for
    /// Dark (invert + 180° hue-rotate, so the light map becomes a legible
    /// dark one without flipping hues — water stays blue, parks green).
    /// Runs on the CPU via Accelerate so it works while the phone is
    /// locked; see `TileColorTransform`.
    var colorTransform: TileColorTransform? {
        switch self {
        case .light: return nil
        case .dark:  return .darkInvert
        }
    }

    /// Attribution string baked into the composite corner. OSM Carto is
    /// OSM-derived and requires crediting OpenStreetMap. (No CARTO credit
    /// anymore — we no longer use CARTO basemaps.)
    var attribution: String {
        switch self {
        case .light: return "OpenFreeMap © OpenMapTiles © OpenStreetMap"
        case .dark:  return "OpenFreeMap © OpenMapTiles © OpenStreetMap"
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
    //   * `attribution*` ink/pill are drawn into the composite AFTER the
    //     recolour, so they are in the FINAL palette (dark ink on the
    //     light map, light ink on the dark map).
    //
    // The map content itself (tiles), the route polyline, and the user
    // puck are legible on both palettes and stay hard-coded at their draw
    // sites.

    /// Land fill painted behind missing tiles INSIDE a composite bitmap,
    /// before any colour transform. Always the OSM Carto land colour
    /// (~#F2EFE9) regardless of style: for Dark it is inverted by
    /// `colorTransform` to a near-black that matches the recoloured tiles,
    /// so network drop-outs blend in instead of glaring. Palette-
    /// independent precisely because it is a PRE-transform colour.
    var landFill: CGColor {
        // OSM Bright background (#F8F4F0). The dark palette inverts it
        // via the composite recolour.
        return CGColor(red: 248.0/255, green: 244.0/255, blue: 240.0/255, alpha: 1.0)
    }

    /// Frame clear colour in `renderMapViewToPixelBuffer`, visible at the
    /// corners outside the rotated tile composite. Drawn OUTSIDE the
    /// composite so it is NOT recoloured — explicit per palette.
    /// Near-black both ways; dark style nudges it a touch cooler/darker.
    var voidColor: CGColor {
        switch self {
        case .light: return CGColor(red: 0.10, green: 0.10, blue: 0.10, alpha: 1.0)
        case .dark:  return CGColor(red: 0.06, green: 0.06, blue: 0.07, alpha: 1.0)
        }
    }

    /// Background for the pre-navigation / off-corridor vector-only frame
    /// (`drawVectorOnlyFrame`). Drawn OUTSIDE the composite so it is NOT
    /// recoloured — explicit per palette. Light = pale OSM stone (matches
    /// the land fill's visible tone), dark = slate.
    var vectorBackground: CGColor {
        switch self {
        case .light: return CGColor(red: 0.90, green: 0.90, blue: 0.89, alpha: 1.0)
        case .dark:  return CGColor(red: 0.10, green: 0.12, blue: 0.16, alpha: 1.0)
        }
    }

    /// Sky of the tilted (3D) map, RGB 0–255: overhead, then at the
    /// horizon. Day is a clear blue; night stays dark so it doesn't glare.
    var skyColors: (top: SIMD3<Double>, horizon: SIMD3<Double>) {
        switch self {
        case .light: return (SIMD3(52, 120, 214), SIMD3(170, 205, 240))
        case .dark:  return (SIMD3(6, 10, 24), SIMD3(26, 38, 64))
        }
    }

    /// Ink colour for the baked-in attribution text. Drawn AFTER the
    /// composite recolour, so it is in the FINAL palette: dark ink over
    /// the light map, light ink over the dark map.
    var attributionInk: CGColor {
        switch self {
        case .light: return CGColor(red: 0.0, green: 0.0, blue: 0.0, alpha: 0.75)
        case .dark:  return CGColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 0.70)
        }
    }

    /// Backing colour for the attribution pill behind the text — inverse
    /// of the ink so the text always has contrast over busy map content.
    /// Also drawn AFTER the recolour (final palette).
    var attributionPill: CGColor {
        switch self {
        case .light: return CGColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 0.70)
        case .dark:  return CGColor(red: 0.0, green: 0.0, blue: 0.0, alpha: 0.55)
        }
    }

    // MARK: - Route-line colours (stroked by MapViewSource outside the
    // tile composite, so never recoloured: these are the FINAL on-screen
    // colours per palette.)

    /// Fill colour of the navigation route polyline. Bright blue on both
    /// palettes — legible over light OSM stone and over the dark recolour.
    var routeLineColor: CGColor {
        switch self {
        case .light: return CGColor(red: 0.0, green: 0.48, blue: 1.0, alpha: 0.90)
        case .dark:  return CGColor(red: 0.0, green: 0.62, blue: 1.0, alpha: 0.95)
        }
    }

    /// Casing (outline) stroked UNDER the route line so the blue pops
    /// against busy map content. Thin dark line on Light, thin white line
    /// on Dark — the classic "map app" route casing convention, flipped
    /// for night legibility (rider feedback 2026-08).
    var routeCasingColor: CGColor {
        switch self {
        case .light: return CGColor(red: 0.0, green: 0.0, blue: 0.0, alpha: 0.55)
        case .dark:  return CGColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 0.70)
        }
    }

    /// Fill of the intermediate-waypoint pin drawn on the route line.
    /// Same blue as the route; a white outline is drawn around it
    /// (`drawWaypointPin`) so it reads as a distinct marker.
    var waypointDotColor: CGColor { routeLineColor }

    /// Colour of the TRAVELLED breadcrumb — the stretch the rider has
    /// already ridden — drawn over the blue active route (under the blue
    /// route-ahead) so covered road reads as "done". A desaturated grey, distinct from the (bluer)
    /// alternative-line grey and clearly recessive vs the blue ahead.
    /// Slightly lighter on Dark for legibility over the recolour.
    var traveledLineColor: CGColor {
        switch self {
        case .light: return CGColor(red: 0.55, green: 0.55, blue: 0.57, alpha: 0.85)
        case .dark:  return CGColor(red: 0.50, green: 0.52, blue: 0.55, alpha: 0.85)
        }
    }

    /// Colour of an ALTERNATIVE (not-currently-navigated) route line,
    /// drawn thin + grey so it's visibly secondary to the blue active
    /// route. Slightly lighter on Dark for legibility over the recolour.
    var alternativeLineColor: CGColor {
        switch self {
        case .light: return CGColor(red: 0.45, green: 0.47, blue: 0.50, alpha: 0.85)
        case .dark:  return CGColor(red: 0.62, green: 0.65, blue: 0.70, alpha: 0.85)
        }
    }

    /// Backing colour of the ETA-delta bubble pinned to an alternative
    /// route ("+5 min" / "similar"). Dark pill on Light, light pill on
    /// Dark, mirroring the attribution treatment.
    var alternativeBubbleFill: CGColor {
        switch self {
        case .light: return CGColor(red: 0.16, green: 0.17, blue: 0.19, alpha: 0.88)
        case .dark:  return CGColor(red: 0.92, green: 0.93, blue: 0.95, alpha: 0.90)
        }
    }

    /// Ink of the ETA-delta bubble text — inverse of its fill.
    var alternativeBubbleInk: CGColor {
        switch self {
        case .light: return CGColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 1.0)
        case .dark:  return CGColor(red: 0.10, green: 0.11, blue: 0.13, alpha: 1.0)
        }
    }
}
