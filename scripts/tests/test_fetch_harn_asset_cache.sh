#!/bin/bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"

# shellcheck source=scripts/lib/harn-release-asset-cache.sh
. "${ROOT_DIR}/scripts/lib/harn-release-asset-cache.sh"
# shellcheck source=scripts/harn-bundle-layout.sh
. "${ROOT_DIR}/scripts/harn-bundle-layout.sh"
# shellcheck source=scripts/lib/fetch-harn-space.sh
. "${ROOT_DIR}/scripts/lib/fetch-harn-space.sh"
# shellcheck source=scripts/lib/harn-source-build.sh
. "${ROOT_DIR}/scripts/lib/harn-source-build.sh"

tmp_dir="$(mktemp -d "${TMPDIR:-/tmp}/burin-fetch-harn-cache-test.XXXXXX")"
trap 'rm -rf "${tmp_dir}"' EXIT

# Artifacts are reusable across runs of the SAME build identity and must never
# be reachable from another one: the workspace members of a source build carry
# no revision in their cargo fingerprints, so a shared directory silently links
# one revision's crates into another's.
revision_a=e9606a5d2aaba1406d1ab51372411f12e2b18c73
revision_b=f4cc81c746e3b4d29fc4a385e8d5735779c302f8
key_a="$(harn_source_target_key_for_revision "${revision_a}")"
key_b="$(harn_source_target_key_for_revision "${revision_b}")"
source_target() {
    RUNNER_ENVIRONMENT=self-hosted RUNNER_NAME="$1" XDG_CACHE_HOME="${tmp_dir}" \
        harn_persistent_source_target "$2"
}
first_target="$(source_target worker-1 "${key_a}")"
second_target="$(source_target worker-2 "${key_a}")"
[ -n "${first_target}" ] && [ "${first_target}" != "${second_target}" ]
[ "${first_target}" != "$(source_target worker-1 "${key_b}")" ]
mkdir -p "${first_target}"
printf 'compiled\n' > "${first_target}/artifact"
next_target="$(source_target worker-1 "${key_a}")"
[ "$(cat "${next_target}/artifact")" = compiled ]
[ ! -e "$(source_target worker-1 "${key_b}")/artifact" ]
[ -z "$(RUNNER_ENVIRONMENT=github-hosted harn_persistent_source_target "${key_a}")" ]
if RUNNER_ENVIRONMENT=self-hosted RUNNER_NAME='../sibling' harn_persistent_source_target "${key_a}" > "${tmp_dir}/invalid-cache.log" 2>&1; then
    echo 'invalid runner identity unexpectedly selected a shared cache' >&2
    exit 1
fi
grep -q CI_CARGO_CACHE_IDENTITY "${tmp_dir}/invalid-cache.log"

assert() {
    local condition="$1"
    local message="$2"
    if ! eval "${condition}"; then
        echo "assertion failed: ${message}" >&2
        exit 1
    fi
}

sha256_hex() {
    local path="$1"
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum "${path}" | awk '{print $1}'
    else
        shasum -a 256 "${path}" | awk '{print $1}'
    fi
}

archive_is_valid() {
    tar tf "$1" >/dev/null 2>&1
}

register_cleanup_path() {
    return 0
}

download_count_file="${tmp_dir}/download-count"
: > "${download_count_file}"

download_release_asset() {
    local _url="$1"
    local destination="$2"
    echo "download" >> "${download_count_file}"
    mkdir -p "$(dirname "${destination}")"
    cp -f "${MOCK_SOURCE}" "${destination}"
}

make_archive() {
    local label="$1"
    local out="$2"
    local payload_dir="${tmp_dir}/payload-${label}"
    mkdir -p "${payload_dir}"
    printf 'harn %s\n' "${label}" > "${payload_dir}/harn"
    tar cJf "${out}" -C "${payload_dir}" harn
}

download_count() {
    wc -l < "${download_count_file}" | tr -d '[:space:]'
}

cache_root="${tmp_dir}/cache"
export BURIN_HARN_RELEASE_ASSET_CACHE_DIR="${cache_root}"
export BURIN_HARN_RELEASE_ASSET_CACHE=1
export BURIN_HARN_RELEASE_ASSET_CACHE_LOCK_ATTEMPTS=2
export BURIN_HARN_RELEASE_ASSET_CACHE_LOCK_DELAY_SECONDS=1

version="v9.9.9"
arch="x86_64-unknown-linux-gnu"
asset="harn-${arch}.tar.xz"
url="https://example.invalid/${asset}"

