#!/usr/bin/env bash
#
# Forward/backward smoke matrix for the Harn <-> Burin seam.
#
# Burin pins one Harn runtime and ships against it. Two questions decide
# whether a repin or a release is safe, and they are not the same question:
#
#   FORWARD   a NEW Harn under the CURRENT Burin. This is the repin question.
#             Burin's pipelines, its host builtins and its first-run path have
#             not moved; the runtime under them has. Run it before every repin.
#
#   BACKWARD  the CURRENT pinned Harn under a NEW Burin. This is the release
#             question. Burin moved; the runtime a user already has, or the one
#             the release bundles, has not. Run it before every release.
#
# One command runs both sides and prints a per-cell table.
#
# Usage:
#   scripts/run-harn-smoke-matrix.sh                       # backward only: the pinned runtime
#   scripts/run-harn-smoke-matrix.sh --candidate <harn>    # both arms
#   scripts/run-harn-smoke-matrix.sh --candidate <harn> --live --env-file .env
#   scripts/run-harn-smoke-matrix.sh --probe <loop_equivalence_probe.harn>
#   scripts/run-harn-smoke-matrix.sh --only gauntlet,pipeline-tests
#
# Options:
#   --candidate <path>  the Harn binary to test FORWARD. Absent, only the
#                       backward arm runs and every forward cell is UNMEASURED.
#   --probe <path>      harn's scripts/loop_equivalence_probe.harn from a Harn
#                       checkout. Absent, the equivalence cell is UNMEASURED.
#   --live              add the live_provider_turn cell. Spends real money.
#   --env-file <path>   provider credentials for --live.
#   --only <list>       comma-separated subset of:
#                       gauntlet,pipeline-tests,equivalence,live
#   --json <path>       also write the matrix as JSON.
#
# WHY EVERY CELL PRINTS A COUNT
#
# A cell that ran zero checks exits 0 on every runner in this repository:
# `harn test` over a directory with no test attribute runs nothing and reports
# success, a suite whose parse failed reports one failure and drops the rest,
# and a piped command reports the exit status of the pipe. Absence would read
# as success. So each cell reports the number of checks it actually executed,
# and a cell whose count is zero is UNMEASURED, never PASS. UNMEASURED is a
# non-zero exit for the whole matrix: not knowing is not the same as passing.
#
# Each cell also prints the version and sha256 of the runtime it used, taken
# from the binary it was about to invoke. A matrix that cannot say which binary
# produced a green is not evidence about that binary.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
cd "${ROOT_DIR}"
export HARN_SECRET_PROVIDERS=env

CANDIDATE_HARN=""
PROBE_PATH=""
LIVE=0
ENV_FILE=""
ONLY=""
JSON_OUT=""

while [ $# -gt 0 ]; do
  case "$1" in
    --candidate) CANDIDATE_HARN="${2:?--candidate needs a path}"; shift 2 ;;
    --probe)     PROBE_PATH="${2:?--probe needs a path}"; shift 2 ;;
    --env-file)  ENV_FILE="${2:?--env-file needs a path}"; shift 2 ;;
    --only)      ONLY="${2:?--only needs a list}"; shift 2 ;;
    --json)      JSON_OUT="${2:?--json needs a path}"; shift 2 ;;
    --live)      LIVE=1; shift ;;
    -h|--help)   sed -n '2,48p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "run-harn-smoke-matrix: unknown argument $1" >&2; exit 2 ;;
  esac
done

PINNED_HARN="${ROOT_DIR}/Sources/BurinCore/Resources/bin/harn"
PINNED_VERSION="$(tr -d '[:space:]' < "${ROOT_DIR}/.harn-version" 2>/dev/null || echo unknown)"

WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/harn-smoke-matrix.XXXXXX")"
trap 'rm -rf "${WORK_DIR}"' EXIT

ROWS=()
EXIT_STATUS=0

wants() {
  [ -z "${ONLY}" ] && return 0
  case ",${ONLY}," in *",$1,"*) return 0 ;; *) return 1 ;; esac
}

# Identify a runtime before using it. A cell that cannot name its binary is
# reported as UNMEASURED rather than run, because its result would not be
# attributable to any version.
identify() {
  local bin="$1"
  if [ ! -x "${bin}" ]; then echo "MISSING"; return 1; fi
  local v sha
  v="$("${bin}" --version 2>/dev/null | head -1)" || v=""
  sha="$(shasum -a 256 "${bin}" 2>/dev/null | cut -c1-12)"
  [ -n "${v}" ] || { echo "UNIDENTIFIED"; return 1; }
  echo "${v} sha=${sha}"
}

