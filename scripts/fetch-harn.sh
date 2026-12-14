#!/bin/bash
#
# Downloads the Harn runtime from a GitHub release and places the resulting
# multicall bundle in Sources/BurinCore/Resources/bin/ for bundling with the
# app: one regular `harn` binary plus relative `harn-dap`/`harn-lsp` symlinks.
#
# Supported host platforms: macOS arm64/x86_64, Linux x86_64/aarch64,
# and Windows x86_64 (Git Bash / MSYS2 / Cygwin). The archive sha256 is verified
# before extraction. A successful install records the archive
# verification provenance and installed-binary digest beside the binary so
# harnw can reject accidental same-version substitution without hashing the
# binary on every invocation. The co-writable receipt is not a trust boundary
# against an actor that can replace both files.
#
# Usage:
#   ./scripts/fetch-harn.sh [version]
#   ./scripts/fetch-harn.sh --local
#   ./scripts/fetch-harn.sh --from-installed
#   ./scripts/fetch-harn.sh --packages-only
#
# Examples:
#   ./scripts/fetch-harn.sh                 # reads repo-root .harn-version
#   ./scripts/fetch-harn.sh v0.5.2          # specific version
#   ./scripts/fetch-harn.sh --local         # build & copy from ~/projects/harn
#   ./scripts/fetch-harn.sh --from-installed  # copy `harn` from PATH (no cargo build)
#                                           # Fast env-setup path for Codex worktrees
#                                           # when the installed binaries are good enough.
#
# A missing release asset always fails, and the script refuses to install an
# archive without a verified sha256.
#
# When an upstream release is still uploading per-architecture archives, the
# aggregate release-assets.json manifest may lag behind the current platform's
# archive. BURIN_HARN_MANIFEST_DOWNLOAD_ATTEMPTS and
# BURIN_HARN_MANIFEST_DOWNLOAD_DELAY_SECONDS tune that manifest probe before the
# script falls back to GitHub's per-asset digest for the same sha256 check.
#
# BURIN_HARN_RELEASE_ASSET_CACHE=1 (default) stores SHA-verified release archives
# under ${BURIN_HARN_RELEASE_ASSET_CACHE_DIR:-${XDG_CACHE_HOME:-$HOME/.cache}/burin/harn-release-assets}.
# The cache is keyed by version, target triple, asset name, and sha256. It is
# never populated when the archive cannot be verified, and cache writes are
# lock-protected so concurrent self-hosted CI jobs share one download.
# Verified extractions also retain an exact runtime source under
# runtime-binaries/v1/<binary-sha256> in that cache. Worktrees clone/reflink it
# when supported and otherwise copy it, with independent inodes in either case.
# BURIN_HARN_RUNTIME_BINARY_CACHE_MAX_ENTRIES bounds retained runtime sources
# (default 4, positive integer). Disabling the asset cache disables both layers.
#
# BURIN_HARN_FETCH_UPDATE_PATH=1 also updates the first writable `harn` found on
# PATH, typically ~/.cargo/bin/harn. The default is repo-local only: `harnw`
# already selects Sources/BurinCore/Resources/bin/harn, and mutating a
# user-global shim from a temporary worktree can break another checkout pinned
# to a different Harn release.
#
# Explicit source-candidate rehearsals may set BURIN_HARN_RELEASE_PRODUCER_RUN
# and BURIN_HARN_RELEASE_PRODUCER_ATTEMPT after observer admission. Only that
# exact producer's completed archive and manifest jobs qualify; source-build
# fallback and global PATH updates are forbidden. Their receipts cannot satisfy
# a published-release pin.
#
# Version/source resolution (no-arg case):
#   1. Read `.harn-version` at the repo root. This is the Harn release version
#      Burin presents and ships.
#   2. If repo-root `.harn-revision` exists, build the bundled runtime from
#      that exact Harn git commit and record the commit next to the installed
#      binary. This is the source-of-truth escape hatch for CI branches that
#      need unreleased Harn stdlib/runtime APIs while `.harn-version` remains on
#      the latest release.

set -euo pipefail

REPO="burin-labs/harn"
DEST="Sources/BurinCore/Resources/bin"
LOCAL_HARN_REPO="${LOCAL_HARN_REPO:-${HOME}/projects/harn}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
# Relative bundle paths belong to this checkout, never to the caller's cwd.
cd "${REPO_ROOT}"
VERSION_FILE="${SCRIPT_DIR}/../.harn-version"
SOURCE_REVISION_FILE="${SCRIPT_DIR}/../.harn-revision"
# Bundled agent pipeline tree precompiled after a successful install (see
# finalize_fetch_harn / precompile_harn_tree). Absolute so the EXIT-trap
# step is independent of the caller's cwd.
PIPELINES_DIR="${REPO_ROOT}/Sources/BurinCore/Resources/pipelines"
SCRIPTS_HARN_LIB_DIR="${REPO_ROOT}/scripts/lib"
SCRIPTS_HARN_TESTS_DIR="${REPO_ROOT}/scripts/tests"
PIPELINES_PRECOMPILE_STAMP="${PIPELINES_DIR}/.precompile-stamp"
SCRIPTS_LIB_PRECOMPILE_STAMP="${SCRIPTS_HARN_LIB_DIR}/.precompile-stamp"
SCRIPTS_TESTS_PRECOMPILE_STAMP="${SCRIPTS_HARN_TESTS_DIR}/.precompile-stamp"
# Every root, unless a consumer names fewer. The default is the full set so
# that forgetting to set this is slow, never wrong.
#
# VALIDATED HERE, BEFORE ANYTHING IS DOWNLOADED, because the failure this
# guards is silent: a consumer that asks for two roots, misspells one, and
# compiles all three is simply slower for the rest of its life with nothing in
# any log saying why. Refusing at parse time also means the refusal does not
# depend on getting far enough to precompile.
BURIN_HARN_PRECOMPILE_ROOTS="${BURIN_HARN_PRECOMPILE_ROOTS:-pipelines,scripts-lib,scripts-tests}"
# shellcheck source=scripts/lib/harn-precompile-roots.sh
. "${SCRIPT_DIR}/lib/harn-precompile-roots.sh"
harn_precompile_select_roots "${BURIN_HARN_PRECOMPILE_ROOTS}" || exit $?
SELECTED_PRECOMPILE_ROOTS=("${BURIN_HARN_PRECOMPILE_SELECTED_ROOTS[@]}")
RUNTIME_PACKAGE_STATE_DIR="${REPO_ROOT}/Sources/BurinCore/Resources/harn-package-state"
CLEANUP_PATHS=()
# Persistent source targets this script holds. Recorded here because the
# selector runs in a command substitution and cannot record them itself.
HARN_HELD_SOURCE_TARGETS=()
HARN_PACKAGES_INSTALLED=0

# shellcheck source=scripts/harn-bundle-layout.sh
. "${SCRIPT_DIR}/harn-bundle-layout.sh"
# shellcheck source=scripts/lib/harn-release-asset-cache.sh
. "${SCRIPT_DIR}/lib/harn-release-asset-cache.sh"
# shellcheck source=scripts/lib/fetch-harn-space.sh
. "${SCRIPT_DIR}/lib/fetch-harn-space.sh"
# shellcheck source=scripts/lib/harn-version.sh
. "${SCRIPT_DIR}/lib/harn-version.sh"
# shellcheck source=scripts/lib/harn-packages.sh
. "${SCRIPT_DIR}/lib/harn-packages.sh"
# shellcheck source=scripts/lib/precompile-pipelines.sh
. "${SCRIPT_DIR}/lib/precompile-pipelines.sh"
# shellcheck source=scripts/lib/harn-release-artifact.sh
. "${SCRIPT_DIR}/lib/harn-release-artifact.sh"
# shellcheck source=scripts/lib/harn-source-build.sh
. "${SCRIPT_DIR}/lib/harn-source-build.sh"
# shellcheck source=scripts/lib/harn-pin-status.sh
. "${SCRIPT_DIR}/lib/harn-pin-status.sh"

register_cleanup_path() {
    CLEANUP_PATHS+=("$1")
}

cleanup_fetch_harn() {
    local path
    # A persistent source target is held for the life of this build so a
    # sibling's prune cannot delete it mid-compile. Give it back on the way out.
    #
    # BY PATH, not through the helper's own registry. The selector is called
    # inside a command substitution, which runs it in a subshell, so the array
    # it appends to never reaches this shell. Releasing by the path this script
    # actually used is the only release that can work from here; the registry
    # call stays for callers that select without a subshell.
    for path in "${HARN_HELD_SOURCE_TARGETS[@]+"${HARN_HELD_SOURCE_TARGETS[@]}"}"; do
        harn_release_source_target "${path}"
    done
    HARN_HELD_SOURCE_TARGETS=()
    harn_release_source_targets
    # macOS still ships bash 3.2, where an initialized-but-empty array can
    # still trip `set -u` when expanded as "${array[@]}" from an EXIT trap.
    for path in "${CLEANUP_PATHS[@]+"${CLEANUP_PATHS[@]}"}"; do
        rm -rf "${path}"
    done
}

install_harn_packages() {
    if [ "${HARN_PACKAGES_INSTALLED}" -eq 1 ]; then
        return 0
    fi
    harn_install_locked_packages \
        "${REPO_ROOT}" \
        "${REPO_ROOT}/${DEST}/harn${EXE_SUFFIX}" || return $?
    harn_project_locked_package_generation \
        "${REPO_ROOT}" \
        "${RUNTIME_PACKAGE_STATE_DIR}" \
        "${REPO_ROOT}/${DEST}/harn${EXE_SUFFIX}" || return $?
    HARN_PACKAGES_INSTALLED=1
}

