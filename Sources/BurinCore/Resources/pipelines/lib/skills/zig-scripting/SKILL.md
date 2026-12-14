---
name: zig-scripting
short: 'Write Zig 0.16 that compiles: current stdlib (unmanaged ArrayList, std.json.ArrayHashMap for dynamic-key JSON, managed StringHashMap, std.Io file I/O), multiline-string `\\` syntax for embedded JSON/long text (NOT `"..." ++ "..."`, which cannot hold a raw newline), relative imports for single-file `zig test`, no-shadow/no-discard discipline.'
description: Zig project guidance for layout, current 0.16 stdlib APIs, compile-time error classes, JSON/HashMap/ArrayList idioms, and testing.
when-to-use: The repository contains Zig source, build.zig, build.zig.zon, or Zig tests.
targets: zig >=0.16
user-invocable: false
disable-model-invocation: false
allowed-tools: ["*"]
---

# Zig Scripting

Write Zig that compiles cleanly under the current (0.16) toolchain — most Zig
mistakes are HARD compile errors, not warnings. Many stdlib names and APIs the
model has seen in training are STALE and will not compile. Do not finish a Zig
task from inspection alone — run `zig test` / `zig build test` and treat the
real compiler diagnostics as the only evidence.

## Layout & verification

- `build.zig` at the root, source under `src/`, tests inline via
  `test "name" { ... }` blocks or as dedicated `*_test.zig` files. Verify with
  `zig build test`, `zig build -Dtest-filter="pattern"`, or
  `zig test src/foo.zig` for a single file.

## Imports — relative paths, so a file is testable standalone

- `zig test src/schema.zig` compiles that file with NO module graph, so a
  package-name import like `@import("iniparse")` fails with
  `error: no module named 'iniparse' available within module 'test'`. Import
  sibling files by RELATIVE PATH so the same source compiles both standalone and
  inside the build graph:

  ```zig
  // WRONG under `zig test src/schema.zig`:
  const ini = @import("iniparse");
  // RIGHT — relative imports resolve standalone and in the build:
  const document = @import("document.zig");
  const parser = @import("parser.zig");
  ```

- Do not copy package-name imports from `root.zig` into a file that has inline
  tests or will be verified with `zig test src/<file>.zig`. Public re-exports in
  `root.zig` are useful to the CLI and external consumers, but a directly-tested
  sibling source file must keep sibling imports:

  ```zig
  const err = @import("error.zig");
  const document = @import("document.zig");
  const parser = @import("parser.zig");

  pub fn validate(allocator: std.mem.Allocator, content: []const u8, schema: Schema) ![]ValidationError {
      var parsed_doc: document.IniDocument = try parser.parse(allocator, content);
      defer parsed_doc.deinit();
      // ...
  }
  ```

- Keep `@import` calls at the top of the file. Do not widen the build graph in
  `build.zig` casually.
- A `.zig` source file must have exactly ONE module owner. Do not add the same
  file both as part of the package root and as a second `b.createModule` in
  `build.zig`. Zig rejects that with `file exists in modules ...` / `files must
  belong to only one module`. If a new file is part of the library package,
  re-export it from `src/root.zig` and use the existing package import
  (`ini.schema`, etc.) from the executable. If it is executable-only, import it
  by relative path from `main.zig` and do not also re-export it from the library
  root. Pick one owner instead of duplicating module roots to make imports work.

## Helper declarations

Zig does not allow nested named `fn` declarations inside another function body.
If a helper is reusable, define it at top level near the function that calls it.
If it is tiny, inline the logic directly in the caller. Do not write this:

```zig
pub fn validate(...) !void {
    fn addDiag(...) void { ... } // WRONG: parser error near the first statement
    addDiag(...);
}
```

## Multiline string literals — `\\` lines, no escapes, no continuations

Embedding JSON, SQL, templates, or ANY multi-line/long text in Zig: use a `\\`
multiline string literal, NOT `"..." ++ "..."` concatenation. A `"..."` literal
cannot contain a raw newline. The moment a physical line break lands inside the
quotes, the compiler rejects the file with
`error: string literal contains invalid byte: '\n'`. Building a long fixture by
gluing quoted chunks with `++` invites exactly this when one chunk wraps.

