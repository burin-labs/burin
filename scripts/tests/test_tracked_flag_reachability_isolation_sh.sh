#!/usr/bin/env bash
set -euo pipefail

root_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
tmp_dir="$(mktemp -d)"
trap 'rm -rf "${tmp_dir}"' EXIT

mkdir -p "${tmp_dir}/home/.burin"
cat > "${tmp_dir}/home/.burin/flags.local.json" <<'JSON'
{
  "agent.baseline_verify": true,
  "agent.lang_authoring_grounding": false
}
JSON

raw_harn="${root_dir}/Sources/BurinCore/Resources/bin/harn"
if [ ! -x "${raw_harn}" ]; then
  raw_harn="$(command -v harn)"
fi
raw_log="${tmp_dir}/raw-harn.log"
if HOME="${tmp_dir}/home" \
  BURIN_PIPELINE_INPUT_JSON='{"feature_flag_variants":{"agent.baseline_verify":"on"}}' \
  HARN_SECRET_PROVIDERS=env \
  HARN_PROVIDERS_CONFIG="${root_dir}/Sources/BurinCore/Resources/providers.toml" \
  "${raw_harn}" test \
    "${root_dir}/scripts/tests/test_tracked_flag_ambient_isolation_harn.harn" \
    --filter test_ambient_tracked_flags_are_isolated \
    --timeout 30000 \
    --parallel \
    --jobs 4 >"${raw_log}" 2>&1; then
  echo "an explicit host flag must reach and fail the isolation assertion" >&2
  exit 1
fi
grep -q 'agent.baseline_verify' "${raw_log}"
grep -q 'FAIL  test_ambient_tracked_flags_are_isolated' "${raw_log}"

# Harn consumes the host snapshot. Ambient files must stay inert even without
# the repository wrapper; the explicit host-input control above proves the read.
HOME="${tmp_dir}/home" \
  BURIN_PIPELINE_INPUT_JSON='{}' \
  HARN_SECRET_PROVIDERS=env \
  HARN_PROVIDERS_CONFIG="${root_dir}/Sources/BurinCore/Resources/providers.toml" \
  "${raw_harn}" test \
    "${root_dir}/scripts/tests/test_tracked_flag_ambient_isolation_harn.harn" \
    --filter test_ambient_tracked_flags_are_isolated \
    --timeout 30000 \
    --parallel \
    --jobs 4

HOME="${tmp_dir}/home" \
  "${root_dir}/scripts/harnw" test \
    "${root_dir}/scripts/tests/test_tracked_flag_ambient_isolation_harn.harn" \
    --filter test_ambient_tracked_flags_are_isolated \
    --timeout 30000 \
    --parallel \
    --jobs 4
