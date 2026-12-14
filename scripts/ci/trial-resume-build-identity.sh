#!/usr/bin/env bash
set -euo pipefail

# Identity of the inputs that decide WHICH `burin` executable a build produces.
#
# This is an artifact-reuse key, not a "did anything relevant change" key. The
# trial-resume canary always runs its eval scripts, pipelines and spec files
# from the current merge source (`source_sha` is the merge head), so anything
# the binary reads from the checkout AT RUNTIME is already current and must not
# force a rebuild. Only inputs the compiler consumes can make a prebuilt binary
# wrong.
#
# Keying on runtime-read trees is not merely wasteful, it is self-defeating:
# `Sources/BurinCore` and `spec` were in this list, so a Swift-and-spec-only PR
# rejected every ancestor artifact, paid a
# cold cargo build, blew the 25-minute step cap and reported
# `verdict=INSTRUMENT_UNAVAILABLE`. Nothing it changed could reach the binary.
#
# Files a build script reads outside `crates/burin-tui` are listed here too.
# scripts/ci/check-build-script-inputs.sh compares this set against the
# `rerun-if-changed` paths Cargo recorded for a real workspace build.
readonly -a TRIAL_RESUME_BUILD_INPUT_PATHS=(
  ".cargo"
  ".harn-revision"
  ".harn-version"
  ".github/actions/fetch-harn"
  ".github/actions/harn-public-git"
  ".github/actions/require-landlock"
  ".github/actions/setup-rustup"
  "Sources/BurinCore/Resources/provider-catalog/provider-catalog.schema.json"
  "VERSION"
  "crates/burin-tui"
  "scripts/ci-resource-limits.sh"
  "scripts/ci-rustc-wrapper.sh"
  "scripts/ci-rustc-cache.sh"
  "scripts/ci/harn-linked-build-targets.sh"
  "scripts/ci/harn-linked-output-contract.sh"
  "scripts/ci/harn-linked-suite-shard.sh"
  "scripts/lib/ci-cargo-target.sh"
  "scripts/ci/trial-resume-build-identity.sh"
)

# `crates/burin-tui` is hashed whole, so a compile-time include of a file
# OUTSIDE that tree is the only way a build input can escape the static list.
# Those are derived from the source at the commit rather than restated here: a
# hand-maintained second list drifts silently, and the drift direction is the
# dangerous one (a missed include admits a stale binary).
readonly TRIAL_RESUME_RUST_ROOT="crates/burin-tui"
readonly TRIAL_RESUME_GENERATED_INCLUDE_PATTERN='include! *\( *concat! *\( *env! *\( *"OUT_DIR" *\) *, *"/[A-Za-z0-9][A-Za-z0-9_.-]*\.rs" *\) *\)'

trial_resume_require_commit() {
  local commit="$1"
  if ! [[ "${commit}" =~ ^[0-9a-f]{40}$ ]] \
    || ! git cat-file -e "${commit}^{commit}" 2>/dev/null; then
    echo "trial-resume build identity requires a locally available full commit: ${commit}" >&2
    return 1
  fi
}

