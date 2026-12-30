//
//  ManeuverDistanceTextTests.swift
//  TripperDashPPTests
//
//  The phone (HUD, Live Activity, demo preview) shows the distance to the
//  next turn rounded exactly like the dash's turn card: the bucketed value
//  the active-nav loop puts on the wire, in the unit the unit byte picks.
//

import CoreLocation
import Foundation
import Testing
@testable import TripperDashPP

struct ManeuverDistanceTextTests {

    @Test(arguments: [
        (24.0, "24 m"),     // < 50 m: nearest 1 m
        (73.0, "75 m"),     // 50…200 m: nearest 25 m
        (188.0, "200 m"),
        (437.0, "400 m"),   // ≥ 200 m: nearest 100 m
        (985.0, "1.0 km"),  // buckets to 1000 m → km, like the unit byte
        (1449.0, "1.4 km"),
        (123_456.0, "123.5 km"), // still tenths past 100 km, like the wire
    ])
    func metric(meters: Double, text: String) {
        #expect(DashNavSettings.maneuverDistanceText(meters: meters, imperial: false) == text)
    }

    @Test(arguments: [
        (30.0, "100 ft"),   // 98.4 ft → nearest 10 ft
        (100.0, "350 ft"),  // 328 ft → nearest 50 ft
        (500.0, "0.3 mi"),  // ≥ 160 m: nearest 0.1 mi
    ])
    func imperial(meters: Double, text: String) {
        #expect(DashNavSettings.maneuverDistanceText(meters: meters, imperial: true) == text)
    }

    /// Distance to the destination: not bucketed, but in the same units as
    /// the wire, so 800 m reads "0.5 mi", not "2625 ft".
    @Test(arguments: [
        (800.0, false, "800 m"),
        (1449.0, false, "1.4 km"),
        (123_456.0, false, "123.5 km"),
        (100.0, true, "328 ft"),
        (800.0, true, "0.5 mi"),
        (-5.0, false, "0 m"),
    ])
    func remaining(meters: Double, imperial: Bool, text: String) {
        #expect(DashNavSettings.wireDistanceText(meters: meters, imperial: imperial) == text)
    }

    @Test func commaDecimal() {
        #expect(DashNavSettings.maneuverDistanceText(meters: 1449, imperial: false,
                                                     useCommaDecimal: true) == "1,4 km")
    }

    /// The Live Activity (and the demo preview, which uses it) shows the
    /// same text as the HUD.
    @Test(arguments: [24.0, 73.0, 437.0, 985.0, 12_345.0])
    func liveActivityMatches(meters: Double) {
        for imperial in [false, true] {
            #expect(LiveActivityController.distanceText(meters: meters, imperial: imperial)
                    == DashNavSettings.maneuverDistanceText(meters: meters, imperial: imperial))
        }
    }

    /// The planner's route and leg lengths follow the rider's settings.
    @MainActor @Test func plannerDistanceFollowsTheSettings() throws {
        let defaults = try #require(UserDefaults(suiteName: "test.units.\(UUID().uuidString)"))
        let settings = DashNavSettings(defaults: defaults)
        settings.units = .imperial
        settings.decimalSeparator = .period
        #expect(settings.distanceText(meters: 100_000) == "62.1 mi")
        settings.units = .metric
        settings.decimalSeparator = .comma
        #expect(settings.distanceText(meters: 12_345) == "12,3 km")
        #expect(settings.distanceText(meters: 850) == "850 m")
    }
}

/// A street name in the instruction must not change the maneuver family, and
/// a real one must keep it. The Python suite has the full string tables.
@MainActor
struct ManeuverKeywordTests {

    @Test(arguments: [
        "skręć w lewo w zielona",
        "turn right on ferry road",
        "turn right onto railway street",
        "biegen sie links ab auf promenadeplatz",
        "gira a la derecha en retorno 5",
        "skręć w prawo w rondowa",
        "rechts abbiegen auf mergentheimer straße",
        "turn left on rampart street",
        "svolta a destra in via brescia",
        "turn right onto the ferry road",
        "odbočte vlevo na na přívozu",
        "skręć w lewo na przeprawowa",
        "turn left on crampton street",
        "svolta a destra in via ramponi",
        "turn left onto exit street",
    ])
    func streetNameIsNoManeuver(_ s: String) {
        #expect(!Keywords.isRoundabout(s))
        #expect(!Keywords.isUTurn(s, beforeDirection: true))
        #expect(!Keywords.isMerge(s))
        #expect(!Keywords.isExitRamp(s))
        #expect(!Keywords.isFerry(s, beforeDirection: true))
        #expect(!Keywords.isRailroad(s, beforeDirection: true))
        #expect(!Keywords.isArrive(s, beforeDirection: true))
    }

