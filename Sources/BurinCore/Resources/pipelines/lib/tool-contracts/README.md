# Burin tool contracts

This private Harn package supplies Burin's name normalizer and the
`burin.training-json.v1` tool catalog. It has no dependency on the native IDE,
TUI, host dispatch, credentials, or research datasets.

The `names` export owns canonical names, edit-action aliases, and read/list
modes. The product facade in `../tools/tool-names.harn` re-exports that
implementation. The `catalog` export reads Harn's normalized ToolCatalog,
verifies the actual file digest and explicit profile, and delegates registry
validation to Harn.

The catalog profile uses JSON tool calls, the full edit schema, an empty
authoritative feature map, and no connected services. It describes the full
declared training contract. Per-turn tool admission and other profiles remain
owned by the product runtime.

The native bundle ships only `names.harn` and its compiler artifacts. The
catalog, profile, digest, and package metadata are development inputs.

| Command from a Burin checkout | Result |
| --- | --- |
| `pnpm run codegen:agent-tool-catalog` | Regenerates the catalog and SHA-256 digest. |
| `pnpm run codegen:agent-tool-catalog:check` | Refuses stale generated output. |
| `pnpm run test:script:agent-tool-catalog` | Checks the real export, refusals, and frozen package consumer. |
| `./scripts/harnw package pack Sources/BurinCore/Resources/pipelines/lib/tool-contracts` | Creates an internal package artifact. |

The package exports `names` and `catalog` through its own `harn.toml`. Internal
consumers pin the reviewed Burin commit and freeze this directory. They need
neither Burin's root package nor its trusted host-dispatch grant. The catalog
checks actual bytes against its digest and profile; it doesn't validate each
training call's arguments against its input schema.

The package is licensed MIT OR Apache-2.0, like the rest of Burin; see
[LICENSE](LICENSE).
