#!/usr/bin/env -S node --experimental-strip-types --no-warnings

// The Harn source census verdict rule.
//
// Driven by fixtures rather than a real build: Cargo is what learns which
// packages resolved, but it is not needed to decide whether what resolved is
// coherent, and a rule only a full build can exercise is a rule nobody runs.

import assert from "node:assert/strict"

import {
  auditHarnSources,
  formatHarnSourceCensus,
  type HarnPackage,
} from "../lib/harn-source-census.ts"

function gitPackage(name: string, locator: string): HarnPackage {
  return { name, version: "0.10.132", origin: "git", locator }
}

function pathPackage(name: string, locator: string): HarnPackage {
  return { name, version: "0.10.133-dev", origin: "path", locator }
}

function run(label: string, body: () => void): void {
  body()
  console.log(`  ok  ${label}`)
}

console.log("test-harn-source-census")

// The shipped graph: every crate, the provider catalog included, on one tag.
run("every Harn package on the runtime tag is coherent", () => {
  const census = auditHarnSources([
    gitPackage("harn-vm", "tag=v0.10.132"),
    gitPackage("harn-stdlib", "tag=v0.10.132"),
    gitPackage("harn-provider-catalog", "tag=v0.10.132"),
    gitPackage("harn-clock", "tag=v0.10.132"),
  ])

  assert.equal(census.coherent, true)
  assert.deepEqual(census.drift, [])
  assert.equal(census.runtime?.locator, "tag=v0.10.132")
  assert.equal(census.sources.length, 1)
})

// The defect this instrument exists for: a build that moves the catalog and
// leaves the runtime on the tag contains two Harns while its stamp names one.
run("a source root that moved only the catalog is drift, and is named", () => {
  const root = "/checkouts/harn"
  const census = auditHarnSources([
    gitPackage("harn-vm", "tag=v0.10.132"),
    gitPackage("harn-stdlib", "tag=v0.10.132"),
    pathPackage("harn-provider-catalog", root),
    pathPackage("harn-clock", root),
  ])

  assert.equal(census.coherent, false)
  assert.equal(census.drift.length, 1)
  assert.equal(census.drift[0].locator, root)
  // Naming the packages is the requirement. A count sends the reader back to
  // Cargo; the names say which half of the build moved.
  assert.deepEqual(census.drift[0].packages, ["harn-clock", "harn-provider-catalog"])
  assert.match(formatHarnSourceCensus(census), /UNDECLARED/)
})

// The catalog reader lagging the runtime on a second git revision is the
// graph that refused the artifact its own `harn` binary wrote (#8902). It was
// once a declared exception; it is drift.
run("the catalog on its own git revision beside the runtime is drift", () => {
  const leaf = "rev=fa973458367acbc5bacaf2664c9c24cd4d11cbd1"
  const census = auditHarnSources([
    gitPackage("harn-vm", "tag=v0.10.132"),
    gitPackage("harn-provider-catalog", leaf),
    gitPackage("harn-clock", leaf),
  ])

  assert.equal(census.coherent, false)
  assert.equal(census.drift.length, 1)
  assert.equal(census.drift[0].locator, leaf)
  assert.deepEqual(census.drift[0].packages, ["harn-clock", "harn-provider-catalog"])
})

// The whole point of a repin: every crate on the candidate commit, nothing
// left behind, and the census says so rather than staying silent.
run("a fully repinned graph on one commit is coherent", () => {
  const commit = "rev=b02435e61bcda15973a2c7723aa44219255e4133"
  const census = auditHarnSources(
    ["harn-vm", "harn-stdlib", "harn-provider-catalog", "harn-clock"].map((name) =>
      gitPackage(name, commit),
    ),
  )

  assert.equal(census.coherent, true)
  assert.equal(census.sources.length, 1)
  assert.equal(census.runtime?.locator, commit)
})

// No runtime is the case where a reader most needs to be stopped, and the one
// a "single source" rule would miss.
run("a graph with no runtime at all is drift, not a clean census", () => {
  const census = auditHarnSources([gitPackage("harn-stdlib", "tag=v0.10.132")])

  assert.equal(census.coherent, false)
  assert.equal(census.runtime, null)
  assert.match(census.drift.map((entry) => entry.reason).join(" "), /exactly one harn-vm/)
})

// A measured zero is not the same as measuring nothing. If the pin format
// changes and the census stops seeing Harn, it must fail rather than report a
// graph with no disagreements in it.
run("measuring no Harn at all throws instead of reading as coherent", () => {
  assert.throws(() => auditHarnSources([]), /measured nothing/)
})

console.log("test-harn-source-census: OK")
