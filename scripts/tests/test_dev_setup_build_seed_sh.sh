#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd -P)"
TMP="$(mktemp -d)"
trap 'rm -rf "${TMP}"' EXIT
REPO="${TMP}/repo"
FAKE_BIN="${TMP}/bin"
mkdir -p "${REPO}/scripts/lib" "${REPO}/scripts/release" "${REPO}/Sources" "${REPO}/crates/burin-tui/src" "${FAKE_BIN}"
cp "${ROOT}/scripts/dev-setup.sh" "${ROOT}/scripts/build-tree-seed.sh" \
  "${ROOT}/scripts/tui-cargo.sh" "${ROOT}/scripts/lint-swift.ts" "${ROOT}/scripts/build-slot.sh" "${REPO}/scripts/"
cp "${ROOT}/scripts/lib/build-slot-lock.py" "${REPO}/scripts/lib/"
cp "${ROOT}/scripts/release/harn-payload-identity.ts" "${REPO}/scripts/release/"
cp "${ROOT}/scripts/lib/harn-cargo-lock.ts" "${ROOT}/scripts/lib/harn-version.ts" "${REPO}/scripts/lib/"
cp "${ROOT}/.harn-version" "${REPO}/"
if [[ -f "${ROOT}/.harn-revision" ]]; then cp "${ROOT}/.harn-revision" "${REPO}/"; fi

printf '%s\n' '// fixture' > "${REPO}/Package.swift"
printf '%s\n' '{"pins":[]}' > "${REPO}/Package.resolved"
printf '%s\n' '0.65.1' > "${REPO}/.swiftlint-version"
printf '%s\n' 'fixture' > "${REPO}/Sources/F.swift"
printf '%s\n' '[workspace]' > "${REPO}/crates/burin-tui/Cargo.toml"
cp "${ROOT}/crates/burin-tui/Cargo.lock" "${REPO}/crates/burin-tui/"
cp "${ROOT}/crates/burin-tui/rust-toolchain.toml" "${REPO}/crates/burin-tui/"
printf '%s\n' 'fn main() {}' > "${REPO}/crates/burin-tui/src/main.rs"
printf '%s\n' \
  'ci_resource_limits_swiftpm() {' \
  '  swift "$@"' \
  '}' \
  > "${REPO}/scripts/ci-resource-limits.sh"

# shellcheck disable=SC2016
printf '%s\n' \
  '#!/usr/bin/env bash' \
  'set -euo pipefail' \
  'if [[ "${1:-}" == package ]]; then mkdir -p .build; exit 0; fi' \
  '[[ "${1:-}" == build ]]' \
  'scratch=""; profile=debug' \
  'while [[ "$#" -gt 0 ]]; do' \
  '  case "$1" in' \
  '    --scratch-path) scratch="$2"; shift 2 ;;' \
  '    --configuration) profile="$2"; shift 2 ;;' \
  '    *) shift ;;' \
  '  esac' \
  'done' \
  'if [[ -f "$scratch/$profile/dependency.swiftmodule" ]]; then state=warm; else state=cold; fi' \
  'printf "swift:%s\n" "$state" >> "$BUILD_LOG"' \
  'mkdir -p "$scratch/$profile"' \
  'printf linked > "$scratch/$profile/burin-gauntlet"' \
  'printf dependency > "$scratch/$profile/dependency.swiftmodule"' \
  > "${FAKE_BIN}/swift"

printf '%s\n' \
  '#!/usr/bin/env bash' \
  'set -euo pipefail' \
  '[[ "$#" -eq 1 && "$1" == version ]]' \
  'printf "swiftlint:version\n" >> "$BUILD_LOG"' \
  'printf "0.65.1\n"' \
  > "${FAKE_BIN}/swiftlint"

