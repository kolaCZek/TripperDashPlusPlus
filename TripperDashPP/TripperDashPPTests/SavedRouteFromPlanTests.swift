//
//  SavedRouteFromPlanTests.swift
//  TripperDashPPTests
//
//  feat/save-route-from-planner — the REAL `SavedRoute.fromPlan`,
//  `SavedRoutesStore.replace` and `RouteStartPlanner.analyze` (the Python
//  suite only mirrors them): every point kept (live origin as a named
//  fixed point), route name rules, empty names, distance fallback, re-save
//  overwrites (under the rider's name), road-distance writes, and the start rules — a loop started at home skips home
//  without a prompt; a one-way route joined near its end still prompts.
//

import CoreLocation
import Foundation
import MapKit
import Testing
@testable import TripperDashPP

/// A folder of its own: the default one is the app's real library.
private func newFolder() -> URL {
    FileManager.default.temporaryDirectory.appending(path: "routes-\(UUID().uuidString)", directoryHint: .notDirectory)
}

@MainActor
private func emptyStore() -> SavedRoutesStore {
    SavedRoutesStore(defaults: UserDefaults(suiteName: "test.routes.\(UUID().uuidString)")!, directory: newFolder())
}

@MainActor
struct SavedRouteFromPlanTests {

    private let home = Waypoint.currentLocation(CLLocationCoordinate2D(latitude: 50.2385, longitude: 14.2011))
    private func stop(_ name: String, _ lat: Double, _ lon: Double) -> Waypoint {
        Waypoint(name: name, coordinate: CLLocationCoordinate2D(latitude: lat, longitude: lon))
    }

