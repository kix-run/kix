# 193: Clusters as dependencies

**Status:** RFC/Draft.
**Related:** `192_virtual_clusters.md` (the experiments behind this), `156_cross_org_interface_boundary.md` (consumer grants and interface files, built), `129_scaling_axes_fleet_and_linking.md` §4, §6, §8 (cross-cluster exports, what Kix refuses), `132_di_visibility_first_principles.md` (what resolution may reach), `139_external_inputs_and_resolutions.md` (values only known at deploy)

## 1. Problem

Kix already orders a workload after what it needs. A CloudNativePG `Cluster`
needs the CloudNativePG operator: `cnpg-cluster` has a `cnpgOperator`
dependency, reads the operator's CRD handle from it, and each custom resource
records the operator as `controller:<hash>` in `kix.run/depends-on`. Kix
creates the resource after the operator is ready and deletes it before the
operator goes.

We want the same for clusters. A service runs in a virtual cluster. The
virtual cluster is an instance on a host cluster. So the service needs the
virtual cluster, and the virtual cluster needs the host. Kix should:

- create the virtual cluster before deploying into it,
- refuse to delete it while something still runs inside, or at least say
  what the delete takes with it,
- carry facts down: which storage classes, Gateway, host services, and
  policies the host offers inside,
- carry needs up: which routes, host services, and host-side network rules
  the inside needs, and
- fail at build time when the two disagree.

The first case is a virtual cluster (doc 192). The same shape fits a cluster
that Cluster API or a cloud provider creates, but this doc designs for the
nested case first.

## 2. Why nested clusters are a separate case from peers

Doc 129 §8 refuses federated evaluation, where one evaluation covers several
clusters, because it "couples failure domains and release cadences". That
holds for peers such as two regions. A virtual cluster differs in two ways.
It already shares the host's failure domain, since it dies when the host or
its namespace does. And the host creates it, the way an operator creates the
objects behind a custom resource.

It still has its own release cadence. Test and production for one tenant,
and every other tenant, want separate deploys. An evaluation error in one
must not block the others, and a library change must not re-plan production
because test changed. So nesting excuses the ordering and the data exchange.
It does not excuse one evaluation and one deploy for everything.

## 3. What a Nix reference does today

`buildCluster` returns its `instances`, so one definition can import another
and read an instance's `out`. We tried it (2026-12-15): a probe definition
read `host.instances.hello.web.out.name` from `example-hello`. It built, and
the result held `example-hello`'s Deployment, ConfigMap, Service, and
Namespace for `web`, which a deploy of the probe would have created in the
probe's own cluster. A value read from `out` carries its resources as
dependencies. That is how Kix orders things inside one cluster, and it is
wrong across clusters (housekeeping entry
`2026-12-15-reading-another-definitions-out-copies-its-objects.md`).

So anything that crosses a cluster boundary must cross as plain data, with
no resources attached. Doc 156's interface file already does that.

## 4. What exists: consumers and interface files

Doc 156 built a platform and consumer split for two Kix clusters on one
Kubernetes cluster (`kix/lib/eval/consumers.nix`, test clusters in
`clusters/test-consumers/`):

- The platform definition declares `consumers.<name>` with a grant:
  namespace patterns (with Pod Security level, quota, and a maximum count)
  and the services the consumer may use.
- The platform build writes one JSON interface file per consumer: facts
  about the cluster, the granted namespaces, and each granted service's
  `out` (name, FQDN, ports, selector).
- The consumer loads it with `kix.interface { file; importNamespace; }`.
  Granted services become imports with no resources. The consumer's
  namespaces get the grant's labels, Pod Security level, and quota, and
  resources outside the grant are refused.
- The platform generates ingress policies for the granted services. Both
  Activation records store the interface file's hash, so `kix status` can
  tell whether a consumer was built against the current platform.

A virtual cluster is a consumer whose grant is a whole cluster. Most of the
design is extending this mechanism.

## 5. Proposal: a virtual cluster is a consumer with a target

### 5.1 On the host

The host definition has one `vcluster` instance per environment and grants
each a consumer:

