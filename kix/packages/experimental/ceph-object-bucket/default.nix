# ceph-object-bucket: one S3 bucket on a ceph-object-store and one access
# key that owns it, with the key in the consumer's own namespace. The
# package an application depends on for S3; it answers the `s3Bucket`
# contract.
#
# How it works: the package gives the object store one user per instance
# (CephObjectStoreUser), with the access key from the `accessKey` dependency
# and room for one bucket. A Job in this namespace then creates the bucket
# with that key and sets its lifecycle rules (bucket.py). The deploy runs the
# Job again when the options or a Kix-rendered key change.
#
# Rook's own way to do this, the ObjectBucketClaim, is not used: it
# generates the key in the cluster, and with reclaimPolicy Delete it deletes
# every object in the bucket together with the claim.
#
# Minimal instance, beside an app that takes deps.s3Bucket:
#
#   uploads = {
#     package = packages.experimental.ceph-object-bucket;
#     deps.accessKey = ref.apps.uploads-key;
#   };
#   uploads-key = {
#     package = packages.secret;
#     config = {
#       source = ./secrets/uploads-key.sops.yaml;
#       keys = [ "accessKeyId" "secretAccessKey" ];
#     };
#   };
#
# Dependencies:
#   cephObjectStore       the object store, in any namespace.
#   accessKey             a `secret` or `secret-ref` in this namespace with
#                         the keys `accessKeyId` and `secretAccessKey`. Make
#                         them up yourself, such as 20 and 40 random letters
#                         and digits. No two instances may share an
#                         `accessKeyId`.
#
# Where the key comes from decides what the package renders. A
# `packages.secret` with a SOPS `source`: the package renders a copy in the
# object store's namespace from the same file, because Rook reads a user's
# key only there. Any other secret: the site writes the copy itself, as the
# Secret `<instance>-<namespace>-access-key` in the object store's namespace
# with the same two keys, and the deploy waits for it. Rook also
# writes the Secret rook-ceph-object-user-<store>-<instance>-<namespace>
# there. Do not read it: Rook v1.21.5 leaves its key values empty for a user
# with a supplied key.
#
# Rotating the key: change both values in the secret. Rook replaces the
# user's key, and the old key stops working at once.
#
# What deleting destroys: the bucket and its objects stay. When the instance
# is gone and a deploy runs with `--prune`, Kix deletes the
# CephObjectStoreUser, and Rook holds the deletion while the user owns a
# bucket. The deploy then fails until someone empties and deletes the bucket.
# `lifecycle.expireAfterDays` does delete objects.
#
# `out` (the `s3Bucket` contract, `kix.contracts.experimental.s3Bucket`):
#   out.url, out.host, out.port   the object store's S3 endpoint, carrying an
#                                 edge to the Job, so a consumer starts after
#                                 its bucket exists
#   out.bucket                    the bucket name
#   out.region                    the object store's region
#   out.pathStyle                 true
#   out.credentials               the accessKey dependency
#   out.permissions               read, write, and owner are all true
#   out.expireAfterDays           `lifecycle.expireAfterDays`
#
# root = the Job.
#
# Limits:
#   - The key owns its bucket, so it can also delete the bucket and change
#     its settings. Read-only keys and buckets shared by several instances
#     are not supported.
#   - Renaming `bucket` fails, because the user may own one bucket. Copy the
#     objects to the bucket of a new instance instead.
#   - Do not rename an instance that holds data. The new name gets a new user
#     and a new, empty bucket, and the objects stay with the old user.
#   - Lifecycle rules that a consumer sets through S3 are replaced at the
#     next run of the Job.
#   - A new key from a source Kix does not decrypt does not run the Job
#     again. The Job is not needed for the new key to work.

{
  scope,
  lib,
  kix,
}:

let
  name = scope.instanceName;
  contract = kix.contracts.experimental.s3Bucket;
  days = lib.types.nullOr lib.types.ints.positive;
  quota = lib.types.nullOr kix.types.quantity;
