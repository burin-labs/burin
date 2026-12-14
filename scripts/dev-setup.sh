#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SOURCE_TREE="${CODEX_SOURCE_TREE_PATH:-$ROOT_DIR}"
cd "$ROOT_DIR"

SETUP_STATE_DIR="${BURIN_CODEX_SETUP_STATE_DIR:-$ROOT_DIR/.codex/dev-setup}"
BUILD_SEED_STORAGE_ROOT="${BURIN_BUILD_TREE_SEED_STORAGE_ROOT:-${XDG_CACHE_HOME:-$HOME/.cache}/burin/dev-setup}"
NODE_ONLY=0

if [[ "${1:-}" == "--node-only" ]]; then
  NODE_ONLY=1
  shift
fi
if [[ "$#" -ne 0 ]]; then
  echo "usage: $0 [--node-only]" >&2
  exit 64
fi

log() {
  printf '\n==> %s\n' "$*"
}

warn() {
  printf 'warning: %s\n' "$*" >&2
}

have() {
  command -v "$1" >/dev/null 2>&1
}

truthy() {
  case "${1:-}" in
    1 | true | TRUE | yes | YES | on | ON) return 0 ;;
    *) return 1 ;;
  esac
}

hash_setup_inputs() {
  local name="$1"
  shift

  {
    printf '%s\n' "${name}"
    for path in "$@"; do
      if [[ -f "${path}" ]]; then
        shasum -a 256 "${path}"
      elif [[ -d "${path}" ]]; then
        find "${path}" \
          \( -name node_modules -o -name target -o -name .build -o -name .git -o -name dist -o -name out \) -prune \
          -o -type f -print0 |
          sort -z |
          xargs -0 shasum -a 256
      fi
    done
    true
  } | shasum -a 256 | awk '{print $1}'
}

run_setup_step() {
  local label="$1"
  # An empty stamp delegates freshness to the command on every explicit setup.
  local stamp="$2"
  shift 2

  local required=()
  while [[ "$#" -gt 0 && "$1" != "--" ]]; do
    required+=("$1")
    shift
  done
  shift

  if [[ "${BURIN_CODEX_SETUP_FORCE:-0}" != "1" && -f "${stamp}" ]]; then
    local ready=1
    local required_path
    if [[ "${#required[@]}" -gt 0 ]]; then
      for required_path in "${required[@]}"; do
        if [[ ! -e "${required_path}" ]]; then
          ready=0
          break
        fi
      done
    fi

    if [[ "${ready}" -eq 1 ]]; then
      echo "${label} up to date."
      return 0
    fi
  fi

  log "${label}"
  local step_start=$SECONDS
  "$@"
  local required_path
  if [[ "${#required[@]}" -gt 0 ]]; then
    for required_path in "${required[@]}"; do
      if [[ ! -e "${required_path}" ]]; then
        echo "error: ${label} did not produce required artifact: ${required_path}" >&2
        return 1
      fi
    done
  fi
  echo "  ${label}: $((SECONDS - step_start))s"
  if [[ -n "${stamp}" ]]; then
    touch "${stamp}"
  fi
}

pnpm_install_if_present() {
  local dir="$1"
  local label="$2"

  if [[ ! -f "$dir/package.json" ]]; then
    return 0
  fi

  # pnpm owns dependency validation and repair. A setup stamp and installation
  # manifest cannot prove that the modules and executable links still exist.
  run_setup_step \
    "Installing ${label} Node dependencies" \
    "" \
    "$dir/node_modules/.modules.yaml" \
    -- bash -c "cd \"$dir\" && HUSKY=0 pnpm --config.confirmModulesPurge=false install --frozen-lockfile --prefer-offline"
}

