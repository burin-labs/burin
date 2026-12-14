# Harn builtin function catalog

All builtins share the same signature:

```swift
(args: [HarnValue], ctx: AgentContext, env: AgentEnvironment, del: AgentDelegate) async throws -> HarnValue
```

Builtins are registered in `HarnBuiltinRegistry` and dispatched by name from the interpreter. This document catalogs every builtin organized by source file.

---

## File I/O (`HarnBuiltins.swift`)

### `read_file`

- **Parameters**: `path: string`
- **Returns**: `string` (file content) or `nil` if file not found
- **Side effects**: File system read
- **Error behavior**: Returns `nil` on read failure (does not throw)

### `write_file`

- **Parameters**: `path: string`, `content: string`
- **Returns**: `nil`
- **Side effects**: Creates directories if needed, writes file atomically, tracks in tool executor for rollback
- **Error behavior**: Silently fails on write error

### `apply_edit`

- **Parameters**: `file: string`, `old_string: string`, `new_string: string`
- **Returns**: `bool` -- `true` if edit succeeded
- **Side effects**: Modifies file via tool executor's edit operation
- **Error behavior**: Returns `false` if args missing or edit fails

### `apply_fill`

- **Parameters**: `file: string`, `target: dict{start_line, end_line}`, `fill_content: string`
- **Returns**: `nil`
- **Side effects**: Replaces line range in file with fill content
- **Error behavior**: Returns `nil` silently on failure

### `list_directory`

- **Parameters**: `path: string` (default `"."`)
- **Returns**: `list` of filename strings (sorted)
- **Side effects**: File system read
- **Error behavior**: Returns empty list on failure

---

## Shell execution (`HarnBuiltins.swift`)

### `run_command`

- **Parameters**: `cmd: string`, `timeout: int` (default 120 seconds)
- **Returns**: `dict{output: string, exit_code: int}`
- **Side effects**: Executes shell command in project root
- **Error behavior**: Returns `{output: "no executor", exit_code: -1}` without executor

### `search`

- **Parameters**: `query: string`, `path: string?`
- **Returns**: `string` -- search results
- **Side effects**: Executes search via tool executor
- **Error behavior**: Returns empty list without executor

### `get_file_outline`

- **Parameters**: `path: string`
- **Returns**: `list` of `dict{name, kind, start_line, end_line}`
- **Side effects**: Reads file, parses with tree-sitter
- **Error behavior**: Returns empty list on failure

---

## LLM calls (`HarnBuiltins.swift`)

### `llm_call`

- **Parameters**: `role: string`, `prompt: string`, `options: dict?`
- **Returns**: `string` -- LLM response text
- **Side effects**: Makes streaming LLM API call
- **Error behavior**: Returns `"[no LLM provider]"` if no provider configured

Role mapping:
- `"planner"` / `"strong"` -- planner provider
- `"executor"` / `"medium"` -- executor provider (falls back to planner)
- `"weak"` -- executor provider (cheapest available)

Options dict keys: `system` (system prompt string), `temperature` (float).

### `render`

- **Parameters**: `template_name: string`, `bindings: dict?`
- **Returns**: `string` -- rendered template
- **Side effects**: Loads template file from project or bundle
- **Error behavior**: Returns `"[template not found: <name>]"` on failure

---

## Parsing (`HarnBuiltins.swift`)

### `parse_plan`

- **Parameters**: `text: string`
- **Returns**: `list` of operation dicts `{type, file, spec?, line_range?, instruction?, old_symbol?, new_symbol?}`
- **Side effects**: None (pure parsing)
- **Error behavior**: Returns empty list on parse failure

### `parse_cells`

- **Parameters**: `text: string`
- **Returns**: `list` of `dict{name, arguments}` -- executable cells from LLM output
- **Side effects**: None
- **Error behavior**: Returns empty list if no cells found

### `apply_cells`

- **Parameters**: `cells: list` of `dict{name, arguments}`
- **Returns**: `nil`
- **Side effects**: Executes each cell as a tool operation (write_file, edit_file, etc.)
- **Error behavior**: Silently skips malformed cells

