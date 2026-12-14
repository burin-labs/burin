#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
source "$ROOT_DIR/scripts/tests/lib/git-fixture.sh"
readonly ROOT_DIR

while IFS= read -r git_local_env; do
  unset "${git_local_env}"
done < <(git -C "${ROOT_DIR}" rev-parse --local-env-vars)

tmp_dir="$(mktemp -d "${TMPDIR:-/tmp}/burin-trial-resume-plan-test.XXXXXX")"
trap 'rm -rf -- "${tmp_dir}"' EXIT

seed_build_inputs() {
  local fixture="$1"
  mkdir -p \
    "${fixture}/crates/burin-tui/app" \
    "${fixture}/crates/burin-tui/host/src" \
    "${fixture}/crates/burin-tui/util" \
    "${fixture}/Sources/BurinCore/Resources"
  printf 'lock\n' >"${fixture}/crates/burin-tui/Cargo.lock"
  printf '[package]\nname="app"\n' >"${fixture}/crates/burin-tui/app/Cargo.toml"
  printf 'fn main() {}\n' >"${fixture}/crates/burin-tui/util/build.rs"
  printf 'v0.0.0\n' >"${fixture}/.harn-version"
  # The build identity derives its cross-tree inputs from the compile-time
  # includes it finds, and fails closed when it finds none, so a fixture that
  # stands in for this repository has to have one.
  printf '{"surface":1}\n' \
    >"${fixture}/Sources/BurinCore/Resources/harn-static-check-capabilities.json"
  printf 'const SURFACE: &str = include_str!("../../../../Sources/BurinCore/Resources/harn-static-check-capabilities.json");\n' \
    >"${fixture}/crates/burin-tui/host/src/tool_surface.rs"
  # The merge-base plan refuses a commit with no cross-surface schema literal,
  # because an empty set would compare equal to another empty set.
  printf 'const PRIOR_FINDINGS_SCHEMA: &str = "burin.review_prior_findings.v2";\n' \
    >"${fixture}/crates/burin-tui/host/src/schema_stamp.rs"
  # The other half of the same contract. A `burin.*.vN` string is shared
  # between the binary that bakes it in and the pipelines that validate it, so
  # the fixture has to have both sides or a pipeline-only bump is untestable.
  mkdir -p "${fixture}/Sources/BurinCore/Resources/pipelines/lib"
  printf 'let PRIOR_FINDINGS_SCHEMA = "burin.review_prior_findings.v2";\n' \
    >"${fixture}/Sources/BurinCore/Resources/pipelines/lib/schema.harn"
}

make_merge_fixture() {
  local fixture="$1"
  local changed_path="$2"

  mkdir -p "${fixture}"
  git -C "${fixture}" init -q -b main
  git_fixture_configure "${fixture}" 'Burin CI Contract' test@example.com
  seed_build_inputs "${fixture}"
  git -C "${fixture}" add .
  git -C "${fixture}" commit -q -m base
  git -C "${fixture}" switch -q -c feature
  mkdir -p "${fixture}/$(dirname "${changed_path}")"
  printf 'changed\n' >"${fixture}/${changed_path}"
  git -C "${fixture}" add "${changed_path}"
  git -C "${fixture}" commit -q -m feature
  git -C "${fixture}" switch -q main
  git -C "${fixture}" merge -q --no-ff feature -m merge
}

run_plan() {
  local fixture="$1"
  local direct="$2"
  local report="$3"
  local outputs="$4"

  (
    cd "${fixture}"
    GITHUB_OUTPUT="${outputs}" \
      "${ROOT_DIR}/scripts/ci/plan-trial-resume-runtime.sh" \
      --direct-eval-scripts "${direct}" ${RUN_PLAN_EXTRA_ARGS-} >"${report}"
  )
}

eval_fixture="${tmp_dir}/eval-script-only"
make_merge_fixture "${eval_fixture}" "scripts/lib/run-eval/example.harn"
eval_head="$(git -C "${eval_fixture}" rev-parse HEAD)"
eval_identity="$(cd "${eval_fixture}" && "${ROOT_DIR}/scripts/ci/trial-resume-build-identity.sh" --commit "${eval_head}" | jq -r .identity)"
run_plan "${eval_fixture}" true "${tmp_dir}/eval.json" "${tmp_dir}/eval.outputs"
jq -e --arg sha "${eval_head}" --arg identity "${eval_identity}" '
  .schema_version == 2 and
  .kind == "burin.ci.trial_resume_runtime_plan" and
  .mode == "compatible_ancestor_prebuilt" and
  .source_sha == $sha and
  .build_input_identity == $identity and
  .force_source == false and
  .consume_bytecode_handoff == true
