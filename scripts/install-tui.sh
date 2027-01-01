#!/usr/bin/env bash
# Install a repo-local wrapper for the Rust Burin TUI binary. The single `burin`
# binary hosts both the interactive TUI and the `burin headless ...` subcommand
# surface (there is no separate `burin-headless` binary since #3960).
#
# Path resolution is anchored to this script's own location, not the caller's
# CWD, so it runs correctly from anywhere in the repo. A global install from a
# linked worktree is rejected by default: removing that worktree would strand
# the wrapper's pipeline and provider resources. Set
# BURIN_ALLOW_LINKED_WORKTREE_INSTALL=1 only for an intentionally short-lived
# branch install.
set -euo pipefail

SCRIPT_SOURCE="${BASH_SOURCE[0]:-$0}"
REPO_ROOT="$(cd "$(dirname "${SCRIPT_SOURCE}")/.." && pwd)"
if [[ ! -f "${REPO_ROOT}/scripts/install-tui.sh" ]]; then
  echo "install-tui.sh: could not locate the repo root from ${SCRIPT_SOURCE}" >&2
  echo "  resolved: ${REPO_ROOT}" >&2
  exit 1
fi
TUI_DIR="${REPO_ROOT}/crates/burin-tui"
BIN_DIR="${BURIN_INSTALL_BIN_DIR:-${HOME}/.local/bin}"
# Installs are for using the product, so the default is an optimized build. Set
# BURIN_INSTALL_PROFILE=debug for a fast-iterating development install.
PROFILE="${BURIN_INSTALL_PROFILE:-release}"
case "${PROFILE}" in
  release) CARGO_PROFILE_FLAGS=(--release) ;;
  debug) CARGO_PROFILE_FLAGS=() ;;
  *)
    echo "install-tui.sh: BURIN_INSTALL_PROFILE must be 'release' or 'debug', got '${PROFILE}'" >&2
    exit 1
    ;;
esac
ARTIFACT_DIR="${BURIN_INSTALL_ARTIFACT_DIR:-${BIN_DIR}/../lib/burin}"
# The bundled pipelines import installed Harn packages, so they are only
# loadable inside a Harn package boundary. `fetch-harn.sh` projects the active
# immutable generation under this root; the install stages it beside the
# pipelines. The projection is build output, not source: it is gitignored, so
# a checkout that has not run fetch-harn.sh does not have one. A packaging
# pipeline that produces resources elsewhere can point the install at them.
SOURCE_RESOURCES="${BURIN_INSTALL_RESOURCES_DIR:-${REPO_ROOT}/Sources/BurinCore/Resources}"
SOURCE_PIPELINES="${SOURCE_RESOURCES}/pipelines"
SOURCE_PROVIDER_CATALOG="${SOURCE_RESOURCES}/provider-catalog"
SOURCE_PROVIDERS="${SOURCE_RESOURCES}/providers.toml"
# Harn checks the staged packages before anything is installed. A test can
# supply a stand-in.
HARN_BIN="${BURIN_RUNTIME_HARN_BIN:-${SOURCE_RESOURCES}/bin/harn}"

