import SwiftUI
import UniformTypeIdentifiers
import VeloxCore

// MARK: - Presentation

extension View {
    /// Host the New VM sheet on a stable view (the sidebar `List` or the VM table), never on
    /// the `Section` whose "+" raises it — the `remoteHostPrompts` rule. Raise it with
    /// `controller.panel.beginNew(folder:)`; the sheet only renders `MachinePanel`'s draft and
    /// hands Create to `MachineController.createFromPanel()` (no second create path, §10).
    func newMachineSheet(_ controller: MachineController) -> some View {
        modifier(NewMachineSheetHost(controller: controller))
    }
}

private struct NewMachineSheetHost: ViewModifier {
    let controller: MachineController

    func body(content: Content) -> some View {
        content.sheet(isPresented: Binding(
            get: { controller.panel.prompt == .newMachine },
            set: { if !$0, controller.panel.prompt == .newMachine { controller.panel.dismiss() } })
        ) {
            NewMachineSheet(controller: controller)
        }
    }
}

// MARK: - Sheet

/// OS → name → source → hardware → location → (macOS) account. Every rule lives in `MachinePanel`
/// (`draftProblem`, `makeSpec`, `provisioning`); this view only binds to it. The password sits
/// in `panel.draftPassword` until Create or Cancel, which clear it — it is never written.
struct NewMachineSheet: View {
    let controller: MachineController

    @State private var importTarget: ImportTarget = .image
    @State private var showsImporter = false
    @State private var dropTargeted = false
    @State private var creating = false
    @State private var folderWarning: String?
    /// Free bytes on `draftFolder`'s volume, read off main per folder; nil until read. The
    /// low-space warning compares it to the disk slider in the body, so moving the slider
    /// re-reads nothing.
    @State private var folderFreeBytes: Int64?

    private var panel: MachinePanel { controller.panel }

    /// The names the list shows (a "Not found" row by its file name), for the default name
    /// and the "Name in use." hint — `MachineOperations`' rule for a copy's name too.
    private var listedNames: [String] { controller.listings.map(\.displayName) }

    enum ImportTarget { case image, folder }

    private func choose(_ target: ImportTarget) {
        importTarget = target
        showsImporter = true
    }

    var body: some View {
        @Bindable var panel = controller.panel
        VStack(alignment: .leading, spacing: 0) {
            Text("New Virtual Machine")
                .font(.headline)
                .padding(.bottom, 12)

            guestCards
                .padding(.bottom, 4)

            Form {
                Section {
                    TextField("Name", text: $panel.draftName)
                }
                sourceSection
                Section("Hardware") {
                    LabeledContent("CPUs") {
                        IntSlider(value: $panel.draftCPU, range: 1...max(1, MachinePanel.maxCPU),
                                  unit: panel.draftCPU == 1 ? "core" : "cores")
                    }
                    LabeledContent("Memory") {
                        IntSlider(value: $panel.draftMemoryGiB,
                                  range: memoryRange, unit: "GB")
                    }
                    LabeledContent("Disk") {
                        IntSlider(value: $panel.draftDiskGiB, range: diskRange,
                                  step: IntSlider.diskStep(upper: diskRange.upperBound), unit: "GB")
                    }
                }
                locationSection
                if panel.draftGuest == .macOS { accountSection }
            }
            .formStyle(.grouped)
            .scrollContentBackground(.hidden)
            .frame(minHeight: 320, maxHeight: 520)
            .onChange(of: panel.draftName) { panel.draftError = nil }
            .onChange(of: panel.draftUsername) { panel.draftError = nil }
            .onChange(of: panel.draftPassword) { panel.draftError = nil }

            footer
        }
        .padding(20)
        .frame(width: 500)
        .fileImporter(
            isPresented: $showsImporter,
            allowedContentTypes: importTarget == .folder ? [.folder] : Self.imageTypes(panel.draftSource)
        ) { result in
            guard case .success(let url) = result else { return }
            if importTarget == .folder { panel.draftFolder = url }
            else { panel.useImage(url) }
        }
        .task(id: panel.draftFolder) { await refreshFolderWarning() }
        .onChange(of: listedNames, initial: true) { _, names in panel.noteListedNames(names) }
        .interactiveDismissDisabled(creating)
    }

    // MARK: OS cards

    private var guestCards: some View {
        HStack(spacing: 10) {
            GuestCard(title: "macOS", symbol: MachineSpec.Guest.macOS.symbol,
                      isSelected: panel.draftGuest == .macOS) { select(.macOS) }
            GuestCard(title: "Linux", symbol: MachineSpec.Guest.linux.symbol,
                      isSelected: panel.draftGuest == .linux) { select(.linux) }
        }
        .disabled(creating)
    }

