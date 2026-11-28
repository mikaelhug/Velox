import AppKit
import Foundation
import VeloxCore

// The Virtual Machines table's read-only rows and address data, built from what the controller
// already holds — no second discovery, no second lease reader (§10):
//
// - **Other Apps rows** come from `MachineStatsSampler` (libproc discovery triggered by KVO on
//   `NSWorkspace.runningApplications`, one exit source per process — S4). The display name is
//   the VM's `config.label` when its service name carries one ("Virtual Machine Service for
//   UTM (Ubuntu)"), else the package/folder its disks live in. The service name is localized,
//   so it labels a row and never decides an owner.
// - **IP / Copy SSH Command** for Velox VMs come from each session's lease status (the
//   controller's one `DHCPLeaseWatcher`) or its vmnet reservation.
//
// Foreign VMs are read-only: Show in Finder and Open <owner app>, nothing else.

/// One other app's VM, as the Other Apps group shows it.
struct ForeignMachine: Identifiable, Equatable {
    let key: VMProcessKey
    var id: VMProcessKey { key }
    let owner: VMOwner
    /// The VM's own name: its `config.label`, else its package or folder.
    let name: String
    /// "UTM", "Tart", "Other: <creator>".
    let ownerLabel: String
    /// What Show in Finder selects: the VM's package or folder, else its disk.
    let revealURL: URL?

    /// The installed owner app, for "Open <app>". Nil for CLIs (Tart, Lima) or not installed.
    /// A LaunchServices lookup on each read: only the menu and the action read it, never a cell.
    var ownerAppURL: URL? {
        ForeignMachines.ownerAppBundleID(owner)
            .flatMap { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) }
    }

    var ownerAppName: String? { ownerAppURL?.deletingPathExtension().lastPathComponent }
}

/// Pure row building. This is THE foreign-VM naming/owner-app mechanism (§10).
enum ForeignMachines {
    static let servicePrefix = "Virtual Machine Service for "

    /// Package extensions the known owners keep a VM in.
    static let packageExtensions: Set<String> = ["utm", "vbvm", "bundle", "vm"]

    /// Splits a service name into its creator and `config.label`. Display only: the string is
    /// localized, so a non-English name yields no creator — and the row falls back to paths.
    /// The label may itself hold parentheses ("UTM (Ubuntu (arm64))"), so it starts after the
    /// known owner's name when that is present, else at the FIRST " (" (creators are app
    /// names), and only the final ")" is dropped.
    static func parseServiceName(_ name: String?, owner: VMOwner = .unknown)
        -> (creator: String?, label: String?) {
        guard let full = name?.trimmingCharacters(in: .whitespaces), !full.isEmpty,
              full != VMProcessProbe.serviceBundleID else { return (nil, nil) }
        let prefixed = full.hasPrefix(servicePrefix)
        let rest = prefixed ? String(full.dropFirst(servicePrefix.count)) : full
        var head = rest
        var label: String? = nil
        if rest.hasSuffix(")") {
            let known = owner == .unknown ? nil : owner.label()
            let open = known.flatMap { rest.range(of: $0 + " (") }
                .map { rest.index($0.upperBound, offsetBy: -2) ..< $0.upperBound }
                ?? rest.range(of: " (")
            if let open {
                let inner = rest[open.upperBound..<rest.index(before: rest.endIndex)]
                    .trimmingCharacters(in: .whitespaces)
                if !inner.isEmpty { label = inner }
                head = String(rest[..<open.lowerBound])
            }
        }
        guard prefixed else { return (nil, label) }
        let creator = head.trimmingCharacters(in: .whitespaces)
        return (creator.isEmpty ? nil : creator, label)
    }

