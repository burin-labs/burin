#!/usr/bin/env bash
set -euo pipefail

repo_root="$(cd "$(dirname "$0")/../.." && pwd)"
tmp_dir="$(mktemp -d)"
trap 'rm -rf "$tmp_dir"' EXIT

expected_version="$(tr -d "[:space:]" < "$repo_root/.harn-version")"
expected_version="${expected_version#v}"
expected_revision_json=null
if [[ -f "$repo_root/.harn-revision" ]]; then
  expected_revision_json="\"$(tr -d "[:space:]" < "$repo_root/.harn-revision")\""
fi
fake_harn="$tmp_dir/harn"
log="$tmp_dir/harn.log"
stderr_log="$tmp_dir/harnw.err"
checkout_providers="$repo_root/Sources/BurinCore/Resources/providers.toml"
inherited_providers="$tmp_dir/other-lane/Sources/BurinCore/Resources/providers.toml"

if [[ ! -f "$checkout_providers" ]]; then
  echo "expected this checkout to ship $checkout_providers" >&2
  exit 1
fi

# CI supplies a shared Harn cache for real jobs. This test owns discovery
# fixtures and must not let that ambient optimization choose their outcome.
unset HARN_CACHE_DIR XDG_CACHE_HOME BURIN_HARNW_INHERIT_HOST_PROVIDERS_CONFIG
export BURIN_HARN_ALLOW_VERSION_ONLY_RUNTIME=1

cat > "$fake_harn" <<FAKE
#!/usr/bin/env bash
set -euo pipefail
if [[ "\${1:-}" == "-V" ]]; then
  printf "harn %s\n" "$expected_version"
  exit 0
fi
if [[ "\${1:-}" == "version" && "\${2:-}" == "--json" ]]; then
  printf "%s\n" '{"schemaVersion":1,"ok":true,"data":{"name":"harn-cli","version":"$expected_version","description":"fixture","source_revision":$expected_revision_json},"error":null,"warnings":[]}'
  exit 0
fi
{
  printf "argv=%s\n" "\$*"
  printf "HARN_HOST_PROVIDERS_CONFIG=%s\n" "\${HARN_HOST_PROVIDERS_CONFIG:-<unset>}"
  printf "HARN_SECRET_PROVIDERS=%s\n" "\${HARN_SECRET_PROVIDERS:-<unset>}"
} >> "$log"
FAKE
chmod +x "$fake_harn"
if [[ -f "$repo_root/.harn-revision" ]]; then
  tr -d "[:space:]" < "$repo_root/.harn-revision" > "$tmp_dir/.harn-source-revision"
fi

run_harnw() {
  : > "$log"
  : > "$stderr_log"
  env "$@" BURIN_HARN_BINARY="$fake_harn" "$repo_root/scripts/harnw" test fixture.harn \
    >/dev/null 2>"$stderr_log"
}

run_harnw -u HARN_HOST_PROVIDERS_CONFIG -u BURIN_HARNW_INHERIT_HOST_PROVIDERS_CONFIG
grep -q "^HARN_HOST_PROVIDERS_CONFIG=$checkout_providers$" "$log"
grep -q '^HARN_SECRET_PROVIDERS=env$' "$log"
if grep -q "HARN_HOST_PROVIDERS_CONFIG" "$stderr_log"; then
  echo "silent default-set must not log a providers-config choice" >&2
  cat "$stderr_log" >&2
  exit 1
fi

run_harnw -u BURIN_HARNW_INHERIT_HOST_PROVIDERS_CONFIG HARN_HOST_PROVIDERS_CONFIG="$inherited_providers"
if ! grep -q "^HARN_HOST_PROVIDERS_CONFIG=$checkout_providers$" "$log"; then
  echo "inherited providers config leaked into fake harn" >&2
  cat "$log" >&2
  cat "$stderr_log" >&2
  exit 1
