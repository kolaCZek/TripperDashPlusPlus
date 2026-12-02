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

    private static func list(version: Int, lines: [[Double]] = [[28.500, 77.2, 28.520, 77.2]]) -> Data {
        let json: [String: Any] = ["version": version, "country": "IN", "generated": "2026-12-02T00:00:00Z",
                                   "roads": [["name": "Test Expressway", "lines": lines]]]
        return try! JSONSerialization.data(withJSONObject: json)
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
        // …but coming back onto it later for ~550 m still counts.
        let rejoin = Self.route([(28.502, 77.2), (28.506, 77.2), (28.506, 77.21), (28.510, 77.21),
                                 (28.510, 77.2), (28.515, 77.2)])
        #expect(bans.bannedRun(on: rejoin, ignoringLeadingRun: true) == "Test Expressway")
        // A route that starts off the road is unaffected.
        let long = Self.route([(28.505, 77.19), (28.505, 77.2), (28.5095, 77.2), (28.5095, 77.21)])
        #expect(bans.bannedRun(on: long, ignoringLeadingRun: true) == "Test Expressway")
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
