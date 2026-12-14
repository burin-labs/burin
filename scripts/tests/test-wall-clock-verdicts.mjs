/**
 * Negative control for the wall-clock verdict gate.
 *
 * A gate that reports zero offenders looks identical whether it is scanning a
 * clean tree or scanning nothing at all, and this one was found never
 * to have run in CI. Before trusting its green, force it to fail: hand it a
 * deliberately duration-based verdict and require that it names the file.
 *
 * The gate resolves everything from `process.cwd()`, so each case runs the
 * SHIPPED script unmodified against a temporary tree. Nothing here edits the
 * script or injects a test-only seam.
 */
import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { mkdirSync, mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";

const repoRoot = join(dirname(fileURLToPath(import.meta.url)), "..", "..");
const gate = join(repoRoot, "scripts", "check-wall-clock-verdicts.ts");

/** Run the shipped gate with `cwd` pointed at a fixture tree. */
function runGate(cwd) {
  try {
    const stdout = execFileSync(
      process.execPath,
      ["--experimental-strip-types", "--no-warnings", gate],
      { cwd, encoding: "utf8", stdio: ["ignore", "pipe", "pipe"] },
    );
    return { code: 0, output: stdout };
  } catch (error) {
    return {
      code: error.status ?? 1,
      output: `${error.stdout ?? ""}${error.stderr ?? ""}`,
    };
  }
}

/**
 * The gate also fails on a STALE exemption, so a fixture tree has to carry the
 * exempted assertions or every case fails for that reason instead of the one
 * under test. Keeping them verbatim is the point: it means these controls
 * break if someone edits an exemption without editing its assertion, which is
 * the drift the stale-exemption rule exists to catch.
 */
const EXEMPTED_SOURCES = [
  {
    path: ["crates", "burin-tui", "app", "tests", "build_output_directory.rs"],
    body: `use std::time::Duration;

#[test]
fn stopped_preparation_stays_live() {
    assert!(stopped_at.unwrap().elapsed() < Duration::from_secs(15), "stop exceeded its grace");
}
`,
  },
  {
    path: ["crates", "burin-tui", "state", "src", "session_timeline.rs"],
    body: `use std::time::Duration;

#[cfg(test)]
mod tests {
    #[test]
    fn stream_latency_stays_inside_the_slo() {
        assert!(p95 < Duration::from_millis(100), "p95 was {p95:?}");
    }
}
`,
  },
  {
    path: ["crates", "burin-tui", "host", "src", "presence_keeper.rs"],
    body: `use std::time::Duration;

const REFRESH_INTERVAL: Duration = Duration::from_secs(30);

#[cfg(test)]
mod tests {
    #[test]
    fn the_deadline_sits_inside_one_interval() {
        assert!(deadline < REFRESH_INTERVAL, "deadline outside interval");
    }
}
`,
  },
  {
    path: [
      "crates",
      "burin-tui",
      "app",
      "tests",
      "agent_context_store_isolation.rs",
    ],
    // Mirrors the real assertion's condition, which is what the exemption is
    // anchored on. The ceiling is resolved from the budget registry by runner
    // tier rather than being a constant, so the condition names a local. If
    // this drifts from the registry entry the gate reports the fixture as an
    // unexempted offender and the entry as stale, which is the same pair the
    // real tree would report.
    body: `#[test]
fn the_prompt_stays_live() {
    assert!(self.elapsed < deadline, "too slow");
}
`,
  },
];

function fixtureTree(testBody) {
  const dir = mkdtempSync(join(tmpdir(), "wall-clock-gate-"));
  const testsDir = join(dir, "crates", "burin-tui", "app", "tests");
  mkdirSync(testsDir, { recursive: true });
  for (const source of EXEMPTED_SOURCES) {
    const full = join(dir, ...source.path);
    mkdirSync(dirname(full), { recursive: true });
    writeFileSync(full, source.body);
  }
  writeFileSync(join(testsDir, "probe.rs"), testBody);
  return dir;
}

const DURATION_VERDICT = `use std::time::{Duration, Instant};

#[test]
fn the_wait_returns_quickly() {
    let started = Instant::now();
    do_work();
    assert!(started.elapsed() < Duration::from_secs(1), "too slow");
}
`;

const ORDERING_VERDICT = `#[test]
fn the_caller_returned_only_after_the_work_finished() {
    let work = BlockedWork::new();
    assert!(work.finished_before_return(), "returned early");
}
`;

let failures = 0;
function check(label, condition, detail) {
  if (condition) {
    console.log(`ok   ${label}`);
    return;
  }
  failures += 1;
  console.error(`FAIL ${label}\n     ${detail}`);
}

// 1. The negative control. A verdict decided on a measured duration must fail
//    the gate, and the message must name the file so the author can find it.
{
  const dir = fixtureTree(DURATION_VERDICT);
  const { code, output } = runGate(dir);
  check(
    "a duration-based verdict fails the gate",
    code === 1 && output.includes("app/tests/probe.rs"),
    `exit=${code} output=${output}`,
  );
  rmSync(dir, { recursive: true, force: true });
}

// 2. The positive control. Without it, case 1 passes even if the gate rejects
//    every tree it is ever handed.
{
  const dir = fixtureTree(ORDERING_VERDICT);
  const { code, output } = runGate(dir);
  check(
    "an ordering verdict passes the gate",
    code === 0,
    `exit=${code} output=${output}`,
  );
  rmSync(dir, { recursive: true, force: true });
}

// 3. A scan that reached no sources must not report the same green as a clean
//    tree. This is the failure mode that let the gate sit unwired.
{
  const dir = mkdtempSync(join(tmpdir(), "wall-clock-gate-empty-"));
  const { code, output } = runGate(dir);
  check(
    "an empty scan is not a pass",
    code === 1 && output.includes("scanned 0 Rust sources"),
    `exit=${code} output=${output}`,
  );
  rmSync(dir, { recursive: true, force: true });
}

// 4. The repository itself passes, and the exemptions are anchored to
//    assertions that still exist. A stale exemption fails here too.
{
  const { code, output } = runGate(repoRoot);
  check(
    "the repository passes with every exemption still matching",
    code === 0 && output.includes("stated exception(s)"),
    `exit=${code} output=${output}`,
  );
}

if (failures > 0) {
  console.error(`\n${failures} wall-clock gate control(s) failed`);
  process.exit(1);
}
console.log("\nwall-clock verdict gate controls OK");
