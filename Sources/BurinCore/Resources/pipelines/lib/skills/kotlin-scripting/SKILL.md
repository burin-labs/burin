---
name: kotlin-scripting
short: Use Gradle/Maven layout, JUnit5/Kotest patterns, immutable data classes (copy not mutate), and null-safety for Kotlin projects.
description: Kotlin project guidance for build tools, JUnit5 testing, data classes, and null-safety discipline.
when-to-use: The repository contains Kotlin source, build.gradle(.kts), pom.xml, or Kotlin tests.
user-invocable: false
disable-model-invocation: false
allowed-tools: ["*"]
---

# Kotlin Scripting

Follow the Gradle/Maven module layout and prefer immutable, null-safe code.

- Source under `src/main/kotlin/`, tests under `src/test/kotlin/` — match the
  existing package directory structure and the `package` declaration of
  neighboring files. Android projects add `src/main/java/` mirrors.
- Tests most often use JUnit5 (Jupiter):

  ```kotlin
  import org.junit.jupiter.api.Assertions.assertEquals
  import org.junit.jupiter.api.Test

  class WidgetTest {
      @Test
      fun `normalize collapses whitespace`() {
          assertEquals("a b", Widget.normalize("  a  b  "))
      }
  }
  ```

  Some repos use Kotest (`class WidgetTest : StringSpec({ "..." { ... } })`) —
  match the neighboring test file's framework and assertion style. JUnit5 is
  commonly paired with `kotlin.test` assertions. Kotlin allows backtick-quoted
  test names; follow the repo's convention.
- Model data with immutable `data class`es and `val` properties. To produce a
  modified value, use `.copy(field = newValue)` — do NOT add a `var` or a setter
  just to mutate in place. A test for a transform should assert it returns a new
  value and leaves the input unchanged (immutability discipline), e.g.
  `val updated = original.copy(count = 2); assertEquals(1, original.count)`.
  Favor immutable `val`, data classes, and extension functions where the repo
  already uses them.
- Respect null-safety. Prefer non-null types, and use `?.`/`?:`/`requireNotNull`
  at boundaries. Never reach for `!!` to silence the compiler: an unexpected
  null is a real bug the type system is surfacing.
- Verification: `./gradlew test` for the suite, `./gradlew test --tests '*WidgetTest'`
  (or the fully-qualified-method form
  `./gradlew :module:test --tests "com.example.FooTest.name"`) for a focused run,
  `./gradlew compileKotlin` (or `compileTestKotlin`) for a fast check. Android
  modules run unit tests with `./gradlew :app:testDebugUnitTest`. Maven projects
  use `mvn test` / `mvn -Dtest=WidgetTest test`. Match whichever build file
  (`build.gradle.kts`, `build.gradle`, or `pom.xml`) the repo ships. Do not add a
  new dependency unless the task demands it.
