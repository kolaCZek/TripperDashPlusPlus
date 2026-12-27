import CoreLocation
import Foundation
import Testing
@testable import TripperDashPP

@MainActor
struct SharedDestinationResolverTests {
    /// A route whose destination wasn't found was planned without it, so the
    /// stop before it became the destination.
    @Test func aSharedRouteIsNeverPlannedWithoutItsDestination() {
        let found = ResolvedWaypoint(coordinate: CLLocationCoordinate2D(latitude: 50.1, longitude: 14.4), name: "Praha")
        let lost = ResolvedWaypoint(name: "Hidden Cafe")
        let nameless = ResolvedWaypoint()
        let search = SharedRouteDecision.search(destination: "Hidden Cafe")
        #expect(SharedRouteDecision.decide([found, lost]) == search)
        #expect(SharedRouteDecision.decide([lost]) == search)
        // The destination is what is searched for, not the first stop.
        #expect(SharedRouteDecision.decide([ResolvedWaypoint(name: "Start"), lost]) == search)
        #expect(SharedRouteDecision.decide([found, nameless]) == .nothing)
        #expect(SharedRouteDecision.decide([]) == .nothing)
        // A stop on the way may be missing, but the rider is told which.
        let without = SharedRouteDecision.plan(leftOut: ["Hidden Cafe"])
        let whole = SharedRouteDecision.plan(leftOut: [])
        #expect(SharedRouteDecision.decide([lost, found]) == without)
        #expect(SharedRouteDecision.decide([found, found]) == whole)
    }

    @Test func thePlannerNamesWhatIsMissing() {
        #expect(MapPickerView.leftOutNote(dropped: 0, missing: []) == nil)
        let missing = MapPickerView.leftOutNote(dropped: 0, missing: ["Hidden Cafe", "Old Mill"])
        #expect(missing?.contains("Hidden Cafe, Old Mill") == true)
        let both = MapPickerView.leftOutNote(dropped: 12, missing: ["Hidden Cafe"])
        #expect(both?.contains("Hidden Cafe") == true && both?.contains("12 of") == true)
    }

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
            let resolution = await SharedDestinationResolver.resolve(text: nil, url: short, urlFollower: { requested in
                #expect(requested == short)
                return expanded
            })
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