# Run cleanup on every exit; precompile product pipelines and eval/tooling
# scripts only after a successful install so a failed download never compiles
# against a stale binary. Both roots share one skip/stamp/degrade owner.
finalize_fetch_harn() {
    local status=$?
    local packages_s=0 precompile_s=0 phase_start
    local selected context context_path
    local -a selected_roots pipeline_roots script_roots context_roots
    cleanup_fetch_harn
    if [ "${status}" -eq 0 ] && [ "${USE_SOURCE_REVISION:-0}" -eq 1 ]; then
        EXPECTED_VERSION="${REQUESTED_VERSION}"
        local identity_status
        identity_status="$(harn_pin_status "${REPO_ROOT}/${DEST}/harn${EXE_SUFFIX}")"
        if [ "${identity_status}" != matches ]; then
            echo "Source-pinned Harn identity refused before package installation or precompile: ${identity_status}" >&2
            status=1
        fi
    fi
    if [ "${status}" -eq 0 ]; then
        phase_start=$SECONDS
        install_harn_packages || status=$?
        packages_s=$((SECONDS - phase_start))
    fi
    if [ "${status}" -eq 0 ]; then
        phase_start=$SECONDS
        # WHICH ROOTS, NOT WHETHER TO COMPILE. A consumer that never runs this
        # repository's Harn test suite pays four minutes of processor time
        # compiling it, on a runner with two cores, before it can start. The
        # contexts below are the selected roots' dependency closure. The same
        # shared projection owns the Actions key, so an unrelated tree neither
        # invalidates the cache nor changes the restored stamps' identity.
        selected_roots=()
        pipeline_roots=()
        script_roots=()
        for selected in "${SELECTED_PRECOMPILE_ROOTS[@]}"; do
            case "${selected}" in
                pipelines)
                    selected_roots+=("${PIPELINES_DIR}" "${PIPELINES_PRECOMPILE_STAMP}")
                    pipeline_roots+=("${PIPELINES_DIR}" "${PIPELINES_PRECOMPILE_STAMP}")
                    ;;
                scripts-lib)
                    selected_roots+=("${SCRIPTS_HARN_LIB_DIR}" "${SCRIPTS_LIB_PRECOMPILE_STAMP}")
                    script_roots+=("${SCRIPTS_HARN_LIB_DIR}" "${SCRIPTS_LIB_PRECOMPILE_STAMP}")
                    ;;
                scripts-tests)
                    selected_roots+=("${SCRIPTS_HARN_TESTS_DIR}" "${SCRIPTS_TESTS_PRECOMPILE_STAMP}")
                    script_roots+=("${SCRIPTS_HARN_TESTS_DIR}" "${SCRIPTS_TESTS_PRECOMPILE_STAMP}")
                    ;;
            esac
        done
        # The pipelines root imports nothing outside the pipelines tree, but a
        # selection that includes a scripts root gives every root the scripts
        # closure as context. One edit under scripts/ then recompiled and
        # revalidated all 654 pipeline modules: 315 s of a 397 s prewarm on a
        # three-core runner (#10065). Compile the pipelines root on its own,
        # with its own closure, beside the scripts roots, so its stamp stays
        # current until a pipeline itself changes. Split the worker budget only
        # when both closures need compilation. A current pipeline stamp must
        # not reserve a worker while the two script roots run serially.
        # A one-worker budget executes the same closures serially. Dependency
        # identity must not change with available capacity or selection order.
        if [ "${#pipeline_roots[@]}" -gt 0 ] && [ "${#script_roots[@]}" -gt 0 ]; then
            local budget pipeline_share scripts_share
            budget="$(harn_precompile_worker_budget)"
            if [ "${budget}" -ge 2 ] \
                && ! precompile_selected_roots --check-current "${pipeline_roots[@]}" \
                && ! precompile_selected_roots --check-current "${script_roots[@]}"; then
                pipeline_share=$(( budget / ${#SELECTED_PRECOMPILE_ROOTS[@]} ))
                [ "${pipeline_share}" -ge 1 ] || pipeline_share=1
                scripts_share=$(( budget - pipeline_share ))
                BURIN_HARN_PRECOMPILE_CONCURRENCY="${pipeline_share}" \
                    precompile_selected_roots "${pipeline_roots[@]}" &
                local pipelines_worker=$!
                BURIN_HARN_PRECOMPILE_CONCURRENCY="${scripts_share}" \
                    precompile_selected_roots "${script_roots[@]}" || true
                wait "${pipelines_worker}" || true
            else
                precompile_selected_roots "${pipeline_roots[@]}" || true
                precompile_selected_roots "${script_roots[@]}" || true
            fi
        else
            precompile_selected_roots "${selected_roots[@]}" || true
        fi
        precompile_s=$((SECONDS - phase_start))
    fi
    echo "fetch-harn phases: packages=${packages_s}s precompile=${precompile_s}s total=${SECONDS}s"
    if [ -n "${BURIN_HARN_SETUP_RECEIPT:-}" ]; then
        printf 'packages_s=%s\nprecompile_s=%s\ntotal_s=%s\n' \
            "${packages_s}" "${precompile_s}" "${SECONDS}" \
            > "${BURIN_HARN_SETUP_RECEIPT}"
    fi
    trap - EXIT
    exit "${status}"
}
trap finalize_fetch_harn EXIT

# Precompile source/stamp pairs with the dependency closure of exactly those
# roots, from the shared root registry. When both a pipelines call and a
# scripts call run at once, each takes its share of the worker budget: one
# compile job per selected root, as a single call over every root would.
precompile_selected_roots() {
    local roots=() root_names=() context context_path check_current=0
    local -a context_roots=()
    if [ "${1:-}" = --check-current ]; then
        check_current=1
        shift
    fi
    while [ "$#" -gt 0 ]; do
        roots+=("$1" "$2")
        case "$1" in
            "${PIPELINES_DIR}") root_names+=(pipelines) ;;
            "${SCRIPTS_HARN_LIB_DIR}") root_names+=(scripts-lib) ;;
            "${SCRIPTS_HARN_TESTS_DIR}") root_names+=(scripts-tests) ;;
            *) echo "precompile_selected_roots: unknown root $1" >&2; return 2 ;;
        esac
        shift 2
    done
    if [ "${check_current}" -eq 1 ]; then
        harn_precompile_requested || return 0
        harn_precompile_selection_current \
            "${REPO_ROOT}" "${REPO_ROOT}/${DEST}/harn${EXE_SUFFIX}" \
            "$(IFS=,; echo "${root_names[*]}")" "${roots[@]}"
        return $?
    fi
    (
        harn_precompile_select_roots "$(IFS=,; echo "${root_names[*]}")" || exit $?
        for context in "${BURIN_HARN_PRECOMPILE_CONTEXT_ROOTS[@]}"; do
            context_path="$(harn_precompile_root_source_path "${context}")" || exit 1
            context_roots+=(--context "${REPO_ROOT}/${context_path}")
        done
        precompile_harn_trees \
            "${REPO_ROOT}/${DEST}/harn${EXE_SUFFIX}" \
            --workspace-root "${REPO_ROOT}" \
            --context "${REPO_ROOT}/harn.toml" \
            --context "${REPO_ROOT}/harn.lock" \
            ${context_roots[@]+"${context_roots[@]}"} \
            -- \
            "${roots[@]}"
    )
}

path_update_enabled() {
    case "${BURIN_HARN_FETCH_UPDATE_PATH:-}" in
        1|true|TRUE|yes|YES) return 0 ;;
        *) return 1 ;;
    esac
}

version_only_runtime_enabled() {
    case "${BURIN_HARN_ALLOW_VERSION_ONLY_RUNTIME:-}" in
        1|true|TRUE|yes|YES) return 0 ;;
        *) return 1 ;;
    esac
}

# A hook may fetch an already-built, attested release asset but must never
# install Rust packages from source. Keep the policy at every compilation
# entrypoint so nested fetches cannot escape it.
harn_source_builds_allowed() {
    local default_allow=1
    [ "${HOST_OS}" != Darwin ] || default_allow=0
    case "${BURIN_HARN_FETCH_ALLOW_BUILD:-${default_allow}}" in
        0|false|FALSE|no|NO) return 1 ;;
        *) return 0 ;;
    esac
}

positive_integer_or_die() {
    local name="$1"
    local value="$2"
    case "${value}" in
        ""|*[!0-9]*|0)
            echo "${name} must be a positive integer, got '${value}'" >&2
            exit 1
            ;;
        *)
            printf '%s\n' "${value}"
            ;;
    esac
}

curl_config_escape() {
    sed 's/\\/\\\\/g; s/"/\\"/g' <<<"$1"
}

FETCH_CURL_AUTH_CONFIG=""

# Allocate in the owning shell so its EXIT cleanup retains the path. Readers
# run in command substitutions and must not allocate another credential file.
initialize_curl_auth_config() {
    local token="${GITHUB_TOKEN:-${GH_TOKEN:-}}"
    [ -n "${token}" ] || return 0
    local auth_header_prefix="Authorization:"" token "
    local config_path
    if ! config_path="$(mktemp "${TMPDIR:-/tmp}/burin-fetch-harn-curl.XXXXXX" 2>&1)"; then
        fetch_harn_abort_if_no_space "${config_path}"
        echo "fetch-harn: could not create curl config: ${config_path}" >&2
        return 1
    fi
    register_cleanup_path "${config_path}"
    chmod 600 "${config_path}" || return 1
    printf 'header = "%s%s"\n' "${auth_header_prefix}" "$(curl_config_escape "${token}")" > "${config_path}" || return 1
    FETCH_CURL_AUTH_CONFIG="${config_path}"
}

curl_auth_config_path() {
    [ -n "${FETCH_CURL_AUTH_CONFIG}" ] || return 1
    printf '%s\n' "${FETCH_CURL_AUTH_CONFIG}"
}

# Bound GET retries for transport failures and transient HTTP server errors.
# Curl's structured final status distinguishes gateway failures from permanent
# HTTP refusals. Callers verify digest and identity once after the transfer.
curl_retry() {
    local attempts="${BURIN_HARN_CURL_ATTEMPTS:-6}" delay="${BURIN_HARN_CURL_RETRY_DELAY_SECONDS:-2}"
    local attempt=1 status body to_file=0 arg http_code reason
    local http_marker=$'\n__BURIN_CURL_HTTP_STATUS__='
    for arg in "$@"; do
        [ "${arg}" = "-o" ] && to_file=1
    done
    while :; do
        status=0
        http_code=""
        # Buffer stdout so a failed attempt never leaks a partial body. The
        # trailer also works with -o, where curl writes the body to a file.
        body="$(curl --connect-timeout 15 --write-out "${http_marker}%{http_code}" "$@")" || status=$?
        if [[ "${body}" =~ ${http_marker}([0-9]{3})$ ]]; then
            http_code="${BASH_REMATCH[1]}"
            body="${body%${http_marker}${http_code}}"
        fi
        if [ "${status}" -eq 0 ]; then
            [ "${to_file}" -eq 1 ] || printf '%s\n' "${body}"
            return 0
        fi
        reason="transport failure (exit ${status}"
        # A definitive client error is final whatever exit code curl reports
        # for it (HTTP/2 surfaces a 404 as exit 56, not 22).
        case "${http_code}" in
            408|429) ;;
            4[0-9][0-9]) return "${status}" ;;
        esac
        case "${status}" in
            5|6|7|18|28|35|52|55|56) ;;
            22)
                case "${http_code}" in
                    500|502|503|504) reason="HTTP failure (${http_code}" ;;
                    *) return "${status}" ;;
                esac ;;
            *) return "${status}" ;;
        esac
        [ "${attempt}" -lt "${attempts}" ] || return "${status}"
        echo "curl ${reason}, attempt ${attempt}/${attempts}); retrying in ${delay}s..." >&2
        sleep "${delay}"
        delay=$((delay * 2 > 30 ? 30 : delay * 2))
        attempt=$((attempt + 1))
    done
}

initialize_curl_auth_config || exit $?

# Make a freshly-placed harn binary launchable without macOS Gatekeeper
# showing a multi-second "Verifying 'harn'..." popup on first use. The
# release tarball case ships Developer-ID-signed + notarized binaries,
# but `cargo install` (used by the source-revision build), `--local`, and
# `--from-installed` produce unsigned binaries, and any path-wise `cp`
# may still leave a `com.apple.quarantine` xattr from the download. The
# helper:
#   1. Strips com.apple.quarantine (no-op when absent).
#   2. If the binary is already signed (release tarball), leaves the
#      existing signature in place so notarization stays valid.
#      Otherwise applies an ad-hoc signature so the binary launches
#      without the verification popup.
#   3. Executes it once, here, to pay the first-run assessment.
#
# Step 3 exists because steps 1 and 2 are NOT sufficient, which the original
# version of this helper assumed they were. A correctly Developer-ID-signed,
# notarized, unquarantined harn still pays a multi-second Gatekeeper
# assessment the first time each NEW COPY is executed. Measured on
# 2026-08-17, release binary, valid `Developer ID Application: Burin Labs,
# LLC` signature with hardened runtime and `com.apple.quarantine` absent:
#
#     fresh copy, first exec:  real 2.14s   user 0.00s   sys 0.01s
#     same file, second exec:  real 0.01s   user 0.00s   sys 0.00s
#
# Nearly all of that 2.14s is spent outside the process, waiting on
# syspolicyd. The trigger is a newly written executable (the copy carries
# `com.apple.provenance`, and no `com.apple.quarantine` at all), so
# stripping quarantine cannot help and signing state is not the variable.
#
# The assessment is unavoidable, but WHERE it lands is a choice. Left alone
# it ambushes whatever command first runs harn, which on a developer laptop
# is a "Verifying 'harn'..." popup in the middle of unrelated work. Paying it
# here folds it into a fetch that is already slow and already expected to be.
#
# Deliberately tolerant: a warm-up that fails must never fail a fetch, since
# it is a latency optimization and nothing more.
#
# No-op on non-Darwin so Linux/CI behavior is unchanged.
ensure_macos_codesigned() {
    local path="$1"
    [ "$(uname)" = "Darwin" ] || return 0
    [ -f "${path}" ] || return 0
    xattr -d com.apple.quarantine "${path}" 2>/dev/null || true
    if ! codesign --verify "${path}" >/dev/null 2>&1; then
        codesign --force --sign - "${path}" 2>/dev/null || true
    fi
    [ -x "${path}" ] || return 0
    "${path}" --version >/dev/null 2>&1 || true
}

