export const meta = {
  name: 'velox-vm-hardening-loop-dns-final',
  description: 'Gauntlet loop over the whole VM feature: triage open items into non-overlapping file groups, fix in parallel, build/test, 3-lens adversarial review, repeat until reviewers come back dry',
  phases: [
    { title: 'Triage', detail: 'partition open items into disjoint file groups' },
    { title: 'Fix', detail: 'one fixer per file group, in parallel' },
    { title: 'Review', detail: 'build + 3 adversarial lenses over the full diff' },
  ],
}

const REPO = '/Users/mikael/Projects/Velox'
const PLAN = '/Users/mikael/.claude/plans/make-a-plan-how-fluttering-rossum-of-948450cd-c3fb-4363-96c7-1e736af6747c.md'
const ITEMS = '/private/tmp/claude-501/-Users-mikael--claude-spares-spare-KAKFaO/948450cd-c3fb-4363-96c7-1e736af6747c/scratchpad/final_items.json'
const CTX = `Repo ${REPO} (Velox; CLAUDE.md binding incl. new §14). Plan: ${PLAN}. Spike summary: ${REPO}/docs/spikes/2026-11-SUMMARY.md. Xcode 27 is installed: build with ./Scripts/build.sh, test with swift run velox-selftest. Never git commit/stash/reset/checkout/push/tag. Never touch ~/.velox/data.img, workspace disks, engine.lock, config.json; never stop the running Velox app/engine. Don't boot VMs or download images (disk space is tight). Spikes/ is throwaway reference code — ignore it (it will be deleted); don't edit it.`

const GROUPS = { type: 'object', properties: { groups: { type: 'array', items: { type: 'object', properties: {
  name: { type: 'string' }, files: { type: 'array', items: { type: 'string' } }, items: { type: 'array', items: { type: 'string' } } },
  required: ['name', 'files', 'items'] } }, dropped: { type: 'array', items: { type: 'string' } } }, required: ['groups'] }
const FIXED = { type: 'object', properties: { summary: { type: 'string' }, filesTouched: { type: 'array', items: { type: 'string' } }, notFixed: { type: 'array', items: { type: 'string' } } }, required: ['summary', 'filesTouched'] }
const VERDICT = { type: 'object', properties: { pass: { type: 'boolean' }, problems: { type: 'array', items: { type: 'string' } } }, required: ['pass', 'problems'] }

const LENSES = [
  'correctness & concurrency: VZ queue rules, races between start/stop/restore/suspend/quit, generation tokens, run-lock lifetime vs open disks, saved-state invariant, data-loss risks, quit/logout/update paths, main-actor blocking',
  'CLAUDE.md conformance + plan fidelity: §7, §8 (no polling beyond the sanctioned visible-only sampler), §10 duplicate mechanisms (search for second copies of existing helpers), §11/§14 invariants, §13 short GUI text, no stored credentials, macOS 27 baseline; every plan feature reachable from the UI',
  'build/test/completeness: run ./Scripts/build.sh (must be zero errors; flag new warnings in changed files) and swift run velox-selftest (must pass); every Tests/SelfTest/*Tests.swift function wired into main.swift; grep changed/new files for TODO/FIXME/fatalError/placeholder/stub; build-app.sh produces a valid Info.plist (plutil -lint on a dry run if possible without building the guest)',
]

let pending = null   // null = read the items file on the first round
let dry = 0
const history = []
for (let round = 1; round <= 3 && dry < 2; round++) {
  phase('Triage')
  const triage = await agent(`${CTX}
You are the triage step of round ${round} of a fix gauntlet. Open items: ${pending ? JSON.stringify(pending) : `read the JSON array in ${ITEMS}`}.
For each item, check the CURRENT code: drop items that are already fixed or are not real (say why in dropped). Partition the remaining real items into groups whose file sets are DISJOINT (no file in two groups) so fixers can run in parallel without conflicts; put Tests/SelfTest/main.swift and CLAUDE.md each in at most one group. Name the exact files each group may edit.`,
    { label: `triage r${round}`, phase: 'Triage', schema: GROUPS })
  const groups = (triage && triage.groups) || []
  if (triage && triage.dropped && triage.dropped.length) log(`round ${round}: triage dropped ${triage.dropped.length} item(s) as fixed/not real`)
  if (groups.length) {
    phase('Fix')
    const fixes = await parallel(groups.map(g => () => agent(`${CTX}
You are fixer "${g.name}" (round ${round}). Edit ONLY: ${g.files.join(', ')} (other fixers edit other files concurrently — never touch theirs; if a build failure is only in their files, wait a minute and retry).
Fix each item properly (root cause, smallest correct change, selftests where testable):
- ${g.items.join('\n- ')}
Run ./Scripts/build.sh and swift run velox-selftest before finishing.`, { label: `fix ${g.name} r${round}`, phase: 'Fix', schema: FIXED })))
    history.push({ round, groups: groups.map(g => g.name), fixes: fixes.filter(Boolean).map(f => ({ summary: f.summary.slice(0, 400), notFixed: f.notFixed })) })
  }
  phase('Review')
  const reviews = await parallel(LENSES.map(lens => () => agent(`${CTX}
Adversarial reviewer (round ${round}), lens: ${lens}. Read-only (build outputs excepted). Review the whole VM feature: \`git diff\` plus untracked files from \`git status\` (excluding Spikes/). Report only real, concrete problems (file:line + why + suggested fix), not style nits; assume nothing works until you've checked it. pass=true if you find none.`,
    { label: `review r${round}: ${lens.split(':')[0]}`, phase: 'Review', schema: VERDICT })))
  const problems = reviews.filter(Boolean).flatMap(r => r.pass ? [] : r.problems)
  log(`round ${round}: reviewers found ${problems.length} problem(s)`)
  if (!problems.length) { dry++; pending = []; continue }
  dry = 0
  pending = problems
}
return { dryRounds: dry, remaining: pending, history }
