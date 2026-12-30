# CLAUDE.md — context for AI coding assistants

> This file is read by AI coding assistants (Claude Code, Cursor, Hermes, Copilot CLI, etc.) when opening this repo. Keep it short and load-bearing. Humans should read [README.md](README.md) and [CONTRIBUTING.md](CONTRIBUTING.md) instead.

## Project in one paragraph

**TripperDash++** is a native iOS app (Swift 6 toolchain, iOS 18.6+) that streams a live turn-by-turn navigation map to the Royal Enfield Tripper TFT dash display over Wi-Fi. Map tiles (OpenStreetMap) and routing/search (Apple MapKit) flow over cellular; the rendered map is H.264-encoded and pushed to the dash over the bike's Wi-Fi AP. The phone can be locked / in a pocket during the ride. It is the Swift / iOS port of the proven Python proof-of-concept at [`kolaCZek/better-dash`](https://github.com/kolaCZek/better-dash), which contains the full reverse-engineered K1G protocol and the RTP packetizer — always treat that Python code as the byte-level source of truth.

## Authoritative references

When the user asks about the Tripper protocol, the RTP wire format, or any byte-level detail, the truth is in **`kolaCZek/better-dash`** (Python, public). Specifically:

- `tripper_app_like_nav.py` — full session orchestration: handshake → projection on → render loop → projection off
- `dash_ui/bike_link.py` — K1G control plane (UDP): RSA handshake, heartbeats, TLV packets, button event listener
- `dash_ui/rtp.py` — RTP FU-A packetizer for H.264 NAL units (UDP 5000)
- `dash_ui/stream.py` — `DashUIStream` wiring everything together
- `dash_ui/encoder.py` — H.264 encoder wrapper (the Python version uses x264 / PyAV; the Swift port uses VideoToolbox)

The detailed phased build plan lives **outside this repo** in the author's private notes — don't try to fetch it from GitHub. When unsure about scope, ask the user before guessing.

## Tech stack & versions (locked)