setup_node_dependencies() {
  local pnpm_required="${1:-0}"

  if ! have pnpm; then
    if [[ "$pnpm_required" -eq 1 ]]; then
      echo "error: pnpm is required for --node-only setup" >&2
      return 1
    fi
    warn "pnpm not found; skipping Node dependencies"
    return 0
  fi

  pnpm_install_if_present "." "root"
  pnpm_install_if_present "site" "site"
  pnpm_install_if_present "burin-portal" "burin-portal"
  pnpm_install_if_present "editor-extension" "editor extension"

  # pnpm switches to the `packageManager` version by downloading it, which a
  # confined hook cannot do. Record the switched executable while setup has
  # network, so the hook runs that same pinned pnpm without switching.
  # A failed lookup, such as a setup rerun inside the sandbox, keeps the record.
  local pinned_pnpm
  if pinned_pnpm="$(pnpm exec sh -c 'command -v pnpm')" && [[ -x "$pinned_pnpm" ]]; then
    mkdir -p "$SETUP_STATE_DIR"
    printf '%s\n' "$pinned_pnpm" > "$SETUP_STATE_DIR/pnpm-path.tmp"
    mv "$SETUP_STATE_DIR/pnpm-path.tmp" "$SETUP_STATE_DIR/pnpm-path"
  else
    warn "could not resolve the pinned pnpm; a sandboxed commit hook will use PATH pnpm"
  fi

  # Dependency installation disables lifecycle hooks. Install this worktree's
  # hook adapters explicitly, including when dependency stamps are warm.
  if [[ -f .husky/pre-commit && -e .git ]]; then
    HUSKY=1 pnpm exec husky
    # Husky writes the repository config, which a worktree-scoped value
    # outranks. Some worktree creators write an absolute path into the main
    # checkout there, which runs the main checkout's hooks instead of this
    # worktree's. Point it back at this worktree's adapter.
    if git config --worktree --get core.hooksPath >/dev/null 2>&1; then
      git config --worktree core.hooksPath .husky/_
    fi
    if [[ ! -x .husky/_/pre-commit || "$(git config --get core.hooksPath)" != .husky/_ ]]; then
      echo "error: worktree commit hook was not installed" >&2
      return 1
    fi
  fi
}

setup_env_file() {
  if [[ -f .env ]]; then
    return 0
  fi

  if truthy "${BURIN_CODEX_COPY_SOURCE_ENV:-0}" && [[ -f "$SOURCE_TREE/.env" ]]; then
    cp "$SOURCE_TREE/.env" .env
    echo "Copied .env from source checkout because BURIN_CODEX_COPY_SOURCE_ENV is set."
    return 0
  fi

  if [[ -f .env.example ]]; then
    cp .env.example .env
    echo "Created .env from .env.example."
  fi
}

# Speed up `git status` (and anything that shells it, e.g. shell prompts) on this
# large checkout by enabling git's untracked-file cache and built-in filesystem
# monitor. Both are local, per-checkout config and safe no-ops when already set.
# core.fsmonitor lives in the shared (common) git config, so we only flip it from
# the primary worktree — git then spawns the watcher daemon lazily per worktree
# and reaps it when that worktree is removed, so transient eval/codex worktrees
# don't get a daemon eagerly spawned here.
configure_git_status_cache() {
  if truthy "${BURIN_SKIP_GIT_FSMONITOR:-0}" || ! have git; then
    return 0
  fi
  if ! git rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    return 0
  fi

  # untrackedCache: cheap, daemonless, helps every worktree.
  if [[ -z "$(git config --get core.untrackedCache 2>/dev/null)" ]]; then
    if git update-index --untracked-cache >/dev/null 2>&1; then
      git config core.untrackedCache true
    fi
  fi

  # fsmonitor: only the primary worktree, and only if the user hasn't set it and
  # this git supports the built-in daemon. Self-test, then roll back on failure.
  local git_dir common_dir
  git_dir="$(git rev-parse --git-dir 2>/dev/null)"
  common_dir="$(git rev-parse --git-common-dir 2>/dev/null)"
  if [[ "${git_dir}" != "${common_dir}" ]]; then
    return 0 # linked worktree — skip to avoid daemon sprawl
  fi
  if [[ -n "$(git config --get core.fsmonitor 2>/dev/null)" ]]; then
    return 0 # respect an explicit user setting
  fi
  if ! git fsmonitor--daemon status >/dev/null 2>&1 \
    && ! git help fsmonitor--daemon >/dev/null 2>&1; then
    return 0 # built-in fsmonitor not available in this git
  fi

  git config core.fsmonitor true
  if git status --porcelain >/dev/null 2>&1; then
    echo "Enabled git fsmonitor + untracked cache for faster git status."
  else
    git config --unset core.fsmonitor 2>/dev/null || true
    warn "git fsmonitor unsupported here; left it disabled."
  fi
}

# "Current" is whatever `scripts/harnw` will run without fetching. Setup asks
# the same owner, `harn_pin_status`, so it cannot report success over a runtime
# harnw then refuses and re-fetches, which fails with no network inside an
# agent sandbox (bc#9372). Leaves the refusal reason in BUNDLED_HARN_STATUS.
BUNDLED_HARN_STATUS=""
bundled_harn_current() {
  local bin=Sources/BurinCore/Resources/bin
  BUNDLED_HARN_STATUS="missing_alias"
  [[ -L "${bin}/harn-dap" && -L "${bin}/harn-lsp" ]] || return 1
  # shellcheck source=scripts/lib/harn-pin-status.sh
  . scripts/lib/harn-pin-status.sh
  harn_pin_load_expected .
  BUNDLED_HARN_STATUS="$(harn_pin_status "${bin}/harn")"
  [[ "${BUNDLED_HARN_STATUS}" == "matches" ]]
}

