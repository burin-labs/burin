import assert from "node:assert/strict"

import { parseDecls } from "../generate-crystallization-bundle-swift.ts"

const source = (attribute: string) => `#[derive(Serialize, Deserialize)]
pub struct BundleGenerator {
    ${attribute}
    pub version: String,
}
`

const plain = parseDecls(source(""), "fixture")
const contextual = parseDecls(source("#[schemars(transform = super::schema::omit_contextual_default)]"), "fixture")
assert.deepEqual(contextual, plain)
assert.deepEqual(parseDecls(source("#[schemars(with = \"String\")]"), "fixture"), plain)
assert.throws(
  () => parseDecls(source("#[unknown(attribute)]"), "fixture"),
  /unsupported attribute/,
)
