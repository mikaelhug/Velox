import Foundation
import VeloxCore
import Virtualization

// HDR option for macOS guests (MachineHDR.swift). Pure; touches no files.

@MainActor func runMachineHDRTests() {
    section("MachineHDR")

    // Availability truth table (host support injected, so it runs on any host).
    equal(MachineHDR.availability(guest: .linux, hostSupported: true).reason,
          "Needs a macOS guest.", "linux never offers HDR")
    equal(MachineHDR.availability(guest: .macOS, hostSupported: false).reason,
          "Needs macOS 27.3 on this Mac.", "old host blocks HDR")
    check(MachineHDR.availability(guest: .macOS, hostSupported: true).isAvailable,
          "macOS guest on a 27.3 host is available")

    // Host gate matches the running OS (27.2 today: inert; 27.3+: writes explicitly).
    let osIs273 = ProcessInfo.processInfo.isOperatingSystemAtLeast(MachineHDR.minimumVersion)
    if !osIs273 {
        check(!MachineHDR.hostSupportsHDR, "host below 27.3 reports no HDR")
    }

    // Display built from the spec only, deterministic, HDR written explicitly when possible.
    for hdr in [false, true] {
        var spec = MachineSpec.DisplaySpec.default(for: .macOS)
        spec.hdr = hdr
        let a = spec.macDisplayConfiguration()
        let b = spec.macDisplayConfiguration()
        equal(a.widthInPixels, spec.widthPixels, "display width from spec (hdr \(hdr))")
        equal(a.heightInPixels, spec.heightPixels, "display height from spec (hdr \(hdr))")
        equal(a.pixelsPerInch, spec.pixelsPerInch, "display ppi from spec (hdr \(hdr))")
        equal(a.hdrEnabled, b.hdrEnabled, "two builds agree on HDR (hdr \(hdr))")
        if MachineHDR.hostSupportsHDR {
            equal(a.hdrEnabled, hdr, "enableHDR written explicitly (hdr \(hdr))")
        } else {
            check(a.hdrEnabled == nil, "no HDR property below 27.3 (hdr \(hdr))")
            check(!a.applyHDR(hdr), "applyHDR is a no-op below 27.3 (hdr \(hdr))")
        }
    }
}
