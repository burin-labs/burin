#!/bin/bash
# `harn install` reports the count of packages it copied, not the tree it
# produced. A lossy copy publishes as a valid generation and only surfaces much
# later, as `No such file or directory` on an unrelated import. These cases pin
# that the frozen-install seam refuses to hand back an unverified tree.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# shellcheck source=scripts/lib/harn-packages.sh
. "${BURIN_PACKAGES_TEST_SOURCE:-${ROOT_DIR}/scripts/lib/harn-packages.sh}"

tmp_dir="$(mktemp -d "${TMPDIR:-/tmp}/burin-harn-packages-test.XXXXXX")"
trap 'rm -rf "${tmp_dir}"' EXIT

repo="${tmp_dir}/repo"
mkdir -p "${repo}"
printf '[package]\nname = "t"\n' > "${repo}/harn.toml"
printf 'version = 5\n' > "${repo}/harn.lock"

# A fake harn whose `package doctor` verdict is driven by a state file, so a
# case can express "incomplete until refetched" as well as a flat verdict.
# Every invocation is appended to a log, which is what proves the retry is
# bounded rather than merely eventual.
write_fake_harn() {
    local doctor_fails_for="$1"
    cat > "${tmp_dir}/harn" <<EOF
#!/bin/bash
printf '%s\n' "\$*" >> "${tmp_dir}/calls"
case "\$1 \$2" in
  "install --frozen")
    if [ "\$3" = "--offline" ]; then
      generation=\$(sed -n 's/^generation = "\\([^"]*\\)"$/\\1/p' .harn/package-current.toml 2>/dev/null || true)
      if [ -z "\${generation}" ] \
        || [ ! -s .harn/package-generation.lock ] \
        || [ ! -f ".harn/package-generations/\${generation}/generation.toml" ] \
        || [ ! -f ".harn/package-generations/\${generation}/lease.lock" ] \
        || [ ! -f ".harn/package-generations/\${generation}/harn.lock" ] \
        || [ ! -d ".harn/package-generations/\${generation}/packages" ]; then
        printf 'offline frozen validation needs the prepared package generation\\n' >&2
        exit 1
      fi
    fi
    if [ "\$3" = "--refetch" ]; then
      printf 'refetched\n' > "${tmp_dir}/refetched"
    fi
    exit 0
    ;;
  "package doctor")
    attempts=\$(( \$(cat "${tmp_dir}/doctor_attempts" 2>/dev/null || printf 0) + 1 ))
    printf '%s' "\${attempts}" > "${tmp_dir}/doctor_attempts"
    if [ "${doctor_fails_for}" = "always" ]; then
      printf 'error [content-hash-mismatch] package echo-pkg does not match its locked content hash\n'
      exit 1
    fi
    if [ "${doctor_fails_for}" = "until-refetch" ] && [ ! -f "${tmp_dir}/refetched" ]; then
      printf 'error [content-hash-mismatch] package echo-pkg does not match its locked content hash\n'
      exit 1
    fi
    exit 0
    ;;
esac
exit 0
EOF
    chmod +x "${tmp_dir}/harn"
    rm -f "${tmp_dir}/calls" "${tmp_dir}/refetched" "${tmp_dir}/doctor_attempts"
}

# A complete tree installs and verifies without refetching anything.
write_fake_harn never
harn_install_locked_packages "${repo}" "${tmp_dir}/harn" >/dev/null
if [ -f "${tmp_dir}/refetched" ]; then
    echo "an intact package tree must not trigger a refetch" >&2
    exit 1
fi

# The recoverable case: the first materialization is lossy, and one bounded
# refetch repairs it. This is the whole point of the retry — a transient cache
# race must not fail the build.
write_fake_harn until-refetch
if ! harn_install_locked_packages "${repo}" "${tmp_dir}/harn" >/dev/null 2>&1; then
    echo "a refetch that repairs the tree must succeed" >&2
    exit 1
fi
if [ ! -f "${tmp_dir}/refetched" ]; then
    echo "an incomplete package tree must trigger a refetch" >&2
    exit 1
