# Job Pilot: an automatic job-search helper that you can leave running

Job Pilot looks for jobs, scores them against what you want, rewrites your resume truthfully for each good match, fills in the application form, double-checks the filled form, follows up on replies, prepares you for interviews (`interview-prep`), and keeps a tidy list of everything it did. It is built to run while you are away from your computer.

**Job Pilot is the layer, not the form filler.** It finds and scores jobs, tailors your résumé, keeps the ledger and enforces the gates. Forms are filled by existing tools in a **tandem, cheapest first**: Simplify fills what it can, a read-back check compares every field with your answer bank, deterministic adapters fill the gaps, and [AIHawk](https://github.com/feder-cr/Jobs_Applier_AI_Agent) (MIT) is only the **fallback** for what is left. You review and press Submit. See [Step 9](#step-9-apply-tandem-fill-you-press-submit) for what each part needs and what is built today.

It is **careful by design**: it never invents anything about you, it never types a password, it stops and asks you (one item at a time, without blocking the rest) when it is not sure, and **nothing is ever submitted until you press go yourself** (see [Step 9](#step-9-apply-tandem-fill-you-press-submit)). You can stop everything with one command at any time.

> **Read [`RESPONSIBLE-USE.md`](RESPONSIBLE-USE.md) first.** Many job sites limit automated use in their terms of service. You are responsible for how you use this.

**Time needed:** about 30 minutes for the first setup. **Cost:** free for discovery, scoring, tailoring and the ledger. Applying aims at **5 cents or less per application** (or 20K model tokens), with a hard stop at 50K tokens per application. Only the AIHawk fallback costs money: an OrcaRouter key and credit that only you set up (Step 9). Never route AIHawk through a Claude plan by default: measured on 2026-12-06 it used about 6 million input tokens for one form ([#25](https://github.com/chakradharjalla/lane_launcher_job_search_automation/issues/25)).

---

## Contents

1. [What you need](#what-you-need)
2. [Which setup fits my computer?](#which-setup-fits-my-computer)
3. [Setup, step by step](#setup-step-by-step) (Windows and Mac)
4. [Every day: how to use it](#every-day-how-to-use-it)
5. [Stop buttons](#stop-buttons-kill-switches)
6. [Something went wrong](#something-went-wrong-troubleshooting)
7. [Remove everything](#remove-everything)
8. [How it works, in plain words](#how-it-works-in-plain-words)
9. [For developers](#for-developers)

---

## What you need

You do **not** need to install everything by hand. The setup script checks your computer, tells you exactly what is missing, and (only if you ask it to) installs it.

| Program | Why | Needed for | How to get it |
|---|---|---|---|
| **PowerShell 7** (`pwsh`) | Every script in this project runs in it | Everything | Windows: `winget install --id Microsoft.PowerShell --source winget`. Mac: `brew install powershell` (or the installer from <https://aka.ms/powershell-release?tag=stable>) |
| **Python 3.11 or newer** | The ledger, form checker and door | Everything | Windows: `winget install --id Python.Python.3.13 --source winget`. Mac: `brew install python@3.13` |
| **Git** | To download this project (and update it) | Getting the code | Windows: `winget install --id Git.Git --source winget`. Mac: `xcode-select --install` or `brew install git` |
| **Google Chrome** | A separate Chrome window the filler drives | Filling forms | <https://www.google.com/chrome/> |
| **Node.js 22 or newer** | Starts the browser tool | Filling forms | Windows: `winget install --id OpenJS.NodeJS.LTS --source winget`. Mac: `brew install node` |
| **OpenCode** | Runs the free models | Free model pool | Install by hand from <https://opencode.ai/docs/> |
| **Ollama** | Runs models **on your own computer**, so your personal data never leaves it | Lanes that touch your personal data | <https://ollama.com/download> |
| **Simplify Copilot** (Chrome extension) and a Simplify profile | First filler in the tandem: it autofills most ATS forms from your Simplify profile | Applying (step 1 of the tandem) | <https://simplify.jobs/>. Your account; see Step 9 for the terms note |
| **uv** and **Python 3.14** | Installs and runs AIHawk, pinned to one commit (see [Step 9](#step-9-apply-tandem-fill-you-press-submit)) | Applying, fallback only | <https://docs.astral.sh/uv/> |
| **AIHawk** and an **OrcaRouter account with credit** | **Fallback** filler for fields the earlier steps leave empty; it uses only its own model gateway | Applying, fallback only | Step 9. The account, the credit and the key are yours to set up |

Discovery, scoring, tailoring and the ledger need no accounts, no API keys and no credit card. **Applying does:** a Simplify account for the first fill, and, for the fallback only, an OrcaRouter account, credit and API key (Step 9). Job Pilot's own Python needs **no extra packages** (it uses only what ships with Python).

On a Mac without Homebrew, install it first from <https://brew.sh> (one line, shown on that page), or install each program from its own website.

## Which setup fits my computer?

Pick one. The setup script prints a recommendation for your computer too.

| You have | Choose | What works |
|---|---|---|
| A **Claude plan** (Pro or Max) | `backend=max` | Everything. Simplest. Your résumé and answers go to Claude, under your plan's terms. |
| **16 GB of memory or more**, no Claude plan | `backend=free` (the default) + Ollama | Everything, free, and your personal data stays on your computer. |
| **8 GB of memory**, no Claude plan | `backend=free` | Finding and scoring jobs works (those lanes carry no personal data). Résumé tailoring and form filling need a model on your computer, which 8 GB cannot run well: you apply by hand to the jobs it ranks. |

**The privacy rule:** the lanes that see your personal data (`tailor`, `apply-run`, `verify`, `followup`, `interview-prep`, `review`) only ever run on a model **on your own computer**, or on your Claude plan if you choose `backend=max`. They never use a free cloud model, whatever any setting says. The two lanes that see only public job postings (`discover`, `score`) may use free cloud models.

---

## Setup, step by step

Each step says what to type and what you should see. Every command is safe to run twice.

### Step 1. Open a terminal

- **Windows:** press the Windows key, type `PowerShell`, and open **PowerShell 7** if you have it, or ordinary **Windows PowerShell** (the blue window) if you do not yet. Either works for step 2 and step 3.
- **Mac:** open **Terminal** (press Cmd+Space, type `Terminal`).

### Step 2. Get PowerShell 7

Skip this step if `pwsh --version` already prints `PowerShell 7.x`.

- **Windows** (in any PowerShell window):
  ```powershell
  winget install --id Microsoft.PowerShell --source winget
  ```
  Then **close the window and open a new one** (a new program only shows up in a new window). Type `pwsh` to start PowerShell 7.
  If `winget` is not found, install "App Installer" from the Microsoft Store, or download the installer from <https://aka.ms/powershell-release?tag=stable>.
- **Mac:**
  ```bash
  brew install powershell
  ```
  Then open a new Terminal window.

### Step 3. Download this project

```bash
git clone https://github.com/chakradharjalla/lane_launcher_job_search_automation.git
cd lane_launcher_job_search_automation
```

No Git? On the project's web page choose **Code, then Download ZIP**, unzip it, and open a terminal in that folder. The history uses Git's newer SHA-256 format, so an old Git can fail to clone it (see [troubleshooting](#something-went-wrong-troubleshooting)); the ZIP always works.

### Step 4. Run the setup script

- **Windows** (PowerShell 7):
  ```powershell
  pwsh -NoProfile -File .\setup.ps1
  ```
  If Windows says the script is blocked (this happens after a ZIP download), run this instead:
  ```powershell
  pwsh -NoProfile -ExecutionPolicy Bypass -File .\setup.ps1
  ```
- **Mac and Linux:**
  ```bash
  bash setup.sh
  ```

It prints numbered steps. It checks which programs you have, makes your private folder (`~/.jobpilot`), copies starter files into it, suggests a local model for your computer's memory, runs a self-check, and ends with a short list: **"You still need to do N things"**. Follow that list; the next steps below explain each item.

Want it to install the missing programs for you? Add `-InstallMissing` (Windows) or `--install-missing` (Mac). It prints each command and asks **y/N** before running it. Nothing is installed without that flag. Want to look without changing anything? Add `-Check` (Windows) or `--check` (Mac).

When setup finishes with no red **FAIL** lines, you are ready for the next step.

> Your private data (profile, résumé, answers, job list, browser sign-ins, logs) lives in `~/.jobpilot` (on Windows: `%USERPROFILE%\.jobpilot`), **outside** this project folder, so it can never be uploaded by accident. Each person has their own. To use another folder, set the `JOBPILOT_HOME` environment variable permanently.

### Step 5. Fill in your profile (the most important step)

Three files were copied to `~/.jobpilot/profile/`. Open each in any text editor (Notepad, TextEdit, VS Code) and replace the example text (the example person is "Ann Example", `ann@example.com`).

| File | What to put in it |
|---|---|
| `answers.yaml` | Your contact details and your answers to common questions (work authorization, sponsorship, salary, and so on). **Leave a sensitive answer as `null` unless you are sure.** A `null` makes Job Pilot stop and ask you; a wrong stored answer would be submitted as written. |
| `preferences.yaml` | What you want: job titles, locations, remote or not, seniority, the lowest fit score to accept (4.0 out of 5 by default), and companies or words to exclude. |
| `resume.md` | Your master résumé, **one fact per line**. Every claim in a tailored résumé must quote a line from this file, so anything you leave out cannot be claimed. |

Also open `~/.jobpilot/discover.json`: replace the example contact line with your own email address (job boards ask polite programs to identify themselves) and list the companies whose job boards you want read (Greenhouse, Lever and Ashby boards are supported).

Writing rules for the `.yaml` files: spaces not tabs, one `key: value` per line, put quotes around phone numbers and zip codes (`"02134"`), and write `true` or `false`. A mistake is reported as `answers.yaml line N: ...`. More in [`templates/README.md`](templates/README.md).

Check your work any time (changes nothing):
```bash
pwsh -NoProfile -File setup.ps1 -Check
```

### Step 6. Models

Skip the parts that do not apply to the setup you chose above.

- **Claude plan (`backend=max`):** install Claude Code, sign in once (`claude` in a terminal), then write `backend=max` in `~/.jobpilot/state/lane-backend.txt`.
- **Free pool:** install OpenCode (<https://opencode.ai/docs/>), then run `opencode models` and note which models are free today (names change every few weeks). Open `engine/opencode/models.txt` in this project. The example lines arrive commented out with `#`: remove the `#` on the models you have (and put the name you saw in place of the example one), best first.
- **A model on your own computer** (needed for personal-data lanes on the free setup): install Ollama, then open <https://ollama.com/library>, pick a model that supports **tools** and fits your memory, and run `ollama pull <name>`. Add the line `ollama/<name>` to `engine/opencode/models.txt`. Add **two different local models** if you can: the checker lane refuses to use the same model that filled the form. Not every small model is safe on long forms: [`docs/model-eval.md`](docs/model-eval.md) scores the ones tested here (one tested model, `qwen2.5:14b`, invented a free-text answer and is barred from form-filling there), and the harness (`engine/tools/model_eval.py`) can score any model you pull.

See what the engine will use for each lane (offline, changes nothing):
```bash
pwsh -NoProfile -File engine/backend.ps1 status
```

### Step 7. Start the dedicated browser and sign in once

Job Pilot drives its **own** browser window, never your everyday one (recent Chrome versions refuse remote control of your normal profile, and this keeps your own browsing separate). It uses Chrome when installed, and falls back to Microsoft Edge when Chrome is not there.

```bash
pwsh -NoProfile -File engine/start-browser.ps1
```

A new browser window opens. In it, **sign in by hand** to the job sites you use (you do this once; the window remembers). Leave the window open (you can minimise it). Job Pilot never types your passwords: when a site asks for a login or a code, it parks that one job and asks you. Once scheduled, the `browser-up` job reopens this window every morning before the lanes run, so you do not have to remember.

Want to see the command without starting anything? Add `-PlanOnly`.

### Step 8. Try it without risk, then switch it on

1. **Dry run** (builds the instructions for one lane and starts no model):
   ```bash
   pwsh -NoProfile -File engine/launch-lane.ps1 -Lane discover -DryRun
   ```
2. **Look at the status** (counts, caps, what is on or off):
   ```bash
   pwsh -NoProfile -File engine/status.ps1
   ```
3. **Register everything with the scheduler.** This puts every lane and job on your computer's scheduler (Task Scheduler on Windows, launchd on Mac, systemd timers on Linux), each **switched off**:
   - Windows: `pwsh -NoProfile -File engine/register/register-all.ps1`
   - Mac and Linux: `bash engine/register/register-all.sh`
4. **Switch them on** when you are happy (add `-Enable` on Windows, `--enable` on Mac and Linux):
   - Windows: `pwsh -NoProfile -File engine/register/register-all.ps1 -Enable`
   - Mac and Linux: `bash engine/register/register-all.sh --enable`

   You can run these again safely: a task that already exists is never replaced, and with `-Enable` / `--enable` it is switched on.

Your computer must be **awake and signed in** at the scheduled times (the browser needs your session). On a laptop, plug it in and switch off sleep while it runs. Two scheduler jobs help here: `browser-up` (daily, opens the dedicated browser before the lanes) and `watchdog` (hourly, writes an alert to `~/.jobpilot/state/watchdog-alerts.md` if any lane or job has gone silent — check there first when something seems not to run; the watchdog itself cannot alert while the machine is off, so it can also ping a heartbeat URL you configure in `state/heartbeat-url.txt`).

### Step 9. Apply: tandem fill, you press Submit

Owner decision on [#28](https://github.com/chakradharjalla/lane_launcher_job_search_automation/issues/28#issuecomment-7829330554) (2026-12-17). Forms are filled **cheapest first**, and a person reviews and presses Submit on every application.

| Step | What fills or checks | Model? | Built today? |
|---|---|---|---|
| 1 | **Simplify Copilot**, driven in the dedicated Chrome through Playwright/CDP | No (Simplify's own) | **No.** Approved pilot: a 10-form dry run comes first (#28) |
| 2 | **Read-back validator:** reads every field back from the page and compares it with your answer bank (`engine/tools/validator.py`, `field_mapper.py`) | No | Partly: validator and mapper exist; the read-back after a Simplify fill is not built |
| 3 | **Answer-bank gaps:** empty fields are filled only from `answers.yaml`. A field with no stored answer parks the job as `needs-human`; nothing is invented | No | Partly |
| 4 | **Deterministic ATS adapter** for known forms (Greenhouse today: `engine/submitter/greenhouse_submitter.py`) | No | Greenhouse only, offline proof |
| 5 | **AIHawk fallback** (OrcaRouter, DeepSeek route) for what steps 1 to 4 cannot do: one batched call for the unknown fields, schema labels, types and options only | Yes, cheap route | Bridge built offline ([#22](https://github.com/chakradharjalla/lane_launcher_job_search_automation/issues/22)); $5 test approved, not yet run |
| 6 | **You review and press Submit.** Then the receipt, the ledger and (optional) the mailbox | No | Submitter: [#2](https://github.com/chakradharjalla/lane_launcher_job_search_automation/issues/2); mailbox: [#4](https://github.com/chakradharjalla/lane_launcher_job_search_automation/issues/4) |

Until steps 1 and 2 are built, you can use Simplify **by hand** in your own browser and submit yourself; the ledger records the job only when you mark it applied with evidence.

**Fences (these never bend):**

- **Stop and hand back** on any CAPTCHA, terms or consent dialog, or payment dialog. The engine never clicks through one.
- **No invented answers.** Sensitive facts (work authorisation, salary, demographics, address) come only from your answer bank. A model never guesses them.
- **Applied means receipt.** A job is marked applied only on receipt evidence (the confirmation page or email), never because a model or a lane said so ([#12](https://github.com/chakradharjalla/lane_launcher_job_search_automation/issues/12)).
- **Token kill switch:** 50K tokens per application stops the run. Only free-text answers may use a strong model; field mapping uses cheap or local models.
- **The door** (`engine/door/apply_door.py`) is the only submit path. No lane gets click or key-press tools.

**Targets and kill criteria** (epic [#28](https://github.com/chakradharjalla/lane_launcher_job_search_automation/issues/28)): at least 90% of fields correct, 0 invented sensitive answers, median at most 5 cents or 20K tokens per application, a receipt every time. Simplify is dropped if it is unstable on 3 forms; AIHawk is dropped above 25 cents per application.

**About Simplify's terms.** Simplify's terms (<https://simplify.jobs/terms>, read 2026-12-13, not legal advice) restrict automated access that Simplify has not authorised. The project owner accepted that risk for a human-reviewed pilot. If you import this project, the decision to drive Simplify is **yours**; without it, use Simplify by hand or skip step 1. Read [`RESPONSIBLE-USE.md`](RESPONSIBLE-USE.md).

#### The AIHawk fallback

**What only you can do** (an agent cannot and must not):

1. Make an OrcaRouter account, add credit (about $5 is enough for a test) and set `ORCAROUTER_API_KEY` in your own environment. Never put it in this repo, an issue or a chat.
2. Accept AIHawk's terms: its telemetry goes to PostHog and cannot be switched off (a dry run sends none), and the model gateway's terms have not been read here.
3. Sign in to the dedicated browser, create `state/submitter.txt`, and watch the first live application.

**Do not run AIHawk on a Claude plan by default.** It resends its whole history on every step: one 18-field Greenhouse form took 133 calls and about 6 million input tokens ([#25](https://github.com/chakradharjalla/lane_launcher_job_search_automation/issues/25)). The `opencode_shim.py` Claude and free-model routes are frozen (`docs/LAYER-RULES.md`, PR [#29](https://github.com/chakradharjalla/lane_launcher_job_search_automation/pull/29)); use the OrcaRouter key route.

**Install it pinned** (needs Python 3.14 and `uv`). Pin a commit, never `main`: AIHawk's own launcher pulls the newest `main` on every start.

```bash
uvx --python 3.14 --from "aihawk @ https://github.com/feder-cr/Jobs_Applier_AI_Agent/archive/2e7599c35bde81936ceb70ee4c2a1a18675d2006.tar.gz" aihawk --version
```

Run on 2026-12-05 it printed `aihawk, version 1.0.0`. The first start downloads a few hundred MB.

To install it once into its own environment for the door to call, run `pwsh -NoProfile -File engine/aihawk_bridge/install.ps1`: it pins the same commit and prints the line for `state/submitter.txt` (it never creates that file). Do not use `uv run` in `submitter.txt`: on Windows `uv` sometimes failed to start (`Failed to update Windows PE resources`), and the door gives a submitter one attempt.

**Dry run first.** Set `AIHAWK_DRY_RUN=1` (any non-empty value turns it on, including `0`). AIHawk then fills the form, names the send control, records the job as blocked with a screenshot, and sends nothing. Do not set `AIHAWK_TRACE`: it records what you typed. A dry run writes that trace anyway (`data/trace.log` in `~/.aihawk`, outside git, passwords left out), so treat it as private.

**Status, honestly.** The bridge is built and tested offline ([#22](https://github.com/chakradharjalla/lane_launcher_job_search_automation/issues/22)): the real door ran it as a subprocess with the real pinned AIHawk, and it stopped at AIHawk's own check for the missing gateway key, so the door parked the job as needs-human. **No part of the tandem has submitted a live application yet.** Either way the **door** applies every check first: daily caps, an excluded-companies list, the kill switches, "the form is the same one that was checked", and "this job was not already submitted".

With no `state/submitter.txt`, the submit command and the submit runner both refuse in plain words: nothing can press Submit, so a person must.

To see what is ready for submission: `python3 -I engine/door/apply_door.py --ready` (Windows: `python`).

---

## Every day: how to use it

| I want to... | Run |
|---|---|
| See what happened and what is on or off | `pwsh -NoProfile -File engine/status.ps1` |
| Read today's summary | `pwsh -NoProfile -File engine/digest.ps1` |
| Answer the questions it parked | `python3 -I engine/tools/review_desk.py --home ~/.jobpilot --serve` (Windows: `python -I engine/tools/review_desk.py --home $HOME/.jobpilot --serve`), then open <http://127.0.0.1:8765> |
| See which model each lane uses | `pwsh -NoProfile -File engine/backend.ps1 status` |
| Check that everything is still healthy | `pwsh -NoProfile -File engine/preflight.ps1` |
| Read the weekly report (written on Mondays) | `~/.jobpilot/logs/analytics-<date>.txt` (Windows: `%USERPROFILE%\.jobpilot\logs\`) |

**What "needs-human" means.** One job is waiting for you (a CAPTCHA, a login, a question with no stored answer, an unclear legal statement). Everything else carries on. The review desk shows each item with the reason, the posting link and the exact question. It runs only on your own computer (`127.0.0.1`) and never submits anything.

**Nothing is ever sent for you:** replies to recruiters, thank-you notes and negotiation notes are written as drafts you copy and send yourself.

## Stop buttons (kill switches)

One command each. They take effect at the next start of anything.

```bash
pwsh -NoProfile -File engine/kill-switch.ps1 -Name engine -On      # stop everything
pwsh -NoProfile -File engine/kill-switch.ps1 -Name apply -On       # stop all submissions only
pwsh -NoProfile -File engine/kill-switch.ps1 -Name opencode -On    # stop the free model pool
pwsh -NoProfile -File engine/kill-switch.ps1 -Name tailor -On      # pause one lane (any lane name)
pwsh -NoProfile -File engine/kill-switch.ps1 -Name engine -Off     # resume (same name, -Off)
pwsh -NoProfile -File engine/kill-switch.ps1 -Name engine -Status  # show it
```

A switch is just a file in `~/.jobpilot/state/` (`engine-off.txt`, `apply-off.txt`, `opencode-off.txt`, `<lane>-pause.txt`). Creating the file stops it; deleting the file resumes.

## Something went wrong (troubleshooting)

| What you see | What it means and what to do |
|---|---|
| `pwsh: command not found` or "not recognized" | PowerShell 7 is not installed, or you must open a **new** terminal window after installing it. See [Step 2](#step-2-get-powershell-7). |
| "running scripts is disabled" or "is not digitally signed" (Windows) | A ZIP download blocks scripts. Run `pwsh -NoProfile -ExecutionPolicy Bypass -File .\setup.ps1`, or unblock the folder once: `Get-ChildItem -Recurse . \| Unblock-File`. |
| `python` opens the Microsoft Store (Windows) | The Store "alias" is in the way. Install Python with `winget install --id Python.Python.3.13 --source winget`, open a **new** window, and check `python --version`. (Settings, Apps, Advanced app settings, App execution aliases: switch off the two "python" entries.) |
| `git clone` stops with "object format", "mismatched algorithms" or "couldn't find remote ref" | Your Git is too old for the SHA-256 history this project uses. Update it (`winget upgrade Git.Git` on Windows, `brew install git` on Mac, your distribution's package on Linux), open a new terminal, check `git --version` (this was tested with 2.55), and clone again. Or use **Download ZIP** from [Step 3](#step-3-download-this-project). |
| Mac asks to install "command line developer tools" | Click **Install** (a few minutes), then run the command again. This gives you Git and Python. |
| `python3: command not found` (Mac and Linux) | `brew install python@3.13` (Mac) or your distribution's `python3` package, then open a new terminal. |
| Setup says **FAIL** for something | Each FAIL says what is wrong, why it matters and the exact command to fix it for your system. Run that command, then run setup again. |
| Chrome opens but the filler cannot connect | Use the Chrome window started by `engine/start-browser.ps1`, not your usual one. If the port is busy it tells you; close the other program or pass `-Port 9223`. |
| A lane logs `skipped-lowram` or `skipped-lowdisk` | Not enough free memory (800 MB) or disk (10 GB). Close programs or free space; it tries again at the next slot. |
| A lane logs `skipped-nowork` | Nothing to do for that lane right now. Normal. |
| A lane logs `skipped-daycap` | That lane reached its daily limit. Normal; it resumes tomorrow. |
| Tailoring and form filling never run | They need a model on your own computer (or `backend=max`). See [Step 6](#step-6-models) and `engine/backend.ps1 status` (it states the reason per lane). |
| `gates-invalid` | `queue/gates.json` has a typo. Compare with `queue/gates.careful.example.json`. |
| `answers.yaml line N: ...` | A formatting slip on that line. See the rules in [`templates/README.md`](templates/README.md). |
| Nothing happens at the scheduled times | The tasks are registered **off** until you add `-Enable` (`--enable`). Your computer must be awake and signed in. Look at `engine/status.ps1`. |
| `~/.jobpilot/state/watchdog-alerts.md` has an entry | The hourly `watchdog` job noticed a lane or job that stopped writing to `run.log` (a task never enabled, a sleeping or signed-out machine, a dead scheduler). The entry names the lane and its last-seen time; fix that task, then the alert clears itself once the lane runs again. |
| Something looks wrong and you are unsure | Run the stop button (`-Name engine -On`) first, then look at `~/.jobpilot/logs/run.log` (one line per lane start, with the reason). |

## Remove everything

1. Stop and unschedule. Windows, one task at a time: `Unregister-ScheduledTask -TaskName JobPilot-<name> -Confirm:$false` (names are in `Get-ScheduledTask JobPilot-*`). Mac: delete the files `~/Library/LaunchAgents/com.jobpilot.*.plist` after `launchctl bootout gui/$(id -u)/com.jobpilot.<name>` for each. Linux: `systemctl --user disable --now jobpilot-<name>.timer`.
2. Delete the project folder.
3. Delete `~/.jobpilot` if you want your data gone too (it holds your résumé, answers and job list).

---

## How it works, in plain words

A scheduler wakes a small, tightly fenced assistant (a "lane") at set times. Each lane does one job and goes back to sleep:

| Lane | What it does |
|---|---|
| `discover` | Finds postings from public search results and adds them to your list. It has no browser and never sees your sign-ins. (A separate no-model job, `ats-discover`, reads the Greenhouse, Lever and Ashby boards you listed.) |
| `score` | Reads each posting and rates the fit from 1 to 5; weak matches are skipped by code. |
| `tailor` | Rewrites your résumé for one job, using only facts from your `resume.md`. A checker refuses any invented number, date or name. |
| `apply-run` | Fills the application form (it cannot click or press keys). |
| `verify` | A different model double-checks the filled form. |
| `followup` | Reads replies and moves each job through its stages (applied, screening, interview, offer, rejected, no reply). Drafts only. It can only read mail if you set up the read-only mailbox below. |
| `interview-prep` | Prepares notes for jobs at the interview stage. Drafts only. |

Other jobs run on timers with **no model**: `ats-discover` (reads the public job boards you listed, five times a day), `ghost-sweep` (daily: an application with no reply for 21 days is closed as ghosted), `weekly-analytics` (Mondays: a plain-text report of your funnel in `~/.jobpilot/logs/`), `browser-up` (daily: opens the dedicated browser before the lanes), `mail-scan` (daily, only if you set up the mailbox below: reads new mail and records which reply belongs to which job, so a replied job is never mistaken for a ghost) and `watchdog` (hourly: alerts you in `state/watchdog-alerts.md` when a lane or job has gone silent).

**Forms are filled in a tandem, cheapest first** (Step 9): Simplify, a read-back check, answer-bank gaps, a deterministic adapter, and AIHawk only as the fallback. The lanes never open a form: the `apply-run` lane prepares what goes into it, and the fence denies AIHawk to every lane, so only the door can hand a job to a filler, with dry run on unless every gate passes.

**The mailbox is optional and read-only.** If you create a separate job-search email account and put its IMAP details in `~/.jobpilot/state/mailbox.json` (see [`docs/TOOLS.md`](docs/TOOLS.md)), the follow-up lane can read verification emails and employer replies through a read-only mailbox tool. It can never send, reply, move or delete mail, it never marks messages as read, and it never shows a verification code or link to a model — that step still parks the job for you by hand. With no mailbox file, everything works as before: the follow-up lane simply cannot see replies, and jobs that need a code park as `needs-human`.

**Models propose; scripts dispose.** Anything that cannot be undone (submitting, caps, the job list, passwords, the stop buttons) is done by plain deterministic code, not by a model. No lane is given a click or key-press tool at all, so only the **submitter** you configure can ever press Submit, and only after the door's checks.

**It never retries blindly.** One start, one attempt, one line in the log. If a free model hits a limit, it moves to the next model, and may fall back to the other backend only when no work had been done yet. `fallback=max` never carries a personal-data lane to Claude: it is refused with `skipped-nowork cause=fallback-refused-pii` unless you write `fallback_pii=allow` in `~/.jobpilot/state/lane-backend.txt`.

Principles that never bend:

1. **Truthful only.** Never invents experience, dates, work authorization or salary. An unanswered required question stops that application and asks you.
2. **Secrets never travel.** Nothing secret goes in a file in this project, a prompt or a log. A secret scanner runs in CI and before each commit.
3. **Deterministic code decides irreversible things.**
4. **Free first, honestly.** Nothing paid is on by default: the default backend is `free`, free cloud models only ever see public job postings, and the model terms file is a record, not a switch.
5. **Human gates stay human.** CAPTCHAs, identity checks, two-factor prompts, legal attestations and anything that costs money are never decided by a lane.
6. **Only the door submits.**

---

## For developers

| Path | What it is |
|---|---|
| `setup.ps1`, `setup.sh` | First-run check and home-folder setup. |
| `engine/launch-lane.ps1`, `engine/lib/` | The lane launcher: lock, memory and disk floor, kill switches, day cap, run log, backend choice. |
| `engine/opencode/` | The free-model adapter (pool, rotation, cooldown, cost tripwire). `.ps1` and `.sh` twins. |
| `engine/tools/` | Ledger (SQLite), validator, evaluator, follow-up state machine, review desk, ingest screening, ATS discovery, the read-only mailbox reader (`mailbox_reader.py` + `mailbox_mcp.py`, tools only when a mailbox is configured), the local-model scorecard harness (`model_eval.py`), weekly analytics, and the MCP tool servers each lane gets. Python 3.11, standard library only. |
| `engine/door/apply_door.py` | The only path that may submit. |
| `engine/submit-ready.ps1` | The submit runner that hands ready jobs to the door (refuses in plain words with no submitter). |
| `engine/submit.ps1` | The person-run submit command: builds the packet and hands one job to the door. |
| `engine/submitter/` | The shipped submitter for Greenhouse, Lever and Ashby application pages (one attempt, receipt and evidence, never retried) and its standard-library DevTools transport. |
| `engine/aihawk_bridge/` | The door's submitter hook with AIHawk as the engine (`aihawk_submitter.py`: one attempt, a receipt every time, exit 0 only for a send AIHawk confirmed) and `install.ps1`, which installs AIHawk pinned into its own environment and prints the `submitter.txt` line. |
| `engine/pipeline-medic.ps1` | Deterministic first-pass diagnosis of a failed job log (counts only, from `engine/qa-checks.json`); never retries or posts anywhere. |
| `CLAUDE.md`, `AGENTS.md` | Token-saving working rules for coding agents in this repo (rtk, graph-first reading, targeted tests): they load automatically for Claude Code and OpenCode sessions here. |
| `engine/register/` | Scheduler registration for Windows, macOS and Linux (`register-all` registers everything). |
| `queue/gates.json` | Policy as data: caps, excluded companies and sites, gated questions. `queue/gates.careful.example.json` is a stricter version. |
| `lanes/`, `agents/` | The lane briefs and agent roles. |
| `docs/` | The wiring guide, architecture, tools and test references, verified facts, the live ATS field-name check (`ats-live-check.md`), the local-model scorecard (`model-eval.md`) and the tooling audit (`tooling-audit.md`). Also [`docs/05-JOB-PILOT-GUIDE-v5.md`](docs/05-JOB-PILOT-GUIDE-v5.md), the standalone cousin guide for family members; it was written against an earlier commit, so where its status table and [`docs/WIRING-GUIDE.md`](docs/WIRING-GUIDE.md) disagree, the wiring guide is current. |
| `templates/` | The starter profile files. |
| `graphify-out/` | A generated map of the code (open `graph.html`, read `GRAPH_REPORT.md`). |

Run the tests (offline, no model, no browser; one file per process so a small machine copes):

```bash
pwsh -NoProfile -File run-all-tests.ps1
python3 -I -m unittest discover -s tests/py        # Windows: python -I -m unittest discover -s tests/py
pwsh -NoProfile -File scripts/scan-identifiers.ps1   # checks that no personal identifier is in the repo
```

Currently 45 PowerShell test files and 810 Python tests, all offline (no model, no browser needed). One test is opt-in: `tests/py/test_submitter_live_browser.py` drives a real browser against a local practice page and is skipped unless you set `JOBPILOT_LIVE_BROWSER_TEST=1`.

More: [`docs/ARCHITECTURE.md`](docs/ARCHITECTURE.md), [`docs/WIRING-GUIDE.md`](docs/WIRING-GUIDE.md), [`SOURCES.md`](SOURCES.md) (where each part came from), [`THIRD_PARTY_NOTICES.md`](THIRD_PARTY_NOTICES.md), [`SECURITY.md`](SECURITY.md), [`CONTRIBUTING.md`](CONTRIBUTING.md). A note on a tool we checked and do not use: [`docs/OPENCLAW.md`](docs/OPENCLAW.md).

## License

MIT. See [`LICENSE`](LICENSE).
