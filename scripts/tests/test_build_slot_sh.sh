#!/usr/bin/env bash
set -euo pipefail

# Falsifiers for the machine-wide build slot.
#
# Each claim is paired with a negative control, because every one of them can
# pass vacuously: a queue that never queues looks exactly like a queue nobody
# had to wait in, and a reclaim that fires on every slot looks exactly like a
# reclaim that fired on the right one.

repo_root="$(cd "$(dirname "$0")/../.." && pwd)"
slot_script="$repo_root/scripts/build-slot.sh"
tmp_dir="$(mktemp -d)"
holder_pids=()

# Kill a background job without the shell announcing "Killed: 9" on the next
# statement. These kills are the point of several cases, and their notices
# would read as failures in a log someone is scanning for one.
kill_quietly() {
  kill -KILL "$1" 2>/dev/null || true
  wait "$1" 2>/dev/null || true
  disown "$1" 2>/dev/null || true
}

cleanup() {
  local pid
  for pid in ${holder_pids[@]+"${holder_pids[@]}"}; do
    kill_quietly "$pid"
  done
  rm -rf "$tmp_dir"
}
trap cleanup EXIT

failures=0

fail() {
  echo "FAIL: $*" >&2
  failures=$((failures + 1))
}

pass() {
  echo "ok: $*"
}

# A slot root per case, so one case cannot inherit another's state.
new_root() {
  local root
  root="$tmp_dir/root.$1"
  mkdir -p "$root"
  printf '%s\n' "$root"
}

held_slot_count() {
  local root="$1" count=0 dir
  for dir in "$root"/slot-*; do
    [[ -d "$dir" ]] && count=$((count + 1))
  done
  printf '%s\n' "$count"
}

# Start a background holder that keeps its slot for `seconds`, and wait until
# it is actually holding before returning. Returning early would let a later
# assertion race the holder rather than measure it.
start_holder() {
  local root="$1" label="$2" seconds="$3" pid waited=0
  BURIN_BUILD_SLOT_ROOT="$root" \
    BURIN_BUILD_SLOTS="${BURIN_BUILD_SLOTS:-2}" \
    BURIN_BUILD_SLOT_POLL_SECONDS=1 \
    CI='' BURIN_BUILD_SLOT_HELD='' BURIN_BUILD_SLOT_DISABLED='' \
    BURIN_EVAL_LOCAL_LOCK_HELD='' \
    "$slot_script" --label "$label" -- sleep "$seconds" &
  pid=$!
  holder_pids+=("$pid")
  while ! grep -qs "^label=$label\$" "$root"/slot-*/holder 2>/dev/null; do
    waited=$((waited + 1))
    if [[ "$waited" -gt 100 ]]; then
      fail "holder '$label' never took a slot under $root"
      return 1
    fi
    sleep 0.1
  done
  printf '%s\n' "$pid"
}

# A build waits for a slot indefinitely by design, which is the right behavior
# for a queue and the wrong one for a test: a regression that stops slots ever
# being released would hang this suite instead of failing it, and a hung job is
# attributed as infrastructure rather than as the break it is. Every wait here
# is bounded, and exceeding the bound is a failure with a name.
run_waiter() {
  local root="$1" slots="$2" label="$3" log="$4" deadline="${5:-30}"
  local waiter_pid watchdog_pid status=0
  BURIN_BUILD_SLOT_ROOT="$root" \
    BURIN_BUILD_SLOTS="$slots" \
    BURIN_BUILD_SLOT_POLL_SECONDS=1 \
    CI='' BURIN_BUILD_SLOT_HELD='' BURIN_BUILD_SLOT_DISABLED='' \
    BURIN_EVAL_LOCAL_LOCK_HELD='' \
    "$slot_script" --label "$label" -- true >"$log.out" 2>"$log" &
  waiter_pid=$!
  (
    sleep "$deadline"
    kill -KILL "$waiter_pid" 2>/dev/null || true
  ) &
  watchdog_pid=$!
  wait "$waiter_pid" 2>/dev/null || status=$?
  kill_quietly "$watchdog_pid"
  if [[ "$status" -ne 0 ]]; then
    fail "the build labelled '$label' never acquired a slot within ${deadline}s"
    cat "$log" >&2
  fi
  # Always 0: the failure is already recorded, and the caller runs under
  # `set -e`, where a non-zero return here would end the suite at the first
  # break instead of reporting every one of them.
  return 0
}

# ---------------------------------------------------------------------------
# 1. Two holders serialize a third, and the third says what it is waiting on.
# ---------------------------------------------------------------------------
root="$(new_root serialize)"
start_holder "$root" 'holder-a' 4 >/dev/null
start_holder "$root" 'holder-b' 4 >/dev/null

if [[ "$(held_slot_count "$root")" -ne 2 ]]; then
  fail "expected both slots held before the third build starts"
fi

waiter_log="$tmp_dir/waiter.err"
started="$(date +%s)"
run_waiter "$root" 2 'third-build' "$waiter_log"
elapsed="$(($(date +%s) - started))"

if ! grep -q 'waiting for one of 2 build slots' "$waiter_log"; then
  fail "the third build did not report that it was waiting"
  cat "$waiter_log" >&2
else
  pass "the third build reported waiting on two slots"
fi

if ! grep -q "slot 0 held by holder-a (pid [0-9]*, held [0-9]*s, in /.*)" "$waiter_log" \
  && ! grep -q "slot 1 held by holder-a (pid [0-9]*, held [0-9]*s, in /.*)" "$waiter_log"; then
  fail "the wait line did not name the holder it was waiting on, how long, and where"
  cat "$waiter_log" >&2
else
  pass "the wait line named a holder, its pid, how long it had held, and its directory"
fi

if ! grep -q "acquired slot [01] of 2 after [0-9]*s" "$waiter_log"; then
  fail "the third build did not report the wait it actually paid"
  cat "$waiter_log" >&2
