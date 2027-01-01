//
//  MapViewSource.swift
//  TripperDashPP
//
//  Phase 8d — Pre-rendered route tile cache as the BG frame source.
//
//  History:
//  --------
//  Phase 8b: live MKMapView.layer.render(in:) every frame. FAILS in BG —
//            MapKit's Metal renderer is paused once the app is no longer
//            .active, so layer.render returns black pixels.
//
//  Phase 8c: MKMapSnapshotter on a 1 Hz cache + dot overlay. FAILS in
//            BG — the snapshotter completion handler is silently
//            suspended on the lock screen too. Confirmed by telemetry.
//
//  Phase 8d (THIS): pre-render tiles ahead of the rider (OSM raster
//            stitches via URLSession, BG-safe — see RouteTileCache),
//            keep them PNG-encoded in memory, then
//            in BG do CPU-only CGContext composition: crop a tile around
//            the current fix, rotate to heading-up, draw the polyline,
//            draw the user dot. CGContext is BG-safe.
//
//  Output:
//  -------
//  526×300 BGRA pixel buffer at 4 fps emitted to the encoder. The
//  background CoreLocation wakelock keeps the encoder pipeline
//  + Swift Concurrency executor alive on lock screen; the tile cache
//  supplies the visual content. (PiP was the old keep-alive; removed in
//  Phase 8d — the tile + CGContext path is BG-safe without it.)

import CoreLocation
import CoreMedia
import CoreText
import CoreVideo
import MapKit
import OSLog
import QuartzCore
import UIKit

@MainActor
final class MapViewSource: NSObject, FrameSource {

    // MARK: - FrameSource contract

    let frameSize = CGSize(width: 526, height: 300)
    let targetFps = 4

    // MARK: - State

    private weak var locationService: LocationService?
    private weak var activeNavigator: ActiveNavigator?
    private let log = Logger(subsystem: "eu.kolaczek.tripperdashpp", category: "MapViewSource")

    private var locationToken: UUID?
    private var fixSubscription: LocationSubscription?
    private var headingSubscription: LocationSubscription?
    /// The latest real GPS fix. Heading target, speed limit, zoom and the
    /// route-tile bakes read this. The frame (`MapFrame.lastFix`) gets
    /// `shownFix`, so tile choice and the position-tile bakes it asks for
    /// follow the drawn position, at most `RiderGlide.maxGlideMeters` away.
    private var lastFix: Fix?
    /// Display-only rider position: `lastFix` reached by a short glide from
    /// where the marker was, so the map moves every frame instead of once a
    /// second. Recomputed each tick from `glide`.
    private var shownFix: Fix?
    private var glide = RiderGlide()
    /// The real fix before `lastFix`: the breadcrumb can still end on it
    /// for up to a second after `lastFix` moved on (`makeFrame`).
    private var previousFix: Fix?
    /// `lastHeading` was seeded from the first GPS course (no compass), so
    /// the map doesn't spin from north at startup (`recomputeHeading`).
    private var headingSeeded = false

    /// Effective heading used to rotate the rendered frame (degrees,
    /// CW from north). While moving it follows `RiderGlide`; otherwise it is
    /// lerped per tick toward `targetHeading` (`updateHeading`).
    ///
    /// Field-test 2026-06-21 confirmed: on a motorcycle the magnetic
    /// compass is unusable — frame vibrations, the steel skeleton, the
    /// ignition coil and bar-end LEDs all skew `CLHeading.trueHeading`
    /// by tens of degrees, and the dash sometimes rotates backwards
    /// when the rider is moving forward. The robust signal is
    /// `CLLocation.course` (true GPS course over ground) — but that's
    /// `-1` when stationary, so we fall back to the compass at low
    /// speed.
    private var lastHeading: CLLocationDirection = 0

    /// Smoothed target for `lastHeading`. Computed in `recomputeHeading()`
    /// from the latest fix + compass; the render tick lerps toward it.
    private var targetHeading: CLLocationDirection = 0

    /// Last raw compass reading (kept around so we can fall back to it
    /// when the bike stops at a light).
    private var lastCompassHeading: CLLocationDirection = 0
    private var lastCompassValid: Bool = false

    private let queue = DispatchQueue(label: "TripperDashPP.MapViewSource", qos: .userInitiated)
    /// Buffers the frames rendered on `queue` reuse; touched only there.
    private let renderScratch = RenderScratch()
    /// Bumped by `start` / `stop`: a frame still rendering then is dropped.
    private var streamGeneration = 0
    private var renderTask: Task<Void, Never>?
    private var frameIndex: UInt64 = 0
    /// Consecutive ticks that produced no frame (stall diagnostics).
    private var framesMissed = 0
    private var onFrame: ((CVPixelBuffer, CMTime) -> Void)?

    // MARK: - Fixed frame cadence
    //
    // The render Task ticks at `targetFps` (4 Hz) and emits EVERY tick —
    // VideoToolbox encode → RTP send run 4×/s, including at a standstill.
    // An earlier adaptive scheme (drop to 1 Hz + skip identical frames when
    // parked) was removed on rider request: the dropped CADENCE occasionally
    // read as a frozen picture. That is not what happens now: the cadence is
    // fixed, and only the CGContext composite is skipped when nothing a
    // frame shows has changed (the last buffer is encoded again; see "Frame
    // reuse"). A fixed 4 fps (the stock app's rate) looks consistently live.

    /// Stream start on the same monotonic clock — PTS base so RTP 90 kHz
    /// timestamps stay real-time-correct.
    private var streamStartMediaTime: CFTimeInterval = 0

    private var pixelBufferPool: CVPixelBufferPool?
    private var routePolylineCoords: [CLLocationCoordinate2D] = []

    /// The multi-stop route geometry still ahead (the selected option of
    /// every leg from the current one on, concatenated) drawn as the blue
    /// line on the dash. Set at navigation start and refreshed on reroute
    /// and leg advance so the rider sees the rest of the trip, not just the
    /// polyline up to the next waypoint. When
    /// non-empty this is what the route-line draw uses; when empty the
    /// draw falls back to `routePolylineCoords` (the active leg only), so
    /// single-destination / legacy paths keep working unchanged.
    private var fullRouteCoords: [CLLocationCoordinate2D] = []

    /// Intermediate waypoint coordinates (via-stops between origin and
    /// final destination) rendered as upright red numbered pins on the route line.
    /// Origin and final destination are intentionally excluded — the puck
    /// marks the origin and the destination gets the chequered flag
    /// (`drawTrackMarks`).
    private var waypointDots: [CLLocationCoordinate2D] = []
    /// The plan's stop number of `waypointDots[0]` (stops already passed
    /// are dropped from the dots, the numbers stay the plan's).
    private var waypointFirstNumber = 1

    /// Follow track: the route line is a saved track drawn as-is (track
    /// colour, flag at its end), and while the rider is off it a dashed line
    /// runs to its nearest point with the distance (`label`) on it.
    private var followingTrack = false
    private var trackBackLine: (target: CLLocationCoordinate2D, label: String)?

    /// Thinned GPS breadcrumb of where the rider has ACTUALLY ridden, pushed
    /// in by the nav pump from `ActiveNavigator.traveledCoordinates`. Drawn
    /// in `MapStyle.traveledLineColor` over the full blue route (under
    /// `routeAheadCoords`) so the covered stretch reads as "done" while the
    /// road ahead stays blue. Empty on a fresh ride / when not navigating. On
    /// an out-and-back over the same road the blue route still occupies that
    /// segment, so painting this first and blue second lets the blue win the
    /// overlap (rider feedback, 8/2026).
    private var traveledCoords: [CLLocationCoordinate2D] = []

    /// Route still ahead of the rider (trimmed to current segment onward).
    /// Painted blue OVER the travelled line so an out-and-back's upcoming
    /// retrace of an already-ridden segment reads blue, not "done". Empty when
    /// not navigating.
    private var routeAheadCoords: [CLLocationCoordinate2D] = []

    /// Alternative routes for the CURRENT leg, drawn thin with an
    /// ETA-delta bubble ("+5 min" / "similar"). The rider physically
    /// turning onto one of these makes ActiveNavigator swap to it (see
    /// `ActiveNavigator.maybeSwitchToAlternative`). Empty when there are no alternatives or
    /// the setting is off. NOT the same as `fullRouteCoords` (the active
    /// route) — these are the roads NOT currently being navigated.
    fileprivate var alternativeRoutes: [AlternativeRouteRender] = []

    /// Latest active-nav overlay state pushed in by ActiveNavLoop.
    /// `nil` while not navigating → no route turn arrow, no sunset pill.
    fileprivate var navOverlayState: MapViewSource.NavOverlayState?

    /// Latest ride-progress state pushed in by the nav pump. `nil` while
    /// not navigating or when the feature is off → drawProgressBar
    /// short-circuits (no bar drawn).
    fileprivate var rideProgress: MapViewSource.RideProgress?

    /// Latest ride-relevant weather alert, pushed in by the nav pump from
    /// `WeatherAlertService`. `nil` → no pill drawn (clear weather, the
    /// common case). Rendered bottom-right so it never overlaps the route
    /// or the centred puck. See the "Ride-alerts overlay" extension below.
    var weatherAlert: WeatherAlert?

    /// Latest centred dash notice ("You've arrived", warnings, etc.) with the
    /// wall-clock instant it expires. `nil` → nothing drawn. Set via
    /// `showNotice(_:)`; the draw path clears it once `Date.now` passes the
    /// expiry (time-based auto-dismiss, no background timer). See DashNotice.swift.
    private var activeNotice: (notice: DashNotice, expiresAt: Date)?

    /// Speed cameras to plot on the map, prefetched along the active route
    /// by `SpeedCameraService`. Empty → nothing drawn. Each is rendered as
    /// an upright camera pictograph at its geographic position (rotates
    /// WITH the map for position, but the icon itself stays upright and
    /// constant-size, like a proper POI marker).
    var speedCameras: [SpeedCamera] = []

    /// Road hazards on the route (`AppStatus.installRoadHazards`), drawn as
    /// upright warning triangles like the cameras. Empty → nothing drawn.
    var roadHazards: [RoadHazard] = []

    /// Speed-limit ways map-matched against the rider's position to derive
    /// the posted limit for the current road. Fed by `AppStatus` after a
    /// route install (same prefetch lifecycle as the cameras). Empty → no
    /// sign. The map-match runs in `handleFix`, not per frame, so the
    /// geometry loop happens at ~1 Hz GPS cadence, not 4 fps.
    private var speedLimitWays: [SpeedLimitWay] = []

    /// Bare drivable-road geometry (tagged or not) for the shadow guard:
    /// lets the map-match notice when the rider is actually on a closer,
    /// untagged road than the nearest tagged way and suppress a false limit
    /// (e.g. a 90 tertiary shadowing the 50 residential you're really on).
    private var speedLimitRoads: [RoadShape] = []

    /// Spatial indexes over `speedLimitWays` / `speedLimitRoads`, built once
    /// in `setSpeedLimits` so the per-fix match scans only the 3×3 cells
    /// around the rider, not the whole route bbox (review B6).
    private var speedLimitWayGrid: SegmentGrid?
    private var speedLimitRoadGrid: SegmentGrid?

    /// Bumped by every `setSpeedLimits`, so a slow off-main grid build never
    /// installs over a newer route's data or a clear.
    private var speedLimitInstallGeneration = 0

    /// Whether no limit ways are currently loaded — lets `AppStatus` decide
    /// if a mid-ride re-enable needs a backfill fetch.
    var speedLimitWaysEmpty: Bool { speedLimitWays.isEmpty }

    /// Currently map-matched posted limit (km/h), or `nil` when no way is
    /// close enough. Derived in `handleFix`; read by `drawSpeedLimitSign`.
    private(set) var currentLimitKmh: Int?
    /// Keeps the shown limit while the rider only crosses another road.
    private var speedLimitHold = SpeedLimitHold()

    /// Whether the rider is currently over `currentLimitKmh` by more than
    /// the configured tolerance. Drives the `.overOnly` display mode and the
    /// spoken speed-limit warning (`ActiveNavLoop.emitSpeedLimitVoice`).
    private(set) var isOverSpeedLimit: Bool = false

    /// Display policy + tolerance + units for the limit sign, pushed from
    /// settings (via `AppStatus` on prefetch and `ActiveNavLoop` per tick).
    /// Stored as the raw enum string to avoid importing the settings type
    /// into the renderer.
    private var speedLimitMode: String = "always"   // off | always | overOnly
    private var speedLimitToleranceKmh: Double = 3
    private var speedLimitImperial: Bool = false

    /// Units for the weather pill's along-route distance suffix ("Rain
    /// 15 km" vs "Rain 9 mi"). Pushed alongside the alert from the nav
    /// pump so it tracks the same `units` setting the speed labels use.
    private var weatherImperial: Bool = false

    /// Live average-speed section reading, or nil outside a section. Pushed
    /// by the nav loop each tick; drawn by `drawSpeedSectionPanel`.
    private var speedSection: SpeedSectionTracker.Reading?

    /// Snap + hysteresis thresholds (m) for the map-match. A way must come
    /// within `limitSnapMeters` to ACQUIRE the limit; once shown, the sign holds
    /// until the nearest way is further than `limitReleaseMeters` away, so it
    /// doesn't blink off in the gaps between tagged segments or when GPS
    /// jitter nudges the match distance across a single threshold.
    private static let limitSnapMeters: Double = 35
    private static let limitReleaseMeters: Double = 80

    /// Shadow guard thresholds. If the rider is sitting on a road that is
    /// much closer than the nearest *tagged* way, they're on a different
    /// (untagged) road and the tagged limit is a parallel-road artefact —
    /// suppress it (better no sign than a wrong one). The match is rejected
    /// only when BOTH hold: the closer road beats the tagged way by at
    /// least `shadowAbsMeters` AND the tagged way is at least
    /// `shadowRatio`× farther. Requiring both avoids nuking a legitimate
    /// match where two roads merely run close together.
    // `nonisolated` so `isShadowed` (a nonisolated static func mirrored 1:1 in
    // the Python test) can read them under default MainActor isolation.
    nonisolated private static let shadowAbsMeters: Double = 12
    nonisolated private static let shadowRatio: Double = 2.0

    /// Pre-rendered tile cache — built from the active route (or a followed track).
    /// This is the BASE layer (OSM z=15). Two optional sibling layers
    /// give better quality at the ends of the zoom range:
    ///   - `coarseTileCache` (z=13): wide overview when zoomed way out,
    ///     so the frame corners stay covered instead of going black.
    ///   - `fineTileCache` (z=16): sharp streets when zoomed in (from
    ///     `fineEdge`: standstill to ~65 km/h), instead of a blurry
    ///     upscaled z=15 stitch.
    /// The renderer is zoom-agnostic (it reads pxPerDeg from each tile),
    /// so switching layer is purely a matter of which cache we ask for a
    /// covering tile. `activeTileCache(forEffectiveZoom:)` picks the layer from the
    /// current effective zoom with hysteresis to avoid boundary flicker.
    private var routeTileCache: RouteTileCache? { didSet { tileInstallEpoch &+= 1; retire(oldValue, for: routeTileCache) } }
    private var coarseTileCache: RouteTileCache? { didSet { tileInstallEpoch &+= 1; retire(oldValue, for: coarseTileCache) } }
    private var fineTileCache: RouteTileCache? { didSet { tileInstallEpoch &+= 1; retire(oldValue, for: fineTileCache) } }
    /// A replaced cache drops what it still has queued for the network.
    private func retire(_ old: RouteTileCache?, for new: RouteTileCache?) {
        if old !== new { old?.retire() }
    }
    /// Bumped by every tile-cache install, the same cache again included
    /// (`setTileCache` re-installs it and resets the layer). A frame that
    /// rendered across an install doesn't write back its layer / tile hint
    /// or start its bakes (`apply`): they were decided for the old caches.
    private var tileInstallEpoch = 0

    /// Which quality layer the renderer last selected. Sticky: switching
    /// requires crossing the band edge PLUS a hysteresis margin, so a
    /// zoom hovering on a threshold doesn't thrash between layers.
    private var activeLayer: TileLayer = .base

    /// OSM zoom levels for the three quality layers. All gridSides stay
    /// ODD (Pitfall 11). Coarse trades detail for area; fine the reverse.
    nonisolated static let coarseLayerZoom = 13
    nonisolated static let baseLayerZoom = 15
    nonisolated static let fineLayerZoom = 16
    /// Grid side of the z=13 / z=16 tiles baked around the rider.
    static let positionGridSide = 7
    /// Effective zoom where the fine (z=16) layer takes over, and the
    /// hysteresis half-width around the layer band edges.
    nonisolated static let fineEdge: CGFloat = 1.4
    nonisolated static let layerMargin: CGFloat = 0.08

    nonisolated enum TileLayer { case coarse, base, fine }

    private var lastTileHintIndex: Int = 0

    /// Timestamp of the most recent `extendTileCache(near:)` invocation
    /// that actually triggered work. Used to throttle the rolling
    /// extender — GPS fixes arrive at ~1 Hz which is more often than
    /// we want to re-evaluate the bake window.
    private var lastTileExtendAt: Date?

    /// Timestamp of the most recent `ensurePositionFallbackTile(near:)`
    /// call. Throttles the off-corridor rescue-tile check the same way
    /// `lastTileExtendAt` throttles the rolling window. Nil until the
    /// first off-corridor frame.
    private var lastPositionFallbackAt: Date?
    /// What the last frame drew ("route z=16", "rider z=16", "vector" …),
    /// logged on change so a ride log names the layer behind a blur.
    private var drawnSource = ""

    // MARK: Frame reuse
    // A frame that would come out identical to the last one (standing at a
    // light, nothing animating) is not re-rendered: the last buffer goes to
    // the encoder again, so the dash still gets its 4 fps. `frameDirty` is
    // set by every setter that changes what a frame shows; `FrameInputs`
    // covers what changes by itself (animation lerps, fixes, async tile
    // installs); a frame is never older than `frameMaxAge` whatever else.
    fileprivate var frameDirty = true
    private var lastBuffer: CVPixelBuffer?
    private var lastInputs: FrameInputs?
    private var lastRenderAt: CFTimeInterval = 0
    private static let frameMaxAge: CFTimeInterval = 1
    private var renderSumMs = 0, renderMaxMs = 0, renderedFrames = 0, reusedFrames = 0
    private var stageSums = RenderStages()
    /// Longest main-actor share of a rendered tick (snapshot + apply), µs.
    private var mainMaxUs = 0
    /// Most a tick started after its slot on the 1/targetFps grid, ms.
    private var tickLateMaxMs = 0
    /// Slots on that grid with no tick: a tick ran past the next slot.
    private var slotsSkipped = 0

    private struct CacheKey: Equatable {
        var id: ObjectIdentifier?
        var generation = 0
        init(_ cache: RouteTileCache?) {
            guard let cache else { return }
            id = ObjectIdentifier(cache)
            generation = cache.generation
        }
    }

    /// Everything that changes by itself between two ticks and shows in the
    /// frame, quantised below a visible step (heading 0.05° ≈ 0.3 px at the
    /// frame corner, zoom 0.0005 absolute).
    private struct FrameInputs: Equatable {
        var heading: Int, zoom: Int
        var fix: [Double]          // lat, lon, speed, course (not the timestamp)
        var layer: TileLayer
        var style: MapStyle
        var perspective: Bool
        var caches: [CacheKey]
    }

    /// The 3D tilt has reached the zoom curve (it climbs 2° a frame, so this
    /// is `MapFrame.tiltCandidate == displayedTilt`); while it is held below
    /// by tile coverage this stays false: re-rendering is the safe side.
    private var perspectiveSettled: Bool { !perspectiveEnabled || DashPerspective.targetTilt(zoom: currentZoom) == displayedTilt }

    private var frameInputs: FrameInputs {
        FrameInputs(heading: Int((lastHeading * 20).rounded()), zoom: Int((currentZoom * 2000).rounded()),
                    fix: shownFix.map { [$0.coordinate.latitude, $0.coordinate.longitude, $0.speed, $0.course] } ?? [],
                    layer: activeLayer, style: currentStyle, perspective: perspectiveEnabled,
                    caches: [routeTileCache, coarseTileCache, fineTileCache, coarsePositionCache, finePositionCache].map(CacheKey.init))
    }

    /// Minimum interval between rolling-extend evaluations. At 130
    /// km/h that's ~72 m between calls — fine granularity given the
    /// rolling lookahead is 5 km.
    private static let tileExtendThrottle: TimeInterval = 2.0

    /// Fast-start window of a mid-ride re-bake: reroute
    /// (`performPendingRebake`) and palette switch (`performStyleRebake`).
    /// 2 km ahead + the 500 m trail ≈ 4 main anchors + wings (~12
    /// composites vs ~36 for the 8 km start-of-ride window) — ~55 s of
    /// road at 130 km/h, far more than the rolling extender needs to top
    /// up the rest.
    static let rerouteBakeAheadMeters: CLLocationDistance = 2000

    /// Route queued for a fresh tile bake. Coalesces reroutes that land
    /// while a bake is in flight (see `scheduleTileCacheRebuild`). Most
    /// recent value wins — if a second reroute arrives before the
    /// first bakes, the older route is discarded.
    private var pendingRebakeRoute: MKPolyline?
    private var pendingRebakeInFlight: Bool = false
    /// A lazy coarse-layer bake (`ensureCoarseLayer`) is running. One at a
    /// time; the renderer asks again every frame while it wants coarse.
    private var coarseBakeInFlight: Bool = false
    private var appStateObserver: NSObjectProtocol?

    /// The map palette the renderer is currently painting. Tile caches,
    /// the void/vector fallback colours, and every fresh `RouteTileCache`
    /// are bound to this. Changed only via `setMapStyle(_:)`.
    private(set) var currentStyle: MapStyle = .light

    /// The active route, remembered so a mid-ride style switch can re-bake
    /// the new palette around the rider without the caller re-supplying it.
    /// Set by `setCurrentRoute` / `performPendingRebake`; cleared on stop.
    private var currentRoute: MKPolyline?

    /// Speed-adaptive zoom factor applied to the rendered tile composite
    /// and polyline. 1.0 = native scale (~3 m/px at z=15, 50°N).
    /// Lerped each frame toward `targetZoom(forSpeedMPS:)` so the view
    /// transitions smoothly between speed regimes (no flicker).
    private var currentZoom: CGFloat = 1.0
    /// Speed part of `targetZoom` from the last fix that had a speed.
    /// CoreLocation can report −1 (no speed), e.g. standing still with a
    /// poor fix; the zoom buttons and the maneuver boost must still work then.
    /// Starts at the standstill zoom.
    private var lastSpeedZoom: CGFloat = 2.0

    // MARK: - Manual zoom bias (dash LEFT/RIGHT buttons)

    /// Rider-controlled multiplier layered ON TOP of the automatic
    /// speed/maneuver zoom. RIGHT nudges it up (zoom in), LEFT down (zoom
    /// out). The autozoom keeps breathing underneath — this only biases
    /// its target — so the two cooperate instead of fighting. 1.0 = no
    /// bias (pure autozoom). Clamped to `zoomBiasRange`.
    private var userZoomBias: CGFloat = 1.0

    /// Wall-clock time of the last manual zoom nudge. After
    /// `zoomBiasHoldSeconds` of no input the bias eases back to 1.0 so the
    /// map returns to fully-automatic framing on its own.
    private var lastZoomBiasNudge: Date?

    /// Multiplicative step per LEFT/RIGHT press (2× per nudge) so ONE press
    /// is a big, obvious zoom change — riders found ~40% (1.4) a click-fest
    /// when trying to zoom right out to see the next town(s). At 2.0 a
    /// single press doubles/halves the bias; ~2 presses span most of the
    /// range.
    private let zoomBiasStep: CGFloat = 2.0
    /// How far the rider can bias the autozoom in each direction. The
    /// lower bound is deliberately generous (0.15) so a few LEFT presses
    /// pull the map way out — far enough to see the next town or two on
    /// the route. Affects ONLY the manual bias; the autozoom's own
    /// 0.8–2.0 speed band is unchanged.
    private let zoomBiasRange: ClosedRange<CGFloat> = 0.15...2.5
    /// Idle time before the bias starts easing back to neutral.
    private let zoomBiasHoldSeconds: TimeInterval = 15
    /// Once easing starts, fraction of the way back to 1.0 per frame
    /// (4 fps). Tuned per frame, so it must be rescaled if `targetFps`
    /// changes: 0.06 at 4 fps ≈ the old 0.04 at 6 fps (~22% of the gap
    /// closed per second either way).
    private let zoomBiasRevertFactor: CGFloat = 0.06

    /// A transient on-screen zoom indicator ("＋" / "－"), shown for a
    /// moment after a manual nudge so the rider gets feedback that the
    /// press registered. `atLimit` marks a press that couldn't move the
    /// bias any further (already at the min/max clamp) so the OSD can draw
    /// a "blocked" glyph instead. `nil` = nothing to draw.
    private(set) var zoomOsd: (symbol: String, until: Date, atLimit: Bool)?

    /// Apply a manual zoom nudge from the dash joystick. `zoomIn` true =
    /// RIGHT (magnify), false = LEFT (widen). Bumps the bias one step,
    /// clamps it, resets the auto-revert timer, and flashes the OSD. When
    /// the bias is already pinned at the clamp and the rider keeps pressing
    /// in the same direction, the OSD flashes a "blocked" glyph so it's
    /// clear the zoom can't go any further.
    /// Called on the main actor from AppStatus's button hook.
    func applyZoomButton(zoomIn: Bool) {
        frameDirty = true
        let factor = zoomIn ? zoomBiasStep : 1.0 / zoomBiasStep
        let before = userZoomBias
        userZoomBias = min(max(userZoomBias * factor, zoomBiasRange.lowerBound),
                           zoomBiasRange.upperBound)
        // If the clamp swallowed the whole step, we were already at the
        // limit — the press did nothing to the zoom. Use a small epsilon
        // to absorb floating-point noise from the multiply.
        let atLimit = abs(userZoomBias - before) < 1e-6
        lastZoomBiasNudge = Date()
        zoomOsd = (symbol: zoomIn ? "＋" : "－",
                   until: Date().addingTimeInterval(1.2),
                   atLimit: atLimit)
        // Final stage of the button pipeline: confirm the zoom actually moved
        // (or was clamped). In every build, for "the joystick doesn't zoom"
        // (#321): BikeLink's "RX button" line WITHOUT this one means the hook
        // wiring is the break; with it, the bias→render path is.
        log.info("BTN zoom: \(zoomIn ? "IN" : "OUT", privacy: .public) bias \(before, format: .fixed(precision: 3), privacy: .public) → \(self.userZoomBias, format: .fixed(precision: 3), privacy: .public)\(atLimit ? " (AT LIMIT, no change)" : "", privacy: .public)")
    }

    /// Ease the manual bias back toward 1.0 once the rider has stopped
    /// nudging for `zoomBiasHoldSeconds`. Called once per frame from
    /// `updateZoom()`. A no-op while the hold window is still open or the
    /// bias is already neutral.
    private func decayZoomBias() {
        guard let nudged = lastZoomBiasNudge else { return }
        guard Date().timeIntervalSince(nudged) >= zoomBiasHoldSeconds else { return }
        if abs(userZoomBias - 1.0) < 0.01 {
            userZoomBias = 1.0
            lastZoomBiasNudge = nil
            log.info("BTN zoom: back to automatic")
            return
        }
        userZoomBias += (1.0 - userZoomBias) * zoomBiasRevertFactor
    }

    // MARK: - Tilted (3D) map

    /// Settings → Map → Bottom row (`AppStatus.setBottomRow`).
    var bottomRow: DashNavSettings.BottomRow = .progress { didSet { frameDirty = true } }

    /// Set once by `AppStatus`; see `tickOnMain`.
    var screenShare: ScreenShare?

    /// Settings → Map → 3D map. When on, `DashPerspective` puts the map and
    /// the lines (drawn flat into `groundContext`) into the frame through its
    /// camera (`compositePerspective`). Off = the flat map, drawn straight
    /// into the frame.
    var perspectiveEnabled = true {
        didSet { frameDirty = true; if !perspectiveEnabled { displayedTilt = 0; coarsePositionCache = nil } }
    }
    /// Tilt drawn on the last frame (degrees). Follows the zoom curve down
    /// at once, but climbs at most `tiltStepUp` per frame after a coverage
    /// cap lifts, so the view doesn't snap.
    private var displayedTilt: Double = 0
    /// The tilt is being held below the zoom curve because the drawn tiles
    /// don't reach the far edge (logged once per episode).
    private var tiltCapped = false
    /// z=13 tile baked around the rider while the route's coarse layer is
    /// missing (free ride, before its first bake, after a reroute or a
    /// palette switch): under the far tilted view, or the main tile when
    /// zoomed out flat.
    private var coarsePositionCache: RouteTileCache? { didSet { retire(oldValue, for: coarsePositionCache) } }
    private var lastCoarsePositionAt: Date?
    /// z=16 tile baked around the rider wherever the route has no z=16 tile
    /// (free ride, a detour, after a reroute, while the fine layer bakes),
    /// so the zoomed-in map isn't a 1.5–2× upscaled z=15 tile.
    private var finePositionCache: RouteTileCache? { didSet { retire(oldValue, for: finePositionCache) } }
    private var lastFinePositionAt: Date?
    init(locationService: LocationService, activeNavigator: ActiveNavigator) {
        self.locationService = locationService
        self.activeNavigator = activeNavigator
        super.init()
        installAppStateObserver()
    }

    deinit {
        if let obs = appStateObserver {
            NotificationCenter.default.removeObserver(obs)
        }
    }

    // MARK: - FrameSource

    func start(onFrame: @escaping (CVPixelBuffer, CMTime) -> Void) {
        self.onFrame = onFrame
        self.streamGeneration &+= 1
        self.frameIndex = 0
        self.lastBuffer = nil
        self.frameDirty = true
        self.renderSumMs = 0; self.renderMaxMs = 0; self.renderedFrames = 0; self.reusedFrames = 0; self.mainMaxUs = 0
        self.tickLateMaxMs = 0; self.slotsSkipped = 0; self.stageSums = RenderStages()
        self.streamStartMediaTime = CACurrentMediaTime()
        preparePool()
        subscribeLocation()
        startTimer()
        log.info("MapViewSource started (prerendered tiles + CGContext, fixed \(self.targetFps) fps, \(Int(self.frameSize.width))x\(Int(self.frameSize.height)))")
    }

    func stop() {
        renderTask?.cancel()
        renderTask = nil
        streamGeneration &+= 1
        if let service = locationService, let token = locationToken {
            service.stop(token: token)
        }
        locationToken = nil
        fixSubscription = nil
        headingSubscription = nil
        onFrame = nil
        lastBuffer = nil
        queue.async { [renderScratch] in renderScratch.sheets = [] }   // tens of MB
        // The partial window (at most once: it resets the counters it tests).
        if renderedFrames + reusedFrames > 0 { logTickWindow() }
        log.info("MapViewSource stopped after \(self.frameIndex) frames")
    }

    // MARK: - Tile cache wiring

    /// Install a pre-rendered tile cache produced by `RouteTileCache.prerender`.
    /// Once installed, the BG render path will composite from these tiles
    /// instead of asking MapKit to draw anything.
    ///
    /// When `buildLayers` is true and a route is known, this also kicks
    /// off (fire-and-forget) the fine detail (z=16) sibling layer around
    /// the rider's current position (a followed track: its own, empty,
    /// filled by `extendTileCache`). The base layer is usable
    /// immediately; fine appears a few seconds later once its (much
    /// smaller) bake window finishes, and until then `activeTileCache`
    /// transparently falls back to base. The coarse overview (z=13) is
    /// never built here — only on demand, see `ensureCoarseLayer`.
    func setTileCache(_ cache: RouteTileCache?, buildLayers: Bool = true) {
        frameDirty = true
        routeTileCache = cache
        coarseTileCache = nil
        fineTileCache = nil
        // The position tiles follow the rider, not the route: kept across a
        // reroute and ride start (a sharp tile stays up), freed when the
        // ride stops.
        if cache == nil { finePositionCache = nil; coarsePositionCache = nil }
        // No route: a ride ended (or a free ride starts). Its bakes that are
        // still running, installed or not, must not go on fetching.
        if cache == nil || currentRoute == nil {
            RouteTileCache.retireAll(except: [cache, finePositionCache, coarsePositionCache])
        }
        activeLayer = .base
        lastTileHintIndex = 0
        lastTileExtendAt = nil
        lastPositionFallbackAt = nil
        log.info("Tile cache installed: \(cache?.tiles.count ?? 0, privacy: .public) tiles")
        if buildLayers, let cache {
            if let route = currentRoute { buildFineLayer(route: route, around: lastFix?.coordinate) }
            else if let track = cache.followedTrack { startFollowedTrackFineLayer(track, style: cache.style) }
        }
    }

    /// Follow track: the fine (z=16) corridor along `coords`, which is what
    /// the dash draws up to ~65 km/h (z=15 only above). Installed empty at
    /// once; `extendTileCache` bakes it ahead of the rider, like navigation's
    /// fine layer (`buildFineLayer`, which needs the route line).
    private func startFollowedTrackFineLayer(_ track: [CLLocationCoordinate2D], style: MapStyle) {
        fineTileCache = RouteTileCache(style: style, zoom: Self.fineLayerZoom, gridSide: 7,
                                       bakesLateralRows: false, following: track)
        // ponytail: the z=16 position tile (~13 MB) stays baked while this
        // layer serves the frame; free it then if memory ever shows up.
    }