---

## Scaffold operations (`HarnBuiltins.swift`)

### `strip_to_stubs`

- **Parameters**: `content: string`, `language: string` (default `"ts"`)
- **Returns**: `string` -- content with function bodies replaced by stubs
- **Side effects**: None (pure transformation)
- **Error behavior**: Returns original content if stripping fails

### `compile_check`

- **Parameters**: `file: string`
- **Returns**: `bool` -- `true` if compilation succeeds
- **Side effects**: Runs language-specific compile command
- **Error behavior**: Returns `false` on failure

### `outline_stubs`

- **Parameters**: `content: string`, `language: string` (default `"ts"`)
- **Returns**: `list` of `dict{name, start_line, end_line}` -- fill targets
- **Side effects**: None
- **Error behavior**: Returns empty list without executor

### `template_match`

- **Parameters**: `file: string`, `language: string?`
- **Returns**: `string` (template content) or `nil`
- **Side effects**: Searches template library
- **Error behavior**: Returns `nil` if no match

---

## Execution (`HarnBuiltins+Execution.swift`)

### `plan`

- **Parameters**: `task: string?`, `contract: string?`
- **Returns**: `dict{operations: list, steps: list, raw: string}`
- **Side effects**: LLM call to planner model, updates `ctx.plan`
- **Error behavior**: Returns empty operations/steps if no planner provider

### `run_tests`

- **Parameters**: `command: string?`
- **Returns**: `string` -- test output
- **Side effects**: Shell execution, updates `ctx.lastTestOutput`, `ctx.lastTestExitCode`, parses Go JSON output
- **Error behavior**: Returns empty string if no test command and no arg, `"[no executor]"` without executor

### `pre_verify`

- **Parameters**: (none used)
- **Returns**: `string` (baseline test output) or `nil`
- **Side effects**: Shell execution, stores baseline in `ctx.preVerifyOutput`
- **Error behavior**: Returns `nil` if no test command or executor

### `auto_fix`

- **Parameters**: `test_output: string?`
- **Returns**: `string` -- updated test output after fixes
- **Side effects**: Runs post-write commands (goimports, rustfmt), deduplicates Go test namespaces, re-runs tests
- **Error behavior**: Returns original test output if no fixes possible

### `execute`

- **Parameters**: (none -- reads from `ctx.plan`)
- **Returns**: `nil`
- **Side effects**: LLM calls to executor for each plan operation, file writes/edits via tool executor
- **Error behavior**: Silently skips operations on failure

### `apply`

- **Parameters**: `fix_text: string`
- **Returns**: `nil`
- **Side effects**: Parses LLM output for tool cells, executes write/edit operations
- **Error behavior**: Silently skips malformed cells

### `select_best`

- **Parameters**: `candidates: list`, `criteria: dict?`
- **Returns**: Best candidate value (by line count heuristic, penalizing TODOs and unbalanced braces)
- **Side effects**: None
- **Error behavior**: Returns first candidate if list is empty/nil

### `apply_fills`

- **Parameters**: `file: string`, `fills: list` of `dict{target: {start_line, end_line}, content/fill: string}`
- **Returns**: `nil`
- **Side effects**: Applies fill operations to file (bottom-up to preserve line numbers)
- **Error behavior**: Returns `nil` silently on failure

### `build_executor_prompt`

- **Parameters**: `plan_raw: string?`
- **Returns**: `string` -- fully rendered executor prompt with file context, constraints, and learnings
- **Side effects**: Reads files, loads templates
- **Error behavior**: Falls back to minimal prompt

### `build_fix_prompt`

- **Parameters**: `test_output: string?`
- **Returns**: `string` -- rendered fix prompt with error classification and changed file content
- **Side effects**: Reads files, classifies errors
- **Error behavior**: Falls back to minimal prompt

### `build_compile_fix_prompt`

