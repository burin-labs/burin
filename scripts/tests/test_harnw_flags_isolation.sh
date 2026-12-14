#!/usr/bin/env bash
set -euo pipefail

repo_root="$(cd "$(dirname "$0")/../.." && pwd)"
tmp_dir="$(mktemp -d)"
trap 'rm -rf "$tmp_dir"' EXIT

expected_version="$(tr -d '[:space:]' < "$repo_root/.harn-version")"
expected_version="${expected_version#v}"
expected_revision_json=null
if [[ -f "$repo_root/.harn-revision" ]]; then
  expected_revision_json="\"$(tr -d '[:space:]' < "$repo_root/.harn-revision")\""
fi
fake_harn="$tmp_dir/harn"
log="$tmp_dir/harn.log"
probe_log="$tmp_dir/native-capability-probes.log"

# These captures contain only the fake's explicit argv/environment whitelist:
# fixture paths, synthetic grants and token presence, never credential values.
report_fixture_failure() {
  local failure_status="$1" failure_line="$2" capture
  printf 'harnw flags fixture failure: line=%s status=%s\n' "$failure_line" "$failure_status" >&2
  for capture in "$log" "$probe_log"; do
    if [[ -f "$capture" ]]; then
      printf '%s\n' "--- fixture capture: ${capture##*/} ---" >&2
      tail -n 80 "$capture" >&2
    fi
  done
  return "$failure_status"
}
trap 'report_fixture_failure "$?" "$LINENO"' ERR

# CI supplies a shared Harn cache for real jobs. This test owns cache discovery
# fixtures and must not let that ambient optimization choose their outcome.
unset HARN_CACHE_DIR XDG_CACHE_HOME
export BURIN_HARN_ALLOW_VERSION_ONLY_RUNTIME=1

cat > "$fake_harn" <<EOF
#!/usr/bin/env bash
set -euo pipefail
if [[ "\${1:-}" == "-V" ]]; then
  printf 'harn %s\n' "$expected_version"
  exit 0
fi
if [[ "\${1:-}" == "version" && "\${2:-}" == "--json" ]]; then
  printf '%s\n' '{"schemaVersion":1,"ok":true,"data":{"name":"harn-cli","version":"$expected_version","description":"fixture","source_revision":$expected_revision_json},"error":null,"warnings":[]}'
  exit 0
fi
# The readiness probe no longer reads anything this entry point PRINTS: it
# reads the payload's network namespace out of /proc. No shell fixture can
# create one, so this runs the payload honestly and the probe correctly
# withholds the grant on Linux. A fixture that could still earn the grant would
# be a fixture that had forged the very thing under test.
if [[ "\${1:-}" == "netns-launch" ]]; then
  if [[ -n "\${FAKE_HARN_NETNS_REFUSES:-}" ]]; then
    echo "namespace helper: could not build a private network namespace: Operation not permitted" >&2
    exit 1
  fi
  while [[ "\$#" -gt 0 ]]; do
    if [[ "\$1" == "--" ]]; then shift; break; fi
    shift
  done
  exec "\$@"
fi
# Confined owned runs project their exact scratch and bound custody roots.
# Validate those prefixes before normalizing them; unconfined argv stays intact.
if [[ "\${1:-}" == run && -n "\${BURIN_OWNED_SCRATCH_ROOT:-}" ]]; then
  fixture_unconfined=0
  for fixture_arg in "\$@"; do
    [[ "\$fixture_arg" != -- ]] || break
    if [[ "\$fixture_arg" == --no-sandbox ]]; then fixture_unconfined=1; fi
  done
  if [[ "\$fixture_unconfined" == 0 ]]; then
    [[ "\${2:-}" == --write-root && "\${3:-}" == "\$BURIN_OWNED_SCRATCH_ROOT" && -d "\$3" ]] || exit 97
    set -- run "\${@:4}"
    if [[ -n "\${BURIN_PROCESS_CUSTODY_CONTEXT:-}" ]]; then
      fixture_custody_root="\$(python3 -c 'import json, os; print(json.loads(os.environ["BURIN_PROCESS_CUSTODY_CONTEXT"])["directory"])')"
      [[ "\${2:-}" == --write-root && "\${3:-}" == "\$fixture_custody_root" && -d "\$3" ]] || exit 97
      set -- run "\${@:4}"
      fixture_guard_report="\$(python3 -c 'import json, os; print(json.loads(os.environ["BURIN_PROCESS_CUSTODY_CONTEXT"]).get("guard_report_path") or "")')"
      if [[ -n "\$fixture_guard_report" ]]; then
        [[ "\${2:-}" == --write-root && "\${3:-}" == "\$fixture_guard_report.admissions" && -d "\$3" ]] || exit 97
        set -- run "\${@:4}"
      fi
    fi
  fi
fi
# Native admission deliberately probes with an empty environment before the
# requested payload. Keep its complete capture without treating it as payload
# flags; every unrecognized invocation still reaches the payload assertions.
capture_log="$log"
if [[ "\$#" == 5 && "\${1:-}" == run && "\${2:-}" == --no-sandbox \
  && "\${3:-}" == "$repo_root/scripts/lib/process-custody.harn" \
  && "\${4:-}" == -- && "\${5:-}" == */request.json ]]; then
  capture_log="$probe_log"
fi
{
  printf 'argv=%s\n' "\$*"
  printf 'BURIN_FLAGS_FILE=%s\n' "\${BURIN_FLAGS_FILE:-<unset>}"
  printf 'BURIN_FLAGS_LOCAL_FILE=%s\n' "\${BURIN_FLAGS_LOCAL_FILE:-<unset>}"
  printf 'BURIN_HOME=%s\n' "\${BURIN_HOME:-<unset>}"
  printf 'BURIN_EVAL_ARCHIVE_DIR=%s\n' "\${BURIN_EVAL_ARCHIVE_DIR:-<unset>}"
  printf 'HARN_CACHE_DIR=%s\n' "\${HARN_CACHE_DIR:-<unset>}"
  printf 'BURIN_HARN_TEST_BODY_CEILING_MS=%s\n' "\${BURIN_HARN_TEST_BODY_CEILING_MS:-<unset>}"
  printf 'HARN_EGRESS_DEFAULT=%s\n' "\${HARN_EGRESS_DEFAULT:-<unset>}"
  printf 'HARN_EGRESS_ALLOW=%s\n' "\${HARN_EGRESS_ALLOW:-<unset>}"
  printf 'GH_TOKEN_PRESENT=%s\n' "\${GH_TOKEN:+yes}"
  printf 'GH_CONFIG_DIR=%s\n' "\${GH_CONFIG_DIR:-<unset>}"
  printf 'GRADE_PR_FACTS=%s\n' "\${BURIN_GRADE_PR_FACTS_PATH:-<unset>}"
  printf 'OWNED_SCRATCH=%s\n' "\${BURIN_OWNED_SCRATCH_ROOT:-<unset>}"
} >> "\$capture_log"
if [[ -n "\${FAKE_HARN_HOLD_FILE:-}" ]]; then
  trap 'exit 143' TERM
  while [[ ! -e "\$FAKE_HARN_HOLD_FILE" ]]; do sleep 0.1; done
