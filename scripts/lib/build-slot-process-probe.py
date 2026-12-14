#!/usr/bin/env python3
"""Report a process absent only when the operating system confirms it."""

import errno
import os
import sys


def process_state(pid: int) -> str:
    try:
        os.kill(pid, 0)
    except OSError as error:
        return "absent" if error.errno == errno.ESRCH else "unknown"
    return "present"


if __name__ == "__main__":
    print(process_state(int(sys.argv[1])))
