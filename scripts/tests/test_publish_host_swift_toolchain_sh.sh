#!/usr/bin/env bash
# Real-filesystem tests for scripts/ci/publish-host-swift-toolchain.sh.
#
# Toolchains are fakes whose usr/bin/swift prints a version line, so the
# publisher's own verification decides every case.
set -euo pipefail

repo_root="$(cd "$(dirname "$0")/../.." && pwd)"
publisher="$repo_root/scripts/ci/publish-host-swift-toolchain.sh"
tmp_dir="$(mktemp -d)"
trap 'rm -rf "$tmp_dir"' EXIT
failures=0

fail() {
  echo "FAIL: $1" >&2
  failures=$((failures + 1))
}

# make_toolchain <root> <version-line> [marker]
make_toolchain() {
  mkdir -p "$1/usr/bin"
  printf '#!/usr/bin/env bash\nprintf "%%s\\n" "%s"\n' "$2" > "$1/usr/bin/swift"
  chmod +x "$1/usr/bin/swift"
  printf '%s\n' "${3:-source}" > "$1/marker"
}

is_valid_root() {
  [ -x "$1/usr/bin/swift" ] && "$1/usr/bin/swift" --version | grep -q 'Swift version 6\.3'
}

staging_left() {
  find "$(dirname "$1")" -mindepth 1 -maxdepth 1 -name "$(basename "$1").staging.*" | wc -l | tr -d ' '
}

good_source="$tmp_dir/source"
make_toolchain "$good_source" "Swift version 6.3 (swift-6.3-RELEASE)" source

# 1. One publisher, absent destination: the verified copy becomes the root.
root="$tmp_dir/single/swift-6.3"
"$publisher" "$good_source" "$root" > "$tmp_dir/single.log" 2>&1 || fail "single publish exited non-zero"
is_valid_root "$root" || fail "single publish left no verified root"
[ "$(cat "$root/marker" 2>/dev/null)" = source ] || fail "single publish root is not the source copy"
[ "$(staging_left "$root")" = 0 ] || fail "single publish left a staging directory"

# 2. Two publishers, absent destination, both verified: one wins, the other
# accepts the winner, and neither leaves staging behind. Repeat to catch races.
for attempt in 1 2 3 4 5; do
  root="$tmp_dir/race-$attempt/swift-6.3"
  src_a="$tmp_dir/race-$attempt/a"; src_b="$tmp_dir/race-$attempt/b"
  make_toolchain "$src_a" "Swift version 6.3 (a)" a
  make_toolchain "$src_b" "Swift version 6.3 (b)" b
  "$publisher" "$src_a" "$root" > "$tmp_dir/race-$attempt-a.log" 2>&1 & pid_a=$!
  "$publisher" "$src_b" "$root" > "$tmp_dir/race-$attempt-b.log" 2>&1 & pid_b=$!
  status_a=0; status_b=0
  wait "$pid_a" || status_a=$?
  wait "$pid_b" || status_b=$?
  [ "$status_a" = 0 ] && [ "$status_b" = 0 ] \
    || fail "concurrent publishers attempt $attempt exited $status_a/$status_b"
  is_valid_root "$root" || fail "concurrent publishers attempt $attempt left no verified root"
  marker="$(cat "$root/marker" 2>/dev/null || true)"
  [ "$marker" = a ] || [ "$marker" = b ] || fail "concurrent root attempt $attempt is a mixture: '$marker'"
  [ ! -e "$root/a" ] && [ ! -e "$root/b" ] || fail "a loser moved its copy inside the winner (attempt $attempt)"
  [ "$(staging_left "$root")" = 0 ] || fail "concurrent publishers attempt $attempt left staging"
done

# 3. Existing valid destination: reused, never overwritten.
root="$tmp_dir/reuse/swift-6.3"
make_toolchain "$root" "Swift version 6.3 (published)" published
before="$(ls -i "$root/usr/bin/swift" | awk '{print $1}')"
"$publisher" "$good_source" "$root" > "$tmp_dir/reuse.log" 2>&1 || fail "valid-root reuse exited non-zero"
[ "$(cat "$root/marker")" = published ] || fail "valid root was overwritten"
[ "$(ls -i "$root/usr/bin/swift" | awk '{print $1}')" = "$before" ] || fail "valid root executable was replaced"
[ "$(staging_left "$root")" = 0 ] || fail "valid-root reuse left staging"

# 4. Existing invalid destinations (wrong version, missing executable): one
# verified tree replaces each.
for kind in wrong-version empty; do
  root="$tmp_dir/repair-$kind/swift-6.3"
  if [ "$kind" = wrong-version ]; then
    make_toolchain "$root" "Swift version 5.10" stale
  else
    mkdir -p "$root/usr"
  fi
  "$publisher" "$good_source" "$root" > "$tmp_dir/repair-$kind.log" 2>&1 || fail "$kind repair exited non-zero"
  is_valid_root "$root" || fail "$kind root was not repaired"
  [ "$(cat "$root/marker" 2>/dev/null)" = source ] || fail "$kind repair did not publish the source copy"
  [ "$(staging_left "$root")" = 0 ] || fail "$kind repair left staging or a quarantined root"
done

# 5. Stale staging is removed while a live root, its lock and a live job's
# fresh staging stay untouched.
root="$tmp_dir/stale/swift-6.3"
make_toolchain "$root" "Swift version 6.3 (live)" live
mkdir -p "$root.staging.oldjob"
touch -t 202001010000 "$root.staging.oldjob"
: > "$root.lock"
"$publisher" "$good_source" "$root" > "$tmp_dir/stale-live.log" 2>&1 || fail "stale case with live root exited non-zero"
[ "$(cat "$root/marker")" = live ] || fail "stale cleanup touched the live root"
[ -e "$root.lock" ] || fail "stale cleanup removed the live root's lock"
root2="$tmp_dir/stale2/swift-6.3"
mkdir -p "$(dirname "$root2")"
stale2="$root2.staging.oldjob"; fresh2="$root2.staging.livejob"
mkdir -p "$stale2" "$fresh2"
touch -t 202001010000 "$stale2"
"$publisher" "$good_source" "$root2" > "$tmp_dir/stale-publish.log" 2>&1 || fail "stale cleanup publish exited non-zero"
[ ! -e "$stale2" ] || fail "stale staging was not removed"
[ -d "$fresh2" ] || fail "fresh staging from a live job was removed"
is_valid_root "$root2" || fail "publish after stale cleanup left no verified root"

# 6. Negative controls: an unverified source never publishes, and a relative
# host root is refused.
root="$tmp_dir/bad-source/swift-6.3"
bad_source="$tmp_dir/bad-source-tree"
make_toolchain "$bad_source" "Swift version 5.10" bad
if "$publisher" "$bad_source" "$root" > "$tmp_dir/bad-source.log" 2>&1; then
  fail "an unverified source was accepted"
fi
[ ! -e "$root" ] || fail "an unverified source created a root"
if "$publisher" "$good_source" "relative/root" > /dev/null 2>&1; then
  fail "a relative host root was accepted"
fi

if [ "$failures" -gt 0 ]; then
  echo "publish-host-swift-toolchain: $failures assertion(s) failed" >&2
  exit 1
fi
echo "publish-host-swift-toolchain: single, concurrent, reuse, repair, stale-staging and refusal cases passed"
