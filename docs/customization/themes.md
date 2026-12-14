# Themes

Burin ships five bundled community themes and accepts user-defined or
VS Code-compatible JSON themes dropped into a directory.

## Built-in themes

- `auto` (`/theme system`) — follow the OS appearance
- `light` (`/theme light`)
- `dark` (`/theme dark`)

## Bundled community themes

Burin bundles the following themes inside the app — switch with `/theme <id>`
or pick them from **Settings → Appearance → Custom themes**:

- `tokyo-night`
- `solarized-dark`
- `nord`
- `catppuccin-mocha`
- `github-dark`

## User themes directory

- macOS / Linux: `~/.burin/themes/`
- Windows: `%USERPROFILE%\.burin\themes\`

Drop a `<name>.json` file into the directory and it appears on next launch
(or click "Refresh" in Settings to pick it up immediately).

## File format

Burin auto-detects two formats based on the JSON structure:

### VS Code theme format (recommended for community themes)

```json
{
  "name": "Tokyo Night",
  "type": "dark",
  "colors": {
    "editor.background": "#1a1b26",
    "editor.foreground": "#a9b1d6",
    "editor.selectionBackground": "#28344a",
    "editorCursor.foreground": "#c0caf5",
    "editorLineNumber.foreground": "#3b4261",
    "sideBar.background": "#16161e",
    "panel.border": "#101014",
    "focusBorder": "#7aa2f7"
  },
  "tokenColors": [
    { "scope": "comment", "settings": { "foreground": "#565f89" } },
    { "scope": ["keyword", "keyword.control"], "settings": { "foreground": "#bb9af7" } },
    { "scope": "string", "settings": { "foreground": "#9ece6a" } }
  ]
}
```

Burin maps a curated subset of VS Code keys onto its color slots; unknown
keys are ignored with no warning to the user, so most published VS Code
themes load with zero edits.

### Burin native (flat) format

```json
{
  "id": "my-theme",
  "name": "My Theme",
  "isDark": true,
  "editorBackground": "#181818",
  "editorForeground": "#dcdcdc",
  "syntaxKeyword": "#c586c0",
  "syntaxString": "#ce9178"
}
```

Useful for hand-rolled themes or for exporting the active theme as a
self-contained file (Settings → Appearance → Export theme).

## Slash commands

- `/theme` or `/theme list` — show every available theme with the active one marked
- `/theme <name>` — apply a theme by id or display name
- `/theme dark` / `/theme light` / `/theme system` — switch built-ins
- `/theme import <path>` — import and apply a theme from disk

## Importing a VS Code theme

```sh
/theme import ~/Downloads/dracula.json
```

Burin copies the file into `~/.burin/themes/` so it survives across
restarts, translates VS Code color keys into Burin's slots, and immediately
applies it. If the file declares a `name` in the JSON, that becomes the
theme's display name; otherwise the basename is used.
