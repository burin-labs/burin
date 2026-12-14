#!/bin/sh
# Reject commits whose AUTHOR EMAIL cannot map to a real account.
#
# WHY THIS GUARD EXISTS
# On 2026-07-18 a stray `git config` run inside the checkout wrote
# `user.name=t` / `user.email=a@b.c` into `.git/config`. Worktrees SHARE the
# main `.git/config`, so every lane silently produced commits authored by a
# user that does not exist. The commits were correctly SIGNED — local
# `%G?` returned `G` — but GitHub reported `verified=false reason=no_user`,
# because it cannot map a signature to an account that owns no such address.
# `required_signatures` then blocked the merge. Eight of twelve open PRs were
# deadlocked, discoverable only through GitHub's API, and every lane that hit
# it misdiagnosed it as "needs review" or "unsigned".
#
# The origin is UNIDENTIFIED. No first-party source in burin-code or harn
# contains `a@b.c`; the repo's own test fixtures use `t@t` and
# `eval@example.invalid`, so they are an instance of the pattern, not the
# proven source. Eval trials execute agent-authored shell commands, and any
# agent running `git config` with cwd inside the checkout poisons shared state.
# We cannot enumerate what an agent might type.
#
# So this guard does NOT try to prevent the write. It makes the damage LOUD AND
# LOCAL: an error at the moment of the bad commit, on the machine that made it,
# instead of a silent fleet-wide deadlock found days later through the API.
#
# The invariant is attributability, not a hardcoded identity: the author email
# must be structurally capable of belonging to a real account. That catches the
# placeholder shapes test fixtures and scratch commands leak (`a@b.c`, `t@t`,
# `eval@example.invalid`) without knowing who the committer is supposed to be,
# so it works for any contributor.
#
# Usage:
#   check-commit-identity.sh                 # check the identity a commit WOULD use
#   check-commit-identity.sh <email> [label] # check one explicit address

set -u

email="${1:-}"
label="${2:-}"

# `$#` (not emptiness) selects the mode: an explicitly-passed empty address is a
# caller bug that must fail, not a silent fallback to the ambient identity.
if [ "$#" -eq 0 ]; then
  # `git var GIT_AUTHOR_IDENT` resolves the identity a commit made right now
  # would carry, applying the same precedence git itself would (env, then
  # local, then global). Checking config keys directly would miss
  # GIT_AUTHOR_EMAIL and misreport which value actually wins.
  ident="$(git var GIT_AUTHOR_IDENT 2>/dev/null || true)"
  email="$(printf '%s' "$ident" | sed -n 's/.*<\(.*\)>.*/\1/p')"
  label="the identity this commit would use"
fi

[ -n "$label" ] || label="$email"

fail() {
  echo "✖ Commit identity is not attributable: $1" >&2
  echo "    author email: ${email:-<empty>}   ($label)" >&2
  echo "" >&2
  echo "  GitHub cannot map a signature to an account that owns no such address," >&2
  echo "  so it reports 'verified=false reason=no_user' and required_signatures" >&2
  echo "  BLOCKS THE MERGE — even though \`git log --format=%G?\` says G locally." >&2
  echo "" >&2
  loc="$(git config --local --get user.email 2>/dev/null || true)"
  glob="$(git config --global --get user.email 2>/dev/null || true)"
  if [ -n "$loc" ]; then
    echo "  This repo has a LOCAL override: user.email=$loc" >&2
    echo "  (global is: ${glob:-<unset>})" >&2
    echo "" >&2
    echo "  A local override in a shared checkout is the usual cause — every" >&2
    echo "  linked worktree inherits it. Repair, IN THIS ORDER:" >&2
    echo "" >&2
    echo "    git config --local --unset user.email" >&2
    echo "    git config --local --unset user.name" >&2
    echo "    git commit --amend --reset-author -S --no-edit" >&2
    echo "" >&2
    echo "  ORDER MATTERS: --reset-author stamps whatever the config says NOW," >&2
    echo "  so running it before the unset re-applies the bad identity." >&2
  else
    echo "  Set a real identity, then re-author the commit:" >&2
    echo "" >&2
    echo "    git config --global user.email you@example-domain.com" >&2
    echo "    git commit --amend --reset-author -S --no-edit" >&2
  fi
  echo "" >&2
  echo "  Intentional override: git commit --no-verify / git push --no-verify" >&2
  exit 1
}

case "$email" in
  "") fail "no author email is configured" ;;
  *@*) ;;
  *) fail "not an email address (no '@')" ;;
esac

domain="${email##*@}"
case "$domain" in
  # A domain with no dot cannot be a public MX (`t@t`, `root@localhost`).
  *.*) ;;
  *) fail "email domain '$domain' has no dot, so it cannot be a real domain" ;;
esac

tld="${domain##*.}"
# A one-character TLD does not exist (`a@b.c` — the exact poison that caused
# the 2026-07-18 fleet deadlock).
if [ "${#tld}" -lt 2 ]; then
  fail "top-level domain '.$tld' is too short to be real"
fi

# RFC 2606 / RFC 6761 reserved names exist precisely so they never resolve.
# These are what test fixtures and scratch scripts reach for.
case "$domain" in
  example | example.com | example.org | example.net | *.example \
  | invalid | *.invalid | localhost | *.localhost | test | *.test | local | *.local)
    fail "'$domain' is a reserved documentation/test domain and owns no accounts"
    ;;
esac

exit 0
