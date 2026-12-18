//
//  MotorcycleBansTests.swift
//  TripperDashPPTests
//
//  The route-vs-closed-road matcher and the list loader (issue #239).
//  Fixture: one closed road due north at lon 77.2 near Delhi (28.5°N),
//  0.001° lat ≈ 111 m, 0.001° lon ≈ 98 m.
//

import CoreLocation
import Foundation
import Testing
@testable import TripperDashPP

struct MotorcycleBansTests {

    private static func list(version: Int, lines: [[Double]] = [[28.500, 77.2, 28.520, 77.2]],
                             keepAlongside: Bool = false) -> Data {
        var road: [String: Any] = ["name": "Test Expressway", "lines": lines]
        if keepAlongside { road["keep_alongside"] = true }
        let json: [String: Any] = ["version": version, "country": "IN", "generated": "2026-12-02T00:00:00Z",
                                   "roads": [road]]
        return try! JSONSerialization.data(withJSONObject: json)
    }

    @Test func detourIsFoundByRoadName() throws {
        let json: [String: Any] = [
            "version": 1, "country": "IN", "generated": "2026-12-02T00:00:00Z",
            "roads": [["name": "Test Expressway", "lines": [[28.500, 77.2, 28.520, 77.2]],
                       "detour": ["name": "Old bridge", "lat": 28.51, "lon": 77.2005]],
                      ["name": "Other", "lines": [[28.600, 77.2, 28.620, 77.2]]]]]
        let bans = try MotorcycleBans(json: JSONSerialization.data(withJSONObject: json))
        #expect(bans.detour(for: "Test Expressway")?.name == "Old bridge")
        #expect(bans.detour(for: "Test Expressway")?.coordinate.longitude == 77.2005)
        #expect(bans.detour(for: "Other") == nil)
        #expect(bans.detour(for: "Unknown") == nil)
        // A list without detours (every list before this one) still loads.
        #expect(try MotorcycleBans(json: Self.list(version: 1)).detour(for: "Test Expressway") == nil)
    }

    private static func route(_ pts: [(Double, Double)]) -> [CLLocationCoordinate2D] {
        pts.map { CLLocationCoordinate2D(latitude: $0.0, longitude: $0.1) }
    }

    private let bans = try! MotorcycleBans(json: Self.list(version: 1))

    // MARK: - Matcher

    @Test func routeAlongTheClosedRoadMatches() {
        let r = Self.route([(28.502, 77.20001), (28.515, 77.20001)])
        #expect(bans.bannedRun(on: r) == "Test Expressway")
        // Either direction.
        #expect(bans.bannedRun(on: r.reversed()) == "Test Expressway")
    }

    @Test func perpendicularCrossingDoesNotMatch() {
        // A bridge over / underpass below the closed road.
        let r = Self.route([(28.510, 77.19), (28.510, 77.21)])
        #expect(bans.bannedRun(on: r) == nil)
    }

    @Test func parallelFrontageRoad35mAwayDoesNotMatch() {
        let lon = 77.2 + 35 / (111_320 * cos(28.51 * .pi / 180))
        let r = Self.route([(28.502, lon), (28.518, lon)])
        #expect(bans.bannedRun(on: r) == nil)
    }

    @Test func sharingLessThan300mDoesNotMatch() {
        // In from the west, ~200 m north on the closed road, out east.
        let r = Self.route([(28.505, 77.19), (28.505, 77.2), (28.5068, 77.2), (28.5068, 77.21)])
        #expect(bans.bannedRun(on: r) == nil)
        // The same shape sharing ~500 m does.
        let long = Self.route([(28.505, 77.19), (28.505, 77.2), (28.5095, 77.2), (28.5095, 77.21)])
        #expect(bans.bannedRun(on: long) == "Test Expressway")
    }

    @Test func rerouteFromTheClosedRoadIgnoresOnlyTheLeadingRun() {
        // The rider is ON the closed road: ~450 m north on it, then off east.
        let leave = Self.route([(28.502, 77.2), (28.506, 77.2), (28.506, 77.21)])
        #expect(bans.bannedRun(on: leave) == "Test Expressway")
        #expect(bans.bannedRun(on: leave, ignoringLeadingRun: true) == nil)
        // Coming back onto the SAME road after a detour is still the road the
        // rider started on (accepted: no next-exit data).
        let rejoin = Self.route([(28.502, 77.2), (28.506, 77.2), (28.506, 77.21), (28.510, 77.21),
                                 (28.510, 77.2), (28.515, 77.2)])
        #expect(bans.bannedRun(on: rejoin, ignoringLeadingRun: true) == nil)
        // A route that starts off the road is unaffected.
        let long = Self.route([(28.505, 77.19), (28.505, 77.2), (28.5095, 77.2), (28.5095, 77.21)])
        #expect(bans.bannedRun(on: long, ignoringLeadingRun: true) == "Test Expressway")
    }

