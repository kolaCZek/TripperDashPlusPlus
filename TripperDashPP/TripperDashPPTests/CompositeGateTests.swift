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