fi
exit "\${FAKE_HARN_EXIT_CODE:-0}"
EOF
chmod +x "$fake_harn"
if [[ -f "$repo_root/.harn-revision" ]]; then
  tr -d '[:space:]' < "$repo_root/.harn-revision" > "$tmp_dir/.harn-source-revision"
fi

BURIN_HARN_BINARY="$fake_harn" "$repo_root/scripts/harnw" test fixture.harn >/dev/null
payload_invocations="$(grep -c '^argv=' "$log" || true)"
if [[ "$payload_invocations" != 1 ]]; then
  echo "expected exactly one test payload invocation, observed $payload_invocations" >&2
  cat "$log" >&2
  exit 1
fi
grep -qx 'argv=test fixture.harn --timeout 240000' "$log"
if [[ -s "$probe_log" ]]; then
  for name in BURIN_FLAGS_FILE BURIN_FLAGS_LOCAL_FILE BURIN_HOME BURIN_EVAL_ARCHIVE_DIR \
    HARN_CACHE_DIR BURIN_HARN_TEST_BODY_CEILING_MS HARN_EGRESS_DEFAULT HARN_EGRESS_ALLOW \
    GH_CONFIG_DIR OWNED_SCRATCH; do
    grep -Fxq "$name=<unset>" "$probe_log"
  done
  grep -qx 'GH_TOKEN_PRESENT=' "$probe_log"
fi
cp "$log" "$tmp_dir/before-invalid-input.log"
if BURIN_PIPELINE_INPUT_JSON=fixture-private-marker BURIN_HARN_BINARY="$fake_harn" \
  "$repo_root/scripts/harnw" test fixture.harn >"$tmp_dir/invalid-input.out" 2>"$tmp_dir/invalid-input.err"; then
  echo "harnw test accepted malformed pipeline input" >&2
  exit 1
fi
grep -q 'Harn test pipeline input must be valid JSON' "$tmp_dir/invalid-input.err"
cmp "$log" "$tmp_dir/before-invalid-input.log"
if grep -q 'fixture-private-marker' "$tmp_dir/invalid-input.err"; then
  echo "harnw echoed malformed pipeline input" >&2
  exit 1
fi
# `harn test --timeout` is the flag that kills a hung test body, its default is
# 30s, and it has no environment variable. The wrapper therefore injects it into
# argv, and this is the assertion that keeps that injection honest.
grep -q '^argv=test fixture.harn --timeout 240000$' "$log"
if grep -q '^BURIN_FLAGS_FILE=<unset>$' "$log"; then
  echo "harnw test should default BURIN_FLAGS_FILE to an inert path" >&2
  cat "$log" >&2
  exit 1
fi
if grep -q '^BURIN_FLAGS_LOCAL_FILE=<unset>$' "$log"; then
  echo "harnw test should default BURIN_FLAGS_LOCAL_FILE to an inert path" >&2
  cat "$log" >&2
  exit 1
fi
if grep -q '^BURIN_HOME=<unset>$' "$log"; then
  echo "harnw test should isolate Burin user state" >&2
  cat "$log" >&2
  exit 1
fi
if grep -q '^BURIN_EVAL_ARCHIVE_DIR=<unset>$' "$log"; then
  echo "harnw test should isolate the durable eval archive" >&2
  cat "$log" >&2
  exit 1
fi
test_home="$(sed -n 's/^BURIN_HOME=//p' "$log")"
grep -q "^BURIN_EVAL_ARCHIVE_DIR=$test_home/eval-archives$" "$log"

# A caller that sized its own bound keeps it, in both spellings, and the
# wrapper must not append a second `--timeout` behind it.
: > "$log"
BURIN_HARN_BINARY="$fake_harn" "$repo_root/scripts/harnw" test fixture.harn --timeout 5000 >/dev/null
grep -q '^argv=test fixture.harn --timeout 5000$' "$log"
grep -q '^BURIN_HARN_TEST_BODY_CEILING_MS=<unset>$' "$log"

: > "$log"
BURIN_HARN_BINARY="$fake_harn" "$repo_root/scripts/harnw" test fixture.harn --timeout=5000 >/dev/null
grep -q '^argv=test fixture.harn --timeout=5000$' "$log"

# The wrapper default is a knob, not a constant.
: > "$log"
BURIN_HARN_TEST_DEFAULT_EXECUTE_MS=1234 BURIN_HARN_BINARY="$fake_harn" \
  "$repo_root/scripts/harnw" test fixture.harn >/dev/null
grep -q '^argv=test fixture.harn --timeout 1234$' "$log"

# A check group names a tier, never a number, and the tier never reaches Harn.
: > "$log"
BURIN_HARN_BINARY="$fake_harn" "$repo_root/scripts/harnw" test fixture.harn --ceiling long >/dev/null
grep -q '^argv=test fixture.harn --timeout 600000$' "$log"
# A suite that bounds its own children reads the resolved body ceiling from
# here. If it is unset the suite falls back to a number the registry can
# outgrow, so an absent value must not read as a working one.
grep -q '^BURIN_HARN_TEST_BODY_CEILING_MS=600000$' "$log"

: > "$log"
BURIN_HARN_BINARY="$fake_harn" "$repo_root/scripts/harnw" test fixture.harn --ceiling=marathon >/dev/null
grep -q '^argv=test fixture.harn --timeout 1200000$' "$log"

# An unnamed tier is refused rather than silently defaulted, and so is a
# `--ceiling` with nothing after it. A ceiling that falls back to the default is
# indistinguishable from a working one, which is the failure this rejects.
: > "$log"
if BURIN_HARN_BINARY="$fake_harn" "$repo_root/scripts/harnw" test fixture.harn --ceiling brisk >/dev/null 2>&1; then
  echo "harnw should refuse an unregistered ceiling tier" >&2
  exit 1
fi
if [[ -s "$log" ]]; then
  echo "harnw should refuse an unregistered tier before invoking Harn" >&2
  cat "$log" >&2
  exit 1
fi

if BURIN_HARN_BINARY="$fake_harn" "$repo_root/scripts/harnw" test fixture.harn --ceiling >/dev/null 2>&1; then
  echo "harnw should refuse --ceiling with no tier" >&2
  exit 1
fi

: > "$log"
host_home="$tmp_dir/host-home"
HOME="$host_home" BURIN_HARN_BINARY="$fake_harn" "$repo_root/scripts/harnw" run fixture.harn >/dev/null
grep -q '^argv=run fixture.harn$' "$log"
grep -q '^BURIN_FLAGS_FILE=<unset>$' "$log"
grep -q '^BURIN_FLAGS_LOCAL_FILE=<unset>$' "$log"
grep -q '^BURIN_HOME=<unset>$' "$log"
grep -q "^BURIN_EVAL_ARCHIVE_DIR=$host_home/.burin/eval-archives$" "$log"
if [[ "$(uname -s)" == "Darwin" ]]; then
  host_cache="$host_home/Library/Caches/harn"
else
  host_cache="$host_home/.cache/harn"
fi
grep -q "^HARN_CACHE_DIR=$host_cache$" "$log"

: > "$log"
HOME="$host_home" BURIN_HARN_BINARY="$fake_harn" \
  "$repo_root/scripts/harnw" run scripts/test-harn-file.harn -- fixture.harn >/dev/null