record() {
  # arm | cell | status | checks | wall_s | detail
  ROWS+=("$1|$2|$3|$4|$5|$6")
  case "$3" in PASS) ;; *) EXIT_STATUS=1 ;; esac
  printf '%-9s %-16s %-10s checks=%-6s %5ss  %s\n' "$1" "$2" "$3" "$4" "$5" "$6"
}

unmeasured() { record "$1" "$2" "UNMEASURED" 0 0 "$3"; }

# ---------------------------------------------------------------- equivalence
#
# Runs harn's checked-in loop-equivalence probe (harn#7891) on both runtimes
# and diffs the normalized event streams. The probe's own contract requires a
# same-binary self-diff first: two runs of ONE binary must be identical, or any
# A/B result from it is meaningless. That control runs here and a dirty
# self-diff fails the cell instead of being reported as a regression.
cell_equivalence() {
  wants equivalence || return 0
  if [ -z "${PROBE_PATH}" ] || [ ! -f "${PROBE_PATH}" ]; then
    unmeasured both equivalence "no --probe path; pass harn's scripts/loop_equivalence_probe.harn"
    return 0
  fi
  local probe_dir probe_file start checks=0
  probe_dir="$(cd "$(dirname "${PROBE_PATH}")/.." && pwd)"
  probe_file="scripts/$(basename "${PROBE_PATH}")"
  start=$(date +%s)

  local id_pinned; id_pinned="$(identify "${PINNED_HARN}")" || {
    unmeasured backward equivalence "pinned runtime not identifiable at ${PINNED_HARN}"; return 0; }

  ( cd "${probe_dir}" && "${PINNED_HARN}" run "${probe_file}" ) > "${WORK_DIR}/base1.txt" 2>"${WORK_DIR}/base1.err"
  ( cd "${probe_dir}" && "${PINNED_HARN}" run "${probe_file}" ) > "${WORK_DIR}/base2.txt" 2>"${WORK_DIR}/base2.err"
  local base_lines; base_lines=$(wc -l < "${WORK_DIR}/base1.txt" | tr -d ' ')
  if [ "${base_lines}" -eq 0 ]; then
    unmeasured backward equivalence "pinned probe produced an empty stream: $(head -1 "${WORK_DIR}/base1.err")"
    return 0
  fi
  checks=$((checks + 1))
  if ! diff -q "${WORK_DIR}/base1.txt" "${WORK_DIR}/base2.txt" >/dev/null; then
    record backward equivalence FAIL "${checks}" $(( $(date +%s) - start )) \
      "self_diff_dirty: the pinned runtime differs from itself, the probe is contaminated"
    return 0
  fi
  record backward equivalence PASS "${checks}" $(( $(date +%s) - start )) \
    "${base_lines}-line stream, self-diff clean (${id_pinned})"

  [ -n "${CANDIDATE_HARN}" ] || { unmeasured forward equivalence "no --candidate runtime"; return 0; }
  local id_cand; id_cand="$(identify "${CANDIDATE_HARN}")" || {
    unmeasured forward equivalence "candidate runtime not identifiable at ${CANDIDATE_HARN}"; return 0; }

  start=$(date +%s); checks=0
  ( cd "${probe_dir}" && "${CANDIDATE_HARN}" run "${probe_file}" ) > "${WORK_DIR}/cand1.txt" 2>"${WORK_DIR}/cand1.err"
  ( cd "${probe_dir}" && "${CANDIDATE_HARN}" run "${probe_file}" ) > "${WORK_DIR}/cand2.txt" 2>"${WORK_DIR}/cand2.err"
  local cand_lines; cand_lines=$(wc -l < "${WORK_DIR}/cand1.txt" | tr -d ' ')
  if [ "${cand_lines}" -eq 0 ]; then
    unmeasured forward equivalence "candidate probe produced an empty stream: $(head -1 "${WORK_DIR}/cand1.err")"
    return 0
  fi
  checks=$((checks + 1))
  if ! diff -q "${WORK_DIR}/cand1.txt" "${WORK_DIR}/cand2.txt" >/dev/null; then
    record forward equivalence FAIL "${checks}" $(( $(date +%s) - start )) \
      "self_diff_dirty on the candidate runtime"
    return 0
  fi
  checks=$((checks + 1))
  if diff -q "${WORK_DIR}/base1.txt" "${WORK_DIR}/cand1.txt" >/dev/null; then
    record forward equivalence PASS "${checks}" $(( $(date +%s) - start )) \
      "run-loop streams identical across runtimes (${id_cand})"
  else
    record forward equivalence FAIL "${checks}" $(( $(date +%s) - start )) \
      "loop_stream_diverged: $(diff "${WORK_DIR}/base1.txt" "${WORK_DIR}/cand1.txt" | head -1 | cut -c1-100)"
  fi
}

