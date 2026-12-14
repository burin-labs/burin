#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# shellcheck source=scripts/harn-bundle-layout.sh
. "${ROOT_DIR}/scripts/harn-bundle-layout.sh"
# shellcheck source=scripts/burin-cli-helper-layout.sh
. "${ROOT_DIR}/scripts/burin-cli-helper-layout.sh"

temp_root="$(mktemp -d "${TMPDIR:-/tmp}/burin-harn-multicall-bundle.XXXXXX")"
cleanup() {
  rm -rf "${temp_root}"
}
trap cleanup EXIT

(
  root="${temp_root}/development helper"
  mkdir -p "${root}/scripts"
  root="$(cd "${root}" && pwd)"
  target_dir="${root}/selected target"
  mkdir -p "${target_dir}/release"
  cat >"${root}/scripts/tui-cargo.sh" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
[ "$#" -eq 1 ] && [ "$1" = target-dir ]
printf '%s/selected target\n' "$(cd "$(dirname "$0")/.." && pwd)"
SH
  chmod +x "${root}/scripts/tui-cargo.sh"
  make() {
    [ "${BURIN_RUST_LOCAL:-}" = 1 ] || return 31
    [ "$#" -eq 4 ] && [ "$1" = -C ] && [ "$2" = "${root}" ] \
      && [ "$3" = build ] \
      && [ "$4" = 'ARGS=--release --locked -p burin-tui-app --bin burin' ] || return 32
    printf 'build\n' >>"${root}/builds"
    printf 'simulated compiler output\n'
    printf '#!/bin/sh\nexit 0\n' >"${target_dir}/release/burin"
    chmod +x "${target_dir}/release/burin"
  }
  for invocation in first second; do
    selected="$(burin_cli_helper_build_development "${root}")"
    [ "${selected}" = "${target_dir}/release/burin" ] || exit 1
  done
  [ "$(wc -l <"${root}/builds" | tr -d ' ')" = 2 ] || exit 1
  # An existing executable must not turn a failed compiler into success.
  make() { return 42; }
  if burin_cli_helper_build_development "${root}"; then
    echo 'Error: development helper accepted stale output after a failed build' >&2
    exit 1
  fi
  if burin_cli_helper_resolve_source "${root}/absent explicit helper" "${target_dir}/release/burin"; then
    echo 'Error: missing explicit helper fell back to a local artifact' >&2
    exit 1
  fi
  cat >"${root}/scripts/tui-cargo.sh" <<'SH'
#!/usr/bin/env bash
exit 19
SH
  if burin_cli_helper_build_development "${root}"; then
    echo 'Error: failed target selection accepted an existing release helper' >&2
    exit 1
  fi
)

# Membership is a source policy decision, independent of an output stream.
(
  harn_bundle_shipped_artifact_extensions() { return 1; }
  (
    harn_bundle_pipeline_path_class() { return 1; }
    if ! harn_bundle_ships_artifact lib/tools/batch-edit-ranges.harnifc; then
      echo "Error: a missing extension stream changed declared library artifact membership" >&2
      exit 1
    fi
    if harn_bundle_ships_artifact lib/tools/batch-edit-ranges.harnbc; then
      echo "Error: library entry bytecode was admitted" >&2
      exit 1
    fi
  )
  root="${temp_root}/policy-stream-failure"
  mkdir -p "${root}/pipelines/mode"
  touch "${root}/pipelines/mode/auto.harn" "${root}/pipelines/mode/auto.harnbc" \
    "${root}/pipelines/mode/auto.harnmod"
  if output="$(harn_bundle_assert_shipped_pipelines "${root}" /nonexistent/harn 2>&1)"; then
    echo "Error: an incomplete artifact family passed the census" >&2
    exit 1
  fi
  case "${output}" in
    *"no shipped .harnifc for mode/auto.harn"*) ;;
    *) echo "Error: artifact-family census failed for the wrong reason: ${output}" >&2; exit 1 ;;
  esac
)

