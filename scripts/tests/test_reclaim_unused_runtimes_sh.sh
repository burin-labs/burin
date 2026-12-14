#!/usr/bin/env bash
set -euo pipefail

repo_root="$(cd "$(dirname "$0")/../.." && pwd)"
script="$repo_root/scripts/ci/reclaim-unused-runtimes.sh"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

failures=0
fail() {
    printf 'FAIL: %s\n' "$1" >&2
    failures=$((failures + 1))
}

export RECLAIM_STATE_DIR="$tmp/state"
export RECLAIM_MEASURE_PATH="$tmp"
# A deliberately slow remover, so a join that did not wait would return while
# the trees still exist and the assertion below would catch it.
# shellcheck disable=SC2016 # $1 belongs to the generated script, not this one.
printf '#!/usr/bin/env bash\nsleep 1\nrm -rf "$1"\n' > "$tmp/slow-rm"
chmod +x "$tmp/slow-rm"
export RECLAIM_REMOVE="$tmp/slow-rm"
mkdir -p "$tmp/runtime-a/lib" "$tmp/runtime-b"
echo payload > "$tmp/runtime-a/lib/file"
export RECLAIM_TREES="$tmp/runtime-a $tmp/runtime-b $tmp/absent"

# Joining with nothing started is a smaller disk, not a failed job, and it
# claims no headroom: it says nothing ran and reports zero.
output="$("$script" join 2>&1)" || fail 'join with no start failed the job'
grep -Fq 'No background reclaim was started' <<<"$output" || fail 'join with no start did not say why'
grep -Fq 'reclaimed 0 KiB (no background reclaim ran)' <<<"$output" \
    || fail 'join with no start did not report zero'

# A state directory that cannot be created: start warns and returns, and join
# degrades the same way instead of reddening the job.
printf 'not a directory\n' > "$tmp/state-file"
output="$(RECLAIM_STATE_DIR="$tmp/state-file" "$script" start 2>&1)" \
    || fail 'start with an unusable state directory failed the job'
grep -Fq 'Could not set up the background reclaim' <<<"$output" \
    || fail "start with an unusable state directory did not say so: $output"
grep -Fq 'reclaim started in the background' <<<"$output" \
    && fail 'start claimed a background reclaim it never launched'
output="$(RECLAIM_STATE_DIR="$tmp/state-file" "$script" join 2>&1)" \
    || fail 'join after a failed start failed the job'

# Start returns before the removal is guaranteed done; join is what waits.
output="$("$script" start)"
grep -Eq '^reclaim started in the background \(pid [0-9]+\)$' <<<"$output" \
    || fail "start did not report a background pid: $output"

output="$("$script" join)"
[[ ! -e "$tmp/runtime-a" && ! -e "$tmp/runtime-b" ]] || fail 'join returned before the trees were removed'
grep -Fq "removed $tmp/runtime-a" <<<"$output" || fail 'join did not print what was removed'
grep -Fq "$tmp/absent" <<<"$output" && fail 'an absent tree was reported as removed'
grep -Eq '^reclaimed -?[0-9]+ KiB \(free [0-9]+ -> [0-9]+ KiB\)$' <<<"$output" \
    || fail "join did not print a measured figure: $output"

# A removal that fails is a smaller disk, not a failed job.
rm -rf "$RECLAIM_STATE_DIR"
mkdir -p "$tmp/stubborn"
RECLAIM_TREES="$tmp/stubborn" RECLAIM_REMOVE="false" "$script" start >/dev/null
output="$(RECLAIM_TREES="$tmp/stubborn" "$script" join)" || fail 'a failed removal failed the join'
grep -Fq "could not reclaim $tmp/stubborn; continuing" <<<"$output" \
    || fail 'a failed removal was not named'

# Exercise profile selection through actual start/join removals. The remover
# refuses every path outside the fixture image, including on a broken plan.
cat > "$tmp/profile-rm" <<'SH'
#!/usr/bin/env bash
case "$1" in
    "${RECLAIM_IMAGE_ROOT:?}/"*) rm -rf -- "$1" ;;
    *) exit 73 ;;
esac
SH
chmod +x "$tmp/profile-rm"
for profile in repin review; do
    mkdir -p "$tmp/image-$profile"
    image="$(cd "$tmp/image-$profile" && pwd -P)"
    for tree in usr/share/dotnet usr/local/lib/android opt/ghc usr/share/swift usr/local/share/powershell; do
        mkdir -p "$image/$tree"
        printf 'SDK fixture\n' > "$image/$tree/keep"
    done
    for operation in start join; do
        RECLAIM_TREES='' RECLAIM_PROFILE="$profile" RECLAIM_IMAGE_ROOT="$image" \
            RECLAIM_STATE_DIR="$tmp/state-$profile" RECLAIM_REMOVE="$tmp/profile-rm" \
            "$script" "$operation" > "$tmp/$profile-$operation.log" \
            || fail "$profile $operation failed"
    done
    for tree in usr/share/dotnet usr/local/lib/android opt/ghc; do
        [[ ! -e "$image/$tree" ]] || fail "$profile retained unused $tree"
    done
    for tree in usr/share/swift usr/local/share/powershell; do
        if [[ "$profile" == repin ]]; then
            [[ -f "$image/$tree/keep" ]] || fail "repin removed required $tree"
        else
            [[ ! -e "$image/$tree" ]] || fail "review retained unused $tree"
        fi
    done
done
if RECLAIM_PROFILE=unknown RECLAIM_REMOVE="$tmp/profile-rm" "$script" start > "$tmp/unknown.log" 2>&1; then
    fail 'an unknown profile started removal'
fi
mkdir -p "$tmp/retained-image/usr/share/swift"
printf 'retain\n' > "$tmp/retained-image/usr/share/swift/keep"
ln -s "$tmp/retained-image" "$tmp/image-link"
if RECLAIM_PROFILE=repin RECLAIM_IMAGE_ROOT="$tmp/image-link" RECLAIM_REMOVE="$tmp/profile-rm" \
    "$script" start > "$tmp/linked-image.log" 2>&1; then
    fail 'a symlinked image root started removal'
fi
[[ -f "$tmp/retained-image/usr/share/swift/keep" ]] || fail 'invalid image admission changed its destination'

if [[ "$failures" -ne 0 ]]; then
    echo "$failures failure(s)" >&2
    exit 1
fi
echo "reclaim-unused-runtimes: ok"
