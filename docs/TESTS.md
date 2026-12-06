# Tests

Every test here is offline and free. None starts a real model, a real browser, a real scheduler or a network call, and none touches your real home folder: each test builds a temporary home and removes it. A test that needs a tool you do not have (for example `node`) says SKIP and passes.

What the numbered tests T1 to T18 prove, and which file holds each one, is in `docs/WIRING-GUIDE.md` section 12. This page is about running the suites and adding to them.

## What you need

- PowerShell 7 (`pwsh`). The test files are `tests/*.test.ps1`.
- Python 3.11 or newer for the Python tests and for the engine itself.
- PyYAML, for one test only: `tests/assets.test.ps1` parses every YAML asset with it and fails with a clear line if it is missing (`python -m pip install pyyaml`). The engine does not need PyYAML (`engine/tools/miniyaml.py` reads the plain subset the templates use); CI installs it for this test.
- `bash`, for the scheduler tests: `tests/register.test.ps1` runs the `.sh` registration scripts in plan-only mode and checks them with `bash -n`, and fails with a clear line if `bash` is missing. Git for Windows provides it.
- Node, optional. Without it `tests/skill-gate.test.ps1` prints SKIP and passes.

## Run everything

1. From the repo root: `pwsh -NoProfile -File run-all-tests.ps1`.
2. For a summary only: add `-Quiet`. To leave out the Python tests: add `-SkipPython`.
3. Read the last lines. The summary names the set that ran, for example `=== Test Suite Summary: 38 files, 38 passed, 0 failed ===`. The exit code is 0 only when every file passed.

The runner starts one `pwsh` process per test file, one after the other, then one Python process for all of `tests/py`. Only `tests/*.test.ps1` files are found: a file with another name is not run.

## Run one suite

PowerShell test file (replace the name with any file in the table below):

```powershell
pwsh -NoProfile -File tests/gates.test.ps1
```

Every Python test file:

```powershell
python -I -m unittest discover -s tests/py -t tests/py -p "test_*.py"
```

One Python test file:

```powershell
python -I -m unittest discover -s tests/py -t tests/py -p "test_validator.py"
```

On macOS and Linux use `python3`. The `-I` flag keeps the current folder and your environment out of Python's import path. Other checks that CI also runs: `pwsh -NoProfile -File scripts/scan-identifiers.ps1` (no personal path, key header, token or real email address anywhere in the repo) and the `gitleaks` job over the full history.

## RAM

On a small machine (about 1 GB free) run one process at a time and close the browser and any local model first.

1. Use the runner as it is, or run single files. Do not start two test runs together, and do not run tests while a lane is running.
2. If memory is tight, run `run-all-tests.ps1 -SkipPython`, then the Python tests as a separate command.
3. `tests/mcp-wiring.test.ps1` and `tests/e2e.test.ps1` start MCP servers for real, so each briefly holds several Python processes. Run them alone.
4. The launcher itself waits for free memory (the RAM floor) before it starts a lane. The tests inject that figure, so they never wait.

## PowerShell test files

