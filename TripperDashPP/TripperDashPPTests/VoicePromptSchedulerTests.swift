//
//  VoicePromptSchedulerTests.swift
//  TripperDashPPTests
//
//  Tests the "when to speak" decision logic: each tier fires at most once
//  per maneuver, tiers reset when the maneuver identity changes, and a
//  reroute that inflates distance doesn't re-fire a tier. Pure value type,
//  runs headless.
//

import Testing
import Foundation
@testable import TripperDashPP

struct ReroutePromptsTests {

    /// One tick with a voice that is free or busy; what was spoken, nil = nothing.
    private func tick(_ p: inout ReroutePrompts, asking: Bool = false, off: Bool = false,
                      wrongWay: Bool = false, busy: Bool = false) -> ReroutePrompts.Say? {
        let say = p.due(recalculating: asking, offRoute: off, wrongWay: wrongWay)
        guard say == .recalculating || say == .uTurn, !busy else { return nil }
        p.spoken(say)
        return say
    }

    @Test func failingReroutesAreAnnouncedOnce() {
        var p = ReroutePrompts()
        var said = 0
        for _ in 1...5 {                       // five failed attempts, off the route throughout
            for _ in 1...3 { if tick(&p, asking: true, off: true) != nil { said += 1 } }
            for _ in 1...12 { if tick(&p, off: true) != nil { said += 1 } }
        }
        #expect(said == 1)
        // The old route's turns stay silent between two attempts.
        let between = p.due(recalculating: false, offRoute: true, wrongWay: false)
        #expect(between == .quiet)
    }

    @Test func aNewEpisodeIsAnnouncedAgain() {
        var p = ReroutePrompts()
        let first = tick(&p, asking: true, off: true)
        let onRoute = p.due(recalculating: false, offRoute: false, wrongWay: false)
        let second = tick(&p, asking: true, off: true)
        #expect(first == .recalculating)
        #expect(onRoute == .turns)
        #expect(second == .recalculating)
    }

    @Test func aNewRouteEndsTheEpisodeBeforeATickIsOnIt() {
        var p = ReroutePrompts()
        let old = NSObject(), new = NSObject()
        _ = p.due(recalculating: false, offRoute: false, wrongWay: false, route: old)   // riding on it first
        _ = p.due(recalculating: true, offRoute: true, wrongWay: false, route: old)
        p.spoken(.recalculating)
        let between = p.due(recalculating: false, offRoute: true, wrongWay: false, route: old)
        let rerouted = p.due(recalculating: false, offRoute: true, wrongWay: false, route: new)
        #expect(between == .quiet)
        #expect(rerouted == .turns)
    }

    @Test func aRouteThatChangesDuringARequestIsNotAnnouncedAgain() {
        var p = ReroutePrompts()
        let old = NSObject(), new = NSObject()
        _ = p.due(recalculating: false, offRoute: false, wrongWay: false, route: old)   // riding on it first
        _ = p.due(recalculating: true, offRoute: true, wrongWay: false, route: old)
        p.spoken(.recalculating)
        let still = p.due(recalculating: true, offRoute: true, wrongWay: false, route: new)
        #expect(still == .quiet)
    }

    @Test func oneTheBusyVoiceDroppedIsSaidLater() {
        var p = ReroutePrompts()
        let dropped = tick(&p, asking: true, off: true, busy: true)
        let retried = tick(&p, asking: true, off: true)
        let again = tick(&p, asking: true, off: true)
        #expect(dropped == nil)
        #expect(retried == .recalculating)
        #expect(again == nil)
    }

    @Test func theUTurnIsSpokenAfterAnAnnouncedEpisodeAndOnce() {
        var p = ReroutePrompts()
        _ = tick(&p, asking: true, off: true)
        let dropped = tick(&p, off: true, wrongWay: true, busy: true)
        #expect(dropped == nil)
        let uTurn = tick(&p, off: true, wrongWay: true)
        let retry = tick(&p, asking: true, wrongWay: true)
        let still = tick(&p, wrongWay: true)
        #expect(uTurn == .uTurn)
        #expect(retry == nil)
        #expect(still == nil)
        _ = tick(&p)                           // along the line again
        let next = tick(&p, wrongWay: true)
        #expect(next == .uTurn)
    }
}

