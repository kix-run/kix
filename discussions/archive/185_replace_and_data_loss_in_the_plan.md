# 185: Replace as a planned change, and deletes that lose data

**Status:** Implemented. Phase 1 shipped in kix#489 (2026-12-05). Phase 2 shipped in kix#524 (section 3.1), kix#516 (section 3.2), and kix#525 (section 3.3). Phase 3 shipped in kix#529 (item 1), kix#531 (item 2), and kix#540 (item 3, `kix deploy --prune-first`). On 2026-12-06, the maintainer decided to keep pruning after applying changes by default and add `--prune-first` (section 8). Delete nodes in the scheduler are not planned. Open questions are in `ROADMAP.md` § Open design questions ("Replace and delete ordering, what doc 185 left open").
**Related:** `176_housekeeping_design_read.md` (theme 3, which this doc turns into a design), `178_deletion_has_a_lifecycle.md` (waiting for deletes, delete nodes, the `controller` declaration), `81_deploy_as_lifecycle_engine.md` section 5, `67_stateful_migration_orchestration.md`, `ROADMAP.md` ("Delete nodes in the scheduler", "Interleaved prune waves", "Name the controller in the remaining operator packages")
**Housekeeping phase 1 closed:** `headless-service-change-needs-manual-delete`, `priorityclass-value-change-fails-at-apply`, `selector-change-leaves-old-replicaset-running`, `conflict-on-rerun-job-stops-recreate`.
**Housekeeping still open:** `datavolume-spec-change-halts-deploy`, `no-replace-on-change-for-custom-resources`, `dry-run-skips-checks-for-object-being-deleted` (in part), `prune-deletes-stateful-objects-unguarded`, `prune-has-no-per-object-keep`, `plan-prune-fate-delete-without-answer`, `orphan-without-manifest-not-marked-holds-data`, `chart-crd-handle-takes-no-holds-data`, `volume-snapshots-not-marked-as-holding-data`, `no-convention-orders-crs-before-operator-prune`, `prune-deletes-policies-before-operator-made-pods`, `prune-needs-successful-apply-to-free-capacity`.

All output text below is a sketch for the design. The copy pass writes the real wording later.

## 1. The problem

