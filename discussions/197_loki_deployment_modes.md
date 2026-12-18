# 197: Loki deployment modes

**Status:** Design/Draft.
**Related:** `148_clickhouse_packages_plan.md` (two implementations behind one alias, the precedent this follows), `149_clickhouse_logging.md` (the shared Vector agent), `110_alerts_as_graph_resources.md` (alerts), `ROADMAP.md` (the `experimental/loki` multi-replica item and its memberlist finding)

## 1. Problem

The `experimental/loki` package runs Loki as one process in one pod. Its
in-memory ring, `replication_factor = 1`, and one ReadWriteOnce claim are
locked, so `meta.availability.max = "none"`. It runs a single tenant
(`auth_enabled` is locked to `false`) and configures no ruler rules. Since
0.13 it can keep chunks and index in an `s3Bucket`.

Upstream Loki has four deployment modes:

| Mode | What runs | Storage | Survives losing a pod | Upstream guidance |
|---|---|---|---|---|
| Monolithic, one replica | One `-target=all` process | Volume or bucket | No | Up to about 20 GB a day |
| Monolithic, several replicas | Several `-target=all` pods on a memberlist ring, replication factor 3 | Bucket, plus a volume per pod | Yes | Allowed; upstream points at microservices to scale further |
| Simple Scalable | `write`, `read`, and `backend` tiers | Bucket | Yes | Removed in Loki 4.0 |
| Microservices | Each component as its own workload | Bucket | Yes | Recommended for production by the Helm docs |

Sources: `docs/sources/get-started/deployment-modes.md` and
`docs/sources/setup/install/helm/` in grafana/loki. The deployment modes page
says Simple Scalable "is being deprecated and will be removed with the Loki
4.0 release" and to "plan to migrate from SSD to microservices or HA
monolithic deployment".

The package covers the first row only.

**Drivers.** Installs that run Simple Scalable from the Helm chart today and
want to move to Kix, from about 10 to over 100 GB of logs a day. The largest
had its read tier killed for lack of memory when its log volume doubled, so it needs
queries kept apart from ingestion. One stores logs under several tenants.
All of them run alert rules and recording rules in Loki's ruler. Each keeps
its logs in a bucket with up to a year of retention, so starting a new store
and waiting for retention to fill it is not acceptable.

## 2. Decision: two packages, one alias, one contract

- `loki-monolithic`: the current package, renamed. One replica on a volume
  or a bucket, or several replicas on a bucket.
- `loki-microservices`: each Loki component as its own workload, on a
  bucket.

Both answer the `loki` alias and pass `kix.contracts.experimental.loki`. A
consumer written against one works against the other, and the cluster
definition chooses. This is the arrangement of `clickhouse` and
`clickhouse-cluster` (doc 148), and of `prometheus` and
`victoria-metrics-cluster` behind `prometheusServer`.

Loki differs from ClickHouse in one way that matters here. Both modes read
the same bucket layout: same schema periods, same object keys, and same
tenant prefixes, written from the same `config.yaml`. Swapping one package
for the other on the same bucket keeps every log. The contract promises
this, and a swap check proves it (section 7).

### Options considered

| | One package with a `mode` option | Two packages, shared code | One package per component |
|---|---|---|---|
| Option surface | Per-component replicas, resources, and volumes that mean nothing in monolithic mode, each with a refusal | Each package has only options it honours | Wiring between packages nobody uses apart |
| Kix rules | Representable but invalid combinations (P5) | Matches doc 148 | Against "a multi-component application stays one package" (package-authoring §1) |
| Moving between modes | Change an option | Swap the package on the same bucket | Not applicable |

### Names

The rename frees the bare name `loki` for the alias and the contract, which
is the name consumers and cluster definitions use. `loki-monolithic` and
`loki-microservices` are upstream's names for the modes.
`loki-cluster` would mislead, because the monolithic package also runs
several replicas.

The old name goes in `kix/packages/removed.toml` with an `error` change
record whose message names `loki-monolithic`. There is no forwarding name.
Objects are named after the instance, so a renamed instance keeps its
Services, claims, and bucket. `spec.package` on its PackageInstance changes,
so the first deploy after the upgrade shows it.

### Shared code

The shared code is build-time functions with nothing to deploy, so it is no
package of its own. It lives in `loki-monolithic/` and `loki-microservices`
imports it, as `clickhouse-cluster` imports `../clickhouse/alerts.nix` and
`loki-logs` imports `../clickhouse-logs/vector-agent.nix`:

- `config.nix`: the built-in `config.yaml`, the locked paths and flags, the
  schema, bucket, and retention checks, and the merge of `settings`. Each
  package passes what is its own: the ring, the replication factor, and the
  addresses its components dial.
- `tenants.nix`, `rules.nix` (sections 4 and 5).
- `alerts.nix`, `health-check.py`, `bucket-guard.py`.

`kix/packages/default.nix` loads every folder under a level as a package,
so a neutral folder such as `loki-common/` would need a loader rule. That
rule would also suit the two existing cases. It is out of scope here.

