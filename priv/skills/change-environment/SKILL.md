---
name: change-environment
description: Change the environment a task's sandbox is built from (.bree/environments/), then build it and move into it. Use when the sandbox lacks a tool, package, language version, service or seed data, or when asked to change a repository's environment definition.
---

# Change an environment definition

Task agents only. A front agent starts a task in the repository with these steps as its instructions.

1. `environment_info`: which build you're in, and whether the task's branch defines something newer. If a newer ready build exists, skip to step 5.
2. Edit the definition in `.bree/environments/<name>.yml`: `base` (pinned by digest), `env`, `steps` (each with `run`, `needs`, `inputs`, `tool-cache`), `services` and `network`. Keep steps small, so a change reruns only what it touches. Never put secrets in `env`; a step reads a mounted secret from `/run/secrets/<name>` when an owner granted it.
3. `validate_environment` with the environment's name. Fix every problem it reports.
4. `build_environment`: it builds your workspace as it is, uncommitted changes included, and returns a build id. Keep working; the core messages you when the build is ready or failed. On failure, fix the step and build again (`rerun` names steps to run again, `no_cache` reruns everything).
5. `move_to_environment` with the build id. List untracked or ignored paths you need in `carry`. End your turn: the core messages you in the new sandbox, with your session, repository and tracked files.
6. Check the change there. If it's worse, move back to the build you came from.
7. Commit the definition and open a pull request with `open_pull_request`, so later tasks get the environment.

A network host the build or the workspace needs goes in the definition's `network` section, within the organization's ceiling (`bree network ceiling add`, an owner's command).
