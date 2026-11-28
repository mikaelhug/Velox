import SwiftUI
import VeloxCore

/// Add a disk, or grow one. Sizes in GB; growing never shrinks.
struct DiskEditorSheet: View {
    let editor: MachineSettingsView.DiskEditor
    let guest: MachineSpec.Guest
    let done: (UInt64, MachineSpec.DiskSpec.Bus) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var gib: Int
    @State private var bus: MachineSpec.DiskSpec.Bus = .virtio

    private let range: ClosedRange<Int>

    init(editor: MachineSettingsView.DiskEditor, guest: MachineSpec.Guest,
         done: @escaping (UInt64, MachineSpec.DiskSpec.Bus) -> Void) {
        self.editor = editor
        self.guest = guest
        self.done = done
        switch editor {
        case .add:
            range = 1...MachinePanel.maxDiskGiB
            _gib = State(initialValue: 32)
        case .grow(let disk):
            let current = Int(disk.sizeBytes / MachineSpec.gib)
            let upper = max(current + 8, MachinePanel.maxDiskGiB)
            range = (current + 1)...upper
            _gib = State(initialValue: min(current + 16, upper))
        }
    }

    private var isAdd: Bool { if case .add = editor { return true } else { return false } }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(isAdd ? "Add Disk" : "Grow Disk").font(.headline)
            Form {
                LabeledContent("Size") {
                    IntSlider(value: $gib, range: range,
                              step: isAdd ? IntSlider.diskStep(upper: range.upperBound) : 1, unit: "GB")
                }
                if isAdd && guest == .linux {
                    Picker("Bus", selection: $bus) {
                        ForEach(MachineSpec.DiskSpec.Bus.allCases, id: \.self) { Text($0.displayName).tag($0) }
                    }
                }
            }
            .formStyle(.grouped)
            if !isAdd {
                Text("Can't be undone.").font(.caption).foregroundStyle(.secondary)
            }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(isAdd ? "Add" : "Grow") { done(UInt64(gib) * MachineSpec.gib, bus) }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 420)
    }
}

/// A new vmnet network: name + Shared / Private.
struct NewNetworkSheet: View {
    let error: String?
    let busy: Bool
    let create: (String, MachineNetwork.Mode) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var name = "VM Network"
    @State private var mode: MachineNetwork.Mode = .shared

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("New Network").font(.headline)
            Form {
                TextField("Name", text: $name)
                NetworkModePicker(mode: $mode)
            }
            .formStyle(.grouped)
            Text(mode.hint).font(.caption).foregroundStyle(.secondary)
            HStack {
                if let error { Text(error).font(.caption).foregroundStyle(.red).lineLimit(2) }
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Create") { create(MachineSpec.normalized(name), mode) }
                    .keyboardShortcut(.defaultAction)
                    .disabled(busy || MachineSpec.normalized(name).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 380)
    }
}

/// Edit a vmnet network: name, Shared / Private, port forwards. The subnet and reservations
/// are shown, not edited (reservations follow the VMs; `MachineNetworkStore` keeps them).
struct NetworkEditorSheet: View {
    let network: MachineNetwork
    let error: String?
    let busy: Bool
    let save: (String, MachineNetwork.Mode, [MachineNetwork.PortForward]) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var name: String
    @State private var mode: MachineNetwork.Mode
    @State private var rows: [Row]
    @State private var localError: String?

    /// One editable forward. Ports as `Int?` so a cleared field is "invalid", not 0.
    struct Row: Identifiable {
        let id = UUID()
        var proto: MachineNetwork.PortForward.Proto = .tcp
        var hostPort: Int?
        var guestIP: String
        var guestPort: Int?
    }

    init(network: MachineNetwork, error: String?, busy: Bool,
         save: @escaping (String, MachineNetwork.Mode, [MachineNetwork.PortForward]) -> Void) {
        self.network = network
        self.error = error
        self.busy = busy
        self.save = save
        _name = State(initialValue: network.name)
        _mode = State(initialValue: network.mode)
        _rows = State(initialValue: network.forwards.map {
            Row(proto: $0.proto, hostPort: Int($0.hostPort), guestIP: $0.guestIP, guestPort: Int($0.guestPort))
        })
    }

    /// A new row targets the first reserved VM, else the first reservable address.
    private var defaultGuestIP: String {
        network.reservations.first?.ip ?? network.nextReservableIP()?.description ?? ""
    }

    private func forwards() -> [MachineNetwork.PortForward]? {
        var out: [MachineNetwork.PortForward] = []
        for row in rows {
            guard let h = row.hostPort.flatMap({ UInt16(exactly: $0) }), h > 0,
                  let g = row.guestPort.flatMap({ UInt16(exactly: $0) }), g > 0 else { return nil }
            out.append(.init(proto: row.proto, hostPort: h,
                             guestIP: row.guestIP.trimmingCharacters(in: .whitespaces), guestPort: g))
        }
        return out
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Edit Network").font(.headline)
            Form {
                Section {
                    TextField("Name", text: $name)
                    NetworkModePicker(mode: $mode)
                    LabeledContent("Subnet", value: network.cidr)
                } footer: {
                    Text(mode.hint).font(.caption).foregroundStyle(.secondary)
                }
                Section {
                    if rows.isEmpty {
                        Text("No port forwards.").foregroundStyle(.secondary)
                    }
                    ForEach($rows) { $row in
                        HStack {
                            Picker("Protocol", selection: $row.proto) {
                                Text("TCP").tag(MachineNetwork.PortForward.Proto.tcp)
                                Text("UDP").tag(MachineNetwork.PortForward.Proto.udp)
                            }
                            .labelsHidden().fixedSize()
                            TextField("Mac Port", value: $row.hostPort, format: .number.grouping(.never))
                                .frame(width: 64)
                            Image(systemName: "arrow.right").foregroundStyle(.secondary)
                            TextField("VM IP", text: $row.guestIP).monospaced()
                            TextField("VM Port", value: $row.guestPort, format: .number.grouping(.never))
                                .frame(width: 64)
                            Button("Remove", systemImage: "minus.circle") {
                                rows.removeAll { $0.id == row.id }
                            }
                            .labelStyle(.iconOnly).buttonStyle(.borderless)
                            .help("Remove")
                        }
                        .textFieldStyle(.roundedBorder)
                    }
                    Button("Add Port Forward") {
                        rows.append(Row(guestIP: defaultGuestIP))
                    }
                } header: {
                    Text("Port Forwards")
                } footer: {
                    Text(rows.isEmpty ? "Applies after its VMs stop."
                                      : "\(MachineNetwork.forwardExposureHint) Applies after its VMs stop.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            .formStyle(.grouped)
            HStack {
                if let message = localError ?? error {
                    Text(message).font(.caption).foregroundStyle(.red).lineLimit(2)
                }
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save") {
                    guard let list = forwards() else { localError = "Invalid port."; return }
                    localError = nil
                    save(MachineSpec.normalized(name), mode, list)
                }
                .keyboardShortcut(.defaultAction)
                .disabled(busy || MachineSpec.normalized(name).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 520)
    }
}

/// Shared / Private, for both network sheets.
private struct NetworkModePicker: View {
    @Binding var mode: MachineNetwork.Mode

    var body: some View {
        Picker("Type", selection: $mode) {
            ForEach(MachineNetwork.Mode.allCases, id: \.self) { Text($0.displayName).tag($0) }
        }
        .pickerStyle(.segmented)
    }
}
