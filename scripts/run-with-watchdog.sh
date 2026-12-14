#!/usr/bin/env bash
# Run a command in its own process group with a hard wall-clock budget.
#
# The first arg is the timeout in seconds; everything after that is the
# command + args. On timeout we SIGTERM the whole process group, wait
# 10 s, then SIGKILL it. This is the cross-platform replacement for
# `timeout(1)` (BSD `timeout` is missing on stock macOS) plus the extra
# escalation needed when a child wedges with `waitUntilExit()` upstream.
#
# Exit codes:
#   - real exit code from the child if it finished in time
#   - 124 on SIGTERM-killed timeout (matches GNU `timeout`)
#   - 137 on SIGKILL escalation
#
# GitHub `timeout-minutes` is the outer cap; this script is the inner cap
# that captures the child exit code and cleans up orphaned subprocess trees
# before the GitHub runner has to tear down the whole job.

set -uo pipefail
umask 077

if [ $# -lt 2 ]; then
  echo "usage: $0 <timeout-seconds> <command> [args...]" >&2
  exit 2
fi

TIMEOUT_SECONDS="$1"
shift

if ! [[ "$TIMEOUT_SECONDS" =~ ^[0-9]+$ ]]; then
  echo "watchdog: timeout must be a positive integer of seconds, got: $TIMEOUT_SECONDS" >&2
  exit 2
fi

# Create private state so the parent can distinguish a fired timeout from a
# command that completed just before the watcher budget.
WATCHDOG_DIR="$(mktemp -d "${TMPDIR:-/tmp}/run-with-watchdog.XXXXXX")" || {
  echo "watchdog: could not create private state directory" >&2
  exit 1
}
WATCHDOG_FIRED="${WATCHDOG_DIR}/fired"
WATCHDOG_CLEANUP_FAILED="${WATCHDOG_DIR}/cleanup-failed"
WATCHDOG_LEADER_FINISHED="${WATCHDOG_DIR}/leader-finished"
WATCHDOG_LEADER_TIMED_OUT="${WATCHDOG_DIR}/leader-timed-out"
cleanup_watchdog_state() {
  rm -rf "$WATCHDOG_DIR"
}
trap cleanup_watchdog_state EXIT

CHILD_PID=
WATCHDOG_PID=
# The child's own process group is out of reach of a signal sent to this
# script, so a cancelled step must forward it. Without this, Actions
# cancellation killed the shell and left xctest and `harn serve` running for
# 13 hours with their cwd in the runner's _work, which the macOS admission
# controller correctly reads as a busy runner (mini-3-w1, 2026-11-09). The
# runner escalates to SIGKILL about 10 s after its SIGINT, so the TERM grace
# here is shorter than the timeout path's.
forward_cancellation() {
  local status="$1"
  trap '' INT TERM HUP
  if [ -n "$CHILD_PID" ]; then
    kill -TERM "-$CHILD_PID" 2>/dev/null || true
    if ! wait_for_process_group_exit 5; then
      kill -KILL "-$CHILD_PID" 2>/dev/null || true
    fi
  fi
  if [ -n "$WATCHDOG_PID" ]; then
    kill "$WATCHDOG_PID" 2>/dev/null || true
  fi
  exit "$status"
}
trap 'forward_cancellation 130' INT
trap 'forward_cancellation 143' TERM
trap 'forward_cancellation 129' HUP

# Run the child in its own process group so we can signal the entire tree
# (xctest spawns harn, harn may spawn its own children).
set -m
"$@" &
CHILD_PID=$!
set +m

process_group_alive() {
  local process_table
  local census_status
  if ! process_table="$(ps -Ao pid=,pgid=,stat= 2>/dev/null)"; then
    return 2
  fi
  printf '%s\n' "$process_table" | awk -v group="$CHILD_PID" -v caller="$$" \
    '{
      if (NF != 3 || $1 !~ /^[0-9]+$/ || $1 < 1 || $2 !~ /^[0-9]+$/ || $2 < 0 || $3 !~ /^[A-Za-z?]/) {
        malformed = 1
        next
      }
      measured++
      if ($2 == group && $3 !~ /^Z/) found = 1
      if ($1 == caller) caller_seen = 1
    }
    END {
      if (malformed || measured == 0 || !caller_seen) exit 2
      exit found ? 0 : 1
    }'
  census_status=$?
  case "$census_status" in
    0 | 1) return "$census_status" ;;
    *) return 2 ;;
  esac
}

# Poll until the group is gone or the wall-clock budget lapses. The budget is
# read from SECONDS rather than counted in iterations: each census forks `ps`
# and `awk`, and on a loaded macOS runner 100 polls of "0.1 s" stretched the
# 10 s grace past 16 s.
wait_for_process_group_exit() {
  local deadline=$((SECONDS + $1))
  local group_state
  while [ "$SECONDS" -lt "$deadline" ]; do
    process_group_alive
    group_state=$?
    if [ "$group_state" -eq 1 ]; then
      return 0
    fi
    sleep 0.1
  done
  process_group_alive
  group_state=$?
  [ "$group_state" -eq 1 ]
}

