import Foundation
import VeloxCore
import AccessoryAccess
import Virtualization

// Signed-build features: the runtime entitlement check, bridged networking and USB passthrough.
// The selftest binary is never provisioned, so the gated paths are exercised in their
// "Requires signed build" form; the pure pieces (value rule, descriptor parse, matching, error
// text) are tested directly.

@MainActor func runEntitlementsTests() {
    entitlementRuleTests()
    entitlementFileTests()
    bridgedNetworkingTests()
    usbDescriptorTests()
    usbMatchTests()
    usbPassthroughGateTests()
}

@MainActor private func entitlementRuleTests() {
    section("Entitlements: value rule")
    check(Entitlements.isGranted(true), "true grants")
    check(!Entitlements.isGranted(false), "false does not grant")
    check(!Entitlements.isGranted(nil), "absent does not grant")
    check(Entitlements.isGranted(["TEAM.group"]), "non-empty array grants")
    check(!Entitlements.isGranted([String]()), "empty array does not grant")
    check(Entitlements.isGranted("TEAM.app"), "non-empty string grants")
    check(!Entitlements.isGranted(""), "empty string does not grant")
    check(!Entitlements.isGranted(1 as Int32), "a raw number is not a grant")
    check(Entitlements.isGranted(kCFBooleanTrue as Any), "CFBoolean true grants")

    section("Entitlements: running process")
    // The selftest is never signed with a provisioning profile.
    check(!Entitlements.has(.vmNetworking), "selftest lacks com.apple.vm.networking")
    check(!Entitlements.has(.usbAccessory), "selftest lacks the AccessoryAccess entitlement")
    equal(Entitlements.has(.vmNetworking), Entitlements.has(.vmNetworking), "cached answer is stable")
    let cap = Entitlements.capability(for: .vmNetworking)
    check(!cap.isAllowed, "unentitled capability is blocked")
    equal(cap.reason, "Requires signed build.", "short unsigned reason")
    check(Entitlements.value(for: "dev.velox.no-such-entitlement") == nil, "unknown key reads nil")
    equal(Entitlement.usbAccessory.rawValue, "com.apple.developer.accessory-access.usb", "USB key")
    equal(Entitlement.vmNetworking.rawValue, "com.apple.vm.networking", "bridged key")
}

@MainActor private func entitlementFileTests() {
    section("Entitlements: files")
    let dir = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .appendingPathComponent("../../Resources/Entitlements").standardizedFileURL
    func plist(_ name: String) -> [String: Any]? {
        guard let data = try? Data(contentsOf: dir.appendingPathComponent(name)) else { return nil }
        return try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
    }
    guard let provisioned = plist("velox-provisioned.entitlements") else {
        check(false, "velox-provisioned.entitlements parses"); return
    }
    for e in Entitlement.allCases {
        check(provisioned[e.rawValue] as? Bool == true, "provisioned grants \(e.rawValue)")
    }
    // The ad-hoc file must never claim a profile-gated key: AMFI would refuse to launch it.
    if let adhoc = plist("velox.entitlements") {
        check(adhoc[Entitlement.usbAccessory.rawValue] == nil, "ad-hoc file has no USB key")
        check(adhoc[Entitlement.vmNetworking.rawValue] == nil, "ad-hoc file has no bridged key")
        check(adhoc[Entitlement.virtualization.rawValue] as? Bool == true, "ad-hoc file keeps virtualization")
        check(adhoc["com.apple.security.device.audio-input"] as? Bool == true,
              "base file grants audio-input (mic under the hardened runtime)")
    } else {
        check(false, "velox.entitlements parses")
    }
}

@MainActor private func bridgedNetworkingTests() {
    section("BridgedNetworking")
    let list = BridgedNetworking.describe([
        (id: "en1", name: "Thunderbolt Ethernet"), (id: "en0", name: "Wi-Fi"),
        (id: "en10", name: nil), (id: "en2", name: "  "), (id: "en0", name: "dup"), (id: "", name: "x"),
    ])
    equal(list.map(\.id), ["en0", "en1", "en2", "en10"], "sorted naturally, deduped, empty dropped")
    equal(list.first?.name, "Wi-Fi", "first wins on a duplicate")
    equal(list.first?.label, "Wi-Fi (en0)", "label shows name and BSD name")
    equal(list.last?.label, "en10", "no name: BSD name alone")
    equal(list[2].name, "en2", "blank name falls back")

    check(!BridgedNetworking.availability.isAllowed, "bridged unavailable on this build")
    equal(BridgedNetworking.interfaces(), [], "no interfaces listed when unentitled")
    equal(BridgedNetworking.startBlocker(interface: "en0"), "Requires signed build.", "unentitled blocker")
    equal(BridgedNetworking.startBlocker(interface: "en0", entitled: true, available: list), nil, "present: ok")
    equal(BridgedNetworking.startBlocker(interface: "en7", entitled: true, available: list),
          "en7 not available.", "unplugged adapter blocks")
    equal(BridgedNetworking.startBlocker(interface: nil, entitled: true, available: list),
          "No interface selected.", "nothing chosen")
    do {
        _ = try BridgedNetworking.attachment(interface: "en0")
        check(false, "attachment refuses when unentitled")
    } catch {
        equal(error.localizedDescription, "Requires signed build.", "attachment refuses when unentitled")
    }
}

