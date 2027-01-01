#!/usr/bin/env bash
set -euo pipefail

repo_root="$(cd "$(dirname "$0")/../.." && pwd)"
source "$repo_root/scripts/tests/lib/git-fixture.sh"
# shellcheck source=scripts/lib/copy-source-tree.sh
source "$repo_root/scripts/lib/copy-source-tree.sh"

git_fixture_detach_from_hook_env

unset BURIN_PIPELINE BURIN_PROVIDER_CATALOG HARN_HOST_PROVIDERS_CONFIG
tmp_dir="$(mktemp -d)"
trap 'git_fixture_cleanup "$tmp_dir"' EXIT
# Every fixture package doctor appends the directory it was asked to inspect
# here, so a test can prove the doctor ran rather than assuming the projector
# called it.
export FAKE_HARN_DOCTOR_LOG="$tmp_dir/harn-doctor-invocations"
: > "$FAKE_HARN_DOCTOR_LOG"

# A bootstrapped checkout carries the projected Harn package generation that
# the bundled pipelines import; install-tui.sh refuses to build a dead install
# without it (#8706). Synthetic checkouts get a minimal, well-formed projection
# rather than a copy of the real multi-megabyte one. Installs that must prove
# the real packages are staged run from $repo_root instead.
stage_fixture_resources() {
  local resources="$1"
  local state="$resources/harn-package-state"
  # A complete resources root, not just the package state: install-tui.sh
  # copies pipelines, the provider catalog and providers.toml too. A fixture
  # missing them refuses for that reason instead of the one under test, which
  # would make a guard's negative control pass without the guard.
  mkdir -p "$resources"
  copy_source_tree "$repo_root/Sources/BurinCore/Resources" pipelines "$resources"
  copy_source_tree "$repo_root/Sources/BurinCore/Resources" provider-catalog "$resources"
  cp "$repo_root/Sources/BurinCore/Resources/providers.toml" "$resources/providers.toml"
  local generation="generation-fixture"
  # A real generation holds package trees. Give the fixture one with a file in
  # it: git does not track empty directories, and a fixture committed into a
  # git worktree would otherwise lose `packages/` entirely.
  mkdir -p "$state/project" \
    "$state/state/package-generations/$generation/packages/harn-fixture-connector/src"
  printf 'pub fn fixture() {}\n' \
    > "$state/state/package-generations/$generation/packages/harn-fixture-connector/src/lib.harn"
  printf 'version = 5\n' > "$state/project/harn.lock"
  printf 'generation = "%s"\n' "$generation" > "$state/state/package-current.toml"
  : > "$state/state/package-generation.lock"
  printf 'generation = "%s"\n' "$generation" \
    > "$state/state/package-generations/$generation/generation.toml"
  printf 'version = 5\n' > "$state/state/package-generations/$generation/harn.lock"
  : > "$state/state/package-generations/$generation/lease.lock"
  cp "$repo_root/Sources/BurinCore/Resources/harn-runtime.toml" "$resources/harn-runtime.toml"
  cp "$repo_root/Sources/BurinCore/Resources/harn-static-check-capabilities.json" "$resources/harn-static-check-capabilities.json"
  # The installer runs Harn's own `package doctor` over the staged packages and
  # goes by its exit code. A synthetic fixture has
  # no real packages for the real doctor to bless, so it gets a stub at the
  # location the installer looks for one. The stub records every invocation so
  # a test can prove the doctor actually ran, and answers whatever verdict the
  # calling test asks for; it never decides anything itself.
  mkdir -p "$resources/bin"
  cat > "$resources/bin/harn" <<'DOCTOR'
#!/usr/bin/env bash
set -euo pipefail
if [[ "${1:-}" != "package" || "${2:-}" != "doctor" ]]; then
  echo "fake harn: unexpected invocation: $*" >&2
  exit 2
fi
printf '%s\n' "$PWD" >> "${FAKE_HARN_DOCTOR_LOG:?fake harn needs FAKE_HARN_DOCTOR_LOG}"
if [[ "${FAKE_HARN_DOCTOR_OK:-1}" == "1" ]]; then
  printf '{"ok":true,"diagnostics":[]}\n'
  exit 0
fi
printf '%s\n' '{"ok":false,"diagnostics":[{"code":"package-not-materialized","message":"package-not-materialized: the generation has no materialized package tree"}]}'
exit 1
DOCTOR
  chmod +x "$resources/bin/harn"
}

stage_fixture_cargo_owner() {
  local root="$1"
  mkdir -p "$root/crates/burin-tui"
  cp "$repo_root/Makefile" "$root/"
  cp "$repo_root/crates/burin-tui/rust-toolchain.toml" "$root/crates/burin-tui/"
}

# The projection is gitignored build output, so whether this checkout has one
# depends on ambient state: a developer machine that ran fetch-harn.sh has it,
# a lint-only CI job does not. The staging mechanism must be tested either way,
# so installs that run from $repo_root take a synthetic projection when the
# real one is absent. Only the real one can prove the actual connector packages
# are staged, so that assertion is gated and the mode is announced.
real_package_state="$repo_root/Sources/BurinCore/Resources/harn-package-state"
if [[ -f "$real_package_state/state/package-current.toml" ]]; then
  checkout_is_bootstrapped=1
  echo "install-tui test: bootstrapped checkout, asserting the real staged packages"
