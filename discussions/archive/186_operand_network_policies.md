# 186: Network policies for pods an operator creates

**Status:** Implemented (kix#491, 2026-12-05)
**Related:** `../181_network_policy_on_managed_clouds.md`, `../131_fact_kinds_and_operand_attribution.md`

## The problem

Check 12 (`validation.networkPolicySelectsPods` in `kix/lib/eval/validate.nix`)
requires a network policy's pod selector to match a pod template in the
build. A policy over pods that an operator creates at run time has no
template to match. Until now such a policy carried the label
`kix.run/derived: "true"`, and check 12 skipped every policy with that label.

Three things were wrong with that.

1. Any package could set the label, by `labels`, by `extra.metadata.labels`,
   or by calling `kix.operandPolicy`, which set it for any selector. A typo in
   a selector then passed with no review.
2. Check 12 read only the standard `NetworkPolicy` kind. On a cluster that
   enforces with Cilium every policy is a `CiliumNetworkPolicy`, so the check
   ran on none of them. The label mattered only on GKE and EKS.
3. Services and PodDisruptionBudgets already had a better answer. They name
   the resource whose controller creates the pods with
   `kix.run/operand-of = "<group>/<Kind>/<name>"`, and validation requires
   that resource to be in the build.

## The model

Check 12 decides by where Kix built the policy.

| Where the policy was built | Check 12 |
|---|---|
| By a hook: a workload interceptor, an instance processor, or a cluster processor. The netpol plugin's policies, default deny, scrape, and platform intents all arrive this way. | Skipped |
| Inside a package's build, which includes `kix.operandPolicy`, `kix.expose`, and a policy a package writes itself | Checked |
| In the cluster definition (`namespaces.<ns>.networkPolicies`) | Checked |

`eval/cluster.nix` already holds the two lists (`_hookResources` on each
instance and `clusterHookResources`). It passes `crossResourceFailures` a
list `hookBuilt`, aligned with the manifests, that is true for a resource in
those lists that no package holds as a part. A package has no public way to
put a resource there (but see Limits).

A checked policy passes when one of these holds:

- its selector is empty (it selects every pod in the namespace);
- its selector matches a pod template or a ServiceRef selector in its
  namespace;
- its `kix.run/operand-of` names a resource that is in the build: in its own
  namespace as `<group>/<Kind>/<name>`, or in another namespace as
  `<group>/<Kind>/<namespace>/<name>`. This is the same code path Services
  and PodDisruptionBudgets use (`operandTarget`, `operandStatus`,
  `operandFailure`).

Check 12 now reads `CiliumNetworkPolicy` too, through `spec.endpointSelector`
and each entry of `specs`. Cilium accepts a source in front of a label key, so
the check removes `k8s:` and `any:`. A selector that names a label Cilium
sets itself (another source such as `reserved:health`,
`io.kubernetes.pod.namespace`, or `io.cilium.k8s.*`) cannot be compared with a
pod template and is not checked. `CiliumClusterwideNetworkPolicy` has no
namespace and stays outside the check.

## The label `kix.run/derived`

Nothing else read it: no rule, no scorecard check, and nothing in `cli/`. It
is removed from every policy Kix writes. `kix.keys.derived` stays in the
library only to refuse a read with `[K7220]`. `kix.run/policy-type` stays. There is no refusal for a
package that still writes the label as plain text, because the label now
means nothing.

## API change: `kix.operandPolicy` takes `operandOf`

```nix
kix.operandPolicy {
  inherit scope;
  name = "${name}-operand-egress";
  operandOf = self.cluster;
  selector = operandSelector;
  egress = [ ... ];
}
```

`operandOf` is required and takes one of three values.

- A resource, such as `self.cluster`. Kix reads its group, kind, and name.
- The text `"<group>/<Kind>/<name>"`, the form a Service's annotation uses,
  or `"<group>/<Kind>/<namespace>/<name>"` for a resource in another
  namespace. A package uses it where reading the resource would be a cycle,
  or where the resource belongs to a dependency. Given a resource in another
  namespace, Kix writes the four-part form, so a resource of the same name in
  the policy's namespace cannot stand in for it.
- `null`. This says the pods have a pod template or a ServiceRef in the
  build, and check 12 then holds the selector to it. About fifteen callers
  use `kix.operandPolicy` only because it drops the rules of a direction the
  cluster does not enforce, over pods of a Deployment in the build.

A call without the argument fails with `[K3334]`.

Kix writes the annotation without string context. With context the policy
would wait for the operand's resource to be ready, and the operand's pods
can need the policy to become ready.

The rule: name the resource that causes the pods, or, when the true parent
is not in the build, the nearest resource that stands for it. Three kinds of
resource are named in practice:

- the custom resource the package builds (a CNPG `Cluster`, an `SGCluster`,
  a `Prometheus`);
- the operator's own Deployment, when the operator creates pods in its own
  namespace for resources elsewhere (Tailscale proxies, ARC listeners, the
  pods CDI's operator runs, Velero's data path pods);
- the consumer's resource, passed through a builder on `out`. The three CDI
  builders (`mkImporterPolicy`, `mkUploadServerPolicy`, `mkClonerPolicy`) now
  take `operandOf` and hand it on, with their own name as `caller` so a
  refusal names the builder the user called. The cloner names the target
  DataVolume in the four-part form.

The nearest-resource cases are marked in the code: stackgres-cluster's
`dbOpsEgress` and `backupJobEgress` name the SGCluster for pods of SGDbOps and
SGBackup resources created at run time, and velero's `dataPathEgress` names
its Deployment for pods of Backup, Restore, and repository resources.

`kix.expose` copies the Service's `kix.run/operand-of` to the policy that
admits the ingress controller or the gateway, and the Tailscale package's
`mkBackendPolicy` does the same. The policy selects the Service's pods, so
the same resource stands for them.

## The ACME HTTP-01 solver policy

`kix.expose` writes a policy for cert-manager's solver pods when the route is
an Ingress with TLS and the issuer publishes `out.http01SolverSelector`.
cert-manager creates those pods per challenge.

What the build holds in that case:

- The Ingress. `kix.expose` builds it in the same call, in the policy's
  namespace, with the `cert-manager.io/cluster-issuer` annotation.
- Sometimes a ClusterIssuer. It is cluster-scoped, and with an issuer that is
  a `kix.mkImport` it is not in the build at all.
- No Certificate. cert-manager creates it from the Ingress at run time.

| Option | Cost |
|---|---|
| A. Name the ClusterIssuer | Fails for an imported issuer. Needs `operand-of` to reach a cluster-scoped resource. The issuer does not cause the pods: an issuer with no Ingress starts none. |
| B. Build the policy in the netpol plugin, so it is skipped by provenance | The plugin sees sealed resources only. It would have to recover the issuer's selector and the controller's selector from the Ingress, which today come from the package's dependencies. A large move for one policy. |
| C. Name the Ingress | `operand-of` must accept an Ingress. |
| D. Have `kix.expose` build a Certificate and name it | Changes what every TLS Ingress deploys, and an imported issuer has no `mkCertificate`. |

**Chosen: C.** The Ingress is the object in the build that makes cert-manager
start the pods, and it is always present when the policy is. `operand-of`
accepted a built-in workload or a custom resource. It now also accepts
`networking.k8s.io/Ingress`. The rule behind the kind list is "a resource a
controller turns into pods", and an Ingress is one in more cases than ACME:
the Tailscale operator runs a proxy StatefulSet for each Ingress of its
class. A ConfigMap or a `NetworkPolicy` is still refused (`[K9077]`). A
network policy kind that is a custom resource (`cilium.io`
`CiliumNetworkPolicy` and `CiliumClusterwideNetworkPolicy`, a fixed list
compared by group and kind) is refused with `[K7410]`: before, a
`CiliumNetworkPolicy` could name itself and skip the check. A four-part name
whose namespace is empty or `cluster-scoped` is malformed, so the annotation
cannot name a cluster-scoped resource.

## Change records

| Record | Kind | Id | Why |
|---|---|---|---|
| `operand-policy-names-resource.md` | `error` | `K3334` | A third-party package that calls `kix.operandPolicy` (or a CDI policy builder) fails until it passes `operandOf`. |
| `network-policy-check-reads-package-policies.md` | `error` | `K7410` | A cluster that built before can fail check 12: a `CiliumNetworkPolicy` whose selector matches nothing, or a policy that carried the label. The failure prints the id, also when `kix.run/operand-of` names no resource in the build. |
| `derived-key-removed.md` | `error` | `K7220` | A package that reads `kix.keys.derived` fails with the id. |
| `derived-label-removed.md` | `silent` | none | The label leaves every generated policy. Nothing fails for a user who selects policies by the label. |

The first deploy after the upgrade applies every generated policy once,
because its labels changed.

## Packages touched

Every caller gets `operandOf`:

- stable: cnpg-cluster, victoria-metrics-agent, victoria-metrics-alert,
  victoria-metrics-cluster;
- experimental: alertmanager, arc, arc-runner-set, cdi, cert-manager,
  clickhouse-cluster, clickhouse-keeper, cnpg-barman-cloud, cnpg-pooler,
  db-operator-instance, envoy-gateway, envoy-gateway-controller, keycloak,
  kubevirt, prometheus, rabbitmq-cluster, stackgres-cluster, tailscale,
  tempo, velero, volsync.

cilium and tailscale also stop writing the label. `clusters/test-virtualization.nix`
and `clusters/test-cdi-upgrade.nix` pass `operandOf` to the CDI builders.

## Limits

- A package can still reach the hook lists by writing the internal attribute
  `_injectedResources` on a workload it built. That is writing a private
  attribute of a sealed resource, which is a different act from setting a
  documented label.
- When `operand-of` names a resource that is in the build, check 12 does not
  compare the selector with anything. Services and PodDisruptionBudgets have
  the same limit. An operator package can publish its operands' labels
  (`out.operandSelectors`), and the netpol plugin reads them, but validation
  does not.
