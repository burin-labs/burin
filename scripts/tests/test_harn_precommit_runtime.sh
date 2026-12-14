#!/usr/bin/env bash
# Source-pinned pre-commit must use exact runtime evidence and never compile.
set -euo pipefail

# A real commit exports its temporary index to hooks. Fixture repositories must
# never inherit that index or another checkout's Git directory/worktree.
unset GIT_INDEX_FILE GIT_DIR GIT_WORK_TREE GIT_COMMON_DIR

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
TMP_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/burin-harn-precommit.XXXXXX")"
trap 'rm -rf "${TMP_ROOT}"' EXIT

revision=1b542bc4fe907d8e672f752d46936217ec84f2ed

make_fixture() {
  local root="$1"
  mkdir -p "${root}/scripts/lib" "${root}/.husky" "${root}/Sources/BurinCore/Resources/bin" \
    "${root}/crates/burin-tui/app/src" "${root}/fake-bin"
  cp "${ROOT_DIR}/scripts/prepare-harn-precommit.sh" "${root}/scripts/"
  cp "${ROOT_DIR}/scripts/lib/harn-version.sh" "${ROOT_DIR}/scripts/lib/harn-pin-status.sh" \
    "${ROOT_DIR}/scripts/lib/harn-release-artifact.sh" "${root}/scripts/lib/"
  cp "${ROOT_DIR}/.husky/pre-commit" "${root}/.husky/"
  printf 'v0.8.60\n' > "${root}/.harn-version"
  printf '%s\n' "${revision}" > "${root}/.harn-revision"
  printf 'fn staged_source() {}\n' > "${root}/crates/burin-tui/app/src/staged.rs"
  git -C "${root}" init -q
  git -C "${root}" config user.name 'Precommit Test'
  git -C "${root}" config user.email 'precommit@example.invalid'
  git -C "${root}" add .
  git -C "${root}" -c commit.gpgsign=false commit -qm fixture
  chmod +x "${root}/scripts/prepare-harn-precommit.sh"
  cat > "${root}/scripts/check-commit-identity.sh" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
  cat > "${root}/scripts/check-file-lengths.sh" <<'EOF'
#!/usr/bin/env bash
printf 'file-length %s\n' "$*" >> "${PRECOMMIT_LOG}"
EOF
  cat > "${root}/scripts/harnw" <<'EOF'
#!/usr/bin/env bash
printf 'harnw %s build-policy=%s\n' "$*" "${BURIN_HARN_FETCH_ALLOW_BUILD:-unset}" >> "${PRECOMMIT_LOG}"
printf 'binary=%s\n' "${HARN_BIN:-unset}" >> "${PRECOMMIT_LOG}"
EOF
  chmod +x "${root}/scripts/check-commit-identity.sh" "${root}/scripts/check-file-lengths.sh" "${root}/scripts/harnw"
}

make_fixture "${TMP_ROOT}/available"
cat > "${TMP_ROOT}/available/Sources/BurinCore/Resources/bin/harn" <<EOF
#!/usr/bin/env bash
if [[ "\${1:-}" == version && "\${2:-}" == --json ]]; then
  printf '{"schemaVersion":1,"ok":true,"error":null,"warnings":[],"data":{"version":"0.8.60","source_revision":"%s"}}\\n' '${revision}'
else
  echo 'unexpected harn invocation' >&2
  exit 1
fi
EOF
chmod +x "${TMP_ROOT}/available/Sources/BurinCore/Resources/bin/harn"
printf '\n// staged\n' >> "${TMP_ROOT}/available/crates/burin-tui/app/src/staged.rs"
git -C "${TMP_ROOT}/available" add crates/burin-tui/app/src/staged.rs
: > "${TMP_ROOT}/available/precommit.log"
(cd "${TMP_ROOT}/available" && PATH="${TMP_ROOT}/available/fake-bin:/usr/bin:/bin" \
  HARN_BIN="${TMP_ROOT}/available/Sources/BurinCore/Resources/bin/harn" \
  PRECOMMIT_LOG="${TMP_ROOT}/available/precommit.log" bash .husky/pre-commit > hook.out 2>&1)
if ! grep -Fxq "binary=${TMP_ROOT}/available/Sources/BurinCore/Resources/bin/harn" "${TMP_ROOT}/available/precommit.log"; then
  echo "::error::pre-commit changed the caller's Harn executable override." >&2
  cat "${TMP_ROOT}/available/precommit.log" >&2
  exit 1
