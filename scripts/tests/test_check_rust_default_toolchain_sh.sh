#!/usr/bin/env bash
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
check="${root}/scripts/fleet/check-rust-default-toolchain.sh"
tmp="$(mktemp -d)"
trap 'rm -rf "${tmp}"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }

printf '[toolchain]\nchannel = "1.99.1"\ncomponents = ["rustfmt"]\n' > "${tmp}/pin.toml"
mkdir "${tmp}/home" "${tmp}/bin"

# A rustup stub whose default and installed list come from the environment.
cat > "${tmp}/bin/rustup" <<'EOF'
#!/usr/bin/env bash
case "$1" in
  default) [ -z "${STUB_DEFAULT:-}" ] || echo "${STUB_DEFAULT} (default)" ;;
  toolchain) echo "${STUB_DEFAULT:-}"; echo "stable-aarch64-apple-darwin" ;;
esac
EOF
chmod +x "${tmp}/bin/rustup"

run() { HOME="${tmp}/home" PATH="${tmp}/bin:/usr/bin:/bin" STUB_DEFAULT="$1" bash "${check}" --pin-file "${tmp}/pin.toml"; }

out="$(run 1.99.1-aarch64-apple-darwin 2>&1)" || fail "a default equal to the pin must pass: ${out}"
[[ "${out}" == *"default=1.99.1-aarch64-apple-darwin pinned=1.99.1"* ]] || fail "the report must name the default and the pin: ${out}"

# Negative control: the stale default that failed a release qualification.
if out="$(run 1.95.0-aarch64-apple-darwin 2>&1)"; then fail "a stale default must fail"; fi
[[ "${out}" == *"TOOLCHAIN_DEFAULT_MISMATCH"* && "${out}" == *"1.95.0-aarch64-apple-darwin"* && "${out}" == *"pins 1.99.1"* ]] \
  || fail "the mismatch must name the host, the stale default and the pin: ${out}"

# A pin prefix is not a match: 1.99.10 must not satisfy 1.99.1.
if run 1.99.10-aarch64-apple-darwin >/dev/null 2>&1; then fail "1.99.10 must not satisfy a 1.99.1 pin"; fi

# No default at all.
if run "" >/dev/null 2>&1; then fail "an unset default must fail"; fi

# No rustup on PATH.
rm "${tmp}/bin/rustup"
if out="$(HOME="${tmp}/home" PATH="/usr/bin:/bin" bash "${check}" --pin-file "${tmp}/pin.toml" 2>&1)"; then fail "a host without rustup must fail"; fi
[[ "${out}" == *"TOOLCHAIN_NO_RUSTUP"* ]] || fail "the missing rustup must be named: ${out}"

# An unreadable pin is a usage error, not a pass.
status=0
HOME="${tmp}/home" PATH="/usr/bin:/bin" bash "${check}" --pin-file "${tmp}/missing.toml" >/dev/null 2>&1 || status=$?
[ "${status}" -eq 2 ] || fail "an unreadable pin must exit 2, got ${status}"

# The repository's own pin parses.
out="$(HOME="${tmp}/home" PATH="/usr/bin:/bin" bash "${check}" 2>&1 || true)"
[[ "${out}" != *"TOOLCHAIN_PIN_UNREADABLE"* ]] || fail "the repository pin must be readable by the check: ${out}"

echo "rust default toolchain check: match, stale default, prefix, unset, no rustup and unreadable pin controls passed"
