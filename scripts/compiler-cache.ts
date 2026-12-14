import { createHash, randomUUID } from "node:crypto";
import { spawnSync } from "node:child_process";
import { chmod, lstat, mkdir, mkdtemp, readFile, realpath, rename, rm, writeFile } from "node:fs/promises";
import { homedir } from "node:os";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";

const repository = resolve(dirname(fileURLToPath(import.meta.url)), "..");
const ceiling = 30 * 1024 ** 3;
type Pin = { asset: string; archiveSha256: string; binarySha256: string };
type Policy = { schemaVersion: 1; version: string; maxBytes: number; platforms: Record<string, Pin> };
type Receipt = { schemaVersion: 1; state: "ready" | "unavailable"; reason?: string; version: string; maxBytes: number; store: string; wrapper: string | null; configuration: string | null; artifact: (Pin & { url: string; platform: string }) | null };
class IntegrityRefusal extends Error {}

export function decodePolicy(value: unknown): Policy {
  const policy = value as Policy;
  if (policy?.schemaVersion !== 1 || !/^\d+\.\d+\.\d+$/.test(policy.version)
    || !Number.isSafeInteger(policy.maxBytes) || policy.maxBytes <= 0 || policy.maxBytes > ceiling
    || !policy.platforms || typeof policy.platforms !== "object") throw new IntegrityRefusal("Invalid compiler cache policy or ceiling");
  for (const [platform, pin] of Object.entries(policy.platforms)) {
    if (!/^(darwin|linux)-(arm64|x64)$/.test(platform) || !/^kache-[a-z0-9_-]+\.tar\.gz$/.test(pin?.asset)
      || !/^[a-f0-9]{64}$/.test(pin?.archiveSha256) || !/^[a-f0-9]{64}$/.test(pin?.binarySha256)) {
      throw new IntegrityRefusal(`Invalid compiler cache pin: ${platform}`);
    }
  }
  if (Object.keys(policy.platforms).length === 0) throw new IntegrityRefusal("Compiler cache platform census is empty");
  return policy;
}

async function atomicWrite(path: string, content: string, mode = 0o600): Promise<void> {
  await mkdir(dirname(path), { recursive: true });
  try { if (await readFile(path, "utf8") === content) return; } catch { /* absent */ }
  const temporary = `${path}.${randomUUID()}`;
  try { await writeFile(temporary, content, { mode }); await rename(temporary, path); }
  finally { await rm(temporary, { force: true }); }
}

const digest = (data: Uint8Array) => createHash("sha256").update(data).digest("hex");

async function matches(path: string, expected: string): Promise<boolean> {
  try { return (await lstat(path)).isFile() && digest(await readFile(path)) === expected; }
  catch { return false; }
}

