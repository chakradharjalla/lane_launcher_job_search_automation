#!/usr/bin/env python3
"""vault MCP server: an honest "not configured" stand-in. Standard library only.

This repo ships no credential vault. This server exists so a lane's tool list names the vault and says
plainly that it is empty: it serves NO tools, reads no files, makes no network calls and holds no secrets.
A lane that needs a login parks the item as needs-human with the reason login-required and moves on.
To plug in your own vault server, see docs/TOOLS.md.
"""
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import mcp_stdio  # noqa: E402

NAME = "jobpilot-vault-unconfigured"
VERSION = "1.0.0"
INSTRUCTIONS = (
    "The vault (credentials) is not configured in this repo, so this server has no tools. "
    "Do not look for a password anywhere else, do not guess one and do not try another route in. "
    "Park the item as needs-human with the exact reason `login-required` and move on to the next item. "
    "To plug in your own vault server, see docs/TOOLS.md."
)


def main(stdin=None, stdout=None):
    mcp_stdio.serve(NAME, VERSION, {}, INSTRUCTIONS, stdin, stdout)


if __name__ == "__main__":
    main()