# A failed filesystem census cannot borrow a successful later identity check.
(
  root="${temp_root}/failed-inventory"
  mkdir -p "${root}/pipelines/mode" "${root}/probe"
  touch "${root}/pipelines/mode/auto.harn"
  for extension in harnbc harnmod harnifc; do
    printf 'artifact\n' > "${root}/pipelines/mode/auto.${extension}"
  done
  find() {
    command find "$@" || return
    case "${failed_read}:${3:-}:${4:-}" in
      roots:-type:d|payload:\(:-type|sources:-name:*.harn) return 1 ;;
    esac
    return 0
  }
  harn_bundle_identity_probe() { printf '%s\n' "${root}/probe"; }
  harn_bundle_assert_artifact_identity() { : > "${root}/identity-reached"; }
  for failed_read in roots payload sources; do
    if harn_bundle_assert_shipped_pipelines "${root}" /nonexistent/harn; then
      echo "Error: failed ${failed_read} enumeration passed the census" >&2
      exit 1
    fi
    if [ -f "${root}/identity-reached" ]; then
      echo "Error: failed ${failed_read} enumeration reached binary proof" >&2
      exit 1
    fi
    if [ "${failed_read}" != sources ] && harn_bundle_prune_pipelines "${root}"; then
      echo "Error: failed ${failed_read} enumeration reported successful pruning" >&2
      exit 1
    fi
    [ -f "${root}/pipelines/mode/auto.harn" ] || exit 1
  done
)

(
  root="${temp_root}/artifact-identity-census"
  python3 - "${root}" <<'PY'
import hashlib
import struct
import sys
from pathlib import Path

root = Path(sys.argv[1])
for name in ("probe", "nonempty", "empty"):
    (root / name).mkdir(parents=True)
source = b"pub fn value() -> int { return 1 }\n"
(root / "nonempty/sample.harn").write_bytes(source)

def header(kind, digest):
    result = b"HARNBC\0\0" + struct.pack("<I", 1)
    for field in (b"fixture-version", b"fixture-compiler"):
        result += struct.pack("<I", len(field)) + field
    return result + bytes((0, kind, 0)) + digest + bytes(64)

for kind, extension in enumerate(("harnbc", "harnmod", "harnifc")):
    (root / f"probe/probe.{extension}").write_bytes(header(kind, bytes(32)))
(root / "nonempty/sample.harnmod").write_bytes(header(1, hashlib.sha256(source).digest()))
(root / "stage/primary/pipelines/mode").mkdir(parents=True)
(root / "stage/optional/pipelines").mkdir(parents=True)
(root / "stage/primary/pipelines/mode/auto.harn").write_bytes(source)
for kind, extension in enumerate(("harnbc", "harnmod", "harnifc")):
    (root / f"stage/primary/pipelines/mode/auto.{extension}").write_bytes(
        header(kind, hashlib.sha256(source).digest()))
PY
  harn_bundle_assert_artifact_identity "${root}/nonempty" "${root}/probe" /nonexistent/harn \
    harnmod harnifc harnbc
  if output="$(harn_bundle_assert_artifact_identity "${root}/empty" "${root}/probe" /nonexistent/harn \
    harnmod harnifc harnbc 2>&1)"; then
    echo "Error: zero observed artifacts passed the identity census" >&2
    exit 1
  fi
  case "${output}" in
    *"no compiled artifacts were measured"*) ;;
    *) echo "Error: empty identity census failed for the wrong reason: ${output}" >&2; exit 1 ;;
  esac
  # A fully enumerated optional tree can legitimately require zero artifacts.
  fixture_probe="${root}/probe"
  harn_bundle_identity_probe() { printf '%s\n' "${fixture_probe}"; }
  harn_bundle_assert_shipped_pipelines "${root}/stage" /nonexistent/harn
)
for relative in lib/tool-contracts/harn.toml lib/tool-contracts/LICENSE \
  lib/tool-contracts/catalog.harn lib/tool-contracts/profile.harn \
  lib/tool-contracts/agent-tools.generated.json \
  lib/tool-contracts/agent-tools.generated.json.sha256; do
  class="$(harn_bundle_pipeline_path_class "${relative}")"
  if [ "${class}" != dev ]; then
    echo "training contract must stay out of native bundles: ${relative} (${class})" >&2
    exit 1
  fi
