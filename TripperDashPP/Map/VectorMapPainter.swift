//
//  VectorMapPainter.swift
//  TripperDashPP
//
//  The "Rider" map style: OpenStreetMap's Shortbread vector tiles drawn for a
//  small round dash. Core Graphics on the CPU, so it works while the phone is
//  locked (iOS allows no GPU work then).
//  https://shortbread-tiles.org/schema/1.0/
//

import CoreGraphics
import Foundation

/// One source tile as ready paths, in 1/4096 of the tile, y down.
/// `@unchecked Sendable`: immutable, and so is a CGPath.
nonisolated final class VectorTilePaths: @unchecked Sendable {
    nonisolated enum Area: CaseIterable { case town, grass, wood, water, ice }

    /// Drawn in this order, the big roads on top.
    nonisolated enum Line: String, CaseIterable {
        case stream, river, rail
        case track, service, pedestrian, living_street, residential, unclassified
        case tertiary, secondary, primary, trunk, motorway

        var isRoad: Bool { self != .stream && self != .river && self != .rail }
        /// Big enough for a road number on the dash.
        var hasNumber: Bool {
            switch self {
            case .motorway, .trunk, .primary, .secondary, .tertiary: return true
            default: return false
            }
        }
    }

    nonisolated enum Level { case tunnel, ground, bridge }

    /// What is drawn in one go. `link`: a slip road.
    nonisolated struct Stroke: Hashable {
        var line: Line
        var level = Level.ground
        var link = false
    }

    static let units: CGFloat = 4096
    static let layers: Set<String> = ["ocean", "land", "water_polygons", "water_lines", "streets",
                                      "street_labels", "place_labels"]
    /// Every tag read here and in `MapLabel`; the reader drops the others.
    static let tags: Set<String> = ["kind", "link", "bridge", "tunnel", "service", "name", "ref"]

    let areas: [Area: [CGPath]]
    let lines: [Stroke: [CGPath]]
    let labels: [MapLabel]

    init?(_ data: Data, z: Int, x: Int, y: Int) {
        guard let tile = VectorTile(data, layers: Self.layers) else { return nil }
        var areas: [Area: [CGPath]] = [:]
        for name in ["ocean", "land", "water_polygons"] {
            guard let layer = tile.layers[name] else { continue }
            for f in layer.features where f.type == 3 {
                guard let area = Self.area(layer: name, kind: f.tags["kind"] ?? "") else { continue }
                let path = CGMutablePath()
                Self.add(f, extent: layer.extent, to: path)
                areas[area, default: []].append(path)
            }
        }
        // Several short paths: Core Graphics slows down on one huge one.
        var lines: [Stroke: [CGPath]] = [:], open: [Stroke: (path: CGMutablePath, points: Int)] = [:]
        for name in ["water_lines", "streets"] {
            guard let layer = tile.layers[name] else { continue }
            for f in layer.features where f.type == 2 {
                guard let key = Self.stroke(layer: name, tags: f.tags) else { continue }
                var chunk = open[key] ?? (CGMutablePath(), 0)
                Self.add(f, extent: layer.extent, to: chunk.path)
                chunk.points += f.parts.reduce(0) { $0 + $1.count }
                if chunk.points > 200 {
                    lines[key, default: []].append(chunk.path)
                    open[key] = nil
                } else {
                    open[key] = chunk
                }
            }
        }
        for (key, chunk) in open { lines[key, default: []].append(chunk.path) }
        self.areas = areas
        self.lines = lines
        labels = MapLabel.all(in: tile, z: z, x: x, y: y)
    }

    private static func area(layer: String, kind: String) -> Area? {
        if layer == "ocean" { return .water }
        if layer == "water_polygons" { return kind == "glacier" ? .ice : .water }
        switch kind {
        case "forest": return .wood
        case "residential", "commercial", "industrial", "retail": return .town
        case "grass", "grassland", "meadow", "park", "orchard", "scrub", "heath",
             "village_green", "vineyard", "golf_course", "recreation_ground": return .grass
        default: return nil
        }
    }

    private static func stroke(layer: String, tags: [String: String]) -> Stroke? {
        let kind = tags["kind"] ?? ""
        let level: Level = tags["tunnel"] == "true" ? .tunnel : tags["bridge"] == "true" ? .bridge : .ground
        if layer == "water_lines" {
            guard level != .tunnel else { return nil }
            return Stroke(line: kind == "river" || kind == "canal" ? .river : .stream)
        }
        if kind == "rail" { return tags["service"] == nil && level != .tunnel ? Stroke(line: .rail, level: level) : nil }
        guard let line = Line(rawValue: kind), line.isRoad else { return nil }
        return Stroke(line: line, level: level, link: tags["link"] == "true")
    }

    private static func add(_ f: VectorTile.Feature, extent: Int, to path: CGMutablePath) {
        let k = units / CGFloat(extent)
        for part in f.parts where part.count > 1 {
            path.addLines(between: part.map { CGPoint(x: CGFloat($0.x) * k, y: CGFloat($0.y) * k) })
            if f.type == 3 { path.closeSubpath() }
        }
    }

    // MARK: - Cache

    nonisolated(unsafe) private static let cache: NSCache<NSString, VectorTilePaths> = {   // thread-safe
        let cache = NSCache<NSString, VectorTilePaths>()
        cache.countLimit = 64                 // a z=13 composite has 49
        return cache
    }()

    /// Parsed once: one source tile is part of many composites.
    static func cached(z: Int, x: Int, y: Int, data: Data) -> VectorTilePaths? {
        cache.object(forKey: "\(z)/\(x)/\(y)" as NSString) ?? load(z: z, x: x, y: y, data: data)
    }

    /// Reads `data` whatever the cache has, and keeps the result for `cached`.
    static func load(z: Int, x: Int, y: Int, data: Data) -> VectorTilePaths? {
        guard let paths = VectorTilePaths(data, z: z, x: x, y: y) else { return nil }
        cache.setObject(paths, forKey: "\(z)/\(x)/\(y)" as NSString)
        return paths
    }
}

