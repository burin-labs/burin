#!/usr/bin/env bash

# Stage the Swift app's native bridge using one relocatable bundle layout.
host_core_bundle_stage() {
  local project_root="$1" profile="$2" app_path="$3"
  local source_dir executable frameworks
  case "$profile" in
    debug|release) ;;
    *) echo "Unsupported native bridge profile: $profile" >&2; return 1 ;;
  esac
  source_dir="${project_root}/.build/host-core/${profile}"
  executable="${app_path}/Contents/MacOS/burin"
  frameworks="${app_path}/Contents/Frameworks"
  test -f "${source_dir}/libburin_host_core_ffi.dylib" || return 1
  test -f "$executable" || return 1
  mkdir -p "$frameworks"
  cp "${source_dir}/libburin_host_core_ffi.dylib" "$frameworks/"
  install_name_tool -rpath "${project_root}/scripts/../.build/host-core/${profile}" \
    '@executable_path/../Frameworks' "$executable"
}

# Embed the Swift back-deployment libraries the app links through @rpath, such
# as libswiftCompatibilitySpan.dylib. macOS 26 ships them; older macOS only
# finds them in Contents/Frameworks, and without them the app dies in dyld at
# launch. Also drop the build machine's toolchain rpaths, which name paths no
# user has.
swift_back_deploy_stage() {
  local app_path="$1"
  local executable="${app_path}/Contents/MacOS/burin"
  local frameworks="${app_path}/Contents/Frameworks"
  local toolchain_lib name source candidate rpath
  toolchain_lib="$(cd "$(dirname "$(xcrun --find swift)")/../lib" && pwd)" || return 1
  for name in $(otool -L "$executable" "$frameworks"/*.dylib | sed -n 's|^[[:space:]]*@rpath/\(libswift[^ ]*\.dylib\).*|\1|p' | sort -u); do
    source=""
    for candidate in "${toolchain_lib}"/swift-*/macosx/"${name}" "${toolchain_lib}/swift/macosx/${name}"; do
      if [ -f "$candidate" ]; then
        source="$candidate"
        break
      fi
    done
    if [ -z "$source" ]; then
      echo "Error: ${name} is linked through @rpath but not in ${toolchain_lib}" >&2
      return 1
    fi
    cp "$source" "$frameworks/${name}"
    echo "      embedded ${name}"
  done
  for rpath in $(otool -l "$executable" | awk '$1 == "path" { print $2 }'); do
    case "$rpath" in
      /usr/lib/swift|@*) ;;
      *) install_name_tool -delete_rpath "$rpath" "$executable" ;;
    esac
  done
}

# Embed the in-app updater framework SwiftPM built from the Package.resolved
# pin. The app is arm64-only and not sandboxed, so ship one slice and no XPC
# services or headers.
sparkle_framework_stage() {
  local build_dir="$1" app_path="$2"
  local source="${build_dir}/Sparkle.framework"
  local dest="${app_path}/Contents/Frameworks/Sparkle.framework"
  test -f "${source}/Versions/B/Sparkle" || {
    echo "Error: ${source} is missing; the app links Sparkle and dies in dyld without it" >&2
    return 1
  }
  rm -rf "$dest"
  ditto "$source" "$dest" || return 1
  local binary
  for binary in Sparkle Autoupdate Updater.app/Contents/MacOS/Updater; do
    lipo "${dest}/Versions/B/${binary}" -thin arm64 -output "${dest}/Versions/B/${binary}" || return 1
  done
  rm -rf "$dest/XPCServices" "$dest/Versions/B/XPCServices" \
    "$dest/Headers" "$dest/Versions/B/Headers" \
    "$dest/PrivateHeaders" "$dest/Versions/B/PrivateHeaders" \
    "$dest/Modules" "$dest/Versions/B/Modules"
}

# Sign Sparkle's nested code inside-out, then the framework, before the app
# seals it. Extra arguments go to every codesign call.
sparkle_framework_sign() {
  local app_path="$1" identity="$2"
  shift 2
  local framework="${app_path}/Contents/Frameworks/Sparkle.framework"
  codesign --force --sign "$identity" --identifier org.sparkle-project.Sparkle.Autoupdate "$@" \
    "${framework}/Versions/B/Autoupdate" || return 1
  codesign --force --sign "$identity" --identifier org.sparkle-project.Sparkle.Updater "$@" \
    "${framework}/Versions/B/Updater.app" || return 1
  codesign --force --sign "$identity" --identifier org.sparkle-project.Sparkle "$@" \
    "${framework}" || return 1
}

