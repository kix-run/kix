# 185: Replace as a planned change, and deletes that lose data

**Status:** Accepted 2026-12-05. The maintainer took every recommendation in section 9. Phase 1 is being built.
**Related:** `176_housekeeping_design_read.md` (theme 3, which this doc turns into a design), `178_deletion_has_a_lifecycle.md` (waiting for deletes, delete nodes, the `controller` declaration), `81_deploy_as_lifecycle_engine.md` section 5, `67_stateful_migration_orchestration.md`, `ROADMAP.md` ("Delete nodes in the scheduler", "Interleaved prune waves")
**Housekeeping it would close:** `headless-service-change-needs-manual-delete`, `priorityclass-value-change-fails-at-apply`, `datavolume-spec-change-halts-deploy`, `no-replace-on-change-for-custom-resources`, `selector-change-leaves-old-replicaset-running`, `conflict-on-rerun-job-stops-recreate`, `dry-run-skips-checks-for-object-being-deleted` (in part), `prune-deletes-stateful-objects-unguarded`, `prune-has-no-per-object-keep`, `plan-prune-fate-delete-without-answer`, `orphan-without-manifest-not-marked-holds-data`, `chart-crd-handle-takes-no-holds-data`, `volume-snapshots-not-marked-as-holding-data`, `no-convention-orders-crs-before-operator-prune`, `prune-deletes-policies-before-operator-made-pods`, `prune-needs-successful-apply-to-free-capacity`.

All output text below is a sketch for the design. The copy pass writes the real wording later.

## 1. Two gaps with one cause

**Gap 1: a change that cannot be made in place.** Kubernetes refuses to change some fields of a live object: a Service's `spec.clusterIP`, a workload's `spec.selector`, a PriorityClass `value`, a StatefulSet's `volumeClaimTemplates`, a Job's pod template. Some operators refuse too, through a webhook (CDI refuses any change to a DataVolume's `spec`), or delete the object themselves when a field changes (the arc controller and a runner set's version label). The only way to make such a change is to delete the object and create it again.

**Gap 2: a delete that loses data.** A deploy that prunes deletes every object that left the build. That includes a PersistentVolumeClaim and a database custom resource. The plan lists them in the same list as a removed ConfigMap, with a `(holds data)` note at the end of the line.

Both gaps come from the same missing idea. The plan knows three things a deploy can do to an object: write it, skip it, or delete it because it left the build. It has no way to say "this object is deleted and created again", and no way to say "this delete destroys something that cannot be rebuilt". Terraform has both: "must be replaced" is its own kind of change, listed with the field that forces it, and a destroy is counted apart from an update.

## 2. What Kix does today

| Step | Behaviour | Where |
|---|---|---|
| Decide | `plan::decide` is the one planner for `kix plan`, `kix deploy`, `kix rollback`, and the operator. It returns `Apply`, `Skip`, `Orphan`, or `Recreate`. `Recreate` exists only for a Job under the rerun rule. | `cli/kix/src/plan/decide.rs`, `cli/kix/src/cluster/apply/mod.rs` (`ChangeAction`) |
| Detect a fixed field | Only after the API server refuses the write. `is_immutable_field_message` looks for six phrases in the server's message. A webhook's wording ("Cannot update DataVolume Spec") matches none of them. | `cli/kix/src/cluster/apply/ssa.rs` |
| Plan | The dry run reports the refusal as `immutable_field`, with the advice "delete and recreate it". | `cli/kix/src/cluster/preview.rs`, `cli/kix-cli/src/plan/render.rs` |
| Deploy | The engine deletes and creates again only when the object is in the run's orphan set. An object the build still makes is never in that set, so the deploy stops and the user deletes the object by hand. | `cli/kix/src/cluster/scheduler/node.rs` (`apply_or_recreate`) |
| Recreate | Delete, wait until gone (`wait_gone`), create. Jobs are deleted in the foreground, StatefulSets with their pods left running, every other kind in the background. | `cli/kix/src/cluster/ops/resources.rs` (`recreate_in_place`, `delete_propagation_for`) |
| Dry run of a recreate | The dry run patches the live Job that the deploy will delete, so a field another manager owns stops the plan for a conflict that cannot happen. | `cli/kix/src/cluster/ops/dry_run.rs` |
| Holds data | The library marks each object (`kix.run/holds-data`) from `holdsData` on `scope.mkCRD` and `scope.mkCRDRef`, and from the shape of built-in kinds. The CLI has a second copy of the shape rule for unmarked objects. | `kix/lib/core/resource.nix` (`holdsDataOf`), `cli/kix/src/cluster/migrate.rs` (`data_held`) |
| Prune | Deletes every orphan except Namespaces and CRDs. The mark changes the text of the line and nothing else. An orphan with no manifest is not judged at all. | `cli/kix-core/src/manifest/lifecycle.rs` (`never_pruned`), `migrate.rs` (`holding_data`) |
| Stateful replacement | A stateful package that drops one object that holds data and adds another stops the deploy until `--accept-migrations`. A plain removal does not. | `migrate.rs` (`detect_migration_pairs`), `cli/kix-cli/src/commands/deploy/mod.rs` (`migration_gate`) |
| Delete order | Reverse dependency order among the orphans. A custom resource is deleted before its controller only when its kind names one (`controller` on `scope.mkCRD`, optional). Prune runs after every apply has succeeded. | `scheduler/node.rs` (`prune_order`), `cli/kix/src/cluster/graph.rs` (`DeleteOrder`) |