' "${tmp_dir}/eval.json" >/dev/null
grep -Fxq "source_sha=${eval_head}" "${tmp_dir}/eval.outputs"
grep -Fxq "build_input_identity=${eval_identity}" "${tmp_dir}/eval.outputs"
grep -Fxq 'force_source=false' "${tmp_dir}/eval.outputs"

# Swift that no Rust target compiles in must not reject the
# prebuilt binary. The canary runs its scripts from the merge source, so a
# runtime-read tree is already current.
swift_fixture="${tmp_dir}/swift-runtime-only"
make_merge_fixture "${swift_fixture}" "Sources/BurinCore/Transcript/Router.swift"
swift_head="$(git -C "${swift_fixture}" rev-parse HEAD)"
run_plan "${swift_fixture}" false "${tmp_dir}/swift.json" "${tmp_dir}/swift.outputs"
jq -e --arg sha "${swift_head}" '
  .mode == "compatible_ancestor_prebuilt" and
  .source_sha == $sha and
  .force_source == false
' "${tmp_dir}/swift.json" >/dev/null

# Direction control for the case above: the same tree, but the resource the
# Rust build compiles in.
compiled_fixture="${tmp_dir}/swift-compiled-in"
make_merge_fixture "${compiled_fixture}" \
  "Sources/BurinCore/Resources/harn-static-check-capabilities.json"
run_plan "${compiled_fixture}" false "${tmp_dir}/compiled.json" "${tmp_dir}/compiled.outputs"
jq -e '
  .mode == "current_source_build" and
  .force_source == true
' "${tmp_dir}/compiled.json" >/dev/null

control_fixture="${tmp_dir}/control-only"
make_merge_fixture "${control_fixture}" "docs/architecture/harness-ownership.md"
control_head="$(git -C "${control_fixture}" rev-parse HEAD)"
run_plan "${control_fixture}" false "${tmp_dir}/control.json" "${tmp_dir}/control.outputs"
jq -e --arg sha "${control_head}" '
  .mode == "compatible_ancestor_prebuilt" and
  .source_sha == $sha and
  .force_source == false
' "${tmp_dir}/control.json" >/dev/null

runtime_fixture="${tmp_dir}/runtime-input"
make_merge_fixture "${runtime_fixture}" "crates/burin-tui/app/src/runtime.rs"
runtime_head="$(git -C "${runtime_fixture}" rev-parse HEAD)"
run_plan "${runtime_fixture}" false "${tmp_dir}/runtime.json" "${tmp_dir}/runtime.outputs"
jq -e --arg sha "${runtime_head}" '
  .mode == "current_source_build" and
  .reason == "compiled runtime inputs changed" and
  .source_sha == $sha and
  .force_source == true
' "${tmp_dir}/runtime.json" >/dev/null

missing_inventory="${tmp_dir}/missing-inventory"
cp -R "${eval_fixture}" "${missing_inventory}"
git -C "${missing_inventory}" rm -q crates/burin-tui/util/build.rs
git -C "${missing_inventory}" commit -q -m 'remove known positive'
missing_head="$(git -C "${missing_inventory}" rev-parse HEAD)"
if (
  cd "${missing_inventory}"
  "${ROOT_DIR}/scripts/ci/trial-resume-build-identity.sh" --commit "${missing_head}" \
    >"${tmp_dir}/missing.out" 2>"${tmp_dir}/missing.err"
); then
  echo "an empty/partial build-input inventory must fail closed" >&2
  exit 1
fi
grep -Fq 'inventory is missing crates/burin-tui/util/build.rs' "${tmp_dir}/missing.err"

if (
  cd "${eval_fixture}"
  "${ROOT_DIR}/scripts/ci/plan-trial-resume-runtime.sh" \
    --direct-eval-scripts maybe >"${tmp_dir}/invalid.out" 2>"${tmp_dir}/invalid.err"
); then
  echo "invalid direct-eval state must fail closed" >&2
  exit 1
