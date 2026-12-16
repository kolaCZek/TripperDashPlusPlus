# App Store Connect — store listing copy

Paste-ready metadata for the public App Store release. Character limits are
Apple's; the counts in brackets are what the text below actually uses.

---

## App Name (30 chars max)

```
TripperDash++
```
[13] — matches the TestFlight/GitHub name. Keep it; a rename would orphan the
existing testers and every doc/link that points at the project.

## Subtitle (30 chars max)

```
Full-map nav for your Tripper
```
[29] — says what it does and for whom, without repeating the app name.

## Promotional Text (170 chars, editable without a new build)

```
Turn-by-turn on a full moving map, right on your Royal Enfield Tripper dash. Plan a ride, lock your phone and go. Free, with no account and no ads.
```
[147] — not tied to a version, so it needs no update with each release.
It can be changed any time without review (e.g. for a season or a sale).

## Keywords (100 chars max, comma-separated, NO spaces after commas)

```
motorcycle,navigation,royal enfield,himalayan,guerrilla,tft,dash,gps,turn by turn,offline,gpx,moto
```
[98]

Notes:
- Do NOT repeat the app name or subtitle words — Apple already indexes those,
  so repeating them wastes the budget.
- "royal enfield" is descriptive-use here (the hardware the app talks to), the
  same way case makers list phone models. Keep the unaffiliated disclaimer in
  the description.
- Singular/plural both match automatically; no need for "motorcycles".

## Category

- **Primary:** Navigation
- **Secondary:** Travel

## Age Rating

4+ — no objectionable content. Answer "None" to every content question.
The one to think about: the questionnaire asks about unrestricted web access
(no — the app has no browser) and user-generated content (no).

## Support URL

```
https://tripperdash.kolaczek.cz/
```

## Marketing URL (optional)

```
https://github.com/kolaCZek/TripperDashPlusPlus
```

## Privacy Policy URL

```
https://tripperdash.kolaczek.cz/privacy.html
```

## Copyright

```
2026 Martin Kolací
```

---

## Description (4000 chars max)

Updated for 2.0.0 (Google Maps). The copy in App Store Connect is the source of
truth; paste this block at the 2.0.0 release, not before.

```
TripperDash++ streams a live turn-by-turn navigation map to your Royal Enfield Tripper TFT dash.

Your bike's Tripper display was built for the official app's basic arrow-and-distance navigation. TripperDash++ replaces that with a full moving map - the same view you'd get from a dedicated GPS unit - rendered on your phone and streamed to the dash over the bike's built-in Wi-Fi.

Plan a route, drop your phone in your pocket, and ride. The dash shows a tilted 3D heading-up map with your route, the next maneuver, distance to the turn, road names, ETA, and progress - all while your phone stays locked.

What you get on the dash:
• Full moving map, heading-up and tilted in 3D so you see further down the road, with your route drawn in
• Next-maneuver glyph, distance-to-turn, and road names (in any script), plus a turn arrow drawn right on the route line
• Live ETA, with route progress or a compass along the bottom
• Alternative routes with their time difference, shown where they split off
• Posted speed-limit sign for the road you're on, all along long routes
• Speed cameras on the map, plus your average speed and distance left inside average-speed sections
• Weather ahead along your route, not just overhead: rain, snow, ice, frost risk, storms, gusts, crosswind and fog, with how far away they are
• Incoming-call card and phone battery, like the factory app
• Sunset time on the map when you'll arrive after dark
• Light / Dark / Auto map themes (Auto follows local sunrise & sunset)
• Dash buttons zoom the map and control music: track skip, play/pause, volume

On your phone:
• Search and route with Apple Maps, or Google Maps with motorcycle routes (subscription); share a place from Google or Apple Maps, a route from Kurviger or Calimoto, or a GPX file
• Multi-stop route planning, saved routes, and favorites - add, remove or reorder stops mid-ride without stopping
• Off the route, rerouting keeps your direction of travel
• Import GPX routes, and export your rides as GPX
• Ride history: every ride of the last 30 days, with its map and stats
• Auto-reroute when traffic makes a faster route worth it
• Spoken turn-by-turn, speed-camera and optional speed-limit alerts in 12 languages, in kilometres or miles, offline, over the locked screen
• Trip computer: distance, moving time, average and top speed, elevation gained
• Next turn and ETA on your Lock Screen and in the Dynamic Island
• Quick Ride home-screen widget: one tap to ride Home, to Work, a free ride, or to the nearest fuel station
• Shortcuts and Siri: start a free ride, navigate to a favorite, a saved route or a place, check your ride status, or stop the ride - hands-free

Built to respect you and your bike:
• No account, no sign-up, no tracking, no ads
• Free with Apple Maps; Google Maps is an optional subscription. One-off tips in Settings → Support help keep it going
• Nothing about your rides is uploaded to us - routing is Apple or Google Maps, the dash map is OpenStreetMap, the rest stays on your device
• Runs with the screen locked and the phone in your pocket, on "Always" or "While Using" location

TripperDash++ connects to your bike's Wi-Fi automatically, rides out short Wi-Fi blips and reconnects on its own after a call or a fuel stop. Set up a Shortcuts automation and the free ride starts the moment your phone joins the bike. Want to try it first? Demo Mode in Settings runs the whole app without the bike.

Map tiles, routing and weather use your cellular data; the bike's Wi-Fi carries only the video. Streaming a live map uses noticeable battery on a long ride - keep the phone charging if you can.

Requires a Royal Enfield motorcycle with the round, map-capable Tripper Dash (Bear 650, Guerrilla 450 or Himalayan 450/750). Not compatible with the small arrow-only Tripper Navigation Pod.

TripperDash++ is an independent app, not affiliated with or endorsed by Royal Enfield. "Royal Enfield" and "Tripper" are trademarks of their respective owners.
```
[3968]