Three things in this table own part of the same decision: the phrase list, the orphan-set test, and the rerun rule. The design below gives it one owner.

## 3. The model

### 3.1 What a deploy can do to an object

The plan shows five kinds of change. Unchanged objects are counted and not listed, as now.

| Change | Meaning | Today |
|---|---|---|
| **create** | The object is new to the cluster. | "added" |
| **update** | The object changes in place. | "modified" |
| **replace** | The object is deleted and created again under the same name. The plan names the reason. | Rerun Jobs only, as "deleted and recreated" |
| **delete** | The object left the build and the deploy removes it. | Prune fate `delete` |
| **keep** | The object left the build and stays on the cluster. The plan names the reason. | Prune fates `kept_*` |

Replace and delete each carry one more fact: whether the object holds data. That gives the two lines a reader must not miss: **replace, loses data** and **delete, loses data**.

`plan::decide` stays the one place that picks the change. `ChangeAction::Recreate(manifest, RerunReason)` becomes `ChangeAction::Replace(manifest, ReplaceReason)`. A rerun Job is a replace whose reason is "runs again". The engine takes no step the plan did not show, so the branch in `apply_or_recreate` that recreates on a server refusal goes away.

### 3.2 Who decides that an object must be replaced

Kubernetes does not report a fixed field in a form a program can read. The server answers with status 422 and free text, and a webhook answers with any text it likes. So a decision taken from the server's answer is a guess about wording. The decision has to come from knowledge Kix holds before it talks to the cluster.

**The rule:** each kind has a list of fields that cannot change on a live object. An object is replaced when the value of one of those fields differs between what Kix last applied and what the new build sends.

**Where the list comes from:**

- For built-in kinds, the Kix library keeps one table (section 3.3).
- For a custom kind, the package declares it where it defines the kind, beside `holdsData`, `readiness`, and `controller`: `scope.mkCRD { ...; replaceOnChange = [ "spec" ]; }`. The value is a list of field paths. This is a fact about the kind, so it is not accepted on a single object, the same rule `holdsData` follows.
- For a kind that a chart ships, `scope.helm.importChart` takes the same declarations per kind (section 3.5).

**How the planner sees it.** The library writes, for each object, a short record: each fixed field path of its kind with a hash of the value the build sets there. Kix does not send this record to the cluster as part of the object. It stores it in the revision entry for the object, with the applied hash, so it describes what is on the cluster. `plan::decide` compares the stored record with the new build's record. A path whose two hashes differ makes the change a replace, and the plan can name the path.

Comparing two builds avoids a trap. Kubernetes fills in fixed fields the build leaves out: a Service with no `clusterIP` in the build has an address on the cluster. A comparison with the live object would read that as a change. A comparison of what Kix sent then and sends now does not. It also catches the reverse of the Service case: a build that drops `clusterIP: None` sends no value, and the server keeps the Service headless without an error.

**What the dry run still does.** The plan's dry run stays as a check of the plan. It no longer picks an action. Three cases:

- A replace is sent as a dry-run delete only. The live object is not dry-run patched, so it cannot raise an ownership conflict (`conflict-on-rerun-job-stops-recreate`). The create cannot be checked while the old object exists, so the object is listed under "not checked" with a new reason, `replaced_by_this_deploy`.
- An update that the server refuses stops the plan, as every refusal does. If the cause is a fixed field the table or the package does not list, the fix is to add it. The message says so and names `replaceOnChange` for a custom kind.
- An object with no stored record (applied by an older Kix, or adopted) is an update. The first deploy by the new Kix stores the record for every object, changed or not.

