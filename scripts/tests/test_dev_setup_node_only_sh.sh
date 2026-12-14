#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
REAL_PNPM="$(command -v pnpm)"

FIXTURE="$TMP/repo"
mkdir -p "$FIXTURE/scripts" "$TMP/bin"
cp "$ROOT/scripts/dev-setup.sh" "$FIXTURE/scripts/dev-setup.sh"

for project in . site burin-portal editor-extension; do
  mkdir -p "$FIXTURE/$project"
  cp "$ROOT/$project/package.json" "$FIXTURE/$project/package.json"
  cp "$ROOT/$project/pnpm-lock.yaml" "$FIXTURE/$project/pnpm-lock.yaml"
  cp "$ROOT/$project/pnpm-workspace.yaml" "$FIXTURE/$project/pnpm-workspace.yaml"
done

cat >"$TMP/bin/pnpm" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
# The pinned-pnpm lookup runs a shell through pnpm; answer it without logging.
if [[ "${1:-}" == exec && "${2:-}" == sh ]]; then
  shift
  exec "$@"
fi
printf '%s|%s\n' "$PWD" "$*" >>"$PNPM_LOG"
if [[ "$*" == 'exec husky' ]]; then
  [[ "${HUSKY_TEST_SKIP_ADAPTER:-false}" != true ]] || exit 0
  mkdir -p .husky/_
  printf '#!/bin/sh\necho hook-adapter-reached\n' > .husky/_/pre-commit
  chmod +x .husky/_/pre-commit
  git config core.hooksPath .husky/_
  exit 0
fi
mkdir -p node_modules
if [[ "${PNPM_TEST_SKIP_MANIFEST:-false}" != true ]]; then
  touch node_modules/.modules.yaml
fi
SH
chmod +x "$TMP/bin/pnpm"
export PATH="$TMP/bin:$PATH"
export PNPM_LOG="$TMP/pnpm.log"
export BURIN_CODEX_SETUP_STATE_DIR="$TMP/setup-state"

"$FIXTURE/scripts/dev-setup.sh" --node-only

test "$(wc -l <"$PNPM_LOG" | tr -d ' ')" -eq 4
# The confined commit hook runs the pnpm that setup resolved.
test "$(cat "$TMP/setup-state/pnpm-path")" = "$TMP/bin/pnpm"
for project in . site burin-portal editor-extension; do
  test -f "$FIXTURE/$project/node_modules/.modules.yaml"
done
if grep -Fv '|--config.confirmModulesPurge=false install --frozen-lockfile --prefer-offline' "$PNPM_LOG"; then
  echo "unexpected pnpm invocation" >&2
  exit 1
fi

"$FIXTURE/scripts/dev-setup.sh" --node-only
test "$(wc -l <"$PNPM_LOG" | tr -d ' ')" -eq 8

# Every explicit setup delegates dependency validation and repair to pnpm.
# A cache directory alone is not an installed pnpm dependency tree.
rm "$FIXTURE/editor-extension/node_modules/.modules.yaml"
mkdir -p "$FIXTURE/editor-extension/node_modules/.cache"
"$FIXTURE/scripts/dev-setup.sh" --node-only
test "$(wc -l <"$PNPM_LOG" | tr -d ' ')" -eq 12

# An installer exit code cannot substitute for the artifact setup needs.
rm "$FIXTURE/editor-extension/node_modules/.modules.yaml"
if PNPM_TEST_SKIP_MANIFEST=true "$FIXTURE/scripts/dev-setup.sh" --node-only >"$TMP/missing-node.log" 2>&1; then
  echo 'an installer that leaves the required Node artifact absent must fail' >&2
  exit 1
fi
grep -Fq 'did not produce required artifact' "$TMP/missing-node.log"
"$FIXTURE/scripts/dev-setup.sh" --node-only
test -f "$FIXTURE/editor-extension/node_modules/.modules.yaml"
test "$(tail -n 1 "$PNPM_LOG" | cut -d'|' -f1)" = "$FIXTURE/editor-extension"