```zig
// WRONG — a raw newline inside a "..." literal: `error: string literal contains invalid byte: '\n'`
const json =
    "{\"a\": 1,
" ++ "\"b\": 2}";
// RIGHT — `\\` multiline literal; each physical line is content, the break is the newline:
const json =
    \\{"a": 1,
    \\"b": 2}
;
```

Each line of a Zig multiline string starts with `\\` (double backslash) and runs
VERBATIM to the end of the line. It processes NO escape sequences, and the line
break itself is the newline. Use this shape:

```zig
const good_ini =
    \\[server]
    \\host = localhost
    \\ratio = 0.75
;
```

Rules that matter for evals:

- Do not embed `\n` escapes; the line break between `\\` lines is already the
  newline.
- Do not add a trailing backslash as a line continuation.
- Do not put the statement terminator on a `\\` content line. The `;` must be an
  ordinary Zig terminator on its own line.

When the string content ends with `}` (embedded JSON/config text), use exactly
this positive shape. The closing brace is content; the semicolon is not content.

```zig
const schema_json =
    \\{
    \\  "sections": { "server": { "required_keys": ["host", "port"] } }
    \\}
;
const schema = try Schema.load(allocator, schema_json);
```

Tool-call escaping on the text/heredoc channel is literal: write exactly TWO
backslashes `\\` at the start of each Zig multiline-string line. Harn writes the
heredoc body byte-for-byte, so do not double-escape and do not use `\n` escapes.
The `<<EOF` opener and closing `EOF` are tool-call delimiters only. Do not repeat
them inside file content.

When embedded JSON/config text ends with `}`, keep the `;` that ends the Zig
statement outside the string literal. If the final content line contains the
semicolon, `std.json` sees trailing junk after the JSON document. The content
line is only the two-backslash prefix plus `}`; the Zig terminator is the next
line.

## Zig 0.16 stdlib deltas (these CHANGED — older snippets/priors will not compile)

- **`std.ArrayList(T)` is UNMANAGED.** It does not store an allocator, so the
  allocator is passed to each method. There is no `std.ArrayList(T).init(allocator)`.

  ```zig
  // WRONG (old managed API):
  var list = std.ArrayList(T).init(allocator);
  try list.append(item);
  return try list.toOwnedSlice();
  // RIGHT (unmanaged — allocator on every call, including deinit):
  var list: std.ArrayList(T) = .empty;          // or .{}
  try list.append(allocator, item);
  defer list.deinit(allocator);
  return try list.toOwnedSlice(allocator);
  ```

- **Allocator:** `std.heap.GeneralPurposeAllocator(.{})` is gone; the debug
  allocator is now `std.heap.DebugAllocator(.{})` (config type
  `std.heap.DebugAllocatorConfig`). In tests prefer `std.testing.allocator`.
- **`std.StringHashMap` / `AutoHashMap` are MANAGED** (they store the allocator).
  Init with `.init(allocator)` — `= .{}` does NOT compile (`error: missing
  struct field: unmanaged/allocator/ctx`). `.deinit()` takes NO allocator.
  Only the `*Unmanaged` variants use `.empty` / `.{}` and pass the allocator
  per call.

  ```zig
  var m = std.StringHashMap(V).init(allocator);  // NOT `= .{}`
  defer m.deinit();                              // managed deinit: no allocator
  try m.put(key, value);
  var it = m.iterator();
  while (it.next()) |e| { _ = e.key_ptr.*; _ = e.value_ptr.*; }
  ```

  If you `allocator.dupe` keys/values into the map, free them in `deinit`
  (iterate and `allocator.free(e.key_ptr.*)`), or `std.testing.allocator` fails
  the test on the leak.
