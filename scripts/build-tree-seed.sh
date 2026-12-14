#!/usr/bin/env bash
# Restore and publish immutable copy-on-write build-tree snapshots.
#
# Each snapshot is scoped to one build system, host toolchain, and profile.
# Consumers receive a private clone: build tools never mutate the shared seed.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"

usage() {
  echo "usage: $0 <key|restore|publish> swift <profile> [build-dir storage-root]" >&2
  exit 2
}

validate_segment() {
  [[ "$1" =~ ^[A-Za-z0-9._-]+$ ]] || {
    echo "error: build seed identifiers may contain only letters, digits, dots, underscores, or hyphens" >&2
    return 2
  }
}

seed_key() {
  local kind="$1"
  local profile="$2"
  local override="${BURIN_BUILD_TREE_SEED_KEY:-}"
  validate_segment "${profile}"
  if [[ -n "${override}" ]]; then
    validate_segment "${override}"
    printf '%s\n' "${override}"
    return
  fi

  {
    printf 'burin-build-tree-seed:v1\nkind=%s\nprofile=%s\n' "${kind}" "${profile}"
    uname -s
    uname -m
    if [[ "${kind}:${profile}" == "swift:native-acceptance" ]]; then
      git -C "${repo_root}" rev-parse 'HEAD^{tree}'
    fi
    case "${kind}" in
      swift)
        command -v swift >/dev/null 2>&1
        swift --version 2>&1
        swift -print-target-info 2>&1
        ;;
      *) return 2 ;;
    esac
  } | shasum -a 256 | awk '{print $1}'
}

directory_is_empty() {
  [[ ! -d "$1" ]] || [[ -z "$(find "$1" -mindepth 1 -maxdepth 1 -print -quit)" ]]
}

cow_clone_supported() {
  local sample_file="$1"
  local probe_file="$2"
  local status=0
  case "$(uname -s)" in
    Darwin) cp -cP "${sample_file}" "${probe_file}" >/dev/null 2>&1 || status=$? ;;
    Linux) cp --reflink=always -- "${sample_file}" "${probe_file}" >/dev/null 2>&1 || status=$? ;;
    *) status=1 ;;
  esac
  rm -f -- "${probe_file}"
  return "${status}"
}

copy_tree_cow() {
  local source="$1"
  local destination="$2"
  local sample_file=""
  local probe_file

  # Filesystem-independent test coverage. Production deliberately has no byte
  # copy fallback: duplicating a multi-GiB build tree violates this feature's
  # latency and disk contract.
  if [[ "${BURIN_BUILD_TREE_SEED_TEST_COPY:-0}" == "1" ]]; then
    mkdir -p "${destination}"
    cp -R "${source}/." "${destination}"
    return
  fi

  while IFS= read -r -d '' sample_file; do break; done < <(find "${source}" -type f -print0)
  [[ -n "${sample_file}" ]] || return 1
  mkdir -p "$(dirname "${destination}")"
  probe_file="$(dirname "${destination}")/.burin-build-seed-probe-$$-${RANDOM}"
  cow_clone_supported "${sample_file}" "${probe_file}" || return 1
  case "$(uname -s)" in
    Darwin)
      mkdir -p "${destination}"
      cp -cRp "${source}/." "${destination}"
      ;;
    Linux)
      mkdir -p "${destination}"
      cp --reflink=always -a "${source}/." "${destination}/"
      ;;
    *) return 1 ;;
  esac
}

cleanup_stage() {
  local stage="$1"
  local parent="$2"
  case "${stage}" in
    "${parent}"/.burin-build-seed-stage-*) rm -rf -- "${stage}" ;;
    *) echo "refusing to clean unexpected build seed staging path: ${stage}" >&2 ;;
  esac
}

acquire_lock() {
  local lock_dir="$1"
  local owner=""
  local stale_lock=""
  if ! mkdir "${lock_dir}" 2>/dev/null; then
    if [[ -f "${lock_dir}/pid" ]]; then
      owner="$(tr -d '[:space:]' < "${lock_dir}/pid")"
    fi
    # A killed setup must not disable this optional cache forever. The cache is
    # host-local, so a recorded PID that no longer exists identifies a stale
    # lock. A missing owner is treated as live because its creator may still be
    # between the atomic mkdir and this metadata write.
    if [[ "${owner}" =~ ^[1-9][0-9]*$ ]] && ! kill -0 "${owner}" 2>/dev/null; then
      stale_lock="${lock_dir}.stale-$$-${RANDOM}"
      # Rename is the compare-and-swap: only the contender that moved the
      # observed stale lock may delete it and retry acquisition.
      mv "${lock_dir}" "${stale_lock}" 2>/dev/null || return 1
      rm -rf -- "${stale_lock}"
      mkdir "${lock_dir}" 2>/dev/null || return 1
    else
      return 1
    fi
  fi
  printf '%s\n' "$$" > "${lock_dir}/pid"
}