"$FIXTURE/scripts/dev-setup.sh" --node-only
test "$(wc -l <"$PNPM_LOG" | tr -d ' ')" -eq 24

# Warm dependencies must not hide an absent worktree hook adapter.
git -C "$FIXTURE" init -q
mkdir -p "$FIXTURE/.husky"
touch "$FIXTURE/.husky/pre-commit"
if HUSKY_TEST_SKIP_ADAPTER=true "$FIXTURE/scripts/dev-setup.sh" --node-only >"$TMP/missing-hook.log" 2>&1; then
  echo 'successful installer without a hook adapter must be rejected' >&2
  exit 1
fi
grep -Fq 'worktree commit hook was not installed' "$TMP/missing-hook.log"
"$FIXTURE/scripts/dev-setup.sh" --node-only
test "$("$FIXTURE/.husky/_/pre-commit")" = hook-adapter-reached
rm "$FIXTURE/.husky/_/pre-commit"
"$FIXTURE/scripts/dev-setup.sh" --node-only
test "$("$FIXTURE/.husky/_/pre-commit")" = hook-adapter-reached

# A worktree-scoped hooksPath outranks the one husky writes. One pointing at
# another checkout runs that checkout's hooks; setup must take it back.
git -C "$FIXTURE" config extensions.worktreeConfig true
git -C "$FIXTURE" config --worktree core.hooksPath "$TMP/other-checkout/.husky/_"
"$FIXTURE/scripts/dev-setup.sh" --node-only
test "$(git -C "$FIXTURE" config --get core.hooksPath)" = .husky/_

if "$FIXTURE/scripts/dev-setup.sh" --unknown >/dev/null 2>&1; then
  echo "unknown setup option unexpectedly succeeded" >&2
  exit 1
fi

# Reproduce the worktree bootstrap failure at pnpm's owning interface. A
# linked worktree can inherit a node_modules tree written with a different
# linker/configuration; pnpm must be allowed to replace it without a TTY before
# `pnpm run setup:worktree` can even start the setup script.
PURGE_FIXTURE="$TMP/purge-repair"
mkdir -p "$PURGE_FIXTURE"
cat >"$PURGE_FIXTURE/package.json" <<'JSON'
{"private":true,"packageManager":"pnpm@11.14.0"}
JSON
cat >"$PURGE_FIXTURE/pnpm-workspace.yaml" <<'YAML'
packages: []
nodeLinker: hoisted
YAML
(
  cd "$PURGE_FIXTURE"
  "$REAL_PNPM" install --ignore-scripts >/dev/null
)
cp "$ROOT/pnpm-workspace.yaml" "$PURGE_FIXTURE/pnpm-workspace.yaml"
printf '\nnodeLinker: isolated\n' >>"$PURGE_FIXTURE/pnpm-workspace.yaml"
(
  cd "$PURGE_FIXTURE"
  "$REAL_PNPM" --config.confirmModulesPurge=false install --ignore-scripts </dev/null >/dev/null
)

