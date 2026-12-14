#!/usr/bin/env bash
# Stable compiler artifacts belong to one runner service, one build owner, and
# ONE BUILD IDENTITY.
#
# Under `cargo install --git --rev`, Harn's workspace members compile as path
# packages rooted in the git checkout, so their unit fingerprints record the
# path relative to that checkout and never the revision. Two candidates built
# into one directory therefore collide: the second reuses the first's member
# artifacts and the build proves a mixture of revisions. That is silent
# whenever the stale member still compiles, so keying by the thing being built
# is the only barrier between a warm cache and a candidate nobody compiled.
# The temporary fallback in `fetch-harn.sh` has always been revision-keyed;
# this is the persistent path catching up.
#
# The key is a revision for a source build and a version for a published one.
# Registry packages are immutable and already version-keyed by cargo, so that
# leg is sound either way, but it shares this base directory and must not sit
# loose in it once revisions have subdirectories of their own.
harn_persistent_source_target() {
    local key="${1:?build identity is required}"
    case "${key}" in
        '' | . | .. | *[!0-9A-Za-z._-]*)
            echo '::error::HARN_SOURCE_TARGET: invalid build identity' >&2
            return 1
            ;;
    esac
    # shellcheck source=scripts/lib/ci-cargo-target.sh
    source "$(dirname "${BASH_SOURCE[0]}")/ci-cargo-target.sh"
    local base
    base="$(ci_persistent_cargo_target harn-source)" || return 1
    # Hosted runners own no persistent capacity; the caller falls back to a
    # temporary directory, which carries the identity already.
    [ -n "${base}" ] || return 0
    harn_retire_unkeyed_source_target "${base}"
    harn_hold_source_target "${base}/${key}" || return 1
    harn_prune_source_targets "${base}" "${key}"
    printf '%s/%s\n' "${base}" "${key}"
}

# The build identity for a revision is the WHOLE revision. A prefix is a
# display convenience, not an identity: two accepted commits that share twelve
# leading hex digits would resolve to one directory and reintroduce exactly the
# cross-revision reuse this keying exists to stop.
harn_source_target_key_for_revision() {
    local revision="${1:?revision is required}"
    case "${revision}" in
        *[!0-9a-f]* | '')
            echo '::error::HARN_SOURCE_TARGET: revision must be lowercase hexadecimal' >&2
            return 1
            ;;
    esac
    if [ "${#revision}" -lt 7 ]; then
        echo '::error::HARN_SOURCE_TARGET: revision is too short to identify a commit' >&2
        return 1
    fi
    printf '%s\n' "${revision}"
}

# The base used to hold one build tree directly. Those artifacts are the
# poisoned ones, they can never be reused now that builds are separated, and
# they run to several gigabytes per runner. Retire them by the exact names
# cargo writes, so an unrelated file in the base is never touched.
#
# Retirement waits for the tree to go QUIET. A build that started before this
# change landed is compiling into the unkeyed layout right now and holds no
# lease, because leases did not exist when it began; deleting its artifacts
# mid-run is the one deletion the lease contract cannot prevent. A live cargo
# writes into its target continuously, so recent modification anywhere under
# the tree is the evidence that it is still in use. The window is one
# changeover wide and closes on its own.
HARN_SOURCE_TARGET_RETIRE_IDLE_MINUTES="${BURIN_HARN_SOURCE_TARGET_RETIRE_IDLE_MINUTES:-30}"

harn_retire_unkeyed_source_target() {
    local base="${1:?}"
    local minutes="${HARN_SOURCE_TARGET_RETIRE_IDLE_MINUTES}"
    case "${minutes}" in
        '' | *[!0-9]*) minutes=30 ;;
    esac
    local entry recent
    for entry in release debug .rustc_info.json CACHEDIR.TAG; do
        [ -e "${base}/${entry}" ] || continue
        # -mmin is understood by both BSD and GNU find, and the recursive read
        # is the point: a directory's own mtime does not move when cargo
        # rewrites a file inside it.
        recent="$(find "${base}/${entry}" -mmin "-${minutes}" -print -quit 2>/dev/null)"
        if [ -n "${recent}" ]; then
            printf '%s\n' "HARN_SOURCE_TARGET: ${base}/${entry} was written in the last ${minutes} minute(s), so a build may still own it; leaving it for a later run" >&2
            continue
        fi
        rm -rf "${base:?}/${entry}"
    done
}

# A build owns the directory it compiles into for as long as it runs, so
# recency may only ever order directories that NOTHING HOLDS. Pruning by mtime
# alone deletes the target a concurrent invocation is compiling into right now:
# that directory is old precisely because its build started first. The selecting
# process writes a lease naming its host and process id, and the lease is spent
# only once that process is gone. A lease this host cannot probe, one written
# elsewhere, counts as held: idleness has to be proven, never assumed.
HARN_SOURCE_TARGET_LEASE_PREFIX='.harn-source-build.lease.'
HARN_SOURCE_TARGET_LEASES=()

# ONE LEASE PER HOLDER, never one per target. A single lease file per directory
# is not a lease at all once two builds want the same identity: the second
# selector overwrites the first's record, and the second's release then frees
# a directory the first is still compiling into. Each holder therefore writes
# its own file, named for the host and process that owns it, and releases only
# that file.
#
# The lease is ONE FILE IN THE TARGET ITSELF, never a file inside a lease
# directory. A directory has to be created before it can be filled, and that
# empty directory is a readable state that means "nothing holds this": a
# pruner passing between the two steps sees an unheld target and deletes the
# tree out from under a build that is in the act of claiming it. Creating the
# file is one atomic step with no such intermediate, so the target is held the
# instant it is observable at all.
harn_source_target_lease_id() {
    local host
    host="$(uname -n)"
    # The name is parsed back on the other side, so keep it to one shape.
    printf '%s.%s\n' "${host//[!0-9A-Za-z._-]/_}" "$$"
}

