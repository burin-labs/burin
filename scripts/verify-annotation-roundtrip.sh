#!/usr/bin/env bash
# Verify burin-code's tape-annotation fixtures against the canonical
# harn-vm runtime. Backs the verification claim in
# docs/replay/01-annotation-format.md acceptance
# criteria.
#
# Runs `harn test-bench validate-annotations` on every example fixture,
# then exercises the export pipeline on the all-kinds fixture so the
# `friction`/`hypothesis`/`crystallize_here` adapters that downstream
# consumers (harn#451, harn#452 and a hosted consumer) read are also exercised.
#
# Exits non-zero on any validation problem or export failure.

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
EXAMPLES="${REPO_ROOT}/docs/replay/examples"
TAPE="${EXAMPLES}/run.tape"

if ! command -v harn >/dev/null 2>&1; then
    echo "verify-annotation-roundtrip: 'harn' CLI not on PATH" >&2
    echo "  run scripts/fetch-harn.sh first, then re-run this script." >&2
    exit 2
fi

fail=0
fixtures=(
    "${EXAMPLES}/run.tape.annotations.jsonl"
    "${EXAMPLES}/minimal.tape.annotations.jsonl"
)

for fixture in "${fixtures[@]}"; do
    echo "validate ${fixture#"${REPO_ROOT}"/}"
    if ! harn test-bench validate-annotations --tape "${TAPE}" "${fixture}" >/dev/null; then
        echo "  failed: ${fixture}" >&2
        fail=1
    fi
done

all_kinds="${EXAMPLES}/run.tape.annotations.jsonl"
for kind in friction hypothesis crystallize_here correct incorrect alternative note marker mute; do
    echo "export --kind ${kind}"
    if ! harn test-bench export-annotations --kind "${kind}" "${all_kinds}" >/dev/null; then
        echo "  failed: export --kind ${kind}" >&2
        fail=1
    fi
done

echo "export --kind friction --format friction (FrictionEvent adapter)"
if ! harn test-bench export-annotations --kind friction --format friction "${all_kinds}" >/dev/null; then
    echo "  failed: friction adapter" >&2
    fail=1
fi

if [[ ${fail} -ne 0 ]]; then
    echo "verify-annotation-roundtrip: one or more checks failed" >&2
    exit 1
fi

echo "verify-annotation-roundtrip: all fixtures validated"