- **JSON.** `std.json.Parser` is removed. Parse into a concrete type with
  `std.json.parseFromSlice(T, allocator, bytes, .{})`, read `parsed.value`, and
  `defer parsed.deinit()`. For JSON objects with dynamic string keys, field type
  must be `std.json.ArrayHashMap(V)` (default `.{}`, data under `.map`), not
  `std.StringHashMap`.

  Use raw `std.json.Value` only for genuinely free-form trees. Its tags are
  lowercase (`.object`, `.array`, `.string`, `.integer`, ...), and
  `.object.get(key)` returns `?Value` **by value, not a pointer**. Two errors
  cluster here, both HARD compile failures: referencing a `root` you never bound
  (`error: use of undeclared identifier 'root'`), and dereferencing the by-value
  result (`if (v.* != .object)` → `error: cannot dereference non-pointer type
  'json.dynamic.Value'`). Bind the parsed value, then read fields BY VALUE and
  tag-check WITHOUT `.*`:

  ```zig
  const bytes =
      \\{ "name": "srv", "port": 8080, "on": true }
  ;
  var parsed = try std.json.parseFromSlice(std.json.Value, allocator, bytes, .{});
  defer parsed.deinit();
  const root: std.json.Value = parsed.value;   // bind it — there is no implicit `root`
  // WRONG: const sections_val = root.object.get("sections"); if (sections_val.* != .object) ...
  //        -> `use of undeclared identifier 'root'` if unbound, then
  //           `cannot dereference non-pointer type 'json.dynamic.Value'` on `.*`
  const port_v = root.object.get("port") orelse return error.Missing; // ?Value BY VALUE
  if (port_v != .integer) return error.WrongType;     // tag-check the union, never `port_v.*`
  const port: i64 = port_v.integer;                   // coerce the scalar out of the field
  const name: []const u8 = (root.object.get("name") orelse return error.Missing).string;
  ```

  ```zig
  // A plain enum whose tag names match the JSON strings decodes "int"/"bool"/…
  // directly — no `if (std.mem.eql(...))` ladder; `@tagName` gives the label back.
  const ValueType = enum { string, int, bool, float };
  const Section = struct {
      required_keys: []const []const u8 = &.{},          // typed array, not Value
      key_types: std.json.ArrayHashMap(ValueType) = .{}, // dynamic keys → ArrayHashMap
  };
  const Schema = struct {
      // WRONG: sections: std.StringHashMap(Section) = .{}   // anyopaque error
      sections: std.json.ArrayHashMap(Section) = .{},        // RIGHT
  };
  // parseFromSliceLeaky into an ARENA owns every small string the parser makes.
  // Non-leaky parseFromSlice returns Parsed(T), so use `.value` + `.deinit()`.
  // parseFromSliceLeaky returns T DIRECTLY: no `.value`, no `parsed.deinit()`.
  var arena = std.heap.ArenaAllocator.init(allocator);
  defer arena.deinit();
  const schema = try std.json.parseFromSliceLeaky(Schema, arena.allocator(), bytes,
      .{ .ignore_unknown_fields = true });
  var it = schema.sections.map.iterator();                   // note `.map`
  while (it.next()) |e| {
      const name = e.key_ptr.*;                              // section name
      var kt = e.value_ptr.key_types.map.iterator();
      while (kt.next()) |t| { _ = name; _ = t.value_ptr.*; } // t.value_ptr.* : ValueType
  }
  ```

  For `parseFromSlice(T, ...)`, the returned `Parsed(T)` owns parser-allocated
  object keys/strings. Do exactly one `parsed.deinit()` for that parse result.
  Do NOT also walk a parsed `std.json.ArrayHashMap` and free its keys or call
  `parsed.value.<field>.map.deinit(allocator)` manually — that double-frees or
  use-after-frees memory the parser owns.

  `std.json.ArrayHashMap(V).map` is a `StringArrayHashMapUnmanaged(V)`: use
  `.map.count()` for the entry count (there is no `.size` field), and iterate
  with `var it = map.iterator(); while (it.next()) |entry| { ... }`. Do not
  index an iterator or expect array-style random access.

  For enum labels, use the builtin `@tagName(value)`. Do not reach for stale
  `std.meta.tagToString`; it is not the current API.

  Building one BY HAND (not just parsing into it) is where the wrong instincts
  cluster: `std.json.ArrayHashMap(V)` is a thin wrapper whose ONLY field is
  `map: std.StringArrayHashMapUnmanaged(V)`. It has no `init`, no `put`, no
  `ensurePut` of its own — you mutate the inner `.map`, and `deinit` takes the
  allocator. Insert and free through `.map`:

  ```zig
  // WRONG (each is a hard compile error against std/json/hashmap.zig):
  // var sections = std.json.ArrayHashMap(Section).init(allocator); // no `init`
  // try sections.put(allocator, name, section);                    // no `put`
  // try sections.map.ensurePut(allocator, name, section);          // no `ensurePut`
  // errdefer sections.deinit();                                    // deinit needs allocator

  // RIGHT — empty-init with `.{}`, then drive the inner unmanaged map:
  var sections: std.json.ArrayHashMap(Section) = .{};
  errdefer sections.deinit(allocator);                 // allocator, not ()
  try sections.map.put(allocator, name, section);      // inner map's put(allocator, k, v)
  const gop = try sections.map.getOrPut(allocator, name); // or build-in-place:
  gop.value_ptr.* = section;                           // mutate the slot, no separate value
  const found = sections.map.get(name);                // ?Section by value
  var it = sections.map.iterator();                    // .map.iterator(), as above
  while (it.next()) |kv| { _ = kv.key_ptr.*; _ = kv.value_ptr.*; }
  ```

  Exe-link gotcha that `zig test src/foo.zig` does NOT catch, because only the
  CLI build monomorphizes it. `(self.expected orelse .string).label()` makes the
  unwrap branch an `@EnumLiteral`, not a `ValueType`, so the merged types are
  incompatible. Bind the type first:
  `const expected: ValueType = self.expected orelse .string;` then
  `expected.label()`. Always run the exe build too, not just the unit test.