    private func select(_ guest: MachineSpec.Guest) {
        guard panel.draftGuest != guest else { return }
        panel.selectGuest(guest)
        panel.draftError = nil
    }

    // MARK: Source

    @ViewBuilder
    private var sourceSection: some View {
        @Bindable var panel = controller.panel
        Section("Install From") {
            if panel.draftGuest == .macOS {
                Picker("Source", selection: $panel.draftSource) {
                    Text("Latest macOS").tag(MachinePanel.Source.latestMacOS)
                    Text("IPSW File").tag(MachinePanel.Source.ipsw)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .onChange(of: panel.draftSource) { _, source in
                    if source == .latestMacOS { panel.draftImage = nil }
                }
            }
            if panel.draftSource == .latestMacOS {
                LabeledContent("Image") {
                    Text("Downloaded from Apple").foregroundStyle(.secondary)
                }
            } else {
                dropZone
            }
        }
    }

    /// Pick or drop an `.iso` / `.ipsw`. Dropping one switches the OS card to match.
    private var dropZone: some View {
        HStack(spacing: 10) {
            Image(systemName: panel.draftImage == nil ? "arrow.down.doc" : "opticaldiscdrive")
                .font(.title2)
                .foregroundStyle(.secondary)
                .frame(width: 28)
            VStack(alignment: .leading, spacing: 2) {
                if let image = panel.draftImage {
                    Text(image.lastPathComponent).lineLimit(1).truncationMode(.middle)
                    Text(image.deletingLastPathComponent().path(percentEncoded: false))
                        .font(.caption).foregroundStyle(.secondary)
                        .lineLimit(1).truncationMode(.middle)
                } else {
                    Text(panel.draftSource == .ipsw ? "Drop an IPSW" : "Drop an ISO")
                    Text("or choose a file").font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 8)
            Button(panel.draftImage == nil ? "Choose…" : "Change…") { choose(.image) }
        }
        .padding(8)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(dropTargeted ? AnyShapeStyle(.tint) : AnyShapeStyle(.quaternary),
                              style: StrokeStyle(lineWidth: 1.5, dash: panel.draftImage == nil ? [5] : [])))
        .contentShape(Rectangle())
        .dropDestination(for: URL.self) { urls, _ in
            guard !creating, let url = urls.first(where: Self.isDroppableImage) else { return false }
            panel.useImage(url)
            return true
        } isTargeted: { dropTargeted = $0 }
    }

    /// What the file importer offers for `source`: ISOs and raw `.img` disks, never every
    /// disk image (`.dmg`, `.sparseimage` can't boot a VM). `.img` shares its type with `.dmg`
    /// (`com.apple.disk-image-udif`), so a `.dmg` stays pickable there — the panel's image
    /// check (`InstallImage.problem`) then refuses it by its bytes.
    private static func imageTypes(_ source: MachinePanel.Source) -> [UTType] {
        switch source {
        case .ipsw:        return [.ipsw]
        case .linuxISO:    return [.isoImage] + [UTType.rawDiskImage].compactMap { $0 }
        case .latestMacOS: return []
        }
    }

    /// A drop takes what either importer means to (`.iso`, `.img`, `.ipsw`), so it can switch
    /// the OS card. By extension: a UTType match would let a `.dmg` in as an `.img`.
    private static func isDroppableImage(_ url: URL) -> Bool {
        url.isFileURL && ["iso", "img", "ipsw"].contains(url.pathExtension.lowercased())
    }

    // MARK: Location

    private var locationSection: some View {
        Section("Location") {
            LabeledContent {
                Button("Change…") { choose(.folder) }
            } label: {
                Text(Format.tildePath(panel.draftFolder))
                    .lineLimit(1).truncationMode(.middle)
                    .help(panel.draftFolder.path(percentEncoded: false))
            }
            ForEach([spaceWarning, folderWarning].compactMap { $0 }, id: \.self) { warning in
                Label(warning, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
        }
    }

    /// Low free space for the chosen disk size. A warning, not a blocker: the disk is sparse.
    private var spaceWarning: String? {
        guard let folderFreeBytes else { return nil }
        return MachinePanel.freeSpaceWarning(freeBytes: folderFreeBytes,
                                             diskGiB: panel.draftDiskGiB)
    }

    /// The volume checks (clone support, free space) read the folder's nearest existing
    /// ancestor — a slow or stale network volume would hitch the UI, so they run off the main
    /// actor. A folder change clears the old figure first so a stale one is never shown.
    private func refreshFolderWarning() async {
        let folder = panel.draftFolder
        folderFreeBytes = nil
        let (supportsCloning, free) = await Task.detached(priority: .userInitiated) {
            (Storage.volumeSupportsCloning(folder), Storage.volumeFreeBytes(at: folder))
        }.value
        guard !Task.isCancelled else { return }
        let warning = MachinePanel.folderWarning(supportsCloning: supportsCloning)
        if warning != folderWarning { folderWarning = warning }
        folderFreeBytes = free
    }

    // MARK: Account (macOS)

    @ViewBuilder
    private var accountSection: some View {
        @Bindable var panel = controller.panel
        Section {
            Toggle("Set Up Account", isOn: $panel.draftSetUpAccount)
            if panel.draftSetUpAccount {
                TextField("Full Name", text: $panel.draftFullName)
                TextField("Account Name", text: $panel.draftUsername)
                SecureField("Password", text: $panel.draftPassword)
                Toggle("Log In Automatically", isOn: $panel.draftAutoLogin)
                Toggle("Remote Login (SSH)", isOn: $panel.draftRemoteLogin)
            }
        } header: {
            Text("Account")
        } footer: {
            Text(panel.draftSetUpAccount ? "Skips Setup Assistant. Password is not saved."
                                         : "Setup Assistant runs on first boot.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    // MARK: Footer

    private var footer: some View {
        let message = panel.draftError ?? panel.draftProblem ?? panel.nameHint
        return VStack(alignment: .leading, spacing: 10) {
            // The line is reserved so the sheet doesn't jump as the user types.
            Text(message ?? " ")
                .font(.caption)
                .foregroundStyle(panel.draftError != nil ? AnyShapeStyle(.red)
                                                         : AnyShapeStyle(.secondary))
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                if creating {
                    ProgressView().controlSize(.small)
                    Text("Creating…").font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button("Cancel", role: .cancel) { panel.dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .disabled(creating)
                Button("Create") { create() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(creating || !panel.primaryEnabled)
            }
        }
        .padding(.top, 6)
    }

    private func create() {
        guard !creating, panel.primaryEnabled else { return }
        creating = true
        // Success dismisses the sheet; install/boot progress shows in the row and window.
        Task { @MainActor in
            await controller.createFromPanel()
            creating = false
        }
    }

    // MARK: Ranges

    private var memoryRange: ClosedRange<Int> {
        let low = panel.minMemoryGiB
        return low...max(low, MachinePanel.maxMemoryGiB)
    }

    private var diskRange: ClosedRange<Int> {
        let low = panel.minDiskGiB
        return low...max(low + 8, MachinePanel.maxDiskGiB)
    }
}

/// One OS choice: a large tappable card.
private struct GuestCard: View {
    let title: String
    let symbol: String
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: 6) {
                Image(systemName: symbol).font(.system(size: 26))
                Text(title).font(.callout.weight(.medium))
            }
            .frame(maxWidth: .infinity, minHeight: 72)
            .foregroundStyle(isSelected ? AnyShapeStyle(.tint) : AnyShapeStyle(.primary))
            .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .buttonStyle(.plain)
        .glassEffect(isSelected ? .regular.tint(.accentColor.opacity(0.18)).interactive()
                                : .regular.interactive(),
                     in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(isSelected ? AnyShapeStyle(.tint) : AnyShapeStyle(.clear),
                              lineWidth: 1.5))
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

extension MachinePanel {
    /// The Location warning for a folder whose volume can (or can't) clone. Not a blocker —
    /// checkpoints just won't be offered there. Nonisolated so the sheet can pair it with an
    /// off-main `Storage.volumeSupportsCloning`.
    nonisolated static func folderWarning(supportsCloning: Bool) -> String? {
        supportsCloning ? nil : "No checkpoints on this volume."
    }

    /// The Location warning when a `diskGiB` disk would leave under 1 GB free
    /// (`MachineStore.isFreeSpaceLow`). Short (§13).
    nonisolated static func freeSpaceWarning(freeBytes: Int64, diskGiB: Int) -> String? {
        let disk = UInt64(max(0, diskGiB)) * MachineSpec.gib
        guard MachineStore.isFreeSpaceLow(freeBytes: freeBytes, diskBytes: disk) else { return nil }
        return "Only \(max(0, freeBytes) >> 30) GB free."
    }
}
