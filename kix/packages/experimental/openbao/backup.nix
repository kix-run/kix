# The CronJob that writes Raft snapshots to the bucket, and the suspended one
# that a person starts to restore one.

{
  self,
  config,
  clusterConfig,
  scope,
  lib,
  kix,
  backupBucket ? null,
  ...
}:

let
  c = import ./common.nix { inherit lib kix scope; };
  inherit (c)
    name
    dirs
    labelsFor
    uid
    gid
    containerSecurity
    reconcileRole
    backupRole
    ;

  denied = builtins.filter (right: !(bucket.permissions.${right} or true)) [
    "read"
    "write"
  ];
  enabled =
    if backupBucket == null then
      false
    else if config.seal.type != "static" then
      scope.fail {
        dependency = "backupBucket";
        message = "deps.backupBucket is set and seal.type is \"${config.seal.type}\". The backup signs in with a role that the reconcile Job writes, and that Job needs the static seal.";
        fix = "Remove deps.backupBucket and take snapshots with `bao operator raft snapshot save`, or set seal.type = \"static\".";
      }
    else if denied != [ ] then
      scope.fail {
        dependency = "backupBucket";
        message = "The key of the bucket ${backupBucket._meta.namespaceName}/${backupBucket._meta.instanceName} may not ${lib.concatStringsSep " or " denied} objects. The backup writes its snapshots there, and a restore reads them.";
        fix = "Give the key read and write permission on the bucket, or set deps.backupBucket to a bucket whose key has both.";
      }
    else
      true;
  only = lib.mapAttrs (_: value: if enabled then value else null);
  bucket = backupBucket.out;

  tokenDir = "/var/run/secrets/openbao";

  container = step: image: env: {
    name = step;
    image = kix.image.ref image;
    imagePullPolicy = image.pullPolicy;
    command = [
      "/bin/sh"
      "/backup/backup.sh"
      step
    ];
    env = kix.mkEnvVars ({ HOME = "/tmp"; } // env);
    resources = {
      requests = {
        cpu = "10m";
        memory = "64Mi";
      };
      limits = {
        cpu = "500m";
        memory = "256Mi";
      };
    };
    securityContext = containerSecurity;
  };

  baoContainer =
    step: role: env:
    container step config.image (
      {
        BAO_ADDR = c.serviceUrl self;
        BAO_CACERT = "${dirs.tls}/ca.crt";
        ROLE = role;
        TOKEN_FILE = "${tokenDir}/token";
      }
      // env
    )
    // {
      volumeMounts = [
        {
          name = "ca";
          mountPath = dirs.tls;
          readOnly = true;
        }
        {
          name = "token";
          mountPath = tokenDir;
          readOnly = true;
        }
      ];
    };

  rcloneContainer =
    step: env:
    container step config.backup.image (
      {
        RCLONE_CONFIG_BUCKET_TYPE = "s3";
        RCLONE_CONFIG_BUCKET_PROVIDER = "Other";
        RCLONE_CONFIG_BUCKET_ENDPOINT = bucket.url;
        RCLONE_CONFIG_BUCKET_REGION = bucket.region;
        RCLONE_CONFIG_BUCKET_FORCE_PATH_STYLE = lib.boolToString (bucket.pathStyle or false);
        RCLONE_CONFIG_BUCKET_ACCESS_KEY_ID = bucket.credentials.out.keyRef "accessKeyId";
        RCLONE_CONFIG_BUCKET_SECRET_ACCESS_KEY = bucket.credentials.out.keyRef "secretAccessKey";
        BUCKET_PATH = "${bucket.bucket}/${config.backup.path}";
      }
      // env
    );

  cronJob =
    {
      component,
      serviceAccount,
      spec,
      podSpec,
    }:
    {
      name = "${name}-${component}";
      labels = labelsFor component;
      # The reconcile Job writes the role that the backup signs in with.
      requires = [ self.reconcile ];
      spec = {
        concurrencyPolicy = "Forbid";
        jobTemplate.spec = {
          backoffLimit = 3;
          activeDeadlineSeconds = 1800;
          template = {
            metadata.labels = labelsFor component;
            spec = {
              inherit serviceAccount;
              restartPolicy = "Never";
              # Only OpenBao's own container gets a token, through `token`.
              automountServiceAccountToken = false;
              securityContext = {
                runAsNonRoot = true;
                runAsUser = uid;
                runAsGroup = gid;
                fsGroup = gid;
                seccompProfile.type = "RuntimeDefault";
              };
              volumes = [
                {
                  name = "ca";
                  secret = {
                    secretName = c.tlsSecret self;
                    items = [
                      {
                        key = "ca.crt";
                        path = "ca.crt";
                      }
                    ];
                  };
                }
                {
                  name = "token";
                  projected.sources = [
                    {
                      serviceAccountToken = {
                        path = "token";
                        expirationSeconds = 3600;
                      };
                    }
                  ];
                }
              ];
            }
            // podSpec;
          };
        };
      }
      // spec;
    }
    |> kix.withMountsOn (map (c: c.name) (podSpec.initContainers ++ podSpec.containers)) [
      (kix.mount.configMap self.backupScript {
        name = "backup";
        mountPath = "/backup";
        readOnly = true;
      })
      (kix.mount.emptyDir {
        name = "snapshot";
        mountPath = "/snapshot";
      })
      (kix.mount.emptyDir {
        name = "tmp";
        mountPath = "/tmp";
      })
    ]
    |> scope.mkCronJob;

  # Null for a bucket in the cluster, whose policy Kix derives from the
  # address in the pods.
  bucketEgress =
    component:
    kix.operandPolicy {
      inherit scope;
      name = "${name}-${component}-bucket";
      operandOf = null;
      selector = labelsFor component;
      outside = kix.contracts.s3Bucket.helpers.outside {
        inherit scope;
        inherit (clusterConfig) clusterDomain;
        dep = backupBucket;
        dependency = "backupBucket";
      };
    };
in
only {
  backupScript = scope.mkResource {
    apiVersion = "v1";
    kind = "ConfigMap";
    name = "${name}-backup";
    data."backup.sh" = builtins.readFile ./backup.sh;
  };

  backupServiceAccount = scope.mkResource {
    apiVersion = "v1";
    kind = "ServiceAccount";
    name = "${name}-backup";
  };

  backup = cronJob {
    component = "backup";
    serviceAccount = self.backupServiceAccount;
    spec = { inherit (config.backup) schedule; };
    podSpec = {
      initContainers = [ (baoContainer "save" backupRole { }) ];
      containers = [ (rcloneContainer "upload" { }) ];
    };
  };

  # Signs in as the reconcile Job, which can already write any policy, so
  # nobody gains a new right.
  restore = cronJob {
    component = "restore";
    serviceAccount = self.reconcileServiceAccount;
    spec = {
      schedule = "0 0 1 1 *";
      suspend = true;
    };
    podSpec = {
      initContainers = [ (rcloneContainer "download" { SNAPSHOT = ""; }) ];
      containers = [ (baoContainer "restore" reconcileRole { SNAPSHOT = ""; }) ];
    };
  };

  backupEgress = bucketEgress "backup";
  restoreEgress = bucketEgress "restore";
}
