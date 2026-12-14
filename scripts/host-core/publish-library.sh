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
# Loaded readers retain their inode. Never truncate or rewrite it in place.
if ! cmp -s "$STAGED_LIBRARY" "$LINK_LIBRARY"; then
  mv -f "$STAGED_LIBRARY" "$LINK_LIBRARY"
fi
