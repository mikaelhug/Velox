# Spike S8: background mode mechanics

Date: 2026-11-28 · macOS 27.2 (Darwin 27.2.0) · Swift 6.4.2 (CLT toolchain, see Gotchas)
Code: `Spikes/BackgroundModeSpike/` (throwaway). `build.sh` unpacks the Alpine kernel and builds
`scratch/BackgroundModeSpike.app` (bundle id `dev.velox.spike.background`, ad-hoc signed with
`velox.entitlements`) plus a CLI, `scratch/SpikeTool`.

The app has a `WindowGroup(id: "main")`, a `MenuBarExtra(.window)` and an
`@NSApplicationDelegateAdaptor`. A 2 vCPU / 768 MiB Alpine 3.24.4 VM runs on a private
serial queue (`dev.velox.spike.vm`): direct kernel boot of the ISO's kernel and initramfs,
`ip=dhcp`, NAT, and a virtio console written to a file. `SpikeTool` does three jobs. It sends
quit Apple Events with or without a `kAEQuitReason`. It posts debug commands as distributed
notifications (status, arm the `.terminateLater` test, open a window, really quit). It also
lists CGWindows by pid. Every log line records the thread, the dispatch queue label and the
current run-loop mode.

## Verdicts

| # | Question | Verdict |
|---|----------|---------|
| 1 | Ordinary quit → close windows, `.accessory`, `.terminateCancel`; app, VM and menu bar survive | **go** |
| 2 | Reopen / opening a window → back to `.regular` | **go** (one activation gotcha) |
| 3 | Tell logout/restart/shutdown apart from ⌘Q via `kAEQuitReason` | **go** for synthetic events (attr and param forms); loginwindow's real form is Manual check 4 |
| 4 | `.terminateLater`: private-queue VM callbacks fire, run-loop reply works, main queue doesn't | **go**, with a more precise rule than the plan states |
| 5 | MenuBarExtra in `.accessory`; `openWindow` from it | **partial**: works programmatically, the click itself is a manual check |

## Evidence

### Boot (baseline)
```
$ open scratch/BackgroundModeSpike.app ; sleep 30
[0.006] [bg-thread q=dev.velox.spike.vm] VM starting, mac=96:76:dc:59:16:30
[0.080] [bg-thread q=dev.velox.spike.vm] VM KVO state -> running
console.log: udhcpc: lease of 192.168.64.5 obtained from 192.168.64.1 ... localhost login:
/var/db/dhcpd_leases: ip_address=192.168.64.5  hw_address=1,96:76:dc:59:16:30
$ lsappinfo info -only ApplicationType -app dev.velox.spike.background  →  type="Foreground"
$ ping -c 2 192.168.64.5  →  2 packets transmitted, 2 packets received
```

### 1. Ordinary quit goes to the background
```
$ osascript -e 'tell application id "dev.velox.spike.background" to quit'
52:56: execution error: BackgroundModeSpike got an error: User canceled. (-128)   (rc=1)
[39.248] quit: AE class=aevt id=quit senderPID=95387 reasonAttr=nil reasonParam=nil
[39.249] BACKGROUND: closing 1 window(s): ["AppKitWindow"]
[39.267] BACKGROUND: setActivationPolicy(.accessory) returned true, now policy=accessory; VM=running
[39.280] applicationShouldTerminateAfterLastWindowClosed -> false
$ pgrep -fl BackgroundModeSpike.app  →  94876 …/BackgroundModeSpike          (still alive)
$ lsappinfo … ApplicationType          →  type="UIElement"                  (no Dock icon)
$ ping -c 2 192.168.64.5               →  2 received, 0.0% packet loss      (VM alive)
STATUS policy=accessory active=false windows=[NSStatusBarWindow(visible=true …'Item-0'), NSStatusBarWindow(visible=true), NSStatusBarWindow(visible=true)] vm=running
```
It takes 19 ms from the Apple Event to `.accessory`. App RSS is 87.4 MB as `.regular` with a
window open and 87.4 MB as `.accessory` (`ps -o rss`: 87424 vs 87360 KB). Background mode
saves no memory in the app process itself. The VM's memory lives in its XPC process.

