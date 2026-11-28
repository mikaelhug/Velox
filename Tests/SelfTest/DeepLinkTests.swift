import Foundation
import VeloxCore

@MainActor func runDeepLinkTests() {
    section("MachineDeepLink")
    let id = "0a1b2c3d"
    equal(MachineDeepLink(url: URL(string: "velox://vm/\(id)")!), .open(id), "open link parses")
    equal(MachineDeepLink(url: URL(string: "VELOX://VM/\(id)/start")!), .start(id), "scheme/host case-insensitive")
    equal(MachineDeepLink(url: URL(string: "velox://vm/\(id)/stop")!), .stop(id), "stop link parses")
    check(MachineDeepLink(url: URL(string: "velox://vm/\(id)/reboot")!) == nil, "unknown verb rejected")
    check(MachineDeepLink(url: URL(string: "velox://vm/\(id)/start/x")!) == nil, "extra component rejected")
    check(MachineDeepLink(url: URL(string: "velox://vm/XYZ")!) == nil, "bad id rejected")
    check(MachineDeepLink(url: URL(string: "other://vm/\(id)")!) == nil, "wrong scheme rejected")
    check(MachineDeepLink(url: URL(string: "velox://host/\(id)")!) == nil, "wrong host rejected")
    for link in [MachineDeepLink.open(id), .start(id), .stop(id)] {
        equal(link.url.flatMap(MachineDeepLink.init(url:)), link, "url round-trips: \(link)")
    }
    equal(MachineDeepLink.open(id).url?.absoluteString, "velox://vm/\(id)", "canonical open link")

    section("VeloxConfig.machineFolderURL")
    var config = VeloxConfig.default
    config.machineFolder = nil
    equal(config.machineFolderURL, Paths.machines, "unset is ~/.velox/machines")
    config.machineFolder = ""
    equal(config.machineFolderURL, Paths.machines, "empty is ~/.velox/machines")
    config.machineFolder = "~/VMs"
    equal(config.machineFolderURL.path, (("~/VMs" as NSString).expandingTildeInPath), "tilde expanded")
    config.machineFolder = "/Volumes/X/VMs"
    equal(config.machineFolderURL.path, "/Volumes/X/VMs", "absolute kept")
}
