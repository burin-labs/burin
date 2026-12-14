#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
readonly ROOT_DIR
source "${ROOT_DIR}/scripts/tests/lib/git-fixture.sh"
tmp_dir="$(mktemp -d "${TMPDIR:-/tmp}/burin-prebuilt-test.XXXXXX")"
trap 'rm -rf -- "${tmp_dir}"' EXIT

while IFS= read -r git_local_env; do
  unset "${git_local_env}"
done < <(git -C "${ROOT_DIR}" rev-parse --local-env-vars)

repo="${tmp_dir}/repo"
mkdir -p "${repo}/crates/burin-tui/app" "${repo}/crates/burin-tui/host/src" \
  "${repo}/crates/burin-tui/util" "${repo}/Sources/BurinCore/Resources"
git -C "${repo}" init -q -b main
git_fixture_configure "${repo}" 'Burin CI Contract' test@example.com
mkdir -p "${repo}/.github/workflows"
cp "${ROOT_DIR}/.github/workflows/ci.yml" "${repo}/.github/workflows/ci.yml"
printf 'lock\n' >"${repo}/crates/burin-tui/Cargo.lock"
printf '[package]\nname="app"\n' >"${repo}/crates/burin-tui/app/Cargo.toml"
printf 'fn main() {}\n' >"${repo}/crates/burin-tui/util/build.rs"
printf 'v0.0.0\n' >"${repo}/.harn-version"
# The build identity derives its cross-tree inputs from the compile-time
# includes it finds, and fails closed when it finds none.
printf '{"surface":1}\n' \
  >"${repo}/Sources/BurinCore/Resources/harn-static-check-capabilities.json"
printf 'const SURFACE: &str = include_str!("../../../../Sources/BurinCore/Resources/harn-static-check-capabilities.json");\n' \
  >"${repo}/crates/burin-tui/host/src/tool_surface.rs"
git -C "${repo}" add .
git -C "${repo}" commit -q -m base
compatible_sha="$(git -C "${repo}" rev-parse HEAD)"
printf 'runtime change\n' >"${repo}/crates/burin-tui/app/src.rs"
git -C "${repo}" add .
git -C "${repo}" commit -q -m runtime
mismatch_sha="$(git -C "${repo}" rev-parse HEAD)"
git -C "${repo}" rm -q crates/burin-tui/app/src.rs
git -C "${repo}" commit -q -m revert-runtime
printf '{"surface":2}\n' >"${repo}/Sources/BurinCore/Resources/harn-static-check-capabilities.json"
git -C "${repo}" add .
git -C "${repo}" commit -q -m compiled-include
external_sha="$(git -C "${repo}" rev-parse HEAD)"
printf '{"surface":1}\n' >"${repo}/Sources/BurinCore/Resources/harn-static-check-capabilities.json"
git -C "${repo}" add .
git -C "${repo}" commit -q -m revert-compiled-include
mkdir -p "${repo}/scripts"
printf 'current eval script\n' >"${repo}/scripts/eval.harn"
# A changed CI file alone must not discard the same binary producer.
printf '\n# unrelated workflow edit\n' >>"${repo}/.github/workflows/ci.yml"
git -C "${repo}" add .
git -C "${repo}" commit -q -m eval
source_sha="$(git -C "${repo}" rev-parse HEAD)"

git -C "${repo}" switch -q --detach "${compatible_sha}"
git -C "${repo}" switch -q -c unrelated
printf 'unrelated\n' >"${repo}/README.md"
git -C "${repo}" add README.md
git -C "${repo}" commit -q -m unrelated
unrelated_sha="$(git -C "${repo}" rev-parse HEAD)"
git -C "${repo}" switch -q --detach "${source_sha}"

source_build_identity="$(cd "${repo}" && source "${ROOT_DIR}/scripts/ci/trial-resume-build-identity.sh" && trial_resume_build_identity "${source_sha}")"

