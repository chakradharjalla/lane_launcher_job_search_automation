#!/usr/bin/env python3
"""A loopback OpenAI-style endpoint whose answers come from free OpenCode models run in the terminal, rotated on failure (issue #22).

Why: AIHawk talks to an OpenAI-compatible API (AIHAWK_MODEL_BASE_URL, see aihawk_submitter.py), and the owner's free models are reached
through the `opencode run` terminal command, one agent session per call. This file is the translation between the two. It adds nothing
AIHawk or OpenCode already does: it renders AIHawk's messages and tool schemas as one text prompt, runs `opencode run` with every tool
denied and no MCP server, and turns a JSON reply back into an OpenAI tool call.

Rotation (the launcher's idea, kept small): the pool is tried from the model that last worked; a failure puts that model in the
cooldown of its kind (a free limit 30 min, an auth or unknown-model error 6 h, anything else 1 h; in memory, so a restart forgets them)
and the next one is tried. Every model failing is HTTP 503 with each reason.

Free only: an id is kept only if it is `opencode/<name>-free`, `opencode-go/<name>-free` or `opencode/big-pickle`, and OpenCode's price
catalog does not price it above zero. Nothing else is ever run.

Not proven: the quality of any free model as a form filler; screenshots are not passed (the model is told a picture was taken, and works
from AIHawk's text readings); each model call costs a full `opencode run` start, a few seconds; free models' data terms were not read, so
use a throwaway profile, not a real CV and real answers, with this.

Usage: python opencode_shim.py --pool-file <file of ids, one per line> [--port 8799] [--catalog <models.json>] [--call-timeout 300]
--call-timeout is the seconds one model gets before the shim moves to the next. AIHawk's browser page was lost after model pauses of 130 s
and more (facts 8.15), so a shorter wait may keep it open; not measured.
Then: AIHAWK_MODEL_BASE_URL=http://127.0.0.1:8799/v1 (the model name AIHawk asks for is ignored).
"""
import argparse
import functools
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import threading
import time
import uuid
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

COOLDOWN = {"limit": 1800, "auth": 21600, "other": 3600}
FREE_NAME = re.compile(r"opencode(-go)?/[a-z0-9][a-z0-9.\-]*-free|opencode/big-pickle")
# Replaces the owner's global OpenCode config for this run: no MCP server, no tool a model could use, no paid provider.
LOCKED_CONFIG = {"mcp": {}, "mcpServers": {}, "tools": {"execute": "deny"},
                 "providers": {"anthropic": {"disabled": True}, "openai": {"disabled": True}, "deepseek": {"disabled": True}},
                 "permission": {"edit": "deny", "webfetch": "deny", "websearch": "deny", "task": "deny", "external_directory": "deny",
                                "bash": {"*": "deny"}, "execute": "deny"}, "agent": {}}


class NoModel(Exception):
    """Every model in the pool failed or is cooling."""


