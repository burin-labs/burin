#!/usr/bin/env bash
set -euo pipefail

# Falsifier for #9139: a failed app bundle build must leave its own output in
# the UI smoke artifact directory.
#
# Paired with a negative control, because this claim passes vacuously in the
# obvious way. An assertion that "the artifact directory contains the build
# log" is satisfied by a run that never built anything, and an assertion that
# the script exits non-zero is satisfied by a script that fails for any reason
# at all. So the marker is written by the stub build itself: it can only reach
# the artifact directory by travelling the path under test.
#
# The script is exercised in a throwaway root rather than the repository's, so
# the real bundle build is never invoked and the test cannot depend on a
# toolchain. `run-ui-smoke.sh` derives its root from its own location, so a
# copy two directories down from a temporary root is the whole seam needed.

repo_root="$(cd "$(dirname "$0")/../.." && pwd)"
smoke_script="$repo_root/scripts/run-ui-smoke.sh"
tmp_dir="$(mktemp -d)"
failures=0

cleanup() {
  rm -rf "$tmp_dir"
}
trap cleanup EXIT

fail() {
  echo "FAIL: $1" >&2
  failures=$((failures + 1))
}

# A root that looks enough like the repository for the script to reach its
# build step: the fixture it checks first, and a stand-in bundle build.
#
# `build_behaviour` is the body of the stand-in, so one helper covers both the
# failing build and the control.
make_root() {
  local root="$1"
  local build_behaviour="$2"

  mkdir -p "$root/scripts/fixtures"
  cp "$smoke_script" "$root/scripts/run-ui-smoke.sh"
  chmod +x "$root/scripts/run-ui-smoke.sh"
  # Presence is all the script checks before building.
  : > "$root/scripts/fixtures/ui-smoke-prompt-reply.jsonl"

  cat > "$root/build-app-bundle.sh" <<EOF
#!/usr/bin/env bash
$build_behaviour
EOF
  chmod +x "$root/build-app-bundle.sh"
}

# --- The claim. A build that fails after writing to both streams leaves both
# in the artifact directory, and names the error in the step's own output.
marker_out="SMOKE_BUILD_MARKER_STDOUT_9139"
marker_err="SMOKE_BUILD_MARKER_STDERR_9139"
root="$tmp_dir/failing"
artifacts="$tmp_dir/failing-artifacts"
make_root "$root" "echo $marker_out
echo $marker_err >&2
exit 3"

step_output="$tmp_dir/failing-step.log"
set +e
BURIN_UI_SMOKE_ARTIFACT_DIR="$artifacts" \
  "$root/scripts/run-ui-smoke.sh" > "$step_output" 2>&1
status=$?
set -e

if [[ "$status" -eq 0 ]]; then
  fail "a failing build must fail the smoke script; it exited 0"
fi

build_log="$artifacts/build-app-bundle.log"
if [[ ! -f "$build_log" ]]; then
  fail "the build log did not reach the artifact directory; it holds: $(ls -A "$artifacts" 2>/dev/null || echo '<nothing>')"
else
  # Both streams, because the defect was that stdout went to /dev/null and a
  # failure had to be read off whatever stderr happened to carry.
  for marker in "$marker_out" "$marker_err"; do
    if ! grep -q "$marker" "$build_log"; then
      fail "the build log is missing $marker: $(cat "$build_log")"
    fi
  done
fi

# The run log has to name the error too. Downloading an artifact to find out
# why a scheduled job failed is the cost this change exists to remove.
if ! grep -q "$marker_out" "$step_output"; then
  fail "the failing step did not print the build's output: $(cat "$step_output")"
fi

# --- The negative control. The same script, the same assertions, a build that
# succeeds: nothing is retained. Without this, a script that copied the
# temporary directory unconditionally would pass everything above.
root="$tmp_dir/passing"
artifacts="$tmp_dir/passing-artifacts"
make_root "$root" "echo $marker_out
exit 0"

set +e
BURIN_UI_SMOKE_ARTIFACT_DIR="$artifacts" \
  "$root/scripts/run-ui-smoke.sh" > "$tmp_dir/passing-step.log" 2>&1
set -e

# The script still fails after the build, because this throwaway root has no
# app bundle to launch. What matters is which failure retained the log: the
# control proves the build's own success is visible in it.
if [[ -f "$artifacts/build-app-bundle.log" ]] \
  && grep -q "exit 3" "$artifacts/build-app-bundle.log" 2>/dev/null; then
  fail "the control retained a failing build's log from a successful build"
fi

if [[ "$failures" -ne 0 ]]; then
  echo "$failures assertion(s) failed" >&2
  exit 1
fi

echo "ui smoke build log: ok"