done
if [ "$(harn_bundle_pipeline_path_class lib/tool-contracts/names.harn)" != ship ] \
  || ! harn_bundle_ships_artifact lib/tool-contracts/names.harnmod \
  || harn_bundle_ships_artifact lib/tool-contracts/catalog.harnmod \
  || harn_bundle_ships_artifact lib/tool-contracts/profile.harnifc; then
  echo "only the runtime normalizer and its bytecode must ship" >&2
  exit 1
fi
for relative in lib/unrelated/harn.toml lib/tool-contracts/private.env \
  lib/tool-contracts/unrecognized.sha256; do
  class="$(harn_bundle_pipeline_path_class "${relative}")"
  if [ "${class}" != unknown ]; then
    echo "unapproved package metadata must remain unknown: ${relative} (${class})" >&2
    exit 1
  fi
done

contract_stage="${temp_root}/contract-stage/pipelines/lib/tool-contracts"
mkdir -p "$(dirname "${contract_stage}")"
cp -R "${ROOT_DIR}/Sources/BurinCore/Resources/pipelines/lib/tool-contracts" "${contract_stage}"
touch "${contract_stage}/names.harnmod" "${contract_stage}/names.harnifc" \
  "${contract_stage}/catalog.harnmod" "${contract_stage}/profile.harnifc"
harn_bundle_prune_pipelines "${temp_root}/contract-stage"
if [ "$(find "${contract_stage}" -type f | wc -l | tr -d ' ')" != 3 ] \
  || ! cmp -s "${contract_stage}/names.harn" \
    "${ROOT_DIR}/Sources/BurinCore/Resources/pipelines/lib/tool-contracts/names.harn" \
  || [ ! -f "${contract_stage}/names.harnmod" ] \
  || [ ! -f "${contract_stage}/names.harnifc" ]; then
  echo "staged native contract payload must contain only names and its artifacts" >&2
  exit 1
fi

write_fake_multicall_harn() {
  local path="$1"
  cat > "${path}" <<'EOF'
#!/usr/bin/env bash
case "$(basename "$0")" in
  harn-lsp)
    printf 'harn-lsp 0.0.0-test\n'
    ;;
  harn-dap)
    printf 'harn-dap 0.0.0-test\n'
    ;;
  harn)
    printf 'harn 0.0.0-test\n'
    ;;
  *)
    printf 'unexpected argv0: %s\n' "$(basename "$0")" >&2
    exit 64
    ;;
esac
EOF
  chmod +x "${path}"
}

source_bin="${temp_root}/source-bin"
app_bin="${temp_root}/Burin Code.app/Contents/Resources/bin"
mkdir -p "${source_bin}"
write_fake_multicall_harn "${source_bin}/harn"
printf '#!/usr/bin/env bash\nprintf "harn 0.0.0-test\\n"\n' > "${source_bin}/harn-guard-neural"
chmod +x "${source_bin}/harn-guard-neural"

# Stale multicall aliases in the source bundle must not leak into the app bundle.
for stale in harn-dap harn-lsp; do
  printf '#!/usr/bin/env bash\nprintf stale\n' > "${source_bin}/${stale}"
  chmod +x "${source_bin}/${stale}"
done

