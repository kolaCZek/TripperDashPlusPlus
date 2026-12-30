//
//  CompositeGateTests.swift
//  TripperDashPPTests
//
//  The stitch gate serves the urgent lane (the composite around the rider,
//  on the dash now) before the queued corridor look-ahead, and hands a
//  released slot over instead of freeing it. The tile fetcher's queue: the
//  rider's tiles, then the nearest ahead, nothing ridden past; its back-off
//  and what it does without signal; when a composite is baked again; where
//  the corridor goes on after a gap.
//

import CoreLocation
import Foundation
import Testing
@testable import TripperDashPP

private actor GateOrder {
    private(set) var names: [String] = []
    private(set) var open = false
    func add(_ name: String) { names.append(name) }
    func openLatch() { open = true }
}

struct CompositeGateTests {

    /// Polls without holding the main actor (other suites share it).
    private func waitUntil(_ gate: CompositeGate, queued n: Int) async {
        while await gate.queued < n { try? await Task.sleep(for: .milliseconds(2)) }
    }

    // Only stops a hang: on a busy CI simulator this has taken 50 s and more.
    @Test(.timeLimit(.minutes(5)))
    func urgentWaiterGetsTheSlotBeforeEarlierNormalOnes() async {
        let gate = CompositeGate(limit: 1)
        await gate.acquire()                       // the slot is taken
        let order = GateOrder()
        let normal = Task { await gate.acquire(); await order.add("normal"); await gate.release() }
        await waitUntil(gate, queued: 1)
        let urgent = Task {
            await gate.acquire(urgent: true)
            await order.add("urgent")
            while !(await order.open) { try? await Task.sleep(for: .milliseconds(2)) }
            await gate.release()
        }
        await waitUntil(gate, queued: 2)
        await gate.release()                       // handed to `urgent`, which holds it
        while await order.names.isEmpty { try? await Task.sleep(for: .milliseconds(2)) }
        // Hand-off: the slot is still taken, so a newcomer queues (behind
        // `normal`) instead of slipping in.
        let late = Task { await gate.acquire(); await order.add("late"); await gate.release() }
        while await gate.queued < 2, await order.names.count < 2 {
            try? await Task.sleep(for: .milliseconds(2))
        }
        #expect(await gate.queued == 2)
        await order.openLatch()
        await normal.value
        await urgent.value
        await late.value
        #expect(await order.names == ["urgent", "normal", "late"])
        // The slot came back.
        await gate.acquire()
        #expect(await gate.queued == 0)
    }
}

/// Where the tile corridor goes on for a rider who comes back into sight past
/// the continuity gate (`RouteTileCache.riderOffset`).
struct CorridorResumeTests {

    /// Main anchors every 700 m of a route whose point `o` metres along lies
    /// at `x(o)` on one straight road; the rider is at `rider` on it.
    private func resume(length: Double, rider: Double, last: Double, x: (Double) -> Double) -> Double? {
        var route: [(offset: CLLocationDistance, meters: CLLocationDistance)] = []
        for o in stride(from: 0.0, through: length, by: 700) {
            route.append((offset: o, meters: abs(x(o) - rider)))
        }
        return RouteTileCache.resumeOffset(route, last: last, reach: 700)
    }

    @Test func goesOnWhereTheRiderComesOutOfTheTunnel() {
        let ahead = resume(length: 60_000, rider: 20_020, last: 9_800) { $0 }
        #expect(ahead == 20_300)
        let nextToAnAnchor = resume(length: 60_000, rider: 35_010, last: 9_800) { $0 }
        #expect(nextToAnAnchor == 35_000)
    }

    @Test func takesTheFirstPassNotTheNearerLaterOne() {
        // Out 15 km and back; at 9000 m the way back has the nearer anchor.
        let out = resume(length: 30_000, rider: 9_000, last: 1_400) { $0 <= 15_000 ? $0 : 30_000 - $0 }
        #expect(out == 9_100)
        // Past it already: the way back.
        let back = resume(length: 30_000, rider: 9_000, last: 16_100) { $0 <= 15_000 ? $0 : 30_000 - $0 }
        #expect(back == 21_000)
    }

    @Test func aJumpTakesTwoFixesThatAgree() {
        #expect(!RouteTileCache.confirms(9_100, first: nil, stride: 700))       // one wild fix
        #expect(!RouteTileCache.confirms(9_100, first: 21_000, stride: 700))    // two that disagree
        #expect(RouteTileCache.confirms(9_800, first: 9_100, stride: 700))
    }