else
  pass "the third build reported the wait it paid"
fi

if [[ "$elapsed" -lt 2 ]]; then
  fail "the third build returned in ${elapsed}s, so it did not serialize behind the holders"
else
  pass "the third build serialized behind two holders (${elapsed}s)"
fi

# NEGATIVE CONTROL for case 1: the same two holders and the same third build,
# with three slots. If this also waits, the wait above proves nothing about
# the slot count.
root="$(new_root serialize_control)"
start_holder "$root" 'ctl-a' 4 >/dev/null
start_holder "$root" 'ctl-b' 4 >/dev/null
control_log="$tmp_dir/control.err"
started="$(date +%s)"
run_waiter "$root" 3 'third-control' "$control_log"
elapsed="$(($(date +%s) - started))"
if grep -q 'waiting for one of' "$control_log"; then
  fail "negative control waited even though a third slot was free"
  cat "$control_log" >&2
elif [[ "$elapsed" -ge 2 ]]; then
  fail "negative control took ${elapsed}s with a free slot"
else
  pass "negative control: a free third slot is taken without waiting"
fi

# ---------------------------------------------------------------------------
# 2. A slot whose holder is gone is reclaimed.
# ---------------------------------------------------------------------------
root="$(new_root reclaim)"
dead_pid_holder="$(bash -c 'echo $$')"
# `dead_pid_holder` exited before this line ran. Its number may be reused
# later, which is the case the start-time fingerprint exists for; here the
# recorded fingerprint is deliberately one no live process can match.
mkdir -p "$root/slot-0" "$root/slot-1"
cat > "$root/slot-0/holder" <<EOF
pid=$dead_pid_holder
start=Thu Jan  1 00:00:00 1970
epoch=0
label=killed-lane
cwd=$tmp_dir
EOF
cp "$root/slot-0/holder" "$root/slot-1/holder"

reclaim_log="$tmp_dir/reclaim.err"
started="$(date +%s)"
run_waiter "$root" 2 'after-death' "$reclaim_log"
elapsed="$(($(date +%s) - started))"

if ! grep -q 'reclaimed slot [01] from a holder that is gone' "$reclaim_log"; then
  fail "a slot held by a process that is gone was not reclaimed"
  cat "$reclaim_log" >&2
else
  pass "a dead holder's slot was reclaimed"
fi
if [[ "$elapsed" -ge 3 ]]; then
  fail "the reclaim took ${elapsed}s, so it waited for a holder that no longer exists"
else
  pass "the reclaim did not wait on a holder that no longer exists (${elapsed}s)"
fi

# NEGATIVE CONTROL for case 2: the identical slot layout with a LIVE holder is
# NOT reclaimed. Without this, a reclaim that fires unconditionally passes.
root="$(new_root reclaim_control)"
sleep 6 &
live_pid=$!
holder_pids+=("$live_pid")
live_start="$(ps -o lstart= -p "$live_pid" | tr -s '[:space:]' ' ' | sed 's/^ //;s/ $//')"
mkdir -p "$root/slot-0" "$root/slot-1"
cat > "$root/slot-0/holder" <<EOF
pid=$live_pid
start=$live_start
epoch=$(date +%s)
label=live-lane
cwd=$tmp_dir
EOF
cp "$root/slot-0/holder" "$root/slot-1/holder"

live_log="$tmp_dir/live.err"
BURIN_BUILD_SLOT_ROOT="$root" BURIN_BUILD_SLOTS=2 BURIN_BUILD_SLOT_POLL_SECONDS=1 \
  CI='' BURIN_BUILD_SLOT_HELD='' BURIN_BUILD_SLOT_DISABLED='' BURIN_EVAL_LOCAL_LOCK_HELD='' \
  "$slot_script" --label 'against-live' -- true >/dev/null 2>"$live_log" &
against_live_pid=$!
holder_pids+=("$against_live_pid")
sleep 3
if grep -q 'reclaimed slot' "$live_log"; then
  fail "negative control reclaimed a slot whose holder is still running"
  cat "$live_log" >&2
elif ! grep -q 'waiting for one of 2 build slots' "$live_log"; then
  fail "negative control neither reclaimed nor waited"
  cat "$live_log" >&2
else
  pass "negative control: a live holder's slot is waited on, not reclaimed"
fi
kill_quietly "$against_live_pid"
kill_quietly "$live_pid"

# ---------------------------------------------------------------------------
# 3. A reused pid does not impersonate the dead holder.
# ---------------------------------------------------------------------------
# The holder record names a process that IS alive, but with a start time that
# is not its own. That is exactly what pid reuse looks like from here, and it
# has to read as death.
root="$(new_root pid_reuse)"
sleep 6 &
reuse_pid=$!
holder_pids+=("$reuse_pid")
mkdir -p "$root/slot-0" "$root/slot-1"
cat > "$root/slot-0/holder" <<EOF
pid=$reuse_pid
start=Thu Jan  1 00:00:00 1970
epoch=0
label=recycled-pid
cwd=$tmp_dir
EOF
cp "$root/slot-0/holder" "$root/slot-1/holder"

reuse_log="$tmp_dir/reuse.err"
run_waiter "$root" 2 'after-reuse' "$reuse_log"
if ! grep -q 'reclaimed slot [01] from a holder that is gone' "$reuse_log"; then
  fail "a live process with a different start time was mistaken for the recorded holder"
  cat "$reuse_log" >&2
else
  pass "a recycled pid does not keep a dead holder's slot"
fi
kill_quietly "$reuse_pid"

# ---------------------------------------------------------------------------
# 4. A normal exit releases the slot.
# ---------------------------------------------------------------------------
root="$(new_root release)"
BURIN_BUILD_SLOT_ROOT="$root" BURIN_BUILD_SLOTS=2 BURIN_BUILD_SLOT_POLL_SECONDS=1 \
  CI='' BURIN_BUILD_SLOT_HELD='' BURIN_BUILD_SLOT_DISABLED='' BURIN_EVAL_LOCAL_LOCK_HELD='' \
  "$slot_script" --label 'brief' -- true >/dev/null 2>&1
