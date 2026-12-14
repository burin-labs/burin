#!/usr/bin/env bash

# Public dependencies use anonymous HTTPS, independent of host credentials.
public_git_environment() {
  local config="$1" projection="${2:-}" entry
  : > "$config"
  chmod 0600 "$config"
  local -a values=(
    "GIT_CONFIG_GLOBAL=$config"
    "GIT_CONFIG_NOSYSTEM=1"
    "GIT_TERMINAL_PROMPT=0"
    "GIT_CONFIG_COUNT=1"
    "GIT_CONFIG_KEY_0=url.https://github.com/.insteadOf"
    "GIT_CONFIG_VALUE_0=git@github.com:"
    "CARGO_NET_GIT_FETCH_WITH_CLI=true"
  )
  for entry in "${values[@]}"; do
    export "$entry"
    [[ -z "$projection" ]] || printf '%s\n' "$entry" >> "$projection"
  done
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  set -euo pipefail
  config="$(mktemp "${TMPDIR:-/tmp}/burin-public-git.XXXXXX")"
  trap 'rm -f -- "$config"' EXIT
  public_git_environment "$config"
  "$@"
fi
