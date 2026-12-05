# engine/tools: the deterministic core

Models propose, these scripts dispose. Python 3.11+, standard library only. PyYAML is optional: without it, `miniyaml.py` reads the plain YAML subset that `answers.yaml` and the templates use (`pip install -r requirements.txt` adds PyYAML if you want it; one test, `tests/assets.test.ps1`, does need it). A `.json` answers file also works.
Home is `$JOBPILOT_HOME` (default `~/.jobpilot`). Every tool below that writes data writes only under it. A one-line description of each file is also in `docs/TOOLS.md`, and how to run the tests is in `docs/TESTS.md`.

## Command-line tools

| Tool | What it does | Example |
|---|---|---|
| `ledger.py` | SQLite ledger at `<HOME>/ledger.db`. All output is JSON. Exit 0 ok, 2 usage, 3 not found or refused. **Jobs:** `init`, `add-job --json <file\|->`, `list-jobs [--status a,b] [--min-score N] [--limit N]`, `get-job ID`, `set-status ID STATUS [--reason T]`, `claim ID --run-id R`, `release ID --run-id R`, `events [--since ISO] [--lane L]`, `add-event --lane L --action A --result R [--model M] [--backend B]`, `stats`. **Applications:** `add-application ID [--form-hash H]` (refused while one is in flight), `record-check ID --kind validator\|verifier --form-hash H --result PASS\|FAIL`. **Outcomes:** `record-outcome ID --outcome confirmed\|replied --ref R` (for the outcome watcher, not for lanes), `resolve-ambiguous ID --as submitted\|not-submitted --note T` (operator only). **v4:** `save-evaluation ID --json <file\|-> [--score N] [--reason T]`, `set-stage ID STAGE --ref R`, `add-draft ID --kind K --path P`, `list-drafts [--job ID] [--status S]`, `set-draft-status DRAFT_ID STATUS`, `snooze ID --until DATE [--note T]`, `unsnooze ID`, `list-snoozes [--active]`. No password column; `fields` stores a hash, never the value. | `python ledger.py --home ~/.jobpilot claim job-42 --run-id run-7` |
| `validator.py` | Field validator. The snapshot is a JSON list of `{label,name,type,required,value,source[,answer_key]}`. Prints per-field PASS or FAIL with a reason, and the form hash (labels, names, types and required flags; never values). Gated questions pass only from an explicit non-null answer in their own namespace (below), else `needs-answer:<category>`. A legal attestation or signature field never passes (`attestation-needs-human`). Exit 0 PASS, 1 FAIL, 2 error. | `python validator.py --snapshot form.json --answers answers.yaml --gates ../../queue/gates.json` |
| `field_mapper.py` | A label-regex table fills first and last name, email, phone, linkedin, github, city and start date from answers. Prints `{mapped, unmapped}`; a null answer stays unmapped. | `python field_mapper.py --snapshot form.json --answers answers.yaml` |
| `answer_cache.py` | A cache keyed on the normalised question plus a hash of the option list, in `<HOME>/state/answer-cache.json`. `put` accepts only source `answers`, `custom` or `resume`. | `python answer_cache.py --home ~/.jobpilot get --question "Why us?" --options "a,b"` |
| `claims_check.py` | The truthfulness gate for tailored output: every claim must trace to a line of the master résumé, and no number or proper name may appear that the résumé, the posting or the answers do not hold. | `python claims_check.py --resume resume.md --claims claims.json --output resume-tailored.md` |
| `evaluate.py` | The code side of the evaluation lane: validates the model's JSON record and decides the status. The floor is `max(4.0, minScore/20)` on the 1 to 5 scale; the stored score is `round(fit*20)`. | `python evaluate.py --home ~/.jobpilot --job job-42 --record record.json` |
| `injection_scan.py` | Scans untrusted text (postings, pages, emails) for instruction override, hidden text and similar. Prints one JSON object per finding. Exit 0 no high finding, 1 a high finding, 3 usage. | `python injection_scan.py --file posting.txt` |
| `ats_discover.py` | Keyless job discovery from the public Greenhouse, Lever and Ashby board APIs. Code only. Reads `<HOME>/discover.json`, adds new postings as `discovered` (a high injection finding quarantines the row as `needs-human`), and closes postings that vanished from a board that was fetched successfully. A 429 or 403 stops the whole run (exit 3, no retry). | `python ats_discover.py --config ~/.jobpilot/discover.json --home ~/.jobpilot --dry-run` |
| `review_desk.py` | The review desk: a localhost-only page and CLI over the parked (`needs-human`) queue and the drafted replies. `--serve [--port N]`, `--list`, `--answer ID KEY VALUE` (queues the answer in `profile/answers.pending.yaml`), `--skip ID`, `--snooze ID DAYS`, `--open ID`, `--approve-draft ID`, `--discard-draft ID`. Approving a draft sends nothing. | `python review_desk.py --home ~/.jobpilot --list` |
| `report.py` | A read-only report: the funnel, what needs you, one self-contained HTML page. Opens the ledger read-only. | `python report.py --home ~/.jobpilot --html report.html` |
| `../door/apply_door.py` | The guarded submit door (see its header). Modes `--list`, `--ready`, `--job ID --form-hash H [--dry-run] [--snapshot form.json]`. Exit 0 ok, 1 refused, 3 usage or error. The state folder is fixed from `JOBPILOT_HOME`. | `python engine/door/apply_door.py --job job-42 --form-hash <hash> --dry-run` |
| `skill-gate.cjs` | A Node script that checks an MCP and skill config against your own baseline: approved, pinned, and no more than 10 active. | `node engine/tools/skill-gate.cjs --baseline <file> <opencode.json>` |

