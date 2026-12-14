#!/bin/bash
# Exact cross-worktree cache for relocatable Harn precompile artifacts.

BURIN_PRECOMPILE_CACHE_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/lib/harn-bytecode-artifact-contract.sh
. "${BURIN_PRECOMPILE_CACHE_LIB_DIR}/harn-bytecode-artifact-contract.sh"

harn_precompile_cache_enabled() {
    case "${BURIN_HARN_PRECOMPILE_CACHE:-1}" in
        0|false|FALSE|no|NO|off|OFF) return 1 ;;
    esac
    return 0
}

harn_precompile_cache_root() {
    if [ -n "${BURIN_HARN_PRECOMPILE_CACHE_DIR:-}" ]; then
        printf '%s\n' "${BURIN_HARN_PRECOMPILE_CACHE_DIR}"
    elif [ -n "${XDG_CACHE_HOME:-}" ]; then
        printf '%s\n' "${XDG_CACHE_HOME}/burin/harn-precompile"
    elif [ -n "${HOME:-}" ]; then
        printf '%s\n' "${HOME}/.cache/burin/harn-precompile"
    else
        printf '%s\n' "${TMPDIR:-/tmp}/burin-harn-precompile-cache"
    fi
}

# Create the configured root before resolving its physical identity. Cache
# entries and lease domains must agree across lexical aliases (including
# symlinks) to the same directory, or two worktrees can both believe they own
# one publication path.
harn_precompile_cache_canonical_root() {
    local requested canonical
    requested="$(harn_precompile_cache_root)" || return 1
    mkdir -p "${requested}" 2>/dev/null || return 1
    canonical="$(cd "${requested}" 2>/dev/null && pwd -P)" || return 1
    case "${canonical}" in
        /|"${HOME:-__burin_no_home__}") return 1 ;;
    esac
    printf '%s\n' "${canonical}"
}

harn_precompile_cache_entry() {
    local runtime_digest="$1" context_digest="$2" source_digest="$3"
    local cache_root
    cache_root="$(harn_precompile_cache_canonical_root)" || return 1
    printf '%s/v2/%s/%s/%s\n' \
        "${cache_root}" "${runtime_digest}" "${context_digest}" "${source_digest}"
}

harn_precompile_cache_entry_is_owned() {
    local cache_entry="$1" cache_root relative runtime context source extra path
    cache_root="$(harn_precompile_cache_canonical_root)" || return 1
    case "${cache_entry}" in
        "${cache_root}/v2/"*) relative="${cache_entry#"${cache_root}/v2/"}" ;;
        *) return 1 ;;
    esac
    IFS=/ read -r runtime context source extra <<< "${relative}"
    [ -z "${extra}" ] || return 1
    for path in "${runtime}" "${context}" "${source}"; do
        printf '%s\n' "${path}" | grep -Eq '^[0-9a-f]{64}$' || return 1
    done
    for path in \
        "${cache_root}/v2" \
        "${cache_root}/v2/${runtime}" \
        "${cache_root}/v2/${runtime}/${context}" \
        "${cache_entry}"; do
        [ ! -L "${path}" ] || return 1
    done
}

