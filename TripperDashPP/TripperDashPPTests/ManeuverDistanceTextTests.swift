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

/// Dash zoom presses: one log line a second at most, no press uncounted.
struct LogThrottleTests {
    @Test func oneLinePerIntervalWithTheCount() {
        var throttle = LogThrottle(interval: 1)
        let start = Date(timeIntervalSinceReferenceDate: 0)
        let first = throttle.hit(at: start)
        let second = throttle.hit(at: start.addingTimeInterval(0.25))
        let third = throttle.hit(at: start.addingTimeInterval(0.5))
        let fourth = throttle.hit(at: start.addingTimeInterval(1))
        let fifth = throttle.hit(at: start.addingTimeInterval(1.25))
        let left = throttle.flush()
        let none = throttle.flush()
        #expect(first == 1)
        #expect(second == nil)
        #expect(third == nil)
        #expect(fourth == 3)
        #expect(fifth == nil)
        #expect(left == 1)
        #expect(none == 0)
    }
}
