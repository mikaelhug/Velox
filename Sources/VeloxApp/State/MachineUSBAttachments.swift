import Foundation
import Observation
@preconcurrency import AccessoryAccess
import VeloxCore

/// Which host USB devices each VM has captured right now (USB passthrough, signed builds).
///
/// The hot-plug itself is `VMManager.attachUSB(accessory:)` / `detachUSB(_:)` on the session's
/// own manager (§10: the one USB attach path); this only remembers the VZ device ids it got
/// back, so the settings pane can show Attach / Detach per device. An entry is valid for the
/// boot it was made in (`MachineLink.generation`, bumped by every start and Force Stop) and
/// only while the session is live: VZ drops hot-plugged devices when the VM stops, and a
/// restore never brings them back (S2). So a captured device blocks Suspend and live
/// checkpoints (`MachineSession.quitSuspendBlocker`, and on the link itself — `MachineLink.beginSuspend`
/// refuses a device recorded as its attach completes) rather than being lost across one: the
/// user detaches it, or a quit shuts the guest down instead. An unplug is pushed by
/// `VMManager.onUSBDisconnect` (§8), never polled.
///
/// Process-wide like `USBAccessoryMonitor.shared`; keyed by machine id.
@MainActor @Observable
final class MachineUSBAttachments {
    static let shared = MachineUSBAttachments()

    /// One captured device.
    struct Attached: Equatable, Identifiable {
        /// The VZ device id, for `detachUSB`.
        let id: UUID
        /// `USBAccessoryInfo.id` at attach time.
        let accessoryID: UInt64
        let name: String
        let idString: String
        /// The session's start generation when attached.
        let generation: Int
    }

    /// Machine id → its attached devices.
    private(set) var attached: [String: [Attached]] = [:]
    /// Machine id → the accessories with an attach or detach in flight.
    private(set) var busy: [String: Set<UInt64>] = [:]
    /// Machine id → the last failure, short (§13). Cleared by the next action.
    private(set) var errors: [String: String] = [:]
    /// The device monitor is retained while any VM holds a device, so an unplug is still seen
    /// with no settings pane open.
    @ObservationIgnored private var retainsMonitor = false

    private init() {}

    /// The devices `session` holds in its current boot.
    func devices(on session: MachineSession) -> [Attached] {
        guard session.isLive else { return [] }
        let gen = session.link.generation
        return (attached[session.id] ?? []).filter { $0.generation == gen }
    }

    /// Whether `session` holds any device in its current boot (`devices(on:)` without the copy).
    func holdsDevice(on session: MachineSession) -> Bool {
        guard session.isLive else { return false }
        let gen = session.link.generation
        return attached[session.id]?.contains { $0.generation == gen } ?? false
    }

    func isBusy(_ accessoryID: UInt64, on session: MachineSession) -> Bool {
        busy[session.id]?.contains(accessoryID) == true
    }

    /// An attach or detach is in flight for `session` (an attach in flight blocks a Suspend
    /// like a captured device: `MachineSession.quitSuspendBlocker`).
    func isBusy(on session: MachineSession) -> Bool {
        !(busy[session.id]?.isEmpty ?? true)
    }

    func error(for session: MachineSession) -> String? { errors[session.id] }

    func clearError(for session: MachineSession) { errors[session.id] = nil }

    /// Capture `device` into `session`'s running VM.
    func attach(_ device: USBAccessoryInfo, to session: MachineSession) async {
        let id = session.id
        guard !isBusy(device.id, on: session) else { return }
        prune(session)
        errors[id] = nil
        // Never into a save (Suspend or live checkpoint) or a boot: a device that lands
        // mid-save is in no saved state, and one captured during a resume races its
        // re-attached media. Running only, like media hot-plug.
        let gate = session.capabilities.hotPlug
        guard gate.isAllowed else { errors[id] = gate.reason ?? MachineLink.busy; return }
        guard let accessory = USBAccessoryMonitor.shared.accessory(for: device.id) else {
            errors[id] = "Device not found."; return
        }
        // The gate above is main's view; the link's hot-plug slot is the atomic one: no save
        // or boot can begin until this attach is recorded on the link (or failed), and none
        // is running now. Released on the VM queue as the attach completes (`Self.attach`),
        // never here on main: a quit waits on it (`whenNoHotPlug`) where main may not drain.
        guard session.link.beginHotPlug() else { errors[id] = MachineLink.busy; return }
        markBusy(device.id, on: id)
        defer { clearBusy(device.id, on: id) }
        let link = session.link
        let gen = link.generation
        Self.listen(link, machineID: id)
        let result = await Self.attach(link, accessory)
        // A stop or restart while attaching: the device went with that boot.
        guard session.isLive, link.generation == gen else { return }
        switch result {
        case .success(let uuid):
            attached[id, default: []].append(Attached(
                id: uuid, accessoryID: device.id, name: device.name,
                idString: device.descriptor.idString, generation: gen))
            syncMonitor()
        case .failure(let error):
            errors[id] = VeloxError.brief(error)
        }
    }

