// The single source of truth for every generated artifact in this repo, what
// produces it, and which `lint:harn` job drift-guards it.
//
// Before this registry existed there was NO one place that enumerated the
// generated surface. Each generator kept its own output list in a local array
// (generate-protocol-bindings.ts's TARGETS, generate-model-catalog.ts's copy
// list, ...), the `--check` drift jobs lived in scripts/lint-harn.ts's `jobs`
// array, and nothing tied the two together. So a new generated artifact could
// land with no `--check` job and drift silently forever — the exact "a new X
// escapes its coverage gate" hole the sibling ratchets close for test scripts
// (check-ci-test-script-coverage.ts), tracked flags (#5190), and dead idioms
// (#5176). check-generated-artifact-coverage.ts closes it for generated
// artifacts by auditing THIS registry against the tree and against `jobs`:
//
//   - every generated file in the tree must be claimed by exactly one group
//     (a new artifact forces a registry entry — the class-killer);
//   - every file-based generator (scripts/generate-*, precompile-*) must be
//     some group's `generator` (a new generator forces a registry entry);
//   - every non-null `checkJobLabel` must be a real job in `jobs` (the drift
//     guard is actually wired), and `null` demands an `unguardedReason`.
//
// Adding a generator is therefore a three-line change here plus a `jobs` entry,
// and the audit fails until both are present. Keep this the source of truth:
// generators should not re-hardcode their output paths where this can own them.

export type GeneratedArtifactGroup = {
  // Human/label identity for the generator, for diagnostics.
  generator: string
  // Repo-relative paths this generator owns. An entry ending in `/` is a
  // directory prefix (every tracked file under it belongs to this group); any
  // other entry is an exact file. Every entry must match at least one tracked
  // file, and every generated file in the tree must be covered by exactly one
  // group — both enforced by check-generated-artifact-coverage.ts.
  artifacts: string[]
  // The label of the scripts/lint-harn.ts `jobs` entry whose `--check` (or
  // equivalent drift comparison) guards these artifacts. `null` ONLY for a
  // generated file with no drift guard at all, which then REQUIRES
  // `unguardedReason` so the gap is a deliberate, reviewed decision rather than
  // an oversight.
  checkJobLabel: string | null
  // Required iff `checkJobLabel` is null: why this artifact ships without a
  // drift gate. Costs/CI/tooling reasons are all legitimate; "nobody wired it
  // yet" is the one worth paying down.
  unguardedReason?: string
}

