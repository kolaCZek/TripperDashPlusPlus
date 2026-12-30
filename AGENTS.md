# AGENTS.md: context for AI coding assistants

> Read by AI coding assistants (Claude Code through `CLAUDE.md`, Codex, Cursor, Copilot, Hermes, …). Keep it short: rules and pointers here, details in `docs/`. Humans should read [README.md](README.md) and [CONTRIBUTING.md](CONTRIBUTING.md) instead.

**TripperDash++** is a native iOS app that streams a live turn-by-turn map to the Royal Enfield Tripper TFT dash over the bike's Wi-Fi, with the phone locked in a pocket. It is the Swift port of the Python proof of concept [`kolaCZek/better-dash`](https://github.com/kolaCZek/better-dash).

## Read before you touch

| Working on | Read first |
|---|---|
| Maps, networking, background rendering, where a file lives | [docs/architecture.md](docs/architecture.md) |
| Anything in `Tripper/` or `Stream/` | the matching Python in `better-dash`, then [K1G control plane](docs/architecture.md#k1g-control-plane-tripperdashpptripper) |
| Dash overlays | [docs/dash-visible-area.md](docs/dash-visible-area.md) |
| Tests, fake_dash, CI | [docs/testing.md](docs/testing.md) |
| Version, build number, release | [docs/releasing.md](docs/releasing.md) |
| A frozen picture or a dropped link in a ride log | [docs/troubleshooting.md](docs/troubleshooting.md) |
| Maneuver glyphs, saved routes / GPX | [docs/maneuver-glyphs/](docs/maneuver-glyphs/), [docs/saved-routes/](docs/saved-routes/) |

`better-dash` is the authority on every byte: `tripper_app_like_nav.py` (session), `dash_ui/bike_link.py` (K1G control plane), `dash_ui/rtp.py` (RTP packetizer), `dash_ui/stream.py` (wiring), `dash_ui/encoder.py` (H.264). The build plan is in the author's private notes, not on GitHub.

The `royal-enfield-tripper-dash` skill mentioned here and in `docs/` is private to the author. Without it, use `better-dash`.

## Tech stack (locked)

- **Swift + SwiftUI**, Swift 6 toolchain in the **Swift 5 language mode**, `SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor` and `SWIFT_APPROACHABLE_CONCURRENCY = YES`: concurrency diagnostics are warnings, not errors.
- **iOS 18.6+**, iPhone 13 and newer, portrait. **Xcode 27+** (an older one builds the app without the screen share).
- **Bundle ID** `eu.kolaczek.TripperDashPP`.
- **Distribution**: paid Apple Developer Program, needed for the Hotspot Configuration and Access Wi-Fi Information entitlements (`WiFiJoiner.swift`). A free Personal Team cannot sign the app. Everything else is keyless, except the optional Google mode (Pro only).
- **One third-party package**: `googlemaps/ios-navigation-sdk`, exact 11.4.0, Google mode only.

## Hard rules

1. **Read the Python first.** Before writing Swift for a K1G or RTP feature, fetch the matching `.py` from `better-dash` and treat it as the spec. The wire format is byte-exact.
2. **Verify wire bytes against better-dash, not fake_dash.** fake_dash accepts packets the real dash drops. Without a Swift compiler, port the builder to Python and assert hex equality. When `fake_dash/protocol.py` changes its wire format, change the matching `K1G*.swift` in the same commit.
3. **UDP: send to `:2000`, bind the local socket to `:2002`.** The dash always replies to 2002. Keep the single POSIX socket in `DashSocket`; a connected `NWConnection` drops those replies.
4. **The dash Wi-Fi has no internet.** Tiles, routing and search must go over cellular. Don't pin the dash sockets to an interface.
5. **Dash rendering is CPU only** (CGContext, vImage). Metal, CoreImage, `MKMapView`, `MKMapSnapshotter`, `CADisplayLink` and the Mapbox / Google map SDKs die on the lock screen. Google's SDK is allowed only for Google mode's headless guidance and the maps in the app; never draw Google tiles or a Google map view on the dash. The screen share may use CoreImage, the map's render path may not.
6. **Background location updates are the only wakelock.** `allowsBackgroundLocationUpdates = true`, `pausesLocationUpdatesAutomatically = false`, on Always and While Using alike. Don't bring back the Picture-in-Picture anchor or a silent-audio loop (an App Review red flag). The `audio` background mode is there for `VoiceNavigator`.
7. **Stream: 4 fps, 512 kbps, a keyframe every second, no bursts.** More froze and broke the picture on real rides. Don't raise fps or bitrate without a ride test. The lerp factors in `MapViewSource` are tuned to `targetFps`.
8. **526×300 exactly, H.264 baseline, no B-frames** (`AllowFrameReordering=false`).
9. **No new paid capabilities or services.** WeatherKit, Apple Watch targets, push notifications, App Groups, associated domains: stop and ask.
10. **No new dependency** without a justification in the PR description.
11. **Don't force a Wi-Fi re-join on reconnect.** `NEHotspotConfigurationManager.apply` can raise a dialog nobody can answer with the phone in a pocket (see `BikeLink.swift`).
12. **When unsure, ask the user.** Clarification is cheap, redoing three days of misdirected work is not.

## Conventions

- **English** for all code, comments, file names, UI strings, docs, commits and PRs. There is no String Catalog; voice prompts are localized in code (`VoicePhrase`, 12 languages). Czech or internal notes stay out of the repo.
- **Commit messages**: imperative present (`Add K1G handshake`), with the issue number when there is one.
- **Branch first.** `main` must stay shippable: work on `feat/…`, `fix/…`, `chore/…` or `docs/…`, field-test there, merge by PR (squash or `--no-ff`). Never force-push `main`.
- **Open PRs as drafts.** Drafts get no macOS build, and its "skipped" check is not a pass. Mark the PR ready after review and field test, merge once that build is green. To compile a draft earlier: `gh workflow run ios-build.yml --ref <branch>`.
- **A merge to `main` is not a release.** Versions are cut deliberately, see [docs/releasing.md](docs/releasing.md).
- **Never commit** `*.ipa`, `*.xcarchive`, captured `.h264` files or xcuserdata.

## Secrets

Apple mode needs no secrets and no API keys. Google mode reads two restricted keys from the gitignored `TripperDashPP/Secrets.xcconfig` (see `Secrets.xcconfig.example`); without it the Google option is hidden. Never commit that file, or any token, password or config of an endpoint that needs auth.

## Build and test

```sh
open TripperDashPP/TripperDashPP.xcodeproj   # set your paid team and a unique bundle ID, run on an iPhone
make fake-dash-test                          # Python suite, after: pip install -e "tools/fake_dash[dev]"
make fake-dash-up                            # dash emulator on :2000 and :5000 (fake-dash-logs, fake-dash-down)
```

- The simulator has no bike Wi-Fi and no real encoder or location behaviour. Test on an iPhone against fake_dash or the bike.
- Swift unit tests (`TripperDashPP/TripperDashPPTests/`) need a Mac; CI runs them on PRs that are not drafts.
- When asked to add tests, **also add a fake_dash test** for the same code path. Unit tests on Swift logic alone don't catch protocol mismatches.
- Rides on a real bike are the only real check for background rendering, the projection lifecycle and maneuver glyphs.
