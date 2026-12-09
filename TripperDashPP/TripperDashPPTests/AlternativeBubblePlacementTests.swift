import CoreGraphics
import Testing
@testable import TripperDashPP

struct AlternativeBubblePlacementTests {
    private let frame = CGRect(x: 0, y: 0, width: 526, height: 300)
    private let size = CGSize(width: 80, height: 28)
    private let fork = CGPoint(x: 263, y: 150)

    @Test func pillClearsForkAndSparseCrossingRoads() throws {
        let vertical = (CGPoint(x: 263, y: 0), CGPoint(x: 263, y: 300))
        let crossing = (CGPoint(x: 0, y: 150), CGPoint(x: 526, y: 150))
        let rect = try #require(MapFrame.etaBubbleRect(
            anchor: fork, size: size, frame: frame,
            routeSegments: [vertical, crossing], occupied: []))
        #expect(!rect.insetBy(dx: -23, dy: -23).contains(fork))
        #expect(rect.maxX < 255 || rect.minX > 271)
        #expect(rect.maxY < 142 || rect.minY > 158)
    }

    @Test func secondLabelDoesNotCoverFirst() throws {
        let first = try #require(MapFrame.etaBubbleRect(
            anchor: fork, size: size, frame: frame, routeSegments: [], occupied: []))
        let second = try #require(MapFrame.etaBubbleRect(
            anchor: fork, size: size, frame: frame, routeSegments: [], occupied: [first]))
        #expect(!first.intersects(second))
    }

    @Test func pillStaysOnGlassAndBelowSky() throws {
        let ground = CGRect(x: 0, y: 50, width: 526, height: 250)
        let rect = try #require(MapFrame.etaBubbleRect(
            anchor: CGPoint(x: 490, y: 140), size: size, frame: ground,
            routeSegments: [], occupied: []))
        #expect(ground.insetBy(dx: 4, dy: 4).contains(rect))
        for x in [rect.minX, rect.maxX] {
            for y in [rect.minY, rect.maxY] {
                let dx = x - MapFrame.visibleCenter.x, dy = y - MapFrame.visibleCenter.y
                #expect(dx * dx + dy * dy <= 260 * 260)
            }
        }
    }

    @Test func noSafeSpaceOmitsLabelInsteadOfCoveringJunction() {
        #expect(MapFrame.etaBubbleRect(anchor: fork, size: size, frame: frame,
                                      routeSegments: [], occupied: [frame]) == nil)
        #expect(MapFrame.etaBubbleRect(anchor: MapFrame.navCardCenter, size: size, frame: frame,
                                      routeSegments: [], occupied: []) == nil)
    }
}