    /// Bake the coarse overview layer (z=13) the first time the renderer
    /// selects `.coarse` and it is missing. Coarse is only picked below
    /// ~0.77× zoom, which autozoom never reaches (floor 0.8) — only a
    /// manual LEFT press does — yet it used to be ~70 % of the image work
    /// after every route change. The 3D map draws it under the far tilted
    /// view, so with 3D on it is baked on the first frame of a route whose
    /// main tile doesn't cover the view (that cost is back, by design). Until this bake lands, `activeTileCache`
    /// draws base (black frame edges at the extreme zoom-out for a few
    /// seconds). A route change or palette switch just drops the layer
    /// (`setTileCache` / `performStyleRebake` set it to nil); the next
    /// zoom-out rebuilds it for the current route and palette.
    private func ensureCoarseLayer() {
        guard coarseTileCache == nil, !coarseBakeInFlight,
              routeTileCache != nil,
              // A reroute bake drops the layers when it installs, so a
              // coarse bake now would be thrown away.
              !pendingRebakeInFlight,
              let route = currentRoute else { return }
        coarseBakeInFlight = true
        // The map it goes under, not `currentStyle`: a switch may be pending.
        let style = routeTileCache?.style ?? currentStyle
        let coord = lastFix?.coordinate
        let coarse = RouteTileCache(
            style: style,
            zoom: MapViewSource.coarseLayerZoom,
            gridSide: 7,
            bakeAheadMeters: 3000,
            // A 7×7 z=13 composite spans ~22 km: 1400 m spacing and no wing
            // rows still cover every heading (test_composite_coverage),
            // at ~1/6 of the composites.
            anchorStride: 1400,
            bakesLateralRows: false
        )
        log.info("Coarse overview layer requested by zoom-out — baking")
        Task { @MainActor in
            if let coord {
                await coarse.prerender(route: route, around: coord) { _ in }
            } else {
                await coarse.prerender(route: route) { _ in }
            }
            coarseBakeInFlight = false
            frameDirty = true                  // `positionLayerTile` stops standing in for it
            // Same stale guards as every other late install: a palette
            // switch or route change during the bake discards it.
            guard style == routeTileCache?.style, currentRoute === route, !coarse.isRetired,
                  coarseTileCache == nil else { return }
            coarseTileCache = coarse
            log.info("Coarse overview layer installed: \(coarse.tiles.count, privacy: .public) tiles")
        }
    }

    /// Build the fine detail (z=16) sibling layer for `route`, baked
    /// around `coord` (or the route start if nil), in its own Task, and
    /// swap it in atomically. SHORT bake-ahead window: it only needs to
    /// cover the immediate surroundings for its zoom band.
    private func buildFineLayer(route: MKPolyline, around coord: CLLocationCoordinate2D?) {
        let style = currentStyle
        let fine = RouteTileCache(
            style: style,
            zoom: MapViewSource.fineLayerZoom,
            gridSide: 7,
            bakeAheadMeters: 2000,
            // Fine is only drawn zoomed in on the route; wing rows never
            // won there (main-row preference). Base covers off-route.
            // Spacing stays 700 m — 1400 m blacks out at the fine band edge.
            bakesLateralRows: false
        )
        Task { @MainActor in
            if let coord {
                await fine.prerender(route: route, around: coord) { _ in }
            } else {
                await fine.prerender(route: route) { _ in }
            }
            guard style == currentStyle, currentRoute === route, !fine.isRetired else { return }
            fineTileCache = fine
            finePositionCache = nil                  // the route's z=16 is drawn now; free the bitmap
            log.info("Fine detail layer installed: \(fine.tiles.count, privacy: .public) tiles")
        }
    }

    /// Remember the active route so a mid-ride style switch can re-bake
    /// the new palette around the rider. Called by the picker when it
    /// installs a route's geometry (before the ride-start prerender);
    /// `performPendingRebake` sets it itself for a reroute. Pass nil when
    /// navigation stops.
    /// Also drops any reroute bake queued for the previous route: stop, free
    /// ride and ride start all come through here, and a queued route of a
    /// ride that ended must never be baked (it would reinstall that ride).
    func setCurrentRoute(_ route: MKPolyline?) {
        frameDirty = true
        currentRoute = route
        pendingRebakeRoute = nil
    }

    /// Whether `route` is still the route the renderer bakes for. The
    /// picker's ride-start prerender checks this before installing, so a
    /// reroute that landed mid-prerender keeps its own tiles.
    func isCurrentRoute(_ route: MKPolyline) -> Bool {
        currentRoute === route
    }

    /// Whether `cache` is still the installed base cache (a restyle
    /// re-bake or a new ride replaces it).
    func isInstalled(_ cache: RouteTileCache) -> Bool {
        routeTileCache === cache
    }

    /// Start the fine (z=16) layer for the current route without
    /// re-installing the base cache, which would drop a coarse layer that
    /// is already baked. The ride-start bake calls it after its first batch.
    func startFineLayer() {
        guard let route = currentRoute else { return }
        buildFineLayer(route: route, around: lastFix?.coordinate)
    }

    /// Switch the map style (manual Light/Dark toggle, Auto at
    /// dusk/dawn, or another look). Builds a FRESH style-bound `RouteTileCache`, bakes the
    /// fast-start window around the rider's current position, then swaps
    /// it in — holding the OLD cache installed and visible until the new
    /// one is good enough around the rider (`keepsOld`), so the dash never flashes to the vector
    /// fallback mid-switch. Runs with the phone locked too: the dash shows
    /// the map the whole ride (BG-safe: URLSession + CGContext + vImage).
    func setMapStyle(_ style: MapStyle) {
        frameDirty = true
        guard style != currentStyle else { return }
        currentStyle = style
        log.info("Map style → \(style.name, privacy: .public)")
        restyleCurrentRoute()
    }

    /// The cache being baked for a style switch; a newer switch replaces it,
    /// and the older one is never installed.
    private var restyling: RouteTileCache?

    private func keepsOld(_ old: RouteTileCache, over fresh: RouteTileCache, at rider: CLLocationCoordinate2D) -> Bool {
        RouteTileSnapshot.keepsOld(holes: RouteTileSnapshot(old).holes(near: rider),
                                   over: RouteTileSnapshot(fresh).holes(near: rider),
                                   sameTiles: old.style.tileCacheNamespace == fresh.style.tileCacheNamespace)
    }

    /// Re-bake the current route in `currentStyle` (or leave it to the
    /// in-flight reroute bake).
    private func restyleCurrentRoute() {
        let style = currentStyle
        // Free ride: an empty cache whose z=15 rescue tile is in the old
        // palette. A fresh one re-bakes it (z=13 / z=16 follow the style in
        // `positionCache`), so the map isn't a patchwork of both palettes.
        // Swapped in once baked: the old tile stays up meanwhile, never the
        // vector frame. A followed track's corridor is re-baked the same way
        // (its first stretch ahead of the rider; `extendTileCache` tops up).
        if currentRoute == nil, let old = routeTileCache, old.tiles.isEmpty || old.followsTrack, old.style != style {
            let fresh = RouteTileCache(style: style, following: old.followedTrack)
            restyling = fresh
            Task { @MainActor in
                defer { if restyling === fresh { restyling = nil } }
                while true {
                    let rider = lastFix?.coordinate
                    if let rider {
                        await fresh.ensurePositionFallback(near: rider)
                        // A new ride, a reconnect or another switch may have
                        // made it moot meanwhile.
                        guard restyling === fresh, currentStyle == style, routeTileCache === old else { return }
                        await fresh.extend(near: rider)
                    }
                    guard restyling === fresh, currentStyle == style, currentRoute == nil, routeTileCache === old else { return }
                    guard let rider, keepsOld(old, over: fresh, at: rider) else { break }
                    // No signal, or another server's map that comes slowly:
                    // the old one stays up until this one is as whole.
                    try? await Task.sleep(for: .seconds(RouteTileCache.repairRetrySeconds))
                }
                setTileCache(fresh)   // a track's z=16 corridor is in the old palette too
            }
        }
        // Not navigating yet: nothing to re-bake. The next prerender (when
        // navigation starts) will pick up `currentStyle`. We still flip
        // the vector-fallback colours immediately via currentStyle.
        guard let route = currentRoute, let fix = lastFix else { return }

        // A reroute bake in flight re-bakes itself in `currentStyle` when it
        // finishes (see `performPendingRebake`); a parallel style bake would
        // just double the CPU and network load right after a route change.
        guard !pendingRebakeInFlight else {
            log.info("Style re-bake left to the in-flight reroute bake")
            return
        }

        Task { @MainActor in await performStyleRebake(route: route, style: style, around: fix.coordinate) }
    }

    /// Bake `route` in `style` around `coord` and atomically swap the
    /// cache. The previous cache stays installed (and visible) right up
    /// until the reassignment, so there's no dark gap.
    private func performStyleRebake(route: MKPolyline, style: MapStyle, around coord: CLLocationCoordinate2D) async {
        // The style may have changed again while we were waiting; bake the
        // most recent requested style only.
        guard style == currentStyle else { return }
        // Short window around the rider, like a reroute: every raw tile is
        // already on disk (unless another server's map was picked), so this is
        // pure CPU (stitch, recolour, PNG encode; off the main actor) — and with Auto it runs the moment the rider unlocks
        // the phone mid-ride. The rolling `extend(near:)` tops up the rest.
        let fresh = RouteTileCache(style: style,
                                   bakeAheadMeters: Self.rerouteBakeAheadMeters)
        restyling = fresh
        defer { if restyling === fresh { restyling = nil } }
        await fresh.prerender(route: route, around: coord) { _ in }
        // Re-check: a newer style switch may have landed during the bake,
        // or a reroute that now owns the renderer (its own bake already
        // uses `currentStyle`).
        while true {
            guard style == currentStyle, currentRoute === route, !fresh.isRetired else { return }
            // Not over a map that already has this style (switched there and back).
            guard restyling === fresh, routeTileCache?.style != style else { return }
            guard let old = routeTileCache, let rider = lastFix?.coordinate,
                  keepsOld(old, over: fresh, at: rider) else { break }
            await fresh.ensurePositionFallback(near: rider)   // off the route no composite is near
            await fresh.extend(near: rider)
            guard keepsOld(old, over: fresh, at: rider) else { continue }
            try? await Task.sleep(for: .seconds(RouteTileCache.repairRetrySeconds))
        }
        routeTileCache = fresh   // atomic swap; old cache was visible until now
        // Drop the old-palette sibling layers so they don't show a stale
        // palette after a Light/Dark switch. Fine is rebuilt in the new
        // style around the rider; coarse comes back lazily on the next
        // zoom-out (`ensureCoarseLayer`).
        coarseTileCache = nil
        fineTileCache = nil
        activeLayer = .base
        lastTileHintIndex = 0
        lastTileExtendAt = nil
        lastPositionFallbackAt = nil
        log.info("Style re-bake installed: \(style.name, privacy: .public), \(fresh.tiles.count, privacy: .public) tiles")
        buildFineLayer(route: route, around: coord)
    }

    /// Extend the rolling tile-bake window around `coord`. Called from
    /// `AppStatus.navigatorIngest` for every GPS fix (and, for a followed
    /// track, from the free-ride fix subscription). Throttled here
    /// so the underlying URLSession isn't asked to re-evaluate the
    /// rolling window faster than `tileExtendThrottle` (default 2 s).
    ///
    /// Idempotent: `RouteTileCache.extend` skips anchors already baked
    /// or in flight, so calling more often than necessary is wasteful
    /// but not incorrect. The throttle is for log noise + battery.
    ///
    /// Runs in `.background` too — and that is the WHOLE POINT. A
    /// motorbike rider has the phone locked in a pocket for the entire
    /// ride, so the app is `.background` the moment they pull away. The
    /// bake is pure URLSession + CGContext (see
    /// `ios-background-rendering-and-state-changes.md`): BG-safe, no GPU.
    /// The old `applicationState == .active` guard meant the rolling
    /// window NEVER extended in the only state that matters, so once the
    /// fast-start window ran out (~8 km) the dash fell back to vector-only
    /// for the rest of the trip — exactly the field report of "map tiles
    /// vanished halfway, only the pre-cached ones showed" (Zvoleneves →
    /// Terezín, 2026-06). Data/battery cost is bounded by the same
    /// throttle + idempotent bake set; a usable map outweighs it.
    func extendTileCache(near coord: CLLocationCoordinate2D) {
        guard let cache = routeTileCache else { return }
        let now = Date()
        if let last = lastTileExtendAt,
           now.timeIntervalSince(last) < Self.tileExtendThrottle {
            return
        }
        lastTileExtendAt = now
        // Extend the base layer plus whichever sibling quality layers are
        // baked. Each cache's `extend` is idempotent + coalesced, so a
        // sibling that isn't relevant to the current zoom still just keeps
        // its rolling window warm cheaply (short bake-ahead window).
        let coarse = coarseTileCache
        let fine = fineTileCache
        Task { @MainActor in
            // Yield between layers as well as between individual tiles (see
            // RouteTileCache.bakeAnchors). Each cache applies its own
            // per-pass cap, so without a break here the three of them still
            // run back-to-back as one long main-actor occupation — which is
            // the shape that starved the stream on 2026-09-02.
            await cache.extend(near: coord)
            if let coarse {
                await Task.yield()
                await coarse.extend(near: coord)
            }
            if let fine {
                await Task.yield()
                await fine.extend(near: coord)
            }
        }
    }

    /// Ensure an off-corridor position-fallback tile is baked around the
    /// rider. Throttled twin of `extendTileCache`, but for the rescue
    /// tile used when the rider is OFF the route corridor entirely.
    ///
    /// Called only after a frame whose `drawOffCorridorFallbackFrame` asked
    /// for it (`MapFrame` seam) or in its place while a screen is shared
    /// (`keepRiderTileFresh`), i.e. only while
    /// off-corridor — on-route it never fires, so it adds zero fetches to
    /// normal navigation. The cache's `ensurePositionFallback` is itself
    /// idempotent (no-op when a covering tile already exists) and coalesces
    /// concurrent bakes; this throttle just caps how often we re-evaluate
    /// so a stuck-off-route rider at 4 fps doesn't spin up the check
    /// every frame. BG-safe (URLSession + CGContext), fire-and-forget.
    func ensurePositionFallbackTile(near coord: CLLocationCoordinate2D) {
        guard let cache = routeTileCache else { return }
        let now = Date()
        if let last = lastPositionFallbackAt,
           now.timeIntervalSince(last) < Self.tileExtendThrottle {
            return
        }
        lastPositionFallbackAt = now
        Task { @MainActor in
            await cache.ensurePositionFallback(near: coord)
        }
    }

    /// Request a fresh tile cache for `route` (nav start, reroute, or
    /// multi-stop leg advance). The bake runs immediately regardless of
    /// app state, replacing the current cache when done. The OLD cache
    /// stays installed and visible until the swap, so the dash never
    /// flashes to the vector-only fallback mid-bake.
    ///
    /// This bakes in `.background` too — and that is the WHOLE POINT for
    /// reroutes. Since the OSM migration the bake is pure URLSession +
    /// CGContext (no `MKMapSnapshotter`/Metal — see `RouteTileCache.swift`
    /// header), so it is BG-safe. A motorbike rider has the phone locked
    /// in a pocket for the entire ride, so `.background` is the ONLY state
    /// that ever runs mid-ride. The old `applicationState == .active` gate
    /// meant a reroute corridor NEVER baked until the rider pulled the
    /// phone out — leaving the dash on `drawVectorOnlyFrame` (bare route
    /// line on a blank ground) for the rest of the trip after a single
    /// wrong turn. Same lesson as the rolling `extendTileCache` guard
    /// removed in PR #30: CPU/network ride-critical work must NOT gate on
    /// `.active` (nor the Auto style re-bake: the dash shows it, locked).
    ///
    /// Calling twice quickly (e.g. two reroutes in 30 s) coalesces via
    /// `pendingRebakeInFlight`: a reroute that lands mid-bake just updates
    /// `pendingRebakeRoute`, and the in-flight bake re-runs with the
    /// latest route when it finishes — only the newest corridor is kept.
    func scheduleTileCacheRebuild(for route: MKPolyline) {
        // Ride start fires the route-changed hook for the route the picker
        // already installed (`setCurrentRoute`) and is prerendering 8 km
        // for (`prerenderRouteTiles`). A second bake of the same route
        // would only race it on the stream-start main actor.
        // Only when idle: mid-bake `currentRoute` is the route being baked,
        // not the newest request, so an X → Y → X flip-flop between
        // alternatives must go through the coalescing path (newest wins).
        guard pendingRebakeInFlight || route !== currentRoute else {
            log.info("Tile re-bake skipped — route already installed")
            return
        }
        pendingRebakeRoute = route
        if pendingRebakeInFlight {
            // A bake is already running; it will pick up this newer route
            // when it finishes (recursion in performPendingRebake). Don't
            // start a second concurrent bake.
            log.info("Tile re-bake requested while a bake is in flight — coalescing to latest")
            return
        }
        log.info("Tile re-bake triggered (app state=\(UIApplication.shared.applicationState.rawValue, privacy: .public))")
        Task { @MainActor in await performPendingRebake() }
    }

    /// Bake `pendingRebakeRoute` (if any) and atomically swap the
    /// cache. MUST run on main. BG-safe (URLSession + CGContext) — no
    /// app-state guard, by design (see `scheduleTileCacheRebuild`).
    private func performPendingRebake() async {
        guard let route = pendingRebakeRoute else { return }
        // Take a local snapshot of the route id we're baking so we can
        // tell whether a newer route landed mid-bake.
        let bakingFor = ObjectIdentifier(route)
        pendingRebakeInFlight = true
        currentRoute = route
        // Short fast-start window: a reroute happens mid-ride. The full
        // 8 km start-of-ride window (~36 composites) is the heaviest bake of
        // the ride, right when the phone is also fetching the new route over
        // the same cellular link; the stitch runs off the main actor now,
        // but the tiles under the rider should land first. The rolling
        // `extend(near:)` tops the rest up to `rollingLookaheadMeters`, 12
        // anchors per pass.
        //
        // Around the rider, not from the route start: an alternative
        // auto-switch swaps in a route that starts back at the leg start,
        // possibly km behind the rider (a reroute starts at the rider, so
        // there it's the same window).
        let fresh = RouteTileCache(style: currentStyle,
                                   bakeAheadMeters: Self.rerouteBakeAheadMeters)
        if let coord = lastFix?.coordinate {
            await fresh.prerender(route: route, around: coord) { _ in }
        } else {
            await fresh.prerender(route: route) { _ in }
        }
        pendingRebakeInFlight = false
        // Navigation ended (arrival → free ride, stop) or a new ride took
        // over while we were baking: this corridor is no longer wanted.
        // Checked BEFORE the re-bake branches below — they set
        // `currentRoute` again, so running them first would bring a stopped
        // route back (review M1: End mid-bake + a dusk palette switch).
        // `setCurrentRoute` already dropped what was queued for the old
        // ride; anything queued since is for the new ride. Its own start
        // route is baked by the picker's prerender (same rule as the idle
        // guard in `scheduleTileCacheRebuild`); only a reroute of it is ours.
        guard currentRoute === route, !fresh.isRetired else {
            if pendingRebakeRoute === currentRoute { pendingRebakeRoute = nil }
            if pendingRebakeRoute != nil { await performPendingRebake(); return }
            // `setMapStyle` left a palette switch to this bake, which is now
            // stale: redo it for the route that took over (review L-b —
            // End, new ride, dusk flip, all within one bake).
            if let cache = routeTileCache, cache.style != currentStyle { restyleCurrentRoute() }
            return
        }
        // If a newer route was scheduled while we were baking, throw
        // this one away and recurse — fresh data wins. Same for a palette
        // switch mid-bake: installing `fresh` would put the old palette
        // back over the style re-bake (`pendingRebakeRoute` is still this
        // route, so the recursion re-bakes it in `currentStyle`).
        if fresh.style != currentStyle {
            log.info("Map style changed during reroute bake — re-baking in the new palette")
            await performPendingRebake()
            return
        }
        if let latest = pendingRebakeRoute, ObjectIdentifier(latest) != bakingFor {
            log.info("Newer reroute landed during bake — re-baking with latest")
            await performPendingRebake()
            return
        }
        pendingRebakeRoute = nil
        // No sibling layers on a mid-ride route change. The fine z=16 layer
        // is the heaviest bake (7×7 distinct tiles per composite): zoomed
        // all the way in, the renderer falls back to the base z=15 layer.
        // Coarse comes back lazily on the next zoom-out (`ensureCoarseLayer`).
        // Zoomed in, `drawTileCacheFrame` draws the z=16 tile baked around
        // the rider instead (`positionLayerTile`) until the next style switch
        // / ride start brings the route's fine layer back.
        setTileCache(fresh, buildLayers: false)
    }

    /// Wire up the `didBecomeActiveNotification` observer. Called once
    /// from init.
    ///
    /// Reroute and style re-bakes are NOT deferred here — the bake is
    /// BG-safe (URLSession + CGContext + vImage), so they run immediately
    /// regardless of app state (the dash shows the map with the phone
    /// locked). The reroute drain below is kept purely as a belt-and-braces net:
    /// `performPendingRebake` is idempotent (no-ops when nothing pending),
    /// so it harmlessly catches any `pendingRebakeRoute` that somehow
    /// outlived its bake Task (e.g. a cancelled task).
    private func installAppStateObserver() {
        let center = NotificationCenter.default
        appStateObserver = center.addObserver(
            forName: UIApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            // Registered with `queue: .main`, so this block always runs on the
            // main thread. Under `SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor`
            // the observer closure is nonisolated, so hop back onto the main
            // actor explicitly to touch main-actor state (safe: main queue).
            MainActor.assumeIsolated {
                guard let self else { return }
                // Belt-and-braces: reroute bakes fire immediately now (even in
                // BG), so this normally finds nothing. Kept as a safety net for
                // a pendingRebakeRoute that outlived its bake Task.
                guard self.pendingRebakeRoute != nil, !self.pendingRebakeInFlight else { return }
                self.log.info("App became active — draining a stray pending tile re-bake")
                Task { @MainActor in await self.performPendingRebake() }
            }
        }
    }
}

// MARK: - Rider glide

/// Display-only smoothing of the rider position between ~1 Hz GPS fixes, the
/// way Mapbox's puck and OsmAnd's "Animate own position" do it: each new fix
/// becomes the target of a straight glide from wherever the drawn position is
/// now, lasting as long as the gap between the last two fixes. The drawn
/// position therefore trails reality by about one fix interval (~1 s: 14 m at
/// 50 km/h, 28 m at 100 km/h) but never runs ahead of a real fix, so unlike
/// dead reckoning it can't build up an error: every fix corrects it, in
/// either direction. Straight, not along the route: with fixes 1 s apart the
/// chord cuts a corner by ~1 m (a 14 m chord on a 20 m radius), invisible at
/// dash zoom. The map rotation glides the same way, from the rotation shown
/// when the fix arrived to the fix's course, so the map turns while the drawn
/// rider goes round a corner instead of a second early (rotation started at
/// the fix) or two seconds late (the old 22 %/frame lerp).
nonisolated struct RiderGlide {
    /// Longer steps (GPS back after an outage, a teleporting fix) jump
    /// instead of gliding across buildings for a second.
    static let maxGlideMeters: CLLocationDistance = 150
    /// A fix after a longer silence jumps too: the drawn position already
    /// sat still at the previous fix, and gliding now would only add lag.
    static let maxGlideSeconds: TimeInterval = 3
    /// Floor for the glide length: an out-of-order fix (negative interval)
    /// would otherwise freeze the rider at the glide's start until the next
    /// fix, and a duplicate one (zero) would jump.
    static let minGlideSeconds: TimeInterval = 0.25
    /// A course more than this from the shown rotation isn't glided: a real
    /// corner at 1 Hz stays under it, while a single bad GPS course (or a
    /// 180° flip, which has no short way) goes to the 22 %/frame lerp, which
    /// swings the map about ⅔ as far in that second and returns sooner.
    /// Once on the lerp, a sustained turn faster than ~57°/s stays there
    /// (r ≈ 3 m at 11 km/h, not a road); slower turns glide again.
    static let maxGlideTurnDegrees: CLLocationDirection = 90

    private var from: CLLocationCoordinate2D?
    private var to: CLLocationCoordinate2D?
    /// Map rotation glide: from the rotation shown at the last fix to that
    /// fix's course. nil `toCourse` = no usable course (slow / unknown).
    private var fromCourse: CLLocationDirection = 0
    private var toCourse: CLLocationDirection?
    private var startedAt: CFTimeInterval = 0
    private var duration: CFTimeInterval = 1

    /// Start gliding toward `target` (and the rotation from `shownCourse`
    /// toward `course`). `interval` is the time since the previous fix
    /// (`.infinity` for the first one), `now` a monotonic clock. A position
    /// jump still turns the map over one second, not instantly.
    mutating func retarget(_ target: CLLocationCoordinate2D, course: CLLocationDirection? = nil,
                           shownCourse: CLLocationDirection = 0,
                           interval: TimeInterval, now: CFTimeInterval) {
        if let here = position(at: now), interval <= Self.maxGlideSeconds,
           abs(target.longitude - here.longitude) < 180,   // not across the antimeridian
           PolylineMath.haversine(here, target) <= Self.maxGlideMeters {
            from = here
            duration = max(interval, Self.minGlideSeconds)
        } else {
            from = nil   // jump
            duration = 1
        }
        to = target
        fromCourse = shownCourse
        toCourse = course.flatMap { abs(Self.turn(from: shownCourse, to: $0)) <= Self.maxGlideTurnDegrees ? $0 : nil }
        startedAt = now
    }

    private func progress(at now: CFTimeInterval) -> Double {
        min(1, max(0, (now - startedAt) / duration))
    }

    /// Where to draw the rider at `now`; nil before the first fix.
    func position(at now: CFTimeInterval) -> CLLocationCoordinate2D? {
        guard let to else { return nil }
        guard let from else { return to }
        let t = progress(at: now)
        return CLLocationCoordinate2D(latitude: from.latitude + (to.latitude - from.latitude) * t,
                                      longitude: from.longitude + (to.longitude - from.longitude) * t)
    }

    /// Map rotation at `now` (degrees, [0, 360)), turning the short way in
    /// step with `position`; nil when the last fix had no usable course.
    func heading(at now: CFTimeInterval) -> CLLocationDirection? {
        guard let toCourse else { return nil }
        let h = (fromCourse + Self.turn(from: fromCourse, to: toCourse) * progress(at: now))
            .truncatingRemainder(dividingBy: 360)
        return h < 0 ? h + 360 : h
    }

    /// The travelled breadcrumb ending at the drawn rider. It can end
    /// at the latest real fix, up to a glide ahead of the rider: that point
    /// becomes the rider, so none of it shows in front of him. Ending at the fix
    /// before (the navigator pushes at 1 Hz), that fix is a real vertex
    /// behind or near the rider: keep it and extend to the rider, so the line
    /// doesn't cut the corner. Ending anywhere else, it's left alone.
    static func breadcrumb(_ coords: [CLLocationCoordinate2D], endingAt shown: CLLocationCoordinate2D,
                           last: CLLocationCoordinate2D?, previous: CLLocationCoordinate2D?) -> [CLLocationCoordinate2D] {
        guard let end = coords.last else { return coords }
        let isAt = { (c: CLLocationCoordinate2D?) in c?.latitude == end.latitude && c?.longitude == end.longitude }
        if isAt(last) { return Array(coords.dropLast()) + [shown] }
        if isAt(previous) { return coords + [shown] }
        return coords
    }

    /// Signed short-way turn in degrees, [-180, 180), for courses in [0, 360).
    static func turn(from a: CLLocationDirection, to b: CLLocationDirection) -> CLLocationDirection {
        (b - a + 540).truncatingRemainder(dividingBy: 360) - 180
    }
}

// MARK: - Location wiring

extension MapViewSource {
    private func subscribeLocation() {
        guard let service = locationService else { return }
        locationToken = service.start(mode: .mapping)
        fixSubscription = service.subscribeFixes { [weak self] fix in
            Task { @MainActor in self?.handleFix(fix) }
        }
        headingSubscription = service.subscribeHeading { [weak self] heading in
            Task { @MainActor in self?.handleHeading(heading) }
        }
    }

    private func handleFix(_ fix: Fix) {
        let interval = lastFix.map { fix.timestamp.timeIntervalSince($0.timestamp) } ?? .infinity
        previousFix = lastFix
        lastFix = fix
        recomputeHeading()
        // Glide the drawn position from where it is now to this fix, and the
        // map rotation from where it is now to this fix's course, both over
        // the time the fix took to arrive (see `RiderGlide`): the map turns
        // as the drawn rider goes round the corner, not a second early or
        // two seconds late.
        glide.retarget(fix.coordinate, course: fix.usableCourse, shownCourse: lastHeading,
                       interval: interval, now: CACurrentMediaTime())
        // The glide never runs past the latest real fix, unlike the
        // dead-reckoning below.
        //
        // A MotionInterpolator used to sit here, dead-reckoning the displayed
        // position between the ~1 Hz fixes so the marker moved at the
        // render rate (then 6 fps). It was removed after the 2026-09-02 ride log showed it
        // was the source of the map desyncing kilometres from the rider:
        //
        //   14:05:44  drift 1769 m      14:23:50  drift 3275 m
        //   14:17:48  drift 5313 m      14:29:51  drift 3425 m
        //
        // GPS was healthy before every one of those (10 fixes per 10 s,
        // backlog 0, hop 0 ms) — only 1 of the 8 snaps in that ride followed a
        // CoreLocation outage, so this was not a GPS problem. The cause was
        // `updateRouteFollowing`'s re-anchor:
        //
        //     routeProgressM = max(routeProgressM, proj.arcM)
        //
        // whose comment claimed "so drift can't accumulate", but which only
        // corrected when the fix was AHEAD of the marker. Whenever the bike
        // slowed relative to the extrapolation — lights, corners, traffic —
        // the marker ran ahead and `max` locked that lead in permanently. The
        // error was one-way and grew over minutes until it crossed the 100 m
        // threshold and forced a hard-snap, which in turn made the tile cache
        // bake a whole fresh window in one block and starved the stream.
        //
        // Dropping the interpolator removed the drift, the snaps, and that
        // whole failure chain; `RiderGlide` brings the smooth motion back
        // by trailing the fixes instead of predicting ahead of them.
        recomputeSpeedLimit(for: fix)
    }

    private func handleHeading(_ heading: Heading) {
        // Stash the raw compass value — we'll use it as a fallback when
        // the bike is stationary. We DON'T blindly drive the camera off
        // it any more; see `recomputeHeading()` for the policy.
        if heading.trueHeading >= 0 {
            lastCompassHeading = heading.trueHeading
            lastCompassValid = true
        }
        recomputeHeading()
    }

    /// Decide which heading to point the rendered frame at.
    ///
    /// Policy (field-test 2026-06-21):
    ///   - `Fix.usableCourse`: speed >= 3 m/s (~11 km/h) AND `course >= 0`
    ///     → trust the GPS course
    ///   - otherwise → fall back to the compass (last valid value)
    ///   - moving, the rotation follows `RiderGlide` in step with the drawn
    ///     rider; otherwise (and for a course jump over 90°) `updateHeading()`
    ///     lerps `lastHeading → targetHeading` so the view doesn't snap when
    ///     the source flips between course and compass.
    ///
    /// Why 3 m/s: below that the GPS course-over-ground is dominated by
    /// fix jitter and swings wildly. Above it, the bike is definitely
    /// moving and the course is the true direction of travel — robust
    /// against any electromagnetic noise around the chassis.
    private func recomputeHeading() {
        if let course = lastFix?.usableCourse {
            targetHeading = course
            // Seed `lastHeading` from the first course when there is no
            // compass, so the map doesn't spin from north on startup. Once
            // only: a course of exactly 0° mid-ride must not re-seed (snap).
            if !headingSeeded && !lastCompassValid {
                lastHeading = course
                headingSeeded = true
            }
        } else if lastCompassValid {
            targetHeading = lastCompassHeading
        }
    }
}

// MARK: - Render tick

extension MapViewSource {
    /// Tick-to-tick gap that counts as a render stall (2 frame slots).
    static let renderStallLogMs = 500
    #if DEBUG
    static let buildConfig = "Debug"
    #else
    static let buildConfig = "Release"
    #endif

