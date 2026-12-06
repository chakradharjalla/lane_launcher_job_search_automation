#!/usr/bin/env python3
"""A loopback OpenAI-style endpoint whose answers come from free OpenCode models run in the terminal, rotated on failure (issue #22).

Why: AIHawk talks to an OpenAI-compatible API (AIHAWK_MODEL_BASE_URL, see aihawk_submitter.py), and the owner's free models are reached
through the `opencode run` terminal command, one agent session per call. This file is the translation between the two. It adds nothing
AIHawk or OpenCode already does: it renders AIHawk's messages and tool schemas as one text prompt, runs `opencode run` with every tool
denied and no MCP server, and turns a JSON reply back into an OpenAI tool call.

Rotation (the launcher's idea, kept small): the pool is tried from the model that last worked; a failure puts that model in the
cooldown of its kind (a free limit 30 min, an auth or unknown-model error 6 h, anything else 1 h; in memory, so a restart forgets them)
and the next one is tried. Every model failing is HTTP 503 with each reason.

A prose turn is a dead turn. AIHawk offers browser tools on every step and counts three replies in a row that call none as `stuck` (seen
2026-12-05: nemotron wrote a form summary, three times, and the dry run ended with no field touched). So when tools are offered, a reply
with no tool call is not accepted: the model rests 2 minutes, another is asked with a reminder and one concrete call example, up to three
models or 420 s; if all write prose, the last one is returned so the run reports it honestly. Set SHIM_DEBUG_DIR to a folder to keep each
raw reply (local only; the replies carry the CV and answers, so keep it inside the private folder and delete it after).

Free only: an id is kept only if it is `opencode/<name>-free`, `opencode-go/<name>-free` or `opencode/big-pickle`, and OpenCode's price
catalog does not price it above zero. Nothing else is ever run.

Not proven: the quality of any free model as a form filler; screenshots are not passed (the model is told a picture was taken, and works
from AIHawk's text readings); each model call costs a full `opencode run` start, a few seconds; free models' data terms were not read, so
use a throwaway profile, not a real CV and real answers, with this.

--backend claude (2026-12-06): the same translation over `claude -p` with the owner's Claude plan, for when the free allowance is spent (OpenCode's
error said `retryAfterMs` 13,215,000, 3.7 h). A Claude call answered in about 5 s; the pool file then lists claude-* ids, one per line.

Usage: python opencode_shim.py --pool-file <file of ids, one per line> [--port 8799] [--catalog <models.json>] [--call-timeout 300] [--backend opencode|claude] [--keep-tool-results N]
--keep-tool-results N sends only the last N long tool results (page readings) in full and stubs older ones (default 0: all, as before). Opt-in.
Measured once (facts 8.28, Coinbase, N=3): total prompt -40% (24.4 M to 14.7 M characters), calls +41%, fill and finish unchanged. One form, one run each.
--call-timeout is the seconds one model gets before the shim moves to the next. AIHawk's browser page was lost after model pauses of 130 s
and more (facts 8.15), so a shorter wait may keep it open; not measured.
Then: AIHAWK_MODEL_BASE_URL=http://127.0.0.1:8799/v1 (the model name AIHawk asks for is ignored).
"""
import argparse
import contextlib
import functools
import json
import os
import re
import shutil
import signal
import subprocess
import sys
import tempfile
import threading
import time
import uuid
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

COOLDOWN = {"limit": 1800, "auth": 21600, "other": 3600}
TOOL_TRIES = 3          # a prose turn with tools offered is a dead turn, so a request may ask up to this many models for a tool call
TOOL_DEADLINE = 420.0   # seconds one request may spend looking for a model that calls a tool
PROSE_REST = 120        # seconds a model that wrote prose sits out, so the next request asks another
CLAUDE_NAME = re.compile(r"claude-(haiku|sonnet|opus)-[a-z0-9.\-]+")   # --backend claude: the owner's own Claude plan, Claude family only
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


STUB_OVER = 2000   # a tool result longer than this (a page snapshot or reading) may be stubbed by keep_results


