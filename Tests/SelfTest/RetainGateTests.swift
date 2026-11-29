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

    await runSamplerScopeTests()
}

/// `MachineStatsSampler`'s two gates: `gate` (any retain — discovery triggers armed) and
/// `measureGate` (measuring retains only — the 1 Hz tick). A presence retain (the sidebar
/// status bar, the menu-bar header) arms discovery without ever starting the tick, and a
/// measuring retain's pane switch stays inside its own grace. The sampler lives in the app
/// target, which the selftest can't link, so the composition is driven here with the same
/// `RetainGate` and its wiring is source-pinned below.
@MainActor private func runSamplerScopeTests() async {
    section("MachineStatsSampler scopes (presence arms, measures nothing)")
    var armed = false, measuring = false
    let gate = RetainGate(grace: .milliseconds(40),
                          onActive: { armed = true }, onIdle: { armed = false })
    let measureGate = RetainGate(grace: .milliseconds(40),
                                 onActive: { measuring = true }, onIdle: { measuring = false })
    enum Scope { case all, velox, presence }
    func retain(_ s: Scope) { gate.retain(); if s != .presence { measureGate.retain() } }
    func release(_ s: Scope) { gate.release(); if s != .presence { measureGate.release() } }

    retain(.presence)
    equal(armed, true, "presence arms the triggers")
    equal(measuring, false, "presence alone measures nothing (no tick)")
    retain(.velox)
    equal(measuring, true, "a .velox retain measures")
    release(.velox)
    equal(measuring, true, "measuring lingers through its grace (pane switch)")
    try? await Task.sleep(for: .milliseconds(120))
    equal(measuring, false, "measuring stops after its grace while presence still holds")
    equal(armed, true, "presence keeps the triggers armed")
    release(.presence)
    try? await Task.sleep(for: .milliseconds(120))
    equal(armed, false, "idle after the last retain's grace")

    // The wiring in the app target.
    let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .appendingPathComponent("../../Sources/VeloxApp").standardizedFileURL
    func source(_ path: String) -> String {
        (try? String(contentsOf: sources.appendingPathComponent(path), encoding: .utf8)) ?? ""
    }
    let sampler = source("State/MachineStatsSampler.swift")
    let root = source("Shell/RootView.swift")
    let menu = source("Shell/MenuBarContentView.swift")
    let controller = source("State/MachineController.swift")
    check(!sampler.isEmpty && !root.isEmpty && !menu.isEmpty && !controller.isEmpty,
          "sampler scope sources readable")
    check(sampler.contains("case all, velox, presence"), "sampler has a presence scope")
    check(sampler.contains("if scope != .presence { measureGate.retain() }")
          && sampler.contains("if scope != .presence { measureGate.release() }"),
          "a presence retain never holds the measuring gate")
    check(sampler.contains("let wanted = isActive && processes.contains(where: isMeasured)"),
          "the tick runs only for measured processes")
    check(root.contains("retainer(.presence)"), "the sidebar status bar retains presence")
    check(menu.contains("retainer(.presence)"), "the menu-bar header retains presence")
    check(controller.contains("process.key != ownEngineKey"),
          "this app's exiting engine process never reads as velox start's")
    check(root.contains("SidebarSelectionRequest.shared.selectsLocalHost { remotes.select(.local) }"),
          "an engine-logs request selects This Mac")
}
