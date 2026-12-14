#!/bin/bash
# Disk-full detection for fetch-harn. A write failure under TMPDIR must die
# once, naming ENOSPC and the temp path, instead of retrying or falling
# through to tar extraction on a truncated payload.

fetch_harn_tmpdir() {
    printf "%s\n" "${TMPDIR:-/tmp}"
}

fetch_harn_is_no_space_error() {
    local text="$1"
    if [[ "${text}" == *ENOSPC* \
        || "${text}" == *"No space left on device"* \
        || "${text}" == *"Disc quota exceeded"* \
        || "${text}" == *"Disk quota exceeded"* ]]; then
        return 0
    fi
    return 1
}

fetch_harn_tmpdir_is_exhausted() {
    local tmpdir
    tmpdir="$(fetch_harn_tmpdir)"
    if ! command -v python3 >/dev/null 2>&1; then
        return 1
    fi
    python3 - "${tmpdir}" <<"PY"
import errno
import os
import sys
import tempfile

directory = sys.argv[1]
try:
    fd, path = tempfile.mkstemp(prefix="burin-fetch-harn-space-probe.", dir=directory)
except OSError as error:
    sys.exit(0 if error.errno == errno.ENOSPC else 1)
try:
    os.write(fd, b"x")
except OSError as error:
    sys.exit(0 if error.errno == errno.ENOSPC else 1)
finally:
    os.close(fd)
    try:
        os.unlink(path)
    except OSError:
        pass
sys.exit(1)
PY
}

fetch_harn_die_tmpdir_exhausted() {
    local tmpdir
    tmpdir="$(fetch_harn_tmpdir)"
    echo "fetch-harn: ENOSPC (No space left on device) writing under TMPDIR=${tmpdir}" >&2
    echo "fetch-harn: refusing retries because the temp volume is full." >&2
    case "${BURIN_HARN_SYNTHETIC_ENOSPC:-}" in
        1|true|TRUE|yes|YES)
            echo "fetch-harn: SYNTHETIC ENOSPC CONTROL — this TMPDIR is a private rehearsal tmpfs, not host disk." >&2
            ;;
    esac
    exit 2
}

fetch_harn_abort_if_no_space() {
    local evidence="${1:-}"
    if fetch_harn_is_no_space_error "${evidence}" || fetch_harn_tmpdir_is_exhausted; then
        fetch_harn_die_tmpdir_exhausted
    fi
}
