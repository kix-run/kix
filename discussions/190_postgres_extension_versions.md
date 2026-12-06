# 190: Who chooses a PostgreSQL extension's version

**Status:** Decided: option C (maintainer, 2026-12-06). Building.
**Related:** `kix/contracts/stable/postgresDatabase.nix`, `139_external_inputs_and_resolutions.md` (how requests differ from resolutions), `172_package_version_upkeep.md`
**Housekeeping it closes:** `2026-12-06-stackgres-offers-only-newest-extension-version`. It changes how `2026-12-06-stackgres-database-never-updates-extensions` would work without closing it.

## 1. The problem

An application package requests PostgreSQL extensions from its database
dependency through `deps.database.config.extensions`. Each entry is a name
or `{ name; version; }` with an exact version. Only `immich` pins one
(`vchord` `1.1.1`). It cannot know the right version, because the versions
on offer depend on the database server, and the cluster author picks the
provider:

- **StackGres (`stackgres-database`):** when the operator stops offering a
  pinned version, it refuses to reconcile the whole `SGCluster`. That broke
  `vchord` `0.5.3` with no change in Kix, and `1.1.1` breaks at the next
  VectorChord release.
- **CloudNativePG (`cnpg-database`):** the version must be the one built into
  the cluster's image. Immich accepts VectorChord `>=0.3 <2`, yet an image
  that ships `0.5.3` fails because `immich` pins `1.1.1`.
- **DB Operator (`db-operator-database`):** cannot ask for a version, so it
  refuses every pin, and `immich` cannot use it.

The application knows the range it supports. The server decides what is
installed.

## 2. What each provider can do

| Provider | Extension source | Who decides the version |
|---|---|---|
| `stackgres-database` on `stackgres-cluster` (operator 1.19.7) | The operator downloads it from `extensions.stackgres.io` | The operator, from the repository's contents on the day it resolves the request |
| `cnpg-database` on `cnpg-cluster` (operator 1.30) | The operand image, or an extension image (section 6) | The cluster author, by choosing the image |
| `db-operator-database` | Installed on the server | Nobody (`CREATE EXTENSION` runs without a version) |
| `kix.mkImport` | Installed on the external server | The server's administrator |

No provider installs an arbitrary version on demand.

**StackGres** (upstream source at `1.19.5`, and `index.json` on 2026-12-06):
`version` is optional and defaults to the newest. Channel names exist but are
stale, and there are no ranges. The operator writes the resolved version to
`spec.toInstallPostgresExtensions` and resolves it again from an index it
caches for seven days. Each version in the index targets one image build,
and a live test refused `0.5.3` ("available 1.1.1"), so Kix cannot predict
which older versions the operator accepts. A missing version stops the whole
`SGCluster`. An update that replaces a shared library is installed only when
the pod restarts (`2026-12-06-stackgres-database-never-updates-extensions`).
So Kix cannot know the StackGres version at build time, and a pin does not
make a StackGres cluster reproducible.

## 3. Options

- **A. Keep exact versions and check availability.** A build-time check needs
  a copy of the StackGres index, stale within days, and the rejection rule is
  unknown. The pin still needs a bump after every release and still rejects
  compatible CloudNativePG images.
- **B. Request by name only.** Fixes all three failures, but Immich's range
  stays in a comment that Kix never checks.
- **C. The application declares a range, and the server chooses the
  version.** Option B, plus a check of the range wherever a version is known.
- **D. Host an extension mirror, or lock resolved versions in the project.**
  Far more machinery. Option C does not block either later. A user who needs
  a fixed StackGres version today sets `extensions.repositoryUrls` on
  `stackgres-operator` and `version` on the `stackgres-cluster` instance.

## 4. Decision: C

| Fact | Owner | Where it lives |
|---|---|---|
| The range the application accepts | Application package | `deps.database.config.extensions` |
| The version installed on the server | Cluster author, or the StackGres operator | `cnpg-database`'s `extensionVersions`, `stackgres-cluster`'s `extensions[].version`, an import's `out.extensions` |
| What "in range" means | `postgresDatabase` contract | One file, which renders both the Nix check and the SQL check |

