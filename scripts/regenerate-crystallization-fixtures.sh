#!/bin/bash
#
# Re-mines the crystallization bundle fixtures under
# Tests/BurinCoreTests/Fixtures/CrystallizationBundles/ with the pinned Harn
# (Sources/BurinCore/Resources/bin/harn, installed by ./scripts/fetch-harn.sh).
#
# Each fixture's redacted source traces (`<bundle>/fixtures/*.json`) are the
# input; everything else in the bundle is Harn output. Run this after a Harn
# repin moves the bundle schema: the Swift tests compare every fixture's
# `schema_version` with the generated `CrystallizationBundle.schemaVersion`, so
# stale fixtures fail instead of silently testing an old contract.
#
# Usage: ./scripts/regenerate-crystallization-fixtures.sh

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
HARN="${ROOT_DIR}/Sources/BurinCore/Resources/bin/harn"
FIXTURES="${ROOT_DIR}/Tests/BurinCoreTests/Fixtures/CrystallizationBundles"

if [[ ! -x "${HARN}" ]]; then
  echo "error: ${HARN} is missing; run ./scripts/fetch-harn.sh" >&2
  exit 1
fi

WORK="$(mktemp -d "${TMPDIR:-/tmp}/burin-crystallize-fixtures.XXXXXX")"
trap 'rm -rf -- "${WORK}"' EXIT

# mine <fixture> <workflow-name> <package> <team> <repo> <risk> [extra harn args...]
mine() {
  local name="$1" workflow="$2" package="$3" team="$4" repo="$5" risk="$6"
  shift 6
  local dir="${FIXTURES}/${name}"
  local work="${WORK}/${name}"
  mkdir -p "${work}/traces"
  cp "${dir}"/fixtures/*.json "${work}/traces/"
  "${HARN}" crystallize \
    --from "${work}/traces" \
    --out "${work}/workflow.harn" \
    --report "${work}/report.json" \
    --bundle "${work}/bundle" \
    --workflow-name "${workflow}" \
    --package-name "${package}" \
    --bundle-team "${team}" \
    --bundle-repo "${repo}" \
    --bundle-risk-level "${risk}" \
    "$@"
  "${HARN}" crystallize validate "${work}/bundle"
  rm -rf -- "${dir}"
  cp -R "${work}/bundle" "${dir}"
  # The repository's .harn format gate covers fixtures too. The manifest
  # carries no workflow digest, so formatting keeps the bundle valid.
  "${HARN}" fmt "${dir}/workflow.harn"
}

mine version-bump version_bump release-workflows platform burin-labs/harn high \
  --author ops@example.com --approver lead@example.com
mine composition-read-trace composition_read_trace composition-workflows platform example-org/example-repo low
