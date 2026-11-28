import SwiftUI

/// The resource dashboards, the engine log and the Virtual Machines pane, reachable from the
/// sidebar. `.machines` is always This Mac and works with the engine stopped.
enum SidebarItem: String, Hashable, CaseIterable, Identifiable {
    case overview
    case containers
    case images
    case volumes
    case networks
    case engineLogs
    case machines

    var id: String { rawValue }

    var title: String {
        switch self {
        case .overview:   return "Overview"
        case .containers: return "Containers"
        case .images:     return "Images"
        case .volumes:    return "Volumes"
        case .networks:   return "Networks"
        case .engineLogs: return "Engine Logs"
        case .machines:   return "Virtual Machines"
        }
    }

    var systemImage: String {
        switch self {
        case .overview:   return "square.grid.2x2"
        case .containers: return "shippingbox"
        case .images:     return "square.stack.3d.up"
        case .volumes:    return "externaldrive"
        case .networks:   return "network"
        case .engineLogs: return "doc.text.magnifyingglass"
        case .machines:   return "desktopcomputer"
        }
    }
}
