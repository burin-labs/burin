export interface AutoSection {
  marker: string
  lines: string[]
}

export function applyAutoSections(doc: string, sections: AutoSection[]): string {
  let out = doc
  for (const section of sections) {
    const startTag = `<!-- AUTO-GENERATED:${section.marker} START -->`
    const endTag = `<!-- AUTO-GENERATED:${section.marker} END -->`
    const startIdx = out.indexOf(startTag)
    const endIdx = out.indexOf(endTag)
    if (startIdx < 0 || endIdx < 0 || endIdx <= startIdx) {
      throw new Error(`AUTO-GENERATED markers for "${section.marker}" missing or out of order`)
    }
    const before = out.slice(0, startIdx + startTag.length)
    const after = out.slice(endIdx)
    out = `${before}\n${section.lines.join("\n")}\n${after}`
  }
  return out
}

// Escape characters that confuse markdown table parsing or markdownlint:
// pipes close the cell, and angle brackets can look like HTML elements.
export function escapeMarkdownCell(text: string): string {
  return text.replace(/\|/g, "\\|").replace(/<([a-zA-Z][^>]*)>/g, "\\<$1\\>")
}
