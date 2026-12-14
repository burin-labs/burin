import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { mkdtempSync, writeFileSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { resolve, join } from "node:path";
import { test } from "node:test";
import { fileURLToPath } from "node:url";

const project = resolve("fixture project");
const helper = fileURLToPath(new URL("../lib/harn-test-pipeline-input.cjs", import.meta.url));
const read = (input) => spawnSync(process.execPath, [helper, project], {
  env: { ...process.env, BURIN_PIPELINE_INPUT_JSON: input }, encoding: "utf8",
});

test("the hostless test launcher supplies its own root and preserves input", () => {
  const result = read('{"fixture":true}');
  assert.equal(result.status, 0);
  assert.deepEqual(JSON.parse(result.stdout), {
    fixture: true, pipelines_root: join(project, "Sources/BurinCore/Resources/pipelines"),
  });
  for (const root of ["/explicit tree", ""]) {
    const explicit = read(JSON.stringify({ pipelines_root: root, fixture: true }));
    assert.equal(explicit.status, 0);
    assert.deepEqual(JSON.parse(explicit.stdout), { pipelines_root: root, fixture: true });
  }
});

test("invalid input refuses without publishing or echoing the payload", () => {
  for (const input of ["fixture-private-marker", "[]", "null", '{"pipelines_root":42}']) {
    const result = read(input);
    assert.notEqual(result.status, 0);
    assert.equal(result.stdout, "");
    assert(!result.stderr.includes("fixture-private-marker"));
  }
});

test("direct CI test launchers supply the same typed resource root", () => {
  const root = fileURLToPath(new URL("../../", import.meta.url));
  const temporary = mkdtempSync(join(tmpdir(), "burin-pipeline-launchers-"));
  const executable = join(temporary, "harn");
  writeFileSync(executable, `#!${process.execPath}\nconst assert = require("node:assert/strict");
const input = JSON.parse(process.env.BURIN_PIPELINE_INPUT_JSON);
assert.equal(input.pipelines_root, process.env.EXPECTED_PIPELINES_ROOT);
assert.equal(input.fixture, true);
process.stdout.write("typed pipeline input reached the test runtime\\n");
`, { mode: 0o700 });
  try {
    for (const launcher of ["shard", "budget-margin"]) {
      const args = launcher === "shard" ? [] : ["--calibration-out", join(temporary, "calibration.json")];
      for (const explicit of [undefined, ""]) {
        const input = { fixture: true, ...(explicit === undefined ? {} : { pipelines_root: explicit }) };
        const result = spawnSync("bash", [`scripts/run-harn-pipeline-${launcher}.sh`, ...args], {
          cwd: root,
          env: { ...process.env, HARN: executable, BURIN_PIPELINE_INPUT_JSON: JSON.stringify(input),
            EXPECTED_PIPELINES_ROOT: explicit ?? join(root, "Sources/BurinCore/Resources/pipelines") },
          encoding: "utf8",
        });
        assert.equal(result.status, 0, result.stderr);
        assert.match(result.stdout, /typed pipeline input reached the test runtime/);
      }
    }
  } finally {
    rmSync(temporary, { recursive: true, force: true });
  }
});