else
  checkout_is_bootstrapped=0
  synthetic_resources="$tmp_dir/synthetic-resources"
  stage_fixture_resources "$synthetic_resources"
  export BURIN_INSTALL_RESOURCES_DIR="$synthetic_resources"
  echo "install-tui test: checkout has no Harn projection, using a synthetic one" \
    "(run ./scripts/fetch-harn.sh to also assert the real staged packages)"
fi

fake_bin="$tmp_dir/fake-bin"
install_bin="$tmp_dir/install-bin"
artifact_dir="$tmp_dir/install-artifacts"
# Exercise generated shell quoting for user-controlled install-time paths.
target_dir="$tmp_dir"'/target $HOME "quoted" dir'
mkdir -p "$fake_bin" "$install_bin" "$target_dir"

# The fake compiler reports the pinned version.
pinned_channel="$(sed -n 's/^channel[[:space:]]*=[[:space:]]*"\(.*\)"/\1/p' "$repo_root/crates/burin-tui/rust-toolchain.toml")"
[[ -n "$pinned_channel" ]] || { echo "could not read the pinned channel" >&2; exit 1; }

cat > "$fake_bin/cargo" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail

if [[ "${1:-}" == "--version" ]]; then
  printf 'cargo %s (fake)\n' "${FAKE_CARGO_VERSION:?}"
  exit 0
fi
target="${CARGO_TARGET_DIR:?CARGO_TARGET_DIR required by test fake cargo}"
# Record the build profile the installer asked for, and write the binary where
# real cargo would: release output only when --release was passed.
profile=debug
for arg in "$@"; do
  [[ "$arg" == "--release" ]] && profile=release
done
printf '%s\n' "$profile" >> "${FAKE_CARGO_PROFILE_LOG:-/dev/null}"
mkdir -p "$target/$profile"
# The single `burin` binary hosts both the interactive TUI and the
# `burin headless ...` subcommand surface (#3960); there is no separate
# `burin-headless` binary to build or wrap.
cat > "$target/$profile/burin" <<'BIN'
#!/usr/bin/env bash
if [[ "${1:-}" == "--print-provider-env" ]]; then
  printf 'user=%s\n' "${HARN_PROVIDERS_CONFIG:-}"
  printf 'host=%s\n' "${HARN_HOST_PROVIDERS_CONFIG:-}"
  exit 0
fi
printf 'bin=%s\n' "$(basename "$0")"
printf 'argc=%s\n' "$#"
for arg in "$@"; do
  printf '[%s]\n' "$arg"
done
BIN
chmod +x "$target/$profile/burin"
EOF
chmod +x "$fake_bin/cargo"
cat > "$fake_bin/rustc" <<'EOF'
#!/usr/bin/env bash
printf 'rustc %s (fake)\n' "${FAKE_CARGO_VERSION:?}"
EOF
chmod +x "$fake_bin/rustc"
export FAKE_CARGO_VERSION="$pinned_channel"

profile_log="$tmp_dir/fake-cargo-profiles"
: > "$profile_log"
PATH="$fake_bin:$PATH" \
  BURIN_ALLOW_LINKED_WORKTREE_INSTALL=1 \
  BURIN_INSTALL_BIN_DIR="$install_bin" \
  BURIN_INSTALL_ARTIFACT_DIR="$artifact_dir" \
  CARGO_TARGET_DIR="$target_dir" \
  FAKE_CARGO_PROFILE_LOG="$profile_log" \
  "$repo_root/scripts/install-tui.sh" > "$tmp_dir/install.out"

# Installs are for using the product: the default build must be optimized.
if [[ "$(cat "$profile_log")" != "release" ]]; then
  echo "default install must build with --release, fake cargo saw: $(cat "$profile_log")" >&2
  exit 1
fi
if [[ ! -x "$target_dir/release/burin" || -e "$target_dir/debug/burin" ]]; then
  echo "default install must read target/release/burin, not target/debug" >&2
  exit 1
fi

if [[ ! -x "$install_bin/burin" ]]; then
  echo "expected installed wrapper $install_bin/burin" >&2
  exit 1
fi
if [[ ! -x "$artifact_dir/burin" ]]; then
  echo "expected durable executable $artifact_dir/burin" >&2
  exit 1
fi
grep -q "export BURIN_INSTALL_REPO_ROOT=" "$install_bin/burin"
grep -q "export BURIN_INSTALL_SCRIPT=" "$install_bin/burin"
# There must be exactly one wrapper — no separate burin-headless wrapper.
if [[ -e "$install_bin/burin-headless" ]]; then
  echo "install should not create a separate burin-headless wrapper" >&2
  exit 1
fi

# The installed product overlay occupies Harn's host layer. An explicit user
# config remains intact above it; Harn owns validation of that user-selected
# path.
provider_env="$(
  HARN_PROVIDERS_CONFIG="$tmp_dir/missing-user-providers.toml" \
    "$install_bin/burin" --print-provider-env
)"
expected_provider_env="$(printf 'user=%s\nhost=%s' \
  "$tmp_dir/missing-user-providers.toml" \
  "$artifact_dir/providers.toml")"
