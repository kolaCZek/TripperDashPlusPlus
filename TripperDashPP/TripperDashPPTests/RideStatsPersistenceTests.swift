//
//  RideStatsPersistenceTests.swift
//  TripperDashPPTests
//
//  Cross-launch persistence of the last ride summary. Verifies the
//  arrival→sleep→kill recovery path: a finished ride is written to disk at
//  teardown and rehydrated on the next launch (so the picker shows the last
//  ride's summary instead of a blank screen), while a genuinely new ride
//  still starts from zero rather than folding onto last session's totals.
//

import Testing
import Foundation
import CoreLocation
@testable import TripperDashPP

@MainActor
struct RideStatsPersistenceTests {

    /// The UserDefaults key the service persists under (kept in sync with
    /// `RideStatsService.storageKey`).
    private static let storageKey = "RideStats.lastRide.v1"

    /// A private-suite UserDefaults so tests never touch `.standard`.
    private func freshSuite() -> UserDefaults {
        UserDefaults(suiteName: "test.ridestats.persist.\(UUID().uuidString)")!
    }

    /// A finished-looking ride: two accepted fixes → non-nil `startedAt`
    /// and non-zero distance.
    private func sampleRide() -> RideStats {
        var s = RideStats()
        s = s.folding(Fix(CLLocation(
            coordinate: CLLocationCoordinate2D(latitude: 0, longitude: 0.000),
            altitude: 100, horizontalAccuracy: 5, verticalAccuracy: 5,
            course: 0, speed: 10, timestamp: Date(timeIntervalSince1970: 0))))
        s = s.folding(Fix(CLLocation(
            coordinate: CLLocationCoordinate2D(latitude: 0, longitude: 0.010),
            altitude: 100, horizontalAccuracy: 5, verticalAccuracy: 5,
            course: 0, speed: 10, timestamp: Date(timeIntervalSince1970: 30))))
        return s
    }

    /// Seed a suite with a persisted ride the way the service would.
    private func seed(_ ride: RideStats, into suite: UserDefaults) {
        suite.set(try! JSONEncoder().encode(ride), forKey: Self.storageKey)
    }

    @Test func restoresLastRideFromDiskOnLaunch() {
        let suite = freshSuite()
        let ride = sampleRide()
        seed(ride, into: suite)

        // A fresh service on the same suite rehydrates the summary so the
        // post-arrival panel (gated on `startedAt != nil`) shows immediately.
        let svc = RideStatsService(location: LocationService(), defaults: suite)
        #expect(svc.stats.startedAt != nil)
        #expect(abs(svc.stats.distanceMeters - ride.distanceMeters) < 1e-6)
        #expect(svc.state == .idle) // restored ride is reference-only, not running
    }

    @Test func newRideZeroesRestoredTotals() {
        let suite = freshSuite()
        seed(sampleRide(), into: suite)

        let svc = RideStatsService(location: LocationService(), defaults: suite)
        #expect(svc.stats.distanceMeters > 0) // restored

        // Starting a genuinely new ride must NOT fold onto last session's
        // totals — the restored summary is zeroed on begin().
        svc.begin()
        #expect(svc.stats.distanceMeters == 0)
        #expect(svc.stats.startedAt == nil)
    }

    @Test func resetClearsPersistedCopy() {
        let suite = freshSuite()
        seed(sampleRide(), into: suite)

        let svc = RideStatsService(location: LocationService(), defaults: suite)
        svc.reset()
        #expect(svc.stats.startedAt == nil)
        #expect(suite.data(forKey: Self.storageKey) == nil)

        // A subsequent launch sees nothing to restore.
        let svc2 = RideStatsService(location: LocationService(), defaults: suite)
        #expect(svc2.stats.startedAt == nil)
    }

    @Test func emptyRideIsNotPersisted() {
        // end() before any fix must not write a blank record.
        let suite = freshSuite()
        let svc = RideStatsService(location: LocationService(), defaults: suite)
        svc.end()
        #expect(suite.data(forKey: Self.storageKey) == nil)
    }

    @Test func acknowledgeSummaryClearsDiskSoItWontReappear() {
        // Closing the restored summary panel must drop the on-disk copy, so
        // a subsequent launch does NOT resurrect the already-seen summary.
        let suite = freshSuite()
        seed(sampleRide(), into: suite)

        let svc = RideStatsService(location: LocationService(), defaults: suite)
        #expect(svc.stats.startedAt != nil) // restored & panel-eligible
        svc.acknowledgeSummary()
        #expect(suite.data(forKey: Self.storageKey) == nil)

        // Next launch sees nothing to restore → no panel.
        let svc2 = RideStatsService(location: LocationService(), defaults: suite)
        #expect(svc2.stats.startedAt == nil)
    }
}

/// The dash link drops mid-ride: the trip goes on, and it is one ride. Plus
/// the location slot that keeps the fixes precise meanwhile.
@MainActor
struct LinkDropRideTests {