- **Language**: Swift, SwiftUI for UI. Built with the Swift 6 toolchain (Xcode 27) but in the **Swift 5 language mode** (`SWIFT_VERSION = 5.0`) with `SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor` + `SWIFT_APPROACHABLE_CONCURRENCY = YES` — Swift 6 concurrency diagnostics surface as warnings, not errors
- **Target**: iOS 18.6 minimum (`IPHONEOS_DEPLOYMENT_TARGET = 18.6`), iPhone only, portrait; iPhone 13 and newer (HW H.264 encoder + dual-band Wi-Fi required). iOS 18 covers ~92% of devices in service as of mid-2026.
- **Toolchain**: **Xcode 27+** (an older one builds the app without the screen share; the simulator never has it, so CI also makes a device build, with the latest stable Xcode on the `xcode-27` runner)
- **Bundle ID**: `eu.kolaczek.TripperDashPP`
- **Distribution**: Paid Apple Developer Program — required for the **Hotspot Configuration** entitlement (`com.apple.developer.networking.HotspotConfiguration`, plus Access Wi-Fi Information `com.apple.developer.networking.wifi-info`), which powers the in-app Wi-Fi auto-join to the dash AP (see `WiFiJoiner.swift` / `TripperDashPP.entitlements`). A free Personal Team cannot sign the app. The rest of the app is deliberately built keyless (OSM tiles, Overpass, Open-Meteo, CallKit instead of push), except the optional Google mode (Pro only).
- **Maps**: the default **Road** style (`MapLook.road`, from 2.0.0) is drawn on the phone from OSM's Shortbread **vector tiles** (keyless, `vector.openstreetmap.org/shortbread_v1/{z}/{x}/{y}.mvt`, max z=14, so one tile serves z=15 and z=16): `VectorTile` reads them, `VectorMapPainter` draws them into the same composites (Core Graphics on the CPU, it must work with the screen locked; widths and colours are all there), `MapLabels` picks names and road numbers, which `MapFrame.drawMapLabels` puts upright on the finished frame. The other styles use the **OSM Carto raster basemap** (keyless XYZ, `tile.openstreetmap.org/{z}/{x}/{y}.png` — note: no `{s}` subdomain shard, so `subdomains` is empty and URL-building must not substitute `{s}`), fetched over cellular and cached on disk. One basemap, two palettes via a user **Light / Dark / Auto** setting: **Light** is the OSM raster with a contrast lift (`TileColorTransform.contrast`); **Dark** is the *same* tile recoloured at composite time — a CPU-side `invert ∘ hue-rotate(180°)` colour matrix (`TileColorTransform.swift`, vImage/Accelerate so it survives the screen locking), which keeps OSM's semantics (water blue, parks green) instead of the orange/magenta a plain invert gives. Attribution is `© OpenStreetMap contributors`. Auto follows local sunrise/sunset from the GPS fix (see `SolarClock` / `MapStyleResolver`). Because dark is a recolour of the light raster, both palettes share **one** disk cache namespace (`RouteTiles/osm/…`) — one fetch, one cached PNG serves both (half the traffic, half the disk; the raw tile is kept so the filter can be retuned without re-fetching). **Map styles** (`MapLook`, Settings → Map → Map style): High contrast and Muted are two more matrix pairs over the same tiles; OpenTopoMap and Road have their own server, `OSMTileFetcher` (`serving(_:)`) and cache namespace. When that gives no tile while the standard one does (or, without signal, only Standard is on the disk), `AppStatus.checkMapServer` draws Standard until it is back (the rider's choice stays). The pictures in the style list come from `tools/map-style-previews.py` (not Road's): run it after changing a matrix. The providers are in `MapStyle.swift`; **no third-party map SDK or API key on the dash path.** Routing and place search use Apple MapKit (`MKDirections`, `MKLocalSearch`, `MKLocalSearchCompleter`); place search also asks Photon (`photon.komoot.io`, OSM data, keyless) and lists its hits in their own section.
- **Google Maps (2.0.0, optional, Pro only)**: Places API (New) + Geocoding (`Navigation/GooglePlaces.swift`), Routes API `computeRoutes` (`Navigation/GoogleRoutes.swift`), a headless Navigation SDK session per leg (`Navigation/GoogleGuidance.swift`; SPM `googlemaps/ios-navigation-sdk`, exact 11.4.0) mirrored into `ActiveNavigator`, Google maps in the app (`UI/GoogleMapViews.swift`). One gate: `MapProvider.current` (`App/GoogleMaps.swift`); TripperDash++ Pro + fair-use allowance in `App/Pro.swift` (Keychain). Keys: untracked `TripperDashPP/Secrets.xcconfig` (copy `Secrets.xcconfig.example`) → `Google.xcconfig` → Info.plist `GMSApiKeyTestFlight` / `GMSApiKeyProd`; without it (CI, forks) the switch is hidden and the app is Apple-only. Dash tiles, speed limits, cameras and hazards stay OSM; Google's voice is silent (ours speaks); `MotorcycleBans` filters Google's routes only where it has no two-wheeler route (the car fallback).
- **Apple frameworks in use**: `Network`, `VideoToolbox`, `Security` (RSA via SecKey; Keychain for the Pro allowance count), `CoreLocation`, `CoreMotion` (accelerometer only: `LocationService` matches `headingOrientation` to how the phone sits in its mount), `MapKit`, `Accelerate`/vImage (`TileColorTransform` dark recolour), `AVFoundation` (`AVSpeechSynthesizer` offline voice guidance; `VoiceNavigator` owns the shared `AVAudioSession`, which is what backs the `audio` background mode), `CoreGraphics`/`ImageIO` (CGContext frame composition), `ScreenCaptureKit` (screen share, iOS 27+), `UIKit` (battery state), `CallKit` (incoming-call mirror), `MediaPlayer` (`MPMusicPlayerController`: next/prev track, play/pause and volume from dash buttons, song details to the dash; Music app only), `NetworkExtension` (`NEHotspotConfiguration` Wi-Fi auto-join in `WiFiJoiner`), `CoreTelephony` (`CTCellularData` cellular-data check in `PermissionsView`), `ActivityKit` + `WidgetKit` (Lock Screen / Dynamic Island Live Activity, Quick Ride home-screen widget), `StoreKit` (optional tips in `SupportView`; the TripperDash++ Pro subscription and its Google fair-use allowance in `App/Pro.swift`; `AppTransaction` environment check that gates Export log to Debug/TestFlight builds), `AppIntents` (Shortcuts / Siri actions in `RideIntents.swift`, acting on `AppStatus.shared`), `CoreImage` (demo-mode on-screen mirror and the screen share; never the map's render path), `SwiftUI`. **Not** used despite being obvious guesses: `CryptoKit` (we use `Security` for the RSA the dash expects) and `BackgroundTasks`/`BGTaskScheduler` (the wakelock is background CoreLocation updates, not a scheduled BG task).
- **Keyless ride-data services (cellular, no account)**: Open-Meteo (weather pill — samples the route ahead out to 100 km in one multi-point request, spacing adaptive to route length (~20 samples, clamped 1–10 km), reports the nearest hazard's along-route distance) and OpenStreetMap Overpass (speed cameras + `enforcement=average_speed` section relations + road hazards — `traffic_calming` bumps, `railway=level_crossing`, `ford=yes`, whitelisted `hazard=*` signs, `barrier=toll_booth` / `border_control` nodes, fetched per ~20 km route piece and cached per piece (free ride: crossings, fords, tolls, borders around the rider in the camera query; no bumps, no signs) — `SpeedCameraService`, `maxspeed` ways for the posted-limit sign in `SpeedLimitService`) — both keyless, no account.

## Architecture summary (one screen)

```
iPhone ──(Cellular)──► vector.openstreetmap.org Shortbread vector tiles (Road style, the default)
iPhone ──(Cellular)──► tile.openstreetmap.org   OSM Carto raster tiles, other styles (one cache; dark = runtime recolour)
iPhone ──(Cellular)──► {a,b,c}.tile.opentopomap.org  only with the OpenTopoMap style
iPhone ──(Cellular)──► Apple MapKit             MKDirections routes + MKLocalSearch
iPhone ──(Cellular)──► photon.komoot.io         OSM place search (debounced, ~1 km position)
iPhone ──(Cellular)──► *.googleapis.com         Google mode only: Places, Routes, Geocoding, Navigation SDK
iPhone ──(Wi-Fi)─────► 192.168.1.1:2000         K1G control TX (RSA, heartbeat, nav kicks)
iPhone ◄─(Wi-Fi)────── 192.168.1.1 → :2002      K1G control RX (auth, acks, button events)
iPhone ──(Wi-Fi)─────► 192.168.1.1:5000         RTP H.264 video stream (4 fps, 526×300, 512 kbps)
```

**Two simultaneous networks** are essential: cellular for internet (tiles, routing, search), Wi-Fi for the Tripper AP which has no internet. The dash sockets are not pinned to an interface — `DashSocket` binds `0.0.0.0` and reaches `192.168.1.1` because only the bike's AP routes that subnet; `URLSession` tile/route fetches go via cellular because the AP has no internet.

**UDP transport (see `references/network-transport.md` in the `royal-enfield-tripper-dash` skill before touching this):** the dash **listens on 2000** and **replies to 2002**, regardless of the phone's source port. The phone must therefore send to `:2000` AND bind its local socket to `:2002`, or the dash's replies hit an unbound port and the firmware state machine stalls (`rx=0`). `DashSocket` uses a single BSD POSIX socket (not `NWConnection` — Apple's connected-UDP semantics drop datagrams arriving from a different source port than we sent to).

**Background execution**: the app is designed to run with the screen locked / phone in a pocket. The map frame source pre-renders OSM tiles while the app is foregrounded (GPU awake), then in the background does **CPU-only CGContext composition** (crop tile around current GPS fix, rotate heading-up, draw polyline + heading chevron) — CGContext is background-safe where MapKit's Metal renderer and `MKMapSnapshotter` are not. The render loop is kept alive by **background `CoreLocation` updates** (`allowsBackgroundLocationUpdates = true`, `pausesLocationUpdatesAutomatically = false`) as the single, self-sufficient wakelock. The flag is set on both Always and While Using: updates are always started from a foreground action (connect / start ride), and a While Using app that started them in the foreground keeps receiving them with the screen locked (blue location pill). Always is still requested, but While Using is enough to ride. (Two earlier belt-and-braces wakelocks were removed: the AVKit Picture-in-Picture anchor in Phase 8d, and the `SilentAudioKeeper` silent-audio loop before submission — a silent loop purely to stay alive is an App Review red flag. The `audio` background mode stays, now backed by a real audio feature: `VoiceNavigator` spoken turn-by-turn guidance. Don't reintroduce either wakelock; the tile-cache + CGContext path is BG-safe on background location alone.)

## fake_dash test harness

`tools/fake_dash/` is a Dockerized Python emulator of the Tripper TFT. It speaks the K1G control plane on UDP/2000 (RSA handshake, ACKs, joystick events) and accepts RTP H.264 on UDP/5000 (FU-A reassembly, Annex-B dump). Run it on any laptop instead of going outside to the bike for every iteration.

**Daily use:**

```sh
make fake-dash-up         # docker compose up -d  (listens on :2000, :5000)
make fake-dash-logs       # tail container output
make fake-dash-btn-click  # send a joystick CLICK to the iPhone
make fake-dash-down       # stop
```

**Captured H.264 streams** land in `tools/fake_dash/captures/dash_capture_<ts>.h264` (gitignored). Open them with `ffplay`, `vlc`, or `mpv` to verify the encoder output. The RSA keypair the harness uses is persisted in `tools/fake_dash/keys/bike_rsa.pem` so the dash identity stays stable across restarts.

**The harness is the plumbing regression net for everything in `TripperDashPP/Tripper/` and `TripperDashPP/Stream/`.** It is intentionally permissive — it will accept packets the real dash rejects. **It is NOT authority on the wire format.** Byte-level protocol correctness is verified against `better-dash` (see the `royal-enfield-tripper-dash` skill's `scripts/verify_initial_burst.py` workflow). When adding Swift code that touches the wire format, add a matching Python test that drives `fake_dash`, but also byte-compare against the better-dash reference.

**CI:** the fake_dash Python tests (`.github/workflows/fake_dash.yml`) on PRs and pushes to `main` that touch `tools/` or `TripperDashPP/` (the suite includes Swift-source drift guards), and an `xcodebuild test` of the app + Swift unit-test target on a macOS runner (`.github/workflows/ios-build.yml`) on PRs that are not drafts and on pushes to `main`, `release/**` and tags, except website-, docs- and Markdown-only ones. **Drafts get no macOS build** (its check reads "skipped", which is not a pass): open a PR as a draft, review and field-test it there, then mark it ready and merge once that build is green. To compile a draft earlier: `gh workflow run ios-build.yml --ref <branch>`. `.github/workflows/stale.yml` runs daily: an issue with no activity for 14 days gets a `stale` label and is closed 7 days later (PRs are left alone). The simulator's Docker image is built only when `tools/fake_dash/` changes (`fake_dash_docker.yml`).

## K1G control plane (`TripperDashPP/Tripper/`)

Ports the wire format to Swift. The files mirror `tools/fake_dash/fake_dash/`:

| Swift | Python equivalent | Role |
|-------|-------------------|------|
| `K1GConstants.swift` | `protocol.py` (constants) | magic, ports (txPort 2000 / rxPort 2002), segment types |
| `K1GPacket.swift` | `protocol.py` (encode/decode) | TLV envelope, RollingSeq, initial-burst + status builders |
| `RsaHandshake.swift` | `rsa_handshake.py` (inverse) | PKCS1v1.5 encrypt session key via SecKey |
| `DashSocket.swift` | (transport — n/a in Python) | single BSD POSIX UDP socket, sends to :2000, bound to :2002 |
| `BikeLink.swift` | `server.py` (mirror direction) | state machine: idle→connecting→handshaking→connected (→ reconnecting after a drop, or error), initial burst, nav kicks |
| `HeartbeatLoop.swift` | (n/a — bike is passive) | 1 Hz `0044` + `0030` status pair once connected |
| `DeviceTelemetry.swift` | (status payload source) | live phone status for heartbeat (battery/charge/GPS/signal) — see `06 04`/`06 0F`/`06 03`/`06 01`/`06 08` TLVs |
| `CallStateObserver.swift` | (n/a — phone-side only) | CallKit `CXCallObserver` → OEM incoming-call card on the dash |
| `DashMediaControl.swift` | (n/a — phone-side only) | dash LEFT/RIGHT on the now-playing screen → `MPMusicPlayerController` next/prev track, `0x05` → play/pause, `0x06`/`0x07` → volume (KVC on the Swift-unavailable `volume` property; works on the bike, screen off too); `nowPlaying()` feeds the song-details frames (`BikeLink.sendMusic`) |
| `WiFiJoiner.swift` | (n/a — phone-side only) | `NEHotspotConfiguration` register / join / remove of the bike's AP (paid Hotspot Configuration entitlement) |

**Drift policy:** when `tools/fake_dash/fake_dash/protocol.py` changes its wire format, the matching `K1G*.swift` constant **must** change in the same commit, and the integration test should pin the new shape. **But the integration test is not the protocol authority** — `better-dash` is. The real dash validates `outer_len`, `seg_count` (hardcoded for status templates, `count+1` for `encode()` envelopes), the outbound type-byte family (`{0x02, 0x05, 0x06, 0x08}` — never `0x07`, which is inbound-only), and the rolling sequence byte. fake_dash checks none of these; both can pass and the bike still drops the packet. See the `royal-enfield-tripper-dash` skill (`references/k1g-wire-protocol.md`) before editing any `Tripper/` file.

## Repo conventions

- **All code, file paths, identifiers, code comments are in English.** Always. No exceptions.
- **User-facing UI strings** are English. There is no `.strings` / String Catalog in the project yet (`knownRegions` = `en`, `Base`); spoken voice prompts are localized in code (`VoicePhrase`, 12 languages).
- **README, CONTRIBUTING, issue templates, PR descriptions** are in English.
- **Internal author notes / Czech-specific docs** stay out of the repo.
- **Commit messages**: imperative present (`Add K1G handshake`, not `Added` / `Adds`). Reference issue numbers when relevant. Conventional Commits are nice-to-have, not enforced.
- **Branch-first workflow.** `main` is a working, on-bike-validated build and must stay always-shippable. Do **not** develop features or non-trivial fixes directly on `main` — cut a dedicated branch (`feat/…`, `fix/…`, `chore/…`, `docs/…`), do the work and field-test there, and only merge back into `main` once it's debugged. A ruleset on `main` requires a PR and blocks force-pushes (only repo admins can bypass it); CI checks show on the PR. Squash (or `--no-ff`) the merge so a feature is one revertable unit. Trivial one-liners are the admin-bypass exception. Don't force-push `main`.

## Versioning & releases

**Semantic versioning: `MAJOR.MINOR.PATCH`** (e.g. `1.0.1`). Always three numbers.

- **PATCH** (`1.0.0` → `1.0.1`) — small fixes, cosmetics, bug fixes, tweaks. Nothing new for the user, it just works better (e.g. speed-camera marker cleanup, along-route alert fix).
- **MINOR** (`1.0.x` → `1.1.0`) — a new, backward-compatible feature the user gains (new alert type, new screen, another voice language).
- **MAJOR** (`1.x` → `2.0.0`) — big rework / breaking change of behaviour. Rare.

**A merge to `main` does NOT imply a new release.** `main` accumulates merged work; a version is *cut* deliberately when we decide the accumulated changes are worth shipping. Several PRs can land on `main` under the same unreleased version, then one release bundles them.

**Two iOS version numbers (don't confuse them):**
1. **Marketing Version** (`CFBundleShortVersionString`) = the semver above, e.g. `1.0.1` — what testers/users see. Bumped per semver only when cutting a release.
2. **Build number** (`CFBundleVersion`) = an integer that must be **unique within a given marketing version** (Apple only requires uniqueness per `CFBundleShortVersionString`, NOT globally). **Strategy: reset the build number to `1` whenever the marketing version changes**, then increment it for each additional upload of that same version. So `1.0` → build 1; `1.0.1` → build 1 again (fresh version); a second 1.0.1 upload → build 2, a third → build 3. This mirrors how big apps ship (e.g. Waze `5.22.0 (1)`), and `1.0.1 (3)` then unambiguously reads as "the 3rd build of 1.0.1". (Historical note: `1.0.1` first shipped as build 2 before we adopted this reset convention — harmless, just not reset. From the next version onward, reset to 1.)

**Release procedure (when cutting a version):**
1. Merge the intended PR(s) into `main`.
2. For a new MINOR or MAJOR version, rewrite `WhatsNewView`'s items and bump `WhatsNew.version` (`UI/StreamingView.swift`); `test_whats_new.py` fails until they match the Marketing Version.
   In Xcode: set **Marketing Version** per semver, and set the **build number** — reset to `1` for a new marketing version, or increment it if re-uploading the same version.
3. Archive → Distribute → App Store Connect → Upload.
4. Processing done → **internal testers** get it immediately (no review) — verify on-device.
5. Promote to the **external group** (Beta Riders) for wider testing.
6. Tag the release in git: `vMAJOR.MINOR.PATCH` (e.g. `v1.0.1`) + a GitHub release.

**TestFlight review rules:**
- **Internal testing** — never reviewed; every build is available right after processing. Iterate here.
- **External testing** — beta review (~1 day) mainly on a **new marketing version** or a significant feature/permission/compliance change. A new *build* of the same version usually auto-approves without review.
- **App Store (public) release** — full App Review every time (~1–2 days, stricter). Only relevant once we ship publicly beyond beta.

## Folder layout

```
TripperDashPP/TripperDashPP.xcodeproj/   # Xcode project (committed; xcuserdata gitignored)
TripperDashPP/                           # App source
├── App/          # @main, AppStatus (shared observable state), RideIntents (Shortcuts / Siri), LocationService, VoiceNavigator (offline spoken turn-by-turn), DemoDashModel (demo mode), GoogleMaps (MapProvider gate, keys, SDK terms), Pro (subscription + fair-use allowance), LogFile (the app's own `Logger`: system log + the file behind Export log)
├── UI/           # SwiftUI views (RootView, MapPickerView, StreamingView, RideStatsPanel, RideHistoryView, InteractiveMapView, DashPreviewPanel, AddBikeSheet, PermissionsView, SupportView, GoogleMapViews)
│   └── Navigation/   # search / preview / favorites / saved-routes sheets, NavigationHUD, FreeRideHUD, PlanningMapView, WaypointListView, EditRouteSheet (mid-ride stop editing), RoutePreferencesView, RouteProgressMap, QuickAccessTiles
├── Tripper/      # K1G control plane (BikeLink, DashSocket, K1GPacket, RsaHandshake, HeartbeatLoop, K1GConstants),
│   #              plus DeviceTelemetry (phone status), CallStateObserver (OEM incoming-call mirror),
│   #              DashMediaControl (dash buttons → next/prev track, play/pause, volume; song details), WiFiJoiner (AP auto-join), SavedBikesStore (bike garage), String+DashSafe (ASCII fold for dash text)
├── Stream/       # VideoToolbox H.264 encoder + RTP packetizer (FrameSource, H264Encoder, RtpStreamer, RtpPacketizer) + ScreenShare (another app's screen instead of the map, iOS 27+: ScreenCaptureKit, weakly linked, CPU-only drawing; `MapViewSource.tickOnMain` asks it for each frame, nil = map)
├── Map/          # OSM tile pipeline (vector and raster) + BG-safe CGContext frame source
│   #              (MapViewSource, OSMTileFetcher, RouteTileCache, TileDiskCache, VectorTile, VectorMapPainter, MapLabels, WebMercator, SnapshotterPark, TileColorTransform, SolarClock, MapStyle, MapStyleResolver, DashPerspective (3D tilt), DashNotice)
├── RideAlerts/   # keyless ride enrichment — WeatherAlertService (Open-Meteo, whole-route look-ahead), SpeedLimitService + MaxspeedParser (OSM maxspeed, map-matched posted-limit sign), SpeedCameraService (OSM/Overpass cameras + average-speed sections + road hazards), SpeedCameraAnnouncer (spoken camera and road-hazard alerts), RouteProjection
├── RideStats/    # GPS-only trip computer — RideStats (pure accumulator), RideStatsFormatting, RideStatsService (live session; last ride summary persisted to UserDefaults), RideHistoryStore (every ride of the last 30 days, one JSON file each in Application Support), GPXExporter. Phone-side only, no dash TLV
├── Navigation/   # routing, search, active-nav loop, on-route geometry, GPX import, saved routes, recent destinations, voice-prompt phrasing/scheduling, share deep links (SharedDeepLink, SharedDestinationResolver), GooglePlaces / GoogleRoutes / GoogleGuidance (Google mode), MotorcycleBans (roads closed to motorcycles; RoutingService drops Apple routes and Google's car-fallback routes on them, list from tools/motorcycle_bans/build.py)
│   └── Models/   # Destination, Favorite, NavSettings, DashNavSettings, ManeuverIcon, RoundaboutInstructionParser, SavedRoute, MapStyleSettings, PlannedRoute, Waypoint, DrivingSide, ManeuverGeometry, ManeuverKeywords
├── LiveActivity/ # LiveActivityController + RideActivityAttributes (ActivityKit contract shared with the widget)
├── TripperDashShare/   # Share Extension target — "Share to TripperDash++" from Google / Apple Maps
└── TripperDashWidgets/ # Widget extension target — Lock Screen + Dynamic Island Live Activity UI, plus the Quick Ride home-screen widget (tripperdash://quick?to=home|work|free|fuel)
TripperDashPP/TripperDashPPTests/         # Swift Testing unit-test target (weather-along-route incl. cold/crosswind, sunset pill, ride stats + formatting + persistence + history, next-waypoint label, ETA TLV, dash now-playing frames + play/pause, voice phrase/scheduler, speed-camera + road-hazard announcer + speed-limit warner, route projection, saved bikes, recent destinations, save-route-from-planner, link-error mapping, reconnect budget, Shortcuts start/redirect policy, turn-distance text, bottom-row compass tape, 3D map camera, smoke, MapKit leg-tail probe, Google Maps: polyline, parsers, maneuvers, allowance periods)
tools/
├── fake_dash/    # Python harness — simulates the Tripper for development on a laptop
├── stamp-git-sha.sh     # build phase: stamps the git SHA into Info.plist (Settings → About)
├── gpx_to_xcode_sim.py  # GPX → Xcode location-simulation GPX
├── motorcycle_bans/     # build.py + curated lists → roads closed to motorcycles (website/site/data/motorcycle-bans/, app bundle)
└── gen_appicon.py       # renders the 1024×1024 App Store icon (SVG → PNG)
docs/             # maneuver-glyph catalog, saved-routes / GPX notes, dash visible area, App Store listing + review notes
website/          # source of tripperdash.kolaczek.cz (static site/, image sources in src/, deploy.sh) — see website/README.md
.github/          # CI workflows (fake_dash.yml, fake_dash_docker.yml, ios-build.yml, stale.yml), issue + PR templates
```

## Secrets

Apple mode needs **no secrets and no API keys**. OSM tiles are fetched anonymously with a project User-Agent string; routing and search use the built-in MapKit framework, plus the keyless Photon geocoder for OSM places. The optional Google mode reads two restricted Google Maps Platform keys from the gitignored `TripperDashPP/Secrets.xcconfig` (see `Secrets.xcconfig.example`); never commit it. There is no `~/.netrc` and no SDK download token.

If you point the tile fetcher at a self-hosted endpoint that requires auth, keep that config out of git.

GitHub token, iCloud password, Home Assistant token, etc. — **never put these in this repo**. They live in the author's Hermes secrets store.

## Coding guidelines for AI assistants

1. **Read the corresponding Python first.** Before writing Swift for any K1G or RTP feature, fetch the matching `.py` from `kolaCZek/better-dash` via raw.githubusercontent.com and treat it as the spec. The wire format is byte-exact; guessing leads to days lost.

2. **Verify wire bytes against better-dash, not against fake_dash.** The `tools/fake_dash/` emulator is a permissive plumbing test — it accepts packets the real dash rejects. For any protocol change, byte-compare against the better-dash reference (the `royal-enfield-tripper-dash` skill's `scripts/verify_initial_burst.py` is the pattern). The build server has no Swift compiler / iOS SDK, so port the Swift builder to Python and assert hex equality.

3. **No new paid-only capabilities.** The paid program is used for TestFlight/App Store distribution and the Wi-Fi entitlements: Hotspot Configuration (`NEHotspotConfiguration` in `WiFiJoiner.swift`) plus Access Wi-Fi Information (`com.apple.developer.networking.wifi-info`, without which `NEHotspotNetwork.fetchCurrent` always returns nil). Everything else stays keyless and free-tier (exception: the Google Maps Platform keys of the Pro-only Google mode, #316). If you find yourself reaching for WeatherKit, Apple Watch targets, push notifications, App Groups, or associated domains — stop and ask.

4. **No third-party map SDK on the dash render path.** Google's Navigation SDK is allowed only for Google mode's headless guidance and the foreground maps in the app; never draw Google tiles or a Google map view on the dash, no Mapbox. Mapbox and Google Maps iOS SDKs are both pure-Metal renderers that fail instantly in the background (`IOGPUMetalError` on the lock screen) — the whole "phone in pocket" use case rules them out. We render OSM vector and raster tiles ourselves via CPU CGContext composition, and the raster styles' dark palette is likewise a CPU (vImage) recolour of that composite — all background-safe, no GPU. Don't reintroduce a map SDK, and don't move the dark recolour to CoreImage/Metal (it dies on the lock screen).

5. **No internet on the Wi-Fi interface.** The Tripper AP has no internet. Always verify that `URLSession` tile/route traffic goes via cellular. If a tile request goes via Wi-Fi it will time out, the user gets blank tiles, and they'll think the app is broken.

6. **Background execution: background CoreLocation updates are the single wakelock.** `allowsBackgroundLocationUpdates = true` + `pausesLocationUpdatesAutomatically = false` keep the render loop alive with the screen locked — including stationary periods (red lights), since we don't let iOS auto-pause. Two earlier belt-and-braces wakelocks are gone and must NOT be reintroduced: the AVKit PiP anchor (removed Phase 8d) and the `SilentAudioKeeper` silent-audio loop (removed pre-submission — a silent loop just to stay alive is an App Review red flag). The `audio` background mode stays, but only because `VoiceNavigator` (spoken guidance) is a real audio feature; the tile-cache + CGContext path is BG-safe on location alone. Background updates are enabled on Always and While Using alike (see `LocationService.startUpdates`).

7. **Stream shape is 4 fps / 512 kbps / keyframe every 1 s / no bursts.** It matches the stock RE app's frame rate, GOP and `maxrate = bitrate` cap (better-dash `DASH_*`), at 2.5× its bitrate for legible labels. The earlier 6 fps / 1024 kbps / 2-s GOP / 3× burst setup froze and broke the picture into fragments until the next keyframe — lost RTP packets. Fewer bits per second and no bursts means smaller frames and fewer packets to lose. The dash decoder blinks above ~12 fps. Per-frame lerp factors in `MapViewSource` (heading, zoom, zoom-bias revert) are tuned to `targetFps` — rescale them if it ever changes. Don't raise fps or bitrate without a ride test.

8. **Resolution is exactly 526×300.** This is the dash's native panel resolution. Other resolutions get scaled internally and blur the text. Not all of it is visible: the round glass shows a circle (centre 262,263, r 264) and while navigating the dash draws its own turn card over a disc at (79,228) r 68. Place overlays against [`docs/dash-visible-area.md`](docs/dash-visible-area.md), not by trial and error.

9. **H.264 baseline profile only.** No B-frames (`AllowFrameReordering=false`), no High profile. The Tripper decoder breaks on both.

10. **When you're unsure, ask the user.** This is a hobby project, not a sprint; clarification is cheap, refactoring three days of misdirected work is not.

## Build & run

```sh
git clone https://github.com/kolaCZek/TripperDashPlusPlus.git
cd TripperDashPlusPlus
open TripperDashPP/TripperDashPP.xcodeproj
# 1. Signing & Capabilities → Team = a paid Apple Developer Program team, Bundle ID = unique (e.g. eu.YOURNAME.TripperDashPP)
# 2. Plug in iPhone, hit Run
```

No API keys needed: without `Secrets.xcconfig` the Google option is hidden and the app is Apple-only; no service accounts, no SDK token plumbing.

**Simulator is mostly useless** for this app — no real Wi-Fi to the bike, no HW H.264 encoder behavior, no real CoreLocation behavior. Most testing happens on a real iPhone against either the fake-dash harness (`tools/fake_dash/`, runs on a laptop) or against the actual Tripper.

## Tests

- **fake_dash Python suite** (`tools/fake_dash/tests/`): K1G packet builders, RTP FU-A reassembly, RSA handshake, ETA pipeline, rolling-window tile prefetch, reroute lifecycle, maneuver catalog, roundabout parser — plus Python mirrors of pure Swift logic (GPX import/export, weather sampling, solar clock, Web Mercator, alternative-route divergence, …) and Swift-source drift guards (`tests/swift_source.py`). Run `make fake-dash-test` (on the host, after `pip install -e "tools/fake_dash[dev]"`) or `cd tools/fake_dash && pytest -v`.
- **Swift unit tests** (`TripperDashPP/TripperDashPPTests/`, Swift Testing): pure ride logic that doesn't need the bike — weather-along-route sampling/classification (incl. frost/ice/crosswind), sunset pill, ride-stats accumulation/formatting/persistence, ride history, next-waypoint ETA label, ETA TLV format, dash now-playing frames + play/pause, voice phrases + prompt scheduling, speed-camera and road-hazard announcers and speed-limit warner, route projection, saved-bikes and recent-destinations stores, saving a planned route, link-error mapping, reconnect budget, Shortcuts start/redirect policy, turn-distance text, bottom-row compass tape, 3D map camera. Run via `xcodebuild test` on a Mac (needs a concrete simulator destination); CI does this on PRs that are not drafts (`.github/workflows/ios-build.yml`).
- **Byte-verification scripts** (`scripts/` in the `royal-enfield-tripper-dash` skill): assert the Swift wire builders match `better-dash` byte-for-byte.
- **Manual on-bike tests**: the real regression net for anything touching background rendering, the projection lifecycle, or maneuver glyphs. fake_dash is blind to sequencing and rendering bugs.

When asked to add tests, **also add a fake-dash test** that exercises the same code path end-to-end — unit tests on Swift logic alone don't catch protocol mismatches.

## What to do when stuck

- **K1G byte-level question** → re-read the Python in `better-dash`, then capture a real packet with the harness and diff. Load the `royal-enfield-tripper-dash` skill's `references/k1g-wire-protocol.md`.
- **Background / lock-screen rendering question** → the answer is almost certainly already in the skill's "BG map rendering" section. `MKMapSnapshotter`, `MKMapView`, Metal, and `CADisplayLink` are all known BG dead-ends — don't re-derive them. The working path is `Task + Task.sleep + CGContext on pre-rendered raster`.
- **Dash picture froze / jumped on a ride** → export the log from a Debug or TestFlight build (Settings → Export log, above About; App Store builds don't show it). Each stage logs one line when it **resumes** after a pause over its threshold: the line's time is the END of the gap and N is how long it lasted (`rtp gap … (at stop)` covers a stream that never recovered).
  - `fix gap` (> 1.5 s): GPS, `LocationService`.
  - `render stall` (> 500 ms): render loop / main actor, `MapViewSource`.
  - `render produced no frame`: a tick ran but rendered nothing; any `rtp gap` then is the renderer's.
  - `rtp gap` (> 750 ms): encoder or send path, `RtpStreamer`, when there's neither of the two above.
  - `dash rx gap` (> 2 s) / `Link dropped`: Wi-Fi / dash, `DashSocket` / `BikeLink`. A lone `dash rx gap` of 2–3.5 s also happens on healthy rides (measured max 3.5 s, `K1GConstants`).
- **Dash link dropped / dash went to its no-phone screen** → same log. `Link dropped (reason) after N s up` and `Reconnected after N attempt(s), M s after the dash went quiet` frame each outage. Reasons:
  - `wifi-path-down`: Wi-Fi still down (or no 192.168.1.x address) 3 s after `Wi-Fi path down (…)` (`K1G.wifiBlipGrace`). Back in time → `Wi-Fi path blip — link kept`. A real loss (or a bike switched off) is therefore noticed 3 s later than before.
  - `stream-failed`: the RTP connection failed (it dies in a Wi-Fi loss ~100 ms before the path monitor says so); reconnects at once, with no grace, so a rider streaming through a short blip still gets the reconnect. If the log shows `stream-failed` right before a `Wi-Fi path up after N s` with N < 3, add a grace + in-place stream restart (see the `reportStreamFailed` note).
  - `heartbeat`: the loop stopped. `Heartbeat send failed: … — stopping loop` (hard errno) or `No RX from dash for N s`. `Heartbeat send failed: … — waiting for the dash` is a tolerated unreachable errno (`Heartbeat sends back after N failed` when it recovers; a bike off while iOS still reports the path up now takes up to ~10 s to drop); `Heartbeat stall N ms` = the loop itself was late.
  - Also read `Cellular radio X → Y`, `Cellular path up/down`, `UDP send failed` / `UDP sends back after N failed` (RTP) and `UDP receive error` (a hard receive error still drops at once).
  - Steady-state numbers (#304), every 60 frames (15 s): `frame tick … render avg/max, reused, main max, tick late max, skipped, battery N% [charging], thermal 0–3` (`MapViewSource`; skipped = 1/fps slots with no tick (a late wake counts in both tick late and skipped), battery -100% = unknown, `charging` = on the charger (incl. full), thermal ≥ 2 = iOS throttling the CPU) and `rtp N frames (K IDR), bytes avg/max, IDR max, packets max, encode avg/max, queue max, packets dropped total` (`RtpSendPipe`; packets max excludes the IDR's 2 SPS/PPS datagrams, queue max = wait on the send queue after the encoder, not air time; `(at stop)` = the partial window when the stream ends, i.e. the seconds before a drop; `frame tick` logs its partial window at stop too, `reused N/M` with M < 60). `encoder dropped a frame` / `encoder frames back after N dropped`; `encoder failed a frame: <status>` / `encoder back after N failed frames` and `session build failed, retrying` / `session built after N failed tries` (`H264Encoder`).
  - Nothing logged: no stage paused past its threshold. Lost RTP packets on the dash side (a smear until the next keyframe) are likely, but not proven; shorter pauses and a failed per-frame `PROJ_FRAME` kick don't log either.
- **iOS API question** → Apple's WWDC sessions on Network framework, VideoToolbox, MapKit, and CoreLocation Background.
- **Anything else** → ask the user via an issue or PR comment.

## Don't

- Don't commit `*.ipa`, `*.xcarchive`, captured `.h264` files, or xcuserdata.
- Don't add a new dependency (SPM package) without flagging it in a PR description with justification. Each dep is a future migration burden. The app currently has **one** third-party SPM dependency, `googlemaps/ios-navigation-sdk` (exact 11.4.0, #316, Google mode only) — keep it that way unless there's a strong reason.
- Don't reintroduce a third-party map SDK (Mapbox / Google) — see guideline 4.
- Don't force a Wi-Fi re-join on reconnect "as an improvement". `NEHotspotConfigurationManager.apply` can raise a system join dialog nobody can answer with the phone in a pocket; reconnect relies on iOS auto-joining the persisted network (see the note in `BikeLink.swift`).
- Don't propose `MKMapSnapshotter` / `MKMapView` / Metal as a background render path. They're documented dead-ends.
