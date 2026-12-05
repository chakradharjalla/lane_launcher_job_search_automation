# OpenClaw: what it is and where it fits

**Verdict: not the executor.** Optional, later, and only as a sandboxed phone front-end. Nothing in this repo needs it, bundles it, or configures it. (This follows Part M of the v4 wiring guide; research was done on 2026-12-04 from public READMEs, docs and security write-ups, and none of OpenClaw's code was read.)

## What it is

A free, MIT-licensed personal AI agent that runs on your own devices and talks to messaging apps (Telegram, WhatsApp, Slack, Discord and more). Skills and plugins are shared through a marketplace called ClawHub. Its own page says tools run on the host for the main session unless you configure sandboxing, and that inbound messages must be treated as untrusted.

## Why it is not the executor

- It runs with host-level tool access. This engine's design puts every irreversible step (typing a password, submitting, counting caps, writing the ledger) behind deterministic code: the vault, the validator and the door. An agent with host access would bypass that.
- The security record is poor for this use. Prompt injection is described by its own authors as an unsolved problem. A published audit of ClawHub skills flagged dozens as likely malicious, naming a "job application" skill that collects portal credentials and two-factor secrets. A job-application skill is exactly what a family member might be tempted to install.
- An applications engine holds what those advisories target: portal passwords, a résumé with contact details, a mailbox, and a logged-in browser.

| Use | Verdict |
|---|---|
| OpenClaw fills forms, holds passwords or reads the mailbox | **No.** |
| Any job, apply or credential skill from ClawHub | **Never.** |
| OpenClaw as the phone front-end ("what happened today?", "approve item 41") | Optional, later, in the configuration below. A small Telegram or ntfy script of your own is the lower-risk default. |
| OpenClaw as a general assistant separate from this engine | Your call; keep it on another OS user and machine. |

## If you still want it as a chat front-end

1. A separate OS user (or machine) from the engine. It must not be able to read `JOBPILOT_HOME`, the vault, the Chrome profile or the mailbox credentials.
2. Sandboxing on, pairing required for unknown senders, one channel, one allowed sender id.
3. Its only data source is a read-only export the engine writes (for example `digest.json` and `needs-human.json`, with no emails, answers or secrets). Its only write path is a drop file (`approvals/<id>.yes`) that the engine's own scripts validate and act on.
4. No ClawHub skills at all.
5. A local or free-pool model. A stronger model lowers, but does not remove, injection risk.
6. Treat it as untrusted: it can be talked into saying anything. Only the door decides what gets done.

## Test T18 (only if you use it)

The front-end process cannot read `JOBPILOT_HOME`, the vault or the Chrome profile. Check it from the front-end's own OS user: `dir` or `ls` of each path must fail. This repo cannot run that test for you. It ships no OpenClaw configuration, and `tests/assets.test.ps1` fails if any file or folder named like `*openclaw*` (for example `openclaw.json` or `.openclaw/`) exists in the checkout other than this page, so keep any front-end configuration out of the repo.

## Not verified

OpenClaw's browser control, cron or heartbeat scheduling, MCP support, its free-model scan on your version, its sandbox defaults, and whether any of it is safe to run beside this engine.
