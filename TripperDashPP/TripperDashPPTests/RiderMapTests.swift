//
//  RiderMapTests.swift
//  TripperDashPPTests
//
//  The Rider map style: reading vector tiles, drawing them, placing names.
//

import CoreGraphics
import CoreLocation
import Foundation
import Testing
@testable import TripperDashPP

/// Writes the few parts of a vector tile the tests need.
private enum MVT {
    static func varint(_ value: Int) -> [UInt8] {
        var v = UInt64(value), out: [UInt8] = []
        repeat { out.append(UInt8(v & 0x7F) | (v > 0x7F ? 0x80 : 0)); v >>= 7 } while v > 0
        return out
    }
    static func field(_ number: Int, _ body: [UInt8]) -> [UInt8] { varint(number << 3 | 2) + varint(body.count) + body }
    static func field(_ number: Int, _ value: Int) -> [UInt8] { varint(number << 3) + varint(value) }
    static func zigzag(_ v: Int) -> Int { v < 0 ? -2 * v - 1 : 2 * v }

    /// One line, polygon ring or point; tags are text, "true" and "false" are Bools.
    static func layer(_ name: String, extent: Int = 4096,
                      _ features: [(type: Int, tags: [(String, String)], points: [(Int, Int)])]) -> [UInt8] {
        var keys: [String] = [], values: [String] = [], body = field(1, Array(name.utf8))
        for f in features {
            var tags: [UInt8] = []
            for (k, v) in f.tags {
                if !keys.contains(k) { keys.append(k) }
                if !values.contains(v) { values.append(v) }
                tags += varint(keys.firstIndex(of: k)!) + varint(values.firstIndex(of: v)!)
            }
            var geometry: [UInt8] = [], at = (0, 0)
            for (i, p) in f.points.enumerated() {
                if i == 0 { geometry += varint(1 << 3 | 1) }
                if i == 1 { geometry += varint((f.points.count - 1) << 3 | 2) }
                geometry += varint(zigzag(p.0 - at.0)) + varint(zigzag(p.1 - at.1))
                at = p
            }
            if f.type == 3 { geometry += varint(1 << 3 | 7) }
            body += field(2, field(2, tags) + field(3, f.type) + field(4, geometry))
        }
        for k in keys { body += field(3, Array(k.utf8)) }
        for v in values {
            body += field(4, v == "true" || v == "false" ? field(7, v == "true" ? 1 : 0) : field(1, Array(v.utf8)))
        }
        return field(3, body + field(5, extent))
    }
}

struct VectorTileTests {
    private let road = MVT.layer("streets", extent: 2048, [
        (2, [("kind", "primary"), ("bridge", "true")], [(-10, 5), (100, 5), (100, 300)]),
    ])

    @Test func readsLinesTagsAndExtent() throws {
        let tile = try #require(VectorTile(Data(road), layers: ["streets"]))
        let layer = try #require(tile.layers["streets"])
        #expect(layer.extent == 2048)
        #expect(layer.features.count == 1)
        #expect(layer.features[0].tags == ["kind": "primary", "bridge": "true"])
        #expect(layer.features[0].parts == [[SIMD2(-10, 5), SIMD2(100, 5), SIMD2(100, 300)]])
    }

    @Test func skipsTagsNobodyReads() throws {
        let tagged = MVT.layer("streets", [(2, [("surface", "asphalt"), ("kind", "track"), ("bicycle", "true")], [(0, 0), (9, 9)])])
        let tile = try #require(VectorTile(Data(tagged), layers: ["streets"]))
        #expect(tile.layers["streets"]?.features.map(\.tags) == [["kind": "track"]])
    }

    @Test func skipsLayersNobodyAskedFor() throws {
        let tile = try #require(VectorTile(Data(road + MVT.layer("buildings", [])), layers: ["streets"]))
        #expect(Set(tile.layers.keys) == ["streets"])
    }

