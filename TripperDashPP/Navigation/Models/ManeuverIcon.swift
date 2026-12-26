//
//  ManeuverIcon.swift
//  TripperDashPP
//
//  `ManeuverKind` and the wire-byte mapping that drives the dashboard's
//  own bubble glyph via the K1G maneuver TLV (`05 02 00 01 <byte>`).
//  (The asset-free video burn-in renderer that used to live here was
//  never drawn since the dash bubble took over, and was removed.)
//
//  `ManeuverKind.wireByte` returns the
//      catalog byte the dash firmware uses to render its own bubble
//      glyph on the LEFT side of the screen. The mapping is sourced
//      from the user-verified catalog at `docs/maneuver-glyphs/`
//      (90 entries field-walked in 6/2026 against a Guerrilla 450).
//
//  History: until 6/2026 we sent a hardcoded `0x0B` placeholder for
//  every maneuver because the dash's glyph table was undocumented. The
//  Tripper just rendered "roundabout CCW exit 1" for every step, but
//  it didn't matter because the burned-in arrow over the video was the
//  primary signal. With the catalog mapped the dash bubble is the
//  authoritative glyph.
//

import CoreGraphics
import MapKit
import Foundation

/// Semantic maneuver classification, decoupled from the K1G wire format
/// and from the path renderer. The same value drives the dash bubble
/// glyph.
///
/// Cases are intentionally finer-grained than the legacy enum so the
/// `wireByte` mapping can pick a distinct catalog entry per variant.
/// The roundabout exit count is parsed from text (carried from the
/// preceding step or inferred from the turn direction when missing);
/// the direction inference always yields 1, 2 or 3, so the trailing
/// `?? 0` (generic roundabout glyph) is a safety net only.
enum ManeuverKind: Equatable {
    case straight                                  // 0x09 (long-distance 0x3B unused)
    case slightLeft                                // 0x18
    case left                                      // 0x14
    case sharpLeft                                 // 0x16
    case slightRight                               // 0x19
    case right                                     // 0x15
    case sharpRight                                // 0x17
    case uTurnLeft                                 // 0x3D — 180° via the left side
    case uTurnRight                                // 0x1A — 180° via the right side
    case mergeLeft                                 // 0x03 — your road merges in from the LEFT
    case mergeRight                                // 0x04 — your road merges in from the RIGHT
    case forkLeft                                  // 0x06 — Y-fork: stay LEFT
    case forkRight                                 // 0x05 — Y-fork: stay RIGHT
    case forkStraight                              // 0x1B — Y-fork: stay STRAIGHT
    case exitLeft                                  // 0x28 — gentle ramp / sjezd left
    case exitRight                                 // 0x27 — gentle ramp / sjezd right
    case roundabout(exit: Int, clockwise: Bool)    // 0x0A-0x13/0x50-0x59 (CCW) or 0x31-0x3A/0x46-0x4F (CW)
    case arrive                                    // 0x00 — destination AHEAD
    case arriveLeft                                // 0x01 — destination ahead-LEFT
    case arriveRight                               // 0x02 — destination ahead-RIGHT
    case recalculating                             // 0x1C — spinning compass
    case ferry                                     // 0x3E — ferry crossing
    case railroad                                  // 0x3F — level / train crossing

