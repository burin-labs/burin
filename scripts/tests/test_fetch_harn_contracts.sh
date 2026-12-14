#!/usr/bin/env bash
# Behavioral contracts for runtime acquisition and harnw repair, isolated from CI policy checks.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "${ROOT_DIR}"

# Fixtures own runtime selection and acquisition; ambient worktree overrides must not select a real binary.
while IFS= read -r variable; do
  case "${variable}" in
    BURIN_HARN_*|HARN_*|BURIN_SKIP_HARN_PRECOMPILE) unset "${variable}" ;;
  esac
done < <(compgen -e)

# Fixture installs default to hosted behavior, regardless of the machine that
# runs this suite. Individual persistent-cache cases opt into self-hosted mode.
export RUNNER_ENVIRONMENT=github-hosted

copy_fetch_harn_fixture_scripts() {
  local temp_root="$1"

  mkdir -p "${temp_root}/scripts/lib"
  cp "${FETCH_HARN_TEST_SCRIPT_SOURCE:-scripts/fetch-harn.sh}" "${temp_root}/scripts/fetch-harn.sh"
  cp scripts/harn-bundle-layout.sh "${temp_root}/scripts/harn-bundle-layout.sh"
  cp scripts/ci-resource-limits.sh scripts/ci-policy.toml "${temp_root}/scripts/"
  # Include transitive fetch dependencies without another manual import list.
  cp scripts/lib/*.sh "${temp_root}/scripts/lib/"
  cp scripts/lib/harn-candidate-manifest.py "${temp_root}/scripts/lib/"
  # Runtime acquisition fixtures do not materialize package generations.
  # Package-owner behavior has its own suite; refusal propagation is exercised below.
  cat > "${temp_root}/scripts/lib/harn-packages.sh" <<'EOF'
harn_install_locked_packages() { :; }
harn_project_locked_package_generation() { :; }
EOF
  chmod +x "${temp_root}/scripts/fetch-harn.sh"
}

test_fetch_harn_preserves_package_refusals_and_checkout_scope() {
  local temp_root result phase
  temp_root="$(mktemp -d "${TMPDIR:-/tmp}/burin-fetch-package-status.XXXXXX")"
  trap 'rm -rf "${temp_root}"' RETURN
  copy_fetch_harn_fixture_scripts "${temp_root}"
  mkdir -p "${temp_root}/Sources/BurinCore/Resources/bin" "${temp_root}/caller"
  printf 'v0.8.60\n' > "${temp_root}/.harn-version"
  cat > "${temp_root}/Sources/BurinCore/Resources/bin/harn" <<'EOF'
#!/usr/bin/env bash
printf '%s 0.8.60\n' "$(basename "$0")"
EOF
  chmod +x "${temp_root}/Sources/BurinCore/Resources/bin/harn"
  ln -s harn "${temp_root}/Sources/BurinCore/Resources/bin/harn-dap"
  ln -s harn "${temp_root}/Sources/BurinCore/Resources/bin/harn-lsp"
  (
    cd "${temp_root}"
    . ./scripts/lib/harn-release-artifact.sh
    harn_release_receipt_write_verified Sources/BurinCore/Resources/bin/harn \
      v0.8.60 test-target aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
  )
  cat > "${temp_root}/scripts/lib/harn-packages.sh" <<'EOF'
harn_install_locked_packages() {
  printf 'install\n' >> "${FETCH_PACKAGE_EFFECTS}"
  [ "$PWD" = "$1" ] || return 41
  [ "$2" = "$1/Sources/BurinCore/Resources/bin/harn" ] || return 42
  return "${FETCH_INSTALL_STATUS:-0}"
}
harn_project_locked_package_generation() {
  printf 'project\n' >> "${FETCH_PACKAGE_EFFECTS}"
  return "${FETCH_PROJECT_STATUS:-0}"
}
EOF
  # A known successful install through the actual CLI before refusal controls.
  (
    cd "${temp_root}"
    FETCH_PACKAGE_EFFECTS="${temp_root}/effects" BURIN_SKIP_HARN_PRECOMPILE=1 \
      "${temp_root}/scripts/fetch-harn.sh" --packages-only > "${temp_root}/scope.out" 2>&1
  )
  [ "$(cat "${temp_root}/effects")" = "$(printf 'install\nproject')" ]
  # The fast path reaches the EXIT finalizer, whose conditional disables errexit
  # inside package functions. Each owner's refusal must survive that boundary.
  for phase in install project; do
    : > "${temp_root}/effects"
    result=0
    (
      cd "${temp_root}"
      FETCH_PACKAGE_EFFECTS="${temp_root}/effects" \
        FETCH_INSTALL_STATUS="$([ "$phase" = install ] && echo 37 || echo 0)" \
        FETCH_PROJECT_STATUS="$([ "$phase" = project ] && echo 38 || echo 0)" \
        BURIN_SKIP_HARN_PRECOMPILE=1 ./scripts/fetch-harn.sh
    ) > "${temp_root}/${phase}.out" 2>&1 || result=$?
    if [ "$phase" = install ]; then
      if [ "$result" -ne 37 ] || [ "$(cat "${temp_root}/effects")" != install ]; then
        printf 'install refusal lost: status=%s\n' "$result" >&2
        cat "${temp_root}/${phase}.out" >&2
        return 1
      fi
    else
      if [ "$result" -ne 38 ] || [ "$(cat "${temp_root}/effects")" != "$(printf 'install\nproject')" ]; then
        printf 'projection refusal lost: status=%s\n' "$result" >&2
        cat "${temp_root}/${phase}.out" >&2
        return 1
      fi
    fi
  done
  : > "${temp_root}/effects"
  (
    cd "${temp_root}/caller"
    FETCH_PACKAGE_EFFECTS="${temp_root}/effects" BURIN_SKIP_HARN_PRECOMPILE=1 \
      "${temp_root}/scripts/fetch-harn.sh" --packages-only > "${temp_root}/scope.out" 2>&1
  )
  [ "$(cat "${temp_root}/effects")" = "$(printf 'install\nproject')" ]
  [ ! -e "${temp_root}/caller/Sources" ]
  # A declared package contract without a published generation must refuse.
  printf '[package]\nname = "fixture"\nversion = "0.1.0"\n' > "${temp_root}/harn.toml"
  printf 'version = 5\n' > "${temp_root}/harn.lock"
  cp scripts/lib/harn-packages.sh "${temp_root}/scripts/lib/harn-packages.sh"
  result=0
  (
    cd "${temp_root}"
    BURIN_SKIP_HARN_PRECOMPILE=1 ./scripts/fetch-harn.sh
  ) > "${temp_root}/generation.out" 2>&1 || result=$?
  [ "$result" -ne 0 ] && grep -q 'No frozen Harn install has run' "${temp_root}/generation.out"
}

test_fetch_harn_fast_path() {
  local status=0
  # The synthetic bundle must not inherit the runner's runtime opt-out.
  local BURIN_HARN_BINARY= BURIN_HARN_ALLOW_VERSION_ONLY_RUNTIME=
  local temp_root
  temp_root="$(mktemp -d "${TMPDIR:-/tmp}/burin-fetch-harn-fast-path.XXXXXX")"
  trap 'rm -rf "${temp_root}"' RETURN

  mkdir -p "${temp_root}/scripts" "${temp_root}/fake-bin" "${temp_root}/Sources/BurinCore/Resources/bin"
  copy_fetch_harn_fixture_scripts "${temp_root}"
  printf 'v0.8.60\n' > "${temp_root}/.harn-version"
  cat > "${temp_root}/Sources/BurinCore/Resources/bin/harn" <<'EOF'
#!/usr/bin/env bash
if [ -n "${TEST_HARN_INVOCATION_LOG:-}" ]; then
  printf '%s\n' "${1:-<none>}" >> "${TEST_HARN_INVOCATION_LOG}"
fi
case "${1:-}" in
  --version|-V)
    printf '%s 0.8.60\n' "$(basename "$0")"
    ;;
  *)
    printf 'fake harn\n'
    ;;
esac
EOF
  chmod +x "${temp_root}/Sources/BurinCore/Resources/bin/harn"
  for bin in harn-dap harn-lsp; do
    ln -s harn "${temp_root}/Sources/BurinCore/Resources/bin/${bin}"
  done
  (
    cd "${temp_root}"
    . ./scripts/lib/harn-release-artifact.sh
    harn_release_receipt_write_verified \
      Sources/BurinCore/Resources/bin/harn \
      v0.8.60 \
      test-target \
      aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
  )
  printf '%s\n' '1b542bc4fe907d8e672f752d46936217ec84f2ed' > \
    "${temp_root}/Sources/BurinCore/Resources/bin/.harn-source-revision"
  cat > "${temp_root}/fake-bin/du" <<'EOF'
#!/usr/bin/env bash
# Simulate a valid source-built runtime above the release packaging ceiling.
printf '300000\t%s\n' "${2:-${1:-.}}"
EOF
  chmod +x "${temp_root}/fake-bin/du"

  (
    cd "${temp_root}"
    PATH="${temp_root}/fake-bin:${PATH}" ./scripts/fetch-harn.sh > fast-path.out
  )
  if ! grep -q 'already installed' "${temp_root}/fast-path.out"; then
    echo "::error::fetch-harn fast path did not skip a matching installed binary." >&2
    status=1
  fi
  if [ -e "${temp_root}/Sources/BurinCore/Resources/bin/.harn-source-revision" ]; then
    echo "::error::verified release cache hit retained conflicting source-revision provenance." >&2
    status=1
  fi

  # The release-only action passes its tag explicitly even in source-pinned
  # checkouts. Its opt-out must never trigger a source build or claim that SHA.
  printf '%s\n' '1b542bc4fe907d8e672f752d46936217ec84f2ed' > "${temp_root}/.harn-revision"
  (
    cd "${temp_root}"
    PATH="${temp_root}/fake-bin:${PATH}" BURIN_HARN_ALLOW_VERSION_ONLY_RUNTIME=1 \
      BURIN_HARN_FETCH_ALLOW_BUILD=0 ./scripts/fetch-harn.sh "$(tr -d '[:space:]' < .harn-version)" > release-only.out
  )
  grep -q 'already installed' "${temp_root}/release-only.out"
  [ ! -e "${temp_root}/Sources/BurinCore/Resources/bin/.harn-source-revision" ]
  rm "${temp_root}/.harn-revision"

  # A successful install without an active generation is a broken projection.
  # The normal entry point reaches installation from an EXIT trap's conditional
  # call, where errexit cannot carry a nested function's failure for it.
  cp scripts/lib/harn-packages.sh "${temp_root}/scripts/lib/harn-packages.sh"
  printf '[package]\nname = "fixture"\nversion = "0.1.0"\n' > "${temp_root}/harn.toml"
  printf 'version = 5\n' > "${temp_root}/harn.lock"
  mkdir -p "${temp_root}/.harn"
  local projection_status=0
  (
    cd "${temp_root}"
    PATH="${temp_root}/fake-bin:${PATH}" ./scripts/fetch-harn.sh > projection-failure.out 2>&1
  ) || projection_status=$?
  if [ "${projection_status}" -eq 0 ] || ! grep -q 'did not publish an active package generation' "${temp_root}/projection-failure.out"; then
    echo "::error::normal runtime fetch must report its reached package-projection failure." >&2
    status=1
  fi
  rm -f "${temp_root}/harn.toml" "${temp_root}/harn.lock"
  rmdir "${temp_root}/.harn"

  # Restored release caches must match their install receipt before execution.
  # A same-version binary must not execute even for a version/layout probe when
  # its file identity no longer matches the receipt and its digest is wrong.
  # This is an accidental-substitution check, not a hostile-cache trust boundary.
  printf '\n# tampered after cache restore\n' >> \
    "${temp_root}/Sources/BurinCore/Resources/bin/harn"
  cat > "${temp_root}/fake-bin/curl" <<'EOF'
#!/usr/bin/env bash
exit 22
EOF
  cat > "${temp_root}/fake-bin/sleep" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
  chmod +x "${temp_root}/fake-bin/curl" "${temp_root}/fake-bin/sleep"
  : > "${temp_root}/harn-invocations.log"
  if (
    cd "${temp_root}"
    PATH="${temp_root}/fake-bin:${PATH}" \
      TEST_HARN_INVOCATION_LOG="${temp_root}/harn-invocations.log" \
      ./scripts/fetch-harn.sh > tampered-cache.out 2>&1
  ); then
    echo "::error::fetch-harn accepted a substituted cached release binary." >&2
    status=1
  fi
  if [ -s "${temp_root}/harn-invocations.log" ]; then
    echo "::error::fetch-harn executed a cached release binary before checking its receipt." >&2
    status=1
  fi
  return "${status}"
}

test_fetch_harn_download_retries_resume_partials() {
  local status=0
  local temp_root
  local asset_sha
  temp_root="$(mktemp -d "${TMPDIR:-/tmp}/burin-fetch-harn-resume.XXXXXX")"
  trap 'rm -rf "${temp_root}"' RETURN

  mkdir -p \
    "${temp_root}/scripts" \
    "${temp_root}/Sources/BurinCore/Resources/bin" \
    "${temp_root}/fake-bin" \
    "${temp_root}/tmp"
  copy_fetch_harn_fixture_scripts "${temp_root}"
  # The shared bump driver writes bare versions; release URLs require tags.
  printf '0.10.2\n' > "${temp_root}/.harn-version"

  if command -v sha256sum >/dev/null 2>&1; then
    asset_sha="$(printf 'prefixsuffix' | sha256sum | awk '{print $1}')"
  else
    asset_sha="$(printf 'prefixsuffix' | shasum -a 256 | awk '{print $1}')"
  fi
  cat > "${temp_root}/manifest.json" <<EOF
{"assets":{"x86_64-unknown-linux-gnu":{"sha256":"${asset_sha}"}}}
EOF

  cat > "${temp_root}/fake-bin/uname" <<'EOF'
#!/usr/bin/env bash
case "${1:-}" in
  "") printf 'Linux\n' ;;
  -s) printf 'Linux\n' ;;
  -m) printf 'x86_64\n' ;;
  *) printf 'Linux\n' ;;
esac
EOF
  cat > "${temp_root}/fake-bin/curl" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
out=""
url=""
resume=0
while [ "$#" -gt 0 ]; do
  case "$1" in
    -o)
      out="$2"
      shift 2
      ;;
    -C)
      if [ "${2:-}" = "-" ]; then
        resume=1
      fi
      shift 2
      ;;
    --config|--connect-timeout|--max-time)
      shift 2
      ;;
    -*)
      shift
      ;;
    *)
      url="$1"
      shift
      ;;
  esac
done
if [ -z "${out}" ] || [ -z "${url}" ]; then
  echo "fake curl missing output or URL" >&2
  exit 2
fi
size_before=0
if [ -f "${out}" ]; then
  size_before="$(wc -c < "${out}" | tr -d '[:space:]')"
fi
case "${url}" in
  https://github.com/burin-labs/harn/releases/download/v0.10.2/release-assets.json)
    printf 'kind=manifest resume=%s size_before=%s\n' "${resume}" "${size_before}" >> "${FETCH_HARN_CURL_LOG}"
    cp "${FETCH_HARN_FAKE_MANIFEST}" "${out}"
    ;;
  https://github.com/burin-labs/harn/releases/download/v0.10.2/harn-x86_64-unknown-linux-gnu.tar.xz)
    printf 'kind=asset resume=%s size_before=%s\n' "${resume}" "${size_before}" >> "${FETCH_HARN_CURL_LOG}"
    attempts=0
    if [ -f "${FETCH_HARN_ASSET_ATTEMPTS}" ]; then
      attempts="$(tr -d '[:space:]' < "${FETCH_HARN_ASSET_ATTEMPTS}")"
    fi
    attempts=$((attempts + 1))
    printf '%s\n' "${attempts}" > "${FETCH_HARN_ASSET_ATTEMPTS}"
    case "${attempts}" in
      1)
        if [ "${resume}" -ne 0 ]; then
          echo "first asset attempt should not resume" >&2
          exit 3
        fi
        printf 'prefix' > "${out}"
        exit 28
        ;;
      2)
        if [ "${resume}" -ne 1 ]; then
          echo "second asset attempt did not resume" >&2
          exit 4
        fi
        if [ "$(cat "${out}")" != "prefix" ]; then
          echo "partial bytes were not preserved" >&2
          exit 5
        fi
        printf 'suffix' >> "${out}"
        ;;
      *)
        echo "unexpected extra asset attempt ${attempts}" >&2
        exit 6
        ;;
    esac
    ;;
  *)
    echo "unexpected fake curl URL: ${url}" >&2
    exit 7
    ;;
esac
EOF
  cat > "${temp_root}/fake-bin/tar" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
case "${1:-}" in
  tzf|tf)
    if [ "$(cat "$2")" != "prefixsuffix" ]; then
      exit 1
    fi
    printf 'harn\n'
    ;;
  xzf|xf)
    if [ "$(cat "$2")" != "prefixsuffix" ] || [ "${3:-}" != "-C" ] || [ -z "${4:-}" ]; then
      exit 1
    fi
    mkdir -p "$4"
    cat > "$4/harn" <<'INNER'
#!/usr/bin/env bash
case "${1:-}" in
  --version|-V)
    printf '%s 0.10.2\n' "$(basename "$0")"
    ;;
  *)
    printf 'fake harn\n'
    ;;
esac
INNER
    chmod +x "$4/harn"
    ;;
  *)
    echo "unexpected fake tar invocation: $*" >&2
    exit 2
    ;;
esac
EOF
  cat > "${temp_root}/fake-bin/harn" <<'EOF'
#!/usr/bin/env bash
case "${1:-}" in
  --version|-V)
    printf '%s 0.0.0\n' "$(basename "$0")"
    ;;
  *)
    printf 'fake path harn\n'
    ;;
esac
EOF
  chmod +x "${temp_root}/fake-bin/"*

  (
    cd "${temp_root}"
    PATH="${temp_root}/fake-bin:${PATH}" \
      GITHUB_TOKEN="super-secret-fetch-token" \
      BURIN_HARN_FETCH_FORCE=1 \
      BURIN_HARN_RELEASE_ASSET_CACHE=0 \
      BURIN_HARN_MANIFEST_DOWNLOAD_ATTEMPTS=1 \
      FETCH_HARN_ASSET_ATTEMPTS="${temp_root}/asset-attempts.log" \
      FETCH_HARN_CURL_LOG="${temp_root}/curl.log" \
      FETCH_HARN_FAKE_MANIFEST="${temp_root}/manifest.json" \
      TMPDIR="${temp_root}/tmp" \
      ./scripts/fetch-harn.sh > fetch.out 2> fetch.err
  )

  if [ "$(grep -c '^kind=asset' "${temp_root}/curl.log")" -ne 2 ]; then
    echo "::error::fetch-harn resume test expected exactly two asset curl attempts." >&2
    status=1
  fi
  if ! grep -q '^kind=asset resume=1 size_before=6$' "${temp_root}/curl.log"; then
    echo "::error::fetch-harn did not resume from the preserved .part file." >&2
    status=1
  fi
  if ! grep -q 'Verified SHA256 (harn-x86_64-unknown-linux-gnu.tar.xz)' "${temp_root}/fetch.out"; then
    echo "::error::fetch-harn resume test did not exercise verified sha256 install path." >&2
    status=1
  fi
  if grep -R 'super-secret-fetch-token' "${temp_root}/curl.log" "${temp_root}/fetch.out" "${temp_root}/fetch.err"; then
    echo "::error::fetch-harn leaked the GitHub token into curl argv or logs." >&2
    status=1
  fi
  if [ "$("${temp_root}/fake-bin/harn" --version)" != "harn 0.0.0" ]; then
    echo "::error::fetch-harn updated a writable PATH harn without BURIN_HARN_FETCH_UPDATE_PATH=1." >&2
    status=1
  fi

  rm -f "${temp_root}/asset-attempts.log" "${temp_root}/curl.log"
  (
    cd "${temp_root}"
    PATH="${temp_root}/fake-bin:${PATH}" \
      GITHUB_TOKEN="super-secret-fetch-token" \
      BURIN_HARN_FETCH_FORCE=1 \
      BURIN_HARN_FETCH_UPDATE_PATH=1 \
      BURIN_HARN_RELEASE_ASSET_CACHE=0 \
      BURIN_HARN_MANIFEST_DOWNLOAD_ATTEMPTS=1 \
      FETCH_HARN_ASSET_ATTEMPTS="${temp_root}/asset-attempts.log" \
      FETCH_HARN_CURL_LOG="${temp_root}/curl.log" \
      FETCH_HARN_FAKE_MANIFEST="${temp_root}/manifest.json" \
      TMPDIR="${temp_root}/tmp" \
      ./scripts/fetch-harn.sh > fetch-opt-in.out 2> fetch-opt-in.err
  )

  if [ "$("${temp_root}/fake-bin/harn" --version)" != "harn 0.10.2" ]; then
    echo "::error::fetch-harn did not update writable PATH harn when BURIN_HARN_FETCH_UPDATE_PATH=1." >&2
    status=1
  fi
  if [ "$(readlink "${temp_root}/fake-bin/harn-dap")" != "harn" ] \
    || [ "$(readlink "${temp_root}/fake-bin/harn-lsp")" != "harn" ]; then
    echo "::error::fetch-harn PATH update did not install the multicall aliases." >&2
    status=1
  fi
  if [ -f "${temp_root}/fake-bin/.harn-source-revision" ]; then
    echo "::error::fetch-harn release PATH update left stale source-revision provenance." >&2
    status=1
  fi
  if ! grep -q "Updated ${temp_root}/fake-bin/harn" "${temp_root}/fetch-opt-in.out"; then
    echo "::error::fetch-harn opt-in PATH update did not report the updated harn path." >&2
    status=1
  fi
  return "${status}"
}

test_fetch_harn_source_revision_fast_path() {
  local status=0
  local temp_root
  local revision
  temp_root="$(mktemp -d "${TMPDIR:-/tmp}/burin-fetch-harn-source-fast-path.XXXXXX")"
  trap 'rm -rf "${temp_root}"' RETURN
  revision="1b542bc4fe907d8e672f752d46936217ec84f2ed"

  mkdir -p "${temp_root}/scripts" "${temp_root}/Sources/BurinCore/Resources/bin"
  copy_fetch_harn_fixture_scripts "${temp_root}"
  printf 'v0.8.60\n' > "${temp_root}/.harn-version"
  printf '%s\n' "${revision}" > "${temp_root}/.harn-revision"
  cat > "${temp_root}/Sources/BurinCore/Resources/bin/harn" <<'EOF'
#!/usr/bin/env bash
case "${1:-}" in
  version)
    printf '%s\n' '{"schemaVersion":2,"ok":true,"data":{"version":"0.8.61-dev","source_revision":"1b542bc4fe907d8e672f752d46936217ec84f2ed"},"error":null,"warnings":[]}'
    ;;
  --version|-V)
    printf '%s 0.8.61-dev\n' "$(basename "$0")"
    ;;
  *)
    printf 'fake harn\n'
    ;;
esac
EOF
  chmod +x "${temp_root}/Sources/BurinCore/Resources/bin/harn"
  for bin in harn-dap harn-lsp; do
    ln -s harn "${temp_root}/Sources/BurinCore/Resources/bin/${bin}"
  done

  (
    cd "${temp_root}"
    ./scripts/fetch-harn.sh > fast-path.out
  )
  if ! grep -q "already installed" "${temp_root}/fast-path.out"; then
    echo "::error::fetch-harn source-revision fast path did not skip a matching installed binary." >&2
    status=1
  fi
  if [ "$(cat "${temp_root}/Sources/BurinCore/Resources/bin/.harn-source-revision")" != "${revision}" ]; then
    echo "::error::source fast path did not project its verified binary identity into the bundle." >&2
    status=1
  fi
  return "${status}"
}

test_fetch_harn_source_revision_installs_pinned_git() {
  local status=0
  local host_os="${1:-Linux}"
  local temp_root
  local revision
  temp_root="$(mktemp -d "${TMPDIR:-/tmp}/burin-fetch-harn-source-install.XXXXXX")"
  trap 'rm -rf "${temp_root}"' RETURN
  revision="1b542bc4fe907d8e672f752d46936217ec84f2ed"

  mkdir -p "${temp_root}/scripts" "${temp_root}/Sources/BurinCore/Resources/bin" "${temp_root}/fake-bin"
  copy_fetch_harn_fixture_scripts "${temp_root}"
  printf 'v0.8.60\n' > "${temp_root}/.harn-version"
  printf '%s\n' "${revision}" > "${temp_root}/.harn-revision"
  cat > "${temp_root}/harn-Cargo.toml" <<'EOF'
[workspace.package]
version = "0.8.61-dev"
EOF
  cat > "${temp_root}/harn-rust-toolchain.toml" <<'EOF'
[toolchain]
channel = "1.95.0"
EOF
  cat > "${temp_root}/Sources/BurinCore/Resources/bin/harn" <<'EOF'
#!/usr/bin/env bash
case "${1:-}" in
  --version|-V)
    printf '%s 0.8.60\n' "$(basename "$0")"
    ;;
  *)
    printf 'fake harn\n'
    ;;
esac
EOF
  chmod +x "${temp_root}/Sources/BurinCore/Resources/bin/harn"
  for bin in harn-dap harn-lsp; do
    ln -s harn "${temp_root}/Sources/BurinCore/Resources/bin/${bin}"
  done
  cat > "${temp_root}/fake-bin/cargo" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
rev=""
root=""
while [ "$#" -gt 0 ]; do
  case "$1" in
    --rev)
      rev="$2"
      shift 2
      ;;
    --root)
      root="$2"
      shift 2
      ;;
    *)
      shift
      ;;
  esac
done
if [ "${rev}" != "${EXPECTED_HARN_REVISION}" ]; then
  echo "wrong --rev: ${rev}" >&2
  exit 1
fi
if [ "${HARN_BUILD_REVISION:-}" != "${EXPECTED_HARN_REVISION}" ]; then
  echo "source build did not embed ${EXPECTED_HARN_REVISION}" >&2
  exit 1
fi
mkdir -p "${root}/bin"
cat > "${root}/bin/harn" <<'INNER'
#!/usr/bin/env bash
case "${1:-}" in
  version)
    printf '{"schemaVersion":2,"ok":true,"data":{"version":"0.8.61-dev","source_revision":"%s"},"error":null,"warnings":[]}\n' "${EXPECTED_HARN_REVISION}"
    ;;
  --version|-V)
    printf '%s 0.8.61-dev\n' "$(basename "$0")"
    ;;
  *)
    printf 'fake harn\n'
    ;;
esac
INNER
chmod +x "${root}/bin/harn"
EOF
  chmod +x "${temp_root}/fake-bin/cargo"
  cat > "${temp_root}/fake-bin/uname" <<'EOF'
#!/usr/bin/env bash
case "${1:-}" in
  -s) printf '%s\n' "${FETCH_HARN_TEST_HOST_OS:-Linux}" ;;
  -m) printf 'x86_64\n' ;;
  *) printf '%s\n' "${FETCH_HARN_TEST_HOST_OS:-Linux}" ;;
esac
EOF
  chmod +x "${temp_root}/fake-bin/uname"
  cat > "${temp_root}/fake-bin/rustup" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$*" >> "${RUSTUP_INVOCATION_LOG}"
case "${1:-}:${3:-}" in
  run:rustc)
    exit 1
    ;;
  toolchain:*)
    [ "${2:-}" = "install" ]
    [ "${3:-}" = "1.95.0" ]
    exit 0
    ;;
  run:cargo)
    [ "${2:-}" = "1.95.0" ]
    shift 3
    exec cargo "$@"
    ;;
esac
echo "unexpected rustup invocation: $*" >&2
exit 1
EOF
  chmod +x "${temp_root}/fake-bin/rustup"

  (
    cd "${temp_root}"
    PATH="${temp_root}/fake-bin:${PATH}" \
      FETCH_HARN_TEST_HOST_OS="${host_os}" \
      BURIN_HARN_FETCH_ALLOW_BUILD="${2:-}" \
      EXPECTED_HARN_REVISION="${revision}" \
      BURIN_HARN_SOURCE_MANIFEST_FILE="${temp_root}/harn-Cargo.toml" \
      BURIN_HARN_SOURCE_TOOLCHAIN_FILE="${temp_root}/harn-rust-toolchain.toml" \
      BURIN_HARN_GIT_INSTALL_ROOT="${temp_root}/install" \
      BURIN_HARN_GIT_TARGET_DIR="${temp_root}/target" \
      RUSTUP_INVOCATION_LOG="${temp_root}/rustup.log" \
      ./scripts/fetch-harn.sh > source-install.out
  )
  if [ "$(tr -d '[:space:]' < "${temp_root}/Sources/BurinCore/Resources/bin/.harn-source-revision")" != "${revision}" ]; then
    echo "::error::fetch-harn did not record the installed Harn source revision." >&2
    status=1
  fi
  if ! grep -q "Done (git source)" "${temp_root}/source-install.out"; then
    echo "::error::fetch-harn source-revision install path did not run." >&2
    status=1
  fi
  if [ "$(cat "${temp_root}/rustup.log")" != $'run 1.95.0 rustc --version\ntoolchain install 1.95.0 --profile minimal --no-self-update\nrun 1.95.0 cargo install --git https://github.com/burin-labs/harn.git --rev 1b542bc4fe907d8e672f752d46936217ec84f2ed harn-cli --locked --force --root '"${temp_root}"$'/install' ]; then
    echo "::error::fetch-harn did not install and select the candidate's declared Rust toolchain." >&2
    status=1
  fi
  return "${status}"
}

test_fetch_harn_macos_source_pin_never_builds_without_explicit_authorization() {
  local temp_root revision
  temp_root="$(mktemp -d "${TMPDIR:-/tmp}/burin-fetch-harn-macos-source-pin.XXXXXX")"
  trap 'rm -rf "${temp_root}"' RETURN
  revision="1b542bc4fe907d8e672f752d46936217ec84f2ed"
  mkdir -p "${temp_root}/fake-bin"
  copy_fetch_harn_fixture_scripts "${temp_root}"
  printf 'v0.8.60\n' > "${temp_root}/.harn-version"
  printf '%s\n' "${revision}" > "${temp_root}/.harn-revision"
  cat > "${temp_root}/source-Cargo.toml" <<'EOF'
[workspace.package]
version = "0.8.60"
EOF
  cat > "${temp_root}/source-rust-toolchain.toml" <<'EOF'
[toolchain]
channel = "1.95.0"
EOF
  cat > "${temp_root}/fake-bin/uname" <<'EOF'
#!/usr/bin/env bash
case "${1:-}" in
  -s) printf 'Darwin\n' ;;
  -m) printf 'arm64\n' ;;
  *) printf 'Darwin\n' ;;
esac
EOF
  cat > "${temp_root}/fake-bin/curl" <<'EOF'
#!/usr/bin/env bash
exit 22
EOF
  cat > "${temp_root}/fake-bin/cargo" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "${FETCH_HARN_CARGO_LOG}"
exit 97
EOF
  cat > "${temp_root}/fake-bin/rustup" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "${FETCH_HARN_RUSTUP_LOG}"
case "${1:-}:${3:-}" in
  run:rustc) exit 1 ;;
  toolchain:*) exit 0 ;;
  run:cargo) shift 3; exec cargo "$@" ;;
esac
exit 98
EOF
  chmod +x "${temp_root}/fake-bin/"*

  if (
    cd "${temp_root}"
    PATH="${temp_root}/fake-bin:${PATH}" \
      BURIN_HARN_SOURCE_MANIFEST_FILE="${temp_root}/source-Cargo.toml" \
      BURIN_HARN_SOURCE_TOOLCHAIN_FILE="${temp_root}/source-rust-toolchain.toml" \
      FETCH_HARN_CARGO_LOG="${temp_root}/cargo.log" \
      FETCH_HARN_RUSTUP_LOG="${temp_root}/rustup.log" \
      ./scripts/fetch-harn.sh > fetch.out 2>&1
  ); then
    echo "::error::Mac accepted an exact source pin without a published candidate prebuilt." >&2
    return 1
  fi
  if ! grep -q 'source builds are disabled for this fetch' "${temp_root}/fetch.out" \
    || ! grep -qF 'gh workflow run build-release-binaries.yml -R burin-labs/harn --ref main -f source_candidate=true' "${temp_root}/fetch.out" \
    || ! grep -q 'BURIN_HARN_FETCH_ALLOW_BUILD=1' "${temp_root}/fetch.out"; then
    echo "::error::Mac source-pin refusal did not name its build policy and remedy." >&2
    cat "${temp_root}/fetch.out" >&2
    return 1
  fi
  if [ -e "${temp_root}/cargo.log" ] || [ -e "${temp_root}/rustup.log" ]; then
    echo "::error::Mac source-pin refusal started Cargo or rustup before finding an attested prebuilt." >&2
    return 1
  fi
}

test_fetch_harn_macos_source_pin_builds_only_when_authorized() {
  ( test_fetch_harn_source_revision_installs_pinned_git Darwin 1 )
}

test_fetch_harn_source_pin_uses_attested_prebuilt() {
  local host_os="$1" host_arch="$2" target="$3" attestation_fields="$4"
  local allow_build="${5:-0}" archive_unavailable="${6:-0}" download_host_down="${7:-0}" fetch_status=0
  local revision archive_sha candidate_sha asset_name
  temp_root="$(mktemp -d "${TMPDIR:-/tmp}/burin-fetch-harn-source-prebuilt.XXXXXX")"
  trap 'rm -rf "${temp_root}"' RETURN
  revision="1b542bc4fe907d8e672f752d46936217ec84f2ed"
  asset_name="harn-${target}.tar.xz"
  mkdir -p "${temp_root}/fake-bin" "${temp_root}/archive"
  copy_fetch_harn_fixture_scripts "${temp_root}"
  printf 'v0.8.60\n' > "${temp_root}/.harn-version"
  printf '%s\n' "${revision}" > "${temp_root}/.harn-revision"
  cat > "${temp_root}/archive/harn" <<'EOF'
#!/usr/bin/env bash
case "$(basename "$0"):${1:-}" in
  harn:version) printf '%s\n' '{"schemaVersion":2,"ok":true,"data":{"version":"0.8.60","source_revision":"1b542bc4fe907d8e672f752d46936217ec84f2ed"},"error":null,"warnings":[]}' ;;
  harn:--version) printf 'harn 0.8.60\n' ;;
  harn-dap:--version) printf 'harn-dap 0.8.60\n' ;;
  harn-lsp:--version) printf 'harn-lsp 0.8.60\n' ;;
  *) printf 'fake harn\n' ;;
esac
EOF
  chmod +x "${temp_root}/archive/harn"
  /usr/bin/tar cJf "${temp_root}/${asset_name}" -C "${temp_root}/archive" harn
  if command -v sha256sum >/dev/null 2>&1; then
    archive_sha="$(sha256sum "${temp_root}/${asset_name}" | awk '{print $1}')"
  else
    archive_sha="$(shasum -a 256 "${temp_root}/${asset_name}" | awk '{print $1}')"
  fi
  cat > "${temp_root}/candidate-manifest.json" <<EOF
{"schemaVersion":"burin-labs.candidate_manifest.v1","repository":"burin-labs/harn","sourceCommit":"${revision}","artifacts":[{"kind":"archive","target":"${target}","file":"${asset_name}","sha256":"${archive_sha}","attestationPredicateType":"https://harnlang.com/attestations/release-archive/v1"${attestation_fields}}]}
EOF
  if command -v sha256sum >/dev/null 2>&1; then
    candidate_sha="$(sha256sum "${temp_root}/candidate-manifest.json" | awk '{print $1}')"
  else
    candidate_sha="$(shasum -a 256 "${temp_root}/candidate-manifest.json" | awk '{print $1}')"
  fi
  cat > "${temp_root}/release-assets.json" <<EOF
{"assets":{"${target}":{"sha256":"${archive_sha}"}}}
EOF
  cat > "${temp_root}/release.json" <<EOF
{"assets":[{"id":101,"name":"candidate-manifest.json","digest":"sha256:${candidate_sha}"},{"id":102,"name":"release-assets.json"},{"id":103,"name":"${asset_name}","digest":"sha256:${archive_sha}"}]}
EOF

  cat > "${temp_root}/fake-bin/uname" <<'EOF'
#!/usr/bin/env bash
case "${1:-}" in
  -s) printf '%s\n' "${FETCH_HARN_TEST_OS}" ;;
  -m) printf '%s\n' "${FETCH_HARN_TEST_ARCH}" ;;
  *) printf '%s\n' "${FETCH_HARN_TEST_OS}" ;;
esac
EOF
  cat > "${temp_root}/fake-bin/curl" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
out=""
url=""
accept=""
while [ "$#" -gt 0 ]; do
  case "$1" in
    -o|--config|--connect-timeout|--max-time) out_or_value="$2"; if [ "$1" = "-o" ]; then out="$2"; fi; shift 2 ;;
    -H) accept="$2"; shift 2 ;;
    -*) shift ;;
    *) url="$1"; shift ;;
  esac
done
case "${url}" in
  https://github.com/burin-labs/harn/releases/download/*)
    if [ "${FETCH_HARN_DOWNLOAD_HOST_DOWN}" = 1 ]; then
      echo "curl: (22) The requested URL returned error: 504" >&2
      exit 22
    fi
    ;;
  https://api.github.com/repos/burin-labs/harn/releases/assets/*)
    if [ "${accept}" != "Accept: application/octet-stream" ]; then
      echo "asset API call without the octet-stream Accept header" >&2
      exit 8
    fi
    printf '%s\n' "${url##*/}" >> "${FETCH_HARN_API_LOG}"
    case "${url##*/}" in
      101) cp "${FETCH_HARN_CANDIDATE_MANIFEST}" "${out}" ;;
      102) cp "${FETCH_HARN_RELEASE_ASSETS}" "${out}" ;;
      103) [ "${FETCH_HARN_ARCHIVE_UNAVAILABLE}" != 1 ] || exit 22; cp "${FETCH_HARN_ARCHIVE}" "${out}" ;;
      *) exit 22 ;;
    esac
    exit 0
    ;;
