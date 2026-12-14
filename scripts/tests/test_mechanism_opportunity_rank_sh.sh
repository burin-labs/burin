#!/usr/bin/env bash
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$repo_root"

tmp="$(mktemp -d "${TMPDIR:-/tmp}/burin-mechanism-opportunity.XXXXXX")"
trap 'rm -rf "$tmp"' EXIT

archive="$tmp/old/20260706-000000"
mkdir -p "$archive" "$tmp/original"

flags="$tmp/flags.json"
local_flags="$tmp/flags.local.json"
printf '{}\n' > "$flags"
printf '{}\n' > "$local_flags"

missing_original="$tmp/original/eval-swift-test-20260706-000000-deadbeef-t1.json"
raw_sibling="$archive/eval-swift-test-20260706-000000-deadbeef-t1.json"
summary="$archive/trials-fw-gpt-oss-120b-20260706-000000-deadbeef.json"
json_out="$tmp/opportunity.json"
md_out="$tmp/opportunity.md"

cat > "$raw_sibling" <<'JSON'
{
  "eval": "swift-test",
  "verification": "FAIL",
  "verification_passed": false,
  "files_written": 1,
  "timed_out": false,
  "verify_failure_excerpt": "Assertion failed: expected true",
  "active_flags": {},
  "resolved_flags": {},
  "runtime": {
    "edit_attempt_count": 1
  }
}
JSON

cat > "$summary" <<JSON
{
  "schema": "burin.eval.trials.v1",
  "active_flags": {},
  "resolved_flags": {},
  "trials_summary": [
    {
      "name": "swift-test",
      "trials": 1,
      "outcomes": [
        {
          "trial": 1,
          "verification": "FAIL",
          "json_file": "$missing_original"
        }
      ]
    }
  ]
}
JSON

BURIN_FLAGS_FILE="$flags" BURIN_FLAGS_LOCAL_FILE="$local_flags" \
  ./scripts/harnw run --no-sandbox scripts/vi/mechanism-opportunity-rank.harn -- \
    --input "$summary" \
    --limit 5 \
    --json-out "$json_out" \
    --out "$md_out" \
    >/dev/null

jq -e '
  .trials == 1
  and (.mechanisms.escalate_on_verify_fail.opportunities == 1)
  and (.mechanisms.escalate_on_verify_fail.failed_opportunities == 1)
  and (.mechanisms.escalate_on_verify_fail.unfired == 1)
  and (.mechanisms.escalate_on_verify_fail.failed_unfired == 1)
' "$json_out" >/dev/null

grep -q 'escalate_on_verify_fail' "$md_out"
grep -q 'not pass@1 evidence' "$md_out"
echo "mechanism-opportunity-rank: OK"
