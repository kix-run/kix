# garage-bucket: one bucket on a Garage instance and one access key that
# may use it, with the key in the consumer's own namespace. The package an
# application depends on; it never depends on garage directly.
#
# Why it exists: the admin token of a Garage instance can create, read, and
# delete every bucket and key, so it stays in Garage's namespace. Each
# consumer gets a key with the rights it names on its own bucket, and the
# Secret holding that key is in the consumer's namespace.
#
# How it works: a Job in Garage's namespace (`scope.forService garage`),
# logged in with the instance's admin token, runs bucket.py against the
# admin API. It creates the bucket if absent; imports the access key with
# the ID and secret from the `accessKey` dependency; gives the key exactly
# the permissions in `permissions`; and, on an instance whose key may write,
# replaces the bucket's lifecycle rules with the ones `lifecycle` asks for.
# Garage cannot change a key's secret and never frees a key ID, even after
# the key is deleted (src/model/helper/locked.rs, src/api/admin/key.rs), so
# a key ID that Garage holds with another secret, or that a deleted key
# used, fails the Job. Rotate a key by giving it a new `accessKeyId`.
# Each step reads the current state first, so the Job can run again. The
# deploy runs it again when the options or a Kix-rendered key change.
#
# Dependencies:
#   garage (required)     the garage instance, in any namespace.
#   accessKey (required)  a `secret` or `secret-ref` in this namespace with
#                         the keys `accessKeyId` and `secretAccessKey`.
#                         Garage takes an ID of 8 or more letters, digits,
#                         `-`, `_`, or `.`, and a secret of 16 or more
#                         printable ASCII characters; the Job fails with
#                         Garage's message otherwise. `GK` followed by 24
#                         hex characters, and 64 hex characters, match the
#                         keys Garage makes itself.
#
# Where the key comes from decides what the package renders. A
# `packages.secret` with a SOPS `source`: the package renders a copy in
# Garage's namespace from the same file, for the Job. Any other secret: the
# site writes the copy itself, as the Secret
# `<instance>-<namespace>-access-key` in Garage's namespace with the same
# two keys, and the deploy waits for it.
#
# Sharing a bucket: several instances may name one `bucket`, each with its
# own key, such as one writer and any number of readers
# (`permissions.write = false`). Only the writer sets `lifecycle`; the build
# refuses it on a reader, and a reader's Job leaves the rules alone.
#
# Lifecycle: `lifecycle.expireAfterDays` deletes each object that many days
# after it was last written, and `lifecycle.abortIncompleteUploadsAfterDays`
# drops multipart uploads left unfinished that long. Garage applies them as
# one rule over the whole bucket, through the admin API's `lifecycleRules`,
# the same rules as S3's PutBucketLifecycleConfiguration
# (doc/book/reference-manual/s3-compatibility.md). Garage checks the rules
# once a day, after midnight UTC, so an object goes up to a day after its
# time. A consumer that sets lifecycle rules through S3 itself loses them at
# the next run of the writer's Job, which clears them when both options are
# null. Garage has no versioning, so expiry deletes for good.
#
# Quota: `maxSize` limits the total size of the bucket's objects (Garage's
# bucket quota `maxSize`, doc/book/reference-manual/admin-api.md). Garage
# keeps every bucket on the same disks, so a bucket without one can fill
# them for all.
#
# Minimal instance, beside an app that takes deps.s3Bucket:
#
#   uploads = {
#     package = packages.experimental.garage-bucket;
#     deps.accessKey = ref.apps.uploads-key;
#     config.lifecycle.expireAfterDays = 7;
#   };
#   uploads-key = {
#     package = packages.secret;
#     config = {
#       source = ./secrets/uploads-key.sops.yaml;
#       keys = [ "accessKeyId" "secretAccessKey" ];
#     };
#   };
#
# `out` (the `s3Bucket` contract, `kix.contracts.s3Bucket`):
#   out.url, out.host, out.port   Garage's S3 endpoint, carrying an edge to
#                                 the Job, so a consumer starts after its
#                                 bucket exists
#   out.bucket                    the bucket name
#   out.region                    Garage's S3 region
#   out.pathStyle                 true: the bucket goes in the path, since
#                                 the Service name has no wildcard DNS
#   out.credentials               the accessKey dependency, with keys
#                                 accessKeyId and secretAccessKey
#   out.permissions               what the key may do on the bucket
#   out.expireAfterDays           `lifecycle.expireAfterDays`: null when
#                                 Garage keeps objects until a client
#                                 deletes them. A read-only instance
#                                 (`permissions.write = false`) leaves it
#                                 out, since the instance that writes the
#                                 bucket sets its rules.
#
# root = the Job.
#
# Limits:
#   - Removing an instance leaves its bucket, its objects, and its key in
#     Garage, and the key keeps working: whoever holds it can still read and
#     write the bucket until someone deletes it with `garage key delete` in a
#     Garage pod. Delete the bucket with `garage bucket delete`.
#   - Renaming `bucket` creates a new, empty bucket and leaves the old one.
#   - An access key belongs to one instance. The build cannot see a key
#     from a SOPS file or a site's Secret, so it cannot refuse two instances
#     whose secrets hold the same `accessKeyId`: with different secrets the
#     second Job fails, and with the same secret both share one key and the
#     last Job's permissions win.
#   - A Garage instance that lost its metadata does not run the Job again,
#     because nothing the Job reads changed. Delete the Job (`kubectl delete
#     job -n <garage namespace> <instance>-<namespace>-bucket`) and deploy
#     again.
#   - A new key from a source Kix does not decrypt does not run the Job
#     again, because the build cannot see the value. Delete the Job and
#     deploy again to import it.

