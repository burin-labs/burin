#!/bin/bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
tmp_dir="$(mktemp -d "${TMPDIR:-/tmp}/burin-harn-cache-identity-test.XXXXXX")"
trap 'rm -rf "${tmp_dir}"' EXIT

fixture="${tmp_dir}/repo"
mkdir -p \
    "${fixture}/scripts/ci" \
    "${fixture}/scripts/lib" \
    "${fixture}/scripts/tests" \
    "${fixture}/Sources/BurinCore/Resources/pipelines" \
    "${fixture}/.github/actions/fetch-harn"
cp "${ROOT_DIR}/scripts/harn-cache-identity.sh" "${fixture}/scripts/harn-cache-identity.sh"
cp "${ROOT_DIR}/scripts/lib/harn-bytecode-artifact-contract.sh" \
    "${fixture}/scripts/lib/harn-bytecode-artifact-contract.sh"
cp "${ROOT_DIR}/scripts/lib/harn-precompile-roots.sh" \
    "${fixture}/scripts/lib/harn-precompile-roots.sh"
cp "${ROOT_DIR}/scripts/lib/harn-version.sh" "${fixture}/scripts/lib/harn-version.sh"
printf '# fetch\n' > "${fixture}/scripts/fetch-harn.sh"
printf '# layout\n' > "${fixture}/scripts/harn-bundle-layout.sh"
printf '# release artifact receipt\n' > "${fixture}/scripts/lib/harn-release-artifact.sh"
printf '# precompile\n' > "${fixture}/scripts/lib/precompile-pipelines.sh"
printf '# handoff\n' > "${fixture}/scripts/ci/harn-bytecode-handoff.sh"
printf 'name: fixture\n' > "${fixture}/.github/actions/fetch-harn/action.yml"
mkdir -p "${fixture}/.github/actions/fetch-harn/vendor"
printf '# projection verifier\n' > "${fixture}/.github/actions/fetch-harn/vendor/verify-projection.py"
printf '{}\n' > "${fixture}/.github/actions/fetch-harn/vendor/provenance.json"
printf 'fn main() {}\n' > "${fixture}/scripts/tests/example.harn"
printf 'fn helper() {}\n' > "${fixture}/scripts/lib/helper.harn"
printf 'fn entry() {}\n' > "${fixture}/scripts/entry.harn"
printf 'fn library() {}\n' > "${fixture}/Sources/BurinCore/Resources/pipelines/library.harn"
printf '[workspace]\n' > "${fixture}/harn.toml"
printf 'version = 1\n' > "${fixture}/harn.lock"
printf 'v9.9.9\n' > "${fixture}/.harn-version"
chmod +x "${fixture}/scripts/harn-cache-identity.sh"

identity() {
    "${fixture}/scripts/harn-cache-identity.sh"
}

precompile_context_identity() (
    # Exercise the stamp owner against the same dependency closure used by the
    # Actions-key projection, so a fixture edit can prove both move together.
    . "${ROOT_DIR}/scripts/lib/harn-precompile-roots.sh"
    . "${ROOT_DIR}/scripts/lib/precompile-pipelines.sh"
    harn_precompile_select_roots \
        "${BURIN_HARN_PRECOMPILE_ROOTS:-pipelines,scripts-lib,scripts-tests}"
    context_paths=("${fixture}/harn.toml" "${fixture}/harn.lock")
    for context_root in "${BURIN_HARN_PRECOMPILE_CONTEXT_ROOTS[@]}"; do
        relative_path="$(harn_precompile_root_source_path "${context_root}")"
        context_paths+=("${fixture}/${relative_path}")
    done
    harn_precompile_context_digest "${context_paths[@]}"
)

field() {
    local output="$1"
    local name="$2"
    printf '%s\n' "${output}" | sed -n "s/^${name}=//p"
}

assert_equal() {
    local actual="$1"
    local expected="$2"
    local message="$3"
    if [[ "${actual}" != "${expected}" ]]; then
        echo "assertion failed: ${message}: got '${actual}', expected '${expected}'" >&2
        exit 1
    fi
}

assert_not_equal() {
    local left="$1"
    local right="$2"
    local message="$3"
    if [[ "${left}" == "${right}" ]]; then
        echo "assertion failed: ${message}: both were '${left}'" >&2
        exit 1
    fi
}

