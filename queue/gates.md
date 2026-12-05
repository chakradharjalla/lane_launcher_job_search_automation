# Gates (generated view)

> Generated from `queue/gates.json` by `engine/gates/generate-gates-md.ps1`. Do not hand-edit this file as authority; edit `queue/gates.json` with a cited source and regenerate.

- Version: 1
- Updated: 2026-12-04
- Hold mechanism: `hold` flag on the job row [source: shipped default]

## Auto-submit

- Enabled: true
- Minimum score: 75
- Sites: greenhouse, lever, ashby
- Verifier PASS required: true
- Source: relaxed default: owner chose minimal approvals; the door still runs every automatic check

## Caps

- Per hour: 3
- Per day: 12
- Per company per week: 1
- Source: relaxed default: owner chose minimal approvals; the door still runs every automatic check

## Excluded sites

| Site | Reason | Source |
|---|---|---|
| linkedin.com | terms of service forbid automation | RESPONSIBLE-USE.md |

## Excluded companies

None. To exclude a company (a current employer, say), add an entry to `excludedCompanies` in `queue/gates.json` and regenerate this file:

```json
{ "company": "ExampleCo", "reason": "current employer", "source": "owner note" }
```

## Gated questions

A form question in one of these categories is never answered by a model: the item goes to `needs-human`.

| Category | Source |
|---|---|
| clearance | shipped default |
| criminal-history | shipped default |
| demographics | shipped default |
| disability | shipped default |
| legal-attestation | shipped default |
| salary | shipped default |
| sponsorship | shipped default |
| veteran | shipped default |
| work-authorization | shipped default |

## Frozen items

None.

## Sequencing

None.

## Validation rule

Every gate entry must carry a source. Missing or invalid gates data is fail-closed for enforcement decisions.