(
  cd "${repo}"
  "${ROOT_DIR}/scripts/ci/verify-trial-resume-build-compatibility.sh" \
    --source "${source_sha}" --binary "${compatible_sha}" --identity "${source_build_identity}" >/dev/null
)
if (
  cd "${repo}"
  "${ROOT_DIR}/scripts/ci/verify-trial-resume-build-compatibility.sh" \
    --source "${source_sha}" --binary "${mismatch_sha}" --identity "${source_build_identity}" >/dev/null 2>&1
); then
  echo "a runtime-input change must reject ancestor reuse" >&2
  exit 1
fi
if (
  cd "${repo}"
  "${ROOT_DIR}/scripts/ci/verify-trial-resume-build-compatibility.sh" \
    --source "${source_sha}" --binary "${unrelated_sha}" --identity "${source_build_identity}" >/dev/null 2>&1
); then
  echo "a non-ancestor with matching content must reject reuse" >&2
  exit 1
fi

scan_bin="${tmp_dir}/scan-bin"
scan_log="${tmp_dir}/include-scans"
real_git="$(command -v git)"
mkdir -p "${scan_bin}"
cat >"${scan_bin}/git" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
if [[ "${1:-}" == grep ]]; then
  for argument in "$@"; do
    case "${argument}" in
      "${SOURCE_SCAN_COMMIT}") printf 'source\n' >>"${SCAN_LOG}" ;;
      "${BINARY_SCAN_COMMIT}") printf 'binary\n' >>"${SCAN_LOG}" ;;
    esac
  done
fi
exec "${REAL_GIT}" "$@"
SH
chmod +x "${scan_bin}/git"
printf '%s\n' "${compatible_sha}" "${mismatch_sha}" "${unrelated_sha}" \
  "${external_sha}" 0000000000000000000000000000000000000000 "${source_sha}" \
  "${compatible_sha}" >"${tmp_dir}/binary-commits"
(
  cd "${repo}"
  PATH="${scan_bin}:${PATH}" REAL_GIT="${real_git}" SCAN_LOG="${scan_log}" \
    SOURCE_SCAN_COMMIT="${source_sha}" BINARY_SCAN_COMMIT="${compatible_sha}" \
  "${ROOT_DIR}/scripts/ci/verify-trial-resume-build-compatibility.sh" \
    --source "${source_sha}" --binaries-file "${tmp_dir}/binary-commits" \
    --identity "${source_build_identity}" >"${tmp_dir}/compatibility.json"
)
jq -e --arg source "${source_sha}" --arg identity "${source_build_identity}" \
  --arg compatible "${compatible_sha}" --arg mismatch "${mismatch_sha}" \
  --arg unrelated "${unrelated_sha}" --arg external "${external_sha}" '
  .schemaVersion == 1 and
  .kind == "burin.ci.headless-build-compatibility-batch" and
  .sourceCommit == $source and .buildInputIdentity == $identity and
  .inputCount == 7 and (.checks | length) == 7 and
  ([.checks[] | select(.binaryCommit == $compatible)] | length) == 2 and
  all(.checks[];
    if .binaryCommit == $compatible or .binaryCommit == $source then
      .compatible == true and .reason == "compatible"
    elif .binaryCommit == $mismatch or .binaryCommit == $external then
      .compatible == false and .reason == "build-input-mismatch"
    elif .binaryCommit == $unrelated then
      .compatible == false and .reason == "not-an-ancestor"
    else
      .binaryCommit == "0000000000000000000000000000000000000000" and
      .compatible == false and .reason == "commit-unavailable"
    end)
' "${tmp_dir}/compatibility.json" >/dev/null
[[ "$(grep -cFx source "${scan_log}")" -eq 2 ]]
[[ "$(grep -cFx binary "${scan_log}")" -eq 0 ]]

: >"${tmp_dir}/empty-commits"
(
  cd "${repo}"
  "${ROOT_DIR}/scripts/ci/verify-trial-resume-build-compatibility.sh" \
    --source "${source_sha}" --binaries-file "${tmp_dir}/empty-commits" \
    --identity "${source_build_identity}" >"${tmp_dir}/empty-compatibility.json"
)
jq -e --arg identity "${source_build_identity}" '
  .buildInputIdentity == $identity and .inputCount == 0 and
  .compatibleCount == 0 and .checks == []
