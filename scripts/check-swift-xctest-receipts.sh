#!/usr/bin/env bash
set -euo pipefail

source ./scripts/ci-resource-limits.sh
scratch="$(mktemp -d "$PWD/.build/xctest-control.XXXXXX")"
trap 'rm -rf -- "$scratch"' EXIT
mkdir "$scratch/receipts"
BURIN_XCTEST_CONTROL=1 BURIN_XCTEST_RECEIPTS_DIR="$scratch/receipts" \
  ci_resource_limits_swiftpm test --disable-automatic-resolution --skip-build \
    --parallel --filter XCTestReceiptControlTests --xunit-output "$scratch/report.xml"
./scripts/harnw run scripts/check-swift-receipt-control.harn -- "$scratch/report.xml" "$scratch/receipts"
