#!/usr/bin/env bash
set -euo pipefail

root="$(cd "${1:-$(dirname "${BASH_SOURCE[0]}")/..}" && pwd)"
cd "${root}"

if ! grep -Fq 'export HARN_SECRET_PROVIDERS=env' scripts/harnw \
  || ! grep -Fq 'if targets_harn_test "$@" || targets_harn_test_file_runner "$@"; then' scripts/harnw; then
  echo "harnw test commands and focused Harn test-file runs must set HARN_SECRET_PROVIDERS=env" >&2
  exit 1
fi
status=0
launcher_count=0
launch_site_count=0
raw_harn_site_count=0
require_shell_guard_before_launch() {
  local launcher="$1" launch_pattern="$2" scope="${3:-direct}"
  local sites
  if ! sites="$(awk -v launch_pattern="$launch_pattern" '
    BEGIN { marker_count = split(launch_pattern, markers, "\\|") }
    /^[[:space:]]*#/ { next }
    {
      line = $0
      sub(/[[:space:]]+#.*/, "", line)
      if (line ~ /(^|[[:space:]])(export[[:space:]]+)?HARN_SECRET_PROVIDERS=/) {
        guarded = 0
        if (line ~ /(^|[[:space:]])(export[[:space:]]+)?HARN_SECRET_PROVIDERS=env([[:space:]]|$)/) guarded = NR
      }
      if (line ~ /(^|[[:space:]])unset[[:space:]].*HARN_SECRET_PROVIDERS/) guarded = 0
      launch = 0
      for (i = 1; i <= marker_count; i++) if (index(line, markers[i])) launch = 1
      if (launch) {
        launches++
        if (!guarded || guarded > NR) missing++
      }
    }
    END {
      if (missing) exit 1
      print launches + 0
    }
  ' "$launcher")"; then
    echo "headless shell launcher must assign HARN_SECRET_PROVIDERS=env before launch: ${launcher#${root}/}" >&2
    status=1
  elif ((sites == 0)); then
    echo "headless launcher candidate has no recognized launch form: ${launcher#${root}/}" >&2
    status=1
  elif [[ "$scope" == direct ]]; then
    launcher_count=$((launcher_count + 1))
    launch_site_count=$((launch_site_count + sites))
  elif [[ "$scope" == anchor ]]; then
    launch_site_count=$((launch_site_count + sites))
  elif [[ "$scope" == raw ]]; then
    raw_harn_site_count=$((raw_harn_site_count + sites))
  fi
}

require_explicit_child_environment() {
  local launcher="$1" runtime="$2"
  case "$runtime" in
    python)
      if ! awk '
        /^[[:space:]]*#/ { next }
        /env\[["\047]HARN_SECRET_PROVIDERS["\047]\][[:space:]]*=[[:space:]]*["\047]env["\047]/ { guarded = NR }
        /subprocess\.run\(\[a\.binary, "run"/ {
          launches++
          if (!guarded || NR - guarded > 40) missing++
        }
        END { exit !(launches == 1 && missing == 0) }
      ' "$launcher"; then
        echo "Python headless launcher must set child HARN_SECRET_PROVIDERS=env before subprocess.run: ${launcher#${root}/}" >&2
        status=1
      else
        launcher_count=$((launcher_count + 1))
        launch_site_count=$((launch_site_count + 1))
      fi
      ;;
    typescript)
      if ! awk '
        /^[[:space:]]*\/\// { next }
        /const child = spawnSync\(/ {
          if (launches && !current_guarded) missing++
          launches++
          current_guarded = 0
          env_object = 0
        }
        /env:[[:space:]]*\{/ { env_object = NR }
        /HARN_SECRET_PROVIDERS:[[:space:]]*["\047]env["\047]/ && env_object && NR - env_object <= 8 { current_guarded = 1; guarded++ }
        END { if (launches && !current_guarded) missing++; exit !(launches == 2 && missing == 0 && guarded == 2) }
      ' "$launcher"; then
        echo "TypeScript headless launcher must provide HARN_SECRET_PROVIDERS=env in each child environment: ${launcher#${root}/}" >&2
        status=1
      else
        launcher_count=$((launcher_count + 1))
        launch_site_count=$((launch_site_count + 2))
      fi
      ;;
  esac
}

# This supported Python maturity runner is a fixed direct-Harn seam. Check it
# explicitly so a changed launch spelling cannot disappear from the census.
require_explicit_child_environment scripts/harn-maturity/run_gate.py python

# Candidate patterns cover direct test/trial Harn and headless child forms.
# harn-agent-shell-guard.sh is intentionally outside this census: it disables
# all Harn LLM calls before its policy `run`, so it cannot consult credentials.
require_shell_guard_before_launch scripts/run-eval.sh '"$script_dir/harnw" run' anchor
while IFS= read -r -d '' launcher; do
  if ! awk '
    /^[[:space:]]*#/ { next }
    {
      line = $0
      sub(/[[:space:]]+#.*/, "", line)
      if (line ~ /findHeadlessBinary\(|"\$BINARY" headless|Sources\/BurinCore\/Resources\/bin\/harn (run|test)|HARN_BIN.*test|"\$\{harn_bin\}" (run|test)|"\$\{harn_cli\}" run|"\$headless_bin" headless|"\$\{PINNED_HARN\}" run|"\$\{CANDIDATE_HARN\}" run|--harn "\$\{harn_bin\}"|subprocess\.run\(\[a\.binary, "run"/) found = 1
    }
    END { exit !found }
  ' "$launcher"; then
    continue
  fi
  case "$launcher" in
    *.sh) require_shell_guard_before_launch "$launcher" '"$BINARY" headless|Sources/BurinCore/Resources/bin/harn run|Sources/BurinCore/Resources/bin/harn test|"${HARN_BIN}" test|"${harn_bin}" run|"${harn_bin}" test|"${harn_cli}" run|"$headless_bin" headless|"${PINNED_HARN}" run|"${CANDIDATE_HARN}" run|--harn "${harn_bin}"' ;;
    *.py) require_explicit_child_environment "$launcher" python ;;
    *.ts) require_explicit_child_environment "$launcher" typescript ;;
  esac
done < <(
  find scripts -type f \( -name '*.sh' -o -name '*.py' -o -name '*.ts' \) \
    ! -path 'scripts/tests/*' ! -path 'scripts/fleet/hermeticity-receipt.sh' \
    ! -path 'scripts/harn-maturity/run_gate.py' \
    ! -path 'scripts/agentic-repin-loop.sh' \
    ! -path 'scripts/check-headless-secret-providers.sh' -print0
)

if ((launcher_count == 0)); then
  echo "headless launcher census found no direct trial launchers" >&2
  status=1
fi

raw_harn_count=0
if [[ -d scripts/tests ]]; then
  while IFS= read -r -d '' launcher; do
    if ! grep -Eq 'Sources/BurinCore/Resources/bin/harn (run|test)|raw_harn=|"\$\{HARN_BIN\}" (time )?(run|test)|"\$harn_bin" (run|test)' "$launcher"; then
      continue
    fi
    raw_harn_count=$((raw_harn_count + 1))
    require_shell_guard_before_launch "$launcher" 'Sources/BurinCore/Resources/bin/harn run|Sources/BurinCore/Resources/bin/harn test|${raw_harn}" run|${raw_harn}" test|"${HARN_BIN}" time run|"${HARN_BIN}" run|"${HARN_BIN}" test|"$harn_bin" run|"$harn_bin" test' raw
  done < <(
    # The provider-guard regression itself contains inert launcher snippets;
    # it exercises them in a temporary fixture instead of launching them.
    find scripts/tests -type f \( -name '*.sh' -o -name '*.py' -o -name '*.ts' \) \
      ! -path 'scripts/tests/test_harnw_providers_config.sh' -print0
  )
fi
if ((raw_harn_count == 0)); then
  echo "raw harn test-launch census found no candidates" >&2
  status=1
fi

# This suite validates durable credential reads with a fresh file store.
if ! grep -Fq 'export BURIN_CREDENTIAL_STORE_PATH="${root}/credential-store.json"' scripts/tui-app-suite.sh \
  || ! grep -Fq 'export BURIN_TESTING=1' scripts/tui-app-suite.sh \
  || ! grep -Fq 'export HARN_SECRET_PROVIDERS=env' scripts/tui-app-suite.sh; then
  echo "tui-app-suite must use its isolated credential store" >&2
  status=1
fi

if ((status == 0)); then
  echo "headless secret-provider check: ${launcher_count} direct launcher files, ${launch_site_count} guarded launch sites including run-eval, ${raw_harn_count} raw Harn test launcher files/${raw_harn_site_count} launch sites, 0 violations"
fi
exit "${status}"
