import SwiftUI

/// The menu-bar icon: the engine-state SF Symbol, plus a crescent-moon badge in
/// the lower-right corner while Resource Saver is idling the VM, and the running
/// container and VM counts.
///
/// Running (and every non-saving state) is the original `Image(systemName:)` — the
/// size that matches the other menu-bar icons. Sleeping uses a pre-baked template
/// image ([MenuBarIcon]) of the same symbol with the moon knocked out of its alpha
/// channel: the live status bar ignores SwiftUI runtime blend modes, so the
/// knockout has to be baked in rather than composited as a `.destinationOut` overlay.
struct MenuBarLabel: View {
    let symbol: String
    let saving: Bool
    /// Running-container count, shown beside the icon when non-zero — the
    /// zero-click glance ("anything running?") before even opening the panel.
    var count: Int = 0
    /// Running Velox VMs, shown as a small VM badge and count when non-zero.
    var machineCount: Int = 0
    /// A newer Velox exists — a small up-arrow next to the icon (install in the panel).
    var updateAvailable: Bool = false
    /// The app is quitting and still settling the engine or VMs (a Suspend or Shut Down can
    /// take a while): say so in place of the count.
    var quitting: Bool = false

    var body: some View {
        HStack(spacing: 2) {
            icon
            if quitting {
                Text("Quitting…").font(.system(size: 11, weight: .medium))
            } else {
                if count > 0 {
                    Text(verbatim: "\(count)").font(.system(size: 11, weight: .medium))
                }
                if machineCount > 0 {
                    Image(systemName: SidebarItem.machines.systemImage).font(.system(size: 9))
                        .padding(.leading, count > 0 ? 3 : 0)
                    Text(verbatim: "\(machineCount)").font(.system(size: 11, weight: .medium))
                }
            }
            if updateAvailable, !quitting {
                Image(systemName: "arrow.up.circle.fill")
                    .font(.system(size: 9))
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityText)
    }

    /// "Velox, 2 containers, 1 VM running" — the whole label as one element.
    private var accessibilityText: String {
        if quitting { return "Velox, quitting" }
        var parts = ["Velox"]
        if saving { parts.append("idle") }
        var running: [String] = []
        if count > 0 { running.append(count == 1 ? "1 container" : "\(count) containers") }
        if machineCount > 0 { running.append(machineCount == 1 ? "1 VM" : "\(machineCount) VMs") }
        if !running.isEmpty { parts.append(running.joined(separator: ", ") + " running") }
        if updateAvailable { parts.append("update available") }
        return parts.joined(separator: ", ")
    }

    @ViewBuilder
    private var icon: some View {
        if saving {
            Image(nsImage: MenuBarIcon.image(symbol: symbol, saving: true))
                .resizable()
                .scaledToFit()
                .frame(width: 20, height: 20)
        } else {
            Image(systemName: symbol)
        }
    }
}
