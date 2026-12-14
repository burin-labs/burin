#!/bin/bash

# Copy one path of a live checkout without generated Harn runtime state that
# other processes create and replace while it is copied.
#
# A test that snapshots `scripts/` with `cp -R` walks `scripts/tests/.harn-tmp/`,
# where every concurrently running Harn test keeps its own `std/testing` temp
# folder and deletes it when that test ends. A folder that disappears mid-walk
# fails the copy (`cp: cannot stat .../harn-test-…`), so the snapshot's result
# depended on what its siblings were doing. Those folders are ignored runtime
# state that no copy needs; this never descends into them.
#
# Usage: copy_source_tree SOURCE_ROOT RELATIVE_PATH DESTINATION_ROOT
# Writes DESTINATION_ROOT/RELATIVE_PATH. RELATIVE_PATH may name a file.
# fetch-harn owns this exact ignored bundle. Authored Resources and unrelated
# bin directories remain source; callers select the runtime independently.
COPY_SOURCE_TREE_EXCLUDES=(.harn-tmp .harn-state .harn-runs Sources/BurinCore/Resources/bin)

copy_source_tree() {
  local source_root="$1" relative="$2" destination_root="$3"
  local excludes=() name
  [[ -e "${source_root}/${relative}" ]] \
    || { echo "copy_source_tree: missing ${source_root}/${relative}" >&2; return 1; }
  for name in "${COPY_SOURCE_TREE_EXCLUDES[@]}"; do
    excludes+=("--exclude=${name}")
  done
  mkdir -p "$destination_root"
  tar -C "$source_root" "${excludes[@]}" -cf - "$relative" | tar -C "$destination_root" -xf -
  # Both ends must succeed, whether or not the caller set pipefail.
  local statuses=("${PIPESTATUS[@]}")
  [[ "${statuses[0]}" == 0 && "${statuses[1]}" == 0 ]]
}
