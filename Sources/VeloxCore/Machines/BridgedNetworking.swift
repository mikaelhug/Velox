import Foundation
@preconcurrency import Virtualization

/// A host interface a VM's NIC can bridge to (`MachineSpec.NetworkSpec.bridgeInterface` holds `id`).
public struct BridgeInterface: Sendable, Equatable, Hashable, Identifiable {
    /// BSD name, e.g. `en0`. Stable across reboots; what the spec stores.
    public let id: String
    /// Display name, e.g. "Wi-Fi"; falls back to the BSD name.
    public let name: String

    public init(id: String, name: String?) {
        self.id = id
        let trimmed = name?.trimmingCharacters(in: .whitespaces) ?? ""
        self.name = trimmed.isEmpty ? id : trimmed
    }

    /// Picker label: "Wi-Fi (en0)", or just "en0" when there is no better name.
    public var label: String { name == id ? id : "\(name) (\(id))" }
}

/// Bridged networking (`VZBridgedNetworkDeviceAttachment`) for user VMs — **signed builds
/// only**: it needs `com.apple.vm.networking`, which only a provisioning profile grants. On an
/// ad-hoc build every entry point reports `Entitlements.unsignedReason` and never touches the
/// bridged API, so the mode is visible but inert ("Requires signed build").
///
/// NAT and vmnet NICs are built elsewhere; this is only the bridged case, so the VM
/// configuration builder calls `attachment(interface:)` for `.bridged` and nothing else.
public enum BridgedNetworking {
    /// Allowed when the running binary is entitled; else blocked with the short reason.
    public static var availability: MachineCapability {
        Entitlements.capability(for: .vmNetworking)
    }

    /// Host interfaces VZ can bridge to, sorted by BSD name. Empty when not entitled.
    ///
    /// Cheap and read on demand (opening the picker, validating a start) — there is no
    /// interface-change event worth subscribing to for a picker, and no timer re-reads it (§8).
    public static func interfaces() -> [BridgeInterface] {
        guard availability.isAllowed else { return [] }
        return describe(VZBridgedNetworkInterface.networkInterfaces.map {
            (id: $0.identifier, name: $0.localizedDisplayName)
        })
    }

    /// Pure mapping + ordering of the raw (BSD name, display name) list; duplicates dropped.
    public static func describe(_ raw: [(id: String, name: String?)]) -> [BridgeInterface] {
        var seen = Set<String>()
        return raw.compactMap { entry -> BridgeInterface? in
            guard !entry.id.isEmpty, seen.insert(entry.id).inserted else { return nil }
            return BridgeInterface(id: entry.id, name: entry.name)
        }.sorted { $0.id.localizedStandardCompare($1.id) == .orderedAscending }
    }

    /// Why a spec's bridged NIC can't start right now, or nil when it can. Short (§13).
    /// `available` defaults to the live list; tests pass their own.
    public static func startBlocker(interface id: String?,
                                    entitled: Bool = Entitlements.has(.vmNetworking),
                                    available: [BridgeInterface]? = nil) -> String? {
        guard entitled else { return Entitlements.unsignedReason }
        guard let id, !id.isEmpty else { return "No interface selected." }
        let list = available ?? interfaces()
        return list.contains { $0.id == id } ? nil : "\(id) not available."
    }

    /// The NIC attachment for a `.bridged` spec. Throws the short blocker when unentitled or
    /// when the interface is gone (unplugged adapter) — a start fails loudly rather than
    /// silently falling back to NAT and putting the guest on a different network.
    public static func attachment(interface id: String?) throws -> VZBridgedNetworkDeviceAttachment {
        guard Entitlements.has(.vmNetworking) else {
            throw VeloxError.machine(Entitlements.unsignedReason)
        }
        guard let id, !id.isEmpty else { throw VeloxError.machine("No interface selected.") }
        guard let iface = VZBridgedNetworkInterface.networkInterfaces.first(where: { $0.identifier == id }) else {
            throw VeloxError.machine("\(id) not available.")
        }
        return VZBridgedNetworkDeviceAttachment(interface: iface)
    }
}
