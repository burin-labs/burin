#!/usr/bin/env bash

# Shared app-bundle layout for the Rust CLI helper used by the native IDE.
# Keep it outside Resources/bin so Harn's strict multicall layout stays closed.

burin_cli_helper_name="burin-cli"

# An explicitly supplied release artifact is provenance, not a hint. Refuse
# when it is absent instead of silently compiling a different binary. Local
# builds with no override still return their ordinary build target.
burin_cli_helper_resolve_source() {
  local explicit_source="$1"
  local local_default="$2"
  if [ -n "${explicit_source}" ]; then
    if [ ! -x "${explicit_source}" ]; then
      echo "Error: explicit Burin CLI helper is not executable at ${explicit_source}" >&2
      return 1
    fi
    printf '%s\n' "${explicit_source}"
    return
  fi
  printf '%s\n' "${local_default}"
}

burin_cli_helper_build_development() {
  local root="$1"
  local target_dir
  target_dir="$("${root}/scripts/tui-cargo.sh" target-dir)" || return
  # The debug helper exceeds the app's multicall size budget. Always ask Cargo
  # to validate the release build inputs, including when an older output exists.
  BURIN_RUST_LOCAL=1 make -C "${root}" build \
    ARGS='--release --locked -p burin-tui-app --bin burin' >&2 || return
  burin_cli_helper_resolve_source "${target_dir}/release/burin" ""
}

burin_cli_helper_stage() {
  local source_binary="$1"
  local helpers_dir="$2"
  local destination="${helpers_dir}/${burin_cli_helper_name}"

  if [ ! -x "${source_binary}" ]; then
    echo "Error: expected executable Burin CLI helper at ${source_binary}" >&2
    return 1
  fi
  mkdir -p "${helpers_dir}"
  cp "${source_binary}" "${destination}"
  chmod +x "${destination}"
  if [ ! -x "${destination}" ]; then
    echo "Error: failed to stage Burin CLI helper at ${destination}" >&2
    return 1
  fi
  printf '%s\n' "${destination}"
}

burin_cli_helper_assert() {
  local app_path="$1"
  local helper="${app_path}/Contents/Helpers/${burin_cli_helper_name}"
  if [ ! -x "${helper}" ]; then
    echo "Error: app bundle is missing executable ${helper}" >&2
    return 1
  fi
  printf '%s\n' "${helper}"
}