fi
grep -Fq 'usage:' "${tmp_dir}/invalid.err"

non_merge_fixture="${tmp_dir}/non-merge"
mkdir -p "${non_merge_fixture}"
git -C "${non_merge_fixture}" init -q
git_fixture_configure "${non_merge_fixture}" 'Burin CI Contract' test@example.com
seed_build_inputs "${non_merge_fixture}"
git -C "${non_merge_fixture}" add .
git -C "${non_merge_fixture}" commit -q -m base
if (
  cd "${non_merge_fixture}"
  "${ROOT_DIR}/scripts/ci/plan-trial-resume-runtime.sh" \
    --direct-eval-scripts false >"${tmp_dir}/non-merge.out" 2>"${tmp_dir}/non-merge.err"
); then
  echo "non-merge source planning must fail closed" >&2
  exit 1
fi
grep -Fq 'requires a pull-request merge commit' "${tmp_dir}/non-merge.err"

# A main squash commit has one parent and must retain the exact source proof.
printf 'main script\n' >"${non_merge_fixture}/script.harn"
git -C "${non_merge_fixture}" add script.harn
git -C "${non_merge_fixture}" commit -q -m 'main script change'
main_sha="$(git -C "${non_merge_fixture}" rev-parse HEAD)"
(
  cd "${non_merge_fixture}"
  "${ROOT_DIR}/scripts/ci/plan-trial-resume-runtime.sh" \
    --direct-eval-scripts true --source-kind commit
) >"${tmp_dir}/main.json"
jq -e --arg sha "$main_sha" '.source_sha == $sha and .mode == "compatible_ancestor_prebuilt"' \
  "${tmp_dir}/main.json" >/dev/null
if run_plan "${non_merge_fixture}" false "${tmp_dir}/main-pr.json" "${tmp_dir}/main-pr.outputs" 2>"${tmp_dir}/main-pr.err"; then
  echo 'one-parent commit must still be rejected in pull-request mode' >&2
  exit 1
fi
grep -Fq 'requires a pull-request merge commit' "${tmp_dir}/main-pr.err"

# bc#8705. `--runtime-source merge-base` is the REVIEWER's plan: it judges the
# change and must not be built from it. Ordinary pull request, nothing pinned
# moved, so the plan names the BASE commit and its identity and asks for no
# build at all.
base_fixture="${tmp_dir}/review-ordinary"
make_merge_fixture "${base_fixture}" "crates/burin-tui/app/feature.rs"
base_head="$(git -C "${base_fixture}" rev-parse HEAD)"
base_parent="$(git -C "${base_fixture}" rev-parse 'HEAD^1')"
base_parent_identity="$(cd "${base_fixture}" && "${ROOT_DIR}/scripts/ci/trial-resume-build-identity.sh" --commit "${base_parent}" | jq -r .identity)"
head_identity="$(cd "${base_fixture}" && "${ROOT_DIR}/scripts/ci/trial-resume-build-identity.sh" --commit "${base_head}" | jq -r .identity)"
# Negative control for the case itself: this fixture changes the Rust tree, so
# the OLD head-sourced plan would have forced a build. If these identities ever
# match, the fixture stopped exercising the path and the assertions below pass
# for the wrong reason.
if [[ "${head_identity}" == "${base_parent_identity}" ]]; then
  echo "review fixture no longer changes the compiled runtime inputs" >&2
  exit 1
fi
RUN_PLAN_EXTRA_ARGS='--runtime-source merge-base' \
  run_plan "${base_fixture}" false "${tmp_dir}/review.json" "${tmp_dir}/review.outputs"
jq -e --arg sha "${base_parent}" --arg identity "${base_parent_identity}" '
  .mode == "merge_base_prebuilt" and
  .source_sha == $sha and
  .build_input_identity == $identity and
  .force_source == false
' "${tmp_dir}/review.json" >/dev/null
grep -Fxq "source_sha=${base_parent}" "${tmp_dir}/review.outputs"
grep -Fxq "build_input_identity=${base_parent_identity}" "${tmp_dir}/review.outputs"
grep -Fxq 'force_source=false' "${tmp_dir}/review.outputs"
# Same fixture, default plan: still head-sourced and still forced. The flag is
# what changes the answer, not the fixture.
run_plan "${base_fixture}" false "${tmp_dir}/review-head.json" "${tmp_dir}/review-head.outputs"
jq -e --arg sha "${base_head}" '.mode == "current_source_build" and .source_sha == $sha and .force_source == true' \
  "${tmp_dir}/review-head.json" >/dev/null

