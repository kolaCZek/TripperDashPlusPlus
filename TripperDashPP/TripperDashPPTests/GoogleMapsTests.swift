//
//  GoogleMapsTests.swift
//  TripperDashPPTests
//
//  2.0.0 Google Maps provider (#316).
//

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
}
