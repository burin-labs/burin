#!/usr/bin/env bash

# Shared helpers for Burin's bundled Harn runtime layout.
#
# A shipped Burin carries Harn inside the `burin` executable, which dispatches
# on argv[0]. `harn` names that executable, and harn-dap and harn-lsp are
# relative symlinks to `harn`, so argv[0] still selects the DAP/LSP entrypoint.
# Beside `burin`, `harn` is a hard link: Harn re-executes itself through
# current_exe, which Linux resolves through a symlink to `burin`. In the app,
# where the executable lives in Contents/Helpers, `harn` is a symlink, which
# macOS keeps as current_exe. The developer checkout's Resources/bin instead
# holds the fetched release harn binary that compiles the bundled pipelines.
# Release builds may also carry an opt-in harn-guard-neural companion; it is a
# separate executable because the ONNX runtime is intentionally not part of the
# lean default Harn binary.

# The current exact-revision Harn source build is 297,259,008 bytes after
# release-symbol stripping. Keep a measured 320 MiB ceiling (about 13% growth
# room) so the canonical runtime fits while a duplicated binary or major
# static-link regression still fails before packaging.
harn_bundle_max_bytes_default=335544320
harn_bundle_max_bytes_with_guard_neural_default=524288000
# The shipped `burin` executable, which carries Harn: 256 MiB on Linux x64 and
# 218 MiB on macOS arm64 at Harn v0.10.177, so 320 MiB leaves about 25% room.
harn_bundle_host_max_bytes_default=335544320
# Windows links with thin LTO and 16 codegen units (release.yml), so burin.exe
# measured 359 MiB at v0.2.10; 420 MiB leaves about 17% room.
harn_bundle_windows_host_max_bytes_default=440401920
harn_bundle_guard_neural_name="harn-guard-neural"
harn_bundle_multicall_alias_bases=(harn-dap harn-lsp)
harn_bundle_install_lock_timeout_seconds="${BURIN_HARN_BUNDLE_INSTALL_LOCK_TIMEOUT_SECONDS:-120}"
harn_bundle_install_lock_poll_seconds="${BURIN_HARN_BUNDLE_INSTALL_LOCK_POLL_SECONDS:-1}"

# shellcheck source=scripts/lib/harn-bytecode-artifact-contract.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/harn-bytecode-artifact-contract.sh"

harn_bundle_error() {
  echo "Error: $*" >&2
}

# Prefer APFS clone / Linux reflink so a verified cached binary is not
# physically duplicated into each worktree. Fall back to a full copy.
harn_bundle_clone_or_copy() {
  local source_path="$1"
  local dest_path="$2"
  case "$(uname -s)" in
    Darwin)
      cp -c "${source_path}" "${dest_path}" 2>/dev/null && return 0
      ;;
    Linux)
      cp --reflink=auto "${source_path}" "${dest_path}" 2>/dev/null && return 0
      ;;
  esac
  cp "${source_path}" "${dest_path}"
}

harn_bundle_with_install_lock() {
  local dest_bin_dir="$1"
  shift
  local lock_dir="${dest_bin_dir}/.harn-install.lock"
  local waited_seconds=0
  local status=0

  case "${harn_bundle_install_lock_timeout_seconds}" in
    ""|*[!0-9]*)
      harn_bundle_error "BURIN_HARN_BUNDLE_INSTALL_LOCK_TIMEOUT_SECONDS must be a non-negative integer"
      return 1
      ;;
  esac
  case "${harn_bundle_install_lock_poll_seconds}" in
    ""|*[!0-9]*|0)
      harn_bundle_error "BURIN_HARN_BUNDLE_INSTALL_LOCK_POLL_SECONDS must be a positive integer"
      return 1
      ;;
  esac

  mkdir -p "${dest_bin_dir}"
  while ! mkdir "${lock_dir}" 2>/dev/null; do
    if [ "${waited_seconds}" -ge "${harn_bundle_install_lock_timeout_seconds}" ]; then
      harn_bundle_error "timed out waiting for Harn install lock at ${lock_dir}"
      return 1
    fi
    sleep "${harn_bundle_install_lock_poll_seconds}"
    waited_seconds=$((waited_seconds + harn_bundle_install_lock_poll_seconds))
  done

  "$@" || status=$?
  rmdir "${lock_dir}" 2>/dev/null || true
  return "${status}"
}

