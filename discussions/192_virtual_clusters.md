# 192: Virtual clusters (vCluster)

**Status:** RFC/Draft. Experiments run on kind on 2026-12-15; design open.
**Related:** `193_clusters_as_dependencies.md` (how one definition depends on a cluster another one creates), `156_cross_org_interface_boundary.md` (platform and consumer split, interface file), `129_scaling_axes_fleet_and_linking.md` §4 and §8, `127_compiler_target_model.md` (flavors as targets), `181_network_policy_on_managed_clouds.md` (standard NetworkPolicy renderer)

## 1. Problem

A platform team runs one host cluster and wants one virtual cluster per
environment: test, staging, and production for several tenants, and one for
shared tools. Each environment has its own Postgres, ClickHouse, object
storage, routes on a shared Gateway, and External Secrets. Tenant engineers
get cluster-admin in their environment and may run Flux there.

Two questions follow:

1. What does a Kix definition need in order to deploy **into** a virtual
   cluster? This is a flavor question, plus whatever Kix itself must change.
2. How does Kix **run** the virtual clusters on the host, and carry routes,
   network policy, storage, and host services across the boundary?

How the inner definition depends on the host's virtual cluster instance, so
that Kix orders and links the two, is doc 193.

We never built anything for vCluster. A brainstorm on 2026-10-09 left no
document. This doc starts from experiments instead.

## 2. What we ran

Three experiments on kind (Kubernetes 1.36.4) with vCluster 0.38.0, the
newest release, using its open-source chart:

- **A.** vCluster alone on a Cilium 1.20 host with policy enforcement:
  names, network policy, Gateway API, host services, storage, an operator
  with webhooks inside, nodes, and cost.
- **B.** Kix 0.12.1 deploying into two virtual clusters on a kindnet host:
  `example-hello`, binding, two Kix clusters, prune, CloudNativePG, and Kix
  deploying the vCluster chart itself.
- **C.** Failure modes: a control plane outage under a running CloudNativePG
  cluster, and deleting a virtual cluster with data inside. See §8.

A research pass read the vCluster docs, the chart schema, and the source at
0.38.0 for the rest.

Two facts about vCluster frame everything else:

- **0.38 is "limited availability"; 0.37 is the long-term support line.**
  Native Gateway API sync exists only in 0.38. Upgrades go one minor version
  at a time.
- **The open-source tier lacks generic custom resource sync.** Syncing any
  kind vCluster does not know (CiliumNetworkPolicy, a CloudNativePG
  `Cluster`, an `ExternalSecret`) needs the "Free" tier. That tier needs a
  vCluster Platform install that validates a licence with the vendor's
  servers, and a control plane with no valid licence and no cache exits at
  start. Setting the field on the open-source image made the control plane
  crash at startup. High availability and the External Secrets integration
  are paid tiers.

This doc assumes the open-source tier. A Kix package must not depend on a
vendor endpoint for a production control plane to start.

## 3. What works

| Area | Result |
|---|---|
| Identity | Each virtual cluster's `kube-system` UID differs from the host's and from the others'. It survives a control plane restart because it lives in the control plane's SQLite file. `cluster.kubernetes.uid` binding works unchanged, and refuses a bound definition on the wrong virtual cluster. |
| Kix state | Each virtual cluster holds its own Kix CRDs, Activation records, revisions, and PackageInstances. None reach the host. Two Kix clusters in two virtual clusters never see each other. |
| Deploy, plan, status, diff, gc | Work once the StorageClass problem (§6) is avoided. `kix gc` deletes inside, and vCluster removes the host copies. |
| Operators with webhooks | cert-manager and CloudNativePG install and work inside. Their CRDs and webhook configurations stay inside. CloudNativePG went from deploy to a healthy cluster in 1 min 40 s, with its claim bound on the host's class. |
| Standard NetworkPolicy | Synced to the host and enforced by the host's Cilium. Pod selectors and namespace selectors work, scoped to the one virtual cluster. |
| Isolation between virtual clusters | `policies.networkPolicy.enabled` isolates virtual clusters from each other and from host pods. A tenant's own "allow everything" policy did not undo it on Cilium. |
| Gateway API | With `sync.toHost.gatewayApi` and `sync.fromHost.gateways` (0.38), a tenant's HTTPRoute is copied to the host, attaches to the host Gateway, and its backendRef becomes the host name of the tenant's Service. |
| Host services | `networking.replicateServices.fromHost` makes a host Service reachable inside by a name of our choice. |
| Cost | One idle control plane used about 60 millicores and 375 to 600 MiB, on SQLite with a 5 GiB claim. |

