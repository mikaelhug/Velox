export const meta = {
  name: 'velox-vm-quality-gauntlet',
  description: 'Quality gauntlet over the VM feature: area x lens audits (efficiency, reuse/code rot, GUI coherence, VM window settings+feedback), triage into disjoint fix groups, parallel fixes, build/test, verify, loop until dry',
  phases: [
    { title: 'Audit', detail: 'area x lens read-only audits' },
    { title: 'Triage', detail: 'dedup, validate, partition into disjoint file groups' },
    { title: 'Fix', detail: 'parallel fixers' },
    { title: 'Verify', detail: 'build, selftest, re-audit of touched code' },
  ],
}

const REPO = '/Users/mikael/Projects/Velox'
const CTX = `Repo ${REPO} (Velox; CLAUDE.md is binding — esp. §8, §10 one mechanism per job, §13 very short professional GUI text, §14 VM invariants). The VM feature is the two newest commits on branch feature/virtual-machines (\`git diff 06729e9..HEAD\` plus any uncommitted changes). Xcode 27 is installed: ./Scripts/build.sh, swift run velox-selftest. Never git commit/stash/reset/checkout/push/tag. Never touch ~/.velox/data.img, workspace disks, engine.lock, config.json; never stop the running Velox app/engine; don't boot VMs or download anything.`

const AREAS = [
  { name: 'core', scope: 'Sources/VeloxCore/Machines/**, Sources/VeloxCore/Support/{Downloader,RetainGate,ShortID,Paths,Updater,VeloxConfig}.swift, Sources/VeloxCore/VM/{VMManager,VMConfiguration,Storage}.swift, Sources/velox/main.swift' },
  { name: 'app-state', scope: 'Sources/VeloxApp/State/Machine*.swift, ForeignMachines.swift, AppPresence.swift, MachineUSBAttachments.swift, EngineController.swift, StatsStore.swift, Sources/VeloxApp/VeloxApp.swift' },
  { name: 'app-ui', scope: 'Sources/VeloxApp/Machines/**, Dashboards/MachinesView.swift, Shell/{MachinesSection,MenuBarMachinesTab,MenuBarContentView,RootView,SidebarItem}.swift, Shared/**, Settings/SettingsView.swift — compared against the pre-existing panes (ContainersView, ImagesView, VolumesView, OverviewView, HostsSection add-host sheet) for coherence' },
  { name: 'support', scope: 'Tests/SelfTest/**, Scripts/{build-app.sh,check-min-os-order.sh,toolchain.sh}, CLAUDE.md §14, README.md Virtual Machines section, docs/index.html, docs/spikes/' },
]
const LENSES = [
  { name: 'efficiency', text: 'EFFICIENCY & PERFORMANCE: needless work on hot paths (per-tick/per-render/per-cell work, Observation over-invalidation causing redraw storms, repeated file/LaunchServices/libproc calls, main-actor blocking I/O, allocations in loops), idle cost when no VM runs (must be ~zero: nothing created at launch), memory held longer than needed, O(n^2) list work, polling disguised as anything (§8).' },
  { name: 'reuse-rot', text: 'REUSE & CODE ROT: second implementations of an existing mechanism (§10) — search the WHOLE repo for an existing helper before accepting new code; dead code (unused types/functions/properties/params/cases/tests), stale or wrong comments (references to removed things, "will be done in phase X", spike/unit/round/gauntlet/fixer jargon that leaked into source comments), leftover placeholders/TODOs, over-long functions/files that should be split, needlessly complex code that can be simpler with identical behaviour, inconsistent naming. Comments should explain why, briefly, in the repo\'s style — trim essay-length comments.' },
  { name: 'gui-coherence', text: 'GUI COHERENCE & PROFESSIONALISM: the VM UI must look and behave like the rest of Velox (same Theme tokens, spacing, typography, SF Symbols style, toolbar/inspector/table patterns, empty states via ContentUnavailableView, confirmation dialogs, sheet layout like the Add Remote Host sheet, Settings panes like the existing ones). §13: very short professional labels; flag long sentences, inconsistent capitalization (macOS title case for buttons/menus), jargon, developer-facing text, missing accessibility labels/help tooltips, misaligned forms, inconsistent units/formatters (use Format.*), keyboard shortcuts consistent with Containers pane, disabled-state reasons.' },
  { name: 'vm-window', text: 'VM WINDOW (the per-VM popup window and its sheets — MachineWindow, display view, overlays, toolbar, Checkpoints sheet, per-VM Settings window, New VM sheet): does it offer every setting a user needs from the window (power actions, pause, suspend, checkpoint, media insert/eject, USB, shared folders, display options, open Settings) and clear VISUAL FEEDBACK for every state and long operation (starting, installing with progress %, restoring/suspending/saving progress or spinners, checkpoint in progress, errors with recovery actions, disconnected/stopped overlay with thumbnail, keyboard-capture hint, busy-disabled controls, window title/subtitle reflecting state)? Is the toolbar uncluttered and professional (grouping, Liquid Glass, overflow)? Flag missing feedback, dead-end states, actions without confirmation where data could be lost, and settings that exist in the model but are unreachable from the UI.' },
]