harn_bundle_install_multicall_from_file_unlocked() {
  local source_harn="$1"
  local dest_bin_dir="$2"
  local exe_suffix="${3:-}"
  local harn_name="harn${exe_suffix}"
  local dest_harn="${dest_bin_dir}/${harn_name}"
  local install_identity="${BASHPID:-$$}"
  local temp_harn="${dest_bin_dir}/.${harn_name}.tmp.${install_identity}"
  local alias_base
  local alias_name

  if [ ! -f "${source_harn}" ] || [ ! -x "${source_harn}" ]; then
    harn_bundle_error "expected executable harn binary at ${source_harn}"
    return 1
  fi

  mkdir -p "${dest_bin_dir}"
  rm -f "${temp_harn}" \
    "${dest_bin_dir}/${harn_bundle_guard_neural_name}${exe_suffix}"
  if ! harn_bundle_clone_or_copy "${source_harn}" "${temp_harn}"; then
    rm -f "${temp_harn}"
    return 1
  fi
  chmod +x "${temp_harn}" || return 1
  mv -f "${temp_harn}" "${dest_harn}" || return 1

  for alias_base in "${harn_bundle_multicall_alias_bases[@]}"; do
    alias_name="${alias_base}${exe_suffix}"
    harn_bundle_replace_symlink "${dest_bin_dir}" "${alias_name}" "${harn_name}" || return 1
  done
}

harn_bundle_replace_symlink() {
  local dest_bin_dir="$1"
  local alias_name="$2"
  local target_name="$3"
  local alias_path="${dest_bin_dir}/${alias_name}"
  # `$$` is the parent shell's PID and is identical in Bash background
  # subshells. BASHPID identifies the actual worker, keeping atomic staging
  # paths disjoint even when several installers wake on the same poll tick.
  local temp_alias="${dest_bin_dir}/.${alias_name}.tmp.${BASHPID:-$$}"

  rm -f "${temp_alias}"
  ln -s "${target_name}" "${temp_alias}"
  mv -f "${temp_alias}" "${alias_path}"
}

harn_bundle_install_multicall_from_file() {
  local source_harn="$1"
  local dest_bin_dir="$2"
  local exe_suffix="${3:-}"

  harn_bundle_with_install_lock \
    "${dest_bin_dir}" \
    harn_bundle_install_multicall_from_file_unlocked \
    "${source_harn}" \
    "${dest_bin_dir}" \
    "${exe_suffix}"
}

# Name the Burin executable `harn` in `bin_dir`, with harn-dap and harn-lsp
# symlinks to that name. `mode` is `hard` for an executable in the same
# directory and `symbolic` for one elsewhere (macOS only, see the header).
# `host` is relative to `bin_dir`.
harn_bundle_link_multicall_host() {
  local bin_dir="$1"
  local host="$2"
  local exe_suffix="$3"
  local mode="$4"
  local harn_name="harn${exe_suffix}"
  local temp_harn="${bin_dir}/.${harn_name}.tmp.${BASHPID:-$$}"
  local alias_base

  if [ ! -f "${bin_dir}/${host}" ] || [ ! -x "${bin_dir}/${host}" ]; then
    harn_bundle_error "expected executable Burin binary at ${bin_dir}/${host}"
    return 1
  fi
  # A Windows ZIP would store a link as a second full copy, so it carries
  # `harn.cmd`, which runs `burin.exe` as Harn, and no alias names.
  if [ "${exe_suffix}" = ".exe" ]; then
    harn_bundle_windows_shim "${host}" > "${bin_dir}/harn.cmd" || return 1
    return 0
  fi
  rm -f "${temp_harn}"
  case "${mode}" in
    # No copy fallback: the staged `harn` must be the same file as `burin`.
    hard) ln -f "${bin_dir}/${host}" "${temp_harn}" || return 1 ;;
    symbolic) ln -s "${host}" "${temp_harn}" || return 1 ;;
    *) harn_bundle_error "unknown multicall link mode: ${mode}"; return 1 ;;
  esac
  mv -f "${temp_harn}" "${bin_dir}/${harn_name}" || return 1
  for alias_base in "${harn_bundle_multicall_alias_bases[@]}"; do
    harn_bundle_replace_symlink "${bin_dir}" "${alias_base}${exe_suffix}" "${harn_name}" || return 1
  done
}

# `harn.cmd` for a Windows bundle: names `host` in BURIN_LINKED_HARN, which
# makes it run as Harn (crates/burin-tui/util/src/harn_driver/binary.rs).
harn_bundle_windows_shim() {
  local host="$1"
  printf '@echo off\r\nsetlocal\r\nset "BURIN_LINKED_HARN=%%~dp0%s"\r\n"%%~dp0%s" %%*\r\nexit /b %%ERRORLEVEL%%\r\n' \
    "${host}" "${host}"
}