# Exercise the installed pnpm, not the setup stub: native setup and CI checks
# must agree, drift must refuse without an implicit install, and an explicit
# install must repair a missing dependency even with an unchanged lockfile.
PARITY_FIXTURE="$TMP/native-ci-parity"
mkdir -p "$PARITY_FIXTURE" "$TMP/parity-dependency"
cat >"$TMP/parity-dependency/package.json" <<'JSON'
{"name":"pnpm-parity-probe","version":"1.0.0","main":"index.cjs"}
JSON
printf 'module.exports = "dependency-reached";\n' >"$TMP/parity-dependency/index.cjs"
cat >"$PARITY_FIXTURE/package.json" <<'JSON'
{"private":true,"packageManager":"pnpm@11.14.0","dependencies":{"pnpm-parity-probe":"link:../parity-dependency"},"scripts":{"probe":"node probe.cjs"}}
JSON
cat >"$PARITY_FIXTURE/probe.cjs" <<'JS'
const assert = require('node:assert/strict');
assert.equal(require('pnpm-parity-probe'), 'dependency-reached');
require('node:fs').writeFileSync('probe-reached', 'dependency-reached');
JS
STRICT_VERIFY="$(node -e 'process.stdout.write(require(process.argv[1]).environment.pnpm_config_verify_deps_before_run)' "$ROOT/.github/local-checks.json")"
test "$STRICT_VERIFY" = error
for project in . site burin-portal editor-extension; do
  cp "$ROOT/$project/pnpm-workspace.yaml" "$PARITY_FIXTURE/pnpm-workspace.yaml"
  (
    cd "$PARITY_FIXTURE"
    test "$("$REAL_PNPM" config get enableGlobalVirtualStore)" = false
    test "$("$REAL_PNPM" config get optimisticRepeatInstall)" = false
  )
done
cp "$ROOT/pnpm-workspace.yaml" "$PARITY_FIXTURE/pnpm-workspace.yaml"
(
  cd "$PARITY_FIXTURE"
  "$REAL_PNPM" install --offline --ignore-scripts >"$TMP/parity-install.log" 2>&1
  CI=true pnpm_config_verify_deps_before_run="$STRICT_VERIFY" "$REAL_PNPM" run probe >"$TMP/parity-probe.log" 2>&1
  test "$(cat probe-reached)" = dependency-reached
  node -e 'require("node:assert/strict").equal(require("./node_modules/.pnpm-workspace-state-v1.json").settings.enableGlobalVirtualStore, false)'

  mkdir scripts
  cp "$ROOT/scripts/dev-setup.sh" scripts/dev-setup.sh
  PATH="$(dirname "$REAL_PNPM"):$PATH" BURIN_CODEX_SETUP_STATE_DIR="$TMP/parity-setup-state" \
    scripts/dev-setup.sh --node-only >"$TMP/parity-setup-first.log" 2>&1
  rm probe-reached node_modules/pnpm-parity-probe
  test -f node_modules/.modules.yaml
  PATH="$(dirname "$REAL_PNPM"):$PATH" BURIN_CODEX_SETUP_STATE_DIR="$TMP/parity-setup-state" \
    scripts/dev-setup.sh --node-only >"$TMP/parity-setup-warm.log" 2>&1
  if ! CI=true pnpm_config_verify_deps_before_run="$STRICT_VERIFY" "$REAL_PNPM" run probe >"$TMP/parity-setup-warm-probe.log" 2>&1; then
    cat "$TMP/parity-setup-warm.log" "$TMP/parity-setup-warm-probe.log" >&2
    echo 'warm Node setup must repair a missing module with its manifest intact' >&2
    exit 1
  fi
  test "$(cat probe-reached)" = dependency-reached

  "$REAL_PNPM" config set enableGlobalVirtualStore true --location project
  rm probe-reached
  before="$(shasum node_modules/.pnpm-workspace-state-v1.json)"
  if CI=true pnpm_config_verify_deps_before_run="$STRICT_VERIFY" "$REAL_PNPM" run probe >"$TMP/parity-mismatch.log" 2>&1; then
    echo 'dependency-layout drift must refuse before running the script' >&2
    exit 1
  fi
  grep -Fq 'ERR_PNPM_VERIFY_DEPS_BEFORE_RUN' "$TMP/parity-mismatch.log"
  grep -Fq 'enableGlobalVirtualStore' "$TMP/parity-mismatch.log"
  test ! -e probe-reached
  test "$before" = "$(shasum node_modules/.pnpm-workspace-state-v1.json)"
  test -e node_modules/pnpm-parity-probe/index.cjs

  cp "$ROOT/pnpm-workspace.yaml" pnpm-workspace.yaml
  "$REAL_PNPM" config set optimisticRepeatInstall true --location project
  rm node_modules/pnpm-parity-probe
  "$REAL_PNPM" install --offline --ignore-scripts >"$TMP/parity-optimistic.log" 2>&1
  if node probe.cjs >"$TMP/parity-missing.log" 2>&1; then
    echo 'the optimistic-install control unexpectedly repaired the dependency' >&2
    exit 1
  fi
  grep -Fq 'MODULE_NOT_FOUND' "$TMP/parity-missing.log"
  cp "$ROOT/pnpm-workspace.yaml" pnpm-workspace.yaml
  "$REAL_PNPM" install --offline --ignore-scripts >"$TMP/parity-repair.log" 2>&1
  CI=true pnpm_config_verify_deps_before_run="$STRICT_VERIFY" "$REAL_PNPM" run probe >"$TMP/parity-repaired-probe.log" 2>&1
  test "$(cat probe-reached)" = dependency-reached
)