    @Test func keepsTheLiveOriginAsANamedFixedPoint() throws {
        let fix = CLLocationCoordinate2D(latitude: 50.2390, longitude: 14.2020)
        let r = try #require(SavedRoute.fromPlan(
            [home, stop("Mělník", 50.3505, 14.4741), stop("Kokořín", 50.4330, 14.5780)],
            roadDistanceMeters: 42_000, currentLocation: fix, currentLocationName: "Zvoleněves"))
        #expect(r.kind == .waypoints)
        #expect(r.points.map(\.name) == ["Zvoleněves", "Mělník", "Kokořín"])
        #expect(r.points[0].latitude == fix.latitude && r.points[0].longitude == fix.longitude)
        #expect(r.name == "Zvoleněves → Kokořín")
        #expect(r.totalDistanceMeters == 42_000)
    }

    @Test func ungeocodedOriginFallsBackToCoordinatesAndNeverToCurrentLocation() throws {
        let r = try #require(SavedRoute.fromPlan([home, stop("Kokořín", 50.4330, 14.5780)],
                                                 roadDistanceMeters: nil))
        #expect(r.points[0].name == nil)
        #expect(r.name == "50.2385, 14.2011 → Kokořín")
        #expect(!r.points.contains { $0.name == "Current location" })
    }

    @Test func singleStopIsNamedAfterItAndUncomputedFallsBackToStraightLine() throws {
        // Origin removed from the plan by the rider → just the stops.
        let one = try #require(SavedRoute.fromPlan([stop("Kokořín", 50.4330, 14.5780)],
                                                   roadDistanceMeters: nil))
        #expect(one.name == "Kokořín")
        #expect(one.totalDistanceMeters == 0)
        let two = try #require(SavedRoute.fromPlan(
            [stop("Mělník", 50.3505, 14.4741), stop("Kokořín", 50.4330, 14.5780)],
            roadDistanceMeters: nil))
        #expect(two.totalDistanceMeters > 10_000 && two.totalDistanceMeters < 12_000)
    }

    @Test func onlyTheLiveOriginSavesNothing() {
        #expect(SavedRoute.fromPlan([home], roadDistanceMeters: nil) == nil)
    }

    @Test func emptyStopNameFallsBackToCoordinates() throws {
        let r = try #require(SavedRoute.fromPlan([stop("", 50.4330, 14.5780)],
                                                 roadDistanceMeters: nil))
        #expect(r.points[0].name == nil)
        #expect(r.name == "50.4330, 14.5780")
    }

    @Test func replaceKeepsIdAndCreatedAt() throws {
        let store = emptyStore()
        let first = try #require(SavedRoute.fromPlan([stop("Kokořín", 50.4330, 14.5780)],
                                                     roadDistanceMeters: nil,
                                                     now: Date(timeIntervalSince1970: 1_000)))
        store.add(first)
        let edited = try #require(SavedRoute.fromPlan(
            [stop("Mělník", 50.3505, 14.4741), stop("Kokořín", 50.4330, 14.5780)],
            roadDistanceMeters: nil))
        let out = try #require(store.replace(id: first.id, with: edited))
        #expect(store.routes.count == 1)
        #expect(out.id == first.id && out.createdAt == first.createdAt)
        #expect(out.name == "Mělník → Kokořín")
        #expect(store.replace(id: UUID(), with: edited) == nil)
    }

    @Test func roadDistanceIsWrittenOnlyForTheRoutedPoints() throws {
        let store = emptyStore()
        let route = try #require(SavedRoute.fromPlan(
            [stop("Mělník", 50.3505, 14.4741), stop("Kokořín", 50.4330, 14.5780)],
            roadDistanceMeters: nil))
        store.add(route)
        let routed = route.points
        store.setRoadDistance(id: route.id, meters: 21_500, forPoints: routed)
        #expect(store.route(id: route.id)?.totalDistanceMeters == 21_500)
        // A later edit changed the points: the late result is dropped.
        store.updatePoints(id: route.id, points: routed.reversed())
        let straight = try #require(store.route(id: route.id)?.totalDistanceMeters)
        store.setRoadDistance(id: route.id, meters: 99_000, forPoints: routed)
        #expect(store.route(id: route.id)?.totalDistanceMeters == straight)
        // Unknown id: no-op.
        store.setRoadDistance(id: UUID(), meters: 1, forPoints: routed)
        #expect(store.routes.count == 1)
    }

    @Test func plannerSaveUsesTheRidersNameOrFallsBack() throws {
        let store = emptyStore()
        let route = try #require(SavedRoute.fromPlan(
            [stop("Mělník", 50.3505, 14.4741), stop("Kokořín", 50.4330, 14.5780)],
            roadDistanceMeters: nil, now: Date(timeIntervalSince1970: 1_000)))
        let first = store.save(route, named: "  Sunday loop ", replacing: nil)
        #expect(first.name == "Sunday loop")
        // Re-save: same entry (id, createdAt), the name typed this time.
        let again = store.save(route, named: "Kokořín via Mělník", replacing: first.id)
        #expect(store.routes.count == 1)
        #expect(again.id == first.id && again.createdAt == first.createdAt)
        #expect(again.name == "Kokořín via Mělník")
        // Blank → the automatic name; a gone id → added anew.
        let blank = store.save(route, named: "   ", replacing: UUID())
        #expect(blank.name == "Mělník → Kokořín")
        #expect(store.routes.count == 2)
        // A pasted essay is capped, with no trailing blank at the cut; a
        // library rename is capped too.
        let long = store.save(route, named: String(repeating: "x", count: 500), replacing: nil)
        #expect(long.name.count == SavedRoutesStore.maxNameLength)
        let cutAtSpace = store.save(route, named: String(repeating: "a", count: 79) + " b", replacing: nil)
        #expect(cutAtSpace.name == String(repeating: "a", count: 79))
        store.rename(id: first.id, to: String(repeating: "y", count: 200))
        #expect(store.routes.first { $0.id == first.id }?.name.count == SavedRoutesStore.maxNameLength)
    }

    @Test func unchangedLongAutomaticNameIsKeptWhole() throws {
        let store = emptyStore()
        let route = try #require(SavedRoute.fromPlan(
            [stop("Parkoviště u Státního hradu Kokořín, Kokořínský Důl", 50.4330, 14.5780),
             stop("Rozhledna na vrchu Vlhošť, Holany", 50.5580, 14.4180)],
            roadDistanceMeters: nil))
        #expect(route.name.count > SavedRoutesStore.maxNameLength)
        // Save tapped on the prefilled automatic name: not truncated, so it
        // still reads as automatic and won't stick to changed stops.
        let saved = store.save(route, named: route.name, replacing: nil)
        #expect(saved.name == route.name)
        #expect(saved.customName == nil)
    }

    @Test func automaticNameWithAStrayBlankStaysAutomatic() throws {
        let store = emptyStore()
        // A stop label with a trailing blank (MKMapItem / shared link): the
        // prompt's text is trimmed, but it's still the automatic name.
        let route = try #require(SavedRoute.fromPlan(
            [stop("Mělník", 50.3505, 14.4741), stop("Kokořín ", 50.4330, 14.5780)],
            roadDistanceMeters: nil))
        let saved = store.save(route, named: route.name, replacing: nil)
        #expect(saved.name == route.name)
        #expect(saved.customName == nil)
    }

    @Test func onlyACustomNameIsSuggestedOnResave() throws {
        var saved = try #require(SavedRoute.fromPlan(
            [stop("Mělník", 50.3505, 14.4741), stop("Kokořín", 50.4330, 14.5780)],
            roadDistanceMeters: nil))
        // Saved under the automatic name → not suggested again, so a changed
        // destination gets its own `First → Last`.
        #expect(saved.customName == nil)
        saved.name = "Sunday loop"
        #expect(saved.customName == "Sunday loop")
        let single = try #require(SavedRoute.fromPlan([stop("Úštěk", 50.5850, 14.3420)],
                                                      roadDistanceMeters: nil))
        #expect(single.name == "Úštěk" && single.customName == nil)
    }

    private let loop = [RoutePoint(latitude: 50.2385, longitude: 14.2011, name: "Zvoleněves"),
                        RoutePoint(latitude: 50.3505, longitude: 14.4741, name: "Mělník"),
                        RoutePoint(latitude: 50.4330, longitude: 14.5780, name: "Kokořín"),
                        RoutePoint(latitude: 50.2386, longitude: 14.2012, name: "Home")]

    @Test func loopStartedAtHomeSkipsHomeWithoutAPrompt() {
        let bike = CLLocationCoordinate2D(latitude: 50.2387, longitude: 14.2015)   // ~30 m off
        let d = RouteStartPlanner.analyze(points: loop, riderLocation: bike)
        #expect(d.shouldPrompt == false)
        let nav = RouteStartPlanner.droppingReachedStart(
            RouteStartPlanner.navigablePoints(loop, mode: .fromFirst, nearestIndex: d.nearestIndex),
            riderLocation: bike)
        #expect(nav.map(\.name) == ["Mělník", "Kokořín", "Home"])
    }

    @Test func firstPointIsKeptWhenTheRiderIsNotThere() {
        let away = CLLocationCoordinate2D(latitude: 50.2450, longitude: 14.2011)   // ~720 m north
        #expect(RouteStartPlanner.droppingReachedStart(loop, riderLocation: away).count == 4)
        #expect(RouteStartPlanner.droppingReachedStart(loop, riderLocation: nil).count == 4)
        #expect(RouteStartPlanner.droppingReachedStart([loop[0]], riderLocation: loop[0].coordinate).count == 1)
    }

    @Test func aTrackDropsEveryLeadingPointTheRiderIsAt() {
        func line(_ n: Int, metres: Double) -> [RoutePoint] {
            (0..<n).map { RoutePoint(latitude: 50 + Double($0) * metres / 111_195, longitude: 14) }
        }
        let track = line(200, metres: 31)
        for at in [0, 5, 9] {
            let nav = RouteStartPlanner.droppingReachedStart(track, riderLocation: track[at].coordinate, isTrack: true)
            let first = nav.first?.latitude ?? 0
            #expect(first > track[at].latitude)          // never behind the rider
            #expect(nav.count == 200 - at - 10)          // 9 points ahead are within 300 m
        }
        // Out 1.8 km and back beside it: the end, next to the start, stays.
        let out = line(40, metres: 45)
        let loop = out + out.reversed().map { RoutePoint(latitude: $0.latitude, longitude: 14.001) }
        let round = RouteStartPlanner.droppingReachedStart(loop, riderLocation: loop[0].coordinate, isTrack: true)
        #expect(round.count == loop.count - 7)
        #expect(round.last == loop.last)
        // All of it within 300 m: the end is still a destination.
        let short = line(20, metres: 10)
        let rest = RouteStartPlanner.droppingReachedStart(short, riderLocation: short[4].coordinate, isTrack: true)
        #expect(rest.count == 1)
        #expect(rest.last == short.last)
        // A list of stops drops the first one only.
        let stops = line(3, metres: 100)
        let left = RouteStartPlanner.droppingReachedStart(stops, riderLocation: stops[0].coordinate)
        #expect(left.count == 2)
    }

    @Test func loopWithoutOriginStartedAtItsEndDoesNotPrompt() {
        // Review 3 of #151: nearest = the destination the rider stands on →
        // "from nearest" would arrive at once; ride from the first point.
        let noOrigin = Array(loop.dropFirst())                 // Mělník, Kokořín, Home
        let d = RouteStartPlanner.analyze(points: noOrigin,
                                          riderLocation: CLLocationCoordinate2D(latitude: 50.2387, longitude: 14.2015))
        #expect(d.nearestIndex == 2)
        #expect(d.shouldPrompt == false)
    }

    @Test func denseTrackStartedAtItsEndDoesNotPrompt() {
        // Review 4 of #151: on a dense track the rider at the end is nearest
        // to a point just before it; still "at the destination".
        let step = 22 / 111_320 / cos(50 * Double.pi / 180)
        let track = (0..<500).map { RoutePoint(latitude: 50, longitude: 14 + Double($0) * step) }
        let rider = CLLocationCoordinate2D(latitude: 50, longitude: 14 + 497 * step + 0.00001)
        let d = RouteStartPlanner.analyze(points: track, riderLocation: rider)
        #expect(d.nearestIndex == 497)
        #expect(d.shouldPrompt == false)
    }

    @Test func oneWayRouteJoinedNearItsEndStillPrompts() {
        // Review 2 of #151: A → B → C with C 80 km past B; the rider is
        // 30 km short of C, so C is the nearest point — ask, don't
        // silently send them 100+ km back to A.
        let oneWay = [RoutePoint(latitude: 50.00, longitude: 14.0, name: "A"),
                      RoutePoint(latitude: 50.10, longitude: 14.0, name: "B"),
                      RoutePoint(latitude: 50.82, longitude: 14.0, name: "C")]
        let rider = CLLocationCoordinate2D(latitude: 50.55, longitude: 14.0)
        let d = RouteStartPlanner.analyze(points: oneWay, riderLocation: rider)
        #expect(d.nearestIndex == 2)
        #expect(d.shouldPrompt == true)
    }

    @Test func plannerCancelAsksOnlyForAnUnsavedMultiStopPlan() {
        let three = ["a|Home", "b|Mělník", "c|Kokořín"]
        #expect(MapPickerView.planHasUnsavedWork(stops: three, saved: nil))
        #expect(MapPickerView.planHasUnsavedWork(stops: three, saved: ["a|Home", "c|Kokořín"]))
        #expect(!MapPickerView.planHasUnsavedWork(stops: three, saved: three))
        // A→B is one search away — cancel straight through, as before.
        #expect(!MapPickerView.planHasUnsavedWork(stops: ["a|Home", "c|Kokořín"], saved: nil))
    }
}