grep -q "^argv=run --write-root $host_cache scripts/test-harn-file.harn -- fixture.harn$" "$log"
grep -q '^BURIN_HARN_TEST_BODY_CEILING_MS=<unset>$' "$log"
if grep -q '^BURIN_HOME=<unset>$' "$log"; then
  echo 'the focused runner must still isolate test state' >&2
  exit 1
fi

for command in fmt check; do
  : > "$log"
  HOME="$host_home" BURIN_HARN_BINARY="$fake_harn" \
    "$repo_root/scripts/harnw" "$command" scripts/test-harn-file.harn >/dev/null
  grep -qx "argv=$command scripts/test-harn-file.harn" "$log"
  grep -qx 'BURIN_HARN_TEST_BODY_CEILING_MS=<unset>' "$log"
  grep -qx 'BURIN_HOME=<unset>' "$log"
done
: > "$log"
HOME="$host_home" BURIN_HARN_BINARY="$fake_harn" \
  "$repo_root/scripts/harnw" run fixture.harn -- scripts/test-harn-file.harn >/dev/null
grep -qx 'argv=run fixture.harn -- scripts/test-harn-file.harn' "$log"
grep -qx 'BURIN_HOME=<unset>' "$log"

: > "$log"
restricted_home="$tmp_dir/restricted-home"
if [[ "$(uname -s)" == "Darwin" ]]; then
  restricted_cache="$restricted_home/Library/Caches/harn"
else
  restricted_cache="$restricted_home/.cache/harn"
fi
mkdir -p "$restricted_cache"
chmod 0555 "$restricted_cache"
env -u HARN_CACHE_DIR -u XDG_CACHE_HOME HOME="$restricted_home" BURIN_HARN_BINARY="$fake_harn" \
  "$repo_root/scripts/harnw" run fixture.harn >/dev/null
grep -q "^HARN_CACHE_DIR=$repo_root/.build/harn-cache$" "$log"

: > "$log"
HOME="$host_home" BURIN_HARN_BINARY="$fake_harn" \
  "$repo_root/scripts/harnw" run scripts/eval-artifacts.harn -- status recorded.json >/dev/null
grep -q "^argv=run --read-only-root $host_home/.burin/eval-archives scripts/eval-artifacts.harn -- status recorded.json$" "$log"

: > "$log"
explicit_archive="$tmp_dir/eval-archives"
HOME="$host_home" BURIN_HARN_BINARY="$fake_harn" \
  "$repo_root/scripts/harnw" run scripts/eval-artifacts.harn -- preserve recorded.json \
  --archive-root "$explicit_archive" >/dev/null
grep -q "^argv=run --write-root $explicit_archive scripts/eval-artifacts.harn -- preserve recorded.json --archive-root $explicit_archive$" "$log"

: > "$log"
explicit_cache="$tmp_dir/cache.json"
explicit_overlay="$tmp_dir/overlay.json"
explicit_home="$tmp_dir/burin-home"
explicit_harn_cache="$tmp_dir/harn-cache"
BURIN_HARN_BINARY="$fake_harn" \
  BURIN_FLAGS_FILE="$explicit_cache" \
  BURIN_FLAGS_LOCAL_FILE="$explicit_overlay" \
  BURIN_HOME="$explicit_home" \
  BURIN_EVAL_ARCHIVE_DIR="$explicit_archive" \
  HARN_CACHE_DIR="$explicit_harn_cache" \
  "$repo_root/scripts/harnw" test fixture.harn >/dev/null
grep -q "^BURIN_FLAGS_FILE=$explicit_cache$" "$log"
grep -q "^BURIN_FLAGS_LOCAL_FILE=$explicit_overlay$" "$log"
grep -q "^BURIN_HOME=$explicit_home$" "$log"
grep -q "^BURIN_EVAL_ARCHIVE_DIR=$explicit_archive$" "$log"
grep -q "^HARN_CACHE_DIR=$explicit_harn_cache$" "$log"

# The host acquires budgeted GitHub facts and confines the model token to Burin.
# On Linux the trusted outer driver must run
# unconfined so its Burin child can create its own sandbox.
cat > "$tmp_dir/gh" <<'SH'
#!/usr/bin/env bash
if [[ "${1:-}" == "--budget-subprocess-policy" ]]; then
  jq -n --arg executable "$(realpath "$0")" --arg state "$(dirname "$0")/budget-state" \
    '{schema:"gh-budget.subprocess-policy.v1",executable:$executable,implementation:$executable,real_executable:"/usr/bin/true",state_directory:$state}'
  exit 0
fi
if [[ "$*" == "auth token" && "${FAKE_GH_AUTH_FAIL:-0}" != "1" ]]; then
  printf '%s\n' fixture-token
  exit 0
fi
if [[ "${1:-} ${2:-}" == 'pr view' ]]; then
  printf reached >> "$(dirname "$0")/budget-state/read-reached"
  [[ "${FAKE_GH_READ_FAIL:-0}" != 1 ]] || exit 75
  printf '%s\n' '{"number":1,"title":"Fixture","body":"Spec","url":"https://github.com/example/project/pull/1","state":"OPEN","additions":1,"deletions":0,"changedFiles":1,"headRefOid":"1111111111111111111111111111111111111111","baseRefName":"main","headRefName":"fixture","author":null,"mergedAt":null}'
  exit 0
fi
exit 1
SH
chmod +x "$tmp_dir/gh"
: > "$log"
env -u GH_TOKEN -u GITHUB_TOKEN -u GH_CONFIG_DIR -u HARN_EGRESS_ALLOW -u HARN_EGRESS_DEFAULT \
  PATH="$tmp_dir:$PATH" BURIN_HARN_BINARY="$fake_harn" \
  ANTHROPIC_API_KEY=fixture-provider-key STRIPE_SECRET_KEY=fixture-unrelated-secret \
  "$repo_root/scripts/harnw" run scripts/grade-pr.harn -- https://github.com/example/project/pull/1 >/dev/null
if ! grep -q '^argv=run ' "$log" \
  || ! grep -Fq -- '--environment-policy granted' "$log" \
  || ! grep -Fq -- '--grant grade_pr_facts_path=env:BURIN_GRADE_PR_FACTS_PATH,expose=BURIN_GRADE_PR_FACTS_PATH,to=in_process' "$log" \
  || ! grep -Fq -- '--grant grade_gh_burin_token=env:GH_TOKEN,expose=GITHUB_TOKEN,for=burin' "$log" \
  || ! grep -Fq -- '--grant grade_pr_facts_digest=env:BURIN_GRADE_PR_FACTS_SHA256,expose=BURIN_GRADE_PR_FACTS_SHA256,to=in_process' "$log" \
  || ! grep -Fq -- '--grant grade_gh_burin_config=env:GH_CONFIG_DIR,expose=XDG_CONFIG_HOME,for=burin' "$log" \
  || ! grep -Fq -- 'scripts/grade-pr.harn -- https://github.com/example/project/pull/1' "$log"; then
  echo "grader should receive named child grants and the requested PR" >&2
  exit 1
fi
grep -q '^GH_TOKEN_PRESENT=yes$' "$log"
first_grade_facts="$(sed -n 's/^GRADE_PR_FACTS=//p' "$log" | head -1)"
[[ "$first_grade_facts" == "$repo_root/.harn-tmp/grade-pr-facts."* ]]
[[ ! -e "$first_grade_facts" ]]
[[ -d "$tmp_dir/budget-state" ]]
test -s "$tmp_dir/budget-state/read-reached"
if grep -Fq -- ',for=gh' "$log"; then
  echo 'GitHub facts must not require a Harn child credential grant' >&2
  exit 1
