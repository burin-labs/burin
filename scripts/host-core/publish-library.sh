#!/usr/bin/env bash
set -euo pipefail

if [[ $# != 2 || ! -s "$1" || ! -d "$(dirname "$2")" ]]; then
  echo "usage: publish-library.sh <built-library> <existing-link-directory/library>" >&2
  exit 64
fi
LIBRARY="$1"
LINK_LIBRARY="$2"
STAGING="$(mktemp -d "$(dirname "$LINK_LIBRARY")/.publish.XXXXXX")"
trap 'rm -rf "$STAGING"' EXIT
STAGED_LIBRARY="$STAGING/$(basename "$LINK_LIBRARY")"
cp "$LIBRARY" "$STAGED_LIBRARY"
if [[ "$STAGED_LIBRARY" == *.dylib ]]; then
  install_name_tool -id '@rpath/libburin_host_core_ffi.dylib' "$STAGED_LIBRARY"
fi
# The library and the app open the same databases, and only one SQLite can hold
# their locks. The Rust crates bring their own copy unless the build says no.
SYMBOLS="$(nm -U "$STAGED_LIBRARY")"
if [[ "$SYMBOLS" == *" _sqlite3_open_v2"* ]]; then
  echo "$LIBRARY contains its own SQLite; build it with 'make host-core'" >&2
  exit 1
fi
# Loaded readers retain their inode. Never truncate or rewrite it in place.
if ! cmp -s "$STAGED_LIBRARY" "$LINK_LIBRARY"; then
  mv -f "$STAGED_LIBRARY" "$LINK_LIBRARY"
fi