fi
if ! grep -q '^harnw .*build-policy=0$' "${TMP_ROOT}/available/precommit.log" \
  || ! grep -q '^file-length --staged$' "${TMP_ROOT}/available/precommit.log"; then
  echo "::error::a matching source runtime did not run Harn checks and staged file lengths." >&2
  cat "${TMP_ROOT}/available/hook.out" "${TMP_ROOT}/available/precommit.log" >&2
  exit 1
fi

make_fixture "${TMP_ROOT}/malformed"
printf 'not-a-commit\n' > "${TMP_ROOT}/malformed/.harn-revision"
git -C "${TMP_ROOT}/malformed" add .harn-revision
if (cd "${TMP_ROOT}/malformed" && ./scripts/prepare-harn-precommit.sh > helper.out 2>&1); then
  echo "::error::pre-commit runtime helper accepted a malformed source pin." >&2
  exit 1
else
  helper_status=$?
fi
if [[ "${helper_status}" -ne 2 ]] || ! grep -q '40-character Harn commit' "${TMP_ROOT}/malformed/helper.out"; then
  echo "::error::malformed source pin did not fail with the shape diagnostic." >&2
  cat "${TMP_ROOT}/malformed/helper.out" >&2
  exit 1
fi

# A different unstaged pin cannot make a malformed staged pin look valid.
printf '%s\n' "${revision}" > "${TMP_ROOT}/malformed/.harn-revision"
if (cd "${TMP_ROOT}/malformed" && ./scripts/prepare-harn-precommit.sh > staged-mismatch.out 2>&1); then
  echo "::error::pre-commit runtime helper accepted a worktree pin that differed from the staged pin." >&2
  exit 1
else
  helper_status=$?
fi
if [[ "${helper_status}" -ne 2 ]] || ! grep -q 'differs from the worktree' "${TMP_ROOT}/malformed/staged-mismatch.out"; then
  echo "::error::staged/worktree pin mismatch did not fail clearly." >&2
  cat "${TMP_ROOT}/malformed/staged-mismatch.out" >&2
  exit 1
fi

# An untracked source pin is not the pin the commit would contain.
make_fixture "${TMP_ROOT}/untracked"
git -C "${TMP_ROOT}/untracked" rm --cached -q .harn-revision
if (cd "${TMP_ROOT}/untracked" && ./scripts/prepare-harn-precommit.sh > untracked.out 2>&1); then
  echo "::error::pre-commit runtime helper accepted a worktree-only source pin." >&2
  exit 1
else
  helper_status=$?
fi
if [[ "${helper_status}" -ne 2 ]] || ! grep -q 'absent from the index' "${TMP_ROOT}/untracked/untracked.out"; then
  echo "::error::worktree-only source pin did not require staging or removal." >&2
  cat "${TMP_ROOT}/untracked/untracked.out" >&2
  exit 1
fi

# No artifact available: only a pin-only commit may take the shape-only path.
make_fixture "${TMP_ROOT}/unavailable"
rm -f "${TMP_ROOT}/unavailable/Sources/BurinCore/Resources/bin/harn"
cat > "${TMP_ROOT}/unavailable/scripts/fetch-harn.sh" <<'EOF'
#!/usr/bin/env bash
[[ "${BURIN_HARN_FETCH_ALLOW_BUILD:-}" == 0 ]] || exit 91
exit 3
EOF
chmod +x "${TMP_ROOT}/unavailable/scripts/fetch-harn.sh"
printf '%s\n' '2222222222222222222222222222222222222222' > "${TMP_ROOT}/unavailable/.harn-revision"
git -C "${TMP_ROOT}/unavailable" add .harn-revision
: > "${TMP_ROOT}/unavailable/precommit.log"
(cd "${TMP_ROOT}/unavailable" && PATH="${TMP_ROOT}/unavailable/fake-bin:/usr/bin:/bin" \
  PRECOMMIT_LOG="${TMP_ROOT}/unavailable/precommit.log" bash .husky/pre-commit > hook.out 2>&1)
