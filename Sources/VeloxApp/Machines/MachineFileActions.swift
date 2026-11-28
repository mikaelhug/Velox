import AppKit
import SwiftUI
import Observation
import UniformTypeIdentifiers
import VeloxCore

// Duplicate, Move… and Add Existing… for Velox VMs. Every rule (run lock, saved-state
// invariant, new identity for a copy, crash-safe cross-volume move) lives in
// `MachineOperations`; this file only asks the user and runs those calls off the main actor.

/// The file operations in flight, by VM id — so a row reads "Copying…" and its menus stay
/// disabled while a cross-volume copy runs (minutes, not milliseconds).
@MainActor
@Observable
final class MachineFileJobs {
    static let shared = MachineFileJobs()
    enum Kind: String { case duplicating = "Copying…", moving = "Moving…" }
    private(set) var busy: [String: Kind] = [:]
    /// Latched by the quit path once it commits to terminating: a copy started now would be
    /// killed mid-way by that reply, stranding the partial copy the quit guard exists for.
    var closed = false

    func run<T: Sendable>(_ id: String, _ kind: Kind,
                          _ work: @escaping @Sendable () throws -> T) async throws -> T {
        busy[id] = kind
        defer { busy[id] = nil }
        return try await Task.detached(priority: .userInitiated) { try work() }.value
    }
}

extension MachineController {
    static let bundleType = UTType(filenameExtension: MachineBundle.pathExtension,
                                   conformingTo: .package) ?? .package

    /// Duplicate a stopped VM next to itself. Instant on APFS; otherwise asks first.
    func duplicate(_ id: String) async {
        guard fileJobsOpen, capabilities(id).duplicate.isAllowed, MachineFileJobs.shared.busy[id] == nil,
              let name = session(id)?.name else { return }
        let instant = (try? await Task.detached { try MachineOperations.duplicateIsInstant(id: id) }.value) ?? false
        if !instant, !Self.confirm("Duplicate “\(name)”?", "Full copy. This can take a while.", "Duplicate") {
            return
        }
        guard fileJobsOpen, MachineFileJobs.shared.busy[id] == nil else { return }
        do {
            _ = try await MachineFileJobs.shared.run(id, .duplicating) {
                try MachineOperations.duplicate(id: id).url
            }
        } catch {
            panel.fail(VeloxError.describe(error))
        }
        await reload()
    }

    /// Move a powered-off VM's bundle to a folder the user picks.
    func move(_ id: String) async {
        guard fileJobsOpen, let session = session(id), !session.isLive, !session.lockedElsewhere,
              session.bundleExists, MachineFileJobs.shared.busy[id] == nil else { return }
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
                guard pre.fits else { panel.fail("Not enough space."); return }
                let size = Format.bytes(UInt64(max(pre.bytesNeeded, 0)))
                guard Self.confirm("Copy “\(session.name)” to another disk?", "\(size) to copy.", "Move") else { return }
            }
            guard fileJobsOpen, !session.isLive, MachineFileJobs.shared.busy[id] == nil else { return }
            _ = try await MachineFileJobs.shared.run(id, .moving) {
                try MachineOperations.relocate(id: id, to: dir).url
            }
        } catch {
            panel.fail(VeloxError.describe(error))
        }
        await reload()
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
        do {
            let status = try await Task.detached { try MachineOperations.inspectExisting(at: url) }.value
            var asCopy = false
            if case .copyOfListed(_, let listed) = status {
                guard Self.confirm("Add as a copy?", "“\(listed)” is already listed. The copy gets a new identity.",
                                   "Add Copy") else { return nil }
                asCopy = true
            }
            let copy = asCopy
            let spec = try await Task.detached { try MachineOperations.addExisting(at: url, asCopy: copy) }.value
            await reload()
            return spec.id
        } catch {
            panel.fail(VeloxError.describe(error))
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
                machines.panel.beginNew(folder: engine.config.machineFolderURL)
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