nonisolated enum VectorMapPainter {
    /// Shortbread stops at z=14, which has everything the closer zooms need.
    static let maxSourceZoom = 14

    static func land(_ palette: MapStyle.Palette) -> CGColor { rgb(landHex(palette)) }

    /// Draw `tiles` into a y-down context, each into its `rect` (whole
    /// pixels). `zoom` is the one the bitmap is made for.
    static func draw(_ tiles: [(rect: CGRect, paths: VectorTilePaths)], zoom: Int,
                     palette: MapStyle.Palette, into ctx: CGContext) {
        let canvas = ctx.boundingBoxOfClipPath
        let onCanvas = tiles.filter { $0.rect.intersects(canvas) }
        ctx.setLineJoin(.round)

        /// `paint` each path of `list` in every tile. The tiles have a
        /// margin around them: clip it off.
        func each(_ list: (VectorTilePaths) -> [CGPath]?, reach: CGFloat, _ paint: (_ scale: CGFloat) -> Void) {
            for (rect, paths) in onCanvas {
                guard let list = list(paths) else { continue }
                let scale = rect.width / VectorTilePaths.units
                ctx.saveGState()
                ctx.clip(to: rect)
                ctx.translateBy(x: rect.minX, y: rect.minY)
                ctx.scaleBy(x: scale, y: scale)
                let near = ctx.boundingBoxOfClipPath.insetBy(dx: -reach / scale, dy: -reach / scale)
                for path in list where path.boundingBoxOfPath.intersects(near) {
                    ctx.addPath(path)
                    paint(scale)
                }
                ctx.restoreGState()
            }
        }
        func stroke(_ key: VectorTilePaths.Stroke, _ hex: Int, width: CGFloat,
                    cap: CGLineCap = .round, dashed: Bool = false) {
            ctx.setStrokeColor(rgb(hex))
            ctx.setLineCap(cap)
            each({ $0.lines[key] }, reach: width) { scale in
                ctx.setLineWidth(width / scale)
                ctx.setLineDash(phase: 0, lengths: dashed ? [8 / scale, 6 / scale] : [])
                ctx.strokePath()
            }
        }

        for area in VectorTilePaths.Area.allCases {
            ctx.setFillColor(rgb(hex(of: area, palette)))
            each({ $0.areas[area] }, reach: 0) { _ in ctx.fillPath() }
        }

        let casing = palette == .dark ? 0x05070A : 0x8A8478
        let edge: CGFloat = zoom >= 15 ? 4 : 2
        typealias Road = (key: VectorTilePaths.Stroke, width: CGFloat, hex: Int)
        func roads(_ level: VectorTilePaths.Level) -> [Road] {
            var out: [Road] = []
            for line in VectorTilePaths.Line.allCases where line.isRoad {
                guard let width = width(of: line, zoom: zoom) else { continue }
                for link in [true, false] {
                    out.append((VectorTilePaths.Stroke(line: line, level: level, link: link),
                                link ? width * 0.7 : width, hex(of: line, palette)))
                }
            }
            return out
        }

        // Under the ground: pale, with a dashed edge.
        let land = landHex(palette)
        let tunnels = roads(.tunnel)
        for r in tunnels where r.key.line != .track {
            stroke(r.key, mix(casing, land), width: r.width + edge, cap: .butt, dashed: true)
        }
        for r in tunnels { stroke(r.key, mix(r.hex, land), width: r.width, cap: .butt) }

        for line in VectorTilePaths.Line.allCases where !line.isRoad {
            guard let width = width(of: line, zoom: zoom) else { continue }
            stroke(VectorTilePaths.Stroke(line: line), hex(of: line, palette), width: width)
        }

        // All outlines first, so that crossings stay open.
        let ground = roads(.ground)
        for r in ground where r.key.line != .track { stroke(r.key, casing, width: r.width + edge) }
        for r in ground { stroke(r.key, r.hex, width: r.width) }

        // A bridge's outline runs across what is under it.
        if let width = width(of: .rail, zoom: zoom) {
            let rail = VectorTilePaths.Stroke(line: .rail, level: .bridge)
            stroke(rail, casing, width: width + edge, cap: .butt)
            stroke(rail, hex(of: .rail, palette), width: width)
        }
        for r in roads(.bridge) {
            if r.key.line != .track { stroke(r.key, casing, width: r.width + edge, cap: .butt) }
            stroke(r.key, r.hex, width: r.width)
        }
    }

    /// In pixels of the bitmap; nil = not at this zoom.
    static func width(of line: VectorTilePaths.Line, zoom: Int) -> CGFloat? {
        let close: CGFloat
        switch line {
        case .motorway: close = 20
        case .trunk: close = 18
        case .primary: close = 17
        case .secondary: close = 15
        case .tertiary: close = 13
        case .unclassified: close = 10
        case .residential: close = 9
        case .living_street: close = 8
        case .river: close = 7
        case .service, .pedestrian: close = 5
        case .stream: close = 3.5
        case .rail, .track: close = 3
        }
        if zoom >= 16 { return close }
        if zoom == 15 { return line == .pedestrian ? nil : max(1.5, close * 0.65) }
        switch line {
        case .motorway, .trunk, .primary, .secondary, .tertiary, .river, .rail: return max(1, close * 0.32)
        case .unclassified: return 2
        default: return nil
        }
    }

    private static func landHex(_ palette: MapStyle.Palette) -> Int { palette == .dark ? 0x14171C : 0xF4F1EA }

    private static func hex(of area: VectorTilePaths.Area, _ palette: MapStyle.Palette) -> Int {
        let dark = palette == .dark
        switch area {
        case .town: return dark ? 0x1D2128 : 0xE6E1D8
        case .grass: return dark ? 0x182019 : 0xE0EBCB
        case .wood: return dark ? 0x16241B : 0xCBDFB6
        case .water: return dark ? 0x1D4B6E : 0x8FC3E8
        case .ice: return dark ? 0x2A3440 : 0xFFFFFF
        }
    }

    static func hex(of line: VectorTilePaths.Line, _ palette: MapStyle.Palette) -> Int {
        let dark = palette == .dark
        switch line {
        case .stream, .river: return dark ? 0x1D4B6E : 0x8FC3E8
        case .rail: return dark ? 0x4A4F57 : 0x9A9A9A
        case .track: return dark ? 0x6B5C45 : 0xA98F6B
        case .motorway: return dark ? 0xE07A3C : 0xE8743B
        case .trunk: return dark ? 0xD98C3A : 0xF09A3E
        case .primary: return dark ? 0xD9A12F : 0xF7B733
        case .secondary: return dark ? 0xC9B458 : 0xFFE066
        case .tertiary: return dark ? 0xA9B0BA : 0xFFFFFF
        case .service, .pedestrian, .living_street, .residential, .unclassified: return dark ? 0x69717D : 0xFFFFFF
        }
    }

    /// Halfway between two colours.
    static func mix(_ a: Int, _ b: Int) -> Int {
        var out = 0
        for shift in [16, 8, 0] { out |= ((((a >> shift) & 0xFF) + ((b >> shift) & 0xFF)) / 2) << shift }
        return out
    }

    /// `CGColor(red:green:blue:)` is Generic RGB, so a bitmap gets it a little
    /// lighter than the hex says. The colours were judged like that on the dash
    /// picture.
    static func rgb(_ hex: Int) -> CGColor {
        CGColor(red: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
                blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
    }
}