- **Parameters**: `errors: string`
- **Returns**: `string` -- targeted compile-fix prompt
- **Side effects**: Reads changed files
- **Error behavior**: Returns empty string if errors empty

---

## Pipeline control (`HarnBuiltins+Pipeline.swift`)

### `experience_bank.save`

- **Parameters**: `task: string?`
- **Returns**: `nil`
- **Side effects**: Saves execution trajectory to experience bank on disk
- **Error behavior**: Silent on failure

### `negative_knowledge.record`

- **Parameters**: `output: string?`
- **Returns**: `nil`
- **Side effects**: Extracts error patterns and records them in `ctx.negativeKnowledge`, appends attempt summary to `ctx.learnings`
- **Error behavior**: Silent on failure

### `negative_knowledge.constraints`

- **Parameters**: `file: string`
- **Returns**: `string` -- negative knowledge constraints for the file
- **Side effects**: None
- **Error behavior**: Returns empty string

### `experience`

- **Parameters**: (none)
- **Returns**: `string` -- formatted experience context from bank
- **Side effects**: Configures experience bank, stores result on `ctx.experienceContext`
- **Error behavior**: Returns empty string

### `tests_pass`

- **Parameters**: `output: string?`
- **Returns**: `bool`
- **Side effects**: None
- **Error behavior**: Returns `false` if exit code nonzero

### `reset_files`

- **Parameters**: (none)
- **Returns**: `nil`
- **Side effects**: Restores all changed files to original state, resets context (keeping learnings)
- **Error behavior**: Silent on failure

---

## Utility (`HarnBuiltins+Pipeline.swift`)

### `log`

- **Parameters**: `args: any...`
- **Returns**: `nil`
- **Side effects**: Prints `[harn] <message>` to stdout
- **Error behavior**: None

### `ast_valid`

- **Parameters**: (none used)
- **Returns**: `bool` -- always `true` (stub)
- **Side effects**: None

### `fast_check`

- **Parameters**: (none)
- **Returns**: `string` -- empty on success, error output on failure
- **Side effects**: Runs language config's `fastCheck` command (e.g., `go vet`, `cargo check`)
- **Error behavior**: Returns empty string if no fast check configured

---

## Skills (`HarnBuiltins+Skills.swift`)

### `find_skill`

- **Parameters**: `language: string`, `task_type: string`, `directory: string?`
- **Returns**: `dict{id, name, language, task_type, conventions, test_command, pipeline, template}` or `nil`
- **Side effects**: Searches skill registry on disk
- **Error behavior**: Returns `nil` if no match

### `run_skill`

- **Parameters**: `skill: dict`, `task: string?`
- **Returns**: `nil` or error string
- **Side effects**: Loads and runs a skill's pipeline in a child interpreter, injects conventions and test command
- **Error behavior**: Returns error string on pipeline failure

---

## Tracing (`HarnBuiltins+Tracing.swift`)

### `log.info`

- **Parameters**: `message: string`
- **Returns**: `nil`
- **Side effects**: Sends `[INFO] message` through agent delegate
- **Error behavior**: None

### `log.warn`

- **Parameters**: `message: string`
- **Returns**: `nil`
- **Side effects**: Sends `[WARN] message` through agent delegate
- **Error behavior**: None

### `log.error`

- **Parameters**: `message: string`
- **Returns**: `nil`
- **Side effects**: Sends `[ERROR] message` through agent delegate
- **Error behavior**: None

### `time_start`

- **Parameters**: `label: string`
- **Returns**: `float` -- current timestamp (seconds since epoch)
- **Side effects**: None
- **Error behavior**: None

### `time_end`

- **Parameters**: `label: string`, `start_time: float`
- **Returns**: `float` -- elapsed duration in seconds
- **Side effects**: Reports timing through agent delegate
- **Error behavior**: Returns 0-based duration if start_time missing

### `elapsed`

- **Parameters**: (none)
- **Returns**: `float` -- seconds since pipeline start
- **Side effects**: None
- **Error behavior**: None

---

