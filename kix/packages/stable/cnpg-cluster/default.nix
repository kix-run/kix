# cnpg-cluster: a PostgreSQL cluster run by the CloudNativePG operator, as
# one postgresql.cnpg.io Cluster.
#
# The operator creates the instance pods and their claims, the `-rw`, `-ro`,
# and `-r` Services, and the Secrets of the `app` role and database. The
# package references the `-rw` Service so consumers wait for the Cluster and
# get network policy to the PostgreSQL pods. Apps should depend on a
# `cnpg-database` instance (alias `database`) rather than directly on this
# package.
#
#   instances.data.postgres.package = packages.cnpg-cluster;
#
# Dependencies:
#   cnpgOperator (required)    Managed `cnpg-operator` instance.
#   storageClasses (optional)  StorageClass when `storage.storageClass` is null.
#   prometheus (optional)      PodMonitor and PrometheusRule alerts.
#   barmanCloud                `cnpg-barman-cloud` instance; required when
#                              `backup` is set.
#   storageCredentials         Secret or secret-ref in this namespace with S3
#                              access keys, or an AWS role
#                              (`kix.cloudIdentity.aws { roleArn = "..."; }`);
#                              required when `backup` is set.
#   endpointService (optional) In-cluster S3 Service when `backup` is set.
#                              `restore` reads the same store.
#   importSource               The server to copy from, as an instance with
#                              out.fqdn and out.port, such as a cnpg-cluster
#                              or a service-ref; required when `import` is
#                              set. A source whose out.tls is false needs an
#                              `import.sslMode` that does not require TLS.
#   importPassword             Secret or secret-ref in this namespace holding
#                              the password of `import.user` under
#                              `import.passwordKey`; required when `import` is
#                              set.
#   importCa (optional)        Secret or secret-ref in this namespace with
#                              `ca.crt`, the CA that signed the source's
#                              certificate. Required when `import.sslMode` is
#                              verify-ca or verify-full.
#   superuserPassword (optional)
#                              Secret or secret-ref in this namespace holding
#                              the password of the `postgres` superuser under
#                              `password`, and `postgres` under `username`.
#                              With it, the superuser can sign in over the
#                              network with that password. Without it, the
#                              operator leaves `postgres` without a password.
#
# Import: with `import` set, the Cluster names the source in
# `externalClusters` and copies `import.databases` from it when it is
# created. A Cluster that exists already copies nothing, so a later change
# to `import` changes nothing in its data. The operator makes the copy in
# an init container of the first instance pod, before PostgreSQL starts.
# The instance pods get egress to the source's pods on its port, and the
# source's pods admit them. Once the
# Cluster exists, set `import` back to null and remove the import
# dependencies. CloudNativePG accepts the change and keeps the data. The
# deploy then keeps the two import policies as orphans, so close the path
# with `kix deploy --prune` or `kix gc`. A large database can take longer
# to copy than the deploy waits for the Cluster to be ready. Run the deploy
# again once the Cluster is ready.
#
# Restore: with `restore` set, the Cluster is created from the backups
# under `restore.serverName` in the `backup` store, up to
# `restore.targetTime` or to the last archived WAL. The first instance pod
# restores before PostgreSQL starts, and fails and restarts until the
# store holds a base backup. The restored Cluster archives into its own
# `backup.serverName`, which must be empty. To go back to a backup:
#
#   1. Stop what writes to the database.
#   2. kubectl -n <namespace> delete cluster,scheduledbackup <instance>
#      A new ScheduledBackup takes a base backup at once. The old one would
#      wait for its schedule, and until then nothing can be restored from
#      the new folder.
#   3. Set restore.serverName to the old backup.serverName (by default
#      <namespace>-<instance>), and backup.serverName to a new folder.
#   4. kix deploy.
#
# The restore ran on kind (clusters/test-cnpg-restore.nix), to the last
# WAL and to a point in time.
#
# Cloud identity: with an AWS role in storageCredentials, the ObjectStore
# sets `s3Credentials.inheritFromIAMRole`, and the plugin's sidecar in each
# instance pod finds credentials through the AWS SDK's default chain. The
# operator creates the instance pods' ServiceAccount, so the role goes in
# the Cluster's `spec.serviceAccountTemplate`, through
# `kix.cloudIdentity.annotationsFor`. Kix does not stamp those pods, so a
# changed role reaches them only when they restart
# (`kubectl cnpg restart <cluster>`). The operator restarts the primary last
# ("Restarts", below). The role must trust
# `system:serviceaccount:<namespace>:<instance>`. The package writes only
# `s3://` destinations, so it takes no Google Cloud or Azure identity.
#
#   instances.data.postgres = {
#     package = packages.cnpg-cluster;
#     deps.storageCredentials = kix.cloudIdentity.aws {
#       roleArn = "arn:aws:iam::111122223333:role/pg-backup";
#     };
#     config.backup.destinationPath = "s3://pg-backups/data";
#   };
#
# Restarts: when a change needs new instance pods, or changes a PostgreSQL
# parameter that needs a restart, the operator updates the replicas first.
# With two or more instances it then promotes a replica and updates the old
# primary (`primaryUpdateMethod: switchover`), so clients reconnect once and
# wait seconds. After a lower value of a parameter that a standby must match,
# such as `max_connections`, the primary restarts in place instead. With one
# instance the database is down until PostgreSQL is ready again. With `switchover`, the operator's webhook
# refuses one update that changes both the image and
# `postgresql.parameters`: deploy them one after the other, or set
# `extraSpec.primaryUpdateMethod = "restart"` to restart the primary in
# place.
#
# Kept WAL: each instance keeps WAL for a standby that is behind
# (`walKeepSize`). When a node is lost, its primary may have written WAL that
# was not archived yet. A standby that comes back later finds it only on the
# new primary. Where every write waits for a standby, writes stop until one
# has caught up. With two or more instances and a backup, the package keeps a
# tenth of the volume that holds the WAL, at least 512 MB and at most 4 GB.
# That space belongs to the WAL: plan it beside the data. The alert
# `CNPGWALArchiveBehind` warns when half as much waits to be archived.
# When `kix plan` shows `Can't change image name and configuration at the same
# time`, the build brings a new image and another `wal_keep_size`. Set
# `walKeepSize = "512Mi"`, deploy, remove the line, and deploy again. A new
# digest of the same version is a new image too.
#
# A stopping instance disconnects its clients at once
# (`smartShutdownTimeout: 0`). To let them finish first, set
# `extraSpec.smartShutdownTimeout` in seconds. PostgreSQL refuses new
# connections during that wait, and an open connection pool uses up all of it.
# At 180 or more, `kix deploy` stops waiting for the Cluster before the
# instance restarts.
#
# Extension images: each entry of `extensions` is an image the operator
# mounts read-only into the instance pods, such as CloudNativePG's
# `ghcr.io/cloudnative-pg/pgvector`. Its `provides` names the extensions
# the image holds and is the one place their versions are stated. A
# cnpg-database on this cluster creates an extension at that version, and a
# consumer's range is checked against it when Kix builds. A new image with a
# new version in `provides` makes the operator
# restart the instance pods and then run `ALTER EXTENSION ... UPDATE TO` in
# each database. The Cluster can read as ready before that restart, so the
# first deploy can fail on the Database and the next one finishes. Image
# volumes need
# PostgreSQL 18, Kubernetes 1.35 (1.33 with the `ImageVolume` feature gate),
# and containerd 2.1 or CRI-O 1.31. The build refuses an older PostgreSQL
# or `k8sVersion`, and cannot see the runtime.
#
# Upgrades: PostgreSQL 18.7 upgrades directly from 18.6 with no dump and
# restore. Upstream says minor releases never change the storage format and
# are compatible with earlier and later minor releases of the same major.
# A one-instance cluster is down while its pod restarts ("Restarts",
# above). Going
# back is deploying the 18.6 package over this one. Both directions ran on
# kind with one- and two-instance clusters, keeping the data from before
# each step. 18.6 has the bugs that 18.7 fixes, so index corruption can
# happen again while the cluster runs 18.6.
#
# Exposes (`root.out`, `root` = the `Cluster`):
#   out.name, out.fqdn, out.port  The `-rw` Service (port 5432).
#   out.version                   The PostgreSQL version `image.tag` names, such as "18.7".
#   out.clusterName               The Cluster's name.
#   out.selector                  Instance pod labels.
#   out.tls                       true (PostgreSQL always serves TLS).
#   out.application               `{ database; owner; secretName; }` of the
#                                 database that the operator creates with the
#                                 Cluster, which cnpg-database reads. Null when
#                                 it creates none, as for a monolith import or
#                                 a replica cluster.
#   out.extraImages               The operand image and the extension images.
#   out.extensions                `{ name; version; }` for each extension that
#                                 `provides` lists, which cnpg-database reads.