' "${tmp_dir}/empty-compatibility.json" >/dev/null
printf '%s\n' "${compatible_sha}" not-a-commit >"${tmp_dir}/invalid-commits"
if (
  cd "${repo}"
  "${ROOT_DIR}/scripts/ci/verify-trial-resume-build-compatibility.sh" \
    --source "${source_sha}" --binaries-file "${tmp_dir}/invalid-commits" \
    --identity "${source_build_identity}" >"${tmp_dir}/invalid-compatibility.json" 2>/dev/null
); then
  echo 'A malformed commit list produced a compatibility report' >&2
  exit 1
fi
test ! -s "${tmp_dir}/invalid-compatibility.json"
if (
  cd "${repo}"
  "${ROOT_DIR}/scripts/ci/verify-trial-resume-build-compatibility.sh" \
    --source "${source_sha}" --binaries-file "${tmp_dir}/binary-commits" \
    --identity wrong-plan >"${tmp_dir}/stale-compatibility.json" 2>/dev/null
); then
  echo 'A stale source identity produced a compatibility report' >&2
  exit 1
fi
test ! -s "${tmp_dir}/stale-compatibility.json"

fake_bin="${tmp_dir}/bin"
artifacts="${tmp_dir}/artifacts"
mkdir -p "${fake_bin}" "${artifacts}/3" "${artifacts}/4"
make_fake_burin() {
  local path="$1"
  local sha="$2"
  mkdir -p "$(dirname "${path}")"
  printf '%s\n' '#!/usr/bin/env bash' \
    "printf '%s\\n' '{\"gitSha\":\"${sha}\",\"dirty\":false}'" >"${path}"
  chmod +x "${path}"
}
make_fake_burin "${artifacts}/3/burin" "${compatible_sha}"
make_fake_burin "${artifacts}/4/burin" "${mismatch_sha}"

# Exercise the real shell adapter with an isolated qualified-command transport.
# The Harn owner has separate real API/archive qualification controls; this
# fixture asserts shell admission, fallback, and binary identity without a
# production override or network access.
owner="${tmp_dir}/owner"
mkdir -p "${owner}/scripts/ci" "${owner}/scripts/config"
cp "${REUSE_SCRIPT_UNDER_TEST:-${ROOT_DIR}/scripts/ci/reuse-burin-linux-artifact.sh}" \
  "${owner}/scripts/ci/reuse-burin-linux-artifact.sh"
cp "${ROOT_DIR}/scripts/ci/trial-resume-build-identity.sh" \
  "${ROOT_DIR}/scripts/ci/verify-trial-resume-build-compatibility.sh" "${owner}/scripts/ci/"
cp "${ROOT_DIR}/scripts/config/burin-linux-artifact-policy.json" "${owner}/scripts/config/"
cat >"${tmp_dir}/index-probe.harn" <<HARN
import { ArtifactSource, artifact_candidates } from "${ROOT_DIR}/scripts/lib/linux-artifact-reader"
import { artifact_policy } from "${ROOT_DIR}/scripts/lib/linux-artifact-retention"
fn main(harness: Harness) {
  const page = json_parse(harness.fs.read_text(argv[0]))
  const policy = artifact_policy(json_parse(harness.fs.read_text(argv[1])))
  const source: ArtifactSource = {json: fn(endpoint) { return page }}
  harness.stdio.println(json_stringify(artifact_candidates(source, "example-org/example-repo", policy)))
}
HARN
cat >"${owner}/scripts/harnw" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
[[ "$*" == *"--grant artifact_api=env:GH_TOKEN,expose=GH_TOKEN,to=in_process"* ]]
[[ "$*" == *"--write-root"* && "$*" == *"--timeout 150s"* ]]
if [[ "$*" == *" --candidates "* ]]; then
  raw="${RUNNER_TEMP}/index-raw.json"
  gh api 'repos/example-org/example-repo/actions/artifacts?name=burin-linux&per_page=100&page=1' >"$raw"
  exec "$FAKE_HARN_BIN" run --no-sandbox "$FAKE_CANDIDATE_PROBE" -- "$raw" \
    "$(dirname "$0")/config/burin-linux-artifact-policy.json"