# Stock macOS Bash 3.2 raises an unbound-variable error when an empty array is
# expanded under nounset. The shared parser must accept its first root without
# ever expanding the initially empty result array.
(
    set -u
    # shellcheck source=../lib/harn-precompile-roots.sh
    . "${fixture}/scripts/lib/harn-precompile-roots.sh"
    harn_precompile_select_roots "pipelines,scripts-lib"
    assert_equal "${BURIN_HARN_PRECOMPILE_NORMALIZED_ROOTS}" "pipelines,scripts-lib" \
        "root selection is safe under nounset"
    assert_equal "${BURIN_HARN_PRECOMPILE_NORMALIZED_CONTEXT_ROOTS}" \
        "pipelines,scripts" \
        "selected roots expose their canonical compiler context"
    if harn_precompile_select_roots "" >"${tmp_dir}/empty.out" 2>"${tmp_dir}/empty.err"; then
        echo "empty precompile roots unexpectedly passed under nounset" >&2
        exit 1
    else
        assert_equal "$?" "2" "empty roots retain the parser's refusal status under nounset"
    fi
    grep -Fq 'Harn precompile root selection is empty' "${tmp_dir}/empty.err"
    if harn_precompile_select_roots "pipelines," \
        >"${tmp_dir}/trailing-empty.out" 2>"${tmp_dir}/trailing-empty.err"; then
        echo "trailing empty precompile root unexpectedly passed under nounset" >&2
        exit 1
    else
        assert_equal "$?" "2" "trailing empty roots fail closed under nounset"
    fi
    grep -Fq 'unknown Harn precompile root: <empty>' "${tmp_dir}/trailing-empty.err"
    if harn_precompile_select_roots $'pipelines,\nscripts-lib' \
        >"${tmp_dir}/line-break.out" 2>"${tmp_dir}/line-break.err"; then
        echo "line-broken precompile roots unexpectedly passed under nounset" >&2
        exit 1
    else
        assert_equal "$?" "2" "line-broken roots fail closed under nounset"
    fi
    grep -Fq 'unknown Harn precompile root: <line-break>' "${tmp_dir}/line-break.err"
    harn_precompile_select_roots "" true
    assert_equal "${BURIN_HARN_PRECOMPILE_NORMALIZED_ROOTS}" "" \
        "an explicitly allowed empty alternate selection passes under nounset"
    assert_equal "${BURIN_HARN_PRECOMPILE_NORMALIZED_CONTEXT_ROOTS}" "" \
        "an empty alternate selection has no compiler context"
    harn_precompile_select_roots "scripts-tests"
    assert_equal "${BURIN_HARN_PRECOMPILE_NORMALIZED_CONTEXT_ROOTS}" \
        "pipelines,scripts" \
        "test compilation includes its library, entry-script and pipeline dependencies"
    harn_precompile_select_publication "pipelines,scripts-lib,scripts-tests" "pipelines,scripts-lib"
    assert_equal "$BURIN_HARN_PRECOMPILE_NORMALIZED_ROOTS" "pipelines,scripts-lib,scripts-tests" \
        "publication preserves the compiled selection"
    assert_equal "$BURIN_HARN_PRECOMPILE_NORMALIZED_CONTEXT_ROOTS" \
        "pipelines,scripts" \
        "publication preserves the compiled context"
    assert_equal "$BURIN_HARN_PRECOMPILE_PUBLICATION_ROOTS" "pipelines,scripts-lib" \
        "full compilation can publish the review subset"
    harn_precompile_select_publication "pipelines" ""
    assert_equal "$BURIN_HARN_PRECOMPILE_PUBLICATION_ROOTS" "" "no alternate publication is valid"
    harn_precompile_select_publication "pipelines" "pipelines"
    assert_equal "$BURIN_HARN_PRECOMPILE_PUBLICATION_ROOTS" "pipelines" "equal selections are valid"
    for alternate in scripts-tests pipelines,scripts-tests; do
        if harn_precompile_select_publication "pipelines" "$alternate" \
            >"${tmp_dir}/publication.out" 2>"${tmp_dir}/publication.err"; then
            echo "uncompiled publication root unexpectedly accepted: $alternate" >&2
            exit 1
        else
            assert_equal "$?" "2" "disjoint or broader publication fails closed"
        fi
        assert_equal "$(cat "${tmp_dir}/publication.err")" \
            "cannot publish uncompiled Harn root: scripts-tests" "missing compiled root is named"
    done
)