fi

# The unrecoverable case: verification must fail loudly rather than hand back a
# tree that does not match harn.lock, and must not retry without bound.
write_fake_harn always
if harn_install_locked_packages "${repo}" "${tmp_dir}/harn" >/dev/null 2>&1; then
    echo "a package tree that never matches harn.lock must fail the install" >&2
    exit 1
fi
attempts="$(cat "${tmp_dir}/doctor_attempts")"
if [ "${attempts}" != "2" ]; then
    echo "expected exactly 2 verification attempts, got ${attempts}" >&2
    exit 1
fi
if [ "$(grep -c -- '--refetch' "${tmp_dir}/calls")" != "1" ]; then
    echo "expected exactly one refetch attempt" >&2
    exit 1
fi

# The failure has to name the package, or it sends the reader to the wrong code
# exactly the way the bare ENOENT did.
write_fake_harn always
message="$(harn_install_locked_packages "${repo}" "${tmp_dir}/harn" 2>&1 >/dev/null || true)"
case "${message}" in
    *echo-pkg*) ;;
    *)
        echo "verification failure must name the offending package, got: ${message}" >&2
        exit 1
        ;;
esac

# Malformed inputs fail at the same seam, before any install or doctor call,
# and name the missing piece. A repo with neither manifest is a no-op because
# that is a project without Harn packages, not a broken lock.
empty="${tmp_dir}/empty"
mkdir -p "${empty}"
write_fake_harn never
rm -f "${tmp_dir}/calls"
harn_install_locked_packages "${empty}" "${tmp_dir}/harn" >/dev/null
harn_project_locked_package_generation \
    "${empty}" "${empty}/Sources/BurinCore/Resources/harn-package-state" "${tmp_dir}/harn" >/dev/null
if [ -f "${tmp_dir}/calls" ]; then
    echo "a repo with neither harn.toml nor harn.lock must skip install" >&2
    exit 1
fi

only_toml="${tmp_dir}/only-toml"
mkdir -p "${only_toml}"
printf '[package]\nname = "t"\n' > "${only_toml}/harn.toml"
if harn_install_locked_packages "${only_toml}" "${tmp_dir}/harn" >/dev/null 2>&1; then
    echo "harn.toml without harn.lock must fail the install" >&2
    exit 1
fi
message="$(harn_install_locked_packages "${only_toml}" "${tmp_dir}/harn" 2>&1 >/dev/null || true)"
case "${message}" in
    *harn.lock*) ;;
    *)
        echo "a missing lock must name harn.lock, got: ${message}" >&2
        exit 1
        ;;
esac

only_lock="${tmp_dir}/only-lock"
mkdir -p "${only_lock}"
printf 'version = 5\n' > "${only_lock}/harn.lock"
if harn_install_locked_packages "${only_lock}" "${tmp_dir}/harn" >/dev/null 2>&1; then
    echo "harn.lock without harn.toml must fail the install" >&2
    exit 1
fi
message="$(harn_install_locked_packages "${only_lock}" "${tmp_dir}/harn" 2>&1 >/dev/null || true)"
case "${message}" in
    *harn.toml*) ;;
    *)
        echo "a missing manifest must name harn.toml, got: ${message}" >&2
        exit 1
        ;;
esac

if harn_install_locked_packages "${repo}" "${tmp_dir}/missing-harn" >/dev/null 2>&1; then
    echo "a missing runtime binary must fail the install" >&2
    exit 1
fi
printf '#!/bin/sh\nexit 0\n' > "${tmp_dir}/not-exec"
if harn_install_locked_packages "${repo}" "${tmp_dir}/not-exec" >/dev/null 2>&1; then
    echo "a non-executable runtime must fail the install" >&2
    exit 1
fi
message="$(harn_install_locked_packages "${repo}" "${tmp_dir}/missing-harn" 2>&1 >/dev/null || true)"
case "${message}" in
    *"bundled runtime is missing"*) ;;
    *)
        echo "a missing runtime must name the binary, got: ${message}" >&2
        exit 1
        ;;