fi
if grep -q "^HARN_HOST_PROVIDERS_CONFIG=$inherited_providers$" "$log"; then
  echo "fake harn still saw the inherited providers path" >&2
  cat "$log" >&2
  exit 1
fi
grep -Fq "harnw: using checkout HARN_HOST_PROVIDERS_CONFIG=$checkout_providers (ignored inherited $inherited_providers)" "$stderr_log"

run_harnw \
  HARN_HOST_PROVIDERS_CONFIG="$inherited_providers" \
  BURIN_HARNW_INHERIT_HOST_PROVIDERS_CONFIG=1
if ! grep -q "^HARN_HOST_PROVIDERS_CONFIG=$inherited_providers$" "$log"; then
  echo "opt-in should keep the inherited providers path" >&2
  cat "$log" >&2
  cat "$stderr_log" >&2
  exit 1
fi
grep -Fq "harnw: using inherited HARN_HOST_PROVIDERS_CONFIG=$inherited_providers (BURIN_HARNW_INHERIT_HOST_PROVIDERS_CONFIG=1)" "$stderr_log"

: > "$log"
env -u HARN_SECRET_PROVIDERS BURIN_HARN_BINARY="$fake_harn" \
  "$repo_root/scripts/harnw" run scripts/test-harn-file.harn -- fixture.harn \
  >/dev/null 2>"$stderr_log"
grep -q '^HARN_SECRET_PROVIDERS=env$' "$log"

: > "$log"
env HARN_SECRET_PROVIDERS=keyring BURIN_HARN_BINARY="$fake_harn" \
  "$repo_root/scripts/harnw" run fixture.harn >/dev/null 2>"$stderr_log"
grep -q '^HARN_SECRET_PROVIDERS=keyring$' "$log"

# The structural gate must census direct headless launchers and reject an
# unguarded one. This fixture is the negative control for the live-tree scan.
fixture="$tmp_dir/secret-provider-gate"
mkdir -p "$fixture/scripts/tests"
cat > "$fixture/scripts/harnw" <<'EOF'
if targets_harn_test "$@" || targets_harn_test_file_runner "$@"; then
  export HARN_SECRET_PROVIDERS=env