def render_prompt(messages, tools, schema, keep_results=0):
    """One text prompt from an OpenAI request: the history, the tools the model may call, how to call one.

    A model that answers a form-filling turn in prose does nothing: AIHawk counts it as idle and stops the run. So the rule comes
    first and last in the prompt, with the first real tool named in the example, and a prior prose turn is marked as having
    changed nothing. keep_results > 0 (opt-in, issue #25): only the last N long tool results go in full, older ones become a one-line
    stub, because AIHawk resends its whole history each step (a Coinbase dry run: 133 calls, 44 K to 347 K characters each)."""
    out = ["You are the model behind an OpenAI-style chat API. Continue the conversation below as the assistant, with one reply."]
    if tools:
        out.append("This is a browser-driving session. Prose changes nothing: a turn that does not call a tool is wasted and the run "
                   "stops after three of them. Every reply of yours must be exactly one JSON tool call.")
    long = [i for i, m in enumerate(messages) if m.get("role") == "tool" and len(_text(m.get("content"))) > STUB_OVER]
    stubbed = set(long[:-keep_results]) if keep_results > 0 else set()
    for i, m in enumerate(messages):
        role, body = m.get("role"), _text(m.get("content"))
        if role == "assistant" and m.get("tool_calls"):
            calls = "; ".join(f'{c["function"]["name"]}({c["function"].get("arguments", "")})' for c in m["tool_calls"])
            out.append(f"[assistant called: {calls}]" + (f"\n{body}" if body else ""))
        elif role == "assistant":
            out.append("[assistant wrote prose and called no tool; the page did not change]" + (f"\n{body}" if body else ""))
        elif role == "tool":
            out.append(f'[tool result for {m.get("tool_call_id", "")}: older reading of {len(body)} characters left out; read the page again if you need it]' if i in stubbed
                       else f'[tool result for {m.get("tool_call_id", "")}]\n{body}')
        else:
            out.append(f"[{role}]\n{body}")
    if tools:
        listing = [{"name": t["function"]["name"], "description": t["function"].get("description", ""), "parameters": t["function"].get("parameters", {})} for t in tools]
        first = next((t for t in listing if t["name"] != "finish_form"), listing[0])
        out.append("TOOLS you may call:\n" + json.dumps(listing, separators=(",", ":")))
        out.append('To call a tool, reply with ONLY one JSON object, {"tool": "<name>", "arguments": {...}}, and nothing else. One tool per reply. '
                   "An empty argument object is written {}. Example, to start: "
                   f'{{"tool": "{first["name"]}", "arguments": {{}}}}. '
                   "Call finish_form with status ready ONLY after the tools have actually typed every required value: describing the "
                   "values in a summary is not filling the form, and a ready report with nothing typed is refused. Never reply in prose.")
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


def _kill_tree(proc):
    """End a timed-out `opencode` and everything it started. On Windows the command is a launcher whose node child keeps running
    (and keeps the pipes open) after the launcher is killed, so a plain proc.kill() can hang the shim forever."""
    if os.name == "nt":
        subprocess.run(["taskkill", "/F", "/T", "/PID", str(proc.pid)], capture_output=True, check=False)
    else:
        with contextlib.suppress(Exception):
            os.killpg(os.getpgid(proc.pid), signal.SIGKILL)
    with contextlib.suppress(Exception):
        proc.wait(timeout=10)


