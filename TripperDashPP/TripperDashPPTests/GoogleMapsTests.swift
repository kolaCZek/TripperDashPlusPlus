//
//  GoogleMapsTests.swift
//  TripperDashPPTests
//
//  2.0.0 Google Maps provider (#316).
//

import CoreLocation
import Foundation
import Testing
@testable import TripperDashPP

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
}