# Finalize native code inside-out. The runtime receipt measures signed helper
# bytes, then the parent seals every staged resource. No bundle writes follow.
app_native_seal() {
  if [ "$#" -ne 4 ]; then
    echo "Usage: app_native_seal <project-root> <app> <identity> <ad-hoc|developer-id>" >&2
    return 1
  fi
  local project_root="$1" app_path="$2" identity="$3" mode="$4"
  case "$mode:$identity" in
    ad-hoc:-) set -- ;;
    developer-id:?*)
      [ "$identity" != - ] || return 1
      set -- --options runtime --timestamp
      ;;
    *) echo "Invalid native app signing mode or identity" >&2; return 1 ;;
  esac
  # shellcheck source=scripts/burin-cli-helper-layout.sh
  source "${project_root}/scripts/burin-cli-helper-layout.sh" || return 1
  local helper="${app_path}/Contents/Helpers/${burin_cli_helper_name}"
  local guard="${app_path}/Contents/Resources/bin/harn-guard-neural"
  local binary
  codesign --force "$@" --sign "$identity" \
    --entitlements "${project_root}/Sources/BurinApp/BurinChildProcess.entitlements" \
    "$helper" || return 1
  if [ -x "$guard" ]; then
    codesign --force "$@" --sign "$identity" \
      --entitlements "${project_root}/Sources/BurinApp/BurinChildProcess.entitlements" \
      "$guard" || return 1
  fi
  for binary in "${app_path}/Contents/Frameworks/"*.dylib; do
    [ -f "$binary" ] || continue
    codesign --force "$@" --sign "$identity" "$binary" || return 1
  done
  sparkle_framework_sign "$app_path" "$identity" "$@" || return 1
  node --experimental-strip-types --no-warnings \
    "${project_root}/scripts/release/seal-native-runtime.ts" "$project_root" "$app_path" || return 1
  codesign --force "$@" --sign "$identity" \
    --entitlements "${project_root}/Sources/BurinApp/Burin.entitlements" \
    "$app_path" || return 1
  codesign --verify --deep --strict --verbose=2 "$app_path" || return 1
}

# The app's own Mach-O binaries. Release builds ship them stripped and keep
# their symbols in dSYMs; Harn and the CLI helper arrive already stripped.
app_native_binaries() {
  printf '%s\n' "$1/Contents/MacOS/burin" "$1/Contents/Frameworks/libburin_host_core_ffi.dylib"
}

# An unstripped build carries over 100,000 local symbols per binary; a
# stripped one keeps at most a handful.
app_native_max_local_symbols=100

# LC_DYSYMTAB's nlocalsym for one binary, or nothing when it is unreadable.
app_native_local_symbols() {
  otool -l "$1" | awk '$2 == "LC_DYSYMTAB" { found = 1 } found && $1 == "nlocalsym" { print $2; exit }'
}

# Write a UUID-matched dSYM for each app binary into dsym_dir, then strip its
# debug and local symbols. This is Apple's post-link strip, not rustc's, whose
# Cargo.toml leaves the bridge unstripped so this step owns its symbols (#10831).
app_native_symbols_split() {
  local app_path="$1" dsym_dir="$2" binary dsym binary_uuid dsym_uuid
  rm -rf "$dsym_dir"
  mkdir -p "$dsym_dir"
  while IFS= read -r binary; do
    test -f "$binary" || { echo "Error: ${binary} is missing" >&2; return 1; }
    dsym="${dsym_dir}/$(basename "$binary").dSYM"
    xcrun dsymutil --quiet "$binary" -o "$dsym" || return 1
    binary_uuid="$(dwarfdump --uuid "$binary" | awk '{ print $2 }')"
    dsym_uuid="$(dwarfdump --uuid "$dsym" | awk '{ print $2 }')"
    if [ -z "$binary_uuid" ] || [ "$binary_uuid" != "$dsym_uuid" ]; then
      echo "Error: ${dsym} UUID '${dsym_uuid}' does not match ${binary} '${binary_uuid}'" >&2
      return 1
    fi
    xcrun strip -S -x -no_code_signature_warning "$binary" || return 1
    echo "      stripped $(basename "$binary"); symbols in $(basename "$dsym")"
  done < <(app_native_binaries "$app_path")
}

# Fail when an app binary ships its full symbol table.
app_native_assert_stripped() {
  local binary count
  while IFS= read -r binary; do
    count="$(app_native_local_symbols "$binary")"
    if [ -z "$count" ]; then
      echo "Error: could not read the symbol table of ${binary}" >&2
      return 1
    fi
    if [ "$count" -gt "$app_native_max_local_symbols" ]; then
      echo "Error: ${binary} ships ${count} local symbols; release builds strip it (app_native_symbols_split)" >&2
      return 1
    fi
    echo "    $(basename "$binary"): ${count} local symbols"
  done < <(app_native_binaries "$1")
}
