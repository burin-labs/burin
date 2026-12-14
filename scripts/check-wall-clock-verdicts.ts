/**
 * Guard: no Rust test in this workspace decides its verdict on wall-clock
 * margin.
 *
 * A test that writes `assert!(started.elapsed() < BOUND)` cannot separate "the
 * caller honored its bound" from "this machine was not busy". The metadata
 * contended-write test passed alone, failed under its own crate's `--lib` run, and passed again under the
 * whole workspace, all on identical code. Under a loaded machine it failed 5
 * times out of 5. The other members of the family had the same defect and had
 * simply not fired yet.
 *
 * The fix is not a wider margin — a wider margin only moves the load at which
 * the instrument lies. It is asking the ordering question instead: did the
 * caller return while the work it was waiting on was still unfinished?
 * `burin_tui_util::test_gate::BlockedWork` answers that, and its verdict does
 * not move when the machine is loaded. Fixing the copies does not keep them
 * fixed. This gate does.
 */
import { existsSync, readdirSync, readFileSync } from "node:fs";
import { join, relative } from "node:path";

const root = process.cwd();
const crateRoot = join(root, "crates/burin-tui");

/** The module that owns the pattern. Its own tests exercise the primitive. */
const OWNER = "crates/burin-tui/util/src/test_gate.rs";

/**
 * Assertions that read a duration for a reason that is NOT a bounded-wait
 * verdict, each with the reason it is not.
 *
 * An entry that no longer matches fails too: a stale exemption is how a gate
 * quietly stops covering the thing it names.
 *
 * ANCHORED BY THE ASSERTION'S OWN TEXT, NOT BY LINE NUMBER. A line number
 * anchors an exemption to everything above it as well as to the assertion, so
 * any unrelated edit higher in the file breaks the gate on code nobody touched.
 * That is not hypothetical: one edit deleted three lines above the
 * liveness ceiling below, which moved it from 185 to 182, and the gate then
 * reported the same assertion as both a new offender and a stale exemption. The
 * `condition` is matched against the assertion's condition with whitespace
 * collapsed, so it survives reformatting and moves with the code it names.
 */
const EXEMPT: ReadonlyArray<{
  path: string;
  condition: string;
  reason: string;
}> = [
  {
    path: "crates/burin-tui/state/src/session_timeline.rs",
    condition: "p95 < Duration::from_millis(100)",
    reason:
      "A latency SLO, not a bound on a wait: 200 in-memory applies against a " +
      "100 ms p95 ceiling, four orders of magnitude above the work. The " +
      "durable form is a work counter rather than a clock; tracked separately.",
  },
  {
    path: "crates/burin-tui/app/tests/agent_context_store_isolation.rs",
    condition: "self.elapsed < deadline",
    reason:
      "A liveness ceiling on a spawned headless process, where no in-process " +
      "ordering signal exists. The ceiling is no longer a literal: it comes " +
      "from the critical-path budget registry, keyed on the runner tier, at " +
      "45 s paid and 150 s free against a healthy 20-25 s and 46-119 s. Sized " +
      "to catch the 63-80 s MCP plateau the incident produced on either class.",
  },
  {
    path: "crates/burin-tui/host/src/presence_keeper.rs",
    condition: "deadline < REFRESH_INTERVAL",
    reason:
      "Compares two declared constants, reading no clock: it proves the test's " +
      "own deadline still sits inside one refresh interval, which is what makes " +
      "the assertion below discriminate.",
  },
  {
    path: "crates/burin-tui/app/tests/build_output_directory.rs",
    condition: "stopped_at.unwrap().elapsed() < Duration::from_secs(15)",
    reason:
      "A liveness ceiling after SIGINT or SIGTERM reaches a spawned headless " +
      "process during preparation, where no in-process ordering signal exists. " +
      "The fixture first proves its real compiler probe reached a 45 s sleep; " +
      "the 15 s ceiling distinguishes stop from its 30 s preparation deadline. " +
      "Separate assertions require zero model calls, the typed stop reason, " +
      "and termination of both measured descendants through a nonempty census.",
  },
];

function rustSources(directory: string): string[] {
  // A missing crate root is the empty scan, not a crash. Letting `readdirSync`
  // throw here made the refusal below unreachable, so the one guard written to
  // stop an empty scan reading as a pass could never fire.
  if (!existsSync(directory)) return [];
  return readdirSync(directory, { recursive: true, withFileTypes: true })
    .filter(
      (entry) =>
        entry.isFile() &&
        entry.name.endsWith(".rs") &&
        !join(entry.parentPath, entry.name).includes(
          `${join(directory, "target")}/`,
        ),
    )
    .map((entry) => relative(root, join(entry.parentPath, entry.name)));
}

/**
 * Line numbers (1-based) that belong to test code: every line of a file under a
 * `tests/` directory, and the body of each `#[cfg(test)] mod` block elsewhere.
 *
 * Production code compares durations for real reasons; only a test verdict is
 * in scope.
 */