# Every Harn name in `bin_dir` reaches the Burin executable at `host`, and that
# executable stays under the size ceiling.
harn_bundle_assert_multicall_host() {
  local bin_dir="$1"
  local host="$2"
  local exe_suffix="${3:-}"
  local default_max="${harn_bundle_host_max_bytes_default}"
  [ "${exe_suffix}" = ".exe" ] && default_max="${harn_bundle_windows_host_max_bytes_default}"
  local max_bytes="${4:-${default_max}}"
  local harn_name="harn${exe_suffix}"
  local size_bytes
  local alias_base

  if [ ! -f "${host}" ] || [ -L "${host}" ] || [ ! -x "${host}" ]; then
    harn_bundle_error "expected the Burin executable at ${host}"
    return 1
  fi
  if [ "${exe_suffix}" = ".exe" ]; then
    for alias_base in harn "${harn_bundle_multicall_alias_bases[@]}"; do
      if [ -e "${bin_dir}/${alias_base}.exe" ] || [ -L "${bin_dir}/${alias_base}.exe" ]; then
        harn_bundle_error "unexpected ${alias_base}.exe: a Windows bundle carries harn.cmd alone"
        return 1
      fi
    done
    if [ "$(cat "${bin_dir}/harn.cmd" 2>/dev/null)" != "$(harn_bundle_windows_shim "${host##*/}")" ]; then
      harn_bundle_error "${bin_dir}/harn.cmd does not run ${host} as Harn"
      return 1
    fi
  elif [ ! "${bin_dir}/${harn_name}" -ef "${host}" ]; then
    harn_bundle_error "${bin_dir}/${harn_name} is not a link to ${host}"
    return 1
  fi
  for alias_base in "${harn_bundle_multicall_alias_bases[@]}"; do
    [ "${exe_suffix}" = ".exe" ] && continue
    harn_bundle_assert_symlink_target "${bin_dir}/${alias_base}${exe_suffix}" "${harn_name}" || return 1
  done
  if [ -n "${max_bytes}" ] && [ "${max_bytes}" -gt 0 ]; then
    size_bytes="$(wc -c < "${host}" | tr -d '[:space:]')"
    if [ "${size_bytes}" -gt "${max_bytes}" ]; then
      harn_bundle_error "${host} is ${size_bytes} bytes, above limit ${max_bytes}"
      return 1
    fi
  fi
}

# Stage the app's Resources/bin: `harn` and its aliases link to the Burin
# executable at `host` (relative to `dest_bin_dir`), and the optional
# guard-neural companion is copied from the built resource bundle.
harn_bundle_stage_multicall_bin() {
  local source_bin_dir="$1"
  local dest_bin_dir="$2"
  local host="$3"
  local max_bytes="${4:-}"
  local guard_neural="${source_bin_dir}/${harn_bundle_guard_neural_name}"

  rm -rf "${dest_bin_dir}"
  mkdir -p "${dest_bin_dir}"
  harn_bundle_link_multicall_host "${dest_bin_dir}" "${host}" "" symbolic || return 1
  if [ -f "${guard_neural}" ]; then
    if [ ! -x "${guard_neural}" ]; then
      harn_bundle_error "expected executable guard-neural harn binary at ${guard_neural}"
      return 1
    fi
    harn_bundle_clone_or_copy "${guard_neural}" "${dest_bin_dir}/${harn_bundle_guard_neural_name}"
    chmod +x "${dest_bin_dir}/${harn_bundle_guard_neural_name}"
  fi
  harn_bundle_assert_app_multicall_bin "${dest_bin_dir}" "${max_bytes}"
}

# The app's Resources/bin holds only links to the Burin executable and the
# optional guard-neural companion.
harn_bundle_assert_app_multicall_bin() {
  local bin_dir="$1"
  local max_bytes="${2:-}"
  local link
  local unexpected
  local alias_base
  local size_bytes
  local expected=(! -name harn ! -name "${harn_bundle_guard_neural_name}")

  for alias_base in "${harn_bundle_multicall_alias_bases[@]}"; do
    expected+=(! -name "${alias_base}")
  done
  if [ ! -L "${bin_dir}/harn" ]; then
    harn_bundle_error "expected ${bin_dir}/harn to link to the Burin executable"
    return 1
  fi
  link="$(readlink "${bin_dir}/harn")"
  case "${link}" in
    /*) harn_bundle_error "${bin_dir}/harn must link inside the app, not to ${link}"; return 1 ;;
  esac
  harn_bundle_assert_multicall_host "${bin_dir}" "${bin_dir}/${link}" "" "${max_bytes}" || return 1
  unexpected="$(find "${bin_dir}" -maxdepth 1 -mindepth 1 ! -name '.*' "${expected[@]}" -print)"
  if [ -n "${unexpected}" ]; then
    harn_bundle_error "unexpected entries in ${bin_dir}: ${unexpected}"
    return 1
  fi
  if [ -e "${bin_dir}/${harn_bundle_guard_neural_name}" ] && {
    [ -L "${bin_dir}/${harn_bundle_guard_neural_name}" ] || [ ! -x "${bin_dir}/${harn_bundle_guard_neural_name}" ]
  }; then
    harn_bundle_error "expected optional ${harn_bundle_guard_neural_name} to be a regular executable"
    return 1
  fi
  # The companion is now the only regular file here, so the bin ceiling that
  # used to cover it beside the separate harn binary applies to it alone.
  if [ -e "${bin_dir}/${harn_bundle_guard_neural_name}" ]; then
    size_bytes="$(wc -c < "${bin_dir}/${harn_bundle_guard_neural_name}" | tr -d '[:space:]')"
    if [ "${size_bytes}" -gt "${harn_bundle_max_bytes_with_guard_neural_default}" ]; then
      harn_bundle_error "${bin_dir}/${harn_bundle_guard_neural_name} is ${size_bytes} bytes, above limit ${harn_bundle_max_bytes_with_guard_neural_default}"
      return 1
    fi
  fi
}

harn_bundle_assert_symlink_target() {
  local link_path="$1"
  local expected_target="$2"
  local actual_target

  if [ ! -L "${link_path}" ]; then
    harn_bundle_error "expected symlink at ${link_path}"
    return 1
  fi
  actual_target="$(readlink "${link_path}")"
  if [ "${actual_target}" != "${expected_target}" ]; then
    harn_bundle_error "expected ${link_path} -> ${expected_target}, got ${actual_target}"
    return 1
  fi
  if [ ! -x "${link_path}" ]; then
    harn_bundle_error "expected executable symlink target at ${link_path}"
    return 1
  fi
}

harn_bundle_assert_multicall_bin_layout() {
  local bin_dir="$1"
  local exe_suffix="${2:-}"
  local max_bytes="${3:-${harn_bundle_max_bytes_default}}"
  local harn_name="harn${exe_suffix}"
  local harn_path="${bin_dir}/${harn_name}"
  local guard_neural_name="${harn_bundle_guard_neural_name}${exe_suffix}"
  local guard_neural_path="${bin_dir}/${guard_neural_name}"
  local regular_count
  local expected_regular_count=1
  local symlink_count
  local expected_symlink_count="${#harn_bundle_multicall_alias_bases[@]}"
  local other_count
  local unexpected_regular_count
  local size_kib
  local size_bytes

  if [ ! -d "${bin_dir}" ]; then
    harn_bundle_error "expected bin directory at ${bin_dir}"
    return 1
  fi
  if [ ! -f "${harn_path}" ] || [ -L "${harn_path}" ] || [ ! -x "${harn_path}" ]; then
    harn_bundle_error "expected exactly one regular executable harn binary at ${harn_path}"
    return 1
  fi

  local alias_base
  for alias_base in "${harn_bundle_multicall_alias_bases[@]}"; do
    harn_bundle_assert_symlink_target "${bin_dir}/${alias_base}${exe_suffix}" "${harn_name}" || return 1
  done

  if [ -e "${guard_neural_path}" ]; then
    expected_regular_count=2
    if [ ! -f "${guard_neural_path}" ] || [ -L "${guard_neural_path}" ] || [ ! -x "${guard_neural_path}" ]; then
      harn_bundle_error "expected optional ${guard_neural_name} to be a regular executable"
      return 1
    fi
  fi

  regular_count="$(
    find "${bin_dir}" -maxdepth 1 -type f ! -name '.*' -print | wc -l | tr -d '[:space:]'
  )"
  symlink_count="$(
    find "${bin_dir}" -maxdepth 1 -type l ! -name '.*' -print | wc -l | tr -d '[:space:]'
  )"
  other_count="$(
    find "${bin_dir}" -maxdepth 1 -mindepth 1 ! -name '.*' ! -type f ! -type l -print | wc -l | tr -d '[:space:]'
  )"
  unexpected_regular_count="$(
    find "${bin_dir}" -maxdepth 1 -type f ! -name '.*' ! -name "${harn_name}" ! -name "${guard_neural_name}" -print | wc -l | tr -d '[:space:]'
  )"
  if [ "${regular_count}" -ne "${expected_regular_count}" ] || [ "${symlink_count}" -ne "${expected_symlink_count}" ] || [ "${other_count}" -ne 0 ] || [ "${unexpected_regular_count}" -ne 0 ]; then
    harn_bundle_error "expected ${bin_dir} to contain ${expected_regular_count} allowed regular file(s) and ${expected_symlink_count} symlinks; got ${regular_count} regular, ${symlink_count} symlinks, ${other_count} other, ${unexpected_regular_count} unexpected regular"
    return 1
  fi

  if [ -z "${max_bytes}" ] && [ -e "${guard_neural_path}" ]; then
    max_bytes="${harn_bundle_max_bytes_with_guard_neural_default}"
  elif [ -z "${max_bytes}" ]; then
    max_bytes="${harn_bundle_max_bytes_default}"
  fi

  if [ -n "${max_bytes}" ] && [ "${max_bytes}" -gt 0 ]; then
    size_kib="$(du -sk "${bin_dir}" | awk '{print $1}')"
    size_bytes=$((size_kib * 1024))
    if [ "${size_bytes}" -gt "${max_bytes}" ]; then
      harn_bundle_error "${bin_dir} is ${size_bytes} bytes, above limit ${max_bytes}"
      return 1
    fi
  fi
}

# The `bin/` directory inside a BUILT SwiftPM resource bundle.
#
# SwiftPM emits two shapes and which one you get is a property of the
# toolchain, not of the package. Flat puts resources at the bundle root;
# macOS bundle layout puts them under `Contents/Resources`. Xcode 27's SwiftPM
# switched to the latter, which is why a build that compiled every target then
# failed looking for a directory that had simply moved one level in (#9152).
#
# Probe rather than detect: `Contents/Resources` can exist for reasons that
# have nothing to do with where `bin` ended up, so ask for the thing wanted.
# Flat is checked first because a bundle cannot carry both.
#
# Prints the resolved directory on stdout. On failure prints, to stderr, both
# paths it looked at and which case this is, because the text it replaced told
# the reader to re-run a fetch that had already succeeded — advice that sends
# them in a circle when the real cause is a layout the build does not know.
harn_bundle_resolve_multicall_bin() {
  local bundle="$1"
  local source_bin="${2:-}"
  local flat="${bundle}/bin"
  local nested="${bundle}/Contents/Resources/bin"

  if [ -d "${flat}" ]; then
    printf '%s\n' "${flat}"
    return 0
  fi
  if [ -d "${nested}" ]; then
    printf '%s\n' "${nested}"
    return 0
  fi

  {
    echo "Error: the built resource bundle carries no bin directory."
    echo "       Looked for:"
    echo "         ${flat}"
    echo "         ${nested}"
    if [ -n "${source_bin}" ] && [ -d "${source_bin}" ]; then
      echo "       ${source_bin} exists, so the Harn fetch already ran."
      echo "       This is a bundle layout the build does not recognise, not a"
      echo "       missing fetch. Re-running scripts/fetch-harn.sh will not help."
    else
      echo "       ${source_bin:-Sources/BurinCore/Resources/bin} is absent, so the"
      echo "       Harn fetch has not run. Run scripts/fetch-harn.sh and rebuild."
    fi
  } >&2
  return 1
}

harn_bundle_inventory() {
  local root="$1" kind="$2" destination="$3"
  case "${kind}" in
    roots)
      [ -d "${root}" ] || { : > "${destination}"; return; }
      find -H "${root}" -type d -name pipelines -prune -print0 > "${destination}"
      ;;
    payload)
      find -P "${root}" \( -type f -o -type l \) -print0 > "${destination}"
      ;;
    sources)
      find -P "${root}" -name '*.harn' -type f -print0 > "${destination}"
      ;;
    *) return 2 ;;
  esac
}

# Status codes keep policy decisions inside the shell: 0 ship, 1 dev,
# 2 artifact, 3 unknown. The text interface below projects this one decision.
_harn_bundle_pipeline_path_kind() {
  local relative="$1"
  case "${relative}" in
    tests|tests/*) return 1 ;;
    lib/tool-contracts/catalog.harn|lib/tool-contracts/profile.harn|lib/tool-contracts/agent-tools.generated.json|lib/tool-contracts/agent-tools.generated.json.sha256|lib/tool-contracts/harn.toml|lib/tool-contracts/LICENSE)
      return 1 ;;
    lib/skills/*/SKILL.md) return 0 ;;
    *.md|.precompile-stamp) return 1 ;;
    *.harn|*.prompt|*.json|*.jsonl) return 0 ;;
  esac
  harn_bytecode_is_artifact "${relative}" && return 2
  return 3
}

