# Keybindings

Burin Code stores user-defined keyboard shortcuts in a VS Code-compatible
`keybindings.json` file. Defaults are baked into the application; the file
holds overrides applied on top. **The same file feeds the macOS IDE and
the TUI** — remapping `tui.toggleDebug` works whether you're in the
graphical editor or `burin` on the command line.

## File location

- macOS / Linux: `~/.burin/keybindings.json`
- Windows: `%USERPROFILE%\.burin\keybindings.json`

If the file does not exist, Burin uses the built-in defaults. Open it from
**Settings → Keyboard → Edit keybindings.json** in the IDE (Burin will
create an empty `[]` file the first time you click the button so your
editor opens onto a valid template). The TUI reads the file on every
launch — edit it in any text editor and restart `burin` to pick up the
changes.

## File format

```json
[
  { "key": "cmd+t", "command": "burin.openProjectSearch" },
  { "key": "cmd+shift+p", "command": "burin.openCommandPalette" },
  { "key": "cmd+s", "command": "-burin.saveFile" }
]
```

Each entry is an object with two required fields plus one optional one:

- `key` (required) — key combination, e.g. `cmd+shift+f`. Modifier tokens:
  `ctrl`, `shift`, `alt` (or `option`), `cmd` (or `meta`).
- `command` (required) — command ID. Prefix with `-` to **remove** the
  matching default binding.
- `when` (optional) — reserved for VS Code-style context expressions.
  The desktop keeps entries with a nonempty condition inactive and shows a
  reason in Keyboard settings. The TUI currently ignores the condition.

### Pasting from VS Code

A subset of VS Code command IDs is accepted as aliases for the matching
`burin.*` commands, so pasting your VS Code keybindings file works without
edits for the commands Burin supports:

- `workbench.action.showCommands` → `burin.openCommandPalette`
- `workbench.action.findInFiles` → `burin.openProjectSearch`
- `workbench.action.files.save` → `burin.saveFile`
- `editor.action.commentLine` → `burin.editor.toggleLineComment`
- … and many more (see the full list in `KeybindingAction+CommandID.swift`).

Unknown command IDs are preserved without changing desktop shortcuts, so a
terminal command or an unsupported VS Code command cannot displace a desktop
command. Unsupported desktop keys and sequences are also inactive.

## Removing default bindings

Add an entry with the command prefixed by `-`:

```json
[
  { "key": "cmd+s", "command": "-burin.saveFile" }
]
```

Omitting `key` removes every default binding for the command:

```json
[
  { "key": "", "command": "-burin.toggleTerminal" }
]
```

## Shortcut precedence

On the desktop, the last applicable addition wins its key combination. Raw
file additions can give a command several shortcuts. **Remap** in Keyboard
settings replaces the command's old shortcuts with the recorded key instead.
Every supported command stays listed, even when it has no shortcut.

Desktop reset removes desktop overrides and preserves terminal entries. Failed
saves leave the active shortcuts unchanged and show an error. Returning to
Keyboard settings reloads external edits; malformed edits leave the last working
shortcuts active so you can repair the file.

The TUI is stricter: `burin` refuses to start if any same-context conflict is
present and prints the offending key, context, and commands so you can
fix `keybindings.json` and relaunch.

Conflicts are scoped by *context*: `tui.review.back` and `tui.cancel`
can both bind `escape` because they belong to different surfaces (the
review pane vs. the top-level TUI). Two distinct commands sharing the
same key *within* one context is what gets flagged.

## TUI commands

The TUI command IDs follow the `tui.<area>.<verb>` convention. See
[`crates/burin-tui/input/src/defaults.rs`](../../crates/burin-tui/input/src/defaults.rs)
for the canonical TUI command list and default chords. Runtime parsing and
conflict resolution live alongside it in `crates/burin-tui/input/src/`.

Composer editing commands are part of that same registry, so readline and
macOS word-motion defaults can be replaced instead of being hard-coded:

```json
[
  { "key": "ctrl+w", "command": "-tui.prompt.deleteWordBefore" },
  { "key": "alt+h", "command": "tui.prompt.moveWordLeft" },
  { "key": "alt+l", "command": "tui.prompt.moveWordRight" }
]
```

## Chord bindings

A binding's key may be a space-separated sequence, which fires only when the
whole sequence is entered in order:

```json
{ "key": "ctrl+x ctrl+e", "command": "tui.prompt.launchEditor" }
```

That one ships as a default: it is the readline spelling of "edit this buffer
in your editor", alongside the single-key `ctrl+g`. A partially entered chord
expires after one second, so a leader key pressed by accident does not stay
armed and swallow whatever you type next.

A key bound on its own cannot also be the first key of a longer chord. The
resolver would have to hold the single key pending to see whether the longer
one is coming, which makes the single key feel broken. `ctrl+x` is therefore
left unbound on its own.

## Transcript density

`ctrl+t` (`tui.transcript.cycleDensity`) walks the transcript through Minimal,
Standard, and Full, and writes the choice to `tui.transcriptDensity` in
`~/.burin/config.json`. `ctrl+o` is what some other agents bind for this; Burin
already uses it to copy the last assistant message.

`ctrl+x ctrl+t` (`tui.transcript.openInEditor`) writes the whole session to a
temporary markdown file and hands it to whatever opens `.md` on your system.
Set `BURIN_TUI_OPEN_COMMAND` to choose the handler yourself. Nothing is read
back, so editing that file changes only the copy.

Editing the prompt is the other direction and does block: `ctrl+g` and
`ctrl+x ctrl+e` run `$VISUAL`, then `$EDITOR`, then `vi`, and read the file
back when the editor exits. A graphical editor must be told to wait, as in
`EDITOR="code --wait"`, or it returns immediately and your edits are lost.

## Context precedence

Each binding has a *context* (`global`, `prompt`, `review`, `approval`, …).
Bindings only fire when their owning surface is mounted, so two commands
sharing the same key in different contexts coexist cleanly:

- `escape` is bound to `tui.cancel` (`global`) and `tui.review.back`
  (`review`). When the Review pane is open it wins; otherwise the global
  cancel wins.
- `ctrl+f` is bound to `tui.openTranscriptSearch` (`global`). The prompt
  composer does *not* bind `ctrl+f` by default — cursor movement is via
  arrow keys — so the global binding always opens the search overlay. If
  you rebind `ctrl+f` into the `prompt` context (e.g. an emacs-style
  `forward-char` shortcut), the prompt binding wins whenever the prompt
  composer has focus and the global binding only fires when the composer
  isn't on screen.

## Single-hand profile

Settings → Keyboard exposes an "Apply single-hand profile" option that adds
function-key bindings (`F5`–`F11`) for the most common navigation commands.
The profile lives as a set of `keybindings.json` entries — modifying them is
no different from any other override.
