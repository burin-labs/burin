# Prepared-run steel-thread transcript

This is the normalized, secret-free presentation of the executable
`production_shaped_headless_contract_batches_once_and_records_use` regression.
Paths, timestamps, and fingerprints are stable demo values; the test exercises
the production Harn implementation and NDJSON sink with runtime values.

```text
prepare(intent, host_facts)
  -> startup receipt persisted
  -> NeedsApproval(batch)
     groups: filesystem, process, network, secrets, environment, budget,
             provenance, startup
     review decisions: 1

approve(batch fingerprint, decider=user_policy)

prepare(intent, approved_host_facts)
  -> Ready(fingerprinted one-shot lease)

execute(lease)
  -> workspace write authorized
  -> process sandbox authorized
  -> process-local provider handle authorized for provider=openai only
  -> https://api.example.test:443 authorized
  -> fake production-shaped model call: 1
  -> additional approval prompts: 0
  -> terminal status: completed
  -> denied authority: 0
  -> unused grants: 1
```

The real sink chronology is asserted as `startup`, `needs_approval`, `startup`,
`ready`, and `terminal`. The companion terminal NDJSON receipt records the
requested, granted, used, denied, and unused sets and their decider without any
secret value. The executable regression additionally asserts that every
runtime authorization carries Harn's canonical
`harn.permission_policy_decision.v1` evidence; the normalized companion omits
those repetitive nested evaluator objects for readability.

Measured locally on macOS:

- production-shaped engine regression: 0.09 seconds after compilation;
- ten non-interactive credential startups: 0.04 seconds total after
  compilation;
- authority review batches: 1;
- Keychain/native GUI prompts: 0 by construction (the provider chain is `env`
  and each startup receives an explicit `MemorySecretProvider`);
- post-lease approval prompts: 0.

Changing the destination, workspace path, runtime provenance, or secret
consumer is covered by the Harn regression
`changed_destination_path_and_secret_consumer_block_before_model_spend`, whose
executor/model counter remains zero. Linux CI runs
`policy_denial_is_attributed_before_endpoint_health_or_eperm`, proving a denied
socket is reported as policy denial before endpoint health.
