---
name: docker-workflows
short: Treat images, containers, compose projects, and dev containers as separate layers; verify config before rebuilding blindly.
description: Use this skill when a repo has Dockerfile, compose.yaml/docker-compose.yml, .devcontainer, containerized tests, local services, or deployment images. Use it for build cache issues, port collisions, bind mounts, service health, image secrets, and worktree-safe compose workflows.
when-to-use: The project contains Docker or dev-container files, or the task mentions containers, compose, image builds, service logs, local databases, ports, or containerized CI.
user-invocable: false
disable-model-invocation: false
allowed-tools: ["*"]
paths: ["Dockerfile", "**/Dockerfile", "compose.yaml", "compose.yml", "docker-compose.yml", ".devcontainer/**", ".dockerignore"]
---

# docker workflows

Docker failures usually come from mixing up image build state, container runtime
state, compose wiring, and host filesystem state. Debug those layers separately.

## Rules

- Inspect `Dockerfile`, compose config, `.dockerignore`, and dev-container config
  before changing commands.
- Use `docker compose config` to catch YAML/interpolation mistakes before
  starting services.
- Use a unique compose project name for parallel worktrees or agents:
  `docker compose -p <repo-topic> up`.
- Do not bake secrets into images. Pass runtime secrets through environment,
  secret mounts, or the platform's secret manager.
- Add `.dockerignore` entries for heavy/generated folders that should not enter
  the build context.
- Prefer health checks and explicit waits over arbitrary sleeps.
- When debugging a service, check logs, container status, exposed ports, and
  mounted paths before rebuilding.

## Verification

- For config-only changes: run `docker compose config`.
- For image changes: build the touched target and note whether cache was used.
- For service changes: start the smallest service set, check health/logs, then
  stop it or leave a clear background command handle.