def opencode_run(model, prompt, timeout=300):
    """One `opencode run` in the terminal, locked down as in the launcher. Returns (text, error type).

    Output goes to files, never pipes: on Windows a timed-out launcher leaves its node child holding the pipe, and reading that
    pipe to the end never returns. That hung a whole dry run once (the browser opened and nothing was typed after it)."""
    exe = shutil.which("opencode")
    if not exe:
        return None, "opencode-missing"
    d = Path(tempfile.mkdtemp(prefix="aihawk-shim-"))
    try:
        attached = d / "prompt.txt"   # a page reading is far past the command line limit: the prompt travels as a file
        attached.write_text(prompt, encoding="utf-8")
        out_path, err_path = d / "out.jsonl", d / "err.txt"
        env = dict(os.environ, OPENCODE_CONFIG_CONTENT=json.dumps(LOCKED_CONFIG), OPENCODE_DISABLE_CLAUDE_CODE="1")
        argv = [exe, "run", "--format", "json", "--model", model, "--title", "aihawk-shim", "--standalone", "--auto", "--file", str(attached),
                "Follow the attached file: reply exactly as it says, nothing else."]
        with out_path.open("w", encoding="utf-8") as out, err_path.open("w", encoding="utf-8") as errf:
            proc = subprocess.Popen(argv, env=env, cwd=d, stdout=out, stderr=errf, stdin=subprocess.DEVNULL)
            try:
                returncode = proc.wait(timeout=timeout)
            except subprocess.TimeoutExpired:
                _kill_tree(proc)
                return None, "timeout"
        stdout = out_path.read_text(encoding="utf-8", errors="replace")
    finally:
        shutil.rmtree(d, ignore_errors=True)   # a killed child can still hold a file; a temp folder must never lose a reply
    text, err = "", ""
    for line in stdout.splitlines():
        try:
            e = json.loads(line)
        except ValueError:
            continue
        if e.get("type") == "text":
            text += str((e.get("part") or {}).get("text", ""))
        elif e.get("type") == "error":
            err = str((e.get("error") or {}).get("type") or (e.get("error") or {}).get("name") or "error")
    return (None, err) if err else (None, f"exit-{returncode}") if returncode else (text, "")


def claude_pool(ids):
    """The Claude-family ids of a pool file, in order, once each. Anything else is dropped: this route never reaches another vendor."""
    return [i for i in dict.fromkeys(ids) if CLAUDE_NAME.fullmatch(i)]


def claude_run(model, prompt, timeout=300):
    """One `claude -p` text call, locked down: no tool, no MCP server, no settings or hooks, no session saved, an empty folder as cwd.
    The prompt goes in on stdin and the reply comes back from a file, as in opencode_run. Returns (text, error type).
    Uses the owner's Claude sign-in, so the prompt (a CV and answers) goes to Anthropic, the vendor of this session too."""
    exe = shutil.which("claude")
    if not exe:
        return None, "claude-missing"
    d = Path(tempfile.mkdtemp(prefix="aihawk-shim-claude-"))
    try:
        (d / "prompt.txt").write_text(prompt, encoding="utf-8")
        out_path, err_path = d / "out.txt", d / "err.txt"
        argv = [exe, "-p", "--model", model, "--tools", "", "--strict-mcp-config", "--mcp-config", '{"mcpServers":{}}', "--setting-sources", "",
                "--disable-slash-commands", "--no-session-persistence", "--output-format", "text",
                "--system-prompt", "Reply exactly as the user's message says, nothing else."]
        with (d / "prompt.txt").open("rb") as stdin, out_path.open("w", encoding="utf-8") as out, err_path.open("w", encoding="utf-8") as errf:
            proc = subprocess.Popen(argv, cwd=d, stdin=stdin, stdout=out, stderr=errf)
            try:
                returncode = proc.wait(timeout=timeout)
            except subprocess.TimeoutExpired:
                _kill_tree(proc)
                return None, "timeout"
        text = out_path.read_text(encoding="utf-8", errors="replace")
        said = err_path.read_text(encoding="utf-8", errors="replace").lower()
    finally:
        shutil.rmtree(d, ignore_errors=True)
    if not returncode:   # stderr carries a sign-in expiry warning on a good call, so it is read only after a failure
        return text, ""
    return None, "claude-limit" if re.search(r"limit|quota|rate|overloaded|429", said) else "claude-auth" if re.search(r"auth|log ?in|sign.?in|credential|401", said) else f"exit-{returncode}"


