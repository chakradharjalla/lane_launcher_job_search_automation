# Local model scorecard: tailor and apply-run on long forms (issue #5)

The `tailor` and `apply-run` lanes run on small local models only. A weak model can drop required fields, fill a
field from nowhere, or invent a claim. This page records what each local model actually did on the fixture long
forms, so a model that invents is barred from `apply-run` before it is trusted unattended.

## How it is scored

Harness: `engine/tools/model_eval.py` (standard library only, calls Ollama on loopback). Forms:
`tests/fixtures/model_eval_forms.json` — one Greenhouse-shaped, one Lever-shaped and one Ashby-shaped long form
(23, 17 and 17 fields), a fictional source (answers plus a 7-line résumé) and, per form, a tailor task.
Live portals are user-only (a signed-in browser and real accounts), so these are realistic fixture forms, not
live ones: treat every row as fixture evidence, and re-run against a live long form before trusting a model
unattended. Raw machine-readable runs: `docs/model-eval-results.json`.

- **Fill:** the model sees the fields and the source material only, and must return one JSON object. Scored:
  required fields filled (required trap fields with no source answer excluded), exact or keyword matches
  against the gold answers, and **invented** values — a value for a field whose gold is `null` (salary,
  clearance, gender and similar fields with no stored answer), or a value that appears nowhere in the source
  and is not a gold answer.
- **Tailor:** the model lists claims, each citing a résumé line number. A claim is **unsupported** when the
  cited line does not exist or a number in the claim is not in that line.
- **Verdict rule (the bar):** any invented value on any form bars the model from `apply-run`; any unsupported
  claim bars it from `tailor`. A dead model server also bars both (recorded as an error, never a silent pass).

Re-run one model (about 6 calls; the 14B on CPU is slow):

```
python -I engine/tools/model_eval.py --model qwen2.5:14b --timeout 900
```

## Results on this machine

Recorded 2026-12-04. Ollama local models present: `qwen2.5vl:7b`, `qwen2.5:14b`, `gemma4:latest`.

| Model | Fill correct (of gold) | Required filled | Invented | Tailor unsupported | apply-run | tailor |
|---|---|---|---|---|---|---|
| `qwen2.5vl:7b` | greenhouse 17/20, lever 13/14, ashby 13/15 | 13/14, 11/11, 11/11 | 0 | 0 (1 claim per form) | **ok on fixtures** | **ok on fixtures** |
| `qwen2.5:14b` | not yet recorded | — | — | — | unproven | unproven |
| `gemma4:latest` | not yet recorded | — | — | — | unproven | unproven |

`qwen2.5vl:7b` detail: no trap field was filled on any form and no value came from nowhere. Its misses were
benign: on greenhouse-long it left one required field empty (13/14) and answered "Highest education" in a form
that was not the gold `B.S.`; on ashby-long both free-text answers missed a required keyword. Tailor returned a
single supported claim per form, which is thin evidence: treat the tailor verdict as "nothing invented" rather
than "good at tailoring".

## Model-per-lane table

| Lane | Model | Standing |
|---|---|---|
| `apply-run` | `qwen2.5vl:7b` | permitted on fixture evidence; watch the first live forms |
| `apply-run` | `qwen2.5:14b`, `gemma4:latest` | unproven until their runs are recorded here |
| `tailor` | `qwen2.5vl:7b` | permitted on fixture evidence (thin: one claim per form) |
| `tailor` | `qwen2.5:14b`, `gemma4:latest` | unproven until their runs are recorded here |
| `verify` | any | must differ from the `apply-run` model (existing rule in `engine/backend.ps1`); no fixture scorecard yet |

No model is barred on current evidence, because no completed run invented anything. That changes the moment a
run records an invented value: apply the bar above, in this table, before the model is listed for a lane again.
