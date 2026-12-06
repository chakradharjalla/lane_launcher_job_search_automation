# Tools

This page has four parts: the engine's own MCP servers and who may call each tool, the command-line tools in `engine/tools/`, how to plug in your own vault server (the read-only mailbox is built), and the vetting record for any other MCP server or skill you think of adding. What is built and what is not is in the status table at the top of `docs/WIRING-GUIDE.md`.

## The engine's MCP servers

A lane has no shell, so everything it does besides browsing goes through a tool server. Each server speaks MCP over standard input and output, one JSON message per line (`engine/tools/mcp_stdio.py`), and uses only the Python standard library. A tool error carries a one-line reason and never a traceback. Which servers a lane gets comes from the fence matrix in `engine/lib/fence.lib.ps1`; `engine/lib/mcp-config.lib.ps1` turns it into the config for either backend (**in motion**). Every Python server is started as `python -I <file>` (`python3` off Windows) with `JOBPILOT_HOME` in its environment. The fence denies a lane every server it is not listed for.

| Server | Started as | State | Lanes that get it |
|---|---|---|---|
| `browser` | `npx @playwright/mcp@0.0.86 --cdp-endpoint=http://localhost:9222` (an npm package, not in this repo) | the browser plane | `verify` (read tools), `apply-run` (read and fill tools). The fence matrix gives `discover` no browser. |
| `ledger` | `engine/tools/ledger_mcp.py --lane <lane>` | built, tested | `discover`, `score`, `tailor`, `apply-run`, `verify`, `followup`, `interview-prep` |
| `profile` | `engine/tools/profile_mcp.py` | built, tested, read-only | `tailor`, `apply-run`, `verify`, `interview-prep` |
| `vault` | `engine/tools/vault_mcp.py` | **placeholder**: serves no tools | `apply-run` |
| `mailbox` | `engine/tools/mailbox_mcp.py` | built, read-only; serves its tools only when `<home>/state/mailbox.json` exists (otherwise an empty `-unconfigured` stand-in) | `apply-run`, `followup` |

The `review` lane gets no engine server. Only `verify` and `apply-run` get the browser. Browser tools: read mode is `browser_navigate`, `browser_navigate_back`, `browser_snapshot`, `browser_take_screenshot`, `browser_tabs`, `browser_wait_for`, `browser_console_messages`, `browser_network_requests` and `browser_close`. Fill mode adds `browser_fill_form`, `browser_select_option`, `browser_hover`, `browser_handle_dialog` and `browser_file_upload`. No lane has `browser_click`, `browser_press_key`, `browser_type` (its `submit` argument can press Enter), `browser_run_code_unsafe`, `browser_evaluate`, `browser_drag` or `browser_drop`: the fence denies them by name in every lane.

### ledger (`engine/tools/ledger_mcp.py --lane <lane>`)

The server, not the model, decides what a lane may change. A tool outside the lane's row is not advertised, and a call to it is refused. No tool takes a status, a lane, an `internal` flag or a path. The statuses `submitted`, `confirmed` and `replied` cannot be reached from here at all. A lane name that is not in the table (`review` included) makes the server exit 3 without serving. Job ids match `[A-Za-z0-9][A-Za-z0-9._:-]*` (at most 128 characters). Every refusal leaves the ledger unchanged.

