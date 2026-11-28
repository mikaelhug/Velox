import SwiftUI
import UniformTypeIdentifiers
@preconcurrency import Virtualization
import VeloxCore

/// Opens a VM's settings (by machine id), optionally at one category. Injected by whoever
/// owns the settings window (`machineSettingsOpener()`).
struct OpenMachineSettingsAction: Equatable {
    let open: @MainActor (String, MachineSettingsCategory?) -> Void
    init(_ open: @escaping @MainActor (String, MachineSettingsCategory?) -> Void) { self.open = open }
    /// `section` nil keeps the window's last category.
    @MainActor func callAsFunction(_ id: String, section: MachineSettingsCategory? = nil) {
        open(id, section)
    }
    /// Injected once per scene; never swapped for a different behaviour.
    static func == (lhs: Self, rhs: Self) -> Bool { true }
}

extension EnvironmentValues {
    /// Nil hides the window's Settings button.
    @Entry var openMachineSettings: OpenMachineSettingsAction? = nil
}

/// What covers (or sits on) the VM screen. One pure decision, so the window never shows a
/// live screen and a Start button at once.
enum MachineScreenOverlay: Equatable {
    /// The live screen, nothing on top.
    case none
    /// Off: last thumbnail + Start (macOS: also Start in Recovery).
    case stopped
    /// Off with a saved state: last thumbnail + Resume.
    case suspended
    /// A transition. `blocking` covers the screen (no frames yet, or a save in progress);
    /// otherwise a small capsule rides on the live screen.
    case progress(String, blocking: Bool)
    /// The macOS installer owns the VM.
    case installing(MachineSession.InstallPhase?)
    /// Paused: dimmed screen + Resume.
    case paused
    /// Live, but the screen couldn't be bound: Retry instead of an endless spinner.
    case noScreen
    /// The bundle is gone (unplugged drive, deleted outside Velox).
    case missing
    /// Another process holds `run.lock`.
    case elsewhere

    static func resolve(state: MachineRunState, installPhase: MachineSession.InstallPhase?,
                        bundleExists: Bool, lockedElsewhere: Bool, hasScreen: Bool,
                        screenFailed: Bool = false) -> Self {
        if !bundleExists { return .missing }
        switch state {
        case .stopped: return lockedElsewhere ? .elsewhere : .stopped
        case .suspended: return lockedElsewhere ? .elsewhere : .suspended
        case .installing: return .installing(installPhase)
        case .starting: return .progress("Starting…", blocking: !hasScreen)
        case .restoring: return .progress("Resuming…", blocking: true)
        case .saving: return .progress("Saving…", blocking: true)
        case .stopping: return .progress("Shutting Down…", blocking: !hasScreen)
        case .paused: return .paused
        case .running:
            if hasScreen { return .none }
            return screenFailed ? .noScreen : .progress("Starting…", blocking: true)
        }
    }
}

/// One VM's window (`WindowGroup(id: WindowID.machine, for: MachineWindowTarget.self)`).
/// Closing it never stops the VM: the session keeps the adaptor and the next window rebinds it.
struct MachineWindowHost: View {
    let target: MachineWindowTarget
    @Environment(MachineController.self) private var machines

    var body: some View {
        Group {
            if let session = machines.session(target.machineID) {
                MachineWindowContent(session: session)
            } else if machines.hasLoaded {
                ContentUnavailableView("Not Found", systemImage: "questionmark.square.dashed")
            } else {
                ProgressView()
            }
        }
        .frame(minWidth: 640, minHeight: 400)
        .task {
            MachineThumbnailer.shared.track(machines)
            await machines.loadIfNeeded()
        }
        .onAppear { AppPresence.windowAppeared() }
    }
}

private struct MachineWindowContent: View {
    let session: MachineSession
    @Environment(\.openMachineSettings) private var openSettings
    @State private var screen: MachineScreen
    @State private var adaptor: VZVirtualMachineViewAdaptor?
    @State private var adaptorGeneration = 0
    /// The boot `adaptor` belongs to.
    @State private var boundBoot: Date?
    /// The last fetch for a running VM came back empty.
    @State private var screenFailed = false
    @State private var screenAttempt = 0
    @State private var thumbnail: NSImage?
    @State private var confirmForceStop = false
    @State private var confirmRecovery = false
    @State private var confirmStartFresh = false
    @State private var pickingMedia = false
    @State private var checkpointsFor: MachineSession?
    @State private var showingConsole = false

    init(session: MachineSession) {
        self.session = session
        _screen = State(initialValue: MachineScreen(machineID: session.id,
                                                    thumbnailURL: session.bundle.thumbnailURL))
    }