# -------------------------------------------------------------- pipeline tests
#
# Burin's own .harn pipelines and pipeline-tests, executed by the runtime under
# test. This is the seam itself: Burin-owned pipeline source, Harn-owned VM.
run_pipeline_tests() {
  local arm="$1" harn_bin="$2"
  local log="${WORK_DIR}/pt-${arm}.log" report="${WORK_DIR}/pt-${arm}.json"
  local id; id="$(identify "${harn_bin}")" || { unmeasured "${arm}" pipeline-tests "runtime not identifiable at ${harn_bin}"; return 0; }
  local start; start=$(date +%s)
  local state="${ROOT_DIR}/Sources/BurinCore/Resources/pipeline-tests/tests/.harn-state"
  local tmp="${ROOT_DIR}/.build/harn-test-tmp"
  mkdir -p "${tmp}"
  HARN_STATE_DIR="${state}" TMPDIR="${tmp}" \
    "${harn_bin}" test "${ROOT_DIR}/Sources/BurinCore/Resources/pipeline-tests/tests/" --parallel \
    --json-out "${report}" > "${log}" 2>&1
  local rc=$? wall=$(( $(date +%s) - start ))
  # Read the executed-case count, not the exit code. `harn test` over a
  # directory whose files carry no test attribute runs zero cases and exits 0.
  # The count comes from the structured report; the human summary line changes
  # wording between Harn releases.
  local passed total
  passed="$(jq -r '.summary.passed // 0' "${report}" 2>/dev/null)"
  total="$(jq -r '.summary.total // 0' "${report}" 2>/dev/null)"
  passed="${passed:-0}"; total="${total:-0}"
  if [ "${total}" -eq 0 ]; then
    unmeasured "${arm}" pipeline-tests "no case count in output; first line: $(head -1 "${log}" | cut -c1-90)"
    return 0
  fi
  if [ "${rc}" -ne 0 ] || [ "${passed}" != "${total}" ]; then
    local first; first="$(grep -m1 -E '^\s*.?\[?[0-9;]*m?FAIL' "${log}" | sed 's/\x1b\[[0-9;]*m//g' | cut -c1-110)"
    record "${arm}" pipeline-tests FAIL "${total}" "${wall}" "${first:-exit ${rc} with no FAIL line} (${id})"
  else
    record "${arm}" pipeline-tests PASS "${total}" "${wall}" "${id}"
  fi
}

cell_pipeline_tests() {
  wants pipeline-tests || return 0
  run_pipeline_tests backward "${PINNED_HARN}"
  if [ -z "${CANDIDATE_HARN}" ]; then
    unmeasured forward pipeline-tests "no --candidate runtime"
    return 0
  fi
  # Swap the bundled runtime for the candidate, run, and always restore. The
  # pinned copy is restored in the trap as well, so an interrupted run does not
  # leave the checkout pointing at an unpinned binary.
  local backup="${WORK_DIR}/pinned-harn.bak"
  cp "${PINNED_HARN}" "${backup}" || { unmeasured forward pipeline-tests "cannot back up the pinned runtime"; return 0; }
  cp "${CANDIDATE_HARN}" "${PINNED_HARN}"
  trap 'cp -f "'"${backup}"'" "'"${PINNED_HARN}"'" 2>/dev/null; rm -rf "${WORK_DIR}"' EXIT
  run_pipeline_tests forward "${PINNED_HARN}"
  cp -f "${backup}" "${PINNED_HARN}"
  trap 'rm -rf "${WORK_DIR}"' EXIT
}

