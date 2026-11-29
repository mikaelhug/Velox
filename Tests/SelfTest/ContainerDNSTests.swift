import Foundation
import VeloxCore

// "Container DNS names" (issue #2): the config field and the resolver-file plan. Pure — no
// porthelper, no /etc/resolver write; the file-state reader runs against a temp file.

@MainActor func runContainerDNSTests() {
    containerDNSConfigTests()
    resolverPlanTruthTable()
    resolverFileStateTests()
    resolverWiringPins()
    portHelperDeclineTests()
}

/// A declined admin prompt lasts the process, not one boot: every engine boot makes its own
/// `PortHelperManager`, so a per-instance flag re-prompted on each nap wake, Restart and
/// workspace switch. Only an explicit user action lifts it. No install is attempted here.
@MainActor private func portHelperDeclineTests() {
    section("Container DNS: porthelper decline is process-wide")
    let was = PortHelperManager.isDeclined
    defer { if was { PortHelperManager.recordDecline() } else { PortHelperManager.clearDecline() } }
    PortHelperManager.clearDecline()
    check(!PortHelperManager.isDeclined, "starts undeclined")
    PortHelperManager.recordDecline()
    _ = PortHelperManager()   // the next boot's manager
    check(PortHelperManager.isDeclined, "a new manager (next boot) still sees the decline")
    PortHelperManager.clearDecline()
    check(!PortHelperManager.isDeclined, "an explicit retry lifts it")

    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .appendingPathComponent("../../Sources").standardizedFileURL
    func source(_ rel: String) -> String {
        (try? String(contentsOf: root.appendingPathComponent(rel), encoding: .utf8)) ?? ""
    }
    let helper = source("VeloxCore/Proxy/PortHelper.swift")
    check(!helper.contains("private var declined"), "no per-instance decline flag")
    check(helper.contains("if installDeclined.value { return nil }"), "install claim honours the decline")
    let app = source("VeloxApp/State/EngineController.swift")
    check(app.components(separatedBy: "PortHelperManager.clearDecline()").count == 2,
          "the app lifts the decline in exactly one place")
    if let retry = app.range(of: "func retryContainerDNS() {") {
        let body = app[retry.upperBound...].prefix(120)
        check(body.contains("PortHelperManager.clearDecline()"), "Settings' Install/Retry lifts it")
    } else { check(false, "retryContainerDNS present") }
    let cli = source("velox/main.swift")
    if let on = cli.range(of: "case \"on\", \"enable\":"),
       let off = cli.range(of: "case \"off\", \"disable\":", range: on.upperBound..<cli.endIndex) {
        check(cli[on.upperBound..<off.lowerBound].contains("PortHelperManager.clearDecline()"),
              "`velox dns on` lifts it")
    } else { check(false, "`velox dns on` case present") }
    check(cli.components(separatedBy: "PortHelperManager.clearDecline()").count == 2,
          "the CLI lifts it only for `velox dns on`")
    check(!source("VeloxCore/VM/EngineRuntime.swift").contains("clearDecline"), "an engine boot never lifts it")
}

