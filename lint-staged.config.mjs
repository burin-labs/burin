// @ts-check

import { relative } from "node:path";

/**
 * Keep generated artifacts under their generators' sole ownership.
 *
 * @param {string[]} files
 * @returns {string[]}
 */
export function excludeGeneratedPaths(files) {
  return files.filter((file) => {
    const segments = file.split(/[\\/]+/u);
    return (
      !segments.includes("generated") &&
      !segments.includes("package-generations")
    );
  });
}

/**
 * Quote one filename for lint-staged's cross-platform command tokenizer.
 *
 * @param {string} value
 * @returns {string}
 */
export function quoteCommandArgument(value) {
  return JSON.stringify(value);
}

/**
 * Build a lint-staged handler that drops generated paths before invoking tools.
 *
 * @param {string[]} commands
 * @returns {(files: string[]) => string[]}
 */
function sourceCommands(commands) {
  return (files) => {
    const sourceFiles = excludeGeneratedPaths(files);
    if (sourceFiles.length === 0) {
      return [];
    }

    const argumentsList = sourceFiles.map(quoteCommandArgument).join(" ");
    return commands.map((command) => `${command} ${argumentsList}`);
  };
}

/** @type {import("lint-staged").Configuration} */
const configuration = {
  "site/src/**/!(*.generated).{ts,tsx}": sourceCommands([
    "pnpm -C site exec prettier --write",
    "pnpm -C site exec eslint --fix",
  ]),
  "burin-portal/src/**/!(*.generated).{ts,tsx}": sourceCommands([
    "pnpm -C burin-portal exec eslint --fix",
  ]),
  "editor-extension/src/**/!(*.generated).{ts,tsx}": sourceCommands([
    "pnpm -C editor-extension exec prettier --write",
    "pnpm -C editor-extension exec eslint --fix",
  ]),
  "**/*.md": (files) => {
    const fragments = [];
    const documents = [];
    for (const file of excludeGeneratedPaths(files)) {
      const path = relative(process.cwd(), file).replaceAll("\\", "/");
      (path.startsWith("changelog.d/") && !path.slice(12).includes("/")
        ? fragments
        : documents
      ).push(file);
    }
    return [
      ...sourceCommands(["pnpm exec markdownlint --fix --dot"])(documents),
      ...sourceCommands([
        "pnpm exec markdownlint --fix --dot --config changelog.d/.markdownlint.jsonc",
      ])(fragments),
    ];
  },
  // Report, do not rewrite. `swiftlint lint --fix` applies SEMANTIC rewrites
  // with no review step: with `empty_count` opt-in enabled (.swiftlint.yml),
  // it rewrites `self.count == 0` to `self.isEmpty`, which inside a member
  // named `isEmpty` produces infinite recursion — and commits it. Verified
  // reproducible against this repo's config on Examples/main.swift.
  //
  // An autofixer that can change behavior belongs where a human reads the
  // diff, not in the hook that seals it. Dropping `--fix` also halves the
  // SwiftLint invocations per commit.
  //
  // Goes through `scripts/lint-swift.ts` rather than a bare `swiftlint` so the
  // hook reads the same `.swiftlint-version` as `pnpm run lint:swift` and the
  // CI container pin. A bare binary here would be a third owner of the version
  // and could seal a commit CI then rejects, or reject one CI would pass
  // (#7392).
  "**/!(*.generated).swift": [
    "node --experimental-strip-types --no-warnings scripts/lint-swift.ts",
  ],
  // `harn lint --strict` used to run here directly. It fails a commit on ANY
  // warning, and several files carry intrinsic warnings on main, so for those
  // files the gate had no compliant answer and could only be bypassed. The
  // ratchet keeps the pressure without teaching the bypass: a staged file may
  // not carry more strict warnings than its committed copy, errors still fail
  // outright, and a new file's budget is zero. See
  // scripts/lib/strict-lint-ratchet.harn.
  "**/*.harn": sourceCommands([
    "./scripts/harnw fmt --check",
    "./scripts/harnw run scripts/check-strict-lint-ratchet.harn --",
    "./scripts/harnw check --independent",
  ]),
  "scripts/tests/**/*.{harn,ts,sh,mjs}": sourceCommands([
    "node --experimental-strip-types --no-warnings scripts/run-orphan-test-sweep.ts --check-staged",
  ]),
  "crates/burin-tui/**/*.rs": [
    "bash -c 'cd crates/burin-tui && cargo fmt --' --",
  ],
  // `check:ci-scripts` is deliberately absent: it is an 8.5-minute test suite,
  // and every merge group runs it before landing (bc#10600).
};

export default configuration;
