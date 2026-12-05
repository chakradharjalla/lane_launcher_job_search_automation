# Responsible use

This project can fill in job applications and, once you give it a submitter command, send them. Read this before you run it. You are responsible for what it does in your name.

## How it ships: relaxed, by the owner's choice

The repo ships **relaxed**. The owner wanted the fewest possible gates and approvals, and expects to be away from the machine. So, by default:

- `queue/gates.json` has `autoSubmit.enabled` set to true (greenhouse, lever and ashby only, minimum score 75) with caps of 3 an hour, 12 a day and 1 per company a week.
- Nothing waits for a human to approve an application. The autopilot runner `engine/submit-ready.ps1` runs the door for each validated job.
- Scheduled tasks can be registered and enabled in one step (`-Enable`, or `--enable` on macOS and Linux).

This is a deliberate trade of safety for convenience. A stricter start is one file copy away: `queue/gates.careful.example.json` holds the old values (auto-submit off, caps 2 an hour and 8 a day). It does **not** mean the checks are gone. The next section lists what still stops a bad application with nobody watching.

## What still stops a bad application, automatically

Nothing here needs a person present. Each is code, not a model's judgement:

- **No submitter, no submission.** Nothing can submit until you point `state/submitter.txt` at a submitter command. Until then the door refuses every job with `no-submitter-configured` and changes nothing.
- **No lane can click.** No lane is granted a click or key-press tool. Only the submitter command the door runs can press Submit. The cost: a form that needs a click to reach its next step is parked as `needs-human`.
- **The door re-checks everything on every call:** the kill switches, the hold flag, frozen and closed items, the excluded sites and companies, the site list and minimum score, a validator PASS and a verifier PASS recorded on the **same form hash** the door sees now, and the caps (counted from both the ledger and the application log, the larger count winning).
- **The validator** compares every filled value with your `answers.yaml`, your résumé or an explicit `custom` answer. A value with no source fails.
- **Gated questions** (work authorization, sponsorship, salary, demographics, disability, veteran status, criminal history, clearance, legal attestations) are answered only from an explicit value you stored. A missing or empty value blocks that application as `needs-answer`.
- **The door marks a job `needs-human` before the click**, so a crash or a hang can never lead to a second attempt. A failed or unclear submit is never retried.
- **Rate-limit rules:** on the first 429, a 403 or a bot-detection page, a lane stops sending requests to that site for the pass. No retry into the limit, no address rotation.
- **Resource floors and the cost tripwire.** The free-memory and free-disk floors stop a run before it starts a model session. On the free backend, any non-zero cost stands the backend down (`opencode-off.txt`).
- **LinkedIn is excluded.** `linkedin.com` ships in `excludedSites`.

## What a human must do, once

1. Fill in your profile and `answers.yaml`, **including the gated answers** you are willing to give. A gated question you leave blank is never guessed; it parks that one application. Pull at least one local model (two is better, so `verify` can use a different one from `apply-run`) with Ollama and list it in `engine/opencode/models.txt`; the personal-data lanes will not run without one.
2. Write a submitter command and name it in `$JOBPILOT_HOME/state/submitter.txt`. The door runs it with the job id and the form hash as its last two arguments; exit 0 means submitted, anything else is treated as ambiguous and never retried. The repo does not ship one.
3. Register and enable the scheduled tasks (one paste, in the README quick start).

After that a human is needed only for what a program must not do: a CAPTCHA, a two-factor prompt, legal attestation text you have no stored answer for, or a missing stored answer. Each parks **one** item as `needs-human` or `needs-answer` (listed in `state/needs-human.md`, rewritten hourly) and the run carries on with other work. Nothing waits for you.

## Recommended, not required

Watch the first 20 applications: read what was filled, compare it with your answers, and check the screenshots. Nothing enforces this. It is how you learn whether your `answers.yaml` says what you mean before it speaks for you at scale.

## What you accept

1. **Automated applying can breach a site's terms and get your account banned.** Public job boards and professional networks commonly forbid automation, and sites do detect and block it (one applicant tool's own notes record a bot-detection block after about 260 postings read from one address). Keep volumes low, read each site's terms yourself, and accept the risk. This project does not hide it.
2. **Truthful applications only.** The engine never invents experience, credentials, dates, work authorization, salary or demographic answers. A required question your own data does not answer stops that application and queues the question.
3. **No solver services and no stealth.** No CAPTCHA solving, no fingerprint evasion, no stealth browsers, no proxy rotation. A puzzle or a two-factor prompt goes to your `needs-human` queue and you complete it yourself.
4. **Personal data stays local.** Your résumé, answers, ledger, screenshots and confirmations live under `$JOBPILOT_HOME`, outside git. Do not share them. The lanes that carry your personal data (`apply-run`, `tailor`, `verify`, `followup`, `interview-prep` and `review`) run on **local models only**: the launcher refuses to start one on a cloud model, whatever that model's data terms say, and a lane named in `pii_lanes=` only adds to that list. Only `discover` and `score` may use the free cloud models; they read job postings and, for `score`, a short skills list with contact details removed. Read the terms of any cloud model you list yourself. `models.terms.md` is a note for you; nothing reads it as permission.
5. **LinkedIn is excluded by default.** Its terms forbid automation. Prefer company career pages and ATS job boards, and skip any board whose terms rule automation out.
6. **Relaxed means you own the outcome.** With a submitter configured and the shipped gates, applications go out without you reading them first. A wrong stored answer will be sent wherever it is asked. If you want a person in the loop, copy `queue/gates.careful.example.json` over `queue/gates.json`, or do not create `state/submitter.txt`.

## What the engine will not do

- Submit anything from a lane. Only the submit door can, through your submitter command, and only after its checks pass.
- Send email, create accounts, or sign in outside the designated browser profile. The follow-up lane writes reply drafts into `drafts/` for you to read and send yourself; nothing here sends one.
- Edit your profile, your stored answers or your master résumé.
- Solve a CAPTCHA, use a stealth browser, rotate proxies or retry a failed submit.

## If something goes wrong

Stop it from a terminal; the script writes the marker files for you:

```powershell
pwsh -NoProfile -File engine/kill-switch.ps1 -Name engine -On     # no lane starts
pwsh -NoProfile -File engine/kill-switch.ps1 -Name apply -On      # no submission, the door refuses everything
pwsh -NoProfile -File engine/kill-switch.ps1 -Name opencode -On   # the free backend stops
pwsh -NoProfile -File engine/kill-switch.ps1 -Name apply-run -On  # one lane (any lane name)
pwsh -NoProfile -File engine/kill-switch.ps1 -Name engine -Status # see what is on; -Off resumes
```

The same files work by hand: create `engine-off.txt`, `apply-off.txt`, `opencode-off.txt` or `<lane>-pause.txt` in `$JOBPILOT_HOME/state/`. The `engine` switch stops lane starts and the `submit-ready` job; the `apply` switch alone stops every submission. Removing `state/submitter.txt` also stops every submission. These switches do not close a browser, disable the scheduled tasks or revoke anything: disable those in your scheduler. Then read `logs/run.log` and `logs/applications.log`.
