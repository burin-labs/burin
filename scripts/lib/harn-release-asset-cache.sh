#!/bin/bash

# Verified Harn release-asset cache for scripts/fetch-harn.sh.
#
# The caller supplies the release URL and expected sha256. This helper never
# caches unverifiable bytes: every restore and every population re-checks both
# the sha256 and archive structure before copying to the requested destination.

harn_asset_cache_truthy_disabled() {
    case "${1:-}" in
        0|false|FALSE|no|NO|off|OFF|disabled|DISABLED) return 0 ;;
        *) return 1 ;;
    esac
}

harn_asset_cache_root() {
    if [ -n "${BURIN_HARN_RELEASE_ASSET_CACHE_DIR:-}" ]; then
        printf '%s\n' "${BURIN_HARN_RELEASE_ASSET_CACHE_DIR}"
        return 0
    fi
    if [ -n "${XDG_CACHE_HOME:-}" ]; then
        printf '%s\n' "${XDG_CACHE_HOME}/burin/harn-release-assets"
        return 0
    fi
    if [ -n "${HOME:-}" ]; then
        printf '%s\n' "${HOME}/.cache/burin/harn-release-assets"
        return 0
    fi
    printf '%s\n' "${TMPDIR:-/tmp}/burin-harn-release-assets"
}

harn_asset_cache_enabled() {
    local expected_sha="$1"
    [ -n "${expected_sha}" ] || return 1
    if harn_asset_cache_truthy_disabled "${BURIN_HARN_RELEASE_ASSET_CACHE:-1}"; then
        return 1
    fi
    [ -n "$(harn_asset_cache_root)" ] || return 1
}

harn_asset_cache_positive_integer() {
    local value="$1"
    local fallback="$2"
    case "${value}" in
        ""|*[!0-9]*|0) printf '%s\n' "${fallback}" ;;
        *) printf '%s\n' "${value}" ;;
    esac
}

harn_asset_cache_path() {
    local version="$1"
    local arch="$2"
    local asset="$3"
    local expected_sha="$4"
    local root
    root="$(harn_asset_cache_root)"
    printf '%s/%s/%s/%s/%s\n' "${root}" "${version}" "${arch}" "${expected_sha}" "${asset}"
}

harn_asset_cache_restore() {
    local cache_path="$1"
    local destination="$2"
    local expected_sha="$3"
    [ -f "${cache_path}" ] || return 1
    local actual_sha
    actual_sha="$(sha256_hex "${cache_path}")" || return 1
    if [ "${actual_sha}" != "${expected_sha}" ]; then
        echo "Cached Harn asset checksum mismatch; removing ${cache_path}" >&2
        rm -f "${cache_path}"
        return 1
    fi
    if ! archive_is_valid "${cache_path}"; then
        echo "Cached Harn asset is not a valid archive; removing ${cache_path}" >&2
        rm -f "${cache_path}"
        return 1
    fi
    mkdir -p "$(dirname "${destination}")"
    cp -f "${cache_path}" "${destination}"
    return 0
}

harn_asset_cache_lock_stale() {
    local lock_dir="$1"
    local stale_seconds
    stale_seconds="$(harn_asset_cache_positive_integer "${BURIN_HARN_RELEASE_ASSET_CACHE_LOCK_STALE_SECONDS:-900}" 900)"
    python3 - "${lock_dir}" "${stale_seconds}" <<'PY'
import os
import sys
import time

lock_dir = sys.argv[1]
stale_seconds = int(sys.argv[2])
try:
    age = time.time() - os.path.getmtime(lock_dir)
except OSError:
    sys.exit(1)
sys.exit(0 if age > stale_seconds else 1)
PY
}

