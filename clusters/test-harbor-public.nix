# clusters/test-harbor-public.nix: Harbor published to the internet the way
# its header recommends, on kind under Cilium default-deny: image layers in
# a bucket outside the cluster with redirects on, two registry pods, and a
# second host that serves pulls only, on its own Envoy Gateway, with
# request bodies refused there. It also runs the settings of the header's
# "Exposed to the internet", with the audit log sent to a syslog server
# outside the cluster, and a database that backs up to the outside store
# and is rebuilt from it.
#
#   scripts/kind-for-test.sh harbor-public
#   docker run -d --name harbor-public-store --network kind --ip 172.18.0.250 \
#     -e ROOT_ACCESS_KEY_ID=harbor-outside -e ROOT_SECRET_ACCESS_KEY=harbor-outside-secret \
#     --entrypoint sh <versitygw image> -c 'mkdir -p /tmp/data/harbor /tmp/data/harbor-db /tmp/meta \
#       && exec versitygw --port :7070 posix --sidecar /tmp/meta /tmp/data'
#   docker run -d --name harbor-public-syslog --network kind --ip 172.18.0.251 busybox \
#     sh -c 'touch /tmp/log; nc -lk -p 5140 -e sh -c "cat >> /tmp/log"'
#   kix deploy harbor-public                       # stage = "first"
#
# The database archives to the outside store. To rebuild it from there:
#
#   kubectl -n harbor scale deploy harbor-core harbor-jobservice harbor-exporter --replicas=0
#   kubectl -n harbor exec harbor-pg-1 -c postgres -- psql -At \
#     -c 'select pg_walfile_name(pg_switch_wal())' -c 'select pg_sleep(15)' \
#     -c 'select last_archived_wal from pg_stat_archiver'   # the same file
#   kubectl -n harbor delete cluster harbor-pg
#   kix deploy harbor-public                       # stage = "restored"
#
# Each Gateway's proxy Service is a NodePort on the kind node. The full
# Harbor, harbor.harbor.test, is on edge/envoy-gateway, which stands for a
# Gateway that is not public. The pull-only address, pull.harbor.test, is
# on edge/public. Clients on kind's Docker network reach each host there,
# by name. kind's network is 172.18.0.0/16 unless Docker gave it another
# one; set `outsideUrl` to match.
#
# What the kind run checked on the pull-only address, each client signed
# in as a robot account that can only pull, with redirects on (layer
# requests answered 307 to the outside store):
#   - skopeo, docker, and containerd's ctr pulled an image, and the kubelet
#     pulled one by digest for a pod. containerd's image service asked for
#     a token with POST first, got 404, and fell back to GET.
#   - A push with admin credentials got 404 on the manifest from skopeo and
#     docker; POST, PUT, PATCH, and DELETE under /v2/ got 404.
#   - /metrics, /api/v2.0/systeminfo, /, /c/login, and
#     /service/notifications got 404.
#   - The token address in each 401 named the host the client asked for:
#     the pull host on the pull host, the full host on the full host. Any
#     other Host header got 404 from the Gateway; X-Forwarded-Host and
#     X-Forwarded-Proto changed nothing.
#   - The full host name sent to the public Gateway got 404, for /, /v2/,
#     and /api/v2.0/systeminfo; the pull host sent to the private Gateway
#     got 404 too.
#   - A GET with a body, with a chunked body, and with a body over h2c got
#     413; a GET with Content-Length 0 and a HEAD went through.
#
# And on the full address, with both stages:
#   - The admin signed in through the web page's form.
#   - A user who is not an admin got 403 creating a project.
#   - Each audit event, such as a project or user created, reached the
#     syslog server. With the server stopped, a running core wrote audit
#     events to its own output, and a restarted core exited until the
#     server was back.
#   - After the restore, the images pushed before it were listed and still
#     pulled through the pull-only address, with the same robot account.

{ kix, packages }:

let
  approvals = import ./approvals.nix;

  outsideUrl = "http://172.18.0.250:7070";
  # The syslog server for Harbor's audit log, also on kind's network.
  syslogAddress = "172.18.0.251:5140";
  # "first" runs the database with backups to the outside store;
  # "restored" rebuilds it from them (see the top).
  stage = "first";
  listeners = [
    {
      name = "http";
      port = 80;
      protocol = "HTTP";
      hostname = "*.harbor.test";
      allowedRoutes.namespaces.from = "All";
    }
  ];
in

