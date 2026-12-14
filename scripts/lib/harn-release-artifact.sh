#!/usr/bin/env bash
# shellcheck disable=SC2034 # The status variable is this sourced module's output interface.

# Owns the durable identity of a verified Harn release installation. The
# installer writes one receipt after archive verification, extraction,
# codesigning, dispatch smoke, and version validation. Consumers compare the
# installed binary with its recorded digest instead of inferring provenance
# from an optional source-build marker.
#
# Threat boundary: the receipt is co-writable and co-cached with the binary. It
# detects stale or accidental binary substitution, including copied source
# builds, but it is not cryptographic authenticity against an actor that can
# replace both files. `archiveSha256` records which verified archive produced
# the install; it cannot be independently revalidated after that archive is
# discarded. `binarySha256` is the executable-integrity comparison used here.

# shellcheck source=scripts/lib/harn-version.sh
. "$(dirname "${BASH_SOURCE[0]}")/harn-version.sh"

BURIN_HARN_RELEASE_RECEIPT_STATUS=""

harn_release_receipt_path() {
    printf '%s/.harn-release-artifact.json\n' "$(dirname "$1")"
}

harn_release_artifact_sha256() {
    local path="$1"
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum "${path}" | awk '{print $1}'
    elif command -v shasum >/dev/null 2>&1; then
        shasum -a 256 "${path}" | awk '{print $1}'
    else
        return 1
    fi
}

# Device, inode, size, modification time, and change time are cheap to read and
# change when an installed file is replaced. BSD and GNU stat expose the same
# facts with different flags; Git Bash ships the GNU form. The checksum remains
# authoritative whenever this cache key changes.
harn_release_artifact_file_identity() {
    local path="$1"
    local identity
    if identity="$(stat -f '%d:%i:%z:%Fm:%Fc' "${path}" 2>/dev/null)"; then
        printf '%s\n' "${identity}"
    else
        stat -c '%d:%i:%s:%y:%z' "${path}" 2>/dev/null
    fi
}

harn_release_receipt_clear() {
    rm -f "$(harn_release_receipt_path "$1")"
}

harn_release_receipt_write_verified() {
    local binary="$1"
    local version="${2#v}"
    local target="$3"
    local archive_sha256="$4"
    local source_revision="${5:-}"
    local purpose="${6:-qualified}"
    local producer_run="${7:-}" producer_attempt="${8:-}"
    local receipt binary_sha256 file_identity temp

    [[ -f "${binary}" && ! -L "${binary}" ]] || return 1
    if [[ "${version}" == v* ]] || ! harn_normalize_version "${version}" >/dev/null; then
        return 1
    fi
    [[ -n "${target}" ]] || return 1
    [[ "${archive_sha256}" =~ ^[0-9a-f]{64}$ ]] || return 1
    [[ -z "${source_revision}" || "${source_revision}" =~ ^[0-9a-f]{40}$ ]] || return 1
    [[ "${purpose}" == qualified || "${purpose}" == candidate_rehearsal ]] || return 1
    if [[ "${purpose}" == candidate_rehearsal ]]; then
        [[ "${producer_run}" =~ ^[1-9][0-9]*$ && "${producer_attempt}" =~ ^[1-9][0-9]*$ ]] || return 1
    fi

    receipt="$(harn_release_receipt_path "${binary}")"
    binary_sha256="$(harn_release_artifact_sha256 "${binary}")" || return 1
    file_identity="$(harn_release_artifact_file_identity "${binary}")" || return 1
    temp="$(mktemp "${receipt}.tmp.XXXXXX")" || return 1
    if ! jq -n \
        --arg version "${version}" \
        --arg target "${target}" \
        --arg archive_sha256 "${archive_sha256}" \
        --arg binary_sha256 "${binary_sha256}" \
        --arg file_identity "${file_identity}" \
        --arg source_revision "${source_revision}" \
        --arg purpose "${purpose}" \
        --arg producer_run "${producer_run}" --arg producer_attempt "${producer_attempt}" \
        '{
          schemaVersion: 1,
          kind: "harn-release-artifact",
          purpose: $purpose,
          candidateProducer: (if $purpose == "candidate_rehearsal" then
            {repository: "burin-labs/harn", runId: $producer_run, runAttempt: $producer_attempt}
            else null end),
          version: $version,
          target: $target,
          archiveSha256: $archive_sha256,
          binarySha256: $binary_sha256,
          fileIdentity: $file_identity,
          sourceRevision: (if $source_revision == "" then null else $source_revision end)
        }' > "${temp}"; then
        rm -f "${temp}"
        return 1
    fi
    mv -f "${temp}" "${receipt}"
}