    /// HYBRID classification of the maneuver at a route node.
    ///
    /// `MKRoute.Step` exposes no structured maneuver type — only a
    /// localized free-text `instructions` string. AND, critically, Apple
    /// puts that string on the step whose polyline ENDS at the maneuver
    /// node: `instructions` names the turn ONTO the next road, i.e. the
    /// maneuver at the END of THIS step's polyline, not at its start. So
    /// the step the rider is currently TRAVERSING — the one whose polyline
    /// ends at the upcoming node (`arrivingStep`) — is the one whose
    /// `.instructions` describe the upcoming maneuver. Reading the text
    /// from the *following* step (whose polyline LEAVES the node) was one
    /// maneuver too far ahead: the off-by-one that showed "Turn right onto
    /// Mlýnská" on the dash while the rider should still have been told to
    /// turn left onto Papírenská (field logs, 6/2026).
    ///
    /// Responsibilities, split so neither road names nor locale can flip a
    /// turn:
    ///   - **Text** (`arrivingStep.instructions`) decides the maneuver
    ///     FAMILY: roundabout? U-turn? merge? exit/ramp? ferry/railroad?
    ///     arrival? plain turn?
    ///   - **Geometry** decides the DIRECTION + sharpness of a plain turn,
    ///     from the signed angle at the node between the incoming leg
    ///     (`arrivingStep.polyline`, ending at the node) and the outgoing
    ///     leg (`departingStep.polyline`, leaving the node). Language-
    ///     independent, immune to road names containing "left"/"right".
    ///
    /// Roundabout EXIT NUMBER stays text-derived — the route polyline
    /// passes through the circle but never traces the arms we don't take,
    /// so the exit count is geometrically unknowable (see
    /// `RoundaboutInstructionParser`).
    ///
    /// - Parameters:
    ///   - arrivingStep: the step the rider is COMPLETING; its polyline
    ///     ENDS at the maneuver node and its `.instructions` name the
    ///     upcoming maneuver (text + family + the incoming heading).
    ///   - departingStep: the step that LEAVES the node (its polyline
    ///     starts there), supplying the outgoing heading for the turn
    ///     angle. `nil` at the final maneuver (arrival has no outgoing
    ///     leg) — direction then falls back to text.
    ///   - precedingStep: the step BEFORE `arrivingStep`. Used only to
    ///     carry a roundabout's exit ordinal forward across MapKit's split
    ///     entry/exit roundabout steps.
    static func classify(arrivingStep: MKRoute.Step,
                         departingStep: MKRoute.Step?,
                         precedingStep: MKRoute.Step? = nil,
                         treatArriveAsTurn: Bool = false) -> ManeuverKind {
        let s = arrivingStep.instructions.lowercased()

        // Driving side at the maneuver node (= last vertex of the arriving
        // step's polyline). Decides every left/right-MIRRORED default below
        // (roundabout winding, U-turn side, direction→exit heuristic) so the
        // app is correct in left-hand-traffic countries, not just RHT
        // Continental Europe. Falls back to right-hand traffic (the global
        // default) when the polyline is empty.
        let drivingSide: DrivingSide = ManeuverGeometry.lastCoordinate(of: arrivingStep.polyline)
            .map(DrivingSide.at) ?? .right

        // Turn geometry at the node = end of `arrivingStep.polyline` =
        // start of `departingStep.polyline`. `nil` when there's no outgoing
        // leg (final/arrival step) — direction then falls back to text.
        let geoTurn: ManeuverGeometry.Turn? = departingStep.flatMap { dep in
            ManeuverGeometry.turn(previousStepPolyline: arrivingStep.polyline,
                                  currentStepPolyline: dep.polyline)
        }

        // ---- Family detection (text) -----------------------------------
        // Roundabout first: roundabout strings also contain "exit", so
        // this must precede the exit/ramp branch below.
        if Keywords.isRoundabout(s) {
            // Exit number is text-only (geometry can't see untaken arms).
            //
            // MapKit often splits a roundabout into an ENTRY step that
            // carries the ordinal ("At the roundabout, take the 1st exit")
            // and a follow-on EXIT step ("Exit the roundabout onto …")
            // that keeps the roundabout keyword but DROPS the ordinal.
            // Parsing the exit step alone yields nil → exit 0 → a generic
            // numberless circle glyph appears mid-maneuver and the bubble
            // looks like it "lost" the exit count partway through (field
            // ride 6/2026). Carry the ordinal forward from the PRECEDING
            // roundabout step so the whole maneuver shows one stable,
            // correct exit number from entry through exit. When NO step in
            // the chain carries an ordinal (Apple often emits only "turn
            // left/continue/right onto …"), fall back to a direction-based
            // estimate so the dash draws a numbered arc, not a blank circle.
            let exit = RoundaboutInstructionParser.parseExitNumber(from: arrivingStep.instructions)
                ?? precedingStep.flatMap { prev -> Int? in
                    guard Keywords.isRoundabout(prev.instructions.lowercased()) else { return nil }
                    return RoundaboutInstructionParser.parseExitNumber(from: prev.instructions)
                }
                ?? RoundaboutInstructionParser.inferExitFromDirection(arrivingStep.instructions,
                                                                     drivingSide: drivingSide)
                ?? 0
            // Rotation follows the driving side: counter-clockwise for
            // right-hand traffic (Continental Europe, the Americas, …),
            // clockwise for left-hand traffic (UK/IE, Japan, Australia,
            // India, …). Derived from the maneuver node's location so the
            // dash arc curves the same way the rider actually goes round.
            return .roundabout(exit: exit, clockwise: drivingSide.roundaboutClockwise)
        }

        // From here on a street name could still read as a family ("Turn
        // right on Ferry Road"). With the angle known, only a keyword ahead
        // of the left/right word counts; without it the whole text does — an
        // arrival ("On the right, your destination") has no angle.
        let turnKnown = geoTurn != nil
        // A route that turns back is a U-turn wherever the text says so
        // ("Make a left U-turn").
        let turnsBack: Bool
        switch geoTurn {
        case .sharpLeft, .sharpRight, .uTurnLeft, .uTurnRight: turnsBack = true
        default: turnsBack = false
        }

        if Keywords.isUTurn(s, beforeDirection: turnKnown && !turnsBack) {
            // Resolve side geometrically when we can; default to the
            // driving-side convention (left U-turn in right-hand traffic,
            // right U-turn in left-hand traffic) when the angle is unavailable.
            switch geoTurn {
            case .uTurnRight, .sharpRight, .right, .slightRight:
                return .uTurnRight
            case .uTurnLeft, .sharpLeft, .left, .slightLeft:
                return .uTurnLeft
            default:
                return drivingSide == .left ? .uTurnRight : .uTurnLeft
            }
        }

        if Keywords.isMerge(s) {
            return geometricSide(geoTurn: geoTurn,
                                 left: .mergeLeft, right: .mergeRight,
                                 textDefault: .mergeRight, instruction: s)
        }

        if Keywords.isExitRamp(s) {
            return geometricSide(geoTurn: geoTurn,
                                 left: .exitLeft, right: .exitRight,
                                 textDefault: .exitRight, instruction: s)
        }

        if Keywords.isFerry(s, beforeDirection: turnKnown)    { return .ferry }
        if Keywords.isRailroad(s, beforeDirection: turnKnown) { return .railroad }
        // "Arrive at destination" normally IS the maneuver — the ride ends
        // here, so the glyph must say so.
        //
        // `treatArriveAsTurn` is set ONLY for a track route's leg boundary
        // (see `ActiveNavigator.nextLegFirstStep`). There, the waypoint is a
        // synthetic shape point produced by Douglas–Peucker, not a place the
        // rider is going to: MapKit calls it a destination because we asked
        // for a route to it, but the rider just rides through, usually round
        // a corner. Falling through to the geometry below turns that into
        // the real turn glyph. Guarded on a departing step existing, because
        // without one there is no angle to compute and `.arrive` remains the
        // only honest answer.
        if Keywords.isArrive(s, beforeDirection: turnKnown) {
            if !(treatArriveAsTurn && departingStep != nil) { return .arrive }
        }

        // ---- Plain turn: DIRECTION from geometry -----------------------
        if let turn = geoTurn { return ManeuverKind(turn) }

        // ---- Fallback: text direction (first step / degenerate geometry)
        // Earliest-token wins, with word boundaries, so a road name later
        // in the clause can't override the actual turn verb.
        return Keywords.textualTurn(s)
    }

