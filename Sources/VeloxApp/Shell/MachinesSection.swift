import SwiftUI
import VeloxCore

/// The sidebar's Virtualization section: one navigation row, **Virtual Machines**, and a "+"
/// that opens the New VM sheet.
///
/// Same structural rule as `WorkspacesSection` / `HostsSection`: this renders **only** the
/// section. The sheet is attached to the sidebar `List` by `RootView` (`.newMachineSheet()`),
/// because presentation modifiers hung off a `Section` are unreliable. Unlike those sections,
/// the row here *is* a `List` selection item — it is navigation, to a pane that is always
/// This Mac and works with the engine stopped.
struct MachinesSection: View {
    @Environment(MachineController.self) private var machines
    @Environment(EngineController.self) private var engine

    var body: some View {
        Section {
            Label(SidebarItem.machines.title, systemImage: SidebarItem.machines.systemImage)
                .tag(SidebarItem.machines)
        } header: {
            HStack(spacing: 4) {
                Text("Virtualization")
                Spacer(minLength: 8)
                SidebarAddButton(help: "New VM") {
                    machines.panel.beginNew(folder: engine.config.machineFolderURL)
                }
            }
            .padding(.trailing, 8)
        }
    }
}