    /// Second `t` of a ride east at ~14 m/s.
    private func gpsFix(_ t: Int, speed: Double = 14, accuracy: Double = 5) -> CLLocation {
        CLLocation(
            coordinate: CLLocationCoordinate2D(latitude: 50, longitude: 14 + Double(t) * 0.0002),
            altitude: 100, horizontalAccuracy: accuracy, verticalAccuracy: 5,
            course: 90, speed: speed, timestamp: Date(timeIntervalSinceNow: Double(t) - 3600))
    }

    private func service(_ gps: LocationService) -> (RideStatsService, RideHistoryStore) {
        let history = RideHistoryStore(directory: FileManager.default.temporaryDirectory
            .appending(path: "linkdrop-\(UUID().uuidString)", directoryHint: .isDirectory))
        let suite = UserDefaults(suiteName: "test.linkdrop.\(UUID().uuidString)")!
        return (RideStatsService(location: gps, defaults: suite, history: history), history)
    }

    @Test func aLinkDropNeitherLosesNorDoublesTheRide() {
        let gps = LocationService()
        let (svc, history) = service(gps)
        let fixes: [CLLocation] = (0..<60).map { gpsFix($0) }
        var whole = RideStats()
        for f in fixes { whole = whole.folding(Fix(f)) }

        svc.begin()
        for (i, f) in fixes.enumerated() {
            if i == 20 { svc.linkDropped() }
            if i == 40 { svc.begin() }          // the stream is back
            gps.injectSimulated(f)
        }
        svc.end()
        gps.injectSimulated(gpsFix(60))         // after Stop: not the ride

        #expect(svc.stats == whole)
        #expect(svc.state == .paused)
        #expect(history.rides.count == 1)
    }

    @Test func aStopWithTheLinkDownEndsTheTrip() {
        let gps = LocationService()
        let (svc, history) = service(gps)
        svc.begin()
        for t in 0..<20 { gps.injectSimulated(gpsFix(t)) }
        svc.linkDropped(at: gpsFix(19).timestamp)
        gps.injectSimulated(gpsFix(20))
        svc.end()
        gps.injectSimulated(gpsFix(21))
        #expect(svc.stats.trackPoints.count == 21)
        #expect(history.rides.count == 1)
    }

    @Test func walkingOffWithTheBikeOffIsNotTheRide() {
        let gps = LocationService()
        let (svc, _) = service(gps)
        svc.begin()
        for t in 0..<20 { gps.injectSimulated(gpsFix(t)) }
        let ridden = svc.stats
        #expect(ridden.trackPoints.count == 20)

        svc.linkDropped()
        for t in 20..<200 { gps.injectSimulated(gpsFix(t, speed: 1.4)) }
        #expect(svc.stats == ridden)
        #expect(svc.state == .running)

        svc.begin()                             // bike and link back: every fix counts again
        gps.injectSimulated(gpsFix(200, speed: 1.4))
        #expect(svc.stats.trackPoints.count == 21)
    }

    @Test func aCarHomeFromTheParkedBikeIsNotTheRide() {
        let gps = LocationService()
        let (svc, _) = service(gps)
        svc.begin()
        for t in 0..<20 { gps.injectSimulated(gpsFix(t)) }
        svc.linkDropped(at: gpsFix(20).timestamp)
        gps.injectSimulated(gpsFix(500))        // on after a short stop: still the ride
        let ridden = svc.stats
        #expect(ridden.trackPoints.count == 21)

        for t in 1_200..<1_300 { gps.injectSimulated(gpsFix(t)) }   // 700 s later: something else
        #expect(svc.stats == ridden)

        svc.begin()                             // the dash is back
        gps.injectSimulated(gpsFix(1_300))
        #expect(svc.stats.trackPoints.count == 22)
    }

    @Test func parkedStaysParkedUntilTheDashIsBack() {
        var ride = RideWithoutDash(since: gpsFix(0).timestamp)
        let atOnce = ride.counts(Fix(gpsFix(10)))
        let slow = ride.counts(Fix(gpsFix(300, speed: 1.4)))
        let afterAStop = ride.counts(Fix(gpsFix(600)))
        let parked = ride.counts(Fix(gpsFix(1_300)))
        let nextSecond = ride.counts(Fix(gpsFix(1_301)))
        #expect(atOnce && !slow && afterAStop && !parked && !nextSecond)
    }

    @Test func aRidingFixIsFastAndAccurate() {
        #expect(Fix(gpsFix(0)).isRiding)
        #expect(!Fix(gpsFix(0, speed: 1.4)).isRiding)
        #expect(!Fix(gpsFix(0, speed: -1)).isRiding)
        #expect(!Fix(gpsFix(0, accuracy: 120)).isRiding)
        #expect(!Fix(gpsFix(0, accuracy: -1)).isRiding)
    }

    @Test func aSlotChangesItsModeInPlace() {
        let gps = LocationService()
        let ride = gps.start(mode: .wakelock)
        #expect(gps.currentMode == .wakelock)
        gps.setMode(.mapping, token: ride)
        #expect(gps.currentMode == .mapping)
        gps.setMode(.wakelock, token: ride)
        #expect(gps.currentMode == .wakelock)
        gps.stop(token: ride)
        gps.setMode(.mapping, token: ride)      // a released slot stays released
        #expect(gps.currentMode == .wakelock)
    }
}