export const GENERATED_ARTIFACTS: GeneratedArtifactGroup[] = [
  {
    generator: "scripts/generate-owned-pr-workflows.harn",
    artifacts: [".github/workflows/ci-pr.yml", ".github/workflows/ci-pr-repin.yml", ".github/workflows/ci-pr-golden.yml", ".github/workflows/ci-pr-review.yml"],
    checkJobLabel: "owned-pr-workflows",
  },
  {
    generator: "scripts/generate-config-reference.harn",
    artifacts: ["site/src/content/help/en/settings-file.mdx"],
    checkJobLabel: "config-reference",
  },
  {
    generator: "scripts/generate-shortcut-reference.harn",
    artifacts: ["site/src/content/help/en/keyboard-shortcuts.mdx"],
    checkJobLabel: "shortcut-reference",
  },
  {
    generator: "scripts/generate-brand-assets.mjs",
    artifacts: [
      "brand/generated.json",
      "Sources/BurinApp/Resources/AppIcon.icns",
      "Sources/BurinApp/Assets.xcassets/AppIcon.appiconset/icon_16x16.png",
      "Sources/BurinApp/Assets.xcassets/AppIcon.appiconset/icon_32x32.png",
      "Sources/BurinApp/Assets.xcassets/AppIcon.appiconset/icon_64x64.png",
      "Sources/BurinApp/Assets.xcassets/AppIcon.appiconset/icon_128x128.png",
      "Sources/BurinApp/Assets.xcassets/AppIcon.appiconset/icon_256x256.png",
      "Sources/BurinApp/Assets.xcassets/AppIcon.appiconset/icon_512x512.png",
      "Sources/BurinApp/Assets.xcassets/AppIcon.appiconset/icon_1024x1024.png",
      "site/public/icon.png",
      "site/public/icon.svg",
      "site/public/logo.svg",
      "site/public/favicon.svg",
      "site/public/favicon-16.png",
      "scripts/harness-debugger.mcp.icon.svg",
    ],
    checkJobLabel: "brand-assets",
  },
  {
    generator: "scripts/release/generate-web-notices.mjs",
    artifacts: ["scripts/release/third-party-notices/web-provenance.json", "scripts/release/third-party-notices/web-bundles.txt"],
    checkJobLabel: null,
    unguardedReason: "The owning Rust supply-chain CI job and release notices producer both regenerate and compare these outputs against verified npm archives and frozen publisher source. lint:harn stays offline.",
  },
  {
    generator: "scripts/generate-headless-cli-arguments.harn",
    artifacts: ["crates/burin-tui/headless/harn-arguments.generated.json"],
    checkJobLabel: "harn-cli-arguments",
  },
  {
    generator: "scripts/generate-side-effect-levels.harn",
    artifacts: [
      "crates/burin-tui/permissions/src/permission_policy/side_effect_levels_generated.rs",
      "Sources/BurinCore/Resources/pipelines/lib/capabilities/side_effect_levels_generated.harn",
    ],
    checkJobLabel: "side-effect-levels",
  },
  {
    generator: "scripts/generate-review-withholding.ts",
    artifacts: ["scripts/lib/review-withholding.generated.harn"],
    checkJobLabel: "review-withholding",
  },
  {
    generator: "burin-labs/.github/.github/actions/rust-test-impact/plan.mjs@38e789475ddbfe66bed1a9baf2e535ddbec5752c",
    artifacts: ["scripts/lib/rust-impact-plan.generated.mjs"],
    checkJobLabel: "ci-selection-closure",
  },
  {
    generator: "scripts/host-core/build.sh",
    artifacts: [
      "Sources/BurinHostCoreBindings/BurinHostCoreBindings.swift",
      "Sources/BurinHostCoreFFI/BurinHostCoreFFI.h",
      "Sources/BurinHostCoreFFI/module.modulemap",
    ],
    checkJobLabel: null,
    unguardedReason:
      "Every actual Swift build/test checks these projections against the pinned library and generator through scripts/host-core/build.sh; Harn lint does not compile Rust. Queries and --skip-build commands cannot supply build qualification.",
  },
  {
    generator: "scripts/generate-harn-cargo-source.ts",
    artifacts: ["scripts/lib/harn-cargo-source.generated.harn"],
    checkJobLabel: "harn-cargo-source",
  },
  {
    generator: "scripts/generate-language-catalog.harn",
    artifacts: [
      "Sources/BurinCore/Resources/pipelines/data/language-catalog.json",
      "Sources/BurinCore/Resources/pipelines/data/bundled_catalogs_generated.harn",
    ],
    checkJobLabel: "language-catalog",
  },
  {
    // The candidate runtime's own contract checks, cut from its generated
    // decoder so the protocol drift gate can ask a question the pinned decoder
    // cannot answer (bc#9073).
    //
    // `null` is the honest answer here, not an unwired one. Regenerating this
    // needs a harn checkout at the candidate revision, and ordinary CI has no
    // candidate to compare against; a `lint:harn` job would have to either
    // reach the network on every pull request or quietly pass. The drift check
    // therefore lives in the one job that holds a candidate, as
    // `--check` in the repin rehearsal, and the fixture's own header says so
    // rather than letting a reader assume more.
    //
    // The half that CAN be checked offline is: the body digest in the header
    // is verified on every pull request by
    // `scripts/tests/test-generate-candidate-session-update-contract.ts`, so a
    // hand edit reds here even though upstream drift does not. The same test
    // reads the header's `pinnedHarn` against `.harn-version` and refuses a
    // fixture cut under another pin, which `scripts/repin-harn.ts` re-cuts
    // (bc#9090).
    generator: "scripts/generate-candidate-session-update-contract.ts",
    artifacts: ["crates/burin-tui/protocol/tests/fixtures/candidate_transcript_compacted_contract.rs"],
    checkJobLabel: null,
    unguardedReason:
      "regeneration needs a harn checkout at the candidate revision, which only the repin rehearsal has; it runs `--check` there, and the offline test guards hand edits and refuses a fixture cut under another pin",
  },
  {
    generator: "scripts/check-harn-sandbox-exceptions.harn",
    artifacts: ["Sources/BurinCore/Harn/HarnSandboxExceptions.generated.swift"],
    checkJobLabel: "harn-sandbox-exceptions",
  },
  {
    // Launch and release packaging refuse a BurinCore bundle that is missing any
    // Package.swift resource, packaged skill, or Harn runtime projection file.
    // Drift-checked so the committed manifest cannot silently diverge from the
    // resource declarations that produce the built bundle.
    generator: "scripts/generate-bundle-projection.harn",
    artifacts: ["Sources/BurinCore/Resources/bundle-projection.json"],
    checkJobLabel: "bundle-projection",
  },
  {
    // PR closeout and product run acceptance classify the same issue headings.
    generator: "scripts/generate-issue-ask-headings.harn",
    artifacts: [
      "scripts/lib/issue-ask-headings.generated.ts",
    ],
    checkJobLabel: "issue-ask-headings",
  },
  {
    // The hosts a confined eval child may reach, projected from the vendored
    // provider catalog rather than kept by hand (bc#9088). Fully guarded: the
    // check reads the catalog already in the tree and touches no network, so
    // there is no reason for this one to be an explained gap.
    generator: "scripts/generate-provider-egress-allowlist.harn",
    artifacts: ["scripts/config/provider-egress-allowlist.txt"],
    checkJobLabel: "provider-egress-allowlist",
  },
  {
    // The repin rehearsal's paths-filter, derived from the repin's imports,
    // spawned scripts and verify gates so a new input selects a rehearsal.
    generator: "scripts/generate-repin-trigger-paths.ts",
    artifacts: [".github/harn-repin-paths.yml"],
    checkJobLabel: "repin-trigger-paths",
  },
  {
    // The guarded groups of this registry, which the reviewer names with line
    // counts instead of reading, because their drift job already proves them.
    generator: "scripts/generate-review-verified-artifacts.ts",
    artifacts: ["spec/review-verified-artifacts.generated.json"],
    checkJobLabel: "review-verified-artifacts",
  },
  {
    // The current-topology CI latency baseline embeds the exact Actions runs
    // that produce every aggregate. Check mode deterministically recomputes
    // the projection without network access, so hand-edited aggregates, stale
    // topology, or changed product targets fail at author time.
    generator: "scripts/generate-ci-latency-baseline.harn",
    artifacts: [".github/ci-latency.json"],
    checkJobLabel: "ci-latency-baseline",
  },
  {
    // Durable experiment wire records belong to the experiment engine; the Harn
    // sealing helpers and portal Zod/types are projections of its JSON Schema catalog.
    generator: "scripts/generate-experiment-artifact-contracts.harn",
    artifacts: [
      "scripts/lib/experiment/generated/artifact-contracts.harn",
      "burin-portal/src/generated/experiment-artifact-contracts.ts",
    ],
    checkJobLabel: "experiment-artifact-contracts",
  },
  {
    // Golden `failure_marker_lines` output over a corpus of REAL toolchain failure
    // bodies mined from eval archives (bc#5582). It exists so the collapse of the
    // overlapping marker tables can be proven byte-identical; the golden records the
    // FIRST line a model reads on a failed verify, so drift is product behavior.
    generator: "scripts/generate-failure-marker-golden.harn",
    artifacts: [
      "Sources/BurinCore/Resources/pipeline-tests/fixtures/failure-marker-corpus/golden.jsonl",
    ],
    checkJobLabel: "failure-marker-golden",
  },
  {
    // Deterministic mutation corpus for the tool-call span replay rung: canonical calls
    // crossed with observed drift operators. Generated rather than mined so the rung covers
    // shapes no archived run happens to contain, and fully determined by the generator, so
    // unlike the mined corpus its staleness check needs no eval archives and runs in CI.
    generator: "scripts/generate-tool-call-mutations.harn",
    artifacts: [
      "Sources/BurinCore/Resources/pipeline-tests/fixtures/tool-call-spans/mutations.jsonl",
    ],
    checkJobLabel: "tool-call-mutations",
  },
  {
    // Harn ACP/wire protocol bindings, fetched from the pinned harn ref and
    // rendered per language; guarded by a byte-compare against the pinned ref.
    generator: "scripts/generate-protocol-bindings.ts",
    artifacts: [
      "Sources/BurinCore/ACP/HarnProtocol.generated.swift",
      "Sources/BurinCore/Harn/HarnRunSessionView.generated.swift",
      "crates/burin-tui/protocol/src/harn_protocol_generated.rs",
      "crates/burin-tui/protocol/src/harn_protocol_generated/",
      "burin-portal/src/generated/harn-protocol.ts",
    ],
    checkJobLabel: "protocol-bindings",
  },
  {
    // The host-capability surface: the canonical superset of every capability
    // namespace and operation any Burin host may implement, plus the headless
    // host's disposition over it. Both were hand-maintained peers reconciled by
    // scripts/check-harn-host-surface.harn until spec/host-capability-surface.json
    // became their single owner; the registry's schema makes a declared
    // operation with no headless answer unrepresentable.
    generator: "scripts/generate-host-capability-surface.harn",
    artifacts: [
      "Sources/BurinCore/Resources/harn-static-check-capabilities.json",
      "crates/burin-tui/host/headless-host-surface.json",
    ],
    checkJobLabel: "host-capability-surface",
  },
  {
    // The toolchain read-root registry: the fixed extra read surface a confined
    // child gets on top of Harn's presets. It is data because the invariant it
    // exists to make structural is that the sandbox never guesses from command
    // text; a reviewer must be able to see the whole surface in one file.
    generator: "scripts/generate-toolchain-read-roots.harn",
    artifacts: [
      "crates/burin-tui/engine/src/toolchain_read_roots.generated.rs",
      "Sources/BurinCore/Harn/ToolchainReadRoots.generated.swift",
    ],
    checkJobLabel: "toolchain-read-roots",
  },
  {
    // Product sandbox choice -> Harn profile a prepared run can mint. The
    // registry is the owner; the Rust match and the Harn allowlist are
    // projections so they cannot silently disagree the way they did in #7818.
    generator: "scripts/generate-sandbox-profile-mapping.harn",
    artifacts: [
      "crates/burin-tui/engine/src/sandbox_profile_mapping.generated.rs",
      "Sources/BurinCore/Resources/pipelines/lib/host/sandbox_profiles_generated.harn",
    ],
    checkJobLabel: "sandbox-profile-mapping",
  },
  {
    // The developer tools every surface detects with. The registry is the
    // owner; Swift reads it from the resource bundle and Harn carries a
    // generated projection, because a bundle read from inside the sandbox can
    // fail and an empty catalog reads as a host with no tools (bc#8991).
    generator: "scripts/generate-environment-tool-catalog.harn",
    artifacts: [
      "Sources/BurinCore/Resources/pipelines/lib/host/environment_catalog_generated.harn",
    ],
    checkJobLabel: "environment-tool-catalog",
  },
  {
    generator: "scripts/generate-research-eval-catalog.harn",
    artifacts: [
      "spec/research/eval-catalog.generated.json",
      "spec/research/eval-catalog.generated.json.sha256",
    ],
    checkJobLabel: "research-eval-catalog",
  },
  {
    generator: "scripts/generate-agent-tool-catalog.harn",
    artifacts: [
      "Sources/BurinCore/Resources/pipelines/lib/tool-contracts/agent-tools.generated.json",
      "Sources/BurinCore/Resources/pipelines/lib/tool-contracts/agent-tools.generated.json.sha256",
    ],
    checkJobLabel: "agent-tool-catalog",
  },
  {
    // Slash-command catalog, rendered to Swift + Rust from the shared source.
    generator: "scripts/generate-command-catalog.harn",
    artifacts: [
      "Sources/BurinCore/Commands/CommandCatalog.generated.swift",
      "crates/burin-tui/commands/src/catalog.generated.rs",
    ],
    checkJobLabel: "command-catalog",
  },
  {
    generator: "scripts/generate-launch-surface-visibility.harn",
    artifacts: [
      "Sources/BurinCore/Services/LaunchSurface.generated.swift",
      "crates/burin-tui/burin-feature-flags-rs/src/launch_surface_generated.rs",
      "site/src/lib/launch-surfaces.generated.ts",
    ],
    checkJobLabel: "launch-surface-visibility",
  },
  {
    generator: "scripts/generate-slash-command-reference.harn",
    artifacts: ["site/src/data/slash-commands.generated.ts"],
    checkJobLabel: "slash-command-reference",
  },
  {
    // The name of every command that ships a keyboard shortcut, in the two
    // forms the desktop reads: sentence case for the palette, the Settings
    // keybinding list, and the help center; Title Case for the macOS menu bar.
    // The label census in check-documentation-contracts.harn compares the same
    // rendering, so this artifact is guarded twice on purpose — that gate only
    // runs when the documentation path filter matches (#6365).
    generator: "scripts/generate-command-labels.harn",
    artifacts: ["Sources/BurinApp/Config/Localization/CommandLabel.generated.swift"],
    checkJobLabel: "command-labels",
  },
  {
    // Provider/model catalog: the Swift Codable binding plus the vendored
    // catalog JSON, schema, TS declarations, and runtime identity guard under
    // provider-catalog/ (copied into BurinCore resources).
    generator: "scripts/generate-model-catalog.ts",
    artifacts: [
      "Sources/BurinCore/Providers/HarnProviderCatalog.generated.swift",
      "Sources/BurinCore/Resources/provider-catalog/",
    ],
    checkJobLabel: "model-catalog",
  },
  {
    // Selector projection: every selector the provider catalog declares, with
    // the route the Rust resolver returns for it. Authored by that resolver so
    // the eval harness can read routes instead of re-deciding the grammar.
    generator: "crates/burin-tui/util/src/model_catalog_selector_routes.rs",
    artifacts: ["Sources/BurinCore/Resources/selector-routes.generated.json"],
    // No lint:harn --check guards this one, and deliberately so: the authority
    // is Rust code, and a TS or Harn re-derivation of the grammar would be the
    // third copy this artifact exists to delete. The drift guard is the Rust
    // test `selector_routes_artifact_is_current` in
    // crates/burin-tui/util/src/model_catalog_selector_routes_tests.rs, which
    // runs in the Rust TUI CI job. The generate-selector-routes binary writes
    // through the same resolver without compiling the crate's test features.
    checkJobLabel: null,
    unguardedReason:
      "Guarded by a Rust test rather than a lint:harn job; a node-side --check " +
      "would have to re-implement the selector grammar the artifact exists to " +
      "give one owner.",
  },
  {
    // Credential secret catalog, rendered to Swift from the pinned harn crate.
    generator: "scripts/generate-secret-catalog-swift.ts",
    artifacts: ["Sources/BurinCore/Security/CredentialSecretCatalog.generated.swift"],
    checkJobLabel: "secret-catalog-swift",
  },
  {
    // Crystallization bundle manifest, rendered to Swift from the pinned
    // harn-vm serde types so the IDE inbox reads the schema Harn writes.
    generator: "scripts/generate-crystallization-bundle-swift.ts",
    artifacts: ["Sources/BurinCore/Harn/CrystallizationBundleManifest.generated.swift"],
    checkJobLabel: "crystallization-bundle-swift",
  },
  {
    // Newest Harn run-tape format the IDE timeline decoder was reviewed against.
    generator: "scripts/generate-run-tape-format-swift.ts",
    artifacts: ["Sources/BurinApp/Services/Workspace/RunTapeFormat.generated.swift"],
    checkJobLabel: "run-tape-format",
  },
  {
    // "Report a problem" contract, rendered to Rust + Swift so the TUI and IDE
    // share one report shape (bc#10164).
    generator: "scripts/generate-support-report-contract.harn",
    artifacts: [
      "Sources/BurinCore/Support/SupportReportContract.generated.swift",
      "crates/burin-tui/util/src/support_report_contract_generated.rs",
    ],
    checkJobLabel: "support-report",
  },
  {
    generator: "scripts/generate-design-metrics.harn",
    artifacts: ["Sources/BurinApp/Config/DesignSystem/DesignMetrics.generated.swift"],
    checkJobLabel: "design-metrics",
  },
  {
    // Theme packs, rendered to Swift + Rust through the harn runtime.
    generator: "scripts/generate-theme-packs.harn",
    artifacts: [
      "Sources/BurinCore/Settings/ThemePacks.generated.swift",
      "crates/burin-tui/util/src/theme_packs_generated.rs",
    ],
    checkJobLabel: "theme-packs",
  },
  {
    // Status-line chip priorities and the simplified floor, rendered to Swift +
    // Rust so the TUI and IDE keep the same chips at the same rung.
    generator: "scripts/generate-status-line-items.harn",
    artifacts: [
      "Sources/BurinCore/StatusLine/StatusLineItem.generated.swift",
      "crates/burin-tui/render/src/status_line_items_generated.rs",
    ],
    checkJobLabel: "status-line-items",
  },
  {
    // Transcript density tables (notice-code classes and exploration tools),
    // rendered to Swift + Rust so the TUI and IDE hide the same notice for the
    // same recorded reason (#7744).
    generator: "scripts/generate-transcript-density.harn",
    artifacts: [
      "Sources/BurinCore/Transcript/TranscriptDensity.generated.swift",
      "crates/burin-tui/state/src/transcript_density_generated.rs",
    ],
    checkJobLabel: "transcript-density",
  },
  {
    generator: "scripts/generate-turn-stop-notices.harn",
    artifacts: [
      "Sources/BurinCore/Harn/TurnStopNotices.generated.swift",
      "crates/burin-tui/session-core/src/stop_notices_generated.rs",
      "Sources/BurinApp/Resources/Localization/en.lproj/TurnStopNotices.generated.strings",
      "Sources/BurinApp/Resources/Localization/de.lproj/TurnStopNotices.generated.strings",
      "Sources/BurinApp/Resources/Localization/es.lproj/TurnStopNotices.generated.strings",
      "Sources/BurinApp/Resources/Localization/fr.lproj/TurnStopNotices.generated.strings",
      "Sources/BurinApp/Resources/Localization/it.lproj/TurnStopNotices.generated.strings",
      "Sources/BurinApp/Resources/Localization/ja.lproj/TurnStopNotices.generated.strings",
      "Sources/BurinApp/Resources/Localization/ko.lproj/TurnStopNotices.generated.strings",
      "Sources/BurinApp/Resources/Localization/pt-BR.lproj/TurnStopNotices.generated.strings",
      "Sources/BurinApp/Resources/Localization/ru.lproj/TurnStopNotices.generated.strings",
      "Sources/BurinApp/Resources/Localization/zh-Hans.lproj/TurnStopNotices.generated.strings",
    ],
    checkJobLabel: "turn-stop-notices",
  },
  {
    // Each Burin tool's declared kind and side-effect level, from the
    // pipelines' annotation registry, so `permissions explain` evaluates a
    // tool the way its live call is evaluated (#9380).
    generator: "scripts/generate-tool-side-effects.harn",
    artifacts: [
      "crates/burin-tui/permissions/src/permission_policy/tool_side_effects_generated.rs",
      "Sources/BurinCore/Tools/Definitions/ToolCatalog.generated.swift",
      "crates/burin-tui/state/src/tool_vocabulary_generated.rs",
    ],
    checkJobLabel: "tool-side-effects",
  },
  {
    // Harn's SDK and native protocol constants share the pinned OpenAPI owner.
    generator: "scripts/check-harn-agents-sdk-drift.ts",
    artifacts: [
      "editor-extension/src/generated/harn-agents-api/",
      "Sources/BurinCore/Harn/HarnAgentsProtocol.generated.swift",
      "crates/burin-tui/protocol/src/harn_agents_protocol.generated.rs",
    ],
    checkJobLabel: "harn-agents-sdk-drift",
  },
  {
    // The `burin headless` CLI reference, rendered from the clap command tree by
    // `render_reference` in crates/burin-tui/headless/src/reference.rs (a Rust
    // generator, not a repo script — regenerate with `make headless-reference`).
    //
    // TWO guards, because neither alone is reached from both directions. The
    // Rust test reference::tests::reference_page_is_current re-renders the whole
    // page and owns the `--help` bodies, but it runs only when the Rust CI path
    // filter fires. The `headless-cli-reference` lint job owns the subcommand
    // inventory with no cargo build, so a hand-edit to the page is caught in the
    // docs/lint batch. The page is also listed in the ci.yml `rust-tui` path
    // filter so editing it triggers the authoritative test too.
    generator: "crates/burin-tui/headless/src/reference.rs (render_reference)",
    artifacts: ["docs/headless-cli-reference.md", "crates/burin-tui/headless/reference-arguments.json"],
    checkJobLabel: "headless-cli-reference",
  },
]

// This is a projection, not a second authoring list. The coverage checker
// independently discovers tracked generator scripts before comparing them.
export const FILE_BASED_GENERATORS: string[] = [...new Set(
  GENERATED_ARTIFACTS.map(group => group.generator)
    .filter(generator => /^scripts\/[^\s]+\.(?:ts|mjs|harn|sh)$/.test(generator)),
)].sort()
