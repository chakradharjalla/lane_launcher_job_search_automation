# First week: the operator page

One page for the person who runs the engine. It holds the whole-setup checklist, the first-week plan and the rollback table. The full steps are in `docs/WIRING-GUIDE.md`; the status of each piece is in the status table at the top of that file.

Rules for the week:

- **The repo ships relaxed** (the owner's choice): `autoSubmit.enabled` is `true` in `queue/gates.json`, caps 3 an hour and 12 a day. **Nothing submits until you create `state/submitter.txt`** naming a submitter command. For a stricter start, copy `queue/gates.careful.example.json` over `queue/gates.json` and run `pwsh -NoProfile -File engine/gates/generate-gates-md.ps1`.
- **The default backend is `free`**: the OpenCode free pool and local (Ollama) models, no Claude plan needed. The lanes that carry personal data (`apply-run`, `tailor`, `verify`, `followup`, `interview-prep`, `review`) run on **local models only**, so you need at least one local model (two, so that `verify` can use a different one from `apply-run`). A data-terms record does not change that.
- **The vault server is a placeholder; the read-only mailbox is built but optional.** A login parks that one job as `needs-human` (`login-required`); you sign in yourself, once per site, in the `jobpilot` browser window. The mailbox serves tools only once you create `<home>/state/mailbox.json` for a dedicated job-search mailbox with an app password (`docs/TOOLS.md`); it never returns a verification code or link, so that step still parks as `email-verification-required` for a person.
- **Watch the first 20 applications** (recommended, not required): read what each form was filled with and compare it with your `answers.yaml`.
- **Tick a box only on evidence:** a command output, a ledger row, a real use. "It should work" is not evidence.
- A scheduled task is registered **disabled** by default. The block below registers and enables everything in one paste; if you would rather go one lane at a time, leave out `-Enable` and enable each with `Enable-ScheduledTask`.
- If something looks wrong, stop first and read second (see "Stop" at the end).

### Before day 1: set up the machine

1. Read-only check of what is installed and missing: `pwsh -NoProfile -File setup.ps1 -Check` (macOS and Linux: `bash setup.sh --check`). It changes nothing and prints the exact fix for each problem. (**In motion**: another change was still editing these two scripts when this page was written. If a flag here is refused, read the comment at the top of `setup.ps1`. The pieces they call also run on their own: `engine/preflight.ps1`, `engine/init-home.ps1 -PlanOnly`.)
2. Make your private home folder and the starter files: `pwsh -NoProfile -File setup.ps1` (macOS and Linux: `bash setup.sh`). It never overwrites a file and never schedules anything.
3. Edit the copies in your home folder: `profile/answers.yaml`, `profile/preferences.yaml`, `profile/resume.md`, and `discover.json` (the boards to read, and a real contact in `user_agent`).
4. Pull at least two local models with Ollama, then list free and local model ids in `engine/opencode/models.txt`. Check with `pwsh -NoProfile -File engine/backend.ps1 status`.
5. Start the dedicated browser and sign in to your job sites once, by hand: `pwsh -NoProfile -File engine/start-browser.ps1`.
6. Dry-run one lane before you schedule anything: `pwsh -NoProfile -File engine/launch-lane.ps1 -Lane discover -DryRun`.

### Register and enable every lane and job (one paste)

Windows, PowerShell 7:

```powershell
foreach ($l in 'discover','score','tailor','apply-run','verify','followup','interview-prep') { pwsh -NoProfile -File engine/register/register-task.ps1 -Lane $l -Enable }
foreach ($j in 'blockers','gates-check','standing-loops','disk-sentinel','submit-ready','ats-discover','weekly-analytics','ghost-sweep','mail-scan','browser-up','watchdog') { pwsh -NoProfile -File engine/register/register-task.ps1 -Job $j -Enable }
```

Linux (macOS: use `register-launchd.sh`):

```bash
for l in discover score tailor apply-run verify followup interview-prep; do bash engine/register/register-systemd.sh --lane "$l" --enable; done
for j in blockers gates-check standing-loops disk-sentinel submit-ready ats-discover weekly-analytics ghost-sweep mail-scan browser-up watchdog; do bash engine/register/register-systemd.sh --job "$j" --enable; done
```

Add `-PlanOnly` (`--plan-only`) to any line to see what it would do without registering. The `submit-ready` job runs hourly at minute 55, 09 to 17, and asks the door for ready jobs; with no `state/submitter.txt` the door refuses and nothing is submitted. The `ats-discover` job reads the public job boards you listed in `discover.json` five times a day (06:07 to 22:07). The `weekly-analytics` job writes a plain-text report to `logs/analytics-<date>.txt` in your home folder every Monday at 06:43, the `mail-scan` job runs daily at 07:07 and records matched replies from the read-only mailbox (it does nothing, cause `no-mailbox`, until you configure one), and the `ghost-sweep` job runs daily at 07:21 and closes as ghosted any application with no reply for 21 days. None uses a model. The `review` lane is not scheduled: it runs on demand. The full schedule is in `docs/WIRING-GUIDE.md` section 10.

## Commands you will use every day

```
pwsh -NoProfile -File engine/status.ps1                    # one screen: switches, backend, lanes, queue, caps, needs-human
pwsh -NoProfile -File engine/backend.ps1 status            # per lane: backend, fallback, candidate models with class and cooldown, personal-data verdict
pwsh -NoProfile -File engine/tick.ps1 -TickOnly            # would a lane launch? one line per lane, nothing starts
python engine/door/apply_door.py --list                    # every open job with the door's verdict (read-only)
python engine/door/apply_door.py --ready                   # only jobs that pass every check now (read-only; engine/submit-ready.ps1 runs it for you)
pwsh -NoProfile -File engine/submit-ready.ps1 -DryRun      # what the submit runner would run, nothing started
pwsh -NoProfile -File engine/digest.ps1                    # the daily digest, counts only
pwsh -NoProfile -File run-all-tests.ps1                    # the offline test suite
```

Read `state/needs-human.md` (rewritten hourly by `engine/blockers.ps1`) and the last lines of `logs/run.log`.

## The whole-setup checklist

Tick on evidence only.

- [ ] Preflight versions pass (`engine/preflight.ps1`), `JOBPILOT_HOME` is outside git, the events table exists, a baseline plan is written
- [ ] Models: `models.txt` lists at least two local models and your free ids, `backend.ps1 status` OK, kill switch and tripwire proven
- [ ] Browser plane: dedicated profile, debug port local only, Playwright MCP attached, the "still logged in?" probe works; Simplify NOT installed in it (manual-only)
- [ ] Vault (a placeholder ships; only if you plug in your own server): a new account on a throwaway site; the password absent from every transcript and log
- [ ] Mailbox (built, optional): `<home>/state/mailbox.json` for a dedicated job-search mailbox with an app password (`password_file` preferred), `engine/mail-scan.ps1` runs, a real reply is detected without its body in any log, and a verification message is reported found-or-not-found with the model never seeing the code or link (guide CHECKPOINT 5M; live IMAP unproven until then)
- [ ] Ledger and digest: a full dry-run application recorded with screenshot and field sources
- [ ] Standing frame, gates file, census, handover tail, pull and claim all in use; an empty brief is obeyed
- [ ] Token layers on; the baseline diff written down; the answer-cache hit rate known
- [ ] Validator, verifier and door in place; no `state/submitter.txt` yet (or the careful gates copied in); `run-all-tests.ps1` passes; the fence proof is clean (no NOT DENIED or UNPROVEN item touching submit, vault, profile writes or email)
- [ ] Host: sleep off, **machine awake and signed in** while lanes are trusted unattended (tasks are interactive-logon only), dedicated user, two planes, watchdog job registered and `state/watchdog-alerts.md` empty, restart-after-reboot tested, a kill switch you can reach from your phone
- [ ] Heartbeats: an external monitor watches `state/watchdog-last-run.txt` (the watchdog itself cannot alert while the machine is off), or `state/heartbeat-url.txt` holds your monitor's ping URL and the hourly watchdog pings it (`ping=off` in the heartbeat line until you write the file); the alert path was proven once by disabling a task
- [ ] Repo: gitleaks history clean, CI green, CODEOWNERS set (repo owner)
- [ ] MCP and skills: 8 to 10 maximum, each verified with one real use, `docs/TOOLS.md` complete
- [ ] A 24-hour unattended trial before the submitter exists; the first 20 applications watched (recommended, not required)

If a box depends on something marked NOT BUILT in the status table, it stays unticked until that piece exists and passes its CHECKPOINT.

## The first week

| When | Do | Evidence to keep |
|---|---|---|
| Days 1 and 2 | Watch the one proven lane and its heartbeat. Fix bounds (limits, caps, timeouts), not behavior. | `engine/status.ps1` output and the lane's `run.log` lines each morning |
| Days 3 and 4 | Enable owner-decided items one at a time: one enable, one verification, never a batch. | One verification note per enable |
| Day 5 | Re-run the baseline metrics and write the difference into the handover. That number, not a vendor claim, is your saving. | The before and after numbers |
| Day 7 | Run the Track B audit (`docs/WIRING-GUIDE.md` J2) as a health check: record PASS or GAP per line, fix only the gaps. | The audit list |
| Week 2 | Look back over the applications sent so far (recommended, not required). Widen `sites` one platform at a time, and raise the caps only if you want to. | The reviewed rows and your verdict on each |

## Rollback: know the exits before you need them

| Layer | Undo |
|---|---|
| Scheduled lanes | Disable the task (this is the kill switch). Windows: `Disable-ScheduledTask -TaskName JobPilot-<lane>` |
| Free backend | Create `opencode-off.txt` (`pwsh -NoProfile -File engine/kill-switch.ps1 -Name opencode -On`); delete `lane-backend.txt` to reset (the default is `free`, so a deleted file keeps the free backend) |
| Submissions | `pwsh -NoProfile -File engine/kill-switch.ps1 -Name apply -On` creates `apply-off.txt`; the door then refuses every job. Removing `state/submitter.txt` also stops them |
| One lane | `pwsh -NoProfile -File engine/kill-switch.ps1 -Name <lane> -On` creates `<lane>-pause.txt` |
| Browser plane | Close the `jobpilot` profile; remove the MCP entry |
| Vault | Back up first; deleting the key makes stored passwords unrecoverable |
| Compression layers | Remove the wrapper or hook entry; remove the MCP registration |
| Graph and Serena | Delete the graph output directory; remove the MCP entry |
| Plugins and skills | Remove from config; disabling beats deleting while evaluating |
| Everything | `pwsh -NoProfile -File engine/kill-switch.ps1 -Name engine -On` (creates `engine-off.txt`), disable the scheduled tasks, close the browser. Data stays on disk. |

Pass `-Off` instead of `-On` to remove a switch, and `-Status` to see it. A kill-switch file is a plain marker in `$JOBPILOT_HOME/state/`: presence means on, absent means the engine behaves as if the feature did not exist.

## Stop

If a run did something you did not expect:

1. `pwsh -NoProfile -File engine/kill-switch.ps1 -Name engine -On` and `-Name apply -On`.
2. Disable the scheduled tasks.
3. Close the `jobpilot` browser.
4. Read `logs/run.log`, `logs/applications.log` and the newest file in `logs/handovers/<lane>/`. Write down what happened before you change anything.
5. Resume one lane at a time, only after you know the cause.