if [[ "$provider_env" != "$expected_provider_env" ]]; then
  echo "installed wrapper did not layer bundled providers below the user config" >&2
  printf '%s\n' "$provider_env" >&2
  exit 1
fi

# install-tui.sh resolves paths from its own location, not the caller's CWD, so
# it installs correctly when invoked from any subdirectory (#4820 part 2).
subdir_bin="$tmp_dir/subdir-bin"
subdir_target="$tmp_dir/subdir-target"
mkdir -p "$subdir_bin" "$subdir_target"
(
  cd "$repo_root/crates/burin-tui"
  PATH="$fake_bin:$PATH" \
    BURIN_ALLOW_LINKED_WORKTREE_INSTALL=1 \
    BURIN_INSTALL_BIN_DIR="$subdir_bin" \
    CARGO_TARGET_DIR="$subdir_target" \
    ../../scripts/install-tui.sh > "$tmp_dir/subdir-install.out"
)
if [[ ! -x "$subdir_bin/burin" ]]; then
  echo "install-tui.sh failed to install when invoked from a subdirectory" >&2
  exit 1
fi

# The wrapper execs the binary and forwards args verbatim (including the
# `headless` subcommand token and shell-hostile args).
output="$("$install_bin/burin" headless --smoke "two words" "" "star*literal")"
expected="$(printf 'bin=burin\nargc=5\n[headless]\n[--smoke]\n[two words]\n[]\n[star*literal]')"
if [[ "$output" != "$expected" ]]; then
  echo "wrapper did not exec the generated binary" >&2
  echo "$output" >&2
  exit 1
fi

# With the binary present, a missing resource override still exits 127 with the
# resource diagnostic (not a raw shell error), naming the missing file plus one
# actionable reinstall line.
set +e
BURIN_PIPELINE="$tmp_dir/missing/auto.harn" \
  "$install_bin/burin" > "$tmp_dir/resource.stdout" 2> "$tmp_dir/resource.stderr"
status=$?
set -e
if [[ "$status" -ne 127 ]]; then
  echo "missing resource override should exit 127, got $status" >&2
  cat "$tmp_dir/resource.stderr" >&2
  exit 1
fi
grep -q "BURIN_PIPELINE: $tmp_dir/missing/auto.harn" "$tmp_dir/resource.stderr"
grep -q "reinstall" "$tmp_dir/resource.stderr"

# Removing disposable Cargo output must not break the installed command.
rm "$target_dir/release/burin"
output="$("$install_bin/burin" --after-target-clean)"
if [[ "$output" != "$(printf 'bin=burin\nargc=1\n[--after-target-clean]')" ]]; then
  echo "installed command still depends on disposable Cargo output" >&2
  echo "$output" >&2
  exit 1
fi

# Remove the durable executable while leaving its checkout intact. The wrapper
# must name the missing artifact instead of claiming the healthy checkout
# vanished.
rm "$artifact_dir/burin"
set +e
"$install_bin/burin" --smoke > "$tmp_dir/stdout" 2> "$tmp_dir/stderr"
status=$?
set -e
if [[ "$status" -ne 127 ]]; then
  echo "missing wrapped binary should exit 127, got $status" >&2
  cat "$tmp_dir/stderr" >&2
  exit 1
fi
grep -q "cannot start; the installed binary is missing: $artifact_dir/burin" "$tmp_dir/stderr"
grep -q "Rebuild or reinstall:" "$tmp_dir/stderr"
if grep -q "checkout it was installed from is unavailable" "$tmp_dir/stderr"; then
  echo "missing binary was misreported as a missing checkout" >&2
  cat "$tmp_dir/stderr" >&2
  exit 1
fi
if grep -q "No such file or directory" "$tmp_dir/stderr"; then
  echo "wrapper leaked the shell exec error instead of the reinstall diagnostic" >&2
  cat "$tmp_dir/stderr" >&2
  exit 1
fi
# The missing-binary failure is ONE actionable line, not a per-file wall.
missing_lines="$(grep -c '^' "$tmp_dir/stderr")"
if [[ "$missing_lines" -ne 1 ]]; then
  echo "missing-binary failure should be one actionable line, got $missing_lines" >&2
  cat "$tmp_dir/stderr" >&2
  exit 1
fi

# A present but non-executable artifact is a third, distinct condition.
cat > "$artifact_dir/burin" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
chmod -x "$artifact_dir/burin"
set +e
"$install_bin/burin" --smoke > "$tmp_dir/permissions.stdout" 2> "$tmp_dir/permissions.stderr"
status=$?
set -e
if [[ "$status" -ne 127 ]]; then
  echo "non-executable wrapped binary should exit 127, got $status" >&2
  cat "$tmp_dir/permissions.stderr" >&2
  exit 1
fi
grep -q "installed binary is not executable: $artifact_dir/burin" "$tmp_dir/permissions.stderr"
grep -q "Fix its permissions or reinstall:" "$tmp_dir/permissions.stderr"


# Installing from a disposable checkout warns at install time. mktemp -d lives
# under $TMPDIR / /var/folders, which the disposable-path check flags.
disposable_repo="$tmp_dir/fake-repo"
mkdir -p "$disposable_repo/scripts" "$disposable_repo/crates/burin-tui" \
  "$disposable_repo/Sources/BurinCore/Resources"
