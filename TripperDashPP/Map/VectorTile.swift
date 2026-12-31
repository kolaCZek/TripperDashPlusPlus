//
//  VectorTile.swift
//  TripperDashPP
//
//  Reads a Mapbox Vector Tile (protobuf), only the layers and tags asked for: a
//  city tile is mostly house numbers and shops the dash never draws.
//  https://github.com/mapbox/vector-tile-spec/tree/master/2.1
//

import Foundation

nonisolated struct VectorTile: Sendable {
    nonisolated struct Feature: Sendable {
        /// 1 point, 2 line, 3 polygon.
        var type = 0
        /// Text and true / false values; numbers are left out.
        var tags: [String: String] = [:]
        /// Lines or rings in tile units, y down.
        var parts: [[SIMD2<Int32>]] = []
    }

    nonisolated struct Layer: Sendable {
        var extent = 4096
        var features: [Feature] = []
    }

    private(set) var layers: [String: Layer] = [:]

    /// nil for anything that isn't a whole, valid tile. No bytes = a tile
    /// with nothing in it.
    init?(_ data: Data, layers wanted: Set<String>, tags: Set<String> = VectorTilePaths.tags) {
        let bytes = [UInt8](data)
        var tile = Reader(bytes, 0..<bytes.count)
        while let field = tile.next() {
            guard field.number == 3, let body = field.body else { continue }
            var name = "", scan = Reader(bytes, body)
            while let f = scan.next() {
                if f.number == 1, let b = f.body { name = Self.text(bytes, b); break }
            }
            guard !scan.failed else { return nil }
            guard wanted.contains(name) else { continue }
            guard let layer = Self.layer(bytes, body, tags: tags) else { return nil }
            layers[name] = layer
        }
        guard !tile.failed else { return nil }
    }

    private static func layer(_ bytes: [UInt8], _ range: Range<Int>, tags: Set<String>) -> Layer? {
        var layer = Layer(), keys: [String] = [], values: [String?] = [], features: [Range<Int>] = []
        var r = Reader(bytes, range)
        while let f = r.next() {
            switch (f.number, f.body) {
            case (2, let b?): features.append(b)
            case (3, let b?): keys.append(text(bytes, b))
            case (4, let b?):
                var value: String?, v = Reader(bytes, b)
                while let f = v.next() {
                    if f.number == 1, let b = f.body { value = text(bytes, b) }
                    if f.number == 7, f.body == nil { value = f.value == 0 ? "false" : "true" }
                }
                guard !v.failed else { return nil }
                values.append(value)
            case (5, nil):
                guard (1...65_536).contains(f.value) else { return nil }
                layer.extent = Int(f.value)
            default: break
            }
        }
        guard !r.failed else { return nil }
        layer.features.reserveCapacity(features.count)
        let wanted = keys.map(tags.contains)
        for range in features {
            var feature = Feature(), r = Reader(bytes, range)
            while let f = r.next() {
                switch (f.number, f.body) {
                case (2, let b?):
                    var t = Reader(bytes, b)
                    while !t.atEnd {
                        guard let k = t.varint(), let v = t.varint(),
                              k < UInt64(keys.count), v < UInt64(values.count) else { return nil }
                        if wanted[Int(k)], let value = values[Int(v)] { feature.tags[keys[Int(k)]] = value }
                    }
                case (3, nil): feature.type = Int(truncatingIfNeeded: f.value)
                case (4, let b?):
                    guard let parts = geometry(bytes, b, extent: layer.extent) else { return nil }
                    feature.parts = parts
                default: break
                }
            }
            guard !r.failed else { return nil }
            layer.features.append(feature)
        }
        return layer
    }

    private static func geometry(_ bytes: [UInt8], _ range: Range<Int>, extent: Int) -> [[SIMD2<Int32>]]? {
        // Tiles reach a little over their edge; miles away is a broken one.
        let limit = Int32(extent * 8)

        var parts: [[SIMD2<Int32>]] = [], part: [SIMD2<Int32>] = [], at = SIMD2<Int32>(0, 0)
        var r = Reader(bytes, range)
        while !r.atEnd {
            guard let command = r.varint() else { return nil }
            switch command & 7 {
            case 1, 2:
                // A lying count runs out of bytes and ends in nil.
                for _ in 0..<(command >> 3) {
                    guard let dx = r.varint(), let dy = r.varint() else { return nil }
                    at = at &+ SIMD2(zigzag(dx), zigzag(dy))
                    guard (-limit...limit).contains(at.x), (-limit...limit).contains(at.y) else { return nil }
                    if command & 7 == 1, !part.isEmpty { parts.append(part); part = [] }
                    part.append(at)
                }
            case 7:
                if let first = part.first { part.append(first) }
            default: return nil
            }
        }
        if !part.isEmpty { parts.append(part) }
        return parts
    }

    private static func zigzag(_ v: UInt64) -> Int32 {
        let n = UInt32(truncatingIfNeeded: v)
        return Int32(bitPattern: n >> 1) ^ -Int32(bitPattern: n & 1)
    }

    private static func text(_ bytes: [UInt8], _ range: Range<Int>) -> String {
        String(decoding: bytes[range], as: UTF8.self)
    }

    /// Protobuf fields of one message.
    private nonisolated struct Reader {
        let bytes: [UInt8]
        var i: Int
        let end: Int
        private(set) var failed = false

        init(_ bytes: [UInt8], _ range: Range<Int>) {
            self.bytes = bytes
            i = range.lowerBound
            end = range.upperBound
        }

        var atEnd: Bool { i >= end }

        mutating func varint() -> UInt64? {
            var value: UInt64 = 0, shift: UInt64 = 0
            while i < end, shift < 64 {
                let byte = bytes[i]
                i += 1
                value |= UInt64(byte & 0x7F) << shift
                if byte < 0x80 { return value }
                shift += 7
            }
            failed = true
            return nil
        }

        /// The next field: its bytes, or the number when it has none.
        mutating func next() -> (number: UInt64, value: UInt64, body: Range<Int>?)? {
            guard !failed, !atEnd, let key = varint() else { return nil }
            let length: UInt64
            switch key & 7 {
            case 0:
                guard let value = varint() else { return nil }
                return (key >> 3, value, nil)
            case 1: length = 8
            case 2:
                guard let n = varint() else { return nil }
                length = n
            case 5: length = 4
            default: failed = true; return nil
            }
            guard length <= UInt64(end - i) else { failed = true; return nil }
            let start = i
            i += Int(length)
            return (key >> 3, 0, start..<i)
        }
    }
}
