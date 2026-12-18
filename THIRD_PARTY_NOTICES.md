# Third-party notices

This repo is MIT licensed (see `LICENSE`). This file records what it uses from other projects and under which licence, so a reader can check each one on the project's own repository (not on a summary). Licences below are **as reported by the sources named in `docs/WIRING-GUIDE.md` and were not re-read on each repository**: check before you copy or redistribute anything.

## Code and text copied into this repo

None from a third-party project. The engine's launcher, fence, door and tools are this maintainer's own work, derived from the maintainer's private lane launcher (see `SOURCES.md`). If you copy text or data from a project below into this repo, add its copyright notice here in the same change.

## Ideas credited (nothing copied)

| Project | Licence (as reported) | What the idea was | Rule |
|---|---|---|---|
| career-ops | MIT | Evaluation across several dimensions, a 1 to 5 score with a floor, a posting-legitimacy check, interview-prep and debrief files, analytics | Ideas and prompt structure only. If you copy its text or its company list, keep its MIT notice here and read its licence file first. |
| ApplyPilot | AGPL-3.0 | Parking stuck jobs during an overnight run and handling them later in a small local review page | **Ideas only. Copy no code.** AGPL would require releasing modified deployed source under the same licence, which conflicts with this repo's licence. |
| AIHawk | see `docs/AIHAWK-FACTS.md` | Fallback filler in the tandem apply engine (#28, 2026-12-17; the required engine from 2026-12-05 until then) | Installed pinned to a commit, not bundled and not vendored. It has no headless command line, but its `Session` has no screen in it; it has hard-coded gateway settings and non-optional telemetry. Exception: `engine/aihawk_bridge/plugins/greenhouse.md` is AIHawk's bundled Greenhouse plugin text (MIT, same licence) plus Job Pilot's added steps for the form's lists; the bridge copies it into AIHawk's own plugin folder, where AIHawk lets a person's file replace the bundled one. |
| JobTrackerPro and similar trackers | mixed | Turning job-related email into pipeline states | Idea only. |
| JobSync, OpenApply | MIT | References for tracker layouts | References only. |

## Tools this repo calls but does not bundle

| Tool | How it is used | Note |
|---|---|---|
| OpenCode | Backend for the free model pool (`engine/opencode/`) | Install it yourself. The config the adapter generates is checked against v2.4.4 only (`docs/FACTS.md`). |
| Greenhouse, Lever and Ashby public job-board APIs | Read by `engine/tools/ats_discover.py`, keyless, once per board, paced | Not bundled. Each board's own terms apply; the engine stops on a 429 or 403. |
| Playwright MCP (`@playwright/mcp`) | Browser plane, started with `npx` at a pinned version (0.0.86 when this was written) | Pinned in the generated MCP config (`engine/lib/mcp-config.lib.ps1` and the OpenCode adapter; **in motion**). Not vendored. |
| Ollama | Local models for lanes that carry personal data | Install it yourself. |
| PyYAML | **Optional.** Used to read `answers.yaml` when installed (`engine/tools/requirements.txt`, pinned). Without it the engine's own `engine/tools/miniyaml.py` reads the plain YAML subset the templates use. `tests/assets.test.ps1` needs it to parse the YAML assets, and CI installs it for that. | The engine itself has no required Python dependency. |
| Optional: Resume-Matcher (Apache-2.0), python-jobspy (MIT as listed on a package index), OpenClaw (MIT) | Not used by default | If you adopt one, call it as a separate tool and keep its notice. See `docs/OPENCLAW.md` for why OpenClaw is not the executor. |

## Not verified

- The licence text of every project above, read on its own repository.
- Whether the data of any third-party company list (for seeding `discover.json`) may be reused under its licence.
