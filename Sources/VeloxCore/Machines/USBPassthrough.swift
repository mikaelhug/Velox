import Foundation
import Observation
import IOKit
@preconcurrency import AccessoryAccess
@preconcurrency import Virtualization

// USB passthrough for user VMs (macOS 27): AccessoryAccess finds and hands out host USB devices,
// `VZUSBPassthroughDevice` captures one into a running VM's xHCI controller. **Signed builds
// only** — `AAUSBAccessoryManager` needs `com.apple.developer.accessory-access.usb`, which only a
// provisioning profile grants. Unentitled, nothing here touches AccessoryAccess: the monitor stays
// idle and `USBPassthrough.availability` carries `Entitlements.unsignedReason`.
//
// Hot-plugged devices are not part of a saved state, and a restore succeeds only with them left
// out of the config (S2): the caller records what it attached and re-attaches after resume.

// MARK: - Descriptor + identity

/// The fixed 18-byte USB device descriptor (`IOUSBDeviceDescriptor`), little-endian.
public struct USBDeviceDescriptor: Sendable, Equatable, Hashable {
    public let usbVersion: UInt16
    public let deviceClass: UInt8
    public let deviceSubClass: UInt8
    public let deviceProtocol: UInt8
    public let vendorID: UInt16
    public let productID: UInt16
    /// Device release number (BCD).
    public let bcdDevice: UInt16
    public let configurationCount: UInt8

    public init(usbVersion: UInt16 = 0x0200, deviceClass: UInt8 = 0, deviceSubClass: UInt8 = 0,
                deviceProtocol: UInt8 = 0, vendorID: UInt16, productID: UInt16,
                bcdDevice: UInt16 = 0, configurationCount: UInt8 = 1) {
        self.usbVersion = usbVersion; self.deviceClass = deviceClass
        self.deviceSubClass = deviceSubClass; self.deviceProtocol = deviceProtocol
        self.vendorID = vendorID; self.productID = productID
        self.bcdDevice = bcdDevice; self.configurationCount = configurationCount
    }

    /// Parses `AAUSBAccessory.deviceDescriptorData`. Nil unless it is a full device descriptor
    /// (bLength ≥ 18, bDescriptorType 1) — a truncated or foreign blob is rejected, not guessed.
    public init?(data: Data) {
        let b = [UInt8](data)
        guard b.count >= 18, b[0] >= 18, b[1] == 0x01 else { return nil }
        func le16(_ i: Int) -> UInt16 { UInt16(b[i]) | UInt16(b[i + 1]) << 8 }
        self.init(usbVersion: le16(2), deviceClass: b[4], deviceSubClass: b[5],
                  deviceProtocol: b[6], vendorID: le16(8), productID: le16(10),
                  bcdDevice: le16(12), configurationCount: b[17])
    }

    /// "05ac:12a8" — how `lsusb` and System Information print it.
    public var idString: String { String(format: "%04x:%04x", vendorID, productID) }
}

/// One host USB device the monitor can see. `id` is the IORegistry entry id — unique while
/// the device stays plugged in, new on every replug, so never persist it.
public struct USBAccessoryInfo: Sendable, Equatable, Hashable, Identifiable {
    public let id: UInt64
    public let descriptor: USBDeviceDescriptor
    /// Product string, else "vendor:product".
    public let name: String
    public let manufacturer: String?
    public let serialNumber: String?

    public init(id: UInt64, descriptor: USBDeviceDescriptor, product: String?,
                manufacturer: String?, serialNumber: String?) {
        self.id = id
        self.descriptor = descriptor
        let p = product?.trimmingCharacters(in: .whitespaces) ?? ""
        self.name = p.isEmpty ? descriptor.idString : p
        self.manufacturer = Self.clean(manufacturer)
        self.serialNumber = Self.clean(serialNumber)
    }

    private static func clean(_ s: String?) -> String? {
        let t = s?.trimmingCharacters(in: .whitespaces) ?? ""
        return t.isEmpty ? nil : t
    }
}

