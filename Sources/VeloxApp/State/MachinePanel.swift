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
final class MachinePanel: PromptPanel {
    enum Prompt: Equatable {
        case newMachine
        case rename(id: String, name: String)
        /// Move the bundle to the Trash (typed confirmation not needed — Trash is undoable).
        case delete(id: String, name: String)
        /// Drop the row, keep the bundle.
        case remove(id: String, name: String)
        /// Move an unreadable `machines.json` aside (bundles self-describe; re-addable).
        case resetList
    }

    /// Where a new VM's OS comes from.
    enum Source: Equatable {
        case latestMacOS
        case ipsw
        case linuxISO
    }

    /// `text` backs rename's field.
    let prompts = PromptState<Prompt>()

    // MARK: - New VM draft

    var draftGuest: MachineSpec.Guest = .linux
    var draftSource: Source = .linuxISO
    var draftName = ""
    /// The `.ipsw` (macOS) or installer `.iso` (Linux) the user picked or dropped.
    var draftImage: URL?
    var draftCPU = 2
    var draftMemoryGiB = 4
    var draftDiskGiB = 64
    /// Set by `beginNew` (Settings' default VM folder).
    var draftFolder = URL(fileURLWithPath: "/")

    // macOS only: skip Setup Assistant (macOS 27 provisioning). Off by default.
    var draftSetUpAccount = false
    var draftFullName = ""
    var draftUsername = ""
    var draftPassword = ""
    var draftAutoLogin = true
    var draftRemoteLogin = false

    /// A rejected submit, shown inside the sheet (keeps what was typed).
    var draftError: String?

    /// `draftImage` as last checked off main (`InstallImage.problem`): the image the check
    /// ran on and what it found. Create waits for the check of the image now chosen.
    private(set) var checkedImage: URL?
    private(set) var imageProblem: String?
    @ObservationIgnored private var imageCheck: Task<Void, Never>?

    /// The listed VMs' names (`noteListedNames`): the default name skips them, and the sheet
    /// hints when the typed one collides.
    private(set) var listedNames: [String] = []
    /// The name the panel chose itself (guest default, ISO file name). While `draftName` still
    /// equals it the user hasn't typed one, so a guest switch, an ISO or a list change may
    /// replace it; once they type, it is theirs.
    @ObservationIgnored private var autoName: String?
    /// What `autoName` was derived from ("Linux" for "Linux 2"), to re-derive it.
    @ObservationIgnored private var autoBase = ""

    // MARK: - Transitions

    /// Open the New VM sheet with fresh defaults. `folder` is Settings' default VM folder.
    /// While the sheet is already up (File › New VM…, another "+", even mid-Create) it is
    /// left exactly as it is: re-beginning would throw away the draft — or, during Create,
    /// reset the sheet the create's success is about to dismiss.
    func beginNew(guest: MachineSpec.Guest = .linux, folder: URL) {
        guard prompt != .newMachine else { return }
        draftFolder = folder
        draftFullName = NSFullUserName()
        draftUsername = NSUserName()
        draftPassword = ""
        draftSetUpAccount = false
        draftAutoLogin = true
        draftRemoteLogin = false
        draftImage = nil
        draftError = nil
        selectGuest(guest, resetName: true)
        begin(.newMachine)
    }

    /// Switch the OS card: sizes follow the guest's defaults, and so does the name — unless
    /// the user typed one (`resetName`: a fresh sheet takes the default regardless).
    func selectGuest(_ guest: MachineSpec.Guest, resetName: Bool = false) {
        draftGuest = guest
        draftSource = guest == .macOS ? .latestMacOS : .linuxISO
        draftImage = nil
        let defaults = MachineSpec.defaults(for: guest)
        draftCPU = defaults.cpuCount
        draftMemoryGiB = Int(defaults.memoryBytes / MachineSpec.gib)
        draftDiskGiB = Int((defaults.disks.first?.sizeBytes ?? 0) / MachineSpec.gib)
        if resetName || !nameIsTyped { setAutoName(guest.displayName) }
    }

    /// The user typed the name: it is theirs, and nothing the panel does replaces it.
    private var nameIsTyped: Bool { autoName != nil && draftName != autoName }

    /// The sheet's view of the list (the listings live on `MachineController`), on appear and
    /// on every change. A name the panel chose is re-derived so it stays unused.
    func noteListedNames(_ names: [String]) {
        guard names != listedNames else { return }
        listedNames = names
        if let autoName, draftName == autoName { setAutoName(autoBase) }
    }

    /// `base` made unused among the listed names (`MachineStore.unusedName`): a second "Linux"
    /// would share a name everywhere in Velox and answer DNS only by its id.
    private func setAutoName(_ base: String) {
        let name = MachineStore.unusedName(base, among: listedNames)
        autoBase = base
        autoName = name
        draftName = name
    }

    /// A short, non-blocking hint when the typed name collides with a listed VM's.
    var nameHint: String? {
        let name = MachineSpec.normalized(draftName)
        guard !name.isEmpty, MachineStore.isNameInUse(name, among: listedNames) else { return nil }
        return "Name in use."
    }

    /// A file was picked or dropped: an `.ipsw` makes it a macOS VM, anything else a Linux ISO.
    /// A name the panel chose follows the ISO's file name; a typed one is kept.
    func useImage(_ url: URL) {
        let typed = nameIsTyped
        if url.pathExtension.lowercased() == "ipsw" {
            if draftGuest != .macOS { selectGuest(.macOS) }
            draftSource = .ipsw
        } else {
            if draftGuest != .linux { selectGuest(.linux) }
            draftSource = .linuxISO
            let base = MachineSpec.normalized(url.deletingPathExtension().lastPathComponent)
            if !typed, !base.isEmpty {
                setAutoName(String(base.prefix(MachineSpec.maxNameLength)))
            }
        }
        draftImage = url
        draftError = nil
        checkImage(url, kind: draftSource == .ipsw ? .ipsw : .iso)
    }

    /// Read the image off main (a slow or network volume must not hitch the sheet) — every
    /// pick, a re-pick of the same file included. Only the latest pick's result lands.
    private func checkImage(_ url: URL, kind: MachineSpec.InstallMedia.Kind) {
        imageCheck?.cancel()
        checkedImage = nil
        imageProblem = nil
        imageCheck = Task { [weak self] in
            let problem = await Task.detached(priority: .userInitiated) {
                InstallImage.problem(at: url, kind: kind)
            }.value
            guard !Task.isCancelled, let self, self.draftImage == url else { return }
            self.checkedImage = url
            self.imageProblem = problem
        }
    }

    func dismiss() {
        prompts.clear()
        draftPassword = ""
        draftError = nil
        imageCheck?.cancel()
        imageCheck = nil
    }

    // MARK: - Decisions (pure)

    var proposedName: String? {
        let trimmed = MachineSpec.normalized(text)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// Host limits for the sliders (read once).
    static let maxCPU = VMConfiguration.clampCPUCount(ProcessInfo.processInfo.activeProcessorCount)
    static let maxMemoryGiB =
        Int(VMConfiguration.clampMemory(ProcessInfo.processInfo.physicalMemory) / MachineSpec.gib)
    /// Largest disk the sliders offer, GB.
    static let maxDiskGiB = 2048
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
        if draftSource != .latestMacOS, let image = draftImage {
            guard checkedImage == image else { return "Checking image…" }
            if let imageProblem { return imageProblem }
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
        case .delete, .remove, .resetList: return true
        case .none: return false
        }
    }
}
