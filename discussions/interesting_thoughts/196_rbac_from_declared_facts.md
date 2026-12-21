# 196: RBAC from facts a package declares

**Status:** Deferred (2026-12-17)
**Related:** `120_compiler_theory_mapping.md`, `146_crd_vendoring_and_upgrades.md`, `kix/lib/vocab/rbac.nix`, `kix/lib/core/kind-decl.nix`, `kix/lib/core/rbac-resources.nix`
**Supersedes:** archive/35_crd_derived_rbac_webhooks.md

## Decision (2026-12-17)

Not now. Kix can derive network policies in full because every connection between pods goes through a declared dependency. RBAC describes what a program does with the Kubernetes API at runtime, and that lives in the program's code. Derivation would reach about 22% of today's rules from existing facts, and about half with four new facts. What it would remove is duplication (the drifting copies in §2.3), and it would not give the completeness guarantee that network policies have. The checks that run today are the better trade: K5209 on every Role and ClusterRole, the existing reference checks, the `cluster-admin` approval, and the `kix plan` dry run. The real defects the survey found are fixed directly, one by one.

Revisit this if the duplicated rules keep causing defects after the direct fixes, or when webhook derivation (§6, question 5) is taken up, since it would read the same facts.

## 1. The question

Today a package author writes every RBAC rule. Kix builds the objects, orders them, checks that bindings and ServiceAccounts exist, refuses `cluster-admin` without approval, and (since K5209) refuses a rule that names a resource a built-in API group does not have. It does not know whether the rules match what the program does.

Two directions are open:

- **Kix writes rules.** Where a package already states a fact that fixes a rule, Kix writes the rule and the author does not.
- **Kix checks rules.** The author keeps writing every rule, and Kix compares them with the declared facts.

This doc answers which, from a survey of every role in this repository's packages and of a few operators whose source code sits next to their package, so their rules could be compared with the API calls the program makes.

## 2. What the survey found

### 2.1 Where the rules come from

44 packages write RBAC.

| Source | Packages | Rules |
|---|---|---|
| Upstream role files copied into `rbac/` by `scripts/vendor-crds.py` | 11 | 421 |
| `scope.rbac` or rule attrsets in the package | 34 package parts | about 530 intents |
| Helm chart only | 2 (cilium, smartctl-exporter) | not counted |

kubevirt (158) and victoria-metrics (136) are 30% of the total.

### 2.2 What the rules are for

Each rule was put in one category; a rule that spans two counts in both (972 hits from about 950 rules).

| Category | Hits | Derivable from facts declared today |
|---|---|---|
| A. The package's own custom kinds, their status and finalizers | 279 | Mostly (about 170). `mkCRD` and `mkCRDRef` require `controller` (`kix/lib/core/kind-decl.nix`), which names the kind and the workload, and so the ServiceAccount. |
| E. Built-in objects the program only reads | 174 | No. About 75 are already computed from package options (kube-state-metrics collectors, vcluster sync, external-dns sources). |
| D. Built-in objects the program creates as children | 165 | No. Nothing says which kinds a custom resource expands to. |
| G. Admission and API meta: webhook configurations, CRDs, token and access reviews | 66 | About 10. `mkCRDRef { installedBy = ...; }` already says the operator writes its own CRDs. |
| F. Another package's custom kinds | 61 | Partly. The kinds arrive through dependencies; the verbs do not. |
| K. Platforms Kix does not ship: OpenShift, Istio, Karpenter, Flux | 47 | Nothing to derive. These rules grant nothing on a Kix cluster. All are in copied upstream files. |
| B. Leader election | 44 | Almost. The Lease name exists only inside a command-line flag string. |
| C. Events | 42 | Almost. A controller emits Events; the scope and API group are not declared. |
| J. Roles and tokens the program writes for its own pods | 24 | No. |
| H. Special subresources and non-resource URLs | 21 | No. |
| N. Aggregated view and edit roles | 15 | Yes. They list exactly the package's own kinds. |
| O. Rights a controller needs in a consumer's namespace | 11 | Partly. The consumer already names the controller as a dependency. |
| I. Wildcards and `cluster-admin` | 9 | No, and they should stay explicit. |
| P. One named Secret Kix already holds | 7 | Yes. |
| L. A check Job that creates one custom resource | 6 | Yes. Kix wrote the Job and the manifest it applies. |