fi
request="${!#}"
run_id="$(jq -er '.run_id' "$request")"
binary="$(jq -er '.binary_path' "$request")"
[[ "$run_id" == 3 || "$run_id" == 4 ]] || exit 1
policy="$(dirname "$0")/config/burin-linux-artifact-policy.json"
archive_limit="$(jq -er '.max_archive_bytes' "$policy")"
binary_limit="$(jq -er '.max_binary_bytes' "$policy")"
requested_limit="$(jq -er '.request.max_archive_bytes' "$request")"
jq -e '(has("workflow_path") or has("expected_workflow_path") or has("workflow_blob") or has("expected_workflow_blob")) | not' "$request" >/dev/null
producer_workflow="${RUNNER_TEMP}/fixture-producer-ci.yml"
consumer_workflow="${RUNNER_TEMP}/fixture-consumer-ci.yml"
git show "$(jq -er '.producer_commit' "$request"):.github/workflows/ci.yml" >"$producer_workflow"
git show "$(jq -er '.request.source_commit' "$request"):.github/workflows/ci.yml" >"$consumer_workflow"
if cmp -s "$producer_workflow" "$consumer_workflow"; then
  echo 'the workflow-only change was not reached by the artifact adapter' >&2
  exit 1
fi
# Actual main distribution measured 158,067,209 compressed and 714,386,224
# unpacked bytes. Exercise the canonical shell request, not a direct caller
# supplying a larger limit which would conceal its former 128 MiB ceiling.
if [[ "${FAKE_ARCHIVE_BYTES:-158067209}" -gt "$requested_limit" ]]; then
  echo 'measured main archive exceeds the canonical request ceiling' >&2
  exit 1
fi
[[ "$requested_limit" == "$archive_limit" ]]
[[ "${FAKE_BINARY_BYTES:-714386224}" -le "$binary_limit" ]] || exit 1
cp "${FAKE_ARTIFACTS}/${run_id}/burin" "$binary"
[[ "${FAKE_QUALIFICATION_FAILURE:-false}" != true ]] || exit 1
printf '%s\n' '{"fixture":"qualified-command-transport"}'
SH
chmod +x "${owner}/scripts/harnw"

cat >"${fake_bin}/gh" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
if [[ "$1" == api && "$2" == repos/example-org/example-repo/actions/artifacts\?name=burin-linux\&per_page=* ]]; then
  if [[ -n "${FAKE_RUN_LIST_ARGV:-}" ]]; then
    printf '%s\n' "$*" >"${FAKE_RUN_LIST_ARGV}"
  fi
  if [[ -n "${FAKE_ARTIFACT_INDEX:-}" ]]; then
    cat "$FAKE_ARTIFACT_INDEX"
    exit 0
  fi
  jq -Rn --arg queue "${FAKE_MERGE_GROUP_LIST:-/dev/null}" '
    [inputs | {row: split("\t"), branch: (if input_filename == $queue
      then "gh-readonly-queue/main/fixture" else "main" end)} |
      {id: (.row[0] | tonumber), name: "burin-linux", expired: false,
       workflow_run: {id: (.row[0] | tonumber), head_sha: .row[1], head_branch: .branch}}] |
    {total_count: length, artifacts: .}
  ' "${FAKE_RUN_LIST}" "${FAKE_MERGE_GROUP_LIST:-/dev/null}"
  exit 0
fi
if [[ "$1 $2" == "run download" ]]; then
  run_id="$3"
  shift 3
  while [[ "$#" -gt 0 ]]; do
    if [[ "$1" == "-D" ]]; then
      dest="$2"
      break
    fi
    shift
  done
  cp "${FAKE_ARTIFACTS}/${run_id}/burin" "${dest}/burin"
  exit 0
