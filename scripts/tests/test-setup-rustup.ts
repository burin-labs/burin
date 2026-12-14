import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import {
  chmodSync, mkdirSync, mkdtempSync, readFileSync, realpathSync, rmSync,
  symlinkSync, writeFileSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";

const actionPath = resolve(process.argv[2] ?? ".github/actions/setup-rustup/action.yml");
// This gate runs after Harn setup and before Node packages are installed.
const parsed = spawnSync(resolve("scripts/harnw"), ["run", "--standalone", "-e",
  "harness.stdio.print(json_stringify(yaml_parse(harness.fs.read_text(argv[0]))))", "--", actionPath,
], { encoding: "utf8" });
assert.equal(parsed.status, 0, `actual action must parse: ${parsed.stderr}`);
const script = JSON.parse(parsed.stdout).runs.steps[0].run as string;
assert.ok(script.length > 0, "actual setup action must be reached");
let executed = 0;

for (const mode of [
  "system-alias", "relative-chain", "directory-link", "ordinary",
  "cargo-home", "cargo-home-over-system-alias", "install",
]) {
  const root = mkdtempSync(join(tmpdir(), "rustup setup "));
  try {
    const home = join(root, "home");
    const cache = join(root, "isolated writable cache");
    const realBin = join(root, "immutable toolchain", "bin");
    const foreignBin = join(root, "foreign toolchain", "bin");
    const pathBin = join(root, "path", "bin");
    const mocks = join(root, "mocks");
    for (const dir of [home, cache, realBin, foreignBin, pathBin, mocks]) mkdirSync(dir, { recursive: true });
    const rustup = join(realBin, "rustup");
    writeFileSync(rustup, "#!/bin/sh\nprintf 'rustup fixture 1.0\\n'\n");
    chmodSync(rustup, 0o755);
    symlinkSync("rustup", join(realBin, "cargo"));
    const foreignRustup = join(foreignBin, "rustup");
    writeFileSync(foreignRustup, "#!/bin/sh\nprintf 'foreign rustup fixture 1.0\\n'\n");
    chmodSync(foreignRustup, 0o755);
    const curl = join(mocks, "curl");
    writeFileSync(curl, `#!/bin/sh
printf 'download\\n' >> "$SETUP_TEST_DOWNLOAD_LOG"
cat <<'INSTALL'
mkdir -p "$CARGO_HOME/bin"
ln -s "$SETUP_TEST_REAL_BIN/rustup" "$CARGO_HOME/bin/rustup"
INSTALL
`);
    chmodSync(curl, 0o755);
    let entry = pathBin;
    if (mode === "system-alias") symlinkSync(rustup, join(pathBin, "rustup"));
    if (mode === "relative-chain") {
      symlinkSync("../second", join(pathBin, "rustup"));
      symlinkSync("../immutable toolchain/bin/rustup", join(root, "path", "second"));
    }
    if (mode === "directory-link") {
      entry = join(root, "linked-bin");
      symlinkSync(realBin, entry);
    }
    if (mode === "ordinary") entry = realBin;
    if (mode === "cargo-home") {
      mkdirSync(join(cache, "bin"));
      symlinkSync(rustup, join(cache, "bin", "rustup"));
    }
    if (mode === "cargo-home-over-system-alias") {
      mkdirSync(join(cache, "bin"));
      symlinkSync(rustup, join(cache, "bin", "rustup"));
      symlinkSync(foreignRustup, join(pathBin, "rustup"));
    }
    const githubPath = join(root, "github-path");
    writeFileSync(githubPath, "");
    const downloadLog = join(root, "download-log");
    writeFileSync(downloadLog, "");
    const result = spawnSync("/bin/bash", ["-e", "-o", "pipefail", "-c", script], {
      cwd: root,
      encoding: "utf8",
      env: {
        PATH: `${entry}:${mocks}:/usr/bin:/bin`, HOME: home,
        CARGO_HOME: cache, RUSTUP_HOME: join(home, ".rustup"), GITHUB_PATH: githubPath,
        SETUP_TEST_REAL_BIN: realBin, SETUP_TEST_DOWNLOAD_LOG: downloadLog,
      },
    });
    assert.equal(result.status, 0, `${mode}: ${result.stderr}`);
    assert.match(result.stdout, /rustup fixture 1\.0/, `${mode}: real setup branch must execute`);
    const published = readFileSync(githubPath, "utf8").trim().split("\n");
    assert.deepEqual(published, [realpathSync(realBin)], `${mode}: publish the actual executable directory`);
    assert.notEqual(published[0], cache, `${mode}: cache is not executable identity`);
    assert.equal(readFileSync(downloadLog, "utf8"), mode === "install" ? "download\n" : "", `${mode}: only missing rustup installs`);
    const child = spawnSync("/bin/sh", ["-c", "command -v cargo; cargo --version"], {
      encoding: "utf8", env: { PATH: `${published[0]}:/usr/bin:/bin`, HOME: home, CARGO_HOME: cache },
    });
    assert.equal(child.status, 0, `${mode}: published path reaches Cargo`);
    assert.equal(child.stdout.split("\n")[0], join(realpathSync(realBin), "cargo"));
    executed += 1;
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
}
assert.equal(executed, 7);
console.log(`Rustup setup: ${executed} installation layouts reached, zero skipped`);