# Backgrounded watcher: after TIMEOUT_SECONDS, SIGTERM the child's process
# group, then SIGKILL after a 10 s grace. We use the negative PID form
# (-PID) to address the whole process group, matching `setpgid`/`set -m`.
(
  WATCHDOG_SLEEP_PID=
  cleanup_watchdog_sleep() {
    if [ -n "${WATCHDOG_SLEEP_PID:-}" ]; then
      kill "$WATCHDOG_SLEEP_PID" 2>/dev/null || true
      wait "$WATCHDOG_SLEEP_PID" 2>/dev/null || true
    fi
    exit 0
  }
  wait_for_watchdog_sleep() {
    sleep "$1" &
    WATCHDOG_SLEEP_PID=$!
    wait "$WATCHDOG_SLEEP_PID"
    local status=$?
    WATCHDOG_SLEEP_PID=
    return "$status"
  }
  trap cleanup_watchdog_sleep TERM INT

  wait_for_watchdog_sleep "$TIMEOUT_SECONDS" || exit 0
  process_group_alive
  GROUP_STATE=$?
  if [ "$GROUP_STATE" -eq 0 ]; then
    : >"$WATCHDOG_FIRED"
    # A completed leader may leave descendants behind; clean those up without
    # converting its result into a timeout. A still-live owned leader, however,
    # cannot turn a fired timeout into success by trapping TERM and exiting 0.
    if [ ! -e "$WATCHDOG_LEADER_FINISHED" ]; then
      leader_row="$(ps -p "$CHILD_PID" -o ppid=,stat= 2>/dev/null)" || leader_row=
      leader_parent=
      leader_status=
      read -r leader_parent leader_status <<<"$leader_row" || true
      if [[ "$leader_parent" == "$$" && "$leader_status" =~ ^[A-Za-z?] ]]; then
        if [[ "$leader_status" != Z* ]]; then
          : >"$WATCHDOG_LEADER_TIMED_OUT"
        fi
      elif kill -0 "$CHILD_PID" 2>/dev/null; then
        # A live but unreadable or malformed leader is not evidence of success.
        : >"$WATCHDOG_CLEANUP_FAILED"
      fi
    fi
    echo "watchdog: $* exceeded ${TIMEOUT_SECONDS}s — sending SIGTERM to process group $CHILD_PID" >&2
    kill -TERM "-$CHILD_PID" 2>/dev/null || true
    # Grace period for graceful shutdown (Swift test result flush, harn
    # SIGTERM handler, etc.). 10 s matches the upstream HarnVMBridge
    # SIGINT→SIGTERM→SIGKILL escalation budget plus headroom.
    if ! wait_for_process_group_exit 10; then
      process_group_alive
      GROUP_STATE=$?
      if [ "$GROUP_STATE" -eq 0 ]; then
        echo "watchdog: $* still has members 10s after SIGTERM — sending SIGKILL" >&2
        kill -KILL "-$CHILD_PID" 2>/dev/null || true
      fi
      if [ "$GROUP_STATE" -ne 1 ] && ! wait_for_process_group_exit 2; then
        : >"$WATCHDOG_CLEANUP_FAILED"
      fi
    fi
  elif [ "$GROUP_STATE" -eq 2 ]; then
    : >"$WATCHDOG_FIRED"
    : >"$WATCHDOG_CLEANUP_FAILED"
    echo "watchdog: could not measure the owned process group at timeout; leaving it untouched" >&2
  fi
) &
WATCHDOG_PID=$!

# Wait for the child only so its exact exit status remains the command result.
wait "$CHILD_PID"
CHILD_STATUS=$?
: >"$WATCHDOG_LEADER_FINISHED"

# A fired timeout keeps ownership of the process group through TERM grace and
# SIGKILL verification, even when the direct child exits but a descendant
# ignores TERM. Otherwise the child finished before the timeout and the
# sleeping watcher can be stopped without signaling a potentially reused PID.
process_group_alive
GROUP_STATE=$?
if [ -e "$WATCHDOG_FIRED" ] || [ "$GROUP_STATE" -ne 1 ]; then
  wait "$WATCHDOG_PID" || true
elif kill -0 "$WATCHDOG_PID" 2>/dev/null; then
  kill "$WATCHDOG_PID" 2>/dev/null || true
  wait "$WATCHDOG_PID" 2>/dev/null || true
fi

if [ -e "$WATCHDOG_CLEANUP_FAILED" ]; then
  echo "watchdog: could not confirm the owned process group exited after SIGKILL" >&2
  exit 1
fi

# Once the watchdog fired, a child that traps TERM and exits zero did not
# finish within its budget. Preserve the timeout verdict after cleanup.
if [ -e "$WATCHDOG_LEADER_TIMED_OUT" ] && [ "$CHILD_STATUS" -ne 137 ]; then
  echo "watchdog: command exceeded ${TIMEOUT_SECONDS}s" >&2
  exit 124
fi

# Translate signal exits into GNU-`timeout`-compatible status codes so the
# CI step shows a recognisable failure mode instead of an opaque exit-1.
if [ "$CHILD_STATUS" -gt 128 ]; then
  SIGNAL=$((CHILD_STATUS - 128))
  case "$SIGNAL" in
    15) # SIGTERM
      echo "watchdog: command terminated by SIGTERM after ${TIMEOUT_SECONDS}s" >&2
      exit 124
      ;;
    9) # SIGKILL
      echo "watchdog: command terminated by SIGKILL after ${TIMEOUT_SECONDS}s+grace" >&2
      exit 137
      ;;
  esac
fi

exit "$CHILD_STATUS"
