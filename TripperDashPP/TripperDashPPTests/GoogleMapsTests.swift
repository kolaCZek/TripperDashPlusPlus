//
//  GoogleMapsTests.swift
//  TripperDashPPTests
//
//  2.0.0 Google Maps provider (#316).
//

import CoreLocation
import Foundation
import MapKit
import Testing
@testable import TripperDashPP

/// Google mode, second audit: toll data, two-wheeler coverage, track points,
/// the wait at a cold launch. Python mirror: tools/fake_dash/tests/test_google_mode_audit.py.
@MainActor
struct GoogleModeAuditTests {
    private static func at(_ lat: Double, _ lon: Double) -> CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: lat, longitude: lon)
    }

    /// A plan whose legs are Google routes along `lines`.
    private static func plan(_ lines: [[CLLocationCoordinate2D]]) -> PlannedRoute {
        var stops: [Waypoint] = [Waypoint(name: "Start", coordinate: lines[0][0])]
        for line in lines { stops.append(Waypoint(name: "Point", coordinate: line[line.count - 1])) }
        let plan = PlannedRoute(waypoints: stops)
        for (i, line) in lines.enumerated() {
            let route = GoogleRoute(coordinates: line, distance: 1000, duration: 60,
                                    description: "", warnings: [], hasTolls: false)
            plan.setOptions([RouteOption(index: 0, google: route)], forLegIndex: i)
        }
        return plan
    }

    @Test func tollDataIsAskedForOnlyWhenAvoidingTolls() {
        func extras(avoidTolls: Bool) -> [String]? {
            let body = GoogleRoutes.body(from: Self.at(50, 14), to: Self.at(51, 15),
                                         preferences: RoutePreferences(avoidHighways: true, avoidTolls: avoidTolls),
                                         mode: "TWO_WHEELER")
            return body["extraComputations"] as? [String]
        }
        let wanted: [String]? = ["TOLLS"]
        let avoiding = extras(avoidTolls: true)
        let notAvoiding = extras(avoidTolls: false)
        #expect(avoiding == wanted)
        #expect(notAvoiding == nil)
    }

    @Test func oneUnroutableLegKeepsTwoWheelerRoutes() {
        let start = Self.at(28.61, 77.21), badStop = Self.at(28.9, 77.5), other = Self.at(28.3, 77.1)
        var coverage = TwoWheelerCoverage()
        coverage.foundCarOnly(from: start, to: badStop)
        // The same leg again (the fix moved a little) goes straight to the car route …
        #expect(!coverage.asksTwoWheeler(from: Self.at(28.6101, 77.2101), to: badStop))
        // … any other still asks, also after the bad stop was tried from elsewhere.
        #expect(coverage.asksTwoWheeler(from: start, to: other))
        coverage.foundCarOnly(from: Self.at(28.7, 77.3), to: badStop)
        #expect(coverage.asksTwoWheeler(from: start, to: other))
    }

    @Test func aCarOnlyAreaIsLearntAfterTwoSeparateLegs() {
        let prague = Self.at(50.08, 14.42)
        var coverage = TwoWheelerCoverage()
        coverage.foundCarOnly(from: prague, to: Self.at(50.2, 14.5))
        coverage.foundCarOnly(from: Self.at(50.3, 14.6), to: Self.at(50.4, 14.7))
        #expect(!coverage.asksTwoWheeler(from: prague, to: Self.at(50.5, 14.8)))
        #expect(coverage.asksTwoWheeler(from: Self.at(28.61, 77.21), to: Self.at(28.3, 77.1)))   // elsewhere
    }

    /// A -> X -> B with X closed to motorcycles fails the leg to it and the leg from it.
    @Test func oneBadStopBetweenTwoLegsProvesNothing() {
        let a = Self.at(28.61, 77.21), b = Self.at(28.4, 77.0)
        var coverage = TwoWheelerCoverage()
        coverage.foundCarOnly(from: a, to: Self.at(28.9, 77.5))
        coverage.foundCarOnly(from: Self.at(28.9049, 77.4951), to: b)   // the next ~1 km cell
        #expect(coverage.asksTwoWheeler(from: a, to: b))
    }

    @Test func aBadStartPointProvesNothing() {
        let start = Self.at(28.61, 77.21)
        var coverage = TwoWheelerCoverage()
        for i in 0..<4 { coverage.foundCarOnly(from: start, to: Self.at(28.0 + Double(i) / 10, 77.5)) }
        #expect(coverage.asksTwoWheeler(from: Self.at(28.7, 77.3), to: Self.at(28.3, 77.1)))
    }

    @Test func aTwoWheelerRouteSettlesTheArea() {
        let start = Self.at(28.61, 77.21)
        var coverage = TwoWheelerCoverage()
        coverage.foundTwoWheeler(from: start)
        for i in 1...5 { coverage.foundCarOnly(from: start, to: Self.at(28.61 + Double(i) / 10, 77.5)) }
        #expect(coverage.asksTwoWheeler(from: start, to: Self.at(28.3, 77.1)))
    }

    @Test func aTrackPointIsATurnNotAnArrival() {
        let corner = Self.at(50.01, 14)
        let north = [Self.at(50, 14), corner]
        let plan = Self.plan([north, [corner, Self.at(50.01, 14.01)]])
        let line = MKPolyline(coordinates: north, count: north.count)
        func turn(_ kind: ManeuverKind?, leg: Int = 0) -> ManeuverKind? {
            ActiveNavigator.turnThroughTrackPoint(kind, in: plan, leg: leg, line: line)
        }
        #expect(turn(.arrive) == nil)          // a stop the rider chose
        plan.isTrack = true
        #expect(turn(.arrive) == .right)
        #expect(turn(.arriveLeft) == .right)   // the side of a "destination" says nothing
        #expect(turn(.left) == nil)            // the SDK's own turns stand
        #expect(turn(nil) == nil)
        #expect(turn(.arrive, leg: 1) == nil)  // the end of the track is an arrival
    }

    @Test func aTrackPointOnAStraightRoadIsStraightOn() {
        let north = [Self.at(50, 14), Self.at(50.01, 14)]
        let plan = Self.plan([north, [Self.at(50.01, 14), Self.at(50.02, 14)]])
        plan.isTrack = true
        let line = MKPolyline(coordinates: north, count: north.count)
        #expect(ActiveNavigator.turnThroughTrackPoint(.arrive, in: plan, leg: 0, line: line) == .straight)
    }

    @Test func aBuildWithoutSecretsHasNoKey() {
        #expect(GoogleMaps.usableKey(nil) == nil)
        #expect(GoogleMaps.usableKey("") == nil)
        #expect(GoogleMaps.usableKey("$" + "(GMS_KEY)") == nil)
        #expect(GoogleMaps.usableKey("abc") == "abc")
    }

    /// CI has no key; a developer's build may, with Google chosen.
    @Test func nobodyWithoutGoogleWaits() async {
        guard !GoogleMaps.inThisBuild else { return }
        let began = ContinuousClock.now
        await GoogleMaps.waitUntilReady()
        let took: Duration = ContinuousClock.now - began
        #expect(took < .seconds(1))
    }
}

