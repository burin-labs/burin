#!/bin/bash

# Materialize a repository's exact Harn dependency graph. The caller owns
# selecting and validating the runtime; this module owns package-manifest
# validation and the frozen install contract.
harn_install_locked_packages() {
    local repo_root="$1"
    local harn_bin="$2"

    if [ ! -f "${repo_root}/harn.toml" ] && [ ! -f "${repo_root}/harn.lock" ]; then
        return 0
    fi
    if [ ! -f "${repo_root}/harn.toml" ] || [ ! -f "${repo_root}/harn.lock" ]; then
        echo "Both harn.toml and harn.lock are required for a frozen Harn package install." >&2
        return 1
    fi
    if [ ! -x "${harn_bin}" ]; then
        echo "Cannot install Harn packages: bundled runtime is missing at ${harn_bin}." >&2
        return 1
    fi

    echo "Installing frozen Harn package dependencies..."
    if ! (cd "${repo_root}" && "${harn_bin}" install --frozen); then
        return 1
    fi
    harn_verify_materialized_packages "${repo_root}" "${harn_bin}"
}

# Prove the published generation actually realizes harn.lock before anything
# consumes it.
#
# `harn install` reports success on the count of packages it copied, not on the
# tree it produced: it copies each package out of the shared cache holding no
# lock on the source, so a concurrent writer can make that copy lossy without
# any step returning an error. Publishing then renames whatever it was handed,
# and readers only re-check the lockfile digest, never the package tree. A
# package missing a single file is therefore served as valid, and surfaces much
# later as `No such file or directory` on some unrelated import — naming a path
# instead of a cause, in whichever test happened to import it first.
#
# `harn package doctor` recomputes each materialized package's content hash
# against its lock entry, so it is the check that sees this. Run it here, at the
# seam that owns the frozen-install contract, rather than in each CI job: every
# caller gets the guarantee, and the failure names the package.
harn_verify_materialized_packages() {
    local repo_root="$1"
    local harn_bin="$2"
    local attempt
    local report

    for attempt in 1 2; do
        if report="$(cd "${repo_root}" && "${harn_bin}" package doctor 2>&1)"; then
            return 0
        fi
        if [ "${attempt}" -eq 1 ]; then
            echo "Materialized Harn packages do not match harn.lock; refetching once..." >&2
            printf '%s\n' "${report}" >&2
            if ! (cd "${repo_root}" && "${harn_bin}" install --frozen --refetch all >&2); then
                echo "Refetch of Harn package dependencies failed." >&2
                return 1
            fi
        fi
    done

    echo "Harn package dependencies are still incomplete after a refetch:" >&2
    printf '%s\n' "${report}" >&2
    return 1
}