# shellcheck disable=SC2016
printf '%s\n' \
  '#!/usr/bin/env bash' \
  'set -euo pipefail' \
  'action="${1:-}"' \
  'if [[ "$action" == fetch ]]; then printf "rust:fetch\n" >> "$BUILD_LOG"; exit 0; fi' \
  'if [[ "$action" == clean ]]; then' \
  '  while [[ "$#" -gt 0 ]]; do' \
  '    if [[ "$1" == --target-dir ]]; then target="$2"; shift 2; continue; fi' \
  '    shift' \
  '  done' \
  '  rm -f -- "$target/debug/deps/libworkspace.rlib" "$target/debug/burin"' \
  '  exit 0' \
  'fi' \
  '[[ "$action" == build ]]' \
  'if [[ -f "$CARGO_TARGET_DIR/debug/deps/libdependency.rlib" ]]; then state=warm; else state=cold; fi' \
  'printf "rust:%s\n" "$state" >> "$BUILD_LOG"' \
  'mkdir -p "$CARGO_TARGET_DIR/debug/deps"' \
  'printf dependency > "$CARGO_TARGET_DIR/debug/deps/libdependency.rlib"' \
  'printf workspace > "$CARGO_TARGET_DIR/debug/deps/libworkspace.rlib"' \
  'printf linked > "$CARGO_TARGET_DIR/debug/burin"' \
  > "${FAKE_BIN}/cargo"
chmod +x "${REPO}/scripts/dev-setup.sh" "${REPO}/scripts/build-tree-seed.sh" \
  "${REPO}/scripts/tui-cargo.sh" \
  "${FAKE_BIN}/swift" "${FAKE_BIN}/swiftlint" "${FAKE_BIN}/cargo"

export PATH="${FAKE_BIN}:${PATH}"
export BUILD_LOG="${TMP}/build.log"
export BURIN_BUILD_TREE_SEED_KEY=fixture-toolchain
export BURIN_BUILD_TREE_SEED_TEST_COPY=1
export BURIN_BUILD_TREE_SEED_STORAGE_ROOT="${TMP}/storage"
export BURIN_CODEX_WARM_BUILDS=1
export BURIN_BUILD_SLOT_DISABLED=1
export RUSTC_WRAPPER=''

export BURIN_CODEX_SETUP_STATE_DIR="${TMP}/state-1"
export SWIFT_BUILD_SCRATCH_PATH="${TMP}/swift-1"
export CARGO_TARGET_DIR="target/rust-1"
(cd "${REPO}" && ./scripts/dev-setup.sh >/dev/null)
grep -Fxq swift:cold "${BUILD_LOG}"
grep -Fxq swiftlint:version "${BUILD_LOG}"
grep -Fxq rust:cold "${BUILD_LOG}"
grep -Fxq rust:fetch "${BUILD_LOG}"
test "$(find "${TMP}/storage/build-tree-seeds" -name .burin-build-tree-seed | wc -l | tr -d ' ')" -eq 1

# A same-state system-Bash repeat must skip zero-required steps without rebuilding.
(cd "${REPO}" && /bin/bash ./scripts/dev-setup.sh >/dev/null)
test "$(grep -Fxc swiftlint:version "${BUILD_LOG}")" -eq 2
test "$(grep -Fxc rust:fetch "${BUILD_LOG}")" -eq 1

export BURIN_CODEX_SETUP_STATE_DIR="${TMP}/state-2"
export SWIFT_BUILD_SCRATCH_PATH="${TMP}/swift-2"
export CARGO_TARGET_DIR="target/rust-2"
(cd "${REPO}" && ./scripts/dev-setup.sh >/dev/null)
grep -Fxq swift:warm "${BUILD_LOG}"
test "$(grep -Fxc rust:cold "${BUILD_LOG}")" -eq 2

# Rust is routed through its compiler wrapper rather than whole-target clones.
test ! -e "${TMP}/storage/build-tree-seeds/rust"
test -f "${REPO}/crates/burin-tui/target/rust-2/debug/burin"
test -f "${SWIFT_BUILD_SCRATCH_PATH}/debug/burin-gauntlet"

# Node-only setup must never launch a Rust warm build.
printf '%s\n' '#!/usr/bin/env bash' 'exit 0' > "${FAKE_BIN}/pnpm"
chmod +x "${FAKE_BIN}/pnpm"
export BURIN_CODEX_SETUP_STATE_DIR="${TMP}/state-node-only"
export CARGO_TARGET_DIR="target/rust-node-only"
cp "${BUILD_LOG}" "${TMP}/before-node-only.log"
(cd "${REPO}" && ./scripts/dev-setup.sh --node-only > "${TMP}/node-only.log")
test "$(grep -c '^rust:' "${BUILD_LOG}")" -eq "$(grep -c '^rust:' "${TMP}/before-node-only.log")"
test ! -e "${REPO}/crates/burin-tui/target/rust-node-only/debug/burin"

echo "dev setup build-seed integration tests passed"
