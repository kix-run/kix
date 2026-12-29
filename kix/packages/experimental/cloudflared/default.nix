# cloudflared: the Cloudflare Tunnel connector for a remotely managed
# tunnel.
#
# Installs a Deployment that dials out to Cloudflare and forwards traffic to
# in-cluster Services, so the cluster needs no LoadBalancer, public node
# port, or Ingress for the hostnames the tunnel serves, and a Secret holding
# the tunnel token. Public hostnames and their target Services are set in
# the Cloudflare dashboard or API, not here.
#
# Dependencies:
#   tunnelToken (required)  a secret with the key `token`, the tunnel token
#                           from the Cloudflare dashboard. A `packages.secret`
#                           instance (a SOPS `source`, or `stringData` for a
#                           test cluster) or a `packages.secret-ref` instance
#                           for a Secret a secrets operator writes.
#   reloader (optional)     restarts the connector when a `secret-ref` token
#                           changes. A Kix-built token rolls the pods through
#                           a checksum annotation without it.
#
# Minimal instance:
#
#   instances.edge = {
#     tunnel.package = packages.experimental.cloudflared;
#     tunnel-token = {
#       package = packages.secret;
#       aliases = [ "tunnelToken" ];
#       config.keys = [ "token" ];
#       config.source = ./secrets/tunnel-token.sops.yaml;
#     };
#   };
#
# `out`: the Deployment's `name`, and `version`, the cloudflared version
# `image.tag` names. The default alias `tunnel` lets other packages depend on
# it.
#
# Escape hatches: the instance's `partsOverlays`.
#
# Limits: the hostnames and target Services live in Cloudflare, so Kix
# derives no dependency or network policy from them. Under a default-deny
# policy the connector may reach any address on port 7844 (TCP and UDP),
# where Cloudflare's network listens, and on TCP port 443. The connector
# calls api.cftunnel.com (api.fed.cftunnel.com for FedRAMP) on port 443
# before its first connection, when Cloudflare has enrolled the tunnel's
# account in tunnel bootstrap, and again after a region change. An egress
# rule cannot name a host, so port 443 is open to any address. The metrics
# port (2000) serves the probes; the package renders no ServiceMonitor.
#
# Upgrades: cloudflared keeps no state, so a pod on 2026.12.2 starts from
# nothing that 2026.12.1 left, and each pod is replaced once. Both take the
# same flags and the same token. From 2026.12.0, a connection the edge
# rejects at the tunnel's connection limit stops instead of retrying, and a
# connector whose connections have all stopped exits. From 2026.12.1, a
# named tunnel whose account Cloudflare has enrolled in tunnel bootstrap
# fetches its edge settings from api.cftunnel.com on TCP 443 (or
# api.fed.cftunnel.com for FedRAMP) before it connects, and retries while
# that request fails. From 2026.12.2, `--post-quantum`, which the
# package does not pass, turns tunnel bootstrap on for any account, and
# connections to the edge require TLS 1.3. Cloudflare publishes no rule on
# which versions can upgrade to which. To go back, set `image.tag` and
# `image.digest` to the older image, or deploy the previous version of this
# package. Upstream publishes no range of supported Kubernetes versions, and
# cloudflared does not call the Kubernetes API, so the package sets no
# `meta.k8s`.

{
  scope,
  lib,
  kix,
  availability,
}:

let
  release = "2026.12.2";
  name = scope.instanceName;
