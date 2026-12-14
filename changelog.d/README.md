# `changelog.d/` — TUI changelog fragments

Each user-visible TUI change drops a single markdown file in this directory.
At release time `scripts/bump-tui.harn` reads every fragment, groups them by
category, folds them into a dated `## <version>` section in
`crates/burin-tui/CHANGELOG.md`, and deletes the fragments in the same release
commit.

This is a small adaptation of [towncrier](https://towncrier.readthedocs.io),
implemented in Harn so it can run inside the same harness tooling as the TUI.
It exists to
remove `## Unreleased` as a merge-conflict hot spot: two PRs that both add a
bullet to `## Unreleased` conflict on every line they touch, but two PRs that
each add their own `1492.added.md` / `1493.fixed.md` fragment file never touch
the same path.

## File format

```text
changelog.d/<id>.<category>.md
```

- **`<id>`** — the PR or issue number this fragment describes. Numeric is best
  (sorts deterministically inside a category); slugs like `screen-reader-mode`
  are accepted too. The id is _not_ rendered into the published changelog — it
  exists solely to make filenames unique. If two fragments need the same
  id+category, suffix the later one (`1492-2.fixed.md`).
- **`<category>`** — one of `added`, `changed`, `fixed`. Maps 1:1 to a
  `### Heading` in the assembled section, emitted in that order (matching the
  existing `tui/CHANGELOG.md` sections).
- **`.md`** — must be markdown. Files that don't match the
  `<id>.<category>.md` shape (including this `README.md`, the `.gitkeep`, and
  the `.markdownlint-cli2.jsonc`) are ignored by the assembler.

## Body format

The body is the bullet(s) that would otherwise be hand-typed under
`### Added` / `### Changed` / `### Fixed` in `tui/CHANGELOG.md`. Do not include
the `### Heading` line itself — the assembler adds it. Multiple bullets per
fragment are fine.

Example: `changelog.d/1492.fixed.md`

```markdown
- `/restore both` partial failures now surface a recoverable summary instead of
  a bare error (#1492).
```

## Authoring

The quick path writes a fragment for you:

```sh
pnpm run tui:changelog "short note"          # -> changed
pnpm run tui:changelog --added "..."
pnpm run tui:changelog --fixed "..."
pnpm run tui:changelog --id 1492 --fixed "..."   # explicit id
```

- One fragment per logical change. A PR that ships a feature _and_ a related
  fix is welcome to land two fragments (e.g. `1492.added.md` and
  `1492.fixed.md`) — the two-segment filename naturally supports this.
- Cite the PR or issue number in the body too (`(#1492)`), not just in the
  filename. Filenames are not rendered; in-body citations are how a reader
  navigates back to the source.

## Pre-commit gate

`scripts/check-tui-changelog.harn` fails a commit that adds more than 150 LOC of
`crates/burin-tui/**/*.rs` (since the last `tui-v*` tag) unless a new
`changelog.d/` fragment is staged. Bypass once with `BURIN_SKIP_TUI_CHANGELOG=1`
for genuine WIP commits.