if [[ -e "$ROOT/.npmrc" ]]; then
  echo "pnpm-only workspace policy must not live in npm-owned .npmrc" >&2
  exit 1
fi

# The worktree setup must leave a worktree that can actually run pipelines.
#
# Locked packages that are never materialized are not a slow first run: every
# pipeline dies on an import error naming a path assembled from the relative
# traversal of the import chain, which points at the pipeline tree instead of
# at the dependency nobody installed. Before this case existed the Node-only
# branch returned before the Harn step and no test noticed.
HARN_FIXTURE="$TMP/harn-repo"
mkdir -p "$HARN_FIXTURE/scripts/lib" "$HARN_FIXTURE/Sources/BurinCore/Resources/bin"
cp "$ROOT/scripts/dev-setup.sh" "$HARN_FIXTURE/scripts/dev-setup.sh"
for lib in harn-pin-status harn-release-artifact harn-version; do
  cp "$ROOT/scripts/lib/$lib.sh" "$HARN_FIXTURE/scripts/lib/$lib.sh"
done
printf '0.10.132\n' >"$HARN_FIXTURE/.harn-version"
# The stub runtime answers both questions `harnw` asks: its version and its
# structured provenance. FETCH_WRITE_RECEIPT=false installs the right version
# without the verified-install receipt, the runtime harnw refuses (bc#9372).
cat >"$HARN_FIXTURE/scripts/fetch-harn.sh" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
printf '%s|precompile_skipped=%s\n' "$*" "${BURIN_SKIP_HARN_PRECOMPILE:-0}" >>"$FETCH_LOG"
if [[ "${FETCH_MATERIALIZE_RUNTIME:-true}" == true ]]; then
  root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
  bin="$root/Sources/BurinCore/Resources/bin"
  mkdir -p "$bin"
  cat >"$bin/harn" <<'HARN'
#!/usr/bin/env bash
if [[ "${1:-}" == version && "${2:-}" == --json ]]; then
  echo '{"schemaVersion":2,"ok":true,"error":null,"warnings":[],"data":{"version":"0.10.132","source_revision":null}}'
else
  echo "harn 0.10.132"
fi
HARN
  chmod +x "$bin/harn"
  ln -sf harn "$bin/harn-dap"
  ln -sf harn "$bin/harn-lsp"
  if [[ "${FETCH_WRITE_RECEIPT:-true}" == true ]]; then
    . "$root/scripts/lib/harn-release-artifact.sh"
    harn_release_receipt_write_verified "$bin/harn" 0.10.132 test-target \
      "$(printf '0%.0s' {1..64})"
  fi
fi
SH
chmod +x "$HARN_FIXTURE/scripts/fetch-harn.sh"