cp "$repo_root/scripts/install-tui.sh" "$disposable_repo/scripts/"
stage_fixture_cargo_owner "$disposable_repo"
stage_fixture_resources "$disposable_repo/Sources/BurinCore/Resources"
printf '[workspace]\n' > "$disposable_repo/crates/burin-tui/Cargo.toml"
chmod +x "$disposable_repo/scripts/install-tui.sh"
disposable_bin="$tmp_dir/disposable-bin"
disposable_target="$tmp_dir/disposable-target"
mkdir -p "$disposable_bin" "$disposable_target"
set +e
PATH="$fake_bin:$PATH" \
  BURIN_INSTALL_BIN_DIR="$disposable_bin" \
  CARGO_TARGET_DIR="$disposable_target" \
  "$disposable_repo/scripts/install-tui.sh" \
  > "$tmp_dir/disposable.stdout" 2> "$tmp_dir/disposable.stderr"
status=$?
set -e
if [[ "$status" -ne 0 ]]; then
  echo "install from disposable checkout should still succeed, got $status" >&2
  cat "$tmp_dir/disposable.stderr" >&2
  exit 1
fi
grep -q "WARNING: installing from a disposable checkout" "$tmp_dir/disposable.stderr"
grep -q "$disposable_repo" "$tmp_dir/disposable.stderr"

# A linked worktree is durable enough to build from but not durable enough to
# own a global command: normal cleanup removes the wrapper's resource root.
# Refuse that install unless the operator explicitly opts into a temporary
# branch binary.
linked_main="$tmp_dir/linked-main"
linked_repo="$tmp_dir/linked-worktree"

linked_git_config="$tmp_dir/linked-gitconfig"
: > "$linked_git_config"
export GIT_CONFIG_GLOBAL="$linked_git_config"
mkdir -p "$linked_main/scripts" "$linked_main/crates/burin-tui" \
  "$linked_main/Sources/BurinCore/Resources"
cp "$repo_root/scripts/install-tui.sh" "$linked_main/scripts/"
stage_fixture_cargo_owner "$linked_main"
stage_fixture_resources "$linked_main/Sources/BurinCore/Resources"
printf '[workspace]\n' > "$linked_main/crates/burin-tui/Cargo.toml"
chmod +x "$linked_main/scripts/install-tui.sh"
git -C "$linked_main" init -q
git_fixture_configure "$linked_main" "Burin installer test" installer-test@example.invalid
mkdir -p "$linked_main/.git-hooks-disabled"
git -C "$linked_main" config core.hooksPath "$linked_main/.git-hooks-disabled"
git -c core.hooksPath="$linked_main/.git-hooks-disabled" -C "$linked_main" add scripts crates Sources Makefile
git -c core.hooksPath="$linked_main/.git-hooks-disabled" -C "$linked_main" commit -q -m "fixture"
git -c core.hooksPath="$linked_main/.git-hooks-disabled" -C "$linked_main" worktree add -q -b linked-test "$linked_repo"
mkdir -p "$linked_repo/crates/burin-tui"

set +e
PATH="$fake_bin:$PATH" \
  BURIN_INSTALL_BIN_DIR="$tmp_dir/linked-bin" \
  CARGO_TARGET_DIR="$tmp_dir/linked-target" \
  "$linked_repo/scripts/install-tui.sh" \
  > "$tmp_dir/linked.stdout" 2> "$tmp_dir/linked.stderr"
status=$?
set -e
if [[ "$status" -ne 2 ]]; then
  echo "linked-worktree install should exit 2 by default, got $status" >&2
  cat "$tmp_dir/linked.stderr" >&2
  exit 1
fi
grep -q "refusing a global install from a linked worktree" "$tmp_dir/linked.stderr"
grep -q "$linked_main/scripts/install-tui.sh" "$tmp_dir/linked.stderr"
if [[ -e "$tmp_dir/linked-bin/burin" ]]; then
  echo "refused linked-worktree install still wrote a global wrapper" >&2
  exit 1
fi

BURIN_ALLOW_LINKED_WORKTREE_INSTALL=1 \
  PATH="$fake_bin:$PATH" \
  BURIN_INSTALL_BIN_DIR="$tmp_dir/linked-bin" \
  CARGO_TARGET_DIR="$tmp_dir/linked-target" \
  "$linked_repo/scripts/install-tui.sh" \
  > "$tmp_dir/linked-opt-in.stdout" 2> "$tmp_dir/linked-opt-in.stderr"
grep -q "WARNING: installing a temporary global Burin from linked worktree" \
  "$tmp_dir/linked-opt-in.stderr"
test -x "$tmp_dir/linked-bin/burin"


# Falsifier: the opt-in install must own its resources, so the same wrapper works
# before and after its source worktree is removed. The pre-removal invocation and
# resource census are the direction control: this cannot pass because installation
# was already broken or because the wrapper silently skipped the resource paths.
linked_artifacts="$tmp_dir/linked-bin/../lib/burin"
test -f "$linked_artifacts/pipelines/mode/auto.harn"
test -f "$linked_artifacts/provider-catalog/provider-catalog.json"
test -f "$linked_artifacts/providers.toml"
linked_before="$("$tmp_dir/linked-bin/burin" --before-worktree-removal)"
if [[ "$linked_before" != "$(printf 'bin=burin\nargc=1\n[--before-worktree-removal]')" ]]; then
  echo "installed linked-worktree command failed before worktree removal" >&2
  printf '%s\n' "$linked_before" >&2
  exit 1