Why it is shaped this way:
- The first two lines are what shows before "more" — they carry the whole
  pitch on their own.
- Compatibility sits high, and the incompatible-pod warning is explicit,
  because that is the #1 source of 1-star "doesn't work" reviews for
  accessory apps.
- Battery and cellular use are stated plainly. Riders discovering this
  themselves after a long day write angry reviews; being told up front turns
  it into an informed choice.
- The trademark disclaimer is verbatim in the listing, not just in review
  notes, so it is visible to anyone who wonders.

---

## What's New (release notes, 4000 chars)

Version 2.0.0 (draft):

```
New in 2.0.0:

• TripperDash++ Pro - a new subscription (free first week) whose only perk is the Google Maps engine: pick Google under Maps in Settings and search, routes, turn-by-turn and every map in the app come from Google Maps. Google charges per use, so Pro has a fair-use allowance; when it runs out, the app uses Apple Maps until it renews. Apple Maps and everything else stay free.
• Motorcycle routes - where Google Maps offers two-wheeler routes, for example in India, routes are planned for a motorcycle. Up to three alternatives, with traffic.
• Turn-by-turn from Google - Google reroutes you when you leave the route; the dash, the Lock Screen and the voice work as before, in your language.
• The dash map stays OpenStreetMap, with its offline tiles, speed limits, speed cameras and road hazards.
• Long GPX tracks with Google Maps are navigated through up to 25 of their points; the saved track keeps every point.
```
[929]

Version 1.1.0:

```
New in 1.1.0:

• 3D map - the dash map tilts towards the road ahead, so you see about twice as far, with a sky over the horizon. Zoom out and it flattens. Turn it off in Settings → Map → 3D map.
• Compass - the bottom row of the dash can show a compass instead of the route progress bar: Settings → Map → Bottom row.
• Sunset time - when you'll arrive after dark, the dash shows when the sun sets where you'll be riding.
• Spoken speed-limit warning - optional, in Settings → Voice guidance: "Speed limit 50" once when you go over the posted limit.
• Two new voice languages - Brazilian Portuguese and Hindi, ten in all.
• Voice guidance in miles - with miles set, English prompts say "In half a mile" and "In 1000 feet". On phones set to India, the Indian English voice speaks.
• Share from Kurviger and Calimoto - share a route to TripperDash++ and it plans it with all its points.
• Open GPX files from other apps - a GPX from Files, Mail or another app goes straight into Saved routes.
• Fuel adds a stop - mid-ride, the widget's Fuel button adds the nearest station as the next stop and keeps your destination.

Fixes:
• Speed limits now show all along long routes, not just at the start.
• Road and place names in Hindi, Thai, Russian, Greek and other scripts are spelled out in Latin letters instead of being blank on the dash.
• With the phone mounted sideways or upside down, the map no longer turns the wrong way when you stand or ride slowly.
• The weather notice no longer stays on the dash after you stop navigating.
```
[1529]

First public release (1.0.4) used a short "First public release" note.
List user-visible changes only; skip fixes nobody can see.

---

## TripperDash++ Pro (App Store Connect → Subscriptions)

- Subscription group **TripperDash++ Pro**, both products on the same level:
  - `eu.kolaczek.TripperDashPP.pro.monthly`: 1 month, $2.99, introductory
    offer free for 1 week.
  - `eu.kolaczek.TripperDashPP.pro.yearly`: 1 year, $29.99, introductory
    offer free for 1 week.
