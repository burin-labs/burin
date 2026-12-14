#!/usr/bin/env python3
"""Print a macOS process's start time exactly as `ps -o lstart=` does.

`ps` is setuid on macOS, so a sandboxed child may not execute it. The kernel
start time comes from sysctl instead and is formatted the way ps formats it.
"""

import sys
import time

import process_identity


def main() -> None:
    if len(sys.argv) != 2 or sys.platform != "darwin":
        sys.exit(2)
    try:
        identity = process_identity.identity(int(sys.argv[1]))
    except (OSError, ValueError):
        sys.exit(1)
    if identity is None:
        sys.exit(1)
    print(" ".join(time.strftime("%c", time.localtime(identity["birth"][0])).split()))


if __name__ == "__main__":
    main()