# The declared SwiftLint decides which rules exist, so a host binary at another
# version answers "is this a violation" differently from the repository, and
# `pnpm run lint` reports violations on content nobody changed. Ask that
# question here, where the remedy is one command.
#
# The comparison itself has one owner: `scripts/lint-swift.ts`, the same
# wrapper `pnpm run lint:swift` runs. Setup calls it rather than reimplementing
# the version probe, so setup and the lint gate cannot disagree about which
# command reports the version or which spelling of a pin is well formed.
verify_swiftlint_pin() {
  # A checkout without the declaration or without the wrapper has nothing to
  # assert. That is not a silent pass in the repository itself, where both are
  # committed and `check:swiftlint-pin` fails when the pin is missing or empty;
  # it is what lets this script run against a partial tree, such as a fixture.
  if [[ ! -f .swiftlint-version || ! -f scripts/lint-swift.ts ]]; then
    return 0
  fi
  # Full setup permits a Swift/Rust-only toolchain. Keep the version decision
  # in the Node wrapper, but report honestly when its runtime is unavailable.
  if ! have node; then
    warn "Node is not installed; SwiftLint version was not checked"
    return 0
  fi
  local status=0
  node --experimental-strip-types --no-warnings \
    scripts/lint-swift.ts --check-version || status=$?
  case "$status" in
    0) return 0 ;;
    # SwiftLint is absent rather than wrong. Setup cannot install it, the lint
    # gate names the remedy at the moment it matters, and a worktree used for
    # Node, Rust or Harn work is still usable, so this reports rather than
    # refuses. A mismatch is the case that misleads, and it still fails.
    2)
      warn "swiftlint is not installed; \`pnpm run lint\` fails until it is"
      return 0
      ;;
    *) return "$status" ;;
  esac
}

# The Harn runtime AND the locked packages it resolves imports through.
#
# Both halves belong to every setup, the Node-only worktree setup included. A
# worktree whose locked packages are not materialized cannot run the product's
# pipelines at all, and the failure names a two-hundred character import path
# assembled from the relative traversal of the import chain rather than the
# package that is missing. `harn install` fixes it in about a second, so the
# setup a lane actually runs is the place to do it.
#
# Whole-tree precompiling is a different job with a different cost, about four
# minutes here against that one second. `scripts/harnw` already draws the line
# in the same place when it repairs a checkout on demand: make the runtime and
# its packages available, and let whatever runs next compile what it reaches.
# Explicit `make setup` remains the owner of prewarming the whole tree.
setup_harn_runtime_and_packages() {
  local skip_precompile="${1:-0}"

  # A checkout without an installer does not own runtime setup. An installer
  # without its pin is incomplete state: do not report success or fetch latest.
  if [[ ! -x ./scripts/fetch-harn.sh ]]; then
    return 0
  fi
  if [[ ! -f .harn-version ]]; then
    echo "error: missing .harn-version for Harn runtime setup." >&2
    return 1
  fi
  if truthy "${skip_precompile}"; then
    export BURIN_SKIP_HARN_PRECOMPILE=1
  fi
  if bundled_harn_current; then
    echo "Pinned Harn runtime up to date."
    ./scripts/fetch-harn.sh --packages-only
  else
    # The verified installer, not a copy of whatever `harn` is on PATH: a copy
    # carries no release receipt, so harnw refuses it. The SHA-verified asset
    # cache keeps a repeat install to seconds.
    log "Installing pinned Harn runtime (${BUNDLED_HARN_STATUS})"
    ./scripts/fetch-harn.sh
  fi
  # Verify rather than trust the installer's exit code: the gates read this
  # binary, so setup must not report success over a runtime that harnw refuses.
  if ! bundled_harn_current; then
    echo "error: the pinned Harn runtime is still not installed after setup (${BUNDLED_HARN_STATUS})." >&2
    echo "       Run ./scripts/fetch-harn.sh and read its output." >&2
    return 1
  fi
}

setup_compiler_cache() {
  [[ -f scripts/compiler-cache.ts ]] || return 0
  if have node; then
    node --experimental-strip-types --no-warnings scripts/compiler-cache.ts setup
  else
    warn "Node unavailable; managed compiler cache not provisioned"
  fi
}

mkdir -p "${SETUP_STATE_DIR}"

if [[ "$NODE_ONLY" -eq 1 ]]; then
  log "Burin Code worktree Node setup"
  setup_node_dependencies 1
  # After the runtime, so a mismatched host SwiftLint cannot leave a worktree
  # without the Harn binary its pipelines import through.
  setup_harn_runtime_and_packages 1
  verify_swiftlint_pin
  setup_compiler_cache
  exit 0
fi

log "Burin Code dev setup"
setup_env_file
configure_git_status_cache