extension USBAccessoryInfo {
    /// Describes an accessory: its descriptor, plus product/vendor/serial strings read from its
    /// IORegistry entry (an unprivileged property read, no device open). Nil when the
    /// descriptor doesn't parse.
    init?(accessory: AAUSBAccessory) {
        guard let descriptor = USBDeviceDescriptor(data: accessory.deviceDescriptorData) else { return nil }
        let id = accessory.registryID
        var product: String?, vendor: String?, serial: String?
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IORegistryEntryIDMatching(id))
        if service != IO_OBJECT_NULL {
            func string(_ key: String) -> String? {
                IORegistryEntryCreateCFProperty(service, key as CFString, kCFAllocatorDefault, 0)?
                    .takeRetainedValue() as? String
            }
            product = string("USB Product Name") ?? string("kUSBProductString")
            vendor = string("USB Vendor Name") ?? string("kUSBVendorString")
            serial = string("USB Serial Number") ?? string("kUSBSerialNumberString")
            IOObjectRelease(service)
        }
        self.init(id: id, descriptor: descriptor, product: product, manufacturer: vendor,
                  serialNumber: serial)
    }
}

// MARK: - Monitor (main actor)

/// The process's one AccessoryAccess listener: which host USB devices exist right now.
///
/// Runs while `gate` is retained (`RetainGate`, §10): views showing the list retain it, and so
/// does a VM with a passthrough device attached. The first retain registers, the list then
/// follows connect/disconnect events, and the last release (after the gate's grace) stops and
/// forgets it. Nothing registers on an unentitled build. AccessoryAccess allows one registration per listener
/// and presents UI on the app's behalf, so use `shared`, from the regular (Dock) app only —
/// not from the CLI. Logout / fast user switch disconnects every device and reconnects them
/// on return; the list follows.
@MainActor @Observable
public final class USBAccessoryMonitor {
    public static let shared = USBAccessoryMonitor()

    /// Plugged-in devices, by name.
    public private(set) var devices: [USBAccessoryInfo] = []
    /// The last registration failure, short. Nil while healthy.
    public private(set) var lastError: String?

    @ObservationIgnored private var accessories: [UInt64: AAUSBAccessory] = [:]
    @ObservationIgnored private var infos: [UInt64: USBAccessoryInfo] = [:]
    @ObservationIgnored private var listener: Listener?
    /// Bumped on every start/stop, so a late callback from a previous registration is dropped.
    @ObservationIgnored private var generation = 0

    /// Retain while the list is needed; `start`/`stop` follow the first retain and last release.
    public let gate = RetainGate(onActive: { USBAccessoryMonitor.shared.start() },
                                 onIdle: { USBAccessoryMonitor.shared.stop() })

    private init() {}

    /// Start listening. No-op when already listening or when not entitled.
    private func start() {
        guard listener == nil, USBPassthrough.availability.isAllowed else { return }
        generation += 1
        let gen = generation
        // The IORegistry lookups (`USBAccessoryInfo(accessory:)`) run on AccessoryAccess's
        // callback queue; main only stores the result.
        let listener = Listener(
            connect: { accessory in
                guard let info = USBAccessoryInfo(accessory: accessory) else { return }
                Self.onMain { $0.upsert([(accessory, info)], gen) }
            },
            disconnect: { accessory in Self.onMain { $0.remove(accessory.registryID, gen) } })
        self.listener = listener
        // Empty criteria = every USB device.
        AAUSBAccessoryManager.shared.registerListener(listener, matchingCriteria: []) { existing, error in
            let found = existing.compactMap { a in USBAccessoryInfo(accessory: a).map { (a, $0) } }
            Self.onMain { monitor in
                guard monitor.generation == gen else { return }
                if let error {
                    monitor.lastError = USBPassthrough.message(for: error)
                    monitor.listener = nil
                    return
                }
                monitor.lastError = nil
                monitor.upsert(found, gen)
            }
        }
    }

    /// Stop listening and forget the list. Devices already captured by a VM stay attached.
    private func stop() {
        generation += 1
        if let listener {
            AAUSBAccessoryManager.shared.unregisterListener(listener) {}
        }
        listener = nil
        accessories = [:]
        infos = [:]
        devices = []
    }

    /// The AccessoryAccess handle for a listed device, to pass to `VMManager.attachUSB(accessory:)`.
    /// Nil once it is unplugged.
    public func accessory(for id: UInt64) -> AAUSBAccessory? { accessories[id] }