fi
exit 2
SH
chmod +x "${fake_bin}/gh"

run_reuse() {
  local list="$1"
  local dest="$2"
  local outputs="$3"
  local github_env="$4"
  (
    cd "${repo}"
    PATH="${fake_bin}:${PATH}" \
      FAKE_RUN_LIST="${list}" \
      FAKE_RUN_LIST_ARGV="${FAKE_RUN_LIST_ARGV-}" \
      FAKE_MERGE_GROUP_LIST="${FAKE_MERGE_GROUP_LIST-}" \
      FAKE_ARTIFACTS="${artifacts}" \
      FAKE_ARTIFACT_INDEX="${FAKE_ARTIFACT_INDEX-}" \
      FAKE_HARN_BIN="${ROOT_DIR}/Sources/BurinCore/Resources/bin/harn" \
      FAKE_CANDIDATE_PROBE="${tmp_dir}/index-probe.harn" \
      FAKE_QUALIFICATION_FAILURE="${FAKE_QUALIFICATION_FAILURE-false}" \
      FAKE_ARCHIVE_BYTES="${FAKE_ARCHIVE_BYTES-158067209}" \
      FAKE_BINARY_BYTES="${FAKE_BINARY_BYTES-714386224}" \
      GITHUB_REPOSITORY="example-org/example-repo" \
      GITHUB_OUTPUT="${outputs}" \
      GITHUB_ENV="${github_env}" \
      RUNNER_TEMP="${tmp_dir}" \
      BURIN_PREBUILT_REQUIRED_SOURCE_SHA="${source_sha}" \
      BURIN_PREBUILT_REQUIRED_BUILD_IDENTITY="${TEST_REQUESTED_BUILD_IDENTITY-${source_build_identity}}" \
      "${owner}/scripts/ci/reuse-burin-linux-artifact.sh" "${dest}"
  )
}

printf '1\t%s\tcompleted\tsuccess\n2\t%s\tcompleted\tsuccess\n3\t%s\tcompleted\tsuccess\n' \
  "${mismatch_sha}" "${unrelated_sha}" "${compatible_sha}" >"${tmp_dir}/runs"
run_reuse "${tmp_dir}/runs" "${tmp_dir}/selected" "${tmp_dir}/selected.outputs" "${tmp_dir}/selected.env"
grep -Fxq 'reused=true' "${tmp_dir}/selected.outputs"
grep -Fxq 'status=matched_compatible_ancestor' "${tmp_dir}/selected.outputs"
grep -Fxq 'scanned_count=3' "${tmp_dir}/selected.outputs"
grep -Fxq 'compatible_count=1' "${tmp_dir}/selected.outputs"
grep -Fxq 'pending_count=0' "${tmp_dir}/selected.outputs"
BURIN_PREBUILT_FORCE_SOURCE=true run_reuse "${tmp_dir}/runs" "${tmp_dir}/forced" "${tmp_dir}/forced.outputs" "${tmp_dir}/forced.env"
grep -Fxq 'reused=false' "${tmp_dir}/forced.outputs"
grep -Fxq 'status=forced_source' "${tmp_dir}/forced.outputs"
grep -Fxq 'pending_names=source_build' "${tmp_dir}/forced.outputs"
test ! -e "${tmp_dir}/forced/burin"
jq -e \
  --arg source "${source_sha}" \
  --arg binary "${compatible_sha}" \
  --arg identity "${source_build_identity}" '
  .kind == "burin.ci.headless-build-compatibility" and
  .sourceCommit == $source and
  .binaryCommit == $binary and
  .buildInputIdentity == $identity and
  .scannedCount == 3 and
  .matchedCount == 1 and
  .pendingNames == [] and
  .failingNames == []
' "${tmp_dir}/selected/burin.compatibility.json" >/dev/null

