#!/usr/bin/env bash
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# Both writers run at the same time, so the whole script takes one build slot.
if [[ -z "${BURIN_BUILD_SLOT_HELD:-}" ]]; then exec "$repo_root/scripts/build-slot.sh" "$0" "$@"; fi
swift_test() { make -o host-core -o tui-binary swift-test ARGS="$*"; }
# CI builds the Rust half in another job and names the program here.
rust_writer() {
  local test=directory_metadata::tests::cross_process_rust_writer
  if [[ -n "${BURIN_METADATA_RUST_WRITER:-}" ]]; then "$BURIN_METADATA_RUST_WRITER" "$test" --exact
  else make test ARGS="-p burin-tui-host $test -- --exact"; fi
}
# Compiles both halves, so that the two writers start together.
(
  cd "$repo_root"
  swift_test --filter MetadataStorageConcurrencyTests/testConcurrentAccessDoesNotRace
  rust_writer
)

proof_root="$(mktemp -d "${TMPDIR:-/tmp}/burin-metadata-interop.XXXXXX")"
start_gate="$proof_root/start"
swift_ready="$proof_root/swift-ready"
rust_ready="$proof_root/rust-ready"
cleanup() {
  if [[ -n "${swift_pid:-}" ]]; then kill "$swift_pid" 2>/dev/null || true; fi
  if [[ -n "${rust_pid:-}" ]]; then kill "$rust_pid" 2>/dev/null || true; fi
  rm -rf -- "$proof_root"
}
trap cleanup EXIT

mkdir -p "$proof_root/project"
(
  cd "$repo_root"
  BURIN_METADATA_INTEROP_ROOT="$proof_root/project" \
    BURIN_METADATA_INTEROP_READY="$swift_ready" \
    BURIN_METADATA_INTEROP_START="$start_gate" \
    swift_test --skip-build --filter MetadataStorageConcurrencyTests/testCrossProcessSwiftWriter
) &
swift_pid=$!
(
  cd "$repo_root"
  BURIN_METADATA_INTEROP_ROOT="$proof_root/project" \
    BURIN_METADATA_INTEROP_READY="$rust_ready" \
    BURIN_METADATA_INTEROP_START="$start_gate" \
    rust_writer
) &
rust_pid=$!

for round in {0..31}; do
  for _ in {1..6000}; do
    if [[ -e "$swift_ready-$round" && -e "$rust_ready-$round" ]]; then
      break
    fi
    sleep 0.01
  done
  [[ -e "$swift_ready-$round" && -e "$rust_ready-$round" ]]
  if [[ "$round" == 0 ]]; then
    # Not earlier: the Swift writer prepares the project first.
    mkdir -p "$proof_root/project/.harn/metadata/facts"
    chmod 755 "$proof_root/project/.harn/metadata/facts"
    touch "$proof_root/project/.harn/metadata/facts/entries.json.lock.sqlite3"
    chmod 644 "$proof_root/project/.harn/metadata/facts/entries.json.lock.sqlite3"
  fi
  touch "$start_gate-$round"
  for _ in {1..6000}; do
    if [[ -e "$swift_ready-done-$round" && -e "$rust_ready-done-$round" ]]; then
      break
    fi
    sleep 0.01
  done
  [[ -e "$swift_ready-done-$round" && -e "$rust_ready-done-$round" ]]
done
wait "$swift_pid"
swift_pid=""
wait "$rust_pid"
rust_pid=""

(
  cd "$repo_root"
  BURIN_METADATA_INTEROP_ROOT="$proof_root/project" \
    swift_test --skip-build --filter \
    MetadataStorageConcurrencyTests/testCrossProcessResultContainsBothWriters 2>&1 | tee "$proof_root/result.log"
)
# A skipped test also ends with status 0.
grep "testCrossProcessResultContainsBothWriters.* passed" "$proof_root/result.log" >/dev/null