harn_bundle_pipeline_path_class() {
  local kind=0
  _harn_bundle_pipeline_path_kind "$1" || kind=$?
  case "${kind}" in
    0) printf 'ship\n' ;;
    1) printf 'dev\n' ;;
    2) printf 'artifact:%s\n' "${1##*.}" ;;
    3) printf 'unknown\n' ;;
    *) return 1 ;;
  esac
}

# Library modules need their module/interface artifacts; only executable
# pipelines ship entry bytecode. Membership never reads a subprocess stream.
harn_bundle_ships_artifact() {
  local relative="$1"
  _harn_bundle_pipeline_path_kind "${relative%.*}.harn" || return 1
  case "${relative}" in
    lib/*.harnbc) return 1 ;;
  esac
  harn_bytecode_is_artifact "${relative}"
}

# Remove dev-only files and every artifact the bundle does not ship.
# Unknown files stay so the census below names them.
harn_bundle_prune_pipelines() (
  local root="$1" pipelines_dir path relative class inventory
  inventory="$(mktemp -d "${TMPDIR:-/tmp}/burin-harn-inventory.XXXXXX")" || return 1
  trap 'rm -rf "${inventory}"' EXIT
  if ! harn_bundle_inventory "${root}" roots "${inventory}/roots"; then
    harn_bundle_error "cannot enumerate pipeline roots under ${root}"
    return 1
  fi
  while IFS= read -r -d '' pipelines_dir; do
    rm -rf "${pipelines_dir}/tests" || return 1
    if ! harn_bundle_inventory "${pipelines_dir}" payload "${inventory}/payload"; then
      harn_bundle_error "cannot enumerate pipeline payload under ${pipelines_dir}"
      return 1
    fi
    while IFS= read -r -d '' path; do
      # Links are never payload; unlink them without following.
      if [ -L "${path}" ]; then rm -f "${path}" || return 1; continue; fi
      relative="${path#"${pipelines_dir}"/}"
      class="$(harn_bundle_pipeline_path_class "${relative}")" || return 1
      case "${class}" in
        dev) rm -f "${path}" || return 1 ;;
        artifact:*)
          if ! harn_bundle_ships_artifact "${relative}" || [ ! -f "${path%.*}.harn" ]; then
            rm -f "${path}" || return 1
          fi
          ;;
      esac
    done < "${inventory}/payload"
  done < "${inventory}/roots"
)

# Compile a fixed probe module with `harn_bin` and print the directory holding
# its artifacts. The binary runs as `harn` through a link, so a `burin`
# executable answers as the Harn it carries.
harn_bundle_identity_probe() {
  local harn_bin="$1" probe output status=0
  # The link lives in a temporary directory, so a relative target would
  # resolve there instead of from the caller's directory.
  case "${harn_bin}" in
    /* | [A-Za-z]:[\\/]*) ;;
    *) harn_bin="${PWD}/${harn_bin}" ;;
  esac
  probe="$(mktemp -d "${TMPDIR:-/tmp}/burin-harn-identity.XXXXXX")" || return 1
  ln -s "${harn_bin}" "${probe}/harn"
  printf 'pub fn probe() -> int {\n  return 1\n}\n' > "${probe}/probe.harn"
  # Name every root Harn writes, so its run record and event log land in the probe,
  # not in a caller's checkout or a shared /tmp/.harn-runs another user may own.
  output="$(cd "${probe}" && env -i HOME="${probe}" PATH=/usr/bin:/bin \
    HARN_CACHE_DIR="${probe}/cache" HARN_STATE_DIR="${probe}/state" HARN_RUN_DIR="${probe}/runs" \
    ./harn precompile --quiet probe.harn 2>&1)" || status=$?
  if [ "${status}" -ne 0 ] || [ ! -s "${probe}/probe.harnmod" ] || [ ! -s "${probe}/probe.harnifc" ] \
    || [ ! -s "${probe}/probe.harnbc" ]; then
    harn_bundle_error "cannot compile the identity probe with ${harn_bin} (exit ${status}): ${output:-<no output>}"
    rm -rf "${probe}"
    return 1
  fi
  printf '%s\n' "${probe}"
}

# Fail packaging unless every bundled pipelines tree holds exactly the shipped
# payload: runtime files, and for each source its shipped artifacts, each
# compiled from that source by the compiler identity `harn_bin` reads. Pass
# the binary that ships in the bundle, or a runnable build of the same release
# when the packaging host cannot execute it.
harn_bundle_assert_shipped_pipelines() (
  local root="$1" harn_bin="$2"
  local pipelines_dir path relative class source extension probe inventory tree_sources
  local checked=0 problems=0 root_count=0 source_count=0 artifact_count=0
  local -a trees=()
  if [ -z "${harn_bin}" ]; then
    harn_bundle_error "harn_bundle_assert_shipped_pipelines needs the shipped Harn binary"
    return 1
  fi
  inventory="$(mktemp -d "${TMPDIR:-/tmp}/burin-harn-inventory.XXXXXX")" || return 1
  trap 'rm -rf "${inventory}"' EXIT
  if ! harn_bundle_inventory "${root}" roots "${inventory}/roots"; then
    harn_bundle_error "cannot enumerate pipeline roots under ${root}"
    return 1
  fi
  while IFS= read -r -d '' pipelines_dir; do
    root_count=$((root_count + 1))
    if ! harn_bundle_inventory "${pipelines_dir}" payload "${inventory}/payload"; then
      harn_bundle_error "cannot enumerate pipeline payload under ${pipelines_dir}"
      return 1
    fi
    while IFS= read -r -d '' path; do
      relative="${path#"${pipelines_dir}"/}"
      if [ -L "${path}" ]; then
        harn_bundle_error "symlink in shipped pipelines: ${relative}"
        problems=$((problems + 1))
        continue
      fi
      class="$(harn_bundle_pipeline_path_class "${relative}")" || return 1
      case "${class}" in
        ship) ;;
        artifact:*)
          artifact_count=$((artifact_count + 1))
          if ! harn_bundle_ships_artifact "${relative}"; then
            harn_bundle_error "bundles do not ship this .${class#artifact:} artifact: ${relative}"
            problems=$((problems + 1))
          elif [ ! -f "${path%.*}.harn" ]; then
            harn_bundle_error "shipped artifact has no source: ${relative}"
            problems=$((problems + 1))
          fi
          ;;
        *)
          harn_bundle_error "${class} file in shipped pipelines: ${relative}"
          problems=$((problems + 1))
          ;;
      esac
    done < "${inventory}/payload"
    if ! harn_bundle_inventory "${pipelines_dir}" sources "${inventory}/sources"; then
      harn_bundle_error "cannot enumerate pipeline sources under ${pipelines_dir}"
      return 1
    fi
    tree_sources=0
    while IFS= read -r -d '' source; do
      relative="${source#"${pipelines_dir}"/}"
      tree_sources=$((tree_sources + 1))
      source_count=$((source_count + 1))
      [ "${relative}" != mode/auto.harn ] || checked=$((checked + 1))
      # Harn looks for `a.b.harn`'s artifacts at `a.harnmod`, so a dotted
      # stem would compile on every cold turn despite shipping them.
      case "${relative##*/}" in
        *.*.harn)
          harn_bundle_error "Harn never reads shipped artifacts for a dotted source name: ${relative}"
          problems=$((problems + 1))
          ;;
      esac
      for extension in "${BURIN_HARN_BYTECODE_EXTENSIONS[@]}"; do
        harn_bundle_ships_artifact "${relative%.harn}.${extension}" || continue
        if [ ! -s "${source%.harn}.${extension}" ]; then
          harn_bundle_error "no shipped .${extension} for ${relative}"
          problems=$((problems + 1))
        fi
      done
    done < "${inventory}/sources"
    if [ "${tree_sources}" -gt 0 ]; then
      trees+=("${pipelines_dir}")
    fi
  done < "${inventory}/roots"
  printf 'Pipeline inventory: roots=%s sources=%s artifacts=%s entrypoints=%s problems=%s\n' \
    "${root_count}" "${source_count}" "${artifact_count}" "${checked}" "${problems}"
  if [ "${checked}" -eq 0 ]; then
    harn_bundle_error "no bundled pipelines (mode/auto.harn) found under ${root}"
    return 1
  fi
  [ "${problems}" -eq 0 ] || return 1
  probe="$(harn_bundle_identity_probe "${harn_bin}")" || return 1
  for pipelines_dir in "${trees[@]}"; do
    harn_bundle_assert_artifact_identity "${pipelines_dir}" "${probe}" "${harn_bin}" \
      "${BURIN_HARN_BYTECODE_EXTENSIONS[@]}" || problems=$((problems + 1))
  done
  rm -rf "${probe}"
  [ "${problems}" -eq 0 ]
)