harn_hold_source_target() {
    local dir="${1:?}"
    local lease
    lease="${dir}/${HARN_SOURCE_TARGET_LEASE_PREFIX}$(harn_source_target_lease_id)"
    mkdir -p "${dir}" || return 1
    if ! : > "${lease}" 2>/dev/null; then
        # The only way the write fails on a directory just created is that a
        # concurrent pruner renamed it away in between. That tree is now
        # unreachable and nothing claimed it, so it is the pruner's to delete.
        # Take the path again and claim it before anything else can.
        mkdir -p "${dir}" || return 1
        : > "${lease}" || return 1
    fi
    HARN_SOURCE_TARGET_LEASES+=("${dir}")
}

# Held means at least one lease in the directory is unspent. A lease written on
# another host cannot be probed from here, so it counts as held: idleness has
# to be proven, never assumed.
harn_source_target_is_held() {
    local dir="${1:?}"
    [ -d "${dir}" ] || return 1
    local entry name host pid
    for entry in "${dir}/${HARN_SOURCE_TARGET_LEASE_PREFIX}"*; do
        [ -e "${entry}" ] || continue
        name="$(basename "${entry}")"
        name="${name#"${HARN_SOURCE_TARGET_LEASE_PREFIX}"}"
        host="${name%.*}"
        pid="${name##*.}"
        [ "${host}" = "$(uname -n)" ] || return 0
        case "${pid}" in
            '' | *[!0-9]*) return 0 ;;
        esac
        # ps answers for any owner. `kill -0` reports another user's live
        # process as absent, which would read here as idle.
        ps -p "${pid}" > /dev/null 2>&1 && return 0
    done
    return 1
}

# Release only this process's own lease. Another holder's lease is theirs to
# give back, and one left behind by a crash is released by its holder's death,
# which `harn_source_target_is_held` observes.
harn_release_source_target() {
    local dir="${1:?}"
    rm -f "${dir}/${HARN_SOURCE_TARGET_LEASE_PREFIX}$(harn_source_target_lease_id)"
}

harn_release_source_targets() {
    local dir
    for dir in "${HARN_SOURCE_TARGET_LEASES[@]+"${HARN_SOURCE_TARGET_LEASES[@]}"}"; do
        harn_release_source_target "${dir}"
    done
    HARN_SOURCE_TARGET_LEASES=()
}

# Keep the few most recently used UNHELD identities and drop the rest, so
# keying cannot grow without bound on a runner that proves a candidate a day.
harn_prune_source_targets() {
    local base="${1:?}" keep_key="${2:?}"
    local retain="${BURIN_HARN_SOURCE_TARGET_RETAIN:-3}"
    case "${retain}" in
        '' | *[!0-9]*) retain=3 ;;
    esac
    [ -d "${base}" ] || return 0
    local entry name
    local -a candidates=()
    for entry in "${base}"/*; do
        [ -d "${entry}" ] || continue
        name="$(basename "${entry}")"
        # Only ever consider directories this helper could have created.
        case "${name}" in
            '' | . | .. | *[!0-9A-Za-z._-]*) continue ;;
        esac
        [ "${name}" = "${keep_key}" ] && continue
        harn_source_target_is_held "${entry}" && continue
        candidates+=("${entry}")
    done
    [ "${#candidates[@]}" -gt "${retain}" ] || return 0
    local -a stale=()
    # Most recently used first, so the tail of the list is what falls off.
    while IFS= read -r entry; do
        [ -n "${entry}" ] && stale+=("${entry}")
    done < <(ls -1dt "${candidates[@]}" 2>/dev/null | tail -n +"$((retain + 1))")
    # STAGE, RECHECK, THEN DELETE. The scan above and the removal below are
    # separate moments, and a build can take its lease in between: the check
    # said unheld, the removal then deletes a live Cargo target. Renaming is
    # atomic and moves the inode, so a lease taken before the rename travels
    # with it and is visible afterwards, while a hold that arrives after the
    # rename recreates the original path and leases that instead. Either way
    # the tree deleted below is one nothing had claimed at the moment it
    # stopped being reachable.
    #
    # The recheck reads the lease directory directly rather than calling the
    # predicate above. The window being closed is exactly the one between that
    # predicate and this line, so re-asking the same question through the same
    # door would prove nothing.
    local staged lease
    for entry in "${stale[@]}"; do
        staged="${entry}.pruning.$$"
        mv "${entry}" "${staged}" 2>/dev/null || continue
        local claimed=0
        for lease in "${staged}/${HARN_SOURCE_TARGET_LEASE_PREFIX}"*; do
            [ -e "${lease}" ] || continue
            claimed=1
            break
        done
        if [ "${claimed}" -eq 1 ]; then
            # Somebody claimed it in the window. Put it back; if a concurrent
            # hold already recreated the path, leave the staged copy rather
            # than merging two trees, and say so instead of deleting it.
            if ! mv "${staged}" "${entry}" 2>/dev/null; then
                printf '%s\n' "HARN_SOURCE_TARGET: ${staged} was claimed during pruning and its path was retaken; left in place" >&2
            fi
            continue
        fi
        rm -rf "${staged:?}"
    done
}

harn_source_build_limits() {
    if [ "${RUNNER_ENVIRONMENT:-}" = self-hosted ]; then
        local scripts_dir
        scripts_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
        # shellcheck source=scripts/ci-resource-limits.sh
        source "${scripts_dir}/ci-resource-limits.sh"
    fi
}