```nix
instances.env-test.vcluster = {
  package = packages.experimental.vcluster;
  config.podSecurity = "baseline";
};

consumers.env-test = {
  cluster = ref.env-test.vcluster;        # the grant is this virtual cluster
  services = [ "objects/garage" ];        # host services offered inside
  gateways = [ "gateway/public" ];        # host Gateways routes may attach to
  privileged."edge-agents/agent" = {      # one workload may run privileged,
    nodes."node-role.example/edge" = "true";  # only on these hosts,
    hostPorts = [ 5060 ];                 # and holds these host ports
  };
};
```

From that grant the host build does what only the host can do:

- the vCluster settings that cross the boundary: `replicateServices` for
  each granted service, Gateway sync for each granted Gateway, StorageClass
  sync, and NetworkPolicy sync;
- the host-side network rules from doc 192 §5: the tenant's API server and
  DNS, each granted service, and the Gateway's proxies into the tenant. These
  are written as Cilium policies that add allows without isolating;
- a host `ValidatingAdmissionPolicy` for the privileged grants. It allows
  privileged pods only from the named virtual namespace and workload, pinned
  to the named nodes, and refuses every other privileged pod and any pod that
  tolerates the edge nodes' taint. Experiment D (doc 192 §9) showed vCluster
  creates host pods through a ServiceAccount the policy applies to. The host
  build also refuses two grants of the same host port on overlapping nodes;
- the interface file for `env-test`.

### 5.2 A cluster contract

Whatever creates a cluster publishes it through one contract,
`kix.contracts.experimental.cluster`, built with `mkContract` like
`kix.contracts.experimental.clickhouse`. That contract has two providers
behind one `out`, checked on both sides, and a cluster contract works the
same way.

| Field | Holds |
|---|---|
| `inClusterEndpoint` | The API server's address inside the host. The kubeconfig vCluster exports works only from inside the host. An endpoint the deploying machine can reach is a later, additive field. |
| `credentials` | A reference to the kubeconfig Secret on the host, through `credentialsField`. It names the Secret and holds no value. |
| `facts` | What the inner flavor needs: storage class names, Pod Security level, NetworkPolicy sync, the DNS and API server peers, the inner Kubernetes version and cluster domain. |

The contract has no CA and no ready field. vCluster creates its CA when it
first starts, so no build can know it, and the deploy reads it from the
kubeconfig Secret. Readiness is the same test as for any cluster: the deploy
connects or fails before it writes (§5.5).

The `vcluster` package is the first provider. A Cluster API cluster, a
Kamaji control plane, or a `kix.mkImport` of a cluster made elsewhere could
follow, and the grant would not change if the host swapped one for another.

The readers are Kix's own machinery. `consumers.<name>.cluster` checks its
dependency against the contract. The interface file copies the contract's
fields into its `target` (§5.3). A later convenience lets the deploy use
them to find the inner cluster with no context (§5.5).

### 5.3 The interface file gains a target

The interface file is the contract's form on the other side of the
boundary. For a virtual cluster consumer it carries, in addition to today's
fields (version 3 of the format):

- **target**: the host Kix cluster's name and Kubernetes UID, the vCluster
  instance's namespace and name, and the contract's `inClusterEndpoint` and
  `credentials` reference. It carries no credential and no CA.
- **flavor facts**: the contract's `facts`, which `kix.interface` turns into
  the `vcluster` flavor from doc 192 §6.
- **services** as today, with the name each has inside the virtual cluster.

### 5.4 Inside

```nix
kix.buildCluster {
  name = "env-test";
  modules = [
    (kix.interface { file = ./kix-interface/env-test.json; })
    {
      instances.app.api = {
        package = packages.api;
        deps.objectStore = ref.interface.objects.garage;   # spelling open
      };
    }
  ];
}
```

`kix.interface` applies the `vcluster` flavor and records the target. The
inner definition never imports the host's source, so it builds alone, on
its own cadence, and a broken host build does not stop it.

### 5.5 Deploy: the existing `--context`