/// feat/edit-route-mid-ride — the pure half of the "Edit route" sheet: which
/// stops are still ahead, and the replacement plan's waypoints.
@MainActor
struct EditRouteMidRideTests {

    private func stop(_ name: String, _ lat: Double, _ lon: Double) -> Waypoint {
        Waypoint(name: name, coordinate: CLLocationCoordinate2D(latitude: lat, longitude: lon))
    }
    private let here = CLLocationCoordinate2D(latitude: 50.30, longitude: 14.40)

    @Test func remainingStopsStartAtTheCurrentLegsDestination() {
        let home = Waypoint.currentLocation(CLLocationCoordinate2D(latitude: 50.2385, longitude: 14.2011))
        let a = stop("Mělník", 50.3505, 14.4741)
        let b = stop("Kokořín", 50.4330, 14.5780)
        let c = stop("Doksy", 50.5647, 14.6550)
        let plan = PlannedRoute(waypoints: [home, a, b, c])
        #expect(PlannedRoute.remainingStops(of: plan, fromLegIndex: 0) == [a, b, c])
        #expect(PlannedRoute.remainingStops(of: plan, fromLegIndex: 1) == [b, c])
        #expect(PlannedRoute.remainingStops(of: plan, fromLegIndex: 2) == [c])
        #expect(PlannedRoute.remainingStops(of: plan, fromLegIndex: 3).isEmpty)
        // Single-destination nav: the destination alone.
        #expect(PlannedRoute.remainingStops(of: PlannedRoute(waypoints: [home, c]), fromLegIndex: 0) == [c])
    }

    @Test func detourGoesIntoTheLegItLiesOnNotAnEarlierFailedOne() {
        // Panaji → Margao → Mapusa: the first leg failed for another reason
        // (nothing near the detour), the second crosses the Mandovi.
        let panaji = Waypoint.currentLocation(CLLocationCoordinate2D(latitude: 15.4909, longitude: 73.8278))
        let mapusa = stop("Mapusa", 15.5937, 73.8142)
        let margao = stop("Margao", 15.2832, 73.9862)
        let plan = PlannedRoute(waypoints: [panaji, margao, mapusa])
        let detour = CLLocationCoordinate2D(latitude: 15.50149, longitude: 73.83725)
        // Leg 0 Panaji→Margao runs away from the bridge, leg 1 Margao→Mapusa passes it.
        #expect(plan.legForDetour(detour, among: [0, 1]) == 1)
        #expect(plan.legForDetour(detour, among: [0]) == 0)
        #expect(plan.legForDetour(detour, among: []) == nil)
        #expect(plan.legForDetour(detour, among: [7]) == nil)   // not a leg of this plan
    }