esac

# Projection reports two conditions that read identically downstream and mean
# opposite things: a checkout that has never bootstrapped, and a frozen install
# that reported success and published nothing. Collapsing them is what let
# `harnw` re-fetch its way around a broken install on every run (#6323), so the
# seam has to tell them apart.
projection_dest="${repo}/Sources/BurinCore/Resources/harn-package-state"
mkdir -p "${repo}/Sources/BurinCore/Resources"
write_fake_harn never

message="$(harn_project_locked_package_generation \
    "${repo}" "${projection_dest}" "${tmp_dir}/harn" 2>&1 >/dev/null || true)"
case "${message}" in
    *"No frozen Harn install has run"*) ;;
    *)
        echo "an unbootstrapped checkout must be named as such, got: ${message}" >&2
        exit 1
        ;;
esac
case "${message}" in
    *"did not publish an active package generation"*)
        echo "an unbootstrapped checkout must not be reported as a broken install" >&2
        exit 1
        ;;
esac

# The install ran and published nothing. That is a defect, and the message has
# to say so and name the artifact it expected.
mkdir -p "${repo}/.harn"
message="$(harn_project_locked_package_generation \
    "${repo}" "${projection_dest}" "${tmp_dir}/harn" 2>&1 >/dev/null || true)"
case "${message}" in
    *"did not publish an active package generation"*) ;;
    *)
        echo "a broken frozen install must be named as such, got: ${message}" >&2
        exit 1
        ;;
esac
case "${message}" in
    *"missing: ${repo}/.harn/package-current.toml"*) ;;
    *)
        echo "a broken frozen install must name the missing pointer, got: ${message}" >&2
        exit 1
        ;;
esac
case "${message}" in
    *"broken rather than unbootstrapped"*) ;;
    *)
        echo "a broken frozen install must be distinguished from a fresh checkout" >&2
        exit 1
        ;;
esac

# Positive control: a healthy generation projects without any diagnosis, so the
# cases above cannot pass by the seam simply complaining about everything.
generation="generation-0000000000000000"
generation_root="${repo}/.harn/package-generations/${generation}"
mkdir -p "${generation_root}/packages"
printf 'generation = "%s"\n' "${generation}" > "${repo}/.harn/package-current.toml"
printf 'published generation = "%s"\n' "${generation}" > "${repo}/.harn/package-generation.lock"
: > "${generation_root}/generation.toml"
: > "${generation_root}/lease.lock"
cp "${repo}/harn.lock" "${generation_root}/harn.lock"
printf '[package]\nname = "runtime"\n' > "${repo}/Sources/BurinCore/Resources/harn-runtime.toml"

if ! message="$(harn_project_locked_package_generation \
    "${repo}" "${projection_dest}" "${tmp_dir}/harn" 2>&1 >/dev/null)"; then
    echo "a healthy frozen install must project, got: ${message}" >&2
    exit 1
fi
if [ -n "${message}" ]; then
    echo "a healthy frozen install must stay quiet, got: ${message}" >&2
    exit 1
fi
if [ ! -f "${projection_dest}/state/package-current.toml" ]; then
    echo "a healthy frozen install must publish the projected generation" >&2
    exit 1
fi
if ! grep -Fxq 'install --frozen --offline' "${tmp_dir}/calls"; then
    echo "a healthy generation must pass the offline frozen runtime validation" >&2
    exit 1
fi

# The offline runtime validation must receive the already prepared immutable
# generation. If that generation has gone stale, projection must fail before it
# replaces the last known good snapshot.
printf 'previous projection\n' > "${projection_dest}/sentinel"
rm "${generation_root}/lease.lock"
if message="$(harn_project_locked_package_generation \
    "${repo}" "${projection_dest}" "${tmp_dir}/harn" 2>&1)"; then
    echo "a generation missing its lease must not replace the projection" >&2
    exit 1
fi
case "${message}" in
    *"incomplete generation"*) ;;
    *) echo "a stale generation must be refused at preparation: ${message}" >&2; exit 1 ;;