# Each artifact's header must carry the probe's compiler identity (format,
# Harn version, codegen fingerprint, artifact kind, linked builtin contracts)
# and the sha256 of the source beside it.
harn_bundle_assert_artifact_identity() {
  local pipelines_dir="$1" probe="$2" harn_bin="$3"
  shift 3
  python3 -I - "${pipelines_dir}" "${probe}" "${harn_bin}" "$@" <<'PY'
import hashlib
import os
import struct
import sys

root, probe, harn_bin, extensions = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4:]


def identity(path):
    with open(path, "rb") as artifact:
        head = artifact.read(4096)
    if head[:8] != b"HARNBC\0\0":
        return None
    # magic, schema, version, fingerprint, then compiler tag, kind, module
    # authority (not compiler identity), source, context and contract digests.
    offset = 12
    for _ in range(2):
        (length,) = struct.unpack_from("<I", head, offset)
        offset += 4 + length
    source = head[offset + 3 : offset + 35]
    contracts = head[offset + 67 : offset + 99]
    if len(contracts) != 32:
        return None
    return head[: offset + 2] + contracts, source.hex()


expected = {ext: identity(os.path.join(probe, f"probe.{ext}"))[0] for ext in extensions}
foreign = []
stale = []
checked = 0
def fail_walk(error):
    raise error