harn_release_receipt_refresh_identity() {
    local receipt="$1"
    local file_identity="$2"
    local temp
    temp="$(mktemp "${receipt}.tmp.XXXXXX")" || return 1
    if ! jq --arg file_identity "${file_identity}" \
        '.fileIdentity = $file_identity' "${receipt}" > "${temp}"; then
        rm -f "${temp}"
        return 1
    fi
    mv -f "${temp}" "${receipt}"
}

harn_release_receipt_verify() {
    local binary="$1"
    local expected_version="${2#v}"
    local receipt fields version archive_sha256 binary_sha256 recorded_identity
    local current_identity actual_sha256

    BURIN_HARN_RELEASE_RECEIPT_STATUS=""
    receipt="$(harn_release_receipt_path "${binary}")"
    if [[ ! -f "${receipt}" || -L "${receipt}" ]]; then
        BURIN_HARN_RELEASE_RECEIPT_STATUS="missing"
        return 1
    fi

    fields="$(jq -er '
      if .schemaVersion == 1
        and .kind == "harn-release-artifact"
        and (.purpose // "qualified") == "qualified"
        and (.version | type) == "string"
        and (.target | type) == "string"
        and (.target | length) > 0
        and (.archiveSha256 | type) == "string"
        and (.archiveSha256 | test("^[0-9a-f]{64}$"))
        and (.binarySha256 | type) == "string"
        and (.binarySha256 | test("^[0-9a-f]{64}$"))
        and (.fileIdentity | type) == "string"
        and (.fileIdentity | length) > 0
      then [.version, .archiveSha256, .binarySha256, .fileIdentity] | @tsv
      else error("invalid Harn release artifact receipt")
      end
    ' "${receipt}" 2>/dev/null)" || {
        BURIN_HARN_RELEASE_RECEIPT_STATUS="malformed"
        return 1
    }
    IFS=$'\t' read -r version archive_sha256 binary_sha256 recorded_identity <<< "${fields}"
    if [[ "${version}" == v* ]] || ! harn_normalize_version "${version}" >/dev/null; then
        BURIN_HARN_RELEASE_RECEIPT_STATUS="malformed"
        return 1
    fi
    if [[ "${version}" != "${expected_version}" ]]; then
        BURIN_HARN_RELEASE_RECEIPT_STATUS="version_mismatch:${version}"
        return 1
    fi

    current_identity="$(harn_release_artifact_file_identity "${binary}")" || {
        BURIN_HARN_RELEASE_RECEIPT_STATUS="identity_unavailable"
        return 1
    }
    if [[ "${current_identity}" == "${recorded_identity}" ]]; then
        BURIN_HARN_RELEASE_RECEIPT_STATUS="matches"
        return 0
    fi

    actual_sha256="$(harn_release_artifact_sha256 "${binary}")" || {
        BURIN_HARN_RELEASE_RECEIPT_STATUS="checksum_unavailable"
        return 1
    }
    if [[ "${actual_sha256}" != "${binary_sha256}" ]]; then
        BURIN_HARN_RELEASE_RECEIPT_STATUS="binary_mismatch"
        return 1
    fi

    # The verified bytes moved or their metadata changed. Preserve the receipt's
    # authoritative digest and refresh only its cheap identity cache. A
    # read-only installation remains valid and simply re-hashes next time.
    harn_release_receipt_refresh_identity "${receipt}" "${current_identity}" 2>/dev/null || true
    BURIN_HARN_RELEASE_RECEIPT_STATUS="matches"
    return 0
}