## Regex (`HarnBuiltins+Regex.swift`)

### `match_regex`

- **Parameters**: `pattern: string`, `text: string`
- **Returns**: `list` of matched strings (all matches, not groups)
- **Side effects**: None (pure)
- **Error behavior**: Returns empty list on invalid regex

### `replace_regex`

- **Parameters**: `pattern: string`, `replacement: string`, `text: string`
- **Returns**: `string` -- text with all matches replaced
- **Side effects**: None (pure)
- **Error behavior**: Returns original text on invalid regex

---

## Error classification (`HarnBuiltins+ErrorClassifier.swift`)

This file does not register builtins directly but provides the shared `classifyErrorCategory()` function used by `categorize_error` and `build_fix_prompt`.

Error categories: `assertion`, `compile`, `collection`, `timeout`, `parse_error`, `type_mismatch`, `runtime_panic`, `runtime`, `unknown`.

---

## Fix cycle (`HarnBuiltins+FixCycle.swift`)

### `extract_got_want`

- **Parameters**: `test_output: string`, `language: string?`
- **Returns**: `list` of `dict{test, expected, actual, file, line, raw}`
- **Side effects**: None (deterministic regex extraction)
- **Error behavior**: Returns empty list if no mismatches found

### `lookup_facts_for_tests`

- **Parameters**: `mismatches_or_test_names: list/string`, `facts_dict: dict`
- **Returns**: `string` -- formatted fact sheet entries for the failing functions
- **Side effects**: None
- **Error behavior**: Returns empty string if no matches

### `patch_assertion`

- **Parameters**: `file_path: string`, `mismatches: list`
- **Returns**: `bool` -- `true` if any assertions were patched
- **Side effects**: Modifies test file on disk (direct value replacement, Go error flip)
- **Error behavior**: Returns `false` on read/write failure

### `reflect`

- **Parameters**: `test_output: string?`, `source_context: string?`
- **Returns**: `string` -- structured reflection from planner LLM
- **Side effects**: LLM call to planner model, appends reflection to `ctx.learnings`
- **Error behavior**: Returns empty string if no planner provider

### `run_diagnostic`

- **Parameters**: `command: string`, `timeout: int` (default 30)
- **Returns**: `string` -- command output (last 3000 chars)
- **Side effects**: Shell execution
- **Error behavior**: Returns empty string if command empty or no executor

### `categorize_error`

- **Parameters**: `test_output: string`
- **Returns**: `string` -- error category tag (e.g., `"compile"`, `"assertion"`, `"timeout"`)
- **Side effects**: None
- **Error behavior**: Returns `"unknown"` for empty input

### `scope_test_command`

- **Parameters**: `base_command: string`, `test_file_path: string`
- **Returns**: `string` -- scoped test command targeting the specific file
- **Side effects**: None
- **Error behavior**: Returns base command if test file empty

### `format_assertion_context`

- **Parameters**: `mismatches: list`, `source_context: string?`
- **Returns**: `string` -- formatted assertion mismatch context for LLM prompts
- **Side effects**: None
- **Error behavior**: Returns empty string if no mismatches

### `dedup_test_namespace`

- **Parameters**: `file_path: string?`
- **Returns**: `bool` -- `true` if any deduplication happened
- **Side effects**: Modifies Go test files to remove redeclared symbols from sibling test files
- **Error behavior**: Returns `false` on failure

---

## Adaptive (`HarnBuiltins+Adaptive.swift`)

### `run_pipeline`

- **Parameters**: `name: string`
- **Returns**: `nil` or error string
- **Side effects**: Loads and runs a named `.harn` pipeline in a child interpreter, sharing context/environment/delegate
- **Error behavior**: Returns error string on pipeline failure, warns via delegate

### `emit_response`

- **Parameters**: `text: string`
- **Returns**: `nil`
- **Side effects**: Sends text to user via agent delegate (creates text node, streams delta)
- **Error behavior**: None

---

## Facts (`HarnBuiltins+Facts.swift`)

### `load_facts`