without_revision="$(identity)"
assert_equal "$(field "${without_revision}" revision_present)" "false" \
    "an absent source revision selects released provenance"

# Wrapper changes affect execution admission, not the immutable binary caches.
printf '# changed wrapper\n' > "${fixture}/scripts/harnw"
changed_wrapper="$(identity)"
for digest in source_runtime_digest release_runtime_digest; do
    assert_equal "$(field "${without_revision}" "${digest}")" \
        "$(field "${changed_wrapper}" "${digest}")" \
        "wrapper edits do not invalidate ${digest}"
done

printf '%040d\n' 1 > "${fixture}/.harn-revision"
with_revision="$(identity)"
assert_equal "$(field "${with_revision}" revision_present)" "true" \
    "a valid source revision is projected once"
assert_not_equal \
    "$(field "${without_revision}" source_runtime_digest)" \
    "$(field "${with_revision}" source_runtime_digest)" \
    "source-runtime identity includes the revision"
assert_equal \
    "$(field "${without_revision}" release_runtime_digest)" \
    "$(field "${with_revision}" release_runtime_digest)" \
    "released-runtime identity excludes the source-only override"
assert_not_equal \
    "$(field "${without_revision}" bytecode_runtime_digest)" \
    "$(field "${with_revision}" bytecode_runtime_digest)" \
    "bytecode runtime identity includes the revision"

cp "${fixture}/scripts/lib/harn-release-artifact.sh" "${tmp_dir}/release-artifact-contract"
printf '# changed receipt contract\n' >> "${fixture}/scripts/lib/harn-release-artifact.sh"
changed_receipt_contract="$(identity)"
assert_not_equal \
    "$(field "${with_revision}" release_runtime_digest)" \
    "$(field "${changed_receipt_contract}" release_runtime_digest)" \
    "release-runtime identity includes its artifact receipt contract"
cp "${tmp_dir}/release-artifact-contract" "${fixture}/scripts/lib/harn-release-artifact.sh"

cp "${fixture}/scripts/lib/harn-bytecode-artifact-contract.sh" \
    "${tmp_dir}/bytecode-artifact-contract"
printf '\n# changed bytecode artifact contract\n' \
    >> "${fixture}/scripts/lib/harn-bytecode-artifact-contract.sh"
changed_bytecode_contract="$(identity)"
assert_not_equal \
    "$(field "${with_revision}" bytecode_runtime_digest)" \
    "$(field "${changed_bytecode_contract}" bytecode_runtime_digest)" \
    "bytecode runtime identity includes its artifact contract"
cp "${tmp_dir}/bytecode-artifact-contract" \
    "${fixture}/scripts/lib/harn-bytecode-artifact-contract.sh"

version_mtime="${tmp_dir}/version-mtime"
cp -p "${fixture}/.harn-version" "${version_mtime}"
printf 'v9.9.8\n' > "${fixture}/.harn-version"
touch -r "${version_mtime}" "${fixture}/.harn-version"
changed_pin="$(identity)"
assert_not_equal \
    "$(field "${with_revision}" release_runtime_digest)" \
    "$(field "${changed_pin}" release_runtime_digest)" \
    "same-mtime pin content changes invalidate the released runtime"
assert_not_equal \
    "$(field "${with_revision}" bytecode_runtime_digest)" \
    "$(field "${changed_pin}" bytecode_runtime_digest)" \
    "same-mtime pin content changes invalidate bytecode runtime identity"

source_mtime="${tmp_dir}/source-mtime"
cp -p "${fixture}/scripts/tests/example.harn" "${source_mtime}"
printf 'fn other() {}\n' > "${fixture}/scripts/tests/example.harn"
touch -r "${source_mtime}" "${fixture}/scripts/tests/example.harn"
changed_source="$(identity)"
assert_not_equal \
    "$(field "${changed_pin}" bytecode_source_digest)" \
    "$(field "${changed_source}" bytecode_source_digest)" \
    "same-mtime Harn source changes invalidate the bytecode source identity"