const FIND = { type: 'object', properties: { findings: { type: 'array', items: { type: 'object', properties: {
  file: { type: 'string' }, line: { type: 'string' }, problem: { type: 'string' }, fix: { type: 'string' }, severity: { type: 'string', enum: ['high', 'medium', 'low'] } },
  required: ['file', 'problem', 'fix', 'severity'] } } }, required: ['findings'] }
const GROUPS = { type: 'object', properties: { groups: { type: 'array', items: { type: 'object', properties: {
  name: { type: 'string' }, files: { type: 'array', items: { type: 'string' } }, items: { type: 'array', items: { type: 'string' } } },
  required: ['name', 'files', 'items'] } }, dropped: { type: 'array', items: { type: 'string' } } }, required: ['groups'] }
const FIXED = { type: 'object', properties: { summary: { type: 'string' }, filesTouched: { type: 'array', items: { type: 'string' } }, notFixed: { type: 'array', items: { type: 'string' } } }, required: ['summary', 'filesTouched'] }

const fmt = (f) => `[${f.severity}] ${f.file}${f.line ? ':' + f.line : ''} — ${f.problem} → FIX: ${f.fix}`
const audit = (round, focus) => parallel(AREAS.flatMap(a => LENSES.filter(l => !(a.name === 'support' && (l.name === 'vm-window' || l.name === 'gui-coherence'))).map(l => () =>
  agent(`${CTX}\nRead-only auditor (round ${round}). Area: ${a.name} — ${a.scope}. Lens: ${l.text}\n${focus}\nReport only real, concrete, actionable findings with file:line and a specific fix; skip nits that don't improve quality. Quality bar: what a senior Apple-platform engineer would accept in a polished, shipping macOS app.`,
    { label: `audit r${round} ${a.name}/${l.name}`, phase: 'Audit', schema: FIND }))))

const history = []
let dry = 0
let focus = 'Audit everything in scope.'
for (let round = 1; round <= 5 && dry < 1; round++) {
  const found = (await audit(round, focus)).filter(Boolean).flatMap(r => r.findings)
  log(`round ${round}: ${found.length} raw findings`)
  if (!found.length) { dry++; break }
  const triage = await agent(`${CTX}\nTriage for quality round ${round}. Raw audit findings (may overlap/conflict):\n- ${found.map(fmt).join('\n- ').slice(0, 60000)}\n\nVerify each against the CURRENT code; drop ones that are wrong, already fixed, pure taste with no quality gain, or would change behaviour the plan/CLAUDE.md requires (list them in dropped with a reason). Merge duplicates. Partition the rest into groups with DISJOINT file sets (no file in two groups) so fixers can run in parallel; keep each group coherent (e.g. one per major file or feature area) and say exactly which files each may edit. Prefer at most ~8 groups.`,
    { label: `triage r${round}`, phase: 'Triage', schema: GROUPS })
  const groups = (triage && triage.groups) || []
  log(`round ${round}: ${groups.reduce((n, g) => n + g.items.length, 0)} items in ${groups.length} groups; dropped ${(triage && triage.dropped || []).length}`)
  if (!groups.length) { dry++; break }
  const fixes = await parallel(groups.map(g => () => agent(`${CTX}\nQuality fixer "${g.name}" (round ${round}). Edit ONLY: ${g.files.join(', ')} (others edit other files concurrently; if the build breaks only in their files, wait a minute and retry).\nApply each item with the smallest change that fully achieves it, keeping behaviour identical unless the item is a UX fix. Remove code you make dead. Keep comments short and in the repo's voice (no process jargon). Selftests for testable logic.\n- ${g.items.join('\n- ')}\nFinish with ./Scripts/build.sh (zero errors, no new warnings in your files) and swift run velox-selftest passing.`,
    { label: `fix r${round} ${g.name}`, phase: 'Fix', schema: FIXED })))
  const touched = [...new Set(fixes.filter(Boolean).flatMap(f => f.filesTouched))]
  const verify = await agent(`${CTX}\nVerifier, round ${round}. Run ./Scripts/build.sh and swift run velox-selftest; both must pass with no new warnings. Then review the changes made this round in: ${touched.join(', ')} for regressions (behaviour changes, broken §14 invariants, races introduced by refactors, UI that no longer compiles into the same reachable features). If broken, FIX it directly (you may edit those files). Report what you found and fixed.`,
    { label: `verify r${round}`, phase: 'Verify', schema: FIXED })
  history.push({ round, raw: found.length, groups: groups.map(g => `${g.name}(${g.items.length})`), notFixed: fixes.filter(Boolean).flatMap(f => f.notFixed || []), verify: verify && verify.summary.slice(0, 600) })
  focus = `Previous rounds already fixed: ${JSON.stringify(history.map(h => h.groups))}. Re-audit the current code; report only what is STILL wrong or newly introduced.`
}
return { dry, history }