harn_asset_cache_acquire_lock() {
    local lock_dir="$1"
    local attempts
    local delay
    attempts="$(harn_asset_cache_positive_integer "${BURIN_HARN_RELEASE_ASSET_CACHE_LOCK_ATTEMPTS:-120}" 120)"
    delay="$(harn_asset_cache_positive_integer "${BURIN_HARN_RELEASE_ASSET_CACHE_LOCK_DELAY_SECONDS:-1}" 1)"
    local attempt=1
    while [ "${attempt}" -le "${attempts}" ]; do
        if mkdir "${lock_dir}" 2>/dev/null; then
            printf '%s\n' "$$" > "${lock_dir}/pid" 2>/dev/null || true
            if command -v register_cleanup_path >/dev/null 2>&1; then
                register_cleanup_path "${lock_dir}"
            fi
            return 0
        fi
        if harn_asset_cache_lock_stale "${lock_dir}"; then
            echo "Removing stale Harn asset cache lock ${lock_dir}" >&2
            rm -rf "${lock_dir}"
            continue
        fi
        sleep "${delay}"
        attempt=$((attempt + 1))
    done
    return 1
}

harn_asset_cache_release_lock() {
    local lock_dir="$1"
    rm -rf "${lock_dir}"
}

harn_asset_cache_populate_locked() {
    local url="$1"
    local cache_path="$2"
    local expected_sha="$3"
    local asset_name="$4"
    local cache_dir
    cache_dir="$(dirname "${cache_path}")"
    mkdir -p "${cache_dir}"
    local temp_dir
    temp_dir="$(mktemp -d "${cache_dir}/.download.XXXXXX")"
    if command -v register_cleanup_path >/dev/null 2>&1; then
        register_cleanup_path "${temp_dir}"
    fi
    local temp_asset="${temp_dir}/${asset_name}"
    if ! download_release_asset "${url}" "${temp_asset}"; then
        rm -rf "${temp_dir}"
        return 1
    fi
    local actual_sha
    actual_sha="$(sha256_hex "${temp_asset}")" || {
        rm -rf "${temp_dir}"
        return 1
    }
    if [ "${actual_sha}" != "${expected_sha}" ]; then
        echo "SHA256 mismatch for ${asset_name}: expected ${expected_sha}, got ${actual_sha}" >&2
        rm -rf "${temp_dir}"
        return 1
    fi
    if ! archive_is_valid "${temp_asset}"; then
        echo "Downloaded Harn asset is not a valid archive: ${asset_name}" >&2
        rm -rf "${temp_dir}"
        return 1
    fi
    mv -f "${temp_asset}" "${cache_path}"
    rm -rf "${temp_dir}"
    return 0
}

harn_asset_cache_fetch() {
    local url="$1"
    local destination="$2"
    local version="$3"
    local arch="$4"
    local asset_name="$5"
    local expected_sha="$6"
    harn_asset_cache_enabled "${expected_sha}" || return 1

    local cache_path
    cache_path="$(harn_asset_cache_path "${version}" "${arch}" "${asset_name}" "${expected_sha}")"
    if harn_asset_cache_restore "${cache_path}" "${destination}" "${expected_sha}"; then
        echo "Using cached Harn asset ${asset_name} (${version}/${arch})"
        return 0
    fi

    local cache_dir
    cache_dir="$(dirname "${cache_path}")"
    if ! mkdir -p "${cache_dir}" 2>/dev/null || [ ! -w "${cache_dir}" ]; then
        echo "Harn asset cache is not writable; downloading without cache (${asset_name})." >&2
        return 1
    fi
    local lock_dir="${cache_path}.lock"
    if ! harn_asset_cache_acquire_lock "${lock_dir}"; then
        echo "Harn asset cache lock busy after waiting; downloading without cache (${asset_name})." >&2
        return 1
    fi

    if harn_asset_cache_restore "${cache_path}" "${destination}" "${expected_sha}"; then
        harn_asset_cache_release_lock "${lock_dir}"
        echo "Using cached Harn asset ${asset_name} (${version}/${arch})"
        return 0
    fi

    echo "Caching Harn asset ${asset_name} under $(dirname "${cache_path}")"
    if ! harn_asset_cache_populate_locked "${url}" "${cache_path}" "${expected_sha}" "${asset_name}"; then
        harn_asset_cache_release_lock "${lock_dir}"
        return 1
    fi
    harn_asset_cache_release_lock "${lock_dir}"
    harn_asset_cache_restore "${cache_path}" "${destination}" "${expected_sha}"
}

