# Saved routes — GPX import & navigation

Import a GPX file, save it to an on-device library, and navigate it with
the existing turn-by-turn / reroute / dash-glyph engine. No parallel
navigation stack — a saved route is just a pre-seeded `PlannedRoute`.

## Rider-facing flow

1. **Map picker → toolbar** has a *Saved routes* button (the
   route-curve glyph), followed by *Ride history* and the gear/Settings
   button. The first two show only while browsing, not while planning or
   navigating.
2. Tapping it opens the **Saved routes** sheet:
   - empty state offers **Import GPX**;
   - the toolbar's down-arrow also imports.
3. **Import GPX** drives the system document picker
   (`.fileImporter`). Pick a `.gpx` file → it's parsed and saved
   (full point set). A green "Imported …" confirmation flashes.
4. Tap a saved route → **detail**:
   - a **map preview** at the top shows the route's shape (start = green
     dot, end = red dot, blue casing line) so the rider recognises it at
     a glance before starting;
   - rename it;
   - **Edit** (top-right) to prune or reorder its points (see below);
   - **Add stop** (waypoint routes with fewer than 19 points: starting
     adds your live location, so one slot under the 20-point editing limit
     stays free): search for a place, it's added before the end;
   - **Export as GPX**, delete it, or **Start navigation**.
5. **Start navigation** stages a `PlannedRoute` (origin = live GPS) and
   dismisses back to the picker, which shows the normal planning UI.
   From there the existing *Connect to dash → Start* path takes over
   unchanged (auto-start, reroute, arrival, dash glyphs all apply).

## Saving a route from the planner

While planning (search → preview, multi-stop, or a shared Maps link),
the **bookmark** in the top bar saves the plan's points to Saved routes
as a `.waypoints` route (`SavedRoute.fromPlan`). Plan at home, save,
and at the bike just open Saved routes → **Start navigation**.

- Every point is stored, your current location included — as a fixed
  point named after the place (coordinates when offline; rename it in the
  route detail). Don't want it? Remove it from the plan before saving.
  Saving again re-reads your position, so the saved start follows you if
  you re-save somewhere else.
- On start the live location is the routing origin as always, and the
  first point is skipped if you're already within 300 m of it — a loop
  planned at home and started at home just rides the loop.
- Only the points are stored, not the computed roads: legs are recomputed
  on start (fresh traffic). A grey alternative you picked is not kept —
  add a via stop to pin a specific road.
- Tapping the bookmark asks for a name (**Cancel** / **Save**),
  prefilled with `First stop → Last stop` (or the destination for a
  single stop; coordinates for an unnamed stop). Saving the plan again
  prefills a custom name it was saved under (typed, or renamed in the
  library), so it survives edits; an automatic one is recomputed for the
  new stops. Leave it blank for the automatic name. A typed name (here or
  in the route detail) is capped at 80 characters; an unedited automatic
  one is kept whole.
- If you tap Start or Cancel, or open another screen, while the save is
  looking up your location, it saves under the suggested name without
  asking — rename it in the library. An auto-start armed by Connect waits
  until the prompt is answered.
- Hidden for a plan launched from Saved routes (it's already there). The
  icon fills once saved and re-arms when you change the stops or a
  dropped pin gets its real name; saving again **updates** the same
  entry instead of adding a copy.

## Editing a saved route

The detail screen's **Edit** button (`EditButton`) reveals per-point
editing in the *Points* section:

- **Delete a point** — swipe or the red minus. The store enforces a
  **2-point floor** (`updatePoints` refuses to drop below start+end), and
  a multi-delete that would cross the floor only removes down to it.
- Inline editing is only offered for routes with ≤20 points; a longer
  route (e.g. a recorded track) just shows its point count.
- **Reorder points** — drag handles, **waypoint routes only**. A recorded
  `.track`'s order *is* its shape, so reordering is disabled there (the
  `.onMove` handler is `nil`) — only deletion of a stray point is offered.
- Every edit calls `SavedRoutesStore.updatePoints`, which **recomputes
  the stored distance** from the new geometry and re-persists. The map
  preview re-renders to match.

## How a GPX file maps to a route

The importer (`GPXImporter.parse`) picks ONE geometry, by priority:

| GPX content          | `RouteKind`  | Treatment                                  |
|----------------------|--------------|--------------------------------------------|
| `<rte><rtept>`       | `.waypoints` if ≤20 points (`RoutePoint.editableListThreshold`), else `.track` | kept as-is |
| `<trk><trkseg><trkpt>` | `.track`   | all segments concatenated; the jump between segments is left out of the length, and the breaks are kept for export |
| `<wpt>` only         | `.waypoints` | every waypoint kept; planned as stops, thinned past 50 |

