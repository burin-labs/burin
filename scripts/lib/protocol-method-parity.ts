type Families = Map<string, Set<string>>

function methodValue(literal: string): string {
  const value: unknown = JSON.parse(literal)
  if (typeof value !== "string" || value.length === 0) {
    throw new Error("Empty or malformed generated ACP method")
  }
  return value
}

function addFamily(families: Families, name: string, methods: string[], language: string): void {
  if (families.has(name)) throw new Error(`${language}: duplicate ACP method family ${name}`)
  if (methods.length === 0) throw new Error(`${language}: empty ACP method family ${name}`)
  const values = new Set(methods)
  if (values.size !== methods.length) throw new Error(`${language}: duplicate method in ${name}`)
  families.set(name, values)
}

function swiftFamilies(source: string): Families {
  const families: Families = new Map()
  // Read case declarations, including deprecated cases, rather than the
  // separately emitted allCases projection. Generated enums close at column 0.
  for (const match of source.matchAll(
    /^public enum HarnACP(\w+)Method\b[^\n]*\{\n([\s\S]*?)^\}/gm,
  )) {
    const family = match[1].replace(/([a-z0-9])([A-Z])/g, "$1_$2").toUpperCase()
    const methods = [
      ...match[2].matchAll(/^\s+case (?:\w+|`[^`]+`) = ("(?:[^"\\]|\\.)*")\s*$/gm),
    ].map((entry) => methodValue(entry[1]))
    addFamily(families, family, methods, "Swift")
  }
  if (families.size === 0) throw new Error("Swift: no generated ACP method families found")
  return families
}

function rustFamilies(source: string): Families {
  const families: Families = new Map()
  for (const match of source.matchAll(
    /pub const ACP_(\w+)_METHODS: &\[&str\] = &\[([\s\S]*?)\];/g,
  )) {
    const literals = [...match[2].matchAll(/"(?:[^"\\]|\\.)*"/g)]
    const residue = match[2].replace(/"(?:[^"\\]|\\.)*"/g, "").replace(/[\s,]/g, "")
    if (residue) throw new Error(`Rust: unsupported method table ${match[1]}`)
    addFamily(
      families,
      match[1],
      literals.map((entry) => methodValue(entry[0])),
      "Rust",
    )
  }
  if (families.size === 0) throw new Error("Rust: no generated ACP method families found")
  return families
}

/** Compare the two full ACP vocabularies before any downloaded projection is written. */
export function assertProtocolMethodParity(
  swift: string,
  rust: string,
): { family: string; methods: number }[] {
  const left = swiftFamilies(swift)
  const right = rustFamilies(rust)
  const census: { family: string; methods: number }[] = []
  for (const family of new Set([...left.keys(), ...right.keys()])) {
    const swiftMethods = left.get(family) ?? new Set<string>()
    const rustMethods = right.get(family) ?? new Set<string>()
    const missingSwift = [...rustMethods].filter((method) => !swiftMethods.has(method))
    const missingRust = [...swiftMethods].filter((method) => !rustMethods.has(method))
    if (missingSwift.length || missingRust.length) {
      throw new Error(
        `${family}: Swift ${swiftMethods.size}, Rust ${rustMethods.size}; ` +
          `Swift missing ${JSON.stringify(missingSwift)}; Rust missing ${JSON.stringify(missingRust)}`,
      )
    }
    census.push({ family, methods: swiftMethods.size })
  }
  return census
}
