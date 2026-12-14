#!/usr/bin/env python3
"""Bind a nested build to the live process that acquired its machine slot."""

import json
import os
from pathlib import Path
import re
import sys

from process_identity import identity, same_process


def verify(root, directory, current_pid):
    root = Path(root).resolve(strict=True)
    slot = Path(directory)
    if not slot.is_absolute() or slot.is_symlink() or slot.parent != root:
        return False
    if not re.fullmatch(r"slot-(0|[1-9][0-9]*)", slot.name) or not slot.is_dir():
        return False
    holder = slot / "holder"
    if holder.is_symlink() or not holder.is_file():
        return False
    fields = {}
    for line in holder.read_text().splitlines():
        key, separator, value = line.partition("=")
        if not separator or key in fields:
            return False
        fields[key] = value
    expected = json.loads(fields["identity"])
    if str(expected["pid"]) != fields["pid"] or not fields["start"]:
        return False
    if expected["uid"] != os.geteuid():
        return False
    seen = set()
    while current_pid > 0 and current_pid not in seen:
        seen.add(current_pid)
        current = identity(current_pid)
        if current is None or current["status"] == 5:
            return False
        if current_pid == expected["pid"]:
            return same_process(expected, current) and same_process(expected, identity(current_pid))
        parent = current["ppid"]
        reread = identity(current_pid)
        if not same_process(current, reread) or reread["ppid"] != parent:
            return False
        current_pid = parent
    return False


def main():
    try:
        if len(sys.argv) == 3 and sys.argv[1] == "record":
            process = identity(int(sys.argv[2]))
            if process is None or process["status"] == 5:
                return 1
            print("identity=" + json.dumps(process, separators=(",", ":")))
            return 0
        if len(sys.argv) == 5 and sys.argv[1] == "verify":
            return 0 if verify(sys.argv[2], sys.argv[3], int(sys.argv[4])) else 1
    except (KeyError, OSError, TypeError, ValueError, json.JSONDecodeError):
        pass
    return 1


if __name__ == "__main__":
    sys.exit(main())
