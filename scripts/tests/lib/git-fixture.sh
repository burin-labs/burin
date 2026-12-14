#!/usr/bin/env bash
# Repository-local identity and signing policy for temporary Git fixtures.
#
# Test fixtures inherit the host's Git configuration. On a host that requires
# signed commits (`commit.gpgsign=true`, `gpg.format=ssh`) with no signing
# agent reachable, a fixture's first commit dies with "failed to write commit
# object" before the test reaches its assertion. The fix is repository-local
# on purpose: blanking GIT_CONFIG_GLOBAL would also hide the production Git
# behavior some tests exist to observe. A clone or a second `git init` is a
# new repository and needs its own call; a linked worktree shares its parent's
# configuration and does not (bc#7676).
#
# Usage:
#   source "$repo_root/scripts/tests/lib/git-fixture.sh"
#   git -C "$dir" init -q -b main
#   git_fixture_configure "$dir" [user.name] [user.email]

# Git hooks export GIT_DIR, GIT_INDEX_FILE, and friends into every child; a
# fixture `git init` under a pre-commit hook would otherwise operate on the
# real repository's index ("invalid object ... Error building trees"). Call
# this before creating fixtures when the test can run from a hook.
git_fixture_detach_from_hook_env() {
  local name
  while IFS= read -r name; do
    unset "$name"
  done < <(git rev-parse --local-env-vars)
}

git_fixture_configure() {
  local dir=$1
  local name=${2:-Burin Fixture}
  local email=${3:-fixture@example.invalid}
  git -C "$dir" config user.name "$name"
  git -C "$dir" config user.email "$email"
  git -C "$dir" config commit.gpgsign false
  git -C "$dir" config tag.gpgsign false
  # No git process may outlive the command that started it.
  #
  # A fixture lives under an EXIT trap that removes its directory, so anything
  # still writing inside `.git/objects` at teardown races the `rm -rf`. When it
  # loses, `rm` reports "Directory not empty", the trap's status becomes the
  # script's, and a run whose every assertion passed goes red on cleanup.
  # `gc.autoDetach` is on by default, which is exactly what makes such a writer
  # outlive its parent, and `maintenance.auto` gives `git commit` a second way
  # to start one. Turning all three off costs a fixture nothing: it is thrown
  # away a moment later and never needs to be compact.
  git -C "$dir" config gc.auto 0
  git -C "$dir" config gc.autoDetach false
  git -C "$dir" config maintenance.auto false
}

# Remove a fixture tree from an EXIT trap without letting cleanup decide the
# test's verdict.
#
# The configuration above removes the known background writer. This is the
# backstop for the rest of the class: a runner-side process holding a file open,
# a stale editor, a filesystem that leaves `.nfs*` entries behind. None of them
# say anything about the code under test, so a failure here warns and leaves the
# directory for the runner to reclaim rather than converting a passing run into
# a red one. A real assertion failure has already set the exit status by the
# time a trap runs, and this never clears it.
git_fixture_cleanup() {
  local dir=$1
  [ -n "$dir" ] || return 0
  rm -rf "$dir" 2>/dev/null && return 0
  # One retry after a moment covers a writer that is on its way out.
  sleep 1
  rm -rf "$dir" 2>/dev/null && return 0
  echo "warning: could not remove fixture directory $dir; leaving it for the runner" >&2
  return 0
}
