import SwiftUI

/// The "+" in a sidebar section header (Workspaces, Hosts, …).
///
/// Split out because a bare `Image` in a `.plain` button is a ~10pt hit target with no
/// feedback — it reads as decoration rather than a control. The padding gives it a real
/// target, and the hover fill is what tells you it is one.
struct SidebarAddButton: View {
    let help: String
    let action: () -> Void
    @State private var hovering = false
    @Environment(\.isEnabled) private var isEnabled

    init(help: String, action: @escaping () -> Void) {
        self.help = help
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            Image(systemName: "plus")
                .font(.caption.weight(.semibold))
                .frame(width: 13, height: 13)          // square, so the hover fill isn't oblong
                .padding(3)
                .background(
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .fill(hovering && isEnabled ? AnyShapeStyle(.quaternary)
                                                    : AnyShapeStyle(.clear)))
                .contentShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
        }
        .buttonStyle(.plain)
        .foregroundStyle(.secondary)
        .onHover { hovering = $0 }
        .help(help)
    }
}
