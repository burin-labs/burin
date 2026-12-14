#!/usr/bin/env bash
set -euo pipefail

# The trial-resume build identity decides whether a pull request may reuse
# main's prebuilt `burin` or must pay a cold cargo build. Both directions are
# asserted here: a change the compiler never sees must NOT reject the artifact,
# and a change it does see must.

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
source "$ROOT_DIR/scripts/tests/lib/git-fixture.sh"
readonly ROOT_DIR
IDENTITY_SH="${ROOT_DIR}/scripts/ci/trial-resume-build-identity.sh"
readonly IDENTITY_SH

while IFS= read -r git_local_env; do
  unset "${git_local_env}"
done < <(git -C "${ROOT_DIR}" rev-parse --local-env-vars)

tmp_dir="$(mktemp -d "${TMPDIR:-/tmp}/burin-trial-resume-identity-test.XXXXXX")"
trap 'rm -rf -- "${tmp_dir}"' EXIT

fail() {
  echo "$1" >&2
  exit 1
}

identity_of() {
  local repo="$1" commit="$2" value
  value="$(cd "${repo}" && bash -c "source '${IDENTITY_SH}'; trial_resume_build_identity '${commit}'")"
  # A blank identity would compare equal to another blank identity and read as
  # "reuse", so never let one leave this helper.
  [[ -n "${value}" ]] || fail "identity for ${commit} in ${repo} was empty"
  printf '%s\n' "${value}"
}

