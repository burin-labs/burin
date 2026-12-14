#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
PROFILE="${1:-debug}"
MODE="${2:-check}"
case "$PROFILE" in
  debug) CARGO_PROFILE=dev ;;
  release) CARGO_PROFILE=release ;;
  *) echo "host-core: expected debug or release profile" >&2; exit 64 ;;
esac
case "$MODE" in
  check | generate) ;;
  *) echo "host-core: expected check or generate mode" >&2; exit 64 ;;
esac
if [[ $# -gt 2 ]]; then
  echo "usage: $0 [debug|release] [check|generate]" >&2
  exit 64
fi

cd "$ROOT"
if [[ "$(uname -s)" == Darwin ]]; then
  # Match the product's supported floor, including C dependencies built by Cargo.
  MACOSX_DEPLOYMENT_TARGET="$(/usr/libexec/PlistBuddy -c 'Print :LSMinimumSystemVersion' "$ROOT/Sources/BurinApp/Info.plist")"
  export MACOSX_DEPLOYMENT_TARGET
  # Swift and this library share live databases and must share SQLite's locks.
  SQLITE_SDK="$(xcrun --sdk macosx --show-sdk-path)"
  export LIBSQLITE3_SYS_USE_PKG_CONFIG=1
  export SQLITE3_NO_PKG_CONFIG=1
  export SQLITE3_LIB_DIR="$SQLITE_SDK/usr/lib"
  export SQLITE3_INCLUDE_DIR="$SQLITE_SDK/usr/include"
  export SQLITE3_STATIC=0
fi
GENERATED="$(mktemp -d "${TMPDIR:-/tmp}/burin-host-core.XXXXXX")"
trap 'rm -rf "$GENERATED"' EXIT

built_artifact() {
  python3 - "$1" "$2" "$3" <<'PY'
import json
import os
import sys

log, target, kind = sys.argv[1:]
artifacts = []
with open(log) as messages:
    for line in messages:
        record = json.loads(line)
        if record.get("reason") != "compiler-artifact" or record["target"]["name"] != target:
            continue
        if kind == "cdylib" and "cdylib" in record["target"]["crate_types"]:
            artifacts.extend(path for path in record["filenames"] if path.endswith((".dylib", ".so", ".dll")))
        elif kind == "bin" and record.get("executable"):
            artifacts.append(record["executable"])
if len(artifacts) != 1 or not os.path.isfile(artifacts[0]) or os.path.getsize(artifacts[0]) == 0:
    sys.exit(f"host-core: expected one measured {kind} artifact for {target}, found {len(artifacts)}")
print(artifacts[0])
PY
}

cargo_build() {
  local log="$1"
  shift
  if ./scripts/tui-cargo.sh build "$@" --message-format=json-render-diagnostics > "$log"; then
    return 0
  else
    local status=$?
    cat "$log" >&2
    return "$status"
  fi
}
# This dispatcher owns the pinned compiler, locked graph, private Cargo output,
# job limit and inherited build slot. Explicit packages exclude the products.
cargo_build "$GENERATED/library.jsonl" -p burin-host-core-ffi --profile "$CARGO_PROFILE"
LIBRARY="$(built_artifact "$GENERATED/library.jsonl" burin_host_core_ffi cdylib)"
if [[ "$(uname -s)" == Darwin ]]; then
  xcrun swift "$ROOT/.github/checks/macos-sqlite-linkage.swift" --binary "$LIBRARY"
fi
# Build the CLI separately so its UniFFI features cannot unify into the shipped
# wrapper. The generator is a host tool and needs no release optimization.
cargo_build "$GENERATED/generator.jsonl" -p burin-host-core-bindgen
GENERATOR="$(built_artifact "$GENERATED/generator.jsonl" burin-host-core-bindgen bin)"
test -x "$GENERATOR"

cd "$ROOT/crates/burin-tui"
"$GENERATOR" generate "$LIBRARY" --language swift \
  --config "$ROOT/scripts/host-core/uniffi.toml" --out-dir "$GENERATED" --no-format

# There is exactly one exported wrapper module. Never accept a missing or
# partial generator result as a successful drift check.
shopt -s nullglob
SWIFT=("$GENERATED"/*.swift)
HEADERS=("$GENERATED"/*.h)
MODULES=("$GENERATED"/*.modulemap)
if [[ ${#SWIFT[@]} != 1 || ${#HEADERS[@]} != 1 || ${#MODULES[@]} != 1 ]]; then
  echo "host-core: expected one Swift file, header and module map" >&2
  exit 1
fi
HEADER_NAME="$(basename "${HEADERS[0]}")"
if [[ "$HEADER_NAME" != BurinHostCoreFFI.h ]]; then
  echo "host-core: generated header does not match configured FFI module" >&2
  exit 1
fi

project_file() {
  local input="$1" output="$2"
  if [[ "$MODE" == generate ]]; then
    mkdir -p "$(dirname "$output")"
    cp "$input" "$output"
  elif ! cmp -s "$input" "$output"; then
    echo "host-core: missing or stale generated file: ${output#"$ROOT/"}" >&2
    exit 1
  fi
}
project_file "${SWIFT[0]}" "$ROOT/Sources/BurinHostCoreBindings/BurinHostCoreBindings.swift"
project_file "${HEADERS[0]}" "$ROOT/Sources/BurinHostCoreFFI/$HEADER_NAME"
project_file "${MODULES[0]}" "$ROOT/Sources/BurinHostCoreFFI/module.modulemap"

# A shared library isolates Harn's C dependencies from the editor's parsers.
# Cargo output may be redirected; Swift uses one worktree-local link directory.
LINK_DIR="$ROOT/.build/host-core/$PROFILE"
mkdir -p "$LINK_DIR"
LINK_LIBRARY="$LINK_DIR/$(basename "$LIBRARY")"
bash "$ROOT/scripts/host-core/publish-library.sh" "$LIBRARY" "$LINK_LIBRARY"
rm -f "$LINK_DIR/libburin_host_core_ffi.a"