- **Validation/type checks.** `parseInt` and `parseFloat` return numbers, not a
  boolean. Do not make a `const ok = switch (...)` whose branches mix parsed
  numbers, diagnostic appends, and booleans. Use statement branches and a mutable
  boolean, then append the diagnostic after the switch. For boolean strings,
  `std.ascii.toLower` is for one byte; use `std.ascii.eqlIgnoreCase` for slices.

  ```zig
  var ok = true;
  switch (expected) {
      .string => {},
      .int => {
          _ = std.fmt.parseInt(i64, val, 10) catch { ok = false; };
      },
      .bool => {
          ok = std.ascii.eqlIgnoreCase(val, "true") or
              std.ascii.eqlIgnoreCase(val, "false");
      },
      .float => {
          _ = std.fmt.parseFloat(f64, val) catch { ok = false; };
      },
  }
  if (!ok) {
      const msg = try std.fmt.allocPrint(allocator, "key '{s}' has wrong type", .{key});
      try diagnostics.append(.{
          .severity = .err,
          .location = err.Location.init(0, 0, 0),
          .message = msg,
      });
  }
  ```

- **File I/O moved to `std.Io`** and threads an I/O instance: every call takes an
  `io: Io` first argument. The bare `std.fs.cwd()`,
  `std.fs.createFileAbsolute(...)`, `std.fs.openFileAbsolute(...)` forms are GONE
  (`std.fs` no longer exposes `cwd` / `Dir` / `File`). Obtain an `Io` once, then
  go through `std.Io.Dir`:

  ```zig
  var dbg: std.heap.DebugAllocator(.{}) = .init;
  defer _ = dbg.deinit();
  var threaded: std.Io.Threaded = .init(dbg.allocator(), .{});
  defer threaded.deinit();
  const io = threaded.io();

  try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = "out.txt", .data = bytes });

  var file = try std.Io.Dir.cwd().createFile(io, "out.txt", .{});  // io FIRST
  defer file.close(io);                                            // close takes io
  var wbuf: [4096]u8 = undefined;
  var fw = file.writer(io, &wbuf);
  try fw.interface.writeAll(bytes);
  try fw.interface.flush();

  var rf = try std.Io.Dir.cwd().openFile(io, "in.txt", .{});
  defer rf.close(io);
  ```

  Signatures: `std.Io.Dir.createFile(io, sub_path, flags)`,
  `openFile(io, sub_path, options)`, `writeFile(io, .{ .sub_path, .data })`,
  `deleteFile(io, sub_path)`, `File.close(io)`. No `*Absolute` free functions —
  resolve relative to `std.Io.Dir.cwd()` or open the parent dir.