## Libraries and servers

| File | What it is |
|---|---|
| `ingest.py` | `screen_posting`: cleans a posting and runs the injection scan. A high finding quarantines the job as `needs-human`; a medium one adds an event. Used by `ledger_mcp.py` and `ats_discover.py`. |
| `followup_state.py` | The follow-up state machine: the stage moves only on a legal move at confidence 0.7 or more, a stale `submitted` or `acknowledged` job becomes `ghosted` after 21 days, and a draft is a file under `drafts/`. It sends nothing. |
| `miniyaml.py` | The small, safe YAML reader (the subset the profile files use). |
| `mcp_stdio.py` | A minimal MCP server loop over stdio. |
| `ledger_mcp.py` | The ledger MCP server, started once per lane as `--lane <lane>`. The only way a lane touches the ledger. Tool tables: `docs/TOOLS.md`. |
| `profile_mcp.py` | The read-only profile MCP server. |
| `vault_mcp.py`, `mailbox_mcp.py` | Placeholders: they answer the handshake and serve no tools. |

## Ledger notes

- `claim` takes a job for one run id. A claim older than 420 minutes can be taken over.
- `release ID --run-id R` frees a claim only for the run that owns it. The run id is required.
- `add-job` adds nothing when the id already exists, or when the company, title and normalised URL all match a row with another id. In the second case the answer is `{"id": ..., "added": false, "duplicate_of": "<other id>"}`.
- `set-status` and `add-job` refuse `submitted`, `confirmed` and `replied` (exit 3), and nothing leaves one of those through `set-status`. The sanctioned moves are the door, `record-outcome`, the follow-up stage close and the operator's `resolve-ambiguous`.
- `resolve-ambiguous ID --as submitted|not-submitted --note T` is for the operator only; no lane server offers it. `submitted` records that the click did go through. `not-submitted` clears the stuck job so it can be queued again; it is the one deliberate way to let a job try a second time.
- Stages (`set-stage`): `submitted`, `acknowledged`, `screening`, `interview`, `assessment`, `offer`, `rejected`, `ghosted`. `rejected` and `ghosted` also close the job.
- An older database file is migrated in place, rows kept, the next time any tool opens it.

## Door refusal reasons

The door prints `REFUSED <id>: <reason>. Nothing was changed.` and logs it. Three things happen before the numbered checks, in this order:

- The arguments are checked. The job id must match `[A-Za-z0-9][A-Za-z0-9._:-]*` (otherwise exit 3). The form hash must be 8 to 64 lowercase hex digits (otherwise `bad-form-hash`, exit 1).
- `queue/gates.json` is loaded. If it is missing, unreadable or breaks its rules, the door prints `REFUSED: gates-invalid (...)` and stops (exit 1 for `--job`, 3 for `--list` and `--ready`). It fails closed.
- For a single job, the door takes the lock `state/door.lock`. A second call that finds it held gets `door-busy` (exit 1, nothing logged, nothing changed). Run it again later; the autopilot runner does.

Then the checks, in order. The first one that fails is the reason:

1. `kill-switch`: `state/apply-off.txt` exists.
2. `already-submitted`: the job's status is `submitted`, `confirmed` or `replied`; or an application row of the job is in `submitted`, `submit-started`, `confirmed`, `submit-ambiguous` or `replied`; or any application row has a submitted time; or `logs/applications.log` has a started, submitted or ambiguous line for the job. Checked before every other job rule, so rewriting a status or an application row cannot make the door submit twice. The operator's `resolve-ambiguous --as not-submitted` is the one deliberate way out.
3. `held-by-flag`: the job's `hold` flag is set.
4. `frozen`: the job id is in `frozenItems` in the gates.
5. `posting-closed`: the job is `closed`.
6. `needs-human`: the job is parked.
7. `not-eligible`: the job is not `queued`, `filled` or `validated`.
8. `already-applied`: the same posting under another row is done or in flight.
9. `site-excluded`: the job URL's host matches an excluded site.
10. `site-not-allowed`: with `autoSubmit.enabled` true, the host of the job URL is not in `autoSubmit.sites`. Only the host parsed from the URL counts (https, no user name, port 443, ASCII labels), never the `site` field a lane wrote. A bare name means that board's domains (`greenhouse` is `greenhouse.io`, `lever` is `lever.co`, `ashby` is `ashbyhq.com`); an entry with a dot is a domain and matches itself and its subdomains. A bare name the door does not know, such as `workday`, matches nothing: write the domain.
11. `company-excluded`.
12. `score-below-min`: with `autoSubmit.enabled` true, the score is below `autoSubmit.minScore`.
13. `no-live-form-hash`: no `--snapshot` was given and no hash is stored.
14. With `--snapshot` only: `form-changed` (the live form no longer hashes to the stored hash), `values-differ` (its values differ from the validated ones), `validator-fail` (the validator, run again here on the live form and your answers, does not pass).
15. `validator-not-passed`: no application row with a validator pass.
16. `verifier-not-passed`: no verifier pass (when `requireVerifierPass` is true, the default).
17. `form-hash-mismatch`: the validator or verifier hash is not the live hash.
18. `pin-mismatch`: the hash you gave on the command line is not the live hash.
19. `cap-per-hour`, `cap-per-day`, `cap-per-company-per-week`: counted from the ledger and the door's own log; a submit that started counts.
20. `autosubmit-disabled`: every check passed but `autoSubmit.enabled` is not true. The door records the job as `validated`, submits nothing and says so.
21. `no-submitter-configured`: `state/submitter.txt` is missing or empty. Refused before any status changes. The submitter command is not in this repo.

If every check passes, the door sets the job to `needs-human` ("submit started") **before** it calls the submitter, so a crash or a hang can never lead to a second attempt, and logs `submit-started`. The submitter is called as `<command> -- <job id> <form hash>`, with no shell and a 600 second limit. Exit 0 means submitted. Anything else (a non-zero exit, a timeout, a command that cannot start, a ledger error after the click) ends as `NEEDS-HUMAN <id>: submit-ambiguous. Not retried.` The job stays `needs-human`; look at the site, then settle it with `ledger.py resolve-ambiguous`. The `no-submitter-configured` reason can also appear in this needs-human form if the submitter file vanishes between the check and the call.

## Answer-key namespaces

A gated question (work authorisation, salary and so on) passes only when the filler names an `answer_key` under that category's own top-level name in `answers.yaml`, and that entry holds an explicit, non-empty value equal to the one typed. A key from another category, no key, or a null answer gives `needs-answer:<category>`. There is no "any matching answer" fallback.

| Gated category | Answers key starts with |
|---|---|
| `work-authorization` | `work_authorization.` |
| `sponsorship` | `sponsorship.` |
| `salary` | `salary.` |
| `demographics` | `demographics.` |
| `disability` | `disability.` |
| `veteran` | `veteran.` |
| `criminal-history` | `criminal_history.` |
| `clearance` | `clearance.` |
| `legal-attestation` | `legal.` (the field still never passes: `attestation-needs-human`) |
| `relocation` | `relocation.` |

One exception: a demographics field whose value is a decline phrase passes on the explicit `eeo.policy` answer. A yes or no value passes only against the boolean answer the filler names with `answer_key`, and the key must name one scalar answer, never a whole section. A `source: resume` value must appear in the résumé as whole words; with no résumé given the result says `resume-unchecked`. Only the categories listed in `queue/gates.json` are enforced.