    /// The VM's folder or package: the innermost known package around a disk, Tart's
    /// `vms/<name>` directory, else nil (the disk itself is revealed).
    static func container(of file: String, owner: VMOwner, tartHome: String?) -> String? {
        let parts = URL(fileURLWithPath: file).pathComponents
        if let i = parts.lastIndex(where: {
            packageExtensions.contains(($0 as NSString).pathExtension.lowercased())
        }) {
            return NSString.path(withComponents: Array(parts[...i]))
        }
        if owner == .tart, let tartHome {
            let vms = tartHome + "/vms/"
            if file.hasPrefix(vms), let name = file.dropFirst(vms.count).split(separator: "/").first {
                return vms + name
            }
        }
        return nil
    }

    /// A display name from the disk path: the package or Tart VM folder, else the parent folder.
    static func pathName(_ file: String, owner: VMOwner, tartHome: String?) -> String? {
        if let dir = container(of: file, owner: owner, tartHome: tartHome) {
            return ((dir as NSString).lastPathComponent as NSString).deletingPathExtension
        }
        let parent = (file as NSString).deletingLastPathComponent
        let name = (parent as NSString).lastPathComponent
        return name.isEmpty || name == "/" ? nil : name
    }

    /// `tartHome` is the discovery's `VMOwnerContext.tartHome` — never re-derived here (§10).
    static func row(_ process: VMProcess, serviceName: String?, tartHome: String?) -> ForeignMachine {
        let (creator, label) = parseServiceName(serviceName, owner: process.owner)
        let file = process.writableFiles.first
        let ownerLabel = process.owner.label(creator: creator)
        let name = label
            ?? file.flatMap { pathName($0, owner: process.owner, tartHome: tartHome) }
            ?? ownerLabel
        let reveal = file.map {
            container(of: $0, owner: process.owner, tartHome: tartHome) ?? $0
        }
        return ForeignMachine(key: process.key, owner: process.owner, name: name,
                              ownerLabel: process.isOtherUser ? "Other user" : ownerLabel,
                              revealURL: reveal.map { URL(fileURLWithPath: $0) })
    }

    /// The owner apps that are GUI apps (Tart and Lima are CLIs).
    static func ownerAppBundleID(_ owner: VMOwner) -> String? {
        switch owner {
        case .utm: return "com.utmapp.UTM"
        case .virtualBuddy: return "codes.rambo.VirtualBuddy"
        case .dockerDesktop: return "com.docker.docker"
        case .orbStack: return "dev.kdrag0n.MacVirt"
        default: return nil
        }
    }
}

// MARK: - Velox VM addresses

/// What the IP column and Copy SSH Command may claim for a Velox VM.
struct MachineAddress: Equatable {
    let ip: String
    /// Granted this run (or a vmnet reservation). False = an earlier boot's lease: shown
    /// dimmed, never offered for SSH.
    let isLive: Bool

    /// `ssh <ip>` — the guest account defaults to the Mac's (the macOS installer's default
    /// user). Nil unless live and a plain IPv4 literal: the lease file is another process's,
    /// so nothing else reaches a pasteable command.
    var sshCommand: String? {
        guard isLive, IPv4Address(ip) != nil else { return nil }
        return "ssh \(ip)"
    }
}

// MARK: - Controller API

extension MachineController {
    /// One other app's VM: a lookup in the sampler's rows, rebuilt only on change.
    func foreignMachine(_ key: VMProcessKey) -> ForeignMachine? { sampler.foreignMachine(key) }

    func revealForeign(_ machine: ForeignMachine) {
        guard let url = machine.revealURL else { return }
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    func openOwnerApp(_ machine: ForeignMachine) {
        guard let url = machine.ownerAppURL else { return }
        NSWorkspace.shared.openApplication(at: url, configuration: .init())
    }

    /// The address of a running Velox VM (`MachineSession.address`). Never creates a session:
    /// a VM without one is off.
    func address(_ id: String) -> MachineAddress? { existingSession(id)?.address }

    func sshCommand(_ id: String) -> String? { address(id)?.sshCommand }

    func copySSHCommand(_ id: String) {
        guard let command = sshCommand(id) else { return }
        RowActions.copy(command)
    }
}
