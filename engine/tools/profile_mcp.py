#!/usr/bin/env python3
"""profile MCP server: READ-ONLY access to the owner's profile folder, for the lanes that need it.

Reads only these fixed files under $JOBPILOT_HOME/profile (no path is ever taken from a tool argument):
  preferences.yaml   what to look for (titles, places, remote, seniority, minimum score)
  resume.md          the master resume
  answers.yaml       stored answers, including the gated ones (work authorization, sponsorship, salary, ...)

Tools: get_preferences, get_resume, list_answer_keys, get_answer(key).
There is no write tool: a lane can never change the profile through this server. A gated answer that is
missing or null is reported as NOT SET, never guessed (see engine/standing-frame.md, "Truthful applications only").
Nothing in these files is a secret; credentials live in the vault, which this server cannot reach.
"""
import os
import sys
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import mcp_stdio  # noqa: E402
import validator  # noqa: E402

MAX_BYTES = 200_000


def profile_dir():
    return Path(os.environ.get("JOBPILOT_HOME") or Path.home() / ".jobpilot") / "profile"


def _read(name):
    p = profile_dir() / name
    if not p.is_file():
        return f"NOT FOUND: {name} is not in the profile folder"
    data = p.read_bytes()[:MAX_BYTES]
    return data.decode("utf-8", errors="replace")


def _answers():
    p = profile_dir() / "answers.yaml"
    return validator.load_answers(p) if p.is_file() else {}


def _walk(node, key):
    for part in key.split("."):
        if isinstance(node, dict) and part in node:
            node = node[part]
        else:
            return None
    return node


def _keys(node, prefix=""):
    if isinstance(node, dict):
        for k, v in node.items():
            yield from _keys(v, f"{prefix}.{k}" if prefix else str(k))
    elif node is not None:
        yield prefix


def get_preferences(_args):
    return _read("preferences.yaml")


def get_resume(_args):
    return _read("resume.md")


def list_answer_keys(_args):
    keys = sorted(_keys(_answers()))
    return "\n".join(keys) if keys else "NO ANSWERS STORED"


def get_answer(args):
    key = args.get("key")
    if not isinstance(key, str) or not key or len(key) > 200:
        raise ValueError("key must be a non-empty dotted string such as contact.first")
    value = _walk(_answers(), key)
    if value is None or isinstance(value, dict):
        return f"NOT SET: {key}. Do not guess; queue this question as needs-answer."
    return str(value)


TOOLS = {
    "get_preferences": ("Read profile/preferences.yaml.", {"type": "object", "properties": {}}, get_preferences),
    "get_resume": ("Read the master resume (profile/resume.md).", {"type": "object", "properties": {}}, get_resume),
    "list_answer_keys": ("List the dotted keys that have a stored answer (keys only, no values).", {"type": "object", "properties": {}}, list_answer_keys),
    "get_answer": ("Read one stored answer by dotted key, for example contact.first or work_authorization.us. Returns NOT SET when there is none.",
                   {"type": "object", "properties": {"key": {"type": "string"}}, "required": ["key"]}, get_answer),
}

if __name__ == "__main__":
    mcp_stdio.serve("jobpilot-profile", "1.0.0", TOOLS,
                    "Read-only profile. A NOT SET answer means stop that application as needs-answer; never guess.")