- Family Sharing off (one subscription per rider).
- Display name / description (en-US): "TripperDash++ Pro Monthly" / "Yearly",
  "Google Maps engine for TripperDash++, with a fair-use allowance."
- Review screenshot: the paywall (Settings → Maps → Google without Pro).
- `Pro.Plan.paidAllowance` in `App/Pro.swift` is one allowance for both plans,
  sized from the net of these prices (≤ 90 % of the monthly net, below the
  yearly net): change them together; `GoogleMapsTests` pins it.

## App Privacy (App Store Connect → App Privacy)

Needed from 2.0.0: Google's Navigation SDK is in every build (also when the
rider keeps Apple Maps), so its data counts as collected by the app. Source:
the SDK's own privacy manifest, `GoogleNavigation.bundle/PrivacyInfo.xcprivacy`
in googlemaps/ios-navigation-sdk 11.4.0 (the version the project pins).
`NSPrivacyTracking` is false and no tracking domains are listed, so
"Used for tracking" is **No** for every type.

| Data type (ASC name) | Linked to the user | Purposes |
|-|-|-|
| Location → Precise Location | Yes | App Functionality, Analytics |
| Identifiers → Device ID | Yes | App Functionality, Analytics |
| Usage Data → Product Interaction | No | Analytics |
| Diagnostics → Crash Data | No | App Functionality, Analytics |
| Diagnostics → Performance Data | No | Analytics |
| Other Data → Other Data Types | Yes | Analytics |

Everything else stays "not collected" (the app itself sends nothing to us;
Apple, OpenStreetMap, Photon, Open-Meteo and Overpass requests are not
collection by us, as before). Place search and route requests to Google
(Places / Routes API) carry the search text, the position and the stops:
covered by Precise Location / App Functionality above. Re-check the manifest
when the SDK version changes.

---

## Screenshots

### Technical requirements (verified July 2026)

The project is `TARGETED_DEVICE_FAMILY = 1` (iPhone only), so **one iPhone set
is all that is needed** — no iPad shelf.

- **Size:** one iPhone set, portrait. The live listing's screenshot slot is
  the **6.5"** set, which accepts only **1242×2688** or **1284×2778** (App
  Store Connect rejected a 1320×2868 file there in November 2026 with "File
  dimensions are invalid"). A 6.9" set (1320×2868, 1290×2796 or 1260×2736)
  is a separate slot. Check which slot you are uploading to.
- **Count:** minimum 3, maximum 10 per shelf.
- **Format:** sRGB PNG or JPEG, **no transparency** (an alpha channel is
  rejected).
- **Exact pixels:** the parser is strict — 1320×2867 fails. Take them on a
  real 6.9" device or the matching simulator, do not resize by hand.
- Screenshots must show the actual app. Device frames, marketing text and
  background colour are allowed as long as real app UI is underneath.

Simplest capture path: run the app in a simulator whose screen matches the
slot (e.g. iPhone 17 Pro Max for 6.9" at 1320×2868), via Device → Screenshot
or `xcrun simctl io booted screenshot shot.png`, which saves with no alpha.
For the 6.5" slot, render or scale to exactly 1284×2778 (or 1242×2688).

### Product page header and search results art

Optional custom art (Apple's asset best practices), RGB with no alpha:
- **Product page header:** 3840×1646; keep the key content in the centred
  1646×661 art safe area.
- **Search results:** 3840×2560 (1920×1280 minimum, 3:2); keep the key content
  in the centred 2168×1030 art safe area.

### What to capture

All of these work in Demo Mode — no motorcycle needed:

1. **Active navigation, dash preview visible** — the money shot. Shows the
   phone and what the dash is getting at the same time.
2. **The dash frame itself, full-bleed** — moving map, route line, turn glyph
   and distance. This is the product.
3. **Route preview with alternatives** — ETA bubbles on each option.
4. **Destination search / favourites** — shows it is a normal, usable nav app.
5. **GPX import or saved routes** — the feature no stock app has.
6. **Trip computer after a ride** — distance, moving time, speeds, elevation.

Add a one-line caption burned into each image. Most people scroll the strip
and never read the description.

Order matters: 1 and 2 are what nearly everyone sees.

---

## App Preview video (optional, strongly recommended)

15–30 s, portrait, captured in Demo Mode. Suggested beat sheet:

1. (0–3 s) Destination search, tap Go
2. (3–8 s) Route preview with alternatives
3. (8–20 s) Navigation running, dash preview updating, a turn approaching and
   the glyph changing
4. (20–25 s) Phone screen locks — dash preview keeps going. This is the whole
   selling point and no still screenshot can convey it.
5. (25–30 s) Trip summary

Doubles as the 2.5.4 background-location evidence for App Review, so it earns
its keep twice.
