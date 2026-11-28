import Foundation
import Observation
import VeloxCore

/// Which VM prompt is on screen, and the New VM draft — the `RemoteHostPanel` shape, for the
/// same two reasons: the modals hang off a stable host (the sidebar `List` / the VM table), not
/// a `Section`; and a failure surfaces only after the prompt that caused it has dismissed.
///
/// The draft's rules (`draftProblem`, `makeSpec`) are pure so the sheet only renders them.
/// **The account password is never stored**: it lives in `draftPassword` until the sheet
/// submits or dismisses, then goes straight into `MacInstaller.Provisioning` for one start.
@MainActor
@Observable
final class MachinePanel {
    enum Prompt: Equatable {
        case newMachine
        case rename(id: String, name: String)
        /// Move the bundle to the Trash (typed confirmation not needed — Trash is undoable).
        case delete(id: String, name: String)
        /// Drop the row, keep the bundle.
        case remove(id: String, name: String)
        case forceStop(id: String, name: String)
        /// Move an unreadable `machines.json` aside (bundles self-describe; re-addable).
        case resetList
    }

    /// Where a new VM's OS comes from.
    enum Source: Equatable {
        case latestMacOS
        case ipsw
        case linuxISO
    }

    private(set) var prompt: Prompt?
    /// Single-field prompts: the new name for rename.
    var text = ""
    /// Raised after a prompt dismissed.
    var error: String?

    static let errorPresentationDelay = Duration.milliseconds(150)

    // MARK: - New VM draft

    var draftGuest: MachineSpec.Guest = .linux
    var draftSource: Source = .linuxISO
    var draftName = ""
    /// The `.ipsw` (macOS) or installer `.iso` (Linux) the user picked or dropped.
    var draftImage: URL?
    var draftCPU = 2
    var draftMemoryGiB = 4
    var draftDiskGiB = 64
    var draftFolder: URL = Paths.machines

    // macOS only: skip Setup Assistant (macOS 27 provisioning). Off by default.
    var draftSetUpAccount = false
    var draftFullName = NSFullUserName()
    var draftUsername = NSUserName()
    var draftPassword = ""
    var draftAutoLogin = true
    var draftRemoteLogin = false

    /// A rejected submit, shown inside the sheet (keeps what was typed).
    var draftError: String?

    // MARK: - Transitions

    func begin(_ prompt: Prompt, suggesting text: String = "") {
        self.prompt = prompt
        self.text = text
    }

    /// Open the New VM sheet with fresh defaults. `folder` is Settings' default VM folder.
    func beginNew(guest: MachineSpec.Guest = .linux, folder: URL) {
        draftFolder = folder
        draftFullName = NSFullUserName()
        draftUsername = NSUserName()
        draftPassword = ""
        draftSetUpAccount = false
        draftAutoLogin = true
        draftRemoteLogin = false
        draftImage = nil
        draftError = nil
        selectGuest(guest)
        prompt = .newMachine
    }

    /// Switch the OS card: sizes and name follow the guest's defaults.
    func selectGuest(_ guest: MachineSpec.Guest) {
        draftGuest = guest
        draftSource = guest == .macOS ? .latestMacOS : .linuxISO
        draftImage = nil
        let defaults = MachineSpec.defaults(for: guest)
        draftCPU = defaults.cpuCount
        draftMemoryGiB = Int(defaults.memoryBytes / MachineSpec.gib)
        draftDiskGiB = Int((defaults.disks.first?.sizeBytes ?? 0) / MachineSpec.gib)
        draftName = guest.displayName
    }

    /// A file was picked or dropped: an `.ipsw` makes it a macOS VM, anything else a Linux ISO.
    func useImage(_ url: URL) {
        if url.pathExtension.lowercased() == "ipsw" {
            if draftGuest != .macOS { selectGuest(.macOS) }
            draftSource = .ipsw
        } else {
            if draftGuest != .linux { selectGuest(.linux) }
            draftSource = .linuxISO
            let base = url.deletingPathExtension().lastPathComponent
            if draftName == MachineSpec.Guest.linux.displayName, !base.isEmpty {
                draftName = String(base.prefix(64))
            }
        }
        draftImage = url
    }