# The app's Harn is the CLI helper: the developer harn in the resource bundle
# must not be copied, and every Harn name must reach the helper.
app_helpers="${temp_root}/Burin Code.app/Contents/Helpers"
mkdir -p "${app_helpers}"
write_fake_multicall_harn "${app_helpers}/burin-cli"
harn_bundle_stage_multicall_bin "${source_bin}" "${app_bin}" "../../Helpers/burin-cli"
harn_bundle_assert_app_multicall_bin "${app_bin}" "${harn_bundle_host_max_bytes_default}"
harn_bundle_smoke_multicall_dispatch "${app_bin}" ""
if [ "$(readlink "${app_bin}/harn")" != "../../Helpers/burin-cli" ]; then
  echo "Error: app bin/harn must link to the CLI helper" >&2
  exit 1
fi
if harn_bundle_assert_app_multicall_bin "${app_bin}" 1 2>/dev/null; then
  echo "Error: multicall host size ceiling should reject an oversized helper" >&2
  exit 1
fi
if [ ! -x "${app_bin}/harn-guard-neural" ]; then
  echo "Error: optional harn-guard-neural companion was not staged" >&2
  exit 1
fi
if (harn_bundle_max_bytes_with_guard_neural_default=1; harn_bundle_assert_app_multicall_bin "${app_bin}" 2>/dev/null); then
  echo "Error: an oversized harn-guard-neural companion must be refused" >&2
  exit 1
fi
separate_app_bin="${temp_root}/separate-app-bin"
cp -R "${app_bin}" "${separate_app_bin}"
rm "${separate_app_bin}/harn"
cp "${source_bin}/harn" "${separate_app_bin}/harn"
if harn_bundle_assert_app_multicall_bin "${separate_app_bin}" 2>/dev/null; then
  echo "Error: an app carrying a separate harn executable must be refused" >&2
  exit 1
fi

# Beside `burin` in an archive, `harn` is a hard link: Linux resolves a
# symlink through current_exe, and Harn re-executes itself by that path.
archive_dir="${temp_root}/archive"
mkdir -p "${archive_dir}"
write_fake_multicall_harn "${archive_dir}/burin"
harn_bundle_link_multicall_host "${archive_dir}" burin "" hard
harn_bundle_assert_multicall_host "${archive_dir}" "${archive_dir}/burin" ""
harn_bundle_smoke_multicall_dispatch "${archive_dir}" ""
if [ -L "${archive_dir}/harn" ] || [ ! "${archive_dir}/harn" -ef "${archive_dir}/burin" ]; then
  echo "Error: archive harn must be a hard link to burin" >&2
  exit 1
fi
rm "${archive_dir}/harn"
cp "${source_bin}/harn" "${archive_dir}/harn"
if harn_bundle_assert_multicall_host "${archive_dir}" "${archive_dir}/burin" "" 2>/dev/null; then
  echo "Error: an archive carrying a separate harn executable must be refused" >&2
  exit 1
fi

# A Windows ZIP stores links as copies, so it carries a harn.cmd shim and no
# second executable.
windows_dir="${temp_root}/windows"
mkdir -p "${windows_dir}"
write_fake_multicall_harn "${windows_dir}/burin.exe"
harn_bundle_link_multicall_host "${windows_dir}" burin.exe .exe hard
harn_bundle_assert_multicall_host "${windows_dir}" "${windows_dir}/burin.exe" .exe
for unexpected in harn.exe harn-lsp.exe harn-dap.exe; do
  if [ -e "${windows_dir}/${unexpected}" ]; then
    echo "Error: a Windows bundle must not carry ${unexpected}" >&2
    exit 1
  fi
done
grep -q 'set "BURIN_LINKED_HARN=%~dp0burin.exe"' "${windows_dir}/harn.cmd" || {
  echo "Error: harn.cmd must name burin.exe as Harn" >&2
  exit 1
}
for copy in harn.exe harn-lsp.exe; do
  cp "${windows_dir}/burin.exe" "${windows_dir}/${copy}"
  if harn_bundle_assert_multicall_host "${windows_dir}" "${windows_dir}/burin.exe" .exe 2>/dev/null; then
    echo "Error: a Windows bundle carrying ${copy} must be refused" >&2
    exit 1
  fi
  rm -f "${windows_dir}/${copy}"
