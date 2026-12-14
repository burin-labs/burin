#!/usr/bin/env bash
set -euo pipefail

# `harnw`'s auto-fetch fallback exists for a real reason: a checkout with no
# runtime has to bootstrap itself. The mistake was making it silent and
# repeated. `./scripts/fetch-harn.sh` can exit 0 while leaving the pin
# unmatched, and the old fallback answered that by re-downloading on every
# single command, describing every cause with one generic sentence. The
# breakage was observable only as latency (#6323).
#
# These cases pin the three outcomes apart: bootstrap still works, a fetch that
# reports success without repairing the pin is named as a fail-open and costs
# one fetch rather than one per command, and a fetch that fails loudly stays
# retryable because that is usually a network blip.

repo_root="$(cd "$(dirname "$0")/../.." && pwd)"
tmp_dir="$(mktemp -d "${TMPDIR:-/tmp}/burin-harnw-auto-fetch-diagnosis.XXXXXX")"
trap 'rm -rf "${tmp_dir}"' EXIT

fail() {
  echo "$1" >&2
  shift
  for extra in "$@"; do
    printf '%s\n' "--- ${extra}" >&2
    cat "${extra}" >&2 || true
  done
  exit 1
}

# A checkout-shaped fixture: real harnw, a pinned version, a PATH harn that
# never matches (so the PATH branch cannot mask the bundled one), and a
# fetch-harn.sh stub that records every invocation and never touches the
# network.
#
# $1 fixture name, $2 bundled runtime state (stale|absent),
# $3 fetch behaviour (repairs|reports-success|fails)
make_fixture() {
  local name="$1" bundled="$2" behaviour="$3"
  local root="${tmp_dir}/${name}"

  mkdir -p "${root}/scripts/lib" "${root}/Sources/BurinCore/Resources/bin" "${root}/fake-bin"
  cp "${repo_root}/scripts/harnw" "${root}/scripts/harnw"
  ln -s "${repo_root}/scripts/run-parallel-checks.ts" "${root}/scripts/run-parallel-checks.ts"
  cp "${repo_root}/scripts/lib/harn-run-source.js" "${root}/scripts/lib/harn-run-source.js"
  cp "${repo_root}/scripts/lib/harn-release-artifact.sh" "${root}/scripts/lib/harn-release-artifact.sh"
  cp "${repo_root}/scripts/lib/harn-pin-status.sh" "${root}/scripts/lib/harn-pin-status.sh"
  cp "${repo_root}/scripts/lib/harn-test-pipeline-input.cjs" "${root}/scripts/lib/harn-test-pipeline-input.cjs"
  cp "${repo_root}/scripts/lib/harn-version.sh" "${root}/scripts/lib/harn-version.sh"
  chmod +x "${root}/scripts/harnw"
  printf 'v0.10.20\n' > "${root}/.harn-version"

  if [[ "${bundled}" == "stale" ]]; then
    write_fake_runtime "${root}/Sources/BurinCore/Resources/bin/harn" 0.10.19
  fi
  write_fake_runtime "${root}/fake-bin/harn" 0.0.0

  cat > "${root}/scripts/fetch-harn.sh" <<EOF
#!/usr/bin/env bash
set -euo pipefail
printf 'invoked\n' >> "${root}/fetch.log"
case "${behaviour}" in
  repairs)
    mkdir -p Sources/BurinCore/Resources/bin
    cp "${root}/pinned-harn" Sources/BurinCore/Resources/bin/harn
    chmod +x Sources/BurinCore/Resources/bin/harn
    . "${root}/scripts/lib/harn-release-artifact.sh"
    harn_release_receipt_write_verified \
      Sources/BurinCore/Resources/bin/harn \
      v0.10.20 \
      test-target \
      aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
    ;;
  # The observed fail-open: report success, repair nothing.
  reports-success) ;;
  fails)
    echo "download failed" >&2
    exit 1
    ;;
esac
EOF
  chmod +x "${root}/scripts/fetch-harn.sh"
  write_fake_runtime "${root}/pinned-harn" 0.10.20

  printf '%s' "${root}"
}

write_fake_runtime() {
  local path="$1" version="$2"
  cat > "${path}" <<EOF
#!/usr/bin/env bash
case "\${1:-}" in
  --version|-V) printf 'harn %s\n' "${version}" ;;
  version)
    if [[ "\${2:-}" == "--json" ]]; then
      printf '%s\n' '{"schemaVersion":1,"ok":true,"data":{"name":"harn-cli","version":"${version}","description":"fixture","source_revision":null},"error":null,"warnings":[]}'
    else
      exit 64
    fi
    ;;
  *) printf 'fake harn %s\n' "${version}" ;;