fi
first_grade_config="$(sed -n 's/^GH_CONFIG_DIR=//p' "$log" | head -1)"
[[ "$first_grade_config" == "$repo_root/.burin/grade-pr-gh-config."* ]]
[[ -d "$first_grade_config" ]]
touch "$first_grade_config/gh-state"
# A real gh command may write cache state. The next run gets a fresh directory
# instead of refusing because the previous run left a file behind.
: > "$log"
env -u GH_TOKEN -u GITHUB_TOKEN -u GH_CONFIG_DIR -u HARN_EGRESS_ALLOW -u HARN_EGRESS_DEFAULT \
  PATH="$tmp_dir:$PATH" BURIN_HARN_BINARY="$fake_harn" \
  ANTHROPIC_API_KEY=fixture-provider-key STRIPE_SECRET_KEY=fixture-unrelated-secret \
  "$repo_root/scripts/harnw" run scripts/grade-pr.harn -- https://github.com/example/project/pull/1 >/dev/null
second_grade_config="$(sed -n 's/^GH_CONFIG_DIR=//p' "$log" | head -1)"
[[ "$first_grade_config" != "$second_grade_config" ]]
[[ -d "$second_grade_config" ]]
[[ ! -e "$second_grade_config/gh-state" ]]
if [[ "$(uname -s)" == "Linux" ]]; then
  if ! grep -Fq -- '--no-sandbox' "$log"; then
    echo "Linux grader must run its trusted outer driver without Harn confinement" >&2
    exit 1
  fi
  if grep -Fq -- '--allow-process-network' "$log" \
    || grep -Fq -- '--read-only-root' "$log" \
    || grep -Fq -- '--write-root' "$log" \
    || grep -q '^HARN_EGRESS_DEFAULT=deny$' "$log" \
    || grep -q '^HARN_EGRESS_ALLOW=.*api.github.com:443' "$log"; then
    echo "Linux grader must not claim an outer network sandbox it disabled" >&2
    exit 1
  fi
else
  grep -Fq -- '--allow-process-network' "$log"
  grep -q '^HARN_EGRESS_DEFAULT=deny$' "$log"
  grep -q '^HARN_EGRESS_ALLOW=.*api.github.com:443' "$log"
  if grep -Fq -- '--no-sandbox' "$log"; then
    echo "non-Linux grader should retain its outer sandbox" >&2
    exit 1
  fi
fi
grep -Fq -- 'env:ANTHROPIC_API_KEY,expose=ANTHROPIC_API_KEY,for=burin' "$log"
if grep -Fq -- 'env:STRIPE_SECRET_KEY' "$log"; then
  echo "grader must not grant unrelated credentials to the model child" >&2
  exit 1
fi
if grep -q -- '--read-only-root.*\.config/gh' "$log"; then
  echo "grader must not grant the host gh config" >&2
  exit 1
fi
# Exercise Linux's argument assembly on every host. The real Harn CLI rejects
# --no-sandbox with filesystem roots, before any grader code can execute.
mkdir "$tmp_dir/linux"
cat > "$tmp_dir/linux/uname" <<'SH'
#!/usr/bin/env bash
if [[ "${1:-}" == "-s" ]]; then
  echo Linux
else
  exec /usr/bin/uname "$@"
fi
SH
chmod +x "$tmp_dir/linux/uname"
: > "$log"
GH_TOKEN=fixture-token PATH="$tmp_dir/linux:$tmp_dir:$PATH" BURIN_HARN_BINARY="$fake_harn" \
  "$repo_root/scripts/harnw" run scripts/grade-pr.harn -- https://github.com/example/project/pull/1 >/dev/null
grep -Fq -- '--no-sandbox' "$log"
grep -Fq -- '--grant grade_pr_facts_path=' "$log"
if grep -Eq -- '--(read-only|write)-root' "$log"; then
  echo 'Linux outer-unconfined grader received conflicting filesystem roots' >&2
  exit 1
fi
: > "$log"
GH_TOKEN=fixture-token PATH="$tmp_dir:$PATH" BURIN_HARN_BINARY="$fake_harn" \
  "$repo_root/scripts/harnw" run --no-sandbox scripts/grade-pr.harn -- https://github.com/example/project/pull/1 >/dev/null
grep -Fq -- '--no-sandbox' "$log"
if grep -Eq -- '--(read-only|write)-root' "$log"; then
  echo 'explicitly unconfined grader received conflicting filesystem roots' >&2
  exit 1
fi
: > "$log"
if env -u GH_TOKEN -u GITHUB_TOKEN PATH="$tmp_dir:$PATH" FAKE_GH_AUTH_FAIL=1 \
  BURIN_HARN_BINARY="$fake_harn" "$repo_root/scripts/harnw" run scripts/grade-pr.harn >/dev/null 2>&1; then
  echo "grader should refuse when host authentication cannot be resolved" >&2
  exit 1
fi
if [[ -s "$log" ]]; then
  echo "grader refusal should occur before Harn starts" >&2
  exit 1
fi
: > "$log"
if GH_TOKEN=fixture-token PATH="$tmp_dir:$PATH" FAKE_GH_READ_FAIL=1 \
  BURIN_HARN_BINARY="$fake_harn" "$repo_root/scripts/harnw" run scripts/grade-pr.harn -- https://github.com/example/project/pull/1 >/dev/null 2>&1; then
  echo "grader should refuse when the host budgeted read fails" >&2
  exit 1
fi
[[ ! -s "$log" ]]
if GH_TOKEN=fixture-token PATH="$tmp_dir:$PATH" BURIN_HARN_BINARY="$fake_harn" \
  "$repo_root/scripts/harnw" run scripts/grade-pr.harn -- https://example.invalid/pull/1 >/dev/null 2>&1; then
  echo "grader should reject a URL outside the GitHub acquisition contract" >&2
  exit 1
fi
[[ ! -s "$log" ]]
: > "$log"
if GH_TOKEN=fixture-token PATH="$tmp_dir:$PATH" FAKE_HARN_EXIT_CODE=37 \
  BURIN_HARN_BINARY="$fake_harn" "$repo_root/scripts/harnw" run scripts/grade-pr.harn -- https://github.com/example/project/pull/1 >/dev/null 2>&1; then
  echo "grader runtime failure unexpectedly passed" >&2
  exit 1
else
  [[ "$?" == 37 ]]
fi
failed_grade_facts="$(sed -n 's/^GRADE_PR_FACTS=//p' "$log" | head -1)"
[[ "$failed_grade_facts" == "$repo_root/.harn-tmp/grade-pr-facts."* ]]
[[ ! -e "$failed_grade_facts" ]]
: > "$log"
GH_TOKEN=fixture-token PATH="$tmp_dir:$PATH" FAKE_HARN_HOLD_FILE="$tmp_dir/release-grade" \
  BURIN_HARN_BINARY="$fake_harn" "$repo_root/scripts/harnw" run scripts/grade-pr.harn -- https://github.com/example/project/pull/1 >"$tmp_dir/signal-grade.out" 2>&1 &