    @Test func aRoundTripOverTheSameBridgeGetsAStopForEachCrossing() {
        // Panaji → Mapusa → Panaji: both legs cross the Mandovi. The first
        // detour goes into leg 0; the legs that now touch it are skipped, so
        // the next one goes into the way back, and then nothing is left.
        let panaji = Waypoint.currentLocation(CLLocationCoordinate2D(latitude: 15.4909, longitude: 73.8278))
        let mapusa = stop("Mapusa", 15.5937, 73.8142)
        let home = stop("Home", 15.4909, 73.8278)
        let plan = PlannedRoute(waypoints: [panaji, mapusa, home])
        let detour = CLLocationCoordinate2D(latitude: 15.50149, longitude: 73.83725)
        #expect(plan.legForDetour(detour, among: [0, 1]) == 0)   // a tie: the lower index
        plan.addWaypoint(Waypoint(name: "Old Mandovi bridge", coordinate: detour), at: 1)
        // legs: Panaji→bridge, bridge→Mapusa (both touch it), Mapusa→Home
        #expect(plan.legs.count == 3)
        #expect(plan.legForDetour(detour, among: [0, 1, 2]) == 2)
        plan.addWaypoint(Waypoint(name: "Old Mandovi bridge", coordinate: detour), at: 3)
        #expect(plan.legForDetour(detour, among: Set(plan.legs.indices)) == nil)
    }

    @Test func replacementIsTheLiveOriginThenTheEditedStops() throws {
        let a = stop("Mělník", 50.3505, 14.4741)
        let b = stop("Kokořín", 50.4330, 14.5780)
        let wps = try #require(PlannedRoute.replacementWaypoints(currentLocation: here, stops: [b, a]))
        #expect(wps.count == 3)
        #expect(wps[0].isCurrentLocation)
        #expect(wps[0].coordinate.latitude == here.latitude && wps[0].coordinate.longitude == here.longitude)
        #expect(Array(wps.dropFirst()) == [b, a])   // reorder kept, ids kept
        // One leg per gap, from here.
        #expect(PlannedRoute(waypoints: wps).legs.count == 2)
    }

    @Test func draftOriginIsReplacedAndNoStopGivesNothing() throws {
        let old = Waypoint.currentLocation(CLLocationCoordinate2D(latitude: 50.0, longitude: 14.0))
        let a = stop("Mělník", 50.3505, 14.4741)
        // The draft's own origin row is passed in as-is: replaced by `here`.
        let wps = try #require(PlannedRoute.replacementWaypoints(currentLocation: here, stops: [old, a]))
        #expect(wps.count == 2 && wps[0].id != old.id && wps[1] == a)
        #expect(wps.filter(\.isCurrentLocation).count == 1)
        #expect(PlannedRoute.replacementWaypoints(currentLocation: here, stops: []) == nil)
        #expect(PlannedRoute.replacementWaypoints(currentLocation: here, stops: [old]) == nil)
    }

    @Test func editorIsNotOfferedForTracksOrDensePlans() {
        let home = Waypoint.currentLocation(here)
        let small = PlannedRoute(waypoints: [home, stop("A", 50.35, 14.47), stop("B", 50.43, 14.57)])
        #expect(small.isEditableMidRide)
        small.isTrack = true
        #expect(!small.isEditableMidRide)
        let dense = PlannedRoute(waypoints: [home] + (0..<RoutePoint.editableListThreshold).map {
            stop("P\($0)", 50 + Double($0) * 0.01, 14)
        })
        #expect(!dense.isEditableMidRide)
    }

    @Test func progressBaselineKeepsTheDistanceAlreadyRidden() {
        // 30 km ridden, then an edit to two new legs of 20 + 50 km: the bar
        // stays at 30/100, not 0, and the tick sits at (30 + 20)/100.
        let edited = ActiveNavigator.progressBaseline(alreadyCovered: 30_000, legDistances: [20_000, 50_000])
        #expect(edited.total == 100_000)
        #expect(edited.fractions == [0.5])
        // A fresh start is the plain sum; a negative "covered" is clamped.
        let fresh = ActiveNavigator.progressBaseline(alreadyCovered: 0, legDistances: [20_000, 50_000])
        #expect(fresh.total == 70_000)
        #expect(fresh.fractions == [20_000.0 / 70_000.0])
        #expect(ActiveNavigator.progressBaseline(alreadyCovered: -5, legDistances: [1_000]).total == 1_000)
        #expect(ActiveNavigator.progressBaseline(alreadyCovered: 0, legDistances: [1_000]).fractions.isEmpty)
    }

    @Test func liveActivityPushesANewDestinationName() {
        let old = RideActivityAttributes.ContentState(
            maneuverSymbol: "arrow.up", distanceText: "300 m", maneuverText: nil,
            etaText: "ETA 14:30", remainingText: "42 km left", progress: 0.4,
            isRerouting: false, destinationName: nil)
        var renamed = old
        renamed.destinationName = "Doksy"
        #expect(!LiveActivityController.shouldPush(old: old, new: old, imperial: false))
        #expect(LiveActivityController.shouldPush(old: old, new: renamed, imperial: false))
    }

    /// The Live Activity ended on every link drop, and a locked phone can't
    /// start a new one: it must outlive a drop, and nothing else.
    @Test func liveActivityOutlivesOnlyADropThatMayRecover() {
        let down = BikeLink.LinkState.reconnecting
        let up = BikeLink.LinkState.connected
        let cancelled = BikeLink.LinkState.idle
        #expect(LiveActivityController.survives(rideOn: true, link: down))
        #expect(LiveActivityController.survives(rideOn: true, link: up))          // the stream alone failed
        #expect(!LiveActivityController.survives(rideOn: false, link: down))      // stopped or arrived meanwhile
        #expect(!LiveActivityController.survives(rideOn: false, link: up))
        #expect(!LiveActivityController.survives(rideOn: true, link: cancelled))
    }

    @Test func liveActivityHasNothingStaleWithoutNavigationOrLink() {
        let riding = RideActivityAttributes.ContentState(
            maneuverSymbol: "arrow.up", distanceText: "300 m", maneuverText: "Turn left",
            etaText: "ETA 14:30", remainingText: "42 km left", progress: 0.4,
            isRerouting: true, destinationName: "Doksy")
        let down = LiveActivityController.reconnecting(after: riding)
        let free = LiveActivityController.freeRide
        for card in [down, free] {
            #expect(card.etaText == nil && card.remainingText == nil)
            #expect(card.progress == 0 && !card.isRerouting)
            #expect(LiveActivityController.shouldPush(old: riding, new: card, imperial: false))
            #expect(LiveActivityController.shouldPush(old: card, new: riding, imperial: false))
        }
        #expect(down.destinationName == "Doksy")      // the edited title stays
        #expect(free.destinationName != nil)          // else it shows the old destination
        #expect(down.distanceText != riding.distanceText && free.distanceText != riding.distanceText)
    }
}

