export const meta = {
  name: 'velox-vm-scenario-bughunt',
  description: 'Runtime bug hunt over the VM feature: scenario walkthroughs (event-by-event, OS timing, object lifetimes), adversarial verification of each finding, disjoint-group fixes, build/test, second hunt pass',
  phases: [
    { title: 'Hunt', detail: 'one agent per user scenario' },
    { title: 'Verify', detail: '2 skeptics per finding; majority refute drops it' },
    { title: 'Fix', detail: 'disjoint file groups in parallel' },
    { title: 'Check', detail: 'build + selftest + regression review' },
  ],
}

const REPO = '/Users/mikael/Projects/Velox'
const CTX = `Repo ${REPO} (Velox; CLAUDE.md binding, esp. §8, §10, §11, §13, §14). The VM feature + DNS work are the commits after 06729e9 on main. Xcode 27 installed: ./Scripts/build.sh, swift run velox-selftest. Never git commit/stash/reset/checkout/push. Never touch ~/.velox/data.img, workspace disks, engine.lock, config.json, never stop the running Velox app, never boot VMs, never download anything.
Context: the user ran the real app and hit bugs that static reviews missed: (1) a crash — a KVO observer on an NSRunningApplication nobody retained, messaged by LaunchServices after free; (2) stopping+starting the engine showed the engine twice in the Virtual Machines table — its new VZ XPC process was discovered at launch before it opened its disk, classified .unknown, listed under Other Apps, never re-scanned (just fixed via engineDidStart → re-discover). Hunt for bugs of THIS kind: real runtime sequences, OS/framework timing, object lifetimes, observer registration/unregistration, state machines across transitions, stale caches, duplicate/missing rows, actions enabled in the wrong state, UI not updating, crashes.`

const SCENARIOS = [
  'Engine lifecycle as seen by the VM UI: Stop then Start from the menu bar, from the table row, from the sidebar status bar; nap (Resource Saver) then wake by docker CLI; workspace switch; engine start failure; engine run by `velox start` CLI while the app runs. Check engine row state/uptime/stats/actions, duplicate or missing rows, sampler process keys, DNS names.',
  'Linux VM: New VM sheet → create from ISO → first boot → install in guest → eject ISO → reboot → shut down → start again; plus cancel/failed creation, invalid ISO, disk full, name collisions.',
  'macOS VM: latest IPSW download (progress, cancel, resume after relaunch) → install → provisioning first boot → app relaunch mid-install and after install; 2-concurrent macOS VM limit.',
  'VM window: open by double-click/menu/menu bar/deep link; close and reopen while running; multiple VMs’ windows; full screen; window restoration on relaunch; window for a VM that was deleted/renamed; display adaptor reuse across reboots; keyboard capture; overlays per state.',
  'Suspend/resume and checkpoints: suspend running VM, resume, start-fresh; live checkpoint, offline checkpoint, revert (live and offline), delete checkpoint, checkpoints sheet while state changes; failure paths (state file from older OS, config mismatch).',
  'Quit and background: ⌘Q with keep-running policy and VMs in every state (starting, installing, suspending, paused); menu-bar Quit; logout/restart; update relaunch; reopen from Dock/Finder; activation policy correctness; windows after background → foreground; engine + VMs settle ordering and watchdog.',
  'Process discovery and stats: VZ processes appearing/exiting (own VMs, engine, other apps), KVO and exit sources lifetimes, classification timing (files not yet open), pid reuse, sampler retain/release across pane switches and menu-bar open/close, idle cost with nothing visible, stats after restarts.',
  'Library operations: duplicate, move to another folder/volume, add existing .veloxvm (copy/in place), delete to Trash, rename, missing bundle (unplugged drive), corrupt manifest, two Velox processes (app + CLI `velox vm`) at once, run lock behaviour.',
  'Per-VM Settings window: edits while stopped vs running (boot-time fields), disk add/grow, shared folders, networks (NAT/vmnet create/edit/delete while VMs use them), USB/bridged availability, Secure Boot/Rosetta/nested toggles, validation messages, apply/cancel, settings for a VM deleted while open.',
  'Container/VM DNS names: toggle on/off from Settings and `velox dns`, resolver file states, engine running/napping/stopped, VM names appear/disappear with leases and vmnet reservations, app relaunch, CLI `velox start` holding names.lock, renamed VM.',
  'Main window and menu bar UI coherence: Virtual Machines table selection/context menus/toolbar enabling per state and per row kind (engine, VM, other app), inspector content, empty and error states, Containers|VMs menu bar tab, sidebar section, keyboard shortcuts — anything enabled in a wrong state or not updating.',
]