## 3. The contract

`kix/contracts/experimental/loki.nix`, built with `mkContract`:

| Field | Value | Notes |
|---|---|---|
| `pushUrl` | base URL of the push API | Monolithic: the client Service. Microservices: the distributor Service. A consumer appends `/loki/api/v1/push`. |
| `queryUrl` | base URL of the query API | Monolithic: the client Service. Microservices: the query-frontend Service. |
| `version` | the Loki version `image.tag` names | |
| `tenants.enabled` | bool | `auth_enabled`. When true, a consumer must send `X-Scope-OrgID`. |

Two URLs remove the need for the nginx gateway that the Helm chart puts in
front of microservices, and give each consumer egress to the one Service it
dials. Today `loki-logs` and `grafana` read `out.serviceUrl` and append a
path. They move to `pushUrl` and `queryUrl`, and `serviceUrl` goes in the
same release.

A consumer that writes holds the dependency to the contract and refuses a
provider with `tenants.enabled` and no tenant of its own (`loki-logs`:
`sinks.loki.tenant_id` set). Grafana's datasource takes the tenant (or
`a|b` for a query across tenants, which needs
`querier.multi_tenant_queries_enabled`) as an `X-Scope-OrgID` header.

## 4. Tenants

`tenants.enabled` (default `false`) sets `auth_enabled`. Loki then rejects a
request without `X-Scope-OrgID`. With it off, Loki stores everything under
the tenant `fake` (`-auth.enabled` help text: "If false, the OrgID will
always be set to 'fake'"). An existing bucket must be read with the same
setting it was written with, or its logs are invisible: section 6 covers
this.

The health check sends a header when tenants are on. The labels query
answers for any tenant, so the probe needs no real tenant name.

Per-tenant limits stay in `settings` (`overrides` through the runtime
config is an open question).

## 5. Rules

`rules.<tenant>.<file>` holds rule groups as Nix attribute sets. The package
renders one ConfigMap per tenant and mounts it under the ruler's local rule
directory, and sets `ruler.storage.type = "local"`. Today, with a bucket,
the ruler reads its rules from the bucket because `common.storage` applies
to it, and nothing puts them there.

Without tenants, the tenant key is `fake`. The build refuses any other key
in that case.

- Alerts: an optional `alertmanager` dependency sets
  `ruler.alertmanager_url` and `ruler.enable_alertmanager_v2`, as the
  `prometheus` and `grafana` packages already take one.
- Recording rules: an optional `prometheusServer` dependency sets
  `ruler.remote_write` from `out.remoteWriteUrl`, as `tempo`'s metrics
  generator does. Several stores are a list, because the ruler writes to
  every client it has.
- Rule files are checked at build time with Loki's own rule parser where the
  Kix runtime allows (open question 4). At minimum the build checks the YAML
  shape: `groups`, each with `name` and `rules`.

Other packages adding rules for a Loki instance, the way packages add
PrometheusRules today, needs a contract of its own. Out of scope (open
question 5).

## 6. Taking over an existing bucket

This is the path off Simple Scalable, and off any Loki that Kix did not
deploy.

**What has to match.** The schema periods, the index prefix and period, the
object store, `auth_enabled`, and the bucket. Retention should match, or
the first compactor run deletes or keeps logs differently.

**Schema periods.** Today every period before `bucketFrom` must be
`filesystem`, and every period must use prefix `index_` and period `24h`,
because `bucket-guard.py` finds filesystem index tables by that name. A
bucket with a single TSDB period starting on or before 2024-04-01 fits:
`bucketFrom` set to that period's start drops the filesystem period and
renders the same `schema_config`. A bucket with older periods (BoltDB
shipper, schema v11 or v12, a custom prefix) does not fit. Proposal: allow
object-store periods before `bucketFrom` when the instance has no filesystem
period, and restrict the prefix and period checks to filesystem periods,
since only those are read from the claim.

**The move.**

1. Set the new instance's schema, tenants, and retention to match the old
   install. Build and read the rendered `config.yaml` against the old one.
2. Flush the old ingesters: `POST /flush` on each, then wait for the next
   index upload (15 minutes by default). An ingester with
   `flush_on_shutdown` off keeps unflushed lines in its write-ahead log, which
   is lost with its claim.
3. Stop the old install completely. Two compactors on one bucket both apply
   retention and both rewrite index tables.
4. Deploy the new instance, then move the shippers and the datasource to its
   URLs. Shippers buffer and retry, so intake pauses for minutes and loses
   nothing within their buffer.

Versions: the new instance may run a much newer Loki than the old one.
Upstream asks for one release at a time where possible. The package header
says what was tested (a v13 TSDB bucket written by 3.0 and read by the
pinned release, on kind).

## 7. `loki-monolithic` with several replicas

| Setting | One replica | Several replicas |
|---|---|---|
| Bucket | Optional | Required (upstream: "When running replicas of a single binary, you must configure object storage") |
| Ring | `inmemory` | `memberlist`, joined through a headless Service on the gossip port |
| `replication_factor` | 1 | 3 |
| Replicas | 1 | `kix.availability.pick availability { none = 1; pod = 3; node = 3; zone = 3; }` |
| Volume | one per pod (`volumeClaimTemplates`) | one per pod |
| PodDisruptionBudget | none | from the availability plugin |

- `memberlist.rejoin_interval` must be set (the ROADMAP item records a
  network split that left each pod alone in its ring and every push refused
  for over an hour; Loki's default is 0).
- At `zone`, `ingester.lifecycler.ring.zone_awareness_enabled` and the
  instance zone, so the three copies of a stream land in three zones.
- Without a bucket the ceiling stays `none`, with the reason.
- A new alert: ring members below the expected replica count. The existing
  `LokiDown` and disk alerts become per pod.
- The compactor and the ruler run in every pod, and each uses its own ring
  to pick one owner (compactor) or to shard rule groups (ruler).

**Storage moves to a volume per pod.** The required `storage` dependency (one
`persistent-volume-claim` instance) becomes `storage.size`,
`storage.storageClassName`, and an optional `storageClasses` dependency, as
in `nats`. This is a breaking change on top of the rename, in the same
release, so one change record explains both. An instance that keeps its
logs on the claim (no bucket) loses them unless it moves them (open
question 1).

## 8. `loki-microservices`

Workloads, each running the shared `config.yaml` with its own `-target`:

| Component | Kind | Replicas | Notes |
|---|---|---|---|
| distributor | Deployment | `pick`, at least 2 at `pod` and above | Behind `pushUrl` |
| ingester | StatefulSet, volume per pod | 3 | Write-ahead log on the volume; `flush_on_shutdown` on |
| querier | Deployment | `pick`, scalable | Option for an HPA later |
| query-frontend | Deployment | 2 | Behind `queryUrl` |
| query-scheduler | Deployment | 2 | Found through its ring |
| index-gateway | StatefulSet, volume per pod | 2 | Ring mode |
| compactor | StatefulSet, one volume | 1 | Ceiling `none`: one compactor applies retention for the bucket |
| ruler | StatefulSet | 2 when `rules` is set, otherwise none | Shards rule groups through its ring |

- Each component gets its own `resources` and replica option. Queriers can be
  sized for query memory without touching ingesters, which is the reason this
  package exists.
- Network policy: memberlist gossip between every component, gRPC from
  distributors to ingesters, from queriers to ingesters and index gateways,
  and from the frontend to the scheduler. Kix derives most of this from the
  Services each component dials. Gossip runs between pods that no address
  names, so the package states it as a policy over its own pod labels, as
  `clickhouse-keeper` does for raft.
- Bucket required. No filesystem period.

Pattern ingester and bloom components are left out of the first version
(open question 3).

## 9. Phases

Each phase is one pull request, red-teamed before it opens.

1. **Shared code, contract, tenants, rules, bucket takeover.** Split the
   current package's code into the shared files, add the contract, and move
   `loki-logs`, `grafana`, and the `monitoring` module to `pushUrl` and
   `queryUrl`. Existing instances render the same manifests apart from the
   new contract fields. Kind: a bucket written by an older Loki release read
   through the package.
2. **Rename and replicas.** `loki` becomes `loki-monolithic`, storage moves to
   a volume per pod, memberlist and replicas. Kind: three replicas on three
   workers under Cilium default deny, a node drained while lines are pushed,
   and nothing lost.
3. **`loki-microservices`.** The workloads above, the per-component options,
   and the policy. Kind: the same drain test, plus a large query that runs a
   querier out of memory while ingestion carries on.
4. **Swap check.** `clusters/test-loki-swap/` and a `loki-swap` flake check: a
   consumer that builds against both packages, and on kind, lines written
   through `loki-monolithic` read back after swapping to
   `loki-microservices` on the same bucket.

## 10. Open questions

1. **Instances without a bucket.** Moving to a volume per pod drops the
   claim that holds their logs. Options: keep a `storage` dependency for one
   replica without a bucket (two code paths), require a bucket from this
   release on, or state the loss in the change record and document copying
   the chunk directory.
2. **Ingesters and zones.** Zone-aware replication needs three zones at
   `zone`. Whether `loki-microservices` refuses `zone` on two zones or
   spreads unevenly.
3. **Pattern ingester and bloom components.** Grafana's Logs Drilldown reads
   patterns. The monolithic package turns the pattern ingester on today, so
   microservices without it loses that view.
4. **Rule checks at build time.** Whether the Kix runtime can run Loki's rule
   checker (`lokitool rules check`) or the build checks shape only.
5. **Rules from other packages.** A contract through which a package adds
   rule files to a Loki instance, like PrometheusRules for Prometheus.
6. **Runtime overrides.** Per-tenant limits through Loki's runtime config
   file, which Loki reloads without a restart.
7. **Loki 4.0.** Upstream's next major version may change the microservices
   components (the ingest path in particular). Check before phase 3 whether
   the component list above survives it.