# Join `base_dir` and a relative include literal, then resolve `.`/`..`
# lexically. Repository paths are always slash-separated and never symlinked
# through, so a lexical resolve is exact here.
trial_resume_normalize_path() {
  local joined="$1"
  local -a out=()
  local segment
  local IFS='/'
  for segment in ${joined}; do
    case "${segment}" in
      "" | ".") ;;
      "..")
        if ((${#out[@]} == 0)); then
          echo "include path escapes the repository root: ${joined}" >&2
          return 1
        fi
        unset 'out[${#out[@]}-1]'
        ;;
      *) out+=("${segment}") ;;
    esac
  done
  if ((${#out[@]} == 0)); then
    echo "include path resolved to nothing: ${joined}" >&2
    return 1
  fi
  printf '%s\n' "${out[*]}"
}

trial_resume_crate_root() {
  local commit="$1" file="$2"
  local dir
  dir="$(dirname "${file}")"
  while [[ "${dir}" == "${TRIAL_RESUME_RUST_ROOT}"/* ]]; do
    if git cat-file -e "${commit}:${dir}/Cargo.toml" 2>/dev/null; then
      printf '%s\n' "${dir}"
      return 0
    fi
    dir="$(dirname "${dir}")"
  done
  return 1
}

# Repository-relative paths outside `crates/burin-tui` that the Rust build
# compiles in via `include_str!` / `include_bytes!` / `include!`.
trial_resume_external_build_inputs() {
  local commit="$1"
  local files
  local grep_status=0
  # rustfmt routinely wraps the argument onto the next line, so the file list
  # comes from git grep and the argument is read from the whole file text.
  files="$(git grep -I -l -E 'include(_str|_bytes)?! *\(' "${commit}" \
    -- "${TRIAL_RESUME_RUST_ROOT}" 2>/dev/null)" || grep_status=$?

  # Exit 1 means "no match". This tree has always compiled fixtures in, so an
  # empty scan is a broken probe, not a clean answer, and a measured zero here
  # would silently narrow the identity and admit a stale binary.
  if ((grep_status > 1)); then
    echo "trial-resume build identity could not scan Rust sources at ${commit}" >&2
    return 1
  fi
  if [[ -z "${files}" ]]; then
    echo "trial-resume build identity found no compile-time include under ${TRIAL_RESUME_RUST_ROOT} at ${commit}" >&2
    return 1
  fi

  local -a external=()
  local entry file flattened scan_text match literal joined resolved
  local generated generated_count out_dir_count crate_root
  while IFS= read -r entry; do
    file="${entry#"${commit}":}"
    [[ "${file}" == *.rs ]] || continue
    flattened="$(git show "${commit}:${file}" | tr '\n\t' '  ')"
    generated="$(grep -o -E "${TRIAL_RESUME_GENERATED_INCLUDE_PATTERN}" <<<"${flattened}" || true)"
    generated_count="$(grep -c . <<<"${generated}" || true)"
    out_dir_count="$(
      grep -o -E 'include! *\( *concat! *\( *env! *\( *"OUT_DIR"' <<<"${flattened}" \
        | grep -c . || true
    )"
    if ((out_dir_count != generated_count)); then
      echo "trial-resume build identity cannot resolve a non-literal include in ${file}: OUT_DIR include must name one generated .rs file" >&2
      return 1
    fi
    scan_text="${flattened}"
    if ((generated_count > 0)); then
      crate_root="$(trial_resume_crate_root "${commit}" "${file}")" || {
        echo "trial-resume build identity cannot own generated include in ${file}: no crate manifest" >&2
        return 1
      }
      if ! git cat-file -e "${commit}:${crate_root}/build.rs" 2>/dev/null; then
        echo "trial-resume build identity cannot own generated include in ${file}: ${crate_root}/build.rs is not tracked at ${commit}" >&2
        return 1
      fi
      while IFS= read -r match; do
        [[ -n "${match}" ]] || continue
        scan_text="${scan_text/"${match}"/}"
      done <<<"${generated}"
    fi
    while IFS= read -r match; do
      [[ -n "${match}" ]] || continue
      # Every include argument must be a bare string literal. `concat!`, `env!`
      # or any computed path would make the real dependency invisible to this
      # scan, so refuse rather than under-report the identity.
      if ! [[ "${match}" =~ ^include(_str|_bytes)?!\ *\(\ *\"([^\"]*)\" ]]; then
        echo "trial-resume build identity cannot resolve a non-literal include in ${file}: ${match}" >&2
        return 1
      fi
      literal="${BASH_REMATCH[2]}"
      joined="$(dirname "${file}")/${literal}"
      resolved="$(trial_resume_normalize_path "${joined}")"
      case "${resolved}" in
        "${TRIAL_RESUME_RUST_ROOT}/"*) continue ;;
      esac
      if ! git cat-file -e "${commit}:${resolved}" 2>/dev/null; then
        echo "trial-resume build identity include target is missing at ${commit}: ${resolved} (from ${file})" >&2
        return 1
      fi
      external+=("${resolved}")
    done < <(grep -o -E 'include(_str|_bytes)?! *\([^)]*' <<<"${scan_text}" || true)
  done <<<"${files}"

  if ((${#external[@]} == 0)); then
    echo "trial-resume build identity found no cross-tree compile-time include at ${commit}" >&2
    return 1
  fi
  printf '%s\n' "${external[@]}" | LC_ALL=C sort -u
}

trial_resume_build_input_paths() {
  local commit="$1"
  local -a external=()
  mapfile -t external < <(trial_resume_external_build_inputs "${commit}")
  if ((${#external[@]} == 0)); then
    echo "trial-resume build identity produced an empty external input set at ${commit}" >&2
    return 1
  fi
  printf '%s\n' "${TRIAL_RESUME_BUILD_INPUT_PATHS[@]}" "${external[@]}" | LC_ALL=C sort -u
}

trial_resume_build_identity() {
  local commit="$1"
  trial_resume_require_commit "${commit}"

  # These known-positive reads make an empty inventory distinguishable from a
  # clean identity. They are stable owners of the workspace, application, and
  # linked-Harn build graph respectively.
  local required
  for required in \
    "crates/burin-tui/Cargo.lock" \
    "crates/burin-tui/app/Cargo.toml" \
    "crates/burin-tui/util/build.rs" \
    ".harn-version"; do
    if ! git cat-file -e "${commit}:${required}" 2>/dev/null; then
      echo "trial-resume build identity inventory is missing ${required} at ${commit}" >&2
      return 1
    fi
  done

  local -a paths=()
  mapfile -t paths < <(trial_resume_build_input_paths "${commit}")
  if ((${#paths[@]} == 0)); then
    echo "trial-resume build identity resolved no input paths at ${commit}" >&2
    return 1
  fi

  git ls-tree -r -z --full-tree "${commit}" -- "${paths[@]}" \
    | git hash-object --stdin
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  # `--input-paths` prints the resolved input set one path per line and needs
  # nothing beyond git. The `burin` build script reads it to decide whether the
  # executable's compiled inputs are dirty, so this file stays the one owner.
  if [[ "${1:-}" == "--input-paths" && "${2:-}" == "--commit" && -n "${3:-}" && -z "${4:-}" ]]; then
    trial_resume_require_commit "$3"
    trial_resume_build_input_paths "$3"
    exit 0
  fi
  if [[ "${1:-}" != "--commit" || -z "${2:-}" || -n "${3:-}" ]]; then
    echo "usage: $0 [--input-paths] --commit <full-commit>" >&2
    exit 2
  fi
  commit="$2"
  trial_resume_require_commit "${commit}"
  identity="$(trial_resume_build_identity "${commit}")"
  mapfile -t resolved_paths < <(trial_resume_build_input_paths "${commit}")
  printf '%s\n' "${resolved_paths[@]}" \
    | jq -Rn \
      --arg commit "${commit}" \
      --arg identity "${identity}" \
      '[inputs] as $paths
      | {
        schema_version: 2,
        kind: "burin.ci.trial_resume_build_identity",
        commit: $commit,
        identity: $identity,
        input_paths: $paths,
        input_path_count: ($paths | length)
      }'
fi