@MainActor private func usbDescriptorTests() {
    section("USB descriptor")
    // A real-shaped descriptor: USB 2.0, class 0, VID 0x05ac, PID 0x12a8, bcdDevice 0x0101.
    let bytes: [UInt8] = [18, 1, 0x00, 0x02, 0, 0, 0, 64, 0xac, 0x05, 0xa8, 0x12, 0x01, 0x01, 1, 2, 3, 1]
    let d = USBDeviceDescriptor(data: Data(bytes))
    equal(d?.vendorID, 0x05ac, "vendor id little-endian")
    equal(d?.productID, 0x12a8, "product id little-endian")
    equal(d?.bcdDevice, 0x0101, "bcdDevice")
    equal(d?.usbVersion, 0x0200, "bcdUSB")
    equal(d?.configurationCount, 1, "configurations")
    equal(d?.idString, "05ac:12a8", "vid:pid string")
    check(USBDeviceDescriptor(data: Data(bytes.prefix(17))) == nil, "truncated descriptor rejected")
    var wrongType = bytes; wrongType[1] = 2
    check(USBDeviceDescriptor(data: Data(wrongType)) == nil, "configuration descriptor rejected")
    var short = bytes; short[0] = 9
    check(USBDeviceDescriptor(data: Data(short)) == nil, "bLength < 18 rejected")
}

@MainActor private func usbMatchTests() {
    section("USB matching")
    let desc = USBDeviceDescriptor(vendorID: 0x0781, productID: 0x5581)
    let a = USBAccessoryInfo(id: 10, descriptor: desc, product: "Ultra", manufacturer: "SanDisk", serialNumber: "AAA")
    let b = USBAccessoryInfo(id: 11, descriptor: desc, product: "Ultra", manufacturer: " ", serialNumber: "BBB")
    let anon1 = USBAccessoryInfo(id: 12, descriptor: USBDeviceDescriptor(vendorID: 1, productID: 2),
                                 product: nil, manufacturer: nil, serialNumber: "")
    let anon2 = USBAccessoryInfo(id: 13, descriptor: USBDeviceDescriptor(vendorID: 1, productID: 2),
                                 product: "", manufacturer: nil, serialNumber: nil)
    equal(anon1.name, "0001:0002", "no product string: vid:pid")
    equal(anon1.serialNumber, nil, "empty serial is nil")
    equal(b.manufacturer, nil, "blank manufacturer is nil")

    let ma = a.match
    check(ma.matches(a) && !ma.matches(b), "serial tells identical sticks apart")
    equal(ma.resolve(in: [b, a, anon1])?.id, 10, "resolve finds the serial match")
    let replug = USBAccessoryInfo(id: 99, descriptor: desc, product: "Ultra", manufacturer: nil, serialNumber: "AAA")
    check(ma.matches(replug), "a replug (new registry id) still matches")
    let noSerial = USBDeviceMatch(vendorID: 0x0781, productID: 0x5581)
    check(noSerial.matches(a) && noSerial.matches(b), "serial-less match is vid:pid")
    equal(noSerial.resolve(in: [a, b]), nil, "ambiguous: two candidates resolve to none")
    equal(anon1.match.resolve(in: [anon1, anon2]), nil, "two serial-less twins: ambiguous")
    equal(ma.resolve(in: []), nil, "unplugged: none")

    let json = (try? JSONEncoder().encode(ma)).flatMap { try? JSONDecoder().decode(USBDeviceMatch.self, from: $0) }
    equal(json, ma, "match round-trips through JSON")
    let minimal = try? JSONDecoder().decode(USBDeviceMatch.self, from: Data(#"{"vendorID":1,"productID":2}"#.utf8))
    equal(minimal, USBDeviceMatch(vendorID: 1, productID: 2), "optional fields may be absent")
}

@MainActor private func usbPassthroughGateTests() {
    section("USB passthrough gate")
    check(!USBPassthrough.availability.isAllowed, "USB unavailable on this build")
    equal(USBPassthrough.availability.reason, "Requires signed build.", "short reason")
    let monitor = USBAccessoryMonitor.shared
    monitor.start()
    check(!monitor.isListening, "monitor stays idle when unentitled")
    equal(monitor.devices, [], "no devices when unentitled")
    monitor.stop()

    func msg(_ domain: String, _ code: Int) -> String {
        USBPassthrough.message(for: NSError(domain: domain, code: code))
    }
    equal(msg(AAErrorDomain, AAError.Code.accessoryNotAccessible.rawValue), "In use by another app.", "AA busy")
    equal(msg(AAErrorDomain, AAError.Code.invalidAccessoryState.rawValue), "Device not ready.", "AA state")
    equal(msg(VZErrorDomain, VZError.Code.deviceAlreadyAttached.rawValue), "Already attached.", "VZ already attached")
    equal(msg(VZErrorDomain, VZError.Code.deviceNotFound.rawValue), "Device not found.", "VZ not found")
    equal(msg(VZErrorDomain, VZError.Code.usbControllerNotFound.rawValue), "No USB controller",
          "same wording as VMManager.attachUSB")
    equal(USBPassthrough.message(for: VeloxError.machine("Requires signed build.")),
          "Requires signed build.", "VeloxError passes through")
}