    @Test func goesBackWhenNothingIsAheadAndHoldsOffTheRoute() {
        let back = resume(length: 60_000, rider: 10_010, last: 40_600) { $0 }
        #expect(back == 9_800)
        let off = resume(length: 60_000, rider: -5_000, last: 9_800) { $0 }
        #expect(off == nil)
    }
}

/// A tile server that answers when told to. Tiles are told apart by their x.
private actor FakeTileServer {
    private(set) var asked: [Int] = []
    private var held: [CheckedContinuation<Void, Never>] = []
    private var holding: Bool
    private var status = 200
    private var retryAfter: String?
    private var down = false
    private var failing = 0
    private var body = Data([0x89, 0x50, 0x4E, 0x47])   // enough of a PNG

    init(holding: Bool = false) { self.holding = holding }

    func set(status: Int = 200, retryAfter: String? = nil, down: Bool = false) {
        self.status = status
        self.retryAfter = retryAfter
        self.down = down
    }

    /// The next `n` requests get no answer, then all is well.
    func fail(next n: Int) { failing = n }

    func answer(_ url: URL) async throws -> (Data, URLResponse) {
        asked.append(Int(url.deletingLastPathComponent().lastPathComponent) ?? -1)
        if holding { await withCheckedContinuation { held.append($0) } }
        if failing > 0 { failing -= 1; throw URLError(.notConnectedToInternet) }
        if down { throw URLError(.notConnectedToInternet) }
        var headers: [String: String] = [:]
        if let retryAfter { headers["Retry-After"] = retryAfter }
        return (body, HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: headers)!)
    }

    func serveWebPage() { body = Data("<html>".utf8) }

    func hold() { holding = true }

    func releaseOne() { if !held.isEmpty { held.removeFirst().resume() } }

    func releaseAll() {
        holding = false
        for c in held { c.resume() }
        held = []
    }
}

private nonisolated final class FakeClock: @unchecked Sendable {
    private let lock = NSLock()
    private var date = Date(timeIntervalSince1970: 1_000_000)
    var now: Date { lock.withLock { date } }
    func advance(_ seconds: TimeInterval) { lock.withLock { date += seconds } }
}

struct TileFetchQueueTests {

    private func get(_ fetcher: OSMTileFetcher, _ x: Int, _ want: TileWant) async -> Bool {
        let data = try? await fetcher.fetch(style: .light, z: 15, x: x, y: 1, want: want)
        return data != nil
    }

    // Only stops a hang (see `CompositeGateTests`).
    @Test(.timeLimit(.minutes(5)))
    func queueServesTheRiderThenTheNearestAheadAndDropsWhatIsBehind() async {
        let server = FakeTileServer(holding: true)
        let fetcher = OSMTileFetcher(loader: { url in try await server.answer(url) })
        let window = TileBakeWindow(behind: 500, ahead: 10_000)
        // Four on the wire: every slot taken.
        var first: [Task<Bool, Never>] = []
        for x in 1...4 { first.append(Task { await get(fetcher, x, TileWant(window: window)) }) }
        while await server.asked.count < 4 { try? await Task.sleep(for: .milliseconds(2)) }
        // Asked for in the wrong order, one after the other.
        let wants: [(x: Int, want: TileWant)] = [
            (10, TileWant(window: window, offset: 1_000)),            // ridden past below
            (11, TileWant(window: window, offset: 8_000)),
            (12, TileWant(window: window, offset: 3_000, row: 1)),    // a wing
            (13, TileWant(window: window, offset: 3_700)),
            (14, TileWant(window: window)),                           // around the rider
        ]
        var later: [Int: Task<Bool, Never>] = [:]
        for (i, w) in wants.enumerated() {
            later[w.x] = Task { await get(fetcher, w.x, w.want) }
            while await fetcher.queued <= i { try? await Task.sleep(for: .milliseconds(2)) }
        }
        window.move(to: 3_000)
        for n in 5...8 {
            await server.releaseOne()
            while await server.asked.count < n { try? await Task.sleep(for: .milliseconds(2)) }
        }
        let asked = await server.asked
        let order = Array(asked.dropFirst(4))
        let expected = [14, 13, 12, 11]
        #expect(order == expected)
        await server.releaseAll()
        let ridden = await later[10]?.value
        #expect(ridden == false)
        for t in first { _ = await t.value }
        for x in 11...14 { _ = await later[x]?.value }
        let left = await fetcher.queued
        #expect(left == 0)
    }

