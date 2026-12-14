#!/usr/bin/env bash
set -euo pipefail

usage() {
  echo "usage: repair-swiftpm-repository-cache.sh PATH_TO_REPOSITORIES" >&2
}

if [ "$#" -ne 1 ]; then
  usage
  exit 2
fi

requested_root="$1"
if [ "$(basename "$requested_root")" != "repositories" ]; then
  echo "repair-swiftpm-repository-cache: refusing a path not named repositories: ${requested_root}" >&2
  exit 2
fi

if [ ! -e "$requested_root" ]; then
  echo "repair-swiftpm-repository-cache: no cache at ${requested_root}"
  exit 0
fi
if [ ! -d "$requested_root" ] || [ -L "$requested_root" ]; then
  echo "repair-swiftpm-repository-cache: cache root must be a real directory: ${requested_root}" >&2
  exit 2
fi

cache_root="$(cd "$requested_root" && pwd -P)"
if [ "$cache_root" = "/" ] || [ "$cache_root" = "${HOME:-}" ]; then
  echo "repair-swiftpm-repository-cache: refusing unsafe cache root: ${cache_root}" >&2
  exit 2
fi

repaired=0
while IFS= read -r -d '' repository; do
  if [ -d "$repository" ] && [ ! -L "$repository" ] \
    && git -C "$repository" rev-parse --git-dir >/dev/null 2>&1 \
    && git -C "$repository" show-ref --quiet \
    && git -C "$repository" fsck --connectivity-only --no-dangling >/dev/null 2>&1; then
    continue
  fi

  case "$repository" in
    "$cache_root"/*) ;;
    *)
      echo "repair-swiftpm-repository-cache: refusing path outside cache root: ${repository}" >&2
      exit 2
      ;;
  esac

  echo "repair-swiftpm-repository-cache: removing corrupt clone $(basename "$repository")" >&2
  rm -rf -- "$repository"
  repaired=$((repaired + 1))
done < <(find "$cache_root" -mindepth 1 -maxdepth 1 -print0)

echo "repair-swiftpm-repository-cache: repaired=${repaired}"
