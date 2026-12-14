import { spawnSync } from "node:child_process"
import fs from "node:fs"
import os from "node:os"
import path from "node:path"

function isolatedGitEnvironment(): NodeJS.ProcessEnv {
  const environment: NodeJS.ProcessEnv = { ...process.env, GIT_CONFIG_NOSYSTEM: "1", GIT_CONFIG_GLOBAL: os.devNull }
  for (const key of ["GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE", "GIT_COMMON_DIR", "GIT_CONFIG_PARAMETERS", "GIT_CONFIG_COUNT"]) {
    delete environment[key]
  }
  return environment
}

function command(program: string, args: string[], cwd: string, env = process.env): string {
  const result = spawnSync(program, args, {
    cwd,
    encoding: "utf8",
    maxBuffer: 16 * 1024 * 1024,
    env,
  })
  if (result.error || result.status !== 0) {
    throw new Error(`${program} ${args.join(" ")} failed: ${result.error?.message ?? (result.stderr || result.stdout)}`)
  }
  return result.stdout.trim()
}

function indexTree(root: string, copy: string): string {
  const index = command("git", ["rev-parse", "--path-format=absolute", "--git-path", "index"], root)
  fs.copyFileSync(index, copy)
  return command("git", ["write-tree"], root, { ...process.env, GIT_INDEX_FILE: copy })
}

/** True when every tracked and unignored file on disk already equals the index. */
function worktreeMatchesIndex(root: string): boolean {
  const diff = spawnSync("git", ["diff", "--quiet", "--no-ext-diff"], { cwd: root })
  if (diff.error || diff.status !== 0) return false
  return command("git", ["ls-files", "--others", "--exclude-standard", "-z"], root) === ""
}

