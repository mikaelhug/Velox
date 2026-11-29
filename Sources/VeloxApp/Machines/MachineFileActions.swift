import AppKit
import SwiftUI
import Observation
import UniformTypeIdentifiers
import VeloxCore

// Duplicate, Move… and Add Existing… for Velox VMs. Every rule (run lock, saved-state
// invariant, new identity for a copy, crash-safe cross-volume move) lives in
// `MachineOperations`; this file only asks the user and runs those calls off the main actor.

/// The file operations in flight, by VM id — so a row reads "Copying 40%" and its menus stay
/// disabled while a cross-volume copy runs (minutes, not milliseconds).
@MainActor
@Observable
final class MachineFileJobs {
    static let shared = MachineFileJobs()
    enum Kind: String {
        case duplicating = "Copying…", moving = "Moving…"
        /// "Copying": the label without its ellipsis, for "Copying 40%".
        var verb: String { String(rawValue.dropLast()) }
    }
    private(set) var busy: [String: Kind] = [:]
    /// 0…1 by VM id, once the copy reports any.
    private(set) var progress: [String: Double] = [:]
    /// Latched by the quit path once it commits to terminating: a copy started now would be
    /// killed mid-way by that reply, stranding the partial copy the quit guard exists for.
    var closed = false

    /// "Copying…", then "Copying 40%"; nil when nothing runs for `id`.
    func label(_ id: String) -> String? {
        guard let kind = busy[id] else { return nil }
        return progress[id].map { "\(kind.verb) \(Format.percent($0))" } ?? kind.rawValue
    }

    func run<T: Sendable>(_ id: String, _ kind: Kind,
                          _ work: @escaping @Sendable (@escaping MachineOperations.Progress) throws -> T)
        async throws -> T {
        busy[id] = kind
        defer { busy[id] = nil; progress[id] = nil }
        // At most one report per percent; one landing after the job ended is dropped.
        let report: MachineOperations.Progress = { fraction in
            Task { @MainActor in
                if self.busy[id] == kind { self.progress[id] = fraction }
            }
        }
        return try await Task.detached(priority: .userInitiated) { try work(report) }.value
    }
}

extension UTType {
    /// A Linux install or live ISO.
    static let isoImage = UTType(filenameExtension: "iso") ?? .diskImage
    /// A macOS restore image.
    static let ipsw = UTType(filenameExtension: "ipsw") ?? .data
    /// A raw `.img` disk (an Arm64 cloud or installer image). Nil when the system has no
    /// type for the extension.
    static let rawDiskImage = UTType(filenameExtension: "img")
}

extension MachineController {
    static let bundleType = UTType(filenameExtension: MachineBundle.pathExtension,
                                   conformingTo: .package) ?? .package

    /// Duplicate a stopped VM next to itself. Instant on APFS; otherwise asks first.
    func duplicate(_ id: String) async {
        guard let session = session(id), session.capabilities.duplicate.isAllowed else { return }
        let name = session.name
        let instant = (try? await Task.detached { try MachineOperations.duplicateIsInstant(id: id) }.value) ?? false
        if !instant, !Self.confirm("Duplicate “\(name)”?", "Full copy. This can take a while.", "Duplicate") {
            return
        }
        guard session.capabilities.duplicate.isAllowed else { return }
        do {
            _ = try await MachineFileJobs.shared.run(id, .duplicating) {
                try MachineOperations.duplicate(id: id, progress: $0).url
            }
        } catch {
            // `report`, not `fail`: this job raised no prompt, and one open now (the New VM
            // sheet, a Rename) is the user's — it must not close, nor its draft be cleared.
            panel.report(VeloxError.describe(error))
        }
        await reload()
        // The facts read while the copy held the source's run lock show it "in use by another
        // app" (a `flock` probe can't tell this process's lock from another's): re-read now.
        existingSession(id)?.refreshBundleFacts()
    }

