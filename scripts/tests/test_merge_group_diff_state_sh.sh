#!/usr/bin/env bash
# The merge-group selector must distinguish a real diff from an empty or
# unreadable range. Empty is comprehensive; missing commits fail the job.
set -euo pipefail

repo_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
selector="$repo_root/scripts/ci/merge-group-diff-state.ts"
fixture=$(mktemp -d)
scratch=$(mktemp -d)
trap 'rm -rf "$fixture" "$scratch"' EXIT
# Write path-filter outputs the way the workflow's filter-outputs step does.
outputs_file() {
  printf '%s' "$1" >"$scratch/filter-outputs.json"
  printf '%s' "$scratch/filter-outputs.json"
}
git -C "$fixture" init -q
git -C "$fixture" config user.name fixture
git -C "$fixture" config user.email fixture@example.invalid
git -C "$fixture" config commit.gpgsign false
printf 'base\n' >"$fixture/file.txt"
git -C "$fixture" add file.txt
git -C "$fixture" commit -qm base
base=$(git -C "$fixture" rev-parse HEAD)

output=$(cd "$fixture" && node --experimental-strip-types --no-warnings "$selector" "$base" "$base")
[[ "$output" == *$'force_all=true\nchanged_paths=0\nunmatched_paths=0'* ]]

printf 'head\n' >"$fixture/file.txt"
git -C "$fixture" commit -qam head
head=$(git -C "$fixture" rev-parse HEAD)
output=$(cd "$fixture" && FILTER_OUTPUTS_PATH="$(outputs_file '{"docs_files":"[\"file.txt\"]"}')" node --experimental-strip-types --no-warnings "$selector" "$base" "$head")
[[ "$output" == $'force_all=false\nchanged_paths=1\nunmatched_paths=0' ]]

# A merge-group head contains the combined commits in the queue batch. Both
# registered paths must be checked against the exact base..head union.
mkdir -p "$fixture/docs" "$fixture/server/src"
printf 'docs\n' >"$fixture/docs/guide.md"
git -C "$fixture" add docs/guide.md
git -C "$fixture" commit -qm docs-entry
printf 'server\n' >"$fixture/server/src/index.ts"
git -C "$fixture" add server/src/index.ts
git -C "$fixture" commit -qm server-entry
batch_head=$(git -C "$fixture" rev-parse HEAD)
output=$(cd "$fixture" && FILTER_OUTPUTS_PATH="$(outputs_file '{"docs_files":"[\"docs/guide.md\"]","server_files":"[\"server/src/index.ts\"]"}')" node --experimental-strip-types --no-warnings "$selector" "$head" "$batch_head")
[[ "$output" == $'force_all=false\nchanged_paths=2\nunmatched_paths=0' ]]

# A selector change is judged like any registered path: its pull request ran
# the full suite, and main's push run re-proves it (bc#10744).
for selector_path in \
  .github/ci-path-filters.yml \
  .github/workflows/ci.yml \
  scripts/ci/merge-group-diff-state.ts \
  scripts/tests/test_merge_group_diff_state_sh.sh \
  scripts/ci/merge-group-candidate-diff.ts \
  scripts/lib/ci-candidate-diff.ts; do
  selector_base=$(git -C "$fixture" rev-parse HEAD)
  mkdir -p "$fixture/$(dirname "$selector_path")"
  printf 'selection wiring changed\n' >"$fixture/$selector_path"
  git -C "$fixture" add "$selector_path"
  git -C "$fixture" commit -qm "change $selector_path"
  selector_head=$(git -C "$fixture" rev-parse HEAD)
  outputs_json=$(python3 -c 'import json,sys; print(json.dumps({"ci_config_files": json.dumps([sys.argv[1]])}))' "$selector_path")
  output=$(cd "$fixture" && FILTER_OUTPUTS_PATH="$(outputs_file "$outputs_json")" node --experimental-strip-types --no-warnings "$selector" "$selector_base" "$selector_head")
  [[ "$output" == $'force_all=false\nchanged_paths=1\nunmatched_paths=0' ]]
done

output=$(cd "$fixture" && FILTER_OUTPUTS_PATH="$(outputs_file '{"docs_files":"[]"}')" node --experimental-strip-types --no-warnings "$selector" "$base" "$head")
[[ "$output" == *$'force_all=true\nchanged_paths=1\nunmatched_paths=1'* ]]

mixed_base=$(git -C "$fixture" rev-parse HEAD)
mkdir -p "$fixture/registered"
printf 'registered\n' >"$fixture/registered/file.txt"
printf 'unregistered\n' >"$fixture/unregistered.txt"
git -C "$fixture" add registered/file.txt unregistered.txt
git -C "$fixture" commit -qm mixed
mixed=$(git -C "$fixture" rev-parse HEAD)
output=$(cd "$fixture" && FILTER_OUTPUTS_PATH="$(outputs_file '{"docs_files":"[\"registered/file.txt\"]"}')" node --experimental-strip-types --no-warnings "$selector" "$mixed_base" "$mixed")
[[ "$output" == *$'force_all=true\nchanged_paths=2\nunmatched_paths=1'* ]]

output=$(cd "$fixture" && FILTER_OUTPUTS_PATH="$(outputs_file '{"docs_files":"not-json"}')" node --experimental-strip-types --no-warnings "$selector" "$mixed_base" "$mixed")
[[ "$output" == *$'force_all=true\nchanged_paths=2\nunmatched_paths=0'* ]]

large_outputs=$(python3 -c 'print("x" * 65537)')
output=$(cd "$fixture" && FILTER_OUTPUTS_PATH="$(outputs_file "$large_outputs")" node --experimental-strip-types --no-warnings "$selector" "$mixed_base" "$mixed")
[[ "$output" == *'force_all=true'* && "$output" == *'changed_paths=2'* ]]

if (cd "$fixture" && node --experimental-strip-types --no-warnings "$selector" '' "$head") >/dev/null 2>&1; then
  echo "merge-group selector accepted a missing base SHA" >&2
  exit 1
fi
if (cd "$fixture" && node --experimental-strip-types --no-warnings "$selector" "$base" "$(printf 'f%.0s' {1..40})") >/dev/null 2>&1; then
  echo "merge-group selector accepted an unavailable head commit" >&2
  exit 1
fi

echo "merge-group-diff-state-test: ok"