export async function provision(policy: Policy, options: {
  root: string; platform: string; runtimeDirectory?: string; autoGc?: boolean; download?: (url: string) => Promise<Uint8Array>;
}): Promise<Receipt> {
  const root = resolve(options.root);
  if (/[\r\n\0]/.test(root)) throw new IntegrityRefusal("Compiler cache root contains control characters");
  // Concurrent worktrees may pin different Kache releases. Keep their mutable
  // indexes separate so one release cannot migrate a store another still uses.
  const store = join(root, "stores", policy.version);
  const base: Receipt = { schemaVersion: 1, state: "unavailable", version: policy.version, maxBytes: policy.maxBytes, store, wrapper: null, configuration: null, artifact: null };
  try {
  const pin = policy.platforms[options.platform];
  if (!pin) return { ...base, reason: `unsupported platform ${options.platform}` };
  const url = `https://github.com/kunobi-ninja/kache/releases/download/v${policy.version}/${pin.asset}`;
  base.artifact = { ...pin, url, platform: options.platform };
  const installation = join(root, "bin", policy.version, options.platform);
  const binary = join(installation, "kache");
  await mkdir(installation, { recursive: true });
  if (!await matches(binary, pin.binarySha256)) {
    const stage = await mkdtemp(join(installation, ".install-"));
    try {
      let archive: Uint8Array;
      try {
        archive = await (options.download ?? (async (url) => {
          const response = await fetch(url, { signal: AbortSignal.timeout(30_000) });
          if (!response.ok) throw new Error(`HTTP ${response.status}`);
          return new Uint8Array(await response.arrayBuffer());
        }))(url);
      } catch {
        return { ...base, reason: "release download unavailable; compile without managed cache" };
      }
      if (archive.byteLength > 64 * 1024 ** 2 || digest(archive) !== pin.archiveSha256) {
        throw new IntegrityRefusal("Kache archive does not match its pinned digest");
      }
      const archivePath = join(stage, "archive.tar.gz");
      await writeFile(archivePath, archive, { mode: 0o600 });
      const unpack = spawnSync("tar", ["-xzf", archivePath, "-C", stage, "kache"], { stdio: "ignore" });
      if (unpack.status !== 0) return { ...base, reason: "release unpack unavailable; compile without managed cache" };
      const candidate = join(stage, "kache");
      if (!await matches(candidate, pin.binarySha256)) throw new IntegrityRefusal("Kache executable does not match its pinned digest");
      await chmod(candidate, 0o755);
      await rename(candidate, binary);
    } finally { await rm(stage, { recursive: true, force: true }); }
  }
  // Each process, including the daemon, reads the same immutable policy.
  // Existing Cargo targets remain in place; Kache owns compiled-unit reuse.
  // gc_evict_shared: by default Kache never evicts an entry a target dir also
  // clones, so the Mac store sat at 190 GiB against its 30 GiB cap.
  const configuration = join(installation, "cache.toml");
  await atomicWrite(configuration, `[cache]\nignore_env = true\nlocal_store = ${JSON.stringify(store)}\nruntime_dir = ${JSON.stringify(options.runtimeDirectory ?? join(root, "runtime", policy.version))}\nlocal_max_size = ${JSON.stringify(`${policy.maxBytes}B`)}\nlocal_only = true\nscheduler = false\nauto_gc = ${options.autoGc ?? true}\nauto_clean_orphaned_targets = false\nauto_clean_idle_targets_days = 0\nauto_clean_unused_units_days = 0\nauto_share_target_files = false\nauto_recover_targets = false\nseed_new_targets = false\ngc_evict_shared = true\n`);
  await chmod(binary, 0o755);
  return { ...base, state: "ready", wrapper: binary, configuration };
  } catch (error) {
    if (error instanceof IntegrityRefusal) throw error;
    return { ...base, reason: "cache storage unavailable; compile without managed cache" };
  }
}

type Event = { result: string; start_unix_ms: number; end_unix_ms: number };
export function measureEvents(value: unknown, started: number, ended: number) {
  const report = value as { schema_version?: number; success?: boolean; all_events?: Event[] };
  if (report.schema_version !== 1 || report.success !== true || !Array.isArray(report.all_events)) throw new Error("Unmeasured compiler cache report");
  const events = report.all_events.filter((event) => {
    if (!Number.isFinite(event.start_unix_ms) || !Number.isFinite(event.end_unix_ms) || typeof event.result !== "string") throw new Error("Invalid compiler cache event");
    return event.start_unix_ms >= started && event.end_unix_ms <= ended;
  });
  const count = (results: string[]) => events.filter((event) => results.includes(event.result)).length;
  const known = ["local_hit", "remote_hit", "prefetch_hit", "miss", "error", "compiler_error", "passthrough", "probe", "skipped", "already_compiled", "dup"];
  const hits = count(["local_hit", "remote_hit", "prefetch_hit"]);
  // kache `dup`: the key missed and the compiler ran, but every output blob already existed.
  const misses = count(["miss", "dup"]);
  return { eventCount: events.length, hits, misses, hitRatePercent: hits + misses > 0 ? hits * 100 / (hits + misses) : null, errors: count(["error", "compiler_error"]), other: count(["passthrough", "probe", "skipped", "already_compiled"]), unknownResults: [...new Set(events.map((event) => event.result).filter((result) => !known.includes(result)))] };
}

export function compilerEnvironment(wrapper: string, configuration: string): NodeJS.ProcessEnv {
  return { ...process.env, RUSTC_WRAPPER: wrapper, KACHE_CONFIG: configuration, KACHE_HOST_CONFIG: "", KACHE_SOCKET_PATH: undefined, KACHE_TRUST_DOMAIN: undefined, KACHE_DISABLED: "false" };
}

