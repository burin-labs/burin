import { execFileSync } from "node:child_process";
import { readFileSync } from "node:fs";
import { matchesGlob } from "node:path";
import {isRecord} from "./gh.ts";

export const PLATFORMS = ["linux", "macos"] as const;
const REQUIRED_ROOTS = ["Sources/", "crates/"] as const;
export type Platform = (typeof PLATFORMS)[number];
export type PlatformSurface = Platform | "dual";

export interface PlatformSurfaceRule {
  id: string;
  platforms: Platform[];
  include: string[];
  exclude?: string[];
  excludeRules?: string[];
  macosPullRequestProof?: true | string[];
  macosReason?: string;
}

export interface PlatformSurfaceRegistry {
  version: 1;
  roots: string[];
  platforms: Platform[];
  rules: PlatformSurfaceRule[];
}

export function loadPlatformSurfaceRegistry(
  path = "spec/platform-surface.json",
): PlatformSurfaceRegistry {
  const value: unknown = JSON.parse(readFileSync(path, "utf8"));
  assertRegistryShape(value);
  return value;
}

export function classifyPlatformPath(
  path: string,
  registry: PlatformSurfaceRegistry,
): PlatformSurfaceRule | undefined {
  const matches = registry.rules.filter((rule) => ruleMatches(path, rule, registry));
  if (matches.length > 1) {
    throw new Error(`${path} matches multiple platform rules: ${matches.map((rule) => rule.id).join(", ")}`);
  }
  return matches[0];
}

export function requiresMacosPullRequestProof(
  paths: string[],
  registry: PlatformSurfaceRegistry,
): boolean {
  return paths.some((path) => {
    const owner = classifyPlatformPath(path, registry);
    return owner?.platforms.includes("macos") === true &&
      (owner.macosPullRequestProof === true ||
        (owner.macosPullRequestProof ?? []).some((pattern) => matchesGlob(path, pattern)));
  });
}

export function validatePlatformSurface(
  paths: string[],
  registry: PlatformSurfaceRegistry,
): Map<PlatformSurface, string[]> {
  assertRegistryShape(registry);
  const counts = new Map<PlatformSurface, string[]>(["linux", "macos", "dual"].map((platform) => [platform as PlatformSurface, []]));
  const matchedRules = new Set<string>();
  const unclassified: string[] = [];
  for (const path of paths) {
    if (!registry.roots.some((root) => path.startsWith(root))) continue;
    const rule = classifyPlatformPath(path, registry);
    if (!rule) unclassified.push(path);
    else {
      matchedRules.add(rule.id);
      const surface = rule.platforms.length === 2 ? "dual" : rule.platforms[0]!;
      counts.get(surface)?.push(path);
    }
  }
  if (unclassified.length > 0) {
    throw new Error(`Unclassified tracked paths (${unclassified.length}): ${unclassified.slice(0, 12).join(", ")}`);
  }
  const emptyRules = registry.rules.filter((rule) => !matchedRules.has(rule.id));
  if (emptyRules.length > 0) {
    throw new Error(`Platform rules matching no tracked file (${emptyRules.length}): ${emptyRules.map((rule) => rule.id).join(", ")}`);
  }
  assertMacosPullRequestProofScopes(paths, registry);
  return counts;
}

function assertMacosPullRequestProofScopes(paths: string[], registry: PlatformSurfaceRegistry): void {
  for (const rule of registry.rules) {
    if (rule.macosPullRequestProof === true) continue;
    for (const pattern of rule.macosPullRequestProof ?? []) {
      const matches = paths.filter((path) => matchesGlob(path, pattern));
      if (matches.length === 0) {
        throw new Error(`MacOS pull request proof path has no tracked matches: ${rule.id}: ${pattern}`);
      }
      const outside = matches.filter((path) => classifyPlatformPath(path, registry)?.id !== rule.id);
      if (outside.length > 0) {
        throw new Error(`MacOS pull request proof path escapes its owning rule ${rule.id}: ${outside.slice(0, 5).join(", ")}`);
      }
    }
  }
}