esac
case "${url}" in
  https://api.github.com/repos/burin-labs/harn/releases/tags/v0.8.60)
    cat "${FETCH_HARN_RELEASE_JSON}"
    ;;
  https://github.com/burin-labs/harn/releases/download/v0.8.60/candidate-manifest.json)
    cp "${FETCH_HARN_CANDIDATE_MANIFEST}" "${out}"
    ;;
  https://github.com/burin-labs/harn/releases/download/v0.8.60/release-assets.json)
    cp "${FETCH_HARN_RELEASE_ASSETS}" "${out}"
    ;;
  "https://github.com/burin-labs/harn/releases/download/v0.8.60/${FETCH_HARN_ASSET}")
    if [ "${FETCH_HARN_ARCHIVE_UNAVAILABLE}" = 1 ]; then
      printf 'archive download reached\n' >> "${FETCH_HARN_DOWNLOAD_LOG}"
      exit 22
    fi
    cp "${FETCH_HARN_ARCHIVE}" "${out}"
    ;;
  *) echo "unexpected fake curl URL: ${url}" >&2; exit 9 ;;
esac
EOF
  cat > "${temp_root}/fake-bin/codesign" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
  cat > "${temp_root}/fake-bin/xattr" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
  cat > "${temp_root}/fake-bin/cargo" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "${FETCH_HARN_CARGO_LOG}"