    private var caps: MachineCapabilities { session.capabilities }
    private var thumbnails: MachineThumbnailer { .shared }
    /// USB hot-plug needs a running guest: the same row as Shut Down (allowed only while
    /// running; "Resume first." / "Busy." / "Not running." otherwise).
    private var mediaChange: MachineCapability { caps.shutDown }

    /// What the screen fetch depends on: the boot, whether it can have a screen yet, retries.
    private struct ScreenKey: Equatable {
        let boot: Date?
        let ready: Bool
        let attempt: Int
    }

    private var screenKey: ScreenKey {
        ScreenKey(boot: session.startedAt,
                  ready: session.state == .running || session.state == .paused,
                  attempt: screenAttempt)
    }

    private var overlay: MachineScreenOverlay {
        .resolve(state: session.state, installPhase: session.installPhase,
                 bundleExists: session.bundleExists, lockedElsewhere: session.lockedElsewhere,
                 hasScreen: adaptor != nil, screenFailed: screenFailed)
    }

    var body: some View {
        ZStack {
            Color.black
            if let adaptor {
                MachineDisplayView(adaptor: adaptor, generation: adaptorGeneration,
                                   capturesSystemKeys: session.spec.capturesSystemKeys,
                                   autoResize: session.spec.display.autoResize,
                                   screen: screen)
                    .opacity(dimsScreen ? 0.35 : 1)
            }
            overlayView
        }
        .overlay(alignment: .top) { banner }
        .ignoresSafeArea(edges: .bottom)
        .navigationTitle(session.name)
        .navigationSubtitle(statusText)
        .toolbar { toolbar }
        .windowToolbarFullScreenVisibility(.onHover)
        .confirmationDialog("Force stop \(session.name)?", isPresented: $confirmForceStop) {
            Button("Force Stop", role: .destructive) { Task { await session.forceStop() } }
        } message: {
            Text(caps.forceStop.confirm ?? "")
        }
        .confirmationDialog("Start in Recovery?", isPresented: $confirmRecovery) {
            Button("Start in Recovery", role: .destructive) {
                Task { await session.start(recovery: true, discardingSavedState: true) }
            }
        } message: {
            Text("Discards the suspended state.")
        }
        .confirmationDialog("Start Fresh?", isPresented: $confirmStartFresh) {
            Button("Start Fresh", role: .destructive) { Task { await session.startFresh() } }
        } message: {
            Text(MachineSession.startFreshConfirm)
        }
        .checkpointsSheet($checkpointsFor, actions: .session)
        .sheet(isPresented: $showingConsole) { MachineConsoleSheet(store: session.console) }
        .fileImporter(isPresented: $pickingMedia,
                      allowedContentTypes: [UTType(filenameExtension: "iso") ?? .diskImage, .diskImage]) {
            if case .success(let url) = $0 { Task { await session.insertMedia(url) } }
        }
        // One adaptor per boot (S1): fetched when a boot starts, again once it runs if that
        // came back empty, and on Retry; dropped when the boot ends.
        .task(id: screenKey) { await fetchScreen() }
        .task(id: session.state) { reloadThumbnailIfOff() }
        .onChange(of: thumbnails.revision(session.id)) { reloadThumbnailIfOff() }
        .onAppear {
            let owner = session
            screen.shouldCaptureOnClose = { [weak owner] in owner?.isLive ?? false }
            // Captures on pause/stop/save from any source run in the thumbnailer.
            thumbnails.windowAppeared(screen)
        }
        .onDisappear { thumbnails.windowDisappeared(screen) }
    }

    private func fetchScreen() async {
        guard let boot = session.startedAt else {
            adaptor = nil; boundBoot = nil; screenFailed = false
            return
        }
        if adaptor != nil, boundBoot == boot { return }
        let value = await session.viewAdaptor()
        guard !Task.isCancelled, session.startedAt == boot else { return }
        if let value {
            adaptor = value
            boundBoot = boot
            adaptorGeneration &+= 1
            screenFailed = false
        } else {
            adaptor = nil
            boundBoot = nil
            screenFailed = session.state == .running || session.state == .paused
        }
    }

    private var dimsScreen: Bool {
        switch overlay {
        case .paused: return true
        case .progress(_, let blocking): return blocking
        default: return false
        }
    }

    private func reloadThumbnailIfOff() {
        guard !session.isLive else { return }
        thumbnail = MachineScreen.loadThumbnail(session.bundle.thumbnailURL)
    }

    // MARK: - Overlays