# Read the active immutable generation without installing or repairing packages.
harn_prepared_package_generation() {
    local repo_root="$1"
    local state_root="${repo_root}/.harn"
    local pointer="${state_root}/package-current.toml"
    local publication_lock="${state_root}/package-generation.lock"
    local generation
    local generation_root

    # These two conditions used to print the same sentence, and they mean
    # opposite things. No state root at all is a checkout that has never
    # bootstrapped, and `./scripts/fetch-harn.sh` is the whole answer. A state
    # root that exists without an active pointer means `harn install --frozen`
    # just reported success and published nothing — a broken frozen install,
    # which a caller must not absorb as "not installed yet" and re-fetch its way
    # around on every run (#6323).
    if [ ! -f "${pointer}" ] || [ ! -f "${publication_lock}" ]; then
        if [ ! -d "${state_root}" ]; then
            echo "No frozen Harn install has run in ${repo_root}: ${state_root} does not exist." >&2
            echo "Run ./scripts/fetch-harn.sh from ${repo_root} to bootstrap this checkout." >&2
            return 1
        fi
        echo "Frozen Harn install did not publish an active package generation." >&2
        echo "The install reported success, so ${state_root} is broken rather than unbootstrapped." >&2
        [ -f "${pointer}" ] || echo "  missing: ${pointer}" >&2
        [ -f "${publication_lock}" ] || echo "  missing: ${publication_lock}" >&2
        return 1
    fi
    generation="$(sed -n 's/^generation = "\([^"]*\)"$/\1/p' "${pointer}")"
    if [[ ! "${generation}" =~ ^generation-[A-Za-z0-9_-]+$ ]]; then
        echo "Frozen Harn install published an invalid generation id: ${generation}" >&2
        return 1
    fi
    generation_root="${state_root}/package-generations/${generation}"
    if [ ! -f "${generation_root}/generation.toml" ] \
        || [ ! -f "${generation_root}/harn.lock" ] \
        || [ ! -f "${generation_root}/lease.lock" ] \
        || [ ! -d "${generation_root}/packages" ]; then
        echo "Frozen Harn install published an incomplete generation: ${generation_root}" >&2
        return 1
    fi
    printf '%s\n' "${generation_root}"
}

# Dependency aliases declared in a manifest's [dependencies] table, sorted.
harn_manifest_dependency_aliases() {
    awk '
        /^\[dependencies\][[:space:]]*$/ { active = 1; next }
        active && /^\[/ { exit }
        active && /^[[:space:]]*[A-Za-z0-9_-]+[[:space:]]*=/ {
            sub(/^[[:space:]]*/, ""); sub(/[[:space:]]*=.*/, ""); print
        }
    ' "$1" | LC_ALL=C sort
}

harn_manifest_dependency_row() {
    awk -v alias="$2" '
        /^\[dependencies\][[:space:]]*$/ { active = 1; next }
        active && /^\[/ { exit }
        active && $0 ~ "^[[:space:]]*" alias "[[:space:]]*=" { print }
    ' "$1"
}

# Root dependencies that the bundled pipelines import. The rest serve only
# checkout scripts and CI, so the runtime package boundary leaves them out.
harn_pipeline_imported_dependency_aliases() {
    local repo_root="$1" alias
    local pipelines="${repo_root}/Sources/BurinCore/Resources/pipelines"
    [ -d "${pipelines}" ] || return 0
    while IFS= read -r alias; do
        if grep -rqE --include='*.harn' --exclude-dir=tests \
            "(import|from)[[:space:]]+([^\"]*[[:space:]])?\"${alias}(/[^\"]*)?\"" "${pipelines}"; then
            printf '%s\n' "${alias}"
        fi
    done < <(harn_manifest_dependency_aliases "${repo_root}/harn.toml")
}

# The runtime manifest must declare exactly the imported root dependencies,
# each pinned by the same row as the root manifest.
harn_check_runtime_dependency_projection() {
    local repo_root="$1"
    local runtime_manifest="${repo_root}/Sources/BurinCore/Resources/harn-runtime.toml"
    local declared imported alias
    declared="$(harn_manifest_dependency_aliases "${runtime_manifest}")"
    imported="$(harn_pipeline_imported_dependency_aliases "${repo_root}")"
    if [ "${declared}" != "${imported}" ]; then
        echo "harn-runtime.toml must declare exactly the root dependencies bundled pipelines import." >&2
        echo "  imported: $(printf '%s' "${imported}" | tr '\n' ' ')" >&2
        echo "  declared: $(printf '%s' "${declared}" | tr '\n' ' ')" >&2
        return 1
    fi
    while IFS= read -r alias; do
        [ -n "${alias}" ] || continue
        if [ "$(harn_manifest_dependency_row "${runtime_manifest}" "${alias}")" != \
            "$(harn_manifest_dependency_row "${repo_root}/harn.toml" "${alias}")" ]; then
            echo "harn-runtime.toml must pin ${alias} exactly as harn.toml does." >&2
            return 1
        fi
    done <<< "${declared}"
}

# Project the runtime package boundary into a distributable resource directory.
# Its lock and immutable generation are derived from the checkout's prepared
# ones by removing the dependencies the runtime manifest leaves out, so every
# shipped package is the exact locked bytes proven during bootstrap.
harn_project_locked_package_generation() {
    local repo_root="$1"
    local destination="$2"
    local harn_bin="$3"
    local state_root="${repo_root}/.harn"
    local runtime_manifest="${repo_root}/Sources/BurinCore/Resources/harn-runtime.toml"
    local pointer="${state_root}/package-current.toml"
    local publication_lock="${state_root}/package-generation.lock"
    local expected_destination="${repo_root}/Sources/BurinCore/Resources/harn-package-state"
    local generation generation_root staging validation_root alias
    local backup=""

    if [ "${destination}" != "${expected_destination}" ]; then
        echo "Refusing to project Harn packages outside ${expected_destination}." >&2
        return 1
    fi
    if [ ! -f "${repo_root}/harn.toml" ] && [ ! -f "${repo_root}/harn.lock" ]; then
        rm -rf "${destination}"
        return 0
    fi
    generation_root="$(harn_prepared_package_generation "${repo_root}")" || return 1
    generation="$(basename "${generation_root}")"
    if [ ! -f "${runtime_manifest}" ] || [ ! -x "${harn_bin}" ]; then
        echo "Runtime package validation inputs are missing." >&2
        return 1
    fi
    harn_check_runtime_dependency_projection "${repo_root}" || return 1
    validation_root="$(mktemp -d "${TMPDIR:-/tmp}/burin-runtime-package.XXXXXX")" || return 1
    # Start from the exact packages already prepared for this checkout. Offline
    # removal and the frozen install rewrite that immutable generation; they
    # cannot create one in an otherwise empty root.
    if ! mkdir -p "${validation_root}/.harn/package-generations" \
        || ! cp "${repo_root}/harn.toml" "${repo_root}/harn.lock" "${validation_root}/" \
        || ! cp "${pointer}" "${publication_lock}" "${validation_root}/.harn/" \
        || ! cp -R "${generation_root}" "${validation_root}/.harn/package-generations/${generation}"; then
        rm -rf "${validation_root}"
        return 1
    fi
    while IFS= read -r alias; do
        if ! harn_manifest_dependency_aliases "${runtime_manifest}" | grep -Fxq -- "${alias}" \
            && ! (cd "${validation_root}" && "${harn_bin}" remove "${alias}" >/dev/null); then
            rm -rf "${validation_root}"
            echo "Could not drop ${alias} from the runtime package boundary." >&2
            return 1
        fi
    done < <(harn_manifest_dependency_aliases "${repo_root}/harn.toml")
    if ! cp "${runtime_manifest}" "${validation_root}/harn.toml" \
        || ! (cd "${validation_root}" && "${harn_bin}" install --frozen --offline >/dev/null); then
        rm -rf "${validation_root}"
        echo "Bundled runtime dependencies do not match the authoritative harn.lock." >&2
        return 1
    fi
    if ! generation_root="$(harn_prepared_package_generation "${validation_root}")"; then
        rm -rf "${validation_root}"
        return 1
    fi
    generation="$(basename "${generation_root}")"
    pointer="${validation_root}/.harn/package-current.toml"
    publication_lock="${validation_root}/.harn/package-generation.lock"

    if ! mkdir -p "$(dirname "${destination}")" \
        || ! staging="$(mktemp -d "${destination}.tmp.XXXXXX")"; then
        rm -rf "${validation_root}"
        return 1
    fi
    if ! mkdir -p "${staging}/project" "${staging}/state/package-generations" \
        || ! cp "${validation_root}/harn.lock" "${staging}/project/harn.lock" \
        || ! cp "${pointer}" "${staging}/state/package-current.toml" \
        || ! cp "${publication_lock}" "${staging}/state/package-generation.lock" \
        || ! cp -R "${generation_root}" "${staging}/state/package-generations/${generation}"; then
        rm -rf "${staging}" "${validation_root}"
        return 1
    fi
    rm -rf "${validation_root}"
    if ! : > "${staging}/.gitkeep"; then
        rm -rf "${staging}"
        return 1
    fi
    if [ -e "${destination}" ] || [ -L "${destination}" ]; then
        backup="$(mktemp -d "${destination}.previous.XXXXXX")" || {
            rm -rf "${staging}"
            return 1
        }
        if ! rmdir "${backup}" || ! mv "${destination}" "${backup}"; then
            rm -rf "${staging}"
            return 1
        fi
    fi
    if ! mv "${staging}" "${destination}"; then
        if [ -n "${backup}" ] && ! mv "${backup}" "${destination}"; then
            echo "Package projection replacement and rollback failed; previous generation preserved at ${backup}." >&2
        fi
        rm -rf "${staging}"
        return 1
    fi
    if [ -n "${backup}" ] && ! rm -rf "${backup}"; then
        echo "Package projection published; previous generation cleanup failed at ${backup}." >&2
        return 1
    fi
    echo "Projected frozen Harn package generation ${generation} for the Burin runtime."
}

# Copy only the selected prepared generation into a private index snapshot.
# The runtime owns lock/content validation; this path never installs or repairs.
harn_copy_prepared_packages() {
    local repo_root="$1" destination="$2" harn_bin="$3"
    local generation_root generation
    if [ ! -f "${destination}/harn.toml" ] && [ ! -f "${destination}/harn.lock" ]; then
        return 0
    fi
    generation_root="$(harn_prepared_package_generation "${repo_root}")" || return 1
    generation="$(basename "${generation_root}")"
    # shellcheck source=scripts/lib/harn-pin-status.sh
    . "$(dirname "${BASH_SOURCE[0]}")/harn-pin-status.sh"
    unset BURIN_HARN_ALLOW_VERSION_ONLY_RUNTIME
    harn_pin_load_expected "${destination}"
    if [ "$(harn_pin_status "${harn_bin}")" != matches ]; then
        echo "Index projection checks require the exact prepared Harn runtime; run pnpm run setup:worktree." >&2
        return 1
    fi
    mkdir -p "${destination}/.harn/package-generations" || return 1
    if ! { cp "${repo_root}/.harn/package-current.toml" "${repo_root}/.harn/package-generation.lock" "${destination}/.harn/" \
        && cp -R "${generation_root}" "${destination}/.harn/package-generations/${generation}" \
        && (cd "${destination}" && "${harn_bin}" package doctor); }; then
        echo "Prepared packages do not satisfy the indexed manifest and lock; run pnpm run setup:worktree." >&2
        return 1
    fi
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
    if [ "${1:-}" != --copy-prepared ] || [ "$#" -ne 4 ]; then
        echo "usage: $0 --copy-prepared <prepared-root> <index-snapshot> <runtime>" >&2
        exit 2
    fi
    harn_copy_prepared_packages "$2" "$3" "$4"
fi
