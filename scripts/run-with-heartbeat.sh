#!/usr/bin/env bash
# Keep a long, otherwise quiet command visibly alive in CI while preserving its
# real exit status. The command gets its own process group so cancellation also
# reaches grandchildren instead of leaving compilers or test workers behind.
#
# Supervising must not change what the command sees or what CI reads: the
# signal is forwarded unchanged, and the exit status reported is the command's
# own, after it has finished its teardown.

set -uo pipefail

if [ "$#" -lt 2 ]; then
  echo "usage: $0 <interval-seconds> <command> [args...]" >&2
  exit 2
fi

heartbeat_interval="$1"
shift

if ! [[ "$heartbeat_interval" =~ ^[1-9][0-9]*$ ]]; then
  echo "heartbeat: interval must be a positive integer of seconds, got: $heartbeat_interval" >&2
  exit 2
fi

set -m
"$@" &
child_pid=$!
set +m

# Invoked by the signal traps below; ShellCheck cannot resolve trap strings.
# shellcheck disable=SC2329
forward_to_child() {
  # The command under a supervisor must see the signal the supervisor saw. A
  # wrapper that translated every stop into TERM would take away a command's
  # own distinction between them, and a reviewer that writes a partial receipt
  # on interrupt is exactly such a command.
  kill -"$1" "-$child_pid" 2>/dev/null || true
}

trap 'forward_to_child HUP' HUP
trap 'forward_to_child INT' INT
trap 'forward_to_child TERM' TERM

(
  heartbeat_sleep_pid=""
  # Invoked by this subshell's signal traps.
  # shellcheck disable=SC2329
  stop_heartbeat() {
    if [ -n "$heartbeat_sleep_pid" ]; then
      kill "$heartbeat_sleep_pid" 2>/dev/null || true
      wait "$heartbeat_sleep_pid" 2>/dev/null || true
    fi
    exit 0
  }
  trap stop_heartbeat HUP INT TERM

  while kill -0 "$child_pid" 2>/dev/null; do
    sleep "$heartbeat_interval" &
    heartbeat_sleep_pid=$!
    wait "$heartbeat_sleep_pid" || exit 0
    heartbeat_sleep_pid=""
    if kill -0 "$child_pid" 2>/dev/null; then
      echo "heartbeat: command is still running (pid $child_pid)"
    fi
  done
) &
heartbeat_pid=$!

wait "$child_pid"
child_status=$?
if [ "$child_status" -gt 128 ]; then
  # A forwarded signal interrupts this wait and returns 128+signo, which is
  # this shell's interruption, not the command's answer. Wait again so the
  # command finishes its teardown, and keep its real status. A command that
  # genuinely exited on a signal is already reaped, so the second wait fails
  # with 127 and the first status stands.
  wait "$child_pid" 2>/dev/null
  reaped_status=$?
  if [ "$reaped_status" -ne 127 ]; then
    child_status=$reaped_status
  fi
fi

kill "$heartbeat_pid" 2>/dev/null || true
wait "$heartbeat_pid" 2>/dev/null || true
trap - HUP INT TERM

exit "$child_status"
