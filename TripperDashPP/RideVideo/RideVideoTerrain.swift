//
//  RideVideoTerrain.swift
//  TripperDashPP
//
//  The ground of a ride video: map tiles in the Rider style laid over real
//  heights. Near tiles are fine and far ones coarse, chosen for each picture.
//
//  Heights are the "Terrain Tiles" open data set (Mapzen / Tilezen joerd, on
//  AWS): PNGs on the same grid as the map, metres in the colours, no key.
//  https://registry.opendata.aws/terrain-tiles/
//
//  Instead of the map it can show satellite pictures: "Sentinel-2 cloudless"
//  by EOX, 10 m a pixel. Only the 2016 edition is free for an app like this
//  (CC BY 4.0), newer ones are not: https://cloudless.eox.at/documentation/faq
//
//  Unlike the dash map this uses the GPU: a video is made with the app open.
//

import CoreGraphics
import CoreVideo
import Foundation
import ImageIO
import Metal
import simd

nonisolated enum RideVideoError: LocalizedError {
    case nothingToShow(hidesEnds: Bool), noMap, noSatellite, drawing(String)

    var errorDescription: String? {
        switch self {
        case .nothingToShow(true): return "This ride is too short to hide its start and finish. Turn that off to make the video."
        case .nothingToShow(false): return "This ride is too short for a video."
        case .noMap: return "The map couldn't be downloaded. Check your internet connection and try again."
        case .noSatellite: return "The satellite pictures couldn't be downloaded. Try again later, or choose the Rider map."
        case .drawing(let why): return "The video couldn't be made. \(why)"
        }
    }
}

nonisolated struct RideVideoTileID: Hashable, Sendable { var z: Int, x: Int, y: Int }

/// Downloads that stay on the phone: neither mountains nor a finished edition
/// of pictures change. Settings → Clear cache empties them.
nonisolated struct RideVideoDownloads: Sendable {
    static let heights = RideVideoDownloads(folder: "TerrainTiles")
    static let satellite = RideVideoDownloads(folder: "SatelliteTiles")

    private let cache: URLCache
    private let session: URLSession

    private init(folder: String) {
        cache = URLCache(memoryCapacity: 4 << 20, diskCapacity: 100 << 20, directory: URL.cachesDirectory.appending(path: folder))
        let config = URLSessionConfiguration.default
        config.urlCache = cache
        config.timeoutIntervalForRequest = 15
        config.httpMaximumConnectionsPerHost = 4                 // free servers: no rush
        config.httpAdditionalHeaders = ["User-Agent": appUserAgent]
        session = URLSession(configuration: config)
    }

    /// `read` says whether the answer is any good. If not, the next try goes
    /// past the cache, or a bad answer would stay for ever.
    func get<T: Sendable>(_ url: URL, read: @Sendable (Data) -> T?) async -> T? {
        for pause in [0, 1, 4] {
            try? await Task.sleep(for: .seconds(pause))
            if Task.isCancelled { return nil }
            let request = URLRequest(url: url, cachePolicy: pause == 0 ? .returnCacheDataElseLoad : .reloadIgnoringLocalCacheData)
            if let (data, response) = try? await session.data(for: request), (response as? HTTPURLResponse)?.statusCode == 200,
               let result = read(data) { return result }
        }
        return nil
    }

    static var bytesOnDisk: Int { heights.cache.currentDiskUsage + satellite.cache.currentDiskUsage }
    static func clear() {
        heights.cache.removeAllCachedResponses()
        satellite.cache.removeAllCachedResponses()
    }
}