# A path is disposable if the OS may reap it (temp dirs, throwaway worktrees).
# Installing from one pins the wrapper to a path that can vanish, so we warn.
is_disposable_path() {
  case "$1" in
    /tmp/* | /private/tmp/* | /var/folders/* | /private/var/folders/*) return 0 ;;
  esac
  if [[ -n "${TMPDIR:-}" && "$1" == "${TMPDIR%/}/"* ]]; then
    return 0
  fi
  return 1
}

# Resolve the durable main worktree that backs REPO_ROOT. From a linked git
# worktree, `--git-common-dir` points at the main checkout's `.git`, which
# survives deletion of a throwaway worktree. We use it only for the reinstall
# hint; the wrapper never executes binaries from a different checkout.
MAIN_INSTALL_SCRIPT=""
DURABLE_INSTALL_SCRIPT=""
if common_dir="$(cd "${REPO_ROOT}" && git rev-parse --git-common-dir 2>/dev/null)"; then
  if [[ -n "${common_dir}" ]]; then
    if [[ "${common_dir}" != /* ]]; then
      common_dir="${REPO_ROOT}/${common_dir}"
    fi
    main_worktree="$(cd "${common_dir}/.." 2>/dev/null && pwd || true)"
    if [[ -n "${main_worktree}" && "${main_worktree}" != "${REPO_ROOT}" \
          && -f "${main_worktree}/scripts/install-tui.sh" ]]; then
      MAIN_INSTALL_SCRIPT="${main_worktree}/scripts/install-tui.sh"
      if ! is_disposable_path "${main_worktree}"; then
        DURABLE_INSTALL_SCRIPT="${MAIN_INSTALL_SCRIPT}"
      fi
    fi
  fi
fi

if [[ -n "${MAIN_INSTALL_SCRIPT}" ]]; then
  if [[ "${BURIN_ALLOW_LINKED_WORKTREE_INSTALL:-}" != "1" ]]; then
    echo "install-tui.sh: refusing a global install from a linked worktree:" >&2
    echo "  ${REPO_ROOT}" >&2
    echo "  Worktree cleanup would strand the installed command's resources." >&2
    echo "  Install the durable main checkout instead:" >&2
    echo "    ${MAIN_INSTALL_SCRIPT}" >&2
    echo "  For an intentionally temporary branch install, set BURIN_ALLOW_LINKED_WORKTREE_INSTALL=1." >&2
    exit 2
  fi
  echo "WARNING: installing a temporary global Burin from linked worktree:" >&2
  echo "  ${REPO_ROOT}" >&2
  echo "  Reinstall from ${MAIN_INSTALL_SCRIPT} before removing this worktree." >&2
  echo >&2
fi

if is_disposable_path "${REPO_ROOT}"; then
  echo "WARNING: installing from a disposable checkout:" >&2
  echo "  ${REPO_ROOT}" >&2
  echo "  This path can be reaped by the OS; the installed wrapper would break once it is gone." >&2
  if [[ -n "${DURABLE_INSTALL_SCRIPT}" ]]; then
    echo "  Reinstall from the durable checkout to avoid this:" >&2
    echo "    ${DURABLE_INSTALL_SCRIPT}" >&2
  else
    echo "  Re-run install-tui.sh from a durable checkout (e.g. ~/projects/burin) to avoid this." >&2
  fi
  echo >&2
fi

mkdir -p "${BIN_DIR}" "${ARTIFACT_DIR}"
ARTIFACT_DIR="$(cd "${ARTIFACT_DIR}" && pwd)"
INSTALLED_BURIN_BIN="${ARTIFACT_DIR}/burin"
PIPELINE="${ARTIFACT_DIR}/pipelines/mode/auto.harn"
PROVIDER_CATALOG="${ARTIFACT_DIR}/provider-catalog/provider-catalog.json"
PROVIDERS="${ARTIFACT_DIR}/providers.toml"

# Assemble the whole install beside the live one and let Harn check it, so a
# checkout that cannot supply it leaves the installed command as it was.
#
# The pipelines import installed Harn packages. Harn finds those by walking up
# from the importing file to `.harn/package-current.toml`, so the packages sit
# next to `pipelines/` (#8706). A link in them would lead out of the install.
STAGE="$(mktemp -d "${ARTIFACT_DIR}/.install.XXXXXX")"
NEW_WRAPPER=""
trap 'rm -rf "${STAGE}" "${NEW_WRAPPER}"' EXIT
if ! { cp -R "${SOURCE_PIPELINES}" "${STAGE}/pipelines" \
    && cp -R "${SOURCE_PROVIDER_CATALOG}" "${STAGE}/provider-catalog" \
    && cp "${SOURCE_PROVIDERS}" "${STAGE}/providers.toml" \
    && cp "${SOURCE_RESOURCES}/harn-runtime.toml" "${STAGE}/harn.toml" \
    && cp "${SOURCE_RESOURCES}/harn-static-check-capabilities.json" "${STAGE}/" \
    && cp "${SOURCE_RESOURCES}/harn-package-state/project/harn.lock" "${STAGE}/harn.lock" \
    && cp -R "${SOURCE_RESOURCES}/harn-package-state/state" "${STAGE}/.harn" \
    && { links="$(find "${STAGE}/.harn" -type l)" && [[ -z "${links}" ]] \
      || { echo "install-tui.sh: harn-package-state contains a symbolic link: ${links}" >&2; false; }; } \
    && { report="$(cd "${STAGE}" && "${HARN_BIN}" package doctor 2>&1)" || { echo "${report}" >&2; false; }; }; }; then
  echo "install-tui.sh: this checkout has no usable Harn packages, which the pipelines import." >&2
  echo "  Run ./scripts/fetch-harn.sh in ${REPO_ROOT} and install again." >&2
  exit 1
fi

# Cargo resolves a relative target directory from crates/burin-tui, where make runs it.
TARGET_DIR="${CARGO_TARGET_DIR:-target}"
[[ "${TARGET_DIR}" = /* ]] || TARGET_DIR="${TUI_DIR}/${TARGET_DIR}"
COMPILER="$(cd "${TUI_DIR}" && rustc --version)"
echo "Building the Rust TUI binary (${PROFILE} profile) with ${COMPILER}..."
CARGO_TARGET_DIR="${TARGET_DIR}" make -C "${REPO_ROOT}" build \
  ARGS="--locked ${CARGO_PROFILE_FLAGS[*]-} -p burin-tui-app --bin burin"
install -m 755 "${TARGET_DIR}/${PROFILE}/burin" "${STAGE}/burin"

# The executable and its resources live here, not in the checkout or in Cargo's
# output, so cleaning either does not break the command. The executable goes
# last, in one rename.
for item in pipelines provider-catalog providers.toml harn.toml harn-static-check-capabilities.json harn.lock .harn burin; do
  [[ "${item}" = burin ]] || rm -rf "${ARTIFACT_DIR:?}/${item}"
  mv -f "${STAGE}/${item}" "${ARTIFACT_DIR}/${item}"
done


write_wrapper() {
  local name="$1"
  local binary="$2"
  local path="${BIN_DIR}/${name}"
  local wrapper_name_literal wrapped_binary_literal install_repo_root_literal
  local install_script_literal pipeline_literal provider_catalog_literal providers_literal
  local durable_install_script_literal package_sentinel_literal
  printf -v wrapper_name_literal "%q" "${name}"
  printf -v wrapped_binary_literal "%q" "${binary}"
  printf -v install_repo_root_literal "%q" "${REPO_ROOT}"
  printf -v install_script_literal "%q" "${REPO_ROOT}/scripts/install-tui.sh"
  printf -v pipeline_literal "%q" "${PIPELINE}"
  printf -v provider_catalog_literal "%q" "${PROVIDER_CATALOG}"
  printf -v providers_literal "%q" "${PROVIDERS}"
  printf -v durable_install_script_literal "%q" "${DURABLE_INSTALL_SCRIPT}"
  printf -v package_sentinel_literal "%q" "${ARTIFACT_DIR}/.harn/package-current.toml"
  # Written beside the command and renamed over it, so a `burin` that is a link is
  # replaced and the file it points to stays as it is.
  NEW_WRAPPER="$(mktemp "${BIN_DIR}/.${name}.XXXXXX")"
  cat > "${NEW_WRAPPER}" <<EOF
#!/usr/bin/env bash
set -euo pipefail

WRAPPER_NAME=${wrapper_name_literal}
WRAPPED_BINARY=${wrapped_binary_literal}
INSTALL_REPO_ROOT=${install_repo_root_literal}
INSTALL_SCRIPT=${install_script_literal}
DEFAULT_BURIN_PIPELINE=${pipeline_literal}
DEFAULT_BURIN_PROVIDER_CATALOG=${provider_catalog_literal}
DEFAULT_HARN_HOST_PROVIDERS_CONFIG=${providers_literal}
INSTALLED_PACKAGE_SENTINEL=${package_sentinel_literal}
DURABLE_INSTALL_SCRIPT=${durable_install_script_literal}

reinstall_command() {
  if [[ -f "\${INSTALL_SCRIPT}" ]]; then
    printf '%s' "\${INSTALL_SCRIPT}"
  elif [[ -n "\${DURABLE_INSTALL_SCRIPT}" && -f "\${DURABLE_INSTALL_SCRIPT}" ]]; then
    printf '%s' "\${DURABLE_INSTALL_SCRIPT}"
  else
    printf 'scripts/install-tui.sh (from a Burin Code checkout)'
  fi
}

if [[ ! -e "\${WRAPPED_BINARY}" ]]; then
  echo "\${WRAPPER_NAME}: cannot start; the installed binary is missing: \${WRAPPED_BINARY}. Rebuild or reinstall: \$(reinstall_command)" >&2
  exit 127
fi

if [[ ! -x "\${WRAPPED_BINARY}" ]]; then
  echo "\${WRAPPER_NAME}: cannot start; the installed binary is not executable: \${WRAPPED_BINARY}. Fix its permissions or reinstall: \$(reinstall_command)" >&2
  exit 127
fi

export BURIN_INSTALL_REPO_ROOT="\${INSTALL_REPO_ROOT}"
export BURIN_INSTALL_SCRIPT="\${INSTALL_SCRIPT}"
# Harn reserves the HARN_ prefix and aborts on unknown names, so an older
# install's exported HARN_PIPELINE has to be adopted and then cleared rather
# than passed through to the runtime.
if [[ -n "\${HARN_PIPELINE:-}" ]]; then
  : "\${BURIN_PIPELINE:=\${HARN_PIPELINE}}"
  unset HARN_PIPELINE
fi
export BURIN_PIPELINE="\${BURIN_PIPELINE:-\${DEFAULT_BURIN_PIPELINE}}"
export BURIN_PROVIDER_CATALOG="\${BURIN_PROVIDER_CATALOG:-\${DEFAULT_BURIN_PROVIDER_CATALOG}}"
export HARN_HOST_PROVIDERS_CONFIG="\${HARN_HOST_PROVIDERS_CONFIG:-\${DEFAULT_HARN_HOST_PROVIDERS_CONFIG}}"

# The binary exists; a specific resource override may still be missing. Name
# exactly what is missing plus the one reinstall line.
missing=()
if [[ ! -f "\${BURIN_PIPELINE}" ]]; then
  missing+=("BURIN_PIPELINE: \${BURIN_PIPELINE}")
fi
if [[ ! -f "\${BURIN_PROVIDER_CATALOG}" ]]; then
  missing+=("BURIN_PROVIDER_CATALOG: \${BURIN_PROVIDER_CATALOG}")
fi
if [[ ! -f "\${HARN_HOST_PROVIDERS_CONFIG}" ]]; then
  missing+=("HARN_HOST_PROVIDERS_CONFIG: \${HARN_HOST_PROVIDERS_CONFIG}")
fi
# The staged pipelines only load inside the staged Harn package boundary. Say
# so here rather than letting the first turn die on an import error (#8706).
# Only the install's own pipelines depend on it; a caller who points
# BURIN_PIPELINE at a checkout brings that checkout's boundary instead.
if [[ "\${BURIN_PIPELINE}" == "\${DEFAULT_BURIN_PIPELINE}" \\
      && ! -f "\${INSTALLED_PACKAGE_SENTINEL}" ]]; then
  missing+=("Harn package state: \${INSTALLED_PACKAGE_SENTINEL}")
fi

if (( \${#missing[@]} > 0 )); then
  echo "\${WRAPPER_NAME}: cannot start; required files are missing:" >&2
  for item in "\${missing[@]}"; do
    echo "  - \${item}" >&2
  done
  echo "\${WRAPPER_NAME}: fix the path(s) above or reinstall: \$(reinstall_command)" >&2
  exit 127
fi

exec "\${WRAPPED_BINARY}" "\$@"
EOF
  chmod 755 "${NEW_WRAPPER}"
  mv -f "${NEW_WRAPPER}" "${path}"
}

write_wrapper burin "${INSTALLED_BURIN_BIN}"

echo
echo "Installed repo-local Burin wrapper:"
echo "  ${BIN_DIR}/burin"
echo "  executable: ${INSTALLED_BURIN_BIN}"
echo "  compiler: ${COMPILER}"
echo "  (run \`burin headless ...\` for the non-interactive/eval surface)"
echo
echo "Make sure ${BIN_DIR} is on PATH."