- **Parameters**: `paths: list` of file path strings
- **Returns**: `dict` mapping directory to fact sheet dict
- **Side effects**: Generates fact sheets on demand (tree-sitter parsing, file system reads), overlays directory metadata enrichment
- **Error behavior**: Returns empty dict if paths nil

### `facts_for_prompt`

- **Parameters**: `facts_dict: dict`
- **Returns**: `string` -- formatted text ready for prompt injection (imports, functions, types, helpers, patterns)
- **Side effects**: None (pure formatting)
- **Error behavior**: Returns empty string if dict nil

### `helpers_for_prompt`

- **Parameters**: `facts_dict: dict`
- **Returns**: `string` -- formatted helper signatures from test files
- **Side effects**: None
- **Error behavior**: Returns empty string if no helpers

### `invalidate_facts`

- **Parameters**: `directory: string`
- **Returns**: `nil`
- **Side effects**: Marks the directory's cached facts as stale
- **Error behavior**: Returns `nil` silently

### `scaffold_from_facts`

- **Parameters**: `file: string`, `task: string`, `facts_dict: dict?`
- **Returns**: `string` (scaffold content) or `nil`
- **Side effects**: None (pure generation from fact sheet data)
- **Error behavior**: Returns `nil` if no facts available

---

## LSP (`HarnBuiltins+LSP.swift`)

### `lsp_hover`

- **Parameters**: `path: string`, `line: int`, `col: int`
- **Returns**: `string` (type info and docs) or `nil`
- **Side effects**: LSP request
- **Error behavior**: Returns `nil` if LSP unavailable or no hover info

### `lsp_symbols`

- **Parameters**: `path: string`
- **Returns**: `list` of `dict{name: string, kind: int, line: int}`
- **Side effects**: LSP request
- **Error behavior**: Returns empty list if LSP unavailable

### `lsp_definition`

- **Parameters**: `path: string`, `line: int`, `col: int`
- **Returns**: `string` (`"file:line"` format) or `nil`
- **Side effects**: LSP request
- **Error behavior**: Returns `nil` if no definition found

### `lsp_references`

- **Parameters**: `path: string`, `line: int`, `col: int`
- **Returns**: `list` of `string` (`"file:line"` format)
- **Side effects**: LSP request
- **Error behavior**: Returns empty list if LSP unavailable

---

## Oracle (`HarnBuiltins+Oracle.swift`)

### `oracle_context`

- **Parameters**: `task: string?`
- **Returns**: `string` -- formatted context cards (signatures, blast radius, related tests)
- **Side effects**: Stores result on `ctx.oracleContext`. Zero LLM cost (uses LSP, AST, symbol index, grep)
- **Error behavior**: Returns empty string if no oracle engine

### `oracle_ask`

- **Parameters**: `type: string`, `target: string`, `scope: string?`
- **Returns**: `string` (answer) or `nil`
- **Side effects**: Queries oracle engine (LSP/AST/grep)
- **Error behavior**: Returns `nil` for invalid question type

Valid question types: `signature`, `imports`, `type`, `location`, `pattern`, `content`, `search`, `test`, `outline`.

---

## Imports (`HarnBuiltins+Imports.swift`)

### `derive_imports`

- **Parameters**: `source_file_paths: list` of strings
- **Returns**: `string` -- deterministically derived import statements
- **Side effects**: None (reads from `ctx.preReadFiles`)
- **Error behavior**: Returns empty string if paths empty

Currently supports Python. Go imports are handled by goimports auto-fix.

### `derive_ts_imports`

- **Parameters**: `source_paths: list`, `test_file: string`
- **Returns**: `string` -- TypeScript import statements with relative paths and extracted symbols
- **Side effects**: Reads symbol outlines via tree-sitter
- **Error behavior**: Returns empty string if args missing

### `replace_imports`

- **Parameters**: `file: string`, `correct_imports_block: string`
- **Returns**: `bool` -- `true` if imports were replaced
- **Side effects**: Modifies file on disk, preserving test framework imports and non-import preamble
- **Error behavior**: Returns `false` if no imports found or file unreadable

