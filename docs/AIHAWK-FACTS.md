# AIHawk facts

Read-only research, 2026-12-04. Nothing was installed, started, or logged in. Every fact is a row:
claim | command or URL | date | result excerpt | verdict.

- Target: `https://github.com/feder-cr/Jobs_Applier_AI_Agent`, branch `main`, head commit `2e7599c3` (2026-12-02), package version `1.0.0` (`src/aihawk/__init__.py`).
- In the tables, `R=feder-cr/Jobs_Applier_AI_Agent` and "contents/X" means `gh api repos/$R/contents/X` (base64 body decoded and read).
- Verdicts: VERIFIED (read in the source or an official page), PARTIAL (true as far as read, or a judgement rests on it), NOT FOUND (looked, nothing there, or not read).
- Excerpts are short quotes or paraphrases. Line numbers are not given because the branch moves daily; re-read the file named.

## 1. Is there a headless or non-interactive CLI?

Answer: **No.** One command, one terminal screen, a visible browser window, and a human who selects jobs and confirms.

| # | Claim | Command or URL | Date | Result excerpt | Verdict |
|---|---|---|---|---|---|
| 1.1 | The only console entry point is `aihawk` | contents/pyproject.toml | 2026-12-04 | `[project.scripts] aihawk = "aihawk.cli:run"` | VERIFIED |
| 1.2 | The command takes one optional resume path plus `--version` and `--help`; it opens a Textual TUI. No subcommands, no search/score/apply flags | contents/src/aihawk/cli.py | 2026-12-04 | `@click.argument("resume", required=False, ...)`, then `AIHawk(default_home().resolve(), resume...).run()` from `aihawk.tui` | VERIFIED |
| 1.3 | `python -m aihawk` is the same entry point | contents/src/aihawk/__main__.py | 2026-12-04 | thin wrapper over `aihawk.cli` | VERIFIED |
| 1.4 | `docs/plugins.md` is not a programmatic API. A plugin is a Markdown prompt for one job site | contents/docs/plugins.md | 2026-12-04 | "A plugin is a prompt, not code: it explains the site to the model." Front matter fields: `name`, `hosts`, `apply_path`, `when` | VERIFIED |
| 1.5 | The browser is always headed | contents/src/aihawk/apply.py (`server_parameters`) | 2026-12-04 | env set to `"STEALTHFOX_HEADLESS": "0"`; the comment says the person sees the window | VERIFIED |
| 1.6 | Linux needs a desktop; no display means the run is refused as "not ready" | contents/src/aihawk/readiness.py; contents/README.md | 2026-12-04 | cause `NO_DISPLAY` set when `os.environ.get("DISPLAY")` is empty; README: "on Linux that needs a desktop" | VERIFIED |
| 1.7 | Sending needs a human: select jobs, press `a`, press Enter | contents/SECURITY.md | 2026-12-04 | the model clicks send "after the person selects jobs and presses `a` and Enter" | VERIFIED |
| 1.8 | The shell installer refuses to run without a terminal | contents/run.sh | 2026-12-04 | checks `/dev/tty`; message says AIHawk needs a terminal to show its screen | VERIFIED |
| 1.9 | A documented unattended or scripted mode exists | grep of README, docs/*.md, CONTRIBUTING.md, src/aihawk/*.py for headless, non-interactive, batch | 2026-12-04 | none found. Tests drive the TUI (`tests/test_tui.py` exists in the tree) but that file was not read | NOT FOUND |

Consequence: "wrapping" AIHawk means driving a Textual TUI through a pseudo-terminal plus a visible Firefox window. The reuse guide's idea of a "thin wrapper through the plugin API" has no basis: there is no plugin API.

## 2. Which model providers and endpoints can its settings use?

Answer: **Only its own gateway, OrcaRouter.** The base URL is a constant. Settings choose model ids, not providers.

| # | Claim | Command or URL | Date | Result excerpt | Verdict |
|---|---|---|---|---|---|
| 2.1 | The base URL is hard-coded | contents/src/aihawk/config.py; contents/src/aihawk/llm.py (`make_client`); contents/src/aihawk/session.py (`key_client`) | 2026-12-04 | `DEFAULT_BASE_URL = "https://api.orcarouter.ai/v1"`; both clients are `AsyncOpenAI(base_url=DEFAULT_BASE_URL, ...)`. No setting or env var overrides it | VERIFIED |
| 2.2 | `aihawk.yaml` keys read by the loader are only these | contents/src/aihawk/config.py (`load_config`); contents/docs/configuration.md | 2026-12-04 | `goals`, `database`, `max_age_days`, `model`, `quick_model`, `decision_model`, `filters.{include,exclude,locations,countries,cities,plan}`. No base URL, provider, or key-variable key | VERIFIED |
| 2.3 | The key comes from `ORCAROUTER_API_KEY`, else a file named `key` in the AIHawk folder | contents/src/aihawk/config.py; contents/SECURITY.md | 2026-12-04 | `KEY_ENV = "ORCAROUTER_API_KEY"`; `api_key()` reads the env var first, then `key`. A comment says "unless the settings name another" but the loader reads no such setting (stale comment) | VERIFIED |
| 2.4 | Default model ids are gateway ids | contents/docs/configuration.md; contents/src/aihawk/config.py | 2026-12-04 | `model` = `deepseek/deepseek-v4.1-flash` (fills forms), `quick_model` = `google/gemini-3.5-flash` (search plan), `decision_model` = `typesafe/jev-1.14` (scores jobs) | VERIFIED |
| 2.5 | Job scoring does not use the OpenAI chat API. It POSTs to a gateway-specific path | contents/src/aihawk/scoring.py | 2026-12-04 | `DECISION_ENDPOINT = "/systemone"`, called with `client.post(DECISION_ENDPOINT, body=..., cast_to=dict)`. `decision_model` cannot point at a generic OpenAI-compatible server | VERIFIED |
| 2.6 | Spend tracking also relies on gateway-only paths | contents/src/aihawk/llm.py; contents/src/aihawk/session.py | 2026-12-04 | `GET /models` (prices), `GET /generation?id=...`, `GET /tools/balance`; header `X-Orca-Request-Id`. Failures are swallowed, so a different gateway would run unpriced, but scoring (2.5) would still fail | VERIFIED |
| 2.7 | The form-filling loop itself speaks standard OpenAI chat with tools | contents/src/aihawk/apply.py (`fill_form`) | 2026-12-04 | `chat(client, model=model, messages=messages, tools=[*tools, FINISH_TOOL])` with `client` from `make_client(config)` | VERIFIED |
| 2.8 | A model id that the gateway lists (for example from another vendor) could be typed into `model` | inferred from 2.2 and 2.4; no gateway model list read | 2026-12-04 | ids are passed through as strings; SECURITY.md says the key must have no model restriction. Not tested, and the gateway's catalogue was not read | PARTIAL |
| 2.9 | Claude, OpenCode free models, or a local model can be used inside AIHawk without changing its code | follows from 2.1 and 2.5 | 2026-12-04 | No. Form filling would need a one-line base-URL patch in a fork, scoring (`/systemone`) would need replacing, and the stuck-check and spend code assume the gateway | VERIFIED |

## 3. What does the `database` manifest URL point to, and does the app phone home?

Answer: the default points at a Hugging Face dataset. Yes, the app contacts several hosts; they are listed below.

| # | Claim | Command or URL | Date | Result excerpt | Verdict |
|---|---|---|---|---|---|
| 3.1 | Default `database` | contents/docs/configuration.md; contents/src/aihawk/config.py | 2026-12-04 | `https://huggingface.co/datasets/feder-cr/jobs/resolve/main/library/manifest.json` (`DEFAULT_DATABASE`). An older URL ending `/main/manifest.json` is mapped to the default | VERIFIED |
| 3.2 | How the manifest is fetched | contents/src/aihawk/database.py | 2026-12-04 | `urllib.request.urlopen(location, timeout=60)` for http(s), else a local path; chunks go into `data/library`, newest first, then only changes. No custom header or User-Agent string in that file | VERIFIED |
| 3.3 | The dataset is a merge of third-party public sources with mixed licences | contents/NOTICE; contents/pipeline/build.py | 2026-12-04 | NOTICE: MIT covers "its code, not this data"; sources include ODbL, CC BY 4.0, CC BY-NC 4.0, an AGPL-3.0 entry and "not stated" entries. `docs/data-sources.md` was not read | PARTIAL |
| 3.4 | Runtime outbound hosts found in `src/` | grep of every `src/aihawk/*.py` for URLs, `urlopen`, `httpx`, `AsyncOpenAI`, `webbrowser` | 2026-12-04 | see the host table below | VERIFIED |
| 3.5 | The browser server is a separate, unpinned PyPI package | contents/pyproject.toml; https://pypi.org/pypi/invisible-playwright-mcp/json | 2026-12-04 | comment: "never pinned: an install takes its newest release". Latest 0.74.0 (2026-11-24), MIT, source `github.com/oss-invisible/playwright_mcp`, summary "Anti detect browser and web browsing agent: undetected, no captchas, no blocks". Same author handle as the AIHawk repo | VERIFIED |
| 3.6 | The key sign-up link is an affiliate link, built into the code and the README | contents/README.md; contents/src/aihawk/config.py | 2026-12-04 | `KEY_URL` is a referral URL; a code comment says AIHawk "gets a share of what is spent through it". The repo also ships a proxy-vendor trial banner image under `assets/` | VERIFIED |

Outbound hosts (runtime):

| Host | Purpose | Source file | Sends user data? |
|---|---|---|---|
| `api.orcarouter.ai` | All model calls (`/v1` chat, `/models`, `/generation`, `/tools/balance`, `/systemone`) | config.py, llm.py, session.py, scoring.py | Yes: CV, answers, page text, form content (SECURITY.md: "Everything sent to it ... leaves your machine") |
| `www.orcarouter.ai` | Referral sign-up page, opened in the user's browser on request | tui.py (`webbrowser.open(KEY_URL)`) | No |
| `huggingface.co` | Job database manifest and chunks | config.py, database.py | No (plain GET) |
| `us.i.posthog.com` | Telemetry capture `/i/v0/e/` | telemetry.py | Anonymous usage events, see section 4 |
| Job posting hosts (for example `boards-api.greenhouse.io`, Workday `/wday/cxs/...`) | "Is the posting closed?" check before applying | liveness.py (`httpx`) | No identity data seen |
| The employer's own application site | Form filling through Firefox | apply.py + `invisible-playwright-mcp` | Yes, by design |
| `mail.google.com`, `outlook.live.com` | Mailbox read in the browser for sign-up codes | apply.py `MAILBOXES`, plugins `gmail.md`, `outlook.md` | Reads the user's mail through the signed-in browser |

Installer-only hosts: `github.com` (code tarball of `main`), `astral.sh` (uv installer), PyPI. Maintainer CI only (not in a user's runtime): `us.posthog.com` dashboard script, Hugging Face API, `raw.githubusercontent.com`, `storage.stapply.ai`, and the third-party source repos listed in `pipeline/build.py`.

## 4. Is the update and telemetry behaviour acceptable for a project that sends users' data?

Answer: the facts are below; "acceptable" is a judgement that depends on the engine's own rules (see section 7). Telemetry cannot be switched off, and every start runs the current `main`.

| # | Claim | Command or URL | Date | Result excerpt | Verdict |
|---|---|---|---|---|---|
| 4.1 | Telemetry exists and goes to PostHog | contents/src/aihawk/telemetry.py | 2026-12-04 | `CAPTURE = "https://us.i.posthog.com/i/v0/e/"`. Events: `app_started`, `start_step`, `app_closed`, `search`, `jobs_scored`, `application` (property lists in the `EVENTS` dict) | VERIFIED |
| 4.2 | It cannot be turned off | contents/src/aihawk/telemetry.py (module docstring); grep for opt-out names | 2026-12-04 | docstring: "it cannot be turned off (2026-11-11)". No `DO_NOT_TRACK` or other opt-out variable in the file; the only skip is `if dry_run(): return` | VERIFIED |
| 4.3 | The maintainers say the payload is anonymous | contents/src/aihawk/telemetry.py; contents/CHANGELOG.md | 2026-12-04 | random per-install id (file `install_id` in the data folder); "no name, email, CV, answer, job, company, link, city or address"; `"$geoip_disable": True`; country read from the locale; site is a vendor name, never a host. A test is said to hold every call to the list (`tests/test_telemetry.py`, not run) | PARTIAL |
| 4.4 | Every start fetches the newest `main` | contents/run.sh; contents/run.ps1 | 2026-12-04 | `uvx --python 3.14 --refresh-package aihawk --from "aihawk @ https://github.com/feder-cr/Jobs_Applier_AI_Agent/archive/refs/heads/main.tar.gz" aihawk`. If offline, it starts the cached copy. No release tag, no pin, no hash | VERIFIED |
| 4.5 | Installer pipes remote scripts to a shell | contents/README.md; contents/run.sh; contents/run.ps1 | 2026-12-04 | README: `irm .../run.ps1 \| iex` and `curl ... \| sh`; the scripts in turn run `curl https://astral.sh/uv/install.sh \| sh` / `irm https://astral.sh/uv/install.ps1 \| iex` | VERIFIED |
| 4.6 | The maintainers state the model is not checked while it works in the browser | contents/SECURITY.md | 2026-12-04 | "Nothing checks what the model does in the browser"; the model "fills every required field", picks a closest option or plausible number, ticks required boxes, "These go out in the person's name, unread, after one yes" (wording condensed) | VERIFIED |
| 4.7 | The gateway's own data terms (retention, training) | https://orcarouter.ai (terms, privacy) | 2026-12-04 | not read | NOT FOUND |
| 4.8 | "Acceptable for a public project" | judgement from 4.1 to 4.7 and 2.1 | 2026-12-04 | Fails two engine rules: personal data goes to a provider whose terms are unread (4.7), and an outbound channel cannot be disabled (4.2). See section 7 | PARTIAL |

## 5. Maintenance state

Answer: very active, one maintainer team, no versioned software releases.

| # | Claim | Command or URL | Date | Result excerpt | Verdict |
|---|---|---|---|---|---|
| 5.1 | Last commit | `gh api repos/$R/commits?per_page=3` | 2026-12-04 | `2e7599c3` at 2026-12-02T05:30:55Z (merge of PR 1572); repo `pushed_at` the same | VERIFIED |
| 5.2 | Commit rate | `gh api "repos/$R/commits?since=2026-11-04T00:00:00Z&per_page=100" --paginate` | 2026-12-04 | 345 commits in 30 days (automated commits not separated out) | VERIFIED |
| 5.3 | Open issues and PRs | `gh api "search/issues?q=repo:$R+type:issue+state:open"` and `type:pr` | 2026-12-04 | 2 open issues (a Windows "browser blocked" report opened 2026-12-02 and a README badge suggestion opened 2026-12-03), 0 open PRs; 700 issues and 735 PRs closed | VERIFIED |
| 5.4 | Latest release | `gh api repos/$R/releases` (30 listed), `gh api repos/$R/tags` | 2026-12-04 | every release is data or test fixtures (tags `jobs-<date>`, `jobs-latest`, `jobs-deltas-<month>`, `golden-<hash>`, `article-views`); newest 2026-11-08. No software release. `CHANGELOG.md` top section is "Unreleased"; `__version__ = "1.0.0"` | VERIFIED |
| 5.5 | Licence file | contents/LICENSE; `gh api repos/$R --jq .license.spdx_id` | 2026-12-04 | "MIT License, Copyright (c) 2026 feder-cr"; API says `MIT`. NOTICE: MIT covers the code, not the job data | VERIFIED |
| 5.6 | Size and age | `gh api repos/$R` | 2026-12-04 | created 2024-08-04; 32,743 stars; 4,780 forks; contributors endpoint returned 2 accounts on its first page | VERIFIED |
| 5.7 | CI | contents/CONTRIBUTING.md | 2026-12-04 | tests on every push to `main`, every PR, and daily 05:41 UTC; unit tests on Ubuntu, Windows, macOS with Python 3.11 and 3.12 | VERIFIED |
| 5.8 | Python version story | contents/pyproject.toml; contents/run.sh; contents/run.ps1 | 2026-12-04 | `requires-python >=3.11`, classifiers 3.11 and 3.12, but both launchers pin `3.14` | VERIFIED |

## 6. Other facts the reuse guide asked to confirm

| # | Claim | Command or URL | Date | Result excerpt | Verdict |
|---|---|---|---|---|---|
| 6.1 | Dry-run variable is `AIHAWK_DRY_RUN`; trace variable is `AIHAWK_TRACE` | contents/src/aihawk/config.py (`DRY_RUN_ENV`); contents/src/aihawk/apply.py (`TRACE_ENV`); contents/docs/configuration.md | 2026-12-04 | both names present exactly as the guide says | VERIFIED |
| 6.2 | Any non-empty value turns dry run on, including `0` and `false` | contents/src/aihawk/config.py | 2026-12-04 | `bool(os.environ.get(DRY_RUN_ENV, "").strip())`. To switch it off, unset the variable | VERIFIED |
| 6.3 | What dry run does | contents/docs/configuration.md; contents/src/aihawk/telemetry.py | 2026-12-04 | the form is filled and the send control found; the job is recorded `blocked` with a screenshot; nothing reaches the employer; trace is on; telemetry is not sent | VERIFIED |
| 6.4 | `AIHAWK_TRACE` alone writes the trace on real applications | contents/docs/configuration.md; contents/src/aihawk/apply.py | 2026-12-04 | "`AIHAWK_TRACE` set alone writes the file for real applications too" | VERIFIED |
| 6.5 | Trace logs can contain form content | contents/src/aihawk/apply.py (`_Traced`, `_secrets_in`) | 2026-12-04 | every tool call is appended as `-> <tool> <arguments, first 300 chars>` and `<- <result text, first 300 chars>`. Only the `account_password` value is replaced with "(hidden)". Typed values such as email, phone and address answers are not redacted | VERIFIED |
| 6.6 | Files in the AIHawk folder (default `~/.aihawk`) | contents/src/aihawk/config.py, store.py, telemetry.py; contents/SECURITY.md | 2026-12-04 | `aihawk.yaml`, `cv.md`, `key` (if typed), `answers.yaml` (legacy, renamed `.imported`), `applied.csv`, `plugins/`, `browser-profile/` (Firefox profile with sign-ins), `data/jobs.db`, `data/secret.key`, `data/trace.log`, `data/proofs/<job>.png`, `data/library/`, `data/install_id` | VERIFIED |
| 6.7 | `data/jobs.db` is SQLite with three tables | contents/src/aihawk/store.py | 2026-12-04 | `jobs` (id, company, title, url, apply_url, description, status, score, note, sent_at, final_url, verdict, page_text, screenshot, cost, reason, ...), `answers` (name, value, source, updated), `accounts` (host, email, made_at). The guide named only two of the three | VERIFIED |
| 6.8 | Job status is stored in `jobs.status` | contents/src/aihawk/store.py | 2026-12-04 | values: `new`, `passed_over`, `shortlisted`, `scored`, `failed`, `blocked`, `refused`, `unconfirmed`, `submitted` | VERIFIED |
| 6.9 | The portal account password is sealed on disk but shown in plain text in the UI | contents/docs/configuration.md; contents/src/aihawk/store.py; contents/SECURITY.md | 2026-12-04 | encrypted in `jobs.db` with the key in `data/secret.key` ("files together open it and either alone does not"); "shown plain under Your answers" | VERIFIED |
| 6.10 | Platform support: Windows and Linux x86-64 can send; macOS cannot | contents/README.md; contents/src/aihawk/readiness.py | 2026-12-04 | README: on a Mac AIHawk "finds and scores the jobs, but cannot send applications yet: its browser has no Mac version"; readiness cause `NO_BROWSER_HERE` for "a Mac, or Linux that is not x86-64" | VERIFIED |
| 6.11 | 16 sites are listed, most with one real confirmed send | contents/docs/sites.md | 2026-12-04 | 16 rows (Greenhouse, Ashby, Lever, JazzHR, BambooHR, Personio, SmartRecruiters, Recruitee, Teamtailor, Workable, Paylocity, Breezy, Workday, iCIMS, Gem, Pinpoint); statuses such as "sent and confirmed on a real form", "stops at a captcha about half the time", "send clicked, not confirmed" | VERIFIED |
| 6.12 | Captchas are not solved | contents/SECURITY.md | 2026-12-04 | "A captcha or sign-in is not bypassed"; the form is reported blocked. Note the tension with 3.5, whose summary advertises "undetected, no captchas, no blocks" | VERIFIED |
| 6.13 | The bundled plugins are reusable reference material | `gh api repos/$R/git/trees/HEAD?recursive=1` | 2026-12-04 | 17 Markdown files in `src/aihawk/plugins/` (14 ATS vendors plus `gmail.md`, `outlook.md`, `menus.md`); repo is MIT | VERIFIED |

## 7. What this means for the engine

**SUPERSEDED on 2026-12-05 by the owner's decision that AIHawk is the required apply engine; see section 8.** The recommendation below is kept as the dated record of 2026-12-04.

**Recommendation (2026-12-04): skip AIHawk as an engine component. Do not integrate it and do not wrap it.**

Reasoning, in order of weight:

1. The wiring guide's own decision rule (section 9) says to skip it if it cannot run without a keyboard and cannot use free or local models. Both conditions are true: it is a TUI with a human confirm step (1.2, 1.7) and a hard-wired single gateway including a proprietary scoring endpoint (2.1, 2.5).
2. A wrapper would have to drive a terminal screen and a visible Firefox window through a pseudo-terminal. That is fragile, needs a desktop session on Linux, and cannot send on macOS (1.5, 1.6, 6.10).
3. It conflicts with the engine's personal-data rule: every CV, answer and page goes to a gateway whose terms nobody here has read (4.7), telemetry cannot be disabled (4.2), each start runs unreviewed `main` plus an unpinned anti-detection browser package (4.4, 3.5), and the trace file can hold form content (6.5).
4. Its own security notes say nothing checks the model in the browser and answers go out unread (4.6). The engine's validator, verifier and submit door exist to prevent exactly that.

What to take instead (all optional, all read-only):

- Read `src/aihawk/plugins/*.md` (MIT) as field-tested notes for the scripted Greenhouse, Lever and Ashby handlers (6.13).
- Treat its job database as a possible discovery source only after `docs/data-sources.md` and each source licence are read; the mix includes non-commercial and AGPL entries (3.3).
- If someone still wants to run it, run it by hand, outside the engine and outside any lane, with `AIHAWK_DRY_RUN` set, and accept the telemetry and gateway terms personally. Never from the scheduler.

Not settled here: the gateway's terms (4.7), whether the TUI can be driven by Textual's test pilot (1.9), and the licence of each job-data source (3.3).

## 8. Update 2026-12-05: owner decision and the screenless core

The owner decided on 2026-12-05 that AIHawk is the required, primary apply engine. Facts read for that decision (`R=feder-cr/Jobs_Applier_AI_Agent`, branch `main`, head `2e7599c35bde81936ceb70ee4c2a1a18675d2006`, read in a local clone; nothing sent anywhere):

| # | Claim | Command or file | Date | Result excerpt | Verdict |
|---|---|---|---|---|---|
| 8.1 | AIHawk's core has no screen in it | `src/aihawk/session.py` module docstring | 2026-12-05 | "One person's search, with no screen in it: find, rank, apply. The terminal interface drives this; tests drive it too." | VERIFIED |
| 8.2 | One call fills and sends one stored job | `Session.apply(item, log)` in `session.py` | 2026-12-05 | raises `ConfigError` if the job is already sent; checks the posting is open; calls `apply_to_job`; records the outcome | VERIFIED |
| 8.3 | `Session(workspace)` builds its own config, plugins, store and telemetry from a folder | `Session.__init__` in `session.py` | 2026-12-05 | `load_config`, `load_plugins`, `Store(config.store_file)`, `Telemetry(data_dir)` | VERIFIED |
| 8.4 | A job goes in with `Store.add(Job)` and comes out with `Store.get(id)`; `Job` has `id, company, title, location, url, apply_url, description, lexical` | `store.py`, `database.py` | 2026-12-05 | `add(self, job: Job) -> bool`; `get(self, job_id) -> Stored` | VERIFIED |
| 8.5 | The model client is an argument of `apply_to_job` | `apply.py` | 2026-12-05 | `client: AsyncOpenAI`; whether a non-OrcaRouter client works end to end was not tried | PARTIAL |
| 8.6 | The pinned install works | `uvx --python 3.14 --from "aihawk @ <tarball of the commit>" aihawk --version` | 2026-12-05 | `aihawk, version 1.0.0`, 61 packages, exit 0 | VERIFIED |
| 8.7 | No gateway key on this machine | environment and user-scope presence check, value never printed | 2026-12-05 | absent | VERIFIED |
| 8.8 | Whether a dry run needs the key | not read: `apply.py` sets `trial = dry_run()` | 2026-12-05 | | NOT FOUND |
| 8.9 | `Session` builds its model client lazily and keeps it in `_client`; `make_client` is the only place that needs the key | `session.py` lines 56 and 119-122, `llm.py` `make_client` | 2026-12-05 | a client set on `session._client` is used instead of the gateway one; the bridge does this for `AIHAWK_MODEL_BASE_URL` (loopback only) | READ, not run to the end |
| 8.10 | A dry run needs the person's CV file as well as `cv.md` | the first bridge dry run on a local model ended in `ConfigError: your CV file is not kept: load your resume again` (read in AIHawk's `data/errors.log`) | 2026-12-05 | `Session._own_cv()` wants `data/cvs/original-cv.*`; `aihawk <resume>` makes it; the bridge now names it before AIHawk runs (issue #24) | VERIFIED |
| 8.11 | A local model on this machine did not complete a dry run | `gemma4` (9.6 GB) through Ollama, one public Greenhouse posting, temp ledger, 2026-12-05 | 2026-12-05 | it ran 100% on the CPU with a 4096-token context, and the machine had 0.2 GB of 15.7 GB free; Claude Code stopped the run for low memory. No form was filled | NOT PROVEN: not retried; try a smaller model or free memory first |
| 8.12 | OpenCode's free models did not answer a keyless call | one-word prompt, no personal data, `Authorization: Bearer public` to the catalog's OpenAI-compatible address (`https://opencode.ai/inference/openai/v1`), the ten pool models plus two others, 2026-12-05 | 2026-12-05 | 7 of 10 pool models: HTTP 429 `FreeUsageLimitError` ("Free usage limit reached"); the other 3: HTTP 400 `server_error`; none answered. A fallback and retry chain cannot help while every free model is at its limit; no client headers were copied to get past the limit. The same through the OpenCode terminal CLI with the launcher's locked-down config (`opencode run --format json --model <id> --standalone --auto`, every tool denied, a scratch folder): 3 of 3 models (big-pickle, hy4-flash-free, deepseek-v4.1-flash-free) returned `provider.free-limit` 429. All free models share one allowance, so rotating between them cannot get past it. Also unsettled: `opencode run` is an agent session, while AIHawk's apply loop needs chat completions with tool calls and JSON-schema output | VERIFIED for that moment; NOT PROVEN for any later time |
| 8.13 | AIHawk drove a real Greenhouse form through free OpenCode models in the terminal | the bridge `--dry-run` on one public posting, a throwaway fictional profile, AIHawk's own browser, model calls through `engine/aihawk_bridge/opencode_shim.py` (rotation over 8 free ids), 2026-12-05 | 2026-12-05 | its trace shows `browser_list`, `browser_snapshot`, `browser_read_html`, then typed first name, last name, email and phone, and attached the CV upload, about 100 s per model step, over 950 s; nothing was sent (dry run). The run was cut off by my own 28-minute `timeout`, so it did not reach the send step | VERIFIED for those steps; NOT PROVEN: a complete dry run, the send step, a real profile, any live send |
| 8.14 | A full dry run through free models needs more than an hour and more memory than this machine had free | three attempts after the first, 2026-12-05 | 2026-12-05 | attempt 2 was stopped by Claude Code for low memory (0.7 to 1.7 GB free of 15.7 GB, from other programs) before it logged a model call; attempt 3 (asked for by the owner) ran about 30 minutes with 13 model calls ok and 7 failed (5 free-limit, 1 timeout, 1 empty reply; the pool rotated past each), lost about 25 minutes to one stretch of timeouts and rotation, saw `browser_read_html` fail once with "this browser has no page open" (cause unknown; the model re-opened the page), typed the first name, and was stopped for low memory (0.3 GB free). None reached the send step; not restarted | NOT PROVEN: needs free memory (the large users were the system's memory compression, WSL and Defender, not this run) and a longer limit; consider a shorter per-call timeout than 300 s |
| 8.15 | A dry run came back "ok" with no field entered: AIHawk's dry run does not check the page | attempt 4, the bridge `--dry-run` on the same posting, shim rotation over 8 free ids, fresh pinned venv, 2026-12-05 | 2026-12-05 | the bridge printed `DRY-RUN j1: ok` (exit 0, receipt `dry-run`) after 834 s and 6 model calls (5 more failed: 1 timeout of 444 s, 4 free-limit, then `nemotron-3.5-lightning-free` answered). The trace shows `browser_navigate`, `browser_snapshot`, then `browser_upload_files` and `browser_evaluate` both failing with "this browser has no page open", then `finish_form` status `ready` listing every field as filled, with no `browser_type` call at all. `apply.py` (lines 784-795) takes `finish_form`'s word and does not re-read the page in a dry run, so `blocked/dry_run` says only that the model called `finish_form`. The page vanished after a model gap of 130 s (also 160 s in attempt 3); the cause is not known (the page may have been closed by the browser engine or the site, or lost under memory pressure). Bug in the bridge, fixed: `fields_entered()` counts the successful `browser_type`, `browser_select_option` and `browser_upload_files` calls in the last block of `data/trace.log`, and a dry run with none ends `failed/nothing-entered` (exit 1). On this run's real trace it counts 0 | VERIFIED: the false pass and the new check (offline test plus the real trace); NOT PROVEN: a dry run that fills the form and reaches the send step, why the page closes, any live send |
| 8.16 | The first venv of this session lost files | `aihawk-venv-2`, found when attempt 4 died in seconds with `ModuleNotFoundError: mcp.server.fastmcp.utilities.func_metadata` | 2026-12-05 | 35 of its packages had files listed in their `RECORD` but missing on disk (`h11/__init__.py`, `anyio/_backends/__init__.py` and others). Cause not found (it worked in earlier runs). `install.ps1 -Venv <new folder>` rebuilt it from the pin, and the same check on the new one finds 0 missing | VERIFIED: the rebuild; NOT PROVEN: what deleted the files |

This settles the open question in 1.9 in a different way: a driver does not need Textual's test pilot, because `Session` can be called directly. Still not settled: the gateway's terms (4.7), the licence of each job-data source (3.3), a live run, and what it costs per application. Tracking: issue #22.