assert_equal \
    "$(field "${changed_pin}" source_runtime_digest)" \
    "$(field "${changed_source}" source_runtime_digest)" \
    "pipeline edits do not invalidate the immutable runtime bundle"

narrowed_before="$(BURIN_HARN_PRECOMPILE_ROOTS=pipelines identity)"
narrowed_context_before="$(BURIN_HARN_PRECOMPILE_ROOTS=pipelines precompile_context_identity)"
printf 'fn skipped() {}\n' > "${fixture}/scripts/tests/example.harn"
narrowed_after_skipped_test="$(BURIN_HARN_PRECOMPILE_ROOTS=pipelines identity)"
narrowed_context_after_skipped_test="$(BURIN_HARN_PRECOMPILE_ROOTS=pipelines \
    precompile_context_identity)"
assert_equal \
    "$(field "${narrowed_before}" bytecode_source_digest)" \
    "$(field "${narrowed_after_skipped_test}" bytecode_source_digest)" \
    "an unselected scripts tree does not invalidate pipeline bytecode identity"
assert_equal "${narrowed_context_before}" "${narrowed_context_after_skipped_test}" \
    "an unselected scripts tree does not invalidate pipeline precompile stamps"
# A library selection includes its top-level entry-script imports.
narrowed_after_skipped_test="$(BURIN_HARN_PRECOMPILE_ROOTS=pipelines,scripts-lib identity)"
narrowed_context_after_skipped_test="$(BURIN_HARN_PRECOMPILE_ROOTS=pipelines,scripts-lib \
    precompile_context_identity)"
for imported in scripts/entry.harn; do
    cp "${fixture}/${imported}" "${tmp_dir}/imported"
    printf 'fn imported_changed() {}\n' > "${fixture}/${imported}"
    assert_not_equal \
        "$(field "${narrowed_after_skipped_test}" bytecode_source_digest)" \
        "$(field "$(BURIN_HARN_PRECOMPILE_ROOTS=pipelines,scripts-lib identity)" \
            bytecode_source_digest)" \
        "a library selection's identity includes ${imported}"
    assert_not_equal "${narrowed_context_after_skipped_test}" \
        "$(BURIN_HARN_PRECOMPILE_ROOTS=pipelines,scripts-lib precompile_context_identity)" \
        "a library selection's precompile stamp includes ${imported}"
    cp "${tmp_dir}/imported" "${fixture}/${imported}"
done
printf 'fn changed_helper() {}\n' > "${fixture}/scripts/lib/helper.harn"
narrowed_after_selected_lib="$(BURIN_HARN_PRECOMPILE_ROOTS=pipelines,scripts-lib identity)"
narrowed_context_after_selected_lib="$(BURIN_HARN_PRECOMPILE_ROOTS=pipelines,scripts-lib \
    precompile_context_identity)"
assert_not_equal \
    "$(field "${narrowed_after_skipped_test}" bytecode_source_digest)" \
    "$(field "${narrowed_after_selected_lib}" bytecode_source_digest)" \
    "a selected library root invalidates narrowed bytecode identity"
assert_not_equal "${narrowed_context_after_skipped_test}" \
    "${narrowed_context_after_selected_lib}" \
    "a selected library root invalidates narrowed precompile stamps"
printf 'version = 2\n' > "${fixture}/harn.lock"
narrowed_after_lock="$(BURIN_HARN_PRECOMPILE_ROOTS=pipelines,scripts-lib identity)"
assert_not_equal \
    "$(field "${narrowed_after_selected_lib}" bytecode_source_digest)" \
    "$(field "${narrowed_after_lock}" bytecode_source_digest)" \
    "the compiler lock context invalidates narrowed bytecode identity"
tests_only_before="$(BURIN_HARN_PRECOMPILE_ROOTS=scripts-tests identity)"
printf 'fn dependency_changed() {}\n' > "${fixture}/scripts/lib/helper.harn"
tests_only_after_lib="$(BURIN_HARN_PRECOMPILE_ROOTS=scripts-tests identity)"
assert_not_equal \
    "$(field "${tests_only_before}" bytecode_source_digest)" \
    "$(field "${tests_only_after_lib}" bytecode_source_digest)" \
    "a test-only selection includes its scripts-lib dependency in identity"
