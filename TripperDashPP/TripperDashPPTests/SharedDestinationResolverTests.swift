import CoreLocation
import Foundation
import Testing
@testable import TripperDashPP

@MainActor
struct SharedDestinationResolverTests {
    @Test func shortLinksKeepExactPinThroughAppHandoff() async throws {
        let fixtures = [
            ("xQJJMjnGtvb197vY6", "Lulu+Cyber+Tower+1", "10.0100188,76.3631891",
             10.0100135, 76.365764),
            ("qmNcCAsYD72E2nTo9", "Royal+Enfield+Service+Center", "10.0320817,76.3101515",
             10.0320764, 76.3127264),
        ]
        for (code, name, camera, lat, lon) in fixtures {
            let short = try #require(URL(string: "https://maps.app.goo.gl/\(code)"))
            let expanded = try #require(URL(string:
                "https://www.google.com/maps/place/\(name)/@\(camera),17z/data=!3m1!4b1!4m6!3m5!8m2!3d\(lat)!4d\(lon)!16s"))
            let resolution = await SharedDestinationResolver.resolve(text: nil, url: short) { requested in
                #expect(requested == short)
                return expanded
            }
            let deepLink = try #require(SharedDeepLink.encode(resolution))
            let decoded = SharedDeepLink.decode(deepLink)
            guard case .waypoints(let stops) = decoded else {
                Issue.record("Expected a coordinate destination")
                continue
            }
            #expect(stops.count == 1)
            #expect(stops.first?.coordinate?.latitude == lat)
            #expect(stops.first?.coordinate?.longitude == lon)
            #expect(stops.first?.name == name.replacingOccurrences(of: "+", with: " "))
        }
    }

    @Test func encodedPinAndCameraOnlyFallback() throws {
        let encoded = try #require(URL(string:
            "https://www.google.com/maps/place/X/@10,76,15z/data=%213d-33.86%214d-151.2%2116s"))
        #expect(SharedDestinationResolver.parse(url: encoded, text: nil) == .waypoints([
            ResolvedWaypoint(coordinate: CLLocationCoordinate2D(latitude: -33.86, longitude: -151.2), name: "X")
        ]))
        let cameraOnly = try #require(URL(string: "https://www.google.com/maps/place/X/@10,76,15z"))
        #expect(SharedDestinationResolver.parse(url: cameraOnly, text: nil) == .waypoints([
            ResolvedWaypoint(coordinate: CLLocationCoordinate2D(latitude: 10, longitude: 76), name: "X")
        ]))
    }

    @Test func lastPlacePinWinsAndCanPrecedeQueryParameter() throws {
        let url = try #require(URL(string:
            "https://www.google.com/maps/place/X/@10,76,15z/data=!3d10.1!4d76.1!3d10.2!4d76.2&hl=en"))
        #expect(SharedDestinationResolver.parse(url: url, text: nil) == .waypoints([
            ResolvedWaypoint(coordinate: CLLocationCoordinate2D(latitude: 10.2, longitude: 76.2), name: "X")
        ]))
        #expect(SharedDestinationResolver.parseBangCoord("!3d10!4d76&hl=en")?.longitude == 76)
        #expect(SharedDestinationResolver.parseBangCoord("!3d10!4d76!3d91!4d77") == nil)
    }

    @Test func malformedAndOutOfRangePinsAreRejected() {
        for raw in ["!3d10!2m1!4d76", "!3d10!4d76oops", "!3d91!4d76",
                    "!3d10!4d181", "!3dNaN!4d76", "!3d10!4dInfinity"] {
            #expect(SharedDestinationResolver.parseBangCoord(raw) == nil)
        }
    }

    @Test func routeIsNotCollapsedToItsEmbeddedDestinationPin() throws {
        let url = try #require(URL(string:
            "https://www.google.com/maps/dir/10,76/11,77/12,78/@9,75,10z/data=!3d12!4d78"))
        let expected = [(10.0, 76.0), (11.0, 77.0), (12.0, 78.0)].map {
            ResolvedWaypoint(coordinate: CLLocationCoordinate2D(latitude: $0.0, longitude: $0.1))
        }
        #expect(SharedDestinationResolver.parse(url: url, text: nil) == .waypoints(expected))
    }

    @Test func failedExpansionPreservesSearchHint() async throws {
        let url = try #require(URL(string: "https://maps.app.goo.gl/offline"))
        let result = await SharedDestinationResolver.resolve(text: "Cafe\n\(url)", url: url) { _ in nil }
        #expect(result == .searchHint("Cafe"))
    }
}
