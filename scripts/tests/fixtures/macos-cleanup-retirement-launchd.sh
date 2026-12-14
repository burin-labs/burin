#!/usr/bin/env bash
# Explicit, harmless Darwin qualification of the production retirement helper.
set -euo pipefail
[[ "$(uname -s)" == Darwin ]] || exit 77
repo_root="$(cd "$(dirname "$0")/../../.." && pwd)"
source "$repo_root/scripts/lib/macos-maintenance-services.sh"
source "$repo_root/scripts/lib/macos-cleanup-retirement.sh"
gui_domain="gui/$(id -u)"
domain_read="$(launchctl print "$gui_domain")"
[[ "$domain_read" == "$gui_domain = {"* ]] || exit 77
unset domain_read
scratch="$(mktemp -d "${TMPDIR:-/tmp}/burin-retirement-live.XXXXXX")"
scratch="$(cd "$scratch" && pwd -P)"
budget_id="com.burin-labs.retirement-qualification-$(uuidgen | tr '[:upper:]' '[:lower:]')"
budget_script="$scratch/worker"
budget_plist="$scratch/$budget_id.plist"
budget_output="$scratch/output"
budget_interval=2
budget_recovery_root="$scratch/recovery"
transaction_dir="$scratch/transaction"
budget_changed=0
stage=setup
mkdir "$transaction_dir"
cleanup() {
  local status=$?
  trap - EXIT
  probe_service "$gui_domain" "$budget_id" || exit 1
  printf 'final_loaded=%s final_running=%s ticks=%s\n' "$service_loaded" "$service_running" "$(ticks)"
  if ((service_loaded)); then
    awk '/^\t(state|runs|last exit code|program|path) = / { sub(/^\t/, "service_"); print }' <<< "$service_reading"
  fi
  touch "$scratch/release"
  for ((i=0; i<100; i++)); do
    probe_service "$gui_domain" "$budget_id" || exit 1
    ((service_running)) || break
    sleep 0.1
  done
  ((service_running == 0)) || { echo 'cleanup_active=1'; exit 1; }
  if ((service_loaded)); then launchctl bootout "$gui_domain/$budget_id"; fi
  probe_service "$gui_domain" "$budget_id"
  ((service_loaded == 0)) || exit 1
  launchctl enable "$gui_domain/$budget_id"
  rm -rf "$scratch"
  printf 'cleanup_absent=1 scratch_absent=1 label=%s status=%s stage=%s\n' "$budget_id" "$status" "$stage"
  exit "$status"
}
trap cleanup EXIT
cat > "$budget_script" <<EOF
#!/bin/sh
printf 'tick\\n' >> '$scratch/ticks'
if [ -e '$scratch/hold' ]; then
  trap "touch '$scratch/terminated'; exit 1" TERM
  touch '$scratch/active'
  while [ ! -e '$scratch/release' ]; do sleep 0.1; done
  touch '$scratch/completed'
fi
EOF
chmod 0755 "$budget_script"
budget_digest="$(shasum -a 256 "$budget_script" | cut -d ' ' -f 1)"
python3 - "$budget_plist" "$budget_script" "$budget_id" "$budget_output" <<'PY'
import pathlib, plistlib, sys
path, script, label, output = sys.argv[1:]
pathlib.Path(path).write_bytes(plistlib.dumps({
    'Label': label, 'ProgramArguments': [script], 'StartInterval': 2,
    'RunAtLoad': True, 'StandardOutPath': output, 'StandardErrorPath': output,
}))
PY
ticks() { if [[ -e "$scratch/ticks" ]]; then wc -l < "$scratch/ticks" | tr -d ' '; else echo 0; fi; }
wait_ticks() {
  for ((i=0; i<400; i++)); do
    if (($(ticks) >= $1)); then return 0; fi
    sleep 0.1
  done
  return 1
}
wait_idle() {
  for ((i=0; i<100; i++)); do
    budget_runtime_identity || return 1
    ((service_running)) || return 0
    sleep 0.1
  done
  return 1
}
launchctl enable "$gui_domain/$budget_id"
launchctl bootstrap "$gui_domain" "$budget_plist"
stage=positive_timer
wait_ticks 2
wait_idle
stage=snapshot
snapshot_budget
stage=fence
fence_budget
before="$(ticks)"
probe_service "$gui_domain" "$budget_id"
runs_before="$(sed -n 's/^[[:space:]]*runs = //p' <<< "$service_reading")"
for ((i=0; i<200; i++)); do
  probe_service "$gui_domain" "$budget_id"
  runs_after="$(sed -n 's/^[[:space:]]*runs = //p' <<< "$service_reading")"
  [[ "$(ticks)" == "$before" ]]
  if [[ "$runs_after" =~ ^[0-9]+$ ]] && ((runs_after > runs_before)); then break; fi
  sleep 0.1
