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
    /// Still up after a start or install that failed and couldn't power it off
    /// (`MachineSession.runUnresponsive`): no boot to show, so Force Stop, never "Starting…".
    case unresponsive
    /// The bundle is gone (unplugged drive, deleted outside Velox).
    case missing
    /// Another process holds `run.lock`.
    case elsewhere

    /// Progress labels come from the one status mapping (`MachineStatus.vm`).
    @MainActor
    static func resolve(_ session: MachineSession, hasScreen: Bool, screenFailed: Bool = false) -> Self {
        if !session.bundleExists { return .missing }
        let label = MachineStatus.vm(session).text
        if let activity = session.activity {
            // A live checkpoint holds the guest paused for its save; a revert replaces it. Its
            // commit runs with the guest resumed: a capsule over the live screen.
            switch activity {
            case .reverting: return .progress(label, blocking: true)
            case .checkpointing: return .progress(label, blocking: session.isLive)
            case .committing: return .progress(label, blocking: false)
            }
        }
        if session.runUnresponsive { return .unresponsive }
        switch session.state {
        case .stopped, .suspended:
            if session.lockedElsewhere { return .elsewhere }
            if session.snapshotBusy { return .progress(label, blocking: false) }
            if let job = MachineFileJobs.shared.label(session.id) { return .progress(job, blocking: false) }
            return session.state == .suspended ? .suspended : .stopped
        case .installing: return .installing(session.installPhase)
        case .starting, .stopping: return .progress(label, blocking: !hasScreen)
        case .restoring, .saving: return .progress(label, blocking: true)
        case .paused: return .paused
        case .running:
            guard hasScreen else { return screenFailed ? .noScreen : .progress("Starting…", blocking: true) }
            return session.shutdownRequested ? .progress(label, blocking: false) : .none
        }
    }
}

/// One VM's window (`WindowGroup(id: WindowID.machine, for: MachineWindowTarget.self)`).
/// Closing it never stops the VM: the session keeps the adaptor and the next window rebinds it.
struct MachineWindowHost: View {
    let target: MachineWindowTarget
    @Environment(MachineController.self) private var machines
    @Environment(\.dismiss) private var dismiss
    @State private var confirmRemove = false

    var body: some View {
        Group {
            if let session = machines.session(target.machineID) {
                // Identity is the session object, not its id: a VM removed and added back
                // (same id, new session) gets a fresh screen, adaptor and dialogs.
                MachineWindowContent(session: session)
                    .id(ObjectIdentifier(session))
            } else if let listing = machines.listing(target.machineID) {
                // Listed, but its config can't be read: say why, and the ways out.
                let status = MachineStatus.vm(listing, nil)
                ContentUnavailableView {
                    Label(status.text, systemImage: "questionmark.square.dashed")
                } description: {
                    if let reason = status.help { Text(reason) }
                } actions: {
                    Button("Check Again") { Task { await machines.reload(refreshingFacts: true) } }
                    Button("Remove from List…") { confirmRemove = true }
                }
                .removeFromListConfirmation($confirmRemove, name: listing.displayName) {
                    await machines.removeFromList(listing.id)
                    dismiss()
                }
            } else if machines.hasLoaded {
                ContentUnavailableView("Not Found", systemImage: "questionmark.square.dashed")
            } else {
                ProgressView()
            }
        }
        .frame(minWidth: 640, minHeight: 400)
        .task { await machines.loadIfNeeded() }
        .onAppear { AppPresence.windowAppeared() }
    }
}

private struct MachineWindowContent: View {
    let session: MachineSession
    @Environment(\.openMachineSettings) private var openSettings
    @Environment(\.dismiss) private var dismiss
    @State private var screen: MachineScreen
    @State private var adaptor: VZVirtualMachineViewAdaptor?
    @State private var adaptorGeneration = 0
    /// The boot `adaptor` belongs to.
    @State private var boundBoot: Date?
    /// The last fetch for a running VM came back empty.
    @State private var screenFailed = false
    @State private var screenAttempt = 0
    @State private var thumbnail: NSImage?
    @State private var powerPrompt: MachinePowerPrompt?
    @State private var confirmCancelInstall = false
    @State private var confirmRemove = false
    @State private var pickingMedia = false
    /// An insert or eject in flight, for the capsule and to hold the Media menu.
    @State private var mediaOp: MediaOp?
    /// The boot medium waiting on its eject confirmation.
    @State private var confirmEject: HeldMedia?
    @State private var confirmDetach: MachineUSBAttachments.Attached?
    @State private var checkpointsFor: MachineSession?
    @State private var showingConsole = false
    /// "⌘-Tab goes to the VM." for a few seconds after the screen takes the keys.
    @State private var showingKeysHint = false