grade_pid=$!
signal_grade_facts=""
for attempt in {1..200}; do
  signal_grade_facts="$(sed -n 's/^GRADE_PR_FACTS=//p' "$log" | head -1)"
  [[ -z "$signal_grade_facts" ]] || break
  sleep 0.1
done
[[ "$signal_grade_facts" == "$repo_root/.harn-tmp/grade-pr-facts."* ]]
[[ -f "$signal_grade_facts" ]]
kill -TERM "$grade_pid"
if wait "$grade_pid"; then
  echo 'signalled grader unexpectedly passed' >&2
  exit 1
fi
[[ ! -e "$signal_grade_facts" ]]
: > "$log"
env -u GH_TOKEN GITHUB_TOKEN=fixture-token PATH="$tmp_dir:$PATH" FAKE_GH_AUTH_FAIL=1 \
  BURIN_HARN_BINARY="$fake_harn" "$repo_root/scripts/harnw" run scripts/grade-pr.harn -- https://github.com/example/project/pull/1 >/dev/null
grep -q '^GH_TOKEN_PRESENT=yes$' "$log"
grep -Fq -- '--grant grade_gh_burin_token=env:GH_TOKEN,expose=GITHUB_TOKEN,for=burin' "$log"

# A named local-runtime entry point gets the loopback grant, and ONLY that grant:
# external egress stays denied (#9028).
: > "$log"
BURIN_HARN_BINARY="$fake_harn" "$repo_root/scripts/harnw" run scripts/repro-eval.harn -- --latest \
  2>"$tmp_dir/default.err" >/dev/null
# The grant NAMES the helper that builds the private network namespace, and that
# helper is the runtime binary being executed. Without it Linux refuses the
# grant at sandbox setup and the entry point dies before the run starts (#9030).
fake_harn_real="$(cd "$(dirname "$fake_harn")" && pwd -P)/$(basename "$fake_harn")"
installed_launcher=/opt/burin/bin/harn-netns-launch
# On a managed Linux runner the namespace permission is granted to ONE installed
# path and to nothing else, so that path is the candidate whenever installed.
# Everywhere else the runtime binary carries the same
# helper entry point and is the launcher (#9030).
expected_launcher="$fake_harn_real"
if [ -x "$installed_launcher" ]; then
  expected_launcher="$installed_launcher"
fi
# WHICH OUTCOME IS CORRECT HERE IS A PROPERTY OF THE HOST, and saying so is the
# point of the design: the grant follows a measurement, not a name. A host
# carrying the authorized launcher for this pin, and permitting it to map root,
# earns the grant. Anywhere else the fixture cannot create a namespace and the
# grant is withheld with a reason. Both branches assert, so neither can pass by
# the probe having quietly stopped running.
if [ "$(uname -s)" = Linux ] && ! grep -q "^argv=run --allow-process-loopback --netns-launcher $expected_launcher scripts/repro-eval.harn -- --latest$" "$log"; then
  grep -q "^argv=run scripts/repro-eval.harn -- --latest$" "$log"
  grep -qE "started no payload|own network namespace|did not stay readable" "$tmp_dir/default.err"
else
  grep -q "^argv=run --allow-process-loopback --netns-launcher $expected_launcher scripts/repro-eval.harn -- --latest$" "$log"
fi

# A repin must still probe the installed helper, even when product versions differ.
selection_root="$tmp_dir/launcher-selection"
mkdir -p "$selection_root/scripts" "$selection_root/Sources/BurinCore/Resources"
cp -R "$repo_root/scripts/lib" "$selection_root/scripts/"
cp "$repo_root/.harn-version" "$selection_root/"
cp "$repo_root/Sources/BurinCore/Resources/providers.toml" "$selection_root/Sources/BurinCore/Resources/"
candidate_launcher="$selection_root/installed-launcher"
candidate_log="$selection_root/launcher.log"
cat > "$candidate_launcher" <<EOF
#!/bin/bash
if [[ "\${1:-}" == --version ]]; then
  echo 'harn 0.0.0'
  exit 0
fi
printf '%s\n' "\${1:-}" >> "$candidate_log"
echo 'fixture helper refused namespace creation' >&2
exit 1
EOF
chmod +x "$candidate_launcher"
sed "s|^INSTALLED_NETNS_LAUNCHER=.*|INSTALLED_NETNS_LAUNCHER=\"$candidate_launcher\"|" \
  "$repo_root/scripts/harnw" > "$selection_root/scripts/harnw"
: > "$log"
BURIN_HARN_BINARY="$fake_harn" bash "$selection_root/scripts/harnw" \
  run scripts/repro-eval.harn 2>"$selection_root/selection.err" >/dev/null
if [ "$(uname -s)" = Linux ]; then
  [ "$(cat "$candidate_log")" = netns-launch ]
  grep -q 'fixture helper refused namespace creation' "$selection_root/selection.err"
  grep -q '^argv=run scripts/repro-eval.harn$' "$log"
else
  grep -q "^argv=run --allow-process-loopback --netns-launcher $candidate_launcher scripts/repro-eval.harn$" "$log"
fi

# Both branches of that resolution, decided here rather than by which machine
# runs the test. An operator override names an authorized launcher this host
# knows about and the repository does not.
: > "$log"
stub_launcher="$tmp_dir/stub-netns-launch"
# THE FORGERY ARM. An override may be any executable, and this one prints a
# plausible namespace identifier without creating anything. Every earlier shape
# of the probe granted for it: the exit status said success, and then the
# printed identifier differed from the parent's. The grant was rendered, the
# unauthorized path was forwarded, and the confined run died at sandbox setup on
# a host where it would otherwise have proceeded unprivileged. Nothing it prints
# is read any more.
printf '#!/bin/sh\necho "net:[1]"\n' > "$stub_launcher"
chmod +x "$stub_launcher"
BURIN_HARN_BINARY="$fake_harn" BURIN_HARN_NETNS_LAUNCHER="$stub_launcher" \
  "$repo_root/scripts/harnw" run scripts/repro-eval.harn 2>"$tmp_dir/stub.err" >/dev/null
if [ "$(uname -s)" = Linux ]; then
  grep -q "^argv=run scripts/repro-eval.harn$" "$log"
  grep -q "without a loopback grant" "$tmp_dir/stub.err"
  grep -q "started no payload" "$tmp_dir/stub.err"
else
  grep -q "^argv=run --allow-process-loopback --netns-launcher $stub_launcher scripts/repro-eval.harn$" "$log"
fi

# An override naming nothing runnable withholds the grant rather than passing a
# launcher the host would refuse: the run proceeds confined and says so, and a
# local runtime then reads as unreachable instead of the entry point dying.
: > "$log"
BURIN_HARN_BINARY="$fake_harn" BURIN_HARN_NETNS_LAUNCHER="$tmp_dir/no-such-launcher" \
  "$repo_root/scripts/harnw" run scripts/repro-eval.harn 2>"$tmp_dir/withheld.err" >/dev/null
grep -q "^argv=run scripts/repro-eval.harn$" "$log"
grep -q "without a loopback grant" "$tmp_dir/withheld.err"

