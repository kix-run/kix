# clusters/test-oauth2-proxy.nix: oauth2-proxy in front of an application that
# has no sign-in, under default deny with Cilium.
#
# Dex is the provider, with two users in its configuration, both with the
# password `password`: admin@example.com, who may sign in, and
# guest@example.org, whose email domain the proxy refuses. whoami is the application: it
# answers with the headers it received. Traefik holds the route
# sign-in.app.test over plain HTTP, which the proxy's cookies then follow.
# A request without a cookie is sent to Dex, and after the sign-in whoami's
# answer names the user.
#
# The provider is inside the cluster here, so platform intents open the way
# from the proxy to it.
#
# Kind:     scripts/kind-for-test.sh oauth2-proxy

{ kix, packages }:

let
  approvals = import ./approvals.nix;

  # The address the browser and the proxy both use for Dex.
  dexHost = "dex.auth.svc.cluster.local";
  issuer = "http://${dexHost}:5556/dex";

  hardened = {
    allowPrivilegeEscalation = false;
    readOnlyRootFilesystem = true;
    capabilities.drop = [ "ALL" ];
  };
  small = {
    requests = {
      cpu = "10m";
      memory = "32Mi";
    };
    limits.memory = "128Mi";
  };

  # Return a package with one Deployment and its Service.
  mkApp =
    {
      image,
      port,
      command ? null,
      config ? null,
    }:
    {
      meta.version = "test";
      build =
        {
          self,
          scope,
          lib,
          kix,
          ...
        }:
        let
          name = scope.instanceName;
        in
        {
          configMap =
            if config == null then
              null
            else
              scope.mkResource {
                apiVersion = "v1";
                kind = "ConfigMap";
                inherit name;
                data."config.yaml" = builtins.toJSON config;
              };
          deployment =
            {
              inherit name;
              spec = {
                replicas = 1;
                selector.matchLabels = scope.selectorLabels;
                template.spec = {
                  automountServiceAccountToken = false;
                  terminationGracePeriodSeconds = 30;
                  securityContext = {
                    runAsNonRoot = true;
                    runAsUser = 1001;
                    seccompProfile.type = "RuntimeDefault";
                  };
                  containers = [
                    (
                      {
                        inherit name image;
                        ports = [ (kix.port "http" port) ];
                        resources = small;
                        securityContext = hardened;
                        readinessProbe.tcpSocket.port = "http";
                      }
                      // lib.optionalAttrs (command != null) { inherit command; }
                    )
                  ];
                };
              };
            }
            |> kix.withMounts [
              (kix.mount.configMap self.configMap {
                name = "config";
                mountPath = "/etc/app";
              })
            ]
            |> scope.mkDeployment;
          service =
            self.deployment
            |> kix.service.fromWorkload {
              inherit name;
              ports = [
                {
                  name = "http";
                  inherit port;
                  targetPort = "http";
                }
              ];
            }
            |> scope.mkResource;
          root = {
            resource = self.service;
            requires = [ self.deployment ];
          };
        };
    };
in
kix.buildCluster {
  name = "test-oauth2-proxy";
  modules = [
    (approvals.cilium { })
    kix.flavors.kind
    (
      { ref, ... }:
      {
        # kind runs with the default CNI disabled, so the managed cilium
        # instance fills the cni role.
        cluster.roles.cni = {
          binding = "absent";
          provider = null;
        };
        instances.kube-system.cilium.package = packages.experimental.cilium;

        networkPolicy = {
          enable = true;
          platformIntents = {
            proxy-to-dex = {
              namespace = "app";
              podSelector."app.kubernetes.io/instance" = "sign-in";
              egress = [
                {
                  to = "pods";
                  ports = [
                    {
                      port = 5556;
                      protocol = "TCP";
                    }
                  ];
                }
              ];
            };
            dex-clients = {
              namespace = "auth";
              podSelector."app.kubernetes.io/instance" = "dex";
              ingress = [ { from = "all-pods"; } ];
            };
          };
        };

        instances.gateway-system = {
          gateway-api.package = packages.experimental.gateway-api;
          traefik.package = packages.experimental.traefik;
        };

        instances.monitoring.prometheus-operator.package = packages.experimental.prometheus-operator;

        instances.auth.dex.package = mkApp {
          image = "ghcr.io/dexidp/dex:v2.46.1@sha256:65b72ca0f4b0bf6d4ada84ec21da8851782563404ac7b8f926923d27ceced9ab";
          port = 5556;
          command = [
            "/usr/local/bin/dex"
            "serve"
            "/etc/app/config.yaml"
          ];
          # Test values only.
          config = {
            inherit issuer;
            storage.type = "memory";
            web.http = "0.0.0.0:5556";
            oauth2.skipApprovalScreen = true;
            enablePasswordDB = true;
            staticPasswords = [
              {
                email = "admin@example.com";
                username = "admin";
                userID = "08a8684b-db88-4b73-90a9-3cd1661f5466";
                hash = "$2a$10$2b2cU8CPhOTaGrs1HRQuAueS7JTT5ZHsHSzYiFPm1leZck7Mc8T4W";
              }
              {
                email = "guest@example.org";
                username = "guest";
                userID = "41331323-6f44-45e6-b3b9-2c4b60c02be5";
                hash = "$2a$10$2b2cU8CPhOTaGrs1HRQuAueS7JTT5ZHsHSzYiFPm1leZck7Mc8T4W";
              }
            ];
            staticClients = [
              {
                id = "sign-in";
                name = "sign-in";
                secret = "dev-client-secret";
                redirectURIs = [ "http://sign-in.app.test/oauth2/callback" ];
              }
            ];
          };
        };

        instances.app = {
          whoami.package = mkApp {
            image = "docker.io/traefik/whoami:v1.12.0@sha256:c4717a8d1f0134a7444e24f881160e033991f23027c6c5a9a3f8fd22e70d1d44";
            port = 8080;
            command = [
              "/whoami"
              "--port=8080"
            ];
          };
          sign-in = {
            package = packages.experimental.oauth2-proxy;
            deps.upstream = ref.app.whoami;
            config = {
              ingress.host = "sign-in.app.test";
              emailDomains = [ "example.com" ];
            };
          };
          # Test values only.
          sign-in-cookie = {
            package = packages.secret;
            aliases = [ "cookieSecret" ];
            config.stringData.cookie-secret = "0123456789abcdef0123456789abcdef";
          };
          sign-in-client = {
            package = packages.secret;
            config.stringData = {
              clientId = "sign-in";
              clientSecret = "dev-client-secret";
            };
          };
          dex-client = {
            aliases = [ "oidc" ];
            package = kix.mkImport {
              scope = "namespace";
              out = {
                issuerUrl = issuer;
                credentials = ref.app.sign-in-client;
              };
            };
          };
        };
      }
    )
  ];
}
