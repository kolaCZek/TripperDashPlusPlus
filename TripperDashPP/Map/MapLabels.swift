//
//  MapLabels.swift
//  TripperDashPP
//
//  Names and road numbers of the Rider map style. They are not part of the map
//  bitmap: `MapFrame.drawMapLabels` puts them on the finished frame, upright
//  whichever way the map is turned.
//

import CoreGraphics
import CoreLocation
import Foundation

nonisolated struct MapLabel: Hashable, Sendable {
    nonisolated enum Kind: Sendable { case place, ref, street }

    var kind: Kind
    var text: String
    var latitude: Double
    var longitude: Double
    /// Lower goes first.
    var rank: Int

    var coordinate: CLLocationCoordinate2D { CLLocationCoordinate2D(latitude: latitude, longitude: longitude) }

    /// Everything worth naming in one source tile.
    static func all(in tile: VectorTile, z: Int, x: Int, y: Int) -> [MapLabel] {
        var out: [MapLabel] = []
        func add(_ kind: Kind, _ text: String, rank: Int, at p: SIMD2<Int32>, extent: Int) {
            let c = WebMercator.coordinate(forTile: Double(x) + Double(p.x) / Double(extent),
                                           y: Double(y) + Double(p.y) / Double(extent), zoom: z)
            out.append(MapLabel(kind: kind, text: text, latitude: c.latitude, longitude: c.longitude, rank: rank))
        }
        if let layer = tile.layers["place_labels"] {
            for f in layer.features {
                guard let name = f.tags["name"], !name.isEmpty, let p = f.parts.first?.first,
                      let rank = placeRank(f.tags["kind"] ?? "") else { continue }
                add(.place, name, rank: rank, at: p, extent: layer.extent)
            }
        }
        if let layer = tile.layers["street_labels"] {
            // The longest stretch of a road carries its name, others only far from it.
            let roads = layer.features.compactMap { f -> (tags: [String: String], at: SIMD2<Int32>, length: Double)? in
                guard f.type == 2, let part = f.parts.max(by: { $0.count < $1.count }), part.count > 1 else { return nil }
                return (f.tags, part[part.count / 2], length(part))
            }.sorted { $0.length > $1.length }
            let gap = Double(layer.extent) / 5           // ~300 m at z=14
            var taken: [String: [SIMD2<Int32>]] = [:]
            func isFar(_ text: String, _ p: SIMD2<Int32>) -> Bool {
                guard !(taken[text] ?? []).contains(where: { distance($0, p) < gap }) else { return false }
                taken[text, default: []].append(p)
                return true
            }
            for road in roads {
                guard let line = VectorTilePaths.Line(rawValue: road.tags["kind"] ?? ""), line.isRoad,
                      let order = VectorTilePaths.Line.allCases.firstIndex(of: line) else { continue }
                let rank = VectorTilePaths.Line.allCases.count - order
                if line.hasNumber, let ref = road.tags["ref"]?.split(whereSeparator: { $0 == ";" || $0.isNewline }).first,
                   ref.count <= 10, isFar("#\(ref)", road.at) {
                    add(.ref, String(ref), rank: rank, at: road.at, extent: layer.extent)
                }
                if line != .track, line != .service, let name = road.tags["name"], !name.isEmpty, isFar(name, road.at) {
                    add(.street, name, rank: rank, at: road.at, extent: layer.extent)
                }
            }
        }
        return out
    }

    private static func placeRank(_ kind: String) -> Int? {
        switch kind {
        case "capital", "state_capital", "city": return 0
        case "town": return 1
        case "village": return 2
        case "hamlet", "suburb": return 3
        case "quarter", "neighbourhood", "locality", "island": return 4
        default: return nil
        }
    }

    private static func distance(_ a: SIMD2<Int32>, _ b: SIMD2<Int32>) -> Double {
        hypot(Double(a.x) - Double(b.x), Double(a.y) - Double(b.y))
    }

    private static func length(_ part: [SIMD2<Int32>]) -> Double {
        zip(part, part.dropFirst()).reduce(0) { $0 + distance($1.0, $1.1) }
    }
}

/// Which names the frame shows, and where.
nonisolated enum MapLabelLayout {
    nonisolated struct Candidate: Sendable {
        var label: MapLabel
        var rect: CGRect
    }

    static let limit = 6
    static func limit(of kind: MapLabel.Kind) -> Int { kind == .street ? 3 : 2 }

    /// `candidates` best first. Those `shown` in the last frame stay before
    /// any new one comes in, or names would swap places all the time.
    /// `isFree` says whether the frame has room there (and whether the name is
    /// already shown, which may get a bit closer to things).
    static func choose(_ candidates: [Candidate], shown: Set<MapLabel>,
                       isFree: (CGRect, _ shown: Bool) -> Bool) -> [Candidate] {
        var out: [Candidate] = []
        for keep in [true, false] {
            for c in candidates where shown.contains(c.label) == keep {
                guard out.count < limit else { return out }
                let sameKind = out.filter { $0.label.kind == c.label.kind }.count
                let clash = out.contains {
                    $0.label.text == c.label.text || $0.rect.insetBy(dx: -4, dy: -2).intersects(c.rect)
                }
                guard sameKind < limit(of: c.label.kind), !clash, isFree(c.rect, keep) else { continue }
                out.append(c)
            }
        }
        return out
    }

    /// Where a name can go, best first (`choose` takes the first with room):
    /// its own spot, or when map markers cover it right below them, else right
    /// above (Y down). A name already `moved` goes home only once the markers
    /// are clear of it, or it would jump back and forth.
    static func spots(_ rect: CGRect, markers: [CGRect], moved: Bool) -> [CGRect] {
        let near = rect.insetBy(dx: -markerGap, dy: -markerGap)
        let hit = markers.filter { $0.intersects(near) }.reduce(CGRect.null) { $0.union($1) }
        guard !hit.isNull else { return [rect] }
        let aside = [rect.offsetBy(dx: 0, dy: (hit.maxY + markerGap + 1).rounded(.up) - rect.minY),
                     rect.offsetBy(dx: 0, dy: (hit.minY - markerGap - 1).rounded(.down) - rect.maxY)]
        return moved ? aside + [rect] : [rect] + aside
    }

    /// How far a new name keeps from a marker.
    static let markerGap: CGFloat = 4

    /// The part of the line a–b inside `rect`; nil = it doesn't touch it.
    static func clip(_ a: CGPoint, _ b: CGPoint, to rect: CGRect) -> (CGPoint, CGPoint)? {
        var from: CGFloat = 0, to: CGFloat = 1
        let dx = b.x - a.x, dy = b.y - a.y
        for (d, near, far) in [(dx, rect.minX - a.x, rect.maxX - a.x), (dy, rect.minY - a.y, rect.maxY - a.y)] {
            if d == 0 {
                if near > 0 || far < 0 { return nil }
            } else {
                from = max(from, min(near / d, far / d))
                to = min(to, max(near / d, far / d))
            }
        }
        guard from <= to else { return nil }
        return (CGPoint(x: a.x + dx * from, y: a.y + dy * from), CGPoint(x: a.x + dx * to, y: a.y + dy * to))
    }
}