@MainActor
struct GoogleMapsTests {
    @Test func mapProviderDefaultsToAppleAndPersists() {
        let d = UserDefaults(suiteName: "test.mapprovider.\(UUID().uuidString)")!
        // A 1.x blob without the key (imperial proves it decoded).
        d.set(Data(#"{"units":"imperial","decimalSeparator":"period","clockFormat":"h24"}"#.utf8),
              forKey: "dashNavSettings.v11")
        let s = DashNavSettings(defaults: d)
        #expect(s.units == .imperial)
        #expect(s.mapProvider == .apple)
        s.mapProvider = .google
        #expect(DashNavSettings(defaults: d).mapProvider == .google)
        #expect(DashNavSettings(defaults: d).units == .imperial)
    }

    @Test func encodesGooglesSamplePolyline() {
        // The example from Google's "Encoded Polyline Algorithm Format" page.
        let points = [(38.5, -120.2), (40.7, -120.95), (43.252, -126.453)]
            .map { CLLocationCoordinate2D(latitude: $0.0, longitude: $0.1) }
        #expect(GooglePlaces.encodePolyline(points) == "_p~iF~ps|U_ulLnnqC_mqNvxq`@")
    }

    @Test func parsesAutocompleteRows() throws {
        let json = #"""
        {"suggestions": [
          {"placePrediction": {"placeId": "A", "text": {"text": "Karlštejn, Czechia"},
            "structuredFormat": {"mainText": {"text": "Karlštejn"}, "secondaryText": {"text": "Czechia"}}}},
          {"queryPrediction": {"text": {"text": "karlštejn hotels"}}},
          {"placePrediction": {"placeId": "B", "text": {"text": "Shell, Praha"}}},
          {"placePrediction": {"placeId": "A", "text": {"text": "Karlštejn again"}}}
        ]}
        """#
        let rows = try GooglePlaces.suggestions(Data(json.utf8))
        #expect(rows == [PlaceSuggestion(id: "A", title: "Karlštejn", subtitle: "Czechia"),
                         PlaceSuggestion(id: "B", title: "Shell, Praha", subtitle: "")])
    }

    @Test func parsesPlaceDetails() throws {
        let json = #"{"displayName": {"text": "Benzina"}, "formattedAddress": "Slaný, Czechia", "location": {"latitude": 50.23, "longitude": 14.08}}"#
        let d = try #require(GooglePlaces.destination(Data(json.utf8)))
        #expect(d.name == "Benzina")
        #expect(d.addressLine == "Slaný, Czechia")
        #expect(d.coordinate.latitude == 50.23 && d.coordinate.longitude == 14.08)
        #expect(GooglePlaces.destination(Data(#"{"displayName": {"text": "No location"}}"#.utf8)) == nil)
    }

    @Test func namesAPinFromGeocoding() throws {
        func components(_ parts: String) -> Data {
            Data(#"{"status": "OK", "results": [{"address_components": [\#(parts)]}]}"#.utf8)
        }
        let street = try #require(GooglePlaces.placeName(components(#"""
            {"long_name": "315", "types": ["street_number"]},
            {"long_name": "Hlavní", "types": ["route"]},
            {"long_name": "Zvoleněves", "types": ["locality", "political"]}
            """#)))
        #expect(street.name == "Hlavní 315")
        #expect(street.address == "Hlavní, Zvoleněves")
        let poi = try #require(GooglePlaces.placeName(components(#"""
            {"long_name": "Karlštejn Castle", "types": ["point_of_interest", "establishment"]},
            {"long_name": "Karlštejn", "types": ["locality"]}
            """#)))
        #expect(poi.name == "Karlštejn Castle")
        #expect(poi.address == "Karlštejn")
        #expect(GooglePlaces.placeName(Data(#"{"status": "ZERO_RESULTS", "results": []}"#.utf8)) == nil)
    }

    @Test func decodesGooglesSamplePolyline() {
        let c = GoogleRoutes.decodePolyline("_p~iF~ps|U_ulLnnqC_mqNvxq`@")
        #expect(c.map(\.latitude) == [38.5, 40.7, 43.252])
        #expect(c.map(\.longitude) == [-120.2, -120.95, -126.453])
    }

    @Test func parsesRoutes() throws {
        let json = #"""
        {"routes": [
          {"distanceMeters": 48210, "duration": "2934s", "description": "D7",
           "polyline": {"encodedPolyline": "_p~iF~ps|U_ulLnnqC_mqNvxq`@"},
           "warnings": ["This route has tolls."], "travelAdvisory": {"tollInfo": {}}, "routeToken": "tok"},
          {"distanceMeters": 51000, "duration": "3100s", "polyline": {"encodedPolyline": "_p~iF~ps|U"}},
          {"distanceMeters": 50000, "duration": "3000s", "polyline": {"encodedPolyline": "_p~iF~ps|U_ulLnnqC"}}
        ]}
        """#
        let r = try GoogleRoutes.routes(Data(json.utf8))
        #expect(r.count == 2)   // the one-point polyline is dropped
        #expect(r[0].distance == 48210 && r[0].duration == 2934)
        #expect(r[0].description == "D7" && r[0].hasTolls && r[0].routeToken == "tok")
        #expect(!r[1].hasTolls && r[1].routeToken == nil && r[1].coordinates.count == 2)
        let option = RouteOption(index: 0, google: r[0])
        #expect(option.route == nil && option.distanceMeters == 48210 && option.summary == "via D7")
        #expect(option.coordinates.count == 3)
    }

    @Test func mapsGoogleManeuvers() {
        #expect(GoogleManeuver.kind(6, roundaboutExit: -1) == .left)
        #expect(GoogleManeuver.kind(13, roundaboutExit: -1) == .sharpRight)
        #expect(GoogleManeuver.kind(15, roundaboutExit: -1) == .uTurnLeft)
        #expect(GoogleManeuver.kind(24, roundaboutExit: -1) == .exitLeft)   // on-ramp keep left
        #expect(GoogleManeuver.kind(27, roundaboutExit: -1) == .exitRight)  // on-ramp slight right
        // Right-hand traffic roundabouts turn counter-clockwise (even raw values).
        #expect(GoogleManeuver.kind(48, roundaboutExit: 3) == .roundabout(exit: 3, clockwise: false))
        #expect(GoogleManeuver.kind(61, roundaboutExit: -1) == .roundabout(exit: 0, clockwise: true))
        #expect(GoogleManeuver.kind(2, roundaboutExit: -1) == .arrive)
        #expect(GoogleManeuver.kind(1, roundaboutExit: -1) == .straight)    // depart
        #expect(GoogleManeuver.kind(63, roundaboutExit: -1) == .ferry)
    }

    @Test func findsThePointAlongAPath() throws {
        let path = [CLLocationCoordinate2D(latitude: 50, longitude: 14),
                    CLLocationCoordinate2D(latitude: 50.01, longitude: 14),   // ~1112 m north
                    CLLocationCoordinate2D(latitude: 50.01, longitude: 14.01)]
        let half = try #require(ActiveNavigator.point(along: path, meters: 556))
        #expect(abs(half.latitude - 50.005) < 0.0001 && half.longitude == 14)
        let corner = try #require(ActiveNavigator.point(along: path, meters: 1112))
        #expect(abs(corner.latitude - 50.01) < 0.0001)
        #expect(ActiveNavigator.point(along: path, meters: 99_000) == nil)
        #expect(ActiveNavigator.point(along: path, meters: 0)?.latitude == 50)
    }

    @Test func proPeriodsResetMonthlyOrWeekly() {
        let iso = ISO8601DateFormatter()
        let d = iso.date(from: "2026-12-16T12:00:00Z")!   // weekly: TestFlight only
        #expect(Pro.periodKey(d, weekly: false) == "M2026-12")
        #expect(Pro.periodKey(d, weekly: true) == "W2026-51")
        // ISO weeks: 1 Jan 2027 (a Friday) still belongs to 2026's week 53.
        #expect(Pro.periodKey(iso.date(from: "2027-01-01T12:00:00Z")!, weekly: true) == "W2026-53")
        let nextMonth = Pro.periodStart(after: d, weekly: false)
        #expect(Pro.periodKey(nextMonth, weekly: false) == "M2027-1")
        #expect(nextMonth > d && Pro.periodKey(nextMonth.addingTimeInterval(-1), weekly: false) == "M2026-12")
    }

    @Test func proAllowances() {
        // One allowance for both plans, so the yearly plan never shows fewer rides.
        #expect(Pro.Plan.monthly.allowance == Pro.Plan.yearly.allowance)
        #expect(Pro.Plan.beta.allowance < Pro.Plan.monthly.allowance)
        #expect(Pro.Plan.yearly.weekly == false && Pro.Plan.beta.weekly)
    }

    @Test func countsGoogleCallsInCredits() {
        #expect(GoogleMaps.credits(for: URL(string: "https://routes.googleapis.com/directions/v2:computeRoutes")!) == 30)
        #expect(GoogleMaps.credits(for: URL(string: "https://places.googleapis.com/v1/places:searchText")!) == 64)
        #expect(GoogleMaps.credits(for: URL(string: "https://places.googleapis.com/v1/places:autocomplete")!) == 6)
        #expect(GoogleMaps.credits(for: URL(string: "https://places.googleapis.com/v1/places/ChIJ123")!) == 50)
        #expect(GoogleMaps.credits(for: URL(string: "https://maps.googleapis.com/maps/api/geocode/json")!) == 10)
        #expect(GoogleMaps.navigationDestinationCredits == 50)
    }

    @Test func googleStepKeepsItsNodesWhileTheStepAndRouteStay() {
        let a = GoogleStepState(maneuver: .left, instructions: "", node: .init(latitude: 1, longitude: 1),
                                number: 3, epoch: 2)
        #expect(a.keepingNodes(number: 3, epoch: 2) == a)
        #expect(a.keepingNodes(number: 4, epoch: 2) == nil)
        #expect(a.keepingNodes(number: 3, epoch: 3) == nil)
    }

    @Test func monthlyPeriodIsApplesSignedOneNotTheClock() {
        let bought = Date(timeIntervalSince1970: 1_800_000_000)
        let early = bought.addingTimeInterval(86_400), late = bought.addingTimeInterval(90 * 86_400)
        // Whatever the phone's date says, the monthly plan counts under its signed purchase date.
        #expect(Pro.key(.monthly, anchor: bought, now: early) == Pro.key(.monthly, anchor: bought, now: late))
        #expect(Pro.key(.monthly, anchor: bought, now: early) != Pro.key(.monthly, anchor: bought.addingTimeInterval(30 * 86_400), now: early))
        // The yearly plan counts calendar months, so its clock can move the month ...
        #expect(Pro.key(.yearly, anchor: bought, now: early) != Pro.key(.yearly, anchor: bought, now: late))
        // ... but the whole signed year has its own key and cap.
        #expect(Pro.yearlyMonths * Pro.Plan.yearly.allowance > Pro.Plan.yearly.allowance)
    }

    @Test func noSignalIsTriedAgainAndNeverEndsTheLeg() {
        // GMSRouteStatus: 3 network error, 9 location unavailable.
        for token in [true, false] {
            for status in [3, 9] {
                #expect(GoogleRouteAnswer.of(status: status, offline: false, hasToken: token, unclearTries: 99)
                        == .tryAgain(unclear: false))
            }
            // Another status, but iOS says the request never got out.
            for status in [nil, 0, 2, 6] as [Int?] {
                #expect(GoogleRouteAnswer.of(status: status, offline: true, hasToken: token, unclearTries: 99)
                        == .tryAgain(unclear: false))
            }
        }
    }

    @Test func whatGoogleCannotRouteGoesToAppleInsteadOfLooping() {
        // 2 no route found, 0 internal, 7/8/10 waypoints, 11 travel mode, 42 unknown.
        for status in [0, 2, 7, 8, 10, 11, 42] {
            #expect(GoogleRouteAnswer.of(status: status, offline: false, hasToken: true, unclearTries: 0) == .tryWithoutToken)
            #expect(GoogleRouteAnswer.of(status: status, offline: false, hasToken: false, unclearTries: 0)
                    == .useApple(googleRefused: false))
        }
        // Google's own refusal: 4 quota, 5 key.
        for status in [4, 5] {
            #expect(GoogleRouteAnswer.of(status: status, offline: false, hasToken: true, unclearTries: 0)
                    == .useApple(googleRefused: true))
        }
        // An answer that says nothing is tried again, but not forever.
        for status in [nil, 6] as [Int?] {
            #expect(GoogleRouteAnswer.of(status: status, offline: false, hasToken: true, unclearTries: 0)
                    == .tryAgain(unclear: true))
            #expect(GoogleRouteAnswer.of(status: status, offline: false, hasToken: true,
                                         unclearTries: GoogleRouteAnswer.maxUnclearTries)
                    == .useApple(googleRefused: false))
        }
        #expect(GoogleRouteAnswer.of(status: 1, offline: false, hasToken: true, unclearTries: 0) == .guide)
    }

    @Test func onlyWhatGoogleAnsweredCountsAgainstTheAllowance() {
        for status in [1, 2, 0, 10] {
            #expect(GoogleRouteAnswer.isCharged(status: status, offline: false, isRetry: false))
            #expect(GoogleRouteAnswer.isCharged(status: status, offline: false, isRetry: true))
        }
        for status in [nil, 3, 4, 5, 9] as [Int?] {
            #expect(!GoogleRouteAnswer.isCharged(status: status, offline: false, isRetry: false))
        }
        #expect(!GoogleRouteAnswer.isCharged(status: 0, offline: true, isRetry: false))
        // Canceled: sent and dropped by us, unless there was no signal to send it with.
        #expect(GoogleRouteAnswer.isCharged(status: 6, offline: false, isRetry: false))
        #expect(!GoogleRouteAnswer.isCharged(status: 6, offline: false, isRetry: true))
        #expect(!GoogleRouteAnswer.isCharged(status: 6, offline: false, isRetry: false, hung: true))
        #expect(GoogleRouteAnswer.isCharged(status: 1, offline: false, isRetry: false, hung: true))
    }

    @Test func noRouteIsCountedPerLeg() {
        var rounds = ActiveNavigator.NoRouteRounds()
        let first = rounds.note(.noRoute, leg: 0)
        let second = rounds.note(.noRoute, leg: 0)
        let otherLeg = rounds.note(.noRoute, leg: 1)
        let silence = rounds.note(.unanswered, leg: 1)
        let again = rounds.note(.noRoute, leg: 1)
        let counted: [Int] = [first, second, otherLeg, silence, again]
        let expected: [Int] = [1, 2, 1, 0, 1]
        #expect(counted == expected)
    }

    /// Google's SDK keeps the app awake with its own GPS. It may let go only
    /// once the reconnect has given up on the dash, with the phone put away.
    @Test @MainActor func googleGpsRestsOnlyAfterTheReconnectGaveUp() {
        func rests(_ link: BikeLink.LinkState, gaveUp: Bool = true, inBackground: Bool = true,
                   navigating: Bool = true, freeRiding: Bool = false, demo: Bool = false,
                   startWanted: Bool = false) -> Bool {
            AppStatus.googleGpsMayRest(link: link, gaveUp: gaveUp, inBackground: inBackground,
                                       navigating: navigating, freeRiding: freeRiding, demo: demo,
                                       startWanted: startWanted)
        }
        let gone = BikeLink.LinkState.error("Reconnect timed out")
        #expect(rests(gone))
        let alive: [BikeLink.LinkState] = [.idle, .connecting, .handshaking, .reconnecting, .connected]
        for link in alive { #expect(!rests(link)) }
        #expect(!rests(gone, gaveUp: false))        // a first connect that failed
        #expect(!rests(gone, inBackground: false))
        #expect(!rests(gone, navigating: false))
        #expect(!rests(gone, freeRiding: true))
        #expect(!rests(gone, demo: true))
        #expect(!rests(gone, startWanted: true))
    }

    @Test @MainActor func theRestOfTheSameRoadIsNoReroute() {
        func at(_ lat: Double, _ lon: Double) -> CLLocationCoordinate2D {
            CLLocationCoordinate2D(latitude: lat, longitude: lon)
        }
        let route = [at(50, 14), at(50.01, 14), at(50.02, 14), at(50.02, 14.02)]
        #expect(GoogleGuidance.isRest(route, of: route))
        #expect(GoogleGuidance.isRest([at(50.005, 14.0001), route[1], route[2], route[3]], of: route))
        #expect(GoogleGuidance.isRest([at(50.015, 14), route[2], route[3]], of: route))
        // From a side road, over another road, to another end, no route before.
        #expect(!GoogleGuidance.isRest([at(50.015, 14.01), route[2], route[3]], of: route))
        #expect(!GoogleGuidance.isRest([at(50.005, 14), at(50.01, 14.01), route[3]], of: route))
        #expect(!GoogleGuidance.isRest([at(50.015, 14), route[2], at(50.03, 14)], of: route))
        #expect(!GoogleGuidance.isRest(route, of: []))
    }

    @Test func iosNetworkErrorIsFoundUnderTheSdksOwn() {
        let offline = NSError(domain: NSURLErrorDomain, code: NSURLErrorNotConnectedToInternet)
        let wrapped = NSError(domain: "com.google.sdk", code: 1, userInfo: [NSUnderlyingErrorKey: offline])
        #expect(GoogleRouteAnswer.isConnectionFailure(offline))
        #expect(GoogleRouteAnswer.isConnectionFailure(wrapped))
        #expect(!GoogleRouteAnswer.isConnectionFailure(NSError(domain: "com.google.sdk", code: 1)))
        #expect(!GoogleRouteAnswer.isConnectionFailure(nil))
    }

    @Test func aHandoverToAppleRetriesShortensOrWaitsForTheRiderToMove() {
        for leg in [0, 2] {   // a dead zone never costs a stop
            #expect(ActiveNavigator.handoverStep(for: .unanswered, leg: leg, rounds: 99) == .retry)
        }
        #expect(ActiveNavigator.handoverStep(for: .noRoute, leg: 1, rounds: 2) == .retry)
        #expect(ActiveNavigator.handoverStep(for: .noRoute, leg: 1, rounds: 3) == .shorten)
        #expect(ActiveNavigator.handoverStep(for: .noRoute, leg: 0, rounds: 3) == .retryAfterMoving)
        #expect(ActiveNavigator.handoverStep(for: .closedToMotorcycles, leg: 2, rounds: 0) == .shorten)
        #expect(ActiveNavigator.handoverStep(for: .closedToMotorcycles, leg: 0, rounds: 0) == .retryAfterMoving)
    }
}