exit 97
EOF
  cat > "${temp_root}/fake-bin/sleep" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
  chmod +x "${temp_root}/fake-bin/"*

  (
    cd "${temp_root}"
    PATH="${temp_root}/fake-bin:${PATH}" \
      FETCH_HARN_TEST_OS="${host_os}" \
      FETCH_HARN_TEST_ARCH="${host_arch}" \
      FETCH_HARN_ASSET="${asset_name}" \
      FETCH_HARN_RELEASE_JSON="${temp_root}/release.json" \
      FETCH_HARN_CANDIDATE_MANIFEST="${temp_root}/candidate-manifest.json" \
      FETCH_HARN_RELEASE_ASSETS="${temp_root}/release-assets.json" \
      FETCH_HARN_ARCHIVE="${temp_root}/${asset_name}" \
      FETCH_HARN_CARGO_LOG="${temp_root}/cargo.log" \
      FETCH_HARN_ARCHIVE_UNAVAILABLE="${archive_unavailable}" \
      FETCH_HARN_DOWNLOAD_LOG="${temp_root}/download.log" \
      FETCH_HARN_DOWNLOAD_HOST_DOWN="${download_host_down}" \
      FETCH_HARN_API_LOG="${temp_root}/api.log" \
      BURIN_HARN_FETCH_ALLOW_BUILD="${allow_build}" \
      BURIN_HARN_RELEASE_ASSET_CACHE=0 \
      BURIN_HARN_FETCH_FORCE=1 \
      BURIN_SKIP_HARN_PRECOMPILE=1 \
      BURIN_HARN_MANIFEST_DOWNLOAD_ATTEMPTS=1 \
      BURIN_HARN_MANIFEST_DOWNLOAD_DELAY_SECONDS=1 \
      ./scripts/fetch-harn.sh > fetch.out 2>&1
  ) || fetch_status=$?
  if [ "${archive_unavailable}" = 1 ]; then
    if [ "${fetch_status}" -ne 1 ] || [ ! -s "${temp_root}/download.log" ] \
      || [ -e "${temp_root}/cargo.log" ] \
      || [ -e "${temp_root}/Sources/BurinCore/Resources/bin/harn" ] \
      || ! grep -q "Release asset ${asset_name} for .* could not be downloaded" "${temp_root}/fetch.out"; then
      echo "::error::failed exact-source archive download did not name the missing asset (status ${fetch_status})." >&2
      cat "${temp_root}/fetch.out" >&2
      return 1
    fi
    return 0
  fi
  if [ "${fetch_status}" -ne 0 ]; then
    echo "::error::${host_os} did not install the prebuilt Harn archive attested for its exact source pin." >&2
    cat "${temp_root}/fetch.out" >&2
    return 1
  fi
  if [ "$(tr -d '[:space:]' < "${temp_root}/Sources/BurinCore/Resources/bin/.harn-source-revision")" != "${revision}" ]; then
    echo "::error::${host_os} prebuilt install did not preserve the attested Harn source revision." >&2
    return 1
  fi
  if [ -e "${temp_root}/cargo.log" ] || ! grep -q "Verified SHA256 (${asset_name})" "${temp_root}/fetch.out"; then
    echo "::error::${host_os} source pin did not use the checksum-verified published archive exclusively." >&2
    return 1
  fi
  if [ "${download_host_down}" = 1 ] && [ "$(tr '\n' ' ' < "${temp_root}/api.log" 2>/dev/null)" != "101 102 103 " ]; then
    echo "::error::a releases/download outage did not move the manifests and archive to the release asset API." >&2
    cat "${temp_root}/fetch.out" >&2
    return 1
  fi
  if [ "${download_host_down}" = 0 ] && [ -e "${temp_root}/api.log" ]; then
    echo "::error::a healthy releases/download host still went through the release asset API." >&2
    return 1
  fi
}

test_fetch_harn_macos_source_pin_uses_matching_published_prebuilt() {
  test_fetch_harn_source_pin_uses_attested_prebuilt \
    Darwin arm64 aarch64-apple-darwin ',"signingStatus":"signed","notarizationStatus":"notarized"'
}

test_fetch_harn_linux_source_pin_uses_matching_published_prebuilt_without_code_signing() {
  test_fetch_harn_source_pin_uses_attested_prebuilt Linux x86_64 x86_64-unknown-linux-gnu ''
  test_fetch_harn_source_pin_uses_attested_prebuilt Linux x86_64 x86_64-unknown-linux-gnu '' 1
}

test_fetch_harn_source_pin_cannot_fall_back_to_version_only_after_download_failure() {
  test_fetch_harn_source_pin_uses_attested_prebuilt Linux x86_64 x86_64-unknown-linux-gnu '' 1 1
}

# releases/download answers 504 for every asset while the release asset API
# answers 200: the install still completes with every digest check.
test_fetch_harn_source_pin_survives_a_release_download_outage() {
  test_fetch_harn_source_pin_uses_attested_prebuilt Linux x86_64 x86_64-unknown-linux-gnu '' 0 0 1
}

# Drive the real fetch through Harn's Actions-hosted source candidate for an
# unreleased main commit. The release tag attests a different commit, so only
# the candidate transport can satisfy the pin. Each refusal control corrupts
# one piece of evidence and must leave Cargo unstarted.
test_fetch_harn_source_pin_uses_actions_candidate() {
  local variant="$1"
  local host_os="${2:-Darwin}" host_arch="${3:-arm64}"
  local target="${4:-aarch64-apple-darwin}" allow_build="${5:-0}"
  local temp_root revision asset_name archive_sha manifest_attestation reported_version
  temp_root="$(mktemp -d "${TMPDIR:-/tmp}/burin-fetch-harn-actions-candidate.XXXXXX")"
  trap 'rm -rf "${temp_root}"; trap - RETURN' RETURN
  revision="2c642bc4fe907d8e672f752d46936217ec84f2ed"
  asset_name="harn-${target}.tar.xz"
  mkdir -p "${temp_root}/fake-bin" "${temp_root}/archive" "${temp_root}/manifest-artifact" "${temp_root}/archive-artifact" "${temp_root}/tmp"
  copy_fetch_harn_fixture_scripts "${temp_root}"
  printf 'v0.8.60\n' > "${temp_root}/.harn-version"
  printf '%s\n' "${revision}" > "${temp_root}/.harn-revision"
  reported_version=0.8.60
  if [ "${variant}" = uppercase ]; then
    printf '%s\n' "${revision}" | tr '[:lower:]' '[:upper:]' > "${temp_root}/.harn-revision"
  fi
  [ "${variant}" = prerelease ] && reported_version=0.8.61-dev
  [ "${variant}" = below_tag ] && reported_version=0.8.59
  local embedded_revision="\"${revision}\""
  [ "${variant}" = null_identity ] && embedded_revision=null
  cat > "${temp_root}/archive/harn" <<EOF
#!/usr/bin/env bash
printf 'execute\n' >> "${temp_root}/candidate-executions"
case "\$(basename "\$0"):\${1:-}" in
  harn:version) printf '%s\n' '{"schemaVersion":2,"ok":true,"data":{"version":"${reported_version}","source_revision":${embedded_revision}},"error":null,"warnings":[]}' ;;
  harn:--version) printf 'harn ${reported_version}\n' ;;
  harn-dap:--version) printf 'harn-dap ${reported_version}\n' ;;
  harn-lsp:--version) printf 'harn-lsp ${reported_version}\n' ;;
  *) printf 'fake harn\n' ;;
