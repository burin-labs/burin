#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd -P)"
CLASSIFY=(node --experimental-strip-types --no-warnings "${ROOT}/scripts/ci/package-manifest-change.ts")
TMP="$(mktemp -d)"
trap 'rm -rf "${TMP}"' EXIT

cat > "${TMP}/base.json" <<'JSON'
{
  "name": "fixture",
  "packageManager": "pnpm@11.0.0",
  "scripts": {"lint": "eslint .", "test": "node --test"},
  "devDependencies": {"typescript": "6.0.0"}
}
JSON

failures=0
expect() {
  local want="$1" label="$2" head="$3"
  printf '%s\n' "${head}" > "${TMP}/head.json"
  local got
  got="$("${CLASSIFY[@]}" "${TMP}/base.json" "${TMP}/head.json")"
  if [[ "${got}" != "${want}" ]]; then
    echo "FAIL ${label}: expected ${want}, got ${got}" >&2
    failures=$((failures + 1))
  else
    echo "ok ${label}"
  fi
}

expect additive "unchanged manifest" \
  '{"name":"fixture","packageManager":"pnpm@11.0.0","scripts":{"lint":"eslint .","test":"node --test"},"devDependencies":{"typescript":"6.0.0"}}'
expect additive "a new script entry" \
  '{"name":"fixture","packageManager":"pnpm@11.0.0","scripts":{"lint":"eslint .","test":"node --test","check:new":"node x.ts"},"devDependencies":{"typescript":"6.0.0"}}'
expect additive "reordered keys" \
  '{"scripts":{"test":"node --test","lint":"eslint ."},"devDependencies":{"typescript":"6.0.0"},"packageManager":"pnpm@11.0.0","name":"fixture"}'
expect wiring "a changed script command" \
  '{"name":"fixture","packageManager":"pnpm@11.0.0","scripts":{"lint":"eslint --fix .","test":"node --test"},"devDependencies":{"typescript":"6.0.0"}}'
expect wiring "a removed script entry" \
  '{"name":"fixture","packageManager":"pnpm@11.0.0","scripts":{"test":"node --test"},"devDependencies":{"typescript":"6.0.0"}}'
expect wiring "a renamed script entry" \
  '{"name":"fixture","packageManager":"pnpm@11.0.0","scripts":{"lint:all":"eslint .","test":"node --test"},"devDependencies":{"typescript":"6.0.0"}}'
expect wiring "a dependency bump" \
  '{"name":"fixture","packageManager":"pnpm@11.0.0","scripts":{"lint":"eslint .","test":"node --test"},"devDependencies":{"typescript":"6.0.1"}}'
expect wiring "a package manager change" \
  '{"name":"fixture","packageManager":"pnpm@11.1.0","scripts":{"lint":"eslint .","test":"node --test"},"devDependencies":{"typescript":"6.0.0"}}'
expect wiring "a new top-level field" \
  '{"name":"fixture","packageManager":"pnpm@11.0.0","engines":{"node":">=24"},"scripts":{"lint":"eslint .","test":"node --test"},"devDependencies":{"typescript":"6.0.0"}}'
expect wiring "scripts replaced by a non-object" \
  '{"name":"fixture","packageManager":"pnpm@11.0.0","scripts":"lint","devDependencies":{"typescript":"6.0.0"}}'
expect wiring "a pre hook for an existing script" \
  '{"name":"fixture","packageManager":"pnpm@11.0.0","scripts":{"lint":"eslint .","test":"node --test","pretest":"rm -rf x"},"devDependencies":{"typescript":"6.0.0"}}'
expect wiring "a post hook for an existing script" \
  '{"name":"fixture","packageManager":"pnpm@11.0.0","scripts":{"lint":"eslint .","test":"node --test","postlint":"exit 1"},"devDependencies":{"typescript":"6.0.0"}}'
expect wiring "an install lifecycle script" \
  '{"name":"fixture","packageManager":"pnpm@11.0.0","scripts":{"lint":"eslint .","test":"node --test","postinstall":"node x"},"devDependencies":{"typescript":"6.0.0"}}'
expect additive "a new script with a pre prefix and no base script" \
  '{"name":"fixture","packageManager":"pnpm@11.0.0","scripts":{"lint":"eslint .","test":"node --test","prettier:check":"prettier -c ."},"devDependencies":{"typescript":"6.0.0"}}'
expect wiring "unparseable head" '{"name": '

# A bare lifecycle name runs without `run`, so adding one where the base had
# none changes what `npm test` and its siblings execute.
cp "${TMP}/base.json" "${TMP}/base-with-test.json"
printf '%s\n' '{"name":"fixture","scripts":{"lint":"eslint ."}}' > "${TMP}/base.json"
for name in test start stop restart pack pnpm:devPreinstall; do
  expect wiring "an added bare ${name} lifecycle script" \
    "{\"name\":\"fixture\",\"scripts\":{\"lint\":\"eslint .\",\"${name}\":\"node x\"}}"
done
cp "${TMP}/base-with-test.json" "${TMP}/base.json"

got="$("${CLASSIFY[@]}" "${TMP}/base.json" "${TMP}/missing.json")"
if [[ "${got}" != "wiring" ]]; then
  echo "FAIL a missing head file: expected wiring, got ${got}" >&2
  failures=$((failures + 1))
else
  echo "ok a missing head file"
fi