From facts declared today, about 22% is derivable. With four small new facts, about half:

1. a Lease name on a workload that leader-elects
2. Events emitted by a workload named as a CRD `controller`, with scope and API group
3. per custom kind, whether the controller creates and deletes it, and which built-in kinds it creates
4. in a controller's contract, the rights it needs in each namespace that holds its resources

The rest (reads, special subresources, wildcards, roles the program writes) describes what the program does at runtime. Only its source code knows that.

### 2.3 What goes wrong today

The survey found no rule missing for a call a program makes. Every mismatch went the other way, or was two places disagreeing:

- **Copies that drift.** 14 leader-election roles are written out in full, with five different sets of verbs. arc grants `full` on every Lease, while the reason on its `--leader-election-id` flag says the Role grants one Lease only. Two places own one decision.
- **One derivation, six times.** victoria-metrics generates 81 of its 136 rules from its own kind table, so that "the shipped CRDs and the operator's permissions cannot drift apart". clickhouse-operator, tailscale, infisical-operator, external-secrets, and arc each do the same thing their own way. tailscale defines its own `reconcile` with different verbs from `scope.rbac.reconcile`.
- **Facts declared and then ignored.** stackgres-operator and mayastor set `installedBy` on `mkCRDRef` and then write the CRD rules out again.
- **Boilerplate.** 46 identical `subjects` blocks name a workload's ServiceAccount. Six packages write the same one-rule Role for a webhook check Job.
- **Rules wider than the code.** In the operators whose source we could read, the rules carried calls the code no longer makes and verbs it never uses, copied from a chart. The comment in one package describes behaviour its program does not have.
- **Rules that grant nothing.** `configmaps/status`, `extensions/ingresses`, OpenShift routes, the 47 rules in category K.

## 3. Answer: Kix writes the rules a declared fact fixes, and nothing else

Checking needs the same facts as writing. Once Kix knows that a Deployment reconciles `Certificate`, it knows the rule, and a check that compares the author's copy with it only keeps two places that own one decision. That is the defect the survey found most often. So for every fact that fixes a rule, Kix writes the rule.

For everything else Kix has no fact, and writing a rule would mean guessing. Those rules stay with the author, written with `scope.rbac`, checked by name (K5209), and reviewed against the program's calls (package-review C23).

A check against facts still has one use: refusing a rule the author wrote that duplicates a rule Kix writes. That keeps one owner.

### 3.1 What Kix writes, from facts that exist today

- **Own kinds (A).** For each kind declared with `mkCRD` or `mkCRDRef` and a `controller`, the controller's ServiceAccount gets `get list watch update patch` on the kind, `update patch` on `status` when the schema has a status subresource, and `update` on `finalizers`. Scope follows the kind: a cluster-scoped kind, or a controller that watches every namespace, gets a ClusterRole.
- **CRDs the operator installs (G).** `installedBy` gives `create` and `list` on `customresourcedefinitions`, and `get update patch` restricted to the CRD names.
- **Check Jobs (L).** A Job that applies one manifest Kix rendered gets `create` on that kind, in that namespace.
- **Subjects.** A role set built for a workload takes its ServiceAccount from the workload: `scope.rbac.forWorkload self.controller { ... }`.

Named Secrets (P) and aggregated roles (N) are already one line each, with the object in hand. They do not need a mechanism.

### 3.2 What Kix writes after one new fact each

- **Leader election (B).** `leaderElection = { lease = "<name>"; }` on the workload. The package uses `lease.out.name` in its flag; Kix writes `create` on `leases` and `get update patch` on that Lease only, in the workload's namespace. This ends the 14 copies and the arc mismatch.
- **Events (C).** `emitsEvents = { group = "events.k8s.io"; scope = "cluster"; }` on a controller, defaulted for a workload named as a CRD `controller`. The default is an open question (§6).
- **Children (D).** `creates = [ apps.statefulsets core.services ]` on a custom kind declaration: the controller gets `full` on those kinds. This is the largest new category, but it is a list the author writes either way; the gain is that it sits on the kind it belongs to.
- **Consumer namespaces (O).** A contract lists the rights its controller needs in each namespace that holds its resources, and the consumer package gets the Role from the contract.

