# AGENTS.md: bree-core

Bree's control plane: deterministic, contains no agent, and the only component that holds credentials.

## Read first

This repo is one project of Bree. The rules that apply to every Bree repo are in the home repo:

- `../AGENTS.md` when this repo is checked out inside the home repo, or [benjaminwood/bree/AGENTS.md](https://github.com/benjaminwood/bree/blob/main/AGENTS.md)
- [docs/architecture.md](https://github.com/benjaminwood/bree/blob/main/docs/architecture.md) and [docs/decisions/](https://github.com/benjaminwood/bree/tree/main/docs/decisions)

## Scope

Ingress (Slack, GitHub, Linear), identity and principals, intent, conversation routing, turn coordination, session orchestration, policy and approvals, audit, the MCP tool gateway, and the platform API, MCP and web UI. Elixir/Phoenix.

Hard rules here: no LLM calls or agent loops; everything is organization-scoped; every capability is exposed through the API and MCP before the web UI.

## Status

No code yet.