cp "${owner}/scripts/ci/verify-trial-resume-build-compatibility.sh" "${tmp_dir}/verifier-backup"
cat >"${owner}/scripts/ci/verify-trial-resume-build-compatibility.sh" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
jq -Rn --arg identity "$6" '
  [inputs | {binaryCommit: ., compatible: true, reason: "compatible"}] as $checks |
  {schemaVersion: 1, kind: "burin.ci.headless-build-compatibility-batch",
   sourceCommit: "0000000000000000000000000000000000000000",
   buildInputIdentity: $identity, inputCount: ($checks | length), checks: $checks}
' "$4"
SH
run_reuse "${tmp_dir}/runs" "${tmp_dir}/foreign" "${tmp_dir}/foreign.outputs" "${tmp_dir}/foreign.env"
grep -Fxq 'reused=false' "${tmp_dir}/foreign.outputs"
grep -Fxq 'status=compatibility_unavailable' "${tmp_dir}/foreign.outputs"
grep -Fxq 'pending_count=1' "${tmp_dir}/foreign.outputs"
test ! -e "${tmp_dir}/foreign/burin"
mv "${tmp_dir}/verifier-backup" "${owner}/scripts/ci/verify-trial-resume-build-compatibility.sh"

# bc#9277: a push the merge queue proved builds nothing, so the only binary for
# that commit is in its merge_group run, which the main-branch list never names.
printf '1\t%s\tcompleted\tsuccess\n' "${mismatch_sha}" >"${tmp_dir}/main-only"
printf '3\t%s\tcompleted\tsuccess\n' "${compatible_sha}" >"${tmp_dir}/queue-runs"
FAKE_MERGE_GROUP_LIST="${tmp_dir}/queue-runs" run_reuse "${tmp_dir}/main-only" "${tmp_dir}/queue" "${tmp_dir}/queue.outputs" "${tmp_dir}/queue.env"
grep -Fxq 'reused=true' "${tmp_dir}/queue.outputs"
grep -Fxq 'scanned_count=2' "${tmp_dir}/queue.outputs"
grep -Fxq "binary_sha=${compatible_sha}" "${tmp_dir}/queue.outputs"

printf '4\t%s\tcompleted\tsuccess\n' "${compatible_sha}" >"${tmp_dir}/stale-runs"
run_reuse "${tmp_dir}/stale-runs" "${tmp_dir}/rejected" "${tmp_dir}/rejected.outputs" "${tmp_dir}/rejected.env"
grep -Fxq 'reused=false' "${tmp_dir}/rejected.outputs"
grep -Fxq 'status=artifact_unavailable' "${tmp_dir}/rejected.outputs"
grep -Fxq 'pending_count=1' "${tmp_dir}/rejected.outputs"
grep -Fq ':binary-identity-mismatch' "${tmp_dir}/rejected.outputs"
test ! -e "${tmp_dir}/rejected/burin"

# Existing callers supply a source commit but no precomputed build identity.
TEST_REQUESTED_BUILD_IDENTITY='' run_reuse "${tmp_dir}/runs" "${tmp_dir}/derived" "${tmp_dir}/derived.outputs" "${tmp_dir}/derived.env"
grep -Fxq 'reused=true' "${tmp_dir}/derived.outputs"
grep -Fxq "build_input_identity=${source_build_identity}" "${tmp_dir}/derived.outputs"
if TEST_REQUESTED_BUILD_IDENTITY='wrong-plan' run_reuse "${tmp_dir}/runs" "${tmp_dir}/wrong" "${tmp_dir}/wrong.outputs" "${tmp_dir}/wrong.env"; then
  echo 'A mismatched planned build identity was accepted' >&2
  exit 1
fi
test ! -e "${tmp_dir}/wrong/burin.compatibility.json"

# A cache entry can disappear after listing (retention or ordinary expiry).
# The actual consumer must request a source build without publishing a receipt.
printf '5\t%s\tcompleted\tsuccess\n' "${compatible_sha}" >"${tmp_dir}/removed-runs"
run_reuse "${tmp_dir}/removed-runs" "${tmp_dir}/removed" "${tmp_dir}/removed.outputs" "${tmp_dir}/removed.env"
grep -Fxq 'reused=false' "${tmp_dir}/removed.outputs"
grep -Fxq 'pending_names=source_build' "${tmp_dir}/removed.outputs"
grep -Fq ':producer-artifact-unqualified' "${tmp_dir}/removed.outputs"
test ! -e "${tmp_dir}/removed/burin"
test ! -e "${tmp_dir}/removed/burin.compatibility.json"