export function assertNoMacOnlyRustPathsInLinuxSurface(
  paths: string[],
  registry: PlatformSurfaceRegistry,
  readText: (path: string) => string,
): void {
  const macOnly = /target_os\s*=\s*"macos"|target_vendor\s*=\s*"apple"|macos_keychain|Security\.framework|sandbox-exec|Seatbelt/i;
  const offenders = paths.filter((path) => path.startsWith("crates/") && path.endsWith(".rs") &&
    classifyPlatformPath(path, registry)?.platforms.join(",") === "linux" && macOnly.test(readText(path)));
  if (offenders.length > 0) {
    throw new Error(`Linux-only Rust rules contain macOS-specific markers (${offenders.length}): ${offenders.slice(0, 12).join(", ")}`);
  }
}

/** Every local crate linked into the app must retain a macOS CI projection. */
export function assertMacosAppDependencyClosure(
  paths: string[],
  registry: PlatformSurfaceRegistry,
): number {
  const crates = JSON.parse(execFileSync("python3", ["scripts/ci/cargo-app-dependency-closure.py"], {
    encoding: "utf8",
  })) as unknown;
  if (!Array.isArray(crates) || crates.length === 0
    || !crates.every((crate): crate is string => typeof crate === "string" && crate.length > 0)) {
    throw new Error("Cargo app dependency helper returned an invalid crate list");
  }
  for (const crate of crates) {
    const prefix = `${crate.replaceAll("\\", "/")}/`;
    const owned = paths.filter((path) => path.startsWith(prefix));
    if (owned.length === 0) throw new Error(`App dependency ${prefix} has no tracked paths`);
    const missed = owned.filter((path) => !classifyPlatformPath(path, registry)?.platforms.includes("macos"));
    if (missed.length > 0) {
      throw new Error(`App dependency ${prefix} lacks macOS coverage: ${missed.slice(0, 5).join(", ")}`);
    }
    const unproved = owned.filter((path) => !requiresMacosPullRequestProof([path], registry));
    if (unproved.length > 0) {
      throw new Error(`App dependency ${prefix} lacks macOS pull request proof: ${unproved.slice(0, 5).join(", ")}`);
    }
  }
  return crates.length;
}

export function trackedPlatformPaths(): string[] {
  return execFileSync("git", ["ls-files", "-z", "--", "Sources/", "crates/"], {
    encoding: "utf8",
  })
    .split("\0")
    .filter(Boolean);
}

export function projectionRules(
  registry: PlatformSurfaceRegistry,
  platform: Platform,
): PlatformSurfaceRule[] {
  return registry.rules
    .filter((rule) => rule.platforms.includes(platform));
}

export function runPlatformSurfaceNegativeControls(): void {
  const base: PlatformSurfaceRegistry = {
    version: 1,
    roots: ["Sources/", "crates/"],
    platforms: [...PLATFORMS],
    rules: [{ id: "one", platforms: ["linux"], include: ["Sources/**"] }],
  };
  assertThrows(() => validatePlatformSurface(["Sources/new.swift"], { ...base, rules: [] }), "unclassified");
  assertThrows(
    () => classifyPlatformPath("Sources/new.swift", { ...base, rules: [...base.rules, { ...base.rules[0]!, id: "two" }] }),
    "multiple platform rules",
  );
  assertThrows(
    () => assertNoMacOnlyRustPathsInLinuxSurface(
      ["crates/burin-tui/future.rs"],
      { ...base, rules: [{ id: "linux", platforms: ["linux"], include: ["crates/**"] }] },
      () => '#[cfg(target_os = "macos")] fn mac_only() {}',
    ),
    "macOS-specific markers",
  );
  assertThrows(
    () => validatePlatformSurface(["Sources/new.swift"], { ...base, roots: ["Sources/"] }),
    "must cover Sources/ and crates/",
  );
}

