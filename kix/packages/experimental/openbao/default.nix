# openbao: OpenBao, a secrets manager (the MPL fork of HashiCorp Vault), as
# a StatefulSet on integrated Raft storage, with TLS from cert-manager and
# Kubernetes auth for external-secrets.
#
# Installs a StatefulSet with a volume per pod, a Service on port 8200, a
# headless Service for the Raft peers, the server's ServiceAccount and a
# ClusterRoleBinding to `system:auth-delegator` (Kubernetes auth reviews
# client tokens through the API server), a ConfigMap with the server
# configuration, and a cert-manager chain: a self-signed Issuer, a CA
# Certificate, a CA Issuer, and the server Certificate, whose Secret
# `<instance>-tls` carries the CA as `ca.crt`. OpenBao reloads a renewed
# server certificate itself (`tls_auto_reload`). With the default seal it
# also installs the reconcile Job, its ServiceAccount, and its ConfigMap.
#
# Dependencies:
#   certManager (required)     a managed cert-manager instance, for the
#                              Issuer and Certificate handles.
#   unsealKey (required with seal.type = "static", the default)
#                              a secret with key `key`: a 32-byte AES key,
#                              raw, hex (64 characters), or base64 (44, or
#                              43 unpadded URL-safe), with no trailing
#                              newline (`openssl rand -hex 32 | tr -d '\n'`).
#   previousUnsealKey (optional)
#                              the key before `unsealKey`, in the same form,
#                              while the key changes; see "Key change".
#   backupBucket (optional)    the `s3Bucket` contract, such as a
#                              garage-bucket instance. Raft snapshots go
#                              there; see "Backup".
#   storageClasses (optional)  the class of the volumes when
#                              `storage.storageClassName` is unset.
#   prometheus (optional)      a metrics listener, a metrics Service, a
#                              ServiceMonitor, and the alert rules while
#                              `metrics.enabled`.
#
# Minimal instance (`clusters/test-openbao.nix` evaluates this shape with
# `stringData`):
#
#   instances.secrets = {
#     openbao.package = packages.experimental.openbao;
#     openbao-unseal = {
#       package = packages.secret;
#       aliases = [ "unsealKey" ];
#       config.source = ./secrets/openbao-unseal.sops.yaml;
#       config.keys = [ "key" ];
#     };
#   };
#
# Upgrades. 2.7.3 to 2.7.4 is a patch release that changes how policies
# match. Before it checks `allowed_parameters`, `denied_parameters`, or
# `required_parameters`, OpenBao 2.7.4 converts each request parameter to
# the type its API declares: `token_policies=admin` becomes the list
# `["admin"]`, `token_ttl=1h` becomes the number 3600, and a deprecated name
# such as `policies` on an auth role becomes `token_policies`. A rule
# written for the old form no longer matches, so a `denied_parameters` rule
# can stop refusing requests without an error. The package's own policies
# use none of these keys.
#
# The first deploy restarts each pod once. On kind, 2.7.3 started on the
# Raft volumes that 2.7.4 had written, and 2.7.4 started again on those
# volumes after the rollback. Each time the static seal unsealed the pods,
# the reconcile Job completed, and the ExternalSecret read a new value. A
# Raft snapshot taken before the upgrade also restored on 2.7.3.
#
# Going back is not supported by upstream. Its upgrade guide says that
# replacing the binary "will not cleanly downgrade OpenBao" and that the
# data store must be rolled back too. A deploy takes no backup of its own,
# so take one first (see "Backup"). Going back means
# deploying the previous version of this package. When it runs an older minor
# release, the deploy stops with `[K3398]` until you pass
# `--accept-migrations`. Upstream's HA guide says
# not to fail over from a newer OpenBao to an older one. A deploy replaces
# the pods in order, so the peers run two versions for a while. On kind,
# three pods ran 2.7.3 and 2.7.4 together for a few seconds while they
# upgraded and again while they went back, and they kept their data.
#
# Unseal. With `seal.type = "static"` OpenBao unseals itself on every start
# with the key in `unsealKey`. Anyone who can read that Secret and a Raft
# volume can decrypt the data, so protection at rest is no stronger than
# the RBAC on Secrets in this namespace and the cluster's etcd encryption.
# `seal.type = "shamir"` keeps the unseal keys out of the cluster: a person
# runs `bao operator init` once and `bao operator unseal` on every pod after
# each start, and a deploy waits until they do. Transit and cloud KMS seals
# are not supported.
#
# Initialization. With the static seal, pod 0 initializes the cluster on its
# first start (OpenBao's declarative self-initialization). It enables
# Kubernetes auth and creates the policy and role `kix-reconcile`, bound
# only to the reconcile Job's ServiceAccount. The root token is revoked
# after that, and a person makes the recovery key (see below). On every
# change to `policies`, `kubernetesAuth.roles`, or `secretsEngines`, the
# reconcile Job logs in through that role and writes them. A policy or role
# that it wrote and that is no longer declared, it deletes. Its log lists
# the others that are not declared, which it leaves. A secrets engine that
# already exists is left as it is, and never deleted. A plan does not list such
# a deletion: it shows the ConfigMap `<instance>-reconcile` as changed, with the
# policy or role gone from it. People get access through a declared role and
# policy. With `seal.type = "shamir"` nothing is initialized, no Job runs, and
# the three options must stay empty.
#
# Replicas follow the cluster's availability level: one at `none`, three
# from `pod` up (two would lose quorum with either pod). Pods start in order
# and join pod 0 through `retry_join` over the headless Service. Standbys
# forward requests to the active pod, so the Service selects every pod.
# Scaling down leaves the removed pods in the Raft configuration until
# `bao operator raft remove-peer` removes them. Pod 0 on a new volume
# initializes a cluster only if there was none before. With three pods it
# asks the API server whether the claim `data-<instance>-1` exists, which
# the StatefulSet makes only after pod 0 was ready. If it exists, pod 0
# joins its peers. If the API server does not answer, pod 0 stops and starts
# again.
#
# Who can read every secret. The role `kix-reconcile` may write any policy,
# its own included, so it can give itself every right. Whoever can act as
# the ServiceAccount `<instance>-reconcile` therefore owns all secrets. That
# is everyone who may do one of these in the instance's namespace:
#
#   - create a token for a ServiceAccount (`serviceaccounts/token`);
#   - create a pod, or a Job or anything else that makes pods;
#   - run a command in a pod, or read Secrets: the unseal key and a volume or
#     a snapshot give the same.
#
# No policy in OpenBao limits them, so Kubernetes RBAC on this namespace is
# the real lock. Give the instance a namespace of its own, and let only its
# administrators create anything there. The audit log shows each sign-in
# with this role. To find who made the token, read the audit log of the
# Kubernetes API server.
#
# Recovery key. OpenBao makes none when it initializes itself. Make it right
# after the first deploy, once, and keep it outside the cluster. Without it,
# OpenBao runs, restarts, takes backups, and restores them as usual. Two
# things are not possible: a change of the unseal key, which then stops after
# its first deploy, and a new root token (`bao operator generate-root`), the
# way back in when a policy or role locks everybody out.
#
# OpenBao hands the key out only once. Let it encrypt the key to a person's
# GPG key, so that the key is never on a screen or in a log:
#
#   kubectl -n <namespace> create token <instance>-reconcile |
#     kubectl -n <namespace> exec -i <instance>-0 -- sh -c 'export BAO_ADDR=https://127.0.0.1:8200
#       BAO_TOKEN=$(bao write -field=token auth/kubernetes/login role=kix-reconcile jwt=-) && export BAO_TOKEN &&
#       bao write -f -field=keys_base64 sys/rotate/recovery/init secret_shares=1 secret_threshold=1 pgp_keys="$0" |
#       tr -d "[]"' "$(gpg --export <person> | base64 -w0)" > recovery-key
#
# Only that person can read it, with `base64 -d recovery-key | gpg -d`, which
# prints it in hexadecimal. Try that before you rely on it. Without
# `pgp_keys="$0"`, OpenBao hands out the key itself, in base64.
#
# Audit log. Every request and its response is one line of JSON in the log of
# the container, between the server's own lines, which are not JSON. A line
# says who asked, from where, for which path, and when. Values are hashed.
# The paths of secrets are not, and neither are the names of roles and
# users. Health probes write no lines.
#
# If OpenBao cannot write the log, it stops answering. OpenBao is made that
# way, so that nobody reads a secret without a trace. When the container's
# output is stuck, every request waits, while the health endpoint still
# answers 200 (alert OpenBaoAuditStuck). A log store that is down does not
# stop OpenBao.
#
# The kubelet rotates the log, and deletes the oldest part: by default it
# keeps five files of about 10 MiB for each container (`containerLogMaxSize`
# and `containerLogMaxFiles`). It looks every few seconds, so a flood of
# requests can take more for a short time. Collect the log if you need to
# keep it.
#
# Key change. It takes two deploys, and needs the recovery key:
#
#   1. Name the old key as `deps.previousUnsealKey` and its name as
#      `seal.previousKeyId`. Give `unsealKey` the new key and `seal.keyId` a
#      new name. Deploy. The pods restart one at a time. Then the reconcile
#      Job hands over leadership, and the new leader encrypts the stored keys
#      with the new key. Without a recovery key OpenBao would not do so: the
#      Job then fails, and its log says what to do.
#   2. OpenBao shows nowhere whether the new leader encrypted its keys. The
#      end of the Job's log names that pod and the time. If the pod's log
#      says "post-unseal upgrade seal keys failed" after that time, keep the
#      old key and find the cause.
#        kubectl -n <namespace> logs job/<instance>-reconcile
#        kubectl -n <namespace> logs <pod> | grep "upgrade seal keys"
#   3. If it does not say so, remove both settings and deploy.
#
# If a pod stays sealed after step 3, put the two settings back. The other
# pods go on, because the StatefulSet waits for that one. Backups from before
# the change still need the old key, so keep it as long as you keep them. To
# restore one, set it as in step 1.
#
# Backup. With a `backupBucket`, the CronJob `<instance>-backup` writes a
# Raft snapshot to the bucket on `backup.schedule`, every six hours by
# default, as `<backup.path>/<time in UTC>.snap`. It signs in with the role
# `kix-backup`, which may take snapshots and nothing else. To take one now:
#
#   kubectl -n <namespace> create job backup-now --from=cronjob/<instance>-backup
#
# A snapshot is encrypted. It opens only with the `unsealKey` of its time,
# so keep a copy of that key outside the cluster, for as long as you keep
# its snapshots. Without the key they are useless. Put the bucket somewhere
# that the loss of this cluster does not reach. The package deletes no
# snapshot: give the bucket a lifecycle rule, such as
# `lifecycle.expireAfterDays` of garage-bucket.
#
# Restore. It replaces everything OpenBao holds, its roles and policies
# included, and what was written since the backup is lost.
#
# If no pod has its data any more, make the instance again first, empty and
# with the same `unsealKey`. Delete the claims of all pods, also those whose
# volume is well: while the claim of pod 1 exists, pod 0 waits for its peers
# and initializes nothing. This destroys what the volumes still hold.
#
#   kubectl -n <namespace> scale statefulset/<instance> --replicas=0
#   kubectl -n <namespace> delete pvc data-<instance>-0 data-<instance>-1 data-<instance>-2
#
# Then deploy. The instance initializes itself. Now restore:
#
#   1. List the backups. Without a SNAPSHOT this Job changes nothing, and
#      names them in the log of its container `download`:
#        kubectl -n <namespace> create job list-backups --from=cronjob/<instance>-restore
#        kubectl -n <namespace> logs job/list-backups -c download
#   2. Restore one:
#        kubectl -n <namespace> create job restore --from=cronjob/<instance>-restore --dry-run=client -o json |
#          kubectl set env --local -f - SNAPSHOT=<name> -o json | kubectl apply -f -
#   3. When that Job is complete, restart every pod. Until then the pods that
#      are not active answer from their old data, and every health check says
#      that all is well:
#        kubectl -n <namespace> rollout restart statefulset/<instance>
#        kubectl -n <namespace> rollout status statefulset/<instance>
#   4. Check that each pod started after the Job completed. A pod that did
#      answers from the restored data. The cluster ID in `bao status` shows
#      nothing: every pod reports the restored one at once.
#        kubectl -n <namespace> get job restore -o jsonpath='{.status.completionTime}{"\n"}'
#        kubectl -n <namespace> get pods -l app.kubernetes.io/instance=<instance>,app.kubernetes.io/component=server -o custom-columns=POD:.metadata.name,STARTED:.status.startTime
#   5. If `policies`, `kubernetesAuth.roles`, or `secretsEngines` changed
#      since the backup, delete the Job `<instance>-reconcile` and deploy.
#
# What the instance made itself before the restore is gone: its roles, its
# sign-ins, and its recovery key. Those from the time of the backup count
# again.
#
# The restore signs in as the reconcile Job, so it needs a working role
# `kix-reconcile`. If that role is broken, restore into an instance with new
# volumes.
#
# `out`:
#   url, fqdn, port   the Service, as `https://<fqdn>:8200`.
#   caSecret          the Secret whose `ca.crt` signs the server certificate.
#   version           the OpenBao version `image.tag` names.
#   externalSecretsProvider scope { serviceAccount; role; mount; }
#       Returns `{ vault = ...; }` for the `spec.provider` of a
#       ClusterSecretStore built with external-secrets'
#       `out.mkClusterSecretStore`: the server, the CA from `caSecret`, the
#       mount `mount` as `path` with its KV version, and Kubernetes auth as
#       role `role` with a token of `serviceAccount` (a ServiceAccount
#       resource in the caller's scope). It refuses a role that is not
#       declared or that does not bind that ServiceAccount and namespace,
#       and a mount that is not a declared `kv` secrets engine. The store
#       is ordered after the reconcile Job. A namespaced SecretStore cannot
#       read the CA Secret from this namespace; set the ClusterSecretStore's
#       `conditions` to limit the namespaces that use it.
#
# Network policy: an intent opens egress to the API server for the server
# pods, for token reviews and for the claim pod 0 asks about. A ClusterSecretStore built from
# `out.externalSecretsProvider` names the Service address, and the
# external-secrets package declares that its controller dials a store's
# provider, so Kix opens the controller's egress to port 8200 and this
# instance's ingress from the controller.
#
# Known limits:
#   - If self-initialization fails on pod 0's first start, OpenBao has
#     already written to the volume and revoked the root token, and ends
#     with `self-initialization failed: refusing to unseal` on every later
#     start. Delete the claim `data-<instance>-0` and the pod, and let it
#     start again. The volume holds no secrets, because nobody could sign in
#     yet. The pod's status says so too. A missing ServiceAccount token does
#     not lead here: the pod stops before it writes.
#   - A new `unsealKey` value under the old `seal.keyId` restarts the pods,
#     and they cannot unseal the existing data until the old value is back.
#     The build cannot see it. Change the key as "Key change" says.
#
# Metrics: with a prometheus dependency and `metrics.enabled`, each pod
# opens a second listener on TCP 8202 that serves only `/v1/sys/metrics`,
# without TLS and without a token (`metrics_only`,
# `unauthenticated_metrics_access`), so standbys and sealed pods report
# too. The listener refuses every other path, but its metrics name mounts,
# auth methods, and policies; under network policy only the scrape reaches
# it. The ServiceMonitor asks for `format=prometheus`. The package sets
# `telemetry.disable_hostname`, without which gauge names carry the pod
# name, and `telemetry.prometheus_retention_time`, and refuses those and
# `telemetry.metrics_prefix` in `settings`.
#
# Alerts: a PrometheusRule `<instance>-alerts` selects the metrics
# Service's series. Several gauges keep their last value for
# `prometheus_retention_time` after a pod seals, and the autopilot gauges
# after a pod stops being the leader, so the rules read them only from
# unsealed pods and the active pod.
#   OpenBaoDown (critical)            no pod answers a scrape.
#   OpenBaoAllSealed (critical)       every pod is sealed, so OpenBao serves
#                                     no request.
#   OpenBaoNoActiveNode (critical)    pods are unsealed but none is active,
#                                     so requests fail.
#   OpenBaoAuditFailing (critical)    no audit device could log a request,
#                                     so OpenBao refused it. One failing
#                                     device among several that log does
#                                     not count; that shows only in the
#                                     server log.
#   OpenBaoAuditStuck (critical)      requests wait and no audit line is
#                                     written, as when the container's
#                                     output is stuck.
#   OpenBaoSealed (warning, 3 replicas)
#                                     one pod is sealed while another is
#                                     not. With the static seal check the
#                                     `unsealKey` Secret; with shamir, run
#                                     `bao operator unseal`.
#   OpenBaoRaftUnhealthy (warning, 3 replicas)
#                                     autopilot reports an unhealthy Raft
#                                     peer, or the cluster tolerates no
#                                     further peer failure.
#   OpenBaoBackupMissing (warning, with a backupBucket)
#                                     the last backup that reached the
#                                     bucket is older than `backup.maxAge`.
#   OpenBaoBackupNeverCompleted (warning, with a backupBucket)
#                                     no backup has reached the bucket yet.
#                                     Both read kube-state-metrics.
#   OpenBaoMetricsMissing (warning)   pods are scraped but report no
#                                     OpenBao metrics.
# Left to
# prometheus-default-rules: full volumes (KubePersistentVolumeFillingUp),
# crash loops, and a failed reconcile Job (KubeJobFailed); the server
# certificate to cert-manager's alerts. Lease and token counts depend on
# the site.
#
# Escape hatches: `settings` for server configuration keys the package does
# not set, `env`, and the instance's `partsOverlays`. The web UI is
# not configured.