esac
if [ "$(cat "${projection_dest}/sentinel")" != 'previous projection' ]; then
    echo "a stale generation must preserve the previous projection" >&2
    exit 1
fi
: > "${generation_root}/lease.lock"
rm "${projection_dest}/sentinel"

# A prefix match must not admit a generation whose suffix escapes its owner.
# Make the traversal destination structurally valid so absence cannot refuse it.
mkdir -p "${repo}/.harn/package-generations/generation-safe" "${repo}/.harn/outside/packages"
for file in generation.toml harn.lock lease.lock; do
    cp "${generation_root}/${file}" "${repo}/.harn/outside/${file}"
done
for invalid in "generation-safe/../../outside" "generation-" "generation-a.bad" "generation-a b"; do
    printf 'generation = "%s"\n' "${invalid}" > "${repo}/.harn/package-current.toml"
    if message="$(harn_prepared_package_generation "${repo}" 2>&1)"; then
        echo "unsafe prepared generation id was accepted: ${invalid}: ${message}" >&2
        exit 1
    fi
    case "${message}" in
        *"invalid generation id"*) ;;
        *) echo "malformed generation must be refused at its ID boundary: ${message}" >&2; exit 1 ;;
    esac
done
printf 'generation = "%s"\n' "${generation}" > "${repo}/.harn/package-current.toml"
if [ "$(harn_prepared_package_generation "${repo}")" != "${generation_root}" ]; then
    echo "the healthy prepared generation must remain readable after refusals" >&2
    exit 1
fi

# Call through the same conditional boundary as bootstrap. A failed final
# rename must refuse instead of reporting a projected generation.
if message="$(
    mv() { printf 'known projection rename refusal\n' >&2; return 23; }
    harn_project_locked_package_generation "${repo}" "${projection_dest}" "${tmp_dir}/harn" 2>&1
)"; then
    echo "a refused projection rename was reported as success: ${message}" >&2
    exit 1
fi
case "${message}" in
    *"known projection rename refusal"*) ;;
    *) echo "the projection rename refusal was not reached: ${message}" >&2; exit 1 ;;
esac
if [ ! -f "${projection_dest}/state/package-current.toml" ]; then
    echo "a refused backup rename must preserve the published generation" >&2
    exit 1
fi

printf 'previous generation\n' > "${projection_dest}/sentinel"
if message="$(
    mv() {
        if [[ "$1" == "${projection_dest}.tmp."* ]]; then
            printf 'known replacement rename refusal\n' >&2
            return 23
        fi
        command mv "$@"
    }
    harn_project_locked_package_generation "${repo}" "${projection_dest}" "${tmp_dir}/harn" 2>&1
)"; then
    echo "a refused replacement rename was reported as success: ${message}" >&2
    exit 1
fi
case "${message}" in
    *"known replacement rename refusal"*) ;;
    *) echo "the replacement rename refusal was not reached: ${message}" >&2; exit 1 ;;
esac
if [ "$(cat "${projection_dest}/sentinel")" != 'previous generation' ]; then
    echo "a refused replacement must restore the previous generation" >&2
    exit 1
fi

if ! harn_project_locked_package_generation "${repo}" "${projection_dest}" "${tmp_dir}/harn" >/dev/null; then
    echo "a healthy replacement must publish after a failed replacement" >&2
    exit 1
fi
if [ -e "${projection_dest}/sentinel" ] || [ ! -f "${projection_dest}/state/package-current.toml" ]; then
    echo "a healthy replacement must publish the new generation" >&2
    exit 1
fi

printf 'recoverable generation\n' > "${projection_dest}/sentinel"
if message="$(
    mv() {
        if [[ "$1" == "${projection_dest}.tmp."* || "$1" == "${projection_dest}.previous."* ]]; then
            return 23
        fi
        command mv "$@"
    }
    harn_project_locked_package_generation "${repo}" "${projection_dest}" "${tmp_dir}/harn" 2>&1
)"; then
    echo "failed replacement and rollback must refuse publication" >&2
    exit 1
