#!/usr/bin/env bash
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
repair_script="${repo_root}/scripts/lib/repair-swiftpm-repository-cache.sh"
fixture_root="$(mktemp -d)"
trap 'rm -rf "$fixture_root"' EXIT

fail() {
  echo "test_repair_swiftpm_repository_cache: $*" >&2
  exit 1
}

cache_root="${fixture_root}/repositories"
healthy_repo="${cache_root}/healthy"
mkdir -p "$cache_root"
git init -q --bare "$healthy_repo"
fixture_blob="$(printf 'fixture\n' | git -C "$healthy_repo" hash-object -w --stdin)"
fixture_tree="$(printf '100644 blob %s\tfixture.txt\n' "$fixture_blob" | git -C "$healthy_repo" mktree)"
fixture_commit="$({
  printf 'fixture\n'
} | env \
  GIT_AUTHOR_NAME='SwiftPM cache test' \
  GIT_AUTHOR_EMAIL='swiftpm-cache-test@example.invalid' \
  GIT_COMMITTER_NAME='SwiftPM cache test' \
  GIT_COMMITTER_EMAIL='swiftpm-cache-test@example.invalid' \
  git -C "$healthy_repo" commit-tree "$fixture_tree")"
git -C "$healthy_repo" update-ref refs/heads/main "$fixture_commit"
git -C "$healthy_repo" symbolic-ref HEAD refs/heads/main
cp -R "$healthy_repo" "${cache_root}/corrupt clone"
zero_ref_repo="${cache_root}/zero-refs"
git init -q --bare "$zero_ref_repo"
mkdir "${cache_root}/not-a-repository"
outside_target="${fixture_root}/outside-target"
mkdir "$outside_target"
ln -s "$outside_target" "${cache_root}/unexpected-link"

corrupt_commit="$(git -C "${cache_root}/corrupt clone" rev-parse HEAD)"
corrupt_object="${cache_root}/corrupt clone/objects/${corrupt_commit:0:2}/${corrupt_commit:2}"
[ -f "$corrupt_object" ] || fail "fixture commit object was not loose"
rm -f -- "$corrupt_object"
if git -C "${cache_root}/corrupt clone" fsck --connectivity-only --no-dangling >/dev/null 2>&1; then
  fail "missing-object fixture did not falsify repository integrity"
fi
if ! git -C "$zero_ref_repo" fsck --connectivity-only --no-dangling >/dev/null 2>&1; then
  fail "zero-ref fixture must demonstrate fsck's vacuous success"
fi
if git -C "$zero_ref_repo" show-ref --quiet; then
  fail "zero-ref fixture unexpectedly contains a usable ref"
fi

first_output="$($repair_script "$cache_root" 2>&1)"
[ -d "${cache_root}/healthy" ] || fail "healthy repository was removed"
[ ! -e "${cache_root}/corrupt clone" ] || fail "missing-object repository survived"
[ ! -e "$zero_ref_repo" ] || fail "zero-ref repository survived"
[ ! -e "${cache_root}/not-a-repository" ] || fail "non-repository cache entry survived"
[ ! -e "${cache_root}/unexpected-link" ] || fail "unexpected cache symlink survived"
[ -d "$outside_target" ] || fail "cache symlink removal followed and deleted its target"
grep -q 'repaired=4' <<<"$first_output" || fail "repair count did not fire four times: ${first_output}"

second_output="$($repair_script "$cache_root" 2>&1)"
grep -q 'repaired=0' <<<"$second_output" || fail "healthy second pass was not a fixed point: ${second_output}"

unsafe_root="${fixture_root}/not-the-cache"
mkdir "$unsafe_root"
if "$repair_script" "$unsafe_root" >/dev/null 2>&1; then
  fail "unsafe root name was accepted"
fi
[ -d "$unsafe_root" ] || fail "refused root was mutated"

echo "test_repair_swiftpm_repository_cache: ok"
