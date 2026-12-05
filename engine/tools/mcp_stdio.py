"""A minimal MCP server over stdio (JSON-RPC 2.0, one JSON message per line). Standard library only.

Used by profile_mcp.py and ledger_mcp.py. It implements the four things a tools-only server needs:
initialize, notifications/initialized (ignored), ping, tools/list and tools/call.
Spec: https://modelcontextprotocol.io/specification/2025-11-25/basic/transports (stdio) and /server/tools.

Rules this file keeps:
  - stdout carries only JSON-RPC messages, one per line, never an embedded newline (json.dumps escapes them);
  - logging goes to stderr;
  - a handler that raises is reported as a tool error (isError true) with the exception text only, never a traceback.
"""
import json
import sys

DEFAULT_PROTOCOL = "2025-06-18"
MAX_LINE = 1_000_000  # a request line longer than this is refused, not parsed


def _reply(out, msg_id, result=None, error=None):
    msg = {"jsonrpc": "2.0", "id": msg_id}
    if error is not None:
        msg["error"] = error
    else:
        msg["result"] = result
    out.write(json.dumps(msg, ensure_ascii=True) + "\n")
    out.flush()


def _text(text, is_error=False):
    return {"content": [{"type": "text", "text": text}], "isError": is_error}


def handle(request, name, version, tools, instructions=""):
    """Return the result dict for one request, or raise KeyError for an unknown method.
    tools: {tool name: (description, JSON schema dict, handler(arguments dict) -> str)}."""
    method = request.get("method")
    params = request.get("params") or {}
    if method == "initialize":
        asked = params.get("protocolVersion")
        result = {"protocolVersion": asked if isinstance(asked, str) and asked else DEFAULT_PROTOCOL,
                  "capabilities": {"tools": {"listChanged": False}},
                  "serverInfo": {"name": name, "version": version}}
        if instructions:
            result["instructions"] = instructions
        return result
    if method == "ping":
        return {}
    if method == "tools/list":
        return {"tools": [{"name": n, "description": d, "inputSchema": s} for n, (d, s, _h) in tools.items()]}
    if method == "tools/call":
        tool = tools.get(params.get("name"))
        if tool is None:
            return _text(f"unknown tool: {params.get('name')!r}", True)
        args = params.get("arguments") or {}
        if not isinstance(args, dict):
            return _text("arguments must be an object", True)
        try:
            return _text(str(tool[2](args)))
        except Exception as e:  # noqa: BLE001 - a tool must never crash the server
            return _text(f"{type(e).__name__}: {e}", True)
    raise KeyError(method)


def serve(name, version, tools, instructions="", stdin=None, stdout=None):
    """Read requests until stdin closes. Notifications (no id) get no reply."""
    stdin = stdin or sys.stdin
    out = stdout or sys.stdout
    for line in stdin:
        line = line.strip()
        if not line:
            continue
        if len(line) > MAX_LINE:
            _reply(out, None, error={"code": -32600, "message": "request too large"})
            continue
        try:
            request = json.loads(line)
        except ValueError:
            _reply(out, None, error={"code": -32700, "message": "parse error"})
            continue
        if not isinstance(request, dict):
            _reply(out, None, error={"code": -32600, "message": "invalid request"})
            continue
        if "id" not in request:  # a notification: nothing to answer
            continue
        try:
            _reply(out, request["id"], result=handle(request, name, version, tools, instructions))
        except KeyError:
            _reply(out, request["id"], error={"code": -32601, "message": f"method not found: {request.get('method')}"})