    /// Every bounded pattern compiles and still finds its own word.
    @Test func genuineManeuversStillMatch() {
        for (token, _) in Keywords.bounded {
            let all = Keywords.isRoundabout(token) || Keywords.isUTurn(token) || Keywords.isMerge(token)
                || Keywords.isExitRamp(token) || Keywords.isFerry(token) || Keywords.isArrive(token)
            #expect(all, "\(token) no longer matches")
        }
        #expect(Keywords.isRoundabout("turn right at the roundabout"))
        #expect(Keywords.isMerge("keep left to merge onto a4"))
        #expect(Keywords.isExitRamp("turn right onto the ramp"))
        #expect(Keywords.isExitRamp("nehmen sie die autobahnrampe"))
        #expect(Keywords.isFerry("continue onto the ferry", beforeDirection: true))
        #expect(Keywords.isFerry("ta bilfergen til horten", beforeDirection: true))
        #expect(Keywords.isArrive("ihr ziel liegt rechts", beforeDirection: true))
        // An arrival has no turn angle, so its whole text counts.
        #expect(Keywords.isArrive("rechts liegt ihr ziel"))
    }

    @Test(arguments: [
        "turn right to board the ferry",
        "turn right onto the ferry",
        "continue onto ferry",
        "biegen sie rechts ab auf die fähre",
        "tournez à droite et prenez le ferry",
        "skręć w prawo na prom",
        "przeprawa promowa do świnoujścia",
    ])
    func ferryBehindTheDirectionWord(_ s: String) {
        #expect(Keywords.isFerry(s, beforeDirection: true))
    }

    @Test(arguments: [
        "wjedź na rampę", "najeďte na rampu", "aja rampille", "ota ramppi", "zíďte zjazdom 12",
        "turn right onto ramp", "turn right onto exit 12", "turn right onto an exit ramp",
    ])
    func inflectedRampAndExit(_ s: String) {
        #expect(Keywords.isExitRamp(s))
    }

    @Test func uTurnRightBehindTheDirectionWord() {
        #expect(Keywords.isUTurn("make a left u-turn", beforeDirection: true))
        #expect(!Keywords.isUTurn("turn right on u turn lane", beforeDirection: true))
        #expect(Keywords.isMerge("flette inn på e6"))
    }

    @Test func drivingSideAtRegionEdges() {
        let places: [(name: String, lat: Double, lon: Double, left: Bool)] = [
            ("Imphal", 24.81, 93.94, true),
            ("Dibrugarh", 27.47, 94.91, true),
            ("Hong Kong", 22.32, 114.17, true),
            ("Macau", 22.20, 113.54, true),
            ("Kudat", 6.88, 116.84, true),
            ("Solwezi", -12.17, 26.39, true),
            ("Paramaribo", 5.85, -55.20, true),
            ("Putao", 27.33, 97.40, false),
            ("Shenzhen", 22.54, 114.06, false),
            ("Puerto Princesa", 9.74, 118.74, false),
            ("Lubumbashi", -11.66, 27.48, false),
            ("Saint-Laurent-du-Maroni", 5.50, -54.03, false),
        ]
        for place in places {
            let side = DrivingSide.at(CLLocationCoordinate2D(latitude: place.lat, longitude: place.lon))
            #expect(side.roundaboutClockwise == place.left, "\(place.name)")
        }
    }
}

/// The number in the dash's circle in a free ride (`freeRideCircle`).
@MainActor
struct FreeRideCircleTests {
    private func settings(_ circle: DashNavSettings.FreeRideCircle?, imperial: Bool = false) -> DashNavSettings {
        let suite = "FreeRideCircleTests-\(UUID().uuidString)"
        let s = DashNavSettings(defaults: UserDefaults(suiteName: suite)!)
        s.units = imperial ? .imperial : .metric
        if let circle { s.freeRideCircle = circle }
        UserDefaults().removePersistentDomain(forName: suite)
        return s
    }

    @Test func theOdometerIsTheDefault() throws {
        let c = try #require(settings(nil).freeRideCircleContent(ridden: 12_440, altitude: 300))
        #expect(c.glyph == 0x40 && c.text == "Ride distance" && c.value == 124 && c.unit == 0x10)   // 12.4 km
        let start = try #require(settings(nil).freeRideCircleContent(ridden: 0, altitude: nil))
        #expect(start.value == 0 && start.unit == 0x30)
    }

    /// Never in km: "1.2 km" would read as a distance.
    @Test func altitudeIsInWholeMetresOrFeet() throws {
        let m = try #require(settings(.altitude).freeRideCircleContent(ridden: 0, altitude: 3_978.6))
        #expect(m.glyph == 0x2B && m.text == "Altitude" && m.value == 3_980 && m.unit == 0x30)
        let ft = try #require(settings(.altitude, imperial: true).freeRideCircleContent(ridden: 0, altitude: 1_000))
        #expect(ft.value == 3_280 && ft.unit == 0x50)
        #expect(settings(.altitude).freeRideCircleContent(ridden: 0, altitude: -12)?.value == 0)
        #expect(settings(.altitude).freeRideCircleContent(ridden: 0, altitude: nil) == nil)
        for nonsense in [Double.nan, .infinity, 1e9] {   // must not trap
            _ = settings(.altitude).freeRideCircleContent(ridden: nonsense, altitude: nonsense)
            _ = settings(.odometer).freeRideCircleContent(ridden: nonsense, altitude: nil)
        }
    }

    @Test func offSendsNoCircle() {
        #expect(settings(.off).freeRideCircleContent(ridden: 5_000, altitude: 300) == nil)
    }

    @Test func theChoiceIsKept() throws {
        let suite = "FreeRideCircleTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        DashNavSettings(defaults: defaults).freeRideCircle = .altitude
        #expect(DashNavSettings(defaults: defaults).freeRideCircle == .altitude)
    }
}