- If a file has **both** a track and loose waypoints, the **track wins**
  (it's the actual intended path); the stray `<wpt>`s are ignored so two
  unrelated geometries don't get mixed.
- Namespacing is tolerated (`gpx:trkpt`, default ns, etc.) — matching is
  on the element's **local name**.
- Points with missing / NaN / out-of-range `lat`/`lon` are skipped, not
  fatal.
- The FULL point set is saved at import (preview map + GPX export keep
  full precision). A `.track` is reduced to ≤40 via-points
  (`RoutePoint.navigableCap`, Douglas–Peucker) only transiently when it
  is handed to the planner (`beginPlanningFromSavedRoute`). In Google mode
  the cap is 10 (`navigableCap`): every leg is a route request plus a
  navigation request.
- Named points (`<name>` inside a `<wpt>`/`<rtept>`) are **force-kept**
  through that reduction — a rider-named fuel stop or viewpoint never gets
  simplified away. Past 50 named points some are left out, because every
  leg is a route request; the planner says how many.
- **Distance** is measured along the FULL, pre-reduction trace, so a
  simplified track still reports its true on-the-ground length.

### Why ≤40 via-points

MKDirections is called once per leg (point→point), so the cap bounds
network + recompute cost and stays within Apple's rate limits; Douglas–Peucker
keeps the most significant vertices, so the navigated line still tracks
the original GPX closely. This reuses the existing multi-waypoint engine
(`PlannedRoute` + `RoutingService`) verbatim — see
`AppStatus.beginPlanningFromSavedRoute`.

## Start mode: first vs nearest

When the rider taps Start, `RouteStartPlanner.analyze` compares the live
fix to the route:

- **From the first point** — drive to the route start, then ride the
  whole thing start→end.
- **From the nearest point** — snap onto the route at the closest point
  and ride from there (skip the leading portion already behind you).

The app only **prompts** when the nearest point isn't the first one AND
starting from first would mean a meaningful (>300 m) detour backwards.
Otherwise it silently starts from the first point. The live GPS location
is always prepended as the routing origin so MKDirections has a real
source for the first leg, and the first point to navigate is dropped
when you're within 300 m of it (`RouteStartPlanner.droppingReachedStart`)
so guidance doesn't open with an instant "arrived at stop 1". Of a track
all the leading points within 300 m go, so a ride started a little way
along it isn't led back to a point behind the rider. A round
trip saved from the planner at home starts and ends at home, so at home
the saving over the first point is a few metres at most — no prompt. It
never prompts either when you're already within 300 m of the route's
destination (a loop saved without its home point, a GPX loop): "from the
nearest point" would arrive at once, so it rides from the first point.

## Persistence

`SavedRoutesStore` keeps **one JSON file per route** in
`Application Support/SavedRoutes/<route id>.json`: the route and its
`position` in the library (the order is not that of `createdAt`). Long
tracks are too big for `UserDefaults`.

- Every change writes that one file before the call returns (atomically,
  then read back), so a save survives the app being killed right after it.
  If the write fails (full disk) the rider is told, the route stays in the
  list, and the next change writes it again.
- A file that can't be decoded costs only its own route. It is logged, left
  on disk and never overwritten.

**Upgrade from 2.0.0 build 2 and older.** The library was one value in
`UserDefaults` (`SavedRoutesStore.v1`). On launch each of its routes is
copied to a file, and only when all of them are written is the value itself
copied to `SavedRoutes/v1-migrated.json`, which marks it as done. Until then
the rider sees all routes and the next launch carries on (files that exist
are kept, with their later edits). A route deleted in the app before the
marker is written can come back once. The old value is never changed or
deleted: it is the backup, and what build 2 shows after a downgrade.

After a downgrade and back the value differs from the marker. Routes the
older build added come in, ones it edited come in as a second route next to
the current one, and ones it deleted stay.

## Files

| File | Role |
|------|------|
| `Navigation/Models/SavedRoute.swift` | `SavedRoute` + `RoutePoint` + `RouteKind` (Codable) |
| `Navigation/GPXParser.swift` | `GPXImporter` (SAX) + `GPXGeometry` (haversine, RDP, validity) |
| `RideStats/GPXExporter.swift` | GPX 1.1 export of a saved route (detail view → *Export as GPX*) |
| `Navigation/SavedRoutesStore.swift` | library on disk (one file per route), CRUD, take-over of the old `UserDefaults` value |
| `Navigation/RouteStartPlanner.swift` | pure first/nearest decision logic |
| `UI/Navigation/SavedRoutesListView.swift` | library list + `.fileImporter` |
| `UI/Navigation/SavedRouteDetailView.swift` | preview / rename / edit points / delete / start |
| `UI/Navigation/SavedRoutePreviewMap.swift` | static `MKMapSnapshotter` route thumbnail (polyline + start/end pins) |
| `App/AppStatus.swift` | `beginPlanningFromSavedRoute(_:mode:nearestIndex:)` |
| `UI/MapPickerView.swift` | toolbar button + sheet wiring |

## Tests

The geometry + start logic is mirrored 1:1 in Python so it's pinned
without booting Xcode (the app code imports SwiftUI/MapKit, which only
build on a Mac):

- `tools/fake_dash/tests/gpx_geometry_mirror.py` — port of `GPXGeometry`
  (incl. `bounding_span` used by the preview map) + `RouteStartPlanner` +
  the GPX extraction-priority rule.
- `tools/fake_dash/tests/test_gpx_import.py` — haversine,
  perpendicular distance, RDP reduce (endpoints/names kept, hard cap,
  order preserved, idempotent), extraction priority (rte>trk>wpt),
  tolerance (namespaces, bad coords, name fallback), full-trace distance,
  start-mode analyze + navigable-point truncation, and preview bounding
  span (center, padding, min-span clamp, order-independence).
- `tools/fake_dash/tests/test_saved_routes_migration.py` — the take-over
  from `UserDefaults` with a kill or a full disk at every single write, an
  unreadable route, a downgrade and back. The same cases run on the real
  store in `SavedRoutesStorageTests` (`SavedRouteFromPlanTests.swift`).

```
make fake-dash-test          # on the host (pip install -e "tools/fake_dash[dev]")
# or, locally:
cd tools/fake_dash && python3 -m pytest tests/test_gpx_import.py -q
```

## Saving a recorded ride

*Ride history* (clock icon) offers **Save to routes**, and the trip panel
**Save ride**, for a recorded ride: it's stored as a `.track` route built from the GPS trace
(`RideStatsService.savedRoute(from:)`), and can be exported as GPX.

## Follow track (no routing)

**Follow track** (purple, under the blue **Start navigation** in the route
detail, and on the plan screen of a route started from Saved routes or a
GPX opened from another app) rides the route as it is, for tracks Apple
Maps can't route (dirt, off-road):

- It's a free ride (`AppStatus.startFreeRide(following:)`): the dash shows
  the map, the rider and the route drawn in purple (`MapStyle.trackLineColor`,
  never the navigation blue), with **every point** of the saved route, no
  Douglas–Peucker and no 40-point cap, and a chequered flag at its end. A
  waypoint-only GPX is drawn as straight segments between its points.
- No turns, ETA, voice or rerouting. A 5 s "Track only - no turns" notice
  opens the ride.
- More than 100 m off the route, a dashed purple line runs from the rider
  to the **nearest point of the route** (the first point a circle growing
  round the rider touches: `RouteProjection.project(...).nearest`, on a
  segment, not the nearest vertex), with the distance in a pill. Under 50 m
  it goes (`RouteProjection.backLineVisible`).
- The map under it follows the route's own pattern: the corridor along the
  track is baked **ahead of the rider** (the rolling `RouteTileCache.extend`,
  ~5 km ahead, as in navigation), from wherever they join it, while they are
  within ~1 km of the track. Nothing is downloaded in advance for the whole
  track (the OSM tile policy forbids bulk pre-fetching; the z=16 layer the
  dash draws up to ~65 km/h is baked the same way), so with no signal the
  line and the position stay and the map is whatever the 30-day tile cache
  holds. A track ridden against its direction only gets the tiles round the
  rider (the window runs along the track's own direction); its tiles are
  still evicted behind the rider, so the cache doesn't grow.
- Not connected: the tap connects to the saved bike (or the demo link)
  and the ride starts once the dash is up; the phone is held awake
  meanwhile. With several bikes the rider connects first (until then the
  button is disabled in the detail and hidden on the plan screen). A staged road plan gives way.

## Not done here / future

- **Turn-by-turn along a raw GPX line** — navigation routes via
  MKDirections between reduced points, which keeps maneuver glyphs,
  reroute and ETA. Follow track draws the exact line but has no turns.
- **Build verification** — the Python mirror suite pins the logic; the
  app itself is built and unit-tested by `xcodebuild test` in
  `.github/workflows/ios-build.yml` on every push except website-, docs-
  and Markdown-only ones.