The phrase list then decides nothing. It may stay to choose the title of a refusal in the plan (`immutable_field`), which changes wording only.

### 3.3 The table for built-in kinds

One file in the library, `kix/lib/core/kind-facts.nix`, holds what Kix knows about each built-in kind. It replaces the shape rule in `holdsDataOf`, and it is the source for the CLI, which reads the marks the build carries and keeps its own shape rule only for objects an older Kix built.

| Kind | Fields that force a replace | What the replace does to what the object owns | Holds data |
|---|---|---|---|
| Service | `spec.clusterIP`, `spec.clusterIPs`, `spec.ipFamilies` | Nothing owned. Connections drop until the new Service has endpoints. | no |
| Deployment, DaemonSet | `spec.selector` | Deleted in the foreground: the old ReplicaSets and pods are gone before the create. | no |
| StatefulSet | `spec.selector` | Pods deleted in the foreground. Claims stay. | when it has claim templates |
| StatefulSet | `spec.volumeClaimTemplates`, `spec.serviceName`, `spec.podManagementPolicy` | Pods and claims stay, and the new object takes them over. | when it has claim templates |
| Job | the whole object, under the rerun rule | Pods deleted in the foreground. | no |
| PriorityClass | `value`, `preemptionPolicy` | Nothing owned. Running pods keep the priority they started with. | no |
| RoleBinding, ClusterRoleBinding | `roleRef` | Nothing owned. | no |
| StorageClass | `provisioner`, `parameters`, `reclaimPolicy`, `volumeBindingMode` | Nothing owned. Existing volumes are not changed. | no |
| PersistentVolumeClaim | all of `spec` except `resources.requests` and `volumeAttributesClassName` | The volume goes with the claim unless its reclaim policy is `Retain`. | yes |
| VolumeSnapshot, VolumeSnapshotContent | `spec.source` | The snapshot goes when `deletionPolicy` is `Delete`. | yes |

The foreground delete for a Deployment closes `selector-change-leaves-old-replicaset-running`: a replace never leaves the old pods running beside the new ones.

A StatefulSet that sets `persistentVolumeClaimRetentionPolicy.whenDeleted: Delete` loses its claims on any delete. For such a StatefulSet every replace counts as a replace that loses data.

Two costs come with a table:

- It can be incomplete. A missing entry gives the behaviour of today: the plan stops on the server's refusal. Each missing entry found is a one-line fix with a test.
- It can go stale. If a later Kubernetes lets a field change in place, Kix still replaces until the table is updated, which costs a restart that was not needed. The table takes a Kubernetes version range per entry, checked against the cluster's declared Kubernetes version, when the first such case appears.

### 3.4 Objects that hold data

**Replace.** A replace that loses data is never carried out as a side effect of an edit. The user changed a field, and Kubernetes would have refused the change. Turning that refusal into a deleted database is the opposite of what an admin expects from either tool. Kix already has one rule for "an object with data is going away and another takes its place": the stateful replacement stop. A replace that loses data becomes one more entry in that list, with the same object on both sides, and follows whatever that rule is. Section 6 gives the alternatives.

**Delete.** The maintainer decided on 2026-12-04 that a prune deletes what left the build, with no typed name and no extra flag. The design therefore does two things: it makes the line impossible to miss, and it makes sure Kix never prints a delete it did not judge.

- The plan lists deletes that lose data in their own section, first, and the confirmation prompt repeats them (section 4).
- Every orphan gets one of three answers: holds data, holds none, or **not known**, with the reason. Prune already reads each object before it deletes it, so an orphan with no manifest on the machine is judged from the live object. "Not known" is printed as such.
- Where Kix can read what happens to the data, it says so. For a claim, it reads the volume's reclaim policy and prints "the volume is deleted too" or "the volume is kept (`Retain`)".

**Keep.** Some objects must outlive the package that made them. The Cilium package writes a `HelmChartConfig` that RKE2 merges into its own Cilium, and deleting it resets the cluster's network settings. The package states this on the object: `scope.mkResource { ...; whenRemoved = "keep"; }`. The declaration leaves the build with the object, so the revision entry records it at deploy time. The plan shows the object as kept, with the reason "the package says to keep it", and `kix gc` lists it with the same note so that a person can still remove it. This is a builder argument, like `requires`, and adds no field to the manifest.