esac
EOF
  chmod +x "${temp_root}/archive/harn"
  /usr/bin/tar cJf "${temp_root}/archive-artifact/${asset_name}" -C "${temp_root}/archive" harn
  archive_sha="$(shasum -a 256 "${temp_root}/archive-artifact/${asset_name}" | awk '{print $1}')"
  manifest_attestation=',"signingStatus":"signed","notarizationStatus":"notarized"'
  case "${target}" in *-apple-darwin) ;; *) manifest_attestation="" ;; esac
  local manifest_revision="${revision}"
  local manifest_target="${target}"
  case "${variant}" in
    unsigned) manifest_attestation=',"signingStatus":"unsigned","notarizationStatus":"not_notarized"' ;;
    unnotarized) manifest_attestation=',"signingStatus":"signed","notarizationStatus":"not_notarized"' ;;
    wrong_target) manifest_target="x86_64-apple-darwin" ;;
    wrong_source) manifest_revision="1b542bc4fe907d8e672f752d46936217ec84f2ed" ;;
  esac
  # A failed-jobs rerun observes attempt 2 while the carried-forward manifest names attempt 1.
  local manifest_run=4242 manifest_attempt=1 producer_attempt=1
  case "${variant}" in
    rehearsal_rerun_accepted) producer_attempt=2 ;;
    rehearsal_rebuilt_*|rehearsal_duplicate_qualified_*|rehearsal_unmeasured_*)
      producer_attempt=2; manifest_attempt=2 ;;
    rehearsal_foreign_manifest) manifest_run=4243 ;;
    rehearsal_future_manifest) manifest_attempt=2 ;;
  esac
  cat > "${temp_root}/manifest-artifact/candidate-manifest.json" <<EOF
{"schemaVersion":"burin-labs.candidate_manifest.v1","repository":"burin-labs/harn","sourceCommit":"${manifest_revision}","runId":"${manifest_run}","runAttempt":"${manifest_attempt}","artifacts":[{"kind":"archive","target":"${manifest_target}","file":"${asset_name}","sha256":"${archive_sha}","attestationPredicateType":"https://harnlang.com/attestations/release-archive/v1"${manifest_attestation}}]}
EOF
  if [ "${variant}" = altered_archive ]; then
    printf 'tampered' >> "${temp_root}/archive-artifact/${asset_name}"
  fi
  (cd "${temp_root}/manifest-artifact" && zip -q "${temp_root}/manifest.zip" candidate-manifest.json)
  (cd "${temp_root}/archive-artifact" && zip -q "${temp_root}/archive.zip" "${asset_name}")
  local manifest_zip_sha archive_zip_sha archive_expired=false head_branch=main
  manifest_zip_sha="$(shasum -a 256 "${temp_root}/manifest.zip" | awk '{print $1}')"
  archive_zip_sha="$(shasum -a 256 "${temp_root}/archive.zip" | awk '{print $1}')"
  case "${variant}" in
    expired) archive_expired=true ;;
    topic_branch) head_branch=topic ;;
  esac
  cat > "${temp_root}/runs.json" <<EOF
{"workflow_runs":[{"id":4242,"head_sha":"${revision}","head_branch":"${head_branch}","head_repository":{"full_name":"burin-labs/harn"},"path":".github/workflows/build-release-binaries.yml","conclusion":"success"}]}
EOF
  cat > "${temp_root}/artifacts.json" <<EOF
{"total_count":2,"artifacts":[{"id":11,"name":"candidate-manifest-${revision}","expired":false,"size_in_bytes":400,"digest":"sha256:${manifest_zip_sha}"},{"id":12,"name":"harn-${target}","expired":${archive_expired},"size_in_bytes":400,"digest":"sha256:${archive_zip_sha}"}]}
EOF
  local rehearsal_run="" rehearsal_attempt=""
  if [[ "${variant}" == rehearsal_* ]]; then
    rehearsal_run=4242
    rehearsal_attempt="${producer_attempt}"
    [ "${variant}" = rehearsal_wrong_run ] && rehearsal_run=4243
    [ "${variant}" = rehearsal_wrong_attempt ] && rehearsal_attempt=2
    [ "${variant}" = rehearsal_ordinary ] && rehearsal_run="" && rehearsal_attempt=""
    cat > "${temp_root}/run.json" <<EOF
{"id":4242,"run_attempt":${producer_attempt},"head_sha":"${revision}","head_branch":"main","event":"push","repository":{"full_name":"burin-labs/harn","id":123},"head_repository":{"full_name":"burin-labs/harn","id":123},"path":".github/workflows/build-release-binaries.yml","status":"in_progress","conclusion":null}
EOF
    case "${variant}" in
      rehearsal_after_consumer_failure|rehearsal_failed_target)
        jq '.status="completed" | .conclusion="failure"' "${temp_root}/run.json" > "${temp_root}/changed-run.json"
        mv "${temp_root}/changed-run.json" "${temp_root}/run.json" ;;
      rehearsal_cancelled_producer)
        jq '.status="completed" | .conclusion="cancelled"' "${temp_root}/run.json" > "${temp_root}/changed-run.json"
        mv "${temp_root}/changed-run.json" "${temp_root}/run.json" ;;
    esac
    printf '{"workflow_runs":[%s]}\n' "$(cat "${temp_root}/run.json")" > "${temp_root}/runs.json"
    jq --arg sha "${revision}" '.artifacts |= map(. + {created_at:"2026-10-18T12:00:01Z", workflow_run:{id:4242,head_sha:$sha,repository_id:123,head_repository_id:123}})' \
      "${temp_root}/artifacts.json" > "${temp_root}/rehearsal-artifacts.json"
    mv "${temp_root}/rehearsal-artifacts.json" "${temp_root}/artifacts.json"
    if [ "${variant}" = rehearsal_clock_disagrees ]; then
      jq '.artifacts |= map(.created_at="2026-10-18T13:00:01Z")' \
        "${temp_root}/artifacts.json" > "${temp_root}/rehearsal-artifacts.json"
      mv "${temp_root}/rehearsal-artifacts.json" "${temp_root}/artifacts.json"
    fi
    if [ "${variant}" = rehearsal_merge_group ]; then
      jq '.event="merge_group" | .head_branch="gh-readonly-queue/main/pr-42"' \
        "${temp_root}/run.json" > "${temp_root}/changed-run.json"
      mv "${temp_root}/changed-run.json" "${temp_root}/run.json"
    fi
    jq -n --arg sha "${revision}" --arg target "${target}" --arg variant "${variant}" \
      --argjson attempt "${producer_attempt}" '
      {total_count:(if $variant == "rehearsal_partial" then 3 else 2 end),jobs:
        [ {name:("Build " + $target),upload:"Upload candidate archive (unix)"},
          {name:"Assemble candidate manifest",upload:"Upload candidate manifest"} ] |
        to_entries | map({id:(.key+1),run_id:4242,run_attempt:$attempt,head_sha:$sha,
          name:.value.name,status:"completed",
          conclusion:(if $variant == "rehearsal_failed_target" and .key == 0 then "failure" else "success" end),
          steps:[{name:.value.upload,status:"completed",conclusion:"success",number:1,
            started_at:"2026-10-18T12:00:00Z",completed_at:"2026-10-18T12:00:02Z"}]})}' \
      > "${temp_root}/jobs.json"
  fi
  case "${variant}" in
    rehearsal_rebuilt_*|rehearsal_duplicate_qualified_*|rehearsal_unmeasured_*)
      mkdir -p "${temp_root}/old-archive" "${temp_root}/old-manifest"
      cp "${temp_root}/archive-artifact/${asset_name}" "${temp_root}/old-archive/${asset_name}"
      case "${variant}" in
        rehearsal_rebuilt_same_bytes|rehearsal_duplicate_qualified_*) ;;
        *)
          mkdir -p "${temp_root}/old-binary"
          cp "${temp_root}/archive/harn" "${temp_root}/old-binary/harn"
          printf '\n# older-build\n' >> "${temp_root}/old-binary/harn"
          /usr/bin/tar cJf "${temp_root}/old-archive/${asset_name}" -C "${temp_root}/old-binary" harn
          ;;
      esac
      local old_sha old_zip_sha old_manifest_zip_sha
      old_sha="$(shasum -a 256 "${temp_root}/old-archive/${asset_name}" | awk '{print $1}')"
      printf '%s\n' "${old_sha}" > "${temp_root}/old-payload-sha"
      jq --arg sha "${old_sha}" '.runAttempt="1" | .artifacts[0].sha256=$sha' \
        "${temp_root}/manifest-artifact/candidate-manifest.json" > "${temp_root}/old-manifest/candidate-manifest.json"
      if [ "${variant}" = rehearsal_duplicate_qualified_manifest ]; then
        cp "${temp_root}/manifest-artifact/candidate-manifest.json" "${temp_root}/old-manifest/candidate-manifest.json"
      fi
      (cd "${temp_root}/old-archive" && zip -q "${temp_root}/old-archive.zip" "${asset_name}")
      (cd "${temp_root}/old-manifest" && zip -q "${temp_root}/old-manifest.zip" candidate-manifest.json)
      old_zip_sha="$(shasum -a 256 "${temp_root}/old-archive.zip" | awk '{print $1}')"
      old_manifest_zip_sha="$(shasum -a 256 "${temp_root}/old-manifest.zip" | awk '{print $1}')"
      # Old uploads look current by the runner clock; current uploads fall outside it.
      jq --arg archive "${old_zip_sha}" --arg manifest "${old_manifest_zip_sha}" --arg variant "${variant}" '
        .artifacts |= map(.created_at="2026-10-18T13:00:01Z") |
        .artifacts += (if $variant == "rehearsal_duplicate_qualified_archive" then [] else
          [.artifacts[0] + {id:13,digest:("sha256:"+$manifest),created_at:"2026-10-18T12:00:01Z"}] end) |
        .artifacts += (if $variant == "rehearsal_duplicate_qualified_manifest" then [] else
          [.artifacts[1] + {id:14,digest:("sha256:"+$archive),created_at:"2026-10-18T12:00:01Z"}] end) |
        .total_count=(.artifacts|length)' "${temp_root}/artifacts.json" > "${temp_root}/changed-artifacts.json"
      mv "${temp_root}/changed-artifacts.json" "${temp_root}/artifacts.json"
      ;;
  esac
  case "${variant}" in
    fallback_api_failure|fallback_bad_manifest|fallback_bad_manifest_zip|fallback_bad_archive)
      mkdir -p "${temp_root}/bad-manifest" "${temp_root}/bad-archive"
      printf '{"invalid":"manifest"}\n' > "${temp_root}/bad-manifest/candidate-manifest.json"
      (cd "${temp_root}/bad-manifest" && zip -q "${temp_root}/bad-manifest.zip" candidate-manifest.json)
      cp "${temp_root}/archive-artifact/${asset_name}" "${temp_root}/bad-archive/${asset_name}"
      printf 'tampered' >> "${temp_root}/bad-archive/${asset_name}"
      (cd "${temp_root}/bad-archive" && zip -q "${temp_root}/bad-archive.zip" "${asset_name}")
      local bad_manifest_sha bad_archive_sha
      bad_manifest_sha="$(shasum -a 256 "${temp_root}/bad-manifest.zip" | awk '{print $1}')"
      bad_archive_sha="${archive_zip_sha}"
      [ "${variant}" = fallback_bad_manifest_zip ] && bad_manifest_sha="${manifest_zip_sha}"
      if [ "${variant}" = fallback_bad_archive ]; then
        bad_manifest_sha="${manifest_zip_sha}"
        bad_archive_sha="$(shasum -a 256 "${temp_root}/bad-archive.zip" | awk '{print $1}')"
      fi
      cat > "${temp_root}/bad-artifacts.json" <<EOF
{"total_count":2,"artifacts":[{"id":13,"name":"candidate-manifest-${revision}","expired":false,"size_in_bytes":400,"digest":"sha256:${bad_manifest_sha}"},{"id":14,"name":"harn-${target}","expired":false,"size_in_bytes":400,"digest":"sha256:${bad_archive_sha}"}]}
EOF
      cat > "${temp_root}/runs.json" <<EOF
{"workflow_runs":[{"id":4242,"head_sha":"${revision}","head_branch":"main","head_repository":{"full_name":"burin-labs/harn"},"path":".github/workflows/build-release-binaries.yml","conclusion":"success"},{"id":4243,"head_sha":"${revision}","head_branch":"main","head_repository":{"full_name":"burin-labs/harn"},"path":".github/workflows/build-release-binaries.yml","conclusion":"success"}]}
EOF
      ;;
  esac
  cat > "${temp_root}/fake-bin/uname" <<'EOF'
#!/usr/bin/env bash
case "${1:-}" in
  -m) printf '%s\n' "${FETCH_HARN_TEST_HOST_ARCH}" ;;
  *) printf '%s\n' "${FETCH_HARN_TEST_HOST_OS}" ;;
esac
EOF
  cat > "${temp_root}/fake-bin/curl" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
out=""
url=""
authorized=0
while [ "$#" -gt 0 ]; do
  case "$1" in
    --config)
      [ -s "$2" ] || exit 22
      printf '%s\n' "$2" >> "${FETCH_HARN_FIXTURES}/auth-configs"
      authorized=1; shift 2 ;;
    -o) out="$2"; shift 2 ;;
    --connect-timeout|--max-time) shift 2 ;;
    -*) shift ;;
    *) url="$1"; shift ;;
  esac
done
emit() { if [ -n "${out}" ]; then cp "$1" "${out}"; else cat "$1"; fi; }
printf '%s\n' "${url}" >> "${FETCH_HARN_FIXTURES}/candidate-requests"
case "${url}" in
  https://api.github.com/repos/burin-labs/harn/releases/tags/v0.8.60)
    printf '{"assets":[]}\n'
    ;;
  https://api.github.com/repos/burin-labs/harn/actions/*)
    [ "${authorized}" -eq 1 ] || exit 22
    case "${url}" in
      */actions/workflows/build-release-binaries.yml/runs\?head_sha=*) emit "${FETCH_HARN_FIXTURES}/runs.json" ;;
      */actions/runs/4242|*/actions/runs/4243|*/actions/runs/4242/attempts/1|*/actions/runs/4242/attempts/2|*/actions/runs/4243/attempts/1) emit "${FETCH_HARN_FIXTURES}/run.json" ;;
      */attempts/1/jobs\?per_page=100|*/attempts/2/jobs\?per_page=100) emit "${FETCH_HARN_FIXTURES}/jobs.json" ;;
      */actions/runs/4242/artifacts\?per_page=100)
        [ "${FETCH_HARN_CANDIDATE_VARIANT}" != fallback_api_failure ] || exit 22
        if [ -f "${FETCH_HARN_FIXTURES}/bad-artifacts.json" ]; then emit "${FETCH_HARN_FIXTURES}/bad-artifacts.json";
        else emit "${FETCH_HARN_FIXTURES}/artifacts.json"; fi ;;
      */actions/runs/4243/artifacts\?per_page=100) emit "${FETCH_HARN_FIXTURES}/artifacts.json" ;;
      */actions/artifacts/11/zip) emit "${FETCH_HARN_FIXTURES}/manifest.zip" ;;
      */actions/artifacts/12/zip) emit "${FETCH_HARN_FIXTURES}/archive.zip" ;;
      */actions/artifacts/13/zip)
        if [ -f "${FETCH_HARN_FIXTURES}/old-manifest.zip" ]; then emit "${FETCH_HARN_FIXTURES}/old-manifest.zip";
        elif [ "${FETCH_HARN_CANDIDATE_VARIANT}" = fallback_bad_archive ]; then emit "${FETCH_HARN_FIXTURES}/manifest.zip";
        else emit "${FETCH_HARN_FIXTURES}/bad-manifest.zip"; fi ;;
      */actions/artifacts/14/zip)
        [ "${FETCH_HARN_CANDIDATE_VARIANT}" != rehearsal_unmeasured_archive ] || exit 22
        if [ -f "${FETCH_HARN_FIXTURES}/old-archive.zip" ]; then emit "${FETCH_HARN_FIXTURES}/old-archive.zip";
        elif [ "${FETCH_HARN_CANDIDATE_VARIANT}" = fallback_bad_archive ]; then emit "${FETCH_HARN_FIXTURES}/bad-archive.zip";
        else emit "${FETCH_HARN_FIXTURES}/archive.zip"; fi ;;
      *) echo "unexpected fake curl URL: ${url}" >&2; exit 9 ;;
    esac
    ;;
  *) exit 22 ;;
esac
EOF
  cat > "${temp_root}/fake-bin/gh" <<'EOF'
#!/usr/bin/env python3
import hashlib
import json
import os
from pathlib import Path
import sys

root = Path(os.environ['FETCH_HARN_FIXTURES'])
variant = os.environ['FETCH_HARN_CANDIDATE_VARIANT']
revision = (root / '.harn-revision').read_text().strip().lower()
manifest = json.loads((root / 'manifest-artifact/candidate-manifest.json').read_text())
artifact = manifest['artifacts'][0]
source_ref = 'refs/heads/gh-readonly-queue/main/pr-42' if variant == 'rehearsal_merge_group' else 'refs/heads/main'
repository = 'burin-labs/harn'
workflow = '.github/workflows/build-release-binaries.yml'
signer = repository + '/' + workflow + '@' + source_ref
run_uri = 'https://github.com/' + repository + '/actions/runs/4242'
attempt = str(json.loads((root / 'run.json').read_text())['run_attempt'])
assert sys.argv[1:3] == ['attestation', 'verify']
assert sys.argv[4:] == ['--repo', repository, '--signer-workflow', repository + '/' + workflow,
                       '--source-digest', revision, '--source-ref', source_ref,
                       '--predicate-type', 'https://harnlang.com/attestations/release-archive/v1', '--format', 'json']
payload_sha = hashlib.sha256(Path(sys.argv[3]).read_bytes()).hexdigest()
is_old = payload_sha != artifact['sha256']
if is_old:
    assert payload_sha == (root / 'old-payload-sha').read_text().strip()
    attempt = '1'
with (root / 'signature-verifications').open('a') as calls:
    calls.write(json.dumps({'sha256': payload_sha, 'attempt': attempt}) + '\n')
if variant == 'rehearsal_unmeasured_signature' and is_old:
    sys.exit(1)
if variant == 'rehearsal_signature_failure':
    sys.exit(1)
if variant == 'rehearsal_empty_attestation':
    print('[]')
    sys.exit(0)
if variant == 'rehearsal_malformed_attestation':
    print('{')
    sys.exit(0)
certificate = {
    'issuer': 'https://token.actions.githubusercontent.com',
    'sourceRepositoryURI': 'https://github.com/' + repository,
    'sourceRepositoryDigest': revision, 'sourceRepositoryRef': source_ref,
    'buildSignerURI': 'https://github.com/' + signer, 'buildSignerDigest': revision,
    'runInvocationURI': run_uri + '/attempts/' + attempt,
}
predicate = {
    'schemaVersion': 'harn.release_archive_provenance.v1', 'phase': 'candidate',
    'repository': repository, 'sourceCommit': revision, 'target': artifact['target'],
    'archive': artifact['file'], 'sha256': payload_sha,
    'buildPolicy': {'workflow': workflow, 'ref': signer, 'revision': revision},
    'workflow': {'runId': '4242', 'runAttempt': attempt, 'job': 'build', 'url': run_uri},
}
if variant == 'rehearsal_foreign_signature':
    certificate['sourceRepositoryURI'] = 'https://github.com/foreign/harn'