/** Run the existing projection registry against exactly the tree Git will commit. */
export function runIndexProjections(root: string, args: string[]): number {
  if (worktreeMatchesIndex(root)) {
    // Copying the tree costs about half a minute on a loaded Mac and buys
    // nothing when the worktree already is the commit.
    const scratch = fs.mkdtempSync(path.join(os.tmpdir(), "burin-index-projections-"))
    try {
      const tree = indexTree(root, path.join(scratch, "before.index"))
      process.stdout.write(`Checking generated projections in place; the worktree matches index tree ${tree}\n`)
      const result = spawnSync(process.execPath, [
        "--experimental-strip-types", "--no-warnings", path.join(root, "scripts/lint-harn.ts"), ...args,
      ], {
        cwd: root,
        stdio: "inherit",
        env: { ...process.env, BURIN_HARNW_AUTO_FETCH: "0", BURIN_HARN_FETCH_ALLOW_BUILD: "0" },
      })
      if (result.error) throw result.error
      if (indexTree(root, path.join(scratch, "after.index")) !== tree || !worktreeMatchesIndex(root)) {
        throw new Error("The index changed during projection checks, or the worktree left it; retry against the new staged tree")
      }
      return result.status ?? 1
    } finally {
      fs.rmSync(scratch, { recursive: true, force: true })
    }
  }
  const scratch = fs.realpathSync(fs.mkdtempSync(path.join(os.tmpdir(), "burin-index-projections-")))
  fs.chmodSync(scratch, 0o700)
  const snapshot = path.join(scratch, "source")
  fs.mkdirSync(snapshot)
  const emptyTemplate = path.join(scratch, "empty-template")
  fs.mkdirSync(emptyTemplate)
  try {
    const tree = indexTree(root, path.join(scratch, "before.index"))
    const archive = path.join(scratch, "index.tar")
    command("git", ["archive", "--format=tar", `--output=${archive}`, tree], root)
    command("tar", ["-xf", archive, "-C", snapshot], root)
    command("git", ["init", "--quiet", `--template=${emptyTemplate}`], snapshot, isolatedGitEnvironment())
    const objects = command("git", ["rev-parse", "--path-format=absolute", "--git-path", "objects"], root)
    fs.writeFileSync(path.join(snapshot, ".git", "objects", "info", "alternates"), `${objects}\n`)
    command("git", ["update-ref", "HEAD", command("git", ["rev-parse", "HEAD"], root)], snapshot, isolatedGitEnvironment())
    command("git", ["read-tree", tree], snapshot, isolatedGitEnvironment())
    // Archive attributes must not silently omit or rewrite an indexed input.
    command("git", ["diff", "--no-ext-diff", "--exit-code"], snapshot, isolatedGitEnvironment())
    const dependencies = path.join(root, "node_modules")
    if (!fs.existsSync(dependencies)) {
      throw new Error("Index projection checks require installed dependencies; run pnpm run setup:worktree")
    }
    fs.symlinkSync(dependencies, path.join(snapshot, "node_modules"), "junction")
    // Setup caches pinned Harn sources so a confined hook needs no network.
    // A copy keeps the snapshot from mutating the worktree's cache.
    const sourceCache = path.join(root, ".harn-tmp", "harn-source-cache")
    if (fs.existsSync(sourceCache)) {
      fs.cpSync(sourceCache, path.join(snapshot, ".harn-tmp", "harn-source-cache"), { recursive: true })
    }
    const runtime = process.env.BURIN_HARN_BINARY ?? path.join(root, "Sources/BurinCore/Resources/bin/harn")
    command("bash", [path.join(root, "scripts/lib/harn-packages.sh"), "--copy-prepared", root, snapshot, runtime], root)
    let snapshotRuntime = runtime
    if (fs.existsSync(runtime)) {
      snapshotRuntime = path.join(snapshot, "Sources/BurinCore/Resources/bin/harn")
      fs.mkdirSync(path.dirname(snapshotRuntime), { recursive: true })
      fs.copyFileSync(runtime, snapshotRuntime, fs.constants.COPYFILE_FICLONE)
      const receipt = ".harn-release-artifact.json"
      if (fs.existsSync(path.join(path.dirname(runtime), receipt))) {
        fs.copyFileSync(path.join(path.dirname(runtime), receipt), path.join(path.dirname(snapshotRuntime), receipt))
      }
    }
    const pointer = path.join(snapshot, ".harn/package-current.toml")
    const generations = path.join(snapshot, ".harn/package-generations")
    const prepared = fs.existsSync(pointer) ? fs.readFileSync(pointer) : undefined
    const preparedGenerations = prepared ? fs.readdirSync(generations).sort().join("\n") : ""
    const childArgs = [
      "--experimental-strip-types", "--no-warnings",
      path.join(snapshot, "scripts/lint-harn.ts"), ...args,
    ]
    const environment = {
      ...isolatedGitEnvironment(),
      BURIN_HARN_BINARY: snapshotRuntime,
      BURIN_HARNW_AUTO_FETCH: "0",
      BURIN_HARN_FETCH_ALLOW_BUILD: "0",
      HARN_STATE_DIR: path.join(scratch, "harn-state"),
      HARN_RUN_DIR: path.join(scratch, "harn-runs"),
    }
    const census = command(process.execPath, [...childArgs, "--list"], snapshot, environment)
    if (census === "") throw new Error("The indexed projection registry reported no checks")
    process.stdout.write(`Checking generated projections from index tree ${tree}\n`)
    const result = spawnSync(process.execPath, childArgs, {
      cwd: snapshot,
      stdio: "inherit",
      env: environment,
    })
    if (result.error) throw result.error
    if (prepared && (!fs.readFileSync(pointer).equals(prepared)
      || fs.readdirSync(generations).sort().join("\n") !== preparedGenerations)) {
      throw new Error("Projection checks changed the prepared package generation; install dependencies outside the hook")
    }
    if (indexTree(root, path.join(scratch, "after.index")) !== tree) {
      throw new Error("The index changed during projection checks; retry against the new staged tree")
    }
    return result.status ?? 1
  } finally {
    fs.rmSync(scratch, { recursive: true, force: true })
  }
}