    @Test func googlePlaceShareQueryDecodesPlusAsSpace() throws {
        // Expanded maps.app.goo.gl place shares from #325: name and address
        // only, spaces written as `+`.
        let pickle = try #require(URL(string:
            "https://www.google.com/maps?q=The+Pickle+Yard+(Paddle+%26+Hustle)+%E2%80%93+Pickleball+Court+Hyderabad,+Plot+no.+4&ftid=0x3bcb9be2b6b4a217:0x2926b61dfe95a43d&entry=gps"))
        #expect(SharedDestinationResolver.parse(url: pickle, text: nil) == .waypoints([
            ResolvedWaypoint(name: "The Pickle Yard (Paddle & Hustle) – Pickleball Court Hyderabad, Plot no. 4")]))
        // A real "+" arrives as %2B and stays a "+".
        let cpp = try #require(URL(string: "https://www.google.com/maps?q=C%2B%2B+Cafe,+Pune"))
        #expect(SharedDestinationResolver.parse(url: cpp, text: nil) == .waypoints([ResolvedWaypoint(name: "C++ Cafe, Pune")]))
        let rann = try #require(URL(string:
            "https://maps.google.com?q=RG6M+7GV+Rann+Retreat+The+Tent+City,+Dhordo,+Gorewali,+Gujarat+370510&ftid=0x3951b7001608d79b:0x86cb7bb8d90a571"))
        #expect(SharedDestinationResolver.parse(url: rann, text: nil) == .waypoints([
            ResolvedWaypoint(name: "RG6M 7GV Rann Retreat The Tent City, Dhordo, Gorewali, Gujarat 370510")]))
    }

    @Test func plusCodeAtTheStartOfAGoogleShareIsSplitAndRecovered() throws {
        let split = try #require(SharedDestinationResolver.splitPlusCode(
            "RG6M 7GV Rann Retreat The Tent City, Dhordo, Gorewali, Gujarat 370510"))
        #expect(split.code == "RG6M+7GV")
        #expect(split.rest == "Rann Retreat The Tent City, Dhordo, Gorewali, Gujarat 370510")
        #expect(SharedDestinationResolver.splitPlusCode("RG6M+7GV Dhordo")?.code == "RG6M+7GV")
        #expect(SharedDestinationResolver.splitPlusCode("The Pickle Yard (Paddle & Hustle), Hyderabad") == nil)
        #expect(SharedDestinationResolver.splitPlusCode("RG6M 7GV") == nil)     // no address to fix the area
        #expect(SharedDestinationResolver.splitPlusCode("RG6M 7GV, Dhordo, Gujarat")?.rest == "Dhordo, Gujarat")
        // Street addresses of the same shape are not codes: no letter in the first group.
        for address in ["3625 32 St NE, Calgary, AB", "4826 23 Mile Rd, Shelby Township, MI", "3584 CH Utrecht", "2345 678 Main Rd"] {
            #expect(SharedDestinationResolver.splitPlusCode(address) == nil)
        }

        // Expected centres from the reference Open Location Code library
        // (recoverNearest + decode). References on both sides of a 1° line.
        func near(_ code: String, _ lat: Double, _ lon: Double) throws -> CLLocationCoordinate2D {
            try #require(SharedDestinationResolver.recoverPlusCode(code,
                near: CLLocationCoordinate2D(latitude: lat, longitude: lon)))
        }
        // (24.2, 69.9) moves the cell 1° south, (23.81, 70.02) 1° west.
        for (lat, lon) in [(23.7585, 69.5106), (24.2, 69.9), (23.4, 69.1), (23.81, 70.02)] {
            let c = try near("RG6M+7GV", lat, lon)
            #expect(abs(c.latitude - 23.8107375) < 1e-9 && abs(c.longitude - 69.533796875) < 1e-9)
        }
        let south = try near("3FR3+FCM", -4.7763368747287975, -68.84473029253782)
        #expect(abs(south.latitude - -4.9087875) < 1e-9 && abs(south.longitude - -68.546453125) < 1e-9)
        for (lat, lon) in [(-4.9, -69.02), (-5.3, -68.6)] {     // 1° east, 1° north
            let c = try near("3FR3+FCM", lat, lon)
            #expect(abs(c.latitude - -4.9087875) < 1e-9 && abs(c.longitude - -68.546453125) < 1e-9)
        }
        let far = try near("7J93+JH5", -62.84752766496285, -120.18652039227955)
        #expect(abs(far.latitude - -62.7309875) < 1e-9 && abs(far.longitude - -120.396015625) < 1e-9)
        #expect(SharedDestinationResolver.recoverPlusCode("7JMFRG6M+7GV",
            near: CLLocationCoordinate2D(latitude: 23.8, longitude: 69.5)) == nil)   // full codes: not a share's shape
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

    // A Google place shared by name or id (#325, TestFlight 1.4.0 build 2):
    // no coordinates in the link, so the app takes the pin from Google's page.
    static let rannShared = "https://maps.google.com/?q=RG6M+7GV+Rann+Retreat+The+Tent+City,+Dhordo,+Gorewali,+Gujarat+370510&ftid=0x3951b7001608d79b:0x86cb7bb8d90a571&entry=gps"
    // What Google's page rewrote that link to (checked in a browser).
    static let rannPinned = "https://www.google.com/maps/place/Rann+Retreat+The+Tent+City/@23.8107315,69.5337914,17z/data=!3m1!4b1!4m9!3m8!1s0x3951b7001608d79b:0x86cb7bb8d90a571!5m2!4m1!1i2!8m2!3d23.8107315!4d69.5337914!16s%2Fg%2F11_2249tpn?entry=ttu"
    static let rannPin = ResolvedWaypoint(coordinate: CLLocationCoordinate2D(latitude: 23.8107315, longitude: 69.5337914),
                                          name: "Rann Retreat The Tent City")

    @Test func googlePlaceByNameIsPinnedByTheAppNotTheExtension() async throws {
        let short = try #require(URL(string: "https://maps.app.goo.gl/c9JVyBzMsbUo2eUH8"))
        let shared = try #require(URL(string: Self.rannShared))
        let pinned = try #require(URL(string: Self.rannPinned))
        // Share extension (no locator): the raw link goes to the app.
        let ext = await SharedDestinationResolver.resolve(text: nil, url: short, urlFollower: { _ in shared })
        #expect(ext == .empty)
        // App: the pin Google's page shows, not a name search.
        var asked: [URL] = []
        let app = await SharedDestinationResolver.resolve(
            text: nil, url: short,
            placeLocator: { asked.append($0); return pinned }, urlFollower: { _ in shared })
        #expect(asked == [shared])
        #expect(app == .waypoints([Self.rannPin]))
    }

    @Test func pickleYardIsPinnedOnGooglesPinNotTheMapCentre() async throws {
        // The second #325 link and what Google's page rewrote it to (checked
        // in a browser): the map centre @…,78.5389715 is ~270 m off the pin.
        let shared = try #require(URL(string:
            "https://maps.google.com/?q=The+Pickle+Yard+(Paddle+%26+Hustle)+%E2%80%93+Pickleball+Court+Hyderabad,+Plot+no.+4,+Road+No.+3,+near+Jain+Mandhir,+Lalwani+Nagar,+East+Anandbagh,+Ananatha+Saraswathi+Nagar,+Malkajgiri,+Hyderabad,+Telangana+500047&ftid=0x3bcb9be2b6b4a217:0x2926b61dfe95a43d&entry=gps"))
        let pinned = try #require(URL(string:
            "https://www.google.com/maps/place/The+Pickle+Yard+(Paddle+%26+Hustle)+%E2%80%93+Pickleball+Court+Hyderabad/@17.4605762,78.5389715,17z/data=!3m1!4b1!4m6!3m5!1s0x3bcb9be2b6b4a217:0x2926b61dfe95a43d!8m2!3d17.4605762!4d78.5415464!16s%2Fg%2F11ytq11s35?entry=ttu"))
        let app = await SharedDestinationResolver.resolve(text: nil, url: shared, placeLocator: { _ in pinned })
        #expect(app == .waypoints([ResolvedWaypoint(
            coordinate: CLLocationCoordinate2D(latitude: 17.4605762, longitude: 78.5415464),
            name: "The Pickle Yard (Paddle & Hustle) – Pickleball Court Hyderabad")]))
    }

    @Test func googlePlaceByIdIsPinnedByTheApp() async throws {
        let cid = try #require(URL(string: "https://maps.google.com/?cid=607062065950008689"))
        let pinned = try #require(URL(string: Self.rannPinned))
        let app = await SharedDestinationResolver.resolve(text: nil, url: cid, placeLocator: { _ in pinned })
        #expect(app == .waypoints([Self.rannPin]))
    }

    @Test func googlePlaceFallsBackToTheNameWhenThePageGivesNoPin() async throws {
        let shared = try #require(URL(string: Self.rannShared))
        let app = await SharedDestinationResolver.resolve(text: nil, url: shared, placeLocator: { _ in nil })
        #expect(app == .waypoints([ResolvedWaypoint(
            name: "RG6M 7GV Rann Retreat The Tent City, Dhordo, Gorewali, Gujarat 370510")]))
    }

    @Test func googlePlaceKeepsTheShareTextWhenNothingElseWorks() async throws {
        // The extension hands the app the raw link plus the share text. If the
        // app can't expand the link, or the page gives no pin for a link with
        // no name in it (?cid=), the text is still searched, as in build 2.
        let short = try #require(URL(string: "https://maps.app.goo.gl/c9JVyBzMsbUo2eUH8"))
        let cid = try #require(URL(string: "https://maps.google.com/?cid=607062065950008689"))
        let text = "Rann Retreat The Tent City\n\(short.absoluteString)"
        let noExpansion = await SharedDestinationResolver.resolve(
            text: text, url: short, placeLocator: { _ in nil }, urlFollower: { _ in nil })
        #expect(noExpansion == .searchHint("Rann Retreat The Tent City"))
        let noPin = await SharedDestinationResolver.resolve(
            text: text, url: short, placeLocator: { _ in nil }, urlFollower: { _ in cid })
        #expect(noPin == .searchHint("Rann Retreat The Tent City"))
    }

    @Test func onlyGooglePlacesWithoutCoordinatesAreLookedUp() throws {
        let lookedUp = [
            Self.rannShared,
            "https://maps.google.com/?cid=607062065950008689",
            "https://www.google.com/maps?q=The+Pickle+Yard&ftid=0x3bcb9be2b6b4a217:0x2926b61dfe95a43d",
        ]
        let notLookedUp = [
            Self.rannPinned,                                                    // has the pin
            "https://www.google.com/maps?q=10.0100135,76.365764&ftid=0x1:0x2",  // coordinates in q
            "https://www.google.com/maps?saddr=50.23,14.17&daddr=Prague&ftid=0x1:0x2",  // a route
            "https://www.google.com/maps?q=Cafe",                               // no place id
            "https://maps.apple.com/place?coordinate=50,14&name=X&cid=1",       // not Google
        ]
        for s in lookedUp { #expect(SharedDestinationResolver.isGooglePlaceByID(try #require(URL(string: s))), "\(s)") }
        for s in notLookedUp { #expect(!SharedDestinationResolver.isGooglePlaceByID(try #require(URL(string: s))), "\(s)") }
    }

    @Test func failedExpansionPreservesSearchHint() async throws {
        let url = try #require(URL(string: "https://maps.app.goo.gl/offline"))
        // Share extension: hands the link (and the text) to the app to retry.
        let ext = await SharedDestinationResolver.resolve(text: "Cafe\n\(url)", url: url, urlFollower: { _ in nil })
        #expect(ext == .empty)
        // App: still fails to expand, so the share text is searched.
        let app = await SharedDestinationResolver.resolve(
            text: "Cafe\n\(url)", url: url, placeLocator: { _ in nil }, urlFollower: { _ in nil })
        #expect(app == .searchHint("Cafe"))
        #expect(SharedDestinationResolver.unopenedMessage(url).contains("maps.app.goo.gl"))
        // An Apple short link too: the app may still get its coordinates, the name is a guess.
        let apple = try #require(URL(string: "https://maps.apple/p/abc"))
        let appleExt = await SharedDestinationResolver.resolve(text: "Cafe\n\(apple)", url: apple, urlFollower: { _ in nil })
        #expect(appleExt == .empty)
    }

    @Test func googlePinFromAnotherPlaceIsIgnored() async throws {
        // The rewritten URL names the place it shows (`!1s<ftid>`); a pin for
        // any other place falls back to the name search.
        let shared = try #require(URL(string: Self.rannShared))
        let other = try #require(URL(string: Self.rannPinned.replacingOccurrences(
            of: "0x86cb7bb8d90a571", with: "0x2926b61dfe95a43d")))
        let app = await SharedDestinationResolver.resolve(text: nil, url: shared, placeLocator: { _ in other })
        #expect(app == .waypoints([ResolvedWaypoint(
            name: "RG6M 7GV Rann Retreat The Tent City, Dhordo, Gorewali, Gujarat 370510")]))
    }

    @Test func aReplayedShareWaitsWhileAPlanIsOpen() {
        #expect(AppStatus.parksShare(rideActive: true, replay: false, hasPlan: false))
        #expect(AppStatus.parksShare(rideActive: false, replay: true, hasPlan: true))
        #expect(!AppStatus.parksShare(rideActive: false, replay: true, hasPlan: false))
        #expect(!AppStatus.parksShare(rideActive: false, replay: false, hasPlan: true))   // a new share replaces it
    }
}