if [[ "$(held_slot_count "$root")" -ne 0 ]]; then
  fail "a build that finished normally left its slot behind"
else
  pass "a build that finished normally released its slot"
fi

# NEGATIVE CONTROL for case 4: a build that is still running does hold one,
# so the emptiness above is a release and not a slot that was never taken.
root="$(new_root release_control)"
start_holder "$root" 'still-running' 4 >/dev/null
if [[ "$(held_slot_count "$root")" -ne 1 ]]; then
  fail "negative control: a running build did not hold a slot"
else
  pass "negative control: a running build holds exactly one slot"
fi

# ---------------------------------------------------------------------------
# 5. Exemptions skip the queue entirely.
# ---------------------------------------------------------------------------
for exemption in CI=true BURIN_BUILD_SLOT_DISABLED=1 BURIN_EVAL_LOCAL_LOCK_HELD=1; do
  root="$(new_root "exempt.${exemption%%=*}")"
  env CI='' RUNNER_ENVIRONMENT=github-hosted RUNNER_OS=macOS "$exemption" BURIN_BUILD_SLOT_ROOT="$root" BURIN_BUILD_SLOTS=1 \
    BURIN_BUILD_SLOT_POLL_SECONDS=1 BURIN_BUILD_SLOT_HELD='' \
    "$slot_script" --label 'exempt' -- true >/dev/null 2>&1
  if [[ "$(held_slot_count "$root")" -ne 0 ]]; then
    fail "$exemption still queued for a slot"
  else
    pass "$exemption skips the queue"
  fi
done

# An inherited marker is only reentrant when this process actually descends
# from the live holder of the named machine slot.
root="$(new_root nested_identity)"
if env CI=true RUNNER_ENVIRONMENT=self-hosted RUNNER_OS=macOS BURIN_BUILD_SLOT_DISABLED='' \
  BURIN_BUILD_SLOT_ROOT="$root" BURIN_BUILD_SLOTS=1 BURIN_BUILD_SLOT_HELD='' \
  "$slot_script" --label outer -- "$slot_script" --label inner -- touch "$tmp_dir/nested-ran" \
  && [[ -f "$tmp_dir/nested-ran" ]]; then
  pass "a genuine nested build reuses its ancestor's slot"
else
  fail "a genuine nested build could not authenticate its ancestor's slot"
fi
if env CI=true RUNNER_ENVIRONMENT=self-hosted RUNNER_OS=macOS BURIN_BUILD_SLOT_ROOT="$root" \
  BURIN_BUILD_SLOT_HELD=1 BURIN_BUILD_SLOT_DIR='' "$slot_script" -- touch "$tmp_dir/forged-ran" 2>/dev/null \
  || [[ -e "$tmp_dir/forged-ran" ]]; then
  fail "a forged marker without a slot dispatched a build"
else
  pass "a forged marker without a slot is refused"
fi
root="$(new_root foreign_identity)"
BURIN_BUILD_SLOTS=1 start_holder "$root" 'foreign-holder' 6 >/dev/null
if env CI=true RUNNER_ENVIRONMENT=self-hosted RUNNER_OS=macOS BURIN_BUILD_SLOT_ROOT="$root" \
  BURIN_BUILD_SLOT_HELD=1 BURIN_BUILD_SLOT_DIR="$root/slot-0" "$slot_script" -- touch "$tmp_dir/foreign-ran" 2>/dev/null \
  || [[ -e "$tmp_dir/foreign-ran" ]]; then
  fail "a live unrelated holder authenticated a forged marker"
else
  pass "a live unrelated holder cannot authenticate a nested build"
fi
stale_root="$(new_root stale_identity)"
cat > "$tmp_dir/stale-nested.sh" <<'EOF'
#!/usr/bin/env bash
set -eu
sed 's/"birth":\[[^]]*\]/"birth":[0,0]/' "$BURIN_BUILD_SLOT_DIR/holder" > "$BURIN_BUILD_SLOT_DIR/altered"
mv "$BURIN_BUILD_SLOT_DIR/altered" "$BURIN_BUILD_SLOT_DIR/holder"
if "$SLOT_TEST_SCRIPT" -- touch "$SLOT_TEST_MARKER" 2>/dev/null; then exit 1; fi
[[ ! -e "$SLOT_TEST_MARKER" ]]
EOF
if env CI=true RUNNER_ENVIRONMENT=self-hosted RUNNER_OS=macOS BURIN_BUILD_SLOT_DISABLED='' \
  BURIN_BUILD_SLOT_ROOT="$stale_root" BURIN_BUILD_SLOTS=1 BURIN_BUILD_SLOT_HELD='' \
  SLOT_TEST_SCRIPT="$slot_script" SLOT_TEST_MARKER="$tmp_dir/stale-ran" \
  "$slot_script" -- bash "$tmp_dir/stale-nested.sh"; then
  pass "a reused holder identity is refused even when its PID is an ancestor"
else
  fail "a reused holder identity authenticated a nested marker"
fi

# Owned Mac CI and local work must contend for the same real host slot. The
# hosted and Linux cases use CI's separate capacity owner and remain exempt.
root="$(new_root owned_mac_ci)"
BURIN_BUILD_SLOTS=1 start_holder "$root" 'local-holder' 6 >/dev/null
for spec in 'github-hosted macOS' 'self-hosted Linux'; do
  read -r runner platform <<< "$spec"
  if ! env CI=true RUNNER_ENVIRONMENT="$runner" RUNNER_OS="$platform" BURIN_BUILD_SLOT_DISABLED='' BURIN_EVAL_LOCAL_LOCK_HELD='' BURIN_BUILD_SLOT_ROOT="$root" \
    BURIN_BUILD_SLOTS=1 BURIN_BUILD_SLOT_HELD='' "$slot_script" --label exempt-ci -- true; then
    fail "$runner $platform CI did not retain its capacity exemption"
  fi