fi
EOF
cat > "$fixture/scripts/run-eval.sh" <<'EOF'
export HARN_SECRET_PROVIDERS=env
"$script_dir/harnw" run fixture.harn
EOF
cat > "$fixture/scripts/tui-app-suite.sh" <<'EOF'
export BURIN_TESTING=1
export BURIN_CREDENTIAL_STORE_PATH="${root}/credential-store.json"
export HARN_SECRET_PROVIDERS=env
EOF
cat > "$fixture/scripts/meter-run.sh" <<'EOF'
export HARN_SECRET_PROVIDERS=env
"$BINARY" headless agent
EOF
cat > "$fixture/scripts/run-harn-pipeline-shard.sh" <<'EOF'
export HARN_SECRET_PROVIDERS=env
exec "${HARN_BIN}" test pipeline-tests/
EOF
cat > "$fixture/scripts/prewarm-harn-graph.sh" <<'EOF'
export HARN_SECRET_PROVIDERS=env
"${HARN_BIN}" test prewarm.harn
EOF
cat > "$fixture/scripts/run-harn-pipeline-budget-margin.sh" <<'EOF'
export HARN_SECRET_PROVIDERS=env
"${HARN_BIN}" test calibration/
exec "${HARN_BIN}" test pipeline-tests/
EOF
cat > "$fixture/scripts/plan-harn-pipeline-shards.sh" <<'EOF'
export HARN_SECRET_PROVIDERS=env
"${HARN_BIN}" test pipeline-tests/ --plan
EOF
cat > "$fixture/scripts/run-harn-smoke-matrix.sh" <<'EOF'
export HARN_SECRET_PROVIDERS=env
( cd "$probe_dir" && "${PINNED_HARN}" run "$probe_file" )
( cd "$probe_dir" && "${CANDIDATE_HARN}" run "$probe_file" )
"${harn_bin}" test pipeline-tests/
"${bin}" --harn "${harn_bin}"
EOF
cat > "$fixture/scripts/attest-source-linked-eval.sh" <<'EOF'
export HARN_SECRET_PROVIDERS=env
exec "${harn_cli}" run attest.harn
EOF
cat > "$fixture/scripts/github-pr-agent.sh" <<'EOF'
HARN_SECRET_PROVIDERS=env "$headless_bin" headless --project "$project_root"
EOF
mkdir -p "$fixture/scripts/harn-maturity"
cat > "$fixture/scripts/harn-maturity/run_gate.py" <<'EOF'
env = dict(os.environ)
subprocess.run([a.binary, "usage", "--json"], env=env)
env["HARN_SECRET_PROVIDERS"] = "env"
proc = subprocess.run([a.binary, "run", script, "--"] + args, env=env)
EOF
cat > "$fixture/scripts/tests/raw-launch.sh" <<'EOF'
HARN_SECRET_PROVIDERS=env ./Sources/BurinCore/Resources/bin/harn test fixture.harn
EOF
cat > "$fixture/scripts/tests/test_fetch_harn_precompile.sh" <<'EOF'
export HARN_SECRET_PROVIDERS=env
"${HARN_BIN}" time run fixture.harn
"${HARN_BIN}" run fixture.harn
EOF
cat > "$fixture/scripts/tests/test_harn_worker_policy.sh" <<'EOF'
export HARN_SECRET_PROVIDERS=env
"$harn_bin" test fixture.harn
EOF
cat > "$fixture/scripts/document-artifact-trial.ts" <<'EOF'
function findHeadlessBinary(explicit: string): string { return explicit }
const child = spawnSync(bin, [], {
  env: {
    HARN_SECRET_PROVIDERS: "env",
  },
})
const child = spawnSync(bin, [], {
  env: {
    HARN_SECRET_PROVIDERS: "env",
  },
})
EOF
bash "$repo_root/scripts/check-headless-secret-providers.sh" "$fixture"
PATH="/usr/bin:/bin:/usr/sbin:/sbin" bash "$repo_root/scripts/check-headless-secret-providers.sh" "$fixture"
cat >> "$fixture/scripts/document-artifact-trial.ts" <<'EOF'
const child = spawnSync(bin, [], {})
EOF
if bash "$repo_root/scripts/check-headless-secret-providers.sh" "$fixture" >"$tmp_dir/gate.out" 2>&1; then
  echo "secret-provider gate accepted a new unguarded TypeScript headless launch" >&2
  exit 1
fi
grep -q 'must provide HARN_SECRET_PROVIDERS=env in each child environment: scripts/document-artifact-trial.ts' "$tmp_dir/gate.out"
for unsafe_guard in comment after-launch; do
  if [[ "$unsafe_guard" == comment ]]; then
    cat > "$fixture/scripts/meter-run.sh" <<'UNSAFE'
# HARN_SECRET_PROVIDERS=env
"$BINARY" headless agent
UNSAFE
  else
    cat > "$fixture/scripts/meter-run.sh" <<'UNSAFE'
"$BINARY" headless agent
export HARN_SECRET_PROVIDERS=env
UNSAFE
  fi
  if bash "$repo_root/scripts/check-headless-secret-providers.sh" "$fixture" >"$tmp_dir/gate.out" 2>&1; then
    echo "secret-provider gate accepted a $unsafe_guard guard" >&2
    exit 1
  fi
  grep -q 'must assign HARN_SECRET_PROVIDERS=env before launch: scripts/meter-run.sh' "$tmp_dir/gate.out"
done

cat > "$fixture/scripts/harn-maturity/run_gate.py" <<'UNSAFE'
env = dict(os.environ)
subprocess.run([a.binary, "usage", "--json"], env=env)
proc = subprocess.run([a.binary, "run", script, "--"] + args, env=env)
UNSAFE
if bash "$repo_root/scripts/check-headless-secret-providers.sh" "$fixture" >"$tmp_dir/gate.out" 2>&1; then
  echo "secret-provider gate skipped an unguarded Python maturity launcher" >&2
  exit 1
