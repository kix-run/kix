# clusters/test-harbor-upgrade.nix: Harbor on a CloudNativePG database with
# backups, on kind under Cilium default-deny, for testing a Harbor version
# change and the way back from it.
#
# Core migrates the database when a new Harbor starts, and an older core
# does not start on a migrated database. So the way back is a restore of
# the database from before the upgrade. `harbor-pg` archives WAL and base
# backups to an in-cluster S3 store (./s3-test-store.nix). `stage` picks
# the step:
#
#   "before"  the previous Harbor release, pinned below.
#   "after"   the package's own release.
#   "back"    the previous release again, on a database restored from
#             `harbor-pg`'s archive to `restoreTime`. The restored Cluster
#             archives into a new folder.
#
#   scripts/kind-for-test.sh harbor-upgrade
#   kix deploy harbor-upgrade                          # stage = "before"
#   kubectl -n harbor port-forward svc/harbor-core 8080:80 &
#   crane auth login localhost:8080 -u admin -p Harbor12345 --insecure
#   crane copy --insecure busybox:1.37 localhost:8080/library/before:1
#   kubectl -n harbor exec harbor-pg-1 -c postgres -- \
#     psql -At -c 'select now()' -c 'select pg_switch_wal()'
#   # stage = "after": deploy, then pull before:1 and push after:1
#   # stage = "back", restoreTime = the time printed above:
#   kubectl -n harbor scale deploy harbor-core harbor-jobservice --replicas=0
#   kubectl -n harbor exec harbor-pg-1 -c postgres -- psql -At \
#     -c 'select pg_walfile_name(pg_switch_wal())' -c 'select pg_sleep(15)' \
#     -c 'select last_archived_wal from pg_stat_archiver'   # the same file
#   kubectl -n harbor delete cluster harbor-pg
#   kix deploy harbor-upgrade --accept-migrations
#   # before:1 pulls again; after:1 is gone
#
# The restore needs archived WAL from after `restoreTime`. Without it,
# PostgreSQL stops with "recovery ended before configured recovery target
# was reached".
#
# Harbor's public URL is http://localhost:8080, the port-forward, because
# registry clients follow the token realm core hands them.

{ kix, packages }:

let
  approvals = import ./approvals.nix;

  stage = "after";
  restoreTime = "2026-12-23T00:00:00Z";

  # The release before the package's own, with each image's digest.
  previous = {
    tag = "v2.15.5";
    core = "sha256:f7c0ad9b8bae40d4a6460e80be88b6c7d624eebdfbb5690b5b7ae13b4c1bd862";
    portal = "sha256:2c05137a69a8f1cd51ce238b81f70d774396ff3a92494351857ced142d03253d";
    registry = "sha256:6f9670a13d7f0ba2f896c571543343c1fcd9a36f585e30fe0f8c4edc9a0f8aa9";
    registryctl = "sha256:e3c64071cf72f47566f27a16d8a57c6a71ec710e72ba9190168d24103eb57925";
    jobservice = "sha256:aafa49237fef5ce8be2990caf7dcd4c9ff8d921d77c129bd36e4a5c510868a7c";
    exporter = "sha256:d1fa474567b6b1efb5325570f523de457efec4d2ba871691c2982835f76b87ac";
  };
  previousImages = {
    core.image = {
      inherit (previous) tag;
      digest = previous.core;
    };
    portal.image.digest = previous.portal;
    registry.image.digest = previous.registry;
    registryctl.image.digest = previous.registryctl;
    jobservice.image.digest = previous.jobservice;
    exporter.image.digest = previous.exporter;
  };

  # Test keys for the in-cluster store, which reads them as its root user
  # and the database's backups as their S3 credentials.
  s3Credentials = {
    accessKeyId = "harbor-test";
    secretAccessKey = "harbor-test-secret";
  };
in

kix.buildCluster {
  name = "test-harbor-upgrade";
  modules = [
    (approvals.cilium { })
    kix.flavors.kind

    (
      { ref, ... }:
      {
        networkPolicy.enable = true;

        # kind runs with the default CNI disabled, so the managed cilium
        # instance fills the cni role.
        cluster.roles.cni = {
          binding = "absent";
          provider = null;
        };
        instances.kube-system.cilium.package = packages.experimental.cilium;
        instances.cert-manager.cert-manager.package = packages.experimental.cert-manager;
        instances.cnpg-system = {
          cnpg-operator.package = packages.cnpg-operator;
          cnpg-barman-cloud.package = packages.experimental.cnpg-barman-cloud;
        };

        instances.harbor = {
          harbor = {
            package = packages.harbor;
            config = {
              externalURL = "http://localhost:8080";
            }
            // (if stage == "after" then { } else previousImages);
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
          harbor-registry = {
            package = packages."persistent-volume-claim";
            aliases = [ "storage" ];
            config.size = "5Gi";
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

          s3-credentials = {
            package = packages.secret;
            aliases = [
              "storageCredentials"
              "s3RootCredentials"
            ];
            config.stringData = s3Credentials;
          };
          s3.package = import ./s3-test-store.nix {
            buckets = [ "harbor" ];
            description = "S3 test store for the Harbor database's backups";
          };
          harbor-pg = {
            package = packages.cnpg-cluster;
            aliases = [ "postgres" ];
            deps.endpointService = ref.harbor.s3;
            config = {
              instances = 1;
              storage.size = "1Gi";
              resources.requests.cpu = "250m";
              backup = {
                destinationPath = "s3://harbor/pg";
                serverName = if stage == "back" then "harbor-pg-restored" else "harbor-pg";
                schedule = "@weekly";
              };
            }
            // (
              if stage == "back" then
                {
                  restore = {
                    serverName = "harbor-pg";
                    targetTime = restoreTime;
                  };
                }
              else
                { }
            );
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
