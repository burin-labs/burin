# TUI environment variables (`BURIN_*` / `HARN_*`)

Reference for the environment variables the Rust TUI and headless binaries in
`crates/burin-tui/` read, and for the ones they forward to Harn without reading.
Each row names the code that owns the decision.

`Sources/BurinCore/Resources/environment-registry.json` is the registry; it
names this page as the documentation surface for the variables below, and
`pnpm run lint:harn` checks that binding.

Truthy values are `1`, `true`, `yes`, and `on`, trimmed and case-insensitive.

## Read by the TUI client

| Variable | Owner | Effect |
| --- | --- | --- |
| `BURIN_HOME` | `util/src/paths.rs::burin_home` | Per-user Burin home. Defaults to `~/.burin`. |
| `BURIN_TUI_CONFIG_DIR` | `util/src/paths.rs::config_dir` | Config directory. Defaults to `~/.burin`, independently of `BURIN_HOME`. |
| `BURIN_TUI_DEBUG` | `state/src/ui.rs::UiStateStore::new` | `1` seeds the debug pane. Session-scoped, preserved across reset, and toggled live with `toggle_debug`. |
| `BURIN_NO_EMOJI` | `render/src/glyphs.rs::resolve_glyph_mode` | Synonym for `BURIN_TUI_NO_EMOJI`; selects ASCII glyphs. |
| `BURIN_TUI_TOOL_RESULT_SPOOL_THRESHOLD_BYTES` | `app/src/core/actions/previews.rs::tool_output_preview` | Tool outputs at or above this size are written to `.burin/tool-results/` and linked from the transcript. Default `32768`; `0` disables spooling. |
| `BURIN_TUI_TOOL_RESULT_CAP_BYTES` | `state/src/timeline.rs::TimelineStore::from_env` | LRU cap on resident output and detail previews. Default `67108864`; `0` keeps transcript rows and spool links without resident caching. |
| `BURIN_AUTO_START_LLAMACPP` | `util/src/local_llama_server.rs::should_auto_start` | Launches `llama-server` from `scripts/local-llama-qwen36.sh` when a llama.cpp model is selected and the server is unreachable. Off by default on every surface. The macOS IDE offers a "Start local server" button instead. |
| `BURIN_PROJECT_SANDBOX_CONFIG` | `engine/src/sandbox.rs::load_sandbox_config_from_process` | Path to a repository's declared grants: `allow_tcp_loopback` and `process.grants` ids from `spec/toolchain-read-roots.toml`, merged onto the user policy. Automated pull request repair passes the base branch's `.burin/sandbox.json`. |
| `BURIN_SANDBOX_CONFIG` | `engine/src/lib.rs::load_sandbox_config_from_process` | Path to the local sandbox policy. Defaults to `~/.burin/sandbox.json` when that file exists. |
| `BURIN_TUI_ACP_TRACE` | `engine/src/lib.rs::AcpTrace` | Enables redacted bidirectional JSONL tracing of the ACP wire at the engine transport boundary. |
| `BURIN_TUI_ACP_URL` | `app/src/main.rs::startup_transport` | Connects the TUI to a running `harn serve acp --transport websocket` endpoint instead of the in-process transport. Equivalent to `burin --acp-url <ws-url>`. |
| `BURIN_TUI_ACP_API_KEY` | `app/src/main.rs::startup_transport` | Bearer token for the ACP WebSocket upgrade. Prefer the variable over argv so the token stays out of the process table. |

Also read by the client, with behavior documented at their owning surface:
`BURIN_TUI_COLOR_PROFILE`, `BURIN_TUI_ACCESSIBLE`, `BURIN_TUI_NO_EMOJI`,
`BURIN_TUI_VISIBLE_TURNS`, `BURIN_TUI_LARGE_PASTE_THRESHOLD_LINES`,
`BURIN_TUI_MOUSE` and `BURIN_TUI_NO_MOUSE`, `BURIN_TUI_SYNC_OUTPUT`,
`BURIN_KITTY_KEYBOARD`, `BURIN_HARN_BINARY`, `BURIN_PIPELINE_DIR`, and
`BURIN_PIPELINE_INPUT_JSON`. The mouse pair overrides the persisted `tui.mouse`
choice made with `/mouse on|off`.

`BURIN_SPEND_LIMIT_USD` and `BURIN_SPEND_LIMIT_TOKENS` take a positive amount,
inherit the persisted `/limit` setting when empty or unset, and take the literal
value `off` to remove the cap.
`burin headless agent --max-spend-usd <USD>` sets the USD cap for one run and wins
over `BURIN_SPEND_LIMIT_USD`; neither can raise a ceiling written in
`agent.spendingLimits.maxCostUsd`.

### Local sandbox policy

The engine reads `~/.burin/sandbox.json`, or the path in `BURIN_SANDBOX_CONFIG`
when it is set. The file governs child-process OS sandboxes only. It does not
grant Harn file tools access outside the workspace or the bundled pipeline
roots.

```json
{
  "process": {
    "presets": ["system_runtime", "developer_toolchains", "user_temp"],
    "read_roots": ["/opt/vendor-sdk"],
    "write_roots": ["/opt/vendor-cache"],
    "allow_tcp_loopback": true
  }
}
```

