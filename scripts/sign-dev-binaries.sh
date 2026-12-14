#!/usr/bin/env bash
set -euo pipefail

# Give local debug builds a stable code identity so the macOS Keychain stops
# re-prompting after every rebuild.
#
# SwiftPM and rustc ad-hoc sign local binaries, which makes their designated
# requirement a bare `cdhash`. A Keychain ACL records each trusted application
# by that requirement, so every rebuild reads as a brand new application and
# macOS asks for approval again. Worse, both toolchains derive the signing
# identifier from the build path, so each worktree is a distinct application
# too: N worktrees times M rebuilds is N*M approval prompts.
#
# Signing with a real identity replaces the cdhash requirement with an
# identifier-plus-anchor requirement that survives rebuilds, and the explicit
# `-i` pins the identifier so every worktree presents the same one. Both halves
# are required: a stable identifier under an ad-hoc signature still yields a
# cdhash requirement.
#
# This is a developer convenience for the local Keychain only. Release signing
# is owned by scripts/build-release.sh and the release workflow. CI uses an
# ad-hoc baseline without discovering certificates or accessing private keys.
# Neither path applies the hardened runtime: dev builds need `get-task-allow`.
#
# Usage:
#   sign-dev-binaries.sh [binary ...]          loose Swift/Rust `burin` binaries
#   sign-dev-binaries.sh --app-bundle <.app>   a dev app bundle and its nested code
#
# `--best-effort` makes the stable local identity optional, not the final
# signature. A missing or unusable identity falls back to ad-hoc signing after
# bundle mutations. Signing or verification failure still fails the build.

SCRIPT_SOURCE="${BASH_SOURCE[0]:-$0}"
REPO_ROOT="$(cd "$(dirname "${SCRIPT_SOURCE}")/.." && pwd)"
ENTITLEMENTS="${REPO_ROOT}/scripts/burin-dev.entitlements"

# One identifier for every lane. Distinct from the shipping `com.burin.code` so
# a signed dev build can never be mistaken for a release build. The app bundle,
# its bundled CLI helper, and the loose binaries all present this identifier,
# so one "Always Allow" covers the IDE and the TUI.
DEV_IDENTIFIER="${BURIN_DEV_SIGN_IDENTIFIER:-com.burin.code.dev}"

