#!/usr/bin/env bash
#
# Deterministic test for scripts/run-harn-smoke-matrix.sh. Stub Harn runtimes,
# so no real binary, no build, and no provider call is involved.
#
# The matrix exists to answer a forward/backward question, and its one
# load-bearing property is that it never reads absence as success. So this test
# proves the shapes that would otherwise pass vacuously:
#
#   1. a candidate whose probe stream DIVERGES is FAIL, named loop_stream_diverged
#   2. a candidate whose probe stream is EMPTY is UNMEASURED, not PASS
#   3. a candidate binary that cannot be identified is UNMEASURED, not PASS
#   4. any UNMEASURED cell makes the whole matrix exit non-zero
#   5. the backward cell stays PASS in the same run as a failing forward cell,
#      so the table pins direction instead of collapsing to one verdict
#
# Case 5 matters on its own: a gate that only reports "something is red" cannot
# tell a broken candidate from a broken baseline, which is the entire point of
# running the two arms together.
set -uo pipefail

repo_root="$(cd "$(dirname "$0")/../.." && pwd)"
tmp_dir="$(mktemp -d)"
trap 'rm -rf "${tmp_dir}"' EXIT

fail() { echo "FAIL: $*" >&2; exit 1; }

# A fake checkout: the script reads .harn-version and the bundled runtime path.
work="${tmp_dir}/checkout"
mkdir -p "${work}/scripts" "${work}/Sources/BurinCore/Resources/bin"
cp "${repo_root}/scripts/run-harn-smoke-matrix.sh" "${work}/scripts/"
echo "v9.9.9" > "${work}/.harn-version"

# A stub probe. The stub runtimes never parse it; it only has to exist so the
# equivalence cell is requested rather than skipped for a missing input.
mkdir -p "${tmp_dir}/harn-src/scripts"
probe="${tmp_dir}/harn-src/scripts/loop_equivalence_probe.harn"
echo "// stub probe" > "${probe}"

# Stub runtimes. Each answers --version and prints a fixed stream for `run`, so
# two runs of one stub are identical and the self-diff control is satisfied.
make_stub() { # name version line... ; no lines means a genuinely empty stream
  local path="${tmp_dir}/$1" version="$2"; shift 2
  {
    echo '#!/usr/bin/env bash'
    echo 'case "$1" in'
    echo "  --version) echo \"harn ${version}\" ;;"
    printf '  run)'
    for line in "$@"; do printf ' echo %s;' "${line}"; done
    echo ' ;;'
    echo '  *) exit 0 ;;'
    echo 'esac'
  } > "${path}"
  chmod +x "${path}"
  echo "${path}"
}

baseline="$(make_stub baseline 9.9.9 line-a line-b line-c)"
agreeing="$(make_stub agreeing 9.9.10 line-a line-b line-c)"
diverging="$(make_stub diverging 9.9.10 line-a line-B line-c)"
empty="$(make_stub empty 9.9.10)"

# A candidate that is executable but answers nothing for --version.
unidentifiable="${tmp_dir}/unidentifiable"
printf '#!/usr/bin/env bash\nexit 0\n' > "${unidentifiable}"
chmod +x "${unidentifiable}"

cp "${baseline}" "${work}/Sources/BurinCore/Resources/bin/harn"

run_matrix() { # candidate -> stdout in $out, status in $status
  out="$("${work}/scripts/run-harn-smoke-matrix.sh" \
    --only equivalence --probe "${probe}" ${1:+--candidate "$1"} 2>&1)"
  status=$?
}

cell() { # arm -> the status word for that arm's equivalence row
  echo "${out}" | awk -v a="$1" '$1==a && $2=="equivalence" {print $3}'
}

# --- 1. an agreeing candidate is a real PASS, and the run is green ------------
run_matrix "${agreeing}"
[ "$(cell forward)" = "PASS" ] || fail "agreeing candidate should PASS, got '$(cell forward)'
${out}"
[ "${status}" -eq 0 ] || fail "an all-measured green matrix should exit 0, got ${status}"

# --- 2. a diverging candidate FAILs and names the check ----------------------
run_matrix "${diverging}"
[ "$(cell forward)" = "FAIL" ] || fail "diverging candidate should FAIL, got '$(cell forward)'
${out}"
grep -q "loop_stream_diverged" <<< "${out}" \
  || fail "a diverging stream must be named loop_stream_diverged:
${out}"
[ "${status}" -ne 0 ] || fail "a failing cell must exit non-zero"

# --- 5. direction is pinned: backward stays PASS beside the failing forward ---
[ "$(cell backward)" = "PASS" ] \
  || fail "the backward cell must stay PASS beside a failing forward cell, got '$(cell backward)'
${out}"

# --- 3. an empty stream is UNMEASURED, never PASS -----------------------------
run_matrix "${empty}"
[ "$(cell forward)" = "UNMEASURED" ] \
  || fail "an empty probe stream must be UNMEASURED, got '$(cell forward)'
${out}"
[ "${status}" -ne 0 ] || fail "an UNMEASURED cell must exit non-zero"

# --- 4. an unidentifiable runtime is UNMEASURED, never PASS -------------------
run_matrix "${unidentifiable}"
[ "$(cell forward)" = "UNMEASURED" ] \
  || fail "an unidentifiable runtime must be UNMEASURED, got '$(cell forward)'