### 3.3 What stays with the author

Reads (E), special subresources (H), wildcards (I), roles the program writes (J), and most admission rules (G). These are the program's runtime behaviour. The package-review skill's C23 already says how to check them: list the client calls in the pinned source and match each to a rule.

## 4. Copied upstream roles

The 11 packages with `rbac/` files keep upstream's role as the file the vendoring script downloads. Converting them to Nix was considered and set aside:

- Upstream writes its role next to the code that makes the calls. After a conversion Kix owns 421 rules it did not write, kubevirt's 158 among them, and would be guessing at the program's calls.
- A version bump today downloads the new file, and the vendoring check fails until someone looks at the diff, so each new permission is a line to read. After a conversion, someone re-reads upstream's role and applies the difference by hand, and a missed rule shows up as "forbidden" in production.
- The packages already converted by hand carry the same upstream template rules (victoria-metrics `configmaps/status`) and drift on their own (the leader-election copies).

Instead, a package declares its edits to the copied file next to it, each with a reason: drop the OpenShift rules, correct `cronjob` to `cronjobs`, drop `configmaps/status`. The vendoring step applies them, and an edit whose target rule changed upstream fails, so someone looks. The name check then covers the result, and its exemption for copied files covers only rules we chose to keep.

Once Kix writes the own-kind rules (§3.1), it can compare them with an upstream role: if upstream's role grants less than its controller needs for a kind it declares, or nothing for a kind, that is a finding about upstream worth reporting.

## 5. Order of work

1. **Check every role (in progress, branch `rbac-check-every-role`).** K5209 runs on every rendered Role and ClusterRole, whatever wrote it. Rules from a copied upstream file or a Helm chart warn instead of failing, and a package reads a copied file only through `scope.rbac.vendored`. No other way skips the check.
2. **Own kinds, installedBy, check Jobs, subjects (§3.1).** Migrate victoria-metrics, clickhouse-operator, tailscale, infisical-operator, external-secrets, arc, stackgres-operator, and mayastor. Refuse an author's rule that duplicates a written one.
3. **Leader election and Events (§3.2).** Migrate the 14 copies.
4. **Declared edits to copied roles (§4).** Drop category K and the no-ops; correct the typos until upstream releases fixes.
5. **Children and consumer namespaces (§3.2).** Only if steps 2 and 3 show that the extra declaration earns its keep.

Each step changes rendered roles, so each needs change records. A rule Kix now writes in place of the author's copy is a `changed` record where the verbs differ, and none where the role renders the same.

## 6. Open questions

1. **Events default.** `kube-rs` 2.x and recent controller-runtime write `events.k8s.io` Events; older programs write core Events. Should Kix default to one, both, or require the fact?
2. **Narrower own-kind rules.** Some controllers only read a kind they declare (clickhouse's read-only kinds), and some never set finalizers. Is a `readOnly` hint on the kind declaration enough, or should the default be narrower and widened by the fact?
3. **Where the written rules go.** One ClusterRole per controller, named for what wrote it, keeps the plan readable. Merging into the package's own role means fewer objects but mixes owners in one diff.
4. **Namespace-scoped controllers.** A controller that watches a list of namespaces should get one Role per namespace. Where does the list live so that the flag and the roles read it from one place?
5. **Webhooks (carried from doc 35).** The same facts fix webhook rules: kinds, versions, and paths come from the CRD declaration. Doc 35's webhook half is still open, and is the next doc if this one is accepted.

## 7. Not proposed

- **Rules from the program's source.** For a controller written in Rust with `kube-rs`, the `Api<K>` values and the methods called on them give the rule set, and a scanner found every mismatch in the operators surveyed. That is a tool for the program's authors, not something Kix can do for upstream programs it does not build. See `interesting_thoughts/` if it comes up again.
- **Rules from dependency wiring.** A package handed a Secret through a dependency mounts it as a file in every case surveyed, so it needs no rule.