done
printf '@echo off\r\n' > "${windows_dir}/harn.cmd"
if harn_bundle_assert_multicall_host "${windows_dir}" "${windows_dir}/burin.exe" .exe 2>/dev/null; then
  echo "Error: a harn.cmd that does not run burin.exe must be refused" >&2
  exit 1
fi

resources_bin="${temp_root}/resources-bin"
mkdir -p "${resources_bin}"
touch "${resources_bin}/.gitkeep"
printf '#!/usr/bin/env bash\nprintf stale\n' > "${resources_bin}/harn-guard-neural"
chmod +x "${resources_bin}/harn-guard-neural"
for stale in harn-dap harn-lsp; do
  printf '#!/usr/bin/env bash\nprintf stale\n' > "${resources_bin}/${stale}"
  chmod +x "${resources_bin}/${stale}"
done
harn_bundle_install_multicall_from_file "${source_bin}/harn" "${resources_bin}" ""
harn_bundle_assert_multicall_bin_layout "${resources_bin}" "" "${harn_bundle_max_bytes_default}"
if [ ! -f "${resources_bin}/.gitkeep" ]; then
  echo "Error: source Resources/bin .gitkeep should survive generated staging" >&2
  exit 1
fi
if [ -e "${resources_bin}/harn-guard-neural" ]; then
  echo "Error: stale harn-guard-neural should not survive lean generated staging" >&2
  exit 1
fi

parallel_bin="${temp_root}/parallel-bin"
mkdir -p "${parallel_bin}"
parallel_pids=()
for _ in 1 2 3 4 5 6 7 8; do
  (
    # The parent owns the shared fixture. Bash propagates EXIT traps into this
    # background subshell on Linux; without clearing it, the first worker to
    # finish can delete the lock and destination while its siblings are still
    # installing, turning the lock test itself into the race.
    trap - EXIT
    harn_bundle_install_multicall_from_file "${source_bin}/harn" "${parallel_bin}" ""
  ) &
  parallel_pids+=("$!")
done
for pid in "${parallel_pids[@]}"; do
  wait "${pid}"
done
harn_bundle_assert_multicall_bin_layout "${parallel_bin}" "" "${harn_bundle_max_bytes_default}"
if [ -e "${parallel_bin}/.harn-install.lock" ]; then
  echo "Error: generated staging lock should be cleaned up after parallel installs" >&2
  exit 1
fi

app_resources="${temp_root}/Burin Code.app/Contents/Resources"
core_pipelines="${app_resources}/burin_BurinCore.bundle/pipelines"
secondary_pipelines="${app_resources}/Other_BurinCore.bundle/pipelines"
symlink_pipelines="${app_resources}/Symlink_BurinCore.bundle/pipelines"
external_tests="${temp_root}/external-pipeline-tests"
mkdir -p "${core_pipelines}/mode" "${core_pipelines}/tests" "${core_pipelines}/lib/skills/git" \
  "${secondary_pipelines}/tests" "${symlink_pipelines}" "${external_tests}"
for extension in harnmod harnifc harnbc; do
  printf 'artifact\n' > "${core_pipelines}/mode/auto.${extension}"
  printf 'artifact\n' > "${core_pipelines}/lib/util.${extension}"
done
touch "${core_pipelines}/mode/auto.harn" "${core_pipelines}/lib/util.harn" \
  "${core_pipelines}/AGENTS.md" "${core_pipelines}/lib/skills/git/SKILL.md"
