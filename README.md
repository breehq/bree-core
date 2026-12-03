# bree-core

Bree's control plane, in Elixir and Phoenix. It decides who is asking, what
they may do, where the work runs and who hears about it. It's deterministic:
there is no agent in it, and it never calls a model. It's also the only part
of Bree that holds credentials.

It's part of [Bree](https://github.com/breehq/bree). The vision, architecture
and decisions (ADRs) live in the home repo, and this repo is cloned into it as
`core/` by `bin/bootstrap`.

## The rules it enforces

These are Bree's architectural rules, and most of them are enforced here, in
code, never by a prompt.

- **No agent in the core** ([ADR 0001](https://github.com/breehq/bree/blob/main/docs/decisions/0001-no-agent-in-core.md)).
  Agents run in sandboxes on [Agent Substrate](https://github.com/agent-substrate/substrate),
  behind the Agent Client Protocol. The core coordinates them; it doesn't
  think for them.
- **Credentials never enter the sandbox** ([ADR 0003](https://github.com/breehq/bree/blob/main/docs/decisions/0003-credentials-never-in-sandbox.md)).
  The core holds every secret, sealed with a keyring. Agents reach the world
  through gateways that ask the core, per request, for the credential of the
  person the work is for: the egress gateway (through
  [`bree-egress`](https://github.com/breehq/bree-egress)), the git gateway, and
  the core's own MCP tool gateway.
- **Organizations are tenants** ([ADR 0009](https://github.com/breehq/bree/blob/main/docs/decisions/0009-organizations-are-tenants.md)).
  Every tenant table has `org_id`, with composite foreign keys, and Postgres
  enforces it with forced row-level security. Each `Bree.Repo` call declares
  the organization it works for, a call without one raises, and the core
  refuses to start as a database role that could bypass row-level security.
- **Fail closed, fail loudly.** An unknown principal, a missing policy or an
  unreachable dependency means deny, and the people involved are told. A
  Slack message the agent never received gets a reply saying why.
- **Audit everything that acts.** Every tool call, credential release,
  approval and configuration change is an audit event attributed to a
  principal.
- **Agent-first, CLI first** ([ADR 0010](https://github.com/breehq/bree/blob/main/docs/decisions/0010-cli-first.md)).
  Every capability is a domain function exposed through the HTTP API and the
  platform MCP, and usable from [`bree-cli`](https://github.com/breehq/bree-cli)
  before any web UI.

## What it does

**Identity.** People sign in with GitHub through a device flow the CLI starts,
and link their Slack and git provider accounts. A principal is a person or
Bree itself, acting autonomously, and every message carries the principal it
came from, so Bree acts as the person who asked
([ADR 0011](https://github.com/breehq/bree/blob/main/docs/decisions/0011-people-and-sign-in.md)).

**Conversations and tasks.** A conversation's front agent answers quickly and
hands real work to tasks. Each task has a task agent working in its own
workspace on one repository, starting from a branch or a pull request
([ADRs 0008](https://github.com/breehq/bree/blob/main/docs/decisions/0008-front-agents-and-task-agents.md),
[0019](https://github.com/breehq/bree/blob/main/docs/decisions/0019-tasks-repositories-environments.md)).
One coordinator process per agent sends each message as it arrives, so
anyone can steer work in progress, tracks the agent's runs, and tells everyone
waiting when one ends ([ADR 0020](https://github.com/breehq/bree/blob/main/docs/decisions/0020-acp-bridge-runs-direct-tasks.md)).
This is how Bree is multiplayer, and none of it is left to the model.

**Sessions on Agent Substrate.** The core is the only code that talks to
Substrate's API: it creates, suspends, resumes and deletes each agent's
sandbox, gives each organization its own atespace, and writes each sandbox's
egress policy. It reaches the [runner](https://github.com/breehq/bree-runner)
in each sandbox inbound, through Substrate's router, with short-lived tokens
it signs, and follows the runner's durable log.

**Environments.** For each task, the core asks
[`bree-builder`](https://github.com/breehq/bree-builder) for the build of the
commit's environment, boots the image on Substrate, runs the warm stage and
snapshots the result, so workspaces fork from a running copy of the app. A
push to the default branch keeps that snapshot current in the background
([ADRs 0016](https://github.com/breehq/bree/blob/main/docs/decisions/0016-environment-builds.md),
[0022](https://github.com/breehq/bree/blob/main/docs/decisions/0022-agents-change-their-environment.md),
[0026](https://github.com/breehq/bree/blob/main/docs/decisions/0026-current-snapshots.md)).
Agents can build a changed environment and move into it with their session
and uncommitted work.

**Git.** Providers sit behind one behaviour, GitHub first
([ADR 0017](https://github.com/breehq/bree/blob/main/docs/decisions/0017-git-providers.md)).
The git gateway asks the core to authorize each fetch and push, and the core
answers with a token for the person the agent acts for, limited to the
repository and the branches its rules allow.

**Tools (MCP).** The core serves Bree's tools at `/mcp`. Agents authenticate
with the actor token Substrate's egress gateway adds to their requests, so the
core knows which sandbox is calling, and every call is checked against policy
and audited ([ADR 0018](https://github.com/breehq/bree/blob/main/docs/decisions/0018-mcp.md)).

**Secrets.** Model keys and the organization's own secrets, each with a grant
saying what may use it: agents through the egress gateway, builds through the
builder's egress proxy or as a mounted file
([ADRs 0012](https://github.com/breehq/bree/blob/main/docs/decisions/0012-org-runtime-and-secrets.md),
[0025](https://github.com/breehq/bree/blob/main/docs/decisions/0025-build-secrets.md)).

**Slack.** One app per install, a workspace per organization, and a thread as
a conversation. Only a mention reaches Bree
([ADR 0024](https://github.com/breehq/bree/blob/main/docs/decisions/0024-slack.md)).

**Observability.** Logs are structured JSON with their correlation keys
(organization, agent, run, actor, build), never secrets, so people and agents
can debug Bree by querying them
([ADR 0015](https://github.com/breehq/bree/blob/main/docs/decisions/0015-observability.md)).

## Layout

| Path | What it is |
|---|---|
| `lib/bree/repo.ex` | Scoped database access: every call declares its organization |
| `lib/bree/accounts`, `people`, `auth`, `invitations` | Principals, people, sign-in and sessions |
| `lib/bree/conversations`, `agents`, `tasks` | Conversations, agents and their coordinators, tasks and runs |
| `lib/bree/substrate`, `runner`, `runtimes` | Substrate's API, the runner client, each organization's runtime |
| `lib/bree/builds`, `builder`, `workspaces.ex` | Builds, the builder client, warm stages, workspaces and moves |
| `lib/bree/git`, `git_providers` | Repositories, connections, the provider behaviour and GitHub |
| `lib/bree/tools`, `policy.ex` | MCP tools and policy |
| `lib/bree/secrets`, `instance_secrets`, `credentials.ex` | Secrets, grants, and credentials for the gateways |
| `lib/bree/slack` | The Slack surface |
| `lib/bree/audit` | The audit log |
| `lib/bree_web` | The HTTP API, MCP, webhooks, internal endpoints for the gateways, and sign-in pages |

## Development

The toolchain comes from `nix develop` (Elixir 1.19, OTP 28), or from
`.tool-versions` with asdf or mise.

```bash
docker compose up -d   # Postgres, with the `bree` role
mix setup
mix test
mix phx.server
```

A fresh database logs a one-time setup code; from there,
[`bree-cli`](https://github.com/breehq/bree-cli) does everything. To run the
core against the local cluster (Substrate, the builder and the gateways), use
the home repo's `bin/dev core`. Run `mix precommit` before committing: it
compiles with warnings as errors, formats and runs the tests.

What's built and what's open is in [docs/first-slice.md](docs/first-slice.md).
Read [AGENTS.md](AGENTS.md) before changing anything.

## License

[PolyForm Shield 1.0.0](LICENSE.md): you may use, change and run Bree for
any purpose except providing a product that competes with it.