def load_catalog(path):
    """OpenCode's price catalog: {} when the file is absent, None when it exists but cannot be read (then nothing is kept)."""
    p = Path(path)
    if not p.is_file():
        return {}
    try:
        return json.loads(p.read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return None


def free_pool(ids, catalog):
    """(kept ids in order, [(rejected id, why)]). A free name the catalog does not list is kept: the owner's list vouches for it."""
    kept, rejected = [], []
    for i in dict.fromkeys(ids):
        if not FREE_NAME.fullmatch(i):
            rejected.append((i, "not a free model name"))
            continue
        if catalog is None:
            rejected.append((i, "the price catalog cannot be read"))
            continue
        provider, _, name = i.partition("/")
        cost = (((catalog.get(provider) or {}).get("models") or {}).get(name) or {}).get("cost") or {}
        try:
            priced = float(cost.get("input") or 0) > 0 or float(cost.get("output") or 0) > 0
        except (TypeError, ValueError):
            priced = True
        (rejected.append((i, "the catalog prices it above zero")) if priced else kept.append(i))
    return kept, rejected


def _text(content):
    if isinstance(content, str):
        return content
    parts = []
    for p in content or []:
        if p.get("type") == "text":
            parts.append(str(p.get("text", "")))
        elif p.get("type") == "image_url":
            parts.append("[a picture of the page was taken here; you cannot see it, use the text readings]")
    return "\n".join(parts)


def render_prompt(messages, tools, schema):
    """One text prompt from an OpenAI request: the history, the tools the model may call, how to call one."""
    out = ["You are the model behind an OpenAI-style chat API. Continue the conversation below as the assistant, with one reply."]
    for m in messages:
        role, body = m.get("role"), _text(m.get("content"))
        if role == "assistant" and m.get("tool_calls"):
            calls = "; ".join(f'{c["function"]["name"]}({c["function"].get("arguments", "")})' for c in m["tool_calls"])
            out.append(f"[assistant called: {calls}]" + (f"\n{body}" if body else ""))
        elif role == "tool":
            out.append(f'[tool result for {m.get("tool_call_id", "")}]\n{body}')
        else:
            out.append(f"[{role}]\n{body}")
    if tools:
        listing = [{"name": t["function"]["name"], "description": t["function"].get("description", ""), "parameters": t["function"].get("parameters", {})} for t in tools]
        out.append("TOOLS you may call:\n" + json.dumps(listing, separators=(",", ":")))
        out.append('To call a tool, reply with ONLY one JSON object, {"tool": "<name>", "arguments": {...}}, and nothing else. One tool per reply. '
                   "If no tool is needed, reply in plain text.")
    if schema:
        out.append("Reply with ONLY a JSON document that matches this JSON schema: " + json.dumps(schema, separators=(",", ":")))
    return "\n\n".join(out)


def _json_objects(text):
    dec, i = json.JSONDecoder(), text.find("{")
    while i != -1:
        try:
            obj, end = dec.raw_decode(text, i)
        except ValueError:
            i = text.find("{", i + 1)
            continue
        yield obj
        i = text.find("{", end)


def parse_reply(text, tools):
    """(content, tool_calls): a JSON object naming one of the offered tools becomes a tool call; anything else stays text."""
    names = {t["function"]["name"] for t in tools or []}
    for obj in _json_objects(text):
        if isinstance(obj, dict) and obj.get("tool") in names and isinstance(obj.get("arguments", {}), dict):
            call = {"id": "call_" + uuid.uuid4().hex[:12], "type": "function", "function": {"name": obj["tool"], "arguments": json.dumps(obj.get("arguments") or {})}}
            return None, [call]
    return text, []


def cooldown_kind(err):
    e = (err or "").lower()
    if "limit" in e or "rate" in e or "quota" in e or "429" in e:
        return "limit"
    if "auth" in e or "login" in e or "key" in e or "not-found" in e or "notfound" in e or "not_found" in e:
        return "auth"
    return "other"


class Rotation:
    """Tries the pool from the model that last worked. `run(model, prompt)` returns (text, error type)."""
    def __init__(self, pool, run, now=time.monotonic, log=lambda line: None):
        self.pool, self.run, self.now, self.log = list(pool), run, now, log
        self.until, self.start = {}, 0

    def answer(self, prompt):
        why = []
        for k in range(len(self.pool)):
            i = (self.start + k) % len(self.pool)
            model = self.pool[i]
            if self.until.get(model, 0) > self.now():
                why.append(f"{model}: cooling")
                continue
            began = self.now()
            text, err = self.run(model, prompt)
            err = err or ("" if (text or "").strip() else "empty-reply")
            self.log(f"{model} {self.now() - began:.0f}s prompt={len(prompt)} chars -> {err or 'reply ' + str(len(text)) + ' chars'}")
            if err:
                self.until[model] = self.now() + COOLDOWN[cooldown_kind(err)]
                why.append(f"{model}: {err}")
                continue
            self.start = i
            return text, model
        raise NoModel("; ".join(why) or "the pool is empty")


def opencode_run(model, prompt, timeout=300):
    """One `opencode run` in the terminal, locked down as in the launcher. Returns (text, error type)."""
    exe = shutil.which("opencode")
    if not exe:
        return None, "opencode-missing"
    with tempfile.TemporaryDirectory(prefix="aihawk-shim-") as d:
        attached = Path(d) / "prompt.txt"   # a page reading is far past the command line limit: the prompt travels as a file
        attached.write_text(prompt, encoding="utf-8")
        env = dict(os.environ, OPENCODE_CONFIG_CONTENT=json.dumps(LOCKED_CONFIG), OPENCODE_DISABLE_CLAUDE_CODE="1")
        argv = [exe, "run", "--format", "json", "--model", model, "--title", "aihawk-shim", "--standalone", "--auto", "--file", str(attached),
                "Follow the attached file: reply exactly as it says, nothing else."]
        try:
            r = subprocess.run(argv, env=env, cwd=d, capture_output=True, text=True, encoding="utf-8", errors="replace", timeout=timeout, stdin=subprocess.DEVNULL)
        except subprocess.TimeoutExpired:
            return None, "timeout"
    text, err = "", ""
    for line in r.stdout.splitlines():
        try:
            e = json.loads(line)
        except ValueError:
            continue
        if e.get("type") == "text":
            text += str((e.get("part") or {}).get("text", ""))
        elif e.get("type") == "error":
            err = str((e.get("error") or {}).get("type") or (e.get("error") or {}).get("name") or "error")
    return (None, err) if err else (None, f"exit-{r.returncode}") if r.returncode else (text, "")


def make_server(rotation, port=8799):
    lock = threading.Lock()   # one model call at a time: AIHawk's loop is sequential, and free limits are per allowance

    class Handler(BaseHTTPRequestHandler):
        def log_message(self, *args):
            pass

        def _send(self, code, obj):
            body = json.dumps(obj).encode()
            self.send_response(code)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def do_GET(self):
            if self.path.split("?")[0].rstrip("/").endswith("/models"):
                self._send(200, {"object": "list", "data": []})
            else:
                self._send(404, {"error": {"message": "not found"}})

        def do_POST(self):
            if not self.path.split("?")[0].rstrip("/").endswith("/chat/completions"):
                return self._send(404, {"error": {"message": "not found"}})
            try:
                body = json.loads(self.rfile.read(int(self.headers.get("Content-Length") or 0)) or b"{}")
            except ValueError:
                return self._send(400, {"error": {"message": "the request is not JSON"}})
            tools = body.get("tools") or []
            schema = ((body.get("response_format") or {}).get("json_schema") or {}).get("schema")
            try:
                with lock:
                    text, model = rotation.answer(render_prompt(body.get("messages") or [], tools, schema))
            except NoModel as e:
                return self._send(503, {"error": {"message": str(e)[:500], "type": "no_model"}})
            content, calls = parse_reply(text, tools)
            if schema and not calls:
                content = next((json.dumps(o) for o in _json_objects(text)), text)
            message = {"role": "assistant", "content": content}
            if calls:
                message["tool_calls"] = calls
            self._send(200, {"id": "chatcmpl-" + uuid.uuid4().hex[:16], "object": "chat.completion", "created": int(time.time()), "model": model,
                             "choices": [{"index": 0, "message": message, "finish_reason": "tool_calls" if calls else "stop"}]})

    return ThreadingHTTPServer(("127.0.0.1", port), Handler)   # loopback only: nothing off this machine can reach it


def main(argv=None):
    p = argparse.ArgumentParser(prog="opencode_shim.py")
    p.add_argument("--pool-file", required=True, help="model ids, one per line; # starts a comment")
    p.add_argument("--port", type=int, default=8799)
    p.add_argument("--catalog", default=str(Path.home() / ".cache" / "opencode" / "models.json"))
    p.add_argument("--call-timeout", type=int, default=300, help="seconds one model gets before the next is tried (default 300)")
    a = p.parse_args(argv)
    if a.call_timeout < 10:
        p.error("--call-timeout must be at least 10 seconds")
    ids = [l.strip() for l in Path(a.pool_file).read_text(encoding="utf-8").splitlines() if l.strip() and not l.strip().startswith("#")]
    kept, rejected = free_pool(ids, load_catalog(a.catalog))
    for i, why in rejected:
        print(f"skipped {i}: {why}", file=sys.stderr)
    if not kept:
        print("no free model left in the pool", file=sys.stderr)
        return 2
    server = make_server(Rotation(kept, functools.partial(opencode_run, timeout=a.call_timeout), log=lambda line: print(time.strftime("%H:%M:%S"), line, file=sys.stderr, flush=True)), a.port)   # model, seconds, size: never the content
    print(f"listening on http://127.0.0.1:{server.server_address[1]}/v1 with {len(kept)} free models: {', '.join(kept)}", flush=True)
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass
    return 0


if __name__ == "__main__":
    sys.exit(main())
