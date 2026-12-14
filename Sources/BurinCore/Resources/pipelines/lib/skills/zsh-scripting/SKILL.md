---
name: zsh-scripting
short: Native zsh does not word-split scalar expansions; use arrays/split flags, `print -r --`, local option scopes, and `set -eu` + `setopt pipefail` rather than Bash's `set -euo pipefail`.
description: Use this skill when writing or debugging zsh scripts, zsh one-liners, Oh My Zsh-adjacent automation, or shell code involving zsh word splitting, arrays, glob options, raw scalar output, local option scopes, or Bashism traps such as `set -euo pipefail`.
when-to-use: The task or project files indicate zsh, Oh My Zsh, .zshrc/.zshenv files, .zsh scripts, or zsh-specific command automation.
user-invocable: false
disable-model-invocation: false
allowed-tools: ["*"]
paths: ["**/*.zsh", ".zshrc", ".zshenv", ".zprofile"]
---

# zsh scripting

Native zsh is not Bash with a different prompt. The biggest footgun: zsh does
not word-split unquoted scalar parameter expansions by default.

```zsh
SP="/tmp/a /tmp/b"
for p in $SP; do print -r -- "$p"; done   # one iteration in native zsh
```

## Rules

- Use arrays for argv:

  ```zsh
  paths=(/tmp/a /tmp/b)
  command -- "${paths[@]}"
  ```

- Split a scalar only when that is the intended behavior. Prefer a structured
  source. If you must split a scalar, use zsh's explicit split flag:

  ```zsh
  args="--one 1 --two 2"
  command ${=args}
  ```

- Split lines with zsh flags, not by hoping `$var` behaves like Bash:

  ```zsh
  lines=("${(@f)output}")
  ```

- Do not use bare `print "$body" > file` for file content. Bare `print`
  interprets backslash escapes and option-like leading text. Write arbitrary
  scalar content with a raw output primitive:

  ```zsh
  print -r -- "$template_body" > "$repo/.github/pull_request_template.md"
  ```

- For standalone scripts, prefer plain top-level assignments or wrap the work in
  `main()` and keep `local` declarations inside that function:

  ```zsh
  main() {
    emulate -L zsh
    local -a paths=(/tmp/a "/tmp/b with spaces")
    for path in "${paths[@]}"; do
      print -r -- "$path"
    done
  }
  main "$@"
  ```

- Do not copy Bash's `set -euo pipefail` line into zsh. In native zsh,
  clustered `set` flags can be parsed differently than Bash expects; use
  explicit zsh options instead:

  ```zsh
  set -eu
  setopt pipefail
  ```

- Start reusable zsh functions with a local emulation scope:

  ```zsh
  my_fn() {
    emulate -L zsh
    setopt pipefail
    # ...
  }
  ```

- Be deliberate with globs. zsh errors on unmatched globs unless `NULL_GLOB`
  is set. Use a local scope: `setopt local_options null_glob`.
- Do not source Oh My Zsh from scripts. It is interactive prompt setup, not a
  script runtime. Check `$ZSH`, `~/.oh-my-zsh`, or `.zshrc` only as preference
  signals.
- Remember zsh arrays are one-indexed by default. Do not copy Bash index logic
  blindly.

## Verification

- Run `zsh -n path/to/script.zsh`.
- Run a fixture in clean mode when startup files might affect behavior:
  `zsh -f path/to/script.zsh`.
- Include an argv test with spaces and glob characters.