ln -s AGENTS.md "${core_pipelines}/CLAUDE.md"
touch "${core_pipelines}/tests/test_dev_only.harn"
touch "${secondary_pipelines}/tests/test_dev_only.harn"
touch "${external_tests}/test_dev_only.harn"
ln -s "${external_tests}" "${symlink_pipelines}/tests"
# The census refuses before it ever runs the identity binary.
census_refuses() {
  local label="$1" expected="$2" output
  if output="$(harn_bundle_assert_shipped_pipelines "${app_resources}" /nonexistent/harn 2>&1)"; then
    echo "Error: ${label} passed the shipped-pipeline census" >&2
    exit 1
  fi
  case "${output}" in
    *"${expected}"*) ;;
    *) echo "Error: ${label} failed for the wrong reason: ${output}" >&2; exit 1 ;;
  esac
}
census_refuses "an unpruned bundle" "dev file in shipped pipelines: AGENTS.md"
harn_bundle_prune_pipelines "${app_resources}"
for removed in "${secondary_pipelines}/tests" "${symlink_pipelines}/tests" \
  "${core_pipelines}/AGENTS.md" "${core_pipelines}/CLAUDE.md" \
  "${core_pipelines}/lib/util.harnbc"; do
  if [ -e "${removed}" ] || [ -L "${removed}" ]; then
    echo "Error: pruning left dev-only or unshipped payload at ${removed}" >&2
    exit 1
  fi
done
if [ ! -d "${external_tests}" ]; then
  echo "Error: pruning followed the tests symlink outside app resources" >&2
  exit 1
fi
for kept in mode/auto.harn mode/auto.harnmod mode/auto.harnifc mode/auto.harnbc \
  lib/util.harn lib/util.harnmod lib/util.harnifc lib/skills/git/SKILL.md; do
  if [ ! -f "${core_pipelines}/${kept}" ]; then
    echo "Error: pruning removed shipped payload ${kept}" >&2
    exit 1
  fi
done
# A clean census hands off to the identity check, which needs a runnable Harn.
census_refuses "a missing identity binary" "cannot compile the identity probe with /nonexistent/harn"
for extension in harnmod harnifc harnbc; do
  mv "${core_pipelines}/mode/auto.${extension}" "${temp_root}/auto.held"
  census_refuses "a pipeline without .${extension}" "no shipped .${extension} for mode/auto.harn"
  mv "${temp_root}/auto.held" "${core_pipelines}/mode/auto.${extension}"
done
# Library modules are imported, never run, so their entry bytecode is dead weight.
touch "${core_pipelines}/lib/util.harnbc"
census_refuses "library entry bytecode" "bundles do not ship this .harnbc artifact: lib/util.harnbc"
rm "${core_pipelines}/lib/util.harnbc"
for extension in harn harnmod harnifc; do touch "${core_pipelines}/lib/util.generated.${extension}"; done
census_refuses "a dotted source name" "Harn never reads shipped artifacts for a dotted source name: lib/util.generated.harn"
rm "${core_pipelines}"/lib/util.generated.*
touch "${core_pipelines}/notes.txt"
census_refuses "an unclassified file" "unknown file in shipped pipelines: notes.txt"
rm "${core_pipelines}/notes.txt"
# Pruning never follows a directory link out of the stage.
link_stage="${temp_root}/link-stage"
link_target="${temp_root}/link-target"
mkdir -p "${link_stage}/pipelines/docs" "${link_target}"
printf 'keep me\n' > "${link_target}/README.md"
ln -s "${link_target}" "${link_stage}/pipelines/docs/external"
harn_bundle_prune_pipelines "${link_stage}"
[ -f "${link_target}/README.md" ] || { echo "Error: pruning deleted a file behind a symlinked directory" >&2; exit 1; }
[ ! -L "${link_stage}/pipelines/docs/external" ] || { echo "Error: pruning kept a symlinked directory" >&2; exit 1; }