ARG_PROVIDED=0
if [ $# -ge 1 ] && [ -n "${1}" ]; then
    ARG_PROVIDED=1
    REQUESTED_VERSION="$1"
elif [ -f "${VERSION_FILE}" ]; then
    REQUESTED_VERSION="$(tr -d '[:space:]' < "${VERSION_FILE}")"
    if [ -z "${REQUESTED_VERSION}" ]; then
        echo "${VERSION_FILE} is empty; cannot resolve harn version" >&2
        exit 1
    fi
else
    echo "${VERSION_FILE} is missing; pass a Harn release version" >&2
    exit 1
fi

EXPECTED_SOURCE_REVISION=""
if [ -f "${SOURCE_REVISION_FILE}" ]; then
    EXPECTED_SOURCE_REVISION="$(tr -d '[:space:]' < "${SOURCE_REVISION_FILE}")"
    if [ -z "${EXPECTED_SOURCE_REVISION}" ]; then
        echo "${SOURCE_REVISION_FILE} is empty; remove it or pin a 40-character Harn commit" >&2
        exit 1
    fi
    if ! printf '%s\n' "${EXPECTED_SOURCE_REVISION}" | grep -Eq '^[0-9a-fA-F]{40}$'; then
        echo "${SOURCE_REVISION_FILE} must contain exactly one 40-character Harn commit, got '${EXPECTED_SOURCE_REVISION}'" >&2
        exit 1
    fi
    EXPECTED_SOURCE_REVISION="$(printf '%s\n' "${EXPECTED_SOURCE_REVISION}" | tr '[:upper:]' '[:lower:]')"
fi

USE_SOURCE_REVISION=0
if [ "${ARG_PROVIDED}" -eq 0 ] && [ -n "${EXPECTED_SOURCE_REVISION}" ]; then
    USE_SOURCE_REVISION=1
fi

CANDIDATE_REHEARSAL=0
# `--packages-only` installs no Harn binary, so it has no archive to qualify. The
# rehearsal's earlier fetch already did, and the same job environment reaches here.
if [ "${REQUESTED_VERSION}" != "--packages-only" ] \
    && [ -n "${BURIN_HARN_RELEASE_PRODUCER_RUN:-}${BURIN_HARN_RELEASE_PRODUCER_ATTEMPT:-}" ]; then
    [[ "${BURIN_HARN_RELEASE_PRODUCER_RUN:-}" =~ ^[1-9][0-9]*$ ]] \
        && [[ "${BURIN_HARN_RELEASE_PRODUCER_ATTEMPT:-}" =~ ^[1-9][0-9]*$ ]] \
        && [ "${USE_SOURCE_REVISION}" -eq 1 ] \
        && [ -z "${BURIN_HARN_PULL_REQUEST_CLI_RUN:-}" ] || {
        echo "Candidate rehearsal requires an exact source pin and producer run/attempt; it cannot install a PR CLI." >&2
        exit 2
    }
    CANDIDATE_REHEARSAL=1
fi

# Detect host platform up front so the source-build modes (--local,
# --from-installed) also pick up the `.exe` suffix on Windows. Git Bash
# / MSYS / Cygwin under Windows uname as MINGW64_NT-*, MSYS_NT-*, or
# CYGWIN_NT-*, so we wildcard the OS prefix and pick the Windows MSVC
# triple for the matching arch.
HOST_OS="$(uname -s)"
HOST_ARCH="$(uname -m)"
case "${HOST_OS}-${HOST_ARCH}" in
    Darwin-arm64)             ARCH="aarch64-apple-darwin" ;;
    Darwin-x86_64)            ARCH="x86_64-apple-darwin" ;;
    Linux-x86_64)             ARCH="x86_64-unknown-linux-gnu" ;;
    Linux-aarch64)            ARCH="aarch64-unknown-linux-gnu" ;;
    MINGW64_NT*-x86_64 | \
    MSYS_NT*-x86_64    | \
    CYGWIN_NT*-x86_64)        ARCH="x86_64-pc-windows-msvc" ;;
    *) echo "Unsupported platform: ${HOST_OS}-${HOST_ARCH}" && exit 1 ;;
esac

case "${ARCH}" in
    *-pc-windows-msvc) EXE_SUFFIX=".exe" ;;
    *)                 EXE_SUFFIX="" ;;
esac

if [ "${REQUESTED_VERSION}" = "--packages-only" ]; then
    install_harn_packages
    exit 0
fi
case "${ARCH}" in
    *-pc-windows-msvc) ASSET="harn-${ARCH}.zip" ;;
    *) ASSET="harn-${ARCH}.tar.xz" ;;
esac
CANDIDATE_ASSET="${ASSET}"
MANIFEST_NAME="release-assets.json"
BUNDLE_SOURCE_REVISION_FILE="${DEST}/.harn-source-revision"
BUNDLE_HARN="${DEST}/harn${EXE_SUFFIX}"

installed_source_revision() {
    [ -f "${BUNDLE_SOURCE_REVISION_FILE}" ] || return 0
    tr -d '[:space:]' < "${BUNDLE_SOURCE_REVISION_FILE}"
}

write_bundle_source_revision() {
    local revision="$1"
    mkdir -p "${DEST}"
    printf '%s\n' "${revision}" > "${BUNDLE_SOURCE_REVISION_FILE}"
}

clear_bundle_source_revision() {
    rm -f "${BUNDLE_SOURCE_REVISION_FILE}"
}

clear_bundle_release_receipt() {
    harn_release_receipt_clear "${BUNDLE_HARN}"
}

install_path_harn_bundle_from_file() {
    local source_file=""
    local source_revision=""
    local verify_codesign=0
    local log_prefix=""
    local release_version=""
    local release_archive_sha256=""
    local path_bin
    local path_bin_dir

    while [ "$#" -gt 0 ]; do
        case "$1" in
            --source-file)
                [ "$#" -ge 2 ] || { echo "--source-file requires a path" >&2; return 2; }
                source_file="$2"
                shift 2
                ;;
            --source-revision)
                [ "$#" -ge 2 ] || { echo "--source-revision requires a revision" >&2; return 2; }
                source_revision="$2"
                shift 2
                ;;
            --verify-codesign)
                verify_codesign=1
                shift
                ;;
            --log-prefix)
                [ "$#" -ge 2 ] || { echo "--log-prefix requires a value" >&2; return 2; }
                log_prefix="$2"
                shift 2
                ;;
            --release-version)
                [ "$#" -ge 2 ] || { echo "--release-version requires a version" >&2; return 2; }
                release_version="$2"
                shift 2
                ;;
            --release-archive-sha256)
                [ "$#" -ge 2 ] || { echo "--release-archive-sha256 requires a digest" >&2; return 2; }
                release_archive_sha256="$2"
                shift 2
                ;;
            *)
                echo "Unknown PATH-install option: $1" >&2
                return 2
                ;;
        esac
    done

    [ -n "${source_file}" ] || { echo "--source-file is required" >&2; return 2; }
    if [ -n "${source_revision}" ] \
        && { [ -n "${release_version}" ] || [ -n "${release_archive_sha256}" ]; }; then
        echo "Source and verified-release identities are mutually exclusive" >&2
        return 2
    fi
    if { [ -n "${release_version}" ] && [ -z "${release_archive_sha256}" ]; } \
        || { [ -z "${release_version}" ] && [ -n "${release_archive_sha256}" ]; }; then
        echo "Verified-release PATH installs require both version and archive digest" >&2
        return 2
    fi

    path_update_enabled || return 0
    path_bin="$(command -v "harn${EXE_SUFFIX}" 2>/dev/null || true)"
    [ -n "${path_bin}" ] || return 0
    path_bin_dir="$(dirname "${path_bin}")"
    if [ ! -w "${path_bin}" ] && [ ! -w "${path_bin_dir}" ]; then
        echo "Skipping PATH update: ${path_bin} is not writable" >&2
        return 0
    fi
    if [ ! -f "${source_file}" ]; then
        echo "Skipping PATH update: source binary ${source_file} is missing" >&2
        return 1
    fi

    harn_bundle_install_multicall_from_file "${source_file}" "${path_bin_dir}" "${EXE_SUFFIX}"
    harn_release_receipt_clear "${path_bin_dir}/harn${EXE_SUFFIX}"
    if [ -n "${source_revision}" ]; then
        printf '%s\n' "${source_revision}" > "${path_bin_dir}/.harn-source-revision"
    else
        rm -f "${path_bin_dir}/.harn-source-revision"
    fi
    if [ "${verify_codesign}" -eq 1 ]; then
        ensure_macos_codesigned "${path_bin_dir}/harn${EXE_SUFFIX}"
    fi
    if [ -n "${release_version}" ] && [ -n "${release_archive_sha256}" ]; then
        harn_release_receipt_write_verified \
            "${path_bin_dir}/harn${EXE_SUFFIX}" \
            "${release_version}" \
            "${ARCH}" \
            "${release_archive_sha256}"
    fi
    echo "${log_prefix}Updated ${path_bin_dir}/harn${EXE_SUFFIX}"
    echo "${log_prefix}Linked ${path_bin_dir}/harn-dap${EXE_SUFFIX} -> harn${EXE_SUFFIX}"
    echo "${log_prefix}Linked ${path_bin_dir}/harn-lsp${EXE_SUFFIX} -> harn${EXE_SUFFIX}"
}

# Use one version rule for a fresh installation and its later cache hit.
installed_version_satisfies_pin() {
    if [ "${USE_SOURCE_REVISION}" -eq 1 ]; then
        harn_source_version_at_or_after_tag "$1" "${REQUESTED_VERSION}"
    else
        [ "${1#v}" = "${REQUESTED_VERSION#v}" ]
    fi
}

# Fast path: if a `harn` binary is already at the destination AND its
# live identity satisfies the source pin or its verified release receipt matches,
# skip the entire fetch/build +
# verify dance. Saves 20-30s per CI run on Cross-surface acceptance, Swift
# build, and any other lane that calls this script. Honors `BURIN_HARN_FETCH_FORCE=1`
# to bypass when the user wants a guaranteed refresh (e.g. after a stale-cache
# hiccup).
fast_path_skip_if_pinned_runtime_matches() {
    [ "${CANDIDATE_REHEARSAL}" -eq 0 ] || return 0
    case "${BURIN_HARN_FETCH_FORCE:-}" in
        1|true|TRUE|yes|YES) return 0 ;;
    esac
    case "${REQUESTED_VERSION}" in
        --local|--from-installed) return 0 ;;
    esac
    local installed_bin="${DEST}/harn${EXE_SUFFIX}"
    [ -x "${installed_bin}" ] || return 0
    [ -f "${installed_bin}" ] || return 0
    [ ! -L "${installed_bin}" ] || return 0
    # Check restored bytes against their install receipt before any binary
    # invocation. This catches stale or accidentally substituted cache entries;
    # the co-restored receipt is not a hostile-cache authenticity boundary.
    # Source pins require the executable's embedded identity. A detachable
    # source stamp does not establish which runtime these bytes execute.
    if [ "${USE_SOURCE_REVISION}" -eq 1 ]; then
        if [ -f "$(harn_release_receipt_path "${installed_bin}")" ] \
            && [ "$(jq -r '.purpose // "qualified"' "$(harn_release_receipt_path "${installed_bin}")")" = candidate_rehearsal ]; then
            return 0
        fi
        EXPECTED_VERSION="${REQUESTED_VERSION}"
        [ "$(harn_pin_status "${installed_bin}")" = matches ] || return 0
    elif ! version_only_runtime_enabled; then
        harn_release_receipt_verify "${installed_bin}" "${REQUESTED_VERSION}" || return 0
    fi

    harn_bundle_assert_multicall_bin_layout "${DEST}" "${EXE_SUFFIX}" "0" >/dev/null 2>&1 || return 0
    harn_bundle_smoke_multicall_dispatch "${DEST}" "${EXE_SUFFIX}" >/dev/null 2>&1 || return 0
    if [ "${USE_SOURCE_REVISION}" -eq 1 ]; then
        write_bundle_source_revision "${EXPECTED_SOURCE_REVISION}"
        echo "harn ${REQUESTED_VERSION}@${EXPECTED_SOURCE_REVISION} already installed at ${installed_bin} — skipping fetch"
        exit 0
    fi
    local actual
    actual="$("${installed_bin}" --version 2>/dev/null | awk 'NR==1 {print $NF}')" || return 0
    [ -n "${actual}" ] || return 0
    if installed_version_satisfies_pin "${actual}"; then
        if ! version_only_runtime_enabled; then
            clear_bundle_source_revision
        fi
        echo "harn ${REQUESTED_VERSION} already installed at ${installed_bin} — skipping fetch"
        exit 0
    fi
    return 0
}
fast_path_skip_if_pinned_runtime_matches

