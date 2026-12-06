# Tooling audit (Vibe Coding Master Guide, Track B: audit first, fill only gaps)

Date: 2026-12-05. Source guide: `vibe-coding-master-guide.pdf` (Complete Claude Edition, 31 Oct 2026),
adapted — this repo is GitHub + OpenCode/pwsh, not GitLab + Claude Code, so every item below is the guide's
intent mapped to this repo's equivalents. Verdicts: **PASS** (already true here, evidence named),
**FILLED** (gap closed by this change), **PREP** (prepared, enable is a founder gate), **N/A** (guide item
does not apply to a one-repo Python/pwsh public repo; reason given). The guide's own do-not-adopt list is
respected: no second graph indexer, no second memory server, no unattended context-mode hooks, no new
harness installed into the repo.

## Token-saving layers (guide pp. 9–11)

| Layer | Verdict | Evidence on this machine/repo |
|---|---|---|
| ccusage measurement | PASS | `ccusage 20.0.31` installed; `ccusage daily` runs and detects Claude/OpenCode logs. Note: `blocks --live` is NOT a supported flag in this version despite the guide — use `daily`/`monthly`. Baseline habit wired into CLAUDE.md/AGENTS.md. |
| RTK compression | PASS | `rtk 0.43.0`; `rtk gain`: 264.5M input → 88.7M output tokens lifetime. Repo rule: `rtk` prefix on shell commands (CLAUDE.md/AGENTS.md), with the `rtk proxy` escape for output-shaped commands. |
| Headroom proxy/MCP | PASS | `headroom doctor`: proxy running at 127.0.0.1:8787 (v0.41.0, up 3d9h at audit), readiness pass. `.headroom/` already in `.gitignore`. |
| Serena navigation | PASS with GAP | `.serena/project.yml` exists; project memories are NOT onboarded (`onboarding` still returns the first-time brief). Onboarding is separate owner-approved work, not done silently here. |
| Graphify (one graph) | PASS | `graphify-out/graph.json` exists and is committed deliberately (second-machine copy-over per guide App. B); never read whole — query first (wired in CLAUDE.md/AGENTS.md). |
| Context7 fresh docs | PASS | Connected in-session on this machine; rule wired (library questions via Context7, no key committed). |
| Token discipline block | FILLED | `CLAUDE.md` and `AGENTS.md` created at repo root 2026-12-05 with the block adapted from GradeMyPPO CLAUDE.md §15 + guide p.11 (rtk, graph-first, grep-before-read, slices, no re-reads, targeted tests, one error pass, bulk-by-script). AGENTS.md is live-loaded by OpenCode in this repo. |

## Operating rules (guide pp. 4, 8, 18–20)

| Rule | Verdict | Where |
|---|---|---|
| Session startup order + skill precedence (repo-local > global) | FILLED | CLAUDE.md/AGENTS.md "Operating rules": repo rules → issue in full → most-specific skill; conflicts reported. |
| Secrets never travel | PASS | `scripts/scan-identifiers.ps1` + gitleaks in CI; mailbox password stays in `<home>` files; medic output is counts-only by construction. |
| Evidence first (badge ≠ evidence) | FILLED (written) | Operating rules section; already the repo's habit in issue comments and CHECKPOINTs. |
| Founder gates list | FILLED | Operating rules: submitter enable, live submit, real scheduler enable, skill adoption into repo, API keys/CI secrets, spending, accounts. |
| Handover format (done/decisions/dead-ends/next/SHAs + NEXT PROMPT) | PASS | `engine/standing-frame.md` END OF RUN format already carries it for lanes; CLAUDE.md/AGENTS.md now require the same shape on tracker comments for sessions. |
| Append learnings to skills with evidence | PASS (habit) | Exercised this session in `lane-launcher-public-port` and the new `powershell-strict-mode-pitfalls` skill; rule now written in both repo instruction files. |

## Automation items (guide pp. 13–15, mapped GitLab → GitHub)

| Guide item | Verdict | This repo |
|---|---|---|
| Auto-merge / merge trains / infra-only retry | PREP | GitHub repo settings are the owner's (branch protection + auto-merge are not repo files). No merge trains: PR volume here is far below 2/day, so skip-and-say-so per the guide. |
| Renovate everywhere | PASS (equivalent) | Dependabot is the GitHub native: weekly, grouped `github-actions` + `pip` (`.github/dependabot.yml`). |
| Pipeline medic | FILLED (deterministic half) | `engine/pipeline-medic.ps1` + `tests/pipeline-medic.test.ps1`: failure-only diagnosis pattern — deterministic gates first (secret/destructive patterns from `engine/qa-checks.json`), counts only, never retries/merges/posts. The model-judges CI step is PREP: it needs an owner-approved API key/secret (founder gate), so no workflow calls a model yet. |
| @claude CI job | PREP | GitHub equivalent would be an Actions job with a least-privilege token; billing/terms unverified per guide p.6. Not added; the owner enables if wanted, with the exact secret named at that point. |
| Supply-chain scanning | PASS (adapted) | gitleaks (full history) + identifier scan in CI. `npm audit` is N/A (no Node dependencies); Grype/pip-audit are PREP candidates if a Python dependency ever lands. |
| Semantic-release / commitlint | N/A | This is an engine repo with no package releases; conventional-commit-style messages are already the habit. |
| Nightly health pipeline | PREP | Proposed: a scheduled GitHub Actions run of `run-all-tests.ps1` (ubuntu+windows already in CI per-push). Adding a schedule is a CI-behaviour change = founder gate; proposal recorded here, not enabled. |
| Self-running loop + launcher | PASS (stronger here) | This repo *is* the loop: bounded lane launcher (`engine/launch-lane.ps1`, lock/floors/kill switches/run.log, never retries), Lane Briefs in `lanes/*.md` + tracker issues, review lane (`lanes/review.md`) that verdicts and never merges its own work. |

## Not adopted (guide p. 23, respected)

Cloud Routines-style cloud scheduling (GitHub-only triggers don't fit), hosted paid AI reviewers by default,
UptimeRobot free tier for a commercial product (watchdog heartbeat ping + external monitor instead, #6),
context-mode on unattended lanes, a second graph/memory server, another harness inside the repo, ECC/OmniRoute
installs from a wiring session (machine-level, owner decision; OmniRoute switchover is a founder gate).

## Baseline numbers (this audit)

- `rtk gain`: 264.5M → 88.7M tokens lifetime (119,125 commands).
- Headroom proxy up 3d9h at audit; doctor all-pass.
- `ccusage daily` functional; `blocks --live` unsupported in 20.0.31 (recorded so nobody copies the guide flag blindly).
- Repo tests at audit: 44 pwsh files + 803 python tests green before this change; see the commit that adds this file for the after-verification.
