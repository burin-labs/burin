#!/usr/bin/env bash
# Deterministic coverage for scripts/fleet/harn-fetch-health-probe.sh.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/../.." && pwd)"
PROBE="${ROOT_DIR}/scripts/fleet/harn-fetch-health-probe.sh"
tmp_dir="$(mktemp -d "${TMPDIR:-/tmp}/burin-fetch-health-probe-test.XXXXXX")"
cleanup() { rm -rf "$tmp_dir"; }
trap cleanup EXIT

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

chmod +x "$PROBE"
bash -n "$PROBE"

# Fake gh + curl on PATH so the probe never touches the network or org API.
cat >"${tmp_dir}/curl" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
output=""
write_out=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    -o|--output) output="${2:?}"; shift 2 ;;
    -w|--write-out) write_out="${2:?}"; shift 2 ;;
    -L|--fail|--silent|--show-error) shift ;;
    --connect-timeout|--max-time) shift 2 ;;
    *) url="$1"; shift ;;
  esac
done
case "${FAKE_CURL_MODE:-ok}" in
  ok)
    printf 'x%.0s' {1..2000000} >"$output"
    [[ "$write_out" == "%{http_code}" ]] && printf '200'
    ;;
  slow_fail)
    sleep 2
    exit 28
    ;;
  http_500)
    : >"$output"
    [[ "$write_out" == "%{http_code}" ]] && printf '500'
    ;;
  *)
    echo "unknown FAKE_CURL_MODE=${FAKE_CURL_MODE}" >&2
    exit 2
    ;;
esac
EOF
chmod +x "${tmp_dir}/curl"

cat >"${tmp_dir}/gh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$*" >>"${FAKE_GH_LOG}"
if [[ "${1:-}" == "auth" ]]; then
  exit 0
fi
if [[ "${1:-}" == "api" && "${2:-}" == "--paginate" ]]; then
  cat <<'JSON'
{"runners":[
  {"id":11,"name":"box-w1","labels":[{"name":"self-hosted"},{"name":"harn-ci-stable"}]},
  {"id":12,"name":"box-w2","labels":[{"name":"self-hosted"},{"name":"harn-fetch-ok"}]},
  {"id":99,"name":"other-w1","labels":[{"name":"self-hosted"},{"name":"harn-fetch-ok"}]}
]}
JSON
  exit 0
fi
if [[ "${1:-}" == "api" && "${2:-}" == "-X" ]]; then
  exit 0
fi
echo "unexpected gh invocation: $*" >&2
exit 2
EOF
chmod +x "${tmp_dir}/gh"

export PATH="${tmp_dir}:/usr/bin:/bin"
export FAKE_GH_LOG="${tmp_dir}/gh.log"
export BURIN_FETCH_HEALTH_ASSET_URL="https://example.test/harn.tar.gz"
: >"$FAKE_GH_LOG"

# Healthy probe plans to add the missing label and leave the present one alone.
out="$(
  FAKE_CURL_MODE=ok \
    "$PROBE" --dry-run --runner-prefix box --max-seconds 5
)"
grep -q 'FLEET_HARN_FETCH_OK' <<<"$out" || fail "healthy probe did not report OK: $out"
grep -q 'label-plan-add runner=box-w1' <<<"$out" || fail "healthy probe must plan to add label on box-w1: $out"
grep -q 'label-present runner=box-w2' <<<"$out" || fail "healthy probe must keep existing label on box-w2: $out"
grep -qv 'other-w1' <<<"$out" || fail "probe must not touch runners outside the prefix: $out"

# Degraded probe plans to remove the label.
out="$(
  FAKE_CURL_MODE=http_500 \
    "$PROBE" --dry-run --runner-prefix box --max-seconds 5
)" || status=$?
[[ "${status:-0}" == "10" ]] || fail "degraded probe must exit 10, got ${status:-0}"
grep -q 'FLEET_HARN_FETCH_DEGRADED' <<<"$out" || fail "degraded probe did not report DEGRADED: $out"
grep -q 'label-plan-remove runner=box-w2' <<<"$out" || fail "degraded probe must plan to remove label on box-w2: $out"
grep -q 'label-absent runner=box-w1' <<<"$out" || fail "degraded probe must leave unlabeled runner untouched: $out"

# Timeout path.
status=0
out="$(
  FAKE_CURL_MODE=slow_fail \
    "$PROBE" --runner-prefix box --max-seconds 1
)" || status=$?
[[ "$status" == "10" ]] || fail "timeout probe must exit 10, got $status"
grep -q 'FLEET_HARN_FETCH_DEGRADED' <<<"$out" || fail "timeout probe did not report DEGRADED: $out"
grep -q 'label-sync skipped' <<<"$out" || fail "probe without --apply/--dry-run must skip label sync: $out"

echo "harn-fetch-health-probe tests passed"
