// Project the same manifest sections into the catalog overlay and runtime.
export function manifestCapabilities(manifest: string, standalone = false): string {
  const output: string[] = []
  let copying = false
  let found = false
  for (const line of manifest.split(/\r?\n/)) {
    const header = line.match(/^\s*(\[\[?)(capabilities\..+?)(\]\]?)\s*$/)
    if (header) {
      output.push(standalone ? `${header[1]}${header[2].slice("capabilities.".length)}${header[3]}` : line)
      copying = true
      found = true
      continue
    }
    if (/^\s*\[/.test(line)) copying = false
    if (copying) output.push(line)
  }
  if (!found) throw new Error("harn.toml does not contain any [capabilities] provider rules")
  return `${output.join("\n").trimEnd()}\n`
}

const runtimeMarker = "# BEGIN GENERATED CAPABILITIES: harn.toml, scripts/generate-model-catalog.ts"

export function runtimeManifestWithCapabilities(manifest: string, runtime: string): string {
  const boundary = runtime.indexOf(runtimeMarker)
  const template = boundary < 0 ? runtime : runtime.slice(0, boundary)
  return `${template.trimEnd()}\n\n${runtimeMarker}\n${manifestCapabilities(manifest)}`
}