/// The REAL `GPXImporter`: a track's length is summed per `<trkseg>`, so a
/// recording gap (GPS lost, a pause, a second `<trk>`) adds no straight line.
@MainActor
struct GPXImportDistanceTests {
    private func c(_ lat: Double, _ lon: Double) -> CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: lat, longitude: lon)
    }
    private func pt(_ lat: Double, _ lon: Double) -> String { "<trkpt lat=\"\(lat)\" lon=\"\(lon)\"/>" }
    private func gpx(_ body: String) -> Data {
        Data("<?xml version=\"1.0\"?><gpx version=\"1.1\" xmlns=\"http://www.topografix.com/GPX/1/1\">\(body)</gpx>".utf8)
    }

    /// Two ~0.7 km pieces about 11 km apart.
    private var ridden: Double {
        GPXGeometry.haversine(c(50.0, 14.0), c(50.0, 14.01)) + GPXGeometry.haversine(c(50.1, 14.0), c(50.1, 14.01))
    }

    /// Exporters that name every point ("RPT001") had no cap at all: hundreds
    /// of legs, more than Apple answers.
    @Test func aFewStopsTooManyDoNotCostMostOfThem() {
        let stops: [RoutePoint] = (0..<51).map { i -> RoutePoint in
            RoutePoint(latitude: 50 + Double(i) * 0.01, longitude: 14, name: "Stop \(i)")
        }
        let kept = GPXGeometry.reduce(stops, cap: 40)
        #expect(kept.count == 40 + GPXGeometry.stopsOverCap)
        #expect(kept.first == stops.first && kept.last == stops.last)
    }

    @Test func aTrackWithEveryPointNamedIsStillReduced() {
        let all: [RoutePoint] = (0..<313).map { i -> RoutePoint in
            let lat: Double = 50 + Double(i) * 0.002
            let lon: Double = 14 + sin(Double(i) / 12) * 0.05
            return RoutePoint(latitude: lat, longitude: lon, name: "RPT\(i)")
        }
        let kept = GPXGeometry.reduce(all, cap: 40)
        #expect(kept.count >= 2 && kept.count <= 40)
        #expect(kept.first?.id == all.first?.id && kept.last?.id == all.last?.id)
        // The very same points in ride order, names included.
        let ids = Set(kept.map(\.id))
        let expected: [RoutePoint] = all.filter { ids.contains($0.id) }
        #expect(kept == expected)
        #expect(GPXGeometry.namedCount(kept) == kept.count)
        let google = GPXGeometry.reduce(all, cap: 10, hardCap: true)
        #expect(google.count == 10)
    }

    @Test func aFewNamedStopsPastTheCapAreAllKept() {
        let most = 40 + GPXGeometry.stopsOverCap
        let stops: [RoutePoint] = (0..<most).map { i -> RoutePoint in
            RoutePoint(latitude: 50 + Double(i) * 0.01, longitude: 14, name: "Stop \(i)")
        }
        let kept = GPXGeometry.reduce(stops, cap: 40)
        #expect(kept == stops)
    }

    @Test func gapBetweenSegmentsIsNotCounted() throws {
        let r = try GPXImporter.importRoute(from: gpx("""
            <trk><trkseg>\(pt(50.0, 14.0))\(pt(50.0, 14.01))</trkseg><trkseg></trkseg>\
            <trkseg>\(pt(50.1, 14.0))\(pt(50.1, 14.01))</trkseg></trk>
            """), filename: "gap.gpx")
        #expect(r.kind == .track && r.points.count == 4)  // every point kept
        #expect(abs(r.totalDistanceMeters - ridden) < 0.01)
        #expect(r.segmentStarts == [2])
    }

    @Test func exportKeepsTheGapsSoAReimportMeasuresTheSame() throws {
        let first = try GPXImporter.importRoute(from: gpx("""
            <trk><trkseg>\(pt(50.0, 14.0))\(pt(50.0, 14.01))</trkseg>\
            <trkseg>\(pt(50.1, 14.0))\(pt(50.1, 14.01))</trkseg></trk>
            """), filename: "gap.gpx")
        let xml = try #require(GPXExporter.gpx(from: first))
        #expect(xml.components(separatedBy: "<trkseg>").count == 3)  // two pieces
        let again = try GPXImporter.importRoute(from: Data(xml.utf8), filename: "gap.gpx")
        #expect(again.segmentStarts == [2])
        #expect(abs(again.totalDistanceMeters - ridden) < 0.01)
        // Without breaks it's still one piece.
        var whole = first
        whole.segmentStarts = nil
        let oneXml = try #require(GPXExporter.gpx(from: whole))
        #expect(oneXml.components(separatedBy: "<trkseg>").count == 2)
    }

    @Test func aTrailingEmptySegmentStoresNoBreak() throws {
        let r = try GPXImporter.importRoute(from: gpx(
            "<trk><trkseg>\(pt(50.0, 14.0))\(pt(50.0, 14.01))</trkseg><trkseg/></trk>"), filename: nil)
        #expect(r.segmentStarts == nil)
    }

    @Test func aRouteWinsOverASegmentedTrackAndDropsItsBreaks() throws {
        let r = try GPXImporter.importRoute(from: gpx("""
            <rte><rtept lat="50.0" lon="14.0"/><rtept lat="50.1" lon="14.0"/></rte>\
            <trk><trkseg>\(pt(49.0, 14.0))</trkseg><trkseg>\(pt(49.5, 14.0))</trkseg></trk>
            """), filename: nil)
        #expect(r.kind == .waypoints && r.segmentStarts == nil)
        #expect(abs(r.totalDistanceMeters - GPXGeometry.haversine(c(50.0, 14.0), c(50.1, 14.0))) < 0.01)
    }

    @Test func gapBetweenTracksIsNotCounted() throws {
        let r = try GPXImporter.importRoute(from: gpx("""
            <trk><trkseg>\(pt(50.0, 14.0))\(pt(50.0, 14.01))</trkseg></trk>\
            <trk><trkseg>\(pt(50.1, 14.0))\(pt(50.1, 14.01))</trkseg></trk>
            """), filename: "two.gpx")
        #expect(abs(r.totalDistanceMeters - ridden) < 0.01)
        #expect(r.segmentStarts == [2])
    }

    @Test func editingTheTrackPointsDropsTheBreaks() throws {
        let r = try GPXImporter.importRoute(from: gpx("""
            <trk><trkseg>\(pt(50.0, 14.0))\(pt(50.0, 14.01))</trkseg>\
            <trkseg>\(pt(50.1, 14.0))\(pt(50.1, 14.01))</trkseg></trk>
            """), filename: "gap.gpx")
        let store = emptyStore()
        store.add(r)
        #expect(store.route(id: r.id)?.segmentStarts == [2])
        // Indices no longer match the edited list, so they must not survive.
        store.updatePoints(id: r.id, points: Array(r.points.dropFirst()))
        #expect(store.route(id: r.id)?.segmentStarts == nil)
    }

    @Test func oneSegmentAndRoutesMeasureTheWholeLine() throws {
        let line = GPXGeometry.pathLength([c(50.0, 14.0), c(50.0, 14.01), c(50.1, 14.01)])
        let trk = try GPXImporter.importRoute(from: gpx(
            "<trk><trkseg>\(pt(50.0, 14.0))\(pt(50.0, 14.01))\(pt(50.1, 14.01))</trkseg></trk>"), filename: nil)
        #expect(abs(trk.totalDistanceMeters - line) < 0.01)
        let rte = try GPXImporter.importRoute(from: gpx(
            "<rte><rtept lat=\"50.0\" lon=\"14.0\"/><rtept lat=\"50.0\" lon=\"14.01\"/><rtept lat=\"50.1\" lon=\"14.01\"/></rte>"),
            filename: nil)
        #expect(abs(rte.totalDistanceMeters - line) < 0.01)
    }
}

