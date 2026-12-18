# Layer rules: Job Pilot is a layer on top of AIHawk, not a rebuild

Status: binding for every coding agent and contributor. Added 2026-12-17 from the tandem plan (epic #28). Read this before adding any file under `engine/`, `lanes/` or `agents/`. A change that breaks these rules is reported on the issue, not merged.

## 1. What this repo is

Job Pilot is the control layer around form-filling tools: discover, score, tailor, ledger, gates, kill switches, the door, receipts. It does **not** rebuild a form-filling agent, a browser extension, or a model router.

Fill order, cheapest first (epic #28):

1. Deterministic: `engine/tools/field_mapper.py`, the answer bank, `validator.py`, and the per-ATS adapters (Greenhouse submitter). No model.
2. Simplify fill, subject to the founder gate in section 4.
3. AIHawk (`feder-cr/Jobs_Applier_AI_Agent`, pinned) as the **fallback** for whatever steps 1 and 2 cannot do, through `engine/aihawk_bridge/`.
4. A human reviews and presses Submit until the review proof in #2 exists.

If a capability exists in AIHawk, Simplify or a maintained library, call it through a bridge. Do not write a second copy. New code belongs only in: the door, the ledger, gates and kill switches, the answer bank, validators and readback checks, deterministic adapters for forms the tools above handle badly, cost metering, and receipts.

## 2. Freeze list (no new features; bug fixes and deletions only)

Do not extend these until one real application has been submitted with a receipt (#2 proof):

- `engine/aihawk_bridge/opencode_shim.py` and the free-model route (rate-limited in testing, abandoned; the OrcaRouter key route does not need it)
- mailbox reader and MCP wrapper (#4)
- weekly-analytics, ghost-sweep, digest, census, pipeline-medic
- followup and interview-prep lanes, review desk
- extra scheduler backends: keep the one OS the owner runs, no new ones
- `--keep-tool-results` tuning (#25)
- new job sources (#17, #21)

No new lane, job, scheduler or reporting script may be added while this list is in force.

## 3. Hard rules that outrank everything

- The door (`engine/door/apply_door.py`) is the only submit path. No lane gets click, type or press-key tools.
- A lane summary is a report, not a ruling. A lane may not log ran/ok or applied=1 without evidence: staging files written and the ledger state changed (#12 comes first).
- No invented answers. Sensitive facts come only from the answer bank.
- Per-application kill switch at 50K tokens. Drop AIHawk if its median exceeds 25 cents per application; drop Simplify if it is unstable on 3 forms.
- Acceptance for the tandem engine: at least 90% of fields correct, 0 invented sensitive answers, median at most 5 cents or 20K tokens per application, receipt evidence every time.
- Mark unproven claims honestly: offline or fixture proof is not live proof, in docs, commits and issue comments.

## 4. Founder gates (park on the issue, never decide alone)

Creating `state/submitter.txt` or any live submit; registering scheduled tasks for real; adopting a new tool, skill or library; adding API keys or CI secrets; spending money (the approved test budget is $5); creating accounts.

**Simplify automation is a founder gate.** Simplify's terms (https://simplify.jobs/terms, read 2026-12-13, not legal advice) restrict access by scripts, headless browsers, browser extensions and agents unless Simplify authorizes it, and `docs/WIRING-GUIDE.md` section 5 currently treats Simplify as manual-only. No agent may install, load, script or drive Simplify until the owner records a decision on #28. Until then Simplify is a human click on the `needs-human` list.

## 5. Before opening a PR

- Say which fill-order step (section 1) the change serves, or why it is door, ledger, gate or receipt work.
- If it touches a frozen item in section 2, stop and ask on the issue.
- If it duplicates something AIHawk or an existing script already does, delete the duplicate instead.