### 3.5 Kinds that a chart ships

`scope.helm.importChart` builds a handle for each CRD in the chart and takes no declarations for it. Its custom resources carry no mark, so the plan prints `(may hold data: not declared)`, and a stateful package fails with advice it cannot follow. `importChart` gains one argument that maps a kind to the same declarations `scope.mkCRD` takes:

```nix
scope.helm.importChart {
  # ...
  kinds.Cluster = { holdsData = true; replaceOnChange = [ "spec.storage.storageClass" ]; };
  kinds.Pooler = { holdsData = false; };
}
```

The answers apply to the handles and to the chart's own output of those kinds.

### 3.6 Delete order that knows about controllers

A replace and a prune use the same delete step, so they share one order. Doc 178 built the wait (`wait_gone`) and the `controller` declaration. Three parts are left.

1. **Every custom kind names its controller.** `controller` becomes required on `scope.mkCRD` and `scope.mkCRDRef`, with `null` for a package that ships only the type. Each custom resource is then created after its controller is ready and deleted before the controller goes, in every package. Packages that set `crRequires = [ self.operator ]` for this reason drop it.
2. **A policy outlives the pods it covers.** Kix keeps a network policy until the workloads it selects are deleted, but only for pods Kix renders. A custom kind already declares which pods its controller makes (`factBehavior` with `podSelector`). The graph adds the same dependency for those pods: the custom resource depends on each policy that selects its pods. The policy is then applied first and deleted last.
3. **Deletes are nodes of the plan.** This is the open half of doc 178 phase 2. With it, a replace is a delete node followed by a create node for the same object, and a prune delete is a delete node with no create. One node type serves both, with the same wait, the same log lines, and the same `--on-error` handling. A delete node whose object nothing in the new build depends on has no reason to wait for the applies, so it can run first and free CPU, memory, or a port for what is added (`prune-needs-successful-apply-to-free-capacity`).

Not covered here: an owned object with `blockOwnerDeletion: false` that outlives its owner, and the StackGres webhook order, for which the team chose to accept a short window.

## 4. What the user sees

`kix plan shop --prune`, text output. The data section comes before the package list, because a reader who stops early should have read it.

```
This deploy deletes data (2):
  × PersistentVolumeClaim/uploads@shop          left the build. Its volume is deleted too (reclaim policy Delete).
  × SGCluster/orders-db@shop                    left the build. StackGres deletes the database it runs.

~ monitoring-system/prometheus 28.4.0
    ± Service/prometheus-server      replace: spec.clusterIP changes (10.43.12.7 → None), and a live Service cannot change it.
                                     Kix deletes the Service and creates it again. Connections through it drop until it has endpoints.
    ~ ConfigMap/prometheus-server    update
        data.prometheus.yml  (3 lines changed)
~ shop/api 2.3.0
    ± Deployment/api                 replace: spec.selector changes, and a live Deployment cannot change it.
                                     Kix deletes the Deployment and its 3 pods, waits until they are gone, then creates it.
- shop/cache
    × Deployment/cache               delete
    = HelmChartConfig/rke2-cilium    keep: the package says to keep it

Plan: 1 to create, 4 to update, 2 to replace, 5 to delete (2 lose data), 1 to keep
```

`kix deploy` prints the same plan and then asks. The prompt repeats the count, so that the last thing on the screen before the answer says what is lost:

```
This deploy deletes data: PersistentVolumeClaim/uploads@shop, SGCluster/orders-db@shop.
Proceed with deploy of 'shop'? [y/N]
```

With `--yes`, in CI, and in the operator, the same two parts go to the log. The Markdown plan (`kix diff -o markdown`, for a pull request comment) starts with the data section. No path asks for a name or a flag.

A replace that loses data stops the deploy with the stateful replacement text, under the recommendation in section 6:

```
Deploy of 'shop' stopped: 1 change replaces an object that holds data.
Nothing was applied to the cluster.

  ± PersistentVolumeClaim/uploads@shop    spec.storageClassName changes (local-path → ceph-block), and a live claim cannot change it.
                                          A replace deletes the claim and its volume. The new claim starts empty.

To move the data, add a claim with a new name beside this one, copy the data, then remove the old claim.
To replace it and lose the data, run the deploy again with --accept-migrations.
```