# --from-installed: skip the cargo build entirely and copy the binaries
# already on PATH (typically ~/.cargo/bin/harn from a previous
# `cargo install` or a prior `--local` run). This is the fast env-setup
# path when PATH already contains the exact repository-pinned release.
if [ "${REQUESTED_VERSION}" = "--from-installed" ]; then
    if ! version_only_runtime_enabled; then
        echo "--from-installed has no verified release or source identity; set BURIN_HARN_ALLOW_VERSION_ONLY_RUNTIME=1 for this explicit local-development escape." >&2
        exit 1
    fi
    if [ -n "${EXPECTED_SOURCE_REVISION}" ]; then
        echo "  Using an explicit version-only runtime projection; product lanes still require ${EXPECTED_SOURCE_REVISION}."
    fi
    mkdir -p "${DEST}"
    src="$(command -v "harn${EXE_SUFFIX}" 2>/dev/null || true)"
    if [ -z "${src}" ] || [ ! -f "${src}" ]; then
        echo "--from-installed requires harn${EXE_SUFFIX} on PATH" >&2
        if [ -f "${VERSION_FILE}" ]; then
            echo "Install one first with: cargo install harn-cli --version \"$(sed 's/^v//' "${VERSION_FILE}")\" --locked" >&2
        else
            echo "Install one first with: cargo install harn-cli --locked" >&2
        fi
        exit 1
    fi
    if [ ! -f "${VERSION_FILE}" ]; then
        echo "--from-installed requires ${VERSION_FILE} so PATH reuse cannot bypass the repository pin." >&2
        exit 1
    fi
    expected_version="$(tr -d '[:space:]' < "${VERSION_FILE}")"
    normalized_expected="$(harn_normalize_version "${expected_version}")" || {
        echo "${VERSION_FILE} must contain a semantic Harn version, got '${expected_version:-<empty>}'" >&2
        exit 1
    }
    installed_version="$(harn_binary_version "${src}")" || {
        echo "--from-installed could not read a valid 'harn X.Y.Z' version from ${src}; fetching the pinned release is required." >&2
        exit 1
    }
    if [ "${installed_version}" != "${normalized_expected}" ]; then
        echo "--from-installed found Harn ${installed_version} at ${src}, but this checkout requires ${normalized_expected}." >&2
        echo "Run ./scripts/fetch-harn.sh to install the pinned release." >&2
        exit 1
    fi
    harn_bundle_install_multicall_from_file "${src}" "${DEST}" "${EXE_SUFFIX}"
    clear_bundle_source_revision
    clear_bundle_release_receipt
    ensure_macos_codesigned "${DEST}/harn${EXE_SUFFIX}"
    harn_bundle_smoke_multicall_dispatch "${DEST}" "${EXE_SUFFIX}"
    echo "  Copied harn${EXE_SUFFIX} from ${src} ($(du -h "${DEST}/harn${EXE_SUFFIX}" | cut -f1))"
    echo "  Linked harn-dap${EXE_SUFFIX} -> harn${EXE_SUFFIX}"
    echo "  Linked harn-lsp${EXE_SUFFIX} -> harn${EXE_SUFFIX}"
    installed_version="$("${DEST}/harn${EXE_SUFFIX}" -V 2>/dev/null | head -1 || true)"
    if [ -n "${installed_version}" ]; then
        echo "Done (from-installed). ${installed_version}. Binaries in ${DEST}/"
    else
        echo "Done (from-installed). Binaries in ${DEST}/"
    fi
    ls -lh "${DEST}/"
    exit 0
fi

# --local: build from the local harn repo and copy binaries directly.
if [ "${REQUESTED_VERSION}" = "--local" ]; then
    if ! harn_source_builds_allowed; then
        echo "fetch-harn: local Harn builds are disabled by BURIN_HARN_FETCH_ALLOW_BUILD=0." >&2
        exit 3
    fi
    if [ ! -d "${LOCAL_HARN_REPO}" ]; then
        echo "Local harn repo not found at ${LOCAL_HARN_REPO}" >&2
        exit 1
    fi
    LOCAL_SOURCE_REVISION="$(git -C "${LOCAL_HARN_REPO}" rev-parse HEAD)"
    if [ -n "${EXPECTED_SOURCE_REVISION}" ] && [ "${LOCAL_SOURCE_REVISION}" != "${EXPECTED_SOURCE_REVISION}" ]; then
        echo "Local harn repo is ${LOCAL_SOURCE_REVISION}, but ${SOURCE_REVISION_FILE} pins ${EXPECTED_SOURCE_REVISION}." >&2
        echo "Check out the pinned Harn commit or run ./scripts/fetch-harn.sh without --local." >&2
        exit 1
    fi
    # Use an isolated CARGO_TARGET_DIR so this build doesn't clobber the
    # user's own harn target/ (and isn't clobbered by a concurrent cargo
    # invocation inside ${LOCAL_HARN_REPO}). This also prevents the
    # SIGTERM-on-lock-contention failure mode seen when env-setup runs in
    # parallel with an active `cargo check` or `cargo test` in the harn
    # checkout. Re-using the same isolated path across invocations
    # preserves cargo's incremental cache for fast rebuilds. Override via
    # BURIN_HARN_LOCAL_BUILD_TARGET if you need a different location.
    LOCAL_BUILD_TARGET="${BURIN_HARN_LOCAL_BUILD_TARGET:-/tmp/burin-fetch-harn-target}"
    mkdir -p "${LOCAL_BUILD_TARGET}"
    echo "Building harn from ${LOCAL_HARN_REPO} (target: ${LOCAL_BUILD_TARGET})..."
    (cd "${LOCAL_HARN_REPO}" && \
        CARGO_BUILD_RUSTFLAGS="" \
        RUSTFLAGS="" \
        CARGO_TARGET_DIR="${LOCAL_BUILD_TARGET}" \
        cargo build --release -p harn-cli 2>&1)
    mkdir -p "${DEST}"
    src="${LOCAL_BUILD_TARGET}/release/harn${EXE_SUFFIX}"
    if [ ! -f "${src}" ]; then
        echo "  Missing harn${EXE_SUFFIX} after release build" >&2
        exit 1
    fi
    harn_bundle_install_multicall_from_file "${src}" "${DEST}" "${EXE_SUFFIX}"
    write_bundle_source_revision "${LOCAL_SOURCE_REVISION}"
    clear_bundle_release_receipt
    ensure_macos_codesigned "${DEST}/harn${EXE_SUFFIX}"
    harn_bundle_smoke_multicall_dispatch "${DEST}" "${EXE_SUFFIX}"
    echo "  Installed harn${EXE_SUFFIX} ($(du -h "${DEST}/harn${EXE_SUFFIX}" | cut -f1))"
    echo "  Linked harn-dap${EXE_SUFFIX} -> harn${EXE_SUFFIX}"
    echo "  Linked harn-lsp${EXE_SUFFIX} -> harn${EXE_SUFFIX}"
    # Optionally update PATH binaries (e.g. ~/.cargo/bin/harn). This is opt-in
    # because temporary worktrees can be pinned to older Harn releases than the
    # user's main checkout.
    install_path_harn_bundle_from_file \
        --source-file "${src}" \
        --source-revision "${LOCAL_SOURCE_REVISION}" \
        --verify-codesign \
        --log-prefix "  "
    echo "Done (local build). Binaries in ${DEST}/"
    ls -lh "${DEST}/"
    exit 0
fi