struct VoicePromptSchedulerTests {

    @Test func firesFarNearNowOnceEachClosingIn() {
        var s = VoicePromptScheduler()
        let tok = 42
        // Approaching from 1500 m → far window (~1 km).
        #expect(s.onTick(token: tok, distanceMeters: 1500) == nil)
        #expect(s.onTick(token: tok, distanceMeters: 1000) == .far)
        // Still in far window next tick → no repeat.
        #expect(s.onTick(token: tok, distanceMeters: 900) == nil)
        // Near window (~300 m).
        #expect(s.onTick(token: tok, distanceMeters: 300) == .near)
        #expect(s.onTick(token: tok, distanceMeters: 250) == nil)
        // At the turn.
        #expect(s.onTick(token: tok, distanceMeters: 30) == .now)
        #expect(s.onTick(token: tok, distanceMeters: 10) == nil)
    }

    @Test func newManeuverResetsFiredTiers() {
        var s = VoicePromptScheduler()
        #expect(s.onTick(token: 1, distanceMeters: 300) == .near)
        #expect(s.onTick(token: 1, distanceMeters: 30) == .now)
        // Advance to a new maneuver → tiers available again.
        #expect(s.onTick(token: 2, distanceMeters: 300) == .near)
    }

    @Test func startingInsideNearSuppressesLateFar() {
        var s = VoicePromptScheduler()
        // Nav starts with the maneuver already 300 m away — we should get
        // near, and NOT later blurt a far cue if distance briefly rises.
        #expect(s.onTick(token: 7, distanceMeters: 300) == .near)
        // A reroute inflates distance back to 1000 m — not closing, and far
        // was suppressed, so silence.
        #expect(s.onTick(token: 7, distanceMeters: 1000) == nil)
    }

    @Test func onlyFiresWhileClosing() {
        var s = VoicePromptScheduler()
        // First reading establishes lastDistance; a rising distance (moving
        // away, e.g. wrong turn before reroute) must not fire.
        #expect(s.onTick(token: 3, distanceMeters: 250) == .near)
        #expect(s.onTick(token: 3, distanceMeters: 400) == nil)
    }

    @Test func resetClearsEverything() {
        var s = VoicePromptScheduler()
        #expect(s.onTick(token: 5, distanceMeters: 300) == .near)
        s.reset()
        // After reset the same token+distance is treated as fresh.
        #expect(s.onTick(token: 5, distanceMeters: 300) == .near)
    }

    @Test func fewerPromptsSkipsFarKeepsNearAndNow() {
        var s = VoicePromptScheduler()
        #expect(s.onTick(token: 4, distanceMeters: 1500, skipFar: true) == nil)
        #expect(s.onTick(token: 4, distanceMeters: 1000, skipFar: true) == nil)
        #expect(s.onTick(token: 4, distanceMeters: 900, skipFar: true) == nil)
        #expect(s.onTick(token: 4, distanceMeters: 300, skipFar: true) == .near)
        #expect(s.onTick(token: 4, distanceMeters: 30, skipFar: true) == .now)
    }

    /// A blob saved before the toggle existed decodes with it OFF.
    @MainActor @Test func fewerPromptsDecodesOffFromOlderSettings() throws {
        let key = "dashNavSettings.v11"
        let saved = UserDefaults.standard.data(forKey: key)
        defer {
            if let saved { UserDefaults.standard.set(saved, forKey: key) }
            else { UserDefaults.standard.removeObject(forKey: key) }
        }
        let a = DashNavSettings()
        a.voiceFewerPrompts = true                 // persists
        #expect(DashNavSettings().voiceFewerPrompts)
        let raw = try #require(UserDefaults.standard.data(forKey: key))
        var blob = try #require(try JSONSerialization.jsonObject(with: raw) as? [String: Any])
        blob["voiceFewerPrompts"] = nil
        UserDefaults.standard.set(try JSONSerialization.data(withJSONObject: blob), forKey: key)
        #expect(DashNavSettings().voiceFewerPrompts == false)
    }

    @Test func ignoresNonFiniteAndNegative() {
        var s = VoicePromptScheduler()
        #expect(s.onTick(token: 9, distanceMeters: .infinity) == nil)
        #expect(s.onTick(token: 9, distanceMeters: -1) == nil)
    }