During the deploy, a replace prints three steps for one object: `deleting`, `gone`, `created`, then readiness as for any write.

### JSON

All additive except the last line.

- Plan document, `objects.writes[]`: a new optional `replace` object, `{ reason, fields, owned, loses_data }`. `reason` is `fixed_field` or `rerun`. `fields` lists each path with the deployed and the new value (Secret values not shown). `owned` is `deleted` or `kept` and says what happens to pods and other owned objects. `change` stays `modified`.
- Plan document, `summary`: new counts `replaced`, `deleted_with_data`, `replaced_with_data`.
- Plan document, `prune[]`: `holds_data` and `holds_data_not_declared` stay. New optional `data`, `{ answer: yes|no|not_known, why, outcome }`, where `outcome` says what Kix read about the data's fate, such as the volume's reclaim policy. New fate `kept_declared` for `whenRemoved = "keep"`.
- Plan document, `not_checked[]`: new reason `replaced_by_this_deploy`.
- Deploy log: the node kind `recreate` is renamed `replace` and gains the same `replace` object. This changes a value, so the deploy log's `SCHEMA_VERSION` moves (section 7).

## 5. Out of scope, with the reason

- **Switching a Deployment from RollingUpdate to Recreate** fails because Kubernetes keeps defaulted fields nobody owns. No fixed field is involved. It belongs with `stale-list-items-survive-server-side-apply`.
- **KubeVirt taking `dataVolumeTemplates`** is a field ownership question. Doc 176 leans to ceding the list.
- **The ClickHouse operator recreating its Services** is the operator's own behaviour. The package should set `type: ClusterIP` in its service templates.
- **A renamed volume instance** (`renamed-volume-instance-swaps-to-empty-claim`) needs stateful replacements paired across instances. That is its own small design. This design does make the result visible: the old claim appears under "deletes data" as soon as a deploy prunes it.
- **"Removed" in the package list when nothing is deleted** (`plan-says-removed-for-packages-it-will-not-delete`) is fixed by section 3.1, because an object that stays is a keep and is counted as one.

## 6. Options where the choice is real

### 6.1 Who decides a replace

| Option | How | Cost |
|---|---|---|
| **A. Declared fixed fields, compared between builds** (recommended) | Section 3.2. | A table to maintain. One new argument on `scope.mkCRD`. One new optional field in each revision entry. A missing entry behaves as today. |
| B. The server's refusal decides, for every object | Drop the orphan-set test in `apply_or_recreate`, and add phrases as they are found. | Smallest change, about 20 lines. The decision stays a match on wording, which CLAUDE.md "Fixing bugs" rules out. A webhook's refusal needs a phrase per operator. The plan learns of a replace only from the dry run, so `kix diff` cannot show it, and a kind the dry run cannot check gives a deploy that replaces without having said so. |
| C. The table lives in the CLI, and packages declare custom kinds | As A, with the built-in table in Rust. | Two owners for one kind of fact, as `holds_data` has today, with a test to keep them equal. A fix to the table needs a new Kix instead of a new library pin. Both ship together now, so the difference is small. It is still the second copy the housekeeping review counts under "one decision in several places". |

A is also the only option that lets a package say "replace this when it changes" for a reason the server never states, such as the arc controller deleting a runner set whose version label changed.

A later addition under A: a CRD can state a fixed field in its own schema, as a validation rule of the exact form `self == oldSelf`. The library could read those from the CRDs a package vendors, so that most custom kinds need no `replaceOnChange` at all. It is left out of the first build because webhook-enforced kinds such as DataVolume need the declaration anyway.

### 6.2 A replace that loses data

| Option | What happens | Cost |
|---|---|---|
| **A. Stop, under the stateful replacement rule** (recommended) | The deploy stops before it writes. `--accept-migrations` lets it through, as for a stateful replacement today. | No new flag and no new concept. It keeps an existing flag in use, which the maintainer may want gone (question 1). |
| B. Go ahead once the plan has shown it | Same as a prune: listed under "deletes data", repeated at the prompt. | One rule for every loss of data. A one-word edit to a storage class deletes a volume in any run that does not stop for a person: CI with `--yes`, and the operator. Kubernetes would have refused that edit. |
| C. Refuse at build time | The plan fails with an error and no way through. The user renames the object, which makes a new one beside the old. | The safest. It cannot serve an object whose name another system fixes, and it turns a deliberate "start empty" into two deploys. |

