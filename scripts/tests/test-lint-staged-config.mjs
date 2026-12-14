import assert from "node:assert/strict";
import { execFileSync, spawnSync } from "node:child_process";
import {
  mkdirSync,
  mkdtempSync,
  readFileSync,
  rmSync,
  writeFileSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";

import configuration, {
  excludeGeneratedPaths,
  quoteCommandArgument,
} from "../../lint-staged.config.mjs";

const posixSource = "/tmp/burin/site/src/App.tsx";
const posixGenerated = "/tmp/burin/site/src/generated/catalog.ts";
const windowsSource = String.raw`C:\burin\editor-extension\src\extension.ts`;
const windowsGenerated = String.raw`C:\burin\editor-extension\src\generated\client.ts`;
const posixPackageGeneration =
  "/tmp/burin/scripts/fixture-package/.harn/package-generations/generation-1/packages/pkg/README.md";
const windowsPackageGeneration = String.raw`C:\burin\scripts\fixture-package\.harn\package-generations\generation-1\packages\pkg\src\lib.harn`;

assert.deepEqual(
  excludeGeneratedPaths([
    posixSource,
    posixGenerated,
    windowsSource,
    windowsGenerated,
    posixPackageGeneration,
    windowsPackageGeneration,
  ]),
  [posixSource, windowsSource],
);
assert.equal(
  quoteCommandArgument(String.raw`C:\owner's work\file.ts`),
  String.raw`"C:\\owner's work\\file.ts"`,
);

const siteHandler = configuration["site/src/**/!(*.generated).{ts,tsx}"];
assert.equal(typeof siteHandler, "function");

if (typeof siteHandler !== "function") {
  throw new TypeError(
    "site lint-staged entry must be a file-filtering handler",
  );
}

const commands = await siteHandler([posixSource, posixGenerated]);
assert.equal(commands.length, 2);
for (const command of commands) {
  assert.match(command, /pnpm -C site exec/u);
  assert.ok(command.includes(quoteCommandArgument(posixSource)));
  assert.ok(!command.includes(posixGenerated));
}

assert.deepEqual(await siteHandler([posixGenerated]), []);

const markdownHandler = configuration["**/*.md"];
const harnHandler = configuration["**/*.harn"];
const uncoveredTestHandler =
  configuration["scripts/tests/**/*.{harn,ts,sh,mjs}"];
assert.equal(typeof markdownHandler, "function");
assert.equal(typeof harnHandler, "function");
assert.equal(typeof uncoveredTestHandler, "function");
assert.deepEqual(await markdownHandler([posixPackageGeneration]), []);
const fragmentPath = resolve("changelog.d/10055.fixed.md");
const documentPath = resolve("docs/markdown lint fixture.md");
const markdownCommands = await markdownHandler([documentPath, fragmentPath]);
assert.deepEqual(markdownCommands, [
  `pnpm exec markdownlint --fix --dot ${quoteCommandArgument(documentPath)}`,
  `pnpm exec markdownlint --fix --dot --config changelog.d/.markdownlint.jsonc ${quoteCommandArgument(fragmentPath)}`,
]);

// Exercise the installed replacement CLI: a fragment can omit an H1, while
// the same content must fail as a normal document. Both paths still fix
// trailing whitespace, so the fragment override cannot disable all linting.
const markdownFixture = mkdtempSync(join(tmpdir(), "burin-markdown-cli-"));
try {
  const fixture = join(markdownFixture, "fragment with spaces.md");
  writeFileSync(fixture, "- A release note.   \n");
  const cli = resolve("node_modules/markdownlint-cli/markdownlint.js");
  const lint = (config, fix = false) =>
    spawnSync(
      process.execPath,
      [cli, "--config", resolve(config), ...(fix ? ["--fix"] : []), fixture],
      { cwd: markdownFixture, encoding: "utf8" },
    );
  const ordinary = lint(".markdownlint.jsonc");
  assert.equal(ordinary.status, 1, ordinary.stderr);
  assert.match(ordinary.stderr, /MD041/u);
  const fragment = lint("changelog.d/.markdownlint.jsonc", true);
  assert.equal(fragment.status, 0, fragment.stderr);
  assert.equal(readFileSync(fixture, "utf8"), "- A release note.\n");
  const stillOrdinary = lint(".markdownlint.jsonc");
  assert.equal(stillOrdinary.status, 1, stillOrdinary.stderr);
  assert.match(stillOrdinary.stderr, /MD041/u);
  const nestedPattern = "{".repeat(4990) + "a,b" + "}".repeat(4990);
  const nested = spawnSync(process.execPath, [cli, nestedPattern], {
    cwd: markdownFixture,
    encoding: "utf8",
    timeout: 15000,
  });
  assert.equal(nested.error, undefined);
  assert.equal(nested.status, 0, nested.stderr);
  assert.doesNotMatch(nested.stderr, /RangeError|Maximum call stack/u);
} finally {
  rmSync(markdownFixture, { recursive: true });
}
assert.deepEqual(await harnHandler([windowsPackageGeneration]), []);
const stagedHarn = "/tmp/burin/scripts/example.harn";
assert.deepEqual(await harnHandler([stagedHarn]), [
  `./scripts/harnw fmt --check ${quoteCommandArgument(stagedHarn)}`,
  // The strict-lint RATCHET, not a bare `harn lint --strict`: a bare strict lint
  // has no compliant answer on a file that already carries warnings on main, so
  // it could only be bypassed. Pinned here so the wiring cannot quietly revert.
  `./scripts/harnw run scripts/check-strict-lint-ratchet.harn -- ${quoteCommandArgument(stagedHarn)}`,
  `./scripts/harnw check --independent ${quoteCommandArgument(stagedHarn)}`,
]);
if (typeof uncoveredTestHandler !== "function") {
  throw new TypeError("uncovered test contact check must receive staged paths");
}
const stagedTest = "/tmp/burin/scripts/tests/test_dark_harn.harn";
assert.deepEqual(await uncoveredTestHandler([stagedTest]), [
  `node --experimental-strip-types --no-warnings scripts/run-orphan-test-sweep.ts --check-staged ${quoteCommandArgument(stagedTest)}`,
]);

// The CI script contract suite is a test suite (8.5 minutes measured), not a
// staged-file lint. Every merge group runs it before landing, so a commit hook
// copy only stalls the committing lane (bc#10600).
const ciContractEntries = Object.entries(configuration).filter(
  ([, commands]) =>
    Array.isArray(commands) &&
    commands.includes("./scripts/check-ci-script-contracts.sh"),
);
assert.deepEqual(ciContractEntries, []);

const preCommitHook = readFileSync(".husky/pre-commit", "utf8");
assert.match(
  preCommitHook,
  /pnpm exec lint-staged --concurrent true --no-stash/u,
  "pre-commit must not create a repository-wide lint-staged backup",
);

const fixtureRoot = mkdtempSync(join(tmpdir(), "burin-lint-staged-no-stash-"));
try {
  const runGit = (...args) =>
    execFileSync("git", args, { cwd: fixtureRoot, encoding: "utf8" });
  runGit("init", "--quiet");
  runGit("config", "user.name", "Burin hook test");
  runGit("config", "user.email", "hook-test@example.invalid");

  const fixturePath = join(fixtureRoot, "fixture.md");
  writeFileSync(fixturePath, "baseline\n");
  runGit("add", "fixture.md");
  runGit("-c", "commit.gpgsign=false", "commit", "--quiet", "-m", "baseline");

  writeFileSync(fixturePath, "staged change\n");
  runGit("add", "fixture.md");
  writeFileSync(fixturePath, "staged change\nunstaged change\n");

  const cachedBefore = runGit("diff", "--cached", "--binary");
  const unstagedBefore = runGit("diff", "--binary");
  const stashesBefore = runGit("stash", "list", "--format=%H");
  const failingConfigPath = join(fixtureRoot, "lint-staged.config.mjs");
  writeFileSync(
    failingConfigPath,
    'export default {"*.md": "node -e \\\"process.exit(7)\\\""};\n',
  );

  const lintStagedResult = spawnSync(
    process.execPath,
    [
      resolve("node_modules/lint-staged/bin/lint-staged.js"),
      "--no-stash",
      "--config",
      failingConfigPath,
    ],
    { cwd: fixtureRoot, encoding: "utf8" },
  );
  assert.notEqual(lintStagedResult.status, 0, "the falsifier task must fail");
  assert.equal(
    runGit("stash", "list", "--format=%H"),
    stashesBefore,
    "a failed lint-staged task must not create a stash",
  );
  assert.equal(
    runGit("diff", "--cached", "--binary"),
    cachedBefore,
    "a failed task must retain the staged change",
  );
  assert.equal(
    runGit("diff", "--binary"),
    unstagedBefore,
    "a failed task must retain the unstaged change",
  );

  // Exercise the configured commands against the pinned runtime, through
  // lint-staged's actual index selection and failure propagation.
  mkdirSync(join(fixtureRoot, "scripts"));
  writeFileSync(
    join(fixtureRoot, "scripts/harnw"),
    `#!/usr/bin/env node\nconst {spawnSync}=require('node:child_process');\n` +
      `const result=spawnSync(${JSON.stringify(resolve("scripts/harnw"))},process.argv.slice(2),{stdio:'inherit'});\nprocess.exit(result.status ?? 1);\n`,
    { mode: 0o755 },
  );
  // The fixture runs every configured Harn command EXCEPT the strict-lint
  // ratchet. The ratchet spawns `harn lint` itself, and this fixture's `harnw`
  // is a shim onto a binary outside the fixture, which the Harn sandbox
  // refuses to execute — so the row would measure the sandbox, not the gate.
  // `scripts/tests/test_strict_lint_ratchet_harn.harn` runs the gate end to end
  // against this repository instead, and the command WIRING is pinned above,
  // so a silent revert to a bare `harn lint --strict` still fails this file.
  const harnConfig = join(fixtureRoot, "harn.config.mjs");
  writeFileSync(
    harnConfig,
    `import configuration from ${JSON.stringify(new URL("../../lint-staged.config.mjs", import.meta.url).href)};\n` +
      `const harn = configuration['**/*.harn'];\n` +
      `export default {'**/*.harn': (files) =>\n` +
      `  harn(files).filter((command) => !command.includes('check-strict-lint-ratchet'))};\n`,
  );
  const sourcePath = join(fixtureRoot, "staged.harn");
  writeFileSync(
    join(fixtureRoot, "unstaged.harn"),
    "this is deliberately invalid\n",
  );
  for (const [name, source, failingCommand] of [
    ["clean", "pipeline main() { return 1 }\n", null],
    ["format", "pipeline main(){return 1}\n", "fmt --check"],
    ["type", "pipeline main() { return absent_name }\n", "check --independent"],
  ]) {
    writeFileSync(sourcePath, source);
    if (name !== "format") {
      execFileSync(resolve("scripts/harnw"), ["fmt", sourcePath], {
        cwd: fixtureRoot,
      });
    }
    runGit("add", "staged.harn");
    const result = spawnSync(
      process.execPath,
      [
        resolve("node_modules/lint-staged/bin/lint-staged.js"),
        "--no-stash",
        "--config",
        harnConfig,
      ],
      { cwd: fixtureRoot, encoding: "utf8" },
    );
    const output = result.stdout + result.stderr;
    if (failingCommand === null) {
      assert.equal(
        result.status,
        0,
        `clean staged source must pass despite unstaged invalid source: ${output}`,
      );
    } else {
      assert.equal(
        result.status,
        1,
        `${name} defect must block staged source: ${output}`,
      );
      assert.ok(
        output.includes(failingCommand),
        `${name} must reach its owning check: ${output}`,
      );
      if (name === "type") assert.match(output, /HARN-(?:NAM|TYP)-/u);
    }
  }
} finally {
  rmSync(fixtureRoot, { recursive: true, force: true });
}

console.log("lint-staged configuration tests passed");