app_bundle=""
best_effort=false
candidates=()
while [[ $# -gt 0 ]]; do
  case "$1" in
    --app-bundle)
      [[ $# -ge 2 ]] || { echo "sign-dev-binaries.sh: --app-bundle needs a path" >&2; exit 2; }
      app_bundle="$2"
      shift 2
      ;;
    --best-effort)
      best_effort=true
      shift
      ;;
    *)
      candidates+=("$1")
      shift
      ;;
  esac
done

# Finalized code must remain runnable even without a stable local identity.
baseline_or_fail() {
  if [[ "${best_effort}" == true ]]; then
    SIGN_IDENTITY=-
    SIGN_IDENTITY_NAME='ad-hoc baseline'
    echo "sign-dev-binaries.sh: $1; applying a fresh ad-hoc signature (Keychain may re-prompt after rebuilds)."
    return 0
  fi
  echo "sign-dev-binaries.sh: $1" >&2
  exit 1
}

if [[ "$(uname -s)" != "Darwin" ]]; then
  echo "sign-dev-binaries.sh: not macOS, nothing to sign."
  exit 0
fi

if [[ ! -f "${ENTITLEMENTS}" ]]; then
  echo "sign-dev-binaries.sh: missing entitlements at ${ENTITLEMENTS}" >&2
  exit 1
fi

# Prints "<sign argument>\t<display name>". A local certificate is passed to
# codesign by SHA-1 so two certificates with similar names cannot be ambiguous.
# Developer ID Application first, matching the identity earlier `make sign-dev`
# runs used, then Apple Development, which every Xcode developer account has.
resolve_identity() {
  if [[ "${CI:-}" == true ]]; then
    printf '%s\t%s\n' - 'ad-hoc CI baseline'
    return 0
  fi
  if [[ -n "${BURIN_DEV_SIGN_IDENTITY:-}" ]]; then
    printf '%s\t%s\n' "${BURIN_DEV_SIGN_IDENTITY}" "${BURIN_DEV_SIGN_IDENTITY}"
    return 0
  fi

  local identities kind
  identities="$(security find-identity -v -p codesigning 2>/dev/null || true)"
  for kind in "Developer ID Application" "Apple Development"; do
    awk -F '"' -v kind="${kind}" '
      index($2, kind ":") == 1 {
        split($1, fields, " ")
        printf "%s\t%s\n", fields[2], $2
        found = 1
        exit
      }
      END { exit found ? 0 : 1 }
    ' <<< "${identities}" && return 0
  done
  return 0
}

identity_line="$(resolve_identity)"
SIGN_IDENTITY="${identity_line%%$'\t'*}"
SIGN_IDENTITY_NAME="${identity_line#*$'\t'}"
if [[ -z "${SIGN_IDENTITY}" ]]; then
  if [[ "${best_effort}" == true ]]; then
    baseline_or_fail "no Developer ID Application or Apple Development certificate found"
  else
    cat >&2 <<'EOF'
sign-dev-binaries.sh: no Developer ID Application or Apple Development certificate found.

Install one from Xcode (Settings > Accounts) or developer.apple.com, or point
this at a specific identity:

    BURIN_DEV_SIGN_IDENTITY="Apple Development: ..." make sign-dev

`BURIN_DEV_SIGN_IDENTITY=-` signs ad-hoc. That verifies this script's plumbing
but does NOT stop the Keychain prompts, because an ad-hoc signature always has
a cdhash designated requirement.
EOF
    exit 1
  fi
fi

# sign_code <path> <identifier> [extra codesign args...]
sign_code() {
  local target="$1" identifier="$2"
  shift 2
  # No --options runtime: the hardened runtime strips get-task-allow and stops
  # lldb from attaching to a local debug build.
  if ! codesign --force \
    --sign "${SIGN_IDENTITY}" \
    --identifier "${identifier}" \
    "$@" \
    "${target}" 2>&1; then
    if [[ "${SIGN_IDENTITY}" == - ]]; then
      echo "sign-dev-binaries.sh: mandatory ad-hoc signing failed for ${target}." >&2
      exit 1
    fi
    cat >&2 <<EOF

sign-dev-binaries.sh: codesign failed for ${target}.

If this is the first time this machine has signed with this identity, macOS
asks for permission to use the private key. Click "Always Allow" on that
prompt (not "Allow") so later runs stay unattended, then run this again.

If no prompt appeared, confirm the identity is present and valid:

    security find-identity -v -p codesigning
EOF
    exit 1
  fi
}

# Verify the identifier and report the designated requirement for one target.
report_code() {
  local target="$1" identifier="$2"
  shift 2
  codesign --verify --strict "$@" "${target}"

  local actual_identifier requirement
  actual_identifier="$(codesign -dv "${target}" 2>&1 | sed -n 's/^Identifier=//p')"
  if [[ "${actual_identifier}" != "${identifier}" ]]; then
    echo "sign-dev-binaries.sh: expected identifier ${identifier}, got ${actual_identifier}" >&2
    exit 1
  fi

  # An ad-hoc signature prints "# designated => ..."; a real identity prints it
  # without the comment marker. Accept both so the cdhash guard below cannot be
  # silently skipped.
  requirement="$(codesign -d -r- "${target}" 2>&1 | sed -n 's/^#* *designated => //p')"
  echo "    ${target}"
  if [[ "${requirement}" == cdhash* ]]; then
    echo "      WARNING: designated requirement is still cdhash-based, so Keychain"
    echo "      prompts will keep recurring. This is expected only for an ad-hoc"
    echo "      identity; use a Developer ID Application or Apple Development"
    echo "      certificate for the fix."
  else
    echo "      designated => ${requirement}"
  fi
}

# Qualify an optional identity before modifying any selected code. The same
# baseline policy applies to app bundles and loose developer executables.
prepare_identity() {
  if [[ "${SIGN_IDENTITY}" != - ]]; then
    probe_dir="$(mktemp -d)"
    cp /usr/bin/true "${probe_dir}/probe"
    if ! codesign --force --sign "${SIGN_IDENTITY}" "${probe_dir}/probe" >/dev/null 2>&1; then
      rm -rf "${probe_dir}"
      baseline_or_fail "the identity ${SIGN_IDENTITY_NAME} cannot sign"
    else
      rm -rf "${probe_dir}"
    fi
  fi
}

if [[ -n "${app_bundle}" ]]; then
  if [[ ! -d "${app_bundle}/Contents/MacOS" ]]; then
    echo "sign-dev-binaries.sh: ${app_bundle} is not an app bundle" >&2
    exit 1
  fi
  # Re-signing nested code invalidates the outer signature. Once modification
  # starts, a signing failure must fail rather than leave a half-signed app.
  prepare_identity

  echo "==> Signing dev app bundle as ${DEV_IDENTIFIER}"
  echo "    identity: ${SIGN_IDENTITY_NAME}"
  # Nested code is sealed into the bundle signature, so it is signed first.
  # Each bundled runtime executable keeps its own identifier; the CLI helper is
  # the same `burin` program the TUI runs, so it shares the dev identifier.
  if [[ -d "${app_bundle}/Contents/Resources/bin" ]]; then
    while IFS= read -r -d '' runtime_bin; do
      sign_code "${runtime_bin}" "${DEV_IDENTIFIER}.$(basename "${runtime_bin}")"
    done < <(find "${app_bundle}/Contents/Resources/bin" -type f -perm -u+x -print0)
  fi
  if [[ -d "${app_bundle}/Contents/Helpers" ]]; then
    while IFS= read -r -d '' helper; do
      sign_code "${helper}" "${DEV_IDENTIFIER}" --entitlements "${ENTITLEMENTS}"
    done < <(find "${app_bundle}/Contents/Helpers" -type f -perm -u+x -print0)
  fi
  if [[ -d "${app_bundle}/Contents/Frameworks/Sparkle.framework" ]]; then
    # shellcheck source=scripts/host-core/bundle.sh
    . "${REPO_ROOT}/scripts/host-core/bundle.sh"
    sparkle_framework_sign "${app_bundle}" "${SIGN_IDENTITY}"
  fi
  host_core_library="${app_bundle}/Contents/Frameworks/libburin_host_core_ffi.dylib"
  if [[ -f "${host_core_library}" ]]; then
    sign_code "${host_core_library}" "${DEV_IDENTIFIER}.hostcore"
    report_code "${host_core_library}" "${DEV_IDENTIFIER}.hostcore"
  fi
  # Keep the bundle and signing identities aligned without using shipping credentials.
  /usr/bin/plutil -replace CFBundleIdentifier -string "${DEV_IDENTIFIER}" "${app_bundle}/Contents/Info.plist"
  sign_code "${app_bundle}" "${DEV_IDENTIFIER}" --entitlements "${ENTITLEMENTS}"
  report_code "${app_bundle}" "${DEV_IDENTIFIER}" --deep
  exit 0
fi

# `.build/debug` is a symlink to the arch-specific directory, and a caller may
# pass a path explicitly, so dedupe on the resolved path before signing.
used_defaults=false
if [[ ${#candidates[@]} -eq 0 ]]; then
  used_defaults=true
  candidates+=("${REPO_ROOT}/.build/debug/burin")
  candidates+=("${REPO_ROOT}/.build/release/burin")
  rust_target="${CARGO_TARGET_DIR:-${REPO_ROOT}/crates/burin-tui/target}"
  candidates+=("${rust_target}/debug/burin")
  candidates+=("${rust_target}/release/burin")
fi

resolved=()
for candidate in "${candidates[@]}"; do
  [[ -f "${candidate}" ]] || continue
  real="$(python3 -c 'import os,sys; print(os.path.realpath(sys.argv[1]))' "${candidate}")"
  duplicate=false
  for seen in ${resolved[@]+"${resolved[@]}"}; do
    if [[ "${seen}" == "${real}" ]]; then
      duplicate=true
      break
    fi
  done
  "${duplicate}" || resolved+=("${real}")
done

if [[ ${#resolved[@]} -eq 0 ]]; then
  if [[ "${used_defaults}" == true ]]; then
    echo "sign-dev-binaries.sh: no local burin binaries found; build one first."
    echo "  looked for Swift .build/{debug,release}/burin and Rust target/{debug,release}/burin"
  else
    echo "sign-dev-binaries.sh: none of the given paths exist: ${candidates[*]}"
  fi
  exit 0
fi

echo "==> Signing ${#resolved[@]} dev binary(ies) as ${DEV_IDENTIFIER}"
prepare_identity
echo "    identity: ${SIGN_IDENTITY_NAME}"

for binary in "${resolved[@]}"; do
  sign_code "${binary}" "${DEV_IDENTIFIER}" --entitlements "${ENTITLEMENTS}"
  report_code "${binary}" "${DEV_IDENTIFIER}"
done

if [[ "${SIGN_IDENTITY}" == - ]]; then
  echo '==> Done. The ad-hoc signature is valid; stable Keychain trust requires a local certificate.'
else
  echo "==> Done. Approve the Keychain prompt once with \"Always Allow\";"
  echo "    every worktree's rebuild now presents this same identity."
fi
