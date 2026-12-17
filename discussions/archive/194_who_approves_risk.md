# 194: Who approves a workload's risk

**Status:** Implemented (2026-12-15; kix#584, #586, #587, #588, #591, #593). What was left open is in `ROADMAP.md` § Open design questions, "Workload risk approvals, what doc 194 left open".
**Related:** `../115_pod_spec_hardening_pass.md`, `../127_compiler_target_model.md`, `../192_virtual_clusters.md`, `../193_clusters_as_dependencies.md`

## 1. Problem

Some workloads need more access to a node than an ordinary application. A
network plugin programs the node's kernel, a log agent reads the node's
files, and a security agent watches system calls. Kix has to let these run,
and the person who runs the cluster should know they do and agree to it.

Today the package decides. A package lists risks in `meta.unsafe` (five
names: `privileged`, `host-network`, `run-as-root`, `cluster-admin`,
`raw-pvc`; `kix/lib/unsafe.nix`) and the Pod Security level its namespace
needs in `meta.podSecurity`. Choosing the package approves both. The cluster
definition can withdraw a package's acceptances
(`honorPackageAcceptances = false`) or raise a scorecard rule's level, but it
never says yes to a risk.

Five things follow:

1. **Consent runs the wrong way.** A package author, often outside the
   organisation that runs the cluster, grants risk to that cluster. An
   upgrade that adds `cluster-admin` is approved silently.
2. **The vocabulary cannot say what a package does.** loki-logs holds only
   `run-as-root` yet claims a `privileged` namespace, because it mounts the
   node's `/var/log` and the five names have no word for that
   (`kix/packages/experimental/loki-logs/default.nix:53-58`). Linux
   capabilities, host ports, seccomp and AppArmor have no names either.
3. **Risk cannot follow an option.** Kix reads `meta` before any instance's
   options exist (`meta.peekPackageMeta`, `kix/lib/meta.nix:116`). Velero
   claims a privileged namespace with its node agent off; grafana claims root
   for an init container that is off by default; vcluster (PR #582) cannot
   offer privileged tenant pods at all.
4. **Most namespaces are not enforced.** A namespace no instance asks a level
   for gets no `pod-security.kubernetes.io/enforce` label, which on most
   clusters enforces nothing. Kix's build check (`eval/pod-security.nix`)
   sees only the pods Kix renders, and checks each against the namespace's
   level (`eval/cluster.nix:1200-1201`), so one privileged instance unchecks
   its neighbours.
5. **Three vocabularies are forming.** `meta.unsafe`, Pod Security levels, and
   doc 193's consumer grants (`privileged."edge-agents/agent"`, 193 §5.1)
   each describe the same thing.

The project is young, so breaking clusters is acceptable. The aim is the
model we will not need to replace.

## 2. Principles

1. **The cluster owner approves risk.** A package explains why it needs
   something; it never grants it.
2. **State each fact once.** What a pod does is in its spec. Kix reads it
   there and does not ask the package to repeat it.
3. **Use the Kubernetes specification's terms.** The Pod Security Standards
   name each control (`hostPath`, `hostNetwork`, `privileged`,
   `capabilities`, `runAsNonRoot`, ...). Kix uses those names.
4. **Enforce at the target's enforcement point.** Operators and vCluster
   create pods Kix never renders, so the cluster must enforce at runtime too.
5. **Safe by default.** Every namespace Kix owns is enforced, at the
   cluster's floor.

## 3. Proposal

### 3.1 Kix reads needs from the pods

For every pod a package renders, Kix reads the controls it breaks from the
spec: hostPath volumes (with their paths and whether they are read-only),
host network, PID and IPC, host ports, `privileged`, root, added
capabilities, and relaxed seccomp or AppArmor profiles. `eval/pod-security.nix`
already checks each of these. A need that depends on an option needs no code:
grafana's root init container renders only with `initChownData.enabled`
(`kix/packages/stable/grafana/default.nix:594-596`), so only then is it a need.

`meta.unsafe` and `meta.podSecurity` go. `meta` stays free of options.

### 3.2 The package writes reasons beside the workload

A reason sits on the workload, where `accept` reasons already sit
(`kix/packages/experimental/coredns/default.nix:470-475`):

```nix
agent = scope.mkDaemonSet {
  needs = {
    hostPath  = "reads pod logs under /var/log and keeps its read positions on the node";
    runAsRoot = "the kubelet writes logs as root, mode 0640";
  };
  spec = { ... };   # unchanged; Kix reads the paths and uid 0 from here
};
```

A reason is optional. A missing one is a package-review finding, and the
cluster's error prints "(no reason given)". Every package that holds a risk
today already explains it in a comment (loki-logs, velero, node-exporter);
this turns the comment into data, as `availability.reason` and
`accept.reason` did.

### 3.3 Pods the package does not render

An operator, or vCluster, creates pods at runtime. The package declares them
in `build`, which already sees the options:

```nix
tenantPods = scope.createdPods (lib.optionalAttrs (config.podSecurity == "privileged") {
  privileged = "tenant workloads, such as node agents, run privileged on host nodes";
});
```

"Whatever this creates may be privileged" is the widest approval in the
model, so the cluster approves it under its own name, `createdPods` (§3.4).
An operator's contract publishes the needs of the pods it creates for a
consumer, so the approval can name the consumer whose namespace they run in.

Some pods have no creator in the build at all: people start them by hand
with `kubectl`, or a controller outside the cluster definition does. Kix's
network policy check (K7410) then refuses a policy that selects them, because
no pod template matches its selector and `kix.run/operand-of` has no object
to name. The only way round it today is a stub workload that never runs,
kept so the selector has something to match.

Both checks are missing the same fact: which pods exist at runtime and what
labels they carry. So `scope.createdPods` also takes the labels of those
pods, and the network policy check matches a selector against them as it
does against a rendered template. One declaration then serves pod security
and network policy, for an operator's pods and for pods made by hand.
`kix.run/operand-of` stays for pods whose creator is an object in the build.
Pods made by hand are admitted by their namespace's label, like debug
containers (§7.6), so the needs a package declares for them still go through
the instance's `approve.createdPods`.

### 3.4 The cluster approves on the instance

```nix
instances.logging.vector = {
  package = packages.experimental.loki-logs;
  approve = { hostPath = [ "/var/log" "/var/lib/vector" ]; runAsRoot = true; };
};

instances.vpn.tailscale = {
  package = packages.experimental.tailscale;
  approve.createdPods.privileged = true;   # the operator's proxies; its own pod is unprivileged
};

# An operator Kix added automatically: the same key, with no package line.
instances.cnpg-system.cnpg.approve.runAsRoot = true;
```

- **hostPath approvals match as prefixes**, like Deno's
  `--allow-read=/var/log`. A package can add a subfolder without a new
  approval. A read-write mount needs a read-write approval
  (`hostPath = [ { path = "/var/lib/vector"; write = true; } ]`, spelling
  open); read-only is the default.
- **An approval nothing uses is an error.** Approvals do not outlive their
  workload.
- **One file can hold them all.** A security team can own a module, such as
  `approvals.nix`, that sets only `instances.<ns>.<name>.approve`. This also
  covers automatically added instances, because user keys merge over them
  (`kix/lib/eval/cluster.nix:104`, `lib.recursiveUpdate`).
- **No cluster setting can lower a missing approval to a warning.** It is the
  same class as `podSecurity.*` findings today (`scorecard.nix:1146`).

### 3.5 The floor

A cluster option sets what needs no approval. The default is `baseline`.
Doc 115's `cluster.podHardening.profile` is the same knob, and the two become
one option. At `baseline`:

- root, and the 13 capabilities `baseline` allows (`AUDIT_WRITE`, `CHOWN`,
  `DAC_OVERRIDE`, `FOWNER`, `FSETID`, `KILL`, `MKNOD`, `NET_BIND_SERVICE`,
  `SETFCAP`, `SETGID`, `SETPCAP`, `SETUID`, `SYS_CHROOT`) need nothing;
- every other control needs an approval.

A cluster at `restricted` also approves each root container and each of those
capabilities except `NET_BIND_SERVICE`.

### 3.6 Worked example: capabilities

falco adds four capabilities to watch the kernel. Its spec stays as it is:

```nix
securityContext.capabilities = { add = [ "BPF" "PERFMON" "SYS_RESOURCE" "SYS_PTRACE" ]; drop = [ "ALL" ]; };
```

It adds reasons:

```nix
needs.capabilities = {
  BPF          = "loads the eBPF probe that watches system calls";
  PERFMON      = "reads kernel events through perf buffers";
  SYS_RESOURCE = "raises the locked-memory limit the probe needs";
  SYS_PTRACE   = "reads other processes' details for its alerts";
};
```

The cluster approves each one:

```nix
instances.falco.falco = {
  package = packages.experimental.falco;
  approve = { capabilities = [ "BPF" "PERFMON" "SYS_RESOURCE" "SYS_PTRACE" ]; runAsRoot = true; };
};
```

Other packages in the repository:

- coredns and ingress-nginx add only `NET_BIND_SERVICE`, which every level
  allows. No approval.
- grafana, immich and vaultwarden add `CHOWN` in an init container, inside
  `baseline`. No approval at the default floor.
- grafana and immich also add `DAC_READ_SEARCH`, outside `baseline`. That
  needs an approval, and only when the option that renders the init container
  is on.

`privileged` implies every capability, so it is approved separately and never
implied by a list of capabilities.

### 3.7 The error

The error lists only what is missing, so after an upgrade it shows the new
control alone:

```
logging/vector (loki-logs 0.44) needs approval for 2 controls:
  hostPath /var/log (read-only), /var/lib/vector/logging.vector
      reads pod logs under /var/log and keeps its read positions on the node
  runAsRoot
      the kubelet writes logs as root, mode 0640
Add:  instances.logging.vector.approve = { hostPath = [ "/var/log" "/var/lib/vector" ]; runAsRoot = true; };
```

When a cluster author's own edit causes the need, for example a hostPath added
through `partsOverlays`, the error says so.

### 3.8 Consumer clusters

*Moved to doc 193 (step 2 of its order of work). It waits for consumer grants
of a whole cluster; this section records the shape it takes.*

In a platform cluster, doc 193's grant becomes an approval whose holder is a
consumer's workload:

```nix
consumers.env-gpu.approve."edge-agents/agent" = {
  privileged = true;
  hostPorts = [ 5060 ];
  nodes."node-role.example/edge" = "true";
};
```

The consumer cluster writes nothing. `kix.interface` carries the approval, and
the consumer's instance has no `approve`. If it needs more, the error names
the platform line to change. The consumer cannot widen what the platform
granted.

### 3.9 Enforcement backends

The approved controls are enforced by the mechanism the target has. The fact
already exists, `cluster.capabilities.podSecurityEnforcement`
(`kix/lib/modules.nix:523`), and nothing reads it yet.

1. **Namespace labels.** Kix labels every namespace it owns with the level its
   approved controls need, pins `enforce-version` to the Kubernetes version
   `pod-security.nix` implements, and sets `warn` and `audit` to the floor.
2. **Generated admission policy.** *Parked in
   `interesting_thoughts/195_admission_policy_backend.md` until a cluster
   needs a rule a level cannot express.* A `ValidatingAdmissionPolicy` per instance
   enforces what a level cannot: hostPath prefixes, host network without
   privileged, single capabilities, one workload rather than a whole
   namespace, and doc 193's node and port limits. It comes after labels: every
   conformant cluster has Pod Security, and the policies need tests against
   each specification version.
3. **Targets with their own mechanism.** Inside a virtual cluster, vCluster
   sets one level and reverts relabels (doc 192), so the inner build checks
   against the cluster contract's `podSecurity` fact. OpenShift has security
   context constraints. API server exemptions are invisible to Kix, so
   "unknown" warns.

Each pod Kix renders is also checked at build time against its own
instance's approvals, not the namespace's level.

### 3.10 Namespaces Kix does not own

Kix renders a Namespace for every namespace with an instance, including
`kube-system`, where the distribution's own pods (kube-proxy, CSI drivers)
live. Kix never derives a label for a distribution-owned namespace. The
cluster sets one explicitly, or leaves it unlabelled with a warning.

## 4. Options considered

| Option | Why not chosen |
|---|---|
| Packages declare a Pod Security level | Lossy: `baseline` also allows privilege escalation and 13 capabilities. Packages already claim `privileged` to cover hostPath. |
| Packages declare every control in `meta.needs = { config }: ...` | States each fact twice, and makes one `meta` key see options while the others cannot. |
| A top-level `approvals."<ns>/<name>"` section | String keys to instances defined elsewhere; a typo reads as a missing and an unused approval at once. A module that sets `instances.*.approve` gives the same single file. |
| Approve a profile ("node agent", "CNI") | An invented concept. OpenShift's security context constraints show how it ages: everyone binds the widest one. |
| Approve per package version | Nix's `permittedInsecurePackages`: a paste on every upgrade. |
| Detached exceptions (Kyverno, Pod Security exemptions) | They go stale. Unused approvals here are an error. |
| Admission policy as the only backend | Late refusals, a test burden per spec version, and some targets lack it. Kept as the second backend. |

The shape follows the prior art that aged well: a control with a value, as in
Deno, and a purpose string, as in iOS. Android's install-time list without
reasons is the one that was rubber-stamped. Three things keep approvals
meaningful: a floor, so most instances need nothing (17 of 96 package folders
hold a risk today); errors that list only what is new; and refusing approvals
nothing uses.

## 5. What breaks

- `meta.unsafe` and `meta.podSecurity` are removed. Every package that uses
  them adds reasons, and those whose pods Kix does not render declare
  `createdPods`.
- Every cluster that runs such a package adds `approve`. `error`: the build
  names each line.
- Every namespace Kix owns gets an `enforce` label. A runtime-created pod
  whose need no package published is refused at its next restart. That is
  `silent`. The record says how to look: `kubectl label --dry-run=server
  --overwrite ns <ns> pod-security.kubernetes.io/enforce=<level>` lists
  current pods that would fail. It misses pods not running now, and
  enforcement never evicts: a Deployment is accepted and its ReplicaSet fails
  later.
- An inactive optional instance stops widening its namespace's level. Today it
  does (`eval/cluster.nix:230-235` reads every merged instance), which is a
  bug.

## 6. Order of work

1. Fix the inactive-instance bug.
2. Read needs from rendered pods; per-instance build checks against approvals;
   `needs` reasons on `scope.mk*` workloads; `scope.createdPods`.
3. `instances.*.approve`, the floor option merged with doc 115's profile, the
   error, unused approvals. Remove `meta.unsafe`, `meta.podSecurity` and the
   scorecard grant path. Custom scorecard rules stop receiving them.
4. The label backend: every owned namespace labelled, `enforce-version`
   pinned, distribution namespaces explicit.
5. Pods Kix does not render (§3.3): `scope.createdPods { labels; needs; }`,
   and the selector checks for Services, network policies, and
   PodDisruptionBudgets match declared labels in the instance's namespace.
   This covers pods people create by hand as well as an operator's. Built
   2026-12-15. Operator contracts publishing the needs of pods an operator
   creates in a consumer's namespace was left out: no operator in the
   repository is known to need more than `baseline` there (the restricted
   audit lists StackGres, ClickHouse, RabbitMQ, CDI, Velero, and KubeVirt
   launchers as unverified). It comes back when a deploy shows one does.
6. vcluster offers privileged tenants through `approve.createdPods` (§7.2,
   the form without a grant). The 17 holders moved in step 3. Built
   2026-12-15: `config.podSecurity = "privileged"` declares the tenants'
   `privileged` need, and the approval sets the host namespace's level.

Steps 5 and 6 finish this doc; it is archived when they ship. Two steps left
it on 2026-12-15 so that neither is built ahead of a need:

- Consumer approvals (§3.8) are built with doc 193's grants of a whole
  cluster, which do not exist yet.
- The admission policy backend (§3.9, item 2) waits in
  `interesting_thoughts/195_admission_policy_backend.md` for a cluster that
  needs a rule a namespace label cannot express.

## 7. Decisions on the earlier open questions

1. **The floor is `baseline` by default** (§3.5). Most images run as root, so
   a `restricted` default would put an approval on most instances and invite
   copying them unread. A cluster can set `restricted`.
2. **vcluster.** Doc 193 already has a consumer grant generate the vCluster
   settings (193 §7, step 2). With a grant, the grant is the only line: it
   yields the instance's `approve.createdPods` and its `podSecurity`.
   Without one, the cluster writes `config.podSecurity = "privileged"` and
   `approve.createdPods.privileged = true`, one line for what it does and
   one for consent, as for every other package.
3. **Helm-imported workloads** take reasons as `needs."<Kind>/<name>"` on
   `importChart`, the form `accept."<Kind>/<name>"` already has
   (`kix/lib/helm.nix:598-601`).
4. **`approve` for automatically added instances.** An instance's `package`
   has no default today (`kix/lib/modules.nix:89`), so a block holding only
   `approve` fails. `package` becomes optional where auto-instantiation
   supplies it, and stays required everywhere else.
5. **RBAC risks** are the privilege-escalation risks in the Kubernetes "RBAC
   good practices" page, read from the rendered roles: reading Secrets,
   creating workloads, creating PersistentVolumes, `nodes/proxy`, the
   `escalate`, `bind` and `impersonate` verbs, approving certificate signing
   requests, requesting ServiceAccount tokens, and changing admission webhook
   configurations. Packages give reasons only. A raw volume stays a need read
   from rendered claims.
6. **Debug containers.** Kix never renders ephemeral containers; a person
   adds them with `kubectl debug`. The namespace label governs them, so Kix
   needs no approval path for them.

## 8. Step 3 as built

Step 3 follows sections 3.1 to 3.7 with these differences.

- **An approval that the floor already allows is an error.** The error for an
  approval no pod uses also covers an entry such as `runAsRoot` at
  `baseline`, and says the floor allows it. Each approval then names a real
  exception to the floor.
- **The restricted floor checks only needs.** An unset `seccompProfile` or
  `allowPrivilegeEscalation` is a hardening defect, not a need. The level
  check catches it. That check uses the stricter of the namespace's level and
  the instance's own level (the floor widened only by its own `approve`), so
  another instance's approval cannot widen it.
- **`clusterAdmin` is the only RBAC need.** Kix reads it from a
  ClusterRoleBinding to `cluster-admin`, or from a ClusterRole that grants
  every verb on every resource. The package gives its reason in
  `needs.clusterAdmin` on the builder. The other RBAC risks in 7.5 are not
  built.
- **Raw claims are derived, not approved.** A package builds a
  PersistentVolumeClaim only as its root object, which is what the
  `persistent-volume-claim` package does. A claim elsewhere is an error.
- **`security.nonRoot` stays a scorecard rule.** It lost its grant. A cluster
  that raises it to `error` accepts it per instance in `scorecard.exceptions`.
  `security.noPrivileged`, `security.noHostNetwork`,
  `security.noClusterAdmin` and `architecture.noUnsafeGrants` were removed,
  since the approval check covers what they reported.
- **Labels come from approvals, not from built pods.** The `enforce` level of
  a namespace is the most permissive level its active instances' approvals
  need, so the label does not depend on the pods it then checks. An explicit
  `namespaces.<ns>.podSecurity` stricter than an approval needs is an error.
- **`namespaces.<ns>.podSecurity` stays** as the escape hatch for pods an
  operator creates when its package does not yet declare `createdPods` (step
  5).

Not built in step 3, still open:

- `warn` and `audit` labels at the floor (3.9.1).
- Naming the `partsOverlays` entry that caused a need in the error (3.7).