{
  scope,
  lib,
  kix,
  availability,
}:

let
  c = import ./common.nix { inherit lib kix scope; };
  inherit (c)
    release
    minVersion
    name
    ns
    metricsServiceName
    reconcileRole
    backupRole
    validName
    validMountPath
    reservedMount
    roleType
    engineType
    ;

  replicas = kix.availability.pick availability {
    none = 1;
    pod = 3;
    node = 3;
    zone = 3;
  };
in
{
  meta = {
    version = release;
    description = "OpenBao, a secrets manager, on integrated Raft storage with Kubernetes auth";
    owner = "platform";
    lifecycle = "stateful";
    defaultAliases = [ "openbao" ];
    network.intents.tokenReview.egress = [ { to = "apiserver"; } ];
    # OpenBao's docs support the three most recent Kubernetes minor releases
    # (website/content/partials/kubernetes-supported-versions.mdx at v2.7.4).
    # Kubernetes 1.38.0 came out the day before OpenBao 2.7.4.
    # The package uses only v1 APIs and Kubernetes TokenReview, and no
    # version is known to fail, so no hard range is set. Move `supported`
    # with `release`.
    k8s.supported = {
      minVersion = "1.36";
      maxVersion = "1.38";
      source = "the supported Kubernetes versions in OpenBao's documentation";
    };
  };

  assertions =
    { config, ... }:
    let
      policyNames = builtins.attrNames config.policies;
      roleNames = builtins.attrNames config.kubernetesAuth.roles;
      enginePaths = builtins.attrNames config.secretsEngines;
      bad = pred: names: builtins.filter (n: !(pred n)) names;
      show = names: lib.concatMapStringsSep ", " builtins.toJSON names;
      unknownPolicies = lib.concatLists (
        lib.mapAttrsToList (
          role: r:
          map (p: "${role} -> ${p}") (
            builtins.filter (p: p != "default" && !(config.policies ? ${p})) r.token_policies
          )
        ) config.kubernetesAuth.roles
      );
      declared = policyNames ++ roleNames ++ enginePaths;
      imageTag = builtins.unsafeDiscardStringContext config.image.tag;
      tagVersion = builtins.match "v?([0-9]+\\.[0-9]+)(\\..*)?" imageTag;
    in
    [
      {
        assertion =
          tagVersion == null || builtins.compareVersions (builtins.head tagVersion) minVersion >= 0;
        message = "image.tag \"${imageTag}\" is older than OpenBao ${minVersion}, which added the tls_auto_reload listener option the package sets. Remove image.tag or set a ${minVersion} or later tag.";
      }
      {
        assertion = config.seal.type == "static" || declared == [ ];
        message = "seal.type is \"shamir\", and policies, kubernetesAuth.roles, or secretsEngines declare ${show declared}. They are applied by a Job that logs in through the role self-initialization creates, and self-initialization needs the static seal. Remove them and configure OpenBao through its API, or set seal.type = \"static\".";
      }
      {
        assertion = config.seal.previousKeyId == null || config.seal.previousKeyId != config.seal.keyId;
        message = "seal.previousKeyId and seal.keyId are both \"${config.seal.keyId}\", so OpenBao cannot tell the two keys apart. Give the new key a new seal.keyId.";
      }
      {
        assertion = bad validName policyNames == [ ];
        message = "policies has the names ${show (bad validName policyNames)}; a name starts with a letter or digit and holds only letters, digits, '_', '.', and '-'.";
      }
      {
        assertion =
          lib.intersectLists [
            "root"
            reconcileRole
            backupRole
          ] policyNames == [ ];
        message = "policies declares \"root\", \"${reconcileRole}\", or \"${backupRole}\"; OpenBao owns root, and the package writes the other two for its own Jobs. Rename the policy.";
      }
      {
        assertion = bad validName roleNames == [ ];
        message = "kubernetesAuth.roles has the names ${show (bad validName roleNames)}; a name starts with a letter or digit and holds only letters, digits, '_', '.', and '-'.";
      }
      {
        assertion =
          lib.intersectLists [
            reconcileRole
            backupRole
          ] roleNames == [ ];
        message = "kubernetesAuth.roles declares \"${reconcileRole}\" or \"${backupRole}\", which the package writes for its own Jobs. Rename the role.";
      }
      {
        assertion = unknownPolicies == [ ];
        message = "kubernetesAuth.roles name policies that policies does not declare: ${lib.concatStringsSep ", " unknownPolicies}. Declare them in policies, or use \"default\".";
      }
      {
        assertion =
          bad validMountPath enginePaths == [ ] && builtins.filter reservedMount enginePaths == [ ];
        message = "secretsEngines has the paths ${
          show (bad validMountPath enginePaths ++ builtins.filter reservedMount enginePaths)
        }; a path is segments of letters, digits, '_', '.', and '-' joined by '/', without a leading or trailing '/', outside sys/, auth/, identity/, and cubbyhole/.";
      }
    ];

  deps.certManager.instanceOf = {
    package = "experimental.cert-manager";
    reads = [ "crds.Certificate" ];
  };

  deps.backupBucket.contract = kix.contracts.s3Bucket;

  options = {
    image = kix.options.image {
      repository = "quay.io/openbao/openbao";
      tag = release;
      digest = "sha256:6e7c059d654591ae0bc342e9d86d7f8e8c63ecc3353d1b7ea9087da302969908";
      description = "Image of the server and of the reconcile Job, which runs its `bao` CLI.";
    };

    resources = kix.options.resources {
      requests = {
        cpu = "250m";
        memory = "256Mi";
      };
      limits = {
        cpu = "2";
        memory = "1Gi";
      };
    };

    seal = {
      type = lib.mkOption {
        type = lib.types.enum [
          "static"
          "shamir"
        ];
        default = "static";
        description = ''
          `static`: OpenBao unseals itself with the key from the `unsealKey`
          dependency and initializes itself on its first start. Anyone who
          can read that Secret and a volume can decrypt the data.
          `shamir`: a person initializes OpenBao and unseals every pod after
          each start; `policies`, `kubernetesAuth.roles`, and
          `secretsEngines` must be empty.
        '';
      };
      keyId = lib.mkOption {
        type = lib.types.strMatching "[A-Za-z0-9_.-]+";
        default = "1";
        description = "Name of the key in `unsealKey`, which OpenBao records with what the key encrypts (`current_key_id`). Give every new key a new name. A new value under the old name leaves restarted pods sealed until the old value is back.";
      };
      previousKeyId = lib.mkOption {
        type = lib.types.nullOr (lib.types.strMatching "[A-Za-z0-9_.-]+");
        default = null;
        example = "1";
        description = "Name of the key in `previousUnsealKey` (`previous_key_id`): the `keyId` it had. Set it only while the key changes, or to restore a backup from the time of that key.";
      };
    };

    storage = {
      size = lib.mkOption {
        type = kix.types.quantity;
        default = "10Gi";
        description = "Volume requested for each pod, holding the Raft log and snapshots.";
      };
      storageClassName = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        description = "StorageClass of the volumes. Null takes the class from the storageClasses dependency, or with none the cluster default.";
      };
    };

    backup = {
      schedule = lib.mkOption {
        type = lib.types.nonEmptyStr;
        default = "17 */6 * * *";
        description = "When a snapshot goes to the `backupBucket` dependency, in cron syntax and UTC.";
      };
      maxAge = lib.mkOption {
        type = kix.types.promDuration;
        default = "1d";
        description = "Age of the last completed backup at which `OpenBaoBackupMissing` fires, as a Prometheus duration. Set it above the longest gap that `backup.schedule` leaves.";
      };
      path = lib.mkOption {
        type = lib.types.strMatching "[A-Za-z0-9_.-]+(/[A-Za-z0-9_.-]+)*";
        default = "openbao";
        description = "Path in the bucket for this instance's snapshots. Give each OpenBao that shares a bucket its own.";
      };
      image = kix.options.image {
        repository = "docker.io/rclone/rclone";
        tag = "1.76.1";
        digest = "sha256:62dae32d3bf7a5d665b6bdb184ae8a154f94a4ef3481de0172d9f25768166134";
        description = "Image of rclone, which writes snapshots to the bucket and reads them for a restore.";
      };
    };

    policies = lib.mkOption {
      type = lib.types.attrsOf lib.types.lines;
      default = { };
      example = {
        app-read = ''path "secret/data/app/*" { capabilities = ["read"] }'';
      };
      description = "ACL policies in HCL, by name, written by the reconcile Job. `root`, `kix-reconcile`, and `kix-backup` are refused. A policy removed here is deleted from OpenBao, and a token that has it loses its rights at once. The plan shows this as a change of the ConfigMap `<instance>-reconcile`, not as a deletion.";
    };

    kubernetesAuth.roles = lib.mkOption {
      type = lib.types.attrsOf roleType;
      default = { };
      example = {
        external-secrets = {
          bound_service_account_names = [ "app-store" ];
          bound_service_account_namespaces = [ "app" ];
          token_policies = [ "app-read" ];
        };
      };
      description = "Roles of the Kubernetes auth method at `auth/kubernetes`, by name, as the body of `auth/kubernetes/role/<name>`, written by the reconcile Job. `kix-reconcile` and `kix-backup` are refused. A role removed here is deleted from OpenBao, and nobody can sign in with it. A token that it gave out works until it ends; to stop that too, remove its policy. The plan shows this as a change of the ConfigMap `<instance>-reconcile`, not as a deletion.";
    };

    secretsEngines = lib.mkOption {
      type = lib.types.attrsOf engineType;
      default = { };
      example = {
        secret = {
          type = "kv";
          options.version = "2";
        };
      };
      description = "Secrets engines by mount path, as the body of `sys/mounts/<path>`. The reconcile Job enables a missing engine and leaves an existing one of the same type unchanged; one of another type fails the Job.";
    };

    auditLog.enabled = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Write every request and its response to the container's log, as JSON. Secret values, passwords, and tokens appear only as hashes. OpenBao refuses to turn this off through its API. When OpenBao cannot write the log, as when the output is stuck, it answers no request.";
    };

    settings = lib.mkOption {
      type = lib.types.attrsOf lib.types.anything;
      default = { };
      example = {
        log_level = "debug";
      };
      description = "Server configuration keys merged over the package's, as JSON. The package sets `listener`, `storage`, `seal`, `api_addr`, `cluster_addr`, and `initialize`, and refuses them here; with metrics, also `telemetry.disable_hostname`, `telemetry.prometheus_retention_time`, and `telemetry.metrics_prefix`. Audit devices in `audit` are added to the one of `auditLog`. Give each a `description`: without one, OpenBao does not start.";
    };

    env = kix.options.env // {
      description = "Extra environment variables of the server container. The addresses, Raft, and seal variables are set by the package.";
    };

    metrics = kix.options.monitor;
  };

  build = [
    ./server.nix
    ./reconcile.nix
    ./backup.nix

    # DI passes a build function only the arguments its formals name, so
    # the wrapper names every argument kix.monitor reads.
    (
      {
        self,
        config,
        scope,
        lib,
        prometheus ? null,
        backupBucket ? null,
        ...
      }@args:
      let
        sel = ''namespace="${ns}",service="${metricsServiceName}"'';
        by = "namespace, service";
        instance = "OpenBao ${ns}/${name}";
        # The gauges of pods that are unsealed, and of the active pod. Other
        # pods keep exporting the values they had before they sealed or
        # stepped down. Each pod also exports a `vault_core_unsealed` at 0
        # without the `cluster` label from before its first unseal, for
        # `prometheus_retention_time`, so a per-pod read must take the
        # `max` over the pod's series.
        unsealed = "on (${by}, pod) vault_core_unsealed{${sel}} == 1";
        active = "on (${by}, pod) vault_core_active{${sel}} == 1";
        backups = ''kube_cronjob_status_last_successful_time{namespace="${ns}",cronjob="${name}-backup"}'';
        backupPeriod = kix.schedules.period config.backup.schedule;
        maxBackupAge =
          if backupPeriod != null && backupPeriod > kix.durations.toSeconds config.backup.maxAge then
            scope.fail {
              option = "backup.maxAge";
              message = "backup.schedule \"${config.backup.schedule}\" can leave ${kix.durations.fromSeconds backupPeriod} between two backups, and the alert OpenBaoBackupMissing fires after ${config.backup.maxAge} (backup.maxAge), so it would fire although every backup works.";
              fix = "Set backup.maxAge to more than ${kix.durations.fromSeconds backupPeriod}, or back up more often.";
            }
          else
            config.backup.maxAge;
        fromLeader = metric: "${metric}{${sel}} and ${active} and ${unsealed}";
      in
      kix.monitor {
        service = "metricsService";
        path = "/v1/sys/metrics";
        # OpenBao answers in its own JSON format unless asked for Prometheus
        # text, by this parameter or by an OpenMetrics Accept header, which
        # not every scraper sends.
        params.format = [ "prometheus" ];
        alerts = {
          OpenBaoDown = {
            expr = kix.targetDownExpr { selector = sel; };
            "for" = "10m";
            severity = "critical";
            summary = "OpenBao is down.";
            description = "No pod of ${instance} has answered a scrape for 10 minutes, so clients cannot read secrets. Check the pods of the StatefulSet ${name} in ${ns}.";
          };
          OpenBaoAllSealed = {
            expr = "max by (${by}) (vault_core_unsealed{${sel}}) == 0";
            "for" = "5m";
            severity = "critical";
            summary = "Every OpenBao pod is sealed.";
            description = "Every pod of ${instance} has been sealed for 5 minutes, so OpenBao serves no request. ${
              if config.seal.type == "static" then
                "The pods unseal themselves with the key in the unsealKey Secret; check that Secret and the pod logs."
              else
                "Unseal each pod with `bao operator unseal`."
            }";
          };
          OpenBaoNoActiveNode = {
            expr = "max by (${by}) (vault_core_unsealed{${sel}}) == 1 unless on (${by}) max by (${by}) (vault_core_active{${sel}} and ${unsealed}) == 1";
            "for" = "5m";
            severity = "critical";
            summary = "OpenBao has no active pod.";
            description = "Pods of ${instance} are unsealed but none has been active for 5 minutes, so requests fail. The pods cannot elect a Raft leader; check their logs and `bao operator raft list-peers`.";
          };
          # OpenBao adds to both counters on every audited request, zero when
          # logging succeeds, so the series exist before the first failure.
          # The ten-minute window already spans a restart, so the rule has
          # no `for`.
          OpenBaoAuditFailing = {
            expr = "sum by (${by}) (increase(vault_audit_log_request_failure{${sel}}[10m])) > 0 or sum by (${by}) (increase(vault_audit_log_response_failure{${sel}}[10m])) > 0";
            severity = "critical";
            summary = "OpenBao refuses requests it cannot audit.";
            description = "No audit device of ${instance} could log some requests in the last 10 minutes, so OpenBao refused them. Check the audit devices (`bao audit list`) and the space or endpoint they write to.";
          };
          # A device that blocks counts no failure, and the health endpoint
          # still answers 200.
          OpenBaoAuditStuck = {
            expr = "min by (${by}, pod) (min_over_time(vault_core_in_flight_requests{${sel}}[5m])) > 0 and sum by (${by}, pod) (increase(vault_audit_log_request_count{${sel}}[5m])) == 0";
            "for" = "5m";
            severity = "critical";
            summary = "OpenBao's requests wait for the audit log.";
            description = "Requests to pod {{ $labels.pod }} of ${instance} have been waiting for 10 minutes, and the pod has written no audit line in that time. OpenBao answers no request that it cannot log. Check that the node's container runtime reads the pod's output (`kubectl logs`) and that the node's disk has space. Then restart the pod.";
          };
          OpenBaoMetricsMissing = {
            expr = "count by (${by}) (up{${sel}} == 1) unless on (${by}) count by (${by}) (vault_core_unsealed{${sel}})";
            "for" = "15m";
            severity = "warning";
            summary = "OpenBao reports no metrics.";
            description = "The pods of ${instance} are scraped but report no vault_core_unsealed, so the seal and leader alerts cannot fire. Check `settings.telemetry` for a filter that drops the vault.core metrics, and the server log.";
          };
        }
        // lib.optionalAttrs (backupBucket != null) {
          OpenBaoBackupMissing = {
            expr = "time() - max by (namespace) (${backups}) > ${toString (kix.durations.toSeconds maxBackupAge)}";
            "for" = "15m";
            severity = "warning";
            summary = "OpenBao has no recent backup.";
            description = "The last backup of ${instance} that reached the bucket is {{ $value | humanizeDuration }} old, over ${maxBackupAge} (backup.maxAge). Check the Jobs of the CronJob ${name}-backup in ${ns} and their logs.";
          };
          OpenBaoBackupNeverCompleted = {
            expr = "group by (namespace) (vault_core_unsealed{${sel}}) unless on (namespace) group by (namespace) (${backups})";
            "for" = maxBackupAge;
            severity = "warning";
            summary = "OpenBao has never been backed up.";
            description = "For ${maxBackupAge}, Kubernetes has recorded no completed backup of ${instance}. Check the Jobs of the CronJob ${name}-backup in ${ns} and their logs. This alert also fires when kube-state-metrics is not scraped.";
          };
        }
        // lib.optionalAttrs (replicas > 1) {
          OpenBaoSealed = {
            expr = "max by (${by}, pod) (vault_core_unsealed{${sel}}) == 0 and on (${by}) max by (${by}) (vault_core_unsealed{${sel}}) == 1";
            "for" = "10m";
            severity = "warning";
            summary = "An OpenBao pod is sealed.";
            description = "Pod {{ $labels.pod }} of ${instance} has been sealed for 10 minutes, so it serves no request and one more lost pod stops OpenBao. ${
              if config.seal.type == "static" then
                "It unseals itself with the key in the unsealKey Secret; check that Secret and the pod log."
              else
                "Unseal it with `bao operator unseal`."
            }";
          };
          # Autopilot reports healthy = 0 when a peer lags or does not
          # answer, and failure_tolerance = 0 when losing one more voter
          # loses quorum.
          OpenBaoRaftUnhealthy = {
            expr = "min by (${by}) (${fromLeader "vault_autopilot_healthy"}) == 0 or min by (${by}) (${fromLeader "vault_autopilot_failure_tolerance"}) < 1";
            "for" = "10m";
            severity = "warning";
            summary = "OpenBao's Raft cluster is degraded.";
            description = "The active pod of ${instance} reports an unhealthy Raft peer or no failure tolerance, so losing one more pod stops OpenBao. Check `bao operator raft autopilot state` and the pods that it names.";
          };
        };
      } args
    )
  ];
}
