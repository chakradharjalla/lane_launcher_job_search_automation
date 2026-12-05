#!/usr/bin/env python3
"""A tiny Chrome DevTools Protocol client, standard library only.

Why this file exists: the submitter must click a real button in the dedicated Chrome/Edge window, and
the repo installs no Playwright/Selenium package. Chrome exposes the DevTools Protocol on the loopback
debug port that engine/start-browser.ps1 opens; this module speaks it directly over a WebSocket built
from `socket` + `hashlib` + `base64`.

Scope: open a page target, call one CDP method at a time and read its result. No retries, no background
threads, no third-party code. A transport problem raises CDPError: the caller decides what that means
(for a submit, "ambiguous", never "try again").
"""
import base64
import hashlib
import json
import os
import re
import socket
import struct
import urllib.parse
import urllib.request
from urllib.parse import urlsplit

_WS_GUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"


class CDPError(Exception):
    """The browser could not be reached, or a CDP method returned an error."""


def is_loopback(host):
    """True for the only addresses the debug port is allowed on: this computer."""
    h = (host or "").strip("[]").lower()
    return h in ("127.0.0.1", "::1", "localhost")


def http_json(port, path, method="GET", timeout=10, host="127.0.0.1"):
    """One DevTools HTTP endpoint as JSON. The port is only ever spoken to on loopback."""
    if not is_loopback(host):
        raise CDPError("the browser debug port must be on loopback")
    url = f"http://{host}:{int(port)}{path}"
    req = urllib.request.Request(url, method=method, headers={"Host": f"{host}:{int(port)}"})
    try:
        with urllib.request.urlopen(req, timeout=timeout) as r:
            body = r.read(4 * 1024 * 1024)
    except (urllib.error.URLError, OSError, ValueError) as e:
        raise CDPError(f"browser not reachable on port {port}: {type(e).__name__}") from None
    try:
        return json.loads(body.decode("utf-8"))
    except (ValueError, UnicodeDecodeError):
        raise CDPError("the browser debug endpoint did not answer with JSON") from None


def browser_version(port, host="127.0.0.1"):
    """The /json/version object (a liveness check that names the browser)."""
    return http_json(port, "/json/version", timeout=5, host=host)


def list_targets(port, host="127.0.0.1"):
    return http_json(port, "/json/list", timeout=5, host=host)


def new_page(port, url, host="127.0.0.1"):
    """Open a new tab. Chrome wants PUT here; a GET is refused rather than guessed at."""
    q = urllib.parse.quote(url, safe="")
    try:
        return http_json(port, f"/json/new?{q}", method="PUT", timeout=15, host=host)
    except CDPError:
        # Older builds accept GET. One extra call is not a retry of a submit: no page has been touched.
        return http_json(port, f"/json/new?{q}", method="GET", timeout=15, host=host)


def close_page(port, target_id, host="127.0.0.1"):
    try:
        http_json(port, f"/json/close/{urllib.parse.quote(target_id, safe='')}", timeout=5, host=host)
    except CDPError:
        pass


# ---------------------------------------------------------------- WebSocket (RFC 6455, client side)
def _recv_exact(sock, n):
    buf = b""
    while len(buf) < n:
        chunk = sock.recv(n - len(buf))
        if not chunk:
            raise CDPError("the browser closed the connection")
        buf += chunk
    return buf


def _frame(opcode, payload):
    """A masked client frame. Payloads here are small JSON documents (well under 16 MB)."""
    if isinstance(payload, str):
        payload = payload.encode("utf-8")
    header = bytearray([0x80 | opcode])
    n = len(payload)
    if n < 126:
        header.append(0x80 | n)
    elif n < 65536:
        header.append(0x80 | 126)
        header += struct.pack("!H", n)
    else:
        header.append(0x80 | 127)
        header += struct.pack("!Q", n)
    mask = os.urandom(4)
    header += mask
    masked = bytes(b ^ mask[i % 4] for i, b in enumerate(payload))
    return bytes(header) + masked


def _read_message(sock):
    """One complete text message, handling continuation and ping frames. Returns str."""
    parts = []
    while True:
        b1, b2 = _recv_exact(sock, 2)
        op = b1 & 0x0F
        fin = bool(b1 & 0x80)
        masked = bool(b2 & 0x80)
        n = b2 & 0x7F
        if n == 126:
            n = struct.unpack("!H", _recv_exact(sock, 2))[0]
        elif n == 127:
            n = struct.unpack("!Q", _recv_exact(sock, 8))[0]
        mask = _recv_exact(sock, 4) if masked else b""
        data = _recv_exact(sock, n) if n else b""
        if masked:
            data = bytes(b ^ mask[i % 4] for i, b in enumerate(data))
        if op == 0x8:  # close
            raise CDPError("the browser closed the DevTools connection")
        if op == 0x9:  # ping -> pong
            sock.sendall(_frame(0xA, data))
            continue
        if op == 0xA:  # pong
            continue
        parts.append(data)
        if fin:
            break
    try:
        return b"".join(parts).decode("utf-8")
    except UnicodeDecodeError:
        raise CDPError("the browser sent a non-UTF-8 DevTools message") from None