### 2. Reopen
```
$ open -b dev.velox.spike.background         (LaunchServices reopen)
[52.080] applicationShouldHandleReopen hasVisibleWindows=false policy=regular   ← already regular!
[52.103] MainView onAppear #2 policy=regular                                     (23 ms)
STATUS policy=regular active=true … AppKitWindow(visible=true main=true)
lsappinfo → type="Foreground"

$ osascript -e 'tell application id "dev.velox.spike.background" to reopen'
[63.074] applicationShouldHandleReopen hasVisibleWindows=false policy=accessory
[63.094] MainView onAppear #3 policy=regular
STATUS policy=regular active=false …                                             ← not frontmost
lsappinfo → type="Foreground"
```
If `applicationShouldHandleReopen` returns `true`, SwiftUI's `WindowGroup` creates the window
itself. No `openWindow` call is needed on this path.

### 3. Quit reasons
`SpikeTool quit <code> attr` builds `aevt/quit` with `setAttribute(enumCode, forKeyword: kAEQuitReason)`:
```
[89.002] NSWorkspace.willPowerOffNotification RECEIVED
[89.003] quit: AE class=aevt id=quit reasonAttr=type=enum value=logo  → reason=logOut
[90.044] NSWorkspace.willPowerOffNotification RECEIVED
[90.045] quit: AE … reasonAttr=type=enum value=rlgo                    → reallyLogOut
[91.091] willPowerOff … [91.096] reasonAttr=rrst                       → showRestart
[92.143] willPowerOff … [92.144] reasonAttr=rsdn                       → showShutdown
[93.182] willPowerOff … [93.182] reasonAttr=rest                       → restart
[94.223] willPowerOff … [94.224] reasonAttr=shut                       → shutDown
[95.279] quit: AE … reasonAttr=nil reasonParam=type=enum enum=logo     (sent as PARAM: no willPowerOff)
[96.329] quit: AE … reasonAttr=nil reasonParam=nil                     → ordinary → background
```
Round 2 re-run of the parameter form (fresh build, `./scratch/SpikeTool quit logo param`, then
`quit rlgo param`, then `quit logo attr`), `grep "quit:\|applicationShouldTerminate\|willPowerOff" scratch/spike.log`:
```
[0.786] quit: AE … reasonAttr=nil reasonParam=type=enum enum=logo
[0.786] applicationShouldTerminate reason=logOut …        (classifier fell back to the param)
[1.825] quit: AE … reasonAttr=nil reasonParam=type=enum enum=rlgo
[1.826] applicationShouldTerminate reason=reallyLogOut …
[2.859] NSWorkspace.willPowerOffNotification RECEIVED     (attr form only)
[2.861] quit: AE … reasonAttr=type=enum value=logo enum=logo reasonParam=nil
[2.861] applicationShouldTerminate reason=logOut …
```
**The SDK headers disagree on the form.** `AERegistry.h:602` (macOS 27.2 SDK) calls
`kAEQuitReason` a *parameter*: "in a kAEQuitApplication event, this parameter if present is the
reason the quit is being sent". `AppleEvents.h:67` calls it a *property* of `kAEQuitApplication`.
The spike measured both forms only with **synthetic** events from `SpikeTool`. Which form the
real loginwindow sends is **unverified** (Manual check 4).
- The reason is `'why?'` (`kAEQuitReason`) on `NSAppleEventManager.shared().currentAppleEvent`,
  an `enum` descriptor (`enumCodeValue`). Read it inside `applicationShouldTerminate`, **attribute
  first, then parameter** (the spike's `readQuitReason` does `attr ?? param`). Both forms
  classified correctly above.
- **AppKit posts `NSWorkspace.willPowerOffNotification` by itself** when an `aevt/quit` with a
  `'why?'` attribute arrives, for all six codes. It is posted to the app's own workspace center
  about 1 ms before `applicationShouldTerminate`. The notification and the attribute are
  therefore the same signal, and the order is willPowerOff first, then shouldTerminate.
  With synthetic events, AppKit did **not** post `willPowerOff` for the parameter form (it is
  not a reliable signal for that form). The parameter is still on `currentAppleEvent`, so the
  fallback read catches it.
- A quit from the menu or `NSApp.terminate` has `currentAppleEvent == nil`. A Dock or
  AppleScript quit is `aevt/quit` with no reason.
- Any local process can send these events without a TCC prompt. None appeared for
  `aevt/quit`. The reason can be spoofed, which is harmless: the worst case is that Velox
  settles VMs instead of staying in the background.
- Docs: `willPowerOffNotification` is "posted when the user has requested a logout or that the
  machine be powered off". No real logout, restart or shutdown was performed (see Manual checks).

### 4. `.terminateLater` and queues
In each run the VM was paused, then resumed (dry run: reply `false`) or stopped (real run)
2 s later on the VM queue. The reply went through
`RunLoop.main.perform(inModes: [.common, .default, .modalPanel])`. Probes were scheduled at
the moment `.terminateLater` was returned.

| `NSApp.terminate` / quit came from | `RunLoop.main.perform` | `DispatchQueue.main.async` | `Task @MainActor` | `asyncAfter(0.5)` | VM pause/stop completions | run-loop reply |
|---|---|---|---|---|---|---|
| A. Apple Event (`osascript quit`) | +0.000 s | +0.000 s | +0.000 s | +0.515 s | fired (+0.001 / +2.129 s) | delivered |
| B. inside a main-queue drain (`OperationQueue.main` observer) | +0.000 s | **held until after reply (+2.118 s)** | **held (+2.119 s)** | **held (+2.119 s)** | fired | delivered |
| C. CFRunLoop block (`RunLoop.main.perform`) | +0.000 s | +0.000 s | +0.000 s | +0.515 s | fired | delivered |

```
B: [123.503] LATER(dry): returning .terminateLater
   [123.503] [mode=NSModalPanelRunLoopMode] PROBE RunLoop.main.perform ran +0.000s
   [123.504] [q=dev.velox.spike.vm] LATER: pause completion success() +0.001s state=paused
   [125.620] [q=dev.velox.spike.vm] LATER: resume completion success() +2.117s
   [125.620] [mode=NSModalPanelRunLoopMode] LATER: NSApp.reply(toApplicationShouldTerminate: false) after 2.118s
   [125.621] [mode=kCFRunLoopDefaultMode] PROBE DispatchQueue.main.async ran +2.118s     ← only after reply
   [125.621] PROBE Task @MainActor ran +2.119s
Real quit (main-queue path, run0): pause +0.001s, stop completion err=nil +2.202s,
   [10.501] [mode=NSModalPanelRunLoopMode] NSApp.reply(true) → [10.502] applicationWillTerminate
Real quit (AE path, final): stop completion err=nil +2.188s → reply(true) → applicationWillTerminate;
   osascript rc=0 (the AE reply waits for the deferred terminate); ping 192.168.64.5 → 100% loss.
```
VZ timings on this guest: `pause()` completes in about 1 ms. A hard `stop()` takes about 70 ms
(KVO `stopping` at 10.431 → `stopped` at 10.501).

Conclusion: the nested loop AppKit spins for `.terminateLater` runs in `NSModalPanelRunLoopMode`.
It **does** drain the main queue unless the terminate started inside a main-queue drain
(`DispatchQueue.main`, `OperationQueue.main`, a `Task` on the main actor). In that case
libdispatch won't re-enter, so every main-queue block, including a VM's completion handlers
when that VM was built with `queue: .main`, is held until the reply. That is a deadlock:
the reply would wait for a stop that can't complete, until the watchdog fires. Velox's own
quit triggers include `Task`-driven paths (the updater, menu-bar actions), so "VMs never on
the main queue" plus "reply via the run loop" is the right rule. Neither half is optional. The
main-queue VM case is inferred from the probe rows above: it was not run with a second VM.

### 5. MenuBarExtra in `.accessory`
- Three `NSStatusBarWindow`s stay `visible=true` after `.accessory` (STATUS line in 1). AppKit
  doesn't remove the status item. Seeing the icon on screen is a manual check (CGWindowList
  reports these at layer 0 / offscreen for this pid, so it is no use as evidence on macOS 27).