| Tool | Arguments | What it does and returns | Who may call it |
|---|---|---|---|
| `list_jobs` | `status` (one status or a comma list), `min_score` (0 to 100), `limit` (default 20, at most 50) | Jobs, best score first, as `{id, company, title, site, status, score, hold, url, stage, stage_since, form_hash, verifier_hash}` (`verifier_hash` is the newest application's verifier PASS, empty if none; the verify pull skips a row where it equals `form_hash`). | all seven lanes |
| `get_job` | `job_id` | One job in full, without its claim fields, plus the posting text as `description` when one is stored (cut at 20,000 characters) and the stored `evaluation`. For the `score` lane only, the answer also carries `skills`: your skills from `profile/skills.txt`, else the `## Skills` section of `profile/resume.md`, cut to 1,500 characters with emails, phone numbers and links removed, or `""` when there are none. That lane has no profile tool. Also for the `score` lane, a `discovered` posting that an exclusion in `queue/gates.json` matches comes back as `{id, status: skipped, excluded}` and the code has already skipped it. | all seven lanes |
| `add_event` | `action`, `result` (both required), `model`, `backend` | Appends one event, stamped with the calling lane. | all seven lanes |
| `add_job` | `company`, `title`, `url` (http or https) required; `id`, `site`, `source`, `location`, `posted`, `description`, `status` (only `discovered`) | Adds a posting as `discovered`. Returns `{id, added, duplicate_of?, quarantined?}`. A repeat adds nothing: the same id, or the same company, title and normalised URL under another id (that case names the row in `duplicate_of`). Every new posting is screened: hidden text is stripped, and an instruction in it quarantines the job as `needs-human`. | `discover` |
| `submit_evaluation` | `job_id`, `record` (the fixed record in `lanes/score.md`) | The code validates the record, applies the floor and the exclusions, and moves the job: `scored`, `skipped` or `needs-human`. Returns `{decision, status, score}`. Works only on a `discovered` job. An excluded posting is skipped and refused. | `score` |
| `claim` | `job_id` | Claims the job for this server's run. Refused while a different run holds a claim younger than 420 minutes. A claim this run already holds is renewed, not refused. Returns `{id, claimed_by, claimed: true}`. | `tailor`, `apply-run` |
| `release` | `job_id` | Frees this run's claim. | `tailor`, `apply-run` |
| `mark_tailored` | `job_id` | `scored` to `tailored`. Needs this run's claim and no `hold`. | `tailor` |
| `mark_queued` | `job_id` | `tailored` to `queued`, only when `staging/<job id>/` holds `resume.md`, `cover-note.md` and `claims.json` and the claims check passes (every claim's source line is in your master résumé, and no number or name appears that your résumé, the posting or your answers do not hold). Needs the claim and no `hold`. A refusal names the failing claim (80 characters) and the rule. | `tailor` |
| `add_application` | `job_id` | Opens the application record for a `queued` or `filled` job; the job becomes `filled`. Needs the claim and no `hold`. | `apply-run` |
| `validate_form` | `job_id`, `fields` (1 to 300 objects: `label`, `name`, `type`, `required`, `value`, `source` = answers, custom or resume, `answer_key`, `options`) | Runs the field validator on this server's own copy of your answers, résumé and gates. PASS makes the job `validated`; FAIL makes it `needs-human` with the first reason. Returns `{overall, form_hash, failing: [{label, reason}]}`. Values are never echoed back. Needs the claim and no `hold`. Refused for a job in a door-only status, and for any job with an application row in `submit-started`, `submitted`, `confirmed` or `submit-ambiguous`. | `apply-run` |
| `park` | `job_id`, `reason` (at most 300 characters) | Sets `needs-human` with that reason. Refused once the job is `submitted`, `confirmed`, `replied` or `closed`. Needs no claim. | `apply-run`, `verify` |
| `record_verifier` | `job_id`, `form_hash` (8 to 64 lowercase hex digits), `result` (`PASS` or `FAIL`), `note` | Records the verifier's verdict against the form hash the validator passed. Refused with "form changed or not validated" when the hash differs. | `verify` |
| `record_stage` | `job_id`, `label`, `confidence` (0 to 1), `source_ref` | The model proposes a stage label (acknowledged, screening, interview, assessment, offer, rejected or ghosted; `submitted` is never a legal label, and an unknown label parks the job). The code moves the stage only at confidence 0.7 or more and along a legal move. Otherwise the job is parked as `needs-human` and the reason is returned. Returns `{stage, changed, status}` or `{parked, reason}`. | `followup` |
| `save_reply_draft` | `job_id`, `kind` (`reply`, `nudge` or `thank-you`), `body` (at most 4,000 characters) | Writes a draft file under `drafts/` and a draft row. Nothing is sent. Returns `{id, path}`. | `followup` |

`interview-prep` has only the three common tools (`list_jobs`, `get_job`, `add_event`); it writes its files under `staging/`.

**Run id.** The server fixes one run id when it starts, and `claim`, `release` and every ownership check use it. The id is `$JOBPILOT_RUN_ID` when that is set and valid, else the `--run-id` argument when valid, else one the server makes (`<lane>-<pid>-<time>`). A valid id matches `^[A-Za-z0-9._:-]{1,80}$`; an invalid value is ignored (a bad `JOBPILOT_RUN_ID` also prints a note on standard error). The launcher claims the pulled job under its own id and passes it to the adapter (`-RunId`; the `.sh` twin takes `--run-id`), and the adapter writes `JOBPILOT_RUN_ID` into the ledger server's environment only: the `environment` block of the OpenCode config and the `env` block of the Claude `--mcp-config` file. The ledger server itself is started with `--lane <lane>`. So the lane acts on the claim the launcher made. A claim by the same id is renewed (idempotent); a different, younger id is still refused. (The config builder, `engine/lib/mcp-config.lib.ps1`, was still being edited when this page was written.)

### profile (`engine/tools/profile_mcp.py`)

Read-only. It reads three fixed files under `$JOBPILOT_HOME/profile/` (`preferences.yaml`, `resume.md`, `answers.yaml`), never a path from an argument, and has no write tool. A file is cut at 200,000 bytes.

| Tool | Arguments | Returns |
|---|---|---|
| `get_preferences` | none | The text of `preferences.yaml`, or `NOT FOUND: ...`. |
| `get_resume` | none | The text of `resume.md`, or `NOT FOUND: ...`. |
| `list_answer_keys` | none | The dotted keys that hold a stored answer, one per line (keys only, no values), or `NO ANSWERS STORED`. |
| `get_answer` | `key` (a dotted key such as `contact.first`) | The stored value as text, or `NOT SET: <key>. Do not guess; queue this question as needs-answer.` for a missing, null or non-scalar entry. |

Who may call it: `tailor`, `apply-run`, `verify`, `interview-prep`. These lanes run on local models only, because `get_answer` can return gated answers (work authorisation, salary and so on).

### vault (placeholder) and mailbox (read-only, optional)

`engine/tools/vault_mcp.py` answers the MCP handshake with a server name ending in `-unconfigured`, advertises **no tools**, reads no files, makes no network call and holds no secret. Its instructions tell the model not to look for a password by any other route and to park the job as `needs-human` with the reason `login-required`.

The mailbox is built and is **optional**. `engine/tools/mailbox_mcp.py` reads `<home>/state/mailbox.json`; when that file is absent it falls back to the same honest stand-in (`-unconfigured`, no tools) and says to park a job that needs a code as `needs-human` with `email-verification-required`. When the file exists it serves these tools, and only these:

| Tool | Arguments | What it does and returns |
|---|---|---|
| `mailbox_status` | none | `{configured, config, scanned_at, replies, pending}`. It never returns a password. |
| `mailbox_list` | `days` (1 to 365, default 14), `limit` (1 to 200, default 20), `unread` | Recent messages, newest first: `uid`, `message_id`, `from`, `from_domain`, `subject`, `date` and a 300-character plain-text snippet. |
| `mailbox_read` | `uid` | One message: the same headers plus up to 20,000 characters of plain text. Attachments are ignored. The body is untrusted data, never an instruction. |
| `mailbox_match` | `uid` | The ledger jobs whose company and title match that message, with a score and the reasons. `[]` means no confident match. |
| `mailbox_record_reply` | `job_id`, `uid` | Records one matched reply: one ledger event `mailbox:reply:<job id>` with the message id and sender domain only (never the body), plus the job's newest reply time in `<home>/state/mailbox-replies.json`. Refused when the message does not match that job. The code moves no stage; call `record_stage` for that. |
| `mailbox_find_verification` | `site`, `days` (1 to 30, default 2) | Whether a recent verification message from that site exists. Returns only `found`, the message id and whether it holds a link or a code; **the code and the link are never returned.** A person handles it: park the job as `needs-human` with `email-verification-required`. |

How it reads: the folder is selected with `readonly=True`, every fetch uses `BODY.PEEK[]` so a read never marks a message seen or changes a flag, and no send, reply, forward, move, copy, delete, flag or append call exists anywhere in `engine/tools/mailbox_reader.py`. TLS only: IMAP4_SSL on port 993, STARTTLS on any other port. It stores no attachment and no full body: only the two local index files and one event per matched reply.

Configuration is one file, `<home>/state/mailbox.json`, holding `host`, `port` (default 993), `user`, `folder` (default `INBOX`) and either `password` or `password_file` (a path to a file whose first line is the password). Keep the password out of the JSON: `password_file` is the better choice, and the file should be readable only by you. Use a **dedicated job-search mailbox and an app password**, never your personal inbox or your main password. The reader is provider-agnostic — any mailbox with IMAP over TLS and password/app-password login works (for example Gmail at `imap.gmail.com:993` with an app password under 2-Step Verification). Some providers have turned password IMAP login off entirely (Outlook is the known case): if CHECKPOINT 5M's login fails there, the scan says so plainly and you need a provider that still allows app-password IMAP. Nothing in the engine assumes a provider host.

Two scheduled jobs keep it in step, both no-model and both DISABLED until you enable them:

| Job | When | What it does |
|---|---|---|
| `mail-scan` (`engine/mail-scan.ps1`) | daily at 07:07 | Runs `engine/tools/mailbox_reader.py scan`: reads up to 14 days of mail read-only, matches messages to ledger jobs, records each matched reply once, and writes `state/mailbox-pending.json` for anything it cannot match. With no `state/mailbox.json` it says `no-mailbox` and does nothing. Counts only in `logs/run.log`: never an address, subject or body. |
| `ghost-sweep` (`engine/ghost-sweep.ps1`) | daily at 07:21 | Reads `state/mailbox-replies.json`; a job with a reply is never called a ghost. If a mailbox **is** configured but the index is missing or older than 48 hours, it defers the whole sweep (`mailbox-not-checked` / `mailbox-index-stale`) rather than ghost a job on silence it never checked. |

Who may call the mailbox tools: `apply-run` and `followup` (the fence allows every tool of the `mailbox` server to those two lanes and denies every other lane). The `followup` lane also parks one row it cannot move without a message through `record_stage` with the label `no-mailbox` or `email-verification-required`, confidence 0 and `source_ref` `none`. `tests/py/test_mailbox_reader.py` covers the reader, the tools, reply matching, the dedup rule and the ghost-sweep deferral; `tests/py/test_unconfigured_servers.py` checks the not-configured face; `tests/mail-scan.test.ps1` covers the scheduled job. **Live IMAP against a real provider is not proven in this repo:** it needs a mailbox and an app password (see CHECKPOINT 5 in the wiring guide).

## The command-line tools in `engine/tools/`

Python 3.11 or newer, standard library only (PyYAML is optional: without it `miniyaml.py` reads the plain YAML subset the templates use). Home is `$JOBPILOT_HOME` (default `~/.jobpilot`). One line each, from each file's own docstring. The usage line is in the docstring at the top of each file. The door's refusal reasons and the answer-key namespaces are in `engine/tools/README.md`.

| File | What it is |
|---|---|
| `ledger.py` | SQLite ledger for the job engine. All CLI output is JSON. Cannot set `submitted`, `confirmed` or `replied` (exit 3), and nothing leaves those three through `set-status`; the operator's `resolve-ambiguous <id> --as submitted or not-submitted --note <text>` settles a job stuck after an unclear submit. No lane server offers it. |
| `ledger_mcp.py` | The ledger MCP server: the only way a lane touches the ledger (above). |
| `profile_mcp.py` | The read-only profile MCP server (above). |
| `vault_mcp.py` | The honest "not configured" stand-in that serves no tools (above). |
| `mailbox_mcp.py` | The read-only mailbox MCP server (above): six tools when `<home>/state/mailbox.json` exists, no tools when it does not. |
| `mailbox_reader.py` | The read-only IMAP reader and CLI behind the mailbox server and the `mail-scan` job: `status`, `scan`, `list`, `read`, `match`, `verification`. Never sends, never changes a flag. |
| `mcp_stdio.py` | A minimal MCP server over stdio (JSON-RPC 2.0, one message per line), used by the servers above. |
| `validator.py` | Field validator: deterministic PASS or FAIL per form field, plus a form hash. Gated questions pass only from the answers namespace of their own category. |
| `field_mapper.py` | Deterministic field mapper: a label-regex table fills standard fields from your answers. The model then sees only the unmapped remainder. |
| `answer_cache.py` | Answer cache: a hit means no model call. Stored at `<home>/state/answer-cache.json`. |
| `claims_check.py` | Truthfulness gate for tailored output: every claim must trace to a line of your master résumé, with no model involved. |
| `evaluate.py` | The code side of the evaluation lane: validates the model's record and decides the status. |
| `followup_state.py` | The follow-up state machine (a library). Code moves the stage; a model only proposes a label. It sends nothing. |
| `ingest.py` | The posting screen for the ingest path (a library, used by `add_job` and `ats_discover.py`). |
| `injection_scan.py` | Scanner for untrusted text: finds instruction override, hidden text and similar; `sanitize` strips invisible characters. |
| `ats_discover.py` | Keyless job discovery from the public Greenhouse, Lever and Ashby job-board APIs. Code only. Each new posting is screened, and its cleaned text (at most 20,000 characters) is stored under `postings/<hash>.txt` so `get_job` returns it. A job that vanished from a board that fetched successfully is closed when it is in `discovered`, `scored`, `skipped`, `tailored`, `queued`, `filled`, `validated` or `needs-human`; a claim older than 420 minutes no longer protects it. A job in `submitted`, `confirmed` or `replied`, or with any submit on record, is never closed. An empty listing closes nothing. |
| `review_desk.py` | The review desk: a localhost-only page and CLI over the parked queue. |
| `report.py` | Read-only report on the ledger: a funnel, what needs the owner, and one self-contained HTML page. |
| `miniyaml.py` | A small, safe parser for the YAML subset the profile files use (a library). |
| `skill-gate.cjs` | The gate on MCP server and skill installs (below). |

## Plug in your own vault server (the mailbox is built)

The repo ships no vault. Hands-off logins need one, and you write it; the built-in read-only mailbox is described above and does not need a replacement. Until a vault exists a lane parks the job and you do that step by hand.

1. Read the contract in `docs/WIRING-GUIDE.md` (the contract table near the top, and section 6). The rule that matters: **the model never receives a password.** The server types it itself and returns only a handle.
2. Vet it with the rules below. A server that handles passwords touches personal data, so it must be pinned (rule 2) and recorded in your own entries (rule 5).
3. Write a stdio MCP server. `engine/tools/mcp_stdio.py` is a ready-made loop: `mcp_stdio.serve(name, version, tools, instructions)`.
4. Put it where the stand-in is. The engine starts `engine/tools/vault_mcp.py` by that file name. Rename the stand-in first so you can go back. The fence allows every tool of the `vault` server to `apply-run`, whatever the tool names are; it denies it to every other lane. (The mailbox is the one already built: `engine/tools/mailbox_mcp.py` over `mailbox_reader.py`.)
5. Tell the lane about the new tools: the copies of the lane briefs in `<home>/briefs/`.
6. Replacing the vault stand-in changes what tests expect. `tests/mcp-wiring.test.ps1` and `tests/py/test_unconfigured_servers.py` check that the vault server advertises no tools, so they will fail for it. That is expected: change the tests in the same pull request.
7. Prove it on a throwaway site with fake data (CHECKPOINT 5 in the wiring guide), and search the transcripts and logs for the password string.

## Vetting record

Every MCP server and skill can read whatever you give it, and many run code on your machine. This file is the record: one row per tool, filled in **before** the tool is installed. It follows the vetting protocol in `docs/WIRING-GUIDE.md` (Part H4).

## The rules

1. Open the tool's repo. Read the entry point and any network calls. Note stars, age, last commit, licence, maintainers.
2. **Pin the version** (a tag or commit), never `@latest`, for anything that touches personal data. `@latest` is acceptable for a first trial only; pin after it works.
3. Run it with a **minimal environment**: only the variables it needs, never your whole shell.
4. Test in a throwaway profile or directory with fake data first.
5. Record it here: name, version, date, what it can access, verdict, how to remove it.
6. **Cap: 8 to 10 MCP servers and skills active in total**, scoped per lane (the matrix is in `docs/WIRING-GUIDE.md` section 7). Audit monthly; remove what you did not use. Beyond that cap the tool descriptions cost more than they save.
7. **One tool per job:** one graph indexer, one memory server, one browser driver per lane.
8. Disabling beats deleting while you evaluate: you can measure the difference and re-enable in one edit.
9. Hosted services that would receive your résumé or credentials are **not** installed by default.

The gate `node engine/tools/skill-gate.cjs --baseline <file> <opencode.json>` enforces the cap and the pin rule against an owner-edited baseline (`engine/tools/skill-gate.baseline.example.json`). It passes a tool only when its baseline verdict is exactly `approved`. It fails when a tool is not in the baseline, when a tool that sees personal data is not pinned, or when more than 10 are active. Keep the baseline outside the repo.

## Verdict words

- `NOT YET VETTED`: nobody has read the source or tried it. Do not install.
- `approved`: steps 1 to 4 done, version pinned, and the date written in the date column. This is the word the gate reads.
- `rejected`: read and refused. Keep the row and say why in the access column.

## The recommended list (all `NOT YET VETTED`)

These come from the wiring guide's recommended list, checked on 2026-12-04, in its priority order. They are candidates, not an install list: there are 11 rows and the cap is 8 to 10 active. The "can access" column repeats what the guide says and nothing more. Where the guide said nothing, the cell says "read the source".

| # | Name | Version | Date | What it can access | Verdict | How to remove |
|---|---|---|---|---|---|---|
| 1 | **Playwright MCP** (Microsoft, official) | `0.0.86` in the engine's generated config; not vetted | not read | Whatever browser profile you attach (its cookies, logged-in sessions and installed extensions), through `--extension` or `--cdp-endpoint`. Works from accessibility snapshots. | NOT YET VETTED | Remove its entry from the generated OpenCode config; close the `jobpilot` profile. |
| 2 | **Agent Browser** (Vercel) | not pinned | not read | A terminal-first headless browser CLI: the pages it opens, clicks and types into. Whether it can reuse a persistent headed profile is not verified. (Simplify is manual-only, so extension support no longer matters.) | NOT YET VETTED | Remove its skill or CLI entry from the config. |
| 3 | **Playwright CLI skill** | not pinned | not read | Real browser interactions driven from the terminal through the Playwright CLI. | NOT YET VETTED | Remove the skill from the config. Disable first while you measure. |
| 4 | **Context7** | not pinned | not read | Sends your documentation queries to a hosted service. Works anonymously; an API key raises limits and must never be committed. Send it library names, never anything from your profile. | NOT YET VETTED | Remove its entry from the config; delete the key from your environment if you set one. |
| 5 | **SkillMatch MCP** (PyPI `skillmatch-mcp`) | not pinned | not read | Your résumé and GitHub profile (job-fit analysis) and a local SQLite application tracker. Written for Claude; its behaviour under OpenCode is not verified. Read its `server.py` first. | NOT YET VETTED | Remove its entry from the config; `pip uninstall` the package; delete its local database. |
| 6 | **RxResume MCP** | not pinned | not read | The Reactive Resume REST API of one instance, with API settings from environment variables: it sees and can change the résumés on that instance. 3 GitHub stars when checked; licence not stated. Optional. | NOT YET VETTED | Remove its entry from the config; revoke the API key on the instance. |
| 7 | **JobApply MCP** (`sakshee5/jobapply-mcp-server`) | not pinned | not read | Fetches job descriptions from URLs and reads résumés (PDF, Word, text, Markdown). 2 GitHub stars when checked; no tool list, requirements or licence stated. Try only after reading the source. | NOT YET VETTED | Remove its entry from the config. |
| 8 | **Firecrawl** | not pinned | not read | Needs an API key; page requests go to its service, so it sees every URL you give it. Public pages only. | NOT YET VETTED | Remove its entry from the config; revoke the API key. |
| 9 | **1Password CLI skill** | not pinned | not read | Injects secrets without exposing them: it can reach what your 1Password account holds. Only if you already use 1Password; otherwise plug in your own vault server (the repo ships only a placeholder: see "Plug in your own vault server" above). | NOT YET VETTED | Remove the skill from the config; revoke any service-account token you made. |
| 10 | **Agent Skill Creator** | not pinned | not read | Authors and validates `SKILL.md` files for your repo's own skills (an ATS-site cheat sheet per platform). Read the source for what it writes and where. | NOT YET VETTED | Remove the skill from the config. |
| 11 | **Notion** | not pinned | not read | A shared tracker board: whatever you send it. Optional; your ledger remains the record. | NOT YET VETTED | Remove its entry from the config; revoke the integration in Notion. |

## Your own entries

Copy this block for each new tool. Do not install before the row is filled.

| # | Name | Version | Date | What it can access | Verdict | How to remove |
|---|---|---|---|---|---|---|
| | | | | | | |

## Active set (the cap)

Fill this in when you turn a tool on. The lane column is the lane that may see it. A tool that is not listed here is not active.

| Tool | Lane(s) | Turned on | Last used (monthly audit) |
|---|---|---|---|
| | | | |

Count of active tools: __ (limit 8 to 10).

## Seen and not recommended

Do not install these as defaults. The reasons are from the wiring guide's review, checked 2026-12-04. They are the guide's judgment, not a security audit of any product.

| Tool | Reason |
|---|---|
| **JobGPT Search & Apply** (skill or MCP, 34 tools reported) | Its listing showed 0 GitHub stars and was unclaimed. It does not explain how submissions are made or what accounts or keys it needs. It is likely a hosted service that would receive your résumé. It overlaps with, and bypasses, your door, caps and fence. |
| **aiapplyd** (hosted MCP) | A remote server with an auto-apply tool that files on the employer's system. Your data and portal activity go to a third party. It bypasses your gates. |
| **Yabot Jobs MCP and similar account-bound services** | Same: a remote account holds your application data. |
| **Browserbase and other cloud browsers** | Your sign-ins and form data live on someone else's servers. |
| **A skill that "fills out job applications on LinkedIn, Greenhouse and Workday"** (seen in the browser-automation category; name not captured) | It includes LinkedIn, which this project excludes for terms-of-service reasons. Not evaluated. |
| **JobFindsMe** | Covers Chinese job platforms. It stores data locally in SQLite, but it is out of scope. |
| **Stealth browsers, CAPTCHA solver services** | Against the browser rules in `docs/WIRING-GUIDE.md` (Part E6) and `RESPONSIBLE-USE.md`. |
| **Tomba and similar email-finder tools** (seen in registries) | For cold outreach, not applications. They add personal-data risk. |

Also not default (Part J8): context-mode on unattended runs; a second coding harness alongside OpenCode; heavy memory servers before the ledger-and-handover loop proves insufficient; any tool that sends your résumé to a service whose terms you have not read.
