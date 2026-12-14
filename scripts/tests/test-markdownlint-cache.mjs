import assert from "node:assert/strict";
import { execFileSync, spawnSync } from "node:child_process";
import { copyFileSync, mkdtempSync, mkdirSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { test } from "node:test";

test("Markdown lint skips runtime caches but still checks project documents", () => {
  const root = mkdtempSync(join(tmpdir(), "burin-markdownlint-"));
  try {
    copyFileSync(resolve(".markdownlintignore"), join(root, ".markdownlintignore"));
    mkdirSync(join(root, ".harn-toolchain-cache", "nested"), { recursive: true });
    const badMarkdown = "# Fixture\n\n<table></table>\n";
    writeFileSync(join(root, ".harn-toolchain-cache", "nested", "fixture.md"), badMarkdown);
    const lint = resolve("node_modules/.bin/markdownlint");
    execFileSync(lint, ["--dot", "**/*.md"], { cwd: root });
    writeFileSync(join(root, "project.md"), badMarkdown);
    const control = spawnSync(lint, ["--dot", "**/*.md"], { cwd: root, encoding: "utf8" });
    assert.equal(control.status, 1, "invalid project Markdown must still fail lint");
    assert.match(control.stderr, /project\.md.*MD033/);
    assert.doesNotMatch(control.stderr, /harn-toolchain-cache/);
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});