`kix deploy env-test --context <ctx>` deploys into the virtual cluster with
the kubeconfig vCluster exports, as for any cluster. Nothing new is needed
for the ordering. The virtual cluster's API server exists only once the host
has deployed the `vcluster` instance, so a deploy that connects has its
dependency met, and one that cannot connect fails before it writes. Binding
(`cluster.kubernetes.uid`, set from the virtual cluster's own `kube-system`
UID) proves the context is the right virtual cluster. The interface file
carries the host's UID too, so `kix status` can show which host a virtual
cluster belongs to.

A later convenience, not needed for the design: `kix deploy env-test` with no
context, where Kix connects to the host, reads the `credentials` Secret the
contract names, and deploys with it. Flux, Argo CD, Crossplane, and Cluster
API all reach a cluster they created this way. It is the one cluster-specific
piece of CLI logic in this doc, so it waits until a user asks for it.

### 5.6 Delete: the existing `holdsData` refusal

Deleting a virtual cluster deletes its tenants' data: with vCluster's
default settings the garbage collector removed every tenant claim within 20
seconds of the vCluster Service going (doc 192 §8.2). With the package's
`setOwner = false`, the Service no longer owns the tenant objects, and the
data that remains Kix's concern is the StatefulSet's claim. Kix already
refuses to delete an object that holds data unless the deploy accepts it,
and it counts a StatefulSet with claim templates as holding data, so
removing the instance stops at that refusal with no new code. The refusal
should say that the environment's databases are inside.

A later refinement: before deleting, read the virtual cluster through the
contract's `credentials` and name the inner Kix cluster still deployed
there, so the user knows to run `kix gc` inside first, with each operator
still running to handle its finalizers. Crossplane's `Usage` is the prior
art.

### 5.7 Needs going up

The host must know some things only the inside knows:

- the hostnames each inner route claims, so two tenants cannot claim one;
- which inner workloads the Gateway reaches, to write the host rule for
  that path;
- which inner workloads host monitoring scrapes.

The inner build writes a second data file, the **usage file**: its routes,
the services it exposes to the host, and the granted services it actually
uses. Doc 156 already names consumer usage files for contract tests. The
host build reads each consumer's usage file and refuses conflicts, such as a
hostname claimed twice or a route to a Gateway the grant does not include.

Both files are build outputs that the repository keeps, like a lock file:
the host writes each interface file, and each inner cluster writes its usage
file. Neither build evaluates the other's source, so there is no evaluation
cycle. The check is that each committed file matches what its build writes,
which CI can run for every cluster in the repository.

### 5.8 Demand: when the inside needs something the host must run

The postgres analogy goes further than the proposal above. Inside one
cluster, a `cnpg-cluster` with no operator wired gets one from
auto-instantiation. Should an inner definition that needs a host service
make the host offer it?

Not automatically. The grant is the platform team's decision about what a
tenant may reach, so a tenant's code must not widen it. When an inner
dependency can only be met by the host (a granted service, or a workload the
`vcluster` flavor refuses, such as one needing host networking), the inner
build fails with the exact grant to add, for example
`consumers.env-test.services = [ "voice/sip-edge" ]`. Operators that can run
inside are auto-instantiated inside as they are today.

## 6. Options considered

| Option | What it is | Cost |
|---|---|---|
| **A. Separate definitions linked by data files** (proposed) | §5: the host grants and writes an interface file, and the inside writes a usage file. | Two files to keep current per environment. A check that cuts across clusters (hostname conflicts) runs on the host only. |
| B. The host builds each inner definition | The `vcluster` package takes the inner definition as an option and builds it as part of the host. | Every environment shares one evaluation and one plan, so test breaks production's build. It also needs the inner credential in the middle of one deploy. Worth keeping only as a check-only build that evaluates the host with every inner definition, for checks the files cannot carry. Doc 156 §6.1 calls this the integration build. |
| C. One definition with several targets | Instances carry a target, and the deploy cuts the graph per target. | Doc 129 §8's objections apply in full. One deploy cannot be atomic across two API servers, and rollback of one side mid-way has no defined result. Tenants' cadences become one. |
| Plain Nix import | §3. | Copies the other cluster's objects into this one. Refuse it. |

Prior art lands on A. Cluster API, Crossplane, Argo CD, Flux, and Sveltos
all treat the cluster as a resource that outputs a credential Secret and a
ready state, with the workloads as a separate reconciliation that targets it
by reference. None evaluates the inner definition in the same pass as the
outer one. Delete ordering is weak everywhere except Crossplane's `Usage`.