    @Test func chainsNearAndNowOnlyUpToTheThreshold() {
        var s = VoicePromptScheduler()
        let below = s.chains(.near, nextToken: 2, gap: VoicePromptScheduler.chainMeters - 0.1)
        let above = s.chains(.now, nextToken: 2, gap: VoicePromptScheduler.chainMeters + 0.1)
        let far = s.chains(.far, nextToken: 2, gap: 50)
        let exact = s.chains(.near, nextToken: 2, gap: VoicePromptScheduler.chainMeters)
        #expect(below)
        #expect(!above)
        #expect(!far)
        #expect(exact)
    }

    @Test func chainedManeuverSkipsItsNearButKeepsNow() {
        var s = VoicePromptScheduler()
        #expect(s.onTick(token: 1, distanceMeters: 300) == .near)
        let chained = s.chains(.near, nextToken: 2, gap: 120)
        #expect(chained)
        #expect(s.onTick(token: 1, distanceMeters: 30) == .now)
        // Past maneuver 1: maneuver 2 is 110 m away — already announced.
        #expect(s.onTick(token: 2, distanceMeters: 110) == nil)
        #expect(s.onTick(token: 2, distanceMeters: 30) == .now)
        // A different maneuver (e.g. after a reroute) keeps its near prompt.
        #expect(s.onTick(token: 3, distanceMeters: 300) == .near)
    }

    @Test func aDroppedPromptIsAskedForAgain() {
        var s = VoicePromptScheduler()
        let prompts: [(VoicePromptTier, Double)] = [(.far, 1000), (.near, 300), (.now, 30)]
        for (tier, meters) in prompts {
            let first = s.onTick(token: 1, distanceMeters: meters)
            s.notSpoken(tier)   // the voice was busy
            let second = s.onTick(token: 1, distanceMeters: meters - 10)
            let third = s.onTick(token: 1, distanceMeters: meters - 20)
            #expect(first == tier)
            #expect(second == tier)
            #expect(third == nil)
        }
    }

    @Test func aDroppedChainIsForgottenButASpokenOneIsKept() {
        // Dropped near "…, then …": the next maneuver keeps its near prompt.
        var s = VoicePromptScheduler()
        _ = s.onTick(token: 1, distanceMeters: 300)
        _ = s.chains(.near, nextToken: 2, gap: 120)
        s.notSpoken(.near)
        let unnamed = s.onTick(token: 2, distanceMeters: 110)
        #expect(unnamed == .near)
        // Spoken near, dropped now: the next maneuver was named already.
        var t = VoicePromptScheduler()
        _ = t.onTick(token: 1, distanceMeters: 300)
        _ = t.chains(.near, nextToken: 2, gap: 120)
        _ = t.onTick(token: 1, distanceMeters: 30)
        _ = t.chains(.now, nextToken: 2, gap: 120)
        t.notSpoken(.now)
        let named = t.onTick(token: 2, distanceMeters: 110)
        #expect(named == nil)
    }

    @Test func aDroppedNearPromptIsNotRetriedCloseToTheTurn() {
        var s = VoicePromptScheduler()
        _ = s.onTick(token: 1, distanceMeters: 130)
        s.notSpoken(.near)
        let close = s.onTick(token: 1, distanceMeters: 100)
        let now = s.onTick(token: 1, distanceMeters: 30)
        #expect(close == nil)
        #expect(now == .now)
        // A first near prompt that close is spoken, on the next maneuver too.
        let next = s.onTick(token: 2, distanceMeters: 100)
        #expect(next == .near)
    }

    @Test func chainedTokenIsSingleUse() {
        var s = VoicePromptScheduler()
        #expect(s.onTick(token: 1, distanceMeters: 300) == .near)
        let chained = s.chains(.near, nextToken: 2, gap: 120)
        #expect(chained)
        #expect(s.onTick(token: 2, distanceMeters: 110) == nil)  // announced already
        #expect(s.onTick(token: 5, distanceMeters: 500) == nil)
        // Back at the same node later (loop / out-and-back): announces itself.
        #expect(s.onTick(token: 2, distanceMeters: 300) == .near)
    }
}