export FETCH_LOG="$TMP/fetch-harn.log"
: >"$FETCH_LOG"
if FETCH_MATERIALIZE_RUNTIME=false \
  BURIN_CODEX_SETUP_STATE_DIR="$TMP/harn-setup-state" \
  "$HARN_FIXTURE/scripts/dev-setup.sh" --node-only >"$TMP/missing-runtime.log" 2>&1; then
  echo 'setup accepted a fetch that did not install the pinned runtime' >&2
  exit 1
fi
grep -Fq 'pinned Harn runtime is still not installed' "$TMP/missing-runtime.log"

# The right version without its verified-install receipt is the runtime harnw
# refuses and re-fetches, offline inside an agent sandbox. Setup must refuse it
# too, naming harnw's reason, instead of checking `harn --version` alone.
: >"$FETCH_LOG"
if FETCH_WRITE_RECEIPT=false \
  BURIN_CODEX_SETUP_STATE_DIR="$TMP/harn-setup-state" \
  "$HARN_FIXTURE/scripts/dev-setup.sh" --node-only >"$TMP/missing-receipt.log" 2>&1; then
  echo 'setup accepted a runtime with no verified-install receipt' >&2
  exit 1
fi
grep -Fq 'still not installed after setup (release_artifact_missing)' "$TMP/missing-receipt.log"
rm -f "$HARN_FIXTURE/Sources/BurinCore/Resources/bin/harn"

: >"$FETCH_LOG"
BURIN_CODEX_SETUP_STATE_DIR="$TMP/harn-setup-state" \
  "$HARN_FIXTURE/scripts/dev-setup.sh" --node-only >/dev/null 2>&1

# A worktree with no bundled runtime yet: the verified installer runs, never a
# receipt-less copy of PATH's harn, and its locked packages come with it.
test -s "$FETCH_LOG"
grep -Fxq -- '|precompile_skipped=1' "$FETCH_LOG"
if grep -Fq -- '--from-installed' "$FETCH_LOG"; then
  echo 'setup copied a receipt-less runtime from PATH' >&2
  exit 1
fi

# Prewarming the whole tree is a separate job with a cost two orders of
# magnitude larger than materializing the packages. `harnw` draws the line in
# the same place when it repairs a checkout, and explicit `make setup` remains
# the owner of prewarming, so nothing here may run a precompile.
if grep -Fq 'precompile_skipped=0' "$FETCH_LOG"; then
  echo 'worktree setup must not prewarm the whole tree' >&2
  exit 1
fi

# A worktree whose runtime is already the pinned one still has to be asked for
# its packages, or a lane that fetched the runtime by hand keeps a worktree
# that cannot import anything. The previous run left a receipted runtime.
: >"$FETCH_LOG"
BURIN_CODEX_SETUP_STATE_DIR="$TMP/harn-setup-state" \
  "$HARN_FIXTURE/scripts/dev-setup.sh" --node-only >/dev/null 2>&1
grep -Fq -- '--packages-only|precompile_skipped=1' "$FETCH_LOG"

# The SwiftLint pin is the other half of #7589: a host binary at another version
# makes `pnpm run lint` report violations on content nobody changed, and setup
# is where the remedy is one command. Prove all three answers, and prove the
# runtime is installed first so a wrong SwiftLint cannot leave a worktree whose
# pipelines have nothing to import through.
cp "$ROOT/scripts/lint-swift.ts" "$HARN_FIXTURE/scripts/lint-swift.ts"
printf '0.65.1\n' >"$HARN_FIXTURE/.swiftlint-version"

swiftlint_stub() {
  cat >"$TMP/bin/swiftlint" <<SH
#!/usr/bin/env bash
set -euo pipefail
[[ "\$#" -eq 1 && "\$1" == version ]]
printf '$1\n'
SH
  chmod +x "$TMP/bin/swiftlint"
}

# A matching pin passes and says so.
swiftlint_stub 0.65.1
: >"$FETCH_LOG"
BURIN_CODEX_SETUP_STATE_DIR="$TMP/harn-setup-state" \
  "$HARN_FIXTURE/scripts/dev-setup.sh" --node-only >"$TMP/swiftlint-match.log" 2>&1
