# SOURCES

Every file here that was ported from the private "lane-launcher" it grew out of, what it came from, and what changed. Source state: that repository's `main` at commit `e5e79dd10` (2026-12-04), read from a clean export; nothing was copied from run logs, env files, backups or the product worktrees it carries.

Rules used for every port: read the source file in full first; keep function names where the idea is domain-neutral (so you can diff against upstream ideas); drop every product, person, tracker, issue and path identifier but keep the *lesson* as a one-line comment; no network in code or tests; tests are offline and use fake data. Anything not in the table below is new code written for this repo.

| This repo | Ported from (private repo `_launchers/` unless stated) | What changed |
|---|---|---|
| `engine/lib/disk.lib.ps1`, `engine/disk-sentinel.ps1` | `lane-disk.lib.ps1`, `disk-sentinel.ps1` | Free space is read for a path (not `C:`); process-tree kill uses `Process.Kill($true)`; watched roots are the OpenCode scratch folder and `$JOBPILOT_HOME/staging`. |
| `engine/lib/handover.lib.ps1` | `lane-handover.lib.ps1` | Notes are local files under `logs/handovers/<lane>/` behind an injectable fetcher; tail keys `applied, blocked, needs_answer, next`; markers and lenient parse kept. |
| `engine/lib/tick.lib.ps1`, `engine/tick.ps1` | `lane-tick.lib.ps1`, `lane-tick.ps1` | Fingerprint takes an ordered hashtable of parts supplied by the caller; budget gate removed (free models cost nothing); kill-switch and tick-state added. |
| `engine/lib/census.lib.ps1` | `lane-census.lib.ps1` | Source is ledger events through an injectable fetcher; watermark advances only after a successful run; a rate-limit result stops the launch (`Stop=$true`). |
| `engine/lib/lock.lib.ps1`, `engine/lib/runlog.lib.ps1` | extracted from `launch-lane-loop.ps1` (lock, RAM wait, day cap, `Write-RunLine`, failure note) | New files. `Write-RunLine` throws on any status outside the agreed vocabulary. |
| `engine/lib/gates.lib.ps1`, `engine/gates/generate-gates-md.ps1`, `engine/gates/gates-stale-check.ps1`, `queue/gates.json`, `queue/gates.md` | `lane-gates.lib.ps1`, `generate-gates-md.ps1`, `gates-stale-check.ps1`, `queue/gates.json` | Merge-request categories replaced by companies, sites, gated questions, caps, autoSubmit. Every entry still requires a `source`. Hold flag is checked first. Default values are new and relaxed (owner's choice); the strict values live in `queue/gates.careful.example.json` (new, below). |
| `engine/submit-ready.ps1`, `tests/submit-ready.test.ps1` | **new, not ported** | The submit runner: reads the door's `READY` lines and runs the door once per job (at most 3 a run). Written for this repo; nothing like it exists upstream. |
| `queue/gates.careful.example.json` | **new, not ported** | The first-release strict gate values (auto-submit off, caps 2 an hour and 8 a day), kept as an example to copy over `queue/gates.json`. |
| `engine/lib/queue.lib.ps1`, `engine/lib/pull.lib.ps1` | `lane-queue.lib.ps1`, `lane-pull.lib.ps1` | The queue is the ledger (injected). Skip reasons, claim marker with age expiry and the 12-read budget kept; an empty queue returns `ran-idle` and starts no model. |
| `engine/lib/standing-loops.lib.ps1`, `engine/launch-standing-loops.ps1` | `lane-standing-loops.lib.ps1`, `launch-standing-loops.ps1` | Outcome watcher (confirmations, deduped by id) and a daily readiness sweep. |
| `engine/lib/backend.lib.ps1`, `engine/backend.ps1`, `engine/lane-backend.example.txt` | `lane-backend.lib.ps1`, `lane-backend.ps1`, `lane-backend.txt` | Modes `max`, `free`, `gateway`; with no `lane-backend.txt` the mode is `free` (gateway is off by default). Model source classes (opencode-free, openrouter-free, ollama-cloud, local), the per-lane class policy, per-class cooldowns, one cross-backend fallback step and the Claude model chain are new. `pii_lanes` can only add lanes to the local-only set. `Test-ModelTermsOk` is kept, but only to show the owner's terms record in `backend.ps1 status`: no verdict opens a personal-data lane to a cloud model. |
| `engine/lib/fence.lib.ps1` | the allow and deny list construction in `launch-lane-loop.ps1` | Rebuilt around job verbs; one source of truth for the Claude Code lists and the OpenCode bash map. |
| `engine/proof/fence-proof.ps1` | `opencode-fence-proof.ps1` | Plan-only by default; `-Live` plus `-Backend` required to start a session; job-verb attempt list. A counting bug in the source (`PROVEN` vs `PROVED`) is fixed. |
| `engine/lib/auth.lib.ps1` | `lane-auth.lib.ps1`, `lane-token.ps1` | Only the principles kept: token reaches the child process environment only, stand-down marker holds a hash prefix, refuse to start with a metered API key in the environment. Paid probe call and OS credential storage dropped. |
| `engine/settings/lane-settings.safe.json`, `engine/settings/lane-settings.gateway.example.json` | `lane-settings.safe.json`, `lane-settings.omni.json` | One safe settings file and one gateway template (key arrives from the environment). |
| `engine/opencode/opencode-session.ps1`, `.sh`, `models.example.txt`, `models.terms.example.md` | `opencode-session.ps1`, `.sh`, `opencode-models.txt` | Lane table, tracker parsing and private paths removed; state under `$JOBPILOT_HOME`; config built from `fence.lib.ps1` (permission map and MCP server list); the pool is read as source classes with failover and cooldowns inside one trigger; the model list is a template with placeholders; the terms file is a template for the owner's own record (new). |
| `engine/door/apply_door.py` | structure of `triage-merge.ps1` | Modes, exit codes, policy block at the top, fixed state folder, append-only log; every rule rewritten for applications. |
| `engine/register/register-task.ps1`, `register-launchd.sh`, `register-systemd.sh`, `schedule.lib.sh` | `register-lane-task.ps1`, `register-blockers-task.ps1`, `register-gates-check-task.ps1`, `register-standing-loops-task.ps1` | Merged into one parameterised script; macOS and Linux variants are new; everything registers disabled unless `-Enable` (`--enable`) is passed, and has a `-PlanOnly` (`--plan-only`). The `submit-ready` job is new. |
| `engine/blockers.ps1` | `blockers.ps1`, `launch-blockers.ps1` | One needs-human queue from the ledger instead of tracker issues; dedupe key and secret redaction kept. |
| `engine/preflight.ps1` | `lane-preflight.ps1` | Only the finding and exit-code idea; checks rewritten for this engine. |
| `engine/lib/qa.lib.ps1`, `engine/qa-checks.json` | `lane-qa.lib.ps1`, `qa-checks.json` | Rewritten as the review lane's deterministic checks and SHIP / FIX-FIRST / RETHINK verdict. |
| `engine/tools/skill-gate.cjs`, `skill-gate.baseline.example.json` | `skill-gate.cjs`, `skill-gate.baseline.example.json` | Rewritten: compares an installed tool set to a baseline, flags unpinned tools that touch personal data, enforces the cap of 10. |
| `engine/reset-daycap.ps1` | `reset-daycap.ps1` | Writes the per-lane reset marker the day-cap reader uses. |
| `engine/standing-frame.md` | `standing-frame.md` | Structure and the rate-limit rule kept; content rewritten for job search (truthfulness, untrusted text, human gates). |
| `engine/launch-lane.ps1`, `engine/lib/launcher.lib.ps1` | `launch-lane-loop.ps1` (read in ranges, 133 KB) | Extracted in pieces (guards, brief and amendment grammar, prompt assembly, fixed flags, run line, failure note); the lane table, tracker, merge-request and worktree logic are not carried over. |
| `run-all-tests.ps1`, `tests/lib/check.ps1`, `tests/*.test.ps1` | `run-all-tests.ps1`, `validation/tests/*.test.ps1` | Same discipline: one check per behaviour, a test that checks nothing exits non-zero, the summary names how many checks ran. Retargeted to the job domain. |

## New in this repo (not ported)

These file groups have no counterpart in the private launcher. They were written for this repo from the v4 job-engine wiring guide (`docs/WIRING-GUIDE.md`, Part R maps each part to its files). Where an idea comes from another public project it is credited in `THIRD_PARTY_NOTICES.md`; no code was copied.

| Group | Files | Notes |
|---|---|---|
| Ledger, validator, door support | `engine/tools/ledger.py`, `validator.py`, `field_mapper.py`, `answer_cache.py`, `report.py`, `miniyaml.py` | SQLite ledger with a CLI that cannot set `submitted`, `confirmed` or `replied`; the field validator with answer-key namespaces; a dependency-free YAML subset reader. |
| ATS discovery | `engine/tools/ats_discover.py`, `engine/ats-discover.ps1`, `engine/discover.example.json` | Keyless reads of the public Greenhouse, Lever and Ashby board APIs. Code only, no model. Paced (at least 1.5 s), stops on a 429 or 403, capped per run. |
| Evaluate | `engine/tools/evaluate.py`, `lanes/score.md` | The score lane as an evaluation: the model fills a fixed record, code validates it and decides the status. Idea credited to career-ops. |
| Follow-up | `engine/tools/followup_state.py`, `lanes/followup.md` | A stage state machine moved by code on a model's labelled proposal; reply drafts only, nothing sent. |
| Review desk | `engine/tools/review_desk.py` | A localhost-only page and CLI over the parked queue. The idea comes from ApplyPilot; no code was copied (it is AGPL). |
| Ingest | `engine/tools/ingest.py`, `injection_scan.py`, `claims_check.py` | The posting screen, the injection scanner, and the truthfulness gate that guards `mark_queued`. |
| MCP servers | `engine/tools/ledger_mcp.py`, `profile_mcp.py`, `vault_mcp.py`, `mailbox_mcp.py`, `mcp_stdio.py`, `engine/lib/mcp-config.lib.ps1` | A per-lane ledger tool server and a read-only profile server. The vault server is a placeholder that serves no tools; the mailbox server is built and read-only, serving tools only when `<home>/state/mailbox.json` exists. The config builder is **in motion**. |
| Interview-prep lane | `lanes/interview-prep.md` | A new lane: prep notes, debrief filing and offer briefs under `staging/`, on local models only. |
| Setup scripts | `setup.ps1`, `setup.sh`, `engine/init-home.ps1`, `engine/start-browser.ps1`, `templates/` | First-run check and install guidance, home folder creation, the dedicated browser launcher and the starter profile files. **In motion** when this page was written. |
| Docs, tests and CI | `docs/`, `tests/py/`, `.github/`, `scripts/scan-identifiers.ps1` | New. The test list is in `docs/TESTS.md`. |

## Deliberate deviations from the guides

Each of these departs on purpose from the v3 or v4 wiring guide or from the private launcher. They are listed so a reader does not mistake them for bugs.

1. **The gate policy ships relaxed.** The v4 guide's ladder starts with `autoSubmit.enabled` false and turns it on only after you have reviewed about 20 filled forms (its CHECKPOINT 8). Here `queue/gates.json` ships with `enabled` true, minimum score 75 and caps of 3 an hour, 12 a day and 1 per company a week, by the owner's choice. The strict values are kept in `queue/gates.careful.example.json`. What still stops a bad application is in `RESPONSIBLE-USE.md`.
2. **No lane can click or press Enter.** The guide's apply lane clicks Simplify's autofill control and the real submitter clicks Submit. Here the fence denies `browser_click`, `browser_press_key` and `browser_type` (its `submit` argument presses Enter) in every lane, so a lane cannot use a click-driven autofill, and only the submitter command run by the door clicks. The cost: a form that needs a click to reach its next step is parked as `needs-human`.
3. **The default backend is `free`.** That follows the v4 guide (its principle 1, free first). Earlier text in this repo said a missing `lane-backend.txt` meant `max`; that is no longer true. `max` is opt-in, and the cross-backend fallback (`fallback=`) is off unless you set it.
4. **Every lane that carries personal data runs on local models only.** The v4 guide lets `tailor` use the free pool with a de-identified bullet bank. Here `apply-run`, `tailor`, `verify`, `followup`, `interview-prep` and `review` are all local only, and `pii_lanes=` can only add to the set.
5. **`discover` and `score` may use the free cloud classes.** They see public posting text and, for `score`, a short skills list with contact details removed. The v4 guide makes discovery code only (no model). Here the code-only ATS reader runs on its own schedule, and a model `discover` lane remains, with ledger tools only and no browser. Its brief was being rewritten to match when this page was written (`docs/WIRING-GUIDE.md` section 7).
6. **Data terms are a record only.** Parts A to K of the v4 guide (and v3) still say a pool model may carry personal data when its terms are marked OK in `models.terms.md`. Part L (free cloud models see only de-identified text) supersedes that, and this repo follows Part L. Nothing reads the terms file as permission; it is a note for the owner.
7. **Scheduled tasks can be enabled in one step.** The guide creates every scheduled task disabled and has you enable each one after its checkpoint. Here tasks still register **disabled** unless `-Enable` (`--enable`) is passed, and `-PlanOnly` (`--plan-only`) shows the plan, but one paste can register and enable all of them (the README quick start and `docs/FIRST-WEEK.md`).
8. **The vault is a placeholder; the mailbox reader is built but live IMAP is unproven.** The guides describe a built vault and a mailbox reader. Here the vault serves no tools and a login parks one job as `needs-human`; the mailbox reader is read-only, serves tools only when configured, and never returns a verification code or link, so an email code still parks one job for a person.

## Not ported on purpose

Run logs and backups; the owner-specific gate data and merge exclusions; per-product skills and worktree mirrors; the OmniRoute gateway scripts (the gateway is described as an optional paid tier only, see `engine/settings/lane-settings.gateway.example.json`); the statusline, the weekly-review launcher and the triage launchers (tracker-specific).

## External projects

AIHawk (`feder-cr/Jobs_Applier_AI_Agent`, MIT) was read for facts only; no code was copied. Since 2026-12-05 it is the required apply engine, installed pinned to commit `2e7599c35bde81936ceb70ee4c2a1a18675d2006` and not vendored. See `docs/AIHAWK-FACTS.md`.