if variant == 'rehearsal_wrong_signed_attempt':
    certificate['runInvocationURI'] = run_uri + '/attempts/2'
if variant == 'rehearsal_wrong_signed_run':
    certificate['runInvocationURI'] = run_uri.replace('4242', '4243') + '/attempts/1'
if variant == 'rehearsal_wrong_signed_source':
    certificate['sourceRepositoryDigest'] = 'a' * 40
if variant == 'rehearsal_wrong_signed_ref':
    certificate['sourceRepositoryRef'] = 'refs/heads/topic'
if variant == 'rehearsal_wrong_signed_target':
    predicate['target'] = 'foreign-target'
if variant == 'rehearsal_wrong_signed_hash':
    predicate['sha256'] = 'a' * 64
print(json.dumps([{'verificationResult': {
    'signature': {'certificate': certificate}, 'verifiedTimestamps': [{'type': 'tlog'}],
    'statement': {'subject': [{'name': artifact['file'], 'digest': {'sha256': payload_sha}}],
                  'predicateType': 'https://harnlang.com/attestations/release-archive/v1', 'predicate': predicate},
}}]))
EOF
  for tool in codesign xattr; do
    printf '#!/usr/bin/env bash\nexit 0\n' > "${temp_root}/fake-bin/${tool}"
  done
  local update_path=0
  if [ "${variant}" = rehearsal_accepted ] || [ "${variant}" = accepted ]; then
    update_path=1
    printf '#!/usr/bin/env bash\nprintf "existing global harn\\n"\n' > "${temp_root}/fake-bin/harn"
    cp "${temp_root}/fake-bin/harn" "${temp_root}/before-path-harn"
  fi
  cat > "${temp_root}/fake-bin/cargo" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "${FETCH_HARN_CARGO_LOG}"
exit 97
EOF
  chmod +x "${temp_root}/fake-bin/"*

  # Measure admission ordering through the real fetcher. The positive source
  # executes both phases; matching archive/stamp with null embedded identity
  # must refuse before either phase is reached.
  cat > "${temp_root}/scripts/lib/harn-packages.sh" <<'EOF'
harn_install_locked_packages() { printf 'install\n' >> "${FETCH_HARN_FIXTURES}/package-effects"; }
harn_project_locked_package_generation() { printf 'project\n' >> "${FETCH_HARN_FIXTURES}/package-effects"; }
EOF
  cat > "${temp_root}/scripts/lib/precompile-pipelines.sh" <<'EOF'
harn_precompile_worker_budget() { echo 2; }
harn_precompile_requested() { return 1; }
precompile_harn_trees() { printf 'compile\n' >> "${FETCH_HARN_FIXTURES}/precompile-effects"; }
EOF

  local token="test-token"
  [ "${variant}" = no_token ] && token=""
  local fetch_status=0
  (
    cd "${temp_root}"
    env -u GH_TOKEN -u GITHUB_TOKEN \
      TMPDIR="${temp_root}/tmp" \
      PATH="${temp_root}/fake-bin:${PATH}" \
      ${token:+GITHUB_TOKEN="${token}"} \
      FETCH_HARN_FIXTURES="${temp_root}" \
      FETCH_HARN_CANDIDATE_VARIANT="${variant}" \
      FETCH_HARN_TEST_HOST_OS="${host_os}" \
      FETCH_HARN_TEST_HOST_ARCH="${host_arch}" \
      FETCH_HARN_CARGO_LOG="${temp_root}/cargo.log" \
      BURIN_HARN_FETCH_ALLOW_BUILD="${allow_build}" \
      BURIN_HARN_RELEASE_PRODUCER_RUN="${rehearsal_run}" \
      BURIN_HARN_RELEASE_PRODUCER_ATTEMPT="${rehearsal_attempt}" \
      BURIN_HARN_FETCH_UPDATE_PATH="${update_path}" \
      BURIN_HARN_RELEASE_ASSET_CACHE=0 \
      BURIN_HARN_FETCH_FORCE=1 \
      BURIN_SKIP_HARN_PRECOMPILE=1 \
      ./scripts/fetch-harn.sh > fetch.out 2>&1
  ) || fetch_status=$?
  if [ -n "${token}" ]; then
    [ -s "${temp_root}/auth-configs" ] || {
      echo "::error::source candidate did not reach the nonempty private auth config (${variant})." >&2
      return 1
    }
    while IFS= read -r config_path; do
      if [ -e "${config_path}" ]; then
        echo "::error::source candidate retained its private auth config after exit (${variant})." >&2
        return 1
      fi
    done < "${temp_root}/auth-configs"
  fi
  if [ -n "$(find "${temp_root}/tmp" -mindepth 1 -print -quit)" ]; then
    echo "::error::source candidate retained temporary acquisition files after exit (${variant})." >&2
    return 1
  fi
  if [ -e "${temp_root}/cargo.log" ]; then
    echo "::error::source candidate fetch (${variant}) started Cargo." >&2
    return 1
  fi
  if [ "${variant}" = accepted ] || [ "${variant}" = prerelease ] || [ "${variant}" = uppercase ] \
      || [[ "${variant}" == fallback_* ]] || [ "${variant}" = rehearsal_accepted ] \
      || [ "${variant}" = rehearsal_clock_disagrees ] || [ "${variant}" = rehearsal_merge_group ] \
      || [ "${variant}" = rehearsal_rebuilt_accepted ] \
      || [ "${variant}" = rehearsal_rerun_accepted ] || [ "${variant}" = rehearsal_after_consumer_failure ]; then
    if [[ "${variant}" == fallback_* ]]; then
      grep -q '/actions/runs/4242/artifacts?' "${temp_root}/candidate-requests" \
        && grep -q '/actions/runs/4243/artifacts?' "${temp_root}/candidate-requests" || {
          echo "::error::invalid first producer prevented verified fallback (${variant})." >&2
          cat "${temp_root}/fetch.out" >&2
          return 1
        }
    fi
    if [ ! -s "${temp_root}/package-effects" ] || [ ! -s "${temp_root}/precompile-effects" ]; then
      echo "::error::qualified source candidate did not reach package preparation (${host_os}, status ${fetch_status})." >&2
      cat "${temp_root}/fetch.out" >&2
      return 1
    fi
    if [ "${fetch_status}" -ne 0 ]; then
      echo "::error::fetch did not install the Actions source candidate for its exact source pin." >&2
      cat "${temp_root}/fetch.out" >&2
      return 1
    fi
    [ -s "${temp_root}/candidate-executions" ] || return 1
    if [[ "${variant}" == rehearsal_* ]]; then
      [ -s "${temp_root}/signature-verifications" ] || return 1
    fi
    if [ "${variant}" = rehearsal_rebuilt_accepted ]; then
      [ "$(wc -l < "${temp_root}/signature-verifications" | tr -d '[:space:]')" -eq 2 ] \
        && grep -q 'examined=2 qualified=1 rejected=1' "${temp_root}/fetch.out" || return 1
      jq -e --arg sha "${archive_sha}" '.archiveSha256 == $sha' \
        "${temp_root}/Sources/BurinCore/Resources/bin/.harn-release-artifact.json" >/dev/null || return 1
    fi
    if [ "$(tr -d '[:space:]' < "${temp_root}/Sources/BurinCore/Resources/bin/.harn-source-revision")" != "${revision}" ] \
        || ! grep -q "against the source candidate manifest for ${revision}" "${temp_root}/fetch.out" \
        || ! grep -q "Recorded verified release artifact identity" "${temp_root}/fetch.out"; then
      echo "::error::source candidate install did not record its verified source revision." >&2
      cat "${temp_root}/fetch.out" >&2
      return 1
    fi
    if [ "${variant}" = uppercase ]; then
      local uppercase_revision identity_status
      uppercase_revision="$(printf '%s' "${revision}" | tr '[:lower:]' '[:upper:]')"
      identity_status="$(bash "${temp_root}/scripts/lib/harn-pin-status.sh" \
        "${temp_root}/Sources/BurinCore/Resources/bin/harn" v0.8.60 "${uppercase_revision}")" || return 1
      [ "${identity_status}" = matches ] || return 1
    fi
    if [ "${variant}" = rehearsal_accepted ]; then
      cmp "${temp_root}/fake-bin/harn" "${temp_root}/before-path-harn" || {
        echo "::error::candidate rehearsal replaced the global PATH binary despite isolation." >&2
        return 1
      }
      local receipt="${temp_root}/Sources/BurinCore/Resources/bin/.harn-release-artifact.json"
      jq -e '.purpose == "candidate_rehearsal"' "${receipt}" >/dev/null || return 1
      if ( . "${temp_root}/scripts/lib/harn-release-artifact.sh"
          harn_release_receipt_verify "${temp_root}/Sources/BurinCore/Resources/bin/harn" v0.8.60 ); then
        echo "::error::ordinary release verification admitted a rehearsal installation." >&2
        return 1
      fi
    fi
    if [ "${variant}" = accepted ]; then
      if cmp -s "${temp_root}/fake-bin/harn" "${temp_root}/before-path-harn"; then
        echo "::error::ordinary qualified install did not reach the opted-in global update control." >&2
        return 1
      fi
      ( . "${temp_root}/scripts/lib/harn-release-artifact.sh"
        harn_release_receipt_verify "${temp_root}/Sources/BurinCore/Resources/bin/harn" v0.8.60 ) || return 1
    fi
    return 0
  fi
  if [ "${variant}" = null_identity ]; then
    [ "${fetch_status}" -eq 1 ] \
      && grep -q 'identity refused before package installation or precompile: revision_mismatch:unknown' "${temp_root}/fetch.out" \
      && [ ! -e "${temp_root}/package-effects" ] \
      && [ ! -e "${temp_root}/precompile-effects" ] || {
        echo "::error::source candidate with null embedded identity reached package/precompile phases." >&2
        cat "${temp_root}/fetch.out" >&2
        return 1
      }
    return 0
  fi
  if [ "${variant}" = below_tag ]; then
    [ "${fetch_status}" -eq 1 ] && grep -q 'installed harn version mismatch' "${temp_root}/fetch.out" || {
      echo "::error::source candidate older than its nearest release tag was accepted." >&2
      return 1
    }
    return 0
  fi
  if [ "${fetch_status}" -ne 3 ] || [ -e "${temp_root}/Sources/BurinCore/Resources/bin/harn" ]; then
    echo "::error::source candidate fetch accepted ${variant} evidence (status ${fetch_status})." >&2
    cat "${temp_root}/fetch.out" >&2
    return 1
  fi
  [ ! -e "${temp_root}/package-effects" ] && [ ! -e "${temp_root}/precompile-effects" ] || return 1
  if [[ "${variant}" == rehearsal_* ]]; then
    [ ! -e "${temp_root}/candidate-executions" ] || return 1
  fi
  case "${variant}" in
    wrong_target) grep -q 'candidate archive missing or ambiguous: aarch64-apple-darwin' "${temp_root}/fetch.out" ;;
    unnotarized) grep -q 'candidate archive unsigned or unnotarized: aarch64-apple-darwin' "${temp_root}/fetch.out" ;;
    rehearsal_foreign_manifest|rehearsal_future_manifest)
      grep -q 'candidate manifest refused: candidate manifest producer differs' "${temp_root}/fetch.out" ;;
  esac
}

test_fetch_harn_linux_source_pin_prefers_qualified_candidate_before_building() {
  test_fetch_harn_source_pin_uses_actions_candidate \
    accepted Linux x86_64 x86_64-unknown-linux-gnu 1
}

test_fetch_harn_source_pin_uses_actions_candidate_and_refuses_bad_evidence() {
  local variant
  for variant in accepted prerelease fallback_api_failure fallback_bad_manifest fallback_bad_manifest_zip fallback_bad_archive uppercase null_identity below_tag expired unsigned unnotarized wrong_target wrong_source altered_archive topic_branch no_token rehearsal_accepted rehearsal_clock_disagrees rehearsal_merge_group rehearsal_rebuilt_accepted rehearsal_rebuilt_same_bytes rehearsal_duplicate_qualified_archive rehearsal_duplicate_qualified_manifest rehearsal_unmeasured_archive rehearsal_unmeasured_signature rehearsal_signature_failure rehearsal_empty_attestation rehearsal_malformed_attestation rehearsal_foreign_signature rehearsal_wrong_signed_attempt rehearsal_wrong_signed_run rehearsal_wrong_signed_source rehearsal_wrong_signed_ref rehearsal_wrong_signed_target rehearsal_wrong_signed_hash rehearsal_rerun_accepted rehearsal_after_consumer_failure rehearsal_cancelled_producer rehearsal_foreign_manifest rehearsal_future_manifest rehearsal_wrong_run rehearsal_wrong_attempt rehearsal_partial rehearsal_failed_target rehearsal_ordinary; do
    test_fetch_harn_source_pin_uses_actions_candidate "${variant}" || return 1
  done
}

test_fetch_harn_release_fallback_never_starts_cargo() {
  local host_os="$1"
  local temp_root fetch_status
  temp_root="$(mktemp -d "${TMPDIR:-/tmp}/burin-fetch-harn-macos-release-fallback.XXXXXX")"
  trap 'rm -rf "${temp_root}"; trap - RETURN' RETURN
  mkdir -p "${temp_root}/fake-bin"
  copy_fetch_harn_fixture_scripts "${temp_root}"
  printf 'v0.8.60\n' > "${temp_root}/.harn-version"
  cat > "${temp_root}/fake-bin/uname" <<'EOF'
#!/usr/bin/env bash
case "${1:-}" in
  -m) printf 'x86_64\n' ;;
  *) printf '%s\n' "${FETCH_HARN_TEST_HOST_OS}" ;;
esac
EOF
  cat > "${temp_root}/fake-bin/curl" <<'EOF'
#!/usr/bin/env bash
exit 22
EOF
  cat > "${temp_root}/fake-bin/sleep" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
  cat > "${temp_root}/fake-bin/cargo" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "${FETCH_HARN_CARGO_LOG}"
exit 97
EOF
  chmod +x "${temp_root}/fake-bin/"*

  if (
    cd "${temp_root}"
    PATH="${temp_root}/fake-bin:${PATH}" \
      BURIN_HARN_FETCH_FORCE=1 \
      FETCH_HARN_TEST_HOST_OS="${host_os}" \
      BURIN_HARN_MANIFEST_DOWNLOAD_ATTEMPTS=1 \
      BURIN_HARN_MANIFEST_DOWNLOAD_DELAY_SECONDS=1 \
      FETCH_HARN_CARGO_LOG="${temp_root}/cargo.log" \
      ./scripts/fetch-harn.sh > fetch.out 2>&1
  ); then
    fetch_status=0
  else
    fetch_status=$?
  fi
  if [ "${fetch_status}" -ne 1 ] \
    || ! grep -q 'could not be downloaded' "${temp_root}/fetch.out"; then
    echo "::error::${host_os} release fallback returned ${fetch_status}, expected 1 with a named refusal." >&2
    cat "${temp_root}/fetch.out" >&2
    return 1
  fi
  if [ -e "${temp_root}/cargo.log" ]; then
    echo "::error::${host_os} release fallback started cargo install despite the missing prebuilt." >&2
    return 1
  fi
}

test_fetch_harn_macos_release_fallback_never_starts_cargo() {
  test_fetch_harn_release_fallback_never_starts_cargo Darwin
}

test_fetch_harn_linux_release_fallback_never_starts_cargo() {
  test_fetch_harn_release_fallback_never_starts_cargo Linux
}

test_fetch_harn_source_revision_rejects_version_drift_before_build() {
  local status=0
  local temp_root
  local revision
  temp_root="$(mktemp -d "${TMPDIR:-/tmp}/burin-fetch-harn-source-version.XXXXXX")"
  trap 'rm -rf "${temp_root}"' RETURN
  revision="1b542bc4fe907d8e672f752d46936217ec84f2ed"

  mkdir -p "${temp_root}/fake-bin"
  copy_fetch_harn_fixture_scripts "${temp_root}"
  printf 'v0.8.60\n' > "${temp_root}/.harn-version"
  printf '%s\n' "${revision}" > "${temp_root}/.harn-revision"
  cat > "${temp_root}/harn-Cargo.toml" <<'EOF'
[workspace.package]
version = "0.8.59"
EOF
  cat > "${temp_root}/fake-bin/cargo" <<'EOF'
#!/usr/bin/env bash
echo "cargo must not run for a mismatched source version" >&2
exit 99
EOF
  chmod +x "${temp_root}/fake-bin/cargo"
  cat > "${temp_root}/fake-bin/uname" <<'EOF'
#!/usr/bin/env bash
case "${1:-}" in
  -s) printf 'Linux\n' ;;
  -m) printf 'x86_64\n' ;;
  *) printf 'Linux\n' ;;