latest_snapshot() {
  local snapshots="$1"
  { find "${snapshots}" -mindepth 1 -maxdepth 1 -type d -print 2>/dev/null || true; } |
    sort -r |
    while IFS= read -r candidate; do
      if [[ -f "${candidate}/.burin-build-tree-seed" ]]; then
        printf '%s\n' "${candidate}"
        break
      fi
    done
}

remove_obsolete_snapshot() {
  local snapshot="$1"
  if ! rm -rf -- "${snapshot}"; then
    echo "Build seed cleanup skipped: could not remove obsolete snapshot ${snapshot}" >&2
  fi
}

restore_seed() (
  local kind="$1" profile="$2" build_dir="$3" storage_root="$4"
  local key profile_root snapshots snapshot lock_dir build_parent stage=""
  key="$(seed_key "${kind}" "${profile}")" || return 0
  profile_root="${storage_root%/}/build-tree-seeds/${kind}/${profile}"
  snapshots="${profile_root}/${key}"
  snapshot="$(latest_snapshot "${snapshots}")"
  [[ -n "${snapshot}" ]] || { echo "Build seed: cold; kind=${kind}; profile=${profile}; key=${key}; reason=no matching snapshot"; return 0; }
  if [[ "${kind}:${profile}" == "swift:native-acceptance" ]]; then
    node "${repo_root}/scripts/native-build-artifact.ts" verify --repository "${repo_root}" \
      --build "${snapshot}" --toolchain-key "${key}" --receipt "${snapshot}/.burin-native-acceptance.json" || return 1
  fi
  directory_is_empty "${build_dir}" || { echo "Build seed: existing target; destination=${build_dir}"; return 0; }

  mkdir -p "${profile_root}"
  lock_dir="${profile_root}/.lock"
  acquire_lock "${lock_dir}" || return 0
  trap '
    [[ -z "${stage:-}" ]] || cleanup_stage "${stage}" "${build_parent}"
    rm -rf -- "${lock_dir}"
  ' EXIT
  # Re-select under the lock so pruning cannot race the clone.
  snapshot="$(latest_snapshot "${snapshots}")"
  [[ -n "${snapshot}" ]] || return 0
  build_parent="$(dirname "${build_dir}")"
  mkdir -p "${build_parent}"
  stage="${build_parent}/.burin-build-seed-stage-$$-${RANDOM}"
  if ! copy_tree_cow "${snapshot}" "${stage}"; then
    cleanup_stage "${stage}" "${build_parent}"
    stage=""
    echo "Build seed skipped: copy-on-write clones are unavailable."
    return 0
  fi
  if [[ "${kind}:${profile}" == "swift:native-acceptance" ]]; then
    node "${repo_root}/scripts/native-build-artifact.ts" verify --repository "${repo_root}" \
      --build "${stage}" --toolchain-key "${key}" --receipt "${stage}/.burin-native-acceptance.json" || return 1
  fi
  rm -f -- "${stage}/.burin-build-tree-seed"
  directory_is_empty "${build_dir}" || return 0
  if [[ -d "${build_dir}" ]] && ! rmdir "${build_dir}" 2>/dev/null; then return 0; fi
  [[ ! -e "${build_dir}" ]] || return 0
  if mv "${stage}" "${build_dir}" 2>/dev/null; then
    stage=""
    # The marker's mtime is the snapshot's last use; prune-idle reads it.
    touch "${snapshot}/.burin-build-tree-seed" 2>/dev/null || true
    echo "Restored ${kind} ${profile} build seed from ${snapshot} -> ${build_dir}; key=${key}"
  fi
)

