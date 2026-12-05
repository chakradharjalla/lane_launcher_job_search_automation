#!/usr/bin/env python3
"""mailbox MCP server: an honest "not configured" stand-in. Standard library only.

This repo ships no mailbox reader. This server exists so a lane's tool list names the mailbox and says
plainly that it is empty: it serves NO tools, reads no files, makes no network calls and holds no secrets.
A lane that needs a verification e-mail parks the item as needs-human with the reason
email-verification-required and moves on. To plug in your own mailbox server, see docs/TOOLS.md.
"""
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import mcp_stdio  # noqa: E402

NAME = "jobpilot-mailbox-unconfigured"
VERSION = "1.0.0"
INSTRUCTIONS = (
    "The mailbox (verification e-mails) is not configured in this repo, so this server has no tools. "
    "Do not try to read, guess or request a verification code or link by any other route. "
    "Park the item as needs-human with the exact reason `email-verification-required` and move on to the next item. "
    "To plug in your own mailbox server, see docs/TOOLS.md."
)


def main(stdin=None, stdout=None):
    mcp_stdio.serve(NAME, VERSION, {}, INSTRUCTIONS, stdin, stdout)


if __name__ == "__main__":
    main()
