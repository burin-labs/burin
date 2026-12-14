#!/usr/bin/env -S node --experimental-strip-types --no-warnings

// Grounding-card freshness guard.
//
// The eager language-authoring block injects language SKILL cards whose code snippets
// claim specific, version-pinned toolchain APIs (Zig 0.16 stdlib moves, the
// Scala 3 JSON hard-ban, the macOS IOKit power-source symbols, Go raw-string
// rules). When a future toolchain bump moves one of those APIs, the card keeps
// shipping the now-stale snippet to every agent run and silently misleads the
// model.
//
// This guard machine-checks the FALSIFIABLE claims in each card against the
// actually-installed toolchain. It is the durable safety prerequisite for
// serving that block by default: a moved API
// fails loudly here instead of degrading convergence in the field.
//
// Design: skip-safe. Any language whose toolchain is not installed is reported
// as "SKIP <lang>: <tool> not found" and never fails the run, so the guard can
// run on CI runners that lack some toolchains and enforce only what the current
// machine can actually verify.
//
// Languages WITHOUT version-pinned, falsifiable API claims (Rust, Python,
// TypeScript, Kotlin per the card audit) carry no checks — adding hollow checks
// there would be duct tape, not grounding.

import { execFileSync, spawnSync } from "node:child_process";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { fileURLToPath } from "node:url";

const SCRIPT_DIR = path.dirname(fileURLToPath(import.meta.url));
const ROOT_DIR = path.resolve(SCRIPT_DIR, "..");
const SKILLS_DIR = path.join(
  ROOT_DIR,
  "Sources",
  "BurinCore",
  "Resources",
  "pipelines",
  "lib",
  "skills",
);

// ---- result model ----------------------------------------------------------

interface CheckOutcome {
  lang: string;
  status: "pass" | "skip" | "fail";
  detail: string;
}

function cardPath(slug: string): string {
  return path.join(SKILLS_DIR, `${slug}-scripting`, "SKILL.md");
}

function readCard(slug: string): string {
  return fs.readFileSync(cardPath(slug), "utf8");
}

// Extract fenced code blocks for a given language tag (```lang ... ```).
function fencedBlocks(markdown: string, lang: string): string[] {
  const blocks: string[] = [];
  const fence = new RegExp("```" + lang + "\\n([\\s\\S]*?)```", "g");
  let match: RegExpExecArray | null;
  while ((match = fence.exec(markdown)) !== null) {
    blocks.push(match[1]);
  }
  return blocks;
}

function which(tool: string): boolean {
  const probe = spawnSync(
    process.platform === "win32" ? "where" : "which",
    [tool],
    {
      stdio: "ignore",
    },
  );
  return probe.status === 0;
}

function mkdtemp(prefix: string): string {
  return fs.mkdtempSync(path.join(os.tmpdir(), prefix));
}

// ---- Zig --------------------------------------------------------------------

// The card's Zig snippets are FRAGMENTS — many are deliberately-WRONG examples
// or carry `...` placeholders and undeclared symbols (`T`, `Schema`, `bytes`),
// so compiling a markdown block verbatim is not meaningful. Two checks instead:
//
//   1. Verbatim: every self-contained multiline-string (`\\`) snippet the card
//      shows as the RIGHT shape must compile as written (guards the card's
//      central "use `\\`, not `"..." ++`" claim against a syntax change).
//   2. Curated API table: each RIGHT 0.16 stdlib idiom the card teaches is
//      exercised as a real `test` and must compile against installed `zig`.
//      This is what catches a 0.16 -> 0.17 bump that moves ArrayList back to
//      managed, drops `std.Io.Dir.cwd()`, renames `trimStart`, etc.

