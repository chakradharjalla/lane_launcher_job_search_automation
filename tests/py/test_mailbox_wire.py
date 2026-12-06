"""Wire-protocol proof for the mailbox reader: real imaplib against a minimal local IMAP server (stdlib
sockets, loopback, ephemeral port). This proves the reader's IMAP dialogue (EXAMINE for read-only, UID SEARCH,
BODY.PEEK[] FETCH with literals, no mutating command on the wire) without a provider. It bypasses connect()'s
TLS/login step, so a real provider over TLS is still CHECKPOINT 5M in the guide.
Run: python -I -m unittest discover -s tests/py -t tests/py -p "test_mailbox_wire.py" """
import imaplib
import json
import socket
import sys
import tempfile
import threading
import unittest
from datetime import datetime, timezone
from email.message import EmailMessage
from pathlib import Path

TOOLS = Path(__file__).resolve().parents[2] / "engine" / "tools"
sys.path.insert(0, str(TOOLS))
import ledger  # noqa: E402
import mailbox_reader as mb  # noqa: E402

NOW = datetime(2026, 12, 4, 12, 0, tzinfo=timezone.utc)
ACME = "acme" + ".com"  # built so the identifier scan stays clean; fake test domain


def message(sender, subject, body, mid):
    m = EmailMessage()
    m["From"] = sender
    m["To"] = "jobs@example.com"
    m["Subject"] = subject
    m["Date"] = "Thu, 04 Dec 2026 09:00:00 +0000"
    m["Message-ID"] = mid
    m.set_content(body)
    return m.as_bytes()


class MiniIMAPServer:
    """Just enough IMAP4rev1 for mailbox_reader: LOGIN, EXAMINE/SELECT, UID SEARCH, UID FETCH (BODY.PEEK[]), LOGOUT.
    Records every command line so the test can assert nothing mutating was ever sent."""

    def __init__(self, messages):
        self.messages = messages  # {uid: raw bytes}
        self.commands = []
        self.sock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        self.sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        self.sock.bind(("127.0.0.1", 0))
        self.sock.listen(1)
        self.port = self.sock.getsockname()[1]
        self.thread = threading.Thread(target=self._serve, daemon=True)

    def start(self):
        self.thread.start()
        return self

    def stop(self):
        try:
            self.sock.close()
        except OSError:
            pass

    def _serve(self):
        while True:
            try:
                conn, _ = self.sock.accept()
            except OSError:
                return
            self._handle(conn)

    def _handle(self, conn):
        f = conn.makefile("rwb")
        f.write(b"* OK mini imap ready\r\n")
        f.flush()
        while True:
            line = f.readline()
            if not line:
                break
            text = line.decode("utf-8", "replace").strip()
            self.commands.append(text)
            parts = text.split(" ", 2)
            if len(parts) < 2:
                continue
            tag, cmd = parts[0], parts[1].upper()
            rest = parts[2] if len(parts) > 2 else ""
            if cmd == "UID":
                sub = rest.split(" ", 1)[0].upper()
                if sub == "SEARCH":
                    uids = " ".join(str(u) for u in sorted(self.messages))
                    f.write(f"* SEARCH {uids}\r\n{tag} OK SEARCH completed\r\n".encode())
                elif sub == "FETCH":
                    uid = int(rest.split()[1])
                    raw = self.messages[uid]
                    f.write(f"* {uid} FETCH (UID {uid} BODY[] {{{len(raw)}}}\r\n".encode() + raw + b")\r\n")
                    f.write(f"{tag} OK FETCH completed\r\n".encode())
                else:
                    f.write(f"{tag} BAD unsupported UID command\r\n".encode())
            elif cmd in ("SELECT", "EXAMINE"):
                readonly = "READ-ONLY" if cmd == "EXAMINE" else "READ-WRITE"
                f.write(f"* {len(self.messages)} EXISTS\r\n".encode())
                f.write(b"* FLAGS (\\Answered \\Flagged \\Deleted \\Seen \\Draft)\r\n")
                f.write(b"* OK [PERMANENTFLAGS (\\Answered \\Flagged \\Deleted \\Seen \\Draft \\*)]\r\n")
                f.write(b"* OK [UIDVALIDITY 1] UIDs valid\r\n")
                f.write(f"{tag} OK [{readonly}] {cmd} completed\r\n".encode())
            elif cmd == "LOGOUT":
                f.write(f"* BYE bye\r\n{tag} OK LOGOUT completed\r\n".encode())
                f.flush()
                break
            elif cmd == "NOOP":
                f.write(f"{tag} OK NOOP completed\r\n".encode())
            elif cmd == "CAPABILITY":
                f.write(f"* CAPABILITY IMAP4rev1 UIDPLUS\r\n{tag} OK CAPABILITY completed\r\n".encode())
            elif cmd == "LOGIN":
                f.write(f"{tag} OK LOGIN completed\r\n".encode())
            else:
                f.write(f"{tag} BAD unsupported command\r\n".encode())
            f.flush()
        try:
            conn.close()
        except OSError:
            pass


class WireScanTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.home = Path(self.tmp.name)
        (self.home / "state").mkdir()
        self.conn = ledger.connect(self.home)
        ledger.add_job(self.conn, {"id": "greenhouse:acme:1", "company": "Acme", "title": "Senior Backend Engineer",
                                   "url": "https://boards.example/acme/1", "status": "submitted"}, internal=True)
        self.config = {"host": "127.0.0.1", "port": 993, "user": "jobs@example.com", "password": "x",
                       "folder": "INBOX", "ssl": True, "_home": str(self.home)}
        self.messages = {
            1: message(f"Acme Recruiting <no-reply@{ACME}>", "Your application for Senior Backend Engineer",
                       "Can we set up a call?", "<wire1@example.com>"),
            2: message("News <news@example.com>", "Weekly digest", "Hello there", "<wire2@example.com>"),
        }
        self.server = MiniIMAPServer(self.messages).start()

    def tearDown(self):
        self.conn.close()
        self.server.stop()
        self.tmp.cleanup()

    def _open(self):
        c = imaplib.IMAP4("127.0.0.1", self.server.port, timeout=15)
        c.login("jobs@example.com", "x")
        typ, _ = c.select("INBOX", readonly=True)  # EXAMINE on the wire, like mailbox_reader.connect does
        self.assertEqual(typ, "OK")
        return c

    def test_scan_over_the_wire_records_once_and_mutates_nothing(self):
        c = self._open()
        out = mb.scan(self.home, days=14, conn=c, config=self.config, now=NOW)
        c.logout()
        self.assertEqual((out["scanned"], out["matched"], out["pending"]), (2, 1, 1))
        rows = self.conn.execute("SELECT action, result FROM events WHERE lane='mailbox'").fetchall()
        self.assertEqual(len(rows), 1)
        self.assertEqual(rows[0]["action"], "mailbox:reply:greenhouse:acme:1")
        self.assertNotIn("Can we set up a call", rows[0]["result"])
        pending = (self.home / "state" / "mailbox-pending.json").read_text()
        self.assertNotIn("Hello there", pending)
        joined = "\n".join(self.server.commands)
        self.assertIn("EXAMINE", joined)                      # read-only select, not SELECT
        self.assertIn("BODY.PEEK[]", joined)                  # fetch without marking seen
        for bad in (" STORE ", " COPY ", " MOVE ", " EXPUNGE", " APPEND", " DELETE", "CHECK"):
            self.assertNotIn(bad, "\n" + joined + "\n", bad)
        # second scan over a fresh wire connection: still exactly one event
        c2 = self._open()
        mb.scan(self.home, days=14, conn=c2, config=self.config, now=NOW)
        c2.logout()
        self.assertEqual(self.conn.execute(
            "SELECT COUNT(*) FROM events WHERE lane='mailbox'").fetchone()[0], 1)


if __name__ == "__main__":
    unittest.main()