- The MenuBarExtra **label** view is instantiated at launch (`[0.000] MenuLabel onAppear`), before
  `didFinishLaunching`, so its `@Environment(\.openWindow)` can be captured with no click:
```
[73.931] BACKGROUND: setActivationPolicy(.accessory) …
[74.965] openWindow via MenuBarExtra label: policy before=accessory
[74.980] MainView onAppear #4 policy=regular                    (15 ms)
lsappinfo → type="Foreground"
[78.085] openWindow via closed window's captured action: policy before=accessory
[78.107] MainView onAppear #5 policy=regular                    (a stale action from a closed window still works)
```
- The `.window` **content** view is lazy: `contentCaptured=false` until the panel is clicked.
  Clicking it needs Accessibility/UI scripting, which stays manual.

## Measured numbers
| Metric | Value |
|---|---|
| Quit AE → `.accessory` done | 19 ms |
| Reopen AE → window `onAppear` | 20–23 ms |
| `openWindow` (in `.accessory`) → window `onAppear` | 15–22 ms |
| App RSS `.regular` vs `.accessory` | 87.4 MB vs 87.4 MB |
| VZ `pause()` completion (Linux, 768 MiB) | ~1 ms |
| VZ `stop()` completion | ~70 ms |
| Alpine 3.24 boot to DHCP lease (direct kernel boot) | < 1 s guest time (`[0.468] Obtaining IP via DHCP (eth0): ok`) |

