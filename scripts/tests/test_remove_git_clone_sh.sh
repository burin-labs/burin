#!/usr/bin/env bash
# Contract for scripts/fleet/remove-git-clone.sh: a clone another repository
# borrows objects from through alternates is never removed, and one nothing
# borrows from is.
set -euo pipefail

repo_root="$(cd "$(dirname "$0")/../.." && pwd)"
remove="$repo_root/scripts/fleet/remove-git-clone.sh"
tmp="$(cd "$(mktemp -d)" && pwd -P)"
trap 'rm -rf "$tmp"' EXIT
fail() { echo "test-remove-git-clone: $*" >&2; exit 1; }
g() { git -c user.name=t -c user.email=t@example.invalid -c commit.gpgsign=false "$@"; }

g init -q "$tmp/origin"
g -C "$tmp/origin" commit -q --allow-empty -m one
g clone -q "$tmp/origin" "$tmp/lane/source"
g clone -q --reference "$tmp/lane/source" "$tmp/origin" "$tmp/borrower"
[[ -s "$tmp/borrower/.git/objects/info/alternates" ]] || fail "fixture clone did not record an alternate"

run() { set +e; out="$("$remove" --scan-root "$tmp" "$@" 2>&1)"; status=$?; set -e; }

# The directory holding the borrowed store is refused, and the borrower named.
run "$tmp/lane"
[[ "$status" -eq 3 ]] || fail "a borrowed store was not refused (exit $status): $out"
grep -q "DEPENDENT $tmp/borrower/.git borrows" <<<"$out" || fail "the borrower was not named: $out"
[[ -d "$tmp/lane/source/.git" ]] || fail "a refused path was removed"

# A relative alternates entry resolves from the objects directory.
g clone -q "$tmp/origin" "$tmp/rel-source"
g clone -q "$tmp/origin" "$tmp/rel-borrower"
echo "../../../rel-source/.git/objects" >"$tmp/rel-borrower/.git/objects/info/alternates"
run --dry-run "$tmp/rel-source"
[[ "$status" -eq 3 ]] || fail "a relative alternates entry was not resolved (exit $status): $out"

# A borrower inside the removed path goes with it and does not block.
g clone -q --reference "$tmp/lane/source" "$tmp/origin" "$tmp/lane/inner"
g -C "$tmp/borrower" repack -q -a -d
rm "$tmp/borrower/.git/objects/info/alternates"
run --dry-run "$tmp/lane"
[[ "$status" -eq 0 ]] || fail "a borrower inside the path blocked its removal (exit $status): $out"
grep -q "REMOVE_CLONE_CLEAR .*scanned_alternates=" <<<"$out" || fail "dry run gave no verdict: $out"
[[ -d "$tmp/lane" ]] || fail "--dry-run removed the path"

# Once nothing outside borrows from it, the path is removed.
run "$tmp/lane"
[[ "$status" -eq 0 && ! -e "$tmp/lane" ]] || fail "a path nothing borrows from was not removed (exit $status): $out"
grep -q "REMOVE_CLONE_REMOVED" <<<"$out" || fail "removal gave no verdict: $out"
g -C "$tmp/borrower" log -1 --oneline >/dev/null || fail "the standalone borrower broke"

# An incomplete scan never reads as clear: the reviewer's probe on bc#9709.
g clone -q "$tmp/origin" "$tmp/lone"
run --dry-run --scan-root "$tmp/definitely-missing-root" "$tmp/lone"
[[ "$status" -eq 4 ]] || fail "a missing scan root read as a scan (exit $status): $out"
grep -q "REMOVE_CLONE_UNMEASURED .*reason=scan_root_missing" <<<"$out" || fail "no unmeasured verdict: $out"
[[ -d "$tmp/lone/.git" ]] || fail "an unmeasured run removed the path"

# A directory the scan cannot read could hide a borrower, so it refuses too.
# Root reads through the permission bits, so this needs an unprivileged user.
if [[ "$(id -u)" -ne 0 ]]; then
  mkdir -p "$tmp/sealed/inside"
  chmod 000 "$tmp/sealed"
  run --dry-run "$tmp/lone"
  chmod 755 "$tmp/sealed"
  [[ "$status" -eq 4 ]] || fail "an unreadable directory read as a complete scan (exit $status): $out"
  grep -q "reason=scan_incomplete:1" <<<"$out" || fail "the unreadable directory was not counted: $out"
  grep -q "UNREAD .*sealed" <<<"$out" || fail "the unreadable directory was not named: $out"
  # The operator can accept the named gap; the verdict then records it.
  chmod 000 "$tmp/sealed"
  run --dry-run --allow-unreadable "$tmp/lone"
  chmod 755 "$tmp/sealed"
  [[ "$status" -eq 0 ]] || fail "an accepted unreadable directory still refused (exit $status): $out"
  grep -q "REMOVE_CLONE_CLEAR .*unread=1" <<<"$out" || fail "the accepted gap is not on the verdict: $out"
  rm -rf "$tmp/sealed"
fi

# The control: with every directory readable, the same path is clear.
run --dry-run "$tmp/lone"
[[ "$status" -eq 0 ]] || fail "a complete scan was refused (exit $status): $out"

# bc#9709 review: the scan reads every directory whoever owns it. Pruning by
# owner skipped real directories (3,672 foreign-owned ones under one fleet
# home) where another user's clone could borrow this store.
grep -q -- '! -user' "$remove" && fail "the scan still skips directories by owner"

# bc#9709 review: a borrower under node_modules is found like any other.
g clone -q "$tmp/origin" "$tmp/store"
mkdir -p "$tmp/app/node_modules/dep"
g clone -q --reference "$tmp/store" "$tmp/origin" "$tmp/app/node_modules/dep/repo"
run --dry-run "$tmp/store"
[[ "$status" -eq 3 ]] || fail "a borrower under node_modules was missed (exit $status): $out"
grep -q "DEPENDENT $tmp/app/node_modules/dep/repo/.git" <<<"$out" || fail "the node_modules borrower was not named: $out"

echo "test-remove-git-clone: OK"
