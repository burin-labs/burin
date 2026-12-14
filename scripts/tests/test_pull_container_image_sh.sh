#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
readonly ROOT_DIR
readonly helper="${ROOT_DIR}/scripts/pull-container-image.sh"
tmp_dir="$(mktemp -d "${TMPDIR:-/tmp}/burin-container-pull-test.XXXXXX")"
readonly tmp_dir
trap 'rm -rf "${tmp_dir}"' EXIT

mkdir -p "${tmp_dir}/bin" "${tmp_dir}/locks"
cat >"${tmp_dir}/bin/docker" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
if [[ "$1" == "image" && "$2" == "inspect" ]]; then
  if [[ -n "${FAKE_INSPECT_HANG_ON:-}" ]]; then
    count=0
    [[ ! -f "${FAKE_INSPECT_COUNT}" ]] || count="$(<"${FAKE_INSPECT_COUNT}")"
    count=$((count + 1))
    printf '%s\n' "${count}" >"${FAKE_INSPECT_COUNT}"
    if ((count == FAKE_INSPECT_HANG_ON)); then
      printf '%s\n' "$$" >"${FAKE_DOCKER_PID}"
      if [[ "${FAKE_INSPECT_TRAP_ZERO:-0}" == "1" ]]; then
        trap 'exit 0' TERM
      fi
      printf 'ready\n' >"${FAKE_TIMEOUT_TRIGGER}"
      if [[ "${FAKE_INSPECT_TRAP_ZERO:-0}" == "1" ]]; then
        /bin/sleep 600
        exit 0
      fi
      exec /usr/bin/tail -f /dev/null
    fi
  fi
  [[ "${FAKE_IMAGE_PRESENT:-0}" == "1" || -e "${FAKE_DOCKER_IMAGE_STATE:-/dev/null/missing}" ]]
  exit
fi
[[ "$1" == "pull" ]]
if [[ "${FAKE_DOCKER_HANG:-0}" == "1" ]]; then
  printf '%s\n' "$$" >"${FAKE_DOCKER_PID}"
  printf 'ready\n' >"${FAKE_TIMEOUT_TRIGGER}"
  exec /usr/bin/tail -f /dev/null
fi
count=0
[[ ! -f "${FAKE_DOCKER_COUNT}" ]] || count="$(<"${FAKE_DOCKER_COUNT}")"
count=$((count + 1))
printf '%s\n' "${count}" >"${FAKE_DOCKER_COUNT}"
printf '%s\n' "$2" >>"${FAKE_DOCKER_LOG}"
if ((count >= FAKE_DOCKER_SUCCEED_ON)); then
  if [[ "${FAKE_DOCKER_FALSE_SUCCESS:-0}" != "1" ]]; then
    : >"${FAKE_DOCKER_IMAGE_STATE}"
  fi
  exit 0
fi
exit 1
SH
cat >"${tmp_dir}/bin/sleep" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
if [[ -n "${FAKE_TIMEOUT_TRIGGER:-}" && "$1" =~ ^[0-9]+$ ]] && (( $1 >= 30 && $1 <= 100 )); then
  IFS= read -r _ <"${FAKE_TIMEOUT_TRIGGER}"
  exit 0
fi
case "$1" in
  10|20) printf '%s\n' "$1" >>"${FAKE_SLEEP_LOG}" ;;
  *) exec /bin/sleep "$1" ;;
esac
SH
cat >"${tmp_dir}/bin/flock" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$*" >>"${FAKE_FLOCK_LOG}"
if [[ "${FAKE_USE_REAL_FLOCK:-0}" == "1" ]]; then
  exec "${REAL_FLOCK}" "$@"
fi
[[ "${FAKE_FLOCK_FAIL:-0}" != "1" ]]
SH
chmod +x "${tmp_dir}/bin/docker" "${tmp_dir}/bin/sleep" "${tmp_dir}/bin/flock"

run_helper() {
  PATH="${tmp_dir}/bin:${PATH}" \
    FAKE_DOCKER_COUNT="${tmp_dir}/count" \
    FAKE_DOCKER_LOG="${tmp_dir}/docker.log" \
    FAKE_DOCKER_IMAGE_STATE="${tmp_dir}/image" \
    FAKE_SLEEP_LOG="${tmp_dir}/sleep.log" \
    FAKE_FLOCK_LOG="${tmp_dir}/flock.log" \
    BURIN_CONTAINER_PULL_LOCK_ROOT="${tmp_dir}/locks" \
    "$@"
}