    /// Render loop via Swift Concurrency Task + Task.sleep, on
    /// `SuspendingClock` — in practice the same uptime base as
    /// HeartbeatLoop's `Task.sleep(nanoseconds:)` (confirmed to keep ticking
    /// on the locked screen under the CoreLocation wakelock) and as the
    /// `CACurrentMediaTime` PTS.
    ///
    /// Sleeps until an absolute deadline on a fixed 1/targetFps grid, NOT
    /// for a fixed interval after each tick. A relative sleep adds the
    /// tick's own render time to every period: ~26 ms of work + 166.7 ms
    /// of sleep gave 5.2 fps in the field (log 2026-09-28, 60 frames every
    /// ~11.6 s).
    ///
    /// Two guards keep the dash from ever seeing a burst:
    /// - a tick that overruns its slot skips the missed slots instead of
    ///   catching up;
    /// - the next tick never starts less than half an interval after the
    ///   previous one ENDED (the frame goes to the encoder at the end of the
    ///   tick), so two frames never reach the dash less than 125 ms apart
    ///   (≤ 8 fps even for a single pair — the decoder blinks above
    ///   ~12 fps). A slow or late tick is delayed, not dropped, so the rate
    ///   degrades gradually under load; with ordinary few-ms jitter neither
    ///   guard trips and the average is exactly targetFps.
    private func startTimer() {
        renderTask?.cancel()
        let interval = Duration.seconds(1) / targetFps
        renderTask = Task { [weak self] in
            let clock = SuspendingClock()
            var deadline = clock.now
            var lastTickAt: SuspendingClock.Instant?
            // `self != nil`: [weak self] alone would keep a loop whose
            // source was freed ticking at 4 Hz (deinit can't cancel it).
            while !Task.isCancelled, self != nil {
                // Stall diagnostics: ticks start every 250 ms; > 500 ms
                // means the render side itself froze (a long tick, or the
                // main actor busy elsewhere), not GPS / encoder / the dash.
                let tickAt = clock.now
                if let lastTickAt {
                    let gapMs = Int((tickAt - lastTickAt) / .milliseconds(1))
                    if gapMs > Self.renderStallLogMs {
                        self?.log.notice("render stall \(gapMs, privacy: .public) ms")
                    }
                }
                lastTickAt = tickAt
                // Late against its slot (incl. the half-interval guard). A
                // long tick shows as `slotsSkipped` instead; a late wake
                // shows in both.
                let lateMs = Int((tickAt - deadline) / .milliseconds(1))
                if let self { self.tickLateMaxMs = max(self.tickLateMaxMs, lateMs) }
                await self?.tickOnMain()
                deadline += interval
                let now = clock.now
                var skipped = 0
                while deadline <= now { deadline += interval; skipped += 1 }
                // Not after a stop(): start() has reset the count for the new stream.
                if let self, !Task.isCancelled { self.slotsSkipped += skipped }
                try? await Task.sleep(until: max(deadline, now + interval / 2), clock: clock)
            }
        }
    }

    private func tickOnMain() async {
        guard onFrame != nil else { return }

        // The drawn rider position trails the real fixes by one glide
        // (~1 s, `RiderGlide`): smooth per-frame motion that can't drift,
        // since it only ever moves toward a fix it already has. There used
        // to be a dead-reckoning MotionInterpolator here instead; see
        // `handleFix` for why it went. Navigation, distances and times keep
        // using `lastFix`.
        shownFix = lastFix.map { f in
            glide.position(at: CACurrentMediaTime()).map {
                Fix(coordinate: $0, altitude: f.altitude, hasAltitude: f.hasAltitude, horizontalAccuracy: f.horizontalAccuracy,
                    speed: f.speed, course: f.course, timestamp: f.timestamp)
            } ?? f
        }

        // 1. Advance the per-tick animation state (heading + zoom lerps)
        //    every tick (4 Hz) so an in-progress rotation/zoom dribbles
        //    forward smoothly before we render.
        updateHeading()
        updateZoom()

        // The rider shares another app's screen: that goes out instead of the
        // map. nil = draw the map (not sharing, or it just ended).
        let sharedFor = streamGeneration
        if let shared = await screenShare?.frame(on: queue, pool: pixelBufferPool) {
            guard sharedFor == streamGeneration else { return }   // stop() / start() meanwhile
            frameDirty = true   // the first map frame after it is a fresh one
            keepRiderTileFresh()
            if let ms = shared.renderMs {
                renderSumMs += ms; renderMaxMs = max(renderMaxMs, ms); renderedFrames += 1
                if ms > 1000 / targetFps { log.notice("screen share render \(ms, privacy: .public) ms") }
            } else {
                reusedFrames += 1
            }
            emit(shared.buffer)
            return
        }
        guard sharedFor == streamGeneration else { return }

        // 2. Render + emit this tick (fixed 4 fps) — or re-send the last
        //    buffer when nothing visible changed (see "Frame reuse").
        let now = CACurrentMediaTime()
        let inputs = frameInputs
        let reuse = !frameDirty && inputs == lastInputs && lastBuffer != nil && perspectiveSettled
            && activeNotice == nil && zoomOsd == nil && now - lastRenderAt < Self.frameMaxAge
        let rendered: CVPixelBuffer?
        if reuse {
            rendered = lastBuffer
            reusedFrames += 1
        } else {
            // The pixel work runs on `queue`, off the main actor, from a copy
            // of the render state (`makeFrame`). This tick waits for it, so
            // one frame renders at a time. Cleared before the await: a setter
            // that fires while the frame renders leaves it dirty.
            frameDirty = false
            let snapAt = CACurrentMediaTime()
            let frame = makeFrame()
            let snapUs = Int((CACurrentMediaTime() - snapAt) * 1_000_000)
            let generation = streamGeneration, epoch = tileInstallEpoch
            let notice = activeNotice?.expiresAt, osd = zoomOsd?.until
            await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                queue.async { frame.render(); done.resume() }
            }
            // stop() / start() while it rendered: not this stream's frame.
            guard generation == streamGeneration else { return }
            let applyAt = CACurrentMediaTime()
            apply(frame, epoch: epoch, notice: notice, osd: osd)
            mainMaxUs = max(mainMaxUs, snapUs + Int((CACurrentMediaTime() - applyAt) * 1_000_000))
            rendered = frame.buffer
            // A failed render keeps the change pending instead of re-sending
            // the pre-change buffer.
            if let rendered { lastBuffer = rendered; lastInputs = inputs; lastRenderAt = now } else { frameDirty = true }
            let renderMs = frame.renderMs
            if rendered != nil { renderSumMs += renderMs; renderMaxMs = max(renderMaxMs, renderMs); renderedFrames += 1; stageSums.add(frame.stages) }
            if renderMs > 1000 / targetFps {   // over its slot: the dash drops below targetFps
                log.notice("render \(renderMs, privacy: .public) ms (3D=\(frame.activeGround != nil, privacy: .public), \(self.drawnSource, privacy: .public), \(frame.stages.average(over: 1), privacy: .public), \(Self.buildConfig, privacy: .public))")
            }
        }
        guard let buffer = rendered else {
            // Otherwise a missing frame would show up only as an
            // unexplained `rtp gap` and be blamed on the encoder. Once per
            // run of failures, not 4× a second for the rest of the ride.
            if framesMissed == 0 {
                log.error("render produced no frame #\(self.frameIndex, privacy: .public)")
            }
            framesMissed += 1
            return
        }
        if framesMissed > 0 {
            log.notice("render frames back after \(self.framesMissed, privacy: .public) missed")
            framesMissed = 0
        }
        emit(buffer, at: now)
    }

    /// While a shared screen is on the dash no map frame asks for the tile
    /// around the rider, the only map there is on a free ride or away from the
    /// route. Without this the map would come back empty.
    private func keepRiderTileFresh() {
        guard let cache = routeTileCache, let here = lastFix?.coordinate,
              RouteTileSnapshot(cache).nearestTile(to: here, hintIndex: lastTileHintIndex) == nil else { return }
        ensurePositionFallbackTile(near: here)
        if finePositionCache != nil { _ = positionCache(zoom: Self.fineLayerZoom, rider: here) }
    }

    /// One frame to the encoder (or the demo preview).
    private func emit(_ buffer: CVPixelBuffer, at now: CFTimeInterval = CACurrentMediaTime()) {
        // Real-time PTS from the monotonic clock (NOT frameIndex / fps) so
        // the RTP 90 kHz timestamps stay wall-clock-correct — robust even
        // if a tick is ever late under load.
        let elapsed = max(0.0, now - streamStartMediaTime)
        let pts = CMTime(seconds: elapsed, preferredTimescale: 90_000)
        frameIndex &+= 1
        if frameIndex % 60 == 0 { logTickWindow() }
        onFrame?(buffer, pts)
    }

    /// One `frame tick` line for the window so far, then a fresh window.
    /// Every 60 frames, and from `stop()` for the partial one before a drop.
    private func logTickWindow() {
        let frames = frameIndex % 60 == 0 ? 60 : frameIndex % 60
        let state = UIApplication.shared.applicationState.rawValue
        // Battery monitoring is on for the session (`DeviceTelemetry`);
        // level -1 = unknown, logged as -100%. Thermal: 0 nominal … 3
        // critical (iOS throttles the CPU from 2, which stretches `render`).
        let battery = Int((UIDevice.current.batteryLevel * 100).rounded())
        let charging = UIDevice.current.batteryState == .charging || UIDevice.current.batteryState == .full
        let thermal = ProcessInfo.processInfo.thermalState.rawValue
        log.info("frame tick #\(self.frameIndex, privacy: .public) (appState=\(state, privacy: .public)), render avg \(self.renderSumMs / max(1, self.renderedFrames), privacy: .public) max \(self.renderMaxMs, privacy: .public) ms (\(self.stageSums.average(over: self.renderedFrames), privacy: .public)), reused \(self.reusedFrames, privacy: .public)/\(frames, privacy: .public), main max \(self.mainMaxUs, privacy: .public) µs, tick late max \(self.tickLateMaxMs, privacy: .public) ms, skipped \(self.slotsSkipped, privacy: .public), battery \(battery, privacy: .public)%\(charging ? " charging" : "", privacy: .public), thermal \(thermal, privacy: .public) (\(Self.buildConfig, privacy: .public))")
        renderSumMs = 0; renderMaxMs = 0; renderedFrames = 0; reusedFrames = 0; mainMaxUs = 0; tickLateMaxMs = 0; slotsSkipped = 0
        stageSums = RenderStages()
    }

    /// Everything this frame's draw code reads, copied on the main actor:
    /// values, copy-on-write arrays, a `RouteTileSnapshot` per tile cache.
    private func makeFrame() -> MapFrame {
        let f = MapFrame(scratch: renderScratch, log: log)
        f.frameSize = frameSize
        f.pixelBufferPool = pixelBufferPool
        f.lastFix = shownFix
        f.lastHeading = lastHeading
        f.routePolylineCoords = routePolylineCoords
        f.fullRouteCoords = fullRouteCoords
        f.waypointDots = waypointDots
        f.waypointFirstNumber = waypointFirstNumber
        f.followingTrack = followingTrack
        f.trackBackLine = trackBackLine
        f.traveledCoords = traveledCoords
        if let shown = shownFix?.coordinate {
            f.traveledCoords = RiderGlide.breadcrumb(traveledCoords, endingAt: shown,
                                                     last: lastFix?.coordinate, previous: previousFix?.coordinate)
        }
        f.routeAheadCoords = routeAheadCoords
        f.alternativeRoutes = alternativeRoutes
        f.navOverlayState = navOverlayState
        f.rideProgress = rideProgress
        f.weatherAlert = weatherAlert
        f.weatherImperial = weatherImperial
        f.activeNotice = activeNotice
        f.speedCameras = speedCameras
        f.roadHazards = roadHazards
        f.currentLimitKmh = currentLimitKmh
        f.isOverSpeedLimit = isOverSpeedLimit
        f.speedLimitMode = speedLimitMode
        f.speedLimitToleranceKmh = speedLimitToleranceKmh
        f.speedLimitImperial = speedLimitImperial
        f.speedSection = speedSection
        f.routeTileCache = routeTileCache.map { RouteTileSnapshot($0) }
        f.coarseTileCache = coarseTileCache.map { RouteTileSnapshot($0) }
        f.fineTileCache = fineTileCache.map { RouteTileSnapshot($0) }
        f.coarsePositionCache = coarsePositionCache.map { RouteTileSnapshot($0) }
        f.finePositionCache = finePositionCache.map { RouteTileSnapshot($0) }
        f.activeLayer = activeLayer
        f.lastTileHintIndex = lastTileHintIndex
        f.drawnSource = drawnSource
        f.coarseBakeInFlight = coarseBakeInFlight
        f.coarseBakeStarts = coarseTileCache == nil && !coarseBakeInFlight && routeTileCache != nil
            && !pendingRebakeInFlight && currentRoute != nil      // = `ensureCoarseLayer`'s guard
        f.currentStyle = currentStyle
        f.currentZoom = currentZoom
        f.userZoomBias = userZoomBias
        f.zoomOsd = zoomOsd
        f.bottomRow = bottomRow
        f.perspectiveEnabled = perspectiveEnabled
        f.displayedTilt = displayedTilt
        f.tiltCapped = tiltCapped
        return f
    }

    /// The main-actor half of a rendered frame: keep the state it advanced,
    /// start the bakes it asked for. `epoch`, `notice` and `osd` are what
    /// the frame was taken from, so a change made while it rendered is not
    /// overwritten.
    private func apply(_ f: MapFrame, epoch: Int, notice: Date?, osd: Date?) {
        drawnSource = f.drawnSource
        tiltCapped = f.tiltCapped
        if perspectiveEnabled { displayedTilt = f.displayedTilt }   // turned off meanwhile: stays 0
        // Expired during the frame, unless a new one was shown meanwhile.
        if f.activeNotice == nil, activeNotice?.expiresAt == notice { activeNotice = nil }
        if f.zoomOsd == nil, zoomOsd?.until == osd { zoomOsd = nil }
        // A cache installed meanwhile reset the layer / hint for its own tiles,
        // and the bakes below were asked for against the old caches (e.g. a
        // z=16 position tile the new fine layer makes redundant). The next
        // frame, 250 ms on, asks again against the new ones.
        guard tileInstallEpoch == epoch else { return }
        activeLayer = f.activeLayer
        lastTileHintIndex = f.lastTileHintIndex
        // Only `positionCache` below sets it, so nil here = dropped by the frame.
        if f.coarsePositionCache == nil { coarsePositionCache = nil }
        if f.wantsCoarseLayer { ensureCoarseLayer() }
        if let coord = f.positionFallbackNear { ensurePositionFallbackTile(near: coord) }
        for r in f.positionCacheRequests { _ = positionCache(zoom: r.zoom, rider: r.rider) }
    }
}

// MARK: - Frame snapshot (rendered off the main actor)

/// Buffers reused from frame to frame. Owned by `MapViewSource` and touched
/// only on its serial `queue` (`MapFrame.render`, `stop()`), so two frames
/// never use them at once.
nonisolated final class RenderScratch: @unchecked Sendable {
    /// Reused buffer for the lines on the tilted map (`DashPerspective.groundSize`).
    var groundContext: CGContext?
    /// The map bitmaps on the last tilted frame.
    var sheets: [MapSheet] = []
    /// Reused blur scratch for the sky band (`DashPerspective.applySky`).
    var skyScratch: [UInt8] = []
    /// Names on the last frame (`drawMapLabels`).
    var shownLabels: Set<MapLabel> = []
    /// Those of them moved off a sign.
    var movedLabels: Set<MapLabel> = []
}

/// Where the render time of a frame went, in seconds, for the logs. The rest
/// of a tilted frame is what is drawn on the finished map: names, markers,
/// pills. On the flat map only `tiles` is measured, so the lines are in the
/// rest too.
nonisolated struct RenderStages: Sendable {
    /// The map bitmaps: decoding a new one for the tilted map, on the flat
    /// one turning and scaling it into place.
    var tiles = 0.0
    /// Everything else before the warp: clearing the buffers, choosing the
    /// tiles, the route lines, the puck.
    var lines = 0.0
    /// Map and lines through the camera into the frame.
    var warp = 0.0
    var sky = 0.0

    mutating func add(_ other: RenderStages) {
        tiles += other.tiles; lines += other.lines; warp += other.warp; sky += other.sky
    }

    func average(over frames: Int) -> String {
        let ms = { (sum: Double) in Int((sum * 1000 / Double(max(1, frames))).rounded()) }
        return "tiles \(ms(tiles)) lines \(ms(lines)) warp \(ms(warp)) sky \(ms(sky))"
    }
}

/// One dash frame: a copy of everything the draw code reads, taken on the
/// main actor (`MapViewSource.makeFrame`), rendered on `MapViewSource.queue`
/// (`render()`) and read back on the main actor (`MapViewSource.apply`).
/// The draw code lives in the `MapFrame` extensions below and finds this
/// state under the names it has on `MapViewSource`. What a frame changes
/// (layer, tilt, tile hint, drawn source, an expired notice / zoom OSD)
/// changes here; the bakes it asks for are only recorded (the seams at the
/// end). Nothing off the main actor touches `MapViewSource` or starts a bake.
/// `@unchecked Sendable`: a fresh instance per frame, used by one thread at
/// a time (handed over by the dispatch and the continuation); its reference
/// members are immutable (CGImage / UIImage / CGColor, `RouteTileSnapshot`)
/// or thread-safe (CVPixelBufferPool, Logger, NSCache).
nonisolated final class MapFrame: @unchecked Sendable {
    typealias TileLayer = MapViewSource.TileLayer
    static let coarseLayerZoom = MapViewSource.coarseLayerZoom
    static let fineLayerZoom = MapViewSource.fineLayerZoom
    static let fineEdge = MapViewSource.fineEdge
    static let layerMargin = MapViewSource.layerMargin

    let scratch: RenderScratch
    let log: Logger

    init(scratch: RenderScratch, log: Logger) {
        self.scratch = scratch
        self.log = log
    }

    // Copies of the `MapViewSource` state of the same name (`makeFrame`).
    var frameSize = CGSize.zero
    var pixelBufferPool: CVPixelBufferPool?
    var lastFix: Fix?
    var lastHeading: CLLocationDirection = 0
    var routePolylineCoords: [CLLocationCoordinate2D] = []
    var fullRouteCoords: [CLLocationCoordinate2D] = []
    var waypointDots: [CLLocationCoordinate2D] = []
    var waypointFirstNumber = 1
    var followingTrack = false
    var trackBackLine: (target: CLLocationCoordinate2D, label: String)?
    var traveledCoords: [CLLocationCoordinate2D] = []
    var routeAheadCoords: [CLLocationCoordinate2D] = []
    var alternativeRoutes: [AlternativeRouteRender] = []
    var navOverlayState: MapViewSource.NavOverlayState?
    var rideProgress: MapViewSource.RideProgress?
    var weatherAlert: WeatherAlert?
    var weatherImperial = false
    var activeNotice: (notice: DashNotice, expiresAt: Date)?
    var speedCameras: [SpeedCamera] = []
    var roadHazards: [RoadHazard] = []
    var currentLimitKmh: Int?
    var isOverSpeedLimit = false
    var speedLimitMode = ""
    var speedLimitToleranceKmh: Double = 0
    var speedLimitImperial = false
    var speedSection: SpeedSectionTracker.Reading?
    var routeTileCache: RouteTileSnapshot?
    var coarseTileCache: RouteTileSnapshot?
    var fineTileCache: RouteTileSnapshot?
    var coarsePositionCache: RouteTileSnapshot?
    var finePositionCache: RouteTileSnapshot?
    var activeLayer: TileLayer = .base
    var lastTileHintIndex = 0
    var drawnSource = ""
    var coarseBakeInFlight = false
    /// `MapViewSource.ensureCoarseLayer()` would start a bake (its guard).
    var coarseBakeStarts = false
    var currentStyle: MapStyle = .light
    var currentZoom: CGFloat = 1
    var userZoomBias: CGFloat = 1
    var zoomOsd: (symbol: String, until: Date, atLimit: Bool)?
    var bottomRow: DashNavSettings.BottomRow = .progress
    var perspectiveEnabled = false
    var displayedTilt: Double = 0
    var tiltCapped = false

    // Results for the main actor.
    var buffer: CVPixelBuffer?
    /// The render alone, for the `render avg/max` and slow-frame logs.
    var renderMs = 0
    var wantsCoarseLayer = false
    var positionFallbackNear: CLLocationCoordinate2D?
    var positionCacheRequests: [(zoom: Int, rider: CLLocationCoordinate2D)] = []

    private var renderStartedAt: CFTimeInterval = 0
    var stages = RenderStages()
    fileprivate func noteSource(_ source: String) {
        guard source != drawnSource else { return }
        drawnSource = source
        log.info("Map source: \(source, privacy: .public)")
    }

    /// This frame's map target when tilted; nil = draw straight into the frame.
    var activeGround: CGContext?
    /// This frame's camera, set once the ground is warped; nil = flat.
    /// Geo-anchored markers project through it (`screenPoint`).
    private var framePerspective: DashPerspective?

    /// Puck position on the dash frame (the forward-bias anchor).
    private var puckCenter: CGPoint {
        CGPoint(x: frameSize.width / 2, y: frameSize.height / 2 + frameSize.height * forwardBiasFraction)
    }
    /// Where the flat map's puck sits in the buffer it is drawn into.
    private var mapAnchor: CGPoint { activeGround == nil ? puckCenter : DashPerspective.groundAnchor }
    /// Size of the buffer the flat map is drawn into.
    private var mapCanvasSize: CGSize { activeGround == nil ? frameSize : DashPerspective.groundSize }

    /// Vertical offset of the user puck from the geometric centre of
    /// the frame, expressed as a fraction of the frame height. Positive
    /// values push the puck *down* on the dash screen, which exposes
    /// more map ahead of the rider. 0.0 = dead-center (legacy behaviour);
    /// 0.28 ≈ puck at 78% from the top, 22% above the bottom edge.
    ///
    /// Authority: rider feedback from real-bike runs 2026-06 ("shift the
    /// current position a bit lower toward the bottom edge", then "still
    /// too high, push it further down so we see more ahead"). Capped at
    /// ~0.30 — beyond that the puck feels like it's falling off the
    /// bottom and the rider loses the sense of where they are.
    private let forwardBiasFraction: CGFloat = 0.28

    /// Scale factor for the user puck (blue dot + chevron). 1.0 = the
    /// original 28 px ring. Bumped to make the rider's position pop more
    /// against a busier, more-zoomed-in city map (2026-06 rider feedback:
    /// "make the chevron a touch bigger so it's easier to spot"). Bumped
    /// again 1.35 → 1.7 on a follow-up request to enlarge the position
    /// chevron further so it's unmistakable at a glance on the bike dash.
    private let puckScale: CGFloat = 1.7

    /// Most the 3D tilt climbs in one frame (`tiltCandidate`).
    private let tiltStepUp: Double = 2               // 8°/s at 4 fps

    /// On-screen thickness (px) of the drawn route polyline, held CONSTANT
    /// across zoom levels. The line is stroked inside the `currentZoom`
    /// scale, so each draw path divides this by `currentZoom` to cancel
    /// the scale out. Bumped 5 → 7 px on rider feedback ("make the route a
    /// bit thicker so it's easier to follow on the map") — still well under
    /// the old fixed width 8 that rendered "as thick as the road" at city
    /// zoom, but with a clearer, more legible track.
    private let routeLineScreenPx: CGFloat = 7.0

    /// On-screen width (px) of the dark/white casing stroked UNDER the
    /// route line, both sides combined. Total casing width = routeLineScreenPx +
    /// routeCasingScreenPx. Also divided by `currentZoom` at the draw site
    /// so it stays constant on screen. 4.0 → ~2 px of casing peeking out
    /// on each side of the blue line (rider feedback 2026-08: "obtáhnout
    /// tenkou černou linkou aby víc vynikla").
    private let routeCasingScreenPx: CGFloat = 4.0

    /// Turn arrow drawn ON the route line at the upcoming maneuver
    /// (Google-Maps style, rider request 11/2026). Screen px, divided by
    /// the zoom at the draw site like the route line. It follows the
    /// route's own shape from `before` px ahead of the node to `after` px
    /// past it, so a roundabout arrow bends round the ring.
    private let routeArrowBeforePx: CGFloat = 45
    private let routeArrowAfterPx: CGFloat = 40
    /// ponytail: one fixed length for every roundabout; MapKit's node may be
    /// the entry, so this has to reach round to a typical exit. Tune on a ride.
    private let routeArrowAfterRoundaboutPx: CGFloat = 80
    private let routeArrowShaftPx: CGFloat = 6.5
    private let routeArrowOutlinePx: CGFloat = 1.75   // each side
    private let routeArrowHeadLengthPx: CGFloat = 13
    private let routeArrowHeadWidthPx: CGFloat = 21
    /// White with a dark outline: reads on the blue line in both palettes.
    private let routeArrowFill = CGColor(red: 1, green: 1, blue: 1, alpha: 1)
    private let routeArrowOutline = CGColor(red: 0.08, green: 0.12, blue: 0.18, alpha: 1)

    /// Pick the quality layer for an effective zoom (currentZoom ×
    /// userZoomBias), with hysteresis around the band edges so a zoom
    /// parked on a threshold doesn't flip-flop every frame. Returns the
    /// wanted layer; `activeTileCache` falls back to base when that
    /// sibling layer isn't baked yet.
    private func selectLayer(forEffectiveZoom z: CGFloat) -> TileLayer {
        // Nominal band edges. Chosen so each layer FULLY covers the dash
        // frame across its whole band (verified in test_composite_coverage
        // per layer): coarse z=13 covers the wide zoom-out AND overlaps up
        // into the base band (base z=15 only fully covers the frame from
        // ~0.77× out, so the coarse→base handoff sits at 0.85 where BOTH
        // cover it. Fine z=16 (gridSide 7) fully covers the frame from ~1.07× in
        // (verified test_composite_coverage per layer); base covers to ~2.0×.
        // The fine edge sits at `fineEdge` (1.4 ≈ √2, where z=16 drawn
        // smaller and z=15 drawn larger err equally): below it z=16 would be
        // minified to 0.54–0.7× (labels at ~half size, aliased thin lines,
        // #257 audit), above it z=15 would be upscaled. That puts z=16 on
        // from standstill to ~65 km/h and z=15 above.
        let coarseEdge: CGFloat = 0.85
        let fineEdge = Self.fineEdge
        let margin = Self.layerMargin

        switch activeLayer {
        case .coarse:
            // Stay coarse until we climb well past the edge, OR the manual
            // zoom-out that asked for coarse has fully reverted and base
            // covers the frame again. Coarse only exists for the joystick
            // zoom-out: autozoom alone never goes below 0.8, but above
            // ~116 km/h it settles under the `coarseEdge + margin` exit
            // (0.93), so without the neutral-bias exit a single LEFT press
            // on a highway left the rider on 3-4x upscaled z=13 tiles
            // ("roads like a splash of paint", field report 9/2026) until
            // they zoomed back in. The hysteresis still holds while a
            // manual bias is active, so the layer can't flicker then.
            if z > coarseEdge + margin || (userZoomBias >= 1.0 && z >= coarseEdge - margin) {
                activeLayer = (z >= fineEdge ? .fine : .base)
            }
        case .base:
            if z < coarseEdge - margin { activeLayer = .coarse }
            else if z > fineEdge + margin { activeLayer = .fine }
        case .fine:
            if z < fineEdge - margin { activeLayer = (z <= coarseEdge ? .coarse : .base) }
        }
        return activeLayer
    }

    /// The cache instance to render from for the current effective zoom.
    /// Falls back to the base layer whenever the preferred sibling layer
    /// hasn't been built yet (or its bake is still in flight), so the
    /// rider never loses the map while a layer warms up.
    private func activeTileCache(forEffectiveZoom z: CGFloat) -> RouteTileSnapshot? {
        switch selectLayer(forEffectiveZoom: z) {
        case .coarse:
            if let coarse = coarseTileCache { return coarse }
            ensureCoarseLayer()
            return routeTileCache
        case .base:   return routeTileCache
        case .fine:   return fineTileCache ?? routeTileCache
        }
    }

    /// Current effective zoom for layer selection. `currentZoom` already
    /// folds in the manual bias (it lerps toward `targetZoom = speedZoom ×
    /// maneuverBoost × userZoomBias`), so we must NOT multiply by
    /// userZoomBias again here — that would double-count the bias and pick
    /// the wrong layer.
    private var effectiveZoom: CGFloat { currentZoom }

    /// The coordinates the route-line draw should stroke: the full trip if
    /// available, else the active-leg polyline (legacy / single-dest).
    fileprivate var routeDrawCoords: [CLLocationCoordinate2D] {
        fullRouteCoords.isEmpty ? routePolylineCoords : fullRouteCoords
    }

    /// Fill of the route line: blue, or the track colour for a followed
    /// track, so a track never reads as road navigation.
    fileprivate var routeFillColor: CGColor {
        followingTrack ? currentStyle.trackLineColor : currentStyle.routeLineColor
    }

    /// Runs on `MapViewSource.queue`.
    func render() {
        let t0 = CACurrentMediaTime()
        buffer = renderMapViewToPixelBuffer()
        renderMs = Int((CACurrentMediaTime() - t0) * 1000)
    }

    // Seams: the bakes the draw code asks for, under the names it calls on
    // `MapViewSource`, which starts them after the frame (`apply`). A bake
    // starts a frame late; they are async anyway.

    /// Marks the coarse bake in flight for the rest of the frame when
    /// `MapViewSource.ensureCoarseLayer()` will start one, as that call did.
    func ensureCoarseLayer() {
        wantsCoarseLayer = true
        if coarseBakeStarts { coarseBakeInFlight = true }
    }

    func ensurePositionFallbackTile(near coord: CLLocationCoordinate2D) {
        positionFallbackNear = coord
    }

    /// `MapViewSource.positionCache(zoom:rider:)`'s cache if it is in the
    /// palette that keeps it; otherwise main swaps in an empty one, which
    /// has no tile either.
    func positionCache(zoom: Int, rider: CLLocationCoordinate2D) -> RouteTileSnapshot? {
        positionCacheRequests.append((zoom, rider))
        let cache = zoom == Self.fineLayerZoom ? finePositionCache : coarsePositionCache
        return cache?.style == (routeTileCache?.style ?? currentStyle) ? cache : nil
    }
}

nonisolated extension MapFrame {
    private func renderMapViewToPixelBuffer() -> CVPixelBuffer? {
        renderStartedAt = CACurrentMediaTime()
        guard let pool = pixelBufferPool else { return nil }
        var pb: CVPixelBuffer?
        let r = CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pb)
        guard r == kCVReturnSuccess, let buffer = pb else { return nil }

        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }

        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return nil }
        let bytesPerRow = CVPixelBufferGetBytesPerRow(buffer)

        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedFirst.rawValue |
                         CGBitmapInfo.byteOrder32Little.rawValue

        guard let ctx = CGContext(
            data: base,
            width: Int(frameSize.width),
            height: Int(frameSize.height),
            bitsPerComponent: 8,
            bytesPerRow: bytesPerRow,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else { return nil }

        // Frame clear colour comes from the active style so the corners
        // outside the rotated tile composite don't glare (near-black on
        // both palettes; dark style is a touch cooler/darker).
        ctx.setFillColor(currentStyle.voidColor)
        ctx.fill(CGRect(x: 0, y: 0, width: frameSize.width, height: frameSize.height))
        // The tile draw rotates and scales: filter it properly (the default
        // aliases on the minified draws).
        ctx.interpolationQuality = .high

        // CGContext for CVPixelBuffer has origin at bottom-left;
        // CALayer/UIImage expect top-left. Flip the Y axis once.
        ctx.translateBy(x: 0, y: frameSize.height)
        ctx.scaleBy(x: 1, y: -1)

        // 3D: the map branch below draws its lines flat into the ground
        // buffer; map and lines get into this frame through the camera
        // (`compositePerspective`); markers and
        // the fixed overlays still draw here, on the frame.
        activeGround = perspectiveEnabled ? beginGroundFrame() : nil
        if activeGround == nil { scratch.sheets = [] }
        framePerspective = nil

        // Unified FG + BG path: always composite from the pre-rendered
        // tile cache (built when navigation starts) — works FG and BG
        // since it's pure CGContext, no MapKit live render.
        if routeTileCache != nil {
            drawTileCacheFrame(into: ctx)
        } else {
            // Pre-navigation / no cache — vector-only on the style's background.
            drawVectorOnlyFrame(into: ctx)
        }

        // Weather alert pill — bottom-right, transform-independent (drawn in
        // the flat outer ctx so it sits in a fixed screen spot regardless of
        // map rotation/zoom). Placed AFTER the map branch so it overlays the
        // tiles; a label too wide to fit beside the heading puck switches to
        // its short hazard name.
        // No-op when `weatherAlert == nil` (clear weather).
        drawWeatherAlert(into: ctx)

        // Sunset pill — right side, one slot above the weather pill. No-op
        // unless the nav loop set `sunsetText` (Weather alerts on, and civil
        // dusk falls before the final ETA at the predicted position).
        drawSunsetPill(into: ctx)

        // Speed-limit sign — bottom-right corner, transform-independent
        // like the weather pill. Drawn AFTER the weather pill so the sign
        // owns the corner; when both are active the weather pill has
        // already been lifted above the sign (see `drawWeatherAlert`).
        // No-op unless a limit is map-matched and the display mode allows.
        drawSpeedLimitSign(into: ctx)

        // Average-speed section panel — same row as the sign, just left of
        // it. No-op outside a section.
        drawSpeedSectionPanel(into: ctx)

        // Route progress bar — pinned to the BOTTOM EDGE (x 146…436),
        // transform-independent (flat outer ctx) like the pills above.
        // Drawn LAST of the map overlays so it sits on top of the tiles
        // at the very bottom where nothing else lives. No-op when the nav
        // pump hasn't pushed a `rideProgress` (feature off / not nav).
        drawProgressBar(into: ctx)
        // Compass at the bottom edge whenever the bar isn't drawn.
        drawCompassTape(into: ctx)

        // Dash notice ("You've arrived" and friends) — drawn LAST so it sits
        // above every map overlay, centred above the dash's turn card,
        // transform-independent.
        // Self-expiring (time-based); no-op when no notice is active.
        drawNotice(into: ctx)

        // No top-left nav overlay (maneuver glyph + distance + road name)
        // in the stream: turn-by-turn info travels to the dash via the K1G
        // "active-nav" bubble (separate TLV channel).

        return buffer
    }
}

