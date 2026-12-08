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

    /// Polls without holding the main actor (other suites share it).
    private func waitUntil(_ gate: CompositeGate, queued n: Int) async {
        while await gate.queued < n { try? await Task.sleep(for: .milliseconds(2)) }
    }

    @Test(.timeLimit(.minutes(1)))
    func urgentWaiterGetsTheSlotBeforeEarlierNormalOnes() async {
        let gate = CompositeGate(limit: 1)
        await gate.acquire()                       // the slot is taken
        let order = GateOrder()
        let normal = Task { await gate.acquire(); await order.add("normal"); await gate.release() }
        await waitUntil(gate, queued: 1)
        let urgent = Task { await gate.acquire(urgent: true); await order.add("urgent"); await gate.release() }
        await waitUntil(gate, queued: 2)
        await gate.release()
        // Hand-off: the released slot went to `urgent`, so a newcomer queues
        // behind `normal` instead of slipping in.
        let late = Task { await gate.acquire(); await order.add("late"); await gate.release() }
        await normal.value
        await urgent.value
        await late.value
        #expect(await order.names == ["urgent", "normal", "late"])
        // The slot came back.
        await gate.acquire()
        #expect(await gate.queued == 0)
    }
}
