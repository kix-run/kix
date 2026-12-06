# 190: Who chooses a PostgreSQL extension's version

**Status:** Implemented (kix#541 and kix#547, 2026-12-06). Open questions are in `ROADMAP.md` § Open design questions.
**Related:** `kix/contracts/stable/postgresDatabase.nix`, `139_external_inputs_and_resolutions.md` (how requests differ from resolutions), `172_package_version_upkeep.md`
**Housekeeping:** Closes `2026-12-06-stackgres-offers-only-newest-extension-version`. Changes how `2026-12-06-stackgres-database-never-updates-extensions` will work, without closing it.

## 1. The problem

An application package requests PostgreSQL extensions from its database
dependency through `deps.database.config.extensions`. Today each entry is an
extension name or `{ name; version; }` with an exact version. Only `immich`
pins a version (`vchord` `1.1.1`).

An application package cannot know which exact version to request, because
the available versions depend on the database provider that the cluster
author chooses:

- **StackGres (`stackgres-database`):** When the operator stops offering a
  pinned version, it refuses to reconcile the entire `SGCluster`. That broke
  `vchord` `0.5.3` without any change in Kix, and `1.1.1` will break at the
  next VectorChord release.
- **CloudNativePG (`cnpg-database`):** The version must match what is built
  into the cluster's PostgreSQL image. Immich supports VectorChord
  `>=0.3 <2`, yet an image that ships `0.5.3` fails because `immich` pins
  `1.1.1`.
- **DB Operator (`db-operator-database`):** DB Operator cannot request an
  extension version, so Kix rejects every pinned version and `immich` cannot
  use `db-operator-database`.

An application knows the version range it supports, while the database server
determines which version is installed.

## 2. What each provider can do

| Provider | Extension source | Who decides the version |
|---|---|---|
| `stackgres-database` on `stackgres-cluster` (operator 1.19.7) | Downloaded by the operator from `extensions.stackgres.io` | StackGres operator, from the repository index when it resolves the request |
| `cnpg-database` on `cnpg-cluster` (operator 1.30) | PostgreSQL image or extension image (section 6) | Cluster author, by choosing the image |
| `db-operator-database` | Pre-installed on the server | Server default (`CREATE EXTENSION` runs without a version) |
| `kix.mkImport` | Pre-installed on the external server | Server administrator |

No provider installs an arbitrary version on demand.

**StackGres details** (from upstream `1.19.5` source and `index.json` on
2026-12-06): In `SGCluster`, `version` is optional and defaults to the newest
release. Channel names exist in the index, but they are stale, and StackGres
does not support version ranges. The operator writes the resolved version to
`spec.toInstallPostgresExtensions` and re-resolves extensions from an index
that it caches for seven days. Each entry in the index targets a single
PostgreSQL image build. In a live test, the operator rejected `0.5.3` with
`"available 1.1.1"`, so Kix cannot predict which older versions the operator
accepts. A missing version stops reconciliation of the entire `SGCluster`. In
addition, an extension update that replaces a shared library takes effect
only when the pod restarts
(`2026-12-06-stackgres-database-never-updates-extensions`). As a result, Kix
cannot know the StackGres extension version at build time, and pinning a
version does not make a StackGres cluster reproducible.

## 3. Options

- **A. Keep exact versions and check availability.** A build-time check would
  need a copy of the StackGres index, which goes out of date within days, and
  StackGres's rule for rejecting older versions is unknown. Package
  maintainers would still have to update the pinned version after every
  release, and pinned versions would still reject compatible CloudNativePG
  images.
- **B. Request extensions by name only.** Avoids all three provider failures,
  but leaves Immich's supported version range in a comment that Kix never
  checks.
- **C. Declare a version range in the application, and let the server choose
  the version.** Works like option B, and checks the range wherever Kix knows
  the installed version.
- **D. Host an extension mirror, or lock resolved versions in the project.**
  Requires much more infrastructure. Option C leaves room to add either
  later. Users who need a fixed StackGres extension version today can set
  `extensions.repositoryUrls` (in `sgConfig`) on `stackgres-operator` and
  `version` (in `extensions`) on the `stackgres-cluster` instance.

## 4. Decision: C

| Fact | Owner | Where it lives |
|---|---|---|
| Supported version range | Application package | `deps.database.config.extensions` |
| Installed version on the server | Cluster author or StackGres operator | `extensionVersions` on `cnpg-database`, `extensions[].version` on `stackgres-cluster`, or `out.extensions` on an import |
| Range-check logic | `postgresDatabase` contract | Single contract file that generates both the build-time check and the SQL check |

### Requesting extensions

```nix
deps.database = kix.contracts.postgresDatabase.helpers.requestExtensions [
  {
    name = "vchord";
    minVersion = "0.3";   # inclusive
    belowVersion = "2";   # exclusive
    source = "VECTORCHORD_VERSION_RANGE in server/src/constants.ts";
  }
  "uuid-ossp"
];
```

`requestExtensions` returns `{ config.extensions; assertions; }`, so the
request and its build-time check stay in sync. `minVersion` and `source`
follow the same convention as `meta.k8s.supported`. `belowVersion` is
exclusive to match how upstream projects write upper bounds (such as `<2`).
Bounds must be dot-separated integers so that `builtins.compareVersions` at
build time and `int[]` comparison in SQL sort them identically. When two
packages request the same extension, Kix intersects their ranges; if no
version satisfies both, the build fails and names both `source` values.

**`version` moves off the request.** A consumer's `config.extensions` merges
into the provider instance's own `extensions` option, so the provider cannot
tell whether a consumer or the cluster author set `version`. The contract's
request type therefore rejects `version` with an error ID that points to
`minVersion` and `belowVersion`, and the cluster author declares the
installed version on the server side:

- `cnpg-database` gains `extensionVersions = { vchord = "0.5.3"; }`. It sets
  `Database.spec.extensions[].version` and publishes `{ name; version; }` in
  `out.extensions`.
- `stackgres-cluster` keeps `extensions[].version` as a cluster-level setting
  outside the `postgresDatabase` contract.
- A `kix.mkImport` database lists `{ name; version; }` in `out.extensions`.

`out.extensions` keeps its current format: each entry is either an extension
name or `{ name; version; }` when the version is known at build time.

### What each provider does

- **At build time**, the `assertions` from `requestExtensions` fail when a
  requested extension is missing from `out.extensions`, or when a published
  `version` falls outside the allowed range. This replaces `immich`'s custom
  assertion and works for every provider that publishes a version.
- **`stackgres-database`** passes only extension names to the `SGCluster`.
  Its bootstrap Job runs `CREATE EXTENSION`, logs `extversion` from
  `pg_extension`, and checks each ranged request with SQL generated by the
  contract. If an installed version falls outside the allowed range, the Job
  exits with a code that `podFailurePolicy` marks as an immediate Job failure
  instead of retrying 20 times. `kix deploy` stops and reports the extension
  name, the installed version, the allowed range, and `source`.
- **`cnpg-database`** writes extension names to the `Database` resource,
  adding `version` for any extension listed in `extensionVersions`.
- **`db-operator-database`** writes only extension names to the `Database`
  resource and does not have `extensionVersions`.

### What a user sees

- Existing `immich` instances on StackGres stay on `vchord` `1.1.1` today:
  the generated `SGCluster` drops `version: 1.1.1`, and the StackGres
  operator resolves `1.1.1` until upstream publishes a newer release.
- `immich` now works with `db-operator-database` and with any CloudNativePG
  image that ships VectorChord `>=0.3 <2`.
- If StackGres resolves an extension version outside the application's range,
  `kix deploy` fails at the bootstrap Job with an error message. To fix it,
  upgrade the application package or point `stackgres-operator` at a custom
  extension repository.
- Setting `version` on an extension request or on `cnpg-database`'s
  `extensions` fails the build with an error ID and shows the replacement
  syntax.

### Is the cluster artifact still verifiable?

On CloudNativePG and imported databases, yes: the image digest and the
declared version pin the extension version. On StackGres, the cluster
definition pins only the version range, while the live cluster records the
resolved version in `spec.toInstallPostgresExtensions` and in the bootstrap
Job log. Without option D, StackGres offers no stronger guarantee, and the
`stackgres-cluster` documentation will state this limit.

### Upgrades

The future StackGres extension update tracked in
`2026-12-06-stackgres-database-never-updates-extensions` will not need a
target version: `ALTER EXTENSION ... UPDATE` upgrades to the server's default
version, and the same SQL range check runs afterward.

On CloudNativePG, the operator runs `ALTER EXTENSION ... UPDATE TO` only when
`Database.spec.extensions[].version` is set and differs from the installed
version (`updateDatabaseExtension` in
`internal/management/controller/database_controller_sql.go`, release 1.30).
When `version` is omitted, the operator creates the extension once and never
updates it. When a cluster author updates the PostgreSQL image and
`extensionVersions` together, that change both triggers the extension upgrade
and rechecks every consumer's version range.

## 5. Build plan

Steps 1 to 5 ship in one pull request; step 6 follows in a second pull
request.

| Step | Change |
|---|---|
| 1 | Update `postgresDatabase` contract: add the request type, `requestExtensions`, range merging, shared build-time and SQL range checks, the `version` refusal error ID, and unit tests. |
| 2 | Switch `immich` to `requestExtensions` with the `vchord` range, and remove its custom assertion and version-pin comment. |
| 3 | Accept the contract's request type in `stackgres-database`, `cnpg-database`, and `db-operator-database`, stripping range fields before rendering manifests. Add `extensionVersions` to `cnpg-database`. |
| 4 | Update the `stackgres-database` bootstrap Job to log `extversion`, run the generated SQL range check, and fail immediately through `podFailurePolicy`. Verify on kind that an out-of-range version fails `kix deploy`. |
| 5 | Update documentation (`dependency-contracts.mdx`, the DB Operator guide, and package reference pages), the package-authoring and package-review skills, housekeeping entries, and an `error` change record. |
| 6 | In a second pull request, add CloudNativePG extension image support to `cnpg-cluster` (section 6). |

**Change kind:** `error` (for steps 1 to 5). Because `postgresDatabase` is a
stable contract and setting `version` on a request now fails the build, the
pull request requires an `error` change record. Existing `immich` instances
on StackGres also drop `version: 1.1.1` from their `SGCluster` manifest,
which requires no user action.

## 6. CloudNativePG extension images

CloudNativePG 1.27 added `Cluster.spec.postgresql.extensions` (upstream
#7991), which mounts each extension from its own read-only OCI image volume
and exposes it through PostgreSQL's `extension_control_path`. CloudNativePG
1.29 also added extension support to `ImageCatalog`. Extension image volumes
require:

- PostgreSQL 18 or newer (`cnpg-cluster` defaults to `18.7-standard-trixie`).
- Kubernetes `ImageVolume` support: beta and disabled by default in
  Kubernetes 1.33 and 1.34, enabled by default in 1.35, and generally
  available in 1.36.
- containerd 2.1 or newer, or CRI-O 1.31 or newer.

CloudNativePG publishes extension images for its `minimal` base images at
`ghcr.io/cloudnative-pg/<extension>:<extension version>-<timestamp>-<pg>-<distro>`,
along with rolling tags such as `pgvector:0.8.1-18-trixie`. Published
extensions include pgAudit, pgvector, PostGIS, pgRouting, TimescaleDB
(Apache 2), pg_ivm, wal2json, and pg_crash. No standalone VectorChord
extension image exists yet; TensorChord ships VectorChord only inside full
PostgreSQL images (`cloudnative-vectorchord`), so `immich` still requires a
PostgreSQL image with VectorChord built in.

**Planned Kix support** (step 6): `cnpg-cluster` gains an `extensions` option
of `[ { name; image; version; } ]`.

- `image` takes a tag and a digest (which may be left null when unresolved);
  Kix pins both by convention, like every other image, and pinning the digest
  keeps the cluster artifact verifiable. `cnpg-cluster` renders `extensions`
  into `spec.postgresql.extensions` and rejects
  `extraSpec.postgresql.extensions` alongside it.
- `version` declares the extension version inside that image, so the version
  is stated in one place. `cnpg-cluster` publishes `{ name; version; }` in
  `out.extensions`, and `cnpg-database` copies that version into
  `Database.spec.extensions[].version` and its own `out.extensions`. That
  lets Kix check consumer version ranges at build time and tells
  CloudNativePG to update the extension when the image changes.
  `cnpg-database` rejects any `extensionVersions` entry that duplicates an
  extension version already declared on `cnpg-cluster`.
- When `extensions` is set, Kix rejects PostgreSQL versions older than 18,
  rejects clusters with `k8sVersion` older than 1.33, and warns on Kubernetes
  1.33 and 1.34 because `ImageVolume` is disabled unless an administrator
  enables the feature gate. When `k8sVersion` is unset, Kix does not guess;
  the package documentation lists the Kubernetes and container runtime
  requirements. Although Kix's minimum Kubernetes version is 1.30, image
  volumes are generally available across Kix's supported Kubernetes window
  (1.36 and 1.37).

Kix's current pinned versions already meet these requirements:
`cnpg-operator` is at 1.30 (1.27 or newer is required) and `cnpg-cluster`
defaults to PostgreSQL 18.7. Published extension images such as pgvector and
PostGIS work immediately, while `immich` waits on an upstream VectorChord
extension image.

## 7. Rejected variations on C

- **A single range string (`">=0.3 <2"`).** Requires writing a version-range
  parser in both Nix and SQL.
- **Keeping `version` on requests and rejecting it only when set by a
  consumer.** Because the module system merges consumer and cluster
  definitions into the same `extensions` option, the provider would have to
  inspect definition file names to tell who set `version`.
- **Requiring `extensionVersions` on `cnpg-database` for ranged requests.**
  The PostgreSQL image digest already pins the extension version, and Immich
  checks its own supported range at startup.
- **Using the StackGres `stable` channel.** Channel entries in the StackGres
  index are stale, and `vchord` defines no channel.
- **Checking the version range in an application init container.** Every
  consumer package would repeat the same SQL check, whereas
  `stackgres-database` already runs SQL in its bootstrap Job as the
  PostgreSQL superuser.

## 8. Out of scope

- Guaranteeing the same StackGres extension version regardless of deploy date
  (requires option D).
- Running deploy-time version checks on CloudNativePG and DB Operator,
  neither of which runs a Kix bootstrap Job.
- Updating extensions in existing StackGres databases
  (`2026-12-06-stackgres-database-never-updates-extensions`).
