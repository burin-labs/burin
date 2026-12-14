# diagnose-env battery fixtures

Manufactured-broken (and one healthy CONTROL) synthetic repos for the
`scripts/lib/diagnose-env.harn` verification harness
(`scripts/tests/test_diagnose_env_harn.harn`).

These are deliberately tiny and SYNTHETIC — they are NOT real eval projects and
must stay OFF the env-perfect eval ladder. Each exercises exactly one diagnosis
field; the control exercises the hard false-positive gate.

| fixture                 | broken dimension                                 | expected fact                                         |
| ----------------------- | ------------------------------------------------ | ----------------------------------------------------- |
| `wrong-runtime-version` | `.ruby-version` pins 3.2.9; host ruby differs    | `declared_vs_installed_versions` status `mismatch`    |
| `missing-toolchain`     | verify command names an absent tool              | non-empty `missing_tools`                             |
| `unregistered-lsp`      | Shell has no `lsp-servers.json` entry            | `missing_lsp` with `registered:false` (advisory only) |
| `uninstalled-deps`      | `package.json`/`Gemfile.lock`, no install dir    | non-empty `uninstalled_deps`; MINED recommendations   |
| `control`               | nothing — fully healthy                          | `ready:true`, every flag empty (false-positive gate)  |