## Gotchas
1. **`.terminateCancel` returns error -128 "User canceled" to the Apple Event sender.** Scripts
   such as `osascript … to quit`, and any updater that quits Velox via AppleScript or
   `NSRunningApplication.terminate()` and waits for exit, will see a failure or wait forever.
   The updater path must be an "update" quit reason (plan already has it). External quitters
   need the menu-bar "Quit Velox" or a documented escape.
2. **`open -b` / LaunchServices promotes the app to `.regular` before `applicationShouldHandleReopen`
   runs** (logged `policy=regular` on entry), while the AppleScript `reopen` event arrives still
   `.accessory`. Set `.regular` in the reopen handler anyway, because it is idempotent.
3. **`NSApp.activate()` does not bring the app forward when the request comes from another
   process** (AppleScript reopen left `active=false`). This is cooperative activation. Dock,
   Finder and Spotlight launches go through LaunchServices and do activate. Don't treat
   `isActive` as proof the reopen worked.
4. In `.accessory` there is no Dock icon, so there are only three ways back: the menu-bar
   item, launching the app again (Finder/Spotlight → `open` → reopen), or a `velox://` link.
5. `willPowerOffNotification` fires about 1 ms **before** `applicationShouldTerminate` for the same
   quit. Code that sets a "system quit" flag from the notification will have it in time, but
   reading the AE attribute directly in `applicationShouldTerminate` is simpler and has no
   ordering dependency. A second terminate during an in-flight settle has no
   `currentAppleEvent` reason unless it is itself a logout. Keep the first reason that was seen.
6. `currentAppleEvent` is nil for `NSApp.terminate` (menu Quit, ⌘Q from the app menu goes
   through `terminate:` too). "No AE" is not the same as "explicit". The menu-bar Quit
   button must set its own explicit flag.
7. While `.terminateLater` is pending, `RunLoop.current.currentMode` is `NSModalPanelRunLoopMode`.
   A watchdog `Timer` must be added to `.modalPanel` too, as Velox already does.
8. Distributed notifications to an inactive app are suspended by AppKit. Debug channels must
   post with `deliverImmediately: true`.
9. Toolchain: no Xcode is installed on this Mac (`xcode-select -p` →
   `/Library/Developer/CommandLineTools`; `mdfind` finds no Xcode), so `Scripts/toolchain.sh`
   refuses ("can't compile SwiftUI's @State against macOS SDK 27.2"). The spike avoids `@State`
   and builds with the CLT Swift 6.4.2 / SDK 27.2. The real app build needs Xcode installed.
10. Alpine's arm64 `vmlinuz-virt` is an EFI-zboot PE (`MZ…zimg…gzip`). VZLinuxBootLoader needs
    the raw Image, which `build.sh` unpacks from the zimg header. This matters for S-units and
    tests that want a quick headless Linux guest with a console and a DHCP lease.

## Plan changes
1. **Process model paragraph**: replace "the `.terminateLater` nested run loop doesn't drain
   main-queue blocks" with: "the `.terminateLater` nested loop (`NSModalPanelRunLoopMode`) does
   not drain main-queue blocks **when terminate was called from inside a main-queue drain**
   (`Task`/`DispatchQueue.main`, e.g. the updater or a menu action). VMs therefore live on
   private queues, and every quit reply, watchdog and post-settle step goes through
   `RunLoop.main.perform`/run-loop `Timer`s in `[.common, .default, .modalPanel]`. Never use
   `DispatchQueue.main`/`Task { @MainActor }` inside `shutdownForTerminate`."
2. **`VeloxApp.swift` quit reasons**: change "`willPowerOff` → system" to "system = the
   `kAEQuitReason` (`'why?'`) of `NSAppleEventManager.shared().currentAppleEvent` read in
   `applicationShouldTerminate`, **attribute first, falling back to the parameter**
   (`attributeDescriptor(forKeyword:) ?? paramDescriptor(forKeyword:)`; the SDK headers call it a
   parameter in `AERegistry.h` and a property in `AppleEvents.h`, and loginwindow's real form is
   unverified), any of `logo/rlgo/rrst/rsdn/rest/shut`. Also treat a `willPowerOff` received
   for this quit as system (AppKit posted it about 1 ms earlier for the attribute form only). `currentAppleEvent == nil` ⇒ in-app `terminate:` (explicit if the menu-bar
   Quit set its flag, otherwise ordinary). `aevt/quit` with no reason ⇒ ordinary (Dock/AppleScript)."