# A launcher that reports nothing is withheld, however cleanly it exits. This
# is the arm that separates reading the outcome from trusting the launcher's
# account of itself: before, an override that exited 0 having done no work
# rendered the grant and left the real run unable to raise loopback.
: > "$log"
silent_launcher="$tmp_dir/silent-netns-launch"
printf '#!/bin/sh\nexit 0\n' > "$silent_launcher"
chmod +x "$silent_launcher"
BURIN_HARN_BINARY="$fake_harn" BURIN_HARN_NETNS_LAUNCHER="$silent_launcher" \
  "$repo_root/scripts/harnw" run scripts/repro-eval.harn 2>"$tmp_dir/silent.err" >/dev/null
if [ "$(uname -s)" = Linux ]; then
  grep -q "^argv=run scripts/repro-eval.harn$" "$log"
  grep -q "without a loopback grant" "$tmp_dir/silent.err"
  grep -q "started no payload" "$tmp_dir/silent.err"
else
  # macOS renders loopback-only without a namespace, so there is nothing to
  # report and nothing to read. Asserting that here rather than skipping keeps
  # the platform difference measured: a probe that quietly stopped running on
  # Linux would look exactly like this.
  grep -q "^argv=run --allow-process-loopback --netns-launcher $silent_launcher scripts/repro-eval.harn$" "$log"
  [ ! -s "$tmp_dir/silent.err" ]
fi

# THE ARM THAT PROVES THE COMPARISON FIRES, and the one the two above cannot
# replace. Both of those are refused for starting no payload at all, so the
# namespace read could be deleted and they would still pass. This launcher runs
# the payload honestly and simply creates no namespace, which is the realistic
# accident rather than a forgery, and it can only be caught by reading where
# that payload actually ended up.
: > "$log"
passthrough_launcher="$tmp_dir/passthrough-netns-launch"
{
  printf '#!/bin/sh\n'
  printf 'while [ "$#" -gt 0 ]; do\n'
  printf '  if [ "$1" = "--" ]; then shift; break; fi\n'
  printf '  shift\n'
  printf 'done\n'
  printf 'exec "$@"\n'
} > "$passthrough_launcher"
chmod +x "$passthrough_launcher"
BURIN_HARN_BINARY="$fake_harn" BURIN_HARN_NETNS_LAUNCHER="$passthrough_launcher" \
  "$repo_root/scripts/harnw" run scripts/repro-eval.harn 2>"$tmp_dir/passthrough.err" >/dev/null
if [ "$(uname -s)" = Linux ]; then
  grep -q "^argv=run scripts/repro-eval.harn$" "$log"
  grep -q "without a loopback grant" "$tmp_dir/passthrough.err"
  grep -q "own network namespace" "$tmp_dir/passthrough.err"
else
  grep -q "^argv=run --allow-process-loopback --netns-launcher $passthrough_launcher scripts/repro-eval.harn$" "$log"
  [ ! -s "$tmp_dir/passthrough.err" ]
fi

# The CANONICAL EVAL ENTRY POINT is on the list too (#9083). It probes the same
# local runtime the other two do, and before this it was the one caller that
# could not be confined without losing the probe. The assertion is parity with
# `repro-eval.harn` on this host rather than a second copy of the launcher
# resolution, because the resolution is the same code and a second copy would
# drift. The first arm above already decided which outcome this host earns.
#
# It is ALSO the one caller on both lists, so it is where the two grants have
# to compose (#9088). They are different axes and the assertion says so: the
# provider egress flag and the loopback flag both appear, in that order, and
# neither substitutes for the other.
: > "$log"
BURIN_HARN_BINARY="$fake_harn" "$repo_root/scripts/harnw" run scripts/run-eval.harn -- --help \
  2>"$tmp_dir/runeval.err" >/dev/null
if [ "$(uname -s)" = Linux ] && ! grep -q "^argv=run --allow-process-network --allow-process-loopback --netns-launcher $expected_launcher scripts/run-eval.harn -- --help$" "$log"; then
  # Loopback withheld on this host, but the egress grant does not depend on a
  # namespace launcher and must still be rendered.
  grep -q "^argv=run --allow-process-network scripts/run-eval.harn -- --help$" "$log"
  grep -qE "started no payload|own network namespace|did not stay readable" "$tmp_dir/runeval.err"
else
  grep -q "^argv=run --allow-process-network --allow-process-loopback --netns-launcher $expected_launcher scripts/run-eval.harn -- --help$" "$log"
fi
grep -q "^HARN_EGRESS_DEFAULT=deny$" "$log"

# CONTROL, and the one that keeps this scoped: a script NOT on the list is
# untouched. A blanket flag would widen every confined run and this test would
# still pass, so the negative case is the one that holds the scope.
: > "$log"
BURIN_HARN_BINARY="$fake_harn" "$repo_root/scripts/harnw" run scripts/meter-stick.harn -- --help >/dev/null
grep -q "^argv=run scripts/meter-stick.harn -- --help$" "$log"

# Already granted by the caller: not added twice.
: > "$log"
BURIN_HARN_BINARY="$fake_harn" \
  "$repo_root/scripts/harnw" run --allow-process-loopback scripts/repro-eval.harn >/dev/null
grep -q "^argv=run --allow-process-loopback scripts/repro-eval.harn$" "$log"

# A run with no sandbox has nothing to grant, so the flag is not added.
: > "$log"
BURIN_HARN_BINARY="$fake_harn" \
  "$repo_root/scripts/harnw" run --no-sandbox scripts/repro-eval.harn >/dev/null
grep -q "^argv=run --no-sandbox scripts/repro-eval.harn$" "$log"

# PROVIDER EGRESS (#9088). A named hosted-model entry point gets the child
# network grant and the projected allowlist, and the deny default comes with
# it: a grant with no allowlist would be the same silence it replaces.
#
# The static arm runs with every override variable cleared. This developer's
# own environment sets some of them, and a run that inherited one would add a
# host the committed projection does not name and turn the exact comparison
# below into a comparison with whoever ran the test.
override_unset=()
while read -r name; do
  [ -n "$name" ] && override_unset+=(-u "$name")
done < <(grep '^override ' "$repo_root/scripts/config/provider-egress-allowlist.txt" | cut -d' ' -f2)
[ "${#override_unset[@]}" -gt 0 ]
: > "$log"
env "${override_unset[@]}" BURIN_HARN_BINARY="$fake_harn" \
  "$repo_root/scripts/harnw" run scripts/evaluator.harn -- --latest >/dev/null
grep -q "^argv=run --allow-process-network scripts/evaluator.harn -- --latest$" "$log"
grep -q "^HARN_EGRESS_DEFAULT=deny$" "$log"
# Asserted against the projection the repository actually holds, so a fixture
# that drifted from the generated allowlist fails here rather than agreeing
# with a copy of itself. `override` lines name variables, never hosts, and are
# resolved at launch rather than being part of the static list.
expected_allow="$(grep -v '^#' "$repo_root/scripts/config/provider-egress-allowlist.txt" \
  | grep -vE '^$|^override ' | paste -sd, -)"
[ -n "$expected_allow" ]
grep -q "^HARN_EGRESS_ALLOW=$expected_allow$" "$log"
# A templated catalog endpoint has no host until something fills it in, and
# emitting it verbatim would put a string here that no request can match.
case "$expected_allow" in
  *"{"*|*"}"*)
    echo "provider egress allowlist names a templated host" >&2
    exit 1
    ;;
