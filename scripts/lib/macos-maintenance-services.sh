#!/usr/bin/env bash
# Shared launchd reads and atomic configuration writes. Never persist print output.

domain_command() { # domain executable [args...]
  local domain="$1"; shift
  if [[ "$domain" == system ]]; then sudo -n "$@"; else "$@"; fi
}

macos_gui_domain_absent() { # domain; require a readable user domain as a control
  local domain="$1" status=0
  [[ "$domain" =~ ^gui/([0-9]+)$ ]] || return 1
  launchctl print "user/${BASH_REMATCH[1]}" >/dev/null 2>&1 || return 1
  # A logged-out account has a user domain but no GUI domain (launchd error 125).
  launchctl print "$domain" >/dev/null 2>&1 || status=$?
  ((status == 125))
}

probe_service() { # domain label; sets service_loaded and service_running
  local domain="$1" label="$2" reading state pid status=0
  service_loaded=0; service_running=0
  reading="$(launchctl print "$domain/$label" 2>&1)" || status=$?
  if ((status == 113)); then return 0; fi
  if ((status == 125)) && macos_gui_domain_absent "$domain"; then return 0; fi
  if ((status != 0)) || [[ "$reading" != "$domain/$label = {"* || "$reading" != *$'\n}' ]]; then
    echo "FLEET_MACOS_ADMISSION_UNKNOWN reason=service_read_failed service=$domain/$label status=$status" >&2
    return 1
  fi
  state="$(awk '/^\tstate = / { sub(/^\tstate = /, ""); print }' <<< "$reading")"
  case "$state" in
    'not running'|'spawn scheduled'|running) ;;
    *) echo "FLEET_MACOS_ADMISSION_UNKNOWN reason=service_state_unmeasured service=$domain/$label" >&2; return 1 ;;
  esac
  pid="$(sed -n 's/^[[:space:]]*pid = /present:/p' <<< "$reading")"
  if [[ -n "$pid" ]]; then
    [[ "$pid" =~ ^present:[1-9][0-9]*$ ]] || {
      echo "FLEET_MACOS_ADMISSION_UNKNOWN reason=service_pid_unmeasured service=$domain/$label" >&2
      return 1
    }
    service_running=1
  fi
  if [[ "$state" == running && "$service_running" == 0 ]]; then
    echo "FLEET_MACOS_ADMISSION_UNKNOWN reason=running_pid_unmeasured service=$domain/$label" >&2
    return 1
  fi
  service_loaded=1
  service_reading="$reading"
  return 0
}

require_idle() { # domain label
  probe_service "$1" "$2" || return 1
  ((service_running == 0)) || {
    echo "FLEET_MACOS_ADMISSION_UNKNOWN reason=maintenance_job_active service=$1/$2" >&2
    return 1
  }
}

put_file() { # domain source destination; atomic content replacement
  local domain="$1" source="$2" path="$3" staged
  staged="$(domain_command "$domain" mktemp "${path}.XXXXXX")" || return 1
  if [[ "$domain" == system ]]; then
    if ! domain_command "$domain" install -o root -g wheel -m 0644 "$source" "$staged"; then
      domain_command "$domain" rm -f "$staged"; return 1
    fi
  elif ! cp -p "$source" "$staged"; then
    rm -f "$staged"; return 1
  fi
  if ! domain_command "$domain" mv "$staged" "$path"; then
    domain_command "$domain" rm -f "$staged"; return 1
  fi
  cmp -s "$source" "$path"
}

snapshot_one() { # label path snapshot-prefix [domain]
  local label="$1" path="$2" prefix="$3" domain="${4:-system}" loaded=0
  require_idle "$domain" "$label" || return 1
  loaded=$service_loaded
  printf '%s\n' "$loaded" > "${prefix}.loaded" || return 1
  if [[ -e "$path" ]]; then
    [[ -r "$path" ]] || return 1
    printf '1\n' > "${prefix}.exists" || return 1
    cp "$path" "${prefix}.plist" || return 1
  else
    printf '0\n' > "${prefix}.exists" || return 1
    ((loaded == 0)) || return 1
  fi
}

restore_one() { # label path snapshot-prefix [domain]
  local label="$1" path="$2" prefix="$3" domain="${4:-system}" loaded_now=0 existed previously_loaded
  read -r existed < "${prefix}.exists" || return 1
  read -r previously_loaded < "${prefix}.loaded" || return 1
  probe_service "$domain" "$label" || return 1
  loaded_now=$service_loaded
  if ((loaded_now == previously_loaded)); then
    if [[ "$existed" == 1 ]] && cmp -s "${prefix}.plist" "$path"; then
      return 0
    elif [[ "$existed" == 0 && ! -e "$path" ]]; then
      return 0
    fi
  fi
  # Preserve a loaded job for explicit recovery rather than stop active work.
  ((loaded_now == 0)) || {
    echo "FLEET_MACOS_ADMISSION_UNKNOWN reason=rollback_service_loaded service=$domain/$label" >&2
    return 1
  }
  if [[ "$existed" == "1" ]]; then
    put_file "$domain" "${prefix}.plist" "$path" || return 1
  else
    domain_command "$domain" rm -f "$path" || return 1
  fi
  if [[ "$previously_loaded" == "1" ]]; then
    domain_command "$domain" launchctl bootstrap "$domain" "$path" >/dev/null || return 1
  fi
}
