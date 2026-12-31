#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "${ROOT_DIR}"
source "${ROOT_DIR}/scripts/harn-bundle-layout.sh"
source "${ROOT_DIR}/scripts/burin-cli-helper-layout.sh"
source "${ROOT_DIR}/scripts/host-core/bundle.sh"
source "${ROOT_DIR}/scripts/lib/native-localization-bundle.sh"

# Debug by default. Performance work needs `release`: unoptimized SwiftUI is
# several times slower and slow in different places.
CONFIGURATION="${BURIN_BUNDLE_CONFIGURATION:-debug}"

# Build the app
echo "Building Burin Code (${CONFIGURATION})..."
"${ROOT_DIR}/scripts/fetch-harn.sh" >/dev/null
make host-core PROFILE="${CONFIGURATION}"
# host_core_bundle_stage rewrites exactly this rpath to the app's Frameworks.
HOST_CORE_PATH="${ROOT_DIR}/scripts/../.build/host-core/${CONFIGURATION}"
SWIFT_BUILD=(swift build --disable-automatic-resolution -c "${CONFIGURATION}" --product burin
  -Xlinker "-L${HOST_CORE_PATH}" -Xlinker -rpath -Xlinker "${HOST_CORE_PATH}")
"${SWIFT_BUILD[@]}"

# Get paths
BUILD_PATH="$("${SWIFT_BUILD[@]}" --show-bin-path)"
EXECUTABLE="$BUILD_PATH/burin"
APP_PATH="${ROOT_DIR}/Burin Code.app"
BUNDLE_PATH="$APP_PATH/Contents/MacOS"
RESOURCES_PATH="$APP_PATH/Contents/Resources"
APP_BIN="$RESOURCES_PATH/bin"
HELPERS_PATH="$APP_PATH/Contents/Helpers"

# Create app bundle structure
echo "Creating app bundle..."
rm -rf "$APP_PATH"
mkdir -p "$BUNDLE_PATH"
mkdir -p "$RESOURCES_PATH"

# Copy executable
cp "$EXECUTABLE" "$BUNDLE_PATH/burin"
chmod +x "$BUNDLE_PATH/burin"
host_core_bundle_stage "$ROOT_DIR" "$CONFIGURATION" "$APP_PATH"
sparkle_framework_stage "$BUILD_PATH" "$APP_PATH"

# Copy Info.plist from source. A dev-signed bundle has no update channel: its
# identity cannot match a release, so drop the feed and with it the menu item.
cp "Sources/BurinApp/Info.plist" "$APP_PATH/Contents/Info.plist"
/usr/bin/plutil -remove SUFeedURL "$APP_PATH/Contents/Info.plist"
cp "Sources/BurinApp/Resources/AppIcon.icns" "$RESOURCES_PATH/AppIcon.icns"

# Copy all SPM resource bundles.
echo "Copying resource bundles..."
for bundle in "$BUILD_PATH"/*.bundle; do
  if [ -d "$bundle" ]; then
    bundle_name="$(basename "$bundle")"
    cp -R "$bundle" "$RESOURCES_PATH/$bundle_name"
    echo "  $bundle_name"
  fi
done

native_localization_stage "$ROOT_DIR" "$RESOURCES_PATH"

if [ -n "${BURIN_CLI_APP_HELPER:-}" ]; then
  CLI_HELPER_SOURCE="$(burin_cli_helper_resolve_source "${BURIN_CLI_APP_HELPER}" "")"
else
  echo "Building Burin CLI helper..."
  CLI_HELPER_SOURCE="$(burin_cli_helper_build_development "${ROOT_DIR}")"
fi
burin_cli_helper_stage "$CLI_HELPER_SOURCE" "$HELPERS_PATH" >/dev/null
echo "  Helpers/${burin_cli_helper_name}"

# Keep app-level Resources/bin in the same shape as release builds: links to
# the helper, which carries Harn.
#
# Where `bin` sits inside the built bundle depends on the toolchain, so ask
# rather than assume (#9152).
CORE_BUNDLE="$RESOURCES_PATH/burin_BurinCore.bundle"
if ! CORE_BUNDLE_BIN="$(harn_bundle_resolve_multicall_bin \
  "$CORE_BUNDLE" \
  "${ROOT_DIR}/Sources/BurinCore/Resources/bin")"; then
  exit 1
fi
harn_bundle_stage_multicall_bin "$CORE_BUNDLE_BIN" "$APP_BIN" "../../Helpers/${burin_cli_helper_name}"
rm -rf "$CORE_BUNDLE_BIN"
# A helper built before it carried Harn answers as Burin.
harn_bundle_smoke_multicall_dispatch "$APP_BIN"
echo "  bin/harn -> ../../Helpers/${burin_cli_helper_name}"
echo "  bin/harn-dap -> harn"
echo "  bin/harn-lsp -> harn"

harn_bundle_prune_pipelines "$RESOURCES_PATH"
harn_bundle_assert_shipped_pipelines "$RESOURCES_PATH" "$APP_BIN/harn"
echo "  asserted burin_BurinCore.bundle/pipelines ships source plus artifacts bin/harn reads"

# A stable dev code identity keeps Keychain "Always Allow" across rebuilds.
# A local certificate is optional; fresh ad-hoc signing still makes the final
# bundle runnable after executable and bundle mutations, including in CI.
"${ROOT_DIR}/scripts/sign-dev-binaries.sh" --app-bundle "$APP_PATH" --best-effort

echo "App bundle created at: $APP_PATH"
echo "To run: open '$APP_PATH'"