/// Heights of one tile, 256 × 256 metres above the sea, north-west first.
nonisolated struct RideVideoHeights: Sendable {
    static let side = 256
    let meters: [Float]

    /// The sea floor is in the data too: everything under the sea level is 0.
    static func meters(red: UInt8, green: UInt8, blue: UInt8) -> Float {
        max(0, Float(red) * 256 + Float(green) + Float(blue) / 256 - 32_768)
    }

    init?(png: Data) {
        guard let source = CGImageSourceCreateWithData(png as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
              image.width == Self.side, image.height == Self.side,
              // The image's own colour space, or the numbers would be "corrected".
              let ctx = CGContext(data: nil, width: Self.side, height: Self.side, bitsPerComponent: 8, bytesPerRow: Self.side * 4,
                                  space: image.colorSpace.flatMap { $0.model == .rgb ? $0 : nil } ?? CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        ctx.interpolationQuality = .none
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: Self.side, height: Self.side))
        guard let p = ctx.data?.assumingMemoryBound(to: UInt8.self) else { return nil }
        meters = (0..<Self.side * Self.side).map { Self.meters(red: p[$0 * 4], green: p[$0 * 4 + 1], blue: p[$0 * 4 + 2]) }
    }

    init(meters: [Float]) { self.meters = meters }

    /// `u`, `v` 0…1 from the north-west corner.
    func height(u: Double, v: Double) -> Double {
        let n = Self.side
        let x = min(Double(n - 1), max(0, u * Double(n) - 0.5)), y = min(Double(n - 1), max(0, v * Double(n) - 0.5))
        let i = min(n - 2, Int(x)), j = min(n - 2, Int(y)), fx = Float(x - Double(i)), fy = Float(y - Double(j))
        let a = meters[j * n + i], b = meters[j * n + i + 1], c = meters[(j + 1) * n + i], d = meters[(j + 1) * n + i + 1]
        return Double((a + (b - a) * fx) * (1 - fy) + (c + (d - c) * fx) * fy)
    }

    /// Light from the north-west as a see-through picture, premultiplied
    /// RGBA: dark blue on the far slopes, white on the lit ones.
    /// `strength`: less on satellite pictures, which have the sun in them.
    func shade(metersPerPixel: Double, exaggeration: Double, strength: Float = 1) -> [UInt8] {
        let n = Self.side
        // Coarse tiles flatten the slopes, so they get more.
        let k = Float(exaggeration * max(1, pow(metersPerPixel / 20, 0.35)) / (2 * metersPerPixel))
        let light = simd_normalize(SIMD3<Float>(-0.61, 0.35, 0.71))
        var out = [UInt8](repeating: 0, count: n * n * 4)
        for y in 0..<n {
            for x in 0..<n {
                let west = meters[y * n + max(0, x - 1)], east = meters[y * n + min(n - 1, x + 1)]
                let north = meters[max(0, y - 1) * n + x], south = meters[min(n - 1, y + 1) * n + x]
                // Steeper than about 45° changes little, or the Himalaya would be all black and white.
                let slope = SIMD2((west - east) * k, (south - north) * k), soft = slope / (1 + 0.7 * simd_length(slope))
                let normal = simd_normalize(SIMD3(soft, 1))
                let lit = simd_dot(normal, light) - light.z
                let (r, g, b, alpha): (Float, Float, Float, Float) = lit < 0 ? (0.25, 0.31, 0.42, min(0.55, -lit * 0.95)) : (1, 1, 1, min(0.4, lit * 0.9))
                let a = alpha * strength
                let i = (y * n + x) * 4
                out[i] = UInt8(r * a * 255); out[i + 1] = UInt8(g * a * 255); out[i + 2] = UInt8(b * a * 255); out[i + 3] = UInt8(a * 255)
            }
        }
        return out
    }

    // MARK: - Download

    static func load(_ t: RideVideoTileID) async -> RideVideoHeights? {
        let url = URL(string: "https://s3.amazonaws.com/elevation-tiles-prod/terrarium/\(t.z)/\(t.x)/\(t.y).png")!
        return await RideVideoDownloads.heights.get(url) { data in autoreleasepool { RideVideoHeights(png: data) } }
    }
}