source_archive="${tmp_dir}/${asset}"
make_archive "v1" "${source_archive}"
MOCK_SOURCE="${source_archive}"
expected_sha="$(sha256_hex "${source_archive}")"
cache_path="$(harn_asset_cache_path "${version}" "${arch}" "${asset}" "${expected_sha}")"

dest1="${tmp_dir}/dest/first/${asset}"
harn_asset_cache_fetch "${url}" "${dest1}" "${version}" "${arch}" "${asset}" "${expected_sha}"
assert "[[ -f \"${dest1}\" ]]" "first fetch writes the destination"
assert "[[ -f \"${cache_path}\" ]]" "first fetch populates the sha-keyed cache"
assert "[[ \"$(download_count)\" = 1 ]]" "first fetch downloads exactly once"
assert "[[ \"$(sha256_hex "${dest1}")\" = \"${expected_sha}\" ]]" "first destination matches expected sha"

rm -f "${source_archive}"
dest2="${tmp_dir}/dest/second/${asset}"
harn_asset_cache_fetch "${url}" "${dest2}" "${version}" "${arch}" "${asset}" "${expected_sha}"
assert "[[ -f \"${dest2}\" ]]" "cache hit writes the second destination"
assert "[[ \"$(download_count)\" = 1 ]]" "cache hit does not download again"
assert "[[ \"$(sha256_hex "${dest2}")\" = \"${expected_sha}\" ]]" "cache hit preserves archive bytes"

printf 'corrupt\n' > "${cache_path}"
source_archive_v2="${tmp_dir}/${asset}.v2"
make_archive "v2" "${source_archive_v2}"
MOCK_SOURCE="${source_archive_v2}"
expected_sha_v2="$(sha256_hex "${source_archive_v2}")"
cache_path_v2="$(harn_asset_cache_path "${version}" "${arch}" "${asset}" "${expected_sha_v2}")"
mkdir -p "$(dirname "${cache_path_v2}")"
printf 'corrupt\n' > "${cache_path_v2}"
dest3="${tmp_dir}/dest/third/${asset}"
harn_asset_cache_fetch "${url}" "${dest3}" "${version}" "${arch}" "${asset}" "${expected_sha_v2}"
assert "[[ \"$(download_count)\" = 2 ]]" "corrupt cache entry is evicted and refetched"
assert "[[ \"$(sha256_hex "${dest3}")\" = \"${expected_sha_v2}\" ]]" "refetched destination matches new sha"
assert "[[ \"$(sha256_hex "${cache_path_v2}")\" = \"${expected_sha_v2}\" ]]" "refetch repairs cache entry"

# Supply-chain guard: a cache entry that is a STRUCTURALLY VALID tar.xz but
# carries the wrong sha256 must never be restored. The archive-validity check
# accepts it, so only the checksum comparison can refuse it.
source_archive_v3="${tmp_dir}/${asset}.v3"
make_archive "v3" "${source_archive_v3}"
MOCK_SOURCE="${source_archive_v3}"
expected_sha_v3="$(sha256_hex "${source_archive_v3}")"
cache_path_v3="$(harn_asset_cache_path "${version}" "${arch}" "${asset}" "${expected_sha_v3}")"
mkdir -p "$(dirname "${cache_path_v3}")"
tampered_archive="${tmp_dir}/${asset}.tampered"
make_archive "tampered" "${tampered_archive}"
cp -f "${tampered_archive}" "${cache_path_v3}"
tampered_sha="$(sha256_hex "${cache_path_v3}")"
assert "archive_is_valid \"${cache_path_v3}\"" \
    "the tampered fixture must itself be a valid tar.xz, or the sha check is never exercised"
assert "[[ \"${tampered_sha}\" != \"${expected_sha_v3}\" ]]" \
    "the tampered fixture must carry a different sha than the one the cache entry is keyed by"
downloads_before_tampered="$(download_count)"
dest4="${tmp_dir}/dest/fourth/${asset}"
harn_asset_cache_fetch "${url}" "${dest4}" "${version}" "${arch}" "${asset}" "${expected_sha_v3}"
assert "[[ \"$(sha256_hex "${dest4}")\" = \"${expected_sha_v3}\" ]]" \
    "a valid archive whose sha does not match must never reach the destination (supply-chain guard)"
assert "[[ \"$(download_count)\" -gt \"${downloads_before_tampered}\" ]]" \
    "a sha-mismatched cache entry is evicted and refetched, never served from cache"
