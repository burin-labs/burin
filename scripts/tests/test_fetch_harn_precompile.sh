#!/bin/bash
#
# Proves the fetch-harn precompile step (scripts/lib/precompile-pipelines.sh):
#   1. installs the exact locked package graph without ambient state and
#      projects its active immutable generation into BurinCore resources;
#   2. batches exact source identity and shares only complete artifacts across
#      worktrees for runtimes whose bytecode contract is relocatable, using
#      Harn's typed host lease for miss election;
#   3. freezes every source root into one coherent compiler workspace;
#   4. produces adjacent .harnbc/.harnmod artifacts for a pipeline tree;
#   5. those artifacts warm a cold run — with an empty bytecode cache the run
#      HITS on the adjacent artifact, and MISSES once it is removed (this is
#      the whole point: the shipped artifact, not the machine's cache, warms
#      a fresh box);
#   6. stamps runtime, package context, and source, so exact repeats are no-ops while a source
#      edit after a fallback restore forces regeneration;
#   7. honors BURIN_SKIP_HARN_PRECOMPILE=1;
#   8. preserves restored artifacts after a partial compile but leaves the
#      tree unstamped and unpublished, since a failed source keeps its old artifact;
#   9. freezes the compiler workspace across A->B->A edits, stages cache restores,
#      and unifies lexical cache aliases under one lease domain;
#  10. discards output when source/runtime/context changes race compilation and
#      bounds only exact cache entries by count and bytes;
#  11. degrades to a no-op (never fails) when `harn precompile` is unavailable.
#
# Fast by construction: it precompiles a two-file scratch tree with the real
# pinned binary, not the ~370-module product tree.
set -euo pipefail
export HARN_SECRET_PROVIDERS=env

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"

# shellcheck source=scripts/lib/precompile-pipelines.sh
. "${ROOT_DIR}/scripts/lib/precompile-pipelines.sh"

HARN_BIN="${HARN_BIN:-${ROOT_DIR}/Sources/BurinCore/Resources/bin/harn}"
tmp_dir="$(mktemp -d "${TMPDIR:-/tmp}/burin-precompile-test.XXXXXX")"
trap 'rm -rf "${tmp_dir}"' EXIT

fail() {
    echo "FAIL: $1" >&2
    exit 1
}

# The runtime manifest projects the root package graph down to what bundled
# pipelines import. Checking it here keeps the failure fast and offline, ahead
# of fetch-harn's much later frozen-install validation.
# shellcheck source=scripts/lib/harn-packages.sh
. "${ROOT_DIR}/scripts/lib/harn-packages.sh"
harn_check_runtime_dependency_projection "${ROOT_DIR}" \
    || fail "runtime Harn dependencies must project the root dependencies bundled pipelines import"
echo "ok: runtime Harn dependencies are exactly the imported root dependencies"

# Isolate the machine-global bytecode cache so a "cold" run is genuinely cold.
# `HARN_CACHE_DIR` is not a synonym for `XDG_CACHE_HOME`, it OVERRIDES it, so
# isolating only the latter leaves the cache wherever the ambient environment
# points. CI sets `HARN_CACHE_DIR` to a Blacksmith sticky disk that survives
# between runs (ci.yml `harn-helper-tests`), which silently turned the cold-miss
# control below into a cache hit the first time that disk came back warm.
# Whatever selects the cache must be owned here, not just the generic XDG root.
export XDG_CACHE_HOME="${tmp_dir}/cache"
export HARN_CACHE_DIR="${tmp_dir}/cache/harn"
export BURIN_HARN_PRECOMPILE_CACHE_DIR="${tmp_dir}/shared-precompile-cache"

pipe_dir="${tmp_dir}/pipelines"
stamp="${pipe_dir}/.precompile-stamp"
mkdir -p "${pipe_dir}/sub"
printf 'pipeline main() { return 40 + 2 }\n' > "${pipe_dir}/root.harn"
printf 'pub fn helper() -> int { return 7 }\n' > "${pipe_dir}/sub/lib.harn"

run_is_cache_hit() {
    # Fresh isolated cache each probe so only the adjacent artifact can warm it.
    local probe_cache="${tmp_dir}/probe-cache.$$.${RANDOM}"
    local probe_binary="${2:-${HARN_BIN}}"
    local run_status=0 verdict=0
    local envelope="${probe_cache}.json" diagnostics="${probe_cache}.stderr"
    XDG_CACHE_HOME="${probe_cache}" HARN_CACHE_DIR="${probe_cache}/harn" \
        "${probe_binary}" time run --json "$1" >"${envelope}" 2>"${diagnostics}" \
        || run_status=$?
    # The fixture may deliberately return a nonzero integer. Require Harn's
    # successful run envelope and its matching process exit, then read only the
    # requested entry's compile decision, never another module's cache hit.
    python3 - "${envelope}" "${run_status}" "$1" <<'PY' || verdict=$?
import json
from pathlib import Path
import sys

try:
    envelope = json.loads(Path(sys.argv[1]).read_text())
    data = envelope["data"]
    assert envelope["ok"] is True and envelope["error"] is None
    assert data["command"] == "run" and data["target"] == sys.argv[3]
    assert type(data["exit_code"]) is int and data["exit_code"] == int(sys.argv[2])
    phases = [phase for phase in data["phases"]
              if phase["kind"] == "top_level" and phase["name"] == "bytecode_compile"]
    assert len(phases) == 1 and phases[0]["cache"] in ("hit", "miss")
except (AssertionError, KeyError, TypeError, ValueError) as error:
    print(f"cache probe unmeasured: {type(error).__name__}: {error}", file=sys.stderr)
    raise SystemExit(2)
print(f"cache probe: target={data['target']} exit={data['exit_code']} compile={phases[0]['cache']}")
raise SystemExit(0 if phases[0]["cache"] == "hit" else 1)
PY
    if [ "${verdict}" -ne 0 ]; then
        printf 'cache probe process exit=%s verdict=%s\n' "${run_status}" "${verdict}" >&2
        cat "${envelope}" "${diagnostics}" >&2
    fi
    rm -rf "${probe_cache}"
    return "${verdict}"
}

# Exercise the same process/envelope boundary before trusting real cache reads.
probe_harn="${tmp_dir}/probe-harn"
cat >"${probe_harn}" <<'PROBE_HARN'
#!/usr/bin/env python3
import json
import os
import sys

assert sys.argv[1:4] == ["time", "run", "--json"]
kind = os.environ["BURIN_TEST_CACHE_PROBE"]
if kind == "empty":
    raise SystemExit(0)
phase = {"name": "bytecode_compile", "kind": "top_level", "cache": "hit"}
if kind in ("miss", "module-hit"):
    phase["cache"] = "miss"
phases = [phase]
if kind == "module-hit":
    phases.append({"name": "module_load", "kind": "attribution", "cache": "hit"})
if kind == "missing":
    phases = []
if kind == "duplicate":
    phases.append(phase)
data = {"command": "run", "target": sys.argv[4], "exit_code": 0, "phases": phases}
if kind == "wrong-target":
    data["target"] += "/other"
print(json.dumps({"ok": kind != "refused", "data": data,
                  "error": {"message": "hit cache"} if kind == "refused" else None}))
raise SystemExit(1 if kind == "bad-exit" else 0)
PROBE_HARN
chmod +x "${probe_harn}"
(
    for control in hit:0 miss:1 module-hit:1 empty:2 refused:2 bad-exit:2 missing:2 duplicate:2 wrong-target:2; do
        export BURIN_TEST_CACHE_PROBE="${control%:*}"
        control_status=0
        run_is_cache_hit "${pipe_dir}/root.harn" "${probe_harn}" || control_status=$?
        [ "${control_status}" -eq "${control#*:}" ] \
            || fail "cache probe ${control%:*} expected ${control#*:}, got ${control_status}"
    done
) >"${tmp_dir}/probe-controls.log" 2>&1 \
    || { cat "${tmp_dir}/probe-controls.log" >&2; fail "cache probe boundary controls"; }
echo "ok: cache probe distinguishes entry hits, measured misses, and unmeasured runs"

