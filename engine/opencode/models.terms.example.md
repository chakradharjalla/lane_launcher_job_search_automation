# Model data terms record (TEMPLATE, a note for yourself)

Copy this file to `models.terms.md` (it is git-ignored) if you want a written record of what each CLOUD provider's terms say.

**This file is documentation only.** It no longer opens anything: a lane that carries personal data (`apply-run`, `tailor`, `verify`, `followup`, `interview-prep`, `review`, plus any lane you add with `pii_lanes=`) runs on a LOCAL model only, and no row here, marked `OK` or not, lets a cloud model (a free OpenCode or OpenRouter id, or an Ollama `:cloud` id) serve it. `backend.ps1 status` still prints what this file says next to each cloud model so your own record is visible.

Why keep it anyway: free providers may retain prompts or train on them. `discover` and `score` carry no personal data and use the cloud classes, and you may want to know what each provider says before you add one to `models.txt`. Local models need no row (nothing leaves the machine). Lanes on the Claude backend (`backend=max`) do not use this file.

Columns, in this order (the reader takes the first cell as the model id and the last cell as the verdict):

`| model id | provider | link to the terms you read | date read | retention and training answer | verdict |`

## Models

| Model id | Provider | Terms link | Date read | Retention and training answer | Verdict |
|---|---|---|---|---|---|
| opencode/example-model-free | example provider (the company that serves the model, not only the gateway) | https://example.com/terms | YYYY-MM-DD | how long prompts are kept, and whether they may be used for training | NOT OK |

Write `OK` only when you read the terms and they say prompts are not used for training and the retention is acceptable to you. Even then the personal-data lanes stay local.