for directory, _, files in os.walk(root, onerror=fail_walk):
    for name in sorted(files):
        stem, _, ext = name.rpartition(".")
        if ext not in expected:
            continue
        path = os.path.join(directory, name)
        found = identity(path)
        relative = os.path.relpath(path, root)
        checked += 1
        if found is None or found[0] != expected[ext]:
            foreign.append(relative)
            continue
        with open(os.path.join(directory, stem + ".harn"), "rb") as source:
            if hashlib.sha256(source.read()).hexdigest() != found[1]:
                stale.append(relative)
print(f"Artifact identity: observed={checked} pending=0 failed={len(foreign) + len(stale) + (checked == 0)} root={root}")
if checked == 0:
    print(f"Error: no compiled artifacts were measured under {root}", file=sys.stderr)
    sys.exit(1)
for problem, paths in (
    (f"were not compiled by the Harn that {harn_bin} carries", foreign),
    ("do not match the source beside them", stale),
):
    if paths:
        print(
            f"Error: {len(paths)} of {checked} artifacts under {root} {problem}, "
            f"so a cold turn would recompile them; first: {paths[0]}",
            file=sys.stderr,
        )
sys.exit(1 if foreign or stale else 0)
PY
}

# Probes one multicall alias and reports WHY it failed.
#
# The naive form of this check was `output="$(alias --version 2>&1)"` followed
# by a `case`. Under `set -e` a nonzero exit from the command substitution kills
# the caller AT THE ASSIGNMENT, so the `case` never ran and the captured
# stderr — the only text saying what actually went wrong — was discarded with
# the variable. A real runtime refusal (bc#5679: `HARN-ENV-001: unknown Harn
# environment variable ...`, exit 2) therefore surfaced to the repin as a bare
# `command failed (exit 2): .../scripts/fetch-harn.sh`, which is how that break
# stayed unexplained. Capture the status explicitly and always print what the
# binary said.
harn_bundle_smoke_alias_dispatch() {
  local bin_dir="$1"
  local exe_suffix="$2"
  local alias_name="$3"
  local output
  local status=0

  # `|| status=$?` makes the assignment part of a compound list, which is what
  # keeps `set -e` from killing the caller before the status is inspected. Do
  # not "simplify" this back to a bare assignment.
  output="$("${bin_dir}/${alias_name}${exe_suffix}" --version 2>&1)" || status=$?

  if [ "${status}" -ne 0 ]; then
    harn_bundle_error \
      "${alias_name}${exe_suffix} --version exited ${status}: ${output:-<no output>}"
    return 1
  fi

  case "${output}" in
    "${alias_name} "*) ;;
    *)
      harn_bundle_error "${alias_name} symlink did not dispatch as ${alias_name}: ${output}"
      return 1
      ;;
  esac
}

harn_bundle_smoke_multicall_dispatch() {
  local bin_dir="$1"
  local exe_suffix="${2:-}"

  local alias_base
  for alias_base in "${harn_bundle_multicall_alias_bases[@]}"; do
    harn_bundle_smoke_alias_dispatch "${bin_dir}" "${exe_suffix}" "${alias_base}" || return 1
  done
}

# Read-only projection of the alias registry used by every installer, and the
# pipeline staging policy for packagers that are not shell scripts.
if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  case "$#:${1:-}" in
    1:--multicall-aliases) printf '%s\n' "${harn_bundle_multicall_alias_bases[@]}" ;;
    2:--prune-pipelines) harn_bundle_prune_pipelines "$2" ;;
    1:--classify-pipeline-paths)
      while IFS= read -r relative; do
        printf '%s\t%s\n' "$(harn_bundle_pipeline_path_class "${relative}")" "${relative}"
      done
      ;;
    *)
      echo "usage: harn-bundle-layout.sh --multicall-aliases | --prune-pipelines <root> | --classify-pipeline-paths < paths" >&2
      exit 64
      ;;
  esac
fi
