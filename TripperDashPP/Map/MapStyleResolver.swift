//
//  MapStyleResolver.swift
//  TripperDashPP
//
//  Turns the user's MapStyleSettings.Mode + the live GPS fix + the clock
//  into a concrete MapStyle for the renderer. For manual Light/Dark it's
//  a trivial pass-through; for Auto it thresholds the sun's elevation
//  (from SolarClock) with hysteresis + a minimum dwell so the palette
//  can't strobe at dusk/dawn.
//
//  Why a dead-band, not a single threshold: a rider parked right at the
//  switch-over angle would otherwise flip Light↔Dark every time the sun
//  wobbled across it. We switch to Dark only once the sun drops below
//  civil twilight (−6°) and back to Light only once it climbs back above
//  the horizon (0°). Between −6° and 0° we HOLD whatever we last showed.
//  A minimum dwell (10 min) on top guarantees at most one flip per dwell
//  window even in pathological terrain/elevation cases.
//

import CoreLocation
import Foundation

struct MapStyleResolver {

    /// Switch to Dark once the sun is below this elevation (civil
    /// twilight — roughly when street lighting comes on).
    static let darkBelowDeg: Double = -6.0

    /// Switch back to Light once the sun climbs above this elevation
    /// (geometric horizon). The −6°…0° gap is the hysteresis dead-band.
    static let lightAboveDeg: Double = 0.0

    /// Minimum time between two Auto switches. Belt-and-braces on top of
    /// the dead-band: even if elevation somehow oscillates across a
    /// threshold, we change palette at most once per this window.
    static let minDwell: TimeInterval = 600  // 10 minutes

    /// Resolve the effective palette.
    ///
    /// - Parameters:
    ///   - mode: the user's preference (`.light` / `.dark` / `.auto`).
    ///   - coord: latest GPS coordinate (nil → no fix yet; Auto holds).
    ///   - date: the instant to evaluate the sun for (use the fix's
    ///     timestamp so replay / testing is deterministic).
    ///   - current: the palette currently shown — carries the hysteresis
    ///     state across calls.
    ///   - lastSwitch: when the palette last changed (nil → never), for
    ///     the dwell lock.
    /// - Returns: the palette to show now. Equal to `current` whenever
    ///   the resolver decides to hold.
    static func resolve(
        mode: MapStyleSettings.Mode,
        coord: CLLocationCoordinate2D?,
        date: Date,
        current: MapStyle,
        lastSwitch: Date?
    ) -> MapStyle {
        switch mode {
        case .light:
            return .light
        case .dark:
            return .dark
        case .auto:
            guard let coord else { return current }   // no GPS yet → hold
            // Dwell lock: too soon since the last switch → hold.
            if let last = lastSwitch, date.timeIntervalSince(last) < minDwell {
                return current
            }
            let elev = SolarClock.elevation(coord: coord, date: date)
            if current == .light && elev < darkBelowDeg { return .dark }
            if current == .dark && elev > lightAboveDeg { return .light }
            return current                            // inside dead-band → hold
        }
    }

    /// When the palette was last looked at and last changed: the 60 s
    /// throttle of the per-fix check, and the dwell lock's `lastSwitch`.
    struct Clock {
        /// The sun moves ~0.25°/min, so once a minute is ample and keeps the
        /// check off the per-fix hot path.
        static let interval: TimeInterval = 60

        private(set) var lastSwitch: Date?
        private var lastEval: Date?

        func isDue(_ now: Date) -> Bool {
            lastEval.map { now.timeIntervalSince($0) >= Self.interval } ?? true
        }

        /// Only a real change starts the dwell: a ride start that kept the
        /// palette must not hold Auto for ten minutes. A look without a GPS
        /// fix saw no sun, so the first fix looks again at once.
        mutating func evaluated(switched: Bool, hadFix: Bool, now: Date) {
            lastEval = hadFix ? now : nil
            if switched { lastSwitch = now }
        }
    }
}