fi
rm -rf "$linked_repo"
linked_after="$("$tmp_dir/linked-bin/burin" --after-worktree-removal)"
if [[ "$linked_after" != "$(printf 'bin=burin\nargc=1\n[--after-worktree-removal]')" ]]; then
  echo "installed linked-worktree command depends on the removed install checkout" >&2
  printf '%s\n' "$linked_after" >&2
  exit 1
fi
if grep -Fq "$linked_repo/Sources/BurinCore/Resources" "$tmp_dir/linked-bin/burin"; then
  echo "installed wrapper still captures resource paths from its install checkout" >&2
  exit 1
fi

echo "install-tui wrapper tests passed"

# BURIN_INSTALL_PROFILE=debug is the development escape hatch and must build
# without --release and install from target/debug.
debug_install_bin="$tmp_dir/debug-install-bin"
debug_artifact_dir="$tmp_dir/debug-install-artifacts"
debug_target_dir="$tmp_dir/debug-target"
debug_profile_log="$tmp_dir/fake-cargo-profiles-debug"
mkdir -p "$debug_install_bin" "$debug_target_dir"
: > "$debug_profile_log"
PATH="$fake_bin:$PATH" \
  BURIN_ALLOW_LINKED_WORKTREE_INSTALL=1 \
  BURIN_INSTALL_BIN_DIR="$debug_install_bin" \
  BURIN_INSTALL_ARTIFACT_DIR="$debug_artifact_dir" \
  BURIN_INSTALL_PROFILE=debug \
  CARGO_TARGET_DIR="$debug_target_dir" \
  FAKE_CARGO_PROFILE_LOG="$debug_profile_log" \
  "$repo_root/scripts/install-tui.sh" > "$tmp_dir/debug-install.out"
if [[ "$(cat "$debug_profile_log")" != "debug" || ! -x "$debug_target_dir/debug/burin" ]]; then
  echo "BURIN_INSTALL_PROFILE=debug must build without --release from target/debug" >&2
  exit 1
fi
set +e
PATH="$fake_bin:$PATH" BURIN_ALLOW_LINKED_WORKTREE_INSTALL=1 \
  BURIN_INSTALL_BIN_DIR="$debug_install_bin" BURIN_INSTALL_ARTIFACT_DIR="$debug_artifact_dir" \
  BURIN_INSTALL_PROFILE=fast CARGO_TARGET_DIR="$debug_target_dir" FAKE_CARGO_PROFILE_LOG="$debug_profile_log" \
  "$repo_root/scripts/install-tui.sh" > /dev/null 2> "$tmp_dir/bad-profile.stderr"
status=$?
set -e
if [[ "$status" -eq 0 ]] || ! grep -q "BURIN_INSTALL_PROFILE must be" "$tmp_dir/bad-profile.stderr"; then
  echo "an unknown BURIN_INSTALL_PROFILE must fail loudly, got exit $status" >&2
  exit 1
fi

# --- #8706: an install must ship the Harn package boundary its pipelines import ---
#
# `mode/auto.harn` imports installed Harn packages. Harn resolves those by
# walking the importing file's ancestors for `.harn/package-current.toml`, so
# an install that copies pipelines alone resolves nothing and every turn dies
# at import before the model is reached. `--version` still worked, which is why
# this shipped. These assertions are about the resolution rule, not a file
# census: the boundary must be the NEAREST ancestor of the staged pipelines.
pkg_bin="$tmp_dir/pkg-bin"
pkg_artifacts="$tmp_dir/pkg-artifacts"
pkg_target="$tmp_dir/pkg-target"
mkdir -p "$pkg_bin" "$pkg_target"
PATH="$fake_bin:$PATH" \
  BURIN_ALLOW_LINKED_WORKTREE_INSTALL=1 \
  BURIN_INSTALL_BIN_DIR="$pkg_bin" \
  BURIN_INSTALL_ARTIFACT_DIR="$pkg_artifacts" \
  CARGO_TARGET_DIR="$pkg_target" \
  "$repo_root/scripts/install-tui.sh" > "$tmp_dir/pkg-install.out"

# The nearest ancestor of the staged pipeline that carries the sentinel is the
# root Harn will resolve against. Walk it the way Harn does.
resolved_root=""
probe="$(dirname "$pkg_artifacts/pipelines/mode/auto.harn")"
while [[ "$probe" != "/" ]]; do
  if [[ -f "$probe/.harn/package-current.toml" ]]; then
    resolved_root="$probe"
    break
  fi
  probe="$(dirname "$probe")"
done
if [[ "$resolved_root" != "$pkg_artifacts" ]]; then
  echo "staged pipelines resolve packages against '$resolved_root', not the install root $pkg_artifacts" >&2
  exit 1
fi
for required in harn.toml harn.lock .harn/package-current.toml .harn/package-generation.lock; do
  if [[ ! -f "$pkg_artifacts/$required" ]]; then
    echo "install did not stage $required beside the pipelines" >&2
    exit 1
  fi
