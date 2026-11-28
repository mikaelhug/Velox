import Foundation
import Observation
import VeloxCore

/// The settings window's draft of one VM's `config.json`.
///
/// Edits land in `draft`; **Apply** writes only the fields that differ from `baseline`
/// (`merge`), through `MachineBundle.updateSpec` — never a whole in-memory spec, so a running
/// session's own bookkeeping and a concurrent rename are never reverted. A change to the
/// built hardware (`hardwareFingerprint` differs) also holds the bundle's run lock across the
/// write — §11: never edit a VM that has its disks open — and discards a saved state only
/// with the user's consent (the saved-state invariant). Disks are added and grown only by
/// `MachineOperations` (§10); Time Machine too.
@MainActor
@Observable
final class MachineSettingsModel {
    let id: String
    private(set) var baseline: MachineSpec?
    var draft: MachineSpec?
    private(set) var loadError: String?
    /// Last failure, short (§13). Cleared by the next action.
    var error: String?
    private(set) var busy = false
    private(set) var networks: [MachineNetwork] = []
    /// The vmnet manifest could not be read (§11/§14: fail loudly). `networks` is then empty,
    /// never a stale or substituted list. Short (§13); `networksErrorDetail` has the cause.
    private(set) var networksError: String?
    private(set) var networksErrorDetail: String?
    private(set) var bridges: [BridgeInterface] = []
    /// Allocated bytes per disk id.
    private(set) var allocated: [String: Int64] = [:]
    /// Install-media paths (on disk at the last load) that no longer exist. Checked off main.
    private(set) var mediaMissing: Set<String> = []

    init(id: String) { self.id = id }

    var isDirty: Bool { draft != nil && draft != baseline }

    /// The draft changes the built hardware (so it needs the VM off).
    var hardwareDirty: Bool {
        guard let baseline, let draft else { return false }
        return MachineSpec.settingsChangeHardware(base: baseline, draft: draft)
    }

    /// Why Apply is refused, short. Nil when the draft is valid.
    var draftProblem: String? {
        guard let draft, isDirty else { return nil }
        do { try draft.validate(); return nil }
        catch { return VeloxError.brief(error) }
    }

    // MARK: Load

    /// Read the spec, networks and disk usage off main. On appear and after each write.
    func load(bundle: MachineBundle) async {
        struct Loaded: Sendable {
            let spec: MachineSpec
            let networks: Result<[MachineNetwork], Error>
            let bridges: [BridgeInterface]
            let allocated: [String: Int64]
            let mediaMissing: Set<String>
        }
        let result: Result<Loaded, Error> = await Task.detached(priority: .userInitiated) {
            do {
                let spec = try bundle.loadSpec()
                let nets = Self.readNetworks()
                var used: [String: Int64] = [:]
                for disk in spec.disks {
                    let url = bundle.diskURL(disk)
                    // A missing disk shows no usage, not 0 bytes.
                    if FileManager.default.fileExists(atPath: url.path) {
                        used[disk.id] = Storage.allocatedBytes(url)
                    }
                }
                var missing: Set<String> = []
                if let media = spec.installMedia,
                   !FileManager.default.fileExists(atPath: media.path) {
                    missing.insert(media.path)
                }
                return .success(Loaded(spec: spec, networks: nets,
                                       bridges: BridgedNetworking.interfaces(), allocated: used,
                                       mediaMissing: missing))
            } catch {
                return .failure(error)
            }
        }.value
        switch result {
        case .success(let loaded):
            loadError = nil
            adoptNetworks(loaded.networks)
            bridges = loaded.bridges
            allocated = loaded.allocated
            mediaMissing = loaded.mediaMissing
            rebase(onto: loaded.spec)
        case .failure(let error):
            loadError = VeloxError.brief(error)
        }
    }

    /// Read the vmnet manifest, keeping its error: a corrupt `networks.json` must not read
    /// as "no networks" (the selected one would look deleted).
    nonisolated private static func readNetworks() -> Result<[MachineNetwork], Error> {
        Result { try MachineNetworkStore.load().networks }
    }

    private func adoptNetworks(_ result: Result<[MachineNetwork], Error>) {
        switch result {
        case .success(let all):
            networks = all
            networksError = nil
            networksErrorDetail = nil
        case .failure(let failure):
            networks = []
            networksError = "Network list unreadable."
            networksErrorDetail = VeloxError.describe(failure)
        }
    }

    /// Adopt a newer on-disk spec, keeping the user's unapplied edits on top of it.
    func rebase(onto spec: MachineSpec) {
        guard let baseline, let draft else {
            self.baseline = spec
            self.draft = spec
            return
        }
        guard spec != baseline else { return }
        var next = spec
        next.mergeSettings(from: baseline, to: draft)
        self.baseline = spec
        self.draft = next
    }

    func revert() {
        draft = baseline
        error = nil
    }

    // MARK: Apply

