# App Store Review Notes — TripperDash++

Paste the section below into **App Store Connect → App Review Information → Notes**.
Keep it tight; reviewers skim. The demo path is what lets them test without the
motorcycle, and the background-location justification is what clears Guideline 2.5.4.

---

## REVIEW NOTES (paste this), as of 1.1.0 build 1

```
TripperDash++ streams a live turn-by-turn navigation map to the round TFT dash (Tripper) of Royal Enfield Himalayan 450/750, Guerrilla 450 and Bear 650 motorcycles, over the bike's own Wi-Fi.

Short video of the app connecting to the bike: https://youtu.be/wqzyT9107rk

NEW IN 1.1.0 (what to look at)
- Dash map: tilted 3D view, optional compass on the bottom row (Settings > Map), sunset time when you arrive after dark.
- Voice guidance: Brazilian Portuguese and Hindi (10 languages), English in miles, optional spoken speed-limit warning (Settings > Voice guidance).
- Sharing: the app now opens .gpx files from other apps (share sheet / "Open in"; document type com.topografix.gpx), and its share extension accepts Kurviger and Calimoto route links. For a shared link the app requests only that link (for Calimoto also the route file the page points to) to read the route; no location or user data is sent. To try it: share any .gpx file from Files to TripperDash++; it lands in Saved routes.
- Optional tips (Settings > Support, 4 consumable in-app purchases) are unchanged from 1.0.5: a pure thank-you that unlocks nothing; every feature stays free.

HOW TO TEST WITHOUT THE MOTORCYCLE (Demo mode)
1. Tap the gear icon (top right) to open Settings. In "Bikes", turn on "Demo mode".
2. The bottom button now reads "Connect (demo)". Tap it: the app simulates a connected dash and shows, in the app, the same 526x300 map frame it would stream to the bike.
3. Search a destination (or tap the map) and start navigation, or use "Start free ride". Route line, turn arrow, ETA, speed limit and voice guidance all run.
Shortcuts and the widget use the same connect path, so they work in Demo mode too.
There is no demo account: the app has no accounts and no login.

LOCATION AND BACKGROUND MODES (Guideline 2.5.4)
The app first asks for While Using, and While Using is enough for every feature. Location updates start in the foreground when the rider connects or starts a ride; with the "location" background mode they keep the dash live after the phone is locked (the map during a ride; the dash's music controls and phone status while a real dash is connected; Demo mode holds it only during a ride), with the blue location indicator shown. The app then offers the Always upgrade once. It is optional: it only lets iOS keep or relaunch the app in the background more reliably, and declining it blocks nothing. Settings > About > Check permissions shows the current state.
Location is used only to place the bike on the map, advance the route and render the dash frame, and to keep the connected dash session alive in the background. Without a ride, location only sets the dash's GPS status indicator; the hold ends as soon as the dash disconnects or drops, and the blue location indicator shows it the whole time. It is not used for ads, analytics, tracking or profiling, and there is no backend or account of ours. It leaves the device only as the rendered map sent to the bike's dash over local Wi-Fi, and as the area and route requests the features need: map tiles (OpenStreetMap), routing and search (Apple MapKit), place search in OpenStreetMap data (Photon by komoot), weather (Open-Meteo), speed cameras, road hazards and speed limits (OpenStreetMap Overpass), as listed in the privacy policy.
Background modes: "location" (keeps the dash live with the screen off, while it is connected) and "audio" (spoken turn-by-turn guidance with AVSpeechSynthesizer).

WI-FI (Hotspot Configuration and Wi-Fi Info entitlements)
In real use the app joins the bike's Wi-Fi with NEHotspotConfiguration, so the rider doesn't need Settings with gloves on, and reads the current SSID to confirm it is on the bike's network. Not needed in Demo mode. The bike's Wi-Fi has no internet; maps (OpenStreetMap), routing and search (Apple MapKit, Photon), weather (Open-Meteo) and speed cameras (OpenStreetMap) use cellular. Both networks at once are by design.

TESTFLIGHT / REVIEW BUILDS ONLY: Settings > Diagnostics > Export log
Shares the app's own log through the share sheet, only when the user taps it. Hidden in App Store downloads (StoreKit app-transaction environment check).

Privacy policy: https://tripperdash.kolaczek.cz/privacy.html
"Royal Enfield" and "Tripper" are trademarks of their owners. TripperDash++ is an independent app, not affiliated with Royal Enfield.
```
[3869 chars, field max 4000]

---

## Internal checklist (do NOT paste — for us)

- [ ] Confirm Settings actually has a visible "Demo mode" toggle with that exact label
- [ ] Confirm the CTA reads "Connect (demo)" in demo mode (PR #105 — merged)
- [ ] Screenshots taken in demo mode (no bike needed): home, map/search, active nav, settings
- [ ] Demo video (optional but strongly recommended for 2.5.4): 20–30s screen recording
      of demo-mode navigation, uploaded as review attachment or linked
- [ ] "Always" location purpose string reads clearly (Info.plist
      NSLocationAlwaysAndWhenInUseUsageDescription — verified present)
- [ ] Privacy nutrition label in ASC: Location → App Functionality, NOT linked to
      identity, NOT used for tracking (matches PrivacyInfo.xcprivacy)