FAKE_ARCHIVE_BYTES=268435457 run_reuse "${tmp_dir}/runs" "${tmp_dir}/oversized-archive" \
  "${tmp_dir}/oversized-archive.outputs" "${tmp_dir}/oversized-archive.env"
grep -Fxq 'reused=false' "${tmp_dir}/oversized-archive.outputs"
test ! -e "${tmp_dir}/oversized-archive/burin"
FAKE_BINARY_BYTES=1073741825 run_reuse "${tmp_dir}/runs" "${tmp_dir}/oversized-binary" \
  "${tmp_dir}/oversized-binary.outputs" "${tmp_dir}/oversized-binary.env"
grep -Fxq 'reused=false' "${tmp_dir}/oversized-binary.outputs"
test ! -e "${tmp_dir}/oversized-binary/burin"

# bc#8683 falsifier, and it has to live at the QUERY. The candidate list is
# what the fix changes: a `--status success` filter hides an unfinished run
# before the loop below ever sees it, so a test that only feeds rows to the
# loop passes whether or not the defect is fixed.
argv_path="${tmp_dir}/run-list-argv"
FAKE_RUN_LIST_ARGV="${argv_path}" run_reuse "${tmp_dir}/runs" "${tmp_dir}/argv" "${tmp_dir}/argv.outputs" "${tmp_dir}/argv.env"
if grep -Fq -- '--status' "${argv_path}"; then
  echo "the candidate query still filters by run status, so unfinished runs stay invisible" >&2
  cat "${argv_path}" >&2
  exit 1
fi
# Jobless CI runs cannot consume the qualification budget ahead of real uploads.
grep -Fq -- 'actions/artifacts?name=burin-linux&per_page=' "${argv_path}"

# bc#8683. The artifact is uploaded long before its producing run concludes,
# and waiting for the conclusion is what made reviews compile a binary that was
# already sitting in the artifact store. An unfinished run has an empty
# conclusion field, which is exactly the shape this must accept.
printf '3\t%s\tin_progress\t\n' "${compatible_sha}" >"${tmp_dir}/inflight-runs"
run_reuse "${tmp_dir}/inflight-runs" "${tmp_dir}/inflight" "${tmp_dir}/inflight.outputs" "${tmp_dir}/inflight.env"
grep -Fxq 'reused=true' "${tmp_dir}/inflight.outputs"
grep -Fxq 'status=matched_compatible_ancestor' "${tmp_dir}/inflight.outputs"
grep -Fxq 'pending_count=0' "${tmp_dir}/inflight.outputs"
# Direction control: an unfinished run buys no relaxation of the two identity
# proofs. The reused binary still has to name the candidate commit.
jq -e --arg binary "${compatible_sha}" '.binaryCommit == $binary and .matchedCount == 1' \
  "${tmp_dir}/inflight/burin.compatibility.json" >/dev/null

# An unrelated failure is eligible only after the qualified command succeeds.
printf '3\t%s\tcompleted\tfailure\n' "${compatible_sha}" >"${tmp_dir}/failed-runs"
run_reuse "${tmp_dir}/failed-runs" "${tmp_dir}/failed" "${tmp_dir}/failed.outputs" "${tmp_dir}/failed.env"
grep -Fxq 'reused=true' "${tmp_dir}/failed.outputs"
FAKE_QUALIFICATION_FAILURE=true run_reuse "${tmp_dir}/failed-runs" "${tmp_dir}/unqualified" "${tmp_dir}/unqualified.outputs" "${tmp_dir}/unqualified.env"
grep -Fxq 'reused=false' "${tmp_dir}/unqualified.outputs"
grep -Fq ':producer-artifact-unqualified' "${tmp_dir}/unqualified.outputs"
test ! -e "${tmp_dir}/unqualified/burin"
test ! -e "${tmp_dir}/unqualified/burin.compatibility.json"

