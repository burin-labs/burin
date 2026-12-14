#!/usr/bin/env bash
# scripts/tests/lib/git-fixture.sh under a hostile host signing policy, plus
# the class guard: every shell or Node test that commits into a temporary
# repository must isolate that repository from ambient signing (bc#7676).
set -euo pipefail

repo_root="$(cd "$(dirname "$0")/../.." && pwd)"
source "$repo_root/scripts/tests/lib/git-fixture.sh"
git_fixture_detach_from_hook_env

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

fail() {
  echo "test_git_fixture_sh: $*" >&2
  exit 1
}

# A host that requires SSH-signed commits and has no signing program. Scoped
# to this process through GIT_CONFIG_GLOBAL so the developer's own Git
# configuration is neither read nor touched.
hostile="$tmp/hostile-gitconfig"
cat >"$hostile" <<'EOF'
[user]
	name = Hostile Host
	email = hostile@example.invalid
	signingkey = /nonexistent/hostile-signing-key.pub
[commit]
	gpgsign = true
[tag]
	gpgsign = true
[gpg]
	format = ssh
[gpg "ssh"]
	program = /nonexistent/ssh-keygen-missing
EOF
export GIT_CONFIG_GLOBAL="$hostile" GIT_CONFIG_NOSYSTEM=1

# Control: the hostile policy really does kill an unconfigured fixture commit.
unguarded="$tmp/unguarded"
git init -q -b main "$unguarded"
if git -C "$unguarded" commit -q --allow-empty -m control 2>/dev/null; then
  fail "the hostile signing policy did not reject an unguarded commit; the control is inert"
fi

# The helper makes the same repository commit and tag under that policy.
guarded="$tmp/guarded"
git init -q -b main "$guarded"
git_fixture_configure "$guarded"
git -C "$guarded" commit -q --allow-empty -m "guarded fixture" ||
  fail "git_fixture_configure did not let a fixture commit under hostile signing"
git -C "$guarded" tag -a v0 -m "guarded tag" ||
  fail "git_fixture_configure did not let a fixture tag under hostile signing"
# Identity is read back from config, not the commit: a Git hook exports
# GIT_AUTHOR_NAME into its children and that outranks config on purpose.
[[ "$(git -C "$guarded" config --get user.name)" == "Burin Fixture" ]] ||
  fail "default fixture identity was not applied"

# Repository-local means a clone is a new repository: it fails until it is
# configured too. This is the shape that bit the CI runner cleanup fixture.
clone="$tmp/clone"
git clone -q "$guarded" "$clone"
if git -C "$clone" commit -q --allow-empty -m "unguarded clone" 2>/dev/null; then
  fail "a clone inherited the fixture policy; the test that follows would prove nothing"
fi
git_fixture_configure "$clone" "Clone Writer" clone@example.invalid
git -C "$clone" commit -q --allow-empty -m "guarded clone" ||
  fail "git_fixture_configure did not repair the clone"
[[ "$(git -C "$clone" config --get user.name)" == "Clone Writer" ]] ||
  fail "explicit fixture identity was not applied to the clone"

# A linked worktree shares its parent's configuration and needs no call.
git -C "$guarded" worktree add -q "$tmp/linked" -b linked
git -C "$tmp/linked" commit -q --allow-empty -m "linked worktree" ||
  fail "a linked worktree of a configured fixture could not commit"

# The override stayed repository-local: the hostile policy is still what an
# unrelated repository sees, so production signing behavior stays observable.
[[ "$(git -C "$unguarded" config --get commit.gpgsign)" == "true" ]] ||
  fail "the fixture helper leaked past its repository"

# Class guard. Any test under scripts/tests that commits into a Git repository
# must isolate it: source the shared helper, disable signing repository-
# locally, pass --no-gpg-sign, or scope the whole process with
# GIT_CONFIG_GLOBAL. `commit-tree` is plumbing and never signs.
fixture_has_commit() {
  # Node argv entries start an array/call, follow a comma, or occupy their own
  # line. A GitHub response field such as type: "commit", is data, not argv.
  grep -Eq '(^|[^A-Za-z_-])git([[:space:]]+-C[[:space:]]+[^[:space:]]+)?([[:space:]]+-q)?[[:space:]]+commit([[:space:]]|$)|(^[[:space:]]*|[[(,][[:space:]]*)"commit",' "$1"
}

commit_probe="$tmp/commit-probe.ts"
printf '%s\n' 'object: { type: "commit", sha: source }' > "$commit_probe"
if fixture_has_commit "$commit_probe"; then
  fail "a GitHub object type was mistaken for a fixture commit"
fi
printf '%s\n' 'spawnSync("git", ["commit", "-m", "fixture"])' >> "$commit_probe"
fixture_has_commit "$commit_probe" ||
  fail "a real commit beside GitHub object data escaped the class guard"
printf '%s\n' '  "commit",' > "$commit_probe"
fixture_has_commit "$commit_probe" ||
  fail "a multiline commit argv entry escaped the class guard"

offenders=()
while IFS= read -r file; do
  [[ "$file" == "$repo_root/scripts/tests/test_git_fixture_sh.sh" ]] && continue
  fixture_has_commit "$file" || continue
  if grep -Eq "git-fixture\.sh|gpgsign[\"' =,]+false|--no-gpg-sign|GIT_CONFIG_GLOBAL" "$file"; then
    continue
  fi
  offenders+=("$file")
done < <(
  printf '%s\n' "$repo_root"/scripts/tests/*.sh "$repo_root"/scripts/tests/*.ts "$repo_root"/scripts/tests/*.mjs
)
if ((${#offenders[@]} > 0)); then
  {
    echo "test_git_fixture_sh: these tests commit into a Git fixture without isolating it from ambient signing:"
    printf '  %s\n' "${offenders[@]#"$repo_root"/}"
    echo "  Source scripts/tests/lib/git-fixture.sh and call git_fixture_configure on each repository (clones included)."
  } >&2
  exit 1
fi

echo "test_git_fixture_sh: ok"