# The carve-out. A pull request that moves the pinned Harn runtime keeps
# building from its own head, because the base's binary cannot load this
# branch's pipeline tree.
for pinned in .harn-revision .harn-version; do
  pin_fixture="${tmp_dir}/review-pinned-${pinned}"
  make_merge_fixture "${pin_fixture}" "docs/note-${pinned}.md"
  git -C "${pin_fixture}" switch -q -c "repin-${pinned}" 'HEAD^2'
  printf 'moved\n' >"${pin_fixture}/${pinned}"
  git -C "${pin_fixture}" add "${pinned}"
  git -C "${pin_fixture}" commit -q -m "repin ${pinned}"
  git -C "${pin_fixture}" switch -q main
  git -C "${pin_fixture}" merge -q --no-ff "repin-${pinned}" -m "merge repin ${pinned}"
  pin_head="$(git -C "${pin_fixture}" rev-parse HEAD)"
  RUN_PLAN_EXTRA_ARGS='--runtime-source merge-base' \
    run_plan "${pin_fixture}" false "${tmp_dir}/pinned.json" "${tmp_dir}/pinned.outputs"
  jq -e --arg sha "${pin_head}" '
    .mode == "current_source_build" and
    .source_sha == $sha and
    .force_source == true and
    (.reason | test("pinned harn runtime"))
  ' "${tmp_dir}/pinned.json" >/dev/null
done

# bc#10958. A dispatched review checks out main's head, a plain commit. When
# that commit changed compiled Rust inputs, the head plan forces a build even
# though only its first parent's binary is needed; the merge-base plan names
# that parent instead.
printf 'fn changed() {}\n' >"${non_merge_fixture}/crates/burin-tui/app/feature.rs"
git -C "${non_merge_fixture}" add crates/burin-tui/app/feature.rs
git -C "${non_merge_fixture}" commit -q -m 'main rust change'
rust_parent="$(git -C "${non_merge_fixture}" rev-parse 'HEAD^1')"
(
  cd "${non_merge_fixture}"
  "${ROOT_DIR}/scripts/ci/plan-trial-resume-runtime.sh" \
    --direct-eval-scripts false --source-kind commit
) >"${tmp_dir}/mb-commit-head.json"
jq -e '.mode == "current_source_build" and .force_source == true' \
  "${tmp_dir}/mb-commit-head.json" >/dev/null
(
  cd "${non_merge_fixture}"
  "${ROOT_DIR}/scripts/ci/plan-trial-resume-runtime.sh" \
    --direct-eval-scripts false --source-kind commit --runtime-source merge-base
) >"${tmp_dir}/mb-commit.json"
jq -e --arg sha "${rust_parent}" '
  .mode == "merge_base_prebuilt" and .source_sha == $sha and .force_source == false
' "${tmp_dir}/mb-commit.json" >/dev/null

# An unknown runtime source is a usage error, never a silent fallback to head.
if (
  cd "${base_fixture}"
  "${ROOT_DIR}/scripts/ci/plan-trial-resume-runtime.sh" \
    --direct-eval-scripts false --runtime-source sideways \
    >"${tmp_dir}/mb-bad.out" 2>"${tmp_dir}/mb-bad.err"
); then
  echo 'an unknown --runtime-source must fail closed' >&2
  exit 1
fi
grep -Fq 'usage:' "${tmp_dir}/mb-bad.err"

# bc#8705. The merge-base plan stops comparing head and base build identities,
# and that comparison was what incidentally caught a head bumping a schema
# string the binary bakes in. A head that moves one takes the head-build path.
baked_fixture="${tmp_dir}/review-baked-schema"
make_merge_fixture "${baked_fixture}" "docs/baked.md"
git -C "${baked_fixture}" switch -q -c bump-schema 'HEAD^2'
printf 'const PRIOR_FINDINGS_SCHEMA: &str = "burin.review_prior_findings.v3";\n' \
  >"${baked_fixture}/crates/burin-tui/host/src/schema_stamp.rs"
