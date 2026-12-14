---
name: remote-environment-ops
short: Operate shared local or remote machines with explicit resource checks, safe cleanup, and isolated toolchains.
description: Use this skill when working over SSH or on shared development machines, GPU boxes, CI runners, devcontainers, or remote build/eval hosts. Use it for disk-space cleanup, process/resource coordination, installing toolchains such as Cargo/rustup, cache hygiene, remote background jobs, and avoiding interference with other users or agent sessions.
when-to-use: The task mentions SSH, remote hosts, Linux boxes, runners, GPU machines, disk pressure, cache cleanup, toolchain installation, or project files such as ansible.cfg, Terraform/Pulumi configs, devcontainers, deploy scripts, or coordination metadata.
user-invocable: false
disable-model-invocation: false
allowed-tools: ["run", "look", "search"]
paths: [".devcontainer/**", "ansible.cfg", "inventory/**", "inventories/**", "**/*.tf", "Pulumi.yaml", "deploy.*", "scripts/deploy.*", ".github/workflows/**"]
---

# Remote Environment Ops

Treat any remote host or shared local machine as a live multi-user system.

## First pass

- Identify the machine and lane before changing it: `hostname`, `pwd`, `whoami`, `git status --short`, and the relevant coordination file or process list.
- Check resources before long work: `df -h`, `du -xhd1` on candidate roots, `free -h`, `ps -eo pid,user,etime,pcpu,pmem,command`, and `nvidia-smi` when GPUs matter.
- Prefer isolated scratch and cache paths you own. Use clear names under a user-owned temp/cache root and record the path in the final status.
- Start long remote commands with a durable handle, log path, PID, and cleanup plan. Avoid silent detached jobs.

## SSH and shell

- Keep remote commands explicit: `ssh host 'bash -lc ...'` for Bash semantics, `ssh host 'zsh -lc ...'` only when zsh behavior is required.
- Use a single-quoted heredoc for multi-line remote scripts so local shell expansion cannot leak secrets or corrupt quoting:

```bash
ssh host 'bash -s' <<'REMOTE'
set -euo pipefail
hostname
df -h "$HOME"
REMOTE
```

- Do not echo secrets, tokens, `.env` contents, SSH keys, or credential-bearing process argv.

## Disk cleanup

- Measure first, delete second. Show the specific directory sizes that justify cleanup.
- Delete only reproducible artifacts you own, or that the project clearly
  regenerates. That means `target/`, `.build/`, `.swiftpm/`, `.next/`, `dist/`,
  `node_modules/`, tool caches, old logs, and managed remote-offload scratch.
- Avoid broad destructive commands from `$HOME` or `/`. No unscoped `rm -rf`,
  and no `docker system prune -a --volumes`. No `cargo clean` against a shared
  `CARGO_TARGET_DIR` either, unless that shared cache is being reset on purpose.
- For compiler caches such as `sccache`, inspect health and configured maximum size before deleting or depending on the cache. Prefer a finite host-policy cap through `~/.config/sccache/config` or `SCCACHE_CACHE_SIZE`; an uncapped global cache is a shared-host disk risk.
- For Docker, prefer scoped cleanup: stopped containers for this project, dangling images, named compose project resources, and BuildKit cache entries after checking ownership/age.

## Toolchains

- Prefer project-declared versions from `.tool-versions`, `.mise.toml`, `rust-toolchain.toml`, `packageManager`, `go.mod`, `Package.swift`, or CI config.
- Install in user space unless the user explicitly asked for system-wide changes. After install, smoke-test the exact binary path and version.
- For Rust/Cargo in parallel worktrees, choose the target-dir deliberately. Per-worktree `CARGO_TARGET_DIR` avoids lock contention; a shared target dir can serialize builds and make `cargo clean` affect unrelated work.
- Use `sccache` or tool-native caches only when already configured, capped, and easy to validate. Do not silently add a global wrapper that changes every future build.

## Closeout

- Report what host was touched, what paths changed or were cleaned, what commands remain running, and the remaining disk/resource headroom.
- If you stopped another process or removed another session's artifact, name the evidence that made it safe.