${out}"
[ "${status}" -ne 0 ] || fail "an unidentifiable runtime must exit non-zero"

# --- 6. the pipeline-tests count comes from the structured report ------------
# A runtime whose `test` writes a report with executed cases is PASS with that
# count, whatever its human summary says; one that writes no report is
# UNMEASURED. Each runtime prints a summary line the old prose parser would
# have misread, so a regression to parsing prose fails here.
make_test_stub() { # name cases ; empty cases writes no report
  local path="${tmp_dir}/$1" cases="$2"
  {
    echo '#!/usr/bin/env bash'
    echo 'case "$1" in'
    echo '  --version) echo "harn 9.9.10" ;;'
    echo '  test)'
    echo '    echo "7 passed, 0 skipped, 7 total"'
    if [ -n "${cases}" ]; then
      echo '    while [ $# -gt 0 ]; do [ "$1" = --json-out ] && out="$2"; shift; done'
      echo "    printf '{\"summary\":{\"total\":${cases},\"passed\":${cases},\"failed\":0}}' > \"\${out}\""
    fi
    echo '    ;;'
    echo '  *) exit 0 ;;'
    echo 'esac'
  } > "${path}"
  chmod +x "${path}"
  echo "${path}"
}
mkdir -p "${work}/Sources/BurinCore/Resources/pipeline-tests/tests"
reporting="$(make_test_stub reporting 3)"
silent="$(make_test_stub silent "")"
pipeline_cell() { # arm -> "status checks=N" for that arm's pipeline-tests row
  echo "${out}" | awk -v a="$1" '$1==a && $2=="pipeline-tests" {print $3, $4}'
}
cp "${reporting}" "${work}/Sources/BurinCore/Resources/bin/harn"
out="$("${work}/scripts/run-harn-smoke-matrix.sh" --only pipeline-tests --candidate "${silent}" 2>&1)"
status=$?
[ "$(pipeline_cell backward)" = "PASS checks=3" ] \
  || fail "a runtime reporting 3 executed cases should PASS with checks=3, got '$(pipeline_cell backward)'
${out}"
[ "$(pipeline_cell forward | awk '{print $1}')" = "UNMEASURED" ] \
  || fail "a runtime that wrote no report must be UNMEASURED, got '$(pipeline_cell forward)'
${out}"
[ "${status}" -ne 0 ] || fail "an UNMEASURED pipeline-tests cell must exit non-zero"
cp "${baseline}" "${work}/Sources/BurinCore/Resources/bin/harn"

# --- the census line reports the shape, not just a verdict --------------------
grep -qE "cells: [0-9]+ total = [0-9]+ measured \([0-9]+ failed\) / [0-9]+ UNMEASURED" <<< "${out}" \
  || fail "the summary must report measured/failed/unmeasured counts:
${out}"

# A clean gauntlet build belongs to the canonical producer, which prepares
# the native bridge and judges its own report. Raw Swift must never run here.
mkdir -p "${tmp_dir}/commands"
cat > "${tmp_dir}/commands/swift" <<'EOF'
#!/usr/bin/env bash
echo "raw Swift bypassed the gauntlet producer" >&2
exit 92
EOF
cat > "${work}/scripts/run-first-run-gauntlet.sh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$*" >> "${GAUNTLET_PRODUCER_CALLS}"
printf '{"stages":[{"id":"fixture-stage","status":"passed"}]}' > "${FIRST_RUN_GAUNTLET_REPORT}"
exit "${GAUNTLET_PRODUCER_EXIT:-0}"
EOF
chmod +x "${tmp_dir}/commands/swift" "${work}/scripts/run-first-run-gauntlet.sh"
export GAUNTLET_PRODUCER_CALLS="${tmp_dir}/producer-calls"
out="$(PATH="${tmp_dir}/commands:${PATH}" "${work}/scripts/run-harn-smoke-matrix.sh" \
  --only gauntlet --candidate "${agreeing}" 2>&1)"
status=$?
[ "${status}" -eq 0 ] || fail "the canonical producer must run both gauntlet arms:
${out}"
[ "$(wc -l < "${GAUNTLET_PRODUCER_CALLS}" | tr -d ' ')" -eq 2 ] \
  || fail "both arms must reach the owning gauntlet producer"
grep -Fxq -- "--harn ${work}/Sources/BurinCore/Resources/bin/harn" "${GAUNTLET_PRODUCER_CALLS}" \
  || fail "the backward arm must pass its captured runtime to the producer"
grep -Fxq -- "--harn ${agreeing}" "${GAUNTLET_PRODUCER_CALLS}" \
  || fail "the forward arm must pass its captured runtime to the producer"

# A report with passed stages cannot excuse the producer's failed verdict.
out="$(GAUNTLET_PRODUCER_EXIT=7 PATH="${tmp_dir}/commands:${PATH}" \
  "${work}/scripts/run-harn-smoke-matrix.sh" --only gauntlet --candidate "${agreeing}" 2>&1)"
status=$?
[ "${status}" -ne 0 ] || fail "a failed producer with a nonempty green-looking report must refuse"
grep -q 'producer exited 7' <<< "${out}" \
  || fail "the refused producer verdict must remain visible:
${out}"

echo "PASS test_run_harn_smoke_matrix_sh.sh"