fi
grep -q 'Python headless launcher must set child HARN_SECRET_PROVIDERS=env before subprocess.run: scripts/harn-maturity/run_gate.py' "$tmp_dir/gate.out"

cat > "$fixture/scripts/run-harn-pipeline-budget-margin.sh" <<'UNSAFE'
export HARN_SECRET_PROVIDERS=env
"${HARN_BIN}" test calibration/
unset HARN_SECRET_PROVIDERS
"${HARN_BIN}" test pipeline-tests/
UNSAFE
if bash "$repo_root/scripts/check-headless-secret-providers.sh" "$fixture" >"$tmp_dir/gate.out" 2>&1; then
  echo "secret-provider gate accepted an unguarded direct Harn pipeline launch" >&2
  exit 1
fi
grep -q 'must assign HARN_SECRET_PROVIDERS=env before launch: scripts/run-harn-pipeline-budget-margin.sh' "$tmp_dir/gate.out"

cat > "$fixture/scripts/unsupported-harn-test-launch.sh" <<'UNSUPPORTED'
HARN_BIN test pipeline-tests/
UNSUPPORTED
if bash "$repo_root/scripts/check-headless-secret-providers.sh" "$fixture" >"$tmp_dir/gate.out" 2>&1; then
  echo "secret-provider gate silently skipped an unsupported candidate launch syntax" >&2
  exit 1
fi
grep -q 'candidate has no recognized launch form: scripts/unsupported-harn-test-launch.sh' "$tmp_dir/gate.out"

cat > "$fixture/scripts/tests/test_fetch_harn_precompile.sh" <<'UNSAFE'
"${HARN_BIN}" time run fixture.harn
UNSAFE
if bash "$repo_root/scripts/check-headless-secret-providers.sh" "$fixture" >"$tmp_dir/gate.out" 2>&1; then
  echo "secret-provider gate missed an unguarded HARN_BIN trial launch" >&2
  exit 1
fi
grep -q 'must assign HARN_SECRET_PROVIDERS=env before launch: scripts/tests/test_fetch_harn_precompile.sh' "$tmp_dir/gate.out"

cat > "$fixture/scripts/tests/test_fetch_harn_precompile.sh" <<'EOF'
export HARN_SECRET_PROVIDERS=env
"${HARN_BIN}" time run fixture.harn
unset HARN_SECRET_PROVIDERS
"${HARN_BIN}" run fixture.harn
EOF
if bash "$repo_root/scripts/check-headless-secret-providers.sh" "$fixture" >"$tmp_dir/gate.out" 2>&1; then
  echo "secret-provider gate accepted an unguarded HARN_BIN run after time run" >&2
  exit 1
fi
grep -q 'must assign HARN_SECRET_PROVIDERS=env before launch: scripts/tests/test_fetch_harn_precompile.sh' "$tmp_dir/gate.out"

cat > "$fixture/scripts/tests/test_fetch_harn_precompile.sh" <<'EOF'
export HARN_SECRET_PROVIDERS=env
"${HARN_BIN}" time run fixture.harn
EOF
cat > "$fixture/scripts/tests/test_harn_worker_policy.sh" <<'UNSAFE'
"$harn_bin" test fixture.harn
UNSAFE
if bash "$repo_root/scripts/check-headless-secret-providers.sh" "$fixture" >"$tmp_dir/gate.out" 2>&1; then
  echo "secret-provider gate missed an unguarded harn_bin test launch" >&2
  exit 1
fi
grep -q 'must assign HARN_SECRET_PROVIDERS=env before launch: scripts/tests/test_harn_worker_policy.sh' "$tmp_dir/gate.out"

echo "harnw providers-config isolation tests passed"