# The verifier refuses for distinct reasons and the rejection list has to say
# which. Collapsing both of these to `build-input-mismatch` is what made the
# production rejection lists unusable as evidence.
grep -Fq "run-2@${unrelated_sha}:not-an-ancestor" "${tmp_dir}/selected.outputs"
grep -Fq "run-1@${mismatch_sha}:build-input-mismatch" "${tmp_dir}/selected.outputs"

changed_identity="$(cd "${repo}" && source "${ROOT_DIR}/scripts/ci/trial-resume-build-identity.sh" && trial_resume_build_identity "${mismatch_sha}")"
if [[ "${changed_identity}" == "${source_build_identity}" ]]; then
  echo "runtime input negative control did not change the build identity" >&2
  exit 1
fi

jq -n --arg sha "$compatible_sha" '
  {total_count: 4, artifacts: ([range(1;4) | {id: ., name: "burin-linux", expired: false,
    workflow_run: {id: 5, head_sha: $sha, head_branch: "main"}}] +
    [{id: 4, name: "burin-linux", expired: false,
      workflow_run: {id: 3, head_sha: $sha, head_branch: "main"}}])}
' >"${tmp_dir}/duplicate-index.json"
FAKE_ARTIFACT_INDEX="${tmp_dir}/duplicate-index.json" run_reuse "${tmp_dir}/runs" \
  "${tmp_dir}/deduplicated" "${tmp_dir}/deduplicated.outputs" "${tmp_dir}/deduplicated.env"
grep -Fxq 'reused=true' "${tmp_dir}/deduplicated.outputs"
grep -Fxq 'scanned_count=2' "${tmp_dir}/deduplicated.outputs"

for invalid_index in '{"total_count":1,"artifacts":[]}' '{"total_count":0,"artifacts":null}'; do
  printf '%s\n' "$invalid_index" >"${tmp_dir}/invalid-index.json"
  FAKE_ARTIFACT_INDEX="${tmp_dir}/invalid-index.json" run_reuse "${tmp_dir}/runs" \
    "${tmp_dir}/invalid" "${tmp_dir}/invalid.outputs" "${tmp_dir}/invalid.env"
  grep -Fxq 'reused=false' "${tmp_dir}/invalid.outputs"
  grep -Fxq 'status=artifact_index_unavailable' "${tmp_dir}/invalid.outputs"
  test ! -e "${tmp_dir}/invalid/burin.compatibility.json"
done

printf '%s\n' '{"total_count":0,"artifacts":[]}' >"${tmp_dir}/empty-index.json"
FAKE_ARTIFACT_INDEX="${tmp_dir}/empty-index.json" run_reuse "${tmp_dir}/runs" \
  "${tmp_dir}/empty" "${tmp_dir}/empty.outputs" "${tmp_dir}/empty.env"
grep -Fxq 'status=artifact_unavailable' "${tmp_dir}/empty.outputs"
grep -Fxq 'pending_count=1' "${tmp_dir}/empty.outputs"

jq -n --arg queued "$unrelated_sha" --arg main "$compatible_sha" '
  {total_count: 42, artifacts: ([range(1;42) | {id: ., name: "burin-linux", expired: false,
    workflow_run: {id: (1000 + .), head_sha: $queued, head_branch: "gh-readonly-queue/main/busy"}}] +
    [{id: 43, name: "burin-linux", expired: false,
      workflow_run: {id: 3, head_sha: $main, head_branch: "main"}}])}
' >"${tmp_dir}/busy-queue-index.json"
FAKE_ARTIFACT_INDEX="${tmp_dir}/busy-queue-index.json" run_reuse "${tmp_dir}/runs" \
  "${tmp_dir}/busy-queue" "${tmp_dir}/busy-queue.outputs" "${tmp_dir}/busy-queue.env"
grep -Fxq 'reused=true' "${tmp_dir}/busy-queue.outputs"

echo "reuse-burin-linux-artifact.sh: all cases passed"