/// `RoutingService.recompute` while the rider edits the stops: a deleted stop
/// used to crash it on a stale leg index. The network is `legStub`, whose
/// answers take the place of the wait. Python mirror:
/// tools/fake_dash/tests/test_planning_cancel_lifecycle.py.
@MainActor
struct RecomputeWhileEditingTests {

    private final class Asked { var legs: [String] = [] }

    private let stops = ["O", "A", "B", "C", "D"].enumerated().map { i, name in
        Waypoint(name: name, coordinate: CLLocationCoordinate2D(latitude: 50 + Double(i) / 10, longitude: 14))
    }

    private static func road(_ meters: Double) -> [RouteOption] {
        [RouteOption(index: 0, google: GoogleRoute(coordinates: [], distance: meters, duration: 60,
                                                   description: "", warnings: [], hasTolls: false))]
    }

    private let noFilters = RoutePreferences(avoidHighways: false, avoidTolls: false)

    @Test func deletingAStopKeepsTheOtherLegs() async throws {
        let plan = PlannedRoute(waypoints: stops)
        let b = stops[2].id
        let asked = Asked()
        let routing = RoutingService()
        routing.legStub = { from, to in
            asked.legs.append((from?.name ?? "") + to.name)
            if asked.legs.count == 1 { plan.removeWaypoint(id: b) }
            return Self.road(Double(asked.legs.count))
        }
        try await routing.recompute(plan, dirtyLegIndices: plan.allLegIndices, preferences: noFilters)
        #expect(asked.legs == ["OA", "CD"])   // AC belongs to the delete's own request
        #expect(plan.legs.map { $0.selected?.distanceMeters } == [1, nil, 2])
    }

    @Test func aReplyNeverLandsOnAnotherLegAndErrorsAreNumberedAsShown() async throws {
        let plan = PlannedRoute(waypoints: stops)
        let extra = Waypoint(name: "X", coordinate: CLLocationCoordinate2D(latitude: 50.05, longitude: 14))
        let asked = Asked()
        let routing = RoutingService()
        routing.legStub = { _, to in
            asked.legs.append(to.name)
            guard asked.legs.count == 1 else { throw RoutingError.timedOut(seconds: 1) }
            plan.addWaypoint(extra, at: 1)   // splits the leg being routed
            return Self.road(1)
        }
        do {
            try await routing.recompute(plan, dirtyLegIndices: plan.allLegIndices, preferences: noFilters)
            Issue.record("the timeout was not reported")
        } catch RoutingError.legComputationFailed(let legs) {
            #expect(legs == [2, 3, 4])   // AB, BC, CD with X in the list
        }
        #expect(plan.legs.allSatisfy { !$0.isComputed })
        #expect(asked.legs == ["A", "B"])
    }

    @Test func aLegEditedAwayTakesItsErrorAlong() async throws {
        let plan = PlannedRoute(waypoints: stops)
        let d = stops[4].id
        let routing = RoutingService()
        routing.legStub = { _, _ in
            plan.removeWaypoint(id: d)
            throw RoutingError.onlyRoadsClosedToMotorcycles(roadName: "NH 1")
        }
        try await routing.recompute(plan, dirtyLegIndices: [3], preferences: noFilters)
        #expect(plan.legs.count == 3)
    }
}

/// `RoutingService.recompute` after a preference change, and when Apple limits
/// the requests. Python mirror: tools/fake_dash/tests/test_route_retry.py.
@MainActor
struct RouteRetryTests {

    private final class Asked { var legs: [String] = [] }

    private let plan = PlannedRoute(waypoints: ["O", "A", "B", "C", "D"].enumerated().map { i, name in
        Waypoint(name: name, coordinate: CLLocationCoordinate2D(latitude: 50 + Double(i) / 10, longitude: 14))
    })
    private let noFilters = RoutePreferences(avoidHighways: false, avoidTolls: false)
    private let noHighways = RoutePreferences(avoidHighways: true, avoidTolls: false)

    /// An Apple route: a Google one would be asked for again as the other engine's.
    private static func road() -> RouteOption { RouteOption(index: 0, route: MKRoute()) }

    @Test func applesLimitStopsTheOtherRequestsAndIsNamed() async throws {
        let asked = Asked()
        let routing = RoutingService()
        routing.legStub = { _, to in
            asked.legs.append(to.name)
            if to.name == "B" { throw MKError(.loadingThrottled) }
            return [Self.road()]
        }
        do {
            try await routing.recompute(plan, dirtyLegIndices: plan.allLegIndices, preferences: noFilters)
            Issue.record("the limit was not reported")
        } catch RoutingError.throttled {}
        #expect(asked.legs == ["A", "B"])
        #expect(!plan.isReady(for: noFilters))
        // "Try again" asks for the missing legs only.
        asked.legs = []
        routing.legStub = { _, to in
            asked.legs.append(to.name)
            return [Self.road()]
        }
        let missing = Set(plan.legs.indices.filter { !plan.legs[$0].isComputed })
        try await routing.recompute(plan, dirtyLegIndices: missing, preferences: noFilters)
        #expect(asked.legs == ["B", "C", "D"])
        #expect(plan.isReady(for: noFilters))
    }

