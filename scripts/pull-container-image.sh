#!/usr/bin/env bash
set -euo pipefail

usage() {
  echo "Usage: $0 <container-image>" >&2
}

positive_integer() {
  [[ "$1" =~ ^[1-9][0-9]*$ ]]
}

nonnegative_integer() {
  [[ "$1" =~ ^[0-9]+$ ]]
}

if [[ $# -ne 1 || -z "$1" || "$1" == -* ]]; then
  usage
  exit 2
fi

readonly image="$1"
readonly attempts="${BURIN_CONTAINER_PULL_ATTEMPTS:-3}"
readonly base_delay_seconds="${BURIN_CONTAINER_PULL_BASE_DELAY_SECONDS:-10}"
readonly lock_timeout_seconds="${BURIN_CONTAINER_PULL_LOCK_TIMEOUT_SECONDS:-300}"
readonly lock_root="${BURIN_CONTAINER_PULL_LOCK_ROOT:-/tmp/burin-container-pulls}"
script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
readonly script_dir

if ! positive_integer "${attempts}"; then
  echo "BURIN_CONTAINER_PULL_ATTEMPTS must be a positive integer" >&2
  exit 2
fi
if ! nonnegative_integer "${base_delay_seconds}"; then
  echo "BURIN_CONTAINER_PULL_BASE_DELAY_SECONDS must be a nonnegative integer" >&2
  exit 2
fi
if ! positive_integer "${lock_timeout_seconds}"; then
  echo "BURIN_CONTAINER_PULL_LOCK_TIMEOUT_SECONDS must be a positive integer" >&2
  exit 2
fi

# Multiple Actions workers share one Docker daemon on a self-hosted machine.
# Serialize pulls for the same immutable image so containerd never has two
# writers committing the same layer. Re-check after the lock because another
# worker may have populated the image while this process was waiting.
mkdir -p "${lock_root}"
if command -v sha256sum >/dev/null 2>&1; then
  image_key="$(printf '%s' "${image}" | sha256sum | cut -d' ' -f1)"
else
  image_key="$(printf '%s' "${image}" | shasum -a 256 | cut -d' ' -f1)"
fi
readonly image_key
if command -v flock >/dev/null 2>&1; then
  exec 9>"${lock_root}/${image_key}.lock"
  if ! flock -w "${lock_timeout_seconds}" 9; then
    echo "Timed out waiting for the container image pull lock: ${image}" >&2
    exit 1
  fi
else
  # macOS does not ship flock. The CI consumers are Linux, where the shared
  # Docker-daemon race exists and util-linux provides flock; keep local use
  # functional instead of requiring a nonstandard package.
  echo "flock unavailable; pulling without a host-wide lock" >&2
fi

# Leave time for the existing watchdog's TERM/KILL cleanup before another
# worker's lock wait expires. The budget covers both image inspections, all
# pulls, and retry delays while this process holds the lock.
pull_budget_seconds=$((lock_timeout_seconds - 30))
if ((pull_budget_seconds < 1)); then
  pull_budget_seconds=1
fi
readonly pull_deadline=$((SECONDS + pull_budget_seconds))

bounded_image_inspect() {
  local remaining=$((pull_deadline - SECONDS))
  local status=0
  if ((remaining <= 0)); then
    return 124
  fi
  "${script_dir}/run-with-watchdog.sh" "${remaining}" docker image inspect "${image}" \
    >/dev/null 2>&1 || status=$?
  # A child can trap SIGTERM and exit zero after the watchdog has fired.
  if ((SECONDS >= pull_deadline)); then
    return 124
  fi
  return "$status"
}

if bounded_image_inspect; then
  echo "Container image already present: ${image}"
  exit 0
else
  status=$?
  if ((status == 124 || status == 137)); then
    echo "Container image inspection budget exhausted: ${image}" >&2
    exit 1
  fi
fi

for ((attempt = 1; attempt <= attempts; attempt++)); do
  remaining=$((pull_deadline - SECONDS))
  if ((remaining <= 0)); then
    echo "Container image pull budget exhausted: ${image}" >&2
    exit 1
  fi
  if "${script_dir}/run-with-watchdog.sh" "${remaining}" docker pull "${image}"; then
    if ! bounded_image_inspect; then
      echo "Docker reported success but the requested image is unavailable: ${image}" >&2
      exit 1
    fi
    exit 0
  else
    status=$?
    if ((status == 124 || status == 137)); then
      echo "Container image pull budget exhausted: ${image}" >&2
      exit 1
    fi
  fi
  if ((attempt == attempts)); then
    break
  fi
  delay=$((attempt * base_delay_seconds))
  remaining=$((pull_deadline - SECONDS))
  if ((delay >= remaining)); then
    echo "Container image pull budget exhausted before retry: ${image}" >&2
    exit 1
  fi
  echo "docker pull ${image} failed (attempt ${attempt}/${attempts}); retrying in ${delay}s" >&2
  sleep "${delay}"
done

echo "Failed to pull ${image} after ${attempts} attempts" >&2
exit 1