done
for spec in 'unknown macOS' 'self-hosted missing' 'self-hosted unexpected'; do
  read -r runner platform <<< "$spec"
  [[ "$platform" != missing ]] || platform=''
  if env CI=true RUNNER_ENVIRONMENT="$runner" RUNNER_OS="$platform" BURIN_BUILD_SLOT_DISABLED='' BURIN_EVAL_LOCAL_LOCK_HELD='' BURIN_BUILD_SLOT_ROOT="$root" \
    BURIN_BUILD_SLOTS=1 BURIN_BUILD_SLOT_HELD='' "$slot_script" --label unknown-ci -- true 2>"$tmp_dir/unknown-ci.err"; then
    fail "unmeasured $runner $platform CI acquired an exemption"
  elif ! grep -q 'unmeasured' "$tmp_dir/unknown-ci.err"; then
    fail "unmeasured CI refused without naming the missing measurement"
  fi
done
if env CI=true RUNNER_ENVIRONMENT=self-hosted RUNNER_OS=macOS BURIN_BUILD_SLOT_DISABLED=1 \
  BURIN_BUILD_SLOT_ROOT="$root" BURIN_BUILD_SLOT_HELD='' "$slot_script" --label disabled-ci -- true 2>"$tmp_dir/disabled-ci.err"; then
  fail "owned Mac CI disabled the shared slot"
elif ! grep -q 'cannot disable' "$tmp_dir/disabled-ci.err"; then
  fail "owned Mac CI refusal did not name the disabled slot"
fi
owned_log="$tmp_dir/owned-mac-ci.err"
env CI=true RUNNER_ENVIRONMENT=self-hosted RUNNER_OS=macOS BURIN_BUILD_SLOT_DISABLED='' BURIN_EVAL_LOCAL_LOCK_HELD='' BURIN_BUILD_SLOT_ROOT="$root" \
  BURIN_BUILD_SLOTS=1 BURIN_BUILD_SLOT_POLL_SECONDS=1 BURIN_BUILD_SLOT_HELD='' \
  "$slot_script" --label owned-mac-ci -- true >/dev/null 2>"$owned_log" &
owned_pid=$!
holder_pids+=("$owned_pid")
sleep 2
if ! kill -0 "$owned_pid" 2>/dev/null || ! grep -q 'waiting for one of 1 build slots' "$owned_log"; then
  fail "owned Mac CI did not wait behind the measured local holder"
  cat "$owned_log" >&2
elif ! wait "$owned_pid"; then
  fail "owned Mac CI did not acquire the released slot"
else
  pass "owned Mac CI waited for and acquired the shared slot"
fi

# NEGATIVE CONTROL for case 5: with one slot already held and NO exemption, the
# same command blocks. Otherwise "did not queue" is indistinguishable from
# "there was nothing to queue behind".
root="$(new_root exempt_control)"
BURIN_BUILD_SLOTS=1 start_holder "$root" 'sole-holder' 4 >/dev/null
blocked_log="$tmp_dir/blocked.err"
BURIN_BUILD_SLOT_ROOT="$root" BURIN_BUILD_SLOTS=1 BURIN_BUILD_SLOT_POLL_SECONDS=1 \
  CI='' BURIN_BUILD_SLOT_HELD='' BURIN_BUILD_SLOT_DISABLED='' BURIN_EVAL_LOCAL_LOCK_HELD='' \
  "$slot_script" --label 'not-exempt' -- true >/dev/null 2>"$blocked_log" &
blocked_pid=$!
holder_pids+=("$blocked_pid")
sleep 2
if ! kill -0 "$blocked_pid" 2>/dev/null; then
  fail "negative control: an unexempt build did not block behind the only slot"
  cat "$blocked_log" >&2
else
  pass "negative control: an unexempt build blocks behind the only slot"
fi
kill_quietly "$blocked_pid"

# An explicit eval opt-in must override the implicit local-meter exemption.
root="$(new_root eval_override)"
BURIN_BUILD_SLOTS=1 start_holder "$root" 'eval-sole-holder' 4 >/dev/null
BURIN_BUILD_SLOT_ROOT="$root" BURIN_BUILD_SLOTS=1 BURIN_BUILD_SLOT_POLL_SECONDS=1 \
  CI='' BURIN_BUILD_SLOT_HELD='' BURIN_BUILD_SLOT_DISABLED=0 BURIN_EVAL_LOCAL_LOCK_HELD=1 \
  "$slot_script" --label 'eval-opt-in' -- true >/dev/null 2>"$tmp_dir/eval-override.err" &
eval_override_pid=$!
holder_pids+=("$eval_override_pid")
sleep 2
if ! kill -0 "$eval_override_pid" 2>/dev/null; then
  fail "explicit eval opt-in bypassed the held build slot"
else
  pass "explicit eval opt-in waits despite holding the local meter lock"
fi
kill_quietly "$eval_override_pid"

# ---------------------------------------------------------------------------
# 6. A real holder killed outright does not keep the machine queued.
# ---------------------------------------------------------------------------
# Cases 2 and 3 write the holder record by hand, which proves the reclaim rule
# but not that a genuinely killed build produces a record the rule recognizes.
# This one kills an actual slot holder with a signal it cannot trap.
root="$(new_root sigkill)"
BURIN_BUILD_SLOTS=1 start_holder "$root" 'doomed-lane' 60 >/dev/null
doomed_pid="${holder_pids[${#holder_pids[@]} - 1]}"
if [[ "$(held_slot_count "$root")" -ne 1 ]]; then
  fail "the doomed holder never took the only slot"
fi
kill_quietly "$doomed_pid"
if [[ "$(held_slot_count "$root")" -ne 1 ]]; then
  fail "SIGKILL somehow released the slot, so this case cannot test the reclaim"