const ZIG_API_CLAIMS: { name: string; body: string }[] = [
  {
    name: "ArrayList is unmanaged (allocator per call)",
    body: `
    const allocator = std.testing.allocator;
    var list: std.ArrayList(u8) = .empty;
    defer list.deinit(allocator);
    try list.append(allocator, 1);
    const owned = try list.toOwnedSlice(allocator);
    defer allocator.free(owned);`,
  },
  {
    name: "StringHashMap is managed (.init(allocator), .deinit() no allocator)",
    body: `
    const allocator = std.testing.allocator;
    var m = std.StringHashMap(u32).init(allocator);
    defer m.deinit();
    try m.put("k", 1);
    var it = m.iterator();
    while (it.next()) |e| {
        _ = e.key_ptr.*;
        _ = e.value_ptr.*;
    }`,
  },
  {
    // Grounds the zig-for-loop-index-capture card: the index is NOT a free
    // second capture in 0.16 — `for (xs) |x, i|` errors with "extra capture in
    // for loop"; the index comes from an explicit `0..` range operand. If a
    // toolchain bump restores the free index capture, this claim breaks and the
    // card must be revisited.
    name: "for-loop index comes from a 0.. range operand (not a free second capture)",
    body: `
    const items = [_]u32{ 10, 20, 30 };
    var sum: usize = 0;
    for (items, 0..) |item, idx| {
        sum += item + idx;
    }
    try std.testing.expect(sum > 0);
    // Two slices in lockstep: one operand per capture, no extra capture.
    const keys = [_]u8{ 'a', 'b' };
    const vals = [_]u8{ 1, 2 };
    for (keys, vals) |k, v| {
        _ = k;
        _ = v;
    }`,
  },
  {
    name: "std.json.ArrayHashMap is driven through the inner .map",
    body: `
    const allocator = std.testing.allocator;
    const Section = struct { n: u32 = 0 };
    var sections: std.json.ArrayHashMap(Section) = .{};
    defer sections.deinit(allocator);
    try sections.map.put(allocator, "s", .{ .n = 1 });
    const found = sections.map.get("s");
    _ = found;
    var it = sections.map.iterator();
    while (it.next()) |kv| {
        _ = kv.key_ptr.*;
        _ = kv.value_ptr.*;
    }`,
  },
  {
    // Grounds the zig-hashmap-no-size-field card: the live entry count is the
    // `count()` METHOD on every map flavour, not a `.size` field. If a toolchain
    // bump adds a `.size` field (or removes `count()`), this claim breaks and the
    // card must be revisited. (Verified vs zig 0.16.0.)
    name: "map entry count is count(), not a .size field",
    body: `
    const allocator = std.testing.allocator;
    var m = std.StringHashMap(u32).init(allocator);
    defer m.deinit();
    try m.put("k", 1);
    try std.testing.expectEqual(@as(usize, 1), m.count());
    var am: std.json.ArrayHashMap(u32) = .{};
    defer am.deinit(allocator);
    try am.map.put(allocator, "k", 1);
    try std.testing.expectEqual(@as(usize, 1), am.map.count());`,
  },
  {
    // Grounds the zig-tagname-not-meta-tagtostring card: @tagName is the builtin
    // that yields an enum/union tag's name (there is no std.meta.tagToString), and
    // std.meta.stringToEnum is the inverse. If a toolchain bump adds
    // std.meta.tagToString or removes @tagName / stringToEnum, this claim breaks
    // and the card must be revisited. (Verified vs zig 0.16.0.)
    name: "@tagName yields a tag name; std.meta.stringToEnum is the inverse",
    body: `
    const Color = enum { red, green, blue };
    const name = @tagName(Color.green);
    try std.testing.expect(std.mem.eql(u8, name, "green"));
    const parsed = std.meta.stringToEnum(Color, "blue") orelse return error.BadTag;
    try std.testing.expect(parsed == .blue);`,
  },
  {
    name: "raw std.json.Value: parse slice, access object field BY VALUE, coerce scalar",
    body: `
    const bytes =
        \\\\{ "name": "srv", "port": 8080, "on": true }
    ;
    var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, bytes, .{});
    defer parsed.deinit();
    const root: std.json.Value = parsed.value; // bind it — there is no implicit \`root\`
    // .object.get(key) returns ?Value BY VALUE; check the tag, never dereference (\`.*\`):
    const port_v = root.object.get("port") orelse return error.Missing;
    try std.testing.expect(port_v == .integer); // tag check, not \`port_v.*\`
    const port: i64 = port_v.integer; // coerce the scalar out of the union field
    try std.testing.expectEqual(@as(i64, 8080), port);
    const name_v = root.object.get("name") orelse return error.Missing;
    try std.testing.expect(std.mem.eql(u8, name_v.string, "srv"));`,
  },
  {
    name: "multiline JSON string: \\\\ lines, } is content, ; terminates on its own line",
    body: `
    const schema_json =
        \\\\{
        \\\\  "sections": { "server": { "required_keys": ["host"] } }
        \\\\}
    ;
    var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, schema_json, .{});
    defer parsed.deinit();
    try std.testing.expect(parsed.value == .object);`,
  },
  {
    name: "std.json.parseFromSliceLeaky into an arena returns T directly",
    body: `
    const allocator = std.testing.allocator;
    const Schema = struct { name: []const u8 = "" };
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const parsed = try std.json.parseFromSliceLeaky(
        Schema,
        arena.allocator(),
        "{\\"name\\": \\"x\\"}",
        .{ .ignore_unknown_fields = true },
    );
    _ = parsed;`,
  },
  {
    name: "DebugAllocator replaces GeneralPurposeAllocator",
    body: `
    var dbg: std.heap.DebugAllocator(.{}) = .init;
    defer _ = dbg.deinit();
    _ = dbg.allocator();`,
  },
  {
    name: "trimStart/trimEnd (the renamed trimLeft/trimRight)",
    body: `
    _ = std.mem.trimStart(u8, "  x", " ");
    _ = std.mem.trimEnd(u8, "x  ", " ");
    _ = std.mem.trim(u8, " x ", " ");`,
  },
  {
    name: "File I/O moved to std.Io.Dir threading an io instance",
    body: `
    var dbg: std.heap.DebugAllocator(.{}) = .init;
    defer _ = dbg.deinit();
    var threaded: std.Io.Threaded = .init(dbg.allocator(), .{});
    defer threaded.deinit();
    const io = threaded.io();
    const dir = std.Io.Dir.cwd();
    _ = dir;
    _ = io;`,
  },
  {
    // Grounds the const-correctness card + SKILL section: a method declared
    // `fn(self: *Self, ...)` (mutating: deinit/put/append) needs a MUTABLE
    // pointer receiver. Calling it on a value reached through a `const` handle
    // (by-value param, or `*const T`) is `expected type '*T', found '*const T'`
    // (`cast discards const qualifier`). The RIGHT shape — take a `*T` and pass
    // `&x` — must compile; if a toolchain bump changed receiver/const rules this
    // claim breaks and the card must be revisited. (Verified vs zig 0.16.0.)
    name: "const-correctness: a *Self mutating method needs a *T (mutable pointer) param",
    body: `
    const allocator = std.testing.allocator;
    const Bag = struct {
        list: std.ArrayList(u8),
        // mutates -> self is *Self; a caller must hold a *Bag (mutable pointer).
        fn deinit(self: *@This(), a: std.mem.Allocator) void {
            self.list.deinit(a);
        }
    };
    // RIGHT: take *Bag where the mutation happens; the caller passes &bag.
    const release = struct {
        fn call(b: *Bag, a: std.mem.Allocator) void {
            b.deinit(a);
        }
    }.call;
    var bag: Bag = .{ .list = .empty };
    try bag.list.append(allocator, 1);
    release(&bag, allocator);`,
  },
  {
    // Grounds the zig-stray-semicolon-after-block card + SKILL section: a
    // block-form statement (errdefer/defer/if/while/for/switch) ENDS at its `}`
    // and takes NO trailing `;`; the RIGHT shape (no semicolon after the brace)
    // must compile. Verified against zig 0.16.0: adding a `;` after any of these
    // braces is `error: expected statement, found ';'`. If a toolchain bump made
    // a trailing `;` legal, this claim still compiles but the card's WRONG example
    // would stop erroring — the negative is asserted in the harn mechanism test.
    name: "block-form statements (errdefer/defer/if/while/for/switch) take NO trailing ;",
    body: `
    const items = [_]u8{ 1, 2, 3 };
    var sum: usize = 0;
    errdefer {
        sum = 0;
    }
    defer {
        sum += 0;
    }
    if (items.len > 0) {
        sum += 1;
    }
    var i: usize = 0;
    while (i < items.len) : (i += 1) {
        sum += items[i];
    }
    for (items) |x| {
        sum += x;
    }
    switch (items[0]) {
        else => {
            sum += 1;
        },
    }
    try std.testing.expect(sum > 0);`,
  },
  {
    // Grounds the zig-shadowing-forbidden card + SKILL section: the RIGHT shape
    // gives every inner binding (param / local / capture) a name DISTINCT from
    // the outer \`config\`/\`item\` declarations, so it compiles. Verified against
    // zig 0.16.0: reusing any of those names is \`<kind> shadows declaration of
    // 'X'\`. The negative (shadowing IS an error) is asserted in the harn test.
    name: "no shadowing: inner param/local/capture must use names distinct from outer decls",
    body: `
    const config: u32 = 7;
    const item: u32 = 9;
    const apply = struct {
        fn call(cfg: u32) u32 { // param distinct from outer \`config\`
            return cfg + config;
        }
    }.call;
    const xs = [_]u32{ 1, 2 };
    var total: u32 = item; // local distinct from outer \`item\`
    for (xs) |entry| { // capture distinct from outer \`item\`
        total += entry;
    }
    try std.testing.expect(apply(1) + total > 0);`,
  },
  {
    // Grounds the zig-error-set-mismatch card + SKILL section: the RIGHT fix is an
    // INFERRED error set (\`!T\`, no named set) that includes whatever the body
    // returns, OR a widened named set listing every returned error — both must
    // compile. Verified against zig 0.16.0: a named set that omits a returned
    // error is \`expected type 'error{...}!T', found ...\` + note \`not a member of
    // destination error set\`. The negative is asserted in the harn mechanism test.
    name: "error sets: inferred !T includes returned errors; a widened named set also unifies",
    body: `
    const WideError = error{ OutOfRange, NotFound };
    const helpers = struct {
        // FIX A: inferred set — leading \`!\`, no named set; infers \`error.NotFound\`.
        fn inferred(flag: bool) !u32 {
            if (flag) return error.NotFound;
            return 1;
        }
        // FIX B: widened named set that lists the returned error.
        fn named(flag: bool) WideError!u32 {
            if (flag) return error.NotFound;
            return 2;
        }
    };
    try std.testing.expectError(error.NotFound, helpers.inferred(true));
    try std.testing.expectError(error.NotFound, helpers.named(true));
    try std.testing.expectEqual(@as(u32, 1), try helpers.inferred(false));`,
  },
];