class WS:
    """One WebSocket connection to a page target."""

    def __init__(self, ws_url, timeout=30):
        u = urlsplit(ws_url)
        if u.scheme != "ws" or not is_loopback(u.hostname):
            raise CDPError("the DevTools socket must be ws:// on loopback")
        port = u.port or 80
        path = u.path + (("?" + u.query) if u.query else "")
        self.sock = socket.create_connection((u.hostname, port), timeout=timeout)
        self.sock.settimeout(timeout)
        key = base64.b64encode(os.urandom(16)).decode()
        req = (f"GET {path} HTTP/1.1\r\nHost: {u.hostname}:{port}\r\nUpgrade: websocket\r\n"
               f"Connection: Upgrade\r\nSec-WebSocket-Key: {key}\r\nSec-WebSocket-Version: 13\r\n\r\n")
        self.sock.sendall(req.encode("ascii"))
        head = b""
        while b"\r\n\r\n" not in head:
            chunk = self.sock.recv(4096)
            if not chunk:
                raise CDPError("the browser closed the WebSocket handshake")
            head += chunk
            if len(head) > 65536:
                raise CDPError("the WebSocket handshake response is too large")
        status_line = head.split(b"\r\n", 1)[0].decode("latin-1")
        if " 101 " not in status_line + " ":
            raise CDPError(f"the DevTools socket refused the upgrade ({status_line[:80]})")
        headers = {}
        for line in head.split(b"\r\n")[1:]:
            if b":" in line:
                k, v = line.split(b":", 1)
                headers[k.strip().lower()] = v.strip()
        want = base64.b64encode(hashlib.sha1((key + _WS_GUID).encode()).digest())
        if headers.get(b"sec-websocket-accept") != want:
            raise CDPError("the DevTools socket answered with the wrong handshake key")

    def send(self, text):
        self.sock.sendall(_frame(0x1, text))

    def recv(self):
        return _read_message(self.sock)

    def close(self):
        try:
            self.sock.sendall(_frame(0x8, b""))
        except OSError:
            pass
        try:
            self.sock.close()
        except OSError:
            pass


class CDP:
    """A page target: call(method, params) returns the result object."""

    def __init__(self, ws_url, timeout=30):
        self.ws = WS(ws_url, timeout=timeout)
        self._id = 0
        self.events = []

    def call(self, method, params=None, timeout=30):
        self._id += 1
        mid = self._id
        self.ws.sock.settimeout(timeout)
        self.ws.send(json.dumps({"id": mid, "method": method, "params": params or {}}))
        while True:
            msg = self.ws.recv()
            try:
                obj = json.loads(msg)
            except ValueError:
                raise CDPError("the browser sent a malformed DevTools message") from None
            if obj.get("id") == mid:
                if "error" in obj:
                    e = obj["error"]
                    raise CDPError(f"{method}: {e.get('message', 'error')}")
                return obj.get("result", {})
            if "method" in obj:
                self.events.append(obj)
                if len(self.events) > 200:
                    self.events = self.events[-100:]

    def evaluate(self, expression, timeout=30):
        """Run JS in the page and return its value by value (never a remote object)."""
        r = self.call("Runtime.evaluate", {"expression": expression, "returnByValue": True,
                                           "awaitPromise": True, "userGesture": True}, timeout=timeout)
        if r.get("exceptionDetails"):
            d = r["exceptionDetails"]
            text = (d.get("exception") or {}).get("description") or d.get("text") or "page script error"
            raise CDPError(str(text)[:300])
        return (r.get("result") or {}).get("value")

    def close(self):
        self.ws.close()


def open_page(port, url, host="127.0.0.1", timeout=30):
    """Open url in a new tab and attach to it. Returns (CDP, target id)."""
    t = new_page(port, url, host=host)
    if not isinstance(t, dict) or not t.get("webSocketDebuggerUrl"):
        raise CDPError("the browser did not return a debuggable page target")
    return CDP(t["webSocketDebuggerUrl"], timeout=timeout), str(t.get("id") or "")


_SAFE_PATH = re.compile(r"^/[A-Za-z0-9._~:/?#\[\]@!$&'()*+,;=%-]*$")


def safe_http_path(path):
    """A DevTools HTTP path with no host, no credentials and no newline (used by tests)."""
    return bool(_SAFE_PATH.fullmatch(path or ""))