esac
EOF
  chmod +x "${path}"
}

run_harnw() {
  local root="$1" label="$2"
  (
    cd "${root}"
    unset BURIN_HARNW_AUTO_FETCH_ATTEMPTED
    PATH="${root}/fake-bin:${PATH}" ./scripts/harnw -V \
      > "${root}/${label}.out" 2> "${root}/${label}.err"
  )
}

fetch_count() {
  local root="$1"
  [[ -f "${root}/fetch.log" ]] || { printf '0'; return 0; }
  grep -c invoked "${root}/fetch.log"
}

diagnosis_file() {
  printf '%s/.harn/harnw-auto-fetch-diagnosis' "$1"
}

# 1. Control: a checkout with no bundled runtime must still bootstrap, and must
#    be described as "not installed yet" rather than as a broken install.
root="$(make_fixture bootstrap absent repairs)"
if ! run_harnw "${root}" bootstrap; then
  fail "a fresh checkout with no runtime must still bootstrap" "${root}/bootstrap.err"
fi
if [[ "$(cat "${root}/bootstrap.out")" != "harn 0.10.20" ]]; then
  fail "bootstrap did not run through the fetched runtime" "${root}/bootstrap.out"
fi
if ! grep -q 'is not installed at .*Resources/bin/harn yet' "${root}/bootstrap.err"; then
  fail "bootstrap fallback did not say why it was fetching" "${root}/bootstrap.err"
fi
if [[ -e "$(diagnosis_file "${root}")" ]]; then
  fail "a successful bootstrap must not record a fail-open diagnosis"
fi

# 2. Control: a stale runtime that the fetch does repair stays quiet about
#    fail-opens and hands off through the repaired runtime.
root="$(make_fixture repaired stale repairs)"
if ! run_harnw "${root}" repaired; then
  fail "a repairable stale runtime must still be repaired" "${root}/repaired.err"
fi
if [[ "$(cat "${root}/repaired.out")" != "harn 0.10.20" ]]; then
  fail "repair did not hand off through the pinned runtime" "${root}/repaired.out"
fi
if [[ "$(fetch_count "${root}")" != "1" ]]; then
  fail "repair should fetch exactly once"
fi
if grep -q 'fail-open' "${root}/repaired.err"; then
  fail "a healthy repair must not be reported as a fail-open" "${root}/repaired.err"
fi
if [[ -e "$(diagnosis_file "${root}")" ]]; then
  fail "a successful repair must not record a fail-open diagnosis"
fi

# 3. The defect: fetch-harn.sh exits 0 and leaves the pin unmatched. That must
#    be named as a fail-open, not absorbed.
root="$(make_fixture failopen stale reports-success)"
if run_harnw "${root}" first; then
  fail "harnw must not succeed when the fetch repaired nothing" "${root}/first.err"
fi
if ! grep -q 'fail-open' "${root}/first.err"; then
  fail "a fetch that reported success without repairing must be named a fail-open" "${root}/first.err"
fi
if ! grep -q 'frozen Harn install is broken' "${root}/first.err"; then
  fail "the fail-open must be distinguished from an unbootstrapped checkout" "${root}/first.err"
fi
if [[ ! -f "$(diagnosis_file "${root}")" ]]; then
  fail "the fail-open diagnosis must be recorded for the next invocation"
fi
if [[ "$(fetch_count "${root}")" != "1" ]]; then
  fail "the first invocation should have fetched exactly once"
fi

# 4. The cost is paid once, not once per command.
if run_harnw "${root}" second; then
  fail "harnw must keep failing while the frozen install is broken" "${root}/second.err"
fi
if [[ "$(fetch_count "${root}")" != "1" ]]; then
  fail "a recorded fail-open must not be re-fetched on every command"
fi
if ! grep -q 'already ran in this checkout and did not repair it' "${root}/second.err"; then
  fail "the repeat invocation must report the recorded diagnosis" "${root}/second.err"
fi

# 5. A fetch that fails loudly is already legible and usually transient, so it
#    must stay retryable rather than wedging the checkout.
root="$(make_fixture loudfail stale fails)"
if run_harnw "${root}" first; then
  fail "harnw must not succeed when the fetch failed" "${root}/first.err"
fi
if [[ -e "$(diagnosis_file "${root}")" ]]; then
  fail "a loudly failing fetch must not be recorded as a fail-open"
fi
if run_harnw "${root}" second; then
  fail "harnw must not succeed when the fetch failed" "${root}/second.err"
fi
if [[ "$(fetch_count "${root}")" != "2" ]]; then
  fail "a loudly failing fetch must stay retryable on the next invocation"
fi

echo "harnw auto-fetch diagnosis tests passed"