    @Test func aChangedPreferenceEmptiesEveryRouteFirst() async throws {
        let asked = Asked()
        let routing = RoutingService()
        routing.legStub = { _, _ in [Self.road(), Self.road()] }
        try await routing.recompute(plan, dirtyLegIndices: plan.allLegIndices, preferences: noFilters)
        plan.setSelectedOption(legIndex: 0, optionIndex: 1)
        #expect(plan.isReady(for: noFilters))
        #expect(!plan.isReady(for: noHighways))   // before anything was asked for again
        let running = plan
        routing.legStub = { _, to in
            if asked.legs.isEmpty { #expect(running.legs.allSatisfy { !$0.isComputed }) }
            asked.legs.append(to.name)
            throw URLError(.notConnectedToInternet)
        }
        try? await routing.recompute(plan, dirtyLegIndices: [1], preferences: noHighways)
        #expect(asked.legs == ["A", "B", "C", "D"])
        #expect(!plan.isComputed)                 // no old route is left to start
        #expect(plan.staysOnApple)
        #expect(plan.legs[0].selectedOptionIndex == 0)
    }

    @Test func aRecomputeWithTheOldPreferencesStops() async throws {
        let asked = Asked()
        let routing = RoutingService()
        let old = Self.road(), new = Self.road()
        let running = plan, changed = noHighways
        routing.legStub = { _, to in
            asked.legs.append(to.name)
            guard asked.legs.count == 1 else { return [new] }
            // Changed while the first leg is under way: its reply comes last.
            try await routing.recompute(running, dirtyLegIndices: running.allLegIndices, preferences: changed)
            return [old]
        }
        try await routing.recompute(plan, dirtyLegIndices: plan.allLegIndices, preferences: noFilters)
        #expect(asked.legs == ["A", "A", "B", "C", "D"])
        #expect(plan.legs.allSatisfy { $0.selected == new })
        #expect(plan.isReady(for: noHighways))
    }
}

/// `RoutingService.routeMissingLegsOnApple`: which leg a handover from Google
/// is stuck on, and why. Python mirror: tools/fake_dash/tests/test_google_dead_zone.py.
@MainActor
struct RouteMissingLegsOnAppleTests {

    private final class Asked { var legs: [String] = [] }

    private let plan = PlannedRoute(waypoints: ["O", "A", "B", "C"].enumerated().map { i, name in
        Waypoint(name: name, coordinate: CLLocationCoordinate2D(latitude: 50 + Double(i) / 10, longitude: 14))
    })
    private let noFilters = RoutePreferences(avoidHighways: false, avoidTolls: false)

    private static func road() -> [RouteOption] {
        [RouteOption(index: 0, google: GoogleRoute(coordinates: [], distance: 1, duration: 60,
                                                   description: "", warnings: [], hasTolls: false))]
    }

    @Test func stopsAtTheFirstGapAndAsksOnlyForWhatIsMissing() async {
        let asked = Asked()
        let routing = RoutingService()
        // No signal for the second leg; the third would be a closed road.
        routing.legStub = { _, to in
            asked.legs.append(to.name)
            if to.name == "B" { throw URLError(.notConnectedToInternet) }
            if to.name == "C" { throw RoutingError.onlyRoadsClosedToMotorcycles(roadName: "NH 1") }
            return Self.road()
        }
        let first = await routing.routeMissingLegsOnApple(plan, preferences: noFilters, timeout: 5, isStillLive: { true })
        #expect(first?.leg == 1)
        #expect(first?.gap == .unanswered)
        #expect(asked.legs == ["A", "B"])
        // Signal back: the leg that has a route isn't asked for again.
        asked.legs = []
        routing.legStub = { _, to in
            asked.legs.append(to.name)
            if to.name == "C" { throw RoutingError.onlyRoadsClosedToMotorcycles(roadName: "NH 1") }
            return Self.road()
        }
        let second = await routing.routeMissingLegsOnApple(plan, preferences: noFilters, timeout: 5, isStillLive: { true })
        #expect(second?.leg == 2)
        #expect(second?.gap == .closedToMotorcycles)
        #expect(asked.legs == ["B", "C"])
        routing.legStub = { _, _ in Self.road() }
        let done = await routing.routeMissingLegsOnApple(plan, preferences: noFilters, timeout: 5, isStillLive: { true })
        #expect(done?.leg == nil)
        #expect(plan.isComputed)
    }

    @Test func applesOwnNoRouteIsNotADeadZone() async {
        let routing = RoutingService()
        routing.legStub = { _, _ in throw MKError(.directionsNotFound) }
        let unknown = await routing.routeMissingLegsOnApple(plan, preferences: noFilters, timeout: 5, isStillLive: { true })
        #expect(unknown?.leg == 0)
        #expect(unknown?.gap == .noRoute)
        routing.legStub = { _, _ in throw MKError(.serverFailure) }
        let busy = await routing.routeMissingLegsOnApple(plan, preferences: noFilters, timeout: 5, isStillLive: { true })
        #expect(busy?.leg == 0)
        #expect(busy?.gap == .unanswered)
    }

    @Test func aRideThatMovedOnIsLeftAlone() async {
        let asked = Asked()
        let routing = RoutingService()
        routing.legStub = { _, to in
            asked.legs.append(to.name)
            return Self.road()
        }
        let gap = await routing.routeMissingLegsOnApple(plan, preferences: noFilters, timeout: 5, isStillLive: { false })
        #expect(gap?.leg == nil)
        #expect(asked.legs == ["A"])
        #expect(plan.legs.allSatisfy { !$0.isComputed })
    }
}

/// The library on disk: one file per route, and the take-over of the single
/// UserDefaults value that builds up to 2.0.0 (2) kept. Python mirror:
/// tools/fake_dash/tests/test_saved_routes_migration.py.
@MainActor
struct SavedRoutesStorageTests {

