# Local trace flamegraphs (self-hosted OTLP sink)

Burin and Harn already emit vendor-neutral OpenTelemetry (OTLP) spans.
This recipe points that existing export at a local, single-container
trace store so you get a waterfall/flamegraph of any script, pipeline,
or eval run for `$0` with zero code changes. Nothing here commits us to
a paid vendor; per the bc#4618 observability decision the endorsed
visualization layer is our own portal, and this local-sink path is the
dev consolation lane for "I want a flamegraph right now."

## What emits spans today

The OTLP exporter is opt-in and only active where the runtime was
compiled with the `otel` feature. Know which surface you are looking at:

| Surface | Emits OTLP? | How to enable |
| --- | --- | --- |
| `harn` CLI (`harn run`, pipeline runs, `scripts/harnw`) | Yes | set `HARN_OTEL_ENDPOINT` (see below); `harn-cli` builds harn-vm with `features = ["otel"]` |
| macOS IDE (`BurinApp`) | Yes | Settings > Telemetry, or `BURIN_OTEL_ENABLED=1` + `BURIN_OTEL_ENDPOINT=...`; the IDE injects `HARN_OTEL_ENDPOINT`/`HARN_OTEL_SERVICE_NAME` into every spawned `harn` child |
| In-process Rust TUI / `burin headless` (eval surface) | Not yet | `crates/burin-tui/engine` depends on `harn-vm` WITHOUT the `otel` feature, so `install_otel_sink_from_env()` compiles to the no-op stub. See "Headless/TUI caveat" below. |

Everything is off by default. Setting no endpoint means no export, so a
stray env var never silently ships spans off-box.

## Env var contract

The Harn runtime reads these at process start
(`harn-vm::events::install_otel_sink_from_env`):

- `HARN_OTEL_ENDPOINT`, falling back to the standard
  `OTEL_EXPORTER_OTLP_ENDPOINT`. The exporter appends `/v1/traces`
  itself, so set the base collector URL, e.g. `http://localhost:4318`.
- `HARN_OTEL_SERVICE_NAME`, falling back to `OTEL_SERVICE_NAME`, then
  `harn`. Burin's IDE injection defaults this to `burin-code`.
- `HARN_OTEL_HEADERS`, falling back to `OTEL_EXPORTER_OTLP_HEADERS`
  (comma/semicolon/newline separated `key=value` pairs) for a sink that
  needs auth. A local sink needs none.

Transport is OTLP over HTTP with JSON encoding (`Protocol::HttpJson`) on
port `4318`. Both sinks below accept JSON on that port out of the box; a
protobuf-only collector would need its JSON receiver enabled.

## Recipe A: Jaeger all-in-one (fastest)

One container, in-memory storage, good enough for a single run's trace.

```sh
docker run --rm --name jaeger \
  -e COLLECTOR_OTLP_ENABLED=true \
  -p 16686:16686 \
  -p 4318:4318 \
  jaegertracing/all-in-one:latest
```

Jaeger 1.35+ enables the OTLP receivers (`4317` gRPC, `4318` HTTP) by
default; `COLLECTOR_OTLP_ENABLED=true` is set explicitly so the recipe
also works on older images. Then point a Harn run at it and open the UI:

```sh
HARN_OTEL_ENDPOINT=http://localhost:4318 \
HARN_OTEL_SERVICE_NAME=burin-code \
  ./scripts/harnw run <your-pipeline.harn>

# Traces: http://localhost:16686  (pick service "burin-code")
```

Click a trace to get the span waterfall. In-memory storage clears when
the container stops, which is exactly what you want for ad-hoc runs.

## Recipe B: SigNoz (richer, persistent)

SigNoz keeps history and adds dashboards/latency percentiles. It runs
via its own compose bundle:

```sh
git clone -b main https://github.com/SigNoz/signoz.git
cd signoz/deploy/docker
docker compose up -d
```

Its OTLP collector listens on `4317`/`4318`. Point Harn at the HTTP
port the same way:

```sh
HARN_OTEL_ENDPOINT=http://localhost:4318 \
HARN_OTEL_SERVICE_NAME=burin-code \
  ./scripts/harnw run <your-pipeline.harn>

# UI: http://localhost:8080  (Services > burin-code > Traces)
```

Tear down with `docker compose down` (add `-v` to drop stored traces).

## Agent queries against the local sink

Both stores have official MCP servers, so an agent can query the trace
data instead of you eyeballing the UI:

- Jaeger MCP server (`jaeger-mcp`) exposes trace/span lookup over a
  running Jaeger instance.
- Grafana's MCP server queries Tempo/Grafana-backed traces if you route
  the sink through Grafana Tempo instead.

These are for interactive dev exploration of raw spans. The
harness-debugger MCP remains Burin's own programmatic query surface for
typed eval artifacts (trials, verdicts, escalation receipts); it is not
replaced by a generic trace MCP.

## Headless/TUI caveat

The default eval surface, `burin headless` (and the interactive Rust
TUI), links `harn-vm` in-process via `crates/burin-tui/engine`, which
does not turn on the `otel` feature. On that path
`install_otel_sink_from_env()` is the no-op stub and no spans export,
regardless of the env vars above. Until the feature is enabled on that
dependency, get flamegraphs for eval-style work by running the pipeline
through the `harn` CLI (Recipe A/B) rather than through `burin
headless`. Enabling `otel` on the engine crate pulls the
`opentelemetry-otlp` + `reqwest` stack into the TUI binary, so it is a
deliberate size/dependency tradeoff for the owning crate rather than
part of this docs-only recipe.

## Scope

- No paid SaaS, no transcript or prompt content leaving the machine by
  default. Local sinks only.
- This is execution observability. The meter ledger
  (`scripts/meter-records/ledger.ndjson`) stays the convergence
  authority; these flamegraphs never gate correctness.
- Slices 2+ of bc#4618 move the durable view into the portal (reading
  `.harn/events.sqlite` for span trees). This recipe is the immediate,
  code-free option in the meantime.