    @ViewBuilder private var overlayView: some View {
        switch overlay {
        case .none:
            EmptyView()
        case .stopped, .suspended:
            ZStack {
                if let thumbnail {
                    Image(nsImage: thumbnail).resizable().scaledToFit()
                        .opacity(0.45).blur(radius: 2)
                }
                OverlayCard {
                    Label(overlay == .suspended ? "Suspended" : "Stopped",
                          systemImage: overlay == .suspended ? "moon.zzz" : "power")
                        .font(.title3.weight(.semibold))
                    HStack {
                        if caps.needsInstall {
                            Button("Install macOS", systemImage: "arrow.down.circle") {
                                installMacOS(chooseFile: false)
                            }
                            .buttonStyle(.glassProminent)
                            .help("Install the latest macOS")
                            Button("Choose IPSW…") { installMacOS(chooseFile: true) }
                                .buttonStyle(.glass)
                        } else {
                            Button(overlay == .suspended ? "Resume" : "Start", systemImage: "play.fill") {
                                Task { await session.start() }
                            }
                            .buttonStyle(.glassProminent)
                            .disabled(!caps.start.isAllowed)
                        }
                        if session.guest == .macOS, !caps.needsInstall {
                            Button("Recovery") { startRecovery() }
                                .buttonStyle(.glass)
                                .disabled(!caps.start.isAllowed)
                                .help("Start in Recovery")
                        }
                        // The way out of a saved state that won't restore: a confirmed cold boot.
                        if overlay == .suspended, !caps.needsInstall {
                            Button("Start Fresh") { confirmStartFresh = true }
                                .buttonStyle(.glass)
                                .disabled(!caps.start.isAllowed)
                                .help("Discard the saved state and boot")
                        }
                    }
                    .controlSize(.large)
                }
            }
        case .progress(let label, let blocking):
            if blocking {
                OverlayCard {
                    ProgressView()
                    Text(label).font(.headline)
                }
            } else {
                VStack {
                    Spacer()
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.small)
                        Text(label).font(.callout)
                    }
                    .padding(.horizontal, 12).padding(.vertical, 6)
                    .glassEffect(.regular, in: .capsule)
                    .padding(.bottom, 16)
                }
            }
        case .installing(let phase):
            OverlayCard {
                Label("Installing macOS", systemImage: "arrow.down.circle")
                    .font(.title3.weight(.semibold))
                installProgress(phase)
                    .frame(width: 260)
                HStack(spacing: 4) {
                    Text(installLabel(phase))
                    if let started = session.installStarted {
                        Text("·")
                        Text(started, style: .timer).monospacedDigit()
                    }
                }
                .font(.callout).foregroundStyle(.secondary)
                Button("Cancel", role: .cancel) { session.cancelInstall() }
                    .buttonStyle(.glass)
            }
        case .paused:
            OverlayCard {
                Label("Paused", systemImage: "pause.fill").font(.title3.weight(.semibold))
                Button("Resume", systemImage: "play.fill") { Task { await session.resume() } }
                    .buttonStyle(.glassProminent)
                    .controlSize(.large)
                    .disabled(!caps.resume.isAllowed)
            }
        case .noScreen:
            OverlayCard {
                Label("No Display", systemImage: "display.trianglebadge.exclamationmark")
                    .font(.title3.weight(.semibold))
                Button("Retry", systemImage: "arrow.clockwise") { screenAttempt &+= 1 }
                    .buttonStyle(.glassProminent)
                    .controlSize(.large)
            }
        case .missing:
            ContentUnavailableView("Not Found", systemImage: "externaldrive.badge.questionmark",
                                   description: Text("VM files are missing."))
        case .elsewhere:
            ContentUnavailableView("In Use", systemImage: "lock",
                                   description: Text("Open in another app."))
        }
    }

    @ViewBuilder private func installProgress(_ phase: MachineSession.InstallPhase?) -> some View {
        switch phase {
        case .downloading(let p?), .installing(let p): ProgressView(value: p)
        default: ProgressView().progressViewStyle(.linear)
        }
    }

    private func installLabel(_ phase: MachineSession.InstallPhase?) -> String {
        switch phase {
        case .downloading(let p?): return "Downloading \(Int(p * 100))%"
        case .downloading(nil): return "Downloading…"
        case .installing(let p): return "Installing \(Int(p * 100))%"
        case .preparing, nil: return "Preparing…"
        }
    }

    // MARK: - Banner (errors, notices, overdue shutdown)

    @ViewBuilder private var banner: some View {
        if session.shutdownOverdue {
            BannerView(text: "Not responding.", systemImage: "exclamationmark.triangle") {
                Button("Force Stop") { confirmForceStop = true }
            }
        } else if let message = session.error ?? session.notice {
            BannerView(text: message,
                       systemImage: session.error != nil ? "exclamationmark.triangle" : "info.circle") {
                Button("Dismiss", systemImage: "xmark") { session.clearMessages() }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
            }
        }
    }

    // MARK: - Toolbar

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        ToolbarItemGroup(placement: .primaryAction) {
            powerMenu
            if session.state == .paused {
                Button("Resume", systemImage: "play.fill") { Task { await session.resume() } }
                    .disabled(!caps.resume.isAllowed)
            } else {
                // The thumbnail is taken on the `.paused` transition (any source).
                Button("Pause", systemImage: "pause.fill") { Task { await session.pause() } }
                .disabled(!caps.pause.isAllowed)
                .help(caps.pause.reason ?? "Pause")
            }
        }
        ToolbarSpacer(.fixed, placement: .primaryAction)
        ToolbarItemGroup(placement: .primaryAction) {
            checkpointMenu
            mediaMenu
            usbMenu
            if let openSettings {
                Button("Shared Folders", systemImage: "folder") {
                    openSettings(session.id, section: .sharing)
                }
                .help("Shared Folders")
            }
            // The serial console (`ConsoleTail`): Linux guests only (S10).
            if session.guest == .linux {
                Button("Console", systemImage: "terminal") { showingConsole = true }
                    .help("Console")
            }
            if let openSettings {
                Button("Settings", systemImage: "gearshape") { openSettings(session.id) }
                    .help("Settings")
            }
        }
    }

    private var powerMenu: some View {
        Menu {
            if caps.needsInstall {
                Menu("Install macOS", systemImage: "arrow.down.circle") { installMenuItems }
            } else {
                Button(session.state == .suspended ? "Resume" : "Start", systemImage: "play") {
                    Task { await session.start() }
                }
                .disabled(!caps.start.isAllowed)
            }
            if session.guest == .macOS, !caps.needsInstall {
                Button("Start in Recovery", systemImage: "lifepreserver") { startRecovery() }
                    .disabled(!caps.start.isAllowed)
            }
            Divider()
            Button("Shut Down", systemImage: "power") { shutDown() }
                .disabled(!caps.shutDown.isAllowed)
            Button("Restart", systemImage: "arrow.clockwise") { restart() }
                .disabled(!caps.shutDown.isAllowed)
            // Captured on the running → saving edge.
            Button("Suspend", systemImage: "moon") { Task { await session.suspend() } }
            .disabled(!caps.suspend.isAllowed)
            .help(caps.suspend.reason ?? "Suspend")
            Divider()
            Button("Force Stop", systemImage: "xmark.octagon", role: .destructive) {
                confirmForceStop = true
            }
            .disabled(!caps.forceStop.isAllowed)
        } label: {
            Label("Power", systemImage: "power")
        } primaryAction: {
            if caps.needsInstall { installMacOS(chooseFile: false) }
            else if caps.start.isAllowed { Task { await session.start() } }
            else if caps.shutDown.isAllowed { shutDown() }
        }
        .help(caps.needsInstall ? "Install macOS" : caps.start.isAllowed ? "Start" : "Shut Down")
    }

    @ViewBuilder private var installMenuItems: some View {
        Button("Latest") { installMacOS(chooseFile: false) }
        Button("Choose IPSW…") { installMacOS(chooseFile: true) }
    }

    /// The retry after a failed or cancelled install (`MachineController.installMacOS`).
    private func installMacOS(chooseFile: Bool) {
        session.controller?.installMacOS(session.id, chooseFile: chooseFile)
    }

    private var checkpointMenu: some View {
        Menu {
            Button("Take Checkpoint", systemImage: "camera") {
                Task { await session.takeCheckpoint() }
            }
            .disabled(!caps.checkpoint.isAllowed)
            Button("Checkpoints…", systemImage: "list.bullet") { checkpointsFor = session }
        } label: {
            Label("Checkpoints", systemImage: "clock.arrow.trianglehead.counterclockwise.rotate.90")
        } primaryAction: {
            checkpointsFor = session
        }
        .help("Checkpoints")
    }

    private func shutDown() {
        // A guest shutdown keeps VZ "running" until power-off: capture before asking.
        thumbnails.capture(session.id)
        Task { await session.shutDown() }
    }

    /// Shut Down (with its Force Stop offer), then Start.
    private func restart() {
        thumbnails.capture(session.id)
        Task { await session.restart() }
    }

    /// A cold boot: from a suspended VM it throws the saved state away, so ask first.
    /// Consent is passed only from the confirmed dialog; an unconfirmed start over a saved
    /// state the cached `state` didn't show yet is refused by the boot.
    private func startRecovery() {
        if session.state == .suspended { confirmRecovery = true }
        else { Task { await session.start(recovery: true) } }
    }

    private var mediaMenu: some View {
        Menu {
            Button("Insert…", systemImage: "opticaldisc") { pickingMedia = true }
                .disabled(!mediaChange.isAllowed)
            if !session.media.isEmpty {
                Divider()
                ForEach(session.media) { item in
                    Button("Eject \(item.name)", systemImage: "eject") {
                        Task { await session.eject(item) }
                    }
                    .disabled(!mediaChange.isAllowed)
                }
            }
        } label: {
            Label("Media", systemImage: "opticaldisc")
        }
        .help(mediaChange.reason ?? "Media")
    }

    /// USB passthrough hot-plug through `MachineUSBAttachments` — the same store and attach
    /// path as Settings › USB (§10). Greyed out with the entitlement reason on unsigned builds.
    private var usbMenu: some View {
        let passthrough = USBPassthrough.availability
        let monitor = USBAccessoryMonitor.shared
        let store = MachineUSBAttachments.shared
        let held = store.devices(on: session)
        // A captured device may drop out of the host's list; keep its Detach reachable.
        let missing = held.filter { entry in !monitor.devices.contains { $0.id == entry.accessoryID } }
        return Menu {
            if let error = store.error(for: session) {
                Text(error)
                Divider()
            }
            if monitor.devices.isEmpty && missing.isEmpty {
                Text(monitor.lastError ?? "No Devices")
            }
            ForEach(monitor.devices) { device in
                if let entry = store.attachment(device.id, on: session) {
                    Button("Detach \(device.name)", systemImage: "eject") {
                        Task { await store.detach(entry, from: session) }
                    }
                    .disabled(store.isBusy(device.id, on: session))
                } else {
                    Button("Attach \(device.name)", systemImage: "cable.connector") {
                        Task { await store.attach(device, to: session) }
                    }
                    .disabled(!mediaChange.isAllowed || store.isBusy(device.id, on: session))
                }
            }
            ForEach(missing) { entry in
                Button("Detach \(entry.name)", systemImage: "eject") {
                    Task { await store.detach(entry, from: session) }
                }
                .disabled(store.isBusy(entry.accessoryID, on: session))
            }
            if let openSettings {
                Divider()
                Button("USB Settings…", systemImage: "gearshape") {
                    openSettings(session.id, section: .usb)
                }
            }
        } label: {
            Label("USB", systemImage: "cable.connector")
        }
        .disabled(!passthrough.isAllowed)
        .help(passthrough.reason ?? "USB")
        // Idempotent, and a no-op on an unentitled build.
        .onAppear { monitor.start() }
    }

    private var statusText: String {
        switch session.state {
        case .stopped: return "Stopped"
        case .suspended: return "Suspended"
        case .starting: return "Starting"
        case .running:
            if let failure = session.networkFailure { return "Running · \(failure)" }
            if let ip = session.ipAddress { return "Running · \(ip)" }
            return "Running"
        case .paused: return "Paused"
        case .stopping: return "Shutting Down"
        case .saving: return "Saving"
        case .restoring: return "Resuming"
        case .installing: return "Installing"
        }
    }
}

/// A Linux VM's serial console: the engine's own log view over the session's store (§10).
private struct MachineConsoleSheet: View {
    let store: EngineLogStore
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            EngineLogsView(store: store)
            Divider()
            HStack {
                Spacer()
                Button("Done") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
            .padding(10)
        }
        .frame(minWidth: 640, idealWidth: 760, minHeight: 360, idealHeight: 480)
    }
}

/// A centred Liquid Glass card for the screen's overlays.
private struct OverlayCard<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        VStack(spacing: 14) { content }
            .padding(24)
            .glassEffect(.regular, in: .rect(cornerRadius: 20))
    }
}

/// A one-line glass strip under the toolbar: a message and its one action.
private struct BannerView<Action: View>: View {
    let text: String
    let systemImage: String
    @ViewBuilder let action: Action

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: systemImage)
            Text(text).lineLimit(2)
            action
        }
        .font(.callout)
        .padding(.horizontal, 14).padding(.vertical, 8)
        .glassEffect(.regular, in: .capsule)
        .padding(.top, 10)
    }
}