publish_seed() (
  local kind="$1" profile="$2" build_dir="$3" storage_root="$4"
  local key profile_root snapshots lock_dir stage="" snapshot max_kib build_kib keep old native_census=""
  [[ -d "${build_dir}" ]] || return 0
  key="$(seed_key "${kind}" "${profile}")" || return 0
  profile_root="${storage_root%/}/build-tree-seeds/${kind}/${profile}"
  snapshots="${profile_root}/${key}"
  if [[ "${kind}:${profile}" == "swift:native-acceptance" ]]; then
    [[ -n "${BURIN_NATIVE_GAUNTLET_PRODUCER:-}" ]] || { echo "Native retention skipped: no current gauntlet producer receipt."; return 0; }
    node "${repo_root}/scripts/native-build-artifact.ts" seal --repository "${repo_root}" \
      --build "${build_dir}" --toolchain-key "${key}" --receipt "${build_dir}/.burin-native-acceptance.json" \
      --producer "${BURIN_NATIVE_GAUNTLET_PRODUCER}" || return 1
  fi
  max_kib="${BURIN_BUILD_TREE_SEED_MAX_KIB:-16777216}"
  [[ "${max_kib}" =~ ^[1-9][0-9]*$ ]] || {
    echo "error: BURIN_BUILD_TREE_SEED_MAX_KIB must be a positive integer" >&2
    return 2
  }
  # Swift snapshots are published intact, so avoid staging an oversized tree.
  build_kib="$(du -sk "${build_dir}" | awk '{print $1}')" || return 0
  if [[ ! "${build_kib}" =~ ^[0-9]+$ ]] || (( build_kib > max_kib )); then
    echo "Build seed publish skipped: ${kind} tree size ${build_kib:-unknown} KiB exceeds the ${max_kib} KiB ceiling."
    return 0
  fi

  mkdir -p "${profile_root}"
  lock_dir="${profile_root}/.lock"
  acquire_lock "${lock_dir}" || return 0
  trap '
    [[ -z "${stage:-}" ]] || cleanup_stage "${stage}" "${snapshots}"
    [[ -z "${native_census:-}" ]] || rm -f -- "${native_census}"
    rm -rf -- "${lock_dir}"
  ' EXIT
  if [[ "${kind}:${profile}" == "swift:native-acceptance" ]]; then
    if ! "${repo_root}/scripts/ci/require-disk-headroom.sh" --stage native-acceptance-retention \
      --floor-gib "$(( (build_kib + 1048575) / 1048576 ))" --path "${profile_root}" --consumer-root "${profile_root}"; then
      echo "Native retention skipped: measured disk headroom cannot protect the retained build."
      return 0
    fi
    # Keep every unexpired source-qualified snapshot. Ordinary warm seeds keep
    # their existing count policy. An unreadable retention receipt protects
    # its snapshot; it never authorizes deletion.
    native_census="${profile_root}/.native-census-$$-${RANDOM}"
    if ! find "${profile_root}" -mindepth 3 -maxdepth 3 -type f -name '.burin-build-tree-seed' -print0 > "${native_census}"; then
      echo "Native retention skipped: snapshot census failed; no snapshots were removed."
      return 0
    fi
    local census_count=0 expired_count=0
    while IFS= read -r -d '' marker; do
      census_count=$((census_count + 1))
      candidate="$(dirname "${marker}")"
      if node "${repo_root}/scripts/native-build-artifact.ts" expired --receipt "${candidate}/.burin-native-acceptance.json" >/dev/null 2>&1; then
        remove_obsolete_snapshot "${candidate}"
        expired_count=$((expired_count + 1))
      fi
    done < "${native_census}"
    echo "Native retention census: ${census_count} snapshots, ${expired_count} expired removal attempts, $((census_count - expired_count)) retained without removal."
    local retained_kib
    retained_kib="$(du -sk "${profile_root}" | awk '{print $1}')"
    if [[ ! "${retained_kib}" =~ ^[0-9]+$ ]] || (( retained_kib + build_kib > max_kib )); then
      echo "Native retention skipped: protected snapshots plus current build exceed the ${max_kib} KiB ceiling."
      return 0
    fi
  fi
  stage="${snapshots}/.burin-build-seed-stage-$$-${RANDOM}"
  if ! copy_tree_cow "${build_dir}" "${stage}"; then
    cleanup_stage "${stage}" "${snapshots}"
    stage=""
    echo "Build seed publish skipped: copy-on-write clones are unavailable."
    return 0
  fi
  if [[ "${kind}:${profile}" == "swift:native-acceptance" ]]; then
    node "${repo_root}/scripts/native-build-artifact.ts" verify --repository "${repo_root}" \
      --build "${stage}" --toolchain-key "${key}" --receipt "${stage}/.burin-native-acceptance.json" || return 1
  fi
  printf '%s\n' "${kind}:${profile}:${key}" > "${stage}/.burin-build-tree-seed"
  snapshot="${snapshots}/$(date -u +%Y%m%dT%H%M%SZ)-$$-${RANDOM}"
  mv "${stage}" "${snapshot}"
  stage=""
  if [[ "${kind}:${profile}" == "swift:native-acceptance" ]]; then
    if [[ -n "${GITHUB_OUTPUT:-}" ]]; then printf 'snapshot=%s\nreceipt=%s\n' "${snapshot}" "${snapshot}/.burin-native-acceptance.json" >> "${GITHUB_OUTPUT}"; fi
    echo "Published source-qualified native acceptance snapshot -> ${snapshot}"
    return 0
  fi
  keep="${BURIN_BUILD_TREE_SEED_KEEP:-1}"
  [[ "${keep}" =~ ^[1-9][0-9]*$ ]] || keep=1
  old=1
  while IFS=$'\t' read -r _ candidate; do
    [[ "${candidate}" == "${snapshot}" ]] && continue
    if (( old < keep )); then
      old=$((old + 1))
    else
      remove_obsolete_snapshot "${candidate}"
    fi
  done < <(
    find "${profile_root}" -mindepth 3 -maxdepth 3 -type f -name '.burin-build-tree-seed' -print 2>/dev/null |
      while IFS= read -r marker; do
        candidate="$(dirname "${marker}")"
        printf '%s\t%s\n' "$(basename "${candidate}")" "${candidate}"
      done |
      sort -r
  )
  echo "Published ${kind} ${profile} build seed -> ${snapshot}"
)