// MARK: - BG render: tile cache composite

nonisolated extension MapFrame {
    /// Draw one BG frame from the pre-rendered tile cache.
    /// Steps: pick nearest tile → rotate context to heading-up →
    /// draw cropped tile → polyline → user dot in the center.
    private func drawTileCacheFrame(into ctx: CGContext) {
        // If we can't yet composite from baked tiles — no GPS fix, or the
        // tile layer isn't ready (still baking, or a slow/failed fetch, e.g.
        // a tester in India on LTE reported "map gone black when starting
        // the route", 8/2026) — do NOT leave the frame on the bare void
        // colour (that's the black screen). Fall back to the vector-only
        // frame so the route line + slate map is always visible.
        guard lastFix != nil else {
            drawVectorOnlyFrame(into: ctx)
            return
        }
        // Pick the quality layer for the current effective zoom. Falls
        // back to base if the preferred sibling layer isn't baked yet.
        let layerBefore = activeLayer
        guard let cache = activeTileCache(forEffectiveZoom: effectiveZoom),
              let fix = lastFix else {
            drawVectorOnlyFrame(into: ctx)
            return
        }
        // A layer switch invalidates the hint index (it points into the
        // previous cache's tiles[]). Reset so nearestTile does a fresh
        // full scan on the new layer rather than trusting a stale hint.
        if activeLayer != layerBefore { lastTileHintIndex = 0 }
        var drawCache = cache
        var picked = cache.nearestTile(to: fix.coordinate, hintIndex: lastTileHintIndex)
        // This layer's own index, also when the base is drawn below: starting
        // over from 0 could pick another tile each frame and flash between
        // the two layers.
        let layerHint = picked?.1 ?? 0
        // Coarse / fine bake no wing rows, so a rider more than ~1.5 km off
        // the route misses there (`nearestTile`) — retry base, whose
        // wings cover off-route. Full scan: the hint indexes the sibling.
        if picked == nil, let base = routeTileCache, base !== cache {
            drawCache = base
            picked = base.nearestTile(to: fix.coordinate, hintIndex: nil)
        }
        // A z=16 tile with holes (still loading): the whole z=15 one instead.
        if activeLayer == .fine, drawCache === cache, let fine = picked?.0, !fine.missing.isEmpty,
           let base = routeTileCache, base !== cache,
           let whole = base.nearestTile(to: fix.coordinate), whole.0.missing.isEmpty {
            drawCache = base
            picked = whole
        }
        guard let (refTile, idx) = picked else {
            // Off the baked route corridor (wrong turn + reroute pending,
            // or a deliberate detour). Don't drop straight to the bare
            // vector fallback — try a position-anchored rescue tile first
            // so the rider keeps real map context under the route line.
            drawOffCorridorFallbackFrame(into: ctx)
            return
        }
        // A base index is no hint for the active sibling layer.
        lastTileHintIndex = layerHint

        // ── HARD INVARIANT: the drawn tile must actually contain the rider ──
        //
        // `drawProjectedTile` positions the tile bitmap by the delta between
        // the tile's own geographic centre and the live GPS fix, so a tile
        // whose centre is far away doesn't put the puck in the wrong place —
        // it slides the map out from under the puck, which is what the rider
        // saw as "my position jumped several km ahead" (field report 8/2026).
        //
        // Everything upstream that picks a tile is heuristic: `nearestTile`
        // takes an argmin with a hint index, and the anchor snapping that
        // decides which tiles even exist is itself a nearest-match. Both can
        // be wrong where a route passes near itself. Rather than trust every
        // one of those heuristics forever, assert the property we actually
        // care about right where it matters — at draw time, against the
        // drawn rider position (the GPS fix, or `RiderGlide`'s position at
        // most 150 m behind it), which no tile heuristic can corrupt.
        //
        // On violation: discard the tile and fall through to the
        // position-anchored rescue path, which bakes a tile centred on the
        // ACTUAL fix. That is the "hard jump back to the correct position"
        // behaviour — the map snaps to where the rider really is instead of
        // continuing to render a plausible-looking but wrong location.
        let tileDistance = PolylineMath.haversine(fix.coordinate, refTile.center)
        if tileDistance > RouteTileCache.maxTileCentreDistance {
            log.error("Tile centre \(Int(tileDistance), privacy: .public) m from rider (limit \(Int(RouteTileCache.maxTileCentreDistance), privacy: .public) m) — rejecting and re-anchoring on the fix")
            // Stale hint would very likely re-pick the same bad tile next
            // frame; force a full rescan.
            lastTileHintIndex = 0
            drawOffCorridorFallbackFrame(into: ctx)
            return
        }

        // NOTE: heading/zoom lerps are advanced once per tick in
        // `tickOnMain`. Do NOT re-run them here or a rendered frame would
        // step the animation twice.

        // Each baked base-layer tile is already a 5×5 OSM grid stitch (the
        // coarse / fine layers are 7×7 at z=13 / z=16) — a
        // 1280×1280 px composite covering ~3.9 km on a side at z=15
        // (mpp ≈ 3.07 m/px at 50°N × 1280 ≈ 3930 m). That single bitmap
        // is wider than the dash frame at every zoom level we use, AND
        // gridSide is odd so the painted area is symmetric about the
        // centre — so drawing the centre tile alone fully covers the
        // visible area with no black wedge at the frame edge.
        //
        // The old "draw nearest ±2" was inherited from the
        // MKMapSnapshotter era where each tile was a small clamp
        // and the renderer had to mosaic neighbours. With OSM stitches
        // those neighbours OVERLAP each other (anchor stride = 700 m,
        // tile span = ~3.9 km → ~82 % overlap) and stack on top with
        // slightly different lat-dependent pxPerDeg → visible seams
        // and a smeared composite. Single-tile draw is correct here.
        guard let cg = drawCache.image(for: refTile, atIndex: idx)?.cgImage else {
            // Decode failed — better a vector frame than a blank one.
            drawVectorOnlyFrame(into: ctx)
            return
        }
        // The zoom asks for z=16 / z=13 but no route tile of that layer is
        // here, or a z=16 one with holes (the fine layer is not rebuilt after a reroute or leg change,
        // a layer is still baking, or it missed): the tile around the
        // rider, the route's own tiles under it in 3D.
        if drawCache === routeTileCache, let (layerTile, layerImage) = positionLayerTile(rider: fix.coordinate) {
            noteSource("rider z=\(layerTile.osmZoom)")
            drawProjectedTile(layerTile, image: layerImage, riderCoord: fix.coordinate, into: ctx,
                              underlays: perspectiveUnderlays(main: layerTile, rider: fix.coordinate,
                                                              excluding: nil))
            return
        }
        noteSource("route z=\(refTile.osmZoom)")
        drawProjectedTile(refTile, image: cg, riderCoord: fix.coordinate, into: ctx,
                          underlays: perspectiveUnderlays(main: refTile, rider: fix.coordinate,
                                                          excluding: drawCache))
    }

    /// Off-corridor rescue frame. Reached when the rider has left the
    /// baked route corridor (`nearestTile` missed) — after a wrong turn
    /// while a reroute is still computing (or failed), or on a deliberate
    /// detour. Instead of dropping straight to the bare vector fallback,
    /// draw a real OSM map baked around the drawn rider position, so
    /// they keep genuine map context under the route line.
    ///
    /// Degradation ladder: this sits BETWEEN the corridor tile and the
    /// vector-only frame —
    ///   1. corridor tile   (drawTileCacheFrame → nearestTile hit)
    ///   2. position tile    (THIS — off-corridor, map still available)
    ///   3. vector-only      (drawVectorOnlyFrame — no covering tile yet
    ///                        or fully offline)
    ///
    /// The bake is fire-and-forget: if no covering position tile exists
    /// yet we kick one off and draw vector-only THIS frame; the tile
    /// appears on a later frame once it's baked. No blank wait, no
    /// blocking the render loop. On-route this whole path is dormant, so
    /// it costs zero extra OSM fetches during normal navigation.
    private func drawOffCorridorFallbackFrame(into ctx: CGContext) {
        guard let cache = routeTileCache, let fix = lastFix else {
            drawVectorOnlyFrame(into: ctx)
            return
        }
        // Kick a bake if we have no covering tile yet (throttled +
        // coalesced inside the cache; no-op when already covered).
        ensurePositionFallbackTile(near: fix.coordinate)

        var base: (RouteTile, CGImage)?
        if let tile = cache.coveringPositionFallbackTile(for: fix.coordinate),
           let cg = cache.positionFallbackDecodedImage()?.cgImage { base = (tile, cg) }
        // Zoomed in (free ride rests at 1.5–2×), the z=15 tile is upscaled
        // and blurry (#257): the z=16 one instead, the z=15 one under it for
        // the far tilted view. Zoomed out flat, z=13 instead of black
        // wedges past the z=15 tile.
        if let (layerTile, layerImage) = positionLayerTile(rider: fix.coordinate) {
            var under = perspectiveUnderlays(main: layerTile, rider: fix.coordinate, excluding: nil)
            if let base, activeGround != nil,
               !tileCovers(layerTile, rider: fix.coordinate, points: footprint(tilt: tiltCandidate)) {
                under.append(base)
            }
            noteSource("rider z=\(layerTile.osmZoom)")
            drawProjectedTile(layerTile, image: layerImage, riderCoord: fix.coordinate, into: ctx, underlays: under)
            return
        }
        // Draw the covering position tile if we have one, else vector.
        guard let (tile, cg) = base else {
            drawVectorOnlyFrame(into: ctx)
            return
        }
        noteSource("rider z=\(tile.osmZoom)")
        drawProjectedTile(tile, image: cg, riderCoord: fix.coordinate, into: ctx,
                          underlays: perspectiveUnderlays(main: tile, rider: fix.coordinate,
                                                          excluding: nil))
    }

    /// Shared projection + composite for a SINGLE stitched tile centred
    /// near the rider. Used by BOTH the on-corridor path
    /// (`drawTileCacheFrame`) and the off-corridor rescue path
    /// (`drawOffCorridorFallbackFrame`) so the heading-up rotation, route
    /// polyline, speed cameras and puck are drawn identically in either
    /// case — only the source tile differs.
    ///
    /// `riderCoord` is the projection origin (the rider sits at the puck);
    /// `tile.center` is where the bitmap's midpoint lands geographically.
    private func drawProjectedTile(
        _ tile: RouteTile,
        image cg: CGImage,
        riderCoord: CLLocationCoordinate2D,
        into ctx: CGContext,
        underlays: [(RouteTile, CGImage)] = []
    ) {
        // Pixels-per-degree — analytic Web Mercator values baked into the
        // tile (no probe/measure since the OSM migration). Ground truth
        // for how many ctx-pixels span 1 degree on this bitmap.
        let pxPerDegLon = tile.pxPerDegLon
        let pxPerDegLat = tile.pxPerDegLat

        // Anchor coordinate space on the user — they sit at the origin
        // after rotation; the tile draws offset from that.
        let centerLon = riderCoord.longitude
        let centerLat = riderCoord.latitude

        // ─────────────────────────────────────────────────────────────
        // COORDINATE SYSTEM (Y-DOWN, UIKit convention):
        //   (0,0) = top-left   (W,0) = top-right
        //   (0,H) = bottom-left  y increases DOWNWARD
        //
        // Outer ctx was Y-flipped in renderMapViewToPixelBuffer to give
        // us this top-left origin (matches UIKit drawing). We DO NOT
        // flip again here. The whole drawing path is Y-DOWN.
        //
        // Math conventions in this Y-DOWN frame:
        //   dy = -(lat - centerLat) * pxPerDegLat   (north = -y)
        //   biasPx is ADDED to anchor y                (down = +y)
        //   rotation by -heading puts heading at top   (CW rotation)
        //   ctx.draw(image, in:) renders images upside-down in Y-DOWN;
        //   we use `drawImageUIKit` helper to flip per-call.
        // ─────────────────────────────────────────────────────────────

        // Lines into the ground buffer when tilted, else into the frame.
        let target = activeGround ?? ctx
        // Layer-compensated zoom (see the scale step below); outside the
        // block because the markers after it need it too.
        let drawZoom = drawScale(of: tile)
        do {
            let ctx = target
            ctx.saveGState()
            // Forward bias: anchor the user puck below the geometric centre
            // so more of the road ahead is visible (`mapAnchor`: the frame's
            // puck, or the ground buffer's when tilted).
            ctx.translateBy(x: mapAnchor.x, y: mapAnchor.y)
            // Heading-up rotation. In Y-DOWN ctx, CGContext.rotate(by:)
            // rotates clockwise for positive angles (the Y-flip inverts the
            // usual math CCW-positive convention). To bring the heading
            // direction to the TOP of the frame we rotate the map CCW by
            // `heading` degrees → pass -heading.
            ctx.rotate(by: -lastHeading * .pi / 180)
            // Speed-adaptive zoom (slow lerp; see targetZoom/updateZoom).
            // Applied AFTER rotation so the origin sits at the puck.
            //
            // Layer compensation: `currentZoom` is calibrated for the BASE
            // OSM level (z=15). A coarse (z=13) or fine (z=16) tile has a
            // different pixel-per-metre density, so drawing it at the raw
            // `currentZoom` would render it too small (coarse) or too large
            // (fine). Multiply by 2^(baseZoom - tileZoom) so the on-screen
            // ground scale is identical whichever layer supplied the tile.
            ctx.scaleBy(x: drawZoom, y: drawZoom)

            // Draw the tile shifted by the delta from its own centre to the
            // user's position. Use `tile.center` (the requested centre — and
            // the geographic centre of the rendered image). Tilted, the map
            // doesn't go through the ground buffer (`compositePerspective`).
            if activeGround == nil {
                let tilesAt = CACurrentMediaTime()
                drawImageUIKit(cg, in: tileRect(tile, rider: riderCoord), ctx: ctx)
                stages.tiles = CACurrentMediaTime() - tilesAt
            }

            // Alternative routes (thin), drawn BEFORE the active blue
            // line so the active route always sits on top. Same Y-DOWN
            // projection as the active line below. The ETA bubbles are drawn
            // separately, upright, after restoreGState (see below).
            if !alternativeRoutes.isEmpty {
                let projAlt: (CLLocationCoordinate2D) -> CGPoint = { c in
                    let px =  (c.longitude - centerLon) * pxPerDegLon
                    let py = -(c.latitude  - centerLat) * pxPerDegLat   // Y-DOWN
                    return CGPoint(x: CGFloat(px), y: CGFloat(py))
                }
                ctx.setLineCap(.round)
                ctx.setLineJoin(.round)
                // Slightly thinner than the active route so it reads secondary.
                // Divide by drawZoom (= currentZoom × layerScale) — the stroke
                // is inside the layer-compensated scale, so using currentZoom
                // alone would make the line layerScale× too thick on the coarse
                // layer (a 4× blue blob) and too thin on fine.
                let altW = (routeLineScreenPx - 1.5) / drawZoom
                let paths = alternativeRoutes.filter { $0.coords.count > 1 }.map { alt in
                    let ap = CGMutablePath()
                    ap.addLines(between: alt.coords.map(projAlt))
                    return ap
                }
                // All outlines first, so none crosses another line's fill.
                if let casing = currentStyle.alternativeCasingColor {
                    ctx.setStrokeColor(casing)
                    ctx.setLineWidth(altW + routeCasingScreenPx / drawZoom)
                    for ap in paths { ctx.addPath(ap); ctx.strokePath() }
                }
                ctx.setStrokeColor(currentStyle.alternativeLineColor)
                ctx.setLineWidth(altW)
                for ap in paths { ctx.addPath(ap); ctx.strokePath() }
            }

            // Draw the route polyline in the same Y-DOWN coordinate space.
            // Off-corridor this still draws the (now-distant) route line so
            // the rider can see which way to get back to it. Uses the FULL
            // trip geometry when available (setFullRoute) so the line spans
            // the whole route, not just the leg up to the next waypoint.
            let drawCoords = routeDrawCoords
            if !drawCoords.isEmpty {
                // Project a coord into this frame's Y-DOWN pixel space.
                let project: (CLLocationCoordinate2D) -> CGPoint = { c in
                    let px =  (c.longitude - centerLon) * pxPerDegLon
                    let py = -(c.latitude  - centerLat) * pxPerDegLat   // Y-DOWN
                    return CGPoint(x: CGFloat(px), y: CGFloat(py))
                }
                // Build the path once, reuse for casing + fill.
                let path = CGMutablePath()
                var first = true
                for c in drawCoords {
                    let pt = project(c)
                    if first { path.move(to: pt); first = false }
                    else { path.addLine(to: pt) }
                }
                ctx.setLineCap(.round)
                ctx.setLineJoin(.round)
                // The line is stroked INSIDE the drawZoom scale (currentZoom ×
                // layerScale), so the width must divide by drawZoom, not just
                // currentZoom — otherwise on the coarse layer (layerScale 4) the
                // route rendered as a giant blue blob covering the map, and on
                // fine it vanished. Divide by drawZoom for a constant on-screen
                // width regardless of zoom AND which quality layer is active.
                let lineW = routeLineScreenPx / drawZoom
                // 1. Casing UNDER the line — dark on Light, white on Dark —
                //    so the blue route pops against busy map content (rider
                //    feedback 2026-08). ~4 px wider on screen than the fill.
                //    On Dark also under ridden road that is off the route
                //    (after a reroute), where the near-black line needs it.
                //    One stroke for both: the casing is translucent.
                let ridden = CGMutablePath()
                if traveledCoords.count > 1 { ridden.addLines(between: traveledCoords.map(project)) }
                ctx.addPath(path)
                if currentStyle.palette == .dark { ctx.addPath(ridden) }
                ctx.setStrokeColor(currentStyle.routeCasingColor)
                ctx.setLineWidth(lineW + routeCasingScreenPx / drawZoom)
                ctx.strokePath()
                // 2. Blue route fill on top (a followed track: track colour).
                ctx.addPath(path)
                ctx.setStrokeColor(routeFillColor)
                ctx.setLineWidth(lineW)
                ctx.strokePath()

                // 3. Travelled breadcrumb ("already ridden") OVER the blue —
                //    progress-bar look: the covered stretch reads "done",
                //    the road ahead stays blue. Blue route-ahead is repainted on
                //    top next (step 4) so an out-and-back's upcoming retrace wins
                //    back the blue. Same Y-DOWN projection + width as the fill.
                if !ridden.isEmpty {
                    ctx.addPath(ridden)
                    ctx.setStrokeColor(currentStyle.traveledLineColor)
                    ctx.setLineWidth(lineW)
                    ctx.strokePath()
                }

                // 4. Route AHEAD in blue, OVER the travelled line. On an
                //    out-and-back the road ahead retraces an already-ridden
                //    segment; repainting the still-to-ride slice blue keeps
                //    it reading as "upcoming", not "done". No-op off an out-and-back
                //    (ahead doesn't overlap travelled).
                if routeAheadCoords.count > 1 {
                    let ap = CGMutablePath()
                    var firstA = true
                    for c in routeAheadCoords {
                        let pt = project(c)
                        if firstA { ap.move(to: pt); firstA = false }
                        else { ap.addLine(to: pt) }
                    }
                    ctx.addPath(ap)
                    ctx.setStrokeColor(currentStyle.routeLineColor)
                    ctx.setLineWidth(lineW)
                    ctx.strokePath()
                }
                // 5. Turn arrow on the route at the upcoming maneuver.
                drawRouteArrow(into: ctx, zoom: drawZoom, project: project)
                // Via-stop pins are NOT drawn here — they must be upright +
                // constant-size, so they're rendered geo-anchored in the outer
                // (un-rotated) ctx below, same as the speed cameras.
            }

            ctx.restoreGState()
        }
        // 3D: puck onto the ground, map and ground into the frame, sky on top.
        // The coarser layers show where the main tile ends, the last one first.
        if activeGround != nil {
            compositePerspective(into: ctx, layers: [(tile, cg)] + underlays.reversed(), rider: riderCoord)
        }

        // Names and road numbers, under every marker and pill.
        drawMapLabels(tile.labels, into: ctx,
                      centerLat: centerLat, centerLon: centerLon,
                      pxPerDegLon: pxPerDegLon, pxPerDegLat: pxPerDegLat,
                      zoom: drawZoom)

        // Speed-camera POI markers — geo-anchored (they move/rotate WITH
        // the map as the rider travels) but drawn upright + constant-size
        // in the outer ctx so the camera glyph is always readable. Drawn
        // after the map/route restoreGState, before the puck so the user's
        // position stays on top. Projection params captured from this
        // tile-cache frame above.
        drawSpeedCameras(into: ctx,
                         centerLat: centerLat, centerLon: centerLon,
                         pxPerDegLon: pxPerDegLon, pxPerDegLat: pxPerDegLat,
                         zoom: drawZoom)

        // Via-stop waypoint pins — geo-anchored like the cameras but drawn
        // upright + constant-size in the outer ctx so the pin glyph always
        // stands vertical regardless of map rotation/zoom.
        drawWaypointPins(into: ctx,
                         centerLat: centerLat, centerLon: centerLon,
                         pxPerDegLon: pxPerDegLon, pxPerDegLat: pxPerDegLat,
                         zoom: drawZoom)
        drawTrackMarks(into: ctx,
                       centerLat: centerLat, centerLon: centerLon,
                       pxPerDegLon: pxPerDegLon, pxPerDegLat: pxPerDegLat,
                       zoom: drawZoom)

        // ETA-delta bubbles for the alternative routes — on each alt's line
        // just past its fork, drawn upright + constant size in
        // the flat outer ctx (same projection trick as the cameras).
        drawAlternativeBubbles(into: ctx,
                               centerLat: centerLat, centerLon: centerLon,
                               pxPerDegLon: pxPerDegLon, pxPerDegLat: pxPerDegLat,
                               zoom: drawZoom)

        // Draw user direction arrow in the center. The map is rotated
        // heading-up, so the arrow always points toward the top of the
        // frame (= direction of travel). Drawn AFTER restoreGState so
        // it's not affected by tile rotation; uses a local Y-flip so
        // "tip up" matches screen-up regardless of the outer ctx's
        // bottom-left vs top-left origin (CVPixelBuffer rows go top→
        // bottom, so we flip locally to draw in intuitive "tip = +y").
        // Tilted, it was drawn onto the ground and warped with the map.
        if activeGround == nil { drawHeadingArrow(into: ctx) }
        drawZoomOsd(into: ctx)
    }

    /// Bounding box of the heading puck (outer white ring, radius
    /// 14 × `puckScale`, at the forward-bias anchor), in the outer Y-DOWN
    /// ctx. Fixed overlays keep `overlayClearance` off it.
    private var puckRect: CGRect {
        let r = 14 * puckScale
        let cx = frameSize.width / 2
        let cy = frameSize.height / 2 + frameSize.height * forwardBiasFraction
        return CGRect(x: cx - r, y: cy - r, width: 2 * r, height: 2 * r)
    }

    /// Apple Maps navigation-mode user puck: blue circle with a white
    /// chevron arrow inside. The map is rotated heading-up, so the
    /// chevron always points toward the top of the frame
    /// (= direction of travel).
    private func drawHeadingArrow(into ctx: CGContext, at center: CGPoint? = nil) {
        // Match the forward-bias anchor used in drawTileCacheFrame /
        // drawVectorOnlyFrame so the puck stays put when we fall back
        // to vector-only. Coord system here is Y-DOWN (outer ctx). The
        // tilted view draws it at the ground buffer's anchor instead.
        let c = center ?? puckCenter
        let cx = c.x, cy = c.y

        ctx.saveGState()
        ctx.translateBy(x: cx, y: cy)
        // Local Y-flip so the chevron coords below read naturally
        // (tip at +y = pointing UP on screen). Keeps the original
        // geometry numbers intact even though the outer ctx is Y-DOWN.
        ctx.scaleBy(x: 1, y: -1)
        // Uniform puck enlargement — scales the ring, disc and chevron
        // together so proportions stay identical, just bigger.
        ctx.scaleBy(x: puckScale, y: puckScale)

        // ── White outer ring (acts as a 2 px border around the puck) ──
        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        ctx.fillEllipse(in: CGRect(x: -14, y: -14, width: 28, height: 28))

        // ── Blue circle ──
        ctx.setFillColor(CGColor(red: 0.0, green: 0.48, blue: 1.0, alpha: 1))
        ctx.fillEllipse(in: CGRect(x: -12, y: -12, width: 24, height: 24))

        // ── White chevron inside the blue circle (Apple Maps nav style) ──
        // Tip at top, base near bottom of the circle. Sized to sit cleanly
        // inside the 24 px disc with ~2 px padding.
        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        ctx.beginPath()
        ctx.move(to: CGPoint(x:  0,   y:  8))    // tip
        ctx.addLine(to: CGPoint(x:  7,   y: -7))    // right base
        ctx.addLine(to: CGPoint(x:  0,   y: -3))    // back notch
        ctx.addLine(to: CGPoint(x: -7,   y: -7))    // left base
        ctx.closePath()
        ctx.fillPath()

        ctx.restoreGState()
    }

    /// Transient zoom feedback badge: a small dark disc with a white "+"
    /// (zoom in) or "−" (zoom out) bar glyph, flashed bottom-left for a
    /// moment after a manual LEFT/RIGHT nudge so the rider sees the press
    /// registered. Drawn in the outer Y-DOWN ctx, un-rotated, constant
    /// size. No-op once the flash window has elapsed.
    ///
    /// Glyph is drawn from filled rects (not SF Symbol / text) so it's
    /// deterministic across iOS versions — same discipline as the other
    /// CGContext overlays in this file.
    private func drawZoomOsd(into ctx: CGContext) {
        guard let osd = zoomOsd else { return }
        guard Date() < osd.until else {
            zoomOsd = nil
            return
        }
        let isPlus = osd.symbol == "＋"
        let atLimit = osd.atLimit
        let r: CGFloat = 15
        let ringHalf: CGFloat = 1.3   // half the 2.6-px at-limit ring
        // Bottom-left, tucked against the dash's own turn card (bottom-right
        // of it) and just above the progress bar, with the usual clearance.
        // Same spot in free ride, so it doesn't jump between modes.
        let cy = frameSize.height - Self.progressBarZoneHeight - Self.overlayClearance - r - ringHalf
        let reach = Self.navCardRadius + Self.overlayClearance + r + ringHalf
        let dy = cy - Self.navCardCenter.y
        let cx = Self.navCardCenter.x + (reach * reach - dy * dy).squareRoot()

        // Dark translucent disc, same on both states so the badge keeps its
        // place and palette. The white ring + white glyph match the normal
        // +/− feedback (rider asked to keep the current colours).
        ctx.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: 0.55))
        ctx.fillEllipse(in: CGRect(x: cx - r, y: cy - r, width: 2 * r, height: 2 * r))
        let white = CGColor(red: 1, green: 1, blue: 1, alpha: 1)

        if atLimit {
            // Zoom pinned at the clamp: draw a "no-parking"-style sign — a
            // bold white ring with a single diagonal white bar across it —
            // so the rider sees the zoom won't go any further. Same white
            // palette as the +/− badge, no glyph inside (reads as a traffic
            // prohibition sign rather than a button press).
            ctx.setStrokeColor(white)
            ctx.setLineWidth(2.6)
            ctx.strokeEllipse(in: CGRect(x: cx - r, y: cy - r, width: 2 * r, height: 2 * r))
            let d = r * 0.66   // diagonal half-length (top-left → bottom-right)
            ctx.setLineCap(.round)
            ctx.setLineWidth(3.0)
            ctx.move(to: CGPoint(x: cx - d, y: cy - d))
            ctx.addLine(to: CGPoint(x: cx + d, y: cy + d))
            ctx.strokePath()
            return
        }

        // Normal nudge feedback: thin white ring + white +/− glyph.
        ctx.setStrokeColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.9))
        ctx.setLineWidth(1.5)
        ctx.strokeEllipse(in: CGRect(x: cx - r, y: cy - r, width: 2 * r, height: 2 * r))

        let barLen: CGFloat = 14
        let barThick: CGFloat = 2.6
        ctx.setFillColor(white)
        // Horizontal bar (present for both + and −).
        ctx.fill(CGRect(x: cx - barLen / 2, y: cy - barThick / 2,
                        width: barLen, height: barThick))
        if isPlus {
            // Vertical bar completes the "+".
            ctx.fill(CGRect(x: cx - barThick / 2, y: cy - barLen / 2,
                            width: barThick, height: barLen))
        }
    }

    /// Project each via-stop into the outer (un-rotated) Y-DOWN ctx and
    /// draw an upright, constant-size map pin. Same geo→screen math as
    /// `drawSpeedCameras` so the pin tip sits exactly on the route line.
    /// No-op when there are no via-stops (single-destination trips).
    private func drawWaypointPins(into ctx: CGContext,
                                  centerLat: Double, centerLon: Double,
                                  pxPerDegLon: Double, pxPerDegLat: Double,
                                  zoom: CGFloat) {
        guard !waypointDots.isEmpty else { return }
        let theta = -lastHeading * .pi / 180.0
        let cosT = cos(theta), sinT = sin(theta)
        let z = Double(zoom)
        let w = Double(frameSize.width), h = Double(frameSize.height)
        for (i, wp) in waypointDots.enumerated() {
            let dx = (wp.longitude - centerLon) * pxPerDegLon
            let dy = -(wp.latitude - centerLat) * pxPerDegLat  // Y-DOWN
            let zx = dx * z, zy = dy * z
            let rx = zx * cosT - zy * sinT
            let ry = zx * sinT + zy * cosT
            guard let p = screenPoint(flatX: rx, flatY: ry) else { continue }
            let px = Double(p.x), py = Double(p.y)
            // Cull off-frame pins (margin clears the pin body + tip).
            guard px > -28, px < w + 28, py > -48, py < h + 16 else { continue }
            drawWaypointPin(into: ctx, at: CGPoint(x: px, y: py), number: waypointFirstNumber + i)
        }
    }

    /// Route marks, upright in the outer ctx like the pins: the flag at the
    /// end of any route on the dash (navigation or a followed track), and,
    /// following a track, while the rider is off it a dashed line from the
    /// puck to its nearest point with the distance pill.
    private func drawTrackMarks(into ctx: CGContext,
                                centerLat: Double, centerLon: Double,
                                pxPerDegLon: Double, pxPerDegLat: Double,
                                zoom: CGFloat) {
        let theta = -lastHeading * .pi / 180.0
        let cosT = cos(theta), sinT = sin(theta)
        let z = Double(zoom)
        func flat(_ c: CLLocationCoordinate2D) -> (x: Double, y: Double) {
            let zx = (c.longitude - centerLon) * pxPerDegLon * z
            let zy = -(c.latitude - centerLat) * pxPerDegLat * z   // Y-DOWN
            return (zx * cosT - zy * sinT, zx * sinT + zy * cosT)
        }
        // The flag first: the pill stays readable over it.
        if let last = routeDrawCoords.last {
            let (fx, fy) = flat(last)
            if let p = screenPoint(flatX: fx, flatY: fy),
               p.x > -30, p.x < frameSize.width + 30, p.y > -40, p.y < frameSize.height + 10 {
                drawFinishFlag(into: ctx, at: p)
            }
        }
        if followingTrack, let back = trackBackLine, let rider = screenPoint(flatX: 0, flatY: 0) {
            // The farthest point of the way to the target that still lands
            // on the screen (off the glass is fine, past the 3D horizon is
            // not): bisect the flat vector, so the line's length follows the
            // geometry smoothly instead of jumping with each halving.
            let (fx, fy) = flat(back.target)
            var end = screenPoint(flatX: fx, flatY: fy)
            if end == nil {
                var lo = 0.0, hi = 1.0
                for _ in 0..<12 {
                    let m = (lo + hi) / 2
                    if screenPoint(flatX: fx * m, flatY: fy * m) == nil { hi = m } else { lo = m }
                }
                end = screenPoint(flatX: fx * lo, flatY: fy * lo)
            }
            if let end { drawTrackBackLine(into: ctx, from: rider, to: end, label: back.label) }
        }
    }

    /// Dashed track-coloured line (dark casing) from the puck to `end`, and
    /// the distance pill on it (the alternative-route pill), placed by
    /// `trackBackPillCenter`.
    private func drawTrackBackLine(into ctx: CGContext, from a: CGPoint, to far: CGPoint, label: String) {
        let flen = hypot(far.x - a.x, far.y - a.y)
        guard flen > 1 else { return }
        let size = etaBubbleSize(label)
        // Line length: `trackBackLineMaxPx` plus what the pill covers beyond
        // its height, so the same bit of line shows in every direction (a
        // wide pill hid most of a sideways one). The line points the way,
        // the pill says how far. Straight ahead it is 165 px, below the sky
        // row at full tilt (~174 px from the puck); a wide pill slightly
        // off ahead can end on the sky row (the bisection stops it there).
        let ext = (abs(far.x - a.x) * size.width + abs(far.y - a.y) * size.height) / (2 * flen)
        let f = min(1, (Self.trackBackLineMaxPx + 2 * ext - size.height) / flen)
        let b = CGPoint(x: a.x + (far.x - a.x) * f, y: a.y + (far.y - a.y) * f)
        let len = flen * f
        let ux = (b.x - a.x) / len, uy = (b.y - a.y) / len
        // Clear of the puck ring (in 3D the puck is drawn before this).
        let r = 14 * puckScale + 2
        if len > r {
            let a0 = CGPoint(x: a.x + ux * r, y: a.y + uy * r)
            ctx.saveGState()
            ctx.setLineCap(.butt)
            ctx.setLineDash(phase: 0, lengths: [12, 9])
            ctx.move(to: a0); ctx.addLine(to: b)
            ctx.setStrokeColor(currentStyle.routeCasingColor)
            ctx.setLineWidth(8)
            ctx.strokePath()
            ctx.move(to: a0); ctx.addLine(to: b)
            ctx.setStrokeColor(currentStyle.trackLineColor)
            ctx.setLineWidth(5)
            ctx.strokePath()
            ctx.restoreGState()
        }
        let c = Self.trackBackPillCenter(from: a, to: b, size: size, ring: r, frame: frameSize,
                                         bottomZone: Self.progressBarZoneHeight)
        drawEtaBubble(into: ctx, at: c, label: label, size: size)
    }

    nonisolated fileprivate static let trackBackLineMaxPx: CGFloat = 165

    /// Where the back-line pill goes: along the line at least a gap clear
    /// of the puck ring (its distance from the puck follows its own extent
    /// along the line, so turning the line moves it smoothly), halfway when
    /// the line is longer, in the frame above the bottom row. Where that
    /// still touches the puck ring (a track behind the rider, clamped up off
    /// the bottom row) it slides sideways, only as far as the ring needs,
    /// to the side the line leans to: no jump while the line turns. Straight
    /// behind it flips sides (it can't pass under the puck). On a line
    /// shorter than the pill it can cover the line's end: the pill says how
    /// far, the line only points.
    nonisolated static func trackBackPillCenter(from a: CGPoint, to b: CGPoint, size: CGSize, ring r: CGFloat,
                                    frame: CGSize, bottomZone: CGFloat) -> CGPoint {
        let len = max(hypot(b.x - a.x, b.y - a.y), 1)
        let ux = (b.x - a.x) / len, uy = (b.y - a.y) / len
        let ext = (abs(ux) * size.width + abs(uy) * size.height) / 2   // half the pill along the line
        let d = max(len / 2, r + 10 + ext)
        func clamped(_ p: CGPoint) -> CGPoint {
            CGPoint(x: min(max(p.x, size.width / 2 + 4), frame.width - size.width / 2 - 4),
                    y: min(max(p.y, size.height / 2 + 4), frame.height - bottomZone - size.height / 2))
        }
        let c = clamped(CGPoint(x: a.x + ux * d, y: a.y + uy * d))
        let oy = max(abs(c.y - a.y) - size.height / 2, 0)
        guard hypot(max(abs(c.x - a.x) - size.width / 2, 0), oy) < r else { return c }
        let need = size.width / 2 + (r * r - oy * oy).squareRoot()
        let s: CGFloat = ux >= 0 ? 1 : -1
        return clamped(CGPoint(x: a.x + s * max(s * (c.x - a.x), need), y: c.y))
    }

    /// A chequered flag on a pole whose foot sits at `p` (the end of the
    /// line), upright and constant-size in the outer Y-DOWN ctx.
    private func drawFinishFlag(into ctx: CGContext, at p: CGPoint) {
        let pole: CGFloat = 32, cell: CGFloat = 6
        let black = CGColor(red: 0, green: 0, blue: 0, alpha: 1)
        let white = CGColor(red: 1, green: 1, blue: 1, alpha: 1)
        ctx.saveGState()
        ctx.setLineCap(.round)
        ctx.move(to: p); ctx.addLine(to: CGPoint(x: p.x, y: p.y - pole))
        ctx.setStrokeColor(black); ctx.setLineWidth(5); ctx.strokePath()
        ctx.move(to: p); ctx.addLine(to: CGPoint(x: p.x, y: p.y - pole))
        ctx.setStrokeColor(white); ctx.setLineWidth(3); ctx.strokePath()
        let flag = CGRect(x: p.x + 1, y: p.y - pole, width: cell * 4, height: cell * 3)
        ctx.setFillColor(black)
        ctx.fill(flag.insetBy(dx: -1, dy: -1))
        for i in 0..<4 { for j in 0..<3 where (i + j) % 2 == 0 {
            ctx.setFillColor(white)
            ctx.fill(CGRect(x: flag.minX + CGFloat(i) * cell, y: flag.minY + CGFloat(j) * cell, width: cell, height: cell))
        } }
        ctx.setFillColor(white)
        ctx.fillEllipse(in: CGRect(x: p.x - 4, y: p.y - 4, width: 8, height: 8))
        ctx.setStrokeColor(black); ctx.setLineWidth(1)
        ctx.strokeEllipse(in: CGRect(x: p.x - 4, y: p.y - 4, width: 8, height: 8))
        ctx.restoreGState()
    }

    /// One upright map pin whose TIP sits at `p` (Y-DOWN outer ctx): a
    /// round head with a spike tangent to it, in the stop colour (red, never
    /// the route blue it stands on), an even ring all round, and the stop's
    /// number in the head. Constant on-screen size.
    private func drawWaypointPin(into ctx: CGContext, at p: CGPoint, number: Int) {
        let r: CGFloat = 11, tipDrop: CGFloat = 29   // head radius; tip below the head centre
        let c = CGPoint(x: p.x, y: p.y - tipDrop)
        let a = acos(r / tipDrop)                    // tangent contacts, from straight down
        let pin = CGMutablePath()
        pin.move(to: p)
        // Y-DOWN: increasing angle runs from the left contact over the top.
        pin.addArc(center: c, radius: r, startAngle: .pi / 2 + a, endAngle: .pi * 5 / 2 - a, clockwise: false)
        pin.closeSubpath()

        ctx.saveGState()
        ctx.setLineJoin(.round)
        ctx.addPath(pin)
        ctx.setStrokeColor(currentStyle.waypointRingColor)
        ctx.setLineWidth(5)                          // 2.5 px ring outside the fill
        ctx.strokePath()
        ctx.addPath(pin)
        ctx.setFillColor(currentStyle.waypointDotColor)
        ctx.fillPath()

        let attrs: [NSAttributedString.Key: Any] = [
            .font: UIFont.systemFont(ofSize: 13, weight: .bold),
            .foregroundColor: UIColor.white,
        ]
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: "\(number)", attributes: attrs))
        let ink = CTLineGetImageBounds(line, nil)    // nil: see drawEtaBubble
        ctx.textMatrix = .identity
        ctx.translateBy(x: c.x - ink.midX, y: c.y + ink.midY)
        ctx.scaleBy(x: 1, y: -1)                     // CoreText draws upright
        ctx.textPosition = .zero
        CTLineDraw(line, ctx)
        ctx.restoreGState()
    }
}