---

## Context (`HarnBuiltins+Context.swift`)

### `detect_task_type`

- **Parameters**: `task: string?`
- **Returns**: `string` -- task type (`"new_feature"`, `"bug_fix"`, `"refactor"`, etc.)
- **Side effects**: None
- **Error behavior**: None

### `extract_paths`

- **Parameters**: `task: string`
- **Returns**: `list` of file path strings extracted from task description
- **Side effects**: None (regex extraction from backticks, quotes, bare paths)
- **Error behavior**: Returns empty list

### `parallel_read`

- **Parameters**: `paths: list` of strings
- **Returns**: `dict` mapping path to content string
- **Side effects**: File system reads
- **Error behavior**: Skips unreadable files

### `scan_common_dirs`

- **Parameters**: `dirs: list` of directory names
- **Returns**: `list` of directory names that exist in project root
- **Side effects**: File system stat checks
- **Error behavior**: Returns empty list

### `infer_test_dir`

- **Parameters**: (none)
- **Returns**: `string` -- the inferred test directory from structural hints
- **Side effects**: None

### `scan_result`

- **Parameters**: (none)
- **Returns**: `string` `"[scan loaded]"` or `nil`
- **Side effects**: None

### `cache_file`

- **Parameters**: `path: string`, `content: string`
- **Returns**: `nil`
- **Side effects**: Stores content in `ctx.preReadFiles`

### `get_preread_files`

- **Parameters**: (none)
- **Returns**: `dict` of all pre-read file paths to content strings

### `probe`

- **Parameters**: `command: string`
- **Returns**: `dict{output: string, exit_code: int}` or `nil`
- **Side effects**: Shell execution (15-second timeout)
- **Error behavior**: Returns `nil` if command empty or no executor

### `read_source_context`

- **Parameters**: `paths: list` of file path strings
- **Returns**: `int` -- number of files read
- **Side effects**: Reads all non-test source files in the same directory, merges into `ctx.preReadFiles`

### `find_importers`

- **Parameters**: `paths: list` of file path strings
- **Returns**: `list` of file paths that import from the target directories
- **Side effects**: None (queries dependency graph from scan result)

### `read_importers`

- **Parameters**: `paths: list` of file path strings
- **Returns**: `int` -- number of importer files read
- **Side effects**: Reads importer files into `ctx.preReadFiles`

### `find_siblings`

- **Parameters**: `files: dict`
- **Returns**: `list` of sibling test file paths
- **Side effects**: File system directory listing, stores in `ctx.structuralHints.siblingTestNames`

### `build_structural_hints`

- **Parameters**: `files: dict`, `siblings: list?`
- **Returns**: `dict{test_dir, package_dir, test_command, test_pattern}`
- **Side effects**: Infers and stores structural hints in `ctx.structuralHints`

### `language_warning`

- **Parameters**: `ext: string`
- **Returns**: `string` -- language-specific namespace warning or empty string

### `extract_helpers`

- **Parameters**: `sibling_names: list` of file path strings
- **Returns**: `string` -- formatted list of helper function signatures from sibling test files
- **Side effects**: Reads files, parses with tree-sitter

### `best_match`

- **Parameters**: `name: string`, `candidates: list`
- **Returns**: Best matching candidate by Jaccard token similarity (threshold 0.3) or `nil`
- **Side effects**: None

### `load_contract`

- **Parameters**: `files: dict` of path to content
- **Returns**: `string` (formatted semantic contract) or `nil`
- **Side effects**: None

### `enrich_contract`

- **Parameters**: `files: dict` of path to content
- **Returns**: `string` -- enriched semantic contract with sibling test patterns
- **Side effects**: None

### `extract_sibling_patterns`

- **Parameters**: `content: string`
- **Returns**: `dict{assertion_style: string, setup_pattern: string, helper_signatures: list}`
- **Side effects**: None (pure analysis)