3. **`QuitPlan.decide`**: add the rule "the first reason seen wins for an in-flight settle;
   a later system reason only upgrades ordinary → system (never downgrades)."
4. **`AppPresence.swift`**: on reopen and on every `openWindow` entry point, call
   `setActivationPolicy(.regular)` before `openWindow` and `NSApp.activate()` after it. Return
   `true` from `applicationShouldHandleReopen` and let `WindowGroup` create the window. Capture
   `openWindow` from the **MenuBarExtra label** view (instantiated at launch) so non-SwiftUI code
   such as reopen and `velox://` links can open the dashboard while no window exists.
5. **Background-mode UX**: an ordinary quit that goes to the background makes the sending
   script fail with -128. Add a one-time short notice ("Velox keeps running in the menu bar")
   and make sure `velox`-side tooling and the updater never rely on AppleScript quit
   succeeding. They use the update quit reason or the explicit path.
6. **Phase 0 toolchain**: add "install Xcode 27 on the dev Mac". `toolchain.sh` currently blocks
   every host build here.
7. **Verification**: make the reason classifier a pure function ((attr code?, param code?) →
   reason, attribute wins when both are present) and add it to the `QuitPlan` truth table in `velox-selftest`.

## Manual checks
1. **Status item visible in `.accessory`**: `./build.sh && open scratch/BackgroundModeSpike.app`,
   then `osascript -e 'tell application id "dev.velox.spike.background" to quit'`. Expected:
   the Dock icon disappears and the shipping-box icon stays in the menu bar.
2. **Click the MenuBarExtra in `.accessory`**: click the shipping-box icon. Expected: the panel
   opens, and `scratch/spike.log` shows `MenuContent onAppear policy=accessory`. Click "Open
   Window". Expected: the window appears, the Dock icon returns and the log shows
   `MainView onAppear … policy=regular`.
3. **Dock-menu Quit and ⌘Q** while the window is focused. Expected: the same `BACKGROUND:` log
   lines (⌘Q shows `currentAppleEvent = nil`, Dock Quit shows `aevt/quit` with no reason).
4. **Real logout**: with the spike in the background, choose Apple menu → Log Out and confirm. In
   the next session, check `scratch/spike.log` for `willPowerOffNotification RECEIVED`, then
   the `quit: AE …` line. Record three things: (a) the code loginwindow sends (expected `rlgo`
   or `logo`); (b) whether it arrived as `reasonAttr=` or `reasonParam=` (the other one is
   `nil`); (c) whether a `willPowerOffNotification RECEIVED` line came before it. (b) and (c)
   settle the attribute-vs-parameter question in Plan change 2.
   Note that the spike **cancels** system quits, so the logout will be aborted with "BackgroundModeSpike
   interrupted logging out". That proves the reason is seen. Then use the menu-bar "Really Quit".
   Repeat for Restart and Shut Down only if the cancel dialog is acceptable.
5. **Real quit from the menu bar**: click the icon, then "Really Quit". Expected: the log shows
   `LATER(real)`, pause and stop completions, `NSApp.reply(... true)` and `applicationWillTerminate`,
   and the process exits.

## Cleanup
The spike app was really quit (`applicationWillTerminate` logged, `pgrep` empty, the VM's IP stopped
answering ping). `scratch/` and `.build/` were deleted, and `pgrep -fl "SpikeTool|BackgroundModeSpike|osascript"`
shows no leftover processes.

Round 2: the app was rebuilt only for the parameter-form re-run (no `.terminateLater` test, VM
booted and ran). It was quit through the debug command path, `./scratch/SpikeTool cmd really-quit`
(a distributed notification, not a menu-bar click): the log ended with the windows' `willClose`
lines, `pgrep -fl "SpikeTool|BackgroundModeSpike"` then returned nothing (rc=1), and
`scratch/` and `.build/` were deleted again (`ls Spikes/BackgroundModeSpike` →
`Package.swift Sources build.sh`). Clicking the menu-bar "Really Quit" is still Manual check 5.
