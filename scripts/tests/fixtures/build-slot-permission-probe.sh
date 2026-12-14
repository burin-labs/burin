#!/usr/bin/env bash
set -euo pipefail

# shellcheck source=../../build-slot.sh
source "$1"
holder_dir="$2"
pid="$3"
expected="$4"

if [[ "$expected" == denied-live ]] && kill -0 "$pid" 2>/dev/null; then
  echo 'control failed: the sandbox did not deny the process probe' >&2
  exit 1
fi
if build_slot_holder_alive "$holder_dir"; then
  [[ "$expected" == denied-live ]]
else
  [[ "$expected" == dead ]]
fi
