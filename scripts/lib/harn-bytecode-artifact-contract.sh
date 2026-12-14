#!/bin/bash
# One contract for exact relocatable Harn bytecode, shared by CI handoff and
# local cross-worktree cache adapters. Callers add routing/provenance only.

if [[ "${BURIN_HARN_BYTECODE_ARTIFACT_CONTRACT_LOADED:-0}" == 1 ]]; then
    return 0 2>/dev/null || exit 0
fi
readonly BURIN_HARN_BYTECODE_ARTIFACT_CONTRACT_LOADED=1

readonly BURIN_HARN_BYTECODE_HANDOFF_SCHEMA="burin.harn-bytecode-handoff/v2"
readonly BURIN_HARN_BYTECODE_CACHE_SCHEMA="burin.harn-bytecode-cache/v3"
readonly BURIN_HARN_BYTECODE_RELOCATABLE_CONTRACT="harn.precompile.artifacts/relocatable-v1"
readonly BURIN_HARN_BYTECODE_EXTENSIONS=(harnbc harnmod harnifc)

harn_bytecode_extensions() {
    printf '%s\n' "${BURIN_HARN_BYTECODE_EXTENSIONS[@]}"
}

harn_bytecode_is_artifact() {
    local extension
    for extension in "${BURIN_HARN_BYTECODE_EXTENSIONS[@]}"; do
        [[ "$1" == *."${extension}" ]] && return 0
    done
    return 1
}

# Keep compiler-output discovery, cleanup and caching on the same file family.
harn_bytecode_find_artifacts() {
    local root="$1" action="${2:--print0}" extension separator=0
    local -a names=()
    case "${action}" in -print|-print0|-delete) ;; *) return 2 ;; esac
    for extension in "${BURIN_HARN_BYTECODE_EXTENSIONS[@]}"; do
        if [[ "${separator}" == 1 ]]; then names+=(-o); fi
        names+=(-name "*.${extension}")
        separator=1
    done
    find "${root}" \( -type f -o -type l \) \( "${names[@]}" \) "${action}"
}

harn_bytecode_source_roots() {
    printf '%s\n' Sources/BurinCore/Resources/pipelines scripts/lib scripts/tests
}

harn_bytecode_cache_paths() {
    local root extension
    while IFS= read -r root; do
        for extension in "${BURIN_HARN_BYTECODE_EXTENSIONS[@]}"; do
            printf '%s/**/*.%s\n' "${root}" "${extension}"
        done
        printf '%s/.precompile-stamp\n' "${root}"
    done < <(harn_bytecode_source_roots)
    printf '.blacksmith/harn-cache\n'
}

harn_bytecode_fail() {
    echo "Harn bytecode artifact contract: $*" >&2
    return 1
}

harn_bytecode_sha256_stream() {
    local digest
    if command -v sha256sum >/dev/null 2>&1; then
        digest="$(sha256sum | awk '{print $1}')"
    elif command -v shasum >/dev/null 2>&1; then
        digest="$(shasum -a 256 | awk '{print $1}')"
    else
        harn_bytecode_fail "neither sha256sum nor shasum is available"
        return 1
    fi
    [[ "${digest}" =~ ^[0-9a-f]{64}$ ]] \
        || { harn_bytecode_fail "sha256 returned malformed output"; return 1; }
    printf '%s' "${digest}"
}

harn_bytecode_sha256_file() {
    local path="$1"
    [[ -f "${path}" && ! -L "${path}" ]] \
        || { harn_bytecode_fail "required regular file missing: ${path}"; return 1; }
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum "${path}" | awk '{print $1}'
    else
        shasum -a 256 "${path}" | awk '{print $1}'
    fi
}

# Digest ordered relative path/body pairs with explicit byte-length framing.
harn_bytecode_digest_files() {
    local root="$1" path relative
    shift
    # Keep the existing path/body framing, but read the whole ordered batch in
    # one process. Stream the counted path list so native process argv limits
    # do not constrain the source closure, including on Windows.
    {
        printf '%s\0' "$#"
        for path in "$@"; do
            relative="${path#./}"
            printf '%s\0%s\0' "${#relative}" "${relative}"
        done
    } | python3 -I -c '
import hashlib
import os
import stat
import sys

digest = hashlib.sha256()
path = ""
try:
    fields = sys.stdin.buffer.read().split(b"\0")
    count = int(fields[0])
    if fields[-1] != b"" or len(fields) != 2 * count + 2:
        raise ValueError("incomplete source path list")
    for path_length, path_bytes in zip(fields[1:-1:2], fields[2:-1:2]):
        path_length = path_length.decode("ascii")
        path = os.fsdecode(path_bytes)
        full_path = sys.argv[1] + "/" + path
        metadata = os.lstat(full_path)
        if not stat.S_ISREG(metadata.st_mode):
            raise OSError("required regular file missing")
        digest.update(f"path {path_length}\n".encode())
        digest.update(path_bytes)
        digest.update(f"\nbody {metadata.st_size}\n".encode())
        observed_bytes = 0
        with open(full_path, "rb") as source:
            while chunk := source.read(1024 * 1024):
                observed_bytes += len(chunk)
                digest.update(chunk)
        if observed_bytes != metadata.st_size:
            raise OSError("file size changed while hashing")
        digest.update(b"\n")
except (OSError, ValueError) as error:
    print(f"Harn bytecode artifact contract: cannot hash {path}: {error}", file=sys.stderr)
    sys.exit(1)
print(digest.hexdigest(), end="")
' "${root}"
}

