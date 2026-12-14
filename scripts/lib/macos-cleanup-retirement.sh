#!/usr/bin/env bash
# Exact legacy program retirement. The caller supplies its reviewed identity.

budget_identity() { # expected script hash
  python3 - "$budget_plist" "$budget_script" "$budget_id" "$1" "$budget_interval" "$budget_output" <<'PY'
import hashlib, os, pathlib, plistlib, sys
plist, script = map(pathlib.Path, sys.argv[1:3])
label, digest, interval, output = sys.argv[3:]
for item in (plist, script):
    if not (item.is_file() and not item.is_symlink() and item.stat().st_uid == os.getuid()):
        raise SystemExit('legacy disk-budget file ownership is unmeasured')
if hashlib.sha256(script.read_bytes()).hexdigest() != digest:
    raise SystemExit('legacy disk-budget script has an unrecognized identity')
expected = {'Label': label, 'ProgramArguments': [str(script)],
            'StartInterval': int(interval), 'RunAtLoad': True,
            'StandardOutPath': str(pathlib.Path(output)), 'StandardErrorPath': str(pathlib.Path(output))}
actual = plistlib.loads(plist.read_bytes())
if actual != expected:
    fields = sorted(key for key in actual.keys() | expected.keys() if actual.get(key) != expected.get(key))
    raise SystemExit('legacy disk-budget service has an unrecognized identity: ' + ','.join(fields))
PY
}

budget_enablement() {
  local reading
  reading="$(launchctl print-disabled "$gui_domain")" || return 1
  awk -v label="\"$budget_id\"" '
    BEGIN { value = "enabled" }
    $0 ~ /^[[:space:]]*disabled services = [{][[:space:]]*$/ { header++ }
    $0 ~ /^[[:space:]]*[}][[:space:]]*$/ { ending++ }
    $1 == label { if ($2 != "=>" || ($3 != "enabled" && $3 != "disabled") || NF != 3) exit 1; value = $3; seen++ }
    END { if (header != 1 || ending != 1 || seen > 1) exit 1; print value }
  ' <<< "$reading"
}

budget_runtime_identity() {
  probe_service "$gui_domain" "$budget_id" || return 1
  if ((service_loaded)); then
    [[ "$(sed -n 's/^[[:space:]]*program = //p' <<< "$service_reading")" == "$budget_script" &&
       "$(sed -n 's/^[[:space:]]*path = //p' <<< "$service_reading")" == "$budget_plist" ]] || return 1
  fi
}

budget_idle_identity() { # expected script hash
  budget_identity "$1" && budget_runtime_identity && ((service_running == 0))
}

snapshot_budget() {
  snapshot_one "$budget_id" "$budget_plist" "$transaction_dir/budget" "$gui_domain" || return 1
  budget_idle_identity "$budget_digest" || return 1
  budget_enablement > "$transaction_dir/budget.enablement" || return 1
  cp -p "$budget_script" "$transaction_dir/budget.script" || return 1
  printf '#!/bin/sh\nexit 0\n' > "$transaction_dir/budget.fence" || return 1
  chmod 0755 "$transaction_dir/budget.fence" || return 1
  budget_fence_digest="$(shasum -a 256 "$transaction_dir/budget.fence" | cut -d ' ' -f 1)"
}

fence_budget() {
  [[ -e "$transaction_dir/budget.script" ]] || return 0
  budget_idle_identity "$budget_digest" || return 1
  mkdir -p "$budget_recovery_root" || return 1
  budget_backup="$(mktemp -d "$budget_recovery_root/runner-disk-budget.XXXXXX")" || return 1
  cp -p "$transaction_dir"/budget.* "$budget_backup/" || return 1
  budget_changed=1
  # disable does not stop loaded timers. Replace their executable atomically first.
  put_file "$gui_domain" "$transaction_dir/budget.fence" "$budget_script" || return 1
  launchctl disable "$gui_domain/$budget_id" || return 1
}

unload_budget() {
  [[ "$(budget_enablement)" == disabled ]] && budget_idle_identity "$budget_fence_digest" || return 1
  if ((service_loaded)); then launchctl bootout "$gui_domain/$budget_id" || return 1; fi
  probe_service "$gui_domain" "$budget_id" && ((service_loaded == 0)) || return 1
  budget_identity "$budget_fence_digest" && cmp -s "$transaction_dir/budget.plist" "$budget_plist" || return 1
  mv "$budget_plist" "$budget_backup/retired.plist" || return 1
  echo "retired service=$gui_domain/$budget_id recovery=$budget_backup fenced=1"
}

retire_budget() {
  [[ -e "$transaction_dir/budget.script" ]] || return 0
  fence_budget && unload_budget
}

commit_budget() {
  [[ -e "$transaction_dir/budget.script" ]] || return 0
  probe_service "$gui_domain" "$budget_id" && ((service_loaded == 0)) || return 1
  [[ ! -e "$budget_plist" && ! -L "$budget_plist" && "$(budget_enablement)" == disabled ]] || return 1
  cmp -s "$transaction_dir/budget.fence" "$budget_script" && [[ ! -L "$budget_script" ]] || return 1
  rm "$budget_script"
}

restore_budget() {
  local enablement previously_loaded
  read -r enablement < "$transaction_dir/budget.enablement" || return 1
  read -r previously_loaded < "$transaction_dir/budget.loaded" || return 1
  [[ ! -L "$budget_script" ]] && cmp -s "$transaction_dir/budget.fence" "$budget_script" || return 1
  if [[ -e "$budget_plist" ]]; then
    cmp -s "$transaction_dir/budget.plist" "$budget_plist" || return 1
  else
    put_file "$gui_domain" "$transaction_dir/budget.plist" "$budget_plist" || return 1
  fi
  budget_runtime_identity || return 1
  if ((previously_loaded && service_loaded == 0)); then
    # A disabled service cannot bootstrap. Its fenced executable makes this safe.
    launchctl enable "$gui_domain/$budget_id" || return 1
    launchctl bootstrap "$gui_domain" "$budget_plist" >/dev/null || return 1
  fi
  if [[ "$enablement" == enabled ]]; then launchctl enable "$gui_domain/$budget_id"; else launchctl disable "$gui_domain/$budget_id"; fi || return 1
  budget_runtime_identity && ((service_loaded == previously_loaded)) &&
    [[ "$(budget_enablement)" == "$enablement" ]] || return 1
  put_file "$gui_domain" "$transaction_dir/budget.script" "$budget_script" && budget_identity "$budget_digest"
}

keep_budget_inert() {
  [[ ! -L "$budget_script" ]] && cmp -s "$transaction_dir/budget.fence" "$budget_script" || return 1
  launchctl disable "$gui_domain/$budget_id" || return 1
  [[ "$(budget_enablement)" == disabled ]] || return 1
  echo "FLEET_MACOS_ADMISSION_UNKNOWN reason=legacy_cleanup_fenced recovery=$budget_backup" >&2
}
