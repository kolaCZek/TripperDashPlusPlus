//
//  CompassTapeTests.swift
//  TripperDashPPTests
//
//  Bottom-row compass (`compassTapeMarks`, `compassDegrees`), the stops on
//  the progress bar (`RideProgress.stops`) and the
//  Settings → Map → Bottom row migration from the old progress-bar toggle.
//

import Testing
import CoreGraphics
@testable import TripperDashPP

struct CompassTapeTests {

    private func label(at dx: CGFloat, heading: Double) -> String? {
        MapViewSource.compassTapeMarks(heading: heading, halfWidth: 140)
            .first { abs($0.dx - dx) < 0.001 }?.label
    }

    @Test func labelUnderTheCentreFollowsTheHeading() {
        #expect(label(at: 0, heading: 0) == "N")
        #expect(label(at: 0, heading: 45) == "NE")
        #expect(label(at: 0, heading: 270) == "W")
    }

    @Test func eastIsRightOfNorthAndTheTapeWrapsThroughNorth() {
        // Heading 359°: N sits 1° right of the centre, NW 44° left.
        #expect(label(at: 2, heading: 359) == "N")
        #expect(label(at: -44 * 2, heading: 359) == "NW")
        // Heading 30°: E is 60° to the right.
        #expect(label(at: 60 * 2, heading: 30) == "E")
    }

    @Test func marksAreEvery15DegreesInsideTheHalfWidth() {
        let marks = MapViewSource.compassTapeMarks(heading: 47, halfWidth: 100)
        #expect(marks.allSatisfy { abs($0.dx) <= 100 })
        #expect(marks.count == 7)   // ±50° around 47°: 0° ... 90°
        #expect(marks.filter { $0.label != nil }.map(\.label) == ["N", "NE", "E"])
    }

    @Test func theBoxShowsWholeDegreesBelow360() {
        #expect(MapViewSource.compassDegrees(0) == 0)
        #expect(MapViewSource.compassDegrees(142.6) == 143)
        #expect(MapViewSource.compassDegrees(359.4) == 359)
        #expect(MapViewSource.compassDegrees(359.6) == 0)
        #expect(MapViewSource.compassDegrees(-0.4) == 0)
        #expect(MapViewSource.compassDegrees(-90) == 270)
    }

    @Test func passedStopsGoByTheLegNotByTheDistance() {
        func stops(_ fraction: Double, ahead: Int) -> [(at: Double, passed: Bool)] {
            MapViewSource.RideProgress(fraction: fraction, waypointFractions: [0.25, 0.5], stopsAhead: ahead).stops
        }
        #expect(stops(0.1, ahead: 2).map(\.passed) == [false, false])
        #expect(stops(0.3, ahead: 1).map(\.passed) == [true, false])
        #expect(stops(0.3, ahead: 1).map(\.at) == [0.25, 0.5])
        // Past both, then a longer way round: neither comes back ahead.
        #expect(stops(0.4, ahead: 0).map(\.passed) == [true, true])
        #expect(stops(0.4, ahead: 0).map(\.at) == [0.25, 0.4])
        // A shorter way round: the stop ahead isn't behind the rider.
        #expect(stops(0.6, ahead: 1).map(\.at) == [0.25, 0.6])
    }

    @Test func oldProgressToggleMapsToTheBottomRow() {
        typealias Row = DashNavSettings.BottomRow
        #expect(Row.resolve(nil, legacyProgressBar: nil) == .progress)   // fresh install
        #expect(Row.resolve(nil, legacyProgressBar: true) == .progress)
        #expect(Row.resolve(nil, legacyProgressBar: false) == .off)
        #expect(Row.resolve(.compass, legacyProgressBar: true) == .compass)
    }
}
