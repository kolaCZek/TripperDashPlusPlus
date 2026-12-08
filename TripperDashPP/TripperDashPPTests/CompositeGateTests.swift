//
//  CompositeGateTests.swift
//  TripperDashPPTests
//
//  The stitch gate serves the urgent lane (the composite around the rider,
//  on the dash now) before the queued corridor look-ahead, and hands a
//  released slot over instead of freeing it.
//

import Testing
@testable import TripperDashPP

private actor GateOrder {
    private(set) var names: [String] = []
    func add(_ name: String) { names.append(name) }
}

struct CompositeGateTests {

    @Test func urgentWaiterGetsTheSlotBeforeEarlierNormalOnes() async {
        let gate = CompositeGate(limit: 1)
        await gate.acquire()                       // the slot is taken
        let order = GateOrder()
        let normal = Task { await gate.acquire(); await order.add("normal"); await gate.release() }
        while await gate.queued < 1 { await Task.yield() }
        let urgent = Task { await gate.acquire(urgent: true); await order.add("urgent"); await gate.release() }
        while await gate.queued < 2 { await Task.yield() }
        await gate.release()
        await normal.value
        await urgent.value
        #expect(await order.names == ["urgent", "normal"])
        // Both slots came back: a fresh acquire doesn't wait.
        await gate.acquire()
        #expect(await gate.queued == 0)
    }
}
