import { readFileSync } from "node:fs";
import {
  assertMacosAppDependencyClosure,
  assertNoMacOnlyRustPathsInLinuxSurface,
  loadPlatformSurfaceRegistry,
  runPlatformSurfaceNegativeControls,
  trackedPlatformPaths,
  validatePlatformSurface,
} from "./lib/platform-surface.ts";

const registry = loadPlatformSurfaceRegistry();
runPlatformSurfaceNegativeControls();
const files = trackedPlatformPaths();
const counts = validatePlatformSurface(files, registry);
assertNoMacOnlyRustPathsInLinuxSurface(files, registry, (path) => readFileSync(path, "utf8"));
const appCrates = assertMacosAppDependencyClosure(files, registry);
const total = [...counts.values()].reduce((sum, paths) => sum + paths.length, 0);
if (total === 0) throw new Error("Platform surface census found no tracked Sources/ or crates/ files");

console.log(`Platform surface census: ${total} tracked files`);
console.log(`  Rust app dependency crates with macOS coverage: ${appCrates}`);
for (const [platform, paths] of counts) {
  console.log(`  ${platform}: ${paths.length}`);
}
for (const [label, prefix] of [
  ["Sources", "Sources/"],
  ["Core Resources", "Sources/BurinCore/Resources/"],
  ["crates", "crates/"],
  ["Rust TUI", "crates/burin-tui/"],
] as const) {
  const detail = [...counts].map(([platform, paths]) =>
    `${platform}=${paths.filter((path) => path.startsWith(prefix)).length}`,
  ).join(" ");
  console.log(`  ${label}: ${detail}`);
}
console.log("Negative controls: missing rule, overlapping rules, macOS code marked Linux-only, and omitted root rejected");
