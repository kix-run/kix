# 197: Loki deployment modes

**Status:** Built, phases 1 to 4 (section 9). Open: Loki 4.0 (section 10)
and open questions 1, 2, 3, 5, and 6 (section 11).
**Related:** `148_clickhouse_packages_plan.md` (two implementations behind one alias, the precedent this follows), `149_clickhouse_logging.md` (the shared Vector agent), `110_alerts_as_graph_resources.md` (alerts), `ROADMAP.md` (the `experimental/loki` multi-replica item and its memberlist finding)

## 1. Problem

The `experimental/loki` package runs Loki as one process in one pod. Its
in-memory ring, `replication_factor = 1`, `common.instance_addr =
127.0.0.1`, and one ReadWriteOnce claim are locked, so
`meta.availability.max = "none"`. It runs a single tenant (`auth_enabled` is
locked to `false`) and configures no ruler rules. Since 0.13 it can keep
chunks and index in an `s3Bucket`.

Upstream documents three deployment models
(`docs/sources/get-started/deployment-modes.md` in grafana/loki), and the
monolithic one runs with one replica or several:

| Mode | What runs | Storage | Survives losing a pod | Upstream guidance |
|---|---|---|---|---|
| Monolithic, one replica | One `-target=all` process | Volume or bucket | No | "small read/write volumes of up to approximately 20GB per day" |
| Monolithic, several replicas | Several `-target=all` pods on a memberlist ring, replication factor 3 | Bucket, plus a volume per pod | Yes | "you must configure object storage" (`setup/install/helm/install-monolithic`) |
| Simple Scalable | `write`, `read`, and `backend` tiers | Bucket | Yes | "being deprecated and will be removed with the Loki 4.0 release" |
| Microservices | Each component as its own workload | Bucket | Yes | "for production at scale" (`setup/install/helm/concepts.md`); "only recommended for very large Loki clusters" (`deployment-modes.md`) |

The package covers the first row only. Upstream publishes migration guides
from Simple Scalable to the second and fourth rows
(`docs/sources/setup/migrate/ssd-to-ha-monolithic/`,
`ssd-to-distributed/`).

**Requirements this design answers:**

- Several replicas, so a restart or a drained node does not stop intake,
  queries, and rules.
- Query load kept apart from ingestion, for installs whose queries need far
  more memory than their writes.
- Several tenants.
- Alert rules and recording rules in Loki's ruler.
- Taking over a bucket that another Loki wrote, with its history, so a move
  to Kix does not start an empty store and wait out a long retention period.

## 2. Decision: two packages, one alias, one contract

- `loki`: monolithic. One replica on a volume or a bucket, or several
  replicas on a bucket. This is the current package, extended.
- `loki-microservices`: each Loki component as its own workload, on a
  bucket.

Both answer the `loki` alias and pass `kix.contracts.loki`. A consumer
written against one works against the other, and the cluster definition
chooses. This is the arrangement of `clickhouse` and `clickhouse-cluster`
(doc 148): the bare name stays with the simpler package, and both declare
`defaultAliases = [ "clickhouse" ]`. When both `loki` packages are in a
cluster's `availablePackages`, a consumer that demands `loki` without wiring
is refused with both claimants named (`kix/lib/eval/auto.nix`), and the
cluster wires `deps.loki` explicitly.

Both modes can read the same bucket layout when their schema periods,
tenant setting, and bucket match. Swapping one package for the other on the
same bucket then keeps every log. The contract cannot express this, so the
swap check proves it (section 9).

### Options considered

| | One package with a `mode` option | Two packages, shared code | One package per component |
|---|---|---|---|
| Option surface | Per-component replicas, resources, and volumes that mean nothing in monolithic mode, each with a refusal | Each package has only options it honours | Wiring between packages nobody uses apart |
| Kix rules | Representable but invalid combinations (P5) | Matches doc 148 | Against "a multi-component application stays one package" (package-authoring §1) |
| Moving between modes | Change an option | Swap the package on the same bucket | Not applicable |

### Shared code

The shared code is build-time functions with nothing to deploy, so it is no
package of its own. It lives in `loki/` and `loki-microservices` imports it,
as `clickhouse-cluster` imports `../clickhouse/alerts.nix` and `loki-logs`
imports `../clickhouse-logs/vector-agent.nix`:

- `config.nix`: the built-in `config.yaml`, the locked paths and flags, the
  schema, bucket, and retention checks, and the merge of `settings`. Each
  package passes what is its own: the ring, the replication factor, the
  instance address, and the addresses its components dial.
- `tenants.nix` (tenants and per-tenant overrides), `rules.nix`.
- `alerts.nix`, `health-check.py`, `bucket-guard.py`.

## 3. The contract

`kix/contracts/stable/loki.nix`. The `grafana` package is stable and reads
only stable contracts (`levels-stable-packages-read-stable-contracts`), and
an experimental package may publish a stable contract.

| Field | Value | Notes |
|---|---|---|
| `serviceUrl` | base URL of Loki's whole HTTP API | Required. Unchanged meaning, so Grafana and a `kix.mkImport` that answers `loki` keep working. Push, query, rules, delete, and tail all answer here. |
| `pushUrl` | base URL of the push API | `required = false`. A writer uses it when present, and `serviceUrl` otherwise. `loki-microservices` points it at the gateway too (section 8). |
| `version` | the Loki version `image.tag` names | `required = false` |
| `tenants.enabled` | bool | `required = false`. `auth_enabled`. |

Both packages always publish every field. Only a `kix.mkImport` stand-in
may leave the optional ones out, so an import that sets only `serviceUrl`
keeps working with Grafana. A writer whose provider leaves `tenants` out
cannot know whether Loki wants a tenant, so it sends its own tenant when the
cluster sets one and otherwise sends none.

