#!/usr/bin/env bash
# shellcheck disable=SC2034 # The HARN_* variables are this sourced module's output interface.

# Owns one question: is this `harn` binary the runtime this checkout pins?
#
# `scripts/harnw` runs a binary only when the answer is `matches`, so every
# other surface that decides "the pinned runtime is installed" must ask here.
# Setup used to answer with `harn --version` alone and reported success over a
# runtime that harnw then refused and re-fetched, which fails with no network
# inside an agent sandbox (bc#9372).
#
# Call `harn_pin_load_expected <repo-root>` once, then `harn_pin_status <binary>`.

# shellcheck source=scripts/lib/harn-release-artifact.sh
. "$(dirname "${BASH_SOURCE[0]}")/harn-release-artifact.sh"
# shellcheck source=scripts/lib/harn-version.sh
. "$(dirname "${BASH_SOURCE[0]}")/harn-version.sh"

EXPECTED_VERSION=""
EXPECTED_SOURCE_REVISION=""
HARN_RECEIPT_VERSION=""
HARN_RECEIPT_SOURCE_REVISION=""

harn_pin_load_expected() {
  local root="$1"
  EXPECTED_VERSION=""
  EXPECTED_SOURCE_REVISION=""
  if [[ -f "${root}/.harn-version" ]]; then
    EXPECTED_VERSION="$(tr -d '[:space:]' < "${root}/.harn-version")"
    EXPECTED_VERSION="v${EXPECTED_VERSION#v}"
  fi
  if [[ -f "${root}/.harn-revision" ]]; then
    EXPECTED_SOURCE_REVISION="$(tr -d '[:space:]' < "${root}/.harn-revision" | tr '[:upper:]' '[:lower:]')"
  fi
}

load_harn_provenance() {
  local binary="$1"
  local receipt fields version revision
  HARN_RECEIPT_VERSION=""
  HARN_RECEIPT_SOURCE_REVISION=""

  receipt="$(env -u GH_TOKEN -u GITHUB_TOKEN "${binary}" version --json 2>/dev/null)" || return 1
  # The envelope version is a FLOOR, not an exact match. Harn bumps
  # `schemaVersion` when it adds envelope fields (0.10.123 emitted 1, 0.10.124
  # emits 2) while `.data.version` and `.data.source_revision` keep their shape.
  # Pinning `== 1` made every repin report `provenance_unavailable` — "this
  # checkout's frozen Harn install is broken" — for a runtime that was in fact
  # the verified release artifact. Nothing is weakened by the floor: every field
  # this function reads is asserted independently below, so an envelope that
  # renames or drops one still fails closed.
  fields="$(jq -er '
    if (.schemaVersion | type) == "number"
      and .schemaVersion >= 1
      and .ok == true
      and .error == null
      and (.warnings | type) == "array"
      and (.data | type) == "object"
      and (.data.version | type) == "string"
      and (.data.version | length) > 0
      and (
        .data.source_revision == null
        or (
          (.data.source_revision | type) == "string"
          and (.data.source_revision | test("^[0-9a-f]{40}$"))
        )
      )
    then [.data.version, (.data.source_revision // "")] | @tsv
    else error("invalid harn version receipt")
    end
  ' <<< "${receipt}" 2>/dev/null)" || return 1
  IFS=$'\t' read -r version revision <<< "${fields}"
  [[ -n "${version}" ]] || return 1

  HARN_RECEIPT_VERSION="v${version#v}"
  HARN_RECEIPT_SOURCE_REVISION="${revision}"
}

version_only_runtime_enabled() {
  case "${BURIN_HARN_ALLOW_VERSION_ONLY_RUNTIME:-0}" in
    1|true|TRUE|yes|YES) return 0 ;;
    *) return 1 ;;
  esac
}

source_revision_required() {
  [[ -n "${EXPECTED_SOURCE_REVISION}" ]] && ! version_only_runtime_enabled
}

pin_version_matches() {
  local found_version="$1"
  [[ -n "${EXPECTED_VERSION}" ]] || return 0
  if source_revision_required; then
    harn_source_version_at_or_after_tag "${found_version}" "${EXPECTED_VERSION}"
  else
    [[ "${found_version}" == "${EXPECTED_VERSION}" ]]
  fi
}

# A release-tag pin names bytes installed from a verified published archive,
# not merely a semantic version. The install receipt records that provenance,
# the installed-binary digest, and a cheap file identity; a moved file is
# re-hashed before admission. This catches accidental sidecar-less source-build
# substitution. Because the receipt is co-writable with the binary, it does not
# defend against an actor that replaces both. Exact source pins remain owned by
# Harn's structured embedded provenance.
release_artifact_required() {
  [[ -n "${EXPECTED_VERSION}" ]] || return 1
  [[ -z "${EXPECTED_SOURCE_REVISION}" ]] || return 1
  ! version_only_runtime_enabled || return 1
}

harn_pin_status() {
  local binary="$1"
  if [[ ! -e "${binary}" ]]; then
    printf 'missing'
    return 0
  fi
  if [[ ! -x "${binary}" ]]; then
    printf 'not_executable'
    return 0
  fi
  if release_artifact_required; then
    if ! harn_release_receipt_verify "${binary}" "${EXPECTED_VERSION}"; then
      printf 'release_artifact_%s' "${BURIN_HARN_RELEASE_RECEIPT_STATUS}"
      return 0
    fi
  fi
  if ! load_harn_provenance "${binary}"; then
    printf 'provenance_unavailable'
    return 0
  fi
  local found_version="${HARN_RECEIPT_VERSION}"
  if ! pin_version_matches "${found_version}"; then
    printf 'version_mismatch:%s' "${found_version:-unknown}"
    return 0
  fi
  if source_revision_required; then
    local found_revision="${HARN_RECEIPT_SOURCE_REVISION}"
    if [[ "${found_revision}" != "${EXPECTED_SOURCE_REVISION}" ]]; then
      printf 'revision_mismatch:%s' "${found_revision:-unknown}"
      return 0
    fi
  fi
  printf 'matches'
}

harn_pin_matches() {
  [[ "$(harn_pin_status "$1")" == "matches" ]]
}

# A repository launcher is not the runtime whose artifact is being verified.
harn_pin_matches_launcher() {
  local root="$1" binary="$2"
  harn_pin_load_expected "${root}"
  if [[ "${binary}" -ef "${root}/scripts/harnw" ]]; then
    binary="$("${binary}" runtime-path)" || return 1
  fi
  harn_pin_matches "${binary}"
}

# Shell and TypeScript acquisition consumers ask the same live identity owner.
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  if [[ "$#" -lt 2 || "$#" -gt 3 ]]; then
    echo "Usage: harn-pin-status.sh <binary> <version-tag> [source-revision]" >&2
    exit 64
  fi
  EXPECTED_VERSION="$2"
  EXPECTED_SOURCE_REVISION="$(printf '%s' "${3:-}" | tr '[:upper:]' '[:lower:]')"
  harn_version_is_tag "${EXPECTED_VERSION}" || exit 64
  if [[ -n "${EXPECTED_SOURCE_REVISION}" && ! "${EXPECTED_SOURCE_REVISION}" =~ ^[0-9a-f]{40}$ ]]; then
    exit 64
  fi
  verdict="$(harn_pin_status "$1")"
  printf '%s\n' "${verdict}"
  [[ "${verdict}" == matches ]]
fi
