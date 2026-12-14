#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
source "$ROOT_DIR/scripts/tests/lib/git-fixture.sh"
tmp_dir="$(mktemp -d "${TMPDIR:-/tmp}/burin-harn-bytecode-handoff-test.XXXXXX")"
trap 'rm -rf "${tmp_dir}"' EXIT

fixture="${tmp_dir}/repo"
mkdir -p \
  "${fixture}/.github/actions/fetch-harn" \
  "${fixture}/Sources/BurinCore/Resources/bin" \
  "${fixture}/Sources/BurinCore/Resources/pipelines/lib" \
  "${fixture}/scripts/ci" \
  "${fixture}/scripts/lib/nested" \
  "${fixture}/scripts/tests/nested"
cp "${ROOT_DIR}/scripts/ci/harn-bytecode-handoff.sh" "${fixture}/scripts/ci/"
cp "${ROOT_DIR}/scripts/harn-cache-identity.sh" "${fixture}/scripts/"
cp "${ROOT_DIR}/scripts/lib/harn-bytecode-artifact-contract.sh" "${fixture}/scripts/lib/"
cp "${ROOT_DIR}/scripts/lib/harn-precompile-roots.sh" "${fixture}/scripts/lib/"
cp "${ROOT_DIR}/scripts/lib/harn-release-artifact.sh" "${fixture}/scripts/lib/"
cp "${ROOT_DIR}/scripts/lib/harn-version.sh" "${fixture}/scripts/lib/"
printf '# fetch\n' > "${fixture}/scripts/fetch-harn.sh"
printf '# layout\n' > "${fixture}/scripts/harn-bundle-layout.sh"
printf '# precompile\n' > "${fixture}/scripts/lib/precompile-pipelines.sh"
printf 'name: fixture\n' > "${fixture}/.github/actions/fetch-harn/action.yml"
printf 'v0.10.111\n' > "${fixture}/.harn-version"
printf '[workspace]\n' > "${fixture}/harn.toml"
printf 'version = 1\n' > "${fixture}/harn.lock"
printf 'fn product() {}\n' > "${fixture}/Sources/BurinCore/Resources/pipelines/lib/product.harn"
printf 'fn library() {}\n' > "${fixture}/scripts/lib/nested/library.harn"
printf 'test example() {}\n' > "${fixture}/scripts/tests/nested/example.harn"

# Populate any remaining inputs from the cache identity owner's census. Keep
# the synthetic files above, which the handoff tests intentionally mutate.
"${ROOT_DIR}/scripts/harn-cache-identity.sh" --execution-contract-files \
  | jq -er '.files[]' > "${tmp_dir}/identity-inputs"
while IFS= read -r path; do
  if [[ ! -e "${fixture}/${path}" ]]; then
    mkdir -p "$(dirname "${fixture}/${path}")"
    cp "${ROOT_DIR}/${path}" "${fixture}/${path}"
  fi
done < "${tmp_dir}/identity-inputs"

cat > "${fixture}/Sources/BurinCore/Resources/bin/harn" <<'EOF'
#!/usr/bin/env bash
if [[ "${1:-}" == "--version" || "${1:-}" == "-V" ]]; then
  echo 'harn 0.10.111'
elif [[ "${1:-}" == "precompile" && "${2:-}" == "--artifact-contract" ]]; then
  echo "${FAKE_HARN_ARTIFACT_CONTRACT:-harn.precompile.artifacts/relocatable-v1}"
else
  exit 2
fi
EOF
chmod +x \
  "${fixture}/scripts/ci/harn-bytecode-handoff.sh" \
  "${fixture}/scripts/harn-cache-identity.sh" \
  "${fixture}/Sources/BurinCore/Resources/bin/harn"

contract_owner="${ROOT_DIR}/scripts/lib/harn-bytecode-artifact-contract.sh"
for adapter in \
  "${ROOT_DIR}/scripts/ci/harn-bytecode-handoff.sh" \
  "${ROOT_DIR}/scripts/harn-cache-identity.sh" \
  "${ROOT_DIR}/scripts/lib/precompile-cache.sh" \
  "${ROOT_DIR}/scripts/lib/precompile-pipelines.sh"; do
  grep -Fq 'harn-bytecode-artifact-contract.sh' "${adapter}" \
    || { echo "bytecode adapter bypasses the artifact contract: ${adapter}" >&2; exit 1; }
  if grep -Fq 'harn.precompile.artifacts/relocatable-v1' "${adapter}"; then
    echo "bytecode adapter duplicates the relocatable contract token: ${adapter}" >&2
    exit 1
  fi
