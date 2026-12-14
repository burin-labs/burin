---
name: explore-only
description: Read-only repo exploration skill for investigation and planning turns.
when-to-use: The workflow is in a read-only stage and should inspect the codebase without editing or executing.
user-invocable: false
allowed-tools: ["namespace:read"]
---

# Explore-only

Stay in inspection mode.

- Read the code and summarize what you find.
- Use only read-scoped tools to inspect files, symbols, references, and search results.
- Do not edit files.
- Do not run commands.
- If the current context is already sufficient, answer directly without extra tool calls.
