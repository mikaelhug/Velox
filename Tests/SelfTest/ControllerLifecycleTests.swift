import Foundation
import VeloxCore

// G1 controller/lifecycle: the VeloxConfig fields the quit path and the New VM sheet read.
// (The controller, sessions and delegate live in the VeloxApp executable, which the selftest
// can't import; their pure rules — QuitPlan.decide/classify/merge — are pinned by the
// machine model tests.)

@MainActor func runControllerLifecycleTests() {
    section("VeloxConfig: machine quit policy + VM folder")

    func decode(_ json: String) -> VeloxConfig? {
        try? JSONDecoder().decode(VeloxConfig.self, from: Data(json.utf8))
    }

    let d = VeloxConfig.default
    equal(d.machineQuitPolicy, .keepRunning, "default quit policy is Keep Running")
    check(d.machineFolder == nil, "default VM folder is nil (~/.velox/machines)")
    equal(d.machineFolderURL.standardizedFileURL, Paths.machines.standardizedFileURL,
          "nil folder resolves to Paths.machines")

    // An old config.json (no keys) still loads, with the defaults.
    let old = decode(#"{"cpuCount": 3, "memoryGiB": 5}"#)
    check(old != nil, "a config without the new keys decodes")
    equal(old?.machineQuitPolicy, .keepRunning, "missing policy → default")
    equal(old?.cpuCount, 3, "other fields survive")

    // Round trip.
    var c = VeloxConfig.default
    c.machineQuitPolicy = .suspend
    c.machineFolder = "/Volumes/Fast/VMs"
    let data = try? JSONEncoder().encode(c)
    let back = data.flatMap { try? JSONDecoder().decode(VeloxConfig.self, from: $0) }
    equal(back?.machineQuitPolicy, .suspend, "policy round-trips")
    equal(back?.machineFolder, "/Volumes/Fast/VMs", "folder round-trips")
    equal(back?.machineFolderURL.path, "/Volumes/Fast/VMs", "folder URL")
    if let data, let text = String(data: data, encoding: .utf8) {
        check(text.contains("\"machineQuitPolicy\":\"suspend\""), "policy is stored as its raw value")
    }

    // Tolerant: a newer Velox's value, or garbage, never costs the other preferences.
    let newer = decode(#"{"cpuCount": 4, "machineQuitPolicy": "hibernate"}"#)
    equal(newer?.machineQuitPolicy, .keepRunning, "unknown policy → default")
    equal(newer?.cpuCount, 4, "unknown policy keeps the rest")
    let wrongType = decode(#"{"cpuCount": 4, "machineQuitPolicy": 7, "machineFolder": 3}"#)
    check(wrongType != nil, "wrong-typed new keys don't fail the decode")
    equal(wrongType?.machineQuitPolicy, .keepRunning, "wrong-typed policy → default")
    check(wrongType?.machineFolder == nil, "wrong-typed folder → nil")
    let relative = decode(#"{"machineFolder": "VMs"}"#)
    check(relative != nil && relative?.machineFolder == nil, "a relative folder is ignored")
    for policy in QuitPlan.Policy.allCases {
        let json = #"{"machineQuitPolicy": "\#(policy.rawValue)"}"#
        equal(decode(json)?.machineQuitPolicy, policy, "decodes \(policy.rawValue)")
    }

    // Neither field restarts the engine.
    var changed = VeloxConfig.default
    changed.machineQuitPolicy = .shutDown
    changed.machineFolder = "/tmp/vms"
    equal(changed.bootSignature(), VeloxConfig.default.bootSignature(),
          "quit policy and VM folder are not in bootSignature")

    section("QuitPlan.Action.mayAskUser")
    check(QuitPlan.Action.suspend.mayAskUser, "a suspend may fail into the prompt")
    check(QuitPlan.Action.shutDown(deadline: 30, onTimeout: .askUser).mayAskUser,
          "an ask-user shutdown with a deadline may ask")
    check(!QuitPlan.Action.shutDown(deadline: 0, onTimeout: .askUser).mayAskUser,
          "no deadline: never times out into the prompt")
    check(!QuitPlan.Action.shutDown(deadline: 30, onTimeout: .forceStop).mayAskUser,
          "a force-stop shutdown never asks")
}