done
# The boundary has to carry the packages the bundled pipelines actually import,
# not merely exist. harn-duffel-connector is the import that broke #8706. Only
# a bootstrapped checkout has real packages to stage.
if [[ "$checkout_is_bootstrapped" == "1" ]]; then
  if ! compgen -G "$pkg_artifacts/.harn/package-generations/generation-*/packages/harn-duffel-connector" > /dev/null; then
    echo "staged package generation is missing harn-duffel-connector, which the bundled pipelines import" >&2
    ls -la "$pkg_artifacts/.harn/package-generations" >&2 || true
    exit 1
  fi
fi
for owned in .harn harn-static-check-capabilities.json harn.lock harn.toml; do
  if [[ ! -e "$pkg_artifacts/$owned" ]]; then
    echo "install did not stage '$owned' beside the pipelines" >&2
    exit 1
  fi
done

# A shared prefix install must stay usable by the users who run the command,
# so the staged boundary has to be traversable and readable by others.
# GNU `stat -c` and BSD `stat -f` are the two spellings, and the order matters:
# GNU's `-f` means "filesystem", so it SUCCEEDS on Linux and prints the wrong
# thing, while macOS's `-c` simply errors. Ask with `-c` first so the failing
# spelling fails loudly instead of returning a plausible answer.
pkg_state_mode="$(stat -c '%a' "$pkg_artifacts/.harn" 2>/dev/null || stat -f '%Lp' "$pkg_artifacts/.harn")"
case "$pkg_state_mode" in
  *5 | *7) ;;
  *)
    echo "staged .harn is not world-readable for a shared install, mode $pkg_state_mode" >&2
    exit 1
    ;;
esac

# The installer runs Harn's package doctor over the staged tree. If it never
# ran, every doctor-owned guarantee below is vacuous, so prove it fired.
if [[ "$checkout_is_bootstrapped" != "1" ]]; then
  doctor_runs="$(wc -l < "$FAKE_HARN_DOCTOR_LOG" | tr -d ' ')"
  if [[ "$doctor_runs" -lt 2 ]]; then
    echo "the package doctor ran $doctor_runs times; install-tui.sh is not validating through it" >&2
    exit 1
  fi
fi

# A boundary that goes missing must fail at start with the resource diagnostic,
# not at the user's first prompt with a Harn import error.
mv "$pkg_artifacts/.harn/package-current.toml" "$tmp_dir/package-current.toml.bak"
set +e
"$pkg_bin/burin" --smoke > "$tmp_dir/pkg.stdout" 2> "$tmp_dir/pkg.stderr"
status=$?
set -e
if [[ "$status" -ne 127 ]]; then
  echo "a missing Harn package boundary should exit 127, got $status" >&2
  cat "$tmp_dir/pkg.stderr" >&2
  exit 1
fi
grep -q "Harn package state: $pkg_artifacts/.harn/package-current.toml" "$tmp_dir/pkg.stderr"
grep -q "reinstall" "$tmp_dir/pkg.stderr"
mv "$tmp_dir/package-current.toml.bak" "$pkg_artifacts/.harn/package-current.toml"

# An override that brings its own boundary is not second-guessed: the check is
# scoped to the install's own pipelines.
override_pipeline="$tmp_dir/override-pipelines/mode/auto.harn"
mkdir -p "$(dirname "$override_pipeline")"
: > "$override_pipeline"
mv "$pkg_artifacts/.harn/package-current.toml" "$tmp_dir/package-current.toml.bak"
BURIN_PIPELINE="$override_pipeline" "$pkg_bin/burin" --smoke > "$tmp_dir/override.stdout"
mv "$tmp_dir/package-current.toml.bak" "$pkg_artifacts/.harn/package-current.toml"

# A refusal must come before anything touches the live artifact directory.
# Refusing after the binary and resources are replaced would leave an existing
# install mixing new resources with a stale or absent boundary, which is worse
# than the dead install this check exists to prevent.
partial_artifacts="$tmp_dir/partial-artifacts"
mkdir -p "$partial_artifacts"
set +e
PATH="$fake_bin:$PATH" \
  BURIN_ALLOW_LINKED_WORKTREE_INSTALL=1 \
  BURIN_INSTALL_RESOURCES_DIR="$tmp_dir/nonexistent-resources" \
  BURIN_INSTALL_BIN_DIR="$tmp_dir/partial-bin" \
  BURIN_INSTALL_ARTIFACT_DIR="$partial_artifacts" \
  CARGO_TARGET_DIR="$tmp_dir/partial-target" \
  "$repo_root/scripts/install-tui.sh" \
  > "$tmp_dir/partial.stdout" 2> "$tmp_dir/partial.stderr"
status=$?
set -e
if [[ "$status" -eq 0 ]]; then
  echo "install-tui.sh accepted a missing package-state directory" >&2
  exit 1
fi
for untouched in burin pipelines provider-catalog providers.toml harn.toml .harn; do
  if [[ -e "$partial_artifacts/$untouched" ]]; then
    echo "a refused install still wrote '$untouched' into the live artifact directory" >&2
    ls -la "$partial_artifacts" >&2
    exit 1
  fi
done