### 6.3 Where the per-object record lives

| Option | Cost |
|---|---|
| **A. In the revision entry, beside the applied hash** (recommended) | An additive change to cluster state. The object hash does not change, so upgrading re-applies nothing. An object's record exists only after the first deploy by the new Kix. |
| B. As an annotation on the live object, as `kix.run/rerun-hash` is | No change to revisions. It changes the hash of every Service and workload, so the first deploy after the upgrade writes most of the cluster again, and it puts back a per-object note of the kind doc 182 removed. |

## 7. Versioning

No change here needs a required stop. An older Kix reads the new revision entries by skipping the fields it does not know. That holds only if the installed `PackageInstanceRevision` CRD keeps those fields, and `revision-repair-deletes-what-a-pruning-crd-would-read` shows what happens when it does not. The record that adds them sets `state = true` and adds a fixture folder, and the build checks the downgrade path on kind before it merges.

| Change | Kind | Why |
|---|---|---|
| A change to a fixed field of an object that holds no data is carried out as a replace | `silent` | The same definition gives a different result with no error: the deploy used to stop, and now deletes and creates the object. A Deployment whose selector changes has a moment with no pods. |
| A replace that loses data stops with the stateful replacement text, where it stopped on the server's refusal | `changed` | Both stop. The message and the way through differ. |
| `replaceOnChange` on `scope.mkCRD` and `scope.mkCRDRef`, `kinds` on `importChart`, `whenRemoved` on builders | `added` | |
| `controller` required on `scope.mkCRD` and `scope.mkCRDRef` | `error` | An outside package that defines a kind fails to build until it sets it. The build error names the argument and carries the record's id. |
| A stateful chart package must answer `holdsData` for its kinds | `fixed` | The build already fails for such a package, with advice it cannot follow. |
| Plan text: the data section, the five change names, the summary line | `changed` | |
| Plan JSON fields and the `kept_declared` fate | `added` | |
| Deploy log: node kind `recreate` becomes `replace` | `silent` | A value is renamed. The deploy log's `SCHEMA_VERSION` moves. |
| VolumeSnapshot and VolumeSnapshotContent count as holding data | `changed` | A stateful package that swaps one for another now reaches the stateful replacement stop. |

The `silent` and `error` records need a minor release. 0.12 is the next one.

## 8. Build plan

### Phase 1: replace for objects that hold no data (the Service case)

One pull request, of medium size. After it, changing a Service to headless, a PriorityClass value, a binding's `roleRef`, or a Deployment's selector deploys with no manual step.

1. Library: `kix/lib/core/kind-facts.nix` with the fixed fields of Service, Deployment, DaemonSet, StatefulSet, PriorityClass, RoleBinding, ClusterRoleBinding, and StorageClass. `mkResource` writes the per-object record into the build. Unit tests beside `kix/lib/tests/units/holds-data.nix`.
2. Revision: `RevisionObject` gains the optional record, stored with the applied hash. A fixture folder for the cluster-state test.
3. Planner: `ChangeAction::Replace(manifest, ReplaceReason)` in `plan::decide`, with the rerun rule as one reason. A replace of an object that holds data is not carried out in this phase: the plan stops and names the field, in Kix's words in place of the server's.
4. Engine: `apply_or_recreate` replaces only what the plan says. The orphan-set branch and the `orphan_set` field of `NodeCtx` go. `delete_propagation_for` reads the table's "owned" column.
5. Dry run: a replace sends a dry-run delete only, and the object is listed as not checked.
6. Plan and deploy output, text and JSON, for a replace. The deploy log rename.
7. Tests: planner tests for each table row and for a missing record, engine tests with the scripted `ResourceIo`, and a kind test that turns a live Service headless and changes a Deployment's selector, then checks that no old ReplicaSet is left.
8. Docs: `reference/cli/plan.mdx`, `deploy.mdx`, `output-formats.mdx`, `cli/README.md`, and `kix/lib/architecture.md`.

### Phase 2: data

Three pull requests, each small.

1. **Every delete is judged, and the plan leads with the ones that lose data.** The three answers, the judgement from the live object for an orphan with no manifest, the data section, the prompt, the Markdown plan, and the reclaim policy for claims. `plan-prune-fate-delete-without-answer` is fixed here: an orphan the dry run did not reach gets no `delete` fate.
2. **Custom kinds.** `replaceOnChange` on `scope.mkCRD` and `scope.mkCRDRef`, `kinds` on `importChart`, and the snapshot kinds in the table. First users: DataVolume in the `cdi` package (`[ "spec" ]`) and the runner set in `arc`. A replace that loses data joins the stateful replacement stop.
3. **`whenRemoved = "keep"`**, with the Cilium package as its first user.

