# Session input configuration

`burin headless agent --session-inputs PATH` reads the explicitly selected JSON
file. Burin does not automatically load input grants from workspace files.

```json
{
  "inputs": [
    {
      "input": {
        "name": "SERVICE_KEY",
        "kind": "secret",
        "usage": {
          "kind": "websites",
          "origins": ["https://api.example.com"]
        }
      },
      "source": {"kind": "environment", "name": "DEPLOY_SERVICE_KEY"}
    },
    {
      "input": {"name": "REGION", "kind": "variable"},
      "source": {"kind": "environment", "name": "DEPLOY_REGION"}
    }
  ]
}
```

`input` follows Harn's [named input contract](https://github.com/burin-labs/harn/blob/main/docs/src/session-inputs.md).
The default kind is `secret`, lifetime is `session`, and allowed use is
`session_tools`. `until` uses an absolute `unix_ms` deadline. Website limits
accept exact HTTPS origins and refuse command bindings.

`source.kind` is `environment` or `saved`. `source.name` identifies the source;
it is never a value. Saved sources use Burin's secure credential store, and a
launch cannot broaden their saved usage policy.

The file supports up to 256 bindings and 256 KiB of configuration. Harn limits
each value to 64 KiB and retained private material to 1 MiB per session.

Local lifetime and clipboard preferences are stored in
the `sessionInputs` section of `~/.burin/config.json`. This section holds preferences only.
Saved values require an encrypted credential backend. A plain file fallback
is refused.

Secret values are excluded from model-facing descriptions and filtered from
normal tool output. A command given a secret can transform or transmit it;
masking cannot prevent arbitrary transformations. Website limits refuse
command use when the credential must stay within selected destinations.