| File | What it covers |
|---|---|
| `assets.test.ps1` | Lane briefs, agent definitions, the OpenCode flow and the Zed tasks: grammar, safety wording, that every data file parses (needs PyYAML), and that no file or folder named `*openclaw*` exists in the repo except `docs/OPENCLAW.md`. |
| `ats-discover.test.ps1` | The scheduled job wrapper `engine/ats-discover.ps1`, run as a script against a stub interpreter. |
| `ghost-sweep.test.ps1` | The scheduled job `engine/ghost-sweep.ps1` against a scratch home: no ledger, an empty ledger, a stale submitted job closed once, the kill switch, a failing python, one run.log line each time. |
| `mail-scan.test.ps1` | The scheduled job `engine/mail-scan.ps1` against a scratch home: no mailbox configured (`no-mailbox`), configured but no ledger, the kill switch, an unreadable mailbox (a code-only failure cause, no password or server text logged), `JOBPILOT_HOME`, and that it never sends mail or touches HTTP. The scan against a fake IMAP server is `test_mailbox_reader.py`. |
| `watchdog.test.ps1` | The scheduled job `engine/watchdog.ps1` against a scratch home: a fresh home alerts for every scheduled lane/job, all-but-one fresh alerts only for the stale one, a second pass does not re-alert (one alert per episode), a lane seen again then missed again re-alerts, the kill switch, the heartbeat file, and the optional heartbeat-url ping (off by default, fail recorded, bad URL never requested). |
| `pipeline-medic.test.ps1` | `engine/pipeline-medic.ps1`: deterministic log diagnosis with counts only — clean log, failure signatures (test-failure/timeout/rate-limit), secret pattern (exit 2, secret text in neither stdout nor the state file), destructive pattern, missing log (exit 3), and that it never retries/merges/posts/downloads. |
| `weekly-analytics.test.ps1` | The scheduled job `engine/weekly-analytics.ps1` against a scratch home: the report file, the one summary line, no ledger yet, a failing python, the Monday guard, the ledger left untouched. |
| `auth.test.ps1` | `engine/lib/auth.lib.ps1` with fake values: child-only token injection, the API-key refusal, the stand-down marker, and that no token text reaches disk or output. |
| `backend.test.ps1` | The backend switch (`free`, `max`, `gateway`; default `free`), model source classes and the lane policy (personal-data lanes local only), rotation, cooldowns, cross-backend fallback, the Claude model chain, the kill switch and the skip causes. |
| `blockers.test.ps1` | The needs-human digest: template, de-duplication, short privacy-safe messages, fail closed on a rate limit. |
| `census.test.ps1` | The startup census: a compact per-lane delta, the watermark that moves only on success, a rate limit stopping the launch. |
| `daycap.test.ps1` | The day cap: only real runs count; idle runs and skips do not; the owner's reset marker lasts one day. |
| `digest.test.ps1` | The daily digest: counts and reason words only, never an email or a URL, sent only with `-Send`. |
| `disk.test.ps1` | The free-disk floor, the output cap on watched files and the sentinel's history rule. |
| `e2e.test.ps1` | One job walked through the whole pipeline in a temporary home built by `init-home.ps1` from the templates, on a private copy of the checkout with `autoSubmit` on and a one-per-hour cap: discover (an injection-looking posting is quarantined), score (above the floor moves on, below it is skipped by code), tailor (the claims gate passes fact-true files and refuses an invented number), apply-run and verify, `apply_door.py --ready`, `submit-ready.ps1` with a fake submitter (submitted exactly once; a second run and a direct door call do not call it again; `engine-off.txt` and `apply-off.txt`; the cap), the weekly analytics over the result (one submitted job, ledger bytes untouched), and, for every lane of the fence, that the generated OpenCode and Claude configs reference only servers and tools the fence allows and grant no browser click, key-press, type or page-code tool. Stubbed: the model (the script sends the tool calls), the browser, the ATS click, `opencode`. |
| `fence-proof.test.ps1` | `engine/proof/fence-proof.ps1`: plan-only by default, a live run needs `-Live` and `-Backend`, and the counting rule on canned transcripts. |
| `fence.test.ps1` | `engine/lib/fence.lib.ps1`: deny parity between Claude and OpenCode, every write-flag spelling, per-lane scoping, no submit path in any allow list, hostile text cannot add a tool. Its matchers imitate the vendors' rules; the real proof is the live fence proof. |
| `gates-md.test.ps1` | The human view of `queue/gates.json` is generated, deterministic and never drifts from the data. |
| `gates-parity.test.ps1` | The PowerShell and Python gates loaders give the same verdict on every document of one shared table (with `tests/py/test_gates_parity.py`). |
| `gates-stale.test.ps1` | The read-only report of gate entries whose source file is gone or whose date is old. |
| `gates.test.ps1` | The `queue/gates.json` loader, validator and queries, and the hold rule. |
| `handover.test.ps1` | The handover loop: the next run's context from the latest note, the tail parser and its fall-back, a missing note not stopping the run. |
| `kill-switch.test.ps1` | `engine/kill-switch.ps1` writes and removes exactly the marker files and refuses any other name. |
| `launch-lane.test.ps1` | `engine/launch-lane.ps1` as a script, in dry-run, tick-only and guard-exit modes. |
| `launcher.test.ps1` | `engine/lib/launcher.lib.ps1`: brief reading, the NO WORK and STAND DOWN markers, the fixed flags, the whole guard order against a fake ledger and a fake session, and T16 (a personal-data lane never starts on a cloud model). |
| `lock.test.ps1` | The per-lane single-instance lock and the RAM floor with a bounded wait. |
| `mcp-wiring.test.ps1` | The generated MCP config for every lane and both backends, then every configured server started for real and probed. |
| `opencode-session.test.ps1` | The OpenCode adapter (`.ps1` and its `.sh` twin) against a stub `opencode`: source classes, failover, cooldowns, rotation, the permission map, the cost tripwire and the output cap. |
| `preflight.test.ps1` | The offline readiness check, with every probe injected. |
| `pull.test.ps1` | Pull-based work selection: order, named skips, the hold flag first, claim by age, idle without a model. |
| `qa.test.ps1` | The review lane: deterministic pre-checks first, the model's findings second, one verdict (SHIP, FIX-FIRST or RETHINK); the review never acts. |
| `queue.test.ps1` | The queue library: ledger rows, reads through an injected ledger, the discover cap, the prompt note. |
| `register-all.test.ps1` | One command registers every lane and job, never drifts from `register-task.ps1`, never enables unasked. |
| `register.test.ps1` | Scheduler registration: every plan says DISABLED, plan-only touches nothing, the shell variants never load or enable anything. |
| `reset-daycap.test.ps1` | The owner's day-cap reset writes exactly the marker the cap reads and never touches `run.log`. |
| `runlog.test.ps1` | `run.log`: one line per run, a closed status vocabulary, never retried, the failure note. |
| `scan-identifiers.test.ps1` | The identifier scan used by CI, with fixtures built at run time from fragments so the file passes its own scan. |
| `setup.test.ps1` | First-run machinery: `setup.ps1`, `setup.sh`, `engine/init-home.ps1`, `engine/start-browser.ps1` and the templates, with every probe injected and a temporary home and repo copy. **In motion**: setup was still being edited when this page was written. |
| `skill-gate.test.ps1` | Runs `tests/skill-gate.test.cjs` with `node --test` (the MCP and skill install gate). |
| `standing-loops.test.ps1` | The outcome watcher (record a confirmation once) and the daily readiness sweep. |
| `status.test.ps1` | `engine/status.ps1`: one read-only screen, with an injected ledger. |
| `submit-ready.test.ps1` | `engine/submit-ready.ps1` (the submit runner) against a fake Python and a stub snapshotter that play back scripted answers: the `-Max` cap, refusals, the plain-language no-submitter gate, the run budget (`stopped-by=budget`), the per-call time limits, and the snapshotter hook (skip on failure, `snapshot-unverified` without one). |
| `submit.test.ps1` | `engine/submit.ps1` against the real door and a fake submitter that records its arguments: the no-submitter refusal, the packet, a submitted call, an ambiguous call that is never retried, and the usage refusals. |
| `tick.test.ps1` | The tick: the world fingerprint, the one launch-or-skip decision, gate awareness, the one log line. |

