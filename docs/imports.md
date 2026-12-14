# Compatibility Imports

Burin can diagnose repo-local agent assets from other coding tools and import
the safe OpenCode subset into Burin/Harn-native files.

## Diagnose

```sh
burin diagnose imports --json
burin headless diagnose imports
```

The report is read-only. It scans the selected project for:

- `AGENTS.md` and `CLAUDE.md` instruction files
- OpenCode `opencode.json`, `opencode.jsonc`, and `.opencode/` assets
- Claude Code `.claude/settings.json`, skills, commands, and agents
- `.agents/` skills, agent definitions, and plugin marketplace metadata
- common MCP config files such as `.mcp.json`, `.cursor/mcp.json`, and
  `.windsurf/mcp_config.json`

Each item is classified as `imported`, `partially_supported`, `unsupported`,
or `risky`, with a recommended next action and planned native write paths.

## OpenCode Import

```sh
burin import opencode --dry-run --json
burin import opencode
burin headless import opencode --dry-run
```

OpenCode import is non-destructive. Source files under `.opencode/` are never
edited or deleted. The importer writes generated review artifacts instead:

- `.harn/skills/<name>/SKILL.md` for project-visible imported commands,
  markdown agents, and skills
- `.burin/imports/opencode/package/harn.toml` plus package-local `skills/`
  mirrors for Harn package review
- `.burin/permission-policy.json` rules for OpenCode permission config
- `.burin/mcp.json` entries for OpenCode MCP server declarations
- `.burin/imports/opencode/package/tools/*.md` review stubs for custom
  JavaScript or TypeScript tools

Custom OpenCode tools and plugins are not activated automatically. They need a
real Harn package tool wrapper before they should appear as callable tools.

## Permission Mapping

Both legacy OpenCode permission bags and current tool-scoped permission objects
map into the Harn approval policy shape:

```json
{
  "permission": {
    "bash": {
      "git status": "allow",
      "rm -rf *": "deny"
    },
    "edit": "ask",
    "webfetch": {
      "https://api.example.com/*": "deny"
    }
  }
}
```

This becomes rules with `tool`, `command`, `path`, or `url` matchers in
`.burin/permission-policy.json`. Existing rules are preserved; generated rules
are skipped when their stable id is already present.

## Review Checklist

Before committing generated artifacts:

- Check `.burin/mcp.json` for copied headers, env names, or machine-specific
  values.
- Review generated skills for broad behavioral instructions that should remain
  local context instead.
- Keep JavaScript/TypeScript tool stubs as documentation until the tool has a
  Harn-native callable wrapper.
- Delete generated artifacts that do not belong in the repo.
