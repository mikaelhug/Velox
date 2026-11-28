import AppKit
import SwiftUI
import VeloxCore

// MARK: - Presentation

extension View {
    /// The Checkpoints sheet for one VM. Raise it by setting `session` (window toolbar, table
    /// context menu); it clears it on Done.
    func checkpointsSheet(_ session: Binding<MachineSession?>) -> some View {
        sheet(item: session) { CheckpointsView(session: $0) }
    }
}

// MARK: - Sheet

/// Thumbnail, name, date and kind per checkpoint; Take, Revert, Rename, Delete. Permissions
/// come only from `MachineCapabilities` (the view renders them, never re-derives them), and
/// every operation goes through the session, which owns the run lock and the one busy flag
/// (`snapshotBusy`) — never a second implementation here (§10). The list is the session's
/// (`checkpoints`, re-read with its bundle facts): nothing here reads the folder.
struct CheckpointsView: View {
    /// The checkpoint symbol on every surface (toolbars, menus, this sheet).
    static let symbol = "clock.arrow.trianglehead.counterclockwise.rotate.90"

    let session: MachineSession

    @Environment(\.dismiss) private var dismiss
    /// By checkpoint id. A checkpoint's thumbnail never changes, so each is read once.
    @State private var thumbnails: [String: NSImage] = [:]
    @State private var selection: MachineCheckpoint.ID?
    /// An operation from this sheet is running; `working` is its label, if it has one.
    @State private var running = false
    @State private var working: String?
    @State private var failure: String?
    @State private var prompt: Prompt?
    @State private var text = ""

    enum Prompt: Equatable {
        case take
        case rename(MachineCheckpoint)
        case revert(MachineCheckpoint)
        case delete(MachineCheckpoint)
    }

