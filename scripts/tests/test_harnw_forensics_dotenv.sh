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
dotenv="$tmp_dir/forensics.env"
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
# Validate the host's exact scratch grant before comparing caller arguments.
if [[ "\${1:-}" == run && -n "\${BURIN_OWNED_SCRATCH_ROOT:-}" ]]; then
  [[ "\${2:-}" == --write-root && "\${3:-}" == "\$BURIN_OWNED_SCRATCH_ROOT" && -d "\$3" ]] || exit 97
  set -- run "\${@:4}"
fi
{
  printf 'argv=%s\n' "\$*"
  printf 'FIREWORKS_API_KEY=%s\n' "\${FIREWORKS_API_KEY:-<unset>}"
} >> "$log"
EOF
chmod +x "$fake_harn"

printf 'FIREWORKS_API_KEY=fireworks-forensics-secret\n' > "$dotenv"

env -u FIREWORKS_API_KEY \
  BURIN_HARN_BINARY="$fake_harn" \
  BURIN_EVAL_ENV_FILE="$dotenv" \
  "$repo_root/scripts/harnw" run "$repo_root/scripts/transcript-judge.harn" -- --json >/dev/null
grep -q '^argv=run .*scripts/transcript-judge.harn -- --json$' "$log"
grep -q '^FIREWORKS_API_KEY=fireworks-forensics-secret$' "$log"

: > "$log"
env -u FIREWORKS_API_KEY \
  BURIN_HARN_BINARY="$fake_harn" \
  BURIN_EVAL_ENV_FILE="$dotenv" \
  "$repo_root/scripts/harnw" serve mcp "$repo_root/scripts/harness-debugger.mcp.harn" >/dev/null
grep -q '^argv=serve mcp .*scripts/harness-debugger.mcp.harn$' "$log"
grep -q '^FIREWORKS_API_KEY=fireworks-forensics-secret$' "$log"

: > "$log"
env -u FIREWORKS_API_KEY \
  BURIN_HARN_BINARY="$fake_harn" \
  BURIN_EVAL_ENV_FILE="$dotenv" \
  "$repo_root/scripts/harnw" run fixture.harn >/dev/null
grep -q '^argv=run fixture.harn$' "$log"
grep -q '^FIREWORKS_API_KEY=<unset>$' "$log"

for command in lint check parse fmt; do
  : > "$log"
  env -u FIREWORKS_API_KEY \
    BURIN_HARN_BINARY="$fake_harn" \
    BURIN_EVAL_ENV_FILE="$dotenv" \
    "$repo_root/scripts/harnw" "$command" "$repo_root/scripts/transcript-judge.harn" >/dev/null
  if ! grep -q '^FIREWORKS_API_KEY=<unset>$' "$log"; then
    echo "$command must not load provider credentials for source files" >&2
    exit 1
  fi
done

echo "harnw forensics dotenv tests passed"
