import { createHash } from "node:crypto"
import { readFileSync } from "node:fs"

const catalog = JSON.parse(readFileSync(process.argv[3], "utf8"))
const credentials = new Set(catalog.providers.flatMap((provider) => provider.auth?.env || []))
let inherited
try {
  inherited = JSON.parse(process.argv[2] || "{}")
} catch {
  throw new Error("dotenv origin handoff is invalid")
}
if (
  inherited === null ||
  Array.isArray(inherited) ||
  typeof inherited !== "object" ||
  Object.values(inherited).some(
    (value) => typeof value !== "string" || !/^[0-9a-f]{64}$/.test(value),
  )
) {
  throw new Error("dotenv origin handoff is invalid")
}
const previous = Object.fromEntries(
  Object.entries(inherited).filter(([name]) => credentials.has(name)),
)
const fields = readFileSync(0, "utf8").split("\0")
if (fields.pop() !== "" || fields.length % 2 !== 0) {
  throw new Error("dotenv origin handoff is incomplete")
}
for (let i = 0; i < fields.length; i += 2) {
  const [name, value] = fields.slice(i, i + 2)
  if (!/^[A-Za-z_][A-Za-z0-9_]*$/.test(name)) {
    throw new Error("dotenv origin has an invalid environment name")
  }
  if (credentials.has(name)) {
    previous[name] = createHash("sha256").update(value.trim()).digest("hex")
  }
}
process.stdout.write(JSON.stringify(previous))