/// Source-pinned: every engine start reads the saved setting, so "off" is never undone by a boot.
/// The CLI builds its runtime with the default, which once hard-coded `true` (re-adding the file).
@MainActor private func resolverWiringPins() {
    section("Container DNS: engine start honours the setting")
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .appendingPathComponent("../../Sources").standardizedFileURL
    func source(_ rel: String) -> String {
        (try? String(contentsOf: root.appendingPathComponent(rel), encoding: .utf8)) ?? ""
    }
    let runtime = source("VeloxCore/VM/EngineRuntime.swift")
    check(!runtime.isEmpty, "EngineRuntime source readable")
    check(runtime.contains("containerDNSNames: @escaping @Sendable () -> Bool = { VeloxConfig.load().containerDNSNames }"),
          "runtime default reads the saved setting")
    check(!runtime.contains("= { true }"), "no hard-coded on")
    check(runtime.contains("applyResolver(enabled: setting)"), "engine start goes through applyResolver, read at its turn")
    check(!runtime.contains("names.start()"), "the responder is the front end's, not per boot")
    check(!runtime.contains("setResolver("), "engine start never writes the file directly")
    let app = source("VeloxApp/State/EngineController.swift")
    check(app.contains("containerDNSNames: { dnsSetting.value }"), "app passes its live setting")
    check(app.contains("names.start()"), "app serves the DNS port for its lifetime")
    check(app.contains("NameService.settingNotification") && app.contains("VeloxConfig.load().containerDNSNames"),
          "app adopts a `velox dns on|off` made while open")
    check(app.contains("applyResolver(enabled: { setting.value })"), "Settings apply reads the setting at its turn")
    let cli = source("velox/main.swift")
    check(cli.components(separatedBy: "NameService.postSettingChanged()").count == 3,
          "`velox dns on` and `off` both notify the app to re-apply")
    check(cli.components(separatedBy: "NameService.postSettingChanged(adoptOnly: true)").count == 3,
          "`velox dns on` and `off` both tell the app to adopt the value")
    check(cli.contains("NameService.shared.start()"), "`velox start` serves (or waits for) the DNS port")
    // The app re-applies on the notification: posting it before the CLI's own apply finished
    // raced a second install and admin prompt (the apply chain is per-process).
    // The app's config save writes the whole struct: an adopt that waited for the apply (seconds
    // on an admin prompt) let the app put the stale value back, then see "unchanged".
    for (mode, value, call) in [("on", "true", "applyContainerDNS(true)"),
                                ("off", "false", "applyContainerDNS(false)")] {
        guard let set = cli.range(of: "prefs.containerDNSNames = \(value)\n"),
              let save = cli.range(of: "try prefs.save()", range: set.upperBound..<cli.endIndex),
              let adopt = cli.range(of: "NameService.postSettingChanged(adoptOnly: true)",
                                    range: save.upperBound..<cli.endIndex),
              let apply = cli.range(of: "let applied = \(call)", range: save.upperBound..<cli.endIndex),
              cli.range(of: "NameService.postSettingChanged()", range: apply.upperBound..<cli.endIndex) != nil
        else { check(false, "`velox dns \(mode)` notification shape"); continue }
        check(adopt.lowerBound < apply.lowerBound, "`velox dns \(mode)` has the app adopt before its apply")
        let between = cli[save.upperBound..<apply.lowerBound]
        check(!between.contains("NameService.postSettingChanged()"),
              "`velox dns \(mode)` asks the app to re-apply only after its apply")
    }
    check(app.contains("NameService.isAdoptOnly(note)"), "app tells adopt-only from re-apply")
    check(app.contains("guard fromCLI && apply else {"), "adopt-only never applies")
    check(app.contains("if PortHelperState.isInstalled { applyContainerDNS() }"),
          "a CLI change never re-prompts for a helper the CLI just didn't get")
    check(!app.contains("saved != containerDNSSetting.value else { return }"),
          "the re-apply post is not skipped once the value was adopted")
    let machines = source("VeloxApp/State/MachineController.swift")
    check(machines.contains("engine.containerDNS.responderBound else { return nil }"),
          "VM DNS names shown only while this app serves the port")
    check(cli.contains("ResolverPlan.fileState() == .matches && Updater.appIsRunning()"),
          "`velox vm ls` shows VM DNS names only while the app runs")
    let helper = source("VeloxCore/Proxy/PortHelper.swift")
    check(helper.contains("resolverApplies.withLock"), "resolver applies are serialized process-wide")
}