if ! grep -q 'formatting were skipped' "${TMP_ROOT}/unavailable/hook.out" \
  || ! grep -q 'staged file-length ratchet also requires Harn and was skipped' "${TMP_ROOT}/unavailable/hook.out" \
  || [[ -s "${TMP_ROOT}/unavailable/precommit.log" ]]; then
  echo "::error::unavailable source runtime did not produce an explicit Harn-check skip." >&2
  cat "${TMP_ROOT}/unavailable/hook.out" "${TMP_ROOT}/unavailable/precommit.log" >&2
  exit 1
fi

# Source or generated-input changes cannot bypass their downstream safeguards.
for changed_path in crates/burin-tui/app/src/staged.rs Sources/BurinCore/Resources/providers.toml spec/cross-surface-feature-matrix.json; do
  mkdir -p "${TMP_ROOT}/unavailable/$(dirname "${changed_path}")"
  printf '\nchanged\n' >> "${TMP_ROOT}/unavailable/${changed_path}"
  git -C "${TMP_ROOT}/unavailable" add "${changed_path}"
  if (cd "${TMP_ROOT}/unavailable" && PATH="${TMP_ROOT}/unavailable/fake-bin:/usr/bin:/bin" \
    PRECOMMIT_LOG="${TMP_ROOT}/unavailable/precommit.log" bash .husky/pre-commit > unrelated.out 2>&1); then
    echo "::error::unavailable runtime bypassed checks for ${changed_path}." >&2
    exit 1
  fi
  if ! grep -q 'staged changes beyond the Harn pins require checks' "${TMP_ROOT}/unavailable/unrelated.out"; then
    cat "${TMP_ROOT}/unavailable/unrelated.out" >&2
    exit 1
  fi
  git -C "${TMP_ROOT}/unavailable" read-tree HEAD
  git -C "${TMP_ROOT}/unavailable" add .harn-revision
done

# The optional-runtime path still runs the independent tagref guard first.
cat > "${TMP_ROOT}/unavailable/fake-bin/tagref" <<'EOF'
#!/usr/bin/env bash
exit 1
EOF
chmod +x "${TMP_ROOT}/unavailable/fake-bin/tagref"
if (cd "${TMP_ROOT}/unavailable" && PATH="${TMP_ROOT}/unavailable/fake-bin:/usr/bin:/bin" \
  PRECOMMIT_LOG="${TMP_ROOT}/unavailable/precommit.log" bash .husky/pre-commit > tagref.out 2>&1); then
  echo "::error::source-runtime skip bypassed the independent tagref guard." >&2
  exit 1
else
  hook_status=$?
fi
if [[ "${hook_status}" -eq 0 ]] || ! grep -q 'tagref check failed' "${TMP_ROOT}/unavailable/tagref.out" \
  || grep -q 'formatting were skipped' "${TMP_ROOT}/unavailable/tagref.out"; then
  echo "::error::tagref did not run before the unavailable-runtime skip." >&2
  cat "${TMP_ROOT}/unavailable/tagref.out" >&2
  exit 1
fi

# A fetch that claims success without installing the exact pinned runtime is a
# broken fetch result, not an unavailable-artifact skip.
make_fixture "${TMP_ROOT}/false-success"
rm -f "${TMP_ROOT}/false-success/Sources/BurinCore/Resources/bin/harn"
cat > "${TMP_ROOT}/false-success/scripts/fetch-harn.sh" <<'EOF'
#!/usr/bin/env bash
[[ "${BURIN_HARN_FETCH_ALLOW_BUILD:-}" == 0 ]] || exit 91
exit 0
EOF
chmod +x "${TMP_ROOT}/false-success/scripts/fetch-harn.sh"
if (cd "${TMP_ROOT}/false-success" && ./scripts/prepare-harn-precommit.sh > false-success.out 2>&1); then
  echo "::error::pre-commit runtime helper accepted a successful fetch with no matching runtime." >&2
  exit 1
else
  helper_status=$?
fi
if [[ "${helper_status}" -ne 2 ]] || ! grep -q 'refusing to skip source-dependent checks' "${TMP_ROOT}/false-success/false-success.out"; then
  echo "::error::successful-but-mismatched prebuilt fetch was not rejected fail-closed." >&2
  cat "${TMP_ROOT}/false-success/false-success.out" >&2
  exit 1
fi

