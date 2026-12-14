#!/bin/bash
#
# Precompile a Harn source tree into adjacent content-addressed bytecode
# artifacts so a cold `harn run` on a fresh machine loads bytecode instead of
# parsing/typechecking/compiling the whole tree. Sourced by scripts/fetch-harn.sh
# (which runs it after installing the pinned binary) and exercised directly by
# scripts/tests/test_fetch_harn_precompile.sh.
#
# The mechanism (verified against the exact pinned runtime):
#   * `harn precompile <dir>` writes bytecode, module and interface artifacts
#     next to each `.harn` source; the shared artifact contract owns the suffixes.
#   * The run path auto-loads an artifact adjacent to its source (proven: with
#     an empty bytecode cache, a run HITS on the adjacent artifact alone and
#     MISSES once it is removed).
#   * The cache is content-addressed, so an edited source misses its now-stale
#     artifact and recompiles — artifacts are purely additive, never
#     authoritative. Regeneration is staged outside the source tree so a
#     partial best-effort compile cannot destroy useful restored artifacts.
#   * Artifacts are produced by the exact binary passed in, so the codegen
#     fingerprint always matches at run time.
#
# The stamp skips an exact tree. On a changed tree Harn validates each restored
# output against its source, imports, and compiler identity before reusing it.
# The stamp owns runtime, frozen package context, sources and installed artifacts;
# the compiler owns the per-file decision beneath that aggregate identity.

BURIN_PRECOMPILE_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/lib/harn-bytecode-artifact-contract.sh
. "${BURIN_PRECOMPILE_LIB_DIR}/harn-bytecode-artifact-contract.sh"
# shellcheck source=scripts/lib/precompile-cache.sh
. "${BURIN_PRECOMPILE_LIB_DIR}/precompile-cache.sh"
# shellcheck source=scripts/lib/harn-precompile-roots.sh
. "${BURIN_PRECOMPILE_LIB_DIR}/harn-precompile-roots.sh"

harn_precompile_requested() {
    [ "${BURIN_SKIP_HARN_PRECOMPILE:-0}" != "1" ]
}

harn_precompile_source_digest() {
    harn_bytecode_digest_tree "$1" '*.harn'
}

harn_precompile_tree_digest() {
    harn_bytecode_digest_tree "$1" '*'
}

harn_precompile_context_digest() {
    local input digest
    local digests=()
    for input in "$@"; do
        if [ -f "${input}" ]; then
            digest="$(harn_bytecode_sha256_file "${input}")" || return 1
            digests+=("file:${digest}")
        elif [ -d "${input}" ]; then
            digest="$(harn_precompile_source_digest "${input}")" || return 1
            digests+=("tree:${digest}")
        else
            return 1
        fi
    done
    harn_bytecode_digest_values \
        ${digests[@]+"${digests[@]}"} \
        "HARN_DISABLE_OPTIMIZATIONS=${HARN_DISABLE_OPTIMIZATIONS:-}"
}

harn_precompile_canonical_path() {
    local path="$1"
    if [ -d "${path}" ]; then
        (cd "${path}" && pwd -P)
    elif [ -f "${path}" ]; then
        local parent base
        parent="$(cd "$(dirname "${path}")" && pwd -P)" || return 1
        base="$(basename "${path}")"
        printf '%s/%s\n' "${parent}" "${base}"
    else
        return 1
    fi
}

