#!/usr/bin/env python3
"""The door's submitter hook, with AIHawk as the engine that fills and sends the form (issue #22).

AIHawk (the required apply engine, pinned to a commit) opens the page, fills the form and presses send. This file is the thin layer
between the door and AIHawk's `Session`, which is AIHawk's core with no terminal screen in it. It adds nothing AIHawk already does.

Calling convention, the same as engine/submitter/greenhouse_submitter.py (the door runs the line in state/submitter.txt):
    <command> -- <job id> <form hash>        live: one attempt, exit 0 only for a send AIHawk confirmed, anything else needs-human
    <command> --dry-run -- <job id> [hash]   a person's command: AIHawk fills the form and sends nothing (AIHAWK_DRY_RUN is set)

The command must run where `aihawk` can be imported: the python of the pinned environment that install.ps1 builds. Do not put `uv run` in
submitter.txt: the door gives a submitter one attempt, and uv sometimes failed to start on Windows before this file ran.

Checks before AIHawk is called (any one refuses, nothing is sent): the apply kill switches, AIHAWK_DRY_RUN not set for a live call, the
job is in the ledger, its URL is an allowed ATS https page (greenhouse_submitter.allowed_url; a Greenhouse posting linked from the company's
own careers page becomes that board's Greenhouse embed form, which is where the form actually lives), and (live) the ledger says the door started
this submit (greenhouse_submitter.ready_for_the_click) and the hash passed in is the one the ledger validated for this job. One call to
AIHawk per attempt, never retried; a receipt is written every time the ids are usable. Exceptions are recorded by type only: their text
can carry page or form content.

Env: JOBPILOT_HOME (default ~/.jobpilot), AIHAWK_HOME (default ~/.aihawk, where AIHawk keeps its settings, CV, answers and browser profile).
Optional: AIHAWK_MODEL_BASE_URL, an http loopback address of an OpenAI-compatible server (for example Ollama, http://127.0.0.1:11434/v1). AIHawk
then talks to that server instead of its paid gateway, and needs no key; set `model:` in AIHAWK_HOME/aihawk.yaml to a model that server has.
The bridge checks only that the address is on this machine: a loopback server may itself forward the prompt off-machine (opencode_shim.py runs
free OpenCode models in the cloud), and that server's own terms are the owner's to accept before a real CV is used. Unproven: how well a
free model drives a form.
Not proven: any live send. What the model puts in the form is AIHawk's own work, not the form the validator checked (see issue #22).
"""
import argparse
import contextlib
import os
import re
import shutil
import sys
from pathlib import Path
from urllib.parse import urlsplit

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent / "tools"))
sys.path.insert(0, str(HERE.parent / "submitter"))
import ledger  # noqa: E402
import greenhouse_submitter as gh  # noqa: E402

SUBMITTER_NAME = "aihawk/1.0"
MODEL_URL_ENV = "AIHAWK_MODEL_BASE_URL"
LOCAL_HOSTS = ("127.0.0.1", "localhost", "::1")
DRY_RUN_ENV = "AIHAWK_DRY_RUN"
MAX_SUMMARY = 2000
# The same three routes serve a Claude Code user and an OpenCode user: the bridge is model-agnostic, only the shim needs the opencode CLI.
NO_MODEL_ROUTE = ("no model route: set ORCAROUTER_API_KEY (or its key file), or point " + MODEL_URL_ENV +
                  " at a loopback OpenAI-compatible server (a local model, or opencode_shim.py when the opencode CLI is installed)")
Refused = gh.Refused


def aihawk_job(row):
    """The ledger row as the fields of AIHawk's Job. Its id is the address AIHawk opens, which for a Greenhouse posting linked from
    the company's own site is the Greenhouse embed form (greenhouse_submitter.form_url). The ledger holds no posting text."""
    url = gh.form_url(row["id"] if "id" in row.keys() else "", row["url"] or "")
    if not gh.allowed_url(url):   # the same ATS hosts as the shipped submitter; the door's gates.json narrows further, never widens
        raise Refused("the job's URL is not an allowed ATS https page")
    return {"id": url, "company": row["company"] or "", "title": row["title"] or "", "location": row["location"] or "",
            "url": url, "apply_url": url, "description": ""}


def local_model_base(env=None):
    """The validated AIHAWK_MODEL_BASE_URL, or None when unset. http on a loopback host only, no userinfo: personal data goes to the model."""
    base = ((os.environ if env is None else env).get(MODEL_URL_ENV) or "").strip()
    if not base:
        return None
    try:
        u = urlsplit(base)
        u.port  # raises ValueError for a bad port
    except ValueError:
        raise Refused(f"{MODEL_URL_ENV} is not a valid address")
    if u.scheme != "http" or (u.hostname or "") not in LOCAL_HOSTS or u.username or u.password:
        raise Refused(f"{MODEL_URL_ENV} must be an http address on this machine (127.0.0.1 or localhost)")
    return base