esac
EOF
  chmod +x "${temp_root}/fake-bin/uname"

  if (
    cd "${temp_root}"
    PATH="${temp_root}/fake-bin:${PATH}" \
      BURIN_HARN_SOURCE_MANIFEST_FILE="${temp_root}/harn-Cargo.toml" \
      ./scripts/fetch-harn.sh > source-version.out 2>&1
  ); then
    echo "::error::fetch-harn accepted a source revision whose declared version did not match .harn-version." >&2
    status=1
    return "${status}"
  fi
  if ! grep -q "refusing the source build" "${temp_root}/source-version.out"; then
    echo "::error::fetch-harn source-version drift did not fail with the pre-build diagnostic." >&2
    status=1
  fi
  if grep -q "cargo must not run" "${temp_root}/source-version.out"; then
    echo "::error::fetch-harn invoked Cargo before rejecting source-version drift." >&2
    status=1
  fi
  return "${status}"
}

test_fetch_harn_source_revision_respects_cache_mode_build_dirs() {
  local status=0
  local temp_root
  local revision
  local short_revision
  local line1
  local line2
  local root1
  local root2
  local target1
  local target2
  local persistent_line1
  local persistent_line2
  local persistent_line3
  local persistent_root1
  local persistent_root2
  local persistent_root3
  local persistent_target1
  local persistent_target2
  local persistent_target3
  local other_revision="2b542bc4fe907d8e672f752d46936217ec84f2ed"
  temp_root="$(mktemp -d "${TMPDIR:-/tmp}/burin-fetch-harn-source-unique.XXXXXX")"
  trap 'rm -rf "${temp_root}"' RETURN
  revision="1b542bc4fe907d8e672f752d46936217ec84f2ed"
  short_revision="$(printf '%s\n' "${revision}" | cut -c1-12)"

  mkdir -p \
    "${temp_root}/scripts" \
    "${temp_root}/Sources/BurinCore/Resources/bin" \
    "${temp_root}/fake-bin" \
    "${temp_root}/tmp"
  copy_fetch_harn_fixture_scripts "${temp_root}"
  printf 'v0.8.60\n' > "${temp_root}/.harn-version"
  printf '%s\n' "${revision}" > "${temp_root}/.harn-revision"
  cat > "${temp_root}/harn-Cargo.toml" <<'EOF'
[workspace.package]
version = "0.8.60"
EOF
  cat > "${temp_root}/fake-bin/cargo" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
rev=""
root=""
while [ "$#" -gt 0 ]; do
  case "$1" in
    --rev)
      rev="$2"
      shift 2
      ;;
    --root)
      root="$2"
      shift 2
      ;;
    *)
      shift
      ;;
  esac
done
if [ "${rev}" != "${EXPECTED_HARN_REVISION}" ]; then
  echo "wrong --rev: ${rev}" >&2
  exit 1
fi
if [ -z "${root}" ] || [ -z "${CARGO_TARGET_DIR:-}" ]; then
  echo "missing root or CARGO_TARGET_DIR" >&2
  exit 1
fi
printf '%s|%s\n' "${root}" "${CARGO_TARGET_DIR}" >> "${FETCH_HARN_PATH_LOG}"
mkdir -p "${root}/bin"
cat > "${root}/bin/harn" <<'INNER'
#!/usr/bin/env bash
case "${1:-}" in
  version)
    printf '{"schemaVersion":2,"ok":true,"data":{"version":"0.8.60","source_revision":"%s"},"error":null,"warnings":[]}\n' "${EXPECTED_HARN_REVISION}"
    ;;
  --version|-V)
    printf '%s 0.8.60\n' "$(basename "$0")"
    ;;
  *)
    printf 'fake harn\n'
    ;;
esac
INNER
chmod +x "${root}/bin/harn"
EOF
  chmod +x "${temp_root}/fake-bin/cargo"
  cat > "${temp_root}/fake-bin/ps" <<'EOF'
#!/usr/bin/env bash
case "$*" in
  "-A -o comm=") printf '/opt/actions-runner/bin/Runner.Listener\n' ;;
  "-p "*) exit 0 ;;
  *) exit 1 ;;
esac
EOF
  chmod +x "${temp_root}/fake-bin/ps"
  cat > "${temp_root}/fake-bin/uname" <<'EOF'
#!/usr/bin/env bash
case "${1:-}" in
  -s) printf 'Linux\n' ;;
  -m) printf 'x86_64\n' ;;
  *) printf 'Linux\n' ;;
esac
EOF
  chmod +x "${temp_root}/fake-bin/uname"

  (
    cd "${temp_root}"
    for _ in 1 2; do
      # This case owns the temporary fallback. CI may itself run on a
      # self-hosted service, where revision-keyed persistent reuse is the
      # intended path and two invocations should share their target.
      RUNNER_ENVIRONMENT=github-hosted \
        PATH="${temp_root}/fake-bin:${PATH}" \
        EXPECTED_HARN_REVISION="${revision}" \
        BURIN_HARN_SOURCE_MANIFEST_FILE="${temp_root}/harn-Cargo.toml" \
        FETCH_HARN_PATH_LOG="${temp_root}/paths.log" \
        BURIN_HARN_FETCH_FORCE=1 \
        TMPDIR="${temp_root}/tmp" \
        ./scripts/fetch-harn.sh > "source-install-${_}.out"
    done
  )

  line1="$(sed -n '1p' "${temp_root}/paths.log")"
  line2="$(sed -n '2p' "${temp_root}/paths.log")"
  root1="${line1%%|*}"
  target1="${line1#*|}"
  root2="${line2%%|*}"
  target2="${line2#*|}"

  if [ -z "${line1}" ] || [ -z "${line2}" ]; then
    echo "::error::fetch-harn unique-dir test did not run both source installs." >&2
    status=1
  fi
  if [ "${root1}" = "${root2}" ] || [ "${target1}" = "${target2}" ]; then
    echo "::error::fetch-harn source revision fallback must not share default install/target dirs across invocations." >&2
    status=1
  fi
  if [ "${target1}" = "${temp_root}/tmp/burin-harn-git-target-${short_revision}" ]; then
    echo "::error::fetch-harn source revision fallback reintroduced the deterministic shared target dir." >&2
    status=1
  fi

  # On persistent runners, install roots remain per invocation while Cargo's
  # target is reused for the same immutable revision. A different revision is
  # the negative control: it must select a different target tree.
  printf '%s\n' "${revision}" > "${temp_root}/.harn-revision"
  (
    cd "${temp_root}"
    for _ in 1 2; do
      PATH="${temp_root}/fake-bin:${PATH}" \
        EXPECTED_HARN_REVISION="${revision}" \
        BURIN_HARN_SOURCE_MANIFEST_FILE="${temp_root}/harn-Cargo.toml" \
        FETCH_HARN_PATH_LOG="${temp_root}/persistent-paths.log" \
        BURIN_HARN_FETCH_FORCE=1 \
        RUNNER_ENVIRONMENT=self-hosted \
        RUNNER_NAME=contract-runner \
        HOME="${temp_root}" \
        XDG_CACHE_HOME="${temp_root}/cache" \
        TMPDIR="${temp_root}/tmp" \
        ./scripts/fetch-harn.sh > "persistent-install-${_}.out"
    done
    printf '%s\n' "${other_revision}" > .harn-revision
    PATH="${temp_root}/fake-bin:${PATH}" \
      EXPECTED_HARN_REVISION="${other_revision}" \
      BURIN_HARN_SOURCE_MANIFEST_FILE="${temp_root}/harn-Cargo.toml" \
      FETCH_HARN_PATH_LOG="${temp_root}/persistent-paths.log" \
      BURIN_HARN_FETCH_FORCE=1 \
      RUNNER_ENVIRONMENT=self-hosted \
      RUNNER_NAME=contract-runner \
      HOME="${temp_root}" \
      XDG_CACHE_HOME="${temp_root}/cache" \
      TMPDIR="${temp_root}/tmp" \
      ./scripts/fetch-harn.sh > persistent-install-3.out
  )

  persistent_line1="$(sed -n '1p' "${temp_root}/persistent-paths.log")"
  persistent_line2="$(sed -n '2p' "${temp_root}/persistent-paths.log")"
  persistent_line3="$(sed -n '3p' "${temp_root}/persistent-paths.log")"
  persistent_root1="${persistent_line1%%|*}"
  persistent_target1="${persistent_line1#*|}"
  persistent_root2="${persistent_line2%%|*}"
  persistent_target2="${persistent_line2#*|}"
  persistent_root3="${persistent_line3%%|*}"
  persistent_target3="${persistent_line3#*|}"
  if [ -z "${persistent_line1}" ] || [ -z "${persistent_line2}" ] || [ -z "${persistent_line3}" ]; then
    echo "::error::fetch-harn persistent-target test did not run all source installs." >&2
    status=1
  fi
  if [ "${persistent_root1}" = "${persistent_root2}" ] || [ "${persistent_root1}" = "${persistent_root3}" ] || [ "${persistent_root2}" = "${persistent_root3}" ]; then
    echo "::error::fetch-harn persistent source installs must keep unique install roots." >&2
    status=1
  fi
  if [ "${persistent_target1}" != "${persistent_target2}" ]; then
    echo "::error::fetch-harn persistent source installs should reuse the same-revision target." >&2
    status=1
  fi
  if [ "${persistent_target1}" = "${persistent_target3}" ]; then
    echo "::error::fetch-harn persistent source target must change for a different revision." >&2
    status=1
  fi
  return "${status}"
}

test_fetch_harn_version_only_projection_is_explicit() {
  local status=0
  local BURIN_HARN_BINARY= BURIN_HARN_ALLOW_VERSION_ONLY_RUNTIME=
  local temp_root
  local revision
  temp_root="$(mktemp -d "${TMPDIR:-/tmp}/burin-fetch-harn-version-only.XXXXXX")"
  trap 'rm -rf "${temp_root}"' RETURN
  revision="1b542bc4fe907d8e672f752d46936217ec84f2ed"

  mkdir -p "${temp_root}/fake-bin"
  copy_fetch_harn_fixture_scripts "${temp_root}"
  printf 'v0.8.60\n' > "${temp_root}/.harn-version"
  printf '%s\n' "${revision}" > "${temp_root}/.harn-revision"
  cat > "${temp_root}/fake-bin/harn" <<'EOF'
#!/usr/bin/env bash
case "${1:-}" in
  --version|-V) printf '%s 0.8.60\n' "$(basename "$0")" ;;
  *) printf 'fake harn\n' ;;
esac
EOF
  chmod +x "${temp_root}/fake-bin/harn"

  if (
    cd "${temp_root}"
    PATH="${temp_root}/fake-bin:${PATH}" \
      BURIN_SKIP_HARN_PRECOMPILE=1 \
      ./scripts/fetch-harn.sh --from-installed > strict.out 2>&1
  ); then
    echo "::error::fetch-harn accepted a version-only runtime without an explicit consumer opt-out." >&2
    status=1
  fi

  if ! (
    cd "${temp_root}"
    PATH="${temp_root}/fake-bin:${PATH}" \
      BURIN_HARN_ALLOW_VERSION_ONLY_RUNTIME=1 \
      BURIN_SKIP_HARN_PRECOMPILE=1 \
      ./scripts/fetch-harn.sh --from-installed > version-only.out 2>&1
  ); then
    echo "::error::fetch-harn rejected an explicitly version-only runtime consumer." >&2
    cat "${temp_root}/version-only.out" >&2 || true
    status=1
    return "${status}"
  fi
  if [ ! -x "${temp_root}/Sources/BurinCore/Resources/bin/harn" ] \
    || [ -e "${temp_root}/Sources/BurinCore/Resources/bin/.harn-source-revision" ] \
    || [ -e "${temp_root}/Sources/BurinCore/Resources/bin/.harn-release-artifact.json" ]; then
    echo "::error::fetch-harn version-only projection must not claim source or verified-release provenance." >&2
    status=1
  fi
  return "${status}"
}

test_released_action_ignores_source_pin() {
  local temp_root projection_command status
  temp_root="$(mktemp -d "${TMPDIR:-/tmp}/burin-fetch-released-action.XXXXXX")"
  trap 'rm -rf "${temp_root}"' RETURN
  mkdir -p "${temp_root}/Sources/BurinCore/Resources/bin" "${temp_root}/fake-bin"
  copy_fetch_harn_fixture_scripts "${temp_root}"
  printf 'v0.8.60\r\n' > "${temp_root}/.harn-version"
  printf '1b542bc4fe907d8e672f752d46936217ec84f2ed\n' > "${temp_root}/.harn-revision"
  cat > "${temp_root}/Sources/BurinCore/Resources/bin/harn" <<'EOF'
#!/usr/bin/env bash
printf '%s 0.8.60\n' "$(basename "$0")"
EOF
  chmod +x "${temp_root}/Sources/BurinCore/Resources/bin/harn"
  ln -s harn "${temp_root}/Sources/BurinCore/Resources/bin/harn-dap"
  ln -s harn "${temp_root}/Sources/BurinCore/Resources/bin/harn-lsp"
  printf '#!/usr/bin/env bash\nexit 22\n' > "${temp_root}/fake-bin/curl"
  cat > "${temp_root}/fake-bin/node" <<'EOF'
#!/usr/bin/env bash
if [ "${1:-}" = -e ]; then exit 97; fi
exec "${FETCH_HARN_REAL_NODE:?}" "$@"
EOF
  chmod +x "${temp_root}/fake-bin/curl" "${temp_root}/fake-bin/node"
  # harnw uses Node to parse its own arguments, but extraction must not use
  # the old inline Node program, which required an uninstalled js-yaml module.
  projection_command="$(FETCH_HARN_REAL_NODE="$(command -v node)" PATH="${temp_root}/fake-bin:${PATH}" \
    ./scripts/harnw run scripts/tests/action-step-command.harn -- \
    "${ROOT_DIR}/.github/actions/fetch-harn/action.yml" "Project released Harn into Burin's bundle")"
  printf '%s\n' "${projection_command}" > "${temp_root}/project-action.sh"
  (
    cd "${temp_root}"
    PATH="${temp_root}/fake-bin:${PATH}" GH_TOKEN=fixture \
      BURIN_HARN_ALLOW_VERSION_ONLY_RUNTIME=1 BURIN_HARN_FETCH_ALLOW_BUILD=0 \
      BURIN_SKIP_HARN_PRECOMPILE=1 bash ./project-action.sh > action.out 2>&1
  ) || { cat "${temp_root}/action.out" >&2; return 1; }
  grep -q 'already installed' "${temp_root}/action.out"
  status=0
  (
    cd "${temp_root}"
    PATH="${temp_root}/fake-bin:${PATH}" GH_TOKEN=fixture \
      BURIN_HARN_ALLOW_VERSION_ONLY_RUNTIME=1 BURIN_HARN_FETCH_ALLOW_BUILD=0 \
      BURIN_SKIP_HARN_PRECOMPILE=1 ./scripts/fetch-harn.sh > control.out 2>&1
  ) || status=$?
  if [ "${status}" -eq 0 ]; then
    echo '::error::the source-pin control unexpectedly accepted the released runtime.' >&2
    return 1
  fi
}

test_harnw_auto_fetches_stale_bundled_runtime() {
  local status=0
  local BURIN_HARN_BINARY= BURIN_HARN_ALLOW_VERSION_ONLY_RUNTIME=
  local temp_root
  temp_root="$(mktemp -d "${TMPDIR:-/tmp}/burin-harnw-auto-fetch.XXXXXX")"
  trap 'rm -rf "${temp_root}"' RETURN

  mkdir -p \
    "${temp_root}/scripts/lib" \
    "${temp_root}/Sources/BurinCore/Resources/bin" \
    "${temp_root}/fake-bin"
  cp scripts/harnw "${temp_root}/scripts/harnw"
  ln -s "$(pwd -P)/scripts/run-parallel-checks.ts" "${temp_root}/scripts/run-parallel-checks.ts"
  cp scripts/lib/harn-run-source.js "${temp_root}/scripts/lib/harn-run-source.js"
  cp scripts/lib/harn-test-pipeline-input.cjs "${temp_root}/scripts/lib/harn-test-pipeline-input.cjs"
  cp scripts/lib/harn-release-artifact.sh "${temp_root}/scripts/lib/harn-release-artifact.sh"
  cp scripts/lib/harn-pin-status.sh "${temp_root}/scripts/lib/harn-pin-status.sh"
  cp scripts/lib/harn-version.sh "${temp_root}/scripts/lib/harn-version.sh"
  chmod +x "${temp_root}/scripts/harnw"
  printf 'v0.10.20\n' > "${temp_root}/.harn-version"

  cat > "${temp_root}/Sources/BurinCore/Resources/bin/harn" <<'EOF'
#!/usr/bin/env bash
case "${1:-}" in
  --version|-V)
    printf 'harn 0.10.19\n'
    ;;
  version)
    printf '%s\n' '{"schemaVersion":1,"ok":true,"data":{"name":"harn-cli","version":"0.10.19","description":"fixture","source_revision":null},"error":null,"warnings":[]}'
    ;;
  *)
    printf 'stale bundled harn\n'
    ;;