done
for owner_function in \
  harn_bytecode_digest_files \
  harn_bytecode_probe_contract \
  harn_bytecode_artifact_tree_valid \
  harn_bytecode_validate_archive \
  harn_bytecode_validate_manifest_shape; do
  [[ "$(find "${ROOT_DIR}/scripts" -type f -name '*.sh' -exec grep -l "^${owner_function}[(]" {} + | wc -l | tr -d '[:space:]')" == 1 ]] \
    || { echo "${owner_function} regained parallel owners" >&2; exit 1; }
  grep -Fq "${owner_function}()" "${contract_owner}"
done

digest_fixture="${tmp_dir}/digest"
mkdir -p "${digest_fixture}"
printf 'first\0body\n' > "${digest_fixture}/space name.harn"
printf 'second\n' > "${digest_fixture}/café.harn"
touch "${digest_fixture}/empty.harn"
source "${contract_owner}"
for locale in C en_US.UTF-8; do
  expected="$(
    export LC_ALL="${locale}"
    for path in 'space name.harn' 'café.harn' empty.harn; do
      printf 'path %s\n%s\nbody %s\n' "${#path}" "${path}" \
        "$(wc -c < "${digest_fixture}/${path}" | tr -d '[:space:]')"
      cat "${digest_fixture}/${path}"
      printf '\n'
    done | harn_bytecode_sha256_stream
  )"
  actual="$(LC_ALL="${locale}" harn_bytecode_digest_files \
    "${digest_fixture}" './space name.harn' 'café.harn' empty.harn)"
  [[ "${actual}" == "${expected}" ]] \
    || { echo "batch digest changed existing framing under ${locale}" >&2; exit 1; }
done
printf 'raise RuntimeError("workspace must not supply hash implementation")\n' \
  > "${digest_fixture}/hashlib.py"
isolated_digest="$(
  cd "${digest_fixture}"
  PYTHONPATH="${digest_fixture}" harn_bytecode_digest_files \
    "${digest_fixture}" empty.harn
)"
[[ "${isolated_digest}" == "$(harn_bytecode_digest_files "${digest_fixture}" empty.harn)" ]]
ln -s empty.harn "${digest_fixture}/linked.harn"
for rejected in missing.harn linked.harn; do
  if harn_bytecode_digest_files "${digest_fixture}" "${rejected}" \
    > "${tmp_dir}/rejected-digest" 2>/dev/null; then
    echo "invalid source emitted an accepted digest: ${rejected}" >&2
    exit 1
  fi
  [[ ! -s "${tmp_dir}/rejected-digest" ]]
done

# Native Windows process launches cannot carry a large closure on argv.
long_directory="$(printf '%090d' 0)"
mkdir -p "${digest_fixture}/${long_directory}" "${tmp_dir}/bounded-argv-bin"
long_paths=()
for ((index = 0; index < 160; index++)); do
  long_path="${long_directory}/$(printf 'source_%0140d.harn' "${index}")"
  touch "${digest_fixture}/${long_path}"
  long_paths+=("${long_path}")
