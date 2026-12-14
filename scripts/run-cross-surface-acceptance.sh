#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "${ROOT_DIR}"

# Pick a build path we can REUSE across CI runs so we don't pay the
# ~5-7 min full-rebuild cost every time. On self-hosted CI the build
# cache survives between runs (clean-workspace.sh keeps .build/ via
# `git clean -e .build/`); on ephemeral runners we fall back to a
# unique tmpdir that's cleaned up after the job. An externally-provided
# SWIFT_BUILD_PATH still wins for hermetic test runs.
if [ -z "${SWIFT_BUILD_PATH:-}" ]; then
  if [ "${RUNNER_ENVIRONMENT:-}" = "self-hosted" ]; then
    SWIFT_BUILD_PATH="${ROOT_DIR}/.build/acceptance"
    cleanup_swift_build_path=0
  else
    SWIFT_BUILD_PATH="${TMPDIR:-/tmp}/burin-cross-surface-acceptance-build-${GITHUB_RUN_ID:-local}-${GITHUB_RUN_ATTEMPT:-1}"
    cleanup_swift_build_path=1
  fi
else
  cleanup_swift_build_path=0
fi
export SWIFT_BUILD_PATH

source ./scripts/ci-resource-limits.sh

if [ "${cleanup_swift_build_path}" = "1" ]; then
  rm -rf "${SWIFT_BUILD_PATH}"
  trap 'rm -rf "${SWIFT_BUILD_PATH}"' EXIT
fi

# Run the contract tests and the IDE's declared 60-second launch smoke in one
# SwiftPM invocation. BurinApp tests are macOS-only; their alternatives are a
# no-op on Linux because the target is excluded there.
ci_resource_limits_swiftpm test \
  --build-path "${SWIFT_BUILD_PATH}" \
  --filter 'CrossSurfaceAcceptance[A-Za-z]*Tests|FirstRunDemoProjectTests\.testLaunchRequestPointsAtBundledMockFixture'

if [[ "$(uname -s)" != "Darwin" ]]; then
  echo "Skipped IDE acceptance tests: BurinApp is macOS-only."
fi

(
  cd crates/burin-tui
  CARGO_NET_GIT_FETCH_WITH_CLI="${CARGO_NET_GIT_FETCH_WITH_CLI:-true}" \
    cargo test -p burin-tui-commands -p burin-tui-headless --lib

  # These are the interactive and headless native launch smokes named by
  # spec/cross-surface-acceptance.json. Both replay deterministic fixtures.
  CARGO_NET_GIT_FETCH_WITH_CLI="${CARGO_NET_GIT_FETCH_WITH_CLI:-true}" \
    cargo test -p burin-tui-app --test turn_integration \
      scripted_prompt_turn_streams_assistant_text_and_renders
  CARGO_NET_GIT_FETCH_WITH_CLI="${CARGO_NET_GIT_FETCH_WITH_CLI:-true}" \
    cargo test -p burin-tui-app --test output_contract \
      agent_llm_mock_required_tool_events_accepts_native_tool_call
)

./scripts/harnw check Sources/BurinCore/Resources/pipelines/mode/auto.harn
