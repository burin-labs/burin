#!/usr/bin/env bash
set -euo pipefail

repo_root="$(cd "$(dirname "$0")/../.." && pwd)"
tmp_dir="$(mktemp -d)"
trap 'rm -rf "$tmp_dir"' EXIT

# Keep the fixture's package depth identical to the real util crate. Its build
# script runs the exact zero-dependency git-stamp module used by the product.
# Boundary spaces prove path-valued Git output loses only its line ending.
#
# `dirty` and the rebuild watches are scoped to the compiled-input set that
# scripts/ci/trial-resume-build-identity.sh owns, so the fixture carries that
# script, one cross-tree include for its scan to find, a tracked asset inside
# the always-compiled `crates/burin-tui` tree, and a tracked file outside it.
fixture_root="$tmp_dir/ repo "
fixture_package="$fixture_root/crates/burin-tui/build-stamp"
fixture_target="$tmp_dir/target"
fixture_asset="$fixture_root/crates/burin-tui/assets/prompt.harn"
fixture_asset_rel="crates/burin-tui/assets/prompt.harn"
fixture_include="$fixture_root/assets/compiled.txt"
fixture_unrelated="$fixture_root/docs/notes.md"
# A build script outside the stamp crate reads this file (host-core compiles
# the provider-catalog schema identity in), so it is a compiled input too.
fixture_schema_rel="Sources/BurinCore/Resources/provider-catalog/provider-catalog.schema.json"
fixture_schema="$fixture_root/$fixture_schema_rel"
mkdir -p "$fixture_package/src" "$(dirname "$fixture_asset")" "$(dirname "$fixture_include")" \
  "$(dirname "$fixture_unrelated")" "$(dirname "$fixture_schema")" "$fixture_root/scripts/ci" "$fixture_target"

cp "$repo_root/crates/burin-tui/build-stamp/git_build_stamp.rs" "$fixture_package/git_build_stamp.rs"
cp "$repo_root/scripts/ci/trial-resume-build-identity.sh" "$fixture_root/scripts/ci/"
printf 'original prompt\n' > "$fixture_asset"
printf 'compiled in\n' > "$fixture_include"
printf 'original notes\n' > "$fixture_unrelated"
printf '{"schema_version": 1}\n' > "$fixture_schema"

cat > "$fixture_package/build.rs" <<'RS'
#[allow(dead_code)]
mod git_build_stamp;

use std::env;
use std::path::PathBuf;

fn main() {
    let manifest_dir = PathBuf::from(env::var("CARGO_MANIFEST_DIR").expect("manifest directory"));
    let repo_root = manifest_dir
        .parent()
        .and_then(|path| path.parent())
        .and_then(|path| path.parent())
        .expect("repository root");
    let git = git_build_stamp::capture(repo_root);

    println!("cargo:rustc-env=BURIN_GIT_SHA={}", git.sha);
    println!("cargo:rustc-env=BURIN_GIT_DIRTY={}", git.dirty);
    println!("cargo:rustc-env=BURIN_GIT_COMMIT_UNIX={}", git.commit_unix);
    git_build_stamp::emit_repository_watches(repo_root, &git.scope);
    git_build_stamp::emit_watch_path(&manifest_dir.join("build.rs"));
    git_build_stamp::emit_watch_path(&manifest_dir.join("git_build_stamp.rs"));
}
RS

cat > "$fixture_package/Cargo.toml" <<'TOML'
[package]
name = "burin-tui-util-build-stamp-probe"
version = "0.0.0"
edition = "2021"
build = "build.rs"
TOML

cat > "$fixture_package/src/main.rs" <<'RS'
const COMPILED: &str = include_str!("../../../../assets/compiled.txt");

fn main() {
    let _ = COMPILED;
    println!(
        "{} {}",
        env!("BURIN_GIT_SHA"),
        env!("BURIN_GIT_DIRTY")
    );
}
RS

