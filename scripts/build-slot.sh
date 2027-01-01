#!/usr/bin/env bash
# Runs a command in one of this machine's build slots, so that several checkouts
# building at once wait for each other instead of slowing each other down.
#
#	scripts/build-slot.sh cargo build
#
# BURIN_BUILD_SLOTS sets how many builds may run at once (default 2, 0 for no
# limit). CI and machines that cannot lock an open file have no limit.
#
# `cargo test` holds a build slot only while it compiles, then runs its tests
# after giving the slot back. Running tests leave most of the machine free, so
# they have a limit of their own: BURIN_TEST_RUNS at once (default 2).
#
# A slot is a kernel lock on a file held by this script, so it is free as soon
# as the script ends, however it ends. The command does not inherit the lock: a
# background process it leaves behind cannot keep the slot.
set -u

slots="${BURIN_BUILD_SLOTS:-2}"
test_runs="${BURIN_TEST_RUNS:-2}"
case "$slots" in
  *[!0-9]*) echo "BURIN_BUILD_SLOTS must be a number, not '$slots'" >&2; exit 2 ;;
esac
case "$test_runs" in
  *[!0-9]* | 0) echo "BURIN_TEST_RUNS must be a number above 0, not '$test_runs'" >&2; exit 2 ;;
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

show_running() {
  if [ "$kind" = slot ]; then
    echo "Waiting for a build to finish; this machine runs $count at once. Running now:" >&2
  else
    echo "Compiled. Waiting for a test run to finish; this machine runs $count at once. Running now:" >&2
  fi
  for number in $(seq "$count"); do echo "  $(cat "$folder/$kind-$number.lock" 2>/dev/null)" >&2; done
  [ "$kind" != slot ] || echo "To build without waiting, set BURIN_BUILD_SLOTS=0." >&2
}

# Runs a command while holding one of `count` locks called `kind`.
run_with() {
  kind="$1" count="$2"
  shift 2
  line="$folder/line.lock"
  [ "$kind" = slot ] || line="$folder/$kind-line.lock"

  # Only the first in line looks for a free lock; the others wait behind it for
  # this one, so a command that has just arrived cannot overtake them.
  if : 2>/dev/null >>"$line"; then
    exec 8>>"$line" 9>&8
    try_lock || { [ $? -ne "$busy" ] || { show_running; wait_in_line; }; }
  fi

  waited=0
  while :; do
    for number in $(seq "$count"); do
      file="$folder/$kind-$number.lock"
      # A folder that cannot be written, as in a sandbox, must not stop a build.
      if ! : 2>/dev/null >>"$file"; then "$@" 8>&-; return; fi
      exec 9>>"$file"
      try_lock
      locked=$?
      if [ "$locked" -eq 0 ]; then
        command_line="$*"
        echo "process $$, since $(date +%H:%M), in $PWD: ${command_line:0:80}" >"$file"
        exec 8>&-
        "$@" 9>&-
        status=$?
        exec 9>&-
        return "$status"
      elif [ "$locked" -ne "$busy" ]; then
        # An older lockf cannot lock an open file: build without a limit.
        "$@" 8>&- 9>&-
        return
      fi
    done
    [ $((waited % 60)) -ne 0 ] || show_running
    sleep 1
    waited=$((waited + 1))
  done
}

# Only the tests run without the person's keys; compiling keeps the usual home.
wrapper=()
case "${1:-}" in */without-real-keys.sh) wrapper=("$1"); shift ;; esac

runs_tests=
if [ "${1:-} ${2:-}" = "cargo test" ]; then
  runs_tests=1
  for word in "$@"; do
    case "$word" in
      --) break ;;
      --no-run | --help | -h) runs_tests= ;;
    esac
  done
fi

if [ -z "$runs_tests" ]; then
  run_with slot "$slots" ${wrapper[@]+"${wrapper[@]}"} "$@"
else
  run_with slot "$slots" cargo test --no-run "${@:3}" &&
    run_with test "$test_runs" ${wrapper[@]+"${wrapper[@]}"} "$@"
fi
