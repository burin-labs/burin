#!/usr/bin/env bash
# Build and run the first-run gauntlet, then judge the requested coverage.
#
# The gauntlet's own exit code is not the gate. A binary that resolved no
# stages, or skipped every stage, would also exit 0 — so this script reads the
# JSON summary and requires that each stage it claims to cover actually ran and
# passed. Offline mode permits only the declared credential/live skips;
# explicit --live requires all seven stages to pass.
#
# Its sibling, `./scripts/harnw run --no-sandbox scripts/first-turn-prompts.harn`, runs the fixed first-turn
# prompt set on the built IDE and TUI with a real model and grades each reply.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "${ROOT_DIR}"

# Match the CLI's value options so a value named --live cannot select the mode.
# Refuse paid execution before building or starting the gauntlet in CI.
EXPECTED_MODE=offline
skip_value=0
explicit_project=0
explicit_keep_scratch=0
for argument in "$@"; do
  if [ "$skip_value" -eq 1 ]; then
    skip_value=0
    continue
  fi
  case "$argument" in
    --project) explicit_project=1; skip_value=1 ;;
    --provider|--env-file|--harn|--timeout) skip_value=1 ;;
    --keep-scratch) explicit_keep_scratch=1 ;;
    --live) EXPECTED_MODE=live ;;
  esac
done
if [ "$EXPECTED_MODE" = live ] && { [ "${CI:-}" = true ] || [ "${CI:-}" = 1 ] || [ "${GITHUB_ACTIONS:-}" = true ] || [ "${GITHUB_ACTIONS:-}" = 1 ]; }; then
  echo "run-first-run-gauntlet: --live is forbidden in CI" >&2
  exit 1
fi

REPORT_PATH="${FIRST_RUN_GAUNTLET_REPORT:-${ROOT_DIR}/.build/first-run-gauntlet.json}"
mkdir -p "$(dirname "${REPORT_PATH}")"
INVOCATION_DIR="$(mktemp -d "$(dirname "${REPORT_PATH}")/.first-run-gauntlet.XXXXXXXX")"
CURRENT_REPORT="${INVOCATION_DIR}/report.json"
PRODUCER_RECEIPT="${INVOCATION_DIR}/producer.json"
produced=0
COMMAND_TMP_DIR=""
cleanup_unproduced() {
  local status=$?
  if [ "$status" -ne 0 ] && [ -n "${COMMAND_TMP_DIR}" ]; then
    if ! retain_failure_journals; then
      echo "run-first-run-gauntlet: could not retain journals; scratch remains at ${COMMAND_TMP_DIR}" >&2
      COMMAND_TMP_DIR=""
    fi
  fi
  if [ -n "${COMMAND_TMP_DIR}" ] && [ "$explicit_keep_scratch" -eq 0 ]; then
    case "${COMMAND_TMP_DIR}" in
      "${TMPDIR:-/tmp}"/burin-first-run-commands.*) rm -rf -- "${COMMAND_TMP_DIR}" ;;
    esac
  fi
  if [ "$produced" -eq 0 ]; then
    case "${INVOCATION_DIR}" in
      "$(dirname "${REPORT_PATH}")"/.first-run-gauntlet.*) rm -rf -- "${INVOCATION_DIR}" ;;
    esac
  fi
}
trap cleanup_unproduced EXIT
publish_output() {
  [ -n "${GITHUB_OUTPUT:-}" ] || return 0
  printf '%s<<%s\n%s\n%s\n' "$1" "${INVOCATION_DIR##*/}" "$2" "${INVOCATION_DIR##*/}" >> "${GITHUB_OUTPUT}"
}

source ./scripts/ci-resource-limits.sh

# A Harn pull request check builds the gauntlet itself after repinning both the
# linked Rust host and bundled runtime to the selected revision.
if [ "${FIRST_RUN_GAUNTLET_PREBUILT:-0}" = 1 ]; then
  echo "Using the prebuilt burin-gauntlet..."
else
  echo "Building burin-gauntlet..."
  ci_resource_limits_swiftpm build --product burin-gauntlet
fi

GAUNTLET_BIN="$(ci_resource_limits_swiftpm build --product burin-gauntlet --show-bin-path)/burin-gauntlet"
if [ ! -x "${GAUNTLET_BIN}" ]; then
  echo "run-first-run-gauntlet: no burin-gauntlet binary at ${GAUNTLET_BIN}" >&2
  exit 1
fi

# The first turn runs on the IDE's bundled runtime, not bare Harn, because the
# two host commands differently (#11554). A caller that staged it keeps it.
if [ -z "${BURIN_CLI_BINARY:-}" ] && [ -z "${FIRST_RUN_GAUNTLET_IDE_RUNTIME_SKIP:-}" ]; then
  echo "Building the IDE runtime..."
  ./scripts/tui-cargo.sh build -p burin-tui-app --bin burin
  BURIN_CLI_BINARY="$(./scripts/tui-cargo.sh target-dir)/debug/burin"
  export BURIN_CLI_BINARY
fi

