# 190: Who chooses a PostgreSQL extension's version

**Status:** Draft. Decision required (section 8).
**Related:** `kix/contracts/stable/postgresDatabase.nix`, `139_external_inputs_and_resolutions.md` (how requests differ from resolutions), `172_package_version_upkeep.md`
**Housekeeping it would close:** `2026-12-06-stackgres-offers-only-newest-extension-version` (in kix#536). Changes how `2026-12-06-stackgres-database-never-updates-extensions` would work without closing it.

## 1. The problem

An application package requests PostgreSQL extensions from its database
dependency through `deps.database.config.extensions`. Each entry is either an
extension name or `{ name; version; }` with an exact version. Today, `immich`
is the only package that pins a version (`vchord` `1.1.1`).

An application package cannot know which exact version to request, because
available extension versions depend on the PostgreSQL server and the package
does not choose which database provider the cluster uses:

- **StackGres (`stackgres-database`):** When the operator no longer offers a
  pinned version, it refuses to reconcile the whole `SGCluster`. That broke
  `vchord` `0.5.3` without any change in Kix, and the same will happen to
  `1.1.1` when a newer release replaces it.
- **CloudNativePG (`cnpg-database`):** The requested version must match the
  version built into the cluster's PostgreSQL container image. Immich supports
  any VectorChord version from `0.3` up to (excluding) `2`, yet a cluster
  whose image ships `0.5.3` fails because `immich` pins `1.1.1`.
- **DB Operator (`db-operator-database`):** DB Operator cannot request a
  specific extension version, so `db-operator-database` rejects any pinned
  version at build time and `immich` cannot use it.

The application package knows the version range the application supports, while
the database server determines which version is installed. Pinning an exact
version in the application package forces it to guess what the server provides.

## 2. What each provider can do

| Provider | Extension source | Who can choose the version | What determines the version |
|---|---|---|---|
| `stackgres-database` on `stackgres-cluster` (operator 1.19.7) | Downloaded by the operator from `extensions.stackgres.io` | The API accepts `spec.postgres.extensions[].version`, but in testing a new cluster accepted only the newest version | Repository contents when the operator resolves the request |
| `cnpg-database` on `cnpg-cluster` | PostgreSQL container image (`Database.spec.extensions[].version` selects among versions in the image, usually one) | Cluster author, by choosing the image | Container image digest in the cluster definition |
| `db-operator-database` | Installed on the PostgreSQL server | Nobody (`CREATE EXTENSION` runs without a version) | Registered PostgreSQL server |
| `kix.mkImport` | Installed on the external server | Nobody in Kix | External server administrator |

None of the four providers lets an application package install an arbitrary
extension version on demand. Only the database server, its container image, or
its extension repository determines which versions exist.

### StackGres in detail

The behavior below comes from the upstream StackGres source at tag `1.19.5`
(the newest tag on the GitHub mirror) and `extensions.stackgres.io`'s
`index.json` on 2026-12-06:

- `version` is optional. Its CRD description states: "If not specified latest
  version will be used". It also accepts a channel name such as `stable`, but
  channel entries in the index are stale (`vector` maps `stable` to `0.4.4`)
  and `vchord` has none. StackGres does not support version ranges.
- The operator writes the resolved version onto the `SGCluster`
  (`spec.toInstallPostgresExtensions`) and re-resolves it on later reconciles
  from an index cached for seven days.
- Each extension version in `index.json` targets one PostgreSQL image build
  (`vchord` `0.5.3` for build `6.45`, and `1.1.1` for build `6.51`). Although
  the lookup code compares only the first part of the build number, a live test
  rejected `0.5.3` ("available 1.1.1"). Because the exact rejection rule is
  unknown, Kix must not rely on predicting which older versions StackGres will
  accept.
- When the operator cannot find a requested version, it refuses to reconcile
  the entire `SGCluster`, affecting every database on that cluster.
- Extension updates that replace a shared library are installed only when the
  PostgreSQL pod restarts (kix#536). Because `kix deploy` never restarts a
  database pod, a running cluster loads newer extension files only when the
  user restarts it.

This has two consequences for Kix. First, Kix cannot know at build time which
version StackGres will install, because the operator resolves it from an online
repository at deploy time. Second, pinning an exact version does not make a
StackGres cluster reproducible: once the operator stops offering that version,
a new cluster fails to start, and nobody has tested what an existing cluster
does.

## 3. Options

### A. Keep exact versions and check availability

Application packages keep `version = "1.1.1"`, and each database provider
checks whether it can serve that version.

- Checking StackGres at build time would require copying the repository index
  into Kix. Because the index changes with every upstream extension release,
  that copy would go stale within days, and the rule StackGres uses to reject
  older versions is unknown.
- Checking at deploy time adds nothing, because the operator already rejects
  unavailable versions.
- Kix would still have to update the pin after new VectorChord releases, and
  `immich` would still reject CloudNativePG images that ship other compatible
  VectorChord versions.

### B. Request extensions by name only

An extension request is just a name, and each provider installs the version its
server provides. The application checks its own supported range at startup, as
Immich already does.

- Removes code and fixes the StackGres, CloudNativePG, and DB Operator failures
  in section 1.
- Lets `immich` work on all four providers.
- Leaves Immich's supported version range in a code comment that Kix never
  checks. Applications that do not check extension versions at startup fail at
  runtime on their own.
- When VectorChord `2` is published, a new StackGres cluster will install it
  and the Immich pod will fail at startup with Immich's error message rather
  than a diagnostic from Kix.

### C. Application packages declare a version range, and the server chooses the version

An extension request is a name with an optional compatible version range. Each
provider installs the version its server provides. Kix checks the version
against the range wherever it can: at build time when the cluster definition
states a version, and at deploy time in the `stackgres-database` bootstrap Job
on StackGres.

- Keeps every benefit of option B while turning the supported version range
  into data that Kix checks.
- Adds about 60 lines of code over option B (section 5).
- On StackGres, Kix runs the check at deploy time, because StackGres resolves
  extension versions from an online repository (section 2).

### D. Host a Kix extension repository or lock resolved versions in the project

StackGres can read a custom repository URL (`extensions.repositoryUrls` under
`sgConfig` on `stackgres-operator`). Running a mirror with fixed contents would
keep exact versions available and make StackGres reproducible. Recording the
operator's resolved version in a project lock file (see
`139_external_inputs_and_resolutions.md`) would address reproducibility from
the project side.

Both approaches require far more machinery than this problem warrants: either
operating an extension mirror or introducing deploy-written lock files. Option C
needs neither and does not block adding either later. Users who need a fixed
extension version on StackGres today can configure `extensions.repositoryUrls`
and set `version` on the `stackgres-cluster` instance.

## 4. Recommendation: C

**Rule:** an application package declares the version range it accepts, and the
database server determines the installed version.

| Fact | Owner | Where it lives |
|---|---|---|
| Version range the application accepts | Application package | `deps.database.config.extensions` |
| Version installed on the server | Database provider and cluster author | Image digest (CloudNativePG), optional `version` on the provider instance, or operator resolution (StackGres) |
| Compatibility check | Contract helper and StackGres bootstrap Job | Build time when `version` is stated; `stackgres-database` bootstrap Job at deploy time |

Option B is the first step of option C and could ship on its own. Implementing
the full range check in option C is small and replaces an unchecked comment in
`immich` with an enforced contract.

### What a request looks like

```nix
deps.database.config.extensions = [
  {
    name = "vchord";
    minVersion = "0.3";    # inclusive
    belowVersion = "2";    # exclusive
    source = "VECTORCHORD_VERSION_RANGE in server/src/constants.ts";
  }
  "uuid-ossp"
  "cube"
];
```

`minVersion` and `source` match the field names already used in
`meta.k8s.supported`. `belowVersion` is an exclusive upper bound because
upstream ranges are written that way (`<2`), and an inclusive `maxVersion`
cannot express "any `1.x` version". Setting `version` in a request fails the
build with an error naming `minVersion` and `belowVersion`.

A provider's `out.extensions` keeps its current shape: each item is an
extension name, or `{ name; version; }` when the cluster definition sets
`version`. Provider packages keep their `version` option, which maps to the
upstream CRD field when a cluster author sets it.

### What each provider does

- **`stackgres-database`** passes extension names to the `SGCluster`, including
  `version` only when the cluster author set one on the instance. After running
  `CREATE EXTENSION`, the bootstrap Job queries `extversion` from
  `pg_extension`, logs the installed version of each extension, and compares
  any bounds in SQL. If the installed version falls outside the range, the Job
  fails and stops the deploy with an error naming the extension, the installed
  version, the required range, and `source`.
- **`cnpg-database`** writes extension names to the `Database` resource,
  including `version` only when set on the instance. Otherwise, the container
  image determines the installed version.
- **`db-operator-database`** accepts ranged requests and writes only extension
  names to the `Database` resource. Its own `version` option continues to
  reject non-null values.
- **`kix.mkImport`** instances can list `{ name; version; }` in
  `out.extensions` to enable the build-time range check.
- **At build time**, a shared helper on the `postgresDatabase` contract
  replaces `immich`'s custom assertion. It fails the build when a requested
  extension is missing from `out.extensions` or declares a `version` outside
  the requested range.

### What a user sees

- Existing `immich` deployments on StackGres keep installing the same version:
  `version: 1.1.1` is removed from the `SGCluster` manifest, and the operator
  continues to resolve `1.1.1` until upstream publishes a newer release.
- `immich` on CloudNativePG works with any PostgreSQL image whose VectorChord
  version is within `>=0.3` and `<2`.
- `immich` builds with `db-operator-database` instead of failing at build time
  (the PostgreSQL server must still have the required extensions installed).
- If StackGres resolves an extension version outside the application's
  supported range, creating the database fails during `kix deploy` at the
  bootstrap Job with a Kix error message. Because in testing the operator
  offered only the newest version, the error explains that the only fixes are
  upgrading the application or configuring a custom extension repository.

### Is the cluster artifact still verifiable?

On CloudNativePG and `kix.mkImport`, yes, just as today: the image digest or
declared `version` pins the extension version. On StackGres, the cluster
definition pins the allowed version range, while the live cluster records the
resolved version in `spec.toInstallPostgresExtensions` on the `SGCluster` and
in the bootstrap Job logs. That is weaker than a build-time version pin, and it
is all StackGres provides under every option except D. The `stackgres-cluster`
documentation should state this in one sentence.

### Upgrades

On StackGres, restarting the PostgreSQL cluster updates the pod's extension
files to the newest version in the repository. The planned direction in kix#536
is for Kix to run `ALTER EXTENSION ... UPDATE`. Under option C, that statement
needs no target version: PostgreSQL updates the extension to what the server
now has installed, followed by the same SQL range check. With exact pins, the
statement would have to specify the pinned version, which would fail whenever
that pin differed from the single version the operator offers. How to trigger
the bootstrap Job after a cluster restart remains an open question for kix#536;
this design neither answers it nor makes it harder.

On CloudNativePG, updating the container image brings newer extension files on
disk. Based on the upstream `Database` reference, the operator updates the
extension inside PostgreSQL only when `Database.spec.extensions[].version` is
set, so a cluster author who wants that update sets `version`. Verify this
behavior on a cluster when implementing step 3.

## 5. Build plan

| Step | Change | Rough size |
|---|---|---|
| 1 | `postgresDatabase` contract: accept a name or `{ name; minVersion?; belowVersion?; source?; }` as a request, and reject `version` on requests with an error record ID. Add a helper using `builtins.compareVersions` to check requests against `out.extensions` (names, plus version bounds when `version` is present). | 50 lines, 40 of tests |
| 2 | `immich`: declare the `vchord` version range, call the contract helper, and remove its custom assertion and operator comment. Remove the `immich` incompatibility note from `create-databases-with-db-operator.mdx`. | 20 lines removed net |
| 3 | `stackgres-database`, `cnpg-database`, and `db-operator-database`: accept range fields on requests and strip them before rendering upstream resources. `stackgres-cluster` needs no change. | 30 lines |
| 4 | `stackgres-database` bootstrap Job: log `extversion` for each extension, and check ranged requests in SQL by comparing `string_to_array(extversion, '.')::int[]` element by element against the bounds. Fail the Job with a clear message if `extversion` is not dot-separated integers. | 25 lines, plus a kind deploy |
| 5 | Update docs (`dependency-contracts.mdx`), the three package skills if their checklists mention extension versions, a change record, and `kix-examples` if any example pins an extension version. | 40 lines |

Total scope: about 200 lines in one pull request, with no changes in `cli/`.

Implementing steps 1 to 3 without range fields gives option B (about 60 lines
fewer).

**Change kind.** Because `postgresDatabase` is a stable contract and requests
with `version` now fail the build, this requires an `error` change record and a
minor release. Only `immich` (experimental) sets `version` on a request in this
repository, though custom user packages might. Every `immich` deployment on
StackGres also drops `version: 1.1.1` from its `SGCluster`, which the Change
kind check will list; users do not need to take any action.

## 6. Out of scope

- **Installing the same extension version on StackGres regardless of deploy
  date.** Only option D provides date-independent StackGres extension versions.
- **Deploy-time range checks on CloudNativePG or DB Operator.** Neither package
  runs a database bootstrap Job. The build-time check covers explicitly stated
  versions, and the application checks unpinned versions at startup.
- **Updating extensions in existing databases.** Tracked separately in kix#536.

## 7. Rejected variations on option C

- **Single range string (`">=0.3 <2"`).** Requires a parser in Nix and another
  in the bootstrap Job's SQL script. Separate `minVersion` and `belowVersion`
  fields need neither.
- **Requiring `version` on `cnpg-database` for ranged requests.** That would
  make every CloudNativePG range checkable at build time, but the image digest
  already pins the extension version, and requiring cluster authors to repeat
  the version in configuration adds another value that can drift out of sync.
  Easy to add later if an application does not check its own version range.
- **Using the `stable` channel on StackGres.** Channel entries in the StackGres
  index are stale, and `vchord` has no channel entry.
- **Checking the version range in an application init container.** That would
  duplicate a PostgreSQL check across every consumer package, whereas
  `stackgres-database` already runs SQL once as a superuser.

## 8. Decision needed

1. **Option B or option C?** Both fix the current failures. Option C adds about
   60 lines of code and a deploy-time refusal on StackGres. Recommended:
   **option C**.

Assumed unless you prefer otherwise (and easy to reverse): field names
`minVersion` and `belowVersion`, keeping `version` optional on `cnpg-database`,
and shipping in one pull request.