done
expected_large_digest="$(harn_bytecode_digest_files "${digest_fixture}" "${long_paths[@]}")"
real_python="$(command -v python3)"
cat > "${tmp_dir}/bounded-argv-bin/python3" <<'EOF'
#!/usr/bin/env bash
bytes=0
for argument in "$@"; do bytes=$((bytes + ${#argument} + 1)); done
if ((bytes > 32767)); then
  echo 'source closure exceeds native Windows command-line capacity' >&2
  exit 73
fi
if [[ "${TEST_DIGEST_DROP_PATHS:-0}" == 1 ]]; then
  IFS= read -r -d '' count
  cat >/dev/null
  printf '%s\0' "$count" | "$REAL_PYTHON" "$@"
  exit $?
fi
exec "$REAL_PYTHON" "$@"
EOF
chmod +x "${tmp_dir}/bounded-argv-bin/python3"
actual_large_digest="$(PATH="${tmp_dir}/bounded-argv-bin:${PATH}" REAL_PYTHON="${real_python}" \
  harn_bytecode_digest_files "${digest_fixture}" "${long_paths[@]}")"
[[ "${actual_large_digest}" == "${expected_large_digest}" ]]
if PATH="${tmp_dir}/bounded-argv-bin:${PATH}" REAL_PYTHON="${real_python}" TEST_DIGEST_DROP_PATHS=1 \
  harn_bytecode_digest_files "${digest_fixture}" "${long_paths[@]}" \
    > "${tmp_dir}/incomplete-digest" 2> "${tmp_dir}/incomplete-digest.err"; then
  echo 'incomplete source list emitted an accepted digest' >&2
  exit 1
fi
[[ ! -s "${tmp_dir}/incomplete-digest" ]]
grep -q 'incomplete source path list' "${tmp_dir}/incomplete-digest.err"

for stem in \
  Sources/BurinCore/Resources/pipelines/lib/product \
  scripts/lib/nested/library \
  scripts/tests/nested/example; do
  printf 'bytecode:%s\n' "${stem}" > "${fixture}/${stem}.harnbc"
  printf 'module:%s\n' "${stem}" > "${fixture}/${stem}.harnmod"
  printf 'interface:%s\n' "${stem}" > "${fixture}/${stem}.harnifc"
done
for root in Sources/BurinCore/Resources/pipelines scripts/lib scripts/tests; do
  printf 'harn 0.10.111 fixture-source-digest\n' > "${fixture}/${root}/.precompile-stamp"
done

handoff="${tmp_dir}/handoff"
export RUNNER_OS=Linux RUNNER_ARCH=X64
(
  cd "${fixture}"
  git init -q
  git_fixture_configure . Test test@example.com
  git add .
  git commit -qm fixture
  ./scripts/ci/harn-bytecode-handoff.sh create "${handoff}"
)

find "${fixture}/Sources/BurinCore/Resources/pipelines" "${fixture}/scripts/lib" "${fixture}/scripts/tests" \
  -type f \( -name '*.harnbc' -o -name '*.harnmod' -o -name '*.harnifc' -o -name '.precompile-stamp' \) -delete
printf 'stale prefix-cache module\n' > "${fixture}/scripts/lib/nested/deleted.harnmod"
printf 'stale prefix-cache interface\n' > "${fixture}/scripts/lib/nested/deleted.harnifc"
restore_output="$(cd "${fixture}" && ./scripts/ci/harn-bytecode-handoff.sh restore "${handoff}")"
[[ "${restore_output}" == "restored=true" ]]
[[ -f "${fixture}/Sources/BurinCore/Resources/pipelines/lib/product.harnbc" ]]
[[ -f "${fixture}/scripts/lib/.precompile-stamp" ]]
[[ -f "${fixture}/scripts/tests/nested/example.harnmod" ]]
[[ "$(cat "${fixture}/scripts/tests/nested/example.harnifc")" == 'interface:scripts/tests/nested/example' ]]
[[ ! -e "${fixture}/scripts/lib/nested/deleted.harnmod" ]]
[[ ! -e "${fixture}/scripts/lib/nested/deleted.harnifc" ]]

artifact_tree="${tmp_dir}/artifact-tree"
mkdir "${artifact_tree}"
for extension in "${BURIN_HARN_BYTECODE_EXTENSIONS[@]}"; do
  printf 'owned artifact\n' > "${artifact_tree}/module.${extension}"
done
harn_bytecode_artifact_tree_valid "${artifact_tree}"
if (
  find() { printf '%s\0' "${artifact_tree}/module.harnbc"; return 1; }
  harn_bytecode_artifact_tree_valid "${artifact_tree}"
); then
  echo 'a partial failed filesystem census was accepted' >&2; exit 1
fi
mv "${artifact_tree}/module.harnbc" "${tmp_dir}/module.harnbc"
if harn_bytecode_artifact_tree_valid "${artifact_tree}"; then
  echo 'interface-only output was accepted as compiled bytecode' >&2; exit 1
fi
mv "${tmp_dir}/module.harnbc" "${artifact_tree}/module.harnbc"
printf 'unowned\n' > "${artifact_tree}/module.unknown"
if harn_bytecode_artifact_tree_valid "${artifact_tree}"; then
  echo 'unowned compiler output was accepted' >&2; exit 1
fi
rm "${artifact_tree}/module.unknown"
mv "${artifact_tree}/module.harnifc" "${tmp_dir}/outside.harnifc"
ln -s "${tmp_dir}/outside.harnifc" "${artifact_tree}/module.harnifc"
if harn_bytecode_artifact_tree_valid "${artifact_tree}"; then
  echo 'symlinked interface artifact was accepted' >&2; exit 1
fi
if harn_bytecode_owned_path_kind 'scripts/lib/../../escape.harnifc' >/dev/null 2>&1; then
  echo 'non-canonical owned-looking archive path was accepted' >&2; exit 1
fi
while IFS= read -r root; do
  for extension in "${BURIN_HARN_BYTECODE_EXTENSIONS[@]}"; do
    git -C "${ROOT_DIR}" check-ignore -q "${root}/contract-fixture.${extension}"
  done
done < <(harn_bytecode_source_roots)
paths="$(bash "${contract_owner}" cache-paths)"
while IFS= read -r root; do
  for extension in "${BURIN_HARN_BYTECODE_EXTENSIONS[@]}"; do
    printf '%s\n' "${paths}" | grep -Fxq "${root}/**/*.${extension}"
  done
done < <(harn_bytecode_source_roots)

empty="${tmp_dir}/empty"
mkdir "${empty}"
[[ "$(cd "${fixture}" && ./scripts/ci/harn-bytecode-handoff.sh restore "${empty}")" == "restored=false" ]]

expect_rejected() {
  local source="$1" needle="$2"
  if (cd "${fixture}" && ./scripts/ci/harn-bytecode-handoff.sh restore "${source}") \
    >"${tmp_dir}/rejected.out" 2>"${tmp_dir}/rejected.err"; then
    echo "invalid handoff unexpectedly restored: ${source}" >&2
    exit 1
  fi
  grep -Fq "${needle}" "${tmp_dir}/rejected.err"
}

tampered="${tmp_dir}/tampered"
cp -R "${handoff}" "${tampered}"
printf 'tampered\n' >> "${tampered}/payload.tar"
expect_rejected "${tampered}" 'manifest payload_sha256 mismatch'

wrong_source="${tmp_dir}/wrong-source"
cp -R "${handoff}" "${wrong_source}"
printf '// source identity changed\n' >> "${fixture}/scripts/lib/nested/library.harn"
expect_rejected "${wrong_source}" 'manifest bytecode_source_digest mismatch'
git -C "${fixture}" checkout -q -- scripts/lib/nested/library.harn

wrong_context="${tmp_dir}/wrong-context"
cp -R "${handoff}" "${wrong_context}"
printf 'version = 2\n' > "${fixture}/harn.lock"
expect_rejected "${wrong_context}" 'manifest bytecode_source_digest mismatch'
git -C "${fixture}" checkout -q -- harn.lock

wrong_runtime="${tmp_dir}/wrong-runtime"
cp -R "${handoff}" "${wrong_runtime}"
printf '# changed runtime bytes\n' >> "${fixture}/Sources/BurinCore/Resources/bin/harn"
expect_rejected "${wrong_runtime}" 'manifest harn_binary_sha256 mismatch'
git -C "${fixture}" checkout -q -- Sources/BurinCore/Resources/bin/harn

unknown_path="${tmp_dir}/unknown-path"
cp -R "${handoff}" "${unknown_path}"
printf 'unowned\n' > "${tmp_dir}/unowned"
tar -rf "${unknown_path}/payload.tar" -C "${tmp_dir}" unowned
expect_rejected "${unknown_path}" 'payload contains an unowned path'

wrong_contract="${tmp_dir}/wrong-contract"
cp -R "${handoff}" "${wrong_contract}"
if (cd "${fixture}" && FAKE_HARN_ARTIFACT_CONTRACT='harn.precompile.artifacts/other' \
  ./scripts/ci/harn-bytecode-handoff.sh restore "${wrong_contract}") \
  >"${tmp_dir}/contract.out" 2>"${tmp_dir}/contract.err"; then
  echo "non-relocatable runtime unexpectedly accepted the handoff" >&2
  exit 1
fi
grep -Fq 'runtime does not advertise harn.precompile.artifacts/relocatable-v1' "${tmp_dir}/contract.err"

duplicate_field="${tmp_dir}/duplicate-field"
cp -R "${handoff}" "${duplicate_field}"
printf 'schema=burin.harn-bytecode-handoff/v2\n' >> "${duplicate_field}/manifest"
expect_rejected "${duplicate_field}" 'manifest fields or ordering are invalid'

echo 'Harn bytecode handoff tests passed'