### A request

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
request and its build-time check cannot drift apart. `minVersion` and
`source` match `meta.k8s.supported`. `belowVersion` is exclusive because
upstream ranges are written that way (`<2`). Bounds are dot-separated
integers, so Nix's `builtins.compareVersions` and SQL's `int[]` comparison
order them the same way. Two requests for one name merge by intersecting
their ranges, and an empty intersection fails the build naming both sources.

**`version` moves off the request.** A consumer's `config.extensions` merges
into the provider instance's own `extensions` option, so the provider cannot
tell a consumer's `version` from the cluster author's. The contract's request
type therefore refuses `version` with an error id that names
`minVersion`/`belowVersion`, and the author states the installed version on
the server side:

- `cnpg-database` gains `extensionVersions = { vchord = "0.5.3"; }`. It sets
  `Database.spec.extensions[].version` and publishes `{ name; version; }` in
  `out.extensions`.
- `stackgres-cluster` keeps `extensions[].version`. It is a cluster setting,
  not a `postgresDatabase` request.
- An import lists `{ name; version; }` in its `out.extensions`.

`out.extensions` keeps its shape: a name, or `{ name; version; }` when a
version is known at build time.

### What each provider does

- **At build time**, the `assertions` from `requestExtensions` fail when a
  requested name is missing from `out.extensions`, or when a published
  `version` falls outside the range. This replaces `immich`'s own assertion,
  and works for every provider that publishes a version.
- **`stackgres-database`** forwards names only to the `SGCluster`. Its
  bootstrap Job runs `CREATE EXTENSION`, logs `extversion` from
  `pg_extension`, and checks each ranged request with SQL that the contract
  renders. Out of range, the Job exits with a code that its
  `podFailurePolicy` turns into a failed Job at once, so the deploy stops
  with the extension, the installed version, the range, and `source`,
  without 20 retries.
- **`cnpg-database`** writes names, plus `version` from `extensionVersions`.
- **`db-operator-database`** writes names. It has no `extensionVersions`.

### What a user sees

- `immich` on StackGres keeps `vchord` `1.1.1`: the `SGCluster` loses
  `version: 1.1.1`, and the operator resolves `1.1.1` until a newer release.
- `immich` runs on any CloudNativePG image with VectorChord `>=0.3 <2`, and
  on `db-operator-database`.
- When StackGres resolves a version outside the range, `kix deploy` fails at
  the bootstrap Job with a Kix message. The fixes are upgrading the
  application or a custom extension repository.
- A request or `cnpg-database` instance that sets `version` fails the build
  with the error id and the new form.

### Is the cluster artifact still verifiable?

On CloudNativePG and imports, yes: the image digest and the stated version
pin it. On StackGres, the definition pins the range, and the live cluster
records the version in `spec.toInstallPostgresExtensions` and the Job's log.
That is all StackGres offers short of option D, and the `stackgres-cluster`
docs say so.

### Upgrades

The planned StackGres update in
`2026-12-06-stackgres-database-never-updates-extensions` needs no target
version: `ALTER EXTENSION ... UPDATE` moves to what the server now has, and
the same SQL range check follows.

On CloudNativePG the operator runs `ALTER EXTENSION ... UPDATE TO` only when
`Database.spec.extensions[].version` is set and differs from the installed
version (`updateDatabaseExtension` in
`internal/management/controller/database_controller_sql.go`, release 1.30).
With `version` unset it creates the extension and never updates it. So a
cluster author who changes the image also changes `extensionVersions`, and
that one edit both updates the extension and rechecks the ranges.

## 5. Build plan (one pull request)

| Step | Change |
|---|---|
| 1 | Contract: the request type, `requestExtensions`, range merging, the Nix check and the SQL renderer in one file, and the `version` refusal with an error id. Unit tests. |
| 2 | `immich`: one `requestExtensions` call with the `vchord` range. Its assertion and pin comment go. |
| 3 | `stackgres-database`, `cnpg-database`, `db-operator-database`: take the contract's request type and strip the range fields before rendering. `cnpg-database` gains `extensionVersions`. |
| 4 | `stackgres-database` Job: log `extversion`, run the rendered SQL check, and fail fast through `podFailurePolicy`. Test on kind: an out-of-range request fails the deploy. |
| 5 | Docs (`dependency-contracts.mdx`, the DB Operator guide, the package pages), the package-authoring and package-review skills, the housekeeping entries, and an `error` change record. |
| 6 | A second pull request: CloudNativePG extension images on `cnpg-cluster` (section 6). |

