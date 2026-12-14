#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "${ROOT_DIR}"

tmp_dir="$(mktemp -d "${TMPDIR:-/tmp}/burin-harn-shard-test.XXXXXX")"
trap 'rm -rf -- "${tmp_dir}"' EXIT

fake_harn="${tmp_dir}/harn"
printf '%s\n' '#!/usr/bin/env bash' '[[ "${HARN_SECRET_PROVIDERS:-}" == env ]] || { echo "shard did not force env-only credentials" >&2; exit 1; }' 'printf '\''%s\n'\'' "$@" > "${MOCK_HARN_ARGS_OUT}"' > "${fake_harn}"
chmod +x "${fake_harn}"

without_affected="${tmp_dir}/without-affected.args"
(
  unset BURIN_HARN_AFFECTED_FROM
  HARN="${fake_harn}" MOCK_HARN_ARGS_OUT="${without_affected}" \
    scripts/run-harn-pipeline-shard.sh --shard-index 1 --shard-total 16
)
if grep -Fqx -- '--affected-from' "${without_affected}"; then
  echo "full Harn pipeline shards must not enable affected-module selection" >&2
  exit 1
fi

with_affected="${tmp_dir}/with-affected.args"
HARN="${fake_harn}" MOCK_HARN_ARGS_OUT="${with_affected}" BURIN_HARN_AFFECTED_FROM="base-sha" \
  scripts/run-harn-pipeline-shard.sh --shard-index 1 --shard-total 4
if ! awk '
  previous == "--affected-from" && $0 == "base-sha" { found = 1 }
  { previous = $0 }
  END { exit found ? 0 : 1 }
' "${with_affected}"; then
  echo "PR Harn pipeline shards must forward the exact affected-from ref" >&2
  exit 1
fi

echo "run-harn-pipeline-shard.sh: all cases passed"
