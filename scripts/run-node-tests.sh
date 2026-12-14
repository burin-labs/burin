#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=scripts/lib/parallel-slots.sh
source "${ROOT_DIR}/scripts/lib/parallel-slots.sh"

exec node --experimental-strip-types --no-warnings --test \
  --test-concurrency="$(parallel_slots)" "$@"