# The probe runs under `env -i`, so Harn's run record would fall back to a shared
# /tmp/.harn-runs that another user can own. The fake refuses unless every Harn
# root is named inside the probe directory.
root_fake="${temp_root}/root-fake-harn"
cat > "${root_fake}" <<'EOF'
#!/bin/sh
for root in "${HARN_RUN_DIR:-}" "${HARN_STATE_DIR:-}" "${HARN_CACHE_DIR:-}"; do
  case "${root}" in */burin-harn-identity.*/*) ;; *) echo "root outside the probe: '${root}'" >&2; exit 1 ;; esac
done
for extension in harnmod harnifc harnbc; do echo artifact > "probe.${extension}"; done
EOF
chmod +x "${root_fake}"
probe_dir="$(harn_bundle_identity_probe "${root_fake}")" \
  || { echo "Error: the identity probe left a Harn root outside its own directory" >&2; exit 1; }
rm -rf "${probe_dir}"

real_harn="${BURIN_TEST_HARN_BINARY:-}"
if [ -z "${real_harn}" ] && [ -x "${ROOT_DIR}/Sources/BurinCore/Resources/bin/harn" ]; then
  real_harn="${ROOT_DIR}/Sources/BurinCore/Resources/bin/harn"
fi
if [ -z "${real_harn}" ] && command -v harn >/dev/null 2>&1; then
  real_harn="$(command -v harn)"
fi

if [ -n "${real_harn}" ]; then
  expected_version=""
  actual_version=""
  if [ -f "${ROOT_DIR}/.harn-version" ]; then
    expected_version="$(tr -d '[:space:]' < "${ROOT_DIR}/.harn-version")"
  fi
  actual_version="$("${real_harn}" -V 2>/dev/null | head -1 | sed 's/^harn /v/' || true)"
  if [ -z "${expected_version}" ] || [ "${actual_version}" = "${expected_version}" ]; then
    real_bin="${temp_root}/real-bin"
    mkdir -p "${real_bin}"
    harn_bundle_install_multicall_from_file "${real_harn}" "${real_bin}" ""
    harn_bundle_assert_multicall_bin_layout "${real_bin}"
    harn_bundle_smoke_multicall_dispatch "${real_bin}" ""
  else
    echo "Skipping real harn symlink smoke: ${real_harn} is ${actual_version:-unknown}, expected ${expected_version}" >&2
  fi
else
  echo "Skipping real harn symlink smoke: harn not available" >&2
fi

clone_src="${temp_root}/clone-src.bin"
clone_dst="${temp_root}/clone-dst.bin"
printf 'clone-or-copy-payload\n' > "${clone_src}"
harn_bundle_clone_or_copy "${clone_src}" "${clone_dst}"
if ! cmp -s "${clone_src}" "${clone_dst}"; then
  echo "Error: clone-or-copy dest must be byte-identical to source" >&2
  exit 1
fi
# Bash compares device/inode directly, without dialect-specific stat output.
if [ "${clone_src}" -ef "${clone_dst}" ]; then
  echo "Error: clone-or-copy must not hardlink (codesign mutates the inode)" >&2
  exit 1
fi

# --- Resolving bin/ inside a built resource bundle, in both SwiftPM layouts.
#
# Which layout a build produces is a property of the toolchain, so a resolver
# that only handles one is a time bomb that goes off on a host upgrade. That is
# exactly what happened: Xcode 27 moved resources under Contents/Resources and
# the app bundle build spent a week failing on a path that had moved (#9152).
#
# The negative control matters more than either positive case here. A resolver
# that returned the flat path unconditionally would satisfy the flat case and
# fail only where nobody was looking, so the third case asserts the failure
# names both paths it tried.
resolve_case() {
  local label="$1"
  local bin_dir="$2"
  local bundle="${temp_root}/resolve-${label}/burin_BurinCore.bundle"

  mkdir -p "${bundle}"
  if [ -n "${bin_dir}" ]; then
    mkdir -p "${bundle}/${bin_dir}"
    : > "${bundle}/${bin_dir}/harn"
  fi
  printf '%s\n' "${bundle}"
}

flat_bundle="$(resolve_case flat "bin")"
resolved="$(harn_bundle_resolve_multicall_bin "${flat_bundle}" "")"
if [ "${resolved}" != "${flat_bundle}/bin" ]; then
  echo "Error: flat layout resolved to ${resolved}, wanted ${flat_bundle}/bin" >&2
  exit 1
fi

nested_bundle="$(resolve_case nested "Contents/Resources/bin")"
resolved="$(harn_bundle_resolve_multicall_bin "${nested_bundle}" "")"
if [ "${resolved}" != "${nested_bundle}/Contents/Resources/bin" ]; then
  echo "Error: macOS bundle layout resolved to ${resolved}, wanted ${nested_bundle}/Contents/Resources/bin" >&2
  exit 1
fi

# Neither shape present. The resolver must refuse and say where it looked.
empty_bundle="$(resolve_case empty "")"
resolve_err="${temp_root}/resolve-empty.err"
if harn_bundle_resolve_multicall_bin "${empty_bundle}" "" > /dev/null 2> "${resolve_err}"; then
  echo "Error: a bundle with no bin directory must not resolve" >&2
  exit 1
fi
for wanted in "${empty_bundle}/bin" "${empty_bundle}/Contents/Resources/bin"; do
  if ! grep -qF "${wanted}" "${resolve_err}"; then
    echo "Error: the refusal must name ${wanted}; it said: $(cat "${resolve_err}")" >&2
    exit 1
  fi
done

# The two cases the refusal has to tell apart, because conflating them is what
# sent people to re-run a fetch that had already succeeded.
present_source="${temp_root}/present-source-bin"
mkdir -p "${present_source}"
harn_bundle_resolve_multicall_bin "${empty_bundle}" "${present_source}" \
  > /dev/null 2> "${resolve_err}" || true
if ! grep -qF "will not help" "${resolve_err}"; then
  echo "Error: with the source binaries present the refusal must not send the reader back to the fetch: $(cat "${resolve_err}")" >&2
  exit 1
fi

absent_source="${temp_root}/absent-source-bin"
harn_bundle_resolve_multicall_bin "${empty_bundle}" "${absent_source}" \
  > /dev/null 2> "${resolve_err}" || true
if ! grep -qF "fetch-harn.sh and rebuild" "${resolve_err}"; then
  echo "Error: with the source binaries absent the refusal must name the fetch: $(cat "${resolve_err}")" >&2
  exit 1
fi


# --- One owner. Every caller must ask the resolver rather than keep its own
# copy of the layout decision.
#
# The resolver fixed the app bundle build, and `build-release.sh` still had its
# own hard-coded copy, so a release on the new toolchain would have stopped
# before staging Harn while the smoke went green. A resolver with a second
# opinion beside it is not a fix, it is a slower version of the same bug, and
# the only way to keep that true is to assert nobody re-adds the literal.
#
# Assembled from parts so this assertion does not match itself.
banned_literal="burin_BurinCore.bundle""/bin"
offenders="$(
  grep -rln "${banned_literal}" \
    "${ROOT_DIR}/scripts" \
    "${ROOT_DIR}/build-app-bundle.sh" \
    2>/dev/null || true
)"
if [ -n "${offenders}" ]; then
  echo "Error: these hard-code the SwiftPM bundle's bin path instead of calling" >&2
  echo "       harn_bundle_resolve_multicall_bin, so the layout decision has more" >&2
  echo "       than one owner:" >&2
  printf '         %s\n' ${offenders} >&2
  exit 1
fi

# The control: the assertion has to be able to see an offender at all. A grep
# over a path that does not exist, or a literal that never matches, reports
# nothing and reads exactly like a clean tree.
planted="${temp_root}/planted-offender.sh"
printf 'CORE_BUNDLE_BIN="${RESOURCES}/%s"\n' "${banned_literal}" > "${planted}"
if ! grep -rl "${banned_literal}" "${planted}" > /dev/null 2>&1; then
  echo "Error: the one-owner census cannot see a planted offender, so its clean" >&2
  echo "       result proves nothing" >&2
  exit 1
fi

echo "harn bundle multicall: ok"
