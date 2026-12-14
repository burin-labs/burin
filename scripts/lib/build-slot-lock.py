#!/usr/bin/env python3
"""Hold a kernel lock across an argv-only queue operation."""

import os
import stat
import sys


def main() -> None:
    if len(sys.argv) < 4 or os.name != "posix":
        sys.exit("build-slot: FIFO locking requires POSIX Python 3; build refused")
    try:
        import fcntl
        descriptor = os.open(sys.argv[1], os.O_CREAT | os.O_RDWR | os.O_NOFOLLOW, 0o600)
        info = os.fstat(descriptor)
        if not stat.S_ISREG(info.st_mode) or info.st_nlink != 1:
            raise OSError("queue lock must be an unshared regular file")
        fcntl.flock(descriptor, fcntl.LOCK_EX)
        os.set_inheritable(descriptor, True)
        os.execvp(sys.argv[2], sys.argv[2:])
    except (OSError, ImportError) as error:
        sys.exit(f"build-slot: FIFO lock unavailable ({error}); build refused")


if __name__ == "__main__":
    main()
