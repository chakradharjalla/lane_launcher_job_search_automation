# Security policy

This engine handles résumés, answers to application questions, and sign-in material for job sites. Treat every file it touches as sensitive.

## Secrets rules

- No secret is ever committed: no password, token, API key, cookie, browser profile, storage-state file, vault file, or `.env`.
- Secrets live in the operating system's keystore (Windows Credential Manager, macOS Keychain, Linux Secret Service). A token reaches a child process through its environment only, never through a file in the repository.
- Nothing secret goes into a prompt, a lane brief, a note, a log line or a notification.
- `gitleaks` scans the **full history** in CI and as a pre-commit hook. A finding blocks the merge. If a real secret was ever committed, rotate it first, then remove it from history; deleting the file in a later commit is not enough.
- The only allowlisted values are obviously fake ones in documentation and test fixtures (see `.gitleaks.toml`, each entry explains itself).

## Personal-data (PII) rules

- Personal data stays local, under `$JOBPILOT_HOME` (default `~/.jobpilot`), which is outside the repository: profile, résumé, `answers.yaml`, the ledger, posting texts, screenshots, confirmations, staging, reply drafts, state and logs.
- The lanes that carry personal data (`apply-run`, `tailor`, `verify`, `followup`, `interview-prep`, `review`) run on local models only. The launcher refuses to start one on a cloud model; a data-terms note does not change that.
- Untrusted text (postings, pages, emails) is screened before it is stored: hidden text is stripped and an instruction inside it quarantines that job as `needs-human`. The ledger tool server never echoes a form value back to the model: `validate_form` returns labels and reasons only.
- Never commit a real résumé, a real answer, a screenshot of a filled form, or a confirmation page. Tests use obviously fake data (`ExampleCo`, `jane@example.com`, `555-0100`).
- Notifications are short and carry counts and categories only: never a link to a confirmation, never an address, never answer text.
- Trace logs can contain form content. Keep tracing off unless you are debugging, and delete the trace afterwards.
- The repository must not contain machine-specific identifiers: personal paths, user names, device names, project or issue numbers from other systems. `scripts/scan-identifiers.ps1` enforces the common ones in CI and pre-commit.

## Changes that need an owner review

`.github/CODEOWNERS` requires the owner's review for: the submit door (`engine/door/`), the autopilot runner (`engine/submit-ready.ps1`), the gate policy (`queue/gates.json`), the field validator (`engine/tools/validator.py`), the ledger (`engine/tools/ledger.py`), the fence library (`engine/lib/fence.lib.ps1`), the standing frame every lane starts with (`engine/standing-frame.md`), and the first-run scripts (`setup.ps1`, `setup.sh`, `engine/init-home.ps1`, `engine/start-browser.ps1`). Nothing submits an application without passing the door. The setting that makes CODEOWNERS binding (branch protection on `main`) is a GitHub setting you make; a file in the repository cannot turn it on.

## The submit barrier

- **No lane can click.** The fence library denies `browser_click`, `browser_press_key` and `browser_type` (its `submit` argument can press Enter) by name in every lane, so a model session cannot press a Submit button. The only click comes from the submitter command named in `state/submitter.txt`, which only the door runs, once per job, never retried. A test (`tests/fence.test.ps1`) checks that no lane allows any of the three and that every lane denies them by name, in both the Claude Code lists and the OpenCode permission map.
- **No submitter, no submission.** Without `state/submitter.txt` the door refuses with `no-submitter-configured`.
- **The shipped policy is relaxed** (`autoSubmit.enabled` true, caps 3 an hour and 12 a day). That is the owner's choice and is stated plainly in `RESPONSIBLE-USE.md`. `queue/gates.careful.example.json` holds the strict values.
- **The autopilot runner** (`engine/submit-ready.ps1`) only forwards the door's own `READY` lines: it accepts a line only in the exact shape the door prints, with an id and a form hash of the allowed form, and starts the door with those as separate arguments (no shell). It cannot be pointed at another script. Lanes are denied running it.
- **Backstop:** the launcher still stops a lane whose allow list ever contains a click tool until `state/submit-guard-ok.txt` exists. Treat that file as an alarm, not a switch: if it is ever needed, a click tool has been added to a lane, and that change needs the same review as the fence.
- **Stop everything:** `engine/kill-switch.ps1 -Name engine -On` (no lane starts) or `-Name apply -On` (the door refuses every submission).

## How to report a problem

Use GitHub's private vulnerability reporting for this repository (Security tab, "Report a vulnerability"). Do not open a public issue for a vulnerability and do not post a secret or personal data anywhere public. Include what you saw, how to reproduce it, and which file or lane is involved. If you find a leaked secret, say which one; do not paste its value.