harn_bytecode_digest_tree() {
    local root="$1" pattern="${2:-*}" paths=()
    while IFS= read -r path; do
        paths+=("${path#./}")
    done < <(cd "${root}" && find . -type d -name .harn-tmp -prune -o -type f -name "${pattern}" -print | LC_ALL=C sort)
    # An empty root is a valid identity: the framed digest of zero path/body
    # pairs, hashed by one checksum process. Do not expand an empty array under
    # `set -u` (bash 3.2).
    if (( ${#paths[@]} == 0 )); then
        printf '' | harn_bytecode_sha256_stream
        return
    fi
    harn_bytecode_digest_files "${root}" "${paths[@]}"
}

harn_bytecode_digest_values() {
    local value
    {
        for value in "$@"; do
            printf 'value %s\n%s\n' "${#value}" "${value}"
        done
    } | harn_bytecode_sha256_stream
}

harn_bytecode_digest_artifacts() {
    local root="$1" extension digest digests=()
    [ -d "${root}" ] || return 1
    for extension in "${BURIN_HARN_BYTECODE_EXTENSIONS[@]}"; do
        digest="$(harn_bytecode_digest_tree "${root}" "*.${extension}")" || return 1
        digests+=("${digest}")
    done
    harn_bytecode_digest_values "${digests[@]}"
}

harn_bytecode_probe_contract() {
    local binary="$1" contract
    contract="$("${binary}" precompile --artifact-contract 2>/dev/null | head -1 | tr -d '\r')" \
        || return 1
    printf '%s\n' "${contract}"
}

harn_bytecode_contract_is_relocatable() {
    [[ "$1" == "${BURIN_HARN_BYTECODE_RELOCATABLE_CONTRACT}" ]]
}

harn_bytecode_require_relocatable() {
    local contract
    contract="$(harn_bytecode_probe_contract "$1")" || true
    harn_bytecode_contract_is_relocatable "${contract}" \
        || { harn_bytecode_fail "runtime does not advertise ${BURIN_HARN_BYTECODE_RELOCATABLE_CONTRACT}"; return 1; }
    printf '%s\n' "${contract}"
}

harn_bytecode_copy_tree() {
    local source_dir="$1" destination_dir="$2"
    mkdir -p "${destination_dir}" || return 1
    case "$(uname -s)" in
        Darwin) cp -cR "${source_dir}/." "${destination_dir}/" 2>/dev/null && return 0 ;;
        Linux) cp --reflink=auto -R "${source_dir}/." "${destination_dir}/" 2>/dev/null && return 0 ;;
    esac
    cp -R "${source_dir}/." "${destination_dir}/"
}

# Local cache payloads contain bytecode only, at arbitrary source-relative paths.
harn_bytecode_artifact_tree_valid() {
    local artifacts="$1" path relative manifest bytecode=0 invalid=0
    [[ -d "${artifacts}" && ! -L "${artifacts}" ]] || return 1
    manifest="$(mktemp "${TMPDIR:-/tmp}/burin-harn-artifact-census.XXXXXX")" || return 1
    if ! find "${artifacts}" -mindepth 1 ! -type d -print0 > "${manifest}"; then
        rm -f "${manifest}"
        return 1
    fi
    while IFS= read -r -d '' path; do
        relative="${path#"${artifacts}"/}"
        if [[ ! -s "${path}" || ! -f "${path}" || -L "${path}" ]] \
            || ! harn_bytecode_is_artifact "${relative}"; then
            invalid=1
            break
        fi
        if [[ "${relative}" == *.harnbc ]]; then bytecode=$((bytecode + 1)); fi
    done < "${manifest}"
    rm -f "${manifest}"
    [[ "${invalid}" == 0 && "${bytecode}" -gt 0 ]]
}

harn_bytecode_artifact_tree_identity() {
    local artifacts="$1" count
    harn_bytecode_artifact_tree_valid "${artifacts}" || return 1
    count="$(find "${artifacts}" -type f | wc -l | tr -d '[:space:]')"
    printf '%s %s\n' "$(harn_bytecode_digest_tree "${artifacts}" '*')" "${count}"
}

harn_bytecode_owned_path_kind() {
    case "$1" in
        /*|../*|*/../*|*/..|./*|*/./*|*//*|*$'\n'*|*$'\r'*)
            harn_bytecode_fail "payload contains a non-canonical path: $1"; return 1 ;;
    esac
    case "$1" in
        Sources/BurinCore/Resources/pipelines/.precompile-stamp|scripts/lib/.precompile-stamp|scripts/tests/.precompile-stamp) printf 'stamp\n' ;;
        Sources/BurinCore/Resources/pipelines/*|scripts/lib/*|scripts/tests/*)
            if harn_bytecode_is_artifact "$1"; then printf 'module\n'; else
                harn_bytecode_fail "payload contains an unowned path: $1"; return 1
            fi ;;
        *) harn_bytecode_fail "payload contains an unowned path: $1"; return 1 ;;
    esac
}

harn_bytecode_owned_artifact_paths() {
    local root="$1" source path
    while IFS= read -r source; do
        harn_bytecode_find_artifacts "${root}/${source}" -print
    done < <(harn_bytecode_source_roots) | LC_ALL=C sort | while IFS= read -r path; do
        [[ -f "${path}" && ! -L "${path}" ]] \
            || { harn_bytecode_fail "source artifact tree must contain regular files: ${path}"; return 1; }
        printf '%s\n' "${path#"${root}"/}"
    done
    while IFS= read -r source; do
        [[ -f "${root}/${source}/.precompile-stamp" && ! -L "${root}/${source}/.precompile-stamp" ]] \
            || { harn_bytecode_fail "required precompile stamp missing: ${source}"; return 1; }
        printf '%s/.precompile-stamp\n' "${source}"
    done < <(harn_bytecode_source_roots)
}

harn_bytecode_validate_archive() {
    local archive="$1" path kind count=0 stamps=0 bytecode=0 seen_stamp=0 duplicates
    [[ -f "${archive}" && ! -L "${archive}" ]] || { harn_bytecode_fail "payload archive missing"; return 1; }
    tar -tf "${archive}" >/dev/null 2>&1 || { harn_bytecode_fail "payload is not a readable tar archive"; return 1; }
    tar -tvf "${archive}" | awk 'substr($0,1,1) != "-" { exit 1 }' \
        || { harn_bytecode_fail "payload archive must contain only regular files"; return 1; }
    duplicates="$(tar -tf "${archive}" | LC_ALL=C sort | uniq -d)"
    [[ -z "${duplicates}" ]] || { harn_bytecode_fail "payload archive contains duplicate paths"; return 1; }
    while IFS= read -r path; do
        kind="$(harn_bytecode_owned_path_kind "${path}")" || return 1
        if [[ "${kind}" == stamp ]]; then seen_stamp=1; stamps=$((stamps + 1)); else
            [[ "${seen_stamp}" -eq 0 ]] || { harn_bytecode_fail "payload stamps must follow all bytecode modules"; return 1; }
            if [[ "${path}" == *.harnbc ]]; then bytecode=$((bytecode + 1)); fi
        fi
        count=$((count + 1))
    done < <(tar -tf "${archive}")
    [[ "${stamps}" -eq 3 ]] || { harn_bytecode_fail "payload must contain all three precompile stamps"; return 1; }
    [[ "${bytecode}" -gt 0 ]] || { harn_bytecode_fail "payload contains no bytecode modules"; return 1; }
    printf '%s\n' "${count}"
}

harn_bytecode_manifest_field() {
    local manifest="$1" key="$2" count value
    count="$(grep -c "^${key}=" "${manifest}" || true)"
    [[ "${count}" == 1 ]] || { harn_bytecode_fail "manifest must contain exactly one ${key}"; return 1; }
    value="$(sed -n "s/^${key}=//p" "${manifest}")"
    [[ -n "${value}" ]] || { harn_bytecode_fail "manifest field ${key} is empty"; return 1; }
    printf '%s\n' "${value}"
}

harn_bytecode_validate_manifest_shape() {
    local manifest="$1" actual expected
    [[ -f "${manifest}" && ! -L "${manifest}" ]] || { harn_bytecode_fail "manifest is missing"; return 1; }
    actual="$(cut -d= -f1 "${manifest}")"
    expected="$(printf '%s\n' schema repository_commit runner_os runner_arch bytecode_runtime_digest bytecode_source_digest harn_binary_sha256 harn_version artifact_contract payload_sha256 payload_file_count)"
    [[ "${actual}" == "${expected}" ]] || { harn_bytecode_fail "manifest fields or ordering are invalid"; return 1; }
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    set -euo pipefail
    case "${1:-}" in
        extensions) harn_bytecode_extensions ;;
        cache-paths) harn_bytecode_cache_paths ;;
        *) echo 'usage: harn-bytecode-artifact-contract.sh extensions|cache-paths' >&2; exit 2 ;;
    esac
fi