dependency_tree_for() {
  local manifest="$1"
  CARGO_TARGET_DIR="$fixture_target" \
    cargo tree --manifest-path "$manifest" \
    --offline --quiet --prefix none --format '{p}'
}

graph_is_only_known_probe() {
  local tree="$1"
  local count
  count="$(printf '%s\n' "$tree" | awk 'NF { total += 1 } END { print total + 0 }')"
  [[ "$count" -eq 1 ]] \
    && grep -Eq '^burin-tui-util-build-stamp-probe v0[.]0[.]0 [(]' <<< "$tree"
}

# Prove the census rejects a real extra package before trusting its clean one.
negative_root="$tmp_dir/dependency-negative"
mkdir -p "$negative_root/src" "$negative_root/extra/src"
cat > "$negative_root/Cargo.toml" <<'TOML'
[package]
name = "burin-tui-util-build-stamp-probe"
version = "0.0.0"
edition = "2021"

[build-dependencies]
unexpected-build-dependency = { path = "extra" }
TOML
cat > "$negative_root/extra/Cargo.toml" <<'TOML'
[package]
name = "unexpected-build-dependency"
version = "0.0.0"
edition = "2021"
TOML
printf 'pub fn reached() {}\n' > "$negative_root/extra/src/lib.rs"
printf 'fn main() {}\n' > "$negative_root/src/main.rs"
negative_tree="$(dependency_tree_for "$negative_root/Cargo.toml")"
if graph_is_only_known_probe "$negative_tree"; then
  echo "build-stamp dependency census accepted its two-package negative control" >&2
  exit 1
fi

dependency_tree="$(dependency_tree_for "$fixture_package/Cargo.toml")"
if ! graph_is_only_known_probe "$dependency_tree"; then
  echo "build-stamp fixture dependency graph was not exactly its known root package:" >&2
  printf '%s\n' "$dependency_tree" >&2
  exit 1
fi

git -C "$fixture_root" init -q
git -C "$fixture_root" config user.name "Burin CI fixture"
git -C "$fixture_root" config user.email "ci-fixture@burin.invalid"
git -C "$fixture_root" add .
git -C "$fixture_root" commit -q --no-gpg-sign -m "initial build stamp fixture"

run_probe() {
  CARGO_TARGET_DIR="$fixture_target" \
    CARGO_BUILD_BUILD_DIR="$fixture_target/build" \
    cargo run --manifest-path "$fixture_package/Cargo.toml" --quiet
}

run_probe_verbose() {
  local log="$1"
  CARGO_TARGET_DIR="$fixture_target" \
    CARGO_BUILD_BUILD_DIR="$fixture_target/build" \
    cargo run --manifest-path "$fixture_package/Cargo.toml" -vv > "$log" 2>&1
}

require_log_contains() {
  local log="$1"
  local needle="$2"
  local message="$3"
  if ! grep -Fq "$needle" "$log"; then
    echo "$message" >&2
    cat "$log" >&2
    exit 1
  fi
}

reject_log_contains() {
  local log="$1"
  local needle="$2"
  local message="$3"
  if grep -Fq "$needle" "$log"; then
    echo "$message" >&2
    cat "$log" >&2
    exit 1
  fi
}

require_log_line() {
  local log="$1"
  local line="$2"
  local message="$3"
  if ! grep -Fxq "$line" "$log"; then
    echo "$message" >&2
    cat "$log" >&2
    exit 1
  fi
}

first_sha="$(git -C "$fixture_root" rev-parse --verify 'HEAD^{commit}')"
first_log="$tmp_dir/first-build.log"
run_probe_verbose "$first_log"
require_log_contains "$first_log" 'Compiling burin-tui-util-build-stamp-probe' \
  "the cold build-stamp probe did not compile its known root package"
reject_log_contains "$first_log" 'Compiling toml ' \
  "the zero-dependency build-stamp probe unexpectedly compiled toml"
reject_log_contains "$first_log" 'Compiling url ' \
  "the zero-dependency build-stamp probe unexpectedly compiled url"
