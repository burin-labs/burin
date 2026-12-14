import assert from "node:assert/strict";
import { createHash } from "node:crypto";
import { spawnSync } from "node:child_process";
import { chmod, copyFile, mkdir, mkdtemp, readFile, rm, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { decodePolicy, measureEvents, provision } from "../compiler-cache.ts";

const temporary = await mkdtemp(join(tmpdir(), "burin-compiler-cache-"));
const hash = (data: Uint8Array | string) => createHash("sha256").update(data).digest("hex");
try {
  const source = join(temporary, "source");
  await mkdir(source);
  // The installed wrapper must preserve compiler argv, stdout and status.
  const binary = '#!/usr/bin/env bash\nexec "$@"\n';
  await writeFile(join(source, "kache"), binary);
  await chmod(join(source, "kache"), 0o755);
  const archivePath = join(temporary, "archive.tar.gz");
  assert.equal(spawnSync("tar", ["-czf", archivePath, "-C", source, "kache"]).status, 0);
  const archive = await readFile(archivePath);
  const pin = { asset: "kache-fixture.tar.gz", archiveSha256: hash(archive), binarySha256: hash(binary) };
  const policy = decodePolicy({ schemaVersion: 1, version: "1.1.1", maxBytes: 30 * 1024 ** 3, platforms: { "linux-x64": pin } });
  let downloads = 0;
  const options = { root: join(temporary, "cache with ' quote"), platform: "linux-x64", download: async () => { downloads++; return archive; } };
  const receipt = await provision(policy, options);
  assert.equal(receipt.state, "ready");
  assert.equal(downloads, 1);
  const nextVersion = await provision({ ...policy, version: "1.2.2" }, { ...options, download: async () => archive });
  assert.notEqual(nextVersion.store, receipt.store, "different cache versions must not share a mutable index");
  const compiler = join(temporary, "compiler");
  await writeFile(compiler, '#!/usr/bin/env bash\nprintf "%s\\n" "$1"\nexit 7\n');
  await chmod(compiler, 0o755);
  const result = spawnSync(receipt.wrapper!, [compiler, "an argument with spaces"], { encoding: "utf8" });
  assert.equal(result.status, 7);
  assert.equal(result.stdout, "an argument with spaces\n");
  await provision(policy, options);
  assert.equal(downloads, 1, "verified installed executable must not redownload");
  const installed = join(options.root, "bin/1.1.1/linux-x64/kache");
  await writeFile(installed, "corrupt");
  await provision(policy, options);
  assert.equal(downloads, 2, "damaged executable must be replaced from the verified release");
  assert.equal(await readFile(installed, "utf8"), binary);
  const blockedRoot = join(temporary, "blocked-root");
  await writeFile(blockedRoot, "not a directory");
  const storageFailure = await provision(policy, { ...options, root: blockedRoot });
  assert.equal(storageFailure.state, "unavailable");
  assert.equal(storageFailure.wrapper, null);
  assert.match(storageFailure.reason!, /storage unavailable/);
  await rm(receipt.configuration!);
  await mkdir(receipt.configuration!);
  const configurationFailure = await provision(policy, options);
  assert.equal(configurationFailure.state, "unavailable");
  assert.equal(configurationFailure.wrapper, null);
  assert.match(configurationFailure.reason!, /storage unavailable/);

  const bad = { ...policy, platforms: { "linux-x64": { ...pin, archiveSha256: "0".repeat(64) } } };
  const refused = join(temporary, "digest-refusal");
  await assert.rejects(provision(bad, { ...options, root: refused }), /pinned digest/);
  await assert.rejects(readFile(join(refused, "bin/1.1.1/linux-x64/kache")));
  const badBinary = { ...policy, platforms: { "linux-x64": { ...pin, binarySha256: "0".repeat(64) } } };
  await assert.rejects(provision(badBinary, { ...options, root: join(temporary, "binary-refusal") }), /pinned digest/);
  const unavailable = await provision(policy, { ...options, root: join(temporary, "offline"), download: async () => { throw new Error("offline"); } });
  assert.equal(unavailable.state, "unavailable");
  assert.equal(unavailable.wrapper, null);
  assert.equal((await provision(policy, { ...options, platform: "win32-x64" })).state, "unavailable");
  assert.throws(() => decodePolicy({ ...policy, maxBytes: 100 * 1024 ** 3 }), /ceiling/);
  assert.throws(() => decodePolicy({ ...policy, platforms: {} }), /empty/);

  const events = { schema_version: 1, success: true, all_events: [
    { result: "local_hit", start_unix_ms: 12, end_unix_ms: 13 },
    { result: "miss", start_unix_ms: 14, end_unix_ms: 15 },
    { result: "compiler_error", start_unix_ms: 16, end_unix_ms: 17 },
    { result: "local_hit", start_unix_ms: 1, end_unix_ms: 2 },
    { result: "future-result", start_unix_ms: 18, end_unix_ms: 19 },
  ] };
  assert.deepEqual(measureEvents(events, 10, 20), { eventCount: 4, hits: 1, misses: 1, hitRatePercent: 50, errors: 1, other: 0, unknownResults: ["future-result"] });
  const dup = measureEvents({ schema_version: 1, success: true, all_events: [
    ...Array.from({ length: 2291 }, () => ({ result: "miss", start_unix_ms: 11, end_unix_ms: 12 })),
    { result: "dup", start_unix_ms: 13, end_unix_ms: 14 },
  ] }, 10, 20);
  assert.deepEqual(dup, { eventCount: 2292, hits: 0, misses: 2292, hitRatePercent: 0, errors: 0, other: 0, unknownResults: [] });
  assert.deepEqual(measureEvents({ schema_version: 1, success: true, all_events: [{ result: "zzz", start_unix_ms: 11, end_unix_ms: 12 }] }, 10, 20).unknownResults, ["zzz"]);
  assert.equal(measureEvents(events, 20, 30).eventCount, 0);
  assert.equal(measureEvents(events, 20, 30).hitRatePercent, null);
  assert.throws(() => measureEvents({ success: true }, 10, 20), /Unmeasured/);
  assert.throws(() => measureEvents({ ...events, success: false }, 10, 20), /Unmeasured/);

  // Exercise the actual report CLI: missing telemetry must replace the prior
  // measured receipt, retaining the failing Cargo status instead of stale green.
  const fixture = join(temporary, "report-repository");
  await mkdir(join(fixture, "scripts"), { recursive: true });
  await mkdir(join(fixture, "spec"));
  await mkdir(join(fixture, ".codex/build-cache"), { recursive: true });
  await copyFile(new URL("../compiler-cache.ts", import.meta.url), join(fixture, "scripts/compiler-cache.ts"));
  await writeFile(join(fixture, "spec/compiler-cache.json"), JSON.stringify(policy));
  const reportPath = join(fixture, ".codex/build-cache/last-rust-command.json");
  await writeFile(reportPath, JSON.stringify({ state: "measured", errors: 0 }));
  const missing = spawnSync(process.execPath, ["--experimental-strip-types", "--no-warnings", join(fixture, "scripts/compiler-cache.ts"), "report", fixture, "10", "101"], {
    env: { ...process.env, BURIN_COMPILER_CACHE_ROOT: join(temporary, "absent-runtime") }, encoding: "utf8",
  });
  assert.equal(missing.status, 1);
  const unmeasured = JSON.parse(await readFile(reportPath, "utf8"));
  assert.equal(unmeasured.state, "unmeasured");
  assert.equal(unmeasured.cargoExitCode, 101);
  assert.equal(unmeasured.hits, undefined);
  const reportingRoot = join(temporary, "reporting-cache");
  const reportingBinary = join(reportingRoot, "bin", policy.version, `${process.platform}-${process.arch}`, "kache");
  await mkdir(join(reportingBinary, ".."), { recursive: true });
  await writeFile(reportingBinary, `#!/usr/bin/env node\nconsole.log(${JSON.stringify(JSON.stringify(events))});\n`);
  await chmod(reportingBinary, 0o755);
  const measured = spawnSync(process.execPath, ["--experimental-strip-types", "--no-warnings", join(fixture, "scripts/compiler-cache.ts"), "report", fixture, "10", "0"], {
    env: { ...process.env, BURIN_COMPILER_CACHE_ROOT: reportingRoot }, encoding: "utf8",
  });
  assert.equal(measured.status, 0, measured.stderr);
  assert.equal(JSON.parse(await readFile(reportPath, "utf8")).eventCount, 4);
  assert.equal(measured.stdout, "", "cache diagnostics must not corrupt Cargo's JSON artifact stream");
  assert.match(measured.stderr, /1 hits, 1 misses, 1 errors/);
  // Operational failures are optional on the actual setup path. The native
  // pin ensures this reaches the failing storage operation, not an OS skip.
  if (["darwin", "linux"].includes(process.platform)) {
    await writeFile(join(fixture, "spec/compiler-cache.json"), JSON.stringify({ ...policy, platforms: { ...policy.platforms, [`${process.platform}-${process.arch}`]: pin } }));
    const state = join(fixture, ".codex/dev-setup");
    const setup = spawnSync(process.execPath, ["--experimental-strip-types", "--no-warnings", join(fixture, "scripts/compiler-cache.ts"), "setup"], {
      env: { ...process.env, BURIN_COMPILER_CACHE_ROOT: blockedRoot, BURIN_CODEX_SETUP_STATE_DIR: state }, encoding: "utf8",
    });
    assert.equal(setup.status, 0, setup.stderr);
    assert.match(setup.stdout, /storage unavailable/);
    assert.equal(JSON.parse(await readFile(join(state, "compiler-cache.receipt.json"), "utf8")).state, "unavailable");
    const unrecorded = spawnSync(process.execPath, ["--experimental-strip-types", "--no-warnings", join(fixture, "scripts/compiler-cache.ts"), "setup"], {
      env: { ...process.env, BURIN_COMPILER_CACHE_ROOT: blockedRoot, BURIN_CODEX_SETUP_STATE_DIR: blockedRoot }, encoding: "utf8",
    });
    assert.equal(unrecorded.status, 0);
    assert.match(unrecorded.stderr, /status was not recorded/);
  }
  console.log("Compiler cache: reached verified installation, reuse, repair, status preservation, supply-chain refusal, offline fallback and scoped event controls");
} finally { await rm(temporary, { recursive: true, force: true }); }
