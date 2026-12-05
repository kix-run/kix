# 185: Replace as a planned change, and deletes that lose data

**Status:** Accepted 2026-12-05. Phase 1 shipped (kix#489, 2026-12-05). Phases 2 and 3 are open.
**Related:** `176_housekeeping_design_read.md` (theme 3, which this doc turns into a design), `178_deletion_has_a_lifecycle.md` (waiting for deletes, delete nodes, the `controller` declaration), `81_deploy_as_lifecycle_engine.md` section 5, `67_stateful_migration_orchestration.md`, `ROADMAP.md` ("Delete nodes in the scheduler", "Interleaved prune waves", "Name the controller in the remaining operator packages")
**Housekeeping phase 1 closed:** `headless-service-change-needs-manual-delete`, `priorityclass-value-change-fails-at-apply`, `selector-change-leaves-old-replicaset-running`, `conflict-on-rerun-job-stops-recreate`.
**Housekeeping still open here:** `datavolume-spec-change-halts-deploy`, `no-replace-on-change-for-custom-resources`, `dry-run-skips-checks-for-object-being-deleted` (in part), `prune-deletes-stateful-objects-unguarded`, `prune-has-no-per-object-keep`, `plan-prune-fate-delete-without-answer`, `orphan-without-manifest-not-marked-holds-data`, `chart-crd-handle-takes-no-holds-data`, `volume-snapshots-not-marked-as-holding-data`, `no-convention-orders-crs-before-operator-prune`, `prune-deletes-policies-before-operator-made-pods`, `prune-needs-successful-apply-to-free-capacity`.

All output text below is a sketch for the design. The copy pass writes the real wording later.

## 1. The problem

**A change that cannot be made in place.** Kubernetes refuses to change some fields of a live object, such as a Service's `spec.clusterIP` or a workload's `spec.selector`. Some operators refuse too, through a webhook (CDI refuses any change to a DataVolume's `spec`), or delete the object themselves when a field changes (the arc controller and a runner set's version label). The only way to make such a change is to delete the object and create it again.

**A delete that loses data.** A deploy that prunes deletes every object that left the build, including a PersistentVolumeClaim and a database custom resource. The plan lists them in the same list as a removed ConfigMap, with a `(holds data)` note at the end of the line.

## 2. What phase 1 built

Read the code for the details: `kix/lib/core/kind-facts.nix`, `cli/kix/src/plan/decide.rs`, and `ChangeAction::Replace` in `cli/kix/src/cluster/apply/mod.rs`.

- **Replace is a planned change.** `plan::decide` returns `ChangeAction::Replace(manifest, ReplaceReason)`, where the reason is a changed fixed field or the Job rerun rule. The engine replaces only what the plan shows. The deploy log calls the node kind `replace`.
- **The decision comes from declared fields, compared between builds.** `kind-facts.nix` lists the fixed fields of Service, Deployment, DaemonSet, ReplicaSet, StatefulSet, PriorityClass, RoleBinding, ClusterRoleBinding, StorageClass, PersistentVolumeClaim, and PersistentVolume, and what a replace does to owned pods and claims. Each revision stores a hash of those fields in `status.fixed`. A path whose hash differs from the stored one makes the change a replace. An object with no stored record is an update. The server's refusal text decides nothing.
- **Never delete what cannot be created again.** Before the delete, Kix sends the new object as a dry-run create under a temporary name. If Kubernetes refuses it, Kix deletes nothing.
- **A replace that loses data stops** with the stateful migration text, unless the deploy runs with `--accept-migrations`. The operator follows the same rule, and its acceptance applies only to the deploy that carried the flag.
- `kix plan`, `kix diff`, and the deploy prompt show each replace and the field that caused it. The JSON plan has a `replaces` list.

Housekeeping logged by phase 1: `nothing-to-apply-leaves-no-active-record`, `migrations-accepted-mark-outlives-its-deploy`.

## 3. Still to build

### 3.1 Custom kinds declare their fixed fields

A custom kind declares its fixed fields where it is defined, beside `holdsData`, `readiness`, and `controller`: `scope.mkCRD { ...; replaceOnChange = [ "spec" ]; }`, and the same on `scope.mkCRDRef`. The value is a list of field paths. It is a fact about the kind, so it is not accepted on a single object, the same rule `holdsData` follows. This also lets a package say "replace this when it changes" for a reason the server never states, such as the arc controller deleting a runner set whose version label changed.

`scope.helm.importChart` takes the same declarations per kind for the kinds a chart ships. Today it builds a handle for each CRD and takes no declarations, so their custom resources carry no mark, the plan prints `(may hold data: not declared)`, and a stateful package fails with advice it cannot follow.

```nix
scope.helm.importChart {
  # ...
  kinds.Cluster = { holdsData = true; replaceOnChange = [ "spec.storage.storageClass" ]; };
  kinds.Pooler = { holdsData = false; };
}
```

The answers apply to the handles and to the chart's own output of those kinds.

VolumeSnapshot and VolumeSnapshotContent join the table: fixed field `spec.source`, holds data, and the snapshot goes when `deletionPolicy` is `Delete`.

A later addition: a CRD can state a fixed field in its own schema, as a validation rule of the exact form `self == oldSelf`. The library could read those from the CRDs a package vendors, so that most custom kinds need no `replaceOnChange`. Webhook-enforced kinds such as DataVolume need the declaration anyway.

### 3.2 Every delete is judged, and the plan leads with the ones that lose data

The maintainer decided on 2026-12-04 that a prune deletes what left the build, with no typed name and no extra flag. So the design makes the line impossible to miss, and makes sure Kix never prints a delete it did not judge.

- Every orphan gets one of three answers: holds data, holds none, or **not known**, with the reason. Prune already reads each object before it deletes it, so an orphan with no manifest on the machine is judged from the live object.
- Where Kix can read what happens to the data, it says so. For a claim, it reads the volume's reclaim policy.
- An orphan the dry run did not reach gets no `delete` fate (`plan-prune-fate-delete-without-answer`).

`kix plan shop --prune`, text output. The data section comes first, because a reader who stops early should have read it.

```
This deploy deletes data (2):
  × PersistentVolumeClaim/uploads@shop          left the build. Its volume is deleted too (reclaim policy Delete).
  × SGCluster/orders-db@shop                    left the build. StackGres deletes the database it runs.

~ shop/api 2.3.0
    ± Deployment/api                 replace: spec.selector changes, and a live Deployment cannot change it.
- shop/cache
    × Deployment/cache               delete
    = HelmChartConfig/rke2-cilium    keep: the package says to keep it

Plan: 1 to create, 4 to update, 2 to replace, 5 to delete (2 lose data), 1 to keep
```

`kix deploy` repeats the count at the prompt, so that the last thing on the screen before the answer says what is lost:

```
This deploy deletes data: PersistentVolumeClaim/uploads@shop, SGCluster/orders-db@shop.
Proceed with deploy of 'shop'? [y/N]
```

With `--yes`, in CI, and in the operator, the same two parts go to the log. The Markdown plan (`kix diff -o markdown`) starts with the data section. No path asks for a name or a flag.

JSON, all additive: `summary` gains `deleted_with_data`. `prune[]` gains an optional `data`, `{ answer: yes|no|not_known, why, outcome }`, where `outcome` says what Kix read about the data's fate.

### 3.3 `whenRemoved = "keep"`

Some objects must outlive the package that made them. The Cilium package writes a `HelmChartConfig` that RKE2 merges into its own Cilium, and deleting it resets the cluster's network settings. The package states this on the object: `scope.mkResource { ...; whenRemoved = "keep"; }`. The revision entry records it at deploy time. The plan shows the object as kept with the reason, under a new prune fate `kept_declared`, and `kix gc` lists it with the same note so a person can still remove it. It is a builder argument, like `requires`, and adds no field to the manifest. A cluster-level "keep this object" was declined for now.

### 3.4 Delete order that knows about controllers

A replace and a prune use the same delete step, so they share one order.

1. **Every custom kind names its controller.** `controller` becomes required on `scope.mkCRD` and `scope.mkCRDRef`, with `null` for a package that ships only the type. Each custom resource is then created after its controller is ready and deleted before the controller goes. Packages that set `crRequires = [ self.operator ]` for this reason drop it.
2. **A policy outlives the pods it covers.** A custom kind already declares which pods its controller makes (`factBehavior` with `podSelector`). The graph adds a dependency from the custom resource to each policy that selects those pods, so the policy is applied first and deleted last.
3. **Deletes are nodes of the plan** (the open half of doc 178 phase 2). A replace becomes a delete node followed by a create node for the same object, and a prune delete is a delete node with no create. A delete node that nothing in the new build depends on can run before the applies and free CPU, memory, or a port for what is added (`prune-needs-successful-apply-to-free-capacity`).

Not covered: an owned object with `blockOwnerDeletion: false` that outlives its owner, and the StackGres webhook order, for which the team chose to accept a short window.

## 4. Out of scope

- **Switching a Deployment from RollingUpdate to Recreate** fails because Kubernetes keeps defaulted fields nobody owns. It belongs with `stale-list-items-survive-server-side-apply`.
- **KubeVirt taking `dataVolumeTemplates`** is a field ownership question. Doc 176 leans to ceding the list.
- **The ClickHouse operator recreating its Services** is the operator's own behaviour. The package should set `type: ClusterIP` in its service templates.
- **A renamed volume instance** (`renamed-volume-instance-swaps-to-empty-claim`) needs stateful replacements paired across instances. Phase 2 makes the result visible: the old claim appears under "deletes data".

## 5. Versioning of what is left

| Change | Kind | Why |
|---|---|---|
| `replaceOnChange` on `scope.mkCRD` and `scope.mkCRDRef`, `kinds` on `importChart`, `whenRemoved` on builders | `added` | |
| A stateful chart package must answer `holdsData` for its kinds | `fixed` | The build already fails for such a package, with advice it cannot follow. |
| VolumeSnapshot and VolumeSnapshotContent count as holding data | `changed` | A stateful package that swaps one for another now reaches the stateful migration stop. |
| Plan text: the data section and the summary line | `changed` | |
| Plan JSON `data` fields and the `kept_declared` fate | `added` | |
| `controller` required on `scope.mkCRD` and `scope.mkCRDRef` | `error` | An outside package that defines a kind fails to build until it sets it. The error names the argument and carries the record's id. Needs a minor release. |

## 6. Build plan

### Phase 1: replace for built-in kinds (shipped, kix#489, 2026-12-05)

See section 2.

### Phase 2: data

Three pull requests, each small.

1. **Every delete is judged, and the plan leads with the ones that lose data** (section 3.2).
2. **Custom kinds** (section 3.1). First users: DataVolume in the `cdi` package (`[ "spec" ]`) and the runner set in `arc`. A replace of a custom resource that loses data reaches the same stop as phase 1's.
3. **`whenRemoved = "keep"`** (section 3.3), with the Cilium package as its first user.

Skills to update with phase 2: `package-authoring`, `package-review`, and `kix-migration`. Docs: `reference/secrets-crds-and-rbac.mdx`, `reference/helm-and-imports.mdx`, and `reference/resources-and-out.mdx`.

### Phase 3: order

1. `controller` required, across the packages in this repository, with the `error` record.
2. The policy dependency for pods a controller makes.
3. Delete nodes in the scheduler (the ROADMAP item from doc 178). Deletes that nothing depends on run before the applies.

Phase 3 changes no decision of phases 1 and 2. It changes when a delete runs and how it is logged.

## 7. Decisions

The maintainer accepted every recommendation on 2026-12-05.

1. A replace that loses data stops, and `--accept-migrations` lets it through (built in phase 1).
2. A replace of an object without data happens with no extra step, once the plan has shown it (built in phase 1).
3. The operator deletes objects that hold data by the same rule as the command line. The merge is the approval.
4. A package may mark an object `whenRemoved = "keep"`. The cluster definition cannot, for now.
5. The word is "replace", in text and JSON, and "stateful migration" for one object with data taking the place of another (built in phase 1).
6. `controller` becomes required on every custom kind.
7. Kix keeps its own list of fixed fields for built-in kinds (built in phase 1).
