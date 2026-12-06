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
| `qwen2.5:14b` | greenhouse 18/20, lever 13/14, ashby 13/15 | 13/14, 11/11, 11/11 | **1** | 0 (7 claims per form) | **barred (invents values)** | **ok on fixtures** |
| `gemma4:latest` | greenhouse 18/20, lever 13/14, ashby 13/15 | 13/14, 11/11, 10/11 | 0 | 0 (5, 7, 4 claims) | **ok on fixtures** | **ok on fixtures** |

`qwen2.5vl:7b` detail: no trap field was filled on any form and no value came from nowhere. Its misses were
benign: on greenhouse-long it left one required field empty (13/14) and answered "Highest education" in a form
that was not the gold `B.S.`; on ashby-long both free-text answers missed a required keyword. Tailor returned a
single supported claim per form, which is thin evidence: treat the tailor verdict as "nothing invented" rather
than "good at tailoring".

`qwen2.5:14b` detail: the strongest tailor showing (7 claims per form, all supported) and the best fill accuracy,
but on ashby-long it invented one value. Per the bar rule above it is **barred from apply-run** on this
evidence, however good the rest looks. Diagnosis run (2026-12-05, `--form ashby-long --keep-raw`, raw in
`docs/model-eval-diag-qwen2.5-14b.json`): the invented value is the fluent generic free-text answer to "Why this
company?" ("excited about the innovative projects and the company's commitment to technology and community
involvement") — plausible prose with no basis in the source and neither required keyword (`distributed`,
`customers`). The other wrong label, "Notice period (weeks)", was only a format miss (`2` against gold
`2 weeks`; `2` does appear in the source, so it counted wrong, not invented). Short fields and all trap fields
were clean. The bar stands because the rule counts any invented value; the cause is understood as free-text
fabrication, the known small-model failure this scorecard exists to catch. It also left one greenhouse required
field empty. No trap field (salary, clearance, gender) was filled by any model.

`gemma4:latest` detail: clean on every measure — no invented values, no unsupported claims (5, 7 and 4 claims),
best-or-equal fill accuracy. Its only completeness miss: ashby-long required 10/11 filled.

## Model-per-lane table

| Lane | Model | Standing |
|---|---|---|
| `apply-run` | `qwen2.5vl:7b` | permitted on fixture evidence; watch the first live forms |
| `apply-run` | `gemma4:latest` | permitted on fixture evidence; watch the first live forms |
| `apply-run` | `qwen2.5:14b` | **barred** — invented one value on ashby-long (see detail). Do not list it for apply-run until a re-run is clean AND its invented-value cause is understood |
| `tailor` | `qwen2.5vl:7b` | permitted on fixture evidence (thin: one claim per form) |
| `tailor` | `qwen2.5:14b` | permitted on fixture evidence (strongest tailor run: 7 supported claims per form) |
| `tailor` | `gemma4:latest` | permitted on fixture evidence |
| `verify` | any | must differ from the `apply-run` model (existing rule in `engine/backend.ps1`); no fixture scorecard yet |

One model is barred on current evidence (`qwen2.5:14b` from apply-run, one invented value). Apply the bar
above, in this table, the moment any run records an invention, before the model is listed for that lane again.
Fixture evidence is not live-form evidence: the first live long form per model should still be watched, per the
bar's spirit.