    /// Write the draft. `discardingSavedState`: the user confirmed the capability's text.
    func apply(bundle: MachineBundle, discardingSavedState: Bool) async -> Bool {
        guard let base = baseline, let draft, isDirty, !busy else { return false }
        busy = true
        error = nil
        defer { busy = false }
        let id = id
        let result: Result<MachineSpec, Error> = await Task.detached(priority: .userInitiated) {
            do {
                return .success(try MachineOperations.editSpec(
                    id: id, base: base, draft: draft, discardingSavedState: discardingSavedState))
            } catch {
                return .failure(error)
            }
        }.value
        switch result {
        case .success(let written):
            self.baseline = written
            self.draft = written
            // Re-list networks (a vmnet change reserved an IP) and disk usage.
            await load(bundle: bundle)
            return true
        case .failure(let failure):
            self.error = VeloxError.brief(failure)
            return false
        }
    }

    // MARK: Disks, Time Machine, networks (immediate)

    func addDisk(bundle: MachineBundle, sizeBytes: UInt64,
                 bus: MachineSpec.DiskSpec.Bus, discardingSavedState: Bool) async -> Bool {
        let id = id
        return await run(bundle: bundle) {
            _ = try MachineOperations.addDisk(id: id, sizeBytes: sizeBytes, bus: bus,
                                              discardingSavedState: discardingSavedState)
        }
    }

    func growDisk(bundle: MachineBundle, diskID: String, toBytes bytes: UInt64,
                  discardingSavedState: Bool) async -> Bool {
        let id = id
        return await run(bundle: bundle) {
            try MachineOperations.growDisk(id: id, diskID: diskID, toBytes: bytes,
                                           discardingSavedState: discardingSavedState)
        }
    }

    func removeDisk(bundle: MachineBundle, diskID: String,
                    discardingSavedState: Bool) async -> Bool {
        let id = id
        return await run(bundle: bundle) {
            try MachineOperations.removeDisk(id: id, diskID: diskID,
                                             discardingSavedState: discardingSavedState)
        }
    }

    func setTimeMachineExcluded(bundle: MachineBundle, _ excluded: Bool) async {
        let id = id
        _ = await run(bundle: bundle) { try MachineOperations.setTimeMachineExcluded(id: id, excluded) }
    }

    /// Last network failure, short (§13) — "Used by Box." and the like, straight from
    /// `MachineNetworkStore`'s own checks. Cleared by the next network action.
    var networkError: String?

    /// Create a vmnet network and select it in the draft (applied with the rest).
    func createNetwork(name: String, mode: MachineNetwork.Mode) async -> Bool {
        guard let network = await networkOp({ try MachineNetworkStore.create(name: name, mode: mode) })
        else { return false }
        draft?.network.mode = .vmnet
        draft?.network.networkID = network.id
        return true
    }

    /// Save the editor's fields (`MachineNetworkStore.update(id:…)`, field-wise: reservations
    /// a VM made meanwhile are kept). A live network applies it once its VMs stop.
    func updateNetwork(id: String, name: String, mode: MachineNetwork.Mode,
                       forwards: [MachineNetwork.PortForward]) async -> Bool {
        await networkOp {
            try MachineNetworkStore.update(id: id, name: name, mode: mode, forwards: forwards)
        } != nil
    }

    /// Delete a network (`MachineNetworkStore.remove`: refused while a VM is on it).
    func removeNetwork(id: String) async -> Bool {
        await networkOp { try MachineNetworkStore.remove(id: id) } != nil
    }

    /// Move an unreadable `networks.json` aside (kept, not deleted) and start an empty list.
    /// User-initiated only; refused if the file reads correctly by now.
    func resetNetworkList() async -> Bool {
        await networkOp { _ = try MachineNetworkStore.quarantineCorruptManifest() } != nil
    }

    /// One off-main network write, then a re-list (both read the manifest from disk). Nil on
    /// failure, which lands in `networkError`.
    private func networkOp<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async -> T? {
        guard !busy else { return nil }
        busy = true
        networkError = nil
        defer { busy = false }
        let result: Result<(T, Result<[MachineNetwork], Error>), Error> =
            await Task.detached(priority: .userInitiated) {
            do {
                let value = try work()
                return .success((value, Self.readNetworks()))
            } catch {
                return .failure(error)
            }
        }.value
        switch result {
        case .success(let (value, all)):
            adoptNetworks(all)
            return value
        case .failure(let failure):
            networkError = VeloxError.brief(failure)
            return nil
        }
    }

    /// One off-main operation, then a reload of what it changed.
    private func run(bundle: MachineBundle,
                     _ work: @escaping @Sendable () throws -> Void) async -> Bool {
        guard !busy else { return false }
        busy = true
        error = nil
        let failure: String? = await Task.detached(priority: .userInitiated) {
            do { try work(); return nil }
            catch { return VeloxError.brief(error) }
        }.value
        busy = false
        error = failure
        await load(bundle: bundle)
        return failure == nil
    }
}