    @Test func leadingRunSurvivesATollPlazaGapAndAStartBesideTheLine() {
        let lon30 = 77.2 + 30 / (111_320 * cos(28.503 * .pi / 180))
        let lon40 = 77.2 + 40 / (111_320 * cos(28.501 * .pi / 180))
        // On the road, lanes fan out 30 m for ~60 m (toll plaza), back on it
        // for ~470 m, then off at the exit.
        let plaza = Self.route([(28.502, 77.2), (28.503, 77.2), (28.5031, lon30), (28.5032, lon30),
                                (28.5033, 77.2), (28.5075, 77.2), (28.5075, 77.21)])
        #expect(bans.bannedRun(on: plaza) == "Test Expressway")
        #expect(bans.bannedRun(on: plaza, ignoringLeadingRun: true) == nil)
        // Starting 40 m beside the line (an on-ramp foot) and joining it: no
        // skip, the route must START on the closed road.
        let beside = Self.route([(28.5016, lon40), (28.502, 77.2), (28.5075, 77.2), (28.5075, 77.21)])
        #expect(bans.bannedRun(on: beside, ignoringLeadingRun: true) == "Test Expressway")
    }

    private static func roads(_ roads: [String: [[Double]]]) throws -> MotorcycleBans {
        let json: [String: Any] = ["version": 1, "roads": roads.map { ["name": $0.key, "lines": $0.value] as [String: Any] }]
        return try MotorcycleBans(json: JSONSerialization.data(withJSONObject: json))
    }

    @Test func leadingRunSpansCutGapsOnTheSameRoadButNotOntoAnother() throws {
        let straight = Self.route([(28.501, 77.2), (28.515, 77.2)])
        // Road A with a ~500 m gap (a 2-D ambiguity cut): still the road the
        // rider started on.
        let a = try Self.roads(["A": [[28.500, 77.2, 28.505, 77.2], [28.5095, 77.2, 28.520, 77.2]]])
        #expect(a.bannedRun(on: straight) == "A")
        #expect(a.bannedRun(on: straight, ignoringLeadingRun: true) == nil)
        // Road A, a ~150 m gap, then road B for ~960 m: B counts.
        let ab = try Self.roads(["A": [[28.500, 77.2, 28.505, 77.2]], "B": [[28.50635, 77.2, 28.520, 77.2]]])
        #expect(ab.bannedRun(on: straight, ignoringLeadingRun: true) == "B")
        // A ~55 m hop onto B (an interchange) is still the leading run.
        let hop = try Self.roads(["A": [[28.500, 77.2, 28.505, 77.2]], "B": [[28.5055, 77.2, 28.520, 77.2]]])
        #expect(hop.bannedRun(on: straight, ignoringLeadingRun: true) == nil)
    }

    @Test func leadingRunFollowsConnectedRoadsButNotTheSharedUnnamedName() throws {
        let straight = Self.route([(28.5005, 77.2), (28.515, 77.2)])
        let u = MotorcycleBans.unnamedRoad
        // Starts on a nameless ramp, ~500 m on local roads, then another
        // nameless ramp onto ORR: not the rider's road, ORR counts.
        let far = try Self.roads([u: [[28.500, 77.2, 28.5015, 77.2], [28.5065, 77.2, 28.5075, 77.2]],
                                  "ORR": [[28.5076, 77.2, 28.520, 77.2]]])
        #expect(far.bannedRun(on: straight, ignoringLeadingRun: true) == "ORR")
        // On the entry ramp, a short hop onto ORR, a ~500 m cut in ORR: still
        // the rider's road, so the reroute to the next exit passes.
        let ramp = try Self.roads([u: [[28.500, 77.2, 28.502, 77.2]],
                                   "ORR": [[28.5025, 77.2, 28.505, 77.2], [28.5095, 77.2, 28.520, 77.2]]])
        #expect(ramp.bannedRun(on: straight, ignoringLeadingRun: true) == nil)
    }

    @Test func keepAlongsideLineIsNeverALeadingRun() throws {
        // The rider may be on its legal service road: the expressway counts.
        let kept = try MotorcycleBans(json: Self.list(version: 1, keepAlongside: true))
        let leave = Self.route([(28.502, 77.2), (28.506, 77.2), (28.506, 77.21)])
        #expect(kept.bannedRun(on: leave, ignoringLeadingRun: true) == "Test Expressway")
    }

    // MARK: - Loader

    @Test func newerVersionWins() {
        let best = MotorcycleBans.newest(of: [Self.list(version: 2026120210), Self.list(version: 2026120312),
                                              Self.list(version: 2026110100)])
        #expect(best?.version == 2026120312)
    }

    @Test func invalidFileIsIgnored() {
        let garbage = Data("<html>502 Bad Gateway</html>".utf8)
        let noRoads = try! JSONSerialization.data(withJSONObject: ["version": 2099010100, "roads": [Any]()])
        let badLine = Self.list(version: 2099010100, lines: [[28.5, 77.2, 28.6]])
        #expect(MotorcycleBans.newest(of: [garbage, noRoads, badLine, Self.list(version: 5)])?.version == 5)
        #expect(MotorcycleBans.newest(of: [garbage]) == nil)
    }

    @Test func bundledListLoads() throws {
        let url = try #require(Bundle.main.url(forResource: "motorcycle-bans-in", withExtension: "json"))
        let bans = try MotorcycleBans(json: Data(contentsOf: url))
        #expect(bans.version > 2026000000)
    }
}