install_from_git_revision() {
    local revision="$1"
    if ! harn_source_builds_allowed; then
        echo "fetch-harn: building Harn from a git revision is disabled by BURIN_HARN_FETCH_ALLOW_BUILD=0." >&2
        return 3
    fi
    local expected_version="${REQUESTED_VERSION#v}"
    local source_manifest
    local source_toolchain=""
    local declared_version
    local declared_toolchain=""
    if [ -n "${BURIN_HARN_SOURCE_MANIFEST_FILE:-}" ]; then
        source_manifest="${BURIN_HARN_SOURCE_MANIFEST_FILE}"
        if [ ! -f "${source_manifest}" ]; then
            echo "BURIN_HARN_SOURCE_MANIFEST_FILE does not exist: ${source_manifest}" >&2
            exit 1
        fi
        if [ -n "${BURIN_HARN_SOURCE_TOOLCHAIN_FILE:-}" ]; then
            source_toolchain="${BURIN_HARN_SOURCE_TOOLCHAIN_FILE}"
            if [ ! -f "${source_toolchain}" ]; then
                echo "BURIN_HARN_SOURCE_TOOLCHAIN_FILE does not exist: ${source_toolchain}" >&2
                exit 1
            fi
        fi
    else
        source_manifest="$(mktemp "${TMPDIR:-/tmp}/burin-harn-source-manifest.XXXXXX")"
        source_toolchain="$(mktemp "${TMPDIR:-/tmp}/burin-harn-source-toolchain.XXXXXX")"
        register_cleanup_path "${source_manifest}"
        register_cleanup_path "${source_toolchain}"
        local auth_config=""
        auth_config="$(curl_auth_config_path || true)"
        local manifest_url="https://raw.githubusercontent.com/${REPO}/${revision}/Cargo.toml"
        local toolchain_url="https://raw.githubusercontent.com/${REPO}/${revision}/rust-toolchain.toml"
        if [ -n "${auth_config}" ]; then
            curl_retry -fsSL --config "${auth_config}" -o "${source_manifest}" "${manifest_url}"
            curl_retry -fsSL --config "${auth_config}" -o "${source_toolchain}" "${toolchain_url}"
        else
            curl_retry -fsSL -o "${source_manifest}" "${manifest_url}"
            curl_retry -fsSL -o "${source_toolchain}" "${toolchain_url}"
        fi
    fi
    declared_version="$(awk '
        /^\[workspace\.package\][[:space:]]*$/ { in_workspace_package = 1; next }
        /^\[/ { in_workspace_package = 0 }
        in_workspace_package && /^[[:space:]]*version[[:space:]]*=/ {
            value = $0
            sub(/^[^=]*=[[:space:]]*"/, "", value)
            sub(/".*/, "", value)
            print value
            exit
        }
    ' "${source_manifest}")"
    if [ -z "${declared_version}" ]; then
        echo "Could not read workspace.package.version from Harn ${revision}; refusing an unverified source build." >&2
        exit 1
    fi
    # `.harn-version` is the nearest published tag while `.harn-revision`
    # selects a newer main commit. Harn has already advanced its Cargo version
    # to the next -dev value on those commits. Keep the pre-build refusal for a
    # source older than the tag or an unparseable version.
    if ! harn_source_version_at_or_after_tag "${declared_version}" "${REQUESTED_VERSION}"; then
        echo "ERROR: Harn source revision version mismatch; refusing the source build." >&2
        echo "  Nearest release tag: ${REQUESTED_VERSION} (at least ${expected_version} required)" >&2
        echo "  Source revision declares: ${declared_version}" >&2
        echo "  Source revision: ${revision}" >&2
        echo "Repin .harn-version and .harn-revision to a matching pair before retrying." >&2
        exit 1
    fi
    if [ -n "${source_toolchain}" ]; then
        declared_toolchain="$(awk '
            /^\[toolchain\][[:space:]]*$/ { in_toolchain = 1; next }
            /^\[/ { in_toolchain = 0 }
            in_toolchain && /^[[:space:]]*channel[[:space:]]*=/ {
                value = $0
                sub(/^[^=]*=[[:space:]]*"/, "", value)
                sub(/".*/, "", value)
                print value
                exit
            }
        ' "${source_toolchain}")"
        if ! [[ "${declared_toolchain}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
            echo "Could not read an exact numeric Rust channel from Harn ${revision}; refusing an ambient-toolchain source build." >&2
            exit 1
        fi
        if ! command -v rustup >/dev/null 2>&1; then
            echo "rustup is required to build Harn ${revision} with its declared Rust ${declared_toolchain} toolchain." >&2
            exit 1
        fi
        if ! rustup run "${declared_toolchain}" rustc --version >/dev/null 2>&1; then
            rustup toolchain install "${declared_toolchain}" --profile minimal --no-self-update
        fi
    fi
    local short_revision
    short_revision="$(printf '%s\n' "${revision}" | cut -c1-12)"
    local install_root
    local target_dir
    if [ -n "${BURIN_HARN_GIT_INSTALL_ROOT:-}" ]; then
        install_root="${BURIN_HARN_GIT_INSTALL_ROOT}"
    else
        install_root="$(mktemp -d "${TMPDIR:-/tmp}/burin-harn-git-${short_revision}.XXXXXX")"
        register_cleanup_path "${install_root}"
    fi
    if [ -n "${BURIN_HARN_GIT_TARGET_DIR:-}" ]; then
        target_dir="${BURIN_HARN_GIT_TARGET_DIR}"
    else
        target_dir="$(harn_persistent_source_target "$(harn_source_target_key_for_revision "${revision}")")"
        [ -n "${target_dir}" ] && HARN_HELD_SOURCE_TARGETS+=("${target_dir}")
        if [ -z "${target_dir}" ]; then
            target_dir="$(mktemp -d "${TMPDIR:-/tmp}/burin-harn-git-target-${short_revision}.XXXXXX")"
            register_cleanup_path "${target_dir}"
        fi
    fi

    harn_source_build_limits
    mkdir -p "${install_root}" "${target_dir}" "${DEST}"
    echo "Installing Harn ${REQUESTED_VERSION} from ${REPO}@${revision}..."
    local cargo_command=(cargo)
    if [ -n "${declared_toolchain}" ]; then
        cargo_command=(rustup run "${declared_toolchain}" cargo)
    fi
    HARN_BUILD_REVISION="${revision}" \
    CARGO_NET_GIT_FETCH_WITH_CLI="${CARGO_NET_GIT_FETCH_WITH_CLI:-true}" \
    CARGO_TARGET_DIR="${target_dir}" \
        "${cargo_command[@]}" install \
            --git "https://github.com/${REPO}.git" \
            --rev "${revision}" \
            harn-cli \
            --locked \
            --force \
            --root "${install_root}"

    src="${install_root}/bin/harn${EXE_SUFFIX}"
    if [ ! -f "${src}" ]; then
        echo "  Missing harn${EXE_SUFFIX} after git install" >&2
        exit 1
    fi
    harn_bundle_install_multicall_from_file "${src}" "${DEST}" "${EXE_SUFFIX}"
    write_bundle_source_revision "${revision}"
    clear_bundle_release_receipt
    ensure_macos_codesigned "${DEST}/harn${EXE_SUFFIX}"
    harn_bundle_smoke_multicall_dispatch "${DEST}" "${EXE_SUFFIX}"

    installed_actual="$("${DEST}/harn${EXE_SUFFIX}" --version 2>/dev/null | awk 'NR==1 {print $NF}')"
    if [ "${installed_actual#v}" != "${declared_version}" ]; then
        echo "ERROR: installed harn version mismatch after source build." >&2
        echo "  Source manifest declares: ${declared_version} (nearest release ${REQUESTED_VERSION})" >&2
        echo "  Installed binary reports: ${installed_actual:-<none>}" >&2
        echo "  Source revision: ${revision}" >&2
        exit 1
    fi

    echo "  Verified installed harn version matches source manifest (${declared_version})"
    echo "  Verified installed harn source revision ${revision}"
    echo "  Installed harn${EXE_SUFFIX} ($(du -h "${DEST}/harn${EXE_SUFFIX}" | cut -f1))"
    echo "  Linked harn-dap${EXE_SUFFIX} -> harn${EXE_SUFFIX}"
    echo "  Linked harn-lsp${EXE_SUFFIX} -> harn${EXE_SUFFIX}"
    echo "Done (git source). Binaries in ${DEST}/"
    ls -lh "${DEST}/"
}

PINNED_RELEASE_SOURCE_REVISION=""
PINNED_RELEASE_ARCHIVE_SHA256=""

file_sha256() {
    python3 -c 'import hashlib, sys; print(hashlib.sha256(open(sys.argv[1], "rb").read()).hexdigest())' "$1"
}

github_api_get() {
    local endpoint="$1"
    local auth_config=""
    auth_config="$(curl_auth_config_path || true)"
    if [ -n "${auth_config}" ]; then
        curl_retry -fsSL --config "${auth_config}" "https://api.github.com/repos/${REPO}/${endpoint}"
        return
    fi
    curl_retry -fsSL "https://api.github.com/repos/${REPO}/${endpoint}"
}

# Print the ID of the one asset named $1 in the release JSON on stdin.
release_asset_id() {
    python3 -c '
import json, sys
try:
    assets = [a for a in json.load(sys.stdin).get("assets", []) if a.get("name") == sys.argv[1]]
except Exception:
    sys.exit(1)
if len(assets) != 1 or type(assets[0].get("id")) is not int or assets[0]["id"] <= 0:
    sys.exit(1)
print(assets[0]["id"])
' "$1"
}

# The release asset API keeps serving when releases/download fails for every
# repository (504s from about 08:48Z on 2026-11-08). Callers keep their own
# digest checks; only the transport changes.
github_api_download_asset() {
    local asset_id="$1" out="$2" auth_config=""
    local url="https://api.github.com/repos/${REPO}/releases/assets/${asset_id}"
    auth_config="$(curl_auth_config_path || true)"
    if [ -n "${auth_config}" ]; then
        curl_retry -fsSL --config "${auth_config}" -H "Accept: application/octet-stream" -o "${out}" "${url}"
        return
    fi
    curl_retry -fsSL -H "Accept: application/octet-stream" -o "${out}" "${url}"
}

# Print the release asset API URL for one of this repository's
# releases/download URLs.
release_download_api_url() {
    local url="$1" prefix="https://github.com/${REPO}/releases/download/"
    local rest release_json asset_id
    case "${url}" in "${prefix}"*/*) ;; *) return 1 ;; esac
    rest="${url#"${prefix}"}"
    release_json="$(github_api_get "releases/tags/${rest%%/*}")" || return 1
    asset_id="$(release_asset_id "${rest#*/}" <<<"${release_json}")" || return 1
    printf 'https://api.github.com/repos/%s/releases/assets/%s\n' "${REPO}" "${asset_id}"
}

attest_pinned_release_archive() {
    local revision="$1"
    local version="$2"
    local release_json manifest_path manifest_digest archive_digest
    local api_asset_digest manifest_asset_id

    manifest_path="$(mktemp "${TMPDIR:-/tmp}/burin-harn-candidate-manifest.XXXXXX")" || return 1
    register_cleanup_path "${manifest_path}"
    if ! release_json="$(github_api_get "releases/tags/${version}")"; then
        return 1
    fi
    api_asset_digest="$(python3 -c '
import json, sys
for asset in json.load(sys.stdin).get("assets", []):
    if asset.get("name") == "candidate-manifest.json":
        digest = (asset.get("digest") or "").lower()
        if digest.startswith("sha256:"):
            print(digest.split(":", 1)[1])
        break
' <<<"${release_json}")"
    [ -n "${api_asset_digest}" ] || return 1

    if ! curl_retry -fsSL "https://github.com/${REPO}/releases/download/${version}/candidate-manifest.json" -o "${manifest_path}"; then
        manifest_asset_id="$(release_asset_id candidate-manifest.json <<<"${release_json}")" || return 1
        echo "Release download of candidate-manifest.json failed; trying the GitHub release asset API" >&2
        github_api_download_asset "${manifest_asset_id}" "${manifest_path}" || return 1
    fi
    manifest_digest="$(file_sha256 "${manifest_path}")" || return 1
    [ "${manifest_digest}" = "${api_asset_digest}" ] || return 1

    archive_digest="$(candidate_manifest_archive_digest "${ASSET}" "${manifest_path}" "${revision}")" || return 1
    [ -n "${archive_digest}" ] || return 1

    PINNED_RELEASE_SOURCE_REVISION="${revision}"
    PINNED_RELEASE_ARCHIVE_SHA256="${archive_digest}"
}

# Print the archive digest a v1 candidate manifest attests for this host's
# target and exact source commit; print nothing when it attests no such archive.
# Darwin archives must also be recorded as signed and notarized.
candidate_manifest_archive_digest() {
    local asset_name="$1"
    local manifest_path="$2"
    local revision="$3"
    shift 3
    local signing_policy="portable"
    case "${ARCH}" in *-apple-darwin) signing_policy="darwin" ;; esac
    python3 "${SCRIPT_DIR}/lib/harn-candidate-manifest.py" \
        --revision "${revision}" --archive "${ARCH}" "${asset_name}" "${signing_policy}" \
        --digest-only "$@" < "${manifest_path}"
}

# Download one Actions artifact and verify its zip against the digest GitHub
# recorded at upload, then extract it into a fresh directory and print the path.
download_verified_actions_artifact() {
    local artifact_id="$1"
    local artifact_digest="$2"
    local auth_config="$3"
    local work_dir zip_path
    work_dir="$(mktemp -d "${TMPDIR:-/tmp}/burin-harn-candidate.XXXXXX")" || return 1
    zip_path="${work_dir}/artifact.zip"
    if ! curl_retry -fsSL --config "${auth_config}" \
        "https://api.github.com/repos/${REPO}/actions/artifacts/${artifact_id}/zip" -o "${zip_path}" \
        || [ "$(file_sha256 "${zip_path}")" != "${artifact_digest}" ] \
        || ! unzip -oq "${zip_path}" -d "${work_dir}/files"; then
        rm -rf "${work_dir}"
        return 1
    fi
    printf '%s\n' "${work_dir}/files"
}

CANDIDATE_ARCHIVE_PATH=""

# Name the first check a candidate archive failed, so a refusal says why.
qualification_failed() {
    echo "Candidate qualification failed: $*" >&2
    return 1
}

attest_rehearsal_candidate_archive() {
    local revision="$1" auth_config evidence selection
    local run_json jobs_json artifacts_json
    auth_config="$(curl_auth_config_path)" \
        || qualification_failed "no GITHUB_TOKEN or GH_TOKEN, which reading the producer's artifacts needs" || return 1
    run_json="$(github_api_get "actions/runs/${BURIN_HARN_RELEASE_PRODUCER_RUN}/attempts/${BURIN_HARN_RELEASE_PRODUCER_ATTEMPT}")" \
        || qualification_failed "could not read producer run ${BURIN_HARN_RELEASE_PRODUCER_RUN}" || return 1
    jobs_json="$(github_api_get "actions/runs/${BURIN_HARN_RELEASE_PRODUCER_RUN}/attempts/${BURIN_HARN_RELEASE_PRODUCER_ATTEMPT}/jobs?per_page=100")" \
        || qualification_failed "could not read the jobs of producer attempt ${BURIN_HARN_RELEASE_PRODUCER_ATTEMPT}" || return 1
    artifacts_json="$(github_api_get "actions/runs/${BURIN_HARN_RELEASE_PRODUCER_RUN}/artifacts?per_page=100")" \
        || qualification_failed "could not read the artifacts of producer run ${BURIN_HARN_RELEASE_PRODUCER_RUN}" || return 1
    evidence="$(jq -n --argjson run "${run_json}" --argjson jobs "${jobs_json}" \
        --argjson artifacts "${artifacts_json}" '{run:$run,jobs:$jobs,artifacts:$artifacts}')" \
        || qualification_failed "the producer evidence was not valid JSON" || return 1
    selection="$(python3 "${SCRIPT_DIR}/lib/harn-candidate-manifest.py" --revision "${revision}" \
        --rehearsal-selection "${ARCH}" "${BURIN_HARN_RELEASE_PRODUCER_RUN}" \
        "${BURIN_HARN_RELEASE_PRODUCER_ATTEMPT}" <<<"${evidence}")" \
        || qualification_failed "the producer run does not select an archive for ${ARCH} at ${revision}" || return 1
    local source_ref artifact_id upload_digest manifest_dir manifest_digest manifest_digests=""
    local archive_dir archive_digest match_count signature_status qualified=0 examined=0
    local selected_path="" selected_digest=""
    source_ref="$(jq -er '.sourceRef' <<<"${selection}")" || return 1
    while read -r artifact_id upload_digest; do
        manifest_dir="$(download_verified_actions_artifact "${artifact_id}" "${upload_digest}" "${auth_config}")" \
            || qualification_failed "manifest candidate ${artifact_id} could not be measured" || return 1
        register_cleanup_path "${manifest_dir%/files}"
        [ -f "${manifest_dir}/candidate-manifest.json" ] \
            || qualification_failed "manifest candidate ${artifact_id} has no manifest" || return 1
        if manifest_digest="$(candidate_manifest_archive_digest "${CANDIDATE_ASSET}" \
            "${manifest_dir}/candidate-manifest.json" "${revision}" --producer-identity \
            "${BURIN_HARN_RELEASE_PRODUCER_RUN}" "${BURIN_HARN_RELEASE_PRODUCER_ATTEMPT}")"; then
            manifest_digests="${manifest_digests}${manifest_digest}"$'\n'
        fi
    done <<<"$(jq -r '.manifests[] | [.id,.digest] | @tsv' <<<"${selection}")"
    [ -n "${manifest_digests}" ] \
        || qualification_failed "no manifest candidate attests this source and producer" || return 1
    while read -r artifact_id upload_digest; do
        examined=$((examined + 1))
        archive_dir="$(download_verified_actions_artifact "${artifact_id}" "${upload_digest}" "${auth_config}")" \
            || qualification_failed "archive candidate ${artifact_id} could not be measured" || return 1
        register_cleanup_path "${archive_dir%/files}"
        [ -f "${archive_dir}/${CANDIDATE_ASSET}" ] \
            || qualification_failed "archive candidate ${artifact_id} has no ${CANDIDATE_ASSET}" || return 1
        archive_digest="$(file_sha256 "${archive_dir}/${CANDIDATE_ASSET}")" || return 1
        match_count="$(jq -Rn --arg digest "${archive_digest}" '[inputs | select(. == $digest)] | length' \
            <<<"${manifest_digests}")" || return 1
        [ "${match_count}" -gt 0 ] || continue
        signature_status=0
        verify_rehearsal_candidate_signature "${revision}" "${source_ref}" \
            "${archive_dir}" "${archive_digest}" || signature_status=$?
        case "${signature_status}" in
            0) ;;
            3) continue ;;
            *) qualification_failed "archive candidate ${artifact_id} signature could not be measured"; return 1 ;;
        esac
        [ "${match_count}" -eq 1 ] \
            || qualification_failed "duplicate qualified rehearsal manifests for ${archive_digest}" || return 1
        qualified=$((qualified + 1))
        selected_path="${archive_dir}/${CANDIDATE_ASSET}"
        selected_digest="${archive_digest}"
    done <<<"$(jq -r '.archives[] | [.id,.digest] | @tsv' <<<"${selection}")"
    echo "Candidate rehearsal archive census: examined=${examined} qualified=${qualified} rejected=$((examined - qualified))"
    [ "${qualified}" -eq 1 ] \
        || qualification_failed "expected one qualified rehearsal archive, measured ${qualified}" || return 1
    PINNED_RELEASE_SOURCE_REVISION="${revision}"
    PINNED_RELEASE_ARCHIVE_SHA256="${selected_digest}"
    CANDIDATE_ARCHIVE_PATH="${selected_path}"
    echo "Verified candidate rehearsal archive: producer=${BURIN_HARN_RELEASE_PRODUCER_RUN}.${BURIN_HARN_RELEASE_PRODUCER_ATTEMPT} source=${revision} target=${ARCH}"
}

verify_rehearsal_candidate_signature() {
    local revision="$1" source_ref="$2" archive_dir="$3" archive_digest="$4"
    GH_TOKEN="${GITHUB_TOKEN:-${GH_TOKEN:-}}" gh attestation verify "${archive_dir}/${CANDIDATE_ASSET}" \
        --repo "${REPO}" --signer-workflow "${REPO}/.github/workflows/build-release-binaries.yml" \
        --source-digest "${revision}" --source-ref "${source_ref}" \
        --predicate-type https://harnlang.com/attestations/release-archive/v1 --format json \
        > "${archive_dir}/verified-attestation.json" || return 2
    local proof_status=0
    python3 "${SCRIPT_DIR}/lib/harn-candidate-manifest.py" --revision "${revision}" \
        --verify-rehearsal-attestation "${ARCH}" "${CANDIDATE_ASSET}" "${archive_digest}" \
        "${BURIN_HARN_RELEASE_PRODUCER_RUN}" "${BURIN_HARN_RELEASE_PRODUCER_ATTEMPT}" "${source_ref}" \
        < "${archive_dir}/verified-attestation.json" || proof_status=$?
    case "${proof_status}" in
        0|3) return "${proof_status}" ;;
        *) return 2 ;;
    esac
}

attest_candidate_selection() {
    local revision="$1" selection="$2" auth_config="$3"
    local manifest_id manifest_digest archive_id archive_digest_api manifest_dir archive_dir archive_digest
    read -r manifest_id manifest_digest archive_id archive_digest_api <<<"${selection}"
    manifest_dir="$(download_verified_actions_artifact "${manifest_id}" "${manifest_digest}" "${auth_config}")" \
        || qualification_failed "candidate manifest artifact ${manifest_id} did not download or match its recorded digest" || return 1
    register_cleanup_path "${manifest_dir%/files}"
    [ -f "${manifest_dir}/candidate-manifest.json" ] \
        || qualification_failed "artifact ${manifest_id} holds no candidate-manifest.json" || return 1
    archive_digest="$(candidate_manifest_archive_digest "${CANDIDATE_ASSET}" "${manifest_dir}/candidate-manifest.json" "${revision}")" \
        || qualification_failed "the candidate manifest does not attest ${ARCH} at ${revision} for this producer" || return 1
    archive_dir="$(download_verified_actions_artifact "${archive_id}" "${archive_digest_api}" "${auth_config}")" \
        || qualification_failed "archive artifact ${archive_id} did not download or match its recorded digest" || return 1
    register_cleanup_path "${archive_dir%/files}"
    [ -f "${archive_dir}/${CANDIDATE_ASSET}" ] \
        || qualification_failed "artifact ${archive_id} holds no ${CANDIDATE_ASSET}" || return 1
    [ "$(file_sha256 "${archive_dir}/${CANDIDATE_ASSET}")" = "${archive_digest}" ] \
        || qualification_failed "${CANDIDATE_ASSET} does not match the digest the manifest attests" || return 1
    PINNED_RELEASE_SOURCE_REVISION="${revision}"
    PINNED_RELEASE_ARCHIVE_SHA256="${archive_digest}"
    CANDIDATE_ARCHIVE_PATH="${archive_dir}/${CANDIDATE_ASSET}"
}

# Source candidates for unreleased main commits live as Actions artifacts of
# Harn's release producer, not as release assets. Accept one only from a
# successful main-branch run of that producer at the exact commit, with the
# candidate manifest and this target's archive both unexpired, digest-matched,
# and bound to each other by the manifest. Reading artifacts requires a token.
attest_source_candidate_archive() {
    local revision="$1"
    local auth_config runs_json run_id artifacts_json selection
    auth_config="$(curl_auth_config_path)" || return 1
    runs_json="$(curl_retry -fsSL --config "${auth_config}" \
        "https://api.github.com/repos/${REPO}/actions/workflows/build-release-binaries.yml/runs?head_sha=${revision}&status=success&per_page=30")" \
        || return 1
    for run_id in $(python3 -c '
import json, sys
for run in json.load(sys.stdin).get("workflow_runs", []):
    if run.get("head_sha", "").lower() == sys.argv[1].lower() and run.get("head_branch") == "main" \
            and (run.get("head_repository") or {}).get("full_name") == sys.argv[2] \
            and run.get("path") == ".github/workflows/build-release-binaries.yml" \
            and run.get("conclusion") == "success":
        print(run["id"])
' "${revision}" "${REPO}" <<<"${runs_json}"); do
        artifacts_json="$(curl_retry -fsSL --config "${auth_config}" \
            "https://api.github.com/repos/${REPO}/actions/runs/${run_id}/artifacts?per_page=100")" || continue
        selection="$(python3 -c '
import json, re, sys
response = json.load(sys.stdin)
artifacts = response.get("artifacts", [])
if response.get("total_count") != len(artifacts):
    sys.exit(0)
def live(name):
    matches = [a for a in artifacts if a.get("name") == name]
    if len(matches) != 1 or matches[0].get("expired") or not matches[0].get("size_in_bytes"):
        return None
    digest = (matches[0].get("digest") or "").lower()
    if not re.fullmatch(r"sha256:[0-9a-f]{64}", digest):
        return None
    return "%s %s" % (matches[0]["id"], digest.split(":", 1)[1])
manifest = live("candidate-manifest-" + sys.argv[1].lower())
archive = live("harn-" + sys.argv[2])
if manifest and archive:
    print(manifest, archive)
' "${revision}" "${ARCH}" <<<"${artifacts_json}")"
        [ -n "${selection}" ] || continue
        attest_candidate_selection "${revision}" "${selection}" "${auth_config}" && return 0
    done
    return 1
}

# A Harn pull request's consumer check runs the CLI that pull request's own CI
# built at `.harn-revision`, instead of a cold source build that takes longer
# than the check's whole budget. Only a same-repository pull_request run of
# Harn's CI qualifies; finalize_fetch_harn then refuses a binary whose embedded
# source revision differs. The same run may also build the pull request's base
# (harn-base-cli.tar.zst), which Harn rehearses to tell a red the pull request
# caused from one its base already had.
install_from_pull_request_cli() {
    local run_id="$1" revision="$2" artifact_name="${3:-${BURIN_HARN_PULL_REQUEST_CLI_ARTIFACT:-harn-cli.tar.zst}}"
    local auth_config run_json artifacts_json selection artifact_id artifact_digest work_dir archive
    if ! printf '%s\n' "${run_id}" | grep -Eq '^[1-9][0-9]*$'; then
        echo "BURIN_HARN_PULL_REQUEST_CLI_RUN must be a Harn CI run id, got '${run_id}'" >&2
        exit 1
    fi
    case "${artifact_name}" in
        harn-cli.tar.zst|harn-base-cli.tar.zst|harn-head-cli.tar.zst) ;;
        *)
            echo "Unsupported Harn CI CLI artifact '${artifact_name}'" >&2
            exit 1
            ;;
    esac
    if [ "${artifact_name}" = harn-head-cli.tar.zst ] && [ "${ARCH}" != x86_64-unknown-linux-gnu ]; then
        echo "Exact-head CI CLI is only available for x86_64-unknown-linux-gnu, not ${ARCH}." >&2
        exit 1
    fi
    auth_config="$(curl_auth_config_path)" || exit 1
    run_json="$(curl_retry -fsSL --config "${auth_config}" "https://api.github.com/repos/${REPO}/actions/runs/${run_id}")" || exit 1
    if ! python3 -c '
import json, sys
run = json.load(sys.stdin)
sys.exit(0 if run.get("path") == ".github/workflows/ci.yml" and run.get("event") == "pull_request"
         and (run.get("repository") or {}).get("full_name") == sys.argv[1]
         and (run.get("head_repository") or {}).get("full_name") == sys.argv[1]
         and (sys.argv[2] != "harn-head-cli.tar.zst" or run.get("head_sha") == sys.argv[3]) else 1)
' "${REPO}" "${artifact_name}" "${revision}" <<<"${run_json}"; then
        echo "Harn run ${run_id} is not a trusted same-repository CI build of the requested CLI source; refusing its CLI." >&2
        exit 1
    fi
    # New producer runs offer the same CLI source without debug info or the
    # proof-only AOT generator. Older runs still carry only the full archive.
    if [ "${artifact_name}" = harn-cli.tar.zst ]; then
        artifacts_json="$(curl_retry -fsSL --config "${auth_config}" \
            "https://api.github.com/repos/${REPO}/actions/runs/${run_id}/artifacts?name=harn-consumer-cli.tar.zst&per_page=100")" || exit 1
        selection="$(python3 -c '
import json, re, sys
response = json.load(sys.stdin)
artifacts = response.get("artifacts") if isinstance(response, dict) else None
total = response.get("total_count") if isinstance(response, dict) else None
complete = isinstance(artifacts, list) and type(total) is int and total >= 0 and total == len(artifacts)
complete = complete and all(isinstance(a, dict) and a.get("name") == "harn-consumer-cli.tar.zst" and type(a.get("expired")) is bool for a in artifacts)
live = [a for a in artifacts if not a["expired"]] if complete else []
if not complete:
    print("unmeasured")
elif not live:
    print("absent")
elif len(live) == 1 and re.fullmatch(r"sha256:[0-9a-f]{64}", live[0].get("digest") or ""):
    print("present")
else:
    print("invalid")
' <<<"${artifacts_json}")" || exit 1
        case "${selection}" in
            present) artifact_name=harn-consumer-cli.tar.zst ;;
            absent) ;;
            unmeasured)
                echo "Harn run ${run_id} returned an incomplete consumer artifact census; refusing fallback." >&2
                exit 1
                ;;
            *)
                echo "Harn run ${run_id} has an ambiguous or undigested consumer CLI; refusing fallback." >&2
                exit 1
                ;;
        esac
    fi
    artifacts_json="$(curl_retry -fsSL --config "${auth_config}" \
        "https://api.github.com/repos/${REPO}/actions/runs/${run_id}/artifacts?name=${artifact_name}")" || exit 1
    selection="$(python3 -c '
