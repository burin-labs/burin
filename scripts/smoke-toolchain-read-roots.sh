#!/usr/bin/env bash
#
# Live smoke for the toolchain read-root registry, runnable on any host.
#
# What it proves: a tree named by a row in spec/toolchain-read-roots.toml is
# readable to a real confined child, and a tree not named by one is refused.
# Both trees live under the same fake $HOME and are read by the same
# interpreter in the same spawn, so READABLE is attributable to the registry
# rather than to a sandbox that simply is not confining anything.
#
# It also checks a selected setup-python installation under a runner's home:
# that installation is readable, its sibling is denied, and writes are denied.
# This is separate from the historical PYTHONUSERBASE relocation in Harn.
#
# Usage:
#   scripts/smoke-toolchain-read-roots.sh
#
# Requires python3 on PATH and a host sandbox mechanism (seatbelt on macOS,
# Landlock on Linux). It refuses to report success when either is missing,
# because a skipped run and a passing run must never look alike.

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

TEST_NAME="a_registry_row_is_what_makes_a_home_anchored_tree_readable"
SELECTED_TEST_NAME="a_selected_toolchain_installation_is_readable_without_its_sibling"
LOG="$(mktemp -t toolchain-read-roots-smoke)"
trap 'rm -f "$LOG"' EXIT

echo "== registry =="
"$ROOT/scripts/harnw" run scripts/generate-toolchain-read-roots.harn -- --check

echo
echo "== live confined child =="
set +e
make test ARGS="-p burin-tui-engine --test toolchain_read_root_registry -- --nocapture" \
  >"$LOG" 2>&1
STATUS=$?
set -e

cat "$LOG"

if [ "$STATUS" -ne 0 ]; then
  echo
  echo "FAIL: the live smoke did not pass (exit $STATUS)."
  exit "$STATUS"
fi

# A green exit is not yet evidence. cargo/nextest reports success for a run that
# selected zero tests, and this test skips itself by design on a host with no
# python3 or no sandbox mechanism. Demand the named test in the output before
# calling anything proved.
if grep -q "SKIPPED" "$LOG"; then
  echo
  echo "INCONCLUSIVE: the test skipped itself. Reason above."
  echo "Nothing was proved. Install python3, or run on a host with seatbelt or Landlock."
  exit 2
fi

if ! grep -q "$TEST_NAME" "$LOG" || ! grep -q "$SELECTED_TEST_NAME" "$LOG"; then
  echo
  echo "INCONCLUSIVE: both registry probes must appear in the output; the green exit"
  echo "is the exit status of a run that selected zero tests. Nothing was proved."
  exit 2
fi

echo
echo "PASS: a registry row made the tree readable, and an unregistered sibling was refused."
