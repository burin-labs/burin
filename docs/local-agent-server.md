# Local agent server

Burin's attachable-client path is a product wrapper over Harn's Agents API:

```sh
burin headless serve
```

The command starts `harn serve api` against Burin's default agent pipeline and
prints the local base URL, OpenAPI document URL, auth mode, and attach hints.
The API is the Harn-generated OpenAPI 3.1 surface, not a Burin-specific JSON-RPC
mirror.

## Common commands

Start a local-only server:

```sh
burin headless serve
```

Inspect an already running server from the TUI/headless client path:

```sh
burin headless attach http://127.0.0.1:8787
```

Submit a deterministic task through the same attach path and wait for a
terminal task status:

```sh
burin headless attach http://127.0.0.1:8787 --task "Summarize the workspace" --wait --json
burin headless attach http://127.0.0.1:8787 --task "Run the smoke task" --wait
```

### Control a served ACP session

Start the ACP WebSocket transport in one terminal:

```sh
burin headless serve --transport acp-websocket --bind 127.0.0.1:8789
```

Any standard ACP client can connect to that URL and run a full turn. The server
answers the agent's workspace and editor requests itself, so the client only
sends prompts and receives updates. A client that does not choose an
environment policy, as an editor never does, gets the one serve states:
`inherited` (commands see your shell environment minus provider credentials)
by default, or only non-secret essentials with `--session-environment
isolated`. The `session/new` result reports which policy applied.

Start a session and its first turn in another terminal. This command remains
attached as the session owner until that turn settles, so it can report the
final prompt result.

```sh
burin headless session start \
  --acp-url ws://127.0.0.1:8789/acp \
  --task "Implement the parser change"
```

Use a third terminal to inspect or control the same session while it runs:

```sh
burin headless session status <session-id> --acp-url ws://127.0.0.1:8789/acp
burin headless session steer <session-id> --acp-url ws://127.0.0.1:8789/acp \
  --text "Keep the public API unchanged"
burin headless session stop <session-id> --acp-url ws://127.0.0.1:8789/acp
burin headless session resume <session-id> --acp-url ws://127.0.0.1:8789/acp
```

`steer` and `stop` first attach that connection as a controller of the named
session. A stop receipt says `delivery: "sent"`; acceptance is visible on the
owner command when its prompt result reports `stopReason: "cancelled"`.
`resume` refuses to report success unless `session/load` names the durable
checkpoint it restored. Pass `--api-key` to every command when the server
requires authentication.

Emit startup metadata for scripts without starting the server:

```sh
burin headless serve --dry-run
```

Start with machine-readable startup metadata. Live `serve` emits this
JSON only after the listener is bound; a bind failure therefore cannot
be preceded by a success document. `--dry-run` still prints the plan
without starting the server.

```sh
burin headless serve --json
```

Use a repo other than the current directory:

```sh
burin headless --project ~/src/app serve
```

Serve a specific Harn agent pipeline:

```sh
burin headless serve --pipeline Sources/BurinCore/Resources/pipelines/mode/auto.harn
```

## API shape

The server exposes Harn's local Agents API:

- `GET /health`
- `GET /openapi.json`
- `GET /v1`
- `GET /v1/workspaces` and `POST /v1/workspaces`
- `GET /v1/sessions`
- `POST /v1/sessions`
- `POST /v1/sessions/{session_id}/tasks`
- `GET /v1/sessions/{session_id}/live-clients`
- `POST /v1/sessions/{session_id}/attach` and `/takeover`
- `GET /v1/tasks/{task_id}` and `GET /v1/tasks/{task_id}/events`
- `POST /v1/tasks/{task_id}/messages` for active-turn text steering
- `POST /v1/tasks/{task_id}/cancel` for explicit cancellation
- `GET /v1/events` and `GET /v1/events/stream`
- `GET /v1/permission-requests`
- `POST /v1/permission-requests/{request_id}/respond`
- `GET /v1/tools`
- `GET /v1/workspaces/{workspace_id}/files`

