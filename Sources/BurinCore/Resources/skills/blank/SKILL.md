---
name: blank
description: Empty project directory with no pre-configured tooling. Start from scratch or ask the agent for help setting up.
when-to-use: User wants an empty project directory with no tooling so they can build from scratch or ask the agent for help.
user-invocable: true
disable-model-invocation: false
allowed-tools: [run, edit, look]
category: Blank
icon: folder.fill
estimated-minutes: 0
tags: [blank, empty]
---

# Blank project

Create an empty project directory. The user will set up the project manually or ask the agent for help.

No scaffolding runs for this skill — it exists as a clean slate. After the
directory is created, the agent should wait for the user to describe what they
want built. Then propose or run a follow-up skill, or a bespoke setup.
