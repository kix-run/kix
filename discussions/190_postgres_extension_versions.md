# 190: Who chooses a PostgreSQL extension's version

**Status:** Draft. Decision required (section 8).
**Related:** `kix/contracts/stable/postgresDatabase.nix`, `139_external_inputs_and_resolutions.md` (a request and a resolution are different things), `172_package_version_upkeep.md`
**Housekeeping it would close:** `2026-12-06-stackgres-offers-only-newest-extension-version` (in kix#536). It changes the shape of `2026-12-06-stackgres-database-never-updates-extensions` and does not close it.

## 1. The problem

An application package asks its database for PostgreSQL extensions through
`deps.database.config.extensions`. An entry is a name, or a name with an
exact version. `immich` is the only package that gives a version: `vchord`
1.1.1.

The package cannot keep that promise. Which versions exist depends on the
database server, and the package does not know which server it will get.

- On StackGres the exact version stops the whole PostgreSQL cluster when the
  operator no longer offers it. That happened to `vchord` 0.5.3 with no
  change in Kix, and 1.1.1 will go the same way.
- On CloudNativePG the version must equal what the cluster author's image
  ships. Immich works with any VectorChord from 0.3 up to, but not
  including, 2. A cluster author whose image ships 0.5.3 gets a failed
  database for no reason Immich cares about.
- `db-operator-database` refuses any version, so `immich` cannot use it.

The package knows one fact: the range of versions the application accepts.
The server knows the other: the version it has. Today the package writes
down a guess at the server's fact.

## 2. What each provider can do

| Provider | Where the extension's files come from | Can anyone choose the version? | What fixes the version |
|---|---|---|---|
| `stackgres-database` on `stackgres-cluster` (operator 1.19.7) | The operator downloads them from `extensions.stackgres.io` when the cluster asks. | In the API, yes (`spec.postgres.extensions[].version`). In practice, on a new cluster only the newest version was accepted. | The repository's contents on the day the operator resolves the request. |
| `cnpg-database` on `cnpg-cluster` | The operand image. `Database.spec.extensions[].version` selects among the versions that image ships, usually one. | The cluster author, by choosing the image. | The image digest in the cluster definition. |
| `db-operator-database` | Whatever the server has installed. | No. The operator runs `CREATE EXTENSION` with no version. | The server, which Kix does not manage. |
| `kix.mkImport` | Whatever the external server has. | No. | The server's administrator. |

No provider lets an application package choose a version. One lets the
cluster author choose, through the image.

### StackGres in detail

Read from the upstream source at tag 1.19.5 (the newest tag on the GitHub
mirror) and from the repository's `index.json` on 2026-12-06.

- `version` is optional. The CRD says: "If not specified latest version
  will be used". It also accepts a channel name such as `stable`, but the
  channels in the index are stale (`vector` has `stable = 0.4.4`) and
  `vchord` has none. There is no range syntax.
- The operator writes the version it resolved onto the SGCluster
  (`spec.toInstallPostgresExtensions`). It resolves again on later
  reconciles from an index it caches for seven days.
- The index lists each extension version for one operand image build:
  `vchord` 0.5.3 for build 6.45 and 1.1.1 for build 6.51. The lookup code
  compares only the first part of the build number, so the source alone
  does not explain why the live test refused 0.5.3 ("available 1.1.1").
  The refusal is observed and its rule is unknown. A design must not
  depend on either reading.
- When a requested version is not found, the operator refuses to reconcile
  the whole SGCluster, so every database on it is affected.
- New files that replace a shared library are installed only when the pod
  restarts (kix#536). A deploy never restarts a database, so the files on a
  running cluster change when the user restarts it.

Two consequences follow. Kix cannot know at build time which version
StackGres will install, because the answer is in an online repository. An
exact version does not make a StackGres cluster reproducible either: it
gives that version or a stopped cluster, depending on the date.

## 3. Options

### A. Keep exact versions and add an availability check

The package keeps `version = "1.1.1"`, and each provider checks that it can
serve it.

- A build-time check for StackGres needs a copy of the repository index in
  Kix. The index changes with every upstream extension release, so the copy
  is stale within days, and the rule that decides availability is unknown.
- A deploy-time check adds nothing, because the operator already refuses.
- The pin still moves with every VectorChord release, and still excludes
  CloudNativePG images that Immich would accept.

This keeps the wrong owner and adds code to defend it.

### B. Name no version

A request is a name. Every provider installs what it has. The application
checks its own range at startup, as Immich does.

- It removes code and fixes the breakage that prompted this doc.
- `immich` works on all four providers.
- The range Immich accepts stays in a comment. An application that does
  not check its own range fails in whatever way it fails.
- When VectorChord 2 is published, a new StackGres cluster gets it and
  the Immich pod stops with Immich's own message. Kix says nothing.

### C. The package states the range it accepts, and the server owns the version

A request is a name, optionally with a range. The provider installs what it
has. Kix checks the range wherever it knows the version: at build time when
the cluster definition states one, and in the database on StackGres, where
only the deploy can know.

- Everything in B, plus the range becomes data that Kix checks.
- It costs about 60 lines more than B (section 5).
- On StackGres the check runs at deploy time. A build-time check is not
  possible for the reason in section 2.

### D. Kix keeps its own extension repository, or records resolved versions in the project

StackGres can read a repository the user names (`extensions.repositoryUrls`
on `stackgres-operator`). A mirror with fixed contents makes exact versions
work and makes StackGres reproducible. A lock file that records what the
operator resolved (doc 139) would do the same from the other side.

Both are much larger than this problem: a service to run, or a new kind of
file that a deploy writes back. Neither is needed for C, and C does not
block either. A user who needs a fixed version on StackGres today can set
`repositoryUrls` and a `version` on the `stackgres-cluster` instance.

## 4. Recommendation: C

One rule: **an application package states what it accepts, and the database
server owns the version.** The package stops choosing something it cannot
choose. Each fact has one owner.

| Fact | Owner | Where it is written |
|---|---|---|
| The range the application accepts | The application package | `deps.database.config.extensions` |
| The version a server has | The provider and the cluster author | The image digest (CloudNativePG), an optional `version` on the provider instance, or the operator's resolution (StackGres) |
| Whether the two agree | The contract's check | Build time when the version is stated, the bootstrap Job on StackGres |

B is the first step of C and can ship alone. I recommend going on to the
range because it is small, and because without it the only record of what
Immich accepts is a comment that nothing reads.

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

`minVersion` and `source` are the words `meta.k8s.supported` already uses.
The upper bound is exclusive because upstream ranges are written that way
(`<2`), and an inclusive `maxVersion` cannot say "any 1.x". A request with
`version` fails the build with an error that names the two new fields.

A provider's `out.extensions` keeps its current shape: a name, or
`{ name; version; }` when the cluster definition states the version. The
`version` option stays on the provider packages, where the cluster author
may set it. It is the upstream field in each case.

### What each provider does

- **`stackgres-database`** sends names to the SGCluster, plus a version only
  when the cluster author set one on the instance. The bootstrap Job, after
  `CREATE EXTENSION`, reads `extversion` from `pg_extension` and compares it
  with the range in SQL. Outside the range, the Job fails and the deploy
  stops with the extension, the version found, the range, and its source.
  The Job prints the version of each extension it ensured.
- **`cnpg-database`** writes names to the `Database`, plus the version when
  the cluster author set one. The image decides the rest.
- **`db-operator-database`** takes ranged requests and passes names. Its own
  `version` option keeps refusing a value.
- **`kix.mkImport`** authors may list `{ name; version; }` to get the build
  check.
- **At build time**, one contract helper replaces the assertion `immich`
  writes itself today. It fails when a requested extension is not published,
  or is published with a version outside the range.

### What a user sees

- Today's Immich users on StackGres see no change in what is deployed: the
  SGCluster loses `version: 1.1.1`, and the operator resolves the same
  version until upstream publishes a newer one.
- `immich` on CloudNativePG works with any image whose VectorChord is in
  range.
- `immich` on `db-operator-database` builds.
- When an extension leaves the range on StackGres, a deploy that creates
  the database stops at the bootstrap Job with a message from Kix. There is
  no fix on StackGres other than a newer application or the user's own
  repository, and the message says so.

### Is the artifact still verifiable?

On CloudNativePG and for imports, yes, as today: the image digest or the
stated version fixes it. On StackGres the definition fixes the range and
the cluster records the version, in `spec.toInstallPostgresExtensions` on
the SGCluster and in the Job's log. That is less than a fixed version, and
it is what StackGres gives under every option except D. The doc for the
`stackgres-cluster` package should say so in one sentence.

### Upgrades

On StackGres the files move to the repository's newest version when the
user restarts the cluster. The maintainer's direction (kix#536) is that Kix
then runs `ALTER EXTENSION ... UPDATE`. Under C that statement needs no
version: it updates to what the server now has, and the same range check
follows it. With exact pins it would need the pin, and the pin would have
to equal the one version the operator offers. What triggers the Job after a
restart is a question for that work. This design does not answer it and
does not make it harder.

On CloudNativePG a new image brings new files. As I read the `Database`
reference, the operator updates the extension in the database only when the
`Database` states a version, so a cluster author who wants the update
states it. Check this on a cluster when building step 3.

## 5. Build plan

| Step | Change | Rough size |
|---|---|---|
| 1 | `postgresDatabase` contract: a request is a name or `{ name; minVersion?; belowVersion?; source?; }`. Refuse `version` on a request with an error record's id. Add the helper that checks requests against a provider's `out.extensions` (names, and the range when a version is published), using `builtins.compareVersions`. | 50 lines, 40 of tests |
| 2 | `immich`: state the range, call the helper, delete its own assertion and the comment about the operator. Works on `db-operator-database` now, so remove the note in `create-databases-with-db-operator.mdx`. | 20 lines removed net |
| 3 | The three database packages: accept the new request shape and drop the range fields before writing the upstream object. `stackgres-cluster` needs no change. | 30 lines |
| 4 | `stackgres-database` bootstrap Job: print each `extversion`, and compare ranged ones. The comparison is `string_to_array(extversion, '.')::int[]` against the bounds, which PostgreSQL orders element by element. A version that is not dotted numbers fails the Job with a message that says Kix cannot compare it. | 25 lines, and a kind deploy |
| 5 | Docs (`dependency-contracts.mdx`), the three skills if their checklists mention extension versions, a change record, and the matching `kix-examples` change if an example pins a version. | 40 lines |

About 200 lines in all, one pull request, no change in `cli/`.

Steps 1 to 3 without the range fields are option B: about 60 lines fewer.

**Change kind.** `postgresDatabase` is a stable contract, and a request with
`version` now fails, so this is an `error` record and a minor release. Only
`immich` (experimental) uses the field in this repository, but a user's own
package may. The SGCluster of every Immich on StackGres loses one line,
which the Change kind check will list. The user does nothing about it.

## 6. What this does not do

- It does not make a StackGres cluster install the same version on every
  date. Option D does, at its cost.
- It does not check the range on CloudNativePG or DB Operator at deploy
  time, because those packages run no Job in the database. The build check
  covers a stated version, and the application covers the rest.
- It does not update an extension in an existing database. That is kix#536.

## 7. Alternatives to parts of C

- **A range string (`">=0.3 <2"`).** It needs a parser in Nix and another in
  the Job. Two fields need neither.
- **Require a stated version on `cnpg-database` for a ranged request.** It
  would make every range checkable at build time. Rejected for now: the
  image digest already fixes the version, and a version typed by hand is
  one more thing to get wrong. Easy to add if an application appears that
  does not check its own range.
- **Give StackGres the channel `stable`.** The channels in the index are
  stale and missing for `vchord`.
- **Check the range in the application's pod with an init container.** That
  puts a database check in every consumer. The database package already
  runs SQL as a superuser once.

## 8. Question for the maintainer

1. **B or C?** Both fix the breakage. C adds about 60 lines and a
   deploy-time refusal on StackGres. I recommend C.

Decided here without asking, and easy to reverse: the field names
`minVersion` and `belowVersion`, no required version on `cnpg-database`,
and one pull request.
