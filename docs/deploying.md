# Deploying the core

What whatever runs the core must give it, so that a deploy, a node drain or a
failure doesn't disturb agents at work
([ADR 0028](https://github.com/breehq/bree/blob/main/docs/decisions/0028-coordinator-ownership.md)).
The image is built from this repository's `Dockerfile` and published as
`ghcr.io/breehq/bree-core`; the install that runs it, with its manifests, is
[bree-infra](https://github.com/breehq/bree-infra)'s Helm chart
([ADR 0029](https://github.com/breehq/bree/blob/main/docs/decisions/0029-installs.md)).
These are the settings any install needs.

## What the core does by itself

- **Each node is an instance,** with a heartbeat in Postgres. Coordinators
  (an agent's, a Slack thread's, a build's) run on the node that holds their
  claim, and a claim is taken over once its node's heartbeat is 15 seconds old.
- **A node that can't reach Postgres keeps serving.** Its instance lapses,
  and what it owned stops and is taken by other nodes; its HTTP listeners
  stay up and answer 503 with `Retry-After` within about a second, and answer
  normally again once the database does. It claims again, as a new instance,
  without restarting. A node that starts before the database answers does
  the same: it listens, answers 503, and isn't ready until it has checked
  that Postgres enforces organization isolation.
- **On SIGTERM the node drains** (`Bree.Drain`), before anything else stops:
  1. it stops being ready (`/readyz` answers 503);
  2. it waits 10 seconds for traffic to stop reaching it (`endpoints_ms`);
  3. it starts no more jobs;
  4. it hands every agent's and thread's server to another ready node, and
     gives its builds up for another node to resume;
  5. it ends the requests it holds open to follow something, so their clients
     ask another node from where they were;
  6. the rest stops: requests in flight finish, running jobs get a minute,
     and what's left is released.
- **A handoff takes tens of milliseconds** per coordinator. With no other
  ready node there's nobody to hand to: coordinators stop with the node and
  start again, from the database, wherever the core next runs.

## What the pod needs

| Setting | Value | Why |
|---|---|---|
| Replicas | 2 or more, spread across nodes | A draining node needs somewhere to hand its work, and credentials, tools and git need a ready node at every moment |
| Update strategy | `RollingUpdate`, `maxUnavailable: 0`, `maxSurge: 1` | A new node is ready before an old one drains |
| PodDisruptionBudget | `maxUnavailable: 1` | Node maintenance drains one core node at a time |
| `readinessProbe` | `GET /readyz` on the API port, every few seconds | False until the node has checked the database once, and as soon as it drains. It stays true while the database is unreachable: every node would fail at once, and a 503 from the core is retried where a refused connection isn't |
| `livenessProbe` | `GET /livez` on the API port | Answers while the node serves HTTP |
| `terminationGracePeriodSeconds` | 1500 | Above the drain's own limit (`grace_ms`, 20 minutes), which covers handing off under load and the few things that must finish where they are |
| `preStop` | none needed | The drain waits for traffic to move itself. A hook only delays SIGTERM, and its time counts against the grace period |

## What it needs from the cluster

- **Substrate's API, router and identity server,** as the pod's own identity:
  - a projected service-account token for the audience `api.ate-system.svc`
    (`BREE_SUBSTRATE_TOKEN_FILE`), its service account among Substrate's
    bootstrap owners (`ateapi.authz.bootstrapOwners`), and its namespace
    labelled `ate.dev/api-access=true`, which Substrate's network policy
    requires;
  - the `servicedns.podcert.ate.dev` trust bundle, which Substrate's servers'
    certificates chain to (`BREE_SUBSTRATE_CA_FILE`, `BREE_ACTOR_JWT_CA_FILE`);
  - a `podidentity.podcert.ate.dev` pod certificate for the router, whose
    SPIFFE ID (`spiffe://cluster.local/ns/<namespace>/sa/<service account>`)
    is in the router's `ingressAllowedSPIFFEIDs`. Erlang/OTP won't present
    that Ed25519-signed certificate, so `bree-router-bridge` (from
    `bree-egress`'s image) runs beside the core in its pod and the core
    reaches runners through it on loopback (`BREE_ROUTER_URL`).
- **Its own keys,** from Secrets: the install key (`BREE_INSTALL_KEY_FILE`),
  the Ed25519 key that signs runner requests (`BREE_SIGNING_KEY_FILE`),
  `SECRET_KEY_BASE`, `RELEASE_COOKIE` (an image's own cookie is public), and
  the certificates for distribution over TLS.
- **TokenReviews,** to check the gateways' tokens: its service account bound
  to `system:auth-delegator`.
- **The gateways' and builder's addresses** (`BREE_TOOL_GATEWAY_URL`,
  `BREE_GIT_GATEWAY_URL`, `BREE_BUILDER_URL`) and the sandbox spec
  (`BREE_SANDBOX_SPEC_FILE`).
- **TLS at the ingress.** The core serves plain HTTP: gateways and sandboxes
  call it by its Service name inside the cluster. The ingress terminates TLS
  for people and providers, and keeps `/internal` inside.

Two commands run from the release, beside a live server: `bin/bree eval
Bree.Release.migrate` before each rollout, and `bin/bree eval
Bree.Release.setup_code` for a fresh install's first admin.

## Clustering

Nodes find each other and talk over Erlang distribution. It carries hints
and handoffs; ownership never depends on it. A node that can't reach the
others still works, and hands nothing over.

| Setting | Value |
|---|---|
| A headless Service over the core's pods | `clusterIP: None`, **`publishNotReadyAddresses: true`**: a draining node isn't ready, and must stay in the cluster to hand its work over |
| `BREE_CLUSTER_QUERY` | That Service's DNS name |
| `BREE_NODE_ADDRESS` | The pod's address (`status.podIP`) |
| `BREE_DIST_PORT` | The one port distribution uses (9100) |
| `BREE_DIST_CERT_FILE`, `BREE_DIST_KEY_FILE`, `BREE_DIST_CA_FILE` | This node's certificate and key, and a CA that signs core nodes only. Distribution is TLS with certificates both ways unless `BREE_DIST_TLS=off` |
| NetworkPolicy | Only core pods reach the distribution port, and the port mapper's (4369) |
| `RELEASE_TMP` | A writable directory, such as an `emptyDir`, if the root filesystem is read-only. The release writes its runtime configuration and distribution's TLS options there |

A node in the cluster can run code on the others, and the core holds every
credential: treat the CA's key and that port as you treat the database's
password.

Each node's certificate serves as both server and client: if it names an
extended key usage, it names both `serverAuth` and `clientAuth`. It must be
signed with SHA-256 or stronger, since TLS 1.3 refuses SHA-1. Peers are
checked against the CA, not by name, so the names in a certificate don't
matter. `bin/bree remote` and `rpc` connect over TLS with the pod's own
certificate. `bin/test-dist-tls` runs the cluster tests over TLS
distribution.

## Postgres

**In production, whatever Postgres fails over to must be a synchronous
replica**: a commit is acknowledged only once it's there. Most managed
high-availability offerings work this way already; a self-run cluster needs
`synchronous_standby_names` set, and `synchronous_commit` left at `on` or
stronger. Give it two standbys with a quorum of one, or a manager that
degrades to asynchronous and alerts: a single synchronous standby that's
down blocks every write. One Postgres with no standby has no failover to
lose anything in, and needs nothing.

Without it, a failover silently drops the last commits the old server
acknowledged, and the core can't get them back:

- a grant or a member removed, a secret rotated, a session ended: undone,
  after the person was told it was done;
- a message Slack, a git provider or the API's client was told was taken:
  never handled;
- a Slack reply recorded as posted: posted again;
- audit events for things that happened: missing.

The core protects its own machinery either way:

- **It notices a failover or a restart** (the server answering a heartbeat
  started at another time), ends the instance, and starts what it owned
  again from the database. Serving goes on.
- **Epochs never go backwards.** On a failover the sequence is moved a
  million ahead. A sandbox's runner that has seen an epoch the database
  doesn't have says so, and its owner moves the sequence past it and claims
  again. Both are logged as errors.
- **It says so at every start** when the server streams to replicas and none
  is synchronous, as an error in the log. It can't tell a read replica from a
  failover target: where the failover target is replicated some other way,
  such as on shared storage, the line is about the read replicas only.

After a failover that wasn't synchronous: the core's logs hold every
configuration change with its keys, and aren't in Postgres. Compare their
last minute before the failover with the database, and make again any
removal or rotation that's missing.

## Substrate's worker pools

Agents' sandboxes run on Substrate's workers, and a worker's node goes away
too: an upgrade, a scale-down, a reclaimed VM. Substrate then gives each
sandbox on it 30 minutes to be suspended with its snapshot stored. One that
isn't is killed, and everything in it since its last snapshot is lost.

What the core does when a sandbox's runner reports the signal:

- **An agent with nothing in flight** is suspended at once.
- **An agent at work** is given until its run ends, it starts a tool call, or
  90 seconds have passed (`BREE_EVICTION_WAIT_SECONDS`), whichever is first.
  Then it's suspended whatever it's doing, and woken at once, on a worker
  that isn't going away. People see a pause; at worst the agent's harness
  repeats the model request that was cut.
- **The wait belongs to the agent,** not to the core node that owns it: a
  node that takes the agent over goes on counting from when the signal came.
- **A sandbox that was lost all the same** is returned to its last snapshot.
  Its run fails, saying so, and the agent is told what it no longer has.

What that asks of whoever runs the pools:

| Do | Why |
|---|---|
| Don't put worker pools on Spot or preemptible nodes | They give 15 seconds, at most two minutes: not enough to notice, suspend and store a snapshot. The core can't tell from the signal how long it has. Use them only where losing a sandbox's unsaved work is acceptable |
| Roll a pool with spare capacity | Substrate replaces a tenth of a pool at a time, and the sandboxes it evicts need a worker with room to wake on. Without one they wait, for up to 30 minutes, before their next message fails |
| Let node upgrades and scale-downs wait for pods | Ones that wait an hour, as GKE's do, leave the full 30 minutes and need nothing else |

## Rollouts

- **Migrations run once, before the rollout,** as a Job or a release command.
  Two versions of the core share the database while it rolls, so a migration
  only adds; what an old version still reads is removed a release later.
- **Two versions share the cluster too.** What nodes say to each other is ids
  and versioned maps, and a node that's handed state it doesn't know starts
  that coordinator from the database.

## What still interrupts

- **A node that dies without draining** costs its coordinators up to 15
  seconds of inattention. Agents keep working in their sandboxes meanwhile.
- **A build's run isn't moved,** it's resumed: the builder goes on with the
  build, and a warm command goes on in its sandbox where the sandbox's runner
  keeps keyed execs.
- **Setting a sandbox up, or moving into another,** is started over by the
  node that takes the agent.
- **A sandbox's worker going away** pauses its agent for one suspend and one
  wake. See [Substrate's worker pools](#substrates-worker-pools).
