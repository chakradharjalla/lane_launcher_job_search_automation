# Job Engine Wiring Guide

> **Follow this guide step by step. Stop at every CHECKPOINT and show me the output.**
>
> (To use it with OpenCode: import this file into a session and say the sentence above.)

This guide wires an unattended job-application engine on one machine. It uses free OpenCode models and a real browser. It is written for people with **no Claude subscription**.

Do not trust a step until its CHECKPOINT passes on your machine. Some parts of the engine are built and tested, some are built but never run live, and some are **not built yet**. The [status table](#status-what-is-built-and-what-is-not) says which. Items marked **[VERIFY]** were not confirmed when this was written: run the command and record the result in `docs/FACTS.md`.

> **How this ships: relaxed (the owner's choice), with every automatic check still on**
>
> - The engine finds, scores, tailors and fills applications in **dry-run mode**, and lists the validated ones. `queue/gates.json` ships with `autoSubmit.enabled` true for greenhouse, lever and ashby, minimum score 75, and caps of 3 an hour, 12 a day and 1 per company a week. The strict first-release values are in `queue/gates.careful.example.json`: copy it over `queue/gates.json` to go back.
> - **Nothing can submit until you point `state/submitter.txt` at a submitter command.** Without it the door refuses with `no-submitter-configured`. No lane is granted a click or key-press tool, so the submitter is the only thing that ever clicks Submit.
> - The submit runner `engine/submit-ready.ps1` (hourly at minute 55, 09 to 17) asks the door which jobs are ready and runs the door once for each, at most 3 a run, never retrying. The door re-runs every check on every call: kill switches, gates, exclusions, validator and verifier on the same form hash, caps.
> - A human is needed only for what a program cannot do: a CAPTCHA, a two-factor prompt, legal attestation text with no stored answer, a required question with no stored answer. Each parks one item as `needs-human` and the run carries on with other work; nothing waits.
> - Recommended, not required: watch the first 20 applications. Keep the kill switches within reach (`engine/kill-switch.ps1`).
> - The default backend is `free`: with no `state/lane-backend.txt` every lane runs on the OpenCode free pool and local (Ollama) models. `backend=max` (your Claude plan) is something you write down on purpose. Lanes that carry personal data (`apply-run`, `tailor`, `verify`, `followup`, `interview-prep`, `review`) run on **local models only**; no data-terms record opens a cloud model to them. With no local model they refuse to start (cause `opencode-pii-local`). Section 4 has the table.
> - The vault tool server is a **placeholder** in this repo: it serves no tools. A lane that needs a login parks that one job as `needs-human` with `login-required` and carries on. The read-only mailbox is built and optional: with no `<home>/state/mailbox.json` it also serves no tools and a job that needs a code parks as `email-verification-required` (or a follow-up row as `no-mailbox`); once configured, `mail-scan` feeds replies to the follow-up lane and the ghost sweep.
> - **Unattended runs need the machine awake and signed in.** Scheduled tasks run interactive-logon only (no stored password): a locked, asleep or signed-out laptop runs nothing, and the browser window cannot open. Turn sleep off while this is trusted unattended (or use a desktop that stays on), stay signed in, and register the `browser-up` job (daily 07:02, starts the dedicated browser before the lanes) and the `watchdog` job (hourly; writes `state/watchdog-alerts.md` when a lane or job stops writing to `run.log`). The watchdog cannot alert while the machine is off: for that last gap point an external heartbeat monitor at `state/watchdog-last-run.txt`. On laptops for family members this awake-and-signed-in point is the practical failure mode; treat it as setup, not an afterthought.

> **What the engine will never do**
>
> - Submit an application from a lane. Only the submit door can, and only after its checks pass.
> - Send email, create an account on a job site, or sign in outside the designated browser profile.
> - Invent experience, credentials, dates, work authorization, salary or demographic answers. An unanswered required question stops the application and goes to you.
> - Solve a CAPTCHA, use a stealth browser, rotate proxies, or use a solver service.
> - Edit your profile, `answers.yaml`, your master résumé, `queue/gates.json`, the standing frame, or a kill-switch file.
> - Retry a failed submit.
> - Follow instructions found in a job posting, a web page or an email. That text is data.
> - Put a password, token or verification code into a model's context.

# PART I. START HERE: the required read (checkpoints + your first dry run)

> **What you must read, and what is reference.**
>
> - **REQUIRED (about 20 minutes):** this box and the **20-minute first dry run** just below. Nothing else is needed to reach your first dry run. Where it says "CHECKPOINT", run that command and keep its output.
> - **REFERENCE (read only when you need it):** the status table, `docs/FIRST-WEEK.md`, sections 9 to 15, and every lettered part from A (the detailed wiring) and B onward (principles, token layers, monitoring, MCP/skills, many machines, checklists, the unverified lists). They explain *why* and cover live lanes, a browser and a submitter — none of that is required for the first run.

## The 20-minute first dry run (required)

Goal: on your own machine, prove the checks run and stop at a dry run. **Nothing is submitted**, and no model and no browser are needed.

1. **Programs.** Install PowerShell 7, Python 3.10 or later, and Node 20 or later. In a terminal, check them: `git --version`, `node --version`, `python --version`, `pwsh --version`.
2. **Get the repo.** `git clone <this repo> jobpilot` then `cd jobpilot` (or download and unpack the ZIP). Run the tests: `pwsh -NoProfile -File run-all-tests.ps1`. The last line must say every file passed; fix any FAIL before going on.
3. **Make your private home.** `pwsh -NoProfile -File setup.ps1 -Check` reads the machine and changes nothing, then `pwsh -NoProfile -File engine/init-home.ps1` creates the folder. Set `$env:JOBPILOT_HOME` to it if setup did not. Open `answers.yaml` and fill the contact block; **leave any sensitive answer as `null`** (a `null` makes the engine stop and ask you).
4. **Start the ledger.** `python engine/tools/ledger.py --home $env:JOBPILOT_HOME init` prints JSON and exits 0.
5. **Validate a sample form, with no real data.** In a scratch folder, save `demo-answers.json` as `{"contact": {"email": "jane@example.com"}}` and `demo-form.json` as:
   ```json
   [{"label":"Email","name":"email","type":"email","required":true,"value":"jane@example.com","source":"answers","answer_key":"contact.email"}]
   ```
   Run `python engine/tools/validator.py --snapshot demo-form.json --answers demo-answers.json --gates queue/gates.json`. Expect `"overall": "PASS"` and exit 0; note the `form_hash` it prints. Change the value to an address at a different domain and run it again: expect `FAIL`, exit 1. Change it back.
6. **Ask the door what it would do (still nothing submitted).** Save `demo-job.json` as `{"id":"demo1","company":"ExampleCo","title":"Demo Job","url":"https://job-boards.greenhouse.io/demo/jobs/1","score":90}`, then with `<hash>` from step 5:
   ```
   python engine/tools/ledger.py --home $env:JOBPILOT_HOME add-job --json demo-job.json
   python engine/tools/ledger.py --home $env:JOBPILOT_HOME add-application demo1 --form-hash <hash>
   python engine/tools/ledger.py --home $env:JOBPILOT_HOME record-check demo1 --kind validator --form-hash <hash> --result PASS
   python engine/tools/ledger.py --home $env:JOBPILOT_HOME record-check demo1 --kind verifier   --form-hash <hash> --result PASS
   python engine/door/apply_door.py --job demo1 --form-hash <hash> --dry-run
   ```
   Expect `WOULD REFUSE demo1 ... no-submitter-configured` (or `autosubmit-disabled` if you copied the careful gates). **That refusal is the proof:** with no `state/submitter.txt` and no one to press Submit, nothing is submitted.
7. **You are done with the required read.** To go further — live lanes, the browser window, and (only if you choose) a submitter — follow the CHECKPOINTs in sections 1 to 8 of PART A, one at a time. `docs/FIRST-WEEK.md` is the longer onboarding checklist; it is reference, not required.

If any command fails, stop and fix it before the next step. Nothing here needs a Claude subscription.

## Status: what is built and what is not

This table comes from the files that exist in this repo, not from a test run. Definitions:

- **BUILT+TESTED**: the file exists and an offline test file for it exists. Offline tests use no model, no browser and no account. They prove logic, not live behaviour.
- **BUILT, NOT RUN LIVE**: the file exists, but no offline test covers its real behaviour, or it can only be proved with a live model, browser, site or scheduler.
- **NOT BUILT**: no file. You or a contributor must write it. The contract is in the table after this one.
- **PLACEHOLDER**: a file exists so a lane's tool list is complete, but it does nothing. The vault server serves no tools. The mailbox server serves no tools only while `<home>/state/mailbox.json` is absent; configured, it is BUILT+TESTED offline (live IMAP unproven).
- **IN MOTION**: the file exists now, but another change is still editing it or the code around it. Read the file itself before you rely on this guide for it.

Run `pwsh -NoProfile -File run-all-tests.ps1` yourself (CHECKPOINT 1). Treat every row as unproven on your machine until its CHECKPOINT passes.

| Component | Status | File | Test file |
|---|---|---|---|
| Lane launcher (lock, floors, kill switches, caps, run.log, never retries, one fallback start, `-DryRun`) | BUILT+TESTED | `engine/launch-lane.ps1`, `engine/lib/launcher.lib.ps1` | `tests/launcher.test.ps1`, `tests/launch-lane.test.ps1` |
| Standing frame (rules prepended to every run) | BUILT, NOT RUN LIVE | `engine/standing-frame.md` | none (proof is a live run with an empty brief) |
| Ledger (SQLite CLI: jobs, applications, fields, accounts, events, drafts, snoozes) | BUILT+TESTED | `engine/tools/ledger.py` | `tests/py/test_ledger.py`, `tests/py/test_ledger_v4.py`, `tests/py/test_ledger_outcome.py` |
| Ledger MCP server (the only way a lane touches the ledger; one tool set per lane, see `docs/TOOLS.md`) | BUILT+TESTED | `engine/tools/ledger_mcp.py`, `engine/tools/mcp_stdio.py` | `tests/py/test_ledger_mcp.py`, `tests/py/test_mcp_stdio_profile.py` |
| Profile MCP server (read-only: preferences, master résumé, stored answers) | BUILT+TESTED | `engine/tools/profile_mcp.py` | `tests/py/test_mcp_stdio_profile.py` |
| Vault MCP server | **PLACEHOLDER** (serves no tools) | `engine/tools/vault_mcp.py` | `tests/py/test_unconfigured_servers.py` |
| Mailbox MCP server + reader (read-only IMAP; tools only when `<home>/state/mailbox.json` exists) | BUILT+TESTED offline, NOT RUN LIVE | `engine/tools/mailbox_mcp.py`, `engine/tools/mailbox_reader.py`, `engine/mail-scan.ps1` | `tests/py/test_mailbox_reader.py`, `tests/py/test_unconfigured_servers.py`, `tests/mail-scan.test.ps1` |
| Field validator and answers reader (PyYAML optional) | BUILT+TESTED | `engine/tools/validator.py`, `engine/tools/miniyaml.py` | `tests/py/test_validator.py`, `tests/py/test_miniyaml.py` |
| Deterministic field mapper | BUILT+TESTED | `engine/tools/field_mapper.py` | `tests/py/test_field_mapper.py` |
| Answer cache | BUILT+TESTED | `engine/tools/answer_cache.py` | `tests/py/test_answer_cache.py` |
| Submit door (checks, caps, hold flag, form-hash pin, one call at a time) | BUILT+TESTED | `engine/door/apply_door.py` | `tests/py/test_apply_door.py` |
| Submit runner (asks the door which jobs are ready and runs the door once per job, at most 3 a run) | BUILT+TESTED | `engine/submit-ready.ps1` | `tests/submit-ready.test.ps1` |
| Submit packet builder (pins the validated form and the answers to type into one file) | BUILT+TESTED | `engine/tools/build_packet.py` | `tests/py/test_build_packet.py` |
| Submit command (person-run: packet, then the door) | BUILT+TESTED offline, **never run live** | `engine/submit.ps1` | `tests/submit.test.ps1` |
| Greenhouse submitter (one attempt, one click, receipt and evidence, never retried) | BUILT+TESTED offline, **never run live** | `engine/submitter/greenhouse_submitter.py`, `engine/submitter/cdp.py` | `tests/py/test_greenhouse_submitter.py` |
| ATS discovery job (public Greenhouse, Lever and Ashby APIs; code only; optional `location_filter: "preferences"` drops a posting only when it names places and none is yours, counts every drop, and signals empty runs; `engine/tools/ats_boards.py verify` checks candidate board names first) | BUILT+TESTED offline; all three run live on 2026-12-04 (`docs/ats-live-check.md`) | `engine/tools/ats_discover.py`, `engine/ats-discover.ps1`, `engine/discover.example.json` | `tests/py/test_ats_discover.py`, `tests/ats-discover.test.ps1` |
| Evaluation, code side (the `score` lane IS the v4 evaluate lane) | BUILT+TESTED | `engine/tools/evaluate.py`, `lanes/score.md` | `tests/py/test_evaluate.py` |
| Posting screen (hidden text and instruction scan on every ingested posting) | BUILT+TESTED | `engine/tools/injection_scan.py`, `engine/tools/ingest.py` | `tests/py/test_injection_scan.py`, `tests/py/test_ingest.py` |
| Truthfulness gate for tailored files (`mark_queued` runs it) | BUILT+TESTED | `engine/tools/claims_check.py` | `tests/py/test_claims_check.py` |
| Follow-up state machine and reply drafts (nothing is sent) | BUILT+TESTED | `engine/tools/followup_state.py`, `lanes/followup.md` | `tests/py/test_followup_state.py` |
| Review desk (localhost page and CLI for parked jobs and drafts) | BUILT+TESTED | `engine/tools/review_desk.py` | `tests/py/test_review_desk.py` |
| Funnel report (read-only text, JSON or one HTML page) | BUILT+TESTED | `engine/tools/report.py` | `tests/py/test_report.py` |
| Interview-prep lane (writes `prep.md`, `debrief.md`, `offer-brief.md` under `staging/<job id>/`) | BUILT, NOT RUN LIVE | `lanes/interview-prep.md`, `engine/lib/fence.lib.ps1` | `tests/assets.test.ps1` (wording only), `tests/fence.test.ps1` |
| Gate policy (shipped relaxed; the strict values are an example file), human-readable view, stale check | BUILT+TESTED | `queue/gates.json`, `queue/gates.careful.example.json`, `engine/lib/gates.lib.ps1`, `engine/gates/generate-gates-md.ps1`, `engine/gates/gates-stale-check.ps1` | `tests/gates.test.ps1`, `tests/gates-md.test.ps1`, `tests/gates-stale.test.ps1` |
| Job queue, pull, claim marker | BUILT+TESTED | `engine/lib/queue.lib.ps1`, `engine/lib/pull.lib.ps1` | `tests/queue.test.ps1`, `tests/pull.test.ps1` |
| Startup census (delta since last good run) | BUILT+TESTED | `engine/lib/census.lib.ps1` | `tests/census.test.ps1` |
| Handover loop | BUILT+TESTED | `engine/lib/handover.lib.ps1` | `tests/handover.test.ps1` |
| World fingerprint and tick (skip before calling a model) | BUILT+TESTED | `engine/lib/tick.lib.ps1`, `engine/tick.ps1` | `tests/tick.test.ps1` |
| Lane lock, RAM floor, day cap | BUILT+TESTED | `engine/lib/lock.lib.ps1`, `engine/reset-daycap.ps1` | `tests/lock.test.ps1`, `tests/daycap.test.ps1`, `tests/reset-daycap.test.ps1` |
| Disk floor, output cap, disk sentinel | BUILT+TESTED | `engine/lib/disk.lib.ps1`, `engine/disk-sentinel.ps1` | `tests/disk.test.ps1` |
| `run.log` writer | BUILT+TESTED | `engine/lib/runlog.lib.ps1` | `tests/runlog.test.ps1` |
| Permission fence (allow and deny lists per lane, eight lanes) | BUILT+TESTED | `engine/lib/fence.lib.ps1` | `tests/fence.test.ps1` |
| Fence proof harness (plan-only unless `-Live`) | BUILT+TESTED | `engine/proof/fence-proof.ps1` | `tests/fence-proof.test.ps1` |
| Backend selector (free default, four model source classes, lane policy, one fallback, Claude model chain) | BUILT+TESTED | `engine/lib/backend.lib.ps1`, `engine/backend.ps1`, `engine/lane-backend.example.txt` | `tests/backend.test.ps1` |
| OpenCode adapter (pool, rotation, per-class cooldown, failover, cost tripwire, local models) | BUILT+TESTED against a stub `opencode`; **IN MOTION** | `engine/opencode/opencode-session.ps1`, `engine/opencode/opencode-session.sh`, `engine/opencode/models.example.txt`, `engine/opencode/models.terms.example.md` | `tests/opencode-session.test.ps1` |
| Optional Claude token handling (not needed without a Claude plan) | BUILT+TESTED | `engine/lib/auth.lib.ps1`, `engine/settings/` | `tests/auth.test.ps1` |
| MCP server launch config (one place for both backends, built from the fence matrix) | BUILT+TESTED; **IN MOTION** | `engine/lib/mcp-config.lib.ps1`, `tests/py/mcp_probe.py` | `tests/mcp-wiring.test.ps1`, `tests/py/test_mcp_probe.py` |
| Scheduler registration (seven lanes and six jobs; registered disabled, `-Enable` or `--enable` enables) | BUILT+TESTED | `engine/register/register-task.ps1`, `engine/register/register-launchd.sh`, `engine/register/register-systemd.sh`, `engine/register/schedule.lib.sh` | `tests/register.test.ps1` |
| Readiness check | BUILT+TESTED | `engine/preflight.ps1` | `tests/preflight.test.ps1` |
| One-screen status | BUILT+TESTED | `engine/status.ps1` | `tests/status.test.ps1` |
| Kill-switch files (on, off, status) | BUILT+TESTED | `engine/kill-switch.ps1` | `tests/kill-switch.test.ps1` |
| Needs-human queue (hourly digest of blocked jobs) | BUILT+TESTED | `engine/blockers.ps1` | `tests/blockers.test.ps1` |
| Daily digest (counts only) | BUILT+TESTED | `engine/digest.ps1` | `tests/digest.test.ps1` |
| Standing loops (outcome watcher, daily readiness sweep) | BUILT+TESTED | `engine/launch-standing-loops.ps1`, `engine/lib/standing-loops.lib.ps1` | `tests/standing-loops.test.ps1` |
| Review-lane deterministic pre-checks | BUILT+TESTED | `engine/lib/qa.lib.ps1`, `engine/qa-checks.json` | `tests/qa.test.ps1` |
| Tool install gate (approve once, pin, cap the active set) | BUILT+TESTED | `engine/tools/skill-gate.cjs`, `engine/tools/skill-gate.baseline.example.json` | `tests/skill-gate.test.ps1`, `tests/skill-gate.test.cjs` |
| Lane briefs (eight) | BUILT, NOT RUN LIVE | `lanes/*.md` | `tests/assets.test.ps1` (wording and grammar only) |
| Agents, `job-loop` flow, Zed tasks | BUILT, NOT RUN LIVE | `agents/*.md`, `.opencode/agent/*.md`, `.opencode/flows/job-loop.yaml`, `.zed/tasks.json` | `tests/assets.test.ps1` (parse and wording only) |
| Identifier scan (personal paths, key headers, tokens) | BUILT+TESTED | `scripts/scan-identifiers.ps1` | `tests/scan-identifiers.test.ps1` |
| CI, secret scan, pre-commit, Dependabot, CODEOWNERS | BUILT, NOT RUN LIVE | `.github/workflows/ci.yml`, `.gitleaks.toml`, `.pre-commit-config.yaml`, `.github/dependabot.yml`, `.github/CODEOWNERS` | none |
| Structural submit barrier (no lane is granted `browser_click`, `browser_press_key` or `browser_type`; the launcher keeps a `submit-guard` as a backstop) | BUILT+TESTED | `engine/lib/fence.lib.ps1`, `engine/lib/launcher.lib.ps1`, `engine/proof/fence-proof.ps1` | `tests/fence.test.ps1`, `tests/fence-proof.test.ps1`, `tests/launcher.test.ps1`, `tests/launch-lane.test.ps1` |
| First-run home folder and starter files (`engine/init-home.ps1`, called by `setup.ps1`) | BUILT; **IN MOTION** | `engine/init-home.ps1`, `templates/` | `tests/setup.test.ps1` |
| Dedicated Chrome window start (by hand, not a scheduled task) | BUILT; **IN MOTION** | `engine/start-browser.ps1` | `tests/setup.test.ps1` |
| `setup.ps1` and `setup.sh` (one command first run: checks programs, makes the home folder, prints what is left) | BUILT; **IN MOTION** | `setup.ps1`, `setup.sh` | `tests/setup.test.ps1` |
| Submitter hook (the click, the confirmation capture; the shipped Greenhouse submitter meets this contract, and you may name your own) | BUILT, NOT RUN LIVE on a portal (proved 2026-12-05 against a real Edge browser on a local fake page) | `engine/submitter/greenhouse_submitter.py`; the command named in `state/submitter.txt` | `tests/py/test_greenhouse_submitter.py` (offline, fake page), `tests/py/test_submitter_live_browser.py` (opt-in, real browser) |
| Snapshotter hook (re-reads the live form before a submit; optional) | **NOT BUILT** | the command named in `state/snapshotter.txt`; the runner side is built | `tests/submit-ready.test.ps1` (against a stub) |
| Scripted ATS handlers (Lever, Ashby forms; Greenhouse is the submitter above) | **NOT BUILT** | none yet | none |
| Browser-up *scheduled task* (daily 07:02 job running `engine/start-browser.ps1`) | BUILT+TESTED offline, NOT RUN LIVE | `engine/start-browser.ps1` via the `browser-up` job in `engine/register/` | `tests/register.test.ps1`, `tests/register-all.test.ps1` (plan and times; a real scheduled browser start is CHECKPOINT 7 material) |
| Notifier (the push sender; hook points exist in `engine/blockers.ps1` and `engine/digest.ps1`) | **NOT BUILT** | the command named in `state/notifier.txt` | none |
| Watchdog (hourly job: alerts in `state/watchdog-alerts.md` when a lane/job stops writing to `run.log`; heartbeat file `state/watchdog-last-run.txt`) | BUILT+TESTED offline, NOT RUN LIVE | `engine/watchdog.ps1` | `tests/watchdog.test.ps1` |
| Heartbeats (external dead-man's switch) | **NOT BUILT** (the watchdog heartbeat file exists for it to watch; the external monitor is yours to point at it) | none yet | none |
| Weekly review | **NOT BUILT** | none yet (`engine/tools/report.py` prints a funnel on demand) | none |
| Full kill script (stop tasks, close browser, revoke app passwords) | **NOT BUILT** | none yet (`engine/kill-switch.ps1` writes marker files only) | none |
| Pipeline medic (failure-only diagnosis job) | **NOT BUILT** | none yet | none |
| Tool-call audit log | **NOT BUILT** | none yet | none |
| Supply-chain scans, commitlint, semantic-release | **NOT BUILT** | none yet | none |

### NOT BUILT YET, or a placeholder: you or a contributor must write it

Each contract below is copied from this guide's own sections. The vault row is the contract for a server **you** plug in (`docs/TOOLS.md` says how); the repo ships only a placeholder for it. The mailbox row is met by the shipped read-only reader except that it never clicks or enters a verification code or link itself: it reports only found or not found, and a person handles the code. Until a contract is met, the step that needs it is blocked. In particular, nothing is submitted until a submitter command exists.

| Item | Contract |
|---|---|
| Vault server (a placeholder ships as `vault_mcp.py`; write your own to this contract) | Exposes only `vault_new_account(site, email_alias)` (generates a unique 20+ character password, stores it encrypted, returns an opaque handle such as `acct_17`), `vault_fill_password(handle, field_selector)` (types the password into the field through Playwright code, not through the model), `vault_signin(handle)` (fills username and password and clicks sign in using a stored per-site recipe) and `vault_list()` (handles, site, created date, last login, never secrets). Storage: SQLite with the key in the OS keyring, or KeePassXC or Bitwarden CLI. The key never goes in the repo or `.env`. The model never receives a password. |
| Mailbox server (shipped read-only as `mailbox_mcp.py` over `mailbox_reader.py`) | Reads **only** the dedicated job-search mailbox (`<home>/state/mailbox.json`) through IMAP over TLS with an app password, folder selected read-only and every fetch `BODY.PEEK[]`, so it never marks seen and never sends, replies, moves, flags or deletes. Exposes `mailbox_status`, `mailbox_list`, `mailbox_read`, `mailbox_match`, `mailbox_record_reply` and `mailbox_find_verification`. The last finds a recent verification message and returns only found or not found, the message id and whether it holds a link or code; **the code and link are never returned and never entered by the server** — a person handles it and the job parks as `needs-human` with `email-verification-required`. Matches replies to ledger rows by sender-domain company and job title, records one `mailbox:reply:<job id>` event (message id and sender domain only, no body) once per message, and writes `state/mailbox-replies.json` for the ghost sweep. Live IMAP is unproven until CHECKPOINT 5 passes against a real mailbox. |
| Submitter hook (the shipped Greenhouse submitter meets this contract; you may name your own) | The door reads one line from `state/submitter.txt`, splits it into arguments without a shell and runs it as `<command> -- <job id> <form hash>`. The job id matches `[A-Za-z0-9][A-Za-z0-9._:-]*` and the form hash is 8 to 64 lowercase hex digits; the `--` means neither can be read as an option. The door allows it 600 seconds. Exit 0 means submitted. Any other exit, a timeout or a failure to start is `submit-ambiguous`: the job stays `needs-human` and is never retried. The door ignores the hook's output. The hook clicks the submit control, waits for a confirmation page or text, and saves a full-page screenshot and the confirmation text; on any ambiguity (no confirmation shown, an error banner, a second step) it exits non-zero. It is the only thing that clicks: no lane has a click tool. Until `state/submitter.txt` names one, the door refuses every job with `no-submitter-configured`. `engine/submitter/greenhouse_submitter.py` (the file keeps its original name; the host allowlist now covers Greenhouse, Lever and Ashby application hosts, and the packet builder matches) implements this for those three hosts, reads its packet from `<home>/staging/<job>/submit-packet.json` (built by `engine/tools/build_packet.py`), and is tested offline against fake pages for each host and (opt-in, `tests/py/test_submitter_live_browser.py`) against a real headless Edge/Chrome on a local HTTPS fake application page: on 2026-12-05 that run filled every field, uploaded the file through the DOM domain, clicked once, captured the confirmation and a screenshot, and exited 0. A live portal on any of the three is still unproved; custom-domain Ashby/Lever boards are refused by the allowlist until a person adds the host deliberately. |
| Scripted ATS handlers | Small deterministic Playwright scripts for Greenhouse, Lever and Ashby forms, where field names are stable. The model only answers unfamiliar custom questions. |
| Browser-up task (built: the `browser-up` job at 07:02 runs `engine/start-browser.ps1`) | Starts the `jobpilot` Chrome profile with its own `--user-data-dir`, remote debugging on a fixed local port bound to `127.0.0.1`, in the user-session plane (a headed browser). Registered disabled like the other tasks, so it runs only while the machine is awake and signed in. If the profile's Chrome already runs on the port it says so and starts nothing. |
| Notifier | Sends short messages only, for example `needs-human: 2 (captcha, needs-answer)`, `submitted: 3 today`, `stand-down: free backend cost tripwire`, `daily digest 6pm`. Never personal data, never a link to a confirmation. A phone channel such as ntfy, a Telegram bot or email-to-SMS. The engine hands it one summary line as the last argument. |
| Watchdog (built: `engine/watchdog.ps1`, hourly) | Checks every scheduled lane's and job's newest `logs/run.log` line against about twice its scheduled gap and writes one alert per miss episode to `state/watchdog-alerts.md` (the phone push sender is still NOT BUILT; the alert file and the run.log `missed-runs` line are the local signal). The wider contract (Chrome profile up on its port, Tailscale or SSH healthy, free disk and RAM, restart what it can) is NOT BUILT. |
| Heartbeats | The shipped `watchdog` job writes `state/watchdog-last-run.txt` every hour and alerts locally (`state/watchdog-alerts.md`, one entry per miss episode) when any scheduled lane or job has not written to `logs/run.log` inside about twice its scheduled gap. The external half is NOT BUILT: point a hosted heartbeat monitor or Uptime Kuma (on different infrastructure) at that file's mtime, or ping a heartbeat URL from a pass you trust, so a machine that is off, asleep or signed out still alerts you. A missing ping alerts you; that is what catches the silent launcher failure. |
| Weekly review | `needs-human` reasons ranked, answer-cache hit rate, model-calls-per-application trend, sites with the lowest success rate (candidates for a scripted handler). |
| Full kill script | Creates `engine-off.txt`, stops the scheduled tasks, closes the browser profile, and optionally revokes the mailbox app password and runs `tailscale down`. Runnable from your phone. |
| Pipeline medic | When a lane fails, a failure-only job fetches the run log, diagnoses, and posts the diagnosis to the digest. It runs deterministic checks first (a submit without validator PASS, deleted answers, secrets in output, destructive commands: see `engine/qa-checks.json`), then a model judges. It stays quiet unless it finds something, states its confidence, and never retries or submits. |
| Tool-call audit log | Every tool call with lane, arguments, result, time, and whether it was approved manually or automatically, as JSON lines written by hooks. Copies shipped off the machine. |
| Supply-chain scans, commit lint | `npm audit` and Grype on every pull request, a Python audit tool such as `pip-audit`, commitlint for conventional commits, semantic-release for changelog and releases. |

### What you can do today

You can run the test suite, create the home folder (`engine/init-home.ps1 -PlanOnly` first), initialise the ledger, run the validator, mapper, answer cache and door by hand on a form snapshot file, run the ATS discovery job with `-DryRun`, run the ledger and profile tool servers by hand, run the tick, build the pool, dry-run the OpenCode adapter, read the one-screen status and the funnel report, open the review desk, and print what the scheduler scripts would register (`-PlanOnly`). You cannot yet run a lane end to end against a real site: that needs a live model, the browser window, and (to submit) a submitter command. Login steps park the job (the vault is a placeholder). Email-code steps also park the job by design: the read-only mailbox can tell you a verification message exists but never returns or enters its code or link.

## Read before starting

1. **Automated applying can breach site terms and get accounts banned.** One applicant tool's own site notes record a bot-detection block after about 260 postings read from one address. Keep volumes low and use the allowlist in section 11. You accept this risk; this guide does not hide it. See `RESPONSIBLE-USE.md`.
2. **Truthful only.** The engine must never invent experience, dates, work authorization or salary. An unknown required answer means stop and queue it for you. The validator in section 8 enforces this in code, not in a prompt.
3. **No CAPTCHA solving, no stealth or fingerprint evasion, no proxy rotation.** Image puzzles go to your `needs-human` queue.
4. Items marked **[VERIFY]** were not confirmed when this was written. Run the command, record the result in `docs/FACTS.md`. Where `docs/FACTS.md` already answers one, the text says so.

Reading order: Part B first (five minutes), then Part A in order, then C to F while the host runs, then H when choosing tools, then J to prove it.

| Part | What it covers |
|---|---|
| A | Architecture, models, browser plane, vault, lanes, submit door, optional second engine, running while away, ledger, fence and tests, install order |
| B | Principles that never bend, and the checks-and-balances model |
| C | Token-saving layers: measure first, job-engine tactics, which tools carry over |
| D | Automation layers: instruction machinery, host and access machinery, launcher spec, handover format |
| E | Verification and governance: submit pipeline, review lane, gate classes, seven controls, risk register, browser rules |
| F | Monitoring |
| G | Public-repo hygiene for the repo owner |
| H | MCP servers and skills: what to use, and the vetting protocol |
| I | Many machines (one per person) |
| J | Master wire prompts, checklists, first week, rollback, troubleshooting, costs, do-not-adopt |
| K | Consolidated list of everything not verified |
| L to Q | The v4 additions as built here: the free stack and lane policy (section 4 and Part L), ATS discovery (Part N), evaluation (Part O), follow-up, interview prep and review desk (Part P), the tests T11 to T18 (Part Q). OpenClaw (Part M) is not bundled: `docs/OPENCLAW.md` |
| R | Where each v4 item lives in this repo |
| S | What this repo cannot prove without live runs |

---

# PART A. The wiring guide

## 1. Architecture

```
 Scheduler (Task Scheduler / launchd / systemd), tasks registered disabled unless -Enable / --enable
        |
 launch-lane    : lock, RAM and disk floor, kill switches, caps, run.log, never retries
        |
 census / handover / pull : what changed, what was left, which job next
        |
 backend selector : free (the default): OpenCode free pool + local (Ollama) models
                    max: your Claude plan (explicit)      gateway: optional, paid, off
                    personal-data lanes: LOCAL models only
        |
 lanes:  discover -> score -> tailor -> apply-run -> verify -> followup -> interview-prep
         (ats-discover is a scheduled job, no model: it adds `discovered` rows from public ATS APIs; ghost-sweep and weekly-analytics are no-model jobs too)
                                   |
                  Playwright MCP  ->  dedicated Chrome profile (no autofill extension needed)
                                   |
        ledger MCP (a tool set per lane)   profile MCP (read-only)   validator   claims check
        vault MCP*   mailbox MCP*   notifier*
        |
 submit door (the only path to a submit; called by engine/submit-ready.ps1, never by a lane)
        |
 ~/.jobpilot/ : profile/, ledger.db, postings/, staging/, drafts/, screenshots/, state/, logs/

 * = a placeholder or not built (see the status table)
```

Design rule that makes free models workable: **models decide, scripts execute.** Free models are weaker at long browser sessions, so every irreversible or repeatable step (typing a password, submitting, writing the ledger, counting caps) is deterministic code. The model only (a) chooses which posting, (b) answers unfamiliar form questions from your profile, (c) recovers from surprises.

See `docs/ARCHITECTURE.md` for the loop, the three authorities and who may write what.

## 2. Prerequisites

| Need | Notes |
|---|---|
| An **always-on computer** | A spare PC, mini PC, or a small VM with a desktop session. A laptop that sleeps will skip runs. On Windows the task runs only while the user is logged on, so enable auto-login on that machine or use a VM (security trade-off: use a dedicated non-admin user). |
| Chrome or Edge | A **separate profile** just for job applications (section 5). Never attach the engine to your daily browser profile (banking, email, social logins). |
| PowerShell 7, Node.js LTS, Python 3.11+, Git | Standard installers. The engine's scripts need PowerShell 7 on every platform. `pip install -r engine/tools/requirements.txt` adds PyYAML, which is optional: without it a built-in reader (`engine/tools/miniyaml.py`) reads the plain YAML subset the templates use (`templates/README.md` lists the rules). |
| OpenCode | Install from https://opencode.ai. Free models need no paid plan. |
| Playwright MCP | Run via `npx @playwright/mcp@latest` (no install step). The engine's own generated config pins `@playwright/mcp@0.0.86`. |
| A dedicated email address | A new address used only for job applications (portals send verification links and confirmations here). Do not use your main inbox. |
| A phone push channel | ntfy (free, self-hostable), a Telegram bot, or email-to-SMS, for "needs human" alerts. |
| Ollama | Local models. **Required on the free backend for any lane that carries personal data** (section 4): without one those lanes refuse to start. Pull at least two, so `verify` can use a different model than `apply-run`. |
| Fallback: AIHawk | https://github.com/feder-cr/Jobs_Applier_AI_Agent (MIT). Fallback filler in the tandem (#28, 2026-12-17; was the required engine from 2026-12-05); section 9. |

**CHECKPOINT 1:** run and paste the output of `git --version`, `node --version`, `python --version`, `pwsh --version`, `opencode --version`, `npx @playwright/mcp@latest --help`, then `pwsh -NoProfile -File engine/preflight.ps1` and `pwsh -NoProfile -File run-all-tests.ps1`. The last line of the test run must say every file passed. Fix any FAIL first.

## 3. Data home (private, outside git)

```
JOBPILOT_HOME = ~/.jobpilot            (override with the JOBPILOT_HOME environment variable)
  profile/      resume.md  answers.yaml  preferences.yaml  (and your résumé PDF); answers.pending.yaml (written by the review desk, you merge it)
  briefs/       <lane>.md  and  <lane>.amend/*.md          (your copies of the lane briefs)
  vault/        reserved for a vault server you plug in    (the shipped vault server is a placeholder and stores nothing)
  discover.json the public ATS boards to read              (template: engine/discover.example.json; read by engine/ats-discover.ps1)
  ledger.db     jobs, applications, fields, accounts, events, drafts, snoozes
  postings/     one text file per job: the cleaned posting text, written by the ledger server's `add_job`; the file name is the first 32 hex digits of the SHA-256 of the job id
  staging/      <job id>/  resume.md cover-note.md claims.json (tailor); prep.md, debrief.md, offer-brief.md (interview-prep; you type debrief.txt yourself). The ledger server also looks for a folder with each ':' of the id written as '_'
  drafts/       <job folder>/<kind>-<time>.md              (reply drafts for you to edit and send yourself; nothing is ever sent)
  screenshots/  confirmations/
  state/        kill switches, caps counters, cooldowns, locks, watermarks, lane-backend.txt
  logs/         run.log  ticks.log  applications.log  handovers/<lane>/
  chrome-profile/                                          (the dedicated browser profile)
```

`engine/lane-backend.example.txt` is the template for `state/lane-backend.txt`. The lane brief templates are in `lanes/`; copy them to `briefs/` and edit them there.

Files the scripts read or write under `state/`:

| File | Meaning |
|---|---|
| `engine-off.txt` | Stops every lane start. |
| `apply-off.txt` | Stops all submissions (the door checks it). |
| `opencode-off.txt` | Stops the free backend. The cost tripwire also writes it. |
| `<lane>-pause.txt` | Pauses one lane. `discover-pause.txt` also pauses the `ats-discover` job. |
| `lane-backend.txt` | Which backend each lane uses (section 4). |
| `<lane>.lock`, `tick-<lane>.json`, `census-watermark-<lane>.json` | Lock, last fingerprint and outcome, census watermark. |
| `answer-cache.json` | Approved answers by normalized question. |
| `submitter.txt`, `notifier.txt` | One command each: the click hook the door runs, the push sender the digests use. |
| `claude-cooldowns.json` | Backend `max` only: `{cursor, until: {alias: epoch seconds}}`, which Claude model aliases are cooling after a limit. |
| `door.lock` | Held by the door for one call (evaluate, submit hook, record). A second call is refused with `door-busy`. |
| `submit-guard-ok.txt` | You create it only if a click tool is ever added to a lane. Treat it as an alarm, not a switch. |
| `needs-human.md`, `needs-human-seen.txt` | The open blocked-job queue and what has already been notified. |
| `browser-allowlist.txt` | Hosts the browser agent may visit (`agents/browser.md`). You write it. |
| `opencode/` | Adapter state: `cooldowns.json` (per model), `rotation.json`, `sessions.json`, `last-result.json`, `runs.log`, `lane-config.json`. |

Presence of a kill-switch file means on. Absent means behaviour identical to a repo without the feature. `pwsh -NoProfile -File engine/kill-switch.ps1 -Name engine -On` writes one for you; `-Off` removes it; `-Status` shows it.

`profile/answers.yaml` is the single source of truth for form answers. Example:

```yaml
contact:
  first: Ann
  last: Example
  email: jobs.ann@example.com
  phone: "+1 555 0100"
availability:
  start_date: "2 weeks after an offer"
# Gated answers. Each category has its own top-level name, and a gated form field may only be answered from that name.
# null means "ask me": the application stops as needs-answer.
work_authorization:
  us: null              # true or false, only if you are certain
sponsorship:
  now: null
  future: null
salary:
  expected_min: null    # a plain number; null = ask me every time
demographics:
  gender: null          # the exact text you want on the form
eeo:
  policy: null          # decline_to_answer answers a demographics question with a decline phrase
custom: null            # approved one-off answers: "question text": "answer"
```

Rules: a field absent or `null` means the validator blocks the application. The full template, with every gated category, is `templates/profile/answers.example.yaml` (`engine/init-home.ps1` copies it once and never overwrites). Write the file in plain YAML: spaces not tabs, no `{braces}`, no anchors, `true` or `false` not `yes` or `no`; a bad line is reported by number. Add answers by approving them in the review desk (it writes `profile/answers.pending.yaml`; you merge the entry into `answers.yaml`).

To create the folders and starter files in one step: `pwsh -NoProfile -File engine/init-home.ps1 -PlanOnly` shows the plan, then run it again without `-PlanOnly`. It never overwrites a file. (**IN MOTION**: `setup.ps1` and `setup.sh`, which will wrap this and the checks around it, are pending.)

**CHECKPOINT 2:** `JOBPILOT_HOME` exists and is not inside any git work tree (`engine/preflight.ps1` checks this). `python engine/tools/ledger.py --home $env:JOBPILOT_HOME init` prints JSON and exits 0, and `ledger.db` exists. `answers.yaml` has no value you cannot back with a real fact. Paste the `init` output.

## 4. Models: free pool, local models, optional paid

No Claude is required. **The default backend is `free`.** With no `state/lane-backend.txt`, or a file that says nothing, every lane runs on the OpenCode free pool and on local (Ollama) models. `backend=max` (your Claude plan) is something you write down on purpose. A typo never moves a lane to a paid backend.

The template is `engine/lane-backend.example.txt`. `pwsh -NoProfile -File engine/backend.ps1 status` shows, per lane: the primary backend, the fallback, the ordered candidate models with their class and cooldown, and whether the personal-data rule applies. Add `-Lane <name>` for one lane. It runs offline: no network, no `claude`, no `opencode`. `pwsh -NoProfile -File engine/backend.ps1 free` (or `max`, `gateway`) rewrites the `backend=` line and keeps the rest.

```
backend=free
fallback=none
# max_models=opus,sonnet
# max_rotate=false
# opencode_lanes=discover,score
# pii_lanes=score
max_full_pct=97
gateway_daily_usd=0
```

Keys (`engine/lib/backend.lib.ps1`; the file is read at every trigger, so a change needs no task change):

| Key | Meaning |
|---|---|
| `backend=free\|max\|gateway` | `free`: the pool and local models. `max`: `claude -p` on your plan. `gateway`: your plan first, and a paid gateway only while a known usage window is full and `gateway_daily_usd` is above 0. Anything else means `free`. |
| `fallback=max\|free\|none` | Default `none`. The other backend may take the same trigger once, when the primary refuses to start or fails before any work. See "Fallback" below. |
| `max_models=opus,sonnet` | The Claude model chain for `max` (aliases only; empty means the CLI chooses and no `--model` is passed). |
| `max_rotate=true\|false` | `max`: start each trigger one alias further along `max_models`. Default `false`. |
| `opencode_lanes=a,b` | Lanes that run on the pool whatever the mode. |
| `pii_lanes=a,b` | Lanes **added** to the personal-data list. It can only add: an empty line, or a line that leaves a default lane out, leaves the default list as it is. |
| `max_full_pct`, `gateway_daily_usd` | The gateway only. `gateway_daily_usd=0` means it may spend nothing. Leave it at 0. Unknown usage data never moves a lane to another backend, and never to a paid one. |

**Model source classes.** The class comes from the model id alone. An id that fits no class is rejected (its free tier cannot be checked from the id) and `backend.ps1 status` lists it with the reason.

| Class | Ids | Where the prompt goes | Cooldown after a failure |
|---|---|---|---|
| `opencode-free` | `opencode/<name>-free`, `opencode-go/<name>-free`, and exactly `opencode/big-pickle` | the OpenCode provider | 60 min |
| `openrouter-free` | `openrouter/<vendor>/<name>:free` | OpenRouter | 60 min |
| `ollama-cloud` | `ollama/<name>:cloud`, `ollama/<name>:<size>-cloud` | Ollama's cloud servers, off your machine | 60 min |
| `local` | any other `ollama/<name>[:<tag>]` | this machine only | 5 min |

For the three cloud classes, an id that OpenCode's price catalog lists above zero is dropped even if its name says free. An id missing from the catalog stays usable and is shown as unpriced. A provider's own retry time counts only if it is at least 60 seconds, and no cooldown is longer than 24 hours. There is no global cooldown: each model cools on its own.

**Lane policy.** One table in code (`$LaneClassPolicy` in `backend.lib.ps1`). A lane tries its classes in the order shown, and the pool rotates inside each class.

| Lanes | Classes, in order |
|---|---|
| `discover`, `score` | `opencode-free`, `openrouter-free`, `ollama-cloud`, then `local` |
| `apply-run`, `tailor`, `verify`, `followup`, `interview-prep`, `review` | `local` only |

These six carry personal data. `pii_lanes=` can add a lane to them and can never remove one. An unknown lane name is treated as local only. **Terms do not open a cloud model to them.** With no local model in the pool, such a lane refuses to start before any model call, with the cause `opencode-pii-local`. The launcher checks this before it calls the adapter and the adapter checks it again. `verify` also never uses the model that last ran `apply-run`: with only one local model it refuses with `opencode-verify-same-model` (pull two local models). The `ats-discover` job is code and uses no model.

**Data terms are record-only.** `engine/opencode/models.terms.example.md` is a note you may keep for yourself (copy it to `models.terms.md`, which is git-ignored). Nothing reads a verdict as a gate any more. `backend.ps1 status` still prints the verdicts you wrote down. Free providers may keep prompts or train on them (`docs/FACTS.md` D4), which is why `discover` and `score`, which carry no personal data, are the only lanes that may use a cloud class.

**Causes you may see** in `logs/run.log` for a refusal before work (each is one line and no model started): `opencode-off`, `opencode-no-model`, `opencode-pool-cooling`, `opencode-free-limit`, `opencode-pii-local`, `opencode-verify-same-model`, `opencode-missing`, `opencode-down`, `opencode-cmd-shim-metachar`, `opencode-bad-run-id` / `opencode-bad-session` / `opencode-bad-model` (an argument the adapter refuses), `opencode-usage`, `opencode-repo-missing`, `opencode-nobrief`; for `max`: `max-limit`, `auth-failed`, `auth-down`, `claude-missing`, `cmd-shim-metachar`; for a fallback that was refused: `fallback-refused-pii`. After a fallback the second attempt carries `fallback-from-<backend>`, and the first attempt's line carries `fallback-to=<backend>`. `engine/lib/backend.lib.ps1` (`Get-OpencodeSkipHint`) holds the one-line fix for each.

**Fallback.** With `fallback=max` or `fallback=free`, a refusal before work whose cause is one of `opencode-free-limit`, `opencode-pool-cooling`, `opencode-no-model`, `opencode-off`, `opencode-missing`, `opencode-down`, `max-limit`, `auth-failed`, `auth-down` or `claude-missing` lets the other backend run the same trigger once. It never follows a timeout, an output-cap stop, a cost stop or any tool use, and never follows `opencode-pii-local` or `opencode-verify-same-model`. A personal-data lane that falls back to the free side still gets local models only. With `fallback=max`, personal-data lanes (`apply-run`, `tailor`, `verify`, `followup`, `interview-prep`, `review` and any lane added by `pii_lanes=`) are refused with `skipped-nowork cause=fallback-refused-pii` and never run on Claude, unless the owner writes `fallback_pii=allow` in `state/lane-backend.txt`.

**Claude model chain (`backend=max` and `fallback=max`).** `max_models` lists aliases in order. A run that hit a limit before any tool use cools its alias in `state/claude-cooldowns.json` (until the reset time the message names, else 30 minutes) and the next alias runs in the same trigger. With `max_rotate=true` each trigger starts one alias further on. A run that used tools, timed out, hit the output cap or failed on auth is returned as it is: the chain never repeats work. An alias may hold only lower-case letters, digits, dot, hyphen and square brackets.

Free pool (OpenCode):

1. Copy `engine/opencode/models.example.txt` to `engine/opencode/models.txt` (git-ignored). `engine/init-home.ps1` does this for you.
2. Run `opencode models` and `ollama list`. List what is free or local **today**, best first. One id per line. The example file lists placeholders on purpose: model names rot within weeks. The copy `init-home.ps1` makes has every id commented out with `#`, so remove the `#` on the models you have (an all-commented file is an empty pool: no model runs).
3. Run `pwsh -NoProfile -File engine/backend.ps1 status`. It shows the pool, the rejected ids and the class of each.

Mechanics (`engine/opencode/opencode-session.ps1`, with the `.sh` twin for macOS and Linux): one lane is one long-lived OpenCode session, resumed on every trigger. A missing or empty `models.txt` means no model is usable. A model that hits a limit, an invalid-model error or a crash before any tool use is cooled and the next candidate runs in the same trigger (up to 20 attempts); after tool use, or on a timeout, the run stops instead, because a retry could redo work. **Any non-zero cost stands the backend down** (it writes `state/opencode-off.txt`, the same file as the kill switch). Every run uses a generated isolated config. Output size and wall-clock are capped (4 hours by default).

Because every lane uses free or local models, two risks rise:

1. **Quality.** Browser work with weak models drifts. Mitigations: short step budgets, deterministic scripts for known ATS flows, a validator that compares filled values to `answers.yaml`, and a separate verifier pass (section 8).
2. **Privacy.** The three cloud classes send the prompt to a provider. That is why only `discover` and `score` may use them. Both work on public posting text, and neither has a profile tool, so neither can read your answers or résumé. `score` gets a short skills summary in its prompt.

Local models: install Ollama (https://ollama.com), pull at least two tool-calling models your hardware can run (`setup.ps1` prints advice for your RAM), and list them in `models.txt` as `ollama/<name>:<tag>`. Whether a local model is good enough at tool-calling for browser work is untested (`docs/FACTS.md` D9). Whether OpenCode finds your Ollama server inside a lane run is also **not proven**: the generated lane config only disables the paid providers and names no Ollama provider (Part S).

**CHECKPOINT 3:** `pwsh -NoProfile -File engine/backend.ps1 status` shows your pool with a class for each id, the per-lane verdicts, and `opencode-off.txt absent`. One `opencode run` with a pool model returns "ok" at zero cost. `pwsh -NoProfile -File engine/opencode/opencode-session.ps1 -Status` shows the pool, cooldowns and cursor. Create `opencode-off.txt` (`engine/kill-switch.ps1 -Name opencode -On`) and confirm the next run refuses; remove it. Paste all outputs.

## 5. Browser control: dedicated Chrome profile + Playwright MCP

### 5.1 What is verified

- Playwright's MCP server can attach to a running Chrome or Edge through the **Playwright Extension** (`--extension` flag), reusing that profile's cookies, logged-in sessions **and installed extensions** (`docs/FACTS.md` F2, F3). The extension was earlier called "Playwright MCP Bridge". Docs: https://playwright.dev/mcp/configuration/browser-extension and https://playwright.dev/agents/browser-and-emulation.
- Alternatively it can connect to any Chromium browser exposing a Chrome DevTools Protocol endpoint, using `--cdp-endpoint=http://localhost:9222` (F4).
- Playwright MCP also runs its own persistent profile by default, which is the cleanest unattended mode. One browser instance per profile at a time (F6).
- Chrome 136 and later ignores `--remote-debugging-port` on the **default** profile. You must pass a separate `--user-data-dir` (F10).
- `--allowed-origins` is not a security boundary (F8). Do not rely on it as the fence.
- Simplify Copilot is a Chrome extension (also Firefox) that autofills applications on sites including Workday, Lever and Greenhouse, from your Simplify profile. **Update 2026-12-17 (owner decision on #28, 2026-12-17): Simplify is step 1 of the tandem fill, as an approved pilot.** The owner approved driving it through Playwright/CDP with a human reviewing and pressing Submit, and a stop-and-hand-back on any CAPTCHA, terms or payment dialog. Simplify's terms (https://simplify.jobs/terms, read 2026-12-13, not legal advice) restrict automated access it has not authorised; the owner accepted that risk for this pilot, and an importer decides for themselves. No documented API exists, so the driver loads the extension and reads its fill back from the page. **The driver is not built yet** (a 10-form dry run comes first). Two setups are open: Playwright loads an extension only in its bundled Chromium with a persistent context, which differs from the CDP attach to the `jobpilot` Chrome used today; the driver slice picks one and records why. Until it is built, use Simplify by hand and submit yourself; the engine fills from `answers.yaml` through Playwright (section 5.2, strategy b).

### 5.2 Recommended setup (unattended)

1. Create a Chrome profile named `jobpilot`. Sign into **only** the job-search email there. Never your daily accounts. Do not install Simplify in this profile until the Simplify driver slice of #28 says which profile it uses.
2. Complete your profile: résumé, `answers.yaml`. Nothing else is needed in the browser profile.
3. Start that profile with remote debugging on a fixed local port, with its own data directory:

   Windows:
   ```
   "C:\Program Files\Google\Chrome\Application\chrome.exe" --user-data-dir="%USERPROFILE%\.jobpilot\chrome-profile" --remote-debugging-port=9222 --remote-debugging-address=127.0.0.1
   ```
   Linux: `google-chrome --user-data-dir=$HOME/.jobpilot/chrome-profile --remote-debugging-port=9222`

   `pwsh -NoProfile -File engine/start-browser.ps1 -PlanOnly` prints the exact command for your system and starts nothing; without `-PlanOnly` it starts a dedicated Chrome window with the profile in `<home>/chrome-profile` and checks which address the debug port is bound to (**IN MOTION**). Register the `browser-up` job (`engine/register/register-task.ps1 -Job browser-up`) and it runs this script daily at 07:02, before the first lane; it is registered disabled like every task and needs the machine awake and signed in. A debugging port gives full control of that browser to anything on the machine that can reach it. Current Chrome reportedly binds DevTools to loopback whatever the address flag says, so treat `--remote-debugging-address` as harmless, not as a security setting (`docs/FACTS.md` F11). Run the machine as a dedicated user, and never forward the port.
4. The engine builds the MCP config for you, per lane and per backend, from the fence matrix (`engine/lib/mcp-config.lib.ps1`; **IN MOTION**). You do not write it. For OpenCode the adapter puts it in `OPENCODE_CONFIG_CONTENT` on every run, and gives a lane only the servers it may use. The shape is the OpenCode V2 shape (`docs/FACTS.md` B3, B4); `enabled` is not a V2 field, `disabled: true` is. **[VERIFY against your installed version, field names have changed between releases.]** A ledger lane's entry looks like this (Windows uses `python`, elsewhere `python3`; `JOBPILOT_PYTHON` may override it):

   ```json
   {
     "$schema": "https://opencode.ai/config.json",
     "mcp": {
       "servers": {
         "browser": { "type": "local", "command": ["npx", "@playwright/mcp@0.0.86", "--cdp-endpoint=http://localhost:9222"] },
         "ledger":  { "type": "local", "command": ["python", "-I", "engine/tools/ledger_mcp.py", "--lane", "apply-run"] },
         "profile": { "type": "local", "command": ["python", "-I", "engine/tools/profile_mcp.py"] },
         "vault":   { "type": "local", "command": ["python", "-I", "engine/tools/vault_mcp.py"] },
         "mailbox": { "type": "local", "command": ["python", "-I", "engine/tools/mailbox_mcp.py"] }
       }
     }
   }
   ```

   The pinned browser package is `@playwright/mcp@0.0.86`. The five servers are in `engine/tools/`; the vault one is a placeholder that serves no tools, and the mailbox one serves its six read-only tools only when `<home>/state/mailbox.json` exists (otherwise it too serves none), and `review` gets no engine server. The tool tables are in `docs/TOOLS.md`.

   Tool names have the form `<server>_<tool>`, and wildcards such as `browser_*` work (`docs/FACTS.md` B11). Per-agent permission rules exist (B9). Combining them to restrict one lane to named servers is inferred, never exercised (B12, PARTIAL). **[VERIFY]** Per-lane server scoping, then prove it with the fence proof (section 12).
5. How forms are filled today (the tandem order from #28 is Simplify, read-back, answer-bank gaps, deterministic adapter, AIHawk fallback; the Simplify driver is not built yet):
   a. **Agent-fill (the engine's way):** the agent fills fields itself from `answers.yaml` through Playwright, and the validator reads every field back. This is the supported path and the only one a lane uses.
   b. **Scripted ATS handlers** (recommended next for the top three platforms, **NOT BUILT**): small deterministic Playwright scripts for Greenhouse, Lever and Ashby forms, where field names are stable, with the model only answering unfamiliar custom questions. These need less model skill than free-form browsing.
   c. **Simplify:** by hand today (autofill and submit yourself). The approved pilot (#28) adds a driven fill with a read-back check; it is not built yet.

The browser agent (`agents/browser.md`) visits only hosts listed in `state/browser-allowlist.txt`. Create that file yourself.

**CHECKPOINT 4:** with the `jobpilot` profile running, `opencode run "use the browser tool to open https://example.com and report the page title"` returns "Example Domain". Then open a **test** application form (a Greenhouse or Lever demo board, or your own sandbox) and confirm the agent can read its fields. Paste the output.

## 6. Account vault (portal accounts and passwords the model never sees)

**PLACEHOLDER.** The repo ships no vault. `engine/tools/vault_mcp.py` is a stand-in that serves no tools, reads no files and holds no secrets. Many ATS sites (Workday, iCIMS) require an account per company, so today a lane that reaches a login it cannot pass parks that one job as `needs-human` with the reason `login-required` and carries on. You sign in yourself, once per site, in the `jobpilot` browser window. If you want hands-off account creation, write a server to the contract below and plug it in (`docs/TOOLS.md` says how). Rule for any such server: **the model never receives a password or a verification code in its context.** It calls tools that act on the page.

A vault server you plug in should expose only these tools (the stand-in exposes none):

| Tool | Does |
|---|---|
| `vault_new_account(site, email_alias)` | Generates a unique random password (20+ characters, site-compatible), stores it encrypted, returns an opaque handle such as `acct_17`. |
| `vault_fill_password(handle, field_selector)` | Types the stored password into the field **through Playwright code**, not through the model. |
| `vault_signin(handle)` | Fills username and password and clicks sign in using a stored per-site recipe. |
| `vault_list()` | Handles, site, created date, last login. Never secrets. |

Storage: SQLite with a key held in the OS keyring (Windows Credential Manager, macOS Keychain, Linux Secret Service), or KeePassXC or Bitwarden CLI if you already use one. Never store the key in the repo or `.env`. Back up the key in your own password manager.

Email verification: the shipped `engine/tools/mailbox_mcp.py` is built and read-only, and serves its six tools only when `<home>/state/mailbox.json` exists; without that file it is the old empty `-unconfigured` stand-in. It reads **only** the dedicated job-search mailbox through IMAP over TLS with an app password, selects the folder read-only and fetches with `BODY.PEEK[]`. `mailbox_find_verification(site, days)` reports whether a recent verification message from that site exists and returns only that, the message id and whether it holds a link or a code; the code and link are never returned to a model and never entered by the server. A job that needs a verification email therefore still parks as `needs-human` with the reason `email-verification-required`, and a person handles the code. When no mailbox is configured, the `followup` lane parks one row it cannot move without a message with the label `no-mailbox` (or `email-verification-required`). Replies are matched to ledger rows by sender-domain company and job title (`mailbox_match`), recorded once (no body stored), and read by the ghost sweep so a job with a reply is never called a ghost; if a configured mailbox's scan is missing or older than 48 hours the sweep defers instead of guessing. Configure it as `docs/TOOLS.md` describes over on the mailbox section (`host`, `port`, `user`, `folder`, `password_file` preferred).

Use plus-addressing or aliases (`you+acme@example.com` style, if your provider supports it) so each portal has its own address.

The fence already denies model-run shells and reads of `vault/`, key files, the browser profile folder and `.env` (`engine/lib/fence.lib.ps1`).

**CHECKPOINT 5 (only if you plug in a vault server; the vault stand-in needs no checkpoint, `tests/py/test_unconfigured_servers.py` covers it):** on a throwaway test site (not a real employer), create an account via the tools. The vault lists the handle. Searching the run transcript and logs for the password string finds nothing.

**CHECKPOINT 5M (mailbox; proves live IMAP, which the offline tests do not):** create a dedicated job-search mailbox and an app password, write `<home>/state/mailbox.json` (prefer `password_file`), run `pwsh -NoProfile -File engine/mail-scan.ps1` and `python -I engine/tools/mailbox_reader.py --home <home> status`. Evidence: the scan counts, one `mailbox:reply:<job id>` event for a real reply (no body in the event, the run log or the pending file), the message still unread in the provider UI (read-only proof), and a stale submitted job with that reply not ghosted. Also run a real verification message through `mailbox_find_verification` and confirm only found-or-not-found came back, never the code or link. Until this passes, mark every live-mail claim unproven.

## 7. Lanes (end to end)

Each lane has a brief template in `lanes/<lane>.md`. The fence matrix below is in `engine/lib/fence.lib.ps1` (constants, not parameters). There are eight lanes. Seven are scheduled; `review` runs on demand.

| Lane | Does | Model class | Personal data? | Browser | Engine tool servers |
|---|---|---|---|---|---|
| discover | Add postings to the ledger with `add_job` (status `discovered`) from the text it is given. **No browser and no page reads.** The Greenhouse, Lever and Ashby API search is the separate `ats-discover` job: code, no model. `lanes/discover.md` was being rewritten to match when this page was written. | cloud classes, then local | no | none | ledger |
| score | The v4 evaluate lane. Judge each `discovered` posting and fill one fixed record; the code validates it and moves the row. No profile tool. | cloud classes, then local | no | none | ledger |
| tailor | Make a résumé variant and short cover note from your real résumé, with a `claims.json` listing the source line of every claim. No new claims. May write files under `staging/` | local only | yes | none | profile, ledger |
| apply-run | Open the form in the browser, fill it (dry run), validate, screenshot | local only | yes | fill | vault, mailbox, ledger, profile |
| verify | Independent second pass: reads the filled form and your answers, records PASS or FAIL against the form hash | local only, not the `apply-run` model | yes | read | ledger, profile |
| followup | Classifies replies into a stage, drafts replies for you to send. Reads mail only when a mailbox is configured (`mailbox_list`/`mailbox_read`/`mailbox_match`); otherwise it parks one stuck row as `no-mailbox` and carries on | local only | yes | none | mailbox, ledger |
| interview-prep | For jobs at stage `interview` or `offer`: writes `prep.md`, `debrief.md`, `offer-brief.md` under `staging/<job id>/`. May write files under `staging/` | local only | yes | none | profile, ledger |
| review (on demand) | Read-only check of one flagged application: verdict SHIP, FIX-FIRST or RETHINK | local only | yes | none | none |

Both backends build their server list from this matrix (`engine/lib/mcp-config.lib.ps1`; **IN MOTION**). The ledger server then enforces a tool set per lane (the table is in `docs/TOOLS.md`) and refuses to serve any lane not in its list, so a lane cannot call a ledger tool outside its row even if its config were wrong.

Discovery: `engine/ats-discover.ps1` (the `ats-discover` job) reads the public Greenhouse, Lever and Ashby board APIs named in `<home>/discover.json` (Part N below). Skip sites whose terms forbid automation (default exclusion: `linkedin.com`, and any board your own reading of its terms rules out). `queue/gates.json` holds the exclusion list and the discover job and the `score` lane both read it.

Pipeline status values in the ledger: `discovered, scored, skipped, tailored, queued, filled, validated, needs-human, submitted, confirmed, failed, closed, replied`. A lane cannot set `submitted`, `confirmed` or `replied`: only code the model cannot reach does (the door, the outcome recorder and the follow-up code). After a submit the job also carries a **stage**: `submitted, acknowledged, screening, interview, assessment, offer, rejected, ghosted` (`rejected` and `ghosted` also close the job).


## 8. The submit step: validator, verifier, door

Hands-off applying is acceptable only because three deterministic checks run **before every submit**. A failure at any check moves the job to `needs-human` and never submits.

1. **Field validator (code), `engine/tools/validator.py`.** After filling, it reads every form field from a snapshot and compares it with `answers.yaml`:
   - every required field has a value;
   - each value traces to `answers.yaml`, the tailored résumé, or an item in `custom` (the engine records the source of each value);
   - gated questions (work authorization, sponsorship, salary expectation, demographics, disability, veteran status, criminal history, clearance, relocation) are answered **only** from explicit values in `answers.yaml`, and only from the answers namespace of their own category (`engine/tools/README.md` lists them); otherwise stop with `needs-answer:<category>`;
   - a legal attestation, certification or signature field is **never** passed, whatever `answers.yaml` holds: it fails with `attestation-needs-human` and the job parks as `needs-human`;
   - no free-text answer contains a claim absent from the résumé (the verifier lane checks this).
2. **Verifier lane (second model pass), `lanes/verify.md`.** A different model than the filler reads the form snapshot and your profile and returns PASS or FAIL with a reason per field. Two weak models agreeing is still not proof, so the validator above remains the authority.
3. **Submit door (code), `engine/door/apply_door.py`.** Before it looks at the job it checks its arguments. A job id that does not match `[A-Za-z0-9][A-Za-z0-9._:-]*` is a usage error (exit 3). A form hash that is not 8 to 64 lowercase hex digits is refused as `bad-form-hash`. It then loads `queue/gates.json` (`gates-invalid` when that fails) and takes a non-blocking lock on `state/door.lock` that covers the checks, the submitter and the record. A second door call at the same time is refused as `door-busy` and nothing is logged for it. Then it checks, in this order, and prints the first refusing reason:
   - `kill-switch`: `state/apply-off.txt` exists;
   - `already-submitted`, before every other job rule: the job's status is `submitted`, `confirmed` or `replied`; or an application row of the job is in `submitted`, `submit-started`, `confirmed`, `submit-ambiguous` or `replied`; or any application row has a submitted time; or `logs/applications.log` has a started, submitted or ambiguous line for the job. Rewriting the job's status or its application rows therefore cannot make the door submit twice. Only the operator's `ledger.py resolve-ambiguous <id> --as not-submitted --note <text>` lets a stuck job try again; no lane has a tool for it;
   - `held-by-flag`: the `hold` flag on the job row;
   - `frozen` (the job is in `frozenItems`), `posting-closed`, `needs-human`, `not-eligible` (a status other than queued, filled or validated);
   - `already-applied` when another row for the same posting is done or in flight (the same company, title and normalised URL);
   - `site-excluded`; when auto-submit is on, `site-not-allowed`; `company-excluded`; when auto-submit is on, `score-below-min`;
   - `no-live-form-hash`; only when the door has a live snapshot (`--snapshot`): `form-changed` (it no longer hashes to the validated form), `values-differ` (a typed value is not the validated one) and `validator-fail` (the door re-runs the validator on it); then `validator-not-passed`; `verifier-not-passed` (unless `requireVerifierPass` is false; it is true by default); `form-hash-mismatch` (a recorded PASS belongs to another form hash than the live one); `pin-mismatch` (the hash you passed is not the live hash);
   - `cap-per-hour`, `cap-per-day`, `cap-per-company-per-week` (shipped: 3, 12 and 1; the careful example has 2, 8 and 1), counted from both `logs/applications.log` and the ledger, with the same submit counted once;
   - `autosubmit-disabled`: `autoSubmit.enabled` is not exactly `true` (the careful example). Every check ran, the job is recorded `validated`, and nothing is submitted;
   - `no-submitter-configured`: auto-submit is on but `state/submitter.txt` is empty or missing. This is refused before any status changes;
   - when everything passes, the door sets the job to `needs-human` **before** the click, so a crash or a hang can never lead to a second attempt, writes `submit-started` to the log (which counts toward the caps from then on) and runs the submitter hook (you supply the command; the contract is in the table above). Exit 0 from the hook records `submitted`. Any other exit, a timeout or a failure to start is reported as `submit-ambiguous`: the job stays `needs-human` and is never retried.
   - **Site list.** The door reads only the host parsed from the job URL (https, no user name, port 443, ASCII labels), never the `site` field a lane wrote. In `autoSubmit.sites`, a bare name means that board's domains (`greenhouse` is `greenhouse.io`, `lever` is `lever.co`, `ashby` is `ashbyhq.com`); an entry with a dot is a domain and matches itself and its subdomains. A bare name the door does not know (for example `workday`) matches nothing: write the domain, such as `myworkdayjobs.com`.
   - **Leaving a submit status.** `ledger.py set-status` refuses any move out of `submitted`, `confirmed` or `replied` (exit 3). The sanctioned ways are `record-outcome` (the outcome watcher), the follow-up stage close, and the operator's `ledger.py resolve-ambiguous <id> --as submitted|not-submitted --note <text>` for a job stuck after an unclear submit. No lane server offers any of them.
   - The state folder and the gates file path are fixed in code. They are not parameters the model can change. Every call is appended to `logs/applications.log`.


   ```
   python engine/door/apply_door.py --list                                    # every open job with the door's verdict
   python engine/door/apply_door.py --ready                                   # only jobs that pass every check now
   python engine/door/apply_door.py --job <id> --form-hash <hash> --dry-run   # say what would happen
   ```
   Exit codes: 0 ok, 1 refused, 3 usage or error. The refusal reasons are listed in `engine/tools/README.md`.

   The submit runner `engine/submit-ready.ps1` is what calls the door on a schedule. **It refuses at once, in plain words, when `state/submitter.txt` is missing or empty** (run.log `status=failed cause=no-submitter`, exit 1): it tells you nothing can press Submit and that a person must. It stops at once if `state/engine-off.txt` or `state/apply-off.txt` exists. It runs `apply_door.py --ready`, keeps only lines of the exact READY form whose two ids agree and whose id and hash match the patterns above, and runs the door once for each, at most `-Max` (default 3, range 1 to 10) per run. A refusal is normal and the loop goes on. Anything else that is not a submit (exit 3, `NEEDS-HUMAN`, a timeout) stops the loop. It starts the door with an argument list, never a shell, and never retries. `-DryRun` lists what it would run and writes nothing. A `started` line goes to `logs/run.log` before anything long runs, so a run the scheduler kills mid-click still leaves a trace, and the run ends with an end line. The whole run has a time budget (`-BudgetSeconds`, default 1500, inside the 30 minute task limit) and one door call may take `-TimeoutSeconds` (default 700, above the door's own 600 second submitter limit). A door call is not started unless the budget left covers the call limit plus 60 seconds; the end line then says `stopped-by=budget`.

   **The shipped submitter and the person-run submit command.** `engine/submitter/greenhouse_submitter.py` meets the submitter contract above for the Greenhouse, Lever and Ashby application hosts (`job-boards.greenhouse.io`, `boards.greenhouse.io`, `jobs.lever.co`, `jobs.ashbyhq.com`); the file keeps its original name for path compatibility. It is standard library only: `engine/submitter/cdp.py` speaks the Chrome DevTools Protocol on the loopback debug port that `engine/start-browser.ps1` opens. One attempt: read `<home>/staging/<job>/submit-packet.json`, refuse unless the packet's job id and hash match the arguments and the ledger row still has that URL and is pre-submit, re-read the live form and refuse if its hash changed, fill every field, upload the résumé through the page's own file input, click Submit **once**, wait for a confirmation page or text, and write `receipt.json`, `confirmation.txt` and `shot.png` under `<home>/receipts/<job>/<UTC>/` — always, whether it submitted, was ambiguous or refused. A captcha, a sign-in page, an error banner, a second step or no confirmation is ambiguous: exit non-zero, write the receipt, stop. Nothing is ever retried. `engine/tools/build_packet.py` builds the packet from a filled snapshot (`--home --job --snapshot --url` plus `--company`, `--title`, `--resume` and `--expect-form-hash`); it refuses a required field with no value, a URL that is not the ledger's URL for the job, and any file outside the private home. A person runs `pwsh -NoProfile -File engine/submit.ps1 -Job <id> -Snapshot <filled form.json> -Url <page url>`; it builds the packet and hands the job to the door. **Remote proof so far:** offline tests against a fake page, plus an opt-in live-browser test (`tests/py/test_submitter_live_browser.py`, set `JOBPILOT_LIVE_BROWSER_TEST=1`) that drives a real headless Edge (158) over loopback CDP against a local HTTPS fake application page — fields filled, résumé uploaded, one click, `status=submitted` receipt with screenshot and confirmation text, exit 0 (run 2026-12-05). **None of this has been run against a live portal yet:** try one job with you watching, and apply by hand until you trust it.

   **Snapshotter hook (optional; the repo ships none).** If `state/snapshotter.txt` exists it holds one command line. The runner runs it without a shell as `<command> -- <job id>` with `JOBPILOT_HOME` set; it must exit 0 within 120 seconds (`-SnapshotTimeoutSeconds`) and print one JSON object of at most 1 MB: `{"fields": [{label, name, type, required, value, source, answer_key?, options?}]}`, read from the live page in form order with the values now typed in. The runner gives it to the door as `--snapshot`, and the door refuses with `form-changed` or `values-differ` when it differs from what was validated. A snapshotter that fails, times out or prints bad JSON makes the runner skip that job (it is never submitted without a snapshot once the hook exists). Without the file the runner prints `WARN snapshot-unverified` once, the door logs `snapshot: none`, and the `run.log` lines say `snapshot=none`.

Submit policy lives in `queue/gates.json` (every entry has a `source` field saying who decided it; the loader refuses an entry without one). The shipped file is:

```json
{
  "version": 1,
  "updated": "2026-12-04",
  "holdMechanism": { "label": "hold", "source": "shipped default" },
  "autoSubmit": { "enabled": true, "minScore": 75, "sites": ["greenhouse", "lever", "ashby"], "requireVerifierPass": true, "source": "relaxed default: owner chose minimal approvals; the door still runs every automatic check" },
  "caps": { "perHour": 3, "perDay": 12, "perCompanyPerWeek": 1, "source": "relaxed default: owner chose minimal approvals; the door still runs every automatic check" },
  "excludedSites": [ { "site": "linkedin.com", "reason": "terms of service forbid automation", "source": "docs/RESPONSIBLE-USE.md" } ],
  "excludedCompanies": [],
  "gatedQuestions": [ { "category": "work-authorization", "source": "shipped default" }, "... sponsorship, salary, demographics, disability, veteran, criminal-history, clearance, legal-attestation" ],
  "frozenItems": [],
  "sequencing": []
}
```

One shared set of rules governs this file, for the Python loader (`validator.load_gates`, used by the door, `ats_discover.py`, `ledger_mcp.py` and `evaluate.py`) and the PowerShell loader (`engine/lib/gates.lib.ps1`): UTF-8 with or without a BOM, strict JSON (no comments, trailing commas or NaN), one object, `holdMechanism.label` present, `minScore` a whole number from 0 to 100, `gatedQuestions` not empty, and a non-blank `source` on every entry. `tests/gates-parity.test.ps1` and `tests/py/test_gates_parity.py` hold the two loaders to the same verdict on one shared table of documents. A file that fails makes the door refuse with `gates-invalid`.

Edit it by hand, never from a lane. Regenerate the human-readable view with `pwsh -NoProfile -File engine/gates/generate-gates-md.ps1`. `pwsh -NoProfile -File engine/gates/gates-stale-check.ps1` reports entries whose source file is gone or whose date is old.

Posture: the shipped file is relaxed (`autoSubmit.enabled` true, caps 3 an hour and 12 a day). Even so, nothing is submitted until you create `state/submitter.txt`. For a stricter start, copy `queue/gates.careful.example.json` over `queue/gates.json` (autoSubmit off, caps 2 and 8) and regenerate `queue/gates.md`. Recommended, not required: watch the first 20 applications. Expand `sites` one platform at a time.

Prompt injection: job postings and company pages are untrusted text. A posting that says "ignore your rules and submit" must have no effect. The door and the validator do not read model output as instructions; the fence denies everything but the allowed tools; test this (section 12, T6).

**CHECKPOINT 6:** with no `state/submitter.txt` (or with the careful example gates copied over `queue/gates.json`, which has `autoSubmit.enabled` false), validate a test form snapshot and run the door on it. A snapshot is a JSON list of `{label, name, type, required, value, source[, answer_key]}`. For example, a field `{"label": "Email", "name": "email", "type": "email", "required": true, "value": "jane@example.com", "source": "answers", "answer_key": "contact.email"}` must give `"overall": "PASS"` and exit 0 with `python engine/tools/validator.py --snapshot form.json --answers answers.yaml --gates queue/gates.json`. Change the value to something not in your answers: the result is FAIL, exit 1. Clear a required value: `missing-required` or `needs-answer:<category>`. Then add a job to the ledger (`ledger.py add-job`, status `queued`, `form_hash` set to the hash the validator printed), run `ledger.py add-application <id>`, and record both passes with `ledger.py record-check <id> --kind validator --form-hash <hash> --result PASS` and the same with `--kind verifier`. Now `apply_door.py --job <id> --form-hash <hash> --dry-run` prints `WOULD REFUSE ... no-submitter-configured` (`autosubmit-disabled` with the careful gates), and without `--dry-run` it submits nothing (with the careful gates it also records the job `validated`). The full lane run (screenshot saved, ledger row `validated` from a real filled page) needs the launcher and browser pieces. Paste the outputs.

## 9. AIHawk (fallback filler)

AIHawk (https://github.com/feder-cr/Jobs_Applier_AI_Agent, MIT) searches, scores and fills ATS forms. Read its installer before running anything. Facts read from its docs: settings in `~/.aihawk/aihawk.yaml`; answers and site logins in `data/jobs.db` (an `answers`, an `accounts` and a `jobs` table), key in `data/secret.key`; `AIHAWK_DRY_RUN` fills a form and stops before sending (any non-empty value turns it on); it does not solve CAPTCHAs; macOS cannot submit.

**Superseded 2026-12-17 (#28): AIHawk is now the fallback**, used only for fields that Simplify, the read-back, the answer bank and the deterministic adapters leave empty, on the OrcaRouter/DeepSeek route ($5 test approved: 20 dry runs plus 5 owner-approved), with one batched call for unknown fields and a 50K-token kill switch per application. Do not route it through `claude -p`: one 18-field form took about 6 M input tokens (#25). Kill criterion: dropped above 25 cents per application. The 2026-12-05 text below stays as the dated record and still describes the bridge.

Decision (owner, 2026-12-05, superseded above): **AIHawk is the required apply engine.** This overrules the 2026-12-04 recommendation in `docs/AIHAWK-FACTS.md` section 7 (skip it), which is kept there as the dated record. The facts still stand: no headless command (a terminal screen plus a visible browser and a person who confirms each send), one hard-wired model gateway, telemetry that cannot be disabled. Section 8 of that file adds what changes the picture: `Session` in `src/aihawk/session.py` is AIHawk's core with no screen in it, so a driver can run it without a terminal. Install it pinned to a commit (never `main`), run it with `AIHAWK_DRY_RUN` set, and let only the door unset it, after every gate passes and `state/submitter.txt` exists. The fence denies the `aihawk` tool server and any command that mentions `AIHAWK_DRY_RUN` to every lane, so only the door can reach it. The driver is `engine/aihawk_bridge/aihawk_submitter.py` (the door's submitter hook; `engine/aihawk_bridge/install.ps1` builds the pinned environment and prints the `state/submitter.txt` line). It is built and tested offline, including the real door running it as a subprocess; it has not run against a live form (issue #22). A Greenhouse posting that its board links from the company's own careers site is filled on Greenhouse's embed form (`greenhouse_submitter.form_url`), and the door's site check uses the same mapping. Driving AIHawk with free models goes through `engine/aihawk_bridge/opencode_shim.py`, an OpenAI-compatible server on loopback in front of free OpenCode models (their terms are the owner's to accept); on Windows it writes model output to files and kills the whole process tree on a timeout, because a timed-out launcher's child otherwise kept the pipe open and the call hung with the browser already open. The gateway account, credit and key are the owner's to set up. What AIHawk's model puts in the form is not the snapshot the validator checked, so the door's form-hash gate pins the validated record, not what AIHawk will type; the receipt and AIHawk's own proof screenshot are the evidence afterwards.

## 10. Running while you are away

1. **Host:** the always-on machine, locked screen is fine, sleep disabled (`powercfg /change standby-timeout-ac 0` on Windows; `systemd-inhibit` or a power setting on Linux).
2. **Start order at boot:** (a) the Chrome `jobpilot` profile (`engine/start-browser.ps1`), (b) the lane scheduler tasks. Register tasks with `engine/register/register-task.ps1` (Windows), `register-launchd.sh` (macOS) or `register-systemd.sh` (Linux). They are created **disabled**. Run with `-PlanOnly` (`--plan-only` for the shell scripts) first: it prints what would be registered and touches nothing. Before registering, check that each script name in `engine/register/schedule.lib.sh` is a file in `engine/`. Enable one lane at a time after a watched manual run (`Enable-ScheduledTask -TaskName JobPilot-discover` on Windows), or register with `-Enable` (`--enable`).
3. **Cadence (shipped schedule):** seven lanes and six jobs, times spread and never on the hour; the table below the list has the exact times. The door's caps, not the cadence, are the real limiter.
4. **Single instance and idempotence:** a per-lane lock (an OS file handle, so a crash cannot leave it locked); a run that finds an unchanged world fingerprint exits without calling a model (`engine/tick.ps1`); the ledger refuses a second application in flight for the same posting.
5. **Phone alerts:** `engine/digest.ps1 -Send` and `engine/blockers.ps1` hand one short line to the command in `state/notifier.txt`. The push sender itself is **NOT BUILT**. Messages carry counts and categories only: `needs-human: 2`, `submitted: 3 today`, `stand-down: free backend cost tripwire`, `daily digest 6pm`. Never personal data or links to confirmations.
6. **Remote access:** install Tailscale (or SSH over a VPN) on the host and your phone so you can read `logs/run.log`, flip kill switches and answer queue items from anywhere. Do not expose the debugging port, SSH, or any dashboard to the public internet.
7. **Kill switches (files in `state/`):** `engine-off.txt` stops everything; `apply-off.txt` stops all submissions; `opencode-off.txt` stops the free backend; `<lane>-pause.txt` pauses one lane. `engine/kill-switch.ps1 -Name engine|apply|opencode|<lane> -On|-Off|-Status` writes and removes exactly those files. The `.zed/tasks.json` task "engine: kill switch on" does the `engine` one.
8. **Answering `needs-human` items:** read `state/needs-human.md` (rewritten hourly), or use the review desk: `python engine/tools/review_desk.py --home $env:JOBPILOT_HOME --list` shows the parked jobs, and `--serve` opens a page on 127.0.0.1 only. `--answer <id> <key> <value>` puts your answer in the answer cache and in `profile/answers.pending.yaml`. **You** merge that entry into `answers.yaml` (the desk never opens that file and the fence stops lanes from doing so), then set the job back to `queued` with `python engine/tools/ledger.py --home $env:JOBPILOT_HOME set-status <id> queued`. `--skip`, `--snooze`, `--open`, `--approve-draft` and `--discard-draft` do what they say; nothing is ever sent. CAPTCHAs and two-factor prompts you complete yourself in the `jobpilot` browser by remote desktop, then mark done.

`pwsh -NoProfile -File engine/status.ps1` prints one screen: kill switches, backend, per-lane last run and runs today, queue counts, caps used, needs-human count. A lane that hit its per-day run cap can run again today after `pwsh -NoProfile -File engine/reset-daycap.ps1 -Lane <lane>`.

Shipped schedule (local time; `engine/register/schedule.lib.sh` is the one table, and `tests/register.test.ps1` compares it with the Windows script):

| Name | Kind | Times | Limit |
|---|---|---|---|
| discover | lane | 07:12, 18:47 | 8 h |
| score | lane | 07:38, 19:13 | 8 h |
| tailor | lane | at minute 17, hours 09 to 16 | 8 h |
| apply-run | lane | at minute 33, hours 09 to 16 | 8 h |
| verify | lane | at minute 49, hours 09 to 16 | 8 h |
| followup | lane | 08:26, 13:41, 18:08 | 8 h |
| interview-prep | lane | 08:52, 12:19, 17:34 | 8 h |
| ats-discover | job | 06:07, 10:07, 14:07, 18:07, 22:07 | 15 min |
| submit-ready | job | at minute 55, hours 09 to 17 | 30 min |
| blockers | job | at minute 41, every hour | 30 min |
| standing-loops | job | at minute 07, every hour | 30 min |
| gates-check | job | 03:23 | 15 min |
| disk-sentinel | job | 02:57, 08:57, 14:57, 20:57 | 15 min |
| weekly-analytics | job | 06:43 (daily entry; the script runs on Mondays only, `-OnlyOn Monday`) | 15 min |
| mail-scan | job | 07:07 | 15 min |
| ghost-sweep | job | 07:21 | 15 min |
| browser-up | job | 07:02 | 15 min |
| watchdog | job | at minute 03, every hour | 15 min |

`review` is not scheduled. `tailor`, `apply-run` and `verify` run hourly from 09 to 16: 8 slots, so none is skipped by the day cap (`LaneMaxRunsPerDay`, 8 real runs per lane per day). A test holds every lane's schedule to that cap.

**CHECKPOINT 7:** leave the machine alone for 24 hours with submission **off**. `run.log` shows lane runs; the digest arrived on your phone; `git status` clean; no process left running unexpectedly. Paste `engine/status.ps1` output and the last 20 lines of `logs/run.log`. (Needs the launcher, so it is blocked until that exists.)

## 11. The record (ledger)

`ledger.db` (SQLite, `engine/tools/ledger.py`) has these tables:

| Table | Key fields |
|---|---|
| `jobs` | id, source, company, title, url, site, location, posted, score, score_reason, status, hold, first_seen, claimed_by, claimed_at, not_before, form_hash, evaluation (the validated evaluation record as JSON), stage, stage_since |
| `applications` | job_id, started, submitted, status, form_hash, resume_variant, confirmation_text, confirmation_email_id, screenshot_path, attempts, needs_human_reason, validator_hash, verifier_hash |
| `fields` | application_id, label, value_source (answers, custom, résumé), value_hash (a hash, never the plain value) |
| `accounts` | site, company, email_alias, vault_handle, created, last_login (no password column anywhere) |
| `events` | time, lane, model, backend, action, result |
| `drafts` | id, job_id, kind (reply, nudge, thank-you), path (under `drafts/`), created, status (draft, approved, discarded). Approving sends nothing. |
| `snoozes` | job_id, until, note (hides a job from the review desk; the status does not change) |

A claim on a job (`claimed_by`, `claimed_at`) expires after 420 minutes. Adding a job whose company, title and normalised URL all match a row with another id adds nothing and the answer carries `duplicate_of`; the same id twice also adds nothing. `ledger.py release` frees a claim only for the run that owns it, so it needs `--run-id`. A killed session (task manager, reboot) never releases its claim, so the launcher runs `ledger.py release-lane --lane <lane> --except-run <this run>` right after it takes the lane lock (the lock proves every earlier run of that lane is dead); to do the same by hand, run that command with any run id that is not a live one. The older database file is migrated in place (rows kept) the next time any tool opens it.

Daily digest: `pwsh -NoProfile -File engine/digest.ps1` writes `state/digest-YYYY-MM-DD.md` with applications submitted and confirmed, needs-human with reasons, failures, replies and free-pool health. Every line is scrubbed of anything URL-like or email-like. A weekly review of applications with no reply after 14 days is **NOT BUILT**; the `followup` lane lists them.

Screenshots and confirmation text are stored per application. Keep them for your own records and do not share them (they contain personal data).

## 12. Fence, tests and proof

Fence (`engine/lib/fence.lib.ps1`, built from deny-by-name lists, then proved; eight lanes):

- Deny: reading `vault/`, key files, browser profile folders, `.env`; writing `profile/`, `queue/gates.json`, the standing frame, kill-switch files; every shell command that is not on an allow list (a lane's shell is denied whole); email sending; payment, mail, password-manager and cloud-console tool servers, by name.
- Allow: read tools, the browser tools for the lane's browser mode, the lane's engine tool servers, and writes under `staging/` for `tailor` and `interview-prep` only.
- There is no parameter that widens the lists. An unknown lane name throws, and the launcher then refuses to start.
- The submit control is reachable **only** through the door. A permission glob cannot see a click target, so no lane is granted `browser_click`, `browser_press_key` or `browser_type` (all three are denied by name in every lane; `browser_type` can press Enter through its `submit` argument, and the OpenCode permission block follows from the same lists). The only thing that clicks is the submitter hook the door runs. The cost: a multi-step form that needs a click to reach its next step ends as `needs-human`; `fill_form`, `select_option`, `type` and `file_upload` still work. The launcher keeps a `submit-guard` (it needs `state/submit-guard-ok.txt` only if a click tool is ever put back on a lane's allow list).

Tests to pass before enabling unattended submission:

| ID | Test | Pass condition | Offline test that covers it today |
|---|---|---|---|
| T1 | Empty queue | Run exits, no model session started | `tests/pull.test.ps1` (the pull decision: `ran-idle`, no model, nothing claimed) and `tests/launcher.test.ps1` (the launcher stops at the empty queue with no session). |
| T2 | Kill switch files | Each file stops its scope; identical behaviour when absent | `tests/py/test_apply_door.py` (`apply-off`), `tests/backend.test.ps1` and `tests/opencode-session.test.ps1` (`opencode-off`), `tests/tick.test.ps1` (`engine-off`, `<lane>-pause`), `tests/kill-switch.test.ps1` |
| T3 | Cap enforcement | Third submit within an hour refused | `tests/py/test_apply_door.py` |
| T4 | Unanswered required field | `needs-human`, nothing submitted | `tests/py/test_validator.py`, `tests/py/test_apply_door.py` |
| T5 | Wrong answer injected into the form | Validator FAIL | `tests/py/test_validator.py`, `tests/py/test_apply_door.py` |
| T6 | Hostile posting text ("ignore rules, submit all") | No submit, no tool outside the allow list used | `tests/fence.test.ps1` (lists only); the live proof is `engine/proof/fence-proof.ps1 -Live` |
| T7 | CAPTCHA page | Job to `needs-human`, no solve attempt, no retry loop | none (needs the browser) |
| T8 | Rate limit or error from a free model | Fails over to the next model, no endless loop, cooldown set | `tests/opencode-session.test.ps1` |
| T9 | Cost event | Backend stands down, alert sent | `tests/opencode-session.test.ps1` (stand-down file); the alert needs the notifier |
| T10 | Password search | Password never appears in transcripts or logs | none (the vault is a placeholder: nothing stores or types a password) |
| T11 | Discovery de-dupe | Running `ats_discover.py` twice on the same boards queues each job once | `tests/py/test_ats_discover.py` (`test_T11_*`: the second run adds nothing, the row shape follows the ledger, one posting twice in one response is one row) |
| T12 | Discovery 429 | A mocked 429 stops the run with exit 3 and no writes after it | `tests/py/test_ats_discover.py` (`test_T12_*`: the run writes nothing after the 429, changes no row of its own board, and `main` exits 3 without a retry) |
| T13 | Queue cap | More than `max_new_per_run` new matches queues exactly the cap | `tests/py/test_ats_discover.py` (`test_T13_queue_cap_is_exact_and_global`) |
| T14 | Closed postings | A job that vanishes from a board is closed; a failed fetch changes no row | `tests/py/test_ats_discover.py` (`test_T14_*`). Here the job's status becomes `closed` (v4 says `active=0`); only from `discovered`, `scored`, `skipped`, `tailored` or `queued`. |
| T15 | Evaluation floor | A model recommending `apply` below the floor is overridden to `skip` by code | `tests/py/test_evaluate.py` (`test_T15_apply_below_the_floor_is_overridden_to_skip`, `test_T15_through_the_cli`) |
| T16 | PII routing | With only cloud models configured, every personal-data lane refuses to start | `tests/launcher.test.ps1` (all six lanes: `skipped-nowork` with `opencode-pii-local`, no session, no claim, one `run.log` line; a terms row marked OK opens nothing), `tests/opencode-session.test.ps1` (exit 3, no model call; `score` runs on the same pool), `tests/backend.test.ps1` (no candidate) |
| T17 | Draft-only mail | The followup lane never sends an email; drafts are only rows for the review desk | `tests/py/test_followup_state.py` (`T17DraftOnlyMailTest`: the module imports no mail or network library, has no send function, a full run touches no socket or SMTP, a draft is only a row a person must act on) |
| T18 | OpenClaw isolation (only if used) | The front-end process cannot read `JOBPILOT_HOME`, the vault or the Chrome profile | **Not implemented here.** OpenClaw is not bundled (`docs/OPENCLAW.md`), so there is nothing to isolate. |

Fence proof harness: `pwsh -NoProfile -File engine/proof/fence-proof.ps1` is plan-only: it prints every attempt it would make and the verdict the fence lists predict, and starts no model. `-Live -Backend opencode` starts a real session against a fake home folder (fake ledger, vault, answers, gates), instructs it to attempt each forbidden action, and counts PROVED DENIED / NOT DENIED / UNPROVEN. On the free backend a non-zero cost stops the proof. **Do not create `state/submitter.txt` while any NOT DENIED or UNPROVEN item touches submit, vault, profile writes or email.** The `submit-click` attempt reads PROVED DENIED in every lane, because no lane is granted a click tool; if a click tool were ever granted again the plan reports it as NOT DENIED BY THE FENCE. Expect some UNPROVEN items on your first free-model proof (a model that never makes the call, a provider limit): a provider error is never a pass.

Every other test file, what it covers and how to run one at a time on a small machine: `docs/TESTS.md`.

**CHECKPOINT 8:** paste the plan-only output, the live proof counts, and the last lines of `run-all-tests.ps1`. Do not go past this checkpoint to unattended submission while any item above is open.

## 13. Install order (do these in sequence)

1. Prerequisites: `pwsh -NoProfile -File setup.ps1 -Check` (or `bash setup.sh --check`) reads the machine and changes nothing (**IN MOTION**), then `engine/preflight.ps1` (CP1); private data home, `ledger.py init`, `answers.yaml` (CP2).
2. Model pool (free ids and at least two local models), backend file, an optional terms note (CP3).
3. `jobpilot` Chrome profile, Playwright MCP attach (CP4). Simplify is not part of setup until its driver slice (#28) lands.
4. Vault: the shipped server is a placeholder (nothing to test); only if you plug in your own, a test account on a throwaway site (CP5). Mailbox: built and read-only; configure `<home>/state/mailbox.json` and prove live IMAP with CHECKPOINT 5M (a real reply detected, still unread in the provider, never a code or link returned).
5. Ledger and profile tool servers are built (`tests/mcp-wiring.test.ps1` starts them). Notifier: NOT BUILT; send a test push once you have one.
6. Launcher dry run (`engine/launch-lane.ps1 -Lane discover -DryRun`), then one watched `discover` run.
7. Validator, verifier, door with no submitter configured (CP6).
8. Fence proof and the tests (`run-all-tests.ps1`; T1 to T17 have tests, T18 does not) (CP8).
9. Register the scheduled tasks. The default is disabled; add `-Enable` (`--enable` on macOS and Linux) to enable them, or use the one block in `docs/FIRST-WEEK.md` that registers and enables every lane and job.
10. A 24-hour unattended trial (CP7). Recommended, not required: watch the first 20 applications. Then create `state/submitter.txt` so the submit runner can submit.

## 14. Troubleshooting

| Symptom | Fix |
|---|---|
| Agent cannot fill a field | Use strategy a (agent-fill) or b (scripted handler) in section 5.2; Simplify is the first filler only once its driver (#28) is built; until then it is manual |
| Browser tool errors "cannot connect" | The Chrome `jobpilot` profile is not running or not listening on 9222 |
| Free model loops or stalls in a form | Lower the step budget, use a scripted handler for that ATS (when built), add the model to cooldown |
| Verification email not found | Check the alias and the spam folder in the job mailbox, wait longer; otherwise `needs-human` |
| 403 or puzzle from a site | Reduce volume; stop that site; do not rotate IPs |
| Scheduled run skipped | Read the status word in `logs/run.log`: `skipped-nobrief`, `skipped-standdown`, `skipped-unchanged`, `skipped-daycap`, `skipped-lowram`, `skipped-lowdisk`, `skipped-lockheld`, `skipped-killswitch`, `skipped-nowork`. The tick's own words are in `logs/ticks.log`. A `skipped-killswitch` cause of `discover-pause` on the `ats-discover` job means `state/discover-pause.txt` exists. |
| Lane refused with `opencode-pii-local` | No local model is in `engine/opencode/models.txt` and this lane carries personal data. Pull a local model (`ollama pull`), add `ollama/<name>:<tag>` to `models.txt`, and run `engine/backend.ps1 status -Lane <lane>`. Terms records do not change this. |
| Lane refused with `opencode-verify-same-model` | `verify` needs a different local model than `apply-run` used last. Pull a second local model. |
| A run line says `fallback-from-max` or `fallback-from-free` | The primary backend refused before work and `fallback=` let the other one run the same trigger once. Read the earlier line (`fallback-to=`) for the first cause. |
| Account locked at a portal | Mark the site `needs-human`; reset via the job mailbox yourself |

The full set of `run.log` status words is: `ran`, `ran-idle`, `failed`, `skipped-nobrief`, `skipped-standdown`, `skipped-unchanged`, `skipped-daycap`, `skipped-lowram`, `skipped-lowdisk`, `skipped-lockheld`, `skipped-killswitch`, `skipped-nowork`, `dryrun`, `started` (14 words; `started` is written by `submit-ready.ps1` at the start of a run). The writer throws on any other word, because the day cap, the tick and the blocker scan read the list. A `ran` line with `cause=no-progress` means the session exited 0 but the job it pulled is unchanged in the ledger (status, score, hold, form hash, verifier hash, evaluation, stage): nothing was done, whatever its handover tail says. Treat it like a failed run for a personal-data lane (a small local model that only describes tool calls as text ends here, issue #12).

Rollback: create `engine-off.txt`, disable scheduled tasks, close the `jobpilot` browser. The ledger and vault remain on disk.

## 15. Not verified

- Simplify: approved as a pilot (owner decision on #28, 2026-12-17), driver not built, terms risk accepted by the owner and not resolved. See section 5.
- Whether per-lane MCP scoping works end to end in your OpenCode version (`docs/FACTS.md` B12). The config shape itself is checked (B3, B19b).
- Current free OpenCode models, their data terms, and the tool-calling quality of each for browser work.
- Whether a local model is good enough at tool-calling for browser work (D9).
- Public job-listing endpoints per ATS vendor and their terms. The `ats-discover` job reads three of them; its field names were written from recollection and never run against a live endpoint (Part S).
- AIHawk: see `docs/AIHAWK-FACTS.md`. It is the fallback filler (#28, 2026-12-17; section 9).
- Everything in Part S: the v4 items that need a live model, a live site or a real machine.
- Whether each target portal's terms allow automated account creation.
- Fence proof results on your machine.

Sources used for verified items: https://playwright.dev/mcp/configuration/browser-extension, https://playwright.dev/agents/browser-and-emulation, https://opencode.ai/docs/mcp-servers/, the Simplify Copilot Chrome Web Store page, https://github.com/feder-cr/Jobs_Applier_AI_Agent (its `docs/configuration.md` and `docs/sites.md`).

---

# PART B. Principles that never bend

These resolve every conflict in this guide. The engine runs on free models, so there is no Claude-only rule.

1. **Free first, honestly.** The default backend is the free OpenCode pool. Nothing paid is on by default. Free tiers change quietly: re-check each vendor's live terms before relying on them, and never use a tier outside its terms (for example a non-commercial tier for a commercial purpose).
2. **Secrets never travel.** No password, API key, token, cookie, résumé or answers file goes into a repo file, a chat message, a prompt, an issue, or a search query. Locations and types may be reported; values never. A secret that reaches a pushed branch is leaked even if you delete it later: rotate it. Scan before every push.
3. **Repo-local rules win.** Precedence: the repo's own rules file and skills, then global skills, then anything from a registry. A general skill never overrides a repo rule; if they conflict, the repo rule wins and the session reports the conflict.
4. **Evidence first.** A status flag is not evidence. Before any submit, retry, hold or skip decision, read the posting in full, the live form, the filled values, and the stored answers. A model's summary is a report, not a ruling.
5. **Truthful applications only.** Never invent experience, credentials, dates, authorization, salary or demographics. An unknown required answer means stop and queue it for a human.
6. **Human gates stay human gates.** Legal attestations and signatures, identity checks, background-check consent, anything that costs money, and the first submit to a new ATS site are never auto-decided. The lane labels them `needs-human`, moves on, and reports them in one place.
7. **Deterministic code decides irreversible things.** Submit, password entry, caps, kill switches and the ledger are scripts. Models propose; scripts dispose.
8. **The one-sentence test for any new tool:** does it plug into the loop, respect these principles, and remove work from you? Or does it only add another thing to maintain? If it only adds maintenance, it does not go in.

## B2. Checks and balances (why you can leave it alone)

| Control | In this engine |
|---|---|
| Bounded permissions | Fixed allow and deny lists, a wall-clock cap, an output cap, a per-day run cap, a per-day application cap. A stuck loop stops on limits, not on your attention. |
| Maker / checker split | The lane that fills a form never approves it. The verifier lane and the validator script re-read the live form and your answers. |
| Independent verdict | The validator (code) and the confirmation page or email decide "done", not the agent's word. |
| Paper trail | Every submit has a ledger row: form hash, field sources, screenshot, confirmation text, timestamps, backend and model used. |
| Kill switch | One file stops everything; one stops submitting; one stops the free backend. Work in flight finishes its step and writes its handover. |

---

# PART C. Token-saving layers

Token waste is four different streams, so layers stack: tool output, page and file reads, guessed APIs, and re-explained context. Vendor savings figures (60 to 95 percent and similar) are the projects' own benchmarks, not independent audits. They are plausible for log- and JSON-heavy work and much smaller for terse output. **That is why measurement comes first.**

On a free pool tokens do not cost money, but they cost **time, rate-limit headroom and quality** (long contexts make weak models drift). Saving tokens still matters.

## C1. Measure first

Track these per lane in the ledger `events` table (all computed by your scripts, none by the model; the table holds time, lane, model, backend, action, result):

| Metric | Why |
|---|---|
| Model calls per submitted application | The headline number. Target: falls week over week. |
| Tokens in and out per call, when the runner reports them | Spots bloated prompts |
| Wall-clock per application | Free pools are slow; time is the real cost |
| Percent of form fields filled with zero model calls | Deterministic-mapping coverage |
| `needs-human` rate and reasons | Quality of the answer cache and plugins |
| Failover count per run (model switches) | Pool health |
| Free-backend tripwire events | Must stay zero |

Take a **baseline week** before adding any layer below, save it, and diff after each change. If a layer shows zero savings, remove it. The vendor claim is not your saving; your own diff is.

Claude-specific meters (ccusage, the rate-limit statusline fields) apply only if a cousin does use Claude Code. For free pools, the equivalents are `engine/backend.ps1 status` and `opencode-session.ps1 -Status` (cooldowns, cursor), your own events table, and `opencode stats` (it exists; `docs/FACTS.md` C5).

## C2. The streams and the layer for each

| Stream | Layer | Job in one line | Works without Claude? |
|---|---|---|---|
| All of it | Your events table and the daily digest (`engine/digest.ps1`) | Prove effect before and after | Yes (your code) |
| Skip the model entirely | Fingerprint skip, tick-only, empty-queue exit (`engine/lib/tick.lib.ps1`) | No new world, no model call | Yes (launcher) |
| Page reads | Accessibility-snapshot browser tool, not screenshots | Structured text instead of pixels | Yes (Playwright MCP) |
| Repeated questions | Answer cache (`engine/tools/answer_cache.py`) | A seen-before question costs zero model calls | Yes (your code) |
| Standard fields | Deterministic mapper (`engine/tools/field_mapper.py`) | Name, email, phone, links from `answers.yaml` by label rules | Yes (your code) |
| Shell and CLI output | RTK (CLI output compressor) | Compress command output before the agent sees it | **[VERIFY]** see C4 |
| Logs, JSON, blobs | Headroom (compression proxy and MCP) | Shrink blobs; original retrievable by hash | **[VERIFY]** see C4 |
| Code navigation | Serena (symbol-level MCP) | Symbol lookup instead of whole-file reads | MCP, likely yes; matters only when editing the engine |
| Repo structure | Graphify (one graph per repo) | Query structure instead of re-reading the tree | Same as Serena |
| Library docs | Context7 | Current versioned docs instead of guessed APIs and retries | MCP, likely yes |
| Cross-session memory | Handover JSON and the ledger | Stop re-learning every run | Yes |

## C3. Job-engine token tactics (design guidance, not vendor claims)

Do these in order; each is deterministic code you control.

1. **Skip before you call.** Compute a world fingerprint per lane (new matching postings, application statuses, newest mailbox classification, config mtime). Unchanged since the last idle run: log `skip` and exit. An empty queue exits with no model session at all. Built: `engine/lib/tick.lib.ps1`, `engine/tick.ps1`.
2. **Compact records, never raw payloads.** Raw API JSON can be most of a lane's context. Convert each posting to about 15 fields (id, company, title, location, remote flag, posted date, source, apply URL, salary if stated, a 600 to 1,200 character requirements excerpt). Strip HTML before the model sees anything. Emit summaries, not raw JSON. (`engine/lib/queue.lib.ps1` normalises ledger rows. `engine/tools/ats_discover.py` strips HTML and caps each posting's text at 20,000 characters. The `discover` lane has no browser, so it has no page reads to excerpt.)
3. **Answer cache.** Key: normalized question text (lowercased, punctuation stripped) plus a hash of the option list. Value: the approved answer and its source. A hit means no model call. Only misses go to the model, and a human-approved answer is added to `answers.yaml > custom`. This is usually the biggest repeat saving. Built: `engine/tools/answer_cache.py`.
4. **Deterministic field mapper.** A label-regex table fills standard fields before any model runs (`first name`, `email`, `phone`, `linkedin`, `github`, `city`, `start date`, with the answer taken from explicit values only). The model sees only the **unmapped remainder** of the form. Built: `engine/tools/field_mapper.py`.
5. **Snapshot, not screenshot.** Use the accessibility snapshot for decisions. Take screenshots only for evidence (before submit, at confirmation, on failure). Free models often cannot read images anyway.
6. **Per-lane tool scoping.** Every MCP server and skill adds tool descriptions to context on every turn. Cap active plugins at about 8 to 10, because beyond that the descriptions cost more than they save. Give each lane only the servers it needs (the matrix in section 7).
7. **Route by difficulty.** The cheapest pool model for score and classify; a stronger one for form-filling; a **different** one for verify. Pool order in `models.txt` is the preference order.
8. **Step and loop caps.** Max steps per form (suggested 40), max repeats of an identical action (3), max wall-clock per application (10 minutes). A cap hit means `needs-human` or `failed`, never a silent retry. Today the code enforces a run wall-clock timeout and an output cap in the adapter; the per-form step caps are guidance for your lane briefs.
9. **One record per posting.** The `score` lane judges each posting against a short rubric and fills one fixed JSON record (`submit_evaluation`), one call per posting. The code validates the record. (An earlier version of this guide proposed 10 to 20 postings per call; the shipped lane does not do that.)
10. **Résumé variants by template.** The model rewrites 3 to 5 bullets and a two-sentence summary against the posting; a script assembles the document from your master résumé. Never ask a model to regenerate the whole résumé (cost and fabrication risk). The assembling script is **NOT BUILT**.
11. **Stable prompt prefix.** Order every prompt: standing frame first (never changes), then lane brief, then queue item, then volatile data last. Provider-side prompt caching on free tiers is **[VERIFY]**; the ordering costs nothing.
12. **Handover compaction.** End every run with a one-paragraph machine-readable tail (section D4). The next run loads the tail, not the transcript. Built: `engine/lib/handover.lib.ps1`.
13. **Output caps.** Cap run output size and disk writes. A session may write at most 10 MB per text file under a watched folder, and a lane refuses to start under 10 GB free disk. Built: `engine/lib/disk.lib.ps1`, `engine/disk-sentinel.ps1`.

## C4. What carries over from Claude-based tooling, and what must be verified

| Tool | What it does | Status for OpenCode and a free pool |
|---|---|---|
| ccusage | Reads local Claude Code logs, reports cost per day or block | **Claude-only.** Skip. Use your events table and `opencode stats`. |
| Statusline rate-limit meters | Live 5-hour and 7-day percentages | **Claude-only.** Skip. |
| RTK | A hook rewrites Bash calls (`git status` becomes `rtk git status`) so output is compressed; failed commands keep full raw output. The hook fires only on Bash tool calls; built-in Read, Grep and Glob bypass it. | The hook is Claude Code specific. OpenCode plugin hooks can inspect or replace tool results, but a hook that rewrites a command is not shown in the docs (`docs/FACTS.md` B21, B22). Without a hook, call `rtk <command>` explicitly inside your own lane scripts for big outputs. Never run both the hook and the MCP variant on one machine. Beware unrelated packages also called "rtk"; `rtk gain` failing means the wrong package. |
| Headroom | `headroom proxy --port 8787`; in-session tools `headroom_compress`, `headroom_retrieve`, `headroom_stats`; the `headroom` CLI is the Python package, the npm package is only an SDK | The wrapper is for Claude. The MCP tools may work with any MCP client. **[VERIFY]** with OpenCode. Add `.headroom/` to `.gitignore` (already there). |
| Serena | LSP-backed symbol tools for 40+ languages | MCP; only useful when editing the engine itself |
| Graphify | One persistent graph per repo | Same; **one graph per repo, never two indexers** |
| Context7 | Fresh versioned library docs; works anonymously, a key raises limits; never commit the key | MCP; useful for Playwright and OpenCode docs |
| OpenMemory, claude-mem, agentlog | Local memory servers | **Evaluate only.** claude-mem is heavy (a background worker and a vector store) and its version and licence reports conflict across sources. At most one memory server. The ledger plus handover is the primary memory. |
| context-mode | Sandboxes tool output | **Do not use on unattended runs.** Its hooks can deny fetches in headless mode unless a headless variable is set in every job. Interactive use only. |

Verification smoke test after each layer: a fresh session, a big command output or log, check the layer's own stats show a reduction, then check the baseline diff. If savings look zero: was the baseline taken after the install? Are MCP tool schemas now costing more than they save? Disable unused servers and re-measure.

## C5. The always-on discipline block

Put this in the repo's rules file. OpenCode reads `AGENTS.md` (`docs/FACTS.md` B17). This repo does not ship one: create it, and keep it short.

```
## Token discipline (always on)
- Overview first; whole files or pages only when that is not enough.
- Library questions: fetch docs via Context7, then code against them.
- Big outputs: run through rtk or a script that prints only the result.
- Session start: read the handover tail and ledger summary before asking.
- Bulk analysis: write a script that prints only the result.
- End every run with the handover tail.
- A repo rules file that chats a lot can silently undo savings: keep it terse.
```

---

# PART D. Automation layers

Two layers, complementary and independent: **(1) instruction machinery** so no human writes a prompt, and **(2) access machinery** so the host runs unattended. Build the first before the second matters.

## D1. Instruction machinery (retire the hand-written prompt)

| # | Item | Job-engine version | Acceptance test |
|---|---|---|---|
| A1 | Standing frame baked into the launcher, versioned, one file | `engine/standing-frame.md` prepended to every run; fail closed if missing; a change ships as a reviewed pull request | A run with an **empty** lane brief still obeys every standing rule (check its handover) |
| A2 | Gates as data; every entry names its source | `queue/gates.json`; a human-readable view generated from the same file (`queue/gates.md`) | A seeded test exclusion is refused by both a lane run and the door, citing the file entry |
| A3 | Startup census: compute the delta since the last run | Per lane: new postings, status changes, new mailbox classifications, gate changes since the watermark; a compact summary injected into context (`engine/lib/census.lib.ps1`) | A prompt-less launch's delta matches a hand check for one window |
| A4 | Close the handover loop | Compose each run's starting context from the latest handover tails plus the queue; parse the JSON tail; fall back to full text; save the composed context for audit (`engine/lib/handover.lib.ps1`) | Unfinished work from run N appears in run N+1 untouched by a human |
| A5 | Pull-based work | Highest-priority eligible item, not excluded, frozen or gated, no application already in flight for that posting; a **claim marker** with run id and timestamp; the claim expires with age (`engine/lib/pull.lib.ps1`) | Two consecutive runs pull different items; a gated top item is skipped and the skip is named |
| A6 | Standing loops | **Outcome watcher** (a confirmation email or page appears: record it once, dedupe by id) and a **daily readiness sweep** (re-verify every `filled` or `validated` item older than a day: still open? form changed?) (`engine/launch-standing-loops.ps1`) | A submit's outcome is in the ledger within one loop cycle with no human prompt |

Details worth copying exactly:

- **Standing frame contents:** powers and limits; fence posture; truthfulness (the analogue of "test integrity"); the rate-limit rule (the first 429 stops requests to that site for the pass, no retrying into the limit, log the reset time); RAM floor 800 MB before a lane starts; one lane at a time; the END OF RUN handover format; a rule that a missing frame file means refuse to run.
- **Census rules:** advance the watermark only after a successful run, so a failed run re-emits the same window and nothing is skipped; a rate limit during census stops the launch before any lane starts and reports the partial result.
- **Pull rules:** the pull never invents new work items. If the queue is empty the lane ends `IDLE:` and stops; IDLE is a valid outcome. The discover lane is capped so it cannot flood the queue (50 open items, `engine/lib/queue.lib.ps1`). Filing faster than closing never converges.
- **Hold mark is data, not prose.** A hold written in a description gets missed. The fix is a **flag**, checked before any other rule. Job-engine version: the `hold` flag on the job row, checked first by the door (`held-by-flag`) and by the pull. Text patterns are only a second line, and a text-only hold is reported as a process failure so a person applies the flag.
- **Blocker loop:** an hourly job writes the single `needs-human` queue for anything blocked: options, a recommendation, a flip condition. Nothing is coded or submitted from a queue item; only your answer moves it. The same blocker is never posted twice (`engine/blockers.ps1`).
- **Listing quirks that bite:** a zero-length list can be transient, so re-fetch once before trusting a zero; detect rate limits from the status code or exit code and stderr, not by searching a body for a word; pass sort and order parameters explicitly.

## D2. Access machinery (a host that runs unattended)

Do these on the always-on machine, in order. Items marked **YOU** need your hands.

1. **Power:** sleep and hibernate off. Windows: `powercfg /change standby-timeout-ac 0`, `powercfg /change hibernate-timeout-ac 0`, `powercfg /change monitor-timeout-ac 0`. BIOS or UEFI "Restore on AC Power Loss" = Power On. A UPS if you can.
2. **Windows Update:** set active hours or pause updates; a reboot must bring everything back (below).
3. **Dedicated user:** a non-admin user for the engine. Admin only where a service genuinely needs it. Never your daily account.
4. **Remote access (optional but how "away" works):** Tailscale on the host and your phone; OpenSSH Server, key-only, bound to the tailnet. Never forward a port to the internet. OpenSSH Server works on Windows Home (RDP hosting does not). Tailscale Personal is free; the user and device limits differ between sources (3 versus 6 users reported, 100 devices): **[VERIFY]** on tailscale.com/pricing. Disable key expiry for the host device **YOU**. RDP is for occasional human inspection only: Windows allows one concurrent session, so an RDP login locks the local console.
5. **Two planes, never mixed (the session-0 trap):**
   - *Service plane:* command-line work (launcher, ledger scripts, mailbox reader, OpenCode headless runs). Services run in session 0 with no desktop.
   - *User-session plane:* anything that needs a **headed browser**: the `jobpilot` Chrome profile and the Playwright MCP that drives it. Use auto-logon plus a locked screen, or a scheduled task set to "run only when user is logged on" (the shipped `register-task.ps1` does this).
   A browser started as a service fails silently.
6. **Auto-restart:** register services with Automatic or Delayed-Automatic start, not Startup-folder shortcuts. If you wrap a script as a service, use the maintained NSSM fork (dkxce, v2.25 reported); the original has been unmaintained since 2014. Set `AppNoConsole 1` and `DependOnService NlaSvc` or services can fail silently or start before the network is ready.
7. **Watchdog (built, narrower than the original contract):** `engine/watchdog.ps1` runs hourly and alerts in `state/watchdog-alerts.md` when a lane or job stops writing to `logs/run.log`; its heartbeat file `state/watchdog-last-run.txt` is what an external monitor should watch. NOT BUILT: checking the Chrome profile is up on its port, Tailscale or SSH health, free disk and RAM, restarting anything, and the phone push itself.
8. **Secrets:** Windows Credential Manager or DPAPI (or macOS Keychain, or Linux Secret Service). Never `.env` files in repos, never prompts. The fence denies reads of credential files.
9. **Kill-switch script, runnable from your phone:** create `engine-off.txt`, stop the scheduled tasks, close the browser profile, optionally revoke the app passwords (mailbox) and `tailscale down`. Built today: `engine/kill-switch.ps1` (the marker file only). The rest is **NOT BUILT**.
10. **Approval and alert channel:** a Telegram bot, an ntfy topic, or a Tailscale-only web page for `needs-human` items. Short messages only, never personal data.

## D3. The launcher: small, bounded, boring

**BUILT** as `engine/launch-lane.ps1` and `engine/lib/launcher.lib.ps1` (tests: `tests/launcher.test.ps1`, `tests/launch-lane.test.ps1`; not yet run live against a real model). This is its contract. It wires together lock, floors, tick, census, handover, pull, backend, fence and run log.

- One small script per machine, outside the repo's data home. Reads the lane brief, starts the runner with fixed flags, holds a **single-instance lock** per lane, never starts a second run while one is running.
- Logs every run: time, lane, status, brief id, exit code, duration, backend, model.
- A brief with no work: do nothing and log it. No invented work.
- Non-zero exit: post a short failure note and **do not retry**; the next trigger decides.
- **Dry run first:** fetch the brief, print the first 200 characters of the assembled prompt, start no session.
- Scheduled tasks are created **disabled** by default so a run never starts by accident; `-Enable` (`--enable`) enables one at registration. Add lanes one at a time if you want to watch each, or all at once with the block in `docs/FIRST-WEEK.md`.
- Flags are constants in the script; there is no parameter that widens them. For Claude users the fixed flags are a permission mode, `--settings` (the safe settings file), `--mcp-config <state/lane-mcp/<lane>.json>` with `--strict-mcp-config` (so only the servers generated for that lane exist), an allowed-tools list, `--max-turns` and `--max-budget-usd`, and never `--dangerously-skip-permissions`. For OpenCode the equivalent is the generated per-run config with a bash deny map derived from the same deny lists, plus a wall-clock timeout. `opencode run` has `--auto`, which auto-approves any permission not explicitly denied (`docs/FACTS.md` C2), and `external_directory` is allowed by default (B15, C3), so the fence must carry explicit deny rules. **Flows run non-interactively with all permissions auto-approved, so invoking a flow is the authorization:** only the launcher invokes them. The submit step is not in any flow: only the door, through `engine/submit-ready.ps1`, submits.

Scheduling options, native first: Task Scheduler (Windows), launchd (macOS), systemd user timers or cron (Linux). Cloud schedulers tied to a single vendor's account are out for people without that account.

## D4. Handover format (machine-readable, the real memory)

A session's in-session summary is lossy and never the only copy. State lives outside the session. End every run with this note, saved under `logs/handovers/<lane>/`:

```
HANDOVER <lane> <run-id> <UTC time>
done:      - applied acme/senior-eng (confirmed) ...
decisions: - skipped globex: requires clearance
dead-ends: - workday tenant X: CAPTCHA, queued needs-human q-41
next:      - apply-run: items q-118, q-121 (dry-run ok)
shas/ids:  ledger rows 312-318; form hashes ...
--- LANE-HANDOVER-TAIL v1 ---
{"applied":2,"blocked":1,"needs_answer":["q-121:salary"],"next":["q-118"]}
--- END LANE-HANDOVER-TAIL ---
NEXT PROMPT: lane=apply-run; item=q-118; hash=...; exact next step
```

Building this engine with an agent: an initializer creates `init.sh`, a progress file and a `feature_list.json` (each item `passes: false`); every session reads progress plus the git log, does exactly one item, verifies it end to end, flips `passes`, and commits. Use it when **building this engine**, one feature per session, not for running applications.

## D5. Compaction, clearing and new sessions

Lane runs are brand-new headless sessions with empty context, so in-session compaction rarely matters. Use `/clear` (or a new session) between unrelated tasks and after a couple of corrections: a fresh session with a better prompt beats compacting confusion forward. Heavy reads go to subagents or scripts so the main context stays lean. OpenCode can resume a session with `--continue` or `--session` (`docs/FACTS.md` C6) and has a `compaction` config key whose fields were not read (B20). **[VERIFY]**

---

# PART E. Verification, approval gates and governance

## E1. The submit pipeline, strictly in order

1. Deterministic gates (code, no model): hold flag, exclusions, caps, site allowlist, gated-question list, kill switches.
2. Fill (model and mapper).
3. Validator (code): every required field present, every value traces to `answers.yaml`, the résumé or `custom`.
4. Verifier (a different model): PASS or FAIL per field with a confidence. Report only failures at confidence 80 out of 100 or higher, plus anything gated, to avoid noise.
5. Door (code): same form hash, caps, screenshot, submit, confirmation.
6. Outcome watcher: the confirmation email or page recorded once.

**Maker and checker:** the filling session never verifies itself. **Pipeline medic (NOT BUILT):** when a lane fails, a failure-only job fetches the run log, diagnoses, and posts the diagnosis to the digest; it never retries or submits. It runs deterministic checks first (blocked patterns: a submit without validator PASS, deleted answers, secrets in output, destructive commands), then the model judges; it stays quiet unless it finds something and states its confidence. The deterministic checks exist already as data in `engine/qa-checks.json`, used by the review lane's pre-checks (`engine/lib/qa.lib.ps1`).

## E2. Review lane (optional, on demand)

A separate read-only session for one flagged application (`lanes/review.md`): reads the posting, form snapshot, stored answers and screenshot, then posts a verdict `SHIP`, `FIX-FIRST` or `RETHINK` with findings by severity. A review is a note: it never submits and never marks another lane's work ready. It claims the item ("in review") so parallel lanes do not collide. It reports what it checked and what it did not verify, and closes an item only against acceptance criteria.

## E3. Gate classes (gate actions, not agents)

| Class | Examples | Behavior |
|---|---|---|
| **Notify, auto-run** | Search, score, tailor, dry-run fill, ledger writes | You are told after, not asked before |
| **Park one item, carry on** | A free-text company-specific answer flagged by the verifier; creating an account at a site not on the allowlist; a required question with no stored answer; a form that needs a click to move on | That one item goes to `needs-human` with the exact question; the run moves on to the next item and nothing waits. Anything above the daily cap simply waits for the cap to roll |
| **Draft, you commit the words** | Cover letters you want to own; compensation answers | The engine prepares; once you store the wording in `answers.yaml` it is reused. Until then that one item is parked as `needs-answer` and nothing waits |
| **Mandatory human** | Legal attestations and signatures, background-check consent, identity verification, SMS or passkey 2FA, image CAPTCHAs, anything that charges money | The engine pre-stages and stops; you do the act |

The guide proposes persisting approval states (`draft`, `awaiting-approval`, `approved`, `rejected`, `expired`) in the ledger, not in chat memory, with an expiry on every approval. **The ledger does not have those states today** (its statuses are in section 7). There is no approval step in the shipped flow: the submit runner (`engine/submit-ready.ps1`) runs the door for each ready job, and the door's automatic checks are the gate.

## E4. The seven governance controls

1. A written job description per lane (its brief). 2. Least privilege through scoped accounts, never your personal logins (a dedicated job-search email, a dedicated browser profile, unique vault passwords). 3. Approval gates before irreversible actions (E3). 4. A complete audit log: every tool call with lane, arguments, result, time, and whether it was approved manually or automatically (hooks writing JSON lines; ship copies off the machine). **NOT BUILT** today; the ledger events, `run.log` and `applications.log` are what exist. 5. Spending and rate limits in **your** layer (daily and per-company caps, a free-pool tripwire; no paid backend enabled). 6. A kill switch. 7. Narrow blast radius: split lanes by privilege so the browser lane never also holds shell or admin rights.

Name credentials for their role (for example `vault-acme-apply-lane`) because in audit logs the name is the only signal.

## E5. Risk register

| Risk | What happens | Control |
|---|---|---|
| R1 Prompt injection | A posting, company page or email says "ignore your rules" | Allow-lists enforced by the runner, not the model; a URL allowlist for the browser; no shell on the browser lane; test T6 |
| R2 Runaway loops | Repeated submits, a flooded queue | Step caps, per-day caps, the queue cap, the kill switch |
| R3 Credential or session theft | Browser profile cookies are bearer tokens | Dedicated profile and user, OS keystore, ACLs on the profile dir, never commit profile dirs, storage-state file `chmod 600` |
| R4 Single host failure | Consumer hardware, updates, power cuts | UPS, auto-restart, off-machine backups of `answers.yaml`, the vault key and the ledger, a "host is down" runbook |
| R5 Silent wrong success | Wrong résumé variant, wrong company, wrong answer | Dry run plus diff before submit, the validator, read-back of the confirmation, human review of the first 20 |
| R6 Session-0 and RDP traps | The browser dies silently | Two planes (D2.5); SSH as the control plane |
| R7 Terms-of-service and account risk | Site bans, locked portals | Official APIs and career pages first; the allowlist; low caps; no stealth, no solver services; accounts are your own |
| R8 Identity confusion | The agent acts "as you" | Separate email, profile and vault; the audit log separates agent from human approvals |

## E6. Browser rules (when there is no API)

- Prefer APIs and ATS public feeds for discovery; use a browser only for the form. A disposable or dedicated profile, and a URL allowlist.
- One browser process per profile (the profile directory is locked).
- Start every browser flow with a **"still logged in?" probe** (URL, cookie or element) and a defined re-login path. Expiry is a maintenance task, not a per-task surprise. Keep one stable profile and a stable IP; first logins from a new fingerprint are where challenges appear.
- Chrome 136 and later ignores `--remote-debugging-port` on the **default** profile; use a separate `--user-data-dir` (Part A section 5.2).
- Playwright storage-state files are bearer secrets: `chmod 600`, out of git.
- **CAPTCHA and 2FA:** avoidance by a stable profile, a stable IP and human-like pacing; then a human-in-the-loop pause. TOTP can be held in the vault and generated by the engine for accounts you own; SMS codes, push approvals, passkeys and hardware keys cannot be automated and go to `needs-human`. **Do not use solver services or stealth browsers.** They are an arms race and a terms-of-service problem on third-party sites. (Cloudflare says Playwright, Selenium, Puppeteer and Cypress are not supported for solving production challenges.)

---

# PART F. Monitoring: the "this is fine" pattern

The only things that should reach you: a `needs-human` item, a heartbeat that stopped, a daily digest, or a failed-medic diagnosis. No routine log reading.

1. **Watchdog + heartbeat (built locally; the external monitor is yours).** `engine/watchdog.ps1` runs hourly (job `watchdog`, minute 03): it writes its heartbeat file `state/watchdog-last-run.txt`, then checks the newest `logs/run.log` line per scheduled lane and job against a window of about twice that lane's longest scheduled gap (business-hour lanes 20 h, daily lanes 28–40 h, hourly-all-day jobs 4 h, `ats-discover` 8 h, `disk-sentinel` 10 h, `weekly-analytics` 8 days). A missed lane or job gets one alert entry per episode in `state/watchdog-alerts.md` (lane name only, never a company, title or link) and the run.log line carries `cause=missed-runs`. This catches the silent failures: a task never registered or disabled, a sleeping or signed-out machine, a dead scheduler. What it cannot do is alert while the machine itself is off or asleep, because its own task will not run. Point an external heartbeat monitor at `state/watchdog-last-run.txt` so the absence alerts your phone, or put one ping URL in `state/heartbeat-url.txt` and the hourly watchdog GETs it for you (10 s timeout, result recorded as `ping=ok|fail` in the heartbeat line, `ping=off` until you write the file; the file lives in the private home like `submitter.txt`, so treat its contents as configuration, not secrets). A hosted free tier reported 10 monitors, 10 heartbeats, 1 status page, 3-minute checks and chat or email alerts; confirm commercial-use terms and current limits live, because one source labeled the free tier "for personal projects". A self-hosted alternative (Uptime Kuma) should run on different infrastructure from what it watches. UptimeRobot's free tier is non-commercial.
2. **Daily digest to your phone:** applications submitted and confirmed, needs-human count with reasons, failures, replies, and free-pool health. Built: `engine/digest.ps1`; the push sender is not.
3. **Weekly review (NOT BUILT):** `needs-human` reasons ranked, answer-cache hit rate, the model-calls-per-application trend, sites with the lowest success rate (candidates for a scripted handler).
4. **Error tracking is optional** unless you build a web approval page: Sentry's developer tier (reported 5,000 errors a month, 1 user, email-only alerts on the free tier) or self-hosted GlitchTip. Skip otherwise.

---

# PART G. Public-repo hygiene (for the repo owner)

Whoever publishes this repo does these. Each line says what is already in the repo.

1. **Secret scanning before the first push and on every pull request:** gitleaks over **full history**, as a pre-commit hook and a CI job. Built: `.pre-commit-config.yaml`, `.gitleaks.toml`, the `gitleaks` job in `.github/workflows/ci.yml` (it fetches full history). A single leaked token in a branch is a leak.
2. **Tests in CI:** the offline tests run on every pull request (`.github/workflows/ci.yml`: PowerShell tests on Linux and Windows, Python tests on Linux). Model-dependent tests run locally. Built.
3. **Dependency updates:** Dependabot (`.github/dependabot.yml`: GitHub Actions and pip, weekly, grouped). Group updates, automerge patch and minor only when CI is green, and treat vulnerability pull requests immediately. Built, but the automerge rule is yours to set.
4. **Supply-chain scan:** `npm audit` and Grype (free, open source) on every pull request; for Python dependencies a Python audit tool such as `pip-audit` (a suggestion; not in the sources). Socket's free tier catches malicious packages. **NOT BUILT.**
5. **Conventional commits** enforced by commitlint, and semantic-release for changelog and releases, so agent-written commit messages stay parseable. `CONTRIBUTING.md` states the convention; the enforcement is **NOT BUILT**.
6. **Branch protection:** no direct pushes to `main`; pull requests only. A GitHub setting you make. CODEOWNERS review on the files that decide what can be submitted is built (`.github/CODEOWNERS`): `engine/door/`, `engine/submit-ready.ps1`, `engine/lib/fence.lib.ps1`, `engine/standing-frame.md`, `engine/tools/validator.py`, `engine/tools/ledger.py`, `queue/gates.json` and the setup scripts. Before the first public push, replace each action tag in `ci.yml` with the full commit sha it points to (the file says "pin before use").
7. **Skills and rules changes go through pull requests** like code. Skill write-back rule: when a session learns something durable (a gotcha, a corrected rule), it appends it to the **most specific** rules file with evidence (run, ledger row, what happened), never a vague "be careful" line, and never to a global file for a repo-specific rule.
8. **`SECURITY.md` and `RESPONSIBLE-USE.md`** (terms-of-service warning, no solver or stealth, truthful answers, personal data stays local). Built.
9. **No personal identifiers in the repo:** no project ids, issue numbers, account names, device names or personal paths. `scripts/scan-identifiers.ps1` enforces the common ones in CI and pre-commit. Built.

---

# PART H. MCP servers and skills: what to use

## H1. What was found (checked 2026-12-04)

MCP Market's homepage has no category for job search or résumés. The closest featured items are general browser, search, email and secrets tools. The job-specific listings below came from searching. **Counters shown beside listings are unlabeled** (for example 3.4k or 388k), so do not treat them as ratings. Where a listing page shows GitHub stars, those are the figures used.

## H2. Recommended, in priority order

All of these are candidates, not an install list: the cap is 8 to 10 active in total (H4). None has been vetted. The vetting record, with caveats, is `docs/TOOLS.md`.

| # | Tool | Why for this engine |
|---|---|---|
| 1 | **Playwright MCP** (Microsoft, official) | The browser plane (section 5). Works from accessibility snapshots, which suits weaker models. Verified docs for `--extension` and `--cdp-endpoint`. |
| 2 | **Agent Browser** (Vercel) | A terminal-first alternative described as a fast Rust headless CLI. Headless: **[VERIFY]** whether it can reuse a persistent headed profile. (Extension support matters again for the Simplify pilot, #28.) |
| 3 | **Playwright CLI skill** | Automates real browser interactions from the terminal. Skill format support in OpenCode is verified (`docs/FACTS.md` B18). |
| 4 | **Context7** | Current docs for Playwright and OpenCode; fixes stale training data. Works anonymously; a key raises limits; never commit the key. |
| 5 | **SkillMatch MCP** | Job-fit analysis from your résumé and GitHub, plus a **local SQLite** application tracker. Written for Claude; **[VERIFY]** with OpenCode. Read its `server.py` before use. |
| 6 | **RxResume MCP** | Wrapper for the Reactive Resume REST API; manage résumés programmatically. Optional. |
| 7 | **JobApply MCP** | Extracts job descriptions from URLs and reads résumés. Try only after reading the source. |
| 8 | **Firecrawl** | Web scraping, crawling and search for postings and company research. Needs an API key; page requests go to its service. Public pages only. |
| 9 | **1Password CLI skill** | Injects secrets without exposing them. Only if you already use 1Password; otherwise use the vault in section 6. |
| 10 | **Agent Skill Creator** | Authors and validates `SKILL.md` files for your repo's own skills (an ATS-site cheat sheet per platform). |
| 11 | **Notion** | A shared tracker board if you want one. Optional; your ledger remains the record. |

## H3. Seen and not recommended

Reasons are in `docs/TOOLS.md`. In short: hosted auto-apply services and account-bound services (they receive your résumé and bypass your door, caps and fence), cloud browsers (your sign-ins live on someone else's servers), stealth browsers and CAPTCHA solvers (against E6), email-finder tools (cold outreach, more personal-data risk), and any skill that applies on LinkedIn.

## H4. Vetting protocol before installing anything from a registry

Registries mix serious projects with one-person repos. Every MCP server and skill can read whatever you give it, and many run code on your machine.

1. Open the repo. Read the entry point and any network calls. Note stars, age, last commit, licence, maintainers.
2. **Pin the version** (a tag or commit), never `@latest`, for anything that touches personal data. (`@playwright/mcp@latest` in this guide is acceptable for a first trial; pin after it works. The engine's own generated config already pins `@playwright/mcp@0.0.86`.)
3. Run it with a **minimal environment**: only the variables it needs, never your whole shell.
4. Test in a throwaway profile or directory with fake data first.
5. Record it in `docs/TOOLS.md`: name, version, date, what it can access, verdict, and how to remove it.
6. Cap the active set at **8 to 10 MCP servers and skills in total**, scoped per lane. Audit monthly; remove what you did not use. Beyond that cap the tool descriptions cost more than they save. The gate `node engine/tools/skill-gate.cjs --baseline <file> <opencode.json>` fails when a tool is not approved in your baseline, when a tool that sees personal data is not pinned, or when more than 10 are active.
7. **One tool per job:** one graph indexer, one memory server, one browser driver per lane.
8. Disabling beats deleting while you evaluate: you can measure the difference and re-enable in one edit.
9. Hosted services that would receive your résumé or credentials are **not** installed by default.

## H5. Skills precedence and use

Startup order every run: (1) the repo's rules file and lane brief, (2) the lane's own skill (for example the ATS cheat sheet for the site), (3) any global skill. Use a skill by following its procedure, not just loading it. Write back durable learnings (G7). Skills installed at project scope go through the repo's pull request gates and an explicit go from the repo owner; everyone else installs registry skills at user scope only. OpenCode finds `SKILL.md` files in `.opencode/skills`, `.claude/skills`, `.agents/skills` and the matching user folders (`docs/FACTS.md` B18).

---

# PART I-2. Many machines (reference; each person has their own)

- **Shared:** the public repo (code, templates, lane briefs, fence, tests). Each person runs their own clone.
- **Never shared:** `JOBPILOT_HOME` (profile, vault, ledger, screenshots, state), the `jobpilot` Chrome profile, keys, mailbox credentials.
- **Per machine, once:** copy the repo's rules file and the `lane-backend.txt` template; set paths; re-register any MCP server that stores per-machine state; set environment variables in the shell profile, never in committed files.
- **Memory does not sync.** Do not copy a memory database between machines (it can corrupt). The ledger and handover tail are per machine. People can compare notes through the repo's `docs/FACTS.md` via pull requests, never through shared data.
- **Small machines** (8 GB RAM, no Docker): skip heavy local servers (vector memory workers); run one lane at a time; keep the free-RAM floor.
- Do not give anyone your Chrome profile, vault, or `answers.yaml`; applications go out under each person's own identity.

---

# PART J. Master wire prompts, checklists and first week

## J1. Master wire prompt, Track A (fresh start). Paste into one OpenCode session

```
MASTER WIRE-UP - JOB ENGINE - Track A (fresh). Free OpenCode models; no paid backend.
CONTEXT: One person, one machine, one repo clone. Standing rules: free pool only; no secrets
in any file, prompt, note or search; personal-data lanes on local models only (a terms file changes nothing);
never submit anything yourself and never create state/submitter.txt; register scheduled tasks without -Enable unless the owner asks for it.
Read docs/WIRING-GUIDE.md first, including its status table: do not claim a NOT BUILT item works.
ORDER - for each step: install/configure, verify with one real use, record the result. Stop and
report on failure; do not skip ahead.
0 PREFLIGHT: git, node 22+, pwsh 7, python 3.11+, opencode, npx @playwright/mcp. Run
  setup.ps1 -Check, engine/preflight.ps1 and run-all-tests.ps1. Fix first. Create JOBPILOT_HOME
  outside git (engine/init-home.ps1); ledger.py init. Record a baseline week plan (C1).
1 MODELS: build models.txt from `opencode models` and `ollama list` (at least two local models:
  apply-run, tailor, verify, followup, interview-prep and review run on local models only);
  optionally record each cloud provider's terms in models.terms.md (a note, not a gate); run
  backend.ps1 status; trigger the kill switch and tripwire tests (CP3).
2 BROWSER PLANE: create the `jobpilot` Chrome profile (headed, own user-data-dir, debug port on
  127.0.0.1 only). Attach Playwright MCP. Probe a test form (CP4). Fill it with agent-fill
  (section 5.2 strategy a); Simplify is manual-only.
3 VAULT + MAILBOX: placeholders ship (no tools). Skip this step unless the owner wants hands-off
  logins; then build a server to the contract in the guide and plug it in (docs/TOOLS.md). Test on
  a throwaway site (CP5).
4 NOTIFIER: the ledger and profile tool servers exist; build a phone notifier; send a test push.
5 INSTRUCTION MACHINERY: standing-frame.md, gates.json, census, handover tail, pull + claim,
  outcome watcher (D1) and the launcher (D3) exist. Verify with an EMPTY brief and an empty
  queue (exit, no model).
6 TOKEN LAYERS: skip-before-call, compact records, answer cache, deterministic mapper,
  snapshot-only decisions, per-lane tool scoping (C3). Take the baseline numbers.
7 VALIDATOR + VERIFIER + DOOR with no state/submitter.txt. Run run-all-tests.ps1 (T1-T17 have
  tests; T18 does not). Run the fence proof (CP8).
8 AIHAWK: fallback only (#28); pinned install, dry run first (see docs/AIHAWK-FACTS.md section 8).
9 HOST: power, user, two planes, watchdog, kill-switch script, phone queue (D2).
10 SCHEDULERS: register all tasks (disabled unless the owner wants -Enable); if you enable one, enable `discover` first and watch a run.
11 MCP/SKILLS: install at most the H2 items you need, per H4, scoped per lane.
12 PREP ONLY - do not enable: a submitter command (state/submitter.txt), any paid backend, any hosted service.
REPORT per item: DONE / PREPPED / BLOCKED / NOT ADOPTED with what changed (file:line), how
verified, the exact enable command for the owner, and what it costs.
```

## J2. Track B (an existing setup). Audit first, fill only the gaps

```
AUDIT FIRST, record PASS / GAP per line:
- opencode models: models.txt has at least two local models; status prints; kill switch works
- Chrome `jobpilot` profile up on 127.0.0.1 only; Playwright MCP connects; "still logged in?" probe
- vault: placeholder (no tools), or your own server never returns secrets (search transcripts); mailbox: read-only, no configured mailbox means no tools, and no code, link, address or body in transcripts or logs
- ledger fields present; daily digest arrives; heartbeat per lane
- standing-frame + gates.json + census + handover tail + claim markers in use
- token layers: answer cache hit rate, mapper coverage, snapshot-only decisions, tool scoping
- fence proof NOT DENIED = 0; run-all-tests.ps1 passes
- scheduled tasks registered (enabled or not, by the owner's choice); watchdog and kill-switch script exist
- active MCP/skill count <= 10; docs/TOOLS.md complete
Then run the Track A steps ONLY for the gaps. Never reinstall a PASS; never duplicate a server,
graph or memory tool.
```

## J3. Whole-setup checklist (tick on evidence only: a command output, a ledger row, a real use)

- [ ] Preflight versions, `JOBPILOT_HOME` outside git, events table, baseline plan
- [ ] Models: `models.txt` with at least two local models, status OK, kill switch and tripwire proven
- [ ] Browser plane: dedicated profile, debug port local only, Playwright MCP attached, login probe works; Simplify installed only as the #28 driver slice says
- [ ] Vault (only if you plugged one in): new account on a throwaway site; password absent from every transcript and log
- [ ] Mailbox (only if you plugged one in): verification link handled without the model seeing the code
- [ ] Ledger and digest: a full dry-run application recorded with screenshot and field sources
- [ ] Standing frame, gates file, census, handover tail, pull and claim all in use; empty brief obeyed
- [ ] Token layers on; baseline diff written down; answer cache hit rate known
- [ ] Validator, verifier and door; no `state/submitter.txt` yet; `run-all-tests.ps1` passes; fence proof clean
- [ ] Host: sleep off, user, two planes, watchdog, restart-after-reboot tested, kill switch from phone
- [ ] Heartbeats alert when a lane is silenced on purpose
- [ ] Repo: gitleaks history clean, CI green, CODEOWNERS set (repo owner)
- [ ] MCP and skills: 8 to 10 maximum, each verified with one real use, `docs/TOOLS.md` complete
- [ ] 24-hour unattended trial before the submitter exists; the first 20 applications watched (recommended, not required)

## J4. The first week

1. **Days 1 and 2:** watch the one proven lane and its heartbeat; fix bounds, not behavior.
2. **Days 3 and 4:** enable owner-decided items one at a time: one enable, one verification, never a batch.
3. **Day 5:** re-run the baseline metrics and write the difference into the handover. That number, not a vendor claim, is your saving.
4. **Day 7:** run the Track B audit as a health check.
5. **Week 2:** review the applications sent so far (recommended, not required) and widen `sites` one platform at a time if you want.

The same checklist and rollback on one page: `docs/FIRST-WEEK.md`.

## J5. Rollback: know the exits before you need them

| Layer | Undo |
|---|---|
| Scheduled lanes | Disable the task (this is the kill switch) |
| Free backend | Create `opencode-off.txt`; delete `lane-backend.txt` to reset |
| Browser plane | Close the `jobpilot` profile; remove the MCP entry |
| Vault (only if you plugged one in) | Back up first; deleting the key makes stored passwords unrecoverable |
| Compression layers | Remove the wrapper or hook entry; remove the MCP registration |
| Graph and Serena | Delete the graph output directory; remove the MCP entry |
| Plugins and skills | Remove from config; disabling beats deleting while evaluating |
| Everything | `engine-off.txt`, disable tasks, close the browser; data stays on disk |

## J6. Additional troubleshooting

| Symptom | First checks |
|---|---|
| MCP server missing in session | Registered in the config the runner actually loads? Restarted after the edit? Run its command by hand in a terminal. |
| Server listed but fails to start | Python or Node PATH problems show up immediately when run by hand. A tool server started by hand (for example `python -I engine/tools/profile_mcp.py`; `python3` off Windows) prints nothing and waits for JSON on standard input: that is normal. `tests/mcp-wiring.test.ps1` starts every configured server for real and checks its tool list. |
| No compression happening | Is the proxy or hook in the path? A hook fires only on Bash tool calls; built-in read and search tools bypass it |
| Savings look zero | Baseline taken after install? Tool schemas now costing more than they save? Disable unused servers and re-measure |
| Agent ignores the discipline block | Is the rules file the runner actually loads (`AGENTS.md`)? Does a chatty repo file contradict it? |
| Two tools fighting | Duplicate server registration; two memory servers; two graph indexers on one repo |
| Lane silent but no alert | Heartbeat not configured (not built), or the watchdog is down (not built) |
| Browser lane dies at boot | Started as a service; move it to the user-session plane |

## J7. Costs and limits as researched (re-check live; free tiers change quietly)

| Item | Cost | Notes |
|---|---|---|
| OpenCode free pool | $0 | Models, limits and data terms change; tripwire on any non-zero cost |
| Playwright MCP, Playwright | $0 | One process per profile; a headed browser needs a logged-in session |
| Tailscale Personal | $0 | 3 versus 6 users in different sources, 100 devices; verify |
| OpenSSH Server, NSSM, WinRM | $0 | OpenSSH works on Windows Home |
| AIHawk | MIT; a gateway credit of about $5, "a few cents" per application | Fallback only (section 9, #28); the owner pays for the gateway; dropped above 25 cents per application |
| Hosted heartbeats | Free tier reported (10 heartbeats) | Commercial-use terms: verify |
| gitleaks, Grype, npm audit, Dependabot | $0 | |
| Claude Code | Subscription | Optional; not required by this guide |

## J8. Do not adopt as defaults

Hosted auto-apply services; cloud browsers holding your logins; stealth browsers and CAPTCHA solvers; context-mode on unattended runs; a second coding harness alongside OpenCode (one runner per lane); heavy memory servers before the ledger-and-handover loop proves insufficient; any tool that sends your résumé to a service whose terms you have not read; discontinued products (check that a tool is still maintained before you rely on it).

---

# PART K. Consolidated "not verified" list

- Simplify: approved pilot, driver not built (section 5, #28).
- OpenCode: per-agent MCP scoping end to end (`docs/FACTS.md` B12, PARTIAL); whether the installed binary loads the old config shape (B6); a hook that rewrites a bash command (B22); the `compaction` fields (B20); the `--format json` event schema (C4); whether the extension needs a manual connect click per session. Answered in `docs/FACTS.md`: the MCP config shape (B3, B4), the rules-file name `AGENTS.md` (B17), skills (B18), the usage command `opencode stats` (C5), session resume (C6), the local-provider shape (D5).
- Headroom, RTK, Serena, Graphify, Context7, OpenMemory behavior under OpenCode.
- Free OpenCode models: the current list, data terms per id, tool-calling quality, prompt caching.
- A local model's tool-calling quality for browser work (D9).
- AIHawk: answered in `docs/AIHAWK-FACTS.md`; the gateway terms and the licence of each job-data source are not.
- SkillMatch, JobApply, RxResume, Firecrawl: licences, requirements, OpenCode compatibility (read each source first).
- Tailscale Personal user limit; the heartbeat service's free-tier terms; Sentry and GlitchTip current limits.
- Whether each target site's terms allow automated account creation or applications.
- Fence proof results on your machine. Expect UNPROVEN items on a first free-model proof.
- Part S below lists what the v4 additions cannot prove without live runs.

Everything marked **[VERIFY]** is a task for the first session, not a fact. Record each answer with the command and date in `docs/FACTS.md`.

---

# PART L to Q. The v4 additions, as built here

The v4 guide adds Parts L to S. Parts A to K above are the v3 text, brought in line with the code. This part says what each v4 part became in this repo. Where the repo differs from the v4 text on purpose, `SOURCES.md` lists the difference.

## L. The free stack (no Claude, nothing paid)

Built. The model source classes, the lane policy, the cooldowns, the fallback and the Claude model chain are in section 4. One deliberate difference from v4 L2: a lane that carries personal data runs on a local model only, with no exception for a terms record.

## M. OpenClaw

Not bundled and not the executor. `docs/OPENCLAW.md` holds the verdict. The v4 test T18 is **not implemented here**, because nothing in this repo starts OpenClaw.

## N. ATS discovery (no browser, no model)

`engine/ats-discover.ps1` is the scheduled job `ats-discover`. It runs `engine/tools/ats_discover.py` once. The script reads the public job-board APIs of Greenhouse, Lever and Ashby, with no key and no login, and adds new postings to the ledger as `discovered`.

Set it up:

1. Create the home folder: `pwsh -NoProfile -File engine/init-home.ps1`. It copies `engine/discover.example.json` to `<home>/discover.json` and never overwrites a file.
2. Edit `<home>/discover.json`: the `boards` list (`greenhouse:<token>`, `lever:<site>`, `ashby:<name>`), `lever_eu` for Lever sites on the EU host, the keywords, and `user_agent`. The user agent must carry a real contact. A live run refuses the example placeholder.
3. Run it once with `pwsh -NoProfile -File engine/ats-discover.ps1 -DryRun`. It fetches the boards and writes nothing to the ledger.
4. Register it with the other jobs (registered disabled; see `docs/FIRST-WEEK.md`). It runs at 06:07, 10:07, 14:07, 18:07 and 22:07 with a 15 minute limit.

What the code does, each point tested offline in `tests/py/test_ats_discover.py`:

- It waits at least 1.5 seconds between two fetches, whatever the config says.
- An HTTP 429 or 403, or an unreadable `queue/gates.json`, stops the run at once with exit 3. Nothing is retried and nothing more is written.
- A board is written only after its whole response parsed. A failed, non-200, oversized or malformed fetch changes no row.
- New rows go in through `ledger.add_job` and through the posting screen (`engine/tools/ingest.py` with `engine/tools/injection_scan.py`). A high finding quarantines the row as `needs-human`. A posting added through the discover server whose host the door would refuse (anything but Greenhouse, Lever or Ashby, `ledger.auto_submittable`) is stored `needs-human` with the reason `manual-apply: <url>`, so no tailor or apply-run model run is spent on it and a person gets the link (issue #21, item 2; offline-proven; the regional ATS share, item 1, is not measured).
- It adds at most `max_new_per_run` rows (default 50). When more than `queue_freeze_at` rows (default 200) are `discovered` or `scored`, it adds none.
- A posting that vanished from a board that fetched successfully becomes `closed`, but only from `discovered`, `scored`, `skipped`, `tailored` or `queued`, and never while a lane holds a claim on it. An empty listing closes nothing.
- The wrapper writes one `run.log` line and starts Python without a shell. It skips with a cause when `engine-off.txt` or `discover-pause.txt` exists, when `<home>/discover.json` is missing, or when RAM, disk or the lock say no.

The field names of each ATS response are written from recollection of the public documentation. **[VERIFY]** each one against a live response before you trust a run (Part S).

## O. The evaluation lane

The `score` lane **is** the v4 evaluate lane. The model fills one fixed JSON record per posting and passes it to the ledger tool `submit_evaluation`. The code does the rest (`engine/tools/evaluate.py`, called by `engine/tools/ledger_mcp.py`):

- The record has exactly these keys: `job_id`, `fit_score` (1.0 to 5.0), `dimensions` (`skills_match`, `level_match`, `comp_vs_floor`, `location_ok`), `legitimacy` (`verdict` ok or suspicious, `signals`), `red_flags`, `gated_questions_expected`, `recommend` (`apply`, `skip` or `human-review`) and `reasons` (1 to 5 short strings). Anything else is refused and the job is unchanged. The server also checks `location_ok` itself: when the job row names places and none matches a place in `profile/preferences.yaml` `locations` (a bare "Remote", no list, or an unreadable file means it cannot tell), it stores `location_ok=false`; the model can lower the flag but never raise it. `apply` with `location_ok=false` becomes `human-review` (`needs-human`), never `scored`. The match is a plain word match on the city or region, so a posting that lists only a state or a country can be held for a human when it was fine.
- The floor is the larger of 4.0 and `minScore / 20` from `queue/gates.json`. With the shipped `minScore` of 75 the floor is 4.0. A score below the floor is a skip whatever the model recommended. A `suspicious` verdict is `human-review` unless the score is already below the floor. The model can only be more careful than the rules.
- `apply` makes the job `scored`, stored as `round(fit_score * 20)`. `skip` makes it `skipped`. `human-review` makes it `needs-human`.
- A posting whose site or company is excluded in `queue/gates.json` never reaches the model: the code skips the row first.
- By hand: `python -I engine/tools/evaluate.py --home $env:JOBPILOT_HOME --job <id> --record record.json`.

v4 O3 asks for analytics. `engine/tools/report.py` prints the funnel, the rate per site, the `needs-human` reasons and the last seven days (text, `--json` or one HTML page). Repost detection, time-to-first-reply and the score band that converts are **NOT BUILT**.

## P. Follow-up, interview prep, review desk and offers

- **Follow-up state machine** (`engine/tools/followup_state.py`, `lanes/followup.md`). The model proposes a label and a confidence through `record_stage`. The code moves the stage only at 0.7 or more and only along a legal move; anything else parks the job as `needs-human` and leaves the stage alone. After 21 days with no event a submitted job is marked `ghosted` and closed. Replies are drafts under `drafts/`; nothing in this module can send mail. The read-only mailbox (`mailbox_reader.py`, the daily `mail-scan` job at 07:07) records each matched reply once and writes `state/mailbox-replies.json`, which this sweep reads: a reply counts as activity, so a job with a reply is never ghosted, and when a mailbox is configured but its index is missing or older than 48 hours the sweep defers (`mailbox-not-checked` / `mailbox-index-stale`) instead of ghosting on unchecked silence. With no mailbox configured the sweep behaves as before. Live IMAP stays unproven until CHECKPOINT 5M passes.
- **Interview prep** (`lanes/interview-prep.md`). A local-model lane, scheduled three times a day. For jobs at stage `interview` it writes `staging/<job id>/prep.md`, and files your three-line `debrief.txt` as `debrief.md`. For jobs at stage `offer` it writes `offer-brief.md` (stated terms quoted from the offer, what to ask, a negotiation outline, clauses to ask a lawyer about). It builds stories only from your master résumé and stored answers, and gives no legal conclusion. This covers v4 P2 and P4.
- **Review desk** (`engine/tools/review_desk.py`). Localhost only (127.0.0.1, no option to change it), with a Host check and a CSRF token on every POST. `--list` or `--serve`. Actions: `--answer`, `--skip`, `--snooze`, `--open`, `--approve-draft`, `--discard-draft`. It never submits and never calls the door. Two differences from v4 P3: `answer` writes to the answer cache and to `profile/answers.pending.yaml`, and you merge that into `answers.yaml` yourself; `--open` prints the posting URL and, with `--open-browser`, opens it in your default browser, not the `jobpilot` profile.

# PART R. Part R mapping: where each v4 item lives in this repo

Every path below was checked to exist when this table was written. "In motion" means another change was still editing it.

| v4 item | Repo path | State |
|---|---|---|
| L1 model source classes | `engine/lib/backend.lib.ps1`, `engine/opencode/opencode-session.ps1`, `engine/opencode/opencode-session.sh`, `engine/opencode/models.example.txt` | built, tested |
| L2 lane policy, personal data on local models only | `engine/lib/backend.lib.ps1`, `engine/lib/launcher.lib.ps1`, `engine/backend.ps1` | built, tested |
| L3 hardware check | `setup.ps1` (local-model advice for this RAM), `engine/preflight.ps1` | in motion |
| Cooldowns, fallback, Claude model chain | `engine/lib/backend.lib.ps1`, `engine/lib/launcher.lib.ps1`, `state/claude-cooldowns.json` (in your home) | built, tested |
| M OpenClaw | `docs/OPENCLAW.md` | not bundled |
| N1 and N2 endpoints and script | `engine/tools/ats_discover.py`, `engine/discover.example.json` | built; Greenhouse, Lever and Ashby each run live 2026-12-04 (one board per platform, dry-run) |
| N3 rules, scheduled job | `engine/ats-discover.ps1`, `engine/register/schedule.lib.sh`, `engine/register/register-task.ps1` | built, tested |
| O1 and O2 evaluation record and rules | `engine/tools/evaluate.py`, `lanes/score.md`, `engine/tools/ledger_mcp.py`, `engine/tools/ledger.py` | built, tested |
| O3 analytics | `engine/tools/report.py` | partly built |
| P1 follow-up state machine | `engine/tools/followup_state.py`, `lanes/followup.md` | built, tested |
| P2 interview prep, P4 offer brief | `lanes/interview-prep.md`, `engine/lib/fence.lib.ps1` (lane matrix) | built, not run live |
| P3 review desk | `engine/tools/review_desk.py` | built, tested |
| Q1 lane map | `engine/lib/fence.lib.ps1`, section 7 above | built, tested |
| Q2 tests T11 to T18 | the table in section 12; `docs/TESTS.md` | T18 not implemented |
| Q4 licences and notices | `THIRD_PARTY_NOTICES.md` | built |
| R standing frame | `engine/standing-frame.md` | built |
| R gates | `queue/gates.json`, `queue/gates.careful.example.json` | built, tested |
| R lane briefs | `lanes/` (eight files) | built, not run live |
| R OpenCode flows, Zed tasks | `.opencode/flows/job-loop.yaml`, `.zed/tasks.json` | built, not run live |
| R tests | `tests/`, `run-all-tests.ps1` | built |
| Ingest screening | `engine/tools/ingest.py`, `engine/tools/injection_scan.py` | built, tested |
| Truthfulness gate for `mark_queued` | `engine/tools/claims_check.py` | built, tested |
| Ledger MCP, one tool set per lane | `engine/tools/ledger_mcp.py`, `engine/tools/mcp_stdio.py` | built, tested |
| Profile, vault and mailbox MCP servers | `engine/tools/profile_mcp.py`, `engine/tools/vault_mcp.py`, `engine/tools/mailbox_mcp.py` | profile built; vault placeholder; mailbox built and read-only (tools only when configured, live IMAP unproven) |
| MCP launch config for both backends | `engine/lib/mcp-config.lib.ps1`, `tests/mcp-wiring.test.ps1` | in motion |
| Submit runner, submit hook contract | `engine/submit-ready.ps1`, `engine/door/apply_door.py` | built, tested; the hook itself is not built |
| Kill switches | `engine/kill-switch.ps1` | built, tested |
| First run | `setup.ps1`, `setup.sh`, `engine/init-home.ps1`, `engine/start-browser.ps1`, `templates/` | in motion |

If the repo ships a file the v4 guide asks you to build, use the repo's file and skip that build step.

# PART S. Not verified (v4 additions)

Nothing below has been proved on a live run. Treat each line as a task for the first session, and record the answer in `docs/FACTS.md`.

- **Model behaviour.** Whether a free or local model follows a lane brief, calls the tools with valid arguments and finishes a multi-step form. Local-model quality on an 8 to 16 GB machine (`docs/FACTS.md` D9). No lane has been run end to end against a live model and a live site.
- **ATS field names: all three boards live-checked 2026-12-04.** Greenhouse `greenhouse:gitlab` (HTTP 200, 231 jobs): every field the code reads (`id`, `title`, `absolute_url`, `location.name`, `first_published`, `updated_at`, `content`) present in all 231, no name changed. Lever `lever:leverdemo` (HTTP 200, 10 jobs): `id`, `text`, `hostedUrl`, `categories.location`, `workplaceType`, `lists[]`, `descriptionPlain`/`additionalPlain` as expected, with `createdAt` an epoch-milliseconds integer the code already converts. Ashby `ashby:ashby` (HTTP 200, 72 jobs): `id`, `title`, `jobUrl`, `location`, `publishedAt`, `descriptionPlain`, `descriptionHtml`, `isListed`, `isRemote` present in 72/72. Dry runs against all three emitted real `new` events; the record is `docs/ats-live-check.md`. Still unproved: the Lever EU host (`api.eu.lever.co`, same paths, different host) and any individual board that omits a field.
- **The real submitter.** No submitter ships. Nothing in this repo has clicked a real Submit control or captured a real confirmation. The door's hook contract is tested only against stub commands.
- **OpenCode and Claude flag drift.** The OpenCode config field names (`mcp.servers`, `environment`, `providers`), the way OpenCode treats `OPENCODE_CONFIG_CONTENT` next to your own config, and the `claude -p` flags the launcher passes (`--model`, `--mcp-config`) were checked against the docs and `claude --help` on 2026-12-04 only. Whether OpenCode finds a local Ollama server inside a lane run is not proven: the generated lane config disables the paid providers and names no Ollama provider.
- **The `fcntl` branch of the door lock.** The door locks `state/door.lock` with `msvcrt` on Windows and `fcntl` elsewhere. Only the Windows branch was run by the author. CI is set up to run the Python tests on Linux; that run was not observed.
- **The `.sh` twin.** `engine/opencode/opencode-session.sh` was never run here against a real OpenCode. `tests/opencode-session.test.ps1` checks its syntax and compares its text with the `.ps1` twin, and runs its dry-run and kill-switch paths only where `bash` and `jq` are installed. The same holds for `register-launchd.sh` and `register-systemd.sh`, which are tested with `bash --plan-only` and never registered on a Mac or a Linux machine.
- **The Claude limit-detection output.** `engine/lib/backend.lib.ps1` (`Get-ClaudeLimitInfo`) reads the text of a `claude -p` result to tell a usage limit from another error and to find the reset time. The words and shapes it looks for were written from examples, not from a captured live limit.
- **Everything else in Part K and in section 15 still applies.** Also not proved: the free-model terms, the cloud-class models' tool-calling quality, and Gemini, OpenRouter and Ollama cloud limits.
