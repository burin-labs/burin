import { createHash } from "node:crypto"
import { readFileSync, writeFileSync } from "node:fs"
import { spawnSync } from "node:child_process"
import { fileURLToPath } from "node:url"
import path from "node:path"

const root = fileURLToPath(new URL("../", import.meta.url))
const read = (name) => readFileSync(path.join(root, name))
const write = (name, data) => writeFileSync(path.join(root, name), data)
const hash = (name) => createHash("sha256").update(read(name)).digest("hex")
const source = "Sources/BurinApp/Resources/AppIcon.png"
const small = "brand/icon-small.svg"
const icns = "Sources/BurinApp/Resources/AppIcon.icns"
const catalog = "Sources/BurinApp/Assets.xcassets/AppIcon.appiconset"
const sizes = [16, 32, 64, 128, 256, 512, 1024]
const nativeFiles = [icns, ...sizes.map((size) => `${catalog}/icon_${size}x${size}.png`)]
const inputs = [source, small, "scripts/build-icon.swift", "scripts/generate-brand-assets.mjs"]
const receiptPath = "brand/generated.json"
const check = process.argv.includes("--check")

if (!check) {
  if (process.platform !== "darwin") throw new Error("Generate brand images on macOS (AppKit and iconutil).")
  const result = spawnSync("swift", ["scripts/build-icon.swift", source, small, icns, catalog], {
    cwd: root,
    stdio: "inherit",
  })
  if (result.error) throw result.error
  if (result.status !== 0) throw new Error(`Icon generation failed: ${result.status}`)
}

const png = read(`${catalog}/icon_128x128.png`)
const image = `<image width="128" height="128" href="data:image/png;base64,${png.toString("base64")}"/>`
const icon = `<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 128 128">${image}</svg>\n`
const logo = `<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 300 80">
  <g transform="translate(4 8) scale(.5)">${image}</g>
  <defs><linearGradient id="wordmark"><stop stop-color="#7B68EE"/><stop offset="1" stop-color="#8B5CF6"/></linearGradient></defs>
  <text x="80" y="55" font-family="Manrope, Inter, Helvetica Neue, sans-serif" font-size="46" font-weight="600" letter-spacing="-.5" fill="url(#wordmark)">burin</text>
</svg>\n`
const projections = new Map([
  ["site/public/icon.png", png],
  ["site/public/icon.svg", Buffer.from(icon)],
  ["site/public/logo.svg", Buffer.from(logo)],
  ["site/public/favicon.svg", read(small)],
  ["site/public/favicon-16.png", read(`${catalog}/icon_16x16.png`)],
  ["scripts/harness-debugger.mcp.icon.svg", Buffer.from(icon)],
])

const receipt = () => ({
  inputs: Object.fromEntries(inputs.map((name) => [name, hash(name)])),
  native: Object.fromEntries(nativeFiles.map((name) => [name, hash(name)])),
})

if (check) {
  const failures = []
  const recorded = JSON.parse(read(receiptPath).toString())
  const current = receipt()
  for (const group of ["inputs", "native"]) {
    for (const [name, digest] of Object.entries(current[group])) {
      if (recorded[group]?.[name] !== digest) failures.push(name)
    }
  }
  for (const [name, expected] of projections) {
    if (!read(name).equals(expected)) failures.push(name)
  }
  if (failures.length) throw new Error(`Stale brand assets: ${failures.join(", ")}. Run node scripts/generate-brand-assets.mjs on macOS.`)
  console.log(`Brand assets: ${nativeFiles.length + projections.size} projections current; 0 stale.`)
} else {
  for (const [name, data] of projections) write(name, data)
  write(receiptPath, `${JSON.stringify(receipt(), null, 2)}\n`)
  console.log(`Generated ${nativeFiles.length + projections.size} brand projections.`)
}
