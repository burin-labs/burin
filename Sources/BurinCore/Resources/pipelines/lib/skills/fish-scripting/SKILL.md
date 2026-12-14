---
name: fish-scripting
short: fish is not POSIX shell; use fish lists, `set`, `string`, and `env VAR=value cmd` syntax.
description: Use this skill when writing or debugging fish scripts, fish config, fish one-liners, or shell automation that must run under fish rather than POSIX, Bash, or zsh.
when-to-use: The task or project files indicate fish, config.fish, .fish scripts, or fish-specific command automation.
user-invocable: false
disable-model-invocation: false
allowed-tools: ["*"]
paths: ["**/*.fish", "config.fish"]
---

# fish scripting

fish has its own language. Do not paste POSIX/Bash syntax into a fish script.

## Rules

- Set variables with `set`, not `VAR=value`:

  ```fish
  set -l paths a.txt b.txt
  command -- $paths
  ```

- Export with `set -gx NAME value`. For one command, use `env NAME=value cmd`.
- Command substitution uses parentheses:

  ```fish
  set files (git ls-files '*.rs')
  ```

- Use `string` subcommands for text work instead of `sed` pipelines when the
  repo already uses fish idioms.
- Check command status with `$status`.
- Define functions with `function name ... end`. Use `argparse` for non-trivial
  flags.
- Do not assume `.profile`, `.bashrc`, or `.zshrc` behavior applies to fish.

## Verification

- Run `fish -n path/to/script.fish`.
- Run the smallest command fixture under `fish -c '...'` when editing inline
  fish snippets.
