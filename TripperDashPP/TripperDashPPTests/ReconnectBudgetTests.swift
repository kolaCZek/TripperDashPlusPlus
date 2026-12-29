//
//  ReconnectBudgetTests.swift
//  TripperDashPPTests
//
//  `BikeLink.dropEpisodeDeadline` decides whether a link drop starts a fresh
//  reconnect budget or carries the running one over. A dash that handshakes
//  and then goes quiet used to reset the budget on every connect → drop
//  cycle and reconnect forever; these tests pin the carry-over.
//  Below: `EncoderRecovery`, the video encoder's own retry rule.
//

import Testing
import Foundation
@testable import TripperDashPP

struct ReconnectBudgetTests {

    private let now = Date(timeIntervalSinceReferenceDate: 1_000_000)

    @Test func shortLivedLinkKeepsTheRunningDeadline() {
        let carried = now.addingTimeInterval(600)
        let deadline = BikeLink.dropEpisodeDeadline(
            now: now,
            connectedAt: now.addingTimeInterval(-10),
            carriedDeadline: carried)
        #expect(deadline == carried)
    }

    @Test func stableLinkStartsAFreshBudget() {
        let deadline = BikeLink.dropEpisodeDeadline(
            now: now,
            connectedAt: now.addingTimeInterval(-(K1G.stableLinkDuration + 1)),
            carriedDeadline: now.addingTimeInterval(600))
        #expect(deadline == now.addingTimeInterval(K1G.reconnectMaxDuration))
    }

    @Test func firstDropStartsAFreshBudget() {
        let deadline = BikeLink.dropEpisodeDeadline(
            now: now,
            connectedAt: now.addingTimeInterval(-10),
            carriedDeadline: nil)
        #expect(deadline == now.addingTimeInterval(K1G.reconnectMaxDuration))
    }

    // Mid-ride the bar showed Stop only, whatever the link did, so getting
    // the dash back by hand meant ending the ride (TestFlight, 1.1.0).
    @MainActor @Test func rideBarOffersConnectWhileTheLinkIsDown() {
        #expect(MapPickerView.offersConnectMidRide(.idle))
        #expect(MapPickerView.offersConnectMidRide(.error("Reconnect timed out")))
        #expect(MapPickerView.offersConnectMidRide(.reconnecting))
        #expect(!MapPickerView.offersConnectMidRide(.connecting))
        #expect(!MapPickerView.offersConnectMidRide(.handshaking))
        #expect(!MapPickerView.offersConnectMidRide(.connected))
    }
}

struct EncoderRecoveryTests {

    @Test func noSessionIsRetriedEveryFrameThenOncePerSecond() {
        var r = EncoderRecovery(wanted: true)
        var tries: [Double] = []
        for k in 0..<20 {   // 5 s at 4 fps, iOS refuses every session
            let now = 100 + Double(k) / 4
            if r.shouldRebuild(hasSession: false, sessionDied: false, fps: 4, now: now) { tries.append(now) }
        }
        #expect(tries == [100, 100.25, 100.5, 100.75, 101, 101.25, 101.5, 101.75, 102.75, 103.75, 104.75])
    }

    @Test func aSecondDeadSessionIsReplacedOnTheNextFrame() {
        var r = EncoderRecovery(wanted: true)
        let first = r.shouldRebuild(hasSession: true, sessionDied: true, fps: 4, now: 100)
        let sameFrame = r.shouldRebuild(hasSession: false, sessionDied: false, fps: 4, now: 100.01)
        let nextFrame = r.shouldRebuild(hasSession: false, sessionDied: false, fps: 4, now: 100.25)
        #expect(first && !sameFrame && nextFrame)
        // A picture starts the eager time anew.
        _ = r.frameEncoded()
        let later = r.shouldRebuild(hasSession: true, sessionDied: true, fps: 4, now: 500)
        let afterLater = r.shouldRebuild(hasSession: true, sessionDied: true, fps: 4, now: 500.25)
        #expect(later && afterLater)
    }

    @Test func aStoppedStreamNeverRebuilds() {
        var r = EncoderRecovery(wanted: false)
        let rebuild = r.shouldRebuild(hasSession: false, sessionDied: true, fps: 4, now: 100)
        #expect(!rebuild)
    }

    @Test func aSecondOfFailedFramesOrADeadSessionRebuilds() {
        var r = EncoderRecovery(wanted: true)
        for _ in 0..<3 { _ = r.frameFailed() }
        let early = r.shouldRebuild(hasSession: true, sessionDied: false, fps: 4, now: 100)
        #expect(!early)
        #expect(r.failures == 3)
        _ = r.frameFailed()
        let due = r.shouldRebuild(hasSession: true, sessionDied: false, fps: 4, now: 100.25)
        #expect(due)
        // The new session gets a second of its own frames before the next one.
        _ = r.frameFailed()
        let again = r.shouldRebuild(hasSession: true, sessionDied: false, fps: 4, now: 101.5)
        #expect(!again)

        var died = EncoderRecovery(wanted: true)
        let atOnce = died.shouldRebuild(hasSession: true, sessionDied: true, fps: 4, now: 100)
        #expect(atOnce)
    }

    @Test func aGoodFrameEndsTheRun() {
        var r = EncoderRecovery(wanted: true)
        for _ in 0..<4 { _ = r.frameFailed() }
        let lost = r.frameEncoded()
        #expect(lost == 4)
        #expect(r.failures == 0)
        let rebuild = r.shouldRebuild(hasSession: true, sessionDied: false, fps: 4, now: 100)
        #expect(!rebuild)
    }
}
