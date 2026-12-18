# CLAUDE.md — Job Pilot (lane_launcher_job_search_automation)

Public repo. The wiring guide is `docs/WIRING-GUIDE.md`; edit `docs/` and `engine/` only, never a private
`<home>`. Nothing here may carry a personal identifier or secret (`scripts/scan-identifiers.ps1` runs in CI).

## Layer rules (read first; binding)

Job Pilot is a layer on top of AIHawk, not a rebuild. Read `docs/LAYER-RULES.md` before adding any file. In short: fill order is Simplify, read-back, answer-bank gaps, deterministic adapter, AIHawk as fallback, then a human presses Submit (#28); the frozen features in that doc get no new work; no new lane, job, scheduler or reporting script until one real application has a receipt (#2); the door stays the only submit path; Simplify is a human-reviewed pilot per the owner's decision on #28, and stops on CAPTCHA, terms or payment dialogs.

## Token hygiene (always on, adapted from GradeMyPPO CLAUDE.md §15)

Reducing token consumption directly reduces cost and context pressure. Follow these rules on every turn.

### Shell: rtk first
- **Prefix shell commands with `rtk`** (`rtk git diff`, `rtk git status`, test runners, `rg`). RTK compresses
  output 60–99% and passes through unchanged when no filter exists, so it is always safe. Exceptions where the
  raw shape matters: `python -I -m unittest` summaries piped through `Select-Object` are fine either way; do
  NOT wrap a command whose exact multi-line output a test regex parses (register plan output) in a filter that
  could drop lines — use `rtk proxy <cmd>` there if unsure (CONVENTIONS lesson from GradeMyPPO: some tools'
  filtered output hides the file names you need).

### Search & read
- **Graphify first for codebase questions.** `graphify-out/graph.json` exists: `graphify query "<question>"`
  before grep/read for architecture/where-is-X questions. The graph matches names and structure, not meaning:
  use it to find *where*, then grep for *what*.
- **Grep before Read.** Locate exact lines with grep, then Read only the slice (`offset` + `limit`) you need.
  Never read a 300-line file whole to find one function.
- **Never read two files >150 lines in the same turn** without a concrete dependency between them.
- **Don't re-read a file you just edited.** Edit/Write errors if the change failed; a re-read is wasted tokens.
- **Never read whole:** `graphify-out/graph.json|graph.html` (megabytes) · `docs/WIRING-GUIDE.md` (~1,300 lines:
  grep the heading, slice) · `ledger.db` (binary; use `ledger.py`) · run.log archives (tail/grep).

### Tool calls and tests
- **Batch independent calls** in the same message — parallel execution costs nothing extra.
- **Targeted test runs, not the full suite.** One pwsh test file per call (`pwsh -NoProfile -File tests/<name>.test.ps1`);
  python: `-p "test_<one>.py"` per pattern (multiple `-p` flags run only the last). Full `run-all-tests.ps1`
  only before committing/pushing.
- **One error pass, not repeated retries.** Read the failure output once, diagnose, then fix. Never re-run a
  failed test blind.
- **Think in code for bulk analysis:** write a script that computes the answer and prints only the result,
  instead of reading dozens of files into context.

### Headroom / Serena / Context7 / ccusage
- Sessions on this machine run through the headroom proxy (`127.0.0.1:8787`, `headroom doctor` to check) — it
  auto-compresses context. If it is down, note it and continue; do not retry broken wrap deployments.
- Serena for symbol-level navigation (`initial_instructions` once per session); Context7 for library docs
  instead of answering API questions from memory.
- For unavoidable big blobs (long logs, big JSON), route through headroom compression and retrieve only the
  part you need.

### Repo rules that outrank savings
- The door (`engine/door/apply_door.py`) is the only submit path; no lane gets click/type/press-key tools.
  Token savings never justify weakening the fence, gates, or the `state/submitter.txt` gate.
- Mark unproven live claims honestly (fixture/offline proof ≠ live proof) — in docs, commits and issue comments.

## Operating rules (adapted from the Vibe Coding Master Guide, Track B audit-first)

- **Session startup order:** (1) this file + the WIRING-GUIDE status row for the area touched, (2) the task
  brief/issue read in full including latest comments (latest state outranks older text), (3) the task skill —
  repo-local first, then global; a general skill never overrides a repo rule, and conflicts are reported, not
  silently resolved.
- **Evidence first:** a green badge or a lane's summary is a report, not a ruling. Verify claims against the
  source (issue text, diff, test output) yourself; report numbers (tests run/passed, criteria checked) and
  state plainly what was not verified.
- **Founder gates stay founder gates** (park on the issue with options, move on, never decide alone):
  creating `state/submitter.txt` or any live submit, enabling/registering scheduled tasks for real, adopting
  a new skill or tool into this repo, adding API keys/CI secrets, spending money, creating accounts.
- **Handover format:** every session that changes work ends with a tracker comment: done / decisions /
  dead-ends / next step / commit SHAs, plus a `NEXT PROMPT:` block (lane, item, exact next step). The
  standing frame's END OF RUN format is the same shape for lane runs.
- **Measure before long jobs:** `ccusage daily` baseline habit; check burn before a long run. (On this
  machine ccusage 20.x: `blocks --live` is not a supported flag — use `daily`/`monthly`.)
- **Do not adopt here:** a second graph indexer or second memory server on this repo; context-mode-style
  hooks on unattended lanes; another agent harness installed into the repo. One graph (`graphify-out/`,
  committed for second machines), one memory story (tracker handovers), skills at user scope unless the
  owner gates them in.
- **Append learnings** to the most specific skill with evidence (session, commit, what happened) — no vague
  "be careful" lines. Skill edits for this repo go through the normal commit flow and must pass repo gates.