    /// Move a powered-off VM's bundle to a folder the user picks.
    func move(_ id: String) async {
        guard let session = session(id), session.capabilities.move.isAllowed else { return }
        let open = NSOpenPanel()
        open.canChooseFiles = false
        open.canChooseDirectories = true
        open.canCreateDirectories = true
        open.prompt = "Move"
        open.message = "Move “\(session.name)” to:"
        open.directoryURL = session.bundle.url.deletingLastPathComponent()
        guard open.runModal() == .OK, let dir = open.url else { return }
        do {
            let pre = try await Task.detached { try MachineOperations.relocationPreflight(id: id, to: dir) }.value
            if !pre.sameVolume {
                if let problem = pre.problem { panel.report(problem); return }
                let size = Format.bytes(UInt64(max(pre.bytesNeeded, 0)))
                guard Self.confirm("Copy “\(session.name)” to another disk?", "\(size) to copy.", "Move") else { return }
            }
            guard session.capabilities.move.isAllowed else { return }
            _ = try await MachineFileJobs.shared.run(id, .moving) {
                try MachineOperations.relocate(id: id, to: dir, progress: $0).url
            }
        } catch {
            panel.report(VeloxError.describe(error))
        }
        await reload()
        // As after Duplicate: drop a lock probe taken while the move held the run lock. After
        // `reload`, so the read is of the repointed bundle.
        existingSession(id)?.refreshBundleFacts()
    }

    /// File › Add Existing…: pick one or more `.veloxvm` bundles. Returns the ids listed.
    @discardableResult
    func chooseExisting() async -> [String] {
        let open = NSOpenPanel()
        open.canChooseFiles = true
        open.canChooseDirectories = false
        open.allowsMultipleSelection = true
        open.treatsFilePackagesAsDirectories = false
        open.allowedContentTypes = [Self.bundleType]
        open.prompt = "Add"
        guard open.runModal() == .OK else { return [] }
        var added: [String] = []
        for url in open.urls {
            if let id = await addExisting(url) { added.append(id) }
        }
        return added
    }

    /// List an existing bundle (Add Existing…, a Finder double-click, a drop). A Finder copy
    /// of a listed VM is added only as a copy with a new identity, after asking. Returns the
    /// listed id, nil when declined or failed (the failure is shown).
    func addExisting(_ url: URL) async -> String? {
        let id = await listExisting(url)
        // Every outcome re-lists — a decline, a failure and `.alreadyListed` too: a bundle
        // back at its listed path (a drive plugged in again) must stop reading "Not found".
        // Awaited, so a caller opening the VM's window finds its session.
        await reload()
        return id
    }

    /// `addExisting` without the re-list: ask what the bundle's status needs, then list it.
    private func listExisting(_ url: URL) async -> String? {
        do {
            let status = try await Task.detached { try MachineOperations.inspectExisting(at: url) }.value
            var asCopy = false, replacing = false, discarding = false
            switch status {
            case .copyOfListed(_, let listed, let suspended):
                let detail = "“\(listed)” is already listed. The copy gets a new identity."
                    + (suspended ? " Discards the suspended state." : "")
                guard Self.confirm("Add as a copy?", detail, "Add Copy") else { return nil }
                asCopy = true
                discarding = suspended
            case .listedElsewhereUnreachable(let spec, _):
                // The listed bundle may be fine on an unplugged drive: repointing silently would
                // make it look like a copy when the drive comes back.
                guard Self.confirm("Use this copy of “\(spec.name)”?", "The listed VM is on a disk that isn't connected.",
                                   "Use This Copy") else { return nil }
                replacing = true
            case .new, .alreadyListed, .moved:
                break
            }
            let copy = asCopy, replace = replacing, discard = discarding
            let spec = try await Task.detached {
                try MachineOperations.addExisting(at: url, asCopy: copy, replacingUnreachable: replace,
                                                  discardingSavedState: discard)
            }.value
            return spec.id
        } catch {
            // `report`, not `fail`: no panel prompt asked for this (see `duplicate`).
            panel.report(VeloxError.describe(error))
            return nil
        }
    }

    private static func confirm(_ title: String, _ message: String, _ action: String) -> Bool {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.addButton(withTitle: action)
        alert.addButton(withTitle: "Cancel")
        return alert.runModal() == .alertFirstButtonReturn
    }
}

/// File menu: New VM… and Add Existing VM… (work with every window closed: the dashboard
/// hosts the New VM sheet).
struct MachineCommands: Commands {
    let machines: MachineController
    let engine: EngineController

    var body: some Commands {
        CommandGroup(after: .newItem) {
            Button("New VM…") {
                AppPresence.openDashboard()
                machines.beginNew()
            }
            Button("Add Existing VM…") {
                // The dashboard hosts `panel.fail`'s alert, so open it before the picker; an
                // added VM then opens in its window, as a Finder double-click does.
                AppPresence.openDashboard()
                Task {
                    await machines.loadIfNeeded()
                    for id in await machines.chooseExisting() { AppPresence.openMachine(id: id) }
                }
            }
        }
    }
}