Omitting `presets` uses Harn's runtime defaults, and `"presets": []` disables
every named process preset. Extra roots must be absolute and narrow; `/`,
`/Users`, `/Applications`, `/usr`, `/tmp`, and Windows drive roots are rejected.
On macOS, SwiftPM commands run under Harn's outer sandbox with workspace-local
cache, config, and security paths rather than user-level SwiftPM state. Also on
macOS, `allow_tcp_loopback` lets confined child processes bind and connect local
TCP sockets without granting external network access. A host that cannot enforce
a loopback-only boundary (on Linux, one with no `netns_launcher_path` launcher)
drops this one grant, keeps every other confinement, and says so in the TUI,
headless stderr, and `/doctor`; commands that need loopback then fail inside
the sandbox. It never widens the network.

A repository declares what its own checks need in `.burin/sandbox.json`, using
the same schema with a closed subset: `allow_tcp_loopback` and `process.grants`,
a list of `[[grant]]` ids from `spec/toolchain-read-roots.toml`. Raw roots and
presets are refused there, as is any id the registry does not declare. The file
named by `BURIN_PROJECT_SANDBOX_CONFIG` is merged onto the user policy; Smart
Ship sets it to the base branch's copy, so a pull request cannot widen the
grants its own repair runs under.

Without that variable, an agent run merges the workspace's own
`.burin/sandbox.json` only when you approved its exact bytes. Run
`burin headless sandbox approve-project` in the workspace; it validates the
file and records its SHA-256 under `approved_project_policies` in your sandbox
policy. Any edit to the file changes the digest, so the run reports it as
unapproved, prints the approve command, and runs without its grants. A confined
agent cannot write your sandbox policy, so it cannot approve its own edit.
`burin headless sandbox revoke-project [<sha256>]` withdraws an approval. The
run's `sandbox_policy.write.project_policy` receipt names the source
(`launcher`, `approved`, `unapproved`, or `absent`) and the digest.

```json
{ "process": { "allow_tcp_loopback": true, "grants": ["burin-build-slots"] } }
```

## Forwarded to Harn without per-variable wiring

The TUI runs Harn in-process on a dedicated OS thread
(`engine::ChannelTransport::spawn` calling `harn_serve::run_acp_channel_server`).
`std::env` is process-global, so a spawned thread sees the parent environment
and every variable in this class reaches Harn with no code in the TUI. Setting
`--acp-url` or `BURIN_TUI_ACP_URL` moves Harn to an external server instead;
configure that server's environment before starting it.

`app/tests/env_passthrough.rs`, with `app/tests/fixtures/env_passthrough.harn`,
proves the contract: it sets a variable on the parent before
`ChannelTransport::spawn`, runs a fixture pipeline that reads it through
`harness.env.get`, and asserts the value reaches the message store. The test
needs no model and runs by default.

Forwarded, non-exhaustively: `BURIN_COMPACTION_BACKGROUND_DELAY_MS`,
`BURIN_COMPACTION_STRATEGY`,
`BURIN_SEARCH_PROVIDER`, `BURIN_OLLAMA_NUM_CTX`, `HARN_OLLAMA_NUM_CTX`,
`BURIN_OTEL_ENABLED`, `BURIN_OTEL_ENDPOINT`, `BURIN_OTEL_SERVICE_NAME`,
`BURIN_WEB_FETCH_EXTRACTOR`, `BURIN_WEB_FETCH_RAW`, `BURIN_PROGRESS_NARRATION`,
`BURIN_PROVIDER_CATALOG`, `BURIN_QC_MODEL`, `BURIN_TUI_COMPACTION_RECENT_TURNS`,
`BURIN_TUI_COMPACTION_THRESHOLD_RATIO`, and the Harn engine knobs
`HARN_LLM_PROVIDER`, `HARN_LLM_MODEL`, `BURIN_PIPELINE`, `HARN_PROJECT_ROOT`,
and `HARN_STATE_DIR`.

`BURIN_CTX_MODE` is retired. Context ablations use the tracked
`--flag agent.context_tier=cold|scanned|enriched|learned` selection. Measurement
rejects nonempty values of the retired environment variable.

## Credentials

`/keys`, headless `keys`, and Harn `credentials.*` host calls share the
`com.burin` service name in the operating system's credential store: the login
Keychain on macOS, the Secret Service over D-Bus on Linux, and the Credential
Manager on Windows. The 0600 JSON dictionary is the fallback, taken only when no
keyring initializes, such as on a headless server with no session bus or inside
a container. `burin headless keys list` reports the active backend and, for the
fallback, the non-secret reason the keyring was unreachable. On first use with a
keyring available, secrets left in the legacy file move into the keyring and the
file is deleted.

Write credentials with `/keys set <provider> --from-env <ENV_VAR>` or
`burin headless keys set <provider> --from-env <ENV_VAR>` so secret values never
appear in process argv.

### Sealing the fallback file