reset_fakes() {
  rm -f "${tmp_dir}/count" "${tmp_dir}/docker.log" "${tmp_dir}/image" "${tmp_dir}/sleep.log" "${tmp_dir}/flock.log"
}

reset_fakes
FAKE_IMAGE_PRESENT=1 FAKE_DOCKER_SUCCEED_ON=99 run_helper "${helper}" example.invalid/tool@sha256:abc
[[ ! -e "${tmp_dir}/count" ]]
[[ "$(<"${tmp_dir}/flock.log")" == "-w 300 9" ]]

reset_fakes
FAKE_DOCKER_SUCCEED_ON=3 run_helper "${helper}" example.invalid/tool@sha256:abc
[[ "$(<"${tmp_dir}/count")" == "3" ]]
[[ "$(cat "${tmp_dir}/sleep.log")" == $'10\n20' ]]
[[ "$(wc -l <"${tmp_dir}/docker.log" | tr -d ' ')" == "3" ]]

reset_fakes
if FAKE_DOCKER_SUCCEED_ON=1 FAKE_DOCKER_FALSE_SUCCESS=1 run_helper \
  "${helper}" example.invalid/tool@sha256:abc >/dev/null 2>&1; then
  echo "expected an absent image to defeat a false successful pull" >&2
  exit 1
fi

reset_fakes
if FAKE_DOCKER_SUCCEED_ON=99 BURIN_CONTAINER_PULL_ATTEMPTS=2 \
  BURIN_CONTAINER_PULL_BASE_DELAY_SECONDS=0 run_helper \
  "${helper}" example.invalid/tool@sha256:abc >/dev/null 2>&1; then
  echo "expected exhausted pulls to fail" >&2
  exit 1
fi
[[ "$(<"${tmp_dir}/count")" == "2" ]]

reset_fakes
if FAKE_FLOCK_FAIL=1 FAKE_DOCKER_SUCCEED_ON=1 run_helper \
  "${helper}" example.invalid/tool@sha256:abc >/dev/null 2>&1; then
  echo "expected a pull-lock timeout to fail" >&2
  exit 1
fi
[[ ! -e "${tmp_dir}/count" ]]

if BURIN_CONTAINER_PULL_ATTEMPTS=0 run_helper \
  "${helper}" example.invalid/tool@sha256:abc >/dev/null 2>&1; then
  echo "expected an invalid attempt count to fail" >&2
  exit 1
fi
if run_helper "${helper}" >/dev/null 2>&1; then
  echo "expected a missing image to fail" >&2
  exit 1
fi

# An unresponsive pull must terminate before the lock-wait budget and release
# the real lock. The outer watchdog makes the old unbounded helper fail safely.
real_flock="$(command -v flock || true)"
if [[ -z "$real_flock" && "$(uname -s)" == Linux ]]; then
  echo "the Linux lock-release test requires flock" >&2
  exit 1