// A multiline-string snippet is self-contained when it is just a `const NAME =`
// bound to a `\\` literal — extractable and compilable on its own. WRONG/`...`
// fragments are excluded by these shape gates (logged, not failed).
function selfContainedMultilineSnippets(
  card: string,
): { source: string; reason?: string }[] {
  const out: { source: string; reason?: string }[] = [];
  for (const block of fencedBlocks(card, "zig")) {
    const hasMultiline = /^\s*\\\\/m.test(block);
    if (!hasMultiline) continue;
    if (/WRONG|error:/.test(block)) {
      out.push({
        source: block,
        reason: "contains a WRONG/error example, not the RIGHT shape",
      });
      continue;
    }
    if (/\.\.\.|\bSchema\b|\btry Schema\.load\b/.test(block)) {
      out.push({
        source: block,
        reason: "references undeclared symbols (Schema.load / ...)",
      });
      continue;
    }
    if (!/^\s*const\s+\w+\s*=/.test(block)) {
      out.push({
        source: block,
        reason: "not a self-contained top-level `const NAME =` declaration",
      });
      continue;
    }
    out.push({ source: block });
  }
  return out;
}

function checkZig(): CheckOutcome {
  if (!which("zig")) {
    return {
      lang: "zig",
      status: "skip",
      detail: "SKIP zig: zig not found on PATH",
    };
  }
  const card = readCard("zig");
  const dir = mkdtemp("grounding-zig-");
  try {
    // (1) curated API claims
    const apiTests = ZIG_API_CLAIMS.map(
      (c, i) => `test "api-claim ${i}: ${c.name}" {${c.body}\n}`,
    ).join("\n\n");
    const apiFile = path.join(dir, "api_claims_test.zig");
    fs.writeFileSync(apiFile, `const std = @import("std");\n\n${apiTests}\n`);
    const apiRun = spawnSync("zig", ["test", apiFile], { encoding: "utf8" });
    if (apiRun.status !== 0) {
      return {
        lang: "zig",
        status: "fail",
        detail:
          `card ${cardPath("zig")}: a Zig 0.16 API claim no longer compiles against ` +
          `installed zig.\n${apiRun.stderr || apiRun.stdout}`,
      };
    }

    // (2) verbatim self-contained multiline-string snippets. These are bare
    // top-level `const NAME = \\...;` declarations, so they compile at file
    // scope via `build-obj` (an unused container-level const is legal Zig —
    // unused *locals* are not, which is why we do not wrap them in a test).
    const snippets = selfContainedMultilineSnippets(card);
    let verbatimChecked = 0;
    let verbatimSkipped = 0;
    for (const [idx, snippet] of snippets.entries()) {
      if (snippet.reason) {
        verbatimSkipped += 1;
        process.stdout.write(
          `  zig: skip multiline snippet #${idx} (${snippet.reason})\n`,
        );
        continue;
      }
      const file = path.join(dir, `multiline_${idx}.zig`);
      fs.writeFileSync(
        file,
        `const std = @import("std");\n${snippet.source}\n`,
      );
      const run = spawnSync(
        "zig",
        [
          "build-obj",
          file,
          "-femit-bin=" + path.join(dir, `multiline_${idx}.o`),
        ],
        { encoding: "utf8" },
      );
      if (run.status !== 0) {
        return {
          lang: "zig",
          status: "fail",
          detail:
            `card ${cardPath("zig")}: multiline-string snippet #${idx} no longer compiles ` +
            `(the "use \\\\ not \\"...\\" ++" claim is stale).\n${run.stderr || run.stdout}`,
        };
      }
      verbatimChecked += 1;
    }

    return {
      lang: "zig",
      status: "pass",
      detail:
        `${ZIG_API_CLAIMS.length} API claims + ${verbatimChecked} verbatim multiline ` +
        `snippets compiled (${verbatimSkipped} fragment(s) excluded by shape).`,
    };
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
}

// ---- Scala ------------------------------------------------------------------

// Negative check: the card's central hard-ban is "never import
// scala.util.parsing.json.JSON — removed in Scala 3". Assert that importing it
// FAILS to compile with an [E008] not-found error. We assert on compile-FAILURE
// + the [E008] marker, not exact wording, so a cosmetic message change does not
// flip the guard.
function checkScala(): CheckOutcome {
  if (!which("scalac")) {
    return {
      lang: "scala",
      status: "skip",
      detail: "SKIP scala: scalac not found on PATH",
    };
  }
  // Confirm the card still makes the ban claim it is guarding.
  const card = readCard("scala");
  if (!card.includes("scala.util.parsing.json")) {
    return {
      lang: "scala",
      status: "fail",
      detail: `card ${cardPath("scala")}: expected the scala.util.parsing.json hard-ban claim, but it is gone.`,
    };
  }
  const dir = mkdtemp("grounding-scala-");
  try {
    const file = path.join(dir, "BannedJson.scala");
    fs.writeFileSync(
      file,
      "import scala.util.parsing.json.JSON\nobject BannedJson { val j = JSON }\n",
    );
    const run = spawnSync("scalac", ["-d", dir, file], { encoding: "utf8" });
    const out = `${run.stdout}${run.stderr}`;
    if (run.status === 0) {
      return {
        lang: "scala",
        status: "fail",
        detail:
          `card ${cardPath("scala")}: importing scala.util.parsing.json.JSON COMPILED — ` +
          `the card's hard-ban is stale; this Scala toolchain ships the package again.`,
      };
    }
    if (!out.includes("[E008]")) {
      return {
        lang: "scala",
        status: "fail",
        detail:
          `card ${cardPath("scala")}: import failed but NOT with the expected [E008] not-found ` +
          `error; the failure mode changed and the card claim needs review.\n${out}`,
      };
    }
    return {
      lang: "scala",
      status: "pass",
      detail:
        "scala.util.parsing.json.JSON import fails with [E008] as the card claims.",
    };
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
}

// ---- Swift (macOS IOKit symbols) -------------------------------------------

// The Swift card names IOKit power-source symbols that DO exist and ones the
// model HALLUCINATES that DO NOT. Verify both sets against the active SDK's
// IOPSKeys.h / IOPowerSources.h headers (a grep, no compile needed — these are
// C macro/extern constant names).
const SWIFT_SYMBOLS_PRESENT = [
  "kIOPSCurrentCapacityKey",
  "kIOPSMaxCapacityKey",
  "kIOPSIsChargingKey",
  "kIOPSPowerSourceStateKey",
  "kIOPSBatteryHealthKey",
  "kIOPSTimeToEmptyKey",
  "kIOPSGoodValue",
  "kIOPSFairValue",
  "kIOPSPoorValue",
  "kIOPSBatteryPowerValue",
];
const SWIFT_SYMBOLS_ABSENT = [
  "kIOPSCycleCountKey",
  "kIOPSBatteryHealthGoodValue",
  "kIOPSBatteryHealthFairValue",
  "kIOPSBatteryHealthPoorValue",
];

function activeSdkPath(): string | null {
  if (!which("xcrun")) return null;
  try {
    return execFileSync("xcrun", ["--show-sdk-path"], {
      encoding: "utf8",
    }).trim();
  } catch {
    return null;
  }
}

function checkSwift(): CheckOutcome {
  if (process.platform !== "darwin") {
    return {
      lang: "swift",
      status: "skip",
      detail: "SKIP swift: IOKit symbol check is macOS-only",
    };
  }
  const sdk = activeSdkPath();
  if (!sdk) {
    return {
      lang: "swift",
      status: "skip",
      detail: "SKIP swift: xcrun/SDK not found",
    };
  }
  const psDir = path.join(
    sdk,
    "System",
    "Library",
    "Frameworks",
    "IOKit.framework",
    "Versions",
    "A",
    "Headers",
    "ps",
  );
  const keysHeader = path.join(psDir, "IOPSKeys.h");
  const sourcesHeader = path.join(psDir, "IOPowerSources.h");
  if (!fs.existsSync(keysHeader) || !fs.existsSync(sourcesHeader)) {
    return {
      lang: "swift",
      status: "skip",
      detail: `SKIP swift: IOKit ps headers not found under ${psDir}`,
    };
  }
  const headerText =
    fs.readFileSync(keysHeader, "utf8") +
    fs.readFileSync(sourcesHeader, "utf8");
  const wronglyAbsent = SWIFT_SYMBOLS_PRESENT.filter(
    (s) => !headerText.includes(s),
  );
  const wronglyPresent = SWIFT_SYMBOLS_ABSENT.filter((s) =>
    headerText.includes(s),
  );
  if (wronglyAbsent.length > 0 || wronglyPresent.length > 0) {
    const parts: string[] = [];
    if (wronglyAbsent.length > 0) {
      parts.push(
        `card claims these IOPS symbols EXIST but they are NOT in the active SDK: ${wronglyAbsent.join(", ")}`,
      );
    }
    if (wronglyPresent.length > 0) {
      parts.push(
        `card claims these IOPS symbols do NOT exist but the active SDK now ships them: ${wronglyPresent.join(", ")}`,
      );
    }
    return {
      lang: "swift",
      status: "fail",
      detail: `card ${cardPath("swift")}: ${parts.join("; ")}`,
    };
  }
  return {
    lang: "swift",
    status: "pass",
    detail:
      `${SWIFT_SYMBOLS_PRESENT.length} present + ${SWIFT_SYMBOLS_ABSENT.length} absent IOPS ` +
      `symbol claims verified against ${path.basename(sdk)}.`,
  };
}

// ---- Go ---------------------------------------------------------------------

// Two claims: a backtick raw-string literal spanning real newlines COMPILES;
// the same content in a `"..."` interpreted literal with a literal newline does
// NOT. Assert on build success / build-failure, not exact error wording (the
// card has a cosmetic wording note we also keep honest).
function checkGo(): CheckOutcome {
  if (!which("go")) {
    return {
      lang: "go",
      status: "skip",
      detail: "SKIP go: go not found on PATH",
    };
  }
  const dir = mkdtemp("grounding-go-");
  try {
    // RIGHT: backtick raw string with embedded newlines must build.
    const rawDir = path.join(dir, "raw");
    fs.mkdirSync(rawDir);
    fs.writeFileSync(
      path.join(rawDir, "raw.go"),
      'package raw\n\nvar payload = `{\n  "a": 1,\n  "b": 2\n}`\n\nvar _ = payload\n',
    );
    const rawRun = spawnSync("go", ["build", "./raw/raw.go"], {
      cwd: dir,
      encoding: "utf8",
    });
    if (rawRun.status !== 0) {
      return {
        lang: "go",
        status: "fail",
        detail:
          `card ${cardPath("go")}: a backtick raw-string with embedded newlines FAILED to build, ` +
          `contradicting the card.\n${rawRun.stderr || rawRun.stdout}`,
      };
    }

    // WRONG: interpreted "..." literal with a real newline must NOT build.
    const badDir = path.join(dir, "bad");
    fs.mkdirSync(badDir);
    fs.writeFileSync(
      path.join(badDir, "bad.go"),
      'package bad\n\nvar payload = "{\n}"\n',
    );
    const badRun = spawnSync("go", ["build", "./bad/bad.go"], {
      cwd: dir,
      encoding: "utf8",
    });
    if (badRun.status === 0) {
      return {
        lang: "go",
        status: "fail",
        detail:
          `card ${cardPath("go")}: a "..." interpreted literal with a real newline BUILT — ` +
          `the card's "cannot hold a raw newline" claim is stale.`,
      };
    }
    return {
      lang: "go",
      status: "pass",
      detail:
        'backtick raw-string builds; newline-in-"..." literal fails to build, as the card claims.',
    };
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
}

// ---- main -------------------------------------------------------------------

function main(): void {
  // The audit confirmed Rust/Python/TypeScript/Kotlin cards carry no
  // version-pinned, falsifiable API claims, so they are intentionally not
  // checked. Record that so the absence is documented, not forgotten.
  const noCheckLangs = ["rust", "python", "typescript", "kotlin"];

  const outcomes: CheckOutcome[] = [
    checkZig(),
    checkScala(),
    checkSwift(),
    checkGo(),
  ];

  for (const o of outcomes) {
    if (o.status === "pass") {
      process.stdout.write(`PASS ${o.lang}: ${o.detail}\n`);
    } else if (o.status === "skip") {
      process.stdout.write(`${o.detail}\n`);
    } else {
      process.stderr.write(`FAIL ${o.lang}: ${o.detail}\n`);
    }
  }

  process.stdout.write(
    `no falsifiable API claims (audit): ${noCheckLangs.join(", ")} — not checked.\n`,
  );

  const failures = outcomes.filter((o) => o.status === "fail");
  const passes = outcomes.filter((o) => o.status === "pass");
  const skips = outcomes.filter((o) => o.status === "skip");

  if (failures.length > 0) {
    process.stderr.write(
      `check-grounding-cards: ${failures.length} STALE card(s) — a SKILL snippet no longer ` +
        `matches the installed toolchain. Fix the card before serving it eagerly.\n`,
    );
    process.exit(1);
  }

  process.stdout.write(
    `check-grounding-cards ok: ${passes.length} verified, ${skips.length} skipped (toolchain not installed).\n`,
  );
}

main();