import json, re, sys
live = [a for a in json.load(sys.stdin).get("artifacts", []) if a.get("name") == sys.argv[1] and not a.get("expired")]
digest = (live[0].get("digest") or "").lower() if len(live) == 1 else ""
if re.fullmatch(r"sha256:[0-9a-f]{64}", digest):
    print(live[0]["id"], digest.split(":", 1)[1])
' "${artifact_name}" <<<"${artifacts_json}")"
    if [ -z "${selection}" ]; then
        echo "Harn run ${run_id} has no single unexpired, digested ${artifact_name}." >&2
        exit 1
    fi
    read -r artifact_id artifact_digest <<<"${selection}"
    work_dir="$(mktemp -d "${TMPDIR:-/tmp}/burin-harn-pr-cli.XXXXXX")" || exit 1
    register_cleanup_path "${work_dir}"
    archive="${work_dir}/harn-cli.tar.zst"
    # The artifact is uploaded unarchived, so this endpoint serves the raw file.
    local download_start=${SECONDS}
    curl_retry -fsSL --config "${auth_config}" \
        "https://api.github.com/repos/${REPO}/actions/artifacts/${artifact_id}/zip" -o "${archive}" || exit 1
    echo "Downloaded ${artifact_name} from Harn run ${run_id}: $(wc -c < "${archive}" | tr -d ' ') bytes in $((SECONDS - download_start))s"
    if [ "$(file_sha256 "${archive}")" != "${artifact_digest}" ]; then
        echo "Harn run ${run_id}'s CLI does not match its recorded digest." >&2
        exit 1
    fi
    mkdir "${work_dir}/cli"
    tar --zstd -xf "${archive}" -C "${work_dir}/cli"
    if ! (cd "${work_dir}/cli" && sha256sum --quiet -c CLI_SHA256SUMS) \
        || ! grep -qx 'schema=harn.rust_artifact.v1' "${work_dir}/cli/manifest" \
        || ! grep -qx "commit=${revision}" "${work_dir}/cli/manifest"; then
        echo "Harn run ${run_id}'s CLI bundle is not an intact build of ${revision}." >&2
        exit 1
    fi
    if [ "${artifact_name}" = harn-consumer-cli.tar.zst ] \
        && ! grep -qx 'artifact_kind=consumer-cli' "${work_dir}/cli/manifest"; then
        echo "Harn run ${run_id}'s consumer CLI bundle has the wrong artifact kind." >&2
        exit 1
    fi
    harn_bundle_install_multicall_from_file "${work_dir}/cli/harn${EXE_SUFFIX}" "${DEST}" "${EXE_SUFFIX}"
    write_bundle_source_revision "${revision}"
    clear_bundle_release_receipt
    harn_bundle_smoke_multicall_dispatch "${DEST}" "${EXE_SUFFIX}"
    echo "Done (Harn pull request CLI from run ${run_id}). $("${DEST}/harn${EXE_SUFFIX}" --version 2>/dev/null | head -1) @ ${revision}"
}