fi

sigkill_log="$tmp_dir/sigkill.err"
started="$(date +%s)"
run_waiter "$root" 1 'after-sigkill' "$sigkill_log"
elapsed="$(($(date +%s) - started))"
if ! grep -q 'reclaimed slot 0 from a holder that is gone' "$sigkill_log"; then
  fail "the only slot stayed held by a build that was killed with SIGKILL"
  cat "$sigkill_log" >&2
elif [[ "$elapsed" -ge 5 ]]; then
  fail "reclaiming a SIGKILLed holder's slot took ${elapsed}s"
else
  pass "a SIGKILLed holder's slot is reclaimed by the next build (${elapsed}s)"
fi

# ---------------------------------------------------------------------------
# 7. A slot whose holder record never landed is not held forever.
# ---------------------------------------------------------------------------
# The record is written microseconds after the directory, and a slot in that
# window must read as held or two builds would take it. But if the write never
# lands, nothing identifies the holder and the slot is unreclaimable. An aged
# record-less slot is therefore taken back.
root="$(new_root orphan)"
mkdir -p "$root/slot-0"
touch -t 202001010000 "$root/slot-0"
orphan_log="$tmp_dir/orphan.err"
BURIN_BUILD_SLOT_ORPHAN_MINUTES=1 run_waiter "$root" 1 'after-orphan' "$orphan_log"
if ! grep -q 'reclaimed slot 0 from a holder that is gone' "$orphan_log"; then
  fail "an aged slot with no holder record was never reclaimed"
  cat "$orphan_log" >&2
else
  pass "an aged slot with no holder record is reclaimed"
fi

# NEGATIVE CONTROL for case 7: a FRESH record-less slot is still held. Without
# this arm the reclaim above would also fire inside the write window and hand
# one slot to two builds, which is the thing the window exists to prevent.
root="$(new_root orphan_control)"
mkdir -p "$root/slot-0"
fresh_log="$tmp_dir/fresh.err"
BURIN_BUILD_SLOT_ROOT="$root" BURIN_BUILD_SLOTS=1 BURIN_BUILD_SLOT_POLL_SECONDS=1 \
  BURIN_BUILD_SLOT_ORPHAN_MINUTES=60 \
  CI='' BURIN_BUILD_SLOT_HELD='' BURIN_BUILD_SLOT_DISABLED='' BURIN_EVAL_LOCAL_LOCK_HELD='' \
  "$slot_script" --label 'against-fresh' -- true >/dev/null 2>"$fresh_log" &
fresh_pid=$!
holder_pids+=("$fresh_pid")
sleep 3
if grep -q 'reclaimed slot' "$fresh_log"; then
  fail "negative control reclaimed a slot inside its holder-record write window"
  cat "$fresh_log" >&2
elif ! kill -0 "$fresh_pid" 2>/dev/null; then
  fail "negative control did not block on a fresh record-less slot"
  cat "$fresh_log" >&2
else
  pass "negative control: a fresh record-less slot is still held"
fi
kill_quietly "$fresh_pid"

# ---------------------------------------------------------------------------
# 8. A misconfigured slot count is refused, not read as "unlimited".
# ---------------------------------------------------------------------------
root="$(new_root bad_count)"
bad_log="$tmp_dir/bad.err"
bad_marker="$tmp_dir/bad-count-ran"
if BURIN_BUILD_SLOT_ROOT="$root" BURIN_BUILD_SLOTS=none BURIN_BUILD_SLOT_HELD='' \
  CI='' BURIN_BUILD_SLOT_DISABLED='' BURIN_EVAL_LOCAL_LOCK_HELD='' \
  "$slot_script" --label 'bad-count' -- touch "$bad_marker" >/dev/null 2>"$bad_log"; then
  fail "a non-numeric slot count returned success"
fi
if [[ -e "$bad_marker" ]]; then
  fail "a non-numeric slot count ran the build without a slot"
fi
if ! grep -q 'BURIN_BUILD_SLOTS must be a positive integer' "$bad_log"; then
  fail "a non-numeric slot count was accepted silently"
  cat "$bad_log" >&2
else
  pass "a non-numeric slot count is diagnosed"
fi

# A root that cannot be created must also prevent command dispatch.
root="$tmp_dir/not-a-directory"
printf blocker > "$root"
bad_marker="$tmp_dir/bad-root-ran"
if BURIN_BUILD_SLOT_ROOT="$root/child" BURIN_BUILD_SLOTS=1 BURIN_BUILD_SLOT_HELD='' \
  CI='' BURIN_BUILD_SLOT_DISABLED='' BURIN_EVAL_LOCAL_LOCK_HELD='' \
  "$slot_script" --label 'bad-root' -- touch "$bad_marker" > /dev/null 2>"$bad_log"; then
  fail "an unusable slot root returned success"
fi
if [[ -e "$bad_marker" ]]; then
  fail "an unusable slot root ran the build without a slot"
fi
if ! grep -q 'cannot create' "$bad_log"; then
  fail "an unusable slot root was not diagnosed"
fi

# A root that exists but cannot be written, as under an agent sandbox that does
# not grant it, must refuse promptly rather than wait on slots nobody holds
# (bc#9362). The watchdog turns the old behavior, an endless wait, into a named
# failure instead of a hung suite.
root="$(new_root unwritable)"
chmod a-w "$root"
denied_log="$tmp_dir/denied.err"
denied_marker="$tmp_dir/denied-ran"
started="$(date +%s)"
BURIN_BUILD_SLOT_ROOT="$root" BURIN_BUILD_SLOTS=2 BURIN_BUILD_SLOT_POLL_SECONDS=1 \
  BURIN_BUILD_SLOT_HELD='' CI='' BURIN_BUILD_SLOT_DISABLED='' BURIN_EVAL_LOCAL_LOCK_HELD='' \
  "$slot_script" --label 'denied' -- touch "$denied_marker" >/dev/null 2>"$denied_log" &