# Whether a staged boundary is healthy is Harn's question, not the installer's.
# The reviewer's repro was a generation whose package tree is empty: it has
# every artifact a structural check looks for, and Harn still rejects it with
# `package-not-materialized` at the user's first turn. The installer must carry
# that verdict, so drive the doctor to a refusal and require the install to
# stop and to leave the live directory untouched.
unhealthy_resources="$tmp_dir/unhealthy-resources"
stage_fixture_resources "$unhealthy_resources"
unhealthy_artifacts="$tmp_dir/unhealthy-artifacts"
mkdir -p "$unhealthy_artifacts"
set +e
PATH="$fake_bin:$PATH" \
  BURIN_ALLOW_LINKED_WORKTREE_INSTALL=1 \
  FAKE_HARN_DOCTOR_OK=0 \
  BURIN_INSTALL_RESOURCES_DIR="$unhealthy_resources" \
  BURIN_INSTALL_BIN_DIR="$tmp_dir/unhealthy-bin" \
  BURIN_INSTALL_ARTIFACT_DIR="$unhealthy_artifacts" \
  CARGO_TARGET_DIR="$tmp_dir/unhealthy-target" \
  "$repo_root/scripts/install-tui.sh" \
  > "$tmp_dir/unhealthy.stdout" 2> "$tmp_dir/unhealthy.stderr"
status=$?
set -e
if [[ "$status" -eq 0 ]]; then
  echo "install-tui.sh staged a boundary the Harn package doctor rejected" >&2
  exit 1
fi
if ! grep -q "package-not-materialized" "$tmp_dir/unhealthy.stderr"; then
  echo "install-tui.sh refused without surfacing the doctor's diagnostic" >&2
  cat "$tmp_dir/unhealthy.stderr" >&2
  exit 1
fi
for untouched in burin pipelines provider-catalog providers.toml harn.toml .harn; do
  if [[ -e "$unhealthy_artifacts/$untouched" ]]; then
    echo "a doctor-refused install still wrote '$untouched' into the live artifact directory" >&2
    ls -la "$unhealthy_artifacts" >&2
    exit 1
  fi
done

# A symlink anywhere in the package state is a substitution the install must
# not copy into a distributable boundary: the link target is not part of what
# ships, so the installed tree would resolve through a path that does not
# exist on the user's machine.
symlinked_resources="$tmp_dir/symlinked-resources"
stage_fixture_resources "$symlinked_resources"
symlinked_generation="$symlinked_resources/harn-package-state/state/package-generations/generation-fixture"
rm -rf "$symlinked_generation/packages/harn-fixture-connector"
ln -s "$repo_root/Sources/BurinCore/Resources/pipelines" \
  "$symlinked_generation/packages/harn-fixture-connector"
symlinked_artifacts="$tmp_dir/symlinked-artifacts"
mkdir -p "$symlinked_artifacts"
set +e
PATH="$fake_bin:$PATH" \
  BURIN_ALLOW_LINKED_WORKTREE_INSTALL=1 \
  BURIN_INSTALL_RESOURCES_DIR="$symlinked_resources" \
  BURIN_INSTALL_BIN_DIR="$tmp_dir/symlinked-bin" \
  BURIN_INSTALL_ARTIFACT_DIR="$symlinked_artifacts" \
  CARGO_TARGET_DIR="$tmp_dir/symlinked-target" \
  "$repo_root/scripts/install-tui.sh" \
  > "$tmp_dir/symlinked.stdout" 2> "$tmp_dir/symlinked.stderr"
status=$?
set -e
if [[ "$status" -eq 0 ]]; then
  echo "install-tui.sh staged a package state containing a symlink" >&2
  exit 1
fi
if ! grep -q "harn-package-state contains a symbolic link" "$tmp_dir/symlinked.stderr"; then
  echo "install-tui.sh refused the symlinked package state without naming it" >&2
  cat "$tmp_dir/symlinked.stderr" >&2
  exit 1
fi
for untouched in burin pipelines provider-catalog providers.toml harn.toml .harn; do
  if [[ -e "$symlinked_artifacts/$untouched" ]]; then
    echo "a symlink-refused install still wrote '$untouched' into the live artifact directory" >&2
    ls -la "$symlinked_artifacts" >&2
    exit 1
  fi
done

# Without the doctor binary there is no verdict to carry, and an install that
# shrugged and continued would be back to publishing an unvalidated boundary.
nodoctor_resources="$tmp_dir/nodoctor-resources"
stage_fixture_resources "$nodoctor_resources"
rm -f "$nodoctor_resources/bin/harn"
set +e
PATH="$fake_bin:$PATH" \
  BURIN_ALLOW_LINKED_WORKTREE_INSTALL=1 \
  BURIN_INSTALL_RESOURCES_DIR="$nodoctor_resources" \
  BURIN_INSTALL_BIN_DIR="$tmp_dir/nodoctor-bin" \
  BURIN_INSTALL_ARTIFACT_DIR="$tmp_dir/nodoctor-artifacts" \
  CARGO_TARGET_DIR="$tmp_dir/nodoctor-target" \
  "$repo_root/scripts/install-tui.sh" \
  > "$tmp_dir/nodoctor.stdout" 2> "$tmp_dir/nodoctor.stderr"
status=$?
set -e
if [[ "$status" -eq 0 ]]; then
  echo "install-tui.sh installed without running the Harn package doctor" >&2
  exit 1
