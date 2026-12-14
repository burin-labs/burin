# Swift and native host guidance

- Keep `BurinCore` cross-platform and free of SwiftUI/AppKit. Native UI and
  app-only services belong in `BurinApp`.
- Add platform interfaces and per-OS adapters before excluding non-Apple
  platforms. Use existing `BurinLogger`, `MutexBox`, `CredentialService`, and
  `FileSystemWatcher` facades.
- Burin hosts expose editor/product facts, approval UX, concrete mutations, and
  undo/redo. Harn owns orchestration and lifecycle semantics.
- Keep Swift protocol handling generated from Harn. Do not add parallel ACP,
  A2A, MCP, completion, or tool-call parsers.
- Resolve machine-global settings and credentials outside the Harn sandbox,
  then inject typed pipeline input. Pipelines cannot read `~/.burin` directly.
- Keep user-visible controls and states semantically aligned with TUI/headless.
- Feature flag parsing and resolution belong to `burin-feature-flags` through
  the native projection. Swift owns file access and observers. See
  [Feature flag snapshots](../docs/design/feature-flag-snapshots.md).
- Reuse `BurinActionButton` for workspace entry points and inline remedies so
  their emphasis, hover response, and compact sizing stay consistent.
- Action buttons use `.buttonStyle(.burinPrimary / .burinStandard / .burinDestructive)` (or
  `.burinControl(_:)`) with `.controlSize`. `lint:swift` rejects the system `.bordered` and
  `.borderedProminent` styles outside `Config/DesignSystem/`.
- Text fields use `.textFieldStyle(.burin)` and toggles use `.toggleStyle(.burinSwitch / .burinCheckbox / .burinChip)`;
  windows default unstyled toggles to `.burinCheckbox`. `lint:swift` rejects `.roundedBorder` and the system
  `.switch`/`.checkbox`/`.button` toggle styles outside `Config/DesignSystem/`. Inline editors and search chrome keep `.plain`.
- Settings nav labels and control headings use sentence case (e.g. "Default
  mount mode", "Models & keys", not Title Case). Put user-facing settings copy
  in `SettingsL10n` / `L10n`, and lead with the user outcome rather than
  internal mechanism names. Keep proper nouns and acronyms (API, MCP, URL).
- Use `BurinLogger(subsystem:category:)`; do not add `print()` or direct
  `os.Logger` use in `BurinCore`.
- Route product chrome through `BurinColors`, generated from
  `spec/theme-packs.json`. `scripts/check-chrome-colors.harn` blocks numeric
  color literals and the theme-owned `.blue`/`.purple`/`.indigo` hues. Colors
  that describe authored content — user data, third-party branding, a syntax
  palette, an illustration — belong in a file on that gate's content allowlist.
- Transcript density (which notice codes hide at which level, which tools fold
  into one exploration row) is read from `TranscriptDensity.generated.swift`,
  projected from `spec/transcript-density.json`. Do not add a code or tool
  name in Swift; edit the spec and run `pnpm run codegen:transcript-density`.
- Status-line chip priorities and the simplified floor are read from
  `StatusLineItem.generated.swift`, projected from `spec/status-line-items.json`.
  Edit the spec and run `pnpm run codegen:status-line-items`.
- Import Foundation first, then packages, then internal modules. Guard
  Foundation submodules needed only on some platforms.
- Run the narrow `make swift-test ARGS='--filter ...'`; run `make swift-test`
  when shared logic changes. Exercise the native canonical path for product
  claims.