in
{
  meta = {
    version = release;
    description = "Cloudflare Tunnel connector (cloudflared)";
    owner = "platform";
    defaultAliases = [ "tunnel" ];
    # cloudflared reaches Cloudflare's network on port 7844, over UDP for
    # QUIC and TCP for HTTP/2 (Cloudflare's "Tunnel with firewall" page).
    # Port 443 reaches api.cftunnel.com for tunnel bootstrap and region
    # changes.
    network.intents.cloudflare.egress = [
      {
        to = "world";
        ports = [
          {
            port = 7844;
            protocol = "TCP";
          }
          {
            port = 7844;
            protocol = "UDP";
          }
          {
            port = 443;
            protocol = "TCP";
          }
        ];
      }
    ];
  };

  options = {
    image = kix.options.image {
      repository = "docker.io/cloudflare/cloudflared";
      tag = release;
      digest = "sha256:1984c699f48667554b8249e4f4953bf3d217ec20a9f6974a3770fb79712087e4";
    };
    replicas = lib.mkOption {
      type = lib.types.int;
      # Stateless outbound connectors: a second one holds the tunnel open
      # across a pod restart, and a third buys nothing.
      default = kix.availability.pick availability {
        none = 1;
        pod = 2;
        node = 2;
        zone = 2;
      };
      description = ''
        Number of connector pods (at least `1`). Use `2` or more to keep the
        tunnel connected during pod restarts. Defaults to `1` when the
        `availability` level is `"none"`, and `2` at `"pod"`, `"node"`, or
        `"zone"`.
      '';
    };
    resources = kix.options.resources {
      requests = {
        cpu = "10m";
        memory = "32Mi";
      };
      limits = {
        cpu = "200m";
        memory = "128Mi";
      };
    };
  };

  build =
    {
      self,
      config,
      scope,
      kix,
      tunnelToken,
      reloader ? null,
      ...
    }:
    let
      token = kix.contracts.secret.helpers.use {
        inherit scope;
        arg = "tunnelToken";
        dep = tunnelToken;
        keys = [ "token" ];
      };

      # The container reads the token into its environment once, so a
      # changed token must roll the pods. A Kix-built Secret has a content
      # hash to put on the pod template; a `secret-ref` Secret has none, and
      # the reloader restarts the pods instead.
      kixBuilt = token.out ? contentHash;
      withReload =
        args: if kixBuilt || reloader == null then args else reloader.out.withReloadOn [ token ] args;
    in
    {
      deployment =
        {
          inherit name;
          spec = {
            replicas =
              if config.replicas >= 1 then
                config.replicas
              else
                scope.fail {
                  id = "K1277";
                  option = "replicas";
                  message = "replicas is ${toString config.replicas}. The connector Deployment needs at least 1 pod to open the tunnel.";
                  fix = "Set replicas to 1 or higher, omit replicas to use the default, or remove this instance to stop the tunnel.";
                };
            selector.matchLabels = scope.selectorLabels;
            template.metadata.annotations = lib.optionalAttrs kixBuilt {
              "checksum/tunnel-token" = token.out.contentHash;
            };
            template.spec = {
              automountServiceAccountToken = false;
              # Matches cloudflared's `--grace-period` default of 30s, the
              # time it waits for in-flight requests after SIGTERM.
              terminationGracePeriodSeconds = 30;
              securityContext = {
                runAsNonRoot = true;
                runAsUser = 65532;
                runAsGroup = 65532;
              };
              containers = [
                {
                  inherit name;
                  image = kix.image.ref config.image;
                  imagePullPolicy = config.image.pullPolicy;
                  args = [
                    "tunnel"
                    "--no-autoupdate"
                    "--metrics"
                    "0.0.0.0:2000"
                    "run"
                  ];
                  ports = [ (kix.port "metrics" 2000) ];
                  env = token.out.mkEnv { TUNNEL_TOKEN = "token"; };
                  resources = config.resources;
                  securityContext = {
                    allowPrivilegeEscalation = false;
                    readOnlyRootFilesystem = true;
                    capabilities.drop = [ "ALL" ];
                  };
                  livenessProbe = {
                    httpGet = {
                      path = "/ready";
                      port = "metrics";
                    };
                    initialDelaySeconds = 10;
                    periodSeconds = 10;
                    failureThreshold = 3;
                  };
                  readinessProbe = {
                    httpGet = {
                      path = "/ready";
                      port = "metrics";
                    };
                    initialDelaySeconds = 5;
                    periodSeconds = 10;
                  };
                }
              ];
            };
          };
        }
        |> withReload
        |> scope.mkDeployment;

      root = {
        resource = self.deployment;
        out.version = kix.image.version config.image;
      };
    };
}
