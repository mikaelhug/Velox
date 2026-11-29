import Foundation

/// Thread-safe `name → IPv4` maps for direct (named) access, one per **source**, read by the one
/// `NameDNSResponder` (owned by `NameService`):
///
///   • `.engine` — containers, filled by `DockerEventsWatcher` on every reconcile (it already
///     lists containers); answers `<name>.velox.local`.
///   • `.machines` — Velox VMs, filled by the machines layer from the addresses it already knows
///     (vmnet reservations / session leases — never a lease-file poll, §8); answers
///     `<vm>.vm.velox.local`.
///
/// Per-source so each producer replaces only its own map: the engine stopping (or napping)
/// clears `.engine` without touching VM names, and a VM list change never wipes containers.
/// Addresses are stored in **network byte order** (`in_addr_t`) so the responder drops them
/// straight into a DNS A record. Mirrors the `PublishedEndpoints` holder used by the conduit pool.
public final class NameRegistry: @unchecked Sendable {
    /// Who owns a map. One producer per source; the full reconcile is its source of truth.
    public enum Source: Sendable, Hashable, CaseIterable {
        case engine
        case machines
    }

    private let lock = NSLock()
    private var maps: [Source: [String: in_addr_t]] = [:]

    public init() {}

    /// Replace the whole `.engine` map (the containers). Kept for the watcher's original call
    /// shape; same as `update(m, source: .engine)`.
    public func update(_ m: [String: in_addr_t]) {
        update(m, source: .engine)
    }

    /// Replace one source's whole map. The full reconcile is the source of truth (CLAUDE.md §8),
    /// so a missed event self-heals on the next reconcile. Keys are lowercased here so every
    /// producer gets case-insensitive lookups without having to remember to.
    public func update(_ m: [String: in_addr_t], source: Source) {
        var lowered: [String: in_addr_t] = [:]
        lowered.reserveCapacity(m.count)
        for (k, v) in m { lowered[k.lowercased()] = v }
        lock.lock(); maps[source] = lowered; lock.unlock()
    }

    /// Drop one source's names (its producer stopped): lookups for it answer NXDOMAIN at once.
    public func clear(_ source: Source) {
        lock.lock(); maps[source] = nil; lock.unlock()
    }

    /// The container address (network byte order) for a bare, lowercased name, or nil.
    public func address(for name: String) -> in_addr_t? {
        address(for: name, source: .engine)
    }

    /// The address one source holds for a bare name, or nil.
    public func address(for name: String, source: Source) -> in_addr_t? {
        lock.lock(); defer { lock.unlock() }; return maps[source]?[name.lowercased()]
    }

    /// A snapshot of one source's map (diagnostics, `velox dns status`).
    public func names(_ source: Source) -> [String: in_addr_t] {
        lock.lock(); defer { lock.unlock() }; return maps[source] ?? [:]
    }
}
