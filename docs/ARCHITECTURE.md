# Architecture

**Models propose; scripts dispose.** A scheduler starts one small, fenced model session per lane. Deterministic scripts do everything irreversible: submit, caps, kill switches, the ledger. This page shows the loop, the three authorities that bound a session, and who may write what. What is built and what is not is in the status table at the top of `docs/WIRING-GUIDE.md`.

## The loop

```
  you (the owner) edit once: profile/, answers.yaml, state/lane-backend.txt, engine/opencode/models.txt, state/submitter.txt
                                         |
  scheduler  (registered disabled unless you pass -Enable / --enable)
        | starts one lane
        v
  launcher    kill switches, lane lock, RAM and disk floor, day cap, brief present
        |
        +-- tick    : world fingerprint unchanged?  -> logged skip, no model
        +-- census  : what changed since the last good run
        +-- handover: the latest handover tail + queue state
        +-- pull    : one eligible job, claim marker; empty queue -> ran-idle, no model
        |
        v   prompt = standing frame + brief + census + handover + pull note
  fenced session  (free OpenCode pool and local models by default, `claude -p` only if you chose it; allow/deny map derived from fence.lib.ps1)
        |  proposes: evaluations, tailor files, dry-run fill, reply stages and drafts, interview prep notes
        v
  validator (code) -> verifier (a different model) -> status `validated`, no human step
        |
        v   hourly at minute 55, 09 to 17: engine/submit-ready.ps1 (the submit runner)
  DOOR (code) --- every check again, then the submitter hook named in state/submitter.txt
        |                                                |
        |                                      logs/applications.log, ledger
        v
  handover tail saved -> logs/handovers/<lane>/ ; census watermark and tick state advance
  one line appended to logs/run.log ; a failed run is logged once and never retried
```

1. **Scheduler.** `engine/register/` registers Task Scheduler, launchd or systemd jobs. A job is registered disabled unless you pass `-Enable` (`--enable` on macOS and Linux). The `submit-ready` job is the submit runner.
2. **Launcher gates.** `engine-off.txt` and `<lane>-pause.txt` stop a start. A per-lane lock (an OS file handle, so a crash cannot leave it held), an 800 MB RAM floor, a 10 GB disk floor and a per-day run cap each end in a named skip.
3. **Tick.** `engine/lib/tick.lib.ps1` hashes new postings, application statuses, the newest inbox classification and the config file times. Unchanged since the last idle run: skip, and say why. A fingerprint that cannot be read launches (it cannot prove nothing changed).
4. **Census, handover, pull.** The census is the delta since the last *successful* run, so a failed run re-emits the same window. The handover loop loads the last run's JSON tail instead of its transcript. The pull takes the best eligible job and writes a claim (`claimed_by`, `claimed_at`, expiring by age). It skips held, excluded, frozen, gated, already-in-flight and not-yet-due jobs, and names each skip.
5. **Fenced session.** `engine/opencode/opencode-session.ps1` (and `.sh`) runs the lane on the free pool and local models: each model gets a source class from its id, `discover` and `score` may use the cloud classes, and every lane that carries personal data runs on a local model only (`docs/WIRING-GUIDE.md` section 4). It adds rotation, a per-model cooldown, failover inside one trigger, a stand-down on any non-zero cost, an output cap and a timeout. It generates the run's config, including the permission map and the MCP server list, from the fence lists. With `backend=max` the launcher runs `claude -p` instead, with the same fence, and with `fallback=` it may start the other backend once after a refusal before work.
6. **Handover and log.** The session ends with the handover block and the JSON tail between `--- LANE-HANDOVER-TAIL v1 ---` and `--- END LANE-HANDOVER-TAIL ---`, or an `IDLE:` line. The launcher appends one line to `logs/run.log` using a fixed list of 14 status words (the 14th, `started`, is written by `submit-ready.ps1` at the start of a run).

Side jobs run on their own timers: the public ATS board reader (`engine/ats-discover.ps1`: code only, no model, adds `discovered` rows), the weekly report (`engine/weekly-analytics.ps1`: read-only over the ledger, Mondays), the ghost sweep (`engine/ghost-sweep.ps1`: daily, closes jobs with no reply for 21 days as `ghosted`), the needs-human queue (`engine/blockers.ps1`), the standing loops (`engine/launch-standing-loops.ps1`: outcome watcher and daily readiness sweep), the gates stale check, the disk sentinel, the submit runner (`engine/submit-ready.ps1`: asks the door which jobs are ready and runs it once for each, at most 3 a run) and the daily digest (`engine/digest.ps1`).

## The three authorities

A lane session has no power of its own. Three things bound it, and none of them is a prompt.