# The source-runtime skip does not waive the existing node_modules requirement
# for staged Harn source changes.
printf 'fn source() {}\n' > "${TMP_ROOT}/unavailable/scripts/staged.harn"
git -C "${TMP_ROOT}/unavailable" add scripts/staged.harn
if (cd "${TMP_ROOT}/unavailable" && PATH="${TMP_ROOT}/unavailable/fake-bin:/usr/bin:/bin" \
  PRECOMMIT_LOG="${TMP_ROOT}/unavailable/precommit.log" bash .husky/pre-commit > harn-change.out 2>&1); then
  echo "::error::source-runtime skip waived the existing staged-Harn tooling guard." >&2
  exit 1
else
  hook_status=$?
fi
if [[ "${hook_status}" -eq 0 ]] || ! grep -q 'staged Harn sources require format' "${TMP_ROOT}/unavailable/harn-change.out" \
  || grep -q 'formatting were skipped' "${TMP_ROOT}/unavailable/harn-change.out"; then
  echo "::error::staged Harn sources were not held to the existing tooling guard." >&2
  cat "${TMP_ROOT}/unavailable/harn-change.out" >&2
  exit 1
fi

# Exercise the real fetcher's build boundary with fake toolchain entrypoints.
fetch_root="${TMP_ROOT}/fetch"
mkdir -p "${fetch_root}/scripts/lib" "${fetch_root}/fake-bin"
cp "${ROOT_DIR}/scripts/fetch-harn.sh" "${fetch_root}/scripts/"
cp "${ROOT_DIR}/scripts/harn-bundle-layout.sh" "${fetch_root}/scripts/"
cp "${ROOT_DIR}/scripts/ci-resource-limits.sh" "${ROOT_DIR}/scripts/ci-policy.toml" "${fetch_root}/scripts/"
cp "${ROOT_DIR}"/scripts/lib/*.sh "${fetch_root}/scripts/lib/"
printf 'v0.8.60\n' > "${fetch_root}/.harn-version"
printf '%s\n' "${revision}" > "${fetch_root}/.harn-revision"
cat > "${fetch_root}/fake-bin/uname" <<'EOF'
#!/usr/bin/env bash
case "${1:-}" in -s) echo Linux ;; -m) echo x86_64 ;; *) echo Linux ;; esac
EOF
cat > "${fetch_root}/fake-bin/curl" <<'EOF'
#!/usr/bin/env bash
exit 22
EOF
for tool in cargo rustup; do
  cat > "${fetch_root}/fake-bin/${tool}" <<EOF
#!/usr/bin/env bash
printf '%s %s\\n' '${tool}' "\$*" >> "\${FETCH_TOOL_LOG}"
exit 97
EOF
done
chmod +x "${fetch_root}/fake-bin/"*

if (cd "${fetch_root}" && PATH="${fetch_root}/fake-bin:/usr/bin:/bin" \
  BURIN_HARN_FETCH_ALLOW_BUILD=0 \
  FETCH_TOOL_LOG="${fetch_root}/tool.log" \
  ./scripts/fetch-harn.sh --local > local.out 2>&1); then
  echo "::error::prebuilt-only fetch accepted the explicit --local build mode." >&2
  exit 1
else
  fetch_status=$?
fi
if [[ "${fetch_status}" -ne 3 ]] || [[ -e "${fetch_root}/tool.log" ]]; then
  echo "::error::explicit local fetch reached Cargo/rustup or returned the wrong status." >&2
  cat "${fetch_root}/local.out" >&2
  exit 1
fi

if (cd "${fetch_root}" && PATH="${fetch_root}/fake-bin:/usr/bin:/bin" \
  BURIN_HARN_FETCH_ALLOW_BUILD=0 \
  BURIN_HARN_SOURCE_MANIFEST_FILE="${ROOT_DIR}/Cargo.toml" \
  FETCH_TOOL_LOG="${fetch_root}/tool.log" \
  ./scripts/fetch-harn.sh > fetch.out 2>&1); then
  echo "::error::prebuilt-only source fetch unexpectedly succeeded without a published artifact." >&2
  exit 1
else
  fetch_status=$?
fi
if [[ "${fetch_status}" -ne 3 ]] || [[ -e "${fetch_root}/tool.log" ]]; then
  echo "::error::prebuilt-only source fetch reached Cargo/rustup or returned the wrong status." >&2
  cat "${fetch_root}/fetch.out" >&2
  exit 1
fi

echo "PASS: source-pinned pre-commit uses matching binaries, refuses malformed pins, skips explicitly when unavailable, and never builds Rust."
