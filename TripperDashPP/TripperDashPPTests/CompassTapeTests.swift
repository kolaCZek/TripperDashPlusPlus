//
//  CompassTapeTests.swift
//  TripperDashPPTests
//
//  Bottom-row compass (`compassTapeMarks`, `compassDegrees`) and the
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

    @Test func oldProgressToggleMapsToTheBottomRow() {
        typealias Row = DashNavSettings.BottomRow
        #expect(Row.resolve(nil, legacyProgressBar: nil) == .progress)   // fresh install
        #expect(Row.resolve(nil, legacyProgressBar: true) == .progress)
        #expect(Row.resolve(nil, legacyProgressBar: false) == .off)
        #expect(Row.resolve(.compass, legacyProgressBar: true) == .compass)
    }
}