git -C "${baked_fixture}" add crates/burin-tui/host/src/schema_stamp.rs
git -C "${baked_fixture}" commit -q -m 'bump baked schema'
git -C "${baked_fixture}" switch -q main
git -C "${baked_fixture}" merge -q --no-ff bump-schema -m 'merge schema bump'
baked_head="$(git -C "${baked_fixture}" rev-parse HEAD)"
RUN_PLAN_EXTRA_ARGS='--runtime-source merge-base' \
  run_plan "${baked_fixture}" false "${tmp_dir}/baked.json" "${tmp_dir}/baked.outputs"
jq -e --arg sha "${baked_head}" '
  .mode == "current_source_build" and
  .source_sha == $sha and
  .force_source == true and
  (.reason | test("cross-surface schema"))
' "${tmp_dir}/baked.json" >/dev/null

# bc#8711 review. The same contract has two sides, and the scan originally saw
# only one. A head that bumps ONLY the Harn-owned pipeline literal, leaving
# crates/burin-tui untouched, previously kept merge_base_prebuilt and reviewed
# with a binary the branch's own pipelines would reject. It must take the
# head-build path for the same reason the Rust-side bump does.
pipeline_fixture="${tmp_dir}/review-pipeline-schema"
make_merge_fixture "${pipeline_fixture}" "docs/pipeline.md"
git -C "${pipeline_fixture}" switch -q -c bump-pipeline-schema 'HEAD^2'
printf 'let PRIOR_FINDINGS_SCHEMA = "burin.review_prior_findings.v3";\n' \
  >"${pipeline_fixture}/Sources/BurinCore/Resources/pipelines/lib/schema.harn"
git -C "${pipeline_fixture}" add Sources/BurinCore/Resources/pipelines/lib/schema.harn
git -C "${pipeline_fixture}" commit -q -m 'bump pipeline schema only'
# The Rust tree is untouched on this branch, which is what made the old scan
# miss it. Assert that rather than trusting the fixture.
if ! git -C "${pipeline_fixture}" diff --quiet 'HEAD^1' HEAD -- crates/burin-tui; then
  echo 'fixture invalid: the pipeline-only case must not touch crates/burin-tui' >&2
  exit 1
fi
git -C "${pipeline_fixture}" switch -q main
git -C "${pipeline_fixture}" merge -q --no-ff bump-pipeline-schema -m 'merge pipeline schema bump'
pipeline_head="$(git -C "${pipeline_fixture}" rev-parse HEAD)"
RUN_PLAN_EXTRA_ARGS='--runtime-source merge-base' \
  run_plan "${pipeline_fixture}" false "${tmp_dir}/pipeline.json" "${tmp_dir}/pipeline.outputs"
jq -e --arg sha "${pipeline_head}" '
  .mode == "current_source_build" and
  .source_sha == $sha and
  .force_source == true and
  (.reason | test("cross-surface schema"))
' "${tmp_dir}/pipeline.json" >/dev/null

# A measured zero is not a measurement: with no schema literal anywhere under
# the Rust root the probe must refuse, not wave the head through by comparing
# two empty sets.
empty_fixture="${tmp_dir}/review-no-schema"
make_merge_fixture "${empty_fixture}" "docs/plain.md"
# The drop has to arrive THROUGH a merge: a one-parent tip is refused earlier
# for being no pull request at all, which would pass this case for the wrong
# reason.
git -C "${empty_fixture}" switch -q -c drop-schema 'HEAD^2'
git -C "${empty_fixture}" rm -q crates/burin-tui/host/src/schema_stamp.rs
git -C "${empty_fixture}" rm -q Sources/BurinCore/Resources/pipelines/lib/schema.harn
git -C "${empty_fixture}" commit -q -m 'drop every schema literal'
git -C "${empty_fixture}" switch -q main
git -C "${empty_fixture}" merge -q --no-ff drop-schema -m 'merge schema drop'
if RUN_PLAN_EXTRA_ARGS='--runtime-source merge-base' \
  run_plan "${empty_fixture}" false "${tmp_dir}/empty.json" "${tmp_dir}/empty.outputs" \
  2>"${tmp_dir}/empty.err"; then
  echo 'a commit with no cross-surface schema literal must fail closed' >&2
  exit 1
fi
grep -Fq 'no cross-surface schema literal' "${tmp_dir}/empty.err"

echo "plan-trial-resume-runtime.sh: all cases passed"