def missing_for_aihawk(workspace):
    """(reason, words) for the first thing AIHawk needs that is not in its home, else None. `aihawk <resume>` run once by hand makes all of it."""
    w = Path(workspace)
    if not (w / "cv.md").is_file():
        return "no-resume", "AIHawk has no CV yet: run `aihawk <resume>` once by hand"
    if not list((w / "data" / "cvs").glob("original-cv.*")):   # the file it uploads to every form (#24)
        return "no-cv-file", "AIHawk keeps no CV file to upload (data/cvs/original-cv.*): run `aihawk <resume>` once by hand"
    return None


ENTRY_CALL = re.compile(r"\] -> browser_(?:type|select_option|upload_files)\b")


def fields_entered(trace):
    """How many data-entry tool calls succeeded in the last run of AIHawk's trace.log (data/trace.log, written by every dry run).
    AIHawk's dry run trusts the model's finish_form "ready" and never re-reads the page, so this is the only sign that a form was filled."""
    lines, n = trace.splitlines(), 0
    starts = [i for i, line in enumerate(lines) if "] == " in line and "] == finish_form" not in line]   # a run header; one block per run
    lines = lines[starts[-1]:] if starts else lines   # the last block is this run's
    for i, line in enumerate(lines):
        if ENTRY_CALL.search(line) and i + 1 < len(lines) and "] <- " in lines[i + 1] and "] <- ERROR" not in lines[i + 1]:
            n += 1
    return n


def result_of(out, dry_run):
    """(exit code, receipt status, reason) from an AIHawk outcome. Exit 0 only for a confirmed send, or a dry run that filled the form and sent nothing."""
    status, reason = str(out.get("status", "")), str(out.get("reason", ""))
    if dry_run:
        if status == "blocked" and reason == "dry_run":
            return 0, "dry-run", ""
        if status == "submitted":
            return 1, "ambiguous", "a dry run reported a send"
        return 1, "refused", reason or status
    if status == "submitted":
        return 0, "submitted", ""
    if status in ("blocked", "refused"):   # nothing was sent; a "dry_run" reason on a live call means the variable leaked in: also nothing sent
        return 1, "refused", reason or status
    return 1, "ambiguous", reason or status   # unconfirmed, failed, or a status this file does not know: the send may have happened


@contextlib.contextmanager
def _dry_run_env(on):
    before = os.environ.get(DRY_RUN_ENV)
    if on:
        os.environ[DRY_RUN_ENV] = "1"
    try:
        yield
    finally:
        if on:
            if before is None:
                os.environ.pop(DRY_RUN_ENV, None)
            else:
                os.environ[DRY_RUN_ENV] = before


PLUGINS_DIR = HERE / "plugins"


def install_plugins(workspace):
    """Put Job Pilot's own site notes where AIHawk looks for a person's plugins: a file in <workspace>/plugins replaces the bundled plugin
    of the same name (AIHawk docs/plugins.md). Copied on every run, so the text in this repo is the text in force. The greenhouse note adds
    how to choose from the form's React-select lists, which two dry runs on 2026-12-06 could not do (facts 8.24)."""
    dest = Path(workspace) / "plugins"
    dest.mkdir(parents=True, exist_ok=True)
    for f in sorted(PLUGINS_DIR.glob("*.md")):
        shutil.copyfile(f, dest / f.name)


def run_aihawk(job, dry_run):
    """Hand one job to AIHawk's Session and return its outcome as plain fields. Imports AIHawk here, so everything above runs without it."""
    import asyncio

    from aihawk.config import ConfigError, default_home
    from aihawk.database import Job
    from aihawk.session import Session

    from openai import AsyncOpenAI

    workspace = Path(os.environ.get("AIHAWK_HOME") or default_home())
    local = local_model_base()   # raises Refused for anything off this machine, before AIHawk or the CV are touched
    install_plugins(workspace)
    try:
        session = Session(workspace)
    except ConfigError as e:
        return {"status": "refused", "reason": "config", "summary": str(e)[:300]}
    try:
        if local:   # AIHawk builds its client lazily from a constant gateway URL; the pinned version keeps it in _client
            session._client = AsyncOpenAI(base_url=local, api_key="local", max_retries=1, timeout=600)
        elif session.needs_key():
            return {"status": "refused", "reason": "no-gateway-key", "summary": NO_MODEL_ROUTE}
        missing = missing_for_aihawk(workspace)
        if missing:
            return {"status": "refused", "reason": missing[0], "summary": missing[1]}
        session.store.add(Job(**job))
        outcome = asyncio.run(session.apply(session.store.get(job["id"]), lambda line: None))
    finally:
        session.close()
    if dry_run and outcome.status == "blocked" and outcome.reason == "dry_run":   # AIHawk's own dry-run verdict; check it against the trace
        trace = workspace / "data" / "trace.log"
        if not trace.is_file() or not fields_entered(trace.read_text(encoding="utf-8", errors="replace")):
            return {"status": "failed", "reason": "nothing-entered", "summary": "the model reported the form ready but no field was entered (see data/trace.log)",
                    "final_url": outcome.proof.url}
    return {"status": outcome.status, "reason": outcome.reason, "summary": outcome.summary, "final_url": outcome.proof.url}