function testRegions(path: string, lines: string[]): Set<number> {
  const inScope = new Set<number>();
  if (path.includes("/tests/")) {
    lines.forEach((_line, index) => inScope.add(index + 1));
    return inScope;
  }
  for (let index = 0; index < lines.length; index += 1) {
    if (!/^\s*#\[cfg\(test\)\]/.test(lines[index])) continue;
    let cursor = index;
    while (cursor < lines.length && !/\bmod\s+\w+/.test(lines[cursor])) {
      cursor += 1;
      if (cursor > index + 3) break;
    }
    if (cursor >= lines.length || !/\bmod\s+\w+/.test(lines[cursor])) continue;
    let depth = 0;
    let opened = false;
    for (let body = cursor; body < lines.length; body += 1) {
      for (const character of lines[body]) {
        if (character === "{") {
          depth += 1;
          opened = true;
        } else if (character === "}") depth -= 1;
      }
      inScope.add(body + 1);
      if (opened && depth <= 0) break;
    }
  }
  return inScope;
}

/** Names declared `Duration` in this file, so a const bound is recognized. */
function durationConstants(source: string): string[] {
  return [...source.matchAll(/\b(?:const|static)\s+(\w+)\s*:\s*Duration\b/g)].map(
    (match) => match[1],
  );
}

/**
 * Split a macro's arguments on commas that are not inside brackets or a string
 * literal, so the condition can be read apart from the failure message.
 */
function topLevelArguments(argumentList: string): string[] {
  const parts: string[] = [];
  let depth = 0;
  let quoted = false;
  let escaped = false;
  let current = "";
  for (const character of argumentList) {
    if (quoted) {
      if (escaped) escaped = false;
      else if (character === "\\") escaped = true;
      else if (character === '"') quoted = false;
      continue;
    }
    if (character === '"') {
      quoted = true;
      continue;
    }
    if ("([{".includes(character)) depth += 1;
    else if (")]}".includes(character)) depth -= 1;
    if (character === "," && depth === 0) {
      parts.push(current);
      current = "";
      continue;
    }
    current += character;
  }
  parts.push(current);
  return parts;
}

/** Collapse whitespace so an exemption survives reformatting. */
function normalize(condition: string): string {
  return condition.trim().replace(/\s+/g, " ");
}

/**
 * Assertions whose truth depends on a measured duration.
 *
 * Reads the whole macro invocation, not one line, because the family is written
 * across several lines as often as not.
 */
function wallClockVerdicts(
  path: string,
): Array<{ line: number; condition: string }> {
  const source = readFileSync(join(root, path), "utf8");
  const lines = source.split("\n");
  const inScope = testRegions(path, lines);
  if (inScope.size === 0) return [];
  const constants = durationConstants(source);
  const found: Array<{ line: number; condition: string }> = [];

  const invocation = /\bassert(?:_eq|_ne)?!\s*\(/g;
  let match: RegExpExecArray | null;
  while ((match = invocation.exec(source)) !== null) {
    const line = source.slice(0, match.index).split("\n").length;
    if (!inScope.has(line)) continue;
    let depth = 1;
    let cursor = invocation.lastIndex;
    while (cursor < source.length && depth > 0) {
      if (source[cursor] === "(") depth += 1;
      else if (source[cursor] === ")") depth -= 1;
      cursor += 1;
    }
    // The failure message names the duration in most of these asserts without
    // the verdict depending on it. Read the condition, not the prose.
    const conditionArity = match[0].includes("assert!") ? 1 : 2;
    const argument = topLevelArguments(
      source.slice(invocation.lastIndex, cursor - 1),
    )
      .slice(0, conditionArity)
      .join(",");
    if (!/[<>]/.test(argument)) continue;
    const readsAClock =
      /\belapsed\b/.test(argument) ||
      /\bDuration::from_/.test(argument) ||
      constants.some((name) => new RegExp(`\\b${name}\\b`).test(argument));
    if (readsAClock) found.push({ line, condition: normalize(argument) });
  }
  return found;
}

const sources = rustSources(crateRoot).filter((path) => path !== OWNER);
const offenders = sources
  .map((path) => ({ path, lines: wallClockVerdicts(path) }))
  .filter((entry) => entry.lines.length > 0);

// A gate that scanned nothing reports the same green as a clean tree.
if (sources.length === 0) {
  console.error(
    "Wall-clock verdict check scanned 0 Rust sources. Run it from the " +
      "repository root; an empty scan is not a pass.",
  );
  process.exit(1);
}

const exempt = new Set(
  EXEMPT.map((entry) => `${entry.path}\u0000${normalize(entry.condition)}`),
);
const failures: string[] = [];
for (const { path, lines } of offenders) {
  for (const { line, condition } of lines) {
    if (exempt.has(`${path}\u0000${condition}`)) continue;
    failures.push(
      `${path}:${line} decides a test verdict on a measured duration. A busy ` +
        `machine and a real regression produce the same result through one ` +
        `path. Assert the ordering instead with ` +
        `burin_tui_util::test_gate::BlockedWork — did the caller return while ` +
        `the blocked work was unfinished — or the typed decision the path made. ` +
        `If this really is a liveness ceiling with no in-process signal, add it ` +
        `to EXEMPT in scripts/check-wall-clock-verdicts.ts with the reason.`,
    );
  }
}
for (const entry of EXEMPT) {
  const wanted = normalize(entry.condition);
  const stillThere = offenders.some(
    (offender) =>
      offender.path === entry.path &&
      offender.lines.some((found) => found.condition === wanted),
  );
  if (!stillThere) {
    failures.push(
      `${entry.path} no longer contains an exempted duration assertion ` +
        `\`${entry.condition}\`. Remove or re-point the stale exemption so this ` +
        `gate keeps covering what it claims to.`,
    );
  }
}

if (failures.length > 0) {
  console.error("Wall-clock verdict check failed:");
  for (const failure of failures) {
    console.error(`  - ${failure}`);
  }
  process.exit(1);
}

console.log(
  `Wall-clock verdict check OK: ${sources.length} Rust sources scanned, ` +
    `${EXEMPT.length} stated exception(s)`,
);
