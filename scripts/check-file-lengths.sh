#!/bin/bash
# Every file-length ratchet CI runs, in one local command.
#
# CI spells the three invocations out across three workflow steps, so the only
# way to answer "would this push go red?" locally was to copy a workflow line.
# A gate people can only meet in CI is a gate they meet after pushing.
#
# Skips loudly, never quietly, when no Harn runtime is installed: a hook must
# not start a 200 MB download, and a skip is not a pass.

set -uo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "${ROOT_DIR}" || exit 1

mode=()
if [ "$#" -gt 0 ]; then
  if [ "$#" -ne 1 ] || [ "$1" != "--staged" ]; then
    echo "file-length ratchet: expected no arguments or --staged" >&2
    exit 1
  fi
  mode=(--staged)
fi

if [ ! -x "Sources/BurinCore/Resources/bin/harn" ] && [ -z "${BURIN_HARN_BINARY:-}" ]; then
  if [ "${#mode[@]}" -gt 0 ]; then
    echo "file-length ratchet: staged files cannot be measured without the Harn runtime." >&2
    echo "  Run pnpm run setup:worktree, then retry the commit." >&2
    exit 1
  fi
  echo "SKIPPED: no Harn runtime installed, so file lengths were not checked." >&2
  echo "  Install one with ./scripts/fetch-harn.sh, then re-run. CI still gates this." >&2
  exit 0
fi

status=0
summary() {
  [ -n "${GITHUB_STEP_SUMMARY:-}" ] && printf '%s\n' "$1" >> "${GITHUB_STEP_SUMMARY}"
  return 0
}

staged_paths=""
if [ "${#mode[@]}" -gt 0 ]; then
  staged_paths="$(git diff --cached --name-only --no-renames)"
fi

# A staged run with no staged source or baseline in a ratchet's scope measures
# nothing, so it skips that ratchet's Harn start-up. Reads the ratchet's own args.
staged_scope_touched() {
  local baseline="" exts="" path ext include
  local -a includes=()
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --ext) exts="$2"; shift 2 ;;
      --include) includes+=("$2"); shift 2 ;;
      --baseline) baseline="$2"; shift 2 ;;
      *) shift ;;
    esac
  done
  while IFS= read -r path; do
    [ -n "${path}" ] || continue
    [ "${path}" = "${baseline}" ] && return 0
    # Per-source baseline entries live beside the manifest, one file each.
    case "${path}" in "${baseline%.json}"/*) return 0 ;; esac
    for include in "${includes[@]}"; do
      case "${path}" in "${include}"/*) ;; *) continue ;; esac
      for ext in ${exts//,/ }; do
        case "${path}" in *"${ext}") return 0 ;; esac
      done
    done
  done <<< "${staged_paths}"
  return 1
}

# The ratchet output names every file and its line count, so it IS the summary.
# A check summary that says only which job failed is what sends people looking
# for a way around the gate instead of at the file.
run_ratchet() {
  local label="$1"
  shift
  if [ "${#mode[@]}" -gt 0 ] && ! staged_scope_touched "$@"; then
    echo "${label} file-length ratchet: no applicable staged paths"
    return 0
  fi
  local out
  out="$(./scripts/harnw run scripts/check-file-length-ratchet.harn -- "$@" ${mode[@]+"${mode[@]}"} 2>&1)"
  local rc=$?
  if [ "${rc}" -ne 0 ]; then
    echo "file-length ratchet (${label}): refused; repair the named source or baseline." >&2
  fi
  printf '%s\n' "${out}"
  summary "### ${label} file lengths"
  summary ''
  summary '```text'
  summary "${out}"
  summary '```'
  if [ "${rc}" -ne 0 ]; then
    status=1
    echo "" >&2
    echo "  Split the ${label} file named above. Trimming comments to clear the cap" >&2
    echo "  leaves it the same size and the next change inherits it." >&2
  fi
}

run_ratchet Rust \
  --ext .rs --include crates/burin-tui --label Rust \
  --baseline scripts/config/rust-file-line-baseline.json
run_ratchet TypeScript \
  --ext .ts,.tsx \
  --include site --include burin-portal --include editor-extension --include shared \
  --label TypeScript \
  --baseline scripts/config/ts-file-line-baseline.json
# The Harn ratchet reads the comparison base's blobs inside the sandbox. A
# partial clone fetches them here first, where the network is reachable.
if [ "${#mode[@]}" -eq 0 ] &&
  [ -n "$(git config --get-regexp '^(extensions\.partialclone|remote\..*\.promisor)$')" ] &&
  ! ./scripts/harnw run --no-sandbox scripts/check-file-length-ratchet.harn -- --hydrate; then
  echo "file-length ratchet (Harn): could not hydrate the comparison base." >&2
  status=1
fi
run_ratchet Harn \
  --ext .harn --include scripts --include Sources/BurinCore/Resources \
  --label Harn \
  --baseline scripts/config/harn-file-line-baseline.json

exit "${status}"