# CLI transport does not select the consumer's proof policy. An exact-head
# artifact can accelerate a full release repin without turning it into a PR check.
find_pull_request_head_cli() {
    local revision="$1" auth_config runs_json run_ids run_id artifacts_json
    [ "${ARCH}" = x86_64-unknown-linux-gnu ] || return 1
    auth_config="$(curl_auth_config_path)" || return 1
    runs_json="$(curl_retry -fsSL --config "${auth_config}" \
        "https://api.github.com/repos/${REPO}/actions/workflows/ci.yml/runs?event=pull_request&head_sha=${revision}&per_page=10")" || return 1
    run_ids="$(python3 -c '
import json, re, sys
runs = [r for r in json.load(sys.stdin).get("workflow_runs", [])
        if r.get("head_sha") == sys.argv[2] and r.get("path") == ".github/workflows/ci.yml"
        and r.get("event") == "pull_request"
        and (r.get("repository") or {}).get("full_name") == sys.argv[1]
        and (r.get("head_repository") or {}).get("full_name") == sys.argv[1]]
for run in sorted(runs, key=lambda r: r.get("id", 0), reverse=True):
    if re.fullmatch(r"[1-9][0-9]*", str(run.get("id", ""))): print(run["id"])
' "${REPO}" "${revision}" <<<"${runs_json}")" || return 1
    for run_id in ${run_ids}; do
        artifacts_json="$(curl_retry -fsSL --config "${auth_config}" \
            "https://api.github.com/repos/${REPO}/actions/runs/${run_id}/artifacts?name=harn-head-cli.tar.zst")" || continue
        if python3 -c '
import json, re, sys
live = [a for a in json.load(sys.stdin).get("artifacts", [])
        if a.get("name") == "harn-head-cli.tar.zst" and not a.get("expired")]
sys.exit(0 if len(live) == 1 and re.fullmatch(r"sha256:[0-9a-f]{64}", live[0].get("digest") or "") else 1)
' <<<"${artifacts_json}"; then
            printf '%s\n' "${run_id}"
            return 0
        fi
    done
    return 1
}

if [ "${USE_SOURCE_REVISION}" -eq 1 ] && [ -n "${BURIN_HARN_PULL_REQUEST_CLI_RUN:-}" ]; then
    install_from_pull_request_cli "${BURIN_HARN_PULL_REQUEST_CLI_RUN}" "${EXPECTED_SOURCE_REVISION}"
    exit 0
fi

if [ "${USE_SOURCE_REVISION}" -eq 1 ]; then
    # A qualified archive is the same exact source contract on every platform.
    # Build only when no such archive exists and this host permits source builds.
    VERSION="v$(harn_normalize_version "${REQUESTED_VERSION}")"
    if [ "${CANDIDATE_REHEARSAL}" -eq 1 ]; then
        attest_rehearsal_candidate_archive "${EXPECTED_SOURCE_REVISION}" || {
            echo "Exact candidate rehearsal archive is unqualified; source-build fallback is forbidden." >&2
            exit 3
        }
    elif ! attest_pinned_release_archive "${EXPECTED_SOURCE_REVISION}" "${VERSION}" \
        && ! attest_source_candidate_archive "${EXPECTED_SOURCE_REVISION}"; then
        if head_cli_run="$(find_pull_request_head_cli "${EXPECTED_SOURCE_REVISION}")"; then
            install_from_pull_request_cli "${head_cli_run}" "${EXPECTED_SOURCE_REVISION}" harn-head-cli.tar.zst
            exit 0
        fi
        if ! harn_source_builds_allowed; then
            echo "No verified prebuilt Harn binary is available for ${VERSION}@${EXPECTED_SOURCE_REVISION} (${ARCH}); source builds are disabled for this fetch." >&2
            echo "No release and no source candidate exist for this revision. While ${REPO} main is at ${EXPECTED_SOURCE_REVISION}, build a signed candidate and rerun:" >&2
            echo "  gh workflow run build-release-binaries.yml -R ${REPO} --ref main -f source_candidate=true" >&2
            echo "To build it on this host instead, rerun with BURIN_HARN_FETCH_ALLOW_BUILD=1." >&2
            exit 3
        fi
        install_from_git_revision "${EXPECTED_SOURCE_REVISION}"
        exit 0
    fi
fi

if ! normalized_version="$(harn_normalize_version "${REQUESTED_VERSION}")"; then
    echo "Invalid Harn release version: ${REQUESTED_VERSION}" >&2
    exit 1
fi
VERSION="v${normalized_version}"
URL="https://github.com/${REPO}/releases/download/${VERSION}/${ASSET}"

archive_is_valid() {
    # Validate downloaded archive based on extension. Catches truncated
    # downloads and HTML error pages curl writes verbatim under -f.
    local path="$1"
    case "${path}" in
        *.tar.xz) tar tf "${path}" >/dev/null 2>&1 ;;
        *.zip)          unzip -tq "${path}" >/dev/null 2>&1 ;;
        *)              [ -s "${path}" ] ;;
    esac
}

extract_archive() {
    # Extract archive into directory based on extension.
    local path="$1"
    local dest_dir="$2"
    case "${path}" in
        *.tar.xz) tar xf "${path}" -C "${dest_dir}" ;;
        *.zip)          unzip -oq "${path}" -d "${dest_dir}" ;;
        *)
            echo "Unknown archive format: ${path}" >&2
            return 1
            ;;
    esac
}

sha256_hex() {
    # Print the lowercase hex sha256 of a file. Uses sha256sum where
    # available, falling back to shasum -a 256 on macOS.
    local path="$1"
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum "${path}" | awk '{print $1}'
    elif command -v shasum >/dev/null 2>&1; then
        shasum -a 256 "${path}" | awk '{print $1}'
    else
        echo "Neither sha256sum nor shasum is available; cannot verify checksum" >&2
        return 1
    fi
}

# Read the per-target SHA-256 from a release-assets.json manifest.
# Echoes the lowercase hex digest on stdout, or empty string when the
# manifest can't be parsed or doesn't contain the target. The manifest
# schema lives in docs/src/dev/release-assets-manifest.md in the harn
# repo.
manifest_sha256() {
    local manifest_path="$1"
    local triple="$2"
    [ -f "${manifest_path}" ] || return 0
    python3 - "${manifest_path}" "${triple}" <<'PY'
import json
import sys

manifest_path, triple = sys.argv[1], sys.argv[2]
try:
    with open(manifest_path, "r", encoding="utf-8") as f:
        manifest = json.load(f)
except (OSError, json.JSONDecodeError):
    sys.exit(0)
asset = manifest.get("assets", {}).get(triple)
if asset and isinstance(asset.get("sha256"), str):
    print(asset["sha256"].lower())
PY
}

# Read GitHub's server-computed sha256 for a specific release asset via the
# API. GitHub attaches a `digest` ("sha256:<hex>") to every uploaded asset,
# including assets on a PRERELEASE — so this verifies a per-architecture
# archive that was published incrementally, before the aggregate
# release-assets.json manifest exists. Echoes lowercase hex, or empty on any
# failure (caller treats empty as "no digest source available"). Only called
# on the manifest-absent fallback path, so it adds no API calls to the common
# finalized-release flow that uses deterministic asset URLs.
release_asset_digest() {
    local version="$1"
    local asset_name="$2"
    # Pipe the API JSON into `python3 -c` (program as an argument), matching
    # resolve_asset_download_url. A `python3 - <<HEREDOC` form would instead
    # consume the heredoc as stdin and drop the piped JSON (shellcheck SC2259).
    github_api_get "releases/tags/${version}" 2>/dev/null | python3 -c '
import json
import sys

asset_name = sys.argv[1]
try:
    release = json.load(sys.stdin)
except Exception:
    sys.exit(0)
for asset in release.get("assets", []):
    if asset.get("name") == asset_name:
        digest = (asset.get("digest") or "").lower()
        if digest.startswith("sha256:"):
            print(digest.split(":", 1)[1])
        break
' "${asset_name}"
}

curl_download_to_partial() {
    local url="$1"
    local partial="$2"
    local auth_config="$3"
    local resume="$4"
    local accept="$5"
    local args=(--connect-timeout 15 --max-time 120 -fsSL)

    if [ -n "${auth_config}" ]; then
        args+=(--config "${auth_config}")
    fi
    if [ -n "${accept}" ]; then
        args+=(-H "Accept: ${accept}")
    fi
    if [ "${resume}" -eq 1 ]; then
        args+=(-C -)
    fi
    curl "${args[@]}" -o "${partial}" "${url}"
}

curl_failure_can_be_resumed() {
    local exit_code="$1"
    case "${exit_code}" in
        # 33: HTTP range error; 36: requested resume offset could not be used.
        33|36) return 1 ;;
        *) return 0 ;;
    esac
}

