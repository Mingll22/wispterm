#!/usr/bin/env python3
"""Report a Codex CLI session to the WispTerm pane hosting it (WSL)."""

import json
import os
import re
import sys
from urllib.parse import quote


def main():
    event = json.load(sys.stdin)
    session_id = event.get("session_id", "")
    if not re.fullmatch(r"[0-9a-fA-F]{8}-(?:[0-9a-fA-F]{4}-){3}[0-9a-fA-F]{12}", session_id):
        return
    profile = sys.argv[1] if len(sys.argv) > 1 else ""
    if profile and not re.fullmatch(r"[A-Za-z0-9_][A-Za-z0-9_-]{0,63}", profile):
        return

    name = event.get("hook_event_name")
    if name == "SessionStart":
        cwd = event.get("cwd", "")
        if not cwd.startswith("/"):
            return
        prefix = f"\x1b]7;file://{quote(cwd)}\x07"
        state = "idle"
    elif name == "SessionEnd":
        prefix = ""
        state = "none"
    else:
        return

    marker = f"{prefix}\x1b]7748;wispterm-agent;app=codex;state={state};session_id={session_id};profile={profile}\x07"
    fd = os.open("/dev/tty", os.O_WRONLY | os.O_NOCTTY | os.O_NONBLOCK)
    try:
        os.write(fd, marker.encode("ascii"))
    finally:
        os.close(fd)


if __name__ == "__main__" and os.environ.get("WSL_DISTRO_NAME"):
    try:
        main()
    except (OSError, ValueError, TypeError, AttributeError):
        # There may be no terminal when Codex is started in the background.
        pass
