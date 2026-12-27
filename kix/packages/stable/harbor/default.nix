# harbor: the Harbor OCI container registry.
#
# Components: core (API and auth), portal (web UI), registry (blob storage,
# with the registryctl sidecar), jobservice (replication, garbage
# collection, and other async jobs), and exporter (Harbor-wide metrics).
# The database and the cache are dependencies, not sub-components.
#
# Dependencies:
#   database (required)       a logical PostgreSQL database honouring the
#                             Postgres database contract
#                             (kix.contracts.postgresDatabase), such as
#                             stackgres-database or an RDS import. Harbor
#                             reads the role and password from
#                             out.credentials, and out.tls (whether the
#                             server speaks TLS); without it, set
#                             database.sslmode.
#   redis (required)          a Redis cache and job queue honouring
#                             kix.contracts.redis: a valkey, or a
#                             kix.mkImport. With out.tls = true, Harbor
#                             connects over TLS and checks the server's
#                             certificate against the public CAs and
#                             caBundle. Harbor asks Sentinel for the primary
#                             when the server publishes out.sentinel. With
#                             TLS, it connects to Sentinel over TLS too, and
#                             the certificates must cover the names Sentinel
#                             announces. Harbor uses fixed
#                             database indexes 0 to 2 and a fixed job-queue
#                             prefix, so give each Harbor instance its own
#                             server; for a second Harbor in one namespace,
#                             wire deps.redis = ref.<ns>.<valkey>.
#   storage (required without s3Bucket)  a persistent volume for registry
#                             blobs.
#   s3Bucket (optional)       a bucket honouring kix.contracts.s3Bucket, such
#                             as a garage-bucket instance or a kix.mkImport,
#                             in place of `storage`; see "Object storage".
#   harborSecrets (required)  a Secret declaring the keys in `secretKeys` in
#                             common.nix.
#   caBundle (optional)       a Secret declaring `ca.crt`: extra CA certificates
#                             (PEM) for a replication source, an OIDC provider,
#                             a database, or a Redis server behind a private
#                             CA.
#   ingressNginx / gateway / clusterIssuer (optional)  the route and its TLS,
#                             through kix.expose.
#   prometheus (optional)     the exporter, ServiceMonitors, and alerts.
#   reloader (optional)       restarts pods when a secret-ref Secret changes.
#   oidc (optional)           single sign-on, through an OpenID Connect
#                             client honouring kix.contracts.oidc; see below.
#
#   instances.harbor = {
#     harbor.package = packages.harbor;
#     harbor-secrets = {
#       package = packages.secret;
#       aliases = [ "harborSecrets" ];
#       config = {
#         source = ./harbor.sops.yaml;
#         keys = [ "adminPassword" "secretKey" "coreSecret" "jobserviceSecret"
#                  "csrfKey" "registryHttpSecret" "registryPassword" "tokenPrivateKey" ];
#       };
#     };
#     harbor-registry = {
#       package = packages.persistent-volume-claim;
#       aliases = [ "storage" ];
#       config.size = "100Gi";
#     };
#     harbor-valkey.package = packages.valkey;
#     valkey-password = {
#       package = packages.secret;
#       aliases = [ "valkeyPassword" ];
#       config = { source = ./valkey.sops.yaml; keys = [ "password" ]; };
#     };
#     harbor-db = {
#       package = packages.experimental.stackgres-database;
#       aliases = [ "database" ];
#       config.database = "registry";
#     };
#     harbor-db-password = {
#       package = packages.secret;
#       aliases = [ "password" ];
#       config = { source = ./harbor-db.sops.yaml; keys = [ "password" ]; };
#     };
#   };
#
# A SOPS secret lists its keys in `keys`, because Kix cannot read the
# encrypted file during evaluation. Generate the values with:
#   secretKey        openssl rand -hex 8    (exactly 16 characters)
#   csrfKey          openssl rand -hex 16   (exactly 32 characters)
#   tokenPrivateKey  openssl genrsa -traditional 4096
#   the others       openssl rand -hex 16
#
# Harbor core needs the token key in PKCS #1 form: the file starts with
# `-----BEGIN RSA PRIVATE KEY-----`. OpenSSL 3 writes PKCS #8
# (`-----BEGIN PRIVATE KEY-----`) without `-traditional`, and core then
# answers every /service/token request with HTTP 500. The flag is OpenSSL 3
# only: OpenSSL 1.1 and LibreSSL refuse it, and `openssl genrsa 4096` there
# already writes PKCS #1. To convert an existing PKCS #8 key, which keeps
# the same key:
#   openssl rsa -in key.pem -traditional -out key-rsa.pem
#
# The public URL (EXT_ENDPOINT) comes from the route kix.expose renders:
# `ingress.host`, else `<instance>.<cluster.domain>`, with https when the
# Ingress has a clusterIssuer or the Gateway listener terminates TLS. Set
# `externalURL` only when clients reach that host on another port or scheme.
#
# Rollouts: a pod restarts when a Kix-built Secret it reads changes
# (harborSecrets, caBundle, the database credentials, and the valkey
# password), through a `checksum/<name>` pod annotation. A Secret from
# `packages.secret-ref` carries no content hash. With a reloader dependency,
# the package names such Secrets in reloader's annotation on the
# Deployments that read them; without one, a change to them restarts no pod.
#
# Metrics: core, jobservice, and the exporter serve /metrics themselves. The
# registry serves it on its debug listener, which is not meant for other
# pods. That listener therefore answers on loopback only, and an nginx in the
# registry pod (container `metrics`, from `portal.image`) passes on /metrics
# and nothing else. Without a prometheus dependency, or with
# `metrics.enabled = false`, the pod has neither.
#
# Network policy: every component dials the others through
# `self.<service>.out.url`, so policy and deploy order derive from the
# manifests. Through an Ingress, kix.expose opens core and portal to the
# controller; through a Gateway, it opens them to the Gateway's data plane.
#
# Outside the cluster, each part may reach only what it needs, in the
# policy `<name>-<part>-outside`:
# - core: the world on `core.outsidePorts`, TCP 443 by default, for OIDC
#   sign-in and proxy-cache pulls.
# - jobservice: the world on `jobservice.outsidePorts`, TCP 443 by default,
#   for replication and webhooks.
# - registry: the world on TCP 443 only when `registry.settings` sets
#   `notifications` or `proxy`. Otherwise only its bucket, below.
# - portal and exporter: nothing outside the cluster.
# Add ports to these lists for LDAP (389 or 636) or for a replication source
# or webhook on another port. Empty both for a registry that calls nothing
# outside: no single sign-on with a provider outside the cluster, no
# proxy-cache projects, no replication, and no webhooks. The registry opens
# with a platform intent on the cluster, for example:
#
#     networkPolicy.platformIntents.harbor-registry-to-world = {
#       namespace = "harbor";
#       podSelector."app.kubernetes.io/component" = "registry";
#       egress = [ { to = "world"; ports = [ { port = 443; protocol = "TCP"; } ]; } ];
#     };
#
# Webhooks: Harbor sends webhook and Slack notifications to public
# addresses only (HARBOR_WEBHOOK_EGRESS_POLICY = "public_only"). Core
# refuses a webhook to a private, loopback, link-local, or cloud metadata
# address, or a host name that resolves to one, when it is saved, and
# jobservice refuses to send to one. To reach an internal receiver, set
# HARBOR_WEBHOOK_EGRESS_ALLOWLIST to its addresses, host names, or
# `*.domain` suffixes, or set HARBOR_WEBHOOK_EGRESS_POLICY to
# "block_restricted" (private networks allowed; loopback, link-local, and
# cloud metadata still refused) or "allow_all". Set the same value in both
# core.env and jobservice.env. The network policy above still applies.
#
# Exposed to the internet: when Harbor's full address is public, consider
# these settings in core.settings. Any value in core.settings makes every
# Harbor setting read-only in the web page, so set the others there too.
#
#     core.settings = {
#       # Only admins create projects; by default every user can.
#       project_creation_restriction = "adminonly";
#       # Registry tokens last 5 minutes (default 30), web sessions 30
#       # minutes (default 60), and the web page offers new robot accounts
#       # an expiry of 7 days (default 30).
#       token_expiration = 5;
#       session_timeout = 30;
#       robot_token_duration = 7;
#       # Send the audit log to a syslog server over TCP, as well as to
#       # the database.
#       audit_log_forward_endpoint = "logs.example.com:514";
#     };
#
# Core sends the audit log in plain syslog over TCP, without TLS. Core
# checks the endpoint when it starts and exits when it cannot reach it, so
# under enforced egress open core to it with the same change:
#
#     core.outsidePorts = [ 443 514 ];
#
# If the endpoint goes away later, a running core writes the audit log to
# its own output instead. A core that starts while the endpoint is down
# exits, so a rollout or restart waits until the syslog server is back. To
# let only part of Harbor face the internet, see "Pull-only address" below.
#
# Anyone who reaches a public Harbor can pull from every public project
# without signing in, including `library`, which Harbor creates as public,
# and any public proxy-cache project, which then fetches from its upstream
# for them. Make the projects you do not mean to publish private.
#
# Single sign-on: with `oidc` wired (an oidc-client instance, or a
# kix.mkImport), core runs in `oidc_auth` mode against that client's issuer,
# with the client id and secret from its `out.credentials`. Register a
# confidential client with the redirect URI
# `<EXT_ENDPOINT>/c/oidc/callback`. Core applies the auth mode, the issuer,
# `oidc.scopes`, `oidc.groupsClaim`, and `oidc.adminGroup` from
# CONFIG_OVERWRITE_JSON on every start, with the client id and secret
# expanded into it by Kubernetes from the secret, so neither lands in a
# ConfigMap. The secret must hold no `"` or `\`, which would break that JSON;
# a secret Keycloak generates holds neither. Harbor then makes every
# setting read-only in its UI: set the others in `core.settings`. Harbor
# refuses to change the auth mode once users other than admin exist, and
# core exits at start when that change fails, so turn OIDC on before the
# first user signs in.
#
# Core discovers the provider at the issuer URL, the public URL, and
# requires the issuer the provider reports to match it, so it cannot use a
# Keycloak Service address. Derived policy has no edge for that request.
# Core's egress to the world on 443 above admits it when the public URL resolves to a
# load balancer outside the cluster. When it resolves to an address the
# cluster's own data plane answers (a load balancer IP that Cilium or
# kube-proxy serves inside the cluster), the request reaches the ingress
# controller from a pod, which its policy does not admit.
#
# Core and jobservice dial each other, which would be a store-path cycle,
# so the core and jobservice Services use a literal selector rather than
# the Deployment's `out.selector`, and `root.requires` pulls in both
# Deployments.
#
# Object storage: with `s3Bucket`, the registry keeps image layers and
# manifests in the bucket instead of on the storage claim, and several
# registry pods can share it (`registry.replicas`; 2 by default above
# availability `none`). The key reaches the registry and registryctl only as
# environment variables. The build refuses a bucket whose `out` reports an
# expiry (`expireAfterDays`), because the store would delete layers that
# tags still point at, and a key whose `out.permissions` cannot read or
# write. A kix.mkImport that leaves those fields out is accepted, so never
# give Harbor's bucket an expiry rule. A bucket outside the cluster gets
# egress to the world on its URL's port, in each reader's `-outside`
# policy; one inside it, such as a
# garage-bucket, gets the policy Kix derives from its URL. A private CA for
# the store goes in `caBundle`.
#
# The registry always puts the bucket's name in the path
# (`<out.url>/<bucket>`), also when the bucket's `pathStyle` is false or left
# out, because its S3 driver cannot send requests to `<bucket>.<host>`. The
# store must accept path-style requests. Every request goes to the host in
# `out.url`, and so do the signed URLs of redirects (below). In a policy or
# firewall rule that names hosts, allow that host. The package publishes it
# as `out.bucketEndpoint`. With redirects on, core reads each pushed image
# back from that host. When a policy lets core reach only `<bucket>.<host>`,
# a push uploads every layer and then fails on its manifest with HTTP 500.
#
# A bucket outside the cluster, with its key in a Secret made outside Kix,
# in place of the `harbor-registry` claim in the example above:
#
#     harbor-bucket = {
#       package = kix.mkImport {
#         scope = "namespace";
#         out = {
#           url = "https://s3.example.com";
#           bucket = "harbor-images";
#           region = "us-east-1";
#           credentials = ref.harbor.harbor-bucket-key;
#         };
#       };
#       aliases = [ "s3Bucket" ];
#     };
#     harbor-bucket-key = {
#       package = packages.secret-ref;
#       config.keys = [ "accessKeyId" "secretAccessKey" ];
#     };
#
# Moving an existing Harbor from its claim to a bucket is not supported:
# the package does not copy blobs, and the build refuses `storage` and
# `s3Bucket` together. Deploy a second Harbor on the bucket and copy the
# images to it with Harbor's replication. Pointing `s3Bucket` at another
# bucket is not supported either. Harbor's database still lists the layers
# in the old bucket, so those images no longer pull, and a push that
# reuses one of their layers fails with MANIFEST_UNKNOWN (seen on kind).
#
# Redirects are off: every pull goes through Harbor, which reads the layers
# from the bucket. Setting
# `registry.settings.storage.redirect.disable = false` makes the registry
# send each client a signed URL on the bucket's own address, so layers do
# not pass through Harbor. Turn it on only when every client that pulls
# can reach that address, and it is one the clients know: the URL in
# `out.url`, such as a public bucket at a cloud provider. Core and
# jobservice follow the same URLs when they read images, so they get the
# bucket's egress too. The build refuses redirects to a bucket whose URL is
# a host inside the cluster, such as a garage-bucket, because clients
# outside the cluster cannot reach it.
#
# Pull-only address: `pullonly.ingress.host` adds a second host that
# serves image pulls and nothing else, for example to let machines outside
# your network pull. The route accepts only GET and HEAD under /v2/ and GET
# on /service/token, so pushes, deletes, the web page, /api, and metrics
# get 404 there. It needs a Gateway: an Ingress cannot match a method, so
# the build refuses the option when the route would be an Ingress.
#
# Put the pull-only route on its own Gateway with deps.pullonlyGateway, and
# keep the full Harbor (deps.gateway or deps.ingressNginx) on one that is
# not public. Every host on a Gateway answers on all of its addresses, so
# when both routes share one Gateway, whoever reaches that Gateway can also
# reach the full Harbor by its host name. The build warns when they share
# one. While `ingress.primary` gives the full Harbor both an Ingress and an
# HTTPRoute, the pull-only route needs deps.pullonlyGateway, because it cannot
# be an Ingress.
#
#     harbor = {
#       package = packages.harbor;
#       deps.gateway = ref.edge.internal;      # the full Harbor
#       deps.pullonlyGateway = ref.edge.public;
#       config.ingress.host = "harbor.internal.example.com";
#       config.pullonly.ingress.host = "pull.example.com";
#     };
#
# Clients sign in on the pull-only host, and Harbor sends them to its token
# service there. Harbor takes the token address's scheme from the full
# address, so serve both hosts over the same scheme. Give each puller a
# robot account that can only pull.
#
# Anyone who reaches the pull-only host can pull from every public project
# without signing in. Harbor creates its `library` project as public, and a
# public proxy-cache project lets anyone make Harbor fetch from its upstream.
# Make `library`, every proxy-cache project, and any other project you do
# not mean to publish private before you turn the address on.
#
# A pull-only address on the internet must also refuse request bodies at
# the gateway: a pull never sends one, and refusing them keeps the one
# public address to the smallest set of requests. Gateway API cannot say
# this. With Envoy Gateway, turn on its Lua extension on the controller
# (`settings.extensionApis.enableLua = true` on envoy-gateway-controller).
# Once it is on, whoever may create EnvoyExtensionPolicy objects can run
# code in the gateway, so that right belongs to administrators only. Then
# add this policy in Harbor's namespace, for example in a small package of
# your own that takes the pull-only host's envoy-gateway instance as
# `gateway` and the Harbor instance as `harbor`:
#
#     policy = scope.mkCR gateway.out.crds.EnvoyExtensionPolicy {
#       name = "harbor-pullonly-no-bodies";
#       spec = {
#         targetRefs = [ {
#           group = "gateway.networking.k8s.io";
#           kind = "HTTPRoute";
#           name = harbor.out.pullonlyRoute;
#         } ];
#         lua = [ {
#           type = "Inline";
#           inline = ''
#             function envoy_on_request(request)
#               local headers = request:headers()
#               local length = headers:get("content-length")
#               if (length ~= nil and length ~= "0") or headers:get("transfer-encoding") ~= nil then
#                 request:respond({ [":status"] = "413" }, "")
#                 return
#               end
#               local body = request:body()
#               if body ~= nil and body:length() > 0 then
#                 request:respond({ [":status"] = "413" }, "")
#               end
#             end
#           '';
#         } ];
#       };
#     };
#
# If Lua is off on the controller, or the script fails Envoy Gateway's
# check, Envoy Gateway answers 500 to every request on the pull-only host.
# A script error that only some requests reach lets those requests through
# unchecked. After every gateway upgrade and every change to the policy,
# check that a GET with a body is refused with 413:
#
#     curl -X GET --data-binary x -o /dev/null -w '%{http_code}\n' https://<pull host>/v2/
#
# `out.pullonlyRoute` is the route's name, or null without a pull-only
# host. clusters/test-harbor-public.nix
# in the Kix repository has a complete example. Allow-lists of sign-in
# names and rate limits are also worth adding on a public address, and are
# up to the gateway: Gateway API cannot express either.
#
# Not supported: the Trivy scanner and internal TLS.
#
# Cleaning up: Harbor frees no image data until garbage collection runs, and
# nothing schedules it at first. Until then, the layers of deleted images
# and of replaced tags stay on the storage claim or in the bucket. Harbor
# keeps the schedule in its database, so the package has no option for it.
# Set it after the first deploy, in the web page under Administration,
# Clean Up, or over the API as a system administrator:
#
#     curl -u admin https://<host>/api/v2.0/system/gc/schedule \
#       -H 'Content-Type: application/json' \
#       -d '{"schedule": {"type": "Custom", "cron": "0 0 3 * * *"},
#            "parameters": {"delete_untagged": false}}'
#
# The cron expression starts with a field for seconds, which must be 0, and
# is in UTC. With `delete_untagged` set to true, a run also deletes every
# artifact without a tag, whatever its age. An image that a cluster pulls by
# digest has no tag once its tag moves to another image, so it then stops
# pulling. Turn this on only when nothing pulls by digest. A run keeps layers
# younger than two hours, which GC_TIME_WINDOW_HOURS in `core.env` changes.
#
# Garbage collection keeps everything an artifact still uses. To delete old
# artifacts too, give each project tag retention rules, which have their own
# schedule (the project's Policy tab). The audit log in the database also
# grows until a purge is scheduled (Clean Up, Log Rotation).
#
# When the storage claim fills up, pushes fail. The alert
# KubePersistentVolumeFillingUp in `prometheus-default-rules` warns before
# that. No alert warns about a bucket that grows: the exporter's
# `harbor_statistics_total_storage_consumption` gives the size of all image
# data in bytes, and falls after a garbage collection.
#
# Upgrades: core migrates the database when it starts, so a new version
# reads the data an older one wrote. From 2.15.5, 2.16.0 applies schema 190,
# which adds the columns for custom project roles and widens the robot
# account ids to bigint. The registry's blobs on the storage claim need no
# migration. An older core does not start on a migrated database: it exits
# with "no migration found for version 190". Upstream supports no
# downgrade, so `kix deploy` and `kix rollback` stop with [K3398] before
# they run an older core. The way back is a restore of the database to a
# time before the upgrade. With a cnpg-cluster database that has `backup`
# set:
#
#   1. kubectl -n <ns> scale deploy <instance>-core <instance>-jobservice
#      --replicas=0, and <instance>-exporter when it runs.
#   2. On the primary, archive the last WAL:
#      psql -c 'select pg_walfile_name(pg_switch_wal())', then wait until
#      pg_stat_archiver's last_archived_wal is that file. A restore to a
#      time needs WAL from after that time.
#   3. kubectl -n <ns> delete cluster <database cluster>
#   4. Set the cnpg-cluster's restore.serverName to its old
#      backup.serverName, restore.targetTime to a time before the upgrade,
#      and backup.serverName to a new folder. Set core.image back to the
#      older release, with each component's digest.
#   5. kix deploy --accept-migrations, which lets the older core through.
#
# This ran on kind from 2.15.5 to 2.16.0 and back
# (clusters/test-harbor-upgrade.nix): an image pushed before the upgrade
# pulled on both versions, and one pushed after it was gone.
#
# Escape hatches: core.env, jobservice.env, and exporter.env over the
# tunable environment; registry.settings and jobservice.settings over the
# two config.yml files; the instance's partsOverlays and each resource's
# `extra` for the rest.
#
# root = the route when exposed, otherwise the core Service.
#
# `out`:
#   out.version         The Harbor version `core.image.tag` names.
#   out.bucketEndpoint  With `s3Bucket`, `{ host; port; }`: where the registry
#                       and, with redirects on, core, jobservice, and every
#                       client that pulls send their requests for image
#                       layers. Null without a bucket.
#   out.pullonlyRoute   The name of the pull-only route, or null without a
#                       pull-only host.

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
    tag
    svc
    alerts
    ;

  harborImage =
    component: digest:
    kix.options.image {
      repository = "docker.io/goharbor/${component}";
      inherit tag digest;
      tagText = "config.core.image.tag";
      description = "Image of ${component}. Its tag follows core.image.tag.";
    };

  replicasOption =
    component: reason:
    lib.mkOption {
      type = lib.types.ints.positive;
      default = kix.availability.pick availability {
        none = 1;
        pod = 2;
        node = 2;
        zone = 2;
      };
      defaultText = lib.literalMD "1 at availability `none`, otherwise 2";
      description = "Number of ${component} pods. ${reason}";
    };

  outsidePortsOption =
    component: uses:
    lib.mkOption {
      type = lib.types.listOf lib.types.port;
      default = [ 443 ];
      example = [ ];
      description = ''
        TCP ports ${component} may reach outside the cluster when the cluster
        enforces egress. It needs them for ${uses}. An empty list closes them
        all. The port of an outside object store is separate, and Kix adds it.
      '';
    };

  envOption =
    component: owned:
    kix.options.env
    // {
      description = ''
        Extra environment variables for ${component}, over the package's
        tunables (${owned}). A value is a string, a `fieldRef` source, or a
        `secretKeyRef` source naming a Secret managed outside Kix with
        `kix.untrackedRef`; null removes a tunable. Addresses and
        credentials the package derives from its dependencies cannot be
        set here.
      '';
    };