    // Events: AccessoryAccess calls back on its own serial queue; `DispatchQueue.main.async`
    // keeps that order (a `Task` hop could reorder a connect behind its disconnect).
    private nonisolated static func onMain(_ body: @escaping @MainActor @Sendable (USBAccessoryMonitor) -> Void) {
        DispatchQueue.main.async { MainActor.assumeIsolated { body(shared) } }
    }

    private func upsert(_ found: [(AAUSBAccessory, USBAccessoryInfo)], _ gen: Int) {
        guard gen == generation else { return }
        for (accessory, info) in found {
            accessories[info.id] = accessory
            infos[info.id] = info
        }
        publish()
    }

    private func remove(_ id: UInt64, _ gen: Int) {
        guard gen == generation, accessories.removeValue(forKey: id) != nil else { return }
        infos[id] = nil
        publish()
    }

    private func publish() {
        devices = Self.ordered(Array(infos.values))
    }

    /// Display order: by name, then by registry id so identical devices stay put.
    nonisolated static func ordered(_ list: [USBAccessoryInfo]) -> [USBAccessoryInfo] {
        list.sorted {
            let c = $0.name.localizedStandardCompare($1.name)
            return c == .orderedSame ? $0.id < $1.id : c == .orderedAscending
        }
    }

    private final class Listener: NSObject, AAUSBAccessoryListener, @unchecked Sendable {
        let connect: @Sendable (AAUSBAccessory) -> Void
        let disconnect: @Sendable (AAUSBAccessory) -> Void
        init(connect: @escaping @Sendable (AAUSBAccessory) -> Void,
             disconnect: @escaping @Sendable (AAUSBAccessory) -> Void) {
            self.connect = connect; self.disconnect = disconnect
        }
        func usbAccessoryDidConnect(_ usbAccessory: AAUSBAccessory) { connect(usbAccessory) }
        func usbAccessoryDidDisconnect(_ usbAccessory: AAUSBAccessory) { disconnect(usbAccessory) }
    }
}

// MARK: - Gate, device, errors (used by VMManager)

/// Entitlement gate, device and error text; the hot-plug is `VMManager.attachUSB(accessory:)`.
public enum USBPassthrough {
    /// The VM has no xHCI controller to attach to (`VMManager.attachUSB` and VZ's own error).
    public static let noControllerReason = "No USB controller."

    /// Allowed when the binary carries `com.apple.developer.accessory-access.usb`.
    public static var availability: MachineCapability {
        Entitlements.capability(for: .usbAccessory)
    }

    /// The VZ device that captures `accessory` (exclusive: the Mac loses it while attached).
    /// Throws `VeloxError.machine` with a short reason — `Entitlements.unsignedReason` when the
    /// binary is not entitled, so an unsigned build never reaches AccessoryAccess. Thread-safe;
    /// `VMManager` calls it on its queue right before `VZUSBController.attach(device:)`.
    public static func makeDevice(for accessory: AAUSBAccessory) throws -> VZUSBPassthroughDevice {
        guard availability.isAllowed else { throw VeloxError.machine(Entitlements.unsignedReason) }
        do {
            return try VZUSBPassthroughDevice(
                configuration: VZUSBPassthroughDeviceConfiguration(device: accessory))
        } catch {
            throw VeloxError.machine(message(for: error))
        }
    }

    /// A short message for an AccessoryAccess or VZ hot-plug error (§13). `VMManager` passes
    /// a passthrough attach's VZ error through this too.
    public static func message(for error: Error) -> String {
        let e = error as NSError
        switch (e.domain, e.code) {
        case (AAErrorDomain, AAError.Code.accessoryNotAccessible.rawValue): return "In use by another app."
        case (AAErrorDomain, AAError.Code.invalidAccessoryState.rawValue): return "Device not ready."
        case (AAErrorDomain, AAError.Code.accessoryListenerAlreadyRegistered.rawValue): return "Device busy. Try again."
        case (VZErrorDomain, VZError.Code.deviceAlreadyAttached.rawValue): return "Already attached."
        case (VZErrorDomain, VZError.Code.deviceInitializationFailure.rawValue): return "Device failed to attach."
        case (VZErrorDomain, VZError.Code.deviceNotFound.rawValue): return "Device not found."
        case (VZErrorDomain, VZError.Code.usbControllerNotFound.rawValue): return noControllerReason
        default:
            if let v = error as? VeloxError { return v.description }
            return e.localizedDescription
        }
    }
}
