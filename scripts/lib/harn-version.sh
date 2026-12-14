#!/bin/bash

# The one grammar for a Harn version, restated from `scripts/lib/harn-version.ts`
# (`HARN_VERSION_ERE_BODY`). `scripts/tests/test-harn-version-grammar.ts` holds
# this line byte-identical to that owner; read versions through the functions
# below rather than spelling another pattern.
HARN_VERSION_ERE_BODY='v?(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)(-(0|[1-9][0-9]*|[0-9]*[A-Za-z-][0-9A-Za-z-]*)(\.(0|[1-9][0-9]*|[0-9]*[A-Za-z-][0-9A-Za-z-]*))*)?(\+[0-9A-Za-z-]+(\.[0-9A-Za-z-]+)*)?'
HARN_VERSION_ERE="^${HARN_VERSION_ERE_BODY}\$"

# Normalize the public Harn CLI version shape to bare semantic version text.
# This is intentionally strict: an unreadable or surprising banner cannot be
# treated as compatible with a repository pin.
harn_normalize_version() {
    [[ "$1" =~ ${HARN_VERSION_ERE} ]] || return 1
    printf '%s\n' "${1#v}"
}

# Succeed only for a tag: the grammar with its `v` prefix, as `.harn-version`
# records it.
harn_version_is_tag() {
    [[ "$1" == v* ]] && harn_normalize_version "$1" >/dev/null
}

harn_binary_version() {
    local binary="$1"
    local banner
    local candidate
    [ -x "${binary}" ] || return 1
    banner="$("${binary}" -V 2>/dev/null | head -1 || true)"
    candidate="$(printf '%s\n' "${banner}" | sed -n 's/^harn[[:space:]][[:space:]]*\([^[:space:]]*\)[[:space:]]*$/\1/p')"
    [ -n "${candidate}" ] || return 1
    harn_normalize_version "${candidate}"
}

harn_binary_matches_version() {
    local binary="$1"
    local expected
    local actual
    expected="$(harn_normalize_version "$2")" || return 1
    actual="$(harn_binary_version "${binary}")" || return 1
    [ "${actual}" = "${expected}" ]
}

# An exact source pin may report the next development version while
# .harn-version remains the nearest published tag. Accept a newer numeric
# source version, or an exact semantic version; a -dev build of the same
# numeric version still precedes that release.
harn_source_version_at_or_after_tag() {
    local source_version tag_version
    source_version="$(harn_normalize_version "$1")" || return 1
    tag_version="$(harn_normalize_version "$2")" || return 1
    [ "${source_version}" = "${tag_version}" ] && return 0
    [[ "${tag_version}" =~ ^([0-9]+)\.([0-9]+)\.([0-9]+)$ ]] || return 1
    local tag_parts=("${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}" "${BASH_REMATCH[3]}")
    [[ "${source_version}" =~ ^([0-9]+)\.([0-9]+)\.([0-9]+)(-dev)?$ ]] || return 1
    local source_parts=("${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}" "${BASH_REMATCH[3]}")
    local index
    for index in 0 1 2; do
        if [ "${source_parts[$index]}" -gt "${tag_parts[$index]}" ]; then
            return 0
        fi
        if [ "${source_parts[$index]}" -lt "${tag_parts[$index]}" ]; then
            return 1
        fi
    done
    return 1
}