in
{
  meta = {
    name = "harbor";
    version = release;
    description = "Harbor: OCI container registry";
    owner = "platform";
    # Upstream's Helm chart README states Kubernetes 1.20 or later and
    # names no newest version. Its compatibility matrix lists only the
    # versions upstream tests, so it sets no upper bound.
    k8s = {
      minVersion = "1.20";
      reason = "[K5312] Harbor ${release} supports Kubernetes 1.20 or later";
    };
    warnings.pullonlySharesGateway.description = "The pull-only route and the full Harbor are on the same Gateway";
  };

  warnings =
    { config, deps, ... }:
    let
      refOf = dep: dep.out.gatewayRef or null;
      shared =
        deps ? gateway && (!(deps ? pullonlyGateway) || refOf deps.pullonlyGateway == refOf deps.gateway);
    in
    lib.optional (config.pullonly.ingress.host != null && shared) {
      rule = "pullonlySharesGateway";
      option = "pullonly.ingress.host";
      dependency = "pullonlyGateway";
      message = "The pull-only host and the full Harbor are on the same Gateway. Whoever can reach that Gateway can also reach the full Harbor, with its web page and /api, by its host name.";
      fix = "Wire deps.pullonlyGateway to a different Gateway for the pull-only host, and keep the full Harbor's Gateway (deps.gateway) off the internet.";
    };

  deps.database.assertions = kix.contracts.postgresDatabase.assertions;
  deps.redis.assertions = kix.contracts.redis.assertions;
  deps.s3Bucket.assertions =
    dep:
    kix.contracts.s3Bucket.assertions dep
    ++ lib.optional ((dep.out.expireAfterDays or null) != null) {
      assertion = false;
      message = "The bucket in deps.s3Bucket deletes every object ${toString dep.out.expireAfterDays} days after it was written. The registry keeps each image layer and manifest in the bucket until Harbor's garbage collection deletes it, and new images reuse old layers, so images would stop pulling.";
      fix = "Turn off expiry on that bucket (on garage-bucket, remove lifecycle.expireAfterDays). To remove old images, use Harbor's tag retention rules and garbage collection.";
    }
    ++
      map
        (missing: {
          assertion = false;
          message = "The key in deps.s3Bucket cannot ${missing} its bucket. The registry writes image layers there, reads them back for each pull, and deletes them in garbage collection.";
          fix = "Give the key read and write permission on the bucket (on garage-bucket, permissions.read = true and permissions.write = true).";
        })
        (
          lib.optional ((dep.out.permissions or { }).read or true == false) "read from"
          ++ lib.optional ((dep.out.permissions or { }).write or true == false) "write to"
        );

  assertions =
    { config, ... }:
    [
      {
        assertion = config.oidc.adminGroup == null || config.oidc.groupsClaim != null;
        message = "oidc.adminGroup is ${builtins.toJSON config.oidc.adminGroup}, but oidc.groupsClaim is null, so Harbor reads no groups to match it against. Set oidc.groupsClaim to the claim that lists the user's groups, such as \"groups\".";
      }
    ];

  options = {
    oidc =
      kix.contracts.oidc.options {
        scopes = [
          "openid"
          "profile"
          "email"
          "offline_access"
        ];
      }
      // {
        groupsClaim = lib.mkOption {
          type = lib.types.nullOr lib.types.nonEmptyStr;
          default = null;
          example = "groups";
          description = "The ID token claim that lists the user's groups (`oidc_groups_claim`). Harbor creates a group for each and maps project membership to it. Keycloak adds such a claim through a \"Group Membership\" mapper on the client.";
        };
        adminGroup = lib.mkOption {
          type = lib.types.nullOr lib.types.nonEmptyStr;
          default = null;
          example = "harbor-admins";
          description = "Members of this group, read from `groupsClaim`, are Harbor system administrators (`oidc_admin_group`). Requires `groupsClaim`.";
        };
      };

    externalURL = lib.mkOption {
      type = lib.types.nullOr (lib.types.strMatching "https?://[^/]+");
      default = null;
      example = "https://harbor.example.com:8443";
      description = ''
        URL clients use to reach Harbor (EXT_ENDPOINT), when it differs from
        the route Kix renders. The host must be one that route serves
        (`ingress.host`, else `<instance>.<cluster.domain>`): registry
        clients follow the token realm to this URL, so a host the route does
        not serve breaks `docker login`. Set it only to add a port (a
        port-forward) or a scheme that an external load balancer
        terminates. No path: Harbor does not serve under a sub-path. Null
        derives it from the route.
      '';
    };

    ingress = kix.options.ingress;

    # A second host that serves image pulls only; see "Pull-only address".
    pullonly.ingress = kix.options.ingress;

    metrics = kix.options.monitor;

    database.sslmode = lib.mkOption {
      type = lib.types.nullOr (
        lib.types.enum [
          "disable"
          "allow"
          "prefer"
          "require"
          "verify-ca"
          "verify-full"
        ]
      );
      default = null;
      description = ''
        libpq sslmode for core, jobservice, and the exporter. Null derives
        it from the database dependency's `out.tls`: "require" when the
        server speaks TLS, "disable" when it does not.
      '';
    };

    core = {
      image = kix.options.image {
        repository = "docker.io/goharbor/harbor-core";
        inherit tag;
        digest = "sha256:0cf4b2269955cb88b0617518573426383705cc9ed54af2801a0a26afc95a3a71";
        description = "Image of Harbor core. The other Harbor images follow its tag.";
      };
      replicas = replicasOption "core" "Core is a stateless API; its state lives in the database and valkey.";
      resources = kix.options.resources {
        requests = {
          cpu = "20m";
          memory = "128Mi";
        };
        limits = {
          cpu = "1";
          memory = "256Mi";
        };
      };
      env = envOption "core" "LOG_LEVEL, PERMITTED_REGISTRY_TYPES_FOR_PROXY_CACHE, REPLICATION_ADAPTER_WHITELIST, POSTGRESQL_MAX_IDLE_CONNS, POSTGRESQL_MAX_OPEN_CONNS, and HARBOR_WEBHOOK_EGRESS_POLICY";
      settings = lib.mkOption {
        type = lib.types.attrsOf (
          lib.types.oneOf [
            lib.types.bool
            lib.types.int
            lib.types.str
          ]
        );
        default = { };
        example = {
          oidc_auto_onboard = true;
          oidc_user_claim = "preferred_username";
          project_creation_restriction = "adminonly";
        };
        description = ''
          Harbor configuration items (the keys of `GET /api/v2.0/configurations`),
          which core applies from CONFIG_OVERWRITE_JSON on every start. A
          non-empty value, or an `oidc` dependency, makes every setting
          read-only in Harbor's UI. With `oidc` wired the package sets `auth_mode`,
          `oidc_endpoint`, `oidc_client_id`, `oidc_client_secret`,
          `oidc_scope`, `oidc_groups_claim`, and `oidc_admin_group`, and
          refuses them here; it defaults `oidc_name` to "OpenID Connect".
          `oidc_client_secret` and `ldap_search_password` are always
          refused, because the value would land in the pod spec. Values
          reach Harbor as written: the package escapes `$` against
          Kubernetes' `$(VAR)` expansion.
        '';
      };
      outsidePorts = outsidePortsOption "core" "single sign-on, proxy-cache projects, LDAP, and a syslog server for the audit log";
    };

    portal = {
      image = harborImage "harbor-portal" "sha256:58f6b3f0e2a1ba17c1305e76a817421647fba10671030b8b5aa1cf7819d5eecd";
      replicas = replicasOption "portal" "The portal serves a static web UI.";
      resources = kix.options.resources {
        requests = {
          cpu = "10m";
          memory = "32Mi";
        };
        limits = {
          cpu = "500m";
          memory = "128Mi";
        };
      };
    };

    registry = {
      image = harborImage "registry-photon" "sha256:e345b0283d520a567c2fdaf91497d8928e0453f2880c14541e13330e6ba16c9a";
      resources = kix.options.resources {
        requests = {
          cpu = "20m";
          memory = "64Mi";
        };
        limits = {
          cpu = "1";
          memory = "512Mi";
        };
      };
      replicas = lib.mkOption {
        type = lib.types.nullOr lib.types.ints.positive;
        default = null;
        description = ''
          Number of registry pods. Null runs one pod on the storage claim,
          and with `s3Bucket` one at availability `none`, otherwise 2. More
          than one needs `s3Bucket`, because only one pod can use the claim.
        '';
      };
      settings = lib.mkOption {
        type = lib.types.attrsOf lib.types.anything;
        default = { };
        example = {
          storage.maintenance.uploadpurging.age = "72h";
          log.level = "debug";
        };
        description = ''
          Distribution `config.yml` keys, merged over the package's own. A
          null removes a key the package sets. `storage` accepts only
          `cache`, `maintenance`, `delete`, `redirect`, and the
          driver's own key: `filesystem` on the storage claim, or `s3` with
          `s3Bucket`. The package locks `storage.filesystem`; with
          `s3Bucket`, `storage.s3.accesskey`, `secretkey`, `bucket`,
          `region`, `regionendpoint`, and `secure`; and `redis.addr`,
          `redis.db`, `redis.sentinelMasterSet`, `redis.password`,
          `http.addr`, `http.debug`, and `auth`. Setting one fails
          evaluation. With `s3Bucket`, `storage.redirect.disable = false`
          turns redirects on (see the package header).
        '';
      };
    };

    registryctl = {
      image = harborImage "harbor-registryctl" "sha256:6763c946ced0434b3c98f051003a25ed38724c8187a46a3917e1ded6826d3c12";
      resources = kix.options.resources {
        requests = {
          cpu = "10m";
          memory = "32Mi";
        };
        limits = {
          cpu = "500m";
          memory = "128Mi";
        };
      };
    };

    registryMetrics.resources = kix.options.resources {
      requests = {
        cpu = "10m";
        memory = "16Mi";
      };
      limits = {
        cpu = "100m";
        memory = "64Mi";
      };
      description = ''
        Resource requests and limits for the registry pod's `metrics`
        container, an nginx from `portal.image` that serves the registry's
        `/metrics`. Each field keeps its default until set, and null removes
        a default.
      '';
    };

    jobservice = {
      image = harborImage "harbor-jobservice" "sha256:72f2ea2daf9f4279be54775090d2dcb6834e111ac635df8f6a88d13536785f60";
      replicas = replicasOption "jobservice" "Job logs live in the database, so any pod can serve any job's log.";
      resources = kix.options.resources {
        requests = {
          cpu = "20m";
          memory = "128Mi";
        };
        limits = {
          cpu = "2";
          memory = "1Gi";
        };
      };
      env = envOption "jobservice" "LOG_LEVEL, REGISTRY_HTTP_CLIENT_TIMEOUT in minutes, JOBSERVICE_WEBHOOK_JOB_MAX_RETRY, JOBSERVICE_WEBHOOK_JOB_HTTP_CLIENT_TIMEOUT in seconds, and HARBOR_WEBHOOK_EGRESS_POLICY";
      settings = lib.mkOption {
        type = lib.types.attrsOf lib.types.anything;
        default = { };
        example = {
          worker_pool.workers = 20;
          reaper.max_update_hours = 48;
        };
        description = ''
          Jobservice `config.yml` keys, merged over the package's own, such
          as `worker_pool.workers` (10), `reaper`, and `loggers`. A null
          removes a key the package sets. The package locks `protocol`,
          `port`, `worker_pool.backend`, `worker_pool.redis_pool.namespace`,
          `worker_pool.redis_pool.redis_url`, `job_loggers`, and `metric`;
          setting one fails evaluation.
        '';
      };
      outsidePorts = outsidePortsOption "jobservice" "replication and webhooks";
    };

    exporter = {
      image = harborImage "harbor-exporter" "sha256:e3445a81c0a13a18f8b9a73ff11f0e83ab7e08474f7cac80b419abef4e782f4d";
      resources = kix.options.resources {
        requests = {
          cpu = "10m";
          memory = "32Mi";
        };
        limits = {
          cpu = "500m";
          memory = "128Mi";
        };
      };
      env = envOption "the exporter" "LOG_LEVEL, HARBOR_DATABASE_MAX_IDLE_CONNS, HARBOR_DATABASE_MAX_OPEN_CONNS, HARBOR_EXPORTER_CACHE_TIME, and HARBOR_EXPORTER_CACHE_CLEAN_INTERVAL";
    };

    htpasswd.image = kix.options.image {
      repository = "docker.io/library/httpd";
      tag = "2.4.68-alpine";
      digest = "sha256:4e585da9d0125dec36d4500a9f5c5df7b2c0a01f67cb47865a91a4b05bdbec1b";
      description = "Image of the registry's init container, which writes the htpasswd line for registryPassword with the image's `htpasswd`.";
    };
  };

  config =
    { config, ... }:
    {
      portal.image.tag = lib.mkDefault config.core.image.tag;
      registry.image.tag = lib.mkDefault config.core.image.tag;
      registryctl.image.tag = lib.mkDefault config.core.image.tag;
      jobservice.image.tag = lib.mkDefault config.core.image.tag;
      exporter.image.tag = lib.mkDefault config.core.image.tag;
    };

  build = [
    ./core.nix
    (import ./registry.nix { inherit availability; })
    ./jobservice.nix

    (
      {
        self,
        config,
        s3Bucket ? null,
        ...
      }:
      {
        # Reachable through the route: the core and portal Services.
        # Neither the core nor the jobservice Service carries a workload
        # edge (see core.nix and jobservice.nix), so both Deployments are
        # listed here; core's ConfigMap reaches every other component. No
        # other part refers to the exporter Service, so it is listed too.
        root = {
          resource = if self.route != null then self.route else self.coreService;
          requires = builtins.filter (r: r != null) [
            self.coreDeployment
            self.jobserviceDeployment
            self.exporterService
          ];
          out.version = kix.image.version config.core.image;
          # For a policy that names hosts. The registry ignores the bucket's
          # `pathStyle` (see "Object storage"), so the host is the URL's own.
          out.bucketEndpoint =
            if s3Bucket == null then
              null
            else
              let
                inherit (s3Bucket.out) url;
                endpoint = kix.endpoints.parseUrl url;
              in
              {
                # parseUrl drops the string context, which carries the
                # dependency on a bucket inside the cluster.
                host = lib.addContextFrom url endpoint.host;
                inherit (endpoint) port;
              };
          # For a policy that targets the pull-only route, such as the one
          # that refuses request bodies (see "Pull-only address").
          out.pullonlyRoute =
            if self.pullonlyRoute or null != null then self.pullonlyRoute.out.name else null;
        };
      }
    )

    # API paths route to core, everything else to the portal. A layer
    # upload can outlast Envoy Gateway's 15s default route timeout, and
    # Gateway API reads "0s" as no timeout.
    (kix.expose {
      paths = [
        {
          path = "/api/";
          service = "coreService";
        }
        {
          path = "/service/";
          service = "coreService";
        }
        {
          path = "/v2/";
          service = "coreService";
        }
        {
          path = "/c/";
          service = "coreService";
        }
        {
          path = "/";
          service = "portalService";
        }
      ];
      timeouts.request = "0s";
      defaultAnnotations."nginx.ingress.kubernetes.io/proxy-body-size" = "0";
    })

    # The pull-only address: reads of the registry API and the token
    # service, and nothing else. A Gateway refuses every other method and
    # path on this host; an Ingress cannot match a method. The route goes on
    # deps.pullonlyGateway when it is wired, so that only the pull-only host
    # answers on that Gateway's address.
    (
      {
        self,
        config,
        clusterConfig,
        scope,
        lib,
        gateway ? null,
        pullonlyGateway ? null,
        ingressNginx ? null,
        clusterIssuer ? null,
      }@args:
      kix.expose
        {
          route = "pullonly";
          deriveHost = false;
          paths = [
            {
              path = "/v2/";
              service = "coreService";
              methods = [
                "GET"
                "HEAD"
              ];
            }
            {
              path = "/service/token";
              pathType = "Exact";
              service = "coreService";
              methods = [ "GET" ];
            }
          ];
          timeouts.request = "0s";
        }
        (
          args
          // lib.optionalAttrs (pullonlyGateway != null) {
            gateway = pullonlyGateway;
            ingressNginx = null;
          }
        )
    )

    # One ServiceMonitor per metrics Service. The core entry also carries
    # the alert rules for every component.
    (kix.monitor {
      service = "coreService";
      port = "http-metrics";
      name = svc.core;
      monitorPart = "coreMonitor";
      rulesPart = "coreAlerts";
      inherit alerts;
    })
    (kix.monitor {
      service = "registryService";
      port = "http-metrics";
      name = svc.registry;
      monitorPart = "registryMonitor";
      rulesPart = "registryAlerts";
    })
    (kix.monitor {
      service = "jobserviceService";
      port = "http-metrics";
      name = svc.jobservice;
      monitorPart = "jobserviceMonitor";
      rulesPart = "jobserviceAlerts";
    })
    (kix.monitor {
      service = "exporterService";
      port = "http-metrics";
      name = svc.exporter;
      monitorPart = "exporterMonitor";
      rulesPart = "exporterAlerts";
    })
  ];
}