Clients should use the OpenAPI document or Harn's generated SDKs for typed
request/response code. Burin's TUI attach command uses the same HTTP resources
to inspect sessions, recent events, pending permissions, tools, and runtime
capabilities. When `--task` is provided, attach creates or reuses the current
project workspace, creates a session unless `--session` names an existing one,
submits a structured user message, and optionally polls the task until a
terminal status.

## Native IDE attach

The macOS app is a peer client of the same local server. **AI → Attach to Local
Agent Server…** (`⌥⌘A`) opens a window that lets you point at any
`burin headless serve` base URL, optionally pair it with a bearer token, and
inspect sessions, recent events, and pending permission requests live. Approve
or deny prompts directly from the window — the response goes through
`POST /v1/permission-requests/{id}/respond` so any other attached client sees
the same outcome.

The window also responds to `burin://` session locator links:

```text
burin://session/<session_id>?server=http://127.0.0.1:8787&token=<optional>
burin://attach/session/<session_id>?server=http://127.0.0.1:8787
```

Opening one of these URLs (e.g. from a Slack message, terminal, or the local
browser console) brings up the attach window pre-configured for that server and
focused on the target session.

Connection settings persist between launches:

- Base URL: stored in `UserDefaults` under `burin_localAgentServerBaseURL`,
  default `http://127.0.0.1:8787`. Override at runtime with
  `BURIN_LOCAL_AGENT_SERVER_URL`.
- Bearer token: stored via `CredentialService` (Keychain on macOS, on-disk JSON
  on Linux/Windows). Override at runtime with `HARN_SERVE_API_KEY`.

## Browser console

The Rust headless `serve` path is API-only today and returns `web_url: null`.
`--web-bind`, `--web-url`, and `--no-web` are accepted for argument parity but
do not start a browser console yet. A future browser console must proxy through
the same auth boundary as the API server and keep non-loopback binds protected
by `--api-key`/`HARN_SERVE_API_KEY`.

## Auth and binding

The default bind is loopback-only:

```sh
burin headless serve --bind 127.0.0.1:8787
```

Loopback development may run without a token. Binding to a non-loopback address
requires an API key:

```sh
burin headless serve --bind 0.0.0.0:8787 --api-key "$BURIN_LOCAL_AGENT_TOKEN"
```

The token is accepted by Harn as either:

```text
Authorization: Bearer <token>
X-API-Key: <token>
```

Use LAN binding only on trusted networks. A non-loopback server can expose
workspace files, tool calls, permission prompts, and agent control endpoints to
other machines that can reach the port.

## Trust boundary

The local Agents API is for local, loopback, and trusted-LAN clients. Do not
expose it through a tunnel or reverse proxy. The API key is a process guard: it
carries no user identity, organization policy, or audit log, so anyone who
holds it can read workspace files, start and cancel tasks, and answer
permission prompts.

## Shutdown

`Ctrl-C` shuts down the wrapper and forwards the signal to the Harn API server.
Scripts should treat `130` as user cancellation. The server keeps session state
inside the Harn runtime for the process lifetime and writes normal Harn run
artifacts under the configured project root.

## Manual QA checklist

1. Run `burin headless serve --json`.
2. Open the printed `openapi_url` and confirm it returns OpenAPI `3.1.0`.
3. In a second terminal, run `burin headless attach <base_url>` and verify the summary
   includes health, session count, event count, permission count, tool count,
   and capability count.
4. Run `burin headless attach <base_url> --task "smoke" --wait --json` and
   confirm a task id, terminal status, and task event list are returned.
5. Run `burin headless attach <base_url>` and verify the same information is
   emitted as one JSON envelope.
6. Confirm the serve metadata reports `web_url: null` for the current API-only
   Rust path.
7. Start with `--bind 0.0.0.0:8787` and no token; confirm the command refuses to
   run.
8. Start with `--bind 0.0.0.0:8787 --api-key <token>` and confirm attach works
   when the same token is passed with `--api-key`.
9. Launch BurinApp, choose **AI → Attach to Local Agent Server…**, point at the
   running base URL (and token, if any), and verify the session/event/permission
   panels populate and any pending permission can be approved/denied. Open a
   `burin://session/<id>?server=<url>` link with `open` and confirm the window
   adopts the locator and focuses on that session.