first_output="$(awk '/^[[:xdigit:]]{40} [01]$/ { value=$0 } END { print value }' "$first_log")"
if [[ "$first_output" != "$first_sha 0" ]]; then
  echo "initial build stamp was not clean: expected '$first_sha 0', got '$first_output'" >&2
  exit 1
fi

# An empty commit preserves symbolic .git/HEAD while advancing its reflog.
# This is the exact normal-branch transition that #5069 fixed.
git -C "$fixture_root" commit --allow-empty -q --no-gpg-sign -m "advance build stamp fixture"
second_sha="$(git -C "$fixture_root" rev-parse --verify 'HEAD^{commit}')"
if [[ "$second_sha" == "$first_sha" ]]; then
  echo "fixture HEAD did not advance" >&2
  exit 1
fi

second_log="$tmp_dir/second-build.log"
run_probe_verbose "$second_log"
require_log_contains "$second_log" "Dirty burin-tui-util-build-stamp-probe" \
  "Cargo did not rebuild the product-stamp probe after HEAD advanced"
require_log_contains "$second_log" "logs/HEAD" \
  "Cargo did not identify worktree-local logs/HEAD as the rebuild trigger"
require_log_line "$second_log" "$second_sha 0" \
  "recompiled product stamp did not advance cleanly to $second_sha"
reject_log_contains "$second_log" "build stamp counts every tracked change as dirty" \
  "the stamp could not resolve the compiled-input set and fell back to the whole repository"

# A tracked file the compiler never reads must neither rebuild the stamp nor
# mark it dirty: that was the cascade and the false dirt this scope removes.
printf 'edited notes\n' > "$fixture_unrelated"
unrelated_log="$tmp_dir/unrelated-build.log"
run_probe_verbose "$unrelated_log"
require_log_contains "$unrelated_log" "Fresh burin-tui-util-build-stamp-probe" \
  "an edit outside the compiled inputs rebuilt the product-stamp probe"
require_log_line "$unrelated_log" "$second_sha 0" \
  "an edit outside the compiled inputs marked the product stamp dirty"
git -C "$fixture_root" restore docs/notes.md

# The cross-tree include is a compiled input even though it lives outside
# crates/burin-tui; the scan must put it in scope.
printf 'compiled in, edited\n' > "$fixture_include"
include_log="$tmp_dir/include-build.log"
run_probe_verbose "$include_log"
require_log_line "$include_log" "$second_sha 1" \
  "an edit to a compiled-in file outside crates/burin-tui did not mark the stamp dirty"
git -C "$fixture_root" restore assets/compiled.txt
run_probe > /dev/null

# A file a build script reads outside crates/burin-tui is declared in the
# identity script's static list; an edit to it must mark the stamp dirty.
printf '{"schema_version": 2}\n' > "$fixture_schema"
schema_log="$tmp_dir/schema-build.log"
run_probe_verbose "$schema_log"
require_log_line "$schema_log" "$second_sha 1" \
  "an edit to a file a build script reads outside crates/burin-tui did not mark the stamp dirty"
git -C "$fixture_root" restore "$fixture_schema_rel"
run_probe > /dev/null

printf 'mutated prompt\n' > "$fixture_asset"
dirty_log="$tmp_dir/dirty-build.log"
run_probe_verbose "$dirty_log"
require_log_contains "$dirty_log" "Dirty burin-tui-util-build-stamp-probe" \
  "Cargo did not rebuild the product-stamp probe after a tracked asset changed"
require_log_contains "$dirty_log" "$fixture_asset" \
  "Cargo did not identify the tracked asset as the rebuild trigger"
require_log_line "$dirty_log" "$second_sha 1" \
  "recompiled product stamp did not report the tracked asset mutation"

git -C "$fixture_root" restore "$fixture_asset_rel"
restored_log="$tmp_dir/restored-build.log"
run_probe_verbose "$restored_log"
require_log_contains "$restored_log" "Dirty burin-tui-util-build-stamp-probe" \
  "Cargo did not rebuild the product-stamp probe after the asset was restored"