Where no keyring will ever be reachable, a deployment-held key seals the
fallback. `BURIN_CREDENTIAL_FILE_KEY` is the passphrase itself.
`BURIN_CREDENTIAL_FILE_KEY_FILE` names a file whose contents are the passphrase,
without any trailing newline, for platforms that mount secrets rather than
export them. The passphrase wins when both are set.

With a key present, Rust hosts keep provider credentials in
`credentials.enc.json` beside the plaintext path, under an Argon2id-derived key
(64 MiB, 3 passes) and AES-256-GCM over the same account dictionary, with the
whole header bound as associated data. Secrets in a plaintext
`credentials.json` move into the sealed file once and the plaintext file is
removed, matching the keyring migration. The plaintext document is never
re-encoded, because Swift's `FileCredentialStore` still writes it.
`burin headless keys list` reports the backend as `encrypted-file`.

If the sealed file exists and the key is absent, the plaintext store is used and
the reason names the unreachable file. A key file that cannot be read is an
error when the store opens, never a silent fall back to plaintext. A reachable
keyring outranks the key.

### Disabling credential access

`BURIN_SKIP_KEYCHAIN=1` disables every durable backend, so reads return empty
and writes are dropped. A provider key in the process environment still reaches
the run's own model calls through the engine's zeroizing in-memory projection,
which never falls back to Harn's native keyring while the stores are disabled.
That is what keeps hermetic tests and CI away from a developer's login Keychain
without refusing an explicitly supplied key.

## Test-only store overrides

These variables exist so a hermetic test can redirect a durable store away from
the machine running it. Each one points a security decision at a caller-supplied
file, so honoring it in a shipped binary would let anything that can set a
process variable choose that file: a hostile subprocess, or a `.env` carried by
a cloned repository.

| Variable | Redirects | Owner |
| --- | --- | --- |
| `BURIN_CREDENTIAL_STORE_PATH` | Durable provider credentials, away from the OS credential store | `host/src/credentials.rs`, `CredentialService.swift` |
| `BURIN_MCP_CLIENT_SECRET_STORE_PATH` | MCP OAuth client secrets, away from the OS keyring | `host/src/mcp_secrets.rs` |
| `BURIN_HARN_SECRET_STORE_PATH` | Harn secret references, away from the login Keychain | `HarnSecretStoreResolver.swift` |
| `BURIN_HOOKS_USER_SETTINGS_PATH` | The user `settings.json` that hooks load from | `HooksEngine.swift` |
| `BURIN_PERMISSION_POLICY_USER_PATH` | The user permission-policy document | `permissions/src/permission_policy/paths.rs`, `PermissionPolicyStore.swift` |

Exactly one gate per language decides whether they are honored:
`burin_tui_util::test_only_override` in Rust and `TestOnlyOverridePolicy` in
Swift. Both accept a debug build or an explicit `BURIN_TESTING=1`, and nothing
else. `NODE_ENV`, `VITEST`, `CI`, and `TEST` are deliberately not inputs.
Developer shells and CI images export them routinely, so keying on any of them
would open a shipped binary on ambient environment alone.

`BURIN_SANDBOX_CONFIG` is not in this set. It is user-facing configuration that
the eval harness sets on the production path, so it stays ungated. What is
pinned is that no other variable can select a sandbox policy file.

## Verification and feature flags

`BURIN_VERIFY_COMMAND` pins a repository-owned verifier for headless preflight
and the agent turn that follows it. Both surfaces project the same command into
Harn pipeline input, which exposes the typed `verify` tool and lets one green
run after the latest edit satisfy the completion gate. The `--verify-command`
flag on `headless agent` and `headless preflight` supersedes it when both are
present.

Interactive and headless processes read feature flags from local files only:
`BURIN_FLAGS_FILE`, or `~/.burin/flags.json` by default, and the hand-edited
override `BURIN_FLAGS_LOCAL_FILE`, or `~/.burin/flags.local.json` by default.

## Owned by other subsystems

These variables are owned by the portal, Harn Cloud, and flags subsystems
rather than by the TUI render and engine surface. Some are read inside
`crates/burin-tui/`, but the behavior each one selects is defined by its owning
subsystem, so document a change to one there:
`BURIN_CLOUD_API_KEY`, `BURIN_CLOUD_GATEWAY_URL`,
`BURIN_PORTAL_ROOT`, `BURIN_PORTAL_URL`, `BURIN_WORKSPACE_TRUST_PATH`, `BURIN_TUI_COMPOSER_CONFIG_PATH`,
`BURIN_TUI_PROMPT_INTERPRETER_ENABLED`, `BURIN_TUI_VOICE_ENABLED`,
`BURIN_TUI_RENDER_V`, `BURIN_LOCAL_AGENT__*`, `BURIN_BRIDGE_DRIFT_LOG` and
`BURIN_BRIDGE_DRIFT_LOG_PATH`, `BURIN_RUN_REAL_CHILD_PROCESS_TESTS`, and
`BURIN_SKIP_TUI_CHANGELOG`.

`BURIN_TUI_SKIP_KEYCHAIN` and `BURIN_TUI_CREDENTIALS_FILE` are not honored. Use
the cross-surface `BURIN_SKIP_KEYCHAIN` switch above.
