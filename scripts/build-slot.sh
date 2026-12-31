#!/usr/bin/env bash
# Runs a command in one of this machine's build slots, so that several checkouts
# building at once wait for each other instead of slowing each other down.
#
#	scripts/build-slot.sh cargo build
#
# BURIN_BUILD_SLOTS sets how many builds may run at once (default 2, 0 for no
# limit). CI and machines that cannot lock an open file have no limit.
#
# A slot is a kernel lock on a file held by this script, so it is free as soon
# as the script ends, however it ends. The command does not inherit the lock: a
# background process it leaves behind cannot keep the slot.
set -u

slots="${BURIN_BUILD_SLOTS:-2}"
case "$slots" in
  *[!0-9]*) echo "BURIN_BUILD_SLOTS must be a number, not '$slots'" >&2; exit 2 ;;
esac

# `busy` is the exit status that means another build holds the lock.
if command -v flock >/dev/null; then busy=1; try_lock() { flock -n 9; }; wait_in_line() { flock 8; }
elif command -v lockf >/dev/null; then busy=75; try_lock() { lockf -s -t 0 9 2>/dev/null; }; wait_in_line() { lockf -s 8; }
else slots=0
fi

# Tells the command, and any build it starts, that the wait is over.
held="${BURIN_BUILD_SLOT_HELD:-}"
export BURIN_BUILD_SLOT_HELD=1

folder="${HOME:-}/.burin/build-slots"
if [ "$slots" -eq 0 ] || [ -n "${CI:-}" ] || [ -n "$held" ] || ! mkdir -p "$folder" 2>/dev/null; then
  exec "$@"
fi

# Only the first in line looks for a free slot; the others wait behind it for
# this lock, so a build that has just arrived cannot overtake them.
show_running() {
  echo "Waiting for a build to finish; this machine runs $slots at once. Running now:" >&2
  for slot in $(seq "$slots"); do echo "  $(cat "$folder/slot-$slot.lock" 2>/dev/null)" >&2; done
  echo "To build without waiting, set BURIN_BUILD_SLOTS=0." >&2
}
if : 2>/dev/null >>"$folder/line.lock"; then
  exec 8>>"$folder/line.lock" 9>&8
  try_lock || { [ $? -ne "$busy" ] || { show_running; wait_in_line; }; }
fi

waited=0
while :; do
  for slot in $(seq "$slots"); do
    file="$folder/slot-$slot.lock"
    # A folder that cannot be written, as in a sandbox, must not stop a build.
    if ! : 2>/dev/null >>"$file"; then exec "$@" 8>&-; fi
    exec 9>>"$file"
    try_lock
    locked=$?
    if [ "$locked" -eq 0 ]; then
      command_line="$*"
      echo "process $$, since $(date +%H:%M), in $PWD: ${command_line:0:80}" >"$file"
      exec 8>&-
      "$@" 9>&-
      exit
    elif [ "$locked" -ne "$busy" ]; then
      # An older lockf cannot lock an open file: build without a limit.
      exec "$@" 8>&- 9>&-
    fi
  done
  [ $((waited % 60)) -ne 0 ] || show_running
  sleep 1
  waited=$((waited + 1))
done