kix.buildCluster {
  name = "test-harbor-public";
  modules = [
    (approvals.cilium { })
    kix.flavors.kind

    (
      { ref, ... }:
      {
        networkPolicy.enable = true;
        # Core checks the audit log's syslog server when it starts, and
        # exits when it cannot reach it.
        networkPolicy.platformIntents.harbor-core-to-syslog = {
          namespace = "harbor";
          podSelector."app.kubernetes.io/component" = "core";
          egress = [
            {
              to = "world";
              ports = [
                {
                  port = 5140;
                  protocol = "TCP";
                }
              ];
            }
          ];
        };

        # kind runs with the default CNI disabled, so the managed cilium
        # instance fills the cni role.
        cluster.roles.cni = {
          binding = "absent";
          provider = null;
        };
        instances.kube-system.cilium.package = packages.experimental.cilium;
        # The database's backups need cert-manager for the barman-cloud
        # plugin's certificates.
        instances.cert-manager.cert-manager.package = packages.experimental.cert-manager;
        instances.cnpg-system = {
          cnpg-operator.package = packages.cnpg-operator;
          cnpg-barman-cloud.package = packages.experimental.cnpg-barman-cloud;
        };

        instances.envoy-gateway-system = {
          gateway-api.package = packages.experimental.gateway-api;
          envoy-gateway-controller = {
            package = packages.experimental.envoy-gateway-controller;
            # The pull-only address's body policy is a Lua filter.
            config.settings.extensionApis.enableLua = true;
          };
        };
        # Two Gateways: `envoy-gateway` stands for the private one that
        # carries the full Harbor, `public` for the one on the internet that
        # carries only the pull-only host.
        instances.edge = {
          envoy-gateway = {
            package = packages.experimental.envoy-gateway;
            config.listeners = listeners;
          };
          public = {
            package = packages.experimental.envoy-gateway;
            aliases = [ ];
            config.listeners = listeners;
          };
        };

        instances.harbor = {
          harbor = {
            package = packages.harbor;
            deps.s3Bucket = ref.harbor.harbor-outside;
            deps.gateway = ref.edge.envoy-gateway;
            deps.pullonlyGateway = ref.edge.public;
            config = {
              ingress.host = "harbor.harbor.test";
              pullonly.ingress.host = "pull.harbor.test";
              registry.replicas = 2;
              registry.settings.storage.redirect.disable = false;
              # The settings the header's "Exposed to the internet" shows.
              core.settings = {
                project_creation_restriction = "adminonly";
                token_expiration = 5;
                session_timeout = 30;
                robot_token_duration = 7;
                audit_log_forward_endpoint = syslogAddress;
              };
            };
          };
          # A public pull-only address refuses request bodies; see the harbor
          # package header, "Pull-only address".
          harbor-pull-no-bodies = {
            package = {
              meta = {
                version = "1";
                description = "Refuse request bodies on Harbor's pull-only address";
                owner = "platform";
              };
              build = [
                (
                  {
                    self,
                    scope,
                    gateway,
                    harbor,
                    ...
                  }:
                  {
                    root = self.policy;
                    policy = scope.mkCR gateway.out.crds.EnvoyExtensionPolicy {
                      name = "harbor-pullonly-no-bodies";
                      spec = {
                        targetRefs = [
                          {
                            group = "gateway.networking.k8s.io";
                            kind = "HTTPRoute";
                            name = harbor.out.pullonlyRoute;
                          }
                        ];
                        lua = [
                          {
                            type = "Inline";
                            inline = ''
                              function envoy_on_request(request)
                                local headers = request:headers()
                                local length = headers:get("content-length")
                                if (length ~= nil and length ~= "0") or headers:get("transfer-encoding") ~= nil then
                                  request:respond({ [":status"] = "413" }, "")
                                  return
                                end
                                local body = request:body()
                                if body ~= nil and body:length() > 0 then
                                  request:respond({ [":status"] = "413" }, "")
                                end
                              end
                            '';
                          }
                        ];
                      };
                    };
                  }
                )
              ];
            };
            deps.gateway = ref.edge.public;
            deps.harbor = ref.harbor.harbor;
          };

          # Test values only; they protect nothing. The key was generated
          # for this fixture.
          harbor-secrets = {
            package = packages.secret;
            aliases = [ "harborSecrets" ];
            config.stringData = {
              adminPassword = "Harbor12345";
              secretKey = "0123456789abcdef";
              coreSecret = "dev-core-secret";
              jobserviceSecret = "dev-jobservice-secret";
              csrfKey = "0123456789abcdef0123456789abcdef";
              registryHttpSecret = "dev-registry-http-secret";
              registryPassword = "dev-registry-password";
              tokenPrivateKey = ''
                -----BEGIN RSA PRIVATE KEY-----
                MIIEogIBAAKCAQEAvlnT71GdrFpAHsV+YUh13GO1NdI5mxR0dg/7oF/eCrMmGZht
                8X1oSah39VnfbU6DyxC3LaJbe9IfcnAGIRuPOaCCkUA9C94P2kWkAQFVVwHVhdsE
                +fk/YRjtrlYxvWs56AOo9UPk/iSVLQsss1DHr6gTXFjzBTka78VPzyxNPkEllbNT
                RyXMH0whz5ZY2m3pzYiefZqdzHykYk0TDD4GnhhvOD4V7NKb2+dIWIbV5soexyR3
                kcLh0aVK75mlAnB2CxZZSwBNTE3hpWNOhyWay132G4vUiFrskKUZ9x7YLbdaNHiC
                Ai7+M6B3ro0lUOcCdQpfj2czUHLgvFNeaNHjLwIDAQABAoIBAFrXK5lObdzOxULq
                JUHv/q9KtjQVO4CS5nFhd0g1+BVLIaedYvqYSqi8SWNBnKrhiWvjckfI77fLs049
                v+8U4+kwfJ8s9PUw6IfWLEp+hGedbHUQ7PMOy/xelS9Z2yr2fRAIjx1dZW8Trk1s
                w8xfhKyDnZm4qWGYuw4qL8hC8CoAwl8LbCykYqIQ2a+2Qqk7fKl2XC5SRpKz2Msd
                4oK1kHe2toBopMZa3AdFWMPdSO9iqqzIVOIhDZ6O7s3CNLvhzESfhH2SGLlwrUZ6
                TjS7WRt7VZ8YSvQUNJwR0eSs6katSrtM/+603SRIHtso9R0g5FkqaQx7OqtoaAFo
                WAwCZYECgYEA4O9sQa3SFXlYPyCAAvqgktyEkgnkShfYtg0VvNru4AiVVEco7tkm
                pER21j1yNCwz/v6MUM1loOdbVwq9iEoRmwpf1/AbkKvRAsCpwbqvfiyWhLXr9JtM
                apWCdKxid1a0D+3WiRa18wC1uwt+LrKMxOP8Z3prkc67SrPi967S4vECgYEA2KOt
                KSv34a6qe5QkXJ97TvpKGbTYocjJ8nd5S8a0ZFKYwvEW8ZYt7a+4vK3n94EQbUCy
                EYfostLPKekbm95De6RR+2dYt/Ligi21F3azWs30c9UoF51wIpJ52dppfL0FLXWN
                atwtJuNhGg1ehWqr0YFZYrpJ68YewcriMj1+6B8CgYBrRsTCrju7shu8P6vNv+pF
                IJa5b65JCAZ7DNKJN4Elp/JQN3/2Keqb/WsP0k5dQ5eozY3uG4eUrcKKSL0L+wda
                giAjxIfg/5C3V1ue4YJBEtLWiEz4Y/iV/KgzLOPpNpi54BypVQOB2ZzSkDCl5NHu
                NS1zzJbw+z+n6RMePWqmgQKBgF10vo60WQsSvpjxH36VjixT7QOJ8KpaZEQlJj56
                Sfe9agku2CcAEnAnDhrXKuqq0ttOvYKyjsAWESiTV0W2bIY6LOO3gZ5ZOT3PWf/1
                RQo3Lu2JVvJZCLbhWY+RmVAmesVRoOAoe5H7JTiH6+7CRbzrgBQHKTx9C2eujkX+
                IXEhAoGAVlRV3c29la5iN4W2qtPbU+jQe3nYvTwOe/ISZ+W2UEDVjbMLgfzemdpL
                pzIQIprUYAlTtXS7rirCiePnqzcezXOobi0IUqsqHMp+vq8lazNvwRRPXBDAkb6f
                mrvD/ESbKXlhvyWs5bhDZXs5ivWLOV0cI7R+K9YZCt7Ox1BQ1uc=
                -----END RSA PRIVATE KEY-----
              '';
            };
          };

          # The versitygw container outside the cluster (see the top).
          harbor-outside = {
            package = kix.mkImport {
              scope = "namespace";
              out = {
                url = outsideUrl;
                bucket = "harbor";
                region = "us-east-1";
                pathStyle = true;
                credentials = ref.harbor.harbor-outside-key;
              };
            };
            aliases = [ ];
          };
          harbor-outside-key = {
            package = packages.secret;
            # The database's backups use the same store and key.
            aliases = [ "storageCredentials" ];
            config.stringData = {
              accessKeyId = "harbor-outside";
              secretAccessKey = "harbor-outside-secret";
            };
          };

          harbor-valkey-password = {
            package = packages.secret;
            aliases = [ "valkeyPassword" ];
            config.stringData.password = "dev-valkey-password";
          };
          harbor-valkey = {
            package = packages.valkey;
            config.sentinel.enabled = false;
          };
          harbor-pg = {
            package = packages.cnpg-cluster;
            aliases = [ "postgres" ];
            config = {
              instances = 1;
              storage.size = "1Gi";
              resources.requests.cpu = "250m";
              backup = {
                destinationPath = "s3://harbor-db/pg";
                serverName = if stage == "restored" then "harbor-pg-restored" else "harbor-pg";
                schedule = "@weekly";
                extraSpec.configuration.endpointURL = outsideUrl;
              };
            }
            // (if stage == "restored" then { restore.serverName = "harbor-pg"; } else { });
          };
          harbor-db = {
            package = packages.experimental.cnpg-database;
            aliases = [ "database" ];
            config = {
              database = "registry";
              user = "harbor";
            };
          };
          harbor-db-password = {
            package = packages.secret;
            aliases = [ "password" ];
            config = {
              source = ./dev-secrets/harbor-db.sops.yaml;
              keys = [ "password" ];
            };
          };
        };
      }
    )
  ];
}
