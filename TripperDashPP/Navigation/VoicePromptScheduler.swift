//
//  VoicePromptScheduler.swift
//  TripperDashPP
//
//  feat/voice-nav — decides WHEN to fire each spoken maneuver prompt.
//
//  Pure decision logic, isolated from both the synthesizer (`VoiceNavigator`)
//  and the phrase templates (`VoicePhrase`) so it's unit-testable on Linux
//  with no AVFoundation and mirror-able in Python (same discipline as the
//  wire-encoding helpers).
//
//  ── The problem it solves ─────────────────────────────────────────────
//
//  `ActiveNavLoop` ticks at 1 Hz with the current maneuver + distance. If we
//  naively spoke every tick we'd get a machine-gun of "turn right… turn
//  right… turn right". Instead we announce a maneuver at up to THREE
//  distance tiers as the rider closes in — far (~1 km), near (~300 m), now
//  (at the turn) — and each tier is spoken AT MOST ONCE per maneuver: one the
//  busy voice dropped (`notSpoken`) is asked for again on the next tick.
//
//  Maneuver identity is tracked by a caller-supplied token (a hash of the
//  arriving step's end node). When the token changes the rider has
//  advanced to a new maneuver, so the fired-tier set resets.
//
//  ── Tier thresholds ──────────────────────────────────────────────────
//
//  Far tier only makes sense at speed (a 1 km callout in town is absurd),
//  so it's gated on a minimum approach distance AND only fires if the rider
//  actually entered the window from above (we don't blurt "in 1 km" for a
//  maneuver that was already 200 m away when nav started). Near + now always
//  apply. All thresholds are plain constants here; if they ever need to be
//  user-tunable they move to DashNavSettings.
//

import Foundation

/// Currently unused: `VoicePromptScheduler.onTick` returns the
/// `VoicePromptTier?` directly.
struct VoicePromptDecision: Equatable {
    var tier: VoicePromptTier
}

/// The two critical prompts about the route itself, "recalculating" and the
/// wrong-way U-turn: each once per episode, however long it lasts. One the
/// busy voice dropped is not `spoken`, so the next tick asks for it again.
struct ReroutePrompts {
    /// `.turns`: neither is due, the maneuver tiers may speak. `.quiet`: they
    /// may not either, their turn is on a line the rider isn't following.
    enum Say { case recalculating, uTurn, quiet, turns }

    private var saidRecalculating = false
    private var saidUTurn = false
    private var route: AnyObject?

    /// `recalculating`: a request is in flight, or there is no route yet.
    /// `route`: the line being navigated; another one ends the episode, also
    /// when the rider is off the new one before any tick saw them on it.
    mutating func due(recalculating: Bool, offRoute: Bool, wrongWay: Bool, route: AnyObject? = nil) -> Say {
        if recalculating {
            // Not while the U-turn is up: the rider already has the
            // instruction, and a U-turn retry comes every ~12 s.
            return saidRecalculating || wrongWay ? .quiet : .recalculating
        }
        // Looked at only between requests: the route also changes while one is
        // still open (Google, the handover to Apple).
        if route !== self.route {
            self.route = route
            saidRecalculating = false
        }
        // A failed request doesn't end the episode: the rider is still off
        // the route and the next try is seconds away, for as long as there
        // is no signal. A new route, or being back on the old one, does.
        if !offRoute { saidRecalculating = false }
        // Riding against the line: the maneuver tiers belong to a turn
        // behind the rider meanwhile.
        if wrongWay { return saidUTurn ? .quiet : .uTurn }
        saidUTurn = false
        return saidRecalculating ? .quiet : .turns
    }

    /// The voice took it.
    mutating func spoken(_ say: Say) {
        if say == .recalculating { saidRecalculating = true }
        if say == .uTurn { saidUTurn = true }
    }
}

/// Pure, value-type scheduler. One instance per active-nav session; the
/// caller feeds it (maneuverToken, distanceMeters) each tick and it returns
/// a tier to speak or nil.
struct VoicePromptScheduler {

    // Tier windows (metres). A tier fires when the rider FIRST crosses below
    // its upper bound (and, for far, is still above `farLowerMeters`).
    static let farUpperMeters: Double = 1050    // announce ~1 km, with slack
    static let farLowerMeters: Double = 800     // ...but not once inside 800 m
    static let nearUpperMeters: Double = 350    // announce ~300 m, with slack
    static let nowMeters: Double = 40           // "now" — at the turn

