# Brand asset reference

The approved full-size artwork is
`Sources/BurinApp/Resources/AppIcon.png`. It retains the dark tile with
transparent outer corners. `icon-small.svg` is the optically simplified 16 px
version: fewer shaded surfaces and a stronger silhouette at favicon size.

`node scripts/generate-brand-assets.mjs` on macOS generates the native icon
catalog and ICNS, website icon and wordmark, favicon, debugger icon, and the
server sign-in mark. `node scripts/generate-brand-assets.mjs --check` checks
their source identity and projections on every platform. `generated.json`
records the native renderer's inputs and outputs; it is not a visual test.

The website header and construction page share `site/public/icon.png`.
The native welcome and About screens use the app icon catalog. Linux desktop
packaging uses the square PNG icon rather than the horizontal wordmark.

GitHub organization and Burin GitHub App avatars are uploaded separately from
`Sources/BurinApp/Assets.xcassets/AppIcon.appiconset/icon_512x512.png`.
These service settings are not changed by repository code generation.
