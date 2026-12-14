#!/bin/bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# shellcheck source=scripts/lib/harn-version.sh
. "${ROOT_DIR}/scripts/lib/harn-version.sh"

tmp_dir="$(mktemp -d "${TMPDIR:-/tmp}/burin-harn-version-test.XXXXXX")"
trap 'rm -rf "${tmp_dir}"' EXIT

fake_harn() {
    local name="$1"
    local banner="$2"
    local path="${tmp_dir}/${name}"
    printf '#!/bin/bash\nprintf '\''%%s\\n'\'' %q\n' "${banner}" > "${path}"
    chmod +x "${path}"
    printf '%s\n' "${path}"
}

matching="$(fake_harn matching 'harn 0.10.84')"
mismatched="$(fake_harn mismatched 'harn 0.10.69')"
malformed="$(fake_harn malformed 'unexpected version output')"

[ "$(harn_normalize_version v0.10.84)" = "0.10.84" ]
[ "$(harn_binary_version "${matching}")" = "0.10.84" ]
harn_binary_matches_version "${matching}" "v0.10.84"
while IFS= read -r row; do
    source_version="$(jq -r .source <<< "$row")"
    tag_version="$(jq -r .tag <<< "$row")"
    expected="$(jq -r .matches <<< "$row")"
    actual=false
    if harn_source_version_at_or_after_tag "$source_version" "$tag_version"; then actual=true; fi
    [[ "$actual" == "$expected" ]] || {
        echo "source floor differs for $source_version against $tag_version: $actual, expected $expected" >&2
        exit 1
    }
done < <(jq -c '.[]' "${ROOT_DIR}/scripts/tests/fixtures/harn-source-version-floor.json")
harn_source_version_at_or_after_tag "0.10.85-dev" "v0.10.84"
harn_source_version_at_or_after_tag "0.10.84" "v0.10.84"
for exact in 0.10.85-dev 0.10.85-rc.1 0.10.85-dev+build.7; do
    harn_source_version_at_or_after_tag "${exact}" "v${exact}"
done
for different in 0.10.84-dev 0.10.85-dev.1 0.10.85-rc.1 unknown; do
    if harn_source_version_at_or_after_tag "${different}" "v0.10.85-dev"; then
        echo "different source version ${different} unexpectedly satisfied an exact development pin" >&2
        exit 1
    fi
done
if harn_source_version_at_or_after_tag unknown unknown; then
    echo "equal malformed versions unexpectedly satisfied a source pin" >&2
    exit 1
fi
for stale in 0.10.83 0.10.84-dev unknown; do
    if harn_source_version_at_or_after_tag "${stale}" "v0.10.84"; then
        echo "source version ${stale} unexpectedly satisfied the nearest release floor" >&2
        exit 1
    fi
done

if harn_binary_matches_version "${mismatched}" "0.10.84"; then
    echo "mismatched installed Harn unexpectedly satisfied the repository pin" >&2
    exit 1
fi
if harn_binary_version "${malformed}" >/dev/null; then
    echo "malformed installed Harn banner unexpectedly parsed as a version" >&2
    exit 1
fi
if harn_normalize_version "latest" >/dev/null; then
    echo "non-semantic repository pin unexpectedly normalized" >&2
    exit 1
fi

# Exercise the real --from-installed process boundary with network and package
# work replaced by narrow fixture adapters. This proves validation happens
# before bytes can reach the bundle, not only in the helper module.
fixture="${tmp_dir}/fixture"
mkdir -p "${fixture}/scripts/lib" "${fixture}/Sources/BurinCore/Resources/pipelines"
cp "${ROOT_DIR}/scripts/fetch-harn.sh" "${fixture}/scripts/fetch-harn.sh"
cp "${ROOT_DIR}/scripts/harn-bundle-layout.sh" "${fixture}/scripts/harn-bundle-layout.sh"
cp "${ROOT_DIR}"/scripts/lib/*.sh "${fixture}/scripts/lib/"
cat > "${fixture}/scripts/lib/harn-release-asset-cache.sh" <<'EOF'
#!/bin/bash
EOF
cat > "${fixture}/scripts/lib/fetch-harn-space.sh" <<'EOF'
#!/bin/bash
fetch_harn_abort_if_no_space() { return 0; }
EOF
cat > "${fixture}/scripts/lib/harn-packages.sh" <<'EOF'
#!/bin/bash
harn_install_locked_packages() { return 0; }
harn_project_locked_package_generation() { return 0; }
EOF
# This fixture proves runtime version admission, not bytecode compilation.
# Keep the real precompiler library and use its owning opt-out instead of
# replacing the library with an incomplete function stub.
printf '0.10.84\n' > "${fixture}/.harn-version"

path_bin="${tmp_dir}/path-bin"
mkdir -p "${path_bin}"
write_path_harn() {
    local version="$1"
    cat > "${path_bin}/harn" <<EOF
#!/bin/bash
case "\$(basename "\$0")" in
  harn-lsp) printf 'harn-lsp ${version}\\n' ;;
  harn-dap) printf 'harn-dap ${version}\\n' ;;
  *) printf 'harn ${version}\\n' ;;
esac
EOF
    chmod +x "${path_bin}/harn"
}

write_path_harn 0.10.84
(cd "${fixture}" && \
    PATH="${path_bin}:${PATH}" \
    BURIN_SKIP_HARN_PRECOMPILE=1 \
    BURIN_HARN_ALLOW_VERSION_ONLY_RUNTIME=1 \
    scripts/fetch-harn.sh --from-installed >/dev/null)
[ "$("${fixture}/Sources/BurinCore/Resources/bin/harn" -V)" = "harn 0.10.84" ]
[ "$(readlink "${fixture}/Sources/BurinCore/Resources/bin/harn-lsp")" = "harn" ]

rm -rf "${fixture}/Sources/BurinCore/Resources/bin"
write_path_harn 0.10.69
if (cd "${fixture}" && \
    PATH="${path_bin}:${PATH}" \
    BURIN_SKIP_HARN_PRECOMPILE=1 \
    BURIN_HARN_ALLOW_VERSION_ONLY_RUNTIME=1 \
    scripts/fetch-harn.sh --from-installed >"${tmp_dir}/mismatch.log" 2>&1); then
    echo "mismatched PATH runtime was copied into the bundle" >&2
    exit 1
fi
[ ! -e "${fixture}/Sources/BurinCore/Resources/bin/harn" ]
grep -qF "found Harn 0.10.69" "${tmp_dir}/mismatch.log"
grep -qF "requires 0.10.84" "${tmp_dir}/mismatch.log"

cat > "${path_bin}/harn" <<'EOF'
#!/bin/bash
printf 'not a Harn version banner\n'
EOF
chmod +x "${path_bin}/harn"
if (cd "${fixture}" && \
    PATH="${path_bin}:${PATH}" \
    BURIN_SKIP_HARN_PRECOMPILE=1 \
    BURIN_HARN_ALLOW_VERSION_ONLY_RUNTIME=1 \
    scripts/fetch-harn.sh --from-installed >"${tmp_dir}/malformed.log" 2>&1); then
    echo "unparseable PATH runtime was copied into the bundle" >&2
    exit 1
fi
[ ! -e "${fixture}/Sources/BurinCore/Resources/bin/harn" ]
grep -qF "could not read a valid 'harn X.Y.Z' version" "${tmp_dir}/malformed.log"

echo "Harn version boundary tests passed"