    /// The plain-turn kind of a turn known from geometry.
    init(_ turn: ManeuverGeometry.Turn) {
        switch turn {
        case .straight:    self = .straight
        case .slightLeft:  self = .slightLeft
        case .left:        self = .left
        case .sharpLeft:   self = .sharpLeft
        case .slightRight: self = .slightRight
        case .right:       self = .right
        case .sharpRight:  self = .sharpRight
        case .uTurnLeft:   self = .uTurnLeft
        case .uTurnRight:  self = .uTurnRight
        }
    }

    /// Pick a left/right variant from a precomputed geometry `Turn`,
    /// falling back to a textual "left" hint and finally a sensible
    /// default. Used for families where the glyph has a handed pair (merge,
    /// exit) but the angle alone is enough to tell the side.
    private static func geometricSide(geoTurn: ManeuverGeometry.Turn?,
                                      left: ManeuverKind,
                                      right: ManeuverKind,
                                      textDefault: ManeuverKind,
                                      instruction s: String) -> ManeuverKind {
        switch geoTurn {
        case .slightLeft?, .left?, .sharpLeft?, .uTurnLeft?:
            return left
        case .slightRight?, .right?, .sharpRight?, .uTurnRight?:
            return right
        case .straight?, nil:
            // Angle is ~straight or unavailable — fall back to a textual
            // side hint, then the family default.
            if Keywords.hasLeftToken(s) && !Keywords.hasRightToken(s) { return left }
            if Keywords.hasRightToken(s) && !Keywords.hasLeftToken(s) { return right }
            return textDefault
        }
    }