esac
EOF
  chmod +x "${temp_root}/Sources/BurinCore/Resources/bin/harn"
  cp "${temp_root}/Sources/BurinCore/Resources/bin/harn" "${temp_root}/stale-harn"

  cat > "${temp_root}/fake-bin/harn" <<'EOF'
#!/usr/bin/env bash
case "${1:-}" in
  --version|-V)
    printf 'harn 0.0.0\n'
    ;;
  version)
    printf '%s\n' '{"schemaVersion":1,"ok":true,"data":{"name":"harn-cli","version":"0.0.0","description":"fixture","source_revision":null},"error":null,"warnings":[]}'
    ;;
  *)
    printf 'fake path harn\n'
    ;;
esac
EOF
  chmod +x "${temp_root}/fake-bin/harn"

  cat > "${temp_root}/scripts/fetch-harn.sh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
printf 'fetch path=%s precompile=%s\n' \
  "${BURIN_HARN_FETCH_UPDATE_PATH:-unset}" \
  "${BURIN_SKIP_HARN_PRECOMPILE:-unset}" >> fetch-harn.log
cat > Sources/BurinCore/Resources/bin/harn <<'INNER'
#!/usr/bin/env bash
case "${1:-}" in
  --version|-V)
    printf 'harn 0.10.20\n'
    ;;
  version)
    printf '%s\n' '{"schemaVersion":1,"ok":true,"data":{"name":"harn-cli","version":"0.10.20","description":"fixture","source_revision":null},"error":null,"warnings":[]}'
    ;;
  *)
    printf 'refreshed bundled harn\n'
    ;;
esac
INNER
chmod +x Sources/BurinCore/Resources/bin/harn
. ./scripts/lib/harn-release-artifact.sh
harn_release_receipt_write_verified \
  Sources/BurinCore/Resources/bin/harn \
  v0.10.20 \
  test-target \
  aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
EOF
  chmod +x "${temp_root}/scripts/fetch-harn.sh"

  if ! (
    cd "${temp_root}"
    unset BURIN_HARNW_AUTO_FETCH BURIN_HARNW_AUTO_FETCH_ATTEMPTED BURIN_SKIP_HARN_PRECOMPILE BURIN_HARN_FETCH_UPDATE_PATH
    PATH="${temp_root}/fake-bin:${PATH}" ./scripts/harnw -V > harnw.out 2> harnw.err
  ); then
    echo "::error::harnw did not repair a stale implicit bundled runtime." >&2
    cat "${temp_root}/harnw.err" >&2 || true
    status=1
    return "${status}"
  fi
  if [ "$(cat "${temp_root}/harnw.out")" != "harn 0.10.20" ]; then
    echo "::error::harnw did not retry through the refreshed bundled runtime." >&2
    status=1
  fi
  if [ "$(cat "${temp_root}/fetch-harn.log")" != "fetch path=unset precompile=1" ]; then
    echo "::error::harnw should invoke fetch-harn once without opting into PATH mutation." >&2
    status=1
  fi
  if [ "$("${temp_root}/fake-bin/harn" -V)" != "harn 0.0.0" ]; then
    echo "::error::harnw auto-fetch mutated a PATH harn; fetch-harn default must remain repo-local." >&2
    status=1
  fi

  local command
  for command in fmt check lint run test serve; do
    cp "${temp_root}/stale-harn" "${temp_root}/Sources/BurinCore/Resources/bin/harn"
    : > "${temp_root}/fetch-harn.log"
    if ! (
      cd "${temp_root}"
      unset BURIN_HARNW_AUTO_FETCH BURIN_HARNW_AUTO_FETCH_ATTEMPTED BURIN_SKIP_HARN_PRECOMPILE BURIN_HARN_FETCH_UPDATE_PATH
      PATH="${temp_root}/fake-bin:${PATH}" ./scripts/harnw "${command}" fixture.harn \
        > "harnw-${command}.out" 2> "harnw-${command}.err"
    ); then
      echo "::error::harnw ${command} did not repair a stale bundled runtime." >&2
      cat "${temp_root}/harnw-${command}.err" >&2 || true
      status=1
      continue
    fi

    if [ "$(cat "${temp_root}/fetch-harn.log")" != "fetch path=unset precompile=1" ]; then
      echo "::error::harnw ${command} selected the wrong auto-fetch precompile policy." >&2
      status=1
    fi
  done
  return "${status}"
}

# A misspelled root must stop the run, not quietly compile the full set.
#
# The failure this guards is not a crash. It is a consumer that asks for two
# roots, gets a typo, compiles all three, and is simply slower for the rest of
# its life with nothing in any log saying why.
test_fetch_harn_keeps_root_context_independent_of_capacity_and_order() {
  local temp_root budget selection expected_groups
  temp_root="$(mktemp -d "${TMPDIR:-/tmp}/burin-fetch-root-context.XXXXXX")"
  trap 'rm -rf "${temp_root}"' RETURN
  copy_fetch_harn_fixture_scripts "${temp_root}"
  # Acquisition and compilation are fixture boundaries; the actual fetch CLI
  # chooses roots, dependency closures, and each call's worker budget.
  cat > "${temp_root}/scripts/lib/harn-packages.sh" <<'EOF'
harn_install_locked_packages() { :; }
harn_project_locked_package_generation() { :; }
EOF
  cat > "${temp_root}/scripts/lib/precompile-pipelines.sh" <<'EOF'
harn_precompile_worker_budget() { echo "${BURIN_HARN_PRECOMPILE_CONCURRENCY:-6}"; }
harn_precompile_requested() { return 0; }
harn_precompile_active_package_generation() { return 1; }
harn_precompile_trees_current() { return 1; }
precompile_harn_trees() {
  local context_count=0 scripts_context=0 source roots=0
  shift
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --workspace-root) shift 2 ;;
      --context)
        context_count=$((context_count + 1))
        case "$2" in */scripts) scripts_context=$((scripts_context + 1)) ;; esac
        shift 2 ;;
      --) shift; break ;;
      *) return 91 ;;
    esac
  done
  while [ "$#" -gt 0 ]; do
    source="$1"
    roots=$((roots + 1))
    case "$source" in
      */pipelines)
        [ "$scripts_context" -eq 0 ] && [ "$context_count" -eq 3 ] || return 92
        ;;
      */scripts/lib|*/scripts/tests)
        [ "$scripts_context" -eq 1 ] && [ "$context_count" -eq 4 ] || return 93
        ;;
      *) return 94 ;;
    esac
    printf '%s\n' "$source" >> "$FETCH_ROOT_CALLS"
    shift 2
  done
  [ "${BURIN_HARN_PRECOMPILE_CONCURRENCY:-6}" -ge 1 ] || return 95
  printf '%s:%s\n' "$roots" "${BURIN_HARN_PRECOMPILE_CONCURRENCY:-6}" >> "$FETCH_GROUP_CALLS"
}
EOF
  for budget in 1 2 6; do
    case "$budget" in
      1|2) expected_groups='1:1,2:1,' ;;
      6) expected_groups='1:2,2:4,' ;;
    esac
    for selection in pipelines,scripts-lib,scripts-tests scripts-tests,pipelines,scripts-lib; do
      : > "${temp_root}/roots"
      : > "${temp_root}/groups"
      (
        cd "${temp_root}"
        BURIN_HARN_PRECOMPILE_CONCURRENCY="$budget" \
          BURIN_HARN_PRECOMPILE_ROOTS="$selection" \
          FETCH_ROOT_CALLS="${temp_root}/roots" FETCH_GROUP_CALLS="${temp_root}/groups" \
          ./scripts/fetch-harn.sh --packages-only > fetch.out 2>&1
      )
      # fetch intentionally degrades failed precompilation, so successful CLI
      # exit alone cannot prove that either group ran with the right closure.
      [ "$(wc -l < "${temp_root}/roots" | tr -d ' ')" -eq 3 ]
      [ "$(LC_ALL=C sort -u "${temp_root}/roots" | wc -l | tr -d ' ')" -eq 3 ]
      [ "$(LC_ALL=C sort "${temp_root}/groups" | tr '\n' ',')" = "$expected_groups" ]
    done
  done
}

test_fetch_harn_refuses_an_unknown_precompile_root() {
  local temp_root output status=0
  temp_root="$(mktemp -d "${TMPDIR:-/tmp}/burin-fetch-harn-roots.XXXXXX")"
  trap 'rm -rf "${temp_root}"' RETURN

  mkdir -p "${temp_root}/scripts" "${temp_root}/Sources/BurinCore/Resources/bin"
  mkdir -p "${temp_root}/Sources/BurinCore/Resources/pipelines" "${temp_root}/scripts/tests"
  copy_fetch_harn_fixture_scripts "${temp_root}"
  printf 'v0.8.60\n' > "${temp_root}/.harn-version"

  output="$(
    cd "${temp_root}" &&
      BURIN_HARN_PRECOMPILE_ROOTS="pipelines,scripts-libs" \
        ./scripts/fetch-harn.sh 2>&1
  )" || status=$?

  if [ "${status}" -eq 0 ]; then
    printf 'expected a misspelled precompile root to fail the run\n' >&2
    return 1
  fi
  case "${output}" in
    *"unknown Harn precompile root: scripts-libs"*) ;;
    *)
      printf 'expected the refusal to name the unknown root, got: %s\n' "${output}" >&2
      return 1
      ;;
  esac
  return 0
}

test_fetch_harn_refuses_a_duplicate_precompile_root() {
  local temp_root output status=0
  temp_root="$(mktemp -d "${TMPDIR:-/tmp}/burin-fetch-harn-duplicate-roots.XXXXXX")"
  trap 'rm -rf "${temp_root}"' RETURN

  mkdir -p "${temp_root}/scripts" "${temp_root}/Sources/BurinCore/Resources/bin"
  mkdir -p "${temp_root}/Sources/BurinCore/Resources/pipelines" "${temp_root}/scripts/tests"
  copy_fetch_harn_fixture_scripts "${temp_root}"
  printf 'v0.8.60\n' > "${temp_root}/.harn-version"

  output="$(
    cd "${temp_root}" &&
      BURIN_HARN_PRECOMPILE_ROOTS="pipelines,pipelines" \
        ./scripts/fetch-harn.sh 2>&1
  )" || status=$?
  if [ "${status}" -eq 0 ]; then
    printf 'expected duplicate precompile roots to fail the run\n' >&2
    return 1
  fi
  case "${output}" in
    *"duplicate Harn precompile root: pipelines"*) ;;
    *)
      printf 'expected duplicate-root refusal, got: %s\n' "${output}" >&2
      return 1
      ;;
  esac
}

# A candidate rehearsal keeps its producer run in the job environment, so every
# fetch in the job sees it. Two defects on Harn 0.10.174 hid in that path: the
# bytecode fallback's `--packages-only` was refused by the candidate guard, and a
# missing token made the archive "unqualified" without saying why.
test_fetch_harn_candidate_rehearsal_guards() {
  local temp_root output status
  temp_root="$(mktemp -d "${TMPDIR:-/tmp}/burin-fetch-candidate.XXXXXX")"
  trap 'rm -rf "${temp_root}"' RETURN
  copy_fetch_harn_fixture_scripts "${temp_root}"
  mkdir -p "${temp_root}/Sources/BurinCore/Resources/bin"
  printf 'v0.10.174\n' > "${temp_root}/.harn-version"
  printf 'd4f5c48c8e2551d39ea43a0556663944536a4a5d\n' > "${temp_root}/.harn-revision"
  export BURIN_HARN_RELEASE_PRODUCER_RUN=39725768566 BURIN_HARN_RELEASE_PRODUCER_ATTEMPT=4

  set +e
  output="$(cd "${temp_root}" && ./scripts/fetch-harn.sh --packages-only 2>&1)"
  status=$?
  set -e
  case "${output}" in
    *"Candidate rehearsal requires"*) printf 'the guard refused --packages-only: %s\n' "${output}" >&2; return 1 ;;
  esac
  [ "${status}" -ne 2 ] || { printf '--packages-only exited 2: %s\n' "${output}" >&2; return 1; }

  set +e
  output="$(cd "${temp_root}" && env -u GITHUB_TOKEN -u GH_TOKEN ./scripts/fetch-harn.sh 2>&1)"
  status=$?
  set -e
  [ "${status}" -eq 3 ] || { printf 'expected exit 3 without a token, got %s: %s\n' "${status}" "${output}" >&2; return 1; }
  case "${output}" in
    *"no GITHUB_TOKEN or GH_TOKEN"*) ;;
    *) printf 'the refusal did not name the missing token: %s\n' "${output}" >&2; return 1 ;;
  esac
}

# Exercise transfer retries through the actual artifact installer, including its
# independent digest verdict and preservation of the installed binary.
test_fetch_harn_pull_request_cli_download_retries_transport_only() {
  local variant="$1"
  local temp_root revision digest status=0 downloads artifact=harn-cli.tar.zst cli_run=4242
  local http_pid="" http_url="" real_curl
  if [ "${variant}" = head-discovery ]; then artifact=harn-head-cli.tar.zst; cli_run=""; fi
  case "${variant}" in head-foreign|head-platform) artifact=harn-head-cli.tar.zst ;; esac
  temp_root="$(mktemp -d "${TMPDIR:-/tmp}/burin-fetch-harn-pr-cli-retry.XXXXXX")"
  trap 'if [ -n "${http_pid}" ]; then kill "${http_pid}" 2>/dev/null || true; wait "${http_pid}" 2>/dev/null || true; fi; rm -rf "${temp_root}"; trap - RETURN' RETURN
  revision="2c642bc4fe907d8e672f752d46936217ec84f2ed"
  mkdir -p "${temp_root}/fake-bin" "${temp_root}/cli" "${temp_root}/fixtures"
  copy_fetch_harn_fixture_scripts "${temp_root}"
  printf 'v0.8.60\n' > "${temp_root}/.harn-version"
  printf '%s\n' "${revision}" > "${temp_root}/.harn-revision"
  printf 'schema=harn.rust_artifact.v1\ncommit=%s\n' "${revision}" > "${temp_root}/cli/manifest"
  if [[ "${variant}" = consumer* && "${variant}" != consumer-wrong-kind ]]; then
    printf 'artifact_kind=consumer-cli\n' >> "${temp_root}/cli/manifest"
  fi
  printf 'harn\n' > "${temp_root}/cli/harn"
  (cd "${temp_root}/cli" && shasum -a 256 harn > CLI_SHA256SUMS)
  /usr/bin/tar --zstd -cf "${temp_root}/fixtures/archive" -C "${temp_root}/cli" manifest CLI_SHA256SUMS harn
  real_curl="$(command -v curl)"
  digest="$(shasum -a 256 "${temp_root}/fixtures/archive" | awk '{print $1}')"
  case "${variant}" in mismatch|consumer-mismatch) digest="$(printf 'x' | shasum -a 256 | awk '{print $1}')" ;; esac
  printf '{"id":4242,"head_sha":"%s","path":".github/workflows/ci.yml","event":"pull_request","repository":{"full_name":"burin-labs/harn"},"head_repository":{"full_name":"burin-labs/harn"}}\n' "${revision}" > "${temp_root}/fixtures/run.json"
  if [ "${variant}" = head-foreign ]; then
    printf '{"id":4242,"head_sha":"%040d","path":".github/workflows/ci.yml","event":"pull_request","repository":{"full_name":"burin-labs/harn"},"head_repository":{"full_name":"burin-labs/harn"}}\n' 1 > "${temp_root}/fixtures/run.json"
  fi
  python3 -c 'import json,sys; print(json.dumps({"workflow_runs":[json.load(open(sys.argv[1]))]}))' "${temp_root}/fixtures/run.json" > "${temp_root}/fixtures/runs.json"
  printf '{"total_count":1,"artifacts":[{"id":7,"name":"%s","expired":false,"digest":"sha256:%s"}]}\n' "${artifact}" "${digest}" > "${temp_root}/fixtures/artifacts.json"
  if [[ "${variant}" = consumer* ]]; then
    printf '{"total_count":1,"artifacts":[{"id":7,"name":"harn-consumer-cli.tar.zst","expired":false,"digest":"sha256:%s"}]}\n' "${digest}" > "${temp_root}/fixtures/artifacts.json"
  fi
  if [ "${variant}" = consumer-ambiguous ]; then
    python3 -c 'import json,sys; p=sys.argv[1]; d=json.load(open(p)); d["artifacts"].append(d["artifacts"][0]); d["total_count"]=2; json.dump(d,open(p,"w"))' "${temp_root}/fixtures/artifacts.json"
  fi
  case "${variant}" in
    consumer-missing-list) printf '{"total_count":0}\n' > "${temp_root}/fixtures/artifacts.json" ;;
    consumer-missing-count) printf '{"artifacts":[]}\n' > "${temp_root}/fixtures/artifacts.json" ;;
    consumer-partial) printf '{"total_count":1,"artifacts":[]}\n' > "${temp_root}/fixtures/artifacts.json" ;;
  esac
  case "${variant}" in
    http-real503|http-realmetadata)
      local response="${temp_root}/fixtures/archive"
      [ "${variant}" != http-realmetadata ] || response="${temp_root}/fixtures/run.json"
      read -r http_url < <(python3 "${ROOT_DIR}/scripts/tests/fixtures/fetch-harn-http.py" "${response}")
      http_pid=$!
      [ -n "${http_url}" ] || return 1 ;;
  esac
  mkdir -p "${temp_root}/Sources/BurinCore/Resources/bin"
  printf 'preserved installed binary\n' > "${temp_root}/Sources/BurinCore/Resources/bin/harn"
  cat > "${temp_root}/fake-bin/curl" <<'EOF'