extension MapViewSource {
    /// Speed → zoom mapping. Linear ramp from "close" at standstill to
    /// "wide" at highway speeds, so the rider sees more road ahead the
    /// faster they go.
    ///   0 km/h → 2.0×   (city — tight, street-level detail)
    ///  60 km/h → ~1.45× (rural / regional)
    /// 130+ km/h → 0.8×  (highway, wide field of view)
    /// The speed term is clamped to [0.8, 2.0], then multiplied by
    /// `maneuverZoomBoost()` and `userZoomBias`, so the result can leave
    /// that band. If speed is invalid (CoreLocation reports < 0 when
    /// unknown) the last valid speed term is used, so the bias still applies.
    ///
    /// Tuned up from the original 0.6–1.5 range on rider feedback
    /// (2026-06: "city map is too zoomed out, hard to see where to go").
    private func targetZoom(forSpeedMPS speed: Double) -> CGFloat {
        if speed >= 0 {
            let kmh = speed * 3.6
            // slope: (0.8 - 2.0) / 130 = -0.00923 per km/h
            let raw = 2.0 - CGFloat(kmh) * 0.00923
            lastSpeedZoom = min(max(raw, 0.8), 2.0)
        }
        return lastSpeedZoom * maneuverZoomBoost() * userZoomBias
    }

    /// Extra zoom-in as a maneuver approaches, so the rider can see
    /// exactly which way the turn goes. Ramps from 1.0× (no boost) at
    /// `boostStartMeters` out, up to `maxManeuverBoost` right at the turn.
    /// Returns 1.0 when not navigating or the next step is far away.
    private func maneuverZoomBoost() -> CGFloat {
        guard let nav = activeNavigator, nav.isNavigating else { return 1.0 }
        let d = nav.distanceToNextStep
        guard d > 0 else { return 1.0 }
        let boostStartMeters: CGFloat = 200
        let boostFullMeters: CGFloat = 40     // fully boosted by 40 m out
        let maxManeuverBoost: CGFloat = 1.45
        if d >= boostStartMeters { return 1.0 }
        if d <= boostFullMeters { return maxManeuverBoost }
        // Linear interp: 1.0 at boostStart → maxBoost at boostFull.
        let t = (boostStartMeters - CGFloat(d)) / (boostStartMeters - boostFullMeters)
        return 1.0 + (maxManeuverBoost - 1.0) * t
    }

    /// Lerp `currentZoom` toward the target by 7.5%/frame. At 4 fps this
    /// gives roughly 10 seconds for a full city→highway transition
    /// (95% completion in ~38 frames). Slow enough that the rider
    /// doesn't see the map "breathing" on small speed wobbles.
    ///
    /// Exception: the maneuver-approach boost needs to land BEFORE the
    /// turn, not 10 s later, so when we're zooming IN (target > current)
    /// we lerp ~3× faster (22%/frame). Zooming back out after the turn
    /// stays slow so the map doesn't lurch.
    ///
    /// The factors are per frame, so they were rescaled when the stream
    /// went from 6 to 4 fps (0.05 → 0.075, 0.15 → 0.22) to keep the same
    /// per-second feel.
    private func updateZoom() {
        decayZoomBias()
        let target = targetZoom(forSpeedMPS: lastFix?.speed ?? -1)
        let zoomingIn = target > currentZoom
        let factor: CGFloat = zoomingIn ? 0.22 : 0.075
        currentZoom += (target - currentZoom) * factor
    }

    /// While moving, the rotation follows `RiderGlide` (in step with the
    /// drawn position). Otherwise (slow, compass, no course) lerp
    /// `lastHeading` toward `targetHeading` by 22%/frame, taking the short
    /// way around the compass circle (handles the 359°→1° wrap without the
    /// map spinning the long way).
    ///
    /// At 4 fps, 22%/frame ≈ 95% completion in ~3 s, slow enough that a
    /// noisy compass doesn't yank the view. (Was 15%/frame at 6 fps — same
    /// per-second rate.)
    private func updateHeading() {
        if let h = glide.heading(at: CACurrentMediaTime()) {
            lastHeading = h
            return
        }
        let factor: Double = 0.22
        var delta = targetHeading - lastHeading
        // Wrap delta into [-180, +180] so we turn the short way.
        while delta > 180 { delta -= 360 }
        while delta < -180 { delta += 360 }
        var next = lastHeading + delta * factor
        // Normalise the result into [0, 360).
        while next < 0 { next += 360 }
        while next >= 360 { next -= 360 }
        lastHeading = next
    }
}

nonisolated extension MapFrame {
    /// Strokes the turn arrow on the route ahead at the upcoming maneuver,
    /// inside the caller's rotated + scaled map ctx: `zoom` is that ctx's
    /// scale, `project` its coordinate → path-space projection.
    private func drawRouteArrow(into ctx: CGContext, zoom: CGFloat,
                                project: (CLLocationCoordinate2D) -> CGPoint) {
        guard let state = navOverlayState, let node = state.maneuverNode,
              let i = Self.routeIndex(nearest: node, in: routeAheadCoords, withinMeters: 10)
        else { return }
        // Project only the stretch the arrow can cover: 400 vertices either
        // side. Zoomed far out (user bias) that can clip the arrow shorter;
        // nothing breaks.
        let lo = max(0, i - 400), hi = min(routeAheadCoords.count, i + 401)
        let pts = routeAheadCoords[lo..<hi].map(project)
        var after = routeArrowAfterPx
        if case .roundabout = state.kind { after = routeArrowAfterRoundaboutPx }
        guard let arrow = Self.routeArrow(along: pts, node: i - lo,
                                          before: routeArrowBeforePx / zoom,
                                          after: after / zoom,
                                          headLength: routeArrowHeadLengthPx / zoom,
                                          headWidth: routeArrowHeadWidthPx / zoom)
        else { return }
        let shaft = CGMutablePath()
        shaft.addLines(between: arrow.shaft)
        let head = CGMutablePath()
        head.addLines(between: arrow.head)
        head.closeSubpath()
        ctx.saveGState()
        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)
        // Dark outline (shaft + head) first, then the white arrow on top.
        ctx.setStrokeColor(routeArrowOutline)
        ctx.setFillColor(routeArrowOutline)
        ctx.setLineWidth((routeArrowShaftPx + 2 * routeArrowOutlinePx) / zoom)
        ctx.addPath(shaft)
        ctx.strokePath()
        ctx.setLineWidth(2 * routeArrowOutlinePx / zoom)
        ctx.addPath(head)
        ctx.drawPath(using: .fillStroke)
        ctx.setStrokeColor(routeArrowFill)
        ctx.setFillColor(routeArrowFill)
        ctx.setLineWidth(routeArrowShaftPx / zoom)
        ctx.addPath(shaft)
        ctx.strokePath()
        ctx.addPath(head)
        ctx.fillPath()
        ctx.restoreGState()
    }

    /// Index of the maneuver node in the route ahead. The node is a route
    /// vertex, so the first exact match (< 0.5 m) wins: a loop or small
    /// roundabout passing near the node earlier doesn't. Fallback: the
    /// first vertex within `r` metres, moved on while the next one is
    /// closer. First, so an out-and-back's return pass doesn't win.
    nonisolated static func routeIndex(nearest c: CLLocationCoordinate2D,
                                       in coords: [CLLocationCoordinate2D],
                                       withinMeters r: Double) -> Int? {
        let mPerDegLon = 111_320 * cos(c.latitude * .pi / 180)
        func dist(_ i: Int) -> Double {
            hypot((coords[i].latitude - c.latitude) * 111_320,
                  (coords[i].longitude - c.longitude) * mPerDegLon)
        }
        if let exact = coords.indices.first(where: { dist($0) < 0.5 }) { return exact }
        guard var i = coords.indices.first(where: { dist($0) <= r }) else { return nil }
        while i + 1 < coords.count, dist(i + 1) < dist(i) { i += 1 }
        return i
    }

    /// Points from p[from] walking `dist` along the line, step ±1, ending on
    /// an interpolated point (or the line's end).
    nonisolated static func walk(_ p: [CGPoint], _ from: Int, _ step: Int, _ dist: CGFloat) -> [CGPoint] {
        var out = [p[from]], i = from, left = dist
        while left > 0, p.indices.contains(i + step) {
            let a = p[i], b = p[i + step]
            let seg = hypot(b.x - a.x, b.y - a.y)
            if seg >= left {
                let t = left / seg
                out.append(CGPoint(x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t))
                return out
            }
            out.append(b)
            left -= seg
            i += step
        }
        return out
    }

    nonisolated static func length(_ p: [CGPoint]) -> CGFloat {
        zip(p, p.dropFirst()).reduce(CGFloat(0)) { $0 + hypot($1.1.x - $1.0.x, $1.1.y - $1.0.y) }
    }

    /// Whether the rider is past `fork`: no part of the route still ahead,
    /// from the rider on (`routeAhead` starts at the rider's segment, so its
    /// first vertex is swapped for `rider`), passes within `metres` of it.
    // ponytail: a later leg or the way back of an out-and-back passing the
    // fork keeps the pill; check only the current leg if that shows.
    nonisolated static func forkPassed(_ fork: CLLocationCoordinate2D, rider: CLLocationCoordinate2D,
                                       routeAhead: [CLLocationCoordinate2D], metres: Double = 30) -> Bool {
        // Local metres around the fork (equirectangular; fine at this scale).
        let k = cos(fork.latitude * .pi / 180) * 111_320
        func xy(_ c: CLLocationCoordinate2D) -> (x: Double, y: Double) {
            ((c.longitude - fork.longitude) * k, (c.latitude - fork.latitude) * 110_540)
        }
        var a = xy(rider)
        for c in routeAhead.dropFirst() {
            let b = xy(c), dx = b.x - a.x, dy = b.y - a.y, len2 = dx * dx + dy * dy
            let t = len2 == 0 ? 0 : max(0, min(1, -(a.x * dx + a.y * dy) / len2))
            if hypot(a.x + t * dx, a.y + t * dy) <= metres { return false }
            a = b
        }
        return true
    }

    /// Centre of an alternative's ETA pill on its own line `pts` (screen px,
    /// `pts[0]` = the fork): the first spot `minPx`...`maxPx` along it, in
    /// `stepPx` steps, whose pill rect keeps `junctionClearance` off the fork
    /// and `isFree` accepts. nil = none (no pill; the line stays).
    nonisolated static func etaPillCenter(along pts: [CGPoint], size: CGSize,
                                          minPx: CGFloat, maxPx: CGFloat, stepPx: CGFloat,
                                          junctionClearance: CGFloat,
                                          isFree: (CGRect) -> Bool) -> CGPoint? {
        guard let fork = pts.first else { return nil }
        for d in stride(from: minPx, through: maxPx, by: stepPx) {
            let w = walk(pts, 0, 1, d)
            guard length(w) >= d - 0.5 else { return nil }   // the line ends first
            let p = w[w.count - 1]
            let r = CGRect(x: p.x - size.width / 2, y: p.y - size.height / 2,
                           width: size.width, height: size.height)
            if !r.insetBy(dx: -junctionClearance, dy: -junctionClearance).contains(fork), isFree(r) {
                return p
            }
        }
        return nil
    }

    /// Turn-arrow geometry along polyline `pts` around vertex `node`, in
    /// the polyline's own units: the shaft runs from `before` back to
    /// `after` forward along the route, the head is a triangle (tip first)
    /// at the forward end. nil when the route ends too soon after the node
    /// for a head (e.g. the route's last vertex).
    nonisolated static func routeArrow(along pts: [CGPoint], node: Int,
                                       before: CGFloat, after: CGFloat,
                                       headLength: CGFloat, headWidth: CGFloat)
        -> (shaft: [CGPoint], head: [CGPoint])?
    {
        guard pts.indices.contains(node) else { return nil }
        let forward = walk(pts, node, 1, after)
        guard length(forward) > headLength else { return nil }
        let line = Array(walk(pts, node, -1, before).reversed()) + forward.dropFirst()
        let toBase = walk(Array(line.reversed()), 0, 1, headLength)   // tip → head base
        let tip = line[line.count - 1], base = toBase[toBase.count - 1]
        let shaft = Array(line.prefix(line.count - toBase.count + 1)) + [base]
        // Point the head along the route over its last half-length, not
        // base → tip (a hairpin inside the head turns that sideways) nor the
        // last segment alone (a stub just past a corner flips it 90° and
        // pulls it off the shaft).
        let from = walk(Array(line.reversed()), 0, 1, headLength / 2).last ?? base
        let len = hypot(tip.x - from.x, tip.y - from.y)
        guard len > 0 else { return nil }
        let ux = (tip.x - from.x) / len, uy = (tip.y - from.y) / len
        let hb = CGPoint(x: tip.x - ux * headLength, y: tip.y - uy * headLength)
        let nx = -uy * headWidth / 2, ny = ux * headWidth / 2
        return (shaft, [tip, CGPoint(x: hb.x + nx, y: hb.y + ny),
                        CGPoint(x: hb.x - nx, y: hb.y - ny)])
    }

    /// Vector-only fallback: style background + polyline + markers + puck.
    /// Last rung of the degradation ladder: no tile cache, no GPS fix yet,
    /// no decodable tile, or off the baked corridor with no covering
    /// position-fallback tile baked yet.
    private func drawVectorOnlyFrame(into ctx: CGContext) {
        noteSource("vector")
        // NOTE: heading/zoom lerps are advanced once per tick in
        // `tickOnMain`, never here — this path is also reached as the
        // off-route fallback from drawTileCacheFrame, so stepping the
        // lerps here would double-advance them on a rendered frame.
        // Style-aware background (light stone for Light, dark slate for
        // Dark) so the pre-nav / off-corridor fallback matches the map
        // palette instead of always being dark.
        // Drawn into the ground buffer when tilted, else into the frame. The
        // background fills the whole buffer, so the glass never shows void.
        let target = activeGround ?? ctx
        target.setFillColor(currentStyle.vectorBackground)
        target.fill(CGRect(origin: .zero, size: mapCanvasSize))

        guard let fix = lastFix else {
            // Nothing to place on the map.
            if activeGround != nil { compositePerspective(into: ctx) }
            return
        }

        // Same ground scale as the base tile layer (z=15 m/px at this
        // latitude; `currentZoom` is applied on top below, as in the tile
        // path), so dropping to this fallback doesn't jump the zoom.
        let centerLat = fix.coordinate.latitude
        let metersPerPx = WebMercator.metersPerPixel(latitude: centerLat,
                                                     zoom: MapViewSource.baseLayerZoom)
        let centerLon = fix.coordinate.longitude
        let mPerDegLat = 111_320.0
        let mPerDegLon = 111_320.0 * cos(centerLat * .pi / 180)

        // No route line on a free ride; the markers and the puck still draw.
        if !routeDrawCoords.isEmpty {
            let ctx = target
            ctx.saveGState()
            // Y-DOWN convention throughout — same coord system as
            // drawProjectedTile (see big comment block there).
            ctx.translateBy(x: mapAnchor.x, y: mapAnchor.y)
            ctx.rotate(by: -lastHeading * .pi / 180)
            ctx.scaleBy(x: currentZoom, y: currentZoom)

            // Project a coord into this frame's Y-DOWN pixel space (meters/px).
            let project: (CLLocationCoordinate2D) -> CGPoint = { c in
                let dxM =  (c.longitude - centerLon) * mPerDegLon
                let dyM = -(c.latitude  - centerLat) * mPerDegLat   // Y-DOWN
                return CGPoint(x: CGFloat(dxM / metersPerPx), y: CGFloat(dyM / metersPerPx))
            }
            // Build the full route path once, reuse for casing + fill.
            let path = CGMutablePath()
            var first = true
            for c in routeDrawCoords {
                let pt = project(c)
                if first { path.move(to: pt); first = false }
                else { path.addLine(to: pt) }
            }
            ctx.setLineCap(.round)
            ctx.setLineJoin(.round)
            // Constant on-screen thickness regardless of zoom (see the tile
            // path's note). Divide by currentZoom since we stroke inside the
            // zoom scale. Casing under the blue line, matching the tile-cache
            // path (via-stop pins follow below).
            let lineW = routeLineScreenPx / currentZoom
            ctx.addPath(path)
            ctx.setStrokeColor(currentStyle.routeCasingColor)
            ctx.setLineWidth(lineW + routeCasingScreenPx / currentZoom)
            ctx.strokePath()
            ctx.addPath(path)
            ctx.setStrokeColor(routeFillColor)
            ctx.setLineWidth(lineW)
            ctx.strokePath()
            drawRouteArrow(into: ctx, zoom: currentZoom, project: project)
            ctx.restoreGState()
        }
        if activeGround != nil { compositePerspective(into: ctx) }

        // Speed cameras and road hazards need no tiles: drawn as on the map
        // (`drawProjectedTile`), after the warp, under the pins and the puck.
        drawSpeedCameras(into: ctx,
                         centerLat: centerLat, centerLon: centerLon,
                         pxPerDegLon: mPerDegLon / metersPerPx, pxPerDegLat: mPerDegLat / metersPerPx,
                         zoom: currentZoom)

        // Via-stop pins upright + constant-size in the OUTER ctx (after the
        // rotated CTM is popped), same as the tile-cache path. Reproduce
        // the rotate·scale·translate the CTM applied so the pin lands where
        // the in-CTM line does, but draws vertical.
        if !waypointDots.isEmpty {
            let theta = -Double(lastHeading) * .pi / 180.0
            let cosT = cos(theta), sinT = sin(theta)
            let z = Double(currentZoom)
            for (i, wp) in waypointDots.enumerated() {
                let dxM =  (wp.longitude - centerLon) * mPerDegLon
                let dyM = -(wp.latitude  - centerLat) * mPerDegLat  // Y-DOWN
                let px = dxM / metersPerPx, py = dyM / metersPerPx
                let zx = px * z, zy = py * z
                let rx = zx * cosT - zy * sinT
                let ry = zx * sinT + zy * cosT
                guard let p = screenPoint(flatX: rx, flatY: ry) else { continue }
                drawWaypointPin(into: ctx, at: p, number: waypointFirstNumber + i)
            }
        }
        drawTrackMarks(into: ctx,
                       centerLat: centerLat, centerLon: centerLon,
                       pxPerDegLon: mPerDegLon / metersPerPx, pxPerDegLat: mPerDegLat / metersPerPx,
                       zoom: currentZoom)

        // User direction arrow in the centre (same chevron as the
        // tile-cache path; map is heading-up so arrow always points up).
        // Tilted, it was drawn onto the ground and warped with the map.
        if activeGround == nil { drawHeadingArrow(into: ctx) }
        drawZoomOsd(into: ctx)
    }
}

extension MapViewSource {
    private func preparePool() {
        let attrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: Int(frameSize.width),
            kCVPixelBufferHeightKey as String: Int(frameSize.height),
            kCVPixelBufferIOSurfacePropertiesKey as String: [:],
        ]
        var pool: CVPixelBufferPool?
        CVPixelBufferPoolCreate(nil, nil, attrs as CFDictionary, &pool)
        pixelBufferPool = pool
    }
}

nonisolated extension MapFrame {
    /// Draw a CGImage right-side-up in a Y-DOWN context.
    ///
    /// `ctx.draw(image, in: rect)` is documented to render images
    /// upside-down when the CTM has a Y-flip (Apple's CGContext.draw
    /// reference, "Discussion" section). Our render pipeline is Y-DOWN
    /// throughout — outer flip in `renderMapViewToPixelBuffer` aligns
    /// CVPixelBuffer row 0 with visual top for VideoToolbox — so every
    /// raw bitmap blit hits this case.
    ///
    /// This helper wraps the draw in a local saveGState + per-call
    /// Y-flip so the image renders right-side-up without contaminating
    /// the outer CTM (which still drives vector math in Y-DOWN). The
    /// flip is anchored on `rect.midY` so adjacent rects stay
    /// pixel-aligned (no seams between adjacent tiles).
    fileprivate func drawImageUIKit(_ image: CGImage, in rect: CGRect, ctx: CGContext) {
        ctx.saveGState()
        ctx.translateBy(x: 0, y: rect.midY)
        ctx.scaleBy(x: 1, y: -1)
        ctx.translateBy(x: 0, y: -rect.midY)
        ctx.draw(image, in: rect)
        ctx.restoreGState()
    }
}

// MARK: - Route rendering

extension MapViewSource {
    func setRoutePolyline(_ polyline: MKPolyline?) {
        frameDirty = true
        if let polyline {
            // Cache coords for the BG composite path.
            let n = polyline.pointCount
            let pts = polyline.points()
            var coords: [CLLocationCoordinate2D] = []
            coords.reserveCapacity(n)
            for i in 0..<n { coords.append(pts[i].coordinate) }
            routePolylineCoords = coords
        } else {
            routePolylineCoords = []
        }
    }

    /// Push the rest of the trip geometry + the intermediate via-stops so the
    /// dash shows the whole planned route ahead (not just the leg up to the next
    /// waypoint) with a numbered red pin at each via-stop. Pass `full` = the
    /// concatenated coordinates of the selected option of every leg from the
    /// current one on, and
    /// `waypoints` = the intermediate stops only (exclude origin + final
    /// destination). Pass empty arrays to clear (single-destination /
    /// legacy paths fall back to `routePolylineCoords`).
    func setFullRoute(coords full: [CLLocationCoordinate2D],
                      waypoints: [CLLocationCoordinate2D], firstNumber: Int = 1) {
        frameDirty = true
        fullRouteCoords = full
        waypointDots = waypoints
        waypointFirstNumber = firstNumber
        followingTrack = false
        trackBackLine = nil
    }

    /// Follow track: draw `coords` (every point of the saved route) as the
    /// route line in the track colour, with a flag at its end. Empty clears.
    func setFollowedTrack(_ coords: [CLLocationCoordinate2D]) {
        setFullRoute(coords: coords, waypoints: [])
        followingTrack = !coords.isEmpty
        frameDirty = true
    }

    /// The dashed line from the rider to `target` on the followed track,
    /// `label` (the distance) on it. nil hides it. Pushed every fix: only a
    /// change dirties the frame, so a rider at rest still reuses frames.
    func setTrackBackLine(_ line: (target: CLLocationCoordinate2D, label: String)?) {
        guard line?.target.latitude != trackBackLine?.target.latitude
                || line?.target.longitude != trackBackLine?.target.longitude
                || line?.label != trackBackLine?.label else { return }
        frameDirty = true
        trackBackLine = line
    }

    /// Push the rider's travelled breadcrumb (the "already ridden" line).
    /// Pass an empty array to clear (fresh ride / not navigating). Pushed
    /// each nav tick from `ActiveNavigator.traveledCoordinates`.
    func setTraveled(_ coords: [CLLocationCoordinate2D]) {
        frameDirty = true
        traveledCoords = coords
    }

    /// Push the route still AHEAD of the rider (from `routeAheadCoordinates`,
    /// already trimmed to the current segment onward). Drawn in blue OVER the
    /// travelled breadcrumb so that on an out-and-back — where the road
    /// ahead retraces an already-ridden segment — the upcoming stretch reads
    /// blue again, not "done". Pass empty to clear (not navigating).
    func setRouteAhead(_ coords: [CLLocationCoordinate2D]) {
        frameDirty = true
        routeAheadCoords = coords
    }

    /// Push the alternative routes for the current leg (thin lines +
    /// ETA-delta bubbles). Pass an empty array to clear (no alternatives,
    /// or the feature is off). Called from MapPickerView / AppStatus as the
    /// active leg's alternatives change.
    func setAlternativeRoutes(_ alts: [AlternativeRouteRender]) {
        frameDirty = true
        alternativeRoutes = alts
    }
}

/// A single alternative route to draw on the dash: its geometry plus a
/// short ETA-delta label ("+5 min", "−2 min", "similar") and the index of
/// the fork in `coords` (the last point shared with the active route; the
/// midpoint without one). The bubble sits on this line just past the fork.
nonisolated struct AlternativeRouteRender: Identifiable {
    let id: UUID
    /// Full coordinate list of this alternative.
    let coords: [CLLocationCoordinate2D]
    /// ETA delta vs the active route, seconds (positive = slower).
    let etaDeltaSeconds: TimeInterval
    /// Index in `coords` of the fork the ETA bubble labels.
    let forkIndex: Int

    /// "+5 min" / "−2 min" / "similar" (|delta| < 30 s reads "similar").
    var etaDeltaLabel: String {
        let mins = Int((etaDeltaSeconds / 60).rounded())
        if abs(mins) < 1 { return "similar" }
        let sign = mins > 0 ? "+" : "−"
        return "\(sign)\(abs(mins)) min"
    }
}

// MARK: - Active-nav overlay (Phase 9e)
//
// State pushed in from ActiveNavLoop on every nav tick: the maneuver node
// for the on-route turn arrow (`drawRouteArrow`) and the sunset pill text.
// The top-left glyph + distance + road-name overlay this state was first
// made for was removed, with its fields. We
// snapshot just the values we need so we don't have to keep a strong ref
// to the navigator.

extension MapViewSource {
    nonisolated struct NavOverlayState {
        var kind: ManeuverKind
        /// Where the upcoming maneuver is: the on-route turn arrow is drawn
        /// there. nil = no arrow (straight on, arrival, recalculating …).
        var maneuverNode: CLLocationCoordinate2D? = nil
        /// Sunset pill text ("18:40"), set while civil dusk falls before the
        /// final ETA at the predicted position and Weather alerts is on
        /// (`ActiveNavLoop.sunsetPillText`). nil = no pill.
        var sunsetText: String? = nil
    }

    /// Caller (typically ActiveNavLoop) pushes the latest nav state.
    /// Pass `nil` to clear the overlay (stops drawing).
    func setNavOverlay(_ state: NavOverlayState?) {
        frameDirty = true
        self.navOverlayState = state
    }

    /// Ride-progress state for the bottom-edge progress bar. `fraction`
    /// is 0…1 (how far along the whole trip). `waypointFractions` are the
    /// 0…1 positions of intermediate pass-through waypoints (empty for a
    /// direct route). The bar renders the DONE portion (left) grey and the
    /// REMAINING portion (right) blue, with a marker at the current
    /// position and a tick at each waypoint.
    nonisolated struct RideProgress {
        var fraction: Double            // 0…1 completed
        var waypointFractions: [Double] // 0…1 via-point positions
        /// 0…1 position of a known weather hazard along the trip (e.g. rain
        /// we know sits 15 km ahead), or `nil` when there's no located
        /// hazard. Drawn as a coloured band on the bar so the rider sees
        /// WHERE on the route the weather hits, not just that it's coming.
        var hazardFraction: Double? = nil
        /// 0…1 span of a contiguous hazard stretch (near edge → far edge),
        /// or `nil` for a point hazard. When present the bar paints the
        /// whole stretch (`hazardStartFraction`…`hazardEndFraction`)
        /// instead of a single band at `hazardFraction`.
        var hazardStartFraction: Double? = nil
        var hazardEndFraction: Double? = nil
        /// Whether the hazard is a warning (red) vs a caution (amber). Only
        /// meaningful when `hazardFraction != nil`.
        var hazardIsWarning: Bool = false
    }

