# Writing a Bree extension

An extension is code your organization installs to program Bree: workflow on events (a pull request opened, CI finished, a Linear issue labeled), and tools for the agents it starts. It's TypeScript with `@breehq/extension`, in your organization's extensions repository. Read its docs in that repository: `node_modules/@breehq/extension/docs/` (start with `README.md`, then `api.md`, `cookbook.md`, `testing.md`, `permissions.md`, `events.md`). This guide is the short version, and what's specific to this Bree.

## The model
- **Events are raw.** A GitHub webhook's payload is what GitHub sent; `@breehq/github` gives it types. Bree adds an envelope: `source`, `type`, `action`, `resources` (the repository), `causation` (who caused it: a member, a non-member, Bree, or an extension; `$causation.extension` is how a workflow ignores its own effects).
- **Subscriptions are data.** `on.github("pull_request", { actions, where, key, start }, handler)`. Bree matches them itself; `where` takes equality, `in`, `prefix`, `exists`, `contains`, `not` over payload paths and `$envelope` paths. Anything finer goes in the handler.
- **Actors hold state per entity.** The `key` (`pr:{repository.id}#{pull_request.number}`) picks the actor; one delivery at a time, in order. A starter (`start: true`) creates the actor; other subscriptions reach only existing actors. Non-members' events don't start actors unless `non_members: true`.
- **Waiting is first class.** `ctx.wait({ name, source, type, match, after })` wakes the actor on a later event (or `on.waitExpired`); `ctx.timer(name, { after })` wakes it on time. Both survive deploys: nothing waits in memory.
- **Effects are journaled.** Call Bree with `ctx.tasks.start`, `ctx.agents.run`, `ctx.github.request`, `ctx.slack.post`, … During a retry, Bree answers from its journal instead of acting again, so a handler must make the same calls in the same order for the same event and state. Use `ctx.now()`, never the clock.
- **Agents for judgments.** `ctx.agents.run({ name, instructions, context, answer_schema })` runs a short-lived agent; its answer reaches `on.agentRun(name)`. `ctx.tasks.start` starts a task that changes code; its outcome reaches `on.task("ended")`. Give either your extension's `tools` to report back.
- **Permissions are declared.** Everything an extension may do is in `permissions`; anything else is refused. An owner approves exactly what's new in a version.

## Developing one
1. Look at what the organization receives: the `list_event_types` and `event_samples` tools show real event types, payload shapes and redacted samples.
2. Write the extension in `extensions/<name>` of the extensions repository (the directory is named after the extension), with tests: `@breehq/extension/testing` runs handlers against recorded events with every call scripted, no network. `t.assertDeterministic` checks retries are safe.
3. Run `npm test`, then open a pull request. A person merges it, and Bree builds the repository and runs each extension in a sandbox of its own. A new extension, or one asking for more, waits for an owner's approval; an upgrade asking for nothing new goes live when a member merges it. A merge by you or another agent never puts a version live by itself.
4. Once it runs, `list_extensions` shows each version, where it came from and whether its worker is up, and `extension_deliveries` shows what it did, and why anything failed. A delivery that fails repeatedly parks its actor until an owner retries or skips it.