fi
if ! grep -q "bin/harn: No such file" "$tmp_dir/nodoctor.stderr"; then
  echo "install-tui.sh refused the missing doctor without naming it" >&2
  cat "$tmp_dir/nodoctor.stderr" >&2
  exit 1
fi

# A checkout that never ran fetch-harn has nothing to stage. Refuse at install
# time, naming the bootstrap command, instead of producing a dead install.
unbootstrapped="$tmp_dir/unbootstrapped"
mkdir -p "$unbootstrapped/Sources/BurinCore/Resources"
ln -s "$repo_root/scripts" "$unbootstrapped/scripts"
ln -s "$repo_root/crates" "$unbootstrapped/crates"
# Copy rather than symlink: the installer refuses a symlinked source, so a
# symlinked fixture would refuse for a reason other than the missing
# projection and this case would pass without testing anything.
for resource in pipelines provider-catalog providers.toml harn-runtime.toml harn-static-check-capabilities.json; do
  copy_source_tree "$repo_root/Sources/BurinCore/Resources" "$resource" \
    "$unbootstrapped/Sources/BurinCore/Resources"
done
set +e
PATH="$fake_bin:$PATH" \
  BURIN_ALLOW_LINKED_WORKTREE_INSTALL=1 \
  BURIN_INSTALL_RESOURCES_DIR= \
  BURIN_INSTALL_BIN_DIR="$tmp_dir/unboot-bin" \
  BURIN_INSTALL_ARTIFACT_DIR="$tmp_dir/unboot-artifacts" \
  CARGO_TARGET_DIR="$tmp_dir/unboot-target" \
  "$unbootstrapped/scripts/install-tui.sh" \
  > "$tmp_dir/unboot.stdout" 2> "$tmp_dir/unboot.stderr"
status=$?
set -e
if [[ "$status" -eq 0 ]]; then
  echo "install-tui.sh accepted a checkout with no projected Harn package generation" >&2
  exit 1
fi
if ! grep -q "harn-package-state.*No such file" "$tmp_dir/unboot.stderr"; then
  echo "install-tui.sh refused an unbootstrapped checkout without naming the missing projection" >&2
  cat "$tmp_dir/unboot.stderr" >&2
  exit 1
fi
grep -q "fetch-harn.sh" "$tmp_dir/unboot.stderr"

# A `burin` that is a link to something else is replaced by the wrapper. Writing
# through it would overwrite a file the person keeps elsewhere.
link_bin="$tmp_dir/link-bin"
mkdir -p "$link_bin"
printf 'keep me\n' > "$tmp_dir/linked-to"
ln -s "$tmp_dir/linked-to" "$link_bin/burin"
PATH="$fake_bin:$PATH" \
  BURIN_ALLOW_LINKED_WORKTREE_INSTALL=1 \
  BURIN_INSTALL_BIN_DIR="$link_bin" \
  BURIN_INSTALL_ARTIFACT_DIR="$tmp_dir/link-artifacts" \
  CARGO_TARGET_DIR="$tmp_dir/link-target" \
  "$repo_root/scripts/install-tui.sh" > /dev/null
if [[ "$(cat "$tmp_dir/linked-to")" != "keep me" ]]; then
  echo "the install wrote through the burin link into the file it points to" >&2
  exit 1
fi
if [[ -L "$link_bin/burin" || "$(ls -A "$link_bin")" != "burin" ]] || ! "$link_bin/burin" --works > /dev/null; then
  echo "burin must be the new wrapper, with nothing left beside it" >&2
  ls -la "$link_bin" >&2
  exit 1
fi

# A checkout whose packages Harn rejects must leave the installed command as it
# was, and must not start a build.
broken_resources="$tmp_dir/broken-resources"
stage_fixture_resources "$broken_resources"
before="$(ls -A "$pkg_artifacts")"
: > "$FAKE_HARN_DOCTOR_LOG"
: > "$tmp_dir/broken-build.log"
set +e
PATH="$fake_bin:$PATH" \
  BURIN_ALLOW_LINKED_WORKTREE_INSTALL=1 \
  BURIN_INSTALL_RESOURCES_DIR="$broken_resources" \
  FAKE_HARN_DOCTOR_OK=0 \
  FAKE_CARGO_PROFILE_LOG="$tmp_dir/broken-build.log" \
  BURIN_INSTALL_BIN_DIR="$pkg_bin" \
  BURIN_INSTALL_ARTIFACT_DIR="$pkg_artifacts" \
  CARGO_TARGET_DIR="$pkg_target" \
  "$repo_root/scripts/install-tui.sh" > /dev/null 2> "$tmp_dir/broken.stderr"
status=$?
set -e
if [[ "$status" -eq 0 || ! -s "$FAKE_HARN_DOCTOR_LOG" || -s "$tmp_dir/broken-build.log" ]]; then
  echo "rejected packages must stop the install before it builds, got exit $status" >&2
  exit 1
fi
grep -q "fetch-harn.sh" "$tmp_dir/broken.stderr"
if [[ "$(ls -A "$pkg_artifacts")" != "$before" ]] || ! "$pkg_bin/burin" --still-works > /dev/null; then
  echo "a refused install damaged the one that was there" >&2
  exit 1
fi
echo "install-tui package tests passed"
