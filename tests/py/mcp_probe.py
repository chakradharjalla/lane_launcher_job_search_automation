"""Start the MCP servers named in a generated lane config and check each one answers the MCP handshake. Standard library only.

  python -I tests/py/mcp_probe.py CONFIG --kind opencode|claude --cwd DIR --home DIR

Prints one JSON object per server (one line each): {"server", "skipped"|"ok", "tools", "expected", "match", "error"}.
Exit 0 whenever it could read the config (a server that fails is a line with ok=false, not an exit code), 2 on usage or an unreadable config.
Rules: the browser server (an npx package) is never started here; every other server is started with its command exactly as written;
the handshake is initialize, notifications/initialized, tools/list over newline-delimited JSON-RPC, with a timeout; the process is always killed.
Expected tools come from the servers' own tables: ledger_mcp.MATRIX[lane], profile_mcp.TOOLS, and none for vault and mailbox (stand-ins).
"""
import argparse
import json
import os
import queue
import subprocess
import sys
import threading
import time
from pathlib import Path

TOOLS_DIR = Path(__file__).resolve().parents[2] / "engine" / "tools"
NOT_STARTED = ("browser",)  # npx package: needs the network and a browser, never started in tests


def servers_from_config(path, kind):
    """[(name, argv, env)] from an OpenCode config (mcp.servers.<n>.command = [...]) or a Claude one (mcpServers.<n>.{command,args,env})."""
    cfg = json.loads(Path(path).read_text(encoding="utf-8"))
    out = []
    if kind == "opencode":
        for name, s in cfg["mcp"]["servers"].items():
            out.append((name, [str(x) for x in s["command"]], dict(s.get("environment") or {})))
    elif kind == "claude":
        for name, s in cfg["mcpServers"].items():
            out.append((name, [str(s["command"])] + [str(x) for x in s.get("args", [])], dict(s.get("env") or {})))
    else:
        raise ValueError(f"unknown kind: {kind}")
    return out


def _reader(stream, q):
    for line in iter(stream.readline, b""):
        q.put(line)
    q.put(None)


def probe(argv, cwd, env, timeout=10.0):
    """Start argv, do the handshake, return {"ok", "tools", "error"}. The process is killed on every path."""
    res = {"ok": False, "tools": [], "error": ""}
    try:
        proc = subprocess.Popen(argv, cwd=cwd, env=env, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    except OSError as e:
        res["error"] = f"cannot start: {type(e).__name__}"
        return res
    q = queue.Queue()
    threading.Thread(target=_reader, args=(proc.stdout, q), daemon=True).start()
    deadline = time.monotonic() + timeout

    def send(msg):
        proc.stdin.write((json.dumps(msg) + "\n").encode("utf-8"))
        proc.stdin.flush()

    def reply(want_id):
        while True:
            left = deadline - time.monotonic()
            if left <= 0:
                raise TimeoutError("no reply within the timeout")
            try:
                line = q.get(timeout=left)
            except queue.Empty:
                raise TimeoutError("no reply within the timeout") from None
            if line is None:
                try:
                    code = proc.wait(timeout=2)
                except subprocess.TimeoutExpired:
                    code = None
                raise EOFError(f"the server exited (code {code}) before it answered")
            try:
                msg = json.loads(line)
            except ValueError:
                raise ValueError("stdout carried a line that is not JSON") from None
            if isinstance(msg, dict) and msg.get("id") == want_id:
                if "error" in msg:
                    raise RuntimeError(f"JSON-RPC error {msg['error'].get('code')}")
                return msg["result"]

    try:
        send({"jsonrpc": "2.0", "id": 1, "method": "initialize",
              "params": {"protocolVersion": "2025-06-18", "capabilities": {}, "clientInfo": {"name": "mcp_probe", "version": "1"}}})
        reply(1)
        send({"jsonrpc": "2.0", "method": "notifications/initialized"})
        send({"jsonrpc": "2.0", "id": 2, "method": "tools/list"})
        res["tools"] = sorted(t["name"] for t in reply(2)["tools"])
        res["ok"] = True
    except (OSError, ValueError, KeyError, TimeoutError, EOFError, RuntimeError) as e:
        res["error"] = f"{type(e).__name__}: {e}"
    finally:
        proc.kill()
        try:
            _out, err = proc.communicate(timeout=5)
        except (subprocess.TimeoutExpired, ValueError, OSError):
            err = b""
        if not res["ok"] and err:
            res["error"] += " | stderr: " + err.decode("utf-8", "replace").strip()[:200]
    return res


def expected_tools(name, argv):
    """The tool set a server must advertise, from the server's own tables. None when this helper has no expectation."""
    sys.path.insert(0, str(TOOLS_DIR))
    if name == "ledger":
        import ledger_mcp  # noqa: E402
        lane = argv[argv.index("--lane") + 1] if "--lane" in argv and argv.index("--lane") + 1 < len(argv) else None
        return sorted(ledger_mcp.MATRIX[lane]) if lane in ledger_mcp.MATRIX else None
    if name == "profile":
        import profile_mcp  # noqa: E402
        return sorted(profile_mcp.TOOLS)
    if name in ("vault", "mailbox"):
        return []
    return None


def main(argv=None):
    p = argparse.ArgumentParser()
    p.add_argument("config")
    p.add_argument("--kind", required=True, choices=("opencode", "claude"))
    p.add_argument("--cwd", required=True)
    p.add_argument("--home", required=True)
    p.add_argument("--timeout", type=float, default=10.0)
    try:
        a = p.parse_args(argv)
        servers = servers_from_config(a.config, a.kind)
    except (SystemExit, OSError, ValueError, KeyError):
        return 2
    for name, cmd, extra in servers:
        line = {"server": name, "command": cmd}
        if name in NOT_STARTED:
            line["skipped"] = "not started in tests"
        else:
            env = dict(os.environ)
            env.update(extra)
            env["JOBPILOT_HOME"] = a.home
            r = probe(cmd, a.cwd, env, a.timeout)
            exp = expected_tools(name, cmd)
            line.update(ok=r["ok"], tools=r["tools"], expected=exp, match=bool(r["ok"] and exp is not None and r["tools"] == exp), error=r["error"])
        print(json.dumps(line), flush=True)
    return 0


if __name__ == "__main__":
    sys.exit(main())