denied_pid=$!
( sleep 20; kill -KILL "$denied_pid" 2>/dev/null || true ) &
denied_watchdog=$!
denied_status=0
wait "$denied_pid" 2>/dev/null || denied_status=$?
kill_quietly "$denied_watchdog"
elapsed="$(($(date +%s) - started))"
chmod u+w "$root"
if [[ "$denied_status" -eq 0 ]]; then
  fail "an unwritable slot root returned success"
elif [[ -e "$denied_marker" ]]; then
  fail "an unwritable slot root ran the build without a slot"
elif [[ "$elapsed" -ge 10 ]]; then
  fail "an unwritable slot root took ${elapsed}s to refuse, so it waited on slots nobody holds"
# The script names the physical path, so /var and /private/var both match.
elif ! grep -q "cannot register FIFO admission under .*/root.unwritable; root not writable" "$denied_log"; then
  fail "an unwritable slot root was not diagnosed by name"
  cat "$denied_log" >&2
else
  pass "an unwritable slot root refuses in ${elapsed}s and names the root"
fi

# A sourced dispatcher may change directory while holding the slot.
relative_case="$(new_root relative_cleanup)"
if ! (
  cd "$relative_case"
  export BURIN_BUILD_SLOT_ROOT=slots BURIN_BUILD_SLOTS=1
  export CI='' BURIN_BUILD_SLOT_HELD='' BURIN_BUILD_SLOT_DISABLED=0
  export BURIN_EVAL_LOCAL_LOCK_HELD=''
  source "$slot_script"
  build_slot_acquire relative-cleanup
  [[ -f slots/slot-0/holder ]] || exit 1
  mkdir next
  cd next
); then
  fail "relative root did not acquire a real slot"
elif [[ "$(held_slot_count "$relative_case/slots")" -ne 0 ]]; then
  fail "relative root leaked its slot after changing directory"
else
  pass "relative root releases its slot after changing directory"
fi

# FIFO is ordered by completed registration, not polling frequency. Keep the
# oldest waiter asleep while a younger waiter repeatedly observes a free slot.
fifo_worker="$repo_root/scripts/tests/fixtures/build-slot-worker.py"
wait_for_file() {
  local path="$1" attempt
  for ((attempt = 0; attempt < 200; attempt++)); do
    [[ ! -e "$path" ]] || return 0
    sleep 0.05
  done
  fail "fixture condition never arrived: $path"
  return 1
}

wait_for_queued_label() {
  local root="$1" label="$2" attempt
  for ((attempt = 0; attempt < 200; attempt++)); do
    if grep -qs "^label=${label}$" "$root"/.queue/[0-9]*/holder 2>/dev/null; then return 0; fi
    sleep 0.05
  done
  fail "waiter ${label} never registered"
  return 1
}

start_fifo_worker() {
  local root="$1" label="$2" poll="$3" gate="$4"
  mkdir -p "$root/worktree-$label"
  [[ "$gate" == immediate ]] || mkfifo "$gate"
  (
    cd "$root/worktree-$label"
    exec env BURIN_BUILD_SLOT_ROOT="$root" BURIN_BUILD_SLOTS=1 \
      BURIN_BUILD_SLOT_POLL_SECONDS="$poll" BURIN_BUILD_SLOT_REPORT_SECONDS=1 \
      CI='' BURIN_BUILD_SLOT_HELD='' BURIN_BUILD_SLOT_DISABLED='' BURIN_EVAL_LOCAL_LOCK_HELD='' \
      "$slot_script" --label "$label" -- python3 "$fifo_worker" "$root/events" "$label" "$gate"
  ) >"$root/$label.out" 2>"$root/$label.err" &
  fifo_pid=$!
  holder_pids+=("$fifo_pid")
}

release_fifo_worker() {
  python3 "$fifo_worker" --release "$1" \
    || fail "fixture release has no live reader: $1"
}

root="$(new_root fifo)"
start_fifo_worker "$root" blocker 0.05 "$root/release-blocker"
blocker_pid="$fifo_pid"
wait_for_file "$root/events"
start_fifo_worker "$root" oldest 2 "$root/release-oldest"
oldest_pid="$fifo_pid"
wait_for_queued_label "$root" oldest
kill -STOP "$oldest_pid"
start_fifo_worker "$root" youngest 0.02 immediate
youngest_pid="$fifo_pid"
wait_for_queued_label "$root" youngest
release_fifo_worker "$root/release-blocker"
wait "$blocker_pid" || fail "FIFO blocker failed"
sleep 0.3
if [[ "$(wc -l < "$root/events")" -ne 1 ]]; then
  fail "a later waiter dispatched while the oldest registered waiter was paused: $(cat "$root/events")"
else
  pass "a later waiter cannot dispatch while the oldest live waiter is paused"
fi
kill -CONT "$oldest_pid"
for ((attempt = 0; attempt < 200; attempt++)); do
  [[ "$(wc -l < "$root/events")" -lt 2 ]] || break
  sleep 0.05
done
if [[ "$(sed -n '2p' "$root/events")" != oldest || "$(wc -l < "$root/events")" -ne 2 ]]; then
  fail "younger waiter overtook an earlier live waiter: $(cat "$root/events")"
else
  pass "a fast later waiter cannot overtake an earlier slow waiter"
fi
release_fifo_worker "$root/release-oldest"
wait "$oldest_pid" || fail "FIFO oldest worker failed"
wait "$youngest_pid" || fail "FIFO youngest worker failed"
if [[ "$(cat "$root/events")" != $'blocker\noldest\nyoungest' ]]; then
  fail "FIFO physical dispatch order is wrong"
elif ! grep -q 'queue position 2, wait age' "$root/youngest.err"; then
  fail "FIFO queue position and wait age were not exposed"
else
  pass "all three real children dispatch exactly once in FIFO order with visible queue position"