    private var caps: MachineCapabilities { session.capabilities }
    /// Nothing running here or on another surface (menu bar, table, toolbar) for this VM.
    private var idle: Bool { !running && !session.snapshotBusy }
    private var checkpoints: [MachineCheckpoint] { session.checkpoints }
    private var selected: MachineCheckpoint? { checkpoint(selection) }
    private func checkpoint(_ id: String?) -> MachineCheckpoint? {
        id.flatMap { id in checkpoints.first { $0.id == id } }
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            content
            Divider()
            footer
        }
        .frame(minWidth: 520, idealWidth: 560, minHeight: 360, idealHeight: 440)
        .task(id: checkpoints.map(\.id)) { await loadThumbnails() }
        .onChange(of: checkpoints.map(\.id)) { _, ids in
            if let selection, !ids.contains(selection) { self.selection = nil }
        }
        .alert(textPromptTitle, isPresented: showing { $0 == .take || $0.isRename }) {
            TextField("Name", text: $text)
            Button(prompt == .take ? "Take" : "Rename") { confirmText() }
                .disabled(prompt?.isRename == true && MachineSpec.normalized(text).isEmpty)
            Button("Cancel", role: .cancel) { prompt = nil }
        }
        .confirmationDialog(revertTitle, isPresented: showing { $0.isRevert }) {
            if case .revert(let cp) = prompt {
                Button("Revert", role: .destructive) { revert(cp, checkpointFirst: false) }
                if caps.checkpoint.isAllowed {
                    Button("Checkpoint, Then Revert") { revert(cp, checkpointFirst: true) }
                }
                Button("Cancel", role: .cancel) { prompt = nil }
            }
        } message: {
            Text(caps.revert.confirm ?? "Current state is lost.")
        }
        .confirmationDialog(deleteTitle, isPresented: showing { $0.isDelete }) {
            if case .delete(let cp) = prompt {
                Button("Delete", role: .destructive) { delete(cp) }
                Button("Cancel", role: .cancel) { prompt = nil }
            }
        } message: {
            Text("This can't be undone.")
        }
        .alert("Action failed", isPresented: Binding(get: { failure != nil },
                                                    set: { if !$0 { failure = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(failure ?? "")
        }
    }

    // MARK: Parts

    private var header: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text("Checkpoints").font(.headline)
                Text(session.name).font(.subheadline).foregroundStyle(.secondary)
            }
            Spacer()
            if !idle {
                ProgressView().controlSize(.small)
                if let label = working ?? (session.snapshotBusy ? MachineStatus.vm(session).text : nil) {
                    Text(label).foregroundStyle(.secondary)
                }
            }
            Button {
                text = ""
                prompt = .take
            } label: {
                Label("Take", systemImage: "camera")
            }
            .disabled(!caps.checkpoint.isAllowed || !idle)
            .help(caps.checkpoint.reason ?? takeHelp)
        }
        .padding(16)
    }

    @ViewBuilder private var content: some View {
        if checkpoints.isEmpty {
            ContentUnavailableView("No Checkpoints", systemImage: Self.symbol,
                                   description: Text(caps.checkpoint.reason ?? "Take one to save this state."))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            List(selection: $selection) {
                // Newest first: the one you just took is on top.
                ForEach(checkpoints.reversed()) { cp in
                    CheckpointRow(checkpoint: cp, thumbnail: thumbnails[cp.id])
                        .tag(cp.id)
                }
            }
            .listStyle(.inset)
            .contextMenu(forSelectionType: MachineCheckpoint.ID.self) { ids in
                if ids.count == 1, let cp = checkpoint(ids.first) { rowMenu(cp) }
            } primaryAction: { ids in
                if let cp = checkpoint(ids.first) { askRevert(cp) }
            }
        }
    }

    @ViewBuilder private func rowMenu(_ cp: MachineCheckpoint) -> some View {
        Button("Revert…") { askRevert(cp) }
            .disabled(!caps.revert.isAllowed || !idle)
        Button("Rename…") { text = cp.name; prompt = .rename(cp) }
            .disabled(!caps.manageCheckpoints.isAllowed || !idle)
            .help(caps.manageCheckpoints.reason ?? "")
        Divider()
        Button("Delete…", role: .destructive) { prompt = .delete(cp) }
            .disabled(!caps.manageCheckpoints.isAllowed || !idle)
            .help(caps.manageCheckpoints.reason ?? "")
    }

    private var footer: some View {
        HStack {
            Button("Revert…") { if let selected { askRevert(selected) } }
                .disabled(selected == nil || !caps.revert.isAllowed || !idle)
                .help(caps.revert.reason ?? "")
            Button("Rename…") {
                if let selected { text = selected.name; prompt = .rename(selected) }
            }
            .disabled(selected == nil || !caps.manageCheckpoints.isAllowed || !idle)
            .help(caps.manageCheckpoints.reason ?? "")
            Button("Delete…", role: .destructive) { if let selected { prompt = .delete(selected) } }
                .disabled(selected == nil || !caps.manageCheckpoints.isAllowed || !idle)
                .help(caps.manageCheckpoints.reason ?? "")
            Spacer()
            Button("Done") { dismiss() }
                .keyboardShortcut(.defaultAction)
        }
        .padding(16)
    }

    // MARK: Text

    private var takeHelp: String {
        switch caps.checkpointKind {
        case .live: return "Live: disks and memory."
        case .diskOnly: return "Disks only. Revert cold boots."
        case .poweredOff, nil: return "Disks only."
        }
    }

    private var textPromptTitle: String {
        if case .rename = prompt { return "Rename Checkpoint" }
        return "Take Checkpoint"
    }

    private var revertTitle: String {
        if case .revert(let cp) = prompt { return "Revert to “\(cp.name)”?" }
        return "Revert?"
    }

    private var deleteTitle: String {
        if case .delete(let cp) = prompt { return "Delete “\(cp.name)”?" }
        return "Delete?"
    }

    private func showing(_ match: @escaping (Prompt) -> Bool) -> Binding<Bool> {
        Binding(get: { prompt.map(match) ?? false },
                set: { if !$0, prompt.map(match) == true { prompt = nil } })
    }

    // MARK: Actions

    private func askRevert(_ cp: MachineCheckpoint) {
        guard caps.revert.isAllowed, idle else { return }
        prompt = .revert(cp)
    }

    private func confirmText() {
        let current = prompt
        let name = text
        prompt = nil
        switch current {
        case .take:
            run("Taking checkpoint…") {
                await session.takeCheckpoint(name: name) == nil ? (session.error ?? "Checkpoint failed.") : nil
            }
        case .rename(let cp):
            let id = cp.id
            run(nil) {
                await session.renameCheckpoint(id, to: name)
                return session.error
            }
        default:
            break
        }
    }

    private func revert(_ cp: MachineCheckpoint, checkpointFirst: Bool) {
        prompt = nil
        let id = cp.id
        // Checkpoint first: the session's activity labels each phase.
        run(checkpointFirst ? nil : "Reverting…") {
            await session.revert(to: id, checkpointFirst: checkpointFirst)
            return session.error
        }
    }

    private func delete(_ cp: MachineCheckpoint) {
        prompt = nil
        let id = cp.id
        if selection == id { selection = nil }
        run("Deleting…") {
            await session.deleteCheckpoint(id)
            return session.error
        }
    }

    /// One operation at a time. The session re-reads its checkpoints when it finishes.
    private func run(_ label: String?, _ op: @escaping @MainActor () async -> String?) {
        guard idle else { return }
        running = true
        working = label
        failure = nil
        Task { @MainActor in
            let message = await op()
            running = false
            working = nil
            // The alert reports it; clear it so the window banner doesn't repeat it.
            if let message { failure = message; session.clearMessages() }
        }
    }

    /// Read the PNGs of checkpoints not shown yet off main; drop those of deleted ones.
    private func loadThumbnails() async {
        let ids = Set(checkpoints.map(\.id))
        thumbnails = thumbnails.filter { ids.contains($0.key) }
        let missing = ids.subtracting(thumbnails.keys)
        guard !missing.isEmpty else { return }
        let bundle = session.bundle
        let pngs = await Task.detached(priority: .utility) {
            var pngs: [String: Data] = [:]
            for id in missing {
                if let data = try? Data(contentsOf: bundle.checkpointLayout(id: id).thumbnailURL) {
                    pngs[id] = data
                }
            }
            return pngs
        }.value
        guard !Task.isCancelled else { return }
        for (id, data) in pngs where ids.contains(id) {
            thumbnails[id] = NSImage(data: data)
        }
    }
}