marker_mtime() {
  stat -c %Y "$1" 2>/dev/null || stat -f %m "$1" 2>/dev/null
}

# Remove the one least recently used snapshot that no build published or
# restored within idle_hours, under its profile lock, so a disk-pressure
# caller can stop as soon as it has room. Prints "<KiB> <snapshot>".
# Exit 0 removed one, 3 none is idle, 1 the census or removal failed.
prune_idle() {
  local storage_root="$1" idle_hours="$2" seeds marker mtime cutoff candidate profile_root kib
  [[ "${idle_hours}" =~ ^[0-9]+$ ]] || usage
  seeds="${storage_root%/}/build-tree-seeds"
  [[ -d "${seeds}" ]] || return 3
  cutoff=$(( $(date +%s) - idle_hours * 3600 ))
  local census
  census="$(find "${seeds}" -mindepth 5 -maxdepth 5 -type f -name '.burin-build-tree-seed' -print)" || return 1
  local ranked=""
  while IFS= read -r marker; do
    [[ -n "${marker}" ]] || continue
    mtime="$(marker_mtime "${marker}")" || return 1
    [[ "${mtime}" =~ ^[0-9]+$ ]] || return 1
    if (( mtime < cutoff )); then ranked+="${mtime}"$'\t'"${marker}"$'\n'; fi
  done <<< "${census}"
  [[ -n "${ranked}" ]] || return 3
  while IFS=$'\t' read -r _ marker; do
    [[ -n "${marker}" ]] || continue
    candidate="$(dirname "${marker}")"
    profile_root="$(dirname "$(dirname "${candidate}")")"
    acquire_lock "${profile_root}/.lock" || continue
    # A restore may have used the snapshot between the census and the lock.
    mtime="$(marker_mtime "${marker}")" || mtime=""
    if [[ ! "${mtime}" =~ ^[0-9]+$ ]] || (( mtime >= cutoff )); then
      rm -rf -- "${profile_root}/.lock"
      continue
    fi
    kib="$(du -sk "${candidate}" | awk '{print $1}')"
    rm -rf -- "${candidate}"
    rmdir "$(dirname "${candidate}")" 2>/dev/null || true
    rm -rf -- "${profile_root}/.lock"
    [[ ! -e "${candidate}" ]] || return 1
    printf '%s %s\n' "${kib:-unmeasured}" "${candidate}"
    return 0
  done < <(printf '%s' "${ranked}" | sort -n)
  return 3
}

action="${1:-}"
if [[ "${action}" == prune-idle ]]; then
  [[ "$#" -eq 3 ]] || usage
  status=0
  prune_idle "$2" "$3" || status=$?
  exit "${status}"
fi
kind="${2:-}"
profile="${3:-}"
[[ "${kind}" == "swift" ]] || usage
case "${action}" in
  key)
    [[ "$#" -eq 3 ]] || usage
    seed_key "${kind}" "${profile}"
    ;;
  restore | publish)
    [[ "$#" -eq 5 ]] || usage
    if [[ "${action}" == "restore" ]]; then
      restore_seed "${kind}" "${profile}" "$4" "$5"
    else
      publish_seed "${kind}" "${profile}" "$4" "$5"
    fi
    ;;
  *) usage ;;
esac