    init(session: MachineSession) {
        self.session = session
        let fallback = session.bundle.thumbnailURL
        _screen = State(initialValue: MachineScreen(machineID: session.id) { [weak session] in
            session?.bundle.thumbnailURL ?? fallback
        })
    }

    enum MediaOp {
        case inserting, ejecting
        var label: String { self == .inserting ? "Inserting…" : "Ejecting…" }
    }

    private var caps: MachineCapabilities { session.capabilities }
    private var thumbnails: MachineThumbnailer { .shared }
    private var usb: MachineUSBAttachments { .shared }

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

    /// What the stopped overlay's thumbnail follows: a state change (a revert swaps the PNG)
    /// or a newly saved frame.
    private struct ThumbnailKey: Equatable {
        let state: MachineRunState
        let revision: Int
    }

    private var overlay: MachineScreenOverlay {
        .resolve(session, hasScreen: adaptor != nil, screenFailed: screenFailed)
    }

    /// The live screen has the keyboard: nothing covers it but a small capsule. A paused VM,
    /// a blocking save or any card gets neither the keys nor ⌘-Tab.
    private var screenTakesInput: Bool {
        switch overlay {
        case .none: return true
        case .progress(_, let blocking): return !blocking
        default: return false
        }
    }

    var body: some View {
        ZStack {
            Color.black
            if let adaptor {
                MachineDisplayView(adaptor: adaptor, generation: adaptorGeneration,
                                   capturesSystemKeys: session.spec.capturesSystemKeys && screenTakesInput,
                                   interactive: screenTakesInput,
                                   autoResize: session.spec.display.autoResize,
                                   screen: screen, onFocus: systemKeysFocused)
                    .opacity(dimsScreen ? 0.35 : 1)
            }
            overlayView
        }
        .safeAreaInset(edge: .top, spacing: 0) { banner }
        .overlay(alignment: .bottom) { if overlay == .none { liveCapsule } }
        .ignoresSafeArea(edges: .bottom)
        .navigationTitle(session.name)
        .navigationSubtitle(subtitle)
        .toolbar { toolbar }
        .windowToolbarFullScreenVisibility(.onHover)
        .focusedSceneValue(\.focusedMachine, FocusedMachine(
            session: session,
            confirm: { powerPrompt = $0 },
            showCheckpoints: { checkpointsFor = session },
            openSettings: openSettings))
        .machinePowerConfirmations($powerPrompt)
        .confirmationDialog("Cancel install?", isPresented: $confirmCancelInstall, titleVisibility: .visible) {
            Button("Cancel Install", role: .destructive) { session.cancelInstall() }
            Button("Keep Installing", role: .cancel) {}
        } message: {
            Text(caps.forceStop.confirm ?? "")
        }
        .confirmationDialog("Eject installer?", isPresented: Binding(
            get: { confirmEject != nil }, set: { if !$0 { confirmEject = nil } }),
                            titleVisibility: .visible, presenting: confirmEject) { item in
            Button("Eject", role: .destructive) { eject(item) }
        } message: { _ in
            Text("Also removed from later boots.")
        }
        // A confirmation belongs to the boot it was asked in: never confirm it against the next.
        .onChange(of: session.startedAt) { confirmEject = nil }
        .usbDetachConfirmation($confirmDetach, from: session)
        .checkpointsSheet($checkpointsFor)
        .sheet(isPresented: $showingConsole) { MachineConsoleSheet(store: session.console) }
        .fileImporter(isPresented: $pickingMedia, allowedContentTypes: [.isoImage, .diskImage]) { result in
            if case .success(let url) = result { insert(url) }
        }
        // Errors stay until dismissed; a notice clears itself.
        .task(id: session.notice) {
            guard session.notice != nil else { return }
            try? await Task.sleep(for: .seconds(4))
            if !Task.isCancelled, session.error == nil { session.clearMessages() }
        }
        // One adaptor per boot: fetched when a boot starts, again once it runs if that
        // came back empty, and on Retry; dropped when the boot ends.
        .task(id: screenKey) { await fetchScreen() }
        .task(id: ThumbnailKey(state: session.state, revision: thumbnails.revision(session.id))) {
            await loadThumbnail()
        }
        .task(id: showingKeysHint) {
            guard showingKeysHint else { return }
            try? await Task.sleep(for: .seconds(3))
            if !Task.isCancelled { showingKeysHint = false }
        }
        // The host's device list is watched only while there is a guest to attach to.
        .retaining(USBAccessoryMonitor.shared.gate,
                   while: session.isLive && USBPassthrough.availability.isAllowed)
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

    /// The last saved frame, for the overlays of a VM that is off. Read off main (a bundle on a
    /// slow volume); a live VM keeps whatever was shown.
    private func loadThumbnail() async {
        guard !session.isLive else { return }
        let url = session.bundle.thumbnailURL
        let data = await Task.detached(priority: .utility) { try? Data(contentsOf: url) }.value
        guard !Task.isCancelled, !session.isLive else { return }
        thumbnail = data.flatMap(NSImage.init(data:))
    }

    /// The screen took the keyboard: with system keys captured, say where ⌘-Tab goes, once
    /// per boot.
    private func systemKeysFocused() {
        guard session.spec.capturesSystemKeys, let boot = session.startedAt,
              session.systemKeysHintBoot != boot else { return }
        session.systemKeysHintBoot = boot
        showingKeysHint = true
    }

    // MARK: - Overlays

    @ViewBuilder private var overlayView: some View {
        switch overlay {
        case .none:
            EmptyView()
        case .stopped, .suspended:
            ZStack {
                thumbnailBackdrop
                OverlayCard {
                    offLabel.font(.title3.weight(.semibold))
                    offActions
                        .controlSize(.large)
                }
            }
        case .progress(let label, let blocking):
            if blocking {
                ZStack {
                    if adaptor == nil { thumbnailBackdrop }
                    OverlayCard {
                        ProgressView()
                        Text(label).font(.headline)
                    }
                }
            } else {
                ZStack(alignment: .bottom) {
                    if adaptor == nil { thumbnailBackdrop }
                    ScreenNote(text: label, spinner: true)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
            }
        case .installing(let phase):
            OverlayCard {
                Label("Installing macOS", systemImage: "arrow.down.circle")
                    .font(.title3.weight(.semibold))
                installProgress(phase)
                    .frame(width: 260)
                HStack(spacing: 4) {
                    Text(MachineStatus.install(phase))
                    if case .downloading = phase, let detail = session.downloadDetail {
                        Text("·")
                        Text(detail).monospacedDigit()
                    }
                    if let started = session.installStarted {
                        Text("·")
                        Text(started, style: .timer).monospacedDigit()
                    }
                }
                .font(.callout).foregroundStyle(.secondary)
                Button("Cancel", role: .cancel) {
                    // Past the download, a cancel throws the half-written install away: ask.
                    if session.installerStarted { confirmCancelInstall = true } else { session.cancelInstall() }
                }
                .buttonStyle(.glass)
            }
        case .paused:
            OverlayCard {
                Label("Paused", systemImage: "pause.fill").font(.title3.weight(.semibold))
                Button("Resume", systemImage: "play.fill") { Task { await session.resume() } }
                    .buttonStyle(.glassProminent)
                    .controlSize(.large)
                    .disabled(!caps.resume.isAllowed)
                    .help(caps.resume.reason ?? "Resume")
            }
        case .noScreen:
            OverlayCard {
                Label("No Display", systemImage: "display.trianglebadge.exclamationmark")
                    .font(.title3.weight(.semibold))
                Button("Retry", systemImage: "arrow.clockwise") { screenAttempt &+= 1 }
                    .buttonStyle(.glassProminent)
                    .controlSize(.large)
            }
        case .unresponsive:
            OverlayCard {
                Label("Not Responding", systemImage: "exclamationmark.triangle")
                    .font(.title3.weight(.semibold))
                Button("Force Stop…", systemImage: "stop.fill") { powerPrompt = .forceStop(session) }
                    .buttonStyle(.glassProminent)
                    .controlSize(.large)
                    .disabled(!caps.forceStop.isAllowed)
                    .help(caps.forceStop.reason ?? "Force Stop")
            }
        case .missing:
            ContentUnavailableView {
                Label("Not Found", systemImage: "externaldrive.badge.questionmark")
            } description: {
                Text("VM files are missing.")
            } actions: {
                Button("Check Again", action: checkAgain)
                if caps.removeFromList.isAllowed, session.controller != nil {
                    Button("Remove from List…") { confirmRemove = true }
                }
            }
            .removeFromListConfirmation($confirmRemove, name: session.name) {
                await session.controller?.removeFromList(session.id)
                dismiss()
            }
        case .elsewhere:
            ContentUnavailableView {
                Label("In Use", systemImage: "lock")
            } description: {
                Text("Open in another app.")
            } actions: {
                Button("Check Again", action: checkAgain)
            }
        }
    }

    /// Re-read through the controller, so the table's row and this window agree; a session
    /// with no controller refreshes only itself.
    private func checkAgain() {
        if let controller = session.controller {
            Task { await controller.reload(refreshingFacts: true) }
        } else {
            session.refreshBundleFacts()
        }
    }

    /// The off card's title: the table's status words, or what the VM still lacks.
    private var offLabel: Label<Text, Image> {
        if caps.needsInstall { return Label("Not Installed", systemImage: "arrow.down.circle") }
        let suspended = overlay == .suspended
        return Label(MachineStatus.off(suspended: suspended).text,
                     systemImage: suspended ? "moon.zzz" : "power")
    }

    /// The stopped/suspended card's buttons.
    @ViewBuilder private var offActions: some View {
        HStack {
            if caps.needsInstall {
                Button("Install macOS", systemImage: "arrow.down.circle") {
                    installMacOS(false)
                }
                .buttonStyle(.glassProminent)
                .disabled(!caps.install.isAllowed)
                .help(caps.install.reason ?? "Install the latest macOS")
                Button("Choose IPSW…") { installMacOS(true) }
                    .buttonStyle(.glass)
                    .disabled(!caps.install.isAllowed)
                    .help(caps.install.reason ?? "Choose IPSW")
            } else {
                let title = overlay == .suspended ? "Resume" : "Start"
                Button(title, systemImage: "play.fill") { Task { await session.start() } }
                    .buttonStyle(.glassProminent)
                    .disabled(!caps.start.isAllowed)
                    .help(caps.start.reason ?? title)
                if session.guest == .macOS {
                    Button("Recovery") { session.startRecovery(ask: { powerPrompt = $0 }) }
                        .buttonStyle(.glass)
                        .disabled(!caps.start.isAllowed)
                        .help(caps.start.reason ?? "Start in Recovery")
                }
                // The way out of a saved state that won't restore: a confirmed cold boot.
                if overlay == .suspended, session.resumeFailed {
                    Button("Start Fresh") { powerPrompt = .startFresh(session) }
                        .buttonStyle(.glass)
                        .disabled(!caps.start.isAllowed)
                        .help(caps.start.reason ?? "Discard the saved state and boot")
                }
            }
        }
    }

    @ViewBuilder private var thumbnailBackdrop: some View {
        if let thumbnail {
            Image(nsImage: thumbnail).resizable().scaledToFit()
                .opacity(0.45).blur(radius: 2)
        }
    }

    @ViewBuilder private func installProgress(_ phase: MachineSession.InstallPhase?) -> some View {
        switch phase {
        case .downloading(let p?), .installing(let p): ProgressView(value: p)
        default: ProgressView().progressViewStyle(.linear)
        }
    }

    /// Small notes over the live screen: a media or USB hot-plug in flight, the system-keys hint.
    @ViewBuilder private var liveCapsule: some View {
        if let mediaOp {
            ScreenNote(text: mediaOp.label, spinner: true)
        } else if usb.isBusy(on: session) {
            ScreenNote(text: usbDetaching ? "Detaching USB…" : "Attaching USB…", spinner: true)
        } else if showingKeysHint, session.spec.capturesSystemKeys {
            ScreenNote(text: "⌘-Tab goes to the VM.", spinner: false)
        }
    }

    /// Every device in flight is one the VM holds: the hot-plug is a detach.
    private var usbDetaching: Bool {
        let held = Set(usb.devices(on: session).map(\.accessoryID))
        return usb.busy[session.id].map { !$0.isEmpty && $0.isSubset(of: held) } ?? false
    }

    // MARK: - Banner (overdue shutdown, errors, notices)

    @ViewBuilder private var banner: some View {
        if session.shutdownOverdue {
            BannerView(text: "Not responding.", systemImage: "exclamationmark.triangle", tint: .orange) {
                Button("Force Stop") { powerPrompt = .forceStop(session) }
            }
        } else if let message = bannerMessage {
            BannerView(text: message.text,
                       systemImage: message.isError ? "exclamationmark.triangle" : "info.circle",
                       tint: message.isError ? .orange : nil) {
                if let fix = message.fix, let openSettings {
                    Button(fix.title) { openSettings(session.id, section: fix.section) }
                }
                if let dismiss = message.dismiss { DismissButton(action: dismiss) }
            }
        }
    }

    private struct BannerMessage {
        let text: String
        var isError = true
        /// Nil for a state the next boot clears.
        var dismiss: (() -> Void)?
        /// The settings that may fix it; `section` nil keeps the window's last category.
        var fix: (title: String, section: MachineSettingsCategory?)?
    }

    /// Errors before the notice; Dismiss clears the one shown.
    private var bannerMessage: BannerMessage? {
        if let error = session.error {
            return BannerMessage(text: error, dismiss: { session.clearMessages() },
                                 fix: session.state == .stopped ? ("Settings…", nil) : nil)
        }
        if let error = usb.error(for: session) {
            return BannerMessage(text: error, dismiss: { usb.clearError(for: session) })
        }
        if let failure = session.networkFailure, session.isLive {
            return BannerMessage(text: failure, fix: ("Network Settings…", .network))
        }
        if session.secureBootBlocked {
            return BannerMessage(text: "Secure Boot may have blocked boot.", fix: ("Settings…", .advanced))
        }
        if let notice = session.notice {
            return BannerMessage(text: notice, isError: false, dismiss: { session.clearMessages() })
        }
        return nil
    }

    // MARK: - Toolbar

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        ToolbarItemGroup(placement: .primaryAction) {
            powerMenu
            if session.state == .paused {
                Button("Resume", systemImage: "play.fill") { Task { await session.resume() } }
                    .disabled(!caps.resume.isAllowed)
                    .help(caps.resume.reason ?? "Resume")
            } else {
                // The thumbnail is taken on the `.paused` transition (any source).
                Button("Pause", systemImage: "pause.fill") { Task { await session.pause() } }
                    .disabled(!caps.pause.isAllowed)
                    .help(caps.pause.reason ?? "Pause")
            }
        }
        ToolbarSpacer(.fixed, placement: .primaryAction)
        ToolbarItemGroup(placement: .primaryAction) {
            mediaMenu
            if USBPassthrough.availability.isAllowed { usbMenu }
        }
        ToolbarSpacer(.fixed, placement: .primaryAction)
        ToolbarItemGroup(placement: .primaryAction) {
            checkpointMenu
            if let openSettings {
                // The Virtual Machine menu's Settings… holds ⌥⌘, for this window.
                Button("Settings", systemImage: "gearshape") { openSettings(session.id) }
                    .help("Settings (⌥⌘,)")
            }
        }
        // The serial console (`ConsoleTail`): Linux guests only.
        if session.guest == .linux {
            ToolbarItem(placement: .secondaryAction) {
                Button("Console", systemImage: "terminal") { showingConsole = true }
                    .help("Console")
            }
        }
    }

    private var powerMenu: some View {
        Menu {
            if caps.needsInstall {
                Menu("Install macOS", systemImage: "arrow.down.circle") {
                    MachineInstallItems(capability: caps.install, install: installMacOS)
                }
            }
            MachinePowerItems(session: session, ask: { powerPrompt = $0 })
        } label: {
            Label("Power", systemImage: "power")
        } primaryAction: {
            session.powerPrimaryAction()
        }
        .help(session.powerPrimaryHelp)
    }

    /// The retry after a failed or cancelled install, through the controller's one path.
    private func installMacOS(_ chooseFile: Bool) {
        session.controller?.installMacOS(session.id, chooseFile: chooseFile)
    }

    private var checkpointMenu: some View {
        Menu {
            Button { Task { await session.takeCheckpoint(announce: true) } } label: {
                Label {
                    Text("Take Checkpoint")
                    if caps.checkpointKind == .diskOnly { Text("Disks only") }
                } icon: {
                    Image(systemName: "camera")
                }
            }
            .disabled(!caps.checkpoint.isAllowed)
            Button("Checkpoints…", systemImage: CheckpointsView.symbol) { checkpointsFor = session }
                .disabled(!caps.editSettings.isAllowed)
        } label: {
            Label("Checkpoints", systemImage: CheckpointsView.symbol)
        } primaryAction: {
            if caps.editSettings.isAllowed { checkpointsFor = session }
        }
        .help(caps.editSettings.reason ?? "Checkpoints")
    }

    private var mediaMenu: some View {
        let gate = caps.hotPlug
        return Menu {
            if session.isLive {
                Button("Insert…", systemImage: "opticaldisc") { pickingMedia = true }
                    .disabled(!gate.isAllowed || mediaOp != nil)
                if !session.media.isEmpty {
                    Divider()
                    ForEach(session.media) { item in
                        Button("Eject \(item.name)", systemImage: "eject") {
                            if item.isBoot { confirmEject = item } else { eject(item) }
                        }
                        .disabled(!gate.isAllowed || mediaOp != nil)
                    }
                }
            } else {
                // Off: a boot ISO is attached in Settings.
                Text(gate.reason ?? "Not running.")
            }
            if let openSettings {
                Divider()
                Button("Media Settings…", systemImage: "gearshape") {
                    openSettings(session.id, section: .media)
                }
            }
        } label: {
            Label("Media", systemImage: "opticaldisc")
        }
        .help(gate.reason ?? "Media")
    }

    private func insert(_ url: URL) {
        mediaOp = .inserting
        Task {
            await session.insertMedia(url)
            mediaOp = nil
        }
    }

    private func eject(_ item: HeldMedia) {
        mediaOp = .ejecting
        Task {
            await session.eject(item)
            mediaOp = nil
        }
    }

    /// USB passthrough hot-plug through `MachineUSBAttachments` — the same store, rows and
    /// attach path as Settings › USB (§10). Shown only on builds that can capture a device.
    private var usbMenu: some View {
        let monitor = USBAccessoryMonitor.shared
        let rows = usb.rows(on: session, host: monitor.devices)
        let gate = caps.hotPlug
        return Menu {
            if !session.isLive {
                Text(gate.reason ?? "Not running.")
            } else if rows.isEmpty {
                Text(monitor.lastError ?? "No devices.")
            }
            if session.isLive {
                ForEach(rows) { row in
                    if let entry = row.attachment {
                        Button("Detach \(row.name)…", systemImage: "eject") { confirmDetach = entry }
                        .disabled(usb.isBusy(row.id, on: session))
                    } else if let device = row.device {
                        Button("Attach \(row.name)", systemImage: "cable.connector") {
                            Task { await usb.attach(device, to: session) }
                        }
                        .disabled(!gate.isAllowed || usb.isBusy(row.id, on: session))
                    }
                }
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
        .help(gate.reason ?? "USB")
    }

    /// The status, plus the live IP (or the network failure) while plainly running.
    private var subtitle: String {
        let status = MachineStatus.vm(session).text
        guard session.state == .running, !session.shutdownRequested, session.activity == nil else {
            return status
        }
        if let failure = session.networkFailure { return "\(status) · \(failure)" }
        if let address = session.address, address.isLive { return "\(status) · \(address.ip)" }
        return status
    }
}

extension View {
    /// The table's Remove from List question, for the window's ways out; `remove` runs only
    /// once confirmed.
    fileprivate func removeFromListConfirmation(_ isPresented: Binding<Bool>, name: String,
                                                remove: @escaping @MainActor () async -> Void) -> some View {
        confirmationDialog("Remove “\(name)” from the list?", isPresented: isPresented,
                           titleVisibility: .visible) {
            Button("Remove") { Task { await remove() } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("The VM stays on disk.")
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

/// A small glass capsule at the bottom of the screen: a transition or a short note.
private struct ScreenNote: View {
    let text: String
    let spinner: Bool

    var body: some View {
        HStack(spacing: 6) {
            if spinner { ProgressView().controlSize(.small) }
            Text(text).font(.callout)
        }
        .padding(.horizontal, 12).padding(.vertical, 6)
        .glassEffect(.regular, in: .capsule)
        .padding(.bottom, 16)
    }
}

/// The banner's icon-only Dismiss.
private struct DismissButton: View {
    let action: () -> Void

    var body: some View {
        Button("Dismiss", systemImage: "xmark", action: action)
            .labelStyle(.iconOnly)
            .buttonStyle(.borderless)
    }
}