{
  scope,
  lib,
  kix,
  availability,
}:

let
  name = scope.instanceName;
  ns = scope.namespaceName;

  supportedRelease = "1.31";

  postgresPort = 5432;
  statusPort = 8000;
  metricsPort = 9187;

  locked = [
    "instances"
    "imageName"
    "resources"
    "storage.size"
    "storage.storageClass"
  ];

  scheduleFields =
    schedule:
    builtins.length (
      builtins.filter builtins.isString (builtins.split "[[:space:]]+" (lib.trim schedule))
    );
  descriptorOk =
    schedule:
    builtins.match "@(yearly|annually|monthly|weekly|daily|midnight|hourly)" schedule != null
    || builtins.match "@every ([0-9]+(\\.[0-9]+)?(ns|us|µs|ms|s|m|h))+" schedule != null;
  scheduleOk =
    schedule:
    if lib.hasPrefix "@" schedule then descriptorOk schedule else scheduleFields schedule == 6;

  podMonitorName = name;

  credentialSelectors = [
    "accessKeyId"
    "secretAccessKey"
  ];

in
{
  meta = {
    name = "cnpg-cluster";
    description = "PostgreSQL cluster run by the CloudNativePG operator (Cluster)";
    owner = "platform";
    defaultAliases = [ "postgres" ];
    lifecycle = "stateful";
    warnings.imageVolumeFeatureGate.description = "`extensions` is set on Kubernetes 1.33 or 1.34, where image volumes require the `ImageVolume` feature gate";
  };

  # On 1.33 and 1.34 the API server accepts image volumes only when the
  # administrator turned the feature gate on, which Kix cannot see.
  warnings =
    {
      config,
      clusterConfig ? { },
      ...
    }:
    let
      k8s = clusterConfig.k8sVersion or null;
    in
    lib.optional
      (
        config.extensions != [ ]
        && k8s != null
        && kix.versionAtLeast k8s "1.33" != false
        && kix.versionAtLeast k8s "1.35" == false
      )
      {
        rule = "imageVolumeFeatureGate";
        message = "On Kubernetes ${k8s}, extensions mounts images as Kubernetes image volumes, which require the ImageVolume feature gate on the API server and kubelets. Kix cannot check cluster feature gates, so it built this Cluster without verifying that gate. If ImageVolume is disabled, the PostgreSQL pods will fail to start. Make sure ImageVolume is enabled, upgrade the cluster to Kubernetes 1.35 or newer and update k8sVersion, or remove extensions and use a PostgreSQL image that includes those extensions.";
      };

  assertions =
    {
      config,
      clusterConfig ? { },
      ...
    }:
    let
      k8s = clusterConfig.k8sVersion or null;
      pg = kix.image.version config.image;
      repeatedIn = names: lib.unique (builtins.filter (n: lib.count (m: m == n) names > 1) names);
      repeated = repeatedIn (map (e: e.name) config.extensions);
      repeatedProvided = repeatedIn (lib.concatMap (e: builtins.attrNames e.provides) config.extensions);
      longNames = builtins.filter (e: builtins.stringLength e.name > 59) config.extensions;
      pathFields = [
        "extension_control_path"
        "dynamic_library_path"
        "ld_library_path"
        "bin_path"
      ];
      # CloudNativePG joins each path to the image's mount folder, so a path
      # that climbs out with ".." would reach files outside the image.
      badPaths = lib.concatMap (
        e:
        lib.concatMap (
          field:
          map (p: "${e.name}.${field} \"${p}\"") (
            builtins.filter (p: p == "" || builtins.elem ".." (lib.splitString "/" p)) (
              if e.${field} == null then [ ] else e.${field}
            )
          )
        ) pathFields
      ) config.extensions;
    in
    lib.optionals (config.extensions != [ ]) [
      {
        assertion = pg == null || kix.versionAtLeast pg "18" != false;
        id = "K2805";
        option = "extensions";
        message = "extensions on this Cluster requires PostgreSQL 18 or newer, but image.tag selects PostgreSQL ${toString pg}.";
        fix = "Update image.tag and image.digest to PostgreSQL 18 or newer, or remove extensions and use a PostgreSQL image that includes those extensions.";
      }
      {
        assertion = k8s == null || kix.versionAtLeast k8s "1.33" != false;
        id = "K2805";
        option = "extensions";
        message = "extensions on this Cluster requires Kubernetes 1.33 or newer for image volumes, but k8sVersion is ${toString k8s}.";
        fix = "Upgrade the cluster to Kubernetes 1.35 or newer (or to 1.33 or 1.34 with the ImageVolume feature gate enabled on the API server and kubelets) and update k8sVersion. Otherwise, remove extensions and use a PostgreSQL image that includes those extensions.";
      }
      {
        assertion = repeated == [ ];
        option = "extensions";
        message = "extensions uses name ${lib.concatStringsSep ", " repeated} on more than one entry in this Cluster. Give each entry in extensions a unique name, or remove the duplicate entry.";
      }
      {
        assertion = repeatedProvided == [ ];
        option = "extensions";
        message = "More than one entry in extensions lists ${lib.concatStringsSep ", " repeatedProvided} in provides.";
        fix = "Remove the duplicate image from extensions, or keep ${lib.concatStringsSep ", " repeatedProvided} in provides on only the image that provides it.";
      }
      {
        assertion = longNames == [ ];
        option = "extensions";
        message = "CloudNativePG allows at most 59 characters for each name in extensions, exceeded by: ${
          lib.concatMapStringsSep ", " (e: e.name) longNames
        }.";
        fix = "Shorten name to 59 characters or fewer. It names only the image volume (/extensions/<name>), while provides names the PostgreSQL extensions.";
      }
      {
        assertion = badPaths == [ ];
        option = "extensions";
        message = "Invalid directory path in extensions (paths cannot be empty or contain \"..\"): ${lib.concatStringsSep ", " badPaths}.";
        fix = "Use a non-empty path inside the image without \"..\" (such as \"lib\"), or remove the empty entry.";
      }
    ]
    ++ [
      {
        assertion =
          builtins.stringLength name <= 50 && builtins.match "[a-z]([-a-z0-9]*[a-z0-9])?" name != null;
        message = "CloudNativePG requires a Cluster name of at most 50 characters that is a DNS-1035 label (^[a-z]([-a-z0-9]*[a-z0-9])?$); \"${name}\" is ${toString (builtins.stringLength name)} characters. Rename the instance.";
      }
      {
        assertion =
          let
            imageTag = builtins.unsafeDiscardStringContext config.image.tag;
          in
          builtins.match "[0-9]+(\\.[0-9]+)?([-_].*)?" imageTag != null;
        message = "image.tag \"${builtins.unsafeDiscardStringContext config.image.tag}\" does not start with a PostgreSQL version. CloudNativePG reads the version from the tag and refuses `latest`; use a tag such as \"18.7-standard-trixie\".";
      }
      {
        assertion =
          config.backup == null
          || !lib.hasPrefix "@" config.backup.schedule
          || scheduleOk config.backup.schedule;
        message = "backup.schedule \"${config.backup.schedule}\" is not a descriptor CloudNativePG accepts. Use @yearly, @annually, @monthly, @weekly, @daily, @midnight, @hourly, or @every followed by a duration such as 12h or 1h30m.";
      }
      {
        assertion =
          config.backup == null
          || lib.hasPrefix "@" config.backup.schedule
          || scheduleOk config.backup.schedule;
        message = "backup.schedule \"${config.backup.schedule}\" has ${toString (scheduleFields config.backup.schedule)} fields. CloudNativePG reads six cron fields with seconds first and reads a five-field crontab as one without a day-of-week field, so it would run at other times than a crontab does. Add the seconds field (\"0 0 2 * * *\" for 02:00 every day), or use a descriptor such as \"@daily\".";
      }
      {
        assertion =
          config.import == null
          || config.import.type == "monolith"
          || (
            builtins.length config.import.databases == 1
            && !(lib.hasInfix "*" (builtins.head config.import.databases))
          );
        message = "import.databases is ${builtins.toJSON config.import.databases}. A microservice import copies exactly one named database into the application database. List one, or set import.type = \"monolith\" to copy several.";
      }
      {
        assertion =
          config.import == null
          || config.import.type == "microservice"
          || (
            (config.import.databases == [ "*" ] || !(builtins.elem "*" config.import.databases))
            && (config.import.roles == [ "*" ] || !(builtins.elem "*" config.import.roles))
          );
        message = "import.databases or import.roles lists `*` beside names. `*` copies every database or every role, so give it alone or list names.";
      }
      {
        assertion =
          config.import == null
          || config.import.type == "microservice"
          || !(config.import.extraSpec ? postImportApplicationSQL);
        message = "import.extraSpec sets postImportApplicationSQL on a monolith import, and CloudNativePG runs it after a microservice import only. Remove it, or run the statements another way.";
      }
      {
        assertion = config.import == null || config.import.type == "monolith" || config.import.roles == [ ];
        message = "import.roles is set, and a microservice import copies no roles. Remove import.roles, or set import.type = \"monolith\".";
      }
      {
        assertion =
          config.import == null
          || !(
            (config.extraSpec.bootstrap or { }) ? recovery
            || (config.extraSpec.bootstrap or { }) ? pg_basebackup
          );
        message = "extraSpec sets bootstrap.recovery or bootstrap.pg_basebackup while import is set, and a Cluster bootstraps one way. Remove one of them.";
      }
      {
        assertion = config.restore == null || config.backup != null;
        option = "restore";
        message = "restore is set and backup is null. restore reads the backups from the store that backup names.";
        fix = "Set backup to the store that holds the backups, and set backup.serverName to a new, empty folder for this Cluster's own archive.";
      }
      {
        assertion = config.restore == null || config.import == null;
        option = "restore";
        message = "restore and import are both set, and a Cluster is created one way.";
        fix = "Remove one of them.";
      }
      {
        assertion =
          config.restore == null
          || !(
            (config.extraSpec.bootstrap or { }) ? initdb || (config.extraSpec.bootstrap or { }) ? pg_basebackup
          );
        option = "restore";
        message = "extraSpec sets ${
          lib.concatMapStringsSep " and " (k: "bootstrap.${k}") (
            builtins.filter (k: (config.extraSpec.bootstrap or { }) ? ${k}) [
              "initdb"
              "pg_basebackup"
            ]
          )
        } while restore is set, and a Cluster is created one way.";
        fix = "Remove it from extraSpec.bootstrap.";
      }
      {
        assertion =
          config.restore == null
          || config.backup == null
          ||
            config.restore.serverName
            != (if config.backup.serverName != null then config.backup.serverName else "${ns}-${name}");
        option = "restore.serverName";
        message =
          let
            folder = if config.restore == null then "" else config.restore.serverName;
          in
          "restore.serverName is \"${folder}\", the folder this Cluster archives into (backup.serverName, or \"${ns}-${name}\" when that is null). CloudNativePG archives only into an empty folder, so the restored Cluster cannot archive into the folder it restores from.";
        fix = "Set backup.serverName to a new folder name, such as \"${
          if config.restore == null then "" else config.restore.serverName
        }-2\".";
      }
      {
        assertion = !((config.extraSpec.monitoring or { }) ? enablePodMonitor);
        message = "extraSpec sets monitoring.enablePodMonitor, which has the operator create a PodMonitor that Kix does not track. Set metrics.enabled and wire a prometheus dependency instead.";
      }
    ];

  deps.barmanCloud.instanceOf = {
    package = "experimental.cnpg-barman-cloud";
    reads = [ "mkObjectStore" ];
  };

  deps.cnpgOperator.instanceOf = {
    package = "cnpg-operator";
    reads = [
      "crds.Cluster"
      "operandSelectors.cluster"
    ];
    release = supportedRelease;
  };

  options = import ./options.nix {
    inherit
      lib
      kix
      availability
      credentialSelectors
      ;
  };

  build = [
    (
      {
        self,
        config,
        clusterConfig,
        cnpgOperator,
        storageClasses ? null,
        prometheus ? null,
        barmanCloud ? null,
        storageCredentials ? null,
        endpointService ? null,
        importSource ? null,
        importPassword ? null,
        importCa ? null,
        superuserPassword ? null,
        cloudIdentity ? null,
        ...
      }:
      let
        operator = cnpgOperator.out;
        crds = operator.crds;

        # Null when the tag carries no version. The assertion on the tag
        # then fails the build with its own message.
        postgresVersion = kix.image.version config.image;

        operandSelector = operator.operandSelectors.cluster name;
        instanceSelector = operandSelector // {
          "cnpg.io/podRole" = "instance";
        };

        storageClass = kix.storage.classNameFor config.storage.storageClass storageClasses;

        spread = lib.optionals (config.instances > 1) (
          kix.availability.spreadConstraints {
            level = availability;
            selector = instanceSelector;
            topology = clusterConfig.cluster.topology;
          }
        );

        # At `node`, no two instances share a node. The spread already holds
        # that, and leaves an extra instance Pending. The required
        # anti-affinity on the instance labels says the same thing. It stays
        # because removing it changes the instances' pod template, and
        # CloudNativePG then restarts every instance. Below `node`, instances
        # may share a node.
        separateNodes = config.instances > 1 && availability == "node";

        quantity = q: if builtins.isString q then q else toString q;

        backupOn = config.backup != null;
        bk = config.backup;
        plugin =
          if barmanCloud == null then
            scope.fail {
              option = "backup";
              message = "backup is set and no barmanCloud dependency resolved.";
              fix = "Add a cnpg-barman-cloud instance in the operator's namespace, or set backup = null.";
            }
          else
            barmanCloud.out;

        # storageCredentials holds a Secret instance or a cloud identity. The
        # package writes only `s3://` destinations, so an identity is an AWS
        # role, and the Cluster takes none without `backup`.
        storage = kix.cloudIdentity.use {
          inherit scope;
          dep = storageCredentials;
          arg = "storageCredentials";
          cloud = if backupOn then "aws" else null;
          # The package writes only S3 storage settings.
          supportedClouds = [ "aws" ];
        };
        identity = storage.identity;
        # The operator creates the instance pods' ServiceAccount from
        # `serviceAccountTemplate`, so `bind` cannot reach it, and Kix
        # cannot stamp the pods to restart them when the identity changes.
        identityMetadata = kix.cloudIdentity.annotationsFor {
          inherit scope identity;
          provider = cloudIdentity;
        };
        identityLocks = lib.optionals (identity != null) (
          map (key: [
            "serviceAccountTemplate"
            "metadata"
            "annotations"
            key
          ]) (builtins.attrNames identityMetadata.serviceAccountAnnotations)
          ++ map (key: [
            "inheritedMetadata"
            "labels"
            key
          ]) (builtins.attrNames identityMetadata.podLabels)
        );

        _credentialKeys =
          if identity != null && builtins.any (k: k != null) (builtins.attrValues bk.credentialKeys) then
            scope.fail {
              option = "backup.credentialKeys";
              message = "`backup.credentialKeys` is set while `deps.storageCredentials` uses an AWS IAM role (`kix.cloudIdentity.aws`). The backup `ObjectStore` authenticates with that role instead of a Secret, so it does not use `backup.credentialKeys`.";
              fix = "Remove `backup.credentialKeys` to use the IAM role, or set `deps.storageCredentials` to a Secret instance (`ref.<namespace>.<instance>`).";
            }
          else
            null;

        credentialKeys =
          lib.genAttrs credentialSelectors (
            s: if bk.credentialKeys.${s} != null then bk.credentialKeys.${s} else s
          )
          // lib.optionalAttrs (bk.credentialKeys.region != null) { region = bk.credentialKeys.region; };
        credentials = kix.contracts.secret.helpers.use {
          inherit scope;
          arg = "storageCredentials";
          dep =
            if storageCredentials == null then
              scope.fail {
                dependency = "storageCredentials";
                message = "backup is set and no storageCredentials dependency resolved in namespace ${ns}.";
                fix = "Add a secret or secret-ref instance there with the keys ${lib.concatStringsSep " and " (builtins.attrValues credentialKeys)} and the alias storageCredentials, or set backup = null.";
              }
            else
              storage.secret;
          keys = builtins.attrValues credentialKeys;
        };

        inClusterStore = endpointService != null;
        objectStoreSpec = kix.mergeGuarded {
          inherit scope;
          option = "backup.extraSpec";
          locked = [
            "configuration.destinationPath"
            "configuration.s3Credentials"
            "retentionPolicy"
          ]
          ++ lib.optional inClusterStore "configuration.endpointURL";
        } objectStoreBase bk.extraSpec;
        objectStoreBase = {
          configuration = {
            inherit (bk) destinationPath;
            # The plugin stores WAL segments and base backups uncompressed by
            # default. A segment is 16 MiB even when archive_timeout closes it
            # nearly empty, and lz4 shrinks that to a few kilobytes at little
            # CPU cost. A restore reads compressed and uncompressed files
            # alike, so an existing archive keeps working.
            wal.compression = "lz4";
            data.compression = "lz4";
            # With an identity, the plugin's sidecar finds credentials
            # through the AWS SDK's default chain, which reads what the
            # cluster's webhook or the EKS Pod Identity agent gives the pod.
            s3Credentials =
              if identity != null then
                { inheritFromIAMRole = true; }
              else
                lib.mapAttrs (_: key: (credentials.out.keyRef key).valueFrom.secretKeyRef) credentialKeys;
          }
          // lib.optionalAttrs inClusterStore {
            endpointURL =
              (endpointService.out.url or (scope.fail {
                dependency = "endpointService";
                message = "deps.endpointService has no out.url.";
                fix = "Wire an instance whose root is its S3 Service.";
              })
              )
                { scheme = if bk.endpointScheme != null then bk.endpointScheme else "http"; };
          };
        }
        // lib.optionalAttrs (bk.retention != null) { retentionPolicy = bk.retention; };

        serverName = if bk.serverName != null then bk.serverName else "${ns}-${name}";

        _endpointScheme =
          if !inClusterStore && bk.endpointScheme != null then
            scope.fail {
              option = "backup.endpointScheme";
              message = "backup.endpointScheme is set and no endpointService dependency resolved, so nothing reads it.";
              fix = "Wire the in-cluster store with deps.endpointService = ref.<namespace>.<instance>, or remove backup.endpointScheme and give the scheme in backup.extraSpec.configuration.endpointURL.";
            }
          else
            null;

        storeOutside =
          if inClusterStore then
            [ ]
          else if objectStoreSpec.configuration ? endpointURL then
            let
              url = objectStoreSpec.configuration.endpointURL;
              parsed = kix.endpoints.parseUrl url;
            in
            if parsed == null then
              scope.fail {
                option = "backup.extraSpec.configuration.endpointURL";
                message = "backup.extraSpec.configuration.endpointURL \"${url}\" is not an http or https URL, so the package cannot tell which port the store listens on.";
                fix = "Write it as https://<host>[:<port>].";
              }
            else if kix.endpoints.isClusterHost clusterConfig.clusterDomain parsed.host then
              # Without egress enforcement the pods reach the store anyway.
              if !kix.endpoints.egressEnforced scope then
                [ ]
              else
                scope.fail {
                  id = "K0607";
                  option = "backup.extraSpec.configuration.endpointURL";
                  message = "backup.extraSpec.configuration.endpointURL is \"${url}\", a host inside the cluster. This cluster blocks outgoing traffic that no network policy allows, and the backup policy only opens stores outside the cluster.";
                  fix = "Remove backup.extraSpec.configuration.endpointURL and connect the store with deps.endpointService = ref.<namespace>.<instance>. Set backup.endpointScheme = \"https\" if the store uses TLS.";
                }
            else
              [
                (kix.endpoints.outsideBucket {
                  inherit (parsed) host port;
                  bucket = builtins.head (builtins.match "s3://([^/]+).*" bk.destinationPath);
                })
              ]
          else
            [ 443 ];

        restoreOn = config.restore != null;
        restoreSourceName = "restore-source";
        # The source reads the same ObjectStore as the archive, under
        # another serverName.
        restoreSourceCluster = {
          name = restoreSourceName;
          plugin = {
            name = plugin.pluginName;
            parameters = {
              barmanObjectName = self.objectStore.out.name;
              inherit (config.restore) serverName;
            };
          };
        };
        restoreBootstrap = {
          source = restoreSourceName;
        }
        // lib.optionalAttrs (config.restore.targetTime != null) {
          recoveryTarget.targetTime = config.restore.targetTime;
        };

        importOn = config.import != null;
        im = config.import;
        importSourceName = "import-source";
        source =
          if importSource == null then
            scope.fail {
              dependency = "importSource";
              message = "import is set and no importSource dependency resolved.";
              fix = "Wire the server to copy from with deps.importSource = ref.<namespace>.<instance>. For a server Kix does not manage, add a service-ref instance for its Service.";
            }
          else if !(importSource.out ? fqdn && importSource.out ? port) then
            scope.fail {
              dependency = "importSource";
              message = "the importSource dependency has no out.fqdn and out.port, so the package cannot tell where the source listens.";
              fix = "Wire a cnpg-cluster, a stackgres-cluster, or a service-ref instance.";
            }
          else if (importSource.out.tls or null) == false && builtins.elem im.sslMode tlsModes then
            scope.fail {
              option = "import.sslMode";
              message = "import.sslMode is ${im.sslMode}, which needs TLS, and the importSource dependency serves none (out.tls is false).";
              fix = "Turn on TLS at the source, or set import.sslMode = \"disable\".";
            }
          else
            importSource.out;
        tlsModes = [
          "require"
          "verify-ca"
          "verify-full"
        ];
        importCredentials = kix.contracts.secret.helpers.use {
          inherit scope;
          arg = "importPassword";
          dep =
            if importPassword == null then
              scope.fail {
                dependency = "importPassword";
                message = "import is set and no importPassword dependency resolved in namespace ${ns}.";
                fix = "Add a secret or secret-ref instance there with the key ${im.passwordKey} and wire it with deps.importPassword = ref.${ns}.<instance>.";
              }
            else
              importPassword;
          keys = [ im.passwordKey ];
        };
        verifiesSource = builtins.elem im.sslMode [
          "verify-ca"
          "verify-full"
        ];
        importCaRef =
          if importCa == null then
            if verifiesSource then
              scope.fail {
                dependency = "importCa";
                message = "import.sslMode is ${im.sslMode}, which checks the source's certificate, and no importCa dependency resolved.";
                fix = "Wire a secret with ca.crt, the CA that signed the source's certificate, with deps.importCa = ref.${ns}.<instance>, or set import.sslMode = \"require\" to encrypt without checking.";
              }
            else
              null
          else if !verifiesSource then
            scope.fail {
              option = "import.sslMode";
              message = "the importCa dependency is wired and import.sslMode is ${im.sslMode}, which does not check the source's certificate.";
              fix = "Set import.sslMode = \"verify-full\", or remove deps.importCa.";
            }
          else
            (
              (kix.contracts.secret.helpers.use {
                inherit scope;
                arg = "importCa";
                dep = importCa;
                keys = [ "ca.crt" ];
              }).out.keyRef
              "ca.crt"
            ).valueFrom.secretKeyRef;
        importSpec = kix.mergeGuarded {
          inherit scope;
          option = "import.extraSpec";
          locked = [
            "type"
            "databases"
            "roles"
            "source"
          ];
        } importBase im.extraSpec;
        importBase = {
          inherit (im) type databases;
          source.externalCluster = importSourceName;
        }
        // lib.optionalAttrs (im.roles != [ ]) { inherit (im) roles; };
        importSourceCluster = {
          name = importSourceName;
          connectionParameters = {
            host = source.fqdn;
            port = toString source.port;
            inherit (im) user;
            dbname = im.sourceDatabase;
            sslmode = im.sslMode;
          };
          password = (importCredentials.out.keyRef im.passwordKey).valueFrom.secretKeyRef;
        }
        // lib.optionalAttrs (importCaRef != null) { sslRootCert = importCaRef; };

        superuser = kix.contracts.secret.helpers.use {
          inherit scope;
          arg = "superuserPassword";
          dep = superuserPassword;
          keys = [
            "username"
            "password"
          ];
        };

        walKeep = import ./wal-keep.nix {
          inherit
            config
            scope
            lib
            kix
            ;
        };

        baseSpec = {
          inherit (config) instances resources;
          imageName = kix.image.ref config.image;
          storage = {
            size = quantity config.storage.size;
          }
          // lib.optionalAttrs (storageClass != null) { inherit storageClass; };
          affinity = {
            enablePodAntiAffinity = false;
          }
          // lib.optionalAttrs separateNodes {
            additionalPodAntiAffinity.requiredDuringSchedulingIgnoredDuringExecution = [
              {
                labelSelector.matchLabels = instanceSelector;
                topologyKey = clusterConfig.cluster.topology.hostKey;
              }
            ];
          };
          enablePDB = config.instances > 1;
          # The operator's default since 1.31. A Cluster made before that keeps
          # the 180 seconds the operator stored in it, unless the spec says 0.
          smartShutdownTimeout = 0;
        }
        // lib.optionalAttrs (config.instances > 1) {
          # The operator's default restarts the primary in place, and clients
          # wait until that pod is ready again.
          primaryUpdateMethod = "switchover";
        }
        // lib.optionalAttrs (config.image.pullPolicy != null) {
          imagePullPolicy = config.image.pullPolicy;
        }
        // lib.optionalAttrs (superuser != null) {
          enableSuperuserAccess = true;
          superuserSecret.name = superuser.out.name;
        }
        // (
          let
            postgresql =
              lib.optionalAttrs (walKeep.parameter != null) {
                parameters.wal_keep_size = "${toString walKeep.parameter}MB";
              }
              // lib.optionalAttrs (config.extensions != [ ]) {
                extensions = map (
                  e:
                  {
                    inherit (e) name;
                    image = {
                      reference = kix.image.ref e.image;
                    }
                    // lib.optionalAttrs (e.image.pullPolicy != null) { inherit (e.image) pullPolicy; };
                  }
                  // lib.filterAttrs (_: v: v != null) {
                    inherit (e)
                      extension_control_path
                      dynamic_library_path
                      ld_library_path
                      bin_path
                      ;
                  }
                  // lib.optionalAttrs (e.env != [ ]) { inherit (e) env; }
                ) config.extensions;
              };
          in
          lib.optionalAttrs (postgresql != { }) { inherit postgresql; }
        )
        // lib.optionalAttrs (spread != [ ]) {
          topologySpreadConstraints = spread;
        }
        // lib.optionalAttrs backupOn {
          plugins = [
            {
              name = plugin.pluginName;
              isWALArchiver = true;
              parameters = {
                barmanObjectName = self.objectStore.out.name;
                inherit serverName;
              };
            }
          ];
        }
        // lib.optionalAttrs importOn {
          bootstrap.initdb.import = importSpec;
          externalClusters = [ importSourceCluster ];
        }
        // lib.optionalAttrs restoreOn {
          bootstrap.recovery = restoreBootstrap;
          externalClusters = [ restoreSourceCluster ];
        }
        // lib.optionalAttrs (identity != null) (
          {
            serviceAccountTemplate.metadata.annotations = identityMetadata.serviceAccountAnnotations;
          }
          // lib.optionalAttrs (identityMetadata.podLabels != { }) {
            inheritedMetadata.labels = identityMetadata.podLabels;
          }
        );

        _unownedPaths =
          if config.extraSpec ? imageCatalogRef then
            scope.fail {
              option = "extraSpec.imageCatalogRef";
              message = "extraSpec sets imageCatalogRef, and the package sets imageName from the image option.";
              fix = "Set image instead.";
            }
          else if (config.extraSpec.affinity or { }) ? enablePodAntiAffinity then
            scope.fail {
              option = "extraSpec.affinity.enablePodAntiAffinity";
              message = "extraSpec sets affinity.enablePodAntiAffinity, which the package sets to false: the pods spread by the topologySpreadConstraints derived from the availability level.";
              fix = "Remove it, or set topologySpreadConstraints in extraSpec.";
            }
          else if !importOn && (importSource != null || importPassword != null || importCa != null) then
            scope.fail {
              option = "import";
              message = "an importSource, importPassword, or importCa dependency is wired and import is null, so nothing reads it.";
              fix = "Set import, or remove the import dependencies.";
            }
          else if identity != null && config.extraSpec ? serviceAccountName then
            scope.fail {
              option = "extraSpec.serviceAccountName";
              message = "`extraSpec.serviceAccountName` tells CloudNativePG to use an existing ServiceAccount instead of creating one, while `deps.storageCredentials` uses an AWS IAM role (`kix.cloudIdentity.aws`). Kix writes that cloud identity to `spec.serviceAccountTemplate` on the `Cluster`, which only applies when CloudNativePG creates the ServiceAccount.";
              fix = "Remove `extraSpec.serviceAccountName` so CloudNativePG creates the ServiceAccount, or set `deps.storageCredentials` to a Secret instance (`ref.<namespace>.<instance>`).";
            }
          else if backupOn && (config.extraSpec.backup or { }) ? barmanObjectStore then
            scope.fail {
              option = "extraSpec.backup.barmanObjectStore";
              message = "extraSpec sets backup.barmanObjectStore while the backup option enables the Barman Cloud plugin as WAL archiver, and CloudNativePG refuses both on one Cluster.";
              fix = "Remove backup.barmanObjectStore and configure the store through the backup option.";
            }
          else
            null;

        spec = builtins.seq storage (
          builtins.seq _unownedPaths (
            kix.mergeGuarded {
              inherit scope;
              locked =
                locked
                ++ lib.optional backupOn "plugins"
                ++ lib.optionals (superuser != null) [
                  "enableSuperuserAccess"
                  "superuserSecret"
                ]
                ++ [
                  "bootstrap.initdb.import"
                ]
                ++ lib.optional (importOn || restoreOn) "externalClusters"
                ++ lib.optionals restoreOn [
                  "bootstrap.recovery.source"
                  "bootstrap.recovery.recoveryTarget.targetTime"
                ]
                ++ lib.optional (config.extensions != [ ]) "postgresql.extensions"
                ++ identityLocks;
            } baseSpec config.extraSpec
          )
        );

        # The instances' final placement after extraSpec, checked as Kix
        # checks the StatefulSets it renders. CloudNativePG adds
        # `affinity.additionalPodAntiAffinity` to the pods' anti-affinity.
        placementProblems = kix.availability.operandProblems {
          level = availability;
          what = "The CloudNativePG Cluster `${name}`";
          option = "extraSpec";
          replicas = spec.instances;
          podSpec = {
            topologySpreadConstraints = spec.topologySpreadConstraints or [ ];
          }
          // lib.optionalAttrs ((spec.affinity or { }) ? additionalPodAntiAffinity) {
            affinity.podAntiAffinity = spec.affinity.additionalPodAntiAffinity;
          }
          // lib.optionalAttrs (spec ? schedulerName) { inherit (spec) schedulerName; };
          podLabels = instanceSelector;
          namespace = scope.namespaceName;
          topology = clusterConfig.cluster.topology;
          zones = clusterConfig.cluster.capabilities.availabilityZones or null;
        };

        # The application database that the operator creates with the Cluster,
        # with the operator's defaults (api/v1/cluster_defaults.go and
        # cluster_funcs.go upstream), or null when it creates none.
        application =
          let
            bootstrap = spec.bootstrap or { };
            method = bootstrap.recovery or (bootstrap.pg_basebackup or (bootstrap.initdb or { }));
            isMonolith = (method.import or { }).type or null == "monolith";
            database = method.database or (if isMonolith then null else "app");
            replica = spec.replica or { };
            isReplica = replica.enabled or ((replica.self or name) != (replica.primary or name));
          in
          if database == null || isReplica then
            null
          else
            {
              inherit database;
              owner = method.owner or database;
              secretName = (method.secret or { }).name or "${name}-app";
            };

        postgresService = scope.mkServiceRef {
          name = "${name}-rw";
          selector = instanceSelector;
          ports = [
            {
              port = postgresPort;
              protocol = "TCP";
            }
          ];
          requires = [ self.cluster ];
        };

        netpol = scope.networkPolicyEnforcer.netpol;
        tcp = port: {
          inherit port;
          protocol = "TCP";
        };
        operatorPorts = map tcp [
          statusPort
          postgresPort
        ];
        operatorNamespace = (scope.forService cnpgOperator).namespaceName;
        self' = netpol.mkSelfRules { selector = operandSelector; };
      in
      {
        inherit postgresService;

        cluster =
          if placementProblems != [ ] then
            scope.fail placementProblems
          else
            scope.mkCR crds.Cluster {
              inherit name spec;
              outputs.port = toString postgresPort;
              inherit (identityMetadata) requires;
            };

        objectStore =
          if backupOn then
            builtins.seq _endpointScheme (
              builtins.seq _credentialKeys (
                plugin.mkObjectStore scope {
                  name = "${name}-backup";
                  spec = objectStoreSpec;
                }
              )
            )
          else
            null;

        scheduledBackup =
          if backupOn then
            scope.mkCR crds.ScheduledBackup {
              inherit name;
              spec = {
                cluster.name = self.cluster.out.name;
                inherit (bk) schedule;
                method = "plugin";
                pluginConfiguration.name = plugin.pluginName;
                backupOwnerReference = "self";
                immediate = true;
              };
            }
          else
            null;

        backupEgress =
          if backupOn && storeOutside != [ ] then
            kix.operandPolicy {
              inherit scope;
              name = "${name}-backup-egress";
              operandOf = self.cluster;
              selector = instanceSelector;
              outside = storeOutside;
            }
          else
            null;

        podMonitor =
          if config.metrics.enabled && prometheus != null then
            prometheus.out.mkPodMonitor scope {
              name = podMonitorName;
              spec = {
                selector.matchLabels = instanceSelector;
                podMetricsEndpoints = [
                  (
                    {
                      portNumber = metricsPort;
                    }
                    // lib.optionalAttrs (config.metrics.interval != null) { inherit (config.metrics) interval; }
                  )
                ];
              };
            }
          else
            null;

        # The instance pods fetch their cloud credentials, which the netpol
        # plugin cannot see because the operator creates the pods. Null
        # without an identity, since no rule remains.
        identityEgress = kix.operandPolicy {
          inherit scope;
          name = "${name}-cloud-identity-egress";
          operandOf = self.cluster;
          selector = instanceSelector;
          intents = identityMetadata.networkIntents;
        };
        operandEgress = kix.operandPolicy {
          inherit scope;
          name = "${name}-operand-egress";
          operandOf = self.cluster;
          selector = operandSelector;
          egress = [
            netpol.dnsEgressRule
            netpol.apiServerEgressRule
          ]
          ++ self'.egress;
        };
        operandIngress = kix.operandPolicy {
          inherit scope;
          name = "${name}-operand-ingress";
          operandOf = self.cluster;
          selector = operandSelector;
          ingress = self'.ingress ++ [
            (netpol.mkCallerIngressRule {
              callerSelector = operator.podSelector;
              callerNamespace = operatorNamespace;
              ports = operatorPorts;
            })
          ];
        };
        operatorEgress = kix.operandPolicy {
          scope = scope.forService cnpgOperator;
          name = "${ns}-${name}-operator-egress";
          operandOf = null;
          selector = operator.podSelector;
          egress = [
            (netpol.mkServiceEgressRule {
              selector = operandSelector;
              namespace = ns;
              sourceNamespace = operatorNamespace;
              ports = operatorPorts;
            })
          ];
        };

        root = {
          resource = self.cluster;
          requires = [
            self.postgresService
            self.scheduledBackup
            self.backupEgress
            self.identityEgress
            self.operandEgress
            self.operandIngress
            self.operatorEgress
          ];
          out = {
            inherit (postgresService.out) name fqdn port;
            clusterName = self.cluster.out.name;
            selector = instanceSelector;
            tls = true;
            inherit application;
            extraImages = [ (kix.image.ref config.image) ] ++ map (e: kix.image.ref e.image) config.extensions;
            version = postgresVersion;
            extensions = lib.concatMap (
              e: lib.mapAttrsToList (name: version: { inherit name version; }) e.provides
            ) config.extensions;
          };
        };
      }
    )

    ./alerts.nix
  ];
}