/// Satellite pictures of one tile: four of the next finer ones, north-west first.
nonisolated enum RideVideoSatellite {
    /// The finest there are.
    static let maxZoom = 14
    /// Has to be in every video that shows them.
    static let credit = "Sentinel-2 cloudless – https://s2maps.eu by EOX IT Services GmbH (Contains modified Copernicus Sentinel data 2016 & 2017)"

    static func parts(of t: RideVideoTileID) -> [RideVideoTileID] {
        guard t.z < maxZoom else { return [t] }
        return [(0, 0), (1, 0), (0, 1), (1, 1)].map { .init(z: t.z + 1, x: t.x * 2 + $0.0, y: t.y * 2 + $0.1) }
    }

    /// nil = one of them is missing.
    static func load(_ t: RideVideoTileID) async -> [Data]? {
        var out: [Data] = []
        for p in parts(of: t) {
            guard let data = await picture(p) else { return nil }
            out.append(data)
        }
        return out
    }

    /// The open sea comes as a one-colour PNG in spite of the name.
    private static func picture(_ t: RideVideoTileID) async -> Data? {
        let url = URL(string: "https://tiles.maps.eox.at/wmts/1.0.0/s2cloudless_3857/default/g/\(t.z)/\(t.y)/\(t.x).jpg")!
        return await RideVideoDownloads.satellite.get(url) { data in autoreleasepool { image(data) != nil ? data : nil } }
    }

    static func image(_ data: Data) -> CGImage? {
        CGImageSourceCreateWithData(data as CFData, nil).flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) }
    }
}

/// Which tiles make up a picture.
nonisolated enum RideVideoTileChoice {
    /// A tile is split once it would be stretched on the screen.
    static let detail = 2.34

    /// Near tiles fine, far ones coarse, none twice. `height`: about how high
    /// the ground is there.
    static func tiles(for camera: RideVideoCamera, world: RideVideoWorld) -> [RideVideoTileID] {
        var out: [RideVideoTileID] = []
        let slack = min(5000, 0.25 * camera.distance + 300), eye = camera.eye
        func visit(_ t: RideVideoTileID) {
            let (corner, side) = world.tile(z: t.z, x: t.x, y: t.y)
            let low = SIMD3(corner.x, corner.y - side, camera.center.z - slack), high = SIMD3(corner.x + side, corner.y, camera.center.z + slack)
            guard camera.sees(min: low, max: high) else { return }
            let nearest = simd_clamp(eye, low, high)
            let d = simd_distance(eye, nearest)
            guard d < camera.distance * 7 else { return }
            if t.z < VectorMapPainter.maxSourceZoom, d < side * detail {
                for (dx, dy) in [(0, 0), (1, 0), (0, 1), (1, 1)] { visit(.init(z: t.z + 1, x: t.x * 2 + dx, y: t.y * 2 + dy)) }
            } else {
                out.append(t)
            }
        }
        visit(.init(z: 0, x: 0, y: 0))
        return out
    }
}