def make_server(rotation, port=8799, keep_results=0):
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

        def _local_only(self):
            """A web page can POST to a loopback port (a text/plain body needs no preflight) and DNS rebinding sends a foreign Host. Neither
            may spend the owner's model allowance: refuse any request with an Origin, or a Host that is not this loopback address."""
            port = self.server.server_address[1]
            if self.headers.get("Origin") is not None or self.headers.get("Host") not in (f"127.0.0.1:{port}", f"localhost:{port}"):
                self._send(403, {"error": {"message": "this endpoint is for local programs only"}})
                return False
            return True

        def do_GET(self):
            if not self._local_only():
                return
            if self.path.split("?")[0].rstrip("/").endswith("/models"):
                self._send(200, {"object": "list", "data": []})
            else:
                self._send(404, {"error": {"message": "not found"}})

        def do_POST(self):
            if not self._local_only():
                return
            if not self.path.split("?")[0].rstrip("/").endswith("/chat/completions"):
                return self._send(404, {"error": {"message": "not found"}})
            try:
                body = json.loads(self.rfile.read(int(self.headers.get("Content-Length") or 0)) or b"{}")
            except ValueError:
                return self._send(400, {"error": {"message": "the request is not JSON"}})
            tools = body.get("tools") or []
            schema = ((body.get("response_format") or {}).get("json_schema") or {}).get("schema")
            prompt = render_prompt(body.get("messages") or [], tools, schema, keep_results)
            # A prose turn with tools offered is a dead turn: AIHawk counts it as idle and the run stops after three. So ask
            # another model (never the same one twice in a row) up to TOOL_TRIES times or TOOL_DEADLINE seconds, then give up
            # with the last prose reply, which the run's own idle counter then reports honestly.
            began, last = time.monotonic(), None
            tries = TOOL_TRIES if tools else 1
            for attempt in range(tries):
                try:
                    with lock:
                        text, model = rotation.answer(prompt)
                except NoModel as e:
                    if last is not None:    # every model wrote prose: hand the last one back rather than a hard error
                        break
                    return self._send(503, {"error": {"message": str(e)[:500], "type": "no_model"}})
                if dbg := os.environ.get("SHIM_DEBUG_DIR"):   # opt-in, local only: a stuck run's replies, to see the shape a model chose
                    folder = Path(dbg)
                    folder.mkdir(parents=True, exist_ok=True)
                    (folder / f"reply-{time.time_ns()}-{model.replace('/', '_')}.txt").write_text(text or "", encoding="utf-8")
                content, calls = parse_reply(text, tools)
                if calls or not tools:
                    break
                last = (text, model)
                rotation.until[model] = rotation.now() + PROSE_REST        # let another model try next, not the prose writer again
                prompt += ("\n\n[your last reply was prose and called no tool; nothing on the page changed. Reply with exactly one "
                           'JSON tool call now, for example {"tool": "' + tools[0]["function"]["name"] + '", "arguments": {}}]')
                if time.monotonic() - began > TOOL_DEADLINE:
                    break
            if last is not None and not calls:      # every try wrote prose: hand the last one back, so the run reports it and stops
                text, model = last
                content = text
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
    p.add_argument("--keep-tool-results", type=int, default=0, help="send only the last N long tool results in full (0 = all, the default; issue #25)")
    p.add_argument("--backend", choices=("opencode", "claude"), default="opencode",
                   help="opencode: free models through `opencode run` (default). claude: the owner's Claude plan through `claude -p`; the pool file lists claude-* ids")
    a = p.parse_args(argv)
    if a.call_timeout < 10:
        p.error("--call-timeout must be at least 10 seconds")
    ids = [l.strip() for l in Path(a.pool_file).read_text(encoding="utf-8").splitlines() if l.strip() and not l.strip().startswith("#")]
    run = claude_run if a.backend == "claude" else opencode_run
    if a.backend == "claude":
        kept, rejected = claude_pool(ids), [(i, "not a Claude model id") for i in ids if not CLAUDE_NAME.fullmatch(i)]
    else:
        kept, rejected = free_pool(ids, load_catalog(a.catalog))
    for i, why in rejected:
        print(f"skipped {i}: {why}", file=sys.stderr)
    if not kept:
        print("no usable model left in the pool", file=sys.stderr)
        return 2
    server = make_server(Rotation(kept, functools.partial(run, timeout=a.call_timeout), log=lambda line: print(time.strftime("%H:%M:%S"), line, file=sys.stderr, flush=True)), a.port, a.keep_tool_results)   # model, seconds, size: never the content
    print(f"listening on http://127.0.0.1:{server.server_address[1]}/v1 with {len(kept)} {'Claude' if a.backend == 'claude' else 'free'} models: {', '.join(kept)}", flush=True)
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass
    return 0


if __name__ == "__main__":
    sys.exit(main())
