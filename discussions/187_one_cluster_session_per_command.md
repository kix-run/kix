# 187: One cluster session per command

**Status:** Accepted 2026-12-05. Answers to section 10 are recorded there. Phase 0 shipped (kix#490, 2026-12-05). Phase 1 is built on branch `session-phase-1`; phases 2 to 6 remain open.
**Related:** `housekeeping/reviews/2026-12-04.md` (theme 5), `cli/README.md` ("Transport", "Binding", "Deploy lock" sections), `178_deletion_has_a_lifecycle.md` (the prune guard reads)
**Housekeeping it would close:** `discovery-runs-in-series-and-repeats`, `plan-discovers-the-api-several-times`, `discovery-settle-rewalks-every-group-serially`, `deploy-opens-many-connections-and-relists-records`, `soft-gc-connects-twice`, `soft-gc-reads-tenancy-three-times`, `connection-and-client-read-kubeconfig-apart`, `reqwest-clients-have-no-shared-constructor`, `release-text-files-download-uncompressed`, `operator-cannot-turn-off-compression`, `crd-discovery-lag-handled-in-three-places`, `deploy-discovery-fails-on-one-unavailable-apiservice`, `stall-warning-ties-with-discovery-settle`. The review also lists `kix-client-sends-no-user-agent`: commit 657d10c9a fixed it, and the entry is gone.

## 1. What Kix does today

Measured on 2026-12-05 on kind (Kubernetes 1.37, 23 API group versions, so one discovery round is 26 requests), with the `example-hello` cluster (14 objects), through a TCP proxy that counts connections and with `KIX_LOG=kube_client=debug` to list each request. "Record lists" counts `GET .../activations` lists; the head, revision, and object reads come on top.

| Command | Requests | Discovery rounds | Discovery requests | Record lists | Clients built | Connections | Kubeconfig reads |
|---|---|---|---|---|---|---|---|
| `kix plan`, empty cluster | 105 | 3 | 75 | 1 | 1 | 6 | 2 |
| `kix deploy`, first | 317 | 6 | 153 | 8 | 1 | 6 | 2 |
| `kix plan`, nothing changed | 96 | 3 | 78 | 6 | 1 | 8 | 2 |
| `kix deploy`, nothing changed | 100 | 3 | 78 | 7 | 1 | 8 | 2 |
| `kix deploy`, one value changed | 261 | 6 | 158 | 15 | 1 | 8 | 2 |
| `kix status` | 105 | 1 | 26 | 5 | 3 | 11 | 3 |
| `kix gc` | 95 | 3 | 78 | 7 | 2 | 2 | 3 |

In the deploy with one change, all six discovery rounds and 15 record lists come before the first object is written. `kubectl api-resources` against the same cluster needs 2 requests, because it asks for the aggregated discovery document (one answer for all groups, stable since Kubernetes 1.30). On the `homelab-kind` cluster through a proxy that adds 100 ms per round trip, one round was 33 requests and 3.3 s, and discovery was 6.7 s of a 9.9 s no-op deploy (housekeeping, 2026-11-24).

Where it comes from:

- **Clients.** `kix::cluster::client::make_client` builds a client, and each command calls it where it needs one: `kix-cli/src/client.rs` (`make_client`, `connect`), `commands/mod.rs` (`cluster_identity_after`), `status/mod.rs`, `gc/mod.rs` (twice), `gc/plan.rs`, `rollback.rs` (twice), `snapshot.rs`, `diff.rs` (twice), and `plan/planner.rs` (`Planner::run`). `binding::Connection::of_context` reads the kubeconfig again to name the context, so the client and the name of where it connects come from two reads. Each client also runs the kubeconfig's credential plugin (such as `aws eks get-token`) on its own, because kube keeps the token inside the client.
- **Discovery.** 33 call sites outside `discovery.rs` call `discover_resources`, `discover_groups`, `discover_group`, or `lookup_kind` on their own: nine in `plan/planner.rs` (`Target::connect`, `supersede`, `read_last_runs`, `take_back`, `refuse_older_operator`, `read_live`, `keep_shared`, `keep_held`, the conversion), two in `plan/baseline.rs`, `plan/live.rs` (`LivePlan::sweep`, which the operator runs on every reconcile), `prune_guard.rs`, `activation/features.rs`, `ops/resources.rs`, `readiness/mod.rs`, and the commands. One round asks for each group version in turn (`discovery::walk_group`), and the settle loop repeats the whole round until no listed group version answers 404, for up to `DISCOVERY_SETTLE` (30 s). Any other error from one group, such as 503 from an add-on API that is down, fails the whole round.
- **Records.** `tenancy::read` lists heads, every Activation record, and every revision. The baseline, `take_back`, `refuse_older_operator`, the lock (`head::lock::take`, `records.of_cluster`), `run_locked`, `keep_shared`, `keep_held`, the prune guard, and the end of the run each read again. Soft `kix gc` reads the tenancy three times (`gc/mod.rs:139`, `keep_held`, `keep_shared`).
- **Connections.** kube-client 5.2 builds its HTTP client with the `http1` feature only. Each request in flight at the same moment needs its own connection, and the pool keeps them for reuse. On `example-hello` the peak was 6 to 11. On `homelab-kind` it was 114, which fits its larger number of nodes polling readiness at once; I did not trace it. One session alone does not change this number (section 6.2).

## 2. The model

### 2.1 What a session owns

`kix::cluster::session::Session` is made once per command in the CLI and once per process in the operator. It owns the four pieces of state below, and no other code holds a copy of them. Each row says when the piece is read, what makes it stale, and the rule that handles that. Sections 2.3 and 2.4 name the code that refreshes or writes each one.

| State | Read | Becomes stale when | Rule |
|---|---|---|---|
| Where Kix connects (`Connection`) and the client config | Once, at `Session::open`, from one kubeconfig read | Never within a command. In the operator, never (in-cluster config; kube reloads the mounted token itself) | Lifetime of the session |
| The client (retry layer, User-Agent, compression) | Built at `Session::open` | Never | Lifetime of the session |
| Served kinds (`ServedKinds`) | At first need, then at the named refresh points in 2.3 | Kix applies a CRD; Kix installs its own CRDs; someone else installs or removes a CRD; an add-on API goes down | Section 2.3 |
| Kix's own records and the tenancy | Section 2.4 | Kix writes a record; another run of the same Kix cluster; another Kix cluster deploys | Section 2.4 |

No piece of shared state expires on a timer. Each refresh happens at a named point, as a read-through when a lookup misses, or because the state's lifetime ends.

### 2.2 Lifetime in the CLI and in the operator

**CLI.** `CommandContext::session()` opens the session the first time a command needs the cluster and returns the same one after that. The cluster-name lookup (`cluster_identity_after`) and the command share it. The session and everything it holds are dropped when the command ends. The longest CLI lifetime is a deploy that waits on readiness for an hour, and the rules in 2.3 and 2.4 cover that without a timer.

**Operator.** The `Session` (connection and client) lives as long as the process, as the client does today (`kix-operator/src/main.rs`). Served kinds and records do not. Each reconcile opens a `View` from the session, with its own served kinds and record reads, and drops it when the reconcile ends. Two reconciles of different Kix clusters run at the same time under kube's `Controller`, and each has its own view, so neither sees the other's half-updated state. The operator's watch on Activation records stays what it is today: it decides which record to reconcile, and no decision to write or delete reads from it. With aggregated discovery (2.3), a fresh view costs two requests, so the operator needs no cache that lasts across reconciles.

### 2.3 Served kinds

`ServedKinds` holds, for each API group, the kinds it serves at each version, and one of three states for each group: answered, not listed, or unavailable (with the error). It sits behind a `tokio::sync::RwLock` on the session.

- **D1. First read.** At first need, Kix asks for the aggregated discovery document (`/api` and `/apis` with the `apidiscovery.k8s.io/v2` media type, `kube::Client::list_api_groups_aggregated`). That is two requests. A server that does not offer it gets the walk of today, with every group version fetched at once instead of one after another.
- **D2. Settle only what is missing.** When a listed group version answers 404 in the fallback walk, Kix fetches only that group version again. A command waits for it only when it needs a kind in that group, and then under that need's own deadline (a node's readiness timeout, or the plan's discovery deadline). The aggregated document has no such gap, so on 1.30 and later this wait does not happen.
- **D3. Kix applies a CRD.** The CRD's readiness check (`readiness::crd_kind_served`) is the refresh point. It reads the CRD's group, and that read is written into the session, so the check that says "the kind is served" and the cache the apply reads from are the same read. The scheduler promotes dependents only after the session serves every kind of the covered CRDs. The barrier's full rediscovery (`KubeResources::rediscover`) goes.
- **D4. An import marker waits for a CRD that someone else installs.** The wait in `readiness/imports.rs` is a refresh point in the same way.
- **D5. Kix installs its own CRDs.** Kix never looks up its own kinds in discovery. `Records::undiscovered` already spells them from constants, and the head and revision code do the same. After `own_crds::ensure_all` writes a definition, the session learns the `kix.run` group with one group read, so the sweep that lists labelled objects sees `PackageInstance`.
- **D6. A lookup misses.** A lookup for a kind the session does not hold reads that kind's group once (the rule `KubeResources::served` follows today). If the group answers and does not serve the kind, the kind is not served. There is no retry loop.
- **D7. Never forget within a lifetime.** A refresh adds kinds and updates versions. It never removes a kind, as `merge_discovery` does today. A kind that someone removes during the command stays in the session, and a read of it answers 404, which every reader already takes as "no objects", since Kubernetes deletes a CRD's objects with it. Each group read carries the sequence number it started with, and a read that started earlier than the one already merged for that group does not overwrite it. That makes two refreshes of one group that finish out of order safe.
- **D8. Dry runs fork.** A dry run works on a copy of the served kinds. A CRD applied with `dryRun=All` is not served, so the dry run never writes back to the session (`DryRun::rediscover` is a no-op today, and stays one).
- **D9. An add-on API that does not answer** marks its group unavailable. A lookup of a kind in that group fails with that group's error. Everything else goes on. A sweep that cannot list such a group says so, and `kix gc --hard` refuses an incomplete sweep, as it must not delete what it could not see.

Existing code that deals with stale discovery, and what happens to each:

| Code | Decision | Reason |
|---|---|---|
| `discovery::settled_discovery` (30 s settle of the whole round) | Replace with D2 | Rewalks every group; with aggregated discovery the gap does not occur |
| `readiness::crd_kind_served` | Keep, and make it write to the session (D3) | It is the one place that knows a CRD is ready |
| Scheduler barrier with `KubeResources::rediscover` | Keep the barrier, drop its full rediscovery | D3 already put the kinds in the session |
| `KubeResources::refresh_until_found` (five tries with backoff) | Remove | After D3 the cache cannot miss a kind the readiness read saw. It never covered the other case it names, an API server replica that serves the kind later than another, since it runs only on a cache miss. See section 7 |
| `KubeResources::served`, `discovery::lookup_kind` | Keep as D6, moved into `ServedKinds` | Read-through on a miss |
| `merge_discovery` | Keep as D7, with sequence numbers | Out-of-order refreshes |
| `Records::undiscovered` | Keep as D5 | Kix's own kinds never depend on discovery |
| `own_crds::ensure_all` waiting for `Established` | Keep | A wait for a condition on the cluster |
| `DryRun::rediscover` as a no-op | Keep as D8 | |

### 2.4 Records and the tenancy

Kix's cluster state has two parts with different owners, and they go stale for different reasons.

**R1. The records of the Kix cluster this command works on.** While a run holds the deploy lock, no other run of the same Kix cluster writes them. Before the lock, the head's generation stands guard: the plan reads the head (generation G) and the cluster's own records once, and `lock::take(expect = G)` refuses when G has moved. This check exists today. So the run reuses what the plan read instead of reading again, and each write Kix makes to a record or the head replaces the copy in the view with the object the API server returned. Only one task writes a given record at a time (checkpoints are single-flight, the lifecycle writes are sequential), so the copy cannot go backwards. A plan from `--offline` read nothing, so the run reads once after it takes the lock.

Before this rule can hold, every write to a record or head must either hold the lock or raise the generation. Some do not today, such as the request that `kix deploy --operator` writes on a record and `note_withdrawn_kix`. Phase 3 starts with that list (question 7).

**R2. Other Kix clusters' records.** Nothing Kix holds stops them changing. `tenancy::read` must come after the object lists it attributes, and that order is kept: the session reads the tenancy once, after the command's object reads, and hands both on as one value, so no code can pair a tenancy with objects read later. A delete of an object read later goes through `PruneGuard::tenancy_naming`, which reads again when the object names a record or an `Apply` entry the cached tenancy does not explain. A record's cluster never changes, a Superseded record stays Superseded, and a record's revisions do not change once written, so a stale tenancy can only claim another cluster still uses an object. The mistake keeps an object. It never deletes one.

**R3. Commands that do not take the lock** (`kix plan`, `kix status`, `kix gc` without deletes) read the records once, after their object reads, and use that read for every decision in the command. Soft `kix gc` reads its candidates once and the tenancy once, and both `keep_held` and `keep_shared` take that one read.

**R4. The operator** reads records for a reconcile once, after it takes the lock, into the reconcile's `View`. Nothing carries over to the next reconcile.

**R5. Long runs.** A deploy that waits an hour keeps R1 by the lock, which it renews every 10 s (`head::RENEW_EVERY`), and keeps R2 by the read-through in the prune guard. Neither needs a timer.

Target for a deploy with one change: two lists of Activation records (one in the plan, one tenancy after the object reads) instead of 15, and one discovery of two requests instead of six rounds of 26.

### 2.5 Watches and lists

The CLI keeps polling readiness and keeps listing. A watch over HTTP/1.1 holds a connection for as long as it runs, so a watch per kind would raise the connection count. The operator keeps its one watch on Activation records. Revisiting watches makes sense after the HTTP version question (6.2).

## 3. One constructor

`Session::open(target, policy)` is the only way to get a client. `target` is a kube context (or the current one) or the operator's in-cluster config. It reads the kubeconfig once, builds `Connection` and `kube::Config` from that one value (`Config::from_custom_kubeconfig`), applies the policy, builds the client, and runs the first-contact probe. `make_client` and `build_client` become private to the module. A workspace `clippy.toml` lists `kube::Client::try_from`, `kube::Config::infer`, `kube::Config::from_kubeconfig`, `kube::Config::from_custom_kubeconfig`, `kube::client::ClientBuilder::try_from`, `reqwest::Client::new`, and `reqwest::Client::builder` under `disallowed-methods`, and only `session.rs` and `http.rs` allow them. Tests get a session from `FakeApi` through `Session::of_client`, behind the `test-util` feature.

Library functions take `&Session` (or the `View` in the operator) instead of `&Client`. `Target`, which today pairs a client with one discovery, becomes a thin wrapper over the session.

## 4. User-Agent, compression, and the HTTP version

**User-Agent.** Already sent: `kix/<version>` and `kix-operator/<version>` (`client::set_user_agent`). The session keeps it, and the reqwest constructor (section 5) uses the same function, so the registry client's `CARGO_PKG_VERSION` spelling goes.

**Compression.** The client asks for gzip unless the kubeconfig cluster sets `disable-compression: true`. The operator has no kubeconfig, so it cannot turn compression off. The transport policy gains `compression`, read from `KIX_API_COMPRESSION` (`0` turns it off) by `ResiliencePolicy::from_env` beside the other `KIX_*` transport settings, and `Session::open` applies it. Either switch turns compression off. The operator's Deployment sets the variable like any other.

**HTTP version.** See 6.2.

## 5. The reqwest clients

`kix::http::client(Content)` builds every reqwest client. `Content::Decoded` lets reqwest unpack compressed answers, and `Content::Raw` keeps the bytes as sent. Each caller must choose, and the function sets the User-Agent and timeouts. The registry client takes `Decoded`. The release downloader takes `Raw`, so the archive's hash covers the bytes the server sent. For the text files (the index, `SHA256SUMS`, the signatures, and `kix-<version>-changes.json`), `Fetcher::get` sends `Accept-Encoding: gzip` itself and unpacks a gzip answer with `flate2`, which is already in the lock file. One client, one connection, and the change records file downloads compressed (question 5).

## 6. Choices

### 6.1 How long served kinds live

- **A. One read per command, refreshed at the named points (recommended).** Sections 2.3 and 2.4. Every part of one command sees the same served kinds. Cost: the refresh points are new contracts. Each needs a test (section 7), and new code that applies a CRD must use one.
- **B. No cache, cheap reads.** Keep calling discovery at each of the 33 sites, made cheap by aggregated discovery (D1). About 12 requests per deploy, and nothing to go stale. Cost: two parts of one command can see different kinds, such as a plan that says a kind is served and a run that says it is not. The aggregated document on a cluster with hundreds of CRDs is several hundred kilobytes before compression, read six times. The three CRD lag handlers stay.
- **C. Discovery kept current by watches** on CustomResourceDefinitions and APIServices, refreshing a group when its definition changes. Only the operator could use it across reconciles. Cost: two more long-lived watches and their resync logic, to save two requests per reconcile. Not worth it while D1 holds.

Phase 1 (aggregated discovery) is useful under all three and comes first.

### 6.2 The connection count

- **A. HTTP/2.** All requests share one connection, as with kubectl and client-go. kube 5.2 offers no switch, so Kix would either build the HTTP stack that `ClientBuilder::try_from` builds (TLS connector with ALPN, auth layer, base URI, decompression, tracing, about 100 lines that must follow each kube upgrade) or add the option to kube upstream and wait for a release. Some proxies and load balancers handle HTTP/2 badly, which is why client-go can turn it off, so Kix would need a switch too.
- **B. Fewer requests in flight.** Bound the readiness polls and lists per command. Cost: slower runs, and the bound must live in callers, since the retry layer cannot hold permits (`client.rs` module comment).
- **C. Leave it.** Connections are reused once opened, and phases 1 to 3 remove most requests.

Recommendation: C until phases 1 to 3 have landed, then measure `homelab-kind` again, and take A upstream if the count still matters (question 3).

### 6.3 Release text files

The three options in the housekeeping entry are one raw client, two clients, or a compressed change records file. Section 5 adds a fourth, one raw client that asks for and unpacks gzip for text files itself, with no second connection and no change to the release layout. Recommended.

## 7. What could go wrong, and the tests that catch it

| Risk | Test |
|---|---|
| A command regains extra discovery rounds or record reads | Request snapshot tests on `FakeApi::requests()` for `kix plan`, `kix deploy` (no change, one change, first deploy, with a CRD), `kix status`, `kix gc`, and the operator's reconcile, stored as `insta` snapshots of method and path. A new read shows as a diff in review |
| A client built outside the session | `clippy` `disallowed-methods` (section 3) |
| A dependent CR applied before its kind is in the session | `FakeApi` serves a new CRD's kind only after the third read of its group. The CR applies on the first try, and no apply returns `UnknownKind` |
| Two refreshes of one group finish out of order | Hold the first read until the second has merged. The kind stays, and the newer version wins (D7) |
| A dry run teaches the session a kind that does not exist | Plan of a build with a new CRD, then deploy in the same process: the run does not see the kind until the real CRD is ready |
| An API server replica serves a new kind later than another (multi-replica control planes) | A `FakeApi` that answers 404 for the new kind's collection on the first apply. Today's code does not handle this either. If a real cluster shows it, the answer is to treat that 404 as "not ready yet" under the node's readiness deadline, decided with evidence |
| The plan's records are stale when the run starts | Exists: another run bumps the generation before the lock, and the deploy refuses. Extend it to assert that the run made no record list |
| A write to a record that does not take the lock | A unit test that lists every function writing an Activation record or head and checks it takes a `&Lock` or raises the generation (phase 3 precondition) |
| Another Kix cluster's new record names an object a prune would delete | Exists for the prune guard. Add it for soft `kix gc` with the merged read |
| An add-on API that is down | Deploy goes on when the build uses none of its kinds, refuses naming the group when it does. `kix status` warns. `kix gc --hard` refuses |
| Operator sees an old view | Install a CRD between two reconciles: the second sees it. Two reconciles at once get two views |
| Aggregated discovery and the fallback walk disagree | One fixture cluster read both ways gives the same kinds and versions |

Live acceptance: repeat the table in section 1 on kind and `homelab-kind` with the counting proxy after each phase.

## 8. Build plan

**Phase 0 (small, first). Shipped in kix#490, 2026-12-05.** `Session` with connection and client from one kubeconfig read, `CommandContext::session()`, and the dozen places that build a client today moved to it. `make_client` and `build_client` private, the `clippy` list, and `KIX_API_COMPRESSION`. Discovery and records unchanged. Result: one client and one kubeconfig read per command (`kix status` builds 3 clients today, `kix gc` 2). Closes `connection-and-client-read-kubeconfig-apart`, `soft-gc-connects-twice`, `operator-cannot-turn-off-compression`.

**Phase 1. Built on branch `session-phase-1`.** Aggregated discovery with the parallel fallback walk, D2, and D9. Every call site still calls discovery, but a round costs 2 requests instead of 26 to 60. Nothing changes about when state goes stale. Closes `discovery-runs-in-series-and-repeats`, `discovery-settle-rewalks-every-group-serially`, `deploy-discovery-fails-on-one-unavailable-apiservice`. The CRD barrier's rediscovery now reads once with no settle wait, so it no longer ties with the stall warning. On a server before Kubernetes 1.30, a kind lookup during a run can still wait the whole settle, so `stall-warning-ties-with-discovery-settle` is narrowed to that case as `kind-lookup-settle-ties-with-stall-warning`. Kix's own groups stay required in the lenient discovery (`require_kix_groups`). Measured on kind 1.37 with `example-hello`: discovery requests per command fell from 75 to 156 to 2 to 14, all requests by 25 to 75 percent, and with one APIService down `plan`, `deploy`, and `status` finish in under a second instead of failing after about 20 s.

**Phase 2.** `ServedKinds` on the session with D3 to D8. The 33 call sites take the session. `refresh_until_found` and the barrier's full rediscovery go. Closes `plan-discovers-the-api-several-times`, `crd-discovery-lag-handled-in-three-places`.

**Phase 3.** The audit of record writers, then R1 to R3. Closes `deploy-opens-many-connections-and-relists-records` (the record half), `soft-gc-reads-tenancy-three-times`.

**Phase 4.** The operator's per-reconcile `View` (R4).

**Phase 5.** `kix::http::client` and the release text files. Independent of the rest, so it can go at any time. Closes `reqwest-clients-have-no-shared-constructor`, `release-text-files-download-uncompressed`.

**Phase 6.** Measure, then decide 6.2.

Each phase updates `cli/README.md` (transport, binding, and the crate structure).

## 9. What users see

| Change | Record kind |
|---|---|
| Commands send far fewer requests and start sooner on a slow link | `changed` (phases 1 to 3, one record each) |
| A deploy no longer stops because an add-on API the build does not use is down. `kix status` names the group it could not read | `fixed` (phase 1) |
| `KIX_API_COMPRESSION=0` turns off compressed answers, for the CLI and the operator | `added` (phase 0) |
| `kix upgrade` downloads the change records compressed | `changed` (phase 5) |

Nothing breaks. The plan document, the JSON deploy log, the cluster state, and the commands and flags stay as they are. The deploy log's `crd_rediscovery` event keeps its meaning: Kix updated the kinds it knows after CRDs became ready. The text line `crd> re-running API discovery` may change wording, and text output is not a contract. No state fixture and no required stop.

## 10. Questions for the maintainer

Answered 2026-12-05:
1. Keep the long way as a fallback for clusters older than 1.30.
2. Yes.
3. Yes, that order.
4. Yes, the environment variable.
5. Yes.
6. Yes.
7. The deploy reads the records again once it starts. The generation number is not extended to more writers.

1. Before Kix can talk to a cluster, it asks which kinds of objects the cluster serves. Today it asks once per group of kinds, 26 to 60 questions in a row. Kubernetes 1.30 and later (and most clusters from 1.27, where it was on by default as a beta) can answer everything in two questions. Kix would ask the short way first and fall back to the long way on older clusters. Should Kix keep the long way for clusters older than 1.30, or may it require 1.30?
2. Today, if one add-on API on the cluster is down (for example a metrics server or a virtual machine add-on), every `kix deploy` stops before it plans, including the deploy that would fix it. The proposal: the deploy goes on unless the build creates objects of that add-on's kinds, `kix status` shows a warning naming it, and `kix gc --hard` still refuses because it cannot see everything. Do you agree?
3. Kix's Kubernetes library opens a new network connection for each request that runs at the same time as another one. One deploy opened 114. kubectl sends all its requests over one connection with HTTP/2. The options are to ask the library's authors to support HTTP/2 and wait, to build that part ourselves (about 100 lines to keep in step with each library upgrade), or to leave it, since the connections are reused. The proposal is to leave it until the other phases have cut the number of requests, measure again, and then ask upstream. Is that the right order?
4. To turn off compressed answers from the API server, the proposal is an environment variable, `KIX_API_COMPRESSION=0`, read by both `kix` and the operator, next to the kubeconfig setting that already works for the CLI. Is an environment variable the right place, as for the other connection settings, or do you want it somewhere else?
5. `kix upgrade` downloads the list of changes in each release without compression, about 129,000 characters and growing. The proposal: Kix keeps one connection to the download server, asks for text files compressed and unpacks them itself, and keeps downloading the release archive byte for byte so its checksum still matches. Do you agree? This answers the open decision in `release-text-files-download-uncompressed`.
6. Kix makes web requests outside Kubernetes in two places (release downloads and container registries), and each builds its client its own way. The proposal: one function builds every such client, sets the same identification on each, and makes the author say whether answers should be unpacked. Do you agree? This answers the open decision in `reqwest-clients-have-no-shared-constructor`.
7. Each time a deploy finishes, Kix raises a number on the cluster, and a deploy checks that the number has not moved between its plan and its start. The proposal reuses what the plan read about past deploys instead of reading it again, as long as that number has not moved. A few writes do not raise the number today, such as handing a deploy to the operator. Should those writes raise it too, or should a deploy read the records again once it starts (one extra read per deploy, and the rule is simpler)?