const FIND = { type: 'object', properties: { bugs: { type: 'array', items: { type: 'object', properties: {
  title: { type: 'string' }, file: { type: 'string' }, line: { type: 'string' },
  repro: { type: 'string' }, why: { type: 'string' }, fix: { type: 'string' }, severity: { type: 'string', enum: ['crash', 'data-loss', 'high', 'medium', 'low'] } },
  required: ['title', 'file', 'repro', 'why', 'fix', 'severity'] } } }, required: ['bugs'] }
const VOTE = { type: 'object', properties: { refuted: { type: 'boolean' }, reason: { type: 'string' } }, required: ['refuted', 'reason'] }
const GROUPS = { type: 'object', properties: { groups: { type: 'array', items: { type: 'object', properties: {
  name: { type: 'string' }, files: { type: 'array', items: { type: 'string' } }, items: { type: 'array', items: { type: 'string' } } },
  required: ['name', 'files', 'items'] } } }, required: ['groups'] }
const FIXED = { type: 'object', properties: { summary: { type: 'string' }, filesTouched: { type: 'array', items: { type: 'string' } }, notFixed: { type: 'array', items: { type: 'string' } } }, required: ['summary', 'filesTouched'] }

const fmt = (b) => `[${b.severity}] ${b.title} — ${b.file}${b.line ? ':' + b.line : ''}. Repro: ${b.repro} Why: ${b.why} Fix: ${b.fix}`
const results = []
let known = []
for (let pass = 1; pass <= 2; pass++) {
  phase('Hunt')
  const verified = await pipeline(SCENARIOS,
    (sc, _o, i) => agent(`${CTX}\nBug hunter, pass ${pass}, scenario ${i + 1}: ${sc}\nWalk the scenario through the ACTUAL code, event by event, including OS/framework timing and object lifetimes (who retains what, which callbacks can fire after teardown, what state each control reads). Report only concrete bugs with an exact repro sequence and a specific fix — no style, no speculation without a code path.${known.length ? `\nAlready fixed earlier this run (don't re-report): ${known.join(' | ').slice(0, 6000)}` : ''}`,
      { label: `hunt p${pass} s${i + 1}`, phase: 'Hunt', schema: FIND }),
    (found) => parallel(((found && found.bugs) || []).map(b => () =>
      parallel([0, 1].map(k => () => agent(`${CTX}\nSkeptic ${k + 1}: try to REFUTE this bug report by reading the code. It is real only if the repro sequence can actually happen and produces the claimed failure. Default refuted=true if the code path doesn't exist or another mechanism already prevents it.\n${fmt(b)}`,
        { label: `verify: ${b.title.slice(0, 40)}`, phase: 'Verify', schema: VOTE, effort: 'medium' })))
        .then(votes => ({ b, real: votes.filter(Boolean).filter(v => !v.refuted).length >= 1 && votes.filter(Boolean).filter(v => v.refuted).length < 2 }))))
  )
  const real = verified.flat().filter(Boolean).filter(x => x.real).map(x => x.b)
  log(`pass ${pass}: ${real.length} verified bugs`)
  if (!real.length) break
  const triage = await agent(`${CTX}\nPartition these verified bugs into groups with DISJOINT file sets (no file in two groups), merging duplicates; name each group's editable files. Prefer <= 8 groups.\n- ${real.map(fmt).join('\n- ').slice(0, 60000)}`,
    { label: `triage p${pass}`, phase: 'Fix', schema: GROUPS })
  const groups = (triage && triage.groups) || []
  phase('Fix')
  const fixes = await parallel(groups.map(g => () => agent(`${CTX}\nFixer "${g.name}" (pass ${pass}). Edit ONLY: ${g.files.join(', ')} (others edit other files concurrently; if the build breaks only in their files, wait and retry). Fix each bug at its root cause, following Apple/Swift best practice (clear ownership and lifetimes, invalidate observers before releasing what they observe, one source of truth for state, no timers where an event exists). Add selftests for testable logic.\n- ${g.items.join('\n- ')}\nFinish with ./Scripts/build.sh (no new warnings) and swift run velox-selftest passing.`,
    { label: `fix p${pass} ${g.name}`, phase: 'Fix', schema: FIXED })))
  phase('Check')
  const touched = [...new Set(fixes.filter(Boolean).flatMap(f => f.filesTouched))]
  const check = await agent(`${CTX}\nRegression checker, pass ${pass}. Run ./Scripts/build.sh and swift run velox-selftest (both must pass, no new warnings). Review this pass's changes in ${touched.join(', ')} for regressions and new lifetime/timing bugs; fix any directly.`,
    { label: `check p${pass}`, phase: 'Check', schema: FIXED })
  results.push({ pass, bugs: real.map(b => `[${b.severity}] ${b.title}`), groups: groups.map(g => g.name), notFixed: fixes.filter(Boolean).flatMap(f => f.notFixed || []), check: check && check.summary.slice(0, 500) })
  known = known.concat(real.map(b => b.title))
}
return results