    @Test func nothingIsFetchedForARideThatEnded() async {
        let server = FakeTileServer()
        let fetcher = OSMTileFetcher(loader: { url in try await server.answer(url) })
        let window = TileBakeWindow(behind: 500, ahead: 10_000)
        window.close()
        let rider = await get(fetcher, 1, TileWant(window: window))
        let ahead = await get(fetcher, 2, TileWant(window: window, offset: 100))
        let asked = await server.asked.count
        #expect(!rider && !ahead && asked == 0)
    }

    @Test func aRetryEndsWithTheRide() async {
        let server = FakeTileServer(holding: true)
        let fetcher = OSMTileFetcher(loader: { url in try await server.answer(url) })
        let window = TileBakeWindow(behind: 500, ahead: 10_000)
        await server.set(down: true)
        let tile = Task { await get(fetcher, 1, TileWant(window: window)) }
        while await server.asked.isEmpty { try? await Task.sleep(for: .milliseconds(2)) }
        window.close()
        await server.releaseAll()
        _ = await tile.value
        let asked = await server.asked.count
        #expect(asked == 1)
    }

    @Test func theNearestAheadIsNextAndWhatIsJustBehindLast() {
        let window = TileBakeWindow(behind: 500, ahead: 8_700)
        window.move(to: 10_000)
        let ranks: [Double] = [window.rank(offset: nil, row: 0), window.rank(offset: 10_000, row: 0),
                               window.rank(offset: 10_700, row: 0), window.rank(offset: 10_000, row: -1),
                               window.rank(offset: 14_900, row: 0), window.rank(offset: 9_600, row: 0)]
            .compactMap { $0 }
        let sorted = ranks.sorted()
        #expect(ranks.count == 6)
        #expect(ranks == sorted)
        #expect(window.rank(offset: 9_400, row: 0) == nil)
        #expect(window.rank(offset: 18_800, row: 0) == nil)
    }

    @Test func aRefusalStopsEveryRequestUntilRetryAfter() async {
        let server = FakeTileServer(), clock = FakeClock()
        let fetcher = OSMTileFetcher(loader: { url in try await server.answer(url) }, now: { clock.now })
        let want = TileWant(window: TileBakeWindow(behind: 500, ahead: 10_000))
        await server.set(status: 429, retryAfter: "120")
        let refused = await get(fetcher, 1, want)
        await server.set()
        clock.advance(119)
        let early = await get(fetcher, 2, want)
        let askedEarly = await server.asked.count
        clock.advance(2)
        let after = await get(fetcher, 2, want)
        #expect(!refused && !early && askedEarly == 1 && after)
        await server.set(status: 503, retryAfter: "0")   // still a pause: 10 s
        _ = await get(fetcher, 3, want)
        await server.set()
        clock.advance(9)
        let tooSoon = await get(fetcher, 3, want)
        #expect(!tooSoon)
    }

    @Test(.timeLimit(.minutes(5)))
    func withoutRetryAfterThePauseGrows() async {
        let server = FakeTileServer(holding: true), clock = FakeClock()
        let fetcher = OSMTileFetcher(loader: { url in try await server.answer(url) }, now: { clock.now })
        let want = TileWant(window: TileBakeWindow(behind: 500, ahead: 10_000))
        await server.set(status: 403, retryAfter: "Tue, 15 Sep 2026 10:05:00 GMT")   // a date counts as none
        // Everything on the wire refused at once is one refusal.
        var burst: [Task<Bool, Never>] = []
        for x in 1...4 { burst.append(Task { await get(fetcher, x, want) }) }
        while await server.asked.count < 4 { try? await Task.sleep(for: .milliseconds(2)) }
        await server.releaseAll()
        for t in burst { _ = await t.value }
        clock.advance(61)
        _ = await get(fetcher, 1, want)          // refused again: two minutes now
        clock.advance(61)
        _ = await get(fetcher, 1, want)
        let asked = await server.asked.count
        #expect(asked == 5)
        clock.advance(60)
        await server.set()
        let served = await get(fetcher, 1, want)
        await server.set(status: 403)
        _ = await get(fetcher, 1, want)          // a tile was served since: one minute again
        await server.set()
        clock.advance(61)
        let again = await get(fetcher, 1, want)
        #expect(served && again)
    }

