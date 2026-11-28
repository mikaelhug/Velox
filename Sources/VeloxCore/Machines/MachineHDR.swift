import Foundation
import Virtualization

/// HDR for macOS guests (`VZMacGraphicsDisplayConfiguration.enableHDR`, macOS 27.3+).
///
/// The one place that knows how HDR reaches VZ. `MachineConfigurationBuilder` calls
/// `MachineSpec.DisplaySpec.macDisplayConfiguration()` (or `applyHDR(_:)` on a display it built
/// itself); the GUI reads `MachineHDR.availability(…)` to enable/disable the toggle and show
/// its short reason (§13). Nothing else may touch `enableHDR`.
///
/// The host must run macOS 27.3 (the property's first release; below it the setting is inert).
/// The guest needs 27.3 too, but an older one simply shows SDR, so only the host gates the
/// toggle. Even then HDR is only *allowed*: VZ maps to SDR when the host screen the view is on
/// is SDR or has headroom <= 2.0, and re-evaluates when the window moves screens. HDR costs
/// power, so Velox keeps it **off unless the user opts in** — `DisplaySpec.hdr` defaults to
/// `false`, and the builder always writes the value explicitly (VZ's own default is `true`), so
/// the built configuration is a pure function of the spec — the rule restore depends on.
public enum MachineHDR {
    /// First host release with VM HDR.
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
    /// Order: guest kind, then host — the first blocker is the one shown.
    public static func availability(guest: MachineSpec.Guest,
                                    hostSupported: Bool = MachineHDR.hostSupportsHDR)
        -> Availability {
        guard guest == .macOS else { return .unavailable(reason: "Needs a macOS guest.") }
        guard hostSupported else { return .unavailable(reason: "Needs macOS 27.3 on this Mac.") }
        return .available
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
    package var hdrEnabled: Bool? {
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
