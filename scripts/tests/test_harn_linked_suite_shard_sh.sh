#!/usr/bin/env bash
# The harn-linked suite shards must run every app integration suite exactly
# once, including a suite added after the weights were measured.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
shard="$repo_root/scripts/ci/harn-linked-suite-shard.sh"
tmp_dir="$(mktemp -d)"
trap 'rm -rf "$tmp_dir"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }

metadata="$tmp_dir/metadata.json"
jq -n '{packages: [
  {name: "burin-tui-app", targets: [
    {name: "burin_tui_app", kind: ["lib"]},
    {name: "burin", kind: ["bin"]},
    {name: "control_events_e2e", kind: ["test"]},
    {name: "output_contract", kind: ["test"]},
    {name: "peer_coordination_dogfood", kind: ["test"]},
    {name: "verify_window", kind: ["test"]},
    {name: "zz_suite_added_later", kind: ["test"]}
  ]},
  {name: "burin-tui-engine", targets: [
    {name: "engine_suite", kind: ["test"]},
    {name: "zz_engine_suite_added_later", kind: ["test"]}
  ]},
  {name: "burin-tui-headless", targets: [{name: "headless_suite", kind: ["test"]}]},
  {name: "burin-host-core-ffi", targets: [{name: "ffi_suite", kind: ["test"]}]}
]}' > "$metadata"

listed() { "$shard" "$1" "$2" "$metadata" | grep -vx -- '--test'; }
for count in 1 2 3 5; do
  union="$(for index in $(seq 1 "$count"); do listed "$index" "$count"; done | sort)"
  [[ "$union" == "$(printf '%s\n' control_events_e2e output_contract peer_coordination_dogfood verify_window zz_suite_added_later)" ]] \
    || fail "$count shards do not cover each app suite exactly once: $union"
done
[[ "$(listed 1 3)" == control_events_e2e ]] || fail 'the heaviest suite must take the first shard alone'
[[ "$("$shard" 1 1 "$metadata" | head -1)" == --test ]] || fail 'each suite must be passed as --test'
if "$shard" 4 3 "$metadata" >/dev/null 2>&1; then fail 'a shard outside the count was accepted'; fi
jq '.packages[0].targets |= map(select(.kind != ["test"]))' "$metadata" > "$tmp_dir/none.json"
if "$shard" 1 1 "$tmp_dir/none.json" >/dev/null 2>&1; then fail 'no suites must be an error, not an empty shard'; fi

build="$repo_root/scripts/ci/harn-linked-build-targets.sh"
"$build" "$metadata" > "$tmp_dir/build-args"
printf '%s\n' -p burin-tui-engine -p burin-tui-headless -p burin-tui-app -p burin-host-core-ffi \
  --lib --bins --examples --test engine_suite --test ffi_suite --test headless_suite \
  --test zz_engine_suite_added_later > "$tmp_dir/expected-build-args"
diff -u "$tmp_dir/expected-build-args" "$tmp_dir/build-args" \
  || fail 'the build leg must retain every owned package and non-app integration suite'
jq '.packages[0].targets += [{name: "engine_suite", kind: ["test"]}]' "$metadata" > "$tmp_dir/collision.json"
if "$build" "$tmp_dir/collision.json" >/dev/null 2>&1; then fail 'a shared app/build suite was accepted'; fi
jq '.packages |= map(if .name != "burin-tui-app" then .targets |= map(select(.kind != ["test"])) else . end)' \
  "$metadata" > "$tmp_dir/no-build-suites.json"
if "$build" "$tmp_dir/no-build-suites.json" >/dev/null 2>&1; then fail 'an empty build suite census was accepted'; fi
echo "harn-linked-suite-shard: all cases passed"