harn_precompile_workspace_relative_path() {
    local workspace_root="$1" input="$2"
    local canonical_root canonical_input
    canonical_root="$(harn_precompile_canonical_path "${workspace_root}")" || return 1
    canonical_input="$(harn_precompile_canonical_path "${input}")" || return 1
    case "${canonical_input}" in
        "${canonical_root}") printf '.\n' ;;
        "${canonical_root}"/*) printf '%s\n' "${canonical_input#"${canonical_root}"/}" ;;
        *) return 1 ;;
    esac
}

harn_precompile_copy_workspace_path() {
    local live_root="$1" frozen_root="$2" input="$3"
    local relative destination
    relative="$(harn_precompile_workspace_relative_path "${live_root}" "${input}")" \
        || return 1
    destination="${frozen_root}/${relative}"
    if [ -d "${input}" ]; then
        mkdir -p "${destination}" || return 1
        harn_precompile_copy_snapshot_tree "${input}" "${destination}"
    else
        mkdir -p "$(dirname "${destination}")" || return 1
        cp "${input}" "${destination}"
    fi
}

# A frozen workspace owns independent bytes, including files reached through a
# source-tree symlink. Cache artifacts intentionally use a different clone/copy
# helper because their symlinks (if any) must remain inert data, not traverse a
# mutable path while being installed.
harn_precompile_copy_snapshot_tree() {
    local source_dir="$1" destination_dir="$2"
    mkdir -p "${destination_dir}"
    case "$(uname -s)" in
        Darwin)
            cp -cRL "${source_dir}/." "${destination_dir}/" 2>/dev/null && return 0
            ;;
        Linux)
            cp --reflink=auto -RL "${source_dir}/." "${destination_dir}/" 2>/dev/null \
                && return 0
            ;;
    esac
    cp -RL "${source_dir}/." "${destination_dir}/"
}

harn_precompile_active_package_generation() {
    local state_root="$1" pointer="${1}/package-current.toml"
    local generation
    [ -f "${pointer}" ] || return 1
    generation="$(sed -n 's/^generation = "\([^"]*\)"$/\1/p' "${pointer}")"
    case "${generation}" in
        generation-[A-Za-z0-9_-]*) ;;
        *) return 1 ;;
    esac
    [ -f "${state_root}/package-generation.lock" ] || return 1
    [ -f "${state_root}/package-generations/${generation}/generation.toml" ] || return 1
    [ -f "${state_root}/package-generations/${generation}/harn.lock" ] || return 1
    [ -f "${state_root}/package-generations/${generation}/lease.lock" ] || return 1
    [ -d "${state_root}/package-generations/${generation}/packages" ] || return 1
    printf '%s\n' "${generation}"
}

harn_precompile_package_state_digest() {
    local state_root="$1" generation generation_root lock_digest source_digest
    generation="$(harn_precompile_active_package_generation "${state_root}")" || return 1
    generation_root="${state_root}/package-generations/${generation}"
    lock_digest="$(harn_bytecode_sha256_file "${generation_root}/harn.lock")" \
        || return 1
    source_digest="$(harn_precompile_source_digest "${generation_root}/packages")" \
        || return 1
    # The generation name, pointer, lease, and package-local `.harn` state are
    # publication/runtime details, not compiler inputs. A frozen install gives
    # identical package source a fresh opaque generation and absolute paths in
    # store.json; hashing that churn forced an unchanged fetch to rebuild every
    # pipeline tree. Keep the owning identity exact over the resolved lock and
    # every compiler-visible `.harn` path/body instead.
    harn_bytecode_digest_values "lock:${lock_digest}" "source:${source_digest}"
}

harn_precompile_copy_active_package_generation() {
    local live_state="$1" frozen_state="$2" generation
    generation="$(harn_precompile_active_package_generation "${live_state}")" || return 1
    mkdir -p "${frozen_state}/package-generations" || return 1
    cp "${live_state}/package-current.toml" "${frozen_state}/package-current.toml" \
        || return 1
    cp "${live_state}/package-generation.lock" "${frozen_state}/package-generation.lock" \
        || return 1
    harn_precompile_copy_snapshot_tree \
        "${live_state}/package-generations/${generation}" \
        "${frozen_state}/package-generations/${generation}"
}

harn_precompile_exact_context_digest() {
    local package_state="$1"
    shift
    local context_digest package_digest
    context_digest="$(harn_precompile_context_digest "$@")" || return 1
    if [ -n "${package_state}" ]; then
        package_digest="$(harn_precompile_package_state_digest "${package_state}")" \
            || return 1
        harn_bytecode_digest_values "${context_digest}" "package:${package_digest}"
    else
        printf '%s\n' "${context_digest}"
    fi
}

harn_precompile_inputs_match() {
    local live_harn_bin="$1" live_source_dir="$2" live_package_state="$3"
    local expected_runtime_digest="$4" expected_context_digest="$5" expected_source_digest="$6"
    shift 6
    local runtime_digest context_digest source_digest
    runtime_digest="$(harn_bytecode_sha256_file "${live_harn_bin}" 2>/dev/null || true)"
    source_digest="$(harn_precompile_source_digest "${live_source_dir}" 2>/dev/null || true)"
    context_digest="$(harn_precompile_exact_context_digest \
        "${live_package_state}" "$@" 2>/dev/null || true)"
    [ "${runtime_digest}" = "${expected_runtime_digest}" ] \
        && [ "${context_digest}" = "${expected_context_digest}" ] \
        && [ "${source_digest}" = "${expected_source_digest}" ]
}

# Restores can contain outputs whose sources have since been deleted. Keep
# useful partial output for existing sources, but never publish an orphan under
# a current source stamp. Check discovery itself before trusting an empty list.
harn_precompile_remove_orphans() {
    local source_dir="$1" manifest artifact removed=0 status=0
    manifest="$(mktemp "${TMPDIR:-/tmp}/burin-harn-artifacts.XXXXXX")" || return 1
    if ! harn_bytecode_find_artifacts "${source_dir}" > "${manifest}"; then
        rm -f "${manifest}"
        return 1
    fi
    while IFS= read -r -d '' artifact; do
        if [ ! -f "${artifact%.*}.harn" ]; then
            if ! rm -f -- "${artifact}"; then status=1; break; fi
            removed=$((removed + 1))
        fi
    done < "${manifest}"
    rm -f "${manifest}"
    if [ "${removed}" -gt 0 ]; then
        echo "  Removed ${removed} restored Harn artifacts with no source"
    fi
    return "${status}"
}

harn_precompile_install_staged() {
    local staging_dir="$1" live_harn_bin="$2" live_source_dir="$3" stamp_path="$4"
    local stamp_value="$5" live_package_state="$6" expected_runtime_digest="$7"
    local expected_context_digest="$8" expected_source_digest="$9"
    shift 9
    local live_context_inputs=("$@")

    harn_precompile_inputs_match \
        "${live_harn_bin}" "${live_source_dir}" "${live_package_state}" \
        "${expected_runtime_digest}" "${expected_context_digest}" "${expected_source_digest}" \
        "${live_context_inputs[@]+"${live_context_inputs[@]}"}" || return 1
    harn_bytecode_copy_tree "${staging_dir}" "${live_source_dir}" || return 1
    harn_precompile_remove_orphans "${live_source_dir}" || return 1
    harn_precompile_inputs_match \
        "${live_harn_bin}" "${live_source_dir}" "${live_package_state}" \
        "${expected_runtime_digest}" "${expected_context_digest}" "${expected_source_digest}" \
        "${live_context_inputs[@]+"${live_context_inputs[@]}"}" || return 1
    local artifact_digest
    artifact_digest="$(harn_bytecode_digest_artifacts "${live_source_dir}")" || return 1
    printf '%s %s\n' "${stamp_value}" "${artifact_digest}" > "${stamp_path}"
}

# Harn looks for reusable artifacts at --out, not beside the input snapshot.
# Seed only regular artifacts belonging to a source in the frozen tree. These
# are candidates, not trusted output: Harn validates both files in each pair
# before reuse. Keep the frozen source tree free of adjacent bytecode so import
# analysis cannot consume an unvalidated restored artifact there.
harn_precompile_seed_output() {
    local frozen_source_dir="$1" live_source_dir="$2" staging_dir="$3"
    local source relative relative_artifact suffix candidate destination count=0
    while IFS= read -r -d '' source; do
        relative="${source#"${frozen_source_dir}"/}"
        for suffix in "${BURIN_HARN_BYTECODE_EXTENSIONS[@]}"; do
            relative_artifact="${relative%.harn}.${suffix}"
            candidate="${live_source_dir}/${relative_artifact}"
            destination="${staging_dir}/${relative_artifact}"
            if [ -f "${candidate}" ] && [ ! -L "${candidate}" ]; then
                if mkdir -p "$(dirname "${destination}")" \
                    && cp -p "${candidate}" "${destination}"; then
                    count=$((count + 1))
                fi
            fi
        done
    done < <(find "${frozen_source_dir}" -type f -name '*.harn' -print0)
    echo "  Seeded ${count} restored Harn artifact candidates into compiler output"
}

# Compile one live tree exclusively from a frozen workspace snapshot. Cache
# restores and compiler output use private staging; adjacent installation is
# allowed only while the live runtime/context/source identity still matches the
# frozen bytes, and the local stamp is the post-install commit record.
harn_precompile_tree_from_snapshot() {
    local live_harn_bin="$1" frozen_harn_bin="$2" frozen_workspace="$3"
    local live_source_dir="$4" frozen_source_dir="$5" stamp_path="$6"
    local live_package_state="$7" frozen_package_state="$8" cache_context_exact="$9"
    shift 9
    local context_count="$1"
    shift
    local live_context_inputs=() frozen_context_inputs=()
    local index
    for ((index = 0; index < context_count; index++)); do
        live_context_inputs+=("$1")
        shift
    done
    for ((index = 0; index < context_count; index++)); do
        frozen_context_inputs+=("$1")
        shift
    done

    local version_line artifact_contract source_digest runtime_digest context_digest
    local cache_context_digest stamp_value
    version_line="${BURIN_HARN_PRECOMPILE_VERSION_LINE:-$(
        "${frozen_harn_bin}" -V 2>/dev/null | head -1 || true
    )}"
    artifact_contract="${BURIN_HARN_PRECOMPILE_ARTIFACT_CONTRACT:-$(
        harn_bytecode_probe_contract "${frozen_harn_bin}" || true
    )}"
    source_digest="$(harn_precompile_source_digest "${frozen_source_dir}")" || return 0
    runtime_digest="$(harn_bytecode_sha256_file "${frozen_harn_bin}")" || return 0
    context_digest="$(harn_precompile_exact_context_digest \
        "${frozen_package_state}" ${frozen_context_inputs[@]+"${frozen_context_inputs[@]}"})" || return 0
    cache_context_digest="$(harn_bytecode_digest_values \
        "artifact_contract:${artifact_contract}" "compiler_context:${context_digest}")" || return 0
    stamp_value="${version_line} ${runtime_digest} ${context_digest} ${source_digest}"

    if [ -f "${stamp_path}" ] \
        && [ "$(cat "${stamp_path}" 2>/dev/null || true)" = \
            "${stamp_value} $(harn_bytecode_digest_artifacts "${live_source_dir}")" ] \
        && harn_precompile_inputs_match \
            "${live_harn_bin}" "${live_source_dir}" "${live_package_state}" \
            "${runtime_digest}" "${context_digest}" "${source_digest}" \
            "${live_context_inputs[@]+"${live_context_inputs[@]}"}"; then
        if ! harn_precompile_remove_orphans "${live_source_dir}"; then
            rm -f "${stamp_path}"
            return 1
        fi
        return 0
    fi

    local cache_entry="" cache_lease_id="" cache_lease_domain="" cache_lease_held=0
    local restore_dir=""
    if [ "${cache_context_exact}" -eq 1 ] \
        && harn_precompile_cache_enabled \
        && harn_bytecode_contract_is_relocatable "${artifact_contract}"; then
        cache_entry="$(harn_precompile_cache_entry \
            "${runtime_digest}" "${cache_context_digest}" "${source_digest}")" || cache_entry=""
        if [ -n "${cache_entry}" ]; then
            restore_dir="$(mktemp -d "${TMPDIR:-/tmp}/burin-harn-restore.XXXXXX")"
            if harn_precompile_cache_restore "${cache_entry}" "${restore_dir}" "${stamp_value}" \
                && harn_precompile_install_staged \
                    "${restore_dir}" "${live_harn_bin}" "${live_source_dir}" "${stamp_path}" \
                    "${stamp_value}" "${live_package_state}" "${runtime_digest}" \
                    "${context_digest}" "${source_digest}" "${live_context_inputs[@]+"${live_context_inputs[@]}"}"; then
                rm -rf "${restore_dir}"
                echo "  Restored shared Harn precompile for ${live_source_dir}"
                return 0
            fi
            rm -rf "${restore_dir}"
            if harn_precompile_cache_acquire_lease "${frozen_harn_bin}" "${cache_entry}"; then
                cache_lease_id="${BURIN_PRECOMPILE_CACHE_LEASE_ID}"
                cache_lease_domain="${BURIN_PRECOMPILE_CACHE_LEASE_DOMAIN}"
                cache_lease_held=1
                restore_dir="$(mktemp -d "${TMPDIR:-/tmp}/burin-harn-restore.XXXXXX")"
                if harn_precompile_cache_restore "${cache_entry}" "${restore_dir}" "${stamp_value}" \
                    && harn_precompile_install_staged \
                        "${restore_dir}" "${live_harn_bin}" "${live_source_dir}" "${stamp_path}" \
                        "${stamp_value}" "${live_package_state}" "${runtime_digest}" \
                        "${context_digest}" "${source_digest}" "${live_context_inputs[@]+"${live_context_inputs[@]}"}"; then
                    rm -rf "${restore_dir}"
                    harn_precompile_cache_release_lease \
                        "${frozen_harn_bin}" "${cache_lease_domain}" "${cache_lease_id}"
                    harn_precompile_cache_prune "${cache_entry}"
                    echo "  Restored shared Harn precompile for ${live_source_dir}"
                    return 0
                fi
                rm -rf "${restore_dir}"
            else
                echo "  Shared Harn precompile cache remained busy; compiling locally" >&2
            fi
        fi
    fi

    echo "Precompiling Harn sources under ${live_source_dir} (${version_line})..."
    local start_ts="${SECONDS}" staging_dir precompile_status module_count installed=0
    local orphan_cleanup_failed=0
    staging_dir="$(mktemp -d "${TMPDIR:-/tmp}/burin-harn-precompile.XXXXXX")"
    harn_precompile_seed_output "${frozen_source_dir}" "${live_source_dir}" "${staging_dir}"
    precompile_status=0
    (cd "${frozen_workspace}" \
        && "${frozen_harn_bin}" precompile --keep-going \
            --jobs "${BURIN_HARN_PRECOMPILE_JOBS:-1}" --out "${staging_dir}" \
            "${frozen_source_dir}") || precompile_status=$?
    module_count="$(find "${staging_dir}" -name '*.harnbc' 2>/dev/null | wc -l | tr -d '[:space:]')"

    # Orphan removal is a live-tree invariant, not a successful-compile side
    # effect. A compiler can fail before producing any staged output, and that
    # must not leave bytecode for sources that no longer exist beside the
    # current tree. Run it independently before deciding whether staged output
    # is usable; the install helper repeats it after copying to close the race
    # where a source disappears during installation.
    if ! harn_precompile_remove_orphans "${live_source_dir}"; then
        orphan_cleanup_failed=1
    fi

    if [ "${orphan_cleanup_failed}" -eq 0 ] \
        && harn_bytecode_artifact_tree_valid "${staging_dir}" \
        && harn_precompile_install_staged \
        "${staging_dir}" "${live_harn_bin}" "${live_source_dir}" "${stamp_path}" \
        "${stamp_value}" "${live_package_state}" "${runtime_digest}" \
        "${context_digest}" "${source_digest}" "${live_context_inputs[@]+"${live_context_inputs[@]}"}"; then
        installed=1
        # A source that failed to compile keeps its seeded artifact from an
        # earlier compiler, so a partial compile installs but never stamps.
        if [ "${precompile_status}" -ne 0 ]; then
            rm -f "${stamp_path}"
        fi
    else
        echo "  Harn precompile output or live inputs changed before or during installation; discarded the local stamp for ${live_source_dir}" >&2
        rm -f "${stamp_path}"
        # If installation itself lost the cleanup race, make one final attempt
        # before returning. A failed final cleanup is not a best-effort compile
        # miss: it leaves stale executable artifacts and must fail the caller.
        if ! harn_precompile_remove_orphans "${live_source_dir}"; then
            orphan_cleanup_failed=1
        fi
    fi

    if [ "${installed}" -eq 1 ] && [ "${cache_lease_held}" -eq 1 ] \
        && [ "${precompile_status}" -eq 0 ]; then
        harn_precompile_cache_publish "${cache_entry}" "${staging_dir}" "${stamp_value}" \
            || true
    fi
    if [ "${cache_lease_held}" -eq 1 ]; then
        harn_precompile_cache_release_lease \
            "${frozen_harn_bin}" "${cache_lease_domain}" "${cache_lease_id}"
        harn_precompile_cache_prune "${cache_entry}"
    fi
    rm -rf "${staging_dir}"

    if [ "${orphan_cleanup_failed}" -ne 0 ]; then
        return 1
    elif [ "${installed}" -eq 0 ]; then
        return 0
    elif [ "${precompile_status}" -eq 0 ]; then
        echo "  Precompiled ${module_count} modules in $((SECONDS - start_ts))s (adjacent artifacts, auto-loaded at run time)"
    else
        echo "  Precompiled ${module_count} reusable modules in $((SECONDS - start_ts))s; failed sources fall back to runtime compilation and the tree stays unstamped." >&2
    fi
    return 0
}

# precompile_harn_tree <harn_bin> <source_dir> <stamp_path> [context_input...]
#
# Always returns 0 (the step is best-effort and additive): a missing runtime,
# a missing subcommand, an opt-out, or a compile error each degrade to "runtime
# compiles from source on first run" rather than failing the caller.
precompile_harn_tree() {
    local harn_bin="$1"
    local source_dir="$2"
    local stamp_path="$3"
    shift 3
    if [ ! -d "${source_dir}" ] || [ ! -x "${harn_bin}" ]; then
        return 0
    fi
    local context_args=() context_input
    for context_input in "$@"; do
        [ -d "${context_input}" ] || [ -f "${context_input}" ] || return 0
        context_args+=(--context "${context_input}")
    done
    precompile_harn_trees "${harn_bin}" ${context_args[@]+"${context_args[@]}"} \
        -- "${source_dir}" "${stamp_path}"
}

# precompile_harn_trees <harn_bin> [--context <path>]... --
#     [<source_dir> <stamp_path>]...
#
# Parse one positive decimal worker knob without letting shell arithmetic
# reinterpret a padded value as octal or overflow on an unbounded override.
# 1024 is above any useful local fan-out while remaining representable by every
# Bash arithmetic path this value reaches. A padded zero is invalid; 08
# normalizes to 8.
harn_precompile_positive_integer() {
    local name="$1" requested="$2" fallback="$3" maximum=1024
    case "${requested}" in
        ""|*[!0-9]*)
            echo "${name} must be a positive integer; using ${fallback}" >&2
            printf '%s\n' "${fallback}"
            return 0
            ;;
    esac
    while [ "${requested#0}" != "${requested}" ]; do
        requested="${requested#0}"
    done
    if [ -z "${requested}" ]; then
        echo "${name} must be a positive integer; using ${fallback}" >&2
        requested="${fallback}"
    elif [ "${#requested}" -gt "${#maximum}" ] \
        || { [ "${#requested}" -eq "${#maximum}" ] && [ "${requested}" -gt "${maximum}" ]; }; then
        echo "${name} must be at most ${maximum}; using ${fallback}" >&2
        requested="${fallback}"
    fi
    printf '%s\n' "${requested}"
}

# One total worker budget owns both independent-root fan-out and each root's
# Harn child pool. BURIN_HARN_PRECOMPILE_CONCURRENCY retains the established
# knob name; its value is the maximum combined compile jobs across live roots.
# The default matches scripts/lint-harn.ts: max(2, min(6, available cores)).
harn_precompile_worker_budget() {
    local requested="${BURIN_HARN_PRECOMPILE_CONCURRENCY:-}" cores
    if [ -n "${requested}" ]; then
        harn_precompile_positive_integer BURIN_HARN_PRECOMPILE_CONCURRENCY "${requested}" 1
        return 0
    fi
    cores="$(getconf _NPROCESSORS_ONLN 2>/dev/null || true)"
    case "${cores}" in
        ""|*[!0-9]*|0) cores=2 ;;
    esac
    if [ "${cores}" -lt 2 ]; then
        cores=2
    elif [ "${cores}" -gt 6 ]; then
        cores=6
    fi
    harn_precompile_positive_integer detected-precompile-core-count "${cores}" 2
}

# Divide the existing combined budget across roots before choosing fan-out.
# Each root then uses Harn's bounded per-file pool without multiplying the
# machine budget. An explicit per-root share remains authoritative.
harn_precompile_jobs_per_root() {
    local worker_budget="${1:-1}" root_count="${2:-1}" share
    share=$((worker_budget / root_count))
    [ "${share}" -gt 0 ] || share=1
    harn_precompile_positive_integer \
        BURIN_HARN_PRECOMPILE_JOBS "${BURIN_HARN_PRECOMPILE_JOBS:-${share}}" 1
}

# Return success when every adjacent stamp already commits the exact live
# runtime, package/compiler context, and source identity. This check must run
# before constructing the frozen workspace: copying three source roots and an
# immutable package generation is preparation for a compile, not a prerequisite
# for discovering that no compile is needed.
harn_precompile_trees_current() {
    local harn_bin="$1" package_state="$2" context_count="$3"
    shift 3
    local context_inputs=() context_index
    for ((context_index = 0; context_index < context_count; context_index++)); do
        context_inputs+=("$1")
        shift
    done

    local version_line runtime_digest context_digest source_dir stamp_path source_digest artifact_digest
    version_line="$("${harn_bin}" -V 2>/dev/null | head -1 || true)"
    runtime_digest="$(harn_bytecode_sha256_file "${harn_bin}")" || return 1
    context_digest="$(harn_precompile_exact_context_digest \
        "${package_state}" ${context_inputs[@]+"${context_inputs[@]}"})" || return 1

    while [ "$#" -gt 0 ]; do
        source_dir="$1"
        stamp_path="$2"
        shift 2
        [ -f "${stamp_path}" ] || return 1
        source_digest="$(harn_precompile_source_digest "${source_dir}")" || return 1
        artifact_digest="$(harn_bytecode_digest_artifacts "${source_dir}")" || return 1
        [ "$(cat "${stamp_path}" 2>/dev/null || true)" = \
            "${version_line} ${runtime_digest} ${context_digest} ${source_digest} ${artifact_digest}" ] \
            || return 1
    done
    return 0
}

# harn_precompile_selection_current <repo_root> <harn_bin> <root_names> <source_dir> <stamp_path> [...]
#
# Whether each stamp still names this compiler, the selection's dependency
# closure, the package state, and its source tree: the identity fetch-harn
# compiled against. Runs in a subshell because root selection sets globals.
harn_precompile_selection_current() (
    repo_root="$1"
    harn_bin="$2"
    root_names="$3"
    shift 3
    package_state=""
    context_paths=()
    harn_precompile_select_roots "${root_names}" || exit $?
    for context in "${BURIN_HARN_PRECOMPILE_CONTEXT_ROOTS[@]}"; do
        context_path="$(harn_precompile_root_source_path "${context}")" || exit 1
        context_paths+=("${repo_root}/${context_path}")
    done
    if harn_precompile_active_package_generation "${repo_root}/.harn" >/dev/null; then
        package_state="${repo_root}/.harn"
    fi
    harn_precompile_trees_current \
        "${harn_bin}" "${package_state}" "$(( ${#context_paths[@]} + 2 ))" \
        "${repo_root}/harn.toml" "${repo_root}/harn.lock" \
        ${context_paths[@]+"${context_paths[@]}"} "$@"
)

# Freeze every source root and compiler input into one coherent workspace.
# Independent roots compile with bounded overlap; concurrency 1 is serial.
precompile_harn_trees() {
    local harn_bin="$1"
    shift

    local context_inputs=() workspace_root=""
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --workspace-root)
                [ "$#" -ge 2 ] || {
                    echo "precompile_harn_trees --workspace-root requires a path" >&2
                    return 64
                }
                workspace_root="$2"
                shift 2
                ;;
            --context)
                [ "$#" -ge 2 ] || {
                    echo "precompile_harn_trees --context requires a path" >&2
                    return 64
                }
                context_inputs+=("$2")
                shift 2
                ;;
            --)
                shift
                break
                ;;
            *)
                echo "precompile_harn_trees requires -- before source/stamp pairs" >&2
                return 64
                ;;
        esac
    done

    if ! harn_precompile_requested; then
        echo "Skipping Harn precompile (BURIN_SKIP_HARN_PRECOMPILE=1)"
        return 0
    fi

    if [ $(( $# % 2 )) -ne 0 ]; then
        echo "precompile_harn_trees requires source/stamp argument pairs" >&2
        return 64
    fi
    if [ "$#" -eq 0 ]; then
        return 0
    fi

    local root_count=$(( $# / 2 ))

    local live_sources=() stamp_paths=()
    while [ "$#" -gt 0 ]; do
        live_sources+=("$1")
        stamp_paths+=("$2")
        shift 2
    done

    local live_package_state=""
    if [ -n "${workspace_root}" ]; then
        workspace_root="$(harn_precompile_canonical_path "${workspace_root}")" || {
            echo "Unable to resolve exact Harn workspace; compiling without shared cache" >&2
            return 0
        }
        if harn_precompile_active_package_generation "${workspace_root}/.harn" >/dev/null; then
            live_package_state="${workspace_root}/.harn"
        fi
    fi

    local current_args=() source_index
    for source_index in "${!live_sources[@]}"; do
        current_args+=("${live_sources[${source_index}]}" "${stamp_paths[${source_index}]}")
    done
    if harn_precompile_trees_current \
        "${harn_bin}" "${live_package_state}" "${#context_inputs[@]}" \
        ${context_inputs[@]+"${context_inputs[@]}"} "${current_args[@]}"; then
        for source_index in "${!live_sources[@]}"; do
            if ! harn_precompile_remove_orphans "${live_sources[${source_index}]}"; then
                rm -f "${stamp_paths[${source_index}]}"
                return 1
            fi
        done
        echo "Harn precompile inputs already current (${root_count} roots)"
        return 0
    fi

    local batch_start="${SECONDS}" snapshot_root frozen_workspace frozen_harn_bin
    snapshot_root="$(mktemp -d "${TMPDIR:-/tmp}/burin-harn-workspace.XXXXXX")" || return 0
    frozen_workspace="${snapshot_root}/workspace"
    frozen_harn_bin="${snapshot_root}/runtime/harn"
    mkdir -p "${frozen_workspace}" "$(dirname "${frozen_harn_bin}")" \
        || { rm -rf "${snapshot_root}"; return 0; }
    ln "${harn_bin}" "${frozen_harn_bin}" 2>/dev/null \
        || cp "${harn_bin}" "${frozen_harn_bin}" \
        || { rm -rf "${snapshot_root}"; return 0; }
    chmod +x "${frozen_harn_bin}" || { rm -rf "${snapshot_root}"; return 0; }

    local frozen_sources=() frozen_context_inputs=()
    local frozen_package_state="" cache_context_exact=0
    local source_index context_index context_input relative
    if [ -n "${workspace_root}" ]; then
        if [ "${#context_inputs[@]}" -gt 0 ]; then
            for context_input in "${context_inputs[@]}"; do
            harn_precompile_copy_workspace_path \
                "${workspace_root}" "${frozen_workspace}" "${context_input}" \
                || { rm -rf "${snapshot_root}"; return 0; }
            relative="$(harn_precompile_workspace_relative_path \
                "${workspace_root}" "${context_input}")" || { rm -rf "${snapshot_root}"; return 0; }
            frozen_context_inputs+=("${frozen_workspace}/${relative}")
            done
        fi
        for source_index in "${!live_sources[@]}"; do
            harn_precompile_copy_workspace_path \
                "${workspace_root}" "${frozen_workspace}" "${live_sources[${source_index}]}" \
                || { rm -rf "${snapshot_root}"; return 0; }
            relative="$(harn_precompile_workspace_relative_path \
                "${workspace_root}" "${live_sources[${source_index}]}")" \
                || { rm -rf "${snapshot_root}"; return 0; }
            frozen_sources+=("${frozen_workspace}/${relative}")
        done
        frozen_package_state="${frozen_workspace}/.harn"
        if [ -n "${live_package_state}" ] \
            && harn_precompile_copy_active_package_generation \
            "${live_package_state}" "${frozen_package_state}"; then
            [ "${#context_inputs[@]}" -gt 0 ] && cache_context_exact=1
        else
            live_package_state=""
            frozen_package_state=""
            echo "Unable to freeze the active Harn package generation; shared precompile cache is disabled" >&2
        fi
    else
        if [ "${#context_inputs[@]}" -gt 0 ]; then
        for context_index in "${!context_inputs[@]}"; do
            context_input="${context_inputs[${context_index}]}"
            local frozen_context="${frozen_workspace}/context/${context_index}"
            if [ -d "${context_input}" ]; then
                if ! mkdir -p "${frozen_context}" \
                    || ! harn_precompile_copy_snapshot_tree \
                        "${context_input}" "${frozen_context}"; then
                    rm -rf "${snapshot_root}"
                    return 0
                fi
            else
                if ! mkdir -p "$(dirname "${frozen_context}")" \
                    || ! cp "${context_input}" "${frozen_context}"; then
                    rm -rf "${snapshot_root}"
                    return 0
                fi
            fi
            frozen_context_inputs+=("${frozen_context}")
        done
        fi
        for source_index in "${!live_sources[@]}"; do
            local frozen_source="${frozen_workspace}/source/${source_index}"
            harn_precompile_copy_snapshot_tree \
                "${live_sources[${source_index}]}" "${frozen_source}" \
                || { rm -rf "${snapshot_root}"; return 0; }
            frozen_sources+=("${frozen_source}")
        done
        [ "${#context_inputs[@]}" -gt 0 ] && cache_context_exact=1
    fi

    # Imports may come from an unselected context root. Strip the entire frozen
    # workspace once so no adjacent interface bypasses staged compiler reuse.
    harn_bytecode_find_artifacts "${frozen_workspace}" -delete
    find "${frozen_workspace}" -type f -name '.harn-precompile-*' -delete

    if ! "${frozen_harn_bin}" precompile --help >/dev/null 2>&1; then
        echo "  harn precompile unavailable in this runtime; skipping pipeline precompile (runtime compiles from source on first run)"
        rm -rf "${snapshot_root}"
        return 0
    fi
    local version_line artifact_contract worker_budget concurrency jobs launched source_index worker_pid
    local worker_failed=0
    local worker_pids=()
    version_line="$("${frozen_harn_bin}" -V 2>/dev/null | head -1 || true)"
    artifact_contract="$(harn_bytecode_probe_contract "${frozen_harn_bin}" || true)"
    worker_budget="$(harn_precompile_worker_budget)"
    jobs="$(harn_precompile_jobs_per_root "${worker_budget}" "${root_count}")"
    if [ "${jobs}" -gt "${worker_budget}" ]; then
        jobs="${worker_budget}"
    fi
    concurrency=$((worker_budget / jobs))
    if [ "${concurrency}" -gt "${root_count}" ]; then
        concurrency="${root_count}"
    fi
    echo "Preparing ${root_count} Harn source roots from one frozen workspace (worker budget ${worker_budget}, concurrency ${concurrency}, ${jobs} compile jobs each)..."
    source_index=0
    while [ "${source_index}" -lt "${root_count}" ]; do
        worker_pids=()
        launched=0
        while [ "${source_index}" -lt "${root_count}" ] \
            && [ "${launched}" -lt "${concurrency}" ]; do
            BURIN_HARN_PRECOMPILE_VERSION_LINE="${version_line}" \
                BURIN_HARN_PRECOMPILE_ARTIFACT_CONTRACT="${artifact_contract}" \
                BURIN_HARN_PRECOMPILE_JOBS="${jobs}" \
                harn_precompile_tree_from_snapshot \
                    "${harn_bin}" "${frozen_harn_bin}" "${frozen_workspace}" \
                    "${live_sources[${source_index}]}" "${frozen_sources[${source_index}]}" \
                    "${stamp_paths[${source_index}]}" \
                    "${live_package_state}" "${frozen_package_state}" "${cache_context_exact}" \
                    "${#context_inputs[@]}" \
                    ${context_inputs[@]+"${context_inputs[@]}"} ${frozen_context_inputs[@]+"${frozen_context_inputs[@]}"} &
            worker_pids+=("$!")
            source_index=$((source_index + 1))
            launched=$((launched + 1))
        done
        for worker_pid in "${worker_pids[@]}"; do
            if ! wait "${worker_pid}"; then
                worker_failed=1
            fi
        done
    done
    rm -rf "${snapshot_root}"
    if [ "${worker_failed}" -ne 0 ]; then
        return 1
    fi
    echo "  Prepared ${root_count} Harn source roots in $((SECONDS - batch_start))s"
    return 0
}
