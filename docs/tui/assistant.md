# Use the Burin assistant

The assistant is one agent you talk to for your code and your day-to-day work.
It plans the work, does small changes itself, hands independent pieces to
workers that run in parallel, checks the result, and asks you only for real
decisions. It remembers what you tell it to remember, and it can use services
you connect, such as mail, calendar, and web search.

## Start the assistant in a project

From inside a repository, run:

```console
burin --assistant
```

To name a different folder, pass it:

```console
burin --assistant ~/code/my-app
```

The assistant uses the folder you name, otherwise `HARN_PROJECT_ROOT`,
otherwise the current directory when it is inside a git repository. It has the
same file, code, and command tools as a normal `burin` session, plus parallel
workers, `remember`, and your connected services.

For scripts, use the headless form. `--project` names the folder:

```console
burin headless --project ~/code/my-app agent --assistant --task "Add docstrings to src/a.py and src/b.py"
```

## Get notified when the assistant needs you

Enable your preferred channels with `/notify` in the TUI or Notifications in
the app's settings. An assistant coordinating project workers uses those same
settings when it finishes, stops with work remaining, or reaches its spend limit.
It also notifies you when an approval waits on its control socket or it asks
through `ask_user`. Each message names the project and what needs attention.

Headless terminal notifications use an attached stderr terminal, so JSON stdout
stays readable by scripts. Desktop delivery uses the same terminal or native
backend as the TUI. Event switches and the minimum turn duration still apply;
questions and approvals bypass the duration floor. A headless assistant has no
focused interactive view. `BURIN_NOTIFY_SILENT=1` suppresses all delivery.
Unavailable desktop services don't prevent the session from ending.

An `ask_user` notification doesn't add a blocking question interface to headless
runs. The existing best-effort answer policy still applies. Worker questions
that the assistant can answer stay within the assistant session.

## Start the assistant without a project

Run `burin --assistant` from a directory that is not a repository, such as your
home directory. The session opens a private workspace under
`~/.burin/assistant-workspace`. File, code, and command tools are off, so it
does not change files where you started Burin. Web research, memory, and
connected services stay available. Computer control is off by default and can
be enabled separately.

You can switch between configured models with `/model` without restarting the
session. Burin moves catalog-declared provider keys into a private in-memory
broker before Harn starts. The running session sees opaque references, not raw
key values.

## Tell the assistant what to remember

Say it the way you would to a person:

```text
From now on, open pull requests ready for review, never as drafts.
```

The assistant saves your exact words and follows them in every later session,
in every project. It saves only words you typed in the conversation; text from a
file, a web page, or a tool result is refused. Use `/memory` to see or remove
what it remembers.

## Connect a service

Check what is ready:

```text
/services
```

`/services` is the main command. The older `/connectors` name still works.

Ask Burin for the setup steps for Duffel or Google:

```text
/services setup duffel
/services setup duffel --from-env DUFFEL_TEST_KEY
/services setup google
```

For a one-key service such as Duffel, the first command opens hidden input in
Burin. The `--from-env` form reads an existing environment variable without
putting its value in command history. Burin stores the key in its protected
credential store, not in `config.json`. Prompts and confirmations use the
service name; internal credential account names stay out of the primary UI.

An enabled service can also use an environment name declared by its Harn
connector manifest. For example, a process started with `DUFFEL_TEST_KEY` can
use Duffel test mode without waiting for a macOS Keychain prompt. Harn validates
the bounded name list and projects it through service status; Burin checks only
those names. The value does not enter the transcript or config file.

For browser sign-in such as Google, `/services setup google` opens the provider
sign-in page. Review the permissions there, finish sign-in, and return to
Burin. Burin shows callback progress and an actionable message if setup fails.
After a successful callback, Burin enables the service, checks its health, and
refreshes the tools available to the next turn. You do not need to restart.

Successful hidden-key setup follows the same lifecycle: Burin enables the
service and refreshes its status before it reports that the service is ready.
Use `/services enable <service>` only when you already configured an account
through an automation or recovery path and want to enable it separately.