if have swift; then
  swift_profile="${BURIN_SWIFT_BUILD_PROFILE:-debug}"
  swift_scratch="${SWIFT_BUILD_SCRATCH_PATH:-$ROOT_DIR/.build/codex}"
  swift_resolve_fp="$(hash_setup_inputs swift-resolve-locked Package.swift Package.resolved)"
  run_setup_step \
    "Resolving Swift package dependencies" \
    "${SETUP_STATE_DIR}/swift-resolve-${swift_resolve_fp}.stamp" \
    .build \
    -- swift package --disable-automatic-resolution resolve

  if truthy "${BURIN_CODEX_WARM_BUILDS:-0}" || truthy "${BURIN_CODEX_WARM_SWIFT_BUILD:-0}"; then
    # shellcheck source=scripts/ci-resource-limits.sh
    source "$ROOT_DIR/scripts/ci-resource-limits.sh"
    # SwiftPM owns source invalidation inside the cloned graph, so never expose
    # a prior worktree's linked products without immediately completing this
    # worktree's canonical link step.
    if [[ -x ./scripts/build-tree-seed.sh ]]; then
      ./scripts/build-tree-seed.sh restore swift "${swift_profile}" \
        "${swift_scratch}" "${BUILD_SEED_STORAGE_ROOT}"
    fi
    swift_warm_fp="$(hash_setup_inputs "swift-warm-${swift_profile}" Package.swift Package.resolved Sources scripts/ci-resource-limits.sh)"
    run_setup_step \
      "Warming Swift build cache -> ${swift_scratch}" \
      "${SETUP_STATE_DIR}/swift-warm-${swift_warm_fp}.stamp" \
      "${swift_scratch}" \
      -- ci_resource_limits_swiftpm build \
        --scratch-path "$swift_scratch" \
        --disable-automatic-resolution \
        --configuration "${swift_profile}" \
        --product burin-gauntlet
    if [[ -x ./scripts/build-tree-seed.sh ]]; then
      ./scripts/build-tree-seed.sh publish swift "${swift_profile}" \
        "${swift_scratch}" "${BUILD_SEED_STORAGE_ROOT}"
    fi
  fi
else
  warn "swift not found; skipping Swift dependency resolution"
fi

setup_node_dependencies

setup_harn_runtime_and_packages
verify_swiftlint_pin
setup_compiler_cache

if have cargo; then
  # Cargo resolves a relative target directory from its working directory. The
  # actual commands below run in crates/burin-tui, so normalize through the
  # same owner before the seed tool observes the path.
  CARGO_TARGET_DIR="$(./scripts/tui-cargo.sh target-dir)"
  export CARGO_TARGET_DIR
  rust_profile="${BURIN_RUST_BUILD_PROFILE:-dev}"
  rust_fetch_fp="$(hash_setup_inputs rust-fetch crates/burin-tui/Cargo.toml crates/burin-tui/Cargo.lock)"
  run_setup_step \
    "Fetching Rust TUI dependencies -> ${CARGO_TARGET_DIR}" \
    "${SETUP_STATE_DIR}/rust-fetch-${rust_fetch_fp}.stamp" \
    -- bash -c 'cd crates/burin-tui && cargo fetch --locked'

  if truthy "${BURIN_CODEX_WARM_BUILDS:-0}" || truthy "${BURIN_CODEX_WARM_RUST_BUILD:-0}"; then
    rust_output_dir="${rust_profile}"
    [[ "${rust_profile}" == "dev" ]] && rust_output_dir="debug"
    rust_warm_fp="$(hash_setup_inputs "rust-warm-${rust_profile}" crates/burin-tui/Cargo.toml crates/burin-tui/Cargo.lock crates/burin-tui)"
    # $1 belongs to the bash -c argv boundary.
    # shellcheck disable=SC2016
    run_setup_step \
      "Warming Rust TUI build cache" \
      "${SETUP_STATE_DIR}/rust-warm-${rust_warm_fp}.stamp" \
      "${CARGO_TARGET_DIR}/${rust_output_dir}" \
      -- ./scripts/tui-cargo.sh build --workspace --profile "${rust_profile}"
  fi
else
  warn "cargo not found; skipping Rust TUI dependency fetch"
fi

cat <<'EOF'

Dev setup complete.
Optional warm-build flags:
  BURIN_CODEX_WARM_SWIFT_BUILD=1 ./scripts/dev-setup.sh
  BURIN_CODEX_WARM_RUST_BUILD=1 ./scripts/dev-setup.sh
  BURIN_CODEX_WARM_BUILDS=1 ./scripts/dev-setup.sh

By default this script does not copy source-checkout secrets into worktrees.
Set BURIN_CODEX_COPY_SOURCE_ENV=1 only for local trusted worktrees that need
the source checkout's .env.
EOF