    /// The K1G maneuver byte for the dash bubble glyph.
    ///
    /// Catalog source: `docs/maneuver-glyphs/README.md` (90 entries,
    /// user-verified against a Guerrilla 450 in 6/2026).
    ///
    /// Roundabout exits beyond 19 are clamped to 19 because the
    /// catalog only goes that far. Roundabout exit 0 means "first
    /// available" (some routers count entry as exit 0; others count
    /// exit 0 as a sharp-back / U-turn through the circle).
    var wireByte: UInt8 {
        switch self {
        case .straight:        return 0x09
        case .slightLeft:      return 0x18
        case .left:            return 0x14
        case .sharpLeft:       return 0x16
        case .slightRight:     return 0x19
        case .right:           return 0x15
        case .sharpRight:      return 0x17
        case .uTurnLeft:       return 0x3D
        case .uTurnRight:      return 0x1A
        case .mergeLeft:       return 0x03
        case .mergeRight:      return 0x04
        case .forkLeft:        return 0x06
        case .forkRight:       return 0x05
        case .forkStraight:    return 0x1B
        case .exitLeft:        return 0x28
        case .exitRight:       return 0x27
        case .arrive:          return 0x00
        case .arriveLeft:      return 0x01
        case .arriveRight:     return 0x02
        case .recalculating:   return 0x1C
        case .ferry:           return 0x3E
        case .railroad:        return 0x3F
        case .roundabout(let exit, let clockwise):
            // Clamp to catalog range (0..19). The dash silently
            // ignores out-of-range bytes by hiding the bubble, which
            // would be worse than showing a "wrong" exit count.
            let n = max(0, min(19, exit))
            switch (clockwise, n) {
            case (false, 0...9):  return UInt8(0x0A + n)           // 0x0A..0x13
            case (false, 10...19): return UInt8(0x50 + n - 10)     // 0x50..0x59
            case (true,  0...9):  return UInt8(0x31 + n)           // 0x31..0x3A
            case (true,  10...19): return UInt8(0x46 + n - 10)     // 0x46..0x4F
            default:               return 0x0A                      // unreachable (clamp guarantees range)
            }
        }
    }

    /// SF Symbol name for the in-app SwiftUI HUD. Derived from the SAME
    /// `ManeuverKind` that drives the dash bubble, so the phone HUD and the
    /// dash can never disagree on direction (they used to: both had their
    /// own substring classifier and the HUD's matched road names too).
    var sfSymbol: String {
        switch self {
        case .straight:                 return "arrow.up"
        case .slightLeft:               return "arrow.up.left"
        case .left:                     return "arrow.turn.up.left"
        case .sharpLeft:                return "arrow.uturn.left"
        case .slightRight:              return "arrow.up.right"
        case .right:                    return "arrow.turn.up.right"
        case .sharpRight:               return "arrow.uturn.right"
        case .uTurnLeft:                return "arrow.uturn.down"
        case .uTurnRight:               return "arrow.uturn.down"
        case .mergeLeft, .mergeRight:   return "arrow.merge"
        case .forkLeft:                 return "arrow.up.left"
        case .forkRight:                return "arrow.up.right"
        case .forkStraight:             return "arrow.up"
        case .exitLeft:                 return "arrow.up.left.square"
        case .exitRight:                return "arrow.up.right.square"
        case .roundabout:               return "arrow.triangle.2.circlepath"
        case .arrive, .arriveLeft, .arriveRight:
                                        return "flag.checkered"
        case .recalculating:            return "arrow.triangle.2.circlepath"
        case .ferry:                    return "ferry"
        case .railroad:                 return "tram.fill"
        }
    }
}