    private let v1Key = "SavedRoutesStore.v1"
    private let defaults = UserDefaults(suiteName: "test.routes.\(UUID().uuidString)")!
    private let folder = newFolder()

    private func launch() -> SavedRoutesStore { SavedRoutesStore(defaults: defaults, directory: folder) }

    private func route(_ name: String, day: Double = 0, points: Int = 2) -> SavedRoute {
        SavedRoute(name: name, kind: .track,
                   points: (0..<points).map { RoutePoint(latitude: 50 + Double($0) / 1e5, longitude: 14.123456789) },
                   totalDistanceMeters: 1234.5678,
                   createdAt: Date(timeIntervalSince1970: 1_790_000_000.123 - day * 86_400))
    }

    private func oldBuildSaves(_ routes: [SavedRoute]) throws -> Data {
        let data = try JSONEncoder().encode(SavedRoutesPayload(routes: routes))
        defaults.set(data, forKey: v1Key)
        return data
    }

    private func file(_ r: SavedRoute) -> URL { folder.appending(path: "\(r.id.uuidString).json") }

    @Test func aSaveIsOnDiskWhenItReturns() {
        let r = route("Alps", points: 60_000)
        let store = launch()
        store.add(r)
        let same = launch().routes == [r]              // the app killed right here
        #expect(same)
        #expect(defaults.data(forKey: v1Key) == nil)   // never into UserDefaults
        store.rename(id: r.id, to: "Dolomites")
        #expect(launch().routes.map(\.name) == ["Dolomites"])
        store.remove(id: r.id)
        #expect(launch().routes.isEmpty)
    }

    @Test func theOldLibraryComesOverWholeInOrderAndStaysAsABackup() throws {
        // `createdAt` runs against the order: sorting by date would show.
        let library = [route("C", day: 0), route("A", day: 1), route("B", day: 2)]
        let v1 = try oldBuildSaves(library)
        let store = launch()
        #expect(store.routes == library)
        #expect(defaults.data(forKey: v1Key) == v1)
        for r in library {
            #expect(FileManager.default.fileExists(atPath: file(r).path(percentEncoded: false)))
        }
        // What the rider does from now on isn't undone by the old value.
        store.remove(id: library[1].id)
        let added = store.add(route("D", day: 3))
        #expect(launch().routes == [library[0], library[2], added])
    }

    @Test func oneUnreadableOldRouteCostsOnlyItself() throws {
        let v1 = try oldBuildSaves([route("A"), route("B"), route("C")])
        var json = try #require(try JSONSerialization.jsonObject(with: v1) as? [String: Any])
        var rows = try #require(json["routes"] as? [[String: Any]])
        rows[1]["points"] = "garbage"
        json["routes"] = rows
        let broken = try JSONSerialization.data(withJSONObject: json)
        defaults.set(broken, forKey: v1Key)
        #expect(launch().routes.map(\.name) == ["A", "C"])
        #expect(defaults.data(forKey: v1Key) == broken)
    }

    @Test func oneUnreadableFileCostsOnlyItselfAndIsNotOverwritten() throws {
        let store = launch()
        let a = store.add(route("A"))
        let b = store.add(route("B"))
        let c = store.add(route("C"))
        let garbage = Data("not a route".utf8)
        try garbage.write(to: file(b))
        let next = launch()
        #expect(next.routes == [a, c])
        next.add(route("D"))
        let kept = try Data(contentsOf: file(b))
        #expect(kept == garbage)
    }

    @Test func aMigrationThatCouldNotWriteShowsTheRoutesAndIsDoneLater() throws {
        let library = [route("A"), route("B")]
        let v1 = try oldBuildSaves(library)
        try Data("in the way".utf8).write(to: folder)   // no folder, no write
        #expect(launch().routes == library)
        #expect(defaults.data(forKey: v1Key) == v1)
        try FileManager.default.removeItem(at: folder)
        #expect(launch().routes == library)
        defaults.removeObject(forKey: v1Key)            // the files alone will do
        #expect(launch().routes == library)
    }

    @Test func aMigrationCutShortCarriesOnAndKeepsLaterEdits() throws {
        let library = [route("A"), route("B"), route("C")]
        _ = try oldBuildSaves(library)
        let store = launch()
        // As if killed with B and the marker not written yet.
        try FileManager.default.removeItem(at: file(library[1]))
        try FileManager.default.removeItem(at: folder.appending(path: "v1-migrated.json"))
        store.rename(id: library[2].id, to: "C renamed")
        #expect(launch().routes.map(\.name) == ["A", "B", "C renamed"])
    }

    @Test func aMarkerThatWasNotWrittenAddsNoSecondCopy() throws {
        let a = route("A")
        _ = try oldBuildSaves([a])
        _ = launch()
        let marker = folder.appending(path: "v1-migrated.json")
        let before = try Data(contentsOf: marker)
        let edited = SavedRoute(id: a.id, name: "A there", kind: a.kind, points: a.points,
                                totalDistanceMeters: a.totalDistanceMeters, createdAt: a.createdAt)
        _ = try oldBuildSaves([edited])
        _ = launch()
        try before.write(to: marker)   // as if writing the new one had failed
        let names = launch().routes.map(\.name)
        #expect(names == ["A", "A there"])
    }

    @Test func backFromAnOlderBuildNothingIsLost() throws {
        let library = [route("A"), route("B"), route("C")]
        _ = try oldBuildSaves(library)
        launch().rename(id: library[0].id, to: "A here")
        // The older build renames A, deletes C and saves D.
        var edited = library[0]
        edited.name = "A there"
        _ = try oldBuildSaves([edited, library[1], route("D")])
        let back = launch()
        #expect(back.routes.map(\.name) == ["A here", "B", "C", "A there", "D"])
        #expect(Set(back.routes.map(\.id)).count == 5)
        #expect(launch().routes == back.routes)         // taken over once
    }

    @Test func aFailedSaveIsWrittenWithTheNextOne() throws {
        try Data("in the way".utf8).write(to: folder)
        let store = launch()
        let a = store.add(route("A"))
        #expect(store.routes == [a])
        try FileManager.default.removeItem(at: folder)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let b = store.add(route("B"))
        #expect(launch().routes == [a, b])
    }
}
