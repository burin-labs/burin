---
name: bash-scripting
short: Use Bash arrays, `"$@"`, `[[ ... ]]`, traps, and strict-mode settings with care.
description: Use this skill when writing or debugging Bash scripts, Bash-specific command automation, strict-mode shell code, arrays, traps, process substitution, or CI scripts that run under Bash.
when-to-use: The task or project files indicate Bash, .bashrc/.bash_profile files, .bash scripts, Bash shebangs, or Bash-specific shell automation.
user-invocable: false
disable-model-invocation: false
allowed-tools: ["*"]
paths: ["**/*.bash", "**/*.sh", ".bashrc", ".bash_profile", ".bash_login"]
---

# Bash scripting

Use Bash features when the file is a Bash file. Do not put Bash-only syntax in a
POSIX `sh` script.

## Rules

- Use arrays for argv and pass them with `"${array[@]}"`.
- Preserve user arguments with `"$@"`, not `$*`.
- Use `[[ ... ]]` for Bash conditionals. Use `[ ... ]` only when staying POSIX.
- Read lines with `while IFS= read -r line; do ...; done`.
- For NUL-delimited paths, use `while IFS= read -r -d '' path; do ...; done`.
- Treat `set -e` as a sharp tool. Prefer explicit checks around commands whose
  failure is expected. If strict mode is appropriate, use:

  ```bash
  set -Eeuo pipefail
  ```

- Add traps for cleanup:

  ```bash
  tmp="$(mktemp -d)"
  trap 'rm -rf "$tmp"' EXIT
  ```

- Avoid `eval`. If a command needs dynamic arguments, build an array.

## Verification

- Run `bash -n path/to/script`.
- Run `shellcheck path/to/script` when available.
- Test with spaces, empty args, and paths beginning with `-`.
