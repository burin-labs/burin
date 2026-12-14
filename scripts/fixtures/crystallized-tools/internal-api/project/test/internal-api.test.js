import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";
import test from "node:test";

test("health endpoint follows every internal API invariant", async () => {
  const handler = await readFile("src/internal-api/handlers/service-health.ts", "utf8");
  const registry = await readFile("src/internal-api/routes.ts", "utf8");

  assert.match(handler, /access: "service"/);
  assert.match(handler, /audit: true/);
  assert.match(handler, /method: "GET"/);
  assert.match(handler, /path: "\/service-health"/);
  assert.match(handler, /response: "InternalHealthResponse"/);
  assert.match(registry, /import \{ getServiceHealth \}/);
  assert.match(registry, /\sgetServiceHealth,/);
});