assert "[[ \"$(sha256_hex "${cache_path_v3}")\" = \"${expected_sha_v3}\" ]]" \
    "the sha-mismatched cache entry is replaced with checksum-verified bytes"

export BURIN_HARN_RELEASE_ASSET_CACHE=0
if harn_asset_cache_fetch "${url}" "${tmp_dir}/disabled/${asset}" "${version}" "${arch}" "${asset}" "${expected_sha_v2}"; then
    echo "disabled cache unexpectedly fetched" >&2
    exit 1
fi

# A restricted agent/worktree may be able to read a shared cache root without
# being allowed to populate it. That is a cache miss, not lock contention: the
# caller must fall back immediately instead of burning the entire lock timeout.
export BURIN_HARN_RELEASE_ASSET_CACHE=1
readonly_cache_root="${tmp_dir}/readonly-cache"
mkdir -p "${readonly_cache_root}"
chmod 0555 "${readonly_cache_root}"
export BURIN_HARN_RELEASE_ASSET_CACHE_DIR="${readonly_cache_root}"
sleep_count_file="${tmp_dir}/sleep-count"
: > "${sleep_count_file}"
sleep() {
    echo "sleep" >> "${sleep_count_file}"
}
downloads_before_readonly="$(download_count)"
if harn_asset_cache_fetch "${url}" "${tmp_dir}/readonly/${asset}" "${version}" "${arch}" "${asset}" "${expected_sha_v2}"; then
    echo "read-only cache unexpectedly fetched" >&2
    exit 1
fi
unset -f sleep
assert "[[ ! -s \"${sleep_count_file}\" ]]" \
    "a non-writable cache root falls back without entering the lock wait loop"
assert "[[ \"$(download_count)\" = \"${downloads_before_readonly}\" ]]" \
    "cache fallback leaves the direct download to fetch-harn"

# --- ENOSPC contract (bc#7135) ----------------------------------------------
assert "fetch_harn_is_no_space_error 'printf: write error: No space left on device'"     "kernel ENOSPC text is recognized"
assert "fetch_harn_is_no_space_error 'curl: (23) write failed: ENOSPC'"     "ENOSPC token is recognized"
assert "! fetch_harn_is_no_space_error 'curl: (28) Operation timed out'"     "timeouts are not treated as disk-full"

if fetch_harn_tmpdir_is_exhausted; then
    echo "assertion failed: live TMPDIR should not already be exhausted" >&2
    exit 1
fi

set +e
space_log="${tmp_dir}/enospc-die.log"
( fetch_harn_abort_if_no_space "Failed to download after 2 attempts: No space left on device" )     >"${space_log}" 2>&1
space_status=$?
set -e
assert "[[ ${space_status} -eq 2 ]]" "ENOSPC evidence exits 2"
assert "grep -q 'ENOSPC (No space left on device) writing under TMPDIR=' '${space_log}'"     "diagnostic names ENOSPC and TMPDIR"
assert "grep -q 'refusing retries because' '${space_log}'"     "diagnostic refuses retry"
assert "! grep -q 'retrying' '${space_log}'" "clean ENOSPC path does not retry"
assert "! grep -q 'Error is not recoverable' '${space_log}'" "clean ENOSPC path does not extract"

set +e
( BURIN_HARN_SYNTHETIC_ENOSPC=1 fetch_harn_abort_if_no_space "No space left on device" )     >"${tmp_dir}/synthetic.log" 2>&1
set -e
assert "grep -q 'SYNTHETIC ENOSPC CONTROL' '${tmp_dir}/synthetic.log'"     "synthetic control names itself so it cannot be read as host disk"

set +e
( fetch_harn_abort_if_no_space "curl: (28) Operation timed out" )     >"${tmp_dir}/timeout-abort.log" 2>&1
timeout_status=$?
set -e
assert "[[ ${timeout_status} -eq 0 ]]" "non-ENOSPC evidence must not abort"