## Python test files (`tests/py`)

| File | What it covers |
|---|---|
| `test_answer_cache.py` | The answer cache: a hit means no model call; the key ignores case, punctuation and spacing. |
| `test_apply_door.py` | The door: the order of checks, every refusal reason, the caps, the lock, the submitter hook contract and `submit-ambiguous`. |
| `test_build_packet.py` | The submit packet: the pinned form hash, a changed form refused, required values, the ledger URL and status, and files inside or outside the private home. |
| `test_greenhouse_submitter.py` | The Greenhouse submitter against a fake page: one click, the receipt and evidence, a live form that changed, a kill switch, a captcha, a job the door marked needs-human before calling it (#23), and no retry. |
| `test_ats_discover.py` | ATS discovery: de-duplication, the 429 stop, the per-run cap, closed postings, pacing (T11 to T14), and the preference-driven location filter with drop counts and the zero-yield signal (`test_18_*`). |
| `test_ats_boards.py` | Board-name check: one paced request per board, 429 stop, bad or duplicate names refused before any request, contact required in the user agent. |
| `test_claims_check.py` | The truthfulness gate for tailored output. |
| `test_evaluate.py` | The evaluation record, the floor and the exclusions (T15), model output parsing. |
| `test_field_mapper.py` | The label-regex mapper that fills standard fields without a model. |
| `test_followup_state.py` | The follow-up state machine: legal moves, the 0.7 confidence rule, the ghost sweep, drafts only (T17). |
| `test_gates_parity.py` | The Python side of the gates parity table (with `gates-parity.test.ps1`). |
| `test_ingest.py` | `ingest.screen_posting`: cleaning and quarantine of untrusted posting text. |
| `test_injection_scan.py` | The injection scanner and `sanitize`. |
| `test_ledger.py` | The ledger: statuses, claims, events, applications, the rule that a lane cannot set `submitted`. |
| `test_ledger_mcp.py` | The ledger MCP server: the per-lane tool matrix, ownership and hold checks, the claims gate on `mark_queued`, and the manual-apply route (a posting on a host the door would refuse is stored `needs-human`, #21). |
| `test_ledger_outcome.py` | `record-outcome`, the one sanctioned way to `submitted`, `confirmed` or `replied`. |
| `test_ledger_resolve.py` | Leaving a door-only status, and the owner's way out of a `submit-ambiguous` job. |
| `test_ledger_v4.py` | The v4 columns and tables: migration, evaluation, stage, drafts, snoozes. |
| `test_mcp_probe.py` | The helper that starts a configured MCP server and checks its handshake, against real and deliberately broken servers. |
| `test_mcp_stdio_profile.py` | MCP framing and the read-only profile server. |
| `test_miniyaml.py` | The small YAML reader: supported subset, refused input, round trip, and a differential check against PyYAML that is skipped when PyYAML is not installed. |
| `test_report.py` | The read-only funnel report and its HTML page. |
| `test_review_desk.py` | The review desk: list, snooze, answer, open, draft actions, and the localhost, Host and CSRF checks. |
| `test_aihawk_submitter.py` | The AIHawk bridge behind the door's submitter contract with a fake runner (what is refused before AIHawk is called, outcome to exit code, one attempt, a receipt every time, dry run, and that a dry run counts as filled only when AIHawk's trace shows a field entered), and the real door running the real bridge as a subprocess: with no `aihawk` installed it ends needs-human with a receipt and is never sent again. |
| `test_opencode_shim.py` | The OpenCode shim (loopback OpenAI-style endpoint over free OpenCode models run in the terminal) with a fake runner: the free-only guard (name and catalog price), the prompt and tool-call translation, rotation and cooldown by error kind, 503 when every model fails, loopback bind, and the `--backend claude` route (`claude -p` locked down, Claude-family ids only, a limit or a login problem named from stderr, the sign-in expiry warning ignored on a good call). No model is called; a real round trip is a separate, unproven-for-quality check (facts 8.12 to 8.13). |
| `test_submit_path_e2e.py` | Door, follow-up park, owner re-queue, re-validate, door again, with a fake submitter that counts clicks: nothing clicks twice for one posting. |
| `test_submitter_live_browser.py` | OPT-IN (`JOBPILOT_LIVE_BROWSER_TEST=1`, skipped otherwise incl. CI): the real CDP submitter against a real headless Edge/Chrome and a local HTTPS fake application page — fill, file upload, one click, submitted receipt with screenshot. Not a live-portal proof. |
| `test_mailbox_reader.py` | The read-only IMAP reader and mailbox MCP server against a fake connection: config and password-file handling, `readonly=True` and `BODY.PEEK[]` only (any mutating command fails), header and body parsing with attachments ignored, company-and-title matching (lookalike and reserved-TLD domains refused), a matched reply recorded once with no body stored, unmatched mail left as a body-free pending record, `mailbox_find_verification` returning no code and no link, the ghost sweep never ghosting a job with a reply and deferring on a missing or stale index, and the server advertising no tools without a config. |
| `test_model_eval.py` | The local-model eval harness (`engine/tools/model_eval.py`) against a fake transport: JSON extraction, fill scoring (trap fields and values from nowhere count as invented), tailor claim scoring (bad line or a number not in the cited line is unsupported), and the bar rule (an inventing model is barred from apply-run; a dead server is a recorded error). The live runs are in `docs/model-eval.md`. |
| `test_mailbox_wire.py` | Wire-protocol proof: real `imaplib` against a minimal local IMAP server (stdlib sockets). Asserts EXAMINE (read-only select), `BODY.PEEK[]` fetches, no STORE/COPY/MOVE/EXPUNGE/APPEND/DELETE on the wire, one matched reply recorded once with no body anywhere. Bypasses TLS/login, so a real provider remains CHECKPOINT 5M. |
| `test_unconfigured_servers.py` | The vault stand-in always stays empty; the mailbox stand-in stays empty only while unconfigured. |
| `test_validator.py` | The field validator: PASS or FAIL per field, gated answer keys, the classifier, `load_gates`. |

Helper files in the same folder are not tests: `gates_verdict.py` (the shared gates table) and `mcp_probe.py`.

## Not tested here

- **T18** (an OpenClaw front-end cannot read your home folder): not implemented. Nothing in this repo starts OpenClaw. `docs/OPENCLAW.md` says how to check it by hand.
- Anything that needs a real model, a real browser, a real job site, a real submitter command or a real scheduler. The fence proof (`engine/proof/fence-proof.ps1 -Live`) is the live check of the fence and needs you to run it.
- The `.sh` twins are checked for syntax and plan-only output (registration) or for their command text (the OpenCode adapter, `setup.sh`); no test runs one against a real machine. The Linux and macOS schedulers are never loaded.

## Add a test

A new check must be able to fail. Write it, watch it fail against the unchanged code, then make it pass.

### A PowerShell test

1. Create `tests/<name>.test.ps1`. The name must end in `.test.ps1` or the runner will not find it.
2. Start from this shape:

```powershell
#Requires -Version 7.0
# One line: what this file covers.
. (Join-Path $PSScriptRoot 'lib/check.ps1')
. Import-UnderTest (Join-Path $PSScriptRoot '../engine/lib/example.lib.ps1')   # note the dot: it must be dot-sourced
$tmp = New-TestScratch 'example'
try {
  Check 'what this proves, in plain words' { 1 + 1 } '2'
} finally { Remove-TestScratch $tmp }
Complete-Test
```

3. `Check <name> { <script> } <expected text>` runs the block and compares its output as text. A throw is a FAIL, not a crash. Zero checks is also a failure.
4. Use `New-TestScratch` for any file you write, and fake values only (`example.com`, made-up names). Never point a test at the real home folder or the network.
5. Run it: `pwsh -NoProfile -File tests/<name>.test.ps1`. Then run the whole suite once.

### A Python test

1. Create `tests/py/test_<name>.py`. The name must start with `test_`.
2. Put the engine folder on the path and subclass `unittest.TestCase`, as `tests/py/test_answer_cache.py` does. Use `tempfile.TemporaryDirectory` for any home folder.
3. Run it: `python -I -m unittest discover -s tests/py -t tests/py -p "test_<name>.py"`.

### Before you push

1. `pwsh -NoProfile -File run-all-tests.ps1` passes.
2. `pwsh -NoProfile -File scripts/scan-identifiers.ps1` finds nothing. Build any fixture that looks like a path, key or address from fragments at run time, as `tests/scan-identifiers.test.ps1` does.
3. If the test covers one of T1 to T18, update the table in `docs/WIRING-GUIDE.md` section 12 in the same change.