# --- Known-positive read on the real repository ------------------------------
# The include scan is the only part of the identity that is derived rather than
# declared. A scan that silently returned nothing would narrow the identity and
# admit a stale binary, so assert it finds the cross-tree includes that this
# tree is known to have.
head_commit="$(git -C "${ROOT_DIR}" rev-parse 'HEAD^{commit}')"
mapfile -t real_external < <(
  cd "${ROOT_DIR}" && bash -c "source '${IDENTITY_SH}'; trial_resume_external_build_inputs '${head_commit}'"
)
((${#real_external[@]} >= 4)) \
  || fail "the include scan found ${#real_external[@]} cross-tree inputs on the real tree; that is a broken probe, not a clean answer"
for expected in \
  "Sources/BurinCore/Resources/harn-static-check-capabilities.json" \
  "Sources/BurinCore/Resources/burin-artifact-catalog.json"; do
  printf '%s\n' "${real_external[@]}" | grep -Fxq "${expected}" \
    || fail "the include scan lost ${expected}, a file this tree compiles in"
done

# Runtime-read trees must NOT be in the identity: the canary runs its scripts,
# pipelines and spec files from the merge source, so they are already current.
mapfile -t real_inputs < <(
  cd "${ROOT_DIR}" && bash -c "source '${IDENTITY_SH}'; trial_resume_build_input_paths '${head_commit}'"
)
for forbidden in "Sources/BurinCore" "spec" "scripts"; do
  if printf '%s\n' "${real_inputs[@]}" | grep -Fxq "${forbidden}"; then
    fail "'${forbidden}' is read from the checkout at run time and must not reject a prebuilt binary"
  fi
done

# The `burin` build stamp reads the set through `--input-paths`, so that mode
# must print exactly what the identity hashes.
cli_inputs="$(cd "${ROOT_DIR}" && "${IDENTITY_SH}" --input-paths --commit "${head_commit}")"
[[ "${cli_inputs}" == "$(printf '%s\n' "${real_inputs[@]}")" ]] \
  || fail "--input-paths printed a different set than trial_resume_build_input_paths"

# --- Synthetic direction controls -------------------------------------------
seed_fixture() {
  local fixture="$1"
  mkdir -p \
    "${fixture}/crates/burin-tui/app" \
    "${fixture}/crates/burin-tui/host-core/src" \
    "${fixture}/crates/burin-tui/host/src" \
    "${fixture}/crates/burin-tui/util" \
    "${fixture}/Sources/BurinCore/Resources/provider-catalog"
  printf 'lock\n' >"${fixture}/crates/burin-tui/Cargo.lock"
  printf '[package]\nname="app"\n' >"${fixture}/crates/burin-tui/app/Cargo.toml"
  printf '[package]\nname="host-core"\n' >"${fixture}/crates/burin-tui/host-core/Cargo.toml"
  cat >"${fixture}/crates/burin-tui/host-core/build.rs" <<'EOF'
const SCHEMA: &str = include_str!("../../../Sources/BurinCore/Resources/provider-catalog/provider-catalog.schema.json");
fn main() { let _ = SCHEMA; }
EOF
  printf 'include!(concat!(env!("OUT_DIR"), "/catalog_identity.rs"));\n' \
    >"${fixture}/crates/burin-tui/host-core/src/lib.rs"
  printf 'fn main() {}\n' >"${fixture}/crates/burin-tui/util/build.rs"
  printf 'v0.0.0\n' >"${fixture}/.harn-version"
  printf '{"surface":1}\n' >"${fixture}/Sources/BurinCore/Resources/harn-static-check-capabilities.json"
  printf '{"properties":{"schema_version":{"const":1}}}\n' \
    >"${fixture}/Sources/BurinCore/Resources/provider-catalog/provider-catalog.schema.json"
  printf 'const SURFACE: &str = include_str!(\n    "../../../../Sources/BurinCore/Resources/harn-static-check-capabilities.json"\n);\n' \
    >"${fixture}/crates/burin-tui/host/src/tool_surface.rs"
  printf 'baseline\n' >"${fixture}/Sources/BurinCore/RuntimeOnly.swift"
}

new_fixture() {
  local fixture="${tmp_dir}/$1"
  mkdir -p "${fixture}"
  git -C "${fixture}" init -q -b main
  git_fixture_configure "${fixture}" 'Burin CI Contract' test@example.com
  seed_fixture "${fixture}"
  git -C "${fixture}" add .
  git -C "${fixture}" commit -q -m base
  printf '%s\n' "${fixture}"
}

commit_change() {
  local fixture="$1" path="$2"
  mkdir -p "${fixture}/$(dirname "${path}")"
  printf 'changed\n' >>"${fixture}/${path}"
  git -C "${fixture}" add "${path}"
  git -C "${fixture}" commit -q -m "change ${path}"
  git -C "${fixture}" rev-parse HEAD
}

assert_identity() {
  local label="$1" fixture="$2" path="$3" want="$4"
  local base after
  base="$(git -C "${fixture}" rev-parse HEAD)"
  after="$(commit_change "${fixture}" "${path}")"
  local base_id after_id got
  base_id="$(identity_of "${fixture}" "${base}")"
  after_id="$(identity_of "${fixture}" "${after}")"
  if [[ "${base_id}" == "${after_id}" ]]; then got=reuse; else got=rebuild; fi
  [[ "${got}" == "${want}" ]] \
    || fail "${label}: changing ${path} should ${want}, got ${got}"
}

# The shape: Swift the Rust build never compiles.
runtime_only="$(new_fixture runtime-only)"
assert_identity "swift source read at run time" "${runtime_only}" \
  "Sources/BurinCore/RuntimeOnly.swift" reuse

# Direction pin: the same tree, but the file the Rust build compiles in.
compiled_in="$(new_fixture compiled-in)"
assert_identity "schema consumed by the generated-output producer" "${compiled_in}" \
  "Sources/BurinCore/Resources/provider-catalog/provider-catalog.schema.json" rebuild

rust_change="$(new_fixture rust-change)"
assert_identity "rust source" "${rust_change}" \
  "crates/burin-tui/app/src/runtime.rs" rebuild

version_change="$(new_fixture version-change)"
printf '1.2.3\n' >"${version_change}/VERSION"
printf 'const V: &str = include_str!("../../../../VERSION");\n' \
  >>"${version_change}/crates/burin-tui/host/src/tool_surface.rs"
git -C "${version_change}" add .
git -C "${version_change}" commit -q -m 'compile the version in'
assert_identity "version compiled in" "${version_change}" VERSION rebuild

# --- Fail-closed controls ----------------------------------------------------
no_include="$(new_fixture no-include)"
git -C "${no_include}" rm -q \
  crates/burin-tui/host/src/tool_surface.rs \
  crates/burin-tui/host-core/build.rs \
  crates/burin-tui/host-core/src/lib.rs
git -C "${no_include}" commit -q -m 'drop every cross-tree include'
if (
  cd "${no_include}"
  bash -c "source '${IDENTITY_SH}'; trial_resume_build_identity '$(git -C "${no_include}" rev-parse HEAD)'" \
    >"${tmp_dir}/no-include.out" 2>"${tmp_dir}/no-include.err"
); then
  fail "a scan that finds no compile-time include must fail closed, not return a narrower identity"
fi
grep -Fq 'no compile-time include' "${tmp_dir}/no-include.err" \
  || grep -Fq 'no cross-tree compile-time include' "${tmp_dir}/no-include.err" \
  || fail "the empty-scan failure must name the missing include scan"

non_literal="$(new_fixture non-literal)"
printf 'const X: &str = include_str!(concat!(env!("OUT_DIR"), "/x.json"));\n' \
  >>"${non_literal}/crates/burin-tui/host/src/tool_surface.rs"
git -C "${non_literal}" add .
git -C "${non_literal}" commit -q -m 'computed include path'
if (
  cd "${non_literal}"
  bash -c "source '${IDENTITY_SH}'; trial_resume_build_identity '$(git -C "${non_literal}" rev-parse HEAD)'" \
    >"${tmp_dir}/non-literal.out" 2>"${tmp_dir}/non-literal.err"
); then
  fail "a computed include path hides a real build input and must fail closed"
fi
grep -Fq 'non-literal include' "${tmp_dir}/non-literal.err" \
  || fail "the computed-include failure must say the path could not be resolved"

untracked_generator="$(new_fixture untracked-generator)"
git -C "${untracked_generator}" rm -q --cached crates/burin-tui/host-core/build.rs
git -C "${untracked_generator}" commit -q -m 'leave the generator outside source control'
if (
  cd "${untracked_generator}"
  bash -c "source '${IDENTITY_SH}'; trial_resume_build_identity '$(git -C "${untracked_generator}" rev-parse HEAD)'" \
    >"${tmp_dir}/untracked-generator.out" 2>"${tmp_dir}/untracked-generator.err"
); then
  fail "a generated include with an untracked producer must fail closed"
fi
grep -Fq 'build.rs is not tracked' "${tmp_dir}/untracked-generator.err" \
  || fail "the untracked-producer failure must name the missing tracked generator"

for unsafe_suffix in '/../secret.rs' '/nested/secret.rs'; do
  unsafe_name="$(tr '/.' '__' <<<"${unsafe_suffix}")"
  unsafe_generated="$(new_fixture "unsafe-generated-${unsafe_name}")"
  printf 'include!(concat!(env!("OUT_DIR"), "%s"));\n' "${unsafe_suffix}" \
    >"${unsafe_generated}/crates/burin-tui/host-core/src/lib.rs"
  git -C "${unsafe_generated}" add crates/burin-tui/host-core/src/lib.rs
  git -C "${unsafe_generated}" commit -q -m 'hide generated output behind an unsafe suffix'
  if (
    cd "${unsafe_generated}"
    bash -c "source '${IDENTITY_SH}'; trial_resume_build_identity '$(git -C "${unsafe_generated}" rev-parse HEAD)'" \
      >"${tmp_dir}/unsafe-generated.out" 2>"${tmp_dir}/unsafe-generated.err"
  ); then
    fail "an OUT_DIR include with unsafe suffix ${unsafe_suffix} must fail closed"
  fi
  grep -Fq 'OUT_DIR include must name one generated .rs file' "${tmp_dir}/unsafe-generated.err" \
    || fail "the unsafe generated-output failure must name the refused OUT_DIR form"
done

missing_target="$(new_fixture missing-target)"
git -C "${missing_target}" rm -q Sources/BurinCore/Resources/harn-static-check-capabilities.json
git -C "${missing_target}" commit -q -m 'delete an included file'
if (
  cd "${missing_target}"
  bash -c "source '${IDENTITY_SH}'; trial_resume_build_identity '$(git -C "${missing_target}" rev-parse HEAD)'" \
    >"${tmp_dir}/missing-target.out" 2>"${tmp_dir}/missing-target.err"
); then
  fail "an include target missing at the commit must fail closed"
fi
grep -Fq 'include target is missing' "${tmp_dir}/missing-target.err" \
  || fail "the missing-target failure must name the unresolved include"

# --- Producer coverage check has a working negative control ------------------
filters_copy="${tmp_dir}/ci-path-filters-missing-input.yml"
sed "/^  - 'Sources\/BurinCore\/Resources\/harn-static-check-capabilities.json'$/d" \
  "${ROOT_DIR}/.github/ci-path-filters.yml" >"${filters_copy}"
if ! cmp -s "${filters_copy}" "${ROOT_DIR}/.github/ci-path-filters.yml"; then
  if "${ROOT_DIR}/scripts/ci/check-trial-resume-artifact-producer.sh" "${filters_copy}" \
    >"${tmp_dir}/producer.out" 2>"${tmp_dir}/producer.err"; then
    fail "the producer-coverage check passed a registry that drops a build input from the rust-tui filter"
  fi
  grep -Fq 'harn-static-check-capabilities.json' "${tmp_dir}/producer.err" \
    || fail "the producer-coverage failure must name the uncovered input"
else
  fail "the producer-coverage negative control removed nothing from ci-path-filters.yml"
fi

echo "trial-resume-build-identity.sh: all cases passed"
