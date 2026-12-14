//
//  LinkErrorMappingTests.swift
//  TripperDashPPTests
//
//  Bike-link error classification: which heartbeat send errnos are a
//  transient hiccup (not a link drop), and how NEHotspotConfiguration apply
//  errors map to rider-readable join outcomes. Also the RTP stream's
//  per-window stats line (`StreamStats`, issue #304).
//

import Testing
import Foundation
import NetworkExtension
@testable import TripperDashPP

@MainActor
struct LinkErrorMappingTests {

    private func sendError(_ code: Int32) -> NSError {
        NSError(domain: "DashSocket", code: Int(code))
    }

    @Test func fullSendBufferIsTransient() {
        #expect(HeartbeatLoop.isTransientSendError(sendError(ENOBUFS)))
        #expect(HeartbeatLoop.isTransientSendError(sendError(EAGAIN)))
        #expect(HeartbeatLoop.isTransientSendError(sendError(EWOULDBLOCK)))
    }

    @Test func realSendFailuresAreNotTransient() {
        #expect(!HeartbeatLoop.isTransientSendError(sendError(ENETUNREACH)))
        #expect(!HeartbeatLoop.isTransientSendError(sendError(EHOSTUNREACH)))
        #expect(!HeartbeatLoop.isTransientSendError(NSError(domain: "DashSocket", code: -4)))
        // Same number, different domain: not a sendto errno.
        #expect(!HeartbeatLoop.isTransientSendError(NSError(domain: "Other", code: Int(ENOBUFS))))
    }

    @Test func noRouteToTheDashWaitsForTheSilenceCheck() {
        // A Wi-Fi blip: the 10 s RX-silence check decides, not one sendto.
        for code in [EHOSTDOWN, EHOSTUNREACH, ENETUNREACH, ENETDOWN, EADDRNOTAVAIL] {
            #expect(HeartbeatLoop.isUnreachableSendError(sendError(code)))
        }
        #expect(!HeartbeatLoop.isUnreachableSendError(sendError(EBADF)))
        #expect(!HeartbeatLoop.isUnreachableSendError(NSError(domain: "Other", code: Int(EHOSTDOWN))))
    }

    @Test func silenceCountsOnlyAfterHeartbeatsWentOut() {
        // A phone-side stall (nothing sent) is not a silent dash.
        #expect(!HeartbeatLoop.isDashSilent(silence: 30, sentTicksWithoutRx: 0))
        #expect(!HeartbeatLoop.isDashSilent(silence: 30, sentTicksWithoutRx: 4))
        #expect(HeartbeatLoop.isDashSilent(silence: 30, sentTicksWithoutRx: 5))
        // Enough sends, but not silent for long enough yet.
        #expect(!HeartbeatLoop.isDashSilent(silence: K1G.rxSilenceTimeout, sentTicksWithoutRx: 12))
    }

    private func joinError(_ code: NEHotspotConfigurationError) -> NSError {
        NSError(domain: NEHotspotConfigurationErrorDomain, code: code.rawValue)
    }

    @Test func alreadyAssociatedIsSuccess() {
        #expect(WiFiJoiner.outcome(forApplyError: joinError(.alreadyAssociated)) == .alreadyJoined)
    }

    @Test func pendingKeepsWaiting() {
        #expect(WiFiJoiner.outcome(forApplyError: joinError(.pending)) == nil)
    }

    @Test func knownCodesGetReadableText() {
        #expect(WiFiJoiner.outcome(forApplyError: joinError(.userDenied)) == .failed("the join was declined"))
        #expect(WiFiJoiner.outcome(forApplyError: joinError(.invalidSSID)) == .failed("the Wi-Fi name looks wrong"))
    }

    @Test func foreignDomainErrorIsLowercase() {
        #expect(WiFiJoiner.outcome(forApplyError: NSError(domain: "Other", code: 42)) == .failed("error 42"))
    }

    @Test func unknownCodeKeepsTheNumber() {
        #expect(WiFiJoiner.outcome(forApplyError: joinError(.internal)) == .failed("error \(NEHotspotConfigurationError.internal.rawValue)"))
    }
}

struct StreamStatsTests {
    @Test func aWindowSumsFramesAndKeepsTheMaxima() {
        var s = StreamStats()
        s.addFrame(bytes: 30_000, packets: 26, isIDR: true, encodeMs: 9)
        s.addFrame(bytes: 10_000, packets: 9, isIDR: false, encodeMs: 3)
        s.addFrame(bytes: 41_000, packets: 35, isIDR: false, encodeMs: 6)   // bigger than the IDR
        s.queueMsMax = 4
        #expect(s.line == "3 frames (1 IDR), bytes avg 27000 max 41000 IDR max 30000, "
                + "packets max 35, encode avg 6 max 9 ms, queue max 4 ms")
    }

    @Test func anEmptyWindowDoesNotDivideByZero() {
        #expect(StreamStats().line.hasPrefix("0 frames (0 IDR), bytes avg 0 max 0"))
    }
}