## 4. How the inside differs from a normal cluster

These are facts a `vcluster` flavor declares.

- **Names on the host** are `<name>-x-<namespace>-x-<vcluster>`. Long names
  are cut short and given a hash, so they cannot be computed reliably at build
  time. Host pods carry `vcluster.loft.sh/managed-by` and
  `vcluster.loft.sh/namespace`, plus one label for each label on the virtual
  namespace.
- **Only some kinds reach the host.** Pods, Services, claims, NetworkPolicies,
  and the ConfigMaps and Secrets a pod uses are synced. Deployments,
  ReplicaSets, CRDs, webhook configurations, PriorityClasses, and
  **PodDisruptionBudgets** stay inside. A host node drain therefore ignores
  every budget a tenant sets, which defeats Kix's availability levels inside
  a virtual cluster. With `sync.toHost.podDisruptionBudgets.enabled` they
  reach the host, where two things differ (measured on 0.38.1). The host's
  pods have no owner, so `maxUnavailable` and percentages allow no eviction,
  and `minAvailable` as a number works. The selector is copied without the
  namespace, so two instances of one name in two namespaces select each
  other's pods, and Kubernetes evicts no pod with two budgets. `kubectl drain`
  also needs `--force`.
- **Nodes are fake by default.** A virtual cluster shows only the host nodes
  where it runs pods, with fake addresses and OS, so a DaemonSet covers only
  those nodes. With `sync.fromHost.nodes.enabled` it sees real host nodes (all
  or a labelled subset) with their real labels, and a DaemonSet can choose
  hosts with an ordinary `nodeSelector`. `sync.fromHost.nodes.selector.labels`
  is a different setting: it pins every pod of the virtual cluster to those
  nodes, and pods that cannot run there stay Pending. Experiment D tested
  both (§9).
- **DNS** is a CoreDNS inside the virtual cluster, labelled
  `k8s-app=vcluster-kube-dns`, listening on port **1053** behind a Service on
  53. The usual "allow kube-dns on 53" egress rule fails without an error.
- **The API server** is the vCluster pod on the host (`app=vcluster`,
  `release=<name>`, port 8443). No policy a tenant writes can select it,
  because every translated selector gains `managed-by`.
- **Storage classes** are invisible by default (`fromHost.storageClasses:
  auto`), although claims still bind to the host's default class.
- **Privileged pods.** hostNetwork, hostPID, privileged containers, and
  hostPath `/` are admitted by default and reach the real node, unless the
  host sets a Pod Security level for the virtual cluster.
- **ServiceAccount tokens** of tenant pods are stored as annotations on the
  host pods by default. `sync.toHost.pods.useSecretsForSATokens` moves them
  into Secrets.

## 5. Network policy across the boundary

Inside, Kix must use the standard NetworkPolicy renderer
(`plugins/netpol/standard.nix`). Cilium policies created inside are accepted
by the virtual API server only if their CRD is installed, and then are never
synced or enforced. The renderer's facts for a Cilium host are all false:
an ipBlock matched no pod, node, or Service address, even `0.0.0.0/0`. Only
addresses outside the cluster matched.

Three kinds of path need a rule written **on the host**:

- **The tenant's own API server.** Any workload that talks to the API (an
  operator, cert-manager, Flux) loses it under tenant default-deny egress.
- **Host into tenant**: the shared Gateway's Envoy, host monitoring scraping
  tenant pods.
- **Tenant to host**: replicated host Services such as a shared object store.

