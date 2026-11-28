import Foundation
import VeloxCore
import Virtualization

// HDR option for macOS guests (MachineDisplayOptions.swift). Pure; touches no files.

@MainActor func runP4HDRTests() {
    section("MachineHDR")

    // Availability truth table (host support injected, so it runs on any host).
    equal(MachineHDR.availability(guest: .linux, hostSupported: true).reason,
          "macOS guests only.", "linux never offers HDR")
    equal(MachineHDR.availability(guest: .macOS, hostSupported: false).reason,
          "Needs macOS 27.3.", "old host blocks HDR")
    let old = OperatingSystemVersion(majorVersion: 27, minorVersion: 2, patchVersion: 9)
    equal(MachineHDR.availability(guest: .macOS, guestVersion: old, hostSupported: true).reason,
          "Needs a macOS 27.3 guest.", "27.2 guest blocks HDR")
    check(MachineHDR.availability(guest: .macOS, guestVersion: nil, hostSupported: true)
            .isAvailable, "unknown guest version stays offered")
    let new = OperatingSystemVersion(majorVersion: 27, minorVersion: 3, patchVersion: 0)
    check(MachineHDR.availability(guest: .macOS, guestVersion: new, hostSupported: true)
            .isAvailable, "27.3 guest on 27.3 host is available")
    check(MachineHDR.guestSupportsHDR(OperatingSystemVersion(majorVersion: 28, minorVersion: 0,
                                                             patchVersion: 0)),
          "28.0 guest supports HDR")
    check(!MachineHDR.guestSupportsHDR(OperatingSystemVersion(majorVersion: 26, minorVersion: 9,
                                                              patchVersion: 9)),
          "26.9 guest does not")

    // Version parsing.
    let p = MachineHDR.parseVersion("27.3")
    check(p?.majorVersion == 27 && p?.minorVersion == 3 && p?.patchVersion == 0,
          "parses 27.3")
    let p3 = MachineHDR.parseVersion("27.3.1")
    check(p3?.patchVersion == 1, "parses 27.3.1")
    check(MachineHDR.parseVersion("") == nil && MachineHDR.parseVersion("27.x") == nil
            && MachineHDR.parseVersion("1.2.3.4") == nil, "rejects junk versions")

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