## Language discipline (hard errors, not warnings)

- **No stray `;` after a block-form statement.** Zig block-form statements END
  at their closing `}` and take NO trailing semicolon. Writing `errdefer { ... };`,
  `defer { ... };`, `if (c) { ... };`, `while (c) { ... };`,
  `for (xs) |x| { ... };`, or `switch (x) { ... };` is a HARD error
  (`expected statement, found ';'` at the `;`); a doubled `;` is the same error.
  Do NOT put a `;` after the `}` of these forms — the fix is to delete the stray
  semicolon, not to restructure the block. Only ordinary expression statements
  (`const x = 1;`, `foo();`, `return x;`) take a terminating `;`.

  ```zig
  // WRONG — trailing `;` after the block `}`: `error: expected statement, found ';'`
  errdefer {
      cleanup();
  };
  if (cond) {
      doThing();
  };
  // RIGHT — the block ends at `}`, no `;`:
  errdefer {
      cleanup();
  }
  if (cond) {
      doThing();
  }
  switch (x) {
      else => {},
  }
  ```

- **No shadowing — rename the INNER binding.** In Zig 0.16 it is a HARD compile
  error for an inner identifier to reuse the name of an outer declaration in
  scope. That covers a function parameter, a `const`/`var` local, and a
  `for`/`if` capture. The outer declaration can be an import like `std`, a
  container-level `const`, or an enclosing param. The
  compiler says `function parameter shadows declaration of 'X'`,
  `local constant shadows declaration of 'X'`,
  `local variable shadows declaration of 'X'`, or
  `capture shadows declaration of 'X'`. If `const doc = @import("document.zig")`
  is in scope, do not name a local `doc` — pick a distinct name (`parsed`,
  `actual`). Do not name a param `config` when a `const config` exists — call it
  `cfg`. Rename the INNER name, never the outer declaration.

  ```zig
  const config = loadConfig();
  // WRONG: fn apply(config: Config) -> `function parameter shadows declaration of 'config'`
  fn apply(cfg: Config) void { // distinct name
      _ = cfg;
      _ = config;
  }
  // WRONG: for (xs) |config| ... -> `capture shadows declaration of 'config'`
  fn each(xs: []const Config) void {
      for (xs) |entry| { _ = entry; } // distinct capture name
  }
  ```

- **Error sets must unify — use an inferred `!T` or widen the named set.**
  Returning or assigning an error the DECLARED error set does not contain is a
  HARD error. The compiler says `expected type 'error{...}!T', found ...`, with
  the note `'error.X' not a member of destination error set`. It means a
  `fn() MyError!T` returned `error.X` where `X ∉ MyError`, or two `error{...}!T`
  unions have different sets that won't merge. Two fixes — prefer the inferred
  set unless callers depend on the exact named set:

  ```zig
  const MyError = error{OutOfRange};
  // WRONG: returns an error not in the declared set
  // fn doThing() MyError!u32 { return error.NotFound; }
  //   -> error: expected type 'error{OutOfRange}!u32', found 'error{NotFound}'
  //      note: 'error.NotFound' not a member of destination error set

  // FIX A (preferred): inferred error set — a leading `!` with no named set lets
  // Zig infer EVERY error you return.
  fn doThing() !u32 {
      return error.NotFound;
  }
  // FIX B: widen the named set to list every returned error.
  const WideError = error{ OutOfRange, NotFound };
  fn doThing2() WideError!u32 {
      return error.NotFound;
  }
  ```

- **No unused / no pointless discard:** an unused local is a HARD error, and
  `_ = x;` that discards a binding you already used is rejected. Either use the
  value or do not bind it.
- **Doc comments only attach to declarations.** A `///` comment inside an array
  literal, struct literal, expression, or ordinary function-local block is a HARD
  parse error. Use `//` for explanatory comments in data structures and local
  logic; reserve `///` for declarations.
- **Stdlib currency:** it is `std.mem.trimStart` / `std.mem.trimEnd` (and
  `std.mem.trim`), NOT the removed `trimLeft` / `trimRight`; enum labels come
  from `@tagName(value)`, NOT stale `std.meta.tagToString`.