function ruleMatches(path: string, rule: PlatformSurfaceRule, registry: PlatformSurfaceRegistry): boolean {
  return rule.include.some((pattern) => globMatches(path, pattern)) &&
    !(rule.exclude ?? []).some((pattern) => globMatches(path, pattern)) &&
    !(rule.excludeRules ?? []).some((id) => {
      const excluded = registry.rules.find((candidate) => candidate.id === id);
      if (!excluded) throw new Error(`Rule ${rule.id} excludes missing rule ${id}`);
      return excluded.include.some((pattern) => globMatches(path, pattern));
    });
}

function globMatches(path: string, pattern: string): boolean {
  return matchesGlob(path, pattern);
}

function assertRegistryShape(value: unknown): asserts value is PlatformSurfaceRegistry {
  if (!isRecord(value) || value.version !== 1 || !Array.isArray(value.roots) ||
      !Array.isArray(value.platforms) || !Array.isArray(value.rules)) {
    throw new Error("Invalid platform surface registry header");
  }
  const platforms = value.platforms as unknown[];
  const roots = value.roots as unknown[];
  if (roots.length !== REQUIRED_ROOTS.length ||
      REQUIRED_ROOTS.some((root) => !roots.includes(root))) {
    throw new Error("Platform surface registry roots must cover Sources/ and crates/");
  }
  if (platforms.length !== PLATFORMS.length ||
      PLATFORMS.some((platform) => !platforms.includes(platform))) {
    throw new Error("Platform surface registry must define linux and macos");
  }
  const ids = new Set<string>();
  for (const candidate of value.rules) {
    if (!isRecord(candidate) || typeof candidate.id !== "string" || ids.has(candidate.id) ||
        !Array.isArray(candidate.platforms) || candidate.platforms.length < 1 || candidate.platforms.length > 2 ||
        !candidate.platforms.every(isPlatform) || new Set(candidate.platforms).size !== candidate.platforms.length ||
        !Array.isArray(candidate.include) ||
        !candidate.include.every((item) => typeof item === "string") ||
        (candidate.exclude !== undefined && (!Array.isArray(candidate.exclude) || !candidate.exclude.every((item) => typeof item === "string"))) ||
        (candidate.excludeRules !== undefined && (!Array.isArray(candidate.excludeRules) || !candidate.excludeRules.every((item) => typeof item === "string")))) {
      throw new Error("Invalid or duplicate platform surface rule");
    }
    ids.add(candidate.id);
    if (candidate.platforms.includes("macos") && (typeof candidate.macosReason !== "string" || candidate.macosReason.trim() === "")) {
      throw new Error(`Rule ${candidate.id} must explain its macOS coverage`);
    }
    if (candidate.macosPullRequestProof !== undefined &&
        ((candidate.macosPullRequestProof !== true &&
        (!Array.isArray(candidate.macosPullRequestProof) ||
        !candidate.macosPullRequestProof.every((item) => typeof item === "string" && item.length > 0))) ||
        !candidate.platforms.includes("macos"))) {
      throw new Error(`Rule ${candidate.id} has invalid macOS pull request proof paths`);
    }
  }
  for (const candidate of value.rules) {
    for (const excludedId of candidate.excludeRules ?? []) {
      if (excludedId === candidate.id || !ids.has(excludedId)) {
        throw new Error(`Rule ${candidate.id} excludes invalid rule ${excludedId}`);
      }
    }
  }
}

function isPlatform(value: unknown): value is Platform {
  return typeof value === "string" && PLATFORMS.includes(value as Platform);
}

function assertThrows(action: () => unknown, expected: string): void {
  try {
    action();
  } catch (error) {
    if (error instanceof Error && error.message.toLowerCase().includes(expected.toLowerCase())) return;
    throw error;
  }
  throw new Error(`Negative control did not fail with ${expected}`);
}
