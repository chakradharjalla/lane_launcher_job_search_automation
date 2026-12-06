# Job sources beyond the public ATS boards

Status: evaluation only, nothing here is installed or wired. Checked on the web on 2026-12-05; no server was run, no account created, no key entered. Anything not confirmed from a primary source is marked UNVERIFIED. Founder decisions are tracked in the GitHub issue linked from the pull request that added this page.

## What exists today

`engine/tools/ats_discover.py` reads the public Greenhouse, Lever and Ashby board APIs with no key and no login, runs every posting through the posting screen, and adds it to the ledger. The submitter and `autoSubmit.sites` accept only those three ATS hosts. So a new source is useful only if its postings carry an apply link on one of them (an aggregator result that points at a company's own page or at a job board is read-only: a person applies).

## Rules a source has to meet (from `RESPONSIBLE-USE.md` and the gates)

- No LinkedIn (`linkedin.com` is in `excludedSites`); skip any board whose terms forbid automation.
- No proxy rotation, stealth browsers or CAPTCHA solvers.
- Personal data stays local: no third party gets the résumé, answers or a logged-in session.
- Adopting a tool, adding an API key, spending money and creating an account are founder gates.
- A new source feeds the ledger from code (like `ats_discover.py`, through the posting screen), not as a tool a lane's model can call; the door stays the only submit path.

## Verdicts

| Source | What it is | Verdict |
|---|---|---|
| Public ATS boards (Greenhouse, Lever, Ashby) | Built (`ats_discover.py`) | In use |
| roTEAMnet MCP | First-party hosted job search; OAuth, `jobs:read` scope is enough; search is free | Fits the rules; needs an account (gate). Read-only. |
| Recruiter Roles MCP | First-party, MIT, free key (1,000 requests a day); recruiter jobs only | Fits; needs a key (gate); too narrow for most users |
| Adzuna API | Official aggregator API; free app id and key; attribution required; commercial use needs a licence | Fits for personal use; needs a key (gate). Prefer calling the API from a discover job over the third-party MCP (last push 2026-01, stale). Current rate limits UNVERIFIED. |
| SerpApi (Google Jobs) | Official MCP, MIT; free 250 searches a month; key | Fits on the free tier; needs a key (gate). Its terms do not address Google's own terms: read them first. |
| Remoet MCP | First-party hosted; catalogue search needs no key | Low value (overlaps the ATS boards); third-party service; adopting it is a gate |
| `amikai/openings-mcp` | Third-party, local, MIT; about 41k ATS companies plus LinkedIn and Indeed public search; tool names UNVERIFIED | Only the ATS-company part could fit, and it adds nothing the boards do not; the LinkedIn and Indeed parts break the rules above |
| Indeed official MCP | First-party, beta; OAuth with an Indeed account; docs say Claude connectors only; unattended use and rate limits UNVERIFIED | Account gate; cannot be assumed to work from an unattended lane. At most an interactive helper. Indeed's old Publisher and Job Search API is retired. |
| Glassdoor | No first-party MCP; third-party hosted scrapers only | Out (scraping) |
| JobSpy MCP servers (`python-jobspy`) | Self-hosted scrapers of LinkedIn, Indeed, Glassdoor, ZipRecruiter; they warn of 429 blocks and recommend proxies | Out: breaks the terms of the sites it scrapes and the no-proxy rule |
| Apify scrapers, HasData | Paid third-party scraper actors | Out: scraping, plus money (gate) |
| `stickerdaniel/linkedin-mcp-server` and other LinkedIn MCPs | Use your logged-in LinkedIn session; tools include messaging and Easy Apply; their README warns of account restrictions | Out: LinkedIn is excluded, and a logged-in session is the opposite of the no-stealth, local-only rules |
| GiraffyReach, LoopCV | Third-party auto-apply services | Out: a third party would hold your résumé and apply on your behalf, bypassing the door and local-only rule. Their terms are UNVERIFIED. |

## Decisions (council, 2026-12-05)

A four-voice council (architect, skeptic, pragmatist, critic) settled the architecture. All four agreed on A and on refusing E.

| Option | Decision | Why |
|---|---|---|
| A. Preference-driven prefilter at ingest | **Build now** | Fixes a measured defect: 19 of 20 queued jobs failed a location check. It fails open (a missing, bare "Remote" or unreadable location is kept), counts every drop by reason, and raises a zero-yield signal so an empty queue is never a silent green. |
| D. Verified board slugs | **Build now, small** | A rate-limited verifier for Greenhouse, Lever and Ashby slugs (one request each, pause between). No bulk seed list is shipped: verified slugs go in the owner's private config. More boards help only if the owner's region uses these three ATSs, which is not measured. |
| B. More keyless ATS APIs (Workable, SmartRecruiters, Recruitee) | **Not built; gated** | SmartRecruiters' public posting API answered keyless on 2026-12-05; Workable and Recruitee were not confirmed. But the door refuses those hosts, so every such job would burn a tailor run and then dead-end. Reopen when the regional ATS share is measured (#21 item 1, still open). The manual-apply route (#21 item 2) exists since 2026-12-06: a posting added through the discover server whose host the door would refuse is stored `needs-human` with `manual-apply: <url>` (`ledger.auto_submittable`), so it skips tailor and apply-run. |
| C. Adzuna API adapter | **Design note only** | Needs a key (founder gate), cannot be proven live without one, and its links are believed to redirect through Adzuna, which the door would refuse. Never weaken the host allowlist to make it look end to end. Reopen when the owner supplies a key. |
| E. Scrapers, session-cookie LinkedIn, third-party auto-apply | **Refused** | Breaks the no-stealth, no-proxy, local-only-data and LinkedIn rules, and adoption is a founder gate. Do not reopen without a written owner decision. |

Open risk the council named: if large employers in the owner's region use Workday or iCIMS (believed, not measured), no option here reaches them, and the honest answer is a founder decision, not more adapters.

## If you want one of these

Pick one source and decide the gate it needs (account or key). The change would be a small keyed or keyless discover job beside `ats_discover.py`, with an offline test against a recorded response, the posting screen on every item, and a rule that only items with a Greenhouse, Lever or Ashby apply URL can ever reach `autoSubmit`. Until then the way to widen discovery is to add more company boards to your private discover config.

## Regional ATS share, measured 2026-12-06 (indicative, issue #21 item 1)

**Method.** One read-only GET of the public careers page of 30 employers I chose (19 in the Nashville area, 11 US-remote tech), 2 s apart, a generic User-Agent, no login, no form. The page text and final URL were searched for the host of 18 ATS products. The sample is mine, not the owner's list; it is small, and a careers page that builds its job links in JavaScript shows no ATS at all.

| Result | Nashville area (19) | US-remote tech (11) |
|---|---|---|
| ATS host found | 8 | 4 |
| of these Greenhouse, Lever or Ashby (what the door accepts) | **0** | 2 (Reddit, SoFi) |
| of these other | Workday 4, Oracle Recruiting 2, Taleo 1, Jobvite 1 | Phenom 1, Eightfold 1 (Twilio's page names Eightfold, yet its job board in the ledger is Greenhouse) |
| no ATS host in the page (script-built page or no link) | 4 | 7 |
| page not reachable (403, 404, DNS) | 7 | 0 |

**What it says.** For the owner's stated places (Nashville hybrid, or US remote), the Nashville employers that could be read use Workday, Oracle Recruiting, Taleo or Jobvite, none of the three the door accepts. The remote tech boards in the ledger are Greenhouse, as the discover job already assumes. So Greenhouse, Lever and Ashby cover the remote-tech half of the target well and the Nashville half not at all in this sample. The 7 unreachable and 11 undetected pages mean this is a lower bound for every product, not a share to quote.

**What it does not say.** A true share over the owner's employers; any employer's ATS when its page hides it; anything about postings that are open now.

**Decision for the owner (founder gate, nothing changed).** Two ways to cover the Nashville half: (a) leave it manual: those jobs reach a person through the manual-apply route (`needs-human`, `manual-apply: <url>`); (b) widen the door's host list, `autoSubmit.sites` and `engine/door/apply_door.py` `ATS_DOMAINS`, to Workday. AIHawk already ships a Workday site note (`workday.md`), so the limit today is the door's allowlist, not the engine; no Workday form has been driven here, so (b) needs its own dry run first. Recommendation: (a) now, and a measured list of the owner's own target employers before any adapter.