# Integration: a write-failed curl that names ENOSPC must die once, with no
# retry cascade (the rehearsal saturated-tmpdir falsifier).
enospc_root="${tmp_dir}/enospc-fetch"
mkdir -p "${enospc_root}/scripts/lib" "${enospc_root}/Sources/BurinCore/Resources/bin" "${enospc_root}/fake-bin" "${enospc_root}/tmp"
cp "${ROOT_DIR}/scripts/fetch-harn.sh" "${enospc_root}/scripts/fetch-harn.sh"
cp "${ROOT_DIR}/scripts/harn-bundle-layout.sh" "${enospc_root}/scripts/harn-bundle-layout.sh"
cp "${ROOT_DIR}"/scripts/lib/*.sh "${enospc_root}/scripts/lib/"
chmod +x "${enospc_root}/scripts/fetch-harn.sh"
printf 'v0.10.111\n' > "${enospc_root}/.harn-version"

cat > "${enospc_root}/fake-bin/uname" <<'EOF'
#!/usr/bin/env bash
case "${1:-}" in
  -m) printf 'x86_64\n' ;;
  *) printf 'Linux\n' ;;
esac
EOF
cat > "${enospc_root}/fake-bin/curl" <<'EOF'
#!/usr/bin/env bash
echo "curl-attempt" >> "${FETCH_HARN_CURL_ATTEMPTS}"
echo "curl: (23) Failed writing body" >&2
echo "printf: write error: No space left on device" >&2
exit 23
EOF
cat > "${enospc_root}/fake-bin/cargo" <<'EOF'
#!/usr/bin/env bash
echo "cargo-invoked" >> "${FETCH_HARN_CARGO_LOG}"
exit 1
EOF
cat > "${enospc_root}/fake-bin/tar" <<'EOF'
#!/usr/bin/env bash
echo "tar-invoked" >> "${FETCH_HARN_TAR_LOG}"
exit 2
EOF
chmod +x "${enospc_root}/fake-bin/"*

: > "${enospc_root}/curl-attempts.log"
: > "${enospc_root}/cargo.log"
: > "${enospc_root}/tar.log"
set +e
(
  cd "${enospc_root}"
  PATH="${enospc_root}/fake-bin:${PATH}"     BURIN_HARN_FETCH_FORCE=1     BURIN_HARN_RELEASE_ASSET_CACHE=0     BURIN_HARN_MANIFEST_DOWNLOAD_ATTEMPTS=2     BURIN_HARN_MANIFEST_DOWNLOAD_DELAY_SECONDS=1     BURIN_HARN_SYNTHETIC_ENOSPC=1     FETCH_HARN_CURL_ATTEMPTS="${enospc_root}/curl-attempts.log"     FETCH_HARN_CARGO_LOG="${enospc_root}/cargo.log"     FETCH_HARN_TAR_LOG="${enospc_root}/tar.log"     TMPDIR="${enospc_root}/tmp"     ./scripts/fetch-harn.sh > "${enospc_root}/fetch.out" 2> "${enospc_root}/fetch.err"
)
enospc_fetch_status=$?
set -e
assert "[[ ${enospc_fetch_status} -eq 2 ]]" "fetch-harn exits 2 on ENOSPC instead of cascading"
assert "grep -q 'ENOSPC (No space left on device) writing under TMPDIR=' '${enospc_root}/fetch.err'"     "fetch-harn names ENOSPC and TMPDIR once"
assert "grep -q 'SYNTHETIC ENOSPC CONTROL' '${enospc_root}/fetch.err'"     "synthetic control banner is present"
assert "! grep -q 'retrying' '${enospc_root}/fetch.err'" "ENOSPC does not retry the download"
assert "[[ ! -s '${enospc_root}/cargo.log' ]]" "ENOSPC never invokes cargo"
assert "[[ ! -s '${enospc_root}/tar.log' ]]" "ENOSPC never extracts a truncated archive"
curl_attempts="$(wc -l < "${enospc_root}/curl-attempts.log" | tr -d '[:space:]')"
assert "[[ ${curl_attempts} -eq 1 ]]" "ENOSPC stops after the first failed write, not after 2 attempts"

# Persistent runtime sources are keyed by the verified extraction's bytes.
export BURIN_HARN_RELEASE_ASSET_CACHE=1
export BURIN_HARN_RELEASE_ASSET_CACHE_DIR="${cache_root}"
runtime_source="${tmp_dir}/verified-harn"
printf '#!/bin/sh\necho verified-runtime\n' > "${runtime_source}"
chmod +x "${runtime_source}"
runtime_sha="$(sha256_hex "${runtime_source}")"
runtime_cached="$(harn_asset_cache_runtime_source "${runtime_source}")"
[ "$(basename "${runtime_cached}")" = "${runtime_sha}" ]
harn_asset_cache_install_runtime "${runtime_source}" "${tmp_dir}/worktree-a" ""
harn_asset_cache_install_runtime "${runtime_source}" "${tmp_dir}/worktree-b" ""
[ "$("${tmp_dir}/worktree-a/harn")" = verified-runtime ]
[ "$("${tmp_dir}/worktree-b/harn-lsp")" = verified-runtime ]
python3 - "${runtime_cached}" "${tmp_dir}/worktree-a/harn" "${tmp_dir}/worktree-b/harn" <<'PY'
import os
import sys
paths = sys.argv[1:]
assert len({(os.stat(p).st_dev, os.stat(p).st_ino) for p in paths}) == 3
with open(paths[1], 'wb') as output:
    output.write(b'changed projection')
assert open(paths[0], 'rb').read() == open(paths[2], 'rb').read()
assert open(paths[1], 'rb').read() != open(paths[2], 'rb').read()
PY

# A cache hit must retain its inode, not replace the source with each extraction.
before_inode="$(python3 -c 'import os,sys; print(os.stat(sys.argv[1]).st_ino)' "${runtime_cached}")"
[ "$(harn_asset_cache_runtime_source "${runtime_source}")" = "${runtime_cached}" ]
[ "$(python3 -c 'import os,sys; print(os.stat(sys.argv[1]).st_ino)' "${runtime_cached}")" = "${before_inode}" ]
printf 'corrupt' > "${runtime_cached}"
harn_asset_cache_install_runtime "${runtime_source}" "${tmp_dir}/repair" ""
[ "$(sha256_hex "${runtime_cached}")" = "${runtime_sha}" ]
[ "$("${tmp_dir}/repair/harn")" = verified-runtime ]

# Evict the source precisely between validation and projection. The installer
# must preserve failure status, then recover from the verified extraction.
(
    harn_bundle_clone_or_copy() {
        if [ "$1" = "${runtime_cached}" ]; then
            rm "${runtime_cached}"
            return 1
        fi
        cp "$1" "$2"
    }
    harn_asset_cache_install_runtime "${runtime_source}" "${tmp_dir}/race" "" > "${tmp_dir}/race.log"
)
if ! grep -q 'cache unavailable' "${tmp_dir}/race.log"; then
    echo 'source disappearance was reported as successful cache projection' >&2
    exit 1
fi
[ "$("${tmp_dir}/race/harn")" = verified-runtime ]

# All clone failures, including unsupported filesystems/Windows, reach exact copy.
(
    uname() { printf 'Windows_NT\n'; }
    harn_asset_cache_install_runtime "${runtime_source}" "${tmp_dir}/copy" ".exe"
)
cmp "${runtime_source}" "${tmp_dir}/copy/harn.exe"
[ "$("${tmp_dir}/copy/harn-dap.exe")" = verified-runtime ]
(
    cp() {
        case "${1:-}" in -c|--reflink=auto) return 1 ;; esac
        command cp "$@"
    }
    harn_asset_cache_install_runtime "${runtime_source}" "${tmp_dir}/unsupported" ""
)
cmp "${runtime_source}" "${tmp_dir}/unsupported/harn"

# Preserve the just-used entry even when it is oldest, and ignore unrelated files.
runtime_cached="$(harn_asset_cache_runtime_source "${runtime_source}")"
for variant in 1 2 3 4; do
    printf '#!/bin/sh\necho variant-%s\n' "${variant}" > "${tmp_dir}/variant"
    chmod +x "${tmp_dir}/variant"
    harn_asset_cache_runtime_source "${tmp_dir}/variant" > /dev/null
done
touch -t 202001010000 "${runtime_cached}"
printf 'unrelated' > "$(dirname "${runtime_cached}")/keep-me"
BURIN_HARN_RUNTIME_BINARY_CACHE_MAX_ENTRIES=2 harn_asset_cache_prune_runtimes "${runtime_cached}"
python3 - "${runtime_cached}" <<'PY'
import re
import sys
from pathlib import Path
keep = Path(sys.argv[1])
assert keep.is_file()
assert (keep.parent / 'keep-me').is_file()
assert len([p for p in keep.parent.iterdir() if re.fullmatch(r'[0-9a-f]{64}', p.name)]) == 2
PY
BURIN_HARN_RELEASE_ASSET_CACHE_DIR="${runtime_source}/unwritable" \
    harn_asset_cache_install_runtime "${runtime_source}" "${tmp_dir}/uncached" ""
[ "$("${tmp_dir}/uncached/harn")" = verified-runtime ]
echo "fetch-harn asset cache tests passed"