{
  scope,
  lib,
  kix,
}:
let
  name = scope.instanceName;
  contract = kix.contracts.s3Bucket;

  # Garage's rules (`is_valid_bucket_name` in
  # src/model/bucket_alias_table.rs): 3 to 63 lowercase letters, digits,
  # dots, and dashes, starting and ending with a letter or digit.
  bucketName = lib.types.strMatching "[a-z0-9][a-z0-9.-]{1,61}[a-z0-9]";

  days = lib.types.nullOr lib.types.ints.positive;
in
{
  meta = {
    description = "S3 bucket and access key on a Garage object store, using a Secret in this namespace";
    owner = "platform";
    lifecycle = "stateful";
    scope = "namespace";
    defaultAliases = [ "s3Bucket" ];
  };

  options = {
    bucket = lib.mkOption {
      type = bucketName;
      default = "${scope.namespaceName}-${name}";
      defaultText = lib.literalExpression ''"<namespace>-<instance>"'';
      description = "Name of the S3 bucket to create (3 to 63 lowercase letters, digits, dots, or hyphens, starting and ending with a letter or digit). Defaults to `<namespace>-<instance>`. Multiple `garage-bucket` instances can share a `bucket` name, such as one writer and one or more read-only instances (`permissions.write = false`); instances that may write it must set the same `lifecycle`, because the setup Job of each one sets the bucket's lifecycle rules.";
    };

    permissions = {
      read = lib.mkOption {
        type = lib.types.bool;
        default = true;
        description = "Allow the access key to list and read objects in the bucket.";
      };
      write = lib.mkOption {
        type = lib.types.bool;
        default = true;
        description = "Allow the access key to write and delete objects in the bucket.";
      };
      owner = lib.mkOption {
        type = lib.types.bool;
        default = false;
        description = "Allow the access key to delete the bucket and change its settings (lifecycle rules, CORS rules, and website settings) through the S3 API. When `permissions.write` is `true`, the bucket setup Job overwrites any S3-configured lifecycle rules whenever it runs.";
      };
    };

    lifecycle = {
      expireAfterDays = lib.mkOption {
        type = days;
        default = null;
        example = 7;
        description = "Permanently delete objects this many days after they were last written. `null` disables automatic expiry. Requires `permissions.write = true`.";
      };
      abortIncompleteUploadsAfterDays = lib.mkOption {
        type = days;
        default = null;
        example = 1;
        description = "Abort unfinished multipart uploads and delete their uploaded parts this many days after the upload started. `null` leaves unfinished uploads in place. Requires `permissions.write = true`.";
      };
    };

    maxSize = lib.mkOption {
      type = lib.types.nullOr kix.types.quantity;
      default = null;
      example = "50Gi";
      description = "Largest total size of the objects in the bucket. Garage refuses an upload that would exceed it. Garage's disks are shared by every bucket, so without a limit one consumer can fill them for all. `null` leaves the bucket's quota as it is, including one set with `garage bucket set-quotas`. Requires `permissions.write = true`.";
    };

    image = kix.options.image {
      inherit (kix.healthCheck.runtimes.python.image) repository tag digest;
      description = "Python container image for the Job that creates and configures the bucket.";
    };
  };

  assertions =
    { config, ... }:
    [
      {
        assertion =
          config.permissions.write
          || (
            config.lifecycle.expireAfterDays == null && config.lifecycle.abortIncompleteUploadsAfterDays == null
          );
        option = "lifecycle";
        message = "`lifecycle` is set while `permissions.write` is `false`. Read-only `garage-bucket` instances do not update bucket lifecycle rules, so Kix cannot apply `lifecycle` on this instance.";
        fix = "Move `lifecycle` to the `garage-bucket` instance that writes to this bucket and remove `lifecycle` here, or set `permissions.write = true` if this instance should write to the bucket.";
      }
      {
        assertion = config.permissions.write || config.maxSize == null;
        option = "maxSize";
        message = "`maxSize` is set while `permissions.write` is `false`. An instance that only reads cannot fill the bucket, and its Job does not change the bucket's settings.";
        fix = "Move `maxSize` to the `garage-bucket` instance that writes to this bucket.";
      }
    ];

  build =
    {
      self,
      config,
      garage,
      accessKey,
      scope,
      ...
    }:
    let
      server = garage.out;
      backendScope = scope.forService garage;
      # Instances in different namespaces may share a name and a Garage
      # instance, so what this package puts in Garage's namespace carries
      # its own.
      serverSideName = "${name}-${scope.namespaceName}";

      keys = [
        "accessKeyId"
        "secretAccessKey"
      ];
      key = kix.contracts.secret.helpers.use {
        inherit scope keys;
        arg = "accessKey";
        dep = accessKey;
      };
      sops = key.out.sops or null;

      # The instance label carries the namespace too, for the same reason.
      labels = {
        "app.kubernetes.io/name" = "garage-bucket";
        "app.kubernetes.io/instance" = serverSideName;
      };

      maxSize = if config.maxSize == null then null else kix.parseQuantity "storage" config.maxSize;

      lifecycleRules =
        lib.optional
          (
            config.lifecycle.expireAfterDays != null || config.lifecycle.abortIncompleteUploadsAfterDays != null
          )
          (
            {
              ID = "kix";
              Status = "Enabled";
            }
            // lib.optionalAttrs (config.lifecycle.expireAfterDays != null) {
              Expiration.Days = config.lifecycle.expireAfterDays;
            }
            // lib.optionalAttrs (config.lifecycle.abortIncompleteUploadsAfterDays != null) {
              AbortIncompleteMultipartUpload.DaysAfterInitiation =
                config.lifecycle.abortIncompleteUploadsAfterDays;
            }
          );
    in
    {
      # The Job of each instance that may write sets the bucket's rules.
      rulesClaim =
        if config.permissions.write then
          scope.claim {
            what = "the lifecycle rules of the bucket \"${config.bucket}\" on ${garage._meta.namespaceName}/${garage._meta.instanceName}";
            value = lifecycleRules;
            fix = "Set the same `lifecycle` in all of them, or `permissions.write = false` in those that only read.";
          }
        else
          null;

      maxSizeClaim =
        if config.maxSize != null then
          scope.claim {
            what = "the largest size of the bucket \"${config.bucket}\" on ${garage._meta.namespaceName}/${garage._meta.instanceName}";
            value = maxSize;
            fix = "Set the same `maxSize` in all of them, or set it in one only.";
          }
        else
          null;

      # The key in Garage's namespace, so the Job reads it by secretKeyRef:
      # rendered from the same SOPS file as the dependency, or written there
      # by the site.
      serverKey =
        if sops != null then
          backendScope.mkSecret {
            name = "${serverSideName}-access-key";
            inherit keys;
            inherit (sops) source;
            inherit labels;
            meta = {
              classification = "credential";
              rotationPolicy = "manual";
            };
          }
        else
          backendScope.mkSecretRef {
            name = "${serverSideName}-access-key";
            inherit keys;
          };

      script = backendScope.mkResource {
        apiVersion = "v1";
        kind = "ConfigMap";
        name = "${serverSideName}-bucket";
        inherit labels;
        data."bucket.py" = builtins.readFile ./bucket.py;
      };

      job =
        {
          name = "${serverSideName}-bucket";
          inherit labels;
          spec = {
            backoffLimit = 6;
            activeDeadlineSeconds = 900;
            template = {
              metadata = {
                inherit labels;
              };
              spec = {
                restartPolicy = "Never";
                automountServiceAccountToken = false;
                securityContext = {
                  runAsNonRoot = true;
                  runAsUser = 65534;
                  runAsGroup = 65534;
                  seccompProfile.type = "RuntimeDefault";
                };
                containers = [
                  {
                    name = "bucket";
                    image = kix.image.ref config.image;
                    imagePullPolicy = config.image.pullPolicy;
                    command = [
                      "python3"
                      "/bucket/bucket.py"
                    ];
                    env = kix.mkEnvVars {
                      PYTHONDONTWRITEBYTECODE = "1";
                      GARAGE_ADMIN_URL = server.adminUrl;
                      GARAGE_ADMIN_TOKEN = server.adminToken.out.keyRef "token";
                      BUCKET = config.bucket;
                      ACCESS_KEY_ID = self.serverKey.out.keyRef "accessKeyId";
                      SECRET_ACCESS_KEY = self.serverKey.out.keyRef "secretAccessKey";
                      KEY_NAME = "${scope.namespaceName}/${name}";
                      PERMISSIONS = builtins.toJSON config.permissions;
                      # null: a read-only instance leaves the rules alone.
                      LIFECYCLE_RULES = builtins.toJSON (if config.permissions.write then lifecycleRules else null);
                      MAX_SIZE = builtins.toJSON maxSize;
                    };
                    resources = {
                      requests = {
                        cpu = "50m";
                        memory = "64Mi";
                      };
                      limits.memory = "128Mi";
                    };
                    securityContext = {
                      allowPrivilegeEscalation = false;
                      capabilities.drop = [ "ALL" ];
                      readOnlyRootFilesystem = true;
                    };
                  }
                ];
              };
            };
          };
        }
        |> kix.withMountsOn "bucket" [
          (kix.mount.configMap self.script {
            mountPath = "/bucket";
            readOnly = true;
          })
        ]
        |> backendScope.mkJob;

      # Garage's outputs with the Job riding on every address, so whoever
      # reads `out.url` waits for the bucket to exist.
      s3 = scope.forwardEdges garage [ self.job ];

      root = {
        resource = self.job;
        out = contract.check scope (
          {
            inherit (self.s3) url host port;
            inherit (server) region;
            inherit (config) bucket permissions;
            pathStyle = true;
            credentials = key;
          }
          # The writer sets the bucket's rules, so only the writer knows
          # them. A read-only instance leaves the field out: unknown.
          // lib.optionalAttrs config.permissions.write {
            inherit (config.lifecycle) expireAfterDays;
          }
        );
      };
    };
}