`serviceUrl` is the client Service of `loki`. In `loki-microservices` it is
a gateway, because the query frontend serves neither the ruler API, the
delete API (compactor), nor tail without `frontend.tail_proxy_url`
(`production/helm/loki/templates/_helpers.tpl`, the gateway's routes).
Grafana's datasource needs all of them through one URL.

A writer holds the dependency to the contract and refuses a provider with
`tenants.enabled` and no tenant of its own (`loki-logs`:
`sinks.loki.tenant_id`). Grafana's datasource sends the tenant, or `a|b` for
a query across tenants (which needs `querier.multi_tenant_queries_enabled`),
as `X-Scope-OrgID`. The header selects a tenant. It does not authenticate
anyone: anything that reaches Loki can name any tenant, so network policy
stays the access control.

The change to existing manifests in phase 1 is none for `loki`. `loki-logs`
and `grafana` read the contract through `assertions` and render what they
render today.

## 4. Tenants

`tenants.enabled` (default `false`) sets `auth_enabled`. Loki then rejects a
request without `X-Scope-OrgID`. With it off, Loki uses the tenant `fake`
for everything (`-auth.enabled` help: "If false, the OrgID will always be
set to 'fake'"). A bucket must be read with the setting it was written with,
or its logs are invisible.

`tenants.overrides.<tenant>` holds per-tenant limits, retention included.
The package renders them into Loki's runtime config file
(`runtime_config.file`), which Loki reloads without a restart, so the pod
template carries no checksum of that ConfigMap. The whole-day retention
checks that cover `retention` cover the overrides too. A bucket written
with per-tenant retention can only be taken over with it, so this is in
phase 1.

The health check sends `X-Scope-OrgID` when tenants are on. The labels query
answers for any tenant, so the probe needs no real tenant name.

## 5. Rules

`rules.<tenant>.<file>` holds rule groups (`groups`, each with `name` and
`rules`). The package renders one ConfigMap per tenant, mounts each under
the ruler's local rule directory, and sets the ruler's storage to local
files. Today, with a bucket, the ruler reads its rules from the bucket
because `common.storage` applies to it, and nothing puts them there.

- Without tenants, the only tenant key is `fake`. The build refuses others.
- Alerts: an optional `alertmanager` dependency sets
  `ruler.alertmanager_url`. The `alertmanager` package's Service is
  headless, so the package turns on `ruler.enable_alertmanager_discovery`
  and writes the URL in the SRV form Loki requires with discovery on
  (`http://_<portName>._tcp.<service fqdn>/`, `pkg/ruler/base/notifier.go`),
  built from the dependency's `out.portName` and the Service's `out.fqdn` so
  the address still carries the dependency. Every replica then gets the
  alerts. `enable_alertmanager_v2` already defaults to true.
- Recording rules: `ruler.remote_write.clients` is a map from name to client.
  An optional `prometheusServer` dependency adds an entry from
  `out.remoteWriteUrl`. Only `victoria-metrics-cluster` publishes it today,
  so the build refuses a recording rule when the bound provider has none,
  and does not refuse the dependency alone.
- The ruler writes its rule copies (`ruler.rule_path`) and its own
  write-ahead log. Both go on the pod's volume.
- The build checks the YAML shape. Whether the Kix runtime can also run
  `lokitool rules check` is open question 3.

Loki 4.0 replaces `ruler.storage` with `ruler_storage` (section 10).

## 6. Taking over an existing bucket

This is the path off Simple Scalable, and off any Loki that Kix did not
deploy. It follows upstream's two migration guides, which run the new
deployment beside the old one on the same bucket.

**What must match.** The bucket, the schema periods (store, object store,
schema version, index prefix, and period), `auth_enabled`, and retention,
both the global period and every per-tenant and per-stream rule. The
package's defaults (`retention.period = "168h"`, retention always on) would
delete everything older than a week at the first compactor run after
`compactor.retention-delete-delay` (2h). So the procedure starts with
`retention.period = "0s"` (keep everything) and no stream or tenant rules,
and sets the real rules after a comparison. Retention stays enabled,
because compactor workers do not start without it.

**Schema periods.** Today every period before `bucketFrom` must be
`filesystem`, and every period must use prefix `index_` and period `24h`,
because `bucket-guard.py` finds filesystem index tables by that name. A
bucket with one TSDB period starting on or before 2024-04-01 fits:
`bucketFrom` set to that period's start drops the filesystem period and
renders the same `schema_config`. Proposal: allow TSDB object-store periods
before `bucketFrom` when the instance has no filesystem period, and apply
the prefix and period checks to filesystem periods only. BoltDB shipper
periods stay refused, because Loki 4.0 removes BoltDB.

**The move**, after upstream's guides:

1. On the old install: set `ingester.wal.flush_on_shutdown: true`, keep
   `ingester.lifecycler.unregister_on_shutdown` true, and give it a
   memberlist `cluster_label` (in three rolling steps, as the guide says).
2. Deploy the new instance on the same bucket with its own `cluster_label`
   (the package sets one per instance), the matching schema and tenants, and
   `retention.period = "0s"`. Two compactors now run on one bucket, so keep
   this stage short.
3. Point the shippers and the datasource at the new instance, then stop the
   old write path at once. With `flush_on_shutdown` the old ingesters flush
   their chunks and upload their index as they stop. Until they do, queries
   miss the newest lines, and after they do the new instance picks the index
   up at its next sync (`storage_config.tsdb_shipper.resync_interval`,
   default 5m).
4. Stop the rest of the old install. Compare line counts for a range before
   the switch, then set the real retention rules.

Versions: the new instance may run a much newer Loki than the old one.
Upstream asks for one release at a time where possible, and the 4.0 guides
say a new deployment on 4.0 can run beside old ones on the latest 3.x. The
package header states which pair was tested on kind.

## 7. `loki` with several replicas

| Setting | One replica | Several replicas |
|---|---|---|
| Bucket | Optional | Required |
| Filesystem schema period | Allowed | Refused: only one pod's claim holds those chunks |
| Ring | `inmemory` | `memberlist`, joined through a headless Service with `publishNotReadyAddresses` |
| `replication_factor` | 1 | 3 |
| `common.instance_addr` | `127.0.0.1` | The pod IP, from the downward API |
| Replicas | 1 | `kix.availability.pick availability { none = 1; pod = 3; node = 3; zone = 3; }` |
| Volume | The `storage` dependency, unchanged | `storage.size`, `storage.storageClassName`, and an optional `storageClasses` dependency, as in `nats` (`volumeClaimTemplates`) |
| PodDisruptionBudget | None | From the availability plugin |

**Storage.** One replica keeps today's shape. With several replicas the
build refuses a `storage` dependency and names the options that replace it,
so a stale claim instance cannot linger unbound. Kix decides whether a
dependency is optional from the argument's default
(`kix/lib/eval/resolve.nix`), so `storage` becomes `storage ? null` and the
package refuses a missing one at one replica itself. Three consequences:

- A required dependency places a demand that switches on an optional
  instance (`kix/lib/eval/auto.nix`). An optional one does not, so a
  `storage` instance declared `optional = true` is no longer switched on by
  Loki. The `monitoring` module wires `deps.storage` explicitly and is not
  affected.
- A bucket-backed instance on a cluster at `pod` or above is capped to one
  replica today. After phase 2 it runs three, and the build refuses its
  `storage` dependency. That is an `error` change record with an id. Existing
  instances render the same manifests only at `none` or without a bucket.
- Moving from one replica to several adds `volumeClaimTemplates`, an
  immutable field. On an immutable-field error Kix stops and does not
  recreate the object (`cli/kix/src/cluster/apply/ssa.rs`). Phase 2 tests
  whether the `kix.run/fixed-fields` record covers `volumeClaimTemplates`,
  so that Kix replaces the StatefulSet itself, and the header and change
  record state the step either way.

  Result (phase 2, on kind): the record covers it, and Kix replaces the
  StatefulSet with no flag. The replace is not enough on its own: the new
  StatefulSet adopts the old pod and tries to add the new claim to it,
  which Kubernetes refuses for a running pod, so the controller never
  rolls the pod and the deploy fails after 180 seconds. The step in the
  header and in `[K9368]` is to delete the StatefulSet first, then deploy.

With a bucket the old claim holds only the write-ahead log, which
`flush_on_shutdown` empties as the pod stops. The `monitoring` module
creates the claim (`loki-storage`) and gets the same choice.

Phase 2 gave the module `monitoring.loki.s3Bucket`, the name of the bucket
instance. The module cannot tell from `deps.s3Bucket` on `loki` whether
Loki has a bucket: reading a `ref` in the condition that decides which
instances exist recurses. With the option set, above `none`, the module
adds no claim.

**Ring and network.**

- `memberlist.rejoin_interval` set (the ROADMAP item records a split that
  left each pod alone in its ring and pushes refused for 70 minutes). The
  `-help` text calls it unnecessary with a headless Service, and
  `configuration.md` recommends it for partitions. The ROADMAP incident
  decides.
- `memberlist.cluster_label` set to the namespace and instance name, so two
  Loki instances that can reach each other never join one ring.
- Pod-to-pod policy for gossip (7946) and gRPC (9095), over the package's own
  pod labels, as `clickhouse-keeper` does for raft.

  Result (phase 2): not needed. Kix derives ingress and egress between the
  pods of each StatefulSet on every port
  (`kix/lib/plugins/netpol/derive.nix`), and gossip passed under default
  deny on kind with no policy of the package's own.

**Compactor.** On 3.7.11 every pod runs the compactor module and the
compactor ring picks one owner among them (`pkg/compactor/compactor.go`),
which needs each pod's own `instance_addr`. The package uses that. Upstream's
HA monolithic guide instead runs one main compactor and workers
(`compactor.horizontal_scaling_mode`), but `-help` marks the mode
experimental on 3.7.11 and the guide's configuration "is for Loki 4.0". The
package adopts it with 4.0 (section 10). Phase 2 checks that delete
filtering works on pods that do not own the compactor.

Result (phase 2): it does not, so `loki` turns the delete API off with
several replicas (`limits_config.deletion_mode = "disabled"`). On 3.7.11
every pod's compactor module opens its own delete-request store, reads the
bucket's copy only when its claim has none, and uploads its own copy every
five minutes (`pkg/compactor/deletion/delete_requests_db_boltdb.go`). A
request reaches only the pod that took it, the owner never applies one
sent to another pod, and each querier filters with its own pod's store
(`compactorAddress()` in `pkg/loki/modules.go` is local for target `all`).
On kind, a request sent to a pod that did not own the compactor stayed
`received`, listed on that pod only, and the same query returned 3 lines
or 0 by turns. The main compactor of Loki 4.0 brings the API back.

**Zones.** Kix spreads three replicas one per zone at `zone`, and refuses
three replicas on two zones (`[K1040]`). Zone-aware replication adds nothing
with one replica per zone, so `loki` leaves it off. A two-zone cluster runs
`loki` at `node` (open question 2).

**Scaling down** removes pods whose write-ahead log is not replayed
(`operations/storage/wal.md`). With a bucket, `flush_on_shutdown` flushes
it as each pod stops. The header says so.

**Start order.** Phase 2 added `podManagementPolicy = "Parallel"` with
several replicas. Started one at a time, each pod took about 70 seconds on
kind, close to the 180 seconds a deploy waits. Updates still replace one
pod at a time.

**Alerts.** A new alert for ring members below the expected replica count.
`LokiDown` and the disk alerts become per pod.

## 8. `loki-microservices`

Workloads, each running the shared `config.yaml` with its own `-target`.
Every count comes from `pick`. At `none` each component runs one replica,
which suits a test cluster only.

| Component | Kind | At `pod` and above | Volume |
|---|---|---|---|
| distributor | Deployment | 2 | None |
| ingester | StatefulSet | 3 | Write-ahead log; `flush_on_shutdown` on |
| querier | Deployment | 2, option for more | None |
| query-frontend | Deployment | 2 | None |
| query-scheduler | Deployment | 2 | None |
| index-gateway | StatefulSet, simple mode | 2 | Index cache |
| compactor | StatefulSet | 1 (`none` ceiling, with the reason) | Working directory and the delete-request store |
| ruler | StatefulSet, when `rules` is set | 2 | Rule copies and the ruler's write-ahead log |
| pattern-ingester | StatefulSet, when enabled | 2 | None |
| gateway | Deployment | 2 | None |

- Each component gets its own `resources` and replica option, so queriers
  are sized for query memory without touching ingesters.
- `common.compactor_grpc_address` names the compactor's Service. Without it
  queriers fail with "query filtering for deletes requires
  'compactor_grpc_address'" (`pkg/loki/modules.go`).
- `pattern_ingester.enabled` follows whether the pattern ingester runs. The
  shared config turns it on today for the monolithic package.
- Flows the policy allows: gossip between every component; distributors to
  ingesters; queriers to ingesters, index gateways, the query scheduler, and
  the compactor; query frontends to the scheduler; rulers to ingesters, index
  gateways, the compactor, Alertmanager, and remote write; the gateway to
  distributors, query frontends, rulers, and the compactor. Kix derives the
  flows that go through a Service. Gossip and ring-addressed gRPC go through
  a policy over the package's pod labels.
- The gateway routes as upstream's guides do: tail with the WebSocket
  upgrade, delete to the compactor, rules to the rulers, and the rest to
  query frontends and distributors. Which proxy it runs is open question 4.
- Bucket required. No filesystem period.

### As built (phase 3)

Where the package differs from the plan above, and why:

- **`pushUrl` is the gateway**, like `serviceUrl`. A shipper then has one
  address and one derived policy, the OTLP route comes with it, and the
  gateway passes pushes on unbuffered (`proxy_request_buffering off`). The
  cost is one hop, and the gateway's two pods sit in front of every push.
- **Index gateways in simple mode**, as upstream's chart runs them:
  queriers and rulers dial `dns+<name>-index-gateway-headless.<ns>.svc:9095`, the
  headless Service of the pods, and each pod serves the whole index. Ring
  mode shards tenants over the pods, which a cluster's own logs do not
  need, and adds a ring.
- **No compactor workers.** Loki 3.7.11 has them only as an experiment
  (`compactor.horizontal_scaling_mode`, `disabled` by default), and the
  package leaves it off.
- **The query schedulers have no Service.** With no scheduler address set,
  Loki finds them through the scheduler ring (`use_scheduler_ring`,
  `pkg/loki/config_wrapper.go`), so frontends and queriers dial their pod
  IPs.
- **Addresses are flags of the components that dial them**, outside the
  shared config:
  `-common.compactor-grpc-address` on queriers, query frontends, and rulers,
  the index gateway address on queriers and rulers, and
  `-frontend.tail-proxy-url` on query frontends. Kix derives each flow from
  the component that dials it. The shared config still carries the bucket,
  the gossip Service, and the ruler's Alertmanager and remote-write
  addresses, so every component gets their egress.
- **One policy for ring traffic**, `<name>-ring`: every component pod
  carries `app.kubernetes.io/part-of: memberlist` and may reach every other
  on 7946 and 9095. The flows the plan lists that go by pod IP are too many
  to keep as pairs, and all stay inside the instance.
- **The delete API is on.** One compactor holds the one store. On kind, a
  request through the gateway took effect in every querier within six
  minutes: each querier refreshes its copy of the delete requests every
  five minutes (`pkg/compactor/deletion/delete_requests_client.go`).
- **The bucket guard runs on the compactor**, the one pod with a claim that
  lasts, and records `bucketFrom` there. Every other Loki workload
  requires the compactor, so a refused `bucketFrom` stops the deploy
  before them.
- **The compactor has two Services**, `<name>-compactor` on 3100 for the
  gateway and `<name>-compactor-grpc` on 9095 for queriers, query
  frontends, and rulers, so each caller reaches its own port only.
- **The pattern ingester is off by default.** The table above runs it when
  enabled; Loki 3.7.11 can crash a distributor on its first push to one
  (`housekeeping/2026-12-18-loki-distributor-pattern-tee-crash.md`).
- **The health check** probes through the gateway, and checks the ring from
  each ingester through their headless Service.

Tested on kind (three workers, Cilium default deny, Garage): a worker
holding an ingester, a distributor, the compactor, and a ruler drained while
a pod printed 6000 numbered lines; every number read back once. The test
rule reached Alertmanager. A tail through the gateway upgraded to a
WebSocket and received a line. With queriers limited to 160 MiB, range
queries killed both queriers for memory six times each while 6000 more
lines were pushed, and every line read back.

## 9. Phases

Each phase is one pull request, red-teamed before it opens.

1. **Shared code, contract, tenants, rules, bucket takeover.** Split the
   package's code into the shared files and add the stable `loki` contract.
   `loki-logs` and `grafana` hold their dependency to it. Existing instances
   render the same manifests. Tested on kind: a bucket written by an older
   Loki release (single tenant, then several) read through the package, with
   retention off and then on.
2. **Several replicas in `loki`.** Memberlist, the compactor, storage per pod,
   the policy, and the `monitoring` module. Tested on kind: three replicas on
   three workers under Cilium default deny, a node drained while lines are
   pushed, nothing lost, and the move from one replica to three.
3. **`loki-microservices`.** The workloads, the per-component options, the
   gateway, and the policy. Tested on kind: the same drain, and a query that
   runs a querier out of memory while ingestion carries on. Done
   (section 8, "As built").
4. **Swap check.** `clusters/test-loki-swap/` and a `loki-swap` flake check: a
   consumer that builds against both packages, and on kind, lines written
   through `loki` read back after swapping to `loki-microservices` on the
   same bucket. Done (below).

### As built (phase 4)

- **The check.** `loki-swap` builds one cluster with the `loki` package at
  three pods and with `loki-microservices`, under one instance name,
  bucket, and settings, and requires the manifests of `loki-logs` and
  Grafana to match apart from Kix's dependency bookkeeping. Both packages
  publish `out.serviceUrl` and `out.pushUrl` as the Service named after
  the instance. The check's clusters have no Cilium and no policy, since
  Nix alone renders no Helm chart. The kind run uses two more builds of
  the same cluster with Cilium and default deny. With policy on, only the
  policy that admits a consumer to Loki differs: it names the gateway's
  pods.
- **The move, each way** (monitoring guide; header of
  `loki-microservices`): keep the name, bucket, `bucketFrom`, schema,
  tenants, retention, and rules. Delete the old workloads and wait for
  the pods to stop, so the ingesters flush while their policy to the
  bucket still exists. Then deploy with `--prune`, check the newest
  lines, and delete the old StatefulSets' claims by hand.
- **The two cannot run side by side under one name.** Both packages put
  the instance's selector labels on every pod, and the `loki` package's
  headless Service, PodDisruptionBudget, and spread select by those labels
  alone, because they follow its StatefulSet's selector, which Kubernetes
  cannot change. The `loki` package's pods, deployed over
  `loki-microservices`, stayed Pending, and the scheduler named their
  spread. With one memberlist label the two ingester rings merged. With
  `loki-microservices` labelling its ring
  `<namespace>/<name>/loki-microservices`, the rings stayed apart. The
  selector overlap is a library matter (housekeeping).
- **The Service named after the instance stays.** The `loki` package's
  pods carry `app.kubernetes.io/component: single-binary`, and its
  Service `<name>` selects by it; `loki-microservices` names its gateway's
  Service the same and selects the gateway. During a move the old Service
  therefore has no endpoints until the deploy changes it. Before the
  label, the old Service sent pushes to a compactor of the new package,
  and `loki-logs` dropped 1431 lines on 404 answers (Vector's Loki sink
  retries a 5xx or a refused connection, and drops a 404). With the label,
  a move each way kept the Service, and `loki-logs` dropped none of 8,393
  numbered lines. A `loki` instance deployed before the label must be
  deployed once first, which restarts its pods.
- **Delete requests** stay in the bucket. Queriers hide the lines of
  every stored request, processed or not, and the compactor deletes only
  what ingesters had flushed, so a request is applied in full only when
  its cancel period (24h by default) outlasts the ingesters' chunk age
  (2h). On `loki` at three pods the API answers 403 and queriers hide
  nothing. On kind, with a one-minute cancel period, the lines of a
  processed request read back there and hid again back on
  `loki-microservices`. A request still `received` at the move was marked
  processed after the move back, and its lines still read back 20 minutes
  later (housekeeping). So the steps list every request before a move to
  `loki`, to send again after a move back.
- **Old claims go before any later move.** Each `loki` pod and the
  compactor of `loki-microservices` keep the delete requests on their
  claim, read the bucket's copy only when the claim has none, and upload
  their own over it within five minutes
  (`pkg/compactor/deletion/delete_requests_db_boltdb.go`). A claim kept
  until a move back would replace the requests sent since.

Tested on kind (three workers, Garage, two tenants, a rule): four moves,
two each way, each between 1.7 and 2.6 minutes from the delete to the
deploy's end. After each, every numbered line pushed so far read back for
each tenant, none missing or repeated. A pod printing lines through
`loki-logs` lost none in the three moves that deleted the Service.
Grafana's data source stayed healthy without a restart, and the test
alert stayed active.

What is left: Loki 4.0 (section 10), which also brings the delete API
back to `loki` at several replicas; open questions 1, 2, 3, 5, and 6;
`kix.modules.experimental.monitoring` cannot choose `loki-microservices`
(housekeeping). Moving from a one-pod `loki` on a bucket is not tested.

## 10. Loki 4.0

`v4.0.0-rc.7` is out. The upgrade guide (`docs/sources/setup/upgrade/`,
4.0.0) changes what this design builds on:

- The Thanos object clients become the default. The package locks
  `storage_config.use_thanos_objstore` and writes `common.storage.s3`, so it
  moves to `storage_config.object_store` before 4.0.
- `ruler.storage` is ignored under the Thanos clients, and rules go through
  `ruler_storage`.
- `ruler.remote_write.client` is removed (`clients` stays).
- BoltDB is removed, which is why section 6 admits TSDB periods only.
- Simple Scalable targets are removed.

On 3.7.11 `ruler_storage` is read only when `use_thanos_objstore` is true
(`pkg/loki/modules.go`), and the package locks that setting. So the 4.0
names cannot be written early. The move to the Thanos client is its own
step, tested on kind against a bucket the legacy client wrote, before the
package takes Loki 4.0. That step also brings the main and worker
compactors.

## 11. Open questions

1. **Instances without a bucket that want several replicas.** Their logs are
   on one claim under the filesystem period, which several replicas refuse.
   Options: wait for retention to empty the claim, then drop the period with
   a setting `bucket-guard.py` checks, or copy the chunks into the bucket.
2. **Two-zone clusters at `zone`.** `loki` runs at `node` there. Whether
   `loki-microservices` refuses `zone` on two zones or spreads its ingesters
   with a replication factor that fits. For now it refuses: Kix places its
   three ingesters one to a zone and refuses fewer than three zones. With
   more ingesters than zones, which `replicasPerDomain` allows, it warns,
   since Loki 3.7.11 does not place a stream's copies by zone here.
3. **Rule checks at build time.** Whether the Kix runtime can run Loki's rule
   checker or the build checks shape only.
4. **The gateway.** Closed: NGINX, as in the Helm chart, run by the
   package as a Deployment of `nginx-unprivileged` with upstream's routes
   (`loki-microservices/gateway.nix`). The config names each backend by
   its Service, so Kix derives the gateway's egress from it. The `caddy`
   package would need a Caddyfile from a dependency, egress to anywhere,
   and, by default, a LoadBalancer Service, none of which a proxy inside
   one instance wants.
5. **Rules from other packages.** A contract through which a package adds
   rule files to a Loki instance, as packages add PrometheusRules today.
6. **Bloom components.** Left out of the first version.