# ---- 1. fetch owns the frozen package closure -----------------------------
fetch_fixture="${tmp_dir}/fetch-fixture"
mkdir -p "${fetch_fixture}/scripts/lib" "${fetch_fixture}/Sources/BurinCore/Resources/bin"
cp "${ROOT_DIR}/scripts/fetch-harn.sh" "${fetch_fixture}/scripts/fetch-harn.sh"
cp "${ROOT_DIR}/scripts/harn-bundle-layout.sh" "${fetch_fixture}/scripts/harn-bundle-layout.sh"
cp "${ROOT_DIR}"/scripts/lib/*.sh "${fetch_fixture}/scripts/lib/"
printf '[package]\nname = "fixture"\nversion = "0.1.0"\n\n[dependencies]\nexample = "1"\n' > "${fetch_fixture}/harn.toml"
cp "${fetch_fixture}/harn.toml" "${fetch_fixture}/Sources/BurinCore/Resources/harn-runtime.toml"
mkdir -p "${fetch_fixture}/Sources/BurinCore/Resources/pipelines"
printf 'import { answer } from "example"\n' > "${fetch_fixture}/Sources/BurinCore/Resources/pipelines/uses-example.harn"
printf 'version = 5\n' > "${fetch_fixture}/harn.lock"
cat > "${fetch_fixture}/Sources/BurinCore/Resources/bin/harn" <<'FAKE_INSTALL'
#!/bin/bash
set -euo pipefail
printf '%s|%s\n' "$PWD" "$*" >> "${BURIN_TEST_HARN_INSTALL_LOG}"
if [ "${BURIN_TEST_HARN_INSTALL_FAIL:-0}" = "1" ]; then
    exit 23
fi
generation="generation-fixture"
mkdir -p ".harn/package-generations/${generation}/packages/example/src"
printf 'schema_version = 1\ngeneration = "%s"\n' "${generation}" > .harn/package-current.toml
: > .harn/package-generation.lock
printf 'schema_version = 1\ngeneration = "%s"\nlock_digest = "sha256:fixture"\n' \
    "${generation}" > ".harn/package-generations/${generation}/generation.toml"
printf 'version = 5\n' > ".harn/package-generations/${generation}/harn.lock"
: > ".harn/package-generations/${generation}/lease.lock"
printf 'pub fn answer() -> int { return 42 }\n' \
    > ".harn/package-generations/${generation}/packages/example/src/lib.harn"
FAKE_INSTALL
chmod +x "${fetch_fixture}/Sources/BurinCore/Resources/bin/harn"
BURIN_TEST_HARN_INSTALL_LOG="${tmp_dir}/harn-install.log" BURIN_SKIP_HARN_PRECOMPILE=1 \
    "${fetch_fixture}/scripts/fetch-harn.sh" --packages-only >/dev/null
[ "$(wc -l < "${tmp_dir}/harn-install.log" | tr -d ' ')" = "3" ] \
    || fail "package setup must run the repository install, verify what it materialized, and validate runtime parity"
grep -Fqx "$(cd "${fetch_fixture}" && pwd)|install --frozen" "${tmp_dir}/harn-install.log" \
    || fail "package setup must run one frozen install from the repository root"
# `harn install` reports the count of packages it copied, not the tree it
# produced, so the install alone cannot tell a complete generation from one
# that lost a file during the unlocked copy out of the shared cache. Only
# `package doctor` re-hashes the materialized tree against the lock.
grep -Fqx "$(cd "${fetch_fixture}" && pwd)|package doctor" "${tmp_dir}/harn-install.log" \
    || fail "package setup must verify the materialized tree against harn.lock"
grep -Fq '|install --frozen --offline' "${tmp_dir}/harn-install.log" \
    || fail "package setup must validate the distributable manifest against the lock offline"
projected_state="${fetch_fixture}/Sources/BurinCore/Resources/harn-package-state"
[ -f "${projected_state}/project/harn.lock" ] \
    || fail "package setup must project the authoritative project lockfile"
[ -f "${projected_state}/state/package-current.toml" ] \
    || fail "package setup must project the active generation pointer"
[ -f "${projected_state}/state/package-generations/generation-fixture/packages/example/src/lib.harn" ] \
    || fail "package setup must project the active immutable package closure"
if BURIN_TEST_HARN_INSTALL_LOG="${tmp_dir}/harn-install-fail.log" BURIN_TEST_HARN_INSTALL_FAIL=1 BURIN_SKIP_HARN_PRECOMPILE=1 \
    "${fetch_fixture}/scripts/fetch-harn.sh" --packages-only >/dev/null 2>&1; then
    fail "package install failure must fail fetch-harn"
fi
echo "ok: fetch installs and projects the frozen Harn package closure and propagates failure"

# Exercise the actual fetch scheduler, with compiler leaves replaced by
# allocation receipts. The stamp reader remains a separate exact-identity
# boundary covered below; here its measured answer determines who gets CPUs.
awk '
  /^finalize_fetch_harn\(\)|^precompile_selected_roots\(\)/ { active = 1 }
  active { print }
  active && /^}/ { active = 0 }
' "${BURIN_TEST_FETCH_SCHEDULER_SOURCE:-${ROOT_DIR}/scripts/fetch-harn.sh}" > "${tmp_dir}/fetch-scheduler.sh"
for allocation in pipelines:2:scripts:2 scripts:2:pipelines:2 none:2:both:1 none:1:both:1 all:2:none:0; do
    warm="${allocation%%:*}"
    remainder="${allocation#*:}"
    budget="${remainder%%:*}"
    remainder="${remainder#*:}"
    expected_group="${remainder%%:*}"
    expected_share="${remainder##*:}"
    receipts="${tmp_dir}/fetch-allocation-${warm}-${budget}"
    # The dynamically sourced scheduler consumes the fixture variables and leaves.
    # shellcheck disable=SC2034,SC2329
    (
        # shellcheck source=/dev/null
        . "${tmp_dir}/fetch-scheduler.sh"
        # shellcheck source=scripts/lib/harn-precompile-roots.sh
        . "${ROOT_DIR}/scripts/lib/harn-precompile-roots.sh"
        REPO_ROOT="${fetch_fixture}"
        DEST=Sources/BurinCore/Resources/bin
        EXE_SUFFIX=""
        PIPELINES_DIR="${REPO_ROOT}/Sources/BurinCore/Resources/pipelines"
        SCRIPTS_HARN_LIB_DIR="${REPO_ROOT}/scripts/lib"
        SCRIPTS_HARN_TESTS_DIR="${REPO_ROOT}/scripts/tests"
        PIPELINES_PRECOMPILE_STAMP="${PIPELINES_DIR}/.precompile-stamp"
        SCRIPTS_LIB_PRECOMPILE_STAMP="${SCRIPTS_HARN_LIB_DIR}/.precompile-stamp"
        SCRIPTS_TESTS_PRECOMPILE_STAMP="${SCRIPTS_HARN_TESTS_DIR}/.precompile-stamp"
        SELECTED_PRECOMPILE_ROOTS=(pipelines scripts-lib scripts-tests)
        export BURIN_HARN_PRECOMPILE_CONCURRENCY="${budget}" BURIN_SKIP_HARN_PRECOMPILE=0
        cleanup_fetch_harn() { :; }
        install_harn_packages() { :; }
        harn_precompile_active_package_generation() { return 1; }
        # Source-identity tests own context membership; this probe reports
        # which compiler closure is current for the worker-allocation checks.
        harn_precompile_trees_current() {
            local count="$3" first
            shift 3
            [ "$1" = "${REPO_ROOT}/harn.toml" ] || return 70
            [ "$2" = "${REPO_ROOT}/harn.lock" ] || return 70
            shift "${count}"
            first="$1"
            if [ "${first}" = "${PIPELINES_DIR}" ]; then
                [ "${warm}" = pipelines ] || [ "${warm}" = all ]
            else
                [ "${first}" = "${SCRIPTS_HARN_LIB_DIR}" ] || return 70
                [ "${warm}" = scripts ] || [ "${warm}" = all ]
            fi
        }
        precompile_harn_trees() {
            local group=scripts
            while [ "$1" != -- ]; do shift; done
            shift
            [ "$1" != "${PIPELINES_DIR}" ] || group=pipelines
            if [ "${warm}" != "${group}" ] && [ "${warm}" != all ]; then
                printf '%s %s\n' "${group}" "$(harn_precompile_worker_budget)" >> "${receipts}"
            fi
        }
        finalize_fetch_harn
    ) >"${receipts}.log" 2>&1 || {
        cat "${receipts}.log" >&2
        fail "fetch allocation ${allocation}"
    }
    if [ "${expected_group}" = none ]; then
        [ ! -e "${receipts}" ] || fail "current groups must not allocate compiler workers"
    elif [ "${expected_group}" = both ]; then
        [ "$(wc -l < "${receipts}" | tr -d ' ')" -eq 2 ] \
            || fail "both cold closures must reach compilation"
        if ! grep -Fqx "pipelines ${expected_share}" "${receipts}" \
            || ! grep -Fqx "scripts ${expected_share}" "${receipts}"; then
            fail "two cold closures must share, never multiply, the worker budget"
        fi
    else
        [ "$(cat "${receipts}")" = "${expected_group} ${expected_share}" ] \
            || fail "a current closure must return its worker share to the remaining cold closure"
    fi
done
echo "ok: fetch allocates the full existing worker budget to remaining cold closures"

# ---- 2. source identity uses the shared framed artifact contract -----------
digest_tree="${tmp_dir}/digest-tree"
digest_stamp="${digest_tree}/.precompile-stamp"
digest_bin="${tmp_dir}/digest-harn"
real_shasum="$(command -v shasum)"
mkdir -p "${digest_tree}/nested"
printf 'pipeline one() { return 1 }\n' > "${digest_tree}/one.harn"
printf 'pipeline two() { return 2 }\n' > "${digest_tree}/two.harn"
printf 'pipeline three() { return 3 }\n' > "${digest_tree}/nested/three.harn"
printf 'pipeline four() { return 4 }\n' > "${digest_tree}/nested/four.harn"
cat > "${digest_bin}" <<'DIGEST_HARN'
#!/bin/bash
set -euo pipefail
case "${1:-}" in
    -V)
        echo "harn 9.9.7-digest"
        ;;
    precompile)
        if [ "${2:-}" = "--artifact-contract" ]; then
            echo "harn.precompile.artifacts/relocatable-v1"
            exit 0
        fi
        if [ "${2:-}" = "--help" ]; then
            exit 0
        fi
        out=""
        while [ "$#" -gt 0 ]; do
            if [ "$1" = "--out" ]; then
                out="$2"
                shift 2
                continue
            fi
            shift
        done
        mkdir -p "${out}"
        printf 'bytecode\n' > "${out}/one.harnbc"
        ;;
esac
DIGEST_HARN
chmod +x "${digest_bin}"
batched_digest="$(harn_precompile_source_digest "${digest_tree}")"
framed_digest="$(
    (
        cd "${digest_tree}"
        while IFS= read -r path; do
            relative="${path#./}"
            printf 'path %s\n%s\nbody %s\n' \
                "${#relative}" "${relative}" "$(wc -c < "${relative}" | tr -d '[:space:]')"
            cat "${relative}"
            printf '\n'
        done < <(find . -type f -name '*.harn' -print | LC_ALL=C sort)
    ) | "${real_shasum}" -a 256 | awk '{print $1}'
)"
[ "${batched_digest}" = "${framed_digest}" ] \
    || fail "source identity must use the shared path/body framing contract"
BURIN_HARN_PRECOMPILE_CACHE=0 \
    precompile_harn_tree "${digest_bin}" "${digest_tree}" "${digest_stamp}" >/dev/null
[ "$(awk '{print $(NF-1)}' "${digest_stamp}")" = "${framed_digest}" ] \
    || fail "the composite stamp must record the exact framed source identity"
echo "ok: source identity uses the shared framed artifact contract"

# Frozen installs publish a fresh opaque generation name even when harn.lock
# and every compiler-visible package source are byte-for-byte identical. The
# generation also carries operational files such as lease.lock and package
# `.harn/store.json` state whose absolute paths necessarily mention that fresh
# name. Those publication details are not compiler inputs: treating them as
# such makes an unchanged second fetch invalidate every precompile stamp.
package_state="${tmp_dir}/package-state"
mkdir -p "${package_state}/package-generations"
: > "${package_state}/package-generation.lock"
for generation in generation-first generation-second; do
    generation_root="${package_state}/package-generations/${generation}"
    mkdir -p "${generation_root}/packages/example/src/.harn"
    printf 'version = 5\n' > "${generation_root}/harn.lock"
    printf 'pub fn answer() -> int { return 42 }\n' \
        > "${generation_root}/packages/example/src/lib.harn"
    printf 'schema_version = 1\ngeneration = "%s"\n' "${generation}" \
        > "${generation_root}/generation.toml"
    : > "${generation_root}/lease.lock"
    printf '{"module_path":"%s/packages/example/src/lib.harn"}\n' \
        "${generation_root}" \
        > "${generation_root}/packages/example/src/.harn/store.json"
done
printf 'schema_version = 1\ngeneration = "generation-first"\n' \
    > "${package_state}/package-current.toml"
first_package_digest="$(harn_precompile_package_state_digest "${package_state}")"
printf 'schema_version = 1\ngeneration = "generation-second"\n' \
    > "${package_state}/package-current.toml"
second_package_digest="$(harn_precompile_package_state_digest "${package_state}")"
[ "${first_package_digest}" = "${second_package_digest}" ] \
    || fail "fresh generation identity and mutable package state must not invalidate unchanged compiler inputs"
printf 'pub fn answer() -> int { return 43 }\n' \
    > "${package_state}/package-generations/generation-second/packages/example/src/lib.harn"
changed_package_digest="$(harn_precompile_package_state_digest "${package_state}")"
[ "${second_package_digest}" != "${changed_package_digest}" ] \
    || fail "a materialized package source edit must invalidate compiler context"
echo "ok: package context identity ignores publication churn but covers compiler-visible source"

# Path rename, content edit with preserved mtime, empty root, and unusual
# filenames must keep the framed identity. Hashing is one checksum process.
identity_root="${tmp_dir}/identity-corpus"
mkdir -p "${identity_root}/nested"
printf 'pipeline alpha() { return 1 }\n' > "${identity_root}/alpha.harn"
printf 'pipeline beta() { return 2 }\n' > "${identity_root}/nested/beta.harn"
printf 'pipeline weird() { return 3 }\n' > "${identity_root}/weird \$quote.harn"
printf 'pipeline space() { return 4 }\n' > "${identity_root}/file with spaces.harn"
identity_before="$(harn_precompile_source_digest "${identity_root}")"
cp -a "${identity_root}/alpha.harn" "${tmp_dir}/alpha-mtime-copy.harn"
printf 'pipeline alpha() { return 9 }\n' > "${identity_root}/alpha.harn"
touch -r "${tmp_dir}/alpha-mtime-copy.harn" "${identity_root}/alpha.harn"
identity_content_changed="$(harn_precompile_source_digest "${identity_root}")"
[ "${identity_before}" != "${identity_content_changed}" ] \
    || fail "content change with preserved mtime must change source identity"
mv "${identity_root}/nested/beta.harn" "${identity_root}/nested/beta-renamed.harn"
identity_renamed="$(harn_precompile_source_digest "${identity_root}")"
[ "${identity_content_changed}" != "${identity_renamed}" ] \
    || fail "path rename must change source identity"
empty_root="${tmp_dir}/identity-empty"
mkdir -p "${empty_root}"
empty_digest="$(harn_precompile_source_digest "${empty_root}")"
empty_again="$(harn_precompile_source_digest "${empty_root}")"
[ "${empty_digest}" = "${empty_again}" ] \
    || fail "empty-root identity must be stable"
[ "${#empty_digest}" -eq 64 ] \
    || fail "empty-root identity must be a sha256 hex digest"
hash_shim="${tmp_dir}/hash-shim"
hash_log="${tmp_dir}/hash-invocations.log"
mkdir -p "${hash_shim}"
: > "${hash_log}"
real_sha256sum="$(command -v sha256sum || true)"
cat > "${hash_shim}/shasum" <<EOF
#!/bin/bash
printf 'shasum\\n' >> "${hash_log}"
exec "${real_shasum}" "\$@"
EOF
chmod +x "${hash_shim}/shasum"
if [ -n "${real_sha256sum}" ]; then
    cat > "${hash_shim}/sha256sum" <<EOF
#!/bin/bash
printf 'sha256sum\\n' >> "${hash_log}"
exec "${real_sha256sum}" "\$@"
EOF
    chmod +x "${hash_shim}/sha256sum"
fi
PATH="${hash_shim}:${PATH}" harn_precompile_source_digest "${identity_root}" >/dev/null
hash_calls="$(wc -l < "${hash_log}" | tr -d '[:space:]')"
[ "${hash_calls}" -le 1 ] \
    || fail "source identity must not spawn a checksum process per file, got ${hash_calls}"
echo "ok: source identity corpus and batched checksum process count"

# The frozen package files do not completely describe code generation: this
# optimization switch changes the compiler contract and therefore belongs in
# the exact context key as well.
context_manifest="${tmp_dir}/context-harn.toml"
context_lock="${tmp_dir}/context-harn.lock"
printf '[package]\nname = "context-fixture"\n' > "${context_manifest}"
printf 'version = 5\n' > "${context_lock}"
context_optimized="$(
    HARN_DISABLE_OPTIMIZATIONS=0 \
        harn_precompile_context_digest "${context_manifest}" "${context_lock}"
)"
context_unoptimized="$(
    HARN_DISABLE_OPTIMIZATIONS=1 \
        harn_precompile_context_digest "${context_manifest}" "${context_lock}"
)"
[ "${context_optimized}" != "${context_unoptimized}" ] \
    || fail "optimization mode must participate in the precompile context identity"
context_tree_a="${tmp_dir}/context-tree-a"
context_tree_b="${tmp_dir}/context-tree-b"
mkdir -p "${context_tree_a}" "${context_tree_b}"
printf 'pipeline main() { return 1 }\n' > "${context_tree_a}/main.harn"
cp "${context_tree_a}/main.harn" "${context_tree_b}/main.harn"
context_tree_digest_a="$(
    harn_precompile_context_digest "${context_manifest}" "${context_tree_a}"
)"
context_tree_digest_b="$(
    harn_precompile_context_digest "${context_manifest}" "${context_tree_b}"
)"
[ "${context_tree_digest_a}" = "${context_tree_digest_b}" ] \
    || fail "identical source trees must keep context identity across worktree paths"
printf 'pipeline main() { return 2 }\n' > "${context_tree_b}/main.harn"
[ "${context_tree_digest_a}" != "$(
    harn_precompile_context_digest "${context_manifest}" "${context_tree_b}"
)" ] || fail "a source-tree dependency change must invalidate precompile context"
echo "ok: precompile context identity covers optimization mode and relocatable source trees"

# ---- 3. exact runtime/context/source artifacts share across worktrees ------
shared_bin="${tmp_dir}/shared-harn"
shared_calls="${tmp_dir}/shared-calls.log"
shared_lease_log="${tmp_dir}/shared-lease.log"
export BURIN_TEST_LEASE_ROOT="${tmp_dir}/shared-leases"
cat > "${shared_bin}" <<'SHARED_HARN'
#!/bin/bash
set -euo pipefail
case "${1:-}" in
    -V)
        echo "harn 0.10.110"
        exit 0
        ;;
    precompile)
        if [ "${2:-}" = "--artifact-contract" ]; then
            if [ -n "${BURIN_TEST_CONTRACT_CALLS:-}" ]; then
                printf 'queried\n' >> "${BURIN_TEST_CONTRACT_CALLS}"
            fi
            echo "harn.precompile.artifacts/relocatable-v1"
            exit 0
        fi
        if [ "${2:-}" = "--help" ]; then
            exit 0
        fi
        out=""
        source_dir=""
        while [ "$#" -gt 0 ]; do
            case "$1" in
                --out)
                    out="$2"
                    shift 2
                    ;;
                --jobs)
                    printf '%s\n' "$2" >> "${BURIN_TEST_SHARED_CALLS}.jobs"
                    shift 2
                    ;;
                -q|--keep-going)
                    shift
                    ;;
                *)
                    source_dir="$1"
                    shift
                    ;;
            esac
        done
        printf 'called\n' >> "${BURIN_TEST_SHARED_CALLS}"
        if [ -n "${BURIN_TEST_PRECOMPILE_ENTERED:-}" ]; then
            : > "${BURIN_TEST_PRECOMPILE_ENTERED}"
            attempts=0
            if [ -n "${BURIN_TEST_PRECOMPILE_READ_RELEASE:-}" ]; then
                while [ ! -f "${BURIN_TEST_PRECOMPILE_READ_RELEASE}" ]; do
                    attempts=$((attempts + 1))
                    [ "${attempts}" -lt 1000 ] || exit 76
                    sleep 0.01
                done
            fi
            if [ -n "${BURIN_TEST_CAPTURE_SOURCE:-}" ]; then
                captured_source="$(cat "${source_dir}/root.harn")"
                [ -z "${BURIN_TEST_PRECOMPILE_READ_DONE:-}" ] \
                    || : > "${BURIN_TEST_PRECOMPILE_READ_DONE}"
            fi
            while [ ! -f "${BURIN_TEST_PRECOMPILE_RELEASE}" ]; do
                attempts=$((attempts + 1))
                [ "${attempts}" -lt 1000 ] || exit 76
                sleep 0.01
            done
        fi
        if [ -n "${BURIN_TEST_REQUIRE_FROZEN_WORKSPACE:-}" ]; then
            workspace_physical="$(pwd -P)"
            source_physical="$(cd "${source_dir}" && pwd -P)"
            [ "${source_physical#"${workspace_physical}"/}" != "${source_physical}" ] || exit 77
            [ -f "${PWD}/harn.toml" ] || exit 77
            [ -f "${PWD}/harn.lock" ] || exit 77
            [ -f "${PWD}/.harn/package-current.toml" ] || exit 77
            generation="$(sed -n 's/^generation = "\([^"]*\)"$/\1/p' \
                "${PWD}/.harn/package-current.toml")"
            [ -f "${PWD}/.harn/package-generations/${generation}/packages/example/src/lib.harn" ] \
                || exit 77
        fi
        sleep 0.2
        mkdir -p "${out}"
        if [ -n "${BURIN_TEST_CAPTURE_SOURCE:-}" ]; then
            printf '%s\n' "${captured_source}" > "${out}/root.harnbc"
        else
            printf 'bytecode\n' > "${out}/root.harnbc"
        fi
        printf 'module\n' > "${out}/root.harnmod"
        printf 'interface\n' > "${out}/root.harnifc"
        exit 0
        ;;
    host)
        [ "${2:-}" = "lease" ] || exit 64
        operation="${3:-}"
        shift 3
        domain=""
        lease_id=""
        while [ "$#" -gt 0 ]; do
            case "$1" in
                --domain)
                    domain="$2"
                    shift 2
                    ;;
                --lease-id)
                    lease_id="$2"
                    shift 2
                    ;;
                --resource-class|--owner|--priority-class|--owner-pid|--wait-ms|--reason)
                    shift 2
                    ;;
                --no-expiry|--json)
                    shift
                    ;;
                *)
                    exit 64
                    ;;
            esac
        done
        [ -n "${domain}" ] || exit 64
        mkdir -p "${BURIN_TEST_LEASE_ROOT}"
        lease_dir="${BURIN_TEST_LEASE_ROOT}/${domain}"
        case "${operation}" in
            acquire)
                attempts=0
                until mkdir "${lease_dir}" 2>/dev/null; do
                    attempts=$((attempts + 1))
                    [ "${attempts}" -lt 1000 ] || exit 75
                    sleep 0.01
                done
                printf 'acquire|%s\n' "${domain}" >> "${BURIN_TEST_LEASE_LOG}"
                printf '{"data":{"handle":{"lease_id":"fixture-%s"}}}\n' "${domain}"
                ;;
            release)
                [ "${lease_id}" = "fixture-${domain}" ] || exit 64
                rmdir "${lease_dir}"
                printf 'release|%s\n' "${domain}" >> "${BURIN_TEST_LEASE_LOG}"
                printf '{"data":{"released":true}}\n'
                ;;
            *)
                exit 64
                ;;
        esac
        exit 0
        ;;
esac
exit 0
SHARED_HARN
chmod +x "${shared_bin}"
harn_bytecode_contract_is_relocatable "harn.precompile.artifacts/canonical-v0" \
    && fail "a legacy or unknown artifact contract must remain worktree-local"
harn_bytecode_contract_is_relocatable "harn.precompile.artifacts/relocatable-v1" \
    || fail "the exact relocatable artifact contract must permit cross-worktree reuse"
for root_id in a b; do
    shared_root="${tmp_dir}/shared-${root_id}"
    mkdir -p "${shared_root}"
    printf 'pipeline main() { return 41 }\n' > "${shared_root}/root.harn"
done
BURIN_TEST_SHARED_CALLS="${shared_calls}" \
    BURIN_TEST_LEASE_LOG="${shared_lease_log}" \
    precompile_harn_tree "${shared_bin}" "${tmp_dir}/shared-a" \
        "${tmp_dir}/shared-a/.precompile-stamp" "${context_manifest}" "${context_lock}" >/dev/null
BURIN_TEST_SHARED_CALLS="${shared_calls}" \
    BURIN_TEST_LEASE_LOG="${shared_lease_log}" \
    precompile_harn_tree "${shared_bin}" "${tmp_dir}/shared-b" \
        "${tmp_dir}/shared-b/.precompile-stamp" "${context_manifest}" "${context_lock}" >/dev/null
[ "$(wc -l < "${shared_calls}" | tr -d '[:space:]')" = "1" ] \
    || fail "an exact runtime/context/source artifact should compile once across worktrees"
[ -f "${tmp_dir}/shared-b/root.harnbc" ] \
    || fail "the second worktree must receive the shared adjacent artifact"
[ -f "${tmp_dir}/shared-b/root.harnifc" ] \
    || fail "the shared cache must retain the compiler's interface sidecar"
# The compile fans its files out: every invocation names a positive job count.
if ! grep -Eqx '[1-9][0-9]*' "${shared_calls}.jobs" \
    || grep -Evqx '[1-9][0-9]*' "${shared_calls}.jobs"; then
    fail "precompile must pass a positive --jobs count to harn"
fi

# The exact runtime bytes are part of the cache key even when the public
# version banner is unchanged. A locally rebuilt Harn must never reuse a
# release binary's codegen output by version-name coincidence.
shared_bin_rebuilt="${tmp_dir}/shared-harn-rebuilt"
cp "${shared_bin}" "${shared_bin_rebuilt}"
printf '\n# distinct exact runtime bytes\n' >> "${shared_bin_rebuilt}"
chmod +x "${shared_bin_rebuilt}"
shared_root="${tmp_dir}/shared-rebuilt"
mkdir -p "${shared_root}"
printf 'pipeline main() { return 41 }\n' > "${shared_root}/root.harn"
BURIN_TEST_SHARED_CALLS="${shared_calls}" \
    BURIN_TEST_LEASE_LOG="${shared_lease_log}" \
    precompile_harn_tree "${shared_bin_rebuilt}" "${shared_root}" \
        "${shared_root}/.precompile-stamp" "${context_manifest}" "${context_lock}" >/dev/null
[ "$(wc -l < "${shared_calls}" | tr -d '[:space:]')" = "2" ] \
    || fail "same-version runtime byte changes must force a distinct precompile"

shared_context_root="${tmp_dir}/shared-context"
mkdir -p "${shared_context_root}"
printf 'pipeline main() { return 41 }\n' > "${shared_context_root}/root.harn"
shared_context_changed="${tmp_dir}/context-harn-changed.lock"
printf 'version = 6\n' > "${shared_context_changed}"
BURIN_TEST_LEASE_LOG="${shared_lease_log}" \
    BURIN_TEST_SHARED_CALLS="${shared_calls}" \
    precompile_harn_tree "${shared_bin}" "${shared_context_root}" \
        "${shared_context_root}/.precompile-stamp" \
        "${context_manifest}" "${shared_context_changed}" >/dev/null
[ "$(wc -l < "${shared_calls}" | tr -d '[:space:]')" = "3" ] \
    || fail "a frozen package-context change must force a distinct precompile"

# Three simultaneous worktrees with a new source identity publish through one
# cache owner; waiters restore the completed immutable entry.
shared_parallel_args=()
shared_contract_calls="${tmp_dir}/shared-contract-calls.log"
for root_id in one two three; do
    shared_root="${tmp_dir}/shared-parallel-${root_id}"
    mkdir -p "${shared_root}"
    printf 'pipeline main() { return 99 }\n' > "${shared_root}/root.harn"
    shared_parallel_args+=("${shared_root}" "${shared_root}/.precompile-stamp")
done
BURIN_TEST_SHARED_CALLS="${shared_calls}" \
    BURIN_TEST_CONTRACT_CALLS="${shared_contract_calls}" \
    BURIN_TEST_LEASE_LOG="${shared_lease_log}" \
    precompile_harn_trees "${shared_bin}" \
        --context "${context_manifest}" --context "${context_lock}" -- \
        "${shared_parallel_args[@]}" >/dev/null
[ "$(wc -l < "${shared_calls}" | tr -d '[:space:]')" = "4" ] \
    || fail "concurrent exact cache misses must elect one compiler"
[ "$(wc -l < "${shared_contract_calls}" | tr -d '[:space:]')" = "1" ] \
    || fail "concurrent cache contenders must negotiate the exact artifact contract once per runtime"
shared_lease_acquires="$(grep -c '^acquire|' "${shared_lease_log}")"
shared_lease_releases="$(grep -c '^release|' "${shared_lease_log}")"
[ "${shared_lease_acquires}" -ge 4 ] \
    || fail "each exact cache miss must enter through Harn's typed host lease owner"
[ "${shared_lease_releases}" = "${shared_lease_acquires}" ] \
    || fail "every acquired host lease must be released"
for root_id in one two three; do
    [ -f "${tmp_dir}/shared-parallel-${root_id}/root.harnbc" ] \
        || fail "all concurrent waiters must restore the immutable artifact"
done
echo "ok: exact runtime/context/source artifacts compile once and restore across worktrees"

# Publishing is transactional even though the cache is best-effort. A failed
# artifact copy must leave a previously valid entry intact and must not bless a
# partial replacement with a matching receipt.
publish_runtime="$(printf '1%.0s' {1..64})"
publish_context="$(printf '2%.0s' {1..64})"
publish_source="$(printf '3%.0s' {1..64})"
publish_entry="$(harn_precompile_cache_entry \
    "${publish_runtime}" "${publish_context}" "${publish_source}")"
mkdir -p "${publish_entry}/artifacts"
printf 'old-artifact\n' > "${publish_entry}/artifacts/root.harnbc"
printf 'old-stamp\n' > "${publish_entry}/receipt"
if harn_precompile_cache_publish \
    "${publish_entry}" "${tmp_dir}/missing-staging" "new-stamp" 2>/dev/null; then
    fail "a missing staging tree must fail shared-cache publication"
fi
[ "$(cat "${publish_entry}/receipt")" = "old-stamp" ] \
    || fail "failed publication must preserve the previous cache receipt"
[ "$(cat "${publish_entry}/artifacts/root.harnbc")" = "old-artifact" ] \
    || fail "failed publication must preserve the previous cache artifact"
echo "ok: failed cache publication preserves the last complete entry"

# A sibling source-key owner can prune while this key publishes. The publish
# scratch directory lives under a shared context parent that pruning must never
# remove. Interpose the exact prune between publication's parent creation and
# mktemp: the former cleanup deterministically removed that parent and failed
# with ENOENT here.
prune_race_source="${tmp_dir}/prune-race-source"
prune_race_entry="$(harn_precompile_cache_entry \
    "${publish_runtime}" "${publish_context}" "$(printf '6%.0s' {1..64})")"
mkdir -p "${prune_race_source}"
printf 'prune-race-artifact\n' > "${prune_race_source}/root.harnbc"
# shellcheck disable=SC2329 # harn_precompile_cache_publish invokes this interposed command.
mktemp() {
    case "$*" in
        *'/.publish.'*) harn_precompile_cache_prune "${publish_entry}" ;;
    esac
    command mktemp "$@"
}
harn_precompile_cache_publish \
    "${prune_race_entry}" "${prune_race_source}" "prune-race-stamp" \
    || fail "concurrent sibling pruning must not remove publication staging"
unset -f mktemp
[ "$(sed -n '3p' "${prune_race_entry}/receipt")" = "stamp=prune-race-stamp" ] \
    || fail "publish-vs-prune race must retain the completed receipt"
[ "$(cat "${prune_race_entry}/artifacts/root.harnbc")" = "prune-race-artifact" ] \
    || fail "publish-vs-prune race must retain the completed artifact"
echo "ok: sibling pruning cannot remove atomic publication staging"

tamper_entry="$(harn_precompile_cache_entry \
    "${publish_runtime}" "${publish_context}" "$(printf '5%.0s' {1..64})")"
tamper_source="${tmp_dir}/tamper-source"
tamper_restore="${tmp_dir}/tamper-restore"
mkdir -p "${tamper_source}" "${tamper_restore}"
printf 'verified-artifact\n' > "${tamper_source}/root.harnbc"
harn_precompile_cache_publish "${tamper_entry}" "${tamper_source}" "tamper-stamp"
printf 'corruption\n' >> "${tamper_entry}/artifacts/root.harnbc"
if harn_precompile_cache_restore \
    "${tamper_entry}" "${tamper_restore}" "tamper-stamp"; then
    fail "payload corruption unexpectedly satisfied its published digest/count receipt"
fi
[ ! -e "${tamper_restore}/root.harnbc" ] \
    || fail "corrupt payload bytes must not reach restore staging"

# A matching receipt is not authority to copy arbitrary cache contents into a
# checkout. Reject source-shaped files and symlinks before restore reaches its
# private staging directory, and reject publication outside the exact owned v2
# digest domain before any remove/replace operation.
corrupt_entry="$(harn_precompile_cache_entry \
    "${publish_runtime}" "${publish_context}" "$(printf '4%.0s' {1..64})")"
corrupt_staging="${tmp_dir}/corrupt-restore-staging"
mkdir -p "${corrupt_entry}/artifacts" "${corrupt_staging}"
printf 'source-shaped cache payload\n' > "${corrupt_entry}/artifacts/root.harn"
printf 'corrupt-stamp\n' > "${corrupt_entry}/receipt"
if harn_precompile_cache_restore \
    "${corrupt_entry}" "${corrupt_staging}" "corrupt-stamp"; then
    fail "cache restore must reject non-artifact files"
fi
[ ! -e "${corrupt_staging}/root.harn" ] \
    || fail "rejected cache content must not reach restore staging"
outside_publish="${tmp_dir}/outside-cache-entry"
mkdir -p "${outside_publish}/artifacts"
printf 'preserve\n' > "${outside_publish}/artifacts/root.harnbc"
printf 'preserve-stamp\n' > "${outside_publish}/receipt"
if harn_precompile_cache_publish \
    "${outside_publish}" "${publish_entry}/artifacts" "outside-stamp"; then
    fail "cache publication must reject paths outside its canonical digest domain"
fi
[ "$(cat "${outside_publish}/receipt")" = "preserve-stamp" ] \
    || fail "out-of-domain cache publication must not remove or replace its target"
echo "ok: cache restore/publication reject corrupt shapes and out-of-domain paths"

# The immutable key is a claim about the bytes the compiler observed. A source
# edit racing compilation must discard the private output instead of stamping,
# installing, or publishing it under the digest captured before the edit.
race_root="${tmp_dir}/shared-race"
race_entered="${tmp_dir}/race-entered"
race_release="${tmp_dir}/race-release"
mkdir -p "${race_root}"
printf 'pipeline main() { return 1 }\n' > "${race_root}/root.harn"
race_source_digest="$(harn_precompile_source_digest "${race_root}")"
race_runtime_digest="$(shasum -a 256 "${shared_bin}" | awk '{print $1}')"
race_context_digest="$(
    harn_precompile_context_digest "${context_manifest}" "${context_lock}"
)"
race_cache_entry="${BURIN_HARN_PRECOMPILE_CACHE_DIR}/v2/${race_runtime_digest}/${race_context_digest}/${race_source_digest}"
BURIN_TEST_SHARED_CALLS="${shared_calls}" \
    BURIN_TEST_LEASE_LOG="${shared_lease_log}" \
    BURIN_TEST_PRECOMPILE_ENTERED="${race_entered}" \
    BURIN_TEST_PRECOMPILE_RELEASE="${race_release}" \
    precompile_harn_tree "${shared_bin}" "${race_root}" \
        "${race_root}/.precompile-stamp" "${context_manifest}" "${context_lock}" \
        >/dev/null &
race_pid=$!
race_attempts=0
while [ ! -f "${race_entered}" ]; do
    race_attempts=$((race_attempts + 1))
    [ "${race_attempts}" -lt 1000 ] || fail "race compiler did not reach the controlled window"
    sleep 0.01
done
printf 'pipeline main() { return 2 }\n' > "${race_root}/root.harn"
: > "${race_release}"
wait "${race_pid}"
[ ! -f "${race_root}/root.harnbc" ] \
    || fail "a source change during compile must not install stale adjacent artifacts"
[ ! -f "${race_root}/.precompile-stamp" ] \
    || fail "a source change during compile must not bless the old composite identity"
[ ! -e "${race_cache_entry}/receipt" ] \
    || fail "a source change during compile must not publish under the pre-edit cache key"
echo "ok: changed compile inputs discard staged artifacts before install or publication"

# Endpoint revalidation alone cannot distinguish A->B->A: a live-tree compiler
# can observe B and still see A at both digest endpoints. The batch owner must
# instead compile a frozen workspace that preserves root-relative manifests,
# sources, and the exact active package generation shared by its workers.
aba_workspace="${tmp_dir}/aba-workspace"
aba_root="${aba_workspace}/pipelines"
aba_stamp="${aba_root}/.precompile-stamp"
aba_entered="${tmp_dir}/aba-entered"
aba_read_release="${tmp_dir}/aba-read-release"
aba_read_done="${tmp_dir}/aba-read-done"
aba_finish_release="${tmp_dir}/aba-finish-release"
aba_generation="generation-aba"
mkdir -p \
    "${aba_root}" \
    "${aba_workspace}/.harn/package-generations/${aba_generation}/packages/example/src"
printf '[package]\nname = "aba"\nversion = "0.1.0"\n' > "${aba_workspace}/harn.toml"
printf 'version = 5\n' > "${aba_workspace}/harn.lock"
printf 'schema_version = 1\ngeneration = "%s"\n' "${aba_generation}" \
    > "${aba_workspace}/.harn/package-current.toml"
: > "${aba_workspace}/.harn/package-generation.lock"
printf 'schema_version = 1\ngeneration = "%s"\n' "${aba_generation}" \
    > "${aba_workspace}/.harn/package-generations/${aba_generation}/generation.toml"
cp "${aba_workspace}/harn.lock" \
    "${aba_workspace}/.harn/package-generations/${aba_generation}/harn.lock"
: > "${aba_workspace}/.harn/package-generations/${aba_generation}/lease.lock"
printf 'pub fn answer() -> int { return 42 }\n' \
    > "${aba_workspace}/.harn/package-generations/${aba_generation}/packages/example/src/lib.harn"
printf 'pipeline main() { return "A" }\n' > "${aba_root}/root.harn"
BURIN_TEST_SHARED_CALLS="${shared_calls}" \
    BURIN_TEST_LEASE_LOG="${shared_lease_log}" \
    BURIN_TEST_PRECOMPILE_ENTERED="${aba_entered}" \
    BURIN_TEST_PRECOMPILE_READ_RELEASE="${aba_read_release}" \
    BURIN_TEST_PRECOMPILE_READ_DONE="${aba_read_done}" \
    BURIN_TEST_PRECOMPILE_RELEASE="${aba_finish_release}" \
    BURIN_TEST_CAPTURE_SOURCE=1 \
    BURIN_TEST_REQUIRE_FROZEN_WORKSPACE=1 \
    precompile_harn_trees "${shared_bin}" \
        --workspace-root "${aba_workspace}" \
        --context "${aba_workspace}/harn.toml" \
        --context "${aba_workspace}/harn.lock" \
        --context "${aba_root}" -- \
        "${aba_root}" "${aba_stamp}" >/dev/null &
aba_pid=$!
race_attempts=0
while [ ! -f "${aba_entered}" ]; do
    race_attempts=$((race_attempts + 1))
    [ "${race_attempts}" -lt 1000 ] || fail "A->B->A compiler did not reach read barrier"
    sleep 0.01
done
printf 'pipeline main() { return "B" }\n' > "${aba_root}/root.harn"
: > "${aba_read_release}"
race_attempts=0
while [ ! -f "${aba_read_done}" ]; do
    race_attempts=$((race_attempts + 1))
    [ "${race_attempts}" -lt 1000 ] || fail "A->B->A compiler did not capture its source"
    sleep 0.01
done
printf 'pipeline main() { return "A" }\n' > "${aba_root}/root.harn"
: > "${aba_finish_release}"
wait "${aba_pid}"
[ "$(cat "${aba_root}/root.harnbc")" = 'pipeline main() { return "A" }' ] \
    || fail "A->B->A must compile A from the frozen workspace, never transient B"
[ -f "${aba_stamp}" ] \
    || fail "A->B->A may commit only the matching frozen A identity"
echo "ok: shared frozen workspace defeats endpoint-identical A->B->A mutation"

# Cache hits obey the same transaction as compiler output. Force a pause after
# the private restore and pre-install check, mutate the live source, then prove
# the post-install check refuses to stamp the now-mismatched tree.
restore_root="${tmp_dir}/restore-race"
restore_stamp="${restore_root}/.precompile-stamp"
restore_entered="${tmp_dir}/restore-install-entered"
restore_release="${tmp_dir}/restore-install-release"
mkdir -p "${restore_root}"
printf 'pipeline main() { return 77 }\n' > "${restore_root}/root.harn"
BURIN_TEST_SHARED_CALLS="${shared_calls}" \
    BURIN_TEST_LEASE_LOG="${shared_lease_log}" \
    precompile_harn_tree "${shared_bin}" "${restore_root}" "${restore_stamp}" \
        "${context_manifest}" "${context_lock}" >/dev/null
rm -f "${restore_root}/root.harnbc" "${restore_root}/root.harnmod" "${restore_stamp}"
eval "$(declare -f harn_bytecode_copy_tree | sed '1s/harn_bytecode_copy_tree/harn_bytecode_copy_tree_unhooked/')"
# Reached indirectly by precompile_harn_tree in the controlled background job.
# shellcheck disable=SC2329
harn_bytecode_copy_tree() {
    if [ "${2:-}" = "${BURIN_TEST_RESTORE_LIVE_ROOT:-}" ]; then
        : > "${BURIN_TEST_RESTORE_ENTERED}"
        local attempts=0
        while [ ! -f "${BURIN_TEST_RESTORE_RELEASE}" ]; do
            attempts=$((attempts + 1))
            [ "${attempts}" -lt 1000 ] || return 76
            sleep 0.01
        done
    fi
    harn_bytecode_copy_tree_unhooked "$@"
}
BURIN_TEST_SHARED_CALLS="${shared_calls}" \
    BURIN_TEST_LEASE_LOG="${shared_lease_log}" \
    BURIN_TEST_RESTORE_LIVE_ROOT="${restore_root}" \
    BURIN_TEST_RESTORE_ENTERED="${restore_entered}" \
    BURIN_TEST_RESTORE_RELEASE="${restore_release}" \
    precompile_harn_tree "${shared_bin}" "${restore_root}" "${restore_stamp}" \
        "${context_manifest}" "${context_lock}" >/dev/null &
restore_pid=$!
race_attempts=0
while [ ! -f "${restore_entered}" ]; do
    race_attempts=$((race_attempts + 1))
    [ "${race_attempts}" -lt 1000 ] || fail "cache restore did not reach install barrier"
    sleep 0.01
done
printf 'pipeline main() { return 78 }\n' > "${restore_root}/root.harn"
: > "${restore_release}"
wait "${restore_pid}"
unset -f harn_bytecode_copy_tree
eval "$(declare -f harn_bytecode_copy_tree_unhooked | sed '1s/harn_bytecode_copy_tree_unhooked/harn_bytecode_copy_tree/')"
unset -f harn_bytecode_copy_tree_unhooked
[ ! -f "${restore_stamp}" ] \
    || fail "a live mutation during staged cache install must prevent the local stamp"
[ "$(cat "${restore_root}/root.harn")" = 'pipeline main() { return 78 }' ] \
    || fail "staged cache restore must never overwrite live source bytes"
echo "ok: staged cache restore revalidates live identity after adjacent installation"

# A symlink spelling and its physical cache directory are one publication
# domain. Two simultaneous misses through those aliases must singleflight.
alias_cache="${tmp_dir}/alias-cache"
alias_cache_link="${tmp_dir}/alias-cache-link"
alias_calls_before="$(wc -l < "${shared_calls}" | tr -d '[:space:]')"
mkdir -p "${alias_cache}"
ln -s "${alias_cache}" "${alias_cache_link}"
for root_id in physical lexical; do
    alias_root="${tmp_dir}/alias-${root_id}"
    mkdir -p "${alias_root}"
    printf 'pipeline main() { return 1234 }\n' > "${alias_root}/root.harn"
done
(
    BURIN_HARN_PRECOMPILE_CACHE_DIR="${alias_cache}" \
        BURIN_TEST_SHARED_CALLS="${shared_calls}" BURIN_TEST_LEASE_LOG="${shared_lease_log}" \
        precompile_harn_tree "${shared_bin}" "${tmp_dir}/alias-physical" \
            "${tmp_dir}/alias-physical/.precompile-stamp" \
            "${context_manifest}" "${context_lock}" >/dev/null
) &
alias_physical_pid=$!
(
    BURIN_HARN_PRECOMPILE_CACHE_DIR="${alias_cache_link}" \
        BURIN_TEST_SHARED_CALLS="${shared_calls}" BURIN_TEST_LEASE_LOG="${shared_lease_log}" \
        precompile_harn_tree "${shared_bin}" "${tmp_dir}/alias-lexical" \
            "${tmp_dir}/alias-lexical/.precompile-stamp" \
            "${context_manifest}" "${context_lock}" >/dev/null
) &
alias_lexical_pid=$!
wait "${alias_physical_pid}"
wait "${alias_lexical_pid}"
alias_calls_after="$(wc -l < "${shared_calls}" | tr -d '[:space:]')"
[ $((alias_calls_after - alias_calls_before)) -eq 1 ] \
    || fail "lexical aliases to one cache root must elect exactly one compiler"
[ -f "${tmp_dir}/alias-physical/root.harnbc" ] \
    && [ -f "${tmp_dir}/alias-lexical/root.harnbc" ] \
    || fail "both cache-root aliases must receive the singleflight artifact"
echo "ok: canonical cache root gives lexical aliases one lease domain"

# Reproducible immutable entries are a bounded speed cache, not an append-only
# archive. Retention observes both count and bytes while preserving the entry
# just used, and ignores lookalike paths that do not satisfy the v2 key shape.
prune_root="${tmp_dir}/prune-cache"
prune_runtime="$(printf 'a%.0s' {1..64})"
prune_context="$(printf 'b%.0s' {1..64})"
prune_sources=(
    "$(printf 'c%.0s' {1..64})"
    "$(printf 'd%.0s' {1..64})"
    "$(printf 'e%.0s' {1..64})"
    "$(printf 'f%.0s' {1..64})"
)
prune_index=0
for prune_source in "${prune_sources[@]}"; do
    prune_entry="${prune_root}/v2/${prune_runtime}/${prune_context}/${prune_source}"
    mkdir -p "${prune_entry}/artifacts"
    printf '123456789\n' > "${prune_entry}/artifacts/root.harnbc"
    printf 'receipt-%s\n' "${prune_index}" > "${prune_entry}/receipt"
    touch -t "20260101010${prune_index}" "${prune_entry}/receipt"
    prune_index=$((prune_index + 1))
done
prune_preserve="${prune_root}/v2/${prune_runtime}/${prune_context}/${prune_sources[0]}"
mkdir -p "${prune_root}/v2/not-an-exact-key/ignored"
printf 'do not remove\n' > "${prune_root}/v2/not-an-exact-key/ignored/receipt"
(
    export BURIN_HARN_PRECOMPILE_CACHE_DIR="${prune_root}"
    export BURIN_HARN_PRECOMPILE_CACHE_MAX_ENTRIES=2
    export BURIN_HARN_PRECOMPILE_CACHE_MAX_BYTES=20
    harn_precompile_cache_prune "${prune_preserve}"
)
[ "$(find "${prune_root}/v2/${prune_runtime}/${prune_context}" -name receipt | wc -l | tr -d '[:space:]')" = "2" ] \
    || fail "shared precompile retention must bound exact entries by count and bytes"
[ -f "${prune_preserve}/receipt" ] \
    || fail "shared precompile retention must preserve the entry just used"
[ -f "${prune_root}/v2/${prune_runtime}/${prune_context}/${prune_sources[3]}/receipt" ] \
    || fail "shared precompile retention must keep the newest fitting entry"
[ -f "${prune_root}/v2/not-an-exact-key/ignored/receipt" ] \
    || fail "shared precompile retention must ignore paths outside the exact v2 key shape"
echo "ok: shared precompile cache retention is bounded and shape-safe"

# ---- 4. independent cold roots overlap within the concurrency bound -------
parallel_bin="${tmp_dir}/parallel-harn"
parallel_log="${tmp_dir}/parallel-starts.log"
cat > "${parallel_bin}" <<'PARALLEL_HARN'
#!/bin/bash
set -euo pipefail
case "${1:-}" in
    -V)
        echo "harn 9.9.6-parallel"
        exit 0
        ;;
    precompile)
        if [ "${2:-}" = "--help" ]; then
            exit 0
        fi
        if [ "${2:-}" = "--artifact-contract" ]; then
            echo "harn.precompile.artifacts/relocatable-v1"
            exit 0
        fi
        out=""
        jobs=""
        while [ "$#" -gt 0 ]; do
            if [ "$1" = "--jobs" ]; then
                jobs="$2"
                shift 2
                continue
            fi
            if [ "$1" = "--out" ]; then
                out="$2"
                shift 2
                continue
            fi
            shift
        done
        [ "${jobs}" = "1" ] || exit 43
        printf 'started\n' >> "${BURIN_TEST_PARALLEL_LOG}"
        attempt=0
        while [ "$(wc -l < "${BURIN_TEST_PARALLEL_LOG}" | tr -d '[:space:]')" -lt 3 ]; do
            attempt=$((attempt + 1))
            if [ "${attempt}" -ge 200 ]; then
                exit 42
            fi
            sleep 0.02
        done
        mkdir -p "${out}"
        printf 'bytecode\n' > "${out}/root.harnbc"
        ;;
esac
PARALLEL_HARN
chmod +x "${parallel_bin}"
parallel_args=()
for root_id in one two three; do
    parallel_root="${tmp_dir}/parallel-${root_id}"
    mkdir -p "${parallel_root}"
    printf 'pipeline main() { return 42 }\n' > "${parallel_root}/root.harn"
    parallel_args+=("${parallel_root}" "${parallel_root}/.precompile-stamp")
done
BURIN_TEST_PARALLEL_LOG="${parallel_log}" \
    BURIN_HARN_PRECOMPILE_CACHE=0 \
    BURIN_HARN_PRECOMPILE_CONCURRENCY=3 \
    precompile_harn_trees "${parallel_bin}" -- "${parallel_args[@]}" >/dev/null
[ "$(wc -l < "${parallel_log}" | tr -d '[:space:]')" = "3" ] \
    || fail "concurrency 3 must overlap all three independent precompile roots"
for root_id in one two three; do
    [ -f "${tmp_dir}/parallel-${root_id}/root.harnbc" ] \
        || fail "all independent precompile roots must cross the concurrency barrier"
done

# A warm batch must classify its committed stamps before copying any source or
# package tree into a frozen compiler workspace. Compilation was already proven
# above; this receipt isolates the unchanged-worktree preparation cost.
warm_snapshot_log="${tmp_dir}/warm-snapshot-copies.log"
: > "${warm_snapshot_log}"
eval "$(declare -f harn_precompile_copy_snapshot_tree | sed '1s/harn_precompile_copy_snapshot_tree/harn_precompile_copy_snapshot_tree_unhooked/')"
# shellcheck disable=SC2329
harn_precompile_copy_snapshot_tree() {
    printf 'copy\n' >> "${BURIN_TEST_WARM_SNAPSHOT_LOG}"
    harn_precompile_copy_snapshot_tree_unhooked "$@"
}
BURIN_TEST_WARM_SNAPSHOT_LOG="${warm_snapshot_log}" \
    BURIN_TEST_PARALLEL_LOG="${parallel_log}" \
    BURIN_HARN_PRECOMPILE_CACHE=0 \
    BURIN_HARN_PRECOMPILE_CONCURRENCY=3 \
    precompile_harn_trees "${parallel_bin}" -- "${parallel_args[@]}" >/dev/null
unset -f harn_precompile_copy_snapshot_tree
eval "$(declare -f harn_precompile_copy_snapshot_tree_unhooked | sed '1s/harn_precompile_copy_snapshot_tree_unhooked/harn_precompile_copy_snapshot_tree/')"
unset -f harn_precompile_copy_snapshot_tree_unhooked
[ ! -s "${warm_snapshot_log}" ] \
    || fail "matching batch stamps must return before freezing compiler inputs"
echo "ok: unchanged batch stamps bypass the frozen-workspace preparation path"

serial_bin="${tmp_dir}/serial-harn"
serial_log="${tmp_dir}/serial-intervals.log"
cat > "${serial_bin}" <<'SERIAL_HARN'
#!/bin/bash
set -euo pipefail
case "${1:-}" in
    -V)
        echo "harn 9.9.6-serial"
        exit 0
        ;;
    precompile)
        if [ "${2:-}" = "--help" ]; then
            exit 0
        fi
        if [ "${2:-}" = "--artifact-contract" ]; then
            echo "harn.precompile.artifacts/relocatable-v1"
            exit 0
        fi
        out=""
        while [ "$#" -gt 0 ]; do
            if [ "$1" = "--out" ]; then
                out="$2"
                shift 2
                continue
            fi
            shift
        done
        python3 - "${BURIN_TEST_SERIAL_LOG}" "${out}" <<'PY'
import os, sys, time
log_path, out = sys.argv[1], sys.argv[2]
start = time.time()
time.sleep(0.05)
end = time.time()
with open(log_path, "a", encoding="utf-8") as fh:
    fh.write(f"{start:.6f} {end:.6f}\n")
os.makedirs(out, exist_ok=True)
open(os.path.join(out, "root.harnbc"), "w", encoding="utf-8").write("bytecode\n")
PY
        ;;
esac
SERIAL_HARN
chmod +x "${serial_bin}"
serial_args=()
for root_id in a b c; do
    serial_root="${tmp_dir}/serial-${root_id}"
    mkdir -p "${serial_root}"
    printf 'pipeline main() { return 1 }\n' > "${serial_root}/root.harn"
    serial_args+=("${serial_root}" "${serial_root}/.precompile-stamp")
done
: > "${serial_log}"
BURIN_TEST_SERIAL_LOG="${serial_log}" \
    BURIN_HARN_PRECOMPILE_CACHE=0 \
    BURIN_HARN_PRECOMPILE_CONCURRENCY=1 \
    precompile_harn_trees "${serial_bin}" -- "${serial_args[@]}" >/dev/null
python3 - "${serial_log}" <<'PY'
import sys
rows = [tuple(map(float, line.split())) for line in open(sys.argv[1], encoding="utf-8")]
if len(rows) != 3:
    raise SystemExit(f"serial control expected 3 intervals, got {len(rows)}")
for prev, cur in zip(rows, rows[1:]):
    if cur[0] < prev[1] - 1e-4:
        raise SystemExit("concurrency 1 must remain serial")
PY
echo "ok: independent source roots overlap within bound; concurrency 1 stays serial"

# ---- 5. root fan-out and per-root children share one worker budget ---------
[ "$(BURIN_HARN_PRECOMPILE_CONCURRENCY=08 harn_precompile_worker_budget)" = "8" ] \
    || fail "a valid padded decimal worker budget must normalize without octal parsing"
[ "$(BURIN_HARN_PRECOMPILE_CONCURRENCY=000 harn_precompile_worker_budget 2>/dev/null)" = "1" ] \
    || fail "a padded zero worker budget must fail closed to one"
[ "$(BURIN_HARN_PRECOMPILE_JOBS=02 harn_precompile_jobs_per_root)" = "2" ] \
    || fail "a valid padded decimal per-root share must normalize"
oversized_worker_value=999999999999999999999999999999999999999999999999999999999999999999
[ "$(BURIN_HARN_PRECOMPILE_CONCURRENCY="${oversized_worker_value}" harn_precompile_worker_budget 2>/dev/null)" = "1" ] \
    || fail "an unrepresentable worker budget must fail closed before shell arithmetic"
[ "$(BURIN_HARN_PRECOMPILE_JOBS="${oversized_worker_value}" harn_precompile_jobs_per_root 2>/dev/null)" = "1" ] \
    || fail "an unrepresentable per-root share must fail closed before shell arithmetic"

budget_bin="${tmp_dir}/budget-harn"
budget_log="${tmp_dir}/budget-children.log"
cat > "${budget_bin}" <<'BUDGET_HARN'
#!/bin/bash
set -euo pipefail
case "${1:-}" in
    -V)
        echo "harn 9.9.6-budget"
        exit 0
        ;;
    precompile)
        if [ "${2:-}" = "--help" ]; then
            exit 0
        fi
        if [ "${2:-}" = "--artifact-contract" ]; then
            echo "harn.precompile.artifacts/relocatable-v1"
            exit 0
        fi
        out=""
        jobs=""
        while [ "$#" -gt 0 ]; do
            case "$1" in
                --jobs)
                    jobs="$2"
                    shift 2
                    ;;
                --out)
                    out="$2"
                    shift 2
                    ;;
                *)
                    shift
                    ;;
            esac
        done
        python3 - "${jobs}" "${BURIN_TEST_BUDGET_LOG}" "${out}" <<'PY'
import os
import subprocess
import sys

jobs, log_path, out = int(sys.argv[1]), sys.argv[2], sys.argv[3]
child = """
import os, sys, time
log_path, expected = sys.argv[1], int(sys.argv[2])
started = time.time()
with open(log_path, "a", encoding="utf-8") as stream:
    stream.write(f"{started:.9f} start {os.getpid()}\\n")
deadline = time.monotonic() + 5
while True:
    with open(log_path, encoding="utf-8") as stream:
        starts = sum(" start " in line for line in stream)
    if starts >= expected:
        break
    if time.monotonic() >= deadline:
        raise SystemExit(f"worker-budget barrier saw only {starts}/{expected} children")
    time.sleep(0.01)
time.sleep(0.2)
ended = time.time()
with open(log_path, "a", encoding="utf-8") as stream:
    stream.write(f"{ended:.9f} end {os.getpid()}\\n")
"""
expected = os.environ["BURIN_TEST_BUDGET_EXPECTED"]
children = [subprocess.Popen([sys.executable, "-c", child, log_path, expected]) for _ in range(jobs)]
for process in children:
    if process.wait() != 0:
        raise SystemExit(process.returncode)
os.makedirs(out, exist_ok=True)
with open(os.path.join(out, "root.harnbc"), "w", encoding="utf-8") as stream:
    stream.write("bytecode\n")
PY
        ;;
esac
BUDGET_HARN
chmod +x "${budget_bin}"
budget_args=()
for root_id in one two three four; do
    budget_root="${tmp_dir}/budget-${root_id}"
    mkdir -p "${budget_root}"
    printf 'pipeline main() { return 42 }\n' > "${budget_root}/root.harn"
    budget_args+=("${budget_root}" "${budget_root}/.precompile-stamp")
done
: > "${budget_log}"
BURIN_TEST_BUDGET_LOG="${budget_log}" \
    BURIN_TEST_BUDGET_EXPECTED=6 \
    BURIN_HARN_PRECOMPILE_CACHE=0 \
    BURIN_HARN_PRECOMPILE_CONCURRENCY=6 \
    BURIN_HARN_PRECOMPILE_JOBS=2 \
    precompile_harn_trees "${budget_bin}" -- "${budget_args[@]}" >/dev/null
cat > "${tmp_dir}/verify-worker-budget.py" <<'PY'
import sys

events = []
starts = 0
for line in open(sys.argv[1], encoding="utf-8"):
    timestamp, kind, _pid = line.split()
    delta = 1 if kind == "start" else -1
    starts += delta == 1
    events.append((float(timestamp), delta))
expected_starts = int(sys.argv[2])
if starts != expected_starts:
    raise SystemExit(f"expected {expected_starts} actual compiler children, got {starts}")
active = 0
peak = 0
for _timestamp, delta in sorted(events, key=lambda event: (event[0], event[1])):
    active += delta
    peak = max(peak, active)
if peak != 6:
    raise SystemExit(f"expected to fill but not exceed worker budget 6, observed peak {peak}")
PY
python3 "${tmp_dir}/verify-worker-budget.py" "${budget_log}" 8
default_args=()
for root_id in one two three; do
    default_root="${tmp_dir}/budget-default-${root_id}"
    mkdir -p "${default_root}"
    printf 'pipeline main() { return 42 }\n' > "${default_root}/root.harn"
    default_args+=("${default_root}" "${default_root}/.precompile-stamp")
done
default_log="${tmp_dir}/default-budget-children.log"
: > "${default_log}"
(
    unset BURIN_HARN_PRECOMPILE_JOBS
    BURIN_TEST_BUDGET_LOG="${default_log}" \
        BURIN_TEST_BUDGET_EXPECTED=6 \
        BURIN_HARN_PRECOMPILE_CACHE=0 \
        BURIN_HARN_PRECOMPILE_CONCURRENCY=6 \
        precompile_harn_trees "${budget_bin}" -- "${default_args[@]}" >/dev/null
)
python3 "${tmp_dir}/verify-worker-budget.py" "${default_log}" 6
echo "ok: root fan-out and per-root children obey one measured worker budget"

if [ ! -x "${HARN_BIN}" ]; then
    echo "SKIP: precompile checks need ${HARN_BIN} (run scripts/fetch-harn.sh first)" >&2
    exit 0
fi

# ---- 6. real artifacts from the frozen batch remain loadable ---------------
real_parallel_args=()
for root_id in one two three; do
    real_parallel_root="${tmp_dir}/real-parallel-${root_id}"
    mkdir -p "${real_parallel_root}"
    printf 'pipeline main() { return 42 }\n' > "${real_parallel_root}/root.harn"
    real_parallel_args+=("${real_parallel_root}" "${real_parallel_root}/.precompile-stamp")
done
precompile_harn_trees "${HARN_BIN}" -- "${real_parallel_args[@]}" >/dev/null
for root_id in one two three; do
    real_parallel_root="${tmp_dir}/real-parallel-${root_id}"
    [ -f "${real_parallel_root}/root.harnbc" ] \
        || fail "real batched precompile must publish bytecode for ${root_id}"
    run_is_cache_hit "${real_parallel_root}/root.harn" \
        || fail "real batched artifact for ${root_id} must warm an isolated run"
done
echo "ok: real frozen-batch precompile artifacts warm isolated runs"

# The aggregate stamp may miss after a prefix restore. The compiler must still
# reach restored per-file outputs at --out, across a new frozen workspace each
# time, and validate their source/import identities before counting a reuse.
incremental_root="${tmp_dir}/incremental"
incremental_stamp="${incremental_root}/.precompile-stamp"
mkdir -p "${incremental_root}"
printf 'import { value } from "./leaf"\nfn main(harness: Harness) { harness.stdio.println(to_string(value())) }\n' \
    > "${incremental_root}/entry.harn"
printf 'pub fn value() -> int { return 41 }\n' > "${incremental_root}/leaf.harn"
printf 'pub fn independent() -> int { return 7 }\n' > "${incremental_root}/independent.harn"
BURIN_HARN_PRECOMPILE_CACHE=0 precompile_harn_tree \
    "${HARN_BIN}" "${incremental_root}" "${incremental_stamp}" \
    > "${tmp_dir}/incremental-cold.log" 2>&1
grep -Fq 'precompile: 3 compiled, 0 reused, 0 failed' "${tmp_dir}/incremental-cold.log" \
    || fail "cold compiler output must account for all three sources"
rm -f "${incremental_stamp}"
BURIN_HARN_PRECOMPILE_CACHE=0 precompile_harn_tree \
    "${HARN_BIN}" "${incremental_root}" "${incremental_stamp}" \
    > "${tmp_dir}/incremental-restored.log" 2>&1
grep -Fq 'precompile: 0 compiled, 3 reused, 0 failed' "${tmp_dir}/incremental-restored.log" \
    || fail "an unstamped restored tree must reach per-file compiler reuse"
printf 'pub fn value() -> int { return 42 }\n' > "${incremental_root}/leaf.harn"
BURIN_HARN_PRECOMPILE_CACHE=0 precompile_harn_tree \
    "${HARN_BIN}" "${incremental_root}" "${incremental_stamp}" \
    > "${tmp_dir}/incremental-edited.log" 2>&1
grep -Fq 'precompile: 2 compiled, 1 reused, 0 failed' "${tmp_dir}/incremental-edited.log" \
    || fail "a changed leaf must rebuild itself and its importer while reusing the independent source"
run_is_cache_hit "${incremental_root}/entry.harn" \
    || fail "incremental output must warm the real run path"
[ "$("${HARN_BIN}" run "${incremental_root}/entry.harn")" = "42" ] \
    || fail "incremental output must execute the changed imported value"
printf 'invalid restored bytecode\n' > "${incremental_root}/independent.harnbc"
rm -f "${incremental_stamp}"
BURIN_HARN_PRECOMPILE_CACHE=0 precompile_harn_tree \
    "${HARN_BIN}" "${incremental_root}" "${incremental_stamp}" \
    > "${tmp_dir}/incremental-corrupt.log" 2>&1
grep -Fq 'precompile: 1 compiled, 2 reused, 0 failed' "${tmp_dir}/incremental-corrupt.log" \
    || fail "corrupt restored bytecode must be rebuilt rather than counted as reuse"
echo "ok: restored output reuses unchanged files, invalidates importers, and rejects corrupt candidates"

rm "${incremental_root}/independent.harn"
BURIN_HARN_PRECOMPILE_CACHE=0 precompile_harn_tree \
    "${HARN_BIN}" "${incremental_root}" "${incremental_stamp}" \
    > "${tmp_dir}/incremental-deleted.log" 2>&1
[ ! -e "${incremental_root}/independent.harnbc" ] \
    && [ ! -e "${incremental_root}/independent.harnmod" ] \
    && [ ! -e "${incremental_root}/independent.harnifc" ] \
    || fail "deleted source artifacts must not survive a prefix restore installation"
cp "${incremental_root}/entry.harnbc" "${incremental_root}/orphan.harnbc"
BURIN_HARN_PRECOMPILE_CACHE=0 precompile_harn_tree \
    "${HARN_BIN}" "${incremental_root}" "${incremental_stamp}" \
    > "${tmp_dir}/incremental-exact-orphan.log" 2>&1
[ ! -e "${incremental_root}/orphan.harnbc" ] \
    || fail "a matching stamp must not preserve orphaned restored artifacts"
[ "$("${HARN_BIN}" run "${incremental_root}/entry.harn")" = "42" ] \
    || fail "removing orphaned artifacts must retain current compiled behavior"
cp "${incremental_root}/entry.harnbc" "${incremental_root}/orphan.harnbc"
rm() {
    for candidate in "$@"; do
        if [ "${candidate}" = "${incremental_root}/orphan.harnbc" ]; then
            return 1
        fi
    done
    env rm "$@"
}
if BURIN_HARN_PRECOMPILE_CACHE=0 precompile_harn_tree \
    "${HARN_BIN}" "${incremental_root}" "${incremental_stamp}" >/dev/null 2>&1; then
    fail "a matching stamp must not hide failed orphan cleanup"
fi
unset -f rm
command rm -f "${incremental_root}/orphan.harnbc"
rm "${incremental_root}/leaf.harn"
BURIN_HARN_PRECOMPILE_CACHE=0 precompile_harn_tree \
    "${HARN_BIN}" "${incremental_root}" "${incremental_stamp}" \
    > "${tmp_dir}/incremental-deleted-import.log" 2>&1
[ ! -e "${incremental_root}/leaf.harnbc" ] && [ ! -e "${incremental_root}/leaf.harnmod" ] \
    && [ ! -e "${incremental_root}/leaf.harnifc" ] \
    || fail "partial compilation must remove artifacts for deleted imports"
if "${HARN_BIN}" run "${incremental_root}/entry.harn" \
    > "${tmp_dir}/incremental-deleted-import-run.log" 2>&1; then
    fail "a deleted imported source must not execute through stale restored bytecode"
fi
echo "ok: changed, exact, and partial restores remove deleted source artifacts"

# Cleanup belongs to the live source projection even when the compiler fails
# before producing a valid staged tree. Otherwise an orphan from a deleted
# source survives beside current inputs and can be packed into a later cache.
failed_compile_root="${tmp_dir}/failed-compile-orphan"
failed_compile_bin="${tmp_dir}/failed-compile-harn"
mkdir -p "${failed_compile_root}"
printf 'pipeline main() { return 1 }\n' > "${failed_compile_root}/main.harn"
printf 'stale bytecode\n' > "${failed_compile_root}/deleted.harnbc"
cat > "${failed_compile_bin}" <<'FAILED_COMPILE_HARN'
#!/bin/bash
case "${1:-}" in
    -V) echo 'harn 9.9.9-test' ;;
    precompile)
        if [ "${2:-}" = "--help" ]; then exit 0; fi
        if [ "${2:-}" = "--artifact-contract" ]; then
            echo 'harn.precompile.artifacts/relocatable-v1'
            exit 0
        fi
        exit 23
        ;;
esac
FAILED_COMPILE_HARN
chmod +x "${failed_compile_bin}"
BURIN_HARN_PRECOMPILE_CACHE=0 precompile_harn_tree \
    "${failed_compile_bin}" "${failed_compile_root}" \
    "${failed_compile_root}/.precompile-stamp" >/dev/null 2>&1
[ ! -e "${failed_compile_root}/deleted.harnbc" ] \
    || fail "failed compilation must still remove artifacts for deleted sources"
printf 'stale bytecode\n' > "${failed_compile_root}/deleted.harnbc"
# Fall through with `env rm`, not `command rm`: macOS /bin/bash 3.2 execs a
# function's `command rm` in place of the backgrounded batch worker that runs
# this cleanup, so the worker exited 0 before it reached the refused delete.
rm() {
    for candidate in "$@"; do
        if [ "${candidate}" = "${failed_compile_root}/deleted.harnbc" ]; then
            return 1
        fi
    done
    env rm "$@"
}
if BURIN_HARN_PRECOMPILE_CACHE=0 precompile_harn_tree \
    "${failed_compile_bin}" "${failed_compile_root}" \
    "${failed_compile_root}/.precompile-stamp" >/dev/null 2>&1; then
    fail "the batch must report failed orphan cleanup from a worker"
fi
unset -f rm
command rm -f "${failed_compile_root}/deleted.harnbc"
echo "ok: failed compilation still removes deleted-source artifacts"

# ---- 6. produces artifacts + writes the stamp -----------------------------
precompile_harn_tree "${HARN_BIN}" "${pipe_dir}" "${stamp}" >/dev/null
[ -f "${pipe_dir}/root.harnbc" ] || fail "expected adjacent root.harnbc"
[ -f "${pipe_dir}/root.harnmod" ] || fail "expected adjacent root.harnmod"
[ -f "${pipe_dir}/sub/lib.harnbc" ] || fail "expected nested sub/lib.harnbc (tree walked recursively)"
[ -f "${stamp}" ] || fail "expected runtime/context/source stamp to be written"
grep -Eq '^harn .* [0-9a-f]{64} [0-9a-f]{64} [0-9a-f]{64} [0-9a-f]{64}$' "${stamp}" \
    || fail "stamp should record the Harn banner plus runtime, package-context, source and artifact digests"
echo "ok: artifacts produced for the whole tree and runtime/context/source stamp written"

# ---- 7. artifact warms a cold run -----------------------------------------
run_is_cache_hit "${pipe_dir}/root.harn" || fail "run did not hit cache with adjacent artifact present"
echo "ok: adjacent artifact warms a cold run (cache hit)"

rm -f "${pipe_dir}/root.harnbc" "${pipe_dir}/root.harnmod"
cache_probe_status=0
run_is_cache_hit "${pipe_dir}/root.harn" || cache_probe_status=$?
[ "${cache_probe_status}" -eq 1 ] \
    || fail "removing the adjacent artifact must produce a measured cold miss, got ${cache_probe_status}"
echo "ok: removing the artifact forces a cold miss (control)"

# ---- 8. exact composite stamp controls regeneration -----------------------
# Deleting a certified output invalidates the stamp even when inputs match.
precompile_harn_tree "${HARN_BIN}" "${pipe_dir}" "${stamp}" >/dev/null
rm -f "${pipe_dir}/sub/lib.harnbc"
precompile_harn_tree "${HARN_BIN}" "${pipe_dir}" "${stamp}" >/dev/null
[ -f "${pipe_dir}/sub/lib.harnbc" ] || fail "deleted artifact must force regeneration"
echo "ok: changed installed artifacts force regeneration"

# A source edit after a fallback restore forces regeneration.
rm -f "${pipe_dir}/sub/lib.harnbc"
printf 'pipeline main() { return 40 + 3 }\n' > "${pipe_dir}/root.harn"
precompile_harn_tree "${HARN_BIN}" "${pipe_dir}" "${stamp}" >/dev/null
[ -f "${pipe_dir}/sub/lib.harnbc" ] || fail "source digest change should have forced regeneration"
echo "ok: changed source digest forces regeneration"

# A changed runtime component in the stamp also forces regeneration.
rm -f "${pipe_dir}/sub/lib.harnbc"
printf 'harn 0.0.0-stale\n' > "${stamp}"
precompile_harn_tree "${HARN_BIN}" "${pipe_dir}" "${stamp}" >/dev/null
[ -f "${pipe_dir}/sub/lib.harnbc" ] || fail "stale stamp should have forced regeneration"
grep -Eq '^harn .* [0-9a-f]{64} [0-9a-f]{64} [0-9a-f]{64} [0-9a-f]{64}$' "${stamp}" \
    || fail "regeneration should refresh the runtime/context/source stamp"
echo "ok: stale stamp forces regeneration"

# The release gate proves each shipped artifact against the shipped Harn.
(
    . "${ROOT_DIR}/scripts/harn-bundle-layout.sh"
    checkout="${tmp_dir}/packaging-checkout"
    mkdir -p "${checkout}/pipelines/mode" "${checkout}/pipelines/lib"
    printf '' > "${checkout}/harn.toml"
    printf 'pub fn answer() -> int {\n  return 42\n}\n' > "${checkout}/pipelines/lib/answer.harn"
    printf 'import { answer } from "../lib/answer"\n\npipeline main() { return answer() }\n' \
        > "${checkout}/pipelines/mode/auto.harn"
    precompile_harn_tree "${HARN_BIN}" "${checkout}/pipelines" \
        "${checkout}/pipelines/.precompile-stamp" "${checkout}/harn.toml" \
        "${checkout}/pipelines" >/dev/null
    package="${tmp_dir}/packaged/pipelines"
    harn_precompile_copy_snapshot_tree "${checkout}/pipelines" "${package}"
    gate() {
        harn_bundle_assert_shipped_pipelines "${tmp_dir}/packaged" "$1" >"${tmp_dir}/gate.log" 2>&1
    }
    refused() {
        local label="$1" expected="$2"
        if gate "${HARN_BIN}"; then fail "${label} must fail the release gate"; fi
        grep -qF "${expected}" "${tmp_dir}/gate.log" \
            || fail "${label} failed for the wrong reason: $(cat "${tmp_dir}/gate.log")"
    }
    refused "a package carrying library entry chunks and a stamp" "bundles do not ship this .harnbc artifact: lib/answer.harnbc"
    harn_bundle_prune_pipelines "${tmp_dir}/packaged"
    [ ! -e "${package}/lib/answer.harnbc" ] && [ ! -e "${package}/.precompile-stamp" ] \
        && [ -s "${package}/mode/auto.harnmod" ] && [ -s "${package}/mode/auto.harnifc" ] \
        && [ -s "${package}/mode/auto.harnbc" ] && [ -s "${package}/lib/answer.harnifc" ] \
        || fail "pruning must keep module and interface artifacts, and entry bytecode outside lib/ only"
    gate "${HARN_BIN}" || fail "a package compiled by the shipped Harn must pass: $(cat "${tmp_dir}/gate.log")"
    # Release passes the identity binary as a path relative to the workspace.
    ( cd "$(dirname "${HARN_BIN}")" && gate "./$(basename "${HARN_BIN}")" ) \
        || fail "a relative identity binary must pass: $(cat "${tmp_dir}/gate.log")"
    if gate /usr/bin/true; then fail "an identity binary that is not Harn must fail the release gate"; fi
    grep -qF "cannot compile the identity probe" "${tmp_dir}/gate.log" \
        || fail "the gate must say it could not read the identity: $(cat "${tmp_dir}/gate.log")"
    # Negative control: one flipped bit in the linked-builtin digest is
    # another compiler's artifact, which the runtime would not read.
    cp "${package}/lib/answer.harnmod" "${tmp_dir}/answer.harnmod"
    python3 -I - "${package}/lib/answer.harnmod" <<'PY'
import struct
import sys

path = sys.argv[1]
data = bytearray(open(path, "rb").read())
offset = 12
for _ in range(2):
    (length,) = struct.unpack_from("<I", data, offset)
    offset += 4 + length
data[offset + 67] ^= 1
open(path, "wb").write(data)
PY
    refused "an artifact from another compiler identity" "1 of 5 artifacts under ${package} were not compiled by the Harn that ${HARN_BIN} carries"
    printf 'damaged bytecode\n' > "${package}/lib/answer.harnmod"
    refused "a damaged artifact" "were not compiled by the Harn that ${HARN_BIN} carries"
    cp "${tmp_dir}/answer.harnmod" "${package}/lib/answer.harnmod"
    gate "${HARN_BIN}" || fail "a restored package must pass the release gate"
    printf '\n// edited after compile\n' >> "${package}/lib/answer.harn"
    refused "a source edited after compile" "2 of 5 artifacts under ${package} do not match the source beside them"
    cp "${checkout}/pipelines/lib/answer.harn" "${package}/lib/answer.harn"
    rm "${package}/lib/answer.harnifc"
    refused "a source without its interface" "no shipped .harnifc for lib/answer.harn"
)
echo "ok: release gate proves shipped artifacts against the shipped Harn"

# ---- 9. opt-out env --------------------------------------------------------
rm -f "${pipe_dir}/root.harnbc" "${stamp}"
BURIN_SKIP_HARN_PRECOMPILE=1 precompile_harn_tree "${HARN_BIN}" "${pipe_dir}" "${stamp}" >/dev/null
[ ! -f "${pipe_dir}/root.harnbc" ] || fail "opt-out env should have skipped precompilation"
[ ! -f "${stamp}" ] || fail "opt-out env should not write a stamp"
echo "ok: BURIN_SKIP_HARN_PRECOMPILE=1 skips the step"

# ---- 10. partial failure is additive and never stamped --------------------
partial_bin="${tmp_dir}/partial-harn"
partial_calls="${tmp_dir}/partial-calls"
cat > "${partial_bin}" <<'PARTIAL'
#!/bin/bash
set -euo pipefail
case "${1:-}" in
    -V)
        echo "harn 9.9.8-partial"
        exit 0
        ;;
    precompile)
        if [ "${2:-}" = "--help" ]; then
            exit 0
        fi
        if [ "${2:-}" = "--artifact-contract" ]; then
            echo "harn.precompile.artifacts/relocatable-v1"
            exit 0
        fi
        out=""
        while [ "$#" -gt 0 ]; do
            if [ "$1" = "--out" ]; then
                out="$2"
                shift 2
                continue
            fi
            shift
        done
        mkdir -p "${out}/sub"
        printf 'partial-bytecode\n' > "${out}/sub/lib.harnbc"
        printf 'partial-module\n' > "${out}/sub/lib.harnmod"
        printf 'called\n' >> "${PARTIAL_CALLS}"
        exit 1
        ;;
esac
exit 0
PARTIAL
chmod +x "${partial_bin}"
printf 'restored-root-bytecode\n' > "${pipe_dir}/root.harnbc"
rm -f "${stamp}"
PARTIAL_CALLS="${partial_calls}" precompile_harn_tree \
    "${partial_bin}" "${pipe_dir}" "${stamp}" >/dev/null 2>&1
[ "$(cat "${pipe_dir}/root.harnbc")" = "restored-root-bytecode" ] \
    || fail "partial refresh must preserve restored artifacts"
[ "$(cat "${pipe_dir}/sub/lib.harnbc")" = "partial-bytecode" ] \
    || fail "partial refresh must merge usable staged artifacts"
[ ! -f "${stamp}" ] \
    || fail "a partial compile kept an earlier compiler's root artifact, so it must not stamp"
PARTIAL_CALLS="${partial_calls}" precompile_harn_tree \
    "${partial_bin}" "${pipe_dir}" "${stamp}" >/dev/null 2>&1
[ "$(wc -l < "${partial_calls}" | tr -d '[:space:]')" = "2" ] \
    || fail "an unstamped partial tree must be recompiled, not skipped"
partial_sibling="${tmp_dir}/partial-sibling"
mkdir -p "${partial_sibling}/sub"
cp "${pipe_dir}/root.harn" "${partial_sibling}/root.harn"
cp "${pipe_dir}/sub/lib.harn" "${partial_sibling}/sub/lib.harn"
PARTIAL_CALLS="${partial_calls}" precompile_harn_tree \
    "${partial_bin}" "${partial_sibling}" "${partial_sibling}/.precompile-stamp" >/dev/null 2>&1
[ "$(wc -l < "${partial_calls}" | tr -d '[:space:]')" = "3" ] \
    || fail "an incomplete compile must never be published for a sibling worktree"
echo "ok: partial precompile is locally additive but never stamped or shared as complete"

# ---- 11. missing subcommand degrades to a no-op (never fails) -------------
fake_bin="${tmp_dir}/fake-harn"
cat > "${fake_bin}" <<'FAKE'
#!/bin/bash
case "$1" in
    -V) echo "harn 9.9.9-fake" ;;
    precompile) exit 2 ;;   # subcommand unavailable
    *) exit 0 ;;
esac
FAKE
chmod +x "${fake_bin}"
rm -f "${pipe_dir}/root.harnbc" "${stamp}"
if ! precompile_harn_tree "${fake_bin}" "${pipe_dir}" "${stamp}" >/dev/null; then
    fail "missing subcommand should degrade to return 0, not fail"
fi
[ ! -f "${stamp}" ] || fail "no stamp should be written when precompile is unavailable"
echo "ok: missing precompile subcommand degrades to a clean no-op"

echo "PASS: fetch-harn precompile step"