download_release_asset() {
    local url="$1"
    local destination="$2"
    local max_attempts="${3:-6}"
    local delay="${4:-5}"
    local attempt=1
    local partial="${destination}.part"
    local auth_config=""
    local accept="" api_url="" api_tried=0
    auth_config="$(curl_auth_config_path || true)"
    rm -f "${destination}"

    while [ "${attempt}" -le "${max_attempts}" ]; do
        local resume=0
        local curl_status=0
        if [ -s "${partial}" ]; then
            resume=1
        fi

        local curl_text=""
        set +e
        curl_text="$(curl_download_to_partial "${url}" "${partial}" "${auth_config}" "${resume}" "${accept}" 2>&1)"
        curl_status=$?
        set -e
        if [ -n "${curl_text}" ]; then
            printf '%s\n' "${curl_text}" >&2
        fi
        if [ "${curl_status}" -eq 0 ]; then
            if [ -f "${partial}" ] && archive_is_valid "${partial}"; then
                mv -f "${partial}" "${destination}"
                return 0
            fi
            rm -f "${partial}" "${destination}"
            fetch_harn_abort_if_no_space "${curl_text}"
        else
            fetch_harn_abort_if_no_space "${curl_text}"
            rm -f "${destination}"
            if [ "${resume}" -eq 1 ] && ! curl_failure_can_be_resumed "${curl_status}"; then
                echo "Stored partial for ${url} could not be resumed; restarting from byte 0." >&2
                rm -f "${partial}"
            elif [ ! -s "${partial}" ]; then
                rm -f "${partial}"
            fi
        fi

        # A failure that left nothing to resume may be the download host itself
        # failing, so switch to the release asset API once, without spending an
        # attempt. A partial keeps resuming from the same host.
        if [ "${api_tried}" -eq 0 ] && [ ! -s "${partial}" ]; then
            api_tried=1
            if api_url="$(release_download_api_url "${url}" 2>/dev/null)"; then
                echo "Release download of ${url##*/} failed; trying the GitHub release asset API" >&2
                url="${api_url}"
                accept="application/octet-stream"
                continue
            fi
        fi

        if [ "${attempt}" -eq "${max_attempts}" ]; then
            rm -f "${partial}"
            echo "Failed to download ${url} after ${max_attempts} attempts" >&2
            return 1
        fi

        echo "Download failed (attempt ${attempt}/${max_attempts}); retrying in ${delay}s..." >&2
        sleep "${delay}"
        attempt=$((attempt + 1))
        delay=$((delay * 2))
    done
}

echo "Installing harn ${VERSION}"

echo "Fetching harn ${VERSION} for ${ARCH}..."

# Create destination directory
mkdir -p "${DEST}"

# Download and extract.
if ! DOWNLOAD_DIR="$(mktemp -d 2>&1)"; then
    fetch_harn_abort_if_no_space "${DOWNLOAD_DIR}"
    echo "fetch-harn: could not create download directory: ${DOWNLOAD_DIR}" >&2
    exit 1
fi
register_cleanup_path "${DOWNLOAD_DIR}"

# F12 mitigation: a verified sha256 from the release manifest is REQUIRED. A
# missing manifest once meant "no verification", which accepted any tampered
# tarball and then ad-hoc-codesigned it, defeating Gatekeeper for the user.
if [ -n "${CANDIDATE_ARCHIVE_PATH}" ]; then
    EXPECTED_SHA="${PINNED_RELEASE_ARCHIVE_SHA256}"
    EXPECTED_SHA_SOURCE="source candidate manifest"
    cp "${CANDIDATE_ARCHIVE_PATH}" "${DOWNLOAD_DIR}/${ASSET}"
    echo "Verified SHA256 (${ASSET}) against the source candidate manifest for ${PINNED_RELEASE_SOURCE_REVISION}"
else
    MANIFEST_URL="https://github.com/${REPO}/releases/download/${VERSION}/${MANIFEST_NAME}"
    EXPECTED_SHA="${PINNED_RELEASE_ARCHIVE_SHA256}"
    EXPECTED_SHA_SOURCE="candidate-manifest.json"
    MANIFEST_DOWNLOAD_ATTEMPTS="$(
        positive_integer_or_die BURIN_HARN_MANIFEST_DOWNLOAD_ATTEMPTS "${BURIN_HARN_MANIFEST_DOWNLOAD_ATTEMPTS:-2}"
    )"
    MANIFEST_DOWNLOAD_DELAY_SECONDS="$(
        positive_integer_or_die BURIN_HARN_MANIFEST_DOWNLOAD_DELAY_SECONDS "${BURIN_HARN_MANIFEST_DOWNLOAD_DELAY_SECONDS:-2}"
    )"
    if download_release_asset \
        "${MANIFEST_URL}" \
        "${DOWNLOAD_DIR}/${MANIFEST_NAME}" \
        "${MANIFEST_DOWNLOAD_ATTEMPTS}" \
        "${MANIFEST_DOWNLOAD_DELAY_SECONDS}"; then
        manifest_expected_sha="$(manifest_sha256 "${DOWNLOAD_DIR}/${MANIFEST_NAME}" "${ARCH}" || true)"
        if [ -n "${manifest_expected_sha}" ]; then
            if [ -n "${PINNED_RELEASE_ARCHIVE_SHA256}" ] \
                && [ "${manifest_expected_sha}" != "${PINNED_RELEASE_ARCHIVE_SHA256}" ]; then
                echo "Release manifests disagree about ${ASSET} for ${VERSION}; refusing the pinned source runtime." >&2
                exit 1
            fi
            EXPECTED_SHA="${manifest_expected_sha}"
            EXPECTED_SHA_SOURCE="release-assets.json"
        fi
    fi

    # Fallback: the aggregate release-assets.json manifest may not exist yet when
    # a per-architecture archive was published incrementally (the harn release
    # uploads each arch as its build finishes and only writes the manifest +
    # SHA256SUMS at finalize). Verify against GitHub's server-computed asset
    # digest instead — it is attested by the same release and published the moment
    # the asset is, so it lets us install our architecture without waiting for the
    # whole fleet, with no loss of integrity. This is NOT the old "missing manifest
    # = trust anything" hole: an unverifiable archive still hits the hard refusal
    # below.
    if [ -z "${EXPECTED_SHA}" ]; then
        ASSET_DIGEST="$(release_asset_digest "${VERSION}" "${ASSET}" || true)"
        if [ -n "${ASSET_DIGEST}" ]; then
            if [ -n "${PINNED_RELEASE_ARCHIVE_SHA256}" ] \
                && [ "${ASSET_DIGEST}" != "${PINNED_RELEASE_ARCHIVE_SHA256}" ]; then
                echo "GitHub asset digest disagrees with candidate-manifest.json for ${ASSET}; refusing the pinned source runtime." >&2
                exit 1
            fi
            EXPECTED_SHA="${ASSET_DIGEST}"
            EXPECTED_SHA_SOURCE="GitHub asset digest"
        fi
    fi

    echo "Downloading ${URL}..."
    if [ -z "${EXPECTED_SHA}" ] \
        || ! harn_asset_cache_fetch "${URL}" "${DOWNLOAD_DIR}/${ASSET}" "${VERSION}" "${ARCH}" "${ASSET}" "${EXPECTED_SHA}"; then
        if ! download_release_asset "${URL}" "${DOWNLOAD_DIR}/${ASSET}"; then
            fetch_harn_abort_if_no_space
            if [ -n "${PINNED_RELEASE_SOURCE_REVISION}" ] && ! harn_source_builds_allowed; then
                echo "The verified prebuilt Harn binary for ${VERSION}@${PINNED_RELEASE_SOURCE_REVISION} (${ARCH}) is unavailable; source builds are disabled for this fetch." >&2
                exit 3
            fi
            echo "Release asset ${ASSET} for ${VERSION} could not be downloaded. Retry once the Harn release has published it." >&2
            exit 1
        fi
        if [ -z "${EXPECTED_SHA}" ]; then
            echo "ERROR: missing or empty release-assets.json manifest for ${VERSION}." >&2
            echo "Refusing to install ${ASSET} without a verified sha256." >&2
            echo "Wait for the upstream release to publish release-assets.json." >&2
            exit 1
        fi
        ACTUAL_SHA="$(sha256_hex "${DOWNLOAD_DIR}/${ASSET}")"
        if [ "${EXPECTED_SHA}" != "${ACTUAL_SHA}" ]; then
            echo "SHA256 mismatch for ${ASSET}: expected ${EXPECTED_SHA}, got ${ACTUAL_SHA}" >&2
            exit 1
        fi
    fi
    if [ "${EXPECTED_SHA_SOURCE}" = "GitHub asset digest" ]; then
        echo "Verified SHA256 (${ASSET}) against GitHub asset digest — manifest not yet published (incremental per-arch release)"
    else
        echo "Verified SHA256 (${ASSET})"
    fi
fi

echo "Extracting..."
if ! extract_archive "${DOWNLOAD_DIR}/${ASSET}" "${DOWNLOAD_DIR}"; then
    fetch_harn_abort_if_no_space
    echo "fetch-harn: failed to extract ${ASSET}" >&2
    exit 1
fi

# Install one multicall binary and relative aliases for the DAP/LSP entrypoints.
src_file="${DOWNLOAD_DIR}/harn${EXE_SUFFIX}"
if [ ! -f "${src_file}" ]; then
    echo "Missing harn${EXE_SUFFIX} in ${ASSET}" >&2
    exit 1
fi
harn_asset_cache_install_runtime "${src_file}" "${DEST}" "${EXE_SUFFIX}"
if [ -n "${PINNED_RELEASE_SOURCE_REVISION}" ]; then
    write_bundle_source_revision "${PINNED_RELEASE_SOURCE_REVISION}"
else
    clear_bundle_source_revision
fi
clear_bundle_release_receipt
ensure_macos_codesigned "${DEST}/harn${EXE_SUFFIX}"
harn_bundle_smoke_multicall_dispatch "${DEST}" "${EXE_SUFFIX}"

# Post-install version assertion (issue #83). A stale GitHub/CDN asset (or a
# transient mid-publish state during an incremental per-arch release) once let
# this script install a 0.8.72 binary under a v0.8.73 request: the requested
# tag downloaded, verified, and smoke-passed, but the bytes were a stale build.
# Release pins require their exact version. An attested source pin can name a
# newer development version, but never one below its nearest release tag.
expected_version="${REQUESTED_VERSION#v}"
installed_actual="$("${DEST}/harn${EXE_SUFFIX}" --version 2>/dev/null | awk 'NR==1 {print $NF}')"
if ! installed_version_satisfies_pin "${installed_actual}"; then
    echo "ERROR: installed harn version mismatch after fetch." >&2
    echo "  Requested: ${REQUESTED_VERSION} (expected ${expected_version})" >&2
    echo "  Installed binary reports: ${installed_actual:-<none>}" >&2
    echo "  This usually means a stale or mid-publish release asset was" >&2
    echo "  downloaded. Re-run once the release has fully published, or set" >&2
    echo "  BURIN_HARN_FETCH_FORCE=1 to bypass the fast-path cache." >&2
    exit 1
fi
echo "  Verified installed harn version satisfies requested pin (${REQUESTED_VERSION})"

harn_release_receipt_write_verified \
    "${DEST}/harn${EXE_SUFFIX}" \
    "${VERSION}" \
    "${ARCH}" \
    "${EXPECTED_SHA}" \
    "${PINNED_RELEASE_SOURCE_REVISION}" \
    "$(if [ "${CANDIDATE_REHEARSAL}" -eq 1 ]; then echo candidate_rehearsal; else echo qualified; fi)" \
    "${BURIN_HARN_RELEASE_PRODUCER_RUN:-}" "${BURIN_HARN_RELEASE_PRODUCER_ATTEMPT:-}"
echo "  Recorded verified release artifact identity"

echo "  Installed harn${EXE_SUFFIX} ($(du -h "${DEST}/harn${EXE_SUFFIX}" | cut -f1))"
echo "  Linked harn-dap${EXE_SUFFIX} -> harn${EXE_SUFFIX}"
echo "  Linked harn-lsp${EXE_SUFFIX} -> harn${EXE_SUFFIX}"

echo "Done. Binaries in ${DEST}/"
ls -lh "${DEST}/"

# Optionally update PATH binaries (e.g. ~/.cargo/bin/harn) so direct shell
# invocations match the version bundled with this checkout. Keep this opt-in:
# scripts should use repo-local harnw, and a temporary worktree must not
# silently downgrade/upgrade another checkout's global shim.
if [ "${CANDIDATE_REHEARSAL}" -eq 0 ]; then
    install_path_harn_bundle_from_file \
        --source-file "${src_file}" \
        --verify-codesign \
        --release-version "${VERSION}" \
        --release-archive-sha256 "${EXPECTED_SHA}"
fi
