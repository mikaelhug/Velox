import Foundation
import Security

/// An entitlement Velox cares about at runtime.
///
/// USB passthrough and bridged networking need entitlements an ad-hoc build cannot carry: Apple
/// grants them only through a Developer ID provisioning profile (`velox-provisioned.entitlements`
/// + an embedded profile). Adding them to an ad-hoc signature does not degrade gracefully — AMFI
/// refuses to launch the app — so the *shipped* binary either has them or doesn't, and the GUI
/// asks the running process which one it is rather than guessing from a build flag.
/// vmnet shared/host networks are NOT here: `com.apple.security.virtualization` covers them (S9).
public enum Entitlement: String, CaseIterable, Sendable {
    /// Every VM. Always present on a runnable build.
    case virtualization = "com.apple.security.virtualization"
    /// `AAUSBAccessoryManager` (AccessoryAccess) — USB passthrough. Profile-gated.
    case usbAccessory = "com.apple.developer.accessory-access.usb"
    /// `VZBridgedNetworkDeviceAttachment`. Apple-managed, granted via DTS. Profile-gated.
    case vmNetworking = "com.apple.vm.networking"
    /// Host microphone into a guest under the hardened runtime.
    case audioInput = "com.apple.security.device.audio-input"
}

/// Reads the running process's own code-signature entitlements (`SecTaskCopyValueForEntitlement`).
///
/// The answer cannot change while the process lives, so each key is read once and cached;
/// `has` is cheap enough for a SwiftUI body. Thread-safe.
public enum Entitlements {
    /// Short reason a profile-gated feature is off (§13). The cause is signing: only a build
    /// with a provisioning profile carries the entitlement.
    public static let unsignedReason = "Not available in this build."

    /// True when the running binary carries `entitlement` with a granting value.
    public static func has(_ entitlement: Entitlement) -> Bool {
        cache.withLock { cache in
            if let known = cache[entitlement] { return known }
            let granted = isGranted(value(for: entitlement.rawValue))
            cache[entitlement] = granted
            return granted
        }
    }

    /// The feature's availability: `.allowed` when entitled, else blocked with `unsignedReason`.
    /// Reuses `MachineCapability` so settings rows render it like every other gate.
    public static func capability(for entitlement: Entitlement) -> MachineCapability {
        has(entitlement) ? .allowed : .blocked(unsignedReason)
    }

    /// The raw entitlement value of the current process, or nil (absent, or no signature).
    public static func value(for key: String) -> Any? {
        guard let task = SecTaskCreateFromSelf(nil) else { return nil }
        var error: Unmanaged<CFError>?
        let value = SecTaskCopyValueForEntitlement(task, key as CFString, &error)
        error?.release()
        return value
    }

    /// Whether an entitlement value grants it. Pure, so the rule is testable without signing:
    /// a boolean must be true; a string or array (team-scoped entitlements) must be non-empty;
    /// anything else — absent, false, an empty list — does not grant.
    public static func isGranted(_ value: Any?) -> Bool {
        switch value {
        case let b as Bool: return b
        case let s as String: return !s.isEmpty
        case let a as [Any]: return !a.isEmpty
        default: return false
        }
    }

    private static let cache = Locked<[Entitlement: Bool]>([:])
}