# -------------------------------------------------------------------- gauntlet
#
# The offline first-run gauntlet, pointed at each runtime with --harn. This
# covers the path `swift test` never reaches: session assembly, runtime
# projection, credential grants, and the first turn.
run_gauntlet() {
  local arm="$1" harn_bin="$2" extra=("${@:3}")
  local id; id="$(identify "${harn_bin}")" || { unmeasured "${arm}" gauntlet "runtime not identifiable at ${harn_bin}"; return 0; }
  local report="${WORK_DIR}/gauntlet-${arm}.json" log="${WORK_DIR}/gauntlet-${arm}.log"
  local start; start=$(date +%s)
  FIRST_RUN_GAUNTLET_REPORT="${report}" \
    "${SCRIPT_DIR}/run-first-run-gauntlet.sh" --harn "${harn_bin}" "${extra[@]}" > "${log}" 2>&1
  local producer_exit=$?
  local wall=$(( $(date +%s) - start ))
  if [ ! -s "${report}" ]; then
    unmeasured "${arm}" gauntlet "the gauntlet wrote no report"
    return 0
  fi
  # Count executed stages from the report. A binary that resolved no stages
  # also exits 0, so the exit code is not the gate.
  local executed failed first
  executed="$(python3 -c "
import json,sys
d=json.load(open('${report}'))
st=[s for s in d.get('stages',[]) if s.get('status')!='skipped']
print(len(st))" 2>/dev/null)"
  failed="$(python3 -c "
import json
d=json.load(open('${report}'))
print(sum(1 for s in d.get('stages',[]) if s.get('status')=='failed'))" 2>/dev/null)"
  first="$(python3 -c "
import json
d=json.load(open('${report}'))
for s in d.get('stages',[]):
    if s.get('status')=='failed':
        print(s.get('id',''), '['+str(s.get('cause',''))+']', str(s.get('detail',''))[:90]); break" 2>/dev/null)"
  executed="${executed:-0}"; failed="${failed:-0}"
  if [ "${executed}" -eq 0 ]; then
    unmeasured "${arm}" gauntlet "the report lists no executed stage"
    return 0
  fi
  if [ "${producer_exit}" -ne 0 ]; then
    record "${arm}" gauntlet FAIL "${executed}" "${wall}" "gauntlet producer exited ${producer_exit}: ${first}"
  elif [ "${failed}" -gt 0 ]; then
    record "${arm}" gauntlet FAIL "${executed}" "${wall}" "${first}"
  else
    record "${arm}" gauntlet PASS "${executed}" "${wall}" "${id}"
  fi
}

cell_gauntlet() {
  wants gauntlet || return 0
  run_gauntlet backward "${PINNED_HARN}"
  if [ -n "${CANDIDATE_HARN}" ]; then
    run_gauntlet forward "${CANDIDATE_HARN}"
  else
    unmeasured forward gauntlet "no --candidate runtime"
  fi
}

# ------------------------------------------------------------------ live turn
#
# One real-provider turn per runtime. Off by default because it spends.
cell_live() {
  wants live || return 0
  if [ "${LIVE}" -eq 0 ]; then
    unmeasured both live "not requested; pass --live to take one real-provider turn"
    return 0
  fi
  local extra=(--live)
  [ -n "${ENV_FILE}" ] && extra+=(--env-file "${ENV_FILE}")
  run_gauntlet backward-live "${PINNED_HARN}" "${extra[@]}"
  if [ -n "${CANDIDATE_HARN}" ]; then
    run_gauntlet forward-live "${CANDIDATE_HARN}" "${extra[@]}"
  else
    unmeasured forward-live live "no --candidate runtime"
  fi
}

echo "Harn <-> Burin forward/backward smoke matrix"
echo "  repo           ${ROOT_DIR}"
echo "  pinned         ${PINNED_VERSION} -> $(identify "${PINNED_HARN}" || echo 'NOT IDENTIFIABLE')"
if [ -n "${CANDIDATE_HARN}" ]; then
  echo "  candidate      $(identify "${CANDIDATE_HARN}" || echo 'NOT IDENTIFIABLE')"
else
  echo "  candidate      (none; forward cells will be UNMEASURED)"
fi
echo
printf '%-9s %-16s %-10s %-13s %6s  %s\n' ARM CELL STATUS CHECKS WALL DETAIL
echo "----------------------------------------------------------------------------"

cell_equivalence
cell_pipeline_tests
cell_gauntlet
cell_live

echo "----------------------------------------------------------------------------"
measured=0; unm=0; failed=0
for r in "${ROWS[@]}"; do
  case "$(echo "${r}" | cut -d'|' -f3)" in
    PASS) measured=$((measured+1)) ;;
    FAIL) failed=$((failed+1)); measured=$((measured+1)) ;;
    UNMEASURED) unm=$((unm+1)) ;;
  esac
done
echo "cells: $(( measured + unm )) total = ${measured} measured (${failed} failed) / ${unm} UNMEASURED"

if [ -n "${JSON_OUT}" ]; then
  {
    echo '{"schema":"burin.harn_smoke_matrix.v1","pinned":"'"${PINNED_VERSION}"'","cells":['
    sep=""
    for r in "${ROWS[@]}"; do
      IFS='|' read -r a c s k w d <<< "${r}"
      printf '%s{"arm":"%s","cell":"%s","status":"%s","checks":%s,"wall_s":%s,"detail":%s}' \
        "${sep}" "${a}" "${c}" "${s}" "${k}" "${w}" "$(python3 -c 'import json,sys;print(json.dumps(sys.argv[1]))' "${d}")"
      sep=","
    done
    echo ']}'
  } > "${JSON_OUT}"
  echo "matrix json: ${JSON_OUT}"
fi

if [ "${unm}" -gt 0 ]; then
  echo "UNMEASURED cells are not passes. Supply the missing input or accept the gap explicitly." >&2
fi
exit "${EXIT_STATUS}"