done
stage=fence_measurement
printf 'fence_measure loaded=%s ticks_before=%s ticks_after=%s runs_before=%s runs_after=%s\n' "$service_loaded" "$before" "$(ticks)" "$runs_before" "$runs_after"
[[ "$runs_before" =~ ^[0-9]+$ && "$runs_after" =~ ^[0-9]+$ ]]
((service_loaded == 1 && runs_after > runs_before && before >= 2))
[[ "$(ticks)" == "$before" && "$(budget_enablement)" == disabled ]]
printf 'fence_loaded=1 positive_ticks=%s ticks_after=%s runs_before=%s runs_after=%s\n' "$before" "$(ticks)" "$runs_before" "$runs_after"
wait_idle
stage=unload_restore
unload_budget
restore_budget
wait_ticks "$((before + 1))"
wait_idle

# Loaded+disabled is a real state; restoration must bootstrap while fenced.
launchctl disable "$gui_domain/$budget_id"
stage=loaded_disabled_restore
snapshot_budget
retire_budget
restore_budget
budget_runtime_identity
((service_loaded == 1))
[[ "$(budget_enablement)" == disabled ]]
before="$(ticks)"
wait_ticks "$((before + 1))"
printf 'loaded_disabled_restored=1 meaningful_timer_resumed=1\n'
wait_idle
snapshot_budget
touch "$scratch/hold"
stage=active_boundary
# Return a genuine idle read, then start the old body in the read/write interval.
# The helper must fence future launches and refuse to unload this active body.
mkdir "$scratch/bin"
cat > "$scratch/bin/launchctl" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
if [[ "$1" == print && "$2" == "$LIVE_SERVICE" && ! -e "$LIVE_SCRATCH/injected" ]]; then
  reading="$(/bin/launchctl "$@")"
  [[ "$reading" != *$'\tpid = '* ]] || exit 1
  touch "$LIVE_SCRATCH/injected"
  /bin/launchctl kickstart "$LIVE_SERVICE"
  for ((i=0; i<100; i++)); do [[ ! -e "$LIVE_SCRATCH/active" ]] || break; sleep 0.1; done
  [[ -e "$LIVE_SCRATCH/active" ]]
  printf '%s\n' "$reading"
else
  exec /bin/launchctl "$@"
fi
EOF
chmod 0755 "$scratch/bin/launchctl"
export LIVE_SERVICE="$gui_domain/$budget_id" LIVE_SCRATCH="$scratch"
original_path="$PATH"
export PATH="$scratch/bin:$PATH"
if retire_budget; then echo 'active_retirement_passed=1'; exit 1; fi
export PATH="$original_path"
[[ -e "$scratch/active" && -e "$scratch/injected" ]]
cmp -s "$transaction_dir/budget.fence" "$budget_script"
restore_budget
touch "$scratch/release"
for ((i=0; i<100; i++)); do [[ ! -e "$scratch/completed" ]] || break; sleep 0.1; done
[[ -e "$scratch/completed" && ! -e "$scratch/terminated" ]]
wait_idle
printf 'active_refused=1 active_completed=1 active_terminated=0\n'
snapshot_budget
stage=commit
retire_budget
commit_budget
[[ ! -e "$budget_script" && ! -e "$budget_plist" ]]
printf 'retirement_committed=1 measured_cases=4 pending=0 failing_names=[]\n'