# Cross-worktree reuse is an artifact-wire capability, not a SemVer guess.
# Harn v0.10.110 is the first intended release to advertise this contract;
# backports, prereleases, and future format revisions remain exact.
# Clone/reflink immutable artifacts where the host supports it. Every checkout
# still owns distinct inodes; later cleanup or replacement cannot mutate the
# cache or a sibling worktree.
harn_precompile_cache_restore() {
    local cache_entry="$1" staging_dir="$2" stamp_value="$3" identity digest count
    local receipt="${cache_entry}/receipt" artifacts="${cache_entry}/artifacts"
    harn_precompile_cache_entry_is_owned "${cache_entry}" || return 1
    [ -f "${receipt}" ] && [ ! -L "${receipt}" ] || return 1
    harn_bytecode_artifact_tree_valid "${artifacts}" || return 1
    [ -n "$(find "${artifacts}" -type f -print -quit)" ] || return 1
    [[ "$(sed -n '1p' "${receipt}")" == "schema=${BURIN_HARN_BYTECODE_CACHE_SCHEMA}" ]] || return 1
    [[ "$(sed -n '2p' "${receipt}")" == "artifact_contract=${BURIN_HARN_BYTECODE_RELOCATABLE_CONTRACT}" ]] || return 1
    [[ "$(sed -n '3p' "${receipt}")" == "stamp=${stamp_value}" ]] || return 1
    identity="$(harn_bytecode_artifact_tree_identity "${artifacts}")" || return 1
    digest="${identity%% *}"
    count="${identity##* }"
    [[ "$(sed -n '4p' "${receipt}")" == "payload_sha256=${digest}" ]] || return 1
    [[ "$(sed -n '5p' "${receipt}")" == "payload_file_count=${count}" ]] || return 1
    [[ "$(wc -l < "${receipt}" | tr -d '[:space:]')" == 5 ]] || return 1
    harn_bytecode_copy_tree "${artifacts}" "${staging_dir}" || return 1
    touch "${receipt}" 2>/dev/null || true
}

# Acquire one exact cache-key domain through Harn's existing transactional host
# lease owner. It records process-start identity, waits event-first, and
# recovers confirmed dead owners without the remove/recreate races of a second
# PID-directory lock protocol. The acquired ID/domain are returned in globals
# for the matching release call.
harn_precompile_cache_acquire_lease() {
    local harn_bin="$1" cache_entry="$2"
    local wait_ms="${BURIN_HARN_PRECOMPILE_CACHE_WAIT_MS:-120000}"
    local domain_digest receipt
    case "${wait_ms}" in
        ""|*[!0-9]*) wait_ms=120000 ;;
    esac
    harn_precompile_cache_entry_is_owned "${cache_entry}" || return 1
    domain_digest="$(harn_bytecode_digest_values "${cache_entry}")" \
        || return 1
    BURIN_PRECOMPILE_CACHE_LEASE_DOMAIN="burin-precompile-${domain_digest}"
    receipt="$("${harn_bin}" host lease acquire \
        --resource-class whole-machine \
        --domain "${BURIN_PRECOMPILE_CACHE_LEASE_DOMAIN}" \
        --owner "burin-precompile-${BASHPID:-$$}" \
        --priority-class deferrable \
        --no-expiry \
        --owner-pid "${BASHPID:-$$}" \
        --wait-ms "${wait_ms}" \
        --reason "exact cross-worktree precompile cache fill" \
        --json 2>/dev/null)" || return 1
    # Returned to the sourcing pipeline owner together with the domain.
    # shellcheck disable=SC2034
    BURIN_PRECOMPILE_CACHE_LEASE_ID="$(printf '%s' "${receipt}" | python3 -c '
import json
import sys
value = json.load(sys.stdin)
lease_id = ((value.get("data") or {}).get("handle") or {}).get("lease_id")
if not isinstance(lease_id, str) or not lease_id:
    raise SystemExit(1)
print(lease_id)
')" || return 1
}

harn_precompile_cache_release_lease() {
    local harn_bin="$1" domain="$2" lease_id="$3"
    [ -n "${domain}" ] && [ -n "${lease_id}" ] || return 0
    "${harn_bin}" host lease release \
        --resource-class whole-machine \
        --domain "${domain}" \
        --lease-id "${lease_id}" \
        --json >/dev/null 2>&1 || true
}

