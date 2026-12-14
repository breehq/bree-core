---
name: request-network-access
description: Find out why a host is unreachable from your sandbox and ask a person to open it. Use when a command fails with "could not resolve host", a download or API call is blocked, or the work needs a host that isn't open.
---

# Request network access

1. `network_policy`: the hosts your sandbox may reach, on which ports and how, and why each is open. A name that doesn't resolve is closed, not down.
2. If the host is listed and still fails, it's a different problem: check the port, the mode (`inspect`, `passthrough`, `http`) and the service itself.
3. If it's closed and `network_policy` says you may ask, call `request_network_access` with the exact hosts (a wildcard such as `*.example.com` only when you must), the ports if not 443, the mode if the client pins certificates (`passthrough`), and a reason that says what you're doing and why it needs them.
4. Wait for the decision: a message tells you. Nothing opens before then. Carry on with other work meanwhile, or end your turn and say what you're waiting for.
5. If you may not ask, tell the person what you need and how an owner can allow it:
   - for every agent of a kind: `bree network rules add`;
   - in a repository's environment: its definition's `network` section, within `bree network ceiling add`;
   - case by case: `bree network requests enable --kind <front|task|run>`, then agents ask with `request_network_access`.
6. If the host needs a credential (an API key or token), an owner stores it as a secret granted to agents at that host: `bree secrets set <name>` and `bree secrets grant <name> --egress-host <host> --for agents --header <header>`. Send that header with any value; Bree's egress gateway puts the credential in.