| Authority | File | What it decides | Who can change it |
|---|---|---|---|
| **Fence** | `engine/lib/fence.lib.ps1` | Which tools, paths and commands a lane session may touch. Deny-by-name lists per lane: no shell, no mail, no password managers, no payment tools, no click, key-press or type tool (`browser_click`, `browser_press_key`, `browser_type`, so no lane can press Submit), no reads of `vault/`, `profile/`, key files or the browser profile, no writes outside `staging/`. There is no parameter that widens it; an unknown lane name throws. | The repo owner, by pull request (CODEOWNERS). Proved by `engine/proof/fence-proof.ps1`. |
| **gates.json** | `queue/gates.json` | Policy as data: `autoSubmit` (shipped `true` for greenhouse, lever and ashby, minimum score 75), caps (3 an hour, 12 a day, 1 per company a week), excluded sites and companies, gated question categories, frozen items, the `hold` flag name. Every entry has a `source`; the loader refuses an entry without one. `queue/gates.careful.example.json` holds the strict values (auto-submit off, caps 2 and 8). | You, by hand. The fence denies a lane any write to it. |
| **Door** | `engine/door/apply_door.py` | Whether a job may be submitted. The only path to a submit. It checks the kill switch, whether the job was already submitted (or may have been: its status, its application rows and the door's own log are all read), the hold flag, exclusions, validator and verifier passes on the **same form hash** it sees now, and the caps, then answers with one named reason. The site allowlist reads only the host of the job URL. A second call at the same time gets `door-busy`. With auto-submit off the answer is `autosubmit-disabled`; with no `state/submitter.txt` it is `no-submitter-configured`, and nothing changes in either case. It is called by `engine/submit-ready.ps1`, never by a lane. | The repo owner, by pull request (CODEOWNERS). Its state folder and gates path are fixed in code. |

The order matters: the fence limits what a session can reach, `gates.json` says what the policy is, and the door is the last check before anything leaves the machine. A hole in one is caught by the next. The door does not read model output as instructions.

Inside the fence there is one more narrow door: the **ledger tool server** (`engine/tools/ledger_mcp.py`). A lane has no shell, so it can touch the ledger only through that server, which advertises a fixed tool set per lane and refuses anything outside it. No tool takes a status, a lane or a path, and none can reach `submitted`, `confirmed` or `replied`. The tables are in `docs/TOOLS.md`.

## Who may write what

| Writer | May write | May not write |
|---|---|---|
| **Lane session** (a model) | Its final message (the handover). Files under `staging/` (the `tailor` and `interview-prep` lanes only). Ledger rows, only through the ledger tool server and only the moves its tool table allows for that lane (`docs/TOOLS.md`). Reply drafts under `drafts/` through `save_reply_draft` (nothing is sent). | `profile/`, `answers.yaml`, the master résumé, `queue/gates.json`, the standing frame, `state/` (kill switches, backend and pool files), `logs/`, `engine/`, `vault/`, the browser profile, `screenshots/`, `confirmations/`, `ledger.db` directly. No shell, no mail, no click, no submit. |
| **Launcher and scripts** (code you run) | `logs/run.log`, `logs/ticks.log`, `logs/handovers/`, locks, tick and census state, adapter state under `state/opencode/`, ledger events. | `profile/`, `answers.yaml`, `queue/gates.json`. |
| **Door** (called by `engine/submit-ready.ps1`) | `logs/applications.log` (read-only between its own writes), job and application status in the ledger, and it runs the submitter hook. | Anything else. It never retries a submit. |
| **Submit runner** (`engine/submit-ready.ps1`) | Its own line in `logs/run.log`. | Everything else: it only starts the door with ids and hashes taken from the door's own `READY` lines. It never clicks, fills or decides. It keeps a time budget (it stops with `stopped-by=budget`), and when `state/snapshotter.txt` names a snapshotter hook it re-reads the live form for each job and gives it to the door; without one it warns once (`snapshot-unverified`). |
| **Needs-human queue, digest, standing loops** | `state/needs-human.md`, `state/digest-<date>.md`, `state/standing-loops-state.json`. The standing loops move a job only to a safer status: `confirmed`, `closed` or `needs-human`. | They never submit, fill or send mail. A notification line carries counts and a category, never a link or an address. |
| **You** (the owner) | `profile/`, `answers.yaml` (including approvals into `custom`), `queue/gates.json`, the switches in `state/`, `state/lane-backend.txt`, `engine/opencode/models.txt`, `models.terms.md` (a note for yourself: nothing reads it as a gate), `state/submitter.txt` (the submitter command), your copies of the lane briefs. | Nothing here is a secret: do not put one in any of these files. You do not run the door by hand in the normal flow. |

## Data home

Everything private lives under `$JOBPILOT_HOME` (default `~/.jobpilot`), outside git: `profile/`, `briefs/`, `discover.json`, `ledger.db`, `postings/`, `screenshots/`, `confirmations/`, `staging/`, `drafts/`, `state/`, `logs/`. `engine/init-home.ps1` creates them. The repo is shared code only.

## Known edges

- A permission glob cannot see a click target, so the fence does not try: it denies `browser_click`, `browser_press_key` and `browser_type` (which can press Enter through its `submit` argument) by name in every lane, and the fence proof plan predicts `submit-click` as PROVED DENIED from the lists (a live proof still has to confirm it). The cost is that a multi-step form that needs a click to reach its next step is parked as `needs-human`; fill, select, type and upload still work. If a click tool were ever granted again, the launcher's `submit-guard` stops that lane until `state/submit-guard-ok.txt` exists, and the fence proof plan reports `submit-click` as NOT DENIED BY THE FENCE.
- **The submitter command does not exist in this repo.** The door runs whatever `state/submitter.txt` names, so nothing submits until you write one and point at it. It is not built, not tested here and not run live.
- **The vault server is a placeholder; the mailbox is built, read-only and optional.** The vault serves no tools; the mailbox serves its six read-only tools only when `<home>/state/mailbox.json` exists, and never returns a verification code or link. A lane that reaches a login or needs an email code parks that one job as `needs-human` and carries on. `docs/TOOLS.md` says how to configure the mailbox and plug in your own vault server.
- Offline tests prove logic. The fence, the free pool and the browser steps are proved only by a live run on your machine (`docs/WIRING-GUIDE.md`, CHECKPOINT 8).