A plain host NetworkPolicy that selects tenant pods makes those pods
egress-isolated, so an "allow" becomes a default deny for the whole tenant.
The host rule must be a CiliumNetworkPolicy with
`enableDefaultDeny: { egress: false, ingress: false }`, or part of a host
default deny that the platform owns on purpose. Host rules select tenant pods
by the translated labels (`managed-by`, `vcluster.loft.sh/namespace`, and the
pod's own labels, which are kept).

The guarantee that tenants cannot open themselves to each other holds only
because Cilium's ipBlock ignores pod addresses. On a CNI where ipBlock
matches pods, a tenant ingress rule from `0.0.0.0/0` would add to vCluster's
isolation policy. A hard guarantee needs a host Cilium deny rule.

This is where Kix can add the most. The host definition knows the Gateway,
the replicated services, and the monitoring, and the inner definition knows
which workloads each path reaches. Kix can generate the host-side rules from
both, if the two definitions exchange that as data (doc 193).

## 6. What Kix must change

Found in experiment B, with the code that owns each decision.

1. **A `vcluster` flavor** (`kix/lib/flavors/vcluster.nix`) declaring the
   facts in §4. Compared with the kind flavor, which B used:
   - `cluster.provider = "vcluster"`. The host's provider is a separate fact.
   - `roles.cni` exclusive, provider taken from the host.
   - `roles.dns` exclusive, with the DNS peer on port 1053 and the
     `vcluster-kube-dns` label.
   - `roles.storageClasses` as imports of the host's class names. These must
     fail fast with advice to turn on `sync.fromHost.storageClasses`. Today
     the kind flavor's import of `StorageClass/standard` waits out the whole
     `--timeout` and fails the deploy after every workload is running.
   - `capabilities.daemonSets = false`, `privilegedContainers = false`, and
     `managedControlPlane = true`.
   - The network policy enforcer bound to the standard renderer, refused
     unless the definition states that NetworkPolicy sync is on. vCluster's
     default leaves sync off, so Kix's policies would be stored and never
     enforced.
   - The API server peer for egress rules, which inside a virtual cluster can
     only be allowed from the host (§5).
   - No containerd settings.
2. **Services that vCluster recreates.** vCluster allocates a ClusterIP in
   the virtual API server, creates the host Service with a different one,
   then deletes and recreates the virtual Service with the host's address.
   The new object has no `kix.run/*` annotations and only vCluster's field
   manager. Until a second deploy, `kix status` reports those Services as
   missing and `kix plan` reports them as changed, and the deploy itself
   reports them ready before they are replaced. This is a general concept Kix
   lacks: an object that another controller deletes and recreates under the
   same name. The fix belongs in how ownership is read
   (`cli/kix/src/cluster/inventory.rs`, `observe.rs`), not in a vCluster
   special case. An alternative that avoids it: have the vCluster package set
   the virtual API server's Service range to the host's, if vCluster supports
   that. This is untested.
3. **Deploying the vCluster chart.** The chart renders through
   `kix.helmChart` after three changes: a named root Service, `run-as-root`
   in `meta.unsafe`, and a label on the headless Service. The deploy fails.
   Kix's chart ordering holds a Service back until the workload it selects is
   ready, but the vCluster process exits when its own Service is missing.
   `extraEdges` can only add edges, so reversing this one makes a cycle, and
   the cycle fails as a bare "infinite recursion" (housekeeping entry
   `2026-12-15-helm-extra-edges-cycle-is-infinite-recursion.md`). Two general
   fixes: let a chart drop an inferred edge, or stop holding a ClusterIP
   Service behind its workload, since a Service without ready pods harms
   nothing.
4. **Data on deletion.** Deleting or replacing the vCluster Service makes the
   garbage collector delete every tenant claim within seconds (§8.2), and
   Kix's `holdsData` rule sees no data in a Service. The package sets
   `setOwner = false` so the Service stops being the owner (§8.3).

## 7. The vCluster package on the host

A package `vcluster` with one instance per virtual cluster. Rendering the
upstream chart is the quickest start (`kix.helmChart`, after fix 3 in §6). A
native package is worth it later, because the chart makes cluster-scoped
RBAC and most of the options below are security decisions. Either way the
package owns these settings and does not leave them to chart values:

| Setting | Why the package owns it |
|---|---|
| Image | Pin the open-source image. Refuse fields that need the Free tier or a paid tier. |
| `sync.toHost.networkPolicies.enabled = true` | Without it, Kix's policies inside are never enforced. |
| `policies.networkPolicy.enabled = true` | Isolation between virtual clusters. Each path that crosses it needs a host rule (§5). |
| `policies.podSecurityStandard` | Default `restricted` or `baseline`. A tenant with cluster-admin is otherwise root on the node. |
| `sync.toHost.pods.useSecretsForSATokens = true` | Keeps tenant tokens out of host pod annotations. |
| `sync.fromHost.storageClasses.enabled = true` | Lets the inner definition name a class. The flavor checks it. |
| Gateway sync and `replicateServices` | Generated from what the host offers the inner definition (doc 193). |
| `exportKubeConfig` | An endpoint the deploying machine can reach, and the Secret the inner deploy reads (doc 193). |
| Resource quota and limit range | Budgets per environment, which the tenant cannot loosen from inside. |
| `experimental.syncSettings.setOwner = false` | With the default `true`, deleting or replacing the Service deletes every tenant claim (§8.2). |

Its `out` is a deploy target: the API endpoint, the kubeconfig Secret
reference, the CA, and the facts the inner flavor needs. Doc 193 develops
that.

## 8. Failure modes (experiment C)

A two-instance CloudNativePG cluster inside a virtual cluster, on one kind
worker (pod traffic between kind nodes was blocked in the test sandbox, which
does not bear on either test).

### 8.1 Control plane outage

With the vCluster StatefulSet scaled to 0:

- Both Postgres pods kept running and serving queries, writes included. The
  CloudNativePG operator crash-looped, because its health checks call the
  virtual API.
- Deleting the primary pod during the outage left **no primary and no writes
  for 11.5 minutes**, until the end of the test. Nothing recreated the pod
  and nothing failed over. The replica kept serving reads.
- After scaling back up, the virtual API answered in 9 s. Failover started
  only about 5.5 minutes later, when the operator's restart timer from the
  outage ran out. The cluster was healthy after 5 min 56 s, with no data lost
  and the same `kube-system` UID.
- After six minutes down, nothing was evicted. On restart the syncer removed
  only the virtual copy of the pod deleted on the host, which is what started
  the failover.

So running workloads survive a control plane outage, but every repair an
operator makes stops with it, and recovery lags the control plane by the
operator's own back-off. A database inside a virtual cluster is as highly
available as that virtual cluster's control plane, which on the open-source
tier is one pod.

### 8.2 Deleting a virtual cluster

- Every synced pod and claim on the host has one owner, the vCluster
  Service (`setOwner: true` is the default). The control plane's own claim
  has none. The inner CloudNativePG `Cluster` has no finalizers.
- `helm uninstall` deleted the Service, and **within 20 s the garbage
  collector deleted every tenant pod and claim**, with no warning.
  - With a `Delete` reclaim policy (kind's default class), the Postgres
    volumes and their data on the node were destroyed.
  - With `Retain`, the volumes and data stayed, detached from any claim.
  - The control plane's own volume survived both.
- Re-creating the virtual cluster under the same name brought back its old
  state, with the same `kube-system` UID and the `Cluster` object. The syncer
  then deleted the inner claims, and CloudNativePG reported "Cluster is
  unrecoverable and needs manual intervention". The kept volumes were not
  reattached.
- Deleting the host namespace removed the `Delete` volumes and left the
  `Retain` ones with their data.

### 8.3 What follows for Kix

- **The vCluster Service is where tenant data is lost.** Deleting it, or
  replacing it, deletes every tenant claim. Kix replaces an object (deletes
  and recreates it) when a field it marks as fixed changes, so a change to
  the Service's type or cluster IP in the host definition would wipe every
  tenant. Kix decides `holdsData` for a Service from its shape, and a
  Service holds nothing by that rule.
- The package should set `experimental.syncSettings.setOwner = false`, so
  deleting or replacing the Service leaves tenant objects alone. Then the
  data sits where Kix already looks for it: the StatefulSet's claim for the
  control plane, and the tenant claims, which Kix does not manage but which
  survive. Whether vCluster then cleans up correctly on a deliberate delete
  is untested.
- Synced claims for production data should use a `Retain` class. The host
  definition can require it of the classes it grants (doc 193 §5.1).
- Removing a `vcluster` instance must stop at a refusal that says the
  tenants' databases go with it (doc 193 §5.6).
- A re-created virtual cluster with the old name does not get its data back
  by itself. Restoring needs a planned path (Velero or the database's own
  backups), not a reinstall.

## 9. Where workloads should live

- **Operators run inside each virtual cluster.** They are ordinary packages
  in the inner definition, they work on the open-source tier, and each
  environment keeps its own CRD versions. Running CloudNativePG once on the
  host would need custom resource sync (Free tier), and its Secrets and
  Services would have to be mapped back into each virtual cluster by hand.
  The cost is one operator per environment for each of CloudNativePG,
  ClickHouse, and External Secrets, and that many to upgrade.
- **Node agents run on the host**, as host DaemonSets. Datadog, Falco, and
  node exporters see the translated pod names. Dashboards can map them back
  through `vcluster.loft.sh/object-name` and `object-namespace`.
- **Privileged and host-network workloads on chosen hosts.** Experiment D
  ran a privileged hostNetwork DaemonSet from inside a virtual cluster on two
  labelled, tainted "edge" nodes out of four:
  - With all host nodes synced (`sync.fromHost.nodes` with `selector.all`),
    the tenant sees the real nodes, labels, and taints. A DaemonSet with a
    `nodeSelector` and a toleration ran exactly one pod on each edge node and
    none elsewhere.
  - Taints do not reserve the nodes. Pods that only added the toleration
    landed on edge nodes 4 times in 6.
  - vCluster sets the Pod Security level once for the whole virtual cluster,
    and reverts a tenant's relabel of a namespace. At `baseline` the
    DaemonSet is refused. At `privileged` it runs, and so does any tenant
    pod: a hostPID pod in `default` on a general node read the node's
    `/etc/kubernetes/pki`.
  - **A host `ValidatingAdmissionPolicy` narrows it per workload.** Host pods
    are created by the vCluster's own ServiceAccount
    (`system:serviceaccount:<ns>:<name>`), so a policy bound to the host
    namespace applies to them. With the virtual cluster at `privileged`, the
    policy allowed privileged pods only from one virtual namespace
    (`vcluster.loft.sh/namespace`), with one label, pinned to edge nodes. The
    allowed DaemonSet ran. These were refused: a privileged pod in another
    namespace, one without the edge pin, one that set
    `vcluster.loft.sh/namespace` itself, and a privileged ephemeral container
    from `kubectl debug`. Ordinary pods were unaffected.
  - The tenant sees a refusal late. The virtual pod is created, stays
    Pending, and carries a `SyncError` event with the policy's message. The
    DaemonSet shows no `FailedCreate`.
  - Two environments with host-network pods on the same port collide. With
    the port declared, the second stays Pending ("didn't have free ports").
    Without it, it crash-loops on `bind: Address already in use`. Neither
    says another tenant holds the port.

  So a privileged node agent can run from inside a virtual cluster, on chosen
  hosts only, if the host writes the admission policy. Kix can generate that
  policy from the grant in the host definition (doc 193 §5.1), and can refuse
  two grants of the same host port on the same nodes at build time, which
  vCluster cannot. Reserving the edge nodes against ordinary tenant pods
  needs the same policy to refuse any pod pinned to or tolerating the edge
  taint unless the grant allows it. The alternative stays open: run such
  workloads in host namespaces that Kix owns, offered to the inner
  definition as a service. vCluster's "private nodes" take the machines out
  of the host cluster altogether, so they do not help here.
- **Production can run inside.** On the open-source tier the default control
  plane is one pod on SQLite, and §8.1 showed a database with no primary for
  as long as it was down and about six minutes after. Three control-plane
  replicas on three deployed etcd replicas are also open source and recover
  from a lost pod in seconds (§11 G), so production can run in a virtual
  cluster at three times the control plane's cost.

## 10. Alternatives

| Option | Fits when |
|---|---|
| vCluster on shared nodes | Tenants need cluster-admin, their own CRDs, and their own Flux. Cheapest tool that gives this. |
| vCluster private nodes | Hard isolation is required. In practice a separate cluster per environment, with no shared Gateway or host services. |
| Capsule, or plain namespaces with Kix's network policy | Tenants do not need cluster-admin or their own CRDs. One API server, Cilium policies work unchanged, nothing new to upgrade. |
| Kamaji | Tenants get their own worker machines. Too heavy for one bare-metal cluster. |

If cluster-admin and a tenant's own Flux are firm requirements, vCluster is
the right tool for test and staging. For production, §8.1 argues for host
namespaces unless the control plane can survive a node failure.

## 11. Follow-up experiments (E, F, G)

Three more runs on kind with vCluster 0.38.0 answered four of the open
questions. Decisions: build on 0.38, the open-source tier only, and a native
package rather than the chart.

**E: owner references.** `experimental.syncSettings.setOwner = false` needs
no licence. With the default (`true`), deleting only the vCluster Service
made the garbage collector delete every synced host object within 3 s:
pods, claims and their volumes, Services, ConfigMaps, Secrets, and the
vCluster's own kubeconfig and certificate Secrets. The syncer then deleted
the same objects inside. With `false`:

- deleting the Service, or the StatefulSet and both Services, left every
  tenant object in place and running; Postgres accepted a write with no
  control plane;
- re-creating the vCluster under the same name with the same data claim
  adopted everything, with no restart and no loss;
- losing the data claim `data-<name>-0` while tenant objects remain is the
  new danger: a fresh install under the same name deleted the tenant's
  claims, Services, ConfigMaps and Secrets within about 5 s ("delete host
  ..., because virtual object was deleted");
- neither `vcluster delete` nor `helm uninstall` removes tenant objects. A
  deliberate delete selects them by `vcluster.loft.sh/managed-by=<name>`,
  `vcluster.loft.sh/belongs-to=<name>`, `vcluster-name=<name>` and
  `release=<name>`, or deletes the namespace. Volumes carry no label.

**F: recreated Services.** vCluster has a request filter
(`pkg/server/filters/service.go`) that creates the host Service first and
stores the virtual one with the host's ClusterIP. It catches only a POST
create. Server-side apply of a new object is a PATCH, so it skips the
filter, the two API servers allocate different IPs, and the syncer deletes
and recreates the virtual Service (`syncer.go` 94-108, 249-272). No
open-source setting changes this; equal Service CIDRs do not help (vCluster
already uses the host's range); an explicit `spec.clusterIP` makes it worse.
Headless and ExternalName Services are not recreated. The UID and the
client's field manager do not survive, and after a Kix deploy the
annotations were gone too (Kix 0.16.0, vCluster 0.38.1).

Four orders of steps, each followed by a server-side apply that changes the
port of a named port, on kind inside a virtual cluster:

| Steps for an absent Service | Owners after the first deploy | A later change of the port |
|---|---|---|
| Apply | `vcluster` (`Update`) | Refused: `spec.ports[1].name: Duplicate value` |
| POST, then apply | `vcluster` (`Update`) and Kix | Refused the same way |
| POST, empty `managedFields`, then apply | `before-first-apply` (`Update`) and Kix | Refused the same way |
| POST, rewrite the create's entry as Kix's `Apply` entry, then apply | Kix only | Accepted |

A create records an `Update` entry that owns every field it set, and an
apply shares those fields instead of taking them. The port list is keyed by
port number, so the old port stays while that entry owns it. The last row
also behaves the same on a cluster without vCluster, and Kix does that
(`cli/README.md`, "New Services").

**G: control plane availability.** Without a licence, the backing store is
embedded SQLite or etcd that the chart deploys; embedded etcd and an
external database are refused. Three control-plane replicas on three
deployed etcd replicas came up in 45 s. The control plane is then stateless
(the claims belong to etcd). Every replica serves the API; the syncer elects
a leader through a host Lease. Measured:

| Fault | Tenant pod recreated after |
|---|---|
| Syncer leader pod deleted | 4.4 s |
| Syncer leader frozen | 59 s (lease expiry) |
| Etcd leader pod deleted | 1 s |
| Etcd leader frozen, one etcd Service address | 61.5 s, API failing throughout |
| Same, `--etcd-servers` listing the three pods | 37.8 s |

The chart sets no required anti-affinity and no etcd disruption budget.
Cost per virtual cluster: about 660m CPU and 1.2 GiB requested and 3 × 5Gi
of storage, three times the single replica. A single replica restarts in
8 to 14 s on either store.

## 12. Open questions

1. **Recreated Services.** Answered (§11 F): Kix creates an absent Service
   that needs a ClusterIP with POST, takes over the create's fields, then
   applies it.
2. **Two writers.** A tenant's Flux with cluster-admin can delete Kix's
   objects, its Activation records, or its CRDs. Do we split by namespace and
   detect overlap in `kix drift`, or give Flux a namespace-scoped account?
3. **Version line.** Decided: 0.38.
4. **Production placement.** Answered (§11 G): a virtual cluster on three
   deployed etcd replicas is open source and fails over in seconds. The
   package maps availability `none` to one replica on SQLite and every
   higher level to three replicas on three etcd replicas.
5. **Hostnames on the shared Gateway.** Nothing stops two tenants from
   claiming one hostname. The host side should refuse it at build time,
   which it can only do if it sees every inner definition's routes
   (doc 193).
6. **`setOwner = false`.** Answered (§11 E): the package sets it.
