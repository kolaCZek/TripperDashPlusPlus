# TripperDash++

> Stream live, full-color turn-by-turn navigation from your iPhone to the **Royal Enfield Tripper Dash** TFT (Himalayan 450/750 / Guerrilla 450 / Bear 650) — even with your phone's screen off.

[![License: PolyForm NC](https://img.shields.io/badge/License-PolyForm%20Noncommercial-blue.svg)](LICENSE)
[![Platform: iOS 18.6+](https://img.shields.io/badge/platform-iOS%2018.6%2B-blue.svg)]()
[![Bike: Royal Enfield](https://img.shields.io/badge/bike-Royal%20Enfield-red.svg)]()
[![fake_dash CI](https://github.com/kolaCZek/TripperDashPlusPlus/actions/workflows/fake_dash.yml/badge.svg)](https://github.com/kolaCZek/TripperDashPlusPlus/actions/workflows/fake_dash.yml)

<a href="https://apps.apple.com/app/id6801485851"><img src="https://toolbox.marketingtools.apple.com/api/badges/download-on-the-app-store/black/en-us?size=250x83" alt="Download on the App Store" height="50"></a>

**Get it free on the [App Store](https://apps.apple.com/app/id6801485851).** Beta builds: [TestFlight](https://testflight.apple.com/join/QxnDKhMT) (limited places; testers who don't open the app for 30 days may be removed automatically). Website: [tripperdash.kolaczek.cz](https://tripperdash.kolaczek.cz).

---

## What is this?

The factory **Royal Enfield Tripper Dash** — the round TFT fitted to the **Himalayan 450/750**, **Guerrilla 450**, and **Bear 650** — runs a full color, map-capable display. But the stock Royal Enfield app only pushes a low-bitrate, hard-to-read map-via-RTP to it, and the moment you lock your phone the stream dies.

This project replaces that pipeline with a proper one. We render a real turn-by-turn navigation map on the iPhone, encode it as H.264 baseline @ **4 fps / 526×300** and stream it over the bike's Wi-Fi to the dash as RTP. Map tiles and route calculation flow over cellular in parallel, so the dash gets a full-color map with the route and a heading-up rider chevron, while the dash draws the next turn in its own turn card — without the bike ever touching the internet.

**What it does today:** open app → search a destination (or pick a favorite, or import a GPX) → preview alternative routes → start nav → put the phone in your pocket → ride. The dash shows the moving map, the route polyline, the next-maneuver glyph, distance/ETA, a whole-route progress overview, plus live phone status, a mirrored incoming-call card, a weather pill, a sunset pill, a posted speed-limit sign, speed-camera marks, and an average-speed section panel. Native turn-by-turn (TLV maneuver stream, drawn by the dash's own turn card) is implemented and **validated on a Guerrilla 450 (June 2026).** On the phone itself, a live trip panel tracks the ride (distance, moving time, average/max speed, elevation gain).

> Not to be confused with the smaller **Tripper Navigation Pod** on Meteor 350 / Classic 350 / Hunter 350 / Shotgun 650 / Super Meteor 650 — that one's a tiny arrow-only display with a different protocol. This project targets the *big*, map-capable Tripper Dash.

## Why?

Because the Tripper Dash has a hardware H.264 decoder doing 526×300, and Royal Enfield ships it a ~200 kbps stream of arrow icons over the bike's local Wi-Fi link. The hardware deserves better.

Companion proof-of-concept (Python, dash-side protocol reverse engineering): **[kolaCZek/better-dash](https://github.com/kolaCZek/better-dash)** — the byte-level source of truth for the K1G protocol.

## Highlights

- **Google Maps (optional, TripperDash++ Pro).** Google search, two-wheeler routes where Google has them and turn-by-turn, mirrored onto the same OSM dash map. Apple Maps stays the free default.
- **Streams to the dash with the screen off.** A real turn-by-turn map keeps flowing to the TFT with the phone locked in a tank bag or jacket pocket — pre-rendered OSM tiles + CPU CGContext composition, kept awake by background CoreLocation updates (Always or While Using).
- **4 fps / 526×300 H.264** at 2.5× the stock app's bitrate — the stock app's frame rate and keyframe cadence, which the dash decoder is tuned for, with enough bits per frame that road labels stay readable after encoding. Streamed as RTP over the bike's Wi-Fi; the bike never touches the internet.
- **Native turn-by-turn**, validated on a Guerrilla 450: maneuver-TLV stream that picks the dash's own next-turn glyph from a [field-verified catalog of every dash glyph](docs/maneuver-glyphs/) (`0x00–0x59`), heading-up rider chevron, route polyline, and a turn arrow drawn on the route line at the upcoming maneuver.
- **Spoken turn-by-turn (optional).** Offline `AVSpeechSynthesizer` voice prompts in 12 languages (cs/sk/en/de/pl/fr/es/it/pt-BR/hi/uk/ru), announcing each maneuver at far (~1 km) / near (~300 m) / now (~40 m) tiers, plus optional spoken speed-camera alerts and an optional speed-limit warning (*"Speed limit 50"*, in the sign's unit) spoken once when you've been over the posted limit for two seconds in a row by the same margin that lights the sign (the tolerance setting) — then quiet until you've been back under it for 10 s or the limit changes, and never twice within a minute; a turn prompt cuts it off, and a warning that couldn't play is retried; works in navigation and free ride, needs the speed-limit sign on. Off by default; when on it ducks your music (never cutting it) through the shared `AVAudioSession` that backs the `audio` background mode.
- **Another app on the dash (iOS 27+).** Share the part of the iPhone's screen you choose instead of the map; the map comes back when you stop, lock the phone or return to TripperDash++. The iPhone has to stay unlocked with its screen on.
- **Light / Dark / Auto map.** Drawn on the phone for a small round dash: wide roads, road numbers, upright names, and night colours of its own. Two other map styles, see below. Auto follows sunrise/sunset from your GPS fix.
- **Saved routes from GPX or the planner.** Save a route you planned in the app (bookmark in the planner) or import a `.gpx`, preview it, prune/reorder points, then navigate it through the same engine — reroute, ETA, and dash glyphs all apply. Or **Follow track**: the route drawn on the dash exactly as it is (every point, purple, a flag at the end) with no routing, for off-road tracks Apple Maps can't route, and a dashed line with the distance back to it when you're more than 100 m off. *Edit route* changes the stops of a running navigation (remove, reorder, add, change the destination) without ending the ride.
- **Mirrors OEM ride cards.** An incoming-call card and live phone status (battery, charging, GPS, signal) are mirrored onto the dash, just like the factory app. The dash's joystick zooms the map (left/right) and, on the dash's now-playing screen, plays/pauses, skips to the next/previous track and changes the volume in the Music app (Apple Music), whose song title, artist and album show on that screen. Third-party players such as Spotify can't be controlled or read: iOS has no public API for that. While the dash is connected, these keep working with the phone locked, also without a ride.
- **Never onto roads closed to motorcycles.** Apple's routes are car routes, so every Apple Maps route is checked against a list of roads where motorcycles are banned (India first: the access-controlled expressways closed to two-wheelers), built from our own research plus OpenStreetMap `motorcycle=no` tags on motorways by `tools/motorcycle_bans/build.py`. The check is 2-D, so a stretch that runs right beside or over a legal road (an elevated road above a street, a service lane closer than ~25 m) is left out of the list: a legal route never fails, at the price of missing a banned route there. A route that runs on one is dropped; if all of them do, the app asks Apple again avoiding highways, then, while planning (not for a GPX track or during a ride) and where the list knows a legal road beside the closed one (like the old Mandovi bridge next to Atal Setu in Goa), adds that road as a stop (one for each crossing) and plans again, and otherwise shows an error instead of navigating onto it. Always on. The list ships in the app and is refreshed at most daily from `tripperdash.kolaczek.cz` (one file per country, no location sent).
- **Live-traffic reroute (opt-in).** When enabled, the app watches for a materially faster alternative (default: saves ≥ 5 min, adjustable) and automatically reroutes onto it mid-ride.
- **Ride-aware alerts.** A conservative, keyless weather pill (rain/snow/ice/frost risk/storms/gusts/crosswind/fog via Open-Meteo) that samples the whole route ahead and tells you how far the next hazard sits (e.g. *Rain 15 km*), a sunset pill on the right (sunset glyph + local sunset time, e.g. *18:40*) while navigating when you'll arrive after dark (civil dusk, sun 6° below the horizon, so no warning on a Nordic white night), with sunset and dusk computed where you'll be along the route by then (on the phone, no network; hidden once the sun is down; part of *Weather alerts*), a posted speed-limit sign in the corner (OSM `maxspeed`, map-matched to the road you're on, imperial-aware), plus a best-effort speed-camera overlay (OpenStreetMap/Overpass) burned onto the map, and warning triangles for road hazards on the route (speed bumps, railway level crossings, fords, warning signs such as falling rocks or animals, toll booths, border crossings; each kind can be turned off; from OSM along the route; in free ride the crossings, fords, toll booths and borders around you, map only), optionally spoken. Inside an OSM average-speed section (`enforcement=average_speed`) a panel next to the sign shows your GPS-estimated section average and the distance left.
- **GPS trip computer.** A ride summary on the phone — distance, moving time, average and max speed, and approximate elevation gain — folded from the same GPS stream the map already uses (no extra sensor use; if the dash link drops mid-ride, recording goes on with precise GPS until the bike has stood for 10 minutes without the dash). It shows back on the map after you arrive and accumulates across a multi-leg day, zeroing when the session ends (you disconnect or the bike powers off). The last ride's summary survives the app being killed, and a recorded ride can be saved to Saved routes and exported as GPX. **Ride history** (clock icon on the map) keeps every ride of the last 30 days with its map and totals, so a ride you didn't save on arrival can still be saved or exported later. Phone-side only; it's never sent to the dash.
- **Phone-side extras.** A Lock Screen / Dynamic Island Live Activity mirrors the next turn and ETA; a **Quick Ride** home-screen widget (medium size) has Home, Work, Free Ride and Fuel buttons — Fuel navigates to the nearest fuel station within 20 km, or, during a navigation, to the nearest one along the route ahead (up to 30 km, within 500 m of the route; nearest around you when there's none) and adds it as the next stop (on a plan with stops only up to the next stop is searched, so on short legs it often falls back to the nearest around you), keeping the destination (a recorded-track route is replaced instead); *Share → TripperDash++* from Google Maps, Apple Maps, Kurviger or Calimoto plans a route (a place shared from Google Maps lands on its Google pin, which the app reads from Google's web page when you're not riding, or failing that searches its name), and a GPX file shared from any app opens in TripperDash++ and lands in Saved routes; a demo mode (Settings → Bikes → Demo mode) simulates the dash on-screen without the bike. Ending a ride from the phone's Stop button takes a 1-second hold, so a stray tap with gloves doesn't end it.
- **Shortcuts & Siri.** Start a free ride, navigate to a favorite, a saved route or any place, stop the ride, or ask how far is left. A Shortcuts automation on joining the bike's Wi-Fi can start the free ride when you switch the bike on — see [Shortcuts & Siri](#shortcuts--siri).
- **Keyless by default.** OSM tiles + Apple MapKit; the optional Google mode (TripperDash++ Pro) adds Google's Navigation SDK, the one SPM dependency, and needs keys only in the official build. Building it needs a paid Apple Developer Program membership (Hotspot Configuration entitlement for the in-app Wi-Fi auto-join).

Field-tested on a **Royal Enfield Guerrilla 450**. See [`docs/maneuver-glyphs/`](docs/maneuver-glyphs/) for the full glyph catalog.

## Tech stack

- **Swift 6 toolchain** (Swift 5 language mode) **/ SwiftUI**, **iOS 18.6+**, **Xcode 27**
- **OpenStreetMap vector tiles** (Shortbread) for the map, drawn with Core Graphics (keyless; no SDK, no API key), or the **OSM Carto raster basemap**, with a **Light / Dark / Auto** appearance setting — Light is the OSM raster with a contrast lift; Dark is the *same* tile recoloured at composite time (CPU invert + 180° hue-rotate, so water stays blue not orange); Auto follows sunrise/sunset from GPS. **Map styles** (Settings → Map): Rider (the default, vector tiles), OSM (the raster map) and Terrain (OpenTopoMap: hills and contour lines, its own tile server); OSM stands in when the server of one of the other two is down — plus **Apple MapKit** for routing and place search (or, in the optional Google mode, Google Places / Routes and the Navigation SDK) (`MKDirections`, `MKLocalSearch`)
- Apple frameworks: `Network`, `VideoToolbox`, `Security` (RSA handshake), `CoreLocation`, `MapKit`, `Accelerate`/vImage (dark-map recolour), `AVFoundation` (offline `AVSpeechSynthesizer` voice nav), `CallKit` (incoming-call mirror), `MediaPlayer` (dash-button track skip), `NetworkExtension` (Wi-Fi auto-join), `ActivityKit`/`WidgetKit` (Live Activity + Quick Ride widget), `AppIntents` (Shortcuts / Siri), `ScreenCaptureKit` + `CoreImage` (screen share, iOS 27+), `UIKit`
- Place search: Apple Maps plus OpenStreetMap places via Photon (komoot), shown as their own section; Google Places only in Google mode
- Keyless ride-data: Open-Meteo (weather pill) + OpenStreetMap Overpass (speed cameras, average-speed sections, road hazards, posted speed limits) — no account, fetched over cellular
- One SPM dependency: `googlemaps/ios-navigation-sdk` (Google mode only)
- Python 3.11+ for the `fake_dash` test harness (CI and the Docker image use 3.12; decode RTP, simulate the dash on a laptop)

## Architecture (one paragraph)

The iPhone joins two networks at once: the Tripper Dash's Wi-Fi AP (no internet, used only for UDP to `192.168.1.1`) and your cellular data (used for OSM map tiles and MapKit routing). During foreground the app pre-renders the OSM tiles it will need along the route and PNG-caches them in memory and on disk; in the background it does CPU-only CGContext composition (crop the tile around the current GPS fix, rotate heading-up, draw the route polyline, turn arrow and rider chevron, plus the weather and sunset pills, posted speed-limit sign, average-speed section panel, and speed-camera marks) into a 526×300 pixel buffer at 4 fps, encodes it via VideoToolbox H.264 baseline @ 512 kbps (a keyframe every second, no bursts above the average rate), packetizes into RTP FU-A units, and sends UDP to `192.168.1.1:5000`. The K1G control plane (RSA handshake + 1 Hz heartbeats + live phone status + incoming-call card + nav kicks + button events) runs over UDP: the phone **sends to :2000** and **binds locally to :2002** for the dash's replies, over a single BSD POSIX socket. Background execution is kept alive via background `CoreLocation` updates (Always or While Using), so the stream survives the lock screen with the phone in a tank bag or jacket pocket.

## Building

```sh
git clone https://github.com/kolaCZek/TripperDashPlusPlus.git
cd TripperDashPlusPlus
open TripperDashPP/TripperDashPP.xcodeproj
# 1. Sign in with your paid Apple Developer Program account (Xcode Settings → Accounts)
# 2. Set Bundle ID to something unique (e.g. eu.YOURNAME.TripperDashPP)
# 3. Build & Run on a real device (Simulator can't do Wi-Fi to the bike)
```

Building to a device needs a **paid Apple Developer Program** membership: the app uses the Hotspot Configuration entitlement (in-app Wi-Fi auto-join), which a free Personal Team can't sign.

**No API keys needed:** OSM tiles are fetched anonymously and MapKit is built into iOS. Google mode needs a `TripperDashPP/Secrets.xcconfig` (see `Secrets.xcconfig.example`); without it the app builds and runs Apple-only. Add your bike in Settings → Bikes by its Tripper Wi-Fi SSID (`RE_XXXX_XXXXXX`, shown on the dash's phone-pairing screen); the dash IP is fixed at `192.168.1.1`.

## Testing without the bike

`tools/fake_dash/` is a Dockerized Python emulator of the dash. It speaks the K1G control plane on UDP/2000 and accepts the RTP H.264 stream on UDP/5000, so you can iterate on a laptop instead of parking the phone in front of the motorcycle.

```sh
make fake-dash-up      # start the emulator
make fake-dash-logs    # watch the handshake / heartbeats
make fake-dash-test    # run the pytest suite
make fake-dash-down    # stop
```

`make help` lists the rest (joystick buttons, container shell, clearing captures/keys).

⚠️ **fake_dash is a plumbing harness, not a protocol authority.** It is deliberately permissive and will accept packets the real dash rejects. Byte-level protocol correctness is verified against [better-dash](https://github.com/kolaCZek/better-dash). A green fake_dash run does **not** mean the bike will accept your changes.

## Shortcuts & Siri

The app adds these actions to the Shortcuts app and to Siri (English phrases, e.g. *"Start free ride with TripperDash++"*):

- **Start Free Ride** — connects to the bike whose Wi-Fi the phone is on (else your selected bike) and streams the map without a route.
- **Navigate to Favorite** — Home, Work or any favorite.
- **Ride Saved Route** — joins the route at the nearest point when you're partway along.
- **Navigate to Place** — searches near you and asks you to confirm the match.
- **Stop Ride** — ends navigation or a free ride, or cancels a ride a shortcut is still starting.
- **Ride Status** — distance and arrival time left, or the free-ride distance so far.

A navigation action during a running navigation replaces its route, like *Edit route*. A route you planned or edited by hand is never replaced or cancelled by a shortcut, and Stop Ride cancels only a connect a shortcut started. Starting a ride asks to open the app, so it needs an unlocked phone. Replacing the route of a running navigation, Stop Ride and Ride Status run without opening the app.

**Start the free ride when you switch the bike on:** Shortcuts → Automation → **+** → **Wi-Fi** → choose the bike's network → **Run Immediately** → add **Start Free Ride**. When the phone rejoins the bike's Wi-Fi after a drop mid-ride, the automation fires again and does nothing. After a long stop with the bike off, when the app has given up reconnecting, it asks to open the app (so unlock the phone), reconnects and the ride carries on; the trip computer starts a new ride. If you stopped the ride and switched the bike off, switching it on again starts a new free ride (after a quick off/on with the app open, tap Free ride yourself). After you connect by hand in the app, the automation leaves that connection to you until a ride has run on it; switching the bike off and on still starts the ride. With more than one bike, the action connects to the bike whose network fired it when iOS reports the network name, otherwise to the bike last used in the app.

## Compatibility

The Tripper Dash (big round map-capable TFT) ships on:

- ✅ **Royal Enfield Guerrilla 450** (2024+) — primary dev bike (@kolaCZek), field-validated
- ✅ **Royal Enfield Himalayan 450** (2023+) and **Himalayan 750** — same Tripper Dash hardware, confirmed working
- ✅ **Royal Enfield Bear 650** (2024+) — same Tripper Dash hardware, confirmed working by beta testers

**Not compatible:** the small arrow-only Tripper Navigation Pod on Meteor 350 / Classic 350 / Hunter 350 / Shotgun 650 / Super Meteor 650. Different display, different protocol — this app won't talk to it.

## Legal / safety

- This project is an interoperable implementation, written from scratch, of the Wi-Fi protocol the Tripper Dash speaks; the work is done for **interoperability** only (see [Article 6 of EU Directive 2009/24/EC](https://eur-lex.europa.eu/legal-content/EN/TXT/?uri=CELEX:32009L0024)). It contains no program code copied from the Royal Enfield app; the packet layouts it sends are the protocol data needed to interoperate. The session setup includes an RSA key exchange; the app performs it the same way any phone paired with the dash does and does not bypass it. Not affiliated with, endorsed by, or sanctioned by Royal Enfield or Eicher Motors.
- **Don't read your phone while riding.** The whole point of this app is so you don't have to — but it doesn't replace common sense. Plan your route at a stop. Glance at the dash, not the phone.
- **Use at your own risk.** No warranty, no liability (see [LICENSE](LICENSE)). If your bike catches fire because of bad RTP packets, that's on you (and also extremely unlikely).
- **Clones get taken down.** Beyond the license, a 1:1 copy republished on the App Store violates Apple's [App Review Guidelines 4.1 (Copycats)](https://developer.apple.com/app-store/review/guidelines/#copycats) and [5.2 (Intellectual Property)](https://developer.apple.com/app-store/review/guidelines/#intellectual-property). Such apps can be reported and Apple routinely rejects or removes them.

## Contributing

Contributions, bug reports, and tested-bike confirmations are very welcome. See [`CONTRIBUTING.md`](CONTRIBUTING.md) for the workflow.

## Support the project

If this saves your sanity on a long ride, you can throw a coffee my way:

- ☕ [GitHub Sponsors](https://github.com/sponsors/kolaCZek)
- [![ko-fi](https://ko-fi.com/img/githubbutton_sm.svg)](https://ko-fi.com/kolaczek)

This project is **source-available under the [PolyForm Noncommercial License](LICENSE)**: read it, build it for your own bike, fork it, send PRs. What you *can't* do is sell it or ship a commercial clone (e.g. a paid App Store copy). The official TripperDash++ on the App Store stays with the original author. Sponsorship buys me time to fix bugs and test on more models, not exclusive features.

## Credits

- **Martin Kolací** ([@kolaCZek](https://github.com/kolaCZek)), author
- **Hermína**, AI co-developer 🐑

## License

**[PolyForm Noncommercial 1.0.0](LICENSE)** © 2026 Martin Kolací

Noncommercial use — personal, hobby, research, educational — is free. **Commercial use (including paid distribution on any app store) requires a separate license from the author.** Not affiliated with Royal Enfield or Eicher Motors.
