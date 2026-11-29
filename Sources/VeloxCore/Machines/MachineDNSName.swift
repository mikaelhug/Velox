import Foundation

/// The names a Velox VM answers under `vm.velox.local` (`NameDNSResponder.machineSuffix`).
///
/// One rule for every reader — the name map the app publishes, the VM table and inspector,
/// `velox vm ls` — so what Velox shows is what the responder answers. Pure, so it is testable.
public enum MachineDNSName {
    /// A VM name as one DNS label: lowercase ASCII letters, digits and single hyphens, at most
    /// 63 characters ("Ubuntu 24.04" → `ubuntu-24-04`). Nil when nothing usable is left.
    public static func label(_ name: String) -> String? {
        var out = ""
        var pendingHyphen = false
        for scalar in name.lowercased().unicodeScalars {
            if scalar.isASCII, CharacterSet.alphanumerics.contains(scalar) {
                if pendingHyphen, !out.isEmpty { out.append("-") }
                pendingHyphen = false
                out.unicodeScalars.append(scalar)
            } else {
                pendingHyphen = true
            }
        }
        let label = String(out.prefix(63))
        let trimmed = label.hasSuffix("-") ? String(label.dropLast()) : label
        return trimmed.isEmpty ? nil : trimmed
    }

    /// `<label>.vm.velox.local`.
    public static func hostname(label: String) -> String {
        label + NameDNSResponder.machineSuffix
    }

    /// Whether a VM on this NIC can ever be published under `vm.velox.local` — what the app
    /// publishes is a vmnet reservation or a NAT lease, nothing else. NAT: yes. Bridged: no
    /// (its lease lives on the LAN's DHCP server). vmnet: only with a reservation for this MAC
    /// on its network. Filters which names are *shown*; the ranking stays over every listed VM
    /// so a shown label matches `publishedMap`. `networks` is read only for a vmnet NIC.
    public static func canPublish(_ nic: MachineSpec.NetworkSpec,
                                  networks: @autoclosure () -> [MachineNetwork]) -> Bool {
        switch nic.mode {
        case .nat: return true
        case .bridged: return false
        case .vmnet:
            guard let id = nic.networkID else { return false }
            return networks().first { $0.id == id }?.reservedIP(forMAC: nic.macAddress) != nil
        }
    }

    /// The hostname to show for each VM, in display order: `<name>.vm.velox.local` for the
    /// first VM holding a label, `<id>.vm.velox.local` for a later one sharing it (or one whose
    /// name has no usable label, or whose label is another listed VM's id). The id always
    /// answers, so a shown name never points at another VM. Keyed by the lowercased id.
    public static func hostnames(_ machines: [(id: String, name: String)]) -> [String: String] {
        labels(machines).mapValues { hostname(label: $0) }
    }

    /// The name service's `.machines` map — the one rule `hostnames` shows, applied to
    /// addresses. Every listed VM is ranked (running or not), so a stopped first-listed VM
    /// keeps its label and a later one sharing it answers only by id. Only VMs with an entry
    /// in `addresses` (live IPv4, keyed by lowercased id) are published. `unlisted` — live
    /// sessions with no listing — answer by id, plus their label when it collides with nothing.
    public static func publishedMap(machines: [(id: String, name: String)],
                                    addresses: [String: in_addr_t],
                                    unlisted: [(id: String, name: String)] = []) -> [String: in_addr_t] {
        let assigned = labels(machines)
        var map: [String: in_addr_t] = [:]
        for (id, l) in assigned {
            guard let ip = addresses[id] else { continue }
            map[id] = ip
            map[l] = ip
        }
        // Every name a listed VM holds, published or not, plus every unlisted id.
        var taken = Set(assigned.keys).union(assigned.values)
        let unlistedIDs = unlisted.map { $0.id.lowercased() }
        for (m, id) in zip(unlisted, unlistedIDs) {
            guard let ip = addresses[id], !taken.contains(id) else { continue }
            map[id] = ip
            taken.insert(id)
            if let l = label(m.name), !taken.contains(l), !unlistedIDs.contains(l) {
                map[l] = ip
                taken.insert(l)
            }
        }
        return map
    }

    /// The label each VM answers by besides its id (or the id itself), keyed by lowercased id.
    /// Ids are reserved first, so no name label can equal another VM's id; then names claim
    /// labels in listing order.
    private static func labels(_ machines: [(id: String, name: String)]) -> [String: String] {
        var taken = Set(machines.map { $0.id.lowercased() })
        var out: [String: String] = [:]
        for m in machines {
            let id = m.id.lowercased()
            guard out[id] == nil else { continue }   // a duplicate id keeps its first label
            if let l = label(m.name), l == id || !taken.contains(l) {
                taken.insert(l)
                out[id] = l
            } else {
                out[id] = id
            }
        }
        return out
    }
}