## 7. How much is new

The aim is no new concept for clusters. A cluster is a package instance that
publishes a contract, and everything else is machinery Kix already has.

| Piece | Machinery |
|---|---|
| `vcluster` package, one instance per environment | Existing: a package. |
| Cluster contract | Existing: `mkContract`. |
| `vcluster` flavor | Existing: a flavor file declaring roles and capabilities. |
| Grant, interface file, `kix.interface` | Existing (doc 156). Extended so a grant can name a cluster as well as namespaces. |
| Host-side network and admission policy from the grant | Existing pattern: consumers already generate ingress policy for granted services. |
| Ordering, host before inside | Existing: the inner API server exists only after the host deploy, and binding checks it is the right one (§5.5). |
| Refusing to delete a cluster that holds data | Existing: `holdsData` (§5.6). |
| Usage file going up | New, and general. Namespace consumers need it too, for example for two consumers claiming one hostname. |
| Refusing a plain Nix import of another definition's `out` | New, and general (§3). |
| Deploy with no context, and naming the inner cluster before a delete | New and cluster-specific. Deferred as conveniences (§5.5, §5.6). |

Network policy, tested on kind under Cilium default deny:

- The `vcluster` package allows its own traffic: tenant pods to their DNS
  server and API server, the API server to tenant pods (webhooks and the
  API proxy), and the DNS server to the node's resolver.
- vCluster's open-source tier copies only standard NetworkPolicy, not
  CiliumNetworkPolicy, so the `vcluster` flavor writes standard policies.
  Pod and namespace selectors, address blocks and named ports copy
  faithfully, and every copy stays within that virtual cluster's pods.
- A rule to DNS must name port 1053, the port of the synced DNS pod.
  Kix's standard DNS rule names 53, so the flavor changes it.
- No rule written inside can name a host pod. Calls to a granted host
  service and traffic from the host Gateway need a rule on the host, which
  the grant writes (step 2 below).
- A tenant can write an allow-all rule, and vCluster copies it. A tenant can
  widen only its own pods' traffic; traffic between two virtual clusters
  needs such a rule on both sides. The package documents this as a limit.
  A Cilium deny rule written by the package would close it, when tenants
  are not trusted.

The bugs doc 192 §6 lists (Services that vCluster recreates, chart ordering,
the StorageClass wait) are fixes to general mechanisms, not cluster logic.

Order of work:

1. The `vcluster` package and flavor, and the contract (doc 192).
2. Grants of a whole cluster in `kix/lib/eval/consumers.nix`, with the
   host-side policy, admission policy, and vCluster settings they generate,
   and a `target` in the interface file. Library work, testable with
   `kix check`. The grant takes the form of doc 194's consumer approval
   (194 §3.8): it yields the tenant instance's `approve.createdPods` and its
   Pod Security level, and the consumer cluster writes no `approve`.
3. The usage file and the host-side checks that read it.
4. The refusal of a plain Nix import across definitions.
5. The two conveniences in §5.5 and §5.6, if users ask.

## 8. Open questions

1. **Peers.** Does the same target mechanism serve a cluster that Cluster
   API or a cloud creates, where the host only holds the credential? The
   deploy side is the same. The flavor facts are not known until the cluster
   exists, so they would be a resolution in doc 139's sense.
2. **Fleet deploy.** Is `kix deploy host env-test` (deploy both, in order)
   worth a verb, or is a failed connection enough (§5.5)? Doc 129 §7
   sketches `kix fleet deploy`.
3. **Two writers.** A tenant's Flux with cluster-admin can delete Kix's
   objects and records inside (doc 192 §12). Does the usage file record which
   namespaces Kix owns inside, so the host can grant Flux only the rest?
4. **Credential custody.** The `vc-<name>` Secret holds a cluster-admin
   certificate. Should the host instead export a ServiceAccount token per
   deployer through `exportKubeConfig.additionalSecrets`, with a narrower
   role?
5. **Spelling.** How an inner instance names a granted service
   (`ref.interface...`, an alias, or auto-resolution through the grant), in
   line with doc 132's visibility rules.
