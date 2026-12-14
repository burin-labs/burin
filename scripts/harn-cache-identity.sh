#!/bin/bash
#
# Project the exact Harn runtime and bytecode cache identity used by the
# fetch-harn composite action. This runs before any cache restore, so it must
# depend only on repository files and ubiquitous host tools.

set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "${ROOT_DIR}"

identity_contract_files=(
    scripts/lib/harn-bytecode-artifact-contract.sh
    scripts/lib/harn-precompile-roots.sh
    scripts/harn-cache-identity.sh
    scripts/fetch-harn.sh
    scripts/harn-bundle-layout.sh
    scripts/lib/harn-release-artifact.sh
    scripts/lib/harn-version.sh
    .github/actions/fetch-harn/action.yml
    .github/actions/fetch-harn/vendor/verify-projection.py
    .github/actions/fetch-harn/vendor/provenance.json
)

# Launch/source context is broader than an immutable runtime bundle's identity.
# Project it before loading helpers, digesting sources or preparing any cache.
if [[ "${1:-}" == "--execution-contract-files" && "$#" == 1 ]]; then
    jq -cn --args '{schemaVersion:1, files:($ARGS.positional | unique), optional:[".harn-revision"]}' \
        "${identity_contract_files[@]}" \
        .harn-version harn.toml harn.lock \
        scripts/harnw \
        scripts/lib/harn-pin-status.sh \
        scripts/lib/harn-run-source.js \
        scripts/lib/harn-release-asset-cache.sh \
        scripts/lib/fetch-harn-space.sh \
        scripts/lib/harn-packages.sh \
        scripts/lib/precompile-pipelines.sh \
        scripts/lib/precompile-cache.sh \
        scripts/lib/harn-source-build.sh \
        scripts/lib/harn-candidate-manifest.py
    exit 0
fi

# shellcheck source=scripts/lib/harn-bytecode-artifact-contract.sh
. "${ROOT_DIR}/scripts/lib/harn-bytecode-artifact-contract.sh"
# shellcheck source=scripts/lib/harn-precompile-roots.sh
. "${ROOT_DIR}/scripts/lib/harn-precompile-roots.sh"
# shellcheck source=scripts/lib/harn-version.sh
. "${ROOT_DIR}/scripts/lib/harn-version.sh"

fail() {
    echo "harn cache identity: $*" >&2
    exit 1
}

require_file() {
    local path="$1"
    if [[ ! -f "${path}" ]]; then
        fail "required file missing: ${path}"
    fi
    if [[ ! -r "${path}" ]]; then
        fail "required file is unreadable: ${path}"
    fi
}

digest_files() {
    harn_bytecode_digest_files "." "$@" || fail "could not digest exact input files"
}

require_file ".harn-version"
harn_version="$(cat .harn-version)"
if [[ "$(wc -l < .harn-version | tr -d '[:space:]')" -gt 1 ]]; then
    fail "malformed .harn-version: expected exactly one line"
fi
if ! harn_version_is_tag "${harn_version}"; then
    fail "malformed .harn-version: expected a vMAJOR.MINOR.PATCH[-PRERELEASE] tag"
fi

revision_present="false"
if [[ -e .harn-revision ]]; then
    require_file ".harn-revision"
    harn_revision="$(cat .harn-revision)"
    if [[ "$(wc -l < .harn-revision | tr -d '[:space:]')" -gt 1 ]]; then
        fail "malformed .harn-revision: expected exactly one line"
    fi
    if [[ ! "${harn_revision}" =~ ^[0-9a-fA-F]{40}$ ]]; then
        fail "malformed .harn-revision: expected one full 40-character Git object ID"
    fi
    revision_present="true"
fi

if [[ "${revision_present}" == "true" ]]; then
    source_runtime_digest="$(digest_files \
        .harn-version \
        .harn-revision \
        "${identity_contract_files[@]}")"
else
    source_runtime_digest="$(digest_files \
        .harn-version \
        "${identity_contract_files[@]}")"
fi
release_runtime_digest="$(digest_files \
    .harn-version \
    "${identity_contract_files[@]}")"
if [[ "${revision_present}" == "true" ]]; then
    bytecode_runtime_digest="$(digest_files \
        .harn-version \
        .harn-revision \
        scripts/harn-cache-identity.sh \
        scripts/ci/harn-bytecode-handoff.sh \
        scripts/lib/harn-bytecode-artifact-contract.sh \
        scripts/lib/harn-precompile-roots.sh \
        scripts/lib/precompile-pipelines.sh)"
else
    bytecode_runtime_digest="$(digest_files \
        .harn-version \
        scripts/harn-cache-identity.sh \
        scripts/ci/harn-bytecode-handoff.sh \
        scripts/lib/harn-bytecode-artifact-contract.sh \
        scripts/lib/harn-precompile-roots.sh \
        scripts/lib/precompile-pipelines.sh)"
fi

precompile_roots="${BURIN_HARN_PRECOMPILE_ROOTS:-pipelines,scripts-lib,scripts-tests}"
harn_precompile_select_roots "${precompile_roots}" \
    || fail "invalid Harn precompile root selection"
bytecode_sources=()
for context_root in "${BURIN_HARN_PRECOMPILE_CONTEXT_ROOTS[@]}"; do
    source_root="$(harn_precompile_root_source_path "${context_root}")" \
        || fail "could not project Harn precompile context root: ${context_root}"
    if [[ ! -d "${source_root}" ]]; then
        fail "required Harn source root missing: ${source_root}"
    fi
    # `.harn-tmp` is scratch space that tests fill and empty while the checkout is
    # in use (scripts/tests/.harn-tmp/pipeline-reachability-*); a fixture is not a source.
    while IFS= read -r path; do
        bytecode_sources+=("${path}")
    done < <(find "${source_root}" -type d -name .harn-tmp -prune -o -type f -name '*.harn' -print | LC_ALL=C sort)
done
if (( ${#bytecode_sources[@]} == 0 )); then
    fail "no Harn bytecode sources found under the canonical source roots"
fi
bytecode_source_digest="$(digest_files harn.toml harn.lock "${bytecode_sources[@]}")"

cat <<EOF
revision_present=${revision_present}
source_runtime_digest=${source_runtime_digest}
release_runtime_digest=${release_runtime_digest}
bytecode_runtime_digest=${bytecode_runtime_digest}
bytecode_source_digest=${bytecode_source_digest}
EOF
