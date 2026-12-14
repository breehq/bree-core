---
name: write-an-extension
description: Write, test and ship a Bree extension, or change one. Use when asked to automate a team workflow in Bree (react to GitHub, Slack or Linear events, run on a schedule, keep state per pull request or issue, start tasks or short-lived agents, give agents tools), or to debug an extension.
---

# Write an extension

1. Read `references/guide.md` (the `extension_guide` tool returns the same text). It covers the model: raw events, subscriptions as data, workflow instances, waits, journaled effects and permissions.
2. See what the organization receives: `list_event_types`, then `event_samples` for the types you'll subscribe to. Use the samples as test inputs. For Slack, `slack_channels` turns a channel name into its id.
3. See what's installed: `list_extensions` shows each extension, its versions and the extensions repository Bree deploys from. With no extensions repository, an owner runs `bree extensions hosting set <repository>` first.
4. Work in a task in the extensions repository, in `extensions/<name>`. The directory, the `package.json` name and `extension({ name })` match. Write tests with `@breehq/extension/testing` and check retries with `t.assertDeterministic`.
5. Run `npm test`, push a branch and open a pull request with `open_pull_request`. A person merges it. A new extension, or a version asking for more permissions, waits for an owner's approval (`bree extensions approve <version-id>`).
6. Once it runs, debug with `extension_deliveries`: what each delivery did, what failed, and why a workflow instance is parked.
