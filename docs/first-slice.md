# First slice: the plumbing, without a surface

Goal: a person talks to a **front agent** through the core's API. The front agent starts a **task**, the **task agent** works in its **workspace**, progress flows back, and the person can open the task and steer it ([ADR 0008](https://github.com/breehq/bree/blob/main/docs/decisions/0008-front-agents-and-task-agents.md)). No Slack, no web UI: a CLI on the API is the test harness.

## Pieces

1. **App.** Phoenix, API only (`Bree` / `BreeWeb`). Postgres. UUIDv7 keys, `org_id` on every tenant table, enforced by Postgres ([ADR 0009](https://github.com/breehq/bree/blob/main/docs/decisions/0009-organizations-are-tenants.md)): composite foreign keys, and forced row-level security keyed to the scope each `Bree.Repo` call declares.
2. **Domain.** Organizations, principals, conversations, messages, agents (`front` or `task`, one sandbox each), tasks, runs, agent events, audit events.
3. **Substrate client.** `ateapi` over gRPC, stubs generated from the pinned proto. Creates, suspends and deletes sandboxes (Substrate's actors), and writes each sandbox's egress policy.
4. **Runner client.** HTTP to each runner through Substrate's router, with mTLS and the `ate-target-actor` header. Mints the short-lived EdDSA tokens the runner checks. A follower per agent long-polls the runner's log (`/v1/log`), stores each entry and broadcasts it.
5. **Agent coordinator.** One process per agent: sends each message as it arrives, steering work in progress (ACP v2), tracks runs from the agent's state, stops work on request, suspends the sandbox after a grace period. Every message carries its principal (ADR 0020).
6. **Tool gateway (MCP).** Served by the core at `/mcp`. Callers authenticate with the actor JWT that Substrate's egress gateway injects; the core verifies it against Substrate's key set and maps the sandbox to its agent. Front-agent tools: `list_repositories`, `list_tasks`, `start_task`, `message_task`, `task_status`, `task_events`, `stop_task`, `cancel_task`; task agents get `open_pull_request`. Each call is checked and audited.
7. **Relay.** When a task's run ends, the core tells each conversation with a message in it, or the task's origin conversation, attributed to who sent it.
8. **API and CLI.** Conversations, messages, tasks and their event streams under `/api/v0`, used by the `bree` CLI (`bree-cli`) with a signed-in user's token.

## Dev topology

The core runs on the dev machine (`mix phx.server`); Substrate runs in kind.

- **Core → `ateapi`:** a port-forward to `svc/api`, with a service-account token (`kubectl create token`). In production, a projected token.
- **Core → runners:** plain HTTP to `dev/router-bridge` on loopback, which holds a client certificate from a PodCertificateRequest and speaks mTLS to the router through a port-forward. OTP can't present Substrate's Ed25519-signed client certificate to the router itself (see the home repo's `docs/reference/substrate.md`). In production: the core's own pod certificate and its SPIFFE ID on the router's allowlist, through a sidecar until Substrate fixes the gap.
- **Sandboxes → core:** a Service without a selector (`core.bree-dev.svc`) whose endpoint is the VM's address. Egress policies allow it, with an actor JWT injected.
- **Core → actor JWT keys:** a port-forward to `svc/idp`.
- **Core → bree-builder:** a port-forward to `svc/bree-builder` on `127.0.0.1:18447`, with the core's service-account token, which the builder checks by TokenReview.
- **bree-egress → core:** the same `core.bree-dev.svc` Service, to `/internal/v0/credentials`, with bree-egress's projected service-account token. The core checks it with a TokenReview as `bree-system/bree-core`.

`bin/dev core` in the home repo sets these up. Its `ateapi` and TokenReview tokens last 24 hours: run it again when provisioning fails with `invalid bearer token`, or model requests are denied.

Postgres runs in Docker (`docker compose up -d`). The core connects as `bree`, a role without superuser or `BYPASSRLS`, created by `dev/postgres-init.sql` on a fresh volume. The core refuses to start as any other kind of role. Then, from the home repo: `bin/dev core-node 1` and `bin/dev core-node 2`, two clustered nodes. A fresh database logs a setup code; from there the `bree` CLI does everything (see bree-cli's README).

The sandbox spec comes from `bin/dev-deploy` in the substrate repo (`substrate/.dev-sandbox.json`). Each organization gets its own atespace and a runtime for its front agents and generic workspaces, named after the spec's digest. Each build of a repository's environment gets a template and a warm tag, named after its image and runtime, so identical builds share them. bree-egress (`bin/dev egress` in the home repo) resolves model credentials from the core.

## Not in this slice

Surfaces (Slack, GitHub, Linear), the web UI, approvals beyond allow and deny, workspace storage beyond the sandbox's own disk, Codex.

## Status (2026-11-27)

Working end to end with real Claude Code agents on gVisor: a conversation's front agent answers through the API, delegates with `start_task` over MCP (authenticated by Substrate's actor JWT), the task agent works in its own sandbox, its result is relayed back and reported, a second person can open the task and steer it directly, and the front agent follows a task's live events when asked. Idle sandboxes suspend. Every action is audited with its principal.

**Onboarding (ADR 0011)** works through the CLI: a fresh install logs a setup code; `bree auth signup --setup-code` makes the first person its admin; `bree orgs create` and `bree invites create` follow, and invitees sign up and `bree invites accept`. Sign-in is the device flow, approved in the browser. In dev, "Dev sign-in" accepts any email; "Continue with GitHub" appears once the install has its GitHub App, which a fresh install's first sign-up creates. `BREE_DB` picks another dev database, for trying a fresh install beside the main one. `mix bree.setup_code` issues a new code.

**Tasks work in repositories (ADRs 0016, 0017, 0019).** Every task names one of the organization's repositories and starts from its default branch, a branch, or a pull request's branch. At start the core resolves the branch to a commit, and bree-builder fetches it. When the commit's `.bree/` defines environments, the task's workspace forks from a build of that environment's digest. That build is reused when one exists; otherwise it's built, then turned into a template, warmed and tagged. A repository with no `.bree/` gets the generic environment. Workspaces start about 2 s after the task, seeded database included. The front agent continues existing tasks on a branch instead of starting over.

**The runner bridges ACP v2; tasks start directly (ADR 0020).** Messages reach agents as they arrive and steer work in progress. People and their own agents start, list, steer and stop tasks from the CLI (`bree tasks start|list|say|stop`), without a conversation. `bin/dev smoke` in the home repo runs it all against a connected repository.

**Agents change their environment (ADR 0022).** Builds are keyed by digest, and a push builds what changed. Task agents validate and build definitions from their workspace, try commands in a throwaway sandbox of a build, and move into a new sandbox of a build with their session, repository and chosen files. `bree tasks environment` shows a task's build and whether its branch defines a newer one.

What's deferred, and when to pick it up, is in the home repo's [docs/deferred.md](https://github.com/breehq/bree/blob/main/docs/deferred.md).

Open:

- **Harness permissions never reach the core.** Claude Code starts in its `auto` mode and approves its own tool use, so `Bree.Policy.permission/2` isn't consulted. Front agents run without built-in tools (`builtin_tools: false`), which is enforced. For task agents, decide whether the core should see these requests (a fixed permission mode) or the sandbox and gateways are enough.
- **Codex** can't run without built-in tools yet, so it can't be a front agent.
- **The router's Ed25519 gap** (see Dev topology) needs an upstream fix or a sidecar before production.
- **No lifecycle for old conversations and tasks:** their sandboxes are never deleted.
- **No retention** for the runner's event log or the core's copy of it.