    func dismiss() {
        prompt = nil
        text = ""
        draftPassword = ""
        draftError = nil
    }

    /// Dismiss the current prompt and report a failure once it is off screen.
    func fail(_ message: String) {
        dismiss()
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: Self.errorPresentationDelay)
            self?.error = message
        }
    }

    // MARK: - Decisions (pure)

    var proposedName: String? {
        let trimmed = MachineSpec.normalized(text)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// Host limits for the sliders.
    static var maxCPU: Int { VMConfiguration.clampCPUCount(ProcessInfo.processInfo.activeProcessorCount) }
    static var maxMemoryGiB: Int {
        Int(VMConfiguration.clampMemory(ProcessInfo.processInfo.physicalMemory) / MachineSpec.gib)
    }
    var minMemoryGiB: Int { Int(MachineSpec.minimumMemory(for: draftGuest) / MachineSpec.gib) }
    var minDiskGiB: Int { Int(MachineSpec.minimumDiskBytes(for: draftGuest) / MachineSpec.gib) }

    /// Why Create is disabled, or nil. Short (§13).
    var draftProblem: String? {
        if MachineSpec.normalized(draftName).isEmpty { return "Enter a name." }
        switch draftSource {
        case .linuxISO where draftImage == nil: return "Choose an ISO."
        case .ipsw where draftImage == nil: return "Choose an IPSW."
        default: break
        }
        if draftCPU < 1 { return "At least 1 CPU." }
        if draftMemoryGiB < minMemoryGiB { return "At least \(minMemoryGiB) GB memory." }
        if draftDiskGiB < minDiskGiB { return "At least \(minDiskGiB) GB disk." }
        if let provisioning, let message = provisioning.validationMessage() { return message }
        return nil
    }

    /// The account to create on first boot, or nil (macOS only, opt-in).
    var provisioning: MacInstaller.Provisioning? {
        guard draftGuest == .macOS, draftSetUpAccount else { return nil }
        return MacInstaller.Provisioning(
            fullName: MachineSpec.normalized(draftFullName),
            username: MachineSpec.normalized(draftUsername),
            password: draftPassword,
            logsInAutomatically: draftAutoLogin,
            enablesRemoteLogin: draftRemoteLogin)
    }

    /// The macOS install source, or nil for a Linux draft.
    var macSource: MachineSession.MacSource? {
        guard draftGuest == .macOS else { return nil }
        if draftSource == .ipsw, let url = draftImage { return .ipsw(url) }
        return .latest
    }

    /// The spec Create would make. Throws the first problem.
    func makeSpec() throws -> MachineSpec {
        if let problem = draftProblem { throw VeloxError.machine(problem) }
        var spec = MachineSpec.defaults(for: draftGuest, name: MachineSpec.normalized(draftName))
        spec.cpuCount = VMConfiguration.clampCPUCount(draftCPU)
        spec.memoryBytes = VMConfiguration.clampMemory(UInt64(draftMemoryGiB) * MachineSpec.gib)
        if !spec.disks.isEmpty { spec.disks[0].sizeBytes = UInt64(draftDiskGiB) * MachineSpec.gib }
        if draftGuest == .linux, let iso = draftImage {
            spec.installMedia = MachineSpec.InstallMedia(path: iso.path, kind: .iso)
        }
        try spec.validate()
        return spec
    }

    /// Whether the primary button of a single-field prompt is enabled.
    var primaryEnabled: Bool {
        switch prompt {
        case .newMachine: return draftProblem == nil
        case .rename: return proposedName != nil
        case .delete, .remove, .forceStop, .resetList: return true
        case .none: return false
        }
    }
}
