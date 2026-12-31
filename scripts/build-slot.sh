#!/usr/bin/env bash
# Runs a command in one of this machine's build slots, so that several checkouts
# building at once wait for each other instead of slowing each other down.
#
#	scripts/build-slot.sh cargo build
#
# BURIN_BUILD_SLOTS sets how many builds may run at once (default 2, 0 for no
# limit). CI and machines without a file-lock tool have no limit.
#
# A slot is a kernel lock on a file held by this script, so it is free as soon
# as the script ends, however it ends. The command does not inherit the lock: a
# background process it leaves behind cannot keep the slot.
set -u

slots="${BURIN_BUILD_SLOTS:-2}"
case "$slots" in
  *[!0-9]*) echo "BURIN_BUILD_SLOTS must be a number, not '$slots'" >&2; exit 2 ;;
esac

if command -v flock >/dev/null; then try_lock() { flock -n 9; }
elif command -v lockf >/dev/null; then try_lock() { lockf -s -t 0 9; }
else slots=0
fi

folder="${HOME:-}/.burin/build-slots"
if [ "$slots" -eq 0 ] || [ -n "${CI:-}" ] || [ -n "${BURIN_BUILD_SLOT_HELD:-}" ] || ! mkdir -p "$folder" 2>/dev/null; then
  exec "$@"
fi

waited=0
while :; do
  for slot in $(seq "$slots"); do
    file="$folder/slot-$slot.lock"
    # A folder that cannot be written, as in a sandbox, must not stop a build.
    if ! : 2>/dev/null >>"$file"; then exec "$@"; fi
    exec 9>>"$file"
    if try_lock; then
      command_line="$*"
      echo "process $$, since $(date +%H:%M), in $PWD: ${command_line:0:80}" >"$file"
      BURIN_BUILD_SLOT_HELD=1 "$@" 9>&-
      exit
    fi
  done
  if [ $((waited % 60)) -eq 0 ]; then
    echo "Waiting for a build to finish; this machine runs $slots at once. Running now:" >&2
    for slot in $(seq "$slots"); do echo "  $(cat "$folder/slot-$slot.lock")" >&2; done
    echo "To build without waiting, set BURIN_BUILD_SLOTS=0." >&2
  fi
  sleep 1
  waited=$((waited + 1))
done
