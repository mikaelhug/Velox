import AppKit
import SwiftUI
import VeloxCore

// MARK: - Presentation

/// Every checkpoint operation goes through the session, which owns the run lock, the
/// `VMManager` and the one busy flag (`snapshotBusy`) — never a second implementation here
/// (§10). Each closure returns a short failure message, or nil on success.
struct CheckpointActions {
    /// Take a checkpoint named `name` (empty → "Checkpoint N"); the kind is
    /// `capabilities.checkpointKind`.
    var take: @MainActor (_ session: MachineSession, _ name: String) async -> String?
    /// Revert to checkpoint `id`. `checkpointFirst`: take a checkpoint of the current state
    /// before reverting.
    var revert: @MainActor (_ session: MachineSession, _ id: String, _ checkpointFirst: Bool) async -> String?
    var rename: @MainActor (_ session: MachineSession, _ id: String, _ name: String) async -> String?
    var delete: @MainActor (_ session: MachineSession, _ id: String) async -> String?

    /// The session's own checkpoint path (`takeCheckpoint` / `revert` / `renameCheckpoint` /
    /// `deleteCheckpoint`), which reports through `session.error`. Every surface that raises the sheet passes this.
    static let session = CheckpointActions(
        take: { session, name in
            await session.takeCheckpoint(name: name) == nil ? (session.error ?? "Checkpoint failed.") : nil
        },
        revert: { session, id, checkpointFirst in
            await session.revert(to: id, checkpointFirst: checkpointFirst)
            return session.error
        },
        rename: { session, id, name in
            await session.renameCheckpoint(id, to: name)
            return session.error
        },
        delete: { session, id in
            await session.deleteCheckpoint(id)
            return session.error
        })
}

extension View {
    /// The Checkpoints sheet for one VM. Raise it by setting `session` (window toolbar, table
    /// context menu); it clears it on Done.
    func checkpointsSheet(_ session: Binding<MachineSession?>, actions: CheckpointActions) -> some View {
        sheet(item: session) { session in
            CheckpointsView(session: session, actions: actions)
        }
    }
}

// MARK: - Sheet

/// Thumbnail, name, date and kind per checkpoint; Take, Revert, Rename, Delete. Permissions
/// come only from `MachineCapabilities` (the view renders them, never re-derives them).
struct CheckpointsView: View {
    let session: MachineSession
    let actions: CheckpointActions

    @Environment(\.dismiss) private var dismiss
    @State private var checkpoints: [MachineCheckpoint] = []
    @State private var thumbnails: [String: NSImage] = [:]
    @State private var loaded = false
    @State private var selection: MachineCheckpoint.ID?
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
    private var idle: Bool { working == nil && !session.snapshotBusy }
    private var selected: MachineCheckpoint? { checkpoint(selection) }
    private func checkpoint(_ id: String?) -> MachineCheckpoint? {
        id.flatMap { id in checkpoints.first { $0.id == id } }
    }

    /// What a list reload follows: the session's own changes (a checkpoint it took, a revert,
    /// a stop) are the events — nothing polls the folder.
    private struct ReloadKey: Equatable {
        let count: Int
        let state: MachineRunState
        let revision: Int
    }
    @State private var revision = 0

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            content
            Divider()
            footer
        }
        .frame(minWidth: 520, idealWidth: 560, minHeight: 360, idealHeight: 440)
        .task(id: ReloadKey(count: session.checkpointCount, state: session.state, revision: revision)) {
            await reload()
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
            if let working {
                ProgressView().controlSize(.small)
                Text(working).foregroundStyle(.secondary)
            }
            Button {
                text = ""
                prompt = .take
            } label: {
                Label("Take", systemImage: "camera.badge.clock")
            }
            .buttonStyle(.glassProminent)
            .disabled(!caps.checkpoint.isAllowed || !idle)
            .help(caps.checkpoint.reason ?? takeHelp)
        }
        .padding(16)
    }

    @ViewBuilder private var content: some View {
        if !loaded {
            ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if checkpoints.isEmpty {
            ContentUnavailableView("No Checkpoints", systemImage: "clock.arrow.circlepath",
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
            .disabled(!idle)
        Divider()
        Button("Delete…", role: .destructive) { prompt = .delete(cp) }
            .disabled(!idle)
    }

    private var footer: some View {
        HStack {
            Button("Revert…") { if let selected { askRevert(selected) } }
                .disabled(selected == nil || !caps.revert.isAllowed || !idle)
                .help(caps.revert.reason ?? "")
            Button("Rename…") {
                if let selected { text = selected.name; prompt = .rename(selected) }
            }
            .disabled(selected == nil || !idle)
            Button("Delete…", role: .destructive) { if let selected { prompt = .delete(selected) } }
                .disabled(selected == nil || !idle)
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
            run(caps.checkpointKind == .live ? "Saving…" : "Taking…") {
                await actions.take(session, name)
            }
        case .rename(let cp):
            let id = cp.id
            run(nil) { await actions.rename(session, id, name) }
        default:
            break
        }
    }

    private func revert(_ cp: MachineCheckpoint, checkpointFirst: Bool) {
        prompt = nil
        let id = cp.id
        run("Reverting…") { await actions.revert(session, id, checkpointFirst) }
    }

    private func delete(_ cp: MachineCheckpoint) {
        prompt = nil
        let id = cp.id
        if selection == id { selection = nil }
        run("Deleting…") { await actions.delete(session, id) }
    }

    /// One operation at a time; then refresh the session's counts (capabilities) and the list.
    private func run(_ label: String?, _ op: @escaping @MainActor () async -> String?) {
        guard idle else { return }
        working = label ?? ""
        failure = nil
        Task { @MainActor in
            let message = await op()
            working = nil
            if let message { failure = message }
            session.refreshBundleFacts()
            revision &+= 1
        }
    }

    /// Read the list and the thumbnails' bytes off the main actor; build images on main.
    private func reload() async {
        let bundle = session.bundle
        let (list, pngs) = await Task.detached(priority: .userInitiated) {
            let list = MachineSnapshots.list(in: bundle)
            var pngs: [String: Data] = [:]
            for cp in list {
                if let data = try? Data(contentsOf: bundle.checkpointLayout(id: cp.id).thumbnailURL) {
                    pngs[cp.id] = data
                }
            }
            return (list, pngs)
        }.value
        checkpoints = list
        thumbnails = pngs.compactMapValues { NSImage(data: $0) }
        if let selection, !list.contains(where: { $0.id == selection }) { self.selection = nil }
        loaded = true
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
                Text(checkpoint.created, format: .dateTime.day().month().year().hour().minute())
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
struct CheckpointKindBadge: View {
    let kind: CheckpointKind

    static func label(_ kind: CheckpointKind) -> String {
        switch kind {
        case .live: return "Live"
        case .diskOnly: return "Disk only"
        case .poweredOff: return "Powered off"
        }
    }

    var body: some View {
        Text(Self.label(kind))
            .font(.caption)
            .padding(.horizontal, 8)
            .padding(.vertical, 2)
            .foregroundStyle(kind == .live ? Color.green : Color.secondary)
            .glassEffect(.regular, in: .capsule)
            .help(kind == .live ? "Revert resumes." : "Revert cold boots.")
    }
}
