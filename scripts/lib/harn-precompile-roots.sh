#!/bin/bash

# Canonical parser for the named Harn roots consumed by cache identity and
# precompilation. Callers read the selected roots and their compiler-visible
# dependency closure after a successful selection.
harn_precompile_select_roots() {
    local requested="${1-pipelines,scripts-lib,scripts-tests}"
    local allow_empty="${2:-false}"
    local root seen_roots
    local -a requested_roots=()

    BURIN_HARN_PRECOMPILE_SELECTED_ROOTS=()
    BURIN_HARN_PRECOMPILE_NORMALIZED_ROOTS=""
    BURIN_HARN_PRECOMPILE_CONTEXT_ROOTS=()
    BURIN_HARN_PRECOMPILE_NORMALIZED_CONTEXT_ROOTS=""
    if [[ -z "${requested}" ]]; then
        if [[ "${allow_empty}" == "true" ]]; then
            return 0
        fi
        echo "Harn precompile root selection is empty" >&2
        return 2
    fi

    # Bash's read -a discards a trailing empty field, so validate delimiters
    # before splitting. Otherwise a malformed value such as "pipelines,"
    # silently selects a different (valid) root set.
    case "${requested}" in
        *$'\n'*|*$'\r'*)
            echo "unknown Harn precompile root: <line-break>" >&2
            echo "choose from pipelines, scripts-lib, scripts-tests" >&2
            return 2
            ;;
        ,*|*,|*,,*)
            echo "unknown Harn precompile root: <empty>" >&2
            echo "choose from pipelines, scripts-lib, scripts-tests" >&2
            return 2
            ;;
    esac

    IFS=',' read -r -a requested_roots <<< "${requested}"
    # Bash 3.2 treats "${empty_array[@]}" as an unbound variable under
    # `set -u`, even when the array was explicitly initialized. Track seen
    # names in a scalar so the first root is portable to stock macOS Bash.
    seen_roots=","
    for root in "${requested_roots[@]}"; do
        case "${root}" in
            pipelines|scripts-lib|scripts-tests) ;;
            *)
                echo "unknown Harn precompile root: ${root:-<empty>}" >&2
                echo "choose from pipelines, scripts-lib, scripts-tests" >&2
                return 2
                ;;
        esac
        case "${seen_roots}" in
            *",${root},"*)
                echo "duplicate Harn precompile root: ${root}" >&2
                return 2
                ;;
        esac
        seen_roots="${seen_roots}${root},"
        BURIN_HARN_PRECOMPILE_SELECTED_ROOTS+=("${root}")
    done
    BURIN_HARN_PRECOMPILE_NORMALIZED_ROOTS="$({
        IFS=,
        echo "${BURIN_HARN_PRECOMPILE_SELECTED_ROOTS[*]}"
    })"

    # This is the root-level import graph, in canonical order. scripts/lib
    # imports bundled pipeline definitions, top-level scripts such as
    # scripts/meter-stick.harn; scripts/tests imports
    # all of those plus scripts/run-eval.harn and the other entry scripts it
    # tests. The context is therefore the whole `scripts` tree,
    # not only the two compiled roots: a frozen workspace
    # missing an imported file compiles its importers against an unresolved
    # import, which fails type checking or keys bytecode no runtime load can
    # match (bc#10065). Keeping the closure here gives cache identity and
    # frozen compilation one owner; an unselected, unrelated root cannot
    # invalidate a narrowed key.
    case "${seen_roots}" in
        *,pipelines,*|*,scripts-lib,*|*,scripts-tests,*)
            BURIN_HARN_PRECOMPILE_CONTEXT_ROOTS+=(pipelines)
            ;;
    esac
    case "${seen_roots}" in
        *,scripts-lib,*|*,scripts-tests,*)
            BURIN_HARN_PRECOMPILE_CONTEXT_ROOTS+=(scripts)
            ;;
    esac
    BURIN_HARN_PRECOMPILE_NORMALIZED_CONTEXT_ROOTS="$({
        IFS=,
        echo "${BURIN_HARN_PRECOMPILE_CONTEXT_ROOTS[*]}"
    })"
}

harn_precompile_root_source_path() {
    case "$1" in
        pipelines) echo "Sources/BurinCore/Resources/pipelines" ;;
        scripts-lib) echo "scripts/lib" ;;
        scripts-tests) echo "scripts/tests" ;;
        scripts) echo "scripts" ;;
        *) return 2 ;;
    esac
}

# An alternate cache key may promise only roots compiled by this producer.
# Keep both normalized selections together so the action cannot publish a key
# before this relation has been checked.
harn_precompile_select_publication() {
    local compiled published root
    local compiled_context
    local -a compiled_roots compiled_context_roots
    harn_precompile_select_roots "$1" || return $?
    compiled="$BURIN_HARN_PRECOMPILE_NORMALIZED_ROOTS"
    compiled_roots=("${BURIN_HARN_PRECOMPILE_SELECTED_ROOTS[@]}")
    compiled_context="$BURIN_HARN_PRECOMPILE_NORMALIZED_CONTEXT_ROOTS"
    compiled_context_roots=("${BURIN_HARN_PRECOMPILE_CONTEXT_ROOTS[@]}")
    harn_precompile_select_roots "${2-}" true || return $?
    published="$BURIN_HARN_PRECOMPILE_NORMALIZED_ROOTS"
    if [[ -n "$published" ]]; then
        for root in "${BURIN_HARN_PRECOMPILE_SELECTED_ROOTS[@]}"; do
            case ",$compiled," in
                *",$root,"*) ;;
                *)
                    printf 'cannot publish uncompiled Harn root: %s\n' "$root" >&2
                    return 2
                    ;;
            esac
        done
    fi
    BURIN_HARN_PRECOMPILE_SELECTED_ROOTS=("${compiled_roots[@]}")
    BURIN_HARN_PRECOMPILE_NORMALIZED_ROOTS="$compiled"
    BURIN_HARN_PRECOMPILE_CONTEXT_ROOTS=("${compiled_context_roots[@]}")
    BURIN_HARN_PRECOMPILE_NORMALIZED_CONTEXT_ROOTS="$compiled_context"
    BURIN_HARN_PRECOMPILE_PUBLICATION_ROOTS="$published"
}
