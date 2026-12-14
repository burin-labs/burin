# Crystallized internal API dogfood fixture

This fixture isolates the read-time half of workflow crystallization. The seed
repository contains a non-obvious internal API convention and a reviewed Harn
tool that performs the recurring edit as one typed operation. A compact
`SKILL.md` card names the workflow and its trigger without eagerly loading the
full tool schema. Burin should
discover the tool lazily through project `.burin/mcp.json`, call
`repo-workflows__add_internal_api_endpoint`, and leave `npm test` green.

The intended task is: “Add a GET `/service-health` internal endpoint exported
as `getServiceHealth`, returning `InternalHealthResponse`. Verify it.”

Copy `project/` to a temporary directory before running either replay oracle;
the agent path intentionally writes repository files plus local `.burin`,
`.harn`, and `.harn-runs` state.
