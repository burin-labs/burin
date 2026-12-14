# Configure a project's language server

Burin uses a language server for navigation and workspace edits when that server
is installed and starts successfully. Trust the workspace before Burin runs a
server supplied by the project.

For a supported language, install its server in `node_modules/.bin`, `.venv/bin`,
`venv/bin`, or `bin` under the project root. Burin prefers that executable over a
machine-wide installation. This lets a repository pin the server version it
expects.

For an unlisted or proprietary language, add `.burin/lsp-servers.json` at the
project root:

```json
[
  {
    "languageId": "vendor",
    "serverName": "Vendor language server",
    "fileExtensions": ["vendor"],
    "candidates": [{ "path": "$PROJECT_ROOT/tools/vendor-lsp" }],
    "arguments": ["--stdio"]
  }
]
```

Candidates are checked in order. Each candidate must resolve to an executable
file. Paths may be absolute or start with `$PROJECT_ROOT` or `$HOME`; arguments
are passed directly to the process, without a shell. A project entry takes
priority over Burin's built-in catalog for the extensions it names.

For TypeScript 7's native server, configure the project's compiler directly:

```json
[
  {
    "languageId": "typescript",
    "serverName": "Project TypeScript native server",
    "fileExtensions": ["ts", "tsx", "js", "jsx"],
    "candidates": [{ "path": "$PROJECT_ROOT/node_modules/.bin/tsc" }],
    "arguments": ["--lsp", "--stdio"]
  }
]
```

The separate `typescript-language-server` requires its compatible TypeScript
SDK; its installed documentation currently specifies TypeScript 6. Installing
an executable does not prove it can initialize with the project's SDK.

The project scan can also suggest a server when a manifest explicitly names its
executable or dependency. Burin accepts only a bare executable name with a
single unambiguous language mapping, then checks that the executable exists.
If two manifests disagree about the server for an extension, use the project
file to choose one. A suggestion cannot bypass workspace trust.

Discovered arguments are passed as an argument list. When arguments are absent,
Burin inherits defaults only for the same catalog language and executable.
An explicit empty list remains empty. Conflicting arguments for the same
extension in one package require an explicit project configuration.

If a server cannot initialize, Burin tries the next installed candidate in the
listed order, then uses its indexed rename fallback if none start. A server's
refusal of the rename itself remains an error so a second edit cannot silently
override that decision. Check the tool result before treating a rename as
complete.