/// One tile on the GPU.
nonisolated final class RideVideoTile {
    /// Squares along a side, plus a skirt around it that hides the gaps to
    /// neighbours of another size.
    static let cells = 64, row = cells + 3
    static let pixels = 1024

    let texture: MTLTexture
    let vertices: MTLBuffer
    let labels: [MapLabel]
    private let corner: SIMD2<Double>, side: Double
    /// Already exaggerated, (cells + 1)², north-west first.
    private let grid: [Float]

    /// `satellite`: pictures instead of the map, which then gives only the names.
    init?(_ id: RideVideoTileID, map: Data?, satellite: [Data]?, heights: RideVideoHeights, world: RideVideoWorld, exaggeration: Double,
          rideZoom: Int, device: MTLDevice) {
        (corner, side) = world.tile(z: id.z, x: id.x, y: id.y)
        let paths = map.flatMap { VectorTilePaths.cached(z: id.z, x: id.x, y: id.y, data: $0) }
        labels = paths?.labels.filter { $0.kind == .place } ?? []

        // Ground
        let px = Self.pixels
        guard let ctx = CGContext(data: nil, width: px, height: px, bitsPerComponent: 8, bytesPerRow: px * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) else { return nil }
        let all = CGRect(x: 0, y: 0, width: px, height: px)
        ctx.setFillColor(VectorMapPainter.land(.light))
        ctx.fill(all)
        if let satellite {
            let n = satellite.count > 1 ? 2 : 1, side = CGFloat(px / n)
            ctx.interpolationQuality = .high
            for (i, data) in satellite.enumerated() {            // y up here: the first row goes to the top
                guard let image = RideVideoSatellite.image(data) else { continue }
                ctx.draw(image, in: CGRect(x: CGFloat(i % n) * side, y: CGFloat(px) - CGFloat(i / n + 1) * side, width: side, height: side))
            }
        } else if let paths {
            ctx.saveGState()
            ctx.translateBy(x: 0, y: CGFloat(px))
            ctx.scaleBy(x: 1, y: -1)
            // Lines half as wide on the next coarser tiles: the same on the ground.
            VectorMapPainter.draw([(all, paths)], zoom: id.z >= rideZoom ? 15 : 14, palette: .light, into: ctx)
            ctx.restoreGState()
        }
        let n = RideVideoHeights.side
        let shade = Data(heights.shade(metersPerPixel: side / Double(n), exaggeration: exaggeration, strength: satellite == nil ? 1 : 0.5))
        if let provider = CGDataProvider(data: shade as CFData),
           let image = CGImage(width: n, height: n, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: n * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                               bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue), provider: provider,
                               decode: nil, shouldInterpolate: true, intent: .defaultIntent) {
            ctx.interpolationQuality = .high
            ctx.draw(image, in: all)            // not flipped: `draw` puts the first row at the top
        }
        let format = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: px, height: px, mipmapped: true)
        guard let pixels = ctx.data, let texture = device.makeTexture(descriptor: format) else { return nil }
        texture.replace(region: MTLRegionMake2D(0, 0, px, px), mipmapLevel: 0, withBytes: pixels, bytesPerRow: px * 4)
        self.texture = texture

        // Shape
        let m = Self.cells + 1
        var grid = [Float](repeating: 0, count: m * m)
        for j in 0..<m { for i in 0..<m {
            grid[j * m + i] = Float(heights.height(u: Double(i) / Double(Self.cells), v: Double(j) / Double(Self.cells)) * exaggeration)
        } }
        self.grid = grid
        var v: [Float] = []
        v.reserveCapacity(Self.row * Self.row * 5)
        for j in 0..<Self.row { for i in 0..<Self.row {
            let a = min(Self.cells, max(0, i - 1)), b = min(Self.cells, max(0, j - 1))
            let isSkirt = a != i - 1 || b != j - 1
            let fx = Double(a) / Double(Self.cells), fy = Double(b) / Double(Self.cells)
            v += [Float(corner.x + fx * side), Float(corner.y - fy * side), grid[b * m + a] - (isSkirt ? Float(side * 0.05) : 0), Float(fx), Float(fy)]
        } }
        guard let buffer = device.makeBuffer(bytes: v, length: v.count * 4) else { return nil }
        vertices = buffer
    }

    /// Two triangles for each square of the grid, the same for every tile.
    static let indices: [UInt16] = (0..<row - 1).flatMap { j in
        (0..<row - 1).flatMap { i -> [UInt16] in
            let a = UInt16(j * row + i), b = a + 1, c = a + UInt16(row), d = c + 1
            return [a, b, c, b, d, c]
        }
    }

    /// The drawn height at `p`; nil = not on this tile.
    func height(at p: SIMD2<Double>) -> Double? {
        let u = (p.x - corner.x) / side * Double(Self.cells), v = (corner.y - p.y) / side * Double(Self.cells)
        guard u >= 0, v >= 0, u <= Double(Self.cells), v <= Double(Self.cells) else { return nil }
        let i = min(Self.cells - 1, Int(u)), j = min(Self.cells - 1, Int(v)), m = Self.cells + 1
        let fx = Float(u - Double(i)), fy = Float(v - Double(j))
        let a = grid[j * m + i], b = grid[j * m + i + 1], c = grid[(j + 1) * m + i], d = grid[(j + 1) * m + i + 1]
        return Double((a + (b - a) * fx) * (1 - fy) + (c + (d - c) * fx) * fy)
    }
}