esac
# The allowlist is external hosts only. Loopback is the other axis and has its
# own grant; reaching it through this one would be a grant nobody reads as one.
case "$expected_allow" in
  *localhost:*|*127.0.0.1:*|*"[::1]":*)
    echo "provider egress allowlist names a loopback host" >&2
    exit 1
    ;;
esac

# CONTROL for that grant, and the one that keeps it scoped: a script NOT on the
# hosted-model list is untouched, and neither variable is fabricated for it.
: > "$log"
BURIN_HARN_BINARY="$fake_harn" \
  "$repo_root/scripts/harnw" run scripts/meter-stick.harn -- --help >/dev/null
grep -q "^argv=run scripts/meter-stick.harn -- --help$" "$log"
grep -q "^HARN_EGRESS_DEFAULT=<unset>$" "$log"
grep -q "^HARN_EGRESS_ALLOW=<unset>$" "$log"

# An operator who set the allowlist is steering; the projection is the default,
# not an override. The grant is still rendered, because the caller asked for a
# policy rather than for no network.
: > "$log"
HARN_EGRESS_ALLOW="example.invalid:443" BURIN_HARN_BINARY="$fake_harn" \
  "$repo_root/scripts/harnw" run scripts/evaluator.harn >/dev/null
grep -q "^argv=run --allow-process-network scripts/evaluator.harn$" "$log"
grep -q "^HARN_EGRESS_ALLOW=example.invalid:443$" "$log"

# THE CATALOG ENDPOINT IS ONLY THE DEFAULT. Most providers accept a base URL
# from the environment, and three have no static host at all because their
# catalog endpoint is a template. A policy built from the static column alone
# denies the endpoint the operator actually configured, and that denial reads
# as the provider being down rather than as a policy decision.
: > "$log"
override_var="$(grep '^override ' "$repo_root/scripts/config/provider-egress-allowlist.txt" \
  | head -1 | cut -d' ' -f2)"
[ -n "$override_var" ]
env "$override_var=https://gateway.test.invalid/v1" BURIN_HARN_BINARY="$fake_harn" \
  "$repo_root/scripts/harnw" run scripts/evaluator.harn \
  2>"$tmp_dir/override.err" >/dev/null
grep -q "^HARN_EGRESS_ALLOW=.*gateway\.test\.invalid:443" "$log"
grep -q "$override_var adds gateway.test.invalid:443" "$tmp_dir/override.err"
# The decision is printed, not merely taken.
grep -q "provider egress policy armed" "$tmp_dir/override.err"

# An override pointed at loopback belongs to the OTHER grant and must not be
# smuggled into the external allowlist through this door.
: > "$log"
env "$override_var=http://127.0.0.1:9/v1" BURIN_HARN_BINARY="$fake_harn" \
  "$repo_root/scripts/harnw" run scripts/evaluator.harn \
  2>"$tmp_dir/override-loopback.err" >/dev/null
grep -q "$override_var names .*which is loopback" "$tmp_dir/override-loopback.err"
if grep -q "^HARN_EGRESS_ALLOW=.*127\.0\.0\.1:9" "$log"; then
  echo "a loopback override reached the external egress allowlist" >&2
  exit 1
fi

# EVERY LOOPBACK FORM, NOT FOUR LITERAL SPELLINGS. The first version of this
# guard was a case pattern over `localhost`, `127.0.0.1`, `0.0.0.0` and
# `[::1]`, so it answered differently for the same machine spelled
# differently: `HTTP://LOCALHOST:9` is not `localhost:9` to a case-sensitive
# match, and `127.0.0.2` is loopback that the pattern never named. A guard
# whose answer depends on typography is not a guard.
#
# Each form is asserted twice: the refusal is spoken, AND the host does not
# reach the allowlist. The second assertion is the one that matters, because
# a guard that prints the line and appends anyway would pass the first.
loopback_forms='HTTP://LOCALHOST:9/v1
http://localhost.:9/v1
http://127.0.0.2:9/v1
http://127.1:9/v1
http://api.localhost:9/v1
http://0.0.0.0:9/v1
http://[::1]:9/v1
http://[::ffff:127.0.0.1]:9/v1'
while IFS= read -r loopback_form; do
  [ -n "$loopback_form" ] || continue
  : > "$log"
  env "$override_var=$loopback_form" BURIN_HARN_BINARY="$fake_harn" \
    "$repo_root/scripts/harnw" run scripts/evaluator.harn \
    2>"$tmp_dir/override-loopback-form.err" >/dev/null
  # Scoped to the variable under test. An unscoped grep for the refusal line
  # matches whatever loopback override the ambient environment happens to
  # carry (a developer with a local runtime configured has one), so it would
  # pass without the form under test being refused at all.
  if ! grep -q "$override_var names .*which is loopback" "$tmp_dir/override-loopback-form.err"; then
    echo "harnw did not refuse the loopback override $loopback_form" >&2
    exit 1
  fi
  # Non-vacuity: the policy was armed at all, so the arm is not passing
  # because the run never reached the guard.
  grep -q "provider egress policy armed" "$tmp_dir/override-loopback-form.err"
  if grep -qiE "^HARN_EGRESS_ALLOW=.*(localhost|127\.|0\.0\.0\.0|::1|::ffff)" "$log"; then
    echo "the loopback override $loopback_form reached the external allowlist" >&2
    exit 1
  fi
done <<LOOPBACK_FORMS
$loopback_forms
LOOPBACK_FORMS

# POSITIVE CONTROL for the loop above: a non-loopback host that merely LOOKS
# like one must still be allowed, so the widened guard cannot have collapsed
# into refusing everything. `127.example.invalid` is a hostname, not an
# address in 127.0.0.0/8, and an uppercase spelling of an ordinary host is
# normalized rather than refused.
: > "$log"
env "$override_var=HTTPS://GATEWAY.TEST.INVALID/v1" BURIN_HARN_BINARY="$fake_harn" \
  "$repo_root/scripts/harnw" run scripts/evaluator.harn \
  2>"$tmp_dir/override-upper.err" >/dev/null
grep -q "^HARN_EGRESS_ALLOW=.*gateway\.test\.invalid:443" "$log"
if grep -q "$override_var names .*which is loopback" "$tmp_dir/override-upper.err"; then
  echo "an ordinary uppercase host was refused as loopback" >&2
  exit 1
fi
: > "$log"
env "$override_var=http://127.example.invalid:9/v1" BURIN_HARN_BINARY="$fake_harn" \
  "$repo_root/scripts/harnw" run scripts/evaluator.harn \
  2>"$tmp_dir/override-hostlike.err" >/dev/null
grep -q "^HARN_EGRESS_ALLOW=.*127\.example\.invalid:9" "$log"
if grep -q "$override_var names .*which is loopback" "$tmp_dir/override-hostlike.err"; then
  echo "a hostname beginning 127. was refused as an address in 127.0.0.0/8" >&2
  exit 1
fi

# THE SECOND ARM, and the one that must not become a silent drop. An override
# that is set but cannot be parsed into a host names a provider this policy
# cannot cover. Continuing would deny exactly the endpoint the operator
# configured and report it as unreachable, so the run refuses and says which
# variable it could not resolve.
: > "$log"
set +e
env "$override_var=not a url at all" BURIN_HARN_BINARY="$fake_harn" \
  "$repo_root/scripts/harnw" run scripts/evaluator.harn \
  2>"$tmp_dir/override-bad.err" >/dev/null
