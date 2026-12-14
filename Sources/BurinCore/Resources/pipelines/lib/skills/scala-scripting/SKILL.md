---
name: scala-scripting
short: Use sbt/Mill layout, ScalaTest/MUnit patterns, sealed-trait ADT exhaustiveness, and immutable case classes for Scala projects.
description: Scala project guidance for build tools, testing, ADTs, and JSON round-trip self-consistency.
when-to-use: The repository contains Scala source, build.sbt, build.sc, or Scala tests.
targets: scala >=3
user-invocable: false
disable-model-invocation: false
allowed-tools: ["*"]
---

# Scala Scripting

Follow the build tool's source/test layout and prefer immutable, exhaustive code.

- Source under `src/main/scala/`, tests under `src/test/scala/` (sbt) — match the
  existing module/package layout and `package` declarations of neighboring files.
  Mill projects use `foo/src/` and `foo/test/src/`.
- Tests most often use ScalaTest: extend a style trait such as `AnyFunSuite` and
  use matchers, e.g.

  ```scala
  import org.scalatest.funsuite.AnyFunSuite
  import org.scalatest.matchers.should.Matchers

  class WidgetSuite extends AnyFunSuite with Matchers {
    test("normalize collapses whitespace") {
      Widget.normalize("  a  b  ") shouldBe "a b"
    }
  }
  ```

  Some repos use MUnit (`class WidgetSuite extends munit.FunSuite { test("...") { assertEquals(...) } }`),
  `AnyFlatSpec`, or Specs2 — match the neighboring test file's framework and style.
- Model data with immutable `case class`es and `sealed trait` ADTs. When you add
  a case to a sealed hierarchy, update EVERY `match` over it. The compiler's
  exhaustiveness check is the contract, and a non-exhaustive match is a warning
  that often signals a real missing branch.
- When a task asks for serialization or tests around an existing ADT, inspect the
  existing `Rule`/`Condition`/`Fact`-style source first and use those exact
  constructors. Do not create replacement domain-model files just to make a test
  compile unless the compiler proves the type is genuinely absent.
- JSON without a new dependency: Scala 3 has no built-in JSON parser. Hard ban:
  never import `scala.util.parsing.json.{JSON, ...}` or
  `scala.util.parsing.json.JSON`; that Scala 2 stdlib package is removed in
  Scala 3. `scala-parser-combinators` is not a JSON replacement. Do NOT add
  circe/play-json/upickle or any other JSON library for a small JSON feature —
  only reuse a dependency already declared in `build.sbt`. Otherwise write a tiny
  local encoder/parser (plain `String` building plus pattern matching over the
  closed ADT) that compiles under the project's Scala version.
- For nested hand-rolled JSON, make the parser structural before mapping it to
  the ADT. Use a tiny scanner or AST that tracks quoted strings, escapes,
  object/array depth, and top-level delimiters. Do not parse nested objects or
  arrays with non-greedy regexes, `split(",")`, `lastIndexOf(']')`, or
  `Map[String, String]` shortcuts. Those break as soon as composite rules,
  nested conditions, or escaped string values appear.
- JSON round-trip self-consistency: when a type has both an encoder and a decoder,
  the invariant a test should assert is `decode(encode(x)) == x`. Prefer round-trip
  assertions over hand-written expected JSON strings — they survive field
  reordering and stay honest.
- Verification: `sbt test` for the suite, `sbt "testOnly *WidgetSuite"` for a
  focused run, `sbt "testOnly *WidgetSuite -- -z bar"` to narrow to a single test
  by name, `sbt compile` for a fast type-check. Mill projects use
  `mill <module>.test` (or `./mill foo.test`) / `mill <module>.compile`. Match
  whichever build file (`build.sbt` vs `build.sc`) the repo ships.
- Avoid `build.sbt` edits unless the repository already uses the needed
  dependency or verification proves it is unavoidable. When a build edit is
  required, preserve existing declarations such as `val scala3Version`,
  `ThisBuild / scalaVersion`, `lazy val root`, and the existing
  `libraryDependencies` block.
- Prefer `val` over `var`, expressions over statements, and `Option`/`Either` over
  nulls and exceptions. Do not add a new dependency to the build unless the task
  demands it.