fi
if find "$root/.queue" -mindepth 1 -maxdepth 1 -name '[0-9]*' | read -r _; then
  fail "completed FIFO workers leaked live queue rows"
else
  pass "completed FIFO admissions leave no queue rows"
fi

root="$(new_root fifo-concurrent)"
start_fifo_worker "$root" blocker 0.05 "$root/release-blocker"
blocker_pid="$fifo_pid"
wait_for_file "$root/events"
burst_pids=()
for index in 1 2 3 4 5 6 7 8; do
  start_fifo_worker "$root" "build-$index" 0.05 immediate
  burst_pids+=("$fifo_pid")
done
for index in 1 2 3 4 5 6 7 8; do wait_for_queued_label "$root" "build-$index"; done
expected_order="$(printf 'blocker\n'; sed -n 's/^label=//p' "$root"/.queue/[0-9]*/holder)"
release_fifo_worker "$root/release-blocker"
wait "$blocker_pid" || fail "concurrent blocker failed"
for pid in "${burst_pids[@]}"; do wait "$pid" || fail "concurrent FIFO worker failed"; done
if [[ "$(wc -l < "$root/events")" -ne 9 || "$(cat "$root/events")" != "$expected_order" ]]; then
  fail "concurrent registration lost, duplicated, or reordered a child dispatch"
else
  pass "eight concurrent registrations get unique tickets and dispatch in measured ticket order"
fi

for signal in TERM KILL; do
  root="$(new_root "fifo-cancel-$signal")"
  start_fifo_worker "$root" blocker 0.05 "$root/release-blocker"
  blocker_pid="$fifo_pid"
  wait_for_file "$root/events"
  start_fifo_worker "$root" cancelled 0.05 immediate
  cancelled_pid="$fifo_pid"
  wait_for_queued_label "$root" cancelled
  start_fifo_worker "$root" successor 0.05 immediate
  successor_pid="$fifo_pid"
  wait_for_queued_label "$root" successor
  kill -"$signal" "$cancelled_pid"
  wait "$cancelled_pid" 2>/dev/null || true
  release_fifo_worker "$root/release-blocker"
  wait "$blocker_pid" || fail "cancel blocker failed"
  wait "$successor_pid" || fail "successor failed after $signal"
  if [[ "$(cat "$root/events")" != $'blocker\nsuccessor' ]]; then
    fail "$signal cancellation dispatched a dead waiter or stranded its successor"
  else
    pass "$signal cancellation of a queued waiter preserves successor progress"
  fi
done

# An absent queue record is unknown, even while a slot is physically free.
root="$(new_root fifo-unknown)"
mkdir -p "$root/.queue/000000000000001"
printf '1\n' > "$root/.queue-sequence"
start_fifo_worker "$root" pending 0.05 immediate
pending_pid="$fifo_pid"
wait_for_queued_label "$root" pending
sleep 0.3
if [[ -e "$root/events" ]]; then
  fail "an unmeasured queue head was treated as dead"
else
  pass "a fresh record-less queue head remains pending rather than permitting overtaking"
fi
printf 'pid=99999999\nstart=gone\n' > "$root/.queue/000000000000001/holder"
wait_for_file "$root/events"
wait "$pending_pid" || fail "measured dead queue head was not reclaimed"
if [[ "$(cat "$root/events")" == pending ]]; then
  pass "measured dead queue head permits successor dispatch"
else
  fail "no successor dispatch measured"
fi

root="$(new_root fifo-pid-reuse)"
mkdir -p "$root/.queue/000000000000001"
printf '1\n' > "$root/.queue-sequence"
printf 'pid=%s\nstart=not-the-current-process-start\n' "$$" > "$root/.queue/000000000000001/holder"
start_fifo_worker "$root" successor 0.05 immediate
wait_for_file "$root/events"
wait "$fifo_pid" || fail "reused queue pid stranded admission"
if [[ "$(cat "$root/events")" == successor ]]; then
  pass "queue liveness checks process start identity as well as pid"
else
  fail "reused pid successor never dispatched"
fi

root="$(new_root fifo-corrupt)"
mkdir -p "$root/.queue"
printf 'not-a-ticket\n' > "$root/.queue-sequence"
start_fifo_worker "$root" refused 0.05 immediate
status=0
wait "$fifo_pid" || status=$?
if [[ "$status" -eq 0 || -e "$root/events" ]]; then
  fail "a corrupt FIFO counter was treated as an empty queue"
elif ! grep -q 'invalid FIFO sequence; build refused' "$root/refused.err"; then
  fail "corrupt FIFO counter refusal was not named"
else
  pass "corrupt FIFO state refuses before any child dispatch"
fi

for malformed in counter-pipe counter-directory row-pipe row-file row-symlink; do
  root="$(new_root "fifo-malformed-$malformed")"
  mkdir -p "$root/.queue"
  case "$malformed" in
    counter-pipe) mkfifo "$root/.queue-sequence" ;;
    counter-directory) mkdir "$root/.queue-sequence" ;;
    row-pipe) mkfifo "$root/.queue/000000000000001" ;;
    row-file) printf 'unknown\n' > "$root/.queue/000000000000001" ;;
    row-symlink) ln -s "$root" "$root/.queue/000000000000001" ;;
  esac
  if [[ "$malformed" == row-* ]]; then
    printf '1\n' > "$root/.queue-sequence"
  fi
  start_fifo_worker "$root" refused 0.05 immediate
  malformed_pid="$fifo_pid"
  (
    sleep 3
    kill -KILL "$malformed_pid" 2>/dev/null || true
  ) &
  malformed_watchdog=$!
  status=0
  wait "$malformed_pid" 2>/dev/null || status=$?
  kill_quietly "$malformed_watchdog"
  if [[ "$status" -eq 0 || "$status" -eq 137 || -e "$root/events" ]]; then
    fail "malformed FIFO $malformed blocked or dispatched instead of refusing"
  elif ! grep -q 'build refused' "$root/refused.err"; then
    fail "malformed FIFO $malformed refusal was not named"
  else
    pass "malformed FIFO $malformed refuses promptly before child dispatch"
  fi