    /// Push the latest ride-progress (or `nil` to hide the bar). Mirrors
    /// `setNavOverlay`'s shape so the nav pump drives both the same way.
    func setRideProgress(_ progress: RideProgress?) {
        frameDirty = true
        self.rideProgress = progress
    }
}

nonisolated extension MapFrame {
    /// Compact along-route distance for the weather pill's suffix, e.g.
    /// "15 km" / "9 mi". Deliberately coarse: a
    /// weather sample is only accurate to its 1–10 km spacing, so showing
    /// "14.7 km" would fake precision and cost pill width. Rounds to whole
    /// km/mi above the sub-unit threshold, and to the nearest 100 m / 500 ft
    /// only when the hazard is very close (so a hazard 300 m ahead doesn't
    /// collapse to "0 km"). Pure, so the unit tests can pin the formatting
    /// synchronously (through the `MapViewSource.formatAheadDistance` forwarder).
    nonisolated static func formatAheadDistance(meters m: Double, imperial: Bool) -> String {
        if imperial {
            let mi = m / 1609.344
            if mi < 0.5 {
                // Round to the nearest 500 ft when very close.
                let ft = Int(((m * 3.280839895) / 500).rounded() * 500)
                return "\(max(500, ft)) ft"
            }
            return "\(Int(mi.rounded())) mi"
        } else {
            if m < 1000 {
                // Round to the nearest 100 m when under a km.
                let hundreds = Int((m / 100).rounded()) * 100
                return "\(max(100, hundreds)) m"
            }
            return "\(Int((m / 1000).rounded())) km"
        }
    }

    /// Weight of the bold overlay text (weather pill, sunset pill, notice
    /// card, notice glyph letters). Callers that measure text for layout must use this
    /// same weight, or the pill/card is sized for a narrower font and
    /// `drawText`'s clip cuts the last glyph.
    fileprivate static let overlayTextWeight: UIFont.Weight = .bold

    private static func drawText(
        _ text: String,
        in ctx: CGContext,
        at origin: CGPoint,
        width: CGFloat,
        fontSize: CGFloat,
        bold: Bool,
        color: UIColor = .white
    ) {
        let attrs: [NSAttributedString.Key: Any] = [
            .font: bold
                ? UIFont.systemFont(ofSize: fontSize, weight: overlayTextWeight)
                : UIFont.systemFont(ofSize: fontSize, weight: .regular),
            .foregroundColor: color,
            .strokeColor: UIColor.black,
            .strokeWidth: -3.0  // negative = stroke + fill
        ]
        // Fold to plain ASCII: the video overlay shares the dash's
        // ASCII-only constraint, and Core Text would otherwise render
        // diacritics the dash font can't (Martin, 8/2026). No-op on
        // strings that are already ASCII (distances, times, "N of M").
        let attributed = NSAttributedString(string: text.dashSafe, attributes: attrs)
        let line = CTLineCreateWithAttributedString(attributed)

        // Core Text draws Y-up; our outer ctx is Y-down post-flip.
        // We flip locally so the text isn't upside-down.
        ctx.saveGState()
        // The text matrix is NOT part of the graphics state, and UIKit
        // string drawing (`NSString.draw` in the speed-limit sign and the
        // average-speed panel, both drawn earlier in the same frame) leaves
        // it flipped — which turned everything drawn here afterwards upside
        // down, e.g. the "You've arrived" notice. Reset it before every draw.
        ctx.textMatrix = .identity
        ctx.translateBy(x: origin.x, y: origin.y + fontSize)
        ctx.scaleBy(x: 1, y: -1)
        ctx.textPosition = .zero
        // Truncate the width via clip — CT line will draw what fits and
        // clip the rest. Vertically the clip spans 0.4 em below the baseline
        // to 1.2 em above it: the old -1…0.6 em band cut the top ~2 px off
        // capitals, digits and the "i" dot (caps are ~0.7 em tall).
        ctx.clip(to: CGRect(x: 0, y: -0.4 * fontSize, width: width, height: fontSize * 1.6))
        CTLineDraw(line, ctx)
        ctx.restoreGState()
    }
}

// MARK: - Ride-alerts overlay (weather / sunset pills, notice, speed limit, cameras)
//
// Burned-in overlays grouped here so the map/nav code above stays focused.
// The two first asked for by the rider (6/2026):
//
//   • Weather pill — a compact, glanceable badge in the BOTTOM-RIGHT
//     corner (chosen by the rider: doesn't overlap the route or the
//     forward-biased puck, and there's free space there). Transform-
//     independent: drawn in the flat outer Y-DOWN ctx so it stays pinned
//     to the same screen corner regardless of map rotation/zoom.
//
//   • Speed-camera markers — geo-anchored POIs. Their POSITION rides with
//     the map (we re-apply the exact same scale→rotate→translate CTM the
//     polyline uses, by hand, so a camera sits precisely on its road), but
//     the icon itself is drawn UPRIGHT and constant-size like a real map
//     pin, so it never ends up sideways when the map rotates heading-up.
//
// Both are pure CGContext paths (no asset catalog, no SF Symbols),
// matching the maneuver-glyph philosophy: legible over arbitrary OSM
// tiles after H.264 chroma subsampling.

extension MapViewSource {

    /// Push the latest weather alert (or `nil` to clear). Mirrors
    /// `setNavOverlay`'s shape so the nav pump drives both the same way.
    /// `imperial` sets the distance-suffix units for the pill; it's
    /// irrelevant on a clear (`nil`) so it defaults to the metric case.
    func setWeatherAlert(_ alert: WeatherAlert?, imperial: Bool = false) {
        frameDirty = true
        self.weatherAlert = alert
        self.weatherImperial = imperial
    }

    /// Raise a notice on the dash for `notice.duration` seconds. The
    /// universal "tell the rider something" entry point — any caller (arrival,
    /// warnings, connection loss, future info) hands in a `DashNotice` and the
    /// render loop burns it into the video (centred above the dash's turn
    /// card), then clears it once
    /// the duration elapses. Duration is clamped to a sane 1…15 s band.
    /// Passing `nil` clears any active notice immediately.
    func showNotice(_ notice: DashNotice?) {
        frameDirty = true
        guard let notice else {
            self.activeNotice = nil
            return
        }
        let clamped = max(1, min(15, notice.duration))
        self.activeNotice = (notice, Date().addingTimeInterval(clamped))
    }

    /// Show (or with nil, hide) the average-speed section panel.
    func setSpeedSection(_ reading: SpeedSectionTracker.Reading?) {
        frameDirty = true
        self.speedSection = reading
    }

    /// Install the speed cameras to plot (prefetched along the route).
    /// Pass `[]` to clear.
    func setSpeedCameras(_ cameras: [SpeedCamera]) {
        frameDirty = true
        self.speedCameras = cameras
    }

    /// Install the road hazards to plot. Pass `[]` to clear.
    func setRoadHazards(_ hazards: [RoadHazard]) {
        frameDirty = true
        self.roadHazards = hazards
    }

    // MARK: Speed-limit sign

    /// Install the speed-limit layer to map-match against (prefetched along
    /// the route): the tagged limit ways AND the bare road geometry for the
    /// shadow guard. Pass `.empty` to clear (also clears the current sign).
    func setSpeedLimits(_ data: SpeedLimitData) {
        frameDirty = true
        speedLimitInstallGeneration &+= 1
        guard !data.limits.isEmpty else {
            installSpeedLimits(data, wayGrid: nil, roadGrid: nil)
            return
        }
        // The grids are built off main: 89.5 ms for a ~40 km Prague route
        // (116k segments) in the first field log, and it grows with the
        // bbox. Until they land the previous ways + grids stay installed as
        // a consistent pair; a newer install (or `.empty`) supersedes this.
        let generation = speedLimitInstallGeneration
        let wayLines = data.limits.map(\.coords)
        let roadLines = data.roads.map(\.coords)
        Task { @MainActor [weak self] in
            let built = await Self.buildSpeedLimitGrids(ways: wayLines, roads: roadLines)
            guard let self, generation == self.speedLimitInstallGeneration else { return }
            self.installSpeedLimits(data, wayGrid: built.ways, roadGrid: built.roads)
            self.log.info("Speed-limit grid: \(data.limits.count, privacy: .public) ways / \(built.ways.segmentCount, privacy: .public) segs / \(built.ways.cellCount, privacy: .public) cells, \(data.roads.count, privacy: .public) roads / \(built.roads.segmentCount, privacy: .public) segs / \(built.roads.cellCount, privacy: .public) cells, built off main in \(built.ms, format: .fixed(precision: 1), privacy: .public) ms")
        }
    }

    @concurrent nonisolated private static func buildSpeedLimitGrids(
        ways: [[CLLocationCoordinate2D]], roads: [[CLLocationCoordinate2D]]
    ) async -> (ways: SegmentGrid, roads: SegmentGrid, ms: Double) {
        let t0 = CFAbsoluteTimeGetCurrent()
        let wayGrid = SegmentGrid(lines: ways)
        let roadGrid = SegmentGrid(lines: roads)
        return (wayGrid, roadGrid, (CFAbsoluteTimeGetCurrent() - t0) * 1000)
    }

    private func installSpeedLimits(_ data: SpeedLimitData, wayGrid: SegmentGrid?, roadGrid: SegmentGrid?) {
        frameDirty = true                      // the sign can change at a standstill
        speedLimitWays = data.limits
        speedLimitRoads = data.roads
        speedLimitWayGrid = wayGrid
        speedLimitRoadGrid = roadGrid
        if data.limits.isEmpty {
            currentLimitKmh = nil
            isOverSpeedLimit = false
        } else if let fix = lastFix {
            recomputeSpeedLimit(for: fix)
        }
    }

    /// Push the display policy from settings. `mode` is the raw
    /// `SpeedLimitDisplay` value ("off" / "always" / "overOnly"). Cheap —
    /// called on prefetch and every nav tick so a settings change takes
    /// effect on the next frame without a re-fetch.
    func setSpeedLimitConfig(mode: String, toleranceKmh: Double, imperial: Bool) {
        frameDirty = true
        self.speedLimitMode = mode
        self.speedLimitToleranceKmh = toleranceKmh
        self.speedLimitImperial = imperial
    }

    /// Map-match the current GPS fix to the nearest tagged way and update
    /// `currentLimitKmh` / `isOverSpeedLimit` with snap + hysteresis. Runs
    /// at GPS cadence (~1 Hz), not per render frame.
    private func recomputeSpeedLimit(for fix: Fix) {
        guard speedLimitMode != "off", !speedLimitWays.isEmpty else {
            currentLimitKmh = nil
            isOverSpeedLimit = false
            return
        }
        // Grid query first (exact when it returns a hit — see SegmentGrid);
        // full scan only when nothing is provably nearest within the 3×3
        // window, i.e. the rider is ~250 m+ off every loaded road.
        let match: SpeedLimitMatch
        if let hit = speedLimitWayGrid?.nearestWithinWindow(to: fix.coordinate) {
            let way = speedLimitWays[hit.line]
            match = SpeedLimitMatch(kmh: way.maxspeedKmh, distanceMeters: hit.distanceMeters,
                                    bearing: ManeuverGeometry.bearing(from: way.coords[hit.segment],
                                                                      to: way.coords[hit.segment + 1]))
        } else if let full = SpeedLimitService.nearestLimit(to: fix.coordinate,
                                                            ways: speedLimitWays) {
            match = full
        } else {
            currentLimitKmh = nil
            isOverSpeedLimit = false
            return
        }
        // Shadow guard: if the rider is on a road much closer than the
        // matched tagged way, the limit belongs to a parallel road they're
        // not on — drop it rather than show a wrong number. Same exact
        // grid-then-full-scan rule, so the guard sees today's distances.
        let nearestRoad = speedLimitRoadGrid?.nearestWithinWindow(to: fix.coordinate)?.distanceMeters
            ?? SpeedLimitService.nearestRoadDistance(to: fix.coordinate,
                                                     roads: speedLimitRoads)
        if Self.isShadowed(matchDistance: match.distanceMeters, nearestRoad: nearestRoad) {
            currentLimitKmh = nil
            isOverSpeedLimit = false
            return
        }
        // Hysteresis: acquire within snap, hold until beyond release.
        let haveSign = currentLimitKmh != nil
        let threshold = haveSign ? Self.limitReleaseMeters : Self.limitSnapMeters
        if match.distanceMeters <= threshold {
            // The nearest road may be one the rider only crosses.
            currentLimitKmh = speedLimitHold.limit(shown: currentLimitKmh, match: match,
                                                   course: fix.usableCourse,
                                                   at: fix.coordinate, time: fix.timestamp)
            // Over-limit check using GPS speed (m/s → km/h). `fix.speed`
            // is -1 when unknown; treat that as "not over".
            if let limit = currentLimitKmh, fix.speed >= 0 {
                let speedKmh = fix.speed * 3.6
                isOverSpeedLimit = speedKmh > Double(limit) + speedLimitToleranceKmh
            } else {
                isOverSpeedLimit = false
            }
        } else {
            currentLimitKmh = nil
            isOverSpeedLimit = false
        }
    }

    /// Pure shadow-guard decision: is the tagged match a parallel-road
    /// artefact? True when there's a road meaningfully closer than the
    /// matched way — closer by at least `shadowAbsMeters` AND by a factor
    /// of at least `shadowRatio`. Both conditions guard against false
    /// positives: a tiny absolute gap (roads running side by side) or a big
    /// ratio at trivial distances (0.1 m vs 0.3 m) won't trip it. `nil`
    /// nearestRoad (no road geometry loaded) never shadows. `nonisolated
    /// static` so it mirrors 1:1 in the Python test.
    nonisolated static func isShadowed(matchDistance: Double,
                                       nearestRoad: Double?) -> Bool {
        guard let road = nearestRoad else { return false }
        guard road < matchDistance - shadowAbsMeters else { return false }
        return matchDistance >= road * shadowRatio
    }
}