grep -Fq 'SwiftLint 0.65.1 matches .swiftlint-version.' "$TMP/swiftlint-match.log"

# A mismatched pin fails setup, and the Harn runtime is installed regardless.
swiftlint_stub 0.65.0
rm -f "$HARN_FIXTURE/Sources/BurinCore/Resources/bin/harn"
: >"$FETCH_LOG"
if BURIN_CODEX_SETUP_STATE_DIR="$TMP/harn-setup-state" \
  "$HARN_FIXTURE/scripts/dev-setup.sh" --node-only >"$TMP/swiftlint-mismatch.log" 2>&1; then
  echo 'setup accepted a SwiftLint at another version than the declared pin' >&2
  exit 1
fi
grep -Fq 'not the version this repository declares' "$TMP/swiftlint-mismatch.log"
test -x "$HARN_FIXTURE/Sources/BurinCore/Resources/bin/harn"

# A SwiftLint that cannot report a version is reported, not refused: a worktree
# used for Node, Rust or Harn work stays usable, and `lint:swift` names the
# remedy when it matters. The stub stands in for an uninstalled binary, which a
# PATH edit cannot simulate while the host's own SwiftLint is still reachable.
cat >"$TMP/bin/swiftlint" <<'SH'
#!/usr/bin/env bash
echo 'swiftlint: command not found' >&2
exit 127
SH
chmod +x "$TMP/bin/swiftlint"
BURIN_CODEX_SETUP_STATE_DIR="$TMP/harn-setup-state" \
  "$HARN_FIXTURE/scripts/dev-setup.sh" --node-only >"$TMP/swiftlint-absent.log" 2>&1
grep -Fq 'swiftlint is not installed' "$TMP/swiftlint-absent.log"

# Full setup keeps Node optional. Use a closed PATH so this case cannot
# accidentally find the host's Node or pnpm.
NO_NODE_REPO="$TMP/no-node-repo"
NO_NODE_BIN="$TMP/no-node-bin"
mkdir -p "$NO_NODE_REPO/scripts" "$NO_NODE_BIN"
cp "$ROOT/scripts/dev-setup.sh" "$ROOT/scripts/lint-swift.ts" "$NO_NODE_REPO/scripts/"
printf '0.65.1\n' >"$NO_NODE_REPO/.swiftlint-version"
for tool in bash dirname mkdir cat; do
  ln -s "$(command -v "$tool")" "$NO_NODE_BIN/$tool"
done
if ! PATH="$NO_NODE_BIN" BURIN_CODEX_SETUP_STATE_DIR="$TMP/no-node-state" \
  "$NO_NODE_REPO/scripts/dev-setup.sh" >"$TMP/no-node.log" 2>&1; then
  cat "$TMP/no-node.log" >&2
  exit 1
fi
grep -Fq 'Node is not installed; SwiftLint version was not checked' "$TMP/no-node.log"
grep -Fq 'Dev setup complete.' "$TMP/no-node.log"

# An installer without a version pin is incomplete checkout state, not a
# successful runtime setup. Refuse before fetching an unpinned release.
mv "$HARN_FIXTURE/.harn-version" "$HARN_FIXTURE/saved-harn-version"
: >"$FETCH_LOG"
if BURIN_CODEX_SETUP_STATE_DIR="$TMP/harn-setup-state" \
  "$HARN_FIXTURE/scripts/dev-setup.sh" --node-only >"$TMP/missing-pin.log" 2>&1; then
  echo 'setup accepted an installer with no Harn version pin' >&2
  exit 1
fi
grep -Fq 'missing .harn-version' "$TMP/missing-pin.log"
test ! -s "$FETCH_LOG"
mv "$HARN_FIXTURE/saved-harn-version" "$HARN_FIXTURE/.harn-version"

echo "dev-setup node-only tests passed"