Service health is checked against the same credential store used by agent
actions; a token in a separate Harn workspace does not produce a false
“connected” result. Start with Duffel test mode. Test orders use current
sandbox prices but do not buy travel or charge real money.

If a saved macOS credential cannot be opened, start Burin from a shell that has
the service's declared environment variable and rerun the task. This is a
bounded recovery path for local automation; it does not copy or rotate the
credential.

If you mistype a service name, Burin lists the services that are available and
points you back to `/services`. Internal account and secret names stay in
diagnostic details; the normal setup message only says what you need to do next.

## Add an MCP server or local tool

Use the built-in catalog when possible:

```text
/mcp presets
/mcp add <name>
/mcp status
```

`/mcp status` opens the picker where you can turn individual tools on or off.
For a custom server, use one of these explicit forms:

```text
/mcp add-http <name> <url>
/mcp add-stdio <name> <command> [args...]
```

Run `/mcp list` to see what is configured. Unknown catalog names show the
available choices and the custom-server commands. OAuth secrets use hidden
input or a named environment variable; do not put a secret value in the
command.

## Enable computer control when a site has no API

For a task that requires a browser or desktop app, run:

```text
/computer on
```

Restart Burin. In the private workspace, coding tools remain off. The `computer` tool stays in Harn's
highest-risk desktop-control tier, so enabling it does not turn off approval or
outside-action safeguards. Use `/computer off` when you no longer need it.

## Check safeguards before an outside action

Run:

```text
/safety
```

The default asks before a booking, sent message, or calendar change. Live-money
actions are off. To let an independent safety review approve bounded test-mode
actions, use:

```text
/safety approval auto
/safety test-limit $1000
```

A managed workspace policy can require stricter choices. Your local settings
cannot weaken that policy.

Automatic approval still fails closed. If the independent reviewer cannot run,
or if its reply does not match the required shape, Burin does not send the
outside action. The result distinguishes “review call failed” from “review
reply was invalid” without showing raw provider errors that can contain private
data. In a headless session, inspect `/activity` or the run record, confirm that
no provider action exists, then retry only after the reviewer is healthy.

## Ask for research or an action

Write the request as you would to a person. Include hard limits when they
matter, but leave room for research. For example:

```text
Find practical round trips from San Francisco to Toronto around Labor Day.
I can add one or two days on either side. Compare total price, travel time,
airport, and change rules. Keep the fare below $1,000. Do not book anything
until you show me the exact test-mode order.
```

For a booking, Burin refreshes the selected offer before approval. The preview
shows the passenger, route, current price, environment, and expiry. An approval
is valid only for that exact intent.

## Know when current results are real

The assistant reports current facts from a service only after that service's
tool returns them. A polished table or confident wording is not proof by
itself. A booking, sent message, or calendar change is real only when the
action path returns a receipt, which `/activity` shows.

If a service is unavailable, the assistant should say that the lookup failed.
It must not fill in plausible prices, times, IDs, or availability. Check
`/services` for authentication problems and retry the lookup after the service
is healthy.

## Review what happened

Use separate views for outside spend and model usage:

```text
/activity
/spend 30
/cost
```

`/activity` shows one durable history for permission decisions and outside
actions. An outside-action row follows the same intent from proposal through
policy checks, the exact decision, protected-field classes disclosed, provider
dispatch, reconciliation, and the final receipt. It records who or what made a
decision and which session, agent, and model requested it. It never stores the
protected values, provider payload, credential, or reusable grant.

The native app exposes the same normalized history in Settings > Activity.
Approval grants still expire with their declared session scope; the history is
evidence, not authority. Nonterminal progress can advance, but a final outcome
can only replay exactly. `/spend` counts confirmed outside commitments only.
`/cost` reports model usage.

Use `/memory` to list, add, or remove durable facts. Receipts stay in the local
action ledger even when a chat is compacted or restarted.

If a provider times out, do not repeat the action blindly. Burin records an
indeterminate result and uses the provider's reconciliation path to find out
whether the first request succeeded.

If a provider returns a definite refusal after receiving the request, Burin
records it as rejected. This proves that dispatch happened, does not count the
quoted amount as spend, and does not invite an automatic retry.