# A repository whose ci.yml runs one entry from a scripts job and one from a
# Rust job, each gated through the changes job's outputs like the real one.
REPO="${TMP}/repo"
mkdir -p "${REPO}/.github/workflows" "${REPO}/scripts"
cat > "${REPO}/.github/workflows/ci.yml" <<'YAML'
on: pull_request
jobs:
  changes:
    runs-on: ubuntu-24.04
    outputs:
      rust-tui: ${{ steps.force.outputs.rust-tui }}
      scripts_tooling_selected: >-
        ${{ github.event_name != 'pull_request'
          || steps.force.outputs.scripts_ts == 'true' }}
      rust_linked_selected: ${{ steps.bases.outputs.rust_linked == 'true' }}
      policies_selected: ${{ steps.filter.outputs.policies == 'true' }}
    steps:
      - name: Resolve surface outputs
        id: force
        run: echo
      - name: Evaluate shared job eligibility
        id: bases
        env:
          RUST_LINKED: ${{ steps.force.outputs.terminal_product_controls == 'true' || steps.force.outputs.heavy == 'true' }}
        run: echo
  actions:
    needs: [changes]
    runs-on: ubuntu-24.04
    steps:
      - name: Check operator status verdicts
        if: needs.changes.outputs.scripts_tooling_selected == 'true'
        run: |
          npm run test:script:admission
  rust-tui-fast:
    needs: changes
    if: needs.changes.outputs.rust-tui == 'true'
    runs-on: ubuntu-24.04
    steps:
      - run: pnpm run lint:all
      - run: pnpm run check:ci
  rust-tui-linked:
    needs:
      - changes
    if: needs.changes.outputs.rust_linked_selected == 'true'
    runs-on: ubuntu-24.04
    steps:
      - uses: ./.github/actions/linked
  policies:
    needs: [changes]
    if: needs.changes.outputs.policies_selected == 'true'
    runs-on: ubuntu-24.04
    steps:
      - run: npm run check:policy
YAML
mkdir -p "${REPO}/.github/actions/linked"
printf 'runs:\n  using: composite\n  steps:\n    - shell: bash\n      run: pnpm \\\n        run test:linked\n' \
  > "${REPO}/.github/actions/linked/action.yml"
printf '#!/usr/bin/env bash\npnpm run check:wired\n' > "${REPO}/scripts/wired.sh"
printf '#!/usr/bin/env bash\npnpm run check:beside\n' > "${REPO}/.github/actions/linked/prepare.sh"
mkdir -p "${REPO}/tools/build"
printf 'all:\n\tpnpm run check:make\n' > "${REPO}/tools/build/Makefile"
cat > "${REPO}/base.json" <<'JSON'
{"name":"fixture","scripts":{
  "test:script:admission":"node --test a.ts",
  "lint:core":"eslint core",
  "lint:all":"pnpm run lint:core && eslint rest",
  "test:linked":"cargo test",
  "check:wired":"node w.ts",
  "check:ci":"pnpm run check:pending",
  "check:policy":"node p.ts",
  "check:beside":"node b.ts",
  "check:make":"node m.ts"}}
JSON
git -C "${REPO}" init -q
git -C "${REPO}" add .
SURFACES="rust-tui scripts_ts terminal_product_controls harn"

expect_repo() {
  local want="$1" label="$2" head="$3"
  printf '%s\n' "${head}" > "${REPO}/package.json"
  local got
  got="$(PATH_SURFACES="${SURFACES}" "${CLASSIFY[@]}" "${REPO}/base.json" "${REPO}/package.json")"
  if [[ "${got}" != "${want}" ]]; then
    echo "FAIL ${label}: expected ${want}, got ${got}" >&2
    failures=$((failures + 1))
  else
    echo "ok ${label}"
  fi
}

edit() {
  jq -c --arg name "$1" --arg command "$2" '.scripts[$name] = $command' "${REPO}/base.json"
}

expect_repo "scripts scripts_ts" "an entry only a scripts job runs forces no Rust surface" \
  "$(edit test:script:admission 'node --test a.ts b.ts')"
expect_repo "scripts rust-tui" "an entry a Rust job runs forces its surface" \
  "$(edit lint:all 'pnpm run lint:core')"
expect_repo "scripts rust-tui" "an entry reached through another entry forces its caller's job" \
  "$(edit lint:core 'eslint core --max-warnings 0')"
expect_repo "scripts terminal_product_controls" "a local action's entry resolves through a derived output" \
  "$(edit test:linked 'cargo test --workspace')"
expect_repo "scripts scripts_ts" "an added pre hook forces what its entry feeds" \
  "$(edit pretest:script:admission 'node prep.ts')"
expect_repo wiring "an entry a tracked shell script runs cannot be traced to a job" \
  "$(edit check:wired 'node w2.ts')"
expect_repo "scripts rust-tui" "an added entry an existing entry already calls forces its caller's job" \
  "$(edit check:pending 'node p.ts')"
expect_repo "scripts rust-tui" "a renamed entry forces the jobs of its old callers" \
  "$(jq -c '.scripts["lint:base"] = .scripts["lint:core"] | del(.scripts["lint:core"])' "${REPO}/base.json")"
expect_repo wiring "a job whose gate no forced surface opens falls back to the full suite" \
  "$(edit check:policy 'node p2.ts')"
expect_repo wiring "a script beside a local action cannot be traced to a job" \
  "$(edit check:beside 'node b2.ts')"
expect_repo wiring "a nested Makefile cannot be traced to a job" \
  "$(edit check:make 'node m2.ts')"
expect_repo additive "an added entry nothing runs" \
  "$(edit check:new 'node n.ts')"

if [[ "${failures}" -ne 0 ]]; then
  echo "${failures} package manifest classification case(s) failed" >&2
  exit 1
fi
echo "package manifest classification: 34 cases passed"