private extension CheckpointsView.Prompt {
    var isRename: Bool { if case .rename = self { true } else { false } }
    var isRevert: Bool { if case .revert = self { true } else { false } }
    var isDelete: Bool { if case .delete = self { true } else { false } }
}

// MARK: - Row

private struct CheckpointRow: View {
    let checkpoint: MachineCheckpoint
    let thumbnail: NSImage?

    var body: some View {
        HStack(spacing: 12) {
            Group {
                if let thumbnail {
                    Image(nsImage: thumbnail).resizable().aspectRatio(contentMode: .fill)
                } else {
                    Image(systemName: "display")
                        .font(.title2)
                        .foregroundStyle(.tertiary)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(.quaternary)
                }
            }
            .frame(width: 80, height: 50)
            .clipShape(.rect(cornerRadius: 6))

            VStack(alignment: .leading, spacing: 2) {
                Text(checkpoint.name).lineLimit(1)
                Text(checkpoint.created.formatted(date: .abbreviated, time: .shortened))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            CheckpointKindBadge(kind: checkpoint.kind)
        }
        .padding(.vertical, 2)
    }
}

/// "Live" / "Disk only" / "Powered off".
private struct CheckpointKindBadge: View {
    let kind: CheckpointKind

    private static func label(_ kind: CheckpointKind) -> String {
        switch kind {
        case .live: return "Live"
        case .diskOnly: return "Disk only"
        case .poweredOff: return "Powered off"
        }
    }

    var body: some View {
        Text(Self.label(kind))
            .statusCapsule(tint: kind == .live ? .green : .secondary)
            .help(Self.revertHelp(kind))
    }

    private static func revertHelp(_ kind: CheckpointKind) -> String {
        switch kind {
        case .live: return "Revert resumes."
        case .diskOnly: return "Revert cold boots."
        case .poweredOff: return "Revert stays off."
        }
    }
}
