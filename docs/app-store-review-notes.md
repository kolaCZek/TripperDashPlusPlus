# App Store Review Notes — TripperDash++

Paste the section below into **App Store Connect → App Review Information → Notes**.
Keep it tight; reviewers skim. The demo path is what lets them test without the
motorcycle, and the background-location justification is what clears Guideline 2.5.4.

---

## REVIEW NOTES (paste this), as of 2.0.0 build 1

```
TripperDash++ streams a live turn-by-turn navigation map to the round TFT dash (Tripper) of Royal Enfield Himalayan 450/750, Guerrilla 450 and Bear 650 motorcycles, over the bike's own Wi-Fi.

Video of the app connecting to the bike: https://youtu.be/wqzyT9107rk

NEW IN 2.0.0 (what to look at)
- TripperDash++ Pro, an auto-renewable subscription (monthly or yearly). Its only perk is Google Maps for search, routing, turn-by-turn and the maps in the app; Apple Maps and everything else stay free. The dash map stays OpenStreetMap.
- Google bills per use, so Pro has a fair-use allowance, shown on the paywall before purchase; when used up, the app says so and uses Apple Maps until it resets.
- To test: Settings > Maps > Google opens the paywall (Restore, terms and privacy links on it). Subscribe with a sandbox account, accept Google's Navigation SDK terms, search a destination and start navigation (also works in Demo mode). Settings shows the allowance bar and "TripperDash++ Pro".
- Optional tips (Settings > Support TripperDash++, 4 consumables) unlock nothing.

HOW TO TEST WITHOUT THE MOTORCYCLE (Demo mode)
1. Tap the gear icon (top right) to open Settings. In "Bikes", turn on "Demo mode".
2. The bottom button now reads "Connect (demo)". Tap it: the app simulates a connected dash and shows, in the app, the same 526x300 map frame it would stream to the bike.
3. Search a destination (or tap the map) and start navigation, or use "Start free ride". Route line, turn arrow, ETA, speed limit and voice guidance all run.
Shortcuts and the widget use the same connect path, so they work in Demo mode too.
There is no demo account: the app has no accounts and no login.

LOCATION AND BACKGROUND MODES (Guideline 2.5.4)
The app first asks for While Using, and While Using is enough for every feature. Location updates start in the foreground when the rider connects or starts a ride; the "location" background mode keeps the dash live after the phone is locked (the map during a ride; music controls and phone status while a real dash is connected; Demo mode only during a ride), with the blue indicator shown. The app then offers the Always upgrade once. It is optional: it only lets iOS keep or relaunch the app in the background more reliably, and declining it blocks nothing. Settings > About > Check permissions shows the current state.
Location is used only to place the bike on the map, advance the route and render the dash frame, and to keep the connected dash session alive in the background. We do not use it for ads, tracking or profiling, and there is no backend or account of ours. With Google Maps chosen, Google's Navigation SDK receives it, also for Google's own analytics (see the privacy policy and App Privacy answers). It leaves the device only as the rendered map sent to the bike's dash over local Wi-Fi, and as the area and route requests the features need: map tiles (OpenStreetMap, or OpenTopoMap if chosen), routing and search (Apple MapKit, or Google Maps if chosen), place search in OpenStreetMap data (Photon by komoot), weather (Open-Meteo), speed cameras, road hazards and speed limits (OpenStreetMap Overpass), as listed in the privacy policy.
Background modes: "location" (keeps the dash live with the screen off, while it is connecting or connected, and keeps navigation and ride recording going if the link drops mid-ride) and "audio" (spoken turn-by-turn guidance with AVSpeechSynthesizer).

WI-FI (Hotspot Configuration and Wi-Fi Info entitlements)
The app joins the bike's Wi-Fi with NEHotspotConfiguration and reads the current SSID to confirm it. Not needed in Demo mode. The bike's Wi-Fi has no internet, so the online services use cellular; both networks at once is by design.

TESTFLIGHT / REVIEW BUILDS ONLY: Settings > Diagnostics > Export log
Shares the app's own log through the share sheet, only when tapped. Hidden in App Store downloads.

Privacy policy: https://tripperdash.kolaczek.cz/privacy.html
"Royal Enfield" and "Tripper" are trademarks of their owners. TripperDash++ is an independent app, not affiliated with Royal Enfield.
```
[3994 chars, field max 4000]

---

## Internal checklist (do NOT paste — for us)

- [ ] 2.1.0: deploy the website first (`privacy.html` covers the screen share), with the "Last updated" date of that day. Redraw the bottom row in `website/src/dash-render.html` first (new progress bar) and re-render the hero image.
- [ ] 2.1.0: the notes above are at the field's limit, so cut the 2.0.0 section and add: "Screen share (iOS 27+, the two-rectangles icon at the top of the main screen): the rider can show part of another app's screen on the dash. It starts only from the system's sharing sheet and stops with the ride, when the phone locks or on Stop. Background mode "screen-capture" keeps it running while that other app is open. Frames go only to the bike's dash over its Wi-Fi; nothing is recorded or uploaded." In Demo mode, share, stay in another app for at least 5 seconds and come back: the demo dash shows it.
- [ ] 2.1.0: also say in the notes that "Create video" (trip card, Ride history) makes the video on the iPhone, with photos from the system picker, and uploads nothing. Add its servers to the list: Terrain Tiles (AWS) for heights, EOX for satellite pictures.
- [ ] Both Pro products "Ready to Submit" and added to the 2.0.0 version (the first subscription must ship with a binary); Paid Apps agreement active; group localization and review screenshot (docs/app-store-listing.md → TripperDash++ Pro)
- [ ] Confirm Settings actually has a visible "Demo mode" toggle with that exact label
- [ ] Confirm the CTA reads "Connect (demo)" in demo mode (PR #105 — merged)
- [ ] Screenshots taken in demo mode (no bike needed): home, map/search, active nav, settings
- [ ] Demo video (optional but strongly recommended for 2.5.4): 20–30s screen recording
      of demo-mode navigation, uploaded as review attachment or linked
- [ ] "Always" location purpose string reads clearly (Info.plist
      NSLocationAlwaysAndWhenInUseUsageDescription — verified present)
- [ ] Privacy nutrition label in ASC: Location → App Functionality + Analytics, linked to
      identity (Google Navigation SDK), NOT used for tracking; see docs/app-store-listing.md → App Privacy
