#!/usr/bin/env bash
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
signer="$root/scripts/sign-dev-binaries.sh"
if [[ "$(uname -s)" != Darwin ]]; then
  echo 'Darwin debug-signing and kernel-launch controls are explicitly unmeasured'
  exit 0
fi
tmp="$(mktemp -d "${TMPDIR:-/tmp}/burin-dev-signing.XXXXXX")"
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/tools"
cat > "$tmp/tools/security" <<'SH'
#!/usr/bin/env bash
printf 'called\n' >> "${SIGNING_SECURITY_CENSUS:?}"
exit 0
SH
chmod +x "$tmp/tools/security"
export SIGNING_SECURITY_CENSUS="$tmp/security-census"

fail() { echo "test-sign-dev-binaries: $*" >&2; exit 1; }

invalidate_code() {
  # System true has no load-command padding for another rpath. Replace its
  # existing build command instead, reaching the same invalidated Mach-O seal
  # without compiling a larger fixture or changing executable instructions.
  xcrun vtool -set-build-version macos 14.0 14.0 -replace -output "$1" "$1"
  if /usr/bin/codesign --verify --strict "$1" >/dev/null 2>&1; then
    fail 'Mach-O mutation did not invalidate the baseline signature'
  fi
}

make_invalid_bundle() {
  local app="$1"
  mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources/bin" \
    "$app/Contents/Helpers" "$app/Contents/Frameworks"
  cp /usr/bin/true "$app/Contents/MacOS/burin"
  cp /usr/bin/true "$app/Contents/Resources/bin/harn"
  cp /usr/bin/true "$app/Contents/Helpers/burin"
  # This small Mach-O exercises the framework-signing slot, not dylib loading.
  cp /usr/bin/true "$app/Contents/Frameworks/libburin_host_core_ffi.dylib"
  ln -s harn "$app/Contents/Resources/bin/harn-lsp"
  plutil -create xml1 "$app/Contents/Info.plist"
  plutil -insert CFBundleExecutable -string burin "$app/Contents/Info.plist"
  plutil -insert CFBundleIdentifier -string com.burin.signing.fixture "$app/Contents/Info.plist"
  plutil -insert CFBundlePackageType -string APPL "$app/Contents/Info.plist"
  /usr/bin/codesign --force --sign - "$app" >/dev/null 2>&1
  /usr/bin/codesign --verify --deep --strict "$app"
  invalidate_code "$app/Contents/MacOS/burin"
  if /usr/bin/codesign --verify --strict "$app" >/dev/null 2>&1; then
    fail 'Mach-O mutation did not invalidate the baseline signature'
  fi
}

assert_runnable_bundle() {
  local app="$1"
  /usr/bin/codesign --verify --deep --strict "$app" || fail 'final bundle signature is invalid'
  "$app/Contents/MacOS/burin" || fail 'the finalized executable cannot launch'
  "$app/Contents/Helpers/burin" || fail 'the finalized helper cannot launch'
  "$app/Contents/Resources/bin/harn-lsp" || fail 'the finalized runtime alias cannot launch'
  [[ "$(plutil -extract CFBundleIdentifier raw "$app/Contents/Info.plist")" == com.burin.code.dev ]] ||
    fail 'bundle and development signing identities diverged'
}

app="$tmp/ci.app"
make_invalid_bundle "$app"
CI=true BURIN_DEV_SIGN_IDENTITY=must-not-use-a-certificate PATH="$tmp/tools:$PATH" \
  "$signer" --app-bundle "$app" --best-effort
[[ ! -e "$SIGNING_SECURITY_CENSUS" ]] || fail 'CI queried Keychain identities'
assert_runnable_bundle "$app"
printf 'DEBUG_SIGNING_CONTROL ci=adhoc security_reads=0 final_launch=success\n'

app="$tmp/no-certificate.app"
make_invalid_bundle "$app"
CI=false BURIN_DEV_SIGN_IDENTITY= PATH="$tmp/tools:$PATH" \
  "$signer" --app-bundle "$app" --best-effort
[[ -s "$SIGNING_SECURITY_CENSUS" ]] || fail 'missing-certificate branch was not reached'
assert_runnable_bundle "$app"
printf 'DEBUG_SIGNING_CONTROL local_certificate=absent baseline_launch=success\n'

app="$tmp/unusable-certificate.app"
make_invalid_bundle "$app"
CI=false BURIN_DEV_SIGN_IDENTITY=burin-fixture-certificate-that-does-not-exist \
  "$signer" --app-bundle "$app" --best-effort
assert_runnable_bundle "$app"
printf 'DEBUG_SIGNING_CONTROL optional_certificate=unusable baseline_launch=success\n'

binary="$tmp/loose-burin"
cp /usr/bin/true "$binary"
invalidate_code "$binary"
security_reads="$(wc -l < "$SIGNING_SECURITY_CENSUS")"
CI=true BURIN_DEV_SIGN_IDENTITY=must-not-use-a-certificate PATH="$tmp/tools:$PATH" \
  "$signer" --best-effort "$binary" "$binary"
[[ "$(wc -l < "$SIGNING_SECURITY_CENSUS")" == "$security_reads" ]] || fail 'loose CI signing queried Keychain'
/usr/bin/codesign --verify --strict "$binary"
"$binary" || fail 'loose finalized executable cannot launch'
printf 'DEBUG_SIGNING_CONTROL loose_ci=adhoc final_launch=success\n'

# The mandatory signature and final verification must fail closed. These shims
# keep real code signing for all successful calls and inject one named refusal.
cat > "$tmp/tools/codesign" <<'SH'
#!/usr/bin/env bash
if [[ "${SIGNING_FAILURE:-}" == sign && "$1" == --force ]]; then exit 23; fi
if [[ "${SIGNING_FAILURE:-}" == verify && "$1" == --verify ]]; then exit 24; fi
exec /usr/bin/codesign "$@"
SH
chmod +x "$tmp/tools/codesign"
for refusal in sign verify; do
  app="$tmp/$refusal.app"
  make_invalid_bundle "$app"
  if CI=true SIGNING_FAILURE="$refusal" PATH="$tmp/tools:$PATH" \
    "$signer" --app-bundle "$app" --best-effort > "$tmp/$refusal.log" 2>&1; then
    fail "$refusal refusal was reported as a successful finalized bundle"
  fi
done
printf 'DEBUG_SIGNING_CONTROL signing_refusal=failed verification_refusal=failed\n'
echo 'test-sign-dev-binaries: OK'