nonisolated extension MapFrame {
    /// Whether the limit sign should draw this frame, given the mode and
    /// the current match/over-limit state.
    private var shouldDrawSpeedLimit: Bool {
        guard let _ = currentLimitKmh else { return false }
        switch speedLimitMode {
        case "always":   return true
        case "overOnly": return isOverSpeedLimit
        default:         return false   // "off"
        }
    }

    // MARK: Weather pill

    fileprivate func drawWeatherAlert(into ctx: CGContext) {
        guard let alert = weatherAlert else { return }

        let accent: CGColor = alert.severity == .warning
            ? CGColor(red: 0.93, green: 0.20, blue: 0.18, alpha: 1.0)   // red
            : CGColor(red: 1.00, green: 0.66, blue: 0.05, alpha: 1.0)   // amber

        // Layout constants. Glyph box + gap + text, inside a dark pill with
        // a coloured border so it reads over both light and dark tiles.
        let margin: CGFloat = 12
        let padX: CGFloat = 9
        let glyphSize: CGFloat = 26
        let gap: CGFloat = 7
        var fontSize: CGFloat = 18
        let pillH = Self.weatherPillHeight

        // Compose the pill text: one-word hazard name, plus the along-route
        // distance when the hazard is ahead (not at the rider). e.g.
        // "Rain 15 km"; at the rider it's just "Rain".
        let distText = alert.distanceAhead
            .map { " " + Self.formatAheadDistance(meters: $0, imperial: weatherImperial) } ?? ""
        let label = Self.weatherShortTitle(alert.title) + distText

        // Measure with the weight `drawText` actually draws, so the pill
        // hugs the text.
        let font = UIFont.systemFont(ofSize: fontSize, weight: Self.overlayTextWeight)
        func measure(_ s: String) -> CGFloat {
            (s as NSString).size(withAttributes: [.font: font]).width.rounded(.up)
        }
        var textW = measure(label)
        let chromeW = padX + glyphSize + gap + padX

        // Bottom-right anchor (Y-DOWN: bottom = large y).
        // Collision avoidance: the speed-limit sign owns the bottom-right
        // corner (it's the more persistent element). When it's showing,
        // lift the weather pill to sit ABOVE the sign instead of on top of
        // it. The sign is a `speedLimitSignDiameter` disc at the same margin, so the
        // pill's baseline moves up by the sign height + a small gap. The
        // section panel shares the sign's row, so it lifts the pill too —
        // even when the sign itself is hidden ("overOnly" / "off").
        let signBump: CGFloat = (shouldDrawSpeedLimit || speedSection != nil)
            ? Self.speedLimitSignDiameter + 8
            : 0
        // The route progress bar runs along the bottom edge up to x = 436,
        // under the pill's left part, and its position chevron overhangs it.
        // Lift the pill above that zone too, or the bar paints over the
        // pill's bottom and the chevron over the text.
        let barBump: CGFloat = bottomRow != .off   // bar or compass tape
            ? Self.progressBarZoneHeight + 4 - margin
            : 0
        let originY = frameSize.height - margin - pillH - max(signBump, barBump)
        // Right edge: the frame margin, or the round glass where it cuts in
        // (a lifted pill's top-right corner would be hidden).
        let maxX = min(frameSize.width - margin,
                       Self.visibleSpan(minY: originY, maxY: originY + pillH).upperBound)
        // Left limit: the heading puck, in every layout. The pill never
        // grows over or above it: that's the route ahead.
        let maxTextW = maxX - (puckRect.maxX + Self.overlayClearance) - chromeW
        // Backstop: shrink the font. The one-word names fit at full size.
        if textW > maxTextW {
            fontSize *= maxTextW / textW
            textW = maxTextW
        }
        let pillW = chromeW + textW
        let pill = CGRect(x: maxX - pillW, y: originY, width: pillW, height: pillH)

        // Backdrop: solid black, 1.5 px coloured border. Solid, not
        // translucent: a map moving under the text makes the encoder re-code
        // it every frame at 512 kbps (rider: "Dense fog" hard to read). On
        // solid black the text macroblocks are mostly static between
        // keyframes; edge blocks still straddle the map.
        ctx.saveGState()
        let path = CGPath(roundedRect: pill, cornerWidth: 9, cornerHeight: 9, transform: nil)
        ctx.addPath(path)
        ctx.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: 1))
        ctx.fillPath()
        ctx.addPath(path)
        ctx.setStrokeColor(accent)
        ctx.setLineWidth(1.5)
        ctx.strokePath()
        ctx.restoreGState()

        // Glyph, vertically centred in the pill.
        let glyphOrigin = CGPoint(x: pill.minX + padX, y: pill.midY - glyphSize / 2)
        ctx.saveGState()
        ctx.translateBy(x: glyphOrigin.x, y: glyphOrigin.y)
        drawWeatherGlyph(alert.glyph, in: ctx, size: glyphSize, tint: accent)
        ctx.restoreGState()

        // Label text (title + optional distance), vertically centred.
        // Same CoreText helper as the other overlays (white + black stroke
        // for contrast).
        let textOrigin = CGPoint(x: pill.minX + padX + glyphSize + gap,
                                 y: pill.midY - fontSize / 2 - 1)
        Self.drawText(label, in: ctx, at: textOrigin,
                      width: textW + 4, fontSize: fontSize, bold: true)
    }

    /// One-word hazard name, so the pill covers little of the map; its colour
    /// tells how bad it is. Titles from `WeatherAlertService` (the log keeps
    /// the full ones); unknown ones pass through.
    fileprivate static func weatherShortTitle(_ title: String) -> String {
        switch title {
        case "Heavy rain": return "Rain"
        case "Heavy snow": return "Snow"
        case "Strong wind", "Gusty wind", "Crosswind": return "Wind"
        case "Dense fog": return "Fog"
        case "Frost risk": return "Frost"
        default: return title
        }
    }

    // MARK: Sunset pill

    /// "You'll arrive after dark" pill: sunset glyph + local sunset time, in
    /// the weather pill's look. Drawn only while `NavOverlayState.sunsetText`
    /// is set (see there for the gate). Fixed slot on the RIGHT, hugging the glass,
    /// one gap above the weather pill's highest (sign-lifted) spot, so it
    /// clears the weather pill, the sign, the section panel, the puck and
    /// the dash's turn card in every combination (test_overlay_layout.py).
    /// Hidden while a notice is up: the notice card is wide enough to reach
    /// this slot and only lasts seconds.
    fileprivate func drawSunsetPill(into ctx: CGContext) {
        guard let text = navOverlayState?.sunsetText, activeNotice == nil else { return }

        let accent = CGColor(red: 1.00, green: 0.50, blue: 0.12, alpha: 1.0)   // sunset orange
        let margin: CGFloat = 12
        let padX: CGFloat = 9
        let glyphSize: CGFloat = 26
        let gap: CGFloat = 7
        let fontSize: CGFloat = 18
        let pillH = Self.weatherPillHeight

        let weatherTop = frameSize.height - margin - pillH - (Self.speedLimitSignDiameter + 8)
        let originY = weatherTop - 8 - pillH
        let maxX = min(frameSize.width - margin,
                       Self.visibleSpan(minY: originY, maxY: originY + pillH).upperBound)
        let font = UIFont.systemFont(ofSize: fontSize, weight: Self.overlayTextWeight)
        let textW = (text as NSString).size(withAttributes: [.font: font]).width.rounded(.up)
        let pillW = padX + glyphSize + gap + textW + padX
        let pill = CGRect(x: maxX - pillW, y: originY, width: pillW, height: pillH)

        // Backdrop: solid black, 1.5 px coloured border (see the weather pill).
        ctx.saveGState()
        let path = CGPath(roundedRect: pill, cornerWidth: 9, cornerHeight: 9, transform: nil)
        ctx.addPath(path)
        ctx.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: 1))
        ctx.fillPath()
        ctx.addPath(path)
        ctx.setStrokeColor(accent)
        ctx.setLineWidth(1.5)
        ctx.strokePath()
        ctx.restoreGState()

        ctx.saveGState()
        ctx.translateBy(x: pill.minX + padX, y: pill.midY - glyphSize / 2)
        drawSunsetGlyph(in: ctx, size: glyphSize, tint: accent)
        ctx.restoreGState()

        let textOrigin = CGPoint(x: pill.minX + padX + glyphSize + gap,
                                 y: pill.midY - fontSize / 2 - 1)
        Self.drawText(text, in: ctx, at: textOrigin,
                      width: textW + 4, fontSize: fontSize, bold: true)
    }

    /// Sunset pictograph in a `size`×`size` box at the current ctx origin
    /// (caller has translated; Y-DOWN): the top half of the sun on a grey
    /// horizon line, three rays, and a small down chevron under the line
    /// (setting, not rising).
    private func drawSunsetGlyph(in ctx: CGContext, size s: CGFloat, tint: CGColor) {
        let grey = CGColor(red: 0.86, green: 0.88, blue: 0.92, alpha: 1.0)
        let cx = s * 0.5, horizon = s * 0.62, r = s * 0.24

        // Sun: a disc clipped to the sky above the horizon.
        ctx.saveGState()
        ctx.clip(to: CGRect(x: 0, y: 0, width: s, height: horizon))
        ctx.setFillColor(tint)
        ctx.fillEllipse(in: CGRect(x: cx - r, y: horizon - r, width: 2 * r, height: 2 * r))
        ctx.restoreGState()

        // Rays at 45°, 90°, 135° (up is -y).
        ctx.setStrokeColor(tint)
        ctx.setLineWidth(max(1.6, s * 0.07))
        ctx.setLineCap(.round)
        for deg: CGFloat in [45, 90, 135] {
            let a = deg * .pi / 180
            ctx.move(to: CGPoint(x: cx + r * 1.4 * cos(a), y: horizon - r * 1.4 * sin(a)))
            ctx.addLine(to: CGPoint(x: cx + r * 1.85 * cos(a), y: horizon - r * 1.85 * sin(a)))
        }
        ctx.strokePath()

        // Horizon line + down chevron.
        ctx.setStrokeColor(grey)
        ctx.move(to: CGPoint(x: s * 0.06, y: horizon))
        ctx.addLine(to: CGPoint(x: s * 0.94, y: horizon))
        ctx.move(to: CGPoint(x: s * 0.40, y: s * 0.78))
        ctx.addLine(to: CGPoint(x: s * 0.50, y: s * 0.90))
        ctx.addLine(to: CGPoint(x: s * 0.60, y: s * 0.78))
        ctx.strokePath()
    }

    /// Draw the active notice ("You've arrived", warnings, etc.). No-op when
    /// none is active or the current one has expired (time-based
    /// auto-dismiss — clears the stored notice on the way out). Rendered in
    /// the flat outer ctx (Y-DOWN, top-left origin), centred above the
    /// dash's turn card, so it's independent of map rotation/zoom like the
    /// other overlays.
    fileprivate func drawNotice(into ctx: CGContext) {
        guard let active = activeNotice else { return }
        guard Date() < active.expiresAt else {
            activeNotice = nil   // expired → clear + draw nothing this frame
            return
        }
        let notice = active.notice
        let accent = notice.level.accent

        // Layout: [glyph] gap [text] inside a padded rounded card.
        let glyphSize: CGFloat = 30
        let gap: CGFloat = 10
        let padX: CGFloat = 16
        let padY: CGFloat = 14
        var fontSize: CGFloat = 22

        let font = UIFont.systemFont(ofSize: fontSize, weight: Self.overlayTextWeight)
        var textW = (notice.text as NSString)
            .size(withAttributes: [.font: font]).width.rounded(.up)
        // Sits just above the dash's own turn card, centred on the round
        // glass — clear of the weather pill, which stays beside the puck.
        let cardH = padY + max(glyphSize, fontSize) + padY
        let originY = Self.navCardCenter.y - Self.navCardRadius - Self.overlayClearance - cardH
        // Width-fit to the glass at that height, so a long notice shrinks
        // instead of running off the visible area.
        let span = Self.visibleSpan(minY: originY, maxY: originY + cardH)
        let maxTextW = span.upperBound - span.lowerBound - (padX + glyphSize + gap + padX)
        if textW > maxTextW {
            fontSize *= maxTextW / textW
            textW = maxTextW
        }

        let cardW = padX + glyphSize + gap + textW + padX
        let originX = Self.visibleCenter.x - cardW / 2
        let card = CGRect(x: originX, y: originY, width: cardW, height: cardH)

        // Backdrop: solid black, 2 px accent border — solid for the same
        // encoder reason as the weather pill.
        ctx.saveGState()
        let path = CGPath(roundedRect: card, cornerWidth: 12, cornerHeight: 12, transform: nil)
        ctx.addPath(path)
        ctx.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: 1))
        ctx.fillPath()
        ctx.addPath(path)
        ctx.setStrokeColor(accent)
        ctx.setLineWidth(2.0)
        ctx.strokePath()
        ctx.restoreGState()

        // Glyph, vertically centred.
        let glyphOrigin = CGPoint(x: card.minX + padX, y: card.midY - glyphSize / 2)
        ctx.saveGState()
        ctx.translateBy(x: glyphOrigin.x, y: glyphOrigin.y)
        drawNoticeGlyph(notice.level, in: ctx, size: glyphSize)
        ctx.restoreGState()

        // Text, vertically centred.
        let textOrigin = CGPoint(x: card.minX + padX + glyphSize + gap,
                                 y: card.midY - fontSize / 2 - 1)
        Self.drawText(notice.text, in: ctx, at: textOrigin,
                      width: textW + 4, fontSize: fontSize, bold: true)
    }

    /// Draw the severity glyph in a `size`×`size` box at the current ctx
    /// origin (caller has translated). Y-DOWN (top-left origin).
    ///   - .info     → filled blue circle + white "i"
    ///   - .warning  → filled amber triangle + white "!"
    ///   - .critical → filled red circle + white "x"
    private func drawNoticeGlyph(_ level: DashNoticeLevel,
                                 in ctx: CGContext, size s: CGFloat) {
        let accent = level.accent
        let white = CGColor(red: 1, green: 1, blue: 1, alpha: 1)
        ctx.setFillColor(accent)

        switch level {
        case .info, .critical:
            ctx.fillEllipse(in: CGRect(x: 0, y: 0, width: s, height: s))
        case .warning:
            // Upward triangle (apex top in Y-DOWN = small y).
            ctx.beginPath()
            ctx.move(to: CGPoint(x: s * 0.5, y: s * 0.06))
            ctx.addLine(to: CGPoint(x: s * 0.96, y: s * 0.92))
            ctx.addLine(to: CGPoint(x: s * 0.04, y: s * 0.92))
            ctx.closePath()
            ctx.fillPath()
        }

        // Symbol, white, centred in the shape. Use CoreText via drawText for
        // "i"/"!"; draw the "x" as two strokes so it reads crisply small.
        switch level {
        case .info:
            Self.drawText("i", in: ctx,
                          at: CGPoint(x: s * 0.5 - s * 0.10, y: s * 0.22),
                          width: s, fontSize: s * 0.60, bold: true)
        case .warning:
            Self.drawText("!", in: ctx,
                          at: CGPoint(x: s * 0.5 - s * 0.08, y: s * 0.30),
                          width: s, fontSize: s * 0.52, bold: true)
        case .critical:
            ctx.setStrokeColor(white)
            ctx.setLineWidth(max(2.0, s * 0.10))
            ctx.setLineCap(.round)
            let inset = s * 0.30
            ctx.move(to: CGPoint(x: inset, y: inset))
            ctx.addLine(to: CGPoint(x: s - inset, y: s - inset))
            ctx.move(to: CGPoint(x: s - inset, y: inset))
            ctx.addLine(to: CGPoint(x: inset, y: s - inset))
            ctx.strokePath()
        }
    }

    /// Draw a weather pictograph in a `size`×`size` box whose origin is the
    /// CURRENT ctx origin (caller has translated). Y-DOWN coordinates
    /// (top-left origin) — silhouettes read fine either way. `tint` colours
    /// the active element (rain streaks, bolt, flake); the cloud base is
    /// light grey so it reads on the dark pill.
    private func drawWeatherGlyph(_ glyph: WeatherAlert.Glyph,
                                  in ctx: CGContext, size: CGFloat, tint: CGColor) {
        let cloudGrey = CGColor(red: 0.86, green: 0.88, blue: 0.92, alpha: 1.0)
        let s = size

        func fillCloud() {
            // Cloud = three overlapping discs on a flat base, upper-middle
            // of the box so there's room for rain/flakes beneath.
            ctx.setFillColor(cloudGrey)
            let baseY = s * 0.30
            ctx.fillEllipse(in: CGRect(x: s * 0.06, y: baseY + s * 0.06, width: s * 0.42, height: s * 0.42))
            ctx.fillEllipse(in: CGRect(x: s * 0.30, y: baseY - s * 0.02, width: s * 0.46, height: s * 0.46))
            ctx.fillEllipse(in: CGRect(x: s * 0.52, y: baseY + s * 0.08, width: s * 0.38, height: s * 0.38))
            ctx.fill(CGRect(x: s * 0.14, y: baseY + s * 0.26, width: s * 0.66, height: s * 0.20))
        }

        switch glyph {
        case .rain:
            fillCloud()
            ctx.setStrokeColor(tint)
            ctx.setLineWidth(max(1.6, s * 0.07))
            ctx.setLineCap(.round)
            for i in 0..<3 {
                let x = s * (0.28 + 0.22 * CGFloat(i))
                ctx.move(to: CGPoint(x: x, y: s * 0.74))
                ctx.addLine(to: CGPoint(x: x - s * 0.08, y: s * 0.94))
            }
            ctx.strokePath()

        case .storm:
            fillCloud()
            // Lightning bolt — filled zig-zag.
            ctx.setFillColor(tint)
            ctx.beginPath()
            ctx.move(to: CGPoint(x: s * 0.52, y: s * 0.70))
            ctx.addLine(to: CGPoint(x: s * 0.40, y: s * 0.70))
            ctx.addLine(to: CGPoint(x: s * 0.50, y: s * 0.86))
            ctx.addLine(to: CGPoint(x: s * 0.42, y: s * 0.86))
            ctx.addLine(to: CGPoint(x: s * 0.56, y: s * 1.00))
            ctx.addLine(to: CGPoint(x: s * 0.50, y: s * 0.82))
            ctx.addLine(to: CGPoint(x: s * 0.58, y: s * 0.82))
            ctx.closePath()
            ctx.fillPath()

        case .snow:
            fillCloud()
            ctx.setFillColor(tint)
            for i in 0..<3 {
                let x = s * (0.30 + 0.20 * CGFloat(i))
                ctx.fillEllipse(in: CGRect(x: x - s * 0.04, y: s * 0.80, width: s * 0.08, height: s * 0.08))
            }

        case .ice:
            // Snowflake — 6 spokes from centre, no cloud.
            ctx.setStrokeColor(tint)
            ctx.setLineWidth(max(1.5, s * 0.06))
            ctx.setLineCap(.round)
            let cx = s * 0.5, cy = s * 0.5, r = s * 0.40
            for k in 0..<6 {
                let a = CGFloat(k) * .pi / 3
                ctx.move(to: CGPoint(x: cx, y: cy))
                ctx.addLine(to: CGPoint(x: cx + r * cos(a), y: cy + r * sin(a)))
            }
            ctx.strokePath()

        case .fog:
            // Three horizontal bars.
            ctx.setStrokeColor(cloudGrey)
            ctx.setLineWidth(max(1.8, s * 0.08))
            ctx.setLineCap(.round)
            for i in 0..<3 {
                let y = s * (0.34 + 0.20 * CGFloat(i))
                ctx.move(to: CGPoint(x: s * 0.16, y: y))
                ctx.addLine(to: CGPoint(x: s * 0.84, y: y))
            }
            ctx.strokePath()

        case .wind:
            // Two swoosh lines with a little hook.
            ctx.setStrokeColor(tint)
            ctx.setLineWidth(max(1.8, s * 0.08))
            ctx.setLineCap(.round)
            ctx.beginPath()
            ctx.move(to: CGPoint(x: s * 0.14, y: s * 0.40))
            ctx.addCurve(to: CGPoint(x: s * 0.74, y: s * 0.34),
                         control1: CGPoint(x: s * 0.50, y: s * 0.22),
                         control2: CGPoint(x: s * 0.74, y: s * 0.18))
            ctx.move(to: CGPoint(x: s * 0.14, y: s * 0.64))
            ctx.addCurve(to: CGPoint(x: s * 0.66, y: s * 0.70),
                         control1: CGPoint(x: s * 0.50, y: s * 0.82),
                         control2: CGPoint(x: s * 0.66, y: s * 0.86))
            ctx.strokePath()
        }
    }

    // MARK: Alternative-route ETA bubbles

    /// Draw an ETA-delta bubble ("+5 min" / "similar") for each alternative
    /// route ON its own line, `etaPillMinPx`+ past the fork, so it never
    /// covers the junction it labels. Upright and constant-size in the flat
    /// outer ctx — same hand-rolled projection as `drawSpeedCameras`. Prefers
    /// a spot on the glass, off the puck, the turn card and the other bubble;
    /// with none, any spot off the puck and the other bubble whose centre is
    /// on the glass. Hidden once the rider has passed the fork.
    fileprivate func drawAlternativeBubbles(into ctx: CGContext,
                                            centerLat: Double, centerLon: Double,
                                            pxPerDegLon: Double, pxPerDegLat: Double,
                                            zoom: CGFloat) {
        guard !alternativeRoutes.isEmpty else { return }
        let theta = -lastHeading * .pi / 180.0
        let cosT = cos(theta), sinT = sin(theta)
        let z = Double(zoom)
        func project(_ c: CLLocationCoordinate2D) -> CGPoint? {
            let zx = (c.longitude - centerLon) * pxPerDegLon * z
            let zy = -(c.latitude - centerLat) * pxPerDegLat * z   // Y-DOWN
            return screenPoint(flatX: zx * cosT - zy * sinT, flatY: zx * sinT + zy * cosT)
        }
        let clear = Self.overlayClearance
        let puck = puckRect.insetBy(dx: -clear, dy: -clear)
        var placed: [CGRect] = []

        for alt in alternativeRoutes {
            // Belt-and-braces: never draw a bubble for an alt whose line the
            // renderer skips (< 2 points). `pushAlternativeRenders` already
            // filters these at the source, but keeping the guards symmetric
            // means a bubble can never orphan itself from its line
            // regardless of how the render list was built.
            guard alt.coords.count > 1, alt.coords.indices.contains(alt.forkIndex) else { continue }
            if Self.forkPassed(alt.coords[alt.forkIndex],
                               rider: CLLocationCoordinate2D(latitude: centerLat, longitude: centerLon),
                               routeAhead: routeAheadCoords) { continue }
            // The alt's line from the fork on, in screen px, up to the
            // farthest candidate (or the 3D horizon).
            var pts: [CGPoint] = []
            var len: CGFloat = 0
            for c in alt.coords[alt.forkIndex...] {
                guard let p = project(c) else { break }
                if let q = pts.last { len += hypot(p.x - q.x, p.y - q.y) }
                pts.append(p)
                if len > Self.etaPillMaxPx { break }
            }
            let label = alt.etaDeltaLabel
            let size = etaBubbleSize(label)
            func spot(_ isFree: (CGRect) -> Bool) -> CGPoint? {
                Self.etaPillCenter(along: pts, size: size, minPx: Self.etaPillMinPx,
                                   maxPx: Self.etaPillMaxPx, stepPx: Self.etaPillStepPx,
                                   junctionClearance: Self.etaPillJunctionClearance,
                                   isFree: isFree)
            }
            let glass = Self.visibleRadius - clear
            // A clear spot first; else draw it anyway, as long as its centre
            // is on the glass and it stays off the puck and the other bubble
            // (the turn card, the weather pill or the speed sign may then
            // cover part of it). Cameras/hazards are drawn
            // before it, so it always sits on top of those.
            guard let c = spot({ r in
                let card = CGPoint(x: min(max(Self.navCardCenter.x, r.minX), r.maxX),
                                   y: min(max(Self.navCardCenter.y, r.minY), r.maxY))
                let span = Self.visibleSpan(minY: r.minY, maxY: r.maxY)
                return r.minY >= 0 && r.maxY <= frameSize.height
                    && span.contains(r.minX) && span.contains(r.maxX)
                    && !r.intersects(puck)
                    && hypot(card.x - Self.navCardCenter.x, card.y - Self.navCardCenter.y)
                        > Self.navCardRadius + clear
                    && !placed.contains { $0.intersects(r) }
            }) ?? spot({ r in
                r.midY >= 0 && r.midY <= frameSize.height
                    && hypot(r.midX - Self.visibleCenter.x, r.midY - Self.visibleCenter.y) <= glass
                    && !r.intersects(puck) && !placed.contains { $0.intersects(r) }
            })
            else { continue }
            placed.append(CGRect(x: c.x - size.width / 2, y: c.y - size.height / 2,
                                 width: size.width, height: size.height))
            drawEtaBubble(into: ctx, at: c, label: label, size: size)
        }
    }

    // ponytail: candidates step 16 px with no hysteresis; the pill can hop
    // one step along its line when a rule flips. Add hysteresis if it shows.
    /// Nearest spot (px along the alternative's line) for the bubble centre:
    /// half a "+5 min" pill (~70 px wide) plus clearance off the fork; wider
    /// labels start one step later (the junction check rejects 48).
    fileprivate static let etaPillMinPx: CGFloat = 48
    fileprivate static let etaPillStepPx: CGFloat = 16
    fileprivate static let etaPillMaxPx: CGFloat = 144
    /// Gap (px) the pill keeps from the fork point itself.
    fileprivate static let etaPillJunctionClearance: CGFloat = 12

    private static let etaBubbleFontSize: CGFloat = 18
    private static let etaBubblePad = CGSize(width: 9, height: 5)

    private func etaBubbleLine(_ label: String) -> CTLine {
        let ink = UIColor(cgColor: currentStyle.alternativeBubbleInk)
        let attrs: [NSAttributedString.Key: Any] = [
            .font: UIFont.systemFont(ofSize: Self.etaBubbleFontSize, weight: .bold),
            .foregroundColor: ink,
        ]
        return CTLineCreateWithAttributedString(NSAttributedString(string: label, attributes: attrs))
    }

    /// Size of the pill `drawEtaBubble` draws for `label`.
    private func etaBubbleSize(_ label: String) -> CGSize {
        let w = CTLineGetImageBounds(etaBubbleLine(label), nil).width
        return CGSize(width: w + Self.etaBubblePad.width * 2,
                      height: Self.etaBubbleFontSize + Self.etaBubblePad.height * 2)
    }

    /// One upright rounded pill of `size` (`etaBubbleSize`) centred at `p`
    /// carrying the ETA-delta text.
    private func drawEtaBubble(into ctx: CGContext, at p: CGPoint, label: String, size: CGSize) {
        let line = etaBubbleLine(label)
        // Measure with a nil context (bounds relative to the origin). With
        // `ctx`, the bounds are offset by its current text position, which
        // saveGState/restoreGState don't reset — whatever an earlier text
        // draw in the frame left behind shifted the text out of the pill.
        let textBounds = CTLineGetImageBounds(line, nil)
        let pill = CGRect(x: p.x - size.width / 2, y: p.y - size.height / 2,
                          width: size.width, height: size.height)

        ctx.saveGState()
        // Pill background.
        ctx.setFillColor(currentStyle.alternativeBubbleFill)
        ctx.addPath(CGPath(roundedRect: pill, cornerWidth: size.height / 2,
                           cornerHeight: size.height / 2, transform: nil))
        ctx.fillPath()
        // Glyph box centred on `p` (baseline placed from the measured ink
        // bounds, not a font-size guess). The outer buffer is Y-DOWN; flip
        // locally so CoreText draws upright.
        ctx.textMatrix = .identity
        ctx.translateBy(x: p.x - textBounds.midX,
                        y: p.y + textBounds.midY)
        ctx.scaleBy(x: 1, y: -1)
        ctx.textPosition = .zero
        CTLineDraw(line, ctx)
        ctx.restoreGState()
    }

    // MARK: Map names

    private static func labelFontSize(_ kind: MapLabel.Kind) -> CGFloat { kind == .place ? 18 : 14 }

    /// The Rider style's names and numbers, upright and constant-size on the
    /// finished map: off the route line, the puck, the turn card, the bottom
    /// row, cameras, road signs and each other. A place whose spot is under a
    /// sign moves below or above it, the rest is left out. Pills and pins are
    /// drawn later, over them.
    fileprivate func drawMapLabels(_ labels: [MapLabel], into ctx: CGContext,
                                   centerLat: Double, centerLon: Double,
                                   pxPerDegLon: Double, pxPerDegLat: Double,
                                   zoom: CGFloat) {
        guard !labels.isEmpty else {
            scratch.shownLabels = []
            scratch.movedLabels = []
            return
        }
        let theta = -lastHeading * .pi / 180.0
        let cosT = cos(theta), sinT = sin(theta)
        let z = Double(zoom)
        func flat(_ lat: Double, _ lon: Double) -> CGPoint {
            let zx = (lon - centerLon) * pxPerDegLon * z
            let zy = -(lat - centerLat) * pxPerDegLat * z   // Y-DOWN
            return CGPoint(x: zx * cosT - zy * sinT, y: zx * sinT + zy * cosT)
        }

        let puck = puckCenter
        let top = CGFloat(framePerspective?.skyBand ?? 0)
        let bottom = frameSize.height - Self.progressBarZoneHeight
        // The ground on the glass, round the puck: from the sky down.
        let horizon = framePerspective?.row(Double(top)).flatY ?? -Double(puck.y)
        let ground = CGRect(x: -400, y: horizon, width: 800, height: 100 - horizon)
        var near: [(label: MapLabel, at: CGPoint, far: CGFloat)] = []
        for label in labels {
            let at = flat(label.latitude, label.longitude)
            guard ground.contains(at), let p = screenPoint(flatX: at.x, flatY: at.y),
                  p.y > top, p.y < bottom, p.x > 0, p.x < frameSize.width else { continue }
            near.append((label, p, hypot(p.x - puck.x, p.y - puck.y)))
        }
        near.sort { ($0.label.rank, $0.far) < ($1.label.rank, $1.far) }

        let markers = (roadHazards.map { ($0.lat, $0.lon) }
            + speedCameras.map { ($0.coordinate.latitude, $0.coordinate.longitude) }).compactMap { lat, lon -> CGRect? in
            let at = flat(lat, lon)
            return screenPoint(flatX: at.x, flatY: at.y).map(Self.markerBox)
        }

        let known = scratch.shownLabels
        let best = near.filter { known.contains($0.label) } + near.filter { !known.contains($0.label) }.prefix(60)
        var lines: [MapLabel: CTLine] = [:]
        var ownSpot: [MapLabel: CGRect] = [:]
        var candidates: [MapLabelLayout.Candidate] = []
        for (label, p, _) in best {
            let size = Self.labelFontSize(label.kind), isRef = label.kind == .ref
            let attrs: [NSAttributedString.Key: Any] = [
                .font: UIFont.systemFont(ofSize: size, weight: .bold),
                NSAttributedString.Key(kCTForegroundColorFromContextAttributeName as String): true,
            ]
            let line = CTLineCreateWithAttributedString(NSAttributedString(string: label.text, attributes: attrs))
            lines[label] = line
            let w = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil)) + (isRef ? 10 : 4)
            let h = size + (isRef ? 6 : 4)
            let rect = CGRect(x: (p.x - w / 2).rounded(), y: (p.y - h / 2).rounded(), width: w, height: h)
            ownSpot[label] = rect
            let spots = label.kind == .place
                ? MapLabelLayout.spots(rect, markers: markers, moved: scratch.movedLabels.contains(label)) : [rect]
            candidates += spots.map { MapLabelLayout.Candidate(label: label, rect: $0) }
        }

        // The route line where it is on the glass.
        var route: [(CGPoint, CGPoint)] = []
        var last: CGPoint?
        for c in routeDrawCoords {
            let p = flat(c.latitude, c.longitude)
            // Clipped before the camera: a straight road has points far apart.
            if let last, let part = MapLabelLayout.clip(last, p, to: ground),
               let a = screenPoint(flatX: part.0.x, flatY: part.0.y),
               let b = screenPoint(flatX: part.1.x, flatY: part.1.y) { route.append((a, b)) }
            last = p
        }
        let puckBox = puckRect
        let chosen = MapLabelLayout.choose(candidates, shown: known) { rect, shown in
            // Half the route line with its casing is 5.5 px.
            let gap: CGFloat = shown ? 6 : 10
            let r = rect.insetBy(dx: -gap, dy: -gap)
            let span = Self.visibleSpan(minY: r.minY, maxY: r.maxY)
            guard r.minY >= top, r.maxY <= bottom, span.contains(r.minX), span.contains(r.maxX),
                  !r.intersects(puckBox) else { return false }
            let clear = shown ? rect : rect.insetBy(dx: -MapLabelLayout.markerGap, dy: -MapLabelLayout.markerGap)
            guard !markers.contains(where: { $0.intersects(clear) }) else { return false }
            let card = Self.navCardCenter
            let dx = min(max(card.x, r.minX), r.maxX) - card.x
            let dy = min(max(card.y, r.minY), r.maxY) - card.y
            guard hypot(dx, dy) > Self.navCardRadius else { return false }
            return !route.contains { MapLabelLayout.clip($0.0, $0.1, to: r) != nil }
        }
        scratch.shownLabels = Set(chosen.map(\.label))
        scratch.movedLabels = Set(chosen.filter { $0.rect != ownSpot[$0.label] }.map(\.label))

        let dark = currentStyle.palette == .dark
        let ink = CGColor(gray: dark ? 0.95 : 0.1, alpha: 1), halo = CGColor(gray: dark ? 0.05 : 1, alpha: 1)
        let white = CGColor(gray: 1, alpha: 1)
        for c in chosen {
            guard let line = lines[c.label] else { continue }
            let size = Self.labelFontSize(c.label.kind), isRef = c.label.kind == .ref
            ctx.saveGState()
            if isRef {
                ctx.addPath(CGPath(roundedRect: c.rect, cornerWidth: 4, cornerHeight: 4, transform: nil))
                ctx.setFillColor(CGColor(red: 0.12, green: 0.37, blue: 0.75, alpha: 1))
                ctx.setStrokeColor(white)
                ctx.setLineWidth(1.5)
                ctx.drawPath(using: .fillStroke)
            }
            // Flip locally, as in `drawEtaBubble`. Capitals are ~0.7 em tall.
            ctx.textMatrix = .identity
            ctx.translateBy(x: c.rect.minX + (isRef ? 5 : 2), y: c.rect.midY + size * 0.35)
            ctx.scaleBy(x: 1, y: -1)
            if !isRef {
                ctx.setTextDrawingMode(.stroke)
                ctx.setStrokeColor(halo)
                ctx.setLineWidth(4)
                ctx.setLineJoin(.round)
                ctx.textPosition = .zero
                CTLineDraw(line, ctx)
            }
            ctx.setTextDrawingMode(.fill)
            ctx.setFillColor(isRef ? white : ink)
            ctx.textPosition = .zero
            CTLineDraw(line, ctx)
            ctx.restoreGState()
        }
    }

    // MARK: Speed cameras

    /// The room a camera or road sign centred at `p` takes: the triangle
    /// reaches 23 px up, the discs and square signs 17 px down.
    private static func markerBox(at p: CGPoint) -> CGRect {
        CGRect(x: p.x - 20, y: p.y - 23, width: 40, height: 40)
    }

    /// Plot each speed camera at its projected screen position. Re-applies
    /// the SAME composite transform the tile/polyline path uses (forward
    /// bias → heading rotation → zoom → geo-delta in px), computed by hand
    /// so we can then draw the icon UPRIGHT in the flat outer ctx. Cameras
    /// whose projected position falls outside the frame (+ margin) are
    /// culled.
    fileprivate func drawSpeedCameras(into ctx: CGContext,
                                      centerLat: Double, centerLon: Double,
                                      pxPerDegLon: Double, pxPerDegLat: Double,
                                      zoom: CGFloat) {
        guard !speedCameras.isEmpty || !roadHazards.isEmpty else { return }

        let theta = -lastHeading * .pi / 180.0
        let cosT = cos(theta), sinT = sin(theta)
        // Keep the whole projection in Double; CGFloat↔Double don't mix
        // implicitly in Swift, and the geo-deltas are already Double. We
        // narrow to CGFloat only at the final CGPoint.
        // `zoom` is the effective DRAW zoom (currentZoom × layerScale) so
        // markers land on the route regardless of which quality layer's
        // tile — and thus which pxPerDeg — supplied this frame.
        let z = Double(zoom)
        let w = Double(frameSize.width), h = Double(frameSize.height)

        // Geo point → screen point of the marker, nil when off-frame.
        func marker(_ lat: Double, _ lon: Double) -> CGPoint? {
            // Geo-delta in unrotated pixels (same formula as the polyline).
            let dx = (lon - centerLon) * pxPerDegLon
            let dy = -(lat - centerLat) * pxPerDegLat  // Y-DOWN: north = -y
            // Apply zoom, then the heading rotation (CGAffineTransform
            // rotation matrix), then the anchor translate. This reproduces
            // ctx.translate(anchor) · rotate(theta) · scale(z) acting on
            // the point — i.e. exactly where the tile path would put it.
            let zx = dx * z, zy = dy * z
            let rx = zx * cosT - zy * sinT
            let ry = zx * sinT + zy * cosT
            // Puck + offset when flat; through the camera when tilted.
            guard let p = screenPoint(flatX: rx, flatY: ry) else { return nil }
            let sx = Double(p.x), sy = Double(p.y)

            // Cull off-frame markers. The margin must clear the enlarged
            // disc (r=15); the extra horizontal slack is left over from the
            // since-removed speed pill to its right.
            guard sx > -72, sx < w + 72,
                  sy > -28, sy < h + 28 else { return nil }
            return CGPoint(x: sx, y: sy)
        }

        // Hazards first, so a camera on top of a bump stays whole.
        for hazard in roadHazards {
            if let p = marker(hazard.lat, hazard.lon) { drawHazardMarker(into: ctx, at: p, kind: hazard.kind) }
        }
        for cam in speedCameras {
            if let p = marker(cam.coordinate.latitude, cam.coordinate.longitude) {
                drawCameraMarker(into: ctx, at: p, camera: cam)
            }
        }
    }

    /// One upright road-hazard marker centred at `p`: the European warning
    /// sign (white triangle, red rim, white outline like the camera disc)
    /// with a black glyph: a hump for a speed bump, a St Andrew's cross for
    /// a level crossing, two waves for a ford, "!" for a warning sign; a blue
    /// sign with a boom gate for a toll booth or a border crossing (34 px, the
    /// camera disc's size). The triangle is 40 px wide; both read at the same
    /// glance after H.264.
    private func drawHazardMarker(into ctx: CGContext, at p: CGPoint, kind: RoadHazard.Kind) {
        ctx.saveGState()
        ctx.translateBy(x: p.x, y: p.y)
        let white = CGColor(red: 1, green: 1, blue: 1, alpha: 1)
        if kind == .toll || kind == .border {
            // Not a danger: a blue information sign (camera-disc size, white
            // outline) with a white boom gate. ponytail: one glyph for both,
            // the voice tells them apart; own glyphs if riders mix them up.
            let blue = CGColor(red: 0.0, green: 0.36, blue: 0.70, alpha: 1)
            ctx.setFillColor(white)
            ctx.addPath(CGPath(roundedRect: CGRect(x: -17, y: -17, width: 34, height: 34),
                               cornerWidth: 6, cornerHeight: 6, transform: nil))
            ctx.fillPath()
            ctx.setFillColor(blue)
            ctx.addPath(CGPath(roundedRect: CGRect(x: -15, y: -15, width: 30, height: 30),
                               cornerWidth: 5, cornerHeight: 5, transform: nil))
            ctx.fillPath()
            ctx.setFillColor(white)
            ctx.fill(CGRect(x: -12, y: 7, width: 10, height: 4))      // foot
            ctx.fill(CGRect(x: -9, y: -10, width: 4, height: 18))     // post
            ctx.fill(CGRect(x: -9, y: -6, width: 22, height: 6))      // arm
            ctx.setFillColor(CGColor(red: 0.90, green: 0.16, blue: 0.16, alpha: 1))
            ctx.fill(CGRect(x: -1, y: -6, width: 4, height: 6))       // red bands
            ctx.fill(CGRect(x: 7, y: -6, width: 4, height: 6))
            ctx.restoreGState()
            return
        }
        // Apex up, circumradius `r`, centroid on `p`.
        func triangle(_ r: CGFloat, _ color: CGColor) {
            ctx.setFillColor(color)
            ctx.move(to: CGPoint(x: 0, y: -r))
            ctx.addLine(to: CGPoint(x: r * 0.866, y: r * 0.5))
            ctx.addLine(to: CGPoint(x: -r * 0.866, y: r * 0.5))
            ctx.closePath()
            ctx.fillPath()
        }
        triangle(23, white)
        triangle(20, CGColor(red: 0.90, green: 0.16, blue: 0.16, alpha: 1))
        triangle(14.5, white)

        // Glyph in the wide lower part of the white field (y −4…7).
        let ink = CGColor(red: 0, green: 0, blue: 0, alpha: 1)
        ctx.setFillColor(ink)
        ctx.setStrokeColor(ink)
        ctx.setLineCap(.round)
        switch kind {
        case .bump:
            ctx.fill(CGRect(x: -9, y: 4.5, width: 18, height: 2))       // road
            ctx.saveGState()
            ctx.clip(to: CGRect(x: -10, y: -10, width: 20, height: 14.5))
            ctx.fillEllipse(in: CGRect(x: -6, y: -1.5, width: 12, height: 12))   // hump
            ctx.restoreGState()
        case .levelCrossing:
            ctx.setLineWidth(2.6)
            ctx.move(to: CGPoint(x: -6, y: -3)); ctx.addLine(to: CGPoint(x: 6, y: 6))
            ctx.move(to: CGPoint(x: 6, y: -3)); ctx.addLine(to: CGPoint(x: -6, y: 6))
            ctx.strokePath()
        case .warning:
            ctx.addPath(CGPath(roundedRect: CGRect(x: -1.6, y: -6.5, width: 3.2, height: 8),
                               cornerWidth: 1.4, cornerHeight: 1.4, transform: nil))
            ctx.fillPath()
            ctx.fillEllipse(in: CGRect(x: -1.7, y: 3, width: 3.4, height: 3.4))
        case .toll, .border:
            break   // drawn above
        case .ford:
            ctx.setLineWidth(2.2)
            for (y, half) in [(CGFloat(0), CGFloat(6.5)), (CGFloat(4.5), CGFloat(8.5))] {
                ctx.move(to: CGPoint(x: -half, y: y))
                ctx.addQuadCurve(to: CGPoint(x: 0, y: y), control: CGPoint(x: -half / 2, y: y - 3))
                ctx.addQuadCurve(to: CGPoint(x: half, y: y), control: CGPoint(x: half / 2, y: y + 3))
            }
            ctx.strokePath()
        }
        ctx.restoreGState()
    }

    /// One upright camera marker centred at screen point `p` (Y-DOWN outer
    /// ctx). A disc in the camera's accent colour with a camera body cut
    /// into it. Section/average-speed cameras get a violet accent to set
    /// them apart from spot cameras (red).
    private func drawCameraMarker(into ctx: CGContext, at p: CGPoint, camera: SpeedCamera) {
        let accent: CGColor = camera.isSection
            ? CGColor(red: 0.55, green: 0.30, blue: 0.85, alpha: 1.0)   // violet — section
            : CGColor(red: 0.90, green: 0.16, blue: 0.16, alpha: 1.0)   // red — spot

        ctx.saveGState()
        ctx.translateBy(x: p.x, y: p.y)

        // Marker disc (with white outline for contrast over any tile).
        // Enlarged from r=11 to r=15 on rider feedback (6/2026: "make the
        // icon bigger") — easier to spot at a glance on the dash.
        let r: CGFloat = 15
        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        ctx.fillEllipse(in: CGRect(x: -r - 2, y: -r - 2, width: (r + 2) * 2, height: (r + 2) * 2))
        ctx.setFillColor(accent)
        ctx.fillEllipse(in: CGRect(x: -r, y: -r, width: r * 2, height: r * 2))

        // Camera body (white): a rounded rect + a lens circle + a small
        // viewfinder bump, all inside the disc. Scaled with the disc.
        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        let body = CGRect(x: -10, y: -6.5, width: 20, height: 13)
        ctx.addPath(CGPath(roundedRect: body, cornerWidth: 3, cornerHeight: 3, transform: nil))
        ctx.fillPath()
        // viewfinder bump on top-left
        ctx.fill(CGRect(x: -8, y: -9.5, width: 5.5, height: 3.5))
        // lens hole (accent shows through)
        ctx.setFillColor(accent)
        ctx.fillEllipse(in: CGRect(x: -3.8, y: -3.8, width: 7.6, height: 7.6))

        ctx.restoreGState()

        // The speed number that used to sit on a pill to the right of the
        // marker was removed on rider feedback (8/2026: "the number next to
        // the camera looks ugly — drop the speed, keep just the camera
        // icon"). The posted limit still shows on the dedicated speed-limit
        // roundel; the camera marker is now the pictograph alone, which
        // reads far cleaner on the small dash after H.264 subsampling.
    }

    /// Convert an internal km/h limit to the number shown to the rider,
    /// honouring the imperial units setting. Used by the posted-limit sign
    /// (the camera marker no longer shows a number). Like a real road sign, the caller renders the bare
    /// number — the disc shape / context conveys the unit.
    static func displayLimit(kmh: Int, imperial: Bool) -> Int {
        imperial ? Int((Double(kmh) / 1.609344).rounded()) : kmh
    }

    // MARK: Speed-limit sign

    /// Outer diameter (px) of the speed-limit sign disc. Exposed as a
    /// constant so the weather pill, sunset pill and section panel can
    /// position against it.
    fileprivate static let speedLimitSignDiameter: CGFloat = 62
    /// Margin (px) from the frame edges, matched to the weather pill.
    fileprivate static let speedLimitSignMargin: CGFloat = 12

    /// Draw the posted speed-limit sign in the bottom-right corner: a
    /// European circular sign — white field, thick red ring, black number.
    /// Transform-independent (flat outer ctx) so it sits in a fixed screen
    /// spot regardless of map rotation/zoom, exactly like the weather pill.
    /// No-op unless `shouldDrawSpeedLimit`.
    fileprivate func drawSpeedLimitSign(into ctx: CGContext) {
        guard shouldDrawSpeedLimit, let kmh = currentLimitKmh else { return }

        // Value + (no) unit. A real road sign carries no unit text — the
        // disc shape IS the unit — so we show the bare number. Imperial
        // riders see the mph-converted number (OSM maxspeed is km/h), via
        // the shared `displayLimit` helper.
        let value = Self.displayLimit(kmh: kmh, imperial: speedLimitImperial)
        let label = "\(value)"

        let d = Self.speedLimitSignDiameter
        let margin = Self.speedLimitSignMargin
        let r = d / 2
        // Bottom-right anchor (Y-DOWN: bottom = large y).
        let cx = frameSize.width - margin - r
        let cy = frameSize.height - margin - r

        ctx.saveGState()

        // Soft drop shadow so the sign lifts off busy map tiles.
        ctx.setShadow(offset: CGSize(width: 0, height: 1),
                      blur: 3, color: CGColor(red: 0, green: 0, blue: 0, alpha: 0.55))

        // White field (full disc).
        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        ctx.fillEllipse(in: CGRect(x: cx - r, y: cy - r, width: d, height: d))
        ctx.setShadow(offset: .zero, blur: 0, color: nil)   // shadow only on the base disc

        // Red ring: drawn as a stroked circle whose line width is the ring
        // thickness (~16% of the diameter, like the real sign).
        let ringW = d * 0.16
        let ringR = r - ringW / 2 - 1   // inset so the stroke stays inside the disc
        ctx.setStrokeColor(CGColor(red: 0.86, green: 0.12, blue: 0.12, alpha: 1.0))
        ctx.setLineWidth(ringW)
        ctx.strokeEllipse(in: CGRect(x: cx - ringR, y: cy - ringR,
                                     width: ringR * 2, height: ringR * 2))

        ctx.restoreGState()

        // Black number, centred in the white field. The glyphs must clear
        // the red ring for ANY value — a wide 2-digit limit like "90" or a
        // 3-digit "130" — so instead of a fixed font fraction (which scales
        // WITH the disc and so always kept the same ring overlap) we
        // width-fit: start from a comfortable size and shrink to the inner
        // white field if the measured text would touch the ring. Fixes the
        // "90 kisses the ring" report (rider feedback 6/2026).
        let innerFieldD = d - 2 * ringW          // white field inside the ring
        let maxTextWidth = innerFieldD * 0.72    // headroom for the round ring
        var fontSize: CGFloat = d * 0.50
        var font = UIFont.systemFont(ofSize: fontSize, weight: .bold)
        var textSize = (label as NSString).size(withAttributes: [.font: font])
        if textSize.width > maxTextWidth {
            fontSize *= maxTextWidth / textSize.width
            font = UIFont.systemFont(ofSize: fontSize, weight: .bold)
            textSize = (label as NSString).size(withAttributes: [.font: font])
        }
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: UIColor.black,
        ]
        let textOrigin = CGPoint(x: cx - textSize.width / 2,
                                 y: cy - textSize.height / 2)
        UIGraphicsPushContext(ctx)
        (label as NSString).draw(at: textOrigin, withAttributes: attrs)
        UIGraphicsPopContext()
    }

    // MARK: - Average-speed section panel

    /// Panel size (px). Sits in the sign's row, left of the sign's slot
    /// (always the same spot, sign shown or not), top-aligned 2 px above
    /// the sign so its bottom clears the progress-bar marker (top at y=276).
    /// Measured against the round dash glass: the panel's outer corner is
    /// ~80 px inside the visible circle.
    fileprivate static let sectionPanelSize = CGSize(width: 110, height: 48)
    fileprivate static let sectionPanelGap: CGFloat = 8

    /// "Ø 74 km/h" + a progress mini-bar + "630 m" left. White figure under
    /// the limit, red figure / border / bar over it (same tolerance as the
    /// sign). Limit = the section's own `maxspeed`, else the matched road.
    fileprivate func drawSpeedSectionPanel(into ctx: CGContext) {
        guard let r = speedSection else { return }

        let size = Self.sectionPanelSize
        let margin = Self.speedLimitSignMargin
        let signTop = frameSize.height - margin - Self.speedLimitSignDiameter
        let panel = CGRect(
            x: frameSize.width - margin - Self.speedLimitSignDiameter - Self.sectionPanelGap - size.width,
            y: signTop - 2,
            width: size.width, height: size.height)

        let limit = r.limitKmh ?? currentLimitKmh
        var over = false
        if let avg = r.averageKmh, let limit {
            over = avg > Double(limit) + speedLimitToleranceKmh
        }
        let red = CGColor(red: 0.93, green: 0.20, blue: 0.18, alpha: 1)
        let grey = CGColor(red: 0.62, green: 0.64, blue: 0.67, alpha: 1)
        let accent = over ? red : grey

        // Backdrop — same look as the weather pill (solid, see there).
        ctx.saveGState()
        let path = CGPath(roundedRect: panel, cornerWidth: 9, cornerHeight: 9, transform: nil)
        ctx.addPath(path)
        ctx.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: 1))
        ctx.fillPath()
        ctx.addPath(path)
        ctx.setStrokeColor(accent)
        ctx.setLineWidth(over ? 2 : 1.5)
        ctx.strokePath()

        // Mini-bar: share of the section already ridden.
        let padX: CGFloat = 8
        let barRect = CGRect(x: panel.minX + padX, y: panel.maxY - 13, width: 40, height: 5)
        let done = r.lengthMeters > 0
            ? CGFloat(max(0, min(1, 1 - r.remainingMeters / r.lengthMeters))) : 0
        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.25))
        ctx.fill(barRect)
        ctx.setFillColor(over ? red : CGColor(red: 1, green: 1, blue: 1, alpha: 0.9))
        ctx.fill(CGRect(x: barRect.minX, y: barRect.minY, width: barRect.width * done, height: barRect.height))
        ctx.restoreGState()

        // Text. Average in the rider's units; "--" for the first seconds.
        let unit = speedLimitImperial ? "mph" : "km/h"
        let avgText = r.averageKmh.map {
            "Ø \(Int((speedLimitImperial ? $0 / 1.609344 : $0).rounded()))"
        } ?? "Ø --"
        // Fine-grained countdown — sections are 0.2–2.5 km, so the pill's
        // "1 km" / 500 ft steps would hide most of it. Metres to the nearest
        // 10; imperial feet to the nearest 50 below 0.2 mi, then 0.1 mi.
        let remText: String
        if speedLimitImperial {
            let ft = r.remainingMeters * 3.280839895
            remText = ft < 1056
                ? "\(Int((ft / 50).rounded()) * 50) ft"
                : String(format: "%.1f mi", r.remainingMeters / 1609.344)
        } else {
            remText = "\(Int((r.remainingMeters / 10).rounded()) * 10) m"
        }

        let white = UIColor.white
        var big: [NSAttributedString.Key: Any] = [
            .font: UIFont.systemFont(ofSize: 22, weight: .bold),
            .foregroundColor: over ? UIColor(cgColor: red) : white,
        ]
        let small: [NSAttributedString.Key: Any] = [
            .font: UIFont.systemFont(ofSize: 12, weight: .semibold),
            .foregroundColor: white.withAlphaComponent(0.85),
        ]
        // Width-fit the top row ("Ø 130 km/h" is the widest) — same idea
        // as the sign's number fit.
        let rowW = (avgText as NSString).size(withAttributes: big).width + 4
            + (unit as NSString).size(withAttributes: small).width
        let maxRowW = size.width - 2 * padX
        if rowW > maxRowW {
            big[.font] = UIFont.systemFont(ofSize: 22 * maxRowW / rowW, weight: .bold)
        }
        let rem: [NSAttributedString.Key: Any] = [
            .font: UIFont.systemFont(ofSize: 13, weight: .semibold),
            .foregroundColor: white,
        ]
        UIGraphicsPushContext(ctx)
        let avgSize = (avgText as NSString).size(withAttributes: big)
        (avgText as NSString).draw(at: CGPoint(x: panel.minX + padX, y: panel.minY + 2), withAttributes: big)
        (unit as NSString).draw(at: CGPoint(x: panel.minX + padX + avgSize.width + 4, y: panel.minY + 11),
                                withAttributes: small)
        let remSize = (remText as NSString).size(withAttributes: rem)
        (remText as NSString).draw(at: CGPoint(x: panel.maxX - padX - remSize.width,
                                               y: barRect.midY - remSize.height / 2),
                                   withAttributes: rem)
        UIGraphicsPopContext()
    }

    // MARK: - Route progress bar

    /// Height (px) of the bottom-edge progress bar. Thin — a sleek HUD
    /// accent, not a chunky UI element, on the 526×300 dash.
    fileprivate static let progressBarHeight: CGFloat = 6

    /// Fraction of the dash width the bar spans. Centred and kept short so
    /// it doesn't collide with the weather / speed-limit pills near the
    /// edges — 66% leaves generous margins on both sides.
    ///
    /// NOTE: only used as a fallback. The bar is normally laid out with the
    /// explicit asymmetric margins below so its LEFT end clears the dash's
    /// own maneuver glyph (bottom-left turn card), which was overlapping the
    /// start of a centred bar (rider photo, 8/2026).
    fileprivate static let progressBarWidthFraction: CGFloat = 0.66

    /// Left inset (px) of the progress bar. The Tripper dash draws its own
    /// turn card over the bottom-left (`navCardCenter` / `navCardRadius`).
    /// At the bar's height (y 275–295) that disc plus `overlayClearance`
    /// reaches x ≈ 134; the position chevron overhangs the bar's start by
    /// 12 px, so the bar starts at 146 and the done/grey end is never
    /// hidden under the card.
    fileprivate static let progressBarLeftInset: CGFloat = 146

    /// Right inset (px) of the progress bar — matches the old centred bar's
    /// right margin so the ahead/blue end still clears the bottom-right
    /// weather / speed-limit pills.
    fileprivate static let progressBarRightInset: CGFloat = 90

    /// Gap (px) between the bar and the bottom edge, so the marker fits.
    fileprivate static let progressBarBottomMargin: CGFloat = 12

    /// Half-height (px) of the position chevron; it overhangs the bar.
    fileprivate static let progressMarkerHalfHeight: CGFloat = 9

    /// Height (px) from the bottom edge that the bar + chevron (+ its 2-px
    /// stroke) occupy. Bottom-row overlays (weather pill) sit above it.
    fileprivate static var progressBarZoneHeight: CGFloat {
        progressBarBottomMargin + progressBarHeight / 2 + progressMarkerHalfHeight + 1
    }

    // MARK: Dash geometry (docs/dash-visible-area.md, measured ±3 px)

    /// The dash's round glass shows only this circle of the 526×300 frame.
    nonisolated static let visibleCenter = CGPoint(x: 262, y: 263)
    nonisolated static let visibleRadius: CGFloat = 264
    /// While navigating, and in a free ride (`freeRideCircle`), the dash
    /// draws its own turn card (glyph + distance) over the stream as this disc.
    static let navCardCenter = CGPoint(x: 79, y: 228)
    static let navCardRadius: CGFloat = 68
    /// Gap (px) fixed overlays keep from the glass edge, the turn card and
    /// the heading puck — covers the ±3 px measurement error.
    fileprivate static let overlayClearance: CGFloat = 4
    /// Height (px) of the weather and sunset pills.
    fileprivate static let weatherPillHeight: CGFloat = 40

    /// Visible x range, inset by `overlayClearance`, that holds for every
    /// row in `minY...maxY` — i.e. at the row farthest from the circle's
    /// centre. A rect inside it is fully on the glass.
    fileprivate static func visibleSpan(minY: CGFloat, maxY: CGFloat) -> ClosedRange<CGFloat> {
        let dy = max(abs(minY - visibleCenter.y), abs(maxY - visibleCenter.y))
        let r = visibleRadius - overlayClearance
        let half = max(0, r * r - dy * dy).squareRoot()
        return (visibleCenter.x - half)...(visibleCenter.x + half)
    }

    /// Bottom-row compass: the heading the map is rotated to (`lastHeading`,
    /// so compass and map always agree). A strip of N / NE / E... letters
    /// with short 15° ticks below them slides under a box with the exact
    /// degrees, centred under the puck. Letters and ticks have a row each:
    /// on one line, ticks as tall as the letters hid them (rider, 1/2027).
    /// Starts at `progressBarLeftInset` like the progress bar, and the box
    /// fits between the puck and the strip. Drawn whenever the bar isn't:
    /// always in Compass mode, in free ride in Route progress mode.
    fileprivate func drawCompassTape(into ctx: CGContext) {
        guard bottomRow != .off, rideProgress == nil else { return }
        let cx = puckCenter.x
        let half = cx - Self.progressBarLeftInset
        let top: CGFloat = 278
        let corner: CGFloat = 8
        // Down to the frame's edge: the lower round corners fall outside it.
        let strip = CGRect(x: cx - half, y: top, width: 2 * half, height: frameSize.height - top + corner)
        let gold = CGColor(red: 0.83, green: 0.63, blue: 0.16, alpha: 1)

        let stripPath = CGPath(roundedRect: strip, cornerWidth: corner, cornerHeight: corner, transform: nil)

        ctx.saveGState()
        ctx.addPath(stripPath)
        ctx.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: 1))
        ctx.fillPath()

        // 16 pt letters and 2 px ticks: readable at a glance (rider, 11/2026).
        let fontSize: CGFloat = 16
        let baseline: CGFloat = 293.5
        func drawCentred(_ text: String, baseline: CGFloat, color: UIColor) {
            let font = UIFont.systemFont(ofSize: fontSize, weight: Self.overlayTextWeight)
            let w = (text as NSString).size(withAttributes: [.font: font]).width
            Self.drawText(text, in: ctx, at: CGPoint(x: -w / 2, y: baseline - fontSize),
                          width: w + 4, fontSize: fontSize, bold: true, color: color)
        }
        ctx.saveGState()
        ctx.addPath(stripPath)
        ctx.clip()
        for mark in Self.compassTapeMarks(heading: lastHeading, halfWidth: half) {
            // Fade towards the ends; the clip cuts what still reaches past them.
            let alpha = min(1, (half - abs(mark.dx)) / 26)
            ctx.saveGState()
            ctx.translateBy(x: cx + mark.dx, y: 0)
            let tickTop: CGFloat = mark.label == nil ? 296 : 295
            let grey: CGFloat = mark.label == nil ? 0.72 : 1
            ctx.setFillColor(CGColor(red: grey, green: grey, blue: grey, alpha: alpha))
            ctx.fill(CGRect(x: -1, y: tickTop, width: 2, height: 299 - tickTop))
            if let label = mark.label {
                let color = label == "N" ? UIColor(red: 0.93, green: 0.20, blue: 0.18, alpha: 1) : .white
                drawCentred(label, baseline: baseline, color: color.withAlphaComponent(alpha))
            }
            ctx.restoreGState()
        }
        ctx.restoreGState()

        // Where the bike points: a box with the degrees, its tip on the strip.
        ctx.translateBy(x: cx, y: 0)
        let boxHalf: CGFloat = 19
        let boxLine: CGFloat = 1.5
        let boxTop = puckRect.maxY + Self.overlayClearance + boxLine / 2
        let boxBottom: CGFloat = 278
        let degreesBaseline: CGFloat = 276
        let box = CGMutablePath()
        box.addLines(between: [CGPoint(x: -boxHalf, y: boxTop), CGPoint(x: boxHalf, y: boxTop),
                               CGPoint(x: boxHalf, y: boxBottom), CGPoint(x: 5, y: boxBottom),
                               CGPoint(x: 0, y: boxBottom + 3), CGPoint(x: -5, y: boxBottom),
                               CGPoint(x: -boxHalf, y: boxBottom)])
        box.closeSubpath()
        ctx.addPath(box)
        ctx.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: 1))
        ctx.fillPath()
        ctx.addPath(box)
        ctx.setStrokeColor(gold)
        ctx.setLineWidth(boxLine)
        ctx.strokePath()
        drawCentred(String(Self.compassDegrees(lastHeading)), baseline: degreesBaseline, color: .white)
        ctx.setFillColor(gold)
        ctx.fill(CGRect(x: -1, y: 295, width: 2, height: 4))
        ctx.restoreGState()
    }

    /// Whole degrees 0...359 for any heading: 359.6 and -0.4 are both 0.
    nonisolated static func compassDegrees(_ heading: Double) -> Int {
        ((Int(heading.rounded()) % 360) + 360) % 360
    }

    /// Compass marks every 15° within `halfWidth` px of the centre for a
    /// heading (degrees CW from north): x offset from the centre (east of
    /// the heading is right) and the cardinal / intercardinal label on
    /// multiples of 45°, `nil` for a plain tick. Wraps through north.
    /// At 2 px per degree the strip always shows two or three letters.
    nonisolated static func compassTapeMarks(heading: Double, halfWidth: CGFloat,
                                             pxPerDegree: CGFloat = 2) -> [(dx: CGFloat, label: String?)] {
        let names = ["N", "NE", "E", "SE", "S", "SW", "W", "NW"]
        let span = Double(halfWidth / pxPerDegree)
        var out: [(dx: CGFloat, label: String?)] = []
        var deg = ((heading - span) / 15).rounded(.up) * 15
        while deg <= heading + span {
            let norm = compassDegrees(deg)
            out.append((CGFloat(deg - heading) * pxPerDegree, norm % 45 == 0 ? names[norm / 45] : nil))
            deg += 15
        }
        return out
    }

    /// Draw the ride-progress bar along the BOTTOM EDGE between the left/
    /// right insets (centred 66% fallback). DONE portion (left) is grey; the REMAINING
    /// portion (right) is blue; a red right-pointing chevron marks the
    /// current position, overhanging the bar. No traffic tint — we have no per-segment live
    /// traffic, so the bar makes no green/amber/red claim (a BYOK provider
    /// would be needed; see routing-engines.md). Transform-independent —
    /// called on the flat outer `ctx` after the map is composited, in
    /// Y-DOWN pixel space, exactly like the pills/sign. No-op unless the
    /// nav pump pushed a `rideProgress` (feature off / not navigating).
    fileprivate func drawProgressBar(into ctx: CGContext) {
        guard let p = rideProgress else { return }

        let h = Self.progressBarHeight
        // Asymmetric layout: LEFT inset clears the dash's own maneuver glyph
        // (bottom-left turn card), RIGHT inset clears the bottom-right pills.
        // Fall back to a centred 66% bar if the insets don't fit the frame
        // (shouldn't happen at 526 px, but keeps the bar sane on any size).
        var x0 = Self.progressBarLeftInset
        var barW = frameSize.width - Self.progressBarLeftInset - Self.progressBarRightInset
        if barW < 80 {
            barW = (frameSize.width * Self.progressBarWidthFraction).rounded()
            x0 = ((frameSize.width - barW) / 2).rounded()
        }
        x0 = x0.rounded()
        barW = barW.rounded()
        let y = frameSize.height - h - Self.progressBarBottomMargin   // Y-DOWN
        let frac = CGFloat(max(0, min(1, p.fraction)))
        let splitX = x0 + (barW * frac).rounded()

        // Colours.
        let doneGrey = CGColor(red: 0.55, green: 0.57, blue: 0.60, alpha: 0.95)
        let aheadBlue = CGColor(red: 0.16, green: 0.52, blue: 0.96, alpha: 0.98)

        let barRect = CGRect(x: x0, y: y, width: barW, height: h)
        let radius = h / 2                         // fully rounded (pill) ends
        let pill = CGPath(roundedRect: barRect, cornerWidth: radius,
                          cornerHeight: radius, transform: nil)

        ctx.saveGState()

        // Clip everything that follows to the rounded pill so the fills and
        // the split inherit the rounded ends.
        ctx.addPath(pill)
        ctx.clip()

        // DONE portion (left) — grey.
        if splitX > x0 {
            ctx.setFillColor(doneGrey)
            ctx.fill(CGRect(x: x0, y: y, width: splitX - x0, height: h))
        }

        // ROAD-AHEAD portion (right) — blue.
        if splitX < x0 + barW {
            ctx.setFillColor(aheadBlue)
            ctx.fill(CGRect(x: splitX, y: y, width: x0 + barW - splitX, height: h))
        }

        // Weather-hazard band — a coloured segment marking WHERE on the
        // route a known hazard sits (e.g. rain 15 km ahead). Amber for a
        // caution, red for a warning. Drawn over the blue ahead-fill (a
        // hazard is by definition ahead of the current split), clipped to
        // the pill, wide enough to read on the 526-px dash. Centred on the
        // hazard fraction. Only when we actually located a hazard.
        if let hf = p.hazardFraction {
            let hazardColor: CGColor = p.hazardIsWarning
                ? CGColor(red: 0.93, green: 0.20, blue: 0.18, alpha: 1.0)   // red
                : CGColor(red: 1.0,  green: 0.60, blue: 0.0,  alpha: 1.0)   // amber
            ctx.setFillColor(hazardColor)
            if let sf = p.hazardStartFraction, let ef = p.hazardEndFraction, ef > sf {
                // Contiguous stretch: paint the whole band from the near edge
                // to the far edge (e.g. rain from 15 km to 40 km ahead).
                let sfc = CGFloat(max(0, min(1, sf)))
                let efc = CGFloat(max(0, min(1, ef)))
                let sx = x0 + barW * sfc
                let ex = x0 + barW * efc
                // Keep a minimum width so a thin span still reads.
                let w = max(ex - sx, 6)
                let bx = max(x0, min(sx, x0 + barW - w))
                ctx.fill(CGRect(x: bx, y: y, width: min(w, x0 + barW - bx), height: h))
            } else {
                // Point hazard: a single glanceable band at the position.
                let hfc = CGFloat(max(0, min(1, hf)))
                let bandW: CGFloat = 10                       // px, glanceable
                let cx = x0 + barW * hfc
                let bx = max(x0, min(cx - bandW / 2, x0 + barW - bandW))
                ctx.fill(CGRect(x: bx, y: y, width: bandW, height: h))
            }
        }

        // Waypoint ticks are drawn AFTER the clip is dropped (below) so
        // their overhang above/below the bar isn't clipped away.

        // Drop the clip so the outline stroke and the overhanging waypoint
        // ticks sit ON / around the pill edge.
        ctx.resetClip()

        // Waypoint ticks — a bright notch at each intermediate via-point so
        // the rider can see the stops laid out along the whole trip. These
        // used to be a 1.5 px dark hairline that was practically invisible
        // (rider feedback, 8/2026); now they're a white tick with a dark
        // outline that OVERHANGS the bar top and bottom so they stand out
        // against both the grey and blue halves. The final destination
        // isn't in the list (it's the bar's end). Drawn UNCLIPPED so the
        // overhang shows.
        let tickW: CGFloat = 3
        let tickOverhang: CGFloat = 3                 // sticks out above/below
        for wf in p.waypointFractions {
            let f = CGFloat(max(0, min(1, wf)))
            let tx = (x0 + barW * f).rounded()
            guard tx > x0 + tickW, tx < x0 + barW - tickW else { continue }
            let tickRect = CGRect(x: tx - tickW / 2, y: y - tickOverhang,
                                  width: tickW, height: h + tickOverhang * 2)
            // Dark outline (slightly larger) first, then white core.
            ctx.setFillColor(CGColor(red: 0.08, green: 0.10, blue: 0.13, alpha: 0.95))
            ctx.fill(tickRect.insetBy(dx: -1, dy: -1))
            ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.98))
            ctx.fill(tickRect)
        }

        // Thin black outline tracing the rounded bar.
        ctx.addPath(pill)
        ctx.setStrokeColor(CGColor(red: 0, green: 0, blue: 0, alpha: 0.9))
        ctx.setLineWidth(1)
        ctx.strokePath()

        // Position marker — a red RIGHT-pointing chevron sitting at the
        // split, vertically centred on the bar and taller than it, lined
        // with thin white so it pops off the map and the bar. Shaped like
        // the heading puck's chevron: a back NOTCH cut into the trailing
        // edge so it reads as an arrow, not a plain triangle.
        let markX = min(max(x0, splitX), x0 + barW)
        let midY = y + h / 2
        let arrowW: CGFloat = 11           // depth from back edge to tip
        let arrowHalfH = Self.progressMarkerHalfHeight   // overhangs the bar
        let notch: CGFloat = 5             // how deep the back notch bites in
        let chevron = CGMutablePath()
        chevron.move(to: CGPoint(x: markX + arrowW, y: midY))                 // tip (points right)
        chevron.addLine(to: CGPoint(x: markX - arrowW, y: midY - arrowHalfH)) // top-back corner
        chevron.addLine(to: CGPoint(x: markX - arrowW + notch, y: midY))      // back notch (bite in)
        chevron.addLine(to: CGPoint(x: markX - arrowW, y: midY + arrowHalfH)) // bottom-back corner
        chevron.closeSubpath()

        // White outline first (stroked wider), then the red fill on top.
        ctx.addPath(chevron)
        ctx.setStrokeColor(CGColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 1.0))
        ctx.setLineWidth(2)
        ctx.setLineJoin(.round)
        ctx.strokePath()

        ctx.addPath(chevron)
        ctx.setFillColor(CGColor(red: 0.91, green: 0.20, blue: 0.17, alpha: 1.0))
        ctx.fillPath()

        ctx.restoreGState()
    }
}