    /// Chain the next maneuver into this one's near/now prompt ("…, then
    /// turn left") when it is at most this far past this one. Once the rider
    /// passes this maneuver, the next one is already inside `nearUpperMeters`,
    /// so its near prompt would fire at once and its now prompt only
    /// gap − 40 m later: at 150 m that is 110 m, ~8 s at 50 km/h, two prompts
    /// almost back to back (a prompt itself takes 2–3 s). Further apart there
    /// is room for both. ponytail: fixed distance, not speed-scaled; scale it
    /// by speed if fast-road riders find it too eager.
    static let chainMeters: Double = 150

    /// Identity of the maneuver the fired-set currently belongs to. When the
    /// incoming token differs, we've advanced → reset fired tiers.
    private var currentToken: Int?

    /// Tiers already spoken for `currentToken`.
    private var fired: Set<Int> = []

    /// Last distance seen for the current maneuver, so we only fire a tier
    /// when the rider is CLOSING (distance decreasing across the bound), not
    /// when a reroute momentarily inflates the distance.
    private var lastDistance: Double = .infinity

    /// The maneuver a chained prompt already named: its own near prompt is
    /// skipped (it would come seconds later), its now prompt still fires.
    private var chainedToken: Int?
    /// `chainedToken` before this tick's prompt, for `notSpoken`.
    private var chainedBefore: Int?
    /// The near prompt of this maneuver was dropped by the busy voice.
    private var nearDropped = false
    /// Closer than this a dropped near prompt is not asked for again: it would
    /// name a distance that misleads and could still be speaking when the
    /// now prompt is due.
    static let nearRetryMeters: Double = 120

    init() {}

    /// Feed one tick. Returns the tier to speak, or nil.
    ///
    /// - Parameters:
    ///   - token: stable identity of the current upcoming maneuver (e.g.
    ///     a hash of the arriving step's end node). A change resets fired tiers.
    ///   - distanceMeters: rider→maneuver distance this tick.
    ///   - skipFar: "Fewer voice prompts" — never speak the ~1 km tier.
    mutating func onTick(token: Int, distanceMeters d: Double,
                         skipFar: Bool = false) -> VoicePromptTier? {
        if token != currentToken {
            currentToken = token
            fired = token == chainedToken ? [tierKey(.far), tierKey(.near)] : []
            chainedToken = nil  // single use: a later visit to this node announces itself
            lastDistance = .infinity
            nearDropped = false
        }
        chainedBefore = chainedToken
        defer { lastDistance = d }
        guard d.isFinite, d >= 0 else { return nil }

        // Only ever fire while CLOSING in (or on the first finite reading).
        let closing = d <= lastDistance

        // "now" — highest urgency, fire once inside the turn radius.
        if closing, d <= Self.nowMeters, !fired.contains(tierKey(.now)) {
            fired.insert(tierKey(.now))
            return .now
        }
        // "near" — ~300 m.
        if closing, d <= Self.nearUpperMeters, d > Self.nowMeters,
           !fired.contains(tierKey(.near)), !nearDropped || d >= Self.nearRetryMeters {
            fired.insert(tierKey(.near))
            // Once near fires, suppress a late far (rider started inside it).
            fired.insert(tierKey(.far))
            return .near
        }
        // "far" — ~1 km, only when genuinely approaching from distance.
        if closing, !skipFar, d <= Self.farUpperMeters, d > Self.farLowerMeters,
           !fired.contains(tierKey(.far)) {
            fired.insert(tierKey(.far))
            return .far
        }
        return nil
    }

    /// Whether the `tier` prompt `onTick` just returned should also name the
    /// next maneuver, `gap` metres past this one. Far never chains (a
    /// kilometre is too long to keep a second turn in mind). A chain
    /// remembers `nextToken` so that maneuver skips its own near prompt.
    mutating func chains(_ tier: VoicePromptTier, nextToken: Int, gap: Double) -> Bool {
        guard tier != .far, gap <= Self.chainMeters else { return false }
        chainedToken = nextToken
        return true
    }

    /// The voice was busy and dropped the `tier` prompt this tick returned:
    /// the next tick in the same window returns it again. A chain it would
    /// have named is undone too, but not one an earlier, spoken prompt set.
    mutating func notSpoken(_ tier: VoicePromptTier) {
        fired.remove(tierKey(tier))
        if tier == .near { nearDropped = true }
        chainedToken = chainedBefore
    }

    /// Forget all state (e.g. nav stopped). Next tick starts fresh.
    mutating func reset() {
        chainedToken = nil
        chainedBefore = nil
        nearDropped = false
        currentToken = nil
        fired.removeAll(keepingCapacity: true)
        lastDistance = .infinity
    }

    private func tierKey(_ t: VoicePromptTier) -> Int {
        switch t {
        case .far:  return 0
        case .near: return 1
        case .now:  return 2
        }
    }
}