    @Test func nothingIsAnEmptyTile() {
        #expect(VectorTile(Data(), layers: ["streets"])?.layers.isEmpty == true)
    }

    @Test func pointsFarOffTheTileAreBroken() {
        func tile(_ x: Int) -> VectorTile? {
            VectorTile(Data(MVT.layer("streets", [(2, [("kind", "track")], [(0, 0), (x, 0)])])), layers: ["streets"])
        }
        #expect(tile(4200) != nil && tile(1_000_000) == nil)
    }

    /// A download cut short, or rubbish: no map, never a crash.
    @Test func brokenBytesAreNoTile() {
        for n in 1..<road.count { #expect(VectorTile(Data(road.prefix(n)), layers: ["streets"]) == nil) }
        for i in road.indices {
            for byte in [0x00, 0x7F, 0x80, 0xFF] as [UInt8] {
                var bytes = road
                bytes[i] = byte
                _ = VectorTilePaths(Data(bytes), z: 14, x: 0, y: 0)
            }
        }
    }
}

/// Rider's smaller night roads are grey and the big ones orange or yellow, so a
/// line has to stand out from its own outline. The roads have dark outlines too,
/// so an alternative must also be blue, not another grey.
struct NightRouteLineTests {
    private func luminance(_ c: CGColor) throws -> Double {
        let parts = try #require(c.components)
        try #require(parts.count == 4)
        let rgb = parts.prefix(3).map { v -> Double in
            let mixed = Double(v) * Double(parts[3])   // on black
            return mixed <= 0.03928 ? mixed / 12.92 : pow((mixed + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * rgb[0] + 0.7152 * rgb[1] + 0.0722 * rgb[2]
    }

    private func contrast(_ a: Double, _ b: Double) -> Double { (max(a, b) + 0.05) / (min(a, b) + 0.05) }

    @Test func linesStandOutFromTheirOutline() throws {
        let night = MapStyle(palette: .dark, look: .rider)
        let alternative = try luminance(night.alternativeLineColor)
        let alternativeCasing = try luminance(#require(night.alternativeCasingColor))
        #expect(contrast(alternative, alternativeCasing) > 4.5)
        let rgb = try #require(night.alternativeLineColor.components)
        #expect(rgb[2] - rgb[0] > 0.2)
        // The route casing is translucent: worst case on black ground.
        let ridden = try luminance(night.traveledLineColor), riddenCasing = try luminance(night.routeCasingColor)
        #expect(contrast(ridden, riddenCasing) > 4.5)
    }
}

struct VectorMapPainterTests {
    /// 256 px of `draw` on `background`, as RGB at a point.
    private func bitmap(_ background: CGColor, _ draw: (CGContext) -> Void = { _ in }) throws -> (Int, Int) -> Int {
        let ctx = try #require(CGContext(data: nil, width: 256, height: 256, bitsPerComponent: 8, bytesPerRow: 1024,
                                         space: CGColorSpaceCreateDeviceRGB(),
                                         bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        ctx.setFillColor(background)
        ctx.fill(CGRect(x: 0, y: 0, width: 256, height: 256))
        ctx.translateBy(x: 0, y: 256)
        ctx.scaleBy(x: 1, y: -1)
        draw(ctx)
        let data = try #require(ctx.data).assumingMemoryBound(to: UInt8.self)
        let pixels = Array(UnsafeBufferPointer(start: data, count: 1024 * 256))
        return { x, y in
            let i = y * 1024 + x * 4
            return Int(pixels[i]) << 16 | Int(pixels[i + 1]) << 8 | Int(pixels[i + 2])
        }
    }

    /// One source tile across the bitmap.
    private func paint(_ bytes: [UInt8]) throws -> (Int, Int) -> Int {
        let paths = try #require(VectorTilePaths(Data(bytes), z: 14, x: 0, y: 0))
        return try bitmap(VectorMapPainter.land(.light)) { ctx in
            VectorMapPainter.draw([(CGRect(x: 0, y: 0, width: 256, height: 256), paths)], zoom: 16, palette: .light, into: ctx)
        }
    }

    /// The colour as a bitmap has it (`VectorMapPainter.rgb`).
    private func drawn(_ hex: Int) throws -> Int { try bitmap(VectorMapPainter.rgb(hex))(128, 128) }

    private func across(_ kind: String, _ tags: [(String, String)] = []) -> (type: Int, tags: [(String, String)], points: [(Int, Int)]) {
        (2, [("kind", kind)] + tags, [(-100, 2048), (4196, 2048)])
    }
    private func down(_ kind: String, _ tags: [(String, String)] = []) -> (type: Int, tags: [(String, String)], points: [(Int, Int)]) {
        (2, [("kind", kind)] + tags, [(2048, -100), (2048, 4196)])
    }

    @Test func aRoadHasItsColourAndAnOutline() throws {
        let at = try paint(MVT.layer("streets", [across("primary")]))
        let primary = try drawn(VectorMapPainter.hex(of: .primary, .light)), outline = try drawn(0x8A8478), land = try drawn(0xF4F1EA)
        #expect(at(60, 128) == primary)
        #expect(at(0, 128) == primary)                                        // up to the tile's edge
        #expect(at(60, 118) == outline)
        #expect(at(60, 60) == land)
    }

    /// A slip road is drawn narrower, a siding not at all.
    @Test func slipRoadsAndSidingsAreKnown() throws {
        let streets = MVT.layer("streets", [across("motorway", [("link", "true")]), across("rail", [("service", "yard")])])
        let paths = try #require(VectorTilePaths(Data(streets), z: 14, x: 0, y: 0))
        #expect(Set(paths.lines.keys) == [VectorTilePaths.Stroke(line: .motorway, link: true)])
    }

    @Test func yGoesDown() throws {
        let at = try paint(MVT.layer("water_polygons", [(3, [("kind", "water")], [(0, 0), (4096, 0), (4096, 1024), (0, 1024)])]))
        let water = try drawn(0x8FC3E8), land = try drawn(0xF4F1EA)
        #expect(at(128, 20) == water)
        #expect(at(128, 200) == land)
    }

    @Test func mixIsHalfway() {
        #expect(VectorMapPainter.mix(0xE8743B, 0xF4F1EA) == 0xEEB292)
        #expect(VectorMapPainter.mix(0x000000, 0xFFFFFF) == 0x7F7F7F)
    }

    /// Where they cross, a bridge runs over the bigger road and a tunnel under the smaller one.
    @Test func bridgesGoOverAndTunnelsUnder() throws {
        let secondary = try drawn(VectorMapPainter.hex(of: .secondary, .light)), outline = try drawn(0x8A8478)
        let railway = try drawn(VectorMapPainter.hex(of: .rail, .light)), paleMotorway = try drawn(0xEEB292)
        let rail = try paint(MVT.layer("streets", [down("rail", [("bridge", "true")]), across("motorway")]))
        #expect(rail(128, 128) == railway)
        let bridge = try paint(MVT.layer("streets", [down("secondary", [("bridge", "true")]), across("motorway")]))
        #expect(bridge(128, 128) == secondary)
        #expect(bridge(119, 128) == outline)                                  // its outline cuts the motorway
        let tunnel = try paint(MVT.layer("streets", [down("secondary"), across("motorway", [("tunnel", "true")])]))
        #expect(tunnel(128, 128) == secondary)
        #expect(tunnel(60, 128) == paleMotorway)
    }
}

struct MapLabelTests {
    @Test func aTileNamesItsPlacesAndRoads() throws {
        let line = [(100, 100), (2000, 100), (3900, 100)]
        let bytes = MVT.layer("place_labels", [(1, [("kind", "town"), ("name", "Slaný")], [(2048, 2048)]),
                                               (1, [("kind", "farm"), ("name", "Nowhere")], [(10, 10)])])
            + MVT.layer("street_labels", [
                (2, [("kind", "secondary"), ("name", "Pražská"), ("ref", "118;16")], line),
                (2, [("kind", "secondary"), ("name", "Pražská"), ("ref", "118")], [(1900, 120), (2000, 120), (2100, 120)]),
                (2, [("kind", "service"), ("name", "Yard"), ("ref", "7")], line),
            ])
        let tile = try #require(VectorTile(Data(bytes), layers: VectorTilePaths.layers))
        let labels = MapLabel.all(in: tile, z: 14, x: 8833, y: 5540)
        #expect(labels.map(\.text) == ["Slaný", "118", "Pražská"])
        #expect(labels.map(\.kind) == [.place, .ref, .street])
        #expect(abs(labels[0].latitude - 50.22) < 0.02 && abs(labels[0].longitude - 14.09) < 0.02)
    }

    private func candidate(_ text: String, _ kind: MapLabel.Kind = .street, x: CGFloat) -> MapLabelLayout.Candidate {
        .init(label: MapLabel(kind: kind, text: text, latitude: 50, longitude: Double(x), rank: 1),
              rect: CGRect(x: x, y: 0, width: 40, height: 18))
    }

    @Test func namesNeverOverlapOrRepeat() {
        let all = [candidate("A", x: 0), candidate("B", x: 30), candidate("A", x: 100), candidate("C", x: 200)]
        let out = MapLabelLayout.choose(all, shown: []) { _, _ in true }
        #expect(out.map(\.label.text) == ["A", "C"])
    }

    @Test func aShownNameStaysAheadOfABetterOne() {
        let old = candidate("Old", x: 30), better = candidate("Better", x: 0)
        #expect(MapLabelLayout.choose([better, old], shown: []) { _, _ in true }.map(\.label.text) == ["Better"])
        #expect(MapLabelLayout.choose([better, old], shown: [old.label]) { _, _ in true }.map(\.label.text) == ["Old"])
        // Until there is no room for it.
        #expect(MapLabelLayout.choose([better, old], shown: [old.label]) { r, _ in r.minX < 20 }.map(\.label.text) == ["Better"])
    }

    /// A level crossing in the middle of a village must not hide its name.
    @Test func aPlaceMovesOffAMarker() {
        let village = candidate("Zvoleněves", .place, x: 100)            // y 0...18
        let sign = CGRect(x: 110, y: -20, width: 40, height: 40)
        let spots = MapLabelLayout.spots(village.rect, markers: [sign], moved: false)
        #expect(spots.map(\.minY) == [0, 25, -43])
        func shown(besides other: CGRect? = nil) -> [CGFloat] {
            let boxes = [sign] + (other.map { [$0] } ?? [])
            return MapLabelLayout.choose(spots.map { .init(label: village.label, rect: $0) }, shown: []) { r, _ in
                !boxes.contains { $0.intersects(r) }
            }.map(\.rect.minY)
        }
        #expect(shown() == [25])                                                       // below, and only once
        #expect(shown(besides: CGRect(x: 90, y: 30, width: 60, height: 9)) == [-43])   // no room there: above
        // Moved once, it doesn't jump back while the sign is still there.
        #expect(MapLabelLayout.spots(village.rect, markers: [sign], moved: true).map(\.minY) == [25, -43, 0])
        let away = sign.offsetBy(dx: 60, dy: 0)
        #expect(MapLabelLayout.spots(village.rect, markers: [away], moved: true) == [village.rect])
        // Two signs on one spot: clear of both.
        #expect(MapLabelLayout.spots(village.rect, markers: [sign, sign.offsetBy(dx: 0, dy: 10)], moved: false).map(\.minY) == [0, 35, -43])
    }

    @Test func onlyAFewNamesAtOnce() {
        let kinds: [MapLabel.Kind] = [.street, .place, .ref]
        let all = (0..<30).map { candidate("\($0)", kinds[$0 % 3], x: CGFloat($0) * 100) }
        let out = MapLabelLayout.choose(all, shown: []) { _, _ in true }
        #expect(out.count == MapLabelLayout.limit)
        for kind in kinds { #expect(out.filter { $0.label.kind == kind }.count <= MapLabelLayout.limit(of: kind)) }
    }

    @Test func aLineIsClippedToTheBox() throws {
        let box = CGRect(x: 0, y: 0, width: 10, height: 10)
        let through = try #require(MapLabelLayout.clip(CGPoint(x: -1000, y: 5), CGPoint(x: 1000, y: 5), to: box))
        #expect(abs(through.0.x) < 0.001 && abs(through.1.x - 10) < 0.001)
        #expect(MapLabelLayout.clip(CGPoint(x: -5, y: 8), CGPoint(x: 8, y: 25), to: box) == nil)   // past the corner
        #expect(MapLabelLayout.clip(CGPoint(x: 20, y: -5), CGPoint(x: 20, y: 15), to: box) == nil)
    }
}

struct RiderStyleTests {
    private let rider = MapStyle(palette: .dark, look: .rider)

    @Test func riderIsTheDefault() {
        #expect(MapLook.allCases.map(\.label) == ["Rider", "OSM", "Terrain"])
        #expect(MapLook(saved: nil) == .rider)                  // settings from before 2.0
        #expect(MapLook(saved: "fromTheFuture") == .rider)
        #expect(MapLook(saved: "terrain") == .terrain)
        #expect(MapLook.allCases.filter(\.hasOwnServer) == [.rider, .terrain])
    }

    @Test func dashZoomMovesTheWholeRangeCloserOrFarther() {
        typealias Zoom = MapStyleSettings.DashZoom
        #expect(Zoom.allCases.map(\.label) == ["Far", "Normal", "Closer", "Closest"])
        #expect(Zoom(saved: nil) == .normal)                    // settings from before 2.1
        #expect(Zoom(saved: "fromTheFuture") == .normal)
        #expect(Zoom(saved: "closest") == .closest)
        for speedZoom in [0.8, 1.2, 1.446, 2.0] as [CGFloat] {  // motorway … standing
            #expect(Zoom.normal.applied(to: speedZoom) == speedZoom)
            let all = Zoom.allCases.map { $0.applied(to: speedZoom) }
            #expect(zip(all, all.dropFirst()).allSatisfy { $0 <= $1 })
            // Below the coarse layer's edge the map would be blurred.
            #expect(all[0] >= 0.8)
        }
        #expect(Zoom.far.applied(to: 2) == 1.4)
        #expect(Zoom.far.applied(to: 0.8) == 0.8)
    }

    @MainActor @Test func dashZoomIsSaved() {
        let key = "mapStyleSettings.v1"
        let saved = UserDefaults.standard.data(forKey: key)
        defer {
            if let saved { UserDefaults.standard.set(saved, forKey: key) }
            else { UserDefaults.standard.removeObject(forKey: key) }
        }
        MapStyleSettings().dashZoom = .closest                  // persists
        #expect(MapStyleSettings().dashZoom == .closest)
    }

    /// The same width of land on the dash from 50° to the equator.
    @Test func theMapIsAsWideInIndiaAsInPrague() {
        let prague = WebMercator.metersPerPixel(latitude: 50, zoom: 15)
        for latitude in [45.5, 28.6, 13, 0, -33.9] {
            let width = WebMercator.metersPerPixel(latitude: latitude, zoom: 15) / Double(MapViewSource.latitudeZoom(latitude))
            #expect(abs(width / prague - 1) < 1e-6)
        }
        #expect(abs(MapViewSource.latitudeZoom(13) - 1.516) < 0.001)
        for latitude in [50, 59.9, 71, -60] { #expect(abs(MapViewSource.latitudeZoom(latitude) - 1) < 1e-9) }
    }

    /// Shown z=16 tile (35333, 22161) lies in z=14 tile (8833, 5540).
    @Test func aSourceTileLandsUnderItsShownTiles() {
        let shown = (x: 35333, y: 22161), offset = CGPoint(x: -100, y: 40)
        let source = RouteTileCache.sourceTile(x: shown.x, y: shown.y, shift: 2)
        #expect(source == TileXY(x: 8833, y: 5540))
        let rect = RouteTileCache.sourceRect(source, shift: 2, tlx: 35330, tly: 22160, offset: offset)
        #expect(rect == CGRect(x: -100 + 2 * 256, y: 40, width: 1024, height: 1024))
        #expect(RouteTileCache.sourceTile(x: -1, y: 3, shift: 2) == TileXY(x: -1, y: 0))
        // Same zoom: as it always was.
        #expect(RouteTileCache.sourceRect(TileXY(x: 7, y: 9), shift: 0, tlx: 5, tly: 9, offset: .zero)
            == CGRect(x: 512, y: 0, width: 256, height: 256))
    }

    /// No signal right after the update: the tiles from the version before
    /// are better than an empty Rider map.
    @Test func withoutSignalTheMapOnTheDiskWins() async {
        let place = CLLocationCoordinate2D(latitude: 50.23, longitude: 14.09)
        let dead = OSMTileFetcher(maxRetries: 0, loader: { _ in throw URLError(.notConnectedToInternet) })
        func down(was: Bool, rider: Bool, osm: Bool) async -> Bool {
            await OSMTileFetcher.ownServerIsDown(.rider, was: was, near: place, own: dead, osm: dead) { style, z, x, y in
                style.look == .rider ? rider && (z, x, y) == (14, 8833, 5540) : osm && (z, x >> 1, y >> 1) == (15, 8833, 5540)
            }
        }
        let onlyOSM = await down(was: false, rider: false, osm: true)
        let both = await down(was: false, rider: true, osm: true)
        let none = await down(was: false, rider: false, osm: false)
        let stays = await down(was: true, rider: true, osm: true)
        let onlyRider = await down(was: true, rider: true, osm: false)
        #expect(onlyOSM && !both && !none && stays && !onlyRider)
    }

    @Test func aTileTheAppCantReadIsNoTile() async {
        let broken = OSMTileFetcher(maxRetries: 0, loader: { url in
            (Data([0x1A, 0x7F]), HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        })
        let answers = await broken.answers(style: rider, z: 14, x: 1, y: 1)
        #expect(!answers)
    }

    /// The check after the download reads the tile; drawing it must not read it again.
    @Test func aDownloadedTileIsReadOnce() async {
        let good = Data(MVT.layer("streets", [(2, [("kind", "track")], [(0, 0), (9, 9)])])), rubbish = Data([0x1A, 0x7F])
        let fetcher = OSMTileFetcher(maxRetries: 0, loader: { url in
            (good, HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        })
        let answers = await fetcher.answers(style: rider, z: 14, x: 2, y: 3)
        #expect(answers)
        #expect(VectorTilePaths.cached(z: 14, x: 2, y: 3, data: rubbish) != nil)
        // A new download is checked itself, not the tile kept from before.
        #expect(VectorTilePaths.load(z: 14, x: 2, y: 3, data: rubbish) == nil)
    }

    @Test func riderHasItsOwnTiles() {
        #expect(rider.tileCacheNamespace == "shortbread")
        #expect(OSMTileFetcher.serving(rider) === OSMTileFetcher.shortbread)
        #expect([13, 15, 16].map(rider.sourceZoom(for:)) == [13, 14, 14])
        #expect(MapStyle.light.sourceZoom(for: 16) == 16)
        #expect(rider.colorTransform == nil)
    }
}