// MARK: - Tilted (3D) map: ground buffer, coverage cap, warp

nonisolated extension MapFrame {
    /// Empty the reusable ground buffer for this frame and set it up like the
    /// frame (Y-down), but see-through. nil if it can't be allocated, which
    /// draws the flat map instead.
    fileprivate func beginGroundFrame() -> CGContext? {
        let size = DashPerspective.groundSize
        if scratch.groundContext == nil {
            scratch.groundContext = CGContext(
                data: nil, width: Int(size.width), height: Int(size.height),
                bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue |
                            CGBitmapInfo.byteOrder32Little.rawValue)
        }
        guard let g = scratch.groundContext else { return nil }
        g.concatenate(g.ctm.inverted())              // back to identity: the buffer is reused
        g.clear(CGRect(origin: .zero, size: size))
        g.translateBy(x: 0, y: size.height)
        g.scaleBy(x: 1, y: -1)
        return g
    }

    /// Puck onto the ground, the tilt for this frame, map and ground into the
    /// frame `ctx` through the camera, sky on top. `layers` = the map tiles,
    /// the one on top first (none = the vector background, which fills the
    /// whole ground buffer): the tilt is capped to what one of them covers, so
    /// the glass never shows void.
    fileprivate func compositePerspective(into ctx: CGContext, layers: [(RouteTile, CGImage)] = [],
                                          rider: CLLocationCoordinate2D? = nil) {
        guard let g = activeGround, let ground = MapSheet.Pixels(g), let dst = ctx.data else { return }
        let tilesAt = CACurrentMediaTime()
        // A new bitmap is decoded once, then kept for as long as it shows.
        let kept = scratch.sheets
        let sheets = layers.map { _, image in kept.first { $0.image === image } ?? MapSheet(image) }
        scratch.sheets = sheets.compactMap { $0 }
        stages.tiles = CACurrentMediaTime() - tilesAt
        drawHeadingArrow(into: g, at: DashPerspective.groundAnchor)

        let target = DashPerspective.targetTilt(zoom: currentZoom)
        var tilt = tiltCandidate
        if !layers.isEmpty, let rider {
            let covered = maxCoveredTilt(upTo: tilt, tiles: layers.map { $0.0 }, rider: rider)
            // Held below this frame's candidate (not the zoom curve, which a
            // normal 2°/frame climb is below too). Hysteresis: logs once.
            let capped = covered < tilt - (tiltCapped ? 1 : 3)
            if capped != tiltCapped {
                tiltCapped = capped
                if capped {
                    log.notice("3D tilt held at \(Int(covered), privacy: .public)° (zoom curve \(Int(target), privacy: .public)°): tiles don't reach the far edge")
                } else {
                    log.notice("3D tilt cap lifted")
                }
            }
            tilt = min(tilt, covered)
        }
        displayedTilt = tilt

        let p = DashPerspective(tilt: tilt, frame: frameSize, puck: puckCenter)
        framePerspective = p
        g.flush()
        let t0 = CACurrentMediaTime()
        let glass = DashPerspective.Glass(center: Self.visibleCenter, radius: Self.visibleRadius)
        let pixels = dst.assumingMemoryBound(to: UInt32.self), rowPixels = ctx.bytesPerRow / 4
        if let rider {
            let placed = zip(layers, sheets).compactMap { layer, sheet in
                sheet.map { DashPerspective.MapLayer(sheet: $0, rect: tileRect(layer.0, rider: rider), scale: drawScale(of: layer.0)) }
            }
            p.drawMap(placed, headingDegrees: lastHeading, glass: glass, into: pixels, rowPixels: rowPixels)
        }
        p.drawGround(ground, anchor: DashPerspective.groundAnchor, glass: glass, into: pixels, rowPixels: rowPixels)
        let t1 = CACurrentMediaTime()
        let sky = currentStyle.skyColors
        p.applySky(frame: dst.assumingMemoryBound(to: UInt8.self), bytesPerRow: ctx.bytesPerRow,
                   top: sky.top, horizon: sky.horizon, scratch: &scratch.skyScratch)
        stages.lines = t0 - renderStartedAt - stages.tiles
        stages.warp = t1 - t0
        stages.sky = CACurrentMediaTime() - t1
    }

    /// The tilt this frame aims for before the coverage cap: the zoom curve,
    /// climbing at most `tiltStepUp` per frame.
    private var tiltCandidate: Double {
        min(DashPerspective.targetTilt(zoom: currentZoom), displayedTilt + tiltStepUp)
    }

    /// 3D only: coarse and base tiles under the rider, drawn beneath the
    /// frame's `main` tile (from cache `excluding`) so the far part of the
    /// tilted view has map under it. Empty when `main` alone covers this
    /// frame's footprint. Asks for the route's coarse layer on first use, and
    /// for a z=13 tile around the rider while that layer is missing (the main
    /// actor starts both bakes after the frame, `MapViewSource.apply`).
    fileprivate func perspectiveUnderlays(main: RouteTile, rider: CLLocationCoordinate2D,
                                          excluding mainCache: RouteTileSnapshot?) -> [(RouteTile, CGImage)] {
        guard activeGround != nil,
              !tileCovers(main, rider: rider, points: footprint(tilt: tiltCandidate)) else { return [] }
        var out: [(RouteTile, CGImage)] = []
        if coarseTileCache == nil { ensureCoarseLayer() }
        for cache in [coarseTileCache, routeTileCache] {
            guard let cache, cache !== mainCache,
                  let (tile, idx) = cache.nearestTile(to: rider),
                  tileCovers(tile, rider: rider, points: [.zero]),
                  let image = cache.image(for: tile, atIndex: idx)?.cgImage else { continue }
            out.append((tile, image))
        }
        let coarse = Self.coarseLayerZoom
        if main.osmZoom == coarse || out.contains(where: { $0.0.osmZoom == coarse }) {
            coarsePositionCache = nil                // the route's layer covers the rider; free the bitmap
        } else if !coarseBakeInFlight,               // don't fetch the same area twice at once
                  let c = positionCache(zoom: coarse, rider: rider), let tile = c.coveringPositionFallbackTile(for: rider),
                  let image = c.positionFallbackDecodedImage()?.cgImage {
            // No route coarse tile here (free ride, a 2 km detour, a fresh
            // route or palette): the one baked around the rider, at the bottom.
            out.insert((tile, image), at: 0)
        }
        return out
    }
}

extension MapViewSource {
    /// The z=13 (coarse) or z=16 (fine) position cache in the current
    /// palette, asked (throttled) to keep a 7×7 tile baked around the rider
    /// (re-baked on its own refresh ring, `positionRadiusScale`).
    private func positionCache(zoom: Int, rider: CLLocationCoordinate2D) -> RouteTileCache? {
        let fine = zoom == Self.fineLayerZoom
        var cache = fine ? finePositionCache : coarsePositionCache
        var bakedAt = fine ? lastFinePositionAt : lastCoarsePositionAt
        // The z=15 tiles' palette, not `currentStyle`: a switch swaps them
        // only once re-baked (seconds), and z=16 / z=13 follow, so the
        // palettes never mix.
        let style = routeTileCache?.style ?? currentStyle
        if cache?.style != style {
            cache = RouteTileCache(style: style, zoom: zoom, gridSide: Self.positionGridSide)
            bakedAt = nil                            // bake the new palette at once
        }
        guard let cache else { return nil }
        let now = Date()
        if bakedAt.map({ now.timeIntervalSince($0) >= Self.tileExtendThrottle }) ?? true {
            bakedAt = now
            Task { @MainActor in await cache.ensurePositionFallback(near: rider) }
        }
        if fine { finePositionCache = cache; lastFinePositionAt = bakedAt }
        else { coarsePositionCache = cache; lastCoarsePositionAt = bakedAt }
        return cache
    }
}

nonisolated extension MapFrame {
    /// The tile baked around the rider for the layer the zoom asks for when
    /// no route tile of that layer is there: z=16 (`.fine`), or z=13
    /// (`.coarse`, flat only: in 3D it is already drawn under the main tile
    /// and `perspectiveUnderlays` frees it when it is the main one). nil
    /// unless it covers the flat view, or for a z=16 one with holes over a
    /// whole z=15: draw z=15.
    private func positionLayerTile(rider: CLLocationCoordinate2D) -> (RouteTile, CGImage)? {
        let zoom: Int
        switch activeLayer {
        case .fine: zoom = Self.fineLayerZoom
        case .coarse where activeGround == nil && !coarseBakeInFlight: zoom = Self.coarseLayerZoom
        default: return nil
        }
        guard let cache = positionCache(zoom: zoom, rider: rider),
              let tile = cache.coveringPositionFallbackTile(for: rider),
              tileCovers(tile, rider: rider, points: footprint(tilt: 0)),
              activeLayer != .fine || tile.missing.isEmpty || routeTileCache?.holes(near: rider) != 0,
              let image = cache.positionFallbackDecodedImage()?.cgImage else { return nil }
        return (tile, image)
    }

    /// The tile's bitmap rect in its own px, rider at the origin (Y-down),
    /// placed by the delta from the tile's geographic centre to the rider.
    fileprivate func tileRect(_ tile: RouteTile, rider: CLLocationCoordinate2D) -> CGRect {
        let dx =  (tile.center.longitude - rider.longitude) * tile.pxPerDegLon
        let dy = -(tile.center.latitude  - rider.latitude)  * tile.pxPerDegLat   // Y-DOWN: north = -y
        let tw = tile.pixelSize.width
        let th = tile.pixelSize.height
        // OSM stitches paint whole-pixel tile offsets, so `centerPixel` is
        // up to half a pixel off the bitmap midpoint.
        let mpX = tw / 2 - tile.centerPixel.x
        let mpY = th / 2 - tile.centerPixel.y
        return CGRect(x: CGFloat(dx) - tw / 2 + mpX, y: CGFloat(dy) - th / 2 + mpY,
                      width: tw, height: th)
    }

    /// `currentZoom` compensated for the tile's OSM level, so every layer
    /// draws at the same ground scale (calibrated for the base z=15).
    fileprivate func drawScale(of tile: RouteTile) -> CGFloat {
        currentZoom * pow(2.0, CGFloat(MapViewSource.baseLayerZoom - tile.osmZoom))
    }

    /// Do these flat-frame points (puck-relative, heading-up) all land on
    /// the tile's bitmap as this frame draws it?
    fileprivate func tileCovers(_ tile: RouteTile, rider: CLLocationCoordinate2D,
                                points: [CGPoint]) -> Bool {
        DashPerspective.covers(rect: tileRect(tile, rider: rider), scale: drawScale(of: tile),
                               headingDegrees: lastHeading, points: points)
    }

    /// Largest tilt ≤ `limit` whose visible footprint (glass ∩ below the
    /// opaque sky) one of `tiles` covers whole; 0 if not even the flat one.
    fileprivate func maxCoveredTilt(upTo limit: Double, tiles: [RouteTile],
                                    rider: CLLocationCoordinate2D) -> Double {
        func covered(_ tilt: Double) -> Bool {
            let pts = footprint(tilt: tilt)
            return tiles.contains { tileCovers($0, rider: rider, points: pts) }
        }
        if covered(limit) { return limit }
        var lo = 0.0, hi = limit
        for _ in 0..<8 {                             // ~0.2° at full tilt
            let mid = (lo + hi) / 2
            if covered(mid) { lo = mid } else { hi = mid }
        }
        return lo
    }

    /// The glass's visible area below the opaque sky at `tilt`, as flat-frame
    /// points (convex outline).
    private func footprint(tilt: Double) -> [CGPoint] {
        let p = DashPerspective(tilt: tilt, frame: frameSize, puck: puckCenter)
        return p.visibleOutline(glassCenter: Self.visibleCenter, glassRadius: Self.visibleRadius)
            .map(p.flat(fromScreen:))
    }

    /// Where a puck-relative flat point (heading-up, Y-down px) lands on the
    /// frame: the puck + offset when flat, through the camera when tilted.
    /// nil = in the sky or past the horizon, so geo markers don't float there.
    fileprivate func screenPoint(flatX x: Double, flatY y: Double) -> CGPoint? {
        guard let p = framePerspective else {
            return CGPoint(x: Double(puckCenter.x) + x, y: Double(puckCenter.y) + y)
        }
        guard let s = p.screen(fromFlat: CGPoint(x: x, y: y)), Double(s.y) >= p.skyRow else { return nil }
        return s
    }
}

// The dash geometry and pure helpers moved to `MapFrame` with the draw code;
// still reachable here for the UI, the nav loop and the tests.
extension MapViewSource {
    nonisolated static var visibleCenter: CGPoint { MapFrame.visibleCenter }
    nonisolated static var visibleRadius: CGFloat { MapFrame.visibleRadius }
    nonisolated static var navCardCenter: CGPoint { MapFrame.navCardCenter }
    nonisolated static var navCardRadius: CGFloat { MapFrame.navCardRadius }

    nonisolated static func formatAheadDistance(meters m: Double, imperial: Bool) -> String {
        MapFrame.formatAheadDistance(meters: m, imperial: imperial)
    }

    nonisolated static func displayLimit(kmh: Int, imperial: Bool) -> Int {
        MapFrame.displayLimit(kmh: kmh, imperial: imperial)
    }

    nonisolated static func compassTapeMarks(heading: Double, halfWidth: CGFloat) -> [(dx: CGFloat, label: String?)] {
        MapFrame.compassTapeMarks(heading: heading, halfWidth: halfWidth)
    }
    nonisolated static func compassDegrees(_ heading: Double) -> Int { MapFrame.compassDegrees(heading) }

    nonisolated static func routeIndex(nearest c: CLLocationCoordinate2D, in coords: [CLLocationCoordinate2D],
                                       withinMeters r: Double) -> Int? {
        MapFrame.routeIndex(nearest: c, in: coords, withinMeters: r)
    }

    nonisolated static func forkPassed(_ fork: CLLocationCoordinate2D, rider: CLLocationCoordinate2D,
                                       routeAhead: [CLLocationCoordinate2D]) -> Bool {
        MapFrame.forkPassed(fork, rider: rider, routeAhead: routeAhead)
    }

    nonisolated static func etaPillCenter(along pts: [CGPoint], size: CGSize,
                                          minPx: CGFloat, maxPx: CGFloat, stepPx: CGFloat,
                                          junctionClearance: CGFloat,
                                          isFree: (CGRect) -> Bool) -> CGPoint? {
        MapFrame.etaPillCenter(along: pts, size: size, minPx: minPx, maxPx: maxPx, stepPx: stepPx,
                               junctionClearance: junctionClearance, isFree: isFree)
    }

    nonisolated static func routeArrow(along pts: [CGPoint], node: Int, before: CGFloat, after: CGFloat,
                                       headLength: CGFloat, headWidth: CGFloat) -> (shaft: [CGPoint], head: [CGPoint])? {
        MapFrame.routeArrow(along: pts, node: node, before: before, after: after,
                            headLength: headLength, headWidth: headWidth)
    }
}
