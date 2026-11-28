import SwiftUI
import VeloxCore

/// The one device list behind the VM window's USB menu and Settings › USB (§10).
extension MachineUSBAttachments {
    /// One device to show: a host device (with its attachment, if `session` holds it), or a
    /// held device that has dropped out of the host's list, kept so its Detach stays reachable.
    struct Row: Identifiable {
        /// `USBAccessoryInfo.id` (the attachment's `accessoryID` when the host lost it).
        let id: UInt64
        let name: String
        let idString: String
        /// Nil when the host no longer lists it.
        let device: USBAccessoryInfo?
        let attachment: Attached?
    }

    /// The host's devices first, then the held ones it no longer lists.
    func rows(on session: MachineSession, host devices: [USBAccessoryInfo]) -> [Row] {
        let attached = self.devices(on: session)
        let held = Dictionary(attached.map { ($0.accessoryID, $0) }, uniquingKeysWith: { a, _ in a })
        let listed = Set(devices.map(\.id))
        let present = devices.map {
            Row(id: $0.id, name: $0.name, idString: $0.descriptor.idString, device: $0, attachment: held[$0.id])
        }
        let missing = attached.filter { !listed.contains($0.accessoryID) }.map {
            Row(id: $0.accessoryID, name: $0.name, idString: $0.idString, device: nil, attachment: $0)
        }
        return present + missing
    }
}

extension View {
    /// The one Detach confirmation, for the window's USB menu and Settings › USB: a device
    /// pulled while the guest writes to it can lose data. Raise it by setting `pending`.
    func usbDetachConfirmation(_ pending: Binding<MachineUSBAttachments.Attached?>,
                               from session: MachineSession) -> some View {
        confirmationDialog("Detach “\(pending.wrappedValue?.name ?? "")”?",
                           isPresented: Binding(get: { pending.wrappedValue != nil },
                                                set: { if !$0 { pending.wrappedValue = nil } }),
                           titleVisibility: .visible, presenting: pending.wrappedValue) { entry in
            Button("Detach", role: .destructive) {
                Task { await MachineUSBAttachments.shared.detach(entry, from: session) }
            }
        } message: { _ in
            Text("Eject it in the guest first.")
        }
    }
}
