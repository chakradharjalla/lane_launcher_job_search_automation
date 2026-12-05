# ATS field-name check (live, 2026-12-04)

Issue #3 asks for one live Greenhouse board run, a field-name diff, and the guide and code updated to the
real names. This page is the record. It proves how **discovery** reads a public board. It does not prove
the submitter's form fields, which are a different surface and still have not been read live.
Update later the same day: Lever and Ashby were also run live and end to end (sections below), so no
discovery board is left on `[VERIFY]`.

## What was run

- Board: `greenhouse:gitlab` (public Greenhouse job board for GitLab).
- Endpoint: `https://boards-api.greenhouse.io/v1/boards/gitlab/jobs?content=true`, no key, no login.
- Date: 2026-12-04. User agent: `jobpilot-live-check/1.0 (+https://github.com/chakradharjalla/lane_launcher_job_search_automation)`.
- Response: HTTP 200, top-level keys `jobs` and `meta`, **231 jobs**.
- Discovery dry run: `python -I engine/tools/ats_discover.py --config <temp>/discover.json --home <temp> --dry-run --board greenhouse:gitlab`.
  Last two events: `{"event":"board","board":"greenhouse:gitlab","status":"ok","listed":231,"new":10,"closed":0}`
  and `{"event":"summary","added":10,"closed":0,"boards_ok":1,"boards_failed":0,"frozen":false,"dry_run":true}`.
  (`added` is 10 because that run set `max_new_per_run` to 10; the board itself listed 231.)
- The same run printed real `new` events with `https://job-boards.greenhouse.io/gitlab/jobs/<id>` URLs and
  `location` values such as `Remote, Canada; Remote, United States`.

## Field-name diff

The code in `engine/tools/ats_discover.py` (`_posting`, greenhouse branch) reads these names. Each one was
present in **231 of 231** jobs:

| Name the code reads | Present | Note |
|---|---|---|
| `id` | 231/231 | integer, e.g. `8771512002`; the code accepts an int or a string |
| `title` | 231/231 | plain text |
| `absolute_url` | 231/231 | `https://job-boards.greenhouse.io/<board>/jobs/<id>` |
| `location.name` | 231/231 | object with a `name` string |
| `first_published` | 231/231 | used for the posted date, falling back to `updated_at` |
| `updated_at` | 231/231 | ISO date string |
| `content` | 231/231 | entity-escaped HTML; `strip_html` unescapes it before parsing |

Other names the response serves (not read, no need): `company_name`, `application_deadline`, `metadata`,
`data_compliance`, `departments`, `offices`, `internal_job_id`, `requisition_id`, `language`,
`ai_disclaimer`, `include_ai_disclaimer`, `ai_opt_out_request_url`.

**Result: no name changed.** The assumed list was right for Greenhouse on this date. The `[VERIFY]` marker
is removed for Greenhouse.

One thing the check did confirm: Greenhouse returns the description **entity-escaped**, so a raw
`<`-search finds nothing (`&lt;div class=&quot;content-intro&quot;&gt;...`). `strip_html` already unescapes
when there is no `<`, and the parsed text began `GitLab is the intelligent orchestration platform for
DevSecOps...` with no tags.

## Lever, live (2026-12-04)

- Board: `lever:leverdemo` (Lever's demo site). Endpoint: `https://api.lever.co/v0/postings/leverdemo?mode=json`, no key.
- Response: HTTP 200, a bare JSON list of **10 jobs** (the code handles the list shape; Greenhouse and Ashby wrap theirs).
- Dry run through the shipped code emitted real `new` events (`https://jobs.lever.co/leverdemo/<id>`, locations
  such as `Atlanta, Georgia`, `New York, New York (remote)`) and the board line
  `{"board":"lever:leverdemo","status":"ok","listed":10,"new":5}` with `max_new_per_run` 5.

Every name the lever branch reads was present as expected: `id`, `text` (the title), `hostedUrl`,
`categories.location`, `workplaceType`, `lists[]` entries with `text` and HTML `content`, plus
`descriptionPlain`/`description` and `additionalPlain`/`additional` where the posting has them (8/10 and 6/10;
the code falls back from plain to HTML and tolerates absence). One shape worth recording: `createdAt` is an
**epoch-milliseconds integer**, which `_posted` already converts; it is not an ISO string.

## Ashby, live (2026-12-04)

- Board: `ashby:ashby`. Endpoint: `https://api.ashbyhq.com/posting-api/job-board/ashby`, no key.
- Response: HTTP 200, top-level keys `jobs` and `apiVersion`, **72 jobs**.
- Dry run (ashby alone, so the run cap did not hide it) emitted real `new` events
  (`https://jobs.ashbyhq.com/Ashby/<id>`, locations such as `Remote - US`, `France (remote)`) and
  `{"board":"ashby:ashby","status":"ok","listed":72,"new":5}`.

Every name the ashby branch reads was present in **72/72**: `id`, `title`, `jobUrl`, `location`, `publishedAt`,
`descriptionPlain`, `descriptionHtml`, `isListed`, `isRemote`. **Result: no name changed on either board.**

## What this does not prove

- That a run **writes** to a ledger: the checks used `--dry-run`.
- Every board: one board per platform was proved. A board that happens to omit a field yields an empty value
  for it in the code, never a guessed one, and a non-200 or malformed response changes no row.
- The application **form** field names (the submitter's job): those are only known for a specific posting
  and are read from the live form by the page itself, not from this board API.
- That the board's terms allow automated reading. That is the operator's call (`RESPONSIBLE-USE.md`).