# The archive remains the authority. Derive the key from its freshly verified
# extraction, never from a mutable sidecar claiming a binary belongs to a release.
# Keep this source alive across fetches so clone/reflink projections share blocks.
harn_asset_cache_runtime_source() {
    local source_path="$1" runtime_sha cache_root cache_path lock_dir temp_path
    runtime_sha="$(sha256_hex "${source_path}")" || return 1
    harn_asset_cache_enabled "${runtime_sha}" || return 1
    cache_root="$(harn_asset_cache_root)/runtime-binaries/v1"
    cache_path="${cache_root}/${runtime_sha}"
    if [ -f "${cache_path}" ] && [ ! -L "${cache_path}" ] \
        && [ "$(sha256_hex "${cache_path}" 2>/dev/null)" = "${runtime_sha}" ]; then
        touch "${cache_path}" 2>/dev/null || true
        printf '%s\n' "${cache_path}"
        return 0
    fi
    mkdir -p "${cache_root}" 2>/dev/null || return 1
    lock_dir="${cache_path}.lock"
    harn_asset_cache_acquire_lock "${lock_dir}" || return 1
    # Another installer may have populated the source while this one waited.
    if [ -f "${cache_path}" ] && [ ! -L "${cache_path}" ] \
        && [ "$(sha256_hex "${cache_path}" 2>/dev/null)" = "${runtime_sha}" ]; then
        touch "${cache_path}" 2>/dev/null || true
        harn_asset_cache_release_lock "${lock_dir}"
        printf '%s\n' "${cache_path}"
        return 0
    fi
    if ! temp_path="$(mktemp "${cache_root}/.runtime.XXXXXX")"; then
        harn_asset_cache_release_lock "${lock_dir}"
        return 1
    fi
    if ! harn_bundle_clone_or_copy "${source_path}" "${temp_path}" \
        || [ "$(sha256_hex "${temp_path}" 2>/dev/null)" != "${runtime_sha}" ] \
        || ! chmod +x "${temp_path}" \
        || ! mv -f "${temp_path}" "${cache_path}"; then
        rm -f "${temp_path}"
        harn_asset_cache_release_lock "${lock_dir}"
        return 1
    fi
    harn_asset_cache_release_lock "${lock_dir}"
    printf '%s\n' "${cache_path}"
}

# Cache eviction is best-effort. Retain the entry used by this installation even
# if its timestamp is older; concurrent readers can fall back to their extraction.
harn_asset_cache_prune_runtimes() {
    local preserve_path="$1" cache_root maximum
    cache_root="$(harn_asset_cache_root)/runtime-binaries/v1"
    maximum="$(harn_asset_cache_positive_integer "${BURIN_HARN_RUNTIME_BINARY_CACHE_MAX_ENTRIES:-4}" 4)"
    [ -d "${cache_root}" ] || return 0
    python3 - "${cache_root}" "${maximum}" "${preserve_path}" <<'PY'
import re
import sys
from pathlib import Path

root = Path(sys.argv[1])
maximum = int(sys.argv[2])
preserve = Path(sys.argv[3])
entries = []
for entry in root.iterdir():
    if entry.is_symlink() or not re.fullmatch(r"[0-9a-f]{64}", entry.name):
        continue
    try:
        if entry.is_file():
            entries.append((entry == preserve, entry.stat().st_mtime_ns, entry))
    except OSError:
        continue
entries.sort(reverse=True)
for _, _, entry in entries[maximum:]:
    try:
        entry.unlink()
    except OSError:
        pass
PY
}

# Only call after archive verification. Never hard-link a worktree to the cache:
# each destination can be replaced or codesigned without changing its siblings.
harn_asset_cache_install_runtime() {
    local verified_source="$1" destination="$2" exe_suffix="${3:-}" cached_source
    if cached_source="$(harn_asset_cache_runtime_source "${verified_source}")" \
        && harn_bundle_install_multicall_from_file "${cached_source}" "${destination}" "${exe_suffix}"; then
        echo "Projected verified Harn runtime from persistent cache"
        harn_asset_cache_prune_runtimes "${cached_source}" || true
        return 0
    fi
    # A read-only cache, eviction, or disappearing source must not break setup.
    echo "Installing Harn runtime from verified extraction (cache unavailable)"
    harn_bundle_install_multicall_from_file "${verified_source}" "${destination}" "${exe_suffix}"
}