def attempt(home, job_id, form_hash, dry_run=False, runner=None, conn=None):
    """One attempt. Returns (exit code, receipt). A receipt is written whenever the ids are usable; (2, None) for a usage error."""
    if not gh.JOB_ID_RE.fullmatch(job_id or "") or (form_hash or not dry_run) and not gh.FORM_HASH_RE.fullmatch(form_hash or ""):
        return 2, None
    folder = gh.receipt_dir(home, job_id)
    job, summary, final_url = {}, "", ""
    code, status, reason = 1, "ambiguous", ""
    try:
        state = Path(home) / "state"
        if (state / "apply-off.txt").exists() or (state / "engine-off.txt").exists():
            raise Refused("the apply kill switch is on")
        if not dry_run and os.environ.get(DRY_RUN_ENV, "").strip():
            raise Refused(f"{DRY_RUN_ENV} is set: a live send was asked for")
        row = conn.execute("SELECT * FROM jobs WHERE id=?", (job_id,)).fetchone() if conn is not None else None
        if row is None:
            raise Refused("the job is not in the ledger (or the ledger could not be read)")
        if dry_run:
            if row["status"] in ledger.DONE_STATUSES:
                raise Refused(f"the job is {row['status']}")
        elif not gh.ready_for_the_click(conn, row):
            raise Refused(f"the job is {row['status']}, not ready to submit")
        else:   # the caller is trusted to be the door, not to be right: the hash must be the one the ledger validated for this job
            app = ledger.current_application(conn, job_id)
            if (row["form_hash"] or "") != form_hash or not app or (app["validator_hash"] or "") != form_hash:
                raise Refused("the form hash is not the one the ledger validated for this job")
        job = aihawk_job(row)
        with _dry_run_env(dry_run):
            out = (runner or run_aihawk)(job, dry_run)
        code, status, reason = result_of(out, dry_run)
        summary, final_url = str(out.get("summary", ""))[:MAX_SUMMARY], str(out.get("final_url", ""))
    except Refused as e:
        code, status, reason = 1, "refused", str(e)
    except Exception as e:  # noqa: BLE001 - one attempt, never retried; the exception text is not kept
        code, status, reason = 1, "ambiguous", type(e).__name__
    receipt = gh.write_receipt(folder, job_id, form_hash or "", job, status, reason, {"text": summary, "href": final_url}, False,
                               note="dry run: nothing was sent" if dry_run else "", submitter=SUBMITTER_NAME)
    gh.append_log(home, f"{job_id}|{(form_hash or '-')[:8]}|{status}|{reason[:80]}")
    return code, receipt


def main(argv=None, runner=None, home=None):
    p = argparse.ArgumentParser(prog="aihawk_submitter.py")
    p.add_argument("--dry-run", action="store_true", help="fill the form with AIHawk and send nothing (a person's command, not the door's)")
    p.add_argument("job_id")
    p.add_argument("form_hash", nargs="?", default="")
    try:
        a = p.parse_args(list(sys.argv[1:] if argv is None else argv))
    except SystemExit as e:
        return 2 if e.code else 0
    home = Path(home) if home else gh.home_dir()
    try:
        conn = ledger.connect(home)
    except Exception:  # noqa: BLE001 - attempt() refuses without a ledger
        conn = None
    try:
        code, receipt = attempt(home, a.job_id, a.form_hash, dry_run=a.dry_run, runner=runner, conn=conn)
    finally:
        if conn is not None:
            conn.close()
    if receipt:
        print(f"{receipt['status'].upper()} {a.job_id}: {receipt.get('reason') or ('sent' if receipt['status'] == 'submitted' else 'ok')}")
    return code


if __name__ == "__main__":
    sys.exit(main())