**A change that cannot be made in place.** Kubernetes refuses to change some fields on a live object, such as a Service's `spec.clusterIP` or a workload's `spec.selector`. Some operators do the same through a webhook (CDI rejects any change to a DataVolume's `spec`), or delete the object themselves when a field changes (the ARC controller deletes a runner set when its version label changes). The only way to apply such a change is to delete the object and create it again.

**A delete that loses data.** `kix deploy --prune` deletes every object removed from the build, including PersistentVolumeClaims and database custom resources. Today the plan lists them alongside removed ConfigMaps, with only a `(holds data)` note at the end of the line.

## 2. What phase 1 built

See `kix/lib/core/kind-facts.nix`, `cli/kix/src/plan/decide.rs`, and `ChangeAction::Replace` in `cli/kix/src/cluster/apply/mod.rs` for full details.

- **Replace is a planned change.** `plan::decide` returns `ChangeAction::Replace(manifest, ReplaceReason)` when an immutable field changes or a Job matches the rerun rule. The engine replaces only objects marked for replacement in the plan. In the deploy log, the node kind is `replace`.
- **The decision comes from declared fields, compared between builds.** `kind-facts.nix` lists immutable fields for Service, Deployment, DaemonSet, ReplicaSet, StatefulSet, PriorityClass, RoleBinding, ClusterRoleBinding, StorageClass, and PersistentVolumeClaim, whether a kind holds data (including PersistentVolume), and what replacing an object does to its pods and volume claims. Each revision stores a hash of each immutable field in `status.fixed`. When a field's hash differs from the stored hash, Kix plans a replacement. Objects with no stored record are updated in place. Kix does not parse Kubernetes error text to decide.
- **Never delete what cannot be created again.** Before deleting the live object, Kix dry-run creates the replacement under a temporary name. If Kubernetes rejects it, Kix leaves the live object untouched.
- **A replace that loses data stops** unless `--accept-migrations` is passed, using the same gate as stateful migrations. The Kix operator follows the same rule, and that approval applies only to the deploy or rollback that carried the flag.
- `kix plan`, `kix diff`, and the deploy preview list each replaced object and the changed fields. The JSON plan includes a top-level `replaces` list.

Housekeeping logged by phase 1: `nothing-to-apply-leaves-no-active-record`, `migrations-accepted-mark-outlives-its-deploy`.

## 3. Still to build

### 3.1 Custom kinds declare their immutable fields

A custom kind declares its immutable fields where the kind is defined, alongside `holdsData`, `readiness`, and `controller`: `scope.mkCRD { ...; replaceOnChange = [ "spec" ]; }`, and the same on `scope.mkCRDRef`. `replaceOnChange` takes a list of field paths. Because this applies to the kind as a whole, Kix does not accept it on individual resources, matching `holdsData`. Packages can also use `replaceOnChange` when an operator requires replacement without a Kubernetes API error, such as the ARC controller deleting a runner set when its version label changes.

`scope.helm.importChart` accepts the same per-kind declarations for CRDs shipped in a chart. Today `importChart` creates a handle for each CRD without taking declarations, so those custom resources have no `holdsData` setting, the plan prints `(may hold data: not declared)`, and stateful packages fail the build with advice they cannot follow.

```nix
scope.helm.importChart {
  # ...
  kinds.Cluster = { holdsData = true; replaceOnChange = [ "spec.storage.storageClass" ]; };
  kinds.Pooler = { holdsData = false; };
}
```

The answers apply to the handles and to the chart's own output of those kinds.

VolumeSnapshot and VolumeSnapshotContent are added to `kind-facts.nix`: `spec.source` is immutable, both hold data, and deleting one deletes the snapshot when `deletionPolicy` is `Delete`.

Later option: a CRD can declare immutable fields in its own schema using `self == oldSelf` validation rules. The Kix library could read those rules from vendored CRDs so most custom kinds do not need `replaceOnChange`. Kinds enforced by webhooks, such as DataVolume, still need `replaceOnChange`.

### 3.2 Classify every delete for data loss, and list data-losing deletes first

On 2026-12-04, the maintainer decided that `--prune` deletes removed objects without asking for the object's name or an extra flag. Instead, Kix classifies every deleted object before printing the plan and puts data-losing deletes at the top so they cannot be missed.

- Every orphan gets one of three classifications: holds data, holds no data, or **not known** (with the reason). Because prune already reads each object before deleting it, orphans with no local manifest are classified from the live object.
- When Kix can determine what happens to the underlying storage, it reports that too (for a PersistentVolumeClaim, it reads the PersistentVolume's reclaim policy).
- Orphans that the dry run did not check do not receive the `delete` fate (`plan-prune-fate-delete-without-answer`).

Text output of `kix plan shop --prune` puts the data-loss section first so a reader who stops scanning early still sees it:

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

`kix deploy` repeats those objects right above the confirmation prompt, so they are the last lines on screen before you answer:

```
This deploy deletes data: PersistentVolumeClaim/uploads@shop, SGCluster/orders-db@shop.
Proceed with deploy of 'shop'? [y/N]
```

With `--yes`, in CI, and in the operator, Kix logs the same lines. Markdown output (`kix diff -o markdown`) also starts with the data-loss section. None of these paths require typing an object name or passing an extra flag.

Additive JSON fields: `summary` adds `deleted_with_data`, and `prune[]` adds an optional `data` object (`{ answer: yes|no|not_known, why, outcome }`), where `outcome` describes what happens to the underlying data.

### 3.3 `whenRemoved = "keep"`

Some objects must outlive the package that created them. For example, the Cilium package writes a `HelmChartConfig` that RKE2 merges into its built-in Cilium installation, and deleting it resets the cluster's networking. A package can mark such a resource with `scope.mkResource { ...; whenRemoved = "keep"; }`. Like `requires`, `whenRemoved` is a builder argument and adds no field to the rendered manifest; Kix records it in the revision entry at deploy time. The plan shows the object as kept with its reason under the new prune fate `kept_declared`, and `kix gc` lists it with the same note so an operator can still delete it manually. Cluster-level per-object keep settings were deferred for now.

### 3.4 Controller-aware delete order

Replacements and prunes share the same delete step and ordering rules:

1. **Every custom kind names its controller.** `controller` becomes required on `scope.mkCRD` and `scope.mkCRDRef` (or `null` when a package installs only the CRD). Kix then creates each custom resource after its controller is ready and deletes it before removing the controller. Packages that set `crRequires = [ self.operator ]` only for ordering can remove it.
2. **Network policies outlive the pods they select.** Custom kinds already declare which pods their controller creates (`factBehavior` with `podSelector`). Kix adds a graph dependency from the custom resource to each policy selecting those pods, so the policy is applied first and deleted last.
3. **`kix deploy --prune-first`.** By default, Kix prunes removed objects after applying changes, so a renamed object keeps serving until its replacement is ready. Passing `--prune-first` runs the entire prune step before applying changes, freeing CPU, memory, or ports for new workloads in one deploy (`prune-needs-successful-apply-to-free-capacity`). The plan lists which objects will be deleted before Kix applies changes. See section 8 for why delete nodes in the scheduler (doc 178 phase 2) are deferred.

Out of scope here: owned objects with `blockOwnerDeletion: false` that outlive their owner, and StackGres webhook teardown ordering (where the team accepted a brief window).

## 4. Out of scope

- **Switching a Deployment from RollingUpdate to Recreate** fails because Kubernetes keeps defaulted fields nobody owns. It belongs with `stale-list-items-survive-server-side-apply`.
- **KubeVirt taking `dataVolumeTemplates`** is a field ownership question. Doc 176 leans to ceding the list.
- **The ClickHouse operator recreating its Services** is the operator's own behaviour. The package should set `type: ClusterIP` in its service templates.
- **A renamed volume instance** (`renamed-volume-instance-swaps-to-empty-claim`) requires pairing stateful replacements across instances. Phase 2 surfaces the data loss by listing the old claim under "This deploy deletes data".

## 5. Versioning for remaining work

| Change | Kind | Why |
|---|---|---|
| `replaceOnChange` on `scope.mkCRD` and `scope.mkCRDRef`, `kinds` on `importChart`, `whenRemoved` on builders | `added` | |
| A stateful chart package must answer `holdsData` for its kinds | `fixed` | The build already fails for such a package, with advice it cannot follow. |
| VolumeSnapshot and VolumeSnapshotContent count as holding data | `changed` | A stateful package that swaps one for another now reaches the stateful migration stop. |
| Plan text: data-loss section and summary line | `changed` | |
| Plan JSON `data` fields and `kept_declared` fate | `added` | |
| `controller` required on `scope.mkCRD` and `scope.mkCRDRef` | `error` | External packages that define a CRD fail to build until they set `controller`. The error names `controller` and includes the change record ID. Requires a minor release. |

## 6. Build plan

### Phase 1: replace for built-in kinds (shipped, kix#489, 2026-12-05)

See section 2.

### Phase 2: data

Three pull requests, each small.

1. **Classify every delete for data loss, and list data-losing deletes first** (section 3.2).
2. **Custom kinds** (section 3.1). First adopters: DataVolume in `cdi` (`[ "spec" ]`) and the runner set in `arc`. Data-losing replacements of custom resources use the same `--accept-migrations` stop as phase 1.
3. **`whenRemoved = "keep"`** (section 3.3), starting with the Cilium package.

Skills to update with phase 2: `package-authoring`, `package-review`, and `kix-migration`. Docs: `reference/secrets-crds-and-rbac.mdx`, `reference/helm-and-imports.mdx`, and `reference/resources-and-out.mdx`.

### Phase 3: order

1. `controller` required, across the packages in this repository, with the `error` record.
2. The policy dependency for pods a controller makes.
3. `kix deploy --prune-first` (section 3.4 item 3), with an `added` change record, the CLI surface snapshot, and a kind test that frees capacity on a full cluster in one deploy.

Phase 3 keeps all replacement, data-loss, and retention rules from phases 1 and 2. Items 1 and 2 add dependency ordering, and pruning still runs after applying changes unless you pass `--prune-first`.

## 7. Decisions

The maintainer approved all seven recommendations on 2026-12-05:

1. Replacements that delete stored data stop the deploy unless `--accept-migrations` is passed (shipped in phase 1).
2. Replacements that do not lose data proceed without an extra flag once shown in the plan (shipped in phase 1).
3. The operator deletes removed data-holding objects under the same rule as the CLI; merging the change is the approval.
4. Packages can set `whenRemoved = "keep"` on a resource; cluster definitions cannot, for now.
5. Kix uses "replace" in text and JSON for deleting and recreating the same object, and "stateful migration" when one data-holding object replaces another (shipped in phase 1).
6. `controller` becomes required on every custom kind.
7. Kix maintains its own table of immutable fields for built-in kinds (shipped in phase 1).

## 8. Decision on when pruning runs

Pruning removed objects before applying changes frees CPU, memory, or ports for new workloads in the same deploy. However, Kix cannot tell a rename from a removal. If Kix pruned first by default, renaming a Deployment or Service (or swapping one ingress controller for another) would delete the old resource before its replacement was ready, causing an outage.

On 2026-12-06, the maintainer decided to keep pruning after applying changes by default and add `kix deploy --prune-first`. By default, renamed resources stay up until their replacements are ready; on a full cluster, passing `--prune-first` frees capacity in a single deploy. Because `--prune-first` runs the entire prune step as one block before applying changes, it does not need delete nodes in the scheduler. The plan lists which objects will be deleted before Kix applies changes.

Rejected alternatives:

- **Prune objects before applying changes whenever nothing in the new build depends on them:** every rename causes an outage, with no flag to avoid it.
- **Prune first only when an entire package instance leaves the build:** swapping one package for another still causes an outage, and you cannot tell from the cluster definition alone which rule applies.

Delete nodes in the scheduler remain deferred until Kix must finish a specific delete before a specific apply, such as deleting an old Service before applying a new one with the same NodePort (`ROADMAP.md`, "Interleaved prune waves").
