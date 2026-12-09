import CoreGraphics
import Testing
@testable import TripperDashPP

struct AlternativeBubblePlacementTests {
    private let frame = CGRect(x: 0, y: 0, width: 526, height: 300)
    private let size = CGSize(width: 80, height: 28)
    private let fork = CGPoint(x: 263, y: 150)

    private func place(anchor: CGPoint, frame: CGRect,
                       segments: [(CGPoint, CGPoint)] = [], occupied: [CGRect] = []) -> CGRect? {
        var state: MapFrame.EtaBubbleSlot?
        return MapFrame.etaBubbleRect(anchor: anchor, size: size, frame: frame,
                                      routeSegments: segments, occupied: occupied, state: &state)
    }

    @Test func pillClearsForkAndSparseCrossingRoads() throws {
        let vertical = (CGPoint(x: 263, y: 0), CGPoint(x: 263, y: 300))
        let crossing = (CGPoint(x: 0, y: 150), CGPoint(x: 526, y: 150))
        let rect = try #require(place(anchor: fork, frame: frame, segments: [vertical, crossing]))
        #expect(!rect.insetBy(dx: -23, dy: -23).contains(fork))
        #expect(rect.maxX < 255 || rect.minX > 271)
        #expect(rect.maxY < 142 || rect.minY > 158)
    }

    @Test func secondLabelDoesNotCoverFirst() throws {
        let first = try #require(place(anchor: fork, frame: frame))
        let second = try #require(place(anchor: fork, frame: frame, occupied: [first]))
        #expect(!first.intersects(second))
    }

    @Test func pillStaysOnGlassAndBelowSky() throws {
        let ground = CGRect(x: 0, y: 50, width: 526, height: 250)
        let rect = try #require(place(anchor: CGPoint(x: 490, y: 140), frame: ground))
        #expect(ground.insetBy(dx: 4, dy: 4).contains(rect))
        for x in [rect.minX, rect.maxX] {
            for y in [rect.minY, rect.maxY] {
                let dx = x - MapFrame.visibleCenter.x, dy = y - MapFrame.visibleCenter.y
                #expect(dx * dx + dy * dy <= 260 * 260)
            }
        }
    }

    @Test func noSafeSpaceOmitsLabelInsteadOfCoveringJunction() {
        #expect(place(anchor: fork, frame: frame, occupied: [frame]) == nil)
        #expect(place(anchor: MapFrame.navCardCenter, frame: frame) == nil)
    }

    @Test func slotRetainsPositionAndMovesOnlyAfterThreeFailures() throws {
        let left = CGRect(x: 100, y: 100, width: 80, height: 28)
        let right = CGRect(x: 300, y: 100, width: 80, height: 28)
        var state: MapFrame.EtaBubbleSlot?
        #expect(MapFrame.chooseEtaBubbleSlot([left, right], state: &state) == left)
        #expect(MapFrame.chooseEtaBubbleSlot([nil, right], state: &state) == nil)
        #expect(MapFrame.chooseEtaBubbleSlot([left, right], state: &state) == left)
        #expect(MapFrame.chooseEtaBubbleSlot([nil, right], state: &state) == nil)
        #expect(MapFrame.chooseEtaBubbleSlot([nil, right], state: &state) == nil)
        #expect(MapFrame.chooseEtaBubbleSlot([nil, right], state: &state) == right)
        #expect(MapFrame.chooseEtaBubbleSlot([left, right], state: &state) == right)
    }

    @Test func placementKeepsSlotWhenAnotherBecomesAvailable() throws {
        var state: MapFrame.EtaBubbleSlot?
        let blocker = CGRect(x: 287, y: 120, width: 113, height: 60)
        func place(_ occupied: [CGRect]) -> CGRect? {
            MapFrame.etaBubbleRect(anchor: fork, size: size, frame: frame,
                                   routeSegments: [], occupied: occupied, state: &state)
        }
        let left = try #require(place([blocker]))
        #expect(left.maxX < fork.x)
        #expect(place([]) == left)
        #expect(place([left]) == nil)
        #expect(place([left]) == nil)
        let moved = try #require(place([left]))
        #expect(moved.minX > fork.x)
    }

    @Test func anchorMustBeOnGlassAndBelowSky() {
        #expect(MapFrame.visibleBubbleAnchor(fork, frame: frame, sky: 50))
        #expect(!MapFrame.visibleBubbleAnchor(CGPoint(x: 10, y: 10), frame: frame, sky: 0))
        #expect(!MapFrame.visibleBubbleAnchor(CGPoint(x: 263, y: 40), frame: frame, sky: 50))
        #expect(!MapFrame.visibleBubbleAnchor(CGPoint(x: -1, y: 200), frame: frame, sky: 0))
    }

    @Test func localSegmentClippingKeepsLongCrossings() throws {
        let bounds = CGRect(x: 0, y: 0, width: 10, height: 10)
        let crossing = try #require(MapFrame.clipSegment(CGPoint(x: -100, y: 5),
                                                         CGPoint(x: 100, y: 5), to: bounds))
        #expect(crossing.0 == CGPoint(x: 0, y: 5))
        #expect(crossing.1 == CGPoint(x: 10, y: 5))
        #expect(MapFrame.clipSegment(CGPoint(x: -100, y: 11),
                                    CGPoint(x: 100, y: 11), to: bounds) == nil)
    }

    @Test func perspectiveAreaClippingKeepsCrossingsWithDistantEndpoints() throws {
        let area = [CGPoint(x: 2, y: 0), CGPoint(x: 8, y: 0),
                    CGPoint(x: 10, y: 10), CGPoint(x: 0, y: 10)]
        for polygon in [area, Array(area.reversed())] {
            let line = try #require(MapFrame.clipSegment(CGPoint(x: -100, y: 5),
                                                        CGPoint(x: 100, y: 5), toConvex: polygon))
            #expect(abs(line.0.x - 1) < 0.0001)
            #expect(abs(line.1.x - 9) < 0.0001)
            #expect(MapFrame.clipSegment(CGPoint(x: 0, y: -1), CGPoint(x: 10, y: -1),
                                        toConvex: polygon) == nil)
        }
    }
}