@MainActor private func containerDNSConfigTests() {
    section("Container DNS: config")
    check(VeloxConfig.default.containerDNSNames, "default is on")
    let decoder = JSONDecoder()
    let legacy = try? decoder.decode(VeloxConfig.self, from: Data(#"{"cpuCount":2}"#.utf8))
    equal(legacy?.containerDNSNames, true, "missing key decodes as on")
    let off = try? decoder.decode(VeloxConfig.self,
                                  from: Data(#"{"containerDNSNames":false}"#.utf8))
    equal(off?.containerDNSNames, false, "explicit off decodes")
    let bad = try? decoder.decode(VeloxConfig.self,
                                  from: Data(#"{"containerDNSNames":"nope","cpuCount":3}"#.utf8))
    equal(bad?.containerDNSNames, true, "malformed value falls back to on")
    equal(bad?.cpuCount, 3, "malformed value keeps other preferences")
    var c = VeloxConfig.default
    c.containerDNSNames = false
    let round = (try? JSONEncoder().encode(c)).flatMap { try? decoder.decode(VeloxConfig.self, from: $0) }
    equal(round?.containerDNSNames, false, "round-trips")
    equal(c.bootSignature(), VeloxConfig.default.bootSignature(), "not in bootSignature (applies live)")
}

@MainActor private func resolverPlanTruthTable() {
    section("Container DNS: ResolverPlan")
    equal(ResolverPlan(enabled: true, fileMatches: true, fileExists: true), .none, "on + matching → none")
    equal(ResolverPlan(enabled: true, fileMatches: false, fileExists: true), .write, "on + stale → write")
    equal(ResolverPlan(enabled: true, fileMatches: false, fileExists: false), .write, "on + absent → write")
    equal(ResolverPlan(enabled: false, fileMatches: true, fileExists: true), .remove, "off + matching → remove")
    equal(ResolverPlan(enabled: false, fileMatches: false, fileExists: true), .remove, "off + stale → remove")
    equal(ResolverPlan(enabled: false, fileMatches: false, fileExists: false), .none, "off + absent → none")
    equal(ResolverPlan(enabled: true, fileMatches: true), .none, "2-arg: on + matches → none")
    equal(ResolverPlan(enabled: true, fileMatches: false), .write, "2-arg: on + no match → write")
    equal(ResolverPlan(enabled: false, fileMatches: true), .remove, "2-arg: off + matches → remove")
    equal(ResolverPlan(enabled: false, fileMatches: false), .none, "2-arg: off + no match → none")
    equal(ResolverPlan(enabled: true, fileMatches: false, fileExists: nil), .write, "nil exists: on → write")
    equal(ResolverPlan(enabled: false, fileMatches: false, fileExists: nil), .none, "nil exists: off → none")
}

@MainActor private func resolverFileStateTests() {
    section("Container DNS: resolver file state")
    equal(ResolverPlan.filePath, "/etc/resolver/velox.local", "resolver path unchanged")
    equal(NamedAccess.dnsPort, 49252, "fixed DNS port unchanged")
    let port = NamedAccess.dnsPort
    check(ResolverPlan.fileText("nameserver 127.0.0.1\nport \(port)\n", matchesPort: port),
          "porthelper format matches")
    check(!ResolverPlan.fileText("nameserver 127.0.0.1\nport \(port)0\n", matchesPort: port),
          "longer port does not match")
    check(!ResolverPlan.fileText("nameserver 10.0.0.1\nport \(port)\n", matchesPort: port),
          "other nameserver does not match")

    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("velox-dns-\(UUID().uuidString)", isDirectory: true)
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let path = dir.appendingPathComponent("velox.local").path
    equal(ResolverPlan.fileState(path: path), .absent, "missing file → absent")
    equal(ResolverPlan.current(enabled: true, path: path), .write, "absent + on → write")
    equal(ResolverPlan.current(enabled: false, path: path), .none, "absent + off → none")
    try? "nameserver 127.0.0.1\nport \(port)\n".write(toFile: path, atomically: true, encoding: .utf8)
    equal(ResolverPlan.fileState(path: path), .matches, "written file → matches")
    equal(ResolverPlan.current(enabled: true, path: path), .none, "matches + on → none")
    equal(ResolverPlan.current(enabled: false, path: path), .remove, "matches + off → remove")
    try? "nameserver 127.0.0.1\nport 5353\n".write(toFile: path, atomically: true, encoding: .utf8)
    equal(ResolverPlan.fileState(path: path), .stale, "other port → stale")
    equal(ResolverPlan.current(enabled: true, path: path), .write, "stale + on → write")
    equal(ResolverPlan.current(enabled: false, path: path), .remove, "stale + off → remove")
}