override_bad_status=$?
set -e
[ "$override_bad_status" -ne 0 ]
grep -q "refusing to start a confined run" "$tmp_dir/override-bad.err"
grep -q "$override_var" "$tmp_dir/override-bad.err"
# It refused BEFORE handing anything to the runtime, so the run did not start.
if [ -s "$log" ]; then
  echo "an unresolvable override still launched the runtime" >&2
  exit 1
fi

# A run with no sandbox has no egress policy to render either.
: > "$log"
BURIN_HARN_BINARY="$fake_harn" \
  "$repo_root/scripts/harnw" run --no-sandbox scripts/evaluator.harn >/dev/null
grep -q "^argv=run --no-sandbox scripts/evaluator.harn$" "$log"
grep -q "^HARN_EGRESS_ALLOW=<unset>$" "$log"

# THE ARM THAT MATTERS MOST, because its failure mode is silence. An allowlist
# that cannot be read must not leave the run confined and quiet: that is the
# unreachable-provider reading this whole grant exists to end, and it would be
# indistinguishable from the grant working. The grant is withheld and NAMED.
: > "$log"
missing_allowlist_err="$tmp_dir/missing-allowlist.err"
allowlist_file="$repo_root/scripts/config/provider-egress-allowlist.txt"
moved_allowlist="$tmp_dir/provider-egress-allowlist.txt"
# The restore is in the EXIT trap as well as inline. This arm moves a tracked
# file out of the working tree, and an assertion failing between the two `mv`s
# would otherwise leave the repository missing it.
trap 'if [ -f "$moved_allowlist" ]; then mv "$moved_allowlist" "$allowlist_file"; fi; rm -rf "$tmp_dir"' EXIT
mv "$allowlist_file" "$moved_allowlist"
BURIN_HARN_BINARY="$fake_harn" \
  "$repo_root/scripts/harnw" run scripts/evaluator.harn \
  2>"$missing_allowlist_err" >/dev/null
mv "$moved_allowlist" "$allowlist_file"
grep -q "^argv=run scripts/evaluator.harn$" "$log"
grep -q "^HARN_EGRESS_ALLOW=<unset>$" "$log"
grep -q "without a provider egress grant" "$missing_allowlist_err"
grep -q "read as unreachable" "$missing_allowlist_err"

# A launcher that cannot map root withholds the grant and NAMES why, rather
# than passing a launcher the host will refuse at sandbox setup. This is the
# arm that distinguishes the probe from an assumption: the resolution is
# unchanged and only the launcher's own answer differs.
#
# It matters because the permission is not the one the old probe measured. A
# host that restricts unprivileged namespaces still lets the creation succeed
# and refuses the root mapping, so a probe of creation reads ready on a host
# where the real operation is denied.
: > "$log"
# The override names the fixture as the launcher on purpose. Without it this
# arm asserts nothing on a host that has the installed launcher, because
# resolution would pick that one and the fixture's answer would never be read:
# the case would pass by measuring a different launcher entirely.
FAKE_HARN_NETNS_REFUSES=1 BURIN_HARN_BINARY="$fake_harn" \
  BURIN_HARN_NETNS_LAUNCHER="$fake_harn" \
  "$repo_root/scripts/harnw" run scripts/repro-eval.harn 2>"$tmp_dir/refused.err" >/dev/null
if [ "$(uname -s)" = Linux ]; then
  grep -q "^argv=run scripts/repro-eval.harn$" "$log"
  grep -q "without a loopback grant" "$tmp_dir/refused.err"
  grep -q "could not build a private network namespace" "$tmp_dir/refused.err"
else
  # macOS renders loopback-only without a namespace, so there is no permission
  # to ask about and the launcher is never probed. Asserting that here rather
  # than skipping keeps the platform difference measured: a probe that quietly
  # stopped running on Linux would look exactly like this.
  # The override is taken verbatim, so the launcher named here is the fixture
  # rather than the resolved default.
  grep -q "^argv=run --allow-process-loopback --netns-launcher $fake_harn scripts/repro-eval.harn$" "$log"
  [ ! -s "$tmp_dir/refused.err" ]
fi

# A checkout with no runtime must exit 127, the status the agent shell guard
# reads as "no interpreter yet" and stays open on. Any other status makes the
# guard deny every command, including the fetch that would install the runtime.
bare_root="$tmp_dir/bare-checkout"
mkdir -p "$bare_root/scripts"
cp "$repo_root/scripts/harnw" "$bare_root/scripts/"
cp -R "$repo_root/scripts/lib" "$bare_root/scripts/"
cp "$repo_root/.harn-version" "$bare_root/"
bare_status=0
env -u BURIN_HARN_BINARY PATH=/usr/bin:/bin BURIN_HARNW_AUTO_FETCH=0 \
  "$bare_root/scripts/harnw" --version 2>"$tmp_dir/bare.err" || bare_status=$?
if [[ "$bare_status" != 127 ]]; then
  echo "harnw without a runtime exited $bare_status, want 127" >&2
  cat "$tmp_dir/bare.err" >&2
  exit 1
fi

# Only judge entrypoints start under the host scratch owner.
owned_scratch_case() { # $1 = want set|unset; $2 = cwd; remaining = harnw args
  local want="$1" dir="$2" seen
  shift 2
  : > "$log"
  (cd "$dir" && BURIN_HARN_BINARY="$fake_harn" BURIN_OWNED_SCRATCH_ROOT="${STALE_ROOT:-}" \
    "$repo_root/scripts/harnw" "$@" >/dev/null 2>"$tmp_dir/owned-case.err") || {
    echo "harnw $* failed" >&2; cat "$tmp_dir/owned-case.err" >&2; exit 1; }
  seen="$(sed -n 's/^OWNED_SCRATCH=//p' "$log" | tail -1)"
  if [[ "$want" == unset ]]; then
    [[ "$seen" == "<unset>" ]] || { echo "harnw $* (in $dir) got host scratch $seen" >&2; exit 1; }
  else
    [[ "$seen" != "<unset>" && -n "$seen" ]] || { echo "harnw $* (in $dir) skipped the host owner" >&2; exit 1; }
  fi
}
fixture_rel=scripts/tests/fixtures/owned-scratch-lifecycle.harn
owned_scratch_case unset "$tmp_dir" run fixture.harn
STALE_ROOT="$tmp_dir" owned_scratch_case unset "$tmp_dir" run fixture.harn
owned_scratch_case set "$repo_root" run "$fixture_rel"
owned_scratch_case set "$repo_root/scripts" run ../scripts/tests/../tests/fixtures/owned-scratch-lifecycle.harn
owned_scratch_case set "$repo_root" test --filter nothing-matches
owned_scratch_case set "$repo_root" test scripts/tests/fixtures
owned_scratch_case unset "$repo_root" test Sources/BurinCore/Resources/pipeline-tests/tests
ln -s "$repo_root" "$tmp_dir/linked-checkout"
owned_scratch_case set "$tmp_dir/linked-checkout" run "$fixture_rel"

node --test "$repo_root/scripts/tests/test-harn-test-pipeline-input.mjs"
echo "harnw flags isolation tests passed"
