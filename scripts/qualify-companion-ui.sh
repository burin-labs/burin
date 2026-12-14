#!/bin/bash
# Native SDK adapter. Harn owns the XCTest receipt decision.
set -euo pipefail
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_root"
output="${1:?usage: scripts/qualify-companion-ui.sh <private-output-directory>}"
mkdir -p "$output/reports"
output="$(cd "$output" && pwd)"
reports="$output/reports"
derived="$output/DerivedData"
git rev-parse HEAD > "$reports/source.txt"
xcodebuild -version > "$reports/xcode.txt"
xcodegen --version > "$reports/xcodegen.txt"
xcodegen generate --spec apps/ipad/project.yml --project apps/ipad
simulator="$(xcrun simctl create 'Burin Draw qualification' com.apple.CoreSimulator.SimDeviceType.iPad-Air-11-inch-M4 com.apple.CoreSimulator.SimRuntime.iOS-27-0)"
[[ "$simulator" =~ ^[A-Fa-f0-9-]{36}$ ]] || { echo 'Simulator creation did not return an identity' >&2; exit 1; }
printf '%s\n' "$simulator" > "$reports/simulator-id.txt"
cleanup() {
  for phase in default dark-large; do
    if [[ -d "$reports/$phase.xcresult" ]]; then
      xcrun xcresulttool export attachments --path "$reports/$phase.xcresult" --output-path "$reports/$phase-attachments" >/dev/null 2>&1 || true
    fi
  done
  xcrun simctl shutdown "$simulator" >/dev/null 2>&1 || true
  xcrun simctl delete "$simulator" >/dev/null 2>&1 || true
}
trap cleanup EXIT
# Compile before booting the device, so SDK compilation and guest startup do
# not contend. Each phase then reuses this exact test runner and app artifact.
printf '%s\n' 'Draw qualification: compiling the app and test runners'
xcodebuild -quiet -project apps/ipad/BurinCompanion.xcodeproj -scheme BurinCompanion \
  -sdk iphonesimulator -destination "platform=iOS Simulator,id=$simulator" \
  -derivedDataPath "$derived" -jobs 2 CODE_SIGNING_ALLOWED=NO build-for-testing > "$reports/build.log" 2>&1
runs=("$derived/Build/Products/"*.xctestrun)
[[ ${#runs[@]} -eq 1 && -f "${runs[0]}" ]] || { echo 'Expected exactly one compiled XCTest runner' >&2; exit 1; }
app="$derived/Build/Products/Debug-iphonesimulator/BurinCompanion.app"
shasum -a 256 "$app/BurinCompanion" "$app/BurinCompanion.debug.dylib" > "$reports/artifact.sha256"
printf '%s\n' 'Draw qualification: booting the isolated iPad'
xcrun simctl boot "$simulator"
xcrun simctl bootstatus "$simulator" -b > "$reports/boot.log" 2>&1
run_phase() {
  local phase="$1"
  local test_status=0 receipt_status=0
  shift
  printf 'Draw qualification: executing %s\n' "$phase"
  xcodebuild -quiet -xctestrun "${runs[0]}" -destination "platform=iOS Simulator,id=$simulator" \
    -resultBundlePath "$reports/$phase.xcresult" -jobs 2 -parallel-testing-enabled NO \
    -collect-test-diagnostics never -test-timeouts-enabled YES \
    -default-test-execution-time-allowance 60 -maximum-test-execution-time-allowance 120 \
    "$@" test-without-building > "$reports/$phase.log" 2>&1 || test_status=$?
  # Failed XCTest runs still own useful execution evidence. Publish the same
  # named-case decision before returning either failure; never turn a SDK error
  # into success just because its receipt happens to look complete.
  xcrun xcresulttool get test-results summary --path "$reports/$phase.xcresult" > "$reports/$phase-summary.json"
  xcrun xcresulttool get test-results tests --path "$reports/$phase.xcresult" > "$reports/$phase-tests.json"
  "$repo_root/scripts/harnw" run --read-only-root "$reports" scripts/check-companion-ui-results.harn -- \
    "$phase" "$reports/$phase-summary.json" "$reports/$phase-tests.json" > "$reports/$phase-verdict.json" || receipt_status=$?
  cat "$reports/$phase-verdict.json"
  if [[ "$test_status" -ne 0 ]]; then return "$test_status"; fi
  return "$receipt_status"
}
xcrun simctl ui "$simulator" appearance light
xcrun simctl ui "$simulator" content_size large
# Live-model reply rendering requires its separately retained qualification
# corpus. It is deliberately outside this deterministic UI and persistence run.
printf '%s\n' 'Live-model reply rendering: separate qualification, not passed here.' > "$reports/nonproofs.txt"
run_phase default -skip-testing:BurinCompanionTests/NotebookPersistenceTests/testRenderQualifiedModelRepliesWithTheProductDiagramView
xcrun simctl ui "$simulator" appearance dark
xcrun simctl ui "$simulator" content_size accessibility-extra-extra-extra-large
run_phase dark-large -only-testing:BurinCompanionUITests