    /// Each failing `get` is three attempts with 1.5 s of pauses.
    @Test(.timeLimit(.minutes(5)))
    func serverErrorsStopTheRequestsOnlyWhenTwoTilesFailInARow() async {
        let server = FakeTileServer(), clock = FakeClock()
        let fetcher = OSMTileFetcher(loader: { url in try await server.answer(url) }, now: { clock.now })
        let want = TileWant(window: TileBakeWindow(behind: 500, ahead: 10_000))
        await server.set(status: 500)
        _ = await get(fetcher, 1, want)
        _ = await get(fetcher, 1, want)          // the same broken tile again
        await server.set()
        let other = await get(fetcher, 2, want)
        #expect(other)
        await server.set(status: 500)
        _ = await get(fetcher, 1, want)          // a tile was served since: starts over
        _ = await get(fetcher, 3, want)          // a second one: the server is down
        await server.set()
        let blocked = await get(fetcher, 4, want)
        clock.advance(61)
        let back = await get(fetcher, 4, want)
        #expect(!blocked && back)
        let asked = await server.asked
        let expected = [1, 1, 1, 1, 1, 1, 2, 1, 1, 1, 3, 3, 3, 4]
        #expect(asked == expected)
    }

    @Test func withoutSignalATileIsAskedForOnceUntilTheServerAnswers() async {
        let server = FakeTileServer()
        let fetcher = OSMTileFetcher(loader: { url in try await server.answer(url) })
        let want = TileWant(window: TileBakeWindow(behind: 500, ahead: 10_000))
        await server.set(down: true)
        _ = await get(fetcher, 1, want)          // three attempts, then: no signal
        let offline = await fetcher.offline
        _ = await get(fetcher, 2, want)
        let asked = await server.asked
        let expected = [1, 1, 1, 2]
        #expect(offline)
        #expect(asked == expected)
        await server.set()
        let back = await get(fetcher, 3, want)
        let stillOffline = await fetcher.offline
        #expect(back && !stillOffline)
    }

    /// Losing the signal drops the queue, and nothing queues until an answer.
    @Test(.timeLimit(.minutes(5)))
    func nothingWaitsInTheQueueWithoutSignal() async {
        let server = FakeTileServer(holding: true)
        let fetcher = OSMTileFetcher(loader: { url in try await server.answer(url) })
        let want = TileWant(window: TileBakeWindow(behind: 500, ahead: 10_000))
        await server.set(down: true)
        var tiles: [Task<Bool, Never>] = []
        for x in 1...4 { tiles.append(Task { await get(fetcher, x, want) }) }
        while await server.asked.count < 4 { try? await Task.sleep(for: .milliseconds(2)) }
        for x in 5...6 { tiles.append(Task { await get(fetcher, x, want) }) }
        while await fetcher.queued < 2 { try? await Task.sleep(for: .milliseconds(2)) }
        await server.releaseAll()
        for t in tiles { _ = await t.value }
        await server.hold()
        let before = await server.asked.count
        var probes: [Task<Bool, Never>] = []
        for x in 7...10 { probes.append(Task { await get(fetcher, x, want) }) }
        while await server.asked.count < before + 4 { try? await Task.sleep(for: .milliseconds(2)) }
        _ = await get(fetcher, 11, want)         // every slot taken: given up at once
        await server.releaseAll()
        for t in probes { _ = await t.value }
        let asked = Set(await server.asked)
        let expected: Set<Int> = [1, 2, 3, 4, 7, 8, 9, 10]
        #expect(asked == expected)
    }

    @Test func aCompositeWithHolesIsBakedAgainAfterAPause() {
        let now = Date(timeIntervalSince1970: 1_000)
        let soon = now.addingTimeInterval(5), past = now.addingTimeInterval(-1)
        #expect(RouteTileCache.needsBake(missing: nil, retryAt: nil, now: now))
        #expect(!RouteTileCache.needsBake(missing: 0, retryAt: nil, now: now))
        #expect(!RouteTileCache.needsBake(missing: 3, retryAt: soon, now: now))
        #expect(RouteTileCache.needsBake(missing: 3, retryAt: past, now: now))
        #expect(!RouteTileCache.needsBake(missing: nil, retryAt: soon, now: now))
    }

    @Test func aNewPositionTileWithHolesIsAskedForAgainAtOnce() {
        let now = Date(timeIntervalSince1970: 1_000)
        let pause = now.addingTimeInterval(RouteTileCache.repairRetrySeconds)
        let new = RouteTileCache.positionRetry(repairing: false, missing: 21, now: now)
        #expect(new == nil)
        #expect(RouteTileCache.needsBake(missing: 21, retryAt: new, now: now))
        let noTile = RouteTileCache.positionRetry(repairing: false, missing: nil, now: now)
        let partRepaired = RouteTileCache.positionRetry(repairing: true, missing: 3, now: now)
        let failedRepair = RouteTileCache.positionRetry(repairing: true, missing: nil, now: now)
        #expect(noTile == pause && partRepaired == pause && failedRepair == pause)
    }
}

/// OpenTopoMap down: the standard map takes over (`AppStatus.checkTopo`).
struct TopoOutageTests {

