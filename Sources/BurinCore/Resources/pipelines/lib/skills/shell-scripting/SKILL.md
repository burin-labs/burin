---
name: shell-scripting
short: Choose the shell deliberately, quote expansions, use arrays for argv, and verify scripts with the target shell.
description: Use this skill when writing, reviewing, or debugging shell commands, scripts, package scripts, Makefile recipes, CI shell snippets, quoting, argv construction, exits, traps, temp files, or cross-shell behavior.
when-to-use: The repository contains shell scripts, Makefile or package scripts that call a shell, or the task asks for command-line automation.
user-invocable: false
disable-model-invocation: false
allowed-tools: ["*"]
paths: ["**/*.sh", "**/*.bash", "**/*.zsh", "**/*.fish", "Makefile", "package.json"]
---

# Shell scripting

Pick the shell before writing syntax. POSIX `sh`, Bash, zsh, and fish differ in
arrays, word splitting, glob failures, assignment syntax, and startup files.

## Rules

- Treat command arguments as argv, not as one string. Use arrays in Bash/zsh or
  `set --` in POSIX sh.
- Quote parameter expansions unless you are intentionally asking the shell to
  split or glob. Prefer `"${array[@]}"`, `"$@"`, and `printf '%s\n'`.
- Do not write `for x in $(command)`. Use a loop over lines only when line
  splitting is the data contract. Use NUL-delimited input for paths when the
  producer and shell support it.
- Put a shebang on generated scripts. Match the file's existing shebang when
  editing.
- Keep interactive startup files out of non-interactive scripts. Do not source
  `.zshrc`, Oh My Zsh, `.bashrc`, or fish config from CI scripts.
- Use `mktemp -d` plus `trap` for scratch space. Keep build caches under the
  worktree when concurrent agents may be working in sibling worktrees.
- Avoid shell-specific syntax in `#!/bin/sh` files. Arrays, `[[ ... ]]`,
  process substitution, and `source` are not POSIX sh.

## Verification

- Syntax check with the target shell: `bash -n`, `zsh -n`, `fish -n`, or
  `sh -n`.
- Run `shellcheck` when the repo already uses it or it is available.
- Test with arguments containing spaces, newlines, globs (`*?[`), and empty
  strings when argv handling is part of the behavior.