#!/usr/bin/env bash
out=""
url=""
write_out=""
while [ "$#" -gt 0 ]; do
  case "$1" in
    -o) out="$2"; shift 2 ;;
    --write-out) write_out="$2"; shift 2 ;;
    --config|--connect-timeout|--max-time) shift 2 ;;
    -*) shift ;;
    *) url="$1"; shift ;;
  esac
done
emit_status() {
  [ -z "${write_out}" ] || printf '%s' "${write_out//\%\{http_code\}/$1}"
}
emit() {
  if [ -n "${out}" ]; then cp "$1" "${out}"; else cat "$1"; fi || return $?
  emit_status 200
}
real_get() {
  if [ -n "${out}" ]; then
    set -- -o "${out}"
  else
    set --
  fi
  exec "${FETCH_HARN_REAL_CURL}" --fail --silent --show-error --location \
    --connect-timeout 15 --max-time 10 --write-out "${write_out}" "$@" "${FETCH_HARN_HTTP_URL}"
}
case "${url}" in
  */actions/runs/4242)
    if [ "${FETCH_HARN_VARIANT}" = http-realmetadata ]; then real_get; fi
    emit "${FETCH_HARN_FIXTURES}/run.json" ;;
  */actions/workflows/ci.yml/runs\?*) emit "${FETCH_HARN_FIXTURES}/runs.json" ;;
  */actions/runs/4242/artifacts\?name=harn-consumer-cli.tar.zst*)
    if [[ "${FETCH_HARN_VARIANT}" = consumer* ]]; then
      emit "${FETCH_HARN_FIXTURES}/artifacts.json"
    else
      printf '{"total_count":0,"artifacts":[]}\n'
    fi ;;
  */actions/runs/4242/artifacts\?name=*) emit "${FETCH_HARN_FIXTURES}/artifacts.json" ;;
  */actions/artifacts/7/zip)
    printf 'download\n' >> "${FETCH_HARN_FIXTURES}/downloads"
    if [ "${FETCH_HARN_VARIANT}" = http-real503 ]; then
      real_get
    fi
    if [ "${FETCH_HARN_VARIANT}" = transient ] && [ "$(wc -l < "${FETCH_HARN_FIXTURES}/downloads")" -eq 1 ]; then
      echo "curl: (56) Recv failure: Connection reset by peer" >&2
      exit 56
    fi
    case "${FETCH_HARN_VARIANT}" in
      http-500|http-502|http-503|http-504)
        if [ "$(wc -l < "${FETCH_HARN_FIXTURES}/downloads")" -eq 1 ]; then
          emit_status "${FETCH_HARN_VARIANT#http-}"
          exit 22
        fi ;;
      http2-404)
        # HTTP/2 reports a definitive 404 as curl exit 56, not 22.
        echo "curl: (56) The requested URL returned error: 404" >&2
        emit_status 404
        exit 56 ;;
      http-401|http-404|http-501|http-exhausted)
        code="${FETCH_HARN_VARIANT#http-}"
        [ "${code}" != exhausted ] || code=503
        emit_status "${code}"
        exit 22 ;;
      http-unreported|http-malformed)
        echo 'curl: (22) The requested URL returned error: 503' >&2
        [ "${FETCH_HARN_VARIANT}" != http-malformed ] || emit_status '503x'
        exit 22 ;;
    esac
    emit "${FETCH_HARN_FIXTURES}/archive" ;;
  *)
    if [ "${FETCH_HARN_VARIANT}" = head-discovery ]; then exit 22; fi
    echo "unexpected fake curl URL: ${url}" >&2; exit 9 ;;
esac
EOF
  printf '#!/usr/bin/env bash\nexit 0\n' > "${temp_root}/fake-bin/sleep"
  if [ "${artifact}" = harn-head-cli.tar.zst ]; then
    cat > "${temp_root}/fake-bin/uname" <<'EOF'
#!/usr/bin/env bash
case "${1:-}" in -m) echo "${FETCH_HARN_HOST_ARCH:-x86_64}" ;; *) echo Linux ;; esac
EOF
  fi
  chmod +x "${temp_root}/fake-bin/"*
  (
    cd "${temp_root}"
    PATH="${temp_root}/fake-bin:${PATH}" \
      GITHUB_TOKEN=fake-token \
      BURIN_HARN_FETCH_FORCE=1 \
      BURIN_HARN_PULL_REQUEST_CLI_RUN="${cli_run}" \
      BURIN_HARN_PULL_REQUEST_CLI_ARTIFACT="${artifact}" \
      FETCH_HARN_FIXTURES="${temp_root}/fixtures" \
      FETCH_HARN_VARIANT="${variant}" \
      FETCH_HARN_REAL_CURL="${real_curl}" \
      FETCH_HARN_HTTP_URL="${http_url}" \
      FETCH_HARN_HOST_ARCH="$([ "${variant}" = head-platform ] && echo aarch64 || echo x86_64)" \
      ./scripts/fetch-harn.sh > fetch.out 2>&1
  ) || status=$?
  case "${variant}" in
    consumer-missing-list|consumer-missing-count|consumer-partial)
      [ "${status}" -ne 0 ] && [ ! -f "${temp_root}/fixtures/downloads" ] \
        && grep -q 'incomplete consumer artifact census' "${temp_root}/fetch.out" \
        && grep -qx 'preserved installed binary' "${temp_root}/Sources/BurinCore/Resources/bin/harn" || return 1
      return 0 ;;
  esac
  if [ "${variant}" = consumer-ambiguous ]; then
    [ "${status}" -ne 0 ] && [ ! -f "${temp_root}/fixtures/downloads" ] \
      && grep -q 'ambiguous or undigested consumer CLI' "${temp_root}/fetch.out" || return 1
    return 0
  fi
  if [ "${variant}" = consumer-wrong-kind ]; then
    [ "${status}" -ne 0 ] && grep -q 'wrong artifact kind' "${temp_root}/fetch.out" || return 1
    return 0
  fi
  if [ "${variant}" = head-platform ]; then
    [ "${status}" -ne 0 ] && [ ! -f "${temp_root}/fixtures/downloads" ] \
      && grep -q 'Exact-head CI CLI is only available' "${temp_root}/fetch.out" || return 1
    return 0
  fi
  if [ "${variant}" = head-foreign ]; then
    [ "${status}" -ne 0 ] && [ ! -f "${temp_root}/fixtures/downloads" ] \
      && grep -q 'not a trusted same-repository CI build' "${temp_root}/fetch.out" || return 1
    return 0
  fi
  downloads="$(wc -l < "${temp_root}/fixtures/downloads" | tr -d ' ')"
  case "${variant}" in
    http-401|http-404|http2-404|http-501|http-unreported|http-malformed|http-exhausted)
      local expected_downloads=1
      [ "${variant}" != http-exhausted ] || expected_downloads=6
      [ "${status}" -ne 0 ] && [ "${downloads}" -eq "${expected_downloads}" ] \
        && grep -qx 'preserved installed binary' "${temp_root}/Sources/BurinCore/Resources/bin/harn" || {
        echo "::error::${variant}: unexpected retry or installation (status=${status}, downloads=${downloads})." >&2
        cat "${temp_root}/fetch.out" >&2
        return 1
      }
      return 0 ;;
  esac
  if [ "${status}" -eq 0 ] || ! grep -q "expected executable harn binary\|does not match its recorded digest" "${temp_root}/fetch.out"; then
    echo "::error::${variant}: fetch-harn did not reach its bundle verdict (status ${status})." >&2
    cat "${temp_root}/fetch.out" >&2
    return 1
  fi
  case "${variant}" in
    consumer)
      grep -q 'Downloaded harn-consumer-cli.tar.zst' "${temp_root}/fetch.out" \
        && grep -q 'expected executable harn binary' "${temp_root}/fetch.out" \
        && [ "${downloads}" -eq 1 ] || return 1 ;;
    transient)
      # The install step runs only after the retried download matched its digest and the bundle checks passed.
      grep -q 'expected executable harn binary' "${temp_root}/fetch.out" && [ "${downloads}" -eq 2 ] \
        && grep -q 'curl transport failure (exit 56, attempt 1/6)' "${temp_root}/fetch.out" || {
        echo "::error::a connection reset was not retried to success (downloads=${downloads})." >&2
        cat "${temp_root}/fetch.out" >&2
        return 1
      } ;;
    http-500|http-502|http-503|http-504|http-real503)
      local expected_code="${variant#http-}"
      [ "${variant}" != http-real503 ] || expected_code=503
      [ "${downloads}" -eq 2 ] && grep -q "curl HTTP failure (${expected_code}, attempt 1/6)" "${temp_root}/fetch.out" || {
        echo "::error::${variant}: transient HTTP failure did not reach the verified bundle (downloads=${downloads})." >&2
        cat "${temp_root}/fetch.out" >&2
        return 1
      } ;;
    http-realmetadata)
      [ "${downloads}" -eq 1 ] && grep -q 'curl HTTP failure (503, attempt 1/6)' "${temp_root}/fetch.out" || return 1 ;;
    mismatch|consumer-mismatch)
      grep -q 'does not match its recorded digest' "${temp_root}/fetch.out" && [ "${downloads}" -eq 1 ] || {
        echo "::error::a digest mismatch was retried or not refused (downloads=${downloads})." >&2
        cat "${temp_root}/fetch.out" >&2
        return 1
      } ;;
  esac
}

test_fetch_harn_pull_request_cli_retries_a_connection_reset() {
  test_fetch_harn_pull_request_cli_download_retries_transport_only transient
}

test_fetch_harn_pull_request_cli_never_retries_a_digest_mismatch() {
  test_fetch_harn_pull_request_cli_download_retries_transport_only mismatch
}

test_fetch_harn_pull_request_cli_retries_transient_http_errors() {
  local code
  for code in 500 502 503 504; do
    test_fetch_harn_pull_request_cli_download_retries_transport_only "http-${code}" || return $?
  done
}

test_fetch_harn_pull_request_cli_bounds_http_retries() {
  test_fetch_harn_pull_request_cli_download_retries_transport_only http-exhausted
}

test_fetch_harn_pull_request_cli_retries_a_real_http_response() {
  test_fetch_harn_pull_request_cli_download_retries_transport_only http-real503 || return $?
  test_fetch_harn_pull_request_cli_download_retries_transport_only http-realmetadata
}

test_fetch_harn_pull_request_cli_refuses_permanent_or_unmeasured_http_errors() {
  local variant
  for variant in http-401 http-404 http2-404 http-501 http-unreported http-malformed; do
    test_fetch_harn_pull_request_cli_download_retries_transport_only "${variant}" || return $?
  done
}

test_fetch_harn_discovers_exact_head_cli_for_a_full_repin() {
  test_fetch_harn_pull_request_cli_download_retries_transport_only head-discovery
}

test_fetch_harn_rejects_an_exact_head_cli_from_a_foreign_source() {
  test_fetch_harn_pull_request_cli_download_retries_transport_only head-foreign
}

test_fetch_harn_rejects_an_exact_head_cli_on_another_platform() {
  test_fetch_harn_pull_request_cli_download_retries_transport_only head-platform
}

test_fetch_harn_prefers_the_verified_consumer_cli() {
  test_fetch_harn_pull_request_cli_download_retries_transport_only consumer
}

test_fetch_harn_consumer_cli_refuses_digest_mismatch() {
  test_fetch_harn_pull_request_cli_download_retries_transport_only consumer-mismatch
}

test_fetch_harn_consumer_cli_refuses_wrong_manifest_kind() {
  test_fetch_harn_pull_request_cli_download_retries_transport_only consumer-wrong-kind
}

test_fetch_harn_consumer_cli_refuses_ambiguous_candidates() {
  test_fetch_harn_pull_request_cli_download_retries_transport_only consumer-ambiguous
}

test_fetch_harn_consumer_cli_requires_a_measured_absence() {
  test_fetch_harn_pull_request_cli_download_retries_transport_only consumer-missing-list
  test_fetch_harn_pull_request_cli_download_retries_transport_only consumer-missing-count
  test_fetch_harn_pull_request_cli_download_retries_transport_only consumer-partial
}

tests=(
  test_fetch_harn_prefers_the_verified_consumer_cli
  test_fetch_harn_consumer_cli_refuses_digest_mismatch
  test_fetch_harn_consumer_cli_refuses_wrong_manifest_kind
  test_fetch_harn_consumer_cli_refuses_ambiguous_candidates
  test_fetch_harn_consumer_cli_requires_a_measured_absence
  test_fetch_harn_rejects_an_exact_head_cli_on_another_platform
  test_fetch_harn_rejects_an_exact_head_cli_from_a_foreign_source
  test_fetch_harn_discovers_exact_head_cli_for_a_full_repin
  test_fetch_harn_pull_request_cli_retries_a_connection_reset
  test_fetch_harn_pull_request_cli_retries_transient_http_errors
  test_fetch_harn_pull_request_cli_retries_a_real_http_response
  test_fetch_harn_pull_request_cli_bounds_http_retries
  test_fetch_harn_pull_request_cli_refuses_permanent_or_unmeasured_http_errors
  test_fetch_harn_pull_request_cli_never_retries_a_digest_mismatch
  test_fetch_harn_preserves_package_refusals_and_checkout_scope
  test_fetch_harn_keeps_root_context_independent_of_capacity_and_order
  test_fetch_harn_fast_path
  test_fetch_harn_refuses_an_unknown_precompile_root
  test_fetch_harn_refuses_a_duplicate_precompile_root
  test_fetch_harn_download_retries_resume_partials
  test_fetch_harn_source_revision_fast_path
  test_fetch_harn_source_revision_installs_pinned_git
  test_fetch_harn_macos_source_pin_never_builds_without_explicit_authorization
  test_fetch_harn_macos_source_pin_builds_only_when_authorized
  test_fetch_harn_macos_source_pin_uses_matching_published_prebuilt
  test_fetch_harn_linux_source_pin_uses_matching_published_prebuilt_without_code_signing
  test_fetch_harn_source_pin_cannot_fall_back_to_version_only_after_download_failure
  test_fetch_harn_source_pin_survives_a_release_download_outage
  test_fetch_harn_source_pin_uses_actions_candidate_and_refuses_bad_evidence
  test_fetch_harn_linux_source_pin_prefers_qualified_candidate_before_building
  test_fetch_harn_macos_release_fallback_never_starts_cargo
  test_fetch_harn_linux_release_fallback_never_starts_cargo
  test_fetch_harn_source_revision_rejects_version_drift_before_build
  test_fetch_harn_source_revision_respects_cache_mode_build_dirs
  test_fetch_harn_version_only_projection_is_explicit
  test_released_action_ignores_source_pin
  test_fetch_harn_candidate_rehearsal_guards
  test_harnw_auto_fetches_stale_bundled_runtime
)
failed=0
for test_name in "${tests[@]}"; do
  set +e
  ( set -e; "${test_name}" )
  result=$?
  set -e
  if [ "${result}" -eq 0 ]; then
    printf 'PASS: %s\n' "${test_name}"
  else
    printf 'FAIL: %s\n' "${test_name}" >&2
    failed=$((failed + 1))
  fi
done
printf 'Runtime installation contracts: %s cases, %s failed\n' "${#tests[@]}" "${failed}"
[ "${failed}" -eq 0 ]
