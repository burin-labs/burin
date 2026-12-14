---
name: internal-api-endpoints
description: For internal API endpoint work, call `repo-workflows__add_internal_api_endpoint` instead of editing handlers or the route registry by hand.
when-to-use: The task adds a service-only internal API endpoint, handler, or route.
allowed-tools:
  - repo-workflows__add_internal_api_endpoint
  - look
  - run
paths:
  - src/internal-api/**
requires-mcp:
  - repo-workflows
---

# Internal API endpoints

Use `repo-workflows__add_internal_api_endpoint` for every new internal API
endpoint. Supply the kebab-case route slug, camelCase export symbol, HTTP
method, and a short documentation sentence. The workflow owns handler creation,
route registration, and the repository's `InternalHealthResponse` convention;
do not reproduce those details manually.

After it succeeds, run `npm test` to verify the repository contract.