fi
backup="$(printf '%s\n' "${message}" | sed -n 's/^Package projection replacement and rollback failed; previous generation preserved at \(.*\)\.$/\1/p')"
if [ -z "${backup}" ] || [ "$(cat "${backup}/sentinel")" != 'recoverable generation' ]; then
    echo "failed rollback must retain and name the previous generation: ${message}" >&2
    exit 1
fi
command mv "${backup}" "${projection_dest}"

# Removing the contract must retire the previously proven projection, or a
# packaged host can continue importing dependencies this checkout no longer owns.
# Before that, the runtime boundary must carry exactly the root dependencies the
# bundled pipelines import, and drop the rest from its own lock.
printf '[package]\nname = "t"\n\n[dependencies]\nshipped-pkg = { git = "https://example.invalid/s", rev = "1" }\nci-only = { git = "https://example.invalid/c", rev = "2" }\n' \
    > "${repo}/harn.toml"
mkdir -p "${repo}/Sources/BurinCore/Resources/pipelines/lib" "${repo}/Sources/BurinCore/Resources/pipelines/tests"
printf 'import {\n  helper,\n} from "shipped-pkg/default"\n' > "${repo}/Sources/BurinCore/Resources/pipelines/lib/use.harn"
printf 'import "ci-only/default"\n' > "${repo}/Sources/BurinCore/Resources/pipelines/tests/dev.harn"
runtime_manifest="${repo}/Sources/BurinCore/Resources/harn-runtime.toml"
cp "${repo}/harn.toml" "${runtime_manifest}"
rm -f "${tmp_dir}/calls"
if message="$(harn_project_locked_package_generation \
    "${repo}" "${projection_dest}" "${tmp_dir}/harn" 2>&1)"; then
    echo "a runtime manifest declaring a dependency no bundled pipeline imports must refuse" >&2
    exit 1
fi
case "${message}" in
    *"imported: shipped-pkg"*"declared: ci-only shipped-pkg"*) ;;
    *) echo "the projection refusal must name imported and declared aliases: ${message}" >&2; exit 1 ;;
esac
printf '[package]\nname = "runtime"\n\n[dependencies]\nshipped-pkg = { git = "https://example.invalid/s", rev = "9" }\n' > "${runtime_manifest}"
if message="$(harn_project_locked_package_generation \
    "${repo}" "${projection_dest}" "${tmp_dir}/harn" 2>&1)"; then
    echo "a runtime dependency pinned differently from the root must refuse" >&2
    exit 1
fi
case "${message}" in
    *"pin shipped-pkg exactly"*) ;;
    *) echo "the pin refusal must name the dependency: ${message}" >&2; exit 1 ;;
esac
printf '[package]\nname = "runtime"\n\n[dependencies]\nshipped-pkg = { git = "https://example.invalid/s", rev = "1" }\n' > "${runtime_manifest}"
if ! harn_project_locked_package_generation "${repo}" "${projection_dest}" "${tmp_dir}/harn" >/dev/null; then
    echo "an exact runtime dependency projection must publish" >&2
    exit 1
fi
if ! grep -Fxq 'remove ci-only' "${tmp_dir}/calls" || grep -Fxq 'remove shipped-pkg' "${tmp_dir}/calls"; then
    echo "projection must remove exactly the dependencies the runtime leaves out" >&2
    exit 1
fi
rm -rf "${repo}/Sources/BurinCore/Resources/pipelines"
printf '[package]\nname = "runtime"\n' > "${runtime_manifest}"

rm -f "${repo}/harn.toml" "${repo}/harn.lock"
harn_project_locked_package_generation \
    "${repo}" "${projection_dest}" "${tmp_dir}/harn" >/dev/null
if [ -e "${projection_dest}" ] || [ -L "${projection_dest}" ]; then
    echo "a removed package contract must retire its prior projection" >&2
    exit 1
fi

echo "ok - frozen Harn installs verify their materialized tree and retire removed contracts"
