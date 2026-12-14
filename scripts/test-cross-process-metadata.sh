#!/usr/bin/env bash
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "${repo_root}/scripts/ci-resource-limits.sh"
(
  cd "$repo_root"
  ci_resource_limits_swiftpm test --filter MetadataStorageConcurrencyTests/testConcurrentAccessDoesNotRace
  make test ARGS='-p burin-tui-host directory_metadata::tests::cross_process_rust_writer -- --exact'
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

mkdir -p "$proof_root/project/.harn/metadata/facts"
chmod 755 "$proof_root/project/.harn/metadata/facts"
touch "$proof_root/project/.harn/metadata/facts/entries.json.lock.sqlite3"
chmod 644 "$proof_root/project/.harn/metadata/facts/entries.json.lock.sqlite3"
(
  cd "$repo_root"
  BURIN_METADATA_INTEROP_ROOT="$proof_root/project" \
    BURIN_METADATA_INTEROP_READY="$swift_ready" \
    BURIN_METADATA_INTEROP_START="$start_gate" \
    ci_resource_limits_swiftpm test --skip-build --filter MetadataStorageConcurrencyTests/testCrossProcessSwiftWriter
) &
swift_pid=$!
(
  cd "$repo_root"
  BURIN_METADATA_INTEROP_ROOT="$proof_root/project" \
    BURIN_METADATA_INTEROP_READY="$rust_ready" \
    BURIN_METADATA_INTEROP_START="$start_gate" \
    make test ARGS='-p burin-tui-host directory_metadata::tests::cross_process_rust_writer -- --exact'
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
    ci_resource_limits_swiftpm test --skip-build --filter \
    MetadataStorageConcurrencyTests/testCrossProcessResultContainsBothWriters
)