in
{
  meta = {
    name = "ceph-object-bucket";
    description = "S3 bucket and access key on a Ceph object store, using a Secret in this namespace";
    owner = "platform";
    lifecycle = "stateful";
    scope = "namespace";
    defaultAliases = [ "s3Bucket" ];
  };

  options = {
    bucket = lib.mkOption {
      type = lib.types.strMatching "[a-z0-9][a-z0-9.-]{1,61}[a-z0-9]";
      default = "${scope.namespaceName}-${name}";
      defaultText = lib.literalExpression ''"<namespace>-<instance>"'';
      description = "Name of the bucket: 3 to 63 lowercase letters, digits, dots, or hyphens, starting and ending with a letter or digit. No two instances on one object store may use the same name.";
    };

    quota = {
      maxSize = lib.mkOption {
        type = quota;
        default = null;
        example = "100Gi";
        description = "Refuse writes once the bucket holds this much. Null sets no limit.";
      };
      maxObjects = lib.mkOption {
        type = lib.types.nullOr lib.types.ints.positive;
        default = null;
        example = 1000000;
        description = "Refuse writes once the bucket holds this many objects. Null sets no limit.";
      };
    };

    lifecycle = {
      expireAfterDays = lib.mkOption {
        type = days;
        default = null;
        example = 7;
        description = "Permanently delete objects this many days after they were last written. Null keeps them.";
      };
      abortIncompleteUploadsAfterDays = lib.mkOption {
        type = days;
        default = null;
        example = 1;
        description = "Delete the parts of unfinished multipart uploads this many days after the upload started. Null keeps them.";
      };
    };

    image = kix.options.image {
      inherit (kix.healthCheck.runtimes.python.image) repository tag digest;
      description = "Python image of the Job that creates and configures the bucket.";
    };
  };

  build =
    {
      self,
      config,
      cephObjectStore,
      accessKey,
      ...
    }:
    let
      store =
        if cephObjectStore.out ? crds.CephObjectStoreUser then
          cephObjectStore.out
        else
          scope.fail {
            message = "the cephObjectStore dependency has no out.crds, as with an import. This package creates a user in the object store's namespace with Rook's definitions.";
            fix = "Wire a managed ceph-object-store instance with deps.cephObjectStore = ref.<namespace>.<instance>.";
          };
      storeScope = scope.forService cephObjectStore;
      # Instances in different namespaces may share a name and an object
      # store, so what this package puts there carries its own namespace.
      userName = "${name}-${scope.namespaceName}";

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
      userLabels = {
        "app.kubernetes.io/name" = "ceph-object-bucket";
        "app.kubernetes.io/instance" = userName;
      };
      labels = scope.selectorLabels;

      # The object store's outputs with the Job riding on every address, so
      # whoever reads `out.url` waits for the bucket to exist. This is no part
      # of `build`, because a part here would render the definitions in the
      # object store's `out.crds` a second time.
      s3 = scope.forwardEdges cephObjectStore [ self.job ];

      keyRef = entry: {
        name = self.userKey.out.name;
        key = entry;
      };
    in
    {
      userKey =
        if sops != null then
          storeScope.mkSecret {
            name = "${userName}-access-key";
            inherit keys;
            inherit (sops) source;
            labels = userLabels;
            meta = {
              classification = "credential";
              rotationPolicy = "manual";
            };
          }
        else
          storeScope.mkSecretRef {
            name = "${userName}-access-key";
            inherit keys;
          };

      user = storeScope.mkCR store.crds.CephObjectStoreUser {
        name = userName;
        labels = userLabels;
        spec = {
          inherit (store) store;
          displayName = "${scope.namespaceName}/${name}";
          keys = [
            {
              accessKeyRef = keyRef "accessKeyId";
              secretKeyRef = keyRef "secretAccessKey";
            }
          ];
          quotas = {
            maxBuckets = 1;
          }
          // lib.optionalAttrs (config.quota.maxSize != null) { maxSize = toString config.quota.maxSize; }
          // lib.optionalAttrs (config.quota.maxObjects != null) { inherit (config.quota) maxObjects; };
        };
      };

      script = scope.mkResource {
        apiVersion = "v1";
        kind = "ConfigMap";
        name = "${name}-bucket";
        data."bucket.py" = builtins.readFile ./bucket.py;
      };

      job =
        {
          name = "${name}-bucket";
          inherit labels;
          requires = [ self.user ];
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
                      S3_URL = store.url;
                      S3_REGION = store.region;
                      BUCKET = config.bucket;
                      ACCESS_KEY_ID = key.out.keyRef "accessKeyId";
                      SECRET_ACCESS_KEY = key.out.keyRef "secretAccessKey";
                      LIFECYCLE = builtins.toJSON config.lifecycle;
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
        |> scope.mkJob;

      root = {
        resource = self.job;
        out = contract.check scope {
          inherit (s3) url host port;
          inherit (store) region;
          inherit (config) bucket;
          inherit (config.lifecycle) expireAfterDays;
          pathStyle = true;
          permissions = {
            read = true;
            write = true;
            owner = true;
          };
          credentials = key;
        };
      };
    };
}
