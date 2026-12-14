#!/usr/bin/env bash
# Resolve the exact source-pinned runtime for pre-commit without permitting a
# Rust build. Exit 3 means source-dependent checks are unavailable; exit 2 means
# a malformed pin that should block the commit.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
revision_file="${repo_root}/.harn-revision"
version_file="${repo_root}/.harn-version"
unset BURIN_HARN_ALLOW_VERSION_ONLY_RUNTIME

index_has_revision=0
if git -C "${repo_root}" cat-file -e :./.harn-revision 2>/dev/null; then
  index_has_revision=1
fi
if [[ "${index_has_revision}" -eq 0 && -f "${revision_file}" ]]; then
  echo "pre-commit: .harn-revision exists in the worktree but is absent from the index; stage it or remove it before committing." >&2
  exit 2
fi
[[ "${index_has_revision}" -eq 1 ]] || exit 0

# fetch-harn reads the worktree. Require both committed pin values to match it
# exactly so the runtime checked here is the one named by the commit.
for pin_file in .harn-version .harn-revision; do
  pin_path="${repo_root}/${pin_file}"
  if ! git -C "${repo_root}" cat-file -e ":./${pin_file}" 2>/dev/null || [[ ! -f "${pin_path}" ]]; then
    echo "pre-commit: ${pin_file} must exist both in the index and worktree for a source pin." >&2
    exit 2
  fi
  if ! git -C "${repo_root}" show ":./${pin_file}" | cmp -s - "${pin_path}"; then
    echo "pre-commit: staged ${pin_file} differs from the worktree; stage the exact pin before running Harn checks." >&2
    exit 2
  fi
done

revision="$(tr -d '[:space:]' < "${revision_file}")"
if [[ ! "${revision}" =~ ^[[:xdigit:]]{40}$ ]]; then
  echo "pre-commit: ${revision_file} must contain exactly one 40-character Harn commit." >&2
  exit 2
fi
revision="$(printf '%s' "${revision}" | tr '[:upper:]' '[:lower:]')"

if [[ ! -f "${version_file}" ]]; then
  echo "pre-commit: ${revision_file} requires a valid ${version_file}." >&2
  exit 2
fi
# shellcheck source=scripts/lib/harn-version.sh
. "${repo_root}/scripts/lib/harn-version.sh"
version="$(tr -d '[:space:]' < "${version_file}")"
if ! harn_version_is_tag "${version}"; then
  echo "pre-commit: ${version_file} must contain a tagged semantic Harn version." >&2
  exit 2
fi

# harn-pin-status owns all existing-binary provenance decisions. Harnw uses an
# explicit override before the bundled runtime, so inspect the same candidate.
# shellcheck source=scripts/lib/harn-pin-status.sh
. "${repo_root}/scripts/lib/harn-pin-status.sh"
harn_pin_load_expected "${repo_root}"
# shellcheck disable=SC2034 # consumed by harn_pin_status
EXPECTED_SOURCE_REVISION="${revision}"
runtime="${BURIN_HARN_BINARY:-${repo_root}/Sources/BurinCore/Resources/bin/harn}"
pin_status="$(harn_pin_status "${runtime}")"
if [[ "${pin_status}" == matches ]]; then
  exit 0
fi

echo "pre-commit: pinned Harn runtime is ${pin_status}; trying a verified prebuilt only." >&2
fetch_status=0
if (
  cd "${repo_root}"
  BURIN_HARN_FETCH_ALLOW_BUILD=0 \
    BURIN_SKIP_HARN_PRECOMPILE=1 \
    ./scripts/fetch-harn.sh
); then
  fetch_status=0
else
  fetch_status=$?
fi

if [[ "${fetch_status}" -eq 3 ]]; then
  echo "pre-commit: no verified prebuilt Harn runtime is available for ${version}@${revision}; source-dependent checks are skipped." >&2
  exit 3
fi
if [[ "${fetch_status}" -ne 0 ]]; then
  echo "pre-commit: Harn runtime preparation failed with status ${fetch_status}; refusing to skip checks." >&2
  exit "${fetch_status}"
fi

pin_status="$(harn_pin_status "${runtime}")"
if [[ "${pin_status}" != matches ]]; then
  echo "pre-commit: prebuilt fetch completed but runtime still does not match (${pin_status}); refusing to skip source-dependent checks." >&2
  exit 2
fi