done

for missing in counter queue; do
  root="$(new_root "fifo-missing-$missing")"
  if [[ "$missing" == counter ]]; then
    mkdir -p "$root/.queue/000000000000002"
  else
    printf '2\n' > "$root/.queue-sequence"
  fi
  start_fifo_worker "$root" refused 0.05 immediate
  status=0
  wait "$fifo_pid" || status=$?
  if [[ "$status" -eq 0 || -e "$root/events" ]]; then
    fail "missing FIFO $missing was inferred to mean an empty queue"
  else
    pass "missing FIFO $missing refuses instead of reconstructing an empty queue"
  fi
done

root="$(new_root fifo-pending)"
mkdir -p "$root/.queue/.pending-fresh" "$root/.queue/.pending-old" "$root/.queue/.pending-dead"
printf '0\n' > "$root/.queue-sequence"
touch -t 200001010000 "$root/.queue/.pending-old"
printf 'pid=99999999\nstart=gone\n' > "$root/.queue/.pending-dead/holder"
start_fifo_worker "$root" next 0.05 immediate
wait_for_file "$root/events"
wait "$fifo_pid" || fail "unpublished registration cleanup blocked admission"
if [[ ! -d "$root/.queue/.pending-fresh" || -e "$root/.queue/.pending-old" || -e "$root/.queue/.pending-dead" ]]; then
  fail "unpublished registration cleanup did not preserve unknown or reclaim measured stale rows"
else
  pass "unpublished registrar cleanup preserves fresh unknowns and reclaims aged or dead records"
fi

root="$(new_root fifo-remove-identity)"
row="$root/.queue/000000000000001"
mkdir -p "$row"
printf 'pid=%s\nstart=not-the-current-process-start\n' "$$" > "$row/holder"
status=0
python3 "$repo_root/scripts/lib/build-slot-lock.py" "$root/.queue-lock" \
  bash "$slot_script" --queue-operation "$root" remove "$$" "$row" || status=$?
if [[ "$status" -eq 0 || ! -d "$row" ]]; then
  fail "a recycled pid authenticated queue removal without its start identity"
else
  pass "queue removal refuses a matching pid with a different process start"
fi

root="$(new_root fifo-symlink-root)"
ln -s "$root" "$tmp_dir/linked-root"
start_fifo_worker "$tmp_dir/linked-root" next 0.05 immediate
wait_for_file "$root/events"
wait "$fifo_pid" || fail "symlink slot root did not canonicalize"
if [[ "$(held_slot_count "$root")" -ne 0 ]]; then
  fail "symlink root leaked its held slot"
else
  pass "symlink root canonicalizes and releases the exact physical slot"
fi

root="$(new_root fifo-symlink-queue)"
outside="$(new_root fifo-outside)"
ln -s "$outside" "$root/.queue"
start_fifo_worker "$root" refused 0.05 immediate
status=0
wait "$fifo_pid" || status=$?
if [[ "$status" -eq 0 || -e "$root/events" || -n "$(ls -A "$outside")" ]]; then
  fail "a symlink queue redirected admission metadata outside its owning root"
else
  pass "a symlink queue refuses without mutating its external target"
fi

# A dead lock owner must not strand registration. The actual adapter execs the
# critical section, so this also proves the lock survives that exec boundary.
root="$(new_root fifo-registrar)"
mkfifo "$root/release-registrar"
python3 "$repo_root/scripts/lib/build-slot-lock.py" "$root/.queue-lock" \
  python3 "$fifo_worker" "$root/lock-entered" registrar "$root/release-registrar" &
registrar_pid=$!
holder_pids+=("$registrar_pid")
wait_for_file "$root/lock-entered"
start_fifo_worker "$root" next 0.05 immediate
sleep 0.2
if [[ -e "$root/events" ]]; then fail "queue lock was dropped at exec"; fi
kill_quietly "$registrar_pid"
wait_for_file "$root/events"
wait "$fifo_pid" || fail "dead registrar stranded FIFO"
if [[ "$(cat "$root/events")" == next ]]; then
  pass "killed registrar releases its kernel lock"
else
  fail "registrar recovery never dispatched"
fi

# A real macOS sandbox may deny even signal 0 for a live process. The denied
# probe must keep the slot, while a genuinely absent PID remains reclaimable.
python3 "$repo_root/scripts/tests/test_build_slot_process_probe.py" || fail "process probe errno controls failed"
if [[ "$(uname -s)" == Darwin ]] && command -v sandbox-exec >/dev/null 2>&1; then
  root="$(new_root permission-denied)"
  mkdir -p "$root/live" "$root/dead"
  printf 'pid=%s\nstart=%s\n' "$$" "$(source "$slot_script"; build_slot_process_fingerprint "$$")" > "$root/live/holder"
  printf 'pid=999999999\nstart=unknown\n' > "$root/dead/holder"
  profile='(version 1)(allow default)(deny signal)'
  probe="$repo_root/scripts/tests/fixtures/build-slot-permission-probe.sh"
  if sandbox-exec -p "$profile" bash "$probe" "$slot_script" "$root/live" "$$" denied-live; then
    pass "sandbox denial keeps a live holder"
  else
    fail "sandbox denial classified a live holder as dead"
  fi
  if sandbox-exec -p "$profile" bash "$probe" "$slot_script" "$root/dead" 999999999 dead; then
    pass "a missing holder is still reclaimed under the sandbox"
  else
    fail "a missing holder was treated as live under the sandbox"
  fi
fi

if [[ "$failures" -ne 0 ]]; then
  echo "build slot: $failures failing checks" >&2
  exit 1
fi
echo "build slot: all checks passed"