require_log_line "$restored_log" "$second_sha 0" \
  "recompiled product stamp did not return to clean after asset restoration"

untracked_asset="$fixture_root/crates/burin-tui/assets/untracked.harn"
printf 'untracked prompt\n' > "$untracked_asset"
untracked_log="$tmp_dir/untracked-build.log"
run_probe_verbose "$untracked_log"
require_log_contains "$untracked_log" "Fresh burin-tui-util-build-stamp-probe" \
  "an untracked asset unexpectedly rebuilt the product-stamp probe"
require_log_line "$untracked_log" "$second_sha 0" \
  "the warmed product stamp changed after an untracked asset was created"

# Every stamp rerun relinks the real `burin` (minutes under thin LTO), so an
# index rewrite alone must not rerun it. `git status` rewrites the index
# whenever it refreshes stat data, and the eval harness runs one before every
# build. Staging a file nothing compiles leaves the executable unchanged.
fixture_index="$(git -C "$fixture_root" rev-parse --path-format=absolute --git-path index)"
touch "$fixture_index"
git -C "$fixture_root" add crates/burin-tui/assets/untracked.harn
tracked_set_log="$tmp_dir/tracked-set-build.log"
run_probe_verbose "$tracked_set_log"
require_log_contains "$tracked_set_log" "Fresh burin-tui-util-build-stamp-probe" \
  "an index rewrite with HEAD unmoved rebuilt the product-stamp probe"

# The commit that records it moves logs/HEAD and restamps clean.
git -C "$fixture_root" commit -q --no-gpg-sign -m "track the new asset"
third_sha="$(git -C "$fixture_root" rev-parse --verify 'HEAD^{commit}')"
committed_log="$tmp_dir/committed-build.log"
run_probe_verbose "$committed_log"
require_log_contains "$committed_log" "Dirty burin-tui-util-build-stamp-probe" \
  "Cargo did not rebuild after the newly tracked asset was committed"
require_log_line "$committed_log" "$third_sha 0" \
  "the product stamp did not advance cleanly to the commit that tracked the asset"

git -C "$fixture_root" reset -q --soft "$second_sha"
git -C "$fixture_root" restore --staged crates/burin-tui/assets/untracked.harn
rm "$untracked_asset"
clean_output="$(run_probe)"
if [[ "$clean_output" != "$second_sha 0" ]]; then
  echo "fixture did not return clean before the deletion gate: got '$clean_output'" >&2
  exit 1
fi

rm "$fixture_asset"
deleted_log="$tmp_dir/deleted-build.log"
run_probe_verbose "$deleted_log"
require_log_contains "$deleted_log" "Dirty burin-tui-util-build-stamp-probe" \
  "Cargo did not rebuild after a tracked asset was deleted"
require_log_line "$deleted_log" "$second_sha 1" \
  "the product stamp did not report the tracked asset deletion"

deleted_again_log="$tmp_dir/deleted-again-build.log"
run_probe_verbose "$deleted_again_log"
require_log_contains "$deleted_again_log" "Fresh burin-tui-util-build-stamp-probe" \
  "the unchanged tracked deletion caused a persistent Cargo rebuild"
require_log_line "$deleted_again_log" "$second_sha 1" \
  "the quiescent deletion run lost the dirty product stamp"

git -C "$fixture_root" restore "$fixture_asset_rel"
restored_after_delete_log="$tmp_dir/restored-after-delete-build.log"
run_probe_verbose "$restored_after_delete_log"
require_log_contains "$restored_after_delete_log" "Dirty burin-tui-util-build-stamp-probe" \
  "Cargo did not rebuild when the deleted tracked asset was restored"
require_log_line "$restored_after_delete_log" "$second_sha 0" \
  "the product stamp did not return clean after deletion recovery"

echo "tui git stamp rebuild test: ok"