    private let bormio = CLLocationCoordinate2D(latitude: 46.4665, longitude: 10.3745)

    private func fetcher(_ server: FakeTileServer) -> OSMTileFetcher {
        OSMTileFetcher(maxRetries: 0, loader: { url in try await server.answer(url) })
    }

    @Test func standardTakesOverOnlyWhileItsServerAnswers() async {
        let topoServer = FakeTileServer(), osmServer = FakeTileServer()
        let topo = fetcher(topoServer), osm = fetcher(osmServer)
        func down(was: Bool) async -> Bool {
            await OSMTileFetcher.topoIsDown(was: was, near: bormio, topo: topo, standard: osm)
        }
        let up = await down(was: false)
        #expect(!up)
        let askedOSM = await osmServer.asked.count
        #expect(askedOSM == 0)                       // nothing to compare with
        await topoServer.set(status: 500)
        let outage = await down(was: false)
        #expect(outage)
        // No signal: whatever is on the dash stays.
        await topoServer.set(down: true)
        await osmServer.set(down: true)
        let keepsTopo = await down(was: false)
        let keepsStandard = await down(was: true)
        #expect(!keepsTopo && keepsStandard)
        await topoServer.set()
        let back = await down(was: true)
        #expect(!back)
    }

    @Test func signalComingBackBetweenTheTwoIsNoOutage() async {
        let topoServer = FakeTileServer()
        await topoServer.fail(next: 1)
        let down = await OSMTileFetcher.topoIsDown(was: false, near: bormio, topo: fetcher(topoServer),
                                                   standard: fetcher(FakeTileServer()))
        #expect(!down)
    }

    @Test func holesAreThoseOfTheNearestMap() {
        func tile(metresNorth: Double, missing: Int) -> RouteTile {
            RouteTile(center: CLLocationCoordinate2D(latitude: bormio.latitude + metresNorth / 111_320, longitude: bormio.longitude),
                      jpeg: Data(), pixelSize: .zero, centerPixel: .zero, pxPerDegLon: 1, pxPerDegLat: 1, osmZoom: 15,
                      missing: (0..<missing).map { TileXY(x: $0, y: 0) })
        }
        func holes(_ tiles: [RouteTile]) -> Int { RouteTileCache.holes(in: tiles, near: bormio) }
        #expect(holes([]) == .max)
        #expect(holes([tile(metresNorth: 5_000, missing: 0)]) == .max)      // too far to be drawn here
        #expect(holes([tile(metresNorth: 900, missing: 0), tile(metresNorth: 100, missing: 24)]) == 24)
        #expect(holes([tile(metresNorth: 100, missing: 0)]) == 0)
    }

    @Test func aWebPageIsNoTile() async {
        let topoServer = FakeTileServer()
        await topoServer.serveWebPage()
        let topo = fetcher(topoServer)
        let down = await OSMTileFetcher.topoIsDown(was: false, near: bormio, topo: topo, standard: fetcher(FakeTileServer()))
        #expect(down)
        let want = TileWant(window: TileBakeWindow(behind: 500, ahead: 10_000))
        let tile = try? await topo.fetch(style: .light, z: 15, x: 1, y: 1, want: want)
        #expect(tile == nil)
    }

    @Test func threeFailedTilesInARowAreSuspicious() async {
        let server = FakeTileServer()
        let topo = fetcher(server)
        let want = TileWant(window: TileBakeWindow(behind: 500, ahead: 10_000))
        func get(_ x: Int) async { _ = try? await topo.fetch(style: .light, z: 15, x: x, y: 1, want: want) }
        await server.set(status: 404)
        await get(1)
        await get(2)
        let two = await topo.isFailing
        await get(3)
        let three = await topo.isFailing
        await server.set()
        await get(4)
        let served = await topo.isFailing
        #expect(!two && three && !served)
    }

    @Test func onlyOpenTopoMapHasItsOwnTiles() {
        let topo = MapStyle(palette: .dark, look: .openTopoMap)
        for look in MapLook.allCases where look != .openTopoMap {
            for palette in [MapStyle.Palette.light, .dark] {
                let style = MapStyle(palette: palette, look: look)
                #expect(style.tileCacheNamespace == "osm")
                #expect(style.tileURLTemplate == MapStyle.light.tileURLTemplate)
            }
        }
        #expect(topo.tileCacheNamespace != "osm")
        #expect(OSMTileFetcher.serving(topo) === OSMTileFetcher.openTopoMap)
        #expect(OSMTileFetcher.serving(.dark) === OSMTileFetcher.shared)
        #expect(topo.tileURLTemplate != MapStyle.light.tileURLTemplate)
    }
}
