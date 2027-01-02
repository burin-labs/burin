#!/usr/bin/env bash
# Runs a test command where it cannot find a real key of the person running it.
# `make test` and `make swift-test` use it.
#
# The command gets an empty home, where Burin also looks for its settings, and
# only the variables named below. Cargo keeps its own home for compiling; the
# programs it runs are not told where that is. CI has nobody's keys, and runs
# the command as it is.
set -u

[ -z "${CI:-}" ] || exec "$@"

home=$(mktemp -d "${TMPDIR:-/tmp}/burin-tests.XXXXXX") || exit 1
trap 'rm -rf "$home"' EXIT

pass=(
  # Apple's libraries ask the account for its home unless the second is set.
  "HOME=$home" "CFFIXED_USER_HOME=$home" "BURIN_SKIP_KEYCHAIN=1" "BURIN_TEST_KEYS_ONLY=1"
  "CARGO_HOME=${CARGO_HOME:-$HOME/.cargo}" "RUSTUP_HOME=${RUSTUP_HOME:-$HOME/.rustup}"
)
for target in AARCH64_APPLE_DARWIN X86_64_APPLE_DARWIN AARCH64_UNKNOWN_LINUX_GNU X86_64_UNKNOWN_LINUX_GNU; do
  pass+=("CARGO_TARGET_${target}_RUNNER=/usr/bin/env -u CARGO_HOME")
done
while IFS= read -r name; do
  case "$name" in
    *KEY | *KEY_ID | *TOKEN | *SECRET* | *PASSWORD | *ENV_FILE | *DOTENV_PATH) continue ;;
    HOME | CARGO_HOME | RUSTUP_HOME | BURIN_HOME | BURIN_TUI_CONFIG_DIR | BURIN_SKIP_KEYCHAIN | BURIN_TEST_KEYS_ONLY) continue ;;
    PATH | TMPDIR | USER | LOGNAME | SHELL | TERM | LANG | LC_* | TZ) ;;
    CARGO_* | RUST* | SCCACHE_* | CC | CXX | CFLAGS | CXXFLAGS | DEVELOPER_DIR | SDKROOT | PKG_CONFIG* | MAKE*) ;;
    GIT_CONFIG_COUNT | GIT_CONFIG_KEY_* | GIT_CONFIG_VALUE_*) ;;
    # Some of these name a settings or key file of the person. Of the paths,
    # only those to a program, its source or a cache are kept.
    # The network rules under test must not depend on the person's shell.
    HARN_CONFIG_* | HARN_EGRESS_*) continue ;;
    # Temporary files of scripts/test-cross-process-metadata.sh.
    BURIN_METADATA_INTEROP_ROOT | BURIN_METADATA_INTEROP_READY | BURIN_METADATA_INTEROP_START) ;;
    BURIN_*BIN | BURIN_*BINARY | BURIN_*SOURCE* | BURIN_*REPO* | BURIN_*CACHE* | HARN_BIN | HARN_BINARY | HARN_CACHE_DIR) ;;
    BURIN_* | HARN_*) case "${!name}" in */* | '~'*) continue ;; esac ;;
    PROPTEST_*) ;;
    *) continue ;;
  esac
  pass+=("$name=${!name}")
done < <(compgen -e)
env -i "${pass[@]}" "$@"
