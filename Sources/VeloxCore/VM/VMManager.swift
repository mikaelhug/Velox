import Foundation
@preconcurrency import AccessoryAccess
@preconcurrency import Virtualization

/// Owns one `VZVirtualMachine` and the serial dispatch queue it runs on — the Docker engine's
/// VM and, since the Virtual Machines feature, every user VM too (one `VMManager` per VM,
/// told apart by `label`; CLAUDE.md §10: extended, never forked).
///
/// Every Virtualization.framework call — construction, `start`, `stop`, device
/// access, and delegate callbacks — must happen on this single queue. Routing
/// everything through `queue` is the simplest way to honor that contract.
///
/// All mutable state is confined to `queue`, so the type is safe to share across
/// concurrency domains (the GUI holds it from the main actor); `@unchecked
/// Sendable` documents that the queue — not the compiler — enforces the
/// invariant. Completion handlers are `@Sendable` because they hop from `queue`
/// back to whatever called in. The type is deliberately nonisolated: a closure formed in a
/// `@MainActor` context and run on the VM queue traps at runtime (S7), so every queue-side
/// closure is formed here, in a nonisolated method.
public final class VMManager: NSObject, VZVirtualMachineDelegate, VZUSBController.Delegate,
                              @unchecked Sendable {
    /// Names the VM in logs and in the queue label (`dev.velox.vm` for the engine,
    /// `dev.velox.vm.<id>` for a user VM).
    public let label: String
    /// The VM's own serial queue. Exposed so a caller can build Sendable-only work that must
    /// run beside the VM (an actor executor, a dispatch source) — never to touch VZ objects
    /// it did not get from this manager.
    public let queue: DispatchSerialQueue
    private var vm: VZVirtualMachine?
    private var stopHandler: (@Sendable (Error?) -> Void)?
    /// Hears a passthrough device the host lost (unplugged). On `queue`.
    private var usbDisconnectHandler: (@Sendable (UUID) -> Void)?
    /// Hears the current machine losing a network attachment. On `queue`.
    private var networkDisconnectHandler: (@Sendable (String) -> Void)?
    /// Stop completions that arrived while the VM wasn't yet stoppable (a stop racing
    /// the boot window). Honored the moment `machine.start` completes — never dropped,
    /// so a stop during `.starting` can't leave a running VM with no plumbing. On `queue`.
    private var pendingStops: [@Sendable () -> Void] = []
    /// A host `vm.stop` is in flight; a second retry must not issue another. On `queue`.
    private var stopInFlight = false
    /// Failed `vm.stop` attempts on the current machine (`stopOutcome`). On `queue`.
    private var stopFailures = 0
    /// KVO on the current machine's `state`, and who hears it. On `queue`.
    private var stateHandler: (@Sendable (VZVirtualMachine.State) -> Void)?
    private var stateObservation: NSKeyValueObservation?
    /// The installer in flight and its progress observation; kept alive until it completes.
    private var installer: VZMacOSInstaller?
    private var installObservation: NSKeyValueObservation?
    /// Bumped each time a machine is adopted. An async VZ completion captures this value
    /// (Sendable) instead of the non-Sendable `VZVirtualMachine`, and acts only while it is
    /// still the current machine (`isCurrentMachine`). A counter, not `ObjectIdentifier`: a
    /// cleared machine can be freed and a new one allocated at the same address. On `queue`.
    private var machineGeneration: UInt64 = 0
    /// The `machineGeneration` the in-flight `installer` was made for. On `queue`.
    private var installerGeneration: UInt64 = 0

    public init(label: String) {
        self.label = label
        self.queue = DispatchSerialQueue(label: label)
        super.init()
    }

    /// The engine's manager — unchanged queue label.
    public override convenience init() { self.init(label: Self.engineLabel) }
    public static let engineLabel = "dev.velox.vm"

    /// Called when the guest stops (cleanly or with an error). Invoked on the VM queue.
    public func onStop(_ handler: @escaping @Sendable (Error?) -> Void) {
        queue.async { self.stopHandler = handler }
    }

    /// A USB passthrough device left the guest on its own (unplugged from the Mac, or the host
    /// took it back): its `attachUSB(accessory:)` id. VZ has already detached it. Invoked on the
    /// VM queue, from `VZUSBController.Delegate`.
    public func onUSBDisconnect(_ handler: @escaping @Sendable (UUID) -> Void) {
        queue.async { self.usbDisconnectHandler = handler }
    }

    /// A network device of the current machine lost its attachment while the guest runs
    /// (VZ's `attachmentWasDisconnectedWithError` — where a bad vmnet configuration surfaces,
    /// not in `start`, S9). Carries the error's description. Invoked on the VM queue.
    public func onNetworkDisconnected(_ handler: @escaping @Sendable (String) -> Void) {
        queue.async { self.networkDisconnectHandler = handler }
    }

    /// Every state transition of the current (and every later) machine, from KVO on
    /// `VZVirtualMachine.state`. Invoked on the VM queue, in order; hop to main yourself
    /// (`DispatchQueue.main.async` keeps FIFO, a `Task` per event does not). The current state
    /// is delivered at once if a machine exists.
    public func onStateChange(_ handler: @escaping @Sendable (VZVirtualMachine.State) -> Void) {
        queue.async {
            self.stateHandler = handler
            if let vm = self.vm { handler(vm.state) }
        }
    }

    public func start(configuration: VZVirtualMachineConfiguration,
                      completion: @escaping @Sendable (Result<Void, Error>) -> Void) {
        start(configuration: configuration, options: nil, completion: completion)
    }

    /// Boot a fresh machine. `options` carries what only a start can say — macOS Recovery
    /// (`VZMacOSVirtualMachineStartOptions.startUpFromMacOSRecovery`) or one-time guest
    /// provisioning; `nil` is an ordinary boot (the engine's path).
    public func start(configuration: VZVirtualMachineConfiguration,
                      options: VZVirtualMachineStartOptions?,
                      completion: @escaping @Sendable (Result<Void, Error>) -> Void) {
        // The configuration and options are only ever touched on the VM queue (where the
        // machine is created and runs) and the caller hands them off without reusing them —
        // safe to carry into the queue.
        nonisolated(unsafe) let configuration = configuration
        nonisolated(unsafe) let options = options
        // Strong for this one queue hop; the machine's start completion below is stored by VZ
        // and stays weak.
        queue.async { [self] in
            guard let machine = self.makeMachine(configuration, completion: completion) else { return }
            let generation = self.machineGeneration
            let finish: @Sendable (Error?) -> Void = { [weak self] error in
                guard let self else { completion(error.map { .failure($0) } ?? .success(())); return }
                if let error {
                    // A late failure for a machine a Force Stop already cleared must not
                    // orphan a newer machine (`isCurrent`).
                    guard self.isCurrentMachine(generation) else {
                        completion(.failure(error)); return
                    }
                    // Boot failed: VZ does not deliver the delegate stop callbacks for a
                    // machine that never ran, so clear the handle here — otherwise the next
                    // start() is refused by the `vm == nil` guard and the engine is dead
                    // until relaunch. Any queued stop is trivially satisfied (nothing runs).
                    self.vm = nil
                    completion(.failure(error))
                    self.drainPendingStops()
                } else {
                    completion(.success(()))
                    // A stop that raced the boot window couldn't run while the VM was
                    // still `.starting`; now that it's up (and stoppable) honor it, so we
                    // never leave a running-but-unwired VM behind (the stop's caller bumped
                    // the start generation, so `performStart` bails without plumbing it).
                    if !self.pendingStops.isEmpty { self.attemptStop() }
                }
            }
            if let options {
                machine.start(options: options, completionHandler: finish)
            } else {
                machine.start { result in
                    if case .failure(let error) = result { finish(error) } else { finish(nil) }
                }
            }
        }
    }

    /// Create and adopt the machine for `configuration`, refusing if one already exists.
    /// Calls `completion` with the failure itself when it refuses. On `queue`.
    private func makeMachine<T>(_ configuration: VZVirtualMachineConfiguration,
                                completion: @Sendable (Result<T, Error>) -> Void) -> VZVirtualMachine? {
        // Defense-in-depth against a double-start orphaning a live VM onto the same
        // data disk (the EngineController state machine + the process-wide InstanceLock
        // are the primary guards; this makes VMManager itself refuse).
        guard vm == nil else {
            Log.error("VMManager(\(label)).start called while a VM is already running — refusing")
            completion(.failure(label == Self.engineLabel ? VeloxError.engineAlreadyRunning
                                                          : VeloxError.machine("Already running")))
            return nil
        }
        let machine = VZVirtualMachine(configuration: configuration, queue: queue)
        machine.delegate = self
        // Weak and per controller: re-armed on every machine (start, restore, install).
        for controller in machine.usbControllers { controller.delegate = self }
        vm = machine
        machineGeneration &+= 1
        stopInFlight = false // a fresh machine; any old stop belonged to the one before
        stopFailures = 0
        stateObservation = machine.observe(\.state, options: [.initial, .new]) { [weak self] machine, _ in
            // KVO fires on the VM queue (S1/S7), where `stateHandler` lives.
            guard let self else { return }
            let state = machine.state
            self.stateHandler?(state)
            // A stop parked while the machine was transitional (.starting, .pausing,
            // .resuming, .saving, .restoring) is retried the moment it settles — whatever
            // operation got it there, so no new operation can forget to. Hopped, not inline:
            // never call `vm.stop` from inside a KVO notification of the same machine.
            if Self.stopRetryable(state) {
                self.queue.async { if !self.pendingStops.isEmpty { self.attemptStop() } }
            }
        }
        return machine
    }

    // MARK: - Pause, resume, saved state

    /// Freeze the guest's vCPUs (≤ 10 ms). The VM stays allocated; `resume` continues it.
    public func pause(completion: @escaping @Sendable (Result<Void, Error>) -> Void) {
        queue.async {
            guard let vm = self.vm else { completion(.failure(VeloxError.vmNotRunning)); return }
            guard vm.canPause else { completion(.failure(Self.refused("pause", vm))); return }
            vm.pause { result in
                completion(result)
                if !self.pendingStops.isEmpty { self.attemptStop() } // a stop that raced the pause
            }
        }
    }

    public func resume(completion: @escaping @Sendable (Result<Void, Error>) -> Void) {
        queue.async {
            guard let vm = self.vm else { completion(.failure(VeloxError.vmNotRunning)); return }
            guard vm.canResume else { completion(.failure(Self.refused("resume", vm))); return }
            vm.resume { result in
                completion(result)
                if !self.pendingStops.isEmpty { self.attemptStop() } // a stop that raced the resume
            }
        }
    }

    /// Write the guest's full state to `url`. A running guest is paused first; the machine is
    /// left **paused** either way, so the caller decides next: stop it (Suspend) or resume it
    /// (live checkpoint). The file is as big as the RAM the guest touched (S2).
    public func save(to url: URL, completion: @escaping @Sendable (Result<Void, Error>) -> Void) {
        queue.async {
            guard let vm = self.vm else { completion(.failure(VeloxError.vmNotRunning)); return }
            // Runs on the VM queue only (here, or from pause's completion, which VZ delivers
            // there) — a plain local function, not a Sendable closure.
            func write() {
                vm.saveMachineStateTo(url: url) { error in
                    completion(error.map { .failure($0) } ?? .success(()))
                    if !self.pendingStops.isEmpty { self.attemptStop() } // Force Stop mid-save
                }
            }
            switch vm.state {
            case .paused: write()
            case .running:
                vm.pause { result in
                    if case .failure(let error) = result {
                        completion(.failure(error))
                        if !self.pendingStops.isEmpty { self.attemptStop() }
                    } else { write() }
                }
            default: completion(.failure(Self.refused("save", vm)))
            }
        }
    }

    /// Build a machine from `configuration` and restore the state saved at `url` into it,
    /// leaving it **paused** — `resume` runs it. The configuration must match the one that
    /// saved, device for device (any difference is VZErrorDomain 12, S2). On failure the
    /// machine is dropped, so a cold `start` can follow with the same configuration.
    public func restore(configuration: VZVirtualMachineConfiguration, from url: URL,
                        completion: @escaping @Sendable (Result<Void, Error>) -> Void) {
        nonisolated(unsafe) let configuration = configuration
        queue.async { [self] in
            guard let machine = self.makeMachine(configuration, completion: completion) else { return }
            let generation = self.machineGeneration
            machine.restoreMachineStateFrom(url: url) { [weak self] error in
                if let error {
                    // A restore can run ~35 s, so a Force Stop during Resuming is likely: its
                    // completion clears A and drains, and a later start may run B. A's late
                    // failure must not orphan B (`isCurrent`).
                    guard let self, self.isCurrentMachine(generation) else {
                        completion(.failure(error)); return
                    }
                    self.vm = nil
                    completion(.failure(error))
                    self.drainPendingStops()
                } else {
                    completion(.success(()))
                    if let self, !self.pendingStops.isEmpty { self.attemptStop() }
                }
            }
        }
    }

    // MARK: - Stopping (user VMs; the engine uses `stopGracefully`)

    /// Ask the guest OS to shut down (the power-button press). Returns once the request is
    /// delivered — the guest may ignore it (S1: both live Linux guests did), so callers pair it
    /// with a deadline and `forceStop`. The stop itself arrives via `onStop`/`onStateChange`.
    public func requestStop(completion: @escaping @Sendable (Result<Void, Error>) -> Void) {
        queue.async {
            guard let vm = self.vm else { completion(.failure(VeloxError.vmNotRunning)); return }
            guard vm.canRequestStop else { completion(.failure(Self.refused("shut down", vm))); return }
            do { try vm.requestStop(); completion(.success(())) } catch { completion(.failure(error)) }
        }
    }

    /// Pull the plug. The same deferred-never-dropped path as the engine's hard stop: a stop
    /// racing the boot window is honored as soon as the machine becomes stoppable.
    /// `completion` runs on the VM queue once the machine is gone.
    public func forceStop(completion: @escaping @Sendable () -> Void) {
        hardStop(completion)
    }

    /// `forceStop` for a caller already **on the VM queue** (a VZ completion this manager
    /// delivered there): the stop is issued before control returns to the queue, so no
    /// operation queued meanwhile — a resume above all — can run first. Suspend needs exactly
    /// that: once its state is published the guest must never run again (the saved-state
    /// invariant), and `forceStop`'s hop would let a queued `resume` slip in between.
    public func forceStopOnQueue(completion: @escaping @Sendable () -> Void) {
        dispatchPrecondition(condition: .onQueue(queue))
        pendingStops.append(completion)
        attemptStop()
    }

    // MARK: - macOS install

    /// Install the macOS restore image at `ipsw` into a fresh machine built from
    /// `configuration` (whose disk and auxiliary storage it writes). The installer runs on the
    /// VM queue (it must — S7, ~6 min from a cached IPSW). `progress` gets `fractionCompleted`
    /// in [0, 1] on the VM queue; hop to main yourself. The machine is dropped afterwards, so
    /// an ordinary `start` boots the installed system.
    public func install(configuration: VZVirtualMachineConfiguration, restoreImageAt ipsw: URL,
                        progress: @escaping @Sendable (Double) -> Void,
                        completion: @escaping @Sendable (Result<Void, Error>) -> Void) {
        nonisolated(unsafe) let configuration = configuration
        queue.async { [self] in
            guard let machine = self.makeMachine(configuration, completion: completion) else { return }
            let generation = self.machineGeneration
            let installer = VZMacOSInstaller(virtualMachine: machine, restoringFromImageAt: ipsw)
            self.installer = installer
            self.installerGeneration = generation
            self.installObservation = installer.progress.observe(\.fractionCompleted,
                                                                 options: [.initial, .new]) { p, _ in
                progress(p.fractionCompleted)
            }
            installer.install { [weak self] result in
                guard let self else { completion(result); return }
                if self.installer != nil, self.installerGeneration == generation {
                    self.installObservation = nil
                    self.installer = nil
                }
                // Only the machine this install was made for. A Force Stop can finish first
                // (`attemptStop` clears `vm` and drains), and a later start may already run
                // machine B: a late completion for A must not orphan B (same rule as
                // `attemptStop`'s identity guard).
                guard self.isCurrentMachine(generation), let vm = self.vm else {
                    completion(result); return
                }
                // The installer normally leaves the machine stopped; a later start builds a
                // fresh one. But a failed or cancelled install can end with it still up: then
                // it is stopped here and its waiters stay parked until it is down — never
                // drained as stopped while the disk is open (the `stopOutcome` rule, §11).
                guard Self.installLeftMachineDown(vm.state) else {
                    Log.warn("macOS install ended with the VM still \(vm.state.rawValue) (\(self.label)) "
                             + "— stopping it")
                    completion(result)
                    self.attemptStop()
                    return
                }
                self.vm = nil
                completion(result)
                self.drainPendingStops()
            }
        }
    }

    /// Cancel an install in flight; its completion then reports the cancellation.
    public func cancelInstall() {
        queue.async { self.installer?.progress.cancel() }
    }

    // MARK: - USB media (hot-plug)

    /// Hot-plug a disk image as USB mass storage (an ISO, a thumb-drive image) and return the
    /// device's id for `detachUSB`. Read-only media uses the page-cached read-only attachment,
    /// writable media the durable raw `.fsync` one (§7) — the shared `VMConfiguration`
    /// helpers, never a second copy. Hot-plugged media is not part of saved state (S2): the
    /// caller records it and re-attaches after a restore.
    public func attachUSB(diskImage url: URL, readOnly: Bool,
                          completion: @escaping @Sendable (Result<UUID, Error>) -> Void) {
        attachUSB(completion: completion) {
            let attachment = readOnly ? try VMConfiguration.readOnlyImageAttachment(url: url)
                                      : try VMConfiguration.durableDiskAttachment(url: url)
            return VZUSBMassStorageDevice(
                configuration: VZUSBMassStorageDeviceConfiguration(attachment: attachment))
        }
    }

    /// Capture a host USB device (`USBAccessoryMonitor.accessory(for:)`) into the guest and
    /// return its id for `detachUSB`. The Mac loses the device while it is attached. Signed
    /// builds only: `USBPassthrough.makeDevice(for:)` refuses an unentitled one, and its
    /// failures carry `USBPassthrough.message(for:)` text. Not part of saved state (S2): a
    /// restore comes back without it. `onUSBDisconnect` reports an unplug.
    public func attachUSB(accessory: AAUSBAccessory,
                          completion: @escaping @Sendable (Result<UUID, Error>) -> Void) {
        attachUSB(completion: { result in
            // VZ / AccessoryAccess errors get the short text; Velox's own pass through.
            completion(result.mapError { $0 is VeloxError ? $0 : VeloxError.machine(USBPassthrough.message(for: $0)) })
        }) {
            try USBPassthrough.makeDevice(for: accessory)
        }
    }

    /// The one USB hot-plug body (§10): pick the controller, build the device on the VM queue,
    /// attach it, report its id.
    private func attachUSB(completion: @escaping @Sendable (Result<UUID, Error>) -> Void,
                           device make: @escaping @Sendable () throws -> any VZUSBDevice) {
        queue.async {
            guard let vm = self.vm else { completion(.failure(VeloxError.vmNotRunning)); return }
            guard let controller = vm.usbControllers.first else {
                completion(.failure(VeloxError.machine("No USB controller"))); return
            }
            let device: any VZUSBDevice
            do { device = try make() } catch { completion(.failure(error)); return }
            let id = device.uuid
            controller.attach(device: device) { error in
                completion(error.map { .failure($0) } ?? .success(id))
            }
        }
    }

    /// Unplug the USB device `attachUSB` returned. Unknown ids succeed (already gone).
    public func detachUSB(_ id: UUID, completion: @escaping @Sendable (Result<Void, Error>) -> Void) {
        queue.async {
            guard let vm = self.vm else { completion(.failure(VeloxError.vmNotRunning)); return }
            for controller in vm.usbControllers {
                if let device = controller.usbDevices.first(where: { $0.uuid == id }) {
                    controller.detach(device: device) { error in
                        completion(error.map { .failure($0) } ?? .success(()))
                    }
                    return
                }
            }
            completion(.success(()))
        }
    }

    // MARK: - Screen

    /// The opaque binding a `VZVirtualMachineView` takes (`view.adaptor = …`), made on the VM
    /// queue. `nil` while no machine exists. One adaptor stays valid for the machine's life:
    /// keep it and reuse it on window reopen (S1); a new `start` needs a new one.
    @MainActor public func makeViewAdaptor() async -> VZVirtualMachineViewAdaptor? {
        await withCheckedContinuation { continuation in
            viewAdaptor { continuation.resume(returning: $0) }
        }
    }

    /// The queue-side half of `makeViewAdaptor`, formed nonisolated (see the type comment).
    private nonisolated func viewAdaptor(_ completion: @escaping @Sendable (VZVirtualMachineViewAdaptor?) -> Void) {
        queue.async { completion(self.vm.map { VZVirtualMachineViewAdaptor(virtualMachine: $0) }) }
    }

    private static func refused(_ action: String, _ vm: VZVirtualMachine) -> VeloxError {
        .machine("Can't \(action) while \(stateName(vm.state))")
    }

    /// Short lowercase name for a state, for messages and logs.
    public static func stateName(_ state: VZVirtualMachine.State) -> String {
        switch state {
        case .stopped: "stopped"
        case .running: "running"
        case .paused: "paused"
        case .error: "in error"
        case .starting: "starting"
        case .pausing: "pausing"
        case .resuming: "resuming"
        case .stopping: "stopping"
        case .saving: "saving"
        case .restoring: "restoring"
        @unknown default: "busy"
        }
    }

    // MARK: - Engine guest channels

    /// Open a VSOCK connection to `port` in the guest and hand back a
    /// duplicated file descriptor the caller owns (and must close). Dup'ing
    /// decouples the fd's lifetime from the `VZVirtioSocketConnection`, so
    /// there is never a double-close. Runs the connect on the VM queue.
    public func connectToGuestPort(_ port: UInt32,
                                   completion: @escaping @Sendable (Result<Int32, Error>) -> Void) {
        queue.async {
            guard let vm = self.vm else {
                completion(.failure(VeloxError.vmNotRunning)); return
            }
            guard let device = vm.socketDevices.first as? VZVirtioSocketDevice else {
                completion(.failure(VeloxError.noSocketDevice)); return
            }
            device.connect(toPort: port) { result in
                switch result {
                case .success(let connection):
                    let fd = dup(connection.fileDescriptor)
                    if fd < 0 {
                        completion(.failure(VeloxError.socketSetupFailed("dup(vsock)", errno)))
                    } else {
                        completion(.success(fd))
                    }
                case .failure(let error):
                    completion(.failure(error))
                }
            }
        }
    }

    /// Push the host's current wall-clock to the guest so it can correct drift.
    /// Apple VZ gives the guest no RTC, so after the Mac sleeps the guest clock
    /// lags by the sleep duration — enough to fail registry TLS. The host calls
    /// this at start and on wake; the guest re-sets its clock if the drift is
    /// large. Best-effort and fire-and-forget.
    public func syncClock() {
        let epoch = Int(Date().timeIntervalSince1970)
        connectToGuestPort(VsockPort.clock) { result in
            guard case .success(let fd) = result else { return }
            DispatchQueue.global().async {
                _ = Array("\(epoch)\n".utf8).withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
                close(fd)
            }
        }
    }

    /// Adjust the guest's effective memory ceiling at runtime via the virtio
    /// memory balloon. Setting `bytes` below the configured `memorySize` inflates
    /// the balloon, so the guest returns that many pages to the host (host RSS
    /// drops); setting it back to the full size deflates it and returns the RAM.
    /// Resource Saver uses this to shrink Velox's footprint while idle. No-op if
    /// the VM isn't running or has no traditional balloon device. Runs on the VM
    /// queue, as all Virtualization.framework access must.
    public func setMemoryTarget(_ bytes: UInt64) {
        queue.async {
            guard let balloon = self.vm?.memoryBalloonDevices.first
                    as? VZVirtioTraditionalMemoryBalloonDevice else { return }
            balloon.targetVirtualMachineMemorySize = bytes
        }
    }

    /// Flush the guest's filesystems (via the relay's control port) so the data
    /// disk is durable, then stop the VM. The guest has no ACPI shutdown path
    /// (vinit is a bare PID 1, not an init system), so we sync explicitly over
    /// the VSOCK control port and then power off. Engine-only.
    public func stopGracefully(completion: @escaping @Sendable () -> Void) {
        Log.info("flushing guest filesystems before stop…")
        connectToGuestPort(VsockPort.control) { result in
            switch result {
            case .success(let fd):
                // Read the "OK" off the VM queue would stall the VM, so block on
                // a background thread; the sync ack flows over VSOCK meanwhile.
                DispatchQueue.global().async {
                    // Bounded: an unresponsive guest must not hang the stop forever — that
                    // strands the engine mid-teardown with no way out (the GUI sits in
                    // `.stopping`, the CLI never exits). Generous, because a sync against a
                    // busy data disk legitimately takes a while; on timeout we stop anyway,
                    // which is the same guarantee a crash gives (ext4 journal recovery).
                    var timeout = timeval(tv_sec: 60, tv_usec: 0)
                    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout,
                               socklen_t(MemoryLayout<timeval>.size))
                    var buf = [UInt8](repeating: 0, count: 8)
                    if read(fd, &buf, buf.count) <= 0 {   // returns once sync() completes
                        Log.warn("guest flush did not ack in time; stopping anyway")
                    }
                    close(fd)
                    self.hardStop(completion)
                }
            case .failure(let error):
                Log.warn("flush failed (\(error.localizedDescription)); stopping anyway")
                self.hardStop(completion)
            }
        }
    }

    private func hardStop(_ completion: @escaping @Sendable () -> Void) {
        queue.async {
            self.pendingStops.append(completion)
            self.attemptStop()
        }
    }

    /// Stop the VM if it exists and is stoppable, firing every queued stop completion
    /// once it's confirmed stopped (or already gone). If the VM exists but isn't
    /// stoppable yet (transitional: booting, pausing, resuming, saving, restoring), leave
    /// the requests queued — the operation's completion and the state observer both
    /// re-invoke this once the state settles, so a stop is deferred, never dropped. On `queue`.
    private func attemptStop() {
        guard let vm = self.vm else { self.drainPendingStops(); return } // nothing to stop
        guard !stopInFlight else { return } // its completion drains every queued request
        guard vm.canStop else { return } // transitional: re-invoked when the state settles
        stopInFlight = true
        let generation = machineGeneration
        vm.stop { error in
            // Only the machine this stop was issued for. If the guest powered off meanwhile,
            // the delegate already cleared `vm` and drained every waiter; a later start may
            // have made machine B, reset `stopInFlight` and parked B's own stops. A late
            // completion for A must touch none of that: B is still running. (`stopInFlight`
            // may stay set while `vm == nil`; harmless — `attemptStop` drains before checking
            // it, and the next machine resets it.)
            guard Self.isCurrent(vm, of: self.vm) else { return }
            self.stopInFlight = false
            switch Self.stopOutcome(error: error, state: vm.state, failures: self.stopFailures) {
            case .stopped:
                self.vm = nil // host-initiated stop: clear the ref here
                self.drainPendingStops()
            case .retry(let delay):
                // The machine is still up: its waiters were promised a stopped VM, so they
                // stay parked — never drained as stopped while the disk is open (§11). A
                // failure leaves the state where it was, so no KVO edge would retry it: a
                // short, bounded re-attempt does (a correction with no event source, §8).
                self.stopFailures += 1
                Log.warn("VM stop failed (\(self.label), attempt \(self.stopFailures)): "
                         + "\(error?.localizedDescription ?? "unknown") — retrying")
                self.queue.asyncAfter(deadline: .now() + delay) {
                    guard self.isCurrentMachine(generation), !self.pendingStops.isEmpty else { return }
                    self.attemptStop()
                }
            case .parked:
                // Out of re-attempts: still parked, so the next settled state (the state
                // observer) or the guest's own stop (the delegate) finishes them.
                Log.error("VM stop failed (\(self.label)): \(error?.localizedDescription ?? "unknown") "
                          + "— waiting for the VM to stop")
            }
        }
    }

    /// What a finished `vm.stop` means for the parked stops.
    public enum StopOutcome: Equatable {
        /// The machine is down: clear it and drain every waiter.
        case stopped
        /// The stop failed with the machine still up: re-attempt after `delay` seconds.
        case retry(TimeInterval)
        /// Failed too often: leave the waiters for the state observer or the delegate.
        case parked
    }

    /// Re-attempts after a failed `vm.stop` before only the state observer retries.
    public static let stopRetryLimit = 3

    /// A stop that errored with the machine still up never counts as stopped. (VZ may report
    /// an error for a machine that is in fact down: its state says so.) Pure, pinned by the
    /// selftest.
    public static func stopOutcome(error: Error?, state: VZVirtualMachine.State,
                                   failures: Int) -> StopOutcome {
        if error == nil || state == .stopped { return .stopped }
        guard failures < stopRetryLimit else { return .parked }
        return .retry(Double(1 << failures))   // 1, 2, 4 s
    }

    /// Whether a finished macOS install left its machine down, so it may be cleared and its
    /// parked stops drained. Any other state is a live machine (disk open): stop it first.
    /// Pure, the `stopOutcome` rule for the installer's completion.
    public static func installLeftMachineDown(_ state: VZVirtualMachine.State) -> Bool {
        state == .stopped || state == .error
    }

    /// A run shorter than this that printed nothing reads as a firmware refusal.
    public static let secureBootBlockWindow: TimeInterval = 5

    /// Whether a Linux run that just ended looks like Secure Boot refused its loader: Secure
    /// Boot on, over within `secureBootBlockWindow` of starting, and not one byte written to
    /// the console past where this run began (an unsigned loader is rejected before it can
    /// print). Unknown start time or console size: no claim. Pure, pinned by the selftest.
    public static func secureBootLikelyBlocked(linux: Bool, secureBoot: Bool,
                                               ranFor: TimeInterval?, consoleOffset: Int64?,
                                               consoleSize: Int64?) -> Bool {
        guard linux, secureBoot, let ranFor, let consoleOffset, let consoleSize else { return false }
        return ranFor >= 0 && ranFor < secureBootBlockWindow && consoleSize <= consoleOffset
    }

    /// States in which a parked stop is worth retrying: every settled state. Transitional
    /// states can't stop, and each one ends in a settled state, which retries (pinned by the
    /// selftest so a new transitional state can't strand a Force Stop).
    public static func stopRetryable(_ state: VZVirtualMachine.State) -> Bool {
        switch state {
        case .running, .paused, .stopped, .error: return true
        case .starting, .pausing, .resuming, .stopping, .saving, .restoring: return false
        @unknown default: return true
        }
    }

    /// Whether a callback for `machine` may act on the manager's state: only the current
    /// machine's may. Every path that clears `vm` (boot/restore failure, a stop completion,
    /// the install, both delegate stops) asks this first, so a late callback for machine A
    /// can never orphan a newer machine B — B would stay running with its disk open while
    /// later stops drain as "already stopped" and the session releases its lock (§11).
    public static func isCurrent(_ machine: AnyObject, of current: AnyObject?) -> Bool {
        machine === current
    }

    /// Whether the machine adopted as `generation` is still the live one (not cleared by a
    /// stop, not replaced by a later start). The Sendable form of `isCurrent`. On `queue`.
    private func isCurrentMachine(_ generation: UInt64) -> Bool {
        vm != nil && generation == machineGeneration
    }

    /// Fire and clear every queued stop completion (the VM is confirmed stopped/gone).
    private func drainPendingStops() {
        let pending = self.pendingStops
        self.pendingStops.removeAll()
        for completion in pending { completion() }
    }

    // MARK: - VZUSBController.Delegate

    public func usbController(_ usbController: VZUSBController,
                              usbPassthroughDeviceDidDisconnect device: VZUSBPassthroughDevice) {
        Log.info("USB device left the guest (\(label))")
        usbDisconnectHandler?(device.uuid)
    }

    // MARK: - VZVirtualMachineDelegate

    public func guestDidStop(_ virtualMachine: VZVirtualMachine) {
        // A machine already replaced: its stop is not the current machine's (`isCurrent`).
        guard Self.isCurrent(virtualMachine, of: vm) else {
            Log.info("stale guest stop ignored (\(label))"); return
        }
        Log.info("guest stopped (\(label))")
        stopHandler?(nil)
        vm = nil // guest-initiated stop: allow a later start() to boot a fresh VM
        drainPendingStops() // a queued host stop is satisfied — the VM is down
    }

    public func virtualMachine(_ virtualMachine: VZVirtualMachine, networkDevice: VZNetworkDevice,
                               attachmentWasDisconnectedWithError error: Error) {
        // Only the current machine's: a replaced one's late report is not this boot's network.
        guard Self.isCurrent(virtualMachine, of: vm) else {
            Log.info("stale network disconnect ignored (\(label)): \(error.localizedDescription)"); return
        }
        Log.error("network disconnected (\(label)): \(error.localizedDescription)")
        networkDisconnectHandler?(error.localizedDescription)
    }

    public func virtualMachine(_ virtualMachine: VZVirtualMachine, didStopWithError error: Error) {
        guard Self.isCurrent(virtualMachine, of: vm) else {
            Log.info("stale guest stop ignored (\(label)): \(error.localizedDescription)"); return
        }
        Log.error("guest stopped (\(label)): \(error.localizedDescription)")
        stopHandler?(error)
        vm = nil
        drainPendingStops()
    }
}