# A private temp root binds Harn's command artifacts to this invocation.
COMMAND_OUTPUT_DIR="${INVOCATION_DIR}/command-output"
COMMAND_TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/burin-first-run-commands.XXXXXXXX")"
retain_failure_journals() {
  local journal relative destination suffix events count=0 event_dirs=0 event_count=0
  mkdir -p "${COMMAND_OUTPUT_DIR}" || return 1
  find "${COMMAND_TMP_DIR}" -type f -name session-store.sqlite -print0 > "${INVOCATION_DIR}/session-journals.nul" || return 1
  while IFS= read -r -d '' journal; do
    relative="${journal#"${COMMAND_TMP_DIR}"/}"
    destination="${COMMAND_OUTPUT_DIR}/session-journals/${relative}"
    mkdir -p "$(dirname "${destination}")" || return 1
    cp -p -- "${journal}" "${destination}" || return 1
    for suffix in -wal -shm; do
      if [ -f "${journal}${suffix}" ]; then
        cp -p -- "${journal}${suffix}" "${destination}${suffix}" || return 1
      fi
    done
    count=$((count + 1))
  done < "${INVOCATION_DIR}/session-journals.nul"
  echo "retained ${count} session journal(s) in ${COMMAND_OUTPUT_DIR}/session-journals"
  find "${COMMAND_TMP_DIR}" -type d -path '*/.harn/events' -print0 > "${INVOCATION_DIR}/agent-events.nul" || return 1
  while IFS= read -r -d '' events; do
    relative="${events#"${COMMAND_TMP_DIR}"/}"
    destination="${COMMAND_OUTPUT_DIR}/agent-events/${relative}"
    mkdir -p "${destination}" || return 1
    cp -pR "${events}/." "${destination}/" || return 1
    event_dirs=$((event_dirs + 1))
  done < "${INVOCATION_DIR}/agent-events.nul"
  if [ "$event_dirs" -gt 0 ]; then
    event_count=$(find "${COMMAND_OUTPUT_DIR}/agent-events" -type f -name '*.jsonl' -print | wc -l | tr -d ' ') || return 1
  fi
  echo "retained ${event_count} agent event log(s) from ${event_dirs} directories in ${COMMAND_OUTPUT_DIR}/agent-events"
  publish_output command_output "${COMMAND_OUTPUT_DIR}" || return 1
}
collect_command_output() {
  mkdir -p "${COMMAND_OUTPUT_DIR}"
  # Publish the current directory even if collection later fails partway.
  publish_output command_output "${COMMAND_OUTPUT_DIR}"
  local file relative count=0
  find "${COMMAND_TMP_DIR}" -maxdepth 5 -type f \
    -path '*harn-command-artifacts-*/*/combined.txt' -print0 > "${INVOCATION_DIR}/command-artifacts.nul"
  while IFS= read -r -d '' file; do
    relative="${file#"${COMMAND_TMP_DIR}"/}"
    mkdir -p "${COMMAND_OUTPUT_DIR}/$(dirname "${relative}")"
    head -c 65536 "${file}" > "${COMMAND_OUTPUT_DIR}/${relative}"
    count=$((count + 1))
    [ "${count}" -lt 200 ] || break
  done < "${INVOCATION_DIR}/command-artifacts.nul"
  echo "collected ${count} command output file(s) into ${COMMAND_OUTPUT_DIR}"
}

echo "Running the first-run gauntlet..."
set +e
produced=1
gauntlet_args=("$@")
if [ "$explicit_project" -eq 0 ] && [ "$explicit_keep_scratch" -eq 0 ]; then
  # The wrapper owns scratch cleanup and must see the journal before deleting it.
  gauntlet_args+=(--keep-scratch)
fi
TMPDIR="${COMMAND_TMP_DIR}" "${GAUNTLET_BIN}" "${gauntlet_args[@]}" | tee "${CURRENT_REPORT}" > /dev/null
CAPTURE_STATUS=("${PIPESTATUS[@]}")
GAUNTLET_EXIT=${CAPTURE_STATUS[0]}
REPORT_EXIT=${CAPTURE_STATUS[1]}
set -e

echo "gauntlet exit code: ${GAUNTLET_EXIT}"
collect_command_output

# An API-failure or crash can leave the redirect target empty while the shell
# still reports a plausible exit code, so prove the report exists before
# judging it.
if [ ! -s "${CURRENT_REPORT}" ]; then
  echo "run-first-run-gauntlet: the gauntlet wrote no report to ${CURRENT_REPORT}" >&2
  exit 1
fi
# Keep the familiar developer output, but CI consumes the immutable invocation
# path. A build failure before execution publishes no output and cannot upload
# a prior checkout's successful report.
cp "${CURRENT_REPORT}" "${REPORT_PATH}"
publish_output report "${CURRENT_REPORT}"

set +e
node --experimental-strip-types --no-warnings scripts/check-first-run-gauntlet.ts \
  --report "${CURRENT_REPORT}" \
  --gauntlet-exit "${GAUNTLET_EXIT}" \
  --expected-mode "${EXPECTED_MODE}" \
  --report-exit "${REPORT_EXIT}" \
  --producer-receipt "${PRODUCER_RECEIPT}" \
  --invocation "${INVOCATION_DIR##*/}" \
  --gauntlet-bin "${GAUNTLET_BIN}" \
  --repo-root "${ROOT_DIR}" \
  --bundle-dir "${ROOT_DIR}/Sources/BurinCore/Resources/bin"
GATE_EXIT=$?
set -e
[ ! -s "${PRODUCER_RECEIPT}" ] || publish_output receipt "${PRODUCER_RECEIPT}"
exit "${GATE_EXIT}"