fi
if [[ -n "$real_flock" ]]; then
  # Release the inner watchdog only after the fake Docker command enters the
  # intended hung path. A generous real budget leaves startup and scheduling
  # out of the assertion; the outer watchdog still bounds a broken fixture.
  mkfifo "${tmp_dir}/timeout-trigger"
  reset_fakes
  rc=0
  PATH="${tmp_dir}/bin:${PATH}" \
    FAKE_DOCKER_HANG=1 FAKE_DOCKER_PID="${tmp_dir}/hung-pid" FAKE_TIMEOUT_TRIGGER="${tmp_dir}/timeout-trigger" \
    FAKE_FLOCK_LOG="${tmp_dir}/flock.log" FAKE_USE_REAL_FLOCK=1 REAL_FLOCK="$real_flock" \
    FAKE_SLEEP_LOG="${tmp_dir}/sleep.log" BURIN_CONTAINER_PULL_LOCK_ROOT="${tmp_dir}/locks" \
    BURIN_CONTAINER_PULL_LOCK_TIMEOUT_SECONDS=130 \
    "${ROOT_DIR}/scripts/run-with-watchdog.sh" 200 "${helper}" example.invalid/hung@sha256:abc \
      >"${tmp_dir}/hung.log" 2>&1 || rc=$?
  [[ "$rc" == 1 ]] || { echo "hung pull did not return its own bounded failure (status $rc)" >&2; exit 1; }
  [[ -s "${tmp_dir}/hung-pid" ]] || { echo "hung Docker control did not start" >&2; exit 1; }
  grep -Fq "Container image pull budget exhausted" "${tmp_dir}/hung.log" \
    || { echo "hung pull did not report its deadline" >&2; exit 1; }
  if kill -0 "$(<"${tmp_dir}/hung-pid")" 2>/dev/null; then
    echo "hung Docker child survived its deadline" >&2
    exit 1
  fi
  if command -v sha256sum >/dev/null 2>&1; then
    image_key="$(printf '%s' example.invalid/hung@sha256:abc | sha256sum | cut -d' ' -f1)"
  else
    image_key="$(printf '%s' example.invalid/hung@sha256:abc | shasum -a 256 | cut -d' ' -f1)"
  fi
  exec 8>"${tmp_dir}/locks/${image_key}.lock"
  "$real_flock" -n 8 || { echo "image lock remained held after the pull failed" >&2; exit 1; }
  "$real_flock" -u 8
  exec 8>&-

  # Both the initial cache lookup and the post-pull verification run while
  # holding the same lock and must fit within the same deadline.
  for inspect_case in 1 2 2-trap; do
    inspect_number="${inspect_case%%-*}"
    trap_zero=0
    [[ "$inspect_case" != *-trap ]] || trap_zero=1
    reset_fakes
    rm -f "${tmp_dir}/inspect-count" "${tmp_dir}/hung-pid"
    rc=0
    PATH="${tmp_dir}/bin:${PATH}" \
      FAKE_DOCKER_COUNT="${tmp_dir}/count" FAKE_DOCKER_LOG="${tmp_dir}/docker.log" \
      FAKE_DOCKER_IMAGE_STATE="${tmp_dir}/image" FAKE_DOCKER_SUCCEED_ON=1 \
      FAKE_INSPECT_COUNT="${tmp_dir}/inspect-count" FAKE_INSPECT_HANG_ON="$inspect_number" \
      FAKE_INSPECT_TRAP_ZERO="$trap_zero" \
      FAKE_DOCKER_PID="${tmp_dir}/hung-pid" FAKE_TIMEOUT_TRIGGER="${tmp_dir}/timeout-trigger" FAKE_FLOCK_LOG="${tmp_dir}/flock.log" \
      FAKE_USE_REAL_FLOCK=1 REAL_FLOCK="$real_flock" FAKE_SLEEP_LOG="${tmp_dir}/sleep.log" \
      BURIN_CONTAINER_PULL_LOCK_ROOT="${tmp_dir}/locks" BURIN_CONTAINER_PULL_LOCK_TIMEOUT_SECONDS=130 \
      "${ROOT_DIR}/scripts/run-with-watchdog.sh" 200 "${helper}" example.invalid/hung@sha256:abc \
        >"${tmp_dir}/hung-inspect.log" 2>&1 || rc=$?
    [[ "$rc" == 1 ]] || { echo "inspect $inspect_number did not return its bounded failure (status $rc)" >&2; exit 1; }
    [[ -s "${tmp_dir}/hung-pid" ]] || { echo "inspect $inspect_number control did not start" >&2; exit 1; }
    [[ "$(<"${tmp_dir}/inspect-count")" == "$inspect_number" ]] || { echo "wrong inspection hung" >&2; exit 1; }
    if kill -0 "$(<"${tmp_dir}/hung-pid")" 2>/dev/null; then
      echo "inspect $inspect_number survived its deadline" >&2
      exit 1
    fi
    exec 8>"${tmp_dir}/locks/${image_key}.lock"
    "$real_flock" -n 8 || { echo "inspect $inspect_number retained the image lock" >&2; exit 1; }
    "$real_flock" -u 8
    exec 8>&-
  done
fi

echo "ok: pull-container-image"