harn_precompile_cache_publish() {
    local cache_entry="$1" staging_dir="$2" stamp_value="$3"
    local cache_parent temp_entry identity digest count
    harn_precompile_cache_entry_is_owned "${cache_entry}" || return 1
    harn_bytecode_artifact_tree_valid "${staging_dir}" || return 1
    [ -n "$(find "${staging_dir}" -type f -print -quit)" ] || return 1
    cache_parent="$(dirname "${cache_entry}")"
    mkdir -p "${cache_parent}"
    identity="$(harn_bytecode_artifact_tree_identity "${staging_dir}")" || return 1
    digest="${identity%% *}"
    count="${identity##* }"
    temp_entry="$(mktemp -d "${cache_parent}/.publish.XXXXXX")" || return 1
    if ! harn_bytecode_copy_tree "${staging_dir}" "${temp_entry}/artifacts" \
        || ! printf '%s\n' \
            "schema=${BURIN_HARN_BYTECODE_CACHE_SCHEMA}" \
            "artifact_contract=${BURIN_HARN_BYTECODE_RELOCATABLE_CONTRACT}" \
            "stamp=${stamp_value}" \
            "payload_sha256=${digest}" \
            "payload_file_count=${count}" > "${temp_entry}/receipt"; then
        rm -rf "${temp_entry}"
        return 1
    fi
    rm -rf "${cache_entry}"
    if ! mv "${temp_entry}" "${cache_entry}"; then
        rm -rf "${temp_entry}"
        return 1
    fi
}

# Bound immutable source-identity generations across all runtimes and contexts.
# Entries are reproducible; a concurrent restore that loses an old entry fails
# closed and compiles locally. Only exact v2 receipt/artifact leaves under the
# configured root are eligible, and the just-used entry is always retained.
harn_precompile_cache_prune() {
    local preserve_entry="$1"
    local cache_root max_entries max_bytes
    cache_root="$(harn_precompile_cache_canonical_root)/v2" || return 0
    max_entries="${BURIN_HARN_PRECOMPILE_CACHE_MAX_ENTRIES:-24}"
    max_bytes="${BURIN_HARN_PRECOMPILE_CACHE_MAX_BYTES:-2147483648}"
    case "${max_entries}" in
        ""|*[!0-9]*) max_entries=24 ;;
    esac
    case "${max_bytes}" in
        ""|*[!0-9]*) max_bytes=2147483648 ;;
    esac
    [ -d "${cache_root}" ] || return 0
    python3 - "${cache_root}" "${max_entries}" "${max_bytes}" "${preserve_entry}" <<'PY'
import os
import re
import shutil
import sys
from pathlib import Path

root = Path(sys.argv[1]).resolve()
max_entries = int(sys.argv[2])
max_bytes = int(sys.argv[3])
preserve = Path(sys.argv[4]).resolve()
hex64 = re.compile(r"[0-9a-f]{64}")
entries = []
for receipt in root.glob("*/*/*/receipt"):
    entry = receipt.parent
    try:
        relative = entry.resolve().relative_to(root)
    except (OSError, ValueError):
        continue
    if len(relative.parts) != 3 or not all(hex64.fullmatch(part) for part in relative.parts):
        continue
    artifacts = entry / "artifacts"
    if entry.is_symlink() or not artifacts.is_dir() or artifacts.is_symlink():
        continue
    size = 0
    try:
        for directory, _, files in os.walk(artifacts, followlinks=False):
            for name in files:
                path = Path(directory) / name
                if not path.is_symlink():
                    size += path.stat().st_size
        entries.append((receipt.stat().st_mtime_ns, entry.resolve(), size))
    except OSError:
        continue

entries.sort(reverse=True)
kept_count = 0
kept_bytes = 0
for _, entry, size in sorted(entries, key=lambda item: item[1] != preserve):
    keep = entry == preserve or (
        kept_count < max_entries and kept_bytes + size <= max_bytes
    )
    if keep:
        kept_count += 1
        kept_bytes += size
        continue
    if entry.parent.parent.parent == root:
        shutil.rmtree(entry, ignore_errors=True)

# Runtime/context digest directories are shared publication parents. Exact-key
# leases intentionally let sibling source digests compile and publish in
# parallel, so removing an apparently empty ancestor here races a sibling's
# mkdir -> mktemp -> rename sequence. Empty digest parents are harmless and
# contain no payload bytes; only complete leaf entries participate in the
# retention budget and are therefore the only directories pruning removes.
PY
}
