//
//  OSMPlaceSearchTests.swift
//  TripperDashPPTests
//
//  #267 — Photon (OpenStreetMap) search results decoded into destinations.
//  The fixture is a trimmed real Photon response (Honnavar, Karnataka).
//

import Testing
import Foundation
@testable import TripperDashPP

@MainActor
struct OSMPlaceSearchTests {

    private let json = """
    {"type":"FeatureCollection","features":[
     {"type":"Feature","geometry":{"type":"Point","coordinates":[74.44693,14.244209]},
      "properties":{"osm_type":"N","osm_id":1,"name":"Lopez Paradise Homestay","street":"NH66",
       "city":"Honnavar","state":"Karnataka","country":"India","extent":[74.4,14.3,74.5,14.2]}},
     {"type":"Feature","geometry":{"type":"Point","coordinates":[74.44693,14.244209]},
      "properties":{"osm_type":"W","osm_id":2,"name":"Lopez Paradise Homestay","street":"NH66",
       "city":"Honnavar","state":"Karnataka","country":"India"}},
     {"type":"Feature","geometry":{"type":"Point","coordinates":[74.48,14.09]},
      "properties":{"street":"Bailuru Road","housenumber":"12","county":"Bhatkal taluk","country":"India"}},
     {"type":"Feature","geometry":{"type":"Point","coordinates":[74.5,14.1]},
      "properties":{"osm_type":"N","osm_id":3,"country":"India"}},
     {"type":"Feature","geometry":{"type":"Point","coordinates":[74.46,14.28]},
      "properties":{"name":"Beach Shack","housenumber":"7","city":"Honnavar","country":"India"}},
     {"type":"Feature","geometry":{"type":"Point","coordinates":[74.47,14.29]},
      "properties":{"housenumber":"9","country":"India"}}
    ]}
    """

    @Test func decodesNamedPlaceWithAddressAndLonLatOrder() throws {
        let d = try LocalSearchService.photonDestinations(Data(json.utf8))
        #expect(d.first?.name == "Lopez Paradise Homestay")
        #expect(d.first?.addressLine == "NH66, Honnavar, Karnataka, India")
        #expect(abs((d.first?.coordinate.latitude ?? 0) - 14.244209) < 1e-9)
        #expect(abs((d.first?.coordinate.longitude ?? 0) - 74.44693) < 1e-9)
    }

    @Test func dropsRepeatsAndNamelessHitsAndNamesAddressOnlyHits() throws {
        let d = try LocalSearchService.photonDestinations(Data(json.utf8))
        // node + building of one place collapse; a hit with no name and no
        // street is dropped; an address-only hit is named by its street.
        // A house number without a street names nothing and adds nothing.
        #expect(d.map(\.name) == ["Lopez Paradise Homestay", "Bailuru Road 12", "Beach Shack"])
        try #require(d.count == 3)
        #expect(d[1].addressLine == "Bhatkal taluk, India")
        #expect(d[2].addressLine == "Honnavar, India")
    }

    @Test func emptyOrOddResponseGivesNoResults() throws {
        #expect(try LocalSearchService.photonDestinations(Data(#"{"features":[]}"#.utf8)).isEmpty)
        #expect(try LocalSearchService.photonDestinations(Data(#"{"message":"x"}"#.utf8)).isEmpty)
    }
}