export function collectEvents(wrapper: string, configuration: string, buildRoot: string, started: number) {
  const output = spawnSync(wrapper, ["stats", "--json", "--full", "--root", buildRoot], {
    env: compilerEnvironment(wrapper, configuration), encoding: "utf8", maxBuffer: 32 * 1024 ** 2, timeout: 10_000,
  });
  if (output.status !== 0) throw new Error("Compiler cache statistics unavailable");
  return measureEvents(JSON.parse(output.stdout), started, Date.now());
}

async function main() {
  const policy = decodePolicy(JSON.parse(await readFile(join(repository, "spec/compiler-cache.json"), "utf8")));
  const root = process.env.BURIN_COMPILER_CACHE_ROOT ?? join(process.env.XDG_CACHE_HOME ?? join(homedir(), ".cache"), "burin", "compiler-cache");
  const platform = `${process.platform}-${process.arch}`;
  const mode = process.argv[2];
  if (mode === "setup" || mode === "resolve") {
    const receipt = await provision(policy, { root, platform });
    if (mode === "setup") {
      try {
        await atomicWrite(join(process.env.BURIN_CODEX_SETUP_STATE_DIR ?? join(repository, ".codex/dev-setup"), "compiler-cache.receipt.json"), `${JSON.stringify(receipt, null, 2)}\n`);
      } catch {
        console.error("Compiler cache setup receipt unavailable; status was not recorded");
      }
      console.log(receipt.state === "ready" ? `Compiler cache ready: Kache ${receipt.version}; shared compiled artifacts=${receipt.store}; ceiling=${receipt.maxBytes} bytes` : `Compiler cache unavailable: ${receipt.reason}`);
    } else {
      if (receipt.state !== "ready") console.error(`Compiler cache unavailable: ${receipt.reason}`);
      process.stdout.write(`${receipt.wrapper ?? ""}\n${receipt.configuration ?? ""}\n${Date.now()}\n`);
    }
    return;
  }
  if (mode === "report") {
    const buildRoot = resolve(process.argv[3] ?? "");
    const started = Number(process.argv[4]);
    const cargoExitCode = Number(process.argv[5]);
    if (!Number.isSafeInteger(started) || started <= 0 || !Number.isInteger(cargoExitCode) || cargoExitCode < 0 || cargoExitCode > 255) throw new Error("Compiler cache report needs a measured start time and Cargo exit code");
    const installation = join(resolve(root), "bin", policy.version, platform);
    let ended = Date.now();
    const receiptPath = join(repository, ".codex/build-cache/last-rust-command.json");
    let measured;
    try {
      measured = collectEvents(join(installation, "kache"), join(installation, "cache.toml"), buildRoot, started);
      ended = Date.now();
    } catch {
      ended = Date.now();
      await atomicWrite(receiptPath, `${JSON.stringify({ schemaVersion: 1, state: "unmeasured", scope: "workspace-time-window", root: buildRoot, started, ended, cargoExitCode }, null, 2)}\n`);
      throw new Error("Compiler cache statistics unavailable");
    }
    await atomicWrite(receiptPath, `${JSON.stringify({ schemaVersion: 1, state: "measured", scope: "workspace-time-window", root: buildRoot, started, ended, cargoExitCode, ...measured }, null, 2)}\n`);
    const rate = measured.hitRatePercent === null ? "no cacheable events" : `${measured.hitRatePercent.toFixed(1)}% hit rate`;
    console.error(measured.eventCount ? `Compiler cache in this workspace during the command: ${rate}; ${measured.hits} hits, ${measured.misses} misses, ${measured.errors} errors, ${measured.other} other events; unknown=${measured.unknownResults.join(",") || "none"}` : "Compiler cache: no compiler events measured for this command");
    return;
  }
  throw new Error("usage: compiler-cache.ts <setup|resolve|report root started-ms cargo-exit-code>");
}

if (process.argv[1] && await realpath(process.argv[1]) === fileURLToPath(import.meta.url)) {
  main().catch((error: unknown) => { console.error(error instanceof Error ? error.message : "Compiler cache failed"); process.exitCode = 1; });
}