Skills to update with phase 2: `package-authoring`, `package-review`, and `kix-migration`. Docs: `reference/secrets-crds-and-rbac.mdx`, `reference/helm-and-imports.mdx`, and `reference/resources-and-out.mdx`.

### Phase 3: order

1. `controller` required, across the packages in this repository, with the `error` record.
2. The policy dependency for pods a controller makes.
3. Delete nodes in the scheduler (the ROADMAP item from doc 178). A replace becomes a delete node and a create node. Deletes that nothing depends on run before the applies.

Phase 3 changes no decision of phases 1 and 2. It changes when a delete runs and how it is logged.

## 9. Questions for the maintainer

Answered 2026-12-05: the maintainer accepted the recommendation on each question below.

1. **When an edit can only be made by deleting something that stores data and creating it empty, should Kix stop or go ahead?** Example: someone changes the storage class of a volume claim. Kubernetes cannot change that on a live claim, so the only way is to delete the claim, and its volume, and make a new empty one. You decided on 2026-12-04 that removing something from the definition deletes it without extra steps. This case differs in one way: the person edited a setting and did not remove anything. The proposal is that Kix stops before writing anything, explains what would be lost, and goes ahead only with the flag that a database swap already needs today (`--accept-migrations`). The alternative is that Kix shows it in the plan, marked as losing data, and goes ahead like any other change. **Recommended: stop.** If you would prefer to remove that flag everywhere, the same answer then applies to database swaps too.

2. **When an edit needs an object without data to be deleted and created again, may Kix do that with no extra step?** Example: changing which pods a Deployment selects. Kix would delete the Deployment and its pods, wait, and create it again, so the application is down for a short time. The plan says so in words before the deploy. Today the deploy stops and you delete the object by hand. **Recommended: yes, do it.** It is what you would do by hand, and the plan shows it first.

3. **Should the in-cluster operator delete things that store data without a person looking?** The operator deploys whatever is merged, and it always removes what left the definition. With this design the pull request comment shows "this deploy deletes data" at the top, and the operator's log repeats it, but nobody is asked at deploy time. The alternative is that the operator leaves such objects in place and reports them, and a person removes them with `kix gc`. **Recommended: the operator deletes them**, by the same rule as the command line. The merge is the approval.

4. **Should a package author be able to mark one object as "leave this on the cluster when the package is removed"?** One real case exists: a settings object that RKE2 merges into its own network plugin, where deleting it resets the cluster's networking. The proposal lets the package say so. Kix then shows the object as kept and never deletes it during a deploy. **Recommended: yes.** A follow-up question: should the person who writes the cluster definition be able to say the same about any object, for example a production database? That is a safety setting in the definition, which you may count as the kind of guard you do not want. **Recommended: not now.**

5. **Which word should Kix use: "replace" or "recreate"?** Terraform says "replace". Kix says "recreate" today in the deploy log's JSON, and uses "stateful workload replacement" for a different thing: one database object taking the place of another. The proposal is "replace" for "deleted and created again under the same name", in text and JSON, and "stateful migration" for the database swap, which is what the documentation already calls it. Renaming the JSON value is a breaking change for anyone who reads the deploy log. **Recommended: rename now**, while few programs read it.

6. **Should every package that defines its own resource type have to say which program handles it?** Kix deletes things in the reverse of the order it creates them. A package can already name the program (the operator) that handles its type, and then Kix removes the operator last, so it can finish its cleanup. Today naming it is optional. If it becomes required, a package outside this repository that defines a type fails to build until it names the program, or says there is none. **Recommended: required.** Doc 178 asked the same question and it was not answered.

7. **Is a list of "fields Kubernetes will not change", kept inside Kix, acceptable?** Kubernetes does not publish this list in a form a program can read, so Kix has to carry its own for the built-in types. If the list misses a field, the deploy stops as it does today and the fix is one line. If Kubernetes later allows a field to change, Kix deletes and creates an object when it no longer has to, until the list is updated. The alternative is to wait for Kubernetes to refuse and read its error text, which is what the code does now and is the reason the Service case fails. **Recommended: keep the list.**
