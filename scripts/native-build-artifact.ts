#!/usr/bin/env node
// Bind native build retention to reached gates and immutable producer inputs.
import { createHash } from "node:crypto";
import { execFileSync } from "node:child_process";
import { readFileSync, realpathSync, writeFileSync } from "node:fs";
import { dirname, isAbsolute, join, relative, resolve } from "node:path";

const GATES = ["full", "app", "app-tests", "integration"] as const;
type Gate = typeof GATES[number];
interface NativeReceipt {
  schemaVersion: 1;
  source: { head: string; tree: string };
  toolchainKey: string;
  expiresAt: string;
  gates: Record<Gate, { selected: boolean; outcome: "success" | "skipped" }>;
  producer: { runId: string; attempt: string; job: string };
  artifacts: Record<string, { path: string; sha256: string }>;
}
function sha256(file: string): string {
  return createHash("sha256").update(readFileSync(file)).digest("hex");
}
function option(name: string): string {
  const at = process.argv.indexOf(name);
  const value = at < 0 ? "" : process.argv[at + 1];
  if (!value) throw new Error(`${name} is required`);
  return value;
}
function source(repository: string): NativeReceipt["source"] {
  const git = (...args: string[]): string => execFileSync("git", ["-C", repository, ...args], { encoding: "utf8" }).trim();
  if (git("status", "--porcelain") !== "") throw new Error("native acceptance requires a clean producing checkout");
  return { head: git("rev-parse", "HEAD"), tree: git("rev-parse", "HEAD^{tree}") };
}
function artifactPath(build: string, file: string): string {
  const path = relative(realpathSync(build), realpathSync(file));
  if (!path || path.startsWith("../") || isAbsolute(path)) throw new Error(`artifact is outside the retained build: ${file}`);
  return path;
}
function seal(repository: string, build: string, key: string, receiptFile: string): void {
  const producerFile = option("--producer");
  const producer = JSON.parse(readFileSync(producerFile, "utf8"));
  const current = source(repository);
  if (producer.schemaVersion !== 1 || producer.eligibleForSourceReuse !== true || producer.gate?.passed !== true || producer.gate.executed < 5 || !Array.isArray(producer.gate.failing) || producer.gate.failing.length !== 0 || producer.source?.head !== current.head || producer.source?.tree !== current.tree || producer.source.clean !== true) {
    throw new Error("producer did not qualify this clean source with five reached stages and no failures");
  }
  const provenance = { runId: process.env.GITHUB_RUN_ID ?? "", attempt: process.env.GITHUB_RUN_ATTEMPT ?? "", job: process.env.GITHUB_JOB ?? "" };
  if (Object.entries(provenance).some(([name, value]) => !value || producer.producer?.[name] !== value)) throw new Error("native gates and gauntlet must belong to the same run, attempt and job");
  const gates = {} as NativeReceipt["gates"];
  for (const gate of GATES) {
    const prefix = gate.toUpperCase().replaceAll("-", "_");
    const selected = process.env[`NATIVE_${prefix}_SELECTED`];
    const outcome = process.env[`NATIVE_${prefix}_OUTCOME`];
    if (selected !== "true" && selected !== "false") throw new Error(`${gate} selection is unmeasured`);
    if (outcome !== (selected === "true" ? "success" : "skipped")) throw new Error(`${gate} selected=${selected} did not complete its required outcome (${outcome || "unreported"})`);
    gates[gate] = { selected: selected === "true", outcome: outcome as "success" | "skipped" };
  }
  if (!gates.full.selected) throw new Error("native gauntlet acceptance requires the full Swift gate");
  const artifacts: NativeReceipt["artifacts"] = {};
  function add(name: string, file: string, expected?: string): void {
    const path = artifactPath(build, file);
    const digest = sha256(file);
    if (expected !== undefined && expected !== digest) throw new Error(`${name} changed after its producing gauntlet`);
    artifacts[name] = { path, sha256: digest };
  }
  add("producer", producerFile);
  add("report", producer.reportPath, producer.reportSha256);
  add("gauntlet", producer.gauntletPath, producer.gauntletSha256);
  add("harn", producer.runtime.measuredPath, producer.runtime.measuredSha256);
  add("swiftTests", join(build, "test-results.xml"));
  if (gates.app.selected) add("burin", join(dirname(producer.gauntletPath), "burin"));
  if (gates.integration.selected) add("integrationTests", join(build, "integration-test-results.xml"));
  const receipt: NativeReceipt = { schemaVersion: 1, source: current, toolchainKey: key, expiresAt: new Date(Date.now() + 7 * 24 * 60 * 60 * 1000).toISOString(), gates, producer: provenance, artifacts };
  if (JSON.stringify(source(repository)) !== JSON.stringify(current)) throw new Error("source changed while sealing native artifacts");
  writeFileSync(receiptFile, `${JSON.stringify(receipt, null, 2)}\n`);
}
function verify(repository: string, build: string, key: string, receiptFile: string): void {
  const receipt = JSON.parse(readFileSync(receiptFile, "utf8")) as NativeReceipt;
  const current = source(repository);
  if (receipt.schemaVersion !== 1 || receipt.source?.tree !== current.tree || receipt.toolchainKey !== key) throw new Error("native snapshot source or toolchain does not match this consumer");
  if (!Number.isFinite(Date.parse(receipt.expiresAt)) || Date.parse(receipt.expiresAt) <= Date.now()) throw new Error("native snapshot retention has expired");
  for (const gate of GATES) {
    const result = receipt.gates?.[gate];
    if (typeof result?.selected !== "boolean" || result.outcome !== (result.selected ? "success" : "skipped")) throw new Error(`${gate} has no measured qualifying outcome`);
    if (process.env[`NATIVE_REQUIRE_${gate.toUpperCase().replaceAll("-", "_")}`] === "true" && !result.selected) throw new Error(`${gate} was not reached by this producer`);
  }
  if (!receipt.gates.full.selected) throw new Error("full Swift gate was not reached by this producer");
  const required = ["producer", "report", "gauntlet", "harn", "swiftTests", ...(receipt.gates.app.selected ? ["burin"] : []), ...(receipt.gates.integration.selected ? ["integrationTests"] : [])];
  for (const name of required) {
    const artifact = receipt.artifacts?.[name];
    if (!artifact || !/^[a-f0-9]{64}$/.test(artifact.sha256)) throw new Error(`${name} identity is unreported`);
    if (typeof artifact.path !== "string" || isAbsolute(artifact.path)) throw new Error(`${name} has an invalid artifact path`);
    const file = join(build, artifact.path);
    artifactPath(build, file);
    if (sha256(file) !== artifact.sha256) throw new Error(`${name} bytes differ from their qualified producer`);
  }
  if (sha256(join(repository, "Sources/BurinCore/Resources/bin/harn")) !== receipt.artifacts.harn.sha256) throw new Error("native snapshot runtime differs from the consumer's current bundle");
  console.log(`Native acceptance artifact verified: ${current.head}, ${required.length} measured artifacts, 0 failures`);
}
try {
  if (process.argv[2] === "expired") {
    const receipt = JSON.parse(readFileSync(option("--receipt"), "utf8"));
    const expiry = Date.parse(receipt.expiresAt);
    if (receipt.schemaVersion !== 1 || !Number.isFinite(expiry)) throw new Error("retention deadline is unmeasured");
    process.exit(expiry <= Date.now() ? 0 : 1);
  }
  const repository = option("--repository");
  const build = option("--build");
  const key = option("--toolchain-key");
  const receipt = option("--receipt");
  if (process.argv[2] === "seal") seal(repository, build, key, receipt);
  else if (process.argv[2] === "verify") verify(repository, build, key, receipt);
  else throw new Error("expected seal or verify");
} catch (error) {
  console.error(`Native acceptance artifact refused: ${(error as Error).message}`);
  process.exitCode = 1;
}
