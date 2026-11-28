import Foundation
import Virtualization

/// HDR for macOS guests (`VZMacGraphicsDisplayConfiguration.enableHDR`, macOS 27.3+).
///
/// The one place that knows how HDR reaches VZ. `MachineConfigurationBuilder` calls
/// `MachineSpec.DisplaySpec.macDisplayConfiguration()` (or `applyHDR(_:)` on a display it built
/// itself); the GUI reads `MachineHDR.availability(…)` to enable/disable the toggle and show
/// its short reason (§13). Nothing else may touch `enableHDR`.
///
/// Two version gates, both required for HDR output (Apple, `enableHDR` docs):
/// - **Host**: the property exists from macOS 27.3. Below that the setting is inert.
/// - **Guest**: the guest must run macOS 27.3 or later, else VZ shows SDR.
///
/// Even with both, HDR is only *allowed*: VZ maps to SDR when the host screen the view is on
/// is SDR or has headroom <= 2.0, and re-evaluates when the window moves screens. HDR costs
/// power, so Velox keeps it **off unless the user opts in** — `DisplaySpec.hdr` defaults to
/// `false`, and the builder always writes the value explicitly (VZ's own default is `true`), so
/// the built configuration is a pure function of the spec (SUMMARY change 11).
public enum MachineHDR {
    /// First host and guest release with VM HDR.
    public static let minimumVersion = OperatingSystemVersion(majorVersion: 27, minorVersion: 3,
                                                              patchVersion: 0)

    /// KVC key / ObjC property name. The macOS 27.2 SDK the project builds against does not
    /// declare `enableHDR`, so it is set through the ObjC runtime; once `XCODE_MAJOR`'s SDK
    /// carries it, `applyHDR(_:)` can switch to the typed property with no API change here.
    static let propertyKey = "enableHDR"
    private static let setter = NSSelectorFromString("setEnableHDR:")

    /// The host framework implements `enableHDR` (macOS 27.3+). Cheap; safe to read anywhere.
    public static var hostSupportsHDR: Bool {
        guard #available(macOS 27.3, *) else { return false }
        return VZMacGraphicsDisplayConfiguration.instancesRespond(to: setter)
    }

    /// Whether a guest of this macOS version can output HDR. `nil` (version not recorded,
    /// e.g. a bundle imported without its restore image info) is treated as "maybe": the
    /// option stays offered and VZ simply shows SDR if the guest can't.
    public static func guestSupportsHDR(_ guestVersion: OperatingSystemVersion?) -> Bool {
        guard let v = guestVersion else { return true }
        return (v.majorVersion, v.minorVersion, v.patchVersion)
            >= (minimumVersion.majorVersion, minimumVersion.minorVersion,
                minimumVersion.patchVersion)
    }

    /// Whether the HDR toggle is usable for a VM, and why not.
    public enum Availability: Equatable, Sendable {
        case available
        /// Toggle disabled; `reason` is short UI text (§13).
        case unavailable(reason: String)

        public var isAvailable: Bool { self == .available }
        public var reason: String? {
            if case .unavailable(let r) = self { return r }
            return nil
        }
    }

    /// Hint shown next to an enabled toggle (Apple asks apps to mention the power cost).
    public static let powerHint = "Uses more power."

    /// Pure: whether the HDR option applies to `guest` on a host where `hostSupported` holds.
    /// Order: guest kind, then host, then guest version — the first blocker is the one shown.
    public static func availability(guest: MachineSpec.Guest,
                                    guestVersion: OperatingSystemVersion? = nil,
                                    hostSupported: Bool = MachineHDR.hostSupportsHDR)
        -> Availability {
        guard guest == .macOS else { return .unavailable(reason: "macOS guests only.") }
        guard hostSupported else { return .unavailable(reason: "Needs macOS 27.3.") }
        guard guestSupportsHDR(guestVersion) else {
            return .unavailable(reason: "Needs a macOS 27.3 guest.")
        }
        return .available
    }

    /// Parses a `sw_vers`-style string ("27.3", "27.3.1") into a version. `nil` on junk.
    public static func parseVersion(_ string: String) -> OperatingSystemVersion? {
        let parts = string.trimmingCharacters(in: .whitespaces).split(separator: ".")
        guard (1...3).contains(parts.count) else { return nil }
        var ints: [Int] = []
        for p in parts {
            guard let n = Int(p), n >= 0 else { return nil }
            ints.append(n)
        }
        while ints.count < 3 { ints.append(0) }
        return OperatingSystemVersion(majorVersion: ints[0], minorVersion: ints[1],
                                      patchVersion: ints[2])
    }
}

extension VZMacGraphicsDisplayConfiguration {
    /// Writes `enableHDR` explicitly (never left at VZ's `true` default). Returns `true` when
    /// the host framework took the value, `false` on a host below 27.3 — where the display is
    /// SDR anyway, so the caller needs no fallback.
    @discardableResult
    public func applyHDR(_ enabled: Bool) -> Bool {
        guard MachineHDR.hostSupportsHDR else { return false }
        setValue(NSNumber(value: enabled), forKey: MachineHDR.propertyKey)
        return true
    }

    /// The current `enableHDR`, or `nil` on a host without the property.
    public var hdrEnabled: Bool? {
        guard MachineHDR.hostSupportsHDR else { return nil }
        return (value(forKey: MachineHDR.propertyKey) as? NSNumber)?.boolValue
    }
}

extension MachineSpec.DisplaySpec {
    /// The macOS guest's display, built only from the spec's stored pixel size and PPI (never
    /// from `NSScreen` — a restore must see identical hardware, S2), with HDR applied. For the
    /// builder's `VZMacGraphicsDeviceConfiguration.displays` (macOS guests only; Linux uses
    /// virtio-gpu, and `MachineSpec.validate()` rejects `hdr` there).
    public func macDisplayConfiguration() -> VZMacGraphicsDisplayConfiguration {
        let display = VZMacGraphicsDisplayConfiguration(widthInPixels: widthPixels,
                                                        heightInPixels: heightPixels,
                                                        pixelsPerInch: pixelsPerInch)
        display.applyHDR(hdr)
        return display
    }
}