**Change kind:** `error`. `postgresDatabase` is stable, and a request with
`version` now fails the build. Every `immich` on StackGres also drops
`version: 1.1.1` from its `SGCluster`, which needs no action.

## 6. CloudNativePG extension images

CloudNativePG 1.27 added `Cluster.spec.postgresql.extensions` (upstream
#7991): each extension is its own OCI image, mounted read-only as a
Kubernetes image volume and found through PostgreSQL's
`extension_control_path`. Since 1.29 an `ImageCatalog` can list them too.
It needs:

- PostgreSQL 18 or newer. `cnpg-cluster` defaults to `18.7-standard-trixie`.
- The `ImageVolume` feature: beta and off in Kubernetes 1.33 and 1.34, on by
  default in 1.35, and GA in 1.36.
- containerd 2.1 or newer, or CRI-O 1.31 or newer.

CloudNativePG publishes extension images built on its `minimal` images, named
`ghcr.io/cloudnative-pg/<extension>:<extension version>-<timestamp>-<pg>-<distro>`
with rolling tags such as `pgvector:0.8.1-18-trixie`: pgAudit, pgvector,
PostGIS, pgRouting, TimescaleDB (Apache 2), pg_ivm, wal2json, and pg_crash.
There is no VectorChord image. TensorChord publishes full operand images with
VectorChord built in (`cloudnative-vectorchord`), not an extension-only
image, so `immich` still needs an operand image with VectorChord baked in.

**What Kix does now** (a pull request after the range check): an
`extensions` option on `cnpg-cluster`, `[ { name; image; version; } ]`.

- `image` is pinned like every other image in Kix, by tag and digest, so the
  artifact stays verifiable. The package renders it into
  `spec.postgresql.extensions`, and refuses `extraSpec.postgresql.extensions`
  beside it.
- `version` is the extension version the image ships, and the only place it
  is stated. `cnpg-cluster` publishes `{ name; version; }` in
  `out.extensions`. `cnpg-database` fills `Database.spec.extensions[].version`
  from it and publishes it, so a consumer's range is checked when Kix builds,
  and the operator updates the extension after a new image. `cnpg-database`
  refuses an `extensionVersions` entry for an extension the cluster states a
  version for.
- The build refuses PostgreSQL older than 18. It also refuses a cluster whose
  `k8sVersion` is older than 1.33, and warns on 1.33 and 1.34, where the
  `ImageVolume` feature gate is off unless the administrator turns it on.
  When `k8sVersion` is unset, Kix does not guess: the package docs state the
  Kubernetes and container runtime requirements. Kix's minimum is 1.30, but
  its support window (1.36 and 1.37) has image volumes GA.

Nothing in Kix's pins blocks this: the operator is 1.30 (the feature needs
1.27) and the default image is PostgreSQL 18.7. Immich gains nothing yet,
because no VectorChord extension image exists. pgvector, PostGIS, and the
other published images work today.

## 7. Rejected variations on C

- **One range string (`">=0.3 <2"`).** It needs a parser in Nix and in SQL.
- **`version` on requests, refused only when a consumer sets it.** The module
  system merges both sources into one option, so the provider would have to
  read definition file names to tell them apart.
- **Requiring `extensionVersions` on `cnpg-database` for ranged requests.**
  The image digest already pins the version, and Immich checks its own
  range at startup.
- **The `stable` channel on StackGres.** Stale, and `vchord` has none.
- **A range check in an application init container.** It would repeat the
  same SQL in every consumer, where `stackgres-database` already runs SQL as
  the superuser.

## 8. Out of scope

- The same StackGres version on every deploy date (option D only).
- Deploy-time checks on CloudNativePG and DB Operator, which run no Job.
- Updating extensions in existing StackGres databases
  (`2026-12-06-stackgres-database-never-updates-extensions`).
