---
name: c-scripting
short: Write portable C/C++ with correct feature-test macros, CMake/test wiring, include order, and compiler-driven verification.
description: C and C++ project guidance for CMake, tests, POSIX feature-test macros, headers, warnings-as-errors, and focused verification.
when-to-use: The repository contains C or C++ source, CMakeLists.txt, Makefiles, CTest, Unity, CMocka, Criterion, GoogleTest, Catch2, or doctest tests.
user-invocable: false
disable-model-invocation: false
allowed-tools: ["*"]
---

# C scripting

Use the compiler and test runner as the authority. C and C++ failures often come
from build flags, feature-test macros, or target wiring rather than missing
header includes.

## Build and test layout

- Follow the existing build system. For CMake projects, add production sources to
  the library/executable target and tests through the existing helper or
  `add_test` pattern.
- Prefer focused verification while iterating: build the touched target first,
  then run `ctest -R <test_name> --output-on-failure` or the equivalent test
  binary.
- Do not finish from source inspection alone. Run the narrow compile/test command
  and use the first compiler diagnostic as the next repair target.
- Keep generated build output under the build directory; do not commit CMake
  temporary files, `Testing/Temporary`, or compiled binaries.

## POSIX and libc feature-test macros

If strict C/C++ mode reports an implicit declaration or missing symbol for a
POSIX/libc function, adding another header is often not enough. The declaration
may be hidden until the right feature-test macro is visible before any system
header is included.

Common examples:

- `clock_gettime`, `CLOCK_REALTIME`, `gmtime_r`, `localtime_r`: define
  `_POSIX_C_SOURCE 200809L` before system headers.
- `fileno`, `strdup`, `strnlen`: on many libc/toolchain combinations, expose
  the declaration with `_POSIX_C_SOURCE 200809L`; use `_GNU_SOURCE` only when
  the project needs GNU-only APIs.
- Prefer one central project setting when several files need the same contract,
  such as `target_compile_definitions(target PRIVATE _POSIX_C_SOURCE=200809L)`.
  For a single translation unit, put `#define _POSIX_C_SOURCE 200809L` at the
  very top of the `.c` file, before every `#include`.

Do not define the macro after an include; by then the system headers have already
chosen which declarations to expose. Do not paper over this with casts or local
prototypes.

## Headers and portability

- Include the header that owns each symbol, but keep feature-test macros first.
  Typical pairs: `fileno`/`isatty` use `<stdio.h>` and `<unistd.h>`;
  `strdup` uses `<string.h>` with the right feature visibility;
  `clock_gettime` uses `<time.h>`.
- Avoid duplicate includes and keep local project headers before or after system
  headers according to the repository's existing style.
- Treat warnings as likely failures when the build uses `-Werror`: implicit
  function declarations, incompatible pointer types, signedness mismatches, and
  missing prototypes are not cosmetic.

## Tests

- Put new C tests under the existing test directory and register them in the same
  CMake/helper style as neighboring tests.
- Use temporary files/directories that the test cleans up. Avoid relying on the
  developer's working directory state.
- For behavior involving files, time, environment variables, or OS handles, test
  the smallest deterministic seam first and keep live OS checks as smoke
  coverage.
- For file rotation, ring buffers, queues, and similar stateful IO behavior,
  inspect the existing implementation's ordering semantics before asserting exact
  contents in numbered backups. Prefer contract-level invariants first: files are
  created, the backup count is bounded, old backups are removed, and writes are
  preserved somewhere in the expected window. Exact `.1`/`.2` message placement
  is only a valid assertion when the production rotation order explicitly
  promises it.