    /// Give a captured device back to the Mac (`VMManager.detachUSB`).
    func detach(_ entry: Attached, from session: MachineSession) async {
        let id = session.id
        guard !isBusy(entry.accessoryID, on: session) else { return }
        errors[id] = nil
        markBusy(entry.accessoryID, on: id)
        defer { clearBusy(entry.accessoryID, on: id) }
        switch await Self.detach(session.link, entry.id) {
        case .success:
            forget(entry.id, machineID: id)
        case .failure(let error):
            // Not running any more: VZ already let it go with the VM.
            if case .vmNotRunning? = error as? VeloxError {
                forget(entry.id, machineID: id)
            } else {
                errors[id] = VeloxError.brief(error)
            }
        }
    }

    /// Drop entries from an earlier boot.
    private func prune(_ session: MachineSession) {
        let gen = session.link.generation
        let live = session.isLive
        attached[session.id]?.removeAll { !live || $0.generation != gen }
        if attached[session.id]?.isEmpty == true { attached[session.id] = nil }
        syncMonitor()
    }

    /// The VM stopped: VZ let its devices go with it.
    func vmEnded(_ machineID: String) {
        guard attached[machineID] != nil else { return }
        attached[machineID] = nil
        syncMonitor()
    }

    private func forget(_ uuid: UUID, machineID: String) {
        attached[machineID]?.removeAll { $0.id == uuid }
        if attached[machineID]?.isEmpty == true { attached[machineID] = nil }
        syncMonitor()
    }

    private func markBusy(_ accessoryID: UInt64, on machineID: String) {
        busy[machineID, default: []].insert(accessoryID)
    }

    private func clearBusy(_ accessoryID: UInt64, on machineID: String) {
        busy[machineID]?.remove(accessoryID)
        if busy[machineID]?.isEmpty == true { busy[machineID] = nil }
    }

    /// Retain the monitor's gate while any device is attached; release it after the last.
    private func syncMonitor() {
        let want = !attached.isEmpty
        guard want != retainsMonitor else { return }
        retainsMonitor = want
        if want { USBAccessoryMonitor.shared.gate.retain() } else { USBAccessoryMonitor.shared.gate.release() }
    }

    // MARK: VM-queue bridges (nonisolated: a closure formed on the main actor traps there, S7)

    /// The manager's one disconnect handler; re-registering replaces it.
    nonisolated private static func listen(_ link: MachineLink, machineID: String) {
        link.manager.onUSBDisconnect { [weak link] uuid in
            link?.releasedPassthrough(uuid)
            DispatchQueue.main.async {
                MainActor.assumeIsolated { shared.forget(uuid, machineID: machineID) }
            }
        }
    }

    /// Attach, releasing the caller's hot-plug slot on the VM queue with the captured device
    /// recorded on the link in the same step (`endHotPlug(capturing:)`): a save that claims the
    /// slot next refuses it, even before main records it here.
    nonisolated private static func attach(_ link: MachineLink,
                                           _ accessory: AAUSBAccessory) async -> Result<UUID, Error> {
        await withCheckedContinuation { (c: CheckedContinuation<Result<UUID, Error>, Never>) in
            link.manager.attachUSB(accessory: accessory) { result in
                link.endHotPlug(capturing: try? result.get())
                c.resume(returning: result)
            }
        }
    }

    nonisolated private static func detach(_ link: MachineLink, _ id: UUID) async -> Result<Void, Error> {
        await withCheckedContinuation { (c: CheckedContinuation<Result<Void, Error>, Never>) in
            link.manager.detachUSB(id) { result in
                // Gone (or VZ already let it go with the VM): no longer blocks a save.
                switch result {
                case .success: link.releasedPassthrough(id)
                case .failure(let error):
                    if case .vmNotRunning? = error as? VeloxError { link.releasedPassthrough(id) }
                }
                c.resume(returning: result)
            }
        }
    }
}
