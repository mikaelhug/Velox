import Foundation
import VeloxCore

/// `RetainGate`: the counting, grace, cancel-on-retain and reset that `StatsStore` and
/// `MachineStatsSampler` share (R1 — identical to HEAD's StatsStore logic).
@MainActor func runRetainGateTests() async {
    section("RetainGate")
    var active = 0, idle = 0
    let gate = RetainGate(grace: .milliseconds(60),
                          onActive: { active += 1 }, onIdle: { idle += 1 })
    equal(gate.isActive, false, "gate starts idle")

    gate.retain()
    equal(active, 1, "first retain activates")
    gate.retain()
    equal(active, 1, "second retain doesn't re-activate")
    equal(gate.count, 2, "count tracks retains")

    gate.release()
    try? await Task.sleep(for: .milliseconds(150))
    equal(idle, 0, "one release of two keeps it active")

    // Pane switch: release-then-retain inside the grace cancels the teardown.
    gate.release()
    gate.retain()
    try? await Task.sleep(for: .milliseconds(150))
    equal(idle, 0, "retain within grace cancels idle")
    equal(active, 1, "retain within grace doesn't re-activate")

    gate.release()
    equal(gate.isActive, true, "still active during grace")
    try? await Task.sleep(for: .milliseconds(200))
    equal(idle, 1, "idle after grace elapses")
    equal(gate.isActive, false, "inactive after grace")

    gate.retain()
    equal(active, 2, "retain after idle re-activates")
    gate.release()
    gate.release()   // over-release clamps at zero
    equal(gate.count, 0, "count never negative")

    gate.retain()
    gate.reset()
    equal(gate.count, 0, "reset clears outstanding retains")
    equal(gate.isActive, false, "reset goes idle")
    check(idle >= 2, "reset runs onIdle")
    let idleAfterReset = idle
    try? await Task.sleep(for: .milliseconds(150))
    equal(idle, idleAfterReset, "reset cancels a pending grace (no double onIdle)")
}