/// Draws the ground. Used by one task at a time.
nonisolated final class RideVideoScene {
    private static let shader = """
    #include <metal_stdlib>
    using namespace metal;
    struct Vertex { packed_float3 position; packed_float2 uv; };
    struct Uniforms { float4x4 matrix; float4 eye; float4 tone; };
    struct Out { float4 position [[position]]; float2 uv; float away; };
    vertex Out ground(uint i [[vertex_id]], const device Vertex *v [[buffer(0)]], constant Uniforms &u [[buffer(1)]]) {
        float3 p = float3(v[i].position);
        return { u.matrix * float4(p, 1), float2(v[i].uv), distance(p, u.eye.xyz) / u.eye.w };
    }
    fragment float4 paint(Out in [[stage_in]], texture2d<float> map [[texture(0)]], constant Uniforms &u [[buffer(1)]]) {
        constexpr sampler s(filter::linear, mip_filter::linear, max_anisotropy(8));
        float3 c = map.sample(s, in.uv).rgb;
        c = pow(saturate(mix(float3(dot(c, float3(0.3, 0.59, 0.11))), c, u.tone.x)), u.tone.y);
        return float4(mix(c, float3(0.87, 0.92, 0.96), 0.75 * smoothstep(1.5, 4.5, in.away)), 1);
    }
    """

    let device: MTLDevice
    private let queue: MTLCommandQueue, pipeline: MTLRenderPipelineState, depth: MTLDepthStencilState
    private let indices: MTLBuffer, smooth: MTLTexture, depths: MTLTexture
    private var targets: CVMetalTextureCache?

    private let world: RideVideoWorld
    private let look: RideVideoOptions.Look
    private let exaggeration: Double
    private let rideZoom: Int
    private var tiles: [RideVideoTileID: RideVideoTile] = [:]
    private var lastUse: [RideVideoTileID: Int] = [:]
    private var clock = 0
    private(set) var shown: [RideVideoTile] = []
    /// About 6 MB each.
    private static let keep = 50

    init(world: RideVideoWorld, rideWidth: Double, look: RideVideoOptions.Look) throws {
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else { throw RideVideoError.drawing("No graphics.") }
        self.device = device
        self.queue = queue
        self.world = world
        self.look = look
        exaggeration = Self.exaggeration(rideWidth: rideWidth)
        rideZoom = Self.rideZoom(rideWidth: rideWidth, world: world)
        let library = try device.makeLibrary(source: Self.shader, options: nil)
        let d = MTLRenderPipelineDescriptor()
        d.vertexFunction = library.makeFunction(name: "ground")
        d.fragmentFunction = library.makeFunction(name: "paint")
        d.colorAttachments[0].pixelFormat = .bgra8Unorm
        d.depthAttachmentPixelFormat = .depth32Float
        d.rasterSampleCount = 4
        pipeline = try device.makeRenderPipelineState(descriptor: d)
        let s = MTLDepthStencilDescriptor()
        s.depthCompareFunction = .less
        s.isDepthWriteEnabled = true
        func target(_ format: MTLPixelFormat) -> MTLTexture? {
            let t = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: Int(RideVideoCamera.frame.width),
                                                             height: Int(RideVideoCamera.frame.height), mipmapped: false)
            t.textureType = .type2DMultisample
            t.sampleCount = 4
            t.usage = .renderTarget
            t.storageMode = .private
            return device.makeTexture(descriptor: t)
        }
        let list = RideVideoTile.indices
        guard let depth = device.makeDepthStencilState(descriptor: s), let smooth = target(.bgra8Unorm), let depths = target(.depth32Float),
              let indices = device.makeBuffer(bytes: list, length: list.count * 2),
              CVMetalTextureCacheCreate(nil, nil, device, nil, &targets) == kCVReturnSuccess else { throw RideVideoError.drawing("Not enough memory.") }
        (self.depth, self.smooth, self.depths, self.indices) = (depth, smooth, depths, indices)
    }

    /// Mountains seen from far away look flat, so a long ride gets more.
    static func exaggeration(rideWidth: Double) -> Double { min(2.2, max(1.15, 1.25 * pow(rideWidth / 5200, 0.3))) }

    /// Zoom of the tiles around the rider while riding.
    static func rideZoom(rideWidth: Double, world: RideVideoWorld) -> Int {
        min(VectorMapPainter.maxSourceZoom, max(0, Int(log2(world.size / (rideWidth * RideVideoCamera.distancePerWidth / RideVideoTileChoice.detail)).rounded(.up))))
    }

    /// Get everything this view shows ready.
    func prepare(_ camera: RideVideoCamera) async throws {
        clock += 1
        var now: [RideVideoTile] = [], fresh: [RideVideoTile] = []
        for id in RideVideoTileChoice.tiles(for: camera, world: world) {
            lastUse[id] = clock
            if let tile = tiles[id] { now.append(tile); continue }
            try Task.checkCancellation()
            async let map = Self.map(id)
            async let satellite = look == .satellite ? RideVideoSatellite.load(id) : nil
            guard let heights = await RideVideoHeights.load(id) else { throw Task.isCancelled ? CancellationError() : RideVideoError.noMap }
            let (data, pictures) = (await map, await satellite)
            if look == .satellite, pictures == nil { throw Task.isCancelled ? CancellationError() : RideVideoError.noSatellite }
            // Or the pictures it is made of stay in memory until the video is done.
            guard let tile = autoreleasepool(invoking: {
                RideVideoTile(id, map: data, satellite: pictures, heights: heights, world: world, exaggeration: exaggeration, rideZoom: rideZoom, device: device)
            }) else {
                throw RideVideoError.drawing("Not enough memory.")
            }
            tiles[id] = tile
            now.append(tile)
            fresh.append(tile)
        }
        shown = now
        if !fresh.isEmpty, let buffer = queue.makeCommandBuffer(), let blit = buffer.makeBlitCommandEncoder() {
            fresh.forEach { blit.generateMipmaps(for: $0.texture) }
            blit.endEncoding()
            buffer.commit()
        }
        for (id, used) in lastUse.sorted(by: { $0.value < $1.value }) where tiles.count > Self.keep && used < clock {
            tiles[id] = nil
            lastUse[id] = nil
        }
    }

    private static let style = MapStyle(palette: .light, look: .rider)
    private static func map(_ t: RideVideoTileID) async -> Data? {
        await RouteTileCache.tileData(style: style, z: t.z, x: t.x, y: t.y,
                                      // After everything the dash map waits for.
                                      want: TileWant(window: TileBakeWindow(behind: .infinity, ahead: .infinity), offset: 1e9))
    }

    /// Pauses before each round of `download`. One "too busy" from the map
    /// server makes `OSMTileFetcher` drop everything that waits, for 10 s or
    /// for a minute. The dash can't wait that long, a video can.
    static let rounds: [Double] = [0, 12, 65]

    /// Download for all these views, so drawing never waits. `progress` 0…1.
    static func download(_ cameras: [RideVideoCamera], world: RideVideoWorld, look: RideVideoOptions.Look, progress: @Sendable (Double) -> Void) async throws {
        let all = Array(Set(cameras.flatMap { RideVideoTileChoice.tiles(for: $0, world: world) }))
        let missing = try await fetch(all, pauses: rounds, progress: progress) { t in
            async let map = map(t)
            guard await RideVideoHeights.load(t) != nil else { throw Task.isCancelled ? CancellationError() : RideVideoError.noMap }
            if look == .satellite, await RideVideoSatellite.load(t) == nil { throw Task.isCancelled ? CancellationError() : RideVideoError.noSatellite }
            return await map != nil
        }
        // A few bare tiles don't spoil it, a map full of them does.
        guard missing * 10 <= all.count else { throw RideVideoError.noMap }
    }

    /// Four at a time, and what `load` said no to again in the next round. A
    /// round ends early once a tenth has failed, and the last, long pause is
    /// only for a map that isn't good enough yet. Returns how many are missing.
    static func fetch<T: Sendable>(_ all: [T], pauses: [Double], progress: @Sendable (Double) -> Void,
                                   load: @escaping @Sendable (T) async throws -> Bool) async throws -> Int {
        var waiting = all
        for (i, pause) in pauses.enumerated() where i < pauses.count - 1 ? !waiting.isEmpty : waiting.count * 10 > all.count {
            try await Task.sleep(for: .seconds(pause))
            var failed: [T] = [], next = 0
            let round = waiting
            try await withThrowingTaskGroup(of: (T, Bool).self) { group in
                func add() {
                    guard next < round.count, failed.count * 10 <= all.count else { return }
                    let t = round[next]
                    next += 1
                    group.addTask { (t, try await load(t)) }
                }
                for _ in 0..<4 { add() }
                while let (t, ok) = try await group.next() {
                    if !ok { failed.append(t) }
                    progress(Double(all.count - failed.count - (round.count - next)) / Double(all.count))
                    add()
                }
            }
            waiting = failed + round[next...]
        }
        return waiting.count
    }

    /// The drawn height at `p`, 0 where nothing is drawn.
    func height(at p: SIMD2<Double>) -> Double {
        for t in shown { if let h = t.height(at: p) { return h } }
        return 0
    }

    /// Whether a mountain is in front of `p`.
    func isHidden(_ p: SIMD3<Double>, from camera: RideVideoCamera) -> Bool {
        let way = camera.eye - p, reach = min(1, camera.distance * 0.6 / simd_length(way))
        for i in 1...20 {
            let q = p + way * (reach * pow(Double(i) / 20, 1.5))
            if height(at: SIMD2(q.x, q.y)) > q.z + camera.distance * 0.005 { return true }
        }
        return false
    }

    func draw(_ camera: RideVideoCamera, into pixels: CVPixelBuffer) throws {
        var wrapped: CVMetalTexture?
        guard let targets, CVMetalTextureCacheCreateTextureFromImage(nil, targets, pixels, nil, .bgra8Unorm, CVPixelBufferGetWidth(pixels),
                                                                     CVPixelBufferGetHeight(pixels), 0, &wrapped) == kCVReturnSuccess,
              let wrapped, let texture = CVMetalTextureGetTexture(wrapped), let buffer = queue.makeCommandBuffer() else {
            throw RideVideoError.drawing("No graphics.")
        }
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = smooth
        pass.colorAttachments[0].resolveTexture = texture
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .multisampleResolve
        pass.colorAttachments[0].clearColor = MTLClearColor(red: 0.87, green: 0.92, blue: 0.96, alpha: 1)
        pass.depthAttachment.texture = depths
        pass.depthAttachment.loadAction = .clear
        pass.depthAttachment.storeAction = .dontCare
        pass.depthAttachment.clearDepth = 1
        guard let draw = buffer.makeRenderCommandEncoder(descriptor: pass) else { throw RideVideoError.drawing("No graphics.") }
        let eye = camera.eye
        // Saturation and gamma: the pictures are dark, the map is pale.
        let tone = look == .satellite ? SIMD4<Float>(1.15, 0.78, 0, 0) : SIMD4<Float>(1.5, 1, 0, 0)
        var uniforms = (camera.matrix, SIMD4<Float>(Float(eye.x), Float(eye.y), Float(eye.z), Float(camera.distance)), tone)
        draw.setRenderPipelineState(pipeline)
        draw.setDepthStencilState(depth)
        draw.setVertexBytes(&uniforms, length: MemoryLayout.size(ofValue: uniforms), index: 1)
        draw.setFragmentBytes(&uniforms, length: MemoryLayout.size(ofValue: uniforms), index: 1)
        for t in shown {
            draw.setVertexBuffer(t.vertices, offset: 0, index: 0)
            draw.setFragmentTexture(t.texture, index: 0)
            draw.drawIndexedPrimitives(type: .triangle, indexCount: RideVideoTile.indices.count, indexType: .uint16, indexBuffer: indices, indexBufferOffset: 0)
        }
        draw.endEncoding()
        buffer.commit()
        buffer.waitUntilCompleted()
        withExtendedLifetime(wrapped) {}         // the texture is only valid with it
        if let error = buffer.error { throw error }
    }
}
