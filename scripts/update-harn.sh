#!/usr/bin/env bash
# Moves Burin to another Harn release: every place that names the version, the
# lockfile, and every file that is generated from Harn. Ends with an error when
# a place still names another version.
#
#   scripts/update-harn.sh v0.10.206
#
# With the version Burin already has, it rewrites the generated files only.
set -euo pipefail

version="${1:-}"
[[ "$version" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "usage: scripts/update-harn.sh vX.Y.Z" >&2; exit 64; }
cd "$(dirname "${BASH_SOURCE[0]}")/.."
previous="$(cat .harn-version)"
words=spec/user-facing-prose-vocabulary.json

generate() { node --experimental-strip-types --no-warnings "scripts/$1"; }
harn_file() { curl -fsSL "https://raw.githubusercontent.com/burin-labs/harn/$1/$2"; }

# The words in this file are copied by hand, so a person reads the sources again
# when they changed. Compared first, before anything here is rewritten.
if [ "$version" != "$previous" ]; then
  changed=()
  while IFS= read -r source; do
    old="$(harn_file "$previous" "$source")"
    new="$(harn_file "$version" "$source")"
    [ "$old" = "$new" ] || changed+=("$source")
  done < <(node -p "JSON.parse(require('fs').readFileSync('$words', 'utf8')).vendoredFrom.sources.map((s) => s.split(' ')[0]).join('\n')")

  echo "$version" > .harn-version
  git ls-files -z -- 'crates/burin-tui/*Cargo.toml' "$words" |
    PREVIOUS="$previous" VERSION="$version" xargs -0 perl -pi -e '
      s/"previousHarnVersion": "\K[^"]+/$ENV{PREVIOUS}/;
      s/"harnVersion": "\K[^"]+/$ENV{VERSION}/;
      s/burin-labs\/harn(?:\.git)?",\s*tag = "\K[^"]+/$ENV{VERSION}/g'
fi

pnpm install --frozen-lockfile
./scripts/fetch-harn.sh
cargo metadata --manifest-path crates/burin-tui/Cargo.toml --format-version 1 > /dev/null
generate generate-protocol-bindings.ts
generate generate-secret-catalog-swift.ts
generate generate-crystallization-bundle-swift.ts
generate generate-model-catalog.ts
generate generate-candidate-session-update-contract.ts
./scripts/harnw run scripts/generate-headless-cli-arguments.harn
pnpm run codegen:host-capabilities
pnpm run codegen:sandbox-profile-mapping

status=0
if [ "$version" != "$previous" ]; then
  # The one line that may name it says what came before.
  if git grep -nF "$previous" -- . ':!*CHANGELOG.md' | grep -v '"previousHarnVersion"'; then
    echo "These places still name $previous." >&2
    status=1
  fi
  for source in ${changed[@]+"${changed[@]}"}; do
    echo "Changed in Harn: $source. Read it again and check the words in $words." >&2
    status=1
  done
fi
if [ "$(grep -oE 'burin-labs/harn(\.git)?\?[^"]*' crates/burin-tui/Cargo.lock | sed 's/\.git?/?/' | sort -u | wc -l)" -ne 1 ]; then
  echo "crates/burin-tui/Cargo.lock takes Harn from more than one place." >&2
  status=1
fi
exit "$status"
