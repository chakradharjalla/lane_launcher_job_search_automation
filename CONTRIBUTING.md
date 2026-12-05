# Contributing

## Commits and branches

- Conventional commits: `feat:`, `fix:`, `test:`, `docs:`, `chore:`, `refactor:`, with an optional scope, for example `fix(door): refuse a changed form hash`. The message says what changed, why, and what was proved.
- No direct pushes to `main`. Open a pull request; CI must be green.

## Tests

- Every behaviour change comes with a test, written first and seen to fail for the stated reason. Money-like and safety logic (caps, gates, the door, the fence, the validator) gets a known-answer test.
- Tests run offline: no model, no browser, no account, no network. They never submit, send or create anything.
- PowerShell tests live in `tests/*.test.ps1` and use `tests/lib/check.ps1`; Python tests live in `tests/py/` and use `unittest`. Run everything with `pwsh -NoProfile -File run-all-tests.ps1`.
- Never edit an expected value to make a test pass. Never weaken or skip a privacy or security test.
- Fixtures use obviously fake data (`ExampleCo`, `jane@example.com`, `555-0100`), and secret-like strings are assembled at test time, never committed.

## Skills, briefs and rules

Skills, lane briefs, the standing frame and the gate policy change through pull requests, like code. When a run teaches something durable, add it to the most specific rules file with its evidence (what happened, which row or log line), never a vague "be careful" line and never to a global file for a repo-specific rule.

## Never commit data

Nothing from `$JOBPILOT_HOME` belongs in git: no résumé, no answers, no ledger, no screenshot, no confirmation, no log, no browser profile, no `.env`, no key. Run `pwsh -NoProfile -File scripts/scan-identifiers.ps1` before you push; the pre-commit hook and CI run it too, along with `gitleaks` over the full history.

## Style

PowerShell 7 (`#Requires -Version 7.0`), cross-platform: `Join-Path`, no hard-coded backslashes in paths that must run on macOS or Linux, `$IsWindows` guards around anything Windows-only. Python 3.11+, standard library only. LF line endings, UTF-8 without a BOM.
