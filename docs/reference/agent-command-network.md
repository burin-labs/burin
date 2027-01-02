# Agent command networking

Confined agent commands on macOS and Linux use Harn's HTTP/HTTPS
CONNECT and SOCKS proxy.
The OS sandbox permits their outbound connections only to that proxy. Commands
that ignore proxy settings cannot connect directly. This applies in Auto as well
as modes that ask for command approval; approval defaults are unchanged.

The default destinations are the HTTPS package indexes and download hosts for
npm, Yarn, PyPI, Go modules, crates.io and RubyGems, plus GitHub's API, source and
release download hosts. The exact list is `engine/src/child_network.rs` in the
Rust TUI workspace. Host permission covers requests and uploads to that host;
it does not inspect request bodies or distinguish tenants sharing a host.

Extra destinations use `process.network_allow` in your `~/.burin/sandbox.json`:

```json
{"process":{"network_allow":["packages.example.org", "localhost:3000"]}}
```

Each entry is an exact host with an optional port, defaulting to 443. URLs,
wildcards and comma-separated rules are rejected. A repository can request the
same field in `.burin/sandbox.json`; its requests grant nothing until you approve
the exact file through project permissions or `burin headless sandbox
approve-project`. Editing the file requires another approval. New sessions load
the resulting destinations.

An unlisted host is refused. Review and approve a project destination rather
than turning confinement off to make a package download work. An explicitly
unrestricted sandbox profile retains your own network authority.

Linux needs a private network namespace to reach the proxy. Set
`process.netns_launcher_path` to the absolute path of the Harn namespace
launcher in your user sandbox policy. If the launcher is missing or the host
refuses the namespace, confined commands run offline. This can affect
package downloads and tests that need a local server. The model connection
uses the separate inference policy.

Windows follows the mode's network policy. The proxy list covers command
destinations. DNS traffic and uploads to permitted hosts can still carry data.