- **Allocator discipline:** accept an `Allocator` parameter rather than pulling
  one from a global, and free what you allocate (`defer` is idiomatic).
- **Local decl ordering:** consts declared inside a function body must appear
  before use (`error: use of undeclared identifier`); only container-level
  declarations resolve order-independently.
- **`for`-loop index is not a free capture:** a `for` needs ONE operand per
  capture, so `for (xs) |x, i|` is `error: extra capture in for loop`. Produce
  the index from an explicit `0..` range operand, and iterate parallel slices by
  giving one operand each:

  ```zig
  for (items, 0..) |item, idx| { _ = item; _ = idx; }  // index via 0..
  for (keys, values) |k, v| { _ = k; _ = v; }          // lockstep, one each
  ```

- **Const-correctness: a mutating method needs a MUTABLE pointer receiver.** A
  method declared `pub fn foo(self: *Self, ...)` can only be called through a
  `*Self`. That is the shape of `deinit`, `put`, `append`, `getOrPut`,
  `clearAndFree`, most `iterator`-on-an-unmanaged-map, and anything that
  mutates. A by-value parameter is `const`, and so is a `*const T` pointer
  parameter. Call such a method on either one and the compiler rejects it with
  `error: expected type '*T', found '*const T'` and the note
  `cast discards const qualifier`. The closely-related
  `error: cannot dereference non-pointer type '...'` is the same family: you
  wrote `x.*` on a by-value binding. Both mean "you reached for a mutable/pointer
  operation through a const/by-value handle."

  Two fixes, pick by intent:

  ```zig
  const Doc = struct {
      list: std.ArrayList(u8),
      pub fn deinit(self: *Doc, allocator: std.mem.Allocator) void {
          self.list.deinit(allocator); // mutates -> self is *Doc
      }
  };

  // WRONG: by-value `doc` is const, so `doc.deinit(...)` -> `expected '*T', found '*const T'`.
  fn releaseWrong(doc: Doc, allocator: std.mem.Allocator) void {
      doc.deinit(allocator);
  }

  // FIX A (the caller still owns it, you only mutate in place): take `*Doc`.
  fn release(doc: *Doc, allocator: std.mem.Allocator) void {
      doc.deinit(allocator); // &doc at the call site
  }

  // FIX B (you want a private, throwaway mutation): bind a mutable local copy.
  fn consumedLen(doc: Doc) usize {
      var local = doc;                 // copy; `var` because the next line mutates it
      local.list.clearRetainingCapacity();
      return local.list.items.len;
  }
  ```

  A read-only walk over a container does NOT need a mutable handle.
  `iterator()` on a managed `StringHashMap`/`AutoHashMap` takes `*const Self`,
  so iterating a `*const map` or a by-value const map compiles. Reach for `*T` only when the
  method you call actually mutates (`put`/`deinit`/`append`/`getOrPut`). Do not
  blanket-`*T` every parameter; take `*const T` or by-value for read-only access.

## Test idiom

- **Prefer an inline `test { ... }` block in an existing, already-built source
  file over a NEW standalone `*_test.zig`.** `zig build test` only runs test
  files the build graph already knows about. A brand-new `*_test.zig` is NOT
  picked up until you register it in `build.zig`. Add it to the existing `test`
  step the way the neighboring test files are wired. An unregistered new file
  silently never runs, so `zig build test` can look green while your new test
  never executed.

  If a separate file is genuinely needed, mirror how `build.zig` already
  registers its test files, in the SAME change. Otherwise verify the file
  directly with `zig test src/foo_test.zig`. That is a standalone compile, so
  its imports must follow the relative-path rule above, not package names.
- Write `test "name" { ... }` blocks. Use `std.testing.allocator` and pair every
  allocation with cleanup: `defer x.deinit()` for owning structs, and
  `defer allocator.free(x)` for raw slices. The testing allocator fails the test
  on a leak. Assert with `std.testing.expect(cond)`,
  `std.testing.expectEqual(expected, actual)`, and
  `std.testing.expectEqualStrings(expected, actual)` for text.
- Do not finish a Zig task from source inspection alone. Run the narrow
  `zig test` / `zig build test` command and use the compiler diagnostics as
  evidence before you declare it done.
