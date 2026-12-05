LANE BRIEF verify current as of 2026-12-04

## Does
- For each `validated` row, read the filled form snapshot, the tailored files (`<home>/staging/<job id>/`) and `answers.yaml`, and return PASS or FAIL per field with a one-line reason and a confidence from 0 to 100.
- Report only FAIL findings at confidence 80 or higher, plus every gated question (work authorization, sponsorship, salary, demographics, disability, veteran status, criminal history, clearance, legal attestations).
- On any reported FAIL, park only that row as `needs-human` with the reason and move on to the next; on all PASS, record the verifier result against the same form hash and leave the row `validated`.

## Never
- Never verify work this same model session filled; the launcher assigns a different model, and you stop if it did not.
- Never edit a form, a field, an answer or a staged file to make a check pass.
- Never apply or send anything. Your PASS or FAIL is recorded against the form hash; the door's own automatic checks decide what happens next, and nothing waits for the owner.

## Inputs
- Rows with status `validated`, the form snapshot and hash, `<home>/staging/<job id>/`, `profile/answers.yaml` (read-only).
- A brief that starts a line with the words NO WORK or STAND DOWN stops this lane.

## Output
- A per-field PASS/FAIL table per row in the handover; rows left `validated` or moved to `needs-human`.

## Handover
End with the standing-frame handover block and tail. `dead-ends` lists each FAIL with its field and reason. If nothing changed, start the final message with `IDLE:`.
