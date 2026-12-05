# templates/

Starter files for your private profile. Nothing here is real: the name is Ann Example, the address is `ann@example.com`, the phone is `+1 555 0100`.

You do not copy these by hand. `pwsh -NoProfile -File setup.ps1` (or `pwsh -NoProfile -File engine/init-home.ps1`) copies each one **once**, to the name the engine reads, and never overwrites a file that already exists. Your copies live in your home folder (`~/.jobpilot`, or the folder in `$JOBPILOT_HOME`), outside the repo, so they cannot be committed by accident.

| Template | Copied to | What it is |
|---|---|---|
| `profile/answers.example.yaml` | `<home>/profile/answers.yaml` | Your contact details and your stored answers. Every sensitive answer (work authorization, sponsorship, salary, demographics, disability, veteran status, criminal history, clearance, legal, relocation) starts as `null`. A `null` means the engine will **ask you** instead of guessing, and the application waits as `needs-answer`. |
| `profile/preferences.example.yaml` | `<home>/profile/preferences.yaml` | What to look for: titles, locations, remote, seniority, the minimum fit score (4.0) and exclusions. |
| `profile/resume.example.md` | `<home>/profile/resume.md` | Your master resume, one fact per line. The tailor lane quotes exact lines as the source of every claim, and refuses a number, year or name that is not in this file. |
| `../engine/discover.example.json` | `<home>/discover.json` | The job boards to read (Greenhouse, Lever, Ashby) and your contact for the User-Agent. Replace the example contact: a live run refuses it. |
| `../engine/lane-backend.example.txt` | `<home>/state/lane-backend.txt` | Which backend the lanes use (free pool by default). |
| `../engine/opencode/models.example.txt` | `engine/opencode/models.txt` | The OpenCode free-model pool. Its ids are placeholders, so setup copies it with every model line commented out and nothing runs on a placeholder: put a real id from `opencode models` or `ollama list` on a line and remove its `#`. Git-ignored. |
| `../engine/opencode/models.terms.example.md` | `engine/opencode/models.terms.md` | Your written record of each cloud provider's data terms. Documentation only: lanes that carry personal data run on a local model whatever this file says. Git-ignored. |

## Editing the YAML files

The engine reads the YAML files with a small built-in reader (no `pip install`), so keep to plain YAML:

- Indent with spaces, never tabs. One `key: value` per line. Lists are `- item` lines or `[a, b, c]`.
- Write `true` or `false`. The words `yes`, `no`, `on` and `off` are kept as plain text, not as booleans.
- Put quotes around phone numbers, zip codes and version numbers (`"+1 555 0100"`, `"02134"`), so they stay exactly as typed.
- Not supported: anchors (`&`), tags (`!`), `---` lines, `{braces}`, multi-line text blocks (`|`, `>`), duplicate keys. A bad line is reported as `answers.yaml line N: ...`.
- Leave a sensitive answer `null` unless you are sure of it. A wrong stored answer is submitted; a `null` only costs you one question.

If PyYAML happens to be installed, the engine uses it instead. Both readers give the same result for these files.

## After you edit

Run `pwsh -NoProfile -File setup.ps1 -Check` to see what is still the example text. It changes nothing.