printf 'fn pipeline_dependency_changed() {}\n' \
    > "${fixture}/Sources/BurinCore/Resources/pipelines/library.harn"
tests_only_after_pipeline="$(BURIN_HARN_PRECOMPILE_ROOTS=scripts-tests identity)"
assert_not_equal \
    "$(field "${tests_only_after_lib}" bytecode_source_digest)" \
    "$(field "${tests_only_after_pipeline}" bytecode_source_digest)" \
    "a test-only selection includes its pipeline dependency in identity"
if BURIN_HARN_PRECOMPILE_ROOTS=pipelines,pipelines identity \
    >"${tmp_dir}/duplicate.out" 2>"${tmp_dir}/duplicate.err"; then
    echo "duplicate precompile roots unexpectedly produced an identity" >&2
    exit 1
fi
grep -Fq 'duplicate Harn precompile root: pipelines' "${tmp_dir}/duplicate.err"

cp "${fixture}/.harn-version" "${tmp_dir}/valid-version"
rm "${fixture}/.harn-version"
if identity >"${tmp_dir}/missing.out" 2>"${tmp_dir}/missing.err"; then
    echo "missing .harn-version unexpectedly produced an identity" >&2
    exit 1
fi
grep -Fq 'harn cache identity: required file missing: .harn-version' "${tmp_dir}/missing.err"

cp "${tmp_dir}/valid-version" "${fixture}/.harn-version"
printf 'not-a-version\n' > "${fixture}/.harn-version"
if identity >"${tmp_dir}/bad-version.out" 2>"${tmp_dir}/bad-version.err"; then
    echo "malformed .harn-version unexpectedly produced an identity" >&2
    exit 1
fi
grep -Fq 'harn cache identity: malformed .harn-version' "${tmp_dir}/bad-version.err"

printf 'v9.9.9\n' > "${fixture}/.harn-version"
printf 'short\n' > "${fixture}/.harn-revision"
if identity >"${tmp_dir}/bad-revision.out" 2>"${tmp_dir}/bad-revision.err"; then
    echo "malformed .harn-revision unexpectedly produced an identity" >&2
    exit 1
fi
grep -Fq 'harn cache identity: malformed .harn-revision' "${tmp_dir}/bad-revision.err"

action="${ROOT_DIR}/.github/actions/fetch-harn/action.yml"
if grep -Fq 'hashFiles(' "${action}"; then
    echo "fetch-harn action still derives an execution-critical identity with hashFiles" >&2
    exit 1
fi
identity_line="$(grep -nF 'name: Compute Harn cache identity' "${action}" | cut -d: -f1)"
first_cache_line="$(grep -nF 'uses: actions/cache@' "${action}" | head -1 | cut -d: -f1)"
if [[ -z "${identity_line}" || -z "${first_cache_line}" || "${identity_line}" -ge "${first_cache_line}" ]]; then
    echo "the owned identity diagnostic must run before every cache restore" >&2
    exit 1
fi

for output in revision_present source_runtime_digest release_runtime_digest bytecode_runtime_digest bytecode_source_digest; do
    grep -Fq "steps.identity.outputs.${output}" "${action}" || {
        echo "composite action does not expose/use identity output ${output}" >&2
        exit 1
    }
done

# Values appended to GITHUB_ENV become runner-process variables, not entries in
# the Actions expression `env` context. Cache actions evaluate their `with`
# inputs as expressions, so the shared multiline path list must be a real step
# output consumed by the eager restore, on-demand restore and alternate publication.
if grep -Fq 'env.BURIN_HARN_BYTECODE_PATHS' "${action}"; then
    echo "bytecode cache paths still cross an unavailable GITHUB_ENV expression seam" >&2
    exit 1
fi
path_consumers="$(grep -Fc 'path: ${{ steps.roots.outputs.paths }}' "${action}")"
if [[ "${path_consumers}" -ne 3 ]]; then
    echo "expected both restores and alternate publication to consume the roots-step path output" >&2
    exit 1
fi
grep -Fq "echo 'paths<<PATHS_EOF'" "${action}" || {
    echo "roots step does not publish the canonical multiline cache paths" >&2
    exit 1
}

python3 - "${ROOT_DIR}" <<'PY'
import json
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile

root = Path(sys.argv[1])
owner = 'scripts/harn-cache-identity.sh'
def project(directory):
    return json.loads(subprocess.run(
        ['bash', str(directory / owner), '--execution-contract-files'],
        check=True, capture_output=True, text=True).stdout)

projection = project(root)
files = set(projection['files'])
assert projection['schemaVersion'] == 1
assert projection['optional'] == ['.harn-revision']
assert len(files) == len(projection['files'])
assert all((root / path).is_file() for path in files)
assert {owner, 'scripts/harnw', '.harn-version', 'harn.toml', 'harn.lock'} <= files

# An empty checkout can project without sourcing helpers, reading pins, digesting
# Harn trees, fetching a runtime or creating cache state.
with tempfile.TemporaryDirectory(prefix='harn-execution-projection-') as temp:
    empty = Path(temp)
    (empty / 'scripts').mkdir()
    shutil.copyfile(root / owner, empty / owner)
    assert project(empty) == projection
    assert sorted(str(p.relative_to(empty)) for p in empty.rglob('*')) == ['scripts', owner]

directive = re.compile(r'^# shellcheck source=(scripts/[\w./-]+)$')
def top_level_sources(text):
    pending = None
    dependencies = set()
    for line in text.splitlines():
        match = directive.match(line)
        if match:
            pending = match.group(1)
        elif line.startswith(('. "', 'source "')):
            assert pending is not None, f'unannotated runtime source: {line}'
            dependencies.add(pending)
            pending = None
        elif line and not line.startswith('#'):
            pending = None
    return dependencies

# Follow the actual top-level sourced acquisition/selection chain. Conditional
# eval-origin and source-build-only imports do not run on the certified launch.
pending = ['scripts/harnw', 'scripts/fetch-harn.sh', owner]
visited = set()
while pending:
    path = pending.pop()
    if path in visited:
        continue
    visited.add(path)
    dependencies = top_level_sources((root / path).read_text())
    assert dependencies <= files, f'{path} has unguarded runtime sources: {dependencies - files}'
    pending.extend(dependencies)
assert 'scripts/lib/harn-pin-status.sh' in visited
assert 'scripts/lib/precompile-cache.sh' in visited

# These are directly executed helpers rather than sourced Bash modules. Derive
# their repository paths from the real commands, including option-first argv.
for path in ['scripts/harnw', 'scripts/fetch-harn.sh']:
    text = (root / path).read_text()
    helpers = set(re.findall(r'"\$\{SCRIPT_DIR\}/([\w/-]+\.(?:js|py))"', text))
    assert helpers, f'{path} must reach its executed helper control'
    assert {'scripts/' + helper for helper in helpers} <= files

synthetic = (root / 'scripts/harnw').read_text() + (
    '\n# shellcheck source=scripts/lib/unreported-runtime.sh\n'
    '. "${SCRIPT_DIR}/lib/unreported-runtime.sh"\n')
assert not top_level_sources(synthetic) <= files, 'new sourced helper must fail the inventory'
print(f'Execution projection: {len(files)} required files, explicit optional pin, '
      f'{len(visited)} reached shell sources; missing-helper control refused')
PY

# Scratch fixtures that tests create under .harn-tmp while the checkout is in use
# (the pipeline-reachability test) are not sources: they must not move the key a
# concurrent cache-warmth probe computes. A real source beside them still does.
rm -f "${fixture}/.harn-revision"
scratch_before="$(identity)"
scratch_context_before="$(precompile_context_identity)"
mkdir -p "${fixture}/scripts/tests/.harn-tmp/pipeline-reachability-x/scripts/tests"
printf 'fn scratch() {}\n' > "${fixture}/scripts/tests/.harn-tmp/pipeline-reachability-x/lib.harn"
assert_equal "$(identity)" "${scratch_before}" "a .harn-tmp fixture does not move the cache identity"
assert_equal "$(precompile_context_identity)" "${scratch_context_before}" \
    "a .harn-tmp fixture does not move the compiler context digest"
printf 'fn real() {}\n' > "${fixture}/scripts/tests/real.harn"
assert_not_equal "$(identity)" "${scratch_before}" "a real source beside the scratch directory still moves the identity"
rm -f "${fixture}/scripts/tests/real.harn"
rm -rf "${fixture}/scripts/tests/.harn-tmp"

echo "Harn cache identity tests passed"
